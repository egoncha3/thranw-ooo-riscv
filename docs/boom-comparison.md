# Our out-of-order core and BOOM

BOOM is Berkeley's open out-of-order RISC-V core; its third version is called SonicBOOM. This compares it with ours on the
same programs, in simulation, behind the same memory. **Per clock cycle** our 3-wide core is ahead of the 4-wide MegaBoom in CoreMark and
in the sets of small C programs; MegaBoom wins Dhrystone and several single kernels. Our 2-wide core beats BOOM medium everywhere and
is behind MegaBoom in CoreMark, Dhrystone and `bench.c`.
**The other half of speed, the clock on an FPGA, isn't measured for BOOM yet**: `fpga/vivado/boom/README.md` has the
steps. Until then nothing here says which core is faster in seconds.

The 3-wide core is branch `three-wide`, commit 2ab9906. **Its numbers are preliminary** until it is on main (full test suites outstanding).
The 2-wide one is main at a680f65.

## Summary

rv64gc programs, 256 KiB L2, memory that answers at once unless it says otherwise; higher is better. IPC: instructions per cycle, geometric mean of the kernels.

<!-- summary -->
<!-- end -->

Speed is the first line times the clock. For BOOM the table says which clock it would *need*:

| | CoreMark/MHz | Clock, ZU7EV | CoreMark/s | LUTs, Vivado | LUTs, Yosys |
|---|---:|---:|---:|---:|---:|
| Ours, 2 wide | 5.25 | 132.3 MHz | 695 | 84,075 | 90,700 |
| Ours, 3 wide | 6.49 | 127.8 MHz (1) | 829 (1) | 90,441 (1) | |
| BOOM medium | 4.51 | *open; 184 MHz would equal our 3-wide* | *open* | *open* | 196,700 |
| BOOM large | 5.69 | *open; 146 MHz* | *open* | *open* | 329,800 |
| BOOM mega | 6.26 | *open; 132 MHz* | *open* | *open* | @MEGA@ |

(1) An earlier state of the branch (c50cd8d); the RTL has changed slightly since, so this product is an estimate.

- **The Yosys column** is the number of LUT2 to LUT6, without LUT RAM (`bench/boom/yosys_size.sh`). It only serves to compare with each other:
  for our core Vivado finds fewer LUTs, even with LUT RAM included. By this count medium is 2.2 times our 2-wide core, large 3.6 times@MEGAX@.
  A ZU7EV has 230,400 LUTs, so mega will hardly fit; medium should.
- **What is inside differs a little.** Ours is the core with L1 caches plus 64 KiB of block RAM, bus switch and timer; BOOM's is only the
  core with its L1 caches (`BoomTile`). That favours BOOM.
- **BOOM isn't tuned for FPGAs.** Large parts are register files with many ports made of flip-flops: in medium the integer register file alone is
  about 22,000 logic cells, where ours (integer and FP together, LUT RAM) has 7,100. Chipyard's own FPGA configuration of MegaBoom
  (`BoomVC707Config`) runs at 50 MHz.
  That is a cautious setting for a whole system on an older chip, not a limit.

## Can BOOM's numbers be believed?

