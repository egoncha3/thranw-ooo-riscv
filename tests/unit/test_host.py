"""The ARM's program outside the simulator (platform_arm.c): memory copies on a file in place of /dev/mem, and the terminal.
What it does with a processor behind it is tested in the simulator: linux/board_sim.sh."""
import ctypes
import os
import pty
import random
import select
import socket
import subprocess
import sys
import time
from pathlib import Path

import pytest

HOST = Path(__file__).resolve().parents[2] / "fpga/rfsoc4x2/host"
REGS, RAM = 0x80000000, 0x4_8000_0000


@pytest.fixture
def board(tmp_path, monkeypatch):
    f = tmp_path / "mem"
    f.touch()
    os.truncate(f, RAM + 0x70000000)                            # (sparse)
    monkeypatch.setenv("RV64HOST_MEM", str(f))
    return f


def poke(f: Path, addr: int, data: bytes) -> None:
    with open(f, "r+b") as h:
        h.seek(addr)
        h.write(data)


def peek(f: Path, addr: int, n: int) -> bytes:
    with open(f, "rb") as h:
        h.seek(addr)
        return h.read(n)


def test_memory_copies(board, tmp_path):
    so = tmp_path / "host.so"
    subprocess.run(["gcc", "-O2", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC", "-o", so, HOST / "rv64host.c", HOST / "platform_arm.c"], check=True)
    lib = ctypes.CDLL(str(so))
    argv = (ctypes.c_char_p * 2)(b"rv64host", b"status")
    assert lib.main(2, argv) == 1                               # maps the file; no processor in it
    rng, model, base = random.Random(1), bytearray(256), 0x81234500
    for _ in range(2000):
        a = rng.randrange(200)
        n = rng.randrange(56)
        data = rng.randbytes(n)
        lib.mem_wr(ctypes.c_uint32(base + a), data, ctypes.c_size_t(n))
        model[a:a + n] = data
        a, n = rng.randrange(200), rng.randrange(56)
        buf = ctypes.create_string_buffer(64)
        off = rng.randrange(8)
        lib.mem_rd(ctypes.c_uint32(base + a), ctypes.byref(buf, off), ctypes.c_size_t(n))
        assert buf.raw[off:off + n] == model[a:a + n] and not any(buf.raw[off + n:])
    assert peek(board, RAM + 0x1234500, 256) == model


def test_terminal(board, tmp_path):
    exe = tmp_path / "rv64host"
    subprocess.run(["gcc", "-O2", "-o", exe, HOST / "rv64host.c", HOST / "platform_arm.c"], check=True)
    poke(board, REGS, (0x52563634).to_bytes(4, "little"))
    poke(board, REGS + 0x10, (3).to_bytes(4, "little"))         # STATUS: memory works, running
    poke(board, REGS + 0x24, (100).to_bytes(4, "little"))       # room for input
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(exe, ["rv64host", "attach", "--no-disk"])
    out = b""

    def read(seconds: float) -> None:
        nonlocal out
        end = time.time() + seconds
        while time.time() < end:
            if select.select([fd], [], [], 0.05)[0]:
                try:
                    out += os.read(fd, 1000)
                except OSError:
                    return

    read(0.5)
    os.write(fd, b"\x03")                                       # Ctrl-C goes to the processor, doesn't end the program
    read(0.3)
    assert peek(board, REGS + 0x24, 1) == b"\x03" and os.waitpid(pid, os.WNOHANG) == (0, 0), out
    os.write(fd, b"\x1d")                                       # Ctrl-]
    read(0.5)
    assert os.waitpid(pid, 0)[1] == 0, out
    assert peek(board, REGS + 0x0C, 1)[0] & 1, "leaving must not stop the processor"


DMA = """
import ctypes, mmap, os, random, sys
lib, f, fault = ctypes.CDLL(sys.argv[1]), open(sys.argv[2], "r+b"), int(sys.argv[3])
m = mmap.mmap(f.fileno(), 0)                                    # all of "physical memory"
start = ctypes.addressof(ctypes.c_char.from_buffer(m))
assert lib.main(2, (ctypes.c_char_p * 2)(b"rv64host", b"status")) == 1
lib.standin_start(ctypes.c_void_p(start), fault if fault != 5 else 0)
assert lib.mem_dma(1) == 0
rng, base, size = random.Random(fault), 0x81000000, 1 << 20
ram = 0x4_8000_0000 + 0x1000000
model = bytearray(size)
for i in range(300):
    if i == 100 and fault == 5:                                 # after the first copies only the end is compared
        lib.standin_fault(5)
    n = rng.choice([rng.randrange(300), rng.randrange(5000), rng.randrange(size)]) if i % 20 else size
    a = rng.randrange(size - n + 1)
    if rng.randrange(2) or not i:
        data = rng.randbytes(n)
        lib.mem_wr(ctypes.c_uint32(base + a), data, ctypes.c_size_t(n))
        model[a:a + n] = data
        assert m[ram + a:ram + a + n] == data, (i, a, n)
    else:
        buf = ctypes.create_string_buffer(n + 16)
        off = rng.randrange(8)
        lib.mem_rd(ctypes.c_uint32(base + a), ctypes.byref(buf, off), ctypes.c_size_t(n))
        assert buf.raw[off:off + n] == model[a:a + n], (i, a, n)
        assert not any(buf.raw[:off]) and not any(buf.raw[off + n:])
assert m[ram:ram + size] == model
assert lib.standin_bad() == 0 or fault == 4                     # (it may change a register after the check)
copies = lib.standin_copies()
assert copies > 300 if fault == 0 else copies < 200, copies
lib.standin_stop()
os._exit(0)
"""


@pytest.mark.parametrize("fault,says", [(0, ""), (1, "error 0x200"), (2, "doesn't end"), (3, "isn't there"), (4, "0x"), (5, "isn't there")])
def test_dma(board, tmp_path, fault, says):
    """Copies by the DMA engine, and whatever goes wrong with it: the data is right, and from then on the ARM copies."""
    so = tmp_path / "host.so"
    subprocess.run(["gcc", "-O2", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC", "-pthread", "-o", so, HOST / "rv64host.c", HOST / "platform_arm.c",
                    Path(__file__).with_name("zdma_standin.c")], check=True)
    os.truncate(board, 0x5_0000_0000)
    r = subprocess.run([sys.executable, "-c", DMA, str(so), str(board), str(fault)], capture_output=True, text=True, timeout=120)
    assert r.returncode == 0, r.stderr
    assert r.stderr.count("no DMA") == (fault != 0) and says in r.stderr, r.stderr


@pytest.mark.parametrize("line", ["works", "dead", "none"])
def test_interrupt(board, tmp_path, line, monkeypatch):
    """Console output that appears while the program sleeps: by interrupt, and without one that works. A socket plays UIO."""
    exe = tmp_path / "rv64host"
    subprocess.run(["gcc", "-O2", "-o", exe, HOST / "rv64host.c", HOST / "platform_arm.c"], check=True)
    for a, v in ((0, 0x52563634), (0x10, 3), (0x24, 100)):
        poke(board, REGS + a, v.to_bytes(4, "little"))
    ours, theirs = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    ours.settimeout(5)
    if line != "none":
        monkeypatch.setenv("RV64HOST_UIO", str(theirs.fileno()))
    p = subprocess.Popen([exe, "attach", "--no-disk", "-v"], stdin=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=[theirs.fileno()])
    try:
        if line != "none":
            assert ours.recv(4) == b"\1\0\0\0"                 # it lets the interrupt through and sleeps
            assert peek(board, REGS + 0x2C, 4) == b"\x03\x0f\0\0"
        else:
            time.sleep(0.2)
        t = time.time()
        poke(board, REGS + 0x10, (1).to_bytes(4, "little"))     # (STATUS: it can be stopped)
        poke(board, REGS + 0x18, (1).to_bytes(4, "little"))     # the processor ends with 1
        poke(board, REGS + 0x14, (2).to_bytes(4, "little"))
        if line == "works":
            ours.send(b"\1\0\0\0")
        err = p.communicate(timeout=5)[1]
        assert p.returncode == 0 and b"switched itself off" in err, err
        assert time.time() - t < 2
        assert (b"1 interrupts" in err) == (line == "works"), err
    finally:
        p.kill()
