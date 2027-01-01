# Handoff

State as of 25 December 2026, moved from a Claude chat to Claude Code. The README
says what the design is; this file has what it doesn't: setup, where things
stand, lessons, and what comes next.

## Setup

Needs Linux, macOS or WSL2 on Windows. On an empty Ubuntu machine, `scripts/setup_ubuntu.sh`
installs everything for the tests. Versions this was last tested with:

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
| In-order, everything | 1343 | 143 |
| In-order, `L2_KB=256`, `tests/core` | 470 | 113 |
| Out-of-order, everything | 1367 | 119 |
| Out-of-order, `L2_KB=256`, `tests/core` | 497 | 86 |
| Out-of-order, `ROB=64`, `tests/core` | 507 | 76 |
| Out-of-order, `WIDTH=2`, `tests/core` | 505 | 78 |

(Measured at commit c81a023, whose code is this release's. Also run there: 4,000 stress programs, 496 injected bugs, all caught.)

Skipped: the other core's own tests, 4 riscv-tests (README) and 38 comparisons that need Berkeley
TestFloat's generator. The 316 F and D tests of riscv-arch-test take half of the time.

If the build fails with `clearEvalNeeded is not a member of VerilatedVpi`, an old
Verilator comes first on `PATH`.

## Where things stand

- Both cores have F and D, boot Linux, and run Ubuntu 24.04's own programs in simulation
  (`linux/README.md`). Neither has run on a board.
- **Target board: RFSoC 4x2** (Zynq UltraScale+ ZU48DR: about 425,000 LUTs, 4,272 DSPs, 38 Mb
  of BRAM, 4 GB of DDR4 on the programmable logic). Size is no longer the limit there, clock and
  wiring are. With 16 KiB caches the design no longer fits the ECP5 that compared the clocks of
  earlier versions. **Vivado: 152.7 MHz in order, 143.4 MHz out of order** (ZU7EV; `fpga/README.md`).
- A second-level cache (`rv64_l2`, off unless `L2_KB` is set; 512 KiB recommended) takes a quarter of the cycles off
  Ubuntu with a memory 30 cycles away, 43% at 60. Its clock on the chip has not been measured: `timing.tcl ... l2=256`.
  It has not run on Icarus either.
- Predictor and second-level cache (256 KiB) together, Ubuntu, 30-cycle memory: 61.6 -> 41.1 million cycles in
  order, 50.7 -> 34.2 out of order.
- Speed (cycles) and test tables: README. Where the OOO core loses time:
  `docs/ooo.md`, "Where the cycles go".
- On top of the 256 KiB cache, on Ubuntu's programs (45 million instructions from the first user-mode one, 30-cycle memory): data prefetching
  (4 lines ahead in the L2, a stride table in front of the D$), address translation (second-level TLB, remembered
  upper levels, SFENCE.VMA for one page) and fetch (jump targets, its own second-level I-TLB): 64.9 -> 57.3 million cycles
  in order, 55.3 -> 47.3 out of order; with 512 KiB 54.5 and 44.9.
  Together with the three-wide core: 49.9 -> 43.0 (256 KiB).
- The out-of-order core is three wide (`docs/ooo.md`, "Why three wide"): per clock +24% on CoreMark, +20% on Linux
  starting, +12% on Ubuntu's programs.
  In Vivado 127.8 MHz against 132.3 two wide (-3.4%) and 8% more LUTs. That was commit c50cd8d. With the
  prefetching, address translation and fetch work above: 129.9 MHz, 96,088 LUTs.
- Second memory port for store addresses (`docs/ooo.md`): Ubuntu's user part 42.93 -> 41.83 million cycles, Dhrystone +9%.
  In Vivado (commit 19a19ac) 131.8 MHz, 97,112 LUTs: no clock lost.
- Fewer cycles in kernel code (`docs/ooo.md`, "Lost commit slots on Ubuntu"): work goes on behind CSR instructions, atomics pass stores,
  lines that are overwritten completely aren't read. Ubuntu's user part with 512 KiB L2: 39.33 -> 35.48 million cycles. `scripts/profile/run.sh` shows what each lost commit slot waited for. Measure before choosing: the
  biggest item hid behind a wrong label at first.
- Cuts for the clock of the out-of-order core (`fpga/README.md`, "From 131.8 towards 150 MHz"): 131.8 -> 137.0 MHz in Vivado (commit
  7285c09), for 0.5% more cycles on Ubuntu. After that report more was cut and both lines of work were merged (35.63 million
  cycles with 512 KiB). A second set (commit 1c99e32) went through the rest of the report, without a lost cycle by the kernels and
  CoreMark: 138.2 MHz; 143.4 with the I$ of 32 KiB; but 146.3 without the set (commit 75f5d7b), and that same commit got 125.1 in a second run. Single runs are up to 15% apart, so none of these clock gains is proven; the cycle counts are exact. Three runs each: median 139.1 without the set, 143.5 with it. The board design: 140.0 MHz with `effort=high` (c81a023, one run; 127.0 and 119.7 before with `effort=fast`). Wires are the limit now, not logic (`fpga/README.md`).
- Fewer cycles in the in-order core: loads, stores, branches and jumps in lane 1 as well, whole lines not read, two neighbouring SD
  at once, a D-TLB of 16 entries. Ubuntu's user part with 512 KiB L2: 54.53 -> 46.36 million cycles (-15%). `CORE=inorder
  scripts/profile/run.sh` shows what each lost issue slot waited for. CoreMark 3.75 -> 4.14 per MHz.
  The D$'s `PF_FILL` (refills for later stores start while another line comes in) is off in the out-of-order core: there it would give 0.3% on membench.
  Vivado: 152.7 MHz, no clock lost (`fpga/README.md`, "The second lane").
  Tried and not kept: 8 entries in the load-miss queue (0.1%), atomics that start before the store buffer is empty (0.5%).
- The complete Ubuntu 24.04 with systemd works in the board simulation (out of order, commit 89e2430, before the second
  memory port): login prompt after 1.87 billion clocks (19 s at 100 MHz; 3.20 before the kernel lost its 256 old terminals),
  no failed unit, disk contents read back right, ping. Not run on our core: ssh, apt, gcc, python3, reboot, swap; the in-order core.
- 1113 injected bugs, all with a catching test on record (`scripts/mutation_kills.json`). Those of every file changed since the last release were run
  again. A stress generator (`tests/stress/run.py`) runs random kernel-like programs with invariants checked in every cycle.
- The RFSoC 4x2 design boots Linux and Ubuntu from its virtio disk in simulation (`docs/board.md`); not on the board yet.

## Next steps, in the order I'd take them

1. **The board.** Everything is there but nothing has touched Vivado or the board: `docs/board.md` (design, what was tested),
   `fpga/rfsoc4x2/README.md` (guide). First `timing.tcl top=board`, then `build.tcl stop=bd`, then a bitstream.
2. **Clock speed.** Known limits, in-order: a load that misses beside a store hit decides the
   store's D$ write in the same cycle (`st_clash`; shared with the OOO core), and ID does align,
   expand, decode and issue in one cycle (splitting it: another bubble per mispredict, about 2%
   more cycles). OOO: the redirect and decode have registers
   now (5 bubbles per mispredict); lists of what is left for both cores in `fpga/README.md`. A pipeline
   stage costs IPC: benchmark each one.
3. **Faster storage and network.** Done without the board: the ARM sleeps until its interrupt, and can copy with its DMA engine (`--dma`; `rv64host speed` measures).
   To do with the board: see whether both work there (`docs/board.md`). Next limit then: the window takes one 32-byte line at a time (365 MB/s at 100 MHz in simulation). More than 1.75 GiB of RAM needs wider physical addresses.
4. **Even bigger first-level caches** (there is a second level now, README) need more ways (a way is at most a page), or data arrays in block RAM and
   another pipeline stage. Misses per 1000 instructions, from the line addresses of 100 million
   cycles of Ubuntu (the model matched the RTL within 1%):

   | | I$ | I$ with a perfect next-line prefetch | D$ |
   |---|---:|---:|---:|
   | 4 KiB, 2-way (until v7) | 63 | 13 | 31 |
   | 8 KiB, 2-way | 39 | 10 | 25 |
   | 16 KiB, 4-way (now; the out-of-order I$: 32 KiB, 8-way) | 26 | 6 | 19 |
   | 32 KiB, 4-way | 19 | 4 | 15 |
   | 64 KiB, 8-way | 6 | 2 | 13 |

   (All of this is the start of the kernel. On programs the D$ misses 28.6 times per 1000 instructions; 32 KiB with 8 ways would
   remove 14% of that.) Translation is done for now: bigger 8-entry TLBs (16 + 16) would give another 0.5% out of order (in order the D-TLB has 16: 2.1%), ASIDs nothing, as Linux hardly
   writes `satp` there (45 times in 45 million instructions).
   I$ misses still leave nothing to decode for about 9% of the out-of-order core's cycles there.
5. Size, if it matters again: a register file of their own for f registers (`rv64_ooo_prf` has 13 read and 5 write ports now).
6. The predictor is done for now: 2 mispredicts per 1000 instructions of Ubuntu. Left, in thousands (model): direction 54,
   branches and jumps never seen or forgotten 23, indirect targets 5 (that is the kernel starting; programs have 7 per 1000, see `docs/ooo.md`, next steps).
   Clean-up: the cores still carry an "after" bit for the old predictor (`q_after`, `rec_after`; always 0).
7. Sstc and hardware A/D updates (Svadu) for Linux.

## Decisions to keep, unless there's a reason

- The in-order core stays in the project and stays the default.
- The second-level cache sits on the memory side, and devices go through it: software can't see it.
- First-level caches don't watch the bus: software cleans and invalidates (Zicbom), as Linux does by itself.
  Hardware that watches it would pay off with a second core.
- `FENCE` only holds back later loads. A second core would need more: stores leave the store
  buffer or queue whenever they can.
- Misaligned accesses trap; A/D bits are set by software; no PMP entries.
- OOO: CSR and system instructions run alone. A load that read too early is fetched
  again once it is the oldest instruction, not repaired in place.
- OOO, three wide: one branch dispatched and one load per cycle, beside it a store address, no fused instruction pairs (hardly any
  in GCC's code), ROB of 32: the model says the rest brings 1 to 2%, a second load another 1.5% on Ubuntu.
- One parameter, `ROB`, also sets the number of physical registers (64 + ROB, or 32 + ROB
  without F and D).
- x and f registers of the OOO core share their physical registers: simpler, but bigger.
- FP results and flags are compared per instruction, never only at the end of a program.

## Lessons

- **A complete system finds what the tests don't.** Ubuntu with systemd hung the OOO core after a billion clocks, where random programs, compliance
  tests and small Linux had all passed: a walk whose load was gone met an atomic. The simulator's checkpoint showed the state
  within minutes (`linux/board_sim.cpp`, `+save`/`+load`). Ask of every "the stage is empty": what may still enter it?
- **A caught bug proves something only if the test passes without the bug.** Nine records came from a test that failed anyway,
  others from a full disk. The mutation check looks at both now.
- **What makes the core faster can disarm a test.** Fetch's second-level I-TLB hid the shared one from the timing test, remembered
  pointers made walks too short to meet a flush. After such a change, run the injected bugs of the neighbours too.
- **A flush of one entry has a hole that a flush of everything hasn't:** what is written in the same cycle. A walk's result that
  overwrote an entry just then came out valid and stale (`rv64_itlb2`). Drop fills during any flush, and test that cycle.
- **An index into packed elements whose width isn't a power of two becomes a
  multiplier** in Yosys (`arr[i]` with 38-bit elements). Use a loop with
  `if (idx == i)`, or an AND-OR read. For a large table read by number, a copy of it padded
  to 8 or 16 bits per entry is a third smaller than the loop (`rv64_ooo_rename`).
- **Don't search for the oldest entry one after the other**, reading by the best number so far
  (`age[i] < age[best]`): 16 comparisons and multiplexers in a row. An entry is the oldest if no older
  one takes part: compare all pairs at once and keep the choice one-hot (`rv64_ooo_iq`).
- **Route before believing a clock number.** The estimate after placement was 8.6-13
  MHz where the routed result was 11-20. Compare at least two seeds: they differ by
  up to 15%. `--router router2` finishes; now and then a seed never does.
- **Trust a measurement only once something moves.** A size sweep once gave the
  same cycles everywhere; the parameters were fine, another limit hid them all.
  Trace a steady-state stretch before explaining a number.
- **Two limits can hide each other.** Removing either alone does nothing.
- **Random tests miss one-cycle windows.** Sweep the event over every cycle
  (`test_false_jump_and_interrupt`, `test_squashed_walk`).
- **A friendly memory model hides ordering bugs.** It used to answer a read as late as possible,
  so a line that was still being written always arrived new. Now a read gets what was there when
  it was accepted, and a write counts when it is confirmed.
- **Cache sizes hide in tests.** After a change of size, look for programs that need evictions
  (a set has 4 ways of 4 KiB: use `programs.WAY`), and rerun with `IC_KB=4 DC_KB=4`.
- **A test can lose its target without failing.** The page-table setup once left a value in `x9`,
  and a directed test skipped the half that mattered. An injected bug showed it. After a change to
  `programs.py`, rerun the bugs too, not only those of the RTL files that changed.
- **A directed test may miss its target.** Count the event it is for. Usual causes:
  cache lines in the same set, dirty victims, cold I$, a divide that ends early.
- **Look for speculative side effects by reading.** The worst bug, a wrong-path
  store reaching the TLB through a page walk, was found that way, not by a test.
- **A read from the middle of a line overtakes the write before it.** The second-level cache's operations take 4 cycles
  each and seemed safe behind each other, until one read doubleword 3 first and the write before it wrote that last.
  Only bursts that begin anywhere showed it.
- **A memory with many read ports may silently turn into flip-flops** (`rv64_ooo_prf`, 13 ports: 254,000 LUTs instead of
  30,000, and a synthesis that never ends). Give it `ram_style = "distributed"`, and synthesise single modules
  (`fpga/synth.py --top NAME`) before the whole.
- **Yosys unrolls `initial` loops over a memory in time that grows with the square of their length**: 7 minutes of a "seconds"
  check were the predictor's tables. Such loops go into `` `ifndef YOSYS `` where the contents don't matter.
- **"Drop what comes behind" must not depend on when it comes.** Fetch dropped the stray half behind a patched jump only if it
  was already in the buffer; it hid until a test put the jump into every position of a block.
- **Give every loop of a test a limit.** An injected bug that hangs is only caught if the test ends.
- **Measure real programs before choosing a design.** The predictor was to get better at directions; on Ubuntu 80% of the
  mispredicts were a BTB that was too small. Small kernels can't show that.
- **A bug that is "caught" by a test that fails anyway isn't caught.** After the last change, run the whole suite on the
  unchanged tree, then repeat every injected bug whose test failed there.
- **Judge by programs, not by the start of Linux.** `FROM=user`. On the kernel's start the stride prefetcher looked useless and
  page walks harmless; on programs they were worth 1.5% and 7 to 9%.
- **Work out the most an idea can give first**, with a model on a trace: `scripts/dpfmodel`, `scripts/tlbmodel`. It ruled out ASIDs
  and bigger TLBs before there was RTL.
- **Don't edit the tree while injected bugs run**: `git worktree add` a frozen copy and run them there.
- **A prefetcher spoils tests that count misses.** Loads in equal steps no longer miss. Tests of capacity and of hits under a
  miss now visit their lines in irregular steps.
- **What only costs cycles needs a check of its own.** Four injected bugs in the prefetcher's priorities got through until the
  monitor checked the rules themselves.
- A mutant that nothing can catch may point at redundant logic: delete the logic.

- **Ask what a late answer decides, and work it out for both cases.** "Does a load start next?" came last of all and then went through the
  ready bits. Two sets of them and the answer in a register of its own cost about 80 flip-flops and no cycle.
- **"Somebody there is waiting" isn't "the right one is".** A second result of a load arrived when its ROB slot had a new owner,
  and marked that one as finished. The check only asked whether the slot was waiting. Compare identities.
- **An invariant that fires after a merge may be too strict rather than right**, but find out why before touching it.

## Measuring

- `bench/coremark/run.sh`: CoreMark/MHz of both cores (3 minutes). No memory in it.
- `scripts/measure_ubuntu.sh NAME ooo`: 45 million instructions of Ubuntu (10 minutes; the image
  first: `linux/ubuntu.sh`). The number that counts for caches, predictor and memory.
- Second-level cache: add `-GL2_KB=256` to it, `MEM=60` for a slower memory. `scripts/l2model/`: records what reaches the
  RAM and models hit rates by size, ways, line size and prefetch (2 seconds). It said what to build before there was RTL.
- Data side: `scripts/record.py data|tlb` records loads and stores or page walks of Ubuntu; `scripts/dpfmodel/` (prefetchers, kinds of misses) and
  `scripts/tlbmodel/` (TLB levels, pointers, kinds of flush) model them in seconds.
- `scripts/bpmodel/`: a predictor model on branch traces, to try ideas before writing RTL. `TRACE=file scripts/measure_ubuntu.sh ...`
  records Ubuntu's (or `+trace=file` on the simulator); a run of the model takes 4 seconds, so sweeps are cheap. It has
  been within 2% of the in-order RTL each time.
- `scripts/quick.sh NAME [inorder|ooo]`: whole-program cycles of the kernels and CoreMark in a minute, to compare versions.
- `scripts/widthmodel/`: a timing model of the out-of-order core on instruction traces, to try widths, ports and queue sizes before
  writing RTL (within 3% of it).
- `fpga/paths.py`: the longest logic paths of a netlist.

## Debugging

- Test output: `build/core/<test>/` (assembly, ELF, `result.json` with commits,
  traps and counters). `scripts/t.sh` leaves the whole log in `build/last.log`.
- A test that commits nothing for 20000 cycles stops as a hang and prints the OOO
  core's state (`tests/common/ooo_debug.py`).
- `WAVES=1` writes waveforms. For OOO questions a few lines in a cocotb monitor that
  print events per cycle were usually quicker than waves.
- A hang or a rare wrong value: `python3 tests/stress/run.py --core ooo --minutes 8`, then `--one SEED` on a failing
  program. `RTL_DIR=` runs it on another copy of the RTL (is an injected bug found?).
- One mutant by hand: `python3 scripts/mutation_check.py -k NAME`.
