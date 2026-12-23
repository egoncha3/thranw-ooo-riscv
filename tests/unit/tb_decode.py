"""Unit tests: rv64_decoder + rv64_imm_gen (via rv64_decode_tb wrapper),
RV64IMA + Zba/Zbb/Zbs + Zicsr + Zifencei.

Instructions are assembled with the real RISC-V GNU assembler, so the test
also proves the encodings match the toolchain.
"""

import random

import cocotb
from cocotb.triggers import Timer

from encodings_rv64 import assemble_many

W, UW = 1 << 6, 1 << 7
ALU = dict(ADD=0, SUB=1, SLL=2, SLT=3, SLTU=4, XOR=5, SRL=6, SRA=7, OR=8, AND=9)
B_NAMES = ["sh1add", "sh2add", "sh3add", "andn", "orn", "xnor", "clz", "ctz", "cpop",
           "max", "maxu", "min", "minu", "sext.b", "sext.h", "zext.h", "rol", "ror",
           "orc.b", "rev8", "bclr", "bext", "binv", "bset"]
ALU.update({n.upper(): 10 + i for i, n in enumerate(B_NAMES)})

# mnemonic -> ALU code, for every ALU-only instruction; "r": reads rs2, "i": immediate
R_OPS = dict(add="ADD", sub="SUB", sll="SLL", slt="SLT", sltu="SLTU", xor="XOR",
             srl="SRL", sra="SRA", **{"or": "OR", "and": "AND"},
             sh1add="SH1ADD", sh2add="SH2ADD", sh3add="SH3ADD", andn="ANDN", orn="ORN",
             xnor="XNOR", max="MAX", maxu="MAXU", min="MIN", minu="MINU", rol="ROL",
             ror="ROR", bclr="BCLR", bext="BEXT", binv="BINV", bset="BSET")
R32_OPS = dict(addw=ALU["ADD"] | W, subw=ALU["SUB"] | W, sllw=ALU["SLL"] | W,
               srlw=ALU["SRL"] | W, sraw=ALU["SRA"] | W, rolw=ALU["ROL"] | W,
               rorw=ALU["ROR"] | W, **{"add.uw": ALU["ADD"] | UW,
                                      "sh1add.uw": ALU["SH1ADD"] | UW,
                                      "sh2add.uw": ALU["SH2ADD"] | UW,
                                      "sh3add.uw": ALU["SH3ADD"] | UW})
I_OPS = dict(addi="ADD", slti="SLT", sltiu="SLTU", xori="XOR", ori="OR", andi="AND")
SHIFT_I = dict(slli="SLL", srli="SRL", srai="SRA", rori="ROR", bclri="BCLR",
               bexti="BEXT", binvi="BINV", bseti="BSET")          # shamt 0..63
I32_OPS = dict(addiw=ALU["ADD"] | W)
SHIFT_I32 = dict(slliw=ALU["SLL"] | W, srliw=ALU["SRL"] | W, sraiw=ALU["SRA"] | W,
                 roriw=ALU["ROR"] | W)                             # shamt 0..31
B_UNARY = {"clz": ALU["CLZ"], "ctz": ALU["CTZ"], "cpop": ALU["CPOP"],
           "sext.b": ALU["SEXT.B"], "sext.h": ALU["SEXT.H"], "orc.b": ALU["ORC.B"],
           "rev8": ALU["REV8"], "clzw": ALU["CLZ"] | W, "ctzw": ALU["CTZ"] | W,
           "cpopw": ALU["CPOP"] | W}
MULDIV = ["mul", "mulh", "mulhsu", "mulhu", "div", "divu", "rem", "remu"]
MULDIVW = ["mulw", "divw", "divuw", "remw", "remuw"]
AMOS = ["swap", "add", "xor", "and", "or", "min", "max", "minu", "maxu"]
SRC_A = dict(RS1=0, PC=1, ZERO=2)
WB = dict(ALU=0, MEM=1, PC4=2)


