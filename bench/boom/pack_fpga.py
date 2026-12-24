#!/usr/bin/env python3
"""BoomTile (BOOM's core with its L1 caches, TLBs and FPU; no L2) of `FPGA=1 generate.sh` -> fpga/vivado/boom/boom_<size>.tar.gz"""
import io, re, sys, tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
B = ROOT / "build" / "boom"
G = B / "chipyard" / "generators"
OUT = ROOT / "fpga" / "vivado" / "boom"
for size in sys.argv[1:] or ["medium", "large", "mega"]:
    src = {f.stem: f.read_text() for f in (B / f"fpga_{size}_256").glob("*.*v")}
    todo, need = ["BoomTile"], {}
    while todo:
        m = todo.pop()
        if m in need:
            continue
        need[m] = src[m]
        todo += [w for w in set(re.findall(r"^\s+(\w+) (?:#\(.*?\) )?\w+ \($", src[m], re.M)) if w in src]
    unknown = {w for t in need.values() for w in re.findall(r"^  (\w+) \w+ \($", t, re.M)} - set(src) - {"module"}
    # firtool marks every memory with asynchronous reads "distributed", also those that write at several ports (register
    # files), which LUT-RAM can't: there the tool is to take flip-flops, as Chipyard's own FPGA flow without the mark does
    multi = [n for n, t in need.items() if "ram_style" in t and len(set(re.findall(r"^ .*\b(R?W\d+)_en\b.*,$", t.split(");")[0], re.M))) > 1]
    for n in multi:
        need[n] = re.sub(r'  \(\* ram_style = "distributed" \*\)\n', "", need[n])
    print(size, "several write ports:", " ".join(sorted(multi)))
    OUT.mkdir(parents=True, exist_ok=True)
    texts = {f"boom_{size}/{n}.sv": t for n, t in need.items()}
    for name, path in {"BOOM": G / "boom/LICENSE", "BOOM.SiFive": G / "boom/LICENSE.SiFive", "rocket-chip.Berkeley": G / "rocket-chip/LICENSE.Berkeley",
                       "rocket-chip.SiFive": G / "rocket-chip/LICENSE.SiFive", "rocket-chip.jtag": G / "rocket-chip/LICENSE.jtag",
                       "hardfloat": G / "hardfloat/LICENSE"}.items():
        if path.exists():
            texts[f"boom_{size}/LICENSE.{name}"] = path.read_text()
        else:
            print("no", path)
    with tarfile.open(OUT / f"boom_{size}.tar.gz", "w:gz") as tar:
        for n, t in sorted(texts.items()):
            info = tarfile.TarInfo(n); data = t.encode(); info.size = len(data); info.mode = 0o644
            tar.addfile(info, io.BytesIO(data))
    print(size, len(need), "modules,", (OUT / f"boom_{size}.tar.gz").stat().st_size // 1024, "KiB; not found:", unknown or "none")
