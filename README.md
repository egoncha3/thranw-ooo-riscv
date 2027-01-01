# RV64GC + Zba/Zbb/Zbs CPU, in-order and out-of-order, with Sv39 MMU, caches and AXI4 (SystemVerilog + cocotb)

One RISC-V machine with two interchangeable cores:

| | `rv64_core` (default) | `rv64_ooo_core` (`OOO=1`) |
|---|---|---|
| Issue | dual, in order; lane 1: ALU, or one load, store, branch or jump | 3 dispatched, up to 4 issued and store data, 3 committed per cycle (`WIDTH=2`: two) |
| Window | - | 32-entry reorder buffer (`ROB`), 32 + ROB physical registers, 16-entry issue queue |
| Branches | 1 unresolved | 8 unresolved, recovery in one cycle from any |
| Memory | store buffer, hits under 4 misses | 16-entry store queue, hits under 4 misses, loads run ahead of older stores and complete out of order |

Both have:
- RV64I, M, A, F, D, C ("RV64GC"), Zba, Zbb, Zbs (ratified B), Zicsr, Zifencei. F and D
  can be left out (`FPU=0`)
- machine, supervisor and user modes with trap delegation; precise traps
- Sv39 virtual memory: 8-entry I-TLB, D-TLB of 16 entries (8 out of order) (4 KiB / 2 MiB / 1 GiB pages), a second level of 128 entries for
  fetch and one of 256 entries behind both, and a hardware page-table walker that remembers the upper levels; A/D bits are managed by software
  (Svade-style page faults)
- cache control for devices that access memory themselves: Zicbom (`cbo.clean`, `cbo.flush`,
  `cbo.inval`) and uncached pages (Svpbmt)
- CLINT timer, software and external interrupts; a PLIC and a 16550-compatible UART
- **boots Linux** in simulation, on both cores, and runs Ubuntu 24.04's own programs
  ([linux/README.md](linux/README.md))
- a TAGE branch predictor (five tagged tables, up to 200 bits of path history) with an
  8192-entry block-based BTB, a history-indexed table for indirect jumps, and a return stack
- 16 KiB, 4-way I- and D-caches (out of order: an I$ of 32 KiB, 8-way) with 64-bit datapaths; the I$ prefetches the next
  line or two and the targets of jumps, the D$ is non-blocking and has a stride prefetcher
- optional second-level cache in block RAM, in front of the memory (`L2_KB`, 0 = none; 512 KiB
  recommended): devices see it too, so software doesn't have to know about it
- a 64-bit AXI4 master port (32-bit physical addresses)

They share the fetch unit, predictor, decoder, execution units, CSR file,
MMU, D$ and bus unit, and pass the same tests. This file describes the
in-order core and everything shared; **the out-of-order core has its own
design document, [docs/ooo.md](docs/ooo.md)**.

Verified with cocotb on Verilator or Icarus Verilog.

```
make                   # fetch suites + run all tests (Verilator), in-order core
CORE=ooo make          # same on the out-of-order core
make SIM=icarus        # same on Icarus Verilog
MUL_LATENCY=1 make     # in-order core with the single-cycle multiplier
ROB=64 CORE=ooo make   # out-of-order core with a 64-entry reorder buffer (16, 32, 64, ...)
WIDTH=2 CORE=ooo make  # out-of-order core with two instructions per cycle instead of three
BP_CKPTS=4 make        # only 4 predictor checkpoints (default 16, out-of-order 32)
BP_SMALL=1 make core   # tiny predictor tables: everything collides (the predictor's timing checks then fail)
IC_KB=4 DC_KB=4 make   # 4 KiB, 2-way caches (or 8; the I$ also 32): many more evictions. IC_PF=0: no prefetch
DPF=0 L2_KB=256 L2_PF=2 make   # no stride prefetcher; with an L2 that fetches 2 lines ahead
make mutation          # inject 816 realistic bugs, check every one is caught
make synth             # FPGA resources / clock estimate for both cores (see fpga/README.md)
```

## What changed in v7

- **Non-blocking memory pipe** (both cores): stores retire into a store
  buffer, a load that misses leaves the pipe and completes later, hits
  continue under misses, and several line fills are in flight on AXI with
  their own read IDs.
- **Out-of-order core**, an alternative to the in-order one, with speculative
  loads.
- **Predictor checkpoints** that can recover any unresolved branch.
- **Per-instruction commit checking** against the reference model.
- AXI rule checker in simulation; the test RAM serves overlapping reads and
  interleaves their data.

## What changed in v6

| Area | v5 | v6 |
|---|---|---|
| XLEN | 32 | **64** (RV64 only): 64-bit registers and ALU, `*W` instructions, LD/SD/LWU, AMO `.D`, RV64C forms; 65×65 multiplier, radix-4 divider up to 33 cycles |
| Privilege | M | **M, S, U**: `medeleg`/`mideleg`, S-mode CSRs, SRET, `mstatus` MPRV/SUM/MXR/TVM/TW/TSR, `mcounteren`/`scounteren` |
| Memory | physical only | **Sv39**: I-TLB in IF, D-TLB in EX, page-table walker reading through the D$ |
| Bus / caches | 32-bit, 16-byte lines | 64-bit AXI, 32-byte lines (4 beats), doubleword cache RAMs |
| Physical address | 32-bit | 32-bit; an untranslated address with higher bits set, or a leaf PTE beyond 4 GiB, is an access fault |

## Status

Every program-level test below is also commit-checked: each retired
instruction is compared with the reference ISS (see Verification).

| Test group | Tests | Result (both cores) |
|---|---:|---|
| Unit (ALU incl. W/B forms, both register files, decoder + imm gen, LSU, branch, mul, div, RVC expander exhaustive with and without FP, FPU, FP divide / square root, branch predictor with full and with tiny tables, bus unit, UART and PLIC vs models) | 17 | pass |
| Second-level cache: random traffic of two masters vs a model on six configurations; what a hit costs, reads right after writes, fairness | 7 | pass |
| RVC reference model vs GNU toolchain (legality of all 49152 RV64C encodings with and without FP, expansion) | 3 | pass |
| Directed programs (hazards, M, A, B, C, RV64 W ops, CSRs, traps, faults above 4 GiB, FENCE.I, caches, pairing, fetch groups) | 47 | pass |
| Directed S/U + Sv39 programs (every bad-PTE kind, SUM/MXR, delegation, MPRV, SFENCE.VMA, straddling fetch fault, satp, counter gating, TW/TVM/TSR, PTEs written on a wrong path or just before a walk, stale predictions beside a TLB miss) | 17 | pass |
| Jumps to devices and the end of RAM, in M mode and through Sv39 pages of every size: access faults, never a read | 2 | pass |
| Interrupt programs, UART and PLIC | 5 | pass |
| Swept corner cases: an interrupt in every cycle around a wrongly predicted jump (6 kinds) and around atomic / device accesses (2); a branch resolving in every cycle of a wrong-path page walk (3) | 11 | pass |
| Random programs vs reference ISS (incl. cache misses, AMOs, LR/SC, explicit RVC) | 40 | pass |
| Random programs with random timer/software/external interrupts | 20 | pass |
| Random programs in S or U mode under Sv39 (4 KiB or 2 MiB pages, faulting aliases, SFENCE.VMA, SUM/MXR), with and without interrupts | 24 | pass |
| Memory stress: random loads, stores and atomics of every size to 12 lines of two cache sets, on fast and slow memories | 18 | pass |
| Memory order: random loads, stores and atomics to overlapping locations, with late addresses and data | 18 | pass |
| Memory corner cases (every one must occur), hit under miss, store misses | 4 | pass |
| Timing checks (IPC, stalls, multiplier, divider, traps, predictor, its reach and its recovery, RVC fetch, instruction page walks) | 25 | pass |
| Cache checks: capacity, replacement, prefetch (next lines and jump targets), FENCE.I behind the last write; second-level I-TLB | 10 | pass |
| Memory shared with a device: random buffers copied behind the caches in M, S and U mode; `cbo.*` privileges and faults, page types, what FENCE and cleaning cost; the copying device itself | 30 | pass |
| I$ stress: blocks of code that evict each other and get patched, visited in random order, on fast and slow memories; every corner case must occur | 13 | pass |
| Predictor checkpoint monitor (random, interrupts, paged, returns, lane 1, straddlers, tagged tables at work) | 8 | pass |
| In-order core only: lines that stores overwrite completely (alone and beside loads, atomics, page tables, code), the second lane's loads, stores, branches and jumps (failing addresses, wrong paths, stale predictions, illegal encodings, checkpoints), two SD at once | 37 | pass |
| Out-of-order core only: timing, 14 kinds of wrong path, 12 memory-order cases, stores that still take the first memory port, a full load-miss queue, corner cases under a shadow model | 49 | pass |
| Commit checker self-test (corrupted logs are reported) | 1 | pass |
| FP programs: hazards, conversions, flags, FS, rounding modes, boxing, reserved encodings, faults | 35 | pass |
| Random programs with FP: plain, paged, with interrupts | 80 | pass |
| FP in each core's pipeline: late results, wrong paths, the shared write port, timing | 6 in-order, 8 out-of-order | pass |
| C benchmarks (2 ISAs × 2 memory latencies, branch-heavy kernels, and memory kernels on a slow memory; checksums + instruction counts vs ISS) | 6 | pass |
| riscv-tests `p` env: `rv64ui` `rv64um` `rv64ua` `rv64uc` `rv64mi` `rv64si` `rv64uzba` `rv64uzbb` `rv64uzbs` | 149 (+3 skipped) | pass |
| riscv-tests `v` env (Sv39, demand paging): the 7 user suites | 127 (+1 skipped) | pass |
| riscv-tests `rv64uf` `rv64ud`, `p` and `v` | 46 | pass |
| riscv-arch-test 2.7.4 `rv64i_m` `I` / `M` / `C` / `privilege` | 115 | pass |
| riscv-arch-test 2.7.4 `F` / `D` | 316 | pass |
| Mutation check | the bugs of each branch were caught when their files last changed; of the 851 in the merged tree, the full run is still to do | |

