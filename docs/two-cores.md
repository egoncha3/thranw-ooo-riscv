# Two cores: a design study

Built so far, in no SoC: a model of the protocol (`scripts/cohmodel/`, section 1), the hub (`rtl/rv64_hub.sv`, section 5), and CLINT, PLIC
and hart ID for two harts. D$ and out-of-order core can do their part, by parameter (section 6). *(m)* = measured in this project, *(e)* = estimate.
**The design:** two out-of-order cores; the D$s stay write-back and become coherent (MESI) through a small **hub in front of the L2**
that keeps a copy of their tags. Built in steps that each pay off, or at least cost nothing, with one core.

**Decided by the user:** two out-of-order cores, built for two and not for four. A single core may lose at most 1% of its cycles and no MHz. The second
core goes in after the first run on the real board (January); preparation may start earlier. **Still open:** coherent devices as the first goal (step 3).

## 1. Coherence

Today the D$ is write-back, `rv64_axi_merge` joins core and devices, and the L2 sits behind it, seen by nobody.
Every CBO, uncached access and atomic runs alone in the D$, after all its misses.

| | (a) hub or L2 probes the D$s | (b) D$s snoop each other's misses | (c) write-through D$s, invalidations |
|---|---|---|---|
| `rv64_dcache` | "may write" bit per line, probe port, reservation lost by probe | the same, and a third tag port for snoops | no dirty lines, no write-back queue; a merge buffer; atomics move to the L2 |
| `rv64_l2` | unchanged with tag copies; an *inclusive* L2 also needs presence bits and recalls | unchanged | must take small writes faster, and do atomics |
| `rv64_axi_*` | the hub replaces `merge`; request says "to write" and which way; probe and "refill done" wires | `merge` with 3 masters, snoop bus | `merge` with 3 masters, invalidation wires |
| One core gets slower by | 0 if the tag copies are read beside the L2; else 1 cycle per L2 hit = 1.0% *(m)* | 2 to 3 cycles per miss *(e)*, unless hidden | L2 busy 15% of the time with stores alone, 59% without merging (below) |
| Line dirty in the other D$ | about 20 to 25 cycles more than an L2 hit *(e)* | about 10 *(e)* | nothing: the L2 always has it |
| LUTs, all together *(e)* | 4,000 to 6,000 | 3,000 to 5,000 | 2,000 to 4,000 |
| Devices, more cores | a device is one more requester; four cores fit | the bus must carry devices too; two cores only | good |
| Can deadlock | yes: rules below | the same cases, without a central place that orders them | hardly |

**Why not (c),** the simplest: Ubuntu does 137 stores per 1,000 instructions, 35 lines with an 8-entry merge buffer *(m, in-order trace)*. A write
occupies the L2 for 4 cycles, so at IPC 1.07 that is 59% or 15% of its time per core, before any miss. Two cores
would need a new L2 as well. **Why not (b):** the snoop port lands in the D$ lookup, which is near the critical path.

**(a) in detail.** Not an inclusive L2: it would have to throw lines out of the D$s when it replaces its own. Instead
the hub (`rv64_hub`) holds a copy of both D$s' tags: 2 x 4 ways x 128 sets, about 22 bits each, in LUT-RAM. A copy may list too much
(a line dropped quietly), never too little. States: invalid, shared, exclusive/modified. A read gets "exclusive" if nobody else has the
line, so **one core alone never asks twice**. A store to a shared line is an ordinary miss into the same way.
A dirty line goes back through the write-back queue, and then the L2 answers; direct transfer can come later.

**The rules.** `python3 scripts/cohmodel/run.py` visits every state of a small machine (2 cores, 2 lines in one D$ set; loads, stores,
LR/SC, atomics, CBO.CLEAN, squashed loads; requests, write addresses, write data, confirmations, refills and probes in any order). It checks: one writer; every load
sees the latest value; the tag copies miss nothing; SC never succeeds wrongly; nothing waits for ever. Leaving out any rule below gives a fault.

