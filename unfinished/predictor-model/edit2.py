def ed(p,*prs):
    t=open(p).read()
    for o,n in prs:
        assert t.count(o)==1,(p,t.count(o),o[:90]); t=t.replace(o,n)
    open(p,'w').write(t)
ed('tests/unit/tb_bpu.py',
("""speculative state (history, RAS, checkpoint pointers) is compared each cycle.
""","""speculative state (history, RAS, checkpoint pointers) is compared each cycle.
""") ,
("""M38 = (1 << 38) - 1


def bht_index(pc, ghr):
    return ((pc >> 2) & 0xFF) ^ (((pc >> 1) & 1) << 7) ^ ghr
""","""SETS, DIR, ITT, GHR, PATH = 128, 1024, 64, 0xFFF, 3
M38 = (1 << 38) - 1


def itt_index(pc, ghr):
    b = pc >> 3
    return (b ^ ghr ^ (ghr >> 6)) % ITT, (b ^ (ghr >> 2)) & 0xFF


def count(ctr, up):
    return min(ctr + 1, 3) if up else max(ctr - 1, 0)
"""),
("""        self.btb = {}                       # index -> (tag, off, c, target, kind)
        self.bht = [1] * 256
""","""        self.btb = {}                       # (set, way) -> (tag, off, c, target, kind, indirect)
        self.mru = [0] * SETS
        self.bim, self.gsh, self.cho = ([[1] * DIR for _ in range(2)] for _ in range(3))
        self.itt = {}                       # index -> (tag, target)
"""),
("""        e = self.btb.get((pc >> 3) & 63)
        if not e or e[0] != (pc >> 9) & 0xFFFFF or e[1] < (pc >> 1) & 3:
            return None
        _, off, c, target, kind = e
        ctr = self.bht[bht_index((pc & ~7) | off << 1, self.ghr)]
        taken = kind != BRANCH or ctr >= 2
        if kind == RET and self.cnt:
            target = self.ras[self.top] << 1
        return taken, off, c, sext39(target), kind
""","""        \"\"\"(taken, offset, c, target, kind, history after the group), or None.\"\"\"
        block, known = pc >> 3, []
        for w in range(2):
            e = self.btb.get((block % SETS, w))
            if e and e[0] == (block >> 7) & 0xFFFFF and e[1] >= (pc >> 1) & 3:
                x = block % DIR
                table = self.gsh[w][x ^ self.ghr % DIR] if self.cho[w][x] >= 2 else self.bim[w][x]
                known.append((e[1], e, e[4] != BRANCH or table >= 2))
        known.sort(key=lambda t: t[0])
        nt = None                           # first branch predicted not taken
        for off, (_, _, c, target, kind, ind), taken in known:
            if not taken:
                nt = nt or (False, off, c, 0, BRANCH, self.ghr << 1 & GHR)
                continue
            if kind == RET and self.cnt:
                target = self.ras[self.top] << 1
            if ind:
                x, tag = itt_index(pc, self.ghr)
                if self.itt.get(x, (None,))[0] == tag:
                    target = self.itt[x][1]
            ghr = self.ghr
            if kind == BRANCH:
                ghr = ghr << 1 | 1
            elif ind:
                ghr = ghr << PATH | (target >> 2) % (1 << PATH)
            elif nt:
                ghr = ghr << 1
            return True, off, c, sext39(target), kind, ghr & GHR
        return nt
"""),
("""            if pred[4] == BRANCH:
                self.ghr = (self.ghr << 1 | pred[0]) & 0xFF
            elif pred[4] == CALL:
""","""            self.ghr = pred[5]
            if pred[4] == CALL:
"""),
("""        if i["kind"] == BRANCH:
            x = bht_index(i["pc"], self.ck[i["ck"]][0])
            self.bht[x] = min(self.bht[x] + 1, 3) if i["taken"] else max(self.bht[x] - 1, 0)
        if i["taken"]:
            self.btb[(i["pc"] >> 3) & 63] = ((i["pc"] >> 9) & 0xFFFFF, (i["pc"] >> 1) & 3, i["c"],
                                             i["target"] & ~1, i["kind"])
""","""        block, ghr, taken = i["pc"] >> 3, self.ck[i["ck"]][0], i["taken"]
        s, me = block % SETS, ((block >> 7) & 0xFFFFF, (i["pc"] >> 1) & 3)
        ways = [self.btb.get((s, w)) for w in range(2)]
        way = next((w for w in range(2) if ways[w] and ways[w][:2] == me), None)
        if way is None:
            if not taken:
                return "unknown"
            way = 0 if not ways[0] else 1 if not ways[1] else 1 - self.mru[s]
        self.mru[s] = way
        if i["kind"] == BRANCH:
            x = block % DIR
            b, g = self.bim[way][x], self.gsh[way][x ^ ghr % DIR]
            if (b >= 2) != (g >= 2):
                self.cho[way][x] = count(self.cho[way][x], (g >= 2) == taken)
            self.bim[way][x], self.gsh[way][x ^ ghr % DIR] = count(b, taken), count(g, taken)
        if i["ind"]:
            x, tag = itt_index(i["pc"], ghr)
            self.itt[x] = tag, i["target"] & ~1
        if taken:
            self.btb[s, way] = (*me, i["c"], i["target"] & ~1, i["kind"], i["ind"])
        return "both ways" if all(ways) and ways[0][0] == ways[1][0] else "known"

    def kill(self, pc):
        for w in range(2):
            self.btb.pop(((pc >> 3) % SETS, w), None)
"""),
("""        if i["after"]:
            self.ghr = (self.ghr << 1) & 0xFF
        if apply:
            if i["kind"] == BRANCH:
                self.ghr = (self.ghr << 1 | i["taken"]) & 0xFF
            elif i["kind"] == CALL:
""","""        if apply and i["kind"] == BRANCH:
            self.ghr = (self.ghr << 1 | i["taken"]) & GHR
        elif apply and i["ind"]:
            self.ghr = (self.ghr << PATH | (i["target"] >> 2) % (1 << PATH)) & GHR
        elif i["after"]:
            self.ghr = (self.ghr << 1) & GHR
        if apply:
            if i["kind"] == CALL:
"""),
("             [0x8000_0200 + 8 * b for b in range(4)] +","             [0x8000_0400 * n + 8 * b for n in (1, 2) for b in range(4)] +"),
("        dut.kill_valid.value = 0\n        full","        kill = rng.choice(blocks) + 2 * rng.randrange(4) if rng.random() < 0.01 else None\n        dut.kill_valid.value, dut.kill_pc.value = kill is not None, kill or 0\n        full"),
("            jalr = k == RET or (k == CALL and rng.random() < 0.5)\n","            jalr = k == RET or act[\"ind\"]\n"),
("            nt = follows and pred is not None and not pred[0]\n","            nt = follows and pred is not None and not pred[0]\n            seen[\"group \" + (\"nothing\" if not pred else \"taken\" if pred[0] else \"not taken\")] += 1\n"),
("""                k = kinds[a]
""","""                k, ind = kinds[a]
"""),
("""                flight.append({"pc": a, "ck": ck, "after": nt and p > pred[1], "kind": k,
""","""                flight.append({"pc": a, "ck": ck, "after": nt and p > pred[1], "kind": k, "ind": ind,
"""),
("            m.train(act)\n","            seen[\"train \" + m.train(act)] += 1\n            seen[\"indirect\"] += act[\"ind\"]\n        if kill is not None:\n            m.kill(kill)\n"),
("""    kinds = {b + 2 * p: rng.choice([BRANCH] * (9 if p < 2 else 2) + [JUMP, RET, CALL, None])
             for b in blocks for p in range(4)}
""","""    kinds = {b + 2 * p: rng.choice([(BRANCH, False)] * (9 if p < 2 else 2) + [(RET, False), (None, False)] +
                                   [(k, i) for k in (JUMP, CALL) for i in (False, True)])
             for b in blocks for p in range(4)}
"""),
("""    for what in ("recover oldest", "recover younger", "after", "full"):
""","""    for what in ("recover oldest", "recover younger", "after", "full", "train both ways", "train unknown",
                 "indirect", "group taken", "group not taken"):
"""),
)
ed('tests/common/bp_monitor.py',
("RAS_DEPTH = 4\n","RAS_DEPTH = 4\nGHR, PATH = 0xFFF, 3                                     # history: 12 bits, 3 per indirect jump\n"),
("        = (kind, taken, rd, rs1) if it was a mispredicted jump or branch.\"\"\"","        = (kind, taken, rd, rs1, target) if it was a mispredicted jump or branch.\"\"\""),
("""        if after:
            ghr = (ghr << 1) & 0xFF
        if jump:
            kind, taken, rd, rs1 = jump
            if kind == "branch":
                ghr = (ghr << 1 | taken) & 0xFF
                seen["branch outcome"] += 1
            elif rd in (1, 5):
""","""        kind, taken, rd, rs1, target = jump or (None,) * 5
        indirect = kind == "jalr" and (rd in (1, 5) or rs1 not in (1, 5))
        if kind == "branch":                             # (one bit per group: replaces "after")
            ghr = (ghr << 1 | taken) & GHR
        elif indirect:
            ghr = (ghr << PATH | (target >> 2) % (1 << PATH)) & GHR
            seen["indirect"] += 1
        elif after:
            ghr = (ghr << 1) & GHR
        if jump:
            if kind == "branch":
                seen["branch outcome"] += 1
            elif rd in (1, 5):
"""),
("""        follows = i(b.hit) and not i(f.pend) and i(f.f_fault) == 0
        nt = i(b.pred_off) if follows and not i(b.pred_taken) else None
""","""        taken = i(b.pred_taken)
        follows = (taken or i(b.pred_nt)) and not i(f.pend) and i(f.f_fault) == 0
        nt = i(b.pred_off) if follows and not taken else None
"""),
("""            if kind == 0:
                ghr = (ghr << 1 | i(b.pred_taken)) & 0xFF
            elif kind == 2 and cnt:
""","""            if kind == 0:
                ghr = (ghr << 1 | taken) & GHR
            elif i(b.ind):
                ghr = (ghr << PATH | (i(b.pred_target) >> 2) % (1 << PATH)) & GHR
            elif i(b.nt_before):                         # the other way's branch, before this jump
                ghr = (ghr << 1) & GHR
            if kind == 0:
                pass
            elif kind == 2 and cnt:
"""),
("                jump = kind and (kind, i(core.jump_taken), i(core.ex0_rd), i(core.ex0_rs1))","                jump = kind and (kind, i(core.jump_taken), i(core.ex0_rd), i(core.ex0_rs1), i(core.jump_target))"),
)
