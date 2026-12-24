#!/usr/bin/env python3
"""Loads the bitstream into the programmable logic, on the board, with PYNQ:

    sudo bash -c 'source /etc/profile.d/pynq_venv.sh; python3 load.py rv64.bit'

rv64.hwh must lie beside it: PYNQ takes from it how wide the ARM's ports are and sets them. The design stays
loaded until power-off or the next bitstream. Don't load while rv64host runs.
"""
import sys
from pathlib import Path


def main() -> int:
    bit = Path(sys.argv[1] if len(sys.argv) > 1 else "rv64.bit").resolve()
    for f in (bit, bit.with_suffix(".hwh")):
        if not f.exists():
            print(f"{f} is missing")
            return 1
    from pynq import Overlay  # (only on the board)
    Overlay(str(bit))
    print(f"{bit.name} is loaded. Next: sudo ./rv64host status")
    return 0


if __name__ == "__main__":
    sys.exit(main())
