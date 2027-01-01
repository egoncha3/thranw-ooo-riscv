"""The other core of rv64_coh_tb, as far as the first one can tell: a second D$ that shares its lines through rv64_hub.

mode "take": it takes lines that the program uses just now away, or shares them, and never changes a value (an atomic that adds
    0). So programs run as ever, and the commit checker compares everything.
mode "write": it also writes, loads and swaps words in `lo`..`hi`. The ISS takes the program's loads there from the RTL (iss.shared),
    and check_order looks afterwards whether they fit the order in which both D$s have written each word."""

from __future__ import annotations

import random
from collections import Counter, deque

from cocotb.triggers import FallingEdge, ReadOnly

NOP = 0x13                                                # what the memory holds at the start
FOREVER = 1 << 60


class Peer:
    def __init__(self, dut, mode: str, seed: int, rate: float = .05, lo: int = 0, hi: int = 0):
        self.dut, self.mode, self.rng, self.rate, self.lo, self.hi = dut, mode, random.Random(seed), rate, lo, hi
        self.hist: dict[int, list] = {}                   # word address -> [time, value, core]
        self.device: list = []                            # when the CLINT was written
        self.loads: list = []                             # the peer's own: [time, address, value]
        self.seen: Counter = Counter()

    def result(self) -> dict:
        return {"hist": {str(a): h for a, h in self.hist.items()}, "loads": self.loads, "device": self.device, "seen": dict(self.seen)}

    def dump(self) -> str:
        """What everybody waits for, after a hang."""
        lsu, v = self.dut.g_ooo.u_core.u_lsu, lambda h: hex(int(h.value))
        out = [" ".join(f"{n}={v(getattr(lsu, n))}" for n in "a_v a_amo a_fence a_rl a_old am_pass drained sp_busy m1_v m1_addr sq_head sq_cmt sq_tail st_full st_soon st_line pt_busy".split())]
        for c, dc in enumerate((lsu.u_dcache, next(iter(self.dut.g_peer)).u_dc)):
            out.append(f"D$ {c}: " + " ".join(f"{n}={v(getattr(dc, n))}" for n in "state sp_req sp_soon sp_addr sp_amo_op st_req st_addr pf_req m_v m_sent m_line m_kind m_hold wb_v p1_h p1_hw p1_prot p1_ok p1_mm pr_line own_busy lr_wait resv_valid".split())
                       + " " + " ".join(f"{n}={v(getattr(dc.g_coh, n))}" for n in "pr_v stays need own_ask own_left own_line keep_v lr_n".split()))
        return "\n".join([*out, f"the peer's operation: {self.op}"])

    def write(self, now, core, addr, be, data):
        if self.lo <= addr < self.hi:
            for k in (0, 1):
                part = be >> 4 * k & 15
                if part:
                    assert part == 15, "only whole words in shared memory"
                    h, word = self.hist.setdefault((addr & ~7) + 4 * k, []), data >> 32 * k & 0xFFFF_FFFF
                    if word != (h[-1][1] if h else NOP):  # ("take" writes what was there)
                        h.append([now, word, core])

    async def run(self):
        dut, rng, seen = self.dut, self.rng, self.seen
        lsu = dut.g_ooo.u_core.u_lsu
        dcs = [lsu.u_dcache, next(iter(dut.g_peer)).u_dc]
        v = lambda h: int(h.value)  # noqa: E731
        for n in ("ld_req ld_miss_ok ld_addr st_req st_full st_soon st_addr st_data st_be pf_req pf_addr hp_req hp_line sp_req sp_flush sp_cbo "
                  "sp_amo sp_we sp_addr sp_wdata sp_be sp_amo_op sp_amo_d sp_soon i_req i_addr").split():
            getattr(dut, "q_" + n).value = 0
        hot: deque = deque(maxlen=12)
        op, mshr, now, burst = None, None, 0, 0
        self.op = None
        while True:
            await FallingEdge(dut.clk)
            now += 1
            if not v(dut.rst_n):
                continue
            # ---- drive
            if op is None and hot and (burst or rng.random() < self.rate):
                burst = burst - 1 if burst else rng.choice([0, 0, 3])
                addr = rng.choice(hot) & ~7
                mine = self.lo <= addr < self.hi and self.mode == "write"
                kind = rng.choice(["store"] * 5 + ["swap", "load", "load", "take"] if mine else ["take", "take", "take", "load"])
                if mine and kind in ("store", "swap"):
                    addr = (addr & ~31) + 8 * rng.randrange(4) if rng.random() < .3 else addr
                op = {"kind": kind, "addr": addr, "data": rng.getrandbits(64), "be": rng.choice([0xFF, 0x0F, 0xF0]) if kind == "store" else 0xFF}
                mshr = None
                seen["peer: " + kind] += 1
            self.op, k = op, op["kind"] if op else None
            dut.q_ld_req.value = k == "load" and mshr is None
            dut.q_ld_miss_ok.value = 1
            dut.q_st_req.value = k == "store"
            dut.q_sp_req.value = k in ("take", "swap")
            if op:
                dut.q_ld_addr.value = dut.q_st_addr.value = dut.q_sp_addr.value = op["addr"]
                dut.q_st_data.value, dut.q_st_be.value = op["data"], op["be"]
                dut.q_sp_amo.value = dut.q_sp_we.value = dut.q_sp_amo_d.value = 1
                dut.q_sp_be.value, dut.q_sp_wdata.value = 0xFF, op["data"] if k == "swap" else 0
                dut.q_sp_amo_op.value = 1 if k == "swap" else 0
            await ReadOnly()
            # ---- writes, by either D$
            for c, dc in enumerate(dcs):
                if v(dc.w_st):
                    if v(dc.st_ack):
                        self.write(now, c, v(dc.st_addr), v(dc.st_be), v(dc.st_data))
                    elif not v(dc.amo_clash):
                        self.write(now, c, v(dc.sp_addr), v(dc.sp_be), v(dc.amo_new))
            if v(dut.c_we):
                self.device.append(now)
            # ---- lines the program uses: the loads that look up, and its stores
            if v(lsu.m1_v):
                a = v(lsu.m1_addr)
                if self.mode == "take" or self.lo <= a < self.hi:
                    hot.append(a)
            if v(dcs[0].st_ack) and self.mode == "take":
                hot.append(v(dcs[0].st_addr))
            # ---- what the load queue does
            if v(lsu.lost_v):
                seen["line lost"] += 1
                if v(lsu.co_pb_take) and v(dcs[0].pr_take):
                    seen["line taken"] += 1
            viol = v(lsu.viol)
            if v(lsu.vl_v) and viol:
                seen["load run again: an older one comes after the line was lost"] += 1
            if v(lsu.a_v) and v(lsu.a_fence) and v(lsu.a_rl) and not v(lsu.drained) and v(lsu.a_head):
                seen["FENCE waits for the stores before it"] += 1
            if v(dcs[0].g_coh.pr_force) and v(dcs[0].pb_act) and v(lsu.m1_v):
                seen["probe takes a load's cycle"] += 1
            if v(dcs[0].g_coh.own_busy if hasattr(dcs[0].g_coh, "own_busy") else dcs[0].own_busy):
                seen["whole line on its way"] += 1
            # ---- the peer's operation
            if k == "load":
                value = None
                if mshr is None:
                    if v(dut.q_ld_hit):
                        value = v(dut.q_ld_data)
                    elif v(dut.q_ld_wait):
                        mshr = v(dut.q_ld_mshr)
                if mshr is not None and v(dut.q_fill_valid) and v(dut.q_fill_mshr) == mshr and v(dut.q_fill_beat) == op["addr"] >> 3 & 3:
                    value = v(dut.q_fill_data)
                if value is not None:
                    if self.lo <= op["addr"] < self.hi:
                        self.loads.append([now, op["addr"], value])
                    op = None
            elif k == "store" and v(dut.q_st_ack) or k in ("take", "swap") and v(dut.q_sp_done):
                op = None


