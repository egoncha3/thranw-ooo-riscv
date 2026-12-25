# Our out-of-order core and BOOM

BOOM is Berkeley's open out-of-order RISC-V core; its third version is called SonicBOOM. This compares it with ours: the same
programs in simulation behind the same memory, and the same Vivado run on the same FPGA.

- **Per clock cycle** our 3-wide core is ahead of the 4-wide MegaBoom in CoreMark (6.49 to 6.26 per MHz) and on average in all three sets
  of small C programs. MegaBoom wins Dhrystone and several single kernels. Our 2-wide core beats BOOM medium (also 2 wide) in every
  program, and is behind MegaBoom in CoreMark, Dhrystone and `bench.c`.
- **On the FPGA** BOOM medium reached 102.7 MHz with 116,911 LUTs, our 3-wide core 129.9 MHz with 95,760. With that our core is
  1.7 to 3.3 times as fast, 1.8 times in CoreMark. BOOM met its target of 100 MHz, so it may reach a little more; a run at 115 MHz is outstanding.
- **BOOM large and mega have not been through Vivado**, so nothing here says how fast they are in seconds.
- All of this is on small programs and in an FPGA. BOOM is made for large programs and for chips: see "What is fair here".

Our 3-wide core is main at 6619574 (measured as 89e2430, the same out-of-order core). The 2-wide one is main at a680f65. The column
*Next, not final* is a version in development (ee6df44): a second memory port for store addresses. It has no clock yet and may still
change, so it is left out of the bold figures, the text and the speed table.

## Summary

rv64gc programs, 256 KiB L2, memory that answers at once unless it says otherwise; higher is better. IPC: instructions per cycle, geometric mean of the kernels.

<!-- summary -->
|  | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| CoreMark/MHz | 4.51 | 5.69 | 6.26 | 5.25 | **6.49** | 6.51 |
| CoreMark, IPC | 1.54 | 1.95 | 2.14 | 1.80 | **2.22** | 2.23 |
| Dhrystone, DMIPS/MHz | 1.82 | 2.54 | **3.06** | 2.19 | 2.93 | 3.19 |
| `bench.c`, IPC | 1.44 | 1.75 | 1.85 | 1.66 | **1.96** | 1.96 |
| the same after 20 warm-up runs | 1.52 | 1.90 | 2.01 | 1.79 | **2.23** | 2.23 |
| `branchbench.c`, IPC | 1.12 | 1.40 | 1.52 | 1.58 | **1.98** | 1.99 |
| the same after 20 warm-up runs | 1.19 | 1.56 | 1.69 | 1.73 | **2.28** | 2.28 |
| `membench.c`, IPC | 0.51 | 0.83 | 0.93 | 1.28 | **1.34** | 1.38 |
| the same, arrays of 512 KiB | 0.41 | 0.62 | 0.70 | 1.01 | **1.03** | 1.07 |
| `membench.c`, memory 30 cycles away | 0.47 | 0.78 | 0.87 | 1.28 | **1.34** | 1.38 |
| arrays of 512 KiB, memory 30 cycles away | 0.28 | 0.45 | 0.57 | 0.58 | **0.65** | 0.67 |
<!-- end -->

**Speed**, instructions per second (IPC x clock on the ZU7EV), and the clock that the larger BOOMs would need to equal our 3-wide core:

<!-- speed -->
| Millions per second | BOOM medium, 102.7 MHz | Ours, 2 wide, 132.3 MHz | Ours, 3 wide, 129.9 MHz | Ours 3 wide / BOOM medium | Large needs | Mega needs |
|---|---:|---:|---:|---:|---:|---:|
| CoreMark | 159 | 238 | 288 | 1.8 | 148 MHz | 135 MHz |
| Dhrystone | 161 | 249 | 327 | 2.0 | 150 MHz | 124 MHz |
| `bench.c` | 147 | 219 | 255 | 1.7 | 145 MHz | 138 MHz |
| `branchbench.c` | 115 | 209 | 257 | 2.2 | 183 MHz | 169 MHz |
| `membench.c` | 52 | 170 | 174 | 3.3 | 209 MHz | 188 MHz |
| `membench.c`, 512 KiB, slow memory | 29 | 76 | 85 | 2.9 | 187 MHz | 150 MHz |
<!-- end -->

**Clock and size**, Vivado 2025.1, ZU7EV, `effort=fast` (full reports: branch `vivado-results`):

| | Clock | Asked for | LUTs | FF | Block RAM | DSP | LUT2-6, Yosys |
|---|---:|---:|---:|---:|---:|---:|---:|
| BOOM medium | 102.7 MHz | 100 | 116,911 | 61,830 | 35 | 61 | 196,700 |
| BOOM large | *open* | | *open* | | | | 329,800 |
| BOOM mega | *open* | | *open* | | | | *ran out of memory (15 GB)* |
| Ours, 2 wide | 132.3 MHz | 150 | 84,075 | 25,545 | 18 | 22 | 90,700 |
| Ours, 3 wide | 129.9 MHz | 130 | 96,088 | 21,505 | 20 | 22 | |
| *the core in it alone* | | | 95,760 | 21,237 | 4 | 22 | |

