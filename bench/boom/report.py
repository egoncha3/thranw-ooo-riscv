#!/usr/bin/env python3
"""Fills the tables of docs/boom-comparison.md (between <!-- NAME --> and <!-- end -->) from build/boom/results.json."""
import json, math, pathlib, re
root = pathlib.Path(__file__).resolve().parents[2]
res = json.loads((root / "build/boom/results.json").read_text()); doc = root / "docs/boom-comparison.md"
SIMS = [("boom-medium", "BOOM medium"), ("boom-large", "BOOM large"), ("boom-mega", "BOOM mega"), ("ours_two-wide", "Ours, 2 wide"), ("ours_release-all", "Ours, 3 wide"), ("ours_next-port", "*Next, not final*")]
FINAL = 5                                              # the best of these is bold


def head(sims, first=""):
    return [f"| {first} | " + " | ".join(n for _, n in sims) + " |", "|---|" + "---:|" * len(sims)]


def kernels(prog, sims=SIMS, tail=""):
    rows = {s: res[f"{s}{tail}|{prog}"] for s, _ in sims}; out = head(sims, "Cycles (IPC)")
    names = list(rows[sims[0][0]])
    for k in names:
        assert len({tuple(rows[s][k][1:]) for s, _ in sims}) == 1, (prog, k)
        best = min(rows[s][k][0] for s, _ in sims[:FINAL])
        cell = lambda j, c, i: f"{(b := '**' if c == best and j < FINAL else '')}{c:,}{b} ({i / c:.2f})"
        out.append(f"| {k} | " + " | ".join(cell(j, *rows[s][k][:2]) for j, (s, _) in enumerate(sims)) + " |")
    return out + ["| *IPC, geometric mean* | " + " | ".join(f"{mean(r):.2f}" for r in rows.values()) + " |"]


def mean(r):
    return math.exp(sum(math.log(v[1] / v[0]) for k, v in r.items() if k not in ("score", "valid")) / sum(k not in ("score", "valid") for k in r))


def summary():
    out = head(SIMS)
    def line(name, f, d=2):
        v = [f(s) for s, _ in SIMS]; out.append(f"| {name} | " + " | ".join(f"{(b := '**' if x == max(v[:FINAL]) and j < FINAL else '')}{x:.{d}f}{b}" for j, x in enumerate(v)) + " |")
    line("CoreMark/MHz", lambda s: res[f"{s}|coremark64_gc|0"]["score"])
    line("CoreMark, IPC", lambda s: mean(res[f"{s}|coremark64_gc|0"]))
    line("Dhrystone, DMIPS/MHz", lambda s: res[f"{s}|dhrystone_gc|0"]["score"])
    for p, n in (("bench", "`bench.c`, IPC"), ("benchw", "the same after 20 warm-up runs"), ("branchbench", "`branchbench.c`, IPC"), ("branchbenchw", "the same after 20 warm-up runs"),
                 ("mem", "`membench.c`, IPC"), ("membig", "the same, arrays of 512 KiB")):
        line(n, lambda s: mean(res[f"{s}|{p}_gc|0"]))
    for p, n in (("mem", "`membench.c`, memory 30 cycles away"), ("membig", "arrays of 512 KiB, memory 30 cycles away")):
        line(n, lambda s: mean(res[f"{s}|{p}_gc|30"]))
    return out


def options():
    out = ["| | medium | medium + SFB | large | large + SFB | mega | mega + SFB |", "|---|" + "---:|" * 6]
    s = [f"boom-{x}{y}" for x in ("medium", "large", "mega") for y in ("", "-sfb")]
    out.append("| CoreMark/MHz | " + " | ".join(f"{res[f'{x}|coremark64_gc|0']['score']:.2f}" for x in s) + " |")
    for p in ("bench", "branchbench", "benchw", "branchbenchw"):
        out.append(f"| {p}, IPC | " + " | ".join(f"{mean(res[f'{x}|{p}_gc|0']):.2f}" for x in s) + " |")
    t = lambda x: res[f"{x}|branchbenchw_gc|0"]["tree"][0]
    return out + ["| tree after warm-up, cycles | " + " | ".join(f"{t(x):,}" for x in s) + " |"]


def speed():                                           # clocks by Vivado (branch vivado-results), MHz
    mhz = {"boom-medium": 102.7, "ours_two-wide": 132.3, "ours_release-all": 129.9}
    out = ["| Millions per second | BOOM medium, 102.7 MHz | Ours, 2 wide, 132.3 MHz | Ours, 3 wide, 129.9 MHz | Ours 3 wide / BOOM medium | Large needs | Mega needs |", "|---|" + "---:|" * 6]
    for p, l, n in (("coremark64", 0, "CoreMark"), ("dhrystone", 0, "Dhrystone"), ("bench", 0, "`bench.c`"), ("branchbench", 0, "`branchbench.c`"), ("mem", 0, "`membench.c`"),
                    ("membig", 30, "`membench.c`, 512 KiB, slow memory")):
        i = {s: mean(res[f"{s}|{p}_gc|{l}"]) for s, _ in SIMS}; v = [i[s] * f for s, f in mhz.items()]
        out.append(f"| {n} | " + " | ".join(f"{x:.0f}" for x in v) + f" | {v[2] / v[0]:.1f} | " + " | ".join(f"{v[2] / i[s]:.0f} MHz" for s in ("boom-large", "boom-mega")) + " |")
    return out


def zb():
    o = SIMS[3:]; out = ["| | " + " | ".join(f"{n}, {i}" for _, n in o for i in ("rv64gc", "+ Zb*")) + " |", "|---|" + "---:|" * (2 * len(o))]
    out.append("| CoreMark/MHz | " + " | ".join(f"{res[f'{s}|coremark64_{i}|0']['score']:.2f}" for s, _ in o for i in ("gc", "zb")) + " |")
    out.append("| Dhrystone, DMIPS/MHz | " + " | ".join(f"{res[f'{s}|dhrystone_{i}|0']['score']:.2f}" for s, _ in o for i in ("gc", "zb")) + " |")
    for p in ("bench", "branchbench", "mem"):
        c = lambda s, i: sum(v[0] for v in res[f"{s}|{p}_{i}|0"].values())
        out.append(f"| {p}, cycles, sum | " + " | ".join(f"{c(s, i):,}" for s, _ in o for i in ("gc", "zb")) + " |")
    return out


T = {"summary": summary, "options": options, "speed": speed, "zb": zb, **{f"{p} {l}": (lambda p=p, l=l: kernels(f"{p}_gc|{l}")) for p in ("bench", "branchbench", "benchw", "branchbenchw", "mem", "membig") for l in (0, 30)}}
doc.write_text(re.sub(r"<!-- (.+?) -->\n.*?<!-- end -->", lambda m: "\n".join([f"<!-- {m[1]} -->", *T[m[1]](), "<!-- end -->"]), doc.read_text(), flags=re.S))
