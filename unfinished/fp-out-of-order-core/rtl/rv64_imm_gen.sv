// rv64_imm_gen.sv - immediate extraction / sign extension to 64 bits

module rv64_imm_gen
  import rv64_pkg::*;
(
  /* verilator lint_off UNUSEDSIGNAL */   // opcode bits not needed
  input  logic [31:0] inst,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [2:0]  fmt,
  output logic [63:0] imm
);

  always_comb begin
    case (fmt)
      IMM_I:   imm = {{52{inst[31]}}, inst[31:20]};
      IMM_S:   imm = {{52{inst[31]}}, inst[31:25], inst[11:7]};
      IMM_B:   imm = {{51{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
      IMM_U:   imm = {{32{inst[31]}}, inst[31:12], 12'b0};
      IMM_J:   imm = {{43{inst[31]}}, inst[31], inst[19:12], inst[20], inst[30:21], 1'b0};
      default: imm = 64'b0;
    endcase
  end

endmodule
