// rv64_mul.sv - M extension multiplier (MUL/MULH/MULHSU/MULHU/MULW)
//
// Purely combinational; the core places it in the M1 stage (MUL_LATENCY = 2)
// or EX (MUL_LATENCY = 1). One 65x65 signed multiply; MULW takes the low
// word of the product and sign-extends it.

module rv64_mul (
  input  logic [1:0]  op,        // funct3[1:0]: 00 MUL, 01 MULH, 10 MULHSU, 11 MULHU
  input  logic        word,      // MULW
  input  logic [63:0] a,
  input  logic [63:0] b,
  output logic [63:0] y
);

  logic        a_signed, b_signed;
  logic [64:0] a_ext, b_ext;
  /* verilator lint_off UNUSEDSIGNAL */   // top 2 bits are sign copies
  logic signed [129:0] product;           // assignment context sign-extends
  /* verilator lint_on UNUSEDSIGNAL */

  assign a_signed = (op == 2'b01) || (op == 2'b10);   // MULH, MULHSU
  assign b_signed = (op == 2'b01);                    // MULH
  assign a_ext    = {a_signed & a[63], a};
  assign b_ext    = {b_signed & b[63], b};
  assign product  = $signed(a_ext) * $signed(b_ext);
  assign y        = word         ? {{32{product[31]}}, product[31:0]} :
                    (op == 2'b00) ? product[63:0] : product[127:64];

endmodule
