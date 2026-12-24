#!/usr/bin/env python3
"""Assembles programs/*.S into programs.h (needs a RISC-V compiler; the result is in the repository)."""
import subprocess
import sys
import tempfile
from pathlib import Path

here = Path(__file__).resolve().parent


def header() -> str:
    out = "/* Made by programs/pack.py from the sources beside it: RV64 machine code for 0x8000_0000 */\n"
    for src in sorted(here.glob("*.S")):
        with tempfile.TemporaryDirectory() as d:
            elf, bin_ = Path(d) / "a.elf", Path(d) / "a.bin"
            subprocess.run(["riscv64-unknown-elf-gcc", "-march=rv64ima", "-mabi=lp64", "-mcmodel=medany", "-nostdlib", "-Ttext=0x80000000",
                            "-Wl,--no-relax", str(src), "-o", str(elf)], check=True)
            subprocess.run(["riscv64-unknown-elf-objcopy", "-O", "binary", str(elf), str(bin_)], check=True)
            data = bin_.read_bytes()
        data += bytes(-len(data) % 8)
        words = [f"0x{int.from_bytes(data[i:i + 4], 'little'):08x}" for i in range(0, len(data), 4)]
        out += f"static const uint32_t prog_{src.stem}[] = {{\n"
        out += "".join("    " + ", ".join(words[i:i + 8]) + ",\n" for i in range(0, len(words), 8)) + "};\n"
    return out


if __name__ == "__main__":
    if "--check" in sys.argv:
        sys.exit(header() != (here.parent / "programs.h").read_text())
    (here.parent / "programs.h").write_text(header())
