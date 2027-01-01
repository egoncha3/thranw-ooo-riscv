"""Unit test: rv64_l2 behind rv64_axi_merge, on the simulated memory (hdl/rv64_l2_tb.sv).

Two masters read and write a few lines that compete for the same sets: the core's nine read IDs
and a device's four, whole lines, parts of them, single doublewords, any byte strobes. The model
knows every write in the order the cache took their addresses. A read may return, for each
doubleword, what it held after the last write that was confirmed before the read was sent, or
something newer, and never something older than an earlier read has seen."""

import os
import random
from collections import Counter

import cocotb
import l2_monitor
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

NOP2 = 0x0000_0013_0000_0013                      # memory that nobody has written (rv64_axi_mem_sim)
IDS = ([0, 1, 2, 3, 8, 9, 10, 11, 15], [4, 5, 6, 7])
FULL = 0xFF


def i(h) -> int:
    return int(h.value)


class Model:
    def __init__(self):
        self.hist = {}                            # doubleword -> [(number of the write, value)]
        self.n = self.acked = 0                   # writes taken, confirmed
        self.floor = {}                           # doubleword -> oldest version that may still be seen

    def write(self, addr, beats):
        self.n += 1
        for k, (data, strb) in enumerate(beats):
            h = self.hist.setdefault(addr // 8 + k, [(0, NOP2)])
            mask = sum(0xFF << 8 * b for b in range(8) if strb >> b & 1)
            h.append((self.n, h[-1][1] & ~mask | data & mask))

    def oldest(self, dw):
        return max(self.acked, self.floor.get(dw, 0))

    def check(self, dw, lo, value):
        h = self.hist.get(dw, [(0, NOP2)])
        first = max(k for k, (n, _) in enumerate(h) if n <= lo)
        ok = [n for n, v in h[first:] if v == value]
        assert ok, (f"doubleword {8 * dw:#x}: read {value:#x}, want {h[first][1]:#x} or one of the {len(h) - first - 1} after it"
                    + (" (this is older)" if any(v == value for _, v in h[:first]) else ""))
        self.floor[dw] = max(self.floor.get(dw, 0), ok[0])


class Master:
    def __init__(self, port, rng, model, lines, p):
        self.port, self.rng, self.m, self.lines, self.p = port, rng, model, lines, p
        self.ar = None                            # offered: (ID, address, length)
        self.reads = {}                           # ID -> [address, length, beat, oldest versions]
        self.todo = []                            # writes: [address, beats], from the first one without a response on
        self.aw = self.w = self.beat = 0          # of those, how many addresses / data went out
        self.aw_on = self.w_on = False            # offered now
        self.recent = [lines[0]]

    def line(self):
        """Often one that was used just now, or its neighbour."""
        r = self.rng
        a = r.choice(self.recent[-6:]) ^ r.choice([0, 0, 32]) if r.random() < self.p["near"] else r.choice(self.lines)
        self.recent.append(a)
        return a

    def ask(self):
        r, p = self.rng, self.p
        if self.ar is None and r.random() < p["read"]:
            free = [x for x in IDS[self.port] if x not in self.reads]
            if free:
                rid, a = r.choice(free), self.line()
                off = 0 if rid != 15 and r.random() > p.get("part", .25) else r.randrange(4)
                n = 1 if rid == 15 else 4 - off if off == 0 or r.random() < .5 else r.randint(1, 4 - off)
                # (as the core does: IDs below 8 don't read a line with a write under way)
                if rid >= 8 or all(w[0] & ~31 != a for w in self.todo):
                    self.ar = (rid, a + 8 * off, n - 1)
        if len(self.todo) < 6 and r.random() < p["write"]:
            a = self.line()
            if self.ar is None or self.ar[0] >= 8 or self.ar[1] & ~31 != a:
                off, n = (0, 4) if r.random() < p["whole"] else (r.randrange(4), 1)
                if n == 1 and r.random() < .3:
                    n = r.randint(1, 4 - off)
                full = n == 4 or r.random() < .3
                self.todo.append([a + 8 * off, [(r.getrandbits(64), FULL if full else r.randrange(256)) for _ in range(n)]])

    def drive(self, v):
        r, p = self.rng, self.p
        self.aw_on = self.aw_on or self.aw < len(self.todo) and r.random() < p["send"]
        self.w_on = self.w_on or (self.w < self.aw or self.aw_on and self.w == self.aw) and r.random() < p["send"]
        rid, a, n = self.ar or (0, 0, 0)
        v["arvalid"].append(self.ar is not None); v["arid"].append(rid); v["araddr"].append(a); v["arlen"].append(n)
        a, beats = self.todo[self.aw] if self.aw_on else (0, [0])
        v["awvalid"].append(self.aw_on); v["awaddr"].append(a); v["awlen"].append(len(beats) - 1)
        beats = self.todo[self.w][1] if self.w_on else [(0, 0)]
        k = self.beat if self.w_on else 0
        v["wvalid"].append(self.w_on); v["wdata"].append(beats[k][0]); v["wstrb"].append(beats[k][1])
        v["wlast"].append(k == len(beats) - 1)
        v["rready"].append(r.random() < p["take"]); v["bready"].append(r.random() < p.get("ack", p["take"]))
        self.ready = v["rready"][-1], v["bready"][-1]

    def sample(self, s, done):
        """What was handed over in this cycle."""
        bit = lambda n: s[n] >> self.port & 1  # noqa: E731
        m = self.m
        if bit("rvalid") and self.ready[0]:
            rid = s["rid"]
            assert rid in self.reads, f"beat for ID {rid}, which has no read in flight"
            a, n, k, lo = self.reads[rid]
            m.check(a // 8 + k, lo[k], s["rdata"])
            assert s["rlast"] == (k == n), f"RLAST, ID {rid}, beat {k} of {n + 1}"
            done["beats of different IDs mixed"] += self.port == s["last"][0] and s["last"][1] != rid and s["last"][1] in self.reads
            s["last"] = (self.port, rid)
            self.reads[rid][2] += 1
            if k == n:
                del self.reads[rid]
                done["reads"] += 1
        if self.ar and bit("arready"):
            rid, a, n = self.ar
            self.reads[rid] = [a, n, 0, [m.oldest(a // 8 + k) for k in range(n + 1)]]
            self.ar = None
        if self.aw_on and bit("awready"):
            m.write(*self.todo[self.aw])
            self.todo[self.aw].append(m.n)
            self.aw, self.aw_on = self.aw + 1, False
        if self.w_on and bit("wready"):
            self.beat += 1
            if self.beat == len(self.todo[self.w][1]):
                self.beat, self.w = 0, self.w + 1
            self.w_on = False
        if bit("bvalid") and self.ready[1]:
            assert self.w > 0, "response before the data"
            _, _, num = self.todo.pop(0)
            self.aw, self.w = self.aw - 1, self.w - 1
            done["writes"] += 1
            return num                            # (counts from the next cycle on)
        return None

    def idle(self):
        return self.ar is None and not self.reads and not self.todo


def put(dut, name, width, values):
    getattr(dut, name).value = sum(int(x) << width * k for k, x in enumerate(values))


WIDTH = dict(arvalid=1, arid=4, araddr=32, arlen=8, awvalid=1, awaddr=32, awlen=8, wvalid=1, wdata=64, wstrb=8, wlast=1,
             rready=1, bready=1)


async def step(dut, masters, model, s, done):
    v = {k: [] for k in WIDTH}
    for m in masters:
        m.drive(v)
    for k, w in WIDTH.items():
        put(dut, k, w, v[k])
    await Timer(1, unit="ns")
    await ReadOnly()
    for k in ("arready", "awready", "wready", "bvalid", "rvalid"):
        s[k] = i(getattr(dut, k))
    if s["rvalid"]:
        s["rid"], s["rdata"], s["rlast"] = i(dut.rid), i(dut.rdata), i(dut.rlast)
    acks = [m.sample(s, done) for m in masters]
    for n in acks:
        if n is not None:
            assert n == model.acked + 1, "responses out of order"
            model.acked = n
    await FallingEdge(dut.clk)


async def reset(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for k in WIDTH:
        getattr(dut, k).value = 0
    dut.rst_n.value = 0
    for _ in range(3):
        await FallingEdge(dut.clk)
    dut.rst_n.value = 1


@cocotb.test()
async def l2_random(dut):
    """TB_L2_CASES: the corner cases that needn't happen in this configuration."""
    await reset(dut)
    seen, done = Counter(), Counter()
    if any(h._name == "g_l2" for h in dut):
        cocotb.start_soon(l2_monitor.monitor(dut, dut.g_l2.u_l2, seen))
    sets = i(dut.L2_KB) * 32 // i(dut.L2_WAYS) or 8
    model, s = Model(), {"last": (0, 0)}
    base = dict(read=.5, write=.2, whole=.6, near=.5, send=.8, take=.9)
    phases = [base, dict(base, read=.9, write=.6, near=.3, send=1, take=1), dict(base, take=.4), dict(base, write=.7, whole=.2),
              dict(base, write=.8, whole=1, send=1, near=.1), dict(base, read=.15, write=.05), dict(base, read=.9, write=.1, near=.8, send=1, take=1),
              dict(base, read=.03, write=.5, whole=0),
              dict(base, read=.9, write=.1, near=0, send=1, take=1, sets=1, more=12),        # misses, all in one set
              dict(base, read=.9, write=.9, whole=1, near=.1, send=1, take=1, more=8),       # both, as fast as it goes
              dict(base, read=.3, write=.2, near=.8, end=1),
              dict(base, read=.6, write=.1, near=.7, send=1, take=1, more=8, part=.9),       # reads from the middle of a line
              dict(base, read=.2, write=.9, send=1, ack=.03),                               # responses are taken late
              dict(base, read=.3, write=.3, near=.6, send=1, take=1, more=12)]              # misses in pairs
    n = int(os.environ.get("N_L2", "1200"))
    seed = int(os.environ.get("L2_SEED", "0"))
    rng = random.Random(seed)
    used = set()
    for k, p in enumerate(phases):
        # three sets and their neighbours, more lines in each than there are ways
        at = rng.sample(range(sets // 2), min(p.get("sets", 3), sets // 2))
        if p.get("end"):
            at = [sets // 2 - 1]                  # up to the end of a 4 KiB page
        lines = [0x8000_0000 + 32 * (2 * x + y + sets * t) for x in at for y in range(p.get("sets", 2))
                 for t in range(p.get("end", 0) and 128 // sets - 4, i(dut.L2_WAYS) + p.get("more", 3) + (p.get("end", 0) and 128 // sets))]
        used |= set(lines)
        masters = [Master(q, random.Random(seed * 100 + 10 * k + q), model, lines,
                          p if q == 0 else dict(p, read=p["read"] / 4, write=p["write"] / 4)) for q in (0, 1)]
        for _ in range(n):
            for m in masters:
                m.ask()
            await step(dut, masters, model, s, done)
        for _ in range(6000):
            if all(m.idle() for m in masters):
                break
            await step(dut, masters, model, s, done)
        assert all(m.idle() for m in masters), f"phase {k}: hangs. " + str([(m.ar, m.reads, m.todo, m.aw, m.w) for m in masters])
    # and what is there in the end
    rd = Master(0, rng, model, lines, dict(base, take=1))
    for a in sorted(used):
        rd.ar = (8, a, 3)
        for _ in range(1000):
            await step(dut, [rd, masters[1]], model, s, done)
            if rd.idle():
                break
        assert rd.idle(), "the last reads hang"
    dut._log.info(f"{dict(done)}")
    dut._log.info(f"{dict(seen)}")
    assert done["reads"] > n / 4 and done["writes"] > n / 4 and done["beats of different IDs mixed"] > 10, done
    if seen:
        missing = [c for c in l2_monitor.CASES if not seen[c] and c not in os.environ.get("TB_L2_CASES", "").split(";")]
        assert not missing, f"never happened: {missing}"


@cocotb.test()
async def l2_timing(dut):
    """A hit: the first beat is there in the third cycle after its address was taken, then one per
    cycle, also from one line to the next. (Memory 30 cycles away.)"""
    await reset(dut)
    model, s, done = Model(), {"last": (0, 0)}, Counter()
    p = dict(read=0, write=0, whole=1, near=0, send=1, take=1)
    m, other = Master(0, random.Random(1), model, [0], p), Master(1, random.Random(1), model, [0], p)
    cyc, beats = 0, []

    async def run(lines, gap=0):
        """Reads these lines, addresses as fast as they are taken. Cycles from the first address to each beat."""
        nonlocal cyc
        beats.clear()
        lines, k, first, was = list(lines), 0, None, 0
        for _ in range(3000):
            if lines and m.ar is None and k not in m.reads:
                m.ar, k = (k, lines.pop(0), 3), (k + 1) % 4
            n = sum(x[2] for x in m.reads.values()) + 4 * done["reads"]
            ar = m.ar
            await step(dut, [m, other], model, s, done)
            cyc += 1
            if first is None and ar and m.ar is None:
                first = cyc
            now = sum(x[2] for x in m.reads.values()) + 4 * done["reads"]
            if now > n:
                beats.append(cyc - first)
            if not lines and m.idle():
                return list(beats)
        raise AssertionError("hangs")

    late = i(dut.L2_URAM)                      # UltraRAM: a hit comes a cycle later, a miss doesn't
    a = [0x8000_0000 + 32 * x for x in range(8)]
    cold = await run(a)
    one = await run(a[2:3])
    warm = await run(a)
    dut._log.info(f"cold {cold}, one hit {one}, eight {warm}")
    assert one == [3 + late, 4 + late, 5 + late, 6 + late], one
    assert warm == list(range(3 + late, 35 + late)), warm
    assert cold[0] == 30 + 7, cold


@cocotb.test()
async def l2_prefetch_less(dut):
    """Reads that jump around: soon a miss fetches one line ahead instead of four. Reads one after the other: four again."""
    await reset(dut)
    seen, model, s, done = Counter(), Model(), {"last": (0, 0)}, Counter()
    cocotb.start_soon(l2_monitor.monitor(dut, dut.g_l2.u_l2, seen))
    p = dict(read=0, write=0, whole=1, near=0, send=1, take=1)
    m, other = Master(0, random.Random(1), model, [0], p), Master(1, random.Random(1), model, [0], p)

    async def fetched(lines):
        """Reads these lines, each after the one before is done. Lines prefetched per read."""
        before = seen["prefetch starts"]
        for x in lines:
            m.ar = (0, 0x8000_0000 + 32 * x, 3)
            for k in range(60):
                await step(dut, [m, other], model, s, done)
            assert m.idle()
        return (seen["prefetch starts"] - before) / len(lines)

    jumps = [8 * (37 * k % 1024) for k in range(1000)]             # never a line's neighbour
    assert await fetched(jumps[:20]) == 4
    await fetched(jumps[20:60])
    assert await fetched(jumps[60:300]) == 1                       # (the count of read lines gets down to 0)
    await fetched(range(16384, 16384 + 400))
    assert await fetched(jumps[300:310]) == 4
    assert seen["few lines get read: one ahead"] and seen["more get read again: all ahead"]


@cocotb.test()
async def l2_write_beside_misses(dut):
    """With every MSHR taken, a whole line can still be written: it needs none. (Memory 30 cycles away.)"""
    await reset(dut)
    seen, model, s, done = Counter(), Model(), {"last": (0, 0)}, Counter()
    cocotb.start_soon(l2_monitor.monitor(dut, dut.g_l2.u_l2, seen))
    p = dict(read=0, write=0, whole=1, near=0, send=1, take=1)
    m, other = Master(0, random.Random(1), model, [0], p), Master(1, random.Random(1), model, [0], p)
    reads = [(rid, 0x8000_0000 + 32 * k, 3) for k, rid in enumerate(IDS[0])]
    wrote = False
    for _ in range(600):
        if m.ar is None and reads:
            m.ar = reads.pop(0)
        if not reads and m.ar is None and not wrote:
            wrote = True
            m.todo += [[0x8000_0400 + 32 * k, [(m.rng.getrandbits(64), FULL) for _ in range(4)]] for k in range(4)]
        await step(dut, [m, other], model, s, done)
    assert m.idle() and wrote and done["reads"] == 9
    assert seen["miss waits: no free MSHR"], dict(seen)
    assert seen["whole line written while all MSHRs are taken"], dict(seen)


@cocotb.test()
async def l2_read_after_write(dut):
    """A read that comes 0..11 cycles after a write to its line, and then nothing else that could wake it up."""
    await reset(dut)
    model, s, done = Model(), {"last": (0, 0)}, Counter()
    p = dict(read=0, write=0, whole=1, near=0, send=1, take=1)
    m, other = Master(0, random.Random(1), model, [0], p), Master(1, random.Random(1), model, [0], p)
    for part in (1, 4):
        for wait in range(12):
            m.todo.append([0x8000_0000, [(m.rng.getrandbits(64), FULL) for _ in range(part)]])
            for k in range(200):
                if k == wait:
                    m.ar = (8, 0x8000_0000, 3)
                await step(dut, [m, other], model, s, done)
            assert m.idle(), f"read {wait} cycles after a write of {part} doublewords hangs"


@cocotb.test()
async def l2_device_gets_its_turn(dut):
    """The core reads without a pause: a device's read still gets through."""
    await reset(dut)
    model, s, done = Model(), {"last": (0, 0)}, Counter()
    p = dict(read=1, write=0, whole=1, near=0, send=1, take=1, part=0)
    lines = [0x8000_0000 + 32 * k for k in range(4)]
    core, dev = (Master(q, random.Random(q), model, lines, p) for q in (0, 1))
    for k in range(900):
        core.ask()
        if k > 300 and k % 100 == 0:
            assert dev.idle(), "the device waits forever"
            dev.ar = (4, lines[0], 3)
        await step(dut, [core, dev], model, s, done)
