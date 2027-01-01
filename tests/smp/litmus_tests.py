"""Litmus tests for two harts: the classic shapes with every way to order the two instructions of a hart, tests for single rules of
RVWMO with the verdict known by hand, and random ones. What is allowed comes from rvwmo.allowed()."""

from __future__ import annotations

import random

from rvwmo import Op, Test

R, W = "R", "W"
X, Y, Z = 0, 1, 2
# two instructions in different places: shape -> ((kind, loc) x 2) per hart, and the interesting outcome: registers 0, 1 per hart, memory
SHAPES = {
    "MP": (((W, X), (W, Y)), ((R, Y), (R, X)), {(1, 0): 1, (1, 1): 0}),
    "SB": (((W, X), (R, Y)), ((W, Y), (R, X)), {(0, 1): 0, (1, 1): 0}),
    "LB": (((R, X), (W, Y)), ((R, Y), (W, X)), {(0, 0): 1, (1, 0): 1}),
    "S": (((W, X, 2), (W, Y)), ((R, Y), (W, X)), {(1, 0): 1, "m0": 2}),
    "R": (((W, X), (W, Y)), ((W, Y, 2), (R, X)), {"m1": 2, (1, 1): 0}),
    "2+2W": (((W, X), (W, Y, 2)), ((W, Y), (W, X, 2)), {"m0": 1, "m1": 1}),
}
F = {n: Op("F", pred=p, succ=s) for n, p, s in (("rw.rw", "rw", "rw"), ("r.rw", "r", "rw"), ("rw.w", "rw", "w"), ("w.w", "w", "w"), ("r.r", "r", "r"),
                                                ("w.r", "w", "r"), ("r.w", "r", "w"), ("tso", "tso", ""))}
ORDER = {"po": None, **F, "addr": None, "data": None, "ctrl": None, "aq": None, "rl": None, "amo": None, "amo.aq": None, "amo.rl": None, "amo.aqrl": None}


def fill(v: int, size: int) -> int:
    """v in every byte"""
    return int.from_bytes(bytes([v]) * size, "little")


def pair(first, second, how: str) -> list | None:
    """Two instructions, ordered in this way. None: makes no sense for them."""
    def op(what, reg, **kw):
        kind, loc, v = (*what, 1)[:3]
        if kind == W:
            return Op("W", loc, val=v, **kw)
        return Op("R", loc, reg=reg, **kw)

    def amo(what, reg, aq=False, rl=False):
        kind, loc, v = (*what, 1)[:3]
        return Op("A", loc, val=v, reg=reg, aq=aq, rl=rl, amo="swap") if kind == W else Op("A", loc, val=0, reg=reg, aq=aq, rl=rl, amo="or")
    a, b = first[0], second[0]
    if how in F:
        return [op(first, 0), F[how], op(second, 1)]
    if how == "po":
        return [op(first, 0), op(second, 1)]
    if how in ("addr", "data", "ctrl"):
        if a != R or how == "data" and b != W:
            return None
        if how == "ctrl":
            return [op(first, 0), Op("B", data=0), op(second, 1)]
        return [op(first, 0), op(second, 1, **{how: 0})]
    if how == "aq":                                   # the first is an LR.aq or AMO.aq, the second a plain one
        return [Op("LR", first[1], reg=0, aq=True) if a == R else amo(first, 0, aq=True), op(second, 1)]
    if how == "rl":
        return [op(first, 0), amo(second, 1, rl=True)]
    f = how[4:]
    return [amo(first, 0, "aq" in f, "rl" in f), amo(second, 1, "aq" in f, "rl" in f)]


def classic() -> list[Test]:
    out = []
    for shape, (t0, t1, _) in SHAPES.items():
        for h0 in ORDER:
            for h1 in ORDER:
                a, b = pair(*t0, h0), pair(*t1, h1)
                if a and b:
                    out.append(Test(f"{shape}+{h0}+{h1}", [a, b]))
    return out


def r(loc, reg, **kw): return Op("R", loc, reg=reg, **kw)
def w(loc, v=1, **kw): return Op("W", loc, val=v, **kw)


