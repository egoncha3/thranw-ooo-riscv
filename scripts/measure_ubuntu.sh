#!/bin/bash
# Cycles for the first 45 million instructions of an Ubuntu session (all of them the kernel starting; FROM=user:
# from the first program on, about an hour), with 30 cycles before each read
# reaches the bus: the README's "real programs". scripts/measure_ubuntu.sh NAME [inorder|ooo] [verilator args]
#
# TOP=rv64_coh_tb: the out-of-order core behind rv64_hub beside a second D$ that does nothing (docs/two-cores.md).
# MEM=60: another latency. L2: scripts/measure_ubuntu.sh NAME ooo -GL2_KB=256
# TRACE=file also records the control flow for scripts/bpmodel (24 bytes per branch or jump: 200 MB).
# NAME: build/measure/NAME holds the simulator and the log, so several versions can be compared (RTL=dir takes
# another rtl/). About 10 minutes for a run, on one CPU. Needs build/linux/ubuntu/image.hex: linux/ubuntu.sh (once, 20 minutes).
# The numbers of the first 10 million instructions differ from run to run of changed RTL, as timer interrupts
# fall elsewhere: trust the total, not a detail.
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1; core=${2:-ooo}; shift; [ $# -gt 0 ] && shift
out=$PWD/build/measure/$name; mkdir -p "$out"; image=${LINUX_BUILD:-$PWD/build/linux}/ubuntu/image.hex
src=$(make -s --no-print-directory print-rtl); [ -z "${RTL:-}" ] || src=$(echo "$src" | sed "s#\(^\| \)rtl/#\1$RTL/#g")
[ "${TOP:-rv64_soc}" = rv64_soc ] || src="$src $PWD/tests/unit/hdl/$TOP.sv"
both="-GOOO=$([ "$core" = ooo ] && echo 1 || echo 0) -GBP_CKPTS=$([ "$core" = ooo ] && echo 32 || echo 16)"
[ "${TOP:-rv64_soc}" = rv64_soc ] || both=
verilator -cc --exe --build --build-jobs 2 -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style \
    -CFLAGS "-O3 -march=native" --prefix Vrv64_soc --top-module "${TOP:-rv64_soc}" -GRAM_ADDR_WIDTH=26 \
    $both "$@" -Mdir "$out/sim" $src "$PWD/linux/sim_main.cpp" > "$out/build.log" 2>&1
"$out/sim/Vrv64_soc" "+hex=$image" +max=400000000 "+insts=${INSTS:-45000000}" ${FROM:++from=$FROM} ${TRACE:++trace=$TRACE} +mem_maxlat=0 "+mem_minlat=${MEM:-30}" \
    "+type=ls /\nperl -e 'print 4*atan2(1,1), chr(10)'\ndpkg -l | grep -c ^ii; apt --version\n" > "$out/log" 2> "$out/progress" || true
echo "$name: $(grep -a '^---' "$out/log")"
