"""Shadow model of the out-of-order core's bookkeeping.

A leaked physical register, a stale checkpoint or a store-queue pointer that
is off by one may cost performance or fail much later. This monitor follows
every dispatch, commit and squash and checks each cycle:
  * the rename table is the architectural one plus the instructions in flight
  * every physical register is in exactly one place: architectural, in flight
    or free; p0 is never handed out
  * ROB, store queue and checkpoint counts match what is in flight
  * after a redirect the predictor's history and return stack are those of
    the redirecting instruction (see bp_monitor.py)
It also counts corner cases, so a test can assert that they all happen.
"""

from __future__ import annotations

from collections import Counter, deque

from cocotb.triggers import ReadOnly, RisingEdge

from bp_monitor import Groups

EVENTS = [
    "ROB full", "issue queue full", "store queue full", "no checkpoint",
    "store waits in the store queue", "three issued", "two committed", "two stores committed",
    "mispredict", "mispredict, older branch in flight", "mispredict squashes load in lookup",
    "mispredict squashes missed load", "mispredict squashes divide", "mispredict squashes page walk",
    "mispredict squashes exception", "mispredict squashes system instruction",
    "flush squashes missed load", "exception", "interrupt", "interrupt, 16+ in flight",
    "jump predicted, not a jump", "wakeup cancelled", "operand from load align stage",
    "load covered by store queue", "load partly in store queue", "missed load keeps forwarded bytes",
    "load retries", "load waits for store data", "load passes a store without address",
    "memory instruction passes an older one", "memory-order violation", "load run again",
    "load held for store addresses", "retry when oldest: page walk", "retry when oldest: special access",
    "retry after store data", "older exception replaces younger",
    "store data from load align stage", "store data before its address", "late load",
    "four misses in flight", "load passed by younger ALU op", "divide waits for write port",
    "dispatch behind a CSR instruction", "CSR instruction with finished ones behind it", "CSR operand read before it is the oldest",
    "CSR instruction waits for the write port", "interrupt while a CSR instruction waits", "CSR write squashes what is behind it",
    "CSR instruction goes alone: it did squash before", "mispredict behind a waiting CSR instruction",
    "atomic passes committed stores", "atomic waits for a store to the same doubleword", "atomic with rl waits for the stores",
    "line that isn't read", "line that isn't read, no free MSHR", "line that isn't read replaces a dirty one",
    "whole line written again while its old data goes to memory",
    "store waits until the whole line has committed", "store has waited long enough for the rest of the line",
    "load in a new line that isn't all written",
    "copy", "copy of x0", "copy of a copy", "copy back into its source", "copy, its source written behind it in the group",
    "read by way of a copy", "copy decoded together with its reader", "copy read in its group", "copy's source written in the same group",
    "squash brings back a copy", "squash takes back a copy", "flush forgets copies",
    "atomic waits for the stores before a FENCE", "atomic's line asked for ahead", "atomic reads beside a refill", "atomic waits for the bank that a refill writes",
    "special access", "special access waits for a page walk", "flush waits for a page walk", "load-miss queue full", "TLB flush during a squashed walk",
    "store gets its address while a load stays in lookup", "load stays in lookup, its result wanted",
    "dispatch needs the last cycle's wakeup", "only the first of two decoded instructions dispatched",
    "fetch marker decoded in the second slot",
    "mispredict squashes branch in EX", "older branch in EX behind a mispredict",
    "mispredict squashes fetch outside RAM",
    "load and store address in one cycle", "store goes back to the first port", "store's base from load align stage",
    "early read found by the store port", "early read in lookup found by the store port",
    "store address finds its data there", "store address and data in one cycle",
    "store address arrives with a load for the same doubleword",
    "mispredict squashes a store in the store port", "store address during a special access",
    "early read found by the first port", "early read in lookup found by the first port", "store address through the first port",
    "first port: store address finds its data there", "first port: store address before its data",
    "first port: store address and data in one cycle", "first port: store address while a load stays in lookup",
    "load covered just as it could wait for its line",
    "first port: ... for the same doubleword", "first port: an older load has read the same bytes",
    "history overrules bimodal counter", "indirect target by history", "new tagged entry", "straddler's target looked up",
]
WIDE_EVENTS = [                        # with three instructions per cycle
    "three dispatched", "three committed", "three stores committed", "four issued", "all issue ports busy",
    "third instruction needs the first's result", "third instruction needs the second's result",
    "third writes the register the first two write", "only the first two of three decoded instructions dispatched",
    "second branch waits for the next cycle", "two arrive behind one that stays", "one arrives behind two that stay",
    "fetch marker behind two instructions",
    "third commit behind the last checkpoint", "mispredict keeps an older instruction of the same three",
]
FP_EVENTS = [                          # with F and D, in programs that use them
    "mispredict squashes FP operation", "mispredict squashes FP divide", "flush squashes FP operation",
    "MUL held back for an FP result", "FP divide waits for write port", "FP divide waits for FP divide",
    "FP result and FP dispatch in one cycle", "five FP operations in flight", "third operand from load align stage",
    "two FP instructions committed", "FP flags of both lanes",
    "decoded before the CSR instruction that decides if it is legal",
]


