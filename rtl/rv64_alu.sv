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

  // Four groups of operations work side by side, each up to its own 64-bit result (0 if it isn't asked), and are ORed
  // at the end: this result goes to every operand in the core. For a word operation each group extends its own bit 31.
  function automatic logic [63:0] ext(input logic en, input logic word, input logic [63:0] v);
    ext = {(word ? {32{v[31]}} : v[63:32]), v[31:0]} & {64{en}};
  endfunction

  // Operand A as the operation sees it: word ops on the low 32 bits
  // (sign-extended for SRAW, zero-extended otherwise)
  logic        zx, sx;
  logic [63:0] aa;
  assign zx = uw || (w && fn != ALU_SRA);
  assign sx = w && fn == ALU_SRA && !uw;
  assign aa = {(zx ? 32'b0 : sx ? {32{a[31]}} : a[63:32]), a[31:0]};

  // ---- sums: ADD, SUB, SHnADD
  logic        g_add, sub;
  logic [63:0] ax, sum;
  assign sub   = (fn == ALU_SUB);
  assign g_add = (fn == ALU_ADD) || sub || (fn == ALU_SH1ADD) || (fn == ALU_SH2ADD) || (fn == ALU_SH3ADD);
  assign ax    = (fn == ALU_SH1ADD) ? {aa[62:0], 1'b0} : (fn == ALU_SH2ADD) ? {aa[61:0], 2'b0} :
                 (fn == ALU_SH3ADD) ? {aa[60:0], 3'b0} : aa;
  assign sum   = ax + (b ^ {64{sub}}) + {63'b0, sub};

  // ---- shifts and rotates: one shifter to the right, 127 bits in. To the left by s: to the right by 63 - s, with
  //      the operand 63 places up. BEXT: the bit that arrives at place 0
  logic         g_sh, left, rot;
  logic [5:0]   shamt, sr;
  logic [63:0]  ar;
  logic [62:0]  up;                                // what comes in from above
  logic [126:0] s0;
  logic [78:0]  s1;                                // after 0, 16, 32 or 48 places
  logic [66:0]  s2;                                // 0, 4, 8 or 12
  logic [63:0]  shifted;                           // 0 .. 3
  assign left  = (fn == ALU_SLL) || (fn == ALU_ROL);
  assign rot   = (fn == ALU_ROL) || (fn == ALU_ROR);
  assign g_sh  = left || (fn == ALU_SRL) || (fn == ALU_SRA) || (fn == ALU_ROR) || (fn == ALU_BEXT);
  assign shamt = {b[5] && !w, b[4:0]};
  assign sr    = shamt ^ {6{left}};
  assign ar    = !rot ? aa : w ? {2{a[31:0]}} : a;                          // (a word twice: rotates like 64 bits)
  assign up    = rot ? ar[62:0] : {63{fn == ALU_SRA && aa[63]}};
  assign s0    = left ? {ar, rot ? ar[63:1] : 63'b0} : {up, ar};
  assign s1    = 79'(s0 >> {sr[5:4], 4'b0});
  assign s2    = 67'(s1 >> {sr[3:2], 2'b0});
  assign shifted = 64'(s2 >> sr[1:0]) & {{63{fn != ALU_BEXT}}, 1'b1};

  // ---- bit by bit: AND, OR, XOR, with the second operand inverted, and with a single bit of it
  logic        g_log, inv, one, is_and, is_or;
  logic [63:0] bx, lgc;
  assign one    = (fn == ALU_BCLR) || (fn == ALU_BINV) || (fn == ALU_BSET);
  assign inv    = (fn == ALU_ANDN) || (fn == ALU_ORN) || (fn == ALU_XNOR) || (fn == ALU_BCLR);
  assign is_and = (fn == ALU_AND)  || (fn == ALU_ANDN) || (fn == ALU_BCLR);
  assign is_or  = (fn == ALU_OR)   || (fn == ALU_ORN)  || (fn == ALU_BSET);
  assign g_log  = is_and || is_or  || (fn == ALU_XOR)  || (fn == ALU_XNOR) || (fn == ALU_BINV);
  assign bx     = (one ? 64'b1 << b[5:0] : b) ^ {64{inv}};
  assign lgc    = is_and ? (a & bx) : is_or ? (a | bx) : (a ^ bx);

  // ---- the rest: compares, counts, extensions, bytes
  logic        sgn, lt;
  logic [63:0] av, cx, rest;
  assign sgn = (fn == ALU_SLT) || (fn == ALU_MAX) || (fn == ALU_MIN);
  assign lt  = {a[63] ^ sgn, a[62:0]} < {b[63] ^ sgn, b[62:0]};
  // Leading zeros; trailing ones are those of the reversed operand. A word: with ones behind it
  function automatic logic [6:0] f_clz(input logic [63:0] v);
    logic [63:0] x;
    logic [6:0]  n;
    x = v;
    n[6] = (v == 64'b0);
    n[5] = (x[63:32] == 32'b0);  if (n[5]) x = {x[31:0], 32'b0};
    n[4] = (x[63:48] == 16'b0);  if (n[4]) x = {x[47:0], 16'b0};
    n[3] = (x[63:56] == 8'b0);   if (n[3]) x = {x[55:0], 8'b0};
    n[2] = (x[63:60] == 4'b0);   if (n[2]) x = {x[59:0], 4'b0};
    n[1] = (x[63:62] == 2'b0);   if (n[1]) x = {x[61:0], 2'b0};
    n[0] = !x[63];
    f_clz = n[6] ? 7'd64 : {1'b0, n[5:0]};
  endfunction
  function automatic logic [63:0] f_cpop(input logic [63:0] v);
    f_cpop = 64'd0;
    for (int i = 0; i < 64; i++) f_cpop = f_cpop + {63'b0, v[i]};
  endfunction
  always_comb begin
    av = w ? {32'hFFFF_FFFF, a[31:0]} : a;
    for (int i = 0; i < 64; i++) cx[i] = (fn == ALU_CTZ) ? av[63-i] : (w ? (i >= 32 ? a[i % 32] : 1'b1) : a[i]);
    case (fn)
      ALU_SLT, ALU_SLTU: rest = {63'b0, lt};
      ALU_MAX, ALU_MAXU: rest = lt ? b : a;
      ALU_MIN, ALU_MINU: rest = lt ? a : b;
      ALU_CLZ, ALU_CTZ:  rest = {57'b0, f_clz(cx)};
      ALU_CPOP:          rest = f_cpop(aa);
      ALU_SEXTB:         rest = {{56{a[7]}}, a[7:0]};
      ALU_SEXTH:         rest = {{48{a[15]}}, a[15:0]};
      ALU_ZEXTH:         rest = {48'b0, a[15:0]};
      ALU_ORCB:          for (int i = 0; i < 8; i++) rest[8*i +: 8] = {8{|a[8*i +: 8]}};
      ALU_REV8:          for (int i = 0; i < 8; i++) rest[8*i +: 8] = a[8*(7-i) +: 8];
      default:           rest = 64'b0;
    endcase
  end

  assign y = ext(g_add, w, sum) | ext(g_sh, w, shifted) | ext(g_log, w, lgc) | ext(1'b1, w, rest);

endmodule
