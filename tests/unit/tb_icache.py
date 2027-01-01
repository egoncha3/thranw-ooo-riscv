"""Unit test: rv64_icache against a memory whose contents change with every FENCE.I, and a model of what is in
each way and which one tree pseudo-LRU gives up next. Few sets and more lines per set than ways; beats of
several refills mixed, at any pace."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly


class Tree:
    """Tree pseudo-LRU of one set: a node says which of its halves to replace in."""

    def __init__(self, ways):
        self.ways, self.node = ways, {}

    def use(self, way):
        lo, n = 0, self.ways
        while n > 1:
            n //= 2
            upper = way >= lo + n
            self.node[lo, n] = not upper
            lo += n * upper

    def victim(self):
        lo, n = 0, self.ways
        while n > 1:
            n //= 2
            lo += n * self.node.get((lo, n), False)
        return lo


def dword(line, beat, version):
    return (line * 0x9E3779B97F4A7C15 + beat * 0xC2B2AE3D27D4EB4F + version * 0x165667B19E3779F9) % (1 << 64)


@cocotb.test()
async def icache_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(1), Counter()
    ways, sets, fb, pages, mshrs = (int(getattr(dut, p).value) for p in ("WAYS", "SETS", "FB", "PAGES", "MSHRS"))
    for s in "rst_n vidx didx paddr pg_sel pg_cand fetch_req invalidate bus_sent bus_rvalid bus_rid bus_rbeat bus_rdata".split():
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    tree = [Tree(ways) for _ in range(sets)]
    late = []                                       # uses of the last cycle: (set, way)
    held = [[None] * ways for _ in range(sets)]     # the line in each way
    version, busy = 0, False
    flying = {}                                     # MSHR: [line, way, beats got, address sent]
    ppns = [0x80000 + p for p in (0, 1, 2, 5, 9, 17, 0x100, 0x203, 0x1000, 0x7001, 0x7F01, 0x10)]
    places = [0, 1, 2, 3, 40, 41, 126, 127]         # lines within the page
    want, waited, hot = None, 0, []
    for cycle in range(60000):
        if cycle % 500 == 0:                        # a spell with few lines, where hits decide what stays
            hot = [(rng.choice(ppns), rng.choice(places)) for _ in range(rng.choice([4, 12, 40]))]
            pace = rng.choice([0.2, 0.6, 1.0])
        if want is None or rng.random() < 0.05:     # (a redirect: this one isn't wanted any more)
            want, waited = (*rng.choice(hot), rng.randrange(0, 32, fb)), 0
        ppn, place, off = want
        invalidate = rng.random() < (0.002 if cycle % 3000 < 1500 else 0)
        ask = not busy and not invalidate and rng.random() < 0.9
        dut.vidx.value, dut.paddr.value = place << 5 | off, ppn << 12 | place << 5 | off
        dut.didx.value = sum(((place << 5 | off) >> 4) << 8 * w for w in range(ways))
        k = rng.randrange(pages)                    # the other candidates: other pages, or the same one
        cand = [ppn if e == k else rng.choice(ppns) for e in range(pages)]
        dut.pg_cand.value = sum(p << 20 * e for e, p in enumerate(cand))
        dut.pg_sel.value = 1 << k if ask or rng.random() < 0.5 else 0
        dut.fetch_req.value, dut.invalidate.value = ask, invalidate
        sent = [m for m, f in flying.items() if not f[3] and rng.random() < 0.7]
        dut.bus_sent.value = sum(1 << m for m in sent)
        ready = [m for m, f in flying.items() if f[3] and m not in sent]
        beat = rng.choice(ready) if ready and rng.random() < pace else None
        dut.bus_rvalid.value = beat is not None
        if beat is not None:
            f = flying[beat]
            dut.bus_rid.value, dut.bus_rbeat.value, dut.bus_rdata.value = beat, f[2], dword(f[0], f[2], version)
        else:
            dut.bus_rdata.value = rng.getrandbits(64)
        await ReadOnly()
        line = ppn << 7 | place
        s = place % sets
        assert bool(dut.inv_busy.value) == (busy or invalidate), f"cycle {cycle}"
        for m, f in flying.items():
            assert bool(int(dut.bus_req.value) >> m & 1) == (not f[3])
            assert (int(dut.bus_addr.value) >> 32 * m & 0xFFFFFFFF) == f[0] << 5
        hit = ask and bool(dut.hit.value)
        used = None
        if ask:
            here = held[s].index(line) if line in held[s] else None
            fl = next((f for f in flying.values() if f[0] == line), None)
            there = here is not None or (fl is not None and fl[2] * 8 >= off // fb * fb + fb)
            assert hit == there, f"cycle {cycle}: line {line:#x}: hit {hit}, but there: {there}"
            waited = 0 if hit else waited + 1
            assert waited < 400, f"cycle {cycle}: line {line:#x} never comes"
            if hit:
                blk = sum(dword(line, off // 8 + i, version) << 64 * i for i in range(fb // 8))
                assert int(dut.blk.value) == blk, f"cycle {cycle}: line {line:#x}: wrong data"
                short = sum(((blk >> 16 * i) & 3 != 3) << i for i in range(fb // 2))
                assert int(dut.blk_c.value) == short, f"cycle {cycle}: line {line:#x}: wrong lengths"
                used = here if here is not None else fl[1]
                seen["hit"] += 1
                seen["hit in a refill"] += here is None
                want = None
        start, pf_go = bool(dut.start.value), bool(dut.pf_go.value)
        assert not (start and pf_go) and not (start and not ask), f"cycle {cycle}"
        new = None
        if start or pf_go:
            ln = line if start else int(dut.pf_line.value)
            q = ln % sets
            assert ln not in held[q] and all(f[0] != ln for f in flying.values()), f"cycle {cycle}: {ln:#x} fetched twice"
            assert all(f[0] % sets != q for f in flying.values()), f"cycle {cycle}: two refills in a set"
            way = held[q].index(None) if None in held[q] else tree[q].victim()
            assert int((dut.vic if start else dut.pf_vic).value) == 1 << way, f"cycle {cycle}: way {way} should go"
            seen["replaced: way %d" % way] += None not in held[q]
            seen["prefetch"] += pf_go
            m = min(set(range(mshrs)) - set(flying))
            new = (m, [ln, way, 0, False])
        await FallingEdge(dut.clk)
        # ---- what the edge did
        for q, way in late:                         # (what was used counts a cycle later: rv64_plru)
            tree[q].use(way)
        late = []
        if busy and not invalidate and not flying:
            busy = False
            held = [[None] * ways for _ in range(sets)]
            seen["emptied"] += 1
        if beat is not None:
            f = flying[beat]
            q = f[0] % sets
            if f[2] == 0:
                held[q][f[1]] = None
                late.append((q, f[1]))
            f[2] += 1
            if f[2] == 4:
                held[q][f[1]] = f[0]
                del flying[beat]
        if used is not None:                        # (counts more than a refill in the same cycle)
            late.append((s, used))
        for m in sent:
            flying[m][3] = True
        if new:
            flying[new[0]] = new[1]
            seen["all refills in use"] += len(flying) == mshrs
        if invalidate:
            busy, version = True, version + 1
            seen["emptied during a refill"] += bool(flying)
    print(dict(seen))
    events = ["hit", "hit in a refill", "prefetch", "emptied", "emptied during a refill", "all refills in use"]
    low = {e: seen[e] for e in events + [f"replaced: way {w}" for w in range(ways)] if seen[e] < 20}
    assert not low, low