- In-order timing tests and pipeline monitors are skipped on the
  out-of-order core, and the other way round. The comparison of the Python FP arithmetic with
  Berkeley TestFloat needs its generator (`TESTFLOAT_GEN`), else 38 tests are skipped.
- **Memory latency:** correctness tests run with a random 0–6 cycle wait
  before every AXI handshake (seeded per test); some add a fixed 10-40.
- **Configurations:** the out-of-order core also passes random, paged,
  wrong-path and memory-order programs with 16- and 64-entry reorder buffers. The in-order core
  passed with `MUL_LATENCY=1` in v6.
- **Long runs:** out-of-order core: 400 random programs (60 plain, 40 with
  interrupts, 40 paged, 20 both, 240 memory stress and order) with the shadow
  model on.
  In-order core: 240 memory-stress programs.
- **Simulators:** everything on Verilator 5.040, which is also lint clean with
  `-Wall`. On Icarus Verilog 12, v7 was checked with a subset (directed,
  wrong-path and a few random programs of each kind, 20 tests on the out-of-order core, 64 on the in-order one).
  The three-wide core compiles there and passed one directed test, which took 6.5 minutes; no more has been run on it.
- riscv-arch-test 2.7.4 has no B, A or virtual-memory suites; those are
  covered by riscv-tests, the ISS-checked random programs and the unit
  tests.

Skipped riscv-tests:

| Test | Reason |
|---|---|
| `rv64ui-ma_data` (`p` and `v`) | expects misaligned accesses to work; this core traps |
| `rv64mi-breakpoint` | needs debug triggers (Sdtrig) |
| `rv64mi-pmpaddr` | needs ≥ 1 PMP entry; this core has 0 (PMP CSRs read as zero, as the spec allows) |

## Performance

C kernels (`bench/`, `-O2`, `rv64imac_zba_zbb_zbs`), warm second run,
zero-wait memory. Cycles:

| Kernel | In-order | IPC | Out-of-order | IPC | Speedup | OOO, two wide |
|---|---:|---:|---:|---:|---:|---:|
| matmul 16×16 | 26310 | 1.22 | 11111 | 2.90 | 2.37x | 16181 |
| quicksort 512 | 45061 | 1.30 | 40941 | 1.43 | 1.10x | 42102 |
| CRC32 2 KiB | 96288 | 1.57 | 88102 | 1.72 | 1.09x | 90141 |
| sieve 4096 | 43588 | 1.57 | 34802 | 1.96 | 1.25x | 37982 |

"Two wide", here and below: the out-of-order core before it took three instructions per cycle, with one or two
pipeline registers fewer (those cost it 0.4% on CoreMark and 3.9% on small kernels).
In order, before loads, stores and branches could use the second lane: 30921, 50938, 98341, 56733.

CoreMark per MHz (`bench/coremark/run.sh`, GCC 13.2, everything in the caches):

| | rv64gc | with Zba, Zbb, Zbs | IPC |
|---|---:|---:|---:|
| In-order | 4.14 | 4.67 | 1.42, 1.40 |
| the same, second lane for ALU work only | 3.75 | 4.16 | 1.28, 1.25 |
| **Out-of-order** | **6.76** | **7.66** | 2.31, 2.30 |
| the same, two wide | 5.25 | 6.02 | 1.80, 1.81 |

With the gshare predictor before it was 3.63 / 4.02 and (two wide) 4.96 / 5.60.

Branch-heavy kernels (`bench/branchbench.c`). "Before", in order: the second lane for ALU work only:

| Kernel | In-order | before | Out-of-order | two wide |
|---|---:|---:|---:|---:|
| lexer | 12938 | 15059 | 8525 | 11223 |
| interpreter | 28086 | 29091 | 15538 | 22499 |
| binary search | 42020 | 42676 | 34886 | 35220 |
| binary tree | 16298 | 19393 | 13994 | 14215 |
| recursion | 9802 | 11143 | 5822 | 8392 |
| string match | 22971 | 29358 | 13814 | 19838 |
| LZ decoder | 39739 | 44188 | 27273 | 30771 |
| small calls | 7416 | 7537 | 4805 | 6159 |
| mispredicts, whole program | 8656 | 8655 | 8934 | 8846 |

Linux starting: the first 45 million instructions of an Ubuntu 24.04 session. All of them are the
kernel's (earlier versions of this file wrongly called them `ls`, `perl` and `dpkg`), 30 cycles before each read reaches the bus (`scripts/measure_ubuntu.sh`). Million cycles:

| | In-order | Out-of-order |
|---|---:|---:|
| 4 KiB, 2-way caches | 158.1 | 148.5 |
| **16 KiB, 4-way, I$ prefetches 2 lines** | **68.2** | **59.8** |
| the same without prefetch | 80.1 | |
| the same, 1 line ahead | 70.0 | |
| + four write-backs in flight | 67.3 | 55.1 |
| + refills started early for waiting stores | 65.1 | 50.9 |
| + store buffer of 8 entries instead of 4 (in-order core) | 61.6 | |
| + TAGE predictor with an 8192-entry BTB | **56.9** | 46.4 |
| + two pipeline registers for the clock | | 46.6 |
| + three instructions per cycle, store queue of 16 | | **38.9** |

Mispredicts there, in thousands (out of 45 million instructions):

| | In-order | Out-of-order | Model |
|---|---:|---:|---:|
| 256-entry BTB, gshare | 916 | 970 | 906 |
| 8192-entry BTB, bimodal counters only | 263 | | 259 |
| **TAGE and indirect targets by history as well** | **81** | **85** | 81 |

Four of five were branches, jumps and returns that the small BTB had forgotten: kernel and programs have 13,000
different ones that are taken. Each mispredict less saved only about 5 cycles, as many of them hid an
I$ or D$ miss.

The I$ made most of the difference: 64 misses per 1000 instructions with 4 KiB, 4.5 now.
What is left, in order: 18% of the cycles nothing is fetched, 16% wait for a missed load, 8% the
memory pipe stalls.

Three wide with 256 KiB of second-level cache, million cycles:

| 45 million instructions | Out-of-order | IPC | two wide |
|---|---:|---:|---:|
| Linux starting | 28.7 | 1.57 | 34.5 |
| from the first user program on (`FROM=user`; 15% of the committing cycles are in user mode) | 49.9 | 0.90 | 56.0 |

With the **second-level cache** (`L2_KB`), and with a memory twice as slow (L2 fetching 2 lines ahead, two wide, predictor before TAGE):

| | In-order | Out-of-order |
|---|---:|---:|
| none | 61.6 | 50.7 |
| 128 KiB | 48.1 | 40.9 |
| **256 KiB, 4-way** | **44.7** | **37.7** |
| 512 KiB | 44.0 | 37.1 |
| 256 KiB without its prefetch | | 39.8 |
| a memory as fast as a hit in it (the limit) | 41.2 | 34.2 |
| 60 cycles before each read: none | 86.8 | 71.7 |
| 60 cycles: **256 KiB** | **48.6** | **41.2** |
| 60 cycles: 512 KiB | 47.1 | 39.9 |

That is 26 to 27% fewer cycles at 30 cycles of latency and 43 to 44% at 60. A hit that took one cycle more would cost 1.0% (out of order) and 1.3% (in order).
CoreMark and the C kernels above, which fit into the first-level caches, take the same cycles with and without it.

**Programs instead of the start of Linux** (out of order: two wide)**:** 45 million instructions from the first one in user mode on
(`FROM=user scripts/measure_ubuntu.sh`). This is what decides now: the kernel's start has few page walks and few D$
misses. 256 KiB of L2, million cycles, each row on top of the one before:

