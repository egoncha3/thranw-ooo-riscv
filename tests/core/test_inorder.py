"""Tests of the in-order core only: lines that stores overwrite completely, and what its second lane does besides ALU work."""

from __future__ import annotations

import random
import sys
from collections import Counter
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "common")]

import programs  # noqa: E402
import sim  # noqa: E402
from test_core import SIG_X24, UNMODELLED, check_vs_iss, slope, timed  # noqa: E402
from test_ooo import _ALIGNED, LINE_AND, WHOLE_LINES, whole_line_and, whole_line_of_code, whole_line_of_ptes  # noqa: E402

pytestmark = pytest.mark.skipif(sim.OOO, reason="in-order core only")
NEW, WAITS, GIVES_UP = "line that isn't read", "store waits for the rest of its line", "store has waited long enough for the rest of its line"


# ------------------------------------------------ lines that are overwritten completely
# The rest of the line comes later than the store buffer waits
LATE = "".join(f"""
        li   x20, {64 * (k * 13 % 64) + 2048 * (k % 5) + 32}
        add  x20, x20, x19
        li   x7, -1
        li   x6, 3
        fence                        # (nothing else in the store buffer)
        sd   x1, 0(x20)
        sd   x2, 8(x20)
        sd   x3, 16(x20)
        divu x4, x7, x6
        divu x5, x4, x6
        divu x4, x7, x5
        sd   x4, 24(x20)
        ld   x5, 24(x20)
        add  x3, x3, x5""" for k in range(8))


@pytest.mark.parametrize("kind", list(WHOLE_LINES))
def test_whole_lines(kind):
    """Lines that four stores overwrite completely aren't read first."""
    seen = check_vs_iss(f"io_whole_lines_{kind}", programs.wrap(_ALIGNED + WHOLE_LINES[kind] + (LATE if kind == "almost" else "")), mem_check=True, mem_minlat=20, mem_maxlat=3)["mem_seen"]
    want = {"copy": [WAITS], "busy": [], "one_set": ["line that isn't read replaces a dirty one"], "order": [], "again": [], "between": [], "almost": [WAITS, GIVES_UP]}[kind]
    for what in want + [NEW] * (kind != "between"):
        assert seen[what] >= (1 if kind == "order" else 3), (what, {k: v for k, v in seen.items() if "line" in k})


@pytest.mark.parametrize("kind", list(LINE_AND))
def test_whole_line_and(kind):
    seen = check_vs_iss(f"io_whole_line_and_{kind}", programs.wrap(whole_line_and(kind)), mem_check=True, mem_minlat=12, mem_maxlat=5,
                        ignore_words=UNMODELLED if kind == "uncached" else ())["mem_seen"]
    assert seen[NEW] >= 5, {k: v for k, v in seen.items() if "line" in k}


def test_whole_line_but_for_a_word():
    """The first store of a line is smaller than the others: the line has to be read."""
    body = _ALIGNED + """
        mv   x5, x19
        li   x6, 4096
        li   x9, 0x12345678
1:      sd   x9, 0(x5)               # 32 KiB, so the first half leaves the D$
        addi x9, x9, 0x355
        addi x5, x5, 8
        addi x6, x6, -1
        bnez x6, 1b
        mv   x5, x19
        li   x6, 100
2:      sw   x6, 0(x5)
        sd   x9, 8(x5)
        sd   x6, 16(x5)
        sd   x5, 24(x5)
        sw   x6, 36(x5)
        sd   x6, 40(x5)
        sd   x9, 48(x5)
        sd   x5, 56(x5)
        ld   x7, 0(x5)
        ld   x8, 32(x5)
        add  x13, x13, x7
        xor  x13, x13, x8
        addi x5, x5, 64
        addi x6, x6, -1
        bnez x6, 2b
"""
    check_vs_iss("io_line_but_for_a_word", programs.wrap(body), mem_check=True, mem_minlat=12)


def test_whole_line_of_ptes():
    seen = check_vs_iss("io_whole_line_of_ptes", programs.wrap(whole_line_of_ptes(), paged={"mode": "S", "pages": "4k"}), mem_check=True, mem_minlat=12)["mem_seen"]
    assert seen[NEW] >= 6, {k: v for k, v in seen.items() if "line" in k}


def test_whole_line_of_code():
    seen = check_vs_iss("io_whole_line_of_code", programs.wrap(whole_line_of_code()), mem_check=True, mem_minlat=12)["mem_seen"]
    assert seen[NEW] >= 8, {k: v for k, v in seen.items() if "line" in k}


