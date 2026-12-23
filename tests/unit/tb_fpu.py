"""Unit tests: rv64_fpu (pipelined, all operations mixed back to back) and
rv64_fdivsqrt (iterative, with kills), results, flags and latency against the
exact integer arithmetic in fp_exact.py.

Corner values, plus random operands whose exponents are close enough to each
other to cancel, to need subnormal results and to overflow. N_FPU= sets the
number of random operations in the pipe (a tenth of it for the divider)."""

import os
import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer

from fp_exact import BOX, FMT, M64, NX, OF, OP, OPS, RDN, RUP, DZ, NV, UF, Num, ref, ref_div, ref_sqrt

LATENCY = 5               # rv64_fpu_pkg::FPU_LATENCY
N_FPU = int(os.environ.get("N_FPU", "20000"))
FMA = ("MADD", "MSUB", "NMSUB", "NMADD")
FROM_INT = ("W2F", "WU2F", "L2F", "LU2F")
TO_INT = ("F2W", "F2WU", "F2L", "F2LU")
ROUNDS = ("ADD", "SUB", "MUL", "CVT_F", *FMA, *FROM_INT, *TO_INT)     # ops that use rm


def fields(d, sign, exp, frac):
    f, x = FMT[d]
    return (0 if d else BOX) | sign << (f + x) | exp << f | frac


def corners(d):
    f, x = FMT[d]
    ones, bias = (1 << f) - 1, (1 << (x - 1)) - 1
    top = (1 << x) - 1
    pairs = [(0, 0), (0, 1), (0, ones), (1, 0), (bias, 0), (bias, 1), (bias - 1, ones), (bias + 1, 1 << (f - 1)),
             (top - 1, ones), (top, 0), (top, 1 << (f - 1)), (top, 1), (bias + f, 1), (bias - 1, 0)]
    return [fields(d, s, e, m) for e, m in pairs for s in (0, 1)]


def int_edges(d):
    """Values around the limits of the four integer types."""
    f, x = FMT[d]
    bias = (1 << (x - 1)) - 1
    out = []
    for n in (31, 32, 63, 64):
        for s in (0, 1):
            out += [fields(d, s, bias + n, m) for m in (0, 1, 1 << max(f - n, 0), 1 << max(f - n - 1, 0))]
            out += [fields(d, s, bias + n - 1, m & ((1 << f) - 1)) for m in
                    (-1, -1 << max(f - n + 1, 0), -1 << max(f - n, 0), (-1 << max(f - n, 0)) - 1)]
    return out + [fields(d, s, bias - 1, m) for s in (0, 1) for m in (0, 1)]


def near(rng, d, exp):
    """A random value with an exponent near `exp`, often with a simple fraction."""
    f, x = FMT[d]
    top = (1 << x) - 1
    e = rng.choice((0, 0, rng.randrange(top), exp, exp)) if rng.random() < .3 else exp + rng.randint(-f - 6, f + 6)
    e = min(max(e, 0), top - 1)
    frac = rng.getrandbits(f)
    frac = rng.choice((frac, frac, frac, 0, (1 << f) - 1, frac >> rng.randrange(f),
                       frac & -1 << rng.randrange(f), frac | (1 << rng.randrange(f)) - 1))
    return fields(d, rng.getrandbits(1), e, frac)


def at_limit(rng, op, d):
    """An operation whose result is next to a limit, on either side. MUL, FMA and
    CVT_F.S: the smallest normal or the largest finite number, 1.11..1x * 2^e
    times a bit over 1. ADD, SUB: the largest finite number and half a unit more."""
    f, x = FMT[d]
    top, bias = (1 << x) - 1, (1 << (x - 1)) - 1
    frac = (1 << f) - 1 - (rng.getrandbits(3) if rng.random() < .7 else 1 << rng.randrange(f - 1))
    exp = rng.choice((0, 0, 1, top - 1))
    sign = rng.getrandbits(1)
    if op in ("ADD", "SUB"):
        b = fields(d, sign ^ (op == "SUB"), top - 1 - rng.choice((0, 1, f, f + 1, f + 2)), rng.getrandbits(1))
        return fields(d, sign, top - 1, frac), b, rng.getrandbits(64)
    if op == "CVT_F":                               # D -> S: 29 more fraction bits
        return fields(1, sign, exp - bias + 1023, frac << 29 | rng.getrandbits(29)), 0, 0
    eb = rng.choice((bias, rng.randrange(max(1, exp + bias - top + 2), min(top, exp + bias))))
    a, b = fields(d, sign, exp + bias - eb, frac), fields(d, rng.getrandbits(1), eb, rng.getrandbits(3))
    return a, b, fields(d, rng.getrandbits(1), 0, rng.getrandbits(1))


