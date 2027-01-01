"""RV64IMAC + Zba/Zbb/Zbs + Zicsr + Zifencei ISS (machine mode): the golden
reference.

It models the same SoC as rv64_soc.sv (aliased RAM, CLINT, TOHOST / SIGOUT
MMIO, 32-bit physical address space) and the same implementation choices as
the RTL (CSR set, WARL behaviour, trap causes and mtval values), so the
SIGOUT streams can be compared word for word.

Interrupts depend on timing, which an ISS does not have. They are replayed:
the RTL testbench records every interrupt as (cause, mepc, minstret[31:0])
and the ISS takes the same interrupt when it reaches the same instruction
with the same instret count. At that point the ISS checks the interrupt was
really enabled (mstatus.MIE and the mie bit, and msip for software
interrupts).

mcycle / mtime cannot match a pipeline; the ISS advances them by one per
step and tests must not compare them.

F and D (with the compressed C.FLD / C.FSD / C.FLDSP / C.FSDSP) exist only
with RV64(..., fpu=True); without it nothing below behaves differently from
a core without floating point. Choices the RTL has to share:
  * the f registers and fcsr reset to 0 (undefined by the architecture:
    programs should write them first);
  * mstatus.FS resets to Off. With FS = Off every FP instruction, including
    loads and stores, and every access to fflags / frm / fcsr is illegal
    (before any address check);
  * FS becomes Dirty when an instruction writes an f register, raises at
    least one flag (even one that is already set), or is a CSR instruction
    that writes fflags / frm / fcsr, whatever the value. Compares, moves to
    x registers and stores that raise nothing leave it alone. SD = (FS = 3);
  * frm holds all 3-bit values. An instruction with an rm field is illegal
    for rm = 5 or 6, and for rm = 7 while frm is 5..7, also when it cannot
    round (fcvt.d.s, fcvt.d.w), as the specification requires;
  * misaligned FP loads and stores trap like integer ones.
The commit log's FP part is described in commit_check.py.
"""

from __future__ import annotations

from dataclasses import dataclass, field

import softfloat as sf

XLEN = 64
MASK = (1 << 64) - 1
MASK32 = 0xFFFF_FFFF
PA_BITS = 32                                         # physical address width
TOHOST = 0xF000_0000                                 # low word of doubleword 0
SIGOUT = 0xF000_0008                                 # low word of doubleword 1
IRQACK = 0xF000_0010
UART = 0xF000_1000                                   # 8 registers, 8 bytes apart
DMA = 0xF000_2000                                     # the copying device
PLIC = 0xF400_0000                                   # 64 MiB; source 1 is the UART
MISA = (2 << 62) | 0x141107                          # MXL=2, I, M, A, B, C, S, U
MISA_FD = 1 << 5 | 1 << 3                            # F, D (fpu=True)
INT_BIT = 1 << 63

CAUSE_FETCH_ACCESS = 1
CAUSE_ILLEGAL_INST = 2
CAUSE_BREAKPOINT = 3
CAUSE_MISALIGNED_LOAD = 4
CAUSE_LOAD_ACCESS = 5
CAUSE_MISALIGNED_STORE = 6
CAUSE_STORE_ACCESS = 7
CAUSE_ECALL_U = 8
CAUSE_ECALL_S = 9
CAUSE_ECALL_M = 11
CAUSE_FETCH_PAGE = 12
CAUSE_LOAD_PAGE = 13
CAUSE_STORE_PAGE = 15
PAGE_CAUSE = {"x": CAUSE_FETCH_PAGE, "r": CAUSE_LOAD_PAGE, "w": CAUSE_STORE_PAGE}
ACCESS_CAUSE = {"x": CAUSE_FETCH_ACCESS, "r": CAUSE_LOAD_ACCESS, "w": CAUSE_STORE_ACCESS}

PRV_U, PRV_S, PRV_M = 0, 1, 3

# mstatus fields
MS_SIE, MS_MIE, MS_SPIE, MS_MPIE, MS_SPP = 1 << 1, 1 << 3, 1 << 5, 1 << 7, 1 << 8
MS_MPP_SHIFT = 11
MS_MPP = 3 << MS_MPP_SHIFT
MS_MPRV, MS_SUM, MS_MXR = 1 << 17, 1 << 18, 1 << 19
MS_TVM, MS_TW, MS_TSR = 1 << 20, 1 << 21, 1 << 22
MS_XL = (2 << 32) | (2 << 34)                        # UXL = SXL = 64 (read-only)
MSTATUS_W = (MS_SIE | MS_MIE | MS_SPIE | MS_MPIE | MS_SPP | MS_MPP | MS_MPRV | MS_SUM |
             MS_MXR | MS_TVM | MS_TW | MS_TSR)
SSTATUS_W = MS_SIE | MS_SPIE | MS_SPP | MS_SUM | MS_MXR
MS_FS = 3 << 13                                      # Off, Initial, Clean, Dirty (fpu=True)
MS_SD = 1 << 63                                      # read-only: FS is Dirty
FP_CSRS = (0x001, 0x002, 0x003)                      # fflags, frm, fcsr
FP_BOX = 0xFFFF_FFFF << 32                           # a single in an f register: upper bits all 1
MEDELEG_W = 0xB3FF                                   # not ecall-from-M (11)
MIDELEG_W = 0x222                                    # SSI, STI, SEI
MIE_W = 0xAAA
MIP_SW = 0x222                                       # SSIP, STIP, SEIP: software-written
SATP_PPN = (1 << 44) - 1
CLINT_BASE = 0x0200_0000


def sext(value: int, bits: int) -> int:
    sign = 1 << (bits - 1)
    return ((value & ((1 << bits) - 1)) ^ sign) - sign


def s64(value: int) -> int:
    return sext(value, 64)


def to_signed(value: int) -> int:
    """Signed view of a register value (64-bit)."""
    return sext(value, 64)


def w(value: int) -> int:
    """RV64 W-op result: sign-extend the low word, as an unsigned register value."""
    return sext(value, 32) & MASK


class Divergence(Exception):
    """The replayed interrupt schedule does not fit this execution."""


class Trap(Exception):
    def __init__(self, cause: int, tval: int = 0):
        super().__init__(cause, tval)
        self.cause = cause
        self.tval = tval & MASK


@dataclass
class IssResult:
    tohost: int | None
    signature: list[int] = field(default_factory=list)
    instret: int = 0
    halted_by: str = ""        # "tohost" or "limit"
    retired: int = 0           # instructions that completed (not trapped)
    regs: list[int] = field(default_factory=list)
    traps: list[tuple[int, int, int]] = field(default_factory=list)  # (pc, cause, tval)
    fregs: list[int] = field(default_factory=list)                   # with fpu=True
    fcsr: int = 0


class Uart:
    """rv64_uart.sv without its timing: bytes move at once. So a program may read
    LSR or RBR only when that makes no difference (tests/unit/tb_uart.py has the rest).
    Bytes only arrive in loop mode."""

    def __init__(self):
        self.regs = [0, 0, 0, 3, 0, 0, 0, 0]
        self.sent: list[int] = []
        self.rx: list[int] = []
        self.empty = False                  # "transmitter empty" interrupt due

    def read(self, r: int) -> int:
        if r == 0:
            return self.rx.pop(0) if self.rx else 0
        if r == 2:
            cause = self.cause()
            self.empty &= cause != 2
            return cause | (0xC0 if self.regs[2] & 1 else 0)
        return {5: 0x60 | bool(self.rx), 6: 0xB0}.get(r, self.regs[r])

    def write(self, r: int, v: int) -> None:
        if r == 0:
            (self.rx if self.regs[4] & 0x10 else self.sent).append(v)
        self.empty |= r == 0 or (r == 1 and v & 2 and not self.regs[1] & 2)
        self.regs[r] = v

    def cause(self) -> int:
        """Low bits of IIR: 1 = no interrupt."""
        return 4 if self.regs[1] & 1 and self.rx else 2 if self.regs[1] & 2 and self.empty else 1


