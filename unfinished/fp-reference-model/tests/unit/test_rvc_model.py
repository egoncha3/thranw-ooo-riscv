"""The reference RVC expander (tests/common/iss.py) against the GNU toolchain.

1. Legality: every 16-bit encoding is disassembled by objdump (rv64ic); the
   ones it can't decode, or decodes as an FP instruction (without fpu=True),
   must be the ones the model calls illegal / reserved.
2. Semantics: a list of compressed instructions is assembled twice, once as
   written and once as its documented 32-bit equivalent; the model must map
   the first to the second.
"""

from __future__ import annotations

import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "common"))

import pytest  # noqa: E402

import toolchain  # noqa: E402
from iss import rvc_expand  # noqa: E402


def _objdump_halfwords() -> dict[int, str]:
    with tempfile.TemporaryDirectory() as tmp:
        blob = Path(tmp) / "all.bin"
        words = [c for c in range(1 << 16) if c & 3 != 3]
        blob.write_bytes(b"".join(c.to_bytes(2, "little") for c in words))
        out = subprocess.run(
            [toolchain.PREFIX + "objdump", "-D", "-b", "binary", "-m", "riscv:rv64",
             "-M", "no-aliases,numeric", "--disassembler-options=no-aliases",
             str(blob)], capture_output=True, text=True, check=True).stdout
    res = {}
    for line in out.splitlines():
        m = re.match(r"\s*[0-9a-f]+:\s+([0-9a-f]{4})\s+(\S+)", line)
        if m:
            res[int(m.group(1), 16)] = m.group(2)
    return res


@pytest.mark.parametrize("fpu", [False, True], ids=["int", "fpu"])
def test_rvc_legality_matches_objdump(fpu):
    dis = _objdump_halfwords()
    assert len(dis) == 3 * (1 << 14)
    fp = re.compile(r"c\.f")
    mismatches = []
    for c, mnem in dis.items():
        tool_legal = not (mnem in ("unimp", ".insn", "0x") or mnem.startswith(".")
                          or (fp.match(mnem) and not fpu) or mnem == "c.unimp")
        # objdump accepts some reserved encodings as instructions or hints; the
        # spec reserves: addi4spn imm=0, addi16sp imm=0, lui imm=0, lwsp/ldsp
        # rd=0, jr rs1=0, addiw rd=0
        model_legal = rvc_expand(c, fpu) is not None
        if tool_legal != model_legal and not _reserved_per_spec(c):
            mismatches.append((hex(c), mnem, model_legal))
    assert not mismatches, mismatches[:20]


def _reserved_per_spec(c: int) -> bool:
    """Encodings the RV64C spec reserves even if a disassembler prints them."""
    q, f3 = c & 3, c >> 13
    b12 = (c >> 12) & 1
    rd = (c >> 7) & 0x1F
    if q == 0 and f3 == 0 and ((c >> 5) & 0xFF) == 0:
        return True                                   # c.addi4spn imm = 0
    if q == 1 and f3 == 3 and b12 == 0 and ((c >> 2) & 0x1F) == 0:
        return True                                   # c.lui / c.addi16sp imm = 0
    if q == 1 and f3 == 1 and rd == 0:
        return True                                   # c.addiw rd = 0
    if q == 2 and f3 in (2, 3) and rd == 0:
        return True                                   # c.lwsp / c.ldsp rd = 0
    if q == 2 and f3 == 4 and not b12 and rd == 0 and ((c >> 2) & 0x1F) == 0:
        return True                                   # c.jr x0
    return False


