#!/usr/bin/env python3
"""Compare the reference ISS with QEMU on floating-point programs.

  python3 scripts/qemu_compare.py [-n RANDOM] [-k NAME] [--keep]

Runs the directed programs of tests/core/test_fp.py and N random ones (half
of them in S or U mode under Sv39) on the ISS and on qemu-system-riscv64,
and compares the final state word by word: x and f registers, fcsr, mstatus,
the scratch buffer and the checksum of the big array. The trap handler folds
every trap's cause, address and mstatus into x27, so traps are compared too.

It is an independent check of the ISS only; no RTL is involved. Left out:
programs that depend on misaligned accesses trapping (QEMU performs them) or
that use this SoC's devices.

How: the same binary runs on both. Its epilogue writes the final state to RAM
instead of SIGOUT. The ISS stops at the TOHOST store that follows; on QEMU's
"virt" machine that address is ordinary RAM, and the code after it sends the
state to the UART and ends the emulation.
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
for d in ("tests/common", "tests/core"):
    sys.path.insert(0, str(ROOT / d))

import programs  # noqa: E402
import test_fp  # noqa: E402
from iss import MS_FS, RV64  # noqa: E402

STREAM = 0x8010_0000                                 # beyond every program, inside the 2 MiB
QEMU = "qemu-system-riscv64"
CPU = "rv64,h=false,v=false,svadu=false,pmp=false,sstc=false,zfa=false,zfh=false,zfhmin=false"
# directed programs that can't agree: misaligned accesses, the CLINT, and FS
# after an instruction that only raises a flag (see QemuFS)
SKIP = {"fp_flags_after_long_op", "fp_device", "fp_fs_on", "fp_compressed", "fp_fault_state", "fp_faults_M",
        "fp_faults_S", "fp_faults_U", "fp_faults_int_M", "fp_faults_int_S", "fp_faults_int_U", "fp_fs_dirty"}

POSTLUDE = """
    li   x28, 0xF0000000         # the ISS ends here
    li   x29, 1
    sw   x29, 0(x28)
    li   x28, 0x10000000         # QEMU virt: UART
    li   x29, @STREAM@
4:  lbu  x27, 5(x28)
    andi x27, x27, 0x20
    beqz x27, 4b
    lbu  x27, 0(x29)
    sb   x27, 0(x28)
    addi x29, x29, 1
    bne  x29, x30, 4b
    li   x28, 0x100000           # ... and power off
    li   x29, 0x5555
    sw   x29, 0(x28)
"""


def to_ram(asm: str) -> str:
    """Redirect the epilogue's stream to RAM and add the QEMU ending."""
    head, tail = asm.split("\ndump:\n")
    epilogue, rest = tail.split("    li   x29, 1\n    sw   x29, 0(x30)\n")
    epilogue = epilogue.replace("csrr x26, minstret", "li   x26, 0")
    epilogue = epilogue.replace("li   x30, 0xF0000000", f"li   x30, {STREAM:#x}")
    epilogue = re.sub(r"sw   (x\d+), 8\(x30\)", r"sw   \1, 0(x30)\n    addi x30, x30, 4", epilogue)
    # QEMU's reset code leaves values in some registers
    head = head.replace("_start:\n", "_start:\n" + "".join(f"    li   x{r}, 0\n" for r in range(1, 32)), 1)
    return head + "\ndump:\n" + epilogue + POSTLUDE.replace("@STREAM@", hex(STREAM)) + rest


def final_state(iss: RV64, name: str) -> bytes:
    assert iss.run().tohost == 1, f"{name}: the ISS did not finish"
    return bytes(iss.ram[STREAM - 0x8000_0000:iss.x[30] - 0x8000_0000])


