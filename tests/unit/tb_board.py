"""rv64_board_sim: the processor for the RFSoC 4x2 from the ARM's side (docs/board.md).

The AXI rules on all ports are checked by the simulation top itself."""

import os
import random
from collections import Counter
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly

BASE = 0x8000_0000
ID, CFG, HZ, CTRL, STATUS, EVENTS, EXIT, TOCORE, CON_TX, CON_RX, LOST, EV_EN, INSTS, PC, PCH, CYCLES, SCRATCH = range(0, 0x44, 4)
RUN, CON_WAIT = 1, 2
OK, ON, EXITED, CON = 1, 2, 4, 8


def i(h) -> int:
    return int(h.value)


class Arm:
    """The ARM's two ports."""

    def __init__(self, dut, seed=1):
        self.d, self.rng, self.slow = dut, random.Random(seed), 0.0

    async def start(self, mem_ok=True):
        d = self.d
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for n in ("c_awvalid", "c_wvalid", "c_arvalid", "h_awvalid", "h_wvalid", "h_arvalid", "mem_ok", "rst_n"):
            getattr(d, n).value = 0
        d.c_bready.value = d.c_rready.value = d.h_bready.value = d.h_rready.value = 0
        d.c_wstrb.value = 15
        await ClockCycles(d.clk, 4)
        await FallingEdge(d.clk)
        d.rst_n.value = 1
        if mem_ok:
            await self.memory()

    async def memory(self):
        self.d.mem_ok.value = 1
        for _ in range(3000):
            if await self.rd(STATUS) & OK:
                return
        assert False, "STATUS never says that the memory works"

    async def _hand(self, valid, ready):
        """Offers something until it is taken. (Between falling edges.)"""
        valid.value = 1
        for _ in range(20000):
            await ReadOnly()
            ok = i(ready)
            await FallingEdge(self.d.clk)
            if ok:
                valid.value = 0
                return
        assert False, f"{valid._name}: never taken"

    async def _take(self, valid, ready, *what):
        for _ in range(20000):
            r = self.rng.random() >= self.slow
            ready.value = r
            await ReadOnly()
            ok, got = r and i(valid), [i(w) if i(valid) else 0 for w in what]
            await FallingEdge(self.d.clk)
            if ok:
                ready.value = 0
                return got
        assert False, f"{valid._name}: nothing came"

    async def rd(self, a):
        d = self.d
        d.c_araddr.value = a
        await self._hand(d.c_arvalid, d.c_arready)
        return (await self._take(d.c_rvalid, d.c_rready, d.c_rdata))[0]

    async def wr(self, a, v, strb=15):
        d = self.d
        d.c_awaddr.value, d.c_wdata.value, d.c_wstrb.value = a, v, strb
        d.c_wvalid.value = 1
        await self._hand(d.c_awvalid, d.c_awready)
        d.c_wvalid.value = 0
        await self._take(d.c_bvalid, d.c_bready)

    async def write(self, a, beats, size=3, burst=1):
        d = self.d
        d.h_awaddr.value, d.h_awlen.value, d.h_awsize.value, d.h_awburst.value = a, len(beats) - 1, size, burst
        await self._hand(d.h_awvalid, d.h_awready)
        for k, (v, s) in enumerate(beats):
            d.h_wdata.value, d.h_wstrb.value, d.h_wlast.value = v, s, k == len(beats) - 1
            while self.rng.random() < self.slow:
                await FallingEdge(d.clk)
            await self._hand(d.h_wvalid, d.h_wready)
        await self._take(d.h_bvalid, d.h_bready)

    async def read(self, a, n, size=3, burst=1):
        d = self.d
        d.h_araddr.value, d.h_arlen.value, d.h_arsize.value, d.h_arburst.value = a, n - 1, size, burst
        await self._hand(d.h_arvalid, d.h_arready)
        return [(await self._take(d.h_rvalid, d.h_rready, d.h_rdata))[0] for _ in range(n)]

    async def load(self, a, data: bytes):
        data += bytes(-len(data) % 8)
        w = [(int.from_bytes(data[k:k + 8], "little"), 0xFF) for k in range(0, len(data), 8)]
        for k in range(0, len(w), 16):
            await self.write(a + 8 * k, w[k:k + 16])

    async def stop(self):
        await self.wr(CTRL, 0)
        for _ in range(500):
            if not await self.rd(STATUS) & ON:
                return
        assert False, "the core never stops"

    async def until(self, bit, tries=20000):
        for _ in range(tries):
            if await self.rd(STATUS) & bit:
                return
        assert False, f"STATUS bit {bit:#x} never came, PC {await self.rd(PC):#x}"


