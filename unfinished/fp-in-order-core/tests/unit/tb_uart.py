"""UART registers and FIFOs vs a Python model of the 16550 register set."""

import random
from collections import Counter, deque

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

DEPTH = 16
RBR, IER, IIR, LCR, MCR, LSR, MSR, SCR = range(8)


class Model:
    def __init__(self):
        self.tx, self.rx = deque(), deque()
        self.lcr, self.scr, self.ier, self.mcr, self.div = 3, 0, 0, 0, 1
        self.fifo = self.overrun = self.thre = False

    @property
    def dlab(self):
        return bool(self.lcr & 0x80)

    @property
    def loop(self):
        return bool(self.mcr & 0x10)

    def iir(self):
        cause = 1
        if self.ier & 4 and self.overrun:
            cause = 6
        elif self.ier & 1 and self.rx:
            cause = 4
        elif self.ier & 2 and self.thre:
            cause = 2
        return cause | (0xC0 if self.fifo else 0)

    def read(self, a, tx_idle):
        """What a read returns, without its side effects."""
        if a == MSR:
            m = self.mcr
            return ((m >> 3 & 1) << 7 | (m >> 2 & 1) << 6 | (m & 1) << 5 | (m >> 1 & 1) << 4) if self.loop else 0xB0
        return {RBR: self.div & 0xFF if self.dlab else self.rx[0] if self.rx else 0,
                IER: self.div >> 8 if self.dlab else self.ier,
                IIR: self.iir(), LCR: self.lcr, MCR: self.mcr, SCR: self.scr,
                LSR: bool(self.rx) | self.overrun << 1 | (not self.tx) << 5 | (not self.tx and tx_idle) << 6}[a]

    def step(self, a, we, re, wdata, tx_ready, rx_byte, seen):
        """One clock edge."""
        dlab, loop, iir = self.dlab, self.loop, self.iir()
        n_tx, n_rx, was_overrun = len(self.tx), len(self.rx), self.overrun
        # line side
        out = self.tx[0] if n_tx and (loop or tx_ready) else None
        if out is not None:
            self.tx.popleft()
        got = out if loop else rx_byte
        if re and a == RBR and not dlab and n_rx:
            self.rx.popleft()
        if re and a == LSR:
            self.overrun = False
        if we and a == IIR:
            seen["clear rx"] += wdata >> 1 & 1 and n_rx > 0
            seen["clear tx"] += wdata >> 2 & 1 and n_tx > 0
            if wdata & 2:
                self.rx.clear()
            if wdata & 4:
                self.tx.clear()
        if got is not None:
            if n_rx == DEPTH:
                self.overrun = True
                seen["overrun"] += 1
            else:
                self.rx.append(got)
        pushed = we and a == RBR and not dlab and n_tx < DEPTH
        if pushed:
            self.tx.append(wdata)
        seen["write to a full FIFO"] += we and a == RBR and not dlab and n_tx == DEPTH
        # "transmitter empty" interrupt
        if pushed:
            self.thre = False
        elif (out is not None and n_tx == 1) or (we and a == IIR and wdata & 4) or \
                (we and a == IER and not dlab and wdata & 2 and not self.ier & 2 and n_tx == 0):
            self.thre = True
        elif re and a == IIR and iir & 0xF == 2:
            self.thre = False
        # registers
        if we:
            if a == RBR and dlab:
                self.div = self.div & 0xFF00 | wdata
            elif a == IER and dlab:
                self.div = self.div & 0xFF | wdata << 8
            elif a == IER:
                self.ier = wdata & 0xF
            elif a == IIR:
                self.fifo = bool(wdata & 1)
            elif a == LCR:
                self.lcr = wdata
            elif a == MCR:
                self.mcr = wdata & 0x1F
            elif a == SCR:
                self.scr = wdata
        seen[f"interrupt {iir & 0xF}"] += 1
        seen["loop byte"] += loop and got is not None
        seen["sent"] += not loop and out is not None
        seen["read a byte"] += bool(re and a == RBR and not dlab and n_rx)
        seen["overrun read"] += bool(re and a == LSR and was_overrun)


@cocotb.test()
async def random_registers(dut):
    rng, m, seen = random.Random(16550), Model(), Counter()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in (dut.addr, dut.we, dut.re, dut.wdata, dut.tx_ready, dut.tx_idle, dut.rx_valid, dut.rx_data):
        s.value = 0
    dut.rst_n.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    for cycle in range(40_000):
        # Phases that fill, drain or balance each FIFO
        phase = cycle // 200 % 4
        op = rng.choices(["none", "read", "write"], (3, 4, 4))[0]
        a = rng.choices(range(8), (8, 2, 2, .4, .3, 3, 1, 1))[0]
        if op == "read" and a == RBR and phase in (0, 3):
            a = rng.choice([RBR, LSR, IIR])
            op = "read" if a != RBR or rng.random() < 0.3 else "none"
        w = rng.randrange(256)
        if a == LCR:
            w = w & 0x7F | (rng.random() < 0.2) << 7
        elif a == MCR:
            w = w & 0xF | (rng.random() < 0.3) << 4
        elif a == IIR:
            w = w & 1 | (rng.random() < 0.1) << 1 | (rng.random() < 0.1) << 2
        we, re = op == "write", op == "read"
        tx_ready = rng.random() < (0.05, 0.9, 0.3, 0.05)[phase]
        rx = rng.randrange(256) if rng.random() < (0.5, 0.05, 0.2, 0.5)[phase] else None
        idle = rng.random() < 0.5
        dut.addr.value, dut.we.value, dut.re.value, dut.wdata.value = a, we, re, w
        dut.tx_ready.value, dut.tx_idle.value = tx_ready, idle
        dut.rx_valid.value, dut.rx_data.value = rx is not None, rx or 0
        await ReadOnly()
        want = m.read(a, idle), m.iir() & 1 == 0, bool(m.tx) and not m.loop, m.div
        got = int(dut.rdata.value), bool(int(dut.irq.value)), bool(int(dut.tx_valid.value)), int(dut.divisor.value)
        assert got == want, f"cycle {cycle}, register {a}: rdata, irq, tx_valid, divisor = {got}, expected {want}"
        if want[2]:
            assert int(dut.tx_data.value) == m.tx[0], f"cycle {cycle}: sent the wrong byte"
        m.step(a, we, re, w, tx_ready, rx, seen)
        await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
    dut._log.info(f"seen: {dict(seen)}")
    for what in ("overrun", "overrun read", "write to a full FIFO", "clear rx", "clear tx", "loop byte", "sent",
                 "read a byte", "interrupt 1", "interrupt 2", "interrupt 4", "interrupt 6"):
        assert seen[what] >= 30, (what, dict(seen))
