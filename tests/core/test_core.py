"""Core-level tests for the pipeline.

1. Directed hazard / trap / CSR / interrupt programs - RTL vs reference ISS
2. Random programs (with and without interrupts)     - RTL vs reference ISS
3. Cycle-exact timing checks                         - stalls, penalties, BPU

The RTL runs first; every interrupt it takes is recorded as
(cause, mepc, minstret) and replayed into the ISS, which must then produce
the same SIGOUT stream and the same trap sequence.
"""

from __future__ import annotations

import os
import random
import sys
from collections import Counter
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))
sys.path.insert(0, str(HERE))

import programs  # noqa: E402
import sim  # noqa: E402
from commit_check import check_commits  # noqa: E402
from iss import RV64  # noqa: E402

WORK = sim.BUILD / "core"
N_RANDOM = int(os.environ.get("N_RANDOM", "40"))
N_RANDOM_PAGED = int(os.environ.get("N_RANDOM_PAGED", "16"))
N_MEMORY = int(os.environ.get("N_MEMORY", "18"))
N_FETCH = int(os.environ.get("N_FETCH", "12"))
WAY = programs.WAY                       # bytes per cache way
N_RANDOM_IRQ = int(os.environ.get("N_RANDOM_IRQ", "20"))
IRQ_BIT = 1 << 63
M64 = (1 << 64) - 1


def div_stall(a: int, b: int, signed: bool = True) -> int:
    """Cycles a DIV/REM holds EX beyond one: 1 + ceil(bits(|a|) / 2)."""
    if b == 0:
        return 1
    if signed and a >> 63:
        a = (-a) & M64
    return 1 + (a.bit_length() + 1) // 2


# Exact cycle counts, and monitors that look inside the in-order pipeline.
# test_ooo.py has the counterparts for the out-of-order core.
in_order_only = pytest.mark.skipif(sim.OOO, reason="in-order core only")


def check_vs_iss(name: str, asm: str, min_traps: int = 0, min_irqs: int = 0,
                 ext_irq: dict | None = None, max_cycles: int = 1_000_000,
                 ignore_words: tuple[int, ...] = (), mem_maxlat: int | None = None,
                 bp_check: bool = False, mem_check: bool = False, mem_minlat: int = 0,
                 fp: bool = False) -> dict:
    hex_file, image = programs.build(name, asm, WORK / name, fp)
    res = sim.run_program(name, hex_file, WORK / name, expect_tohost=1,
                          ext_irq=ext_irq, max_cycles=max_cycles, mem_maxlat=mem_maxlat,
                          commit_log=True, bp_check=bp_check, mem_check=mem_check,
                          mem_minlat=mem_minlat)
    irqs = [tuple(t) for t in res["traps"] if t[0] & IRQ_BIT]
    # The ISS checks every commit against the RTL's log as it runs, and
    # stops at the first difference with the surrounding commits
    iss = check_commits(name, image, res, fpu=fp or None)
    ref = iss.result

    rtl_traps = [(c, pc) for c, pc, _ in res["traps"]]
    iss_traps = [(c, pc) for pc, c, _ in ref.traps]
    assert rtl_traps == iss_traps, (f"trap sequence differs from ISS\n"
                                    f"  RTL {rtl_traps[:8]}\n  ISS {iss_traps[:8]}")
    got = [0 if i in ignore_words else w for i, w in enumerate(res["signature"])]
    exp = [0 if i in ignore_words else w for i, w in enumerate(ref.signature)]
    if got != exp:
        diff = [(i, hex(g), hex(e)) for i, (g, e) in enumerate(zip(got, exp)) if g != e]
        raise AssertionError(f"{name}: signature differs from ISS at "
                             f"(word, rtl, iss) {diff[:6]}")
    assert res["uart"] == iss.uart.sent, f"{name}: sent {bytes(res['uart'])}, expected {bytes(iss.uart.sent)}"
    # Every instruction leaving WB must be one the ISS completed (trapped
    # instructions must not reach WB)
    assert res["instret"] == ref.retired, \
        f"{name}: {res['instret']} instructions reached WB, ISS completed {ref.retired}"
    assert len(res["traps"]) >= min_traps, f"{name}: expected >= {min_traps} traps"
    assert len(irqs) >= min_irqs, f"{name}: expected >= {min_irqs} interrupts, got {len(irqs)}"
    return res


no_l2 = pytest.mark.skipif(sim.L2, reason="for a slow memory right behind the first-level caches")


