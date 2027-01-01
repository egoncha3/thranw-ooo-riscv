"""The RVWMO memory model (RISC-V ISA manual, volume I, chapter "RVWMO") for two or more harts, twice.

1. allowed(test): every outcome that the model allows for a small program. It builds the global memory order one
   operation after the other, in every way that the preserved program order (PPO, rules 1 to 13) leaves open.
2. HartView: the same rules for an execution of any length whose stores are known in their global order, as a test bench can
   record it. Each load gets the earliest place in that order at which it can have read its value.

test_rvwmo.py compares the two. Both are written from the manual's text, nothing is taken from other tools.
Normal memory only, no misaligned accesses; allowed() also knows a device register (Op.dev), ordered by fences alone. Instruction fetches and page-table walks aren't part of RVWMO.
"""

from __future__ import annotations

import itertools
from bisect import bisect_right
from dataclasses import dataclass, field


class Forbidden(Exception):
    """RVWMO doesn't allow this."""


# ------------------------------------------------------------------------------------------ small programs
@dataclass(frozen=True)
class Op:
    """One instruction of a small program.
    kind: R load, W store, A atomic (amo: swap, add, or), LR, SC, F fence, B branch on a register (to the next instruction).
    reg: number of the register that receives a value; each is written once. addr, data: a register on which the address or the
    data depends without changing; B has its register in `data`. F: pred and succ are strings of "i", "o", "r" and "w", or pred = "tso"."""
    kind: str
    loc: int = 0
    off: int = 0
    size: int = 8
    val: int = 0
    reg: int = -1
    addr: int = -1
    data: int = -1
    aq: bool = False
    rl: bool = False
    amo: str = "swap"
    pred: str = ""
    succ: str = ""
    dev: bool = False                                # the location is a device's register: fences call it "i" and "o"

    @property
    def mem(self): return self.kind not in "FB"
    @property
    def reads(self): return self.kind in ("R", "A", "LR")
    @property
    def writes(self): return self.kind in ("W", "A", "SC")
    @property
    def bytes(self): return range(8 * self.loc + self.off, 8 * self.loc + self.off + self.size)


@dataclass
class Test:
    name: str
    threads: list                                    # of lists of Op
    locs: int = 2
    forbid: dict | None = field(default=None)        # (tests with a known verdict: registers and "m<loc>" -> value)

    def regs(self):
        return [(t, o.reg) for t, ops in enumerate(self.threads) for o in ops if o.reg >= 0]


def amo_new(amo, old, val, size):
    return ((val if amo == "swap" else old + val if amo == "add" else old | val)) & ((1 << 8 * size) - 1)


def fence_orders(f: Op, a: Op, b: Op) -> bool:
    if f.pred == "tso":
        return not a.dev and not b.dev and (a.reads or b.writes)
    def has(which, o): return ("i" if o.dev else "r") in which and o.reads or ("o" if o.dev else "w") in which and o.writes
    return has(f.pred, a) and has(f.succ, b)


def static_ppo(ops, i, j) -> bool:
    """Is i before j (program order: i < j) in the global order, whatever the values are? (Rules 1, 4 to 11, 13)"""
    a, b = ops[i], ops[j]
    between = ops[i + 1:j]
    if a.dev or b.dev:                                                           # (only what is sure: a device's own accesses stay in order)
        return a.dev and b.dev or any(f.kind == "F" and fence_orders(f, a, b) for f in between)
    return (bool(set(a.bytes) & set(b.bytes)) and b.writes                       # 1: same bytes, then a store
            or any(f.kind == "F" and fence_orders(f, a, b) for f in between)     # 4
            or a.aq or b.rl or (a.aq or a.rl) and (b.aq or b.rl)                 # 5, 6, 7
            or a.kind == "LR" and b.kind == "SC" and not any(o.kind in ("LR", "SC") for o in between)   # 8
            or a.reg >= 0 and a.reads and (b.addr == a.reg or b.data == a.reg                           # 9, 10
                or b.writes and any(m.kind == "B" and m.data == a.reg for m in between)                 # 11
                or b.writes and any(m.mem and m.addr == a.reg for m in between)))                       # 13


def allowed(test: Test) -> set:
    """All outcomes: tuples of the registers in the order of test.regs(), then the final doubleword of every location."""
    out = set()
    scs = [(t, i) for t, ops in enumerate(test.threads) for i, o in enumerate(ops) if o.kind == "SC"]
    for failed in itertools.product((False, True), repeat=len(scs)):
        out |= _allowed(test, {s for s, f in zip(scs, failed) if f})
    return out


