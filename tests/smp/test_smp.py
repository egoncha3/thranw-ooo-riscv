"""The tools for two cores, on two harts in software (model2.py): litmus tests, the commit check, and injected bugs that they must find."""

import os
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).parent))
import litmus  # noqa: E402
import model2  # noqa: E402
import smp_check  # noqa: E402
import stress2  # noqa: E402
from iss import Divergence  # noqa: E402

ITERATIONS = 40
pytestmark = pytest.mark.skipif(os.environ.get("CORE") == "ooo", reason="doesn't use the RTL: the in-order run does it")


def run(tests, seed, tmp_path, bugs=()):
    """(what the commit check says, or None; what the outcomes say)"""
    _, _, image = litmus.build(tests, ITERATIONS, seed, tmp_path)
    m = model2.Machine(image, seed, bugs=bugs)
    log = m.run(4_000_000)
    try:
        smp_check.check(image, log)
        wrong = None
    except Divergence as e:
        wrong = str(e)
    try:
        judged = litmus.judge(tests, litmus.parse(m.harts[0].signature, tests), ITERATIONS)
    except RuntimeError as e:
        judged = {"bad": [str(e)], "relaxed": 0}
    return wrong, judged


@pytest.mark.parametrize("which", ["named", "classic", "rand", "device"])
def test_litmus(which, tmp_path):
    tests = litmus.select(which, rand=60, seed=1)
    tests = tests[::max(1, len(tests) // 60)]
    wrong, judged = run(tests, 1, tmp_path)
    assert wrong is None, wrong
    assert not judged["bad"], judged["bad"]
    print(which, {k: v for k, v in judged.items() if k not in ("bad", "relaxed_tests")})
    assert judged["relaxed"] >= (1 if which == "device" else 5), "hardly any relaxed outcome: the tests don't get near the interesting cases"


@pytest.mark.parametrize("bug", [b for b in model2.BUGS if b not in ("tlb_kept", "sfence_early", "fence_o")])
def test_finds(bug, tmp_path):
    """The commit check notices every kind of mistake."""
    for seed in range(1, 6):
        tests = litmus.select("named") if seed == 1 else litmus.select("classic")[seed::19] if seed % 2 else litmus.select("named", "^Co|half|^R[SD]W") * 5
        wrong, judged = run(tests, seed, tmp_path, [bug])
        print(f"{bug}, seed {seed}: {wrong and wrong.splitlines()[0][:200]} | outcomes: {judged['bad'][:1]}")
        if wrong:
            return
    pytest.fail(f"not noticed: {model2.BUGS[bug]}")


def test_finds_fence_o(tmp_path):
    """The commit check believes devices: this one shows in the outcomes only."""
    _, judged = run(litmus.select("device"), 1, tmp_path, ["fence_o"])
    assert any("DEVlock+orw.w" in b for b in judged["bad"]) and any("DEVmsg+o.w" in b for b in judged["bad"]), judged["bad"]


def test_stress():
    for seed in range(100):
        _, wrong, _ = stress2.one(seed)
        assert not wrong, f"seed {seed}: {wrong}"


@pytest.mark.parametrize("bug", [b for b in model2.BUGS if b != "fence_o"])
def test_stress_finds(bug):
    kind = stress2.paged if bug in ("tlb_kept", "sfence_early") else None
    assert any(stress2.one(seed, (bug,), kind)[1] for seed in range(60)), model2.BUGS[bug]


def test_stress_paged():
    """Page tables that both harts change"""
    for seed in range(40):
        _, wrong, nums = stress2.one(seed, (), stress2.paged)
        assert not wrong, f"seed {seed}: {wrong}"
        assert nums["traps"] > 2 and nums["translations with a choice"] > 10


def test_qemu():
    """A second opinion on the programs: real threads, and a memory that at least swaps a store and a later load."""
    if subprocess.run("command -v qemu-system-riscv64", shell=True, capture_output=True).returncode:
        pytest.skip("no qemu-system-riscv64")
    res = subprocess.run([sys.executable, str(Path(litmus.__file__)), "--on", "qemu", "--set", "named,rand", "--rand", "100", "--iterations", "3000"],
                         capture_output=True, text=True)
    print(res.stdout)
    assert res.returncode == 0, res.stdout + res.stderr
