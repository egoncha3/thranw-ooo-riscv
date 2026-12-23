"""Unit test: rv64_rvc_expand (RV64C), exhaustively against the reference ISS expander.

Every 16-bit value whose low bits are not 2'b11 is applied; the RTL must
produce the ISS expansion, or 32'h0 where the ISS says illegal/reserved.
"""

import os

import cocotb
from cocotb.triggers import Timer

from iss import rvc_expand

FPU = os.environ.get("RVC_FPU") == "1"


@cocotb.test()
async def rvc_exhaustive(dut):
    checked = legal = 0
    for c in range(1 << 16):
        if c & 3 == 3:
            continue
        dut.c.value = c
        await Timer(1, unit="ns")
        got = int(dut.inst.value)
        exp = rvc_expand(c, FPU)
        exp = 0 if exp is None else exp
        assert got == exp, f"c={c:#06x}: rtl {got:#010x}, iss {exp:#010x}"
        checked += 1
        legal += exp != 0
    dut._log.info("checked %d encodings (%d legal)", checked, legal)