def known() -> list[tuple[Test, dict, bool]]:
    """(test, outcome, allowed?), by hand from the manual's rules and its appendix."""
    full, tso = F["rw.rw"], F["tso"]
    b = lambda reg: Op("B", data=reg)                                                                        # noqa: E731
    mp0 = [w(X), full, w(Y)]
    half = dict(size=4)
    out = []

    def t(name, threads, outcome, ok, locs=2):
        out.append((Test(name, threads, locs), outcome, ok))
    for shape, ok, hows in (("MP", True, "po po"), ("MP", False, "rw.rw rw.rw"), ("MP", False, "w.w r.r"), ("MP", False, "rw.w r.rw"), ("MP", False, "w.w addr"),
                            ("MP", True, "rw.rw ctrl"), ("MP", True, "rw.rw po"), ("MP", True, "po rw.rw"), ("MP", False, "rl aq"), ("MP", False, "tso tso"),
                            ("MP", True, "w.r r.r"), ("SB", True, "po po"), ("SB", False, "rw.rw rw.rw"), ("SB", True, "tso tso"), ("SB", False, "w.r w.r"),
                            ("SB", True, "rw.rw po"), ("SB", True, "amo amo"), ("SB", False, "amo.aq amo.aq"), ("SB", False, "rl rl"), ("LB", True, "po po"),
                            ("LB", False, "data data"), ("LB", False, "ctrl addr"), ("LB", True, "data po"), ("LB", False, "r.w r.w"), ("LB", False, "aq rl"),
                            ("S", False, "w.w data"), ("S", True, "po data"), ("S", False, "rl ctrl"), ("R", False, "rw.rw rw.rw"), ("R", True, "w.w tso"),
                            ("2+2W", True, "po po"), ("2+2W", False, "w.w w.w"), ("2+2W", False, "rl rl"), ("2+2W", True, "w.w po")):
        t0, t1, bad = SHAPES[shape]
        h0, h1 = hows.split()
        t(f"{shape}+{h0}+{h1}", [pair(*t0, h0), pair(*t1, h1)], bad, ok)
    # one location
    t("CoRR", [[w(X)], [r(X, 0), r(X, 1)]], {(1, 0): 1, (1, 1): 0}, False, 1)
    t("CoWR", [[w(X, 1), r(X, 0)], [w(X, 2)]], {(0, 0): 0}, False, 1)
    t("CoWR2", [[w(X, 1), r(X, 0)], [w(X, 2)]], {(0, 0): 2, "m0": 1}, False, 1)
    t("CoRW", [[r(X, 0), w(X, 1)]] + [[w(X, 2)]], {(0, 0): 1}, False, 1)
    t("CoRW2", [[r(X, 0), w(X, 1)], [w(X, 2)]], {(0, 0): 2, "m0": 2}, False, 1)
    t("CoWW", [[w(X, 1), w(X, 2)], []], {"m0": 1}, False, 1)
    t("CoRR.after-own-store", [[w(X, 1), r(X, 0), r(X, 1)], [w(X, 2)]], {(0, 0): 2, (0, 1): 1}, False, 1)
    # a value from the own store before the others see it
    t("SB+rfi", [[w(X), r(X, 0), r(Y, 1, addr=0)], [w(Y), r(Y, 0), r(X, 1, addr=0)]], {(0, 0): 1, (0, 1): 0, (1, 0): 1, (1, 1): 0}, True)
    t("SB+amo-rfi", [[Op("A", X, val=1, reg=2), r(X, 0), r(Y, 1, addr=0)], [Op("A", Y, val=1, reg=2), r(Y, 0), r(X, 1, addr=0)]],
      {(0, 0): 1, (0, 1): 0, (1, 0): 1, (1, 1): 0}, False)                                                    # rule 3
    t("PPOCA", [mp0, [r(Y, 0), b(0), w(Z), r(Z, 1), r(X, 2, addr=1)]], {(1, 0): 1, (1, 1): 1, (1, 2): 0}, True, 3)
    t("PPOAA", [mp0, [r(Y, 0), w(Z, addr=0), r(Z, 1), r(X, 2, addr=1)]], {(1, 0): 1, (1, 1): 1, (1, 2): 0}, False, 3)   # rule 12
    t("PPODA", [mp0, [r(Y, 0), w(Z, data=0), r(Z, 1), r(X, 2, addr=1)]], {(1, 0): 1, (1, 1): 1, (1, 2): 0}, False, 3)
    t("RSW", [mp0, [r(Y, 0), r(Z, 1, addr=0), r(Z, 2), r(X, 3, addr=2)]], {(1, 0): 1, (1, 3): 0}, True, 3)    # the same store read twice: no order
    t("RDW", [[w(X), full, w(Y)], [r(Y, 0), r(Y, 1), r(X, 2, addr=1)]], {(1, 0): 0, (1, 1): 1, (1, 2): 0}, False)
    t("LB+addr-po", [[r(X, 0), r(Z, 1, addr=0), w(Y)], [r(Y, 0), w(X, data=0)]], {(0, 0): 1, (1, 0): 1}, False, 3)      # rule 13
    t("LB+data-po", [[r(X, 0), w(Z, data=0), w(Y)], [r(Y, 0), w(X, data=0)]], {(0, 0): 1, (1, 0): 1}, True, 3)
    # LR/SC and atomics
    lr = lambda loc, reg, **kw: Op("LR", loc, reg=reg, **kw)                                                  # noqa: E731
    sc = lambda loc, reg, v, **kw: Op("SC", loc, reg=reg, val=v, **kw)                                        # noqa: E731
    t("LRSC-store", [[lr(X, 0), sc(X, 1, 2)], [w(X, 1)]], {(0, 0): 0, (0, 1): 0, "m0": 2}, False, 1)
    t("LRSC-store2", [[lr(X, 0), sc(X, 1, 2)], [w(X, 1)]], {(0, 0): 0, (0, 1): 0, "m0": 1}, True, 1)
    t("LRSC-LRSC", [[lr(X, 0), sc(X, 1, 1)], [lr(X, 0), sc(X, 1, 2)]], {(0, 0): 0, (0, 1): 0, (1, 0): 0, (1, 1): 0}, False, 1)
    t("LRSC-half", [[lr(X, 0), sc(X, 1, 2)], [w(X, 1, off=4, size=4)]], {(0, 0): 0, (0, 1): 0, "m0": 2}, False, 1)
    t("LRSC-MP", [mp0, [lr(Y, 0, aq=True), sc(Y, 1, 2), r(X, 2)]], {(1, 0): 1, (1, 2): 0}, False)
    t("SB+sc-rfi", [[lr(X, 2), sc(X, 3, 1), r(X, 0), r(Y, 1, addr=0)], [lr(Y, 2), sc(Y, 3, 1), r(Y, 0), r(X, 1, addr=0)]],
      {(0, 0): 1, (0, 1): 0, (1, 0): 1, (1, 1): 0}, False)                                                    # rule 3 (for atomics rule 2 says it, too)
    t("ADD-ADD", [[Op("A", X, val=1, reg=0, amo="add")], [Op("A", X, val=1, reg=0, amo="add")]], {(0, 0): 0, (1, 0): 0}, False, 1)
    t("SWAP-store", [[Op("A", X, val=1, reg=0), r(X, 1)], [w(X, 2)]], {(0, 0): 2, (0, 1): 2}, False, 1)
    t("SB+aqrl", [[Op("A", X, val=1, reg=0, rl=True), lr(Y, 1, aq=True)], [Op("A", Y, val=1, reg=0, rl=True), lr(X, 1, aq=True)]],
      {(0, 1): 0, (1, 1): 0}, False)                                                                          # rule 7
    t("SB+rl-plain", [[Op("A", X, val=1, reg=0, rl=True), r(Y, 1)], [Op("A", Y, val=1, reg=0, rl=True), r(X, 1)]], {(0, 1): 0, (1, 1): 0}, True)
    # mixed sizes
    t("whole-not-torn", [[w(X, fill(1, 8))], [r(X, 0)]], {(1, 0): fill(1, 4)}, False, 1)
    t("halves", [[w(X, fill(1, 4), **half), w(X, fill(1, 4), off=4, **half)], [r(X, 0)]], {(1, 0): fill(1, 4) << 32}, True, 1)
    t("halves+w.w", [[w(X, fill(1, 4), **half), F["w.w"], w(X, fill(1, 4), off=4, **half)], [r(X, 0)]], {(1, 0): fill(1, 4) << 32}, False, 1)
    t("CoRR-half", [[w(X, fill(1, 8))], [r(X, 0, **half), r(X, 1)]], {(1, 0): fill(1, 4), (1, 1): 0}, False, 1)
    t("halves-read", [[w(X, fill(1, 8))], [r(X, 0, **half), r(X, 1, off=4, **half)]], {(1, 0): fill(1, 4), (1, 1): 0}, True, 1)
    t("SB-half", [[w(X, fill(1, 4), **half), r(X, 0)], [w(X, fill(2, 4), off=4, **half), r(X, 0)]], {(0, 0): fill(1, 4), (1, 0): fill(2, 4) << 32}, True, 1)
    return out


