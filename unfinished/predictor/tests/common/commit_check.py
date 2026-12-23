"""Commit checking: replay an RTL commit log on the reference ISS.

sim.run_program(..., commit_log=True) returns every committed instruction
(pc, encoding, register write, store). check_commits runs the ISS on the
same image, compares each instruction it retires with the next RTL commit,
and fails at the first difference with the commits leading up to it.
Interrupts the RTL took are replayed at the same instruction.
"""

from __future__ import annotations

from iss import RV64

IRQ_BIT = 1 << 63


TOHOST = 0xF000_0000


def until_tohost(commits: list[list[int]]) -> list[list[int]]:
    """The log up to the store that ended the test (the testbench may log a
    commit or two after it; the ISS stops right there)."""
    for i, c in enumerate(commits):
        if c[4] == TOHOST and c[5] & 1 and c[6] & 0xFFFF_FFFF:
            return commits[:i + 1]
    return commits


def check_commits(name: str, image: bytes, res: dict) -> RV64:
    irqs = [tuple(t) for t in res["traps"] if t[0] & IRQ_BIT]
    res = dict(res, commits=until_tohost(res["commits"]))
    iss = RV64(image, irq_schedule=irqs, rtl_commits=res["commits"])
    ref = iss.run()
    iss.result = ref
    assert ref.tohost == res["tohost"], f"{name}: ISS ended with TOHOST={ref.tohost}"
    assert iss.commit_idx == len(res["commits"]), \
        f"{name}: RTL committed {len(res['commits'])} instructions, ISS {iss.commit_idx}"
    return iss
