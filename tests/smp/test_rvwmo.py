"""The memory model itself: verdicts known by hand, and its two versions against each other."""

import dataclasses
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).parent))
import litmus_tests as lt  # noqa: E402
from rvwmo import allowed, allowed_by_views  # noqa: E402


def has(test, outcomes, want):
    names = test.regs() + [f"m{x}" for x in range(test.locs)]
    return any(all(o[names.index(k)] == v for k, v in want.items()) for o in outcomes)


@pytest.mark.parametrize("t", lt.known() + lt.device(), ids=lambda t: t[0].name)
def test_known(t):
    test, outcome, ok = t
    assert has(test, allowed(test), outcome) == ok


def views(test):
    """allowed_by_views with all values that could appear if nothing were ordered"""
    loose = dataclasses.replace(test, threads=[[dataclasses.replace(o, aq=False, rl=False, addr=-1, data=-1) for o in ops if o.mem] for ops in test.threads])
    values = {r: set() for r in test.regs()}
    for o in allowed(loose):
        for r, v in zip(test.regs(), o):
            values[r].add(v)
    return allowed_by_views(test, values)


def test_two_versions_classic():
    for test in lt.classic()[::3] + lt.named():
        assert views(test) == allowed(test), test


@pytest.mark.parametrize("block", range(8))
def test_two_versions_random(block):
    """(three instructions per hart: the second version tries every order and value)"""
    for seed in range(250 * block, 250 * block + 250):
        test = lt.rand(seed, 3)
        assert views(test) == allowed(test), test
