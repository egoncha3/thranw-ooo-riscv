#!/usr/bin/env bash
# What the kernel spends on Ubuntu, by cause: scripts/profile/kernel.sh NAME IMAGE.HEX [inorder|ooo]      (about 15 to 35 min)
# First linux/ubuntu.sh (HARTS=2 for the SMP kernel; the simulated machine has one processor, so for this the SMP kernel needs to be packed with
# the device tree for one: linux/pack.py, see README). Then compare two profiles:
#   python3 scripts/profile/kernel.py build/prof/A.txt System.map build/prof/B.txt System.map
set -euo pipefail
cd "$(dirname "$0")/../.."
name=$1; image=$2; core=${3:-inorder}; d=build/prof/sim_$core; mkdir -p build/prof
[ "$core" = ooo ] && o="-GOOO=1 -GBP_CKPTS=32" || o="-GOOO=0 -GBP_CKPTS=16"
verilator -cc --exe --build --build-jobs 4 -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style -CFLAGS "-O3 -march=native -DITRACE -I$PWD/scripts/profile" \
    --top-module rv64_soc -GRAM_ADDR_WIDTH=26 $o -GL2_KB="${L2_KB:-512}" -Mdir "$d" $(make -s --no-print-directory print-rtl) "$PWD/linux/sim_main.cpp" > "$d.log" 2>&1
"$d/Vrv64_soc" +hex="$image" +max=900000000 +prof="build/prof/$name.txt" \
    '+type=for i in 1 2 3 4 5 6 7 8 9 10; do /bin/true; done; ls -lR /usr/lib | wc -l; ls -lR /usr/share | sort | md5sum\nperl -e "syscall(142, 0xfee1dead, 672274793, 0x4321fedc, 0)"\n' | tee "build/prof/$name.log"
