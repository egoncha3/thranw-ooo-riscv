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
    ("rv64_ldfmt", "tb_ldfmt", None),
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
    ("rv64_itlb2", "tb_itlb2", None),
    ("rv64_tlb", "tb_tlb", None),
    ("rv64_uart", "tb_uart", None),
    ("rv64_plic", "tb_plic", None),
    ("rv64_clint", "tb_clint", None),
    ("rv64_hub", "tb_hub", None),
]


@pytest.mark.parametrize("toplevel,module,flt", UNITS, ids=[u[0] for u in UNITS])
def test_unit(toplevel, module, flt):
    sim.run_test(toplevel, module, sim.BUILD / "unit" / toplevel, test_filter=flt)


BPU_SMALL = (("BTB_SETS", 16), ("STAMP_UNIT", 3), ("BIM_ENTRIES", 16), ("TAGE_ENTRIES", 16),
             ("ITT_ENTRIES", 8), ("RAS_DEPTH", 4), ("CKPTS", 8))


@pytest.mark.parametrize("params", [BPU_SMALL, (("HB", 2),), (*BPU_SMALL, ("HB", 2))], ids=["small", "16byte", "16byte_small"])
def test_bpu_sizes(params):
    """The same comparison with the predictor's smallest tables, where nearly everything collides, and for
    fetch blocks of 16 bytes (the out-of-order core)."""
    sim.run_test("rv64_bpu", "tb_bpu", sim.BUILD / "unit" / ("rv64_bpu_" + "_".join(str(v) for _, v in params)), params=params)


ICACHES = [dict(WAYS=8, FB=16, PAGES=9), dict(WAYS=4, FB=16, PAGES=2), dict(WAYS=4, FB=8), dict(WAYS=2, SETS=64, FB=8)]


@pytest.mark.parametrize("params", ICACHES, ids=lambda p: f"{p['WAYS']}way_{p['FB']}byte")
def test_icache(params):
    """Instruction cache: contents, victims (tree pseudo-LRU), refills and FENCE.I against a model."""
    sim.run_test("rv64_icache", "tb_icache", sim.BUILD / "unit" / f"rv64_icache_{params['WAYS']}_{params['FB']}",
                 params=tuple(params.items()))


OOO_TABLES = [dict(W=3, ROB=32, DW=13, NR=5), dict(W=3, ROB=16, DW=70, NR=1), dict(W=2, ROB=8, DW=5, NR=3)]


@pytest.mark.parametrize("params", OOO_TABLES, ids=lambda p: f"{p['W']}x{p['ROB']}")
def test_ooo_table(params):
    sim.run_test("rv64_ooo_table", "tb_ooo_table", sim.BUILD / "unit" / f"rv64_ooo_table_{params['W']}_{params['ROB']}",
                 params=tuple(params.items()))


def test_rvc_expand_with_fp():
    """The same exhaustive check with the compressed FP loads and stores."""
    sim.run_test("rv64_rvc_expand", "tb_rvc", sim.BUILD / "unit" / "rv64_rvc_expand_fp",
                 extra_env={"RVC_FPU": "1"}, params=(("FPU", 1),))


@pytest.mark.parametrize("unit", ["plic", "clint"])
def test_two_harts(unit):
    sim.run_test(f"rv64_{unit}", f"tb_{unit}", sim.BUILD / "unit" / f"rv64_{unit}_2", params=(("HARTS", 2),), extra_env={"HARTS": "2"})


@pytest.mark.parametrize("hart", [0, 1])
def test_hart_id(hart):
    sim.run_test("rv64_csr", "tb_hartid", sim.BUILD / "unit" / f"rv64_csr_{hart}", params=(("HARTID", hart),), extra_env={"HART": str(hart)})


@pytest.mark.parametrize("seed", [2, 4, 5])
def test_hub_more(seed):
    sim.run_test("rv64_hub", "tb_hub", sim.BUILD / "unit" / f"rv64_hub_seed{seed}", extra_env={"SEED": str(seed)})


