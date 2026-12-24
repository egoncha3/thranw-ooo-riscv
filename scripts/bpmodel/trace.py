"""Branch trace of a benchmark, from the reference simulator, for model.cpp:

    python3 scripts/bpmodel/trace.py bench/branchbench.c rv64imac_zba_zbb_zbs build/bb.tr

One 24-byte record per control-flow instruction (pc, next pc, kind, length, rd, rs1, instruction count),
and one of kind 9 at every read of mcycle: they bracket the measured kernels."""
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tests" / "common"), str(ROOT / "tests" / "bench")]
import iss  # noqa: E402
import toolchain  # noqa: E402
from test_bench import CFLAGS  # noqa: E402

src, isa, out = sys.argv[1:4]
work = Path(out).with_suffix("")
work.mkdir(parents=True, exist_ok=True)
toolchain.run([toolchain.PREFIX + "gcc", f"-march={isa}_zicsr", *CFLAGS, str(ROOT / "bench/crt0.S"), src, "-o", str(work / "b.elf")])
m = iss.RV64(toolchain.elf_to_image(work / "b.elf"))
recs, execute = bytearray(), m._execute


def traced(inst: int, length: int, raw: int):
    pc, op = m.pc, inst & 0x7F
    r = execute(inst, length, raw)
    if op in (0x63, 0x6F, 0x67):                          # branch, JAL, JALR: kinds 0, 1, 2
        kind = (0x63, 0x6F, 0x67).index(op)
        recs.extend(struct.pack("<QQBBBBI", pc, m.pc, kind, length, inst >> 7 & 31 if kind else 0, inst >> 15 & 31, m.retired))
    elif op == 0x73 and inst >> 20 == 0xB00:
        recs.extend(struct.pack("<QQBBBBI", pc, m.pc, 9, length, 0, 0, m.retired))
    return r


m._execute = traced
res = m.run()
Path(out).write_bytes(recs)
print(out, res.halted_by, "instructions", res.retired, "records", len(recs) // 24)
