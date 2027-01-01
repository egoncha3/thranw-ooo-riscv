"""Litmus tests for two harts: makes a bare-metal program out of them, runs it, and compares the outcomes with what RVWMO allows.

    python3 tests/smp/litmus.py --on model                        the software model of two harts (model2.py), commits checked too
    python3 tests/smp/litmus.py --on qemu --iterations 20000      QEMU with two threads
    python3 tests/smp/litmus.py --on "build/two/Vrv64_soc +max=1000000000"     a simulator: gets +hex=FILE, +log=FILE as tests/stress has them
      --set classic,named,device,rand    --only MP+    --rand 300 (how many random ones)   --seed 1   --iterations 200
      --list: prints the outcomes of every test      --must: fails if no relaxed outcome was seen at all

A forbidden outcome is a failure (exit code 1). Allowed outcomes that no order of whole instructions could give ("relaxed") are
counted: if none ever shows up, the test never came near the interesting cases.
"""

from __future__ import annotations

import argparse
import itertools
import random
import re
import struct
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path[:0] = [str(HERE), str(ROOT / "tests" / "common")]

import litmus_tests as lt  # noqa: E402
import toolchain  # noqa: E402
from rvwmo import Op, Test, allowed  # noqa: E402

OBS = ["t3", "t4", "t5", "t6", "s10", "s11"]
VAL = ["a3", "a4", "a5", "a6", "a7", "s9"]
NPLACES = 32


# --------------------------------------------------------------------------------------------- program
def code(ops: list[Op]) -> str:
    """One hart's side: constants into registers first, then only the test's own instructions, then the results to `res`."""
    head, body = [], []
    left = {1: "lbu", 2: "lhu", 4: "lwu", 8: "ld"}
    right = {1: "sb", 2: "sh", 4: "sw", 8: "sd"}
    vals = [v for v in dict.fromkeys(o.val for o in ops if o.writes)]
    head += [f"li {VAL[i]}, {v:#x}" for i, v in enumerate(vals)]
    if any(o.kind in ("A", "LR", "SC") and o.off for o in ops):             # (atomics have no offset: another address register)
        head += [f"addi s{8 if x else 6}, a{x}, 4" for x in {o.loc for o in ops if o.off and o.kind in ("A", "LR", "SC")} if x < 2]
    for n, o in enumerate(ops):
        if o.kind == "F":
            body.append("fence.tso" if o.pred == "tso" else f"fence {o.pred}, {o.succ}")
            continue
        if o.kind == "B":
            body += [f"bnez {OBS[o.data]}, 1f", "1:"]
            continue
        base, off = f"a{o.loc}", o.off
        if off and o.kind in ("A", "LR", "SC"):
            if o.loc < 2:
                base, off = f"s{8 if o.loc else 6}", 0
            else:
                body.append("addi t2, a2, 4")
                base, off = "t2", 0
        if o.addr >= 0:
            body += [f"xor t0, {OBS[o.addr]}, {OBS[o.addr]}", f"add t0, t0, {base}"]
            base = "t0"
        ann = "." + ("aq" if o.aq else "") + ("rl" if o.rl else "") if o.aq or o.rl else ""
        ty = "d" if o.size == 8 else "w"
        if o.writes:
            v = VAL[vals.index(o.val)]
            if o.data >= 0:
                body += [f"xor t1, {OBS[o.data]}, {OBS[o.data]}", f"add t1, t1, {v}"]
                v = "t1"
        if o.kind == "R":
            body.append(f"{left[o.size]} {OBS[o.reg]}, {off}({base})")
        elif o.kind == "W":
            body.append(f"{right[o.size]} {v}, {off}({base})")
        elif o.kind == "A":
            body.append(f"amo{o.amo}.{ty}{ann} {OBS[o.reg]}, {v}, ({base})")
        elif o.kind == "LR":
            body.append(f"lr.{ty}{ann} {OBS[o.reg]}, ({base})")
        else:
            body.append(f"sc.{ty}{ann} {OBS[o.reg]}, {v}, ({base})")
    regs = [o.reg for o in ops if o.reg >= 0]
    tail = [f"sd {OBS[r]}, {8 * i}(s5)" for i, r in enumerate(regs)]
    return "\n".join("    " + x for x in head + [".balign 16"] + body + tail + ["ret"])


