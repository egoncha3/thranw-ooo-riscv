# Our cores and BOOM

BOOM is Berkeley's open out-of-order RISC-V core; its third version is called SonicBOOM. This compares it with ours: the same
programs in simulation behind the same memory, and the same Vivado run on the same FPGA.

- **Per clock cycle** (exact, the same in every run) our out-of-order core, 3 wide, is ahead of the 4-wide MegaBoom in CoreMark (6.76 to 6.26 per MHz),
  in Dhrystone (3.19 to 3.06) and on average in all three sets of small C programs. MegaBoom wins several single kernels. Our in-order core is a
  little behind BOOM medium, which is also 2 wide, in CoreMark (4.14 to 4.51), Dhrystone and `bench.c`, and ahead of it with hard branches and with memory.
- **Clocks on the FPGA are ranges, not exact figures.** Our out-of-order core reached 125 to 146 MHz in 5 runs of 4 closely related versions, the
  measured version 143 in its only run. BOOM medium reached 116 MHz in both runs that asked for 115 or more. Over that range our core is
  1.6 to 1.9 times as fast as BOOM medium in CoreMark, and ahead in every set of programs.
- **Size:** BOOM medium takes 118,087 LUTs, our out-of-order core 108,534, our in-order core 54,741.
- **BOOM large and mega have no clock here.** After synthesis large takes 206,718 of the chip's 230,400 LUTs (90%) and was not placed;
  mega needs 377,797 (164%) and doesn't fit. For both there are only figures per MHz.
- **BOOM wasn't written for FPGAs.** It is tuned for chips and made for large programs; here it runs small ones, in an FPGA. See "What is fair here".

Ours is c81a023, on main as 0cf2b90 (the same code). On larger programs there are only figures of our own, none of BOOM: 45 million instructions of Ubuntu's programs
take 34.6 million cycles out of order and 46.3 in order (512 KiB L2, `docs/HANDOFF.md`).

## Summary

rv64gc programs, 256 KiB L2, memory that answers at once unless it says otherwise; higher is better. IPC: instructions per cycle, geometric mean of the kernels.

<!-- summary -->
|  | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| CoreMark/MHz | 4.51 | 5.69 | 6.26 | 4.14 | **6.76** |
| CoreMark, IPC | 1.54 | 1.95 | 2.14 | 1.42 | **2.31** |
| Dhrystone, DMIPS/MHz | 1.82 | 2.54 | 3.06 | 1.75 | **3.19** |
| `bench.c`, IPC | 1.44 | 1.75 | 1.85 | 1.41 | **1.96** |
| the same after 20 warm-up runs | 1.52 | 1.90 | 2.01 | 1.48 | **2.23** |
| `branchbench.c`, IPC | 1.12 | 1.40 | 1.52 | 1.35 | **1.99** |
| the same after 20 warm-up runs | 1.19 | 1.56 | 1.69 | 1.41 | **2.28** |
| `membench.c`, IPC | 0.51 | 0.83 | 0.93 | 0.95 | **1.52** |
| the same, arrays of 512 KiB | 0.41 | 0.62 | 0.70 | 0.80 | **1.23** |
| `membench.c`, memory 30 cycles away | 0.47 | 0.78 | 0.87 | 0.95 | **1.51** |
| arrays of 512 KiB, memory 30 cycles away | 0.28 | 0.45 | 0.57 | 0.53 | **0.74** |
<!-- end -->

**Speed**: the figures per MHz times a clock on the ZU7EV. BOOM medium has its best clock here, our out-of-order core the one run of the measured version; the last
column takes the lowest and the highest clock of its 5 runs instead. So read these as "about", to one digit after the point.

<!-- speed -->
| | BOOM medium, 116.2 MHz | Ours, in order, 152.7 MHz | Ours, out of order, 143.4 MHz | Ours out of order / BOOM medium | with 125.1 to 146.3 MHz |
|---|---:|---:|---:|---:|---:|
| CoreMark | 524 | 632 | 969 | 1.85 | 1.61 to 1.89 |
| Dhrystone, DMIPS | 212 | 268 | 457 | 2.16 | 1.89 to 2.20 |
| `bench.c`, millions of instructions per second | 167 | 216 | 281 | 1.69 | 1.47 to 1.72 |
| `branchbench.c`, the same | 130 | 206 | 286 | 2.20 | 1.92 to 2.25 |
| `membench.c`, the same | 59 | 145 | 217 | 3.68 | 3.21 to 3.75 |
| `membench.c`, 512 KiB, slow memory, the same | 33 | 81 | 106 | 3.20 | 2.79 to 3.27 |
<!-- end -->

