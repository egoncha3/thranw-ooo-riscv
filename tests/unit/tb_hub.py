"""Unit test: rv64_hub between two models of a D$ and a memory that is as awkward as the L2 may be.

The D$ models follow the cache's half of the rules in docs/two-cores.md, with every delay and order that these allow. A golden memory
has the latest value of every doubleword (values are numbers that only grow): a load, LR or atomic must see it, an I$ refill
something no older than when it was asked for. Each cycle: one writer or many readers, and the hub's tag copies miss nothing.
No instruction may wait too long.

BREAK=rule makes the D$ models break one rule: then one of the checks must fire (test_hub_rules), or the test wouldn't notice a cache that does."""

import os
import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

PLAIN, CODE, SHARE, WRITE, OWN = range(5)
SETS, WAYS, WBS = 128, 4, 6                             # (6: together more than the hub has places for writes)

BREAK = os.environ.get("BREAK", "")
L2 = os.environ.get("HUB_L2", "") == "1"                 # behind the hub: the real L2 (hdl/rv64_hub_tb.sv), not `Memory`
PORT = os.environ.get("HUB_L2", "") == "port"             # ... and real memory ports in front of it (hdl/rv64_hub_port_tb.sv)
L2 = L2 or PORT
OLD = 0x0000_0013_0000_0013 if L2 else 0                  # memory that nobody has written
CYCLES = int(os.environ.get("CYCLES", "80000" if BREAK else "40000"))
TRACE = int(os.environ.get("TRACE", "0"), 0)                   # prints what happens to this line
PATIENCE = 5000 if L2 else 1500                          # cycles for one instruction
WINDOW = 160 if L2 else 40                                # after an LR: longer than a miss, else a loop with a load in it never ends
RULES = ["answer-after-wb", "request-after-aw", "miss-after-own-wb", "answer-beside-request", "first-use", "use-by-owner", "store-by-grant",
         "reservation-probe", "reservation-evict", "lr-window", "lr-pinned", "window-ends", "window-once", "special-lets-probes",
         "own-until-written"]                             # (probe-before-cbo: it takes a D$ that looks at probes less than every cycle)
R = {r: r != BREAK for r in RULES}


# Mixtures: cycles, how many lines (all in two sets), what core 0 and core 1 do. The second half are the situations in which one core
# waits for ever if a rule is broken
MIX = ["load", "load", "store", "store", "amo", "lr", "loop", "clean", "line", "code", "nc read", "nc write"]
MODES = {
    "mixed": (900, 7, MIX, MIX), "one line": (600, 1, MIX, MIX), "loads and code": (600, 7, ["load", "load", "code", "store", "line"], None),
    "write-backs": (900, 12, ["store", "store", "clean", "line", "load"], None), "replace": (900, 14, ["load", "load", "store", "loop", "line", "code"], None),
    "reservations": (2000, 9, [], ["store", "store", "load"]),    # (core 0: see `script`)
    "many writes": (500, 2, ["nc write"], None), "whole lines": (700, 2, ["line", "load"], ["line", "store"]),
    "code and data": (900, 1, ["code", "store", "load", "code"], None), "uncached": (900, 7, ["nc read", "nc read", "nc write", "code", "code", "code", "store"], None),
    "take over": (1200, 9, ["store"], ["load"]),              # core 1 wants what core 0 is just writing back
    "loops": (1800, 1, ["loop"], ["loop", "store"]), "slow use": (1800, 1, ["store", "load", "line"], None), "lr again": (1800, 1, ["lr"], ["store"]),
    "pin": (1800, 12, ["loop", "load"], ["load"]), "clean": (1800, 1, ["store", "clean"], ["load", "store"]),
}


class World:
    def __init__(self, rng, seen):
        self.rng, self.seen, self.now, self.version, self.mode = rng, seen, 0, OLD, "mixed"
        self.golden, self.mem = {}, {}                    # (line, doubleword) -> value
        self.d = []

    def tell(self, line, *what):
        if TRACE and line == TRACE:
            print(f"T {self.now}", *what, flush=True)

    def write(self, core, line, dw):
        other = self.d[1 - core]
        assert not other.find(line), f"core {core} writes line {line:#x} while the other D$ holds it"
        self.version += 1
        self.golden[line, dw] = self.version
        self.tell(line, f"core {core} writes .{dw} = {self.version}")
        if other.resv and other.resv["line"] == line:
            other.resv["ghost"] = False
        return self.version

    def check(self, core, what, line, dw, value):
        want = self.golden.get((line, dw), OLD)
        assert value == want, f"core {core}: {what} of line {line:#x}.{dw} reads {value}, the latest is {want}"