- **What each size includes:** BOOM's is `BoomTile`: the core with L1 caches, TLBs and FPU, without an AXI bus unit. Ours is the whole test design:
  the same parts plus the AXI bus unit, a bus switch, a timer and 64 KiB of block RAM; "the core in it alone" leaves out all but the bus unit. No L2 in any.
- **Is Vivado's flow fair to BOOM?** Its caches and predictor tables became block RAM, small tables LUT RAM. Only the register
  files went into flip-flops (9,280, with 14,900 LUTs): several write ports. Issue queues, reorder buffer and rename maps are
  plain registers in BOOM's source. BOOM's guide says that FPU and multiplier "must be register-retimed".
- **Retiming changed nothing.** `boom.tcl retiming=1` gives Vivado's synthesis its option `-retiming`, but every figure stayed the same: LUTs, registers (61,910 after
  synthesis), slowest paths. So no registers were moved. Nothing in the sources forbids it (no `dont_touch`). The probable
  reason, not proven: the option repairs paths that are too slow, and those of FPU and multiplier are fast enough. None that starts or ends in the
  multipliers is among the 5,000 slowest, which reach up to 1.6 ns above the limit; what limits the clock is branch predictor -> return stack, 74% of
  it wires. From now on each run writes `registers.txt`: how many registers were moved, and the slack of these units after synthesis.
- **The Yosys column** counts logic LUTs without LUT RAM (`bench/boom/yosys_size.sh`), only to compare with each other. If Vivado saves as much on large as
  on medium (41%), large needs about 196,000 of the chip's 230,400 LUTs. That is a guess, not a result.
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
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| crc32 | 90,182 (1.68) | 88,124 (1.72) | 88,123 (1.72) | 90,156 (1.68) | **88,101** (1.72) | 88,101 (1.72) |
| matmul | 16,348 (1.97) | 11,145 (2.89) | **10,182** (3.16) | 16,229 (1.98) | 11,121 (2.89) | 11,121 (2.89) |
| qsort | 74,588 (0.85) | 66,844 (0.95) | 66,838 (0.95) | 48,506 (1.31) | **41,854** (1.52) | 41,854 (1.52) |
| sieve | 45,494 (1.50) | 34,164 (2.00) | **30,427** (2.25) | 39,757 (1.72) | 35,043 (1.95) | 35,043 (1.95) |
| *IPC, geometric mean* | 1.44 | 1.75 | 1.85 | 1.66 | 1.96 | 1.96 |
<!-- end -->

**`branchbench.c`** (hard branches)

<!-- branchbench 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| bsearch | 56,223 (0.69) | 55,472 (0.70) | 49,659 (0.78) | 38,327 (1.01) | **34,111** (1.14) | 34,111 (1.14) |
| calls | 9,631 (1.05) | 6,060 (1.67) | 6,127 (1.65) | 6,320 (1.60) | **4,894** (2.07) | 4,903 (2.06) |
| interp | 45,563 (1.19) | 41,157 (1.31) | 34,577 (1.56) | 27,139 (1.99) | **18,748** (2.88) | 18,747 (2.88) |
| lexer | 18,036 (1.07) | 14,093 (1.37) | 13,285 (1.46) | 11,090 (1.74) | **8,622** (2.24) | 8,622 (2.24) |
| lz | 44,769 (1.26) | 37,599 (1.50) | 33,266 (1.70) | 33,806 (1.67) | **28,866** (1.96) | 28,524 (1.98) |
| match | 21,421 (1.79) | 15,040 (2.54) | **15,009** (2.55) | 20,030 (1.91) | 17,004 (2.25) | 16,922 (2.26) |
| recurse | 9,543 (1.74) | 6,437 (2.57) | **5,510** (3.01) | 8,437 (1.96) | 5,881 (2.82) | 5,835 (2.84) |
| tree | 26,127 (0.67) | 24,286 (0.72) | 23,625 (0.74) | 16,162 (1.09) | **14,037** (1.25) | 13,855 (1.27) |
| *IPC, geometric mean* | 1.12 | 1.40 | 1.52 | 1.58 | 1.98 | 1.99 |
<!-- end -->

BOOM's larger predictor has more to learn, and these kernels normally warm up with one run only. **After 20 runs:**

