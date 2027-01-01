"""CLINT registers, time and interrupts against a Python model, for one hart and two."""

import os
import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

HARTS = int(os.environ.get("HARTS", "1"))
M64 = (1 << 64) - 1


@cocotb.test()
async def clint_random(dut):
    rng, seen = random.Random(1), Counter()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in (dut.rst_n, dut.sel, dut.we, dut.addr, dut.be, dut.wdata):
        s.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    msip, cmp, time = [0] * HARTS, [M64] * HARTS, 0
    where = [0, 8, 0x4000, 0x4008, 0x4010, 0xBFF8, 0xBFF0, 0x4, 0x8000]
    for cycle in range(20_000):
        a = rng.choice(where) & ~7
        sel, we, be = rng.random() < .8, rng.random() < .5, rng.choice([0xFF, 0x0F, 0xF0, 1 << rng.randrange(8)])
        near = (time + rng.randrange(-20, 60)) & M64          # (so that the time passes the limits now and then)
        value = rng.choice([near, near, rng.getrandbits(64), 0, M64])
        if a == 0xBFF8 and rng.random() < .8:
            we = False
        dut.sel.value, dut.we.value, dut.addr.value, dut.be.value, dut.wdata.value = sel, we, a, be, value
        await ReadOnly()
        want = {0: sum(m << 32 * h for h, m in enumerate(msip)), 0xBFF8: time, **{0x4000 + 8 * h: c for h, c in enumerate(cmp)}}.get(a, 0)
        assert int(dut.rdata.value) == want, f"cycle {cycle}: {a:#x} reads {int(dut.rdata.value):#x}, not {want:#x}"
        assert int(dut.mtime.value) == time and int(dut.msip.value) == sum(m << h for h, m in enumerate(msip))
        due = [time >= c for c in cmp]
        assert int(dut.mtip.value) == sum(t << h for h, t in enumerate(due)), f"cycle {cycle}: time {time:#x}, limits {cmp}"
        seen["timer interrupts " + str(due)] += 1
        seen["software interrupts " + str(msip)] += 1
        await RisingEdge(dut.clk)
        mask = sum(0xFF << 8 * b for b in range(8) if be >> b & 1)
        time = time + 1 & M64
        if sel and we:
            if a == 0:
                msip = [value >> 32 * h & 1 if be >> 4 * h & 1 else m for h, m in enumerate(msip)]
            for h in range(HARTS):
                if a == 0x4000 + 8 * h:
                    cmp[h] = cmp[h] & ~mask | value & mask
            if a == 0xBFF8:
                time = (time - 1 & M64) & ~mask | value & mask
        await FallingEdge(dut.clk)
    assert len(seen) == 2 * 2 ** HARTS and min(seen.values()) > 100, seen
