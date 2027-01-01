#!/bin/bash
# Where the commit slots go (slots.sv): scripts/profile/run.sh user|boot|coremark|bench|branchbench|membench ...
# user: 45 million instructions of Ubuntu from the first program on (25 minutes); boot: the first 45 million.
# Out of order (CORE=inorder: slots_inorder.sv), second-level cache of L2_KB=512, memory MEM=30 cycles away; ARGS: more Verilator arguments; RTL=dir: another
# rtl/; NAME: build/slots/NAME holds the simulator and the results.
set -euo pipefail
cd "$(dirname "$0")/../.."; out=$PWD/build/slots/${NAME:-now}; mkdir -p "$out"
core=${CORE:-ooo}; [ "$core" = ooo ] && probe=slots || probe=slots_inorder
src=$(make -s --no-print-directory print-rtl); [ -z "${RTL:-}" ] || src=$(echo "$src" | sed "s#\(^\| \)rtl/#\1$RTL/#g")
verilator -cc --exe --build --build-jobs 4 -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style -CFLAGS "-O3 -march=native" \
    --top-module rv64_soc -GRAM_ADDR_WIDTH=26 -GOOO=$([ "$core" = ooo ] && echo 1 || echo 0) -GBP_CKPTS=$([ "$core" = ooo ] && echo 32 || echo 16) -GL2_KB="${L2_KB:-512}" ${ARGS:-} -Mdir "$out/sim" $src scripts/profile/$probe.sv \
    "$PWD/linux/sim_main.cpp" > "$out/build.log" 2>&1 || { grep -m5 %Error "$out/build.log"; exit 1; }
isa=${ISA:-rv64imac_zba_zbb_zbs}; ub="+hex=${LINUX_BUILD:-$PWD/build/linux}/ubuntu/image.hex"
ty="+type=ls /\nperl -e 'print 4*atan2(1,1), chr(10)'\ndpkg -l | grep -c ^ii; apt --version\n"
for t in "$@"; do
    case $t in
        user) a=("$ub" +insts=45000000 +from=user +slots_user "$ty");;
        boot) a=("$ub" +insts=45000000 "$ty");;
        coremark) a=("+hex=build/coremark/rv64gc.hex");;
        *) a=("+hex=build/bench/$isa/$t/bench.hex");;
    esac
    (cd "$PWD"; "$out/sim/Vrv64_soc" "${a[@]}" +max=400000000 +mem_maxlat=0 "+mem_minlat=${MEM:-30}" > "$out/$t.log" 2> "$out/$t.err" || true
     grep -a "^SLOT\|^SQF\|^CYCLES\|^EVENT\|^---" "$out/$t.log" > "$out/$t.txt"; echo "$t: $(grep -a '^---' "$out/$t.txt" | tail -1)") &
done; wait
