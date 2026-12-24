"""rv64_axi_halt: a master with requests at random times is stopped and released at random moments."""

import random
from collections import Counter

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly


@cocotb.test()
async def random_stops(dut):
    rng, seen = random.Random(3), Counter()
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    names = ("aw", "ar")
    for s in ("rst_n", "stop", "s_awvalid", "s_arvalid", "m_awready", "m_arready", "b_go", "r_end"):
        getattr(dut, s).value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    stop, want, held, n = 0, dict.fromkeys(names, 0), dict.fromkeys(names, 0), dict.fromkeys(names, 0)
    for t in range(40_000):
        if rng.random() < .05:
            stop ^= 1
        p = (.1, .5, .9)[t // 500 % 3]
        dut.stop.value = stop
        ready, end = {}, {}
        for c in names:
            want[c] = want[c] or (n[c] < 16 and rng.random() < .5)
            ready[c] = rng.random() < p
            end[c] = n[c] > 0 and rng.random() < .3
            getattr(dut, f"s_{c}valid").value = want[c]
            getattr(dut, f"m_{c}ready").value = ready[c]
        dut.b_go.value, dut.r_end.value = end["aw"], end["ar"]
        await ReadOnly()
        idle = stop and not any(held.values()) and not any(n.values())
        assert int(dut.idle.value) == idle, f"clock {t}: idle should be {idle}: {n}, {held}"
        seen["idle"] += idle
        for c in names:
            go = want[c] and (not stop or held[c])          # what was offered stays, nothing new goes through
            assert int(getattr(dut, f"m_{c}valid").value) == go, f"clock {t}: {c}valid should be {go}"
            assert int(getattr(dut, f"s_{c}ready").value) == (ready[c] and (not stop or held[c])), f"clock {t}: {c}ready"
            seen[c, "held while stopped"] += bool(stop and held[c])
            seen[c, "stopped"] += bool(want[c] and not go)
            took = go and ready[c]
            held[c] = go and not took
            want[c] = want[c] and not took
            n[c] += took - end[c]
        await FallingEdge(dut.clk)
    for what in ("idle", *((c, w) for c in names for w in ("held while stopped", "stopped"))):
        assert seen[what] >= 100, (what, dict(seen))
