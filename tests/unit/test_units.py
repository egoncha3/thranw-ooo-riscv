"""pytest launcher for the module-level cocotb unit tests."""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))

import sim  # noqa: E402

UNITS = [                                   # (toplevel, module, test filter)
    ("rv64_alu", "tb_alu", None),
    ("rv64_regfile", "tb_regfile", None),
    ("rv64_ooo_prf", "tb_ooo_prf", None),
    ("rv64_decode_tb", "tb_decode", None),
    ("rv64_lsu", "tb_lsu", None),
    ("rv64_branch_unit", "tb_branch", None),
    ("rv64_mul", "tb_muldiv", "mul_all_ops"),
    ("rv64_div", "tb_muldiv", "div_all_ops"),
    ("rv64_rvc_expand", "tb_rvc", None),
    ("rv64_fpu", "tb_fpu", "fpu_all_ops"),
    ("rv64_fdivsqrt", "tb_fpu", "fdivsqrt_"),
    ("rv64_bpu", "tb_bpu", None),
    ("rv64_biu", "tb_biu", None),
    ("rv64_dpf", "tb_dpf", None),
    ("rv64_ptw", "tb_ptw", None),
    ("rv64_tlb", "tb_tlb", None),
    ("rv64_itlb2", "tb_itlb2", None),
    ("rv64_uart", "tb_uart", None),
    ("rv64_plic", "tb_plic", None),
]


@pytest.mark.parametrize("toplevel,module,flt", UNITS, ids=[u[0] for u in UNITS])
def test_unit(toplevel, module, flt):
    sim.run_test(toplevel, module, sim.BUILD / "unit" / toplevel, test_filter=flt)


def test_bpu_small_tables():
    """The same comparison with the predictor's smallest tables: nearly everything collides."""
    sim.run_test("rv64_bpu", "tb_bpu", sim.BUILD / "unit" / "rv64_bpu_small",
                 params=(("BTB_SETS", 16), ("STAMP_UNIT", 3), ("BIM_ENTRIES", 16), ("TAGE_ENTRIES", 16),
                         ("ITT_ENTRIES", 8), ("RAS_DEPTH", 4), ("CKPTS", 8)))


def test_rvc_expand_with_fp():
    """The same exhaustive check with the compressed FP loads and stores."""
    sim.run_test("rv64_rvc_expand", "tb_rvc", sim.BUILD / "unit" / "rv64_rvc_expand_fp",
                 extra_env={"RVC_FPU": "1"}, params=(("FPU", 1),))


L2_RUNS = {                                 # (cache, memory latency: random up to, fixed; what can't happen)
    "slow": (dict(L2_KB=1), 0, 30, ["miss waits: no free MSHR"]),
    "random": (dict(L2_KB=4), 6, 0, ["miss waits: no free MSHR", "read takes over a prefetch"]),
    "both": (dict(L2_KB=1), 15, 20, []),
    "8ways": (dict(L2_KB=4, L2_WAYS=8), 3, 25, ["miss waits: no free MSHR", "read takes over a prefetch"]),
    "fast": (dict(L2_KB=1, L2_PF=0), 0, 0, ["prefetch starts", "prefetch: line already there", "prefetch dropped", "read takes over a prefetch",
                                            "miss waits: write-back queue full", "miss waits: no free MSHR", "first read of a prefetched line",
                                            "prefetch stops at the end of 4 KiB", "a second prefetch job waits"]),
    "none": (dict(L2_KB=0), 6, 10, []),
}


@pytest.mark.parametrize("name", L2_RUNS)
def test_l2(name):
    """Random traffic of a core and a device through the second-level cache, against a model."""
    params, maxlat, minlat, never = L2_RUNS[name]
    sim.run_test("rv64_l2_tb", "tb_l2", sim.BUILD / "unit" / f"l2_{name}", test_filter="l2_random", params=tuple(params.items()),
                 plusargs=[f"+mem_maxlat={maxlat}", f"+mem_minlat={minlat}", "+mem_seed=5"], extra_env={"TB_L2_CASES": ";".join(never)})


def test_l2_timing():
    """What a hit and a miss cost."""
    sim.run_test("rv64_l2_tb", "tb_l2", sim.BUILD / "unit" / "l2_timing", test_filter="l2_timing|l2_write_beside_misses|l2_read_after_write|l2_device", params=(("L2_KB", 4), ("L2_PF", 0)),
                 plusargs=["+mem_maxlat=0", "+mem_minlat=30"])
