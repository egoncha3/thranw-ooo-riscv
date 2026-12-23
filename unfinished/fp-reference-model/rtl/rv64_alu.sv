// rv64_alu.sv - combinational ALU: RV64I + Zba + Zbb + Zbs
//
// op[5:0] selects the operation, op[6] (w) makes it a 32-bit operation whose
// result is sign-extended (ADDW, SUBW, SLLW, SRLW, SRAW, CLZW, CTZW, CPOPW,
// ROLW, RORW), op[7] (uw) zero-extends operand A from 32 bits first
// (ADD.UW, SHxADD.UW, SLLI.UW).
// Unary Zbb ops (clz, ctz, cpop, sext.*, zext.h, orc.b, rev8) use `a` only.
// Shift amounts and Zbs bit indices come from b[5:0] (b[4:0] for w ops).

module rv64_alu
  import rv64_pkg::*;
(
  input  logic [7:0]  op,
  input  logic [63:0] a,
  input  logic [63:0] b,
  output logic [63:0] y
);

  logic [5:0] fn;
  logic       w, uw;
  assign fn = op[5:0];
  assign w  = op[6];
  assign uw = op[7];

  // Operand A as the operation sees it: word ops on the low 32 bits
  // (sign-extended for SRAW, zero-extended otherwise)
  logic [63:0] aa;
  always_comb begin
    if (uw || (w && fn != ALU_SRA)) aa = {32'b0, a[31:0]};
    else if (w)                     aa = {{32{a[31]}}, a[31:0]};
    else                            aa = a;
  end

  logic [5:0]  shamt;
  logic [63:0] bit_mask;
  assign shamt    = w ? {1'b0, b[4:0]} : b[5:0];
  assign bit_mask = 64'b1 << b[5:0];

  // Count leading zeros / trailing zeros / ones (64 for an all-zero input)
  function automatic logic [63:0] f_clz(input logic [63:0] v);
    logic found;
    f_clz = 64'd64;
    found = 1'b0;
    for (int i = 63; i >= 0; i--) begin
      if (v[i] && !found) begin
        f_clz = 64'(63 - i);
        found = 1'b1;
      end
    end
  endfunction

  function automatic logic [63:0] f_ctz(input logic [63:0] v);
    logic found;
    f_ctz = 64'd64;
    found = 1'b0;
    for (int i = 0; i < 64; i++) begin
      if (v[i] && !found) begin
        f_ctz = 64'(i);
        found = 1'b1;
      end
    end
  endfunction

  function automatic logic [63:0] f_cpop(input logic [63:0] v);
    f_cpop = 64'd0;
    for (int i = 0; i < 64; i++) f_cpop = f_cpop + {63'b0, v[i]};
  endfunction

  function automatic logic [63:0] f_orcb(input logic [63:0] v);
    for (int i = 0; i < 8; i++) f_orcb[8*i +: 8] = {8{|v[8*i +: 8]}};
  endfunction

  function automatic logic [63:0] f_rev8(input logic [63:0] v);
    for (int i = 0; i < 8; i++) f_rev8[8*i +: 8] = v[8*(7-i) +: 8];
  endfunction

  // Rotates: 64-bit, or 32-bit for ROLW/RORW/RORIW
  logic [63:0] rol64, ror64;
  logic [31:0] rol32, ror32;
  assign rol64 = (a << shamt) | (a >> (7'd64 - {1'b0, shamt}));
  assign ror64 = (a >> shamt) | (a << (7'd64 - {1'b0, shamt}));
  assign rol32 = (a[31:0] << shamt[4:0]) | (a[31:0] >> (6'd32 - {1'b0, shamt[4:0]}));
  assign ror32 = (a[31:0] >> shamt[4:0]) | (a[31:0] << (6'd32 - {1'b0, shamt[4:0]}));

  logic slt, sltu;
  assign slt  = $signed(a) < $signed(b);
  assign sltu = a < b;

  logic [63:0] r;
  always_comb begin
    case (fn)
      ALU_ADD:    r = aa + b;
      ALU_SUB:    r = aa - b;
      ALU_SLL:    r = aa << shamt;
      ALU_SLT:    r = {63'b0, slt};
      ALU_SLTU:   r = {63'b0, sltu};
      ALU_XOR:    r = a ^ b;
      ALU_SRL:    r = aa >> shamt;
      ALU_SRA:    r = $unsigned($signed(aa) >>> shamt);
      ALU_OR:     r = a | b;
      ALU_AND:    r = a & b;
      ALU_SH1ADD: r = {aa[62:0], 1'b0} + b;
      ALU_SH2ADD: r = {aa[61:0], 2'b0} + b;
      ALU_SH3ADD: r = {aa[60:0], 3'b0} + b;
      ALU_ANDN:   r = a & ~b;
      ALU_ORN:    r = a | ~b;
      ALU_XNOR:   r = ~(a ^ b);
      ALU_CLZ:    r = w ? f_clz({a[31:0], 32'hFFFF_FFFF}) : f_clz(a);
      ALU_CTZ:    r = w ? f_ctz({32'hFFFF_FFFF, a[31:0]}) : f_ctz(a);
      ALU_CPOP:   r = f_cpop(aa);
      ALU_MAX:    r = slt  ? b : a;
      ALU_MAXU:   r = sltu ? b : a;
      ALU_MIN:    r = slt  ? a : b;
      ALU_MINU:   r = sltu ? a : b;
      ALU_SEXTB:  r = {{56{a[7]}}, a[7:0]};
      ALU_SEXTH:  r = {{48{a[15]}}, a[15:0]};
      ALU_ZEXTH:  r = {48'b0, a[15:0]};
      ALU_ROL:    r = w ? {32'b0, rol32} : rol64;
      ALU_ROR:    r = w ? {32'b0, ror32} : ror64;
      ALU_ORCB:   r = f_orcb(a);
      ALU_REV8:   r = f_rev8(a);
      ALU_BCLR:   r = a & ~bit_mask;
      ALU_BEXT:   r = {63'b0, |(a & bit_mask)};
      ALU_BINV:   r = a ^ bit_mask;
      ALU_BSET:   r = a | bit_mask;
      default:    r = 64'b0;
    endcase
  end

  assign y = w ? {{32{r[31]}}, r[31:0]} : r;

endmodule
