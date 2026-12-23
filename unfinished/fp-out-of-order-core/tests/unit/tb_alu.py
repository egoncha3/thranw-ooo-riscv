"""Unit test: rv64_alu (RV64I + Zba/Zbb/Zbs, with the W and UW modes)
against a Python model (corner values + random). B operations use the
reference ISS semantics."""

import random

import cocotb
from cocotb.triggers import Timer

from iss import bitmanip, sext, w

MASK = (1 << 64) - 1
M32 = 0xFFFF_FFFF
W, UW = 1 << 6, 1 << 7
BASE = {0: "ADD", 1: "SUB", 2: "SLL", 3: "SLT", 4: "SLTU",
        5: "XOR", 6: "SRL", 7: "SRA", 8: "OR", 9: "AND"}
# ALU_* codes 10.. in rv64_pkg order -> ISS bitmanip names
B_OPS = ["sh1add", "sh2add", "sh3add", "andn", "orn", "xnor", "clz", "ctz", "cpop",
         "max", "maxu", "min", "minu", "sext.b", "sext.h", "zext.h", "rol", "ror",
         "orc.b", "rev8", "bclr", "bext", "binv", "bset"]
B_CODE = {n: 10 + i for i, n in enumerate(B_OPS)}

# Every (code, name, model) the decoder can produce
OPS = []
for code, name in BASE.items():
    OPS.append((code, name, None))
for name, code in B_CODE.items():
    OPS.append((code, name, name))
# W forms: 32-bit operation, result sign-extended
OPS += [(0 | W, "ADDW", None), (1 | W, "SUBW", None), (2 | W, "SLLW", None),
        (6 | W, "SRLW", None), (7 | W, "SRAW", None),
        (B_CODE["clz"] | W, "CLZW", "clzw"), (B_CODE["ctz"] | W, "CTZW", "ctzw"),
        (B_CODE["cpop"] | W, "CPOPW", "cpopw"), (B_CODE["rol"] | W, "ROLW", "rolw"),
        (B_CODE["ror"] | W, "RORW", "rorw")]
# UW forms: operand A zero-extended from 32 bits
OPS += [(0 | UW, "ADD.UW", "add.uw"), (2 | UW, "SLLI.UW", "slli.uw"),
        (B_CODE["sh1add"] | UW, "SH1ADD.UW", "sh1add.uw"),
        (B_CODE["sh2add"] | UW, "SH2ADD.UW", "sh2add.uw"),
        (B_CODE["sh3add"] | UW, "SH3ADD.UW", "sh3add.uw")]

CORNERS = [0, 1, 2, 31, 32, 63, 64, 0x7F, 0x80, 0x7FFF, 0x8000,
           0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0x1_0000_0000,
           0x7FFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, 0x8000_0000_0000_0001,
           MASK, MASK - 1, 0x5555_5555_5555_5555, 0xAAAA_AAAA_AAAA_AAAA,
           0xFFFF_FFFF_8000_0000, 0x0000_0000_FFFF_FFE0, 0x00FF_0000_0000_0100]


def s64(v):
    return sext(v, 64)


def model(code, name, bname, a, b):
    if bname is not None:
        return bitmanip(bname, a, b)
    sh = b & 63
    sh5 = b & 31
    return {
        "ADD": a + b, "SUB": a - b, "SLL": a << sh, "SLT": int(s64(a) < s64(b)),
        "SLTU": int(a < b), "XOR": a ^ b, "SRL": a >> sh, "SRA": s64(a) >> sh,
        "OR": a | b, "AND": a & b,
        "ADDW": w(a + b), "SUBW": w(a - b), "SLLW": w(a << sh5),
        "SRLW": w((a & M32) >> sh5), "SRAW": w(sext(a, 32) >> sh5),
    }[name] & MASK


@cocotb.test()
async def alu_all_ops(dut):
    rng = random.Random(1234)
    vectors = [(a, b) for a in CORNERS for b in CORNERS]
    vectors += [(rng.getrandbits(64), rng.getrandbits(64)) for _ in range(600)]
    # sparse / short values exercise clz, ctz, cpop and the byte ops
    vectors += [(rng.getrandbits(64) & rng.getrandbits(64) & rng.getrandbits(64)
                 >> rng.randrange(64), rng.getrandbits(64)) for _ in range(300)]
    for code, name, bname in OPS:
        for a, b in vectors:
            dut.op.value = code
            dut.a.value = a
            dut.b.value = b
            await Timer(1, unit="ns")
            got = int(dut.y.value)
            exp = model(code, name, bname, a, b)
            assert got == exp, f"{name} a={a:#x} b={b:#x}: got {got:#x} exp {exp:#x}"
    dut._log.info("checked %d vectors x %d ops", len(vectors), len(OPS))
