#!/bin/bash
# Instruction traces of the out-of-order core for model.cpp: scripts/widthmodel/trace.sh coremark|bench|branchbench|membench|ubuntu ...
# ubuntu is the kernel booting (what scripts/measure_ubuntu.sh runs); user: 45 million instructions from the first one in
# user mode on. RTL=dir takes another rtl/ (the model's F_MISS come from it).
# One trace per program in build/widthmodel_traces (24 bytes per instruction; ubuntu, 45 million: 1.1 GB, 12 minutes).
set -euo pipefail
cd "$(dirname "$0")/../.."; here=$PWD/scripts/widthmodel; out=$PWD/build/widthmodel_traces; mkdir -p "$out"
g++ -O2 -march=native -std=c++17 -Wno-misleading-indentation -o build/widthmodel "$here/model.cpp"
sim() {                                                                  # name, verilator arguments
    [ -x "$out/$1/Vrv64_soc" ] || verilator -cc --exe --build --build-jobs 4 -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style \
        -CFLAGS "-O3 -march=native -DITRACE -I$here" --top-module rv64_soc -GOOO=1 -GBP_CKPTS=32 "${@:2}" -Mdir "$out/$1" \
        "$here/trace.vlt" $(make -s --no-print-directory print-rtl | sed "s#\(^\| \)rtl/#\1${RTL:-rtl}/#g") "$PWD/linux/sim_main.cpp" > "$out/$1.log" 2>&1
}
for t in "$@"; do case $t in
    coremark)    sim small -GRAM_ADDR_WIDTH=23
        ITRACE_FILE=$out/coremark.itr "$out/small/Vrv64_soc" "+hex=build/coremark/rv64gc.hex" +max=100000000 > "$out/coremark.out" ;;
    ubuntu)      sim big -GRAM_ADDR_WIDTH=26 -GL2_KB=256
        ITRACE_FILE=$out/ubuntu.itr "$out/big/Vrv64_soc" "+hex=build/linux/ubuntu/image.hex" +max=400000000 "+insts=${INSTS:-45000000}" +mem_maxlat=0 +mem_minlat=30 \
        "+type=ls /\nperl -e 'print 4*atan2(1,1), chr(10)'\ndpkg -l | grep -c ^ii; apt --version\n" > "$out/ubuntu.out" 2>&1 || true ;;
    user)        sim big -GRAM_ADDR_WIDTH=26 -GL2_KB=256
        ITRACE_USER=1 ITRACE_N=${INSTS:-45000000} ITRACE_FILE=$out/user.itr "$out/big/Vrv64_soc" "+hex=build/linux/ubuntu/image.hex" +max=2000000000 +mem_maxlat=0 +mem_minlat=30 \
        "+type=ls /\nperl -e 'print 4*atan2(1,1), chr(10)'\ndpkg -l | grep -c ^ii; apt --version\n" > "$out/user.out" 2>&1 || true ;;
    membench)    sim small -GRAM_ADDR_WIDTH=23
        ITRACE_FILE=$out/membench.itr "$out/small/Vrv64_soc" "+hex=build/bench/rv64imac_zba_zbb_zbs/membench/bench.hex" +max=9000000 +mem_minlat=30 > "$out/membench.out" ;;
    *)           sim small -GRAM_ADDR_WIDTH=23
        ITRACE_FILE=$out/$t.itr "$out/small/Vrv64_soc" "+hex=build/bench/rv64imac_zba_zbb_zbs/$t/bench.hex" +max=9000000 > "$out/$t.out" ;;
esac; done