| | In-order | Out-of-order | In-order, 60 cycles | Out-of-order, 60 cycles |
|---|---:|---:|---:|---:|
| L2 fetches 2 lines ahead | 64.9 | 55.3 | 76.0 | 66.5 |
| ... 4 lines | 64.1 | 53.5 | | 64.6 |
| + stride prefetcher in front of the D$ | 63.1 | 52.8 | 74.2 | 63.6 |
| + second-level TLB for both sides, remembered upper levels, SFENCE.VMA for one page | 58.8 | 48.3 | | |
| + jump targets and one next line prefetched into the I$ | 57.6 | 48.0 | | |
| + fetch's own second-level I-TLB | **57.3** | **47.3** | **67.8** | **57.6** |
| the same with 512 KiB of L2 | **54.5** | **44.9** | **62.1** | **52.4** |
| + in order: whole lines not read | 51.6 | | | |
| + loads, stores, branches and jumps in the second lane | 48.2 | | | |
| + a D-TLB of 16 entries | 47.1 | | | |
| + two neighbouring SD at once | **46.4** | | | |

From the first row to the one with a second-level I-TLB that is 12% fewer cycles in order and 14% out of order, at 60 cycles 11% and 13%.
Two second levels for fetch look like one too many: alone, the I-TLB one was worth 1.8% out of order. Beside the shared one
it is still worth 0.6% in order and 1.3% out of order, because it saves the wait until the walk is the oldest instruction.
Without SFENCE.VMA for one page in it, it was 0.5% and 0.9%.

**L2 size: 512 KiB** is worth 5% more than 256 at 30 cycles and 8 to 9% at 60. In an earlier version (4 lines ahead, no stride
prefetcher, out of order, 30 cycles): none 76.7, 128 KiB 57.6, 256 KiB 53.5, 512 KiB 50.8, 1 MiB 49.1.

**I$ size.** Out of order, three wide, 512 KiB of L2, 30 cycles, million cycles for 45 million instructions (`scripts/profile/run.sh`; the
rows below the second one are hacks for simulation only, with 16 KiB unless it says otherwise):

| | Ubuntu's programs | Linux starting |
|---|---:|---:|
| 16 KiB, 4-way | 35.68 | 25.68 |
| **32 KiB, 8-way** | **34.78** (-2.5%) | **25.06** (-2.4%) |
| 16-line victim buffer, looked up beside the cache for free | 35.56 (-0.3%) | |
| re-reference prediction (RRIP) instead of pseudo-LRU | 35.62 (-0.2%) | |
| a prefetched line is the next victim until it is used | 35.67 (0.0%) | |
| table of jump targets four times as large | 35.64 (-0.1%) | |
| two next lines prefetched instead of one | 36.18 (+1.4%) | |
| ... with 32 KiB, 8-way | 34.99 (-1.9%) | |

With the changes for the clock merged afterwards: 35.50 -> 34.62, -2.5% again. Path estimates (Yosys, `rv64_fetch` alone, two builds)
show no clear loss: longest path 20.4 / 21.6 -> 19.6 / 21.6 ns, longest one starting in a register 17.8 / 18.0 -> 19.0 / 18.4 (noise 3 to 7%).
In Vivado it costs no clock that can be seen (`fpga/README.md`), so it is the default; `OOO_IC_KB` in `rtl/rv64_pkg.sv` is the only switch.

Waiting for the I$ still costs 6.0% of the commit slots in the programs (6.5% before): twice the size removes only a part, so most of
what is left are lines not used for long, or never before.

The D$ misses there 28.6 times per 1000 instructions: 17.3 loads, 11.3 stores. 36% of the misses are the first touch of a line, about
60% would need a bigger cache and 4% more ways (model): 32 KiB with 8 ways would remove 14% of them.

**All of it together with the three-wide core**, out of order, the same measurement: 49.93 (three wide alone) -> **42.96** million cycles, IPC 1.05.
With a second memory port for store addresses: **41.83**, IPC 1.08.
With 512 KiB: 39.33. There, letting instructions run behind CSR instructions, atomics pass stores, and not reading
lines that are about to be overwritten (page copies) bring it to 35.48, IPC 1.27 (`docs/ooo.md`, "Lost commit slots on Ubuntu").
The cuts for the clock (`fpga/README.md`) cost about 0.5% of that (35.43 -> 35.63 in runs side by side): **35.63** (37.99 with 256 KiB).

There are 7 mispredicts per 1000 instructions here and 2 in the kernel's start. CoreMark and the C kernels fit into the
first-level caches and run without translation: within 0.4% of the cycles they took before.

Memory kernels (`bench/membench.c`: 16 KiB of data per stream, or 64 KiB in random order;
30 cycles before each read reaches the bus). "Before", in order: the second lane for ALU work only, and lines
that are overwritten completely were read all the same:

| Kernel | In-order | before | Out-of-order | two wide |
|---|---:|---:|---:|---:|
| triad | 16762 | 19241 | 24207 | 24160 |
| copy | 8838 | 11635 | 11401 | 16265 |
| stride | 24023 | 24292 | 19074 | 19071 |
| chase | 35231 | 35231 | 36127 | 36125 |
| update | 41172 | 42197 | 14332 | 14391 |
| histogram | 16287 | 18337 | 23815 | 23833 |
| scatter | 25622 | 26316 | 26947 | 26958 |

With 256 KiB of second-level cache, which holds all their data (so this shows what a hit is worth, not what a program gains):

| | triad | copy | stride | chase | update | histogram | scatter |
|---|---:|---:|---:|---:|---:|---:|---:|
| In-order | 12571 | 8323 | 8837 | 9829 | 16960 | 14714 | 17156 |
| In-order, before | 14623 | 8327 | 9006 | 9829 | 17985 | 16764 | 17507 |
| Out-of-order | 9306 | 6447 | 8250 | 10701 | 6662 | 8296 | 17521 |

The kernels start with a clean D$. In order, `copy` and `scatter` had first become 2.5% and 4.5%
slower with the second lane. In `copy` the stores waited at most 7 cycles for the rest of their line, which itself waited for loads from
memory, and then read the line after all: 15 now. In `scatter` no refill for a later store could start while data of any line came in: now
only the oldest store's own line holds it back. `triad` got 4% slower out of order: early refills for its stores
take MSHRs that its loads could use. Three instructions per cycle bring nothing here; the store queue of 16
entries helps `copy`, and the whole program (which also fills the arrays): 577,000 -> 416,000 cycles.

- The in-order core gains nothing on cached code from the new memory pipe,
  and loses nothing either; it's 1.1-2.6x faster when loads and stores miss.
- The out-of-order core gains most where the in-order one stalls on
  load-use, multiply and pairing rules (matmul, sieve). qsort is limited by
  mispredicted branches; chase is one long chain
  of dependent misses that nothing can hide. histogram and scatter compute
  store addresses from loaded values: histogram gains from loads that run ahead
  of such stores; scatter's stores all miss, and depend on early refills.
- `docs/ooo.md` breaks down where the out-of-order core's cycles go.
- TLB hits add no cycles. A miss that the second-level TLB knows costs a few cycles; else it is a walk: one PTE read
  through the D$ if the upper levels are known, up to 3 if not. An I-TLB miss costs the walk
  plus a refetch.

## Microarchitecture (in-order core)

```
          +-------------+   +---------+   +-------------+   +-------+   +--------+   +------+
   PC --> | IF          |-->| parcel  |-->| EX lane 0   |-->| M1    |-->| M2     |-->| WB   |
          | I$ 8B block |   | buffer  |   |    lane 1   |   | D$ hit|   | D$ miss|   | 2 wr |
          | BTB, dir.,  |   | ID:     |   | (ALU only)  |   | MUL   |   | AMO    |   |      |
          | RAS, I-TLB  |   | align,  |   | DIV, CSR    |   |       |   | ld aln |   |      |
          |             |   | expand, |   | D-TLB, PTW  |   |       |   |        |   |      |
          |             |   | issue   |   | commit point|   |       |   |        |   |      |
          +-------------+   +---------+   +-------------+   +-------+   +--------+   +------+
                 |                              |  PTE reads injected into M1   |
                 +---------------------- BIU (D$ priority) -----------------+
                                               |
                                          AXI4 master
```

### Fetch and RVC
- IF looks up the aligned 8-byte block holding `pc` (four 16-bit parcels; 16 bytes on the out-of-order core) in
  the I$ (even/odd word banks per way) and the predictor, and pushes the
  parcels from `pc` on into a **16-entry parcel buffer**. It fetches whenever
  the buffer has room for a whole block, not counting what ID takes that cycle.
- Parcels fetched together share one entry of a small **group table**: block
  address, predicted target and predictor checkpoint. A parcel only holds the
  group's number and its place in the block.
- A **predicted-taken** instruction ends the group, and fetch continues at the
  target. The target's first parcel is marked so ID can tell the two apart.
  A predicted 32-bit instruction in the last parcel straddles into the next
  block: fetch first takes just that block's parcel 0, then goes to the
  target.
- **ID aligns** up to two instructions from the buffer head:
  - a parcel with `[1:0] != 11` is a 16-bit instruction, expanded to its
    32-bit form (`rv64_rvc_expand.sv`)
  - otherwise it and the next parcel form a 32-bit instruction
  So a straddling instruction costs nothing once its second half has
  arrived, and a taken branch can still pair with its target.
