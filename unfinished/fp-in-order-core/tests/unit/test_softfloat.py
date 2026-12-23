"""The reference floating point (tests/common/softfloat.py).

test_host compares it with the host's own IEEE arithmetic (round to nearest,
which is what Python's floats give) and with exact fractions.

test_testfloat compares results and flags with Berkeley TestFloat's vectors
(computed by SoftFloat 3), in every rounding mode. It needs the generator:

  build SoftFloat 3 with SPECIALIZE_TYPE=RISCV, then TestFloat 3, and set
  TESTFLOAT_GEN=<path to testfloat_gen>. TESTFLOAT_MAX is the number of
  vectors per function and rounding mode (default 100000: all of TestFloat's
  level 1 set and more, except for mulAdd, whose set has 6133248).
"""

from __future__ import annotations

import math
import os
import random
import struct
import subprocess
import sys
from fractions import Fraction
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "common"))

import softfloat as sf  # noqa: E402
from softfloat import DZ, F32, F64, NV, NX, OF, RDN, RMM, RNE, RTZ, RUP, UF  # noqa: E402

FMT = {"f32": F32, "f64": F64}
INTS = {"i32": (32, True), "ui32": (32, False), "i64": (64, True), "ui64": (64, False)}
ROUNDINGS = {RNE: "-rnear_even", RTZ: "-rminMag", RDN: "-rmin", RUP: "-rmax", RMM: "-rnear_maxMag"}


# ---------------------------------------------------------------- TestFloat
def functions() -> dict[str, tuple[int, object, bool]]:
    """TestFloat function -> (operands, model(operands.., rm), depends on rm)."""
    out: dict[str, tuple[int, object, bool]] = {}
    for n, f in FMT.items():
        out |= {
            f"{n}_add": (2, lambda a, b, rm, f=f: sf.add(f, a, b, rm), True),
            f"{n}_sub": (2, lambda a, b, rm, f=f: sf.sub(f, a, b, rm), True),
            f"{n}_mul": (2, lambda a, b, rm, f=f: sf.mul(f, a, b, rm), True),
            f"{n}_div": (2, lambda a, b, rm, f=f: sf.div(f, a, b, rm), True),
            f"{n}_sqrt": (1, lambda a, rm, f=f: sf.sqrt(f, a, rm), True),
            f"{n}_mulAdd": (3, lambda a, b, c, rm, f=f: sf.fma(f, a, b, c, rm), True),
            f"{n}_eq": (2, lambda a, b, rm, f=f: sf.eq(f, a, b), False),
            f"{n}_lt": (2, lambda a, b, rm, f=f: sf.lt(f, a, b), False),
            f"{n}_le": (2, lambda a, b, rm, f=f: sf.le(f, a, b), False),
        }
        for i, (bits, signed) in INTS.items():
            out[f"{n}_to_{i}"] = (1, lambda a, rm, f=f, w=bits, s=signed:
                                  sf.to_int(f, a, rm, w, s), True)
            out[f"{i}_to_{n}"] = (1, lambda a, rm, f=f, w=bits, s=signed:
                                  sf.from_int(f, a, rm, w, s), True)
    out["f32_to_f64"] = (1, lambda a, rm: sf.convert(F32, F64, a, rm), False)
    out["f64_to_f32"] = (1, lambda a, rm: sf.convert(F64, F32, a, rm), True)
    return out


FUNCTIONS = functions()


def vectors(gen: str, function: str, rm: int, limit: int, seed: int = 1):
    """testfloat_gen's lines as lists of ints: operands, result, flags."""
    # (it refuses an -n below its level 1 set: ask for plenty, stop at the limit)
    cmd = [gen, "-tininessafter", "-exact", ROUNDINGS[rm], "-seed", str(seed),
           "-n", str(max(limit, 7_000_000)), function]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True)
    for n, line in enumerate(proc.stdout, 1):
        yield [int(x, 16) for x in line.split()]
        if n == limit:
            break
    proc.stdout.close()
    proc.wait()


def compare(gen: str, function: str, rm: int, limit: int, seed: int = 1) -> tuple[int, list[str]]:
    """(vectors compared, the mismatches)."""
    _, model, _ = FUNCTIONS[function]
    n, bad = 0, []
    for *ops, result, flags in vectors(gen, function, rm, limit, seed):
        n += 1
        got = model(*ops, rm)
        if got != (result, flags):
            bad.append(f"{function} rm={rm} {' '.join(f'{x:x}' for x in ops)}: got {got[0]:x} "
                       f"flags {got[1]:02x}, expected {result:x} flags {flags:02x}")
    return n, bad


