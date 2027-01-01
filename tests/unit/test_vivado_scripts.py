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


@pytest.mark.parametrize("args", [(), ("core=inorder", "mhz=50", "effort=high"), ("windows", "core=ooo", "l2=1024", "uram=1", "rob=64", "jobs=2")])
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


@pytest.mark.parametrize("args", [(), ("core=inorder", "l2=256"), ("top=board", "mhz=100", "l2=2048", "uram=1"), ("windows", "top=board", "core=inorder"), ("rob=64",)])
def test_timing(tmp_path, args):
    for d in ("fpga/vivado", "rtl"):
        shutil.copytree(ROOT / d, tmp_path / d, ignore=shutil.ignore_patterns("build"))
    for f in ("synth.py", "rv64_axi_bram.sv", "rv64_fpga_top.sv"):
        shutil.copy(ROOT / "fpga" / f, tmp_path / "fpga")
    r = run("fpga/vivado/timing.tcl", *args, root=tmp_path, NO_ZU48DR="1")
    assert r.returncode == 0, r.stderr
    summary, = tmp_path.glob("fpga/vivado/build/*/summary.txt")
    assert "1002 block RAMs, 1003 UltraRAMs" in summary.read_text()


@pytest.mark.parametrize("args,folder,directive", [
    (("mhz=150",), "ooo_fpu1_150MHz_xczu7ev", "Default"), (("mhz=150", "effort=high"), "ooo_fpu1_150MHz_xczu7ev", "ExtraNetDelay_high"),
    (("mhz=140", "top=board", "place=AltSpreadLogic_high"), "board_ooo_fpu1_l2_512_140MHz_xczu7ev_AltSpreadLogic_high", "AltSpreadLogic_high"),
    (("mhz=150", "rob=64"), "ooo_fpu1_rob64_150MHz_xczu7ev", "Default"),
    (("mhz=140", "top=board", "l2=1024"), "board_ooo_fpu1_l2_1024_140MHz_xczu7ev", "Default"),
    (("windows", "mhz=150", "effort=high", "place=Explore"), "ooo_fpu1_150MHz_xczu7ev_Explore", "Explore")])
def test_timing_place(tmp_path, args, folder, directive):
    """place= replaces effort's directive and names the folder; without it both are as they always were."""
    for d in ("fpga/vivado", "rtl"):
        shutil.copytree(ROOT / d, tmp_path / d, ignore=shutil.ignore_patterns("build"))
    for f in ("synth.py", "rv64_axi_bram.sv", "rv64_fpga_top.sv"):
        shutil.copy(ROOT / "fpga" / f, tmp_path / "fpga")
    r = run("fpga/vivado/timing.tcl", *args, root=tmp_path, NO_ZU48DR="1")
    assert r.returncode == 0, r.stderr
    assert [p.name for p in tmp_path.glob("fpga/vivado/build/*")] == [folder]
    assert f"place_design {directive}\n" in r.stdout
    assert ("place=" in (tmp_path / "fpga/vivado/build" / folder / "summary.txt").read_text()) == any("place=" in a for a in args)
    assert "not a directive" in run("fpga/vivado/timing.tcl", "place=Explor", root=tmp_path, NO_ZU48DR="1").stderr


def copy_for_timing(tmp_path):
    for d in ("fpga/vivado", "rtl"):
        shutil.copytree(ROOT / d, tmp_path / d, ignore=shutil.ignore_patterns("build"))
    for f in ("synth.py", "rv64_axi_bram.sv", "rv64_fpga_top.sv"):
        shutil.copy(ROOT / "fpga" / f, tmp_path / "fpga")


FOUR = ["Default", "Explore", "ExtraNetDelay_high", "AltSpreadLogic_high"]


