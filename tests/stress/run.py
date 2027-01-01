"""Random programs around abandoned work, many and fast.

    python3 tests/stress/run.py --core ooo --n 1000 [--seed 0] [--l2 0|4|256] [--rob 32|64] [--jobs 4]
    python3 tests/stress/run.py --core ooo --one 1234            one program, its files kept

programs.random_stress makes them; a C++ test bench (stress_main.cpp) runs them, with the
invariants of checks.sv watching; the ISS compares every commit, as in tests/core. About 50 times
as fast as those, but Verilator only. A seed always gives the same program, interrupts and
memory latency. RTL_DIR=: another copy of the RTL (to see whether an injected bug is found).
Exit code 1 if anything failed.
"""

from __future__ import annotations

import argparse
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tests" / "common"), str(ROOT / "tests" / "core")]

import programs  # noqa: E402
from commit_check import IRQ_BIT, check_commits  # noqa: E402

RTL = Path(os.environ.get("RTL_DIR", ROOT / "rtl")).resolve()
BUILD = Path(os.environ.get("BUILD_DIR", ROOT / "build")).resolve() / "stress"
SIGNED = 1 << 63


def build(a) -> Path:
    tag = f"{a.core}_rob{a.rob}_l2{a.l2}_c{a.cache}" + ("_bpsmall" if a.bp_small else "") + ("_nochk" if a.no_checks else "") + ("_2wide" if a.width == 2 else "") + ("_nofp" if a.no_fpu else "") + ("_nocopies" if a.no_copies else "") + ("_noexwr" if a.no_ex_wr else "") + ("" if RTL == ROOT / "rtl" else "_" + RTL.parent.name)
    out = BUILD / tag
    out.mkdir(parents=True, exist_ok=True)
    make = subprocess.run(["make", "-s", "--no-print-directory", "print-rtl"], cwd=ROOT, capture_output=True, text=True, check=True)
    rtl = [str(RTL / Path(f).name) for f in make.stdout.split()]
    ooo = a.core == "ooo"
    big = re.search(r"OOO_IC_KB = (\d+)", (RTL / "rv64_pkg.sv").read_text())[1]
    cmd = ["verilator", "-cc", "--exe", "--build", "--build-jobs", "0", "-O3", "--x-assign", "unique", "--x-initial", "unique",
           "-Wno-fatal", "-Wno-lint", "-Wno-style", "-CFLAGS", "-O2", "--top-module", "rv64_soc",
           f"-GOOO={int(ooo)}", f"-GROB={a.rob}", f"-GL2_KB={a.l2}", f"-GIC_KB={big if ooo and a.cache == 16 else a.cache}", f"-GDC_KB={a.cache}",
           f"-GWIDTH={a.width}", f"-GFPU={int(not a.no_fpu)}", f"-GCOPIES={int(not a.no_copies)}", f"-GEX_WR={int(not a.no_ex_wr)}", "-Mdir", str(out)]
    if a.bp_small:
        cmd.append("-DBP_SMALL")
    if not ooo:                                               # (what isn't there can't be bound)
        cmd.append("-DNO_OOO")
    run = subprocess.run(cmd + rtl + ([] if a.no_checks else [str(ROOT / "tests/stress/checks.sv")]) + [str(ROOT / "tests/stress/stress_main.cpp")],
                         capture_output=True, text=True)
    if run.returncode:
        sys.exit(run.stdout[-3000:] + run.stderr[-6000:])
    return out / "Vrv64_soc"


