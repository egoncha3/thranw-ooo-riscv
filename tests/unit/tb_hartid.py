"""mhartid is the parameter HARTID, and the other identification registers stay 0."""

import os

import cocotb
from cocotb.triggers import Timer


@cocotb.test()
async def hart_id(dut):
    for a in (0xF11, 0xF12, 0xF13, 0xF14, 0xF15):
        dut.addr.value = a
        await Timer(1, unit="ns")
        assert int(dut.rdata.value) == (int(os.environ["HART"]) if a == 0xF14 else 0), hex(a)