def _allowed(test, failed):
    """A failed SC does nothing at all."""
    threads = [[Op("F") if (t, i) in failed else o for i, o in enumerate(ops)] for t, ops in enumerate(test.threads)]
    nodes = [(t, i) for t, ops in enumerate(threads) for i, o in enumerate(ops) if o.mem]
    num = {n: k for k, n in enumerate(nodes)}
    op = [threads[t][i] for t, i in nodes]
    pre = [sum(1 << num[t, a] for a in range(i) if (t, a) in num and static_ppo(threads[t], a, i)) for t, i in nodes]
    mine = [[num[t, a] for a in range(i) if (t, a) in num] for t, i in nodes]               # earlier ones of the same hart
    later = [[k for k in range(len(nodes)) if n in mine[k]] for n in range(len(nodes))]
    src = [[num[t, a] for a in range(i) if (t, a) in num and op[num[t, a]].reads and op[num[t, a]].reg >= 0 and
            op[num[t, a]].reg in (op[k].addr, op[k].data)] for k, (t, i) in enumerate(nodes)]
    pair = {}
    for k, (t, i) in enumerate(nodes):
        if op[k].kind == "SC":
            lr = next((a for a in reversed(mine[k]) if op[a].kind in ("LR", "SC")), None)
            if lr is None or op[lr].kind != "LR" or not set(op[k].bytes) <= set(op[lr].bytes):
                return set()                                     # can't succeed
            pair[lr] = k
    # rule 2: pairs of loads and the bytes that both read, without a store to them in between
    rr = {}
    for b in range(len(nodes)):
        for a in mine[b]:
            if op[a].reads and op[b].reads:
                both = set(op[a].bytes) & set(op[b].bytes)
                for m in mine[b]:
                    if m in later[a] and op[m].writes:
                        both -= set(op[m].bytes)
                if both:
                    rr[a, b] = both
    nb = 8 * test.locs
    full = (1 << len(nodes)) - 1
    # a state: which are done, per byte (last writer, value), per load what it read, LRs whose reservation another hart has broken
    start = (0, ((-1, 0),) * nb, (None,) * len(nodes), 0)
    seen, todo, ends = {start}, [start], set()
    while todo:
        done, mem, got, broken = todo.pop()
        if done == full:
            val = {}
            for k, (t, i) in enumerate(nodes):
                if op[k].reads:
                    val[t, op[k].reg] = int.from_bytes(bytes(v for _, v in got[k]), "little")
            for t, ops in enumerate(test.threads):
                for i, o in enumerate(ops):
                    if o.kind == "SC" and o.reg >= 0:
                        val[t, o.reg] = int((t, i) in failed)
            final = bytes(v for _, v in mem)
            ends.add(tuple(val[r] for r in test.regs()) + tuple(int.from_bytes(final[8 * x:8 * x + 8], "little") for x in range(test.locs)))
            continue
        for k, o in enumerate(op):
            if done >> k & 1 or pre[k] & ~done:
                continue
            nmem, ngot, nbroken = mem, got, broken
            if o.reads:
                read, ok = [], True
                for x in o.bytes:
                    w = next((m for m in reversed(mine[k]) if op[m].writes and x in op[m].bytes), None)
                    if w is None or done >> w & 1:
                        read.append(mem[x])
                    elif op[w].kind != "W" or any(not done >> s & 1 for s in src[w]):
                        ok = False                               # rule 3; rule 12
                    else:                                        # from an own store that the others don't see yet
                        read.append((w, op[w].val >> 8 * (x - op[w].bytes[0]) & 0xFF))
                if not ok:
                    continue
                for b in later[k]:                               # rule 2: a later load went first
                    if done >> b & 1 and (k, b) in rr and \
                            any(got[b][x - op[b].bytes[0]][0] != read[x - o.bytes[0]][0] for x in rr[k, b]):
                        ok = False
                if not ok:
                    continue
                ngot = got[:k] + (tuple(read),) + got[k + 1:]
            if o.writes:
                if o.kind == "SC" and broken >> next(lr for lr, sc in pair.items() if sc == k) & 1:
                    continue
                v = o.val
                if o.kind == "A":
                    v = amo_new(o.amo, int.from_bytes(bytes(b for _, b in ngot[k]), "little"), v, o.size)
                new = list(mem)
                for n, x in enumerate(o.bytes):
                    new[x] = (k, v >> 8 * n & 0xFF)
                nmem = tuple(new)
                for lr in pair:                                  # the store that the LR has read comes first, this one is behind it
                    if done >> lr & 1 and nodes[lr][0] != nodes[k][0] and any(
                            x in o.bytes and (got[lr][n][0] < 0 or done >> got[lr][n][0] & 1) for n, x in enumerate(op[lr].bytes)
                            if x in op[pair[lr]].bytes):
                        nbroken |= 1 << lr
            s = (done | 1 << k, nmem, ngot, nbroken)
            if s not in seen:
                seen.add(s)
                todo.append(s)
    return ends


