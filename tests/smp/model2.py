"""Two harts with a weak shared memory, in software: a stand-in for two cores, to try the litmus tests and smp_check.py on.

Each hart is the ISS with two things that real cores have: a store queue that empties in any order that fences and overlapping
addresses leave open, and loads that wait (as if they had missed) until something needs their value. That gives all four
reorderings. Everything is random, from a seed. BUGS are mistakes that a real core could have; the checks must find each.
"""

from __future__ import annotations

import random
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / "common"), str(Path(__file__).resolve().parent)]

from iss import MASK, RV64, sext  # noqa: E402
from smp_check import AMO, BRANCH, FENCE, LOAD, STORE, SYSTEM, sources  # noqa: E402

BUGS = {
    "loads_swap": "two loads of the same address take their values in the wrong order",
    "fence_r": "a fence doesn't wait for earlier loads",
    "fence_wr": "a fence doesn't wait until the store queue is empty",
    "fence_ww": "stores pass a fence in the store queue",
    "release": ".rl doesn't wait for earlier loads and stores",
    "stores_swap": "two stores to the same bytes leave the queue in the wrong order",
    "no_forward": "a load doesn't see the store in the own queue",
    "own_future": "a load that waits sees a store of its own hart that comes after it",
    "sc_always": "SC succeeds although another hart has written",
    "amo_split": "another hart's store comes between the two halves of an atomic",
    "torn": "a doubleword becomes visible in two halves",
    "stale": "a load returns what was there some time ago (an invalidation got lost)",
    "lost_store": "a store never reaches memory",
    "tlb_kept": "SFENCE.VMA leaves old translations in the TLB",
    "sfence_early": "SFENCE.VMA doesn't wait for earlier stores",
    "fence_o": "a fence doesn't wait for device writes that are still on their way",
    "load_passes_branch_store": "a store becomes visible before an earlier load that a branch depends on has its value",
}


MTIMECMP = 0x0200_4000


