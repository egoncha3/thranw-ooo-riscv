#!/usr/bin/env python3
"""A device tree for one hart in, the same for N harts out: linux/smp-dts.py 2 < one.dts > two.dts

Copies the node cpu@0 (so every hart has the same extensions) and gives CLINT and PLIC the interrupts of all harts, in the order of
rv64_clint and rv64_plic: software and timer interrupt per hart; PLIC contexts M0, S0, M1, S1, ...
"""
import re
import sys

n, s = int(sys.argv[1]), sys.stdin.read()
cpu = re.search(r"\t\tcpu@0 \{.*?\n\t\t\};\n", s, re.S)[0]
copies = "".join("\n" + cpu.replace("cpu@0", f"cpu@{h:x}").replace("reg = <0>", f"reg = <{h}>").replace("intc:", f"intc{h}:") for h in range(1, n))
s = s.replace(cpu, cpu + copies)


def all_harts(m):
    return "interrupts-extended = " + ", ".join(m[1].replace("&intc", f"&intc{h or ''}") for h in range(n)) + ";"


s, found = re.subn(r"interrupts-extended = (<&intc \d+>, <&intc \d+>);", all_harts, s)
assert found == 2, "CLINT and PLIC expected"
sys.stdout.write(s)
