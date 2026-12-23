"""Checks the predictor checkpoint wiring on the running core.

A wrong checkpoint index or recovery only costs cycles, so no program result
shows it. This monitor records every fetch group as it is checkpointed and
then checks, each cycle:
  * every instruction in EX (both lanes) carries the checkpoint of the group
    its first parcel came from, and the right "after" bit
  * after a redirect, history and RAS top / count are those of the
    redirecting instruction, plus its real outcome if it mispredicted
  * a fetch group advances them by its prediction, and not at all for a fault
    parcel or the second half of a straddling instruction
"""

from __future__ import annotations

from collections import Counter

from cocotb.triggers import ReadOnly, RisingEdge

RAS_DEPTH = 4
GHR, PATH = 0xFFF, 3                                     # history: 12 bits, 3 per indirect jump


class Groups:
    """Every fetch group as it was checkpointed: (block, offset of a branch
    predicted not taken, predictor state before it)."""

    def __init__(self, fetch) -> None:
        self.f, self.b = fetch, fetch.u_bpu
        self.groups: dict[int, tuple] = {}

    def state(self) -> tuple[int, int, int]:
        return int(self.b.ghr.value), int(self.b.top.value), int(self.b.cnt.value)

    def check(self, pc: int, ck: int, after: int, who: str) -> bool:
        """The instruction at pc carries the checkpoint of its group and the
        right "after" bit; returns that bit."""
        g = self.groups[ck]
        want = g[1] is not None and (pc >> 1) & 3 > g[1]
        assert g[0] == pc >> 3 and after == want, \
            f"{who} pc={pc:#x}: checkpoint {ck} is of block {g[0] << 3:#x}, after={after}"
        return want

    def recovered(self, ck: int, after: int, jump=None, seen: Counter | None = None) -> tuple[int, int, int]:
        """Predictor state after a redirect by an instruction of group ck; jump
        = (kind, taken, rd, rs1, target) if it was a mispredicted jump or branch."""
        seen = Counter() if seen is None else seen
        ghr, top, cnt = self.groups[ck][2]
        kind, taken, rd, rs1, target = jump or (None,) * 5
        indirect = kind == "jalr" and rs1 != rd if rd in (1, 5) else kind == "jalr" and rs1 not in (1, 5)
        if kind == "branch":                             # (one bit per group: replaces "after")
            ghr = (ghr << 1 | taken) & GHR
        elif indirect:
            ghr = (ghr << PATH | (target >> 2) % (1 << PATH)) & GHR
            seen["indirect"] += 1
        elif after:
            ghr = (ghr << 1) & GHR
        if jump:
            if kind == "branch":
                seen["branch outcome"] += 1
            elif rd in (1, 5):
                top, cnt = (top + 1) % RAS_DEPTH, min(cnt + 1, RAS_DEPTH)
                seen["call"] += 1
            elif kind == "jalr" and rs1 in (1, 5) and cnt:
                top, cnt = (top - 1) % RAS_DEPTH, cnt - 1
                seen["return"] += 1
        return ghr, top, cnt

    def push(self, seen: Counter | None = None):
        """Record the group fetched this cycle, if any; returns the predictor
        state expected after it, and a label."""
        f, b = self.f, self.b
        i = lambda h: int(h.value)  # noqa: E731
        if not i(f.push) or i(f.redirect):
            return None
        ghr, top, cnt = state = self.state()
        taken = i(b.pred_taken)
        follows = (taken or i(b.pred_nt)) and not i(f.pend) and i(f.f_fault) == 0
        nt = i(b.pred_off) if follows and not taken else None
        self.groups[i(f.ck_id)] = (i(f.pc) >> 3, nt, state)
        if seen is not None:
            seen["straddle"] += i(f.pend)
        if follows:
            kind = i(b.k)                                # branch, jump, return, call
            if kind == 0:
                ghr = (ghr << 1 | taken) & GHR
            elif i(b.ind):
                ghr = (ghr << PATH | (i(b.pred_target) >> 2) % (1 << PATH)) & GHR
            elif i(b.nt_before):                         # the other way's branch, before this jump
                ghr = (ghr << 1) & GHR
            if kind == 0:
                pass
            elif kind == 2 and cnt:
                top, cnt = (top - 1) % RAS_DEPTH, cnt - 1
            elif kind == 3:
                top, cnt = (top + 1) % RAS_DEPTH, min(cnt + 1, RAS_DEPTH)
        return (ghr, top, cnt), f"fetch at pc={i(f.pc):#x}"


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
        for lane, valid, pc, ck, after in (
                (0, core.ex0_valid, core.ex0_pc, core.ex0_ck, core.ex0_after),
                (1, core.ex1_valid, core.ex1_pc, core.ex1_ck, core.ex1_after)):
            if i(valid):
                seen["after"] += g.check(i(pc), i(ck), i(after), f"lane {lane}")
                seen["instructions"] += 1
        seen["illegal, predicted to jump"] += i(core.x_exc) and i(core.ex0_illegal) and i(core.ex0_pt)
        if i(core.ex_redirect):
            # EX empty: the end of a walk, or a trap found earlier. Otherwise lane 0
            # unless only lane 1 redirects
            x = not i(core.ex0_valid)
            one = not x and not i(core.lane0_redirect) and not i(core.x_fail)
            pc, ck, after = (core.x_pc, core.x_ck, core.x_after) if x else \
                (core.ex1_pc, core.ex1_ck, core.ex1_after) if one else \
                (core.ex0_pc, core.ex0_ck, core.ex0_after)
            ck = i(ck)
            seen["redirect lane 1" if one else "redirect lane 0"] += 1
            if one and g.groups[ck][2] != g.groups[i(core.ex0_ck)][2]:
                seen["lane 1 in another group"] += 1
            jump = None
            if not one and i(core.mispredict0):
                kind = "branch" if i(core.ex0_branch) else "jalr" if i(core.ex0_jalr) else \
                    "jal" if i(core.ex0_jal) else None
                jump = kind and (kind, i(core.jump_taken), i(core.ex0_rd), i(core.ex0_rs1), i(core.jump_target))
            recovery = (g.recovered(ck, i(after), jump, seen),
                        f"recovery at pc={i(pc):#x}")
        pushed = g.push(seen)
        if expect is None:                               # (push never coincides with a redirect)
            expect = pushed
