"""Locations of the external test suites (fetched by scripts/fetch_suites.sh)."""

from __future__ import annotations

import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
THIRD_PARTY = ROOT / "third_party"

RISCV_TESTS = Path(os.environ.get("RISCV_TESTS_DIR", THIRD_PARTY / "riscv-tests"))
ARCH_TEST = Path(os.environ.get("ARCH_TEST_DIR", THIRD_PARTY / "riscv-arch-test"))

RISCV_TESTS_SUITES = ("rv64ui", "rv64um", "rv64ua", "rv64uc", "rv64mi", "rv64si",
                      "rv64uzba", "rv64uzbb", "rv64uzbs")
# The user-level suites also run in the "v" environment (Sv39, demand paging)
RISCV_TESTS_V_SUITES = ("rv64ui", "rv64um", "rv64ua", "rv64uc", "rv64uzba", "rv64uzbb", "rv64uzbs")

# With F and D: both environments
RISCV_TESTS_FP_SUITES = ("rv64uf", "rv64ud")

# riscv-tests programs that do not apply to this core
RISCV_TESTS_EXCLUDE = {
    "rv64ui-ma_data": "expects misaligned loads/stores to work; this core traps on them",
    "rv64mi-breakpoint": "needs debug triggers (Sdtrig), not implemented",
    "rv64mi-pmpaddr": "needs >= 1 PMP entry; this core has 0 (PMP CSRs read as zero)",
    "rv64ui-v-ma_data": "expects misaligned loads/stores to work; this core traps on them",
}


def riscv_tests_list() -> list[tuple[str, str]]:
    tests = []
    for suite in RISCV_TESTS_SUITES:
        src = RISCV_TESTS / "isa" / suite
        if src.is_dir():
            tests += [(suite, p.stem) for p in sorted(src.glob("*.S"))]
    return tests


def riscv_tests_v_list() -> list[tuple[str, str]]:
    tests = []
    for suite in RISCV_TESTS_V_SUITES:
        src = RISCV_TESTS / "isa" / suite
        if src.is_dir():
            tests += [(suite, p.stem) for p in sorted(src.glob("*.S"))]
    return tests


def riscv_tests_fp_list() -> list[tuple[str, str, str]]:
    """(environment, suite, name)"""
    tests = []
    for suite in RISCV_TESTS_FP_SUITES:
        src = RISCV_TESTS / "isa" / suite
        if src.is_dir():
            tests += [(env, suite, p.stem) for env in "pv" for p in sorted(src.glob("*.S"))]
    return tests


ARCH_TEST_SUITES = ("I", "M", "C", "privilege")
ARCH_TEST_FP_SUITES = ("F", "D")


def arch_test_dir(suite: str = "I") -> Path:
    # 2.7.4 has the F tests for RV32 only
    return ARCH_TEST / "riscv-test-suite" / ("rv32i_m" if suite == "F" else "rv64i_m") / suite


def arch_test_list(suites: tuple[str, ...] = ARCH_TEST_SUITES) -> list[tuple[str, str]]:
    tests = []
    for suite in suites:
        src = arch_test_dir(suite) / "src"
        if src.is_dir():
            tests += [(suite, p.stem) for p in sorted(src.glob("*.S"))]
    return tests
