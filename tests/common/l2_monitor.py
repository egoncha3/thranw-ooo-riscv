"""Counts how often the corner cases of the second-level cache (rv64_l2) happen, so that a test
can assert that it reaches them, and checks what must hold in every cycle."""

from __future__ import annotations

from collections import Counter

from cocotb.triggers import ReadOnly, RisingEdge

READ, WRITE, FETCH = 0, 1, 2
CASES = ["read hit", "write hit", "read miss", "whole line written without reading it", "part of a line written: line fetched first",
         "dirty victim", "prefetch starts", "prefetch: line already there", "prefetch dropped", "read takes over a prefetch",
         "read waits for a line on its way", "read waits for a write to its line", "miss waits for the write-back of its line",
         "miss waits: write-back queue full", "miss waits: no free MSHR", "miss waits: way being filled", "write waits",
         "younger read goes first", "hit under a miss", "several misses in flight", "output queue used", "beat of a miss waits for a hit",
         "beat of a hit waits for a miss", "beat from memory waits for the write port", "read of part of a line, hit",
         "read of part of a line, miss", "writes first", "read waits for a doubleword being written", "read queue full", "write queue full"]


async def monitor(dut, u, seen: Counter) -> None:
    def i(h):
        return int(h.value)

    ways = len(u.hit_w)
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
        seen["read waits for a doubleword being written"] += i(u.behind) and i(u.ph) == 0 and i(u.can_rd) and i(u.st_kind) == READ
        seen["writes first"] += i(u.start) and i(u.st_kind) == WRITE and i(u.w_first)
        if not i(u.dec):
            continue
        # ------------------------------------------------------ an operation is decided
        kind, h = i(u.op_kind), i(u.hit_w)
        assert bin(h).count("1") <= 1, f"line in two of {ways} ways"
        coming, in_eq, in_wq, free = (i(x) for x in (u.coming, u.in_eq, u.in_wq, u.free))
        assert not coming or h, "a line on its way has no tag"
        assert bin(i(u.ms_same)).count("1") <= 1, "a line is fetched twice"
        go_hit, go_miss = i(u.go_hit), i(u.go_miss)
        part = kind == READ and i(u.op_len) != 3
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