**Clock and size**, Vivado 2025.1, ZU7EV, `effort=fast` (full reports: branch `vivado-results`):

| | Clock | Asked for | Runs | LUTs | FF | Block RAM | DSP |
|---|---:|---:|---:|---:|---:|---:|---:|
| BOOM medium | **115.8 to 116.2 MHz** | 130, 115 | 2 | 120,195, 118,087 | 61,974, 61,941 | 35 | 61 |
| BOOM large, *after synthesis only* | *none* | 70 | | 206,718 | 91,429 | 85 | 61 |
| BOOM mega, *after synthesis only* | *none* | 70 | | 377,797 | 119,622 | 105 | 72 |
| Ours, out of order | 143.4 MHz | 150 | 1 | 108,864 | 25,900 | 38 | 22 |
| *the core in it alone* | | | | 108,534 | 25,631 | 22 | 22 |
| *with its close relatives* | **125.1 to 146.3 MHz** | 150, 152 | 5 | 99,941 to 108,864 | | | |
| Ours, in order | 152.7 MHz | 155 | 1 | 55,325 | 14,390 | 33 | 22 |
| *the core in it alone* | | | | 54,741 | 14,121 | 17 | 22 |

- **How far single runs differ:** our commit 75f5d7b reached 146.3 MHz with 150 asked for and 125.1 with 152, 15% less. The others are 7285c09 (137.0), 1c99e32
  (138.2) and 2fae15d (143.4), the same out-of-order core as c81a023; only it has the I$ of 32 KiB. With so few runs, no difference of a few percent means
  anything, and BOOM's two runs may have missed a better one just as well. The in-order core was measured at 8319d7a, shortly before the version in the tables.
- **What each size includes:** BOOM's is `BoomTile`: the core with L1 caches, TLBs and FPU, without an AXI bus unit. Ours is the whole test design:
  the same parts plus the AXI bus unit, a bus switch, a timer and 64 KiB of block RAM; "the core in it alone" leaves out all but the bus unit. No L2 in any.
- **Is Vivado's flow fair to BOOM?** Its caches and predictor tables became block RAM, small tables LUT RAM. Only the register
  files went into flip-flops (9,280, with 14,900 LUTs): several write ports. Issue queues, reorder buffer and rename maps are
  plain registers in BOOM's source. BOOM's guide says that FPU and multiplier "must be register-retimed".
- **BOOM medium's limit:** it met every target up to 115 MHz (88.1 with 80 asked for, 102.7 with 100, 116.2 with 115) and missed 130 with 115.8. Its slowest paths there:
  load/store unit, 20 levels of logic; at 115, branch unit -> integer issue queue, 29 levels.
- **Retiming moved no registers.** `boom.tcl retiming=1` gives Vivado's synthesis its option `-retiming`; at 115 and 130 MHz it was on. `registers.txt` of the run at 130
  counts no moved register, and shows why there was nothing to repair: after synthesis the multipliers have 1.6 to 3.9 ns to spare, the whole core 0.3.
  Nothing in the sources forbids it (no `dont_touch`). So the missing retiming doesn't hold BOOM's clock back here.
- **Large on this chip:** at 90% full, placement would probably fail or give a slow clock that says more about the chip than about BOOM.
- **BOOM isn't tuned for FPGAs.** Chipyard's own FPGA configuration of MegaBoom (`BoomVC707Config`) runs at 50 MHz, a cautious setting for a
  whole system on an older chip.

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
| | medium | medium + SFB | large | large + SFB | mega | mega + SFB |
|---|---:|---:|---:|---:|---:|---:|
| CoreMark/MHz | 4.51 | 4.51 | 5.69 | 5.69 | 6.26 | 6.26 |
| bench, IPC | 1.44 | 1.44 | 1.75 | 1.75 | 1.85 | 1.85 |
| branchbench, IPC | 1.12 | 1.14 | 1.40 | 1.38 | 1.52 | 1.49 |
| benchw, IPC | 1.52 | 1.52 | 1.90 | 1.90 | 2.01 | 2.01 |
| branchbenchw, IPC | 1.19 | 1.20 | 1.56 | 1.48 | 1.69 | 1.60 |
| tree after warm-up, cycles | 21,179 | 21,310 | 16,590 | 18,642 | 15,830 | 17,912 |
<!-- end -->

