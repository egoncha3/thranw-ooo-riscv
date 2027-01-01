"""The out-of-order core's side of two cores (rv64_coh_tb): programs on the real core while a second D$ takes its lines away or writes
them (tests/common/peer.py)."""

from __future__ import annotations

import sys
from collections import Counter
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))
sys.path.insert(0, str(HERE))

import peer  # noqa: E402
import programs  # noqa: E402
import sim  # noqa: E402
from commit_check import check_commits  # noqa: E402

pytestmark = pytest.mark.skipif(not sim.OOO or sim.SIM != "verilator" or not sim.FPU, reason="the out-of-order core's load queue")
WORK = sim.BUILD / "coherent" / sim.SIM_TAG
SEEN = ["load run again: an older one comes after the line was lost", "FENCE waits for the stores before it", "probe takes a load's cycle", "line taken",
        "whole line on its way"]
ORDER = ["device write", "load", "store", "amo", "lr", "sc", "sc fails", "value changed between two accesses", "reads the other core's value"]


def run(name: str, asm: str, mode: dict, **more) -> tuple[dict, Counter]:
    hex_file, image = programs.build(name, asm, WORK / name)
    res = sim.run_program(name, hex_file, WORK / name, commit_log=True, bp_check=True, peer=mode, **more)
    shared = [(mode["lo"], mode["hi"])] if mode["mode"] == "write" else []
    iss = check_commits(name, image, res, shared=shared)
    assert res["signature"] == iss.result.signature
    return res, peer.check_order(iss.shared_log, res["peer"]) if shared else Counter()


@pytest.mark.parametrize("seed", range(6))
def test_lines_taken(seed):
    """Lines come and go, but nobody changes them: everything as on one core."""
    make = [programs.random_memory, programs.random_order, programs.random_memory][seed % 3]
    res, _ = run(f"taken_{seed}", make(700 + seed), {"mode": "take", "seed": seed, "rate": (.02, .1, .4)[seed % 3]}, mem_minlat=(0, 20)[seed % 2])
    assert res["peer"]["seen"]["line taken"] > 20


@pytest.mark.parametrize("seed", range(6))
def test_shared_words(seed):
    """Both write: each word's values come in one order, FENCEs hold."""
    lo, hi = programs.SHARED
    run(f"shared_{seed}", programs.random_shared(seed), {"mode": "write", "seed": seed, "rate": (.03, .1, .3)[seed % 3], "lo": lo, "hi": hi},
        mem_minlat=(0, 20)[seed % 2])


def test_corner_cases():
    seen: Counter = Counter()
    lo, hi = programs.SHARED
    for k in range(4):
        res, order = run(f"corners_{k}", programs.random_shared(100 + k, length=900), {"mode": "write", "seed": k, "rate": (.05, .2)[k % 2], "lo": lo, "hi": hi})
        seen += Counter(res["peer"]["seen"]) + order
    missing = [e for e in SEEN + ORDER if not seen[e]]
    assert not missing, (missing, dict(seen))
