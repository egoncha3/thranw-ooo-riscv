"""Unit test: rv64_tlb against a model of its eight places: pages of all sizes, both kinds of flush at any moment."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer


def covers(e, vpn):
    return e is not None and e[0] >> 9 * e[1] == vpn >> 9 * e[1]


@cocotb.test()
async def tlb_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(5), Counter()
    fills = "fill_r fill_w fill_x fill_u fill_d fill_nc".split()
    for s in ["rst_n", "flush", "flush_pg", "flush_vpn", "vpn", "fill", "fill_vpn", "fill_level", "fill_ppn", *fills]:
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    places, turn = [None] * 8, 0                  # (page, level, PPN, r w x u d nc)

    def page():                                   # few values in each field: neighbours in one field, not in the others
        return rng.choice([0, 1, 511]) << 18 | rng.choice([0, 1, 300]) << 9 | rng.choice([0, 1, 7, 511])

    for cycle in range(30000):
        vpn = page()
        dut.vpn.value = vpn
        await Timer(1, unit="ns")
        e = next((e for e in places if covers(e, vpn)), None)
        assert int(dut.hit.value) == (e is not None), f"cycle {cycle}: page {vpn:#x}, there: {e}"
        if e:
            low = (1 << 9 * e[1]) - 1
            got = (int(dut.ppn.value), *(int(getattr(dut, s).value) for s in "r w x u d nc".split()))
            assert got == (e[2] & ~low | vpn & low, *e[3]), f"cycle {cycle}: {got}, there: {e}"
            seen[f"hit, level {e[1]}"] += 1
        # ---- the edge
        flush, one, gone = rng.random() < 0.1, rng.random() < 0.85, page()
        dut.flush.value, dut.flush_pg.value, dut.flush_vpn.value = flush, one, gone
        new, level = page(), rng.choice([0, 0, 1, 2])
        # (as a walk does: only for a page that isn't there. A big page beside its small ones would hit twice)
        size = 9 * level
        clash = any(o and (covers(o, new) or o[0] >> size == new >> size) for o in places)
        fill = not clash and rng.random() < 0.6
        perm = tuple(rng.randrange(2) for _ in fills)
        dut.fill.value, dut.fill_vpn.value, dut.fill_level.value = fill, new, level
        ppn = rng.randrange(1 << 20) >> size << size
        dut.fill_ppn.value = ppn
        for s, v in zip(fills, perm):
            getattr(dut, s).value = v
        if flush:
            seen["fill beside a flush"] += fill
            for k, o in enumerate(places):
                if o and (not one or covers(o, gone)):
                    seen["everything dropped" if not one else f"dropped, level {o[1]}"] += 1
                    places[k] = None
                elif o:
                    seen["stays"] += 1
        elif fill:
            places[turn], turn = (new, level, ppn, perm), (turn + 1) % 8
        await FallingEdge(dut.clk)
    dut._log.info(f"{dict(seen)}")
    for k in ("hit, level 0", "hit, level 1", "hit, level 2", "dropped, level 0", "dropped, level 1", "dropped, level 2", "stays",
              "everything dropped", "fill beside a flush"):
        assert seen[k] > 50, (k, seen)