def test_timing_whole_lines():
    """Clearing memory doesn't wait for it. (Stores of three quarters of each line do)"""
    def cost(name, last, gap=""):
        body = f"        mv   x5, x19\n        li   x6, 64\n        .balign 8\n1:      sd   x0, 0(x5)\n{gap}        sd   x0, 8(x5)\n{gap}        sd   x0, 16(x5)\n{gap}        sd   x0, {last}(x5)\n" \
               "        mul  x7, x6, x6\n        addi x5, x5, 32\n        addi x6, x6, -1\n        bnez x6, 1b\n"
        return check_vs_iss(name, programs.wrap(_ALIGNED + timed(body, warm=False)), ignore_words=UNMODELLED, mem_maxlat=0, mem_minlat=30)["signature"][SIG_X24] / 64
    gap = "        addi x8, x8, 1\n"                            # (no two SD at once)
    whole, single, part = cost("io_clear", 24), cost("io_clear_single", 24, gap), cost("io_clear_part", 16)
    print("cycles per line:", whole, single, part)
    assert whole < 8 and single < 9 and part > 1.3 * whole, (whole, single, part)


def test_timing_copy():
    """A copy from memory: the stores wait for the rest of their line even if that waits for a load that misses, so no line of
    the copy is read. Scattered stores and loads: the next refill starts while another one's data comes in."""
    copy = """
        mv   x5, x19
        li   x7, 16384
        add  x7, x7, x5
        li   x6, 256
1:      ld   x8, 0(x5)
        addi x5, x5, 8
        sd   x8, 0(x7)
        addi x7, x7, 8
        addi x6, x6, -1
        bnez x6, 1b
"""
    res = check_vs_iss("io_copy", programs.wrap(_ALIGNED + timed(copy, warm=False)), ignore_words=UNMODELLED, mem_maxlat=0, mem_minlat=30, mem_check=True)
    lines, cycles = res["mem_seen"][NEW], res["signature"][SIG_X24]
    scatter = """
        mv   x5, x19
        li   x6, 400
        li   x7, 0
        mv   x10, x19
1:      addi x7, x7, 1056            # the 33rd line from here
        slli x8, x7, 49
        srli x8, x8, 49              # (32 KiB)
        add  x8, x8, x5
        sw   x6, 0(x8)
        lw   x9, 0(x10)              # (loads whose lines come in between)
        addi x10, x10, 8
        addi x6, x6, -1
        bnez x6, 1b
"""
    res = check_vs_iss("io_scatter", programs.wrap(_ALIGNED + timed(scatter, warm=False)), ignore_words=UNMODELLED, mem_maxlat=0, mem_minlat=30, mem_check=True)
    overlap, scattered = res["mem_seen"]["refill for a later store, while another line comes in"], res["signature"][SIG_X24]
    print("copy:", lines, "lines not read,", cycles, "cycles; scattered stores:", overlap, "refills beside another,", scattered, "cycles")
    assert lines >= 60 and overlap >= 20, (lines, cycles, overlap, scattered)


# ------------------------------------------------ the second lane
def test_timing_pairs():
    """What issues together: any two of ALU work, a load or store, a branch or jump, but one of each unit only."""
    pair = lambda name, a, b: slope(f"io_pair_{name}", f"    {a}\n    {b}\n")  # noqa: E731
    alu, load, store, branch = "add x2, x13, x14", "lw x1, 0(x31)", "sw x11, 0(x31)", "bne x0, x0, .+4"
    assert pair("alu_load", alu, load) == 1.0
    assert pair("alu_store", alu, store) == 1.0
    assert pair("alu_branch", alu, branch) == 1.0
    assert pair("branch_load", branch, load) == 1.0
    assert pair("load_branch", load, branch) == 1.0
    assert pair("store_branch", store, branch) == 1.0
    assert pair("mul_branch", "mul x1, x11, x12", branch) == 1.0
    assert pair("store_load", "sw x11, 0(x31)", "lw x1, 4(x31)") == 2.0
    assert pair("branches", branch, branch) == 2.0
    # two SD only with the same base, in the same 16 bytes, in any order
    sd = lambda name, a, b: slope(f"io_sd_{name}", f"    sd   x11, {a}\n    sd   x12, {b}\n    mul  x2, x13, x14\n    mul  x3, x13, x14\n")  # noqa: E731
    assert sd("up", "0(x31)", "8(x31)") == 3.0
    assert sd("down", "24(x31)", "16(x31)") == 3.0
    assert sd("apart", "8(x31)", "16(x31)") == 3.0 + 1.0


