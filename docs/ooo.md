# Out-of-order core (`rv64_ooo_core`): design

Same ISA, privilege modes, bus and debug ports as the in-order core
(`rv64_core`), and a drop-in replacement for it: `rv64_soc #(.OOO(1))`. The
fetch unit, predictor, decoder, ALUs, multiplier, divider, CSR file, TLBs,
page-table walker, D$ and bus unit are shared. This document covers the
first version, whose priority is correctness.

## Pipeline

```
 IF        DECODE      DISPATCH           ISSUE            EX                      COMMIT
 fetch --> decode  --> rename, ROB    --> select, PRF --> ALU0 + branch, MUL, DIV --> 3 per cycle,
 + BPU     (3 slots)   + queue entries    read            ALU1, ALU4                  in order
 16 bytes              (3 per cycle)      (4 per cycle)   AGU + D-TLB -> D$ -> align
```

| Structure | Size (parameter) | Notes |
|---|---|---|
| Reorder buffer | 32 (`ROB`, power of two) | 3 dispatched, 3 committed per cycle (`W`; 2 also works: `WIDTH=2`) |
| Physical registers | 64 + ROB (32 + ROB without F and D) | p0 is x0; as many free ones as ROB entries, so they never run out first |
| Issue queue | 16 (`IQ`) | unified; 4 issue ports plus store data |
| Rename checkpoints | 8 (`RCK`) | one per branch / jump in flight |
| Store queue | 16 (`SQ`) | holds stores from dispatch until the D$ has them |
| Load-miss queue | 8 (`LMQ`) | only loads that missed |
| D$ misses in flight | 4 (`MSHRS`) | |
| Predictor checkpoints | 32 (`BP_CKPTS`) | one per fetch group, released at commit |

**Latencies** (select to select of a dependent): ALU 1, MUL 2, load hit 2, FP 6,
mispredicted branch to the first correct instruction's select 5 + 1 (the redirect comes from a
register, a cycle after EX). What depends on CSRs, such as whether an FP instruction is legal, is
decided at dispatch: the instruction before it in the decode register may still change them. A multiplication issues a cycle after the load hit that it needs.

## Three instructions per cycle

- **Fetch** takes an aligned 16-byte block per cycle (`FB`; the in-order core 8). The I$ has two banks
  of doublewords per way; each half of the block has its own BTB entries, bimodal counters and TAGE banks,
  so two half blocks never compete for an entry. The parcel buffer holds 32 parcels.
- **Decode register:** what isn't dispatched moves up to slot 0, and fetch fills the rest.
- **Dispatch** takes the first one, two or three. An instruction goes only if all before it go. It stops at
  a second branch or jump (one checkpoint per cycle), before a system instruction (they are dispatched alone), and where
  registers, ROB, issue-queue or store-queue entries run out.
- **Per-instruction data** (PC, immediate, control, registers, ...) is in tables of four banks, by ROB number
  (`rv64_ooo_table`). Three consecutive entries are always in three different banks, so every bank needs just one
  write port and can be LUT RAM.
- **Commit** takes up to three, too. Alone go: whatever isn't an ordinary finished instruction (an
  exception, a system instruction, a load to be run again), and everything beside a wrongly predicted "jump".
- What brought how much, before it was built: "Why three wide" below.

## Rename

- Slot 1 may read or replace what slot 0 writes, slot 2 what either of them writes (the later one counts).
- `RAT` (speculative map) and `ARAT` (committed map), a register number for each of
  x0..x31 and f0..f31 (32..63).
- Free registers sit in a ring of ROB entries. Dispatch takes from `head`; commit
  writes the *replaced* register into the slot at `chead` and advances it. An
  entry between `chead` and `head` belongs to an instruction in flight, so
  moving `head` back is all it takes to give registers back.
