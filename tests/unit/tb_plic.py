"""PLIC registers, claims and interrupt outputs vs a Python model."""

import os
import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

N = 8
HARTS = int(os.environ.get("HARTS", "1"))
C = 2 * HARTS                                           # contexts
MASK = (1 << N) - 2                                     # source 0 doesn't exist


EN, CTX = [0x2000 + 0x80 * c for c in range(C)], [0x20_0000 + 0x1000 * c for c in range(C)]


class Model:
    def __init__(self):
        self.prio, self.enable, self.threshold = [0] * N, [0] * C, [0] * C
        self.pending = self.serving = 0
        self.irq = [False] * C

    def best(self, c):
        ready = [i for i in range(1, N) if self.pending & self.enable[c] & 1 << i and self.prio[i]]
        return max(ready, key=lambda i: (self.prio[i], -i), default=0)

    def read(self, a):
        """The 32-bit register at byte address a, without the side effect."""
        if a < 4 * N:
            return self.prio[a // 4]
        if a == 0x1000:
            return self.pending
        if a in EN:
            return self.enable[EN.index(a)]
        if a & ~4 in CTX:
            return self.best(CTX.index(a & ~4)) if a & 4 else self.threshold[CTX.index(a)]
        return 0

    def step(self, a, op, value, src, seen):
        irq = [self.prio[self.best(c)] > self.threshold[c] if self.best(c) else False for c in range(C)]
        is_claim = a - 4 in CTX
        c = CTX.index(a & ~4) if a & ~4 in CTX else 0
        done = got = 0
        if op == "read" and is_claim:
            got = self.best(c)
            seen["claim" if got else "nothing to claim"] += 1
            seen["claim below the threshold"] += bool(got) and self.prio[got] <= self.threshold[c]
        if op == "write":
            if is_claim:
                ok = 0 < value < N and self.enable[c] >> value & 1
                done = value if ok else 0
                seen["complete" if done and self.serving >> value & 1 else "complete ignored"] += 1
            elif a < 4 * N:
                self.prio[a // 4] = value & 7 if a else 0
            elif a in EN:
                self.enable[EN.index(a)] = value & MASK
            elif a in CTX:
                self.threshold[c] = value & 7
        seen["source waits while served"] += bool(src & self.serving)
        self.pending |= src & MASK & ~self.serving
        if got:
            self.pending &= ~(1 << got)
            self.serving |= 1 << got
        if done:
            self.serving &= ~(1 << done)
        for k in range(C):
            seen[f"interrupt to context {k}"] += irq[k] and not self.irq[k]
        self.irq = irq


@cocotb.test()
async def random_registers(dut):
    rng, m, seen = random.Random(1), Model(), Counter()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in (dut.src, dut.addr, dut.we, dut.re, dut.be, dut.wdata):
        s.value = 0
    dut.rst_n.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    src = 0
    for cycle in range(40_000):
        for i in range(N):
            if rng.random() < (0.1 if src >> i & 1 else 0.02):
                src ^= 1 << i
        op = rng.choices(["none", "read", "write"], (2, 4, 2))[0]
        a = rng.choices([4 * rng.randrange(N), 0x1000, rng.choice(EN), rng.choice(CTX), rng.choice(CTX) + 4,
                         rng.choice([0x80, 0x1004, 0x2004, 0x2100, 0x20_0008, 0x20_0000 + 0x1000 * C, 0x20_0004 + 0x1000 * C, 0x2000 + 0x80 * C, 0x1_0000])],
                        (2, 1, .6, .6, 6, .5))[0]
        value = rng.randrange(1 << 32)
        if a & ~4 in CTX or a < 0x1000:
            value = rng.randrange(N + 1) if a - 4 in CTX else value & 0xFFFF_FFF8 | rng.choice([0, 1, 2, 3, 7])
        elif a in EN:
            value |= rng.choice([0, 0xFF])
        half = a >> 2 & 1
        dut.src.value, dut.addr.value = src, a >> 3
        dut.we.value, dut.re.value = op == "write", op == "read"
        dut.be.value = 0xF0 if half else 0x0F
        dut.wdata.value = value << 32 * half | rng.randrange(1 << 32) << 32 * (1 - half)
        await ReadOnly()
        got = int(dut.rdata.value) >> 32 * half & 0xFFFF_FFFF
        assert got == m.read(a), f"cycle {cycle}: {a:#x} reads {got:#x}, expected {m.read(a):#x}"
        irq = [bool((int(dut.irq_s.value) if c & 1 else int(dut.irq_m.value)) >> c // 2 & 1) for c in range(C)]
        assert irq == m.irq, f"cycle {cycle}: interrupts {irq}, expected {m.irq}"
        m.step(a, op, value, src, seen)
        await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
    dut._log.info(f"seen: {dict(seen)}")
    for what in ("claim", "nothing to claim", "claim below the threshold", "complete", "complete ignored",
                 "source waits while served", *[f"interrupt to context {c}" for c in range(C)]):
        assert seen[what] >= 30, (what, dict(seen))
