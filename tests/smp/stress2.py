"""Random programs for two harts that fight for a few cache lines, checked commit by commit (smp_check.py):

    python3 tests/smp/stress2.py --n 50 [--seed 0] [--bug NAME]         on the software model

Loads, stores and atomics of all sizes, LR/SC loops and single tries, fences, .aq/.rl, address, data and control dependencies, unpredictable
branches, FENCE.I, whole lines written by four stores. program(seed) is the assembler text: another test bench can run it, too, if it
records what smp_check.py needs.
"""

from __future__ import annotations

import argparse
import random
import sys
import time
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tests" / "common"), str(Path(__file__).resolve().parent)]

import model2  # noqa: E402
import smp_check  # noqa: E402
import toolchain  # noqa: E402

REGS = ["t3", "t4", "t5", "t6", "s8", "s9", "s10", "s11"]          # values; a0 to a5: addresses of lines, a6: a counter, a7: an unpredictable bit
FENCES = ["rw, rw", "r, rw", "rw, w", "w, w", "r, r", "w, r", "r, w"]


def body(g: random.Random, n: int) -> list[str]:
    out, label = [], iter(range(10 ** 6))
    lines = g.choice((2, 3, 6))

    def place(size):
        return g.randrange(0, 32, size), f"a{g.randrange(lines)}"

    def base(reg, off=0):                            # the address in t0: with an address dependency, or an offset that atomics can't have
        if g.random() < 0.3:
            r = g.choice(REGS)
            return [f"xor t0, {r}, {r}", f"add t0, t0, {reg}"] + ([f"addi t0, t0, {off}"] if off else []), "t0"
        return ([f"addi t0, {reg}, {off}"], "t0") if off else ([], reg)
    while len(out) < n:
        kind = g.choices(("load", "store", "amo", "lrsc", "loop", "fence", "branch", "alu", "line", "fencei"), (34, 26, 8, 4, 3, 8, 7, 8, 2, 0.5))[0]
        r, v = g.choice(REGS), g.choice(REGS)
        size = g.choice((1, 2, 4, 8, 8))
        off, a = place(size)
        if kind == "load":
            pre, b = base(a) if g.random() < 0.3 else ([], a)
            out += pre + [f"{({1: ('lb', 'lbu'), 2: ('lh', 'lhu'), 4: ('lw', 'lwu'), 8: ('ld', 'ld')})[size][g.randrange(2)]} {r}, {off}({b})"]
        elif kind == "store":
            pre, b = base(a) if g.random() < 0.2 else ([], a)
            out += [f"addi {v}, {v}, {g.randrange(1, 99)}"] * (g.random() < 0.5) + pre + [f"{ {1: 'sb', 2: 'sh', 4: 'sw', 8: 'sd'}[size]} {v}, {off}({b})"]
        elif kind in ("amo", "lrsc", "loop"):
            size = g.choice((4, 8))
            off, a = place(size)
            pre, b = base(a, off)
            ann = [g.choice(("", "", ".aq", ".rl", ".aqrl")) for _ in range(2)]
            ty = "w" if size == 4 else "d"
            if kind == "amo":
                out += pre + [f"amo{g.choice(('swap', 'add', 'xor', 'and', 'or', 'min', 'maxu'))}.{ty}{ann[0]} {g.choice([r, 'x0'])}, {v}, ({b})"]
            else:
                n_ = next(label)
                lr = ann[0].replace(".rl", ".aqrl").replace(".aqaqrl", ".aqrl")
                out += pre + [f"{100 + n_}:"] + [f"lr.{ty}{lr} {r}, ({b})", f"addi t1, {r}, {g.randrange(1, 9)}", f"sc.{ty}{ann[1]} t2, t1, ({b})"]
                if kind == "loop":
                    out.append(f"bnez t2, {100 + n_}b")
        elif kind == "fence":
            out.append("fence.tso" if g.random() < 0.15 else f"fence {g.choice(FENCES)}")
        elif kind == "branch":
            n_ = 100 + next(label)
            out += [f"andi t1, {r}, {1 << g.randrange(6)}", f"{g.choice(('beqz', 'bnez'))} t1, {n_}f", f"xori {v}, {v}, {g.randrange(1, 2000)}"]
            out += [f"sd {v}, {8 * g.randrange(4)}({a})"] * (g.random() < 0.5) + [f"{n_}:"]
        elif kind == "alu":
            out.append(g.choice((f"add {r}, {r}, {v}", f"mul {r}, {r}, {v}", f"ror {r}, {r}, {v}", f"srli {r}, {v}, {g.randrange(1, 60)}")))
        elif kind == "line":
            out += [f"sd {g.choice(REGS)}, {8 * k}({a})" for k in range(4)]
        else:
            out.append("fence.i")
    return out


