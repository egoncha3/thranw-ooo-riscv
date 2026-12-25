#!/bin/bash
# Cycles of the small programs on the fast simulator, about a minute: scripts/quick.sh NAME [inorder|ooo] [verilator arguments]
#
# bench, branchbench, membench (30-cycle memory) and CoreMark (12 iterations), as whole programs, to compare
# versions before the real measurements (make bench, bench/coremark/run.sh). build/quick/NAME keeps the simulator.
# Needs the programs: `make bench` and bench/coremark/run.sh once.
set -euo pipefail
cd "$(dirname "$0")/.."; name=$1; core=${2:-ooo}; shift; [ $# -gt 0 ] && shift
out=build/quick/$name; mkdir -p "$out"; b=${BENCH:-build/bench}/rv64imac_zba_zbb_zbs
src=$(make -s --no-print-directory print-rtl); [ -z "${RTL:-}" ] || src=$(echo "$src" | sed "s#\(^\| \)rtl/#\1$RTL/#g")
verilator -cc --exe --build --build-jobs "${JOBS:-3}" -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style -CFLAGS "-O2 -march=native" \
    --top-module rv64_soc -GRAM_ADDR_WIDTH=23 -GOOO=$([ "$core" = ooo ] && echo 1 || echo 0) "$@" -Mdir "$out" $src "$PWD/linux/sim_main.cpp" > "$out/build.log" 2>&1 || { tail -20 "$out/build.log"; exit 1; }
run() { printf '%s\n' "$1 $("$out/Vrv64_soc" "+hex=$2" +max=30000000 "+mem_minlat=$3" | grep -a '^---')" > "$out/$1.txt"; }
run bench "$b/bench/bench.hex" 0 & run branchbench "$b/branchbench/bench.hex" 0 & run membench "$b/membench/bench.hex" 30 &
[ ! -f "${COREMARK:-build/coremark}/rv64gc.hex" ] || run coremark "${COREMARK:-build/coremark}/rv64gc.hex" 0 & wait
for p in bench branchbench membench coremark; do [ ! -f "$out/$p.txt" ] || sed -E "s/^([a-z]+) --- (.*) after ([0-9]+) cycles.*, ([0-9]+) mispredicts.*/\1 \3 (\4 wrong) \2;/; s/ TOHOST: 1;/;/" "$out/$p.txt" | tr "\n" " "; done; echo