PAIRS = [
    ("c.addi4spn x8, x2, 1020", "addi x8, x2, 1020"),
    ("c.addi4spn x15, x2, 4", "addi x15, x2, 4"),
    ("c.lw x9, 124(x10)", "lw x9, 124(x10)"),
    ("c.lw x8, 0(x15)", "lw x8, 0(x15)"),
    ("c.sw x14, 64(x8)", "sw x14, 64(x8)"),
    ("c.nop", "addi x0, x0, 0"),
    ("c.addi x5, -32", "addi x5, x5, -32"),
    ("c.addi x31, 31", "addi x31, x31, 31"),
    ("c.addiw x9, -32", "addiw x9, x9, -32"),
    ("c.ld x8, 248(x15)", "ld x8, 248(x15)"),
    ("c.sd x9, 8(x10)", "sd x9, 8(x10)"),
    ("c.ldsp x31, 504(x2)", "ld x31, 504(x2)"),
    ("c.sdsp x1, 256(x2)", "sd x1, 256(x2)"),
    ("c.subw x8, x9", "subw x8, x8, x9"),
    ("c.addw x15, x14", "addw x15, x15, x14"),
    ("c.slli x6, 63", "slli x6, x6, 63"),
    ("c.srli x8, 40", "srli x8, x8, 40"),
    ("c.srai x9, 33", "srai x9, x9, 33"),
    ("c.li x7, -1", "addi x7, x0, -1"),
    ("c.addi16sp x2, -512", "addi x2, x2, -512"),
    ("c.addi16sp x2, 496", "addi x2, x2, 496"),
    ("c.lui x3, 0xfffe0", "lui x3, 0xfffe0"),
    ("c.lui x31, 31", "lui x31, 31"),
    ("c.srli x8, 31", "srli x8, x8, 31"),
    ("c.srai x15, 1", "srai x15, x15, 1"),
    ("c.andi x9, -32", "andi x9, x9, -32"),
    ("c.sub x8, x15", "sub x8, x8, x15"),
    ("c.xor x9, x10", "xor x9, x9, x10"),
    ("c.or x11, x12", "or x11, x11, x12"),
    ("c.and x13, x14", "and x13, x13, x14"),
    ("c.j .-2", "jal x0, .-2"),
    ("c.j .+1000", "jal x0, .+1000"),
    ("c.beqz x8, .-256", "beq x8, x0, .-256"),
    ("c.bnez x15, .+254", "bne x15, x0, .+254"),
    ("c.slli x6, 17", "slli x6, x6, 17"),
    ("c.lwsp x1, 252(x2)", "lw x1, 252(x2)"),
    ("c.jr x5", "jalr x0, 0(x5)"),
    ("c.mv x4, x9", "add x4, x0, x9"),
    ("c.ebreak", "ebreak"),
    ("c.jalr x7", "jalr x1, 0(x7)"),
    ("c.add x3, x30", "add x3, x3, x30"),
    ("c.swsp x31, 128(x2)", "sw x31, 128(x2)"),
]

PAIRS_FP = [
    ("c.fld f8, 248(x15)", "fld f8, 248(x15)"),
    ("c.fld f15, 0(x8)", "fld f15, 0(x8)"),
    ("c.fld f9, 64(x10)", "fld f9, 64(x10)"),
    ("c.fsd f9, 8(x10)", "fsd f9, 8(x10)"),
    ("c.fsd f14, 192(x9)", "fsd f14, 192(x9)"),
    ("c.fldsp f0, 0(x2)", "fld f0, 0(x2)"),
    ("c.fldsp f31, 504(x2)", "fld f31, 504(x2)"),
    ("c.fldsp f16, 32(x2)", "fld f16, 32(x2)"),
    ("c.fsdsp f1, 256(x2)", "fsd f1, 256(x2)"),
    ("c.fsdsp f0, 448(x2)", "fsd f0, 448(x2)"),
    ("c.fsdsp f31, 56(x2)", "fsd f31, 56(x2)"),
]


def _assemble(lines: list[str], rvc: bool) -> bytes:
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        src = tmp / "x.S"
        src.write_text(".text\n.option norelax\n" + ("" if rvc else ".option norvc\n") +
                       "\n".join(lines) + "\n")
        toolchain.run([toolchain.PREFIX + "as", "-march=rv64ifdc", "-mabi=lp64",
                       str(src), "-o", str(tmp / "x.o")])
        toolchain.run([toolchain.PREFIX + "objcopy", "-O", "binary", "-j", ".text",
                       str(tmp / "x.o"), str(tmp / "x.bin")])
        return (tmp / "x.bin").read_bytes()


def test_rvc_expansion_matches_assembler():
    for c_asm, base_asm in PAIRS + PAIRS_FP:
        # assemble each pair at the same address so pc-relative offsets agree
        c_bin = _assemble([c_asm], True)
        b_bin = _assemble([base_asm], False)
        assert len(c_bin) == 2, (c_asm, c_bin)
        c = int.from_bytes(c_bin, "little")
        exp = int.from_bytes(b_bin, "little")
        fp = c_asm.startswith("c.f")
        assert not fp or rvc_expand(c) is None        # without F/D: illegal
        got = rvc_expand(c, fp)
        assert got == exp, f"{c_asm}: model {got and hex(got)}, assembler {exp:#010x}"