# x20: an address that is good or bad, x9: a branch's condition; every pair in both alignments (one or no NOP before it)
FIRST = {"alu": "addi x4, x4, 3", "lui": "lui  x4, 5", "branch": "beq  x9, x0, 8f", "jal": "jal  x5, 9f\n9:", "load": "lw   x6, 0(x8)", "store": "sw   x4, 4(x8)",
         "alu, same rd": "addi x7, x4, 5", "jal, same rd": "jal  x7, 9f\n9:", "mul": "mul  x6, x4, x11", "div": "divu x6, x4, x11"}
SECOND = {"load": "lw   x7, 0(x20)", "store": "sw   x4, 8(x20)", "loadb": "lb   x7, 3(x20)", "branch": "bne  x9, x0, 8f", "jal": "jal  x1, 7f\n7:", "jump": "j    8f",
          "jalr": "jalr x1, 0(x12)", "c.jalr": "c.jalr x12", "branch, rs2": "bne  x4, x6, 8f", "branch, rs1": "bne  x6, x4, 8f"}


def second_lane(seed: int, count: int = 330, bad: bool = True) -> str:
    """Pairs of instructions, all kinds in the second place, with failing addresses, wrong predictions and results used at once."""
    rng = random.Random(seed)
    body = "        li   x9, 0\n        li   x11, 3\n        mv   x8, x19\n        li   x4, 77\n        li   x10, 0x5DEECE66D\n        li   x3, 11\n"
    for k in range(count):
        a, b = rng.choice(list(FIRST)), rng.choice(list(SECOND))
        first, second = FIRST[a], SECOND[b]
        if a in ("load", "store") and b.startswith(("load", "store")):
            first = FIRST["alu"]
        off = rng.choice([0, 0, 1, 2] if bad else [0]) + 4 * rng.randrange(64) + rng.choice([0, 4096, 8192, 12288])
        body += f"""
        mul  x10, x10, x3
        srli x9, x10, 40
        andi x9, x9, 1
        li   x20, {off if not bad or rng.random() < .85 else 1 << 37}
        add  x20, x20, x19
        la   x12, 8f
        .balign 8
        {rng.choice(['nop', '', '', 'lw   x6, 4(x8)', 'lw   x6, 4(x8)\n        nop', *[f'sw   x4, 4(x8)\n        lw   x6, 4(x8){n}' for n in ('\n        nop' * 2, '\n        nop' * 3)]])}
        {first}
        {second}
        {rng.choice(['add  x4, x4, x7', 'add  x4, x4, x6', 'add  x13, x13, x1', 'lw   x7, 4(x8)', 'nop'])}
        xor  x13, x13, x7
8:      add  x13, x13, x4
        add  x13, x13, x6
"""
    # (return addresses are the same in the ISS)
    return body


@pytest.mark.parametrize("mode", ["bare", "paged", "irq"])
def test_second_lane(mode):
    paged = {"mode": "S", "pages": "4k"} if mode == "paged" else None
    seen: Counter = Counter()
    for seed in range(4):
        irq = {"seed": seed, "min_gap": 20, "max_gap": 90} if mode == "irq" else None
        res = check_vs_iss(f"io_second_lane_{mode}_{seed}", programs.wrap(second_lane(seed), paged=paged, irq={"external": True} if irq else None),
                           ext_irq=irq, min_irqs=5 if irq else 0, mem_check=True, mem_maxlat=3 * (seed & 1), bp_check=True)
        seen.update(res["mem_seen"])
    want = ["load", "store", "load or store behind a branch or jump", "load or store traps", "load or store on the wrong path", "load or store on the wrong path would fail",
            "branch", "jump", "call", "branch or jump mispredicted", "branch or jump beside a load or store", "branch or jump beside MUL or DIV"]
    want += ["load or store needs a page walk"] * (mode == "paged")
    for what in want:
        assert seen["lane 1: " + what] >= 3, (what, {k: v for k, v in seen.items() if k.startswith("lane 1")})


