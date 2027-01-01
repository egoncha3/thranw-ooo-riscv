# RV64 CPU: in-order and out-of-order cores (SystemVerilog + cocotb)

RV64GC (IMAFDC) + Zba/Zbb/Zbs, M/S/U, Sv39, caches, AXI4; boots Linux and Ubuntu in
simulation (`linux/README.md`). `rtl/rv64_core.sv` is the
dual-issue in-order core (default); `rtl/rv64_ooo_core.sv` the out-of-order (OOO)
one. They share fetch, predictor, decoder, ALUs, CSRs, MMU, D$ and bus unit.

Read when needed: `README.md` (architecture, tests), `docs/ooo.md` (OOO design),
`docs/HANDOFF.md` (setup, history, lessons, next steps), `fpga/README.md`.

## Working with the user
- Keep chat replies short and in plain words.
- Ask real design questions before starting, not in the middle. When told to go
  ahead unattended: decide, carry on, and list the decisions at the end.
- Long-term goal: a strong out-of-order processor, eventually on an FPGA.
- Avoid hours of repeated checks. Say beforehand how long a long run takes.
- Report honestly: what wasn't run, what got slower, what is an estimate.

## Commands
```
make lint                                  # Verilator -Wall, both cores, FPGA top
scripts/t.sh "directed or random_order"    # some core tests, short output
CORE=ooo scripts/t.sh "wrong_path"         # the same on the OOO core
make ; CORE=ooo make                       # full suites (first run fetches the test suites)
python3 scripts/mutation_check.py --files rv64_ooo_lsu.sv    # injected bugs, one file
make bench ; CORE=ooo make bench           # cycles per kernel
CORE=inorder scripts/profile/run.sh user   # where the issue slots go on Ubuntu (25 min; also coremark, membench ...; CORE=ooo)
make synth ; python3 fpga/synth.py --check # synthesis ; does Yosys accept it? (also --fpu)
make linux-boot ; make ubuntu-boot         # needs `make linux` / `make ubuntu` once
```
Useful variables: `CORE=ooo`, `FPU=0` (no F and D), `ROB=16|32|64`, `BP_CKPTS=`, `MUL_LATENCY=1`,
`L2_KB=` (0), `L2_PF=` (4), `DPF=` (4; 0: no data prefetcher),
`SIM=icarus`, `BP_CHECK=1` (OOO shadow model on every test), `OOO_PROFILE=1` (where
dispatch slots go; `pytest -s`), `N_RANDOM= N_RANDOM_IRQ= N_RANDOM_PAGED= N_MEMORY=`,
`RTL_DIR=`, `BUILD_DIR=`, `WAVES=1`.

## Routine for an RTL change
1. `make lint` clean, then directed + random tests on every core that uses the file.
2. New behaviour: a directed test, and a corner-case counter in
   `tests/common/ooo_monitor.py` (OOO) or `mem_monitor.py` that must be reached.
3. Full suite on both cores (on one, if only its own files changed).
4. Mutants for the changed files only. Fix stale patterns, add some for new logic.
   A survivor is a missing test or an equivalent change: find out which.
5. Benchmarks before and after. Keep a change made for speed only if it gives some.
6. Update `README.md` / `docs/ooo.md`, commit.
The full mutation run and an Icarus subset are for milestones.

## Rules that aren't obvious
- **Never run two pytest runs with the same `BUILD_DIR` at once** (say, both
  cores): they share `build/core/<test>`. Give each its own `BUILD_DIR`.
- The commit checker compares every committed instruction with the ISS
  (`tests/common/iss.py`). On "commit #N differs", start at that instruction. Don't
  weaken the checker to make a test pass.
- New RTL files go into `Makefile`, `tests/common/sim.py` and `fpga/synth.py`.
- **Icarus:** no variable index followed by a part-select or second index on
  packed arrays (`arr[i][3:0]`, `arr[i][b]`): use flat vectors (`v[8*i +: 8]`) or
  genvar helpers. No package constants in port expressions. No function calls in
  important combinational logic.
- **Yosys:** no `return` in functions; FSM state registers need
  `(* fsm_encoding = "none" *)`; no part-select of a packed array declared inside a
  `generate` block (declare it at module level). Check with `python3 fpga/synth.py --check`,
  with and without `--fpu`.
- **OOO deadlocks:** only the oldest unfinished memory instruction may sit in the
  AGU or lookup stage waiting for something older. Everything else must retry.
- **OOO speculation:** wrong-path or too-early work must not leave traces in the
  TLB, devices, atomics or CSRs.