- **Copies** (`mv`, `li 0`): the copy runs and has a register of its own, but later readers take the source's register
  and don't wait for the copy. A second map (`rd_q`) says which register readers take, `of_q` whose that is. When the source
  is written again, readers go back to the copy's own register, which nearly always has the value by then. So no register
  ever has two owners, and there is nothing to count: a source's register is freed when the instruction that replaces it
  commits, and everybody who reads it by way of the copy is older than that one.
  A reader decoded together with the copy gets the source's number from the decoder already (`x_rs1`, `x_rs2`; from instruction
  bits only, that stage is a long one). That is true for any two instructions with nothing between them that writes one of the two
  registers, whether they dispatch together or not. One case still waits: decoded in two bundles, dispatched in one group.
- **Branch recovery:** each control-flow instruction saves the maps (after its
  own rename) and `head`. A mispredict restores both in one cycle.
- **Flush at commit** (traps, interrupts): RAT <- ARAT, `head` <- `chead`.

## Issue

- Entries hold only tags and ready bits. Operands, PC, immediate and control
  live in payload arrays indexed by ROB number, read at issue.
- Port 0 takes the oldest ready branch / MUL / DIV, or else the third-oldest ready ALU op.
  Ports 1 and 4 take the oldest and the second-oldest one. The memory port takes the oldest memory
  instruction whose address operand is ready (see Memory), and port 3
  sends store data. All pairs of entries compare their ages at once: the oldest of a
  group is the one with no older one in it.
- **Stores are split:** address and data issue separately, each as soon as its
  register is ready.
- **Results stop in a write register** at the end of EX, one per write port of the register file, and go into its bank a
  cycle later. A dependent that was selected in the producer's EX cycle takes the value from there at the start of its own
  EX (`x0_o1` ..: a one-hot choice made at issue). So the end of an operation is one short way, not one to every operand in the
  core. Only the multiplier takes a fresh result directly: its operands go into the DSPs' registers at issue.
- **Load hits** wake dependents a cycle early: while a load is in the D$
  lookup its register counts as ready. If the lookup misses, the selection of
  that dependent is cancelled at the end of the same cycle and it stays in the
  queue. Nothing ever has to be replayed. The value comes from the load's
  align stage through a bypass in EX.
- **The select starts from registers.** Whether an entry's operands are ready (`rq`) is worked out as the wakeups
  arrive, a cycle ahead. Whether a memory instruction has nothing older in its way (`clr`) comes from the cycle before, too:
  that may let it go a cycle late, never too early, as what is older only gets less. A retry clears it.
- **A squash is known late, so little looks at it.** A free entry takes whatever dispatch offers, only its valid bit waits
  for whether that really goes. The store queue does the same with addresses (`sq_av`). A wakeup doesn't ask whether
  its instruction is being squashed: who waits for it is younger and is squashed, too, and nothing dispatches in the next cycle.
- **Every operand knows where it is** (`b1` .. `b3`): the register file's bank, and whether the value is only being
  worked out or still stands in the write register. The wakeup says so, or the register file's table at dispatch. So a read needs no lookup and no compare
  with the write ports. `checks.sv` compares every read with what that would have said.

## Floating point

- x and f registers share the physical registers, so renaming, wakeup, recovery and commit
  need nothing new: a compare that writes an x register, or FMV, is an ordinary result. The
  price is a bigger register file; a separate one for f registers would need fewer ports.
- Arithmetic issues through port 0. Only fused multiply-add has a third operand: one more
  source tag per queue entry and one more read port.
- The pipe (`rv64_fpu`) takes one operation per cycle and can't be stopped. A shift register
  follows what is in it (`fs_v`), so a squash just takes away the valid bit. Its results share the
  write port with MUL, integer divide and system instructions. The pipe comes first: a MUL
  isn't selected when its result would clash, and both dividers wait.
- Flags wait in the ROB and are ORed into `fflags` at commit, together with FS. CSR
  instructions run alone, so they see exactly the flags of what is before them, and `frm` and
  FS can't change under an instruction in flight: legality is decided at dispatch.
- A squashed divide or square root is dropped at once; the unit is free again.

## Memory

