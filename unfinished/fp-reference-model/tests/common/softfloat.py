"""IEEE 754 arithmetic for RISC-V F and D, exact, on Python integers.

The golden reference for the floating-point instructions (iss.py uses it).
Values are bit patterns (unsigned ints), a format is F32 or F64, and every
arithmetic function returns (result bits, flags). Nothing here depends on
the host's floating point.

RISC-V choices that IEEE 754 leaves open:
  * every NaN result is the canonical quiet NaN (no payload propagation);
  * tininess is detected after rounding;
  * inf * 0 + NaN raises invalid, also for a quiet NaN;
  * min / max are minimumNumber / maximumNumber (-0 < +0, a NaN loses to a
    number, a signalling NaN also raises invalid);
  * conversions to integers saturate, NaN gives the largest positive value,
    and out-of-range raises invalid only (not inexact).

How it works: unpack() turns a finite number into (sign, sig, exp) with
value = sig * 2^exp. The operations compute the exact result in that form
(division and square root: enough bits plus a "there is more" flag), and
round_pack() does all the rounding, in one place.
"""

from __future__ import annotations

from dataclasses import dataclass
from math import isqrt

RNE, RTZ, RDN, RUP, RMM = range(5)                   # rounding modes (frm encoding)
NX, UF, OF, DZ, NV = 1, 2, 4, 8, 16                  # flags (fflags bits)


@dataclass(frozen=True, eq=False)
class Format:
    name: str
    bits: int                                        # width of the encoding
    mbits: int                                       # stored fraction bits

    def __post_init__(self):
        put = lambda k, v: object.__setattr__(self, k, v)  # noqa: E731  (frozen)
        ebits = self.bits - 1 - self.mbits
        put("emask", (1 << ebits) - 1)               # all-ones exponent field
        put("bias", (1 << (ebits - 1)) - 1)
        put("emin", 1 - self.bias)                   # exponent of the smallest normal
        put("fmask", (1 << self.mbits) - 1)
        put("hidden", 1 << self.mbits)
        put("sign", 1 << (self.bits - 1))
        put("mask", (1 << self.bits) - 1)
        put("inf", self.emask << self.mbits)
        put("qbit", 1 << (self.mbits - 1))
        put("nan", self.inf | self.qbit)             # the canonical NaN


F32 = Format("s", 32, 23)
F64 = Format("d", 64, 52)


# ------------------------------------------------------------ taking apart
def is_nan(f: Format, a: int) -> bool:
    return (a & ~f.sign) > f.inf


def is_snan(f: Format, a: int) -> bool:
    return (a & ~f.sign) > f.inf and not a & f.qbit


def is_inf(f: Format, a: int) -> bool:
    return (a & ~f.sign) == f.inf


def is_zero(f: Format, a: int) -> bool:
    return not a & ~f.sign


def unpack(f: Format, a: int) -> tuple[int, int, int]:
    """(sign, sig, exp) of a finite number: value = (-1)^sign * sig * 2^exp."""
    e = (a >> f.mbits) & f.emask
    m = a & f.fmask
    if e:
        return a >> (f.bits - 1), m | f.hidden, e - f.bias - f.mbits
    return a >> (f.bits - 1), m, f.emin - f.mbits


def _nan(f: Format, *ops: int) -> tuple[int, int]:
    """The result when an operand is a NaN."""
    return f.nan, NV if any(is_snan(f, a) for a in ops) else 0


# ---------------------------------------------------------------- rounding
def _round_int(sig: int, shift: int, sticky: bool, sign: int, rm: int) -> tuple[int, bool]:
    """(sig + a bit more if sticky) / 2^shift rounded to an integer, and
    whether that was inexact."""
    if shift <= 0:
        kept, half, rest = sig << -shift, 0, sticky
    else:
        kept = sig >> shift
        half = (sig >> (shift - 1)) & 1
        rest = sticky or bool(sig & ((1 << (shift - 1)) - 1))
    if not half and not rest:
        return kept, False
    if rm == RNE:
        up = half and (rest or kept & 1)
    elif rm == RMM:
        up = half
    elif rm == RTZ:
        up = 0
    elif rm == RDN:
        up = sign
    elif rm == RUP:
        up = not sign
    else:
        raise ValueError(f"rounding mode {rm}")
    return kept + (1 if up else 0), True