@pytest.mark.parametrize("kb,maxlat,minlat", [(1, 0, 0), (4, 6, 20), (64, 15, 5)])
def test_hub_with_l2(kb, maxlat, minlat):
    """The real second-level cache behind the hub."""
    sim.run_test("rv64_hub_tb", "tb_hub", sim.BUILD / "unit" / f"rv64_hub_l2_{kb}", params=(("L2_KB", kb),), extra_env={"HUB_L2": "1"},
                 plusargs=[f"+mem_maxlat={maxlat}", f"+mem_minlat={minlat}", "+mem_seed=5"])


@pytest.mark.parametrize("kb,maxlat,minlat", [(1, 0, 0), (4, 6, 20)])
def test_hub_with_ports(kb, maxlat, minlat):
    """All of it: rv64_biu, crossbar and rv64_hub_port of two cores, hub, cache with 5-bit IDs."""
    sim.run_test("rv64_hub_port_tb", "tb_hub", sim.BUILD / "unit" / f"rv64_hub_port_{kb}", params=(("L2_KB", kb),), extra_env={"HUB_L2": "port"},
                 plusargs=[f"+mem_maxlat={maxlat}", f"+mem_minlat={minlat}", "+mem_seed=5"])


DCACHE2 = {"5": (0, 0, 0), "6": (0, 0, 0), "8": (0, 0, 0), "13": (0, 0, 0), "l2": (4, 6, 20), "l2_fast": (64, 0, 0)}


@pytest.mark.parametrize("name", DCACHE2)
def test_two_dcaches(name):
    """Two real D$s, kept coherent by the hub."""
    kb, maxlat, minlat = DCACHE2[name]
    sim.run_test("rv64_dcache2_tb", "tb_dcache2", sim.BUILD / "unit" / f"dcache2_{name}", params=(("L2_KB", kb),),
                 extra_env={"HUB_L2": "1" if kb else "", "SEED": name if name.isdigit() else "1"},
                 plusargs=[f"+mem_maxlat={maxlat}", f"+mem_minlat={minlat}", "+mem_seed=5"])


def test_two_dcaches_full_queues():
    """Writes take 100 cycles each: the write-back queues are nearly always full."""
    sim.run_test("rv64_dcache2_tb", "tb_dcache2", sim.BUILD / "unit" / "dcache2_full", params=(("L2_KB", 0),),
                 extra_env={"HUB_L2": "", "SEED": "7", "MODE": "slow writes", "PATIENCE": "10000"})


# What the D$ models must do for the hub to work (tb_hub.RULES). The test has to notice if they don't
HUB_RULES = ["answer-after-wb", "request-after-aw", "miss-after-own-wb", "answer-beside-request", "first-use", "use-by-owner", "store-by-grant",
             "reservation-probe", "reservation-evict", "lr-window", "lr-pinned", "window-ends", "window-once", "special-lets-probes",
             "own-until-written"]


@pytest.mark.parametrize("rule", HUB_RULES)
def test_hub_rules(rule):
    sim.run_test("rv64_hub", "tb_hub", sim.BUILD / "unit" / f"rv64_hub_{rule}", extra_env={"BREAK": rule})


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


def test_l2_prefetch_less():
    """The L2 fetches fewer lines ahead while hardly any of them get read."""
    sim.run_test("rv64_l2_tb", "tb_l2", sim.BUILD / "unit" / "l2_prefetch_less", test_filter="l2_prefetch_less", params=(("L2_KB", 4),),
                 plusargs=["+mem_maxlat=0", "+mem_minlat=5"])


def test_l2_timing():
    """What a hit and a miss cost."""
    sim.run_test("rv64_l2_tb", "tb_l2", sim.BUILD / "unit" / "l2_timing", test_filter="l2_timing|l2_write_beside_misses|l2_read_after_write|l2_device", params=(("L2_KB", 4), ("L2_PF", 0)),
                 plusargs=["+mem_maxlat=0", "+mem_minlat=30"])
