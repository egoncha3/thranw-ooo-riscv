"""Unit test: rv64_branch_unit for all six conditions."""

import random

import cocotb
from cocotb.triggers import Timer


def s64(v):
    return v - (1 << 64) if v >> 63 else v


CONDS = {
    0b000: lambda a, b: a == b,
    0b001: lambda a, b: a != b,
    0b100: lambda a, b: s64(a) < s64(b),
    0b101: lambda a, b: s64(a) >= s64(b),
    0b110: lambda a, b: a < b,
    0b111: lambda a, b: a >= b,
}
CORNERS = [0, 1, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0xFFFF_FFFE,
           0x7FFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, (1 << 64) - 1, (1 << 64) - 2]


@cocotb.test()
async def branch_conditions(dut):
    rng = random.Random(5)
    vecs = [(a, b) for a in CORNERS for b in CORNERS]
    vecs += [(x, x) for x in (rng.getrandbits(64) for _ in range(100))]
    vecs += [(rng.getrandbits(64), rng.getrandbits(64)) for _ in range(1000)]
    for f3, fn in CONDS.items():
        for a, b in vecs:
            dut.funct3.value = f3
            dut.a.value = a
            dut.b.value = b
            await Timer(1, unit="ns")
            assert int(dut.taken.value) == int(fn(a, b)), f"f3={f3:03b} a={a:#x} b={b:#x}"