def thin(rng):
    """FMA.D with few bits set: a subnormal factor puts the last place of the
    result low, and only the last bit of c is left over below it."""
    shift = rng.randrange(100, 170)                 # places from the top of a * b's window
    eb = rng.randrange(968 + shift, 2047)
    a = fields(1, rng.getrandbits(1), 0, 1 << rng.randrange(52))
    b = fields(1, rng.getrandbits(1), eb, rng.choice((0, 0, 1 << rng.randrange(52))))
    return a, b, fields(1, rng.getrandbits(1), eb - 966 - shift, 1 << rng.randrange(20))


def random_operands(rng, op, d):
    f, x = FMT[d]
    top, bias = (1 << x) - 1, (1 << (x - 1)) - 1
    if rng.random() < .15 and (op in ("ADD", "SUB", "MUL", *FMA) or (op == "CVT_F" and not d)):
        return at_limit(rng, op, d)
    if op in FMA and d and rng.random() < .3:
        return thin(rng)
    if op in FROM_INT:
        v = rng.getrandbits(64) >> rng.randrange(64)
        return rng.choice((v, ~v & M64, (1 << rng.randrange(64)) + rng.randint(-2, 2) & M64)), rng.getrandbits(64), 0
    if op in TO_INT:
        a = rng.choice(int_edges(d)) if rng.random() < .4 else near(rng, d, bias + 32)
        return a, rng.getrandbits(64), 0
    if op == "CVT_F":
        s = 1 - d                                   # source format
        sbias = (1 << (FMT[s][1] - 1)) - 1
        return near(rng, s, sbias + rng.choice((0, 128, -126, -150))), 0, 0
    exp = rng.choice((rng.randrange(top), bias, 1, top - 1))
    a = near(rng, d, exp)
    if op != "MUL" and op not in FMA:               # b near a, or almost the same
        b = near(rng, d, exp) if rng.random() < .7 else a ^ rng.getrandbits(2) ^ rng.getrandbits(1) << (f + x)
        return a, b, rng.getrandbits(64)
    # the exponent of a * b near `exp` as well, then c is near the product
    b = near(rng, d, min(max(exp + bias - (a >> f & top), 0), top - 1))
    c = near(rng, d, exp)
    if rng.random() < .3:                           # c = -(a * b), rounded: deep cancellation
        c = ref("MUL", d, rng.randrange(5), a, b, 0)[0] ^ rng.getrandbits(1) << (f + x) ^ rng.getrandbits(1)
    return a, b, c


def unbox(rng, v):
    """An S value whose upper half is not all ones: one bit, or any."""
    return v ^ (1 << rng.randrange(32, 64) if rng.random() < .5 else rng.getrandbits(31) << 32)


def rounding_cases():
    """Every pattern of the last places and three bits below them, in every mode:
    c + k * (an eighth of c's last place), for c near 1, the smallest normal
    number (from below, where tininess is decided) and the largest finite one."""
    for d in (0, 1):
        f, x = FMT[d]
        top, bias = (1 << x) - 1, (1 << (x - 1)) - 1
        for exp, frac, down in ((bias, 0, 0), (bias, 1, 0), (1, 0, 1), (top - 1, (1 << f) - 1, 0)):
            unit = exp - bias - f - 3                # k * 2^unit = (k * 2^half) * 2^(unit - half)
            half = unit // 2
            for sign in (0, 1):
                c = fields(d, sign, exp, frac)
                b = fields(d, 0, unit - half + bias, 0)
                for k in range(33):
                    n = k.bit_length() - 1
                    a = fields(d, sign ^ down, half + n + bias, (k << (f - n)) & ((1 << f) - 1)) if k else fields(d, 0, 0, 0)
                    for rm in range(5):
                        yield "MADD", d, a, b, c, rm