@pytest.mark.parametrize("args", [("mhz=150",), ("windows", "mhz=150"), ("windows", "mhz=150", "top=board", "l2=2048", "uram=1", "rob=64", "effort=high")])
@pytest.mark.parametrize("last", [True, False])
def test_timing_several_places(tmp_path, args, last):
    """One synthesis, each placement from its checkpoint, whatever follows place= on the command line."""
    copy_for_timing(tmp_path)
    place = "place=" + ",".join(FOUR)
    args = (*args, place) if last else (*args[:args[0] == "windows"], place, *args[args[0] == "windows":])
    r = run("fpga/vivado/timing.tcl", *args, root=tmp_path, NO_ZU48DR="1")
    assert r.returncode == 0, r.stderr
    assert re.findall(r"^(synth_design|opt_design|place_design \w+)$", r.stdout, re.M) == ["synth_design", "opt_design"] + [f"place_design {p}" for p in FOUR]
    build = tmp_path / "fpga/vivado/build"
    base = "board_ooo_fpu1_l2_2048_uram_rob64_150MHz_xczu7ev" if "top=board" in args else "ooo_fpu1_150MHz_xczu7ev"
    assert sorted(p.name for p in build.iterdir()) == sorted([f"{base}_{p}" for p in FOUR] + [f"{base}_places"])
    clocks = []
    for p in FOUR:
        clocks.append(float(re.search(rf"place={p}: ([0-9.]+) MHz", (build / f"{base}_{p}" / "summary.txt").read_text())[1]))
        assert (build / f"{base}_{p}" / "groups.txt").exists() and (build / f"{base}_{p}" / "routed.dcp").exists()
    text = (build / f"{base}_places" / "places.txt").read_text()
    assert [float(x) for x in re.findall(r"^\w+ +([0-9.]+) MHz", text, re.M)] == clocks and len(set(clocks)) == 4
    low, mid, high = (float(x) for x in re.search(r"lowest ([0-9.]+)  median ([0-9.]+)  highest ([0-9.]+) MHz \(4 runs\)", text).groups())
    s = sorted(clocks)
    assert (low, high) == (s[0], s[3]) and abs(mid - (s[1] + s[2]) / 2) < 0.11


def test_timing_several_places_one_fails(tmp_path):
    copy_for_timing(tmp_path)
    call = ("core=inorder", "mhz=150", "place=Explore,Default,Quick")
    r = run("fpga/vivado/timing.tcl", *call, root=tmp_path, NO_ZU48DR="1", FAIL_PLACE="Default")
    assert r.returncode == 0, r.stderr
    build = tmp_path / "fpga/vivado/build"
    text = (build / "inorder_fpu1_150MHz_xczu7ev_places/places.txt").read_text()
    assert re.search(r"^Default +failed: ERROR: placement failed$", text, re.M) and "(2 runs)" in text and "3 of 3" in text
    assert not (build / "inorder_fpu1_150MHz_xczu7ev_Default/summary.txt").exists()
    # what is done is in the file before the next one begins
    assert r.stdout.index("1 of 3 placements") < r.stdout.index("place_design Quick")
    for wrong, why in (("place=Explore,Explor", "not a directive"), ("place=Quick,Quick", "twice"), ("clock=3", "unknown option"), ("mhz=", "unknown option")):
        bad = run("fpga/vivado/timing.tcl", wrong, root=tmp_path, NO_ZU48DR="1")
        assert bad.returncode and why in bad.stderr, (wrong, bad.stderr)


def test_addresses_agree():
    """The script, the ARM's program and the design note name the same addresses."""
    tcl = (ROOT / "fpga/rfsoc4x2/build.tcl").read_text()
    c = (ROOT / "fpga/rfsoc4x2/host/platform_arm.c").read_text()
    regs, window = (int(re.search(rf"#define {n} +(0x[0-9a-f]+)ull", c)[1], 16) for n in ("REGS", "WINDOW"))
    assert int(re.search(r"cpu/S_AXI_CTL/\* +(0x\w+)", tcl)[1], 16) == regs
    assert int(re.search(r"cpu/S_AXI_MEM/\* +(0x\w+)", tcl)[1], 16) == window + 0x80000000
