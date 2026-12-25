"""Unit test: rv64_ptw with its second-level TLB and its remembered pointers, against a walk in software.

Page tables are edited all the time, with the SFENCE.VMA that software owes: one with the address after a leaf changed,
a full one after a pointer changed. Edits and flushes also come while a walk is under way: then the old and the new
result are both right, but only for that walk. An edit that only allows more may go without a flush."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

BASE = 0x8010_0000
X, R, W = 0, 1, 2                                 # ACC_X, ACC_R, ACC_W
S, U = 1, 0


def i(h):
    return int(h.value)


class Tables:
    """A root, 3 tables of 2 MiB pages, 6 tables of 4 KiB pages. Few places in each, so that walks repeat."""

    def __init__(self, rng):
        self.rng, self.mem = rng, {}
        self.root = BASE
        self.mid = [BASE + 4096 * (1 + k) for k in range(3)]
        self.low = [BASE + 4096 * (4 + k) for k in range(6)]
        self.i2, self.i1, self.i0 = [0, 3, 511], [0, 1, 200], [0, 1, 2, 63, 64, 128, 511]
        for a in self.i2:
            self.pointer(self.root, a, self.mid)
        for t in self.mid:
            for a in self.i1:
                self.pointer(t, a, self.low)
        for t in self.low:
            for a in self.i0:
                self.mem[t + 8 * a] = self.leaf(0)

    def pointer(self, table, index, to):
        r = self.rng.random()
        level = 1 if table in self.mid else 2
        self.mem[table + 8 * index] = (self.leaf(level) if r < 0.2 else self.rng.choice([0, 0x2000_0000_0000 << 10 | 1]) if r < 0.25
                                       else self.rng.choice(to) >> 12 << 10 | 1)

    def leaf(self, level):
        r = self.rng
        ppn = r.randrange(0x80000, 0xF0000) >> 9 * level << 9 * level
        flags = r.choice([0xCF, 0xCF, 0xCB, 0xDF, 0xDF, 0xD7, 0x4F, 0x5F, 0x8F, 0xC3, 0xC9])       # ... clean, not accessed, read-only
        if r.random() < 0.05:
            flags = r.choice([0, 0xC5, 0x21 | 0xCE])
        if level and r.random() < 0.05:
            ppn |= 1                                                                           # misaligned
        return r.choice([0, 0, 0, 0, 1 << 61]) | ppn << 10 | flags

    def vpn(self):
        r = self.rng
        return r.choice(self.i2) << 18 | r.choice(self.i1) << 9 | r.choice(self.i0)

    def walk(self, vpn, acc, priv, sum_, mxr):
        """(fault, level, PPN, permissions, not cached), as Sv39 says, and which PTEs were read."""
        table, read = self.root, []
        for level in (2, 1, 0):
            a = table + 8 * (vpn >> 9 * level & 511)
            read.append(a)
            pte = self.mem.get(a, 0)
            v, r, w, x, u, _, acc_bit, d = (pte >> k & 1 for k in range(8))
            mt, ppn = pte >> 61 & 3, pte >> 10 & (1 << 44) - 1
            if not v or (w and not r) or pte >> 63 or pte >> 54 & 127 or mt == 3 or (mt and not (r or x)):
                return (2,), read
            if not (r or x):
                if level == 0 or acc_bit or d or u:
                    return (2,), read
                if not 0x80000 <= ppn < 0xF0000:
                    return (1,), read
                table = ppn << 12
                continue
            ok = {X: x, R: r or (mxr and x), W: w and d}[acc] and acc_bit
            ok = ok and (u if priv == U else not u or (sum_ and acc != X))
            if not ok or ppn & (1 << 9 * level) - 1:
                return (2,), read
            return ((1,) if ppn >> 20 else (0, level, ppn, d << 4 | u << 3 | x << 2 | w << 1 | r, int(mt != 0))), read


@cocotb.test()
async def ptw_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(3), Counter()
    t = Tables(rng)
    for s in "rst_n start look flush flush_pg flush_vpn vpn acc priv sum mxr satp_ppn pbmte mem_ack mem_rvalid mem_rdata".split():
        getattr(dut, s).value = 0
    dut.satp_ppn.value, dut.pbmte.value = t.root >> 12, 1
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    flush = []                                    # what to do in the next cycles: "all" or a page

    def edit(vpn):
        """Changes a PTE on the way to that page. Which flush does it need?"""
        _, read = t.walk(vpn, R, S, 0, 0)
        a = read[-1] if rng.random() < 0.8 else rng.choice(read)
        table, index = a & ~4095, (a & 4095) // 8
        old = t.mem.get(a, 0)
        if table in t.low:
            if old & 0xCF in (0x4F, 0x8F) and rng.random() < .7:      # software sets D or A: allows more, no flush needed
                t.mem[a] = old | 0xC0
                return []
            t.mem[a] = t.leaf(0)
            seen["leaf edited"] += 1
            # other addresses may lead to the same table: each needs its flush
            users = {x for x in all_vpns if t.walk(x, R, S, 0, 0)[1][-1] == a}
            return sorted(users | {vpn})
        t.pointer(table, index, t.mid if table == t.root else t.low)
        seen["pointer edited"] += 1
        return ["all"]

    all_vpns = [a << 18 | b << 9 | c for a in t.i2 for b in t.i1 for c in t.i0]
    hot = [t.vpn() for _ in range(12)]
    for _ in range(15000):
        if rng.random() < 0.05:
            hot[rng.randrange(12)] = t.vpn()
        if rng.random() < 0.10:
            flush += edit(rng.choice(hot))
        while flush:
            what = flush.pop(0)
            dut.flush.value, dut.flush_pg.value, dut.flush_vpn.value = 1, what != "all", what if what != "all" else 0
            seen["flush: " + ("all" if what == "all" else "a page")] += 1
            await FallingEdge(dut.clk)
            dut.flush.value = 0
            if rng.random() < .5:
                await FallingEdge(dut.clk)
        vpn, acc, priv, sum_, mxr = rng.choice(hot), rng.choice([X, R, R, W]), rng.choice([S, S, U]), rng.random() < .5, rng.random() < .3
        look = rng.random() < 0.25
        want = {t.walk(vpn, acc, priv, sum_, mxr)[0]}
        full = len(t.walk(vpn, acc, priv, sum_, mxr)[1])
        dut.start.value, dut.look.value, dut.vpn.value = 1, look, vpn
        dut.acc.value, dut.priv.value, dut.sum.value, dut.mxr.value = acc, priv, sum_, mxr
        await FallingEdge(dut.clk)
        dut.start.value = 0
        dut.vpn.value = rng.randrange(1 << 27)
        reads, pending, ready, disturb = 0, None, 0, rng.random() < 0.1
        for cycle in range(200):
            dut.mem_ack.value = dut.mem_rvalid.value = dut.flush.value = 0
            if flush:                             # (what was edited during the walk, a little later)
                what = flush.pop(0)
                dut.flush.value, dut.flush_pg.value, dut.flush_vpn.value = 1, what != "all", what if what != "all" else 0
                seen["flush during a walk"] += 1
            elif disturb and rng.random() < 0.3:
                disturb = False
                flush += edit(rng.choice([vpn, rng.choice(hot)]))
                want.add(t.walk(vpn, acc, priv, sum_, mxr)[0])
                if t.walk(vpn, acc, priv, sum_, mxr)[0] != max(want) or len(want) > 1:
                    seen["changed during the walk"] += 1
                want.add("mixed")                 # (first half old, second half new: no telling)
            await Timer(1, unit="ns")
            if pending is not None and ready == 0:
                dut.mem_rvalid.value, dut.mem_rdata.value, pending = 1, t.mem.get(pending, 0), None
            elif pending is not None:
                ready -= 1
            elif i(dut.mem_req) and rng.random() < 0.7:
                assert not look, "`look` reads memory"
                dut.mem_ack.value = 1
                pending, ready, reads = i(dut.mem_addr), rng.randrange(3), reads + 1
            await ReadOnly()
            if i(dut.done) or (cycle and not i(dut.busy)):
                break
            await FallingEdge(dut.clk)
        else:
            raise AssertionError("the walk hangs")
        done = i(dut.done)
        assert done or look, "no result"
        if done:
            got = (i(dut.fault),) if i(dut.fault) else (0, i(dut.fill_level), i(dut.fill_ppn), i(dut.fill_d) << 4 | i(dut.fill_u) << 3 |
                                                        i(dut.fill_x) << 2 | i(dut.fill_w) << 1 | i(dut.fill_r), i(dut.fill_nc))
            assert i(dut.fault) or i(dut.fill_vpn) == vpn
            if "mixed" not in want:
                if got not in want and got[0] == 0 and acc != W and not got[3] & 16 and got[:3] + (got[3] | 16,) + got[4:] in want:
                    seen["D set without a flush: old entry"] += 1         # (the first store will walk)
                    want.add(got)
                assert got in want, f"page {vpn:#x}, access {acc}, privilege {priv}: {got}, want {want}, {reads} reads"
            assert not look or got[0] == 0, "`look` reports a fault"
        if not disturb and "mixed" not in want:
            seen["looks: hit" if done else "looks: miss"] += look
            seen["second-level hit"] += not look and reads == 0 and done and not i(dut.fault)
            seen["a pointer to a table of 4 KiB pages"] += full == 3 and reads == 1
            seen["a pointer to a table of 2 MiB pages"] += full - reads == 1 and reads > 0
            seen["whole walk"] += reads == full
            assert reads <= full
        await FallingEdge(dut.clk)
        dut.mem_ack.value = dut.mem_rvalid.value = 0
        if not flush and rng.random() < .3:
            await FallingEdge(dut.clk)
    dut._log.info(f"{dict(seen)}")
    for k in ("looks: hit", "looks: miss", "second-level hit", "a pointer to a table of 4 KiB pages", "a pointer to a table of 2 MiB pages",
              "whole walk", "flush: all", "flush: a page", "flush during a walk", "D set without a flush: old entry", "changed during the walk"):
        assert seen[k] > 10, (k, seen)