| | Rule | Without it |
|---|---|---|
| **Data** | A miss is requested only after the *addresses* of all write-backs of the replaced line were accepted, also of one that a CBO has just cleaned | old value read |
| | The hub reads a line only when no accepted write to it is unfinished (the L2 does that now) | old value |
| | A D$ answers a probe only when no write-back of that line of its own is unconfirmed | old value |
| | A miss on a line in the own write-back queue waits for the confirmation (as now) | old value |
| | The hub works on one request per line until the D$ has the whole refill | D$ holds an unlisted line |
| | A request to write takes all other copies first; "exclusive" only if nobody else is listed; stores need "exclusive" | two writers |
| **Progress** | The hub accepts writes whatever else waits | deadlock |
| | A D$ answers a probe although its own request for that line waits, or an atomic or CBO waits for older misses | deadlock |
| | A CBO doesn't clean a line that a probe waits for: both need the write-back queue | waits for ever |
| | The hub serves the cores in turn, per line; a D$ serves its probes one after the other | waits for ever |
| | A line that arrives is used once before a probe or a miss takes it, **but only by the instruction that missed**: if that was squashed, nobody is waited for | two cores take it from each other; deadlock |
| | A probe that has found the write-back queue full gets the next place; no miss with a dirty victim goes before it | waits for ever (with one place) |
| | **A line that is written whole may be owned ahead of time, without its data.** Nobody waits for it: the D$ gives it up at once for a probe, or for a miss that wants its way | two writers; waits for ever |
| | In the store queue only the head counts as that instruction, even if a later store had asked for the line. **A line fetched ahead for a later store is never protected** | deadlock: core 0 holds X and wants Y, core 1 the other way round |
| **LR/SC** | Probe, replacement and fetching again to write end the reservation | SC succeeds wrongly |
| | Between LR and SC probes wait and the line isn't replaced, for a limited time | loops starve each other |
| | LR lets a waiting probe go first, unless the line has just arrived for it | LR after LR starves the other |

**What the model changed.** (1) The first plan had the hub remember dirty victims until their write arrives. Sending the request after the write *address* is simpler and enough, but
delays misses with a dirty victim. **Measured, it fits the budget** (below). (2) The bold part above, the CBO rules, "LR lets a probe go first" and "fetching again ends the
reservation" were missing: each was a fault that the model found. (3) LR needn't fetch the line exclusively, a failed SC does it for the next
try: a matter of speed. (4) A dirty line from the other D$ costs a confirmation more, about 20 to 25 cycles *(e)*.

**What "request after the victim's write address" costs one core** *(m, trial RTL, not in the repository; L2 512 KiB)*: 56% of all misses have a dirty victim, and their requests wait one cycle
on average.

| Cycles against main | OOO | In-order |
|---|---:|---:|
| Ubuntu's user part, `rv64_biu` as it is | +0.30% | +0.43% |
| ... write addresses sent ahead of the data | **+0.21%** | **+0.26%** |
| ... the same, memory twice as slow | +0.03% | |
| `triad`, `copy`, `update` (addresses ahead) | +3.5%, +3.6%, +1.6% | +0.1%, 0, +2.0% |

The other memory kernels change by less than 0.1%. Sending addresses ahead is worth little, so it can wait. Differences of 0.1% on Ubuntu may be chance (timer interrupts fall elsewhere). In the trial
the request leaves the cycle after the address was accepted; in the same cycle would cost nothing in most cases, but adds a path to the clock. Not looked at: the clock,
and the rare clean victim with an open write-back, which the trial doesn't hold back.

**Searched completely, no fault:** 3.0 million states (smallest machine), 5.9 (two write-backs), 18.3 (two memory instructions in core 0), 0.9 (2 ways, 3 lines, core 1 idle).
Only without the check for waiting for ever: 49.7 (2 words per line), 81.8 (3 lines). **Not completely:** 2 ways, 3 lines and both cores busy, 100 million states without a fault.
With a store queue in each core (2 ways): 0.3 million states with 2 lines, 42.3 with 3; with one write-back place and 3 lines 19.9 (that one showed a probe waiting for ever for a place, hence the rule).
With whole lines owned ahead: 0.6 with 2 lines, 71.6 with 3. The default run takes 20 seconds, `--full` 15 minutes.

