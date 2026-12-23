"""Reference for the floating-point unit tests: exact integer arithmetic.

Every finite operand is a sign and m * 2^e with an integer m. Results are
computed exactly (division and square root: to more bits than any format needs,
plus "something is left over") and then rounded once by `rounded`. Nothing here
follows the way the RTL works.

ref(op, d, rm, a, b, c) -> (64-bit result, flags); d: 1 = D, 0 = S.
"""

from __future__ import annotations

from math import isqrt

M64 = (1 << 64) - 1
BOX = 0xFFFF_FFFF << 32
RNE, RTZ, RDN, RUP, RMM = range(5)
NX, UF, OF, DZ, NV = 1, 2, 4, 8, 16

# Operations, numbered as in rv64_fpu_pkg
OPS = ("ADD SUB MUL CVT_F MADD MSUB NMSUB NMADD F2W F2WU F2L F2LU W2F WU2F L2F LU2F "
       "SGNJ SGNJN SGNJX CLASS MIN MAX MV_X MV_F LE LT EQ").split()
OP = {name: i for i, name in enumerate(OPS)}

# (fraction bits, exponent bits) of S and D
FMT = ((23, 8), (52, 11))


class Num:
    """One operand: sign, kind ('zero', 'num', 'inf', 'qnan', 'snan'), m * 2^e."""

    def __init__(self, raw: int, d: int) -> None:
        f, x = FMT[d]
        if not d:
            raw = raw & 0xFFFF_FFFF if raw >> 32 == 0xFFFF_FFFF else 0x7FC0_0000
        self.bits, self.d = raw, d
        self.sign = raw >> (f + x)
        exp, frac = (raw >> f) & ((1 << x) - 1), raw & ((1 << f) - 1)
        self.sub = exp == 0 and frac != 0
        if exp == (1 << x) - 1:
            self.kind = "inf" if frac == 0 else "qnan" if frac >> (f - 1) else "snan"
        else:
            self.kind = "num" if exp or frac else "zero"
        self.m = frac | (1 << f if exp else 0)
        self.e = max(exp, 1) - ((1 << (x - 1)) - 1) - f

    @property
    def nan(self) -> bool:
        return self.kind in ("qnan", "snan")

    @property
    def value(self) -> tuple[int, int]:
        return (-self.m if self.sign else self.m), self.e


def pack(d: int, bits: int) -> int:
    return bits if d else BOX | bits


def nan(d: int) -> int:
    return pack(d, 0x7FF8 << 48 if d else 0x7FC0_0000)


def inf(d: int, sign: int) -> int:
    f, x = FMT[d]
    return pack(d, sign << (f + x) | ((1 << x) - 1) << f)


def round_int(sign: int, m: int, cut: int, rm: int, left: bool = False) -> tuple[int, bool]:
    """m / 2^cut rounded to an integer, and whether that was inexact.
    `left`: the true value is a little more than m (by less than one)."""
    if cut <= 0:
        assert not left
        return m << -cut, False
    q, rest, half = m >> cut, m & ((1 << cut) - 1), 1 << (cut - 1)
    inexact = bool(rest or left)
    above = rest > half or (rest == half and left)
    up = {RNE: above or (rest == half and not left and q & 1),
          RMM: rest >= half,
          RTZ: False,
          RDN: sign and inexact,
          RUP: not sign and inexact}[rm]
    return q + bool(up), inexact