# ---------------------------------------------------------------------------
# 1. Directed programs
# ---------------------------------------------------------------------------
# (parcels of the block in front of the loop, instructions in front of the jump)
_STRAYS = [(0, k) for k in range(8)] + [(6, 0), (6, 1), (5, 2), (2, 5), (5, 1), (4, 2)]
DIRECTED = {
    # ---------------------------------------------------------------- RV32I
    "fwd_alu": """
        li   x1, 5
        addi x2, x1, 1          # EX/MEM -> rs1
        add  x3, x2, x1         # EX/MEM -> rs1, MEM/WB -> rs2
        sub  x4, x1, x3
        add  x5, x4, x4         # same reg on both operands
        add  x5, x5, x5
        add  x5, x5, x5
    """,
    "fwd_priority": """
        li   x1, 1
        li   x1, 2
        li   x1, 3
        add  x2, x1, x0         # must see 3
        addi x1, x0, 10
        addi x1, x1, 1
        addi x1, x1, 1
        mv   x3, x1             # must see 12
    """,
    "fwd_x0": """
        li   x1, 7
        addi x0, x1, 100
        add  x2, x0, x0
        lw   x0, 0(x31)
        add  x3, x0, x1
    """,
    "load_use": """
        lw   x1, 0(x31)
        addi x2, x1, 1
        lw   x3, 4(x31)
        add  x4, x0, x3
        lw   x5, 8(x31)
        sw   x5, 12(x31)
        lw   x6, 12(x31)
        lw   x7, 16(x31)
        nop
        add  x8, x7, x7
        lw   x9, 20(x31)
        lw   x9, 24(x31)
        add  x10, x9, x0
    """,
    "subword": """
        li   x1, 0x89ABCDEF
        sw   x1, 32(x31)
        sb   x0, 33(x31)
        sh   x1, 34(x31)
        lb   x2, 32(x31)
        lbu  x3, 32(x31)
        lh   x4, 34(x31)
        lhu  x5, 34(x31)
        lb   x6, 35(x31)
        lw   x7, 32(x31)
    """,
    "branch_flush": """
        li   x1, 3
        li   x2, 3
        beq  x1, x2, 1f
        li   x3, 0xBAD
        li   x4, 0xBAD
1:      addi x5, x5, 1
        lw   x6, 0(x31)
        bne  x6, x0, 2f
        li   x7, 0xBAD
2:      bltu x0, x1, 3f
        sw   x1, 0(x31)
3:      bge  x0, x1, 4f
        addi x8, x0, 8
4:      nop
    """,
    "jumps": """
        jal  x1, 1f
        li   x2, 0xBAD
1:      auipc x3, 0
        la   x4, 2f
        jalr x5, 1(x4)
        li   x6, 0xBAD
2:      la   x7, func
        jalr x1, 0(x7)
        addi x9, x8, 1
        j    3f
func:   li   x8, 42
        ret
3:      jal  x0, 4f
4:      nop
    """,
    "branch_chain": """
        beq  x0, x0, 1f
        li   x1, 0xBAD
1:      beq  x0, x0, 2f
        li   x2, 0xBAD
2:      jal  x3, 3f
3:      jal  x4, 4f
4:      li   x5, 5
        li   x6, 2
5:      addi x6, x6, -1
        addi x7, x7, 1
        bnez x6, 5b
    """,
    # ------------------------------------------------------------ RV64
    "rv64_beyond_pa": """
        li   x5, 1               # loads / stores / AMOs above the 32-bit
        slli x5, x5, 32          # physical space: access faults 5 / 7
        add  x5, x5, x31
        ld   x6, 0(x5)
        sw   x6, 0(x5)
        lw   x7, -8(x0)
        amoadd.d x8, x6, (x5)
        li   x10, -4096
        sb   x6, 0(x10)
        lr.d x9, (x5)
    """,
    "rv64_fetch_fault": """
        li   x5, 1               # fetch above 4 GiB, then from the top of
        slli x5, x5, 33          # the space (sign-extended), then a
        jalr x1, 0(x5)           # predicted-taken repeat of the same jump
        addi x6, x6, 1
        li   x5, -16
        jalr x1, 0(x5)
        addi x6, x6, 1
        li   x7, 3
        li   x5, 1
        slli x5, x5, 32
        addi x5, x5, 2           # also a 2-aligned (RVC) target
1:      jalr x1, 0(x5)
        addi x7, x7, -1
        bnez x7, 1b
    """,
    "rv64_words": """
        li   x1, 0x7FFFFFFF
        addiw x2, x1, 1          # wraps to -2^31, sign-extended
        addw x3, x1, x1
        subw x4, x0, x2
        li   x5, 0x123456789ABCDEF0
        sllw x6, x5, x5
        srlw x7, x5, x5
        sraw x8, x5, x5
        slliw x9, x5, 31
        srliw x10, x5, 0
        sraiw x11, x5, 31
        lwu  x12, 0(x31)
        sd   x5, 8(x31)
        lwu  x13, 12(x31)
        lw   x14, 12(x31)
        ld   x15, 8(x31)
        mulw x16, x5, x5
        divw x17, x5, x1
        remuw x18, x5, x1
        divuw x3, x0, x0         # by zero: all ones
        add.uw x20, x5, x1
        slli.uw x21, x5, 7
        zext.w x22, x5
        clzw x23, x0
        rolw x24, x5, x5
        c.addiw x2, -1
        mv   x8, x5
        mv   x9, x1
        c.addw x8, x9
        c.subw x9, x8
    """,
    "load_jalr": """
        la   x1, 1f
        sd   x1, 40(x31)
        ld   x2, 40(x31)
        jalr x3, 0(x2)
        li   x4, 0xBAD
1:      lui  x5, 0x12345
        auipc x6, 0x1
        add  x7, x5, x6
    """,
    # -------------------------------------------------------------------- M
    "muldiv_hazards": """
        li   x1, 7
        li   x2, -3
        mul  x3, x1, x2         # forwarded operands
        add  x4, x3, x3         # mul result forwarded (EX/MEM)
        div  x5, x3, x1         # div operands from forwarding
        addi x6, x5, 1          # div result forwarded after the stall
        lw   x7, 0(x31)
        divu x8, x7, x1         # load-use into a divide
        rem  x9, x7, x2
        mulh x10, x9, x7
        sw   x10, 44(x31)       # store data from a mul
        div  x1, x1, x0         # divide by zero
        rem  x2, x2, x0
    """,
    "bitmanip": """
        li   x1, 0x80f00ff1
        li   x2, 0x0000a5a5
        sh1add x3, x1, x2
        sh2add x4, x3, x1       # forwarded from lane 1 / previous cycle
        sh3add x5, x4, x4
        andn x6, x1, x2
        orn  x7, x1, x2
        xnor x8, x6, x7
        clz  x9, x2
        ctz  x10, x1
        cpop x11, x1
        clz  x12, x0            # all zeros -> 32
        ctz  x13, x0
        max  x14, x1, x2
        maxu x15, x1, x2
        min  x18, x1, x2
        minu x20, x1, x2
        sext.b x21, x1
        sext.h x23, x2
        zext.h x25, x1
        rol  x26, x1, x9
        ror  x27, x1, x9
        rori x28, x1, 0
        rori x6, x1, 31
        orc.b x7, x2
        rev8 x8, x1
        bclr x9, x1, x10
        bext x10, x1, x11
        binv x11, x1, x14       # bit index from rs2[4:0] only
        bset x12, x2, x1
        bclri x13, x1, 31
        bexti x14, x1, 4
        binvi x15, x2, 0
        bseti x18, x0, 17
        lw   x20, 0(x31)
        cpop x21, x20           # load-use into a B op
        add  x22, x21, x20      # pairs with nothing; checks the B result forwards
        sw   x21, 48(x31)
    """,
    "atomics": """
        li   x1, 0x80000001
        li   x2, 5
        sw   x1, 0(x31)
        sw   x2, 4(x31)
        amoadd.w  x3, x2, (x31)      # x3 = old, mem += 5
        amoswap.w x4, x3, (x31)
        lw   x5, 0(x31)               # sees the swap
        amomin.w  x6, x1, (x31)
        amomax.w  x7, x2, (x31)
        amominu.w x8, x1, (x31)
        amomaxu.w x9, x1, (x31)
        addi x10, x31, 4
        amoxor.w x11, x1, (x10)
        amoor.w  x12, x9, (x10)
        amoand.w x13, x3, (x10)
        add  x14, x13, x13            # AMO result use (1 bubble)
        lr.w x15, (x10)
        sc.w x18, x4, (x10)           # succeeds -> 0
        sc.w x20, x4, (x10)           # reservation gone -> 1
        lr.w x21, (x31)
        sc.w x23, x4, (x10)           # wrong address -> 1
        sc.w x25, x4, (x31)           # cleared by the failed SC -> 1
        lr.w x26, (x31)
        sw   x2, 0(x31)               # plain store keeps the reservation
        sc.w x28, x1, (x31)           # -> 0
        li   x29, 8192
        add  x29, x29, x19
        amoadd.w x5, x2, (x29)        # miss: refill, then RMW
        amoadd.w x6, x2, (x29)        # hit
        lw   x7, 0(x29)
        lr.w x8, (x19)                # miss
        sc.w x9, x2, (x19)
        lw   x11, 0(x19)
        sw   x29, 56(x31)
    """,
    "atomic_faults": """
        addi x1, x31, 2
        amoadd.w x2, x3, (x1)         # misaligned -> cause 6
        lr.w x4, (x1)                 # misaligned -> cause 4
        lui  x1, 0x2000
        amoswap.w x5, x6, (x1)        # CLINT: access fault, cause 7
        lr.w x7, (x1)                 # cause 5
        li   x1, 0xF0000000
        sc.w x8, x6, (x1)             # MMIO: cause 7, nothing written
        lw   x9, 0(x31)
    """,
    "muldiv_corners": """
        li   x1, 0x80000000
        li   x2, -1
        div  x3, x1, x2         # overflow -> 0x80000000
        rem  x4, x1, x2         # overflow -> 0
        divu x5, x1, x2
        remu x6, x1, x2
        mulh x7, x1, x1
        mulhu x8, x2, x2
        mulhsu x9, x2, x2
        mulhsu x10, x1, x2
        div  x1, x2, x0
        divu x2, x0, x0
    """,
    "back_to_back_div": """
        li   x1, 1000
        li   x2, 7
        div  x3, x1, x2
        div  x4, x3, x2         # dependent divide right behind
        rem  x5, x4, x2
        divu x6, x1, x5
        beq  x6, x0, 1f
        div  x7, x6, x2         # divide right after a not-taken branch
1:      nop
    """,
    # ------------------------------------------------------------------ CSR
    "csr_hazards": """
        li    x1, 0x1234
        csrw  mscratch, x1      # src forwarded from EX/MEM
        csrr  x2, mscratch      # read right after write
        csrrs x3, mscratch, x2  # set with forwarded csr result
        csrrc x4, mscratch, x1
        csrrwi x5, mscratch, 17
        csrrsi x6, mscratch, 8
        csrrci x7, mscratch, 1
        csrr  x8, mscratch
        add   x9, x8, x7        # csr result forwarded
        csrr  x10, misa
    """,
    "csr_warl": """
        li    x1, -1
        csrw  mtvec, x1
        csrr  x2, mtvec         # MODE forced to direct
        la    x3, trap_handler
        csrw  mtvec, x3
        csrw  mepc, x1
        csrr  x4, mepc          # low bits cleared
        csrw  mstatus, x1
        csrr  x5, mstatus       # only MIE, MPIE; MPP = M
        csrw  mstatus, x0
        csrw  mie, x1
        csrr  x6, mie
        csrw  mip, x1           # no interrupt sources: reads 0
        csrr  x7, mip
        csrw  misa, x0          # read-only in practice
        csrr  x8, misa
        csrr  x9, mhartid
        csrw  pmpaddr0, x1      # 0 PMP entries: read-only zero
        csrr  x10, pmpaddr0
    """,
    "counters": """
        csrr  x1, minstret
        nop
        nop
        csrr  x2, minstret      # +3
        sub   x3, x2, x1
        li    x4, 1000
        csrw  minstret, x4
        addi  x11, x0, 1        # pairs with the write: counted after it
        csrr  x5, minstret      # write wins over the writer's own increment
        csrr  x6, instret       # user alias
        slli  x4, x4, 33
        csrw  minstret, x4      # full 64-bit write
        csrr  x7, minstret
        csrr  x12, 0xB82        # minstreth does not exist on RV64: illegal
        csrwi mcountinhibit, 4  # stop instret
        nop
        csrr  x8, minstret
        csrr  x9, minstret      # frozen
        csrwi mcountinhibit, 0
        csrr  x10, mcountinhibit
    """,
    # ---------------------------------------------------------------- traps
    "trap_precise": """
        li   x1, 0x11
        sw   x1, 48(x31)        # older store must land
        lw   x2, 48(x31)
        ecall                   # load-use partner in flight
        sw   x2, 52(x31)        # younger: runs after the handler returns
        li   x3, 0x33
        ebreak
        add  x4, x3, x3
        .word 0
        add  x5, x4, x4
    """,
    "trap_shadow": """
        beq  x0, x0, 1f
        ecall                   # wrong path: must not trap
        .word 0                 # wrong path: must not trap
1:      li   x1, 1
        j    2f
        lw   x2, 1(x31)         # wrong path misaligned load
2:      bne  x0, x0, 3f
        ebreak                  # correct path (not-taken branch): traps
3:      nop
    """,
    "trap_misaligned": """
        lw   x1, 2(x31)
        lh   x2, 1(x31)
        lhu  x3, 3(x31)
        sw   x1, 1(x31)
        sh   x1, 1(x31)
        lb   x4, 1(x31)         # byte: never misaligned
        sb   x4, 3(x31)
    """,
    # With C, control transfers only need 2-byte alignment: none of these trap
    "rvc_halfword_targets": """
        .option push
        .option rvc
        la   x5, 1f
        jalr x6, 2(x5)          # lands on the 2nd c.addi
1:      c.addi x9, 1
        c.addi x9, 2
        c.li x7, 1
        .option norvc
        beq  x7, x7, 2f         # a 32-bit branch at a halfword address
        .option rvc
        c.addi x9, 4
2:      c.addi x9, 8
        .option norvc
        jal  x8, 3f             # link = pc + 4
        .option rvc
        c.addi x9, 16
3:      c.addi x9, -8
        c.j  4f                 # (RV64 has no c.jal: see c.jalr below)
        c.addi x9, -4
4:      c.mv x10, x1
        la   x11, 5f
        c.jalr x11              # link = pc + 2, target = 5f
5:      c.addi x9, -1
        csrr x12, mepc
        li   x13, 0x80001003
        csrw mepc, x13          # mepc[0] reads as zero (IALIGN = 16)
        csrr x14, mepc
        .option pop
    """,
    # Straddling 32-bit instructions, odd fetch alignments, dense 16-bit code
    "rvc_straddle": """
        .option push
        .option rvc
        .balign 8
        c.nop
        c.nop
        c.nop                   # next: a 32-bit instruction in parcels 3 | 0
        .option norvc
        addi x1, x0, 0x123
        .option rvc
        c.addi x1, 1
        c.nop
        .option norvc
        lui  x2, 0x12345        # parcels 2-3 ...
        addi x2, x2, 0x678      # ... then 0-1 of the next block
        .option rvc
        c.nop                   # parcel 0
        .option norvc
        add  x3, x1, x2         # parcels 1-2
        .option rvc
        c.mv x4, x3             # parcel 3
        li   x5, 6
        .balign 8
        c.nop
        c.nop
        c.nop
6:      .option norvc
        addi x6, x6, 3          # straddler, also a branch target
        .option rvc
        c.addi x5, -1
        .option norvc
        bnez x5, 6b             # trained -> predicted into a straddler
        .option rvc
        .balign 8
        c.nop
        c.nop
        c.nop
        .option norvc
        jal  x7, 7f             # straddling jump (predicted once in the BTB)
        .option rvc
        c.addi x6, 10
7:      c.addi x6, 1
        .option pop
    """,
    "trap_rvc_illegal": """
        .option push
        .option rvc
        .hword 0x0000           # c.illegal: mtval = 0
        .hword 0x6001           # c.lui with imm = 0: reserved
        .hword 0x9002           # c.ebreak -> breakpoint, mepc = this parcel
        .hword 0x2002           # c.fldsp: illegal
        .hword 0x8002           # c.jr x0: reserved
        .hword 0x4002           # c.lwsp x0: reserved
        c.addi x9, 3
        .option pop
    """,
    "trap_illegal": """
        .word 0x00000000
        .word 0xffffffff
        .word 0x0000100f        # fence.i (Zifencei not implemented)
        csrrs x0, 0x302, x1     # medeleg: no S-mode, so it does not exist
        csrr x1, 0x7c0          # non-existent CSR
        csrw mvendorid, x0      # write to read-only CSR
        csrr x2, mvendorid      # read of read-only CSR is fine
        csrrs x3, mhartid, x0   # CSRRS with rs1=x0 never writes: legal
        csrrc x4, instret, x0   # same for a user read-only counter
        wfi                     # legal NOP
        fence
        la   x5, _start         # all of it once more in U (SPP), where nearly
        csrw sepc, x5           # everything is illegal, the SRET too. (sepc is 0
        sret                    # after reset, and address 0 isn't RAM)
    """,
    "trap_then_load_use": """
        lw   x1, 0(x31)
        add  x2, x1, x1         # load-use stall
        ecall
        lw   x3, 4(x31)
        div  x4, x3, x1         # load-use into divide after a trap
        ebreak
        mul  x5, x4, x2
    """,
    # ------------------------------------------------------------- Zifencei
    "fence_i_selfmod": """
        .option push
        .option norvc
        .balign 4
        la   x1, 1f
        li   x2, 0x00500093     # addi x1, x0, 5
        sw   x2, 0(x1)
        fence.i
1:      addi x1, x0, 1          # replaced: x1 must be 5
        li   x5, 2
4:      beq  x0, x0, 5f         # trains the BTB, then gets patched to a NOP
        addi x6, x6, 1
5:      addi x5, x5, -1
        bnez x5, 4b
        bnez x9, 6f
        la   x7, 4b
        li   x8, 0x13
        sw   x8, 0(x7)
        fence.i                 # stale BTB entry must not matter
        li   x9, 1
        li   x5, 1
        j    4b
6:      nop
        .option pop
    """,
    "fence_i_selfmod_rvc": """
        .option push
        .option rvc
        .balign 4
        la   x1, 1f
        li   x2, 0x4515         # c.li x10, 5
        sh   x2, 0(x1)
        la   x3, 2f
        li   x4, 0x00700593     # addi x11, x0, 7 (32-bit over two c.nops)
        sw   x4, 0(x3)
        fence.i
1:      c.li x10, 1             # replaced: x10 must be 5
        .balign 4
2:      c.nop                   # these two parcels become one 32-bit addi
        c.nop
        c.addi x11, 1
        .option pop
    """,
    # ------------------------------------------------- prediction targets
    "indirect_targets": """
        la   x10, 7f            # table of 3 targets, one jalr site
        li   x8, 9
1:      andi x9, x8, 3
        beq  x9, x0, 2f
        addi x9, x9, -1
2:      slli x9, x9, 3
        add  x9, x9, x10
        ld   x9, 0(x9)
        jalr x1, 0(x9)          # same PC, target changes every time
        addi x8, x8, -1
        bnez x8, 1b
        j    9f
3:      addi x2, x2, 1
        ret
4:      addi x3, x3, 1
        ret
5:      addi x4, x4, 1
        ret
        .align 3
7:      .dword 3b, 4b, 5b
9:      li   x5, 7              # recursion deeper than the 4-entry RAS
        addi x20, x31, 256      # stack at the top of the scratch buffer
        call 10f
        j    11f
10:     addi x5, x5, -1
        beqz x5, 12f
        addi x20, x20, -8
        sd   ra, 0(x20)
        call 10b
        ld   ra, 0(x20)
        addi x20, x20, 8
12:     addi x6, x6, 1
        ret
11:     nop
    """,
    # --------------------------------------------------------------- caches
    "cache_writeback": """
        li   x5, 0               # write to 32 KiB (2x the D$), then read it back
        li   x6, 2048
1:      slli x7, x5, 4
        add  x7, x7, x19
        xor  x8, x5, x6
        sd   x8, 0(x7)
        addi x5, x5, 1
        bne  x5, x6, 1b
        li   x5, 0
        li   x9, 0
2:      slli x7, x5, 4
        add  x7, x7, x19
        ld   x8, 0(x7)
        add  x9, x9, x8
        addi x5, x5, 1
        bne  x5, x6, 2b
    """,
    # A line is on its way into a set. Hit its neighbour way, then one of the
    # other half: the way being refilled is now the one to replace next. Miss in
    # that set again: it can't be evicted
    "cache_refill_is_lru": """
        li   x9, 4096
        li   x10, 3072
        mv   x7, x19             # distinct values: lines 0..5 of each of 32 sets, in this
        li   x5, 6               # order. 4 replaces 0, 5 replaces 2 (ways 0 and 2), then
1:      li   x4, 128             # it is the turn of way 1
2:      add  x8, x7, x5
        sd   x8, 0(x7)
        addi x7, x7, 8
        addi x4, x4, -1
        bnez x4, 2b
        add  x7, x7, x10
        addi x5, x5, -1
        bnez x5, 1b
        mv   x20, x19            # line 0
        li   x5, 32
3:      add  x23, x20, x9
        add  x23, x23, x9        # line 2
        add  x21, x23, x9
        add  x21, x21, x9        # line 4
        add  x22, x21, x9        # line 5
        ld   x3, 0(x20)          # miss: into way 1
        ld   x6, 8(x21)          # hit in way 0
        ld   x2, 8(x22)          # hit in way 2
        ld   x7, 0(x23)          # miss in the same set
        andi x4, x5, 7           # vary the distance
4:      ld   x8, 24(x23)
        xor  x10, x10, x8
        sd   x10, 16(x23)
        ld   x8, 16(x23)
        xor  x10, x10, x8
        addi x4, x4, -1
        bgtz x4, 4b
        ld   x8, 24(x20)
        xor  x10, x10, x8
        xor  x10, x10, x3
        xor  x10, x10, x7
        ld   x8, 8(x23)
        xor  x10, x10, x8
        addi x20, x20, 32
        addi x5, x5, -1
        bnez x5, 3b
    """,
    "cache_subword_evict": """
        li   x5, 0x11223344      # partial writes to a line, evict it, reload
        sw   x5, 0(x19)
        sb   x0, 1(x19)
        li   x6, 0xABCD
        sh   x6, 2(x19)
        li   x7, 4096
        mv   x8, x19
        li   x4, 7
1:      add  x8, x8, x7
        lw   x9, 0(x8)           # 7 more lines of this set: the first one is
        addi x4, x4, -1          # evicted (dirty)
        bnez x4, 1b
        lw   x1, 0(x19)          # refetched from memory
        lbu  x2, 3(x19)
        lh   x3, 2(x19)
    """,
    "cache_uncached_mix": """
        lui  x5, 0x2004          # CLINT mtimecmp (uncached) between cached accesses
        li   x6, 0x12345678
        sw   x6, 0(x5)
        sw   x6, 0(x19)
        lw   x7, 0(x5)
        lw   x8, 0(x19)
        sb   x0, 1(x5)           # byte store to an uncached register
        lw   x9, 0(x5)
        li   x10, -1
        sw   x10, 0(x5)          # leave mtimecmp disabled
        sw   x10, 4(x5)
    """,
    # A stale BTB entry on the *second* instruction of a pair (lane 1)
    # A trained c.j is patched (with the parcel after it) into a 32-bit addi:
    # the stale BTB entry makes fetch cut the new instruction in half, which
    # must be refetched rather than executed
    "fence_i_selfmod_refetch": """
        .option push
        .option rvc
        li   x5, 3
        .balign 8
4:      .option norvc
        addi x7, x7, 1          # parcels 0-1
        .option rvc
5:      c.j  6f                 # parcel 2: predicted taken (16-bit)
        c.nop                   # parcel 3
        c.addi x6, 1
6:      c.addi x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        li   x10, 0x00168693    # addi x13, x13, 1 over parcels 2-3
        sw   x10, 0(x8)
        fence.i
        li   x9, 1
        li   x5, 2
        j    4b
7:      c.nop
        .option pop
    """,
    # The same with the patched instruction as the first, second or third taken at once. The divide and the
    # CSR read hold up the ones behind them until the target is in the buffer, too
    "fence_i_selfmod_refetch_slots": "    .option push\n    .option rvc\n    li x21, -1\n    li x20, 1\n" + "".join(f"""
        li   x5, 4
        li   x9, 0
        .balign 16
4:      divu x22, x21, x20
        csrr x23, menvcfg
        .rept {k}
        c.addi x7, 1
        .endr
5:      c.j  6f
        c.nop
        c.addi x6, 1
6:      c.addi x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        li   x10, 0x00168693    # addi x13, x13, 1
        sh   x10, 0(x8)
        srli x10, x10, 16
        sh   x10, 2(x8)
        fence.i
        li   x9, 1
        li   x5, 3
        j    4b
7:      c.nop
""" for k in range(8)) + "    .option pop\n",
    # A jump to address 0 whose second half is where a c.j used to be, first parcel of a block (0 is also the target kept for a
    # block without a prediction): the fetch goes to the c.j's target, and that must be noticed in every slot.
    # Nothing is at 0: the access fault leads back
    "fence_i_selfmod_jump_to_0": "    .option push\n    .option rvc\n    csrr x24, mtvec\n    li x21, -1\n    li x20, 1\n" + "".join(f"""
        li   x5, 4
        li   x9, 0
        la   x10, 9f
        csrw mtvec, x10
        j    4f
        .balign 32
        .skip {32 - 8 - 2 * k - 2}
        .option norvc
4:      divu x22, x21, x20
        csrr x23, menvcfg
        .option rvc
        .rept {k}
        c.addi x7, 1
        .endr
5:      c.nop                   # last parcel of a block
        c.j  6f                 # first of the next
        c.addi x6, 1
6:      c.addi x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        li   x10, 0x00000067    # jalr x0, 0(x0)
        sh   x10, 0(x8)
        sh   x0, 2(x8)
        fence.i
        li   x9, 1
        li   x5, 3
        j    4b
        .balign 4
9:      la   x10, 7f
        csrw mepc, x10
        mret
7:      csrw mtvec, x24
""" for k in range(8)) + "    .option pop\n",
    # A trained 32-bit jump is patched into c.j (same target) + c.addi: the
    # stale BTB length bit makes fetch push the c.addi as a stray parcel
    # with the jump, which must be dropped, not executed
    "fence_i_selfmod_stray": """
        .option push
        .option rvc
        li   x5, 3
        .balign 8
4:      c.addi x7, 1            # parcel 0
5:      .option norvc
        jal  x0, 6f             # parcels 1-2, trained: offset 1, 32-bit
        .option rvc
        c.addi x12, 1
6:      c.addi x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        la   x10, 8f
        lhu  x11, 0(x10)        # copy the template's two parcels
        sh   x11, 0(x8)
        lhu  x11, 2(x10)
        sh   x11, 2(x8)
        fence.i
        li   x9, 1
        li   x5, 2
        j    4b
8:      c.j  .+6                # template: same target as the jal (6f - 5b = 6)
        c.addi x13, 1           # must never execute
7:      c.nop
        .option pop
    """,
    # The same with 0 to 7 instructions in front of the jump: it is the first, second or third taken at once,
    # and at the end of a block (here also of a cache line) the stray parcel comes later, by itself
    "fence_i_selfmod_stray_slots": "    .option push\n    .option rvc\n" + "".join(f"""
        li   x5, 4
        li   x9, 0
        j    4f
        .balign 32
        .skip {16 + 2 * o}
4:      .rept {k}
        c.addi x7, 1
        .endr
5:      .option norvc
        jal  x0, 6f
        .option rvc
        c.addi x12, 1
6:      c.addi x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        la   x10, 8f
        lhu  x11, 0(x10)
        sh   x11, 0(x8)
        lhu  x11, 2(x10)
        sh   x11, 2(x8)
        fence.i
        li   x9, 1
        li   x5, 3
        j    4b
8:      c.j  .+6
        c.addi x13, 1           # must never execute
7:      c.nop
""" for o, k in _STRAYS) + "    .option pop\n",
    # ... and with a 32-bit jump instead, that ends where the trained one began
    "fence_i_selfmod_stray_slots_wide": "    .option push\n    .option rvc\n" + "".join(f"""
        li   x5, 4
        li   x9, 0
        j    4f
        .balign 32
        .skip {16 + 2 * o}
4:      .rept {k}
        c.addi x7, 1
        .endr
        c.addi x6, 1
5:      .option norvc
        jal  x0, 6f
        .option rvc
        c.addi x12, 1
6:      c.addi x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        la   x10, 8f
        lhu  x11, 0(x10)
        sh   x11, -2(x8)
        lhu  x11, 2(x10)
        sh   x11, 0(x8)
        lhu  x11, 4(x10)
        sh   x11, 2(x8)
        fence.i
        li   x9, 1
        li   x5, 3
        j    4b
8:      .option norvc
        jal  x0, .+8
        .option rvc
        c.addi x13, 1           # must never execute
7:      c.nop
""" for o, k in _STRAYS) + "    .option pop\n",
    # Jumps to jumps: once trained, every fetch group is a single parcel. Behind
    # an instruction that holds up ID the buffer fills with 13 of them, the
    # most there can be (in-order: a divide in EX; out-of-order: a CSR read
    # waiting for a divide)
    "rvc_jump_chain": """
        .option push
        .option rvc
        .macro chain
        .rept 16
        c.j  9f
        .balign 8
9:
        .endr
        c.addi x6, 1
        .endm
        li   x5, 6
        li   x7, -1             # (unsigned: a divide that takes its time)
        .balign 8
1:      divu x8, x7, x5
        chain
        divu x8, x7, x5
        csrr x12, mstatus
        chain
        addi x5, x5, -1
        bnez x5, 1b
        .purgem chain
        .option pop
    """,
    # A taken branch across two fetch groups. Its own BTB entry says not taken
    # and holds the right target; a stale jump entry on its second half sends
    # fetch elsewhere. The prediction to check is the second group's: with the
    # first group's target the branch would look correctly predicted. Entered at
    # the branch (lane 0), or behind a CSR read so that it waits in the buffer
    # and pairs with the c.nop (lane 1). The histories differ, so several
    # rounds find the branch predicted not taken
    "fence_i_selfmod_straddle": """
        .option push
        .option rvc
        li   x8, 0
        li   x9, 0
        li   x5, 9              # (long enough for the counters to say "not taken" twice)
        j    5f                 # x8 = 0: trains 5 as a branch to 6
        .balign 8
4:      .option norvc
        csrr x12, mstatus       # parcels 0-1
        .option rvc
        c.nop                   # parcel 2
5:      c.beqz x8, 6f           # parcel 3; then the first half of beq x0, x0, 6f
7:      c.j  8f                 # next block, trained as a jump; then the second half
        c.nop
8:      c.addi x6, 1            # must not execute once patched
6:      c.addi x5, -1
        li   x8, 1              # not taken from now on: trains 7
        beqz x5, 3f
        beqz x9, 5b
        andi x10, x5, 1
        beqz x10, 5b
        j    4b
3:      bnez x9, 9f
        la   x10, 2f
        la   x11, 5b
        lhu  x13, 0(x10)
        sh   x13, 0(x11)
        lhu  x13, 2(x10)
        sh   x13, 2(x11)
        fence.i
        li   x9, 1
        li   x5, 16
        j    5b
        .option norvc
2:      beq  x0, x0, .+8        # template (6b - 5b = 8)
        .option rvc
9:      c.nop
        .option pop
    """,
    # A jump (always predicted taken once known, whatever the history) patched
    # to a load: lane 0 must notice that a non-jump was predicted taken
    "fence_i_selfmod_lane0": """
        .option push
        .option norvc
        li   x5, 3
        .align 3
4:      j    6f                 # patched to lw x13, 0(x31)
        addi x6, x6, 1          # skipped by a wrong "taken"
6:      addi x5, x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 4b
        li   x10, 0x000FA683     # lw x13, 0(x31)
        sw   x10, 0(x8)
        fence.i
        li   x9, 1
        li   x5, 2
        j    4b
7:      nop
        .option pop
    """,
    "fence_i_selfmod_lane1": """
        .option push
        .option norvc
        li   x5, 2
        .align 3
4:      addi x7, x7, 1          # slot A
5:      j    6f                 # slot B: a jump (always predicted taken once
                                # in the BTB), then patched to an addi
        addi x6, x6, 1
6:      addi x5, x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        li   x10, 0x00168693     # addi x13, x13, 1 (lane-1 capable)
        sw   x10, 0(x8)
        fence.i
        li   x9, 1
        li   x5, 1
        j    4b                  # A = addi x7, B = patched: predicted taken
7:      nop
        .option pop
    """,
    # A mispredicted branch right behind a device read: the wrong path's first
    # instruction is dropped from EX in the very cycle in which the read stalls it
    "mispredict_behind_device_read": """
        li   x11, 0x2000000     # msip, reads 0
        li   x20, 0x2F6E2B1
        li   x21, 40
        .balign 8
1:      slli x22, x20, 13
        xor  x20, x20, x22
        srli x22, x20, 7
        xor  x20, x20, x22
        slli x22, x20, 17
        xor  x20, x20, x22
        andi x22, x20, 1
        nop
        nop
        lw   x5, 0(x11)
        beqz x22, 2f            # half the time
        addi x6, x6, 1
        addi x7, x7, 1
2:      addi x8, x8, 1
        addi x21, x21, -1
        bnez x21, 1b
    """,
    # x5's missed load is overwritten before its data arrives, while an instruction
    # that reads x0 waits in EX for x6: that data must not end up in its x0
    "x0_while_a_dead_load_lands": "".join(f"""
        li   x9, {0x8000_0000 + k * 64}       # (the program itself: not zero)
        ld   x5, 0(x9)          # misses
        addi x5, x0, {k}        # (commits before that is known)
        ld   x6, 32(x9)         # misses, and comes later
        sub  x7, x0, x6
        sltu x8, x0, x6
        add  x10, x10, x7
        add  x10, x10, x8
    """ for k in range(12)),
    # A write to mcountinhibit that leaves minstret counting: it counts itself, and so does the ALU
    # instruction right behind it. (They used to be able to commit in one cycle; now a CSR write is alone)
    "mcountinhibit_write_pairs": """
        .option push
        .option norvc
        li   x5, 0
        .align 3
        csrw mcountinhibit, x5
        addi x6, x6, 1
        csrr x7, minstret
        li   x5, 1              # stops mcycle only
        .align 3
        csrw mcountinhibit, x5
        addi x6, x6, 1
        csrr x8, minstret
        csrw mcountinhibit, x0
        .option pop
    """,
    # The same beside a load, whose own checks come too late for a redirect in
    # the same cycle: the pair has to wait for them
    "fence_i_selfmod_lane1_load": """
        .option push
        .option norvc
        li   x5, 2
        .align 3
4:      ld   x7, 8(x31)         # slot A
5:      j    6f                 # slot B: trained, then patched to an addi
        lw   x12, 1(x31)        # first after that redirect: its own check must trap
        addi x6, x6, 1
6:      addi x5, x5, -1
        bnez x5, 4b
        bnez x9, 7f
        la   x8, 5b
        li   x10, 0x00168693     # addi x13, x13, 1
        sw   x10, 0(x8)
        fence.i
        li   x9, 1
        li   x5, 2
        j    4b
7:      nop
        .option pop
    """,
    "mret_manual": """
        la    x1, 1f
        csrw  mepc, x1
        li    x2, 0x88          # MPIE=1, MIE=1
        csrw  mstatus, x2
        mret                    # MIE <- MPIE, MPIE <- 1
        li    x3, 0xBAD
1:      csrr  x4, mstatus
        ecall                   # MPIE <- MIE, MIE <- 0
        csrr  x5, mstatus
    """,
}


