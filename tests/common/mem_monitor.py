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
        seen["two misses in flight"] += bin(i(c.m_v)).count("1") >= 2
        seen["refill for a later store"] += i(c.pf_turn) and i(c.go1)
        seen["later store's line already there or on its way"] += i(c.pf_done) and not i(c.go1)
        seen["store starts a miss"] += i(c.go1) and i(c.state) == 0
        seen["atomic starts a miss"] += i(c.go1) and i(c.state) != 0
        seen["dirty victim"] += i(c.go) and i(c.go_dirty)
        seen["miss waits for write-back"] += i(c.ld_req) and i(c.p0_wbh)
        seen["write-back queue full"] += i(c.ld_req) and i(c.p0_vd) and i(c.wb_full) and not i(c.ld_hit)
        seen["several write-backs in flight"] += bin(i(c.wb_v)).count("1") > i(c.wb_todo) + 1
        if hasattr(m, "g_dpf"):
            p = m.g_dpf.u_dpf
            seen["prefetch starts"] += i(c.pf_hw) and i(c.go1)
            seen["prefetch: line already there"] += i(c.pf_hw) and (i(c.p1_h) != 0 or i(c.p1_mm))
            seen["prefetch can't start"] += i(c.pf_hw) and not i(c.p1_h) and not i(c.p1_mm) and not i(c.go1)
            seen["prefetch waits for MSHRs"] += i(c.hp_req) and not i(c.two_free)
            seen["prefetch goes before a store"] += i(c.hp_go) and i(c.st_req)
            seen["prefetch forgotten: cache control, atomic, device"] += i(p.clear) and i(p.q_v) != 0
            seen["prefetch forgotten: queue full"] += i(p.push) and i(p.q_v) >> i(p.q_wr) & 1
            line = i(c.hp_line)
            assert not i(c.pf_hw) or 0x8000_0000 <= 32 * line < 0xF000_0000, f"prefetch from {32 * line:#x}"
            if i(c.hp_go):
                assert bin(i(c.m_v)).count("1") <= len(c.m_v) - 2, "a prefetch takes the last free MSHR"
                assert not i(c.sp_req), "a prefetch goes before cache control, an atomic or a device access"
            assert not i(c.pf_done) or i(c.p1_line) == i(c.pf_addr) >> 5, "a later store's line counts as fetched, but another was looked up"
        seen["operand wait"] += i(core.ex_opwait)
        seen["late write, lane 0"] += i(core.take0)
        seen["late write, lane 1"] += i(core.take1)


async def icache(dut, f, seen: Counter) -> None:
    """The same for the I$ of the fetch unit `f`, on either core."""
    u = f.u_icache

    def i(h):
        return int(h.value)

    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n):
            continue
        assert bin(i(u.h)).count("1") <= 1, "a line is in the I$ twice"
        want = i(u.fetch_req)
        assert not (want and i(u.inv_busy)), "fetch asks the I$ while it is being emptied"
        flying = i(u.m_v)
        seen["miss"] += i(u.start)
        seen["prefetch starts"] += i(u.pf_go)
        seen["fetch from a line being refilled"] += i(u.fetch_req) and i(u.hit) and not i(u.h)
        seen["fetch waits for a line on its way"] += want and i(u.m_hit) != 0 and not i(u.hit)
        seen["miss waits: no free MSHR"] += want and not i(u.hit) and not i(u.m_hit) and not i(u.free_v)
        seen["miss waits: set being refilled"] += want and not i(u.hit) and not i(u.m_hit) and i(u.m_same) != 0
        seen["miss waits: prefetch goes first"] += want and not i(u.hit) and not i(u.m_hit) and i(u.pf_go)
        seen["prefetch waits: set being refilled"] += i(u.pf_v) and not i(u.pf_there) and i(u.pf_same) != 0
        seen["next line already there"] += i(u.pf_v) and i(u.pf_there)
        seen["last line of a page"] += want and i(u.line) & 127 == 127
        seen["fetch outside RAM"] += i(f.fpush) and i(f.f_fault) == 1 and not i(f.redirect)
        seen["invalidation waits for a refill"] += i(u.inv_pending) and flying != 0
        seen["hit in the victim's way before it is overwritten"] += i(u.fetch_req) and i(u.hit) and any(
            flying >> k & 1 and i(u.m_way) >> k * len(u.h.value) & i(u.h) and not i(u.m_hit) >> k & 1
            and i(u.m_same) >> k & 1 for k in range(len(u.m_v.value)))
