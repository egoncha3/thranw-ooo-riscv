"""Unit test: rv64_regfile (4 read / 2 write ports, x0, write-through)."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

READ = [("ra0", "rd0"), ("ra1", "rd1"), ("ra2", "rd2"), ("ra3", "rd3")]


async def idle(dut):
    for sig in ("we0", "we1", "wa0", "wa1", "wd0", "wd1", "ra0", "ra1", "ra2", "ra3"):
        getattr(dut, sig).value = 0
    await FallingEdge(dut.clk)


async def snapshot(dut):
    """Read all registers through port 0 (the array has no reset)."""
    regs = [0] * 32
    for r in range(1, 32):
        dut.ra0.value = r
        await ReadOnly()
        regs[r] = int(dut.rd0.value)
        await FallingEdge(dut.clk)
    return regs


@cocotb.test()
async def regfile_x0_and_write_through(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await idle(dut)
    # x0 never written, never forwarded
    dut.we0.value = 1; dut.wa0.value = 0; dut.wd0.value = 0xDEADBEEF
    dut.we1.value = 1; dut.wa1.value = 0; dut.wd1.value = 0xCAFEF00D
    await ReadOnly()
    assert int(dut.rd0.value) == 0
    await FallingEdge(dut.clk)
    # both ports write-through; port 1 wins on the same register
    dut.we0.value = 1; dut.wa0.value = 7; dut.wd0.value = 0x1111
    dut.we1.value = 1; dut.wa1.value = 7; dut.wd1.value = 0x2222
    for ra, _ in READ:
        getattr(dut, ra).value = 7
    await ReadOnly()
    for _, rd in READ:
        assert int(getattr(dut, rd).value) == 0x2222, f"{rd} did not see port-1 write-through"
    await FallingEdge(dut.clk)
    dut.we0.value = 0; dut.we1.value = 0
    await ReadOnly()
    assert int(dut.rd0.value) == 0x2222, "port 1 must win on a same-register write"


@cocotb.test()
async def regfile_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await idle(dut)
    shadow = await snapshot(dut)
    rng = random.Random(99)
    for _ in range(3000):
        we0, we1 = rng.random() < 0.6, rng.random() < 0.6
        wa0, wa1 = rng.randrange(32), rng.randrange(32)
        if rng.random() < 0.1:
            wa1 = wa0
        wd0, wd1 = rng.getrandbits(64), rng.getrandbits(64)
        ras = [rng.randrange(32) for _ in READ]
        dut.we0.value = int(we0); dut.wa0.value = wa0; dut.wd0.value = wd0
        dut.we1.value = int(we1); dut.wa1.value = wa1; dut.wd1.value = wd1
        for (ra, _), a in zip(READ, ras):
            getattr(dut, ra).value = a
        await ReadOnly()
        nxt = list(shadow)
        if we0 and wa0:
            nxt[wa0] = wd0
        if we1 and wa1:
            nxt[wa1] = wd1
        for (_, rd), a in zip(READ, ras):
            assert int(getattr(dut, rd).value) == nxt[a], f"{rd} read x{a}"
        shadow = nxt
        await FallingEdge(dut.clk)
