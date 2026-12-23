"""How the in-order core runs floating point: late results, scoreboard, timing.

test_fp.py checks what FP programs compute, on any core. The programs here are
built around rv64_fpipe's corner cases.
"""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))
sys.path.insert(0, str(HERE))

import programs  # noqa: E402
import sim  # noqa: E402
from test_core import cycles_of  # noqa: E402
from test_fp import check_fp, check_program  # noqa: E402

pytestmark = pytest.mark.skipif(sim.OOO, reason="in-order core only")

SETUP = """
    li   x11, 0x2000000         # msip: a device, reads 0
    li   x7, 3
    li   x9, 1
    fcvt.d.l f1, x7
    fcvt.d.l f2, x9
"""


def test_result_waits_for_older_instructions():
    """An FP result for an x register is ready while an older instruction that writes
    the same register is still held in the memory pipe: the FP one must win."""
    slow = ["lw   x5, 0(x11)", "amoadd.d x5, x7, (x31)", "ld   x5, {miss}(x19)", "lr.d x5, (x31)"]
    fast = ["feq.d x5, f1, f1", "fmv.x.d x5, f1", "fcvt.w.d x5, f1", "fclass.d x5, f1"]
    body = SETUP
    for i, s in enumerate(slow):
        for gap in range(4):
            for k, f in enumerate(fast):
                body += f"    {s.format(miss=64 * (16 * i + 4 * gap + k) % 2040 // 8 * 8)}\n" + "    addi x8, x8, 1\n" * gap + \
                        f"    {f}\n    add  x6, x6, x5\n    slli x6, x6, 1\n"
    check_fp("fp_result_waits", body)


def test_pair_writes_once():
    """The ALU instruction beside a compare writes the same register: it is younger."""
    body = SETUP + "".join(f"""
        .balign 8
        flt.d x5, f2, f1
        addi x5, x9, {k}
        add  x6, x6, x5
        .balign 8
        fmv.x.d x5, f1
        addi x10, x5, {k}
        add  x6, x6, x10
    """ for k in range(8))
    check_fp("fp_pair_waw", body)


def test_queue_of_x_results():
    """Many x results in a row, while loads and ALU pairs keep both register write
    ports busy (rv64_fpipe stops the simulation if its queue ever overflows)."""
    body = SETUP
    for k in range(4):
        body += "".join(f"    fcvt.l.d x{5 + i % 12 if 5 + i % 12 not in (7, 9, 11) else 18}, f{1 + i % 2}\n" for i in range(24))
        body += "    li   x11, 0x2000000\n    li   x9, 1\n"
        body += "".join(f"    ld   x{20 + i % 4}, {8 * i}(x31)\n    addi x{12 + i % 3}, x{12 + i % 3}, 1\n    feq.d x{16 + i % 2}, f1, f2\n"
                        for i in range(24))
        body += "    add  x5, x16, x17\n"
    check_fp("fp_queue_full", body)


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
    check_fp("fp_x0_result", body)


def test_flags_before_csr():
    """A CSR read right behind FP operations sees all their flags and FS."""
    body = SETUP + "    li   x18, 0x6000\n"
    for op in ("fdiv.d f3, f2, f1", "fcvt.w.d x5, f4", "fsqrt.d f3, f1", "fadd.d f3, f1, f2", "feq.d x5, f5, f5"):
        body += f"""
    li   x29, 0x7FF0000000000001        # signalling NaN
    fmv.d.x f5, x29
    li   x29, 0x3FF8000000000000
    fmv.d.x f4, x29
    csrw fcsr, x0
    csrc mstatus, x18
    csrsi mstatus, 0
    li   x29, 0x4000                    # FS = Clean
    csrs mstatus, x29
    {op}
    csrr x6, fflags
    csrr x8, mstatus
    csrw fflags, x0
    fdiv.d f6, f2, f1
    csrrwi x10, fcsr, 0
    csrr x12, fcsr
"""
    check_fp("fp_flags_before_csr", body)


def test_timing():
    """Cycles per instruction of long runs: one FP operation per cycle (to different
    registers: a second write waits for the first), 6 in a dependent chain."""
    n = 60

    def slope(name, unit):
        a, b = (cycles_of(f"fp_{name}_{k}", SETUP.replace("li   x11", "li   x12") + unit * (n * k), fp=True)["cycles"]
                for k in (1, 2))
        return (b - a) / n
    got = {"independent": slope("indep", "".join(f"    fmadd.d f{r}, f1, f2, f1\n" for r in range(10, 18))) / 8,
           "chain": slope("chain", "    fadd.d f3, f3, f2\n"),
           "load use": slope("load", "    fld  f3, 0(x31)\n    fadd.d f3, f3, f2\n"),
           "compare and branch": slope("cmp", "    feq.d x5, f1, f2\n    bnez x5, 1f\n1:\n")}
    print(got)
    assert got["independent"] <= 1.05
    assert 5.9 < got["chain"] < 6.1
