"""Counts how often the memory pipe's corner cases happen (rv64_dmem and the
D$ under it), so a test can assert that it really exercises them."""

from __future__ import annotations

from collections import Counter

from cocotb.triggers import ReadOnly, RisingEdge


async def monitor(dut, seen: Counter) -> None:
    core = dut.g_ino.u_core
    m, c = core.u_dmem, core.u_dmem.u_dcache

    def i(h):
        return int(h.value)

    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n):
            continue
        if i(m.lk):
            mask = i(m.fw_mask) & i(m.lk_be)
            seen["load covered by store buffer"] += i(m.covered)
            seen["load partly in store buffer"] += bool(mask) and not i(m.covered)
            seen["late load keeps forwarded bytes"] += bool(mask) and i(m.dc_wait)
            seen["load joins a refill"] += i(m.dc_wait) and i(c.p0_mm)
            seen["load from a line being refilled"] += i(c.ld_early) and i(m.dc_hit)
            seen["load takes a beat off the bus"] += i(c.ld_byp)
            seen["load retries"] += i(m.m2_retry)
        seen["late load overwritten"] += i(m.m2_late) and i(core.m2a_valid) and i(core.m2_over)
        seen["store buffer full"] += i(m.m1_st) and i(m.sb_full)
        seen["store waits for the bank"] += i(c.st_hit) and i(c.st_clash)
        seen["two misses in flight"] += i(c.m_v) == 3
        seen["store starts a miss"] += i(c.go1) and i(c.state) == 0
        seen["atomic starts a miss"] += i(c.go1) and i(c.state) != 0
        seen["dirty victim"] += i(c.go) and i(c.go_dirty)
        seen["miss waits for write-back"] += i(c.wb_v) and i(c.ld_req) and i(c.p0_line) == i(c.wb_line)
        seen["operand wait"] += i(core.ex_opwait)
        seen["late write, lane 0"] += i(core.take0)
        seen["late write, lane 1"] += i(core.take1)