def device() -> list[tuple[Test, dict, bool]]:
    """A device register (location 2) and memory: a fence has to name "i" and "o". The first ones are what Linux relies on: a device write under
    a lock comes before that of the lock's next owner (linux/kernel-smp.patch), a message about a device write, a doorbell."""
    f = lambda p, s: [Op("F", pred=p, succ=s)]                                                                # noqa: E731
    dw = lambda v=1: w(Z, v, dev=True)                                                                        # noqa: E731
    dr = lambda reg: r(Z, reg, dev=True)                                                                      # noqa: E731
    take = Op("A", Y, val=2, reg=0)
    lock, msg, bell, sb = {(1, 0): 1, "m2": 1}, {(1, 0): 1, (1, 1): 0}, {(1, 0): 1, (1, 1): 0}, {(0, 0): 0, (1, 0): 0}
    return [(Test(name, threads, 3), bad, ok) for name, threads, bad, ok in (
        ("DEVlock+orw.w+w.o", [[dw(), *f("orw", "w"), w(Y)], [take, *f("w", "o"), dw(2)]], lock, False),
        ("DEVlock+o.w+w.o", [[dw(), *f("o", "w"), w(Y)], [take, *f("w", "o"), dw(2)]], lock, False),
        ("DEVlock+rw.w+w.o", [[dw(), *f("rw", "w"), w(Y)], [take, *f("w", "o"), dw(2)]], lock, True),
        ("DEVlock+orw.w+po", [[dw(), *f("orw", "w"), w(Y)], [take, dw(2)]], lock, True),
        ("DEVmsg+o.w+r.i", [[dw(), *f("o", "w"), w(Y)], [r(Y, 0), *f("r", "i"), dr(1)]], msg, False),
        ("DEVmsg+orw.w+r.ir", [[dw(), *f("orw", "w"), w(Y)], [r(Y, 0), *f("r", "ir"), dr(1)]], msg, False),
        ("DEVmsg+rw.w+r.i", [[dw(), *f("rw", "w"), w(Y)], [r(Y, 0), *f("r", "i"), dr(1)]], msg, True),
        ("DEVmsg+po+r.i", [[dw(), w(Y)], [r(Y, 0), *f("r", "i"), dr(1)]], msg, True),
        ("DEVbell+w.o+i.r", [[w(X), *f("w", "o"), dw()], [dr(0), *f("i", "r"), r(X, 1)]], bell, False),
        ("DEVbell+po+i.r", [[w(X), dw()], [dr(0), *f("i", "r"), r(X, 1)]], bell, True),
        ("DEVbell+w.o+po", [[w(X), *f("w", "o"), dw()], [dr(0), r(X, 1)]], bell, True),
        ("DEVsb+o.r+w.i", [[dw(), *f("o", "r"), r(Y, 0)], [w(Y), *f("w", "i"), dr(0)]], sb, False),
        ("DEVsb+iorw.iorw", [[dw(), *f("iorw", "iorw"), r(Y, 0)], [w(Y), *f("iorw", "iorw"), dr(0)]], sb, False),
        ("DEVsb+po+w.i", [[dw(), r(Y, 0)], [w(Y), *f("w", "i"), dr(0)]], sb, True))]


