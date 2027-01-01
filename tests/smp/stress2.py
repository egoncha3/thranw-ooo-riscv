"""Random programs for two harts that fight for a few cache lines, checked commit by commit (smp_check.py):

    python3 tests/smp/stress2.py --n 50 [--seed 0] [--bug NAME] [--paged]         on the software model

Loads, stores and atomics of all sizes, LR/SC loops and single tries, fences, .aq/.rl, address, data and control dependencies, unpredictable
branches, FENCE.I, whole lines written by four stores. --paged: with Sv39 page tables that both harts change. program(seed) is the assembler text: another test bench can run it, too, if it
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


def paged(seed: int) -> str:
    """Both harts in S mode with the same page tables, which both change all the time: pages move, lose rights or vanish. Page faults are skipped."""
    g = random.Random(f"paged2 {seed}")
    pages, n = 4, g.choice((60, 120, 200))

    def pte():
        flags = g.choices((0xC7, 0xC3, 0x00, 0x47), (70, 12, 12, 6))[0]          # all rights, read only, invalid, not dirty
        return f"li t1, {g.randrange(pages) << 10 | flags:#x}\nadd t1, t1, s5"    # s5: the first data page's PTE without flags
    out = [".option norvc", ".section .text.init", ".globl _start", "_start:", "la t0, trap", "csrw mtvec, t0", "csrr s0, mhartid", "li t0, 2", "bgeu s0, t0, park"]
    out += ["la s4, leaf", "la s5, data", "srli s5, s5, 2", "li s6, 0x40000000", "la a6, flag"]         # the pages: virtual 1 GiB
    out += ["li t0, -1", "csrw pmpaddr0, t0", "li t0, 0x1F", "csrw pmpcfg0, t0", "la t0, root", "srli t0, t0, 12", "li t1, 8 << 60", "or t0, t0, t1", "csrw satp, t0", "sfence.vma"]
    out += ["li t0, 0x1800", "csrc mstatus, t0", "li t0, 0x0800", "csrs mstatus, t0", "la t0, go", "csrw mepc, t0", "mret", "go:"]
    out += [f"li {r}, {g.getrandbits(64):#x}\nadd {r}, {r}, s0" for r in REGS] + ["bnez s0, hart1"]
    for h in (0, 1):
        out += [f"hart{h}:", f"li s7, {g.choice((5, 10))}", f"loop{h}:"]
        for _ in range(n):
            r, size = g.choice(REGS), g.choice((1, 2, 4, 8, 8))
            at = f"{4096 * g.randrange(pages) + 8 * g.randrange(3) + g.randrange(0, 8, size):#x}"
            kind = g.choices(("load", "store", "amo", "pte", "sfence", "fence", "send", "receive"), (30, 24, 5, 9, 6, 6, 5, 7))[0]
            if kind in ("load", "store"):
                op = {1: "b", 2: "h", 4: "w", 8: "d"}[size]
                out += [f"li t0, {at}", "add t0, t0, s6", f"{'l' if kind == 'load' else 's'}{op} {r}, 0(t0)"]
            elif kind == "amo":
                out += [f"li t0, {4096 * g.randrange(pages) + 8 * g.randrange(3)}", "add t0, t0, s6", f"amoadd.d {r}, {g.choice(REGS)}, (t0)"]
            elif kind == "pte":
                out += [pte(), f"sd t1, {8 * g.randrange(pages)}(s4)"] + ["sfence.vma"] * (g.random() < 0.5)
            elif kind == "sfence":
                out.append("sfence.vma")
            elif kind == "fence":
                out.append(f"fence {g.choice(FENCES)}")
            elif kind == "send":                     # a page-table change that the other hart is told about
                out += [pte(), f"sd t1, {8 * g.randrange(pages)}(s4)", "fence w, w", f"sd {r}, {8 * h}(a6)"]
            else:
                out += [f"ld {r}, {8 - 8 * h}(a6)", "fence r, rw", "sfence.vma"]
        out += ["addi s7, s7, -1", f"beqz s7, end{h}", f"j loop{h}", f"end{h}:", "li a7, 99", "ecall"]
    out += [".align 2", "trap: csrw mscratch, t0", "csrr t0, mcause", "addi t0, t0, -9", "beqz t0, finish", "csrr t0, mepc", "addi t0, t0, 4", "csrw mepc, t0",
            "csrr t0, mscratch", "mret", "finish: fence rw, rw", "la t0, done", "li t1, 1", "amoadd.w x0, t1, (t0)", "bnez s0, park",
            "1: lw t1, 0(t0)", "li t2, 2", "bne t1, t2, 1b", "li a0, 1", "li t0, 0xF0000000", "sw a0, 0(t0)", "park: j park"]
    out += [".data", ".align 12", "root: .dword 0, mid_pte, 0x200000CF", ".align 12", "mid: .dword leaf_pte", ".align 12", "leaf:"]
    out += [f".dword data_pte + {i << 10 | 0xC7:#x}" for i in range(pages)]
    out += [".align 12", f"data: .space {4096 * pages}", ".align 6", "flag: .dword 0, 0", ".align 6", "done: .word 0", ""]
    text = "\n".join(out)
    # (the linker can't shift an address: the distances from _start are known to it, though)
    for name, sym in (("mid_pte", "mid"), ("leaf_pte", "leaf")):
        text = text.replace(f"{name}", f"0x20000001 + PPN_{sym}")
    return text


def image_of(text: str, work: Path) -> bytes:
    """Assembles; page numbers of the tables are filled in from a first run."""
    def build(src):
        (work / "p.S").write_text(src)
        return toolchain.compile_asm(work / "p.S", work / "p.elf")
    if "PPN_" not in text:
        return toolchain.elf_to_image(build(text))
    fill = lambda sy: (text.replace("PPN_mid", str(sy.get("mid", 0) - 0x80000000 >> 2)).replace("PPN_leaf", str(sy.get("leaf", 0) - 0x80000000 >> 2))     # noqa: E731
                       .replace("data_pte", str(sy.get("data", 0) >> 2)))
    syms = toolchain.symbols(build(fill({"mid": 0x80000000, "leaf": 0x80000000})))
    return toolchain.elf_to_image(build(fill(syms)))


def one(seed: int, bugs=(), kind=None) -> tuple[int, str, dict]:
    work = ROOT / "build/stress2" / f"{'p' if kind is paged else 's'}{seed}{'_'.join(bugs)}"
    work.mkdir(parents=True, exist_ok=True)
    image = image_of((kind or program)(seed), work)
    g = random.Random(seed)
    m = model2.Machine(image, seed, lazy=g.choice((0.1, 0.4, 0.8)), drain=g.choice((0.02, 0.06, 0.3)), bugs=bugs)
    log = m.run(2_000_000)
    nums = Counter(instructions=sum(len(h["commits"]) for h in log["harts"]), stores=len(log["order"]), traps=sum(len(h["traps"]) for h in log["harts"]))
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
    p.add_argument("--paged", action="store_true", help="programs with page tables (Sv39) that both harts change")
    p.add_argument("--bug", choices=list(model2.BUGS))
    p.add_argument("--jobs", type=int, default=4)
    a = p.parse_args()
    t0, fails, total = time.time(), 0, Counter()
    with ProcessPoolExecutor(a.jobs) as pool:
        for seed, bad, nums in pool.map(one, range(a.seed, a.seed + a.n), [(a.bug,) if a.bug else ()] * a.n, [paged if a.paged else None] * a.n):
            total.update(nums)
            if bad:
                fails += 1
                if fails <= 5:
                    print(f"FAIL seed {seed}: {' | '.join(bad.splitlines())[:300]}")
    print(f"{a.n} programs from seed {a.seed}, {fails} failed, {dict(total)}, {time.time() - t0:.0f} s")
    return int(fails > 0)


if __name__ == "__main__":
    sys.exit(main())