class Dcache:
    """st: 1 shared, 2 exclusive, 3 dirty."""

    def __init__(self, world, core):
        self.w, self.c, self.rng = world, core, world.rng
        self.ways = {}                                    # (set, way) -> dict
        self.miss, self.wb, self.ops, self.probes = {}, [], [], []
        self.resv = None
        self.ar = None                                    # ID on offer
        self.p_ready = self.a = None
        self.script, self.sleep = [], 0
        self.next = None                                  # an instruction that runs alone, and waits until the others are done

    # ---- lookup
    def find(self, line):
        for w in range(WAYS):
            y = self.ways.get((line % SETS, w))
            if y and y["line"] == line:
                return y
        return None

    def wbs(self, line, aw=False):
        return [b for b in self.wb if b["line"] == line and not (aw and b["aw"])]

    def busy(self):
        return any(m["kind"] != CODE for m in self.miss.values()) or bool(self.wb)

    def probed(self, line):
        return any(p["line"] == line for p in self.probes)

    def pinned(self, line):
        v = self.resv
        return bool(v and v["line"] == line and v["until"] is not None and (self.w.now < v["until"] or not R["window-ends"]))

    def drop(self, line, rule):
        if self.resv and self.resv["line"] == line and R[rule]:
            self.resv = None

    def push(self, y, why):
        assert len(self.wb) < WBS
        self.wb.append({"line": y["line"], "data": list(y["data"]), "aw": False, "w": 0, "nc": None})
        self.w.seen[f"write-back: {why}"] += 1
        self.w.tell(y["line"], f"core {self.c} write-back ({why})", y["data"])

    # ---- instructions
    def start(self, kind, line, dw):
        self.ops.append({"kind": kind, "line": line, "dw": dw, "at": self.w.now, "ph": 0, "seen": 0})

    def end(self, op, what=None):
        self.w.seen[what or op["kind"]] += 1
        self.ops.remove(op)
        for y in self.ways.values():
            if y["hold"] is op:
                y["hold"] = None
        if R["use-by-owner"]:
            for m in self.miss.values():
                if m["op"] is op:
                    m["op"] = None

    def fetch(self, op, kind):
        """Starts a miss. The way is taken at once, its line written back if it is dirty."""
        line = op["line"]
        if any(m["line"] == line and m["kind"] != CODE for m in self.miss.values()) or (R["miss-after-own-wb"] and self.wbs(line)):
            return
        free = [k for k in range(4) if k not in self.miss]
        if not free or self.rng.random() < .3:
            return
        s, old = line % SETS, self.find(line)
        choice = []
        for w in range(WAYS):
            y = self.ways.get((s, w))
            if any(m["line"] % SETS == s and m["way"] == w for m in self.miss.values() if m["kind"] != CODE):
                continue
            if old and y is not old:
                continue
            if y and y is not old and ((y["hold"] and R["first-use"]) or y["left"] or (self.pinned(y["line"]) and R["lr-pinned"])):
                continue
            if y and y["st"] == 3 and len(self.wb) == WBS:
                continue
            choice.append(w)
        if not choice:
            return
        w = self.rng.choice(choice)
        if self.w.mode == "pin" and self.resv:            # just the line between LR and SC, if it is allowed
            w = next((k for k in choice if (y := self.ways.get((s, k))) and y["line"] == self.resv["line"]), w)
        y = self.ways.pop((s, w), None)
        after = None
        if y:
            self.w.seen["replaced: " + ("the same line" if y is old else ["", "shared", "clean", "dirty"][y["st"]])] += 1
            if y["st"] == 3:
                self.push(y, "replaced")
            self.drop(y["line"], "reservation-evict")
            if R["request-after-aw"] and self.wbs(y["line"], aw=True):
                after = y["line"]
        w0 = ["plain", "code", "share", "write", "own"][kind]
        self.w.tell(line, f"core {self.c} miss, {w0}, way {w}, for {op['kind']}")
        if y:
            self.w.tell(y["line"], f"core {self.c} replaced, state {y['st']}, request waits: {after is not None}")
        self.miss[self.rng.choice(free)] = {"line": line, "kind": kind, "way": w, "op": op, "after": after, "sent": False, "data": []}

    def step(self, op):
        k, line, dw, w = op["kind"], op["line"], op["dw"], self.w
        y = self.find(line)
        if y and y["left"] and y["left"] is not op:       # (another instruction is writing the whole line)
            return
        if w.mode == "slow use" and y and w.now < y["at"] + 12 or k == "line" and self.rng.random() < .5:
            return                                        # (an instruction gets to its line long after a probe could)
        may = y and (y["st"] >= 2 or not R["store-by-grant"])
        if k == "load":
            if y:
                w.check(self.c, "a load", line, dw, y["data"][dw])
                self.end(op)
            elif self.rng.random() < .01:
                self.end(op, "load squashed")
            else:
                self.fetch(op, SHARE)
        elif k in ("store", "amo"):
            if k == "amo" and not op["ph"]:
                op["ph"] = not self.busy()
            elif may:
                if k == "amo":
                    w.check(self.c, "an atomic", line, dw, y["data"][dw])
                y["data"][dw], y["st"] = w.write(self.c, line, dw), 3
                self.end(op)
            else:
                self.fetch(op, WRITE)
        elif k == "line":                                 # four stores that write all of it
            if y and y["left"] is op or may:
                y["left"] = op
                y["data"][op["ph"]], y["st"] = w.write(self.c, line, op["ph"]), 3
                op["ph"] += 1
                if op["ph"] == 4:
                    y["left"] = None
                    self.end(op)
            else:
                self.fetch(op, OWN)
        elif k == "clean":
            if all(m["kind"] == CODE for m in self.miss.values()) and len(self.wb) < WBS and not self.probed(line):
                if y and y["st"] == 3:
                    self.push(y, "cleaned")
                    y["st"] = 2
                self.end(op)
        elif k in ("lr", "loop"):
            if op["ph"] == 0:
                op["ph"] = int(not self.busy())
            elif op["ph"] == 1:
                if not may:
                    self.fetch(op, WRITE)
                elif not (R["window-once"] and self.probed(line) and y["hold"] is not op):
                    w.check(self.c, "LR", line, dw, y["data"][dw])
                    self.resv = {"line": line, "dw": dw, "ghost": True, "until": w.now + (3 * WINDOW if w.mode == "pin" else WINDOW)}
                    if y["hold"] is op:
                        y["hold"] = None
                    if k == "lr":
                        self.end(op)
                    else:
                        op["ph"], op["sc"] = 2, w.now + (25 if w.mode == "loops" else 70 if w.mode == "pin" else self.rng.randrange(12) if self.rng.random() < .8 else 2 * WINDOW)
            elif w.now >= op["sc"] and not self.busy():
                self.store_conditional(op, y, may)
        elif k == "sc":
            if not self.busy():
                self.store_conditional(op, y, may)
        elif k == "code":
            free = [n for n in range(8, 11 if L2 and not PORT else 12) if n not in self.miss]
            if op["ph"] == 0 and free:
                op["ph"] = 1
                self.miss[free[0]] = {"line": line, "kind": CODE, "way": 0, "op": op, "after": None, "sent": False, "data": [],
                                      "old": [w.golden.get((line, n), OLD) for n in range(4)]}
        elif k == "nc read":
            if op["ph"] == 0 and 15 not in self.miss and not self.wbs(line):
                op["ph"] = 1
                self.miss[15] = {"line": line, "kind": PLAIN, "way": 0, "op": op, "after": None, "sent": False, "data": [], "dw": dw}
        elif k == "nc write":
            if len(self.wb) < WBS:
                w.version += 1
                w.golden[line, dw] = w.version
                self.wb.append({"line": line, "data": [w.version], "aw": False, "w": 0, "nc": dw})
                self.end(op)

    def store_conditional(self, op, y, may):
        line, dw = op["line"], op["dw"]
        v, self.resv = self.resv, None
        if v and v["line"] == line and may:
            assert v["ghost"], f"core {self.c}: SC succeeds, but the other core has written line {line:#x}"
            y["data"][dw], y["st"] = self.w.write(self.c, line, dw), 3
            self.end(op, "SC succeeds" if op["kind"] == "loop" else "SC long after LR succeeds")
        elif op["kind"] == "sc":
            self.end(op, "SC alone fails")
        else:
            self.w.seen["SC fails"] += 1
            op["ph"] = 0

    # ---- probes
    def probe_step(self):
        """Does what the probes want, and picks one that can be answered."""
        ready = []
        special = any(o["kind"] in ("amo", "clean", "lr", "loop", "sc") and o["ph"] == 0 for o in self.ops)
        for p in self.probes:
            line, y = p["line"], self.find(p["line"])
            if y and ((y["hold"] and R["first-use"]) or (y["left"] and R["own-until-written"]) or (self.pinned(line) and R["lr-window"])):
                self.w.seen["probe waits: " + ("first use" if y["hold"] else "line half written" if y["left"] else "after LR")] += 1
                continue
            if not R["special-lets-probes"] and special:
                continue
            if not R["answer-beside-request"] and any(m["line"] == line and m["kind"] != CODE for m in self.miss.values()):
                continue
            if y and (p["take"] or y["st"] >= 2):
                if y["st"] == 3:
                    if len(self.wb) == WBS:
                        self.w.seen["probe waits: write-back queue full"] += 1
                        continue
                    self.push(y, "probed")
                self.w.seen[f"probe {'takes' if p['take'] else 'shares'} a {['', 'shared', 'clean', 'dirty'][y['st']]} line"] += 1
                p["did"] = True
                if p["take"]:
                    self.ways = {k: v for k, v in self.ways.items() if v is not y}
                    self.drop(line, "reservation-probe")
                else:
                    y["st"] = 1
                continue
            assert not y or "did" in p, f"core {self.c}: asked to share line {line:#x}, which it only shares anyway"
            if self.wbs(line) and R["answer-after-wb"]:
                continue
            self.w.seen["probe finds nothing"] += not y
            self.w.seen["probe answered beside a request for the line"] += any(m["line"] == line for m in self.miss.values())
            ready.append(p)
        return ready

    def refill(self, mid, value, last, excl):
        m = self.miss[mid]
        m["data"].append(value)
        if not last:
            return
        del self.miss[mid]
        if m["kind"] == PLAIN:
            self.w.check(self.c, "an uncached load", m["line"], m["dw"], value)
            self.end(m["op"])
        elif m["kind"] == CODE:
            for n in range(4):
                assert m["old"][n] <= m["data"][n] <= self.w.golden.get((m["line"], n), OLD), f"core {self.c}: old code in line {m['line']:#x}: {m}"
            self.end(m["op"])
        else:
            self.install(m, m["data"], excl)

    def install(self, m, data, excl):
        op = m["op"] if m["op"] in self.ops or not R["use-by-owner"] else None
        self.w.seen["refill for nobody"] += op is None
        self.w.seen[f"refill: {'exclusive' if excl else 'shared'}"] += m["kind"] == SHARE
        own = m["kind"] == OWN
        self.w.tell(m["line"], f"core {self.c} refilled", data, "exclusive" if excl else "shared")
        self.ways[m["line"] % SETS, m["way"]] = {"line": m["line"], "st": 2 if excl else 1, "data": list(data), "hold": op, "left": m["op"] if own else None,
                                                          "at": self.w.now}