<!-- benchw 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| crc32 | 90,178 (1.68) | 88,124 (1.72) | 88,123 (1.72) | 90,141 (1.68) | **88,089** (1.72) | 88,089 (1.72) |
| matmul | 16,299 (1.97) | 11,146 (2.89) | **10,183** (3.16) | 16,202 (1.99) | 11,097 (2.90) | 11,097 (2.90) |
| qsort | 64,843 (0.98) | 53,980 (1.18) | 53,987 (1.18) | 37,004 (1.72) | **26,365** (2.42) | 26,365 (2.42) |
| sieve | 42,243 (1.62) | 31,007 (2.20) | **26,916** (2.54) | 38,417 (1.78) | 33,149 (2.06) | 33,149 (2.06) |
| *IPC, geometric mean* | 1.52 | 1.90 | 2.01 | 1.79 | 2.23 | 2.23 |
<!-- end -->

<!-- branchbenchw 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| bsearch | 53,025 (0.73) | 50,039 (0.77) | 44,663 (0.87) | 28,327 (1.37) | **23,846** (1.63) | 23,846 (1.63) |
| calls | 9,076 (1.11) | 5,431 (1.86) | 5,456 (1.85) | 5,825 (1.74) | **4,335** (2.33) | 4,311 (2.34) |
| interp | 45,549 (1.19) | 41,142 (1.31) | 34,790 (1.55) | 27,118 (1.99) | **18,722** (2.89) | 18,722 (2.89) |
| lexer | 17,359 (1.11) | 13,037 (1.48) | 12,753 (1.52) | 11,050 (1.75) | **8,428** (2.29) | 8,428 (2.29) |
| lz | 41,594 (1.36) | 35,338 (1.60) | 30,396 (1.86) | 31,445 (1.80) | **25,952** (2.18) | 25,875 (2.19) |
| match | 20,956 (1.83) | 14,607 (2.62) | **14,558** (2.63) | 19,769 (1.94) | 16,535 (2.31) | 16,520 (2.32) |
| recurse | 9,124 (1.82) | 6,016 (2.75) | **5,210** (3.18) | 8,406 (1.97) | 5,781 (2.87) | 5,781 (2.87) |
| tree | 21,179 (0.83) | 16,590 (1.06) | 15,830 (1.11) | 12,495 (1.41) | **8,893** (1.98) | 8,675 (2.03) |
| *IPC, geometric mean* | 1.19 | 1.56 | 1.69 | 1.73 | 2.28 | 2.28 |
<!-- end -->

**`membench.c`**: arrays of 64 KiB, of which a kernel works on 16 KiB. BOOM large and mega have L1 caches of twice our size, so this suits them:

<!-- mem 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| chase | 22,710 (0.27) | 18,959 (0.32) | 19,088 (0.32) | 11,732 (0.52) | **11,719** (0.53) | 11,719 (0.53) |
| copy | 14,815 (0.69) | 9,521 (1.08) | 9,313 (1.10) | **6,454** (1.59) | 6,930 (1.48) | 6,929 (1.48) |
| histogram | 13,981 (1.17) | 11,051 (1.48) | 7,420 (2.21) | 8,327 (1.97) | **7,014** (2.34) | 5,691 (2.88) |
| scatter | 63,497 (0.26) | 32,461 (0.51) | 31,758 (0.52) | **17,389** (0.94) | 17,432 (0.94) | 17,416 (0.94) |
| stride | 24,223 (0.34) | 13,277 (0.62) | 12,370 (0.66) | 8,249 (1.00) | **8,226** (1.00) | 8,226 (1.00) |
| triad | 23,108 (0.89) | 14,536 (1.41) | 12,932 (1.59) | 10,312 (1.99) | **8,787** (2.33) | 8,787 (2.33) |
| update | 27,730 (0.52) | 11,903 (1.21) | 10,483 (1.37) | 7,742 (1.85) | **7,303** (1.97) | 7,303 (1.97) |
| *IPC, geometric mean* | 0.51 | 0.83 | 0.93 | 1.28 | 1.34 | 1.38 |
<!-- end -->