def compare(name: str, asm: str, work: Path) -> tuple[list[str], bool]:
    """(differences, whether QEMU's FS rule explains them)"""
    _, image = programs.build(name, to_ram(asm), work, fp=True)
    assert len(image) < STREAM - 0x8000_0000, f"{name}: too large"
    want = final_state(RV64(image, fpu=True), name)
    out = work / f"{name}.uart"
    subprocess.run([QEMU, "-machine", "virt", "-cpu", CPU, "-m", "2G", "-bios", "none", "-display", "none",
                    "-monitor", "none", "-serial", f"file:{out}", "-device",
                    f"loader,file={work / f'{name}.bin'},addr=0x80000000"], check=True, timeout=120)
    got = out.read_bytes()
    if got == want:
        return [], False
    if final_state(QemuFS(image, fpu=True), name) == got:
        return ["mstatus.FS"], True
    labels = [f"x{r}{half}" for r in [29] + [r for r in range(1, 32) if r != 29] for half in ("", "h")]
    labels += [f"buf[{i}]" for i in range(programs.BUF_WORDS)] + ["big", "mstatus", "mstatush", "fcsr"]
    labels += [f"f{r}{half}" for r in range(32) for half in ("", "h")]
    words = [(int.from_bytes(want[i:i + 4], "little"), int.from_bytes(got[i:i + 4], "little"))
             for i in range(0, len(want), 4)]
    return [f"{lb} ISS {a:08x} QEMU {b:08x}" for lb, (a, b) in zip(labels, words) if a != b] or \
        [f"{len(got)} bytes from QEMU, {len(want)} from the ISS"], False


class QemuFS(RV64):
    """QEMU 8.2 doesn't set FS to Dirty when an instruction that writes an x
    register (fle.d, fcvt.w.d) raises a flag. The privileged specification
    asks for it: fcsr is part of the state that FS describes. A program that
    differs is run again with QEMU's rule, and then has to agree."""

    def _execute_fp(self, inst, raw):
        fs = self.mstatus & MS_FS
        result = super()._execute_fp(inst, raw)
        if not self._wb:                             # no f register written
            self.mstatus = self.mstatus & ~MS_FS | fs
        return result


def directed() -> dict[str, str]:
    """Every program that test_fp.py's directed tests would run."""
    found: dict[str, str] = {}

    class Collected(Exception):
        pass

    def collect(name, asm, *_args, **_kw):
        found[name] = asm
        ref = RV64(programs.build(name, asm, Path(tmp), fp=True)[1], fpu=True).run()
        return ref

    test_fp.check_program = collect
    test_fp.fpu.ISS_ONLY = True
    with tempfile.TemporaryDirectory() as tmp:
        for name in test_fp.DIRECTED:
            test_fp.test_directed(name)
        for fn in ("fs_dirty", "fs_off", "fs_supervisor", "illegal_rounding_modes", "reserved_encodings",
                   "rounding_modes", "flags_accumulate", "boxing", "compressed", "fault_keeps_state"):
            getattr(test_fp, f"test_{fn}")()
    return {n: a for n, a in found.items() if n not in SKIP}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("-n", type=int, default=100, help="random programs (default 100)")
    ap.add_argument("-k", default="", help="only programs whose name contains this")
    ap.add_argument("--keep", action="store_true", help="keep the working directory")
    args = ap.parse_args()
    if not shutil.which(QEMU):
        sys.exit(f"{QEMU} not found")
    cases = directed()
    for seed in range(args.n):
        paged = test_fp.paged_config(seed // 2) if seed & 1 else None
        cases[f"random_{seed}"] = programs.random_program(9000 + seed, paged=paged, fp=True, portable=True)
    work = Path(tempfile.mkdtemp(prefix="qemu_compare_"))
    ran = bad = known = 0
    for name, asm in cases.items():
        if args.k not in name:
            continue
        ran += 1
        diff, explained = compare(name, asm, work)
        if explained:
            known += 1
        elif diff:
            bad += 1
            print(f"{name}: {len(diff)} words differ: " + "; ".join(diff[:6]))
    print(f"{ran} programs, {bad} differ, {known} only by QEMU's rule for mstatus.FS" + (f" (files in {work})" if args.keep else ""))
    if not args.keep:
        shutil.rmtree(work)
    return bad != 0


if __name__ == "__main__":
    sys.exit(main())