**Not covered:** devices, uncached accesses, I$ misses, page-table walks, CBO.INVAL and FLUSH, fences, prefetchers, more than 2 ways or 2 misses at a time, more than one memory instruction
in the second core, the inside of the L2 and its memory side. Time is not modelled: the LR/SC window counts as "long enough", and every event that stays possible happens some time.
That the RTL does what the model does is for section 3. Uncached accesses go past the D$s and probe nothing, as today.

## 2. What else changes

- **Load order (OOO).** RVWMO lets loads to different addresses swap, but not two loads of the same bytes if the younger saw an
  older value. Today only the core itself writes, so `rv64_ooo_lsu` compares stores only. New: an older load that
  finds a younger, finished load of the same bytes, whose line has left the D$ since (probe **or eviction**: after that no
  probe comes; also if its value came from the store queue), reports it in `viol`; the existing replay does the rest. `scripts/cohmodel/loads.py` shows that each part is needed. About 1,000 LUTs *(e)*. The in-order core has no such case.
- **FENCE** now only orders loads. A fence with "write before read" must also wait until the store queue (`rv64_dmem`: the store
  buffer) is empty. Stores already leave in order. An SMP kernel has many fences: measure the cost with one core first.
- **Atomics** run alone and oldest: strong enough for `.aq`. With `.rl` after all stores; without it, out of order, they pass older stores to
  other doublewords, but none from before a FENCE. They need the line exclusively, and no longer wait for the D$'s misses.
- **Lines that four stores overwrite completely** aren't read (`docs/ooo.md`). With two cores the line must be owned first, without its
  data, and a probe must wait until the fourth store is written: until then the line holds old data of another one.
- **FENCE.I** writes the whole D$ back today. If I$ misses go through the hub and fetch dirty lines from the D$s, that isn't needed any more,
  and a remote FENCE.I (OpenSBI, by software interrupt) works without surprises. A gain for one core too.
- **Page-table walks** read through their own D$, so they see the other core's PTEs. TLBs stay private: SFENCE.VMA elsewhere is
  an interrupt through OpenSBI. The A and D bits stay with software.
- **Devices.** Behind the hub, virtio's accesses probe the D$s: `dma-coherent`, no cleaning, no uncached rings.
  Without that, every CBO would have to reach both D$s, because the dirty line may be in the other one. (CBOs must do so in any case, but would then be rare.)
- **Prefetchers** only ask for shared lines and never take one that the other core has written.
- **CLINT** with two `msip` and `mtimecmp`; **PLIC** with 4 contexts instead of 2; `mhartid` from a parameter (always 0 now); AXI IDs two bits wider at the L2.
- **Reset:** both cores start at the same address; OpenSBI picks one by an atomic and parks the other until Linux starts it (HSM).
  `rv64_axi_halt` must wait for both.
- **Software:** OpenSBI's generic platform reads it all from the device tree: a second `cpu` node, 4 interrupts each at CLINT and PLIC. Kernel:
  `CONFIG_SMP=y` (off today). WFI is a NOP: works, costs only power.

## 3. Verification, the hard part

The checker runs the ISS in lockstep, and with shared memory a load's value isn't determined by its own core any more. Proposal, in the order of use:

1. **Protocol model:** done, section 1. The RTL's rules get the same names, and its faults go back into the model first.
2. **Memory in the order in which it happens.** A store counts in the cycle in which the D$ writes it, a load in the cycle of its (last) lookup. The test bench
   keeps one golden memory, updated in that order, and checks each load against it. Each core's ISS then gets
   its loads' values from the log, and everything else stays in lockstep. The checker gets no weaker: the value is still checked, by the golden memory.
   A second pass checks what must not swap: same address, fences, atomics.
3. **Invariants** in `checks.sv`: one writer, or many readers; each D$ line is in the hub's copy; clean lines equal the L2; every probe answered within a limit.
4. **Litmus tests** for two harts (MP, SB, LB, S, R, 2+2W, CoRR and their variants with fences, dependencies, `.aq`/`.rl`, LR/SC), thousands of runs each with random delays.
   Forbidden results must never appear. Allowed ones should, or the test never got near.
5. **Stress programs:** `random_memory` for two harts on a few shared lines and sets; counters with AMO and LR/SC, locks, a producer and a consumer, one
   core patching the other's code, page tables changed under the other.