def operations(rng):
    """(op, d, a, b, c, rounding mode)"""
    ops = []
    for d in (0, 1):
        cs = corners(d)
        for op in OPS:
            firsts = corners(1 - d) if op == "CVT_F" else cs
            if op in FROM_INT:
                firsts = [0, 1, M64, 1 << 31, 1 << 63, (1 << 31) - 1, (1 << 63) - 1, 0xFFFF_FFFF, (1 << 53) + 1]
            if op in TO_INT:
                firsts = cs + int_edges(d)
            for a in firsts:
                for b in rng.sample(cs, 12) if op not in TO_INT else cs[:5]:
                    ops.append((op, d, a, b, rng.choice(cs)))
        for op in FMA:                              # specials and zeros in every combination
            some = [fields(d, s, e, 0) for s in (0, 1) for e in (0, 5, (1 << FMT[d][1]) - 1)]
            some += [cs[20], cs[22]]                # a quiet and a signalling NaN
            ops += [(op, d, a, b, c) for a in some for b in some for c in some]
    for _ in range(N_FPU):
        op = rng.choice(OPS if rng.random() < .4 else ROUNDS)
        d = rng.getrandbits(1)
        ops.append((op, d, *random_operands(rng, op, d)))
    ops = [(*o, rng.randrange(5)) for o in ops]
    ops += rounding_cases()
    rng.shuffle(ops)
    return ops


@cocotb.test()
async def fpu_all_ops(dut):
    """rv64_fpu: one operation per cycle with some gaps, all kinds mixed."""
    rng = random.Random(21)
    cover = Counter()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for name in ("in_valid", "in_op", "in_fmt", "in_rm", "in_a", "in_b", "in_c", "in_tag"):
        getattr(dut, name).value = 0
    dut.rst_n.value = 0
    await Timer(25, unit="ns")
    dut.rst_n.value = 1
    await FallingEdge(dut.clk)

    due = [None] * (LATENCY - 1)                    # what the stages hold, the oldest first
    queue = operations(rng)
    total = len(queue)
    while queue or any(due):
        entry = None
        if queue and rng.random() < .95:
            op, d, a, b, c, rm = queue.pop()
            if rng.random() < .03 and op not in FROM_INT:
                if op == "CVT_F" and d or op != "CVT_F" and not d:
                    a = unbox(rng, a)
                    cover["a not boxed"] += 1
                elif not d:
                    b, c = unbox(rng, b), unbox(rng, c)
            res, flags = ref(op, d, rm, a, b, c)
            tag = rng.getrandbits(8)
            entry = (op, d, rm, a, b, c, tag, res, flags)
            for name, v in (("op", OP[op]), ("fmt", d), ("rm", rm), ("a", a), ("b", b), ("c", c), ("tag", tag)):
                getattr(dut, "in_" + name).value = v
            cover[op, d] += 1
            cover[op, "rm", rm] += 1
            for bit in (NX, UF, OF, NV):
                cover[op, "flag", bit] += bool(flags & bit)
        dut.in_valid.value = int(entry is not None)
        due.append(entry)
        await FallingEdge(dut.clk)
        want = due.pop(0)
        assert int(dut.out_valid.value) == (want is not None), "out_valid is not LATENCY cycles after in_valid"
        if want:
            op, d, rm, a, b, c, tag, res, flags = want
            got = int(dut.out_result.value), int(dut.out_flags.value)
            assert got == (res, flags), (f"{op}.{'SD'[d]} rm={rm} {a:#x}, {b:#x}, {c:#x}: got {got[0]:#x} flags "
                                         f"{got[1]:#x}, expected {res:#x} flags {flags:#x}")
            assert int(dut.out_tag.value) == tag, "tag does not match"

    # Every operation in both formats and all modes, and every flag it can raise
    can = {"ADD": (NX, OF, NV), "SUB": (NX, OF, NV), "MUL": (NX, UF, OF, NV), "CVT_F": (NX, UF, OF, NV),
           **{op: (NX, UF, OF, NV) for op in FMA}, **{op: (NX, NV) for op in TO_INT}, **{op: (NX,) for op in FROM_INT},
           **{op: (NV,) for op in ("MIN", "MAX", "LE", "LT", "EQ")}}
    for op in OPS:
        assert min(cover[op, 0], cover[op, 1]) >= 100, f"{op}: {cover[op, 0]} S, {cover[op, 1]} D"
        assert min(cover[op, "rm", rm] for rm in range(5)) >= 20, op
        for bit in (NX, UF, OF, NV):
            assert (cover[op, "flag", bit] >= 10) == (bit in can.get(op, ())), f"{op}: flag {bit} {cover[op, 'flag', bit]}x"
    assert cover["a not boxed"] >= 100
    dut._log.info(f"{total} operations")