def program(seed: int) -> str:
    g = random.Random(f"stress2 {seed}")
    lines = g.sample(range(8), 3) + [g.randrange(8) + 128 * k for k in (1, 2, 3)]        # (the last three may share a set of the D$ with others)
    out = [".section .text.init", ".globl _start", "_start:", "la t0, trap", "csrw mtvec, t0", "la t0, pool"]
    out += [f"li t1, {32 * x}\nadd a{i}, t0, t1" for i, x in enumerate(lines)]
    out += ["csrr s0, mhartid", "li t0, 2", "bgeu s0, t0, park"] + [f"li {r}, {g.getrandbits(64):#x}\nadd {r}, {r}, s0" for r in REGS]
    out += ["bnez s0, hart1"]
    for h in (0, 1):
        out += [f"hart{h}:", f"li s7, {g.choice((5, 10, 20))}", f"loop{h}:", *body(g, g.choice((40, 100, 200))), "addi s7, s7, -1", f"beqz s7, end{h}", f"j loop{h}", f"end{h}:"]
        out += ["fence rw, rw", "la t0, done", "li t1, 1", "amoadd.w x0, t1, (t0)"]
        out += ["1: lw t1, 0(t0)", "li t2, 2", "bne t1, t2, 1b", "fence rw, rw", "li a0, 1", "li t0, 0xF0000000", "sw a0, 0(t0)", "j park"] if h == 0 else ["j park"]
    out += ["park: j park", ".align 2", "trap: li a0, 3", "li t0, 0xF0000000", "sw a0, 0(t0)", "j park"]
    return "\n".join(out + [".data", ".align 12", "pool:", ".space 32768", "done: .word 0", ""])


def one(seed: int, bugs=()) -> tuple[int, str, dict]:
    work = ROOT / "build/stress2" / f"s{seed}{'_'.join(bugs)}"
    work.mkdir(parents=True, exist_ok=True)
    (work / "p.S").write_text(program(seed))
    image = toolchain.elf_to_image(toolchain.compile_asm(work / "p.S", work / "p.elf"))
    g = random.Random(seed)
    m = model2.Machine(image, seed, lazy=g.choice((0.1, 0.4, 0.8)), drain=g.choice((0.02, 0.06, 0.3)), bugs=bugs)
    log = m.run(2_000_000)
    nums = Counter(instructions=sum(len(h["commits"]) for h in log["harts"]), stores=len(log["order"]))
    if log["tohost"] != 1:
        return seed, f"tohost {log['tohost']}", nums
    try:
        for h in smp_check.check(image, log):
            nums.update(h.count)
    except smp_check.Divergence as e:
        return seed, str(e), nums
    return seed, "", nums


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--n", type=int, default=50)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--bug", choices=list(model2.BUGS))
    p.add_argument("--jobs", type=int, default=4)
    a = p.parse_args()
    t0, fails, total = time.time(), 0, Counter()
    with ProcessPoolExecutor(a.jobs) as pool:
        for seed, bad, nums in pool.map(one, range(a.seed, a.seed + a.n), [(a.bug,) if a.bug else ()] * a.n):
            total.update(nums)
            if bad:
                fails += 1
                if fails <= 5:
                    print(f"FAIL seed {seed}: {' | '.join(bad.splitlines())[:300]}")
    print(f"{a.n} programs from seed {a.seed}, {fails} failed, {dict(total)}, {time.time() - t0:.0f} s")
    return int(fails > 0)


if __name__ == "__main__":
    sys.exit(main())
