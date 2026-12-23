// rv64_rvc_expand.sv - RV64C: expand a 16-bit instruction to its 32-bit form
//
// Every RV64C instruction (C.FLD/C.FSD/C.FLDSP/C.FSDSP are illegal unless FPU = 1)
// maps onto one base instruction, so the rest of the core only ever sees
// 32-bit encodings. RV64-specific forms: C.LD/C.SD/C.LDSP/C.SDSP, C.ADDIW
// (in place of RV32's C.JAL), C.SUBW/C.ADDW, 6-bit shift amounts.
// Illegal / reserved encodings expand to 32'h0000_0000, which the decoder
// rejects as illegal. HINT encodings (e.g. C.ADDI x0, C.LI x0, C.SLLI
// shamt=0) expand to their base-ISA HINTs and execute as no-ops.

module rv64_rvc_expand #(
  parameter logic FPU = 1'b0
)(
  input  logic [15:0] c,
  output logic [31:0] inst
);

  // Base opcodes
  localparam logic [6:0] O_LUI = 7'b0110111, O_JAL = 7'b1101111, O_JALR = 7'b1100111,
                         O_BR  = 7'b1100011, O_LD  = 7'b0000011, O_ST   = 7'b0100011,
                         O_IMM = 7'b0010011, O_OP  = 7'b0110011, O_IMM32 = 7'b0011011,
                         O_OP32 = 7'b0111011, O_FLD = 7'b0000111;

  logic [4:0] rd, rs2, rdp, rs1p, rs2p;
  assign rd   = c[11:7];                   // also rs1 for the full-register forms
  assign rs2  = c[6:2];
  assign rdp  = {2'b01, c[4:2]};           // x8..x15
  assign rs1p = {2'b01, c[9:7]};
  assign rs2p = {2'b01, c[4:2]};

  // Immediates
  logic [11:0] imm6;                       // CI: sign-extended 6-bit
  logic [11:0] uimm_lw;                    // CL/CS word offset
  logic [11:0] uimm_ld;                    // CL/CS doubleword offset
  logic [11:0] uimm_lwsp, uimm_swsp, uimm_ldsp, uimm_sdsp;
  logic [11:0] nzuimm_4spn;
  logic [11:0] nzimm_16sp;
  logic [19:0] nzimm_lui;
  logic [20:0] j_off;
  logic [12:0] b_off;

  assign imm6        = {{7{c[12]}}, c[6:2]};
  assign uimm_lw     = {5'b0, c[5], c[12:10], c[6], 2'b00};
  assign uimm_ld     = {4'b0, c[6:5], c[12:10], 3'b000};
  assign uimm_lwsp   = {4'b0, c[3:2], c[12], c[6:4], 2'b00};
  assign uimm_swsp   = {4'b0, c[8:7], c[12:9], 2'b00};
  assign uimm_ldsp   = {3'b0, c[4:2], c[12], c[6:5], 3'b000};
  assign uimm_sdsp   = {3'b0, c[9:7], c[12:10], 3'b000};
  assign nzuimm_4spn = {2'b0, c[10:7], c[12:11], c[5], c[6], 2'b00};
  assign nzimm_16sp  = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'b0000};
  assign nzimm_lui   = {{14{c[12]}}, c[12], c[6:2]};
  assign j_off       = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
  assign b_off       = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3], 1'b0};

  // Encoders (pure functions of their arguments)
  function automatic logic [31:0] enc_i(input logic [11:0] imm, input logic [4:0] rs1,
                                        input logic [2:0] f3, input logic [4:0] d,
                                        input logic [6:0] op);
    enc_i = {imm, rs1, f3, d, op};
  endfunction

  function automatic logic [31:0] enc_s(input logic [11:0] imm, input logic [4:0] s2,
                                        input logic [4:0] s1, input logic [2:0] f3);
    enc_s = {imm[11:5], s2, s1, f3, imm[4:0], O_ST};
  endfunction

  function automatic logic [31:0] enc_r(input logic [6:0] f7, input logic [4:0] s2,
                                        input logic [4:0] s1, input logic [2:0] f3,
                                        input logic [4:0] d, input logic [6:0] op);
    enc_r = {f7, s2, s1, f3, d, op};
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */      // off[0] is always 0
  function automatic logic [31:0] enc_b(input logic [12:0] off, input logic [4:0] s1,
                                        input logic [2:0] f3);
    enc_b = {off[12], off[10:5], 5'd0, s1, f3, off[4:1], off[11], O_BR};
  endfunction

  function automatic logic [31:0] enc_j(input logic [20:0] off, input logic [4:0] d);
    enc_j = {off[20], off[10:1], off[11], off[19:12], d, O_JAL};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin
    inst = 32'h0000_0000;                    // illegal unless matched below
    case (c[1:0])
      // ------------------------------------------------------------ quadrant 0
      2'b00: begin
        case (c[15:13])
          3'b000: if (nzuimm_4spn != 12'd0)                         // c.addi4spn
                    inst = enc_i(nzuimm_4spn, 5'd2, 3'b000, rdp, O_IMM);
          3'b010: inst = enc_i(uimm_lw, rs1p, 3'b010, rdp, O_LD);   // c.lw
          3'b011: inst = enc_i(uimm_ld, rs1p, 3'b011, rdp, O_LD);   // c.ld
          3'b110: inst = enc_s(uimm_lw, rs2p, rs1p, 3'b010);        // c.sw
          3'b111: inst = enc_s(uimm_ld, rs2p, rs1p, 3'b011);        // c.sd
          3'b001: if (FPU) inst = enc_i(uimm_ld, rs1p, 3'b011, rdp, O_FLD);              // c.fld
          3'b101: if (FPU) inst = enc_s(uimm_ld, rs2p, rs1p, 3'b011) | 32'h4;            // c.fsd
          default: ;                                                // reserved
        endcase
      end

      // ------------------------------------------------------------ quadrant 1
      2'b01: begin
        case (c[15:13])
          3'b000: inst = enc_i(imm6, rd, 3'b000, rd, O_IMM);        // c.addi / c.nop
          3'b001: if (rd != 5'd0) inst = enc_i(imm6, rd, 3'b000, rd, O_IMM32);   // c.addiw
          3'b010: inst = enc_i(imm6, 5'd0, 3'b000, rd, O_IMM);      // c.li
          3'b011: begin
            if (rd == 5'd2) begin                                   // c.addi16sp
              if (nzimm_16sp != 12'd0) inst = enc_i(nzimm_16sp, 5'd2, 3'b000, 5'd2, O_IMM);
            end else if ({c[12], c[6:2]} != 6'd0) begin             // c.lui
              inst = {nzimm_lui, rd, O_LUI};
            end
          end
          3'b100: begin
            case (c[11:10])
              2'b00: inst = enc_i({6'b000000, c[12], c[6:2]}, rs1p, 3'b101, rs1p, O_IMM); // c.srli
              2'b01: inst = enc_i({6'b010000, c[12], c[6:2]}, rs1p, 3'b101, rs1p, O_IMM); // c.srai
              2'b10: inst = enc_i(imm6, rs1p, 3'b111, rs1p, O_IMM);                         // c.andi
              default: begin
                if (!c[12]) begin
                  case (c[6:5])
                    2'b00: inst = enc_r(7'b0100000, rs2p, rs1p, 3'b000, rs1p, O_OP);   // c.sub
                    2'b01: inst = enc_r(7'b0000000, rs2p, rs1p, 3'b100, rs1p, O_OP);   // c.xor
                    2'b10: inst = enc_r(7'b0000000, rs2p, rs1p, 3'b110, rs1p, O_OP);   // c.or
                    default: inst = enc_r(7'b0000000, rs2p, rs1p, 3'b111, rs1p, O_OP); // c.and
                  endcase
                end else begin
                  case (c[6:5])
                    2'b00: inst = enc_r(7'b0100000, rs2p, rs1p, 3'b000, rs1p, O_OP32); // c.subw
                    2'b01: inst = enc_r(7'b0000000, rs2p, rs1p, 3'b000, rs1p, O_OP32); // c.addw
                    default: ;                                                         // reserved
                  endcase
                end
              end
            endcase
          end
          3'b101: inst = enc_j(j_off, 5'd0);                        // c.j
          3'b110: inst = enc_b(b_off, rs1p, 3'b000);                // c.beqz
          default: inst = enc_b(b_off, rs1p, 3'b001);               // c.bnez
        endcase
      end

      // ------------------------------------------------------------ quadrant 2
      2'b10: begin
        case (c[15:13])
          3'b000: inst = enc_i({6'b000000, c[12], c[6:2]}, rd, 3'b001, rd, O_IMM);       // c.slli
          3'b010: if (rd != 5'd0) inst = enc_i(uimm_lwsp, 5'd2, 3'b010, rd, O_LD);      // c.lwsp
          3'b011: if (rd != 5'd0) inst = enc_i(uimm_ldsp, 5'd2, 3'b011, rd, O_LD);      // c.ldsp
          3'b100: begin
            if (!c[12]) begin
              if (rs2 == 5'd0) begin
                if (rd != 5'd0) inst = enc_i(12'd0, rd, 3'b000, 5'd0, O_JALR);         // c.jr
              end else begin
                inst = enc_r(7'b0000000, rs2, 5'd0, 3'b000, rd, O_OP);                 // c.mv
              end
            end else begin
              if (rs2 == 5'd0) begin
                if (rd == 5'd0) inst = 32'h0010_0073;                                  // c.ebreak
                else            inst = enc_i(12'd0, rd, 3'b000, 5'd1, O_JALR);         // c.jalr
              end else begin
                inst = enc_r(7'b0000000, rs2, rd, 3'b000, rd, O_OP);                   // c.add
              end
            end
          end
          3'b110: inst = enc_s(uimm_swsp, rs2, 5'd2, 3'b010);                          // c.swsp
          3'b111: inst = enc_s(uimm_sdsp, rs2, 5'd2, 3'b011);                          // c.sdsp
          3'b001:  if (FPU) inst = enc_i(uimm_ldsp, 5'd2, 3'b011, rd, O_FLD);          // c.fldsp
          default: if (FPU) inst = enc_s(uimm_sdsp, rs2, 5'd2, 3'b011) | 32'h4;        // c.fsdsp
        endcase
      end

      default: ;                               // 2'b11: not a compressed instruction
    endcase
  end

endmodule