- **Stale BTB entries** (aliasing, self-modified code):
  - a wrong length bit can leave a stray parcel between a branch and its
    target; ID drops it
  - if a 32-bit instruction is cut in half, ID issues a *refetch* that
    makes EX redirect to that instruction and drop the entry
- The rest of the core only sees 32-bit encodings, plus a "compressed" bit
  used for `pc+2` links and fall-through. With C there are no
  instruction-misaligned exceptions, and `mepc[0]` is the only hard-wired bit.
- **Fetch faults:** when `pc` can't be fetched, IF pushes one marked parcel
  instead and waits for a redirect. It becomes an instruction for EX that
  raises an access fault, a page fault, or (I-TLB miss) starts a walk.
  `xtval` is the faulting parcel's address, which for a 32-bit instruction
  can be its second half.
  Only cacheable RAM can be executed. Any other physical address, also behind
  a valid translation, is an access fault and never reaches the bus: a wrong
  path can lead anywhere, and reading a device register can change it.

### Issue (asymmetric dual issue)
- **Lane 0** executes everything. **Lane 1** executes ALU work (OP,
  OP-IMM including every Zba/Zbb/Zbs instruction, LUI, AUIPC, and their
  compressed forms), and what the other lane leaves free of the units there is one of:
  - *a load or store* (integer; no atomic or CBO) beside ALU work, a branch or a jump
  - *a branch or jump* beside ALU work, a multiply or divide, a load or store
  - *a second SD* beside an SD, if both use the same base register and lie in the same 16 bytes of offset
    (`sd ra,8(sp); sd s0,0(sp)`): function entries, `memset`, page copies
- The two oldest instructions issue together when:
  - the second is lane-1 capable
  - it doesn't read the first's result
  - neither waits on a late result (below)
  - the first isn't a trap/MRET/SRET/SFENCE.VMA/FENCE.I/refetch/fetch fault
  - no wrong kind of prediction sits on a load, store or branch pair, and a load beside ALU work doesn't write the same register
- There is still one branch unit, one address adder with its D-TLB port, and one cache port; `ex_c1` and `ex_m1` say whether
  lane 1 has them. A load or store of lane 1 changes places with its partner on the way to M1, so the memory pipe is always
  lane 0 there. The second SD needs no address of its own: the store buffer gets both, and both must be in the same page of
  cached RAM. If they aren't, both are fetched again and issued one by one.
- **Late results:** loads, AMOs and (with `MUL_LATENCY=2`) multiplies produce
  their value in M2. An instruction that needs it waits one cycle in ID while
  the producer is in EX, then picks it up from M2 in EX.
- ID also waits while a redirect is being carried out and during a page walk.

### Forwarding and register file
- Forwarding is decided in ID, one cycle ahead: all 4 operands come from both
  lanes of EX, M1 and M2 (6 sources, youngest first) or the register file, and EX
  starts with them in registers. The one exception is a late result that is in M2
  just then: a flag set in ID makes EX take it from there.
- An instruction held in EX (divide or D$ miss) keeps its operands, and captures
  the data of a missed load when it arrives. A divide only latches its operands
  once the D$ is not stalling, so a late operand is final when it does.
- **LVT register file:** one 32×64 bank per write port (4 read ports each)
  plus a live-value table saying which bank has the newest copy. Write-through
  from both ports; port 1 (the younger lane) wins a same-register conflict.

### Control and precise traps
- Every prediction is checked in EX, and a wrong one costs 3 bubbles: the redirect
  goes through a register before it reaches fetch and the predictor, and what
  entered EX in that cycle is dropped. Traps, MRET, SRET, FENCE.I, SFENCE.VMA,
  satp writes and refetches redirect the same way from
  lane 0. A taken prediction on a lane-1 instruction redirects and evicts
  that BTB entry. A branch or jump in lane 1 is checked by the same unit, and only lane 1 behind it is wrong then.
- EX is the commit point. Everything past EX completes, so M1/M2 never
  squash. Lane 0 takes all exceptions and interrupts, except those of a load or store in lane 1: then lane 0 commits
  and lane 1 alone traps or waits for its page walk. Any lane-0 redirect squashes lane 1, whose exception then never happened.
- An instruction that raises an exception or misses in a TLB is dropped from EX,
  with everything behind it. The trap (one cycle later) or the page walk works from
  saved registers, so the address checks don't reach the stall or the trap logic.
  Loads and stores normally commit in the cycle they are checked. Only when one also
  has to redirect (a stale prediction on it, or on lane 1 beside it) does it wait a
  cycle.

### Predictor
Looked up by the address of the block that is being fetched (8 bytes, or 16 on the out-of-order core: each half has its own banks), before any
instruction is known.

| Table | Size | What for |
|---|---|---|
| BTB | 4096 sets x 2 ways, 16-bit tag | where in the block a branch or jump is, its length, kind and target. Two per block |
| bimodal | 1024 x 4 (a 2-bit counter for each parcel of a block) | taken or not, by address |
| TAGE | 5 tables x 2 banks x 512, 8-bit tag, 3-bit counter | taken or not, by the last 2, 6, 15, 40 or 100 taken branches and jumps. The longest history that knows the branch decides |
| indirect targets | 512, 8-bit tag, 2-bit confidence | target of an indirect jump or call, by the last 16 taken ones. A miss uses the BTB's (last) target |
| return stack | 8 | target of a return |

- The first entry at or after the fetch address that is a jump, or a branch predicted
  taken, ends the fetch group.
- **History** is 200 bits: two for each taken branch or jump, a hash of where it was and where
  it went.
- **Every table is read through registers**, so no RAM is read between the PC and the next PC:
  - The BTB and the bimodal counters are read with the address of the *next* fetch, at the moment
    it goes into the PC, as block RAM does.
  - The tagged tables are looked up **one group ahead**. Their index is made of the start of the
    group before and the history before that; the address of the block itself is in the tag, which
    is compared when it is known. That needs no second prediction that overrides the first, and
    costs no bubble. The first group after a redirect has no group before it and does without
    (3% more mispredicts than with an index saved for it).
- **Way 1 of the BTB has a hashed index.** Blocks that collide in way 0 rarely do in way 1, which
  is as good as twice the ways. The entry trained longer ago is replaced, by 4-bit time stamps.
- `auipc ra` + `jalr ra, ra` is a direct call with one target, so it uses the BTB and leaves
  the indirect targets alone. Real programs are full of them.
- A branch gets an entry when it is first taken. Until then it is predicted not taken
  and trains nothing.
- **Training** works from what the lookup read, which waits in the group's checkpoint: a
  table needs one read and one write port. Two branches in flight on one counter can lose a
  step. It takes two cycles, so the first groups after a mispredict still see the old tables.
- `scripts/bpmodel` models all of it on branch traces of real programs; the sizes come from there.

### Predictor state and checkpoints
- History and the return stack are purely speculative: they advance as
  groups are fetched.
- Each fetch group takes a **checkpoint** of the state before it: history,
  return-stack pointer, count and top entry. It also holds what the group's lookup read, for
  training. Instructions carry only the checkpoint's index.
- A redirect names its instruction's checkpoint. The predictor returns to the
  state just before that instruction, then applies the real outcome if it was
  a mispredicted branch, call or return. It takes one cycle, and works from
  **any live checkpoint**: older instructions need not have committed, which
  is what the out-of-order core needs.
- Checkpoints older than the last commit are freed. `BP_CKPTS` (default 16,
  32 for the out-of-order core) sets how many there are; fetch waits when
  none is free, which never happens with 16 on this pipeline.
- Known limit: a wrong path that pops several return addresses and then
  pushes can damage deeper stack entries. That costs a misprediction later,
  never correctness.

### Virtual memory (Sv39)
- Translation applies to fetch below M, and to data when the effective
  privilege (`MPRV` ? `MPP` : current) is below M, with `satp.MODE` = Sv39.
  ASIDLEN = 0. `satp` accepts Bare and Sv39 only (other writes are ignored).
- **I-TLB** (in IF): 8 entries, fully associative, round-robin. It translates
  `pc` for the I$ tag compare (the I$ is indexed by the untranslated
  `pc[11:0]`, so it is VIPT). A permission failure or a non-canonical `pc`
  pushes a page-fault parcel; a miss in both levels pushes a "walk" parcel.
- **Second-level I-TLB** (`rv64_itlb2.sv`, in the fetch unit): 128 entries, direct-mapped, in distributed
  RAM. It is looked at only after a miss in the first, from registers, and costs 4 cycles
  instead of a walk (18 and more, and out of order the walk waits until it is the oldest).
  Only finished walks fill it. SFENCE.VMA for one page drops that page's entry
  and the superpages in the same half of the address space; every other flush empties it. A walk that
  ends during a flush fills nothing.
- **D-TLB** (in EX, with its own address adder): same structure, 16 entries (8 in the out-of-order core). EX is the commit
  point, so page faults are precise like every other exception, and M1/M2
  and the D$ only see physical addresses.
- Entries keep R/W/X/U/D and whether the page is cached, and are rechecked on every access (privilege, SUM
  and MXR can change without SFENCE.VMA). SFENCE.VMA and `satp` writes flush
  all TLBs and refetch; SFENCE.VMA with an address (rs1 not x0) drops only that page. Linux sends 98% of them that way.
