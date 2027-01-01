"""Branch predictor vs a cycle-accurate Python model, with recoveries from any
in-flight instruction (not just the oldest), as an out-of-order core would do.

The rest of the suite can't see a wrong recovery or a table that trains wrongly:
predictions are always checked, so it only costs cycles. Here every prediction output, the
whole speculative state (history, RAS, checkpoint pointers) and what the last lookups read are
compared each cycle. The sizes come from the design's parameters: test_units.py runs it with small
tables as well, where everything collides, and with fetch blocks of 8 and 16 bytes (HB halves of 8).
"""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

BRANCH, JUMP, RET, CALL = range(4)
M38 = (1 << 38) - 1
PHR = 200
LENGTHS = [4, 12, 30, 80, PHR]              # history of each TAGE table
ITT_LENGTH, TT = 32, 8


def count(ctr, up, top=3):
    return min(ctr + 1, top) if up else max(ctr - 1, 0)


def sext39(v):
    v &= (1 << 39) - 1
    return v | (((1 << 25) - 1) << 39) if v >> 38 else v


def fold(x, width, pieces=None):
    """XOR of the `width`-bit pieces of x (the lowest ones only, if limited)."""
    r = 0
    while x and pieces != 0:
        r ^= x & ((1 << width) - 1)
        x >>= width
        pieces = pieces and pieces - 1
    return r


def path_bits(pc, target):
    return (pc >> 1 ^ target >> 1 ^ target >> 4) & 3