# the load in lane 0 fails (misaligned, or in a page that isn't in the TLB) beside a branch that was predicted wrongly
@pytest.mark.parametrize("kind", ["trap", "walk"])
def test_second_lane_branch_beside_failing_load(kind):
    body = "        li   x10, 0x5DEECE66D\n        li   x3, 11\n        mv   x8, x19\n        li   x21, 40\n        li   x22, 4096\n1:\n"
    for k in range(6):
        body += f"""
        mul  x10, x10, x3
        srli x9, x10, 40
        andi x9, x9, 1
        {'sfence.vma' if kind == 'walk' else 'nop'}
        addi x20, x8, {1 if kind == 'trap' else 0}
        .balign 8
        lw   x6, {4 * k}(x20)
        bnez x9, 8f
        addi x13, x13, 1
        lw   x7, 0(x8)
8:      add  x13, x13, x6
        slli x13, x13, 1
"""
    body += "        addi x21, x21, -1\n        bnez x21, 1b\n"
    paged = {"mode": "S", "pages": "4k"} if kind == "walk" else None
    seen = check_vs_iss(f"io_branch_beside_{kind}", programs.wrap(body, paged=paged), mem_check=True)["mem_seen"]
    what = {"trap": "lane 1: mispredicted, but the load or store beside it traps", "walk": "lane 1: mispredicted, but the load or store beside it needs a page walk"}[kind]
    assert seen[what] >= 5, {k: v for k, v in seen.items() if k.startswith("lane 1")}


# ------------------------------------------------ two SD at once
def two_sd(seed: int, count: int = 300) -> str:
    """Runs of SD with neighbouring offsets, from bases that are aligned or not, over the ends of pages and lines, and loads of all of it."""
    rng = random.Random(seed)
    body = _ALIGNED + "        li   x9, 0x1234567\n        li   x22, 4096\n        add  x22, x22, x19\n        srli x22, x22, 12\n        slli x22, x22, 12\n        addi x23, x22, 512\n"   # x22: a page boundary
    for k in range(count):
        base = rng.choice([-24, -16, -8, -8, -8, 0, 8, 40, 64 * rng.randrange(20), 8 * rng.randrange(100)] + [8 * rng.randrange(3400)] * 6)         # (most of them miss)
        body += f"        addi x9, x9, {rng.randrange(1, 2000)}\n        slli x4, x9, 7\n        xor  x4, x4, x9\n        li   x21, {base}\n        add  x21, x21, x22\n"
        n, start, step = rng.choice([2, 3, 4, 5, 8]), rng.choice([0, 0, 0, 8, 16, 24]), rng.choice([8, 8, 8, -8])
        if step < 0:
            start += 8 * n
        if rng.random() < .3:
            body += "        nop\n"
        if rng.random() < .4:
            body += "        ld   x5, 8(x19)\n        xor  x5, x5, x4\n        sd   x5, 8(x19)\n        ld   x5, 8(x19)\n"        # (stored right after the load)
        for j in range(n):
            body += f"        sd   {rng.choice(['x9', 'x4', 'x21', 'x0', 'x5', 'x5'])}, {start + step * j}({'x23' if rng.random() < .15 else 'x21'})\n"
        for j in range(rng.randrange(4)):
            body += f"        {rng.choice(['ld ', 'lw ', 'lbu'])}  x5, {start + step * rng.randrange(n)}(x21)\n        add  x6, x6, x5\n"
        if rng.random() < .1:
            body += "        sd   x9, 1(x21)\n        sd   x4, 9(x21)\n"           # (a trap)
        if rng.random() < .1:
            body += f"        lui  x8, {rng.randrange(1, 12)}\n        add  x8, x8, x21\n        ld   x5, 0(x8)\n"
    body += "        mv   x20, x19\n        li   x21, 4096\n1:      ld   x5, 0(x20)\n        add  x6, x6, x5\n        xor  x7, x7, x6\n        addi x20, x20, 8\n" \
            "        addi x21, x21, -1\n        bnez x21, 1b\n"
    return body


@pytest.mark.parametrize("mode", ["bare", "paged"])
def test_two_sd(mode):
    paged = {"mode": "S", "pages": "4k"} if mode == "paged" else None
    seen: Counter = Counter()
    for seed in range(4):
        seen.update(check_vs_iss(f"io_two_sd_{mode}_{seed}", programs.wrap(two_sd(seed), paged=paged), mem_check=True,
                                 mem_minlat=(0, 20)[seed & 1], mem_maxlat=3)["mem_seen"])
    for what in ("two SD", "two SD: in two pages, or uncached", "two SD: store buffer had two places left", "two SD in two lines", "two SD: line complete after 2",
                 "two SD: line complete after 3", "two SD: only one place left in the store buffer", NEW):
        assert seen[what] >= 3, (what, {k: v for k, v in seen.items() if "SD" in k or "line" in k})