- **Second-level TLB** (in `rv64_ptw.sv`): 64 sets x 4 ways of 4 KiB pages, for both TLBs, looked up when one of them misses.
  If its entry doesn't allow the access, the walker asks memory all the same: software may have set A or D
  or loosened the page without a flush.
- **Upper levels:** the walker keeps 8 pointers to tables of 4 KiB pages and 4 to tables of 2 MiB pages, so a walk is
  mostly a single read. Every SFENCE.VMA for a page drops its pointers too. A flush during a walk
  keeps that walk's results out of everything.
- **Page-table walker** (`rv64_ptw.sv`): runs for a D-TLB miss in EX, or for
  an I-TLB "walk" parcel once it reaches EX. What the second-level TLB doesn't know is read from memory: each PTE read is injected into
  M1 as a doubleword load and its data taken from M2, so it goes through
  the D$ behind all older stores, which it sees in the store buffer. EX is empty
  and ID waits during a walk, so interrupts wait for it to finish. A load or store is
  fetched again while its walk runs, a fetch miss after it.
- **Faults:** page fault for a non-canonical address, V = 0, W without R,
  bits 63 or 60:54 set (no Svnapot), a memory type (bits 62:61) that is reserved, in a
  non-leaf or with `menvcfg.PBMTE` = 0, a non-leaf with D/A/U set, a
  misaligned superpage, a permission failure, or **A = 0 / D = 0 on a write**
  (no hardware A/D update: software sets them, as Linux and riscv-tests'
  `vm.c` do). Access fault for a PTE outside cacheable RAM or a leaf beyond
  the 32-bit physical space. Only successful walks fill a TLB.

### Memory pipe: store buffer, D-cache, atomics
`rv64_dmem.sv` holds the store buffer and load-miss queue, `rv64_dcache.sv`
the cache itself.

- **D$:** 16 KiB, 4-way, 32-byte lines, tree pseudo-LRU (`rv64_plru.sv`), write-back + write-allocate,
  one bank per doubleword of the line. It has separate ports for loads,
  stores, refills and special operations, `MSHRS` misses in flight (4) and a
  **write-back queue** of four lines: a modified line that gets replaced waits there until
  memory has confirmed it, and a miss to that line waits as long.
- **What was used counts for the replacement a cycle later** (both caches): a miss right behind a use may replace the line just used. In the
  tightest loops that gives more misses or fewer, in programs nothing that can be measured. Only the I$'s unit test checks this rule cycle
  by cycle; for the D$ `test_cache_dcache_conflicts` checks the replacement with uses a few cycles apart.
- **Stores** leave the pipe into an 8-entry **store buffer** and enter the D$
  from there, in order. A load compares with every entry and takes each byte
  from the youngest store that has it, the rest from the cache.
  While the oldest store waits for its line, the D$ looks up the ones behind it every
  other cycle and starts their refills.
- **Whole lines:** four SD in ascending order that fill a line (page copies, `memset`) are marked as one, and the line isn't
  read from memory: a miss only takes a place in the cache. While a run of them is still growing at the head of the buffer, its
  first store waits up to 15 cycles for the rest (not if a load, atomic or walk needs the buffer empty).
- **Loads** look up D$ and store buffer in M1.
  - *hit:* data in M2, as before
  - *miss:* the load leaves the pipe and waits in a 4-entry **load-miss
    queue**, keeping the bytes it got from the store buffer. A second load
    to the same line joins the refill. Each takes its doubleword as it comes
    off the bus, and writes the register through a free write-back slot.
- **Scoreboard:** the destination of a missed load is marked pending. An
  instruction that needs it waits in EX; one that overwrites it cancels the
  late write. Everything else carries on.
- **Refills** can be hit early: a doubleword is usable from the cycle it
  arrives. A miss whose way to replace is itself being refilled waits.