Memory instructions compute their address as soon as they can, in any order.
A load doesn't wait for older stores that don't have one yet: it assumes they
go somewhere else, and is run again if that was wrong.

- **AGU:** address, D-TLB, all memory exceptions. Stores put their address in
  their store-queue entry; they are done once the data is there too. It has two places, used in turn: one works, the
  other takes the next instruction. So the issue queue sees from a register whether there is room, and needn't
  wait for what the translation says.
- **Second AGU, for stores:** an ordinary store (aligned, cached, allowed, page in the D-TLB) only needs its address
  put into the store queue. It does that through a port of its own, beside a load. Any other goes back to the issue queue after
  a cycle and then through the first AGU (`ga`), so faults, walks and devices still start in one place. The port never waits,
  so it can't deadlock. Its TLB is a copy of the D-TLB with the same fills and flushes.
- **Lookup:** D$ and store queue together, byte by byte. Only older stores
  count (each load knows the queue position at its dispatch), and of those only
  the ones with an address. If one of them still lacks the data for a byte the
  load wants, the load has to wait. Entries are compared where they are: which are older than the load, and which of two is
  the younger, is known from the cycle before (`sq_old`, `sq_yng`). An entry that has just gone to the D$ may still answer, with the
  same data.
- **Aligned first, chosen then** (`rv64_ldfmt`): every source (D$ way, store-queue entry, refill beat) is aligned and extended
  while the tags are compared, so the align stage holds the finished result. Data that arrives late is aligned on its way into
  the load-miss queue.
- **A refill may start** only if no older store has the load's doubleword, or a cycle later if they didn't have all of it:
  how much they have is known too late for the D$.
- **Load table:** address and bytes of every load that has read, by ROB number.
  A store that got its address compares it with all younger loads in the next cycle, from registers (`vq_*`): the load that
  was in the lookup stage beside it is in the table by then. Only with that look the store is finished, so no load behind it
  can commit before. A match means the load read too early: a **violation**.
- **Repair:** the load is marked. When it is the oldest instruction, everything
  is squashed and fetch restarts at the load itself. By then all older stores
  have committed, so it can't go wrong twice.
- **Learning:** the load's PC sets a bit in a 256-entry table (`DPW`). From then
  on it waits until all older stores have an address. The table is cleared every
  32768 cycles, in case the program has moved on.
- **Atomics** pass no load and no load passes them: they write memory without a
  store-queue entry that a load could check. Committed stores they may pass (below).
- **Never in the way of something older.** The port and the lookup stage are
  shared, so a memory instruction may only sit there waiting for older ones
  (a page walk, its turn for a device access, a store's data) if it is itself
  the oldest that isn't done. Any other goes back to the issue queue, which
  keeps every memory instruction until it is through. Without this rule the
  machine deadlocks.
- **Page walks** start once every older store has committed, and read through
  the D$ port and the committed part of the store queue: a page-table entry
  written on a wrong path must never reach the TLB.
- **TLB misses that needn't walk:** any access may look into the walker's second-level TLB at once (`pt_look`), as that reads no
  memory. If the page is there, the access finds it in the D-TLB on its next try; if not, it waits for its turn to walk as
  above. A look never holds the port.
- **Prefetches** (`rv64_dpf`, README) learn from the loads in the lookup stage, wrong-path ones too: they cost
  a refill at worst.
- **Misses** wait in the load-miss queue and write back when their doubleword
  arrives, in any order. Later loads and everything else carry on.
- **Stores** go to the D$ after commit, in order, from a copy of the two entries at the head of the store queue, in registers.
- **Whole lines aren't read first.** If the four oldest stores have all committed and write one line completely, in ascending order
  and a doubleword each (copying or clearing a page), a miss doesn't fetch the line: it gets its way at once, valid
  and dirty, without an MSHR, and the stores hit. Until the last of them is written, two of its doublewords
  at a time may be old, but those are still in the store queue, and every load looks there. Which entries follow each other is found a cycle
  after their addresses (`sq_next`), and comes with the copy of the store at the head (`hs_line`). If the four are there but not all committed, the first waits for them, 7 cycles at
  most: something between them may itself be waiting for an empty store queue. For two cores: the line must be owned first (no data
  needed), and not given away before the fourth store.
- **`FENCE`** (before loads) sits in the issue queue like an atomic, so younger loads wait for it,
  and is done once it is the oldest instruction: then the older loads have their data.
- **Atomics, `cbo.*` and uncached accesses** execute when they are the oldest
  instruction and the committed stores have drained. They hold the memory port
  meanwhile. An atomic without `rl` needn't wait for the stores, except for those of its own doubleword (compared by the address
  within the page) and those from before the last `FENCE`; RVWMO allows that, also with a second core. Nor does it wait
  for refills. While it waits for its turn its line is asked for, once. Wrong-path device accesses can't happen. Fetch does run down wrong
  paths: it reads only RAM, anything else is an access fault.

