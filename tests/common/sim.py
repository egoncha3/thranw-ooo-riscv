"""Build-once / run-many glue around cocotb_tools.runner.

SIM=verilator (default) or SIM=icarus selects the simulator.
MUL_LATENCY=2 (default) or 1 selects the core's multiplier configuration.
FPU=0 builds the cores without F and D.
IC_KB= / DC_KB= (4, 8 or 16; default 16; the I$ also 32; out of order the default is rv64_pkg's OOO_IC_KB) set the cache sizes, IC_PF= the lines the I$ prefetches
ahead (default 2, 0: none). 4 KiB caches evict and refill much more often.
DPF= the data prefetcher: how many steps ahead (default 4, 0: off).
L2_KB= (default 0: none) puts a second-level cache in front of the RAM, L2_WAYS=4 or 8, L2_PF= the lines
it prefetches ahead (default 4). L2_KB=4 is smaller than the first-level caches: it evicts all the time.
COH_IDLE=1 (with CORE=ooo L2_KB=512, say): on rv64_coh_tb, behind rv64_hub, beside a second D$ that does nothing.
CORE=inorder (default) or ooo selects the core; ROB=32 (default) sets the
out-of-order core's reorder buffer (16, 32, 64, ...).
BP_CKPTS=16 (default; 32 for the out-of-order core), or a smaller power of two >= 4, sets the number of
branch predictor checkpoints (4 makes fetch stall on them often).
BP_SMALL=1 builds the cores with tiny predictor tables, where everything collides.
BP_CHECK=1 runs the predictor checkpoint monitor on every program.
With Verilator, the invariants of tests/stress/checks.sv watch every program (CHECKS=0: not).
WAVES=1 dumps waveforms.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import zlib
from functools import lru_cache
from pathlib import Path

from cocotb_tools.runner import get_results, get_runner

ROOT = Path(__file__).resolve().parents[2]
RTL = Path(os.environ.get("RTL_DIR", ROOT / "rtl"))
BUILD = Path(os.environ.get("BUILD_DIR", ROOT / "build"))
COMMON = Path(__file__).resolve().parent

SIM = os.environ.get("SIM", "verilator")
WAVES = os.environ.get("WAVES", "0") == "1"
MUL_LATENCY = int(os.environ.get("MUL_LATENCY", "2"))
assert MUL_LATENCY in (1, 2), "MUL_LATENCY must be 1 or 2"
OOO = os.environ.get("CORE", "inorder") == "ooo"
BP_CKPTS_DEFAULT = 32 if OOO else 16
BP_CKPTS = int(os.environ.get("BP_CKPTS", BP_CKPTS_DEFAULT))
BP_SMALL = os.environ.get("BP_SMALL") == "1"
assert os.environ.get("CORE", "inorder") in ("inorder", "ooo"), "CORE must be inorder or ooo"
ROB = int(os.environ.get("ROB", "32"))
WIDTH = int(os.environ.get("WIDTH", "3")) if OOO else 2      # instructions per cycle
FPU = int(os.environ.get("FPU", "1"))                 # 0: a core without F and D
OOO_IC_KB = int(re.search(r"OOO_IC_KB = (\d+)", (RTL / "rv64_pkg.sv").read_text())[1])
_CACHES = {"IC_KB": OOO_IC_KB if OOO else 16, "DC_KB": 16, "IC_PF": 1 if int(os.environ.get("L2_KB", "0")) else 2, "IC_MSHRS": 4, "DPF": 4, "L2_KB": 0, "L2_WAYS": 4, "L2_PF": 4}
CACHES = {k: int(os.environ.get(k, v)) for k, v in _CACHES.items()}
CACHES_TAG = "".join(f"_{k.lower()}{v}" for k, v in CACHES.items() if v != _CACHES[k])
IC_WAYS = CACHES["IC_KB"] // (2 if CACHES["IC_KB"] == 4 else 4)
L2 = CACHES["L2_KB"] != 0
SIM_TAG = (SIM + ("_ooo" if OOO else "") + (f"_rob{ROB}" if ROB != 32 else "") + ("_2wide" if OOO and WIDTH == 2 else "") + ("" if FPU else "_nofp") + ("" if MUL_LATENCY == 2 else f"_mul{MUL_LATENCY}")
           + ("" if BP_CKPTS == BP_CKPTS_DEFAULT else f"_ck{BP_CKPTS}") + ("_bpsmall" if BP_SMALL else "") + CACHES_TAG)

CHECKS = SIM == "verilator" and os.environ.get("CHECKS", "1") == "1"

RTL_FILES = [RTL / f for f in (
    "rv64_pkg.sv",
    "rv64_alu.sv",
    "rv64_regfile.sv",
    "rv64_imm_gen.sv",
    "rv64_decoder.sv",
    "rv64_branch_unit.sv",
    "rv64_forward_unit.sv",
    "rv64_lsu.sv",
    "rv64_ldfmt.sv",
    "rv64_mul.sv",
    "rv64_div.sv",
    "rv64_csr.sv",
    "rv64_bpu.sv",
    "rv64_rvc_expand.sv",
    "rv64_plru.sv",
    "rv64_icache.sv",
    "rv64_dcache.sv",
    "rv64_dpf.sv",
    "rv64_dmem.sv",
    "rv64_tlb.sv",
    "rv64_itlb2.sv",
    "rv64_pte_perm.sv",
    "rv64_ptw.sv",
    "rv64_fetch.sv",
    "rv64_biu.sv",
    "rv64_fpu_pkg.sv",
    "rv64_fpu_unpack.sv",
    "rv64_fpu_round.sv",
    "rv64_fpu.sv",
    "rv64_fdivsqrt.sv",
    "rv64_fpipe.sv",
    "rv64_core.sv",
    "rv64_ooo_rename.sv",
    "rv64_ooo_table.sv",
    "rv64_ooo_prf.sv",
    "rv64_ooo_iq.sv",
    "rv64_ooo_lsu.sv",
    "rv64_ooo_core.sv",
    "rv64_clint.sv",
    "rv64_axi_regs.sv",
    "rv64_axi_xbar.sv",
    "rv64_uart.sv",
    "rv64_plic.sv",
    "rv64_axi_merge.sv",
    "rv64_l2.sv",
    "rv64_hub.sv",
    "rv64_hub_port.sv",
    "rv64_axi_check.sv",
    "rv64_axi_mem_sim.sv",
    "rv64_axi_copy.sv",
    "rv64_soc.sv",
    "rv64_axi_split.sv",
    "rv64_axi_halt.sv",
    "rv64_virtio_regs.sv",
    "rv64_board_ctl.sv",
    "rv64_board_top.sv",
    "rv64_axi_slave_check.sv",
    "rv64_board_sim.sv"
    )] + [ROOT / "tests" / "unit" / "hdl" / f for f in ("rv64_decode_tb.sv", "rv64_l2_tb.sv", "rv64_hub_tb.sv", "rv64_hub_port_tb.sv", "rv64_dcache2_tb.sv", "rv64_coh_tb.sv")]


def _build_args() -> list[str]:
    if SIM == "verilator":
        args = ["-Wno-fatal", "-Wno-UNUSEDSIGNAL", "-O3", "--build-jobs", "0"]
        if WAVES:
            args += ["--trace-fst", "--trace-structs"]
        return args
    if SIM == "icarus":
        return ["-g2012"]
    return []


def _name(toplevel: str, params: tuple[tuple[str, int], ...]) -> str:
    return "_".join([toplevel, *(f"{k}{v}" for k, v in params)])


@lru_cache(maxsize=None)
def build(toplevel: str, params: tuple[tuple[str, int], ...] = ()):
    """Compile the RTL for `toplevel` (with these parameters) once per Python process."""
    runner = get_runner(SIM)
    checks = CHECKS and toplevel == "rv64_soc"
    build_dir = BUILD / SIM_TAG / _name(toplevel, params)
    build_dir.mkdir(parents=True, exist_ok=True)
    # Lock so parallel pytest-xdist workers don't compile into the same dir
    with open(build_dir.parent / f".{build_dir.name}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        runner.build(
            sources=RTL_FILES + ([ROOT / "tests" / "stress" / "checks.sv"] if checks else []),
            hdl_toplevel=toplevel,
            build_dir=build_dir,
            build_args=_build_args() + (["-DBP_SMALL"] if BP_SMALL else []) + (["-DNO_OOO"] if checks and not OOO else []),
            parameters={"MUL_LATENCY": MUL_LATENCY, "BP_CKPTS": BP_CKPTS,
                        "OOO": int(OOO), "ROB": ROB, "WIDTH": WIDTH, "FPU": FPU, **CACHES} if toplevel == "rv64_soc" else dict(params),
            timescale=("1ns", "1ps"),
            waves=WAVES,
            always=False,
        )
    return runner


def run_test(toplevel: str, test_module: str, test_dir: Path,
             plusargs: list[str] = (), extra_env: dict[str, str] | None = None,
             test_filter: str | None = None, params: tuple[tuple[str, int], ...] = ()) -> None:
    runner = build(toplevel, params)
    test_dir.mkdir(parents=True, exist_ok=True)
    env = {"PYTHONPATH": os.pathsep.join(
        [str(COMMON), str(ROOT / "tests" / "unit"), os.environ.get("PYTHONPATH", "")])}
    env.update(extra_env or {})
    try:
        xml = runner.test(
            test_module=test_module,
            hdl_toplevel=toplevel,
            test_filter=test_filter,
            build_dir=BUILD / SIM_TAG / _name(toplevel, params),
            test_dir=test_dir,
            plusargs=list(plusargs),
            extra_env=env,
            waves=WAVES,
            results_xml=str(test_dir / "results.xml"),
        )
    except SystemExit:
        # Some cocotb runners exit instead of returning when a test fails
        xml = test_dir / "results.xml"
        if not xml.exists():
            raise AssertionError(f"simulation crashed (see {test_dir})") from None
    num, failed = get_results(xml)
    assert num > 0, f"no cocotb tests ran (see {test_dir})"
    assert failed == 0, f"{failed}/{num} cocotb tests failed (log/waves in {test_dir})"


# Memory latency for correctness runs: random 0..MEM_MAXLAT cycles before
# every AXI handshake, seeded per test so failures reproduce.
MEM_MAXLAT = int(os.environ.get("MEM_MAXLAT", "6"))


def run_program(name: str, hex_file: Path, work: Path, *,
                expect_tohost: int | None = 1,
                expect_sig: list[int] | None = None,
                max_cycles: int = 1_000_000,
                ext_irq: dict | None = None,
                mem_maxlat: int | None = None,
                mem_seed: int | None = None, commit_log: bool = False,
                bp_check: bool = False, mem_minlat: int = 0, mem_check: bool = False,
                peer: dict | None = None, l2_kb: int = 64) -> dict:
    """Run one program on rv64_soc. Returns cycles/instret/signature/traps.

    mem_maxlat=None uses the random default (MEM_MAXLAT); 0 gives the
    fastest, fully deterministic memory (used by the timing tests).
    mem_minlat adds a fixed delay to every read and write (a slow DRAM).
    peer: on rv64_coh_tb instead, where tests/common/peer.py drives a second D$."""
    work.mkdir(parents=True, exist_ok=True)
    if os.environ.get("COH_IDLE") == "1":             # what does it cost to have another core that does nothing?
        peer, l2_kb = {"mode": "take", "seed": 1, "rate": 0}, CACHES["L2_KB"]
    result_json = work / "result.json"
    case = {"name": name, "max_cycles": max_cycles, "expect_tohost": expect_tohost,
            "expect_sig": expect_sig, "result_json": str(result_json),
            "ext_irq": ext_irq, "commit_log": commit_log, "mem_check": mem_check, "peer": peer,
            "bp_check": bp_check or os.environ.get("BP_CHECK") == "1"}
    case_file = work / "case.json"
    case_file.write_text(json.dumps(case))
    maxlat = MEM_MAXLAT if mem_maxlat is None else mem_maxlat
    seed = (zlib.crc32(name.encode()) & 0x7FFF_FFFF) if mem_seed is None else mem_seed
    run_test("rv64_coh_tb" if peer else "rv64_soc", "program_tb", work,
             params=(("L2_KB", l2_kb),) if peer else (),
             plusargs=[f"+hex={hex_file}", f"+mem_maxlat={maxlat}", f"+mem_seed={seed}",
                       f"+mem_minlat={mem_minlat}"],
             extra_env={"PROGRAM_CASE": str(case_file)})
    return json.loads(result_json.read_text())
