"""riscv-tests on the core.

"p" environment (rv64ui/um/ua/uc/mi/si, rv64uzba/zbb/zbs): the unmodified
upstream env/p/riscv_test.h. Tests run in U-mode (mi: M, si: S) with the real
trap vector; pass/fail is reported by ECALL -> trap handler -> store to
`tohost`, which the linker script puts on the SoC's TOHOST register.

"v" environment (the user-level suites again): each test runs in U-mode
under Sv39, demand-paged by the upstream supervisor kernel (env/v/vm.c),
which handles the page faults this core raises for A/D bits (see env_v.py
for the two-line patch that reaches TOHOST).

rv64uf and rv64ud run in both environments on a core with F and D
(tests/common/fpu.py).
"""

from __future__ import annotations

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
import env_v  # noqa: E402
from suites import (RISCV_TESTS, RISCV_TESTS_EXCLUDE, riscv_tests_fp_list,  # noqa: E402
                    riscv_tests_list, riscv_tests_v_list)

TESTS = riscv_tests_list()
V_TESTS = riscv_tests_v_list()
FP_TESTS = riscv_tests_fp_list()
MARCH = "rv64imac_zba_zbb_zbs_zicsr_zifencei"
WORK = sim.BUILD / "riscv-tests"


def _params():
    for suite, name in TESTS:
        tid = f"{suite}-{name}"
        marks = []
        if tid in RISCV_TESTS_EXCLUDE:
            marks.append(pytest.mark.skip(reason=RISCV_TESTS_EXCLUDE[tid]))
        yield pytest.param(suite, name, marks=marks, id=tid)


@pytest.mark.skipif(not TESTS, reason=f"riscv-tests not found at {RISCV_TESTS} "
                                      "(run scripts/fetch_suites.sh)")
@pytest.mark.parametrize("suite,name", list(_params()))
def test_riscv_tests(suite, name):
    tid = f"{suite}-{name}"
    work = WORK / tid
    # Upstream's csr.S fails on purpose on a core with F when it is built without
    fp = tid == "rv64mi-csr" and fpu.core_has_fpu()
    elf = toolchain.compile_asm(
        RISCV_TESTS / "isa" / suite / f"{name}.S", work / f"{tid}.elf",
        includes=[RISCV_TESTS / "env" / "p", RISCV_TESTS / "isa" / "macros" / "scalar"],
        march=fpu.MARCH if fp else MARCH)
    image = toolchain.elf_to_image(elf)
    hex_file = toolchain.image_to_hex(image, work / f"{tid}.hex")

    # Sanity: the reference model must pass the same binary
    iss = RV64(image, fpu=fp).run()
    assert iss.tohost == 1, f"reference ISS failed {tid}: tohost={iss.tohost}"

    res = sim.run_program(tid, hex_file, work, expect_tohost=1, commit_log=True)
    check_commits(tid, image, res)


def _v_params():
    for suite, name in V_TESTS:
        tid = f"{suite}-v-{name}"
        marks = []
        if tid in RISCV_TESTS_EXCLUDE:
            marks.append(pytest.mark.skip(reason=RISCV_TESTS_EXCLUDE[tid]))
        yield pytest.param(suite, name, marks=marks, id=tid)


@pytest.mark.skipif(not V_TESTS, reason=f"riscv-tests not found at {RISCV_TESTS} "
                                        "(run scripts/fetch_suites.sh)")
@pytest.mark.parametrize("suite,name", list(_v_params()))
def test_riscv_tests_v(suite, name):
    tid = f"{suite}-v-{name}"
    work = WORK / tid
    _, image = env_v.build(RISCV_TESTS, RISCV_TESTS / "isa" / suite / f"{name}.S", tid, work,
                           MARCH)
    hex_file = toolchain.image_to_hex(image, work / f"{tid}.hex")

    iss = RV64(image).run()
    assert iss.tohost == 1, f"reference ISS failed {tid}: tohost={iss.tohost}"

    res = sim.run_program(tid, hex_file, work, expect_tohost=1, max_cycles=2_000_000,
                          commit_log=True)
    check_commits(tid, image, res)


@pytest.mark.skipif(not FP_TESTS, reason=f"riscv-tests not found at {RISCV_TESTS} "
                                         "(run scripts/fetch_suites.sh)")
@pytest.mark.parametrize("env,suite,name", FP_TESTS, ids=[f"{s}-{e}-{n}" for e, s, n in FP_TESTS])
def test_riscv_tests_fp(env, suite, name):
    rtl = fpu.require()
    tid = f"{suite}-{env}-{name}"
    work = WORK / tid
    src = RISCV_TESTS / "isa" / suite / f"{name}.S"
    if env == "p":
        elf = toolchain.compile_asm(
            src, work / f"{tid}.elf",
            includes=[RISCV_TESTS / "env" / "p", RISCV_TESTS / "isa" / "macros" / "scalar"],
            march=fpu.MARCH)
        image = toolchain.elf_to_image(elf)
    else:
        _, image = env_v.build(RISCV_TESTS, src, tid, work, fpu.MARCH)

    iss = RV64(image, fpu=True).run()
    assert iss.tohost == 1, f"reference ISS failed {tid}: tohost={iss.tohost}"
    # env/v calls a test passed when its first FP instruction is illegal, so
    # check that the test (user pages, below RAM) had none
    assert not [t for t in iss.traps if t[1] == 2 and t[0] < toolchain.BASE_ADDR], "an FP instruction trapped"
    if not rtl:
        return
    hex_file = toolchain.image_to_hex(image, work / f"{tid}.hex")
    res = sim.run_program(tid, hex_file, work, expect_tohost=1, max_cycles=2_000_000, commit_log=True)
    check_commits(tid, image, res, fpu=True)