def places(g: random.Random) -> list[tuple[int, int, int]]:
    """Offsets of the three locations: anywhere, in one line, in neighbouring lines, in lines that share a set of the D$ (4 KiB apart)."""
    out = []
    for i in range(NPLACES):
        how = i % 4
        if how == 0:
            lines = g.sample(range(128), 3)
        elif how == 1:
            lines = [g.randrange(128)] * 3
        elif how == 2:
            first = g.randrange(120)
            lines = g.sample(range(first, first + 3), 3)
        else:
            first = g.randrange(128)
            lines = [first + 128 * k for k in g.sample(range(8), 3)]
        slots = g.sample(range(4), 3)
        out.append(tuple(32 * n + 8 * s for n, s in zip(lines, slots)))
    return out


def program(tests: list[Test], iterations: int, seed: int) -> str:
    out = [f"#define SEED {seed * 7919 + 1:#x}", f"#define NPLACES {NPLACES}", (HERE / "harness.S").read_text()]
    table = [".data", ".align 6", "places:"]
    table += [f"    .word {a}, {b}, {c}, 0" for a, b, c in places(random.Random(seed))]
    table.append("table:")
    for n, t in enumerate(tests):
        for h in (0, 1):
            out += [".balign 32", f"t{n}_{h}:", code(t.threads[h])]
        regs = [sum(o.reg >= 0 for o in ops) for ops in t.threads]
        table.append(f"    .dword t{n}_0, t{n}_1, {regs[0]}, {regs[1]}, {iterations}, {t.locs}, {0x4C540000 + n:#x}, {int(any(o.dev for ops in t.threads for o in ops))}")
    return "\n".join(out + table + ["    .dword 0, 0, 0, 0, 0, 0, 0, 0", ""])


def build(tests, iterations, seed, work: Path, qemu=False) -> tuple[Path, Path, bytes]:
    """(ELF, hex file, image)"""
    work.mkdir(parents=True, exist_ok=True)
    src = work / "litmus.S"
    src.write_text(program(tests, iterations, seed))
    elf = toolchain.compile_asm(src, work / "litmus.elf", defines=["QEMU"] if qemu else [])
    image = toolchain.elf_to_image(elf)
    return elf, toolchain.image_to_hex(image, work / "litmus.hex"), image


# --------------------------------------------------------------------------------------------- results
def parse(words: list[int], tests: list[Test]) -> list[Counter]:
    """The words that the program emits -> per test a Counter of outcomes"""
    if 0x4C54DEAD in words:
        i = words.index(0x4C54DEAD)
        raise RuntimeError("the program trapped: cause %#x at %#x (or too many different outcomes)" % tuple(words[i + 1:i + 3]))
    it, out = iter(words), []
    for n, t in enumerate(tests):
        if next(it, None) != 0x4C540000 + n:
            raise RuntimeError(f"output ends or is wrong at test {n}, {t.name}")
        hist = Counter()
        for _ in range(next(it)):
            count = next(it)
            hist[tuple(next(it) | next(it) << 32 for _ in range(len(t.regs()) + t.locs))] = count
        out.append(hist)
    if next(it, None) != 0x4C54FFFF:
        raise RuntimeError("the end of the output is missing")
    return out


def sequential(test: Test) -> set:
    """Outcomes of whole instructions one after the other (sequential consistency): everything a full fence apart."""
    full = Op("F", pred="iorw", succ="iorw")
    return allowed(Test(test.name, [[x for o in ops for x in (o, full)] for ops in test.threads], test.locs))


def show(test: Test, outcome: tuple) -> str:
    return " ".join([f"{t}:r{r}={v:#x}" for (t, r), v in zip(test.regs(), outcome)] +
                    [f"m{x}={v:#x}" for x, v in enumerate(outcome[len(test.regs()):])])


def judge(tests, hists, iterations, listing=False) -> dict:
    res = {"tests": len(tests), "bad": [], "could_relax": 0, "relaxed": 0, "runs": 0, "relaxed_runs": 0, "seen": 0, "allowed": 0, "by": Counter(), "relaxed_tests": set()}
    for t, hist in zip(tests, hists):
        ok, sc = allowed(t), sequential(t)
        if sum(hist.values()) != iterations:
            res["bad"].append(f"{t.name}: {sum(hist.values())} outcomes instead of {iterations}")
        for o, n in hist.items():
            if o not in ok:
                res["bad"].append(f"{t.name}: forbidden, {n} times: {show(t, o)}")
        weak = {o: n for o, n in hist.items() if o in ok and o not in sc}
        res["could_relax"] += bool(ok - sc)
        res["relaxed"] += bool(weak)
        if weak:
            res["by"][re.split(r"[+\d]", t.name)[0] if t.name[0] != "2" else "2+2W"] += 1
            res["relaxed_tests"].add(t.name)
        res["relaxed_runs"] += sum(weak.values())
        res["runs"] += sum(hist.values())
        res["seen"] += len(hist)
        res["allowed"] += len(ok)
        if listing:
            print(f"{t.name}: {len(hist)} of {len(ok)} allowed outcomes")
            for o, n in hist.most_common():
                print(f"  {n:8} {show(t, o)}" + ("" if o in sc else "   relaxed" if o in ok else "   FORBIDDEN"))
    return res


