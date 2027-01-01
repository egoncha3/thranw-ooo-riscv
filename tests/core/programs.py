"""Program builders for the core-level tests.

Every program built here:
  * installs `trap_handler` in mtvec.
    - Exceptions: fold mcause, mtval, mepc and mstatus into x27, resume
      after the trapping instruction (mepc + 2 or + 4: its length is read
      from the instruction's low parcel, since code may be compressed).
    - Interrupts: count in x25, fold mcause (and a divide that proves the
      divider was idle and clean) into x27, clear the source
      (msip <- 0, mtimecmp += TIMER_STEP, or write IRQACK), resume at mepc.
    The handler saves the temporaries it uses (x28, x29) in memory below
    `buf` (doublewords at buf-8 and buf-16), so an interrupt can land
    anywhere.
  * optionally enables interrupts (wrap(..., irq=...)).
  * ends with the same epilogue: disables interrupts, reads minstret into
    x26, streams the registers (each as two 32-bit words, low first; see
    sig_index) and the 64-word scratch buffer out through SIGOUT, then
    writes 1 to TOHOST.
With fp=True (cores with F and D) the prologue also turns the FPU on and
fills f0..f31, and the epilogue streams mstatus, fcsr and the f registers.

The RTL's stream is compared against the reference ISS running the same
binary, so any architectural difference (registers, memory, CSRs, trap
behaviour, instruction count) is caught.

Register conventions inside generated programs:
  x19 base of the 32 KiB `big` array (cache capacity/conflict traffic),
  x25 interrupt count, x26 minstret snapshot, x27 trap accumulator, x28 loop counter,
  x29 jump-target / handler temp, x30 MMIO base, x31 scratch-buffer base.
Random code only writes x1..x10 (and x0), and f0..f11.
"""

from __future__ import annotations

import random
from pathlib import Path

import toolchain

BUF_WORDS = 64
BIG_BYTES = 32768          # 2x the D$, 8 lines per set: forces evictions and write-backs
WAY = 4096                 # bytes per cache way: lines this far apart share a set (4 ways)
TIMER_STEP = 400

PROLOGUE = """
    .section .text.init
    .globl _start
_start:
    la   x31, buf
    la   x19, big
    la   x29, trap_handler
    csrw mtvec, x29
"""

def trap_handler(paged: bool = False) -> str:
    """The M-mode trap handler. Paged programs run their body in S or U and
    end it with an ECALL, which the paged handler turns into a return to M
    at the next instruction (MPP = M), so the epilogue runs in M."""
    switch = """
    addi x29, x29, -8            # ECALL from U (8) or S (9): continue in M
    srli x29, x29, 1
    beqz x29, 15f
    csrr x29, mcause""" if paged else ""
    switch_path = """
15: sd   x28, -16(x31)
    li   x28, 0x1800
    csrs mstatus, x28
    csrr x28, mepc
    addi x28, x28, 4
    csrw mepc, x28
    ld   x28, -16(x31)
    ld   x29, -8(x31)
    mret""" if paged else ""
    return _TRAP_HANDLER.replace("@SWITCH@", switch).replace("@SWITCH_PATH@", switch_path)


_TRAP_HANDLER = f"""
    .align 2
trap_handler:
    sd   x29, -8(x31)
    csrr x29, mcause
    bltz x29, 9f                 # interrupt?@SWITCH@
    add  x27, x27, x29
    slli x27, x27, 3
    csrr x29, mtval
    xor  x27, x27, x29
    csrr x29, mepc
    sub  x27, x27, x29
    csrr x29, mstatus
    xor  x27, x27, x29
    sd   x28, -16(x31)
    csrr x28, mcause             # fetch access/page fault: mepc can't be
    addi x28, x28, -1            # read, so resume at x1 (tests reach the
    beqz x28, 13f                # bad pc with `jalr x1, ...`)
    addi x28, x28, -11
    beqz x28, 13f
    csrr x28, mepc
    lhu  x29, 0(x28)             # low parcel: [1:0] = 11 -> 32-bit
    andi x29, x29, 3
    addi x29, x29, -3
    seqz x29, x29
    slli x29, x29, 1
    addi x29, x29, 2             # 4 or 2
    add  x28, x28, x29
14: csrw mepc, x28
    ld   x28, -16(x31)
    ld   x29, -8(x31)
    mret
9:  sd   x28, -16(x31)
    addi x25, x25, 1
    xor  x27, x27, x29
    divu x28, x27, x25           # the divider must be idle and clean here
    xor  x27, x27, x28
    andi x29, x29, 0x1f
    li   x28, 11
    beq  x29, x28, 10f
    li   x28, 7
    beq  x29, x28, 11f
    lui  x28, 0x2000             # software: clear msip
    sw   x0, 0(x28)
    j    12f
10: li   x28, 0xF0000000         # external: acknowledge the device
    sw   x0, 16(x28)
    j    12f
11: lui  x28, 0x2004             # timer: mtimecmp += TIMER_STEP
    ld   x29, 0(x28)
    addi x29, x29, {TIMER_STEP}
    sd   x29, 0(x28)
12: ld   x28, -16(x31)
    ld   x29, -8(x31)
    mret
13: mv   x28, x1
    j    14b@SWITCH_PATH@
"""

# Instructions on the exception path, trap entry to MRET inclusive
EXC_PATH_LEN = 29

# Each register goes out as two 32-bit SIGOUT words (low, high), x29 first
# (it is then the scratch copy for all the others, which stay intact for the
# rest of the epilogue), then x1..x31 without x29.
_DUMP = "    sw   x29, 8(x30)\n    srli x29, x29, 32\n    sw   x29, 8(x30)\n"
_DUMP += "".join(f"    mv   x29, x{r}\n    sw   x29, 8(x30)\n    srli x29, x29, 32\n"
                 f"    sw   x29, 8(x30)\n" for r in range(1, 32) if r != 29)


def sig_index(reg: int) -> int:
    """Signature word holding the low half of register `reg`."""
    if reg == 29:
        return 0
    return 2 + 2 * (reg - 1) - (2 if reg > 29 else 0)


EPILOGUE = f"""
dump:
    csrci mstatus, 8
    csrr x26, minstret
    li   x30, 0xF0000000
""" + _DUMP + f"""
    li   x29, {BUF_WORDS}
1:  lw   x28, 0(x31)
    sw   x28, 8(x30)
    addi x31, x31, 4
    addi x29, x29, -1
    bnez x29, 1b
    li   x29, {BIG_BYTES // 8}     # checksum of the big array
    li   x28, 0
3:  ld   x26, 0(x19)
    add  x28, x28, x26
    slli x26, x28, 1
    xor  x28, x28, x26
    addi x19, x19, 8
    addi x29, x29, -1
    bnez x29, 3b
    sw   x28, 8(x30)
    li   x29, 1
    sw   x29, 0(x30)
2:  j    2b
"""


# Floating-point state. The f registers start as doubles and boxed singles of
# small numbers, so that the first operations on them aren't all NaNs.
FP_INIT = [0x3FF0_0000_0000_0000, 0xC000_0000_0000_0000, 0x3FD5_5555_5555_5555, 0x4059_0CCC_CCCC_CCCD,
           0xFFFF_FFFF_3F80_0000, 0xFFFF_FFFF_C049_0FDB, 0xFFFF_FFFF_3EAA_AAAB, 0xFFFF_FFFF_4B7F_FFFF]


def fp_setup(fs: int = 1) -> str:
    """M-mode prologue fragment: mstatus.FS = fs (1 Initial, 3 Dirty), fcsr
    and all f registers defined. (Writing them leaves FS Dirty.)"""
    asm = f"    li   x29, 0x6000\n    csrc mstatus, x29\n    li   x29, {fs << 13:#x}\n    csrs mstatus, x29\n"
    asm += "    csrwi fcsr, 0\n"
    for i in range(32):
        asm += f"    li   x29, {FP_INIT[i % len(FP_INIT)] + (i << 13 if i % 8 < 4 else i // 8):#x}\n"
        asm += f"    fmv.d.x f{i}, x29\n"
    return asm


# After the integer part of the epilogue: mstatus as the body left it (FS, SD),
# then fcsr and f0..f31, the FPU turned on if the body had turned it off.
FP_DUMP = """
    csrr x28, mstatus
    sw   x28, 8(x30)
    srli x28, x28, 32
    sw   x28, 8(x30)
    li   x28, 0x6000
    csrs mstatus, x28
    csrr x28, fcsr
    sw   x28, 8(x30)
""" + "".join(f"    fmv.x.d x28, f{r}\n    sw   x28, 8(x30)\n    srli x28, x28, 32\n    sw   x28, 8(x30)\n"
             for r in range(32))
FP_DUMP_WORDS = 3 + 64                               # the last words of the signature


def epilogue(fp: bool = False) -> str:
    end = "    li   x29, 1\n    sw   x29, 0(x30)\n"
    assert EPILOGUE.count(end) == 1
    return EPILOGUE.replace(end, FP_DUMP.lstrip("\n") + end) if fp else EPILOGUE


def cbo(op: int, reg: str) -> str:
    """CBO.INVAL (0), CLEAN (1), FLUSH (2) on the cache line at (reg)."""
    return f".insn i 0x0F, 2, x0, {reg}, {op}            # cbo.{('inval', 'clean', 'flush')[op]}"