@pytest.mark.parametrize("name", list(DIRECTED))
def test_directed(name):
    min_traps = 1 if name.startswith("trap") else 0
    check_vs_iss(f"directed_{name}", programs.wrap(DIRECTED[name]), min_traps)


# ---------------------------------------------------------------- commit checker
def test_commit_checker_catches_corruption():
    """The checker itself: a correct log passes; a wrong register value,
    store byte, missing commit or wrong PC in it is reported."""
    import copy
    from iss import Divergence
    name = "commit_checker"
    body = DIRECTED["fwd_alu"] + "    sd   x5, 8(x31)\n    sb   x3, 3(x31)\n"
    hex_file, image = programs.build(name, programs.wrap(body), WORK / name)
    res = sim.run_program(name, hex_file, WORK / name, expect_tohost=1, commit_log=True)
    check_commits(name, image, res)
    log = res["commits"]
    reg = next(i for i, c in enumerate(log) if c[2] > 0)
    st = next(i for i, c in enumerate(log) if c[4] >= 0)

    def corrupt(fn):
        bad = copy.deepcopy(res)
        fn(bad["commits"])
        return bad

    cases = {
        "value": corrupt(lambda c: c[reg].__setitem__(3, c[reg][3] ^ 1)),
        "store": corrupt(lambda c: c[st].__setitem__(6, c[st][6] ^ (0xFF << 8 * (
            (c[st][5] & -c[st][5]).bit_length() - 1)))),
        "missing": corrupt(lambda c: c.pop(reg)),
        "pc": corrupt(lambda c: c[reg].__setitem__(0, c[reg][0] + 4)),
    }
    for what, bad in cases.items():
        with pytest.raises(Divergence, match="differs"):
            check_commits(name, image, bad)


# ---------------------------------------------------------------- Sv39 / S, U
def _alias_sweep() -> str:
    """Every access type through every alias megapage, plus a jump into it."""
    out = []
    for kind, *_ in programs.ALIAS_KINDS:
        va = programs.alias_va(kind) - 0x8000_0000
        out.append(f"""
        li   x28, {va + 64}
        add  x28, x28, x19          # alias of big + 64 ({kind})
        ld   x5, 0(x28)
        xor  x20, x20, x5
        sd   x20, 8(x28)
        lw   x5, 8(x28)
        xor  x20, x20, x5
        amoadd.d x5, x20, (x28)
        xor  x20, x20, x5
        lr.d x5, (x28)
        sc.d x6, x20, (x28)
        xor  x20, x20, x6
        addi x28, x28, 1024""")
        if kind != "xonly":     # (executable: would run the array as code)
            out.append("""
        jalr x1, 0(x28)             # fetch through it: a fault""")
    return "".join(out)


_S_HANDLER = """
        j    9f
        .align 2
s_handler:                      # records scause, stval, sepc in big[4096..]
        csrr x21, scause
        csrr x22, stval
        csrr x23, sepc
        sd   x21, 0(x24)
        sd   x22, 8(x24)
        sd   x23, 16(x24)
        addi x24, x24, 24
        bgez x21, 1f
        csrci sip, 2                # supervisor software interrupt: clear it
        sret
1:      li   x22, 8                 # ECALL from U: continue in S at x25
        bne  x21, x22, 2f
        li   x22, 0x100
        csrs sstatus, x22
        addi x23, x25, -4
2:      addi x23, x23, 4            # (no 16-bit instructions in this test)
        csrw sepc, x23
        sret
9:      la   x5, s_handler
        csrw stvec, x5
        li   x24, 4096
        add  x24, x24, x19
"""

PAGED_DIRECTED = {
    # each: (body, paged config)
    "alias_sweep_s": (_alias_sweep(), {"mode": "S", "pages": "4k"}),
    "alias_sweep_u": (_alias_sweep(), {"mode": "U", "pages": "mega"}),
    "sum_mxr": ("""
        li   x28, %d
        add  x28, x28, x19          # supervisor reads of a U page: need SUM
        ld   x5, 0(x28)
        lui  x6, 0x40               # SUM
        csrs sstatus, x6
        ld   x7, 0(x28)
        sd   x7, 8(x28)
        addi x29, x28, 16
        jalr x1, 0(x29)             # S never executes U pages, SUM or not
        csrc sstatus, x6
        li   x28, %d
        add  x28, x28, x19          # execute-only page: loads need MXR
        ld   x8, 0(x28)
        lui  x6, 0x80               # MXR
        csrs sstatus, x6
        ld   x9, 0(x28)
        sd   x9, 8(x28)             # still no write
        csrc sstatus, x6
        ld   x10, 0(x28)
    """ % (programs.alias_va("other_u") - 0x8000_0000, programs.alias_va("xonly") - 0x8000_0000),
                {"mode": "S", "pages": "4k"}),
    "delegation": (_S_HANDLER + """
        .option push
        .option norvc
        li   x5, 2
        csrs sie, x5                # SSIE (SIE still 0)
        .word 0                     # illegal -> S
        ebreak                      # breakpoint -> S
        li   x28, %d
        ld   x6, 0(x28)             # load page fault -> S
        sd   x6, 0(x28)             # store page fault -> S
        csrsi sip, 2                # supervisor software interrupt, but SIE = 0
        addi x7, x7, 1
        addi x7, x7, 1
        csrsi sstatus, 2            # SIE: taken now
        addi x7, x7, 1
        la   x5, 3f                 # drop to U, running through the
        li   x6, %d                 # user-executable alias of this code
        add  x5, x5, x6
        csrw sepc, x5
        la   x25, 4f                # where S continues after the ECALL
        li   x5, 0x100
        csrc sstatus, x5            # SPP = U
        sret
3:      addi x8, x8, 1              # U
        .word 0                     # illegal in U -> S, back to U
        csrr x9, sstatus            # S CSR in U: illegal -> S
        jalr x1, 0(x25)             # supervisor page (in the I-TLB): fetch page
                                    # fault, to M, which resumes here in U
        ecall                       # ECALL from U -> S, which continues in S
4:      csrr x10, sstatus           # S again
        csrr x11, scause
        csrr x12, sepc
        csrci sstatus, 2
        ecall                       # (paged handler) continue in M
        ebreak                      # in M: never delegated, despite medeleg
        .option pop
    """ % (programs.alias_va("invalid"), programs.alias_va("other_u_x") - 0x8000_0000),
                   {"mode": "S", "pages": "4k", "medeleg": (1 << 2) | (1 << 3) | (1 << 8) |
                    (1 << 13) | (1 << 15), "mideleg": 0x2}),
    "mprv": ("""
        ecall                       # (paged handler) continue in M
        li   x5, 0x20000            # MPRV, with MPP = S
        li   x6, 0x1800
        csrc mstatus, x6
        li   x6, 0x800
        csrs mstatus, x6
        csrs mstatus, x5
        li   x28, %d
        add  x28, x28, x19          # alias: only mapped under translation
        ld   x7, 0(x28)
        sd   x7, 16(x28)
        ld   x8, 16(x28)
        auipc x9, 0                 # fetch is not translated by MPRV
        li   x28, %d
        add  x28, x28, x19
        sd   x7, 0(x28)             # read-only: store page fault (MPP -> U)
        csrc mstatus, x5            # MPRV off again
        csrr x10, mstatus
    """ % (programs.alias_va("rw") - 0x8000_0000, programs.alias_va("ro") - 0x8000_0000),
             {"mode": "S", "pages": "mega"}),
    "sfence": ("""
        li   x28, %d
        add  x28, x28, x19
        ld   x5, 0(x28)             # alias "rw" in the D-TLB
        la   x6, pt_alias
        ld   x7, 0(x6)              # its PTE
        sd   x0, 0(x6)              # invalidate it ...
        sfence.vma                  # ... and flush
        ld   x8, 0(x28)             # load page fault
        sd   x7, 0(x6)              # valid again
        sfence.vma x28              # (only this page)
        ld   x9, 8(x28)
        andi x10, x7, -5            # read-only now
        sd   x10, 0(x6)
        sfence.vma x0, x5
        sd   x9, 8(x28)             # store page fault
        ld   x11, 8(x28)
        sd   x7, 0(x6)
        sfence.vma
    """ % (programs.alias_va("rw") - 0x8000_0000), {"mode": "S", "pages": "4k"}),
    # 14 pages of data, more than the first-level TLB holds. One of them moves to another frame and back, each time
    # with an SFENCE.VMA for its address only, in the first level just before (odd rounds) or only in the second
    "sfence_one_page": ("""
        li   x20, 0x80100000        # (memory that nothing else uses)
        li   x21, 4096
        li   x5, 14                 # page k holds 1000 + k
        mv   x6, x20
1:      addi x7, x5, 1000
        sd   x7, 16(x6)
        add  x6, x6, x21
        addi x5, x5, -1
        bnez x5, 1b
        li   x9, 0x80000000
        sub  x9, x20, x9
        srli x9, x9, 12
        slli x9, x9, 3
        la   x7, pt_l0
        add  x9, x9, x7             # the first page's PTE
        li   x15, 13                # the page that moves
2:      slli x10, x15, 3
        add  x10, x10, x9
        ld   x11, 0(x10)
        ld   x12, -8(x10)           # the frame of the page before
        slli x13, x15, 12
        add  x13, x13, x20          # its address
        andi x14, x15, 1
        beqz x14, 3f
        ld   x5, 16(x13)
3:      sd   x12, 0(x10)
        sfence.vma x13
        ld   x5, 16(x13)            # the other page's number
        slli x24, x24, 1
        add  x24, x24, x5
        sd   x11, 0(x10)
        addi x14, x13, 1234         # (any address in the page)
        sd   x14, 24(x20)
        li   x14, 0
        ld   x14, 24(x20)           # (the address is only just there)
        sfence.vma x14
        ld   x5, 16(x13)            # its own again
        slli x24, x24, 1
        add  x24, x24, x5
        li   x5, 14                 # and all the others
        mv   x6, x20
4:      ld   x7, 16(x6)
        xor  x25, x25, x7
        add  x25, x25, x7
        add  x6, x6, x21
        addi x5, x5, -1
        bnez x5, 4b
        addi x15, x15, -1
        bnez x15, 2b
    """, {"mode": "S", "pages": "4k"}),
    # Virtual page P is mapped onto the next physical page, Q. Turning
    # translation off and on again moves execution between the two, so the
    # instruction after each satp write must be fetched anew
    "satp_switches_code": ("""
        .option push
        .option norvc
        la   x5, 7f
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of x5's page
        ld   x7, 0(x6)
        ld   x8, 8(x6)
        csrr x10, satp
        sd   x8, 0(x6)              # P -> Q
        sfence.vma
        jalr x1, 0(x5)
        jalr x1, 0(x5)
        sd   x7, 0(x6)
        sfence.vma
        j    9f
        .balign 4096
7:      addi x11, x11, 1            # P: only the starred ones run
        addi x12, x12, 1            # *
        csrw satp, x10              # * translation on: goes on in Q
        .rept 8
        addi x11, x11, 1
        .endr
        jalr x0, 0(x1)
        .balign 4096
        csrw satp, x0               # * Q: translation off: goes on in P
        .rept 2
        addi x11, x11, 1
        .endr
        .rept 8
        addi x13, x13, 1            # *
        .endr
        jalr x0, 0(x1)              # *
9:      .option pop
    """, {"mode": "S", "pages": "4k"}),
    # This implementation flushes the TLBs on every satp write
    "satp_flushes_tlb": ("""
        li   x5, 4096
        add  x5, x19, x5
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of x5's page
        ld   x7, 0(x6)
        ld   x8, 8(x6)
        csrr x10, satp
        sd   x5, 0(x5)              # (in the D-TLB now)
        sd   x8, 0(x6)              # onto the next page
        csrw satp, x10
        ld   x11, 0(x5)
        andi x9, x8, -5             # read-only
        sd   x9, 0(x6)
        csrw satp, x10
        sd   x5, 8(x5)              # store page fault
        sd   x7, 0(x6)
        csrw satp, x10
        ld   x12, 0(x5)
    """, {"mode": "S", "pages": "4k"}),
    # A walk sees the page-table entry that the store just before it wrote
    # (no SFENCE.VMA: the entry isn't in the TLB)
    "pte_store_then_walk": ("""
        li   x5, 4096
        add  x5, x19, x5
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of x5's page
        ld   x7, 0(x6)
        ld   x8, 8(x6)
        li   x9, 4096
        add  x9, x5, x9
        sd   x5, 0(x5)
        sd   x9, 0(x9)
        li   x14, -1
        li   x15, 1
    """ + """
        sfence.vma
        ld   x12, 0(x6)
        divu x13, x14, x15          # the store can't commit before these are done
        divu x13, x13, x15
        divu x13, x13, x15
        sd   x8, 0(x6)
        ld   x10, 0(x5)             # from the next page
        sfence.vma
        ld   x12, 0(x6)
        sd   x7, 0(x6)
        ld   x11, 0(x5)
        xor  x16, x16, x11
        add  x16, x16, x10
    """ * 3, {"mode": "S", "pages": "4k"}),
    # A pointer just loaded, to a page that is not in the D-TLB: the address
    # must survive the walk
    "pointer_to_cold_page": ("""
        li   x9, 4096
        addi x5, x31, 96            # (not in the page tables' cache set)
        add  x6, x19, x9
        add  x7, x6, x9
        sd   x6, 0(x5)
        sd   x7, 8(x5)
        sd   x5, 0(x6)
        sd   x9, 0(x7)
    """ + """
        sfence.vma
        ld   x10, 0(x5)
        csrr x10, senvcfg           # (waits for it)
        li   x10, 3
        ld   x11, 0(x5)             # hits
        ld   x12, 0(x11)
        csrr x15, senvcfg
        ld   x13, 8(x5)
        sd   x10, 8(x13)
        ld   x14, 8(x13)
    """ * 4, {"mode": "S", "pages": "4k"}),
    # A stored page-table entry, then an atomic on it, then a walk: the walk
    # must not get the store's value from its old store-queue entry
    "pte_atomic_then_walk": ("""
        li   x5, 4096
        add  x5, x19, x5
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of x5's page
        ld   x7, 0(x6)
        andi x9, x7, -5             # read-only
        li   x10, 4
    """ + """
        sfence.vma
        ld   x12, 0(x6)
        sd   x9, 0(x6)
        amoor.d x0, x10, (x6)       # writable again
        sd   x5, 8(x5)
        ld   x11, 8(x5)
    """ * 4, {"mode": "S", "pages": "4k"}),
    # The same for fetch: the PTE of a page with code changes, but the store is still waiting in the store queue behind
    # others that miss when the walk begins. The walk must find it there
    "pte_store_then_fetch_walk": ("""
        li   x5, 4096
        add  x5, x19, x5
        add  x9, x5, 0
        li   x6, 4096
        add  x9, x9, x6
        li   x6, 0x00100513         # li x10, 1 (2 in the next page) / ret
        sw   x6, 0(x5)
        li   x6, 0x00200513
        sw   x6, 0(x9)
        li   x6, 0x00008067
        sw   x6, 4(x5)
        sw   x6, 4(x9)
        fence.i
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of x5's page
        ld   x7, 0(x6)
        ld   x8, 8(x6)
        li   x13, 16384
        add  x13, x13, x19
        li   x16, 0
    """ + "".join(f"""
        sfence.vma
        ld   x12, 0(x6)
""" + "".join(f"        sd   x16, {160 * j}(x13)\n" for j in range(6)) + f"""
        sd   {('x8', 'x7')[k % 2]}, 0(x6)
        addi x13, x13, 960
        sfence.vma
        jalr x1, 0(x5)
        slli x16, x16, 1
        add  x16, x16, x10
""" for k in range(8)), {"mode": "S", "pages": "4k"}),
    # A load beside a stale prediction (as in fence_i_selfmod_lane1_load) that also
    # misses in the TLB: it has to be fetched again, whatever the prediction. The
    # first such load (at 4:) hits, the second one (at 41:) misses
    "stale_prediction_tlb_miss": ("""
        .option push
        .option norvc
        li   x18, 2
        li   x9, 0                  # first pass
1:      mv   x5, x18
        .align 3
4:      ld   x7, 8(x31)
5:      j    6f                 # trained, then patched to an addi
        addi x6, x6, 1
6:      addi x5, x5, -1
        bnez x5, 4b
        mv   x5, x18
        sfence.vma
        .align 3
41:     ld   x17, 16(x31)
51:     j    61f                # the same
        addi x6, x6, 2
61:     addi x5, x5, -1
        bnez x5, 41b
        bnez x9, 7f
        la   x8, 5b
        la   x11, 51b
        li   x10, 0x00168693    # addi x13, x13, 1
        sw   x10, 0(x8)
        sw   x10, 0(x11)
        fence.i
        li   x9, 1
        li   x18, 1
        ld   x12, 0(x31)
        j    1b
7:      add  x14, x7, x17
        .option pop
    """, {"mode": "S", "pages": "4k"}),
    # A page-table entry written on a mispredicted path, and a walk that could
    # see it: the translation must not survive the squash
    "wrong_path_pte": ("""
        li   x5, 4096
        add  x5, x19, x5            # page P, and Q right after it
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of P
        ld   x7, 0(x6)
        addi x8, x7, 1024           # the same, onto Q
        li   x9, 4096
        add  x9, x5, x9
        sd   x5, 0(x5)
        sd   x9, 0(x9)
        li   x10, -1
        li   x11, 1
    """ + "".join(f"""
        sfence.vma
        ld   x12, 0(x6)             # (page tables in the D$)
        divu x13, x10, x11          # (all 64 quotient bits: slow)
        divu x13, x13, x11
        divu x13, x13, x11
        bnez x13, 1f                # taken, but never seen before: predicted not taken
        sd   x8, 0(x6)
        {'addi x12, x12, 1' if k & 1 else ''}
        ld   x14, 0(x5)
        add  x14, x14, x14
        .balign 32
1:      ld   x1{k + 5}, 0(x5)            # P
""" for k in range(4)), {"mode": "S", "pages": "4k"}),
    "straddle": ("""
        .option push
        .option norvc
        la   x5, 8f                 # PTE of the page after the straddler
        li   x6, 0x80000000
        sub  x5, x5, x6
        srli x5, x5, 12
        slli x5, x5, 3
        la   x6, pt_l0
        add  x5, x5, x6
        ld   x7, 0(x5)
        andi x8, x7, -9             # not executable
        sd   x8, 0(x5)
        sfence.vma
        la   x9, 7f
        jalr x1, 0(x9)              # fetch page fault on the 2nd half: tval = 8f
        sd   x7, 0(x5)              # executable again
        sfence.vma
        jalr x1, 0(x9)              # I-TLB miss on the 2nd half, then runs
        j    9f
        .balign 4096
        .space 4094
7:      addi x10, x10, 1            # 32-bit, straddles the page boundary
8:      jalr x0, 0(x1)
9:      .option pop
    """, {"mode": "S", "pages": "4k"}),
    "counteren": ("""
        csrr x5, instret            # allowed: mcounteren = 7
        csrr x6, cycle
        li   x6, 0                  # (cycle / time values are not modelled)
        ecall                       # (paged handler) continue in M
        csrwi mcounteren, 3         # CY, TM; not IR
        la   x5, 1f
        csrw mepc, x5
        li   x6, 0x1800
        csrc mstatus, x6
        li   x6, 0x800
        csrs mstatus, x6
        mret                        # back to S
1:      csrr x7, instret            # illegal
        csrr x8, time
        li   x8, 0
        csrr x9, hpmcounter3        # illegal
        csrr x10, cycle
        li   x10, 0
    """, {"mode": "S", "pages": "mega"}),
    "trap_vm_bits": ("""
        ecall                       # (paged handler) continue in M
        li   x5, 0x1800
        csrc mstatus, x5
        li   x5, 0x1000             # MPP = 2 (reserved): becomes U
        csrs mstatus, x5
        csrr x6, mstatus
        li   x5, 0x700000           # TVM, TW, TSR
        csrs mstatus, x5
        li   x5, 0x800              # MPP = S
        csrs mstatus, x5
        la   x5, 1f
        csrw mepc, x5
        mret
1:      wfi                         # TW: illegal in S
        sfence.vma                  # TVM: illegal
        csrr x7, satp               # TVM: illegal
        la   x5, 2f
        csrw sepc, x5
        sret                        # TSR: illegal
2:      addi x8, x8, 1
        ecall                       # back to M
        li   x5, 0x700000
        csrc mstatus, x5
        wfi                         # fine in M
        csrr x9, mstatus
    """, {"mode": "S", "pages": "mega"}),
    "satp_off": ("""
        csrr x5, satp               # S may turn translation off ...
        csrw satp, x0
        li   x6, 0x80000000
        add  x7, x19, x0
        ld   x8, 0(x7)              # (physical now)
        csrw satp, x5               # ... and on again (refetch with translation)
        li   x28, %d
        add  x28, x28, x19
        ld   x9, 0(x28)
        li   x10, -1                # unsupported mode: write ignored
        csrw satp, x10
        csrr x11, satp
    """ % (programs.alias_va("rw") - 0x8000_0000), {"mode": "S", "pages": "4k"}),
}


