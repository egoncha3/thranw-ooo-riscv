"""The parts for the RFSoC 4x2 (docs/board.md): the ARM's view of the processor."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "common"))

import sim  # noqa: E402
import toolchain  # noqa: E402

HELLO = """
  .globl _start
_start:
  li   s0, 0xF0001000        # UART
  li   s1, 0xF0000000
  li   t0, 0
  li   t1, 2500
1: lbu  t2, 40(s0)           # LSR: room?
  andi t2, t2, 0x20
  beqz t2, 1b
  li   t3, 90
  remu t3, t0, t3
  addi t3, t3, 33
  sb   t3, 0(s0)
  addi t0, t0, 1
  bne  t0, t1, 1b
2: lbu  t2, 40(s0)           # echo until a 0 comes
  andi t2, t2, 1
  beqz t2, 2b
  lbu  t3, 0(s0)
  beqz t3, 4f
3: lbu  t2, 40(s0)
  andi t2, t2, 0x20
  beqz t2, 3b
  sb   t3, 0(s0)
  j    2b
4: lwu  t3, 8(s1)            # the word from the ARM
  sw   t3, 0(s1)
5: j    5b
"""

# Lines of 4 equal doublewords over 16 KiB, twice, with stores that miss, evictions, atomics, uncached
# writes and reads between them. Only cbo.zero could write a line at once, so a line counts
# only after cbo.flush: until then the ARM sees the old one
STORM = """
  .globl _start
_start:
  li   s0, 0xF0001000
  li   s1, 0x80008000
  li   s2, 0x8000C000
  li   s4, 1                 # round
  li   s6, 0x80010000        # beside it: other lines, read
round:
  mv   t0, s1
1: slli t1, t0, 32
  or   t1, t1, s4
  sd   t1, 0(t0)
  ld   t4, 0(s6)
  sd   t1, 8(t0)
  sd   t1, 16(t0)
  addi s6, s6, 96
  sd   t1, 24(t0)
  .insn i 0x0F, 2, x0, t0, 2 # cbo.flush: the whole line goes out
  andi t2, t0, 0x60
  bnez t2, 2f
  sb   t2, 56(s0)            # uncached: the UART's scratch register
  lbu  t2, 56(s0)
  bnez t2, bad
2: addi t0, t0, 32
  bne  t0, s2, 1b
  mv   t0, s1                # and everything is there
3: slli t1, t0, 32
  or   t1, t1, s4
  ld   t2, 0(t0)
  bne  t2, t1, bad
  ld   t2, 24(t0)
  bne  t2, t1, bad
  addi t0, t0, 32
  bne  t0, s2, 3b
  li   t3, 1
  li   t4, 0xF0000000
  sw   t3, 0(t4)
  addi s4, s4, 1
  li   s6, 0x80010000
  j    round
bad:
  li   t3, 3
  li   t4, 0xF0000000
  sw   t3, 0(t4)
4: j   4b
"""

PARAMS = (("L2_KB", 4), ("OOO", int(sim.OOO)), ("RX_PACE", 6))
MEMORIES = {"fast": [], "slow": ["+mem_minlat=25", "+mem_maxlat=6", "+mem_aw_waits=1", "+mem_seed=3"]}


def image(name: str, asm: str, work: Path) -> str:
    work.mkdir(parents=True, exist_ok=True)
    src = work / f"{name}.S"
    src.write_text(asm)
    toolchain.compile_asm(src, work / f"{name}.elf")
    out = work / f"{name}.bin"
    out.write_bytes(toolchain.elf_to_image(work / f"{name}.elf"))
    return str(out)


@pytest.mark.parametrize("memory", MEMORIES)
@pytest.mark.parametrize("test", ["window_random", "registers", "hello", "stop_anywhere"])
def test_board(test, memory):
    if test == "registers" and memory == "slow":
        pytest.skip("the same")
    work = sim.BUILD / "unit" / f"board_{test}_{memory}"
    env = {"HELLO": image("hello", HELLO, work), "STORM": image("storm", STORM, work), "OOO": str(int(sim.OOO)), "BOARD_L2_KB": str(dict(PARAMS)["L2_KB"])}
    sim.run_test("rv64_board_sim", "tb_board", work, test_filter=test, params=PARAMS, plusargs=MEMORIES[memory], extra_env=env)


def test_halt():
    sim.run_test("rv64_axi_halt", "tb_halt", sim.BUILD / "unit" / "halt")


def test_programs_header():
    """The machine code in the ARM's program is what its sources say."""
    subprocess.run([sys.executable, str(sim.ROOT / "fpga/rfsoc4x2/host/programs/pack.py"), "--check"], check=True)


def test_virtio_regs():
    sim.run_test("rv64_virtio_regs", "tb_virtio", sim.BUILD / "unit" / "virtio_regs", params=(("WAIT", 6),))


def test_l2_memory_that_waits_for_data():
    """The second-level cache's memory takes a write's address only when it sees the data."""
    sim.run_test("rv64_l2_tb", "tb_l2", sim.BUILD / "unit" / "l2_aw_waits", test_filter="l2_random", params=(("L2_KB", 1),),
                 plusargs=["+mem_maxlat=4", "+mem_minlat=10", "+mem_seed=5", "+mem_aw_waits=1"], extra_env={"TB_L2_CASES": "miss waits: no free MSHR;read takes over a prefetch"})