- **Special operations** wait for the store buffer to drain and run alone (in the
  out-of-order core atomics don't: `docs/ooo.md`):
  - *atomics:* refill first on a miss, then one read-modify-write cycle
  - *uncached:* CLINT, `0xF…` and pages of type NC or IO (Svpbmt; no difference between
    the two): single-beat accesses, strictly in order
  - *`cbo.clean`, `cbo.flush`, `cbo.inval`:* one lookup. A modified line goes to the write-back
    queue, and the instruction is done without waiting for memory: about 12 cycles per
    line when cleaning a buffer. The next device access waits until memory has confirmed it all
  - *FENCE.I:* clean every dirty line (one cycle per set, and a write-back per dirty line)
- **A extension:**
  - LR sets a reservation. SC succeeds only with a valid reservation for its
    address, and always clears it. Plain stores leave the reservation alone.
    `.W` forms work on the addressed word of the doubleword.
  - AMOs and LR/SC are supported in cacheable RAM only. A misaligned address
    traps with cause 4 (LR) / 6 (SC/AMO). An uncached one traps with an
    access fault, cause 5 / 7. LR translates as a load (page fault 13), SC
    and AMOs as stores (15), SC even when it is going to fail.
- **Devices that access memory** don't go through the caches, and the caches don't notice them.
  Software cleans a buffer before a device reads it. Before a device writes one, software
  invalidates or flushes it, and once more afterwards if a load (also one on a wrong path) may have
  brought a line back meanwhile. Or it maps the buffer as uncached. Linux does all this in its DMA functions
  (`linux/copytest.c`).
  - `cbo.*` works on the 32-byte line of any address in RAM, however the page is mapped, and
    needs the permission to read it. Faults are those of a store (15, 7).
  - A second-level cache changes nothing here: devices go through it.
  - Atomics on an uncached page: access fault. Instruction fetch ignores the type: FENCE.I.
- **Ordering:** `FENCE` holds back later loads (if its successor set has R or I) until all
  older loads have their data, so a program that waited for a device then sees what the
  device wrote. Nothing else has to wait. Uncached accesses, `cbo.*` and atomics wait for everything older
  and hold everything younger, so `aq` and `rl` need nothing. (Out of order, atomics without `rl` don't wait for older stores.) A store to the cache
  is not visible to anyone else before a `cbo.*` or an eviction.

- **Stride prefetcher** (`rv64_dpf.sv`, `DPF` steps ahead, 0: none): 64 loads, by PC, with their last address and step. After three equal
  steps it asks for the line four steps on (four lines, if the steps are smaller), within the page. The D$ looks for it when no store wants
  that port, and fetches it only while two MSHRs are free: loads and stores that miss come first. It works from registers
  and adds nothing to a lookup. Cache control, atomics and device accesses empty it: a line that
  software has just dropped must not come back because of an earlier load.

### I-cache, bus
- **I$:** 16 KiB, 4-way (out of order 32 KiB, 8-way: `OOO_IC_KB` in `rv64_pkg.sv`), 32-byte lines, tree pseudo-LRU, doubleword rows (one 8-byte
  fetch block per row). Up to 4 refills in flight. They write beats as they arrive,
  and each can be fetched from the next cycle on; the line they replace stays usable
  until the first beat.
- **Prefetch:** after each lookup the I$ checks the next two lines of the same page and
  refills what is missing. This works from registers, so it adds nothing to the lookup.
  With the second-level cache it is one line (`IC_PF`): refills are quick then, and the second one is
  in the way more often than it helps.
- **Prefetch of jump targets:** a table of 1024 entries (one block RAM) remembers for each line that
  missed which line was fetched four lines earlier. When that one comes by again, the line that
  missed is fetched ahead. It knows nothing of jumps; it learns the order of the lines.
- **Size:** both caches are looked up with untranslated address bits, so a way is at most
  a page (4 KiB). More than 16 KiB takes more ways: the out-of-order core's I$ has 8 (`IC_KB=32`).
- **BIU:** one AXI4 master port with independent reads and writes:
  - reads: AXI IDs 0-3 are the D$'s misses, 8-11 the I$'s, 15 uncached. All can
    be in flight together and their data may interleave.
  - writes: a 4-beat line or a single beat with byte strobes, sent one after the other without
    waiting for the responses, all with ID 0
- The SoC has a 1→3 AXI interconnect: RAM, CLINT, test I/O.

### Second-level cache
`rv64_l2.sv`, on the memory side: behind the interconnect and in front of the memory controller, AXI4
slave to one and master to the other. Every access to RAM goes through it, a device's too
(`rv64_axi_merge.sv`). So nobody can see it, cleaning a line to it is enough (`cbo.clean`), and
nothing in the core or in software changes. `L2_KB` sets the size (0: none), `L2_WAYS` 4 or 8 ways.

- 32-byte lines like the first-level caches, write-back, tree pseudo-LRU. Tags, data and the LRU
  tree are block RAMs with registered reads, one read and one write port each. After reset it clears
  its tags (a cycle per set) and accepts nothing meanwhile.
- **Hit:** the first doubleword is on the bus in the third cycle after its address was taken, the others
  follow one per cycle, also from one line to the next. All ways are read together with the tags.
- **One operation at a time looks up the RAMs**, 4 cycles each, as a line has 4 beats. The next one sees
  everything the last one did, so there are no hazards between them, with one exception: a read that
  starts in the upper half of a line waits for a doubleword that is still being written.
- **Misses:** 8 in flight. A beat from memory goes to whoever waits for it and into the RAM at the same
  time. Hits and other misses go on; answers with different IDs overtake each other.
  What can't be done yet (the line is on its way, its write-back isn't confirmed, no free register) goes back and
  is tried again when something changes.
- **Writes** are confirmed as soon as all their data is in the write queue (4 entries); a read
  looks for its line there first. A line written whole replaces another one without reading memory.
  Part of a line that isn't there: the line is fetched first.
- **Prefetch:** a read that misses also fetches the next four lines (`L2_PF`), and the first read of a prefetched line
  the one four further on, within 4 KiB. A program that reads on finds everything there.
  Programs that jump around only pay for this, so the cache counts: while fewer than one prefetched line in four gets
  read (`PF_GOOD`), a miss fetches one line ahead. `membench.c` with arrays of 512 KiB, memory 30 cycles away, out of order:
  `update` 24,055 -> 18,959 cycles, `scatter` 246,124 -> 233,648, `chase` 43,148 -> 45,698 (it lost), the others and Ubuntu's
  user part unchanged (41.83 -> 41.80 million). One in two: `scatter` 216,968, but Ubuntu +0.3%.
- **Limits:** a burst has to stay within a 32-byte line, and an ID can have one read in flight. Both hold for the
  core. A real device with longer bursts needs an adapter that splits them in front of it.

### M extension and interrupts
- **Multiply** (`rv64_mul.sv`):
  - `MUL_LATENCY=2` (default): in M1, with operands registered at the end
    of EX
  - `MUL_LATENCY=1`: in EX
- **Divide** (`rv64_div.sv`): radix-4 with leading-zero skip, in EX. It
  stalls `1 + ceil(bits(|a|)/2)` cycles (1–33). `*W` forms divide the
  sign/zero-extended low words.
- **Interrupts:** a CLINT (SiFive layout, 64-bit registers) provides
  MSIP/MTIP. MEIP comes through a 2-flop synchronizer. SSIP/STIP/SEIP are
  set by software. Interrupts are never taken mid-divide or mid-walk.
  Priority MEI > MSI > MTI > SEI > SSI > STI; M-level ones are enabled
  below M or with MIE, delegated ones below S or in S with SIE.

### CSRs

| CSR | Behaviour |
|---|---|
| `misa` | `0x8000_0000_0014_112F` (RV64 I M A B C D F S U; `...1107` without F and D); writes ignored |
| `mvendorid` `marchid` `mimpid` `mhartid` `mconfigptr` | read-only 0 |
| `mstatus` / `sstatus` | SIE MIE SPIE MPIE SPP MPP MPRV SUM MXR TVM TW TSR writable (MPP = 2 becomes U); FS writable, SD = FS is Dirty; UXL = SXL = 2; VS/XS/UBE 0 |
| `fflags`, `frm`, `fcsr` | exist while FS isn't Off |
| `medeleg` / `mideleg` | causes 0–9, 12, 13, 15 / SSI, STI, SEI |
| `mie` `mip` / `sie` `sip` | MSIP, MTIP, MEIP live from the SoC; SSIP, STIP, SEIP software-written (SSIP also via `sip` when delegated) |
| `mtvec` `stvec` | direct mode only; `mtvec` resets to `0x8000_0000` |
| `mepc` `mcause` `mtval` `mscratch`, `sepc` `scause` `stval` `sscratch` | read/write (`xepc[0]` = 0) |
| `satp` | Bare or Sv39, ASID read-only 0; other modes ignored |
| `mcounteren` `scounteren` | gate `cycle`/`time`/`instret`/`hpmcounter*` below M |
| `menvcfg` `senvcfg` | CBIE, CBCFE (who may use `cbo.*`; CBIE = 2 becomes 0), FIOM (no effect: `FENCE` orders devices and memory alike); PBMTE in `menvcfg`; the rest 0 |
| `mcycle` `minstret` `mcountinhibit` | 64-bit; a CSR write overrides the writer's own increment |
| `mhpmcounter3` | branch mispredictions (incl. refetches) |
| `mhpmcounter4` / `mhpmcounter5` | I-cache / D-cache misses (the D$ count includes PTE reads) |
| `cycle` `time` `instret` `hpmcounter3..5` | read-only aliases; `time` reads the CLINT's `mtime` |
| `mhpmcounter6..31` `mhpmevent3..31` `pmpcfg0,2..14` `pmpaddr*` | read-only 0 |
| anything else (incl. the RV32-only `*h` counters) | illegal instruction |

WFI is a NOP where it is legal (illegal in U, and in S with TW = 1).
SFENCE.VMA and `satp` are illegal in U and in S with TVM; SRET is illegal
in U and in S with TSR; MRET below M.

### Traps

| Cause | code | `xtval` |
|---|---|---|
| Instruction access fault (physical address not in RAM, untranslated `pc` ≥ 4 GiB, PTE outside RAM) | 1 | address of the faulting parcel |
| Illegal instruction | 2 | instruction bits (16-bit ones zero-extended) |
| Breakpoint (EBREAK, C.EBREAK) | 3 | PC |
| Load / store-AMO address misaligned | 4 / 6 | address |
| Load / store-AMO access fault | 5 / 7 | address |
| ECALL from U / S / M | 8 / 9 / 11 | 0 |
| Instruction / load / store-AMO page fault | 12 / 13 / 15 | virtual address |
| S software / timer / external, M software / timer / external interrupt | bit 63 + 1 / 5 / 9, 3 / 7 / 11 | 0 |

Traps go to M unless they happen below M and their bit in `medeleg` /
`mideleg` is set.

### Files

| File | Purpose |
|---|---|
| `rtl/rv64_core.sv` | in-order core: issue logic, two-lane EX, D-TLB, walker control, M1/M2/WB, traps, commit |
| `rtl/rv64_fetch.sv` | PC, I-TLB, I$, predictor, parcel buffer, RVC aligner |
| `rtl/rv64_tlb.sv`, `rv64_ptw.sv`, `rv64_pte_perm.sv` | fully associative TLB; Sv39 walker with the second-level TLB; leaf permission check |
| `rtl/rv64_itlb2.sv` | fetch's second-level I-TLB |
| `rtl/rv64_rvc_expand.sv` | 16 → 32-bit instruction expansion |
| `rtl/rv64_icache.sv` / `rv64_dcache.sv` | caches (D$: non-blocking, atomics) |
| `rtl/rv64_dpf.sv` | data prefetcher: loads that walk in equal steps |
| `rtl/rv64_dmem.sv` | in-order core's memory pipe: store buffer, load-miss queue |
| `rtl/rv64_ooo_core.sv` | out-of-order core: dispatch, reorder buffer, EX, commit, system instructions |
| `rtl/rv64_ooo_rename.sv`, `rv64_ooo_prf.sv`, `rv64_ooo_iq.sv` | rename tables + free list + checkpoints, physical registers, issue queue |
| `rtl/rv64_ooo_lsu.sv` | out-of-order core's memory pipe: AGU, D-TLB, store queue, load-miss queue |
| `rtl/rv64_biu.sv` | cache requests → AXI4 master, several reads in flight |
| `rtl/rv64_bpu.sv` | branch predictor: BTB, TAGE, indirect targets, speculative history and return stack, checkpoints |
| `rtl/rv64_regfile.sv` | 4R/2W LVT register file |
| `rtl/rv64_forward_unit.sv` | one operand's 6-source forwarding mux |
| `rtl/rv64_alu.sv` | RV64I + Zba/Zbb/Zbs ALU incl. `*W` / `.uw` forms (both lanes) |
| `rtl/rv64_decoder.sv`, `rv64_imm_gen.sv`, `rv64_branch_unit.sv`, `rv64_lsu.sv`, `rv64_ldfmt.sv` | datapath pieces |
| `rtl/rv64_mul.sv`, `rv64_div.sv`, `rv64_csr.sv`, `rv64_clint.sv` | M extension, CSRs and privilege state, CLINT |
| `rtl/rv64_axi_xbar.sv`, `rv64_axi_regs.sv` | 1→3 interconnect, AXI→register adapter |
| `rtl/rv64_l2.sv` | second-level cache in front of the RAM |
| `rtl/rv64_hub.sv`, `rv64_hub_port.sv` | keeps the D$s of two cores coherent, and a core's port to it; in no SoC yet (`docs/two-cores.md`) |
| `rtl/rv64_axi_merge.sv` | 2→1: the core and a device share the RAM |
| `rtl/rv64_board_top.sv` | everything of ours on the RFSoC 4x2 (`docs/board.md`): core, L2, the ARM's memory window and control registers |
| `rtl/rv64_axi_split.sv`, `rv64_axi_halt.sv` | any AXI4 burst → pieces within a 32-byte line; stops the core's memory port so that it can be reset |
| `rtl/rv64_virtio_regs.sv`, `rv64_board_ctl.sv` | virtio-mmio registers seen from both sides; what the ARM sees: run, console, status, virtio |
| `rtl/rv64_board_sim.sv`, `rv64_axi_slave_check.sv` | the board in simulation; AXI rules for ports where we are the slave |
| `rtl/rv64_axi_copy.sv` | simulation: a device that copies memory, with an AXI4 master of its own |
| `rtl/rv64_uart.sv`, `rv64_plic.sv` | 16550-compatible UART (registers and FIFOs), interrupt controller |
| `linux/` | builds and boots Linux on the simulated SoC |
| `rtl/rv64_axi_mem_sim.sv` | simulation RAM: random latency (`+mem_maxlat`, `+mem_minlat`, `+mem_seed`), 4 overlapping reads |
| `rtl/rv64_axi_check.sv` | ends the simulation if a master (core, device, second-level cache) breaks an AXI rule, or the core fetches from anything but RAM |
| `rtl/rv64_soc.sv` | simulation top (`OOO`, `ROB`, `MUL_LATENCY`, `BP_CKPTS`, `L2_KB` parameters) |
| `docs/ooo.md` | design of the out-of-order core |
| `docs/two-cores.md`, `scripts/cohmodel/` | design of two cores with coherent caches, and a model that checks its protocol (no RTL yet) |
| `docs/HANDOFF.md`, `CLAUDE.md` | setup, status, lessons, next steps; working notes for Claude Code |
| `fpga/` | synthesizable SoC (AXI BRAM), estimate script, v4 results |
| `fpga/rfsoc4x2/` | the board: Vivado scripts, the ARM's program, **guide for the first day** |
| `bench/` | freestanding C benchmarks |

### SoC memory map

| Address | Access | Meaning |
|---|---|---|
| `0x0200_0000` | RW | CLINT: `msip` +0, `mtimecmp` +0x4000, `mtime` +0xBFF8 (64-bit, uncached) |
| `0x8000_0000` | RWX | RAM, 2 MiB (aliased), reset PC (cached; atomics and page tables allowed) |
| `0xF000_0000` | W | TOHOST (low word): 1 = pass, `(n<<1)\|1` = failed test *n*; ends simulation |
| `0xF000_0008` | W | SIGOUT (low word): each word written is streamed to the testbench |
| `0xF000_0010` | W | IRQACK: tells the testbench's interrupt source to drop `ext_irq` |
| `0xF000_1000` + 8 r | RW | UART register r (low byte), 16550 layout |
| `0xF000_2000` | RW | a device that copies memory behind the caches: +0 from, +8 to, +16 how many doublewords (starts it), +24 a read that is answered when it is done |
| `0xF400_0000` ... | RW | PLIC, standard layout, 32-bit accesses. Source 1 is the UART; context 0 is M, 1 is S |

Physical addresses are 32 bits.

### Floating point (F and D)
- `rv64_fpu` does everything but divide and square root: one operation per cycle, 5 cycles
  each, never stalls. All of it goes through one fused multiply-add datapath with
  subnormals in full, all rounding modes and flags, and NaN boxing. `rv64_fdivsqrt` is
  iterative: 32 cycles for a double, 17 for a single, 2 for special cases.
- **In-order core** (`rv64_fpipe`): an FP instruction goes through lane 0 and commits in EX like
  any other; its result comes later. A scoreboard of the f registers holds an instruction
  in ID while it reads or writes one that is on its way: 6 cycles from an operation to
  one that depends on it. Results for x registers (compares, moves, conversions) are
  written like the data of a missed load, and only after everything older has passed M2.
- **Out-of-order core**: x and f registers are renamed onto one set of physical registers.
  FP issues through port 0. See `docs/ooo.md`.
- An FP exception never traps: it sets a flag. CSR instructions wait until all older flags
  have arrived.
- **`mstatus.FS`** becomes Dirty when an f register is written, when a flag is raised, and by
  any write to `fflags` / `frm` / `fcsr`. While it is Off, every FP instruction and FP CSR is
  illegal. So is a reserved rounding mode, static or in `frm`, even where nothing is rounded.
- Misaligned FP loads and stores trap, like the integer ones.

## Verification

**Reference ISS** (`tests/common/iss.py`) models the same SoC and
implementation choices: RV64 A, C (its own expander, checked against the
GNU toolchain), Zba/Zbb/Zbs, M/S/U with delegation and Sv39 (it walks the
page tables on every access, with no TLB, so it is the specification the
RTL's TLBs must agree with). It matches every applicable arch-test
reference signature and passes the same riscv-tests, `v` environment
included.

**Commit checker.** Every simulation (core tests, riscv-tests in both
environments, arch tests, one benchmark run per ISA) logs each committed
instruction, both lanes in order: PC, encoding (in-order lane 1: not logged), the
register written and its value, and for stores the physical doubleword
address, byte enables and data. The ISS then replays the program and
compares each instruction it retires with the next logged commit, failing
at the first difference with the commits before it, e.g.

```
commit #1464 differs
  ISS pc=0x80000552 inst=0x4094d133 x2=0xffffffffffffffff
  RTL pc=0x80000552 (lane 1) x2=0x7ffffff
```

Reads of CSRs the ISS can't model exactly (`cycle`/`mcycle`, `time`,
`hpmcounter*`, `mip`/`sip`) take the RTL's value from the log, so results
computed from them are still checked. A load that completes after it left
the pipe is logged with its late value. AMO and SC writes are checked like
stores. The `retire_*` debug ports are unconnected in the FPGA top and synthesise away.

**Floating point.** `tests/common/softfloat.py` is the reference: IEEE 754 on exact Python
integers. It agrees with Berkeley TestFloat on 104 million vectors (every operation, format and
rounding mode, results and flags), and the ISS with it on riscv-tests `rv64uf` / `rv64ud`,
riscv-arch-test's 316 F and D tests, and QEMU on 523 whole programs. The commit checker then
compares each FP instruction's result, NaN box and flags with the RTL's. A core says in `misa`
whether it has F and D; the FP tests are skipped if not (`FPU_ISS_ONLY=1` runs them on the ISS alone).
QEMU 8.2 differs in one rule: it leaves FS alone when an instruction that writes an x register
raises a flag.

**Predictor checkpoints.** A wrong recovery only costs cycles, so no program
result shows it. Two checks look at the state itself:
- a unit test against a cycle-accurate Python model of all tables and their training, with
  redirects from any in-flight instruction and phases where every checkpoint is in use. It runs
  with the real sizes and with tiny tables
- a monitor on the full core (`tests/common/bp_monitor.py`): every
  instruction in EX must carry its own group's checkpoint, and history, return stack
  and the tagged tables' lookup must be right after every fetch and redirect. It runs in
  `test_predictor_checkpoints`; `BP_CHECK=1` turns it on for every program.

**Memory pipe.** `random_memory` programs hammer a few lines that keep
evicting each other, with overlapping stores and loads of all sizes, atomics
and results that are overwritten before they arrive, on memories from
zero-wait to 30 cycles. `tests/common/mem_monitor.py` counts 25 corner cases
(partial forwarding on a miss, a beat taken off the bus, a miss waiting for
the write-back of its own line, ...) and a test fails if any stops occurring.

**Data prefetcher.** `tests/unit/tb_dpf.py` compares it with a model in every cycle. In the core, loads that walk in all directions
with stores, atomics and cache control between them must reach 7 corner cases, and the monitor checks its priorities (never the
last free MSHR, never before a waiting atomic). A test with a device makes sure that no dropped line comes back.

**Translation.** `tests/unit/tb_ptw.py`: 15,000 walks over page tables that change all the time, with full and one-page flushes, also in the
middle of a walk. A model knows which older versions of an entry the rules still allow. The random programs mix both kinds of SFENCE.VMA.
`tb_tlb.py`: the small TLB against a model, with pages of all sizes that overlap (a PTE changed without SFENCE.VMA): only one may match.

**Second-level cache.** A unit test (`tests/unit/tb_l2.py`) sends random reads and writes from a core's and a device's
port through it, whole lines, parts and byte strobes, to lines that compete for the same
sets, on the same unhelpful memory as everything else. A model knows every version of each doubleword: a read may
return the one that was confirmed before the read was sent, or a newer one, never an older one
than somebody has already seen. `tests/common/l2_monitor.py` counts 34 corner cases that must occur
and checks each decision. `L2_KB=4` runs every other test with a cache so small that it evicts all the time.

**The board's top.** `tests/unit/test_board.py`: random bursts from the ARM through the memory window (all types and sizes) beside a running
core, the control and virtio registers against a model, and the core stopped and restarted at random moments. AXI rules are checked on all
its ports. `test_host.py` and `test_vivado_scripts.py` run the ARM's program and the Vivado scripts as far as that goes without either.

**Out-of-order core.** `tests/common/ooo_monitor.py` is a shadow model of the
bookkeeping. It follows every dispatch, commit and squash, and checks each
cycle that the rename table is the architectural one plus the instructions
in flight, that each of the 64 physical registers is in exactly one place,
that queue and checkpoint counts match, and that every redirect restores the
right predictor state. A finished store must have its address and data, and a store that gets its address must
report exactly the younger loads that read its bytes too early. It also counts 116 corner cases that the tests must
reach. A hung program is stopped after 20000 cycles without a commit and the
core's state is printed (`ooo_debug.py`).

Core tests also compare against the ISS word for word at the end:
- the register and memory signature, including a checksum of a 16 KiB
  array the program touched
- the exact trap sequence (cause and PC)
- the number of instructions that reached WB

**Interrupt replay.** The RTL runs first and records every interrupt as
(cause, `xepc`, `minstret`). The ISS takes the same interrupt at that
instruction and checks it was really enabled, delegation included.

**Generated programs** are assembled with C enabled, so ordinary code is
mixed 16/32-bit. The trap handler finds the faulting instruction's length
from its low parcel. Random programs mix:
- ALU, B, M, CSR ops and every trap type
- near and far loads/stores (misses, evictions, write-backs)
- AMOs (hits and misses), LR/SC pairs that succeed and fail, and AMO
  address faults
- explicit 16-bit forms that use x8–x15
- branches, jumps, loops and FENCE.I
- RV64 `*W` ALU / M / B forms, LD/SD/LWU, `.D` atomics, RV64C forms,
  accesses and jumps above 4 GiB

**Paged programs** run their body in S or U mode under Sv39 with an
identity map (4 KiB pages or one 2 MiB page for RAM, gigapages for the
CLINT and test I/O) built by the M-mode prologue. An alias window maps RAM
once per PTE pattern: read-only, clean (D = 0), not accessed, execute-only,
invalid, W without R, misaligned superpage, non-leaf with A, reserved high
bits, flipped U bit (also executable), leaf beyond 4 GiB. Random paged
programs add loads/stores/atomics and jumps through every alias,
SFENCE.VMA and SUM/MXR flips to the mix; the directed ones check SUM/MXR,
MPRV, delegation to S (exceptions and a held-off then taken SSI), U-mode
reaching S pages already in the I-TLB, PTE edits around SFENCE.VMA, a
32-bit instruction whose second half is on a non-executable page, `satp`
writes and counter gating.

Use `N_RANDOM=500 N_RANDOM_IRQ=200 N_RANDOM_PAGED=200 MEM_MAXLAT=15 make core`
for a long run.

**Stress programs** (`tests/stress/`, Verilator only) go for work that was given up but is still
under way: page walks, misses and predictions of a wrong path, next to atomics, devices, CBOs, fences,
SFENCE.VMA, page faults, WFI and timer interrupts at random cycles, in S and U mode with more pages than the TLBs
hold. `python3 tests/stress/run.py --core ooo --minutes 8` runs thousands on a small C++ test bench
(about 50 times as fast as the cocotb one) and compares every commit with the ISS. `--l2`, `--rob`, `--cache` and
`--bp-small` choose the configuration; a failing program and its command stay in `build/stress/`.

**Invariants** (`tests/stress/checks.sv`), bound into the caches, TLBs, the load/store unit and the OOO core, stop
the simulation when two special accesses or page walks overlap, an answer comes that nobody asked for, or a request
or the whole core waits too long. They run in the stress programs and all core tests (`CHECKS=0`: without).

**Directed C tests:**
- halfword branch/jump targets and `pc+2` links
- 32-bit instructions straddling fetch blocks, including straddling
  predicted branches and jumps
- every reserved 16-bit encoding class
- self-modifying code: a 16-bit instruction rewritten, two 16-bit
  instructions merged into one 32-bit instruction, and a trained 16-bit jump
  rewritten into a 32-bit instruction (exercises the refetch path)

**Timing and cache tests** use fixed memory latency, warm caches and the
in-program counters (`mcycle`, `minstret`, mispredict/miss counters). They
are written for 32-bit code (`.option norvc`) except the RVC ones. They
check:
- **IPC as slopes:** independent ALU pairs IPC 2, dependent chain 1;
  load-use 3 cycles per pair; MUL throughput 1 per cycle and the dependent
  bubble for the configured `MUL_LATENCY`
- **branches:** a taken branch/jump on a cold BTB costs exactly 3 bubbles
- **DIV:** `1 + ceil(bits/2)` for seven operand cases
- **traps:** trap cost bound
- **predictor:** loop and call/return mispredict bounds; a loop whose end only a long history
  knows; 3000 jumps in the BTB at once, and five that share one set; return stack
  restored after wrong-path returns
- **RVC:** 16-bit and mixed 16/32-bit code at 2 per cycle; a straddling loop
  branch predicted as well as an aligned one
- **caches:** D$ capacity/conflicts/replacement, I$ warm, replacement and prefetch

**Compliance suites:**
- *riscv-tests* use the unmodified upstream `p` environment (tests run in
  U, `mi` in M, `si` in S), built for `rv64imac_zba_zbb_zbs`. The user
  suites also run in the `v` environment: upstream `vm.c` runs each test in
  U under Sv39, demand-paging it and setting A/D bits on the page faults
  this core raises. `tests/compliance/env_v.py` builds a patched copy that
  maps one extra megapage onto the SoC's MMIO TOHOST register (upstream
  keeps `tohost` in RAM), with libc header stubs for the bare-metal
  toolchain.