def expect(asm):
    """Expected control outputs for one instruction (None = don't care)."""
    m = asm.split()[0]
    for suffix in (".aqrl", ".aq", ".rl"):          # AMO ordering bits: no effect here
        if m.endswith(suffix) and (m.startswith("amo") or m[:2] in ("lr", "sc")):
            m = m[: -len(suffix)]
    e = dict(reg_we=0, mem_re=0, mem_we=0, branch=0, jal=0, jalr=0, muldiv=0, word=0,
             csr=0, ecall=0, ebreak=0, mret=0, sret=0, wfi=0, sfence=0, fencei=0, amo=0,
             cbo=0, fence=0, illegal=0, uses_rs1=0, uses_rs2=0, pipe1_ok=0)
    alu_r = dict(reg_we=1, uses_rs1=1, uses_rs2=1, src_a=SRC_A["RS1"], src_b=0,
                 wb_sel=WB["ALU"], pipe1_ok=1)
    alu_i = dict(reg_we=1, uses_rs1=1, src_a=SRC_A["RS1"], src_b=1, wb_sel=WB["ALU"],
                 pipe1_ok=1)
    if m in MULDIV:
        e.update(reg_we=1, muldiv=1, uses_rs1=1, uses_rs2=1)
    elif m in MULDIVW:
        e.update(reg_we=1, muldiv=1, word=1, uses_rs1=1, uses_rs2=1)
    elif m in ("csrrw", "csrrs", "csrrc"):
        e.update(reg_we=1, csr=1, uses_rs1=1)
    elif m in ("csrrwi", "csrrsi", "csrrci"):
        e.update(reg_we=1, csr=1)
    elif m in ("lr.w", "lr.d"):
        e.update(reg_we=1, mem_re=1, amo=1, uses_rs1=1, wb_sel=WB["MEM"])
    elif m.startswith("amo") or m in ("sc.w", "sc.d"):
        e.update(reg_we=1, mem_re=1, mem_we=1, amo=1, uses_rs1=1, uses_rs2=1, wb_sel=WB["MEM"])
    elif m in R_OPS:
        e.update(alu_r, alu_op=ALU[R_OPS[m]])
    elif m in R32_OPS:
        e.update(alu_r, alu_op=R32_OPS[m])
    elif m == "zext.h":                          # OP-32 encoding, rs2 field = 0
        e.update(alu_r, alu_op=ALU["ZEXT.H"], uses_rs2=0)
    elif m in I_OPS:
        e.update(alu_i, alu_op=ALU[I_OPS[m]])
    elif m in SHIFT_I:
        e.update(alu_i, alu_op=ALU[SHIFT_I[m]])
    elif m in I32_OPS:
        e.update(alu_i, alu_op=I32_OPS[m])
    elif m in SHIFT_I32:
        e.update(alu_i, alu_op=SHIFT_I32[m])
    elif m == "slli.uw":
        e.update(alu_i, alu_op=ALU["SLL"] | UW)
    elif m in B_UNARY:
        e.update(alu_i, alu_op=B_UNARY[m])
    elif m == "lui":
        e.update(reg_we=1, alu_op=ALU["ADD"], src_a=SRC_A["ZERO"], src_b=1, pipe1_ok=1)
    elif m == "auipc":
        e.update(reg_we=1, alu_op=ALU["ADD"], src_a=SRC_A["PC"], src_b=1, pipe1_ok=1)
    elif m == "jal":
        e.update(reg_we=1, jal=1, wb_sel=WB["PC4"])
    elif m == "jalr":
        e.update(reg_we=1, jalr=1, uses_rs1=1, wb_sel=WB["PC4"])
    elif m in ("beq", "bne", "blt", "bge", "bltu", "bgeu"):
        e.update(branch=1, uses_rs1=1, uses_rs2=1)
    elif m in ("lb", "lh", "lw", "ld", "lbu", "lhu", "lwu"):
        e.update(reg_we=1, mem_re=1, uses_rs1=1, wb_sel=WB["MEM"])
    elif m in ("sb", "sh", "sw", "sd"):
        e.update(mem_we=1, uses_rs1=1, uses_rs2=1)
    elif m in ("ecall", "ebreak", "mret", "sret", "wfi"):
        e[m] = 1
    elif m == "sfence.vma":
        e.update(sfence=1, uses_rs1=1, uses_rs2=1)
    elif m == "fence.i":
        e["fencei"] = 1
    elif m == "fence":                               # matters if loads can follow
        pred, succ = asm[5:].replace(" ", "").split(",") if "," in asm else ("iorw", "iorw")
        e["fence"] = int(pred != "0" and bool(set(succ) & set("ir")))
    else:
        raise ValueError(m)
    return e


