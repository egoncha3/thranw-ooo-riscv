"""Memory shared with devices: CBO instructions (Zicbom), uncached pages (Svpbmt) and FENCE.

rv64_soc has a device that copies doublewords from memory to memory behind the caches
(rv64_axi_mem_sim). The reference simulator has no cache: it shows what a program gets that
does everything right. Where the core leaves something in the cache that should have been
written, or keeps a line that should have gone, the two differ."""

from __future__ import annotations

import os
import sys
from collections import Counter
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))
sys.path.insert(0, str(HERE))

import programs  # noqa: E402
import sim  # noqa: E402
from programs import ENV_CBCFE, ENV_FLUSH, ENV_INVAL, MENV_PBMTE, WAY, cbo  # noqa: E402
from test_core import SIG_X24, UNMODELLED, check_vs_iss, no_l2, timed  # noqa: E402

N_DEVICE = int(os.environ.get("N_DEVICE", "16"))
ALL = MENV_PBMTE | ENV_CBCFE | ENV_INVAL


@pytest.mark.parametrize("seed", range(N_DEVICE))
def test_random_device(seed):
    """M, S and U mode, on fast, random and slow memories."""
    paged = [None, {"mode": "S", "pages": "4k"}, {"mode": "U", "pages": "mega"}, {"mode": "S", "pages": "mega"}][seed % 4]
    check_vs_iss(f"random_device_{seed}", programs.random_device(seed, paged=paged),
                 mem_minlat=(0, 0, 25)[seed % 3], mem_maxlat=(None, 0, 3)[seed % 3])


def copy(src: str, dst: str, n: int) -> str:
    return f"""
        li   x13, 0xF0002000
        sd   {src}, 0(x13)
        sd   {dst}, 8(x13)
        li   x12, {n}
        sd   x12, 16(x13)
"""


def test_fence_after_waiting_for_a_device():
    """The loads behind the FENCE must not have read the buffer before the device was done.
    (Nothing but the FENCE holds them back: the lines are not in the cache.) Half of the
    time the read that waits for the device is late, as its address takes a division."""
    body = "        li   x9, 4096\n        add  x20, x19, x9\n"
    for k in range(8):
        body += f"""
        li   x5, {k + 1:#x}
        sd   x5, {64 * k}(x19)
        addi x6, x19, {64 * k}
        {cbo(1, "x6")}
        addi x7, x20, {64 * k}
""" + copy("x6", "x7", 1) + ("""
        li   x14, 1
        divu x14, x13, x14
        divu x14, x14, x5
        mul  x14, x14, x5
        remu x12, x13, x5
        add  x13, x14, x12
""" if k % 2 else "") + f"""
        ld   x8, 24(x13)
        fence i, r
        ld   x10, {64 * k}(x20)
        slli x11, x11, 4
        add  x11, x11, x10
"""
    check_vs_iss("device_fence", programs.wrap(body), mem_maxlat=0)


@no_l2
def test_timing_fence_between_missing_loads():
    """Four loads that miss overlap, unless FENCEs order them. One that only stores follow
    costs nothing."""
    def cycles(name, fence):
        # (16 blocks in an order without equal steps, which the data prefetcher would follow)
        body = "        mv   x5, x19\n        li   x6, 16\n        li   x12, 0\n1:\n" + "".join(
            f"        ld   x{rd}, {32 * i}(x5)\n        {fence}\n" for i, rd in enumerate((7, 8, 10, 11))) + """
        add  x12, x12, x6
        andi x12, x12, 15
        slli x5, x12, 7
        add  x5, x5, x19
        addi x6, x6, -1
        bnez x6, 1b
"""
        return check_vs_iss(name, programs.wrap(timed(body, warm=False)), ignore_words=UNMODELLED,
                            mem_maxlat=0, mem_minlat=30)["signature"][SIG_X24]
    none, order, store = (cycles(f"fence_{k}", f) for k, f in
                          (("none", "nop"), ("rr", "fence r, r"), ("rw", "fence rw, w")))
    print("cycles without a FENCE, with fence r,r, with fence rw,w:", none, order, store)
    assert order > 64 * 30, order                             # one memory latency per load
    assert none < order / 2 and abs(store - none) < 32, (none, order, store)


