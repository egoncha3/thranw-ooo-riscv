"""Branch predictor vs a cycle-accurate Python model, with recoveries from any
in-flight instruction (not just the oldest), as an out-of-order core would do.

The rest of the suite can't see a wrong recovery: predictions are always
checked, so it only costs cycles. Here every prediction output and the whole
speculative state (history, RAS, checkpoint pointers) is compared each cycle.
"""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

BRANCH, JUMP, RET, CALL = range(4)
DEPTH, CKPTS = 4, 16
M38 = (1 << 38) - 1


def bht_index(pc, ghr):
    return ((pc >> 2) & 0xFF) ^ (((pc >> 1) & 1) << 7) ^ ghr


def sext39(v):
    v &= (1 << 39) - 1
    return v | (((1 << 25) - 1) << 39) if v >> 38 else v


class Model:
    def __init__(self):
        self.btb = {}                       # index -> (tag, off, c, target, kind)
        self.bht = [1] * 256
        self.ghr, self.ras, self.top, self.cnt = 0, [0] * DEPTH, 0, 0
        self.ck = {}                        # full pointer -> state before the group
        self.head = self.tail = 0

    def state(self):
        return self.ghr, self.top, self.cnt, self.ras[self.top]

    def predict(self, pc):
        e = self.btb.get((pc >> 3) & 63)
        if not e or e[0] != (pc >> 9) & 0xFFFFF or e[1] < (pc >> 1) & 3:
            return None
        _, off, c, target, kind = e
        ctr = self.bht[bht_index((pc & ~7) | off << 1, self.ghr)]
        taken = kind != BRANCH or ctr >= 2
        if kind == RET and self.cnt:
            target = self.ras[self.top] << 1
        return taken, off, c, sext39(target), kind

    def push(self, link):
        self.top = (self.top + 1) % DEPTH
        self.ras[self.top] = (link >> 1) & M38
        self.cnt = min(self.cnt + 1, DEPTH)

    def pop(self):
        if self.cnt:
            self.top = (self.top - 1) % DEPTH
            self.cnt -= 1

    def fetch(self, pred, link):
        self.ck[self.tail] = self.state()
        self.tail += 1
        if pred:
            if pred[4] == BRANCH:
                self.ghr = (self.ghr << 1 | pred[0]) & 0xFF
            elif pred[4] == CALL:
                self.push(link)
            elif pred[4] == RET:
                self.pop()

    def train(self, i):
        if i["kind"] == BRANCH:
            x = bht_index(i["pc"], self.ck[i["ck"]][0])
            self.bht[x] = min(self.bht[x] + 1, 3) if i["taken"] else max(self.bht[x] - 1, 0)
        if i["taken"]:
            self.btb[(i["pc"] >> 3) & 63] = ((i["pc"] >> 9) & 0xFFFFF, (i["pc"] >> 1) & 3, i["c"],
                                             i["target"] & ~1, i["kind"])

    def recover(self, i, apply):
        self.ghr, self.top, self.cnt, tos = self.ck[i["ck"]]
        self.ras[self.top] = tos
        if i["after"]:
            self.ghr = (self.ghr << 1) & 0xFF
        if apply:
            if i["kind"] == BRANCH:
                self.ghr = (self.ghr << 1 | i["taken"]) & 0xFF
            elif i["kind"] == CALL:
                self.push(i["pc"] + (2 if i["c"] else 4))
            elif i["kind"] == RET:
                self.pop()
        self.tail = i["ck"] + 1


