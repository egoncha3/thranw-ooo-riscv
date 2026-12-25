#!/bin/bash
# CoreMark on both cores, on the fast simulator: bench/coremark/run.sh [inorder|ooo ...]
#
# Prints CoreMark/MHz with and without the Zb* extensions (published scores of other rv64gc
# cores are without). Runs count as valid: more than 10 seconds at the 1 MHz it pretends to have.
# Everything fits into the caches, so this says nothing about memory. Needs linux/sim.sh's
# simulators (built here if missing: remove build/linux/sim_* after a change to rtl/).
set -euo pipefail
cd "$(dirname "$0")/../.."; root=$PWD; w=$root/build/coremark; mkdir -p "$w"
cores=${*:-inorder ooo}; iterations=${ITERATIONS:-80}; pre=${RISCV_PREFIX:-riscv64-unknown-elf-}
flags="-O3 -funroll-loops -finline-functions --param max-inline-insns-auto=20 -falign-functions=8 -falign-jumps=8 -falign-loops=8"
[ -d "$w/coremark" ] || git clone -q --depth 1 https://github.com/eembc/coremark "$w/coremark"
sims=${LINUX_BUILD:-build/linux}
for c in $cores; do [ -x "$sims/sim_$c/Vrv64_soc" ] || linux/sim.sh "$c" > "$w/sim_$c.log" 2>&1; done

# (its uart_send_char is a stub that refuses to compile; ours is in core_portme.c)
python3 - "$w" <<'P'
import re, sys
t = open(sys.argv[1] + "/coremark/barebones/ee_printf.c").read()
t = re.sub(r"void\s+uart_send_char\(char c\)\s*\{.*?\n\}", "void uart_send_char(char c);", t, count=1, flags=re.S)
open(sys.argv[1] + "/ee_printf.c", "w").write(t)
P
for isa in rv64gc rv64gc_zba_zbb_zbs; do
    ${pre}gcc -march=${isa}_zicsr -mabi=lp64d $flags -DITERATIONS=$iterations -DFLAGS_STR="\"$flags\"" \
        -ffreestanding -fno-builtin -nostdlib -mcmodel=medany -static -Wl,--no-relax -Tsw/link.ld \
        -Ibench/coremark -I"$w/coremark" bench/crt0.S "$w"/coremark/core_*.c bench/coremark/core_portme.c \
        "$w/ee_printf.c" -lgcc -o "$w/$isa.elf"
    PYTHONPATH=tests/common python3 -c "import sys, toolchain; from pathlib import Path; p = Path(sys.argv[1])
toolchain.image_to_hex(toolchain.elf_to_image(p), p.with_suffix('.hex'))" "$w/$isa.elf"
    for c in $cores; do "$sims/sim_$c/Vrv64_soc" "+hex=$w/$isa.hex" +max=100000000 > "$w/${isa}_$c.log" & done
done
wait
for c in $cores; do for isa in rv64gc rv64gc_zba_zbb_zbs; do
    f=$w/${isa}_$c.log
    printf '%-8s %-19s ' "$c" "$isa"; grep -a '^cycles' "$f" | awk '{printf "%.2f CoreMark/MHz, IPC %.2f", $6 * 1e6 / $2, $4 / $2}'
    grep -qa 'Correct operation validated' "$f" && echo || echo "   NOT VALID: see $f"
done; done
