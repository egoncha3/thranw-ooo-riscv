"""The ARM's program outside the simulator (platform_arm.c): memory copies on a file in place of /dev/mem, and the terminal.
What it does with a processor behind it is tested in the simulator: linux/board_sim.sh."""
import ctypes
import os
import pty
import random
import select
import subprocess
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