- *riscv-arch-test 2.7.4* streams its signature through SIGOUT, with a
  same-size `la x0` patch. Each test is compiled for the ISA its
  `RVTEST_ISA` names, as RISCOF does. The references depend on code layout,
  so only the `C` tests contain compressed code. The misaligned-target
  privilege tests now match their (C-enabled) references directly.

**Mutation check** (`make mutation`) injects 1125 bugs into a copy of `rtl/`
and confirms the suite catches each one. It remembers which test caught which
bug (`scripts/mutation_kills.json`) and tries that one first, so a repeat run
takes about 10 seconds per bug on two CPUs. At the end it runs the catching tests without any
bug: one that fails then has caught nothing. It stops when the disk is full; `--files` limits it to the bugs in
some files, `--shard I/N` splits it over several machines. New in v7:
- **predictor:** every table's index, tag, choice and training; what a redirect restores
- **fetch:** from devices, with and without translation
- **I$:** blocks used before they arrive, two refills in one set, an invalidation lost during a refill
- **memory pipe:** forwarding order and bytes, queue overflows, atomics
  passing stores, refill/victim races, late writes and the scoreboard
- **out-of-order core:** rename of dependent pairs, register leaks,
  checkpoint contents, every full condition, wakeup and cancel, wrong-path
  results, exceptions and interrupts, memory order, page walks, uncached
  accesses

