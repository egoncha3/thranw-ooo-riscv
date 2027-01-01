"""Tests of the out-of-order core only (CORE=ooo). Everything in test_core.py
that isn't about in-order timing runs on it too."""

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
from ooo_monitor import EVENTS, WIDE_EVENTS  # noqa: E402
from test_core import (DIRECTED, INTERPRETER, SIG_X24, UNMODELLED, check_vs_iss, cycles_of,  # noqa: E402
                       no_l2, slope, squashed_walk, timed)

pytestmark = pytest.mark.skipif(not sim.OOO, reason="out-of-order core only (CORE=ooo)")
wide = pytest.mark.skipif(sim.WIDTH < 3, reason="needs three instructions per cycle (WIDTH)")
rob32 = pytest.mark.skipif(sim.ROB < 32, reason="needs a window of 32 instructions (ROB)")


# ------------------------------------------------------------------- timing
def test_ooo_ipc():
    # Same latencies as the in-order core on dependent code ...
    assert slope("ooo_dep", "    add x1, x1, x2\n") == 1.0
    assert slope("ooo_mul_dep", "    mul x1, x1, x2\n") == 2.0
    assert slope("ooo_ld_dep", "    andi x5, x5, 0\n    add x5, x5, x31\n    lw x5, 0(x5)\n") == 4.0
    # ... and two and more per cycle otherwise, whatever the pairing
    assert slope("ooo_indep", "    add x1, x11, x12\n    add x2, x13, x14\n") == pytest.approx(2 / sim.WIDTH, abs=0.05)
    assert slope("ooo_mul_alu", "    mul x1, x3, x2\n    add x2, x13, x14\n") == 1.0
    assert slope("ooo_ld_alu", "    lw x1, 0(x31)\n    add x2, x1, x1\n") == 1.0
    assert slope("ooo_br_alu", "    bne x0, x0, .+4\n    add x2, x11, x12\n") == 1.0
    # an in-order pipe can't start the second chain during the first one's stalls
    # (a window of 16 instructions, less than three rounds, isn't quite enough for three per cycle)
    chains = slope("ooo_two_chains", "    lw x1, 0(x31)\n    add x1, x1, x1\n    add x1, x1, x1\n"
                                     "    lw x2, 0(x31)\n    add x2, x2, x2\n    add x2, x2, x2\n")
    assert chains == 6 / sim.WIDTH if sim.ROB >= 32 else chains <= 3.0


@wide
def test_ooo_three_wide_ipc():
    # Three per cycle on independent code, with any one of them a load, store, branch or MUL
    three = lambda name, one: slope(f"ooo_three_{name}", f"    {one}\n    add x2, x13, x14\n    add x3, x15, x16\n")  # noqa: E731
    assert three("alu", "add x1, x11, x12") == 1.0
    assert three("load", "lw x1, 0(x31)") == 1.0
    assert three("store", "sw x11, 0(x31)") == 1.0
    assert three("branch", "bne x0, x0, .+4") == 1.0
    assert three("mul", "mul x1, x11, x12") == 1.0
    # results go straight to instructions decoded with them: the three-long chain takes three cycles,
    # and three such chains run side by side
    chain = lambda r: f"    add x{r}, x{r}, x{r}\n" * 3  # noqa: E731
    assert slope("ooo_three_chain", chain(1)) == 3.0
    assert slope("ooo_three_chains", chain(1) + chain(2) + chain(3)) == 3.0
    # one memory port, one branch port, one multiplier
    assert slope("ooo_two_loads", "    lw x1, 0(x31)\n    lw x2, 4(x31)\n    add x3, x15, x16\n") == 2.0
    assert slope("ooo_two_branches", "    bne x0, x0, .+4\n    bne x0, x0, .+4\n    add x3, x15, x16\n") == 2.0
    assert slope("ooo_two_muls", "    mul x1, x11, x12\n    mul x2, x11, x12\n    add x3, x15, x16\n") == 2.0


@rob32
def test_ooo_hides_divide():
    # 30 independent instructions fit in the window behind a 34-cycle divide
    div = "    divu x1, x5, x6\n"
    work = "    add x2, x11, x12\n" * 30
    setup = "    li x5, -1\n    li x6, 1\n"
    both = cycles_of("ooo_div_work", setup + (div + work) * 8)["cycles"]
    only = cycles_of("ooo_div_only", setup + (div + "    add x3, x1, x1\n") * 8)["cycles"]
    assert both - only < 8 * 6, (both, only)


@no_l2
@rob32
def test_ooo_hides_load_miss():
    # A load that always misses, a use of its result, and 24 other
    # instructions. In order, the use blocks the rest.
    def prog(load):
        return f"""
        mv   x5, x19
        li   x6, 64
1:      {load}
        add  x8, x7, x7
        """ + "    addi x9, x9, 1\n" * 24 + """
        addi x5, x5, 32
        addi x6, x6, -1
        bnez x6, 1b
        """
    run = lambda name, load: check_vs_iss(  # noqa: E731
        name, programs.wrap(timed(prog(load), warm=False)), ignore_words=UNMODELLED,
        mem_maxlat=0, mem_minlat=20)["signature"][SIG_X24]
    miss, hit = run("ooo_miss", "lw x7, 0(x5)"), run("ooo_miss_ref", "lw x7, 0(x31)")
    # misses overlap the work, though not all of it: 28 instructions a round
    assert miss - hit < 64 * 12, (miss, hit)


@no_l2
def test_ooo_misses_overlap():
    # Independent misses run in parallel, dependent ones can't
    par = "".join(f"    ld x{5 + k}, {32 * k}(x20)\n" for k in range(4)) + "    addi x20, x20, 128\n"
    ser = "".join("    ld x5, 0(x20)\n    andi x5, x5, 0\n    add x20, x20, x5\n    addi x20, x20, 32\n"
                  for _ in range(4))
    run = lambda name, body: check_vs_iss(  # noqa: E731
        name, programs.wrap(timed("    mv x20, x19\n" + body * 12, warm=False)), ignore_words=UNMODELLED,
        mem_maxlat=0, mem_minlat=30)["signature"][SIG_X24]
    p, s = run("ooo_par", par), run("ooo_ser", ser)
    assert s > 2 * p, (p, s)


_L2_HOLDS_ALL = sim.CACHES["L2_KB"] > 32     # (the array below, 32 KiB)
_MANY_MISSES = """
        li   x5, 256                 # distinct values: 2 KiB
        mv   x7, x19
1:      add  x8, x7, x5
        sd   x8, 0(x7)
        addi x7, x7, 8
        addi x5, x5, -1
        bnez x5, 1b
        li   x5, 1024                # read the whole array (2x the D$): no dirty lines
        mv   x7, x19                 # left, and the first half is not in the D$
1:      ld   x8, 0(x7)
        addi x7, x7, 32
        addi x5, x5, -1
        bnez x5, 1b
        addi x20, x19, 31            # line-aligned: 4 lines a round, one per MSHR
        andi x20, x20, -32
        li   x24, 8                  # a loop: warm I$ after the first round
2:      csrr x23, menvcfg            # (start with an empty machine)
""" + ("".join(f"        ld x{1 + k}, {(k % 4) * 32 + (k // 4) * 8}(x20)\n" for k in range(16)) +
       "".join(f"        xor x21, x21, x{1 + k}\n        add x22, x22, x21\n" for k in range(16)) +
       "        addi x20, x20, 128\n        addi x24, x24, -1\n        bnez x24, 2b\n")


@pytest.mark.skipif(_L2_HOLDS_ALL, reason="every line is in the second-level cache: the queue doesn't fill")
def test_ooo_many_missed_loads():
    # 16 loads from 4 missing lines: more than the load-miss queue holds
    res = check_vs_iss("ooo_many_misses", programs.wrap(_MANY_MISSES), bp_check=True, mem_minlat=40, mem_maxlat=0)
    assert res["ooo_seen"]["load-miss queue full"] >= 100


# ------------------------------------------------- others behind a CSR instruction
_CSR_SLOW = "        divu x13, x10, x11\n        divu x13, x13, x11\n"
CSR_BEHIND = {
    # SUM: the load behind the CSR instruction runs before it, with the old setting; then again. Later it goes alone
    "translation": f"""
        li   x28, {programs.alias_va("other_u") - 0x8000_0000}
        add  x28, x28, x19
        li   x24, {programs.alias_va("xonly") - 0x8000_0000}
        add  x24, x24, x19
        lui  x6, 0x40
        lui  x9, 0x80
        li   x20, 3
1:
""" + "".join(f"""
{_CSR_SLOW}
        csrs sstatus, x6
        ld   x7, {8 * k}(x28)
        addi x7, x7, 1
{_CSR_SLOW}
        csrc sstatus, x6
        ld   x8, {8 * k}(x28)       # faults
{_CSR_SLOW}
        csrrs x5, sstatus, x9       # MXR
        ld   x7, {8 * k}(x24)
{_CSR_SLOW}
        csrrc x5, sstatus, x9
        ld   x7, {8 * k}(x24)       # faults
""" for k in range(2)) + "        addi x20, x20, -1\n        bnez x20, 1b\n",
    # the trap behind it goes where the CSR instruction says, with the status that it leaves
    "trap": """
        la   x20, trap_handler
        la   x21, 8f
        j    7f
        .balign 4
8:      j    trap_handler
7:
""" + "".join(f"""
{_CSR_SLOW}
        csrw mtvec, x{20 + (k + 1) % 2}
        lw   x5, 1(x31)
{_CSR_SLOW}
        csrrc{'' if k % 3 else 'i'} x5, mstatus, {'x6' if k % 3 else '8'}
        lw   x5, 3(x31)
""" for k in range(6)),
    # its result and those of MUL share a write port; mispredicts behind it
    "ports": "        li   x20, 0x9E3779B1\n        li   x10, -1\n" + "".join(f"""
{_CSR_SLOW}
        csrrw x5, mscratch, x{1 + k}
        mul  x20, x20, x20
        addi x20, x20, {2 * k + 1}
        bnez x10, 1f                # seen for the first time: predicted wrong
        addi x7, x7, 1
1:      mul  x1, x2, x5
        """ + "\n        ".join(f"mul  x{2 + j % 3}, x10, x{6 + (j + k) % 4}" for j in range(20)) + f"""
        csrr x6, mscratch
        add  x7, x7, x6
        csrrs x8, mscratch, x7
        xor  x9, x9, x8
""" for k in range(8)),
}