# ------------------------------------------------------------------------------------------ long executions
class StoreOrder:
    """Memory as the stores of all harts made it, one after the other: number 1, 2, ... (0: before the first)."""

    def __init__(self, initial=lambda addr: 0):
        self.initial = initial                       # byte address -> value
        self.n = 0
        self.at: dict[int, tuple[list, list, list]] = {}   # byte address -> numbers, values, harts

    def add(self, hart: int, addr: int, size: int, value: int) -> int:
        self.n += 1
        for i in range(size):
            nums, vals, harts = self.at.setdefault(addr + i, ([0], [self.initial(addr + i)], [-1]))
            nums.append(self.n); vals.append(value >> 8 * i & 0xFF); harts.append(hart)
        return self.n

    def byte(self, addr: int, pos: int) -> tuple[int, int]:
        """(number of the store that wrote it, value) after store number `pos`"""
        h = self.at.get(addr)
        if h is None:
            return 0, self.initial(addr)
        i = bisect_right(h[0], pos) - 1
        return h[0][i], h[1][i]

    def changes(self, addr: int, size: int, after: int) -> list[int]:
        found = set()
        for x in range(addr, addr + size):
            if x in self.at:
                nums = self.at[x][0]
                found.update(nums[bisect_right(nums, after):])
        return sorted(found)

    def next_change(self, addr: int, size: int, after: int) -> int:
        """The first store to these bytes after number `after`; n + 1 if there is none"""
        best = self.n + 1
        for x in range(addr, addr + size):
            h = self.at.get(x)
            if h is not None and h[0][-1] > after:
                best = min(best, h[0][bisect_right(h[0], after)])
        return best

    def value(self, addr: int, size: int, pos: int) -> int:
        return int.from_bytes(bytes(self.byte(addr + i, pos)[1] for i in range(size)), "little")


