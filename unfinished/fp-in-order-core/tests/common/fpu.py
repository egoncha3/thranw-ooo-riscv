"""Which floating-point tests can run on the selected core.

A core says that it has F and D in misa. core_has_fpu() asks the core itself
(a three-instruction program, run once per process), so the tests need no
setting: they are skipped on a core without F and D and start running when
its misa changes.

FPU_ISS_ONLY=1 runs the same programs on the reference ISS alone, without
any RTL. That checks the programs, the ISS and the suites' references.
"""

from __future__ import annotations

import os
from functools import lru_cache

import pytest

import sim
import toolchain
from iss import MISA_FD

# The code of FP tests is built with F and D (integer calling convention)
MARCH = "rv64imafdc_zba_zbb_zbs_zicsr_zifencei"
ISS_ONLY = os.environ.get("FPU_ISS_ONLY") == "1"

_PROBE = """
    .globl _start
_start:
    csrr x5, misa
    li   x6, 0xF0000000
    sw   x5, 8(x6)
    li   x5, 1
    sw   x5, 0(x6)
1:  j    1b
"""


@lru_cache(maxsize=None)
def core_has_fpu() -> bool:
    """Are F and D set in the core's misa?"""
    work = sim.BUILD / "core" / f"fpu_probe_{os.getpid()}"
    work.mkdir(parents=True, exist_ok=True)
    src = work / "probe.S"
    src.write_text(_PROBE)
    elf = toolchain.compile_asm(src, work / "probe.elf")
    hex_file = toolchain.image_to_hex(toolchain.elf_to_image(elf), work / "probe.hex")
    misa = sim.run_program("fpu_probe", hex_file, work)["signature"][0]
    return misa & MISA_FD == MISA_FD


def require() -> bool:
    """First line of every FP test: skips it on a core without F and D.
    Returns whether to run the RTL as well (False: ISS only)."""
    if ISS_ONLY:
        return False
    if not core_has_fpu():
        pytest.skip("the core has no F and D (FPU_ISS_ONLY=1 runs this on the ISS alone)")
    return True