@pytest.mark.parametrize("kind", list(CSR_BEHIND))
def test_ooo_behind_csr(kind):
    paged = {"mode": "S", "pages": "4k"} if kind == "translation" else None
    seen = check_vs_iss(f"behind_csr_{kind}", programs.wrap(CSR_BEHIND[kind], paged=paged), bp_check=True)["ooo_seen"]
    want = {"translation": ["CSR write squashes what is behind it", "CSR instruction goes alone: it did squash before"],
            "trap": ["CSR instruction with finished ones behind it", "exception"],
            "ports": ["CSR instruction waits for the write port", "mispredict behind a waiting CSR instruction"]}[kind]
    for what in want + ["dispatch behind a CSR instruction", "CSR operand read before it is the oldest"]:
        assert seen[what] >= 2, (what, dict(seen))
    # once for each of the eight, then they go alone
    assert seen["CSR write squashes what is behind it"] <= 8, dict(seen)


def test_ooo_behind_csr_interrupts():
    """Interrupts off and on again around a few loads and stores, as the kernel does all the time."""
    seen = Counter()
    for k in range(3):
        body = "        li   x20, 40\n1:\n" + "".join(f"""
        csrrci x5, mstatus, 8
        ld   x6, {8 * j}(x31)
        add  x6, x6, x{1 + j}
        sd   x6, {8 * j}(x31)
        {'csrsi mstatus, 8' if j % 2 else 'csrs mstatus, x5'}
        mul  x7, x7, x6
        addi x7, x7, {j}
""" for j in range(3)) + "        addi x20, x20, -1\n        bnez x20, 1b\n"
        seen.update(check_vs_iss(f"behind_csr_irq{k}", programs.wrap(body, irq={"timer_first": 300, "external": True}), min_irqs=5,
                                 ext_irq={"seed": k, "min_gap": 15, "max_gap": 90}, bp_check=True, mem_maxlat=k)["ooo_seen"])
    for what in ("interrupt while a CSR instruction waits", "dispatch behind a CSR instruction"):
        assert seen[what] >= 5, (what, dict(seen))
    assert not seen["CSR write squashes what is behind it"]


# x20: a line that is in no cache (stores to it wait), x31: one that is in the D$
ATOMIC_BESIDE_STORES = "".join(f"""
        sd   x{1 + k % 7}, {k % 4 * 8}(x20)
        sd   x{2 + k % 7}, {(k + 1) % 4 * 8 + 32}(x20)
        {fence}
        amoadd.{'dw'[k % 2]}{order} x5, x6, ({base})
        add  x7, x7, x5
        sd   x7, 0(x31)
        amoxor.d x5, x7, ({base})
        xor  x9, x9, x5
        lr.d x5, (x31)
        sc.d x8, x7, (x31)
        add  x9, x9, x8
        ld   x5, {k % 4 * 8}(x20)
        add  x9, x9, x5
        addi x20, x20, 64
""" for k, (fence, order, base) in enumerate(
    [("nop", "", "x31"), ("fence w, w", "", "x31"), ("nop", ".rl", "x31"), ("nop", "", "x20"), ("addi x5, x5, 1", ".aq", "x31"),
     ("nop\n        nop\n        nop", "", "x31"), ("fence\n        sd x5, 16(x31)", "", "x31"), ("nop", ".aqrl", "x31")] * 6))


# only the first store is from before the FENCE; the others still wait for their lines when it has gone
ATOMIC_BESIDE_STORES += """
        sd   x1, 0(x20)
        fence
        sd   x1, 1024(x20)
        sd   x1, 1632(x20)
        sd   x1, 2016(x20)
        sd   x1, 4096(x31)
        amoadd.d x5, x6, (x31)
        add  x7, x7, x5
        addi x20, x20, 64
""".replace("4096(x31)", "768(x20)") * 8


@pytest.mark.parametrize("lat", [0, 7, 40])
def test_ooo_atomic_beside_stores(lat):
    seen = check_vs_iss(f"atomic_beside_stores{lat}", programs.wrap("        mv   x20, x19\n        ld   x5, 0(x31)\n" + ATOMIC_BESIDE_STORES),
                        bp_check=True, mem_minlat=lat, mem_maxlat=3)["ooo_seen"]
    for what in ("atomic passes committed stores", "atomic waits for a store to the same doubleword", "atomic with rl waits for the stores",
                 "atomic waits for the stores before a FENCE", "atomic reads beside a refill"):
        assert seen[what] >= 5, (what, dict(seen))


# x20: lines that are nowhere, or dirty ones of the same set; x31: a line in the D$
_ALIGNED = "        addi x19, x19, 31\n        andi x19, x19, -32\n        mv   x20, x19\n"     # (`big` isn't aligned to a line)
_LINE = "".join(f"        sd   x{1 + k}, {8 * k}(x20)\n" for k in range(4))
WHOLE_LINES = {
    "copy": "\n".join(f"{_LINE}        ld   x{5 + k % 3}, {8 * (k % 4)}(x20)\n        addi x1, x1, 5\n        addi x20, x20, {32 if k % 9 else 1024}" for k in range(60)),
    # five lines of one set, twice: the new line itself may be replaced; loads of it at once and from all sides
    "one_set": "\n".join(f"{_LINE}        andi x9, x4, 0\n{'        addi x9, x9, 0\n' * (k % 18)}        add  x9, x9, x20\n        ld   x5, 24(x9)\n        ld   x6, 16(x9)\n        add  x4, x5, x6\n        lw   x7, {4 * (k % 8)}(x20)\n"
                         f"        {'li   x21, -20480' if k % 6 == 5 else 'lui  x21, 1'}\n        add  x20, x20, x21\n"
                         for k in range(90)),
    # misses fill the MSHRs
    "busy": "        li   x22, 16384\n        add  x22, x22, x20\n" + "\n".join(
        "".join(f"        ld   x{5 + j}, {j * 32}(x22)\n" for j in range(4)) +
        f"{_LINE}        addi x20, x20, 32\n        addi x22, x22, 128\n        add  x1, x1, x5" for k in range(40)),
    # almost: a hole, bytes, the wrong order, another line, and something between that waits for the stores
    "almost": "\n".join(f"""
        li   x20, {64 * (k * 13 % 64) + 2048 * (k % 5)}
        add  x20, x20, x19
        li   x7, -1
        sd   x1, 0(x20)
        sd   x2, 8(x20)
        sd   x3, 16(x20)
        {odd}
        sd   x4, {last}(x20)
        ld   x5, 24(x20)
        ld   x6, 16(x20)
        add  x3, x5, x6""" for k, (odd, last) in enumerate([("nop", 32), ("nop", 8), ("sw x7, 24(x20)", 40), ("sd x4, 24(x20)", 24), ("sd x5, 0(x20)", 24), ("fence.i", 24),
                                                ("amoadd.d.aqrl x5, x6, (x31)", 24), ("amoadd.d x5, x6, (x31)", 24), ("divu x4, x7, x2", 24),
                                                ("fence", 24), ("sb x5, 25(x20)", 24)] * 5)),
}


# the first store waits for the fourth, and that one for an atomic that waits for the first: not for ever
WHOLE_LINES["between"] = "".join("""
        sd   x1, 0(x20)
        sd   x2, 8(x20)
        sd   x3, 16(x20)
        amoadd.d.aqrl x5, x6, (x31)
        sd   x4, 24(x20)
        addi x20, x20, 256
""" for _ in range(20))


# four stores to one line, but not all of it. (No load of it at once: that would fetch it. The divide: were the first
# committed before the others have addresses, the D$ would ask for the line ahead, as for any committed store)
WHOLE_LINES["order"] = "        li   x10, -1\n        li   x11, 1\n" + "".join("        divu x12, x10, x11\n" + "".join(f"        sd   x{1 + j}, {8 * d}(x20)\n" for j, d in enumerate(o)) + "        addi x20, x20, 160\n"
                               for o in ((0, 1, 2, 1), (0, 1, 1, 3), (0, 2, 3, 3), (0, 1, 2, 3), (1, 1, 2, 3), (0, 0, 1, 2), (3, 2, 1, 0)) * 5) + """
        mv   x20, x19
        li   x21, 700
1:      ld   x5, 0(x20)
        add  x6, x6, x5
        xor  x7, x7, x6
        addi x20, x20, 8
        addi x21, x21, -1
        bnez x21, 1b
"""


# Five lines of one set in turn: each one drives out the next one to be written, which so comes while its old copy is on
# its way to memory. The new line may not be written back before the old one, nor the old one be what is read at the end
WHOLE_LINES["again"] = "\n".join(f"{_LINE}        addi x1, x1, 7\n        addi x4, x4, 9\n        {'li   x21, -16384' if k % 5 == 4 else 'lui  x21, 1'}\n        add  x20, x20, x21"
                                 for k in range(60)) + """
        mv   x20, x19
        li   x21, 5
        lui  x22, 1
1:      ld   x5, 0(x20)
        ld   x6, 24(x20)
        xor  x7, x5, x6
        add  x20, x20, x22
        addi x21, x21, -1
        bnez x21, 1b
"""


