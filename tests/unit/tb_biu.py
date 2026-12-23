"""Unit test: rv64_biu against a memory that takes and answers everything in the most awkward
legal order: write data before its address, read beats of different IDs interleaved, long gaps."""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

MSHRS, IMSHRS = 2, 4
ID_U = 15
MASK64 = (1 << 64) - 1


def i(h) -> int:
    return int(h.value)


def word(addr: int) -> int:
    """What the memory holds at a doubleword that was never written."""
    return addr * 0x9E37_79B9_7F4A_7C15 & MASK64


async def run(dut, seed: int, cycles: int, p: dict) -> dict:
    """p: probabilities of a request (`ask`), of a ready (`aw`, `w`, `ar`) and of an answer
    (`r`, `b`) per cycle."""
    rng = random.Random(seed)
    # the clients: D$ and I$ line reads by number, one uncached read, one write at a time
    lines = {("d", k): None for k in range(MSHRS)} | {("i", k): None for k in range(IMSHRS)}
    unc = None                                  # (address, byte enables)
    write = None                                # (burst, address, strobes, 4 doublewords)
    unconfirmed = 0
    expect_writes = []                          # sent by the client, in order
    # the memory
    reads = {}                                  # ID -> [address, beats left, next beat]
    aws, ws, beats = [], [], []                 # accepted addresses; complete data bursts; current one
    answered = 0
    offer = {"r": None, "b": False}
    held = {}                                   # what must not change until it is accepted
    done = dict.fromkeys(["line", "uncached read", "write", "data before address", "two reads of other IDs mixed"], 0)
    last_r = None

    for cycle in range(cycles):
        # ------------------------------------------------ drive the clients
        for key in lines:
            if lines[key] is None and rng.random() < p["ask"]:
                lines[key] = {"addr": 0x8000_0000 + 32 * rng.randrange(1 << 20), "sent": False, "beat": 0}
        if unc is None and rng.random() < p["ask"]:
            n = rng.choice([1, 2, 4, 8])
            a = 0xF000_0000 + n * rng.randrange(4096 // n)
            unc = (a, ((1 << n) - 1) << (a & 7))
        if write is None and rng.random() < 2 * p["ask"]:
            burst = rng.random() < 0.7
            a = 0x8000_0000 + (32 if burst else 8) * rng.randrange(1 << 18)
            write = (burst, a, 0xFF if burst else rng.randrange(1, 256), [rng.getrandbits(64) for _ in range(4)])
            expect_writes.append(write)
        for name, n in (("d", MSHRS), ("i", IMSHRS)):
            ls = [lines[name, k] for k in range(n)]
            getattr(dut, f"{name}_req").value = sum(1 << k for k, x in enumerate(ls) if x and not x["sent"])
            getattr(dut, f"{name}_addr").value = sum((x["addr"] if x else 0) << 32 * k for k, x in enumerate(ls))
        dut.u_req.value = unc is not None
        dut.u_addr.value, dut.u_be.value = unc or (0, 0)
        dut.w_req.value = write is not None
        if write:
            dut.w_burst.value, dut.w_addr.value, dut.w_strb.value = write[:3]
        # ------------------------------------------------ drive the memory
        dut.m_axi_awready.value = rng.random() < p["aw"]
        dut.m_axi_wready.value = rng.random() < p["w"]
        dut.m_axi_arready.value = rng.random() < p["ar"]
        if offer["r"] is None and reads and rng.random() < p["r"]:
            offer["r"] = rng.choice(list(reads))
        if offer["r"] is not None:
            a, left, beat = reads[offer["r"]]
            dut.m_axi_rid.value, dut.m_axi_rlast.value = offer["r"], left == 1
            dut.m_axi_rdata.value = word((a & ~7) + 8 * beat)
        dut.m_axi_rvalid.value = offer["r"] is not None
        if not offer["b"] and min(len(aws), len(ws)) > answered and rng.random() < p["b"]:
            offer["b"] = True
        dut.m_axi_bvalid.value = offer["b"]
        await cocotb.triggers.Timer(1, unit="ns")
        if write:
            dut.w_data.value = write[3][i(dut.w_beat)]
        await ReadOnly()
        # ------------------------------------------------ AXI rules
        for ch, sig in (("aw", "awaddr awlen awsize"), ("w", "wdata wstrb wlast"), ("ar", "arid araddr arlen arsize")):
            now = tuple(i(getattr(dut, f"m_axi_{s}")) for s in sig.split()) if i(getattr(dut, f"m_axi_{ch}valid")) else None
            if held.get(ch) is not None:
                assert now == held[ch], f"{ch} changed before it was accepted: {held[ch]} -> {now}"
            held[ch] = now if now is not None and not i(getattr(dut, f"m_axi_{ch}ready")) else None
        # ------------------------------------------------ what gets accepted
        if i(dut.m_axi_arvalid) and i(dut.m_axi_arready):
            rid, a = i(dut.m_axi_arid), i(dut.m_axi_araddr)
            assert rid not in reads, f"read ID {rid} used twice"
            if rid == ID_U:
                size = {1: 0, 2: 1, 4: 2, 8: 3}[bin(unc[1]).count("1")]
                assert (a, i(dut.m_axi_arlen), i(dut.m_axi_arsize)) == (unc[0], 0, size), "uncached read"
            else:
                x = lines["i" if rid & 8 else "d", rid & 7]
                assert x and not x["sent"] and a == x["addr"] and i(dut.m_axi_arlen) == 3, f"line read, ID {rid}"
                assert i(dut.i_sent if rid & 8 else dut.d_sent) == 1 << (rid & 7), "`sent` for the wrong line"
                x["sent"] = True
            reads[rid] = [a, i(dut.m_axi_arlen) + 1, 0]
        else:
            assert not i(dut.i_sent) and not i(dut.d_sent)
        aw = i(dut.m_axi_awvalid) and i(dut.m_axi_awready)
        w = i(dut.m_axi_wvalid) and i(dut.m_axi_wready)
        if aw:
            aws.append((i(dut.m_axi_awaddr), i(dut.m_axi_awlen)))
        if w:
            beats.append((i(dut.m_axi_wdata), i(dut.m_axi_wstrb)))
            if i(dut.m_axi_wlast):
                ws.append(beats)
                beats = []
                done["data before address"] += len(ws) > len(aws)
        if i(dut.w_sent):
            assert write is not None
            assert len(aws) == len(ws) == len(expect_writes), "`w_sent` before address and data were accepted"
            write, unconfirmed = None, unconfirmed + 1
        # ------------------------------------------------ what comes back
        got = {"d": i(dut.d_rvalid), "i": i(dut.i_rvalid), "u": i(dut.u_rvalid)}
        if offer["r"] is not None:
            assert i(dut.m_axi_rready)
            rid = offer["r"]
            a, left, beat = reads[rid]
            who = "u" if rid == ID_U else "i" if rid & 8 else "d"
            assert got == {k: int(k == who) for k in got}, f"beat of ID {rid} went to {got}"
            assert i(dut.r_data) == word((a & ~7) + 8 * beat)
            if who != "u":
                assert i(getattr(dut, f"{who}_rid")) == rid & 7 and i(getattr(dut, f"{who}_rbeat")) == beat
            done["two reads of other IDs mixed"] += last_r not in (None, rid) and last_r in reads
            last_r = rid
            reads[rid] = [a, left - 1, beat + 1]
            offer["r"] = None
            if left == 1:
                del reads[rid]
                if who == "u":
                    unc = None
                    done["uncached read"] += 1
                else:
                    lines[who, rid & 7] = None
                    done["line"] += 1
        else:
            assert not any(got.values())
        assert i(dut.w_ack) == offer["b"]
        if offer["b"]:
            assert i(dut.m_axi_bready) and unconfirmed
            offer["b"], unconfirmed, answered = False, unconfirmed - 1, answered + 1
            done["write"] += 1
        await FallingEdge(dut.clk)

    for k, (a, data) in enumerate(zip(aws, ws)):
        burst, addr, strb, dw = expect_writes[k]
        assert a == (addr, 3 if burst else 0), f"write {k}: address"
        assert data == [(d, strb) for d in (dw if burst else dw[:1])], f"write {k}: data"
    return done


@cocotb.test()
async def biu_random(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("d_req d_addr u_req u_addr u_be w_req w_burst w_addr w_strb w_data i_req i_addr m_axi_awready m_axi_wready "
              "m_axi_bid m_axi_bresp m_axi_bvalid m_axi_arready m_axi_rid m_axi_rresp m_axi_rlast m_axi_rdata m_axi_rvalid").split():
        getattr(dut, s).value = 0
    slow = dict(ask=0.1, aw=0.2, w=0.7, ar=0.3, r=0.6, b=0.2)
    fast = dict(ask=0.9, aw=1.0, w=1.0, ar=1.0, r=1.0, b=1.0)
    busy = dict(ask=0.9, aw=0.5, w=0.5, ar=0.5, r=0.8, b=0.3)
    n = int(os.environ.get("N_BIU", "4000"))
    for seed, p in enumerate((slow, fast, busy, dict(busy, aw=0.1), dict(busy, w=0.1))):
        dut.rst_n.value = 0
        await FallingEdge(dut.clk)
        await FallingEdge(dut.clk)
        dut.rst_n.value = 1
        done = await run(dut, seed, n, p)
        dut._log.info(f"{p}: {done}")
        assert done["line"] > n / 40 and done["write"] > n / 60 and done["uncached read"] > 10, done
        if p["aw"] < 1 and p["aw"] <= p["w"]:
            assert done["data before address"] > 10, done
