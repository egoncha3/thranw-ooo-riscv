"""Commit checking for several harts that share memory. How and why: docs/two-cores-tests.md.

check(image, log) replays each hart's commits on an ISS of its own, as commit_check.py does for one. What a load returned is
taken from the log, and rvwmo.HartView checks that the memory model allows it. So each register value, store and trap is
still checked; only "the value in memory" has become "a value that this load may see".

The log (dictionaries, as the test bench writes them):

  harts   for each hart: {"commits": [...], "traps": [...]} as commit_check.py has them. A commit may have one entry more, behind
          the FP flags: how many stores of `order` were done when the instruction's value was final. Then a load mustn't
          return anything that came later, which the memory model alone wouldn't mind
  order   every store to cacheable memory in the order in which it became visible to all harts (the D$ writes it into a line that
          this core owns): [hart, doubleword address, byte enables, data, atomic?]
  tohost  what ended the test
  drained true: the store queues were empty at the end, so that every store must be in `order`

Not checked: values from devices, which are believed.
"""

from __future__ import annotations

import sys
from collections import Counter, deque
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / "common"), str(Path(__file__).resolve().parent)]

from commit_check import IRQ_BIT  # noqa: E402
from iss import RV64, Divergence, Trap  # noqa: E402
from rvwmo import Forbidden, HartView, StoreOrder  # noqa: E402

LOAD, STORE, AMO, BRANCH, JALR, FENCE, SYSTEM = 0x03, 0x23, 0x2F, 0x63, 0x67, 0x0F, 0x73
LOAD_FP, STORE_FP = 0x07, 0x27


def sources(inst: int) -> tuple[int, int]:
    """The registers (0 to 31: x, 32 to 63: f) that an address or a single operand comes from, and the second operand. 0: none"""
    op, rs1, rs2, f7 = inst & 0x7F, inst >> 15 & 31, inst >> 20 & 31, inst >> 25
    if op in (LOAD, LOAD_FP, 0x13, 0x1B, JALR):
        return rs1, 0
    if op in (STORE, AMO, BRANCH, 0x33, 0x3B):
        return rs1, rs2
    if op == STORE_FP:
        return rs1, rs2 + 32
    if op == 0x53:
        return (rs1, 0) if f7 >> 2 in (0x1A, 0x1E) else (rs1 + 32, 0 if f7 >> 2 in (0x0B, 0x08, 0x18, 0x1C) else rs2 + 32)
    return 0, 0


