"""Unit test: two real D$s (rv64_dcache, COH = 1) behind rv64_hub, against a model that knows every value each doubleword ever had.

This file plays two load/store units: a queue of committed stores (written in order, refills for those behind, lines written whole),
loads in any order, prefetched loads, and one special access at a time: atomics (also past older stores, also announced and
dropped), LR/SC, CBOs, FENCE.I, uncached accesses; and two I$s. A store counts when the D$ takes it, a load when it gets its data:
it must see the latest value. I$ refills and uncached reads behind a CBO may see that or something younger than the request.

In each second cycle: one writer or many readers, the hub knows every line, each line is only once in a D$. Nothing may wait too long."""

import os
import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer
from tb_hub import Memory, pack

L2 = os.environ.get("HUB_L2", "") == "1"
OLD = 0x0000_0013_0000_0013 if L2 else 0
SETS, WAYS, M64 = 128, 4, (1 << 64) - 1
CYCLES = int(os.environ.get("CYCLES", "52000"))
PATIENCE = int(os.environ.get("PATIENCE", "4000"))
TRACE = int(os.environ.get("TRACE", "0"), 0)
AMO = {"add": 0, "swap": 1, "lr": 2, "sc": 3, "xor": 4, "or": 8, "and": 12, "min": 16, "max": 20, "minu": 24, "maxu": 28}

# Mixtures: cycles, lines, sets, then for each core what it does: (loads, stores, lines written whole, later stores' refills) per
# cycle, and its special accesses
CALM, BUSY = (.3, .25, .05, 1), (.6, .5, .1, 1)
ALL = ["add", "swap", "max", "minu", "loop", "loop", "lr", "sc", "clean", "flush", "inval", "inval", "fence.i", "nc read", "nc read", "nc write", "nc write", "clean+read", "clean+read"]
MODES = {
    "mixed": (2500, 9, 2, (CALM, ALL), (CALM, ALL)), "busy": (1500, 7, 2, (BUSY, ["add", "loop"]), (BUSY, ["swap", "loop"])),
    "one line": (1500, 1, 1, (CALM, ALL), (CALM, ALL)), "two lines": (2500, 2, 2, ((0, .7, .2, 1), ["add"]), ((0, .7, .2, 1), ["add"])),
    "loads": (1000, 5, 1, ((1, .05, 0, 1), []), ((.2, .5, 0, 1), [])), "loops": (2500, 1, 1, ((.1, 0, 0, 1), ["loop"]), ((.1, .1, 0, 1), ["loop"])),
    "whole lines": (2500, 3, 2, ((.1, .05, .4, 1), ["add", "xor"]), ((.1, .05, .4, 1), ["add", "xor"])),
    "replace": (1500, 12, 1, (BUSY, ["loop", "add"]), (CALM, ["loop"])), "cbo": (2000, 2, 1, ((.1, .3, 0, 1), ["clean", "flush"]), ((.2, .2, 0, 1), [])),
    "reservations": (2500, 2, 1, ((.1, .15, 0, 1), ["lr", "sc"]), ((.1, .2, 0, 1), [])), "lr again": (2000, 1, 1, ((0, 0, 0, 1), ["lr"]), ((0, .2, 0, 1), [])),
    "crowded": (4000, 7, 1, ((1, .05, .2, 1), []), ((1, 0, .1, 1), [])), "late sc": (4000, 7, 1, ((.5, .02, 0, 1), ["late loop"]), ((.5, .1, 0, 1), ["late loop"])),
    "slow writes": (6000, 20, 4, ((.1, .8, 0, 1), []), ((.1, .8, 0, 1), [])),
    "uncached": (2500, 3, 1, ((.1, .4, 0, 1), ["nc write", "nc read"]), ((.1, .4, 0, 1), ["nc write"])),
    "slow cbo": (5000, 24, 3, ((.1, .3, 0, 1), ["flush", "clean"]), ((.1, .5, 0, 1), ["flush"])),
    "duel": (4000, 4, 1, ((1, .5, 0, 1), ["add", "swap"]), ((1, .5, 0, 1), ["add", "swap"])),
    "code": (1000, 5, 2, ((.2, .4, .1, 1), ["fence.i", "code"]), ((.2, .4, .1, 1), ["code"])),
}