def one(exe: Path, seed: int, work: Path, keep: bool = False, fpu: bool = True) -> tuple[int, str, dict]:
    """(seed, "" or what went wrong, numbers)"""
    rng = random.Random(f"run {seed}")
    work = work / f"s{seed}"
    name = "p"
    minlat, maxlat = rng.choice([(0, 0), (0, 6), (4, 12), (20, 12), (30, 40)])
    asm = programs.random_stress(seed, slow=minlat >= 20)
    hex_file, image = programs.build(name, asm, work, fp=True)
    log = work / "log"
    cmd = [str(exe), f"+hex={hex_file}", f"+log={log}", f"+mem_minlat={minlat}", f"+mem_maxlat={maxlat}",
           f"+mem_seed={rng.randrange(1, 1 << 30)}", f"+verilator+seed+{rng.randrange(1, 1 << 30)}", "+verilator+rand+reset+2"]
    if rng.random() < 0.7:
        cmd.append(f"+irq={rng.randrange(1 << 30)},{(20, 400)[minlat >= 20]},{rng.choice([500, 1500, 4000])}")
    run = subprocess.run(cmd, capture_output=True, text=True, cwd=work, errors="replace")
    bad, nums = "", {}
    if run.returncode or not log.exists():
        text = run.stdout + run.stderr
        found = re.search(r"INVARIANT.*", text)
        bad = found.group(0) + " " + " ".join(re.findall(r"special: .*", text)) if found else "simulation: " + text[-300:]
    else:
        res = {"commits": [], "traps": [], "signature": [], "uart": []}
        for k, *w in struct.iter_unpack("<9Q", log.read_bytes()):
            if k == 1:
                res["commits"].append([w[0], w[1], -1 if w[2] == (1 << 64) - 1 else w[2], w[3], -1 if w[4] == (1 << 64) - 1 else w[4], *w[5:]])
            elif k == 5:
                res["tohost"], cycles, reason = w[:3]
            else:
                {2: res["traps"], 3: res["signature"], 4: res["uart"]}[k].append(w[:3] if k == 2 else w[0])
        nums = {"cycles": cycles, "instructions": len(res["commits"]), "traps": len(res["traps"]),
                "interrupts": sum(t[0] >= IRQ_BIT for t in res["traps"])}
        try:
            if reason != 1:
                res["tohost"] = None
            iss = check_commits(name, image, res, fpu=fpu)
            assert res["tohost"] == 1, f"tohost {res['tohost']}"
            assert [t[:2] for t in res["traps"]] == [[c, pc] for pc, c, _ in iss.result.traps], "traps differ"
            assert res["signature"] == iss.result.signature, "signature differs"
            assert bytes(res["uart"]) == bytes(iss.uart.sent), "UART output differs"
        except Exception as e:  # noqa: BLE001 (whatever it is: this seed failed)
            text = f"{type(e).__name__}: {e}"
            if reason != 1:
                text = f"{('cycle limit', '', 'HANG: nothing committed', 'stopped')[reason]} at cycle {cycles}, " \
                       f"last pc {res['commits'][-1][0]:#x}; {text}"
            bad = text[:1500]
    if not bad and not keep:
        shutil.rmtree(work, ignore_errors=True)
    elif bad:
        (work / "error.txt").write_text(" ".join(cmd) + "\n" + bad + "\n")
    return seed, bad, nums


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--core", choices=["ooo", "inorder"], default="ooo")
    p.add_argument("--n", type=int, default=200)
    p.add_argument("--seed", type=int, default=0, help="the first one")
    p.add_argument("--one", type=int)
    p.add_argument("--l2", type=int, default=0)
    p.add_argument("--rob", type=int, default=32)
    p.add_argument("--cache", type=int, default=16, help="KiB of I$ and D$: 4, 8, 16 (out of order then an I$ of 32)")
    p.add_argument("--bp-small", action="store_true", help="tiny predictor tables")
    p.add_argument("--no-checks", action="store_true", help="without checks.sv: only what the ISS notices")
    p.add_argument("--width", type=int, default=3, help="of the OOO core: 2 or 3")
    p.add_argument("--no-copies", action="store_true", help="the OOO core with COPIES=0")
    p.add_argument("--no-ex-wr", action="store_true", help="the OOO core with EX_WR=0")
    p.add_argument("--no-fpu", action="store_true", help="a core without F and D: FP instructions trap")
    p.add_argument("--jobs", type=int, default=os.cpu_count())
    p.add_argument("--stop", type=int, default=20, help="end after so many failures")
    p.add_argument("--minutes", type=float, default=0, help="end after so much time")
    a = p.parse_args()
    exe = build(a)
    work = BUILD / ("run_" + exe.parent.name)
    if a.one is not None:
        _, bad, nums = one(exe, a.one, work, True, not a.no_fpu)
        print(nums, bad or "ok", work / f"s{a.one}", sep="\n")
        return int(bool(bad))
    t0, done, fails, total = time.time(), 0, 0, Counter()
    with ProcessPoolExecutor(a.jobs) as pool:
        todo = iter(range(a.seed, a.seed + a.n))
        running = {pool.submit(one, exe, s, work, False, not a.no_fpu) for _, s in zip(range(2 * a.jobs), todo)}
        while running:
            f = next(as_completed(running))
            running.discard(f)
            seed, bad, nums = f.result()
            done += 1
            total.update(nums)
            if bad:
                fails += 1
                print(f"FAIL seed {seed}: {' | '.join(bad.splitlines())[:400]}", flush=True)
            if fails < a.stop and not (a.minutes and time.time() - t0 > 60 * a.minutes):
                running |= {pool.submit(one, exe, s, work, False, not a.no_fpu) for _, s in zip(range(1), todo)}
    print(f"{exe.parent.name}: {done} programs from seed {a.seed}, {fails} failed, {dict(total)}, {time.time() - t0:.0f} s")
    return int(fails > 0)


if __name__ == "__main__":
    sys.exit(main())
