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


A, B = 0x8010_0000, 0x8010_0020
HIST = {A: [[10, 1, 0], [20, 2, 1], [30, 3, 0], [40, 4, 1]], B: [[15, 5, 1], [25, 6, 0], [35, 7, 1]]}
RW, R_R, ORW_W = ("fence", 0x33), ("fence", 0x22), ("fence", 0x71)
load, store = (lambda a, v: ("load", a, 4, v)), (lambda a, v: ("store", a, 4, v))      # noqa: E731
FINE = [load(A, 0x13), load(B, 5), store(A, 1), load(A, 2), R_R, load(B, 5), store(A, 3), ("device write", 0x200_0000), ORW_W, store(B, 6), RW, load(B, 7), load(A, 3)]
WRONG = {"goes back": [load(A, 2), load(A, 0x13)], "before the own store": [store(A, 3), load(A, 2)], "own store before what was read": [load(A, 4), store(A, 3)],
         "never written": [load(A, 9)], "old behind FENCE r,r": [load(A, 4), R_R, load(B, 5)], "old behind FENCE w,r": [store(A, 3), RW, load(B, 5)],
         "something between an atomic's read and write": [("amo", A, 4, 1, 3, 0)], "SC in spite of a write": [("lr", A, 4, 1, None, 0), ("sc", A, 4, 0, 3, 0)],
         "device write too late": [("device write", 0x200_0000), ORW_W, store(A, 1)]}


def test_the_order_check():
    """It finds what it is there for."""
    hist = {"hist": {str(a): h for a, h in HIST.items()}, "device": [22]}
    peer.check_order(FINE, hist)
    for what, log in WRONG.items():
        with pytest.raises(AssertionError):
            peer.check_order(log, hist)
            print("not noticed:", what)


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
