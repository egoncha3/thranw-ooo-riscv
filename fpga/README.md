# FPGA estimates

> **The v4 numbers further down are old.** v5 changed the blocks that dominate
> them: the register file is now an LVT of two LUT-RAM banks, the cache
> datapaths are word-wide, and the D$ hit check has its own stage. It also
> added A, C (parcel buffer + two RVC expanders) and Zba/Zbb/Zbs in both
> ALUs. v7 made the D$ non-blocking.

## Running it

```
python3 fpga/synth.py --check          # both cores accepted by Yosys? (seconds)
python3 fpga/synth.py                  # everything, one job per CPU at a time
python3 fpga/synth.py --core ooo --jobs xilinx -j 1
python3 fpga/synth.py --core ooo --rob 64
python3 fpga/synth.py --core inorder --l2 256   # with a second-level cache
```

It synthesises the SoC around either core (`rv64_fpga_top`, parameter `OOO`):
totals for Xilinx 7-series, the same split by module, and Lattice ECP5 with
place-and-route for a clock estimate. The six jobs are independent and run
side by side; results go to `fpga/build/report.md`.

## Target board

RFSoC 4x2: Zynq UltraScale+ ZU48DR, speed grade -2. About 425,000 LUTs, 4,272 DSPs, 38 Mb of BRAM,
4 GB of DDR4 on the programmable logic and as much on the ARM cores. `synth_xilinx` below counts
7-series LUTs, which are the same kind; the clocks are for a much slower chip (ECP5) and only good for
comparing versions.