def fields(v: int, w: int, n: int) -> list[int]:
    return [v >> (w * i) & ((1 << w) - 1) for i in range(n)]


def copy_sources(inst: list[int]) -> list[tuple[int, int]]:
    """What the second and third instruction of a group read, {rs1, rs2}: a copy's source in place of the copy, if
    nothing between writes either of them. (Every rd field counts as written.)"""
    def source(w: int) -> int | None:                  # of a copy: addi rd, rs1, 0 or add rd, x0, rs2
        if w >> 7 & 31 and not w >> 12 & 7:
            if w & 0x7F == 0x13 and not w >> 20:
                return w >> 15 & 31
            if w & 0x7F == 0x33 and not w >> 25 and not w >> 15 & 31:
                return w >> 20 & 31
        return None

    def read(r: int, before: list[int]) -> int:
        for n, w in enumerate(reversed(before)):       # (the nearest copy counts, and isn't followed further)
            if source(w) is not None and w >> 7 & 31 == r:
                between = [x >> 7 & 31 for x in before[len(before) - n:]]
                return r if {r, source(w)} & set(between) else source(w)
        return r
    return [(read(w >> 15 & 31, inst[:s]), read(w >> 20 & 31, inst[:s])) for s, w in enumerate(inst) if s]


async def monitor(dut, seen: Counter) -> None:
    c = dut.g_ooo.u_core
    rn, iq, lsu, bpu = c.u_rename, c.u_iq, c.u_lsu, c.u_fetch.u_bpu
    dc = lsu.u_dcache
    groups = Groups(c.u_fetch)

    def i(h):
        return int(h.value)

    n_w = len(c.fire.value)            # instructions per cycle
    ck_w, pw = len(c.q_ck.value) // n_w, len(c.d_new.value) // n_w
    n_iq, n_sq = len(iq.v.value), 1 << (len(c.sq_tail.value) - 1)
    n_wk = len(c.wq_v.value)
    rb = len(c.h0.value)               # bits of a ROB index
    n_rob = 1 << (len(c.rob_head.value) - 1)
    n_arch = len(rn.rat.value) // pw   # 32, or 64 with floating point
    n_phys = n_arch + n_rob
    fp = c.g_fp if n_arch == 64 else None
    rob: deque = deque()               # [rob index, writes, rd, new, old, is_store, is_cf, resolved,
                                       # cycle of dispatch]
    arat = list(range(n_arch))
    rat = list(range(n_arch))
    expect_bp = None
    new_line = None
    after_kill, was = False, []
    last_group = None
    idle = 0                           # cycles that an atomic waits without a reason
    fenced = 0                         # committed stores in the queue from before the last FENCE
    early: set = set()                 # loads that the stores of the last cycle prove wrong
    off_ram = False                    # fetch has stopped at an address that isn't RAM
    irq_bit = 1 << 63
    cycle = 0

    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n):
            continue
        cycle += 1

        # ---------------------------------------------------- check the state
        assert fields(i(rn.arat), pw, n_arch) == arat, "architectural rename table"
        assert fields(i(rn.rat), pw, n_arch) == rat, "rename table"
        cp_rd, cp_of = fields(i(rn.rd_q), pw, 32), fields(i(rn.of_q), 5, 32)
        assert cp_rd == [rat[o] for o in cp_of] and cp_of[0] == 0, "map of the copies"
        copies = [r for r in range(32) if cp_of[r] != r]
        ring, head = fields(i(rn.ring), pw, n_rob), i(rn.head)
        free = n_rob - (head - i(rn.chead)) % (2 * n_rob)
        assert free >= n_rob - len(rob), "registers run out before the ROB does (dispatch counts on it)"
        frees = [ring[(head + k) % n_rob] for k in range(free)]
        live = arat + [e[3] for e in rob if e[1]]
        assert sorted(frees + live) == list(range(n_phys)), "a physical register is lost or in two places"
        assert arat[0] == 0 and rat[0] == 0
        assert (i(c.rob_tail) - i(c.rob_head)) % (2 * n_rob) == len(rob), "ROB count"
        assert (i(c.sq_tail) - i(lsu.sq_cmt)) % (2 * n_sq) == sum(e[5] for e in rob), "store queue count"
        assert bin(i(c.ck_v)).count("1") == sum(e[6] and not e[7] for e in rob), "checkpoints in use"
        # A finished store has its address and its data. (Not one that faults, and nothing behind that will commit)
        av, dv, done, pos = i(lsu.sq_av), i(lsu.sq_dv), i(c.rb_done), i(lsu.sq_cmt)
        for e in rob:
            if i(c.ex_v) and e[0] == i(c.ex_rob):
                break
            if e[5]:
                assert not done >> e[0] & 1 or (av & dv) >> pos % n_sq & 1, "store finished without address or data"
                pos += 1
        if expect_bp is not None:
            got = groups.state()
            assert got == expect_bp[0], f"{expect_bp[1]}: predictor state {got}, expected {expect_bp[0]}"
            expect_bp = None

        # What is found out a cycle ahead and kept: ages, who waits for the load in
        # the lookup stage, which stores have its address
        idx = {e[0]: k for k, e in enumerate(rob)}      # position by ROB index
        v, rows, before = i(iq.v), fields(i(iq.older), n_iq, n_iq), 0
        robs = fields(i(iq.rob), rb, n_iq)
        for g in sorted((g for g in range(n_iq) if v >> g & 1), key=lambda g: idx.get(robs[g], 999)):
            assert rows[g] & v == before, "ages in the issue queue"
            before |= 1 << g
        want = i(lsu.m1_d) if i(lsu.lk_v) else 0
        waits = 0
        for src, bits in ((iq.s1, iq.l1), (iq.s2, iq.l2), (iq.s3, iq.l3)):
            now = sum(1 << g for g, s in enumerate(fields(i(src), pw, n_iq)) if want and s == want)
            assert (i(bits) ^ now) & v == 0, "sources that wait for the load in the lookup stage"
            waits |= now & v
        same = [a == i(lsu.m1_addr) >> 3 for a in fields(i(lsu.sq_addr), 29, n_sq)]
        # (without a load in the lookup stage nobody looks at the answer)
        assert not i(lsu.m1_v) or i(lsu.sq_same) == sum(1 << k for k, s in enumerate(same) if s), "store-queue addresses"
        stays = i(lsu.m1_v) and not i(lsu.m1_gone)
        seen["store gets its address while a load stays in lookup"] += stays and bool(i(lsu.a_go_st) or i(lsu.b_go))
        seen["load stays in lookup, its result wanted"] += i(lsu.ln_hold) and waits != 0

        # -------------------------------------------- what this cycle will do
        kill, flush, fire, commit = i(c.kill), i(c.flush), i(c.fire), i(c.commit)
        h0 = i(c.h0)
        k0 = idx.get(i(c.y0_rob)) if i(c.y0_v) else None
        inside = lambda r: idx.get(r, 999) > (k0 if k0 is not None else 999)  # noqa: E731

        issued = i(c.i_v)
        seen["three issued"] += issued & 7 == 7
        seen["four issued"] += issued & 0x17 == 0x17
        seen["all issue ports busy"] += issued == 0x1F
        seen["memory instruction passes an older one"] += i(c.i_v) >> 2 & 1 and \
            idx.get(i(c.old_rob), 999) < idx.get(i(c.i_rob) >> 2 * rb & (n_rob - 1), -1)
        if i(c.wbm_v):                 # (the slot may have a new owner that waits for something else)
            e = rob[idx[i(c.wbm_rob)]] if i(c.wbm_rob) in idx else None
            assert e and e[3 if e[1] else 1] == i(c.wbm_d), "a load's result for another instruction"
        if i(c.i_v) >> 2 & 1 and i(iq.amo) >> i(c.i_ix) & 1:
            assert i(c.i_rob) >> 2 * rb & (n_rob - 1) == i(c.old_rob), "an atomic passes a memory instruction that isn't done"
        seen["memory-order violation"] += bool(i(c.viol) & sum(1 << e[0] for e in rob))
        # (the store's look at the load table comes in the cycle after it got its address)
        assert {e[0] for e in rob if i(c.viol) >> e[0] & 1} == {r for r in early if r in idx}, "loads that read too early, and no others"
        early = set()                  # loads that read before the stores that get their addresses now
        # Stores still take the first AGU after the second one gave them back. Rarely, so it is counted
        if i(lsu.a_go_st):
            pa, be, age = i(lsu.pa) >> 3, i(lsu.a_be), idx.get(i(lsu.a_rob), 999)
            hits = [k for k, (a, m) in enumerate(zip(fields(i(lsu.lt_addr), 29, n_rob), fields(i(lsu.lt_be), 8, n_rob)))
                    if i(lsu.lt_v) >> k & 1 and a == pa and m & be and idx.get(k, -1) > age]
            seen["early read found by the first port"] += hits != []
            if i(lsu.iq_lk_done) and i(lsu.m1_addr) >> 3 == pa and i(lsu.m1_be) & be and idx.get(i(lsu.m1_rob), -1) > age:
                hits.append(i(lsu.m1_rob))
                seen["early read in lookup found by the first port"] += 1
            early |= set(hits)
            seen["first port: an older load has read the same bytes"] += any(
                i(lsu.lt_v) >> k & 1 and a == pa and m & be and idx.get(k, 999) < age
                for k, (a, m) in enumerate(zip(fields(i(lsu.lt_addr), 29, n_rob), fields(i(lsu.lt_be), 8, n_rob))))
            ax = i(lsu.ax)
            seen["store address through the first port"] += 1
            seen["first port: store address finds its data there"] += i(lsu.sq_dv) >> ax & 1
            seen["first port: store address before its data"] += not i(lsu.sq_dv) >> ax & 1
            seen["first port: store address and data in one cycle"] += i(lsu.sd_v) and i(lsu.sd_ix) == ax
            seen["first port: store address while a load stays in lookup"] += stays
            seen["first port: ... for the same doubleword"] += stays and i(lsu.m1_addr) >> 3 == pa
        if i(lsu.b_go):
            assert not i(lsu.sq_av) >> i(lsu.bx) & 1, "a store gets a second address"
            assert idx.get(i(lsu.b_rob)) is not None and rob[idx[i(lsu.b_rob)]][5], "address for something that isn't a store in flight"
            pa, be, age = i(lsu.b_pa) >> 3, i(lsu.b_be), idx[i(lsu.b_rob)]
            hits = [k for k, (a, m) in enumerate(zip(fields(i(lsu.lt_addr), 29, n_rob), fields(i(lsu.lt_be), 8, n_rob)))
                    if i(lsu.lt_v) >> k & 1 and a == pa and m & be and idx.get(k, -1) > age]
            seen["early read found by the store port"] += hits != []
            if i(lsu.iq_lk_done) and i(lsu.m1_addr) >> 3 == pa and i(lsu.m1_be) & be and idx.get(i(lsu.m1_rob), -1) > age:
                hits.append(i(lsu.m1_rob))
                seen["early read in lookup found by the store port"] += 1
            early |= set(hits)
            seen["load and store address in one cycle"] += i(lsu.a_go_ld)
            seen["store's base from load align stage"] += i(lsu.b_o1) >> 1 & 1
            seen["store address finds its data there"] += i(lsu.sq_dv) >> i(lsu.bx) & 1
            seen["store address and data in one cycle"] += i(lsu.sd_v) and i(lsu.sd_ix) == i(lsu.bx)
            seen["store address arrives with a load for the same doubleword"] += i(lsu.a_go_ld) and i(lsu.pa) >> 3 == pa
            seen["store address during a special access"] += i(lsu.sp_busy)
        if n_w == 3 and not i(c.redirect):
            fe = c.u_fetch
            seen["fetch marker behind two instructions"] += i(fe.b_ok) and i(fe.g_c.lo_v) and i(fe.g_c.lo_fl) and i(c.n_stay) == 0
        seen["store goes back to the first port"] += i(lsu.iq_b_retry)
        seen["load run again"] += i(c.rp_take)
        todo = i(iq.todo) & i(iq.ready) & ~i(iq.fl) & ~i(iq.may)
        seen["load held for store addresses"] += bool(todo & i(iq.wt) & ~i(iq.st) & ~i(iq.amo) & ~i(iq.ho) & ~i(iq.hd))
        seen["retry when oldest: page walk"] += i(lsu.a_retry) and i(lsu.need_walk)
        seen["retry when oldest: special access"] += i(lsu.a_retry) and not i(lsu.need_walk)
        seen["retry after store data"] += i(lsu.m1_retry)
        seen["older exception replaces younger"] += i(c.lsu_exc) and i(c.ex_v) and i(c.ag_age) < i(c.ex_age) \
            and not (kill and i(c.ex_age) > i(c.kill_age))
        seen["store data from load align stage"] += i(lsu.sd_v) and i(lsu.sd_o) >> 1 & 1
        seen["store data before its address"] += i(lsu.sd_v) and not i(lsu.sd_done)
        seen["two committed"] += commit == 3
        seen["three committed"] += commit == 7
        seen["two stores committed"] += i(c.c_store) == 2
        seen["three stores committed"] += i(c.c_store) == 3
        seen["three dispatched"] += fire == 7
        q_v = i(c.q_valid)
        seen["only the first two of three decoded instructions dispatched"] += q_v == 7 and fire == 3
        seen["second branch waits for the next cycle"] += fire != 0 and not i(c.sy_v) and any(
            i(c.d_cf) & q_v & ~fire & 1 << k and i(c.d_cf) & fire for k in range(1, n_w) if fire == (1 << k) - 1)
        if n_w == 3 and not i(c.redirect):
            stay = bin(q_v & ~fire).count("1")
            seen["two arrive behind one that stays"] += stay == 1 and i(c.pop) == 2
            seen["one arrives behind two that stay"] += stay == 2 and i(c.pop) == 1
        if fire == 7:
            news = fields(i(c.d_new), pw, 3)
            srcs = [fields(i(h), pw, 3)[2] for h in (c.d_s1, c.d_s2)]
            wr = i(c.d_rdwe)
            seen["third instruction needs the first's result"] += bool(wr & 1) and news[0] in srcs
            seen["third instruction needs the second's result"] += bool(wr & 2) and news[1] in srcs
            seen["third writes the register the first two write"] += wr == 7 and \
                len(set(fields(i(c.d_ard), 6 if n_arch == 64 else 5, 3))) == 1
        if commit == 7:
            seen["third commit behind the last checkpoint"] += bool(rob[1][6]) and not rob[2][6]
        if i(c.q_valid) & 1 and not fire and not i(c.redirect) and not i(c.sy_v):
            sys0 = i(c.d_sys) & 1
            seen["ROB full"] += i(c.rob_free) == 0
            seen["issue queue full"] += not sys0 and i(c.iq_space) == 0
            seen["store queue full"] += bool(i(c.d_st) & 1) and i(c.sq_free) == 0
            seen["no checkpoint"] += bool(i(c.d_cf) & 1) and not i(c.ck_free_v)
        if i(c.sy_v) and i(c.sy_bg):
            seen["dispatch behind a CSR instruction"] += bool(fire)
            seen["CSR instruction with finished ones behind it"] += i(c.sy_commit) and i(c.rb_done) >> (h0 + 1) % n_rob & 1 \
                and (i(c.rob_tail) - i(c.rob_head)) % (2 * n_rob) > 1
            seen["CSR operand read before it is the oldest"] += i(c.sy_rd) and not i(c.sy_head)
            seen["CSR instruction waits for the write port"] += i(c.sy_st) == 1 and i(c.p3_busy)
            seen["interrupt while a CSR instruction waits"] += i(c.irq_take)
        seen["CSR write squashes what is behind it"] += i(c.sy_chg)
        seen["CSR instruction goes alone: it did squash before"] += fire & 1 and i(c.d_sys) & i(c.d_bg) & i(c.d_wait) & 1
        seen["store waits in the store queue"] += i(lsu.st_req) and not i(lsu.st_ack)
        lk, qv = i(lsu.m1_v) and not i(lsu.m1_ptw), i(lsu.q_v) & ~i(lsu.q_ptw)
        q_rob = fields(i(lsu.q_rob), rb, 8)
        if lk:
            mask, need = i(lsu.fw_mask), (1 << (1 << (i(lsu.m1_f3) & 3))) - 1      # (of the result's bytes)
            seen["load in a new line that isn't all written"] += new_line == i(lsu.m1_addr) >> 5 and n_cmt > 0 and mask != 0
            seen["load covered by store queue"] += i(lsu.covered)
            seen["load partly in store queue"] += bool(mask & need) and not i(lsu.covered)
            seen["missed load keeps forwarded bytes"] += bool(mask & need) and i(lsu.dc_wait)
            seen["load covered just as it could wait for its line"] += i(lsu.covered) and i(lsu.dc_wait0)
            seen["load retries"] += not i(lsu.m1_acc) and not i(lsu.fw_block)
            seen["load waits for store data"] += i(lsu.fw_block)
            if i(lsu.iq_lk_done):
                n_older = (i(lsu.m1_sq) - i(lsu.sq_head)) % (2 * n_sq)
                av, hd = i(lsu.sq_av), i(lsu.sq_head)
                seen["load passes a store without address"] += any(
                    not av >> ((hd + k) % n_sq) & 1 for k in range(n_older))
            if not i(lsu.lk_hit):
                seen["wakeup cancelled"] += any(
                    i(iq.pk_v) >> p & 1 and not i(c.i_v) >> p & 1 for p in range(5) if p != 3) and not (kill or flush)
        seen["operand from load align stage"] += bool(i(c.i_v) & (i(c.i_s1_ld) | i(c.i_s2_ld)))
        seen["late load"] += i(lsu.late_v) and i(lsu.late_ok) and not i(lsu.late_ptw)
        seen["four misses in flight"] += i(dc.m_v) == 15
        seen["load passed by younger ALU op"] += any(
            i(c.x1_v) >> a & 1 and qv >> k & 1 and idx.get(q_rob[k], 999) < idx.get(r, -1)
            for a, r in enumerate(fields(i(c.x1_rob), rb, n_w - 1)) for k in range(8))
        seen["divide waits for write port"] += i(c.dv_v) and i(c.dv_ready) and i(c.mu_v)
        seen["special access"] += i(lsu.a_go_sp)
        n_cmt = (i(lsu.sq_cmt) - i(lsu.sq_head)) % (2 * n_sq)
        if i(lsu.a_amo) and not i(lsu.a_fence) and i(lsu.a_head) and not i(lsu.sp_busy) and i(lsu.a_ready) and not i(lsu.a_cbo) and n_cmt:
            addr = fields(i(lsu.sq_addr), 29, n_sq)
            same = any(addr[(i(lsu.sq_head) + k) % n_sq] == i(lsu.pa) >> 3 and not i(lsu.sq_nop) >> (i(lsu.sq_head) + k) % n_sq & 1
                       for k in range(n_cmt))
            if i(lsu.a_go_sp):
                assert not same, "an atomic passes a store to the same doubleword"
                assert not i(lsu.a_rl), "an atomic with rl passes a store"
                assert not fenced, "an atomic passes a store from before a FENCE"
                seen["atomic passes committed stores"] += 1
            else:
                near = any(addr[(i(lsu.sq_head) + k) % n_sq] & 511 == i(lsu.pa) >> 3 & 511 for k in range(n_cmt))
                idle = 0 if near or fenced or i(lsu.a_rl) or i(lsu.m1_v) or i(lsu.m2_v) or i(lsu.pt_busy) else idle + 1
                assert idle <= 3, "an atomic waits for nothing"
                seen["atomic waits for a store to the same doubleword"] += same
                seen["atomic with rl waits for the stores"] += i(lsu.a_rl)
                seen["atomic waits for the stores before a FENCE"] += bool(fenced) and not i(lsu.a_rl) and not same
        else:
            idle = 0
        if i(lsu.a_go_sp) and not i(lsu.a_amo):
            assert not n_cmt, "a special access passes stores"
        # A line that isn't read: the four oldest stores must be all of it, and committed
        if i(dc.go) and i(dc.go_new):
            four = [(i(lsu.sq_head) + k) % n_sq for k in range(4)]
            addr, be = fields(i(lsu.sq_addr), 29, n_sq), fields(i(lsu.sq_be), 8, n_sq)
            assert n_cmt >= 4 and [addr[k] for k in four] == [(addr[four[0]] & ~3) + k for k in range(4)] and \
                all(be[k] == 255 and not i(lsu.sq_nop) >> k & 1 for k in four), "a line is not read, but not all of it is written"
            seen["line that isn't read"] += 1
            new_line = i(dc.go_line)
            seen["line that isn't read, no free MSHR"] += i(dc.m_v) == 15
            seen["line that isn't read replaces a dirty one"] += i(dc.go_dirty)
        if i(lsu.st_req) and not i(lsu.st_ack):
            seen["store waits until the whole line has committed"] += i(lsu.st_soon)
            seen["whole line written again while its old data goes to memory"] += (
                i(dc.p1_req) and i(dc.p1_new) and i(dc.p1_wbh) and i(dc.p1_h) == 0 and not i(dc.p1_mm))
            seen["store has waited long enough for the rest of the line"] += i(lsu.st_line) and i(lsu.st_late) == 7
        if i(dc.pf_hw) and i(lsu.am_asked):
            assert i(dc.alt_line) == i(lsu.am_line), "asks for another line than the atomic's"
        seen["atomic's line asked for ahead"] += i(dc.go) and not i(dc.go0) and i(dc.pf_hw) and i(lsu.am_asked)
        if i(dc.state) & 7 == 5:
            seen["atomic reads beside a refill"] += i(dc.m_v) != 0
            seen["atomic waits for the bank that a refill writes"] += i(dc.amo_clash)
        fenced = n_cmt if i(lsu.a_go_fn) else fenced
        fenced -= bool(fenced) and i(lsu.sq_pop)
        seen["special access waits for a page walk"] += i(lsu.pt_busy) and i(lsu.a_ready) and i(lsu.a_sp) and i(c.old_rob) == i(lsu.a_rob)
        seen["flush waits for a page walk"] += i(lsu.pt_busy) and i(lsu.fl_req) and not i(lsu.fl_busy)
        seen["only the first of two decoded instructions dispatched"] += q_v & 3 == 3 and fire == 1
        seen["fetch marker decoded in the second slot"] += any(
            q_v >> k & 1 and (i(c.q_refetch) >> k & 1 or i(c.q_fault) >> 2 * k & 3) for k in range(1, n_w))
        if fire and i(c.wq_v):
            last = {q for k, q in enumerate(fields(i(c.wq_tag), pw, n_wk)) if i(c.wq_v) >> k & 1}
            src = [s for h in (c.d_s1, c.d_s2) for k, s in enumerate(fields(i(h), pw, n_w)) if fire >> k & 1]
            seen["dispatch needs the last cycle's wakeup"] += any(s in last and not i(c.prdy) >> s & 1 for s in src)
        seen["load-miss queue full"] += not i(lsu.lq_room)
        seen["TLB flush during a squashed walk"] += i(c.tlb_flush) and i(lsu.pt_busy)

        if fp is not None:
            fs_v, fs_rob = i(c.fs_v), fields(i(c.fs_rob), rb, 5)
            in_pipe = [r for k, r in enumerate(fs_rob) if fs_v >> k & 1]
            want_mul = i(iq.v) & i(iq.ready)
            seen["five FP operations in flight"] += fs_v == 31
            seen["MUL held back for an FP result"] += not i(c.mul_ok) and any(
                want_mul >> k & 1 and i(iq.kmul) >> k & 1 for k in range(n_iq))
            seen["FP divide waits for FP divide"] += i(fp.fd_busy) and any(
                want_mul >> k & 1 and i(iq.kfdiv) >> k & 1 for k in range(n_iq))
            seen["decoded before the CSR instruction that decides if it is legal"] += i(c.sy_v) and i(c.sy_csr) \
                and i(c.q_valid) & 1 and (i(c.d_fst) | i(c.d_frm)) & 1
            seen["FP divide waits for write port"] += i(fp.fd_done) and not i(c.fd_fin)
            seen["third operand from load align stage"] += i(c.x0_v) and i(c.x0_fp) and i(c.x0_o3) >> 1 & 1
            seen["FP result and FP dispatch in one cycle"] += i(c.fp_v) and bool(i(c.d_fp) & fire)
            seen["two FP instructions committed"] += commit & 3 == 3 and i(c.rb_fp) >> h0 & 1 and \
                i(c.rb_fp) >> (h0 + 1) % n_rob & 1
            seen["FP flags of both lanes"] += sum(f != 0 for f in fields(i(c.c_fl), 5, n_w)) > 1
            if kill:
                seen["mispredict squashes FP operation"] += any(inside(r) for r in in_pipe)
                seen["mispredict squashes FP divide"] += i(fp.fd_busy) and inside(i(c.fd_rob))
            seen["flush squashes FP operation"] += flush and in_pipe != []
        if i(c.redirect):
            seen["mispredict squashes fetch outside RAM"] += off_ram and kill
            off_ram = False
        elif i(c.u_fetch.fpush) and i(c.u_fetch.f_fault) == 1:
            off_ram = True
        seen["illegal, predicted to jump"] += i(c.sy_trap) and i(c.sy_illegal) and i(c.sy_pt)
        if kill:
            seen["mispredict"] += 1
            seen["mispredict squashes branch in EX"] += i(c.x0_v) and i(c.x0_cf) and not i(c.x0_live)
            seen["older branch in EX behind a mispredict"] += i(c.x0_live) and i(c.x0_cf)
            # (squashed from inside a group: what was dispatched together with the branch stays or goes by age)
            seen["mispredict keeps an older instruction of the same three"] += k0 > 0 and rob[k0 - 1][8] == rob[k0][8]
            seen["mispredict, older branch in flight"] += any(
                e[6] and not e[7] for e in list(rob)[:k0])
            seen["mispredict squashes a store in the store port"] += i(lsu.b_v) and inside(i(lsu.b_rob))
            seen["mispredict squashes load in lookup"] += lk and inside(i(lsu.m1_rob))
            seen["mispredict squashes missed load"] += any(qv >> k & 1 and inside(q_rob[k]) for k in range(8))
            seen["mispredict squashes divide"] += i(c.dv_v) and not i(c.dv_dead) and inside(i(c.dv_rob))
            seen["mispredict squashes page walk"] += i(lsu.pt_busy) and i(lsu.pt_own) and i(lsu.a_kill)
            seen["mispredict squashes exception"] += i(c.ex_v) and inside(i(c.ex_rob))
            seen["mispredict squashes system instruction"] += i(c.sy_v) and i(c.sy_young)
            seen["mispredict behind a waiting CSR instruction"] += i(c.sy_v) and not i(c.sy_young)
        if flush:
            seen["flush squashes missed load"] += qv != 0
            if i(c.trap):
                irq = i(c.cause) & irq_bit
                seen["interrupt" if irq else "exception"] += 1
                seen["interrupt, 16+ in flight"] += bool(irq) and len(rob) >= 16
            seen["jump predicted, not a jump"] += i(c.fa_pend)

        # --------------------------------------------------------- predictor
        redirect = i(c.redirect)
        if redirect:
            ck = i(c.bp_rec_ck)
            # whose checkpoint it must be: the instruction fetch restarts at or behind
            pc = i(c.sy_pc) if i(c.sy_chg) else (i(c.fa_pc) if i(c.fa_pend) and not i(c.trap) else i(c.hpc)) if flush else \
                i(c.sy_pc) if i(c.sy_go) else i(c.y0_pc)
            if not (flush and i(c.fa_pend)):
                groups.check(pc, ck, "redirect")
            expect_bp = (groups.recovered(ck, pc, None if not kill or flush else (
                "branch" if i(c.y0_branch) else "jalr" if i(c.y0_jalr) else "jal",
                i(c.y0_taken), i(c.y0_rd), i(c.y0_rs1), i(c.y0_target))), f"recovery at pc={pc:#x}")
        for s in range(n_w):
            if fire >> s & 1:
                groups.check(i(c.q_pc) >> (64 * s) & (1 << 64) - 1, fields(i(c.q_ck), ck_w, n_w)[s],
                             f"dispatch slot {s}")
                seen["instructions"] += 1
        pushed = groups.push(seen)
        if expect_bp is None:
            expect_bp = pushed

        # ------------------------------------------------- update the model
        if k0 is not None:
            rob[k0][7] = True
        for s in range(n_w):
            if commit >> s & 1:
                e = rob.popleft()
                assert e[0] == (h0 + s) % n_rob
                if e[1]:
                    assert arat[e[2]] == e[4], "previous register of a commit"
                    arat[e[2]] = e[3]
        seen["flush forgets copies"] += flush and copies != []
        if kill:
            was = copies
        elif after_kill:
            seen["squash brings back a copy"] += any(r not in was for r in copies)
            seen["squash takes back a copy"] += any(r not in copies for r in was)
        after_kill = kill
        if flush:
            assert not commit
            rob.clear()
            rat = list(arat)
        elif kill:
            assert not fire
            while rob[-1][0] != i(c.kill_rob):
                rob.pop()
            rat = list(arat)
            for e in rob:
                if e[1]:
                    rat[e[2]] = e[3]
        else:
            rds, news, olds = (fields(i(h), w, n_w) for h, w in ((c.d_ard, 6 if n_arch == 64 else 5), (c.d_new, pw), (c.d_old, pw)))
            we, st, cf, sy = i(c.d_rdwe), i(c.d_st), i(c.d_cf), i(c.d_sys)
            tail = i(c.rob_tail)
            cps, cp2, co = i(c.d_cp), i(c.d_cp2), fields(i(rn.co), 5, n_w)
            s1, s2 = (fields(i(h), 6 if n_arch == 64 else 5, n_w) for h in (c.d_rs1, c.d_rs2))
            k1, k2 = (sum(i(rn.g_src[s].k1 if k == 1 else rn.g_src[s].k2) << s for s in range(n_w)) for k in (1, 2))
            p1, p2 = fields(i(c.d_s1), pw, n_w), fields(i(c.d_s2), pw, n_w)
            # Decoded together with a copy: fetch hands over the copy's source. (Without that the results stay right)
            nv = i(c.n_valid)
            if nv >> 1 & 1 and (ni := i(c.n_inst)) != last_group:
                last_group = ni
                insts = fields(ni, 32, n_w)
                x1, x2 = fields(i(c.x_rs1), 5, n_w), fields(i(c.x_rs2), 5, n_w)
                for s, want in enumerate(copy_sources(insts), 1):
                    if nv >> s & 1:
                        assert (x1[s], x2[s]) == want, f"slot {s} of {[hex(x) for x in insts]} reads {x1[s], x2[s]}, not {want}"
                        for got, r in zip(want, (insts[s] >> 15 & 31, insts[s] >> 20 & 31)):
                            seen["copy decoded together with its reader"] += got != r
            wrote = {}                     # registers that slots before write: do they copy?
            for s in range(n_w):
                if fire >> s & 1:
                    for r, k in ((s1[s], k1), (s2[s], k2)):
                        if r and r < 32:
                            seen["read by way of a copy"] += r in copies and r not in wrote and not k >> s & 1
                            seen["copy's source written in the same group"] += r in copies and r not in wrote and k >> s & 1
                            seen["copy read in its group"] += wrote.get(r, False)
                    if cps >> s & 1:
                        r = s2[s] if cp2 >> s & 1 else s1[s]
                        seen["copy"] += 1
                        seen["copy of x0"] += co[s] == 0
                        seen["copy of a copy"] += co[s] not in (r, rds[s])
                        seen["copy back into its source"] += co[s] == rds[s]
                        seen["copy, its source written behind it in the group"] += any(
                            fire >> t & 1 and we >> t & 1 and rds[t] == co[s] != rds[s] for t in range(s + 1, n_w))
                    if we >> s & 1:
                        wrote[rds[s]] = cps >> s & 1
            for s in range(n_w):
                if fire >> s & 1:
                    w = we >> s & 1
                    for r, p in ((s1[s], p1[s]), (s2[s], p2[s])):          # (else it may be freed before it is read)
                        assert p == rat[r] or (r < 32 and p in rat), "source register that isn't mapped any more"
                    rob.append([(tail + s) % n_rob, w, rds[s], news[s], olds[s], (st >> s & 1),
                                cf >> s & 1, False, cycle])
                    if w:
                        assert olds[s] == rat[rds[s]]
                        rat[rds[s]] = news[s]