def named() -> list[Test]:
    return [t for t, _, _ in known()]


def rand(seed: int, ops: int = 4) -> Test:
    """Up to `ops` memory instructions per hart, all sizes, dependencies, fences, atomics."""
    g = random.Random(f"litmus {seed}")
    locs = g.choice((1, 2, 2, 2, 3))
    threads, v = [], 0
    for _ in range(2):
        t, reg, regs, lr = [], 0, [], None
        n = g.randint(2, ops)
        mixed = g.random() < 0.4
        while sum(o.mem for o in t) < n:
            size = g.choice((1, 2, 4, 8)) if mixed else 8
            loc, off = g.randrange(locs), 0
            if size < 8:
                off = g.randrange(0, 8, size)
            dep = dict(addr=g.choice(regs) if regs and g.random() < 0.25 else -1)
            kind = g.choices(("R", "W", "A", "LR", "F", "B"), (30, 30, 12, 8, 14, 6))[0]
            if lr and g.random() < 0.6:
                t.append(Op("SC", lr.loc, lr.off, lr.size, fill(v := v + 1, lr.size), reg, data=g.choice(regs) if g.random() < 0.3 else -1,
                            aq=g.random() < 0.2, rl=g.random() < 0.3, **dep))
                reg, lr = reg + 1, None                          # (nothing depends on an SC's result here)
                continue
            if kind == "F":
                if t and t[-1].mem:
                    t.append(g.choice(list(F.values())))
                continue
            if kind == "B":
                if regs and t[-1].kind != "B":
                    t.append(Op("B", data=g.choice(regs)))
                continue
            if kind in ("A", "LR") and size < 4:
                size, off = 4, off & 4
            data = g.choice(regs) if regs and kind in "WA" and g.random() < 0.25 else -1
            if kind == "W":
                v += 1
                t.append(Op("W", loc, off, size, fill(v, size), data=data, **dep))
                continue
            ann = dict(aq=g.random() < 0.3, rl=g.random() < 0.3) if kind != "R" else {}
            if kind == "LR" and ann["rl"]:
                ann["aq"] = True                                 # (LR.rl alone makes no sense, says the manual)
            if kind == "A":
                v += 1
                t.append(Op("A", loc, off, size, fill(v, size), reg, data=data, amo=g.choice(("swap", "add", "or")), **ann, **dep))
            else:
                t.append(Op(kind, loc, off, size, reg=reg, **ann, **dep))
                if kind == "LR":
                    lr = t[-1]
            regs.append(reg)
            reg += 1
        threads.append(t)
    return Test(f"rand{seed}", threads, locs)
