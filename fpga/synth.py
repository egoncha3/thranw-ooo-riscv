#!/usr/bin/env python3
"""FPGA resource / timing estimates with open-source tools, for both cores.

Every core is synthesised inside the FPGA SoC (fpga/rv64_fpga_top.sv), so the
simulation-only trace ports disappear. Jobs, per core:

  breakdown   Yosys synth_xilinx (7-series, e.g. Artix-7) with the hierarchy kept:
              which module takes how much. By far the quickest for the
              out-of-order core, so it runs first
  xilinx      the same, flattened: totals
  ecp5        Yosys synth_ecp5, then nextpnr-ecp5 (LFE5U-85F): clock speed

The jobs are independent and run side by side (-j, default: one per CPU).
Yosys and nextpnr use one CPU each; a job for the out-of-order core can need
a few GB of memory, so lower -j if the machine runs out.

Usage:  python3 fpga/synth.py [--core inorder|ooo|both] [--jobs breakdown,xilinx,ecp5]
                              [-j N] [--rob N] [--fpu] [--l2 KB[,WAYS]] [--no-pnr] [--check]

  --fpu       the cores with F and D
  --l2        with a second-level cache of so many KiB (and 4 or 8 ways)
  --top M     instead: Yosys synth_ecp5 of the module M alone, with its parameters' defaults (a minute or two),
              into fpga/build/ecp5_M_netlist.json for fpga/paths.py
  --check     only elaborate (a few minutes): does Yosys accept both cores, in the FPGA SoC and in the board's top?

Results are printed as they arrive and written to fpga/build/report.md.

Needs `yosys` and `nextpnr-ecp5` on PATH, or `pip install yowasp-yosys
yowasp-nextpnr-ecp5` (their `yowasp-` commands are found automatically; they
are slower than native builds and limited to 4 GB of memory).

Yosys's SystemVerilog front end does not accept `import pkg::*;` inside a
module header, so the RTL is copied to fpga/build/rtl with that import moved
to file scope (equivalent meaning). The sources are untouched. Yosys 0.72 hits
an internal assertion when it re-encodes the BIU / D$ state machines, so those
registers carry (* fsm_encoding = "none" *).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = HERE / "build"

SHARED = ["rv64_pkg", "rv64_alu", "rv64_imm_gen", "rv64_decoder", "rv64_branch_unit", "rv64_lsu", "rv64_ldfmt",
          "rv64_mul", "rv64_div", "rv64_csr", "rv64_bpu", "rv64_rvc_expand", "rv64_plru", "rv64_icache",
          "rv64_dcache", "rv64_dpf", "rv64_tlb", "rv64_itlb2", "rv64_pte_perm", "rv64_ptw", "rv64_fetch", "rv64_biu",
          "rv64_clint", "rv64_axi_regs", "rv64_axi_xbar", "rv64_l2", "rv64_hub", "rv64_hub_port", "rv64_uart", "rv64_plic"]
IN_ORDER = ["rv64_regfile", "rv64_forward_unit", "rv64_dmem", "rv64_fpu_pkg", "rv64_fpu_unpack",
            "rv64_fpu_round", "rv64_fpu", "rv64_fdivsqrt", "rv64_fpipe", "rv64_core"]
OUT_OF_ORDER = ["rv64_ooo_table", "rv64_ooo_rename", "rv64_ooo_prf", "rv64_ooo_iq", "rv64_ooo_lsu", "rv64_ooo_core"]
BOARD = ["rv64_axi_merge", "rv64_axi_split", "rv64_axi_halt", "rv64_virtio_regs", "rv64_board_ctl", "rv64_board_top"]
FPGA_FILES = ["rv64_axi_bram.sv", "rv64_fpga_top.sv"]
TOP = "rv64_fpga_top"
NAMES = {"inorder": "In-order core", "ooo": "Out-of-order core"}


def tool(name: str) -> str:
    for cand in (name, f"yowasp-{name}"):
        if shutil.which(cand):
            return cand
    sys.exit(f"{name} not found (pip install yowasp-{name})")


def prepare_sources() -> list[Path]:
    out = BUILD / "rtl"
    out.mkdir(parents=True, exist_ok=True)
    files = []
    for name in [f"{n}.sv" for n in SHARED + IN_ORDER + OUT_OF_ORDER + BOARD]:
        text = (ROOT / "rtl" / name).read_text()
        for pkg in ("rv64_pkg", "rv64_fpu_pkg"):
            if f"\n  import {pkg}::*;\n" in text:
                text = text.replace(f"\n  import {pkg}::*;\n", "\n", 1)
                text = re.sub(r"\nmodule ", f"\nimport {pkg}::*;\nmodule ", text, count=1)
        (out / name).write_text(text)
        files.append(out / name)
    for name in FPGA_FILES:
        shutil.copy(HERE / name, out / name)
        files.append(out / name)
    return files


class ToolError(RuntimeError):
    pass


def yosys(script: str, log: Path) -> None:
    # (from ROOT: the yowasp build only sees files below the current directory)
    proc = subprocess.run([tool("yosys"), "-q", "-l", str(log.relative_to(ROOT)), "-p", script],
                          capture_output=True, text=True, cwd=ROOT)
    if proc.returncode != 0:
        raise ToolError(f"yosys failed, see {log}\n{(proc.stderr or proc.stdout)[-1500:]}")


def by_type(node: dict) -> dict[str, int]:
    """Primitive counts of one `stat -json` node (parameterised variants such
    as `$paramod$...\\DSP48E1` are folded into DSP48E1)."""
    counts: dict[str, int] = {}
    for name, n in node.get("num_cells_by_type", {}).items():
        base = name.split("\\")[-1].lstrip("$")
        counts[base] = counts.get(base, 0) + int(n)
    return counts


def summarize_xilinx(c: dict[str, int]) -> dict[str, int]:
    pre = lambda *p: sum(v for k, v in c.items() if k.startswith(p))  # noqa: E731
    return {"LUT": sum(v for k, v in c.items() if re.fullmatch(r"LUT[1-6]", k)),
            "FF": sum(v for k, v in c.items() if k in ("FDRE", "FDSE", "FDCE", "FDPE")),
            "LUTRAM cells": pre("RAM32", "RAM64", "RAM128", "RAM256"),
            "CARRY4": c.get("CARRY4", 0), "MUXF7/8": pre("MUXF7", "MUXF8"),
            "DSP48E1": c.get("DSP48E1", 0), "RAMB18/36": pre("RAMB18E1", "RAMB36E1")}


def summarize_ecp5(c: dict[str, int]) -> dict[str, int]:
    return {"LUT4": c.get("LUT4", 0), "FF": c.get("TRELLIS_FF", 0),
            "CCU2C (carry)": c.get("CCU2C", 0), "DPR16X4 (LUTRAM)": c.get("TRELLIS_DPR16X4", 0),
            "PFUMX/L6MUX": c.get("PFUMX", 0) + c.get("L6MUX21", 0),
            "MULT18X18D": c.get("MULT18X18D", 0), "DP16KD (BRAM)": c.get("DP16KD", 0)}


class Run:
    def __init__(self, files: list[Path], rob: int, pnr: bool, fpu: bool, l2: str = "0") -> None:
        self.read = "read_verilog -sv " + " ".join(str(f.relative_to(ROOT)) for f in files) + "; "
        self.rob, self.pnr, self.fpu = rob, pnr, int(fpu)
        kb, _, ways = l2.partition(",")
        self.l2 = f"-set L2_KB {int(kb)} -set L2_WAYS {int(ways or 4)}" if int(kb) else ""

    def setup(self, core: str, top: str = TOP) -> str:
        """Read the RTL and pick the core."""
        l2 = self.l2 if top == TOP else ""                  # (the board's top has its own default)
        if core == "inorder":
            return f"{self.read}chparam -set OOO 0 -set FPU {self.fpu} {l2} {top}; "
        return f"{self.read}chparam -set OOO 1 -set ROB {self.rob} -set FPU {self.fpu} {l2} {top}; "

    def stat(self, core: str, tag: str, synth: str) -> dict:
        out = BUILD / f"{tag}_{core}.json"
        yosys(f"{self.setup(core)}{synth}; tee -q -o {out.relative_to(ROOT)} stat -json",
              BUILD / f"{tag}_{core}.log")
        return json.loads(out.read_text())

    # ------------------------------------------------------------------ jobs
    def check_board(self, core: str) -> list[str]:
        return self.check(core, "rv64_board_top")

    def check(self, core: str, top: str = TOP) -> list[str]:
        log = BUILD / f"check_{core}_{top}.log"
        yosys(f"{self.setup(core, top)}hierarchy -check -top {top}; proc; check -assert", log)
        latches = re.findall(r"^Latch inferred.*$", log.read_text(), re.M)
        return latches or ["accepted, no latches, no combinational loops"]

    def xilinx(self, core: str) -> list[str]:
        d = self.stat(core, "xilinx", f"synth_xilinx -family xc7 -top {TOP} -flatten")
        return table(summarize_xilinx(by_type(d["design"])))

    def breakdown(self, core: str) -> list[str]:
        d = self.stat(core, "breakdown", f"synth_xilinx -family xc7 -top {TOP}")
        rows = []
        for name, node in d["modules"].items():
            s = summarize_xilinx(by_type(node))
            # $paramod\name\PARAM=... or $paramod$hash\name
            short = next((p for p in name.split("\\") if p.startswith("rv64_") or p == TOP), name)
            rows.append((s["LUT"], s["FF"], s["LUTRAM cells"], short))
        out = ["| Module (one instance, without its submodules) | LUT | FF | LUTRAM cells |", "|---|---:|---:|---:|"]
        for lut, ff, ram, name in sorted(rows, reverse=True):
            if lut + ff >= 50:
                out.append(f"| `{name}` | {lut} | {ff} | {ram} |")
        return out

    def ecp5(self, core: str) -> list[str]:
        netlist = BUILD / f"ecp5_{core}_netlist.json"
        d = self.stat(core, "ecp5", f"synth_ecp5 -top {TOP} -json {netlist.relative_to(ROOT)}")
        out = table(summarize_ecp5(by_type(d["design"])))
        if not self.pnr:
            return out
        log = BUILD / f"nextpnr_{core}.log"
        log.unlink(missing_ok=True)
        cmd = [tool("nextpnr-ecp5"), "--85k", "--package", "CABGA381", "--json", str(netlist.relative_to(ROOT)),
               "--freq", "100", "--timing-allow-fail", "--seed", "1", "-l", str(log.relative_to(ROOT))]
        proc = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
        text = log.read_text() if log.exists() else proc.stderr
        fmax = re.findall(r"Max frequency for clock\s+'[^']*':\s+([\d.]+) MHz", text)
        util = re.findall(r"Info:\s+(TRELLIS_COMB|TRELLIS_FF|MULT18X18D|DP16KD):\s+(\d+)/\s*(\d+)", text)
        out += ["", "Placed and routed on an LFE5U-85F:", ""]
        out += [f"- {k}: {used} of {avail}" for k, used, avail in util[-4:]]
        if proc.returncode == 0 and fmax:
            out.append(f"- **Fmax {fmax[-1]} MHz**")
        else:
            why = re.findall(r"^ERROR: .*$", text, re.M)
            out.append(f"- no result: {why[-1] if why else 'nextpnr failed'} (see {log})")
        return out


def table(counts: dict[str, int]) -> list[str]:
    return ["| " + " | ".join(counts) + " |", "|" + "---:|" * len(counts),
            "| " + " | ".join(str(v) for v in counts.values()) + " |"]


TITLES = {"check": "elaboration", "check_board": "elaboration, board", "xilinx": "Xilinx 7-series, whole SoC",
          "breakdown": "Xilinx 7-series, by module", "ecp5": "Lattice ECP5, whole SoC"}


def main() -> int:
    ap = argparse.ArgumentParser(formatter_class=argparse.RawDescriptionHelpFormatter, description=__doc__)
    ap.add_argument("--core", choices=["inorder", "ooo", "both"], default="both")
    ap.add_argument("--jobs", default="breakdown,xilinx,ecp5", help="comma-separated list")
    ap.add_argument("-j", type=int, default=os.cpu_count() or 1, help="jobs at a time")
    ap.add_argument("--rob", type=int, default=32, help="out-of-order core's reorder buffer entries")
    ap.add_argument("--fpu", action="store_true", help="with F and D")
    ap.add_argument("--l2", default="0", help="second-level cache: KiB[,ways]")
    ap.add_argument("--no-pnr", action="store_true", help="skip nextpnr-ecp5")
    ap.add_argument("--check", action="store_true", help="only elaborate")
    ap.add_argument("--top", help="only this module, by itself")
    ap.add_argument("--set", action="append", default=[], metavar="NAME=VALUE", help="with --top: a parameter of it")
    args = ap.parse_args()
    kinds = ["check", "check_board"] if args.check else args.jobs.split(",")
    if bad := set(kinds) - set(TITLES):
        ap.error(f"unknown jobs: {', '.join(sorted(bad))}")
    cores = ["inorder", "ooo"] if args.core == "both" else [args.core]
    run = Run(prepare_sources(), args.rob, not args.no_pnr, args.fpu, args.l2)
    if args.top:
        netlist, out = BUILD / f"ecp5_{args.top}_netlist.json", BUILD / f"ecp5_{args.top}.json"
        params = "".join(f"chparam -set {p.replace('=', ' ')} {args.top}; " for p in args.set)
        yosys(f"{run.read}{params}synth_ecp5 -top {args.top} -json {netlist.relative_to(ROOT)}; "
              f"tee -q -o {out.relative_to(ROOT)} stat -json", BUILD / f"ecp5_{args.top}.log")
        print("\n".join(table(summarize_ecp5(by_type(json.loads(out.read_text())["design"])))))
        return 0
    jobs = [(core, kind) for kind in kinds for core in cores]
    print(f"{len(jobs)} jobs, {min(args.j, len(jobs))} at a time", flush=True)

    results: dict[tuple[str, str], list[str]] = {}
    failed = False
    start = time.time()

    def timed(core: str, kind: str) -> tuple[list[str], float]:
        t = time.time()
        return getattr(run, kind)(core), time.time() - t

    with ThreadPoolExecutor(max_workers=args.j) as pool:
        futures = {pool.submit(timed, *job): job for job in jobs}
        for fut in as_completed(futures):
            core, kind = futures[fut]
            title = f"{NAMES[core]}: {TITLES[kind]}"
            try:
                lines, secs = fut.result()
                results[core, kind] = lines
                print(f"\n{title} ({secs / 60:.1f} min)\n" + "\n".join(lines), flush=True)
            except ToolError as e:
                failed = True
                results[core, kind] = [f"FAILED: {e}"]
                print(f"\n{title}: FAILED\n{e}", flush=True)

    report = ["# FPGA estimate", ""]
    for core, kind in jobs:                      # in a fixed order, whatever finished first
        report += [f"## {NAMES[core]}: {TITLES[kind]}", "", *results[core, kind], ""]
    (BUILD / "report.md").write_text("\n".join(report))
    print(f"\n{(time.time() - start) / 60:.1f} min in all; report: {BUILD / 'report.md'}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
