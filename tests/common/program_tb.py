"""cocotb testbench: run one program on rv64_soc and check the outcome.

The program image is loaded by the RAM through the +hex=<file> plusarg.
Expectations come from a JSON file named by the PROGRAM_CASE env var:

  {
    "name":          "add",
    "max_cycles":    200000,
    "expect_tohost": 1,            # null = don't check
    "expect_sig":    [..ints..],   # null = don't check
    "result_json":   "path",       # optional: cycles/instret/traps written here
    "mem_check":     false,        # count corner cases of the I$ and the memory pipe (mem_monitor)
    "bp_check":      false,        # run the predictor checkpoint monitor
                                   # (on the OOO core, either one runs ooo_monitor)
    "commit_log":    false,        # also write every commit (see log_commits)
    "peer":          null | {"mode": "take", "seed": 1, ..},   # on rv64_coh_tb: see peer.py
    "ext_irq":       null | {"seed": 1, "min_gap": 30, "max_gap": 300}
  }

With "ext_irq" set, the testbench acts as an interrupt-raising device: it
raises ext_irq after a random gap and drops it when the program writes the
SoC's IRQACK register, then waits for the next random gap.
"""

from __future__ import annotations

from collections import Counter

import json
import os
import random

import bp_monitor
import l2_monitor
import mem_monitor
import ooo_debug
import ooo_monitor
import peer
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge

HANG_CYCLES = 60_000      # (a FENCE.I that writes back the whole D$ to a slow memory takes 20,000)


def fmt_sig_diff(got: list[int], exp: list[int], limit: int = 10) -> str:
    lines = []
    for i in range(max(len(got), len(exp))):
        g = got[i] if i < len(got) else None
        e = exp[i] if i < len(exp) else None
        if g != e:
            gs = f"{g:08x}" if g is not None else "--------"
            es = f"{e:08x}" if e is not None else "--------"
            lines.append(f"  word {i:4d} (+0x{4 * i:04x}): got {gs} expected {es}")
            if len(lines) >= limit:
                lines.append("  ...")
                break
    return "\n".join(lines)


def has_fpu(dut) -> bool:
    """Is this rv64_soc's core built with F and D?"""
    return bool(int(dut.core_fpu.value))


