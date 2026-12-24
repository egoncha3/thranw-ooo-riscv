#!/usr/bin/env python3
"""Runs the comparison's programs on the simulators of sims.sh: bench/boom/run.py [--jobs N] SIM[,SIM...] PROGRAM[,PROGRAM...] LATENCY[,...]

SIM: ours, ours_three-wide, boom-medium, ...   PROGRAM: bench, coremark64, ... (gc binaries) or coremark64:zb
Adds to build/boom/results.json; --table prints what is there as Markdown. Checksums, instruction counts and CoreMark's CRCs
must be the same on every core that runs the same binary.
"""
import argparse, json, math, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

W = Path(__file__).resolve().parents[2] / "build" / "boom"
KERNELS = {"bench": ["matmul", "qsort", "crc32", "sieve"],
           "branchbench": ["lexer", "interp", "bsearch", "tree", "recurse", "match", "lz", "calls"],
           "mem": ["triad", "copy", "stride", "chase", "update", "histogram", "scatter"]}
KERNELS |= {"membig": KERNELS["mem"], "benchw": KERNELS["bench"], "branchbenchw": KERNELS["branchbench"]}
STORE = W / "results.json"


def run(job):
    sim, prog, lat = job
    name, _, isa = prog.partition(":")
    out = subprocess.run([W / f"sim_{sim}" / "Vtop", f"+hex={W}/prog/{name}_{isa or 'gc'}.hex", f"+mem_minlat={lat}"],
                         capture_output=True, text=True, errors="replace").stdout
    key = f"{sim}|{name}_{isa or 'gc'}|{lat}"
    if "END ok" not in out:
        return key, {"error": out[-300:]}
    sig = [int(x) for x in re.findall(r"^SIG (\d+)", out, re.M)]
    if name in KERNELS:
        return key, {k: sig[3 * i:3 * i + 3] for i, k in enumerate(KERNELS[name])}
    if name == "dhrystone":
        return key, {"all": sig[:2] + [sig[3]], "score": round(sig[2] * 1e6 / sig[0] / 1757, 3)}
    c, i, n = map(int, re.search(r"cycles (\d+) instructions (\d+) iterations (\d+)", out).groups())
    crc = int(re.search(r"crcfinal\s*: 0x(\w+)", out)[1], 16)
    return key, {"all": [c, i, crc], "score": round(n * 1e6 / c, 3), "valid": "Correct operation validated" in out}


def table(res):
    sims = sorted({k.split("|")[0] for k in res})
    for prog, lat in sorted({tuple(k.split("|")[1:]) for k in res}):
        have = [s for s in sims if f"{s}|{prog}|{lat}" in res]
        rows = {s: res[f"{s}|{prog}|{lat}"] for s in have}
        kernels = [k for k in rows[have[0]] if k not in ("score", "valid")]
        print(f"\n{prog}, memory {lat} cycles away (cycles, IPC)\n\n| | " + " | ".join(have) + " |\n|---|" + "---:|" * len(have))
        for k in kernels:
            if len({tuple(rows[s][k][1:]) for s in have}) != 1:
                print(f"DIFFERENT RESULTS in {k}: { {s: rows[s][k][1:] for s in have} }")
            print(f"| {k} | " + " | ".join(f"{rows[s][k][0]:,} ({rows[s][k][1] / rows[s][k][0]:.2f})" for s in have) + " |")
        if len(kernels) > 1:
            g = {s: math.exp(sum(math.log(rows[s][k][1] / rows[s][k][0]) for k in kernels) / len(kernels)) for s in have}
            print("| IPC, geometric mean | " + " | ".join(f"{g[s]:.3f}" for s in have) + " |")
        elif "score" in rows[have[0]]:
            print("| score per MHz | " + " | ".join(f"{rows[s]['score']:.2f}{'' if rows[s].get('valid', True) else ' (short run)'}" for s in have) + " |")


p = argparse.ArgumentParser()
p.add_argument("what", nargs="*"); p.add_argument("--jobs", type=int, default=4); p.add_argument("--table", action="store_true")
a = p.parse_args()
res = json.loads(STORE.read_text()) if STORE.exists() else {}
if a.what:
    sims, progs, lats = (x.split(",") for x in a.what)
    with ThreadPoolExecutor(a.jobs) as ex:
        for f in as_completed([ex.submit(run, j) for j in [(s, q, l) for q in progs for l in lats for s in sims]]):
            key, r = f.result()
            if "error" in r:
                print("FAILED", key, r["error"]); continue
            res[key] = r; STORE.write_text(json.dumps(res, indent=0, sort_keys=True))
if a.table:
    table(res)
