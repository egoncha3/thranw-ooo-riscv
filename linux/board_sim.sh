#!/bin/bash
# Builds the board's simulator with the ARM's program in it: linux/board_sim.sh [ooo|inorder] -> build/linux/board_<core>/Vrv64_board_sim
# RAM_ADDR_WIDTH: log2 of the RAM in doublewords (default 24: 128 MiB)
set -euo pipefail
cd "$(dirname "$0")/.."
core=${1:-ooo}; out=${LINUX_BUILD:-build/linux}/board_$core
mkdir -p "$out"; out=$(realpath --relative-to="$PWD" "$out")
gcc -O2 -Wall -Wextra -c fpga/rfsoc4x2/host/rv64host.c -o "$out/rv64host_c.o"
verilator -cc --exe --savable --build --build-jobs "${JOBS:-0}" -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style --assert \
    -CFLAGS "-O3 -march=native" --top-module rv64_board_sim -GRAM_ADDR_WIDTH=${RAM_ADDR_WIDTH:-24} -GL2_KB=${L2_KB:-256} \
    -GOOO=$([ "$core" = ooo ] && echo 1 || echo 0) -Mdir "$out" \
    $(make -s --no-print-directory print-board) "$PWD/linux/board_sim.cpp" "$PWD/$out/rv64host_c.o"
echo "$out/Vrv64_board_sim"