class Plic:
    """rv64_plic.sv without its timing; contexts 0 (M) and 1 (S)."""

    def __init__(self, uart: Uart):
        self.uart = uart
        self.prio, self.enable, self.threshold = [0] * 8, [0, 0], [0, 0]
        self.pending: set[int] = set()
        self.serving: set[int] = set()

    def best(self, c: int) -> int:
        if self.uart.cause() != 1 and 1 not in self.serving:
            self.pending.add(1)
        return max((i for i in self.pending if self.enable[c] >> i & 1 and self.prio[i]),
                   key=lambda i: (self.prio[i], -i), default=0)

    def irq(self, c: int) -> bool:
        i = self.best(c)
        return bool(i) and self.prio[i] > self.threshold[c]

    def read(self, a: int) -> int:
        """32-bit registers, by byte offset."""
        c = a >> 12 & 1
        if a < 32:
            return self.prio[a >> 2]
        if a == 0x1000:
            return sum(1 << i for i in self.pending if self.best(0) >= 0)
        if a in (0x2000, 0x2080):
            return self.enable[a >> 7 & 1]
        if a & ~0x1000 == 0x20_0000:
            return self.threshold[c]
        if a & ~0x1000 == 0x20_0004:
            i = self.best(c)
            if i:
                self.pending.discard(i)
                self.serving.add(i)
            return i
        return 0

    def write(self, a: int, v: int) -> None:
        c = a >> 12 & 1
        if 0 < a < 32:
            self.prio[a >> 2] = v & 7
        elif a in (0x2000, 0x2080):
            self.enable[a >> 7 & 1] = v & 0xFE
        elif a & ~0x1000 == 0x20_0000:
            self.threshold[c] = v & 7
        elif a & ~0x1000 == 0x20_0004 and v < 8 and self.enable[c] >> v & 1:
            self.serving.discard(v)


# ---------------------------------------------------------------------------
# Zba / Zbb / Zbs (RV64)
# ---------------------------------------------------------------------------
# OP (0x33): (funct3, funct7) -> name, or a dict rs2-field -> name
_B_OP = {
    (2, 0b0010000): "sh1add", (4, 0b0010000): "sh2add", (6, 0b0010000): "sh3add",
    (7, 0b0100000): "andn", (6, 0b0100000): "orn", (4, 0b0100000): "xnor",
    (4, 0b0000101): "min", (5, 0b0000101): "minu",
    (6, 0b0000101): "max", (7, 0b0000101): "maxu",
    (1, 0b0110000): "rol", (5, 0b0110000): "ror",
    (1, 0b0100100): "bclr", (5, 0b0100100): "bext",
    (1, 0b0110100): "binv", (1, 0b0010100): "bset",
}
# OP-32 (0x3B)
_B_OP32 = {
    (0, 0b0000100): "add.uw", (4, 0b0000100): {0: "zext.h"},
    (2, 0b0010000): "sh1add.uw", (4, 0b0010000): "sh2add.uw", (6, 0b0010000): "sh3add.uw",
    (1, 0b0110000): "rolw", (5, 0b0110000): "rorw",
}


def b_decode(opcode: int, inst: int) -> str | None:
    """Name of the Zba/Zbb/Zbs instruction `inst` (RV64 encodings), or None."""
    f3 = (inst >> 12) & 7
    f7 = inst >> 25
    f6 = inst >> 26
    rs2f = (inst >> 20) & 0x1F
    imm12 = inst >> 20
    if opcode == 0x33:
        return _B_OP.get((f3, f7))
    if opcode == 0x3B:
        e = _B_OP32.get((f3, f7))
        return e.get(rs2f) if isinstance(e, dict) else e
    if opcode == 0x13:
        if f3 == 1:
            if f6 == 0b010010:
                return "bclri"
            if f6 == 0b011010:
                return "binvi"
            if f6 == 0b001010:
                return "bseti"
            if f7 == 0b0110000:
                return {0: "clz", 1: "ctz", 2: "cpop", 4: "sext.b", 5: "sext.h"}.get(rs2f)
        if f3 == 5:
            if f6 == 0b011000:
                return "rori"
            if f6 == 0b010010:
                return "bexti"
            if imm12 == 0x287:
                return "orc.b"
            if imm12 == 0x6B8:
                return "rev8"
        return None
    if opcode == 0x1B:
        if f3 == 1:
            if f6 == 0b000010:
                return "slli.uw"
            if f7 == 0b0110000:
                return {0: "clzw", 1: "ctzw", 2: "cpopw"}.get(rs2f)
        if f3 == 5 and f7 == 0b0110000:
            return "roriw"
    return None


def _rot64(a: int, sh: int, left: bool) -> int:
    sh &= 63
    if left:
        return ((a << sh) | (a >> ((64 - sh) & 127))) & MASK
    return ((a >> sh) | (a << ((64 - sh) & 127))) & MASK


def _rot32(a: int, sh: int, left: bool) -> int:
    a &= MASK32
    sh &= 31
    if left:
        r = (a << sh) | (a >> ((32 - sh) & 63))
    else:
        r = (a >> sh) | (a << ((32 - sh) & 63))
    return w(r)


def bitmanip(op: str, a: int, b: int) -> int:
    """Zba/Zbb/Zbs semantics on 64-bit unsigned values (b: rs2 or immediate)."""
    sa, sb = s64(a), s64(b)
    sh = b & 63
    zw = a & MASK32                                   # zero-extended low word
    if op in ("sh1add", "sh2add", "sh3add"):
        r = (a << int(op[2])) + b
    elif op in ("sh1add.uw", "sh2add.uw", "sh3add.uw"):
        r = (zw << int(op[2])) + b
    elif op == "add.uw":
        r = zw + b
    elif op == "slli.uw":
        r = zw << sh
    elif op == "andn":
        r = a & ~b
    elif op == "orn":
        r = a | ~b
    elif op == "xnor":
        r = ~(a ^ b)
    elif op == "clz":
        r = 64 - a.bit_length()
    elif op == "clzw":
        r = 32 - zw.bit_length()
    elif op == "ctz":
        r = 64 if a == 0 else (a & -a).bit_length() - 1
    elif op == "ctzw":
        r = 32 if zw == 0 else (zw & -zw).bit_length() - 1
    elif op == "cpop":
        r = bin(a).count("1")
    elif op == "cpopw":
        r = bin(zw).count("1")
    elif op == "max":
        r = a if sa >= sb else b
    elif op == "maxu":
        r = max(a, b)
    elif op == "min":
        r = a if sa <= sb else b
    elif op == "minu":
        r = min(a, b)
    elif op == "sext.b":
        r = sext(a, 8)
    elif op == "sext.h":
        r = sext(a, 16)
    elif op == "zext.h":
        r = a & 0xFFFF
    elif op == "rol":
        r = _rot64(a, sh, True)
    elif op in ("ror", "rori"):
        r = _rot64(a, sh, False)
    elif op == "rolw":
        r = _rot32(a, b & 31, True)
    elif op in ("rorw", "roriw"):
        r = _rot32(a, b & 31, False)
    elif op == "orc.b":
        r = sum((0xFF << (8 * i)) for i in range(8) if (a >> (8 * i)) & 0xFF)
    elif op == "rev8":
        r = int.from_bytes(a.to_bytes(8, "little"), "big")
    elif op in ("bclr", "bclri"):
        r = a & ~(1 << sh)
    elif op in ("bext", "bexti"):
        r = (a >> sh) & 1
    elif op in ("binv", "binvi"):
        r = a ^ (1 << sh)
    elif op in ("bset", "bseti"):
        r = a | (1 << sh)
    else:
        raise ValueError(op)
    return r & MASK


# ---------------------------------------------------------------------------
# C extension: expand a 16-bit instruction (RV64C) to 32 bits
# ---------------------------------------------------------------------------
def _bits(v: int, hi: int, lo: int) -> int:
    return (v >> lo) & ((1 << (hi - lo + 1)) - 1)