6. **Injected bugs** for every rule of section 1, and corner-case counters ("probe meets write-back"), as usual.
7. **Linux SMP,** then Ubuntu with `hackbench`, parallel `sort` and `make`, `locktorture`. The simulation runs at about half speed, 70 to 100 kHz *(e)*: a Linux
   start takes 15 minutes, the full Ubuntu boot (3.2 billion cycles) half a day.

## 4. Which cores, and in what steps

| | One OOO (now) | OOO + in-order | Two OOO |
|---|---:|---:|---:|
| LUTs, of 425,000 | 97,000 *(m)* = 23% | 150,000 *(e)* = 35% | 200,000 *(e)* = 47% |
| Highest possible gain in work per time | 1 | 1.73 | 2 |
| Two independent programs | 1 | 1.5 to 1.6 *(e)* | 1.7 to 1.85 *(e)* |
| Parallel `make`, `xz -T2` | 1 | 1.4 to 1.5 *(e)* | 1.6 to 1.8 *(e)* |
| Ubuntu booting, shell scripts | 1 | 1.1 to 1.3 *(e)* | 1.2 to 1.4 *(e)* |
| One program alone | 1 | 0.98 to 1 *(e)* | 0.98 to 1 *(e)* |

(1.73: Ubuntu's user part takes 41.8 million cycles out of order and 57.3 in order *(m)*, both with 256 KiB of L2.) The loss from the maximum is the shared L2, one
operation in 4 cycles, and the memory. **A second core makes no single program faster**; one that runs alone may lose up to 2% to the SMP kernel.

**Two OOO:** both sizes fit, Linux needs no help to choose a core, and only one kind of core must be right in the final machine. Both cores use the same D$, so an
in-order pair is still useful **as the first test vehicle**: no load-order problem, half the simulation time.

Work *(e)*: hours of one session including simulations. For comparison: data prefetching and address translation together took about 12.

| | Step | Hours | With one core |
|---|---|---:|---|
| 1 | Protocol model; the rules above settled: **done** | 3 | nothing changes |
| 2 | `mhartid`, CLINT, PLIC for N harts: **done** (parameters `HARTID`, `HARTS`). IDs at the L2: **done**. FENCE in the OOO core: **done** (`COH`). Left: in the in-order core | 4 | merge early; measure the FENCE |
| 3 | Hub and the cores' ports to it: **done**, by themselves. D$ with probes: **done**, by itself. Left: **devices coherent** | 14 | merge early: Ubuntu's disk and network then test every probe. Must cost at most 1% |
| 4 | I$ misses through the hub, FENCE.I without flush | 4 | merge early: faster |
| 5 | Checker with golden memory, invariants, litmus tests | 10 | the checker can run with one |
| 6 | Two in-order cores in simulation, stress, Linux SMP | 12 | `HARTS=1` stays the default |
| 7 | Load order in the OOO core: **done**, by itself. Left: two OOO cores, Ubuntu | 14 | the new check never fires |
| 8 | Board: resets, device tree, Vivado | 6 | |

About 65 to 70 hours, half of it before a second core exists. The riskiest are 3 and 7. Steps 2 to 4 are worth having alone. In Vivado the
hub should stay off the slowest paths, as the L2 does; two cores on half the chip may cost some MHz in wiring. Neither is known.

## 5. The hub

`rtl/rv64_hub.sv`, between the cores' memory ports and `rv64_l2`; its header explains it. What it does with a request depends on its kind: `PLAIN` (uncached), `CODE`
(I$: gets dirty lines from the D$s, the own one too, and isn't listed), `SHARE`, `WRITE`, and `OWN` (exclusive without data, for whole-line stores).

- **Speed:** a request goes on to the L2 in the cycle in which it comes, *unseen*. The tag copies are read a cycle later, from registers. If the request should have
  waited, the hub calls its read back (`arkill`), before the L2 can have begun with it, and sends it again when it may. So an L2 hit costs no cycle more, and only a conflict between the cores costs some:
  the probe is out 3 cycles after the request, the read goes to the L2 3 cycles after the answer.
- **Size** *(m, Yosys)*: 3,000 LUTs including 352 for the tag copies, 1,600 flip-flops.
- **Longest path** (estimate of `fpga/paths.py`, from the D$'s miss registers through `rv64_biu` and crossbar): **18.8 ns** with the L2 behind it, against 17.2 today with
  `rv64_axi_merge` in its place. The cores have 23 to 28. The first version looked at the tag copies before it passed a request on: 27.4 ns, as long as the cores' longest. Not in Vivado yet.
- **Tested** (`tests/unit/tb_hub.py`): two D$ models that follow the rules of section 1 with random delays, against a golden memory. Behind the hub a memory that does everything the
  L2's promises allow; or the real L2; or all of it with the cores' real memory ports. All 57 injected bugs are caught. 15 of the D$'s rules are switched off one by one, and the test notices each. Not
  `probe-before-cbo`: that takes a D$ that looks at probes less than every cycle. Nor the three rules of the store queue and the four of the load queue: these have only their models.
- **Things that the model didn't have:** a read must not leave in the very cycle in which a write to its line is confirmed, as the L2's promise starts after it. The way in which
  the hub lists a line twice (dropped quietly, fetched again into another way) does no harm. And the time after an LR must be **longer than a miss**, if other loads can come between LR and SC:
  else, with a slow memory, the loop never ends.
- **What the cores' side needs is done, too:** `rv64_biu` and the crossbar stay as they are. Both pass addresses and data in the same cycle, so kind and way can go beside them: `rv64_hub_port` makes them from
  the read ID and what the D$ says about each miss. `rexcl` belongs to the beat that the core sees. `rv64_l2` has IDs of `IDW` bits (4 as before; 5 for the hub) and the input `s_arkill` (0 without a hub). One core takes
  the same cycles as before in all 31 kernels, membench included, and in CoreMark, on both cores.
- **Left for the SoC:** `rv64_axi_halt` counts reads, and an `OWN` request never gets an answer there: it must count `ownvalid`.
- **CLINT and PLIC:** with one hart Yosys proves both equal to the ones before. **Reset:** the second hart needs no logic of its own. Both start together, and OpenSBI chooses.
  But cores and hub may only be reset *together*, once every core's `rv64_axi_halt` is idle: the hub would wait for ever for an answer from a D$ in reset.

## 6. The D$'s side

**Built:** everything in `rv64_dcache`, and load queue and FENCE in the out-of-order core (parameter `COH`, default 0). Tested with two D$s, and with one real core beside a second D$. **Missing:** the same FENCE in
`rv64_dmem` (in-order core); two whole cores.

**State.** One more bit per line, `excl`; `dirty` implies it. A refill sets it from the hub's `rexcl`. New per miss register: kind, `own` (no data comes), and which write-back it waits for.

**Ports.** `pb_valid / ready, line, take, id` in; `an_valid, id, kept` out; `lost_valid, line` to the load/store unit, a cycle later; `rd_kind`, `rd_ways` with each read request, `own_valid / id` back; `wr_aw`: the address of a write-back was accepted.

**What changes for each user of the cache**

| | Change |
|---|---|
| Load hit, load miss | none; the miss asks for `SHARE`. Its data is taken from the refill beats, so a waiting load has had its use before a probe can come |
| Store | hits only if `excl`. A shared line is a miss into the same way (`go_way` = the way that hits, valid bit cleared), kind `WRITE` |
| Refill for a later store (`pf`), stride prefetcher (`hp`) | `WRITE` and `SHARE` |
| Whole-line store (`st_full`) | `OWN` instead of a line that is valid at once: some 3 cycles more. Probes and replacement wait until all four are written |
| Atomic, LR | need `excl` in `S_LOOK`, else `WRITE`. SC also fails if the line isn't exclusive any more |
| CBO.FLUSH and INVAL; CLEAN | first get the line with `WRITE`, or `SHARE`: that empties the other D$. Then as today. No new operation in the hub |
| FENCE.I | only waits for the stores; no flush of the D$ |
| Uncached store | a probe may write a line back beside it: that waits until the store has left, and the first confirmation is the store's |
| Replacement | a request waits until the address of its victim's write-back is accepted (measured above). Cleaned lines: simply until no CBO's write-back has its address open |

**A probe,** one at a time in a register `pr`:
1. *Look.* It gets port 1 in every second cycle (`pb_turn`, known a cycle ahead), before `pf` and `hp`, whatever a store, atomic or CBO is doing. It never waits for `m_v` or a request of its own for the line.
2. *Act.* Dirty: into the write-back queue, when there is a place and no load uses the data read port. After 7 turns with a load in the way it takes the port (`ldq`), and the load looks up again, which the
   users can handle today. Then `valid` or `excl` and `dirty` are cleared. As no load looks up in that cycle, none replaces a line: one `lost` port is enough.
3. *Answer,* once no entry of the write-back queue has the line (the comparators `p1_wbh` exist).

**When a probe has to wait:** only for (a) the line that the store at the *head* of the queue, or an atomic, has just received: one register `keep`, set with the last beat, cleared by the store,
or after 16 cycles; (b) a whole line half written; (c) the line of an LR, for 127 cycles, and once per arrival: an LR that finds a probe waiting lets it go first. The line isn't replaced
either in these cases. **Not for lines that `pf` has fetched for later stores:** core 0 could hold X until its older store to Y is done, and core 1 the other way round, for ever.
Stores have committed and atomics can't be squashed, so nobody keeps a line for an instruction that is gone.

**No atomic or CBO starts beside a whole line that is half written** or asked for: (b) could then wait for (a) in the other core, and the other way round. Found while writing the test.

**Reservation:** ends with `take`, and with every miss that replaces or refetches its line, besides SC.

**Load queue (OOO).** The load table has address and bytes of every load in flight. New: a bit `lt_lost` per entry, set when the D$ reports the line in `lost` (probe, replacement, fetched again), also for loads that got
their value from the store queue. A load that has looked up, whether it hit or not, is compared in the next cycle with the younger entries that have the bit; those go into `viol`, as if a store had found them, and the existing
replay does the rest. Nothing younger commits before that. A load that waits for a refill is compared at its lookup, too: from then on the line is on its way, and younger loads get the same data.
- Loads whose line was taken are *not* run again for that alone: only if an older load of the same bytes reads later. Loads of other addresses may swap (RVWMO).
- Both comparisons use 11 and 9 address bits (16 KiB, 4 KiB), not 27 and 29: a load run again for nothing does no harm.
- The bit comes two cycles after the line has left. In the cycle in which a line leaves, no load reads the D$ (the one whose miss replaces it gets nothing either), and a refill takes longer than two cycles.

**FENCE:** one that orders writes before reads waits until the store queue is empty (`a_go_fn`; FENCE.TSO doesn't). To do in `rv64_dmem` for its store buffer.

**Loads and whole lines:** a load never waits for an `OWN` request, which brings no data: the four stores have committed, so they are older than any load in flight, and it gets all its bytes from the store queue.

**Tested with the real core** (`tests/core/test_coherent.py`, `tests/unit/hdl/rv64_coh_tb.sv`): the out-of-order core and a second D$ played by `tests/common/peer.py`, with hub and the real L2.
- *Lines taken:* the existing random memory programs run while the other D$ takes or shares the lines that they use just now, without changing a value. The commit checker compares every instruction as ever.
- *Shared words:* both write words in a few lines, each value once. The ISS takes the program's loads there from the RTL; afterwards they must fit the order in which the D$s took the writes: accesses to a word never go back,
  atomics and LR/SC have nothing in between, and behind a FENCE no load reads what was overwritten before something that the FENCE puts in front of it.
- `ooo_monitor.py` keeps lost lines by itself and checks in every cycle which loads are run again.
- **Found:** a deadlock in the D$. A load waited for a line that was protected because it was half written, and the store that would complete it waited for that load (so as not to write into a line about to be replaced).
- Not checked: that a load sees a write *soon* (only that nothing waits for ever), order between different words other than by FENCE (dependencies, `.aq`, `.rl`), programs that change page tables or code from the other side.

**With one core** (`COH = 0`): `excl` constant 1, no probe, no waiting for write addresses, whole lines valid at once. Yosys proves that the logic is the same as in c81a023, with `PF_FILL` 0 and 1
(all outputs and registers; at 2 sets, 2 ways, 2 miss registers, 2 write-backs, as the full size takes too long). Cycles against c81a023: identical in all kernels
of `make bench` (memory kernels included) on the out-of-order core, without L2 and with 512 KiB, and in CoreMark.

**Tested** (`tests/unit/tb_dcache2.py`): two real D$s with the bus unit, crossbar, hub port and hub, and a model that knows each value a doubleword ever had. It plays two load/store units: store queue with
refills for later stores and whole lines, loads, prefetches, all atomics (also past older stores), LR/SC loops, CBOs, uncached accesses, and I$ misses, in 17 mixtures. Behind the hub a memory with random order, or the
real L2 (two configurations). Checked besides the data: one writer or many readers, the hub knows each line, `lost` tells of each line that leaves, lines are protected only for who waits for them, nothing waits
longer than 4,000 cycles. All 63 injected bugs (`coh_*`) are caught. Not in it: store-to-load forwarding, sizes of loads, and the load/store units themselves.
- **Bugs found in the D$** (and one more with the real core, above): a probe's turn changed the line number of a load's write-back in the same cycle (data lost); a write-back beside an uncached store took that store's confirmation; an
  atomic that wasn't announced started beside a half-written line.
- An LR/SC loop with up to 30 cycles between the two always gets through. One with more than 127 may fail for ever while the other core keeps writing the line; the ISA allows that.

**Size and path** (`rv64_dcache` alone, 2 miss registers, `fpga/paths.py`): 19.6 ns with `COH = 1`, 17.0 to 18.0 without; 31,300 LUTs against 26,400 to 28,000 (two netlists with the same function: the mapper's noise), 2,560 flip-flops
against 1,880. So rather 3,000 to 5,000 LUTs than the 700 estimated. The longest path goes from `pb_turn` through the tags of port 1 and the miss logic. Not worked on yet; the cores' paths are at 23 to 28 ns.

**What one busy core loses beside an idle one** *(m)*: out of order, L2 512 KiB, against the same core alone.

| | Ubuntu's user part | `copy` | `triad` | `update` | the other 8 kernels of this test |
|---|---:|---:|---:|---:|---:|
| first version | +2.2% | +18.5% | -1.8% | +2.6% | 0 to -0.1% |
| **now: whole lines owned ahead** | **+0.36%** (34.56 -> 34.68 million cycles) | **+8.4%** | -3.9% | +2.6% | 0 to -0.1% |
| ... without waiting for the victim's write address (not safe, to measure) | -0.5% | | | | |
| ... FENCE doesn't wait for the stores (not safe) | +0.34% | | | | |
| ... FENCE.I flushes the D$ as before | +1.3% | | | | |

- **Whole lines owned ahead:** while the stores of one line are written, the D$ asks for the next one (`pf_full`, `ah`). The hub grants it once the other D$ has written its copy back, so the data is in the L2 and the line can be given up
  at any time without loss. Only when its first store is at the head the line enters the cache.
- Left over is the wait for the victim's write address, 0.9% on Ubuntu. To get it back: `rv64_biu` sends write addresses ahead of their data, or the hub notes dirty victims by itself (it knows their tags) and holds back requests for them.
- The kernels: `scripts/measure_ubuntu.sh` with `TOP=rv64_coh_tb`, and `CORE=ooo L2_KB=512 COH_IDLE=1` with `tests/bench`. **The plain numbers of `membench.c` mislead** (stride +12%): each kernel begins with a FENCE.I, so as not to pay for its
  predecessor's dirty lines, and with `COH = 1` FENCE.I doesn't flush any more. The table is with a flush there (trial RTL).

**Device writes:** a store to a device is finished, and commits, only with the device's answer. So all later stores become visible after it, with any FENCE or none (Linux unlocks with `fence orw,w`).

**Cheapest cuts for size and clock of the D$ with `COH = 1`** *(e)*, when Vivado has seen it: (1) `own`, `ah`, `keep`, LR and probe each have their own 27-bit line and comparators; `own` and `keep` are never needed at once, and could share;
(2) `p0_prot` and `p0_ah` stand in the victim's choice for loads: register them by set, a cycle ahead; (3) decide with set and way instead of whole lines where the line is known to be in the cache.

**Order of work from here:** (1) write addresses ahead, if 0.4% is too much; (2) FENCE in `rv64_dmem`; (3) two cores, litmus tests.
