"""F and D on the core: directed and random programs, RTL vs reference ISS.

Every test starts with the ISS alone, whose results are compared with
hand-written expectations where the test has them. The RTL then runs the same
program under the commit checker. On a core without F and D the tests are
skipped; FPU_ISS_ONLY=1 runs just the ISS half (see tests/common/fpu.py).

Programs built with wrap(.., fp=True) end by streaming mstatus, fcsr and all
f registers after the integer state (programs.FP_DUMP).
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))
sys.path.insert(0, str(HERE))

import fpu  # noqa: E402
import programs  # noqa: E402
from commit_check import check_commits  # noqa: E402
from iss import (CAUSE_ILLEGAL_INST, CAUSE_LOAD_ACCESS, CAUSE_MISALIGNED_LOAD, CAUSE_MISALIGNED_STORE,  # noqa: E402
                 CAUSE_STORE_ACCESS, RV64, Divergence, IssResult)
from test_core import WORK, check_vs_iss, paged_config  # noqa: E402

N_RANDOM_FP = int(os.environ.get("N_RANDOM_FP", "40"))
FP_VALUES = programs.FP_VALUES


def check_fp(name: str, body: str, expect: list[int] | None = None, min_traps: int = 0,
             paged: dict | None = None) -> IssResult:
    """Run a body on the ISS and, if the core has F and D, on the RTL.
    expect: the words the body itself streams out (emit() below)."""
    return check_program(name, programs.wrap(body, paged=paged, fp=True), expect, min_traps)


def check_program(name: str, asm: str, expect: list[int] | None = None, min_traps: int = 0, **rtl_args) -> IssResult:
    rtl = fpu.require()
    _, image = programs.build(name, asm, WORK / name, fp=True)
    ref = RV64(image, fpu=True).run(1_000_000)
    assert ref.tohost == 1, f"{name}: the ISS did not finish"
    assert len(ref.traps) >= min_traps, f"{name}: {len(ref.traps)} traps on the ISS, expected >= {min_traps}"
    if expect is not None:
        got = ref.signature[:len(expect)]
        assert got == expect, f"{name}: (word, ISS, expected) " + str(
            [(i, hex(g), hex(e)) for i, (g, e) in enumerate(zip(got, expect)) if g != e][:8])
    if rtl:
        check_vs_iss(name, asm, min_traps, fp=True, **rtl_args)
    return ref


def emit(reg: str) -> str:
    """Stream the low word of an x register (x30 must hold the MMIO base)."""
    return f"    sw   {reg}, 8(x30)\n"


MMIO = "    li   x30, 0xF0000000\n"


def set_fs(state: int) -> str:
    return f"    li   x29, 0x6000\n    csrc mstatus, x29\n    li   x29, {state << 13:#x}\n    csrs mstatus, x29\n"


def f_const(reg: str, bits: int, t: str = "d") -> str:
    return f"    li   x29, {bits:#x}\n    fmv.{'d' if t == 'd' else 'w'}.x {reg}, x29\n"


ONE_D, ONE_S = 0x3FF << 52, 0x3F80_0000


# ---------------------------------------------------------------------------
# 1. Directed programs without expectations: the commit checker does the work
# ---------------------------------------------------------------------------
def _writeback_ports() -> str:
    """Each FP operation, then 0..9 cycles later something else that wants a
    write port, to the same register number in the other register file."""
    slow = ["fadd.d f5, f1, f2", "fmul.s f5, f4, f5", "fmadd.d f5, f1, f2, f3", "fdiv.s f5, f4, f6",
            "fsqrt.d f5, f3", "fcvt.w.d x5, f3", "fcvt.d.l f5, x6", "feq.d x5, f1, f1", "fmv.x.d x5, f3",
            "fld f5, 8(x31)", "mul x5, x6, x7", "divu x5, x6, x7", "ld x5, 16(x31)"]
    fast = ["addi x5, x6, 1", "fsgnj.d f5, f2, f2", "fmv.x.w x5, f4", "fld f5, 0(x31)"]
    out = ["    li   x6, 1000\n    li   x7, 7\n"]
    for i, op in enumerate(slow):
        for gap in range(10):
            out.append(f"    {op}\n" + "    addi x8, x8, 1\n" * gap + f"    {fast[(i + gap) % 4]}\n"
                       "    fmv.x.d x9, f5\n    xor  x10, x10, x9\n    add  x10, x10, x5\n")
    return "".join(out)


def _matrix(t: str, values: list[int]) -> str:
    """All pairs of values through every two-operand instruction."""
    m, n, size = ("w", len(values), 4) if t == "s" else ("d", len(values), 8)
    ops = [f"{op}.{t} f3, f1, f2" for op in ("fadd", "fsub", "fmul", "fdiv", "fmin", "fmax", "fsgnj", "fsgnjn",
                                             "fsgnjx")]
    cmps = [f"{op}.{t} x5, f1, f2" for op in ("feq", "flt", "fle")]
    loop = "".join(f"    {op}\n    fmv.x.d x5, f3\n    rori x6, x6, 7\n    xor  x6, x6, x5\n" for op in ops)
    loop += "".join(f"    {op}\n    slli x7, x7, 1\n    add  x7, x7, x5\n" for op in cmps)
    return f"""
    .pushsection .data
    .balign 8
values:
    {chr(10).join(f'    .{"word" if size == 4 else "dword"} {v:#x}' for v in values)}
    .popsection
    la   x10, values
    li   x11, {n}
    mv   x12, x10
