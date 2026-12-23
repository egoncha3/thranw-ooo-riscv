"""Freestanding C benchmarks (bench/): correctness vs ISS + performance.

Each kernel runs twice and the second run is measured (mcycle/minstret).
Results per kernel: cycles, instructions, checksum. Checksums and
instruction counts must match the reference ISS; cycles are reported in
build/bench/<isa>/perf_lat*.json and printed.

Two builds: "rv64im" (the baseline integer ISA) and "rv64imac_zba_zbb_zbs"
(everything this core implements that GCC uses in plain C code).
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "tests" / "common"))

import sim  # noqa: E402
import toolchain  # noqa: E402
from commit_check import check_commits  # noqa: E402
from iss import RV64  # noqa: E402

KERNELS = ["matmul", "qsort", "crc32", "sieve"]
MEM_KERNELS = ["triad", "copy", "stride", "chase", "update",
               "histogram", "scatter"]                         # bench/membench.c
BRANCH_KERNELS = ["lexer", "interp", "bsearch", "tree",
                  "recurse", "match", "lz", "calls"]              # bench/branchbench.c
MEM_LATENCY = 30
WORK = sim.BUILD / "bench"
ISAS = ["rv64im", "rv64imac_zba_zbb_zbs"]
CFLAGS = ["-mabi=lp64", "-O2", "-ffreestanding", "-fno-builtin",
          "-nostdlib", "-msmall-data-limit=0", "-mcmodel=medany", "-static",
          "-Wl,--no-relax", f"-T{toolchain.LINK_LD}"]


def build(isa: str, src: str = "bench") -> tuple[Path, bytes]:
    work = WORK / isa / src
    work.mkdir(parents=True, exist_ok=True)
    elf = work / "bench.elf"
    toolchain.run([toolchain.PREFIX + "gcc", f"-march={isa}_zicsr", *CFLAGS,
                   str(ROOT / "bench" / "crt0.S"), str(ROOT / "bench" / f"{src}.c"),
                   "-o", str(elf)])
    image = toolchain.elf_to_image(elf)
    return toolchain.image_to_hex(image, work / "bench.hex"), image


def parse(sig: list[int], kernels: list[str] = KERNELS) -> dict:
    return {k: {"cycles": sig[3 * i], "instret": sig[3 * i + 1], "checksum": sig[3 * i + 2]}
            for i, k in enumerate(kernels)}


@pytest.mark.parametrize("isa", ISAS)
@pytest.mark.parametrize("latency", [0, 6], ids=["mem_lat0", "mem_lat_rand6"])
def test_bench(latency, isa):
    hex_file, image = build(isa)
    ref = parse(RV64(image).run().signature)
    work = WORK / isa
    res = sim.run_program(f"bench_{isa}_lat{latency}", hex_file, work / f"lat{latency}",
                          expect_tohost=1, mem_maxlat=latency, max_cycles=5_000_000,
                          commit_log=latency > 0)       # (one checked run per ISA)
    if latency > 0:
        check_commits(f"bench_{isa}", image, res)
    got = parse(res["signature"])
    for k in KERNELS:
        assert got[k]["checksum"] == ref[k]["checksum"], f"{k}: wrong result"
        assert got[k]["instret"] == ref[k]["instret"], f"{k}: instruction count differs"
    report = {k: {**got[k], "ipc": round(got[k]["instret"] / got[k]["cycles"], 3)}
              for k in KERNELS}
    (work / f"perf_lat{latency}.json").write_text(json.dumps(report, indent=2))
    print(f"\n{isa}, memory latency 0..{latency}:")
    for k, v in report.items():
        print(f"  {k:7s} cycles={v['cycles']:7d} instret={v['instret']:7d} IPC={v['ipc']:.3f}")


def test_branchbench():
    """Kernels that depend on branch prediction: mispredicts and cycles."""
    isa = ISAS[1]
    hex_file, image = build(isa, "branchbench")
    ref = parse(RV64(image).run().signature, BRANCH_KERNELS)
    work = WORK / isa / "branchbench"
    res = sim.run_program("branchbench", hex_file, work / "run", expect_tohost=1, mem_maxlat=0,
                          max_cycles=5_000_000, commit_log=True)
    check_commits("branchbench", image, res)
    got = parse(res["signature"], BRANCH_KERNELS)
    print(f"\nmispredicts, all runs: {res['mispredicts']}")
    for k in BRANCH_KERNELS:
        assert got[k]["checksum"] == ref[k]["checksum"], f"{k}: wrong result"
        print(f"  {k:9s} cycles={got[k]['cycles']:7d} instret={got[k]['instret']:7d} "
              f"IPC={got[k]['instret'] / got[k]['cycles']:.3f}")
    (work / "perf.json").write_text(json.dumps(got, indent=2))


def test_membench():
    """Memory-heavy kernels on a slow memory (30 cycles before every read)."""
    isa = ISAS[1]
    hex_file, image = build(isa, "membench")
    ref = parse(RV64(image).run().signature, MEM_KERNELS)
    work = WORK / isa / "membench"
    res = sim.run_program("membench", hex_file, work / "run", expect_tohost=1, mem_maxlat=0,
                          mem_minlat=MEM_LATENCY, max_cycles=5_000_000, commit_log=True)
    check_commits("membench", image, res)
    got = parse(res["signature"], MEM_KERNELS)
    print(f"\nmemory latency {MEM_LATENCY}:")
    for k in MEM_KERNELS:
        assert got[k]["checksum"] == ref[k]["checksum"], f"{k}: wrong result"
        print(f"  {k:9s} cycles={got[k]['cycles']:7d} instret={got[k]['instret']:7d} "
              f"IPC={got[k]['instret'] / got[k]['cycles']:.3f}")
    (work / "perf.json").write_text(json.dumps(got, indent=2))