@pytest.mark.parametrize("name", list(PAGED_DIRECTED))
def test_paged(name):
    body, cfg = PAGED_DIRECTED[name]
    check_vs_iss(f"paged_{name}", programs.wrap(body, paged=cfg), min_traps=1)


def _into_a_page_without_x() -> str:
    """Straight-line code that runs out of its page into one that may not be executed, entered at different distances
    from the end and behind a divide: the parcel buffer is full then, and the fault stands in every place behind
    other instructions. Once with 32-bit instructions, once with 16-bit ones."""
    body = """
        li   x6, 8191
        add  x20, x19, x6
        srli x20, x20, 12
        slli x20, x20, 12                # the beginning of a page: not executable. In front of it, code
        li   x7, 0x80000000
        sub  x7, x20, x7
        srli x7, x7, 12
        slli x7, x7, 3
        la   x8, pt_l0
        add  x7, x7, x8
        ld   x8, 0(x7)
        andi x8, x8, -9
        sd   x8, 0(x7)
        li   x13, -1
        li   x14, 1
"""
    for word, step in ((0x0010_0513, 4), (0x4505_4505, 2)):          # li x10, 1 / c.li, twice
        body += f"""
        li   x6, {word:#x}
        addi x7, x20, -512
1:      sw   x6, 0(x7)
        addi x7, x7, 4
        bne  x7, x20, 1b
        fence.i
        sfence.vma
"""
        for n in (*range(40, 52), *range(72, 84)):
            body += f"        divu x12, x13, x14\n        jalr x1, {-step * n}(x20)\n"
    return programs.wrap(body, paged={"mode": "S", "pages": "4k"})


def test_fetch_fault_behind_other_instructions():
    res = check_vs_iss("fetch_fault_behind", _into_a_page_without_x(), min_traps=48, bp_check=True)
    assert [t[0] for t in res["traps"]].count(12) == 48, res["traps"]
    if sim.OOO and sim.WIDTH == 3:
        assert res["ooo_seen"]["fetch marker behind two instructions"] >= 4, res["ooo_seen"]


def test_fetch_permission_after_privilege_change():
    """The I-TLB has the page and the I$ the line, both just used, but now the privilege is another one, without an
    SFENCE.VMA: S may not execute a U page, nor U an S page. Each has to fault, and nothing of it to run."""
    to_s = """
        li   x12, 0x1800
        csrc mstatus, x12
        li   x12, 0x800
        csrs mstatus, x12
        la   x12, {0}f
        csrw mepc, x12
        mret
{0}:
"""
    body = """
        li   x6, 4096
        add  x5, x19, x6                 # its page will be for U
        li   x7, 0x00100513              # li x10, 1 / ecall (goes on in M) / ret
        sw   x7, 0(x5)
        li   x7, 0x00000073
        sw   x7, 4(x5)
        sw   x7, 16(x5)                  # ecall / jr x22
        li   x7, 0x00008067
        sw   x7, 8(x5)
        li   x7, 0x000B0067
        sw   x7, 20(x5)
        fence.i
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7
        ld   x7, 0(x6)
        ori  x7, x7, 0x10
        sd   x7, 0(x6)
        sfence.vma
        li   x13, 0x100                  # SPP
""" + ("""
        la   x1, 1f
        csrw sepc, x5
        csrc sstatus, x13
        sret                             # U runs its page
1:""" + to_s.format(2) + """
        jalr x1, 0(x5)                   # S must not
        la   x22, 4f
        addi x1, x5, 16
        la   x12, 3f
        csrw sepc, x12
        csrc sstatus, x13
        sret                             # and U not this one
        .balign 4
3:      addi x16, x16, 1
        addi x16, x16, 1
4:""" + to_s.format(5)) * 4
    res = check_vs_iss("fetch_permission", programs.wrap(body, paged={"mode": "S", "pages": "4k"}), min_traps=16)
    assert [t[0] for t in res["traps"]].count(12) == 8, res["traps"]


ITLB2_EVENTS = [
    "I-TLB: found in the second level", "I-TLB: not there either", "I-TLB: another page in its place",
    "I-TLB: redirect during the lookup", "I-TLB: superpage in the second level",
]


def test_itlb_second_level():
    """Functions in more pages than the I-TLB holds, called in turn: 4 KiB pages, megapages, and
    pages that share a place in the second level. Then some are mapped elsewhere."""
    leaf = programs.PTE_V | programs.PTE_R | programs.PTE_W | programs.PTE_X | programs.PTE_A | programs.PTE_D
    n = 12
    alias = lambda k, page: f"8f + {page} * 4096 + {programs.ALIAS_VA + (k << 21) - 0x8000_0000:#x}"  # noqa: E731
    calls = [f"8f + {k} * 4096" for k in range(n)] + [alias(20 + k, n + k) for k in range(n)]
    calls += [alias(40, 0), alias(41, 1)]                 # the place of pages 0 and 1
    body = """
        la   x5, pt_alias
        li   x6, 0x80000000
        srli x6, x6, 2
        ori  x6, x6, %d
""" % leaf + "".join(f"        sd   x6, {8 * k}(x5)\n" for k in [*range(20, 20 + n), 40, 41]) + f"""
        la   x7, 8f                 # x7: PTE of page 0
        li   x6, 0x80000000
        sub  x7, x7, x6
        srli x7, x7, 12
        slli x7, x7, 3
        la   x6, pt_l0
        add  x7, x7, x6
        sfence.vma
        li   x9, 16                 # rounds: 8, then 8 with other pages
1:      la   x20, 7f
        li   x8, {len(calls)}
2:      ld   x5, 0(x20)
        addi x20, x20, 8
        jalr x1, 0(x5)
        addi x8, x8, -1
        bnez x8, 2b
        addi x9, x9, -1
        li   x6, 8
        bne  x9, x6, 3f
        ld   x5, 32(x7)             # page 3 becomes page 4
        sd   x5, 24(x7)
        sfence.vma
3:      li   x6, 4
        bne  x9, x6, 4f
        ld   x5, 48(x7)             # page 5 becomes page 6: only that one is flushed
        sd   x5, 40(x7)
        la   x5, 8f + 5 * 4096 + 72
        sfence.vma x5
4:      bnez x9, 1b
        j    9f
        .balign 8
7:      .dword {", ".join(calls)}
        .option push
        .option norvc
        .balign 4096
8:
""" + "".join(f"        addi x11, x11, {k + 1}\n        slli x12, x11, {k % 7}\n        xor  x13, x13, x12\n"
              f"        beqz x0, 6f\n5:      jalr x0, 0(x1)\n        .space 4096 - 20 - {4 * k + 4}\n"
              # (a branch near the end of the page: until it is known, fetch runs into the next one)
              f"6:      beqz x0, 5b\n        .balign 4096\n" for k in range(2 * n)) + "9:      .option pop\n"
    res = check_vs_iss("itlb2", programs.wrap(body, paged={"mode": "S", "pages": "4k"}), mem_check=True)
    seen = res["mem_seen"]
    assert all(seen[what] >= 1 for what in ITLB2_EVENTS), {what: seen[what] for what in ITLB2_EVENTS}
    assert seen["I-TLB: found in the second level"] > 16 * (2 * n) * 3 // 4, seen


# --------------------------------------------------------- fetch from RAM only
# Reading a device may change it, so nothing but RAM is ever fetched from: anything else is
# an access fault. rv64_axi_check ends the simulation if fetch puts such a read on the bus.
# One indirect jump visits all the places in turn, and a function in RAM in between. So its
# target is predicted wrongly every time, half of the time as a place that isn't RAM.
#
# {p}: m or s, the mode it runs and traps in. Resumes at x1; xtval goes to x21, x21 + 8, ...
_VISIT = """
        .option push
        .option norvc
        mv   x21, x31
        la   x5, 2f
        csrw {p}tvec, x5
        la   x20, 5f
        li   x9, 1
        fence.i
1:      ld   x5, 0(x20)
        addi x20, x20, 8
        beqz x5, 6f
        divu x5, x5, x9             # (the jump has to wait)
        jalr x1, 0(x5)
        addi x7, x7, 1
        j    1b
        .balign 4
2:      csrr x22, {p}tval
        sd   x22, 0(x21)
        addi x21, x21, 8
        csrw {p}epc, x1
        {p}ret
3:      addi x8, x8, 1
        jalr x0, 0(x1)
        .balign 8
5:      {places}
        .dword 0
6:      .option pop
"""
# The last word of RAM: C.JR x1, and the first half of a 32-bit instruction
RAM_END = 0xF000_0000
_END_OF_RAM = f"""
        li   x5, {RAM_END - 4:#x}
        li   x6, 0x05138082
        sw   x6, 0(x5)
"""


def _visit(p: str, places: list) -> str:
    return _VISIT.format(p=p, places="\n        ".join(f".dword {a}, 3b" for a in places))


def _check_fetch_faults(res: dict, expected: list[tuple[int, int, int]], n_tval: int) -> None:
    """expected: (cause, mepc, mtval) of the first traps; the program stored n_tval mtvals."""
    first = programs.sig_index(31) + 2           # the scratch buffer comes after the registers
    words = res["signature"][first:first + 2 * n_tval]
    tvals = [lo | hi << 32 for lo, hi in zip(words[::2], words[1::2])]
    got = [(c, pc) for c, pc, _ in res["traps"]]
    assert got[:len(expected)] == [e[:2] for e in expected], [(c, hex(pc)) for c, pc in got]
    assert tvals == [e[2] for e in expected][:n_tval], [hex(t) for t in tvals]
    # fetch stopped at such an address more often than the program went there
    assert res["mem_seen"]["fetch outside RAM"] > sum(c == 1 for c, _ in got), res["mem_seen"]


def test_fetch_outside_ram():
    """Jumps to devices and to where nothing is, in M mode without translation."""
    bad = [0x0200_0000, 0x0200_BFF8,             # CLINT: msip, mtime
           0xF000_0000, 0xF000_1000,             # test I/O, UART receive buffer
           0xF400_0000, 0xF420_0004,             # PLIC, its claim register
           0x10, 0x7FFF_FFFE, 0xFFFF_FFFE,
           (1 << 32) + RAM_END - 4, (1 << 63) + RAM_END - 4]      # (low 32 bits: in RAM)
    end = [RAM_END - 4, RAM_END - 2]             # runs; its second half isn't in RAM
    body = _END_OF_RAM + "        csrr x18, mtvec\n" + _visit("m", bad + end) + "        csrw mtvec, x18\n"
    res = check_vs_iss("fetch_outside_ram", programs.wrap(body), mem_check=True)
    _check_fetch_faults(res, [(1, a, a) for a in bad] + [(1, RAM_END - 2, RAM_END)], len(bad) + 1)
    assert len(res["traps"]) == len(bad) + 1


def test_fetch_outside_ram_paged():
    """The same in S mode, through executable pages of every size. Page faults go first."""
    leaf = programs.PTE_V | programs.PTE_R | programs.PTE_W | programs.PTE_X | programs.PTE_A | programs.PTE_D
    giga = 0x1_4000_0000 - 0xC000_0000                    # root[5]: the end of RAM and the I/O
    mega = {16: (0x0200_0000, leaf), 17: (0xF000_0000, leaf), 18: (0xF420_0000, leaf),
            19: (0xF000_0000, leaf & ~programs.PTE_X)}    # entries of pt_alias
    va = {k: programs.ALIAS_VA + (k << 21) for k in mega}
    places = [va[16], va[16] + 0xBFF8, va[17], va[17] + 0x1000, va[18] + 4,
              giga + 0xF000_1000, giga + 0xF420_0004,
              giga + RAM_END - 4, giga + RAM_END - 2,     # runs; its second half isn't in RAM
              va[19] + 0x1000, 0xF000_1000,               # not executable: page faults
              "7b",                                       # the same with 4 KiB pages
              va[17] + 0x1000]
    body = _END_OF_RAM + f"""
        la   x5, pt_root
        li   x6, {(0xC000_0000 >> 2) | leaf:#x}
        sd   x6, 40(x5)
        la   x5, pt_alias
""" + "".join(f"        li   x6, {(pa >> 2) | flags:#x}\n        sd   x6, {8 * k}(x5)\n"
              for k, (pa, flags) in mega.items()) + f"""
        la   x5, 8f                 # the page behind 7: becomes the UART's
        li   x6, 0x80000000
        sub  x5, x5, x6
        srli x5, x5, 12
        slli x5, x5, 3
        la   x6, pt_l0
        add  x5, x5, x6
        li   x6, {(0xF000_1000 >> 2) | leaf:#x}
        sd   x6, 0(x5)
        sfence.vma
        j    9f
        .balign 4096
        .space 4094
7:      .hword 0x0513               # half of an ADDI
8:      .space 4096
9:
""" + _visit("s", places) + f"""
        .option push
        .option norvc
        ecall                       # (paged handler) continue in M, and from there go
        li   x5, 0x1800             # to the last one again, but in U. This page of S
        csrc mstatus, x5            # is still in the I-TLB: a page fault
        li   x5, {va[17] + 0x1000:#x}
        csrw mepc, x5
        la   x25, 2f
        la   x1, 1f                 # then U, through the alias it may execute
        li   x5, {programs.alias_va("other_u_x") - 0x8000_0000:#x}
        add  x1, x1, x5
        mret
1:      mv   x1, x25                # and back: M gets a fault behind the ECALL
        ecall
2:      .option pop
"""
    res = check_vs_iss("fetch_outside_ram_paged", programs.wrap(
        body, paged={"mode": "S", "pages": "4k", "medeleg": 1 << 1 | 1 << 12}), mem_check=True)
    straddler = next(pc for _, pc, _ in res["traps"] if pc & 0xFFF == 0xFFE and pc >> 31 == 1)
    expected = [(1, a, a) for a in places[:7]] + [
        (1, giga + RAM_END - 2, giga + RAM_END),
        (12, va[19] + 0x1000, va[19] + 0x1000), (12, 0xF000_1000, 0xF000_1000),
        (1, straddler, straddler + 2), (1, va[17] + 0x1000, va[17] + 0x1000)]
    traps = [(c, pc) for c, pc, _ in res["traps"]]
    assert traps[len(expected)][0] == 9 and traps[len(expected) + 1] == (12, va[17] + 0x1000), traps
    _check_fetch_faults(res, expected, len(expected))