class Divider:
    """Drives rv64_fdivsqrt; the caller is always just after a falling edge."""

    def __init__(self, dut, rng):
        self.dut, self.rng = dut, rng

    async def reset(self):
        cocotb.start_soon(Clock(self.dut.clk, 10, unit="ns").start())
        for name in ("start", "kill", "take", "in_sqrt", "in_fmt", "in_rm", "in_a", "in_b", "in_tag", "rst_n"):
            getattr(self.dut, name).value = 0
        await Timer(25, unit="ns")
        self.dut.rst_n.value = 1
        await FallingEdge(self.dut.clk)

    async def start(self, sqrt, d, rm, a, b, tag, kill=0):
        dut = self.dut
        for name, v in (("in_sqrt", sqrt), ("in_fmt", d), ("in_rm", rm), ("in_a", a), ("in_b", b), ("in_tag", tag),
                        ("start", 1), ("kill", kill)):
            getattr(dut, name).value = v
        await FallingEdge(dut.clk)
        dut.start.value = 0
        dut.kill.value = 0
        for name in ("in_a", "in_b"):                # only the start cycle counts
            getattr(dut, name).value = self.rng.getrandbits(64)
        for name in ("in_sqrt", "in_fmt", "in_rm", "in_tag"):
            getattr(dut, name).value = self.rng.getrandbits(1)

    async def run(self, sqrt, d, rm, a, b, wait=0):
        """One operation to the end: checks result, flags, tag and latency; returns the flags."""
        dut = self.dut
        tag = self.rng.getrandbits(8)
        if sqrt:                                     # must not matter
            b = self.rng.choice((self.rng.choice(corners(d)), fields(d, 1, (1 << FMT[d][1]) - 1, 1)))   # sNaN
        assert not int(dut.busy.value)
        await self.start(sqrt, d, rm, a, b, tag)
        res, flags = ref_sqrt(d, rm, a) if sqrt else ref_div(d, rm, a, b)
        used = [Num(a, d)] + ([] if sqrt else [Num(b, d)])
        special = any(n.kind != "num" for n in used) or (sqrt and used[0].sign)
        latency = 2 if special else (32 if d else 17) + sum(n.sub for n in used)
        what = f"{'sqrt' if sqrt else 'div'}.{'SD'[d]} rm={rm} {a:#x}, {b:#x}"
        cycles = 1
        while not int(dut.done.value):
            assert int(dut.busy.value), f"{what}: neither busy nor done"
            await FallingEdge(dut.clk)
            cycles += 1
            assert cycles <= latency, f"{what}: no result after {latency} cycles"
        assert cycles == latency, f"{what}: {cycles} cycles, expected {latency}"
        for _ in range(wait):                        # the result stays
            await FallingEdge(dut.clk)
        got = int(dut.result.value), int(dut.flags.value)
        assert int(dut.done.value) and got == (res, flags), \
            f"{what}: got {got[0]:#x} flags {got[1]:#x}, expected {res:#x} flags {flags:#x}"
        assert int(dut.tag.value) == tag, f"{what}: tag"
        dut.take.value = 1
        await FallingEdge(dut.clk)
        dut.take.value = 0
        assert not int(dut.busy.value) and not int(dut.done.value), f"{what}: still busy after take"
        return flags