class Memory:
    """What the L2 promises: reads of different IDs in any order, interleaved. A write counts from its confirmation on; before, a read may
    see it or not. Confirmations in order."""

    def __init__(self, world):
        self.w, self.rng = world, world.rng
        self.reads, self.writes, self.r = [], [], None
        self.last = None                                  # the read accepted in the cycle before: it can still be called back

    def sample(self, q):
        q["data"] = [self.w.mem.get((q["line"], n), OLD) for n in range(4)]

    def offer(self):
        for q in self.reads:
            if not q["data"] and self.rng.random() < .3:
                self.sample(q)
        old = [q for q in self.reads if q is not self.last]
        if self.r is None and old and self.rng.random() < .7:
            q = self.rng.choice(old)
            if not q["data"]:
                self.sample(q)
            self.r = q

    def done(self):
        q, self.r = self.r, None
        q["beat"] += 1
        if q["beat"] == q["len"]:
            self.reads.remove(q)


def i(h):
    return int(h.value)


def port_inputs(d, wd):
    """What the caches tell their rv64_biu's: levels, until it says that something was sent."""
    sig = {n: [] for n in "d_req d_addr d_kind d_way i_req i_addr u_req u_addr w_req w_burst w_addr w_line".split()}
    for x, b in zip(d, wd):
        ok = {k: m for k, m in x.miss.items() if not m["sent"] and not (m["after"] is not None and x.wbs(m["after"], aw=True))}
        dm, im = [x.miss.get(k) for k in range(4)], [x.miss.get(8 + k) for k in range(4)]
        sig["d_req"].append(pack([k in ok for k in range(4)], 1))
        sig["d_addr"].append(pack([m["line"] << 5 if m else 0 for m in dm], 32))
        sig["d_kind"].append(pack([m["kind"] - SHARE if m else 0 for m in dm], 2))
        sig["d_way"].append(pack([1 << m["way"] if m else 0 for m in dm], 4))
        sig["i_req"].append(pack([8 + k in ok for k in range(4)], 1))
        sig["i_addr"].append(pack([m["line"] << 5 if m else 0 for m in im], 32))
        u = x.miss.get(15)
        sig["u_req"].append(u is not None)
        sig["u_addr"].append(u["line"] << 5 | u["dw"] << 3 if u else 0)
        sig["w_req"].append(b is not None)
        sig["w_burst"].append(bool(b) and b["nc"] is None)
        sig["w_addr"].append(b["line"] << 5 | (b["nc"] or 0) << 3 if b else 0)
        sig["w_line"].append(pack((b["data"] * 4)[:4] if b else [0] * 4, 64))
    width = {"d_req": 4, "d_addr": 128, "d_kind": 8, "d_way": 16, "i_req": 4, "i_addr": 128, "u_addr": 32, "w_addr": 32, "w_line": 256}
    return {n: pack(v, width.get(n, 1)) for n, v in sig.items()}