class World:
    def __init__(self, rng, seen):
        self.rng, self.seen, self.now, self.mode = rng, seen, 0, ""
        self.was, self.last = [[], []], [None, None]
        self.hist, self.mem = {}, {}                      # (line, doubleword) -> values so far

    def h(self, line, dw):
        return self.hist.setdefault((line, dw), [OLD])

    def tell(self, line, *what):
        if TRACE and line == TRACE:
            print(f"T {self.now}", *what, flush=True)

    def write(self, core, line, dw, value, what):
        self.tell(line, f"core {core} {what} .{dw} = {value:#x}")
        self.h(line, dw).append(value)
        other = self.lsu[1 - core]
        if other.resv and other.resv[0] == line:
            other.resv[2] = False

    def check(self, core, what, line, dw, value):
        want = self.h(line, dw)
        assert value == want[-1], (f"core {core}: {what} of line {line:#x}.{dw} reads {value:#x}, the latest is {want[-1]:#x}"
                                   + (" (an old value)" if value in want else ""))


def merge(old, new, be):
    m = sum(0xFF << 8 * b for b in range(8) if be >> b & 1)
    return old & ~m | new & m


def signed(v, bits=64):
    return v - (1 << bits) if v >> bits - 1 & 1 else v


class Lsu:
    def __init__(self, world, core):
        self.w, self.c, self.rng = world, core, world.rng
        self.sq, self.pf_n = [], 1
        self.loads, self.code = [], {}
        self.sp, self.soon, self.next = None, False, None
        self.hp = None
        self.ld = self.again = None
        self.stubborn = world.rng.choice([.5, 1, 1])
        self.resv = None                                  # [line, word, nobody else wrote since]

    # ---- what it does in this cycle
    def plan(self, does, hot, ro, nc):
        rng, (p_ld, p_st, p_line, _), kinds = self.rng, *does
        w = self.w
        busy = self.sp is not None
        self.soon = False
        if hot and self.next is None and kinds and not busy and rng.random() < .3:
            self.next = self.special(rng.choice(kinds), hot, ro, nc)
        wait = self.next is not None and not self.next["passes"]          # (it runs alone, after all stores)
        if hot and not wait and not busy and not (self.next and self.next["ready"]):      # (nothing younger commits past a special access)
            if len(self.sq) < 13 and rng.random() < p_line:
                line = rng.choice(hot)
                self.sq += [self.store(line, n, 0xFF) for n in range(4)]
            elif len(self.sq) < 16 and rng.random() < p_st:
                self.sq.append(self.store(rng.choice(hot), rng.randrange(4), rng.choice([0xFF, 0xFF, 0x0F, 0xF0, 1 << rng.randrange(8)])))
        if hot and (not busy or self.sp["sleep"] > w.now) and len(self.loads) < 6 and rng.random() < p_ld:
            line, dw = rng.choice(hot), rng.randrange(4)
            if not any(s["line"] == line and s["dw"] == dw for s in self.sq):
                self.loads.append({"line": line, "dw": dw, "mshr": None, "at": w.now})
        if hot and self.hp is None and rng.random() < .03:
            self.hp = rng.choice(hot)
        if "code" in kinds and hot and rng.random() < .05 and len(self.code) < 4:
            self.fetch(rng.choice(hot))
        for q in list(self.loads):                        # wrong path
            if rng.random() < .002:
                self.loads.remove(q)
                w.seen["load squashed"] += 1
        # a load looks up; none beside a special access, nor one whose bytes wait in the store queue
        self.ld = None
        free = [q for q in self.loads if q["mshr"] is None and not any((s["line"], s["dw"]) == (q["line"], q["dw"]) for s in self.sq)]
        asleep = busy and self.sp["sleep"] > w.now + 1    # (between LR and SC)
        if free and (not busy or asleep) and not (self.next and self.next["ready"]) and rng.random() < .8:
            self.ld = rng.choice(free)
            self.miss_ok = rng.random() < .9
        if self.again in free and (not busy or asleep):   # often as in the cores: the same one in each cycle, until it gets something
            self.ld, self.miss_ok = self.again, True
        self.again = self.ld if rng.random() < self.stubborn else None
        # a special access starts
        n = self.next
        if n and not busy:
            if n["passes"]:
                ok = not any((s["line"], s["dw"]) == (n["line"], n["dw"]) for s in self.sq)
            else:
                ok = not self.sq
            if ok and not n["ready"]:
                n["ready"] = True                         # (from now on no load looks up)
            elif ok and n["soon"]:
                self.soon = True
            elif ok:
                self.begin()

    def begin(self):
        self.sp, self.next = self.next, None
        self.sp["at"] = self.w.now

    def store(self, line, dw, be):
        return {"line": line, "dw": dw, "be": be, "data": self.rng.getrandbits(64), "at": self.w.now, "late": self.rng.choice([0, 0, 2, 6])}

    def special(self, kind, hot, ro, nc):
        rng = self.rng
        line, dw = rng.choice(hot), rng.randrange(4)
        if kind == "inval":
            line = ro
        if kind.startswith("nc"):
            line = nc + self.c
        if kind == "sc" and self.resv and rng.random() < .9:
            line, dw = self.resv[0], self.resv[1] // 2
        late, kind = kind == "late loop", kind.replace("late ", "")
        atomic = kind in AMO or kind == "loop"
        return {"kind": kind, "line": line, "dw": dw, "d": rng.random() < .6, "hi": rng.randrange(2), "data": rng.getrandbits(64), "ready": False,
                "soon": atomic and rng.random() < .7, "passes": kind in AMO and rng.random() < .5, "ph": 0, "at": self.w.now, "sleep": 0, "late": late}

    def fetch(self, line):
        free = [k for k in range(4) if k not in self.code]
        if free:
            self.code[free[0]] = {"line": line, "sent": False, "data": [], "from": [len(self.w.h(line, n)) - 1 for n in range(4)], "at": self.w.now}

    # ---- the signals of the special access
    def sp_signals(self):
        p = self.sp
        z = dict(req=0, flush=0, cbo=0, amo=0, we=0, addr=0, wdata=0, be=0, amo_op=0, amo_d=0)
        if p is None and self.soon:                       # announced: the address comes with it only as a guess
            p = self.next
            return {**z, "addr": self.rng.getrandbits(32) | 1 << 31, "amo_op": self.op(p)}
        if p is None or p["sleep"] > self.w.now:
            return z
        k, word = p["kind"], 2 * p["dw"] + p["hi"]
        z.update(req=1, addr=p["line"] << 5 | (p["dw"] << 3 if p["d"] else word << 2))
        if k in AMO or k == "loop":
            z.update(amo=1, we=1, amo_op=self.op(p), amo_d=p["d"], be=0xFF if p["d"] else 0xF0 if p["hi"] else 0x0F,
                     wdata=p["data"] if p["d"] else (p["data"] & 0xFFFF_FFFF) * 0x1_0000_0001)
        elif k == "fence.i":
            z["flush"] = 1
        elif k in ("clean", "flush", "inval") or k == "clean+read" and not p["ph"]:
            z["cbo"] = {"flush": 3, "inval": 1}.get(k, 2)
        else:                                             # uncached
            z.update(addr=p["line"] << 5 | p["dw"] << 3, we=k == "nc write", be=0xFF, wdata=p["data"])
        return z

    def op(self, p):
        return AMO[("lr", "sc")[p["ph"]] if p["kind"] == "loop" else p["kind"]]

    def sp_done(self, rdata, wrote, new):
        p, w = self.sp, self.w
        k, line, dw = p["kind"], p["line"], p["dw"]
        name = ("lr", "sc")[p["ph"]] if k == "loop" else k
        w.seen[name] += 1
        w.tell(line, f"core {self.c} {name} done")
        bits, sh = (64, 0) if p["d"] else (32, 32 * p["hi"])
        word = 2 * dw + (0 if p["d"] else p["hi"])
        again = False
        if name in AMO:
            old = w.h(line, dw)[-1]
            if name == "sc":
                failed = rdata >> sh & 1
                v, self.resv = self.resv, None
                if not failed:
                    assert v and v[:2] == [line, word], f"core {self.c}: SC succeeds without an LR"
                    assert v[2], f"core {self.c}: SC succeeds, but the other core has written line {line:#x}"
                assert wrote == (not failed)
                if wrote:
                    want = p["data"] if p["d"] else merge(old, (p["data"] & 0xFFFF_FFFF) * 0x1_0000_0001, 0xF0 if p["hi"] else 0x0F)
                    assert new == want, f"SC wrote {new:#x}, not {want:#x}"
                    w.write(self.c, line, dw, new, "sc")
                w.seen[("loop: " if k == "loop" else "") + ("SC fails" if failed else "SC succeeds")] += 1
                p["tries"] = p.get("tries", 0) + 1
                again = k == "loop" and failed and not (p["late"] and p["tries"] == 3)      # (so late after LR it needn't ever succeed)
                p["ph"] = 0
            else:
                w.check(self.c, name, line, dw, rdata)
                if name == "lr":
                    self.resv = [line, word, True]
                    assert not wrote
                    if k == "loop":
                        again, p["ph"] = True, 1
                        p["sleep"] = w.now + self.rng.choice([150, 250, 400] if p["late"] else [1, 3, 10, 30])
                else:
                    a, b = old >> sh & (1 << bits) - 1, p["data"] & (1 << bits) - 1
                    sa, sb = signed(a, bits), signed(b, bits)
                    r = {"add": a + b, "swap": b, "xor": a ^ b, "or": a | b, "and": a & b, "min": a if sa < sb else b, "max": b if sa < sb else a,
                         "minu": min(a, b), "maxu": max(a, b)}[name] & (1 << bits) - 1
                    want = old & ~((1 << bits) - 1 << sh) | r << sh
                    assert wrote and new == want, f"{name} wrote {new:#x}, not {want:#x}"
                    w.write(self.c, line, dw, new, name)
        elif k == "nc write":
            w.write(self.c, line, dw, p["data"], "uncached store")
        elif k == "nc read":
            w.check(self.c, "an uncached load", line, dw, rdata)
        elif k == "clean+read":
            if p["ph"]:
                h = w.h(line, dw)
                assert rdata in h[p["from"]:], f"core {self.c}: after CBO.CLEAN the memory has {rdata:#x} in line {line:#x}.{dw}, not {h[p['from']:]}"
            else:
                again, p["ph"], p["from"] = True, 1, len(w.h(line, dw)) - 1
        if not again:
            self.sp = None

    # ---- the edge
    def edge(self, g, i_sent, i_beat, r_data):
        w = self.w
        q = self.ld
        if q:                                             # loads before stores: they saw the array before this edge
            if g["ld_hit"]:
                w.check(self.c, "a load", q["line"], q["dw"], g["ld_data"])
                self.loads.remove(q)
                w.seen["load hits"] += 1
            elif g["ld_wait"]:
                q["mshr"] = g["ld_mshr"]
            else:
                w.seen["load looks up again"] += 1
        if g["fill_valid"]:
            for q in list(self.loads):
                if q["mshr"] == g["fill_mshr"] and q["dw"] == g["fill_beat"] and not (q is self.ld and g["ld_hit"]):
                    w.check(self.c, "a waiting load", q["line"], q["dw"], g["fill_data"])
                    self.loads.remove(q)
                    w.seen["load waits for its refill"] += 1
        if g["st_ack"]:
            s = self.sq.pop(0)
            w.write(self.c, s["line"], s["dw"], merge(w.h(s["line"], s["dw"])[-1], s["data"], s["be"]), "store")
            w.seen["store"] += 1
            self.pf_n = max(1, self.pf_n - 1)
            if self.sq:
                self.sq[0]["at"] = w.now
        if g["pf_done"]:
            self.pf_n += 1
        if g["hp_done"]:
            self.hp = None
        for k in range(4):
            if i_sent >> k & 1:
                self.code[k]["sent"] = True
        if i_beat is not None:
            m = self.code[i_beat[0]]
            n = len(m["data"])
            assert n == i_beat[1]
            h = w.h(m["line"], n)
            assert r_data in h[m["from"][n]:], f"core {self.c}: old code in line {m['line']:#x}.{n}: {r_data:#x}, not one of {h[m['from'][n]:]}"
            m["data"].append(r_data)
            if n == 3:
                del self.code[i_beat[0]]
                w.seen["code"] += 1
        if g["sp_done"]:
            assert self.sp, "sp_done without a request"
            self.sp_done(g["sp_rdata"], bool(g["sp_wrote"]), g["sp_new"])
        if self.soon:
            self.soon = False
            if self.rng.random() < .1:
                self.next = None                          # announced, but it doesn't come
                w.seen["announced and dropped"] += 1
            else:
                self.begin()
        for what, at in [*(("load", q["at"]) for q in self.loads if q["mshr"] is not None), *(("store", s["at"]) for s in self.sq[:1]),
                         *((self.sp["kind"], self.sp["at"]) for _ in range(self.sp is not None)), *(("code", m["at"]) for m in self.code.values())]:
            w.seen["longest wait"] = max(w.seen["longest wait"], w.now - at)
            assert w.now - at < PATIENCE, f"core {self.c}: a {what} waits for ever. Mode {w.mode}, head {self.sq[:1]}, special {self.sp}, next {self.next}"