@pytest.mark.parametrize("kind", list(WHOLE_LINES))
def test_ooo_whole_lines(kind):
    """Lines that four stores overwrite completely aren't read first."""
    seen = check_vs_iss(f"whole_lines_{kind}", programs.wrap(_ALIGNED + WHOLE_LINES[kind]),
                        bp_check=True, mem_check=True, mem_minlat=20, mem_maxlat=3)["ooo_seen"]
    want = {"copy": [], "busy": ["line that isn't read, no free MSHR"],
            "one_set": ["load in a new line that isn't all written", "line that isn't read replaces a dirty one"],
            "order": [], "again": ["whole line written again while its old data goes to memory"], "between": ["store has waited long enough for the rest of the line"],
            "almost": ["store waits until the whole line has committed", "store has waited long enough for the rest of the line"]}[kind]
    for what in want + ["line that isn't read"] * (kind != "between"):
        assert seen[what] >= 3, (what, {k: v for k, v in seen.items() if "line" in k})
    if kind == "order":
        assert seen["line that isn't read"] == 5, dict(seen)


# Something else touches the line (x20) while four stores write it: before, between and behind them. {o}: offset in it
LINE_AND = {
    "partial_store": "sh   x9, {o2}(x20)",
    "load": "ld   x5, {o}(x20)\n        add  x9, x9, x5",
    "atomic": "addi x4, x20, {o}\n        amoadd.d x5, x9, (x4)\n        add  x9, x9, x5",
    "atomic_rl": "addi x4, x20, {o}\n        amoxor.w.aqrl x5, x9, (x4)\n        add  x9, x9, x5",
    "clean": programs.cbo(1, "x20"),
    "flush": programs.cbo(2, "x20"),
    "fence_i": "fence.i",
    "trap": "lw   x5, 1(x31)",                             # the stores behind it are squashed and come again
    "refill": "addi x4, x20, 32\n        ld   x5, 0(x4)\n        ld   x6, {o}(x20)\n        add  x9, x9, x6",
    "uncached": "li   x4, 0x02004000\n        ld   x5, 0(x4)",
    # wrong path, taken for the first time: more stores of the line, or the missing ones with other data
    "squashed": "divu x13, x10, x11\n        bnez x13, 7f\n        sd   x9, {o}(x20)\n        sd   x9, 24(x20)\n        sd   x9, 32(x20)\n        .balign 16\n7:      nop",
}


