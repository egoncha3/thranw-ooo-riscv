"""Unit test: rv64_itlb2 against a model that knows what is in each place, with fills, redirects and both kinds of
flush at any moment. What a flush of one page leaves must stay, and what it removes must be gone."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

N = 128


@cocotb.test()
async def itlb2_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(1), Counter()
    ins = "rst_n flush flush_pg flush_vpn stop miss vpn fill fill_vpn fill_level fill_ppn fill_perm".split()
    for s in ins:
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    # Few places, few tags, both halves of the address space
    places = rng.sample(range(N), 12)
    pages = [half << 26 | tag << 7 | p for half in (0, 1) for tag in (0, 1, 9) for p in places]
    tab = {}                                       # place: (vpn, level, ppn, perm)
    want, waited = None, 0
    for cycle in range(40000):
        if want is None and rng.random() < 0.7:
            want, waited = rng.choice(pages), 0
        flush = rng.random() < 0.04
        flush_pg = rng.random() < 0.9
        flush_vpn = rng.choice(pages) ^ (rng.randrange(8) << 7 if rng.random() < 0.3 else 0)
        stop = rng.random() < 0.04
        dut.flush.value, dut.flush_pg.value, dut.flush_vpn.value, dut.stop.value = flush, flush_pg, flush_vpn, stop
        dut.miss.value, dut.vpn.value = want is not None, want if want is not None else rng.choice(pages)
        dut.fill.value = 0
        await Timer(1, unit="ns")
        none, hit = int(dut.none.value), int(dut.hit.value)
        fill = None
        if none or (want is None and rng.random() < 0.1 and not hit):     # as the walker does: after `none`
            if rng.random() < (0.5 if none else 1):
                page = want if want is not None else rng.choice(pages)
                fill = (page, rng.choice([0, 0, 1, 2]), rng.randrange(1 << 20), rng.randrange(32))
                dut.fill.value = 1
                dut.fill_vpn.value, dut.fill_level.value, dut.fill_ppn.value, dut.fill_perm.value = fill
        await ReadOnly()
        e = tab.get(want % N) if want is not None else None
        there = e is not None and e[0] == want
        if want is not None:
            assert not (hit and none)
            if hit:
                assert there, f"cycle {cycle}: found {want:#x}, which isn't there"
                got = tuple(int(getattr(dut, s).value) for s in ("h_vpn", "h_level", "h_ppn", "h_perm"))
                assert got == e, f"cycle {cycle}: {got}, not {e}"
                seen["found"] += 1
                seen["superpage found"] += e[1] != 0
            elif none:
                assert not there, f"cycle {cycle}: {want:#x} is there, but wasn't found"
                seen["not there"] += 1
            waited = 0 if hit or none or stop or flush else waited + 1
            assert waited < 6, f"cycle {cycle}: no answer"
        # ---- the edge
        if flush:
            seen["flush while looking"] += want is not None and not none
            if not flush_pg:
                tab.clear()
                seen["full flush"] += 1
            else:
                for p, x in list(tab.items()):
                    if p == flush_vpn % N or (x[1] and x[0] >> 26 == flush_vpn >> 26):
                        del tab[p]
                        seen["superpage dropped" if x[1] else "page dropped"] += 1
                    else:
                        seen["superpage stays" if x[1] else "page stays"] += 1
        elif fill:
            tab[fill[0] % N] = fill
        if want is not None and (hit or stop or (none and fill)):
            want = None
        await FallingEdge(dut.clk)
        if none and not stop and want is None:     # fetch goes elsewhere after the walk
            dut.stop.value, dut.fill.value, dut.flush.value, dut.miss.value = 1, 0, 0, 0
            await FallingEdge(dut.clk)
    dut._log.info(f"{dict(seen)}")
    assert all(seen[k] > 100 for k in ("found", "superpage found", "not there", "flush while looking", "full flush", "page dropped",
                                       "superpage dropped", "page stays", "superpage stays")), seen