def round_pack(f: Format, sign: int, sig: int, exp: int, rm: int,
               sticky: bool = False) -> tuple[int, int]:
    """Round (-1)^sign * sig * 2^exp to format f. sticky: the exact value is
    a little larger in magnitude (by less than one unit of sig)."""
    s = f.sign if sign else 0
    if not sig:
        return s, 0
    e = exp + sig.bit_length() - 1                   # exponent of the leading bit
    unit = max(e, f.emin) - f.mbits                  # weight of the result's last bit
    kept, inexact = _round_int(sig, unit - exp, sticky, sign, rm)
    flags = NX if inexact else 0
    if inexact and e < f.emin:
        # tiny unless rounding to full precision (as if the exponent had no
        # lower limit) reaches the smallest normal number
        full, _ = _round_int(sig, e - f.mbits - exp, sticky, sign, rm)
        if e < f.emin - 1 or full < 2 * f.hidden:
            flags |= UF
    if kept >= 2 * f.hidden:                         # rounded up to the next power of two
        kept >>= 1
        unit += 1
    biased = unit + f.mbits + f.bias if kept & f.hidden else 0
    if biased >= f.emask:
        to_inf = rm in (RNE, RMM) or rm == (RDN if sign else RUP)
        return s | (f.inf if to_inf else f.inf - 1), OF | NX
    return s | (biased << f.mbits) | (kept & f.fmask), flags


# -------------------------------------------------------------- arithmetic
def fma(f: Format, a: int, b: int, c: int, rm: int) -> tuple[int, int]:
    """a * b + c with one rounding."""
    if (is_inf(f, a) and is_zero(f, b)) or (is_zero(f, a) and is_inf(f, b)):
        return f.nan, NV
    if is_nan(f, a) or is_nan(f, b) or is_nan(f, c):
        return _nan(f, a, b, c)
    psign = (a ^ b) & f.sign
    if is_inf(f, a) or is_inf(f, b):
        if is_inf(f, c) and (c & f.sign) != psign:
            return f.nan, NV
        return psign | f.inf, 0
    if is_inf(f, c):
        return c, 0
    _, ma, ea = unpack(f, a)
    _, mb, eb = unpack(f, b)
    sc, mc, ec = unpack(f, c)
    return _add(f, 1 if psign else 0, ma * mb, ea + eb, sc, mc, ec, rm)


def _add(f: Format, sa: int, ma: int, ea: int, sb: int, mb: int, eb: int,
         rm: int) -> tuple[int, int]:
    """Exact sum of two finite numbers, rounded."""
    if not ma and not mb:                            # 0 + 0: the sign, or +0 (-0 for RDN)
        return (f.sign if (sa if sa == sb else rm == RDN) else 0), 0
    if not ma:
        return round_pack(f, sb, mb, eb, rm)
    if not mb:
        return round_pack(f, sa, ma, ea, rm)
    e = min(ea, eb)
    total = (-ma if sa else ma) * (1 << (ea - e)) + (-mb if sb else mb) * (1 << (eb - e))
    if not total:                                    # exact cancellation
        return (f.sign if rm == RDN else 0), 0
    return round_pack(f, int(total < 0), abs(total), e, rm)


def add(f: Format, a: int, b: int, rm: int) -> tuple[int, int]:
    if is_nan(f, a) or is_nan(f, b):
        return _nan(f, a, b)
    if is_inf(f, a):
        return (f.nan, NV) if is_inf(f, b) and a != b else (a, 0)
    if is_inf(f, b):
        return b, 0
    return _add(f, *unpack(f, a), *unpack(f, b), rm)


def sub(f: Format, a: int, b: int, rm: int) -> tuple[int, int]:
    return add(f, a, b ^ f.sign, rm)                 # (a NaN stays a NaN)


def mul(f: Format, a: int, b: int, rm: int) -> tuple[int, int]:
    if is_nan(f, a) or is_nan(f, b):
        return _nan(f, a, b)
    sign = (a ^ b) & f.sign
    if is_inf(f, a) or is_inf(f, b):
        return (f.nan, NV) if is_zero(f, a) or is_zero(f, b) else (sign | f.inf, 0)
    _, ma, ea = unpack(f, a)
    _, mb, eb = unpack(f, b)
    return round_pack(f, 1 if sign else 0, ma * mb, ea + eb, rm)


def div(f: Format, a: int, b: int, rm: int) -> tuple[int, int]:
    if is_nan(f, a) or is_nan(f, b):
        return _nan(f, a, b)
    sign = (a ^ b) & f.sign
    if is_inf(f, a):
        return (f.nan, NV) if is_inf(f, b) else (sign | f.inf, 0)
    if is_inf(f, b):
        return sign, 0
    if is_zero(f, b):
        return (f.nan, NV) if is_zero(f, a) else (sign | f.inf, DZ)
    _, ma, ea = unpack(f, a)
    _, mb, eb = unpack(f, b)
    k = f.mbits + 3 + max(0, mb.bit_length() - ma.bit_length())
    q, r = divmod(ma << k, mb)                       # at least mbits + 3 bits
    return round_pack(f, 1 if sign else 0, q, ea - eb - k, rm, sticky=r != 0)