def i(h):
    return int(h.value)


@cocotb.test()
async def dcache2_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng, seen = random.Random(int(os.environ.get("SEED", "1"))), Counter()
    w = World(rng, seen)
    w.lsu = u = [Lsu(w, 0), Lsu(w, 1)]
    mem = Memory(w)
    width = {"ld_req": 1, "ld_miss_ok": 1, "ld_addr": 32, "st_req": 1, "st_full": 1, "st_soon": 1, "st_addr": 32, "st_data": 64, "st_be": 8, "pf_req": 1, "pf_full": 1,
             "pf_addr": 32, "hp_req": 1, "hp_line": 27, "sp_req": 1, "sp_flush": 1, "sp_cbo": 2, "sp_amo": 1, "sp_we": 1, "sp_addr": 32, "sp_wdata": 64,
             "sp_be": 8, "sp_amo_op": 5, "sp_amo_d": 1, "sp_soon": 1, "i_req": 4, "i_addr": 128}
    outs = {"ld_hit": 1, "ld_wait": 1, "ld_mshr": 2, "ld_data": 64, "st_ack": 1, "pf_done": 1, "hp_done": 1, "sp_done": 1, "sp_wrote": 1, "sp_rdata": 64, "sp_new": 64,
            "fill_valid": 1, "fill_mshr": 2, "fill_beat": 2, "fill_data": 64, "i_sent": 4, "i_rvalid": 1, "i_rid": 2, "i_rbeat": 2, "r_data": 64}
    for s in [*width, "rst_n", *"m_arready m_awready m_wready m_rvalid m_rlast m_bvalid m_rid m_rdata".split()]:
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    dc = [dut.g_core[c].u_dc for c in (0, 1)]
    ways = [[d.g_way[k] for k in range(WAYS)] for d in dc]
    copies = [[dut.u_hub.g_copy[c].g_way[y].mem for y in range(WAYS)] for c in (0, 1)]
    coh = [d.g_coh for d in dc]
    fresh, held, was_head = [None, None], [0, 0], [None, None]
    victim, w_push, w_aw = [{}, {}], [0, 0], [0, 0]       # (write-backs so far, by their order)
    half, full = [0, 0], [False, False]
    lost, where = [{}, {}], [{}, {}, None]
    base = 0x8000_0000 >> 5
    nc, ro = base + 0x8000, base + 0x4000
    todo, until, hot, does, calm, b_on, sets = [], 0, [], None, 0, False, []
    while w.now < CYCLES or any(x.sq or x.loads or x.sp or x.next or x.code for x in u):
        w.now += 1
        if w.now >= until and w.now < CYCLES:
            todo = todo or rng.sample(list(MODES), len(MODES))
            w.mode = os.environ.get("MODE") or todo.pop()
            cycles, n, ns, *does = MODES[w.mode]
            until, sets = w.now + cycles, rng.sample(range(SETS), ns)
            hot = [base + sets[k % ns] + SETS * k for k in range(n)]
            calm = rng.choice([0, 0, .5, .9])
        if w.now >= CYCLES:
            hot = []
        for x in u:
            x.plan(does[x.c], hot, ro + (sets[0] if sets else 0), nc)
        # ---- drive
        v = {n: [] for n in width}
        for x in u:
            sp, sq, q = x.sp_signals(), x.sq, x.ld
            v["ld_req"].append(q is not None)
            v["ld_miss_ok"].append(q is not None and x.miss_ok)
            v["ld_addr"].append(q["line"] << 5 | q["dw"] << 3 if q else 0)
            h = sq[0] if sq else None
            v["st_req"].append(h is not None)
            v["st_addr"].append(h["line"] << 5 | h["dw"] << 3 if h else 0)
            v["st_data"].append(h["data"] if h else 0)
            v["st_be"].append(h["be"] if h else 0)
            whole = len(sq) > 3 and all(s["line"] == h["line"] and s["dw"] == n and s["be"] == 0xFF for n, s in enumerate(sq[:4]))
            late = whole and h["late"] > 0                # (as if the last of them hadn't committed yet)
            if late:
                h["late"] -= 1
            v["st_full"].append(whole and not late)
            v["st_soon"].append(late)
            # (of a line that is written whole only the first store asks)
            group = lambda n: len(sq) > n + 3 and all(s["line"] == sq[n]["line"] and s["dw"] == k and s["be"] == 0xFF for k, s in enumerate(sq[n:n + 4]))  # noqa: E731,B023
            while x.pf_n < len(sq) and any(group(x.pf_n - k) for k in (1, 2, 3) if x.pf_n >= k):
                x.pf_n += 1
            p = sq[x.pf_n] if x.pf_n < len(sq) else None
            v["pf_full"].append(p is not None and group(x.pf_n))
            v["pf_req"].append(p is not None)
            v["pf_addr"].append(p["line"] << 5 | p["dw"] << 3 if p else 0)
            v["hp_req"].append(x.hp is not None)
            v["hp_line"].append(x.hp or 0)
            for n in ("req", "flush", "cbo", "amo", "we", "addr", "wdata", "be", "amo_op", "amo_d"):
                v["sp_" + n].append(int(sp[n]))
            v["sp_soon"].append(x.soon)
            v["i_req"].append(pack([k in x.code and not x.code[k]["sent"] for k in range(4)], 1))
            v["i_addr"].append(pack([x.code[k]["line"] << 5 if k in x.code else 0 for k in range(4)], 32))
        for n, b in width.items():
            getattr(dut, n).value = pack(v[n], b)
        r, ar_ready, aw_ready, w_ready = None, 0, 0, 0
        if not L2:
            mem.offer()
            r = mem.r
            dut.m_rvalid.value = r is not None
            if r:
                dut.m_rid.value, dut.m_rdata.value, dut.m_rlast.value = r["id"], r["data"][r["dw"] + r["beat"]], r["beat"] == r["len"] - 1
            ar_ready, aw_ready, w_ready = (rng.random() >= calm for _ in range(3))
            dut.m_arready.value, dut.m_awready.value, dut.m_wready.value = ar_ready, aw_ready, w_ready
            b_on = bool(mem.writes) and mem.writes[0]["w"] == mem.writes[0]["len"] and (b_on or rng.random() < (.01 if w.mode.startswith("slow") else .3))
            dut.m_bvalid.value = b_on
        await Timer(1, unit="ns")
        await ReadOnly()
        o = {n: i(getattr(dut, n)) for n in outs}
        new = wr = wb = None
        if not L2:
            g = {n: i(getattr(dut, n)) for n in ("m_arvalid", "m_awvalid", "m_wvalid", "m_arkill")}
            if g["m_arkill"]:
                seen["read called back"] += 1
                mem.reads.remove(mem.last)
            if g["m_arvalid"] and ar_ready:
                a = i(dut.m_araddr)
                new = {"line": a >> 5, "dw": a >> 3 & 3, "len": i(dut.m_arlen) + 1, "id": i(dut.m_arid), "beat": 0, "data": None}
            wr = (i(dut.m_awaddr), i(dut.m_awlen)) if g["m_awvalid"] and aw_ready else None
            wb = (i(dut.m_wdata), i(dut.m_wstrb)) if g["m_wvalid"] and w_ready else None
        if TRACE:
            for c in (0, 1):
                x = {n: i(getattr(dc[c], n)) for n in "go go_line go0 go_dirty fill_last f_line pb_act pr_line pr_take wb_push wb_new state pb_turn cbo_go".split()}
                y = {n: i(getattr(coh[c], n)) for n in "need stays o_line pr_v".split()}
                st = [(k, i(y2.dirty) >> TRACE % SETS & 1, i(y2.g_excl.excl) >> TRACE % SETS & 1) for k, y2 in enumerate(ways[c]) if i(y2.valid) >> TRACE % SETS & 1 and i(y2.tag[TRACE % SETS]) == TRACE // SETS]
                if st != w.was[c]:
                    w.tell(TRACE, f"core {c}: (way, dirty, exclusive) {w.was[c]} -> {st}; set's miss before: {w.last[c]}")
                    w.was[c] = st
                w.last[c] = (hex(x["go_line"]), x["go_dirty"], i(dc[c].go_way), i(dc[c].p1_h), i(dc[c].p1_vw), i(dc[c].p1_prot), i(dc[c].go1)) if x["go"] and x["go_line"] % SETS == TRACE % SETS else None
                for on, line, what in ((x["go"], x["go_line"], f"miss ({'load' if x['go0'] else 'port 1'}, state {x['state']})"), (x["fill_last"], x["f_line"], "refilled"),
                                       (x["pb_act"], x["pr_line"], f"probe works, take {x['pr_take']}"), (x["wb_push"], x["wb_new"], "write-back"),
                                       (i(dut.s_ownvalid) >> c & 1, y["o_line"], "owned"), (i(dut.p_valid) >> c & 1 and not y["pr_v"], i(dut.p_line) >> 27 * c & (1 << 27) - 1, "probe comes"),
                                       (i(dut.a_valid) >> c & 1, TRACE, f"answers a probe, kept {i(dut.a_kept) >> c & 1}"), (x["cbo_go"], i(dut.sp_addr) >> 32 * c + 5 & (1 << 27) - 1, "CBO")):
                    if on:
                        w.tell(line, f"core {c}", what)
        # ---- what the D$s do
        for c in (0, 1):
            d = {n: i(getattr(coh[c], n)) for n in ("pr_v", "stays", "need", "keep_hit", "own_hit", "lr_hit", "sp_hit", "pr_force", "amo_wait")}
            e = {n: i(getattr(dc[c], n)) for n in ("pb_turn", "pb_act", "pb_push", "pr_take", "own_busy", "lr_wait", "m_hold", "state", "wb_full")}
            if e["pb_turn"] and d["need"]:
                for n, what in (("keep_hit", "first use"), ("own_hit", "line half written"), ("lr_hit", "after LR"), ("sp_hit", "atomic or CBO at work")):
                    seen["probe waits: " + what] += d[n]
                seen["probe waits: write-back queue full"] += not d["stays"] and e["wb_full"]
            if e["pb_act"]:
                seen[f"probe {'takes' if e['pr_take'] else 'shares'} a {'dirty' if e['pb_push'] else 'clean'} line"] += 1
                seen["probe takes a load's cycle"] += d["pr_force"]
            # a line for the store at the head, an atomic or a CBO: used before a probe takes it, or 16 cycles have passed
            f, line, x = {n: i(getattr(dc[c], n)) for n in ("fill_last", "f_line", "cbo_go", "p1_h", "p1_x", "go", "go_line", "look_hit", "own_busy")}, i(dc[c].pr_line), u[c]
            head = x.sq[0]["line"] if x.sq and e["state"] == 0 else x.sp["line"] if x.sp and e["state"] in (8, 12) else None
            if e["pb_act"] and fresh[c] and fresh[c][0] == line:
                assert w.now - fresh[c][1] > 12, f"core {c}: a probe gets line {line:#x} before its first use"
            if f["fill_last"]:
                fresh[c] = (head, w.now) if f["f_line"] == head and i(dut.s_rexcl) else fresh[c]
            if o["st_ack"] >> c & 1 or f["look_hit"] or f["cbo_go"] or f["go"]:
                fresh[c] = None
            held[c] = held[c] + 1 if i(coh[c].keep_v) else 0
            assert held[c] < 40 and (held[c] != 1 or i(coh[c].keep_line) in [s["line"] for s in x.sq[:1]] + [was_head[c]]), f"core {c}: protects line {i(coh[c].keep_line):#x}, which nobody is waiting for"
            was_head[c] = head
            if f["cbo_go"] and x.sp["kind"] in ("flush", "inval"):
                assert f["p1_h"] & f["p1_x"], f"core {c}: CBO.{x.sp['kind'].upper()}, but the line isn't exclusive"
            if e["pb_push"] or f["cbo_go"]:
                assert not e["wb_full"], f"core {c}: writes back into a full queue"
            assert not (full[c] and f["go"] and i(dc[c].go_dirty)), f"core {c}: a miss takes the write-back place that a probe waits for"
            full[c] = (e["pb_turn"] and d["need"] and not d["stays"] and e["wb_full"] and i(dc[c].p1_h) & i(dc[c].p1_d) != 0) if e["pb_turn"] else full[c]
            if i(coh[c].ah_v):
                seen["line owned ahead"] += 1
                owned = i(coh[c].ah_line)
                assert owned not in where[1 - c] or w.now % 2, f"core {c} owns line {owned:#x}, which the other D$ holds"
                seen["line owned ahead: given up for a probe"] += e["pb_turn"] and line == owned
                seen["line owned ahead: its way is taken"] += f["go"] and f["go_line"] != owned and f["go_line"] % SETS == owned % SETS and i(dc[c].go_way) == i(dc[c].ah_way)
            seen["line owned ahead: written"] += i(dc[c].ah_take)
            assert e["state"] not in (8, 12) or not i(coh[c].own_left), f"core {c}: an atomic or CBO starts beside a line that is half written"
            half[c] = half[c] + 1 if i(coh[c].own_left) else 0
            assert half[c] < 60, f"core {c}: a line stays half written"
            assert not (e["pb_turn"] and i(dc[c].pf_turn)), f"core {c}: port 1 is given to a probe and a refill at once"
            # a miss is sent after the address of its victim's write-back
            sent = i(dc[c].rd_sent)
            for k in range(4):
                assert not (sent >> k & 1 and victim[c].get(k, -1) >= w_aw[c]), f"core {c}: a miss is sent before its victim's write-back"
                if sent >> k & 1:
                    victim[c].pop(k, None)
            if f["go"] and i(dc[c].go_dirty):
                victim[c][i(dc[c].free_id)] = w_push[c]
            w_push[c] += i(dc[c].wb_push)
            w_aw[c] += i(dc[c].wr_aw)
            seen["LR or CBO lets a probe go first"] += e["lr_wait"] and e["state"] in (8, 12)
            seen["atomic waits for a line that is written whole"] += d["amo_wait"]
            seen["miss waits for its victim's address"] += bool(e["m_hold"])
        for c in (0, 1):
            if i(dut.lost_valid) >> c & 1:
                lost[c][i(dut.lost_line) >> 27 * c & (1 << 27) - 1] = w.now
        if w.now % 2 == 0:
            before, where = where, [{}, {}]
            vs = [[(i(y.valid), i(y.g_excl.excl), i(y.dirty)) for y in ways[c]] for c in (0, 1)]
            for c in (0, 1):
                for k in range(WAYS):
                    va, ex, di = vs[c][k]
                    for s in sets:
                        if va >> s & 1:
                            tag = i(ways[c][k].tag[s])
                            line = tag * SETS + s
                            assert line not in where[c], f"core {c}: line {line:#x} twice"
                            where[c][line] = ex >> s & 1
                            assert not (di >> s & 1 and not ex >> s & 1), f"core {c}: line {line:#x} dirty, but shared"
                            if w.now % 16 == 0:
                                assert any(m >> 21 and m & 0xFFFFF == tag and (m >> 20 & 1 or not ex >> s & 1) for m in (i(copies[c][j][s]) for j in range(WAYS))), \
                                    f"core {c} holds line {line:#x}, the hub doesn't know"
            if before[2] == sets:                         # lines that have left: the load queue must have heard of it
                for c in (0, 1):
                    for line in before[c].keys() - where[c].keys():
                        assert lost[c].get(line, -9) >= w.now - 2, f"core {c}: line {line:#x} has left, but `lost` didn't say so"
            where.append(sets)
            for line in where[0].keys() & where[1].keys():
                assert not (where[0][line] or where[1][line]), f"line {line:#x}: one D$ may write it while the other holds it"
        # ---- the edge: first all loads, then the stores
        for x in u:
            g = {n: o[n] >> b * x.c & (1 << b) - 1 for n, b in outs.items()}
            if TRACE == 1 and any(w.now - q["at"] > 1000 for q in x.sq[:1]):
                print("T state", x.c, {n: hex(i(getattr(dc[x.c], n))) for n in "state m_v m_sent wb_v p1_hw p1_h p1_vw p1_prot p1_ok p1_mm own_busy pb_turn idle resv_valid pr_line".split()}, {n: hex(i(getattr(coh[x.c], n))) for n in "own_ask own_left own_line keep_v lr_n pr_v stays need wb_open m_aw".split()}, x.sq[:3], flush=True)
                raise AssertionError("stuck")
            x.edge(g, g["i_sent"], (g["i_rid"], g["i_rbeat"]) if g["i_rvalid"] else None, g["r_data"])
        if not L2:
            if r:
                mem.done()
            mem.last = new
            if new:
                mem.reads.append(new)
                if rng.random() < .5:
                    mem.sample(new)
            if wr:
                mem.writes.append({"line": wr[0] >> 5, "dw": wr[0] >> 3 & 3, "len": wr[1] + 1, "data": [], "w": 0})
            if wb:
                q = next(q for q in mem.writes if q["w"] < q["len"])
                q["data"].append(wb[0])
                q["w"] += 1
            if b_on:
                q, b_on = mem.writes.pop(0), False
                w.tell(q["line"], "written to memory", [hex(x) for x in q["data"]])
                for n, x in enumerate(q["data"]):
                    w.mem[q["line"], q["dw"] + n] = x
        await FallingEdge(dut.clk)
    dut._log.info(f"SEEN {dict(sorted(seen.items()))}")
    few = {k: seen[k] for k in WANTED if not seen[k] and not (L2 and ("queue full" in k or "first use" in k))}
    assert os.environ.get("MODE") or not few, (few, dict(seen))


WANTED = ["load hits", "load waits for its refill", "load looks up again", "load squashed", "store", "code", "add", "lr", "sc", "clean", "flush", "inval", "fence.i",
          "nc read", "nc write", "clean+read", "SC succeeds", "SC fails", "loop: SC succeeds", "announced and dropped", "probe waits: first use", "probe waits: line half written",
          "probe waits: after LR", "line owned ahead: given up for a probe", "line owned ahead: written", "probe waits: write-back queue full", "probe takes a dirty line", "probe takes a clean line", "probe shares a dirty line", "probe shares a clean line",
          "probe takes a load's cycle", "LR or CBO lets a probe go first", "atomic waits for a line that is written whole", "miss waits for its victim's address"]
