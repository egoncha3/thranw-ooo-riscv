#!/usr/bin/env python3
"""pack.py OUT.hex ADDR FILE [ADDR FILE ...]: a $readmemh image, 64-bit words, for RAM at 0x8000_0000."""
import sys

BASE = 0x8000_0000
out, *parts = sys.argv[1:]
end = 0
with open(out, "w") as f:
    for addr, name in sorted(zip((int(a, 0) for a in parts[::2]), parts[1::2])):
        data = open(name, "rb").read()
        assert addr % 8 == 0 and addr >= end, f"{name} at {addr:#x} overlaps the part before it (ends {end:#x})"
        end = addr + len(data)
        print(f"{name}: {addr:#x} - {end:#x}")
        data += bytes(-len(data) % 8)
        f.write(f"@{(addr - BASE) // 8:x}\n")
        f.writelines(f"{int.from_bytes(data[i:i + 8], 'little'):016x}\n" for i in range(0, len(data), 8))
