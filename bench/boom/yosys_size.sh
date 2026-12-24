#!/bin/bash
# LUTs by Yosys (UltraScale+), the same way for both: bench/boom/yosys_size.sh medium|large|mega|ours ... Slower and
# larger than Vivado's; only for comparing. -> build/boom/size_<name>.txt
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd); w=$root/build/boom; cd "$root"
export PATH=$PATH:$root/build/tools/oss-cad-suite/bin
for s in "$@"; do
    if [ "$s" = ours ]; then
        python3 -c "import sys; sys.path.insert(0, 'fpga'); import synth; print(*[f for f in synth.prepare_sources()])" > "$w/ours.f"
        read="read_verilog -sv $(cat "$w/ours.f"); chparam -set OOO 1 -set FPU 1 rv64_fpga_top; hierarchy -top rv64_fpga_top"
    else
        mkdir -p "$w/tile"; tar xzf fpga/vivado/boom/boom_$s.tar.gz -C "$w/tile"
        read="read_verilog -sv -DSYNTHESIS $(ls $w/tile/boom_$s/*.sv | tr '\n' ' '); hierarchy -top BoomTile"
    fi
    yosys -Q -q -l "$w/yosys_$s.log" -p "$read; synth_xilinx -family xcup -noiopad; tee -q -o $w/size_$s.txt stat -tech xilinx"
    echo "$s: $(grep -i 'estimated number of LCs' "$w/size_$s.txt" | tail -1)"
done