1:  fl{m}  f1, 0(x12)
    li   x13, {n}
    mv   x14, x10
2:  fl{m}  f2, 0(x14)
{loop}
    csrrwi x5, fflags, 0
    add  x8, x8, x5
    slli x8, x8, 1
    addi x14, x14, {size}
    addi x13, x13, -1
    bnez x13, 2b
    addi x12, x12, {size}
    addi x11, x11, -1
    bnez x11, 1b
"""


def _muladd_matrix(t: str) -> str:
    vals = [FP_VALUES[t][i] for i in (0, 1, 2, 3, 4, 7, 9, 13)] + [FP_VALUES[t][15]]
    out = ["".join(f_const(f"f{i + 1}", v, t) for i, v in enumerate(vals))]
    for i in range(len(vals)):
        for j in range(i, len(vals)):
            for k in range(len(vals)):
                op = ("fmadd", "fmsub", "fnmadd", "fnmsub")[(i + j + k) % 4]
                out.append(f"    {op}.{t} f20, f{i + 1}, f{j + 1}, f{k + 1}\n    fmv.x.d x5, f20\n"
                           "    rori x6, x6, 5\n    xor  x6, x6, x5\n")
        out.append("    csrrwi x5, fflags, 0\n    add  x7, x7, x5\n    slli x7, x7, 2\n")
    return "".join(out)


def _conversions(rm: int) -> str:
    """Every value and every conversion, in one (dynamic) rounding mode."""
    out = [f"    csrwi frm, {rm}\n"]
    for t in "sd":
        for v in FP_VALUES[t] + ([0x3F00_0000 | 0xFFFF, 0x4020_0000, 0xC020_0000] if t == "s" else
                                 [0x4004 << 48, 0xC004 << 48, 0x41EF_FFFF_FFF0_0000, 0xBFE0_0000_0000_0001]):
            out.append(f_const("f1", v, t))
            out.append("".join(f"    fcvt.{i}.{t} x{5 + n}, f1\n" for n, i in enumerate(("w", "wu", "l", "lu"))))
            out.append(f"    fcvt.{'d.s' if t == 's' else 's.d'} f2, f1\n    fclass.{t} x9, f1\n"
                       f"    fsqrt.{t} f3, f1\n    csrrwi x10, fflags, 0\n    add  x11, x11, x10\n")
    for v in (0, 1, -1, 1 << 31, (1 << 31) - 1, 1 << 63, (1 << 63) - 1, (1 << 24) + 1, (1 << 25) + 3, (1 << 53) + 1,
              (1 << 54) + 3, -(1 << 24) - 1, 0xFFFF_FFFF, 0xFFFF_FFFF_0000_0000, 0x7FFF_FFBF_FFFF_FFFF,
              0x0123_4567_89AB_CDEF):
        out.append(f"    li   x5, {v & ((1 << 64) - 1):#x}\n")
        for t in "sd":
            out.append("".join(f"    fcvt.{t}.{i} f{4 + n}, x5\n" for n, i in enumerate(("w", "wu", "l", "lu"))))
            out.append("    csrrwi x10, fflags, 0\n    add  x11, x11, x10\n    slli x11, x11, 1\n")
    return "".join(out)


_FAR = ["x20", "x21", "x22", "x23", "x24", "x18"]        # bases a cache way apart

DIRECTED = {
    # -------------------------------------------------------------- hazards
    "chain": """
        fadd.d  f1, f1, f2          # results used by the next instruction, in
        fmul.d  f3, f1, f1          # every operand position
        fmadd.d f4, f3, f1, f2
        fmadd.d f5, f1, f4, f2
        fmadd.d f6, f1, f2, f5
        fmadd.d f6, f6, f6, f6
        fsub.d  f7, f0, f6
        fadd.s  f8, f4, f5
        fnmsub.s f9, f8, f8, f8
        fcvt.d.s f10, f9
        fadd.d  f10, f10, f10
        fcvt.s.d f11, f10
        fsgnjn.s f11, f11, f11
        fmin.s  f12, f11, f9
        fmax.s  f12, f12, f8
    """,
    "same_numbers": """
        li      x1, 5               # x1 / f1 and x0 / f0 are different registers
        fcvt.d.w f1, x1
        addi    x1, x1, 1
        fadd.d  f1, f1, f1
        fmv.x.d x2, f1
        add     x3, x1, x1
        fcvt.d.w f0, x3             # f0 is an ordinary register
        fadd.d  f0, f0, f0
        fmv.x.d x4, f0
        fld     f0, 0(x31)
        fsd     f0, 8(x31)
        fmv.x.d x0, f1              # x0 is not
        feq.d   x0, f1, f1
        add     x5, x0, x0
        fcvt.w.d x0, f1
        add     x6, x0, x1
    """,
    "load_use": """
        fld     f1, 0(x31)
        fadd.d  f2, f1, f1
        flw     f3, 8(x31)
        fmul.s  f4, f3, f3
        flw     f5, 12(x31)
        fsw     f5, 16(x31)         # store data straight from a load
        ld      x5, 16(x31)
        fmv.d.x f6, x5
        fld     f7, 16(x31)
        feq.d   x6, f6, f7
        lw      x7, 0(x31)
        fcvt.s.w f8, x7
        andi    x7, x7, 0x78
        add     x7, x7, x31
        fld     f9, 0(x7)           # address from a load
        fmadd.d f9, f9, f9, f9
        fld     f10, 0(x19)         # a cache miss, used at once
        fadd.d  f10, f10, f0
        flw     f11, 1024(x19)      # a miss whose result is overwritten
        fmv.w.x f11, x5
        fmv.x.d x8, f11
        fld     f12, 1536(x19)      # a miss, then independent FP work
        fadd.d  f13, f0, f1
        fmul.d  f14, f13, f13
        fdiv.d  f15, f14, f13
        fadd.d  f12, f12, f12
    """,
    "to_int_consumers": """
        li      x10, 3
        fcvt.d.w f1, x10
        fcvt.d.w f2, x0
    1:  fsub.d  f1, f1, f3          # a branch on a compare result
        fld     f3, 0(x31)
        fcvt.d.w f3, x10
        fdiv.d  f3, f3, f3
        fle.d   x5, f1, f2
        beqz    x5, 1b
        fclass.d x6, f1
        add     x6, x6, x31
        andi    x6, x6, -8
        ld      x7, 0(x6)           # an address from a class mask
        fcvt.w.d x8, f3
        slli    x8, x8, 3
        add     x8, x8, x31
        fsd     f1, 0(x8)           # an address from a conversion
        ld      x9, 0(x8)
        fmv.x.w x11, f3
        mul     x12, x11, x9
        fmv.d.x f4, x12
        div     x13, x12, x10
        fcvt.d.l f5, x13
    """,
    "overwrite_long": """
        fdiv.d  f1, f2, f3          # a slow result, then a quick one for the same register
        fsgnj.d f1, f0, f0
        fmv.x.d x1, f1
        fsqrt.d f4, f3
        fadd.d  f4, f0, f0
        fadd.d  f5, f4, f4
        fdiv.s  f6, f4, f5
        fld     f6, 0(x31)
        fsd     f6, 8(x31)
        fdiv.d  f7, f2, f3
        fdiv.d  f7, f3, f2
        fdiv.d  f7, f7, f7
        fsqrt.s f8, f4
        fdiv.s  f9, f8, f8
        fsd     f9, 16(x31)         # store data from a divide
        ld      x2, 16(x31)
        fdiv.d  f10, f2, f3
        div     x3, x2, x31         # both dividers at once
        fadd.d  f11, f10, f10
        add     x4, x3, x3
    """,
    "writeback_ports": _writeback_ports(),
    # ------------------------------------------------- flags and squashed work
    "flags_wrong_path": "".join(f"""
        li      x5, {n}
        fcvt.d.w f1, x5
        fmv.d.x f2, x0
        {'nop' if n & 1 else 'c.nop'}
        beqz    x0, 1f              # always taken: the divide by zero never happens
        fdiv.d  f3, f1, f2
        fsqrt.s f4, f4
        fmv.d.x f5, x5
    1:  csrr    x6, fflags
        add     x7, x7, x6
        bnez    x5, 2f
        fdiv.s  f4, f8, f2          # reached for n = 0 only
    2:  addi    x8, x8, 1
    """ for n in (5, 4, 3, 2, 1, 0, 1, 2)),
    "flags_after_long_op": """
        csrwi   fflags, 0
        fdiv.d  f1, f2, f3          # inexact, known many cycles later
        csrr    x1, fflags
        fcvt.d.w f4, x0
        fdiv.d  f5, f2, f4          # divide by zero
        csrrw   x2, fflags, x0
        csrr    x3, fflags
        fsqrt.d f6, f1              # invalid (negative)
        fadd.d  f7, f2, f2          # exact: raises nothing
        csrrci  x4, fflags, 16
        csrr    x5, fcsr
        fdiv.s  f8, f4, f5
        csrw    fcsr, x31           # overwrites what the divide raised
        csrr    x6, fcsr
        csrwi   fcsr, 0
        fdiv.d  f1, f2, f3
        ecall                       # a trap right behind a long operation
        csrr    x7, fcsr
        fdiv.d  f1, f3, f2
        lw      x1, 1(x31)          # and a faulting load
        fdiv.d  f1, f3, f2
        fld     f1, 4(x31)
        fmv.x.d x8, f1
    """,
    "save_restore": "".join(f"    fsd  f{i}, {8 * i}(x19)\n" for i in range(32)) + """
        frcsr   x5
        fsrmi   2
        fsflagsi 21
    """ + "".join(f"    fld  f{i}, {8 * (31 - i)}(x19)\n" for i in range(32)) + """
        fadd.d  f1, f1, f2
        frcsr   x6
        fscsr   x5
    """ + "".join(f"    fld  f{i}, {8 * i}(x19)\n" for i in range(0, 32, 2)),
    # ---------------------------------------------------------------- memory
    "store_forwarding": """
        li      x5, 0x0123456789abcdef
        sd      x5, 0(x31)
        fld     f1, 0(x31)
        flw     f2, 4(x31)
        fmv.d.x f3, x5
        fsd     f3, 8(x31)
        lw      x6, 12(x31)
        lbu     x7, 9(x31)
        fsw     f2, 12(x31)
        fld     f4, 8(x31)          # two stores in one load
        sb      x5, 18(x31)
        flw     f5, 16(x31)         # partly from a store
        fsw     f5, 20(x31)
        ld      x8, 16(x31)
        fsd     f4, 0(x31)
        fsw     f5, 0(x31)
        fld     f6, 0(x31)
        fsd     f1, 0(x19)          # store miss, then a load of it
        fld     f7, 0(x19)
        amoadd.d x9, x5, (x31)
        fld     f8, 0(x31)
        fsd     f8, 24(x31)
        lr.d    x10, (x31)
    """,
    "device": """
        li      x28, 0x2004000      # mtimecmp
        li      x5, 0x7ff123456789abcd
        fmv.d.x f1, x5
        fsd     f1, 0(x28)
        ld      x6, 0(x28)
        fld     f2, 0(x28)
        flw     f3, 4(x28)
        fsw     f1, 4(x28)
        fld     f4, 0(x28)
        li      x28, 0xF0000000
        fsw     f1, 8(x28)          # SIGOUT
        fsw     f3, 8(x28)
        flw     f5, 8(x28)          # reads as zero
    """,
    # six lines per cache set, in two sets
    "far": "".join(f"    fld  f{i}, {i * 40 % 64}({_FAR[i % 6]})\n    fsd  f{i}, {i * 24 % 64}({_FAR[(i + 1) % 6]})\n"
                   f"    fsw  f{i}, {i * 12 % 64}({_FAR[(i + 2) % 6]})\n    flw  f{i + 1}, {i * 20 % 64}({_FAR[(i + 4) % 6]})\n"
                   for i in range(24)),
    # ---------------------------------------------------------- value sweeps
    "matrix_s": _matrix("s", FP_VALUES["s"]),
    "matrix_d": _matrix("d", FP_VALUES["d"]),
    "muladd_s": _muladd_matrix("s"),
    "muladd_d": _muladd_matrix("d"),
    **{f"convert_rm{rm}": _conversions(rm) for rm in range(5)},
}
DIRECTED["far"] = (f"    li   x5, {programs.WAY}\n    mv   x20, x19\n"
                   + "".join(f"    add  {b}, {a}, x5\n" for a, b in zip(_FAR, _FAR[1:])) + DIRECTED["far"])


@pytest.mark.parametrize("name", list(DIRECTED))
def test_directed(name):
    check_fp(f"fp_{name}", DIRECTED[name])


# ---------------------------------------------------------------------------
# 2. Directed programs with expected results
# ---------------------------------------------------------------------------
# One of each kind of instruction, by what it does to mstatus.FS
# (f1 = 1.0, f2 = 0.0, f3 = 1/3, f4 = 1.0 boxed single, x5 = 3)
MAKES_DIRTY = [
    "fadd.d f6, f1, f1", "fmul.s f6, f4, f4", "fmadd.d f6, f1, f1, f1", "fdiv.d f6, f1, f1", "fsqrt.s f6, f4",
    "fsgnj.d f1, f1, f1", "fmin.s f6, f4, f4", "fcvt.d.w f6, x5", "fcvt.s.l f6, x5", "fcvt.d.s f6, f4",
    "fcvt.s.d f6, f1", "fmv.w.x f6, x5", "fmv.d.x f6, x5", "flw f6, 0(x31)", "fld f6, 0(x31)",
    "c.fld f9, 0(x8)", "c.fldsp f0, 8(x2)",
    "csrw fcsr, x0", "csrwi frm, 0", "csrw fflags, x0", "csrrs x6, fflags, x5", "csrrci x6, fflags, 1",
    "fcvt.w.d x6, f3", "feq.s x6, f3, f3\n    fcvt.lu.d x6, f3",      # writes x6, but raises inexact
]
KEEPS_FS = [
    "fsw f4, 0(x31)", "fsd f1, 0(x31)", "c.fsd f9, 0(x8)", "c.fsdsp f1, 8(x2)", "fmv.x.w x6, f4", "fmv.x.d x6, f1",
    "fclass.d x6, f1", "feq.d x6, f1, f2", "flt.s x6, f4, f4", "fle.d x6, f1, f1", "fcvt.w.d x6, f1",
    "fcvt.lu.s x6, f4", "csrr x6, fcsr", "csrr x6, fflags", "csrrs x6, frm, x0", "csrrc x6, fflags, x0",
    "csrrci x6, fflags, 0", "nop", "lw x6, 0(x31)",
    "fld f6, 4(x31)", "flw f6, 1(x31)",                                # these trap: f6 stays
    ".word 0x0252d0d3",                                                # fadd.d with a reserved rounding mode
]


def test_fs_dirty():
    """FS and SD after each instruction, from Initial and from Clean."""
    body = MMIO + "    li   x5, 3\n    mv   x8, x31\n    mv   x2, x31\n" + f_const("f1", ONE_D) + f_const("f2", 0) + \
        f_const("f3", 0x3FD5_5555_5555_5555) + f_const("f4", ONE_S, "s")
    expect = []
    for op, dirty in [(op, True) for op in MAKES_DIRTY] + [(op, False) for op in KEEPS_FS]:
        for fs in (1, 2):
            body += set_fs(fs) + f"    {op}\n    csrr x7, mstatus\n    srli x9, x7, 63\n    srli x7, x7, 13\n" \
                "    andi x7, x7, 3\n    slli x9, x9, 4\n    or   x7, x7, x9\n" + emit("x7")
            expect.append(0x13 if dirty else fs)
    check_fp("fp_fs_dirty", body, expect)


EVERY_KIND = [
    "fadd.d f1, f2, f3", "fsub.s f1, f2, f3", "fmul.d f1, f2, f3", "fdiv.s f1, f2, f3", "fsqrt.d f1, f2",
    "fmadd.s f1, f2, f3, f4", "fmsub.d f1, f2, f3, f4", "fnmadd.s f1, f2, f3, f4", "fnmsub.d f1, f2, f3, f4",
    "fsgnj.s f1, f2, f3", "fmin.d f1, f2, f3", "feq.s x1, f2, f3", "fclass.d x1, f2", "fcvt.w.s x1, f2",
    "fcvt.lu.d x1, f2", "fcvt.s.w f1, x2", "fcvt.d.l f1, x2", "fcvt.d.s f1, f2", "fcvt.s.d f1, f2",
    "fmv.x.w x1, f2", "fmv.w.x f1, x2", "fmv.x.d x1, f2", "fmv.d.x f1, x2",
    "flw f1, 0(x31)", "fld f1, 0(x31)", "fsw f1, 0(x31)", "fsd f1, 0(x31)",
    "fld f1, 3(x31)", "fsw f1, 1(x31)", "fld f1, 0(x20)", "fsd f1, 0(x20)",      # bad addresses: still illegal
    "c.fld f8, 0(x8)", "c.fsd f8, 0(x8)", "c.fldsp f1, 0(x2)", "c.fsdsp f1, 0(x2)",
    "csrr x1, fflags", "csrr x1, frm", "csrr x1, fcsr", "csrwi fflags, 1", "csrw frm, x1", "csrw fcsr, x0",
]


def test_fs_off():
    """FS = Off: everything is illegal, mtval is the encoding, nothing changes."""
    init = "    mv   x8, x31\n    mv   x2, x31\n    li   x20, 1\n    slli x20, x20, 33\n"
    body = init + set_fs(0) + "".join(f"    {op}\n" for op in EVERY_KIND)
    ref = check_fp("fp_fs_off", body, min_traps=len(EVERY_KIND))
    assert [c for _, c, _ in ref.traps] == [CAUSE_ILLEGAL_INST] * len(EVERY_KIND)
    assert all(tval >> 16 == 0 for _, _, tval in ref.traps if tval & 3 != 3)
    assert ref.fcsr == 0
    # ... and with FS on, the same list traps only for the four bad addresses
    ref = check_fp("fp_fs_on", init + "".join(f"    {op}\n" for op in EVERY_KIND), min_traps=4)
    assert [c for _, c, _ in ref.traps] == [CAUSE_MISALIGNED_LOAD, CAUSE_MISALIGNED_STORE, CAUSE_LOAD_ACCESS,
                                            CAUSE_STORE_ACCESS]


def test_fs_off_paged():
    """FS = Off and an address that misses the TLB, in a good or a bad page: illegal, once.
    A page walk must not start: its page fault would come on top. (It would take xtval, the
    instruction's encoding, for the address. Offsets from 1024 on make that an unmapped one.)"""
    pages = [f"li   x20, {4096 * k}\n    add  x20, x20, x19" for k in range(1, 5)] + [
        f"li   x20, {programs.alias_va(kind):#x}" for kind in ("invalid", "misaligned", "xonly", "rw")]
    ops = ["fld f1, 0(x20)", "fsw f1, 4(x20)", "flw f1, 1024(x20)", "fsd f1, 1040(x20)"]
    body = "    li   x5, 0x6000\n    csrc sstatus, x5\n" + "".join(
        f"    sfence.vma\n    {p}\n    {op}\n" for p in pages for op in ops)
    ref = check_fp("fp_fs_off_paged", body, min_traps=len(pages) * len(ops), paged={"mode": "S"})
    assert [c for _, c, _ in ref.traps][:-1] == [CAUSE_ILLEGAL_INST] * (len(pages) * len(ops))      # (last: ECALL)


def test_fs_supervisor():
    """S mode sees FS and SD in sstatus and can change FS; U mode uses the FPU
    but can't touch FS."""
    body = MMIO + """
        li      x5, 0x6000
        csrr    x6, sstatus         # Dirty since the prologue
        srli    x7, x6, 13
        andi    x7, x7, 3
        srli    x6, x6, 63
""" + emit("x7") + emit("x6") + """
        csrc    sstatus, x5         # Off
        fadd.d  f1, f1, f1          # illegal
        csrr    x6, sstatus
        srli    x6, x6, 63
""" + emit("x6") + """
        li      x5, 0x4000          # Clean
        csrs    sstatus, x5
        fmv.x.d x7, f1
        csrr    x6, sstatus
        and     x6, x6, x5
        srli    x6, x6, 13
""" + emit("x6") + """
        fadd.d  f1, f1, f1
        csrr    x6, sstatus
        srli    x7, x6, 63
        srli    x6, x6, 13
        andi    x6, x6, 3
""" + emit("x6") + emit("x7")
    ref = check_fp("fp_fs_supervisor", body, [3, 1, 0, 2, 3, 1], 1, paged={"mode": "S"})
    assert ref.traps[0][1] == CAUSE_ILLEGAL_INST
    ref = check_fp("fp_fs_user", """
        csrr    x6, sstatus         # illegal in U
        fadd.d  f1, f1, f2
        csrr    x7, fcsr            # legal in U
        fsd     f1, 0(x31)
        csrw    fflags, x31
        csrr    x8, fflags
    """, min_traps=2, paged={"mode": "U"})
    assert [c for _, c, _ in ref.traps] == [CAUSE_ILLEGAL_INST, 8]


WITH_RM = [0x02000053, 0x00000053, 0x0A000053, 0x12000053, 0x18000053, 0x5A000053,      # fadd.d/.s fsub.d fmul.d fdiv.s fsqrt.d
           0x02000043, 0x00000047, 0x0200004B, 0x0000004F,                              # fused multiply-add
           0xC0000053, 0xC2300053, 0xD0200053, 0xD2000053, 0xD2200053,                  # to and from integers
           0x40100053, 0x42000053]                                                      # fcvt.s.d, fcvt.d.s
WITHOUT_RM = ["fsgnj.d f1, f2, f3", "fmax.s f1, f2, f3", "fle.d x1, f2, f3", "fclass.s x1, f2", "fmv.x.d x1, f2",
              "fmv.w.x f1, x2", "fld f1, 0(x31)", "fsw f1, 0(x31)", "csrr x1, frm"]


def test_illegal_rounding_modes():
    """rm = 5, 6 are illegal, and so is dynamic with frm = 5, 6, 7, for every
    instruction with an rm field (also fcvt.d.s and fcvt.d.w, which never
    round). Instructions without the field don't care about frm."""
    regs = 1 << 7 | 2 << 15
    enc = lambda e, rm: f"    .word {e | regs | rm << 12:#010x}\n"  # noqa: E731
    body = "    csrwi frm, 0\n" + "".join(enc(e, rm) for e in WITH_RM for rm in (5, 6))
    for frm in (5, 6, 7):
        body += f"    csrwi frm, {frm}\n" + "".join(enc(e, 7) for e in WITH_RM)
        body += "".join(f"    {op}\n" for op in WITHOUT_RM) + "".join(enc(e, 1) for e in WITH_RM)
    body += "    csrwi frm, 4\n" + "".join(enc(e, 7) for e in WITH_RM)
    n = 5 * len(WITH_RM)
    ref = check_fp("fp_illegal_rm", body, min_traps=n)
    assert len(ref.traps) == n and all(c == CAUSE_ILLEGAL_INST and t >> 12 & 7 in (5, 6, 7) for _, c, t in ref.traps)


def test_reserved_encodings():
    """Half and quad formats, reserved functions, load / store widths."""
    words = [0x04000053, 0x06000053, 0x04000043, 0x0600004F,          # fadd.h/.q, fmadd.h, fnmadd.q
             0x58100053, 0x20003053, 0x28002053, 0xA0003053,          # fsqrt rs2, fsgnj / fmin / fcmp function
             0x40000053, 0x42100053, 0x40200053,                      # fcvt.s.s, fcvt.d.d, fcvt.s.h
             0xC0400053, 0xD0400053, 0xE0100053, 0xE0002053, 0xF0100053, 0xF0001053, 0x30000053,
             0x00000007, 0x00001007, 0x00004007, 0x00005007, 0x00001027, 0x00004027, 0x00007027]
    ref = check_fp("fp_reserved", "".join(f"    .word {x:#010x}\n" for x in words), min_traps=len(words))
    assert [(c, t) for _, c, t in ref.traps] == [(CAUSE_ILLEGAL_INST, x) for x in words]


def test_rounding_modes():
    """1/3, -1/3 and a tie in the five modes, static and dynamic."""
    third = {0: 0x3EAA_AAAB, 1: 0x3EAA_AAAA, 2: 0x3EAA_AAAA, 3: 0x3EAA_AAAB, 4: 0x3EAA_AAAB}
    minus = {0: 0xBEAA_AAAB, 1: 0xBEAA_AAAA, 2: 0xBEAA_AAAB, 3: 0xBEAA_AAAA, 4: 0xBEAA_AAAB}
    tie = {0: 0x4B80_0000, 1: 0x4B80_0000, 2: 0x4B80_0000, 3: 0x4B80_0001, 4: 0x4B80_0001}      # 2^24 + 1
    body = MMIO + f_const("f1", ONE_S, "s") + f_const("f2", 0x4040_0000, "s") + f_const("f3", 0xBF80_0000, "s") + \
        f_const("f4", 0x4B80_0000, "s")
    expect = []
    for rm, name in enumerate(("rne", "rtz", "rdn", "rup", "rmm")):
        for frm, suffix in (((rm + 1) % 5, f", {name}"), (rm, "")):
            body += f"    csrwi frm, {frm}\n"
            for op, want in ((f"fdiv.s f5, f1, f2{suffix}", third), (f"fdiv.s f5, f3, f2{suffix}", minus),
                             (f"fadd.s f5, f4, f1{suffix}", tie)):
                body += f"    csrwi fflags, 0\n    {op}\n    fmv.x.w x5, f5\n    csrr x6, fflags\n" + \
                    emit("x5") + emit("x6")
                expect += [want[rm], 1]
    check_fp("fp_rounding", body, expect)


def test_flags_accumulate():
    d = {"one": ONE_D, "three": 0x4008 << 48, "zero": 0, "big": 0x7FEF_FFFF_FFFF_FFFF, "tiny": 0x0010_0000_0000_0001,
         "snan": 0x7FF0_0000_0000_0001, "half": 0x3FE0 << 48}
    reg = {n: f"f{i + 1}" for i, n in enumerate(d)}
    body = MMIO + "".join(f_const(reg[n], v) for n, v in d.items()) + "    csrwi fcsr, 0\n"
    steps = [("fadd.d f9, {one}, {one}", 0), ("fdiv.d f9, {one}, {three}", 1), ("fmul.d f9, {tiny}, {half}", 3),
             ("fadd.d f9, {one}, {one}", 3), ("fmul.d f9, {big}, {big}", 7), ("fdiv.d f9, {one}, {zero}", 15),
             ("feq.d x9, {one}, {snan}", 31), ("fadd.d f9, {one}, {one}", 31)]
    expect = []
    for op, want in steps:
        body += f"    {op.format(**reg)}\n    csrr x5, fflags\n" + emit("x5")
        expect.append(want)
    body += "    csrrci x5, fflags, 6\n    csrr x6, fcsr\n    csrwi frm, 3\n    csrr x7, fcsr\n    csrwi fflags, 0\n" \
        "    csrr x8, fcsr\n" + "".join(emit(f"x{i}") for i in (5, 6, 7, 8))
    expect += [31, 25, 3 << 5 | 25, 3 << 5]
    check_fp("fp_flags", body, expect)


def test_boxing():
    """A single whose upper half isn't all ones is the canonical NaN, except
    where the raw bits move (fsw, fmv.x.w)."""
    bad = 0xFFFF_FFFE_0000_0000 | ONE_S
    body = MMIO + f_const("f1", bad) + f_const("f2", ONE_S, "s") + "    csrwi fcsr, 0\n"
    expect = []

    def step(op: str, word: int, reg: str = "f3") -> None:
        nonlocal body
        body += f"    {op}\n" + (f"    fmv.x.w x5, {reg}\n" if reg[0] == "f" else f"    mv x5, {reg}\n") + emit("x5")
        expect.append(word)

    nan = 0x7FC0_0000
    step("fadd.s f3, f1, f2", nan)
    step("fmadd.s f3, f2, f2, f1", nan)
    step("fsgnj.s f3, f1, f2", nan)
    step("fsgnjn.s f3, f2, f1", 0xBF80_0000)
    step("fsgnjx.s f3, f1, f1", nan)
    step("fmin.s f3, f1, f2", ONE_S)
    step("fcvt.d.s f3, f1", 0)                       # 7ff80000_00000000
    step("fclass.s x6, f1", 1 << 9, "x6")
    step("feq.s x6, f1, f1", 0, "x6")
    step("fmv.x.w x6, f1", ONE_S, "x6")
    step("fcvt.w.s x6, f1", 0x7FFF_FFFF, "x6")
    step("fsw f1, 0(x31)\n    lw x6, 0(x31)", ONE_S, "x6")
    step("fmv.x.d x6, f2\n    srli x6, x6, 32", 0xFFFF_FFFF, "x6")              # writes box
    step("flw f3, 0(x31)\n    fmv.x.d x6, f3\n    srli x6, x6, 32", 0xFFFF_FFFF, "x6")
    step("fmv.w.x f3, x31\n    fmv.x.d x6, f3\n    srli x6, x6, 32", 0xFFFF_FFFF, "x6")
    step("fclass.d x6, f2", 1 << 9, "x6")            # a boxed single is a quiet NaN as a double
    step("csrr x6, fflags", 16, "x6")                # invalid, only from fcvt.w.s
    check_fp("fp_boxing", body, expect)


def test_compressed():
    """C.FLD, C.FSD, C.FLDSP, C.FSDSP: registers, offsets, both alignments."""
    out = ["    mv   x2, x31\n    mv   x15, x31\n    mv   x8, x31\n"]
    for i, reg in enumerate(range(8, 16)):
        out.append(f"    c.fld f{reg}, {8 * i}(x15)\n    c.fsd f{reg}, {248 - 8 * i}(x8)\n    fsgnjn.d f1, f{reg}, f{reg}\n")
        out.append("    c.nop\n" if i & 1 else "")
    for i in range(32):
        out.append(f"    c.fldsp f{i}, {8 * (i * 5 % 32)}(x2)\n    c.fsdsp f{31 - i}, {8 * (i * 3 % 32)}(x2)\n")
    out.append("    addi x2, x19, 0\n    c.fldsp f0, 504(x2)\n    c.fsdsp f0, 504(x2)\n    addi x9, x31, 4\n"
               "    c.fld f9, 0(x9)\n    c.fsd f9, 8(x9)\n    addi x2, x31, 2\n    c.fldsp f1, 0(x2)\n    c.fsdsp f1, 0(x2)\n"
               "    li   x9, 1\n    slli x9, x9, 32\n    c.fld f9, 0(x9)\n    c.fsd f9, 0(x9)\n")
    ref = check_fp("fp_compressed", "".join(out), min_traps=6)
    assert [c for _, c, _ in ref.traps] == [CAUSE_MISALIGNED_LOAD, CAUSE_MISALIGNED_STORE] * 2 + \
        [CAUSE_LOAD_ACCESS, CAUSE_STORE_ACCESS]


def _accesses(kind: str, paged: bool) -> str:
    """Loads and stores of 4 and 8 bytes to every sort of bad address, with
    FP or integer registers: the same addresses, the same code size."""
    names = {"fp": ("flw", "fld", "fsw", "fsd", "f"), "int": ("lw", "ld", "sw", "sd", "x")}[kind]
    reg = names[4] + "10"
    bases = [f"addi x28, x31, {k}" for k in range(1, 8)] + ["li x28, 1\n    slli x28, x28, 32", "li x28, -8",
                                                            "li x28, -6", "li x28, 1\n    slli x28, x28, 45"]
    if paged:
        bases += [f"li x28, {programs.alias_va(k) - 0x8000_0000 + off:#x}\n    add x28, x28, x19"
                  for k, *_ in programs.ALIAS_KINDS for off in (0, 4)]
    out = ["    .option push\n    .option norvc\n"]
    for b in bases:
        out += [f"    {b}\n    {op} {reg}, 0(x28)\n" for op in names[:4]]
    if paged:                                        # execute-only pages become readable
        out.append("    lui  x28, 0x80\n    csrs sstatus, x28\n" + "".join(
            f"    li x28, {programs.alias_va('xonly') - 0x8000_0000:#x}\n    add x28, x28, x19\n    {op} {reg}, 8(x28)\n"
            for op in names[:4]))
    return "".join(out) + "    .option pop\n"


@pytest.mark.parametrize("mode", ["M", "S", "U"])
def test_faults_match_integer(mode):
    """FP loads and stores fault exactly like integer ones: same pc, cause and
    address."""
    paged = None if mode == "M" else {"mode": mode}
    keep = f_const("f10", 0x1234_5678_9ABC_DEF0)
    fp = check_fp(f"fp_faults_{mode}", keep + _accesses("fp", bool(paged)), min_traps=20, paged=paged)
    ints = check_fp(f"fp_faults_int_{mode}", keep + _accesses("int", bool(paged)), min_traps=20, paged=paged)
    assert fp.traps == ints.traps


def test_fault_keeps_state():
    """A load that traps writes neither its register nor the flags."""
    body = MMIO + f_const("f1", 0x1234_5678_9ABC_DEF0) + "    csrwi fcsr, 9\n    li   x20, 1\n    slli x20, x20, 32\n" \
        "    fld  f1, 4(x31)\n    flw  f1, 2(x31)\n    fld  f1, 0(x20)\n    flw  f1, 0(x20)\n    fsd  f1, 0(x20)\n" \
        "    fmv.x.d x5, f1\n    srli x6, x5, 32\n    csrr x7, fcsr\n" + emit("x5") + emit("x6") + emit("x7")
    ref = check_fp("fp_fault_state", body, [0x9ABC_DEF0, 0x1234_5678, 9], min_traps=5)
    assert len(ref.traps) == 5


# ---------------------------------------------------------------------------
# 3. Random programs
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("seed", range(N_RANDOM_FP))
def test_random(seed):
    check_program(f"fp_random_{seed}", programs.random_program(5000 + seed, fp=True))


@pytest.mark.parametrize("seed", range(N_RANDOM_FP // 2))
def test_random_paged(seed):
    check_program(f"fp_random_paged_{seed}",
                  programs.random_program(6000 + seed, paged=paged_config(seed), fp=True))


@pytest.mark.parametrize("seed", range(N_RANDOM_FP // 2))
def test_random_irq(seed):
    """Interrupts exist only on the RTL; the ISS alone runs the program without."""
    irq = {"timer_first": 200 + 37 * seed, "external": True, "software": True}
    paged = paged_config(seed // 2) if seed & 1 else None
    check_program(f"fp_random_irq_{seed}", programs.random_program(7000 + seed, irq=irq, paged=paged, fp=True),
                  min_irqs=1, ext_irq={"seed": seed, "min_gap": 10, "max_gap": 200})


# ---------------------------------------------------------------------------
# 4. The commit checker's floating-point part
# ---------------------------------------------------------------------------
def record(image: bytes) -> dict:
    """What a correct core would log for this program (commit_check.py)."""
    iss, log = RV64(image, fpu=True), []
    while not iss.tohost:
        pc, n = iss.pc, iss.retired
        iss.step()
        if iss.retired > n:
            rd, value = iss._wb or (-1, 0)
            pa, size, data = iss._st or (-1, 0, 0)
            lane = pa & 7 if size else 0
            log.append([pc, 0, rd, value, pa & ~7 if size else -1, ((1 << size) - 1) << lane, data << 8 * lane,
                        iss._raised])
    return {"commits": log, "traps": [], "tohost": iss.tohost}


def test_commit_checker_floating_point():
    """No RTL needed: the checker accepts a correct FP log and reports a wrong
    value, NaN box, register file, flag, FP store or a log without flags."""
    body = "    fdiv.d f1, f2, f3\n    fadd.s f4, f5, f6\n    fsd f1, 0(x31)\n    fsw f4, 8(x31)\n    fmv.x.d x5, f1\n"
    _, image = programs.build("fp_commit_checker", programs.wrap(body, fp=True), WORK / "fp_commit_checker", fp=True)
    good = record(image)
    check_commits("good", image, good)
    check_commits("good", image, good, fpu=True)
    log = good["commits"]
    div = next(i for i, c in enumerate(log) if c[7])
    add = next(i for i, c in enumerate(log) if i > div and c[2] == 32 + 4)
    fsd = next(i for i, c in enumerate(log) if i > add and c[4] >= 0)
    assert log[div][2] == 32 + 1 and log[div][7] == 1 and log[add][3] >> 32 == 0xFFFF_FFFF

    cases = {"value": (div, 3, log[div][3] ^ 1), "box": (add, 3, log[add][3] & 0xFFFF_FFFF),
             "register file": (div, 2, 1), "missing flag": (div, 7, 0), "extra flag": (add + 3, 7, 1),
             "store data": (fsd, 6, log[fsd][6] ^ 1 << 60)}
    for what, (i, column, value) in cases.items():
        bad = [list(c) for c in log]
        bad[i][column] = value
        with pytest.raises(Divergence, match=f"commit #{i} differs"):
            check_commits(what, image, dict(good, commits=bad))
    with pytest.raises(Divergence, match="commit #0 differs"):
        check_commits("no flags", image, dict(good, commits=[c[:7] for c in log]), fpu=True)