def big_offset(rng: random.Random, size: int) -> int:
    """Into the big array: anywhere, or in one of a few sets with more lines than ways."""
    if rng.random() < 0.3:
        return rng.randrange(0, BIG_BYTES, size)
    return WAY * rng.randrange(BIG_BYTES // WAY) + rng.randrange(0, 128, size)


def data_section(rng: random.Random | None = None, paged: bool = False) -> str:
    rng = rng or random.Random(0)
    words = ", ".join(f"0x{rng.getrandbits(32):08x}" for _ in range(BUF_WORDS))
    tables = """
    .balign 4096
pt_root:
    .space 4096
pt_l1:
    .space 4096
pt_l0:
    .space 4096
pt_alias:
    .space 4096
""" if paged else ""
    return f"""
    .data
    .align 4
save:
    .dword 0, 0                  # handler save slots (buf - 16, buf - 8)
buf:
    .word {words}
    .align 4
big:
    .space {BIG_BYTES}
""" + tables


# ---------------------------------------------------------------------------
# Paged programs: the body runs in S or U mode under Sv39
# ---------------------------------------------------------------------------
# Identity map (VA = PA), built by the M-mode prologue:
#   root[0]  gigapage 0x0000_0000 (CLINT)            R W     A D
#   root[2]  -> pt_l1: RAM 0x8000_0000..0x801F_FFFF  R W X   A D, as one
#            megapage ("mega") or 512 4 KiB pages through pt_l0 ("4k")
#   root[3]  gigapage 0xC000_0000 (TOHOST / SIGOUT)  R W     A D
#   root[6]  -> pt_alias: megapages at ALIAS_VA + k * 2 MiB, all onto RAM at
#            0x8000_0000, one per PTE pattern in ALIAS_KINDS
# Every leaf has U = 1 when the body runs in U mode. Nothing else is mapped
# (e.g. 0x1_0000_0000 is a page fault).
PTE_V, PTE_R, PTE_W, PTE_X, PTE_U, PTE_A, PTE_D = 1, 2, 4, 8, 16, 64, 128
ALIAS_VA = 0x1_8000_0000
ALIAS_KINDS = [            # (name, PTE flag bits, PPN offset from 0x80000, extra high bits)
    ("rw",         PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0, 0),
    ("ro",         PTE_V | PTE_R | PTE_A | PTE_D, 0, 0),
    ("clean",      PTE_V | PTE_R | PTE_W | PTE_A, 0, 0),          # D = 0
    ("unaccessed", PTE_V | PTE_R | PTE_W | PTE_X | PTE_D, 0, 0),  # A = 0
    ("xonly",      PTE_V | PTE_X | PTE_A | PTE_D, 0, 0),          # loads need MXR
    ("invalid",    0, 0, 0),
    ("w_no_r",     PTE_V | PTE_W, 0, 0),                          # reserved encoding
    ("misaligned", PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 1, 0),  # PPN not 2 MiB aligned
    ("ptr_a",      PTE_V | PTE_A, 0, 0),                          # non-leaf with A
    ("rsvd_hi",    PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0, 1 << 60),
    ("other_u",    PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0, 0),  # U bit flipped
    ("other_u_x",  PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D, 0, 0),  # ... executable
    ("beyond_pa",  PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0x1_0000_0000 >> 12, 0),
    # memory types (Svpbmt): valid with menvcfg.PBMTE only, which is 0 unless a program asks
    ("nc",         PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0, 1 << 61),
    ("io",         PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0, 2 << 61),
    ("mt3",        PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, 0, 3 << 61),      # reserved
    ("ptr_nc",     PTE_V, 0, 1 << 61),                                      # non-leaf with a type
]
MENV_PBMTE, ENV_CBCFE, ENV_FLUSH, ENV_INVAL = 1 << 62, 0x40, 0x10, 0x30      # menvcfg / senvcfg
ALIAS = {name: i for i, (name, *_rest) in enumerate(ALIAS_KINDS)}


def alias_va(kind: str) -> int:
    """VA of RAM 0x8000_0000 through alias megapage `kind`."""
    return ALIAS_VA + ALIAS[kind] * 0x20_0000


def out_of_caches(reg: str, flush: bool = False, tmp: str = "x5") -> str:
    """The line at (reg), in the first 1 MiB of the RAM, leaves both data caches, so that a walk that reads it has to wait
    for the memory: eight others of the same set in each of them, all through one 2 MiB translation. (With a second-level
    cache CBO.FLUSH alone isn't enough: that is part of the memory.) Uses `tmp`, x25, x26."""
    return (f"        {cbo(2, reg)}\n" if flush else "") + f"""
        li   x25, {alias_va("rw") - 0x8000_0000 + 0x1_0000:#x}
        add  x25, x25, {reg}
        lui  x26, 16
""" + f"        ld   {tmp}, 0(x25)\n        add  x25, x25, x26\n" * 8


def paged_setup(mode: str = "S", pages: str = "4k", medeleg: int = 0, mideleg: int = 0,
                menvcfg: int = 0, senvcfg: int = 0) -> str:
    """M-mode prologue fragment: page tables, satp, then MRET into `mode`
    at paged_body. Uses x5..x10 (the body initialises them afterwards)."""
    u = PTE_U if mode == "U" else 0
    leaf = PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D | u
    io = PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | u
    ram_ppn = 0x8000_0000 >> 12
    asm = f"""
    la   x5, pt_root
    li   x7, {io:#x}                       # root[0]: CLINT gigapage
    sd   x7, 0(x5)
    li   x7, {((0xC000_0000 >> 12) << 10) | io:#x}   # root[3]: MMIO gigapage
    sd   x7, 24(x5)
    la   x6, pt_l1                         # root[2] -> pt_l1
    srli x7, x6, 12
    slli x7, x7, 10
    ori  x7, x7, 1
    sd   x7, 16(x5)
    la   x6, pt_alias                      # root[6] -> pt_alias
    srli x7, x6, 12
    slli x7, x7, 10
    ori  x7, x7, 1
    sd   x7, 48(x5)
"""
    if pages == "mega":
        asm += f"""
    la   x6, pt_l1
    li   x7, {(ram_ppn << 10) | leaf:#x}
    sd   x7, 0(x6)
"""
    else:
        asm += f"""
    la   x6, pt_l1
    la   x8, pt_l0
    srli x7, x8, 12
    slli x7, x7, 10
    ori  x7, x7, 1
    sd   x7, 0(x6)
    li   x7, {(ram_ppn << 10) | leaf:#x}
    li   x9, 512
    li   x10, 1 << 10
91: sd   x7, 0(x8)
    addi x8, x8, 8
    add  x7, x7, x10
    addi x9, x9, -1
    bnez x9, 91b
"""
    asm += "    la   x6, pt_alias\n"
    for i, (name, flags, ppn_off, high) in enumerate(ALIAS_KINDS):
        if flags & PTE_V and not flags & (PTE_R | PTE_X) and not flags & PTE_W:
            # non-leaf with A or a memory type: a page fault. It points at pt_l0,
            # whose entries are valid leaves (4k), so ignoring that would translate.
            asm += (f"    la   x8, pt_l0\n    srli x7, x8, 12\n    slli x7, x7, 10\n"
                    f"    ori  x7, x7, {flags:#x}\n    li   x9, {high:#x}\n    or   x7, x7, x9\n"
                    "    li   x9, 0\n")
        else:
            fl = flags | (u if not name.startswith("other_u") else (PTE_U ^ u)) if flags else 0
            pte = (((ram_ppn + ppn_off) << 10) | fl | high) if flags else 0
            asm += f"    li   x7, {pte:#x}\n"
        asm += f"    sd   x7, {8 * i}(x6)\n"
    mpp = {"S": 0x800, "U": 0}[mode]
    asm += f"""
    la   x5, pt_root
    srli x5, x5, 12
    li   x6, 8 << 60
    or   x5, x5, x6
    csrw satp, x5
    sfence.vma
    li   x5, {medeleg:#x}
    csrw medeleg, x5
    li   x5, {mideleg:#x}
    csrw mideleg, x5
    li   x5, {menvcfg:#x}
    csrw menvcfg, x5
    li   x5, {senvcfg:#x}
    csrw senvcfg, x5
    csrwi mcounteren, 7
    csrwi scounteren, 7
    li   x5, 0x1800
    csrc mstatus, x5
    li   x5, {mpp:#x}
    csrs mstatus, x5
    la   x5, paged_body
    csrw mepc, x5
    mret
paged_body:
"""
    return asm


def irq_setup(timer_first: int | None = None, external: bool = False,
              software: bool = False, global_enable: bool = True) -> str:
    """Prologue fragment enabling the selected interrupt sources (and
    mstatus.MIE unless global_enable is False)."""
    mie = (0x80 if timer_first is not None else 0) | (0x800 if external else 0) \
        | (0x8 if software else 0)
    asm = f"    li   x29, {mie:#x}\n    csrw mie, x29\n"
    if timer_first is not None:
        # low word first: high is still all ones, so no early interrupt
        asm += (f"    lui  x28, 0x2004\n    li   x29, {timer_first}\n"
                f"    sw   x29, 0(x28)\n    sw   x0, 4(x28)\n")
    return asm + ("    csrsi mstatus, 8\n" if global_enable else "")


def wrap(body: str, rng: random.Random | None = None, irq: dict | None = None,
         paged: dict | None = None, fp: bool = False) -> str:
    """A complete test program. paged: run the body in S or U under Sv39,
    {"mode": "S" | "U", "pages": "4k" | "mega", "medeleg": .., "mideleg": ..}.
    fp: the body uses F and D (build it with fp=True as well)."""
    # Paged: MIE stays 0 in the M-mode prologue (an interrupt there would
    # overwrite the MPP it sets up); M-level interrupts are enabled anyway
    # once the body runs below M.
    setup = fp_setup() if fp else ""
    setup += irq_setup(**irq, global_enable=not paged) if irq else ""
    if paged:
        setup += paged_setup(**paged)
        body += "    ecall                        # back to M for the epilogue\n"
    return (PROLOGUE + setup + body + epilogue(fp) + trap_handler(bool(paged)) +
            data_section(rng, bool(paged)))


FP_MARCH = "rv64imafdc_zba_zbb_zbs_zicsr_zifencei"


def build(name: str, asm: str, work: Path, fp: bool = False) -> tuple[Path, bytes]:
    work.mkdir(parents=True, exist_ok=True)
    src = work / f"{name}.S"
    src.write_text(asm)
    elf = toolchain.compile_asm(src, work / f"{name}.elf",
                                march=FP_MARCH if fp else toolchain.DEFAULT_MARCH)
    image = toolchain.elf_to_image(elf)
    return toolchain.image_to_hex(image, work / f"{name}.hex"), image


# ---------------------------------------------------------------------------
# Random program generator
# ---------------------------------------------------------------------------
HAZARD_RD = [f"x{i}" for i in range(1, 11)]
HAZARD_RS = ["x0"] + HAZARD_RD

# A extension
AMO_OPS = ["amoswap", "amoadd", "amoxor", "amoand", "amoor",
           "amomin", "amomax", "amominu", "amomaxu"]
AMOS = [f"{m}.{w}" for m in AMO_OPS for w in "wd"]

# Zba / Zbb / Zbs
B_R = ["sh1add", "sh2add", "sh3add", "andn", "orn", "xnor", "max", "maxu", "min", "minu",
       "rol", "ror", "bclr", "bext", "binv", "bset"]
B_UNARY = ["clz", "ctz", "cpop", "sext.b", "sext.h", "zext.h", "orc.b", "rev8"]
B_IMM = ["rori", "bclri", "bexti", "binvi", "bseti"]
# RV64-only B forms
B_RW = ["add.uw", "sh1add.uw", "sh2add.uw", "sh3add.uw", "rolw", "rorw"]
B_UNARYW = ["clzw", "ctzw", "cpopw", "zext.w"]
B_IMMW = [("roriw", 32), ("slli.uw", 64)]
MULDIV = ["mul", "mulh", "mulhsu", "mulhu", "div", "divu", "rem", "remu"]
MULDIVW = ["mulw", "divw", "divuw", "remw", "remuw"]
TRAPS = [
    "ecall",
    "ebreak",
    ".word 0x00000000",                    # illegal
    ".word 0xffffffff",                    # illegal
    "csrr x1, 0x7c0",                      # non-existent CSR -> illegal
    "csrw mhartid, x1",                    # write to read-only CSR -> illegal
    "lw x1, 1(x31)",                       # misaligned load
    "lh x2, 3(x31)",
    "lhu x3, 5(x31)",
    "ld x6, 4(x31)",
    "lwu x7, 6(x31)",
    "sw x4, 2(x31)",                       # misaligned store
    "sh x5, 7(x31)",
    "sd x6, 12(x31)",
    "li x28, 1\n    slli x28, x28, 32\n    ld x1, 0(x28)",     # above the 32-bit PA
    "li x28, -8\n    sw x1, 0(x28)",
]


# F and D
FP_RM = ["", "", "", ", rne", ", rtz", ", rdn", ", rup", ", rmm"]        # "": dynamic (frm)
FP_VALUES = {                                        # the interesting ends of each format
    "d": [0, 1 << 63, 0x3FF << 52, 0xBFF << 52, 0x7FF << 52, 0xFFF << 52, 0x7FF8 << 48, 0x7FF0_0000_0000_0001,
          0xFFF7_FFFF_FFFF_FFFF, 1, (1 << 63) | 1, 0x000F_FFFF_FFFF_FFFF, 0x0010_0000_0000_0000,
          0x7FEF_FFFF_FFFF_FFFF, 0xFFEF_FFFF_FFFF_FFFF, 0x3FEF_FFFF_FFFF_FFFF, 0x3FF0_0000_0000_0001,
          0x3FE0_0000_0000_0000, 0x4330_0000_0000_0001, 0x41DF_FFFF_FFC0_0000, 0x41E0_0000_0000_0000,
          0xC1E0_0000_0020_0000, 0x43E0_0000_0000_0000, 0xC3E0_0000_0000_0000, 0x43EF_FFFF_FFFF_FFFF,
          0x47EF_FFFF_F000_0000, 0x47EF_FFFF_E000_0000, 0x3690_0000_0000_0000, 0x380F_FFFF_FFFF_FFFF],
    "s": [0, 1 << 31, 0x3F80_0000, 0xBF80_0000, 0x7F80_0000, 0xFF80_0000, 0x7FC0_0000, 0x7F80_0001, 0xFFBF_FFFF,
          1, 0x8000_0001, 0x007F_FFFF, 0x0080_0000, 0x7F7F_FFFF, 0xFF7F_FFFF, 0x3F7F_FFFF, 0x3F80_0001,
          0x3F00_0000, 0x3FC0_0000, 0x4B00_0001, 0x4F00_0000, 0xCF00_0000, 0xCF00_0001, 0x4F7F_FFFF,
          0x5F00_0000, 0xDF00_0000, 0x5F7F_FFFF, 0x0C00_0000, 0x7E80_0000],
}


def fp_reg(rng: random.Random, t: str) -> str:
    """f0..f5 hold doubles and f6..f11 singles, with some exceptions: a
    register read in the other format is nearly always a NaN."""
    if rng.random() < 0.06:
        t = "s" if t == "d" else "d"
    return f"f{rng.randrange(6) + (6 if t == 's' else 0)}"


def fp_op(rng: random.Random, x) -> str:
    """One computational instruction, any of them. x: picks an x register."""
    t = rng.choice("sd")
    r = lambda fmt=t: fp_reg(rng, fmt)  # noqa: E731
    rm = rng.choice(FP_RM)
    kind = rng.choices(["arith", "muladd", "div", "sqrt", "sign", "minmax", "compare", "class", "to int",
                        "from int", "format", "move"], [24, 14, 5, 3, 5, 5, 7, 2, 8, 10, 5, 5])[0]
    if kind == "arith":
        return f"{rng.choice(['fadd', 'fsub', 'fmul'])}.{t} {r()}, {r()}, {r()}{rm}"
    if kind == "muladd":
        return f"{rng.choice(['fmadd', 'fmsub', 'fnmadd', 'fnmsub'])}.{t} {r()}, {r()}, {r()}, {r()}{rm}"
    if kind == "div":
        return f"fdiv.{t} {r()}, {r()}, {r()}{rm}"
    if kind == "sqrt":
        return f"fsqrt.{t} {r()}, {r()}{rm}"
    if kind == "sign":
        return f"{rng.choice(['fsgnj', 'fsgnjn', 'fsgnjx'])}.{t} {r()}, {r()}, {r()}"
    if kind == "minmax":
        return f"{rng.choice(['fmin', 'fmax'])}.{t} {r()}, {r()}, {r()}"
    if kind == "compare":
        return f"{rng.choice(['feq', 'flt', 'fle'])}.{t} {x()}, {r()}, {r()}"
    if kind == "class":
        return f"fclass.{t} {x()}, {r()}"
    if kind == "to int":
        return f"fcvt.{rng.choice(['w', 'wu', 'l', 'lu'])}.{t} {x()}, {r()}{rm}"
    if kind == "from int":
        i = rng.choice(["w", "wu", "l", "lu"])
        return f"fcvt.{t}.{i} {r()}, {x()}" + ("" if t == "d" and i[0] == "w" else rm)
    if kind == "format":
        return f"fcvt.s.d {r('s')}, {r('d')}{rm}" if t == "s" else f"fcvt.d.s {r('d')}, {r('s')}"
    m = "w" if t == "s" else "d"
    return rng.choice([f"fmv.x.{m} {x()}, {r()}", f"fmv.{m}.x {r()}, {x()}"])


def fp_value(rng: random.Random, t: str) -> int:
    """A bit pattern: often an ordinary number, else a special one, or any."""
    c = rng.random()
    if c < 0.35:
        return rng.choice(FP_VALUES[t])
    if c < 0.45:
        return rng.getrandbits(32 if t == "s" else 64)
    mbits, bias, bits = (23, 127, 32) if t == "s" else (52, 1023, 64)
    fraction = rng.getrandbits(mbits) & (-1 << rng.choice([0, 0, mbits // 2, mbits - 3]))
    return rng.getrandbits(1) << (bits - 1) | (bias + rng.randint(-6, 28)) << mbits | fraction


def fp_encoding(rng: random.Random) -> int:
    """An OP-FP or multiply-add encoding with random fields: often reserved
    (format, rounding mode, function, rs2), so illegal. x results go to x0-x7."""
    opcode = rng.choice([0x53, 0x53, 0x53, 0x43, 0x47, 0x4B, 0x4F])
    f5 = rng.choice([0, 1, 2, 3, 4, 5, 8, 0x0B, 0x14, 0x18, 0x1A, 0x1C, 0x1E, rng.randrange(32)])
    fmt = rng.choice([0, 1, 0, 1, 2, 3])
    rs2 = rng.choice([0, 1, 2, 3, rng.randrange(32)])
    return (f5 << 27 | fmt << 25 | rs2 << 20 | rng.randrange(12) << 15 | rng.randrange(8) << 12 |
            rng.randrange(8) << 7 | opcode)


FP_KINDS = {"fp_op": 90, "fp_load": 16, "fp_store": 12, "fp_far": 8, "fp_rvc": 6, "fp_value": 24, "fp_csr": 7,
            "fp_state": 3, "fp_trap": 3, "fp_encoding": 4, "fp_chain": 4}


def fp_item(rng: random.Random, kind: str, x, paged: dict | None, misaligned: bool) -> str:
    """One item of the random FP kinds. x: picks an x register."""
    r = lambda m: fp_reg(rng, "s" if m == "w" else m)  # noqa: E731
    mem = lambda: rng.choice([("w", 4), ("d", 8)])  # noqa: E731
    status = "sstatus" if paged else "mstatus"       # (U mode: illegal)
    if kind == "fp_op":
        return fp_op(rng, x)
    if kind in ("fp_load", "fp_store"):
        t, size = mem()
        return f"f{'l' if kind == 'fp_load' else 's'}{t} {r(t)}, {rng.randrange(0, BUF_WORDS * 4, size)}(x31)"
    if kind == "fp_far":                             # misses, evictions; paged: every fault
        t, size = mem()
        off = big_offset(rng, size)
        if paged and rng.random() < 0.6:
            off += alias_va(rng.choice(ALIAS_KINDS)[0]) - 0x8000_0000
        return f"li x28, {off}\n    add x28, x28, x19\n    f{rng.choice('ls')}{t} {r(t)}, 0(x28)"
    if kind == "fp_rvc":
        fp8 = f"f{rng.randint(8, 11)}"
        return rng.choice([
            f"addi x8, x31, {rng.randrange(0, 128, 8)}\n    c.fld {fp8}, {rng.randrange(0, 128, 8)}(x8)",
            f"addi x9, x31, {rng.randrange(0, 128, 8)}\n    c.fsd {fp8}, {rng.randrange(0, 128, 8)}(x9)",
            f"mv x2, x31\n    c.fldsp {r('d')}, {rng.randrange(0, 256, 8)}(x2)",
            f"mv x2, x31\n    c.fsdsp {r('d')}, {rng.randrange(0, 256, 8)}(x2)"])
    if kind == "fp_value":
        t = rng.choice("sd")
        v = fp_value(rng, t)
        if t == "s" and rng.random() < 0.08:         # a single that isn't boxed
            return f"li x28, {v | rng.getrandbits(32) << 32:#x}\n    fmv.d.x {r('s')}, x28"
        return f"li x28, {v:#x}\n    fmv.{'w' if t == 's' else 'd'}.x {r(t)}, x28"
    if kind == "fp_csr":
        csr = rng.choice(["fflags", "fflags", "frm", "fcsr"])
        # mostly a legal frm: with 5..7 every dynamic operation is illegal
        rm = rng.choice([0, 1, 2, 3, 4, 0, 1, 2, 3, 4, rng.randrange(8)])
        return rng.choice([
            f"csrr {x()}, {csr}", f"csrwi frm, {rm}", f"csrrwi {x()}, frm, {rm}",
            f"li x28, {rm << 5 | rng.randrange(32)}\n    csrrw {x()}, fcsr, x28",
            f"csrrci {x()}, fflags, {rng.randrange(32)}", f"csrrsi {x()}, fflags, {rng.randrange(32)}",
            f"csrrw {x()}, fflags, {x()}"])
    if kind == "fp_state":                           # FS: any state, then On again
        op = "\n    ".join(rng.choice([fp_op(rng, x), f"fld {r('d')}, 0(x31)", f"fsw {r('s')}, 4(x31)",
                                       f"csrr {x()}, fcsr", "nop"]) for _ in range(rng.randint(1, 3)))
        return (f"li x28, 0x6000\n    csrc {status}, x28\n    li x28, {rng.randrange(4) << 13:#x}\n"
                f"    csrs {status}, x28\n    {op}\n    csrr {x()}, {status}\n"
                f"    li x28, {rng.choice([1, 2, 3]) << 13:#x}\n    csrs {status}, x28")
    if kind == "fp_trap":
        t, size = mem()
        load = rng.choice("ls")
        bad = ["li x28, 1\n    slli x28, x28, 32", "li x28, -8"]     # above the physical address space
        if misaligned:
            bad += [f"addi x28, x31, {rng.randrange(1, size)}"] * 4
        return f"{rng.choice(bad)}\n    f{load}{t} {r(t)}, 0(x28)"
    if kind == "fp_encoding":
        return f".word {fp_encoding(rng):#010x}"
    # fp_chain: a loop that loads, accumulates and stores
    n, t = rng.randint(2, 6), rng.choice("sd")
    m, a, b = "w" if t == "s" else "d", r(t), r(t)
    return (f"li x28, {n}\n    addi x29, x31, {rng.randrange(0, 64, 8)}\n1:  fl{m} {a}, 0(x29)\n"
            f"    fmadd.{t} {b}, {a}, {r(t)}, {b}\n    fs{m} {b}, 8(x29)\n    addi x29, x29, 8\n"
            f"    addi x28, x28, -1\n    bnez x28, 1b")


def random_program(seed: int, length: int = 400, irq: dict | None = None,
                   paged: dict | None = None, fp: bool = False, portable: bool = False) -> str:
    """paged: see wrap(). The body then also makes accesses and jumps through
    the alias megapages (every kind of translation fault), runs SFENCE.VMA
    and flips SUM / MXR (U mode: these trap as illegal).
    fp: F and D instructions as well (about half of the items).
    portable: nothing that another RISC-V implementation may do differently
    (instruction counts, misa, traps on misaligned accesses, LR / SC, mtval
    after EBREAK, the cause of a page fault on an atomic)."""
    rng = random.Random(seed)
    traps = [t for t in TRAPS if not (paged and t == "ecall")]   # ECALL ends a paged body
    if portable:
        traps = [t for t in traps if not t.endswith("(x31)") and t != "ebreak"]     # (x31): misaligned
    rd = lambda: "x0" if rng.random() < 0.03 else rng.choice(HAZARD_RD)  # noqa: E731
    rs = lambda: rng.choice(HAZARD_RS)  # noqa: E731

    items: list[str] = []
    def initval():
        v = rng.getrandbits(64)
        return rng.choice([v, v & 0xFFFF_FFFF, v | 0xFFFF_FFFF_0000_0000, v & 0xFFFF])
    init = "".join(f"    li   x{i}, 0x{initval():016x}\n" for i in range(1, 11))

    for i in range(length):
        atomics = 0 if portable else 1
        kind = rng.choices(
            ["alu_r", "alu_i", "shift_i", "upper", "load", "store", "branch",
             "jal", "jalr", "loop", "muldiv", "div_edge", "csr", "trap",
             "fence_i", "sw_irq", "far_load", "far_store",
             "b_r", "b_unary", "b_imm", "amo", "lrsc", "amo_trap", "rvc_mix",
             "alu_w", "b_w", "muldivw", "alias", "fetch_pf", "sfence", "sstatus_bits", "cbo", "fence"]
            + (list(FP_KINDS) if fp else []),
            weights=[20, 14, 5, 3, 12, 9, 10, 3, 3, 2, 10, 1, 4, 3, 1,
                     2 if irq and irq.get("software") else 0, 5, 5, 8, 4, 4, 5, 3 * atomics, atomics, 4,
                     10, 5, 5] + ([8, 2, 2, 2] if paged else [0, 0, 0, 0]) + [0 if portable else 2, 2] +
            (list(FP_KINDS.values()) if fp else []))[0]
        fwd = lambda: f"L{min(length, i + rng.randint(1, 4))}"  # noqa: E731

        if kind in FP_KINDS:
            items.append(fp_item(rng, kind, lambda: rng.choice(HAZARD_RD), paged, not portable))
        elif kind == "alu_r":
            m = rng.choice(["add", "sub", "sll", "slt", "sltu", "xor",
                            "srl", "sra", "or", "and"])
            items.append(f"{m} {rd()}, {rs()}, {rs()}")
        elif kind == "b_r":
            items.append(f"{rng.choice(B_R)} {rd()}, {rs()}, {rs()}")
        elif kind == "b_unary":
            items.append(f"{rng.choice(B_UNARY)} {rd()}, {rs()}")
        elif kind == "b_imm":
            items.append(f"{rng.choice(B_IMM)} {rd()}, {rs()}, {rng.randrange(64)}")
        elif kind == "alu_w":
            if rng.random() < 0.5:
                m = rng.choice(["addw", "subw", "sllw", "srlw", "sraw"])
                items.append(f"{m} {rd()}, {rs()}, {rs()}")
            elif rng.random() < 0.5:
                items.append(f"addiw {rd()}, {rs()}, {rng.randint(-2048, 2047)}")
            else:
                m = rng.choice(["slliw", "srliw", "sraiw"])
                items.append(f"{m} {rd()}, {rs()}, {rng.randrange(32)}")
        elif kind == "b_w":
            c = rng.random()
            if c < 0.5:
                items.append(f"{rng.choice(B_RW)} {rd()}, {rs()}, {rs()}")
            elif c < 0.75:
                items.append(f"{rng.choice(B_UNARYW)} {rd()}, {rs()}")
            else:
                m, n = rng.choice(B_IMMW)
                items.append(f"{m} {rd()}, {rs()}, {rng.randrange(n)}")
        elif kind == "muldivw":
            items.append(f"{rng.choice(MULDIVW)} {rd()}, {rs()}, {rs()}")
        elif kind == "alu_i":
            m = rng.choice(["addi", "slti", "sltiu", "xori", "ori", "andi"])
            items.append(f"{m} {rd()}, {rs()}, {rng.randint(-2048, 2047)}")
        elif kind == "shift_i":
            m = rng.choice(["slli", "srli", "srai"])
            items.append(f"{m} {rd()}, {rs()}, {rng.randrange(64)}")
        elif kind == "upper":
            m = rng.choice(["lui", "auipc"])
            items.append(f"{m} {rd()}, {rng.randrange(1 << 20)}")
        elif kind == "load":
            m, size = rng.choice([("ld", 8), ("lw", 4), ("lwu", 4), ("lh", 2), ("lhu", 2),
                                  ("lb", 1), ("lbu", 1)])
            off = rng.randrange(0, BUF_WORDS * 4, size)
            items.append(f"{m} {rd()}, {off}(x31)")
        elif kind == "store":
            m, size = rng.choice([("sd", 8), ("sw", 4), ("sh", 2), ("sb", 1)])
            off = rng.randrange(0, BUF_WORDS * 4, size)
            items.append(f"{m} {rs()}, {off}(x31)")
        elif kind == "branch":
            m = rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
            a, b = rs(), rs()
            if rng.random() < 0.3:
                b = a
            items.append(f"{m} {a}, {b}, {fwd()}")
        elif kind == "jal":
            items.append(f"jal {rd()}, {fwd()}")
        elif kind == "jalr":
            adj = rng.choice([0, 4, 8, -4, 1])   # odd offset tests the &~1
            items.append(f"la x29, {fwd()}{-adj:+d}\n    jalr {rd()}, {adj}(x29)")
        elif kind == "loop":
            n = rng.randint(1, 5)
            body = "\n    ".join(
                f"{rng.choice(['add', 'xor', 'sub', 'mul'])} {rd()}, {rs()}, {rs()}"
                for _ in range(rng.randint(1, 3)))
            items.append(f"li x28, {n}\n1:  {body}\n    addi x28, x28, -1\n    bnez x28, 1b")
        elif kind == "muldiv":
            items.append(f"{rng.choice(MULDIV)} {rd()}, {rs()}, {rs()}")
        elif kind == "div_edge":
            # signed overflow and divide-by-zero corner cases
            m = rng.choice(["div", "rem", "divu", "remu", "divw", "remw", "divuw", "remuw"])
            r = rd()
            big = "0x80000000" if m.endswith("w") else "0x8000000000000000"
            items.append(f"li {r}, {big}\n    li x29, -1\n    {m} {rd()}, {r}, x29"
                         f"\n    {m} {rd()}, {r}, x0")
        elif kind == "csr":
            m = rng.choice(["csrrw", "csrrs", "csrrc"])
            scratch = "sscratch" if paged else "mscratch"    # (U mode: illegal)
            if rng.random() < 0.5:
                items.append(f"{m} {rd()}, {scratch}, {rs()}")
            elif rng.random() < 0.5:
                items.append(f"{m}i {rd()}, {scratch}, {rng.randrange(32)}")
            else:
                items.append(f"csrr {rd()}, "
                             f"{rng.choice(['minstret', 'instret', 'misa', 'mhartid'] if not portable else ['mhartid'])}")
        elif kind == "trap":
            items.append(rng.choice(traps))
        elif kind == "alias":
            # through an alias megapage onto the big array: works, or faults
            k = rng.choice(ALIAS_KINDS)[0]
            m, size = rng.choice([("ld", 8), ("lw", 4), ("lbu", 1), ("sd", 8), ("sw", 4),
                                  ("sb", 1), ("amoadd.w", 4), ("amoswap.d", 8), ("lr.d", 8),
                                  ("sc.w", 4)][:6 if portable else 10])
            off = big_offset(rng, size)
            base = (f"li x28, {alias_va(k) - 0x8000_0000 + off}\n    add x28, x28, x19")
            if m.startswith("l") and not m.startswith("lr"):
                op = f"{m} {rd()}, 0(x28)"
            elif m.startswith("s") and m != "sc.w":
                op = f"{m} {rs()}, 0(x28)"
            elif m == "lr.d":
                op = f"lr.d {rd()}, (x28)"
            else:
                op = f"{m} {rd()}, {rs()}, (x28)"
            items.append(f"{base}\n    {op}")
        elif kind == "fetch_pf":
            # jump to a page that can't be executed (the handler resumes at x1)
            k = rng.choice(["rw", "ro", "clean", "invalid", "rsvd_hi", "other_u", "beyond_pa"])
            target = rng.choice([alias_va(k) + rng.randrange(0, 0x20_0000, 2), 0x1_0000_0000,
                                 1 << 45])
            items.append(f"li x28, {target}\n    jalr x1, 0(x28)")
        elif kind == "sfence":
            items.append(rng.choice(["sfence.vma", "sfence.vma x28", "sfence.vma x0, x5"]))
        elif kind == "sstatus_bits":
            # SUM (bit 18) / MXR (bit 19)
            bits = rng.choice(["0x40", "0x80", "0xC0"])
            items.append(f"lui x28, {bits}\n    {rng.choice(['csrs', 'csrc'])} sstatus, x28")
        elif kind == "rvc_mix":
            # explicit 16-bit forms with registers the assembler would not
            # pick on its own (x8..x15 for the CL/CS/CB/CA forms)
            items.append(rng.choice([
                f"c.mv {rd()}, {rng.choice(HAZARD_RD)}",
                f"c.add {rd()}, {rng.choice(HAZARD_RD)}",
                f"c.addi {rd()}, {rng.randint(-32, 31) or 1}",
                f"c.li {rd()}, {rng.randint(-32, 31)}",
                f"c.slli {rd()}, {rng.randint(1, 63)}",
                f"c.addiw {rng.choice(HAZARD_RD)}, {rng.randint(-32, 31)}",
                f"c.{rng.choice(['addw', 'subw'])} x{rng.randint(8, 10)}, x{rng.randint(8, 10)}",
                f"c.lui {rng.choice([r for r in HAZARD_RD if r != 'x2'])}, {rng.randint(1, 31)}",
                f"c.{rng.choice(['and', 'or', 'xor', 'sub'])} x{rng.randint(8, 10)}, x{rng.randint(8, 10)}",
                f"c.{rng.choice(['srli', 'srai'])} x{rng.randint(8, 10)}, {rng.randint(1, 63)}",
                f"c.andi x{rng.randint(8, 10)}, {rng.randint(-32, 31)}",
                f"addi x8, x31, {rng.randrange(0, 124, 4)}\n    c.lw x{rng.randint(9, 10)}, 0(x8)",
                f"addi x8, x31, {rng.randrange(0, 124, 4)}\n    c.sw x{rng.randint(9, 10)}, 4(x8)",
                f"addi x8, x31, {rng.randrange(0, 120, 8)}\n    c.ld x{rng.randint(9, 10)}, 0(x8)",
                f"addi x8, x31, {rng.randrange(0, 120, 8)}\n    c.sd x{rng.randint(9, 10)}, 8(x8)",
                f"c.beqz x{rng.randint(8, 10)}, {fwd()}",
                f"c.bnez x{rng.randint(8, 10)}, {fwd()}",
                f"c.j {fwd()}",
            ]))
        elif kind == "fence_i":
            items.append("fence.i")
        elif kind == "fence":
            items.append(rng.choice(["fence", "fence r, r", "fence w, r", "fence rw, w", "fence.tso", "fence i, ir"]))
        elif kind == "cbo":
            # CLEAN and FLUSH change nothing that a program sees. INVAL would, in M mode
            near = f"addi x28, x31, {rng.randrange(BUF_WORDS * 4)}"
            far = f"li x28, {big_offset(rng, 1)}\n    add x28, x28, x19"
            items.append(f"{rng.choice([near, far])}\n    {cbo(rng.choice([0, 1, 2] if paged else [1, 2]), 'x28')}")
        elif kind == "far_load":
            # anywhere in the 16 KiB array: cache misses / evictions
            m, size = rng.choice([("ld", 8), ("lw", 4), ("lwu", 4), ("lh", 2), ("lbu", 1)])
            items.append(f"li x28, {big_offset(rng, size)}\n"
                         f"    add x28, x28, x19\n    {m} {rd()}, 0(x28)")
        elif kind == "far_store":
            m, size = rng.choice([("sd", 8), ("sw", 4), ("sh", 2), ("sb", 1)])
            items.append(f"li x28, {big_offset(rng, size)}\n"
                         f"    add x28, x28, x19\n    {m} {rs()}, 0(x28)")
        elif kind == "amo":
            # near (scratch buffer, usually a hit) or far (16 KiB array, misses)
            m = rng.choice(AMOS)
            al = 8 if m.endswith(".d") else 4
            if rng.random() < 0.6:
                base = f"addi x28, x31, {rng.randrange(0, BUF_WORDS * 4, al)}"
            else:
                base = f"li x28, {big_offset(rng, al)}\n    add x28, x28, x19"
            m += ("", ".rl", ".aqrl", "", ".aq")[len(items) % 5]
            items.append(f"{base}\n    {m} {rd()}, {rs()}, (x28)")
        elif kind == "lrsc":
            # LR/SC pair: same address (succeeds), another address or none (fails)
            w = rng.choice("wd")
            al = 8 if w == "d" else 4
            a1 = rng.randrange(0, BUF_WORDS * 4, al)
            a2 = a1 if rng.random() < 0.6 else rng.randrange(0, BUF_WORDS * 4, al)
            mid = rng.choice(["", f"\n    add {rd()}, {rs()}, {rs()}",
                              f"\n    sw {rs()}, {rng.randrange(0, BUF_WORDS * 4, 4)}(x31)"])
            lr = f"lr.{w} {rd()}, (x28)\n    " if rng.random() < 0.85 else ""
            items.append(f"addi x28, x31, {a1}\n    {lr}addi x28, x31, {a2}{mid}"
                         f"\n    sc.{w} {rd()}, {rs()}, (x28)\n    sc.{w} {rd()}, {rs()}, (x28)")
        elif kind == "amo_trap":
            # misaligned, or outside cacheable RAM (CLINT / MMIO) -> access fault
            base = rng.choice([f"addi x28, x31, {rng.choice([1, 2, 3, 4])}",
                               "lui x28, 0x2000", "li x28, 0xF0000000",
                               "li x28, 1\n    slli x28, x28, 40"])
            m = rng.choice(AMOS + ["lr.w", "sc.w", "lr.d", "sc.d"])
            op = f"{m} {rd()}, (x28)" if m.startswith("lr") else f"{m} {rd()}, {rs()}, (x28)"
            items.append(f"{base}\n    {op}")
        elif kind == "sw_irq":
            # raise a software interrupt (taken a few instructions later)
            items.append("lui x28, 0x2000\n    li x29, 1\n    sw x29, 0(x28)")

    body = init + "".join(f"L{i}:\n    {item}\n" for i, item in enumerate(items))
    body += f"L{length}:\n"
    return wrap(body, rng, irq, paged, fp)


def random_memory(seed: int, length: int = 500) -> str:
    """Memory stress: loads, stores and atomics of every size to a few lines
    of two cache sets (more lines per set than ways), with dependent uses,
    overwritten load results and bursts of stores."""
    rng = random.Random(seed)
    bases = [20, 21, 22, 23, 24, 18]          # one per way-sized chunk of the big array
    lines = [WAY * k + 32 * s for k in range(len(bases)) for s in (0, 1)]
    regs = [f"x{i}" for i in range(1, 9)]
    r = lambda: rng.choice(regs)  # noqa: E731
    out = [f"    li   x{i}, 0x{rng.getrandbits(64):016x}\n" for i in range(1, 9)]
    out.append(f"    li   x9, {WAY}\n    mv   x20, x19\n" +
               "".join(f"    add  x{b}, x{a}, x9\n" for a, b in zip(bases, bases[1:])))

    def addr(size: int, line: int | None = None) -> str:
        line = rng.choice(lines) if line is None else line
        off = (line % WAY) + rng.randrange(0, 32, size)
        return f"{off}(x{bases[line // WAY]})"

    loads = [("ld", 8), ("lw", 4), ("lwu", 4), ("lh", 2), ("lhu", 2), ("lb", 1), ("lbu", 1)]
    stores = [("sd", 8), ("sw", 4), ("sh", 2), ("sb", 1)]
    hot = rng.choice(lines)
    for i in range(length):
        if rng.random() < 0.05:
            hot = rng.choice(lines)
        line = hot if rng.random() < 0.4 else None
        kind = rng.choices(["load", "store", "use", "overwrite", "burst", "pair", "atomic", "branch",
                            "fence_i", "pass"], [30, 25, 12, 5, 4, 8, 4, 5, 0.5, 6])[0]
        if kind == "load":
            m, n = rng.choice(loads)
            out.append(f"    {m} {r()}, {addr(n, line)}\n")
        elif kind == "store":
            m, n = rng.choice(stores)
            out.append(f"    {m} {r()}, {addr(n, line)}\n")
        elif kind == "use":
            m, n = rng.choice(loads)
            d = r()
            out.append(f"    {m} {d}, {addr(n, line)}\n    {rng.choice(['add', 'xor', 'sub', 'mul'])} "
                       f"{r()}, {d}, {r()}\n")
        elif kind == "overwrite":           # the load's result is never read
            m, n = rng.choice(loads)
            d = r()
            out.append(f"    {m} {d}, {addr(n, line)}\n" + rng.choice(["", f"    add {r()}, {r()}, {r()}\n"])
                       + f"    addi {d}, x9, {rng.randint(-99, 99)}\n")
        elif kind == "burst":
            for _ in range(rng.randint(4, 9)):
                m, n = rng.choice(stores)
                out.append(f"    {m} {r()}, {addr(n)}\n")
        elif kind == "pair":                # store, then a load overlapping it
            ln = rng.choice(lines)
            off = rng.randrange(0, 32, 8)
            sm, sn = rng.choice(stores)
            lm, n = rng.choice(loads)
            base = f"x{bases[ln // WAY]}"
            out.append(f"    {sm} {r()}, {ln % WAY + off + rng.randrange(0, 8, sn)}({base})\n"
                       f"    {lm} {r()}, {ln % WAY + off + rng.randrange(0, 8, n)}({base})\n")
        elif kind == "atomic":
            m = rng.choice(AMOS)
            n = 8 if m.endswith(".d") else 4
            ln = rng.choice(lines)
            out.append(f"    addi x28, x{bases[ln // WAY]}, {ln % WAY + rng.randrange(0, 32, n)}\n"
                       f"    {m} {r()}, {r()}, (x28)\n")
        elif kind == "branch":
            m, n = rng.choice(loads)
            d = r()
            out.append(f"    {m} {d}, {addr(n, line)}\n    {rng.choice(['beq', 'bne', 'blt'])} {d}, {r()}, 1f\n"
                       f"    addi {r()}, {r()}, 1\n1:\n")
        elif kind == "fence_i":
            out.append("    fence.i\n")
        else:
            out.append(f"    addi {r()}, {r()}, {rng.randint(-99, 99)}\n" * rng.randint(1, 6))
    # the big array's first words are part of every program's signature sum
    return wrap("".join(out), rng)


def random_order(seed: int, length: int = 350, paged: dict | None = None) -> str:
    """Memory-order stress: loads, stores and atomics to a handful of
    doublewords, where many addresses and store data arrive late (from
    multiplies, divides or loads). Memory instructions become ready in any
    order and overlap all the time. Some accesses trap, some go to a device
    register; paged programs flush the TLB now and then."""
    rng = random.Random(seed)
    regs = [f"x{i}" for i in range(1, 9)]
    r = lambda: rng.choice(regs)  # noqa: E731
    # Bases: the array, four lines that share its cache set, and (paged) the
    # array again through an alias mapping. x24: device register (msip, reads 0)
    bases = [20, 21, 22, 23, 26, 9]            # (23: the alias)
    alias = alias_va("rw") - 0x8000_0000 if paged else 0
    out = [f"    li   x{i}, 0x{rng.getrandbits(64):016x}\n" for i in range(1, 9)]
    out.append(f"""    mv   x20, x19
    li   x9, {WAY}
    add  x21, x19, x9
    add  x22, x21, x9
    add  x26, x22, x9
    add  x9, x26, x9
    li   x23, {alias:#x}
    add  x23, x23, x19
    li   x24, 0x2000000
    li   x13, -1
    li   x14, 1
    addi x15, x19, 1024              # table of pointers to the bases
""" + "".join(f"    sd   x{b}, {8 * k}(x15)\n" for k, b in enumerate(bases)))
    # A few hot doublewords per base
    offs = [0, 8, 24, 32]
    loads = [("ld", 8), ("lw", 4), ("lwu", 4), ("lh", 2), ("lhu", 2), ("lb", 1), ("lbu", 1)]
    stores = [("sd", 8), ("sw", 4), ("sh", 2), ("sb", 1)]
    tmp = [f"x{i}" for i in (10, 11, 12, 16, 17, 18)]
    hot = rng.choice(offs)

    def base() -> str:
        """A register holding one of the bases, perhaps some cycles from now."""
        b = rng.choice([0, 0, 0, 0, 3, 3, 1, 2, 4, 5])
        kind = rng.choices(["now", "mul", "div", "load"], [45, 20, 15, 20])[0]
        if kind == "now":
            return f"x{bases[b]}"
        t = rng.choice(tmp)
        if kind == "mul":
            out.append(f"    mul  {t}, x{bases[b]}, x14\n" + f"    mul  {t}, {t}, x14\n" * rng.randint(0, 3))
        elif kind == "div":
            out.append(f"    li   {t}, {rng.getrandbits(rng.randint(1, 64)) | 1:#x}\n    divu {t}, {t}, {t}\n"
                       f"    addi {t}, {t}, -1\n    add  {t}, {t}, x{bases[b]}\n")
        else:
            out.append(f"    ld   {t}, {8 * b}(x15)\n")
        return t

    def addr(size: int) -> str:
        off = (hot if rng.random() < 0.6 else rng.choice(offs)) + rng.randrange(0, 8, size)
        b = base()
        return f"{off}({b})"

    for _ in range(length):
        if rng.random() < 0.08:
            hot = rng.choice(offs)
        kind = rng.choices(["load", "store", "use", "late data", "atomic", "branch", "device", "trap", "flush"],
                           [30, 32, 10, 10, 4, 6, 1.5, 1.5, 2 if paged else 0])[0]
        if kind == "load":
            m, n = rng.choice(loads)
            at = addr(n)
            out.append(f"    {m} {r()}, {at}\n")
        elif kind == "store":
            m, n = rng.choice(stores)
            at = addr(n)
            out.append(f"    {m} {r()}, {at}\n")
        elif kind == "use":
            out.append(f"    {rng.choice(['add', 'xor', 'sub', 'mul'])} {r()}, {r()}, {r()}\n")
        elif kind == "late data":
            d = r()
            m, n = rng.choice(stores)
            at = addr(n)
            out.append(f"    mul  {d}, {d}, x13\n    mul  {d}, {d}, {r()}\n    {m} {d}, {at}\n")
        elif kind == "atomic":
            m = rng.choice(AMOS)
            n = 8 if m.endswith(".d") else 4
            b = base()
            t = rng.choice(tmp)
            out.append(f"    addi {t}, {b}, {rng.choice(offs) + rng.randrange(0, 8, n)}\n"
                       f"    {m} {r()}, {r()}, ({t})\n")
        elif kind == "branch":
            m, n = rng.choice(loads)
            d = r()
            at = addr(n)
            sm, sn = rng.choice(stores)
            at2 = addr(sn)
            out.append(f"    {m} {d}, {at}\n    {rng.choice(['beq', 'bne', 'blt'])} {d}, {r()}, 1f\n"
                       f"    {sm} {r()}, {at2}\n1:\n")
        elif kind == "device":
            out.append(rng.choice(["    lw   {0}, 0(x24)\n", "    sw   x0, 0(x24)\n"]).format(r()))
        elif kind == "trap":
            m, off = rng.choice([("lw", 2), ("sd", 4), ("lh", 1), ("sw", 1)])
            b = base()
            out.append(f"    {m} {r()}, {off}({b})\n")
        else:
            out.append(rng.choice(["    sfence.vma\n", f"    sfence.vma {base()}\n"]))
    return wrap("".join(out), rng, paged=paged)


SHARED = (0x8010_0000, 0x8010_8000)                       # also written by the other core (peer.py)


def random_shared(seed: int, length: int = 500, lines: int = 3, fences: float = .06) -> str:
    """Whole words in a few lines that another core writes at the same time. Loads of the same bytes, one behind the other, whose
    addresses arrive in any order (from divides, multiplies, loads). Own stores and atomics there, each with a new value, FENCEs, and loads
    that push the lines out of the cache."""
    rng = random.Random(seed)
    regs = [f"x{i}" for i in range(6, 9)] + ["x10", "x11", "x12"]
    r = lambda: rng.choice(regs)  # noqa: E731
    out = [f"    li   x{i}, 0x{rng.getrandbits(64):016x}\n" for i in (6, 7, 8, 10, 11, 12)]
    # x20: the shared lines. x21: 1, x22: 4 KiB. x23, x24: x20, but late. x25: the next value to store
    out.append(f"    li   x20, {SHARED[0]:#x}\n    li   x21, 1\n    li   x22, {WAY}\n    mv   x23, x20\n    mv   x24, x20\n"
               f"    li   x25, 0x{rng.getrandbits(64) | 1:016x}\n    li   x26, 0x{rng.getrandbits(62) * 4 + 1:016x}\n")
    new = "    mul  x25, x25, x26\n    addi x25, x25, 77\n"
    hot = rng.randrange(4 * lines)

    def at(size: int) -> int:
        dw = hot if rng.random() < .6 else rng.randrange(4 * lines)
        return 8 * dw + rng.randrange(0, 8, size)

    load = lambda base: (lambda n: f"    {rng.choice({8: ['ld'], 4: ['lw', 'lwu']}[n])} {r()}, {at(n)}({base})\n")(rng.choice([8, 8, 4]))  # noqa: E731
    store = lambda base: (lambda n: f"{new}    {'sd' if n == 8 else 'sw'} x25, {at(n)}({base})\n")(rng.choice([8, 8, 4]))  # noqa: E731
    for _ in range(length):
        if rng.random() < .05:
            hot = rng.randrange(4 * lines)
        kind = rng.choices(["late", "loads", "store", "atomic", "lrsc", "fence", "evict", "line", "use", "device", "fence_i"], [22, 30, 14, 4, 2, 100 * fences, 8, 2, 8, 3, .3])[0]
        base = rng.choice(["x20", "x20", "x23", "x24"])
        if kind == "late":                                # an older access gets its address after younger ones
            b = rng.choice(["x23", "x24"])
            out.append(rng.choice([f"    div  {b}, x20, x21\n", f"    mul  {b}, x20, x21\n", f"    div  {b}, x20, x21\n    div  {b}, {b}, x21\n",
                                   f"    li   x28, {WAY * rng.randint(1, 7) + 32 * rng.randrange(lines)}\n    add  x28, x28, x20\n    ld   x28, 0(x28)\n    and  x28, x28, x0\n    add  {b}, x20, x28\n"]))
            out.append(rng.choice([load, load, load, store])(b) + "".join(load("x20") for _ in range(rng.randint(1, 4))))
        elif kind == "loads":
            out.append("".join(load(base) for _ in range(rng.randint(1, 3))))
        elif kind == "store":
            out.append(store(base) + (load(rng.choice(["x20", "x23"])) if rng.random() < .5 else ""))
        elif kind == "atomic":
            n = rng.choice([8, 4])
            out.append(f"{new}    addi x28, x20, {at(n)}\n    amoswap.{'wd'[n == 8]}{rng.choice(['', '.aq', '.rl', '.aqrl'])} {r()}, x25, (x28)\n")
        elif kind == "lrsc":
            n = rng.choice([8, 4])
            s = "wd"[n == 8]
            long = rng.random() < .4                      # longer than the line is protected for SC
            gap = "    div  x27, x26, x21\n" + "    div  x27, x27, x21\n" * 14 if long else rng.choice(["", "    div  x27, x27, x21\n"])
            out.append(f"{new}    addi x28, x20, {at(n)}\n1:  lr.{s} x27, (x28)\n{gap}    sc.{s} x27, x25, (x28)\n"
                       + ("" if long else rng.choice(["    bnez x27, 1b\n", ""])))
        elif kind == "fence":
            out.append(rng.choice([store, load, store])(base) + f"    {rng.choice(['fence rw,rw', 'fence r,r', 'fence w,r', 'fence r,rw', 'fence.tso', 'fence w,w', 'fence w,r'])}\n" + load("x20"))
        elif kind == "evict":                             # other lines of the same sets
            s = 32 * rng.randrange(lines)
            out.append("".join(f"    li   x28, {WAY * k + s}\n    add  x28, x28, x20\n    ld   {r()}, 0(x28)\n" for k in rng.sample(range(1, 8), rng.randint(1, 5))))
        elif kind == "line":                              # a whole line
            s = 32 * rng.randrange(lines)
            out.append(new + "".join(f"    sd   x{29 + k % 2}, {s + 8 * k}(x20)\n" if 0 else f"{new}    sd   x25, {s + 8 * k}(x20)\n" for k in range(4)))
        elif kind == "device":                            # as Linux unlocks: what the device was told comes before the lock is free
            out.append(f"{new}    li   x28, 0x2000000\n    ld   {r()}, {at(8)}(x20)\n    sw   x0, 0(x28)\n    {rng.choice(['fence orw,w', 'fence o,w', 'fence iorw,iorw'])}\n    sd   x25, {at(8)}(x20)\n" + load("x20"))
        elif kind == "use":
            out.append(f"    {rng.choice(['add', 'xor', 'mul'])} {r()}, {r()}, {r()}\n    bltu {r()}, {r()}, 1f\n" + load("x20") + "1:\n")
        else:
            out.append("    fence.i\n")
    return wrap("".join(out), rng)


def random_fetch(seed: int, jumps: int = 260, paged: dict | None = None, pages: int = 6) -> str:
    """I-cache stress: short blocks of code at the same places of `pages` pages (more
    lines per set than ways, if there are enough), visited in random order through a list of addresses. Some run on into the
    next line, some end with the page. Now and then a block is patched, then FENCE.I."""
    rng = random.Random(seed)
    slots = {0: 16, 64: 16, 128: 16, 4096 - 64: 8, 4096 - 32: 8}     # place: instructions that fit
    step = "    ld   x12, 0(x11)\n    addi x11, x11, 8\n    jr   x12\n"      # on to the next in the list
    code, n_blk = "", 0
    for _ in range(pages):
        code += "    .balign 4096\n"
        at = 0
        for place, room in slots.items():
            n = rng.randint(1, room - 3)
            code += (f"    .space {place - at}\n" if place > at else "") + f"blk{n_blk}:\n"
            code += f"    addi x{1 + n_blk % 8}, x{1 + n_blk % 8}, {n_blk + 1}\n"            # this one gets patched
            code += "".join(f"    {rng.choice(['add', 'xor', 'sub'])} x{rng.randint(1, 8)}, x{rng.randint(1, 8)}, "
                            f"x{rng.randint(1, 8)}\n" for _ in range(n - 1)) + step
            at = place + 4 * (n + 3)
            n_blk += 1
    visits, patches = [], []
    hot = rng.sample(range(n_blk), 6)
    for _ in range(jumps):
        if rng.random() < 0.15:
            hot = rng.sample(range(n_blk), rng.randint(2, 8))
        visits.append(f"blk{rng.choice(hot) if rng.random() < 0.7 else rng.randrange(n_blk)}")
        if rng.random() < 0.03:
            visits.append("twice")
        if rng.random() < 0.06:
            b = rng.choice(hot)
            reg = 1 + b % 8
            how = rng.choice(["patch", "patch", "evict"])
            # The old code is in the I$, and the new one runs at once
            visits += [f"blk{b}", how, f"blk{b}"]
            patches.append(f"blk{b}, {0x13 | reg << 7 | reg << 15 | rng.randrange(2048) << 20:#x}")    # addi
    body = "".join(f"    li   x{i}, 0x{rng.getrandbits(64):016x}\n" for i in range(1, 9)) + f"""
    .balign 8
    .option push
    .option norvc
    la   x11, visits
    la   x13, patches
    li   x17, 4095               # x18: a page of the big array, x17: 4096 (a cache way)
    add  x18, x19, x17
    not  x16, x17
    and  x18, x18, x16
    addi x17, x17, 1
{step}
patch:                               # x13: where to, what
    ld   x14, 0(x13)
    ld   x15, 8(x13)
    addi x13, x13, 16
    sw   x15, 0(x14)
    fence.i
{step}
evict:                               # the same, but the new code has left the D$, and the D$
    ld   x14, 0(x13)                 # is idle: FENCE.I is done sooner than the refill of the
                                     # I$ that is under way
    ld   x15, 8(x13)
    addi x13, x13, 16
    sw   x15, 0(x14)
    slli x14, x14, 52
    srli x14, x14, 57
    slli x14, x14, 5
    add  x14, x14, x18
""" + "    ld   x15, 0(x14)\n    add  x14, x14, x17\n" * 7 + "    and  x15, x15, x0\n    beqz x15, 1f\n    .balign 32\n1:\n" + "    nop\n" * 15 + f"""
    fence.i
{step}
    .balign 32
twice:                               # the second one finds nothing to write back,
    fence.i                          # but perhaps a refill still on its way
    fence.i
{step}
    .balign 8
visits:
""" + "".join(f"    .dword {v}\n" for v in visits + ["9f"]) + "patches:\n" + \
        "".join(f"    .dword {p}\n" for p in patches) + code + "    .balign 8\n9:\n    .option pop\n"
    return wrap(body, rng, paged=paged)


def random_device(seed: int, length: int = 160, paged: dict | None = None) -> str:
    """Buffers shared with a device that copies memory behind the caches, with the
    protocol that software has to follow, and nothing more: CLEAN before the device reads,
    INVAL or FLUSH before it writes, FENCE after waiting for it, FLUSH before a buffer is
    used through an uncached page. Seven buffers of four lines, all in the same cache sets.
    Loads and stores of every size go on around it. paged: with uncached pages (Svpbmt)."""
    rng = random.Random(seed)
    base = [21, 22, 23, 24, 18, 17, 16]                       # x20: the big array, page-aligned
    regs = [f"x{i}" for i in range(1, 9)]
    r = lambda: rng.choice(regs)  # noqa: E731
    loads = [("ld", 8), ("lw", 4), ("lwu", 4), ("lh", 2), ("lhu", 2), ("lb", 1), ("lbu", 1)]
    stores = [("sd", 8), ("sw", 4), ("sh", 2), ("sb", 1)]
    nc = alias_va("nc") - 0x8000_0000
    out = [f"    li   x{i}, 0x{rng.getrandbits(64):016x}\n" for i in range(1, 9)]
    out.append(f"    li   x9, {WAY - 1}\n    add  x20, x19, x9\n    not  x10, x9\n    and  x20, x20, x10\n"
               f"    addi x9, x9, 1\n    mv   x{base[0]}, x20\n" +
               "".join(f"    add  x{b}, x{a}, x9\n" for a, b in zip(base, base[1:])) +
               f"    li   x13, 0xF0002000\n    li   x15, {nc:#x}\n")
    dirty = [False] * 7                                       # lines may differ from memory
    uncached = [False] * 7

    def lines(b: int, op) -> None:
        for ln in rng.sample(range(4), 4):
            out.append(f"    addi x12, x{base[b]}, {32 * ln + rng.randrange(32)}\n    {cbo(op() if callable(op) else op, 'x12')}\n")

    def access(b: int, load: bool | None = None, atomic: bool = True) -> None:
        load = rng.random() < 0.55 if load is None else load
        m, n = rng.choice(loads if load else stores)
        off, reg = rng.randrange(0, 128, n), f"x{base[b]}"
        if uncached[b]:
            out.append(f"    add  x14, {reg}, x15\n")
            reg = "x14"
        elif atomic and not load and rng.random() < 0.15:
            m, n = rng.choice([("amoadd.d", 8), ("amoxor.w", 4), ("amoswap.d", 8)])
            m += ("", ".rl", "", ".aqrl", "")[len(out) % 5]
            out.append(f"    addi x12, {reg}, {off & -n}\n    {m} {r()}, {r()}, (x12)\n")
            dirty[b] = True
            return
        dirty[b] = dirty[b] or not load and not uncached[b]
        out.append(f"    {m} {r()}, {off}({reg})\n")

    for _ in range(length):
        kind = rng.choices(["access", "copy", "cbo", "type", "alu", "fence"], [60, 10, 8, 8 if paged else 0, 10, 4])[0]
        if kind == "access":
            access(rng.randrange(7))
        elif kind == "alu":
            out.append(f"    {rng.choice(['add', 'xor', 'mul', 'sub'])} {r()}, {r()}, {r()}\n")
        elif kind == "fence":
            out.append(f"    {rng.choice(['fence', 'fence r, rw', 'fence rw, w', 'fence.tso'])}\n")
        elif kind == "cbo":                                   # allowed at any time
            b = rng.randrange(7)
            out.append(f"    addi x12, x{base[b]}, {rng.randrange(128)}\n    {cbo(rng.choice([1, 2]), 'x12')}\n")
        elif kind == "type":
            b = rng.randrange(7)
            if not uncached[b]:                               # nothing may stay in the cache
                lines(b, 2)
                dirty[b], uncached[b] = False, True
            else:
                out.append("    fence\n")
                if rng.random() < 0.5:
                    lines(b, lambda: rng.choice([0, 2]))
                uncached[b] = False
        else:
            src, dst = rng.sample(range(7), 2)
            if not uncached[src] and dirty[src]:
                lines(src, lambda: rng.choice([1, 2]))
                dirty[src] = False
            if not uncached[dst]:                             # (what is in it gets overwritten: INVAL will do)
                lines(dst, lambda: rng.choice([0, 0, 2]))
                dirty[dst] = False
            parts = [f"    sd   x{base[src]}, 0(x13)\n", f"    sd   x{base[dst]}, 8(x13)\n"]
            rng.shuffle(parts)
            if rng.random() < 0.5:
                parts.insert(0, "    fence w, o\n")
            out.extend(parts + ["    li   x12, 16\n    sd   x12, 16(x13)\n"])
            for _ in range(rng.randint(0, 6)):                # meanwhile: the other buffers; reading the source
                b = rng.randrange(7)
                if b not in (src, dst):
                    access(b)
                elif b == src and not uncached[b]:
                    access(b, load=True)
            out.append(f"    ld   {r()}, 24(x13)\n    {rng.choice(['fence', 'fence i, r', 'fence ir, ir'])}\n")
            if rng.random() < 0.4 and not uncached[dst]:
                lines(dst, lambda: rng.choice([0, 2]))
            for _ in range(rng.randint(0, 4)):                # the new data, at once
                access(dst, load=True)
    out.append("    fence\n")
    for b in range(7):
        if uncached[b]:
            lines(b, 2)
    if paged:
        paged = {"menvcfg": MENV_PBMTE | ENV_CBCFE | rng.choice([ENV_FLUSH, ENV_INVAL]),
                 "senvcfg": ENV_CBCFE | rng.choice([ENV_FLUSH, ENV_INVAL]), **paged}
    return wrap("".join(out), rng, paged=paged)


# ---------------------------------------------------------------------------
# Stress: something abandoned is still under way when something special starts
# ---------------------------------------------------------------------------
STRESS_PAGES = 24                                         # data pages: three times the D-TLB
STRESS_FAR = 0x2_0000_0000                                # everything again, this much higher (root[10])


# Delegated exceptions: like the M-mode handler, but in S mode, so its own accesses are translated.
# (An M-mode interrupt may come in the middle.)
_STRESS_S_HANDLER = """
    .align 2
s_handler:
    sd   x29, -24(x31)
    sd   x28, -32(x31)
    csrr x29, scause
    add  x27, x27, x29
    slli x27, x27, 3
    csrr x28, stval
    xor  x27, x27, x28
    csrr x28, sstatus
    xor  x27, x27, x28
    csrr x28, sepc
    sub  x27, x27, x28
    addi x29, x29, -1            # fetch faults: resume at x1
    beqz x29, 1f
    addi x29, x29, -11
    beqz x29, 1f
    lhu  x29, 0(x28)
    andi x29, x29, 3
    addi x29, x29, -3
    seqz x29, x29
    slli x29, x29, 1
    addi x29, x29, 2
    add  x28, x28, x29
2:  csrw sepc, x28
    ld   x28, -32(x31)
    ld   x29, -24(x31)
    sret
1:  mv   x28, x1
    j    2b
"""


def random_stress(seed: int, blocks: int = 60, rounds: int = 2, slow: bool = False) -> str:
    """Paged (S or U mode) programs for tests/stress. Each block: translations and page-table lines
    thrown out, a branch that depends on something slow, and on both sides of it whatever is awkward
    to have under way or to start beside something else: loads and stores that need a walk,
    atomics, device and uncached accesses, CBOs, fences, FENCE.I behind patched code, SFENCE.VMA and
    satp writes, page-table changes, faults, CSRs, FP. Lines are picked so that data and page-table entries
    fight for the same cache sets. Interrupts as usual. slow: for a slow memory (fewer interrupts).

    x1..x10 data, x11 = 1, x12 = STRESS_FAR, x13..x15 and x30 scratch, x16 the data pages + 2 KiB, x17 their page-table
    entries, x18 the pages that get remapped (behind the data pages), x20 the page tables, x21 CLINT, x22 UART,
    x23 uncached memory, x24 the two values of satp (XOR), x26 rounds."""
    rng = random.Random(seed)
    mode = rng.choice("SSSU")
    pages, remap = STRESS_PAGES, 8
    offs = [rng.choice([8 * rng.randrange(-256, 256), 8 * rng.randrange(0, 4), 8 * rng.randrange(0, 32)]) for _ in range(5)]
    items, slots, labels = [], 4, iter(range(10 ** 6))
    rd = lambda: f"x{rng.randint(1, 10)}"  # noqa: E731
    favourites = [rng.randrange(pages) for _ in range(3)]
    # (some programs concentrate on a few kinds)
    taste = [rng.choice([0.2, 1, 1, 1, 3, 8]) for _ in range(40)]

    def address(size: int = 8, kinds: str = "ppppfr") -> str:
        """x14 = an address in one of the pages: near, far, remapped."""
        k = rng.choice(kinds)
        off = rng.choice(offs) + rng.randrange(0, 8, size)
        page = rng.choice(favourites) if rng.random() < 0.3 else rng.randrange(pages)
        if k == "r":
            page = pages + rng.randrange(remap)
        asm = f"lui x14, {page}\n    add x14, x14, x16\n"
        if k == "f":
            asm += "    add x14, x14, x12\n"
        return asm + f"    addi x14, x14, {min(off, 2047)}\n    "

    def pte_line() -> str:
        """x15 = a page-table entry that matters."""
        return rng.choice([f"addi x15, x17, {8 * rng.randrange(pages + remap)}", f"addi x15, x17, {8 * rng.randrange(pages + remap)}",
                           "addi x15, x20, 16", "addi x15, x20, 80",
                           "lui x15, 1\n    add x15, x15, x20", "lui x15, 3\n    add x15, x15, x20"])

    def patch() -> str:
        """New code in a slot (it may straddle two blocks), FENCE.I, and into it."""
        k = rng.randrange(slots)
        n = rng.randint(-2000, 2000)
        inst = rng.choice([(n & 0xFFF) << 20 | 5 << 15 | 5 << 7 | 0x13,           # addi x5, x5, n
                           (n & 0xFFF) << 20 | 6 << 15 | 4 << 12 | 6 << 7 | 0x13,  # xori x6, x6, n
                           0x0080006F, 0x0080006F, 0x00000463,                      # j .+8; beq x0, x0, .+8
                           0x0000A011 | 0x00010000 | 0,                              # c.j .+4; c.nop
                           0x00010285, 0x02850001, 0x000F0067])                      # c.addi + c.nop, c.nop + c.addi, jr x30
        call = rng.choice([f"jal x30, smc{k}",
                           f"la x15, smc{k}\n    add.uw x15, x15, x0\n    add x15, x15, x12\n    jalr x30, 0(x15)"])
        before = f"jal x30, smc{k}\n    " if rng.random() < 0.5 else ""
        between = "\n    ".join([""] + [op(simple=True) for _ in range(rng.randint(0, 2))]) if rng.random() < 0.5 else ""
        return (f"{before}la x15, smc{k}\n    li x14, {inst:#x}\n    sh x14, 0(x15)\n    srli x14, x14, 16\n    sh x14, 2(x15)"
                f"{between}\n    fence.i\n    {call}")

    def remap_pte() -> str:
        k = rng.randrange(remap)
        to = 0x80100 + rng.randrange(pages)
        flags = rng.choice([0xCF, 0xCF, 0xCF, 0xCF, 0xC3, 0x4F, 0x8F, 0, 0xC4]) | (PTE_U if mode == "U" else 0)
        near = f"lui x15, {pages + k}\n    add x15, x15, x16\n    "
        fence = rng.choice(["sfence.vma", f"{near}sfence.vma x15"])
        after = f"\n    {near}ld {rd()}, {rng.choice(offs)}(x15)" if rng.random() < 0.6 else ""
        before = f"{near}ld {rd()}, {rng.choice(offs)}(x15)\n    " if rng.random() < 0.4 else ""
        return f"{before}li x14, {to << 10 | flags:#x}\n    sd x14, {8 * (pages + k)}(x17)\n    {fence}{after}"

    def op(simple: bool = False) -> str:
        names = ["load", "store", "amo", "amo_near", "lrsc", "device", "uart", "uncached", "cbo", "cbo_pte", "alu", "muldiv", "fp",
                 "fault", "fp_mem", "near", "chain"]
        w = [14, 8, 5, 4, 3, 4, 3, 5, 3, 3, 5, 3, 4, 3, 3, 4, 3]
        if not simple:
            names += ["fence", "fence_i", "sfence", "csr", "alias", "fetch_fault", "satp", "remap", "patch", "hop", "illegal", "branch",
                      "irq", "indirect", "pte_amo", "fp_state"]
            w += [4, 3, 5, 4, 4, 2, 2, 4, 4, 3, 1, 4, 1, 2, 2, 1]
        w = [a * t for a, t in zip(w, taste)]
        if mode == "U":                                       # (these only trap)
            for n in ("sfence", "csr"):
                if n in names:
                    w[names.index(n)] *= 0.3
            for n in ("satp", "remap"):
                if n in names:
                    w[names.index(n)] = 0
        kind = rng.choices(names, w)[0]
        if kind == "load":
            m, n = rng.choice([("ld", 8), ("ld", 8), ("lw", 4), ("lwu", 4), ("lh", 2), ("lbu", 1)])
            return address(n) + f"{m} {rd()}, 0(x14)"
        if kind == "store":
            m, n = rng.choice([("sd", 8), ("sd", 8), ("sw", 4), ("sh", 2), ("sb", 1)])
            return address(n) + f"{m} {rd()}, 0(x14)"
        if kind == "near":
            return rng.choice([f"ld {rd()}, {8 * rng.randrange(8)}(x31)", f"sd {rd()}, {8 * rng.randrange(8)}(x31)",
                               f"sw {rd()}, {4 * rng.randrange(16)}(x31)"])
        if kind == "chain":                                   # the address comes from memory
            return (f"ld x14, {8 * rng.randrange(8)}(x31)\n    andi x14, x14, 15\n    slli x14, x14, 12\n    add x14, x14, x16\n"
                    f"    {rng.choice(['ld', 'sd'])} {rd()}, {rng.choice(offs)}(x14)")
        if kind in ("amo", "amo_near"):
            m = rng.choice(AMOS)
            where = f"addi x14, x31, {8 * rng.randrange(8)}\n    " if kind == "amo_near" else address(8)
            return where + f"{m} {rd()}, {rd()}, (x14)"
        if kind == "pte_amo":                                 # (changes nothing)
            return f"addi x15, x17, {8 * rng.randrange(pages)}\n    amoor.d {rd()}, x0, (x15)"
        if kind == "lrsc":
            t = rng.choice("wd")
            mid = rng.choice(["", f"add {rd()}, {rd()}, x11\n    ", f"ld {rd()}, 0(x31)\n    "])
            return address(8) + f"lr.{t} {rd()}, (x14)\n    {mid}sc.{t} {rd()}, {rd()}, (x14)"
        if kind == "device":
            return rng.choice([f"ld {rd()}, 0(x21)", f"lw {rd()}, 0(x21)", f"lbu {rd()}, 56(x22)", f"sb {rd()}, 56(x22)"])
        if kind == "uart":                                    # takes a byte out
            return f"lbu {rd()}, 0(x22)"
        if kind == "uncached":
            return uncached(4096 * rng.randrange(3) + 8 * rng.randrange(4))
        if kind == "cbo":
            return address(8) + cbo(rng.choice([0, 1, 2, 2]), "x14")
        if kind == "cbo_pte":
            return pte_line() + "\n    " + cbo(2, "x15")
        if kind == "alu":
            return "\n    ".join(f"{rng.choice(['add', 'xor', 'sub', 'sh1add', 'rol'])} {rd()}, {rd()}, {rd()}" for _ in range(rng.randint(1, 5)))
        if kind == "muldiv":
            return f"{rng.choice(MULDIV + MULDIVW)} {rd()}, {rd()}, {rd()}"
        if kind == "fp":
            return "\n    ".join(fp_op(rng, rd) for _ in range(rng.randint(1, 3)))
        if kind == "fp_mem":
            return address(8) + rng.choice([f"fld f{rng.randrange(32)}, 0(x14)", f"fsd f{rng.randrange(32)}, 0(x14)", f"flw f{rng.randrange(32)}, 4(x14)"])
        if kind == "fault":
            return rng.choice([f"addi x14, x31, {rng.randint(1, 3)}\n    {rng.choice(['ld', 'sd', 'lw'])} {rd()}, 0(x14)",
                               f"li x14, {rng.choice([0x1_0000_0000, 0x3_0000_0000, 1 << 45, 0x8020_0000])}\n    {rng.choice(['ld', 'sd'])} {rd()}, 0(x14)",
                               f"amoadd.w {rd()}, {rd()}, (x21)"])
        if kind == "alias":
            k = rng.choice([n for n, *_ in ALIAS_KINDS if n not in ("nc", "io")])
            return (f"li x14, {alias_va(k) - 0x8000_0000 + 0x800}\n    add x14, x14, x16\n    lui x15, {rng.randrange(pages)}\n    add x14, x14, x15\n"
                    f"    {rng.choice(['ld', 'ld', 'sd', 'lbu'])} {rd()}, {rng.choice(offs)}(x14)")
        if kind == "fence":
            return rng.choice(["fence", "fence", "fence r, r", "fence w, r", "fence.tso"])
        if kind == "fence_i":
            return "fence.i"
        if kind == "sfence":
            return rng.choice(["sfence.vma", "sfence.vma", "sfence.vma x16", "sfence.vma x0, x5"])
        if kind == "csr":
            return rng.choice([f"csrrw {rd()}, sscratch, {rd()}", f"csrr {rd()}, sstatus", f"csrr {rd()}, instret", f"csrrs {rd()}, fflags, x0",
                               f"csrwi frm, {rng.randrange(5)}", f"csrrw {rd()}, fflags, {rd()}",
                               f"lui x15, {rng.choice(['0x40', '0x80', '0xC0'])}\n    {rng.choice(['csrs', 'csrc'])} sstatus, x15"])
        if kind == "fp_state":
            return fp_item(rng, "fp_state", rd, {"mode": mode}, False).replace("x28", "x15")
        if kind == "fetch_fault":
            t = rng.choice([alias_va("rw"), alias_va("other_u_x") + 0x100, 0x1_0000_0000, 1 << 45, 0x200_4000, 0xF000_1000])
            return f"li x15, {t}\n    jalr x1, 0(x15)"
        if kind == "satp":
            return f"csrr x15, satp\n    xor x15, x15, x24\n    csrw satp, x15{rng.choice(['', chr(10) + '    sfence.vma'])}"
        if kind == "remap":
            return remap_pte()
        if kind == "patch":
            return patch()
        if kind == "hop":                                     # on in the other copy of the program: I-TLB misses
            n = next(labels)
            return (f"la x15, H{n}\n    add.uw x15, x15, x0\n" + ("    add x15, x15, x12\n" if rng.random() < 0.6 else "") +
                    f"    jr x15\n    ld {rd()}, 0(x31)\nH{n}:")
        if kind == "illegal":
            return rng.choice([".word 0", "mret", f"csrr {rd()}, mstatus", "ebreak"] + ["wfi"] * (2 if mode == "S" else 0))
        if kind == "branch":
            n = next(labels)
            return (f"{rng.choice(['beq', 'bne', 'bltu', 'bge'])} {rd()}, {rd()}, B{n}\n    " +
                    rng.choice([address(8) + f"ld {rd()}, 0(x14)", f"add {rd()}, {rd()}, {rd()}", f"amoadd.d {rd()}, x11, (x31)"]) + f"\nB{n}:")
        if kind == "irq":
            return f"li x15, 0x2000000\n    sw x11, 0(x15)"
        n = next(labels)                                      # indirect: one of two targets
        r = rd()
        return (f"la x15, I{n}\n    andi x14, {r}, 1\n    sh3add x15, x14, x15\n    jr x15\n    .balign 8\n    .option push\n    .option norvc\n"
                f"I{n}:  addi {rd()}, {rd()}, 1\n    j 7f\n    ld {rd()}, 0(x31)\n    addi {rd()}, {rd()}, 2\n7:\n    .option pop")

    def uncached(off: int) -> str:
        via = 0x20_0000 if rng.random() < 0.3 else 0          # the page "io" instead of "nc"
        access = rng.choice([f"ld {rd()}", f"ld {rd()}", f"lw {rd()}", f"sd {rd()}", f"sw {rd()}", "fld f1", "fsd f2"])
        return f"li x14, {off + via}\n    add x14, x14, x23\n    " + \
            (f"amoadd.d {rd()}, {rd()}, (x14)" if rng.random() < 0.05 else f"{access}, 0(x14)")

    def slow_value() -> str:
        """x13 = a bit that is known late."""
        bit = rng.randrange(8)
        src = rng.choice([address(8, "ppf") + "ld x13, 0(x14)", address(8, "ppf") + "ld x13, 0(x14)", f"ld x13, {8 * rng.randrange(8)}(x31)",
                          f"divu x13, {rd()}, x26\n" + "    divu x13, x13, x11\n" * rng.randint(0, 2), f"mv x13, {rd()}",
                          f"fdiv.d f1, f{rng.randrange(8)}, f2\n    fmv.x.d x13, f1", f"amoadd.d x13, x11, (x31)",
                          f"mul x13, {rd()}, {rd()}\n    mul x13, x13, {rd()}"])
        return f"{src}\n" + "    addi x13, x13, 1\n" * rng.choice([0, 0, 1, 3, rng.randrange(30)]) + f"    andi x13, x13, {1 << bit}"

    for b in range(blocks):
        prep = []
        if rng.random() < 0.5:
            prep.append("sfence.vma")
        for _ in range(rng.choice([0, 0, 1, 1, 2])):
            prep.append(pte_line() + "\n    " + cbo(2, "x15"))
        if rng.random() < 0.3:
            prep.append("fence")
        rng.shuffle(prep)
        side = lambda n: [op() for _ in range(rng.randint(1, n))]  # noqa: E731
        if rng.random() < 0.6:                                # the wrong path starts with something that takes long
            first = [address(8) + rng.choice([f"ld {rd()}, 0(x14)", f"ld {rd()}, 0(x14)", f"sd {rd()}, 0(x14)"])]
        else:
            first = []
        # (the predictor starts with "not taken", so the wrong path is mostly the one behind the branch)
        items += prep + [slow_value() + f"\n    {rng.choice(['beqz', 'bnez', 'bnez'])} x13, T{b}"] + first + side(3)
        if rng.random() < 0.3:
            items.append(".balign 32")
        items.append(f"T{b}:")
        items += side(3)

    init = "".join(f"    li   x{i}, 0x{rng.getrandbits(64):016x}\n" for i in range(1, 11)) + f"""
    li   x11, 1
    li   x12, {STRESS_FAR:#x}
    li   x16, 0x80100800
    la   x20, pt_root
    li   x15, 10240
    add  x17, x20, x15
    li   x21, 0x2004000
    li   x22, 0xF0001000
    li   x23, {alias_va("nc") + 0x18_0000:#x}
    li   x18, {0x8010_0800 + (pages << 12):#x}
    ld   x15, 16(x20)                       # root[10]: all of it again, far away
    sd   x15, 80(x20)
    li   x14, 0x801C0000                    # a second set of tables: there, neighbouring far pages change places
    li   x26, 16
1:  ld   x15, 0(x20)
    sd   x15, 0(x14)
    addi x20, x20, 8
    addi x14, x14, 8
    addi x26, x26, -1
    bnez x26, 1b
    la   x20, pt_root
    li   x14, 0x801C0000
    li   x15, {0x801C1 << 10 | 1:#x}
    sd   x15, 80(x14)
    li   x15, {0x801C2 << 10 | 1:#x}
    lui  x13, 1
    add  x14, x14, x13
    sd   x15, 0(x14)
    add  x14, x14, x13
    lui  x15, 2
    add  x13, x20, x15
    li   x26, 256
2:  ld   x15, 0(x13)
    sd   x15, 0(x14)
    addi x30, x13, 2040
    ld   x15, 8(x30)
    xori x30, x14, 8
    addi x30, x30, 2040
    sd   x15, 8(x30)
    addi x13, x13, 8
    addi x14, x14, 8
    addi x26, x26, -1
    bnez x26, 2b
    li   x24, 0x801C0
    srli x15, x20, 12
    xor  x24, x24, x15
    li   x13, {pages}                       # random data
    mv   x14, x16
    li   x15, {rng.getrandbits(63) | 1:#x}
3:
""" + "".join(f"    sd   x15, {o}(x14)\n    slli x30, x15, 13\n    xor  x15, x15, x30\n    srli x30, x15, 7\n    xor  x15, x15, x30\n"
              f"    slli x30, x15, 17\n    xor  x15, x15, x30\n" for o in sorted(set(offs))) + """    lui  x30, 1
    add  x14, x14, x30
    addi x13, x13, -1
    bnez x13, 3b
    li   x15, 0x07                          # UART: FIFOs on, loop, 16 bytes
    sb   x15, 16(x22)
    li   x15, 0x10
    sb   x15, 32(x22)
""" + "".join(f"    li   x15, {rng.randrange(1, 256)}\n    sb   x15, 0(x22)\n" for _ in range(14)) + "    ld   x15, 0(x21)\n" * 4 + f"""
    li   x26, {rounds}
again:
"""
    body = init + "".join(f"    {i}\n" for i in items) + f"""
    addi x26, x26, -1
    beqz x26, 4f
    la   x15, again
    jr   x15
4:  la   x15, 5f                            # back to where the addresses are the physical ones
    add.uw x15, x15, x0
    jr   x15
5:  li   x13, {pages}                       # what is in memory now
    mv   x14, x16
6:
""" + "".join(f"    ld   x{1 + k % 10}, {o & -8}(x14)\n" for k, o in enumerate(sorted(set(offs)))) + """    lui  x30, 1
    add  x14, x14, x30
    addi x13, x13, -1
    bnez x13, 6b
    j    8f
    .balign 32
""" + "".join(f"    .balign 32\n" + "    c.nop\n" * rng.choice([0, 1, 6, 7, 7, 15, 15]) +
              f"smc{k}:\n    .option push\n    .option norvc\n    addi x5, x5, 1\n    addi x6, x6, 3\n    addi x7, x7, 5\n    jr x30\n    .option pop\n"
              for k in range(slots)) + "8:\n"
    # S mode: some exceptions to a handler that runs under Sv39 itself
    medeleg = (rng.getrandbits(16) & 0xB0FE if rng.random() < 0.7 else 0) if mode == "S" else 0
    irq = {"timer_first": rng.randrange(3000, 9000), "external": True, "software": True}
    # (a quarter of the programs may not use some of the CBOs: they trap)
    env = random.Random(f"envcfg {seed}")
    cbos = [env.choice([0, ENV_CBCFE, ENV_FLUSH]) if env.random() < 0.2 else ENV_CBCFE | ENV_FLUSH for _ in range(2)]
    asm = wrap(body, rng, irq=irq, fp=True,
               paged={"mode": mode, "pages": "4k", "medeleg": medeleg, "menvcfg": MENV_PBMTE | cbos[0], "senvcfg": cbos[1]})
    step = rng.choice([1500, 3000, 9000]) if slow else rng.choice([200, 400, 1000, 4000])
    for old, new in [(f"addi x29, x29, {TIMER_STEP}\n", f"li   x28, {step}\n    add  x29, x29, x28\n    lui  x28, 0x2004\n"),
                     ("lhu  x29, 0(x28)", "add.uw x29, x28, x0\n    lhu  x29, 0(x29)"),     # (from the far copy)
                     (f"li   x29, {BIG_BYTES // 8} ", "li   x29, 8 "),
                     ("    csrw mtvec, x29\n", "    csrw mtvec, x29\n    li   x25, 0\n    li   x27, 0\n    li   x28, 0\n    li   x30, 0\n"
                      "    la   x29, s_handler\n    csrw stvec, x29\n"),
                     ("save:\n    .dword 0, 0 ", "save:\n    .dword 0, 0, 0, 0 "),
                     ("    .data\n", _STRESS_S_HANDLER + "    .data\n")]:
        assert asm.count(old) == 1, old
        asm = asm.replace(old, new)
    return asm
