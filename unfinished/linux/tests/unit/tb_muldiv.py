"""Unit tests: rv64_mul (combinational) and rv64_div (iterative), both widths
(64-bit and the W forms), corner values + random, against the ISS model."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

from iss import RV64, sext

NAMES = ["MUL", "MULH", "MULHSU", "MULHU", "DIV", "DIVU", "REM", "REMU"]
M64 = (1 << 64) - 1
CORNERS = [0, 1, 2, 3, 7, 0x7FFF_FFFF, 0x8000_0000, 0x8000_0001,
           0xFFFF_FFFF, 0xFFFF_FFFE, 0x5555_5555, 0x1_0000_0000,
           0x7FFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0x8000_0000_0000_0001,
           M64, M64 - 1, 0xAAAA_AAAA_AAAA_AAAA, 0xFFFF_FFFF_8000_0000]
MAX_DIV_LATENCY = 33      # cycles with ready=0 before the result is valid


def div_latency(f3, a, b, word):
    """1 start cycle + one radix-4 step per 2 significant dividend bits."""
    bits = 32 if word else 64
    m = (1 << bits) - 1
    a &= m
    b &= m
    if b == 0:
        return 1
    if f3 in (4, 6):                               # signed: |a|
        a = abs(sext(a, bits))
    return 1 + (a.bit_length() + 1) // 2


def expected(f3, a, b, word):
    return RV64._muldivw(f3, a, b) if word else RV64._muldiv(f3, a, b)


def vectors(seed):
    rng = random.Random(seed)
    vecs = [(a, b) for a in CORNERS for b in CORNERS]
    vecs += [(rng.getrandbits(64), rng.getrandbits(64)) for _ in range(120)]
    vecs += [(rng.getrandbits(64), rng.getrandbits(rng.randint(1, 8))) for _ in range(40)]
    vecs += [(rng.getrandbits(32), rng.getrandbits(rng.randint(1, 32))) for _ in range(40)]
    return vecs


@cocotb.test()
async def mul_all_ops(dut):
    """rv64_mul: MUL/MULH/MULHSU/MULHU and MULW, purely combinational."""
    for f3, word in [(0, 0), (1, 0), (2, 0), (3, 0), (0, 1)]:
        name = NAMES[f3] + ("W" if word else "")
        for a, b in vectors(11):
            dut.op.value = f3
            dut.word.value = word
            dut.a.value = a
            dut.b.value = b
            await Timer(1, unit="ns")
            exp = expected(f3, a, b, word)
            got = int(dut.y.value)
            assert got == exp, f"{name} {a:#x}, {b:#x}: got {got:#x} exp {exp:#x}"


@cocotb.test()
async def div_all_ops(dut):
    """rv64_div: DIV[U][W]/REM[U][W] results and exact early-out latency."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.valid.value = 0
    dut.advance.value = 0
    dut.op.value = 0
    dut.word.value = 0
    dut.a_in.value = 0
    dut.b_in.value = 0
    dut.rst_n.value = 0
    await Timer(25, unit="ns")
    dut.rst_n.value = 1
    await FallingEdge(dut.clk)

    for word in (0, 1):
        for op in range(4):
            f3 = 4 + op
            name = NAMES[f3] + ("W" if word else "")
            for a, b in vectors(12 + word):
                dut.valid.value = 1
                dut.op.value = op
                dut.word.value = word
                dut.a_in.value = a
                dut.b_in.value = b
                waited = 0
                while True:
                    await ReadOnly()
                    if int(dut.ready.value):
                        break
                    await FallingEdge(dut.clk)
                    waited += 1
                    assert waited <= MAX_DIV_LATENCY, f"{name}: no result after {waited} cycles"
                exp = expected(f3, a, b, word)
                got = int(dut.result.value)
                assert got == exp, f"{name} {a:#x}, {b:#x}: got {got:#x} exp {exp:#x}"
                exp_lat = div_latency(f3, a, b, word)
                assert waited == exp_lat, f"{name} {a:#x}/{b:#x}: latency {waited}, expected {exp_lat}"
                await Timer(1, unit="ns")             # leave the ReadOnly phase
                dut.advance.value = 1                 # instruction leaves EX
                await FallingEdge(dut.clk)
                dut.advance.value = 0
                dut.valid.value = 0
                await FallingEdge(dut.clk)
