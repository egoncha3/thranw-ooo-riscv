// rv64_decode_tb.sv - test wrapper: decoder + immediate generator

module rv64_decode_tb (
  input  logic [31:0] inst,
  output logic [7:0]  alu_op,
  output logic [1:0]  src_a,
  output logic        src_b,
  output logic        reg_we,
  output logic [1:0]  wb_sel,
  output logic        mem_re,
  output logic        mem_we,
  output logic        branch,
  output logic        jal,
  output logic        jalr,
  output logic        uses_rs1,
  output logic        uses_rs2,
  output logic        muldiv,
  output logic        word,
  output logic        csr,
  output logic        ecall,
  output logic        ebreak,
  output logic        mret,
  output logic        sret,
  output logic        wfi,
  output logic        sfence,
  output logic        fencei,
  output logic        amo,
  output logic        cbo,
  output logic        fence,
  output logic        pipe1_ok,
  output logic        illegal,
  output logic [63:0] imm
);

  logic [2:0] imm_fmt;

  rv64_decoder u_dec (
    .inst, .alu_op, .src_a, .src_b, .imm_fmt, .reg_we, .wb_sel, .mem_re,
    .mem_we, .branch, .jal, .jalr, .muldiv, .word, .csr, .ecall, .ebreak, .mret, .sret,
    .wfi, .sfence, .fencei, .amo, .cbo, .fence,
    .uses_rs1, .uses_rs2, .pipe1_ok, .illegal
  );

  rv64_imm_gen u_imm (.inst, .fmt(imm_fmt), .imm);

endmodule
