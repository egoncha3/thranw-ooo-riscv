"""Build riscv-tests programs for the "v" environment (env/v) on this SoC.

env/v runs each user-mode test under Sv39 with a small supervisor kernel
(vm.c) that demand-pages the test and sets A/D bits in software on page
faults, so it exercises the MMU, S/U modes and trap delegation together.

Upstream's kernel reaches `tohost` through its DRAM mapping, but this SoC's
TOHOST register is MMIO at 0xF000_0000. A patched copy of env/v (made at
build time; the upstream files stay untouched) maps one more kernel
megapage onto that MMIO page and writes TOHOST there. Everything else is
upstream code.
"""

from __future__ import annotations

import hashlib
import os
import shutil
from pathlib import Path

import toolchain

TOHOST_PA = 0xF000_0000
TOHOST_KVA = 0xFFFF_FFFF_FFC0_0000      # kernel_l2pt[510]: the megapage below the kernel's

_PATCHES = [
    # assemble without F: the same encoding as `fssr x0` (csrw fcsr, x0)
    ('asm ("jal %0, 1f; fssr x0; 1:" : "=r"(fssr));',
     'asm ("jal %0, 1f; .word 0x00301073; 1:" : "=r"(fssr));'),
    # do_tohost: one store to the MMIO register (its reads return 0 anyway)
    ("static void do_tohost(uint64_t tohost_value)\n{\n  while (tohost)\n    fromhost = 0;\n"
     "  tohost = tohost_value;\n}",
     "static void do_tohost(uint64_t tohost_value)\n{\n"
     f"  *(volatile uint64_t*){TOHOST_KVA:#x}UL = tohost_value;\n}}"),
    # map the MMIO megapage next to the kernel's (supervisor R/W, not U, not X)
    ("  kernel_l2pt[PTES_PER_PT-1] = (DRAM_BASE/RISCV_PGSIZE << PTE_PPN_SHIFT) | PTE_V | PTE_R | "
     "PTE_W | PTE_X | PTE_A | PTE_D;\n",
     "  kernel_l2pt[PTES_PER_PT-1] = (DRAM_BASE/RISCV_PGSIZE << PTE_PPN_SHIFT) | PTE_V | PTE_R | "
     "PTE_W | PTE_X | PTE_A | PTE_D;\n"
     f"  kernel_l2pt[PTES_PER_PT-2] = (({TOHOST_PA:#x}UL)/RISCV_PGSIZE << PTE_PPN_SHIFT) | PTE_V | "
     "PTE_R | PTE_W | PTE_A | PTE_D;\n"),
]


def patched_env(riscv_tests: Path, work: Path) -> Path:
    """A patched copy of env/v under `work` (rebuilt when missing)."""
    # the whole env/ tree: env/v includes ../p/riscv_test.h and ../encoding.h
    dst = work / "env"
    if (dst / "v" / "vm.c").exists():
        return dst / "v"
    tmp = work / f"env.{os.getpid()}.tmp"              # (several pytest workers may get here at once)
    shutil.rmtree(tmp, ignore_errors=True)
    shutil.copytree(riscv_tests / "env", tmp)
    vm = tmp / "v" / "vm.c"
    text = vm.read_text()
    for old, new in _PATCHES:
        assert text.count(old) == 1, f"env/v patch no longer applies: {old[:60]!r}"
        text = text.replace(old, new)
    vm.write_text(text)
    # The bare-metal toolchain has no libc headers: declare what env/v uses
    libc = tmp / "libc"
    libc.mkdir()
    (libc / "string.h").write_text(
        "#pragma once\n#include <stddef.h>\n"
        "void* memcpy(void*, const void*, size_t);\nvoid* memset(void*, int, size_t);\n"
        "size_t strlen(const char*);\nint strcmp(const char*, const char*);\n"
        "int memcmp(const void*, const void*, size_t);\nchar* strcpy(char*, const char*);\n"
        "long atol(const char*);\n")
    (libc / "stdio.h").write_text("#pragma once\n")
    (libc / "ctype.h").write_text(
        "#pragma once\nstatic inline int isspace(int c)"
        " { return c == ' ' || (c >= '\\t' && c <= '\\r'); }\n"
        "static inline int isdigit(int c) { return c >= '0' && c <= '9'; }\n")
    try:
        tmp.rename(dst)
    except OSError:                                    # another worker was first
        shutil.rmtree(tmp)
    return dst / "v"


def build(riscv_tests: Path, src: Path, tid: str, work: Path, march: str) -> tuple[Path, bytes]:
    """Compile one test for env/v. Returns (elf, image); the image includes
    .bss as zeros (vm.c's page tables live there; RAM powers up as NOPs)."""
    env = patched_env(riscv_tests, work.parent)
    work.mkdir(parents=True, exist_ok=True)
    elf = work / f"{tid}.elf"
    entropy = "0x" + hashlib.md5(tid.encode()).hexdigest()[:7]
    toolchain.run([
        toolchain.PREFIX + "gcc", f"-march={march}", "-mabi=lp64", "-static", "-mcmodel=medany",
        "-fvisibility=hidden", "-nostdlib", "-nostartfiles", "-std=gnu99", "-O2",
        f"-DENTROPY={entropy}", f"-I{env}", f"-I{env.parent / 'libc'}",
        f"-I{riscv_tests / 'isa' / 'macros' / 'scalar'}",
        f"-T{toolchain.LINK_LD}", str(env / "entry.S"), str(env / "vm.c"),
        str(env / "string.c"), str(src), "-o", str(elf)])
    image = toolchain.elf_to_image(elf)
    end = toolchain.symbols(elf)["_end"] - toolchain.BASE_ADDR
    return elf, image + bytes(max(0, end - len(image)))