def compare_minmax(gen: str, name: str, limit: int, seed: int = 1) -> tuple[int, list[str]]:
    """min / max are not in TestFloat: derive them from its quiet compares
    (the same operands come out for the same seed)."""
    f = FMT[name]
    n, bad = 0, []
    for (a, b, less, flags), (a2, b2, same, _) in zip(vectors(gen, f"{name}_lt_quiet", RNE, limit, seed),
                                                      vectors(gen, f"{name}_eq", RNE, limit, seed)):
        assert (a, b) == (a2, b2)
        n += 1
        na, nb = (a << 1 & f.mask) > (f.inf << 1), (b << 1 & f.mask) > (f.inf << 1)
        a_first = less or (same and a & f.sign)
        lo = f.nan if na and nb else a if nb or (a_first and not na) else b
        hi = f.nan if na and nb else a if nb or (not a_first and not na) else b
        if sf.fmin(f, a, b) != (lo, flags) or sf.fmax(f, a, b) != (hi, flags):
            bad.append(f"{name} min/max {a:x} {b:x}")
    return n, bad


GEN = os.environ.get("TESTFLOAT_GEN", "")
needs_testfloat = pytest.mark.skipif(not GEN, reason="set TESTFLOAT_GEN to Berkeley TestFloat's testfloat_gen")


@needs_testfloat
@pytest.mark.parametrize("function", list(FUNCTIONS))
def test_testfloat(function):
    limit = int(os.environ.get("TESTFLOAT_MAX", "100000"))
    for rm in ROUNDINGS if FUNCTIONS[function][2] else [RNE]:
        n, bad = compare(GEN, function, rm, limit)
        assert n and not bad, f"{len(bad)} of {n} differ:\n" + "\n".join(bad[:10])


@needs_testfloat
@pytest.mark.parametrize("name", list(FMT))
def test_testfloat_minmax(name):
    n, bad = compare_minmax(GEN, name, int(os.environ.get("TESTFLOAT_MAX", "100000")))
    assert n and not bad, f"{len(bad)} of {n} differ:\n" + "\n".join(bad[:10])


# -------------------------------------------------------- without TestFloat
def d2b(x: float) -> int:
    return struct.unpack("<Q", struct.pack("<d", x))[0]


def b2d(b: int) -> float:
    return struct.unpack("<d", struct.pack("<Q", b))[0]


def operand(rng: random.Random, f: sf.Format) -> int:
    """Random patterns, biased to the ends of the exponent range and to
    short and long runs of equal fraction bits."""
    sign = rng.getrandbits(1) << (f.bits - 1)
    e = rng.choice([0, 0, 1, 2, f.emask - 1, f.emask, f.bias, rng.randrange(f.emask + 1),
                    f.bias + rng.randint(-60, 60)])
    m = rng.choice([0, 1, f.fmask, f.qbit, rng.getrandbits(f.mbits),
                    rng.getrandbits(f.mbits) & rng.getrandbits(f.mbits) & rng.getrandbits(f.mbits),
                    f.fmask & ~((1 << rng.randrange(f.mbits)) - 1)])
    return sign | (e << f.mbits) | m


def value(f: sf.Format, a: int) -> Fraction:
    """Exact value of a finite number, straight from the format's definition."""
    e, m = (a >> f.mbits) & f.emask, a & f.fmask
    v = Fraction(m, 1 << f.mbits) + (1 if e else 0)
    v *= Fraction(2) ** ((e or 1) - f.bias)
    return -v if a & f.sign else v


def test_host():
    """Double precision against the host (round to nearest, results only)."""
    rng = random.Random(1)
    host = {"add": lambda a, b: a + b, "sub": lambda a, b: a - b, "mul": lambda a, b: a * b}
    for _ in range(40000):
        a, b = operand(rng, F64), operand(rng, F64)
        x, y = b2d(a), b2d(b)
        cases = {n: g(x, y) for n, g in host.items()}
        if y != 0:
            cases["div"] = x / y
        for n, want in cases.items():
            got, _ = getattr(sf, n)(F64, a, b, RNE)
            assert got == (F64.nan if math.isnan(want) else d2b(want)), f"{n} {a:x} {b:x}"
        if x >= 0:
            assert sf.sqrt(F64, a, RNE)[0] == d2b(math.sqrt(x)), f"sqrt {a:x}"
        assert sf.eq(F64, a, b)[0] == (x == y)
        assert sf.lt(F64, a, b)[0] == (x < y)
        assert sf.le(F64, a, b)[0] == (x <= y)


