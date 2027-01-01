# Testing two cores: what is ready

Everything around a second core that isn't RTL. No two-core RTL has run any of it yet: it was tried on two harts in software, in QEMU, and where one
hart is enough, on our in-order core. The design of the two cores themselves: `docs/two-cores.md`.

| | What | Where |
|---|---|---|
| 1 | The memory model RVWMO, in two independent versions | `tests/smp/rvwmo.py` |
| 2 | Litmus tests: bare-metal programs for two harts | `tests/smp/litmus.py`, `litmus_tests.py`, `harness.S` |
| 3 | Commit check for harts that share memory | `tests/smp/smp_check.py` |
| 4 | Two harts with a weak memory in software, to try 2 and 3 on | `tests/smp/model2.py` |
| | Random programs for two harts that fight for a few lines, for 3 | `tests/smp/stress2.py` |
| 5 | Linux for two processors, with a stress program | `HARTS=2 linux/build.sh`, `linux/smptest.c`, `linux/qemu_smp.py` |

`python3 -m pytest tests/smp` runs 1 to 4 (about 5 minutes on 2 processes).

## 1. The model

`allowed(test)` builds the global memory order of a small program in every way that the 13 rules of preserved program order leave open, byte by byte,
so mixed sizes need nothing special. `HartView` applies the same rules to an execution of any length whose stores are known in their order (3). Checked:
- 74 small tests with the verdict worked out by hand from the manual (`known()`), among them one for nearly every rule: SB+rfi, PPOCA, PPOAA, RSW, LB+addr-po ...
- **Devices:** 14 tests (`--set device`) with a device register, CLINT's `mtimecmp` of hart 0, beside memory: what a fence with I or O promises. `DEVlock+orw.w+w.o` is the case that Linux's locks rely on
  (`linux/kernel-smp.patch`): a device write under a lock comes before that of the lock's next owner, **so a device write must have arrived before a store behind `fence o,w` becomes visible**.
  Without the O the model allows the wrong order; the test bench must then not fail. Dependencies and .aq/.rl are taken not to order devices, which may be too mild. QEMU shows no relaxed outcome here.
- Both versions give the same outcomes for 2,000 random programs (three memory instructions per hart) and a third of the classic ones.
- Each rule left out in turn: the known tests notice 14 of 15. The other, LR before SC (rule 8), follows from rule 1, as both go to the same bytes.

