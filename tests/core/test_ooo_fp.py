"""Floating point in the out-of-order core: wrong paths, the shared write port, timing.

What FP programs compute is checked by test_fp.py, on any core.
"""

from __future__ import annotations

import sys
from collections import Counter
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))
sys.path.insert(0, str(HERE))

import programs  # noqa: E402
import sim  # noqa: E402
from ooo_monitor import FP_EVENTS  # noqa: E402
from test_core import check_vs_iss, cycles_of  # noqa: E402

pytestmark = pytest.mark.skipif(not sim.OOO or not sim.FPU, reason="out-of-order core with F and D only")

SETUP = """
    li   x7, 3
    li   x9, 1
    fcvt.d.l f1, x7
    fcvt.d.l f2, x9
    fcvt.d.l f3, x7
    fmv.d.x f0, x0
    li   x29, 0x7FF0000000000001        # signalling NaN
    fmv.d.x f4, x29
    csrw fflags, x0
"""

FS_OFF_ON = SETUP + """
    li   x20, 6
    li   x6, 0x6000
    li   x10, -1
    li   x11, 1
1:
""" + "".join(f"""
    divu x13, x10, x11
    csrrc x12, mstatus, x6             # off: what is behind it is illegal, although it has been dispatched
    {op}
    divu x13, x10, x11
    csrrs x12, mstatus, x6
    fadd.d f11, f1, f3
    fmv.x.d x9, f11
    add  x8, x8, x9
""" for op in ("fadd.d f10, f1, f2", "fsd f1, 0(x31)", "fmv.x.d x9, f3", "csrr x9, fflags")) + """
    addi x20, x20, -1
    bnez x20, 1b
"""


def test_fp_switched_off_in_front():
    seen = check_vs_iss("fp_switched_off", programs.wrap(FS_OFF_ON, fp=True), fp=True, min_traps=24, bp_check=True)["ooo_seen"]
    assert seen["CSR write squashes what is behind it"] >= 4, dict(seen)


# Behind a branch that waits for a divide and goes the other way half the time: work
# that must leave nothing behind (registers, flags, the divider)
WRONG = {
    "flags": "    fdiv.d f10, f2, f0\n    fcvt.w.d x12, f10\n    feq.d x13, f4, f4\n",      # DZ, NV
    "pipe": "".join(f"    fmadd.d f{10 + k}, f1, f2, f{k % 4}\n" for k in range(8)),
    "divider": "    fsqrt.d f10, f1\n    fdiv.d f11, f1, f2\n    fdiv.s f12, f1, f2\n",
    "x results": "    feq.d x12, f1, f2\n    fmv.x.d x13, f1\n    fclass.d x14, f1\n    fcvt.l.d x15, f1\n",
    "loads": "    fld  f10, 0(x31)\n    fadd.d f10, f10, f1\n    fsd  f10, 8(x31)\n    flw  f11, 8(x31)\n",
}


def wrong_path(kind: str, rounds: int = 24) -> str:
    return SETUP + f"""
    li   x20, 0x2F6E2B1
    li   x21, {rounds}
1:  slli x22, x20, 13
    xor  x20, x20, x22
    srli x22, x20, 7
    xor  x20, x20, x22
    slli x22, x20, 17
    xor  x20, x20, x22
    fmul.d f14, f1, f3
    fadd.d f15, f14, f2
    andi x22, x20, 1
    divu x22, x22, x9
    bnez x22, 2f
{WRONG[kind]}
2:  fsub.d f13, f15, f2
    fmv.x.d x16, f13
    add  x17, x17, x16
    fadd.d f3, f3, f2
    csrrw x18, fflags, x0               # this round's flags
    addi x21, x21, -1
    bnez x21, 1b
"""


@pytest.mark.parametrize("kind", list(WRONG))
def test_wrong_path(kind):
    res = check_vs_iss(f"ooo_fp_wrong_{kind.replace(' ', '_')}", programs.wrap(wrong_path(kind), fp=True), bp_check=True, fp=True)
    assert res["ooo_seen"]["mispredict"] >= 6


def test_result_for_x0():
    """A compare, move or conversion into x0 writes nothing, but raises its flags, and
    must not get in the way of the ones around it."""
    body = SETUP + """
    li   x29, 0x7FF0000000000001        # signalling NaN
    fmv.d.x f5, x29
"""
    for k, op in enumerate(("feq.d x0, f5, f1", "fcvt.w.d x0, f5", "fmv.x.d x0, f1", "fclass.d x0, f1", "fcvt.l.d x0, f1")):
        body += f"""
    csrw fflags, x0
    {op}
    feq.d x5, f1, f1
    add  x6, x6, x5
    {op}
    {op}
    fmv.x.d x5, f1
    fcvt.w.d x7, f1
    {op}
    add  x6, x6, x5
    add  x8, x6, x7
    csrr x9, fflags
    slli x10, x10, 5
    add  x10, x10, x9
    add  x11, x0, {5 + k}
"""
    check_vs_iss("ooo_fp_x0_result", programs.wrap(body, fp=True), bp_check=True, fp=True)


def write_port() -> str:
    """Multiplies, integer divides and FP divides that finish while the FP pipe
    delivers: at every distance."""
    body = SETUP
    for gap in range(8):
        body += "    fdiv.s f20, f1, f2\n    divu x12, x7, x9\n"
        body += "".join(f"    fadd.d f{10 + k}, f1, f2\n" + ("    mul  x13, x7, x7\n    add  x14, x14, x13\n" if k == gap else "")
                        for k in range(8))
        body += f"    fsqrt.s f21, f1\n    fdiv.d f22, f1, f3\n    ld   x15, {8 * gap}(x31)\n    fld  f16, {8 * gap}(x31)\n" \
                "    fmadd.d f17, f1, f2, f16\n    fmv.x.d x16, f17\n    add  x17, x17, x16\n    add  x17, x17, x12\n"
    return body


def test_corner_cases():
    """All the corner cases that ooo_monitor counts for floating point do occur."""
    seen = Counter()

    def run(k, asm, **kw):
        seen.update(check_vs_iss(f"ooo_fp_corners_{k}", asm, bp_check=True, fp=True, **kw)["ooo_seen"])

    run("port", programs.wrap(write_port(), fp=True), mem_maxlat=0)
    for k in range(3):
        run(f"rand{k}", programs.random_program(8000 + k, length=500, fp=True))
        run(f"irq{k}", programs.random_program(8100 + k, length=500, irq={"timer_first": 300, "external": True}, fp=True),
            ext_irq={"seed": k, "min_gap": 20, "max_gap": 200})
    for kind in ("pipe", "divider", "flags"):
        run(kind, programs.wrap(wrong_path(kind), fp=True))
    print({e: seen[e] for e in FP_EVENTS})
    missing = [e for e in FP_EVENTS if not seen[e]]
    assert not missing, missing


def test_timing():
    n = 60

    def slope(name, unit):
        a, b = (cycles_of(f"ooo_fp_{name}_{k}", SETUP + unit * (n * k), fp=True)["cycles"] for k in (1, 2))
        return (b - a) / n
    got = {"independent": slope("indep", "    fmadd.d f10, f1, f2, f1\n"),        # (renaming: one register will do)
           "chain": slope("chain", "    fadd.d f3, f3, f2\n"),
           "load, add, store": slope("las", "    fld  f10, 0(x31)\n    fadd.d f10, f10, f2\n    fsd  f10, 0(x31)\n")}
    print(got)
    assert got["independent"] <= 1.05
    assert 5.9 < got["chain"] < 6.1