def rounded(d: int, rm: int, sign: int, m: int, e: int, left: bool = False) -> tuple[int, int]:
    """The nonzero value m * 2^e (and a bit, if `left`) as an S or D."""
    f, x = FMT[d]
    bias = (1 << (x - 1)) - 1
    e_min = 1 - bias - f                       # weight of the last place of subnormals
    last = e + m.bit_length() - 1 - f          # weight of the last place, any exponent
    # Tiny if still below the smallest normal number when rounded as if the
    # exponent had no limit
    q, _ = round_int(sign, m, last - e, rm, left)
    tiny = q.bit_length() + last - 1 < 1 - bias
    last = max(last, e_min)
    q, inexact = round_int(sign, m, last - e, rm, left)
    if q >> (f + 1):
        q, last = q >> 1, last + 1
    exp = last - e_min + 1 if q >> f else 0
    flags = NX if inexact else 0
    if exp >= (1 << x) - 1:
        up = rm in (RNE, RMM) or rm == (RDN if sign else RUP)
        return inf(d, sign) if up else pack(d, (inf(1, sign) if d else inf(0, sign) & 0xFFFF_FFFF) - 1), OF | NX
    if tiny and inexact:
        flags |= UF
    return pack(d, sign << (f + x) | exp << f | (q & ((1 << f) - 1))), flags


def add_mul(d: int, rm: int, a: Num, b: Num | None, c: Num | None, neg_p: int, neg_c: int) -> tuple[int, int]:
    """(-1)^neg_p a * b + (-1)^neg_c c; a missing b is 1, a missing c nothing."""
    have = [o for o in (a, b, c) if o is not None]
    flags = NV if any(o.kind == "snan" for o in have) else 0
    if b is not None and {a.kind, b.kind} == {"inf", "zero"}:
        return nan(d), NV
    if any(o.nan for o in have):
        return nan(d), flags
    p_sign = a.sign ^ (b.sign if b else 0) ^ neg_p
    c_sign = c.sign ^ neg_c if c else p_sign
    if a.kind == "inf" or (b and b.kind == "inf"):
        if c and c.kind == "inf" and c_sign != p_sign:
            return nan(d), NV
        return inf(d, p_sign), 0
    if c and c.kind == "inf":
        return inf(d, c_sign), 0
    pm, pe = a.m * (b.m if b else 1), a.e + (b.e if b else 0)
    cm, ce = (c.m, c.e) if c else (0, pe)
    e = min(pe, ce)
    total = (-1) ** p_sign * (pm << (pe - e)) + (-1) ** c_sign * (cm << (ce - e))
    if total == 0:
        sign = p_sign if p_sign == c_sign else int(rm == RDN)
        return pack(d, sign << (63 if d else 31)), 0
    return rounded(d, rm, int(total < 0), abs(total), e)


def to_int(rm: int, a: Num, kind: int) -> tuple[int, int]:
    """kind: 0 W, 1 WU, 2 L, 3 LU"""
    bits = 64 if kind & 2 else 32
    lo, hi = (0, (1 << bits) - 1) if kind & 1 else (-1 << (bits - 1), (1 << (bits - 1)) - 1)
    if a.nan or a.kind == "inf":
        v, flags = (lo if a.kind == "inf" and a.sign else hi), NV
    else:
        q, inexact = round_int(a.sign, a.m, -a.e, rm)
        v, flags = (-q if a.sign else q), NX if inexact else 0
        if not lo <= v <= hi:
            v, flags = (lo if v < lo else hi), NV
    if bits == 32:                             # both W and WU results are sign-extended
        v = ((v & 0xFFFF_FFFF) ^ 0x8000_0000) - 0x8000_0000
    return v & M64, flags


def from_int(d: int, rm: int, raw: int, kind: int) -> tuple[int, int]:
    bits = 64 if kind & 2 else 32
    v = raw & ((1 << bits) - 1)
    if not kind & 1 and v >> (bits - 1):
        v -= 1 << bits
    return rounded(d, rm, int(v < 0), abs(v), 0) if v else (pack(d, 0), 0)


def order(a: Num, b: Num) -> int:
    """-1, 0, 1 for a < b, a = b, a > b (no NaNs; -0 = +0)"""
    def key(n: Num) -> int:
        mag = n.bits & ((1 << (63 if n.d else 31)) - 1)      # ordered like the values
        return -mag if n.sign else mag
    return (key(a) > key(b)) - (key(a) < key(b))