def _i(imm, rs1, f3, rd, op):
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def _s(imm, rs2, rs1, f3, op):
    imm &= 0xFFF
    return ((imm >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((imm & 0x1F) << 7) | op


def _r(f7, rs2, rs1, f3, rd, op=0x33):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def _b(off, rs1, f3):
    off &= 0x1FFF
    return (_bits(off, 12, 12) << 31) | (_bits(off, 10, 5) << 25) | (rs1 << 15) | \
        (f3 << 12) | (_bits(off, 4, 1) << 8) | (_bits(off, 11, 11) << 7) | 0x63


def _j(off, rd):
    off &= 0x1FFFFF
    return (_bits(off, 20, 20) << 31) | (_bits(off, 10, 1) << 21) | (_bits(off, 11, 11) << 20) | \
        (_bits(off, 19, 12) << 12) | (rd << 7) | 0x6F


def rvc_expand(c: int, fpu: bool = False) -> int | None:
    """32-bit equivalent of RV64C instruction `c`, or None if illegal/reserved.
    fpu: with the double-precision loads and stores (illegal otherwise)."""
    q, f3 = c & 3, c >> 13
    rd = _bits(c, 11, 7)
    rs2 = _bits(c, 6, 2)
    rdp, rs1p, rs2p = 8 + _bits(c, 4, 2), 8 + _bits(c, 9, 7), 8 + _bits(c, 4, 2)
    imm6 = sext((_bits(c, 12, 12) << 5) | _bits(c, 6, 2), 6)
    shamt6 = (_bits(c, 12, 12) << 5) | _bits(c, 6, 2)
    lw_off = (_bits(c, 5, 5) << 6) | (_bits(c, 12, 10) << 3) | (_bits(c, 6, 6) << 2)
    ld_off = (_bits(c, 6, 5) << 6) | (_bits(c, 12, 10) << 3)
    if q == 0:
        if f3 == 0:                                   # c.addi4spn
            imm = (_bits(c, 10, 7) << 6) | (_bits(c, 12, 11) << 4) | \
                (_bits(c, 5, 5) << 3) | (_bits(c, 6, 6) << 2)
            return _i(imm, 2, 0, rdp, 0x13) if imm else None
        if f3 == 2:
            return _i(lw_off, rs1p, 2, rdp, 0x03)     # c.lw
        if f3 == 3:
            return _i(ld_off, rs1p, 3, rdp, 0x03)     # c.ld
        if f3 == 6:
            return _s(lw_off, rs2p, rs1p, 2, 0x23)    # c.sw
        if f3 == 7:
            return _s(ld_off, rs2p, rs1p, 3, 0x23)    # c.sd
        if f3 == 1 and fpu:
            return _i(ld_off, rs1p, 3, rdp, 0x07)     # c.fld
        if f3 == 5 and fpu:
            return _s(ld_off, rs2p, rs1p, 3, 0x27)    # c.fsd
        return None
    if q == 1:
        jimm = sext((_bits(c, 12, 12) << 11) | (_bits(c, 8, 8) << 10) | (_bits(c, 10, 9) << 8) |
                    (_bits(c, 6, 6) << 7) | (_bits(c, 7, 7) << 6) | (_bits(c, 2, 2) << 5) |
                    (_bits(c, 11, 11) << 4) | (_bits(c, 5, 3) << 1), 12)
        bimm = sext((_bits(c, 12, 12) << 8) | (_bits(c, 6, 5) << 6) | (_bits(c, 2, 2) << 5) |
                    (_bits(c, 11, 10) << 3) | (_bits(c, 4, 3) << 1), 9)
        if f3 == 0:
            return _i(imm6, rd, 0, rd, 0x13)          # c.addi (hint when rd=0)
        if f3 == 1:
            return _i(imm6, rd, 0, rd, 0x1B) if rd else None   # c.addiw
        if f3 == 2:
            return _i(imm6, 0, 0, rd, 0x13)           # c.li
        if f3 == 3:
            if rd == 2:                               # c.addi16sp
                imm = sext((_bits(c, 12, 12) << 9) | (_bits(c, 4, 3) << 7) | (_bits(c, 5, 5) << 6) |
                           (_bits(c, 2, 2) << 5) | (_bits(c, 6, 6) << 4), 10)
                return _i(imm, 2, 0, 2, 0x13) if imm else None
            if imm6 == 0:
                return None                           # c.lui nzimm=0: reserved
            return ((imm6 << 12) & 0xFFFF_F000) | (rd << 7) | 0x37
        if f3 == 4:
            sub = _bits(c, 11, 10)
            if sub in (0, 1):                         # c.srli / c.srai (6-bit shamt)
                return _i((sub << 10) | shamt6, rs1p, 5, rs1p, 0x13)
            if sub == 2:
                return _i(imm6, rs1p, 7, rs1p, 0x13)  # c.andi
            op = _bits(c, 6, 5)
            if _bits(c, 12, 12):                      # c.subw / c.addw
                if op > 1:
                    return None
                return _r(0x20 if op == 0 else 0, rs2p, rs1p, 0, rs1p, 0x3B)
            f7, f3r = [(0x20, 0), (0, 4), (0, 6), (0, 7)][op]
            return _r(f7, rs2p, rs1p, f3r, rs1p)      # c.sub / xor / or / and
        if f3 == 5:
            return _j(jimm, 0)                        # c.j
        return _b(bimm, rs1p, f3 - 6)                 # c.beqz / c.bnez
    if q == 2:
        if f3 == 0:
            return _i(shamt6, rd, 1, rd, 0x13)        # c.slli
        if f3 == 1 and fpu:
            imm = (_bits(c, 4, 2) << 6) | (_bits(c, 12, 12) << 5) | (_bits(c, 6, 5) << 3)
            return _i(imm, 2, 3, rd, 0x07)            # c.fldsp (f0 is a real register)
        if f3 == 2:
            if rd == 0:
                return None
            imm = (_bits(c, 3, 2) << 6) | (_bits(c, 12, 12) << 5) | (_bits(c, 6, 4) << 2)
            return _i(imm, 2, 2, rd, 0x03)            # c.lwsp
        if f3 == 3:
            if rd == 0:
                return None
            imm = (_bits(c, 4, 2) << 6) | (_bits(c, 12, 12) << 5) | (_bits(c, 6, 5) << 3)
            return _i(imm, 2, 3, rd, 0x03)            # c.ldsp
        if f3 == 4:
            if not _bits(c, 12, 12):
                if rs2 == 0:
                    return _i(0, rd, 0, 0, 0x67) if rd else None   # c.jr
                return _r(0, rs2, 0, 0, rd)           # c.mv
            if rs2 == 0:
                return 0x0010_0073 if rd == 0 else _i(0, rd, 0, 1, 0x67)  # c.ebreak / c.jalr
            return _r(0, rs2, rd, 0, rd)              # c.add
        if f3 == 6:
            imm = (_bits(c, 8, 7) << 6) | (_bits(c, 12, 9) << 2)
            return _s(imm, rs2, 2, 2, 0x23)           # c.swsp
        if f3 == 7:
            imm = (_bits(c, 9, 7) << 6) | (_bits(c, 12, 10) << 3)
            return _s(imm, rs2, 2, 3, 0x23)           # c.sdsp
        if f3 == 5 and fpu:
            imm = (_bits(c, 9, 7) << 6) | (_bits(c, 12, 10) << 3)
            return _s(imm, rs2, 2, 3, 0x27)           # c.fsdsp
        return None
    return None


# AMO funct5 -> f(old, value, bits) on unsigned `bits`-wide values
def _amo_min(o, v, bits):
    return o if sext(o, bits) < sext(v, bits) else v


def _amo_max(o, v, bits):
    return v if sext(o, bits) < sext(v, bits) else o


AMO_OPS = {
    0b00000: lambda o, v, n: o + v,                   # amoadd
    0b00001: lambda o, v, n: v,                       # amoswap
    0b00010: None,                                    # lr
    0b00011: None,                                    # sc
    0b00100: lambda o, v, n: o ^ v,
    0b01000: lambda o, v, n: o | v,
    0b01100: lambda o, v, n: o & v,
    0b10000: _amo_min,
    0b10100: _amo_max,
    0b11000: lambda o, v, n: min(o, v),
    0b11100: lambda o, v, n: max(o, v),
}


class RV64:
    def __init__(self, image: bytes, base: int = 0x8000_0000,
                 ram_bytes: int = 2 << 20, reset_pc: int = 0x8000_0000,
                 mtvec_reset: int = 0x8000_0000,
                 irq_schedule: list[tuple[int, int, int]] | None = None,
                 rtl_commits: list[list[int]] | None = None, fpu: bool = False):
        self.ram_mask = ram_bytes - 1
        nop = (0x0000_0013).to_bytes(4, "little")
        self.ram = bytearray(nop * (ram_bytes // 4))   # RAM powers up as NOPs
        # the hex file pads the image to whole doublewords with zeros
        image = image + bytes(-len(image) % 8)
        for i, byte in enumerate(image):
            self.ram[(base + i) & self.ram_mask] = byte
        self.x = [0] * 32
        self.pc = reset_pc
        self.signature: list[int] = []
        self.uart = Uart()
        self.plic = Plic(self.uart)
        self.tohost: int | None = None
        self.traps: list[tuple[int, int, int]] = []
        self.retired = 0
        # CSR state
        self.priv = PRV_M
        self.mstatus = 0                              # writable fields only
        self.medeleg = 0
        self.mideleg = 0
        self.mip_sw = 0                               # SSIP / STIP / SEIP
        self.mcounteren = 0
        self.scounteren = 0
        self.menvcfg = 0
        self.senvcfg = 0
        self.nc = False                               # last data translation: page not cached
        self.dma = [0, 0]                             # the copying device: from, to
        self.stvec = 0
        self.sepc = 0
        self.scause = 0
        self.stval = 0
        self.sscratch = 0
        self.satp = 0
        self.mtvec = mtvec_reset
        self.mepc = 0
        self.mcause = 0
        self.mtval = 0
        self.mscratch = 0
        self.mie = 0
        # F and D
        self.fpu = fpu
        self.f = [0] * 32                             # 64 bits each, singles NaN-boxed
        self.fflags = 0
        self.frm = 0
        self._ms_w = MSTATUS_W | (MS_FS if fpu else 0)
        self._ss_w = SSTATUS_W | (MS_FS if fpu else 0)
        self.mcycle = 0
        self.minstret = 0
        self.inhibit = 0
        # A extension: LR/SC reservation (address >> 2, or None)
        self.reservation: int | None = None
        # CLINT
        self.msip = 0
        self.mtimecmp = MASK
        # Interrupt replay: list of (cause, pc, minstret_lo)
        self.irq_schedule = list(irq_schedule or [])
        # Commit checking: the RTL's commit log (program_tb.log_commits),
        # compared entry by entry as the ISS retires each instruction
        self.rtl_commits = rtl_commits
        self.commit_idx = 0
        self.shared: list[tuple[int, int]] = []       # also written by another core
        self.shared_log: list[tuple] = []             # loads, stores, atomics there, and all fences
        self._wb: tuple[int, int] | None = None              # (rd, value) this step; f: rd + 32
        self._raised = 0                                     # FP flags raised this step
        self._st: tuple[int, int, int] | None = None         # (paddr, size, value)

    # ------------------------------------------------------------------ memory
    @staticmethod
    def _is_mmio(addr: int) -> bool:
        return (addr >> 28) == 0xF

    @staticmethod
    def _is_clint(addr: int) -> bool:
        return (addr >> 16) == (CLINT_BASE >> 16)

    def _clint_dword(self, off: int) -> int:
        return {0x0000: self.msip, 0x4000: self.mtimecmp, 0xBFF8: self.mcycle}.get(off, 0)

    @staticmethod
    def _is_cacheable(addr: int) -> bool:
        """Cacheable RAM: fetches, atomics and page-table walks are allowed only here."""
        return not addr >> PA_BITS and bool(addr >> 31) and (addr >> 28) != 0xF

    def translate(self, vaddr: int, access: str) -> int:
        """Virtual -> physical address. access: 'x', 'r' or 'w' (stores and
        AMOs). Sv39 when satp.MODE = 8 and the effective privilege (MPRV
        applies to data) is below M; otherwise an address beyond the
        physical address space is an access fault. A/D bits are never
        written: A = 0, or D = 0 on a write, is a page fault (Svade)."""
        self.nc = False
        priv = self.priv
        if access != "x" and self.mstatus & MS_MPRV:
            priv = (self.mstatus >> MS_MPP_SHIFT) & 3
        if (self.satp >> 60) != 8 or priv == PRV_M:
            if vaddr >> PA_BITS:
                raise Trap(ACCESS_CAUSE[access], vaddr)
            return vaddr
        page_fault = Trap(PAGE_CAUSE[access], vaddr)
        if sext(vaddr, 39) & MASK != vaddr:
            raise page_fault
        a = (self.satp & SATP_PPN) << 12
        for level in (2, 1, 0):
            pte_addr = a + ((vaddr >> (12 + 9 * level)) & 0x1FF) * 8
            if not self._is_cacheable(pte_addr):
                raise Trap(ACCESS_CAUSE[access], vaddr)
            pte = self.pload(pte_addr, 8)
            v, rr, ww, xx, uu = (pte & 1, pte >> 1 & 1, pte >> 2 & 1, pte >> 3 & 1, pte >> 4 & 1)
            aa, dd = pte >> 6 & 1, pte >> 7 & 1
            ppn = (pte >> 10) & SATP_PPN
            mtype = pte >> 61 & 3                     # Svpbmt: 0 as is, 1 NC, 2 IO
            if pte >> 54 & ~0x180 or not v or (ww and not rr):
                raise page_fault
            if mtype and (mtype == 3 or not self.menvcfg >> 62 & 1 or not (rr or xx)):
                raise page_fault
            if not (rr or xx):                        # pointer to the next level
                if dd or aa or uu:
                    raise page_fault
                a = ppn << 12
                continue
            if uu:
                if priv == PRV_S and (access == "x" or not self.mstatus & MS_SUM):
                    raise page_fault
            elif priv == PRV_U:
                raise page_fault
            ok = {"x": xx, "r": rr or (xx and self.mstatus & MS_MXR), "w": ww}[access]
            if not ok or not aa or (access == "w" and not dd):
                raise page_fault
            span = 9 * level
            if ppn & ((1 << span) - 1):               # misaligned superpage
                raise page_fault
            pa = (ppn << 12) | (vaddr & ((1 << (12 + span)) - 1))
            if pa >> PA_BITS:
                raise Trap(ACCESS_CAUSE[access], vaddr)
            self.nc = mtype != 0
            return pa
        raise page_fault

    def pload(self, addr: int, size: int) -> int:
        """Physical load, zero-extended."""
        if self._is_mmio(addr):
            if addr >> 26 == PLIC >> 26:
                return self.plic.read(addr & 0x3FF_FFFF)         # (32-bit accesses only)
            return self.uart.read(addr >> 3 & 7) if addr >> 6 == UART >> 6 and not addr & 7 else 0
        if self._is_clint(addr):
            dw = self._clint_dword(addr & 0xFFF8)
            return (dw >> ((addr & 7) * 8)) & ((1 << (size * 8)) - 1)
        a = addr & self.ram_mask
        return int.from_bytes(self.ram[a:a + size], "little")

    def pstore(self, addr: int, size: int, value: int) -> None:
        value &= (1 << (size * 8)) - 1
        if self._is_clint(addr):
            off = addr & 0xFFF8
            shift = (addr & 7) * 8
            mask = ((1 << (size * 8)) - 1) << shift
            dw = (self._clint_dword(off) & ~mask) | (value << shift)
            if off == 0x0000:
                if shift == 0:
                    self.msip = dw & 1
            elif off == 0x4000:
                self.mtimecmp = dw & MASK
            return
        if self._is_mmio(addr):
            if addr == TOHOST:
                self.tohost = value & MASK32
            elif addr == SIGOUT:
                self.signature.append(value & MASK32)
            elif addr >> 26 == PLIC >> 26:
                self.plic.write(addr & 0x3FF_FFFF, value & MASK32)
            elif addr >> 6 == UART >> 6 and not addr & 7:
                self.uart.write(addr >> 3 & 7, value & 0xFF)
            elif addr in (DMA, DMA + 8):
                self.dma[addr >> 3 & 1] = value & MASK32
            elif addr == DMA + 16:                    # done at once: programs wait before they look
                src, dst = (x & self.ram_mask for x in self.dma)
                for i in range(0, 8 * (value & 0xFFFF), 8):
                    self.ram[dst + i:dst + i + 8] = self.ram[src + i:src + i + 8]
            return
        a = addr & self.ram_mask
        self.ram[a:a + size] = value.to_bytes(size, "little")

    def _seen(self, pa: int, size: int) -> int | None:
        """Memory that another core writes too (`shared`): what the RTL says it has read. peer.check_order looks
        at it afterwards, everything that is computed from it is checked here as always."""
        if not any(lo <= pa < hi for lo, hi in self.shared):
            return None
        c = self._rtl_entry()
        return None if c is None else c[3] & (1 << 8 * size) - 1

    def load(self, vaddr: int, size: int, signed: bool) -> int:
        pa = self.translate(vaddr, "r")
        v = self._seen(pa, size)
        if v is None:
            v = self.pload(pa, size)
        else:
            self.shared_log.append(("load", pa, size, v))
        return sext(v, size * 8) & MASK if signed else v

    def store(self, vaddr: int, size: int, value: int) -> None:
        """A STORE instruction's access (AMO / SC do the same themselves)."""
        self._st = (self.translate(vaddr, "w"), size, value)
        if any(lo <= self._st[0] < hi for lo, hi in self.shared):
            self.shared_log.append(("store", *self._st))
        elif self.shared and not self._is_cacheable(self._st[0]):
            self.shared_log.append(("device write", self._st[0]))
        self.pstore(self._st[0], size, value)

    def fetch16(self, vaddr: int) -> int:
        """One parcel. Only from RAM: anywhere else, also behind a valid translation,
        is an access fault."""
        pa = self.translate(vaddr, "x")
        if not self._is_cacheable(pa):
            raise Trap(CAUSE_FETCH_ACCESS, vaddr)
        return self.pload(pa, 2)

    # -------------------------------------------------------------------- CSRs
    @staticmethod
    def csr_exists(a: int) -> bool:
        fixed = {0x301, 0xF11, 0xF12, 0xF13, 0xF14, 0xF15, 0x300, 0x305,
                 0x341, 0x342, 0x343, 0x340, 0x304, 0x344, 0x320,
                 0xB00, 0xB02, 0xC00, 0xC01, 0xC02,
                 0x302, 0x303, 0x306, 0x30A,                       # medeleg..menvcfg
                 0x100, 0x104, 0x105, 0x106, 0x10A, 0x140, 0x141, 0x142, 0x143, 0x144,
                 0x180}
        return (a in fixed or 0xB03 <= a <= 0xB1F or 0x323 <= a <= 0x33F
                or 0xC03 <= a <= 0xC1F or 0x3B0 <= a <= 0x3EF
                or (0x3A0 <= a <= 0x3AF and not a & 1))

    def csr_allowed(self, a: int, write: bool) -> bool:
        """Privilege checks for a CSR access (existence checked separately)."""
        if self.priv < (a >> 8) & 3 or (write and (a >> 10) == 3):
            return False
        if a == 0x180 and self.priv == PRV_S and self.mstatus & MS_TVM:
            return False
        if a in FP_CSRS and not self.mstatus & MS_FS:
            return False
        if 0xC00 <= a <= 0xC1F and self.priv < PRV_M:
            bit = 1 << (a - 0xC00)
            if not self.mcounteren & bit or (self.priv == PRV_U and not self.scounteren & bit):
                return False
        return True

    def _mip(self) -> int:
        # MSIP exact. MTIP depends on real time, which the ISS lacks: it is
        # modelled as pending only for mtimecmp = 0 (always due) and as
        # clear otherwise, so tests read mip only when that is certain
        # (e.g. right after re-arming the timer). MEIP: only the PLIC's part.
        mtip = int(self.mtimecmp == 0)
        return (self.msip << 3) | (mtip << 7) | self.mip_sw | self.plic.irq(0) << 11 | self.plic.irq(1) << 9

    def csr_read(self, a: int) -> int:
        if a == 0x301:
            return MISA | (MISA_FD if self.fpu else 0)
        if a == 0x300:
            return self.mstatus | MS_XL | self._sd()
        if a == 0x100:
            return (self.mstatus & self._ss_w) | (2 << 32) | self._sd()
        if a == 0x302:
            return self.medeleg
        if a == 0x303:
            return self.mideleg
        if a == 0x306:
            return self.mcounteren
        if a == 0x106:
            return self.scounteren
        if a == 0x30A:
            return self.menvcfg
        if a == 0x10A:
            return self.senvcfg
        if a == 0x104:
            return self.mie & self.mideleg
        if a == 0x144:
            return self._mip() & self.mideleg
        if a == 0x105:
            return self.stvec
        if a == 0x140:
            return self.sscratch
        if a == 0x141:
            return self.sepc
        if a == 0x142:
            return self.scause
        if a == 0x143:
            return self.stval
        if a == 0x180:
            return self.satp
        if a == 0x305:
            return self.mtvec
        if a == 0x341:
            return self.mepc
        if a == 0x342:
            return self.mcause
        if a == 0x343:
            return self.mtval
        if a == 0x340:
            return self.mscratch
        if a == 0x304:
            return self.mie
        if a == 0x344:
            return self._mip()
        if a == 0x320:
            return self.inhibit
        if a in (0xB00, 0xC00, 0xC01):       # time ~ mtime ~ cycles here
            return self.mcycle
        if a in (0xB02, 0xC02):
            return self.minstret
        if a == 0x001:
            return self.fflags
        if a == 0x002:
            return self.frm
        if a == 0x003:
            return self.frm << 5 | self.fflags
        return 0

    def _sd(self) -> int:
        return MS_SD if self.mstatus & MS_FS == MS_FS else 0

    def csr_write(self, a: int, v: int) -> None:
        v &= MASK
        if a == 0x300:
            if (v >> MS_MPP_SHIFT) & 3 == 2:          # reserved: becomes U
                v &= ~MS_MPP
            self.mstatus = v & self._ms_w
        elif a == 0x100:
            self.mstatus = (self.mstatus & ~self._ss_w) | (v & self._ss_w)
        elif a == 0x302:
            self.medeleg = v & MEDELEG_W
        elif a == 0x303:
            self.mideleg = v & MIDELEG_W
        elif a == 0x306:
            self.mcounteren = v & MASK32
        elif a == 0x106:
            self.scounteren = v & MASK32
        elif a in (0x30A, 0x10A):                     # FIOM, CBIE (2 is reserved: 0), CBCFE; PBMTE
            v &= 0x71 | (1 << 62 if a == 0x30A else 0)
            v = v & ~0x30 if v >> 4 & 3 == 2 else v
            if a == 0x30A:
                self.menvcfg = v
            else:
                self.senvcfg = v
        elif a == 0x344:
            self.mip_sw = v & MIP_SW
        elif a == 0x104:
            self.mie = (self.mie & ~self.mideleg) | (v & self.mideleg)
        elif a == 0x144:
            m = self.mideleg & 0x2
            self.mip_sw = (self.mip_sw & ~m) | (v & m)
        elif a == 0x105:
            self.stvec = v & ~3
        elif a == 0x140:
            self.sscratch = v
        elif a == 0x141:
            self.sepc = v & ~1
        elif a == 0x142:
            self.scause = v
        elif a == 0x143:
            self.stval = v
        elif a == 0x180:
            if v >> 60 in (0, 8):                     # other modes: write ignored
                self.satp = (v & (0xF << 60)) | (v & SATP_PPN)
        elif a == 0x305:
            self.mtvec = v & ~3
        elif a == 0x341:
            self.mepc = v & ~1
        elif a == 0x342:
            self.mcause = v
        elif a == 0x343:
            self.mtval = v
        elif a == 0x340:
            self.mscratch = v
        elif a == 0x304:
            self.mie = v & MIE_W
        elif a == 0x320:
            self.inhibit = v & 0b111101
        elif a == 0xB00:
            self.mcycle = v
        elif a == 0xB02:
            self.minstret = v
        elif a in FP_CSRS:
            if a != 0x002:
                self.fflags = v & 0x1F
            if a != 0x001:
                self.frm = (v >> 5 if a == 0x003 else v) & 7
            self.mstatus |= MS_FS

    # --------------------------------------------------------------- execution
    def _delegated(self, cause: int) -> bool:
        deleg = self.mideleg if cause & INT_BIT else self.medeleg
        return self.priv <= PRV_S and bool((deleg >> (cause & 0x3F)) & 1)

    def _enter_trap(self, pc: int, cause: int, tval: int) -> None:
        self.traps.append((pc, cause, tval))
        ms = self.mstatus
        if self._delegated(cause):
            self.sepc, self.scause, self.stval = pc, cause, tval
            ms = (ms & ~(MS_SPP | MS_SPIE | MS_SIE)) | (MS_SPP if self.priv else 0) | \
                 (MS_SPIE if ms & MS_SIE else 0)
            self.priv = PRV_S
            self.pc = self.stvec
        else:
            self.mepc, self.mcause, self.mtval = pc, cause, tval
            ms = (ms & ~(MS_MPP | MS_MPIE | MS_MIE)) | (self.priv << MS_MPP_SHIFT) | \
                 (MS_MPIE if ms & MS_MIE else 0)
            self.priv = PRV_M
            self.pc = self.mtvec
        self.mstatus = ms

    def _irq_enabled(self, cause: int) -> bool:
        """Would this interrupt be taken now (pending aside)?"""
        code = cause & 0x3F
        if not (self.mie >> code) & 1:
            return False
        if (self.mideleg >> code) & 1:
            return self.priv < PRV_S or (self.priv == PRV_S and bool(self.mstatus & MS_SIE))
        return self.priv < PRV_M or bool(self.mstatus & MS_MIE)

    def _take_scheduled_irq(self) -> bool:
        if not self.irq_schedule:
            return False
        cause, pc, instret = self.irq_schedule[0]
        if (self.minstret & MASK32) != instret:
            if ((self.minstret - instret) & MASK32) < (1 << 31):     # already past it
                raise Divergence(f"interrupt {cause:#x} at pc={pc:#x} instret={instret} "
                                 f"never matched (ISS pc={self.pc:#x} instret={self.minstret})")
            return False
        if self.pc != pc:
            return False                # same instret, earlier instruction (e.g. a trap)
        code = cause & 0x3F
        if not self._irq_enabled(cause):
            raise Divergence(f"RTL took interrupt {cause:#x} at pc={pc:#x} while it was disabled")
        if code == 3 and not self.msip:
            raise Divergence(f"software interrupt at pc={pc:#x} but msip=0")
        if code in (1, 5, 9) and not (self._mip() >> code) & 1:
            raise Divergence(f"supervisor interrupt {code} at pc={pc:#x} but its mip bit is 0")
        self.irq_schedule.pop(0)
        self._enter_trap(pc, cause, 0)
        return True

    def step(self) -> None:
        if self._take_scheduled_irq():
            if not self.inhibit & 1:
                self.mcycle = (self.mcycle + 1) & MASK
            return
        pc = self.pc
        inhibit = self.inhibit      # a write to mcountinhibit applies from the next instruction
        counters_written = set()
        self._wb = None
        self._st = None
        self._raised = 0
        raw = 0
        try:
            low = self.fetch16(pc)
            if low & 3 != 3:                          # 16-bit (C) instruction
                inst = rvc_expand(low, self.fpu)
                if inst is None:
                    raise Trap(CAUSE_ILLEGAL_INST, low)
                raw = low
                counters_written = self._execute(inst, 2, low)
            else:
                inst = low | (self.fetch16((pc + 2) & MASK) << 16)
                raw = inst
                counters_written = self._execute(inst, 4, inst)
            retired = True
        except Trap as t:
            self._enter_trap(pc, t.cause, t.tval)
            retired = False
        if not inhibit & 1 and "cycle" not in counters_written:
            self.mcycle = (self.mcycle + 1) & MASK
        if retired:
            self.retired += 1
            if self.rtl_commits is not None:
                self._check_commit(pc, raw)
        if retired and not inhibit & 4 and "instret" not in counters_written:
            self.minstret = (self.minstret + 1) & MASK

    # CSRs whose values the ISS can't know exactly (cycle-dependent, or fed by
    # pins it doesn't model): with a commit log, their reads take the RTL's
    # value, so everything computed from them is still checked exactly.
    @staticmethod
    def _unmodelled_csr(a: int) -> bool:
        return (a in (0xB00, 0xC00, 0xC01, 0x344, 0x144)
                or 0xB03 <= a <= 0xB1F or 0xC03 <= a <= 0xC1F)

    def _rtl_entry(self) -> list[int] | None:
        if self.rtl_commits is None or self.commit_idx >= len(self.rtl_commits):
            return None
        return self.rtl_commits[self.commit_idx]

    def _check_commit(self, pc: int, raw: int) -> None:
        rtl = self._rtl_entry()
        rd, val = self._wb if self._wb else (-1, 0)
        if self._st:
            pa, size, v = self._st
            sh = pa & 7
            st = (pa & ~7, ((1 << size) - 1) << sh, (v & ((1 << (8 * size)) - 1)) << (8 * sh))
        else:
            st = (-1, 0, 0)
        ok = rtl is not None and rtl[0] == pc and (rtl[1] == 0 or rtl[1] == raw) and \
            rtl[2] == rd and (rd < 0 or rtl[3] == val) and rtl[4] == st[0]
        if ok and self.fpu:                           # (an entry without flags: a log without FP)
            ok = len(rtl) > 7 and rtl[7] == self._raised
        if ok and st[0] >= 0:
            mask = int.from_bytes(bytes(0xFF if (st[1] >> i) & 1 else 0 for i in range(8)),
                                  "little")
            ok = rtl[5] == st[1] and (rtl[6] & mask) == st[2]
        if not ok:
            def fmt(e):
                if e is None:
                    return "nothing (RTL retired fewer instructions)"
                out = f"pc={e[0]:#x} " + (f"inst={e[1]:#010x}" if e[1] else "(lane 1)")
                if e[2] >= 0:
                    out += f" {'xf'[e[2] >> 5]}{e[2] & 31}={e[3]:#x}"
                if len(e) > 7 and e[7]:
                    out += f" fflags|={e[7]:#04x}"
                if e[4] >= 0:
                    out += f" store [{e[4]:#x}] be={e[5]:#04x} data={e[6]:#x}"
                return out
            mine = [pc, raw, rd, val, st[0], st[1], st[2], self._raised]
            lo = max(0, self.commit_idx - 4)
            ctx = "\n".join(f"      #{i} {fmt(self.rtl_commits[i])}"
                            for i in range(lo, self.commit_idx))
            raise Divergence(f"commit #{self.commit_idx} differs\n  ISS {fmt(mine)}\n"
                             f"  RTL {fmt(rtl)}\n  previous RTL commits:\n{ctx}")
        self.commit_idx += 1

    def _execute(self, inst: int, length: int, raw: int) -> set[str]:
        opcode = inst & 0x7F
        rd = (inst >> 7) & 0x1F
        f3 = (inst >> 12) & 0x7
        rs1 = (inst >> 15) & 0x1F
        rs2 = (inst >> 20) & 0x1F
        f7 = inst >> 25
        f6 = inst >> 26
        a = self.x[rs1]
        b = self.x[rs2]
        imm_i = sext(inst >> 20, 12) & MASK
        imm_s = sext(((inst >> 25) << 5) | ((inst >> 7) & 0x1F), 12)
        imm_b = sext((((inst >> 31) & 1) << 12) | (((inst >> 7) & 1) << 11) |
                     (((inst >> 25) & 0x3F) << 5) | (((inst >> 8) & 0xF) << 1), 13)
        imm_u = sext(inst & 0xFFFF_F000, 32) & MASK
        imm_j = sext((((inst >> 31) & 1) << 20) | (((inst >> 12) & 0xFF) << 12) |
                     (((inst >> 20) & 1) << 11) | (((inst >> 21) & 0x3FF) << 1), 21)

        pc = self.pc
        link = (pc + length) & MASK
        next_pc = link
        result = None
        written: set[str] = set()

        def illegal():
            raise Trap(CAUSE_ILLEGAL_INST, raw)

        if opcode == 0b0110111:                       # LUI
            result = imm_u
        elif opcode == 0b0010111:                     # AUIPC
            result = pc + imm_u
        elif opcode == 0b1101111:                     # JAL
            next_pc = (pc + imm_j) & MASK
            result = link
        elif opcode == 0b1100111:                     # JALR
            if f3 != 0:
                illegal()
            next_pc = (a + imm_i) & MASK & ~1
            result = link
        elif opcode == 0b1100011:                     # BRANCH
            sa, sb = s64(a), s64(b)
            taken = {0: a == b, 1: a != b, 4: sa < sb, 5: sa >= sb,
                     6: a < b, 7: a >= b}.get(f3)
            if taken is None:
                illegal()
            if taken:
                next_pc = (pc + imm_b) & MASK
        elif opcode == 0b0000011:                     # LOAD
            spec = {0: (1, True), 1: (2, True), 2: (4, True), 3: (8, False),
                    4: (1, False), 5: (2, False), 6: (4, False)}.get(f3)
            if spec is None:
                illegal()
            addr = (a + imm_i) & MASK
            if addr % spec[0]:
                raise Trap(CAUSE_MISALIGNED_LOAD, addr)
            result = self.load(addr, *spec)
        elif opcode == 0b0100011:                     # STORE
            if f3 > 3:
                illegal()
            addr = (a + imm_s) & MASK
            if addr % (1 << f3):
                raise Trap(CAUSE_MISALIGNED_STORE, addr)
            self.store(addr, 1 << f3, b)
        elif opcode == 0b0010011:                     # OP-IMM
            shamt = (inst >> 20) & 0x3F
            bop = b_decode(opcode, inst)
            if bop is not None:
                result = bitmanip(bop, a, shamt if bop in ("rori", "bclri", "bexti",
                                                           "binvi", "bseti") else 0)
            elif f3 == 0:
                result = a + imm_i
            elif f3 == 1:
                if f6 != 0:
                    illegal()
                result = a << shamt
            elif f3 == 2:
                result = int(s64(a) < s64(imm_i))
            elif f3 == 3:
                result = int(a < imm_i)
            elif f3 == 4:
                result = a ^ imm_i
            elif f3 == 5:
                if f6 == 0:
                    result = a >> shamt
                elif f6 == 0b010000:
                    result = s64(a) >> shamt
                else:
                    illegal()
            elif f3 == 6:
                result = a | imm_i
            else:
                result = a & imm_i
        elif opcode == 0b0011011:                     # OP-IMM-32
            shamt = (inst >> 20) & 0x3F
            bop = b_decode(opcode, inst)
            if bop is not None:
                result = bitmanip(bop, a, shamt)
            elif f3 == 0:
                result = w(a + imm_i)
            elif f3 == 1 and f7 == 0:
                result = w(a << (shamt & 31))
            elif f3 == 5 and f7 == 0:
                result = w((a & MASK32) >> (shamt & 31))
            elif f3 == 5 and f7 == 0b0100000:
                result = w(sext(a, 32) >> (shamt & 31))
            else:
                illegal()
        elif opcode == 0b0110011:                     # OP
            bop = b_decode(opcode, inst)
            if bop is not None:
                result = bitmanip(bop, a, b)
            elif f7 == 0b0000001:
                result = self._muldiv(f3, a, b)
            elif f7 == 0:
                sh = b & 0x3F
                result = [a + b, a << sh, int(s64(a) < s64(b)), int(a < b),
                          a ^ b, a >> sh, a | b, a & b][f3]
            elif f7 == 0b0100000 and f3 == 0:
                result = a - b
            elif f7 == 0b0100000 and f3 == 5:
                result = s64(a) >> (b & 0x3F)
            else:
                illegal()
        elif opcode == 0b0111011:                     # OP-32
            bop = b_decode(opcode, inst)
            if bop is not None:
                result = bitmanip(bop, a, b)
            elif f7 == 0b0000001:
                if f3 not in (0, 4, 5, 6, 7):
                    illegal()
                result = self._muldivw(f3, a, b)
            elif f7 == 0 and f3 == 0:
                result = w(a + b)
            elif f7 == 0 and f3 == 1:
                result = w(a << (b & 31))
            elif f7 == 0 and f3 == 5:
                result = w((a & MASK32) >> (b & 31))
            elif f7 == 0b0100000 and f3 == 0:
                result = w(a - b)
            elif f7 == 0b0100000 and f3 == 5:
                result = w(sext(a, 32) >> (b & 31))
            else:
                illegal()
        elif opcode == 0b0101111:                     # AMO (A extension)
            f5 = inst >> 27
            if f3 not in (2, 3) or f5 not in AMO_OPS or (f5 == 0b00010 and rs2):
                illegal()
            size = 4 if f3 == 2 else 8
            bits = size * 8
            is_lr = f5 == 0b00010
            addr = a
            if addr % size:
                raise Trap(CAUSE_MISALIGNED_LOAD if is_lr else CAUSE_MISALIGNED_STORE, addr)
            # LR translates as a load, SC and AMOs as stores (SC always,
            # even when it is going to fail)
            pa = self.translate(addr, "r" if is_lr else "w")
            # atomics are supported in cacheable RAM only
            if not self._is_cacheable(pa) or self.nc:
                raise Trap(CAUSE_LOAD_ACCESS if is_lr else CAUSE_STORE_ACCESS, addr)
            old = self._seen(pa, size) if f5 != 0b00011 else None
            other = old is not None or any(lo <= pa < hi for lo, hi in self.shared)
            if old is None:
                old = self.pload(pa, size)
            val = b & ((1 << bits) - 1)
            if is_lr:
                self.reservation = pa >> 2
                result = sext(old, bits)
            elif f5 == 0b00011:                       # SC
                ok = self.reservation == pa >> 2
                if other:                                 # the other core may have ended it
                    ok = ok and self._rtl_entry()[3] == 0
                self.reservation = None
                if ok:
                    self.pstore(pa, size, val)
                    self._st = (pa, size, val)
                result = 0 if ok else 1
            else:
                new = AMO_OPS[f5](old, val, bits)
                self.pstore(pa, size, new)
                self._st = (pa, size, new)
                result = sext(old, bits)
            if other:
                self.shared_log.append(("lr" if is_lr else "sc fails" if f5 == 0b00011 and not ok else "sc" if f5 == 0b00011 else "amo", pa, size, old,
                                        self._st[2] if self._st else None, inst >> 25 & 3))
        elif opcode == 0b0001111:                     # FENCE / FENCE.I / CBO (Zicbom)
            if f3 not in (0, 1, 2) or f3 == 2 and (rd or inst >> 20 > 2):
                illegal()
            if f3 == 0 and self.shared:
                self.shared_log.append(("fence", inst >> 20))
            if f3 == 2:
                # INVAL has a two-bit enable (CBIE), CLEAN and FLUSH share one (CBCFE)
                field = 0x40 if inst >> 20 else 0x30
                if self.priv < PRV_M and not self.menvcfg & field or \
                        self.priv == PRV_U and not self.senvcfg & field:
                    illegal()
                # It needs what a load needs, but reports a store's faults. Memory is
                # always up to date here, so there is nothing to do: programs must not
                # INVAL a line that they have written to
                try:
                    pa = self.translate(a, "r")
                except Trap as t:
                    raise Trap({CAUSE_LOAD_PAGE: CAUSE_STORE_PAGE,
                                CAUSE_LOAD_ACCESS: CAUSE_STORE_ACCESS}[t.cause], a) from None
                if not self._is_cacheable(pa):
                    raise Trap(CAUSE_STORE_ACCESS, a)
        elif opcode == 0b1110011:                     # SYSTEM
            if f3 == 0:
                ms = self.mstatus
                if inst == 0x0000_0073:
                    raise Trap({PRV_U: CAUSE_ECALL_U, PRV_S: CAUSE_ECALL_S,
                                PRV_M: CAUSE_ECALL_M}[self.priv], 0)
                if inst == 0x0010_0073:
                    raise Trap(CAUSE_BREAKPOINT, pc)
                if inst == 0x3020_0073:              # MRET
                    if self.priv != PRV_M:
                        illegal()
                    next_pc = self.mepc
                    new = (ms >> MS_MPP_SHIFT) & 3
                    ms = (ms & ~(MS_MIE | MS_MPP)) | MS_MPIE | (MS_MIE if ms & MS_MPIE else 0)
                    if new != PRV_M:
                        ms &= ~MS_MPRV
                    self.priv = new
                elif inst == 0x1020_0073:            # SRET
                    if self.priv == PRV_U or (self.priv == PRV_S and ms & MS_TSR):
                        illegal()
                    next_pc = self.sepc
                    self.priv = PRV_S if ms & MS_SPP else PRV_U
                    ms = (ms & ~(MS_SIE | MS_SPP | MS_MPRV)) | MS_SPIE | \
                         (MS_SIE if ms & MS_SPIE else 0)
                elif inst == 0x1050_0073:            # WFI = NOP (where allowed)
                    if self.priv == PRV_U or (self.priv == PRV_S and ms & MS_TW):
                        illegal()
                elif inst & 0xFE00_7FFF == 0x1200_0073:   # SFENCE.VMA (no TLB here)
                    if self.priv == PRV_U or (self.priv == PRV_S and ms & MS_TVM):
                        illegal()
                else:
                    illegal()
                self.mstatus = ms
            elif f3 == 4:
                illegal()
            else:
                addr = inst >> 20
                src = rs1 if f3 & 4 else a
                write = (f3 & 3) == 1 or rs1 != 0
                exists = self.csr_exists(addr) or (self.fpu and addr in FP_CSRS)
                if not exists or not self.csr_allowed(addr, write):
                    illegal()
                old = self.csr_read(addr)
                rtl = self._rtl_entry()
                if self._unmodelled_csr(addr) and rd != 0 and rtl is not None \
                        and rtl[0] == pc and rtl[2] == rd:
                    old = rtl[3]                      # take the RTL's value
                if write:
                    if addr == 0x344:                 # (the SEIP pin isn't written back)
                        old = old & ~(1 << 9) | self.mip_sw & 1 << 9
                    new = {1: src, 2: old | src, 3: old & ~src}[f3 & 3]
                    self.csr_write(addr, new)
                    if addr == 0xB00:
                        written.add("cycle")
                    if addr == 0xB02:
                        written.add("instret")
                result = old
        elif self.fpu and opcode in (0x07, 0x27, 0x43, 0x47, 0x4B, 0x4F, 0x53):
            result = self._execute_fp(inst, raw)
        else:
            illegal()

        if result is not None and rd != 0:
            self._wb = (rd, result & MASK)
            self.x[rd] = result & MASK
        self.pc = next_pc
        return written

    # ---------------------------------------------------------- floating point
    def _unbox(self, f: sf.Format, r: int) -> int:
        """Operand f[r] in format f: a single that isn't NaN-boxed reads as
        the canonical NaN."""
        v = self.f[r]
        if f is sf.F64:
            return v
        return v & MASK32 if v >= FP_BOX else sf.F32.nan

    def _set_f(self, rd: int, v: int) -> None:
        self.f[rd] = v
        self._wb = (32 + rd, v)
        self.mstatus |= MS_FS

    def _execute_fp(self, inst: int, raw: int) -> int | None:
        """The F and D instructions. Writes f[rd] itself; returns the value
        for x[rd] if the instruction has one."""
        opcode = inst & 0x7F
        rd, f3, rs1, rs2 = (inst >> 7) & 0x1F, (inst >> 12) & 7, (inst >> 15) & 0x1F, (inst >> 20) & 0x1F
        illegal = Trap(CAUSE_ILLEGAL_INST, raw)
        if not self.mstatus & MS_FS:
            raise illegal

        if opcode in (0x07, 0x27):                    # FLW / FLD, FSW / FSD
            if f3 not in (2, 3):
                raise illegal
            size = 1 << f3
            imm = inst >> 20 if opcode == 0x07 else (inst >> 25) << 5 | rd
            addr = (self.x[rs1] + sext(imm, 12)) & MASK
            if addr % size:
                raise Trap(CAUSE_MISALIGNED_LOAD if opcode == 0x07 else CAUSE_MISALIGNED_STORE, addr)
            if opcode == 0x07:
                v = self.load(addr, size, False)
                self._set_f(rd, v if size == 8 else FP_BOX | v)
            else:                                     # the raw low bits, boxed or not
                self.store(addr, size, self.f[rs2] & ((1 << 8 * size) - 1))
            return None

        fmt = {0: sf.F32, 1: sf.F64}.get((inst >> 25) & 3)
        if fmt is None:
            raise illegal
        op = inst >> 27

        def rounding() -> int:
            rm = self.frm if f3 == 7 else f3
            if rm > sf.RMM:
                raise illegal
            return rm

        flags = 0
        xres = None                                   # result for x[rd] ...
        fres = None                                   # ... or for f[rd]
        a, b = self._unbox(fmt, rs1), self._unbox(fmt, rs2)
        if opcode != 0x53:                            # fused multiply-add, rs3 = op
            c = self._unbox(fmt, op)
            if opcode in (0x4B, 0x4F):                # FNMSUB, FNMADD: negated product
                a ^= fmt.sign
            if opcode in (0x47, 0x4F):                # FMSUB, FNMADD: minus rs3
                c ^= fmt.sign
            fres, flags = sf.fma(fmt, a, b, c, rounding())
        elif op < 4:
            fres, flags = (sf.add, sf.sub, sf.mul, sf.div)[op](fmt, a, b, rounding())
        elif op == 0x0B and rs2 == 0:
            fres, flags = sf.sqrt(fmt, a, rounding())
        elif op == 0x04 and f3 < 3:
            fres = (sf.sgnj, sf.sgnjn, sf.sgnjx)[f3](fmt, a, b)
        elif op == 0x05 and f3 < 2:
            fres, flags = (sf.fmin, sf.fmax)[f3](fmt, a, b)
        elif op == 0x14 and f3 < 3:
            xres, flags = (sf.le, sf.lt, sf.eq)[f3](fmt, a, b)
        elif op == 0x08 and rs2 == (1 if fmt is sf.F32 else 0):       # FCVT.S.D, FCVT.D.S
            src = sf.F64 if fmt is sf.F32 else sf.F32
            fres, flags = sf.convert(src, fmt, self._unbox(src, rs1), rounding())
        elif op == 0x18 and rs2 < 4:                  # FCVT.{W,WU,L,LU}.fmt
            bits = 64 if rs2 & 2 else 32
            xres, flags = sf.to_int(fmt, a, rounding(), bits, not rs2 & 1)
            xres = sext(xres, bits)                   # WU too
        elif op == 0x1A and rs2 < 4:                  # FCVT.fmt.{W,WU,L,LU}
            fres, flags = sf.from_int(fmt, self.x[rs1], rounding(), 64 if rs2 & 2 else 32, not rs2 & 1)
        elif op == 0x1C and rs2 == 0 and f3 == 0:     # FMV.X.W / FMV.X.D: the raw bits
            xres = sext(self.f[rs1], fmt.bits)
        elif op == 0x1C and rs2 == 0 and f3 == 1:
            xres = sf.classify(fmt, a)
        elif op == 0x1E and rs2 == 0 and f3 == 0:     # FMV.W.X / FMV.D.X
            fres = self.x[rs1] & fmt.mask
        else:
            raise illegal

        if flags:
            self._raised = flags
            self.fflags |= flags
            self.mstatus |= MS_FS
        if fres is not None:
            self._set_f(rd, fres if fmt is sf.F64 else FP_BOX | fres)
        return xres

    @staticmethod
    def _div(f3: int, a: int, b: int, bits: int) -> int:
        """DIV/DIVU/REM/REMU on `bits`-wide operands (a, b unsigned views)."""
        m = (1 << bits) - 1
        a &= m
        b &= m
        sa, sb = sext(a, bits), sext(b, bits)
        if f3 == 4:                                   # DIV
            if b == 0:
                return m
            if sa == -(1 << (bits - 1)) and sb == -1:
                return a
            q = abs(sa) // abs(sb)
            return (-q if (sa < 0) != (sb < 0) else q) & m
        if f3 == 5:                                   # DIVU
            return m if b == 0 else a // b
        if f3 == 6:                                   # REM
            if b == 0:
                return a
            if sa == -(1 << (bits - 1)) and sb == -1:
                return 0
            r = abs(sa) % abs(sb)
            return (-r if sa < 0 else r) & m
        return a if b == 0 else a % b                 # REMU

    @classmethod
    def _muldiv(cls, f3: int, a: int, b: int) -> int:
        sa, sb = s64(a), s64(b)
        if f3 == 0:
            return (a * b) & MASK
        if f3 == 1:
            return ((sa * sb) >> 64) & MASK
        if f3 == 2:
            return ((sa * b) >> 64) & MASK
        if f3 == 3:
            return ((a * b) >> 64) & MASK
        return cls._div(f3, a, b, 64)

    @classmethod
    def _muldivw(cls, f3: int, a: int, b: int) -> int:
        if f3 == 0:                                   # MULW
            return w(a * b)
        return w(cls._div(f3, a, b, 32))

    def run(self, max_instructions: int = 5_000_000) -> IssResult:
        for n in range(1, max_instructions + 1):
            self.step()
            if self.tohost:
                if self.irq_schedule:
                    raise Divergence(f"{len(self.irq_schedule)} recorded interrupts "
                                     f"were never reached, first {self.irq_schedule[0]}")
                return IssResult(tohost=self.tohost, signature=self.signature, instret=n,
                                 halted_by="tohost", regs=list(self.x), traps=self.traps,
                                 retired=self.retired, **self._fp_state())
        return IssResult(tohost=self.tohost, signature=self.signature,
                         instret=max_instructions, halted_by="limit", regs=list(self.x),
                         traps=self.traps, retired=self.retired, **self._fp_state())

    def _fp_state(self) -> dict:
        return {"fregs": list(self.f), "fcsr": self.frm << 5 | self.fflags} if self.fpu else {}
