#!/bin/bash
# Builds simulators: bench/boom/sims.sh boom-medium boom-large boom-mega ours ours:DIR ...  -> build/boom/sim_<name>/Vtop
# "ours" is this tree's out-of-order core, "inorder" its in-order core, "ours:DIR" (named after DIR) the out-of-order one of another checkout. L2_KB=256 for all.
# READS=8: the memory behind BOOM takes 8 reads at once instead of 4 (name then ends in _r8). ASSERT=1: BOOM's assertions
set -euo pipefail
[ ! -e "$(dirname "$0")/../../build/tools/env.sh" ] || source "$(dirname "$0")/../../build/tools/env.sh"
root=$(cd "$(dirname "$0")/../.." && pwd); w=$root/build/boom; L2_KB=${L2_KB:-256}; cd "$root"
common=(-cc --exe --build --build-jobs "${JOBS:-4}" -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style
        --prefix Vtop -GRAM_ADDR_WIDTH=20)
boom() {                                                # size, output
    local d=$w/rtl_$1_$L2_KB def=(-DSYNTHESIS)
    [ "${ASSERT:-0}" = 0 ] || def=(--assert -DASSERT_VERBOSE_COND_=1 -DSTOP_COND_=1 -DPRINTF_COND_=0)
    verilator "${common[@]}" "${def[@]}" --output-split 20000 --output-split-cfuncs 2000 -GREADS="${READS:-4}" \
        -CFLAGS "-O2 -march=native" --top-module boom_soc -Mdir "$2" \
        bench/boom/boom_soc.sv rtl/rv64_axi_mem_sim.sv $(find "$d" -name '*.sv' -o -name '*.v') "$root/bench/boom/sim_main.cpp"
}
ours() {                                                # checkout, output, 1: out of order
    cd "$1"
    verilator "${common[@]}" -CFLAGS "-O3 -march=native -DOURS" --top-module rv64_soc -GOOO="$3" $([ "$3" = 0 ] || echo -GBP_CKPTS=32) \
        -GL2_KB="$L2_KB" -Mdir "$2" $(make -s --no-print-directory print-rtl) "$root/bench/boom/sim_main.cpp"
}
for t in "$@"; do
    case $t in
        boom-*) n=$t; [ "${READS:-4}" = 4 ] || n+=_r$READS; [ "${ASSERT:-0}" = 0 ] || n+=_assert; run=(boom "${t#boom-}" "");;
        ours:*) n=ours_$(basename "${t#ours:}"); run=(ours "${t#ours:}" "" 1);;
        inorder) n=ours_inorder; run=(ours "$root" "" 0);;
        *)      n=ours; run=(ours "$root" "" 1);;
    esac
    run[2]=$w/sim_$n
    ("${run[@]}") > "$w/sim_$n.log" 2>&1 || { tail -20 "$w/sim_$n.log"; exit 1; }
    echo "$w/sim_$n/Vtop"
done