def test_two_sd_to_a_device():
    """Two SD to device registers next to each other: written one by one, in order (mtimecmp's neighbours don't exist, so: the same one twice)."""
    seen = check_vs_iss("io_two_sd_device", programs.wrap("""
        li   x20, 0x02004000
        li   x21, -1
        li   x22, 20
1:      srli x5, x21, 2
        .balign 8
        sd   x21, 0(x20)
        sd   x5, 0(x20)
        ld   x6, 0(x20)
        add  x7, x7, x6
        addi x22, x22, -1
        bnez x22, 1b
        sd   x21, 0(x20)
"""), mem_check=True)["mem_seen"]
    assert seen["two SD: in two pages, or uncached"] >= 20, {k: v for k, v in seen.items() if "SD" in k}


def test_second_lane_illegal():
    """Encodings of loads, stores, branches and JALR that don't exist, beside an instruction they could pair with."""
    enc = [f"{(9 << 20) | (8 << 15) | (f3 << 12) | (6 << 7) | op:#x}" for op, f3s in ((0x03, [7]), (0x23, [4, 5, 6, 7]), (0x63, [2, 3]), (0x67, [1, 2, 3, 4, 5, 6, 7])) for f3 in f3s]
    body = "        mv   x8, x19\n        li   x9, 3\n        li   x21, 3\n        .balign 8\n        .option push\n        .option norvc\n1:\n"
    for e in enc:
        for k in range(2):
            body += "        nop\n" * k + f"        add  x14, x13, x9\n        addi x13, x13, 3\n        .word {e}\n"
        body += f"        jal  x0, 8f\n        .word {e}\n8:      addi x13, x13, 5\n        nop\n"      # (behind a jump: must not trap)
    body += "        addi x21, x21, -1\n        bnez x21, 1b\n        .option pop\n"
    check_vs_iss("io_second_lane_illegal", programs.wrap(body), min_traps=6 * len(enc))


@pytest.mark.parametrize("mode", ["bare", "paged"])
def test_second_lane_stale_prediction(mode):
    """One of a pair was a jump until it got patched, and is still predicted to be one. The load or store beside it, or in its
    place, is good, misaligned or needs a page walk; the branch is taken or not."""
    pairs = [("addi x4, x4, 3", "lw   x7, 0(x20)"), ("beq  x9, x0, 8f", "lw   x7, 0(x20)"), ("jal  x3, 9f\n9:", "sw   x4, 0(x20)"), ("addi x4, x4, 3", "bne  x9, x0, 8f"),
             ("lw   x7, 0(x20)", "beq  x9, x0, 8f"), ("sw   x4, 0(x20)", "jal  x3, 9f\n9:"), ("divu x7, x4, x21", "bne  x9, x0, 8f"), ("sd   x4, 0(x20)", "sd   x21, 8(x20)"),
             ("lw   x7, 0(x20)", "addi x4, x4, 3")]
    body = "        li   x4, 77\n        li   x7, 5\n        .balign 8\n        .option push\n        .option norvc\n        li   x8, 0x0100006f         # jal x0, .+16\n"
    for a, b in pairs:
        for place, landing in ((0, "alu"), (4, "alu"), (0, "branch"), (4, "branch")):
            body += f"""
        la   x5, 4f + {place}
        lw   x22, 0(x5)
        li   x21, 8
1:      li   x20, 0
        add  x20, x20, x19
        sw   x8, 0(x5)
        fence.i
        jal  x15, 4f                 # trains the predictor
        jal  x15, 4f
        sw   x22, 0(x5)
        fence.i
        andi x9, x21, 1
        srli x20, x21, 1
        andi x23, x20, 1             # misaligned half of the times, not mapped once
        add  x20, x23, x19
        addi x23, x21, -4
        bnez x23, 2f
        li   x20, 1
        slli x20, x20, 37
2:
        {'sfence.vma' if mode == 'paged' else 'nop'}
        jal  x15, 4f
        addi x21, x21, -1
        bnez x21, 1b
        j    7f
        .balign 64
4:      {a}
        {b}
        addi x13, x13, 1
        addi x13, x13, 2
        {'addi x13, x13, 4' if landing == 'alu' else 'bne  x9, x0, 8f'}
        {'addi x13, x13, 8' if landing == 'alu' else 'beq  x4, x0, 8f'}
        addi x13, x13, 16
8:      slli x13, x13, 1
        add  x13, x13, x7
        add  x13, x13, x4
        jr   x15
        .balign 64
7:"""
    body += "        .option pop\n"
    res = check_vs_iss(f"io_stale_{mode}", programs.wrap(body, paged={"mode": "S", "pages": "4k"} if mode == "paged" else None), min_traps=20, mem_maxlat=0, bp_check=True)
    assert res["mispredicts"] >= 100, res["mispredicts"]