def pack(v, width):
    return sum((x & (1 << width) - 1) << width * k for k, x in enumerate(v))


@cocotb.test()
async def hub_random(dut):
    seen = Counter()
    try:
        await run(dut, seen)
    except AssertionError as e:                           # (one of the checks here, nothing else)
        if not L2:
            dut._log.info("entries: " + ", ".join(f"{n} {int(getattr(dut, n).value):#x}" for n in "e_new e_wait e_probe e_ans e_read e_fill e_psent e_wm held rd_v rd_e sl_v wf_v".split()))
        if not BREAK:
            raise
        dut._log.info(f"NOTICED: {e}")
        return
    dut._log.info(f"SEEN {dict(seen)}")
    assert not BREAK, f"nobody noticed that the D$s break the rule {BREAK}"
    few = {k: seen[k] for k in WANTED if seen[k] < 3 and not (L2 and k == "eight writes under way")}
    assert not few, (few, dict(seen))


async def run(dut, seen):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng = random.Random(int(os.environ.get("SEED", "1")))
    w = World(rng, seen)
    w.d = d = [Dcache(w, 0), Dcache(w, 1)]
    mem = Memory(w)
    for s in ("rst_n s_arvalid s_araddr s_arlen s_arid s_arkind s_arway s_rready s_awaddr s_awlen s_awvalid s_wdata s_wstrb s_wlast s_wvalid s_bready "
              "p_ready a_valid a_id a_kept m_arready m_rvalid m_rid m_rdata m_rlast m_awready m_wready m_bvalid").split() if not PORT else \
            "rst_n d_req d_addr d_kind d_way i_req i_addr u_req u_addr w_req w_burst w_addr w_line p_ready a_valid a_id a_kept".split():
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    base = 0x8000_0000 >> 5
    nc_base = base + 0x8000
    copies = [[(dut.u_hub if L2 else dut).g_copy[c].g_way[y].mem for y in range(WAYS)] for c in (0, 1)]
    hot, calm, until, todo, does = [], 0, 0, [], ()
    aw_on, w_on = [False, False], [False, False]
    b_on = False
    offer, passed, passed_ar = {}, [0, 0], [0, 0]
    def begin(x):
        """Core x starts an instruction, if that is possible beside those under way."""
        if x.next is None and not does[x.c]:      # LR, the line gets lost, comes back for a store, SC much later
            if x.ops or w.now < x.sleep:
                return
            if not x.script:
                a = rng.choice(hot)
                x.script = [("lr", a), *[("load", b) for b in rng.sample(hot, rng.choice([0, 8]))], ("store", a), ("sc", a)]
            kind, line = x.script.pop(0)
            x.sleep = w.now + (2 * WINDOW if kind == "lr" else 0)
        else:
            kind, line = x.next or (rng.choice(does[x.c]), rng.choice(hot))
        if x.c and w.mode == "take over" and d[0].wb and d[0].wb[0]["nc"] is None:
            line = d[0].wb[0]["line"]
        if x.c and w.mode == "reservations" and d[0].resv:
            v = d[0].resv["line"]                 # (sometimes only once core 0 has replaced it)
            line = v if not d[0].find(v) or w.now // 500 % 2 else line if line != v else hot[0] ^ SETS * 64
        if any(o["kind"] == "loop" for o in x.ops):
            kind, line = "load", rng.choice(hot)
        alone = any(o["kind"] in ("amo", "lr", "clean", "sc") or (o["kind"] == "loop" and (o["ph"] != 2 or w.now >= o["sc"])) for o in x.ops)
        if kind.startswith("nc"):
            line = nc_base + 8 * x.c + rng.randrange(3)
        same = [o for o in x.ops if o["line"] == line and "code" not in (kind, o["kind"])]
        # (nothing starts beside an atomic, LR, SC or CBO, but loads between LR and SC; stores in order)
        if x.next is None and kind in ("amo", "lr", "loop", "clean", "sc"):
            x.next = kind, line
        if not alone and not (kind in ("amo", "lr", "loop", "clean", "sc") and x.ops) and not (kind != "load" and any(o["kind"] == "loop" for o in x.ops)) \
                and not (same and (kind != "load" or any(o["kind"] != "load" for o in same))):
            x.start(kind, line, rng.randrange(4))
            x.next = x.next if kind == "load" else None

    while w.now < CYCLES or any(x.ops for x in d):
        w.now += 1
        if w.now >= until and w.now < CYCLES:             # another mixture
            todo = todo or rng.sample(list(MODES), len(MODES))
            w.mode = todo.pop()
            cycles, n, one, two = MODES[w.mode]
            until, does = w.now + cycles, (one, two or one)
            sets = rng.sample(range(SETS), 1 if w.mode in ("reservations", "pin", "take over") else 2)
            hot = [base + rng.choice(sets) + SETS * k for k in range(n)]
            calm = rng.choice([.5, .9] if w.mode == "uncached" else [0] if w.mode in ("write-backs", "many writes") else [0, 0, .5, .9])     # how often the L2 isn't ready
            for x in d:
                x.next = None
        # ---- the cores
        for x in d:
            if w.now < CYCLES and len(x.ops) < 4 and rng.random() < .5:
                begin(x)
            for op in list(x.ops):
                if op in x.ops:
                    x.step(op)
                    assert w.now - op["at"] < PATIENCE, f"core {x.c}: a {op['kind']} of line {op['line']:#x} waits for ever"
            ready = x.probe_step()
            x.a = rng.choice(ready) if ready and rng.random() < .6 else None
            if x.ar is None and not PORT:
                can = [k for k, m in x.miss.items() if not m["sent"] and not (m["after"] is not None and x.wbs(m["after"], aw=True))]
                if can and rng.random() < .8:
                    x.ar = rng.choice(can)
        a, b = d[0].ways.values(), d[1].ways.values()
        both = {y["line"]: y["st"] for y in a}
        for y in b:
            assert not (y["line"] in both and max(y["st"], both[y["line"]]) > 1), f"line {y['line']:#x}: one D$ may write it while the other holds it"
        if w.now % 8 == 0:
            for x in d:
                for y in x.ways.values():
                    s, tag = y["line"] % SETS, y["line"] // SETS
                    ok = [q for q in (i(copies[x.c][k][s]) for k in range(WAYS)) if q >> 21 and q & 0xFFFFF == tag and (y["st"] == 1 or q >> 20 & 1)]
                    assert ok, f"core {x.c} holds line {y['line']:#x}, the hub doesn't know"
        # ---- drive
        q = [x.miss.get(x.ar) for x in d]
        aw = [next((b for b in x.wb if not b["aw"]), None) for x in d]
        wd = [next((b for b in x.wb if b["w"] < len(b["data"])), None) for x in d]
        if PORT:
            for name, value in port_inputs(d, wd).items():
                getattr(dut, name).value = value
        else:
            dut.s_arvalid.value = pack([m is not None for m in q], 1)
            dut.s_araddr.value = pack([(m["line"] << 5 | (m.get("dw", 0) << 3)) if m else 0 for m in q], 32)
            dut.s_arlen.value = pack([(0 if m["kind"] in (PLAIN, OWN) else 3) if m else 0 for m in q], 8)
            dut.s_arid.value = pack([x.ar or 0 for x in d], 4)
            dut.s_arkind.value = pack([m["kind"] if m else 0 for m in q], 3)
            dut.s_arway.value = pack([m["way"] if m else 0 for m in q], 2)
            for c in (0, 1):
                aw_on[c] = aw[c] is not None and (aw_on[c] or rng.random() < (.05 if w.mode in ("write-backs", "clean") else .5))
                w_on[c] = wd[c] is not None and (w_on[c] or rng.random() < .5)
            dut.s_awvalid.value, dut.s_wvalid.value = pack(aw_on, 1), pack(w_on, 1)
            dut.s_awaddr.value = pack([(b["line"] << 5 | (b["nc"] or 0) << 3) if b else 0 for b in aw], 32)
            dut.s_awlen.value = pack([len(b["data"]) - 1 if b else 0 for b in aw], 8)
            dut.s_wdata.value = pack([b["data"][b["w"]] if b else 0 for b in wd], 64)
            dut.s_wlast.value = pack([bool(b) and b["w"] == len(b["data"]) - 1 for b in wd], 1)
            dut.s_wstrb.value, dut.s_rready.value, dut.s_bready.value = 0xFFFF, 3, 3
        pr = [rng.random() < .5 and len(x.probes) < 2 for x in d]
        dut.p_ready.value = pack(pr, 1)
        dut.a_valid.value = pack([x.a is not None for x in d], 1)
        dut.a_id.value = pack([x.a["id"] if x.a else 0 for x in d], 4)
        dut.a_kept.value = pack([bool(x.a and x.find(x.a["line"])) for x in d], 1)
        if not L2:
            mem.offer()
        r = mem.r
        if not L2:
            dut.m_rvalid.value = r is not None
        if r:
            dut.m_rid.value, dut.m_rdata.value, dut.m_rlast.value = r["id"], r["data"][r["dw"] + r["beat"]], r["beat"] == r["len"] - 1
        ar_ready, aw_ready, w_ready = (rng.random() >= calm for _ in range(3))
        if not L2:
            dut.m_arready.value, dut.m_awready.value, dut.m_wready.value = ar_ready, aw_ready, w_ready
        b_on = bool(mem.writes) and mem.writes[0]["w"] == mem.writes[0]["len"] and (b_on or rng.random() < (.04 if w.mode in ("write-backs", "many writes") else .3))
        if not L2:
            dut.m_bvalid.value = b_on
        # ---- the edge: what was accepted?
        await Timer(1, unit="ns")
        await ReadOnly()
        got = {s: i(getattr(dut, s)) for s in ("s_rvalid", "s_rexcl", "s_ownvalid", "p_valid", "m_arvalid", "m_awvalid", "m_wvalid", "m_arkill")}
        got.update({s: i(getattr(dut, t if PORT else s)) for s, t in (("s_arready", "x_arready"), ("s_awready", "aw_go"), ("s_wready", "w_sent"), ("s_bvalid", "w_ack"))})
        if PORT:
            got["s_arready"] = 0
            aw_on = [bool(got["s_awready"] >> c & 1) for c in (0, 1)]
            w_on = [bool(got["s_wready"] >> c & 1) for c in (0, 1)]
            sent = i(dut.d_sent), i(dut.i_sent)
            beats = i(dut.d_rvalid), i(dut.d_rbeat), i(dut.i_rvalid), i(dut.i_rbeat), i(dut.u_rvalid)
        if L2:
            ar_ready, aw_ready, w_ready = i(dut.x_arready), i(dut.x_awready), i(dut.x_wready)
            r, b_on = None, bool(got["s_bvalid"])
            if got["s_rvalid"]:
                last = i(dut.s_rlast)
                r = {"id": (got["s_rvalid"] >> 1) << 4 | i(dut.s_rid), "data": [i(dut.s_rdata)], "dw": 0, "beat": 0, "len": 1 if last else 2}
        # What was offered and not taken must stay as it is
        now = {"ar": (got["m_arvalid"], ar_ready, ("m_araddr", "m_arlen", "m_arid")), "aw": (got["m_awvalid"], aw_ready, ("m_awaddr", "m_awlen")),
               "w": (got["m_wvalid"], w_ready, ("m_wdata", "m_wstrb", "m_wlast"))}
        for ch, (valid, ready, names) in now.items():
            what = [i(getattr(dut, n)) for n in names] if valid else None
            assert offer.get(ch) in (None, what), f"{ch.upper()} channel: {offer[ch]} was offered, now {what}"
            offer[ch] = what if valid and not ready else None
        for c in (0, 1):                                  # the cores' write addresses in turn
            if got["s_awready"] >> c & 1 and aw_on[c] and not PORT:
                passed[c] = 0
                passed[1 - c] += aw_on[1 - c]
                assert passed[1 - c] < 3, f"core {1 - c}'s write address isn't taken"
            if got["s_arready"] >> c & 1 and q[c]:        # ... and their new requests
                passed_ar[c] = 0
                passed_ar[1 - c] += q[1 - c] is not None
                assert passed_ar[1 - c] < 3, f"core {1 - c}'s request isn't taken"
        seen["eight writes under way"] += len(mem.writes) == 8
        new = None
        if got["m_arkill"]:
            seen["read called back"] += 1
            if not L2:
                assert mem.last, "nothing to call back"
                mem.reads.remove(mem.last)
        if got["m_arvalid"] and ar_ready:
            addr = i(dut.m_araddr)
            new = {"line": addr >> 5, "dw": addr >> 3 & 3, "len": i(dut.m_arlen) + 1, "id": i(dut.m_arid), "beat": 0, "data": None}
            assert all(q["id"] != new["id"] for q in mem.reads), "two reads with one ID"
        if got["m_arvalid"] and (got["s_arready"] or PORT and any(sent)):
            seen["request passes in its first cycle"] += 1
        if got["s_ownvalid"]:
            c, k = got["s_ownvalid"] >> 1, i(dut.s_ownid)
            m = d[c].miss.pop(k)
            assert m["kind"] == OWN and got["s_ownvalid"] != 3
            d[c].install(m, [-1] * 4, True)
            seen["owned without data"] += 1
        wr = (i(dut.m_awaddr), i(dut.m_awlen)) if got["m_awvalid"] and aw_ready else None
        wb = (i(dut.m_wdata), i(dut.m_wlast)) if got["m_wvalid"] and w_ready else None
        pv = {s: i(getattr(dut, s)) for s in ("p_line", "p_take", "p_id")} if got["p_valid"] else {}
        if r:
            c = r["id"] >> 4
            assert got["s_rvalid"] == 1 << c
            if PORT:                                      # the biu says which beat of whose refill it is
                k, n = r["id"] & 15, len(d[c].miss[r["id"] & 15]["data"])
                want = (0, 0, 0, 0, 1 << c) if k == 15 else (0, None, 1 << c, n, 0) if k > 7 else (1 << c, n, 0, None, 0)
                have = beats[0], beats[1] >> 2 * c & 3, beats[2], beats[3] >> 2 * c & 3, beats[4]
                assert all(a in (None, b) for a, b in zip(want, have) if k != 15 or a) and have[4] == want[4], (want, have)
            d[c].refill(r["id"] & 15, r["data"][r["dw"] + r["beat"]], r["beat"] == r["len"] - 1, got["s_rexcl"])
            if not L2:
                mem.done()
        mem.last = new
        if new and not L2:
            mem.reads.append(new)
            if rng.random() < .5:
                mem.sample(new)
        if wr:
            mem.writes.append({"line": wr[0] >> 5, "dw": wr[0] >> 3 & 3, "len": wr[1] + 1, "data": [], "w": 0})
        if wb:
            q = next(q for q in mem.writes if q["w"] < q["len"])
            q["data"].append(wb[0])
            q["w"] += 1
            assert wb[1] == (q["w"] == q["len"]), "WLAST"
        if b_on:
            q, b_on = mem.writes.pop(0), False
            w.tell(q["line"], "written to memory", q["data"])
            for n, v in enumerate(q["data"]):
                w.mem[q["line"], q["dw"] + n] = v
            c = got["s_bvalid"] >> 1
            assert got["s_bvalid"] in (1, 2) and d[c].wb and d[c].wb[0]["line"] == q["line"], "the confirmation goes to the wrong core"
        else:
            c = None
        for x in d:
            k = x.c
            if PORT:
                for n in range(4):
                    for on, m in ((sent[0] >> 4 * k + n & 1, x.miss.get(n)), (sent[1] >> 4 * k + n & 1, x.miss.get(8 + n))):
                        if on:
                            m["sent"] = True
            if x.ar is not None and got["s_arready"] >> k & 1:
                if x.ar in x.miss:
                    x.miss[x.ar]["sent"] = True
                    w.tell(x.miss[x.ar]["line"], f"core {k} request accepted, ID {x.ar}")
                x.ar = None
            if aw_on[k] and got["s_awready"] >> k & 1:
                aw[k]["aw"], aw_on[k] = True, False
                w.tell(aw[k]["line"], f"core {k} write address accepted")
            if w_on[k] and got["s_wready"] >> k & 1:
                wd[k]["w"] = len(wd[k]["data"]) if PORT else wd[k]["w"] + 1
                w_on[k] = False
            if x.a:
                w.tell(x.a["line"], f"core {k} answers {x.a}, kept", bool(x.find(x.a["line"])))
                x.probes.remove(x.a)
            if got["p_valid"] >> k & 1 and pr[k]:
                e = pv["p_id"] >> 4 * k & 15
                m = d[e >> 3].miss[(e & 4) << 1 | e & 3]
                assert m["line"] == pv["p_line"] >> 27 * k & (1 << 27) - 1 and (pv["p_take"] >> k & 1) == (m["kind"] in (WRITE, OWN)), f"wrong probe for {m}"
                x.probes.append({"line": pv["p_line"] >> 27 * k & (1 << 27) - 1, "take": pv["p_take"] >> k & 1, "id": pv["p_id"] >> 4 * k & 15})
        if c is not None:
            d[c].wb.pop(0)
        await FallingEdge(dut.clk)


WANTED = ["load", "store", "amo", "line", "clean", "lr", "code", "nc read", "nc write", "SC succeeds", "SC fails", "SC alone fails", "load squashed", "refill for nobody",
          "owned without data", "refill: exclusive", "refill: shared", "request passes in its first cycle", "probe finds nothing",
          "probe answered beside a request for the line", "probe takes a shared line", "probe takes a clean line", "probe takes a dirty line",
          "probe shares a clean line", "probe shares a dirty line", "probe waits: first use", "probe waits: line half written", "probe waits: after LR",
          "write-back: replaced", "write-back: probed", "write-back: cleaned", "replaced: the same line", "replaced: dirty", "eight writes under way", "read called back"]