class Hart(RV64):
    def __init__(self, n: int, image: bytes, log: dict, order: StoreOrder, mine: dict, ram: bytearray, fpu: bool):
        super().__init__(b"", ram_bytes=8, irq_schedule=[tuple(t) for t in log["traps"] if t[0] & IRQ_BIT], rtl_commits=log["commits"], fpu=fpu)
        self.ram, self.ram_mask = ram, len(ram) - 1
        self.n, self.order, self.mine = n, order, mine           # mine: numbers of this hart's stores: plain ones, atomic ones
        self.view = HartView(order, n)
        self.place = [0] * 64                                    # of the loads that a register depends on
        self.fetch_from = self.walk_from = 0
        self.log_traps = log["traps"]
        self.inst = 0
        self.what = "data"
        self.count = Counter()

    # --- instruction fetch: whatever the bytes have been since the last FENCE.I
    def fetch16(self, vaddr):
        pa = self.translate(vaddr, "x")
        if not self._is_cacheable(pa):
            return super().fetch16(vaddr)
        if pa not in self.order.at and pa + 1 not in self.order.at:
            a = pa & self.ram_mask
            return self.ram[a] | self.ram[a + 1] << 8
        rtl = self._rtl_entry()
        could = self._fetchable(pa)
        if rtl and rtl[1] and vaddr in (rtl[0], rtl[0] + 2):
            part = rtl[1] >> 8 * (vaddr - rtl[0]) & 0xFFFF
            if part in could:
                self.count["fetched what a store has changed"] += 1
                return part
        return could[0]

    # --- page tables. A walk, or the TLB, may use any value that a PTE has had since this hart's last SFENCE.VMA. Of all
    # translations that gives, the log tells which one it was: did the instruction trap, where did it store, can the
    # value that it loaded come from there, are the instruction's bytes there
    def translate(self, vaddr, access):
        if self.satp >> 60 != 8 or self.priv == 3 and (access == "x" or not self.mstatus >> 17 & 1):
            return super().translate(vaddr, access)
        found, script = {}, []
        before, self.what = self.what, "walk"
        while True:
            self.script, self.choices = script, []
            try:
                out = (super().translate(vaddr, access), None)
            except Trap as t:
                out = (None, t.cause)
            found.setdefault(out, self.nc)
            script = [i for i, _ in self.choices]                # the next combination
            while script and script[-1] + 1 >= self.choices[len(script) - 1][1]:
                script.pop()
            if not script:
                break
            script[-1] += 1
        self.what = before
        if len(found) > 1:
            self.count["translations with a choice"] += 1
        rtl = self._rtl_entry()
        committed = rtl is not None and rtl[0] == self.pc
        best = None
        for (pa, cause), nc in found.items():
            if (pa is not None) != committed and len(found) > 1:
                continue
            if pa is None:
                fits = self.next_trap in (None, cause)
            elif not committed or len(found) == 1:
                fits = True
            elif access == "w":
                fits = rtl[4] in (-1, pa & ~7)
            elif access == "x":
                part = rtl[1] >> 8 * (vaddr - rtl[0]) & 0xFFFF
                fits = rtl[1] == 0 or part in self._fetchable(pa)
            else:
                fits = self._loadable(pa, rtl)
            if fits is not False and (best is None or fits < best[0]):           # (a load: the earliest place)
                best = fits, pa, cause, nc
        if best is None:                                         # nothing fits: the comparison with the log will say so
            (pa, cause), nc = next(iter(found.items()))
            best = 0, pa, cause, nc
        self.nc = best[3]
        if best[1] is None:
            raise Trap(best[2], vaddr)
        return best[1]

    @property
    def next_trap(self):
        traps = [t[0] for t in self.log_traps if not t[0] & IRQ_BIT]
        n = sum(not c & IRQ_BIT for _, c, _ in self.traps)
        return traps[n] if n < len(traps) else None

    def _loadable(self, pa, rtl):
        """The place at which the load can have got its value from there, or False"""
        op = self.inst & 0x7F
        if not self._is_cacheable(pa) or rtl[2] < 0:
            return True
        size = 1 << (self.inst >> 12 & 3)
        try:
            return self.view.load(pa, size, rtl[3] & (1 << 8 * size) - 1, lr=op == AMO, sc=self._sc_of_lr(pa, size) if op == AMO else None,
                                  limit=rtl[8] if len(rtl) > 8 else None, dry=True, **self._deps()[0])
        except Forbidden:
            return False

    def _fetchable(self, pa):
        return [self.order.value(pa, 2, p) for p in [self.fetch_from] + self.order.changes(pa, 2, self.fetch_from)]

    def csr_read(self, a):
        return self.n if a == 0xF14 else super().csr_read(a)

    def _take_scheduled_irq(self):
        self.msip = 1                                            # (the other hart may have set it: believed)
        return super()._take_scheduled_irq()

    # --- data
    def _number(self, atomic: bool, pa: int, size: int, value: int) -> int:
        """The place of this hart's next store in the global order"""
        sh = pa & 7
        addr, be = pa & ~7, ((1 << size) - 1) << sh
        data = (value & ((1 << 8 * size) - 1)) << sh * 8
        # atomics leave in program order. Other stores may pass each other, but not at the same address
        todo = self.mine[True] if atomic else self.mine[False].get((addr, be))
        if not todo:
            self.mine["late"] += 1                               # still in the store queue when the test ended?
            return self.order.n + self.mine["late"]
        num, *got = todo.popleft()
        self.mine["left"] -= 1
        if tuple(got) != (addr, be, data):
            raise Divergence(f"commit #{self.commit_idx}: store number {num} in the global order is [{got[0]:#x}] be={got[1]:#04x} data={got[2]:#x}, "
                             f"the hart's {'atomic' if atomic else 'store'} is [{addr:#x}] be={be:#04x} data={data:#x}")
        return num

    def _deps(self):
        a, b = sources(self.inst)
        return dict(addr_dep=self.place[a], aq=self.inst & 0x7F == AMO and bool(self.inst >> 26 & 1), rl=self.inst & 0x7F == AMO and bool(self.inst >> 25 & 1)), self.place[b]

    def pload(self, addr, size):
        rtl = self._rtl_entry()
        if self.what == "walk":
            last = rtl[8] if rtl and len(rtl) > 8 and rtl[0] == self.pc else self.order.n
            places = [self.walk_from] + [p for p in self.order.changes(addr, size, self.walk_from) if p <= last]
            could = list(dict.fromkeys(self.order.value(addr, size, p) for p in reversed(places)))
            n = len(self.choices)
            i = self.script[n] if n < len(self.script) else 0
            self.choices.append((i, len(could)))
            return could[i]
        mask = (1 << 8 * size) - 1
        op = self.inst & 0x7F
        rd = (self.inst >> 7 & 31) + (32 if op == LOAD_FP else 0)
        known = rtl is not None and rtl[0] == self.pc and rtl[2] == rd
        if not self._is_cacheable(addr):
            return rtl[3] & mask if known else 0                 # devices: believed
        deps, _ = self._deps()
        if op == AMO:
            f5 = self.inst >> 27
            if f5 == 3:                                          # SC: did it succeed?
                self.reservation = addr >> 2 if rtl is not None and rtl[0] == self.pc and rtl[4] >= 0 else None
                return 0
            if f5 != 2:                                          # AMO: the value that it found
                if known:
                    return rtl[3] & mask
                todo = self.mine[True]
                return self.order.value(addr, size, todo[0][0] - 1) if todo else 0
        if not known:                                            # into x0, or wrong anyway
            return 0
        value, lr = rtl[3] & mask, op == AMO
        sc = self._sc_of_lr(addr, size) if lr else None
        self.place[rd] = self.view.load(addr, size, value, lr=lr, sc=sc, limit=rtl[8] if len(rtl) > 8 else None, **deps)
        self.loaded = True
        self.count["loads"] += 1
        now = rtl[8] if len(rtl) > 8 else None
        if now is not None and self.order.value(addr, size, now) != value:
            self.count["loads that returned an older value"] += 1
        return value

    def _sc_of_lr(self, addr, size):
        """If the next LR or SC in the log is a successful SC: its (number, address, size)"""
        for c in self.rtl_commits[self.commit_idx + 1:self.commit_idx + 200]:
            if c[1] & 0x7F == AMO and c[1] >> 27 in (2, 3):
                if c[1] >> 27 == 2 or c[4] < 0 or not self.mine[True]:
                    return None
                be = c[5]
                atomics_between = sum(d[1] & 0x7F == AMO and d[1] >> 27 not in (2, 3)
                                      for d in self.rtl_commits[self.commit_idx + 1:self.rtl_commits.index(c, self.commit_idx + 1)])
                if atomics_between >= len(self.mine[True]):
                    return None
                first = (be & -be).bit_length() - 1
                return self.mine[True][atomics_between][0], c[4] + first, be.bit_count()
        return None

    def pstore(self, addr, size, value):
        if not self._is_cacheable(addr):
            return super().pstore(addr, size, value)
        deps, data_dep = self._deps()
        value &= (1 << 8 * size) - 1
        if self.inst & 0x7F != AMO:
            num = self._number(False, addr, size, value)
            return self.view.store(num, addr, size, value, data_dep=data_dep, **deps)
        num = self._number(True, addr, size, value)
        if self.inst >> 27 == 3:
            self.count["SC that succeeded"] += 1
            return self.view.sc(num, addr, size, value, data_dep=data_dep, **deps)
        self.count["atomics"] += 1
        rtl = self._rtl_entry()
        rd = self.inst >> 7 & 31
        old = rtl[3] & ((1 << 8 * size) - 1) if rd and rtl else self.order.value(addr, size, num - 1)
        self.place[rd] = self.view.amo(num, addr, size, old, value, data_dep=data_dep, **deps)
        self.loaded = True

    def _execute(self, inst, length, raw):
        self.inst, self.loaded = inst, False
        written = super()._execute(inst, length, raw)
        op, rd = inst & 0x7F, inst >> 7 & 31
        a, b = sources(inst)
        if op == FENCE:
            if inst >> 12 & 7 == 1:
                self.fetch_from = max(self.view.vr, self.view.vw)
            elif inst >> 12 & 7 == 0:
                bits = lambda x: "r" * (x >> 1 & 1) + "w" * (x & 1)                                           # noqa: E731
                self.view.fence("tso" if inst >> 28 == 8 else bits(inst >> 24 & 15), bits(inst >> 20 & 15))
        elif op == SYSTEM and inst & 0xFE007FFF == 0x12000073:    # SFENCE.VMA: whatever this hart has seen is now in its page tables
            self.walk_from = max(self.view.vr, self.view.vw)
        elif op in (BRANCH, JALR):
            self.view.branch(max(self.place[a], self.place[b]))
        elif op == AMO and inst >> 27 == 3 and self._st is None:
            self.view.sc(None, 0, 0, 0)
            self.count["SC that failed"] += 1
        # what the result depends on. CSRs, FP flags and an SC's result count as independent: the check is a little too mild there
        if op not in (BRANCH, STORE, STORE_FP, FENCE) and not self.loaded:
            third = self.place[32 + (inst >> 27)] if op in (0x43, 0x47, 0x4B, 0x4F) else 0
            if op in (0x43, 0x47, 0x4B, 0x4F):
                a, b = 32 + (inst >> 15 & 31), 32 + (inst >> 20 & 31)
            wb = self._wb[0] if self._wb else rd
            self.place[wb] = 0 if op in (JALR, AMO, SYSTEM) else max(self.place[a], self.place[b], third)
        self.place[0] = 0
        return written

    def replay(self) -> None:
        idle = 0
        while self.commit_idx < len(self.rtl_commits):
            before = self.commit_idx
            try:
                self.step()
            except Forbidden as e:
                c = self.rtl_commits[self.commit_idx]
                raise Divergence(f"commit #{self.commit_idx} at pc={c[0]:#x} breaks the memory model: {e}") from None
            idle = idle + 1 if self.commit_idx == before else 0
            if idle > 1000:
                raise Divergence(f"1000 steps without a commit, pc={self.pc:#x}")


