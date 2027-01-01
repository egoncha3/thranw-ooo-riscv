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
        seen["miss waits for write-back"] += (i(c.m_v) & ~i(c.m_sent) & i(c.m_wb)) != 0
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


class PrefetchModel:
    """What the I$ prefetcher must have as candidate, cycle by cycle. A mistake there makes no
    program wrong, only slower, so no other test would see it.

    Every line looked up is noted. A miss is stored under the line looked up BACK lines before it
    (1024 places, 8-bit tag; 7 with two sides: bit 27 of a line), and usable by lookups from the third cycle after it on; a lookup that
    finds an entry has its line waiting three cycles later."""

    ENTRIES, BACK = 1024, 4

    def __init__(self, next_lines: int, sides: bool = False) -> None:
        self.tag = 0x7F if sides else 0xFF
        self.next_lines = next_lines
        self.table: dict[int, tuple[int, int]] = {}
        self.writes: list[tuple] = []             # (first lookup cycle that sees it, trigger, line)
        self.found: dict[int, int] = {}           # cycle: line
        self.past = [0] * (self.BACK + 1)
        self.t = 0
        self.hurried = False
        self.wait = self.cand = None              # the jump target that waits; the candidate
        self.base = self.n = 0                    # the last line looked up, the next line in turn

    def place(self, line: int) -> tuple[int, int]:
        line %= 1 << 27
        if self.tag == 0x7F:
            return (line ^ line >> 10) % self.ENTRIES, (line >> 12 ^ line >> 20) & self.tag
        return (line ^ line >> 10) % self.ENTRIES, (line >> 11 ^ line >> 19) & self.tag

    def check(self, jp_v: int, jp_line: int, pf_v: int, pf_line: int) -> None:
        self.wait = self.found.pop(self.t, self.wait)
        assert (jp_line if jp_v else None) == self.wait, ("jump target", jp_v, hex(jp_line), self.wait)
        assert (pf_line if pf_v else None) == self.cand, ("candidate", pf_v, hex(pf_line), self.cand)

    def step(self, look: int, line: int, start: int, done: int) -> None:
        """What happens in this cycle; `done`: there was no candidate, or it is dealt with."""
        while self.writes and self.writes[0][0] <= self.t:
            _, trigger, target = self.writes.pop(0)
            index, tag = self.place(trigger)
            self.table[index] = tag, target
        # (a lookup that found something, and in the next cycle one of a line with another tag)
        self.hurried = bool(look) and self.t + 2 in self.found and self.place(line)[1] != self.place(self.past[-1])[1]
        if look:
            self.past = self.past[1:] + [line]
            index, tag = self.place(line)
            if self.table.get(index, (None,))[0] == tag:
                self.found[self.t + 3] = self.table[index][1]
            self.base, self.n, self.cand = line, 2, line + 1 if self.next_lines and line % 128 != 127 else None
        elif done:
            self.cand, self.wait = self.wait, None
            if self.cand is None and 0 < self.n <= self.next_lines and self.base % 128 + self.n < 128:
                self.cand, self.n = self.base + self.n, self.n + 1
        if start:
            self.writes.append((self.t + 3, self.past[0], self.past[-1]))
        self.t += 1


