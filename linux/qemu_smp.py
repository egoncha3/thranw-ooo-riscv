#!/usr/bin/env python3
"""Boots the BusyBox system in QEMU with one or two processors and runs smptest there: linux/qemu_smp.py [--harts 2] [--scale 1] [--single]

First: HARTS=2 linux/build.sh. Kernel, root file system, firmware sources and device tree are the ones of our SoC; only the addresses of
UART, PLIC and power switch in the device tree are changed to those of QEMU's "virt" machine, so the processors, their interrupts
and OpenSBI's start of the second one are tried as they will be used. --single: QEMU runs the processors in turn in one thread.
Exit code 0: both processors came up, smptest's output is linux/smptest.expected, and the kernel didn't complain.
"""
import argparse
import os
import select
import subprocess
import sys
import time
from pathlib import Path

here = Path(__file__).resolve().parent
ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--harts", type=int, default=2, help="processors of the machine and the device tree; the kernel is the SMP one")
ap.add_argument("--scale", type=int, default=1)
ap.add_argument("--single", action="store_true")
ap.add_argument("--limit", type=float, default=600)
a = ap.parse_args()
out = Path(os.environ.get("LINUX_BUILD", here / "../build/linux")).resolve()
work = out / f"qemu_smp{a.harts}"
work.mkdir(exist_ok=True)
initrd = out / "initrd_smp2.cpio"

dts = subprocess.run([sys.executable, here / "smp-dts.py", str(a.harts)], input=(here / "rv64-sim.dts").read_text(), capture_output=True, text=True, check=True).stdout
for old, new in (("INITRD_END", f"{0x82400000 + initrd.stat().st_size:#x}"), ("<0x0 0xf4000000 0x0 0x4000000>", "<0x0 0xc000000 0x0 0x600000>"),
                 ("riscv,ndev = <7>", "riscv,ndev = <95>"), ("<0x0 0xf0001000 0x0 0x40>", "<0x0 0x10000000 0x0 0x100>"), ("reg-shift = <3>", "reg-shift = <0>"),
                 ("interrupts = <1>;", "interrupts = <10>;"), ("clock-frequency = <10000000>;\n\t\t\tcurrent", "clock-frequency = <3686400>;\n\t\t\tcurrent"),
                 ('"rv64-pipeline,sim-copy"', '"none"'), ("<0x0 0xf0000000 0x0 0x8>", "<0x0 0x100000 0x0 0x8>"), ("value = <0x1>", "value = <0x5555>")):
    assert dts.count(old) == 1, old
    dts = dts.replace(old, new)
(work / "virt.dts").write_text(dts)
subprocess.run(["dtc", "-q", "-I", "dts", "-O", "dtb", "-o", work / "virt.dtb", work / "virt.dts"], check=True)
subprocess.run(["make", "-s", "-C", out / "src/opensbi", "CROSS_COMPILE=riscv64-linux-gnu-", "PLATFORM=generic", "PLATFORM_RISCV_XLEN=64",
                "PLATFORM_RISCV_ISA=rv64imac_zicsr_zifencei", "PLATFORM_RISCV_ABI=lp64", "FW_TEXT_START=0x80000000", "FW_JUMP=y", "FW_JUMP_ADDR=0x80200000",
                "FW_JUMP_FDT_ADDR=0x82200000", f"FW_FDT_PATH={work / 'virt.dtb'}", f"O={work / 'ob'}", f"-j{os.cpu_count()}"], check=True)

cpu = "rv64,sstc=off,svadu=off,h=off,v=off,zicboz=off,zicbom=on,svpbmt=on,zawrs=off,zfa=off,zicond=off,zihintntl=off,zihintpause=off,zbc=off,f=off,d=off"
p = subprocess.Popen(["qemu-system-riscv64", "-machine", "virt", "-accel", "tcg,thread=" + ("single" if a.single else "multi"), "-smp", str(a.harts), "-cpu", cpu,
                      "-m", "64", "-nographic", "-no-reboot", "-bios", work / "ob/platform/generic/firmware/fw_jump.bin",
                      "-device", f"loader,file={out / 'kb_smp2/arch/riscv/boot/Image'},addr=0x80200000,force-raw=on",
                      "-device", f"loader,file={initrd},addr=0x82400000,force-raw=on"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
talk, seen, text, end = ["cat /proc/interrupts", f"smptest {a.scale}", "poweroff -f"], b"", b"", time.time() + a.limit
while time.time() < end:
    if select.select([p.stdout], [], [], 1)[0]:
        data = os.read(p.stdout.fileno(), 4096)
        if not data:
            break
        sys.stdout.buffer.write(data)
        sys.stdout.flush()
        seen, text = seen + data, text + data
        if talk and b"# " in seen[-4:] and seen.rstrip(b" ").endswith(b"#"):
            p.stdin.write(talk.pop(0).encode() + b"\n")
            p.stdin.flush()
            seen = b""
else:
    p.kill()
    sys.exit("\ntime is up")
p.wait()
lines = [x.strip() for x in text.decode(errors="replace").splitlines()]
want = (here / "smptest.expected").read_text().splitlines()
got = [x for x in lines if x[:2] in {w[:2] for w in want} and x[1:2] == " " or x.startswith(("smptest:", "WRONG"))]
if a.scale != 1:                                     # (the values of test 5 belong to scale 1)
    want, got = ([x for x in y if not x.startswith("5 ")] for y in (want, got))
bad = [x for x in lines if any(w in x for w in ("BUG", "WARNING", "Oops", "stall", "panic", "Unable to handle", "failed to come online"))]
if f"{a.harts} CPU" not in text.decode(errors="replace").split("Brought up")[-1][:40]:
    bad.append("the processors didn't come up")
if a.harts > 1 and f"# processor 1 was off {10 * a.scale} times" not in text.decode(errors="replace"):
    bad.append("smptest 9 couldn't turn the second processor off and on")
if got != want:
    bad += ["smptest's output isn't the expected one:"] + [f"  {x}" for x in got]
print("\n" + ("\n".join(bad) if bad else f"ok: {a.harts} processor(s), smptest as expected"))
sys.exit(bool(bad))
