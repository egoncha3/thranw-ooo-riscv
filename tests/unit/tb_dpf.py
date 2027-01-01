"""Unit test: rv64_dpf against a model of its table and queue, cycle by cycle."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

ENTRIES, AHEAD = 64, 4


def signed(x, bits):
    return x - (1 << bits) if x >> bits - 1 & 1 else x


class Model:
    def __init__(self):
        self.tab = {}                             # index -> [PC, last address, step, times]
        self.q = [[0, False] for _ in range(4)]   # line, still to be fetched
        self.wr = 0
        self.s1 = self.s2 = None

    def oldest(self):
        return next((k % 4 for k in range(self.wr, self.wr + 4) if self.q[k % 4][1]), None)

    def step(self, load, clear, done, seen):
        old, wr = [x[0] for x in self.q], self.wr
        if done:
            self.q[self.oldest()][1] = False
        if clear:
            seen["clear"] += any(x[1] for x in self.q)
            for x in self.q:
                x[1] = False
        elif self.s2:
            addr, step = self.s2
            to = (addr & 4095) + AHEAD * step
            if not 0 <= to < 4096:
                seen["leaves the page"] += 1
            elif (line := (addr & ~4095) + to >> 5) in old:
                seen["asked for already"] += 1
            else:
                seen["queue full"] += self.q[wr][1]
                seen["push"] += 1
                self.q[wr], self.wr = [line, True], (wr + 1) % 4
        self.s2 = None
        if self.s1:
            pc, addr = self.s1
            e = self.tab.get(pc % ENTRIES)
            if not e or e[0] != pc:
                self.tab[pc % ENTRIES] = [pc, addr & 0xFFFF, 0, 0]
            elif (addr - e[1]) & 0xFFFF:
                d = signed((addr - e[1]) & 0xFFFF, 16)
                same = d == e[2]
                if same and e[3] >= 1 and not clear:
                    self.s2 = (addr, d if d >= 32 or d < -32 else 32 if d > 0 else -32)
                far = not -2048 <= d < 2048
                seen["step too big"] += far
                self.tab[pc % ENTRIES] = [pc, addr & 0xFFFF, 0 if far else d, min(e[3] + 1, 3) if same else 0]
        self.s1 = load if not clear else None


@cocotb.test()
async def dpf_random(dut):
    from collections import Counter
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(1), Counter()
    for s in ("rst_n", "clear", "ld_v", "ld_pc", "ld_addr", "done"):
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    m = Model()
    # (PC 0 with address 0 and step 0 is what the table holds at the start)
    walks = []                                    # [PC, address, step]
    for cycle in range(30000):
        if len(walks) < 5 or rng.random() < 0.01:
            step = rng.choice([1, 2, 4, 8, 8, -8, 24, 32, -32, 40, 64, -64, 256, 1000, 2040, -2048, 2048, 4096, -8192, 5000, 0, -1])
            walks = walks[-6:] + [[rng.choice([rng.randrange(1, 1 << 16), 64 * rng.randrange(1, 1000) + 5]), rng.randrange(0x8000_0000, 0x8800_0000), step]]
        load = None
        if rng.random() < (0.9 if cycle // 1000 % 2 else 0.3):
            w = rng.choice(walks)
            w[1] = (w[1] + (0 if rng.random() < 0.1 else w[2] if rng.random() < 0.97 else rng.randrange(-300, 300))) & 0xFFFF_FFFF
            pc = w[0]
            if w[2] & 8 and rng.random() < 0.3:   # another load with the same place in the table takes this step
                pc ^= 64
                seen["shared place"] += 1
            load = (pc, w[1])
        clear = rng.random() < 0.01
        dut.ld_v.value, dut.clear.value = load is not None, clear
        dut.ld_pc.value, dut.ld_addr.value = load or (rng.randrange(1 << 16), rng.randrange(1 << 32))
        dut.done.value = 0
        await Timer(1, unit="ns")
        want = m.oldest()
        done = want is not None and rng.random() < (0.05 if cycle // 3000 % 2 else 0.6)
        dut.done.value = done
        await ReadOnly()
        assert int(dut.req.value) == (want is not None), f"cycle {cycle}: request"
        if want is not None:
            assert int(dut.line.value) == m.q[want][0], f"cycle {cycle}: line {int(dut.line.value):#x}, not {m.q[want][0]:#x}"
        m.step(load, clear, done, seen)
        await FallingEdge(dut.clk)
    dut._log.info(f"{dict(seen)}")
    assert all(seen[k] > 20 for k in ("push", "leaves the page", "asked for already", "queue full", "clear", "step too big", "shared place")), seen
