"""Records what the in-order core does in the Ubuntu run, for the models in scripts/dpfmodel and scripts/tlbmodel:

    python3 scripts/record.py data|tlb OUTPUT [arguments for scripts/measure_ubuntu.sh, e.g. -GL2_KB=256]

A copy of rtl/ in build/record gets a few lines that write the file. FROM=user counts instructions from the first program on;
the tlb trace starts there in any case. 200 MB for data, 12 to 25 minutes."""
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CODE = {
    "data": r"""
  // data trace: {pc, address | 1 store | 2 other, cycle, instructions so far}
  int dtf; logic [31:0] dt_c, dt_n;
  initial dtf = $fopen("@OUT@", "wb");
  always @(posedge clk) if (!rst_n) begin dt_c <= 0; dt_n <= 0; end else begin
    dt_c <= dt_c + 1; dt_n <= dt_n + 32'(retire_valid) + 32'(retire_valid1);
    if (!mem_stall && ((m1a_valid && (m1a_mem_re || m1a_mem_we)) || m1a_ptw) && !(m1a_valid && m1a_fencei) &&
        m1a_result[31] && m1a_result[31:28] != 4'hF)
      $fwrite(dtf, "%u%u%u%u", m1a_ptw ? 32'd0 : m1a_pc[31:0], {m1a_result[31:2], m1a_ptw || m1a_nc || m1a_amo || m1a_cbo != 0, m1a_mem_we && !m1a_ptw}, dt_c, dt_n);
  end
""",
    "tlb": r"""
  // {kind, value}, 32 + 32 bits. 0 fetch page, 1 load page, 2 store page, 3 satp write (value), 4 SFENCE.VMA all, 5 SFENCE.VMA with an address (its page),
  // 6 walk done: level << 27 | page, 7 instructions so far (every flush), 8 PTE read (its address), 9 an ASID given
  int tt; logic on; logic [26:0] lastp; logic [31:0] ti;
  initial tt = $fopen("@OUT@", "wb");
  always @(posedge clk) if (!rst_n) begin on <= 0; lastp <= '1; ti <= 0; end else begin
    ti <= ti + 32'(retire_valid) + 32'(retire_valid1);
    if (commit0 && priv == PRV_U) on <= 1;
    if (on) begin
      if (commit0 && itrans && ex0_pc[38:12] != lastp) begin $fwrite(tt, "%u%u", 32'd0, 32'(ex0_pc[38:12])); lastp <= ex0_pc[38:12]; end
      if (commit0 && ex0_mem && dtrans && !ex0_fence) $fwrite(tt, "%u%u", ex0_mem_we ? 32'd2 : 32'd1, 32'(mem_va[38:12]));
      if (satp_take) $fwrite(tt, "%u%u", 32'd3, 32'(ex0_rs1_val[19:0]));
      if (sfence_take) begin $fwrite(tt, "%u%u", ex0_inst[19:15] == 0 ? 32'd4 : 32'd5, 32'(ex0_rs1_val[38:12])); if (ex0_inst[24:20] != 0) $fwrite(tt, "%u%u", 32'd9, 32'd0); end
      if (tlb_flush) $fwrite(tt, "%u%u", 32'd7, ti);
      if (ptw_done && ptw_fault == 0) $fwrite(tt, "%u%u", 32'd6, {3'b0, ptw_fill_level, ptw_fill_vpn});
      if (ptw_mem_req && ptw_mem_ack) $fwrite(tt, "%u%u", 32'd8, ptw_mem_addr);
    end
  end
""",
}
kind, out = sys.argv[1], Path(sys.argv[2]).resolve()
rtl = ROOT / "build" / "record" / "rtl"
shutil.rmtree(rtl, ignore_errors=True)
shutil.copytree(ROOT / "rtl", rtl)
core = rtl / "rv64_core.sv"
text = core.read_text()
end = text.rindex("endmodule")
core.write_text(text[:end] + CODE[kind].replace("@OUT@", str(out)) + text[end:])
subprocess.run([ROOT / "scripts" / "measure_ubuntu.sh", f"record_{kind}", "inorder", *sys.argv[3:]], check=True, env=dict(os.environ, RTL=str(rtl)))