From v6:
- **RV64:** `*W` results not sign-extended, SRAW/shift-amount width, `.uw`
  zero-extension, LWU/LW extension, `*W` divide operands and result, AMO
  `.W` lane and extension, C.ADDIW/C.SUBW, faults above 4 GiB (data and
  fetch)
- **Sv39:** superpage PPN composition, TLB flush, TLB level match, SUM, MXR,
  D, A, user access to supervisor pages, non-leaf A/D/U, misaligned
  superpage, reserved bits, W without R, leaf beyond 4 GiB, MPRV, canonical
  check, permission recheck on D-TLB and I-TLB hits, refetch after `satp`
  writes, interrupts during a walk
- **privilege:** SRET target mode, delegation, delegation from M, SIE,
  ECALL cause, TW, TSR, TVM, counter enables, reserved MPP

## Requirements

* Verilator **>= 5.036** (cocotb 2.x requirement) or Icarus Verilog >= 12
* Python >= 3.9: `pip install -r requirements.txt`
* RISC-V GCC (`riscv64-unknown-elf-gcc`, or set `RISCV_PREFIX=`) with
  Zba/Zbb/Zbs support (GCC 12+)
* git (for `scripts/fetch_suites.sh`)
* Optional, for `fpga/synth.py`: Yosys + nextpnr-ecp5, or `pip install
  yowasp-yosys yowasp-nextpnr-ecp5`

## Limitations / possible next steps

* Linux boots in simulation (`linux/README.md`), also with the board's disk and network (`docs/board.md`).
  Neither has run on the board itself. For speed: Sstc and hardware A/D updates (Svadu). No `cbo.zero` (Zicboz).
* Floating point: one operation at a time issues, divide and square root are iterative (two
  bits per cycle), and nothing is forwarded from inside the FP pipe.
* 0 PMP entries (OpenSBI works without them, but warns); no ASIDs; no
  debug triggers; no Zcb/Zbc/Zbkb.
* One page walk at a time.
* The in-order core has one memory port, one branch unit and one multiplier: two loads never issue together.
* Out-of-order core: CSR accesses serialise, one dirty line is written back at
  a time, and the issue queue and register file are written for
  clarity rather than FPGA speed. Next steps are in `docs/ooo.md`.
* The BTB holds two branches or jumps per 8 bytes of a block. Direct jumps are only predicted
  once they are in it; decode could redirect the others.
* FPGA numbers in `fpga/README.md` are still from v4 (RV32, no MMU). The FPGA
  top takes either core (`OOO` parameter).
