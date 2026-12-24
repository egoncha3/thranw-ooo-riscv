#!/bin/bash
# Builds the fast simulator: linux/sim.sh [inorder|ooo]  ->  build/linux/sim_<core>/Vrv64_soc
# L2_KB: a second-level cache of so many KiB (default 0: none)
# RAM_ADDR_WIDTH: log2 of the RAM in doublewords (23: 64 MiB; Ubuntu needs 26: 512 MiB)
set -euo pipefail
cd "$(dirname "$0")/.."
core=${1:-inorder}; out=${LINUX_BUILD:-build/linux}/sim_$core
mkdir -p "$out"
rtl=$(make -s --no-print-directory print-rtl)
verilator -cc --exe --build --build-jobs "${JOBS:-0}" -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style \
    -CFLAGS "-O3 -march=native" --top-module rv64_soc -GRAM_ADDR_WIDTH=${RAM_ADDR_WIDTH:-23} -GOOO=$([ "$core" = ooo ] && echo 1 || echo 0) \
    -GBP_CKPTS=$([ "$core" = ooo ] && echo 32 || echo 16) -GL2_KB=${L2_KB:-0} -Mdir "$out" $rtl "$PWD/linux/sim_main.cpp"
echo "$out/Vrv64_soc"