def ref(op: str, d: int, rm: int, ra: int, rb: int, rc: int) -> tuple[int, int]:
    if op in ("W2F", "WU2F", "L2F", "LU2F"):
        return from_int(d, rm, ra, ("W2F", "WU2F", "L2F", "LU2F").index(op))
    if op == "MV_X":
        return (ra if d else (((ra & 0xFFFF_FFFF) ^ 0x8000_0000) - 0x8000_0000) & M64), 0
    if op == "MV_F":
        return (ra if d else BOX | (ra & 0xFFFF_FFFF)), 0
    if op == "CVT_F":
        return add_mul(d, rm, Num(ra, 1 - d), None, None, 0, 0)
    a, b, c = Num(ra, d), Num(rb, d), Num(rc, d)
    if op in ("F2W", "F2WU", "F2L", "F2LU"):
        return to_int(rm, a, ("F2W", "F2WU", "F2L", "F2LU").index(op))
    if op == "ADD":
        return add_mul(d, rm, a, None, b, 0, 0)
    if op == "SUB":
        return add_mul(d, rm, a, None, b, 0, 1)
    if op == "MUL":
        return add_mul(d, rm, a, b, None, 0, 0)
    if op in ("MADD", "MSUB", "NMSUB", "NMADD"):
        return add_mul(d, rm, a, b, c, int(op[0] == "N"), int(op in ("MSUB", "NMADD")))
    top = 63 if d else 31
    if op in ("SGNJ", "SGNJN", "SGNJX"):
        s = {"SGNJ": b.sign, "SGNJN": 1 - b.sign, "SGNJX": a.sign ^ b.sign}[op]
        return pack(d, (a.bits & ((1 << top) - 1)) | s << top), 0
    if op == "CLASS":
        kind = "sub" if a.sub else a.kind
        return 1 << ({"snan": 8, "qnan": 9}[kind] if a.nan else
                     {"inf": (7, 0), "num": (6, 1), "sub": (5, 2), "zero": (4, 3)}[kind][a.sign]), 0
    signalling = NV if "snan" in (a.kind, b.kind) else 0
    if op in ("MIN", "MAX"):
        if a.nan or b.nan:
            return (nan(d) if a.nan and b.nan else pack(d, (b if a.nan else a).bits)), signalling
        o = order(a, b) or b.sign - a.sign      # -0 below +0
        return pack(d, (a if (o <= 0) == (op == "MIN") else b).bits), signalling
    if a.nan or b.nan:                          # compares
        return 0, signalling if op == "EQ" else NV
    o = order(a, b)
    return int({"LE": o <= 0, "LT": o < 0, "EQ": o == 0}[op]), 0


def ref_div(d: int, rm: int, ra: int, rb: int) -> tuple[int, int]:
    a, b = Num(ra, d), Num(rb, d)
    sign = a.sign ^ b.sign
    if a.nan or b.nan:
        return nan(d), NV if "snan" in (a.kind, b.kind) else 0
    if a.kind == b.kind and a.kind != "num":    # 0/0, inf/inf
        return nan(d), NV
    if a.kind == "inf" or b.kind == "zero":
        return inf(d, sign), DZ if a.kind != "inf" else 0
    if a.kind == "zero" or b.kind == "inf":
        return pack(d, sign << (63 if d else 31)), 0
    q, rest = divmod(a.m << 120, b.m)
    return rounded(d, rm, sign, q, a.e - b.e - 120, rest != 0)


def ref_sqrt(d: int, rm: int, ra: int) -> tuple[int, int]:
    a = Num(ra, d)
    if a.nan or (a.sign and a.kind != "zero"):
        return nan(d), NV if a.kind != "qnan" else 0
    if a.kind != "num":
        return pack(d, a.bits), 0
    shift = 120 + (a.e & 1)
    m = a.m << shift
    q = isqrt(m)
    return rounded(d, rm, 0, q, (a.e - shift) // 2, q * q != m)
