# Two cores: a design study

Nothing of this is built. *(m)* = measured in this project, *(e)* = estimate. **Recommendation:** two out-of-order cores; the
D$s stay write-back and become coherent (MESI) through a small **hub in front of the L2** that keeps a copy of their tags.
Built in steps that each pay off, or at least cost nothing, with one core.

## 1. Coherence

Today the D$ is write-back, `rv64_axi_merge` joins core and devices, and the L2 sits behind it, seen by nobody.
Every CBO, uncached access and atomic runs alone in the D$, after all its misses.

| | (a) hub or L2 probes the D$s | (b) D$s snoop each other's misses | (c) write-through D$s, invalidations |
|---|---|---|---|
| `rv64_dcache` | "may write" bit per line, probe port, reservation lost by probe | the same, and a third tag port for snoops | no dirty lines, no write-back queue; a merge buffer; atomics move to the L2 |
| `rv64_l2` | unchanged with tag copies; an *inclusive* L2 also needs presence bits and recalls | unchanged | must take small writes faster, and do atomics |
| `rv64_axi_*` | the hub replaces `merge`; request says "to write" and which way; probe and "refill done" wires | `merge` with 3 masters, snoop bus | `merge` with 3 masters, invalidation wires |
| One core gets slower by | 0 if the tag copies are read beside the L2; else 1 cycle per L2 hit = 1.0% *(m)* | 2 to 3 cycles per miss *(e)*, unless hidden | L2 busy 15% of the time with stores alone, 59% without merging (below) |
| Line dirty in the other D$ | about 15 to 20 cycles more than an L2 hit *(e)* | about 10 *(e)* | nothing: the L2 always has it |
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

What can hang or go wrong, and the rule for each:

| Case | Rule |
|---|---|
| Probe for a line that is in the write-back queue | the D$ answers "not here, it is on its way"; the hub waits for the write. **Writes are always accepted**, whatever else waits |
| Refill request overtakes the write-back of its victim (AR and AW are separate) | the request names its victim. The hub forgets a dirty one only when its write has arrived; until then others wait for it. Otherwise they read an old line from the L2 |
| Probe while the same line is being refilled | the hub handles one request per line at a time, until the D$ says "refill done". So a probe never meets a granted, half-arrived line, and a D$ with a request still *queued* answers at once |
| Both want the same line | the store, atomic or LR that waited gets its turn first: a probe is held for a few cycles, by a counter, never by a condition |
| Probe during a special access or FENCE.I | specials now wait for all misses. A probe must get in **before** they start and between their sets; only LOOK -> AMO -> write (3 cycles) holds it |
| LR/SC | LR takes the line exclusively. The reservation ends by probe, eviction or trap. Probes wait up to about 60 cycles after LR, and the line isn't replaced meanwhile, not even by wrong-path loads: else two loops can starve each other |
| Uncached access | goes past the D$s and probes nothing, as today; mixing both views stays software's problem |

## 2. What else changes

- **Load order (OOO).** RVWMO lets loads to different addresses swap, but not two loads of the same bytes if the younger saw an
  older value. Today only the core itself writes, so `rv64_ooo_lsu` compares stores only. New: an older load that
  finds a younger, finished load of the same bytes, whose line has left the D$ since (probe **or eviction**: after that no
  probe comes), reports it in `viol`; the existing replay does the rest. About 1,000 LUTs *(e)*. The in-order core has no such case.
- **FENCE** now only orders loads. A fence with "write before read" must also wait until the store queue (`rv64_dmem`: the store
  buffer) is empty. Stores already leave in order. An SMP kernel has many fences: measure the cost with one core first.
- **Atomics** run alone, oldest, after all stores: strong enough for `.aq` and `.rl` as they are. They need the line exclusively.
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

1. **Protocol model first,** before any RTL: hub, two D$s, two lines, queues of one or two, every order of events, in 300 lines of Python or C++.
   Finds the deadlocks and the lost write-back of the table while they are cheap.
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
| 1 | Protocol model; the rules above settled | 3 | nothing changes |
| 2 | `mhartid`, CLINT, PLIC, IDs for N harts; FENCE complete | 4 | merge early; measure the FENCE |
| 3 | Hub, D$ with probes; **devices coherent** | 14 | merge early: Ubuntu's disk and network then test every probe. Must cost at most 1% |
| 4 | I$ misses through the hub, FENCE.I without flush | 4 | merge early: faster |
| 5 | Checker with golden memory, invariants, litmus tests | 10 | the checker can run with one |
| 6 | Two in-order cores in simulation, stress, Linux SMP | 12 | `HARTS=1` stays the default |
| 7 | Load order in the OOO core, two OOO cores, Ubuntu | 14 | the new check never fires |
| 8 | Board: resets, device tree, Vivado | 6 | |

About 65 to 70 hours, half of it before a second core exists. The riskiest are 3 and 7. Steps 2 to 4 are worth having alone. In Vivado the
hub should stay off the slowest paths, as the L2 does; two cores on half the chip may cost some MHz in wiring. Neither is known.

## 5. To be decided by the user

1. **What for?** More work at once and real SMP Linux: yes. A single program faster: then a better single core is the way, not this.
2. **Two OOO** (recommended) or OOO + in-order (50,000 LUTs less, about 15% less throughput)?
3. **What may one core lose?** Proposal: at most 1% of the cycles and no MHz, else the step isn't merged.
4. **Coherent devices** (step 3) as the first goal? It changes the board's memory path and device tree.
5. **Before or after the first run on the board?** Recommended: after. Steps 1 and 2 don't have to wait.
6. **Two cores for good, or ready for four?** The hub allows four; 4 x OOO would not fit comfortably (about 90% of the LUTs), 2 + 2 would.