def test_clean_doesnt_wait_for_memory():
    """Cleaning a buffer: the write-backs overlap (one by one: about 38 cycles a line), and
    the lines stay in the cache."""
    body = "        mv   x5, x19\n        li   x6, 32\n1:      sd   x6, 0(x5)\n        addi x5, x5, 32\n        addi x6, x6, -1\n        bnez x6, 1b\n"
    clean = f"        mv   x5, x19\n        li   x6, 32\n2:      {cbo(1, 'x5')}\n        addi x5, x5, 32\n        addi x6, x6, -1\n        bnez x6, 2b\n"
    def cycles(name, b):
        return check_vs_iss(name, programs.wrap(timed(b, warm=False)), ignore_words=UNMODELLED,
                            mem_maxlat=0, mem_minlat=30)["signature"][SIG_X24]
    read = "        mv   x5, x19\n        li   x6, 32\n3:      ld   x7, 0(x5)\n        add  x8, x8, x7\n        addi x5, x5, 32\n        addi x6, x6, -1\n        bnez x6, 3b\n"
    dirty, cleaned, again = (cycles(n, b) for n, b in (
        ("device_dirty", body), ("device_clean", body + clean), ("device_clean_read", body + clean + read)))
    print("cycles per line cleaned, then read:", (cleaned - dirty) / 32, (again - cleaned) / 32)
    assert cleaned - dirty < 32 * 20
    assert again - cleaned < 32 * 8


def test_flush_more_lines_than_the_queue_holds():
    """Dirty lines flushed as fast as it goes, on a slow memory, then read again, the last
    one first: memory hasn't confirmed it yet."""
    loop = lambda op, n: f"        mv   x5, x19\n        li   x6, 32\n{n}:      {op}\n        addi x5, x5, 32\n        addi x6, x6, -1\n        bnez x6, {n}b\n"  # noqa: E731
    body = (loop("sd   x6, 8(x5)", 1) + loop(cbo(2, "x5"), 2) +
            loop("sub  x7, x19, x5\n        add  x7, x7, x19\n        ld   x7, 1000(x7)\n        slli x8, x8, 1\n        add  x8, x8, x7", 3))
    check_vs_iss("flush_many", programs.wrap(body), mem_maxlat=0, mem_minlat=40)


def test_prefetch_doesnt_bring_back_a_dropped_line():
    """Loads walk towards a line that the program then drops, for a device to write to. The data
    prefetcher wants that line, but may not fetch it any more: it would be the old one."""
    body = "        li   x9, 4096\n        add  x20, x19, x9\n"
    for k in range(4):
        body += f"""
        li   x5, {0x4321 + k:#x}
        sd   x5, {256 * k}(x19)
        addi x6, x19, {256 * k}
        {cbo(1, "x6")}
        addi x7, x20, {512 * k}
        li   x9, {4 + k % 3}
        mv   x15, x7
1:      ld   x8, 0(x15)
        addi x15, x15, 32
        addi x9, x9, -1
        bnez x9, 1b
        addi x15, x15, 96
        {cbo(0, "x15")}
""" + copy("x6", "x15", 1) + f"""
        ld   x8, 24(x13)
        fence
        ld   x10, 0(x15)
        slli x11, x11, 4
        add  x11, x11, x10
"""
    for lat in (0, 30):
        check_vs_iss(f"prefetch_dropped_{lat}", programs.wrap(body), mem_maxlat=0, mem_minlat=lat)


def test_copy_any_alignment():
    """The device itself: from and to every place in a line, 1 to 11 doublewords."""
    body = "        li   x9, 4096\n        add  x20, x19, x9\n        li   x9, 0x1234567\n"
    body += "".join(f"        mul  x9, x9, x9\n        addi x9, x9, {k + 1}\n        sd   x9, {8 * k}(x19)\n" for k in range(16))
    body += "".join(f"        addi x6, x19, {32 * k}\n        {cbo(1, 'x6')}\n" for k in range(4))
    for k in range(16):
        n = 1 + 7 * k % 11
        body += (f"        addi x6, x19, {8 * (k % 4)}\n        addi x7, x20, {8 * (k // 4)}\n" + copy("x6", "x7", n) +
                 "        ld   x8, 24(x13)\n        fence\n" +
                 "".join(f"        addi x6, x20, {32 * j}\n        {cbo(0, 'x6')}\n" for j in range(4)) +
                 "".join(f"        ld   x10, {8 * j}(x20)\n        slli x11, x11, 1\n        xor  x11, x11, x10\n" for j in range(14)))
    check_vs_iss("copy_alignment", programs.wrap(body))


def test_clean_line_isnt_written_again():
    """A line that was cleaned is clean: when the device has written to that memory since,
    neither another CLEAN nor a FLUSH may put the old data back."""
    body = "        li   x9, 4096\n        add  x20, x19, x9\n"
    for k, again in enumerate((1, 2)):
        body += f"""
        li   x5, {0x77 + k:#x}
        addi x6, x19, {64 * k}
        addi x7, x20, {64 * k}
        sd   x5, 0(x6)               # what the device copies
        sd   x0, 0(x7)               # ... to here
        {cbo(1, "x6")}
        {cbo(1, "x7")}
""" + copy("x6", "x7", 1) + f"""
        ld   x8, 24(x13)
        fence
        {cbo(again, "x7")}
        fence
        {cbo(0, "x7")}
        ld   x10, 0(x7)
        slli x11, x11, 8
        add  x11, x11, x10
"""
    check_vs_iss("clean_twice", programs.wrap(body))