It is off in Chipyard's configurations, and off in the other tables here. In our programs it doesn't pay: `tree`, where it applies most, gets a little faster cold
and up to 13% slower once the predictor has warmed up; `branchbench.c` loses up to 5% after warm-up.

## Configurations

| | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---|---|---|---|---|
| Instructions per cycle, decode | 2 | 3 | 4 | 2 | 3 |
| Fetch, bytes per cycle | 8 | 16 | 16 | 8 | 16 |
| Reorder buffer | 64 | 96 | 128 | none | 32 |
| Issue queue entries (int / mem / FP) | 20 / 12 / 16 | 32 / 16 / 24 | 40 / 24 / 32 | none | 16 in all |
| Issued per cycle (int / mem / FP) | 2 / 1 / 1 | 3 / 1 / 1 | 4 / 2 / 2 | 2 in all | 4 in all, and store data |
| Load / store queue | 16 / 16 | 24 / 24 | 32 / 32 | 4 missed loads / 8 | 8 missed loads / 16 |
| L1 instruction cache | 16 KiB, 4 ways | 32 KiB, 8 ways | 32 KiB, 8 ways | 16 KiB, 4 ways | 32 KiB, 8 ways |
| L1 data cache | 16 KiB, 4 ways | 32 KiB, 8 ways | 32 KiB, 8 ways | 16 KiB, 4 ways | 16 KiB, 4 ways |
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
  Verilator 5.040, counted with `mcycle` and `minstret`. CoreMark with 64 iterations; on our out-of-order core that is just below
  the 10 seconds (at 1 MHz) that the rules ask for, so strictly its score isn't a valid one.

## Every kernel

Fewest cycles in bold.

**`bench.c`**

<!-- bench 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| crc32 | 90,182 (1.68) | 88,124 (1.72) | 88,123 (1.72) | 96,288 (1.57) | **88,099** (1.72) |
| matmul | 16,348 (1.97) | 11,145 (2.89) | **10,182** (3.16) | 26,310 (1.22) | 11,119 (2.89) |
| qsort | 74,588 (0.85) | 66,844 (0.95) | 66,838 (0.95) | 48,137 (1.32) | **41,852** (1.52) |
| sieve | 45,494 (1.50) | 34,164 (2.00) | **30,427** (2.25) | 43,597 (1.57) | 35,041 (1.95) |
| *IPC, geometric mean* | 1.44 | 1.75 | 1.85 | 1.41 | 1.96 |
<!-- end -->

**`branchbench.c`** (hard branches)

<!-- branchbench 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| bsearch | 56,223 (0.69) | 55,472 (0.70) | 49,659 (0.78) | 42,777 (0.91) | **34,945** (1.11) |
| calls | 9,631 (1.05) | 6,060 (1.67) | 6,127 (1.65) | 7,427 (1.36) | **4,791** (2.11) |
| interp | 45,563 (1.19) | 41,157 (1.31) | 34,577 (1.56) | 34,491 (1.57) | **18,745** (2.88) |
| lexer | 18,036 (1.07) | 14,093 (1.37) | 13,285 (1.46) | 13,743 (1.41) | **8,612** (2.25) |
| lz | 44,769 (1.26) | 37,599 (1.50) | 33,266 (1.70) | 42,695 (1.32) | **28,542** (1.98) |
| match | 21,421 (1.79) | 15,040 (2.54) | **15,009** (2.55) | 22,997 (1.66) | 16,890 (2.27) |
| recurse | 9,543 (1.74) | 6,437 (2.57) | **5,510** (3.01) | 9,822 (1.69) | 5,871 (2.82) |
| tree | 26,127 (0.67) | 24,286 (0.72) | 23,625 (0.74) | 16,081 (1.09) | **13,602** (1.29) |
| *IPC, geometric mean* | 1.12 | 1.40 | 1.52 | 1.35 | 1.99 |
<!-- end -->

BOOM's larger predictor has more to learn, and these kernels normally warm up with one run only. **After 20 runs:**

<!-- benchw 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| crc32 | 90,178 (1.68) | 88,124 (1.72) | 88,123 (1.72) | 96,277 (1.57) | **88,087** (1.72) |
| matmul | 16,299 (1.97) | 11,146 (2.89) | **10,183** (3.16) | 26,294 (1.22) | 11,095 (2.90) |
| qsort | 64,843 (0.98) | 53,980 (1.18) | 53,987 (1.18) | 40,963 (1.55) | **26,363** (2.42) |
| sieve | 42,243 (1.62) | 31,007 (2.20) | **26,916** (2.54) | 42,653 (1.60) | 33,147 (2.06) |
| *IPC, geometric mean* | 1.52 | 1.90 | 2.01 | 1.48 | 2.23 |
<!-- end -->