def sqrt(f: Format, a: int, rm: int) -> tuple[int, int]:
    if is_nan(f, a):
        return _nan(f, a)
    if is_zero(f, a):
        return a, 0                                  # sqrt(-0) = -0
    if a & f.sign:
        return f.nan, NV
    if is_inf(f, a):
        return a, 0
    _, m, e = unpack(f, a)
    k = 2 * (f.mbits + 3)
    if (e - k) & 1:                                  # the exponent must be even
        k += 1
    m <<= k
    r = isqrt(m)
    return round_pack(f, 0, r, (e - k) // 2, rm, sticky=r * r != m)


# ------------------------------------------------ compare, min / max, signs
def _key(f: Format, a: int) -> int:
    """Orders the non-NaN numbers, with -0 just below +0."""
    return -(a & ~f.sign) - 1 if a & f.sign else a


def _less(f: Format, a: int, b: int, or_equal: bool) -> bool:
    if is_zero(f, a) and is_zero(f, b):
        return or_equal
    return a == b if or_equal and a == b else _key(f, a) < _key(f, b)


def eq(f: Format, a: int, b: int) -> tuple[int, int]:
    if is_nan(f, a) or is_nan(f, b):
        return 0, _nan(f, a, b)[1]                   # quiet: only a signalling NaN is invalid
    return int(a == b or (is_zero(f, a) and is_zero(f, b))), 0


def lt(f: Format, a: int, b: int) -> tuple[int, int]:
    if is_nan(f, a) or is_nan(f, b):
        return 0, NV
    return int(_less(f, a, b, False)), 0


def le(f: Format, a: int, b: int) -> tuple[int, int]:
    if is_nan(f, a) or is_nan(f, b):
        return 0, NV
    return int(_less(f, a, b, True)), 0


def _minmax(f: Format, a: int, b: int, want_max: bool) -> tuple[int, int]:
    flags = _nan(f, a, b)[1]
    if is_nan(f, a):
        return (f.nan if is_nan(f, b) else b), flags
    if is_nan(f, b):
        return a, flags
    return (a if (_key(f, a) > _key(f, b)) == want_max else b), flags


def fmin(f: Format, a: int, b: int) -> tuple[int, int]:
    return _minmax(f, a, b, False)


def fmax(f: Format, a: int, b: int) -> tuple[int, int]:
    return _minmax(f, a, b, True)


def sgnj(f: Format, a: int, b: int) -> int:
    return (a & ~f.sign) | (b & f.sign)


def sgnjn(f: Format, a: int, b: int) -> int:
    return (a & ~f.sign) | (~b & f.sign)


def sgnjx(f: Format, a: int, b: int) -> int:
    return a ^ (b & f.sign)


def classify(f: Format, a: int) -> int:
    """FCLASS's one-hot mask: 0 -inf, 1 -normal, 2 -subnormal, 3 -0, 4 +0,
    5 +subnormal, 6 +normal, 7 +inf, 8 signalling NaN, 9 quiet NaN."""
    if is_nan(f, a):
        return 1 << (8 if is_snan(f, a) else 9)
    mag = a & ~f.sign
    kind = 0 if mag == 0 else 1 if mag < f.hidden else 2 if mag < f.inf else 3
    return 1 << (3 - kind if a & f.sign else 4 + kind)


# ------------------------------------------------------------- conversions
def to_int(f: Format, a: int, rm: int, bits: int, signed: bool) -> tuple[int, int]:
    """To a `bits`-wide integer. The result is the two's complement pattern
    (`bits` wide: the caller sign-extends W and WU results)."""
    hi = (1 << (bits - 1)) - 1 if signed else (1 << bits) - 1
    lo = -(1 << (bits - 1)) if signed else 0
    mask = (1 << bits) - 1
    if is_nan(f, a):
        return hi, NV
    if is_inf(f, a):
        return (lo & mask if a & f.sign else hi), NV
    sign, m, e = unpack(f, a)
    v, inexact = _round_int(m, -e, False, sign, rm)
    if sign:
        v = -v
    if not lo <= v <= hi:
        return (lo & mask if sign else hi), NV
    return v & mask, NX if inexact else 0


def from_int(f: Format, v: int, rm: int, bits: int, signed: bool) -> tuple[int, int]:
    """From the low `bits` bits of v."""
    v &= (1 << bits) - 1
    if signed and v >> (bits - 1):
        v -= 1 << bits
    return round_pack(f, int(v < 0), abs(v), 0, rm)


def convert(src: Format, dst: Format, a: int, rm: int) -> tuple[int, int]:
    """Between floating-point formats."""
    if is_nan(src, a):
        return dst.nan, NV if is_snan(src, a) else 0
    s = dst.sign if a & src.sign else 0
    if is_inf(src, a):
        return s | dst.inf, 0
    return round_pack(dst, *unpack(src, a), rm)