def whole_line_and(kind: str) -> str:
    body = _ALIGNED + "        li   x10, -1\n        li   x11, 1\n        li   x9, 0x1234567\n"
    for k in range(100):
        # every second time behind the four, and 0 to 24 cycles later: x20 comes late
        where = k // 2 % 5 if k % 2 else 4
        late = "" if k % 2 else "        andi x12, x9, 0\n" + "        addi x12, x12, 0\n" * (k // 2 % 25) + "        add  x20, x20, x12\n"
        event = late + "        " + LINE_AND[kind].replace("{o2}", str(k * 6 % 32)).replace("{o}", str(k * 24 % 32)) + "\n"
        body += "        addi x9, x9, 77\n" + ("        divu x13, x10, x11\n        add  x9, x9, x13\n" if k // 5 % 3 == 1 else "")
        for j in range(5):
            body += (event if where == j else "") + (f"        sd   x{(9, 1, 2, 3)[j]}, {8 * j}(x20)\n" if j < 4 else "")
        body += "        ld   x1, 24(x20)\n        ld   x2, 0(x20)\n        ld   x3, 8(x20)\n        lw   x5, 20(x20)\n        add  x9, x9, x5\n" * (k % 3 != 0)
        body += f"        addi x20, x20, {96 if k % 7 else 672}\n"
    body += """
        mv   x20, x19                # all of it once more
        li   x21, 1500
1:      ld   x5, 0(x20)
        add  x6, x6, x5
        xor  x7, x7, x6
        addi x20, x20, 8
        addi x21, x21, -1
        bnez x21, 1b
"""
    return body


@pytest.mark.parametrize("kind", list(LINE_AND))
def test_ooo_whole_line_and(kind):
    seen = check_vs_iss(f"whole_line_and_{kind}", programs.wrap(whole_line_and(kind)), bp_check=True, mem_minlat=12, mem_maxlat=5,
                        ignore_words=UNMODELLED if kind == "uncached" else ())["ooo_seen"]
    assert seen.get("line that isn't read", 0) >= 5, {k: v for k, v in seen.items() if "line" in k}


def whole_line_of_ptes() -> str:
    """Four PTEs written by four stores, and used at once: by loads and by fetch."""
    va = programs.alias_va("rw")
    body = f"""
        la   x20, pt_l0 + {8 * 0x130}
        li   x8, 0x80130000
        li   x9, {0x80120 << 10 | 0xC7:#x}
        li   x12, {1 << 10}
        li   x22, {0x20_0000 * 0 + va - 0x8000_0000 + 0x12_0000 + 0x8000_0000:#x}
"""
    for k in range(4):
        body += f"        li   x5, {0x5A5A * (k + 1)}\n        lui  x6, {k}\n        add  x6, x6, x22\n        sd   x5, 0(x6)\n        sd   x5, 8(x6)\n"
    for k in range(12):
        body += f"{programs.out_of_caches('x20')}        fence\n" + "".join(
            f"        add  x{1 + j}, x9, x0\n" + f"        add  x{1 + j}, x{1 + j}, x12\n" * ((j + k) % 4) for j in range(4))
        body += "".join(f"        sd   x{1 + j}, {8 * j}(x20)\n" for j in range(4)) + "        sfence.vma\n"
        body += "".join(f"        lui  x6, {(j + k) % 4}\n        add  x6, x6, x8\n        ld   x5, {8 * (j & 1)}(x6)\n        add  x7, x7, x5\n        slli x7, x7, 1\n"
                        for j in range(4))
    return body


def test_ooo_whole_line_of_ptes():
    seen = check_vs_iss("whole_line_of_ptes", programs.wrap(whole_line_of_ptes(), paged={"mode": "S", "pages": "4k"}), bp_check=True, mem_minlat=12)["ooo_seen"]
    assert seen["line that isn't read"] >= 6, {k: v for k, v in seen.items() if "line" in k}


def whole_line_of_code() -> str:
    """Four stores write eight instructions; FENCE.I; they run."""
    code = lambda k: [0x00138393 + (k << 20), 0x00239393, 0x0063C3B3, 0x00008067] * 2  # noqa: E731  (addi, slli, xor x7; ret)
    body = _ALIGNED + "        li   x6, 0x1357\n        li   x10, -1\n        li   x11, 1\n"
    for k in range(72):
        c = code(k)
        body += "".join(f"        li   x{2 + j}, {c[2 * j + 1] << 32 | c[2 * j]:#x}\n" for j in range(4))
        body += "        divu x13, x10, x11\n"           # (all four have their addresses long before the first commits. The time that it waits for
                                                         # the others begins when it has committed, not here)
        body += "".join(f"        sd   x{2 + j}, {8 * j}(x20)\n" for j in range(4))
        body += f"        fence.i\n        jalr x1, {16 * (k & 1)}(x20)\n        addi x20, x20, {32 if k % 4 else 1024}\n        li   x6, 0x1357\n"
    return body


def test_ooo_whole_line_of_code():
    seen = check_vs_iss("whole_line_of_code", programs.wrap(whole_line_of_code()), bp_check=True, mem_minlat=12)["ooo_seen"]
    assert seen["line that isn't read"] >= 40, {k: v for k, v in seen.items() if "line" in k}


def test_ooo_whole_line_and_a_device():
    """A device copies lines that were written without being read, and into some that will be."""
    from test_device import copy
    body = _ALIGNED + "        li   x9, 4096\n        add  x20, x19, x9\n        li   x9, 0x7654321\n"
    for k in range(12):
        body += f"        addi x6, x19, {64 * k}\n        addi x7, x20, {64 * k}\n"
        body += "".join(f"        mul  x9, x9, x9\n        addi x9, x9, {2 * j + 1}\n        mv   x{1 + j}, x9\n" for j in range(4))
        body += "".join(f"        sd   x{1 + j}, {8 * j}(x6)\n" for j in range(4)) + "".join(f"        sd   x{4 - j}, {8 * j}(x7)\n" for j in range(4))
        body += f"        {programs.cbo(1, 'x6')}\n        {programs.cbo(2, 'x7')}\n" + copy("x6", "x7", 4)
        body += f"        ld   x8, 24(x13)\n        fence\n        {programs.cbo(0, 'x7')}\n"
        body += "".join(f"        ld   x10, {8 * j}(x7)\n        slli x11, x11, 1\n        xor  x11, x11, x10\n" for j in range(4))
    seen = check_vs_iss("whole_line_device", programs.wrap(body), bp_check=True, mem_minlat=12)["ooo_seen"]
    assert seen["line that isn't read"] >= 8, {k: v for k, v in seen.items() if "line" in k}


def test_ooo_csr_mprv():
    """MPRV and MPP change how loads behind the CSR write are translated and checked."""
    body = "        ecall                       # (paged handler) continue in M\n        li   x6, 0x20000\n        li   x9, 0x1800\n" + f"""
        li   x28, {programs.alias_va("other_u") - 0x8000_0000}
        add  x28, x28, x19
        li   x10, -1
        li   x11, 1
        li   x20, 3
        csrc mstatus, x9                # MPP = U: with MPRV the page can be read, without it there is no such address
1:
""" + f"""
{_CSR_SLOW}
        csrs mstatus, x6
        ld   x7, 0(x28)
        addi x7, x7, 1
{_CSR_SLOW}
        csrc mstatus, x6
        ld   x8, 0(x19)
        addi x8, x8, 1
""" * 2 + """
        addi x20, x20, -1
        bnez x20, 1b
        csrs mstatus, x9
"""
    seen = check_vs_iss("csr_mprv", programs.wrap(body, paged={"mode": "S", "pages": "4k"}), bp_check=True)["ooo_seen"]
    assert 3 <= seen["CSR write squashes what is behind it"] <= 4, dict(seen)


def _copies(seed: int, n: int) -> str:
    """Few registers, many copies: of copies, back into their source, of x0, of loads that miss, of what a divide
    is still working on. Their sources written again at once, wrong paths, exceptions, copies as addresses."""
    rng = random.Random(seed)
    regs = [f"x{r}" for r in (5, 6, 7, 8, 9, 10)]
    body, k = "        li   x20, 0x7f8\n        li   x1, 0x4321\n" + "".join(f"        li   {r}, {rng.getrandbits(31)}\n" for r in regs), 0
    long = ".option push\n        .option norvc\n        addi {0}, {1}, 0\n        .option pop"     # (else it becomes c.mv, which is add rd, x0, rs)
    copy = lambda: rng.choice(["mv   {0}, {1}", long, long, "li   {0}, 0"])  # noqa: E731
    for _ in range(n):
        a, b, c = rng.choice(regs), rng.choice(regs), rng.choice(regs)
        kind = rng.choices(["copy", "swap", "alu", "load", "store", "div", "branch", "trap", "nearly", "jump"], [50, 6, 40, 8, 5, 3, 10, 1, 12, 5])[0]
        if kind == "copy":
            body += "        " + copy().format(a, b) + "\n"
        elif kind == "swap":
            body += f"        mv   x11, {a}\n        mv   {a}, {b}\n        mv   {b}, x11\n"
        elif kind == "alu":
            body += f"        {rng.choice(['add ', 'sub ', 'xor ', 'addw', 'sltu', 'mul '])} {a}, {b}, {c}\n" if rng.random() < .5 else f"        addi {a}, {b}, {rng.randint(-9, 9)}\n"
        elif kind in ("load", "store"):                    # the address by way of a copy
            body += f"        and  x12, {b}, x20\n        add  x12, x12, x19\n        mv   x13, x12\n        {'ld  ' if kind == 'load' else 'sd  '} {a}, 0(x13)\n"
        elif kind == "div":
            body += f"        divu {a}, {b}, {c}\n"
        elif kind == "nearly":                             # looks like a copy, or is one into x0
            body += "        " + rng.choice([f"neg  {a}, {b}", f"snez {a}, {b}", f"addi {a}, {b}, 1", f"add  {a}, x1, {b}", f"addiw {a}, {b}, 0",
                                             long.format("x0", b) + f"\n        add  {a}, x0, {c}\n        sub  {a}, {a}, x0"]) + "\n"
        elif kind == "jump":                               # writes what was a copy; its target isn't known the first time
            k += 1
            body += f"        la   x11, {k}f\n        mv   {a}, {b}\n        jalr {a}, 0(x11)\n        mv   {b}, {a}\n        mv   {c}, {b}\n{k}:      xor  {c}, {c}, {a}\n"
        elif kind == "branch":                             # copies on both paths
            k += 1
            body += f"        {rng.choice(['blt ', 'bltu', 'bge ', 'beq '])} {a}, {b}, {k}f\n" + "".join(
                "        " + (copy() if rng.random() < .6 else "addi {0}, {1}, 3").format(rng.choice(regs), rng.choice(regs)) + "\n"
                for _ in range(rng.randint(1, 5))) + f"{k}:\n"
        else:
            body += "        lw   x14, 1(x31)\n"
    return body


COPY_EVENTS = [e for e in EVENTS if "copy" in e or "copies" in e]


@pytest.mark.skipif(not sim.COPIES, reason="a core without register copies")
@pytest.mark.parametrize("seed", range(6))
def test_ooo_copies(seed):
    seen = check_vs_iss(f"copies_{seed}", programs.wrap(_copies(seed, 900)), bp_check=True,
                        mem_minlat=(0, 6, 25)[seed % 3], mem_maxlat=3)["ooo_seen"]
    missing = [e for e in COPY_EVENTS if not seen[e]]
    assert not missing and len(COPY_EVENTS) == 11, missing


@pytest.mark.skipif(not sim.COPIES, reason="a core without register copies")
def test_ooo_copy_timing():
    """Who reads a copy doesn't wait for it: 900 additions one behind the other, with and without copies between
    them. The reader dispatches behind the copy, or is decoded and dispatched together with it."""
    add, mv, work = "        addi x5, x6, 3\n", "        mv   x6, x5\n", "        xor  x7, x8, x9\n"
    t = {n: check_vs_iss(f"copy_timing_{n}", programs.wrap("        li   x20, 3\n        .balign 16\n1:\n" + b * 300 +
                                                          "        addi x20, x20, -1\n        bnez x20, 1b\n"))["cycles"]
         for n, b in (("behind", add + mv + work), ("beside", mv + add + work), ("plain", add.replace("x5", "x6") + work + work))}
    assert t["behind"] < t["plain"] + 60 and t["beside"] < t["plain"] + 60, t


@pytest.mark.parametrize("op", ["amoadd", "sc"])
def test_ooo_atomic_beside_every_beat(op):
    """An atomic writes in every cycle around the refill that a store before it started, in the bank of every beat."""
    body = "        mv   x20, x19\n        ld   x5, 0(x31)\n" + "".join(f"""
        divu x13, x5, x11
        sd   x6, 0(x20)
        addi x4, x31, {k // 24 * 8}
        lr.d x3, (x4)
        {"mul  x4, x4, x11" if k % 24 else "add  x4, x31, x0"}
""" + "        addi x4, x4, 0\n" * (k % 24) + f"""
        andi x4, x4, 0
        add  x4, x4, x31
        addi x4, x4, {k // 24 * 8}
        {"sc.d x8, x6, (x4)" if op == "sc" else "amoadd.d x5, x6, (x4)"}
        add  x9, x9, x8
        lr.d x7, (x4)
        sc.d x8, x5, (x4)
        add  x9, x9, x8
        ld   x7, (x4)
        add  x6, x6, x7
        addi x20, x20, 64
""" for k in range(96))
    seen = Counter()
    for lat in (6, 7, 9):                        # (the program has a rhythm of its own, another one for each WIDTH)
        seen.update(check_vs_iss(f"every_beat_{op}{lat}", programs.wrap(body), bp_check=True, mem_minlat=lat, mem_maxlat=0)["ooo_seen"])
    assert seen["atomic waits for the bank that a refill writes"] >= 4, dict(seen)


def test_ooo_atomic_timing():
    # A hit: at the head, look, write, done, and the next one's address
    assert slope("ooo_amo", "    amoadd.d x5, x6, (x31)\n") == 6.0
    # Behind a slow divide, each with a line of its own: that is on its way before the divide has finished
    body = "        mv   x20, x19\n        li   x10, -1\n        li   x11, 1\n" + """
        divu x13, x10, x11
        amoadd.d x5, x6, (x20)
        add  x7, x7, x5
        addi x20, x20, 320
""" * 40
    seen = check_vs_iss("ooo_amo_ahead", programs.wrap(body), bp_check=True, mem_minlat=10)["ooo_seen"]
    assert seen["atomic's line asked for ahead"] >= 30, dict(seen)


def test_ooo_behind_csr_timing():
    """20 independent instructions behind each CSR instruction: they don't wait, except behind menvcfg."""
    adds = "".join(f"    add x{1 + k % 7}, x11, x12\n" for k in range(20))
    behind, alone = (slope(f"ooo_csr_{c}", f"    csrrs x9, {c}, x0\n" + adds) for c in ("mscratch", "menvcfg"))
    assert behind <= 21 / sim.WIDTH + 2 and alone > behind + 2, (behind, alone)


def test_ooo_mispredict_penalty():
    # As in test_timing_cold_branches: 32 branches that are first taken in the
    # measured pass. 5 bubbles each (two more than in order), minus the nop
    # that a not-taken branch lets through
    taken, not_taken = (cycles_of(f"ooo_{op}", "    li x9, 1\n" + f"    {op} x18, {rs}, .+8\n    nop\n" * 32)
                        for op, rs in (("beq", "x9"), ("bne", "x18")))
    assert (taken["mispredicts"], not_taken["mispredicts"]) == (32, 0)
    assert 4 * 32 < taken["cycles"] - not_taken["cycles"] <= 5 * 32, (taken, not_taken)


# ----------------------------------------------------------- memory order
# x20: data; x5 = -1, x6 = 1; {late} turns x20 into the same address in x7, 34
# cycles later
_LATE = """
        divu x7, x5, x5              # 1, slowly
        addi x7, x7, -1
        add  x7, x7, x20
"""


def _order(body: str) -> str:
    return ("""
        mv   x20, x19
        li   x5, -1
        li   x6, 1
        li   x8, 40
        li   x9, 0
        li   x24, 0x2000000
""" + body.replace("{late}", _LATE))


def test_ooo_load_passes_unknown_store():
    # A store whose address takes a divide to compute, then a chain of loads
    # that has nothing to do with it
    chain = "".join("        ld   x10, 64(x20)\n        add  x11, x10, x20\n        sub  x20, x11, x10\n" for _ in range(6))
    store = cycles_of("order_pass", _order(("{late}        sd   x8, 0(x7)\n" + chain) * 8))["cycles"]
    none = cycles_of("order_pass_ref", _order(("{late}        add  x12, x8, x7\n" + chain) * 8))["cycles"]
    assert abs(store - none) <= 16, (store, none)


def test_ooo_violation_is_repaired_and_learnt():
    # The load reads what the store in front of it writes, 40 times over. It is
    # caught, run again, and from then on waits for the store's address.
    res = check_vs_iss("order_learn", programs.wrap(_order("""
1:      {late}
        sd   x8, 0(x7)
        ld   x10, 0(x20)
        add  x9, x9, x10
        addi x8, x8, -1
        bnez x8, 1b
""")), bp_check=True)
    seen = res["ooo_seen"]
    assert 1 <= seen["load run again"] <= 4, seen
    assert seen["load held for store addresses"] > 30, seen


ORDER = {
    # partial overlaps, in both directions: caught only if byte lanes are compared
    "overlap": """
        sd   x5, 0(x20)
        {late}
        sb   x8, 3(x7)
        lw   x10, 0(x20)
        lbu  x11, 3(x20)
        lbu  x12, 4(x20)             # not this one
        ld   x13, 8(x20)             # nor this one
""",
    # the load missed the cache and still waits for its data when the store
    # finds out
    "missed_load": """
        addi x20, x20, 512
        {late}
        sd   x8, 8(x7)
        ld   x10, 8(x20)
        add  x9, x9, x10
""",
    # two stores in between, the younger one known first
    "two_stores": """
        {late}
        sd   x8, 0(x7)
        sd   x9, 0(x20)
        ld   x10, 0(x20)
        add  x9, x9, x8
""",
    # what depends on the wrong value: an address, a branch, another store
    "dependents": """
        sd   x20, 0(x20)
        addi x11, x20, 256
        sd   x11, 256(x20)
        {late}
        sd   x11, 0(x7)
        ld   x12, 0(x20)
        ld   x13, 0(x12)
        sd   x13, 24(x12)
        beq  x12, x20, 2f
        addi x9, x9, 1
2:      ld   x14, 24(x20)
        addi x20, x20, 8
""",
    # the younger access faults first; the older one, later, isn't allowed to
    # be overtaken (or to be forgotten)
    "older_fault": """
        {late}
        lw   x10, 1(x7)
        lw   x11, 2(x20)
        sh   x8, 3(x20)
        addi x9, x9, 1
""",
    "younger_fault": """
        {late}
        sd   x8, 0(x7)
        sd   x8, 4(x20)
        ld   x10, 0(x20)
""",
    # atomics are never passed
    "atomic": """
        mul  x12, x8, x6
        mul  x12, x12, x6
        mul  x12, x12, x6
        amoadd.d x10, x12, (x20)
        ld   x11, 0(x20)
        {late}
        amoswap.d x10, x8, (x7)
        ld   x13, 0(x20)
        lr.d x14, (x20)
        ld   x15, 0(x20)
        {late}
        sd   x9, 8(x7)
        sc.d x16, x8, (x20)
        ld   x17, 0(x20)
""",
    # accesses that must wait their turn, behind one that needs the port first
    "device": """
        {late}
        sd   x8, 0(x7)
        lw   x10, 0(x24)
        ld   x11, 0(x20)
        {late}
        ld   x12, 0(x7)
        sw   x0, 0(x24)
        ld   x13, 0(x20)
""",
    "late_data": """
        {late}
        ld   x10, 0(x7)              # (waits for the divide)
        add  x10, x10, x8
        sd   x10, 0(x20)             # address first, data much later
        ld   x11, 0(x20)             # has to wait for that data
        ld   x12, 128(x20)           # but this one needn't
        add  x9, x9, x11
""",
}


@pytest.mark.parametrize("kind", list(ORDER))
def test_ooo_memory_order(kind):
    check_vs_iss(f"order_{kind}", programs.wrap(_order(ORDER[kind] * 4)), bp_check=True, mem_minlat=5, mem_maxlat=0)


def test_ooo_memory_order_paged():
    # The same with TLB misses: a page walk needs the port and all older stores,
    # so a younger one must not get in the way
    body = "".join(f"""
        sfence.vma
        {{late}}
        sd   x8, 0(x7)
        li   x11, {4096 * (1 + k % 3)}
        add  x11, x11, x19
        ld   x12, 0(x11)             # another page
        sd   x8, 8(x11)
        ld   x13, 0(x20)
        ld   x14, 8(x11)
""" for k in range(6))
    res = check_vs_iss("order_paged", programs.wrap(_order(body), paged={"mode": "S", "pages": "4k"}), bp_check=True)
    assert res["ooo_seen"]["retry when oldest: page walk"] >= 4, res["ooo_seen"]


# A store in the first AGU meets a younger load of the same bytes in the lookup stage. Stores get there only when
# their page wasn't in the D-TLB, and must find it there now. The store goes first, finds nothing and is held until
# it is the oldest. An older load then walks for the page; younger ones wait behind it for the port. They go when
# the walk is done, before the store finds out that it is the oldest. One, two or three others go before the load that
# matters: with the right number it is in lookup when the store comes.
_FIRST_PORT = "".join(f"""
        sfence.vma
        addi x8, x8, 1
        {{late}}
        ld   x10, 64(x7)             # walks
        sd   x8, {8 * (k % 8)}(x20)
""" + "        ld   x11, 72(x7)\n" * (1 + k % 3) + f"""
        ld   x12, {8 * (k % 8)}(x7)        # reads too early
        add  x9, x9, x12
""" for k in range(18))


# The same, but the first of the two loads reads too early and is finished before the store comes, and the store's
# data arrives sooner or later: before, with and after the address. The load that walks reads the same bytes, too, and
# rightly the old ones
_FIRST_PORT_DATA = "".join(f"""
        sfence.vma
        {{late}}
        ld   x10, {128 + 8 * k}(x7)
        sd   x8, {128 + 8 * k}(x20)
        ld   x12, {128 + 8 * k}(x7)
        ld   x11, 72(x7)
        add  x9, x9, x12
        add  x8, x10, x9
""".replace("        sd   x8", "        addi x8, x7, 1\n" + "        addi x8, x8, 1\n" * n + "        sd   x8") for k, n in enumerate([*range(3, 15)] * 3))

# The load behind the walk stays in lookup, because all MSHRs are taken, when the store gets its address: the same
# doubleword or, every second round, the one next to it. Lines 160 bytes apart: the second-level cache doesn't fetch
# them ahead. x20 and x21: the middle of two pages
_FIRST_PORT_STAYS = """
        li   x5, 4095
        add  x20, x20, x5
        srli x20, x20, 12
        slli x20, x20, 12
        addi x20, x20, 1024
        addi x20, x20, 1024
        addi x5, x5, 1
        add  x21, x20, x5
        li   x5, -1
""" + "".join(f"""
        sfence.vma
        addi x8, x8, 1
        {{late}}
        ld   x13, {480 * k - 2048}(x21)
        ld   x14, {480 * k - 1888}(x21)
        ld   x15, {480 * k - 1728}(x21)
        ld   x10, {320 * k - 2048}(x7)
        sd   x8, {320 * k - 1888 + 8 * (k % 2)}(x20)
        ld   x12, {320 * k - 1888}(x7)
        add  x9, x9, x12
""" for k in range(8))


# A load of a line on its way has half of its bytes from an older store. It waits a cycle in lookup before it may join
# the refill; if another store with the other half gets its address just then, the load has everything and must not
# wait for the line as well. The second store's address comes at every distance from the load's
_COVERED_LATE = "".join(f"""
        ld   x10, 16(x20)            # misses. The next round begins when its line is there
        sw   x8, 0(x20)
        addi x7, x20, 0
        addi x11, x20, 0
""" + "        addi x7, x7, 0\n" * n + "        addi x11, x11, 0\n" * 4 + """
        sw   x9, 4(x7)
        ld   x12, 0(x11)
        add  x9, x9, x12
        addi x8, x8, 3
        and  x13, x10, x0
        addi x20, x20, 224
        add  x20, x20, x13
""" for n in [*range(14)] * 3)                 # (up to 8 is enough at three instructions per cycle, not at two)


def test_ooo_load_covered_as_its_line_comes():
    seen = check_vs_iss("order_covered_late", programs.wrap(_order(_COVERED_LATE)), bp_check=True, mem_minlat=60,
                        mem_maxlat=0)["ooo_seen"]
    assert seen["load covered just as it could wait for its line"] >= 2, seen


# What waits for a load, and what waits for that: everything that issues in expectation of a hit, and wakes its own readers so.
# At every distance from the load, as either operand, and beside a second load. {f}: instructions between
_BEHIND_LOAD = {
    "chain": """
        ld   x5, 0(x20)
{f}        addi x6, x5, 1
        add  x7, x8, x6
        add  x9, x6, x7
        sub  x10, x9, x6
        sd   x7, 64(x20)
        xor  x8, x10, x5
""", "pair": """
        ld   x5, 0(x20)
        ld   x11, 8(x20)
{f}        add  x6, x11, x5
        add  x7, x5, x11
        add  x9, x8, x6
        addi x10, x7, 3
        add  x8, x9, x10
        sd   x8, 64(x20)
""", "multiply": """
        ld   x5, 0(x20)
{f}        mul  x6, x5, x8
        mul  x7, x8, x5
        addi x9, x5, 5
        mul  x10, x9, x8
        mul  x11, x8, x9
        ld   x12, 8(x20)
        mul  x13, x12, x9
        add  x8, x10, x11
        add  x8, x8, x13
        xor  x8, x8, x6
        xor  x8, x8, x7
""", "address": """
        ld   x5, 128(x20)
{f}        addi x6, x5, 8
        add  x7, x20, x6
        ld   x9, 0(x7)
        addi x10, x9, 1
        sd   x10, 64(x7)
        ld   x11, 64(x7)
        add  x8, x8, x11
""",
    # four misses take all MSHRs: the fifth load stays in lookup, and its readers wait beside it
    "stays": """
        ld   x12, 0(x21)
        ld   x12, 160(x21)
        ld   x12, 320(x21)
        ld   x12, 480(x21)
        ld   x5, 640(x21)
{f}        mul  x6, x5, x8
        mul  x7, x8, x5
        addi x9, x5, 1
        add  x10, x8, x9
        sd   x5, 64(x20)
        sd   x10, 72(x20)
        add  x8, x6, x7
        add  x8, x8, x10
        addi x21, x21, 800
"""}


@pytest.mark.parametrize("kind", list(_BEHIND_LOAD))
def test_ooo_behind_a_load(kind):
    """No interrupt would get a forgotten instruction going again here."""
    start = _ALIGNED + "        li   x8, 7\n        sd   x0, 128(x20)\n        li   x9, 12345\n        sd   x9, 0(x20)\n        sd   x9, 8(x20)\n" \
        "        li   x21, 4096\n        add  x21, x20, x21\n"
    fill = "".join("".join(_BEHIND_LOAD[kind].replace("{f}", "        addi x14, x14, 1\n" * n) for n in range(14)) for _ in range(3))
    check_vs_iss(f"behind_load_{kind}", programs.wrap(start + fill), bp_check=True, mem_minlat=30 if kind == "stays" else 0)


# A load that stays in lookup and hits then: half of its bytes come from a store, the other half from one that gets its address
# {n} cycles later. MUL may not go in expectation of it, and is dispatched {m} instructions behind it
_STAYS_THEN_HITS = "".join(f"""
        csrr x5, satp                # goes alone: dispatch isn't ahead of the load
        ld   x10, 16(x20)
        sw   x8, 0(x20)
        addi x7, x20, 0
        addi x11, x20, 0
""" + "        addi x7, x7, 0\n" * n + "        addi x11, x11, 0\n" * 4 + """
        sw   x9, 4(x7)
        ld   x12, 0(x11)
""" + "        addi x14, x0, 1\n" * m + """        mul  x15, x12, x9
        mul  x16, x12, x9
        mul  x17, x12, x8
        mul  x6, x9, x12
        mul  x5, x9, x12
        add  x9, x15, x16
        xor  x9, x9, x17
        add  x9, x9, x6
        xor  x9, x9, x5
        ori  x9, x9, 1
        addi x8, x8, 3
        and  x13, x10, x0
        addi x20, x20, 224
        add  x20, x20, x13
""" for m in range(8, 22) for n in range(0, 10))

# A load that waits for its line with a byte from a store, and then so many more that the load-miss queue is full: what the
# stores have for the next one in lookup may not go into the first one's place. (Two lines only: with more the MSHRs run out first)
_QUEUE_FULL_WITH_BYTES = "".join(f"""
        addi x14, x14, 3
        addi x5, x20, 0
        fence
        sb   x14, {k % 8}(x20)
        sb   x8, {168 + k % 5}(x20)
        sb   x8, {176 + k % 7}(x20)
        ld   x10, 0(x20)
""" + "        addi x5, x5, 0\n" * 8 + "".join(f"        ld   x{11 + j % 2}, {16 + 8 * (j % 4 // 2) + 160 * (j % 2)}(x5)\n" for j in range(7)) + f"""        ld   x13, 168(x5)
        ld   x15, 176(x5)
        xor  x9, x9, x10
        xor  x9, x9, x13
        add  x9, x9, x15
        addi x8, x8, 3
        addi x20, x20, 640
""" for k in range(24))

# ... and one whose line comes just as it enters the queue (at most distances it doesn't)
_LINE_COMES_AT_ONCE = "".join(f"""
        sb   x9, {k % 8}(x20)
        ld   x10, 24(x20)
""" + "        addi x14, x14, 1\n" * n + """        ld   x11, 0(x20)
        xor  x9, x9, x11
        addi x9, x9, 5
        and  x13, x10, x0
        addi x20, x20, 160
        add  x20, x20, x13
""" for k, n in enumerate([*range(90)] * 3))

# The ROB is full while its oldest instructions haven't been issued: nothing new may get into their places in the tables
_ROB_FULL = "".join(f"""
        divu x10, x8, x9
        addi x11, x10, {37 * k % 2000 + 1}
        lui  x12, {k + 1}
        addi x12, x12, {13 * k + 5}
        xori x13, x10, {29 * k % 1900 + 3}
""" + "".join(f"        addi x14, x14, {j + 1}\n" for j in range(72 if sim.ROB == 64 else 40)) + """
        add  x8, x8, x11
        xor  x8, x8, x13
        add  x8, x8, x12
        ori  x8, x8, 1024
""" for k in range(12))


@pytest.mark.parametrize("kind", ["stays_then_hits", "queue_full", "line_at_once", "rob_full"])
def test_ooo_late_answers(kind):
    body, lat = {"stays_then_hits": (_order(_STAYS_THEN_HITS), 60), "queue_full": (_order(_QUEUE_FULL_WITH_BYTES), 60),
                 "line_at_once": (_order(_LINE_COMES_AT_ONCE), 12), "rob_full": ("        li   x8, 123456789\n        li   x9, 3\n" + _ROB_FULL, 0)}[kind]
    seen = check_vs_iss(f"late_answers_{kind}", programs.wrap(body), bp_check=True, mem_minlat=lat, mem_maxlat=0)["ooo_seen"]
    if kind == "queue_full":
        assert seen["load-miss queue full, its first entry has bytes from a store, and so has the load in lookup"] >= 3, seen
    if kind == "line_at_once":
        assert seen["... and its line comes in the next cycle"] >= 3, seen


def test_ooo_first_port_store_meets_load_in_lookup():
    res = check_vs_iss("order_first_port", programs.wrap(_order(_FIRST_PORT), paged={"mode": "S", "pages": "4k"}), bp_check=True)
    assert res["ooo_seen"]["early read in lookup found by the first port"] >= 4, res["ooo_seen"]


def test_ooo_first_port_store_and_its_data():
    seen = check_vs_iss("order_first_port_data", programs.wrap(_order(_FIRST_PORT_DATA), paged={"mode": "S", "pages": "4k"}),
                        bp_check=True, mem_maxlat=0)["ooo_seen"]
    assert seen["early read found by the first port"] >= 4, seen
    assert seen["first port: an older load has read the same bytes"] >= 4, seen
    assert seen["first port: store address before its data"] >= 3, seen
    assert seen["first port: store address and data in one cycle"] >= 2, seen


def test_ooo_first_port_store_while_load_stays_in_lookup():
    seen = check_vs_iss("order_first_port_stays", programs.wrap(_order(_FIRST_PORT_STAYS), paged={"mode": "S", "pages": "4k"}),
                        bp_check=True, mem_minlat=60, mem_maxlat=0)["ooo_seen"]
    assert seen["first port: store address while a load stays in lookup"] >= 6, seen
    assert seen["first port: ... for the same doubleword"] >= 3, seen


# Four misses take all MSHRs, so the fifth load stays in the lookup stage. While it is
# there an older store finds out that it writes the same doubleword (or another one: every
# second round), and more users of the load's result are dispatched.
_STAYS = "".join(f"""
        addi x9, x9, {k + 1}
        {{late}}
        sd   x9, {160 + 8 * (k % 2)}(x7)
        ld   x10, 0(x20)
        ld   x11, 32(x20)
        ld   x12, 64(x20)
        ld   x13, 96(x20)
        ld   x14, 160(x20)
        add  x15, x14, x9
""" + "        addi x16, x16, 3\n" * 16 + """
        add  x17, x14, x15
        sd   x17, 176(x20)
        addi x20, x20, 256
""" for k in range(6))


def test_ooo_load_stays_in_lookup():
    res = check_vs_iss("order_stays", programs.wrap(_order(_STAYS)), bp_check=True, mem_minlat=60, mem_maxlat=0)
    seen = res["ooo_seen"]
    assert seen["store gets its address while a load stays in lookup"] >= 6, seen
    assert seen["load stays in lookup, its result wanted"] >= 40, seen


# Stores that the second memory port must hand back, or must not take at all
STORE_PORT = {
    # the lower 32 bits are a good address; bare: beyond the physical addresses, paged: not canonical
    "high_address": """
        li   x5, 1
        slli x5, x5, 40
        add  x6, x19, x5
        li   x7, 77
        sd   x7, 0(x19)              # (the page is in the D-TLB)
        ld   x8, 0(x19)
        sd   x8, 8(x6)               # traps
        ld   x9, 8(x19)
        sw   x7, 16(x6)
        ld   x10, 16(x19)
""" * 3,
    # The base comes from a load that finds a store without data in the lookup stage. What the load reads at that
    # moment is a pointer too, an old one
    "stale_base": """
        addi x20, x19, 256
        addi x21, x19, 512
        li   x5, 1
        li   x9, 0
""" + "".join(f"        sd   x21, {8 * k}(x20)\n" for k in range(24)) + "".join(f"""
        addi x9, x9, 1
        addi x22, x21, {8 + 8 * k}
        divu x22, x22, x5
        sd   x22, {8 * k}(x20)
        ld   x23, {8 * k}(x20)
        sd   x9, 0(x23)
        ld   x10, 0(x21)
        ld   x11, {8 + 8 * k}(x21)
""" for k in range(24)),
}


@pytest.mark.parametrize("paged", ["bare", "paged"])
@pytest.mark.parametrize("name", list(STORE_PORT))
def test_ooo_store_port(name, paged):
    res = check_vs_iss(f"store_port_{name}_{paged}", programs.wrap(STORE_PORT[name], paged={
        "mode": "S", "pages": "4k"} if paged == "paged" else None), bp_check=True)
    if name == "high_address":
        assert res["ooo_seen"]["store goes back to the first port"] >= 6


# The younger of two mispredicted branches resolves a cycle before the older one, which is
# in EX while the first one's redirect acts, and must survive it
_BRANCH_PAIR = "    li x5, -1\n    li x6, 1\n" + """
        mul  x7, x5, x6
        addi x8, x7, 2
        bnez x8, 1f
        bnez x7, 2f
        addi x9, x9, 1
2:      addi x9, x9, 2
        .balign 32
1:      addi x9, x9, 4
""" * 6


def test_ooo_two_mispredicts_in_a_row():
    res = check_vs_iss("branch_pair", programs.wrap(_BRANCH_PAIR), bp_check=True)
    assert res["ooo_seen"]["older branch in EX behind a mispredict"] >= 4, res["ooo_seen"]


# Groups of three in every position of the ROB, with everything that rename, dispatch and
# commit handle per slot: chains inside the group, one register written three times, three
# stores, a second branch, a slow head behind which finished ones pile up
_GROUPS = """
        divu x5, x6, x7
        add  x8, x9, x10
        add  x8, x8, x11
        add  x8, x8, x8
        add  x9, x8, x10
        sub  x10, x8, x9
        xor  x11, x9, x10
        sd   x8, 0(x31)
        sd   x9, 8(x31)
        sd   x10, 16(x31)
        sw   x9, 24(x31)
        sb   x8, 28(x31)
        ld   x12, 8(x31)
        beq  x0, x5, 1f
        beq  x5, x5, 1f
        addi x9, x9, 99
1:      addi x8, x12, 1
        addi x8, x8, 1
        addi x8, x11, 1
        bne  x0, x0, 2f
2:      addi x13, x13, 1
        addi x14, x13, 1
""" + "    .option push\n    .option norvc\n" + "    addi x15, x15, 3\n" * 3 + "    .option pop\n"


@wide
def test_ooo_groups_of_three():
    # (three times: at first the instructions come from the memory, too late to pile up behind the divide)
    code = ("    li x6, 1000\n    li x7, 3\n    li x9, 5\n    li x10, 7\n    li x16, 3\n7:\n" + (_GROUPS + "    nop\n") * 12 +
            "    addi x16, x16, -1\n    beqz x16, 8f\n    j 7b\n8:  nop\n")
    res = check_vs_iss("groups_of_three", programs.wrap(code), bp_check=True)
    seen = res["ooo_seen"]
    for what in ("three dispatched", "three committed", "three stores committed", "second branch waits for the next cycle",
                 "third instruction needs the first's result", "third instruction needs the second's result",
                 "third writes the register the first two write"):
        assert seen[what] >= 4, (what, seen)


# ------------------------------------------------- wrong paths and recovery
# A branch on the result of three slow divides: about 100 cycles during which
# the wrong path runs. {wp} is that path (at most one ROB full).
def _wrong_path(wp: str, after: str = "", rounds: int = 4, taken: bool = True) -> str:
    out = "    li x10, -1\n    li x11, 1\n"
    for k in range(rounds):
        out += f"""
        divu x13, x10, x11
        divu x13, x13, x11
        divu x13, x13, x11
        {'bnez' if taken else 'beqz'} x13, 1f
        {wp.replace('KK', str(k))}
        .balign 32
1:      {after.replace('KK', str(k))}
"""
    return out


WRONG_PATH = {
    # none of these may leave a trace
    "stores": ("sd x10, 0(x31)\n    sb x10, 9(x31)\n    ld x5, 0(x31)\n    sd x5, 16(x31)",
               "ld x6, 0(x31)\n    ld x7, 8(x31)\n    ld x8, 16(x31)"),
    "exceptions": ("lw x5, 1(x31)\n    .word 0\n    lw x6, 3(x31)", "lw x7, 0(x31)"),
    "illegal": (".word 0\n    ecall", "addi x7, x7, 1"),
    "csr": ("csrw mscratch, x10\n    addi x5, x5, 1", "csrr x7, mscratch"),
    "fence_i": ("fence.i", "addi x7, x7, 1"),
    "mret": ("mret", "addi x7, x7, 1"),
    "atomic": ("amoadd.d x5, x10, (x31)\n    addi x5, x5, 1", "ld x7, 0(x31)"),
    "sc": ("sc.d x5, x10, (x31)", "ld x7, 0(x31)"),
    "uncached": ("li x5, 0x2004000\n    sw x10, 0(x5)\n    lw x6, 0(x5)", "addi x7, x7, 1"),
    "misses": ("".join(f"ld x{5 + k}, {64 * k}(x20)\n    " for k in range(6)) + "addi x20, x20, 1024",
               "addi x20, x20, 32\n    ld x7, 0(x20)\n    addi x7, x7, 1"),
    "registers": ("".join(f"addi x{1 + k % 8}, x{1 + (k * 3) % 8}, {k}\n    " for k in range(28)),
                  "".join(f"addi x{1 + k}, x{1 + k}, 1\n    " for k in range(8))),
    "branches": ("beq x5, x6, 2f\n    addi x5, x5, 1\n2:  bne x5, x6, 3f\n    addi x6, x6, 3\n"
                 "3:  jal x7, 4f\n    nop\n4:  blt x5, x6, 5f\n    nop\n5:  addi x8, x8, 1",
                 "addi x5, x5, 1\n    addi x7, x7, 1\n    addi x8, x8, 1"),
}


@pytest.mark.parametrize("kind", list(WRONG_PATH))
def test_ooo_wrong_path(kind):
    wp, after = WRONG_PATH[kind]
    res = check_vs_iss(f"wrong_path_{kind}",
                       programs.wrap("    mv x20, x19\n    addi x31, x31, 0\n" + _wrong_path(wp, after)),
                       bp_check=True, mem_minlat=10, mem_maxlat=4)
    assert res["ooo_seen"]["mispredict"] >= 4


def _wrong_path_into_device(paged: bool) -> str:
    # Four bytes wait in the UART. Each round jumps to its receive buffer on the wrong
    # path, and then takes one byte out. Paged: through an executable page, which is in
    # the I-TLB after a first jump that does happen (and faults).
    va = programs.ALIAS_VA + (16 << 21) + 0x1000 if paged else 0xF000_1000
    setup = """
        li   x21, 0xF0001000
        li   x6, 0x07
        sb   x6, 16(x21)            # FCR: on, clear both
        li   x6, 0x10
        sb   x6, 32(x21)            # MCR: loop
""" + "".join(f"        li   x6, {0x41 + k}\n        sb   x6, 0(x21)\n" for k in range(4)) + f"""
        li   x20, {va:#x}
""" + ("""
        la   x5, pt_alias
        li   x6, 0x3C0000CF         # 0xF0000000, RWX
        sd   x6, 128(x5)
        sfence.vma
        jalr x1, 0(x20)
""" if paged else "")
    return programs.wrap(setup + _wrong_path("jr   x20", "lbu  x6, 0(x21)\n        add  x7, x7, x6"),
                         paged={"mode": "S", "pages": "4k"} if paged else None)


@pytest.mark.parametrize("mode", ["machine", "paged"])
def test_ooo_wrong_path_into_device(mode):
    """Fetch must not read a device on a wrong path either (rv64_axi_check is watching)."""
    res = check_vs_iss(f"wrong_path_into_device_{mode}", _wrong_path_into_device(mode == "paged"), bp_check=True)
    assert res["ooo_seen"]["mispredict squashes fetch outside RAM"] >= 4, res["ooo_seen"]


# The walker forgets its pointers to tables, so that the next walk starts at the root. The TLBs only lose this page, which nobody uses
_FROM_ROOT = "        li   x26, 0x801F0000\n        sfence.vma x26\n"


def _walk_beside_special(special: str, rounds: int = 64) -> str:
    # Each round: a wrong-path load starts a page-table walk, whose first reads miss the D$. The right path
    # goes on with a special access, which waits for the first miss as well; then the walk's next reads would run
    # beside it. Even rounds: two levels, the root's entries 4 to 7 all lead to pt_alias, so the PTE comes
    # with any of the line's four beats. Odd rounds: three levels, and two misses.
    body = f"""
        li   x10, -1
        li   x11, 1
        la   x20, pt_root
        la   x22, pt_alias
        la   x23, pt_l1
        la   x9, pt_l0 + 2048
        li   x21, 0x2004000
        ld   x5, 48(x20)
        sd   x5, 32(x20)
        sd   x5, 40(x20)
        sd   x5, 56(x20)
        addi x24, x20, 32
"""
    for k in range(rounds):
        body += f"""
        sfence.vma
        li   x8, {0x8010_0000 + 4096 * k if k & 1 else 0x1_0000_0000 + (k // 2 % 4 << 30) + 8 * k:#x}
        ld   x5, 0(x31)
        ld   x5, 0(x21)
        ld   x5, 0(x22)
        ld   x5, {8 * k}(x9)
{programs.out_of_caches('x23', flush=True)}{programs.out_of_caches('x20' if k & 1 else 'x24', flush=True)}
{_FROM_ROOT}
        fence
        ld   x13, 0(x31)            # (the branch gets ready some time after the fence, during the walk)
        or   x13, x13, x11
""" + "        addi x13, x13, 0\n" * (k * 5 % 32) + f"""        bnez x13, 1f
        ld   x6, 0(x8)
        .balign 32
1:      {special}
        addi x7, x7, 1
"""
    return body


SPECIAL = {"atomic": "amoadd.d x7, x11, (x31)", "device": "ld   x7, 0(x21)"}


@pytest.mark.parametrize("kind", list(SPECIAL))
def test_ooo_walk_beside_special_access(kind):
    """A page-table walk whose load is gone goes on. A special access must not run beside it: an atomic
    read the PTE instead of its own data, and a PTE that came together with a device's answer was lost."""
    res = check_vs_iss(f"walk_beside_special_{kind}",
                       programs.wrap(_walk_beside_special(SPECIAL[kind]), paged={"mode": "S", "pages": "4k",
                                                                                 "menvcfg": programs.ENV_CBCFE}),
                       bp_check=True, mem_minlat=20, mem_maxlat=12)
    assert res["ooo_seen"]["special access waits for a page walk"] >= 10, dict(res["ooo_seen"])


def _walk_beside_flush(rounds: int = 24) -> str:
    # The same with FENCE.I, which writes the D$ back set by set. The walk's last read misses in a set
    # that is full of dirty lines and not written back yet: the line it evicts must not get lost.
    body = """
        li   x11, 1
        la   x20, pt_root
        la   x9, pt_l0 + 2048
        li   x5, 4095
        add  x21, x19, x5
        not  x5, x5
        and  x21, x21, x5
        li   x5, 2048
        add  x21, x21, x5           # page offset 2048: the PTE's cache set
        li   x18, 4096
"""
    for k in range(rounds):
        body += f"""
        sfence.vma
        li   x8, {0x8010_0000 + 4096 * 4 * k:#x}
        addi x24, x9, {32 * k}
        addi x22, x21, {32 * k}
{programs.out_of_caches('x24', flush=True)}
""" + f"""        addi x7, x7, 3
        sd   x7, 0(x22)
        add  x22, x22, x18
""" * 6 + f"""
        ld   x5, 0(x31)             # (after the stores' own walks, and before the root leaves the D$)
        ld   x5, 0(x20)
{_FROM_ROOT}
        {programs.cbo(2, 'x20')}
        fence
        ld   x13, 0(x31)
        or   x13, x13, x11
""" + "        addi x13, x13, 0\n" * (k * 5 % 32) + f"""        bnez x13, 1f
        ld   x6, 0(x8)
        .balign 32
1:      fence.i
        addi x22, x21, {32 * k}
""" + """        ld   x5, 0(x22)
        add  x22, x22, x18
""" * 6
    return body


def test_ooo_walk_beside_flush():
    res = check_vs_iss("walk_beside_flush",
                       programs.wrap(_walk_beside_flush(), paged={"mode": "S", "pages": "4k", "menvcfg": programs.ENV_CBCFE}),
                       bp_check=True, mem_minlat=20, mem_maxlat=12)
    assert res["ooo_seen"]["flush waits for a page walk"] >= 10, res["ooo_seen"]


@rob32
def test_ooo_corner_cases():
    """The random programs reach every corner case of the core, with the
    shadow model watching (ooo_monitor)."""
    seen = Counter()

    def run(k, asm, **kw):
        res = check_vs_iss(f"ooo_corners_{k}", asm, bp_check=True, **kw)
        seen.update(res["ooo_seen"])

    for k, (lat, extra) in enumerate([(None, 0), (0, 0), (2, 30)]):
        run(f"mem{k}", programs.random_memory(2000 + k, length=900), mem_maxlat=lat, mem_minlat=extra)
        run(f"order{k}", programs.random_order(2000 + k, length=700, paged={"mode": "S", "pages": "4k"} if k else None),
            mem_maxlat=lat, mem_minlat=extra)
        run(f"rand{k}", programs.random_program(2000 + k, length=700), mem_maxlat=lat, mem_minlat=extra)
        run(f"irq{k}", programs.random_program(2100 + k, length=700, irq={"timer_first": 300, "external": True}),
            ext_irq={"seed": k, "min_gap": 20, "max_gap": 200}, mem_maxlat=lat, mem_minlat=extra)
    cbo = {"mode": "S", "pages": "4k", "menvcfg": programs.ENV_CBCFE}
    run("walk_special", programs.wrap(_walk_beside_special(SPECIAL["device"], rounds=12), paged=cbo), mem_minlat=20)
    run("walk_flush", programs.wrap(_walk_beside_flush(rounds=8), paged=cbo), mem_minlat=20)
    from test_core import _into_a_page_without_x
    run("fault_behind", _into_a_page_without_x())
    run("covered_late", programs.wrap(_order(_COVERED_LATE)), mem_minlat=60, mem_maxlat=0)
    for name, body, lat in (("lookup", _FIRST_PORT, 0), ("data", _FIRST_PORT_DATA, 0), ("stays", _FIRST_PORT_STAYS, 60)):
        run(f"first_port_{name}", programs.wrap(_order(body), paged={"mode": "S", "pages": "4k"}), mem_minlat=lat, mem_maxlat=0)
    run("paged", programs.random_program(2200, length=800, paged={"mode": "S", "pages": "4k"}))
    run("wrong", programs.wrap("    mv x20, x19\n" + "".join(
        _wrong_path(*WRONG_PATH[w], rounds=4) for w in ("csr", "exceptions", "misses", "registers"))))
    # more unresolved branches than checkpoints, all behind a slow divide
    run("misses", programs.wrap(_MANY_MISSES), mem_minlat=40, mem_maxlat=0)
    run("stays", programs.wrap(_order(_STAYS)), mem_minlat=60, mem_maxlat=0)
    run("faults", programs.wrap(_order((ORDER["older_fault"] + ORDER["late_data"]) * 4)))
    run("branches", programs.wrap(_wrong_path("nop", "".join(
        f"beq x13, x{1 + k % 3}, 2f\n    addi x{5 + k % 3}, x5, 1\n2:  " for k in range(12)) + "nop")))
    run("pair", programs.wrap(_BRANCH_PAIR))
    run("copies", programs.wrap(_copies(0, 900)))
    # a younger divide starts first and is squashed while it runs
    run("divide", programs.wrap("    li x5, -1\n    li x6, 1\n" + """
        mul  x7, x5, x6
        mul  x7, x7, x6
        mul  x7, x7, x6
        bnez x7, 1f
        divu x8, x5, x6
        addi x9, x9, 1
        .balign 32
1:      divu x9, x6, x5
""" * 6))
    # page walks whose load is squashed, and a TLB flush during them
    run("walk", squashed_walk("remap"), mem_minlat=40, mem_maxlat=0)
    run("walk_tlb_flush", squashed_walk("flush"), mem_minlat=60, mem_maxlat=0)
    run("device", _wrong_path_into_device(False))
    # jumps replaced by other instructions behind the predictor's back
    start = "    .balign 8\n    .option push\n    .option norvc\n    li x9, 0\n    .option pop\n"
    run("selfmod", programs.wrap((start + DIRECTED["fence_i_selfmod_lane1"]) * 4))
    # jumps whose target depends on the path
    run("interpreter", programs.wrap(INTERPRETER))
    for kind, body in CSR_BEHIND.items():
        run(f"csr_{kind}", programs.wrap(body, paged={"mode": "S", "pages": "4k"} if kind == "translation" else None))
    for kind, body in WHOLE_LINES.items():
        run(f"lines_{kind}", programs.wrap(_ALIGNED + body), mem_minlat=20, mem_maxlat=3)
    for lat in (0, 7):
        run(f"atomics{lat}", programs.wrap("        mv   x20, x19\n" + ATOMIC_BESIDE_STORES), mem_minlat=lat, mem_maxlat=3)
    if sim.WIDTH == 3:
        run("groups", programs.wrap("    li x6, 1000\n    li x7, 3\n" + (_GROUPS + "    nop\n") * 6))
    unreachable = ({"load-miss queue full"} if _L2_HOLDS_ALL else set()) | (set() if sim.COPIES else set(COPY_EVENTS))
    missing = {what: seen[what] for what in EVENTS + WIDE_EVENTS * (sim.WIDTH == 3) if seen[what] < 3 and what not in unreachable}
    assert not missing, missing


def _walk_evicts_special(kind: str, rounds: int = 96) -> str:
    # The abandoned walk ends while the special access waits for it, and its translation takes the place of the
    # special access's own one: that is the oldest of the eight in the D-TLB. If the access starts in this very
    # cycle, a walk for it starts beside it. x22: the special access's address, x8: other pages, x9: their PTEs.
    # The new walk's first read misses, and its next one comes when the atomic reads its data. Uncached: three
    # levels (root[7], a table at 0x80190000, pt_l0) and two misses, the last read comes at about the time of the answer.
    body = f"""
        li   x11, 1
        la   x20, pt_root
        la   x9, pt_l0 + 2048
        li   x8, 0x80100000
        li   x22, {programs.alias_va("rw") + 0x18_0000 if kind == "atomic" else 0x1_C018_0000:#x}
        li   x21, 0x80190000
        lui  x12, 1
        addi x23, x9, {8 * 24}
        srli x5, x9, 12             # the tables for "uncached"
        slli x5, x5, 10
        ori  x5, x5, 1
        sd   x5, 0(x21)
        li   x5, {0x80190 << 10 | 1:#x}
        sd   x5, 56(x20)
        li   x5, {1 << 61 | 0x80180 << 10 | 0xCF:#x}
        sd   x5, 1024(x9)
        sfence.vma
"""
    for k in range(rounds):
        body += f"""
{programs.out_of_caches('x23', flush=True)}
        fence
        sfence.vma
        ld   x5, 0(x22)             # the first of eight translations
        ld   x5, 0(x20)
        ld   x5, 0(x21)
        mv   x24, x8
""" + "        ld   x5, 1024(x24)\n        add  x24, x24, x12\n" * 5 + f"""
        addi x24, x20, 32
        {programs.cbo(2, 'x24')}
        {programs.cbo(2, 'x21')}
{_FROM_ROOT}
        li   x24, 0x80118000
        fence
        ld   x13, 1024(x8)
        or   x13, x13, x11
""" + "        addi x13, x13, 0\n" * (4 + k % 13) + f"""        bnez x13, 1f
        ld   x6, 0(x24)
        .balign 32
1:      {"amoadd.d x7, x11, (x22)" if kind == "atomic" else "ld   x7, 0(x22)"}
        addi x7, x7, 1
"""
    return body


@pytest.mark.parametrize("kind", ["atomic", "uncached"])
def test_ooo_walk_evicts_special_access(kind):
    """A special access that waited for an abandoned walk must not start in the cycle in which the walk ends:
    an atomic got a PTE instead of its data."""
    res = check_vs_iss(f"walk_evicts_special_{kind}",
                       programs.wrap(_walk_evicts_special(kind), paged={
                           "mode": "S", "pages": "4k", "menvcfg": programs.ENV_CBCFE | programs.MENV_PBMTE}),
                       bp_check=True, mem_minlat=8, mem_maxlat=12)
    assert res["ooo_seen"]["special access waits for a page walk"] >= 10, dict(res["ooo_seen"])
