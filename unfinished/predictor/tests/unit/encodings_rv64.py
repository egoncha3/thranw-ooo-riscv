"""Assemble RV64 instructions with the GNU assembler and return the words."""

from __future__ import annotations

import tempfile
from pathlib import Path

import toolchain


def assemble_many(lines: list[str]) -> list[int]:
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        src = tmp / "x.S"
        src.write_text(".text\n.option norvc\n.option norelax\n" + "\n".join(lines) + "\n")
        obj = tmp / "x.o"
        bin_ = tmp / "x.bin"
        toolchain.run([toolchain.PREFIX + "as", "-march=rv64ima_zba_zbb_zbs_zicsr_zifencei", "-mabi=lp64",
                       str(src), "-o", str(obj)])
        toolchain.run([toolchain.PREFIX + "objcopy", "-O", "binary", "-j", ".text",
                       str(obj), str(bin_)])
        data = bin_.read_bytes()
    words = [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)]
    if len(words) != len(lines):
        raise RuntimeError(f"assembled {len(words)} words for {len(lines)} lines")
    return words


if __name__ == "__main__":
    print([hex(w) for w in assemble_many(["addi x1, x0, 1", "beq x1, x2, .+8"])])