class HartView:
    """Follows one hart through its memory instructions, in program order. A "place" p is the time after store number p and before
    the next one. Every rule of PPO gives a later instruction a smallest place, so choosing the earliest place for each load
    never forbids anything that another choice would allow. Registers carry places, too: that of the loads their value
    depends on. Each method returns the place that the instruction's result depends on, or raises Forbidden."""

    def __init__(self, order: StoreOrder, hart: int):
        self.o, self.hart = order, hart
        self.vr = self.vw = 0                        # all loads, all stores so far
        self.fr = self.fw = 0                        # later loads, later stores must come after this (fences, acquire)
        self.ann = 0                                 # instructions with .aq or .rl
        self.ctrl = self.addrs = 0                   # branches' and addresses' registers: for later stores
        self.coh: dict[int, int] = {}                # byte -> latest own access
        self.seen: dict[int, dict[int, int]] = {}    # byte -> {store: place} of own loads since the last own store there
        self.own: dict[int, tuple[int, int, int, bool]] = {}   # byte -> last own store: number, value, place of its registers, a plain one?
        self.lr = None

    def fence(self, pred: str, succ: str = "") -> None:
        if pred == "tso":
            self.fr = max(self.fr, self.vr)
            self.fw = max(self.fw, self.vr, self.vw)
            return
        p = max(self.vr if "r" in pred else 0, self.vw if "w" in pred else 0)
        if "r" in succ:
            self.fr = max(self.fr, p)
        if "w" in succ:
            self.fw = max(self.fw, p)

    def branch(self, dep: int) -> None:
        self.ctrl = max(self.ctrl, dep)

    def _least(self, base, addr_dep, aq, rl):
        p = max(base, addr_dep)
        if rl:
            p = max(p, self.vr, self.vw)
        if aq or rl:
            p = max(p, self.ann)
        return p

    def _done(self, p, aq, rl, load, store):
        if load:
            self.vr = max(self.vr, p)
        if store:
            self.vw = max(self.vw, p)
        if aq:
            self.fr, self.fw = max(self.fr, p), max(self.fw, p)
        if aq or rl:
            self.ann = max(self.ann, p)

    def _try(self, addr, size, value, start, end, newest):
        """The load at the first possible place from `start` on, before `end` (no store to these bytes in between): (place, writers) or None"""
        p, writers = start, []
        for i in range(size):
            x = addr + i
            own = self.own.get(x)
            if own and own[0] > start:
                if not own[3]:
                    return None                                  # rule 3
                w, v = own[0], own[1]
                p = max(p, own[2])                               # rule 12
            else:
                w, v = self.o.byte(x, start)
            if v != value >> 8 * i & 0xFF or w < newest.get(x, 0):
                return None
            for other, q in self.seen.get(x, {}).items():        # rule 2
                if other != w:
                    p = max(p, q)
            writers.append(w)
        return (p, writers) if p < end else None

    def load(self, addr, size, value, addr_dep=0, aq=False, rl=False, lr=False, limit=None, sc=None, dry=False) -> int:
        """limit: the load can't have read a store after this one (if the test bench knows). sc: this is the LR of a successful SC:
        (number, address, size). It must then have read the last store of any other hart before that; an older one with the same
        value wouldn't do, and which one it was matters for the instructions in between.
        dry: only tell the place."""
        newest = {}
        if sc:
            for x in range(sc[1], sc[1] + sc[2]):
                nums, _, harts = self.o.at[x]
                newest[x] = max((nums[k] for k in range(1, bisect_right(nums, sc[0] - 1)) if harts[k] != self.hart), default=0)
        least = self._least(self.fr, addr_dep, aq, rl)
        last = self.o.n if limit is None else limit
        a, found = least, None
        while a <= last and not found:
            b = min(self.o.next_change(addr, size, a), last + 1)
            found = self._try(addr, size, value, a, b, newest)
            a = b
        if not found:
            could = {self.o.value(addr, size, c) for c in [least] + self.o.changes(addr, size, least) if c <= last}
            raise Forbidden(f"load of {size} bytes at {addr:#x} gave {value:#x}; from place {least} on memory had "
                            + (", ".join(f"{v:#x}" for v in sorted(could)[:8]) or "nothing that it can have seen")
                            + (", but by then it is too old or too new for the instructions around it" if value in could else ""))
        p, writers = found
        if dry:
            return p
        self.addrs = max(self.addrs, addr_dep)
        for i, w in enumerate(writers):
            s = self.seen.setdefault(addr + i, {})
            s[w] = max(s.get(w, 0), p)
            if len(s) > 8:                                       # (what a fence has settled needn't be kept)
                for k in [k for k, q in s.items() if q <= self.fr]:
                    del s[k]
            self.coh[addr + i] = max(self.coh.get(addr + i, 0), p)
        self._done(p, aq, rl, True, False)
        if lr:
            self.lr = (addr, size, writers, p)
        return p

    def _store_least(self, addr, size, addr_dep, data_dep, aq, rl):
        p = max(self._least(self.fw, addr_dep, aq, rl), data_dep, self.ctrl, self.addrs)         # (rules 4, 5, 9 to 11, 13)
        return max([p] + [self.coh.get(addr + i, 0) for i in range(size)])                       # rule 1

    def _stored(self, num, addr, size, value, dep, plain):
        for i in range(size):
            self.own[addr + i] = (num, value >> 8 * i & 0xFF, dep, plain)
            self.coh[addr + i] = num
            self.seen.pop(addr + i, None)

    def store(self, num, addr, size, value, addr_dep=0, data_dep=0, aq=False, rl=False) -> None:
        """num: the store's number in the global order"""
        least = self._store_least(addr, size, addr_dep, data_dep, aq, rl)
        if num <= least:
            raise Forbidden(f"store to {addr:#x} is number {num} in the global order, but must come after {least}")
        self.addrs = max(self.addrs, addr_dep)
        self._stored(num, addr, size, value, max(addr_dep, data_dep), True)
        self._done(num, aq, rl, False, True)

    def amo(self, num, addr, size, old, new, addr_dep=0, data_dep=0, aq=False, rl=False) -> int:
        least = max(self._store_least(addr, size, addr_dep, data_dep, aq, rl), self.fr)
        if num <= least:
            raise Forbidden(f"atomic at {addr:#x} is number {num} in the global order, but must come after {least}")
        if self.o.value(addr, size, num - 1) != old:
            raise Forbidden(f"atomic at {addr:#x}, number {num}, read {old:#x}; memory had {self.o.value(addr, size, num - 1):#x}")
        self.addrs = max(self.addrs, addr_dep)
        self._stored(num, addr, size, new, 0, False)
        self._done(num, aq, rl, True, True)
        return num

    def sc(self, num, addr, size, value, addr_dep=0, data_dep=0, aq=False, rl=False) -> None:
        """num: None if it failed (always allowed)"""
        lr, self.lr = self.lr, None
        if num is None:
            return
        if lr is None or not (lr[0] <= addr and addr + size <= lr[0] + lr[1]):
            raise Forbidden(f"SC to {addr:#x} succeeded without an LR")
        least = max(self._store_least(addr, size, addr_dep, data_dep, aq, rl), lr[3])
        if num <= least:
            raise Forbidden(f"SC to {addr:#x} is number {num} in the global order, but must come after {least}")
        for i in range(size):
            nums, _, harts = self.o.at[addr + i]
            read = lr[2][addr + i - lr[0]]
            if read >= num:
                raise Forbidden(f"SC to {addr:#x}, number {num}: its LR read store {read}")
            if any(harts[k] != self.hart for k in range(bisect_right(nums, read), bisect_right(nums, num - 1))):
                raise Forbidden(f"SC to {addr:#x} succeeded, number {num}, but another hart wrote there after store {read}, which the LR read")
        self.addrs = max(self.addrs, addr_dep)
        self._stored(num, addr, size, value, 0, False)
        self._done(num, aq, rl, False, True)