@cocotb.test()
async def run_program(dut):
    case = json.loads(open(os.environ["PROGRAM_CASE"]).read())
    name = case.get("name", "program")
    max_cycles = int(case.get("max_cycles", 200_000))

    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.ext_irq.value = 0
    dut.uart_rx_valid.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1

    sig: list[int] = []
    uart: list[int] = []               # bytes sent
    traps: list[list[int]] = []        # [cause, mepc, minstret_lo]
    mispredicts = 0
    tohost = None

    irq_cfg = case.get("ext_irq")
    rng = random.Random(irq_cfg["seed"]) if irq_cfg else None
    next_irq = rng.randint(irq_cfg["min_gap"], irq_cfg["max_gap"]) if irq_cfg else None
    irq_raised = 0
    cycles = 0
    instret = 0
    stop_reason = "timeout"

    # TRACE=N: write the first N lane-0 retires / traps to trace.txt (debug)
    trace_n = int(os.environ.get("TRACE", "0"))
    trace = open("trace.txt", "w") if trace_n else None

    bp_seen: Counter = Counter()
    ooo = "g_ooo" in {h._name for h in dut}
    ooo_seen: Counter = Counter()
    if ooo and (case.get("bp_check") or case.get("mem_check")):
        cocotb.start_soon(ooo_monitor.monitor(dut, ooo_seen))
    elif case.get("bp_check"):
        cocotb.start_soon(bp_monitor.monitor(dut, bp_seen))
    profile: Counter = Counter()
    if ooo and os.environ.get("OOO_PROFILE") == "1":
        cocotb.start_soon(ooo_monitor.profile(dut, profile))

    mem_seen: Counter = Counter()
    if case.get("mem_check"):
        core = (dut.g_ooo if ooo else dut.g_ino).u_core
        cocotb.start_soon(mem_monitor.icache(dut, core.u_fetch, mem_seen))
        if not ooo:
            cocotb.start_soon(mem_monitor.monitor(dut, mem_seen))
        if "g_l2" in {h._name for h in dut}:
            cocotb.start_soon(l2_monitor.monitor(dut, dut.g_l2.u_l2, mem_seen))

    other = None
    if case.get("peer"):
        other = peer.Peer(dut, **case["peer"])
        cocotb.start_soon(other.run())

    want_log = bool(case.get("commit_log"))
    commits: list[list[int]] = []
    last_commit = 0

    late: dict[int, int] = {}          # late-load number -> index in commits
    # a core with F and D also logs the FP flags (see commit_check.py)
    log_fp = want_log and has_fpu(dut)
    fp_wait: dict[int, int] = {}       # FP result number -> index in commits
    fp_early: dict[int, tuple[int, int]] = {}      # ... -> (value, flags), if it came first

    def lane(n: int, name: str):
        """Trace port `name` of lane 1 or 2."""
        return getattr(dut, f"retire_{name}{n}")

    def log_commits() -> None:
        """Commit trace, oldest first: [pc, inst, rd (-1: none), wdata,
        store dword address (-1: none), byte enables, data] and, with F and
        D, the flags raised. Only the out-of-order core has a lane 2."""
        if not want_log:
            return
        first = len(commits)
        if int(dut.retire_valid.value):
            st = int(dut.retire_st.value)
            commits.append([int(dut.retire_pc.value), int(dut.retire_inst.value),
                            int(dut.retire_rd.value) if int(dut.retire_we.value) else -1,
                            int(dut.retire_wdata.value),
                            int(dut.retire_st_addr.value) if st else -1,
                            int(dut.retire_st_be.value), int(dut.retire_st_data.value)])
            if int(dut.retire_late.value):     # a missed load: its data comes later
                late[int(dut.retire_lid.value)] = len(commits) - 1
        # (a load or store that came second takes lane 0, and the older instruction lane 1)
        swap = int(dut.retire_swap.value) and len(commits) > first and int(dut.retire_valid1.value)
        for n in (1, 2):
            if not int(lane(n, "valid").value):
                break
            st = int(lane(n, "st").value)
            commits.append([int(lane(n, "pc").value), int(lane(n, "inst").value),
                            int(lane(n, "rd").value) if int(lane(n, "we").value) else -1,
                            int(lane(n, "wdata").value),
                            int(lane(n, "st_addr").value) if st else -1,
                            int(lane(n, "st_be").value), int(lane(n, "st_data").value)])
        if swap:
            commits[first], commits[first + 1] = commits[first + 1], commits[first]
            for lid, at in late.items():
                late[lid] = first + 1 if at == first else at
        if log_fp:
            lanes = [dut.retire_fflags] * int(dut.retire_valid.value) + \
                [dut.retire_fflags1] * int(dut.retire_valid1.value) + \
                [dut.retire_fflags2] * int(dut.retire_valid2.value)
            for entry, flags in zip(commits[first:], lanes):
                entry.append(int(flags.value))      # (the in-order core's come later)
            if int(dut.retire_valid.value) and int(dut.retire_fp.value):
                fp_wait[int(dut.retire_fid.value)] = first
            if int(dut.fp_wb_valid.value):
                fp_early[int(dut.fp_wb_id.value)] = (int(dut.fp_wb_data.value), int(dut.fp_wb_fflags.value))
            for number in fp_early.keys() & fp_wait.keys():
                entry = commits[fp_wait.pop(number)]
                entry[3], entry[7] = fp_early.pop(number)
        if int(dut.late_wb_valid.value) and int(dut.late_wb_lid.value) in late:
            entry = commits[late.pop(int(dut.late_wb_lid.value))]
            entry[3] = int(dut.late_wb_data.value)

    while cycles < max_cycles:
        await RisingEdge(dut.clk)
        await ReadOnly()
        cycles += 1
        instret += int(dut.retire_valid.value) + int(dut.retire_valid1.value) + int(dut.retire_valid2.value)
        if int(dut.retire_valid.value) or int(dut.trap_valid.value):
            last_commit = cycles
        elif cycles - last_commit > HANG_CYCLES:
            stop_reason = "hang"
            if ooo:
                if other:
                    dut._log.error("no commit: %s", other.dump())
                dut._log.error("no commit for %d cycles\n%s", HANG_CYCLES, ooo_debug.dump(dut))
            break
        log_commits()
        if trace and trace_n > 0:
            if int(dut.retire_valid.value):
                trace.write(f"{cycles} R {int(dut.retire_pc.value):08x} "
                            f"{int(dut.retire_inst.value):08x} +{int(dut.retire_valid1.value) + int(dut.retire_valid2.value)}\n")
                trace_n -= 1
            if int(dut.trap_valid.value):
                trace.write(f"{cycles} T cause={int(dut.trap_cause.value)} "
                            f"pc={int(dut.trap_pc.value):08x}\n")
        if int(dut.trap_valid.value):
            traps.append([int(dut.trap_cause.value), int(dut.trap_pc.value),
                          int(dut.trap_instret.value)])
        if int(dut.bp_mispredict.value):
            mispredicts += 1
        if irq_cfg:
            drive = None
            if int(dut.irq_ack.value):
                drive = 0
                next_irq = cycles + rng.randint(irq_cfg["min_gap"], irq_cfg["max_gap"])
            elif next_irq is not None and cycles >= next_irq:
                drive = 1
                irq_raised += 1
                next_irq = None
            if drive is not None:
                await FallingEdge(dut.clk)        # can't drive in the ReadOnly phase
                dut.ext_irq.value = drive
        if int(dut.sig_valid.value):
            sig.append(int(dut.sig_data.value))
        if int(dut.uart_tx_valid.value):
            uart.append(int(dut.uart_tx_data.value))
        if int(dut.tohost_valid.value):
            tohost = int(dut.tohost_data.value)
            if tohost != 0:
                stop_reason = "tohost"
                # The TOHOST store is uncached: the write reaches the bus
                # while the store still waits in MEM for its response.
                # Keep counting until it retires (the next lane-0 retire).
                for _ in range(1000):
                    await RisingEdge(dut.clk)
                    await ReadOnly()
                    cycles += 1
                    if int(dut.retire_valid.value):
                        instret += 1       # (a commit next to it is after the end)
                        log_commits()
                        break
                break

    if profile:
        slots = profile.pop("slots")
        dut._log.info("dispatch slots: %s", ", ".join(f"{k} {100 * v / slots:.1f}%" for k, v in profile.most_common()))
    dut._log.info("%s: stop=%s cycles=%d instret=%d CPI=%.3f traps=%d mispredicts=%d "
                  "tohost=%s sig_words=%d",
                  name, stop_reason, cycles, instret,
                  cycles / max(instret, 1), len(traps), mispredicts,
                  None if tohost is None else hex(tohost), len(sig))

    if case.get("result_json"):
        with open(case["result_json"], "w") as fh:
            json.dump({"cycles": cycles, "instret": instret, "tohost": tohost,
                       "stop": stop_reason, "signature": sig, "uart": uart,
                       "traps": traps, "mispredicts": mispredicts,
                       "ext_irq_raised": irq_raised,
                       "bp_seen": dict(bp_seen), "ooo_seen": ooo_seen, "mem_seen": dict(mem_seen),
                       **({"commits": commits} if want_log else {}),
                       **({"peer": other.result()} if other else {})}, fh)

    assert stop_reason != "timeout", f"{name}: no TOHOST write within {max_cycles} cycles"

    exp_tohost = case.get("expect_tohost")
    if exp_tohost is not None:
        if tohost != exp_tohost and tohost is not None and tohost & 1 and tohost > 1:
            raise AssertionError(f"{name}: FAILED in test case #{tohost >> 1} "
                                 f"(TOHOST=0x{tohost:x})")
        assert tohost == exp_tohost, f"{name}: TOHOST=0x{tohost or 0:x}, expected 0x{exp_tohost:x}"

    exp_sig = case.get("expect_sig")
    if exp_sig is not None:
        assert sig == exp_sig, (f"{name}: signature mismatch "
                                f"({len(sig)} words vs {len(exp_sig)} expected)\n"
                                + fmt_sig_diff(sig, exp_sig))
