"""Commit checking: replay an RTL commit log on the reference ISS.

sim.run_program(..., commit_log=True) returns every committed instruction
(pc, encoding, register write, store). check_commits runs the ISS on the
same image, compares each instruction it retires with the next RTL commit,
and fails at the first difference with the commits leading up to it.
Interrupts the RTL took are replayed at the same instruction.

One entry per committed instruction, oldest first (program_tb.log_commits):

  [pc, inst, rd, wdata, st_addr, st_be, st_data, fflags]

  inst     the encoding as fetched (16 or 32 bits), 0: not traced
  rd       the register written, -1: none. 0..31 is x0..x31, 32..63 is f0..f31
  wdata    its new value, all 64 bits. For an f register that is the register
           itself, so a single comes with its NaN box (upper 32 bits all 1)
  st_*     doubleword address (-1: no store), byte enables, data in its lanes.
           FSW and FSD appear like SW and SD
  fflags   the flags this instruction raised (NV DZ OF UF NX = bits 4..0), 0 if
           none: what it ORs into fcsr, whether or not the bit was already set.
           Not the accumulated value, and 0 for a CSR write to fflags / fcsr

The first seven are what both cores log today. The last one, and rd >= 32,
belong to the floating point (check_commits(.., fpu=True)): a proposal for
the RTL to follow. On rv64_soc's trace ports that is, for each retire lane
(lane 1: retire_rd1, retire_fflags1):

  retire_rd       6 bits, bit 5 set for an f register (retire_we as today;
                  f0 is an ordinary register, so rd = 32 with retire_we = 1)
  retire_fflags   5 bits, 0 for anything but an FP operation that raised flags
  late_wb_fflags  5 bits, valid with late_wb_valid: the flags of an instruction
                  that committed before its result was known (retire_late), if
                  FP operations ever do that. Its retire_fflags counts too
                  (they are ORed), so it is 0 at retirement

mstatus.FS isn't logged: the programs read mstatus, and those reads are
compared like any other register write.
"""

from __future__ import annotations

from iss import RV64

IRQ_BIT = 1 << 63


TOHOST = 0xF000_0000


def until_tohost(commits: list[list[int]]) -> list[list[int]]:
    """The log up to the store that ended the test (the testbench may log a
    commit or two after it; the ISS stops right there)."""
    for i, c in enumerate(commits):
        if c[4] == TOHOST and c[5] & 1 and c[6] & 0xFFFF_FFFF:
            return commits[:i + 1]
    return commits


def check_commits(name: str, image: bytes, res: dict, fpu: bool | None = None,
                  shared: list[tuple[int, int]] = ()) -> RV64:
    """fpu: the core has F and D (None: it has them if its log carries fflags).
    shared: address ranges that another core writes, too (peer.check_order looks at what was read there)."""
    irqs = [tuple(t) for t in res["traps"] if t[0] & IRQ_BIT]
    res = dict(res, commits=until_tohost(res["commits"]))
    if fpu is None:
        fpu = any(len(c) > 7 for c in res["commits"][:1])
    iss = RV64(image, irq_schedule=irqs, rtl_commits=res["commits"], fpu=fpu)
    iss.shared = list(shared)
    ref = iss.run()
    iss.result = ref
    assert ref.tohost == res["tohost"], f"{name}: ISS ended with TOHOST={ref.tohost}"
    assert iss.commit_idx == len(res["commits"]), \
        f"{name}: RTL committed {len(res['commits'])} instructions, ISS {iss.commit_idx}"
    return iss