No outside tool (herd, the manual's own models) was available for a comparison.

## 2. Litmus tests

```
python3 tests/smp/litmus.py --on model                                  # two harts in software, commits checked too
python3 tests/smp/litmus.py --on qemu --iterations 5000
python3 tests/smp/litmus.py --on "build/two/Vrv64_soc +max=1000000000"  # an RTL simulation
```

- **Tests:** six shapes (MP, SB, LB, S, R, 2+2W) with every pair of 15 ways to order two instructions (none, 8 fences, address, data, control, `.aq`, `.rl`, atomics): 1,524.
  Then those with a known verdict (coherence, forwarding, LR/SC, mixed sizes), and as many random ones as wanted (up to 4 memory instructions per hart).
- **Each run** puts the locations somewhere else: anywhere, in one line, in neighbours, in lines of one D$ set. One hart, now this and now that, clears them; each has
  perhaps read some before; then a barrier, a random delay, the test. The program counts the outcomes and puts them out as words.
- **Judged:** an outcome that the model forbids is a failure. *Relaxed* outcomes (allowed, but impossible if whole instructions took turns) are counted, and `--must` fails without any.

| | Tests | Runs | Forbidden | Tests that showed a relaxed outcome, of those that can |
|---|---:|---:|---:|---|
| Software model | 1,889 | 47,000 | 0 | 252 of 1,086; all six shapes |
| QEMU, two threads on an x86 PC | 2,589 | 12.9 million | 0 | 126 of 1,303; only SB and R, as x86 allows no more |

**For the RTL:** the simulator gets `+hex=` and `+log=` and writes the signature words as `tests/stress/stress_main.cpp` does. Both harts start at 0x8000_0000 and tell themselves apart by
`mhartid`. Only the signature and TOHOST registers are used, no interrupts. About 300 instructions per hart and run. On our cores LB, S and 2+2W may never show up (stores leave in order); SB and, out of order, MP should.

## 3. Commit check with two cores

**The problem:** the ISS runs in lockstep with the commits, but with shared memory a load's value depends on the other hart.

**The idea:** the test bench records *one* more thing: the order in which the stores of all harts became visible. That order is the store part of RVWMO's global memory order. Then each hart is
replayed by itself, as today. A load's value comes from the log, and `HartView` looks for a place in the store order at which the load can have read it:
- A *place* is a number: after store number p. Each rule of the model says "not before place q": fences, `.aq`, the registers that an address depends on, an earlier load of the same bytes ...
- So every load takes the **earliest** place that fits its value. This is exact, not a guess: an earlier place never makes anything after it harder. One exception was found by comparing the two
  versions of the model: the LR of a successful SC must have read the *last* store of another hart before the SC, not an older one of the same value. The check looks ahead in the log for that.
- A store, atomic or SC has its place from the record; it must lie behind everything that the rules put before it. An atomic must have read what was there just before; between an LR's store and the SC no other hart may have written.
- Registers, stores, traps, CSRs: compared as before. Fetched instructions: any value that the bytes had since the last FENCE.I.

**Why not check loads in the cycle in which they look up** (golden memory, `docs/two-cores.md`, section 3)? That also needs each load's cycle, and it is stricter than the ISA where that doesn't matter (a load whose data came with the refill).
Both fit together: with the optional last field, a load mustn't return anything newer than what was there when its value was final. Invariants in the D$ and hub stay a job for `checks.sv`.

**What the test bench must record** (header of `smp_check.py`):

| | RTL event |
|---|---|
| per hart: commits and traps | the trace ports of today, once per hart |
| `order`: hart, doubleword, byte enables, data, atomic? | the D$ writes a store or an atomic into a line that it owns. Two at once (one per core): either order, they are different lines. Cacheable memory only |
| | whole-line stores: each of the four when *it* is written, as the line can't leave before the fourth |
| optional per commit: number of stores in `order` so far | at the commit; for a late load when its data comes back (`late_wb`) |

A store in `order` is matched with the hart's oldest open store to the same bytes, so stores may leave in any order, and atomics may pass older stores.

**Page tables.** A translation may use any value that a PTE has had since the hart's last SFENCE.VMA, whether from the TLB or a new walk. What the hart had seen or written itself by then (its loads and stores,
as places) is the oldest that still counts. If that leaves several translations, the log decides: did the instruction trap, and why; where did it store; are its bytes there; can the loaded value come from there.
So an old translation after an SFENCE.VMA that followed the other hart's message is found, and one before it is accepted. Mild: the PTEs of one walk, and of two accesses after each other, are judged separately.

**Not checked, or only believed:** values from devices, CLINT included (`litmus.py --set device` looks at their order); DMA writes need an entry of their own in `order`; CSRs and an SC's result carry no dependency, which is a little too mild.

**Tried on** `model2.py`: each hart is the ISS with a store queue that empties out of order and loads that wait until their value is needed, which gives all four reorderings. 17 injected bugs (a fence that
doesn't wait, two loads of one address swapped, SC succeeds wrongly, a lost invalidation, a torn doubleword ...): the commit check finds 16, the litmus outcomes alone most of them, and the 17th (a fence
that doesn't wait for device writes), which the commit check can't see.
`stress2.py` makes programs for it alone: all sizes, LR/SC, fences, dependencies, FENCE.I, whole lines, on 2 to 6 lines. 3,000 programs (11 million instructions) passed, and each bug shows within 60.
With `--paged` both harts run in S mode on the same page tables and change them all the time (150 programs, 1.5 million instructions, 59,000 translations that had a choice).
Speed: 80,000 instructions per second, half of it the ISS itself.

## 5. Linux for two processors

`linux/README.md`, "Two processors". Kernel, firmware and device tree start both harts in QEMU, and `smptest` gives the expected output there, and with one hart also on our in-order core.

## When two cores are connected

1. `litmus.py --on "<simulator>"` with `--set named`, then everything: minutes. Same program with the commit check, once the test bench records `order`.
2. `stress2.py`'s programs with the commit check. Also with `--paged`. Still one hart only: `programs.random_stress` (interrupts, all kinds of traps).
3. `build/linux/image_smp2.hex` with `+type='smptest\npoweroff -f\n'`; compare with `linux/smptest.expected`.
4. `linux/ubuntu/image_smp2.hex`, and the board's files in `build/linux/board_smp2`.