def check(image: bytes, log: dict, ram_bytes: int = 2 << 20, fpu: bool = False) -> list[Hart]:
    """Raises iss.Divergence. Returns the harts, for their signatures and counters."""
    image = image + bytes(-len(image) % 8)
    ram = bytearray((0x13).to_bytes(4, "little") * (ram_bytes // 4))
    ram[:len(image)] = image
    order = StoreOrder(lambda a: ram[a & ram_bytes - 1])
    mine = [{False: {}, True: deque(), "left": 0, "late": 0} for _ in log["harts"]]
    for hart, addr, be, data, atomic in log["order"]:
        first = (be & -be).bit_length() - 1
        size = be.bit_count()
        if be != ((1 << size) - 1) << first:
            raise Divergence(f"a store with byte enables {be:#x}")
        num = order.add(hart, addr + first, size, data >> 8 * first)
        to = mine[hart][True] if atomic else mine[hart][False].setdefault((addr, be), deque())
        to.append((num, addr, be, data & int.from_bytes(bytes(255 * (be >> i & 1) for i in range(8)), "little")))
        mine[hart]["left"] += 1
    harts = []
    for n, h in enumerate(log["harts"]):
        iss = Hart(n, image, h, order, mine[n], ram, fpu)
        try:
            iss.replay()
            if mine[n]["left"]:
                extra = [x for q in (mine[n][True], *mine[n][False].values()) for x in q]
                raise Divergence(f"stores in the global order that no instruction made, first number {min(extra)[0]}")
            if log.get("drained") and mine[n]["late"]:
                raise Divergence(f"{mine[n]['late']} stores never became visible")
            got = [list(t[:2]) for t in h["traps"]]
            if got != [[c, pc] for pc, c, _ in iss.traps][:len(got)]:
                raise Divergence(f"traps differ: {got[:5]}")
        except Divergence as e:
            raise Divergence(f"hart {n}: {e}") from None
        harts.append(iss)
    if log.get("tohost") is not None and log["tohost"] not in [h.tohost for h in harts]:
        raise Divergence(f"TOHOST={log['tohost']} in the log, {[h.tohost for h in harts]} on the ISS")
    return harts