def imm_model(word):
    """Reference immediate (64-bit, sign-extended) for the instruction's format."""
    op = word & 0x7F

    def sx(v, b):
        return (v ^ (1 << (b - 1))) - (1 << (b - 1))

    if op in (0x37, 0x17):
        v = sx(word & 0xFFFFF000, 32)
    elif op == 0x6F:
        v = sx((((word >> 31) & 1) << 20) | (((word >> 12) & 0xFF) << 12) |
               (((word >> 20) & 1) << 11) | (((word >> 21) & 0x3FF) << 1), 21)
    elif op == 0x63:
        v = sx((((word >> 31) & 1) << 12) | (((word >> 7) & 1) << 11) |
               (((word >> 25) & 0x3F) << 5) | (((word >> 8) & 0xF) << 1), 13)
    elif op == 0x23:
        v = sx(((word >> 25) << 5) | ((word >> 7) & 0x1F), 12)
    elif op in (0x13, 0x1B, 0x03, 0x67):
        v = sx(word >> 20, 12)
    else:
        return None
    return v & ((1 << 64) - 1)


def random_asm(rng):
    r = lambda: f"x{rng.randrange(32)}"  # noqa: E731
    i12 = lambda: rng.randrange(-2048, 2048)  # noqa: E731
    kind = rng.randrange(18)
    if kind == 13:
        size = rng.choice(["w", "d"])
        m = rng.choice(["lr", "sc"] + ["amo" + a for a in AMOS]) + "." + size
        m += rng.choice(["", ".aq", ".rl", ".aqrl"])
        if m.startswith("lr"):
            return f"{m} {r()}, ({r()})"
        return f"{m} {r()}, {r()}, ({r()})"
    if kind == 11:
        return f"{rng.choice(list(R_OPS))} {r()}, {r()}, {r()}"
    if kind == 12:
        m = rng.choice(list(B_UNARY) + ["zext.h"])
        return f"{m} {r()}, {r()}"
    if kind == 14:
        return f"{rng.choice(list(R32_OPS))} {r()}, {r()}, {r()}"
    if kind == 15:
        m = rng.choice(list(SHIFT_I32))
        return f"{m} {r()}, {r()}, {rng.randrange(32)}"
    if kind == 16:
        m = rng.choice(["addiw", "slli.uw"])
        return f"{m} {r()}, {r()}, {i12() if m == 'addiw' else rng.randrange(64)}"
    if kind == 17:
        return f"{rng.choice(MULDIVW)} {r()}, {r()}, {r()}"
    if kind == 9:
        return f"{rng.choice(MULDIV)} {r()}, {r()}, {r()}"
    if kind == 10:
        m = rng.choice(["csrrw", "csrrs", "csrrc", "csrrwi", "csrrsi", "csrrci"])
        src = rng.randrange(32) if m.endswith("i") else r()
        return f"{m} {r()}, {rng.randrange(4096)}, {src}"
    if kind == 0:
        return f"{rng.choice(list(R_OPS)[:10])} {r()}, {r()}, {r()}"
    if kind == 1:
        return f"{rng.choice(list(I_OPS))} {r()}, {r()}, {i12()}"
    if kind == 2:
        return f"{rng.choice(list(SHIFT_I))} {r()}, {r()}, {rng.randrange(64)}"
    if kind == 3:
        return f"{rng.choice(['lui', 'auipc'])} {r()}, {rng.randrange(1 << 20)}"
    if kind == 4:
        return f"jal {r()}, .{rng.randrange(-(1 << 19), 1 << 19) * 2:+d}"
    if kind == 5:
        return f"jalr {r()}, {i12()}({r()})"
    if kind == 6:
        m = rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
        return f"{m} {r()}, {r()}, .{rng.randrange(-2048, 2048) * 2:+d}"
    if kind == 7:
        m = rng.choice(["lb", "lh", "lw", "ld", "lbu", "lhu", "lwu"])
        return f"{m} {r()}, {i12()}({r()})"
    m = rng.choice(["sb", "sh", "sw", "sd"])
    return f"{m} {r()}, {i12()}({r()})"


async def check(dut, asm, word, exp):
    dut.inst.value = word
    await Timer(1, unit="ns")
    for sig, val in exp.items():
        got = int(getattr(dut, sig).value)
        assert got == val, f"{asm!r} ({word:#010x}): {sig}={got}, expected {val}"