@cocotb.test()
async def fdivsqrt_results(dut):
    """rv64_fdivsqrt: results, flags and latency."""
    rng = random.Random(22)
    div = Divider(dut, rng)
    await div.reset()
    cover = Counter()
    todo = []
    for d in (0, 1):
        cs = corners(d)
        todo += [(1, d, a, 0) for a in cs for _ in range(6)]
        todo += [(0, d, a, b) for a in cs for b in rng.sample(cs, 10)]
        bias = (1 << (FMT[d][1] - 1)) - 1
        for _ in range(N_FPU // 40):
            a = near(rng, d, rng.randrange(2 * bias))
            todo.append((1, d, a & ~(1 << (63 if d else 31)), 0))
            b = near(rng, d, rng.choice(((a >> FMT[d][0]) & (2 * bias + 1), bias, 2 * bias - FMT[d][0], 1)))
            if rng.random() < .25:                   # exact, or next to it
                a = ref("MUL", d, 0, a, b, 0)[0] ^ rng.getrandbits(1)
            todo.append((0, d, a, b))
    todo += [(0, 0, unbox(rng, a), b) for a in corners(0)[8:12] for b in corners(0)[8:12]]
    todo += [(0, 0, a, unbox(rng, b)) for a in corners(0)[8:12] for b in corners(0)[8:12]]
    rng.shuffle(todo)
    for sqrt, d, a, b in todo:
        rm = rng.randrange(5)
        flags = await div.run(sqrt, d, rm, a, b, wait=rng.choice((0, 0, 0, 1, 3)))
        for bit in (NX, UF, OF, DZ, NV):
            cover[sqrt, d, bit] += bool(flags & bit)
        cover[sqrt, d, "exact"] += flags == 0
    for d in (0, 1):
        for sqrt, kinds in ((0, (NX, UF, OF, DZ, NV, "exact")), (1, (NX, NV, "exact"))):
            for k in kinds:
                assert cover[sqrt, d, k] >= 5, f"{'sqrt' if sqrt else 'div'} {'SD'[d]} {k}: {cover[sqrt, d, k]}x"
    dut._log.info(f"{len(todo)} operations")


@cocotb.test()
async def fdivsqrt_kill(dut):
    """rv64_fdivsqrt: a kill in every cycle, then the next operation is right."""
    rng = random.Random(23)
    div = Divider(dut, rng)
    await div.reset()
    simple = [fields(d, 0, (1 << (FMT[d][1] - 1)) + 3, 12345) for d in (0, 1)]
    sub = [fields(d, 0, 0, 77) for d in (0, 1)]
    for d in (0, 1):
        for sqrt in (0, 1):
            for a, b in ((simple[d], simple[d] + 5), (sub[d], sub[d]), (fields(d, 0, 0, 0), simple[d])):
                for at in range(38 if d else 22):
                    # at = 0: together with the start, which then does not count
                    await div.start(sqrt, d, 0, a, b, 1, kill=int(at == 0))
                    for _ in range(at - 1):
                        await FallingEdge(dut.clk)
                    if at:
                        assert int(dut.busy.value)
                        dut.kill.value = 1
                        dut.take.value = at & 1
                        dut.start.value = at >> 1 & 1
                        await FallingEdge(dut.clk)
                        dut.kill.value = 0
                        dut.take.value = 0
                        dut.start.value = 0
                    for _ in range(at % 3):
                        assert not int(dut.busy.value) and not int(dut.done.value), f"alive after a kill in cycle {at}"
                        await FallingEdge(dut.clk)
                    if at % 4 == 0:
                        await div.run(rng.getrandbits(1), 0, RUP if at & 4 else RDN, simple[0], simple[0] + 9)
                    assert not int(dut.busy.value) and not int(dut.done.value), f"alive after a kill in cycle {at}"