## Commit, traps, serialising instructions

- Up to three finished instructions per cycle. Stores become visible to the D$.
- A memory exception is recorded with its ROB number and taken when the
  instruction is oldest. They arrive in any order; an older one replaces a
  younger one.
- Interrupts are taken between instructions, on the oldest one, in a cycle
  that commits nothing. Not while an atomic / uncached access or a serialising
  instruction is executing. They act a cycle after they are there (`time` is a cycle old, too), so nothing commits in the
  cycle after a CSR write that others run behind: what was allowed before it must not count any more.
- **Serialising ("system") instructions:** CSR accesses, ECALL, EBREAK, xRET,
  WFI, FENCE.I, SFENCE.VMA, illegal instructions and every fetch fault marker.
  There is one at a time, and it executes when it is the oldest instruction, with the in-order core's rules. So the CSR
  file and the privilege state never see speculation. Nothing is dispatched behind it until it has finished ...
- **... except behind a CSR instruction** (`sy_bg`), other than of `satp`, `menvcfg`, `senvcfg`, `fflags`, `frm` and `fcsr`.
  What follows is dispatched and executes, and only commits after it. Its operand is read as soon as it is there, through the read
  port of the store addresses, which pause for a cycle (`sa_hold`). Its result shares MUL's write port and waits for it.
  - A write to `mstatus` or `sstatus` can change what the younger ones were translated or decoded with: privilege, SUM, MXR, FS
    off or not. The cycle after such a write compares these with their values before (nothing commits in that cycle). If
    they differ, everything younger is squashed and fetched again, and the PC's bit in the wait table is set, so
    next time nothing goes behind it. Interrupts on and off, by far the most frequent, change none of these.
  - All other CSRs only matter to traps, interrupts and other CSR instructions, which come after it anyway.
- An I-TLB miss (in both levels) is such a marker: the walk runs when it is the oldest, then
  fetch restarts at that instruction.

## Recovery

| Event | Who is squashed | Rename | Fetch / predictor |
|---|---|---|---|
| Branch mispredict (EX) | younger than the branch | its checkpoint | target; predictor checkpoint + outcome |
| Trap, interrupt (oldest) | everything | ARAT | trap vector; predictor checkpoint of the oldest |
| Non-branch predicted taken (stale BTB entry) | everything after it, once it has committed | ARAT | next instruction; BTB entry dropped |
| Load that read too early (oldest) | everything, itself included | ARAT | the load again; predictor checkpoint of the load |
| System instruction that redirects (a CSR instruction: SUM, MXR, FS changed) | what is behind it | - | its target |

"Younger" is a comparison of ROB distances from the head. Squashed work that is
still under way must not write anything later:
- issue queue, EX latches, load pipeline and load-miss queue entries are
  invalidated; the refill itself continues
- a running divide completes and is dropped
- a page-table walk completes (its translation is still valid), but its fault
  is ignored

## Verification

- The same programs, reference ISS and **commit checker**: every committed
  instruction's PC, register value and memory write.