**The same with arrays of 512 KiB** (1.5 MiB in all, too much for anybody's L2), which treats the L1 sizes alike. Memory at once, then 30 cycles away:

<!-- membig 0 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| chase | 39,127 (0.16) | 38,872 (0.16) | 42,086 (0.15) | **16,503** (0.37) | 17,792 (0.35) | 17,792 (0.35) |
| copy | 140,514 (0.58) | 80,810 (1.01) | 78,995 (1.04) | **70,071** (1.17) | 72,924 (1.12) | 70,490 (1.16) |
| histogram | 114,871 (1.14) | 114,117 (1.15) | 61,660 (2.13) | 69,976 (1.87) | **55,600** (2.36) | 44,715 (2.93) |
| scatter | 577,236 (0.20) | 331,789 (0.35) | 330,644 (0.35) | **153,467** (0.75) | 155,175 (0.74) | 154,892 (0.74) |
| stride | 237,082 (0.28) | 139,920 (0.47) | 132,426 (0.50) | **81,981** (0.80) | 81,987 (0.80) | 81,987 (0.80) |
| triad | 196,733 (0.83) | 111,613 (1.47) | 99,042 (1.65) | 98,011 (1.67) | **87,581** (1.87) | 87,434 (1.87) |
| update | 37,508 (0.38) | 18,674 (0.77) | 16,099 (0.89) | **10,761** (1.33) | 11,729 (1.22) | 11,729 (1.22) |
| *IPC, geometric mean* | 0.41 | 0.62 | 0.70 | 1.01 | 1.03 | 1.07 |
<!-- end -->

<!-- membig 30 -->
| Cycles (IPC) | BOOM medium | BOOM large | BOOM mega | Ours, 2 wide | Ours, 3 wide | *Next, not final* |
|---|---:|---:|---:|---:|---:|---:|
| chase | 68,325 (0.09) | 67,940 (0.09) | 69,633 (0.09) | 44,727 (0.14) | **43,076** (0.14) | 43,148 (0.14) |
| copy | 194,928 (0.42) | 98,782 (0.83) | 89,840 (0.91) | 103,527 (0.79) | **83,579** (0.98) | 83,456 (0.98) |
| histogram | 164,421 (0.80) | 163,201 (0.80) | 83,186 (1.58) | 87,020 (1.51) | **56,643** (2.31) | 46,378 (2.83) |
| scatter | 734,673 (0.16) | 368,814 (0.31) | 331,866 (0.35) | **225,934** (0.51) | 248,350 (0.46) | 246,124 (0.47) |
| stride | 343,177 (0.19) | 211,919 (0.31) | 191,690 (0.34) | **146,432** (0.45) | 147,286 (0.45) | 147,237 (0.45) |
| triad | 279,361 (0.59) | 141,238 (1.16) | **108,453** (1.51) | 182,784 (0.90) | 128,930 (1.27) | 128,692 (1.27) |
| update | 50,331 (0.29) | 24,509 (0.59) | **17,377** (0.83) | 22,574 (0.64) | 24,219 (0.59) | 24,055 (0.60) |
| *IPC, geometric mean* | 0.28 | 0.45 | 0.57 | 0.58 | 0.65 | 0.67 |
<!-- end -->

**Our bit-manipulation instructions (Zb\*)**, which BOOM v3 lacks. Not part of the comparison above:

<!-- zb -->
| | Ours, 2 wide, rv64gc | Ours, 2 wide, + Zb* | Ours, 3 wide, rv64gc | Ours, 3 wide, + Zb* | *Next, not final*, rv64gc | *Next, not final*, + Zb* |
|---|---:|---:|---:|---:|---:|---:|
| CoreMark/MHz | 5.25 | 6.02 | 6.49 | 7.30 | 6.51 | 7.33 |
| Dhrystone, DMIPS/MHz | 2.19 | 2.07 | 2.93 | 2.94 | 3.19 | 3.19 |
| bench, cycles, sum | 194,648 | 193,736 | 176,119 | 175,116 | 176,119 | 175,115 |
| branchbench, cycles, sum | 161,311 | 155,427 | 132,163 | 123,170 | 131,519 | 123,297 |
| mem, cycles, sum | 70,205 | 67,065 | 67,411 | 64,025 | 66,071 | 63,928 |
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

- **Four instructions per cycle and a second memory port.** MegaBoom wins `matmul`, `sieve` and Dhrystone. How much
  belongs to the port has to be measured on our core first.
- **More misses in flight.** With slow memory and large arrays MegaBoom wins `triad` (1.2 times as fast as our 3-wide core) and `update` (1.4 times).
  It has 8 miss registers and 64-byte lines, ours 4 and 32 bytes. Easy to try: `MSHRS` is a parameter.
- **Slower than our own 2-wide core:** in the same table the 3-wide one takes 10% more cycles in `scatter` and 7% more in `update`. Worth a look.
- **Not worth copying for an FPGA:** the large reorder buffer and issue queues. BOOM medium has twice our reorder buffer and three times our queue entries, and is
  slower per cycle than our 2-wide core on all of these sets of programs, at 1.4 times the LUTs (Vivado).

## Reproduce

```
bench/boom/generate.sh                                  # fetch and generate; 10 GB of memory
bench/boom/programs.sh
bench/boom/sims.sh boom-medium boom-large boom-mega ours ours:DIR      # DIR: another checkout, as used here: one of release-all
bench/boom/run.py boom-mega,ours coremark64,bench 0,30  # simulators, programs, memory latencies
bench/boom/report.py                                    # fills the tables of this file
```

**Not done:** BOOM large and mega through Vivado, medium at 115 MHz, Linux or any large program on both, power, BOOM v4, several cores.
