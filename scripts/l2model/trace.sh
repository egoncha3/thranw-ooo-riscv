#!/bin/bash
# Records what reaches the RAM in the Ubuntu run (scripts/measure_ubuntu.sh), for l2model:
#
#   scripts/l2model/trace.sh NAME [inorder|ooo]     -> build/measure/NAME/trace (12 minutes, 60 MB)
#   g++ -O2 -o build/l2model scripts/l2model/model.cpp && build/l2model build/measure/NAME/trace
#
# A line per burst: R or W, AXI ID, beats, address (all hexadecimal). A copy of rtl/ gets the $fwrite.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$PWD/build/measure/$1; mkdir -p "$out"; rm -rf "$out/rtl"; cp -r rtl "$out/rtl"
python3 - "$out" <<'P'
import sys
f = sys.argv[1] + "/rtl/rv64_axi_mem_sim.sv"
s = open(f).read()
i = s.rindex("endmodule")
open(f, "w").write(s[:i] + f'''  int tf;
  initial tf = $fopen("{sys.argv[1]}/trace", "w");
  always @(posedge clk) if (rst_n) begin
    if (s_awvalid && s_awready) $fwrite(tf, "W 0 %x %x\\n", s_awlen, s_awaddr);
    if (s_arvalid && s_arready) $fwrite(tf, "R %x %x %x\\n", s_arid, s_arlen, s_araddr);
  end
endmodule
''')
P
RTL=$out/rtl scripts/measure_ubuntu.sh "$1" "${2:-ooo}"
wc -l "$out/trace"
