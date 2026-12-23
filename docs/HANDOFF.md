# Handoff

State as of 22 December 2026, moved from a Claude chat to Claude Code. The README
says what the design is; this file has what it doesn't: setup, where things
stand, lessons, and what comes next.

## Setup

Needs Linux, macOS or WSL2 on Windows. Versions this was last tested with:

| Tool | Version | Note |
|---|---|---|
| Verilator | 5.040 | **5.036 or newer.** Distribution packages are often older; then build it from source |
| Python | 3.13 | `pip install -r requirements.txt` in a virtual environment |
| cocotb / pytest / pytest-xdist | 2.1.0 / 9.1.1 / 3.9.0 | |
| `riscv64-unknown-elf-gcc` | 13.2 | Ubuntu: `gcc-riscv64-unknown-elf`. Other name: set `RISCV_PREFIX` |
| Icarus Verilog | 12 | optional second simulator |
| Yosys / nextpnr-ecp5 | 0.72 / 0.11 | optional. Native builds are faster than the `yowasp-` packages, which are limited to 4 GB |

```
git init && git add -A && git commit -m "Import: in-order and out-of-order RV64 cores"
make lint
CORE=ooo scripts/t.sh "directed"      # first sign of life
make && CORE=ooo make                 # the baseline
```

`make` clones riscv-tests and riscv-arch-test into `third_party/` (needs network).

**Expected baseline**, before changing anything:

| | Passed | Skipped |
|---|---:|---:|
| In-order | 1139 | 81 |
| Out-of-order | 1148 | 72 |

Skipped: the other core's own tests, 4 riscv-tests (README) and 38 comparisons that need Berkeley
TestFloat's generator. The 316 F and D tests of riscv-arch-test take half of the time.

If the build fails with `clearEvalNeeded is not a member of VerilatedVpi`, an old
Verilator comes first on `PATH`.

## Where things stand

- Both cores have F and D, boot Linux, and run Ubuntu 24.04's own programs in simulation
  (`linux/README.md`). Neither has run on a board.
- **Target board: RFSoC 4x2** (Zynq UltraScale+ ZU48DR: about 425,000 LUTs, 4,272 DSPs, 38 Mb
  of BRAM, 4 GB of DDR4 on the programmable logic). Size is no longer the limit there, clock and
  wiring are. The ECP5 clocks in `fpga/README.md` only compare versions of this design; Vivado
  has to say what the real one is.
- Speed (cycles) and test tables: README. Where the OOO core loses time:
  `docs/ooo.md`, "Where the cycles go".
- 528 injected bugs, all caught. Those in files that floating point didn't change were last run
  before it. Also not run on the final version: Icarus beyond a subset, and `MUL_LATENCY=1`
  beyond directed, random and timing tests.

## Next steps, in the order I'd take them

1. **Bigger caches, the I$ first.** Measured on the in-order core over the first 100 million
   cycles of an Ubuntu session: IPC 0.75 with zero-wait memory, 0.33 with 30 cycles before each
   read. Fetch has nothing to deliver in 23% and 54% of all cycles. Page walks take 2.6% and 0.1%, so the
   TLBs can wait. Misses per 1000 instructions, from the recorded line addresses (the model
   matches the RTL's counts for 4 KiB within 1%):

   | | I$ | I$ with next-line prefetch, at best | D$ |
   |---|---:|---:|---:|
   | 4 KiB, 2-way (now) | 63 | 13 | 31 |
   | 8 KiB, 2-way | 39 | 10 | 25 |
   | 16 KiB, 4-way | 26 | 6 | 19 |
   | 32 KiB, 4-way | 19 | 4 | 15 |
   | 64 KiB, 8-way | 6 | 2 | 13 |

   Both caches are indexed by the page offset, so a way can't be larger than 4 KiB: 8 KiB needs only
   `SETS = 128`, 16 KiB needs 4 ways. "At best" assumes that a prefetched line arrives in time.
2. **The board.** A Vivado project for the RFSoC 4x2: the core's AXI4 port to the DDR4 controller,
   UART and PLIC on the I/O port, a serial line, the kernel and disk loaded by the ARM cores.
   Its first report says what to do about the clock.
3. **Clock speed.** Known limits, in-order: a load that misses beside a store hit decides the
   store's D$ write in the same cycle (`st_clash`; shared with the OOO core), and ID does align,
   expand, decode and issue in one cycle (splitting it: another bubble per mispredict, about 2%
   more cycles). OOO: never measured. Expect select + register read, and decode + rename, to need
   separate stages; `rv64_ooo_rename`, `_iq` and `_lsu` still have the accidental multipliers (see
   Lessons). A pipeline stage costs IPC: benchmark each one.
4. **Devices that write to memory**: caches that notice (or software flushes) and a `FENCE` that
   does something. Needed for fast storage and network.
5. Several write-backs in flight, then early refills for waiting stores. Tried
   alone, early refills gained 1-3% and were dropped; `scatter` needs both.
6. Size, if it matters again: the payload arrays in `rv64_ooo_core` have two write ports; split into
   odd and even ROB entries each bank needs one. A register file of their own for f registers.
7. Direct jumps redirected at decode; Sstc and hardware A/D updates (Svadu) for Linux.

## Decisions to keep, unless there's a reason

- The in-order core stays in the project and stays the default.
- `FENCE` is a no-op: one hart, no other bus master. DMA would change that.
- Misaligned accesses trap; A/D bits are set by software; no PMP entries.
- OOO: CSR and system instructions run alone. A load that read too early is fetched
  again once it is the oldest instruction, not repaired in place.
- One parameter, `ROB`, also sets the number of physical registers (64 + ROB, or 32 + ROB
  without F and D).
- x and f registers of the OOO core share their physical registers: simpler, but bigger.
- FP results and flags are compared per instruction, never only at the end of a program.

## Lessons

- **An index into packed elements whose width isn't a power of two becomes a
  multiplier** in Yosys (`arr[i]` with 38-bit elements). Use a loop with
  `if (idx == i)`, or an AND-OR read.
- **Route before believing a clock number.** The estimate after placement was 8.6-13
  MHz where the routed result was 11-20. Compare at least two seeds: they differ by
  up to 15%. `--router router2` finishes; now and then a seed never does.
- **Trust a measurement only once something moves.** A size sweep once gave the
  same cycles everywhere; the parameters were fine, another limit hid them all.
  Trace a steady-state stretch before explaining a number.
- **Two limits can hide each other.** Removing either alone does nothing.
- **Random tests miss one-cycle windows.** Sweep the event over every cycle
  (`test_false_jump_and_interrupt`, `test_squashed_walk`).
- **A directed test may miss its target.** Count the event it is for. Usual causes:
  cache lines in the same set, dirty victims, cold I$, a divide that ends early.
- **Look for speculative side effects by reading.** The worst bug, a wrong-path
  store reaching the TLB through a page walk, was found that way, not by a test.
- A mutant that nothing can catch may point at redundant logic: delete the logic.

## Debugging

- Test output: `build/core/<test>/` (assembly, ELF, `result.json` with commits,
  traps and counters). `scripts/t.sh` leaves the whole log in `build/last.log`.
- A test that commits nothing for 20000 cycles stops as a hang and prints the OOO
  core's state (`tests/common/ooo_debug.py`).
- `WAVES=1` writes waveforms. For OOO questions a few lines in a cocotb monitor that
  print events per cycle were usually quicker than waves.
- One mutant by hand: `python3 scripts/mutation_check.py -k NAME`.
