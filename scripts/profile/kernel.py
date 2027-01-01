"""What costs cycles in the kernel: python3 scripts/profile/kernel.py PROFILE SYSTEM.MAP [PROFILE2 SYSTEM.MAP2]

Profiles come from linux/sim_main.cpp built with itrace.h of this directory. Two of them (say, the kernel for one processor and the SMP kernel): differences.
"""
import re
import sys
from bisect import bisect_right
from collections import Counter

GROUPS = [            # by name of the function: rough, the first that fits
    ("locks (spin, mutex, rwsem, rcu lock)", r"_raw_|mutex|rwsem|down_|up_read|up_write|queued_|osq|lockref"),
    ("load tracking / balancing", r"load_avg|util|pelt|balance|newidle|select_task|select_idle|sched_group|cpu_capacity|migrat|attach_|nohz|_rq_clock|decay"),
    ("rest of the scheduler", r"entity|fair|sched|curr|ttwu|wake|__switch|vruntime|eevdf|rq|resched|finish_task|cid"),
    ("RCU", r"rcu|srcu"),
    ("per-CPU counters, allocator", r"percpu|page_state|lruvec|free_unref|rmqueue|alloc|slab|kmem|kfree|kmalloc|zone|freelist|partial|folio|vm_stat|counter"),
    ("IPI, TLB and I$ flush", r"ipi|smp_|flush|on_each|sbi|cpumask"),
    ("random numbers (boot noise)", r"blake2|chacha|entropy|random|crng"),
    ("timers, interrupts", r"tick|timer|irq|clock|hrtimer|time"),
    ("faults, mm", r"fault|vma|mm|pte|mas_|mt_|map"),
]


def kind(i):
    op, f3 = i & 0x7F, i >> 12 & 7
    if i & 3 != 3:
        return "other"
    if op == 0x2F:
        return {2: "LR", 3: "SC"}.get(i >> 27, "AMO")
    if op == 0x0F:
        return ("FENCE", "FENCE.I", "CBO")[f3] if f3 < 3 else "other"
    if i & 0xFE007FFF == 0x12000073:
        return "SFENCE.VMA"
    return "CSR" if op == 0x73 and f3 else "other"


def read(prof, smap):
    syms = sorted((int(a, 16), n) for a, t, n in (x.split() for x in open(smap)) if t in "tT")
    at = [a for a, _ in syms]
    kinds, funcs, where = Counter(), Counter(), Counter()
    counts, fcounts = Counter(), Counter()
    for line in open(prof):
        pc, inst, cyc, n = line.split()
        pc, inst, cyc, n = int(pc, 16), int(inst, 16), int(cyc), int(n)
        part = "kernel" if pc >> 63 else "user" if pc >> 32 else "firmware"
        where[part] += cyc
        counts[part] += n
        kinds[part, kind(inst)] += cyc
        counts[part, kind(inst)] += n
        if part == "kernel":
            f = syms[max(0, bisect_right(at, pc) - 1)][1]
            funcs[f] += cyc
            fcounts[f] += n
    return where, kinds, funcs, counts, fcounts


a = read(*sys.argv[1:3])
b = read(*sys.argv[3:5]) if len(sys.argv) > 3 else (Counter(),) * 5
tot = lambda c: sum(c[0].values())                                                       # noqa: E731
print(f"{'million cycles (instructions)':34} {'first':>17} {'second':>17} {'difference':>10}")
def row(name, ca, ia, cb, ib): print(f"{name:34} {ca / 1e6:8.2f} ({ia / 1e6:6.2f}) {cb / 1e6:8.2f} ({ib / 1e6:6.2f}) {(cb - ca) / 1e6:+10.2f}")  # noqa: E302, E704
row("all", tot(a), sum(a[3][p] for p in a[0]), tot(b), sum(b[3][p] for p in b[0]))
for p in ("user", "kernel", "firmware"):
    row(p, a[0][p], a[3][p], b[0][p], b[3][p])
for k in sorted(a[1].keys() | b[1].keys(), key=lambda k: -abs(b[1][k] - a[1][k])):
    if max(a[1][k], b[1][k]) > 20000 and k[1] != "other":
        row(f"  {k[0]}: {k[1]}", a[1][k], a[3][k], b[1][k], b[3][k])
print("kernel, groups of functions:")
group = lambda f: next((g for g, r in GROUPS if re.search(r, f.split(".")[0])), "the rest")                                                            # noqa: E731
by = [Counter() for _ in range(4)]
for c, src in zip(by, (a[2], a[4], b[2], b[4])):
    for f, v in src.items():
        c[group(f)] += v
for g in sorted(by[0].keys() | by[2].keys(), key=lambda g: by[0][g] - by[2][g]):
    row("  " + g[:32], *(c[g] for c in by))
print("kernel functions, largest differences:")
for f in sorted(a[2].keys() | b[2].keys(), key=lambda f: -abs(b[2][f] - a[2][f]))[:int(sys.argv[5]) if len(sys.argv) > 5 else 40]:
    row("  " + f[:32], a[2][f], a[4][f], b[2][f], b[4][f])