@cocotb.test()
async def decode_known_and_random(dut):
    rng = random.Random(7)
    asms = ["ecall", "ebreak", "mret", "sret", "wfi", "fence", "fence.i", "fence rw, rw",
            "fence r, rw", "fence rw, w", "fence w, o", "fence i, r", "fence o, i", "fence w, w",
            "sfence.vma", "sfence.vma x5, x6", "add x1, x2, x3", "zext.h x4, x5",
            "slli x1, x2, 63", "srai x1, x2, 32", "rori x3, x4, 45", "bseti x5, x6, 40"]
    asms += [random_asm(rng) for _ in range(2000)]
    words = assemble_many(asms)
    for asm, word in zip(asms, words):
        exp = expect(asm)
        imm = imm_model(word)
        if imm is not None:
            exp["imm"] = imm
        await check(dut, asm, word, exp)
    for op in range(3):                              # CBO.INVAL, CLEAN, FLUSH
        for rs1 in range(32):
            word = op << 20 | rs1 << 15 | 0x200F
            await check(dut, f"cbo {op}, x{rs1}", word, expect("ecall") | dict(
                ecall=0, cbo=1, amo=1, mem_we=1, uses_rs1=1, imm=0))
    dut._log.info("decoded %d instructions", len(asms))


@cocotb.test()
async def decode_illegal(dut):
    illegal = {
        0x0000_0000: "all zeros",
        0xFFFF_FFFF: "all ones",
        0x0000_1067: "jalr funct3!=0",
        0x0000_2063: "branch funct3=010",
        0x0000_7003: "load funct3=111",
        0x0000_4023: "store funct3=100",
        0x4000_1013: "slli with funct6=010000",
        0x2000_5013: "srli/srai bad funct6",
        0x0600_0033: "R-type with funct7=0000011",
        0x4000_1033: "sll with funct7=0100000",
        0x0000_4073: "SYSTEM funct3=100",
        0x3030_0073: "unknown SYSTEM funct3=000",
        0x1200_00F3: "sfence.vma with rd!=0",
        0x0000_300F: "MISC-MEM funct3=011",
        0x0030_200F: "CBO with imm=3",
        0x0040_200F: "cbo.zero (Zicboz)",
        0x0000_208F: "cbo.inval with rd!=0",
        0x4010_200F: "CBO with a high imm bit",
        0x6030_1013: "unary Zbb rs2=3",
        0x6060_1013: "unary Zbb rs2=6",
        0x2880_5013: "orc.b with rs2!=7",
        0x6990_5013: "rev8 with the wrong immediate",
        0x6980_5013: "rev8 with the RV32 encoding",
        0x0800_4033: "zext.h with the RV32 (OP) encoding",
        0x0810_403B: "zext.h with rs2!=0",
        0x0800_503B: "OP-32 funct7=0000100 funct3=101",
        0x2000_0033: "Zba funct3=000",
        0x0A00_0033: "min/max funct3=000",
        0x6000_0033: "rol/ror funct3=000",
        0x4800_2033: "bclr/bext funct3=010",
        0x6800_5033: "binv funct3=101",
        0x2800_5033: "bset funct3=101",
        0x4000_2033: "funct7=0100000 funct3=010",
        0x2C00_1013: "funct6=001011 OP-IMM",
        0x0000_203B: "OP-32 funct3=010",
        0x0200_103B: "mulhw (no such instruction)",
        0x0200_203B: "OP-32 M funct3=010",
        0x0000_201B: "OP-IMM-32 funct3=010",
        0x0200_101B: "slliw funct7=0000001",
        0x4200_501B: "sraiw funct7=0100001",
        0x6040_101B: "clzw rs2=4",
        0x6000_401B: "OP-IMM-32 funct3=100",
        0x1010_202F: "lr.w with rs2!=0",
        0x0000_402F: "AMO funct3=100",
        0x2800_202F: "AMO funct5=00101",
        0xF000_202F: "AMO funct5=11110",
    }
    for word, why in illegal.items():
        await check(dut, why, word, dict(illegal=1, reg_we=0, mem_re=0, mem_we=0,
                                          branch=0, jal=0, jalr=0, muldiv=0, word=0, csr=0,
                                          ecall=0, ebreak=0, mret=0, sret=0, sfence=0,
                                          fencei=0, amo=0, cbo=0, fence=0, pipe1_ok=0))
