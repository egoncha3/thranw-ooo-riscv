"""Unit test: rv64_tlb against a model, with fills, both kinds of flush and lookups. Pages of all three sizes that
overlap, as after a PTE changed without an SFENCE.VMA: the newer one replaces the older, never both match."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer

N = 8


def same_page(a: int, b: int, level: int) -> bool:
    return a >> 9 * level == b >> 9 * level


@cocotb.test()
async def tlb_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(1), Counter()
    bits = ("r", "w", "x", "u", "d", "nc")
    for s in ["rst_n", "flush", "flush_pg", "flush_vpn", "vpn", "fill", "fill_vpn", "fill_level", "fill_ppn"] + [f"fill_{b}" for b in bits]:
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    pages = [a << 18 | b << 9 | c for a in (3, 256) for b in (0, 5) for c in (0, 1, 6)]
    tlb, nxt = [None] * N, 0                        # (vpn, level, ppn, bits)
    for cycle in range(30000):
        # ---- lookups
        for vpn in rng.sample(pages, 4):
            dut.vpn.value = vpn
            await Timer(1, unit="ns")
            hits = [e for e in tlb if e and same_page(e[0], vpn, e[1])]
            assert len(hits) <= 1
            assert int(dut.hit.value) == len(hits), f"cycle {cycle}: {vpn:#x}, {hits}"
            if hits:
                _, level, ppn, b = hits[0]
                low = (1 << 9 * level) - 1
                got = (int(dut.ppn.value), tuple(int(getattr(dut, x).value) for x in bits))
                assert got == (ppn & ~low | vpn & low, b), f"cycle {cycle}: {vpn:#x} gives {got}, not {hits[0]}"
                seen[f"hit, level {level}"] += 1
        # ---- the edge
        flush, pg, fv = rng.random() < 0.05, rng.random() < 0.8, rng.choice(pages)
        fill, new = rng.random() < 0.3, (rng.choice(pages), rng.choice([0, 0, 1, 2]), rng.randrange(1 << 20),
                                         tuple(rng.randrange(2) for _ in bits))
        dut.flush.value, dut.flush_pg.value, dut.flush_vpn.value, dut.fill.value = flush, pg, fv, fill
        dut.fill_vpn.value, dut.fill_level.value, dut.fill_ppn.value = new[:3]
        for x, v in zip(bits, new[3]):
            getattr(dut, f"fill_{x}").value = v
        if flush:
            tlb = [e if e and pg and not same_page(e[0], fv, e[1]) else None for e in tlb]
        elif fill:
            for i, e in enumerate(tlb):
                if e and same_page(e[0], new[0], max(e[1], new[1])):
                    if i != nxt:
                        seen[f"level {new[1]} replaces level {e[1]}"] += 1
                    tlb[i] = None
            tlb[nxt] = new
            nxt = (nxt + 1) % N
        await FallingEdge(dut.clk)
        dut.flush.value, dut.fill.value = 0, 0
    dut._log.info(f"{dict(seen)}")
    want = [f"level {a} replaces level {b}" for a in range(3) for b in range(3)] + [f"hit, level {a}" for a in range(3)]
    assert all(seen[k] > 50 for k in want), seen
