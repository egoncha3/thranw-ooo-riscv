#!/usr/bin/env python3
"""Boots a disk in QEMU (linux/qemu.sh) and types: linux/qemu_talk.py DISK.img [--limit S] [--icount] WAIT TEXT [WAIT TEXT ...]

Waits until the console shows WAIT, then types TEXT and enter. Everything the console says goes to standard output.
--icount: QEMU counts instructions, one per nanosecond, so times in the guest are 10^9 instructions; idle time is skipped.
The disk isn't changed (--write: it is).
"""
import argparse
import os
import select
import subprocess
import sys
import time
from pathlib import Path

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("disk")
ap.add_argument("--limit", type=float, default=600)
ap.add_argument("--icount", action="store_true")
ap.add_argument("--write", action="store_true")
ap.add_argument("talk", nargs="*")
a = ap.parse_args()
extra = (["-icount", "shift=0,sleep=off"] if a.icount else []) + ([] if a.write else ["-snapshot"])
p = subprocess.Popen([str(Path(__file__).with_name("qemu.sh")), a.disk, *extra], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
talk, end, seen = list(zip(a.talk[::2], a.talk[1::2])), time.time() + a.limit, b""
while time.time() < end:
    if select.select([p.stdout], [], [], 1)[0]:
        data = os.read(p.stdout.fileno(), 4096)
        if not data:
            break
        sys.stdout.buffer.write(data)
        sys.stdout.flush()
        seen += data
    if talk and talk[0][0].encode() in seen:
        time.sleep(0.3)
        p.stdin.write(talk.pop(0)[1].encode() + b"\n")
        p.stdin.flush()
        seen = b""
else:
    p.kill()
    sys.exit("\ntime is up")
sys.exit(p.wait() or len(talk))