- **Shadow model** (`tests/common/ooo_monitor.py`) for what programs can't
  show. It follows dispatch, commit and squash, and checks every cycle that
  the rename table is the architectural one plus the instructions in flight,
  that each physical register is in exactly one place, that ROB, store-queue
  and checkpoint counts match, and that every redirect restores the right
  predictor state. `BP_CHECK=1` turns it on for any test.
- **Corner cases** are counted there and each must occur (mispredicts that
  squash a divide, a missed load, a page walk, an exception, ordering
  violations, every kind of retry, ...).
- **`random_order` programs:** loads, stores and atomics to a few overlapping
  doublewords, with addresses and data that arrive late from multiplies, divides
  or other loads.
- `tests/core/test_ooo.py`: timing, 14 kinds of wrong path behind a slow
  branch, a full load-miss queue, memory order (overlaps, dependents of a wrong
  value, faults out of order, atomics, devices, TLB misses).
- **Sweeps** (`test_core.py`, both cores) for one-cycle windows that random
  programs practically never hit: an interrupt in every cycle around a wrongly
  predicted jump or an atomic, a branch resolving in every cycle of a
  wrong-path page walk. Surviving mutants led to these.
- **Stress programs and invariants** (`tests/stress/`, README) for work that goes on after its
  instruction was squashed.
- Mutants for the new modules.
- `OOO_PROFILE=1` prints where dispatch slots go, by cause.

## Where the cycles go

Dispatch slots (three per cycle), from `OOO_PROFILE=1`, whole programs:

| | used | issue queue full | redirect | fetch | two branches | store queue full | ROB full |
|---|---:|---:|---:|---:|---:|---:|---:|
| C kernels, zero-wait memory | 65% | 21% | 6.5% | 6.0% | 1.5% | - | 0.1% |
| Branch kernels | 74% | 2.2% | 10% | 5.2% | 5.1% | - | 4.0% |
| Memory kernels, 30-cycle memory | 30% | 13% | 0.2% | 0.1% | 7.6% | 34% | 12% |

The issue queue is full because it holds dependence chains, not for lack of entries: by the model 24 entries and
`ROB=64` bring 0.2 to 2%. Before that, with two slots per cycle:

| | used | issue queue full | redirect | fetch | store queue full | ROB full |
|---|---:|---:|---:|---:|---:|---:|
| C kernels, zero-wait memory | 84% | 6.5% | 6.4% | 2% | 0.2% | - |
| Memory kernels, 30-cycle memory | 25% | 12% | 0.1% | 0.5% | 36% | 26% |

- Cached code nearly saturated the two dispatch slots, and queue sizes changed
  nothing. That is why the core is three wide now.
- On a slow memory several limits hide each other, each worth about one memory
  latency per cache line. Removing them in turn gave (cycles, `triad` / `copy`, with
  4 KiB caches and the kernels as they were then):

| | triad | copy |
|---|---:|---:|
| first version | 31658 | 24295 |
| + bigger ROB, queues, more MSHRs | no change | no change |
| store address split from data | 28414 | 21207 |
| + 32 predictor checkpoints instead of 16 (now the default) | 25846 | 21207 |
| + `ROB=64`, `SQ=16` (optional) | 24211 | 21116 |
| + refills of waiting committed stores started early (not kept) | 23354 | 20603 |

  What was left then was one dirty line written back at a time, about 40 cycles each
  with this memory's write latency. Now four can be on their way, and with that the early
  refills pay off and are in: `copy` 21068 -> 16265 cycles, `update` 19709 -> 14391, `scatter`
  90428 -> 26958, Ubuntu 59.8 -> 50.9 million. `triad` lost 4%: its loads and early
  store refills share the MSHRs.
- Loads ahead of unknown stores change nothing above: those kernels compute their
  addresses from counters, so they are always ready. It pays off where an address
  comes from memory: `histogram` 29379 -> 24855 cycles (-15%).

### Lost commit slots on Ubuntu