# ------------------------------------------------------------------ who may do what
def test_cbo_privileges():
    """Every setting of CBIE and CBCFE in menvcfg and senvcfg, in S and U mode: which of the
    three raise an illegal instruction exception. (Bare translation; the reserved CBIE = 2 becomes 0.)"""
    body = "        ecall                       # (paged handler) continue in M\n        csrw satp, x0\n"
    for n, (me, se, mode) in enumerate((me, se, mode) for me in range(8) for se in range(8) for mode in (1, 0)
                                       if mode == 0 or se in (0, 7)):
        body += f"""
        li   x5, {me << 4:#x}
        csrw menvcfg, x5
        li   x5, {se << 4:#x}
        csrw senvcfg, x5
        csrr x6, menvcfg
        csrr x7, senvcfg
        add  x8, x8, x6
        add  x8, x8, x7
        li   x5, 0x1800
        csrc mstatus, x5
        li   x5, {mode << 11:#x}
        csrs mstatus, x5
        la   x5, {100 + n}f
        csrw mepc, x5
        addi x28, x19, 1024
        mret
{100 + n}:
        {cbo(0, "x28")}
        {cbo(1, "x28")}
        {cbo(2, "x28")}
        ecall
"""
    body += f"""
        csrw menvcfg, x0             # M mode needs none of it
        csrw senvcfg, x0
        {cbo(0, "x28")}
        {cbo(1, "x28")}
        {cbo(2, "x28")}
        li   x5, -1                  # which bits there are
        csrw menvcfg, x5
        csrw senvcfg, x5
        csrr x9, menvcfg
        csrr x10, senvcfg
        csrw menvcfg, x0
        .insn i 0x0F, 2, x0, x28, 3  # reserved
        .insn i 0x0F, 2, x0, x28, 4  # cbo.zero: not here
        .insn i 0x0F, 2, x1, x28, 1  # rd != 0
"""
    res = check_vs_iss("cbo_privileges", programs.wrap(body, paged={"mode": "S", "pages": "4k"}))
    n_illegal = Counter(t[0] for t in res["traps"])[2]
    assert n_illegal > 100, n_illegal


@pytest.mark.parametrize("mode", ["S", "U"])
def test_cbo_not_allowed_and_not_mapped(mode):
    """CBOs that menvcfg forbids, at addresses the D-TLB doesn't know, mapped or not: an illegal
    instruction and nothing else. The in-order core started a page-table walk beside the trap, and
    its page fault came as a second trap, inside the handler."""
    # (the walk went to the address in x_tval, which is the instruction by then: take the low gigapage away)
    body = "        li   x9, 0x3000000000       # nothing there\n        la   x5, pt_root\n        sd   x0, 0(x5)\n"
    for n in range(6):
        body += f"""
        li   x6, {n << 13:#x}
        add  x28, x9, x6
        add  x29, x19, x6
        {cbo(n % 3, "x28")}
        addi x7, x7, 1
        {cbo((n + 1) % 3, "x29")}
        addi x7, x7, 1
"""
    res = check_vs_iss(f"cbo_not_allowed_{mode}", programs.wrap(body, paged={"mode": mode, "pages": "4k"}))
    assert Counter(t[0] for t in res["traps"])[2] == 12, res["traps"]


def test_inval_drops_what_was_written():
    """The one thing the reference simulator can't show: in M mode (and with CBIE = 3) INVAL
    throws the line away, with CBIE = 1 it writes it back."""
    def prog(enter, cbie, scbie):
        return ("        ecall\n        csrw satp, x0\n" + f"""
        li   x5, 0x1111
        sd   x5, 1024(x19)
        addi x28, x19, 1024
        {cbo(2, "x28")}
        li   x5, 0x2222
        sd   x5, 1024(x19)
        li   x5, {cbie << 4}
        csrw menvcfg, x5
        li   x5, {scbie << 4}
        csrw senvcfg, x5
        li   x5, 0x1800
        csrc mstatus, x5
        li   x5, {enter << 11:#x}
        csrs mstatus, x5
        la   x5, 1f
        csrw mepc, x5
        mret
1:      {cbo(0, "x28")}
        fence
        ld   x20, 1024(x19)
        li   x5, 0xF0000008          # tell the test bench: the reference can't follow
        sw   x20, 0(x5)
        li   x5, 0xF0000000
        li   x6, 1
        sw   x6, 0(x5)
2:      j    2b
""")
    for name, enter, cbie, scbie, want in (("m", 3, 0, 0, 0x1111), ("s_inval", 1, 3, 1, 0x1111), ("s_flush", 1, 1, 3, 0x2222),
                                           ("u_inval", 0, 3, 3, 0x1111), ("u_flush_m", 0, 1, 3, 0x2222),
                                           ("u_flush_s", 0, 3, 1, 0x2222)):
        work = sim.BUILD / "core" / f"inval_{name}"
        hex_file, _ = programs.build(f"inval_{name}", programs.wrap(prog(enter, cbie, scbie), paged={"mode": "S", "pages": "4k"}), work)
        res = sim.run_program(f"inval_{name}", hex_file, work, expect_tohost=1, max_cycles=20_000)
        assert res["signature"] == [want], (name, [hex(x) for x in res["signature"]])