async def profile(dut, seen: Counter) -> None:
    """Where dispatch slots go (W per cycle): used, or the first reason the
    next instruction couldn't go. OOO_PROFILE=1 runs it on any program."""
    c = dut.g_ooo.u_core

    def i(h):
        return int(h.value)

    n_w = len(c.fire.value)
    recovering = False                 # from a mispredict until instructions arrive
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n):
            continue
        fire = i(c.fire)
        n = bin(fire).count("1")
        seen["slots"] += n_w
        seen["used"] += n
        redirect = i(c.redirect)
        recovering = (recovering or redirect) and not (fire and not redirect)
        if n == n_w:
            continue
        s = n                          # the slot that didn't go
        bit = lambda h: i(h) >> s & 1  # noqa: E731
        if redirect or (s == 0 and recovering and not i(c.q_valid) & 1):
            why = "redirect"
        elif not i(c.q_valid) >> s & 1:
            why = "fetch"
        elif i(c.sy_v) or bit(c.d_sys):
            why = "system instruction"
        elif i(c.rob_free) <= s:
            why = "ROB full"
        elif i(c.iq_space) <= s:
            why = "issue queue full"
        elif bit(c.d_st) and i(c.sq_free) <= s:
            why = "store queue full"
        elif bit(c.d_cf) and not i(c.ck_free_v):
            why = "no checkpoint"
        elif bit(c.d_cf) and i(c.d_cf) & (1 << s) - 1:
            why = "two branches"
        else:
            why = "other"
        seen[why] += n_w - n