class Model:
    def __init__(self, dut):
        p = lambda n: int(getattr(dut, n).value)  # noqa: E731
        self.sets, self.bims, self.tages, self.itts = p("BTB_SETS"), p("BIM_ENTRIES"), p("TAGE_ENTRIES"), p("ITT_ENTRIES")
        self.depth, self.ckpts, self.unit, self.tag = p("RAS_DEPTH"), p("CKPTS"), p("STAMP_UNIT"), (1 << p("TAG_W")) - 1
        w = lambda n: n.bit_length() - 1  # noqa: E731
        self.hb = p("HB")                   # a block's parcels, and where its number begins in a PC
        self.parcels, self.at = 4 * self.hb, 2 + self.hb
        self.btb_w, self.tage_w, self.itt_w = w(self.sets), w(self.tages), w(self.itts)
        self.btb = {}                       # (2 * half + way, index) -> (tag, off, c, target, kind, indirect)
        self.stamp = Counter()              # (2 * half + way, index)
        self.bim = Counter({(b, o): 1 for b in range(self.bims // self.hb) for o in range(self.parcels)})
        self.tage = [{} for _ in LENGTHS]   # (bank, index) -> [tag, parcel bit, counter]
        self.useful = [Counter() for _ in LENGTHS]
        self.itt, self.conf = {}, Counter()  # index -> (tag, target); confidence
        self.phr, self.ras, self.top, self.cnt = 0, [0] * self.depth, 0, 0
        self.ck = {}                        # full pointer -> what the group's checkpoint holds
        self.head = self.tail = 0
        self.clock, self.rnd = 0, 1
        self.pc = None                      # of the group being fetched
        self.known = None                   # what the tables said about it: read as its fetch began
        self.look = None                    # tagged lookup: made by the group before
        self.older = [False] * self.hb      # per half: way 1 is the one to replace

    def state(self):
        return self.phr, self.top, self.cnt, self.ras[self.top]

    # ---- lookups
    def ways(self, pc):
        """Where the block's entries are, those of each half (one BTB bank each) in two ways."""
        sets = self.sets // self.hb
        i = (pc >> self.at) % sets
        return (i, i ^ (pc >> 3 + self.btb_w) % sets) * self.hb

    def half(self, pc):
        return pc >> 3 & self.hb - 1

    def btag(self, pc):
        return pc >> 3 + self.btb_w & self.tag

    def read(self, pc):
        """BTB and bimodal counters, as a new fetch address is taken."""
        self.pc = pc
        self.known = [(self.btb.get((w, i)), self.stamp[w, i]) for w, i in enumerate(self.ways(pc))], \
                     [self.bim[(pc >> self.at) % (self.bims // self.hb), o] for o in range(self.parcels)]

    def next_look(self):
        """The tagged tables, for the group behind this one."""
        hist = lambda n, w: fold(self.phr & (1 << n) - 1, w)  # noqa: E731
        rows = []
        for t, n in enumerate(LENGTHS):
            i = fold(self.pc >> 1, self.tage_w, 3) ^ hist(n, self.tage_w)
            rows.append((i, hist(n, TT), [tuple(self.tage[t].get((h, i), (0, 0, 0))) for h in range(2 * self.hb)],
                         [self.useful[t][h, i] for h in range(2 * self.hb)]))
        i = fold(self.pc >> 1, self.itt_w, 3) ^ hist(ITT_LENGTH, self.itt_w)
        return rows, (i, hist(ITT_LENGTH, TT), self.itt.get(i), self.conf[i])

    def knows(self, look, pc, off):
        """[(table, counter)] that know a branch at this parcel, shortest history first."""
        t = fold(pc >> self.at, TT, 3)
        return [] if look is None else \
            [(n, e[off >> 1][2]) for n, (_, h, e, _) in enumerate(look[0]) if e[off >> 1][:2] == (t ^ h, off & 1)]

    def itt_hit(self, look, pc):
        return look is not None and look[1][2] is not None and look[1][2][0] == fold(pc >> self.at, TT, 3) ^ look[1][1]

    def predict(self):
        """(taken, offset, c, target, kind), or None."""
        pc, (ways, bim), known = self.pc, self.known, []
        for x, (e, _) in enumerate(ways):
            if e and e[0] == self.btag(pc) and (off := 4 * (x // 2) + e[1]) >= (pc >> 1) % self.parcels:
                hits = self.knows(self.look, pc, off)
                if e[4] != BRANCH or (hits[-1][1] >= 4 if hits else bim[off] >= 2):
                    known.append((off, *e[2:]))
        if not known:
            return None
        off, c, target, kind, ind = min(known, key=lambda e: e[0])
        if kind == RET and self.cnt:
            target = self.ras[self.top] << 1
        elif ind and self.itt_hit(self.look, pc):
            target = self.look[1][2][1]
        return True, off, c, sext39(target), kind

    # ---- speculative state
    def push(self, link):
        self.top = (self.top + 1) % self.depth
        self.ras[self.top] = (link >> 1) & M38
        self.cnt = min(self.cnt + 1, self.depth)

    def pop(self):
        if self.cnt:
            self.top = (self.top - 1) % self.depth
            self.cnt -= 1

    def fetch(self, pred, link):
        self.ck[self.tail] = (self.state(), self.pc, self.known, self.look, self.older)
        self.tail += 1
        if pred:
            self.phr = (self.phr << 2 | path_bits(pred[1] << 1, pred[3])) & ((1 << PHR) - 1)
            if pred[4] == CALL:
                self.push(link)
            elif pred[4] == RET:
                self.pop()

    def recover(self, i, apply):
        (self.phr, self.top, self.cnt, tos), *_ = self.ck[i["ck"]]
        self.ras[self.top] = tos
        if apply:
            if i["taken"]:
                self.phr = (self.phr << 2 | path_bits(i["pc"], i["target"])) & ((1 << PHR) - 1)
            if i["kind"] == CALL:
                self.push(i["pc"] + (2 if i["c"] else 4))
            elif i["kind"] == RET:
                self.pop()
        self.tail = i["ck"] + 1

    # ---- training: from what the group read, not from the tables as they are now
    def train(self, i, miss, seen):
        _, _, (ways, bim), look, older = self.ck[i["ck"]]
        pc, taken, off = i["pc"], i["taken"], (i["pc"] >> 1) % self.parcels
        ways, first = ways[2 * self.half(pc):][:2], 2 * self.half(pc)
        writes, now = [], (self.clock >> self.unit) & 15
        self.clock += 1
        me = self.btag(pc), off & 3
        found = [w for w in range(2) if ways[w][0] and ways[w][0][:2] == me]
        if i["ind"] and look is not None:
            x, h, _, conf = look[1]
            good = self.itt_hit(look, pc) and not miss
            seen["indirect right" if good else "indirect kept" if conf else "indirect new"] += 1
            if not good and not conf:
                writes.append((self.itt, x, (fold(pc >> self.at, TT, 3) ^ h, i["target"] & ~1)))
            writes.append((self.conf, x, count(conf, good)))
        if not found and not taken:
            seen["train unknown"] += 1
            return writes
        way = found[-1] if found else int(older[self.half(pc)])
        seen["train known" if found else f"train new way {way}"] += 1
        writes.append((self.stamp, (first + way, self.ways(pc)[way]), now))
        if taken:
            writes.append((self.btb, (first + way, self.ways(pc)[way]), (*me, i["c"], i["target"] & ~1, i["kind"], i["ind"])))
        if i["kind"] != BRANCH:
            return writes
        rnd, bit = self.rnd, self.rnd >> 7 ^ self.rnd >> 5 ^ self.rnd >> 4 ^ self.rnd >> 3
        self.rnd = (self.rnd << 1 | bit & 1) & 255
        writes.append((self.bim, ((pc >> self.at) % (self.bims // self.hb), off), count(bim[off], taken)))
        dirs = [(-1, None, bim[off] >= 2)] + [(t, c, c >= 4) for t, c in self.knows(look, pc, off)]
        t, ctr, d = dirs[-1]
        half = off >> 1
        entry = lambda t, c: (self.tage[t], (half, look[0][t][0]), (fold(pc >> self.at, TT, 3) ^ look[0][t][1], off & 1, c))  # noqa: E731
        if t >= 0:
            writes.append(entry(t, count(ctr, taken, 7)))
            seen["tagged entry decides"] += 1
            if d != dirs[-2][2]:
                writes.append((self.useful[t], (half, look[0][t][0]), int(d == taken)))
                seen["useful" if d == taken else "not useful"] += 1
        if d != taken and found and look is not None and t < len(LENGTHS) - 1:
            free = [n for n in range(t + 1, len(LENGTHS)) if not look[0][n][3][half]]
            pick = [n for n in free if not (rnd & 3 == 0 and n == t + 1 and n < len(LENGTHS) - 1)]
            seen["allocate, first skipped"] += pick != free
            for n in pick[:1]:
                writes += [entry(n, 4 if taken else 3), (self.useful[n], (half, look[0][n][0]), 0)]
                seen["allocate"] += 1
            if not pick:
                writes += [(self.useful[n], (half, look[0][n][0]), 0) for n in range(t + 1, len(LENGTHS))]
                seen["nothing free"] += 1
        return writes

    def kill(self, pc):
        return [(self.btb, (w, i), None) for w, i in enumerate(self.ways(pc)) if w // 2 == self.half(pc)]

    def read_now(self):
        """What rd_now must show (training works from it): a list of (name, bits, value); None: don't care."""
        look, (ways, bim), nb = self.look, self.known, 2 * self.hb
        rows, (_, _, _, conf) = look if look is not None else ([(0, 0, [(0, 0, 0)] * nb, [0] * nb)] * 5, (0, 0, None, None))
        t = fold(self.pc >> self.at, TT, 3)
        per = lambda f: [f(h, r) for r in rows for h in range(nb)]  # noqa: E731
        ages = [((self.clock >> self.unit) - s) & 15 for _, s in ways]
        self.older = [a < b or (a == b and bool(self.clock & 1)) for a, b in zip(ages[::2], ages[1::2])]
        join = lambda v, w: sum(x << (w * n) for n, x in enumerate(v))  # noqa: E731
        ok = look is not None
        off = [e[1] if e else 0 for e, _ in ways]
        return [("offsets", 2 * nb, join(off, 2)), ("matches", nb, join([int(bool(e) and e[0] == self.btag(self.pc)) for e, _ in ways], 1)),
                ("older way", self.hb, join([int(o) for o in self.older], 1)), ("bimodal", 2 * self.parcels, join(bim, 2)),
                ("counters", 15 * nb, join(per(lambda h, r: r[2][h][2]), 3) if ok else None),
                ("useful", 5 * nb, join(per(lambda h, r: r[3][h]), 1) if ok else None),
                ("parcel bits", 5 * nb, join(per(lambda h, r: r[2][h][1]), 1) if ok else None),
                ("tag matches", 5 * nb, join(per(lambda h, r: int(r[2][h][0] == t ^ r[1])), 1) if ok else 0),
                ("confidence", 2, conf), ("ITT hit", 1, int(self.itt_hit(look, self.pc))), ("looked up", 1, int(ok))]


@cocotb.test()
async def checkpoints_vs_model(dut):
    rng = random.Random(1)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    m, seen, rate = Model(dut), Counter(), Counter()
    sets, ckpts = m.sets, m.ckpts
    small = sets < 1024
    size, parcels = 2 * m.parcels, m.parcels               # of a block: bytes, parcels
    start = lambda pc: pc & -size  # noqa: E731
    # Few blocks, some sharing BTB sets, so everything collides often
    blocks = [0x8000_0000 + size * b for b in range(12)] + \
             [0x8000_0000 + 8 * sets * n + size * b for n in (1, 2, 3) for b in range(4)] + [0xFFFF_FFC0_0000_0000 + size * b for b in range(12, 16)]
    # each parcel has a fixed instruction kind, so training converges
    # (parcels 0 and 1 are mostly branches). Every third block has more than its two entries can hold,
    # half of them have no jumps, which would end nearly every group.
    jumps = [(RET, False)] + [(k, i) for k in (JUMP, CALL) for i in (False, True)]

    def program():
        kinds = {b + 2 * p: rng.choice([(BRANCH, False)] * (9 if p < 2 else 2) + [(None, False)] +
                                       (jumps if n % 2 else [(None, False)] * 3))
                 if n % 3 == 0 or p % 2 == n // 3 % 2 else (None, False) for n, b in enumerate(blocks) for p in range(parcels)}
        # ... and few targets; what a branch does depends on the last ones, on its own count, or on nothing
        targets = {a: [rng.choice(blocks) + 2 * rng.choice([0, 0, 0, *range(1, parcels)]) for _ in range(3)] for a in kinds}
        habit = {a: rng.choice(["path", "path", "path", "path", "count", "random", "often"]) for a in kinds}
        return kinds, targets, habit

    kinds, targets, habit = program()
    runs = Counter()

    def outcome(a, phr, ret):
        kind, ind = kinds[a]
        runs[a] += 1
        if kind is None:
            return False, targets[a][0]
        if kind == RET and rng.random() < (0.8 if noise else 0.99):
            return True, ret
        taken = kind != BRANCH or {"path": fold(phr & 0xFFF, 4) % 3 == 0, "count": runs[a] % 5 == 0,
                                   "random": rng.random() < (0.3 if noise else 0.03), "often": rng.random() < 0.9 or not noise}[habit[a]]
        return taken, targets[a][(phr & 15) % 3 if ind and rng.random() < 0.97 else 0]

    pc = rng.choice(blocks)
    for s in ("alloc", "spec_valid", "rec_valid", "rec_apply", "nx_valid", "nx_pc", "nx_group", "rel_valid", "kill_valid",
              "upd_valid", "upd_c", "upd_branch", "upd_jal", "upd_jalr", "upd_taken",
              "spec_link", "rec_ck", "rel_ck", "kill_pc", "upd_pc", "upd_target", "upd_rd",
              "upd_rs1", "upd_ck"):
        getattr(dut, s).value = 0
    dut.if_pc.value = pc
    dut.rst_n.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    # (the first fetch after reset knows nothing. A redirect starts the test proper)
    dut.nx_valid.value, dut.nx_pc.value = 7, pc
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    m.read(pc)

    flight = []                             # in-flight instructions, oldest first
    commit_rate, noise = 0.5, 1
    collected = None                        # resolved in the last cycle: written in this one

    for cyc in range(100000):
        if cyc % 10000 == 9999:             # another program: finds the tables full of the last one's entries
            kinds, targets, habit = program()
            if small:                       # and most of them useful, which takes long to come about by itself
                for t in range(len(LENGTHS)):
                    for h in range(parcels // 2):
                        for x in range(m.tages):
                            m.useful[t][h, x] = u = int(rng.random() < 0.8)
                            dut.g_tab[t].g_bank[h].use_[x].value = u
        if cyc % 1000 == 0:
            commit_rate = rng.choice([0.05, 0.5, 0.9, 0.9])      # slow phases fill the buffer
            # quiet phases run the same paths again and again, as programs do: the tagged tables need that
            noise = rng.choice([0, 0, 1])
        dut.if_pc.value = pc
        kill = rng.choice(blocks) + 2 * rng.randrange(parcels) if rng.random() < (0.02 if noise else 0.002) else None
        dut.kill_valid.value, dut.kill_pc.value = kill is not None, kill or 0
        full = m.tail - m.head == ckpts

        # resolve an in-flight instruction, often the oldest: train, maybe redirect
        act, redirect, apply = None, False, False
        todo = [i for i in flight if not i["done"]]
        if todo and rng.random() < 0.6:
            act = todo[0] if rng.random() < 0.7 else rng.choice(todo)
            act["done"] = True
            j = flight.index(act)
            if act["kind"] is not None and act["wrong"] and rng.random() < 0.95:
                redirect = apply = True
                rate[cyc // 1000, noise] += 1
            else:
                redirect = rng.random() < 0.05 * noise       # a trap, say
            if redirect:
                seen["recover oldest" if j == 0 else "recover younger"] += 1
        cf = act is not None and act["kind"] is not None and (apply or not redirect)
        dut.upd_valid.value = cf
        if act is not None:
            k = act["kind"]
            jalr = k == RET or act["ind"] or (k == CALL and rng.random() < 0.5)
            dut.upd_pc.value, dut.upd_c.value = act["pc"], act["c"]
            dut.upd_branch.value = k == BRANCH
            dut.upd_jal.value, dut.upd_jalr.value = k in (JUMP, CALL) and not jalr, jalr
            dut.upd_taken.value, dut.upd_target.value = act["taken"], act["target"]
            # jalr with the same link register as rd and rs1 is a direct call (auipc + jalr)
            direct = jalr and k == CALL and not act["ind"]
            rd = rng.choice([1, 5]) if k == CALL else 0
            dut.upd_rd.value = rd
            dut.upd_rs1.value = rng.choice([1, 5]) if k == RET else rd if direct else \
                rng.choice([6 - rd, 9]) if k == CALL else 9
            seen["direct jalr"] += direct
            dut.upd_ck.value = act["ck"] % ckpts
            dut.rec_ck.value = act["ck"] % ckpts
        dut.rec_valid.value, dut.rec_apply.value = redirect, apply

        # commit some of the oldest instructions: the last one's checkpoint is the oldest needed
        gone = []
        if rng.random() < commit_rate:
            for i in flight[:rng.randrange(1, 6)]:
                if not i["done"]:
                    break
                gone.append(i)
                if i is act:
                    break
        if gone:
            dut.rel_ck.value = gone[-1]["ck"] % ckpts
        dut.rel_valid.value = bool(gone)

        fetch = not full and not redirect and rng.random() < 0.8
        what = rng.choices(["group", "fault", "2nd half"], [94, 3 * noise, 3])[0]
        follows = what == "group"
        pred = m.predict()
        link = start(pc) + (2 * pred[1] + (2 if pred[2] else 4) if pred else 0)
        # where fetch goes next: mostly where it should
        nx = rng.choice(blocks) if rng.random() < (0.05 if noise else 0.002) else pred[3] if pred and follows else start(pc) + size
        if redirect:
            nx = act["target"] if apply and act["taken"] else start(act["pc"]) + size
        if start(nx) not in blocks:
            nx = blocks[nx // size % len(blocks)]
        moves = redirect or (fetch and what != "fault")
        # fetch doesn't know of a redirect in the same cycle: what it predicts then must not count
        beside = redirect and not full and rng.random() < 0.7
        seen["call beside a redirect"] += bool(beside and pred and pred[4] == CALL)
        dut.alloc.value, dut.spec_valid.value = fetch or beside, fetch and follows or beside
        dut.nx_valid.value, dut.nx_pc.value, dut.nx_group.value = 7 * bool(moves), nx, what != "2nd half"
        dut.spec_link.value = link
        await ReadOnly()

        # ---- outputs
        want = tuple(int(x) for x in pred[:4]) if pred else (0,)
        got = (int(dut.pred_taken.value), int(dut.pred_off.value), int(dut.pred_c.value), int(dut.pred_target.value))
        assert got[:len(want)] == want, f"cycle {cyc}: pc={pc:#x} DUT {got} model {want}"
        assert int(dut.ck_full.value) == full, f"cycle {cyc}: ck_full"
        assert int(dut.ck_id.value) == m.tail % ckpts, f"cycle {cyc}: ck_id"
        rd, at = str(dut.rd_now.value)[::-1], 0          # (text: some of it may be X before the first lookup)
        for name, bits, value in m.read_now():
            got, at = rd[at:at + bits][::-1], at + bits
            assert value is None or got == f"{value:0{bits}b}", \
                f"cycle {cyc}: pc={pc:#x} read {name}: DUT {got} model {value:0{bits}b}"
        seen["full"] += full

        # ---- model step. The tables are written with what was collected a cycle ago, and
        # what is read now still gets the old contents
        writes = []
        if collected:
            did, miss, dead = collected
            if did is not None:
                writes = m.train(did, miss, seen)
            if dead is not None:
                seen["kill beside training"] += any(w[0] is m.btb for w in writes)
                writes = [w for w in writes if w[0] is not m.btb] + m.kill(dead)
        look = m.next_look()
        if redirect:
            m.recover(act, apply)
            flight = flight[:flight.index(act) + 1]
            m.look = None
        elif fetch:
            ck = m.tail
            before, ret = m.phr, m.ras[m.top] << 1
            m.fetch(pred if follows else None, link)
            seen["group " + ("nothing" if not pred else "taken")] += 1
            for p in range((pc >> 1) % parcels, parcels):
                if follows and pred and p > pred[1]:
                    break                   # the group ends at a predicted-taken one
                a = start(pc) + 2 * p
                k, ind = kinds[a]
                taken, target = outcome(a, before, ret)
                predicted = follows and pred is not None and p == pred[1]
                flight.append({"pc": a, "ck": ck, "kind": k, "ind": ind, "c": a >> 1 & 1 or p == parcels - 1, "taken": taken,
                               "target": target, "done": k is None and rng.random() < 0.9,
                               "wrong": taken != predicted or (taken and sext39(target) != pred[3])})
        if moves:
            if not redirect and what != "2nd half":
                m.look = look
            m.read(nx)
            pc = nx
        for table, key, value in writes:
            table[key] = value
        collected = (act if cf else None, redirect and apply, kill)
        if gone:
            m.head = gone[-1]["ck"]
            del flight[:len(gone)]

        await RisingEdge(dut.clk)
        await ReadOnly()
        ras = int(dut.ras.value)
        if int(dut.rw_v.value):                     # (a call's return address is written one cycle later)
            at = 38 * int(dut.top.value)
            ras = ras & ~(M38 << at) | int(dut.rw_d.value) << at
        got = (int(dut.phr.value), int(dut.top.value), int(dut.cnt.value),
               [ras >> (38 * i) & M38 for i in range(m.depth)],
               int(dut.ck_head.value), int(dut.ck_tail.value))
        want = (m.phr, m.top, m.cnt, m.ras, m.head % (2 * ckpts), m.tail % (2 * ckpts))
        assert got == want, f"cycle {cyc}: state\n DUT   {got}\n model {want}"
        await FallingEdge(dut.clk)

    dut._log.info("mispredicts per 1000 cycles: %s", dict(rate))
    dut._log.info("coverage: %s", dict(seen))
    for what, least in {"recover oldest": 200, "recover younger": 200, "full": 200, "train known": 200, "train unknown": 200,
                        "train new way 0": 20, "train new way 1": 20, "indirect right": 100, "indirect kept": 50,
                        "indirect new": 50, "direct jalr": 100, "group taken": 200, "group nothing": 200,
                        "tagged entry decides": 200, "useful": 100, "not useful": 50, "allocate": 200,
                        "allocate, first skipped": 50, "nothing free": 10 if small else 0, "kill beside training": 20,
                        "call beside a redirect": 20}.items():
        assert seen[what] >= least, f"{what} hardly exercised: {seen}"