- MegaBoom is published with 6.2 CoreMark/MHz ([paper](https://people.eecs.berkeley.edu/%7Ekrste/papers/SonicBOOM-CARRV2020.pdf)).
  Users of the public version measured 5.4, and 6.35 with short-forward-branch predication switched on
  ([mailing list](https://groups.google.com/g/riscv-boom/c/ctBs8zykVxU)). We get 6.26 with or without it.
- **Why the option (`enableSFBOpt`, "SFB") does nothing for our CoreMark:** it turns a branch over a few ALU instructions into conditional
  execution. A scan of our binary finds 17 such branches out of 1,060, and none in the inner loops of the matrix, state-machine or CRC parts. Other
  compiler versions and flags give other code; that is probably also where the distance to 5.4 comes from, but we didn't check.
- Every program ends with the same checksums and **the same number of instructions** on all cores. BOOM medium was also run with its own
  assertions on (`bench.c`, CoreMark): none fired.

<!-- options -->
<!-- end -->

SFB helps where it applies (`tree`), and costs up to 2% elsewhere. It is off in Chipyard's configurations, and off in the other tables here.

## Configurations

| | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide |
|---|---|---|---|---|---|
| Instructions per cycle, decode | 2 | 3 | 4 | 2 | 3 |
| Fetch, bytes per cycle | 8 | 16 | 16 | 8 | 16 |
| Reorder buffer | 64 | 96 | 128 | 32 | 32 |
| Issue queue entries (int / mem / FP) | 20 / 12 / 16 | 32 / 16 / 24 | 40 / 24 / 32 | 16 in all | 16 in all |
| Issued per cycle (int / mem / FP) | 2 / 1 / 1 | 3 / 1 / 1 | 4 / 2 / 2 | 3 in all, and store data | 4 in all, and store data |
| Load / store queue | 16 / 16 | 24 / 24 | 32 / 32 | 8 missed loads / 8 | 8 missed loads / 16 |
| L1 caches, each | 16 KiB, 4 ways | 32 KiB, 8 ways | 32 KiB, 8 ways | 16 KiB, 4 ways | 16 KiB, 4 ways |
| D$ misses in flight | 2 | 4 | 8, prefetch | 4, prefetch | 4, prefetch |
| Cache line | 64 bytes | 64 | 64 | 32 | 32 |
| Core to L2 | 64 bits | 128 | 128 | 64 | 64 |
| L2 | 256 KiB, 8 ways | same | same | 256 KiB, 4 ways | same |
| Branch prediction | TAGE, loop predictor, two BTBs | same | same | TAGE, BTB | same |

- **BOOM:** v3 as in Chipyard 1.13.0, generated with `bench/boom/generate.sh`; L2 is SiFive's inclusive cache. Left out: Chipyard's test
  harness, UART, serial link, debug module.

  | Source | Commit |
  |---|---|
  | riscv-boom | d2a64f7ca9fd914d9c686cb23edcd32d3465a02e |
  | rocket-chip | 72690b07c0939a58670418b97e5442835b2049b5 |
  | rocket-chip-inclusive-cache | 8e157c808c8ba019b6fdb42232c4e6ac6b11b439 |
  | berkeley-hardfloat | 4225367ed282aadd70f4cbd131f6959f4d00c502 |
  | diplomacy | 6b7dc988a771ff21237b102fd02a1f2d2c2e7b72 |
  | cde | 2bcaeae2b9914bd25497ce3c6fa62dc5ca80e09f |

  Chisel 6.5.0, Scala 2.13.12, firtool 1.75.0. The Scala code is compiled by `scalac` itself, not by Chipyard's sbt build. All BSD or
  Apache licences.
- **Memory:** `rtl/rv64_axi_mem_sim.sv` for all, AXI4, 64 bits, answers at once or after 30 cycles. It takes 4 reads at a time;
  with 8 MegaBoom's `membench.c` geometric mean changes by less than 1%, so that doesn't hold it back.
- **Programs:** the same binaries, GCC 13.2, `-O2` (CoreMark `-O3 -funroll-loops` and more, see `bench/boom/programs.sh`), bare metal, machine mode,
  Verilator 5.040, counted with `mcycle` and `minstret`. CoreMark with 64 iterations; on the 3-wide core that is just below
  the 10 seconds (at 1 MHz) that the rules ask for, so strictly its score isn't a valid one.

## Every kernel

Fewest cycles in bold.

**`bench.c`**

<!-- bench 0 -->
<!-- end -->

**`branchbench.c`** (hard branches)

<!-- branchbench 0 -->
<!-- end -->

BOOM's larger predictor has more to learn, and these kernels normally warm up with one run only. **After 20 runs:**

<!-- benchw 0 -->
<!-- end -->

<!-- branchbenchw 0 -->
<!-- end -->

**`membench.c`**: arrays of 64 KiB, of which a kernel works on 16 KiB. BOOM large and mega have L1 caches of twice our size, so this suits them:

<!-- mem 0 -->
<!-- end -->

**The same with arrays of 512 KiB** (1.5 MiB in all, too much for anybody's L2), which treats the L1 sizes alike. Memory at once, then 30 cycles away:

<!-- membig 0 -->
<!-- end -->

<!-- membig 30 -->
<!-- end -->

**Our bit-manipulation instructions (Zb\*)**, which BOOM v3 lacks. Not part of the comparison above:

<!-- zb -->
<!-- end -->

## What is fair here, and what isn't

In our favour:
- Our core was tuned on these very programs (except Dhrystone). BOOM's authors aimed at SPEC and whole systems. Big
  programs, for which MegaBoom's 128-entry reorder buffer and larger caches are made, are **not in this comparison**; neither is Linux.
- BOOM's L2 is a general, coherent cache for several cores and costs more cycles per access: following pointers through it
  takes about twice as long as through ours. Much of the `membench.c` result is that L2, not the core.
- BOOM is meant for chips (ASICs). There a register file with many ports and wide issue queues cost far less than in an FPGA's LUTs.
- `membench.c` executes `fence.i` between kernels. Ours writes modified lines back then; what BOOM does with its data cache was not checked.

In BOOM's favour:
- MegaBoom is wider than our widest, and large and mega have twice our L1 caches.

Beyond numbers: BOOM has been made in silicon, boots Linux on FPGAs and is used by others in research. It supports
several cores. Ours has only ever run in simulation.

## What we could learn from BOOM

- **A second memory port.** MegaBoom is far ahead of BOOM large in `histogram`, and wins `matmul` and `sieve`. It also has twice the miss registers and a
  fourth instruction per cycle, so how much belongs to the port has to be measured on our core first.
- **More misses in flight.** With slow memory and large arrays (last table) MegaBoom wins `triad` (1.7 times as fast as our 2-wide core), `update` (1.3) and `histogram`.
  It has 8 miss registers and 64-byte lines, ours 4 and 32 bytes. This costs little to try: `MSHRS` is a parameter.
  Also visible there: our 3-wide core is 9% *slower* than the 2-wide one in `triad`. That deserves a look.
- **Short forward branches as conditional execution:** `tree` gets faster by the amounts in the options table. Needs a third source operand, or an operation split in two.
- **Not worth copying for an FPGA:** the large reorder buffer and issue queues. BOOM medium has twice our reorder buffer and three times our queue entries, and is
  slower per cycle than our 2-wide core on all of these sets of programs, at about twice the LUTs.

## Reproduce

```
bench/boom/generate.sh                                  # fetch and generate; 10 GB of memory
bench/boom/programs.sh
bench/boom/sims.sh boom-medium boom-large boom-mega ours ours:DIR      # DIR: another checkout, here of three-wide
bench/boom/run.py boom-mega,ours coremark64,bench 0,30  # simulators, programs, memory latencies
bench/boom/report.py                                    # fills the tables of this file
```

**Not done:** BOOM through Vivado (clock, LUTs), Linux or any large program on both, power, BOOM v4, several cores.