@cocotb.test()
async def checkpoints_vs_model(dut):
    rng = random.Random(1)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    for s in ("alloc", "spec_valid", "rec_valid", "rec_after", "rec_apply", "rel_valid", "kill_valid",
              "upd_valid", "upd_c", "upd_branch", "upd_jal", "upd_jalr", "upd_taken", "if_pc",
              "spec_link", "rec_ck", "rel_ck", "kill_pc", "upd_pc", "upd_target", "upd_rd",
              "upd_rs1", "upd_ck"):
        getattr(dut, s).value = 0
    dut.rst_n.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1

    m, seen = Model(), Counter()
    # Few blocks, some sharing a BTB entry, so everything collides often
    blocks = [0x8000_0000 + 8 * b for b in range(12)] + \
             [0x8000_0200 + 8 * b for b in range(4)] + [0xFFFF_FFC0_0000_0000 + 8 * b for b in range(12, 16)]
    # each parcel has a fixed instruction kind, so training converges
    # (parcels 0 and 1 are mostly branches: not taken, they leave instructions
    # behind them in the same group)
    kinds = {b + 2 * p: rng.choice([BRANCH] * (9 if p < 2 else 2) + [JUMP, RET, CALL, None])
             for b in blocks for p in range(4)}
    flight = []                             # in-flight instructions, oldest first
    commit_rate = 0.5

    for cyc in range(30000):
        if cyc % 500 == 0:
            commit_rate = rng.choice([0.05, 0.5, 0.9])      # slow phases fill the buffer
        pc = rng.choice(blocks) + 2 * rng.choice([0, 0, 0, 1, 2, 3])
        dut.if_pc.value = pc
        dut.kill_valid.value = 0
        full = m.tail - m.head == CKPTS

        # resolve a random in-flight instruction: train, maybe redirect
        act, redirect, apply = None, False, False
        if flight and rng.random() < 0.6:
            j = rng.randrange(len(flight))
            act = flight[j]
            redirect = rng.random() < 0.3
            apply = redirect and act["kind"] is not None and rng.random() < 0.7
            if redirect:
                seen["recover oldest" if j == 0 else "recover younger"] += 1
                seen["after"] += act["after"]
        cf = act is not None and act["kind"] is not None and (apply or not redirect)
        dut.upd_valid.value = cf
        if act is not None:
            k = act["kind"]
            jalr = k == RET or (k == CALL and rng.random() < 0.5)
            dut.upd_pc.value, dut.upd_c.value = act["pc"], act["c"]
            dut.upd_branch.value = k == BRANCH
            dut.upd_jal.value, dut.upd_jalr.value = k in (JUMP, CALL) and not jalr, jalr
            dut.upd_taken.value, dut.upd_target.value = act["taken"], act["target"]
            dut.upd_rd.value = rng.choice([1, 5]) if k == CALL else 0
            dut.upd_rs1.value = rng.choice([1, 5]) if k == RET else rng.choice([1, 9]) if k == CALL else 9
            dut.upd_ck.value = act["ck"] % CKPTS
            dut.rec_ck.value, dut.rec_after.value = act["ck"] % CKPTS, act["after"]
        dut.rec_valid.value, dut.rec_apply.value = redirect, apply

        # commit the oldest instruction: its checkpoint is the oldest needed
        rel = None
        if flight and rng.random() < commit_rate:
            rel = flight[0]
            dut.rel_ck.value = rel["ck"] % CKPTS
        dut.rel_valid.value = rel is not None

        fetch = not full and not redirect and rng.random() < 0.8
        follows = rng.random() < 0.95       # else: a fault parcel or 2nd half of a straddler
        dut.alloc.value, dut.spec_valid.value = fetch, fetch and follows
        pred = m.predict(pc)
        link = (pc & ~7) + (2 * pred[1] + (2 if pred[2] else 4) if pred else 0)
        dut.spec_link.value = link
        await ReadOnly()

        # ---- outputs
        want = (pred[0], pred[1], pred[2], pred[3], not pred[0]) if pred else (0, None, None, None, 0)
        got = (int(dut.pred_taken.value), int(dut.pred_off.value), int(dut.pred_c.value),
               int(dut.pred_target.value), int(dut.pred_nt.value))
        if pred is None or not pred[0]:
            want, got = (want[0], want[4]), (got[0], got[4])
        assert got == tuple(int(x) for x in want), f"cycle {cyc}: pc={pc:#x} DUT {got} model {want}"
        assert int(dut.ck_full.value) == full, f"cycle {cyc}: ck_full"
        assert int(dut.ck_id.value) == m.tail % CKPTS, f"cycle {cyc}: ck_id"
        seen["full"] += full

        # ---- model step
        if redirect:
            m.recover(act, apply)
            flight = flight[:flight.index(act) + 1]
        elif fetch:
            ck = m.tail
            m.fetch(pred if follows else None, link)
            nt = follows and pred is not None and not pred[0]
            for p in range((pc >> 1) & 3, 4):
                if follows and pred and pred[0] and p > pred[1]:
                    break                   # the group ends at a predicted-taken one
                a = (pc & ~7) + 2 * p
                k = kinds[a]
                flight.append({"pc": a, "ck": ck, "after": nt and p > pred[1], "kind": k,
                               "c": rng.random() < 0.5, "target": rng.choice(blocks) + 2 * rng.randrange(4),
                               "taken": k is not None and (k != BRANCH or rng.random() < 0.3)})
        if cf:
            m.train(act)
        if rel is not None:
            m.head = rel["ck"]
            flight.remove(rel)

        await RisingEdge(dut.clk)
        await ReadOnly()
        ras = int(dut.ras.value)
        got = (int(dut.ghr.value), int(dut.top.value), int(dut.cnt.value),
               [ras >> (38 * i) & M38 for i in range(DEPTH)],
               int(dut.ck_head.value), int(dut.ck_tail.value))
        want = (m.ghr, m.top, m.cnt, m.ras, m.head % 32, m.tail % 32)
        assert got == want, f"cycle {cyc}: state\n DUT   {got}\n model {want}"
        await FallingEdge(dut.clk)

    dut._log.info("coverage: %s", dict(seen))
    for what in ("recover oldest", "recover younger", "after", "full"):
        assert seen[what] > 200, f"{what} hardly exercised: {seen}"