<!-- branchbenchw 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| bsearch | 53,025 (0.73) | 50,039 (0.77) | 44,663 (0.87) | 38,188 (1.01) | **24,110** (1.61) |
| calls | 9,076 (1.11) | 5,431 (1.86) | 5,456 (1.85) | 7,179 (1.41) | **4,350** (2.32) |
| interp | 45,549 (1.19) | 41,142 (1.31) | 34,790 (1.55) | 34,481 (1.57) | **18,720** (2.89) |
| lexer | 17,359 (1.11) | 13,037 (1.48) | 12,753 (1.52) | 13,724 (1.41) | **8,426** (2.30) |
| lz | 41,594 (1.36) | 35,338 (1.60) | 30,396 (1.86) | 41,568 (1.36) | **25,746** (2.20) |
| match | 20,956 (1.83) | 14,607 (2.62) | **14,558** (2.63) | 22,798 (1.68) | 16,532 (2.32) |
| recurse | 9,124 (1.82) | 6,016 (2.75) | **5,210** (3.18) | 9,760 (1.70) | 5,753 (2.88) |
| tree | 21,179 (0.83) | 16,590 (1.06) | 15,830 (1.11) | 13,892 (1.27) | **8,594** (2.05) |
| *IPC, geometric mean* | 1.19 | 1.56 | 1.69 | 1.41 | 2.28 |
<!-- end -->

**`membench.c`**: arrays of 64 KiB, of which a kernel works on 16 KiB. BOOM large and mega have data caches of twice our size, so this suits them:

<!-- mem 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| chase | 22,710 (0.27) | 18,959 (0.32) | 19,088 (0.32) | **10,845** (0.57) | 11,719 (0.53) |
| copy | 14,815 (0.69) | 9,521 (1.08) | 9,313 (1.10) | 8,315 (1.23) | **3,881** (2.64) |
| histogram | 13,981 (1.17) | 11,051 (1.48) | 7,420 (2.21) | 16,779 (0.98) | **5,691** (2.88) |
| scatter | 63,497 (0.26) | 32,461 (0.51) | 31,758 (0.52) | **17,323** (0.95) | 17,415 (0.94) |
| stride | 24,223 (0.34) | 13,277 (0.62) | 12,370 (0.66) | 8,501 (0.97) | **8,226** (1.00) |
| triad | 23,108 (0.89) | 14,536 (1.41) | 12,932 (1.59) | 14,572 (1.41) | **8,244** (2.49) |
| update | 27,730 (0.52) | 11,903 (1.21) | 10,483 (1.37) | 17,803 (0.81) | **7,299** (1.97) |
| *IPC, geometric mean* | 0.51 | 0.83 | 0.93 | 0.95 | 1.52 |
<!-- end -->

