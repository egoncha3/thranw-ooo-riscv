"""Counts how often the corner cases of the second-level cache (rv64_l2) happen, so that a test
can assert that it reaches them, and checks what must hold in every cycle."""

from __future__ import annotations

from collections import Counter

from cocotb.triggers import ReadOnly, RisingEdge

READ, WRITE, FETCH = 0, 1, 2
CASES = ["read hit", "write hit", "read miss", "whole line written without reading it", "part of a line written: line fetched first",
         "dirty victim", "prefetch starts", "prefetch: line already there", "prefetch dropped", "first read of a prefetched line",
         "prefetch stops at the end of 4 KiB", "a second prefetch job waits", "read takes over a prefetch",
         "read waits for a line on its way", "read waits for a write to its line", "miss waits for the write-back of its line",
         "miss waits: write-back queue full", "miss waits: no free MSHR", "miss waits: way being filled", "write waits",
         "younger read goes first", "hit under a miss", "several misses in flight", "output queue used", "beat of a miss waits for a hit",
         "beat of a hit waits for a miss", "beat from memory waits for the write port", "read of part of a line, hit",
         "read of part of a line, miss", "writes first", "read waits for a doubleword being written", "read waits for the last beat of a refill", "read queue full", "write queue full"]


async def monitor(dut, u, seen: Counter) -> None:
    def i(h):
        return int(h.value)

    ways = len(u.hit_w)
    unread: set[int] = set()                      # prefetched lines that nobody has read yet
    jobs: list[list[int]] = []                    # prefetch jobs: their lines (one under way, one waiting)
    score, short = 255, False                     # are prefetched lines read? If not, a miss fetches only one
    raced = 0                                     # ways in which the last cycle wrote what it read
    prefetch = None                               # what the operation just decided should start
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if not i(dut.rst_n) or i(u.init):
            continue
        ms, n_ms = i(u.ms_v), bin(i(u.ms_v)).count("1")
        seen["several misses in flight"] += n_ms > 1
        seen["output queue used"] += i(u.of_n) > 0
        assert i(u.of_n) <= 8, "output queue overflows"
        assert not (i(u.of_push) and i(u.of_n) == 8), "output queue overflows"
        fill, hit = i(u.fr_v) and i(u.fr_out), i(u.h_v)
        seen["beat of a miss waits for a hit"] += fill and hit and i(u.o_ld) and not i(u.o_fill)
        seen["beat of a hit waits for a miss"] += hit and i(u.o_fill)
        seen["beat from memory waits for the write port"] += i(u.fr_v) and i(u.wr_v)
        seen["read queue full"] += i(u.rq_n) == 4 and i(u.s_arvalid)
        seen["write queue full"] += i(u.s_awvalid) and not i(u.s_awready)
        seen["younger read goes first"] += i(u.start) and i(u.st_kind) == READ and i(u.rq_sel) > 0
        # no beat may have been read in the cycle in which it was written
        assert not (i(u.b_read) and raced & i(u.b_way)), "a doubleword was read while it was being written"
        raced = i(u.dw_en) if i(u.dw_addr) == i(u.rd_idx) * 4 + i(u.rd_beat) else 0
        waits = i(u.behind) and i(u.ph) == 0 and i(u.can_rd) and i(u.st_kind) == READ
        seen["read waits for the last beat of a refill"] += waits and not i(u.wr_v)
        if i(u.start) and i(u.st_kind) == FETCH:
            assert jobs and i(u.st_line) == jobs[0][0], f"prefetches line {i(u.st_line):#x}, wanted {jobs}"
            jobs[0].pop(0)
            if not jobs[0]:
                jobs.pop(0)
        else:
            assert bool(i(u.pf_v)) == bool(jobs), "a prefetch job got lost"
        seen["read waits for a doubleword being written"] += i(u.behind) and i(u.ph) == 0 and i(u.can_rd) and i(u.st_kind) == READ
        seen["writes first"] += i(u.start) and i(u.st_kind) == WRITE and i(u.w_first)
        if not i(u.dec):                                      # (the cycle after a decision: what gets prefetched)
            n, at = i(u.pa_n), i(u.pa_at)
            assert [at + k for k in range(n)] == (prefetch or []), f"prefetches {n} lines from {at}, not {prefetch}"
            seen["a second prefetch job waits"] += i(u.pf_v) and n > 0
            if prefetch:
                jobs = jobs[:1] + [[i(u.line_q) // 128 * 128 + x for x in prefetch]]
            prefetch = None
            continue
        # ------------------------------------------------------ an operation is decided
        kind, h = i(u.op_kind), i(u.hit_w)
        assert bin(h).count("1") <= 1, f"line in two of {ways} ways"
        coming, in_eq, in_wq, free = (i(x) for x in (u.coming, u.in_eq, u.in_wq, u.free))
        assert not coming or h, "a line on its way has no tag"
        assert bin(i(u.ms_same)).count("1") <= 1, "a line is fetched twice"
        go_hit, go_miss = i(u.go_hit), i(u.go_miss)
        victims = [i(u.tag_q) >> k * (len(u.tag_q) // ways) for k in range(ways)]
        dirty = victims[i(u.vic)] >> len(u.vic_tag) & 1
        assert bool(i(u.go_evict)) == bool(go_miss and dirty), "written back without need, or not at all"
        part = kind == READ and i(u.op_len) != 3
        first = i(u.first_use)
        seen["first read of a prefetched line"] += first
        line = i(u.op_line)
        if (go_hit or i(u.go_join)) and kind == READ:
            assert bool(first) == (line in unread), f"line {32 * line:#x}: first read of a prefetched line? {first}"
        if go_miss and kind == FETCH:
            unread.add(line)
        elif go_hit and kind != FETCH or go_miss or i(u.go_join):
            unread.discard(line)
        ahead = u.PREFETCH.value.to_unsigned()
        if kind == READ and ahead and (first or go_miss):
            at = line % 128                                   # (128 lines are 4 KiB)
            few = ahead > 1 and score < 128
            want = [at + ahead] if first else [at + k for k in range(1, (1 if few else ahead) + 1)]
            if go_miss:
                seen["few lines get read: one ahead"] += few
                seen["more get read again: all ahead"] += short and not few
                short = few
            prefetch = [x for x in want if x < 128]
            seen["prefetch stops at the end of 4 KiB"] += len(prefetch) < len(want)
        if first:
            score = min(255, score + u.PF_GOOD.value.to_unsigned())
        elif go_miss and kind == FETCH:
            score = max(0, score - 1)
        assert not (first and i(u.vic_dirty) and h & i(u.vic_w)), "a prefetched line is dirty before it is used"
        seen["dirty victim"] += i(u.go_evict)
        if kind == READ:
            seen["read hit"] += go_hit
            seen["hit under a miss"] += go_hit and ms != 0
            seen["read miss"] += go_miss
            seen["read of part of a line, hit"] += go_hit and part
            seen["read of part of a line, miss"] += go_miss and part
            seen["read takes over a prefetch"] += i(u.go_join)
            seen["read waits for a line on its way"] += coming and not i(u.go_join) and not in_wq
            seen["read waits for a write to its line"] += in_wq
        elif kind == WRITE:
            seen["write hit"] += go_hit
            seen["whole line written without reading it"] += go_miss and i(u.op_full)
            seen["whole line written while all MSHRs are taken"] += go_miss and i(u.op_full) and i(u.ms_full)
            seen["part of a line written: line fetched first"] += go_miss and not i(u.op_full)
            seen["write waits"] += i(u.retry) and not go_miss
        else:
            seen["prefetch starts"] += go_miss
            seen["prefetch: line already there"] += bool(h)
            seen["prefetch dropped"] += not h and not go_miss
        if not h and not free and not (kind == READ and in_wq):
            seen["miss waits for the write-back of its line"] += in_eq
            seen["miss waits: write-back queue full"] += i(u.vic_dirty) and (i(u.eq_a) - i(u.eq_b)) % 8 == 4
            seen["miss waits: no free MSHR"] += i(u.ms_full) and not i(u.op_full)
            seen["miss waits: way being filled"] += i(u.ms_clash) != 0
