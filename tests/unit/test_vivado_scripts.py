"""The Vivado scripts, run with stand-ins for Vivado's commands (fpga/vivado/standin.tcl): needs only tclsh."""
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
pytestmark = pytest.mark.skipif(not shutil.which("tclsh"), reason="needs tclsh")


def run(script: str, *args: str, root: Path = ROOT, **env: str) -> subprocess.CompletedProcess:
    return subprocess.run(["tclsh", root / "fpga/vivado/standin.tcl", root / script, *args], capture_output=True, text=True,
                          env={**os.environ, **env})


@pytest.mark.parametrize("args", [(), ("core=inorder", "mhz=50", "effort=high"), ("windows", "core=ooo", "l2=128", "jobs=2")])
def test_board_build(tmp_path, args):
    r = run("fpga/rfsoc4x2/build.tcl", *args, f"out={tmp_path}")
    assert r.returncode == 0, r.stderr
    assert (tmp_path / "rv64.bit").exists() and (tmp_path / "rv64.hwh").exists()
    assert re.search(r"MHz \(target", (tmp_path / "summary.txt").read_text())


def test_board_build_complaints(tmp_path):
    out = f"out={tmp_path}"
    assert "failed" in run("fpga/rfsoc4x2/build.tcl", out, FAIL_RUN="impl_1").stderr
    assert "isn't installed" in run("fpga/rfsoc4x2/build.tcl", out, NO_ZU48DR="1").stderr
    assert "unknown option" in run("fpga/rfsoc4x2/build.tcl", out, "clock=3").stderr


@pytest.mark.parametrize("old,new", [
    ("net ddr4/c0_ddr4_ui_clk sc_ddr/aclk1", ""),                                       # a clock forgotten
    ("0x0480000000 2G", "0x0080000000 2G"),                                             # addresses overlap
    ("net ddr4/c0_init_calib_complete cpu/mem_ok", "net ddr4/c0_init_calib_complete cpu/memok"),
    ("CONFIG.CLK_HZ", "CONFIG.CLOCK"),
])
def test_stand_in_notices(tmp_path, old, new):
    """That the stand-ins find something: the script with a mistake in it."""
    for d in ("fpga/rfsoc4x2", "fpga/vivado"):
        shutil.copytree(ROOT / d, tmp_path / d, ignore=shutil.ignore_patterns("build"))
    shutil.copy(ROOT / "fpga/synth.py", tmp_path / "fpga")
    shutil.copytree(ROOT / "rtl", tmp_path / "rtl")
    script = tmp_path / "fpga/rfsoc4x2/build.tcl"
    text = script.read_text()
    assert text.count(old) == 1
    script.write_text(text.replace(old, new))
    r = run("fpga/rfsoc4x2/build.tcl", "stop=bd", root=tmp_path)
    assert r.returncode and "STAND-IN" in r.stderr, r.stdout


@pytest.mark.parametrize("args", [(), ("core=inorder", "l2=256"), ("top=board", "mhz=100"), ("windows", "top=board", "core=inorder")])
def test_timing(tmp_path, args):
    for d in ("fpga/vivado", "rtl"):
        shutil.copytree(ROOT / d, tmp_path / d, ignore=shutil.ignore_patterns("build"))
    for f in ("synth.py", "rv64_axi_bram.sv", "rv64_fpga_top.sv"):
        shutil.copy(ROOT / "fpga" / f, tmp_path / "fpga")
    r = run("fpga/vivado/timing.tcl", *args, root=tmp_path, NO_ZU48DR="1")
    assert r.returncode == 0, r.stderr
    assert len(list(tmp_path.glob("fpga/vivado/build/*/summary.txt"))) == 1


def test_addresses_agree():
    """The script, the ARM's program and the design note name the same addresses."""
    tcl = (ROOT / "fpga/rfsoc4x2/build.tcl").read_text()
    c = (ROOT / "fpga/rfsoc4x2/host/platform_arm.c").read_text()
    regs, window = (int(re.search(rf"#define {n} +(0x[0-9a-f]+)ull", c)[1], 16) for n in ("REGS", "WINDOW"))
    assert int(re.search(r"cpu/S_AXI_CTL/\* +(0x\w+)", tcl)[1], 16) == regs
    assert int(re.search(r"cpu/S_AXI_MEM/\* +(0x\w+)", tcl)[1], 16) == window + 0x80000000


@pytest.mark.parametrize("args", [(), ("windows", "size=mega", "stop=synth", "mhz=70"), ("size=large", "effort=high", "retiming=1"), ("retiming=1", "stop=count")])
def test_boom(args):
    """fpga/vivado/boom.tcl (docs/boom-comparison.md)"""
    r = run("fpga/vivado/boom.tcl", *args)
    assert r.returncode == 0, r.stderr
    assert ("aiming for" in r.stdout) == ("stop=count" not in args)
    assert ("MHz (target" in r.stdout) == (not any(a.startswith("stop=") for a in args))
    assert all(f"REGISTERS {u}: 2, 2, 2, 2, 0.25\n" in r.stdout for u in ("core", "dfma", "sfma", "imul"))