async def icache(dut, f, seen: Counter) -> None:
    """The same for the I$ of the fetch unit `f`, on either core."""
    u = f.u_icache
    model = None
    asked = None                              # the page looked up in the second-level I-TLB
    t2 = f.g_itlb2.u_itlb2 if int(f.ITLB2.value) else None
    sides = int(u.SETS.value) > 128
    on_side: dict[int, int] = {}              # line: the side it was last found on
    jump = queued = renewed = False           # the prefetch candidate is a jump target; one was waiting last cycle

    def i(h):
        return int(h.value)

    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n):
            continue
        assert bin(i(u.h)).count("1") <= 1, "a line is in the I$ twice"
        if model is None:
            model = PrefetchModel(i(u.PREFETCH), sides)
            if i(u.pf_n):                     # reset ended just before this edge: one cycle wasn't seen
                model.step(1, i(u.pf_base), i(u.m_v) != 0, 1)
        model.check(i(u.jp_v), i(u.jp_line), i(u.pf_v), i(u.pf_line))
        model.step(i(u.look), i(u.line), i(u.start), i(u.pf_next))
        seen["jump target of a line left at once for a far one"] += model.hurried
        want = i(u.fetch_req)
        assert not (want and i(u.inv_busy)), "fetch asks the I$ while it is being emptied"
        flying = i(u.m_v)
        if want and i(u.pg_sel):
            lines, width = i(u.m_line), len(u.m_line.value) // len(u.m_v.value)
            there = sum(1 << k for k in range(len(u.m_v.value)) if flying >> k & 1 and lines >> width * k & (1 << width) - 1 == i(u.line))
            assert i(u.m_hit) == there, ("the line looked up is on its way, or isn't", there, i(u.m_hit))
        if sides and want and i(u.hit):
            side, line = divmod(i(u.line), 1 << 27)
            seen["a line on the other side, too"] += on_side.get(line, side) != side
            on_side[line] = side
        seen["miss"] += i(u.start)
        seen["prefetch starts"] += i(u.pf_go)
        seen["fetch from a line being refilled"] += i(u.fetch_req) and i(u.hit) and not i(u.h)
        seen["fetch waits for a line on its way"] += want and i(u.m_hit) != 0 and not i(u.hit)
        seen["miss waits: no free MSHR"] += want and not i(u.hit) and not i(u.m_hit) and not i(u.free_v)
        seen["miss waits: set being refilled"] += want and not i(u.hit) and not i(u.m_hit) and i(u.m_same) != 0
        seen["miss waits: prefetch goes first"] += want and not i(u.hit) and not i(u.m_hit) and i(u.pf_go)
        seen["prefetch waits: set being refilled"] += i(u.pf_v) and not i(u.pf_there) and i(u.pf_same) != 0
        jump = queued or (jump and i(u.pf_v) and not renewed)
        seen["jump prefetch starts"] += jump and i(u.pf_go)
        seen["jump target already there"] += jump and i(u.pf_v) and i(u.pf_there)
        seen["jump target waits for a candidate"] += i(u.jp_v) and not i(u.pf_next)
        seen["jump target waits for a new line"] += i(u.jp_v) and i(u.look)
        seen["jump target in another page"] += jump and i(u.pf_go) and i(u.pf_line) >> 7 != i(u.pf_base) >> 7
        queued, renewed = i(u.jp_v) and i(u.pf_next) and not i(u.look), i(u.look) or i(u.pf_next)
        if t2 is not None:
            look, late = i(t2.s1), i(t2.s2)
            if look:
                asked = i(t2.vpn_q)
            assert not i(t2.none) or asked == i(t2.vpn), "a page walk for a page the second-level I-TLB wasn't asked for"
            seen["I-TLB: found in the second level"] += i(t2.hit)
            seen["I-TLB: not there either"] += late and not i(t2.same) and not i(t2.stop)
            seen["I-TLB: another page in its place"] += late and i(t2.rd_v) and not i(t2.same)
            seen["I-TLB: superpage in the second level"] += i(t2.hit) and i(t2.h_level) != 0
            seen["I-TLB: redirect during the lookup"] += (look or late) and i(t2.stop)
        seen["next line already there"] += i(u.pf_v) and i(u.pf_there)
        seen["last line of a page"] += want and i(u.line) & 127 == 127
        seen["fetch outside RAM"] += i(f.fpush) and i(f.f_fault) == 1 and not i(f.redirect)
        seen["invalidation waits for a refill"] += i(u.inv_pending) and flying != 0
        seen["hit in the victim's way before it is overwritten"] += i(u.fetch_req) and i(u.hit) and any(
            flying >> k & 1 and i(u.m_way) >> k * len(u.h.value) & i(u.h) and not i(u.m_hit) >> k & 1
            and i(u.m_same) >> k & 1 for k in range(len(u.m_v.value)))