def test_two_sd_uncached_page():
    """Neighbouring SD to a page that isn't cached: one by one."""
    seen = check_vs_iss("io_two_sd_nc", programs.wrap(f"""
        li   x15, {programs.alias_va("nc") - 0x8000_0000:#x}
        li   x9, {programs.WAY}
        add  x20, x19, x9            # not touched through the cache
        add  x20, x20, x15
        li   x21, 0x12345
        li   x22, 10
1:
""" + "".join(f"""        srli x5, x21, {k + 1}
        mul  x23, x21, x5
        add  x23, x23, x5            # (waits: the two SD are there by then)
        .balign 8
{'        nop' if k & 1 else ''}
        sd   x21, 0(x20)
        sd   x5, 8(x20)
""" for k in range(3)) + """
        ld   x6, 0(x20)
        ld   x7, 8(x20)
        add  x8, x8, x6
        xor  x8, x8, x7
        slli x21, x21, 1
        addi x22, x22, -1
        bnez x22, 1b
""", paged={"mode": "S", "pages": "4k", "menvcfg": programs.MENV_PBMTE}), mem_check=True)["mem_seen"]
    assert seen["two SD: in two pages, or uncached"] >= 10, {k: v for k, v in seen.items() if "SD" in k}


@pytest.mark.parametrize("mode", ["bare", "paged"])
def test_second_lane_wrong_path_only(mode):
    """A load or store beside a mispredicted branch, whose address is only bad when it isn't executed: no trap, no walk's trap."""
    body = "        li   x10, 0x5DEECE66D\n        li   x3, 11\n        li   x21, 60\n        li   x23, 1\n        slli x23, x23, 37\n1:\n"
    for op in ("lw   x7, 0(x20)", "sw   x7, 0(x20)", "ld   x7, 8(x20)"):
        for pad in range(2):
            body += f"""
        mul  x10, x10, x3
        srli x9, x10, 40
        andi x9, x9, 1
        mv   x20, x19
        bnez x9, 7f
        mv   x20, x23                # nothing there
7:      divu x6, x10, x3
        add  x13, x13, x6            # (waits: the pair is there by then)
{"        nop" * pad}
        beqz x9, 8f
        {op}
        add  x13, x13, x7
8:      slli x13, x13, 1
"""
    body += "        addi x21, x21, -1\n        bnez x21, 1b\n"
    seen = check_vs_iss(f"io_wrong_path_only_{mode}", programs.wrap(body, paged={"mode": "S", "pages": "4k"} if mode == "paged" else None), mem_check=True)["mem_seen"]
    assert seen["lane 1: load or store on the wrong path would fail"] >= 20, {k: v for k, v in seen.items() if k.startswith("lane 1")}


def test_second_lane_walk_behind_a_jump():
    """A load that needs a page walk, beside the taken jump in front of it: the predictor goes back to the load's checkpoint."""
    body = "        li   x21, 20\n        li   x3, 11\n        .balign 8\n        .option push\n        .option norvc\n1:\n"
    for k in range(4):
        body += f"""
        sfence.vma
        divu x6, x21, x3
        divu x6, x6, x3
        add  x13, x13, x6            # (waits: the pair is there by then)
{"        nop" * (k & 1)}
        {'j    9f' if k & 2 else 'beq  x0, x0, 9f'}
        nop
        nop
        nop
9:      lw   x7, {64 * k}(x19)
        add  x13, x13, x7
"""
    body += "        addi x21, x21, -1\n        bnez x21, 1b\n        .option pop\n"
    res = check_vs_iss("io_walk_behind_jump", programs.wrap(body, paged={"mode": "S", "pages": "4k"}), mem_check=True, bp_check=True)
    assert res["mem_seen"]["lane 1: load or store needs a page walk"] >= 20, res["mem_seen"]
    assert res["bp_seen"]["lane 1 in another group"] >= 20, res["bp_seen"]