**The real clock on this chip:** `vivado -mode batch -source fpga/vivado/timing.tcl -tclargs core=ooo`
synthesises, places and routes the core for it and writes the clock, the size and the slowest paths to
`fpga/vivado/build/`. No board needed. (Written without Vivado at hand: only its flow is tested, with
stand-ins for Vivado's commands.) The ZU48DR needs a Vivado Enterprise licence, which AMD's University
Program gives to academics on request. Without one the script takes a ZU7EV: the same kind of logic at the same
speed grade, and free. `top=board` takes everything of ours that goes onto the board instead. The bitstream for the board: `rfsoc4x2/`.

Results (Vivado 2025.1, ZU7EV, with F and D, `effort=fast`; full reports on the branch `vivado-results`):

| | Clock | Asked for | LUTs | FF | Slowest path |
|---|---:|---:|---:|---:|---|
| **In-order, second lane for loads, stores and branches** (commit 8319d7a) | **152.7 MHz** | 155 | 55,325 | 14,390 | multiplier: operand in M1 -> result register of M2, 19 levels |
| In-order before that (commit cda1c2b) | 151.6 MHz | 150 | 53,022 | 13,764 | store data in M1 -> result register of M2, 23 levels |
| an older version | 130.3 MHz | 125 | 46,991 | 11,693 | load leaving M2 -> `minstret` enable, 23 levels |
| the same | 107.9 MHz | 100 | 46,374 | 11,616 | load data -> alignment -> forwarding -> operand register; 80% of it wires |
| Out-of-order, three wide (commit c50cd8d) | 127.8 MHz | 130 | 90,441 | 19,907 | load data alignment -> issue queue valid bits, 24 levels |
| **Out-of-order, now: I$ of 32 KiB** (commit 2fae15d, the next line plus the I$) | **143.4 MHz** | 150 | 108,864 | 25,900 | load address in lookup -> bank of a queue entry's operand, 17 levels |
| Out-of-order, second set of cuts, register copies (commit 1c99e32) | 138.2 MHz | 150 | 100,855 | 24,753 | byte masks of the store queue -> load-miss queue data, 13 levels, 7.2 ns: mostly wires |
| Out-of-order, before the second set of cuts and the register copies (commit 75f5d7b) | **146.3 MHz** | 150 | 99,941 | 23,909 | ready bits of the issue queue -> ready bits, 16 levels |
| Out-of-order, cut for the clock (commit 7285c09) | 137.0 MHz | 150 | 101,626 | 23,615 | load data -> address -> ready bits of the issue queue, 28 levels |
| Out-of-order, three wide, second memory port (commit 19a19ac) | 131.8 MHz | 130 | 97,112 | 22,070 | issue queue valid bits -> address operand of the load/store unit, 16 levels |
| the same without the second port (commit 89e2430) | 129.9 MHz | 130 | 96,088 | 21,505 | load/store unit M2 data -> issue queue valid bits, 28 levels |
| Two wide, with two more registers (mispredict; decode / rename) and the TAGE predictor | **132.3 MHz** | 150 | 84,075 | 25,545 | load data -> alignment -> address operand of the next load, 18 levels |
| the same without the registers | 116.1 MHz | 130 | | | |
| Out-of-order, December 24th, morning | 111.2 MHz | 110 | 82,876 | 24,077 | load in lookup hits -> wakeup -> select -> register read -> AGU operand, 19 levels |
| before its two long paths were cut | 38.5 MHz | 60 | 82,216 | 23,987 | issue queue: oldest memory instruction -> LSU operand, 122 levels |

**The second lane** (in-order core: loads, stores, branches and jumps in lane 1, whole lines, 16 entries in the D-TLB) lost no clock in
Vivado (table above, 4% more LUTs). Behind the multiplier, which it didn't touch, come address in M1 -> `fs` and `minstret` of the CSRs (-0.045 ns at 155 MHz)
and fetch buffer -> operands of EX (-0.013 ns). Measured at commit 8319d7a; two small changes since (stores wait 15 cycles instead of 7 for the rest of
their line; refills for later stores beside another line's data, `PF_FILL`) are not in it: one flip-flop more, and a few gates in front of the register `pf_turn`.

What Yosys and `paths.py` had said before, whole SoC with F and D: 84,591 -> 89,245 LUT4 (+5.5%), 14,256 -> 14,899 flip-flops, longest path 29.0 -> 30.1 ns.
Builds with nearly the same logic were up to 2.5 ns apart on one path, so this said little about the clock. By endpoint:
- fetch queue -> decode -> may two issue -> fetch queue: 28.9 -> 29.4. It was 30.8 when the pairing rules used the decoder's outputs; now they
  look at the opcodes. If Vivado ever names this path, look there first.
- load data -> address -> D-TLB -> commit -> CSRs: 27.6 -> 30.1 (27.4 in the build before). The D-TLB of 16 entries is on it.
- load data -> forwarding -> operand registers: 29.0 -> 29.0.
What lane 1 lends out (branch unit, memory address) is chosen by a register, together with the late operand, so that nothing is added in front of them.

**Second-level cache** (`rv64_l2` alone, Yosys, 4 ways). Not in the table above, and not yet through Vivado: `-tclargs l2=256`
builds with it.

| | LUT | FF | 36 Kb block RAMs | of a ZU48DR's 1,080 |
|---|---:|---:|---:|---:|
| 128 KiB | 2,226 | 1,274 | 36.5 | 3% |
| 256 KiB | 2,228 | 1,276 | 70.5 | 7% |
| **512 KiB** | 1,923 | 1,278 | 136.5 | 13% |

Its longest path is 16.4 ns by the estimate of `paths.py` (tags -> hit -> may this miss start -> miss registers), where the in-order
core has 24 to 30: scaled by that core's real clock, 4 to 4.5 ns on the chip. In the whole in-order SoC with 256 KiB the 40 longest
paths are all in the core's fetch unit. If Vivado disagrees, the block RAMs' output registers are the next step: a hit would take a cycle more,
which costs 1.0 to 1.3% of the cycles in Ubuntu.

Vivado stops once the target is met, so there may be more in both. Next in the out-of-order core, all within
0.3 ns: FP divider state -> wakeup -> ready table, load lookup -> multiplier operands, parcel buffer ->
decode -> rename -> ready bits, load lookup -> D$ write enables.

## v7, first look

Whole SoC, Yosys 0.72. The clock is nextpnr-ecp5 0.6's after routing (`--router
router2`), seeds 2, 3 and 4.

| | In-order | In-order, F and D | Out-of-order | Out-of-order, F and D |
|---|---:|---:|---:|---:|
| Xilinx LUT | 36,045 | 43,058 | 68,500 | 83,100 |
| of a ZU48DR's 425,000 | 8% | 10% | 16% | 20% |
| LUT-RAM cells (4 LUTs each, mostly) | 2,109 | 2,185 | 2,833 | 3,430 |
| FF | 9,414 | 11,178 | 21,600 | 24,500 |
| DSP48E1 / BRAM | 16 / 16 | 28 / 16 | 16 / 16 | 28 / 16 |
| *with 4 KiB caches, no prefetch: LUT* | 27,166 | 34,347 | 63,100 | 76,300 |
| *LUT-RAM cells* | 823 | 899 | 1,547 | 2,144 |

The in-order columns are the whole SoC, flattened. The out-of-order ones are the sum of
`--jobs breakdown`, which counts each module once (a second ALU and a few small ones are missing:
about 4,000 LUTs more). Their 4 KiB row is older: 4,400 and 2,900 LUTs of it have gone since, with the
accidental multipliers (below).

The faster memory writes (write-back queue, early refills, 4 misses in flight, 8-entry store buffer)
came after this table: about 2,000 LUTs and 340 flip-flops more in the in-order core (38,007 and 9,752
without F and D). A store buffer of 16 entries would take 3,700 LUTs more and make the longest logic
path 4% longer (28.4 ns estimated instead of 27.3) for 4% fewer cycles, so it has 8.

Cache control, uncached pages, a `FENCE` that waits and the check that fetch stays in RAM: another 640
LUTs (38,644 and 9,780 flip-flops). The longest logic path is 5% longer by the same estimate (28.8 ns).
About half of that comes with the check in fetch; the estimate itself moves by 1 to 2% with
unrelated changes. `--jobs breakdown` of the out-of-order core now adds up to 74,700 LUTs.

**On the ECP5, the clock with 16 KiB caches is not known.** The in-order core no longer fits the ECP5-85F (125%
of its logic cells), and a version with 8 KiB caches fills 91% of it, which nextpnr could place but
not route. What can be said: the longest logic path before placement did not grow (27.8 ns
estimated, 28.0 before), so the caches are not on it. The version before, with 4 KiB caches, the new
predictor and without F and D, routed at 21.5 MHz (seed 2, 63,663 of 83,640 cells); before
the predictor it was 22.2 / 20.7 / 21.6 MHz. For the out-of-order core, see its longest paths below.

`rv64_fetch` used to be the third entry below. Its parcel buffer kept a PC and a
target for every 2-byte slot; now there is one of each per fetch group, in LUT-RAM:
16,441 -> 2,006 LUTs (in-order), with the same cycles. The in-order SoC was 43,070
LUTs before (80,564 ECP5 cells).

The clock went up in two steps (seeds 2 and 3 each time). From 11.4 / 10.8 to
19.5 / 19.6 MHz, for practically no cycles (benchmarks within 0.1%):
- packed arrays indexed with a variable no longer turn into multipliers (11 of the 12
  in the SoC were that, one in the middle of the critical path)
- exceptions are taken from a register, a cycle after they are found
- loads and stores have their own address adder instead of the whole ALU
- the parcel buffer has 16 entries, so fetch needn't know what ID takes this cycle
- the redirect no longer gates work that it throws away anyway

Then to 22.2 / 20.7 MHz with one more stage in the redirect. It costs a third bubble
per mispredict: 2% more cycles over the C kernels, 8% on qsort, nothing on the memory
kernels.
- a redirect found in EX is carried out from a register
- operands are forwarded at the end of ID instead of the start of EX
- a load or store that fails its address check is dropped and fetched again, instead of
  stalling EX and ID

What limits it now, all within a few percent of each other: fetch buffer -> align ->
RVC expand -> decode -> issue in ID; and, in M1, load address -> store buffer match
(`covered`) -> D$ miss -> `st_clash` -> D$ write enable. About 88% of each path is routing.

Little else has been tuned for an FPGA since v4, and it shows. Where the
out-of-order core's logic goes (LUTs, Xilinx, by module):

| Module | LUT | Why, and what would help |
|---|---:|---|
| `rv64_ooo_core` | 23,900 | mostly the per-instruction arrays (PC, immediate, target, control) with 2 write ports, which don't fit LUT-RAM. Two banks, odd and even ROB entries, would |
| `rv64_ooo_lsu` | 6,900 | store-to-load forwarding, load table. It was 9,400 with a multiplexer for the address of every store-queue entry by age; now each entry is compared where it stands |
| `rv64_ooo_iq` | 6,800 | age comparisons for four ports, now one for every pair of entries, used by all ports. It was 7,400 |
| `rv64_ooo_prf` | 7,100 + 1,320 LUT-RAM cells | 96 x 64, 10 read and 4 write ports: a bank per write port and a live-value table. It was 33,900 in flip-flops (64 x 64). Without F and D: 3,700 + 768 cells |
| `rv64_ooo_rename` | 5,600 | two maps of 64 registers, 8 checkpoints. 2,700 without F and D (it was 5,400 and 3,400) |
| `rv64_dcache` + its `rv64_plru` | 8,700 + 880 LUT-RAM cells, 2,000 | 16 KiB. 4 KiB took 4,600 in all. Block RAM would need another pipeline stage |
| `rv64_icache` + its `rv64_plru` | 2,700 + 816 LUT-RAM cells, 1,500 | 16 KiB, 4-way, 8 bytes per fetch. Three wide on UltraScale+, by itself: 5,350 LUT + 368 RAM64M8, 1,200 FF; with 32 KiB, 8-way: 9,740 + 736, 2,250 |
| `rv64_fpu`, `rv64_fdivsqrt` | 4,400 and 1,400 | |
| `rv64_alu` (each of 2) | 3,500 | |

The 115 accidental multipliers of the `rv64_ooo_*` files (an index into elements of 3, 5, 6, 7 or 29
bits) are gone, with the same cycles. Yosys had removed most of them itself; what they cost was the code
around them. The largest gain is in the issue queue's logic depth: 99 ns -> 44 ns for the module alone.

### The TAGE predictor and the 8192-entry BTB

Before and after, by the same means (without F and D):

| | Before | After |
|---|---:|---:|
| `rv64_bpu`: LUT, FF, LUT-RAM cells | 1,773 / 563 / 281 | 2,402 / 1,062 / 570 |
| In-order SoC (sum of `breakdown`): LUT, LUT-RAM cells | 37,179 / 2,164 | 37,806 / 2,453 |
| Out-of-order SoC, the same | 74,741 / 2,877 | 75,380 / 3,166 |
| Block RAM, ECP5 (18 kbit each) | 32 | 69 |
| Longest path, in-order core (`fpga/paths.py`, an estimate) | 28.2 ns | 29.0 ns |

Taken alone, the last row is 2.8% longer. But this path has no predictor logic on it: it goes from the parcel buffer
through decode and issue to the EX registers, and its source is the same in both. As a control, each version
was built again with only the size of a small predictor table changed. Before: 28.2, 28.2 (names scrambled), 28.7,
29.0 ns, 28.5 on average. After: 29.0, 28.8 (scrambled), 29.4, 27.4 ns, 28.7 on average. So the synthesis moves this
path by up to 7% for no reason, and a difference of 2% can't be seen this way. Vivado has to decide.

The first version had the tagged tables in block RAM. Its longest path was 2.4% longer than before: a block RAM's
output comes late (5 ns in this estimate) and the tag check, the choice of a table and the choice of a way follow.
In distributed RAM, read a cycle ahead into flip-flops, they are no longer on it. The BTB is
in block RAM; on the ZU48DR that should be quicker compared to a LUT than on the ECP5. Vivado
hasn't seen this version yet.

### The jump-target prefetcher and the second-level I-TLB

`rv64_fetch` alone (`synth.py --top rv64_fetch`, ECP5 cells, `IC_PF=2`), before and after:

| | Before | After |
|---|---:|---:|
| LUT / FF | 23,951 / 3,108 | 25,998 / 3,615 |
| LUT-RAM cells | 3,934 | 4,030 |
| Block RAM, 18 kbit | 37 | 39 |
| Longest path (estimate) | 20.6 ns | 20.8 ns |

The path starts in the BTB and has the same steps in both; nothing new is on
it. Two slightly different versions of the same logic had 24,653 LUTs and 20.1 ns, 25,201 and 20.6, so
that much is noise. Both additions work from registers. The only new input on a late path: a fault parcel waits
for the second level's answer. Vivado hasn't seen this version.

### Prefetchers, second-level TLBs and 512 KiB of L2: the whole SoC

Without F and D, Yosys for the ECP5, no routing; ns are estimates of `paths.py`:

| | In-order, L2 256 | In-order, L2 512 | Out-of-order, L2 256 | Out-of-order, L2 512 |
|---|---:|---:|---:|---:|
| LUT | 75,852 | 76,797 | 130,140 | 121,849 |
| FF | 13,697 | 13,700 | 25,560 | 25,563 |
| LUT-RAM cells | 6,983 | 6,983 | 8,695 | 8,695 |
| Block RAM, 18 kbit | 212 | 344 | 212 | 344 |
| Longest path | 27.8 ns | 29.1 ns | 23.4 ns | 27.9 ns |
| Longest path that ends in the L2 | 24.0 ns | 25.2 ns | 23.4 ns | 22.2 ns |

**The rows "LUT" and "Longest path" say little about the L2's size.** The core is the same logic in both builds, and it is
the core that got 8,000 LUTs smaller and 4.5 ns slower: flattened, a small change makes the synthesis choose differently everywhere. The paths
that end in the L2 don't grow consistently, so 512 KiB is the board's default. Vivado (ZU7EV,
`top=board`, commit 89e2430): 126.8 MHz, 97,866 LUTs, 141 block RAMs; none of the reported slowest paths touches the L2.
With the second memory port (commit cda1c2b): 119.7 MHz, 101,108 LUTs, although the core alone lost nothing (131.8 against 129.9 MHz).
The slowest paths are the core's own (issue queue and load data -> operands), not the L2's. One run each, 130 MHz asked for.

Of the new modules, out of order and counted alone: `rv64_ptw` with the second-level TLB 1,558 LUTs, 841 flip-flops, 64 LUT-RAM cells;
`rv64_dpf` 190 LUTs, 206 flip-flops.

### The out-of-order core's longest paths

A first look, without F and D. The design is too big for the ECP5-85F, so this is the logic depth
before placement: a LUT with an average wire counts 1 ns, a wide multiplexer 0.4, a LUT-RAM read 1.2.
Good for comparing, not for MHz. By the same method the in-order core has 26.6 ns.

**It was 50 ns.** Two paths were far longer than the rest, and needed no pipeline stage:

| | Path | ns | Cut |
|---|---|---:|---|
| 1 | queue entry's ROB number -> age -> oldest memory instruction, atomic and store without address, each found by 16 comparisons in a row (31 ns) -> who may go -> select -> register read -> AGU operand | 50 | decided by pairs now, like the select. No cycles. The module alone: 44 -> 18 ns |
| 2 | load data -> address -> D-TLB -> address of a device access or atomic -> bus unit -> crossbar -> CLINT -> read beat valid -> D$ hit on that beat -> load hit -> AGU free, wakeup | 45 | these accesses start a cycle after the address is known: taken from a register now. No cycles |

**With both cut: 28 ns**, close to the in-order core. Many paths are now
nearly equal (the in-order core: 24 ns in this run, which left out Yosys's `share` pass, see below):

| | Path | ns | Cut (costs are estimates) |
|---|---|---:|---|
| 3 | parcel buffer -> align, RVC expand (10) -> decode (16) -> rename map (22) -> ready table and six wakeup tags -> ready bit in the queue | 28 | a register between decode and rename. One more cycle per mispredict: about 2% on the C kernels, 8% on qsort, going by what the third bubble cost the in-order core |
| 4 | parcel buffer -> decode -> what the instruction needs (18) -> is there room: `fire` (21) -> buffer count, ROB flags, queue entry, rename map | 27 | the same register |
| 5 | queue entry -> ready -> oldest of its group (12) -> its tags (16) -> register read -> EX operand | 25 | a register-read stage: another cycle per mispredict, and a second set of bypasses |
| 6 | the same select -> destination tag -> wakeup (21) -> ready table | 27 | write the table a cycle later and compare with the tags of the last cycle too. No cycles |
| 7 | store-queue addresses -> match by age (11) -> all bytes covered (16) -> load leaves the lookup stage (20) -> AGU free -> memory port issues | 26 | a place to wait in front of the AGU, so that the issue needn't know what the lookup does in this cycle. Cycles only behind a load that waits |
| 8 | load data -> ALU, or branch compare -> mispredict -> redirect -> I$; result -> through the register file -> operand | 24 | redirect from a register (as in the in-order core: one bubble) |
| 9 | fetch PC -> I-TLB -> I$ tags -> hit -> next PC, predictor | 24 | shared with the in-order core |

After that (each checked against the state before it):

| Change | Cycles |
|---|---|
| ages, "waits for the load in lookup", "store has the load's address" kept in registers; wakeups reach the ready table a cycle later; legality of system instructions decided while they wait | the same |
| a mispredict acts from a register: 4 bubbles, was 3 | +2.1% C kernels (qsort 7.3%), +3.0% branch kernels, 0 memory kernels, CoreMark -1.3% |
| multiplications don't take load data from the align stage | the same (matmul +0.2% together with the mispredict) |
| a register between decode and rename: 5 bubbles per mispredict | +2.2% C kernels (qsort 6.8%), +2.9% branch kernels, 0 memory kernels, CoreMark -1.2% |
| D$: a store waits for a load miss that would evict its line even if the refill can't start yet; later stores' addresses from a register | in-order +0.1% on random memory programs, 0 on benchmarks |

In Vivado (ZU7EV, with F and D, 130 MHz asked for) the first line of this table brought 116.9 -> 120.0 MHz.
With the predictor of today (TAGE, big BTB) the two registers cost, first one / both: C kernels
+2.1% / +3.9% (qsort +6.5% / +13.2%), branch kernels +2.2% / +4.8%, memory kernels 0, CoreMark
-0.2% / -0.4%. The table's numbers are with the one before.

Estimated depth now: 23 ns, against 25 in the in-order core (same RTL, same method). What is left at
21 to 23 ns: load data -> address -> D-TLB -> AGU free or store queue; select -> register read;
fetch PC -> I-TLB -> I$ hit; load data -> ALU -> through the register file.

**From 131.8 towards 150 MHz.** Vivado's slowest 5000 paths of the three-wide core (commit 19a19ac) lay in 70 groups within 0.6 ns, so
these cuts only help together:

| Paths | Cut | Cycles |
|---|---|---|
| queue entry -> ready -> select -> register file -> operand | readiness, permission and the operand's bank from registers | the same |
| load data -> alignment -> bypass -> everything | aligned before the way is known | the same |
| store queue -> load data | compared in place, ages from the cycle before | the same |
| load data -> address -> D-TLB -> AGU free -> queue | two places in the AGU | the same |
| store queue -> D$ tags -> LRU, dirty bits | the next two stores in registers | the same |
| covered by stores? -> may a refill start -> D$ | decided a cycle later if there is such a store | the same |
| fetch PC -> I-TLB -> I$ tags -> parcel buffer | tags compared with the page of every I-TLB entry; the match only selects | the same |
| parcel buffer -> length -> second, third instruction -> expand -> decode | length bits stored, all places expanded first | the same |
| CLINT time -> CSR; interrupt or ROB empty -> squash | from registers | the same |
| multiplier; BTB | registers without reset for the DSPs; block RAM, not UltraRAM | the same |
| late load -> page-table walker | from a register | one per read of a walk |

Ubuntu's user part: 41.76 -> 41.98 million cycles (+0.5%); CoreMark and the kernels the same within 0.02%. Tried and dropped: only
the last page's translation in front of the I$ (a bubble per change of page) cost 4.6% there. For comparison, one more
cycle of load-use for all loads would cost 1.6% on Ubuntu and 7.5% on CoreMark; one more per mispredict 1.8% on the C kernels.

The longest path by Yosys for UltraScale+ (whole core with F and D; delays by a rough rule, only the ratio counts) fell from 13.9 to 11.1.
Logic: 86,400 -> 91,000 LUTs, 22,200 -> 23,400 flip-flops.

**Vivado (commit 7285c09, 150 MHz asked for): 137.0 MHz**, 101,626 LUTs, 23,615 flip-flops. Less than hoped for: 30 paths alone kept it below
142 MHz, load data -> address -> translation -> "a load starts next" -> ready bits. Cut since then:

| Paths | Cut | Cycles |
|---|---|---|
| "a load starts next" -> ready bits | that answer in a register, the ready bits kept for both cases (`lg`) | the same |
| AGU -> an atomic's data -> D$ data RAM | everything about a special access from registers (`sp_*`) | the same |
| class of a queue entry -> select | one-hot | the same |
| write beat -> device registers -> read answer -> D$ | a read waits for the whole write | not visible |

**Second set** (commit 1c99e32), against the rest of that report:

| Paths | Cut | Cycles |
|---|---|---|
| load data or result -> ALU -> register file's read ports -> all operands | results stop in the write register, EX takes them from there; the ALU as four groups that are ORed | the same |
| store queue, D$ ways, refill beat -> load data | one choice over all of them, byte by byte | the same |
| flush -> dispatch -> contents of queue entries | free entries take anything, only the valid bits wait | the same |
| flush -> issue -> wakeup -> ready bits | wakeups don't look at the squash | the same |
| flush -> dispatch -> slot after slot of the rename maps | all maps worked out, chosen at the end | the same |
| store's address -> all loads that have read | a cycle later, from registers | the same |
| address -> translation -> the D$ starts an atomic | it starts before that is known, and drops it | the same |
| write-back queue -> may a load miss start | it starts; its read waits for the write-back | the same |
| head of the parcel buffer -> second, third instruction | a register for each parcel's place; immediates made after the decode register | the same |
| fetch PC -> bimodal counters | block RAM | the same |

Ubuntu's user part (512 KiB L2): 35.50 million cycles, as with the register copies alone. Yosys' longest path: 11.03 -> 10.27 (the same rule as above). Logic 91,977 -> 94,162 LUTs, 23,686 -> 24,581 flip-flops, with the register
copies of rename (`docs/ooo.md`), which are worth 3.7% on CoreMark; without them it was 89,943 LUTs. At the top now: store
queue -> D$ tags -> dirty bits, LRU and MSHRs; flush -> store queue; the prediction loop. Below that a stage between select and
register read would come next, with a bubble per mispredict.

**Vivado (commit 1c99e32, 150 MHz asked for): 138.2 MHz**, 100,855 LUTs, 24,753 flip-flops: only 1.2 MHz more, although the longest path fell
from 28 to 13 levels of logic. It still takes 7.2 ns, so most of it is wires now, and about 3,000 paths of 9 to 15 levels are
nearly as long. Cutting more logic alone won't help much; what is left is fewer readers per register and shorter distances.

**With an I$ of 32 KiB (commit 2fae15d): 143.4 MHz**, 108,864 LUTs. The bigger cache can't make the core faster, so most of these 5 MHz are
luck in placement. It does show that the cache costs no clock that can be seen.

**The second set's gain is unproven.** The commit before it (75f5d7b), measured later with the same settings, got **146.3 MHz**: more than
1c99e32 (138.2) and 2fae15d (143.4), which both contain that set. Either single runs differ by 6% or more, or the set gained nothing or
even cost clock. For luck speaks that one path, store queue -> load-miss queue, has 13 levels in both versions and hardly changed, but
misses 150 MHz by 0.11 ns in the one and 0.57 ns in the other; and that 2fae15d is 1c99e32 plus 8,000 LUTs, and faster. What could
really have cost clock: the register copies (3,800 LUTs more in rename, a new path from their map to the ready bits) and the write
registers with 57 readers a bit, a new starting point of slow paths. `timing.tcl ... place=<directive>` is for finding out: several runs of each version.

**The whole board design of 1c99e32** (512 KiB L2, 140 MHz asked for): **127.0 MHz**, 105,530 LUTs, 27,018 flip-flops, 159 block RAMs (119.7 MHz at
commit cda1c2b). Of its 5,000 slowest paths 62 touch anything outside the core, and the L2 is small (2,000 LUTs). So the
11 MHz against the core alone come from the same paths, placed worse. That gap was 3 and 12 MHz in earlier versions.

**Third set, for the wires** (commit de69f9f, not through Vivado yet). Longest way from the one to the other by Yosys' path model:

| From, to | Change | Before | After |
|---|---|---:|---:|
| load address in lookup -> ready bits and banks of all queue entries (the board's top group) | "it hits", "it stays" and "a new load starts" end in one register each. The queue keeps its ready bits for every case, and "woken, if it hits" for what issues in expectation of the hit | 9.10 | 6.55 |
| address -> translation -> AGU -> queue entry leaves | counts a cycle later, from a register | 9.29, 65 registers | 8.48, 3 registers |
| decode register -> rename -> ready bits | looked up before this group's own results are | 9.33 | 9.20 |
| D$ tags -> pseudo-LRU bits | written a cycle later | 10.05 | 7.47 |
| flush -> dispatch -> write enables of the dispatch tables, ROB bits, load table, store queue | free places are written anyway | 9.9 to 10.1 | gone |
| store queue -> load-miss queue (top group of the core alone) | through a register, a cycle later | 5.5, 512 registers | 5.1, 64 registers |
| write registers of the register file: 57 readers a bit | a second set for EX, marked `keep`. Yosys makes one of the two again, so none of these figures contain it. If Vivado keeps it, the core has 320 flip-flops more than without | | |
| select -> multiplier's operands | nothing found yet | 8.60 | 8.96 |
| select -> ready bits: the queue's own loop | (one more choice in front) | 9.59 | 9.61 |

Longest path of all 10.32 -> 10.01 (flush -> dispatch -> queue entry valid). Cycles out of order: CoreMark +0.1%, the other kernels 0.0% to -0.03%.
LUTs 98,148 -> 99,799, flip-flops 25,621 -> 25,895. Tried and dropped: the multiplier waits for a fresh operand (CoreMark +1.4%); its
operands chosen behind their registers (the multiplication itself got longer, 8.4 -> 9.1).

**To find out what two suspects cost:** `COPIES=0` and `EX_WR=0` (`timing.tcl ... copies=0`, `ex_wr=0`). Yosys, whole core, 100,090 LUTs as it is:

| | LUTs | Longest path | Cycles |
|---|---:|---:|---|
| as it is | 100,090 | 9.95 | |
| `COPIES=0`: no register copies | 96,351 | 9.89 | CoreMark +3.9%, branchbench +0.4%, bench +0.1% |
| `EX_WR=0`: fresh results go straight into the operand registers | 98,923 | 10.30 | the same |

**Where area could be saved** (Vivado's reports of 75f5d7b and 2fae15d: 108,900 LUTs; "Yosys": the module by itself):

| What | LUTs | Cycles | Risk |
|---|---:|---|---|
| pseudo-LRU of the D$: 6,000 in Vivado, 1,900 in Yosys; the register in front (third set) should stop the duplicating | about 4,000, to be seen in the next report | none measured | done |
| register copies out (`COPIES=0`) | 3,800 | CoreMark +3.9% | none |
| a read port less in the register file: atomics read their data through the store-data port | 1,300 (Yosys) to 1,800, plus some 300 of operand registers' logic | atomics wait if a store sends its data just then | middle: issue rules of atomics |
| the third operand of FMA through another ALU's port | the same | FMA takes that ALU's slot | middle |

Nothing else of the back end comes near 2,000 LUTs without losing cycles: the register file's other ports, the queue (8,000) and the store queue's forwarding (7,500)
are as big as their width makes them.

Single runs of Vivado differ by several percent, so nothing above is proven until both versions have had a few runs (`place=`). A
floorplan (pblocks) only after that: queue, register file and load/store unit are 60% of the core and belong together anyway, so a fixed
region can just as well make it slower.

**Three instructions per cycle.** Whole core with F and D, Yosys for the ECP5 without placement. Both versions with ABC9's quick
script (`scratchpad -copy abc9.script.default.fast abc9.script` in front of `synth_ecp5`; the usual one didn't finish the wide
core in two hours), so the paths are longer than in the other tables and only good for this comparison:

| | Two wide | Three wide | |
|---|---:|---:|---:|
| LUT4 | 147,968 | 171,868 | +16% |
| Flip-flops | 25,513 | 20,149 | -21%: per-instruction tables are LUT RAM now (`rv64_ooo_table`) |
| LUT-RAM cells | 9,670 | 13,516 | +40% |
| Block RAMs | 69 | 75 | |
| Longest path | 34.6 ns | 35.4 ns | +2% |

Units alone, usual script, longest path: issue queue 14.8 -> 16.4 ns, fetch 20.6 -> 20.2, rename 7.2 -> 8.0, memory pipe 21.5 -> 21.3,
register file (13 read, 5 write ports) 3.0 -> 4.0 and 18,000 -> 30,000 LUTs. This says nothing about wires, of which a
wider core has more. **Not through Vivado yet:** the gain counts on losing less than about 10% of the clock (user programs).

**In-order core, longest paths (25 ns; not changed yet).** Seven are within 1 ns, so a faster clock
needs most of these cuts together (gains are estimates):

| Path | ns | Cut |
|---|---:|---|
| parcel buffer -> align, expand (11) -> decode, pairing (21) -> pop -> buffer count | 24.8 | a register behind the expander: one bubble per mispredict, path -> about 15 |
| load data -> address -> D-TLB -> exception code | 24.3 | choose the code a cycle later, from registered causes: no cycles, -3 |
| store buffer -> address of a later store -> D$ victim, bank | 24.2 | done above (address from a register) |
| load data -> ALU -> forwarded to ID | 24.1 | no forwarding from the align stage to an ALU: 1 cycle more after a load |
| load data -> first step of a divide | 24.1 | register the operands: 1 cycle per divide |
| fetch PC -> I-TLB -> I$ hit -> predictor | 24.0 | translate a cycle ahead, or predictor state a cycle later |
| CSR legality -> redirect, instruction counter | 24.0 | decide it a cycle ahead, as out of order: 1 cycle per CSR instruction |

Yosys's `share` pass lets unrelated logic use one shifter when it can prove that both never need it at
once. The in-order core has 23.8 instead of 26.6 ns without it. `synth_ecp5` has no option to leave it out.

**The front end, for the board's clock** (127.0 MHz with everything on the board; `rv64_fetch` starts or ends many of its slowest paths).
Cycles are the same to the last one: both cores on bench, branchbench, membench and CoreMark, Ubuntu's user part out of order (34.52 million).

| Path | Change |
|---|---|
| head of the parcel buffer -> decode register | read by row, then by column, from registers: a position bit had 535 readers, now about 60; decoded at all five places, both lengths, before the lengths choose |
| dispatch -> how many parcels go -> next head | every next head is ready, chosen last |
| fetch PC -> I$ -> length bits of the parcels | worked out beside the choice of the way, not behind it |
| fetch PC -> return-address stack, checkpoints | the stack is written a cycle later, from registers; a free checkpoint may be written any time |
| fetch PC -> the I$'s data RAMs | a copy of the index for each way |

Estimates (Yosys, which doesn't see wires), before -> after: whole core, buffer -> decode register 20.6 -> 19.6 ns; `rv64_fetch` alone, longest from a register 19.0 -> 18.8,
next head 13.4 -> 15.8 (longer, but far from the longest). The whole core's longest path, in the back end, went 21.2 -> 23.2 without a change there: taken as noise. LUT4s 182,854 -> 177,364.
The pseudo-LRU bits are now written as whole vectors, each update decoded once: in Vivado the D$'s took 15 LUTs a bit, the I$'s 4.
Yosys sees no gain from that (1,957 -> 2,178 LUTs). Nothing of this has been through Vivado yet.

## v4 numbers

These were made with open-source tools:
- Yosys 0.72 `synth_xilinx` / `synth_ecp5`
- nextpnr-ecp5 0.11 place-and-route on an LFE5U-85F, speed grade 6

Notes on the flow:
- Yosys's parser doesn't accept `import pkg::*;` in a module header, so the
  script synthesizes a copy of `rtl/` with that import moved to file scope.
- The BIU and D$ state registers carry `(* fsm_encoding = "none" *)`:
  Yosys 0.72 asserts inside its FSM re-encoding pass on this design.

`fpga/rv64_fpga_top.sv` is a complete synthesizable SoC:
- core (I$ + D$, AXI4) → 1→3 interconnect
- 64 KiB block RAM (`rv64_axi_bram.sv`, registered read, INCR bursts)
- CLINT
- an LED register at the TOHOST address
- reset and IRQ synchronizers

With the caches, main memory now sits in ordinary block RAM behind AXI.
This replaces the combinational-read memory v3 needed. In simulation the
top runs riscv-tests from BRAM correctly (`INIT_HEX`), lighting LED = 1 on
pass.

## Resources (post-synthesis)

| | Xilinx 7-series (Artix-7) | Lattice ECP5 |
|---|---|---|
| **Full SoC** | **15,724 LUT, 4,825 FF, 646 LUTRAM, 8 DSP48E1, 16 RAMB36** | **26,336 LUT4, 4,905 FF, 1,992 DPR16X4, 8 MULT18X18D, 32 DP16KD** |
| Core only | 14,524 LUT, 4,677 FF, 646 LUTRAM, 4 DSP48E1 | — |
| Core, predictor disabled | 13,774 LUT, 4,565 FF | — |
| v3 for comparison (single issue, no caches) | 3,759 LUT, 1,444 FF | 6,508 LUT4 |

Where the core's logic goes (Xilinx, hierarchical synthesis):

| Block | LUT | FF | LUTRAM |
|---|---:|---:|---:|
| D-cache (128-bit line muxes, store merge, flush port) | 3,400 | 870 | 400 |
| Register file, 4 read / 2 write (flip-flops: 2 write ports defeat LUT-RAM) | 3,209 | 992 | 0 |
| I-cache (2-instruction line select) | 1,431 | 415 | 200 |
| CSR file (64-bit counters × 6) | 1,112 | 488 | 0 |
| Fetch queue | 1,031 | 457 | 0 |
| Predictor (2 lookup slots, 2 return stacks) | 830 | 322 | 46 |
| Mul/div | 689 | 138 | 0 |
| 2 ALUs, 4 forwarding muxes, decoders, BIU, rest | ~2,800 | ~1,000 | 0 |

### What fits

| Device | Capacity | Usage | Verdict |
|---|---|---|---|
| Artix-7 35T (Arty A7-35, Basys 3) | 20.8k LUT, 50 BRAM36 | ~76% LUT | fits, little room |
| Artix-7 100T (Arty A7-100, Nexys A7) | 63.4k LUT | ~25% | comfortable |
| ECP5-25F (ULX3S-25, OrangeCrab) | 24k LUT4 | > 100% | does not fit |
| ECP5-45F | 44k LUT4 | ~90% (with LUT-RAM) | very tight |
| ECP5-85F (ULX3S-85) | 84k LUT4 | 48% of slices | comfortable |
| Gowin GW1NR-9 / GW2A-18 | 8.6k / 20.7k LUT4 | > 100% | does not fit |

## Timing (ECP5-85F, routed)

| Version | Fmax |
|---|---|
| v3 single issue, no caches | 35–38 MHz |
| **v4 dual issue + caches** | **27 MHz** |

Routing is ~90% of the critical path (40 of 45 ns). The path runs from the
multiplier and the D$ tag compare through the global stall network into
fetch and the predictor: the "D$ hit?" decision gates EX, ID and fetch in
the same cycle.

Artix-7 is typically ~1.5–2× faster than ECP5 for this kind of logic, so
expect roughly 40–55 MHz there. Confirm in Vivado; no open-source router
exists for 7-series.

At 27 MHz × IPC ~1.3 the core does about the same work per second as v3 at
35 MHz × IPC ~1.0, but now with real memory behind caches. Fmax is the next
thing to fix.

## Improving size and speed (suggested next steps)

1. **Register the D$ hit/stall** (a 2-cycle MEM stage): cuts the
   cache → stall → fetch path. The load-use penalty becomes 2. This is the
   largest Fmax win.
2. **Pipeline the multiplier** over 2 cycles (or register DSP outputs).
3. **Register file:** banked or "live value table" register file, so the 2
   write ports can use LUT-RAM. Saves ~2.5k LUTs.
4. **Caches:** store data as four 32-bit word RAMs per way instead of
   128-bit lines. Removes the wide line muxes and store merge, saving
   ~2–3k LUTs.
5. **Register the predictor update** by one cycle.
6. Trim CSR counters (e.g. 40-bit `mhpm*`), if you don't need full 64-bit.

Expected after 1–4: ~9–10k LUTs and ~45–55 MHz on ECP5, ~80–100 MHz on
Artix-7.

## Board bring-up

Step by step in [`rfsoc4x2/README.md`](rfsoc4x2/README.md).