# ------------------------------------------------------------------- pages and faults
def _pages() -> str:
    out = []
    for n, (kind, *_) in enumerate(programs.ALIAS_KINDS):
        va = programs.alias_va(kind) - 0x8000_0000
        # (a line of its own for each kind: some don't go through the cache)
        out.append(f"""
        li   x28, {va + 1024 + 128 * n}
        add  x28, x28, x19           # ({kind})
        addi x29, x28, 13            # any address in the line
        {cbo(1, "x29")}
        {cbo(2, "x29")}
        {cbo(0, "x29")}
        ld   x5, 0(x28)
        xor  x20, x20, x5
        sd   x20, 8(x28)
        lw   x5, 12(x28)
        xor  x20, x20, x5
        sh   x20, 18(x28)
        lbu  x5, 19(x28)
        xor  x20, x20, x5
        lr.d x5, (x28)               # atomics: not on uncached pages
        sc.d x6, x20, (x28)
        amoadd.w x5, x20, (x28)
        xor  x20, x20, x5
        xor  x20, x20, x6
        ld   x5, 8(x28)
        xor  x20, x20, x5
        fence
        {cbo(2, "x29")}
""")
    return "".join(out)


@pytest.mark.parametrize("mode,pages", [("S", "4k"), ("U", "mega")])
@pytest.mark.parametrize("on", [1, 0], ids=["types_on", "types_off"])
def test_pages(mode, pages, on):
    """CBOs, loads, stores and atomics through every kind of page, valid or not. With
    menvcfg.PBMTE = 0 a memory type is a page fault."""
    env = ENV_CBCFE | ENV_FLUSH
    res = check_vs_iss(f"device_pages_{mode}{on}", programs.wrap(_pages(), paged={
        "mode": mode, "pages": pages, "menvcfg": env | (MENV_PBMTE if on else 0), "senvcfg": env}))
    causes = Counter(t[0] for t in res["traps"])
    assert causes[15] > 30 and causes[13] > 20 and causes[7] >= (4 if on else 1), causes


def test_cbo_outside_memory():
    """Access faults (a store's): devices, and addresses beyond the physical ones."""
    body = "".join(f"        li   x28, {a:#x}\n        {cbo(op, 'x28')}\n"
                   for a in (0x0200_4000, 0xF000_1000, 0xF400_0000, 0x1_8000_0000, 0x7FFF_FFE0) for op in (0, 1, 2))
    res = check_vs_iss("cbo_outside", programs.wrap(body))
    assert Counter(t[0] for t in res["traps"])[7] == 15, res["traps"]


def test_uncached_page_isnt_cached():
    """Writes through an uncached page are in memory without a CLEAN, and reads see what a
    device wrote without an INVAL."""
    nc = programs.alias_va("nc") - 0x8000_0000
    body = f"""
        li   x15, {nc:#x}
        li   x9, {WAY}
        add  x20, x19, x9            # not touched through the cache
        add  x21, x20, x9
        add  x22, x20, x15
        add  x23, x21, x15
        li   x24, 4
        li   x5, 0x1234
1:      sd   x5, 0(x22)
        sw   x5, 12(x22)
        sb   x24, 23(x22)
""" + copy("x20", "x21", 4) + """
        ld   x6, 24(x13)
        ld   x7, 0(x23)
        ld   x8, 8(x23)
        ld   x10, 16(x23)
        add  x11, x11, x7
        xor  x11, x11, x8
        sub  x11, x11, x10
        mul  x5, x5, x7
        addi x5, x5, 77
        addi x24, x24, -1
        bnez x24, 1b
"""
    check_vs_iss("uncached_page", programs.wrap(body, paged={"mode": "S", "pages": "4k", "menvcfg": ALL}))