# --------------------------------------------------------------------------------------------- where it runs
def on_qemu(elf: Path, limit: float = 600) -> list[int]:
    run = subprocess.run(["qemu-system-riscv64", "-machine", "virt", "-accel", "tcg,thread=multi", "-smp", "2", "-m", "64", "-nographic", "-bios", "none",
                          "-monitor", "none", "-serial", "stdio", "-kernel", str(elf)], capture_output=True, timeout=limit, stdin=subprocess.DEVNULL)
    return [int(x, 16) for x in run.stdout.split()]


def on_simulator(cmd: str, hex_file: Path, work: Path) -> list[int]:
    log = work / "log"
    log.unlink(missing_ok=True)
    run = subprocess.run([*cmd.split(), f"+hex={hex_file}", f"+log={log}"], capture_output=True, text=True, cwd=work)
    if run.returncode or not log.exists():
        raise RuntimeError("simulation: " + (run.stdout + run.stderr)[-500:])
    return [w[0] for k, *w in struct.iter_unpack("<9Q", log.read_bytes()) if k == 3]


def select(sets: str, only: str = "", rand: int = 200, seed: int = 0) -> list[Test]:
    out = []
    for s in sets.split(","):
        out += {"classic": lt.classic, "named": lt.named, "device": lambda: [t for t, _, _ in lt.device()], "rand": lambda: [lt.rand(seed * 100000 + i) for i in range(rand)]}[s]()
    return [t for t in out if re.search(only, t.name)]


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--on", default="model")
    p.add_argument("--set", default="classic,named,device,rand")
    p.add_argument("--only", default="")
    p.add_argument("--rand", type=int, default=300)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--iterations", type=int, default=200)
    p.add_argument("--chunk", type=int, default=100, help="tests per program")
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--list", action="store_true")
    p.add_argument("--must", action="store_true")
    a = p.parse_args()
    tests = select(a.set, a.only, a.rand, a.seed)
    chunks = [tests[i:i + a.chunk] for i in range(0, len(tests), a.chunk)]
    tag = re.sub(r"\W", "_", a.on)[:20]
    t0 = time.time()
    if a.on == "model":
        import model2
        from concurrent.futures import ProcessPoolExecutor as Pool
    else:
        Pool = ThreadPoolExecutor

    jobs = [(c, a.iterations, a.seed + i, ROOT / "build/litmus" / f"{tag}_{i}") for i, c in enumerate(chunks)]
    if a.on == "model":
        with Pool(a.jobs) as pool:
            words = list(pool.map(model2.litmus, jobs))
    else:
        def one(job):
            elf, hex_file, _ = build(*job, qemu=a.on == "qemu")
            return on_qemu(elf) if a.on == "qemu" else on_simulator(a.on, hex_file, job[3])
        with Pool(a.jobs if a.on != "qemu" else max(1, a.jobs // 2)) as pool:
            words = list(pool.map(one, jobs))
    hists = list(itertools.chain.from_iterable(parse(w, c) for w, c in zip(words, chunks)))
    r = judge(tests, hists, a.iterations, a.list)
    for b in r["bad"][:20]:
        print("FAIL", b)
    print(f"{r['tests']} tests on {a.on}, {r['runs']} runs, {len(r['bad'])} forbidden or wrong; {r['seen']} of {r['allowed']} allowed outcomes seen; "
          f"relaxed ones in {r['relaxed']} of the {r['could_relax']} tests that have any, {r['relaxed_runs']} runs; {time.time() - t0:.0f} s")
    print("tests with relaxed outcomes, by shape:", ", ".join(f"{k} {v}" for k, v in sorted(r["by"].items())) or "none")
    return int(bool(r["bad"]) or a.must and not r["relaxed"])


if __name__ == "__main__":
    sys.exit(main())
