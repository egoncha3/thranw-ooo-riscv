"""rv64_virtio_regs against a model: random accesses from both sides at once."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

DEVS, QUEUES, QMAX, WAIT = 4, 2, 128, 6
M32 = 0xFFFF_FFFF
KNOWN = {0x00: 0x7472_6976, 0x04: 2, 0x0C: 0x3436_5652}


class Dev:
    def __init__(self):
        self.id, self.gen, self.feat, self.cfg = 0, 0, [None] * 2, [None] * 16      # the ARM's
        self.dfeat, self.q = [None] * 2, [[None] * 4 for _ in range(QUEUES)]         # memories: survive a reset
        self.core_reset()

    def core_reset(self):
        self.fsel = self.dsel = self.qsel = self.status = self.int = 0
        self.pend, self.ready, self.notify = False, [0] * QUEUES, [0] * QUEUES

    def g_read(self, a, seen):
        if a in KNOWN:
            return KNOWN[a]
        if a >= 0x100:
            return self.cfg[(a - 0x100) // 4] if a < 0x140 else 0
        return {0x08: self.id, 0x10: self.feat[self.fsel] if self.fsel < 2 else 0, 0x34: QMAX if self.qsel < QUEUES else 0,
                0x44: self.ready[self.qsel] if self.qsel < QUEUES else 0, 0x60: self.int, 0x70: self.status, 0xFC: self.gen}.get(a, 0)

    def h_read(self, a):
        if 0x40 <= a < 0x40 + 16 * QUEUES:
            return self.q[(a - 0x40) // 16][a % 16 // 4]
        return {0x00: self.id, 0x04: self.status, 0x08: sum(n << q for q, n in enumerate(self.notify)), 0x0C: self.int, 0x10: int(self.pend),
                0x14: self.gen, 0x18: sum(n << q for q, n in enumerate(self.ready)), 0x28: self.dfeat[0], 0x2C: self.dfeat[1]}.get(a, 0)

    def step(self, g, h, seen):
        """One clock edge. g, h: (address, value) written, or None"""
        ga, gv = g or (None, 0)
        ha, hv = h or (None, 0)
        reset = ga == 0x70 and gv & 0xFF == 0
        was = self.pend
        if ha == 0x08:
            self.notify = [n & ~(hv >> q & 1) for q, n in enumerate(self.notify)]
        if ga == 0x64:
            self.int &= ~gv & 3
        if ha == 0x0C and not was:
            seen["interrupt set while another is acknowledged"] += ga == 0x64
            self.int |= hv & 3
        if ha == 0x10 and hv & 1:
            self.pend = False
        if ga == 0x50 and gv < QUEUES:
            seen["notify while the ARM clears"] += ha == 0x08 and hv >> gv & 1
            self.notify[gv] = 1
        if ga == 0x14: self.fsel = gv
        if ga == 0x24: self.dsel = gv
        if ga == 0x20 and self.dsel < 2: self.dfeat[self.dsel] = gv
        if self.qsel < QUEUES:
            if ga == 0x44: self.ready[self.qsel] = gv & 1
            for k, at in enumerate((0x38, 0x80, 0x90, 0xA0)):
                if ga == at: self.q[self.qsel][k] = gv
        if ga == 0x30: self.qsel = gv
        if ga == 0x70: self.status = gv & 0xFF
        if reset:
            seen["reset"] += 1
            self.int, self.pend, self.ready, self.notify = 0, True, [0] * QUEUES, [0] * QUEUES
        if ha == 0x00: self.id = hv
        if ha == 0x14: self.gen = hv & 0xFF
        if ha in (0x20, 0x24): self.feat[(ha - 0x20) // 4] = hv
        if ha is not None and 0x80 <= ha < 0xC0: self.cfg[(ha - 0x80) // 4] = hv


@cocotb.test()
async def both_sides(dut):
    rng, devs, seen = random.Random(12), [Dev() for _ in range(DEVS)], Counter()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in (dut.g_we, dut.h_we, dut.g_rsel, dut.g_addr, dut.g_be, dut.g_wdata, dut.h_waddr, dut.h_wdata, dut.h_raddr, dut.rst_n, dut.clr_n):
        s.value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = dut.clr_n.value = 1
    timer = 0
    G = [0x00, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x20, 0x24, 0x30, 0x34, 0x38, 0x44, 0x50, 0x60, 0x64, 0x70, 0x80, 0x90, 0xA0, 0xFC, 0x84, 0x40, 0x150]
    for t in range(60_000):
        if t % 5000 == 4999:                      # the core is reset, the ARM's settings stay
            dut.clr_n.value = 0
            dut.g_we.value = dut.h_we.value = dut.g_rsel.value = 0
            await FallingEdge(dut.clk)
            dut.clr_n.value = 1
            timer = 0
            for d in devs:
                d.core_reset()
        gd, hd, rd = (rng.randrange(DEVS) for _ in range(3))
        ga = rng.choice(G) if rng.random() < .85 else 0x100 + 4 * rng.randrange(16)
        op = rng.choice(("none", "read", "write", "write"))
        gv = rng.getrandbits(32)
        if ga in (0x14, 0x24, 0x30, 0x50):
            gv = rng.choice((0, 0, 1, 1, 2, 0x8000_0001))
        elif ga == 0x70 and rng.random() < .85:
            gv = rng.choice((1, 3, 11, 15, 0x80))
        elif ga == 0x70:
            gv = 0
        ha = rng.choice([0x08, 0x08, 0x0C, 0x0C, 0x10, 0x00, 0x14, 0x20, 0x24, 0x80 + 4 * rng.randrange(16), 0x04, 0x18, 0x44])
        hv, hw = rng.getrandbits(32), rng.random() < .4
        if ha == 0x0C and rng.random() < .5 or ha == 0x08:   # aim at what the processor does right now
            hd = gd
        whole = rng.random() < .97
        dut.g_addr.value = gd << 9 | ga >> 3
        half = ga >> 2 & 1
        dut.g_be.value = (0xF if whole else 0x3) << 4 * half
        dut.g_wdata.value = gv << 32 * half | rng.getrandbits(32) << 32 * (1 - half)
        dut.g_we.value, dut.g_rsel.value = op == "write", op != "write"
        dut.h_we.value, dut.h_waddr.value, dut.h_wdata.value = hw, hd << 6 | ha >> 2, hv
        ra = 4 * rng.randrange(0x60 // 4)
        dut.h_raddr.value = rd << 6 | ra >> 2
        await ReadOnly()
        if op != "write":
            want = devs[gd].g_read(ga, seen)
            got = int(dut.g_rdata.value) >> 32 * half & M32 if want is not None else None
            assert got == want, f"clock {t}, device {gd}, register {ga:#x}: {got:#x}, expected {want:#x}"
            wait = ga & ~7 == 0x70 and devs[gd].pend and timer != 0
            assert bool(int(dut.g_wait.value)) == wait, f"clock {t}: wait {not wait}"
            seen["Status waits"] += wait
            seen["Status waited long enough"] += ga == 0x70 and devs[gd].pend and timer == 0
        want = devs[rd].h_read(ra)
        if want is not None:
            assert int(dut.h_rdata.value) == want, f"clock {t}, device {rd}, the ARM's register {ra:#x}: expected {want:#x}"
        assert int(dut.irq.value) == sum((d.int != 0) << k for k, d in enumerate(devs)), f"clock {t}: irq"
        assert int(dut.event_dev.value) == sum((d.pend or any(d.notify)) << k for k, d in enumerate(devs)), f"clock {t}: events"
        timer = 2 ** WAIT - 1 if op == "write" and whole and ga == 0x70 and gv & 0xFF == 0 else max(timer - 1, 0)
        for k, d in enumerate(devs):
            d.step((ga, gv) if op == "write" and whole and k == gd else None, (ha, hv) if hw and k == hd else None, seen)
        await FallingEdge(dut.clk)
    dut._log.info(f"seen: {dict(seen)}")
    for what in ("reset", "Status waits", "Status waited long enough", "notify while the ARM clears", "interrupt set while another is acknowledged"):
        assert seen[what] >= 20, (what, dict(seen))
