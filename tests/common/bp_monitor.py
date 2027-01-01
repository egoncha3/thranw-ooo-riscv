"""Checks the predictor checkpoint wiring on the running core.

A wrong checkpoint index or recovery only costs cycles, so no program result
shows it. This monitor records every fetch group as it is checkpointed and
then checks, each cycle:
  * every instruction in EX (both lanes) carries the checkpoint of the group
    its first parcel came from
  * after a redirect, history and RAS top / count are those of the
    redirecting instruction, plus its real outcome if it mispredicted, and there is no
    lookup of the tagged tables for the next group
  * a fetch group advances them by its prediction, and not at all for a fault
    parcel or the second half of a straddling instruction. The tagged tables have been looked up
    with the group's index, or, behind such a second half, still with that of the group before
"""

from __future__ import annotations

from collections import Counter

from cocotb.triggers import ReadOnly, RisingEdge

PHR = (1 << 200) - 1                                     # path history: two bits per taken branch or jump


def path_bits(pc: int, target: int) -> int:
    return (pc >> 1 ^ target >> 1 ^ target >> 4) & 3


class Groups:
    """Every fetch group as it was checkpointed: (block, predictor state before it).
    State: history, RAS top and count, lookup for the group being fetched (None: there was none)."""

    def __init__(self, fetch) -> None:
        self.f, self.b = fetch, fetch.u_bpu
        self.depth = 1 << len(self.b.top)                # return stack entries
        self.groups: dict[int, tuple] = {}
        self.shift = (len(fetch.ic_blk.value) // 8).bit_length() - 1       # log2 of the bytes per block: 8 or 16

    def state(self) -> tuple:
        b = self.b
        return int(b.phr.value), int(b.top.value), int(b.cnt.value), int(b.lk.value) if int(b.lk_v.value) else None

    def check(self, pc: int, ck: int, who: str) -> None:
        """The instruction at pc carries the checkpoint of its group."""
        block = self.groups[ck][0]
        assert block == pc >> self.shift, f"{who} pc={pc:#x}: checkpoint {ck} is of block {block << self.shift:#x}"

    def recovered(self, ck: int, pc: int, jump=None, seen: Counter | None = None) -> tuple:
        """Predictor state after a redirect by the instruction at pc, of group ck; jump
        = (kind, taken, rd, rs1, target) if it was a mispredicted jump or branch."""
        seen = Counter() if seen is None else seen
        phr, top, cnt, _ = self.groups[ck][1]
        if jump:
            kind, taken, rd, rs1, target = jump
            if taken:
                phr = (phr << 2 | path_bits(pc, target)) & PHR
            if kind == "branch":
                seen["branch outcome"] += 1
                seen["branch not taken"] += not taken
            elif rd in (1, 5):
                top, cnt = (top + 1) % self.depth, min(cnt + 1, self.depth)
                seen["call"] += 1
            elif kind == "jalr" and rs1 in (1, 5) and cnt:
                top, cnt = (top - 1) % self.depth, cnt - 1
                seen["return"] += 1
        return phr, top, cnt, None

    def push(self, seen: Counter | None = None):
        """Record the group fetched this cycle, if any; returns the predictor
        state expected after it, and a label."""
        f, b = self.f, self.b
        i = lambda h: int(h.value)  # noqa: E731
        if not i(f.push) or i(f.redirect):
            return None
        phr, top, cnt, lk = state = self.state()
        fault, pc = i(f.f_fault) != 0, i(f.pc)
        self.groups[i(f.ck_id)] = (pc >> self.shift, state)
        if seen is not None:
            seen["straddle"] += i(f.pend)
            seen["straddler's target looked up"] += i(f.pend) and i(b.lk_v)
            seen["new tagged entry"] += i(b.want) and i(b.pick) != 0
        if not fault and not i(f.pend):
            lk = i(b.lk_nx)
            if i(b.pred_taken):
                kind = i(b.k)                            # branch, jump, return, call
                if seen is not None:
                    seen["history overrules bimodal counter"] += kind == 0 and not i(b.bc) >> (2 * i(b.pred_off) + 1) & 1
                    seen["indirect target by history"] += kind in (1, 3) and i(b.itt_hit) and \
                        i(b.tsel) != i(b.w_tgt) >> (38 * (i(b.sel).bit_length() - 1)) & ((1 << 38) - 1)
                phr = (phr << 2 | path_bits(i(b.pred_off) << 1, i(b.pred_target))) & PHR
                if kind == 2 and cnt:
                    top, cnt = (top - 1) % self.depth, cnt - 1
                elif kind == 3:
                    top, cnt = (top + 1) % self.depth, min(cnt + 1, self.depth)
        return (phr, top, cnt, lk), f"fetch at pc={pc:#x}"


async def monitor(dut, seen: Counter) -> None:
    core = dut.g_ino.u_core
    g = Groups(core.u_fetch)
    expect = None
    recovery = None                                      # (carried out a cycle after EX found it)

    def i(h):
        return int(h.value)

    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n):
            continue
        if expect is not None:
            got = g.state()
            assert got == expect[0], f"{expect[1]}: predictor state {got}, expected {expect[0]}"
            expect = None
        expect, recovery = recovery, None
        for lane, valid, pc, ck in (
                (0, core.ex0_valid, core.ex0_pc, core.ex0_ck),
                (1, core.ex1_valid, core.ex1_pc, core.ex1_ck)):
            if i(valid):
                g.check(i(pc), i(ck), f"lane {lane}")
                seen["instructions"] += 1
        seen["illegal, predicted to jump"] += i(core.x_exc) and i(core.ex0_illegal) and i(core.ex0_pt)
        if i(core.ex_redirect):
            # EX empty: the end of a walk, or a trap found earlier. Otherwise lane 0
            # unless only lane 1 redirects
            x = not i(core.ex0_valid)
            one = not x and not i(core.lane0_redirect) and not i(core.x_fail0)
            pc, ck = (core.x_pc, core.x_ck) if x else (core.ex1_pc, core.ex1_ck) if one else \
                (core.ex0_pc, core.ex0_ck)
            ck = i(ck)
            if x:
                g.check(i(pc), ck, "trap or walk")
            seen["redirect lane 1" if one else "redirect lane 0"] += 1
            if one and g.groups[ck][1][:3] != g.groups[i(core.ex0_ck)][1][:3]:   # (another state to go back to)
                seen["lane 1 in another group"] += 1
            jump = None
            if (one and i(core.ex_c1)) or (not one and i(core.mispredict0)):
                kind = "branch" if i(core.cc_branch) else "jalr" if i(core.cc_jalr) else \
                    "jal" if i(core.cc_jal) else None
                jump = kind and (kind, i(core.jump_taken), i(core.cc_rd), i(core.cc_rs1f), i(core.jump_target))
                seen["lane 1's own branch or jump"] += one
            recovery = (g.recovered(ck, i(pc), jump, seen),
                        f"recovery at pc={i(pc):#x}")
        pushed = g.push(seen)
        if expect is None:                               # (push never coincides with a redirect)
            expect = pushed