@pytest.mark.parametrize("f", [F32, F64], ids=["f32", "f64"])
def test_rounding_brackets_the_exact_result(f):
    """Every mode, against exact fractions: the rounded result is the right
    one of the two neighbours, and NX / OF / UF follow from it."""
    rng = random.Random(2)
    biggest = value(f, f.inf - 1)
    smallest_normal = value(f, f.hidden)
    for _ in range(8000):
        a, b, c = (operand(rng, f) for _ in range(3))
        if any(sf.is_nan(f, x) or sf.is_inf(f, x) for x in (a, b, c)):
            continue
        exact = value(f, a) * value(f, b) + value(f, c)
        res = {rm: sf.fma(f, a, b, c, rm) for rm in ROUNDINGS}
        lo, hi = res[RDN][0], res[RUP][0]
        if exact == 0:
            assert all(sf.is_zero(f, r) and fl == 0 for r, fl in res.values())
            continue
        inexact = any(fl & NX for _, fl in res.values())
        assert all(bool(fl & NX) == inexact for _, fl in res.values())
        if not inexact:
            assert all(value(f, r) == exact and not fl for r, fl in res.values())
            continue
        neg = exact < 0
        assert res[RTZ][0] == (hi if neg else lo)
        if not sf.is_inf(f, lo) and not sf.is_inf(f, hi):
            vlo, vhi = value(f, lo), value(f, hi)
            assert vlo < exact < vhi
            near = lo if exact - vlo < vhi - exact else hi if exact - vlo > vhi - exact else None
            assert res[RNE][0] == (near if near is not None else lo if not lo & 1 else hi)
            assert res[RMM][0] == (near if near is not None else lo if neg else hi)
            # tiny after rounding: with an unbounded exponent the result is subnormal
            for rm, (r, fl) in res.items():
                scale = Fraction(2) ** 200
                if abs(exact) < smallest_normal:
                    wide = _round_unbounded(f, exact * scale, rm)
                    assert bool(fl & UF) == (abs(wide) < smallest_normal * scale), f"rm={rm}"
                else:
                    assert not fl & UF
        else:
            assert abs(exact) > biggest
            assert res[RDN if neg else RUP] == ((f.sign if neg else 0) | f.inf, OF | NX)


def _round_unbounded(f: sf.Format, v: Fraction, rm: int) -> Fraction:
    """v rounded to the format's precision, exponent range aside."""
    e = 0
    m = abs(v)
    while m >= 2 * f.hidden:
        m /= 2
        e += 1
    while m < f.hidden:
        m *= 2
        e -= 1
    k = m.numerator // m.denominator
    r = m - k
    up = {RNE: r > Fraction(1, 2) or (r == Fraction(1, 2) and k & 1), RMM: r >= Fraction(1, 2),
          RTZ: False, RDN: v < 0 and r > 0, RUP: v > 0 and r > 0}[rm]
    out = (k + bool(up)) * Fraction(2) ** e
    return -out if v < 0 else out


def test_special_cases():
    one, inf, snan = 0x3F80_0000, F32.inf, F32.inf | 1
    neg = F32.sign
    assert sf.fma(F32, inf, 0, F32.nan, RNE) == (F32.nan, NV)       # inf * 0 + quiet NaN
    assert sf.div(F32, one, neg, RNE) == (neg | inf, DZ)
    assert sf.div(F32, 0, 0, RNE) == (F32.nan, NV)
    assert sf.sqrt(F32, neg, RNE) == (neg, 0)
    assert sf.sub(F32, one, one, RNE) == (0, 0) and sf.sub(F32, one, one, RDN) == (neg, 0)
    assert sf.fmin(F32, 0, neg) == (neg, 0) and sf.fmax(F32, neg, 0) == (0, 0)
    assert sf.fmin(F32, snan, one) == (one, NV) and sf.fmax(F32, F32.nan, F32.nan) == (F32.nan, 0)
    assert sf.to_int(F32, F32.nan, RNE, 32, True) == (0x7FFF_FFFF, NV)
    assert sf.to_int(F32, neg | inf, RNE, 64, True) == (1 << 63, NV)
    assert sf.to_int(F32, neg | one, RNE, 32, False) == (0, NV)
    assert sf.to_int(F32, 0xBF00_0000, RNE, 32, False) == (0, NX)   # -0.5 -> 0
    assert sf.convert(F64, F32, F64.inf | 1, RNE) == (F32.nan, NV)
    want = [(neg | inf, 0), (neg | one, 1), (neg | 1, 2), (neg, 3), (0, 4), (1, 5), (one, 6), (inf, 7),
            (snan, 8), (F32.nan, 9), (neg | snan, 8), (neg | F32.nan, 9)]
    assert all(sf.classify(F32, a) == 1 << bit for a, bit in want)
    assert (sf.sgnj(F32, one, neg), sf.sgnjn(F32, one, neg), sf.sgnjx(F32, neg | one, neg)) == \
        (neg | one, one, one)
