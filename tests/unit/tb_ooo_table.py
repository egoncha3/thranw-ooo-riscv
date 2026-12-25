"""Unit test: rv64_ooo_table against a list. Up to W consecutive entries are written, from any
place (around the end, too), and every read port reads on its own."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly


@cocotb.test()
async def table_vs_list(dut):
    rng = random.Random(1)
    rob, w, dw, nr = (int(getattr(dut, n).value) for n in ("ROB", "W", "DW", "NR"))
    rw = rob.bit_length() - 1
    pack = lambda v, bits: sum(x << bits * i for i, x in enumerate(v))  # noqa: E731
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    held, tail, wraps = [None] * rob, 0, 0
    await FallingEdge(dut.clk)
    for _ in range(4000):
        n = rng.randrange(w + 1)                           # (dispatch: always the first ones)
        if rng.random() < 0.05:
            tail = rng.randrange(rob)                      # after a redirect
        data = [rng.getrandbits(dw) for _ in range(w)]     # of all, written or not
        ra = [rng.randrange(rob) for _ in range(nr)]
        dut.we.value, dut.wa.value, dut.wd.value, dut.ra.value = (1 << n) - 1, tail, pack(data, dw), pack(ra, rw)
        await ReadOnly()
        got = str(dut.rd.value)[::-1]
        for r, a in enumerate(ra):
            if held[a] is not None:
                assert int(got[dw * r:][:dw][::-1], 2) == held[a], f"port {r}, entry {a}"
        await FallingEdge(dut.clk)
        for k in range(n):
            held[(tail + k) % rob] = data[k]
        wraps += tail + n > rob
        tail = (tail + n) % rob
    assert None not in held and wraps > 100
