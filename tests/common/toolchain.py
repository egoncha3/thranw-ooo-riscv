"""Helpers to assemble/link RISC-V programs and turn them into $readmemh files."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SW = ROOT / "sw"
LINK_LD = SW / "link.ld"
BASE_ADDR = 0x8000_0000


def _find_prefix() -> str:
    env = os.environ.get("RISCV_PREFIX")
    if env:
        return env
    for prefix in ("riscv64-unknown-elf-", "riscv32-unknown-elf-",
                   "riscv-none-elf-", "riscv64-linux-gnu-"):
        if shutil.which(prefix + "gcc"):
            return prefix
    raise RuntimeError("No RISC-V GCC found; set RISCV_PREFIX (e.g. riscv64-unknown-elf-)")


PREFIX = _find_prefix()
CFLAGS = ["-mabi=lp64", "-static", "-mcmodel=medany",
          "-fvisibility=hidden", "-nostdlib", "-nostartfiles",
          "-Wl,--no-relax", f"-T{LINK_LD}"]


def run(cmd: list[str]) -> str:
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"command failed: {' '.join(map(str, cmd))}\n{proc.stdout}{proc.stderr}")
    return proc.stdout


DEFAULT_MARCH = "rv64imac_zba_zbb_zbs_zicsr_zifencei"


def compile_asm(src: Path, out_elf: Path, includes: list[Path] = (),
                defines: list[str] = (), march: str = DEFAULT_MARCH) -> Path:
    out_elf.parent.mkdir(parents=True, exist_ok=True)
    cmd = [PREFIX + "gcc", f"-march={march}", *CFLAGS, *(f"-I{p}" for p in includes),
           *(f"-D{d}" for d in defines), str(src), "-o", str(out_elf)]
    run(cmd)
    return out_elf


def elf_to_image(elf: Path) -> bytes:
    """Flat binary image starting at BASE_ADDR."""
    bin_path = elf.with_suffix(".bin")
    run([PREFIX + "objcopy", "-O", "binary", str(elf), str(bin_path)])
    return bin_path.read_bytes()


def image_to_hex(image: bytes, hex_path: Path) -> Path:
    """One 64-bit little-endian doubleword per line, starting at RAM doubleword 0."""
    lines = []
    for i in range(0, len(image), 8):
        dword = int.from_bytes(image[i:i + 8].ljust(8, b"\0"), "little")
        lines.append(f"{dword:016x}")
    hex_path.write_text("\n".join(lines) + "\n")
    return hex_path


def symbols(elf: Path) -> dict[str, int]:
    out = run([PREFIX + "nm", str(elf)])
    syms = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 3:
            syms[parts[2]] = int(parts[0], 16)
    return syms