def check_order(log: list[tuple], peer: dict) -> Counter:
    """log: what the program did in shared memory, in program order (iss.shared_log). Each word's writes have an order, the one in which
    the D$s took them. In that order the program's accesses to a word may never go backwards, an own store must lie behind
    everything before it, and an atomic right behind what it has read. Behind a FENCE a load must not read a value that was
    overwritten before something happened that the FENCE puts in front of it."""
    seen: Counter = Counter()
    hist = {int(a): [(0, NOP, -1)] + [tuple(x) for x in h] for a, h in peer["hist"].items()}
    at = {a: {} for a in hist}
    for a, h in hist.items():
        for n, (_, value, _) in enumerate(h):
            assert value not in at[a], f"word {a:#x}: {value:#x} written twice, so the check can't tell"
            at[a][value] = n
    linked: dict[int, int] = {}                           # word -> what the last LR (or load) has read
    last: dict[int, int] = {}                             # word -> place of the last access
    reads = writes = 0                                    # latest time at which something read was written, and an own store
    bound = 0                                             # ... put in front of later accesses by a FENCE
    device, told, store_bound = iter(peer["device"]), 0, 0    # the same for writes to the CLINT, before later stores
    for step, (what, *x) in enumerate(log):
        if what == "fence":
            pred, succ = x[0] >> 4 & 15, x[0] & 15
            tso = x[0] >> 8 == 8
            if pred & 4 and succ & 1:
                store_bound = told
            if succ & 2:
                bound = max([bound] + [reads] * bool(pred & 2) + [writes] * bool(pred & 1 and not tso))
            continue
        if what == "device write":
            told = next(device) if x[0] >> 16 == 0x200 else told
            seen[what] += 1
            continue
        pa, size, value = x[:3]
        for k in range(size // 4):
            a = pa + 4 * k
            h, place = hist.get(a, [(0, NOP, -1)]), at.get(a, {NOP: 0})
            if what in ("sc", "sc fails"):
                if what == "sc":                          # since LR nobody else has written the word
                    new = x[3] >> 32 * k & 0xFFFF_FFFF
                    assert new in place and place[new] > last.get(a, 0), f"#{step} sc of {a:#x}"
                    others = [w for w in h[linked[a] + 1:place[new]] if w[2] == 1]
                    assert not others, f"#{step} sc of {a:#x} succeeds, but the other core has written {others}"
                    last[a], writes = place[new], max(writes, h[place[new]][0])
                continue
            word = value >> 32 * k & 0xFFFF_FFFF
            assert word in place, f"#{step} {what} of {a:#x}: {word:#x} was never written there"
            p, before = place[word], last.get(a, 0)
            tell = f"#{step} {what} of {a:#x}: write {p} of that word ({word:#x}, at {h[p][0]}), but before it the program had write {before} (at {h[before][0]})"
            if what in ("load", "lr", "amo"):
                assert p >= before, tell
                gone = h[p + 1][0] if p + 1 < len(h) else FOREVER
                assert gone > bound, f"#{step} {what} of {a:#x} reads {word:#x}, overwritten at {gone}, behind a FENCE and something from {bound}"
                seen["value changed between two accesses"] += p > before and h[p][2] == 1
                seen["reads the other core's value"] += h[p][2] == 1
                last[a] = linked[a] = p
                if h[p][2] == 1:                          # (an own store may be read before it is written)
                    reads = max(reads, h[p][0])
                if what == "amo":
                    new = x[3] >> 32 * k & 0xFFFF_FFFF
                    assert p + 1 < len(h) and h[p + 1][1:] == (new, 0), f"#{step} amo of {a:#x}: something came between its read and its write"
                    last[a] = p + 1
                    writes = max(writes, h[p + 1][0])
            else:
                assert p > before, tell
                last[a], writes = p, max(writes, h[p][0])
                assert h[p][0] > store_bound, f"#{step} store to {a:#x} is visible at {h[p][0]}, but a device write before the FENCE reached the device at {store_bound}"
        seen[what] += 1
    return seen