# ---------------------------------------------------------------- interrupts
@pytest.mark.parametrize("op", ["amoadd.d x5, x6, (x31)", "lw x5, 0(x11)"], ids=["atomic", "device"])
def test_interrupt_around_special_access(op):
    """A timer interrupt in every cycle around an atomic or a device access:
    it happens exactly once."""
    body = f"""
        .option push
        .option norvc
        li   x6, 1
        li   x10, 0x2004000          # mtimecmp
        li   x11, 0x2000000          # msip
        li   x21, 0
1:      csrr x16, time
        add  x16, x16, x21
        sd   x16, 0(x10)
        addi x7, x7, 1
        {op}
        add  x8, x8, x5
        {op}
        add  x8, x8, x5
        addi x21, x21, 1
        li   x22, 70
        bne  x21, x22, 1b
        li   x16, 0                  # (not modelled)
        .option pop
    """
    check_vs_iss(f"irq_special_{op.split()[0].replace('.', '_')}", programs.wrap(body, irq={"timer_first": 100_000_000}),
                 min_irqs=25, mem_maxlat=0)


# A load on a mispredicted path starts a page walk; the branch resolves some
# cycles into it (every distance, from the length of a divide), and the right
# path goes on with something the unfinished walk could spoil.
# x5: page P, x6: its PTE (evicted from the D$, on a slow memory), x7: its
# value, x8: PTE of the next page, x28: an unmapped address
_SQUASHED_WALKS = {
    # (address loaded on the wrong path, right path)
    "fault": ("x28", "ld   x13, 0(x5)"),
    "uncached": ("x29", "ld   x13, 0(x5)"),
    # P moves to the next page while its old entry is being read, then back
    "remap": ("x5",
              "sd   x8, 0(x6)\n    sfence.vma\n    ld   x13, 0(x5)\n    sd   x7, 0(x6)"),
    # the flush comes at once: also during a walk that a second-level cache makes short
    "flush": ("x5", "sfence.vma\n    ld   x13, 0(x5)"),
}


def squashed_walk(kind: str) -> str:
    wrong, right = _SQUASHED_WALKS[kind]
    body = f"""
        li   x5, 28664               # (not a page that the 5 lines below are in)
        add  x5, x19, x5
        li   x6, 0x80000000
        sub  x6, x5, x6
        srli x6, x6, 12
        slli x6, x6, 3
        la   x7, pt_l0
        add  x6, x6, x7             # PTE of x5's page
        ld   x7, 0(x6)
        ld   x8, 8(x6)
        li   x9, 4096
        add  x9, x5, x9
        sd   x5, 0(x5)
        sd   x9, 0(x9)
        li   x28, {programs.alias_va("invalid"):#x}
        li   x29, 0x2000000
        li   x9, 4095                # 5 lines in the PTE's cache set
        add  x20, x19, x9
        not  x10, x9
        and  x20, x20, x10
        srli x9, x9, 5
        slli x9, x9, 5
        and  x9, x6, x9
        add  x20, x20, x9
        li   x9, 4096
        add  x21, x20, x9
        add  x22, x21, x9
        add  x10, x22, x9
        add  x18, x10, x9
        la   x23, pt_root
        la   x24, pt_l1
        li   x11, 1
    """
    # Now without walks, and one after the other: evicts P's PTE
    lines = ["x20", "x21", "x22", "x10", "x18"]
    evict = "".join(f"ld   x9, 0({a})\n        and  x9, x9, x0\n        add  {b}, {b}, x9\n        "
                    for a, b in zip(lines, lines[1:] + lines[:1]))
    # P's PTE also leaves the second-level cache (after the walks above: they, or a prefetch, may bring it back)
    far = programs.out_of_caches("x6", tmp="x9") + "        and  x9, x9, x0\n        add  x20, x20, x9" if sim.L2 else ""
    for k in range(64):
        slow = "divu x14, x14, x11" if k >= 32 else ""
        body += f"""
        sfence.vma
        ld   x9, 512(x6)             # every page used below: in the D-TLB
        ld   x9, 16(x23)
        ld   x9, 0(x24)
        ld   x9, 0(x20)
        ld   x9, 0(x21)
        ld   x9, 0(x22)
        ld   x9, 0(x10)
        ld   x9, 0(x18)
        {far}
        {evict}
        ld   x13, 16(x23)            # but the upper levels are in the D$
        ld   x13, 0(x24)
        and  x9, x9, x0              # the walk and the divide both start
        add  x17, {wrong}, x9        # when the last load is back
        li   x14, {1 << 2 * (k % 32):#x}
        add  x14, x14, x9
        {slow}
        divu x14, x14, x11
        bnez x14, 1f
        lw   x12, 0(x17)
        .balign 32
1:      {right}
        xor  x15, x15, x13
        add  x16, x15, x16
"""
    return programs.wrap(body, paged={"mode": "S", "pages": "4k"})


@pytest.mark.parametrize("kind", list(_SQUASHED_WALKS))
def test_squashed_walk(kind):
    check_vs_iss(f"squashed_walk_{kind}", squashed_walk(kind), mem_minlat=40, mem_maxlat=0)


def test_irq_timer():
    body = """
1:      addi x1, x1, 1
        xor  x2, x2, x1
        li   x3, 6
        blt  x25, x3, 1b       # spin until 6 timer interrupts
        csrr x4, mip           # timer re-armed: MTIP clear
    """
    res = check_vs_iss("irq_timer", programs.wrap(body, irq={"timer_first": 300}),
                       min_irqs=6)
    assert {t[0] for t in res["traps"]} == {IRQ_BIT | 7}


_PATCHES = {                   # encodings that replace a jump
    "addi": 0x00168693,        # addi x13, x13, 1
    "mul": 0x02C686B3,         # mul  x13, x13, x12
    "load": 0x000FB683,        # ld   x13, 0(x31)
    "store": 0x00DFB423,       # sd   x13, 8(x31)
    "csr": 0x340026F3,         # csrr x13, mscratch
    "illegal": 0x00000000,
}


@pytest.mark.parametrize("kind", list(_PATCHES))
def test_false_jump_and_interrupt(kind):
    """An instruction predicted as a jump, because it was one until it got
    patched, with a timer interrupt in every cycle around it: fetch must go on
    behind it, and an interrupt must not return to the predicted target."""
    body = f"""
        .option push
        .option norvc
        la   x5, 5f
        lw   x7, 0(x5)               # the jump
        li   x8, {_PATCHES[kind]:#x}
        li   x10, 0x2004000          # mtimecmp
        li   x21, 0                  # interrupt after this many cycles
1:      sw   x7, 0(x5)
        fence.i
        jal  x15, 4f                 # trains the predictor
        sw   x8, 0(x5)
        fence.i
        csrr x16, time
        add  x16, x16, x21
        sd   x16, 0(x10)
        jal  x15, 4f                 # patched now, but predicted to jump
        addi x21, x21, 1
        li   x22, 90
        bne  x21, x22, 1b
        j    7f
        .balign 64
4:      addi x11, x11, 1
        addi x11, x11, 1
5:      j    6f
        addi x6, x6, 1               # skipped by the jump only
        addi x6, x6, 1
6:      addi x12, x12, 1
        jr   x15
7:      .option pop
        li   x16, 0                  # (not modelled)
    """
    res = check_vs_iss(f"false_jump_{kind}", programs.wrap(body, irq={"timer_first": 100_000_000}),
                       min_irqs=80, mem_maxlat=0, bp_check=kind == "illegal")
    if kind == "illegal":              # (ends in a trap, which doesn't count as a mispredict)
        seen = res["ooo_seen" if sim.OOO else "bp_seen"]
        assert seen["illegal, predicted to jump"] >= 80, seen
    else:
        assert res["mispredicts"] >= 90, res["mispredicts"]


def test_irq_software_and_masking():
    body = """
        lui  x28, 0x2004        # mtimecmp = 0: timer pending the whole time,
        sw   x0, 0(x28)         # but MTIE is off, so it must never be taken
        sw   x0, 4(x28)
        csrci mstatus, 8        # mask
        lui  x28, 0x2000
        li   x29, 1
        sw   x29, 0(x28)        # raise MSIP while masked
        nop
        nop
        csrr x1, mip            # MSIP pending (8), not taken
        mv   x2, x25            # 0
        csrsi mstatus, 8        # unmask: taken on the next instruction
        addi x3, x25, 0         # 1
        csrr x4, mip            # cleared by the handler
        lui  x28, 0x2000
        li   x29, 1
        sw   x29, 0(x28)        # raise again while enabled
        addi x5, x25, 0
        addi x6, x25, 0
        addi x7, x25, 0
        addi x8, x25, 0
    """
    res = check_vs_iss("irq_software", programs.wrap(body, irq={"software": True}),
                       min_irqs=2)
    assert all(t[0] == IRQ_BIT | 3 for t in res["traps"])


# What allows interrupts changes, with one pending or just arriving. Allowed again: it must be taken before the next
# instruction. Forbidden: it may come before that, but not any more afterwards. Each way to say it, at every distance
# from the write that raises it. x10: an interrupt's bit in mie (software), x12: MPIE
_IRQ_SWITCH = {
    "mie_bit": ("csrsi mstatus, 8", "csrci mstatus, 8"),
    "mie": ("csrw  mie, x10", "csrw  mie, x0"),
    "mideleg": ("csrw  mideleg, x0", "csrw  mideleg, x11"),       # (a delegated one doesn't interrupt M)
    "mret": ("la x21, 7f\n csrw mepc, x21\n csrs mstatus, x20\n csrs mstatus, x12\n mret\n7:",
             "la x21, 7f\n csrw mepc, x21\n csrs mstatus, x20\n csrc mstatus, x12\n {raise}\n mret\n7:"),
}


@pytest.mark.parametrize("kind", list(_IRQ_SWITCH))
def test_irq_and_what_allows_it(kind):
    on, off = _IRQ_SWITCH[kind]
    sup = kind == "mideleg"                              # supervisor software interrupt: only that can be delegated
    raise_ = "csrs  mip, x11" if sup else "sw    x13, 0(x14)"
    body = f"""
        la   x9, 8f
        csrw mtvec, x9
        li   x10, 8
        li   x11, 2
        li   x12, 0x80
        li   x20, 0x1800                 # (MPP: MRET stays in M)
        li   x13, 1
        li   x14, 0x2000000
        li   x25, 0
        csrs mstatus, x12
        csrw mie, {"x11" if sup else "x10"}
        csrsi mstatus, 8
        j    1f

        .balign 4
8:      csrr x29, mcause
        bgez x29, 9f
        addi x25, x25, 1
        sw   x0, 0(x14)
        lw   x29, 0(x14)
        csrc mip, x11
        csrr x28, mepc
        csrw mepc, x21                   # as before the interrupt
        csrc mstatus, x12
        csrsi mstatus, 8
        jr   x28
9:      j    trap_handler
1:
"""
    for n in range(24):
        wait = "        addi x15, x15, 1\n" * n
        forbid = off.replace("{raise}", raise_ + "\n" + wait) if "{raise}" in off else f"{raise_}\n{wait}        {off}"
        body += f"""
        {forbid}
        mv   x5, x25                     # (taken by now, or not until it is allowed)
        addi x16, x16, 1
        mul  x17, x16, x16
        ld   x18, 0(x31)
        addi x16, x16, 1
        divu x17, x16, x13
        mv   x6, x25
        beq  x5, x6, 2f
        ebreak                           # taken although forbidden
2:      {raise_}
        fence
        {"csrr x7, mip" if sup else "lw   x7, 0(x14)"}
        mv   x5, x25
        {on}
        mv   x6, x25
        addi x5, x5, 1
        beq  x5, x6, 3f
        ebreak                           # not taken at once
3:
"""
    body += "        csrw mie, x0\n        csrci mstatus, 8\n"
    res = check_vs_iss(f"irq_switch_{kind}", programs.wrap(body), min_irqs=24, mem_maxlat=0)
    assert {t[0] for t in res["traps"]} == {IRQ_BIT | (1 if sup else 3)}, res["traps"]
    assert len(res["traps"]) > 24, "never taken before it was forbidden"


# All interrupts but the external one to M are pending when a mode is entered that allows them: they must come in the
# order of the specification, those for M first: MSI, MTI, SEI, SSI, STI. In S and U, both with the supervisor's
# delegated and not
@pytest.mark.parametrize("deleg", [0, 0x222], ids=["kept", "delegated"])
@pytest.mark.parametrize("mode", ["M", "S", "U"])
def test_irq_priority(mode, deleg):
    if mode == "M" and deleg:
        pytest.skip("delegated ones don't interrupt M (test_irq_and_what_allows_it)")
    mpp = {"M": 0x1880, "S": 0x880, "U": 0x80}[mode]
    body = f"""
        csrci mstatus, 8
        la   x9, 8f
        csrw mtvec, x9
        la   x9, 9f
        csrw stvec, x9
        li   x14, 0x2000000
        li   x15, 0x2004000
        li   x25, 0
        li   x11, 0x222
        csrs mip, x11
        li   x13, 1
        sw   x13, 0(x14)
        sd   x0, 0(x15)
        ld   x13, 0(x15)
        fence
        li   x11, {deleg}
        csrw mideleg, x11
        li   x11, 0x2AA
        csrw mie, x11
        li   x12, 0x1800
        csrc mstatus, x12
        li   x12, {mpp}
        csrs mstatus, x12
        csrsi sstatus, 2
        la   x21, 1f
        csrw mepc, x21
        li   x5, 5
        mret
1:      bne  x25, x5, 1b
        ecall

        .balign 4
8:      csrr x29, mcause
        bgez x29, 5f
        addi x25, x25, 1
        andi x29, x29, 31
        addi x28, x29, -3
        beqz x28, 2f
        addi x28, x29, -7
        beqz x28, 3f
        li   x28, 1
        sll  x28, x28, x29
        csrc mip, x28
        mret
2:      sw   x0, 0(x14)
        lw   x28, 0(x14)
        mret
3:      li   x28, -1
        sd   x28, 0(x15)
        ld   x28, 0(x15)
        mret

        .balign 4
9:      csrr x29, scause                 # (its sources can't all be cleared in S: not enabled any more)
        addi x25, x25, 1
        andi x29, x29, 31
        li   x28, 1
        sll  x28, x28, x29
        csrc sie, x28
        sret

5:      csrw mie, x0
        csrw mip, x0
        csrw mideleg, x0
        la   x28, trap_handler
        csrw mtvec, x28
        li   x28, 0x1800
        csrs mstatus, x28
        la   x28, 6f
        csrw mepc, x28
        mret
6:
"""
    res = check_vs_iss(f"irq_priority_{mode}_{deleg}", programs.wrap(body), min_irqs=5, mem_maxlat=0)
    assert [t[0] ^ IRQ_BIT for t in res["traps"] if t[0] & IRQ_BIT] == [3, 7, 9, 1, 5], res["traps"]


def test_irq_external_during_long_ops():
    # Interrupts constantly arriving while divides, loads and branches run
    body = "".join(f"""
        li   x1, {0x7fff0000 + i * 977}
        li   x2, {i + 3}
        div  x3, x1, x2
        rem  x4, x1, x2
        lw   x5, {4 * i}(x31)
        add  x6, x5, x3
        beq  x6, x0, .+8
        sw   x6, {4 * i}(x31)
        mul  x7, x6, x4
    """ for i in range(30))
    check_vs_iss("irq_external", programs.wrap(body, irq={"external": True}),
                 min_irqs=5, ext_irq={"seed": 5, "min_gap": 5, "max_gap": 60})


@pytest.mark.parametrize("seed", range(N_RANDOM_IRQ))
def test_random_irq(seed):
    irq = {"timer_first": 200 + 37 * seed, "external": True, "software": True}
    check_vs_iss(f"random_irq_{seed}", programs.random_program(1000 + seed, irq=irq),
                 min_irqs=1, ext_irq={"seed": seed, "min_gap": 10, "max_gap": 200})


# ---------------------------------------------------------------------------
# 2. Random programs
# ---------------------------------------------------------------------------
@pytest.mark.parametrize("seed", range(N_RANDOM))
def test_random(seed):
    check_vs_iss(f"random_{seed}", programs.random_program(seed))


