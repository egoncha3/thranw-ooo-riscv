"""Unit test: rv64_ooo_prf (default size: 64 registers, 8 read / 4 write ports).

A value stands in its port's write register for a cycle (`wr`) and then goes into the bank. Read port 0 finds out by
itself where a register is; the others are told, as the issue queue does. Nobody reads a register in the cycle in which it
is written: the core takes it from `wr` in the next one."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

NREG, NR, NW, PW = 64, 8, 4, 6
MASK = (1 << 64) - 1
last = [0] * NREG                                # the port that wrote it last
before = {}                                      # writes of the cycle before: register -> (port, value)


def pack(values, width):
    return sum(v << (width * i) for i, v in enumerate(values))


async def reset(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.we.value = 0; dut.wa.value = 0; dut.wd.value = 0; dut.ra.value = 0; dut.src.value = 0
    last[:] = [0] * NREG
    before.clear()
    dut.rst_n.value = 0
    await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1


async def cycle(dut, rng, writes, reads):
    """One cycle: writes is {port: (register, value)}; returns what the read ports show.
    The other write ports carry a random value for a register that is being read."""
    port = [writes.get(p, (rng.choice(reads), rng.getrandbits(64))) for p in range(NW)]
    dut.we.value = sum(1 << p for p in writes)
    dut.wa.value = pack([reg for reg, _ in port], PW)
    dut.wd.value = pack([value for _, value in port], 64)
    dut.ra.value = pack(reads, PW)
    src = [NW | before[reg][0] if reg in before else last[reg] for reg in reads]
    dut.src.value = pack([rng.randrange(2 * NW)] + src[1:], 3)      # (port 0: ignored)
    assert [int(dut.lvt.value) >> 2 * reg & 3 for reg in reads if reg] == [last[reg] for reg in reads if reg]
    await ReadOnly()
    rd, wr = int(dut.rd.value), int(dut.wr.value)
    assert all(wr >> 64 * p & MASK == v for p, v in before.values()), "write register"
    await FallingEdge(dut.clk)
    for reg, _ in writes.values():
        last[reg] = next(p for p, w in writes.items() if w[0] == reg)
    before.clear()
    before.update({reg: (p, v) for p, (reg, v) in writes.items() if reg})
    return [(rd >> (64 * r)) & MASK for r in range(NR)]


@cocotb.test()
async def prf_every_port_pair(dut):
    """Each register moves from each write port to each other one: the newest value is read,
    in the cycle after the write (write register) and later (bank), on every read port."""
    await reset(dut)
    rng = random.Random(5)
    for reg in range(NREG):
        for first in range(NW):
            for second in range(NW):
                for port in (first, second):
                    v = rng.getrandbits(64)
                    want = [v if reg else 0] * NR
                    await cycle(dut, rng, {port: (reg, v)}, [0] * NR)
                    for when in ("the cycle after", "two cycles after"):
                        assert await cycle(dut, rng, {}, [reg] * NR) == want, f"p{reg} written by port {port}, {when}"


@cocotb.test()
async def prf_random(dut):
    await reset(dut)
    rng = random.Random(6)
    shadow = [0] * NREG
    for r in range(1, NREG):                     # the banks have no reset
        shadow[r] = rng.getrandbits(64)
        await cycle(dut, rng, {r % NW: (r, shadow[r])}, [0] * NR)
    for n in range(6000):
        span = NREG if n % 2 else 8              # half of the time few registers: many hits
        regs = rng.sample(range(span), NW)       # never two writes to one register
        writes = {p: (regs[p], rng.getrandbits(64)) for p in range(NW) if rng.random() < 0.6}
        busy = {reg for reg, _ in writes.values()}
        reads = [rng.choice([r for r in range(span) if r not in busy]) for _ in range(NR)]
        for reg, v in writes.values():
            if reg:
                shadow[reg] = v
        assert await cycle(dut, rng, writes, reads) == [shadow[r] for r in reads], \
            f"cycle {n}: writes {writes}, reads {reads}"