def allowed_by_views(test: Test, values: dict) -> set:
    """The same as allowed(), by trying every order of the stores and every value of `values[thread, reg]` with HartView."""
    out = set()
    scs = [(t, i) for t, ops in enumerate(test.threads) for i, o in enumerate(ops) if o.kind == "SC"]
    loads = [(t, o.reg) for t, ops in enumerate(test.threads) for o in ops if o.reads]
    for failed in itertools.product((False, True), repeat=len(scs)):
        bad = {s for s, f in zip(scs, failed) if f}
        stores = [(t, i) for t, ops in enumerate(test.threads) for i, o in enumerate(ops) if o.writes and (t, i) not in bad]
        for read in itertools.product(*(sorted(values[x]) for x in loads)):
            val = dict(zip(loads, read))

            def data(t, i):
                o = test.threads[t][i]
                return amo_new(o.amo, val[t, o.reg], o.val, o.size) if o.kind == "A" else o.val
            for perm in itertools.permutations(stores):
                order = StoreOrder()
                num = {}
                for t, i in perm:
                    o = test.threads[t][i]
                    num[t, i] = order.add(t, o.bytes[0], o.size, data(t, i))
                try:
                    for t, ops in enumerate(test.threads):
                        h, place = HartView(order, t), {-1: 0}
                        for i, o in enumerate(ops):
                            deps = dict(addr_dep=place.get(o.addr, 0), aq=o.aq, rl=o.rl)
                            if o.kind == "F":
                                h.fence(o.pred, o.succ)
                            elif o.kind == "B":
                                h.branch(place[o.data])
                            elif o.kind in ("R", "LR"):
                                n = next((k for k in range(i + 1, len(ops)) if ops[k].kind in ("LR", "SC")), None) if o.kind == "LR" else None
                                sc = (num[t, n], ops[n].bytes[0], ops[n].size) if (t, n) in num and ops[n].kind == "SC" else None
                                place[o.reg] = h.load(o.bytes[0], o.size, val[t, o.reg], lr=o.kind == "LR", sc=sc, **deps)
                            elif o.kind == "W":
                                h.store(num[t, i], o.bytes[0], o.size, o.val, data_dep=place.get(o.data, 0), **deps)
                            elif o.kind == "A":
                                place[o.reg] = h.amo(num[t, i], o.bytes[0], o.size, val[t, o.reg], data(t, i), data_dep=place.get(o.data, 0), **deps)
                            else:
                                h.sc(num.get((t, i)), o.bytes[0], o.size, o.val, data_dep=place.get(o.data, 0), **deps)
                except Forbidden:
                    continue
                regs = {**val, **{(t, test.threads[t][i].reg): int((t, i) in bad) for t, i in scs}}
                out.add(tuple(regs[r] for r in test.regs()) + tuple(order.value(8 * x, 8, order.n) for x in range(test.locs)))
    return out