`scripts/profile/run.sh user|boot|coremark|bench` binds a counter into the core that charges every commit slot that stays empty to the
oldest instruction that didn't commit, or to what kept it from being there. Ubuntu's user part (45 million instructions from the
first program on; 87% of it is the kernel), L2 512 KiB, memory 30 cycles away, in % of the slots:

| | before | now |
|---|---:|---:|
| used | 38.1 | 42.3 |
| load: D$ hit latency / L2 / memory / page walk | 12.1 / 3.9 / 9.2 / 0.6 | 12.0 / 4.0 / 11.0 / 0.7 |
| I$ and I-TLB misses | 7.4 | 7.2 |
| store queue full | about 7 | 1.3 |
| atomics | 5.0 | 4.2 |
| store: address or data | 4.9 | 4.4 |
| branches: not executed yet / mispredicted | 5.0 / 1.3 | 5.0 / 0.8 |
| ALU operations | 3.4 | 3.4 |
| CSR instructions, and empty behind them | 1.9 | 1.4 |

What was done about it, one after the other, in million cycles:

| | Ubuntu, user part | |
|---|---:|---:|
| before | 39.33 | |
| younger instructions run behind CSR instructions | 38.56 | -2.0% |
| atomics pass stores and refills | 38.38 | -0.5% |
| lines that are overwritten completely aren't read | 35.78 | -6.8% |
| atomics start a cycle earlier, their line is asked for ahead | **35.48** | -0.9% |

Tried since and not kept: handing on an atomic's result a cycle earlier, when the D$ has read the old value. Atomics then lose
0.6% fewer slots, but the whole takes only 0.08% fewer cycles (35.50 -> 35.47 million): the instructions behind wait for something else.

The first 45 million instructions of the kernel starting: 27.08 -> 25.64 million (-5.3%). CoreMark and the C kernels: unchanged.
Cost, by the ECP5 estimate without placement, load/store unit alone: longest path 21.3 ns as before, 56 more flip-flops, no more LUTs. The
clock in Vivado hasn't been measured. Software note: a CSR read is no longer a barrier for what follows it (it never had to be one).

## Why three wide, and why just this

`scripts/widthmodel` is a trace-driven timing model of this core (`trace.sh` records the traces, `sweep.py` runs
many configurations). For the 2-wide core it was within 0.2% of the RTL's cycles on CoreMark and the C kernels, 1.3% on
the memory kernels, 2.8% on Linux starting. Its gains in instructions per cycle, against that core:

| | CoreMark | C kernels | branch kernels | Linux starting | Ubuntu, user mode |
|---|---:|---:|---:|---:|---:|
| 16-byte fetch, 3 dispatched and committed, third ALU | +24.0% | +9.8% | +21.5% | +17.6% | +8.9% |
| ... built (RTL, with the store queue of 16) | +23.2% | +9.9% | +21.1% | +20.2% | +12.2% |
| store queue of 16 alone | 0 | 0 | 0 | +4.1% | +3.1% |
| both | | | | +23.2% | +12.3% |
| + `ROB=64`, issue queue of 24 | +25.4% | +10.1% | +23.6% | +24.4% | +14.2% |
| both + a second load port | | | | | +17.5% |

"Linux starting" is the first 45 million instructions of the Ubuntu image, all of them the kernel's; "user mode"
the 45 million from the first program on. Both with a 256 KiB second-level cache and a memory 30 cycles away.

Not built: a second branch port (1%), fusion of instruction pairs (next table), ports chosen at dispatch (costs 2 to 4%; the fallback if picking the third-oldest ALU
op ever limits the clock).

Neighbouring instructions that run as one, on today's core (gain in instructions per cycle by the model: `fuse=`, `cheap=`, `sq2=`):

