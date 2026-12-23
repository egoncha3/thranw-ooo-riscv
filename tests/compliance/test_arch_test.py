"""riscv-arch-test 2.7.4: rv64i_m/I, rv64i_m/M, rv64i_m/C and rv64i_m/privilege.

The core streams its signature region out through SIGOUT (see
sw/arch-test-env/model_test.h); it must match the suite's reference_output
word for word. The reference ISS is checked against the same file first, so a
mismatch points at the RTL.

rv64i_m/D and rv32i_m/F (the release has no F tests for RV64) run on a core
with F and D (tests/common/fpu.py). The F tests are built as the RV32 suite
builds them, with 32-bit operands and signature words, which RV64 code can
do as well: the instructions behave the same in the bits that are stored.

(The references for the misaligned branch/jump-target tests were generated
for a core with C, where 2-byte-aligned targets are legal: this core has C,
so they now apply unchanged.)
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "common"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import fpu  # noqa: E402
import sim  # noqa: E402
import toolchain  # noqa: E402
from commit_check import check_commits  # noqa: E402
from iss import RV64  # noqa: E402
from suites import ARCH_TEST, ARCH_TEST_FP_SUITES, arch_test_dir, arch_test_list  # noqa: E402

TESTS = arch_test_list()
FP_TESTS = arch_test_list(ARCH_TEST_FP_SUITES)
ENV = toolchain.SW / "arch-test-env"
WORK = sim.BUILD / "arch-test"

# GNU as (binutils >= 2.39 or so) rejects `la x0, sym`, which the 2.7.x
# TEST_JALR_OP macro emits when rd == x0. We include a patched copy of
# arch_test.h whose LA() expands `la x0` to the equivalent auipc/addi pair
# (same 8 bytes, so code layout and signatures are unchanged).
LA_FIX_MACRO = r"""
.macro LA_IMPL reg, val
.ifc \reg, x0
.Lla_fix\@: auipc x0, %pcrel_hi(\val)
        addi  x0, x0, %pcrel_lo(.Lla_fix\@)
.else
        la    \reg, \val
.endif
.endm
"""


def patched_env() -> Path:
    src = ARCH_TEST / "riscv-test-suite" / "env" / "arch_test.h"
    dst_dir = WORK / "_env"
    dst_dir.mkdir(parents=True, exist_ok=True)
    text = src.read_text()
    patched = text.replace("la reg,val;", "LA_IMPL reg,val;")
    assert patched != text, "arch_test.h layout changed; update the LA patch"
    marker = "#ifndef RVMODEL_SET_MSW_INT"
    patched = patched.replace(marker, LA_FIX_MACRO + "\n" + marker, 1)
    # Other pytest workers may be compiling with it: never leave it half written
    dst = dst_dir / "arch_test.h"
    if not dst.exists() or dst.read_text() != patched:
        tmp = dst_dir / f"arch_test.{os.getpid()}.tmp"
        tmp.write_text(patched)
        os.replace(tmp, dst)
    return dst_dir


def case_defines(src: Path) -> list[str]:
    """The `def NAME=VALUE` macros RISCOF would pass from RVTEST_CASE lines."""
    defs = sorted(set(re.findall(r"def\s+(\w+)\s*=\s*(\w+)", src.read_text())))
    # TEST_CASE_1 is already #defined by arch_test.h
    return [f"{k}={v}" for k, v in defs if k != "TEST_CASE_1"]


def arch_march(src: Path) -> str:
    """-march from the test's RVTEST_ISA (as RISCOF does): the references
    depend on code layout, so compressed code must only appear in RV64IC tests."""
    isa = re.search(r'RVTEST_ISA\("RV64([A-Z]+)', src.read_text()).group(1)
    return "rv64" + "".join(x.lower() for x in "IMAC" if x in isa) + "_zicsr_zifencei"


def read_reference(suite: str, name: str) -> list[int]:
    ref = arch_test_dir(suite) / "references" / f"{name}.reference_output"
    return [int(line, 16) for line in ref.read_text().split() if line.strip()]


@pytest.mark.skipif(not TESTS, reason=f"riscv-arch-test not found at {ARCH_TEST} "
                                      "(run scripts/fetch_suites.sh)")
@pytest.mark.parametrize("suite,name", TESTS, ids=[f"{s}-{n}" for s, n in TESTS])
def test_arch_test(suite, name):
    tid = f"{suite}-{name}"
    work = WORK / tid
    src = arch_test_dir(suite) / "src" / f"{name}.S"
    elf = toolchain.compile_asm(
        src, work / f"{tid}.elf",
        includes=[ENV, patched_env(), ARCH_TEST / "riscv-test-suite" / "env"],
        defines=["XLEN=64", *case_defines(src)], march=arch_march(src))
    image = toolchain.elf_to_image(elf)
    hex_file = toolchain.image_to_hex(image, work / f"{tid}.hex")

    iss = RV64(image).run()
    assert iss.tohost == 1, f"reference ISS did not finish {tid}"
    expected = read_reference(suite, name)
    assert iss.signature == expected, "reference ISS disagrees with reference_output"

    res = sim.run_program(tid, hex_file, work, expect_tohost=1, expect_sig=expected,
                          max_cycles=2_000_000, commit_log=True)
    check_commits(tid, image, res)


@pytest.mark.skipif(not FP_TESTS, reason=f"riscv-arch-test not found at {ARCH_TEST} "
                                         "(run scripts/fetch_suites.sh)")
@pytest.mark.parametrize("suite,name", FP_TESTS, ids=[f"{s}-{n}" for s, n in FP_TESTS])
def test_arch_test_fp(suite, name):
    rtl = fpu.require()
    tid = f"{suite}-{name}"
    work = WORK / tid
    src = arch_test_dir(suite) / "src" / f"{name}.S"
    bits, march = (32, "rv64if_zicsr_zifencei") if suite == "F" else (64, "rv64ifd_zicsr_zifencei")
    elf = toolchain.compile_asm(
        src, work / f"{tid}.elf",
        includes=[ENV, patched_env(), ARCH_TEST / "riscv-test-suite" / "env"],
        defines=[f"XLEN={bits}", f"FLEN={bits}", *case_defines(src)], march=march)
    image = toolchain.elf_to_image(elf)

    iss = RV64(image, fpu=True).run()
    assert iss.tohost == 1, f"reference ISS did not finish {tid}"
    expected = read_reference(suite, name)
    assert iss.signature == expected, "reference ISS disagrees with reference_output"
    if not rtl:
        elf.unlink()                                  # (some are 20 MB)
        elf.with_suffix(".bin").unlink()
        return
    hex_file = toolchain.image_to_hex(image, work / f"{tid}.hex")
    res = sim.run_program(tid, hex_file, work, expect_tohost=1, expect_sig=expected,
                          max_cycles=20_000_000, commit_log=True)
    check_commits(tid, image, res, fpu=True)
