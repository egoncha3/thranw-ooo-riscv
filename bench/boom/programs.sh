#!/bin/bash
# Builds the programs of the comparison -> build/boom/prog/<name>_<gc|zb>.hex. The same files run on every core.
# gc: rv64gc, what BOOM and we both have. zb: with Zba, Zbb, Zbs, which BOOM v3 lacks (ours only).
# benchw, branchbenchw: 20 runs before the measured one instead of 1
# mem: bench/membench.c as it is (streams of 16 KiB in arrays of 64 KiB). membig: 8 times that, 1.5 MiB in all
set -euo pipefail
cd "$(dirname "$0")/../.."; o=build/boom/prog; mkdir -p $o; cm=build/coremark/coremark; dh=third_party/riscv-tests/benchmarks
[ -d $cm ] || git clone -q --depth 1 https://github.com/eembc/coremark $cm
[ -d $dh ] || scripts/fetch_suites.sh
python3 - $cm build/coremark/ee_printf.c <<'P'
import re, sys
t = open(sys.argv[1] + "/barebones/ee_printf.c").read()
open(sys.argv[2], "w").write(re.sub(r"void\s+uart_send_char\(char c\)\s*\{.*?\n\}", "void uart_send_char(char c);", t, count=1, flags=re.S))
P
cmf="-O3 -funroll-loops -finline-functions --param max-inline-insns-auto=20 -falign-functions=8 -falign-jumps=8 -falign-loops=8"
runs=${DHRY_RUNS:-1000}
sed "s/#define NUMBER_OF_RUNS.*/#define NUMBER_OF_RUNS DHRY_RUNS/" $dh/dhrystone/dhrystone.h > $o/dhrystone.h
cp $dh/dhrystone/dhrystone*.c $o/
mkdir -p $o/inc; echo 'int printf(const char *, ...);' > $o/inc/stdio.h      # there is no C library
echo '#include <stddef.h>
char *strcpy(char *, const char *); int strcmp(const char *, const char *); void *memcpy(void *, const void *, size_t);' > $o/inc/string.h
echo '#define alloca __builtin_alloca' > $o/inc/alloca.h
for x in gc:rv64gc_zicsr zb:rv64gc_zba_zbb_zbs_zicsr; do
    n=${x%%:*}
    cc() { local out=$1; shift; ${RISCV_PREFIX:-riscv64-unknown-elf-}gcc -march=${x#*:} -mabi=lp64d -ffreestanding -fno-builtin -nostdlib \
        -mcmodel=medany -static -Wl,--no-relax -Tsw/link.ld bench/crt0.S "$@" -lgcc -o $o/${out}_$n.elf; }
    for it in 4 64; do      # coremark: 64 iterations are a valid run; 4 for a quick one
        cc coremark$it $cmf -DITERATIONS=$it -DFLAGS_STR="\"$cmf\"" -Ibench/coremark -I$cm $cm/core_*.c bench/coremark/core_portme.c build/coremark/ee_printf.c
    done
    for b in bench branchbench membench; do cc ${b/membench/mem} -O2 -msmall-data-limit=0 bench/$b.c; done
    for b in bench branchbench; do cc ${b}w -O2 -msmall-data-limit=0 -DWARM=20 bench/$b.c; done
    cc membig -O2 -msmall-data-limit=0 -DN=65536 -DM=16384 bench/membench.c
    cc dhrystone -O2 -std=gnu99 -fno-common -fno-tree-loop-distribute-patterns -Wno-implicit-int -Wno-implicit-function-declaration \
        -DDHRY_RUNS=$runs -I$o -I$o/inc -I$dh/common -I$dh/../env $o/dhrystone.c $o/dhrystone_main.c bench/boom/dhry_shim.c
done 2> $o/gcc.log || { grep error $o/gcc.log; exit 1; }
for f in $o/*.elf; do PYTHONPATH=tests/common python3 -c "import sys, toolchain; from pathlib import Path; p = Path(sys.argv[1])
toolchain.image_to_hex(toolchain.elf_to_image(p), p.with_suffix('.hex'))" $f; done
ls $o/*.hex | wc -l; (cd $o && sha256sum *.hex > SHA256)
