"""Unit test: rv64_ldfmt, every load at every aligned place, with random data and byte masks."""

import random

import cocotb
from cocotb.triggers import Timer

from tb_lsu import LOADS, MASK, sx


@cocotb.test()
async def ldfmt_all(dut):
    rng = random.Random(7)
    for n in range(400):
        dword, mask = rng.getrandbits(64), 0xFF if n % 4 == 0 else rng.getrandbits(8)
        for f3, (size, signed) in LOADS.items():
            for lo in range(0, 8, size):
                for box in (0, 1) if f3 == 0b010 else (0,):
                    dut.funct3.value, dut.lo.value, dut.box.value = f3, lo, box
                    dut.data.value, dut.mask.value = dword, mask
                    await Timer(1, unit="ns")
                    raw = (dword >> (8 * lo)) & ((1 << (8 * size)) - 1)
                    want = raw | MASK >> 32 << 32 if box else sx(raw, 8 * size) if signed else raw
                    where = f"f3={f3:03b} lo={lo} box={box} data={dword:#x} mask={mask:#x}"
                    assert int(dut.fdata.value) == want, where
                    # a byte of the result is there if its source is: above the value the sign's byte, or nothing
                    have = [mask >> (lo + min(b, size - 1)) & 1 if b < size or (signed and not box) else 1 for b in range(8)]
                    assert int(dut.fmask.value) == sum(h << b for b, h in enumerate(have)), where