**The same with arrays of 512 KiB** (1.5 MiB in all, too much for anybody's L2), which treats the L1 sizes alike. Memory at once, then 30 cycles away:

<!-- membig 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| chase | 39,127 (0.16) | 38,872 (0.16) | 42,086 (0.15) | **15,659** (0.39) | 16,662 (0.37) |
| copy | 140,514 (0.58) | 80,810 (1.01) | 78,995 (1.04) | 66,553 (1.23) | **36,725** (2.23) |
| histogram | 114,871 (1.14) | 114,117 (1.15) | 61,660 (2.13) | 132,280 (0.99) | **44,722** (2.93) |
| scatter | 577,236 (0.20) | 331,789 (0.35) | 330,644 (0.35) | **152,135** (0.75) | 154,272 (0.74) |
| stride | 237,082 (0.28) | 139,920 (0.47) | 132,426 (0.50) | 91,571 (0.72) | **81,968** (0.80) |
| triad | 196,733 (0.83) | 111,613 (1.47) | 99,042 (1.65) | 116,798 (1.40) | **81,115** (2.02) |
| update | 37,508 (0.38) | 18,674 (0.77) | 16,099 (0.89) | 23,975 (0.60) | **9,957** (1.44) |
| *IPC, geometric mean* | 0.41 | 0.62 | 0.70 | 0.80 | 1.23 |
<!-- end -->

<!-- membig 30 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, in order | Ours, out of order |
|---|---:|---:|---:|---:|---:|
| chase | 68,325 (0.09) | 67,940 (0.09) | 69,633 (0.09) | **44,636** (0.14) | 45,589 (0.14) |
| copy | 194,928 (0.42) | 98,782 (0.83) | 89,840 (0.91) | 68,039 (1.20) | **56,776** (1.44) |
| histogram | 164,421 (0.80) | 163,201 (0.80) | 83,186 (1.58) | 133,851 (0.98) | **46,549** (2.82) |
| scatter | 734,673 (0.16) | 368,814 (0.31) | 331,866 (0.35) | 233,259 (0.49) | **233,248** (0.49) |
| stride | 343,177 (0.19) | 211,919 (0.31) | 191,690 (0.34) | 155,303 (0.42) | **147,153** (0.45) |
| triad | 279,361 (0.59) | 141,238 (1.16) | **108,453** (1.51) | 135,143 (1.21) | 125,123 (1.31) |
| update | 50,331 (0.29) | 24,509 (0.59) | **17,377** (0.83) | 51,100 (0.28) | 18,957 (0.76) |
| *IPC, geometric mean* | 0.28 | 0.45 | 0.57 | 0.53 | 0.74 |
<!-- end -->

**Our bit-manipulation instructions (Zb\*)**, which BOOM v3 lacks. Not part of the comparison above:

<!-- zb -->
| | Ours, in order, rv64gc | Ours, in order, + Zb* | Ours, out of order, rv64gc | Ours, out of order, + Zb* |
|---|---:|---:|---:|---:|
| CoreMark/MHz | 4.14 | 4.67 | 6.76 | 7.65 |
| Dhrystone, DMIPS/MHz | 1.75 | 1.75 | 3.19 | 3.19 |
| bench, cycles, sum | 214,332 | 211,247 | 176,111 | 175,300 |
| branchbench, cycles, sum | 190,033 | 179,270 | 131,998 | 123,083 |
| mem, cycles, sum | 94,138 | 88,181 | 62,475 | 60,826 |
<!-- end -->

## What is fair here, and what isn't

In our favour:
- Our core was tuned on these very programs (except Dhrystone), and has changed since the first version of this comparison; BOOM is as published. Its authors aimed at SPEC and whole systems. Big
  programs, for which MegaBoom's 128-entry reorder buffer and larger caches are made, are **not in this comparison**; neither is Linux.
- Our out-of-order core has 32 KiB of instruction cache, BOOM medium 16. These programs are small: an earlier version of ours with 16 KiB took the same cycles in `bench.c`, within 0.1%.
- BOOM's L2 is a general, coherent cache for several cores and costs more cycles per access: following pointers through it
  takes about twice as long as through ours. Much of the `membench.c` result is that L2, not the core.
- BOOM is meant for chips (ASICs). There a register file with many ports and wide issue queues cost far less than in an FPGA's LUTs.
- `membench.c` executes `fence.i` between kernels. Ours writes modified lines back then; what BOOM does with its data cache was not checked.

In BOOM's favour:
- MegaBoom is wider than our widest, and large and mega have twice our L1 data cache.

Beyond numbers: BOOM has been made in silicon, boots Linux on FPGAs and is used by others in research. It supports
several cores. Ours has only ever run in simulation.

## What we could learn from BOOM

- **Four instructions per cycle.** MegaBoom wins `matmul`, `sieve`, `match` and `recurse`. Its second memory port is the first thing we took over, for store addresses only: +9% in
  Dhrystone, +3% in `membench.c`, +0.3% in CoreMark.
- **More misses in flight.** With slow memory and large arrays MegaBoom wins `triad` (1.15 times as fast as our out-of-order core) and `update` (1.1 times).
  It has 8 miss registers and 64-byte lines, ours 4 and 32 bytes. Easy to try: `MSHRS` is a parameter.
- **Not worth copying for an FPGA:** the large reorder buffer and issue queues. BOOM medium has twice our reorder buffer and three times our queue entries, and is
  slower per cycle than our out-of-order core on every set of programs, with about 9% more LUTs.

## Reproduce

```
bench/boom/generate.sh                                  # fetch and generate; 10 GB of memory
bench/boom/programs.sh
bench/boom/sims.sh boom-medium boom-large boom-mega ours inorder      # ours:DIR for another checkout
bench/boom/run.py boom-mega,ours,ours_inorder coremark64,bench 0,30  # simulators, programs, memory latencies
bench/boom/report.py                                    # fills the tables of this file
```

**Not done:** a clock for BOOM large and mega, more runs of BOOM medium with other settings or seeds, Linux or any large program on BOOM, power, BOOM v4, several cores.