| | pairs per 1000 instructions, Ubuntu | Ubuntu, user part | CoreMark |
|---|---:|---:|---:|
| `lui`/`auipc` + `addi` | 8.4 | +0.3% | 0 |
| `slli` by 1..3 + `add` | 4.2 | +0.2% | 0 |
| `slli` + `srli` by 32, shift + `andi` | 6.7 | +0.3% | 0 |
| `andi` + `beqz`/`bnez` | 9.2 | +0.6% | +0.3% |
| all of these: hardware that exists does them in one go | 32.7 | **+1.2%** | **+0.3%** |
| any two ALU operations, the second overwriting the first (a longer ALU) | about 36 | +1.8% | 0 |
| two `ld` of one 16-byte block (two results per load) | 31.9 | +1.9% | +0.1% |
| two `sd` of one 16-byte block, in one 16-byte store-queue entry | 33.2 | +2.4% | +0.1% |
| ... in two entries | 33.2 | +0.2% | - |
| for comparison: a store queue of 24, no pairs | | +1.6% | - |

Too little for what it takes: two instructions per ROB entry (traps, commit trace, counters), and a commit checker that would
have to skip results that never exist. What stores gain is the room in the queue. (The model reads lines that are overwritten completely,
which the core doesn't do any more, so it overrates that.)

## The second memory port

The model again, on the core with second-level TLB and prefetchers (Ubuntu's user part, L2 256 KiB; it is 9% faster than the RTL
there, so only the differences count):

| | Ubuntu, user part | CoreMark |
|---|---:|---:|
| a load and a store address per cycle | +3.6% | +0.3% |
| two loads per cycle, two full read ports | +5.3% | +2.7% |
| two loads, D$ in two banks by address bit 3 | +5.1% | +3.2% |
| `ROB=48`, issue queue of 24 | +1.5% | +1.0% |
| ... and a store address / two loads, banked | +4.9% / +6.3% | +1.4% / +4.7% |

Built: load + store address. It has no second result to align, wake up and write back, which is where the slowest paths are.
In the RTL: Ubuntu's user part 42.93 -> **41.83** million cycles (+2.6%), CoreMark +0.3%, the small kernels unchanged.
Cost, by the ECP5 estimate without placement: load/store unit 42,232 -> 48,275 LUTs, longest path 20.7 -> 21.3 ns; issue queue
10,403 -> 10,770 LUTs, 15.4 -> 16.4 ns. In Vivado it cost no clock: 131.8 MHz against 129.9 without it (chance, more likely than a gain). In the whole board design, though, 119.7 against 126.8 MHz.

The first AGU now sees an ordinary store only when its page wasn't in the D-TLB on the first try and is there on the
second: a few dozen times in a random program with paging, never without. What happens on that path (loads that read too early, store
data in the same cycle, a load that stays in lookup) is hardly ever tested by accident any more. `test_ooo_first_port_*` do it on
purpose, and `ooo_monitor.py` counts it ("first port: ...").

Copies (`mv`, `li 0`), million cycles, L2 of 512 KiB, memory 30 cycles away:

| | before | every copy done by rename (upper bound) | **readers take the source** | only those outside the copy's group |
|---|---:|---:|---:|---:|
| CoreMark | 12.325 | 11.802 | **11.861** (-3.8%) | 12.189 |
| Ubuntu, user part | 35.71 | 35.64 (-0.2%) | 35.71 | - |
| C kernels | 0.3756 | 0.3753 | 0.3762 (+0.15%) | 0.3756 |

Ubuntu gains 0.6% from another small change of the same day: the first store of a whole line waits for the others from
its commit on, not from the moment it reaches the head of the queue (35.71 -> 35.50 with both;
the 35.71 in the table is from a prototype of the copies alone).
`rv64_ooo_rename` alone, for ECP5: 9,381 -> 12,741 LUT4, 588 -> 940 flip-flops, 50 -> 138 LUTRAM cells.

Measured in the RTL on top and not kept: 8 D$ misses in flight +0.3%, with a store queue of 32 as well +1.6% (the queue is on one
of Vivado's slowest paths). More than 4 misses would also need other read IDs: 4 to 7 are the devices' (`rv64_axi_merge`).

**Winter round** (L2 512 KiB, memory 30 cycles away; million cycles, in brackets against "base"; the ROB rows from the second on are on top of the larger I$, in brackets against that; *model*: `scripts/widthmodel`):

| | Ubuntu, user part | kernel start | CoreMark | |
|---|---:|---:|---:|---|
| base (copies, second set of cuts for the clock) | 35.53 | 25.75 | 11.86 | |
| store queue of 24 | 35.39 (-0.4%) | 25.56 (-0.7%) | 11.86 | no; C kernels 0.3%, memory kernels 0.7% slower |
| I$ of 32 KiB, 4 x 8 KiB (not here: in the history, bfbdfc2; 8 x 4 KiB is on its way from another branch) | **34.76 (-2.2%)** | **25.25 (-1.9%)** | the same | the model had said 4.8% |
| ... and the L2 prefetches 7 lines, not 4 | 34.90 | | | no |
| ... and the I$ prefetches 2 lines, not 1 | 34.96 | | | no |
| ROB of 64, without the larger I$ | 35.06 (-1.3%) | | | |
| ROB of 64, with it | 34.21 (-1.6%) | | | |
| ... and a store queue of 24 | 33.95 (-2.3%) | | | |
| **... and a store queue of 32: `ROB=64`** | **33.79 (-2.8%)** | | | not the default: the clock must show it first |
| **L2 of 1 MiB** | **34.12 (-4.0%)** | 25.57 (-0.7%) | | model for 2 MiB: 6.5% |
| **L2 of 2 MiB** | **33.02 (-7.0%)** | 25.56 (-0.7%) | | |
| L2 of 1 MiB, data in UltraRAM (`L2_URAM=1`: a hit a cycle later) | 34.66 (-2.4%) | | | the cycle costs 1.6% |
| **L2 of 2 MiB, data in UltraRAM** | **33.57 (-5.5%)** | 25.81 (+0.2%) | | the cycle costs 1.7%; blocks: `fpga/README.md` |
| L2 of 1 and 2 MiB, prefetching 7 lines | 34.20, 33.15 | | | no: 0.2 and 0.4% slower than with 4 |
| a second load per cycle, D$ in two banks | *1.5% faster* | | *3.2%* | D$ and LSU change |
| every load hit a cycle sooner | *1.1%* | | *2.2%* | no way at this clock; with base `sp`, `gp`, `tp` only: 0.2% |
| L2 hits two cycles sooner | *2.6%* | | 0 | |
| two branches per cycle; branches commit a cycle sooner | *0.2% each* | | 0 | |

The same on the merged version 7c77bbf, which has an I$ of 32 KiB (8 ways of 4 KiB):

| | Ubuntu, user part | kernel start | CoreMark |
|---|---:|---:|---:|
| L2 512 KiB, ROB 32 (default) | 34.59 | 25.18 | 11.861 |
| L2 1 MiB in block RAM | 33.21 (-4.0%) | | |
| L2 2 MiB in UltraRAM | 32.56 (-5.9%) | | |
| `ROB=64` (store queue 32) | 33.77 (-2.4%) | 24.76 (-1.7%) | 11.834 (-0.2%) |
| L2 2 MiB in UltraRAM and `ROB=64` | 31.81 (-8.0%) | | |

## Next steps, not in this version

1. A second load, with the D$ in two banks: about 1.5% more on Ubuntu, 3% on CoreMark by the model.
2. Redirect jumps that the BTB doesn't know before EX. In 45 million instructions of Ubuntu's programs these are
   48,000 direct jumps and calls, 18,000 returns and 12,000 backward branches, mostly new code (a BTB four times as big saves
   only 6% of all mispredicts). Direct jumps alone, from the decode register: about 0.3% of the cycles (an estimate). All of
   them: 0.7 to 1%, but then the return stack and the branch history have to be put right at decode too.
   Restoring the whole return stack after a mispredict, not only its top, was measured: 0.04%.
3. Copies that take no ALU at all (now they run, but nobody waits for them): another 0.5% on CoreMark. A register may
   then have two owners, so freeing needs a count.
4. Clock speed: next a stage between select and register read. `fpga/README.md` lists the
   longest paths.