class Hart(RV64):
    def __init__(self, m: "Machine", n: int, image: bytes):
        super().__init__(image if n == 0 else b"", ram_bytes=m.ram_bytes)
        self.m, self.n = m, n
        self.queue: list[list] = []                  # [address, size, value, epoch]: committed stores that nobody else sees yet
        self.epoch = 0
        self.waiting: dict[int, tuple] = {}          # register -> (address, size, signed, commit)
        self.commits: list[list[int]] = []
        self.op = self.inst = 0
        self.defer = None
        self.what = "data"
        self.tlb: dict[int, int] = {}                # address of a PTE -> its value when it was last read
        self.posted: list[int] = []                  # device writes on their way
        self.old = None                              # (an address and its value some time ago)

    def csr_read(self, a):
        return self.n if a == 0xF14 else super().csr_read(a)

    def translate(self, vaddr, access):
        before, self.what = self.what, "walk"
        try:
            return super().translate(vaddr, access)
        finally:
            self.what = before

    def fetch16(self, vaddr):
        self.what = "fetch"
        try:
            return super().fetch16(vaddr)
        finally:
            self.what = "data"

    # --- the store queue
    def visible(self, addr, size, value, atomic=False):
        a = addr & self.ram_mask
        self.ram[a:a + size] = value.to_bytes(size, "little")
        sh = addr & 7
        self.m.order.append([self.n, addr & ~7, ((1 << size) - 1) << sh, value << 8 * sh, int(atomic)])
        for h in self.m.harts:
            if h is not self and h.reservation is not None and h.reservation >> 1 == addr >> 3 and not self.m.bug("sc_always"):
                h.reservation = None

    def drain(self, i=None):
        """One store becomes visible: any that no fence and no overlapping older one holds back"""
        if i is None:
            first = min(e[3] for e in self.queue) if not self.m.bug("fence_ww") else None
            can = [k for k, e in enumerate(self.queue) if first in (None, e[3]) and
                   (self.m.bug("stores_swap") or not any(f[0] < e[0] + e[1] and e[0] < f[0] + f[1] for f in self.queue[:k]))]
            i = self.m.rng.choice(can)
        addr, size, value, epoch = self.queue.pop(i)
        if self.m.bug("lost_store") and self.m.rng.random() < 0.01:
            return
        if self.m.bug("torn") and size == 8:
            self.visible(addr, 4, value & 0xFFFF_FFFF)
            self.queue.insert(0, [addr + 4, 4, value >> 32, epoch])
            return
        self.visible(addr, size, value)

    def drain_all(self, before=None):
        while self.queue and (before is None or self.queue[0][3] < before):
            self.drain()

    def arrive(self):
        """Device writes get there"""
        for v in self.posted:
            self.m.mtimecmp = v
        self.posted = []

    def overlaps(self, addr, size):
        return any(e[0] < addr + size and addr < e[0] + e[1] for e in self.queue)

    # --- loads
    def read(self, addr, size):
        a = addr & self.ram_mask
        out = bytearray(self.ram[a:a + size])
        if self.m.bug("stale") and self.old and self.old[0] == addr and len(self.old[1]) == size and self.m.rng.random() < 0.2:
            out = bytearray(self.old[1])
        self.old = (addr, bytes(self.ram[a:a + size]))
        if not self.m.bug("no_forward"):
            for e in self.queue:
                for i in range(e[1]):
                    if addr <= e[0] + i < addr + size:
                        out[e[0] + i - addr] = e[2] >> 8 * i & 0xFF
        return int.from_bytes(out, "little")

    def resolve(self, reg):
        """A load that waited gets its value now"""
        addr, size, signed, commit = self.waiting.pop(reg)
        v = self.read(addr, size)
        self.x[reg] = sext(v, 8 * size) & MASK if signed else v
        commit[3] = self.x[reg]
        commit[8] = len(self.m.order)

    def resolve_all(self):
        for r in list(self.waiting):
            self.resolve(r)

    def resolve_overlapping(self, addr, size):
        for r, w in list(self.waiting.items()):
            if w[0] < addr + size and addr < w[0] + w[1]:
                self.resolve(r)

    def pload(self, addr, size):
        if self.what == "walk":
            if addr not in self.tlb or self.m.rng.random() < 0.2:
                self.tlb[addr] = super().pload(addr, size)
            return self.tlb[addr]
        if addr == MTIMECMP:
            self.arrive()
            return self.m.mtimecmp >> 8 * (addr & 7) & (1 << 8 * size) - 1
        if self.what != "data" or not self._is_cacheable(addr):
            return super().pload(addr, size)
        if not (self.m.bug("loads_swap") and self.op == LOAD):
            self.resolve_overlapping(addr, size)
        rd = self.inst >> 7 & 31
        if self.op == LOAD and rd and self.m.rng.random() < self.m.lazy:
            self.defer = (addr, size, not self.inst >> 14 & 1 and size < 8)
            return 0
        if self.op == AMO and self.inst >> 27 != 2:              # acts on memory itself: whatever must come before leaves first
            self.drain_all(self.epoch)
            while self.overlaps(addr, size):
                self.drain()
            v = self.read(addr, size)
            if self.m.bug("amo_split") and self.inst >> 27 != 3:
                for h in self.m.harts:
                    if h is not self and h.queue and not self.m.rng.randrange(3):
                        h.drain()
            return v
        return self.read(addr, size)

    def pstore(self, addr, size, value):
        value &= (1 << 8 * size) - 1
        if addr == MTIMECMP and size == 8:                       # a register that both harts can see; the write takes its time
            self.posted.append(value)
            return super().pstore(addr, size, value)
        if not self._is_cacheable(addr):
            self.resolve_all()
            self.drain_all()
            return super().pstore(addr, size, value)
        if not self.m.bug("own_future"):
            self.resolve_overlapping(addr, size)
        if self.op == AMO:
            return self.visible(addr, size, value, True)
        if len(self.queue) >= 8:
            self.drain()
        self.queue.append([addr, size, value, self.epoch])

    def _execute(self, inst, length, raw):
        self.op, self.inst, self.defer = inst & 0x7F, inst, None
        bug = self.m.bug
        regs = {*sources(inst), inst >> 7 & 31 if self.op not in (STORE, BRANCH) else 0}
        if self.op == SYSTEM:
            self.resolve_all()
            if inst & 0xFE007FFF == 0x12000073:
                if not bug("sfence_early"):
                    self.drain_all()
                if not bug("tlb_kept"):
                    self.tlb.clear()
        for r in regs & self.waiting.keys():
            if self.op == BRANCH and bug("load_passes_branch_store"):
                # the branch goes the way that the value now in memory says, but the load may take another later
                addr, size, signed, _ = self.waiting[r]
                v = self.read(addr, size)
                self.x[r] = sext(v, 8 * size) & MASK if signed else v
                continue
            self.resolve(r)
        if self.op == FENCE:
            if inst >> 12 & 7:
                self.resolve_all()
                self.drain_all()
            else:
                if inst >> 26 & 1 and not bug("fence_o"):        # predecessor O
                    self.arrive()
                tso, pred, succ = inst >> 28 == 8, inst >> 24 & 3, inst >> 20 & 3
                if inst >> 22 & 3 and pred & 1 and not bug("fence_wr"):      # successor I or O: device accesses don't wait in a queue
                    self.drain_all()
                if pred & 2 and not bug("fence_r"):
                    self.resolve_all()
                if pred & 1 and succ & 2 and not tso and not bug("fence_wr"):
                    self.drain_all()
                elif pred & 1 and succ & 1:
                    self.epoch += 1
        if self.op == AMO and inst >> 25 & 1 and not bug("release"):
            self.resolve_all()
            self.drain_all()
        return super()._execute(inst, length, raw)

    def _check_commit(self, pc, raw):                            # (called for every instruction that retires)
        st = (-1, 0, 0)
        if self._st:
            pa, size, v = self._st
            st = (pa & ~7, ((1 << size) - 1) << (pa & 7), (v & ((1 << 8 * size) - 1)) << 8 * (pa & 7))
        rd, val = self._wb if self._wb else (-1, 0)
        self.commits.append([pc, raw, rd, val, *st, 0, len(self.m.order)])
        if self.defer:
            self.waiting[rd] = (*self.defer, self.commits[-1])


