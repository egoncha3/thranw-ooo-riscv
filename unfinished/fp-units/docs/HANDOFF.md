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
| In-order | 637 | 35 (31 OOO-only, 4 known) |
| Out-of-order | 645 | 27 (23 in-order-only, 4 known) |

From full runs. After them, one line of `rv64_fetch` was rewritten for Icarus and one
directed test extended; a 105-test subset per core then gave identical cycles.

If the build fails with `clearEvalNeeded is not a member of VerilatedVpi`, an old
Verilator comes first on `PATH`.

## Where things stand

- Both cores pass everything. 307 injected bugs, 307 caught. The 108 in
  `rv64_core`, `_fetch`, `_bpu`, `_tlb`, `_dmem` and `_icache` were run after the clock
  speed work, the others before the `rv64_fetch` rewrite.
- Last feature finished: speculative loads in the OOO core. Since then: `rv64_fetch`
  keeps PC and target once per fetch group (16,441 -> 2,006 LUTs, same cycles).
- Speed (cycles) and test tables: README. Where the OOO core loses time:
  `docs/ooo.md`, "Where the cycles go".
- **Weak spot: FPGA.** Little has been tuned for one since v4. In-order SoC 25,743
  Xilinx LUTs and about 21.5 MHz on ECP5 (routed); OOO about 97,000
  LUTs, clock never measured. Neither has run on a board. Details: `fpga/README.md`.
- Icarus has only run a subset of v7. `MUL_LATENCY=1` passes the directed,
  random and timing tests.

## Next steps, in the order I'd take them

1. **`rv64_ooo_prf`** (33,900). LUT-RAM banks, one per write port, with a live-value
   table, as `rv64_regfile` does. Banks can't be reset: use `initial` for simulation.
2. **Payload arrays in `rv64_ooo_core`** (part of its 22,000). They have two write
   ports; split them into odd and even ROB entries so each bank has one.
3. **Clock speed.** The in-order core went from about 11 to about 19.5 MHz without
   costing cycles, then to about 21.5 with a registered redirect (3 bubbles per
   mispredict, not 2: 2% more cycles). Next, both needed for much more: let a load that
   misses beside a store hit not decide the store's D$ write in the same cycle
   (`st_clash`; shared with the OOO core), and split ID into align/expand and
   decode/issue (another bubble per mispredict, about 2% more cycles again).
   `rv64_ooo_rename`, `rv64_ooo_iq` and `rv64_ooo_lsu` still have the accidental
   multipliers (see Lessons).
   In the OOO core expect select + register read, and decode + rename, to need
   separate stages. A pipeline stage costs IPC: benchmark each one.
4. Several write-backs in flight, then early refills for waiting stores. Tried
   alone, early refills gained 1-3% and were dropped; `scatter` needs both.
5. Better branch prediction (qsort), jumps redirected at decode.
6. Bigger: F/D extensions, and Linux (OpenSBI, UART, device tree, more RAM).

Steps 1-2 shouldn't change behaviour. Benchmarks must stay **cycle-identical**,
which makes them quick to check. Baseline for the OOO core: matmul 17371,
qsort 48825, crc32 90141, sieve 38764.

## Decisions to keep, unless there's a reason

- The in-order core stays in the project and stays the default.
- `FENCE` is a no-op: one hart, no other bus master. DMA would change that.
- Misaligned accesses trap; A/D bits are set by software; no PMP entries.
- OOO: CSR and system instructions run alone. A load that read too early is fetched
  again once it is the oldest instruction, not repaired in place.
- One parameter, `ROB`, also sets the number of physical registers (32 + ROB).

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