def beats_of(a, n, size, burst):
    """AXI4: address and byte lanes of every beat."""
    out, w = [], 1 << size
    lo = a // (n * w) * (n * w)
    for k in range(n):
        at = a if k == 0 or burst == 0 else a // w * w + k * w
        if burst == 2:
            at = lo + (a - lo + k * w) % (n * w)
        out.append((at, [b for b in range(at % 8, at % 8 + w - at % w)]))
    return out


@cocotb.test()
async def window_random(dut):
    """Bursts of every kind through the memory window, reads beside writes, against a model."""
    arm, rng, mem, seen = Arm(dut), random.Random(4), {}, Counter()
    await arm.start(mem_ok=False)
    assert await arm.read(BASE + 64, 5) == [0xDEAD_DEAD_DEAD_DEAD] * 5, "no memory yet"
    await arm.write(BASE + 64, [(1, 0xFF)] * 6)
    assert await arm.rd(STATUS) == 0
    await arm.wr(CTRL, RUN)                      # must not start without memory
    assert await arm.rd(STATUS) == 0
    await arm.wr(CTRL, 0)
    await arm.memory()
    lines = [BASE + 0x1000 * k for k in range(24)]           # three times what the 4 KiB L2 holds
    for a in range(0, 0x18000, 256):
        await arm.write(BASE + a, [(a + 8 * k, 0xFF) for k in range(32)])
        for k in range(32):
            mem.update({BASE + a + 8 * k + b: (a + 8 * k) >> 8 * b & 0xFF for b in range(8)})
    busy = {}

    def pick():
        burst = rng.choice((0, 1, 1, 1, 2))
        size = rng.choice((0, 1, 2, 3, 3, 3, 3))
        n = rng.choice((2, 4, 8, 16)) if burst == 2 else rng.randint(1, 16) if burst == 0 else rng.choice((1, 1, 2, 3, 4, 7, 16, 40, 256))
        a = rng.choice(lines) + (rng.randrange(0x1000) if n < 256 else rng.randrange(256))
        if burst == 2 or rng.random() < .6:
            a &= -(1 << size)
        if burst == 1 and (a & 0xFFF) + (n << size) > 0x1000:
            a = a & ~0xFFF
        return a, n, size, burst

    async def user(kind, count):
        for _ in range(count):
            while True:
                a, n, size, burst = pick()
                bs = beats_of(a, n, size, burst)
                pages = {at >> 5 for at, _ in bs}
                if not any(pages & p for k, p in busy.items() if k != kind):
                    break
                await FallingEdge(dut.clk)
            busy[kind] = pages
            seen[kind, burst, size == 3, n > 4] += 1
            arm.slow = rng.choice((0, 0, .5))
            if kind == "write":
                data = []
                for _, lanes in bs:
                    keep = [b for b in lanes if rng.random() < .8]
                    data.append((rng.getrandbits(64), sum(1 << b for b in keep)))
                await arm.write(a, data, size, burst)
                for (at, _), (v, s) in zip(bs, data):
                    mem.update({at // 8 * 8 + b: v >> 8 * b & 0xFF for b in range(8) if s >> b & 1})
            else:
                got = await arm.read(a, n, size, burst)
                for k, ((at, lanes), v) in enumerate(zip(bs, got)):
                    for b in lanes:
                        assert v >> 8 * b & 0xFF == mem[at // 8 * 8 + b], \
                            f"beat {k} of {n} at {a:#x} (size {size}, burst {burst}), byte {b}: {v:016x}"
            busy.pop(kind)

    async def responses():
        """The ARM hears that a write is over only when the memory's side has answered every piece of it."""
        s, owed = dut.dut.u_split, 0
        while True:
            await FallingEdge(dut.clk)
            if s.s_bvalid.value:
                assert owed == 0, "a write was confirmed too early"
            elif s.s_wready.value == 0 and owed and not s.m_awvalid.value:
                seen["waits for the last response"] += 1
            owed += int(bool(s.m_awvalid.value and s.m_awready.value)) - int(s.m_bvalid.value)

    cocotb.start_soon(responses())
    w = cocotb.start_soon(user("write", 400))
    r = cocotb.start_soon(user("read", 400))
    await w
    await r
    for kind in ("read", "write"):
        for burst in range(3):
            assert all(seen[kind, burst, full, long] >= 3 for full in (0, 1) for long in (0, 1)), seen
    assert seen["waits for the last response"] >= 10
    for a in range(0, 0x18000, 2048):
        for k, v in enumerate(await arm.read(BASE + a, 256)):
            assert v == sum(mem[BASE + a + 8 * k + b] << 8 * b for b in range(8)), hex(a + 8 * k)


@cocotb.test()
async def registers(dut):
    arm = Arm(dut)
    await arm.start()
    assert await arm.rd(ID) == 0x5256_3634
    assert await arm.rd(CFG) == int(os.environ["BOARD_L2_KB"]) << 16 | 4 << 8 | 2 | int(os.environ["OOO"])
    assert await arm.rd(HZ) == 100_000_000
    for v in (0xDEAD_BEEF, 0x1234_5678):
        await arm.wr(SCRATCH, v)
        await arm.wr(SCRATCH, ~v & 0xFFFF_FFFF, strb=3)        # not a whole word: ignored
        assert await arm.rd(SCRATCH) == v
        await arm.wr(TOCORE, ~v & 0xFFFF_FFFF)
        assert await arm.rd(TOCORE) == ~v & 0xFFFF_FFFF
        assert await arm.rd(SCRATCH + 0x4000) == 0
    a = await arm.rd(CYCLES)
    await ClockCycles(dut.clk, 100)
    await FallingEdge(dut.clk)
    assert 100 < await arm.rd(CYCLES) - a < 115
    assert await arm.rd(CON_RX) == 64
    for k in range(66):
        await arm.wr(CON_RX, k)
    assert await arm.rd(CON_RX) == 0
    assert await arm.rd(INSTS) == 0


def image(name) -> bytes:
    return Path(os.environ[name]).read_bytes()


@cocotb.test()
async def hello(dut):
    """The processor prints more than the console FIFO holds, waiting or not, then echoes what is typed."""
    arm = Arm(dut)
    await arm.start()
    await arm.load(BASE, image("HELLO"))
    want = bytes(33 + k % 90 for k in range(2500))
    ctl, retired = dut.dut.u_ctl, Counter()

    async def count():
        while True:
            await FallingEdge(dut.clk)
            retired[ctl.retire.value.to_unsigned()] += 1

    cocotb.start_soon(count())
    for wait in (CON_WAIT, 0):
        await arm.wr(TOCORE, 0xCAFE)
        await arm.wr(CTRL, RUN | wait)
        await arm.wr(EV_EN, 1)
        await ClockCycles(dut.clk, 60000)        # nobody reads: the FIFO fills
        await FallingEdge(dut.clk)
        assert i(dut.irq_host) and await arm.rd(EVENTS) == 1 and await arm.rd(STATUS) == OK | ON | CON
        assert i(dut.led) & 14 == 14
        n = await arm.rd(CON_TX)
        assert n >> 16 == 2048, "bytes in the FIFO"
        got, lost = bytes([n & 0xFF]), await arm.rd(LOST)
        for _ in range(20000):
            if len(got) == 2048 + 452 * bool(wait):
                break
            v = await arm.rd(CON_TX)
            if v & 0x100:
                got += bytes([v & 0xFF])
        assert got == want[:2048 + 452 * bool(wait)], (len(got), got)
        assert lost == (0 if wait else 452), "bytes lost"
        assert await arm.rd(CON_TX) == 0
        assert not i(dut.irq_host)
        text = b"The quick brown fox jumps over the lazy dog, twice!"
        for c in text:
            await arm.wr(CON_RX, c)
        back = b""
        for _ in range(5000):
            v = await arm.rd(CON_TX)
            back += bytes([v & 0xFF]) if v & 0x100 else b""
            if len(back) == len(text):
                break
        assert back == text, back
        await arm.wr(CON_RX, 0)                  # ends the program
        await arm.until(EXITED)
        assert await arm.rd(EXIT) == 0xCAFE and await arm.rd(EVENTS) == 2
        assert not i(dut.irq_host), "only console data was to interrupt"
        await arm.wr(EXIT, 0)
        assert await arm.rd(STATUS) & EXITED == 0
        assert await arm.rd(INSTS) > 5000 and await arm.rd(PC) >> 12 == BASE >> 12 and await arm.rd(PCH) == 0
        await arm.stop()
        await ClockCycles(dut.clk, 4)
        await FallingEdge(dut.clk)
        several = {n: sum(c for m, c in retired.items() if m.bit_count() == n) for n in (1, 2, 3)}   # instructions per cycle
        assert several[2] + several[3] > 100 and await arm.rd(INSTS) == sum(n * c for n, c in several.items()), retired
    ctl.pc.value = 0xFFFF_FFFF_8000_1234         # (kernel addresses: no program here gets there)
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    assert await arm.rd(PC) == 0x8000_1234
    ctl.pc.value = 0x0000_003F_1000_0000         # meanwhile it moves on
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    assert await arm.rd(PCH) == 0xFFFF_FFFF, "the halves belong together"


@cocotb.test()
async def stop_anywhere(dut):
    """Stopped at any moment, reloaded, started again: nothing hangs, no burst is cut off (the checkers
    would see it), and the memory agrees with what the program did up to then."""
    arm, rng, seen = Arm(dut), random.Random(8), Counter()
    await arm.start()
    code = image("STORM")
    cases, least = ("busy", "write under way", "lines"), int(os.environ.get("N_STOPS", 30))
    for k in range(least + 200):                 # (on until every case has come up often enough)
        if k >= least and all(seen[c] >= 5 for c in cases):
            break
        await arm.load(BASE, code)
        await arm.load(BASE + 0x8000, bytes(0x4000))
        await arm.wr(CTRL, RUN)
        if k == 0:
            await arm.until(EXITED)
        await ClockCycles(dut.clk, rng.randint(900, 4000))
        await FallingEdge(dut.clk)
        cocotb.start_soon(arm.wr(CTRL, 0))
        for _ in range(3000):
            await ReadOnly()
            seen["busy"] += i(dut.dut.u_ctl.run) == 0 and i(dut.dut.u_ctl.on) and i(dut.dut.u_halt.n_r) > 0
            seen["write under way"] += i(dut.dut.u_ctl.run) == 0 and i(dut.dut.u_ctl.on) and i(dut.dut.u_halt.n_w) > 0
            off = not i(dut.dut.u_ctl.on)
            await FallingEdge(dut.clk)
            if off:
                break
        assert off, "never idle"
        for _ in range(20):
            await FallingEdge(dut.clk)
        assert not await arm.rd(STATUS) & ON
        if k == 0:
            assert await arm.rd(EXIT) == 1, "the program finds an error"
        # every line that arrived is whole: four times the same number, its own address in the upper half
        for a in range(0x8000, 0xC000, 1024):
            v = await arm.read(BASE + a, 128)
            for j in range(0, 128, 4):
                assert len(set(v[j:j + 4])) == 1 and (v[j] == 0 or v[j] >> 32 == BASE + a + 8 * j), (hex(a + 8 * j), [hex(x) for x in v[j:j + 4]])
                seen["lines"] += v[j] != 0
        await arm.wr(EXIT, 0)
    dut._log.info(f"seen: {dict(seen)}, {k} stops")
    for what in cases:
        assert seen[what] >= 5, (what, dict(seen))