class Machine:
    def __init__(self, image: bytes, seed: int = 0, lazy: float = 0.4, drain: float = 0.06, bugs=(), ram_bytes: int = 2 << 20, harts: int = 2):
        unknown = set(bugs) - BUGS.keys()
        assert not unknown, unknown
        self.rng, self.lazy, self.p_drain, self.bugs, self.ram_bytes = random.Random(seed), lazy, drain, frozenset(bugs), ram_bytes
        self.order: list[list[int]] = []
        self.mtimecmp = 0
        self.harts = [Hart(self, n, image) for n in range(harts)]
        for h in self.harts:
            h.ram = self.harts[0].ram
            h.rtl_commits = []                                   # (so that step() calls _check_commit)
            h._rtl_entry = lambda: None

    def bug(self, name):
        return name in self.bugs

    def run(self, steps: int = 20_000_000) -> dict:
        """The log for smp_check.check"""
        rng, harts, tohost = self.rng, self.harts, None
        for _ in range(steps // 4):
            h = rng.choice(harts)
            for _ in range(rng.choice((1, 1, 2, 4, 8, 30))):
                h.step()
                if h.queue and rng.random() < self.p_drain:
                    h.drain()
            g = rng.choice(harts)
            if g.queue and rng.random() < 3 * self.p_drain:
                g.drain()
            if g.posted and rng.random() < 0.1:
                g.arrive()
            if g.waiting and rng.random() < 0.06:
                g.resolve(rng.choice(list(g.waiting)))
            if h.tohost:
                tohost = h.tohost
                break
        for h in harts:
            h.resolve_all()
            h.drain_all()
            h.arrive()
        return {"harts": [{"commits": h.commits, "traps": [[c, pc, 0] for pc, c, _ in h.traps]} for h in harts], "order": self.order, "tohost": tohost, "drained": True}


def litmus(job, bugs=(), check=True) -> list[int]:
    """One program of litmus.py: the words that it put out. Every commit is checked, too."""
    import litmus as lit
    import smp_check
    _, _, image = lit.build(*job)
    m = Machine(image, seed=job[2], bugs=bugs)
    log = m.run()
    if log["tohost"] is None:
        raise RuntimeError("the program didn't end")
    if check:
        smp_check.check(image, log)
    return m.harts[0].signature