def paged_config(seed: int) -> dict:
    """S / U body x 4 KiB pages / one megapage, in turn."""
    return {"mode": "SU"[seed % 2], "pages": ("4k", "mega")[(seed // 2) % 2]}


@pytest.mark.parametrize("seed", range(N_RANDOM_PAGED))
def test_random_paged(seed):
    check_vs_iss(f"random_paged_{seed}",
                 programs.random_program(2000 + seed, paged=paged_config(seed)))


@pytest.mark.parametrize("seed", range(N_RANDOM_PAGED // 2))
def test_random_paged_irq(seed):
    irq = {"timer_first": 400 + 53 * seed, "external": True, "software": True}
    check_vs_iss(f"random_paged_irq_{seed}",
                 programs.random_program(3000 + seed, irq=irq, paged=paged_config(seed)),
                 min_irqs=1, ext_irq={"seed": seed, "min_gap": 10, "max_gap": 200})


# ---------------------------------------------------------------------------
# 3. Cycle-exact timing
#
# The measured body is bracketed by reads of mcycle, minstret and the
# performance counters, so the numbers cover the body only. Results land in
#   x24 cycles, x21 instructions, x22 mispredicts,
#   x16 I$ misses, x17 D$ misses.
# The ISS can't model cycles, mispredicts or misses, so those words are left
# out of the RTL-vs-ISS comparison (the instruction count is still compared).
# Timing runs use the fastest fixed memory latency and, by default, measure
# the second of two passes (warm caches and predictor).
#
# Dual issue makes the start and end of a body pair differently with the
# surrounding counter reads, so throughput is measured as a slope: the
# difference between bodies of 2N and N repetitions.
# ---------------------------------------------------------------------------
N = 32
# each register is two signature words (low, high)
SIG_X16, SIG_X17, SIG_X21, SIG_X22, SIG_X24 = (programs.sig_index(r) for r in (16, 17, 21, 22, 24))
UNMODELLED = tuple(i + h for i in (SIG_X16, SIG_X17, SIG_X22, SIG_X24) for h in (0, 1))


def timed(body: str, warm: bool = True) -> str:
    """Bracket `body` with counter reads. With warm=True the body runs twice
    and the second pass is the one measured."""
    measure = f"""
    csrr x16, mhpmcounter4
    csrr x17, mhpmcounter5
    csrr x21, minstret
    csrr x22, mhpmcounter3
    csrr x24, mcycle
{body}
    csrr x23, mcycle
    sub  x24, x23, x24
    csrr x23, mhpmcounter3
    sub  x22, x23, x22
    csrr x23, minstret
    sub  x21, x23, x21
    csrr x23, mhpmcounter5
    sub  x17, x23, x17
    csrr x23, mhpmcounter4
    sub  x16, x23, x16
    li   x23, 0
"""
    # Timing expectations are written for 32-bit code
    if not warm:
        return f"""
    .option push
    .option norvc
    .balign 16
{measure}
    .option pop
"""
    return f"""
    .option push
    .option norvc
    li   x18, 2
    .balign 16
95:
{measure}
    addi x18, x18, -1
    bnez x18, 95b
    .option pop
"""


LINE = 32          # cache line bytes (both caches)


def cycles_of(name: str, body: str, warm: bool = True, fp: bool = False) -> dict:
    # Fixed, minimum memory latency: cycle counts must be deterministic
    res = check_vs_iss(f"timing_{name}", programs.wrap(timed(body, warm), fp=fp),
                       ignore_words=UNMODELLED, mem_maxlat=0, fp=fp)
    sig = res["signature"]
    return {"cycles": sig[SIG_X24], "instret": sig[SIG_X21], "mispredicts": sig[SIG_X22],
            "imiss": sig[SIG_X16], "dmiss": sig[SIG_X17]}


def slope(name: str, unit: str) -> float:
    """Cycles per repetition of `unit`, from bodies of 2N and N repetitions."""
    a = cycles_of(f"{name}_n", unit * N)
    b = cycles_of(f"{name}_2n", unit * (2 * N))
    return (b["cycles"] - a["cycles"]) / N


def test_timing_dual_issue_ipc():
    # Independent ALU ops pair up: 2 per cycle (out of order 3: `per`). A dependent chain can't.
    per = lambda n: pytest.approx(n / sim.WIDTH, abs=0.05)  # noqa: E731
    assert slope("ipc_indep", "    add x1, x11, x12\n    add x2, x13, x14\n") == per(2)
    assert slope("ipc_dep", "    add x1, x1, x2\n    add x1, x1, x2\n") == 2.0
    # LUI/AUIPC/OP-IMM are lane-1 capable too
    assert slope("ipc_mix", "    addi x1, x11, 1\n    lui x2, 5\n    auipc x3, 0\n    xori x4, x12, 3\n") == per(4)
    # Only lane 0 does loads and multiplies: they pair with an ALU op, not each other
    assert slope("ipc_ld_alu", "    lw x1, 0(x31)\n    add x2, x3, x3\n") == 1.0
    assert slope("ipc_ld_ld", "    lw x1, 0(x31)\n    lw x2, 4(x31)\n") == 2.0
    assert slope("ipc_mul_alu", "    mul x1, x11, x12\n    add x2, x3, x3\n") == 1.0


@in_order_only
def test_timing_load_use_and_forwarding():
    # lw; add-using-it: the add can't pair with its producer and waits one
    # cycle (load-use) -> 3 cycles per pair, vs 1 cycle when independent
    assert slope("lu_use", "    lw x1, 0(x31)\n    add x2, x1, x1\n") == 3.0
    # ALU -> ALU dependence across cycles is forwarded with no stall
    assert slope("fwd_alu", "    add x1, x1, x2\n") == 1.0


@in_order_only
def test_timing_cold_branches():
    # N distinct branches never taken before: the BTB has no entry, so each
    # taken branch or jump mispredicts (3 bubbles) and each not-taken branch
    # is free. Warm I$, cold BTB: `beq x18, x9` is not taken in the warm-up
    # pass (x18 = 2; no BTB allocation) and taken in the measured pass.
    taken = cycles_of("taken", "    li x9, 1\n" +
                      "".join("    beq x18, x9, .+8\n    nop\n" for _ in range(N)))
    not_taken = cycles_of("not_taken", "    li x9, 1\n" +
                          "".join("    bne x18, x18, .+8\n    nop\n" for _ in range(N)))
    assert (taken["mispredicts"], not_taken["mispredicts"]) == (N, 0)
    assert taken["imiss"] == not_taken["imiss"] == 0
    # taken: branch + 3 bubbles (nop skipped); not taken: branch + nop paired
    assert taken["cycles"] - not_taken["cycles"] == 3 * N
    # Unconditional jumps behave like taken branches on a cold BTB
    jal = cycles_of("jal", "".join("    jal x0, .+8\n    nop\n" for _ in range(N)), warm=False)
    beq = cycles_of("taken_cold", "".join("    beq x0, x0, .+8\n    nop\n" for _ in range(N)),
                    warm=False)
    assert jal["mispredicts"] == beq["mispredicts"] == N
    assert jal["cycles"] == beq["cycles"]


def test_timing_rvc_fetch():
    # The parcel buffer keeps two instructions per cycle (out of order three) flowing for 16-bit
    # and mixed 16/32-bit code, including 32-bit instructions that straddle
    # 8-byte fetch blocks
    rvc = ".option rvc\n"
    assert slope("rvc16", rvc + "    c.addi x1, 1\n    c.addi x2, 1\n") == 1.0
    assert slope("rvc_mix", rvc + "    addi x1, x1, 1\n    c.addi x2, 1\n") == 1.0
    assert slope("rvc_mix2", rvc + "    c.addi x1, 1\n    addi x2, x2, 1\n"
                 "    addi x3, x3, 1\n    c.addi x4, 1\n") == pytest.approx(4 / sim.WIDTH, abs=0.05)


@in_order_only
def test_timing_rvc_loop_branch_straddles():
    # A loop whose backward branch is a 32-bit instruction straddling two
    # fetch blocks is predicted exactly like one that doesn't straddle
    def loop(pre):
        return f"""
    .option rvc
    li   x5, 64
    .balign 8
1:
{pre}    .option norvc
    bne  x5, x0, 1b
    .option rvc
"""
    strad = cycles_of("rvc_strad", loop("    c.addi x6, 1\n    c.addi x7, 1\n    c.addi x5, -1\n"))
    plain = cycles_of("rvc_plain", loop("    c.addi x6, 1\n    c.addi x5, -1\n"))
    assert strad["mispredicts"] == plain["mispredicts"] <= 8, (strad, plain)
    # 4 vs 3 instructions per iteration, both 2 cycles per iteration
    assert strad["cycles"] - plain["cycles"] <= 8, (strad, plain)


def test_timing_jalr_odd_offset_predicted():
    # JALR clears bit 0 of its target: an odd rs1 + imm still matches the BTB
    # target, so a warm indirect jump does not mispredict
    body = """
    li   x5, 32
1:  la   x29, 2f + 1           # rs1 + imm is odd
    jalr x0, 0(x29)
    nop
2:  addi x5, x5, -1
    bnez x5, 1b
"""
    res = cycles_of("jalr_odd", body)
    # (gshare warm-up on the loop branch; the mutant without the mask adds 32)
    assert res["mispredicts"] <= 10, res


@in_order_only
def test_timing_mul_pipelined():
    # MUL_LATENCY=2: MUL runs in M1, one per cycle when independent, and a
    # dependent instruction waits one cycle (like load-use).
    # MUL_LATENCY=1: MUL in EX, no bubble.
    bubble = sim.MUL_LATENCY - 1
    assert slope("mul_indep", "    mul x1, x2, x3\n") == 1.0
    assert slope("mul_chain", "    mul x1, x1, x3\n") == 1.0 + bubble
    # MUL -> dependent ADD: never paired (2 cycles), plus the bubble
    assert slope("mul_use", "    mul x1, x2, x3\n    add x4, x1, x1\n") == 2.0 + bubble


@in_order_only
@pytest.mark.parametrize("a,b", [(0, 7), (1, 7), (1000, 7), (0x7FFF_FFFF, 3),
                                 (0x8000_0000_0000_0000, M64), (M64, 2),
                                 (0x7FFF_FFFF_FFFF_FFFF, 3), (12345, 0)])
def test_timing_div_early_out(a, b):
    # independent MULs (lane 0 only, 1 per cycle) as the baseline: the difference is the stall
    setup = f"    li x2, {a:#x}\n    li x3, {b:#x}\n"
    base = cycles_of(f"div_base_{a:x}_{b:x}", setup + "".join("    mul x1, x2, x3\n" for _ in range(N)))
    div = cycles_of(f"div_{a:x}_{b:x}", setup + "".join("    div x1, x2, x3\n" for _ in range(N)))
    stall = (div["cycles"] - base["cycles"]) / N
    assert stall == div_stall(a, b), f"DIV {a:#x}/{b:#x}: stall {stall}, expected {div_stall(a, b)}"
    assert div_stall(0x7FFF_FFFF, 3) == 17
    assert div_stall(0x7FFF_FFFF_FFFF_FFFF, 3) == 33


@in_order_only
def test_timing_trap_and_mret_cost():
    t = cycles_of("traps", "".join("    ecall\n" for _ in range(N)))
    n = cycles_of("trap_nops", "".join("    nop\n" for _ in range(N)))
    assert t["mispredicts"] == 0
    # ECALL does not retire; the handler's exception path does
    assert t["instret"] - n["instret"] == N * (programs.EXC_PATH_LEN - 1)
    # Each trap: found, then 3 bubbles in (OOO: less), the handler (some of it
    # dual-issued), 3 out
    per_trap = (t["cycles"] - n["cycles"]) / N
    bubbles = 2 if sim.OOO else 3
    assert per_trap <= 1 + bubbles + programs.EXC_PATH_LEN + bubbles, per_trap


@in_order_only
def test_timing_predictor_loop():
    body = """
        li   x1, 300
1:      addi x2, x2, 1
        addi x1, x1, -1
        bnez x1, 1b
    """
    res = cycles_of("bp_loop", body)
    # warm BTB; the 8-bit global history re-fills on entry, then only the exit
    assert res["mispredicts"] <= 10, res
    # addi+addi pair, bnez alone: 2 cycles/iteration plus 3 per mispredict
    assert res["cycles"] <= 2 * 300 + 3 * res["mispredicts"] + 4, res


def test_timing_predictor_call_return():
    # Two call sites for one function: the BTB alone would predict every
    # return to the last caller; the RAS predicts them all.
    body = """
        li   x8, 100
1:      call 3f
        addi x7, x7, 1
        call 3f
        addi x8, x8, -1
        bnez x8, 1b
        j    4f
3:      addi x2, x2, 1
        ret
4:      nop
    """
    res = cycles_of("bp_call", body)
    # 500 control transfers: calls, returns (RAS) and the loop all hit once
    # the global history has re-filled
    assert res["mispredicts"] <= 12, res


def test_timing_predictor_history_recovery():
    # A random (LFSR) branch, then one on the same condition: history makes
    # the second predictable, but only if a mispredicted first branch leaves
    # its real outcome in the recovered history. The inner loop fills the
    # rest of the history with the same bits every time.
    def prog(second):
        return f"""
        li   x8, 200
        li   x9, 0xACE1
1:      srli x10, x9, 1
        andi x11, x9, 1
        neg  x12, x11
        li   x13, 0xB400
        and  x12, x12, x13
        xor  x9, x10, x12
        li   x14, 10
2:      addi x14, x14, -1
        bnez x14, 2b
        beqz x11, 3f                # random
        addi x2, x2, 1
        nop
3:      nop
        nop
""" + "        nop\n" * (4 * sim.OOO) + f"""       # (the first block after a redirect isn't looked up by history: 16 bytes out of order)
        {second}
        addi x3, x3, 1
        nop
4:      addi x8, x8, -1
        bnez x8, 1b
        """
    a = cycles_of("bp_hist", prog("beqz x11, 4f"))
    b = cycles_of("bp_hist_ref", prog("nop"))
    assert b["mispredicts"] > 60, b                  # the first one really is random
    assert a["mispredicts"] <= b["mispredicts"] + 12, (a, b)


def test_timing_predictor_long_history():
    # An inner loop of 25 rounds: only a history longer than that knows when it ends
    # (two bits per taken branch: the 80-bit one). Then every round is predicted.
    body = """
        li   x8, 60
1:      li   x9, 25
2:      addi x2, x2, 1
        addi x9, x9, -1
        bnez x9, 2b
        addi x8, x8, -1
        bnez x8, 1b
    """
    res = cycles_of("bp_long", body)
    # (without it: one per round of the outer loop, 60)
    assert res["mispredicts"] <= 25, res


@pytest.mark.parametrize("kind", ["many", "same_set"])
def test_timing_predictor_btb_reach(kind):
    # many: 3000 jumps, each in a block of its own. same_set: jumps at the same place in five pieces of
    # 32 KiB, which all want the same entry of way 0; way 1 has a different one for each.
    if kind == "many":
        body = "        .balign 8\n" + "        j    .+8\n        .balign 8\n" * 3000
        calm = 30
    else:
        body = "        li   x8, 40\n1:      la   x5, 2f\n        jr   x5\n        .balign 0x8000\n" + "".join(
            f"        .skip 0x100\n{2 + k}:      addi x2, x2, 1\n        j    {3 + k}f\n        .balign 0x8000\n" for k in range(5)) + \
            "7:      addi x8, x8, -1\n        la   x5, 1b\n        beqz x8, 8f\n        jr   x5\n8:      nop\n"
        calm = 40
    res = cycles_of(f"bp_reach_{kind}", body)
    assert res["mispredicts"] <= calm, res


# A little interpreter: its dispatch jump and a branch depend on the path
INTERPRETER = """
        .option push
        .option norvc
        li   x8, 60
1:      la   x10, 9f
        li   x11, 12
2:      lbu  x12, 0(x10)            # an "instruction": 0, 1 or 2
        addi x10, x10, 1
        la   x13, 3f
        slli x12, x12, 5
        add  x13, x13, x12
        jr   x13
        .balign 32
3:      addi x2, x2, 1
        addi x3, x3, 1
        j    6f
        .balign 32
4:      xor  x2, x2, x3
        j    6f
        .balign 32
5:      sub  x3, x3, x2
6:      andi x14, x11, 1            # (alternates, and so on)
        .balign 8
        nop
        .option rvc
        c.nop
        .option norvc
        bnez x14, 7f                # straddles two blocks
        addi x4, x4, 1
7:      addi x11, x11, -1
        bnez x11, 2b
        addi x8, x8, -1
        bnez x8, 1b
        j    8f
9:      .byte 0, 1, 2, 2, 0, 1, 1, 0, 2, 0, 0, 1
        .balign 8
8:      nop
        .option pop
"""


def test_predictor_tagged_tables():
    """The checkpoint monitor watches an interpreter, and must see the tagged tables decide."""
    res = check_vs_iss("bp_tagged", programs.wrap(INTERPRETER), bp_check=True)
    seen = res["ooo_seen" if sim.OOO else "bp_seen"]
    # (the first counts one direction only. Which side the alternating branch's counter settles
    # on depends on how late it is trained)
    assert seen["history overrules bimodal counter"] >= 3, seen
    for what in ("indirect target by history", "straddler's target looked up"):
        assert seen.get(what, 0) >= 100, (what, seen)
    assert seen["new tagged entry"] >= 5, seen
    if not sim.BP_SMALL:        # (tiny tables: everything collides, about 450)
        assert res["mispredicts"] <= 250, res["mispredicts"]    # of 720 dispatch jumps and 2220 branches


def test_timing_predictor_call_recovery():
    # Indirect calls to a random target from two sites: about half of site A's
    # mispredict (site B's follow from them, by history). Each return is still
    # predicted, if recovery pushes the mispredicted call's return address.
    body = """
        li   x8, 200
        li   x9, 0x2F6E2B1
        la   x15, 5f
1:      slli x10, x9, 13            # (xorshift: a simple LFSR's bits can be learned)
        xor  x9, x9, x10
        srli x10, x9, 7
        xor  x9, x9, x10
        slli x10, x9, 17
        xor  x9, x9, x10
        andi x11, x9, 1
        slli x11, x11, 4
        add  x14, x15, x11
        jalr x1, 0(x14)             # site A
        addi x2, x2, 1
        nop
        jalr x1, 0(x14)             # site B
        addi x8, x8, -1
        bnez x8, 1b
        j    7f
        .balign 16
5:      addi x3, x3, 1              # f0
        ret
        .balign 16
6:      addi x4, x4, 1              # f1
        ret
7:      nop
    """
    res = cycles_of("bp_call_rec", body)
    # 400 calls, 400 returns; a mispredicted call must not cost its return too
    assert 80 < res["mispredicts"] < 130, res


# Branches on pseudo-random bits: no predictor gets them right, so every program
# that includes this has plenty of redirects
RANDOM_BRANCHES = """
        li   x20, 0x2F6E2B1
        li   x21, 80
21:     slli x22, x20, 13
        xor  x20, x20, x22
        srli x22, x20, 7
        xor  x20, x20, x22
        slli x22, x20, 17
        xor  x20, x20, x22
        andi x22, x20, 1
        beqz x22, 22f
        addi x23, x23, 3
22:     addi x21, x21, -1
        bnez x21, 21b
"""


@in_order_only
@pytest.mark.parametrize("kind", ["random", "irq", "paged", "ras", "lane1", "lane1_groups", "straddle"])
def test_predictor_checkpoints(kind):
    """Checkpoint wiring, on programs full of redirects (see bp_monitor)."""
    name = f"bp_check_{kind}"
    if kind == "ras":
        res = check_vs_iss(name, programs.wrap(_wrong_path_return_program(True)), bp_check=True)
    elif kind == "lane1_groups":
        # The stale lane-1 instruction (5:) is the target of a taken branch in lane 0, so
        # in the next fetch group: it has its own checkpoint and history. The
        # divide holds the branch back until both can issue together.
        res = check_vs_iss(name, programs.wrap("""
        .option push
        .option norvc
        li   x5, 20
        li   x18, 1
        .align 3
3:      addi x17, x5, -20
        seqz x17, x17
4:      divu x14, x5, x18
        bnez x14, 5f            # always taken
        addi x6, x6, 1
        .balign 8
5:      j    6f                 # patched to an addi later
        addi x6, x6, 1
6:      addi x5, x5, -1
        bnez x5, 3b
        bnez x9, 7f
        la   x8, 5b
        li   x10, 0x00168693    # addi x13, x13, 1
        sw   x10, 0(x8)
        fence.i
        li   x9, 1
        li   x5, 1
        j    3b
7:      nop
        .option pop
        """ + RANDOM_BRANCHES), bp_check=True)
        assert res["bp_seen"].get("lane 1 in another group"), res["bp_seen"]
    elif kind == "straddle":
        # A taken loop branch straddling two blocks; the 2nd block also holds
        # a branch the predictor knows, which must not count when only the
        # straddler's second half is fetched from it
        res = check_vs_iss(name, programs.wrap("""
        li   x8, 30
1:      li   x9, 12
        .balign 8
2:      c.addi x9, -1
        c.addi x2, 1
        c.addi x3, 1
        .option push
        .option norvc
        bnez x9, 2b
        .option pop
        c.addi x4, 1
        c.bnez x8, 3f
        c.nop
3:      addi x8, x8, -1
        bnez x8, 1b
        """ + RANDOM_BRANCHES), bp_check=True)
        assert res["bp_seen"]["straddle"] > 200, res["bp_seen"]
    elif kind == "lane1":                 # stale BTB entry on a lane-1 instruction
        res = check_vs_iss(name, programs.wrap(DIRECTED["fence_i_selfmod_lane1"] + RANDOM_BRANCHES), bp_check=True)
        assert res["bp_seen"].get("redirect lane 1"), res["bp_seen"]
    elif kind == "irq":
        res = check_vs_iss(name, programs.random_program(7, irq={"timer_first": 300, "external": True,
                                                                 "software": True}),
                           bp_check=True, ext_irq={"seed": 7, "min_gap": 10, "max_gap": 200})
    else:
        res = check_vs_iss(name, programs.random_program(
            8, length=800, paged={"mode": "S", "pages": "4k"} if kind == "paged" else None), bp_check=True)
    seen = res["bp_seen"]
    print(name, seen)
    assert seen["instructions"] > 1000 and seen["redirect lane 0"] > 20, seen


# ---------------------------------------------------------------- UART
def test_uart_reads_only_when_due():
    """A read of the UART's data register takes a byte out. In loop mode, reads behind
    badly predicted branches (which wait for a divide) must not take any."""
    res = check_vs_iss("uart_reads", programs.wrap("""
        li   x5, 0xF0001000
        li   x6, 0x07
        sb   x6, 16(x5)         # FCR: on, clear both
        li   x6, 0x10
        sb   x6, 32(x5)         # MCR: loop
        li   x7, 0x5EED1
        li   x8, 60
        li   x9, 1
1:      slli x10, x7, 13        # x7: pseudo-random
        xor  x7, x7, x10
        srli x10, x7, 7
        xor  x7, x7, x10
        slli x10, x7, 17
        xor  x7, x7, x10
        sb   x8, 0(x5)
        andi x11, x7, 1
        divu x11, x11, x9
        beqz x11, 2f            # half the time
        lbu  x12, 0(x5)
        lbu  x13, 0(x5)
        add  x14, x14, x12
2:      lbu  x15, 40(x5)        # LSR
        addi x8, x8, -1
        bnez x8, 1b
        li   x8, 16
3:      lbu  x12, 0(x5)
        lbu  x15, 40(x5)
        addi x8, x8, -1
        bnez x8, 3b
        # then out on the line
        sb   x0, 32(x5)
        li   x6, 0x0a6b4f       # "Ok\\n"
        sb   x6, 0(x5)
        srli x6, x6, 8
        sw   x6, 0(x5)          # any size will do: the low byte counts
        srli x6, x6, 8
        sd   x6, 0(x5)
    """))
    assert bytes(res["uart"]) == b"Ok\n"
    assert res["mispredicts"] >= 15


def test_plic_interrupts():
    """UART receive interrupts through the PLIC, to S mode and then to M mode. The
    supervisor interrupt line shows in mip, but CSRRS / CSRRC must not store it there."""
    wait = """
        li   x13, 40
2:      addi x13, x13, -1
        divu x14, x13, x9
        bnez x13, 2b
    """
    res = check_vs_iss("plic_interrupts", programs.wrap(f"""
        li   x5, 0xF0001000     # UART
        li   x6, 0xF4000000     # PLIC: priorities,
        li   x10, 0xF4002000    # enables,
        li   x7, 0xF4200000     # context 0 (M),
        li   x8, 0xF4201000     # context 1 (S)
        li   x9, 3
        sw   x9, 4(x6)
        lw   x11, 4(x6)
        li   x9, 2
        sw   x9, 0x80(x10)
        lwu  x11, 0x80(x10)
        li   x9, 7
        sb   x9, 16(x5)         # FCR: on, clear both
        li   x9, 0x10
        sb   x9, 32(x5)         # MCR: loop
        li   x9, 1
        sb   x9, 8(x5)          # IER: receive

        sb   x9, 0(x5)
        {wait}
        csrr x11, mip           # SEIP
        lw   x11, 0(x8)         # reading the threshold is not a claim
        li   x12, 0x20
        csrs mip, x12
        csrc mip, x12
        csrrs x11, mip, x0
        lw   x11, 4(x8)         # claim 1
        lw   x12, 4(x8)         # nothing left
        lbu  x12, 0(x5)
        sw   x11, 4(x8)
        {wait}
        csrr x11, mip           # and gone

        li   x12, 0x200
        csrs mideleg, x12
        csrs mie, x12
        la   x12, 5f
        csrw stvec, x12
        csrr x22, mtvec
        la   x12, 8f
        csrw mtvec, x12
        la   x12, 3f
        csrw mepc, x12
        li   x12, 0x1800
        csrc mstatus, x12
        li   x12, 0x800
        csrs mstatus, x12
        mret
3:      csrsi sstatus, 2
        li   x15, 12
4:      sb   x15, 0(x5)
        {wait}
        addi x15, x15, -1
        bnez x15, 4b
        csrci sstatus, 2
        ecall                   # back to M
        .balign 4
8:      sw   x0, 0x80(x10)
        li   x9, 2
        sw   x9, 0(x10)
        li   x9, 1
        la   x12, 6f
        csrw mtvec, x12
        li   x12, 0x800
        csrs mie, x12
        csrsi mstatus, 8
        li   x15, 12
4:      sb   x15, 0(x5)
        {wait}
        addi x15, x15, -1
        bnez x15, 4b
        csrci mstatus, 8
        csrw mtvec, x22
        csrw mie, x0
        csrw mideleg, x0
        sb   x0, 8(x5)
        sb   x0, 32(x5)
        j    7f

        .balign 4
5:      csrr x16, scause
        lw   x17, 4(x8)
        lbu  x18, 0(x5)
        sw   x17, 4(x8)
        addi x20, x20, 1
        add  x21, x21, x18
        sret
        .balign 4
6:      csrr x16, mcause
        lw   x17, 4(x7)
        lbu  x18, 0(x5)
        sw   x17, 4(x7)
        addi x23, x23, 1
        add  x24, x24, x18
        mret
7:
    """))
    causes = Counter(t[0] for t in res["traps"])
    assert causes[IRQ_BIT | 9] == 12 and causes[IRQ_BIT | 11] == 12, causes


# ------------------------------------------------ store buffer, missed loads
MEMORY_EVENTS = [
    "load covered by store buffer", "load partly in store buffer", "late load keeps forwarded bytes",
    "load joins a refill", "load from a line being refilled", "load takes a beat off the bus",
    "load retries", "late load overwritten", "store buffer full", "store waits for the bank",
    "two misses in flight", "store starts a miss", "atomic starts a miss", "dirty victim",
    "miss waits for write-back", "several write-backs in flight", "refill for a later store",
    "later store's line already there or on its way", "operand wait", "late write, lane 0", "late write, lane 1",
]


@pytest.mark.parametrize("seed", range(N_MEMORY))
def test_random_memory(seed):
    """Loads and stores of all sizes to a handful of lines that keep evicting
    each other, on fast, random and slow memories."""
    check_vs_iss(f"random_memory_{seed}", programs.random_memory(seed),
                 mem_minlat=(0, 0, 20)[seed % 3], mem_maxlat=(None, 0, 3)[seed % 3])


@pytest.mark.parametrize("seed", range(N_MEMORY))
def test_random_order(seed):
    """Memory instructions whose addresses and data become known in any
    order, to a handful of overlapping locations."""
    paged = {"mode": "S", "pages": "4k"} if seed % 3 == 2 else None
    check_vs_iss(f"random_order_{seed}", programs.random_order(seed, paged=paged),
                 mem_minlat=(0, 0, 0, 20)[seed % 4], mem_maxlat=(None, 0, 3, 3)[seed % 4])


@in_order_only
def test_memory_corner_cases():
    """The stress programs do reach every corner case of the memory pipe."""
    seen = Counter()
    for k, (lat, extra) in enumerate([(None, 0), (0, 0), (2, 10)] * 3):
        res = check_vs_iss(f"memory_corners_{k}", programs.random_memory(1000 + k, length=1200),
                           mem_check=True, mem_maxlat=lat, mem_minlat=extra)
        seen.update(res["mem_seen"])
    for what in MEMORY_EVENTS:
        if sim.L2 and what == "several write-backs in flight":
            continue                              # (it confirms a line right after its last beat)
        assert seen[what] >= 3, (what, seen)


@in_order_only
def test_timing_fetch_walk():
    """An instruction TLB miss costs a look into fetch's own second level, one into the walker's if another page took
    the place there, or a page walk after a flush. Then the page is there."""
    def prog(pages, rounds, flush, gap):
        # a chain of jumps through that many pages, each in a cache set of its own
        chain = "".join(f"""
        .space {4096 * gap if k == pages // 2 else 0}
        .balign 4096
        .space {64 * k + 128}
{40 + k}:     j    {41 + k}f""" for k in range(pages))
        return f"""
        li   x5, {rounds}
        j    1f
        .balign 4096
1:      j    40f
        {chain}
        .balign 64
{40 + pages}:     {"sfence.vma" if flush else ""}
        addi x5, x5, -1
        bnez x5, 1b
        """
    cfg = {"mode": "S", "pages": "4k"}
    def cost(pages, rounds=60, flush=False, gap=0):
        """Cycles per round, the first ones left out."""
        a, b = (check_vs_iss(f"timing_fetch_walk_{pages}_{r}_{flush}", programs.wrap(prog(pages, r, flush, gap), paged=cfg),
                             mem_maxlat=0)["cycles"] for r in (rounds, 2 * rounds))
        return (b - a) / rounds
    # 5 pages and the loop's own fit into the 8 entries; 14 don't (round robin:
    # every jump misses). Twice 8 pages, the second 128 pages further on, throw each other out of fetch's second level
    fits, second, shared, walks = cost(5), cost(14, 30) / 15, cost(16, 30, gap=128 - 8) / 17, cost(14, 30, True) / 15
    print("cycles per round that fits, per page from fetch's second level, from the walker's, walked to:", fits, second, shared, walks)
    assert fits < 12 and 3 < second < 6 and second + 6 < shared < 14.3 < walks < 25, (fits, second, shared, walks)


@in_order_only
@no_l2
def test_timing_hit_under_miss():
    # A load that misses every time (a new line each iteration, in an order without equal steps), then work
    # that doesn't need it: the work must go on during the miss
    def prog(dependent):
        src = "x7" if dependent else "x9"
        return f"""
        mv   x5, x19
        li   x6, 64
        li   x11, 0
1:      lw   x7, 0(x5)
        addi x8, {src}, 1
        """ + "    addi x8, x8, 1\n" * 30 + """
        add  x11, x11, x6
        andi x11, x11, 63
        slli x5, x11, 5
        add  x5, x5, x19
        addi x6, x6, -1
        bnez x6, 1b
        """
    run = lambda name, dep: check_vs_iss(  # noqa: E731
        name, programs.wrap(timed(prog(dep), warm=False)), ignore_words=UNMODELLED,
        mem_maxlat=0, mem_minlat=20)["signature"][SIG_X24]
    indep, dep = run("hum_indep", False), run("hum_dep", True)
    # 64 misses of about 25 cycles: hidden behind 30 instructions, or waited for
    assert dep - indep > 64 * 18, (indep, dep)


def test_timing_store_miss_does_not_stall():
    # One store miss per iteration with 30 cycles of other work: buffered
    body = """
        mv   x5, x19
        li   x6, 64
1:      {op}
        """ + "    addi x8, x8, 1\n" * 30 + """
        addi x5, x5, 32
        addi x6, x6, -1
        bnez x6, 1b
        """
    run = lambda name, op: check_vs_iss(  # noqa: E731
        name, programs.wrap(timed(body.format(op=op), warm=False)), ignore_words=UNMODELLED,
        mem_maxlat=0, mem_minlat=20)["signature"][SIG_X24]
    store, nop = run("store_miss", "sw x8, 0(x5)"), run("store_miss_ref", "nop")
    assert store - nop < 64, (store, nop)


def test_timing_store_misses_overlap():
    # Stores to 64 lines that aren't there, one after the other: the lines are
    # asked for while the first store still waits for its own
    body = """
        mv   x5, x19
        li   x6, 16
1:      sd   x6, 0(x5)
        sd   x6, 32(x5)
        sd   x6, 64(x5)
        sd   x6, 96(x5)
        addi x5, x5, 128
        addi x6, x6, -1
        bnez x6, 1b
        """
    res = check_vs_iss("store_misses", programs.wrap(timed(body, warm=False)), ignore_words=UNMODELLED,
                       mem_maxlat=0, mem_minlat=30)
    per_line = res["signature"][SIG_X24] / 64
    print("cycles per line:", per_line)
    assert per_line < 20, per_line               # about 38 one by one


with_dpf = pytest.mark.skipif(sim.OOO or not sim.CACHES["DPF"], reason="needs the data prefetcher and the in-order core's monitor")


@with_dpf
@no_l2
@pytest.mark.parametrize("step", [8, 32, -32, 96, 200])
def test_timing_loads_in_steps(step):
    """Loads that walk through memory in equal steps, 30 cycles away: their lines are fetched ahead. One by
    one a line would cost about 40 cycles."""
    n = min(4096 // abs(step), 256)
    body = f"        li   x9, {4096 if step < 0 else 0}\n        add  x5, x19, x9\n        li   x6, {n}\n" + f"""
1:      ld   x7, 0(x5)
        add  x8, x8, x7
        addi x5, x5, {step}
        addi x6, x6, -1
        bnez x6, 1b
"""
    res = check_vs_iss(f"steps_{step}", programs.wrap(timed(body, warm=False)), ignore_words=UNMODELLED, mem_maxlat=0,
                       mem_minlat=30, mem_check=True)
    lines = n * min(abs(step), 32) // 32
    print(f"step {step}: {res['signature'][SIG_X24] / lines:.1f} cycles per line, {res['mem_seen']['prefetch starts']} prefetches")
    assert res["signature"][SIG_X24] < 26 * lines
    assert res["mem_seen"]["prefetch starts"] > lines // 2


PREFETCH_EVENTS = ["prefetch starts", "prefetch: line already there", "prefetch can't start", "prefetch waits for MSHRs",
                   "prefetch goes before a store", "prefetch forgotten: cache control, atomic, device", "prefetch forgotten: queue full"]


@with_dpf
def test_prefetch_corner_cases():
    """Walks of every kind through 12 KiB, up to four at a time, with stores, atomics and cache control between
    them: what is loaded stays right, and every corner case is reached."""
    seen = Counter()
    for k, (lat, extra) in enumerate([(None, 0), (0, 30), (0, 0), (3, 15), (2, 30), (8, 0), (0, 60), (4, 45), (6, 20)]):
        rng = random.Random(k)
        body = ""
        for r in range(14):
            steps = [rng.choice([8, 8, 16, 32, 40, 64, 72, 128, 264, -8, -32, -64]) for _ in range(rng.randint(1, 4))]
            body += f"        li   x15, {rng.randint(12, 24)}\n" + "".join(
                f"        li   x9, {8 * rng.randrange(64) + (0 if s > 0 else 8192)}\n        add  x{10 + j}, x19, x9\n" for j, s in enumerate(steps))
            body += f"{100 + r}:\n"
            for j, s in enumerate(steps):
                body += f"        ld   x{5 + j}, 0(x{10 + j})\n        add  x20, x20, x{5 + j}\n        addi x{10 + j}, x{10 + j}, {s}\n"
                if rng.random() < .5:
                    body += f"        sd   x20, {8 * rng.randrange(4)}(x{10 + j})\n"
            extra_op = rng.choice(["", "", "        amoadd.d x9, x20, (x19)\n", f"        {programs.cbo(2, 'x10')}\n", "        sd x20, 8(x19)\n        sd x20, 48(x19)\n        sd x20, 88(x19)\n"])
            body += extra_op + f"        addi x15, x15, -1\n        bnez x15, {100 + r}b\n"
        res = check_vs_iss(f"prefetch_corners_{k}", programs.wrap(body), mem_check=True, mem_maxlat=lat, mem_minlat=extra)
        seen.update(res["mem_seen"])
    for what in PREFETCH_EVENTS:
        assert seen[what] >= 3, (what, {k: v for k, v in seen.items() if "prefetch" in k})


# ----------------------------------------------------------------- caches
default_caches = pytest.mark.skipif(sim.CACHES_TAG != "", reason="for the default cache sizes")


@default_caches
def test_cache_dcache_capacity():
    # Read a 16 KiB array (exactly the D$ size) twice: the second pass hits.
    # Then a 32 KiB array: twice the capacity, every line misses again.
    # (The lines in an order without equal steps, which the data prefetcher would follow)
    def sweep(nbytes):
        return f"""
        li   x9, {nbytes // LINE - 1}
        li   x6, {nbytes // LINE}
        li   x5, 0
1:      add  x5, x5, x6
        and  x5, x5, x9
        slli x7, x5, 5
        add  x7, x7, x19
        lw   x7, 0(x7)
        add  x8, x8, x7
        addi x6, x6, -1
        bnez x6, 1b
        """
    fits = cycles_of("dc_fits", sweep(16384))
    over = cycles_of("dc_over", sweep(32768))
    # (out of order, the load behind the last round's branch may start a miss before the redirect)
    assert 0 <= fits["dmiss"] <= sim.OOO, fits      # measured pass is warm
    assert 0 <= over["dmiss"] - 32768 // LINE <= sim.OOO, over     # each line evicted before reuse


@default_caches
def test_cache_dcache_conflicts():
    # Lines in the same set (4-way). A, B, A, C, A, D, A, E: a miss right after a
    # use of A replaces something in the other half of the set, so A stays (and
    # its neighbour with it), and the others go round in two ways
    def prog(n):
        others = "".join("""
        add  x5, x5, x10
        lw   x7, 0(x5)
        lw   x7, 0(x19)          # A
""" for _ in range(n))
        return f"""
        li   x6, 50
        li   x10, {WAY}
1:      mv   x5, x19
        lw   x7, 0(x19)
        {others}
        addi x6, x6, -1
        bnez x6, 1b
    """
    assert cycles_of("dc_ways", prog(3))["dmiss"] == 0           # four lines, four ways
    res = cycles_of("dc_conflict", prog(4))
    assert res["dmiss"] == 3 * 50, res
    # Five lines in turn: every one is replaced before it is used again
    turn = "".join("        lw   x7, 0(x5)\n        add  x5, x5, x10\n" for _ in range(5))
    res = cycles_of("dc_turn", f"        li   x6, 50\n        li   x10, {WAY}\n1:      mv   x5, x19\n{turn}"
                               "        addi x6, x6, -1\n        bnez x6, 1b\n")
    assert res["dmiss"] == 5 * 50, res


@default_caches
def test_cache_icache_lru():
    # The same with functions a way apart: A, B, A, C, A, D, A, E
    funcs = "".join(f"""
        .balign {sim.IC_WAY}
        .space {WAY // 2}              # move the functions off the main loop's set
{20 + k}:     addi x{7 + k}, x{7 + k}, 1
        ret
""" for k in range(5))
    body = "        li   x6, 40\n1:\n" + "".join(f"        call 20f\n        call {21 + k}f\n" for k in range(4)) + f"""
        addi x6, x6, -1
        bnez x6, 1b
        j    29f
        {funcs}
29:     nop
    """
    res = cycles_of("ic_lru", body)
    # C, D and E miss every call. (An unpredicted ret may fetch a cold line of the
    # wrong path once.) If A were replaced, that would be 4 x 40 more. The jump prefetcher
    # may be in time for a few.
    # Out of order the wrong path behind one ret in each round lasts long enough to do so every time
    assert 3 * 40 - 8 <= res["imiss"] <= (4 if sim.OOO else 3) * 40 + 4, res


@default_caches
def test_cache_icache_warm():
    # 12 KiB of code stay in the I$ (16 KiB or more). Cold, only the first line of each
    # page is a miss: the others have been asked for when fetch gets there
    n = 12 * 1024 // 4
    loop = "    .option push\n    .option norvc\n" + \
        "".join(f"    addi x{1 + i % 8}, x{1 + i % 8}, 1\n" for i in range(n)) + "    .option pop\n"
    res = cycles_of("ic_warm", loop)
    assert res["imiss"] == 0, res
    cold = cycles_of("ic_cold", loop, warm=False)
    assert 3 <= cold["imiss"] <= 5, cold


def test_cache_icache_prefetch():
    # Straight-line code from a slow memory: the next lines are asked for while one
    # is still on its way, so three lines take little longer than one
    n = 3 * 1024 // 4
    code = "    j    1f\n    .balign 4096\n    .option push\n    .option norvc\n1:\n" + "".join(f"    addi x{1 + i % 8}, x{1 + i % 8}, 1\n" for i in range(n)) + "    .option pop\n"
    res = check_vs_iss("ic_prefetch", programs.wrap(timed(code, warm=False)), ignore_words=UNMODELLED,
                       mem_maxlat=0, mem_minlat=30)
    per_line = res["signature"][SIG_X24] / (n * 4 / LINE)
    print("cycles per line:", per_line)
    limit = {0: 45, 1: 24}.get(sim.CACHES["IC_PF"], 18)
    assert per_line < limit, per_line


@pytest.mark.skipif(0 < sim.CACHES["L2_KB"] < 64, reason="its own prefetches throw the pieces out of such a small second-level cache")
def test_cache_icache_jumps():
    # 120 pieces of code, 512 bytes apart (they share 8 sets, so none is still there when it comes round
    # again), visited in a fixed order that no next-line prefetch knows. From the second round
    # on, each is asked for when the one 4 jumps earlier is fetched
    n = 120
    piece = lambda k: f"{100 + k}:    addi x7, x7, {k}\n    j    {100 + (k + 49) % n}f\n    .balign 512\n"  # noqa: E731
    # (numeric labels go one way only: names instead)
    code = "".join(piece(k).replace(f"{100 + k}:", f"piece{k}:").replace(f"{100 + (k + 49) % n}f", f"piece{(k + 49) % n}")
                   if k != 71 else "piece71:    addi x7, x7, 71\n    addi x6, x6, -1\n    bnez x6, piece0\n    j    29f\n    .balign 512\n"
                   for k in range(n))
    body = f"    li   x6, 10\n    j    piece0\n    .balign 512\n    .option push\n    .option norvc\n{code}    .option pop\n29:  nop\n"
    res = check_vs_iss("ic_jumps", programs.wrap(timed(body, warm=False)), ignore_words=UNMODELLED, mem_maxlat=0, mem_minlat=30)
    per_jump = res["signature"][SIG_X24] / (10 * n)
    print("cycles per jump:", per_jump)
    assert per_jump < 32, per_jump                  # (without jump prefetch: 35)


@default_caches
def test_cache_icache_jumps_far_apart():
    """A line that has a jump target in the table is left after one cycle, for one 64 KB away (128 with
    32 KiB of I$: another tag). The target is asked for all the same."""
    # near -> far -> c -> d -> five lines of one set, which throw each other out; the first of
    # them is stored under `near`
    order = ["near", "far", "c", "d"] + [f"m{k}" for k in range(5)]
    place = {"near": 0, "c": 0x40, "d": 0x80, **{f"m{k}": 0x1100 + sim.IC_WAY * k for k in range(5)}, "far": 0x11020 if sim.IC_WAY <= 4096 else 0x21020}
    code, at = "", 0
    for name in sorted(place, key=place.get):
        code += f"    .space {place[name] - at}\n{name}:"
        if name == "m4":
            code += "    addi x6, x6, -1\n    bnez x6, near\n    j    29f\n"
            at = place[name] + 12
        else:
            code += f"    j    {order[order.index(name) + 1]}\n"
            at = place[name] + 4
    body = f"    li   x6, 60\n    j    near\n    .balign 4096\n    .option push\n    .option norvc\n{code}    .option pop\n29:  nop\n"
    res = check_vs_iss("ic_jumps_far", programs.wrap(body), mem_check=True, mem_maxlat=0, mem_minlat=10)
    assert res["mem_seen"]["jump target of a line left at once for a far one"] >= 20, res["mem_seen"]


ICACHE_EVENTS = [
    "miss", "prefetch starts", "fetch from a line being refilled", "fetch waits for a line on its way",
    "miss waits: no free MSHR", "miss waits: set being refilled", "miss waits: prefetch goes first",
    "prefetch waits: set being refilled", "next line already there", "last line of a page",
    "invalidation waits for a refill", "hit in the victim's way before it is overwritten",
    "jump prefetch starts", "jump target already there", "jump target waits for a candidate",
    "jump target waits for a new line", "jump target in another page",
]


@pytest.mark.parametrize("seed", range(N_FETCH))
def test_random_fetch(seed):
    """Code that keeps evicting itself from the I$ and gets patched, on fast, random and
    slow memories."""
    paged = {"mode": "US"[seed % 2], "pages": "4k"} if seed % 3 == 2 else None
    check_vs_iss(f"random_fetch_{seed}", programs.random_fetch(seed, paged=paged, way=sim.IC_WAY),
                 mem_minlat=(0, 0, 25, 0)[seed % 4], mem_maxlat=(None, 0, 3, 8)[seed % 4])


@pytest.mark.parametrize("latency", [0, 30])
def test_fencei_waits_for_the_last_write(latency):
    """The instruction behind FENCE.I is the patched one, and its line is the last that the flush
    writes back (the highest set). FENCE.I isn't done before memory has it."""
    body = "        .option push\n        .option norvc\n        j    1f\n"
    for k in range(4):
        body += f"""
        .balign 4096
        .space 4096 - 32
{k + 1}:      la   x14, 7f
        li   x15, {0x00028293 | (0x100 << k & 0x7FF) << 20:#x}    # addi x5, x5, {0x100 << k & 0x7FF}
        sw   x15, 0(x14)
        fence.i
7:      addi x5, x5, 1
        j    {f"{k + 2}f" if k < 3 else "9f"}
"""
    body += "9:      .option pop\n"
    check_vs_iss(f"fencei_last_write_{latency}", programs.wrap(body), mem_maxlat=0, mem_minlat=latency)


@pytest.mark.parametrize("latency", [0, 20])
def test_icache_two_sides(latency):
    """The same code at two addresses that differ in bit 12. With 256 sets that bit is part of the set, so its lines are
    there twice. It is called through both, patched (through either) and called again behind FENCE.I: nothing old may be
    left on either side, and a line of one side must never be taken for the other's. The two pages behind map
    different frames, in the other order: the same set and side hold lines that differ only in the address."""
    n = 6                                     # pieces of code, a jump apart
    piece = lambda k: 4096 - 64 * (n - k) - 32 * (k % 2) if k % 2 else 64 * k + 24   # noqa: E731
    body = f"""
        la   x7, 7f                 # page 0 and 1 of the area: both frame 0; page 2 and 3: frames 3 and 2
        li   x6, 0x80000000
        sub  x7, x7, x6
        srli x7, x7, 9
        la   x6, pt_l0
        add  x7, x7, x6
        ld   x8, 0(x7)
        sd   x8, 8(x7)
        ld   x8, 16(x7)
        ld   x9, 24(x7)
        sd   x9, 16(x7)
        sd   x8, 24(x7)
        sfence.vma
        fence.i
        la   x20, 7f
        li   x21, 4096
        li   x22, 24                # rounds
        li   x16, 0x00158593        # addi x11, x11, 1: the patch, its immediate grows
1:      add  x23, x20, x21
        jalr x1, 0(x20)
        jalr x1, 0(x23)
        add  x24, x23, x21
        jalr x1, 0(x24)
        add  x24, x24, x21
        jalr x1, 0(x24)
        jalr x1, 0(x23)
        jalr x1, 0(x20)
        andi x8, x22, 1             # patch the last piece, through one address or the other
        mul  x8, x8, x21
        add  x8, x8, x20
        li   x9, {piece(n - 1) + 4}
        add  x8, x8, x9
        lui  x9, 0x100
        add  x16, x16, x9
        sw   x16, 0(x8)
        fence.i
        addi x22, x22, -1
        bnez x22, 1b
        j    9f
        .option push
        .option norvc
        .balign 4096
7:
"""
    for page in range(4):
        body += f"{100 + 10 * page}:\n"
        for k in sorted(range(n), key=piece):
            body += f"        .org 7b + {4096 * page + (piece(k) if k else 0)}\n{101 + 10 * page + k}:\n" if k else f"{101 + 10 * page}:\n"
            body += f"        addi x10, x10, {page * 16 + k + 1}\n        addi x11, x11, {k}\n        slli x12, x10, {k + 1}\n        xor  x13, x13, x12\n"
            body += "        ret\n" if k == n - 1 else f"        j    {102 + 10 * page + k}{'f' if piece(k + 1) > (piece(k) if k else 0) else 'b'}\n"
    body += "        .balign 4096\n        .option pop\n9:\n"
    res = check_vs_iss(f"ic_sides_{latency}", programs.wrap(body, paged={"mode": "S", "pages": "4k"}), mem_check=True,
                       mem_maxlat=0, mem_minlat=latency)
    if sim.CACHES["IC_KB"] == 32:
        assert res["mem_seen"]["a line on the other side, too"] >= 50, res["mem_seen"]


@default_caches
def test_icache_corner_cases():
    """The stress programs do reach every corner case of the I$."""
    seen = Counter()
    # (300 cycles: a refill that takes longer than the D$ flush of a FENCE.I)
    for k, (lat, extra, jumps) in enumerate([(None, 0, 500), (0, 25, 500), (3, 10, 500), (0, 300, 100)]):
        res = check_vs_iss(f"icache_corners_{k}", programs.random_fetch(1000 + k, jumps=jumps, way=sim.IC_WAY),
                           mem_check=True, mem_maxlat=lat, mem_minlat=extra)
        seen.update(res["mem_seen"])
    missing = {what: seen[what] for what in ICACHE_EVENTS if seen[what] < 3}
    assert not missing, (missing, seen)


def _wrong_path_return_program(use_ret: bool) -> str:
    # main calls g() from two sites; g() calls f(). f() has an unpredictable
    # (LFSR-driven) branch straight to its return, so f's return is often
    # fetched on the wrong path and pops the speculative RAS. The redirect
    # must restore the stack, or g's entry gets consumed and later returns
    # mispredict. Variant B calls f with `jal x6` and returns with `jr x6`
    # (not a call/return, one site, so the BTB predicts it): same branch
    # behaviour, but f never touches the RAS.
    f_call = "call 5f" if use_ret else "jal  x6, 5f"
    f_ret = "ret" if use_ret else "jr   x6"
    return f"""
        li   x8, 100
        li   x9, 0xACE1
        addi x20, x31, 256       # stack for g's return address
1:      call 4f                  # site A
        addi x7, x7, 1
        call 4f                  # site B
        addi x8, x8, -1
        bnez x8, 1b
        j    9f
4:      addi x20, x20, -8        # g()
        sd   ra, 0(x20)
        {f_call}
        ld   ra, 0(x20)
        addi x20, x20, 8
        ret
5:      srli x10, x9, 1          # f(): 16-bit Galois LFSR step
        andi x11, x9, 1
        neg  x11, x11
        li   x12, 0xB400
        and  x11, x11, x12
        xor  x9, x10, x11
        andi x12, x9, 1
        bnez x12, 6f             # ~50% taken, unpredictable
        addi x2, x2, 1
6:      {f_ret}
9:      nop
    """


def test_timing_ras_restored_after_wrong_path_returns():
    a = cycles_of("ras_wrongpath_ret", _wrong_path_return_program(True))
    b = cycles_of("ras_wrongpath_jr", _wrong_path_return_program(False))
    # Both are dominated by the LFSR branch; returns must not add more. A few
    # do: the wrong path is long enough to pop two entries and
    # reach the next call, whose push damages an entry that isn't repaired
    assert a["mispredicts"] <= b["mispredicts"] + (64 if sim.OOO else 16), (a, b)


def test_directed_pte_changed_without_sfence():
    """A PTE that gets another page and more rights, no SFENCE.VMA: old or new page, both are right, but nothing
    between the two. A second entry in the walker's TLB beside the old one gave the OR of both addresses."""
    pte = lambda ppn, bits: f"{ppn << 10 | bits:#x}"  # noqa: E731
    evict = "        mv   x24, x21\n" + "        ld   x5, 0(x24)\n        add  x24, x24, x12\n" * 12
    body = f"""
        la   x9, pt_l0 + {8 * 0x130}      # the PTE of page 0x80130000
        li   x8, 0x80130000
        li   x21, 0x80140000              # other pages
        lui  x12, 1
        li   x5, 0x80110000               # what the pages hold: old, new, and the OR of the two
        li   x6, 0x0AAA
        sd   x6, 0(x5)
        li   x5, 0x80108000
        li   x6, 0x0BBB
        sd   x6, 0(x5)
        li   x5, 0x80118000
        li   x6, 0x0CCC
        sd   x6, 0(x5)
        li   x6, {pte(0x80110, 0x43)}     # old: read only
        sd   x6, 0(x9)
        sfence.vma
        ld   x10, 0(x8)
        li   x6, {pte(0x80108, 0xC7)}     # new: may be written
        sd   x6, 0(x9)
{evict}
        li   x11, 0x0BBB
        csrr x5, senvcfg                  # (in this order, also out of order)
        sd   x11, 0(x8)                   # not allowed by the old one: the walker has to read the PTE
        csrr x5, senvcfg                  # (in this order, also out of order)
{evict}
        csrr x5, senvcfg                  # (in this order, also out of order)
        ld   x13, 0(x8)
        xor  x14, x13, x11
"""
    check_vs_iss("pte_changed_without_sfence", programs.wrap(body, paged={"mode": "S", "pages": "4k"}))


def test_directed_page_to_superpage_without_sfence():
    """A table of 4 KiB pages replaced by a 2 MiB page, no SFENCE.VMA: old or new page, both are right, but nothing
    between the two. Two matching entries in a TLB gave the OR of both addresses."""
    va = programs.alias_va("rw") + 0x13_0000
    csrr = "        csrr x5, senvcfg                  # (in this order, also out of order)\n"
    body = f"""
        la   x9, pt_alias + {8 * programs.ALIAS["rw"]}     # the PTE of the whole window: first a table
        ld   x22, 0(x9)                   # (a 2 MiB page at 0x80000000)
        li   x20, 0x80190980              # the table: page 0x130 -> 0x80148000
        li   x5, {0x80148 << 10 | 0xC7:#x}
        sd   x5, 0(x20)
        li   x5, 0x80148000               # what the pages hold: old, new, and the OR of the two
        li   x6, 0x0AAA
        sd   x6, 0(x5)
        li   x5, 0x80130000
        li   x6, 0x0BBB
        sd   x6, 0(x5)
        li   x5, 0x80178000
        li   x6, 0x0CCC
        sd   x6, 0(x5)
        li   x5, {0x80190 << 10 | 1:#x}
        sd   x5, 0(x9)
        sfence.vma
        li   x8, {va:#x}
        ld   x10, 0(x8)
        sd   x22, 0(x9)                   # now one page
{csrr}        lui  x12, 1
        add  x24, x8, x12
        sfence.vma x24                    # (only what is known of this address: the walker's way to the table goes, too)
        ld   x11, 0(x24)                  # brings in the 2 MiB page
{csrr}        ld   x13, 0(x8)
"""
    check_vs_iss("page_to_superpage_without_sfence", programs.wrap(body, paged={"mode": "S", "pages": "4k"}))
