"""Unit test: rv64_lsu store lane formatting and load extraction."""

import random

import cocotb
from cocotb.triggers import Timer

LOADS = {0b000: (1, True), 0b001: (2, True), 0b010: (4, True), 0b011: (8, False),
         0b100: (1, False), 0b101: (2, False), 0b110: (4, False)}
MASK = (1 << 64) - 1


def sx(v, bits):
    return ((v ^ (1 << (bits - 1))) - (1 << (bits - 1))) & MASK


@cocotb.test()
async def lsu_loads(dut):
    rng = random.Random(3)
    dut.store_data.value = 0
    for _ in range(300):
        dword = rng.getrandbits(64)
        for f3, (size, signed) in LOADS.items():
            for lo in range(0, 8, size):          # aligned offsets only
                dut.funct3.value = f3
                dut.addr_lo.value = lo
                dut.rdata.value = dword
                await Timer(1, unit="ns")
                raw = (dword >> (8 * lo)) & ((1 << (8 * size)) - 1)
                exp = sx(raw, 8 * size) if signed else raw
                got = int(dut.load_data.value)
                assert got == exp, f"f3={f3:03b} lo={lo} dword={dword:#x}: {got:#x} != {exp:#x}"


@cocotb.test()
async def lsu_stores(dut):
    rng = random.Random(4)
    dut.rdata.value = 0
    for _ in range(300):
        data = rng.getrandbits(64)
        for f3, size in ((0b000, 1), (0b001, 2), (0b010, 4), (0b011, 8)):
            for lo in range(0, 8, size):
                dut.funct3.value = f3
                dut.addr_lo.value = lo
                dut.store_data.value = data
                await Timer(1, unit="ns")
                exp_be = ((1 << size) - 1) << lo
                be = int(dut.be.value)
                wdata = int(dut.wdata.value)
                assert be == exp_be, f"size={size} lo={lo}: be={be:08b} exp {exp_be:08b}"
                # The enabled lanes must carry the low bytes of store_data
                for lane in range(8):
                    if be >> lane & 1:
                        got_b = (wdata >> (8 * lane)) & 0xFF
                        exp_b = (data >> (8 * (lane - lo))) & 0xFF
                        assert got_b == exp_b, f"size={size} lo={lo} lane {lane}"
