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

    own = filling = 0                                          # a refill beat came in, a cycle ago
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
        seen["refill for a later store, while another line comes in"] += i(c.pf_turn) and i(c.go1) and not i(c.pf_hw) and filling
        assert not (i(c.pf_turn) and not i(c.pf_hw) and own), "a later store is looked up as the oldest one's data comes in"
        filling = i(c.fill_valid)
        own = filling and i(c.p1_mm) and i(c.f_line) == i(c.p1_line)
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
        # ---- lines that stores overwrite completely
        new = i(c.go) and i(c.go_new)
        seen["line that isn't read"] += new
        seen["line that isn't read, no free MSHR"] += new and not i(c.free_v)
        seen["line that isn't read replaces a dirty one"] += new and i(c.go_dirty)
        seen["store waits for the rest of its line"] += i(m.st_soon)
        seen["store has waited long enough for the rest of its line"] += i(m.sb_cnt) and not i(m.sb_pop) and i(m.st_late) == 15 and i(m.run_n) and i(m.sb_cnt) == i(m.run_n)
        seen["store in a line that needn't be asked for again"] += i(m.pf_skip)
        if new:                                   # four stores at the head, in ascending order, and nothing else fills a line
            head, depth = i(m.sb_head), len(m.sb_line)
            addr, be = i(m.sb_addr), i(m.sb_be)
            first = [(addr >> 29 * ((head + k) % depth) & (1 << 29) - 1, be >> 8 * ((head + k) % depth) & 0xFF) for k in range(4)]
            assert i(m.sb_cnt) >= 4 and first == [(4 * i(c.go_line) + k, 0xFF) for k in range(4)], "a line isn't read, but not overwritten either"
        # ---- the second lane's loads, stores, branches and jumps
        if i(core.ex_adv) and i(core.ex0_valid) and i(core.ex1_valid) and not i(core.irq_take):
            fail = i(core.exc) or i(core.d_miss)
            if i(core.ex_m1):
                assert not (i(core.ex0_reg_we) and i(core.ex1_reg_we) and i(core.ex0_rd) == i(core.ex1_rd)), "both lanes write one register, and swap"
                assert not i(core.ex0_mem) and not i(core.ex_c1), "two for the memory pipe, or one for both"
                seen["lane 1: load"] += i(core.commit1) and i(core.ex1_mem_re)
                seen["lane 1: store"] += i(core.commit1) and i(core.ex1_mem_we)
                seen["lane 1: load or store behind a branch or jump"] += i(core.commit1) and (i(core.ex0_branch) or i(core.ex0_jal) or i(core.ex0_jalr))
                seen["lane 1: load or store traps"] += i(core.x_exc)
                seen["lane 1: load or store needs a page walk"] += i(core.x_walk)
                seen["lane 1: load or store on the wrong path"] += i(core.x_sq)
                seen["lane 1: load or store on the wrong path would fail"] += i(core.x_sq) and bool(fail)
            if i(core.ex_c1):
                assert not i(core.ex0_branch) and not i(core.ex0_jal) and not i(core.ex0_jalr), "two for the branch unit"
                seen["lane 1: branch"] += i(core.commit1) and i(core.ex1_branch)
                seen["lane 1: jump"] += i(core.commit1) and (i(core.ex1_jal) or i(core.ex1_jalr))
                seen["lane 1: call"] += i(core.commit1) and i(core.ex1_reg_we) and i(core.ex1_rd) == 1
                seen["lane 1: branch or jump mispredicted"] += i(core.commit1) and i(core.mispredict1)
                seen["lane 1: branch or jump beside a load or store"] += i(core.commit1) and i(core.ex0_mem)
                seen["lane 1: branch or jump beside MUL or DIV"] += i(core.commit1) and i(core.ex0_muldiv)
                seen["lane 1: mispredicted, but the load or store beside it traps"] += i(core.mispredict1) and i(core.x_exc)
                seen["lane 1: mispredicted, but the load or store beside it needs a page walk"] += i(core.mispredict1) and i(core.x_walk)
            if i(core.ex_s2):
                seen["two SD"] += i(core.commit1)
                seen["two SD: in two pages, or uncached"] += i(core.x_split)
                assert not i(core.commit1) or i(core.mem_va) >> 12 == i(core.alu1_y) >> 12, "two SD with one address check in two pages"
        if i(m.sb_push) and i(m.m1_st2):
            seen["two SD: store buffer had two places left"] += i(m.sb_cnt) == len(m.sb_line) - 2
            seen["two SD in two lines"] += not i(m.same_line2)
            for n in (2, 3):
                seen[f"two SD: line complete after {n}"] += i(m.run_n) == n and ((n == 3 and i(m.run_on)) or (n == 2 and i(m.run_on) and i(m.run_on2)))
        seen["two SD: only one place left in the store buffer"] += i(m.m1_st) and i(m.m1_st2) and i(m.sb_cnt) == len(m.sb_line) - 1
        seen["operand wait"] += i(core.ex_opwait)
        seen["late write, lane 0"] += i(core.take0)
        seen["late write, lane 1"] += i(core.take1)


class PrefetchModel:
    """What the I$ prefetcher must have as candidate, cycle by cycle. A mistake there makes no
    program wrong, only slower, so no other test would see it.

    Every line looked up is noted. A miss is stored under the line looked up BACK lines before it
    (1024 places, 8-bit tag), and usable by lookups from the third cycle after it on; a lookup that
    finds an entry has its line waiting three cycles later."""

    ENTRIES, BACK = 1024, 4

    def __init__(self, next_lines: int) -> None:
        self.next_lines = next_lines
        self.table: dict[int, tuple[int, int]] = {}
        self.writes: list[tuple] = []             # (first lookup cycle that sees it, trigger, line)
        self.found: dict[int, int] = {}           # cycle: line
        self.past = [0] * (self.BACK + 1)
        self.t = 0
        self.hurried = False
        self.wait = self.cand = None              # the jump target that waits; the candidate
        self.base = self.n = 0                    # the last line looked up, the next line in turn

    @classmethod
    def place(cls, line: int) -> tuple[int, int]:
        return (line ^ line >> 10) % cls.ENTRIES, (line >> 11 ^ line >> 19) & 0xFF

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
            model = PrefetchModel(i(u.PREFETCH))
            if i(u.pf_n):                     # reset ended just before this edge: one cycle wasn't seen
                model.step(1, i(u.pf_base), i(u.m_v) != 0, 1)
        model.check(i(u.jp_v), i(u.jp_line), i(u.pf_v), i(u.pf_line))
        model.step(i(u.look), i(u.line), i(u.start), i(u.pf_next))
        seen["jump target of a line left at once for a far one"] += model.hurried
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
