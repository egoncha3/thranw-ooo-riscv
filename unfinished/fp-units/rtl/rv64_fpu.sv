// rv64_fpu.sv - F and D arithmetic, everything except divide and square root
//
// One operation per cycle, never stalls, and every operation takes FPU_LATENCY
// = 5 cycles: in_valid in cycle 0 gives out_valid in cycle 5, on registers.
// Wrong-path operations simply run to the end; the core drops them by tag.
//
// All arithmetic goes through one fused multiply-add datapath, r = a * b + c:
//   add      a * 1 + b            multiply      a * b + 0
//   S <-> D  a * 1 + 0            from integer  0 * 0 + a
//   to integer: the c path alone, shifted so that the units bit always lands
//   in the same place
//
//   1  take the operands apart, compare them, work out the alignment shift
//   2  multiply (6 DSPs); shift c into place; results that need no datapath
//   3  add product and c; predict where the leading 1 of the sum will be
//   4  shift the leading 1 to the top
//   5  round, pack, choose the result
//
// Why five: with the leading 1 predicted during the addition instead of
// searched for afterwards, the work splits into five stages of about the same
// depth. Four would double up two of them; a sixth would only split one.
//
// The window. Product and c are added in a 164-bit fixed-point window:
//   [163:111] c, when not shifted     [108:3] the product, always
//   [110:109], [2:1] guard bits       [0] whether anything was shifted out
// c only ever moves right. If it is so large that it should move left, it
// stays and the product is really smaller than its place in the window says;
// it is below a quarter of c's last place either way, so rounding is the same.
// Subnormal operands are not normalised first. The two bits below the product
// are there for them: product - c can lose one leading place, and with a
// subnormal factor the last place kept is then below the product's own.

module rv64_fpu
  import rv64_fpu_pkg::*;
#(
  parameter int TAG_W = 8
) (
  input  logic             clk,
  input  logic             rst_n,

  input  logic             in_valid,
  input  logic [4:0]       in_op,       // fpu_op_t
  input  logic             in_fmt,      // the instruction's format: 0 S, 1 D
  input  logic [2:0]       in_rm,       // rounding mode, never DYN
  input  logic [63:0]      in_a,        // rs1 (FP or integer), as in the register
  input  logic [63:0]      in_b,        // rs2
  input  logic [63:0]      in_c,        // rs3
  input  logic [TAG_W-1:0] in_tag,

  output logic             out_valid,
  output logic [TAG_W-1:0] out_tag,
  output logic [63:0]      out_result,  // for an FP or integer register, by op
  output logic [4:0]       out_flags    // NV DZ OF UF NX
);

  // ========================================================== 1: operands
  logic is_add, is_madd, is_f2f, is_f2i, is_i2f;
  assign is_add  = (in_op == FPU_ADD) || (in_op == FPU_SUB);
  assign is_madd = (in_op[4:2] == 3'b001);
  assign is_f2f  = (in_op == FPU_CVT_F);
  assign is_f2i  = (in_op[4:2] == 3'b010);
  assign is_i2f  = (in_op[4:2] == 3'b011);

  logic        a_sign, a_zero, a_sub, a_inf, a_nan, a_snan, a_unboxed;
  logic        b_sign, b_zero, b_inf, b_nan, b_snan, b_unboxed;
  logic        c_sign, c_inf, c_nan, c_snan;
  logic [10:0] a_exp, b_exp, c_exp;
  logic [52:0] a_sig, b_sig, c_sig;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        b_sub, c_sub, c_zero, c_unboxed;
  /* verilator lint_on UNUSEDSIGNAL */

  rv64_fpu_unpack u_a (.dbl(in_fmt ^ is_f2f), .raw(in_a), .sign(a_sign), .exp(a_exp), .sig(a_sig),
                       .is_zero(a_zero), .is_sub(a_sub), .is_inf(a_inf), .is_nan(a_nan),
                       .is_snan(a_snan), .unboxed(a_unboxed));
  rv64_fpu_unpack u_b (.dbl(in_fmt), .raw(in_b), .sign(b_sign), .exp(b_exp), .sig(b_sig),
                       .is_zero(b_zero), .is_sub(b_sub), .is_inf(b_inf), .is_nan(b_nan),
                       .is_snan(b_snan), .unboxed(b_unboxed));
  rv64_fpu_unpack u_c (.dbl(in_fmt), .raw(in_c), .sign(c_sign), .exp(c_exp), .sig(c_sig),
                       .is_zero(c_zero), .is_sub(c_sub), .is_inf(c_inf), .is_nan(c_nan),
                       .is_snan(c_snan), .unboxed(c_unboxed));

  // Integer source: magnitude and sign
  logic        int_neg;
  logic [63:0] int_ext, int_abs;
  assign int_ext = in_op[1] ? in_a : {{32{in_a[31] && !in_op[0]}}, in_a[31:0]};
  assign int_neg = int_ext[63] && !in_op[0];
  assign int_abs = (int_ext ^ {64{int_neg}}) + {63'b0, int_neg};

  // The three operands of the datapath. Exponents have D's bias; the smallest
  // that is ever useful for c is that of the smallest normal result.
  logic [10:0] min_exp;
  assign min_exp = in_fmt ? 11'd1 : 11'd897;

  logic [10:0] xa_exp, xb_exp, xc_exp;
  logic [52:0] xa_sig, xb_sig;
  logic [63:0] xc_sig;                    // 53 bits, or 64 of an integer
  logic        use_b, use_c, c_is_b;      // which registers are FP operands
  assign use_b  = is_madd || (in_op == FPU_MUL);
  assign c_is_b = is_add;
  assign use_c  = is_madd;

  always_comb begin
    xa_exp = is_f2i ? 11'd1030 : a_exp;   // puts the units bit at window[100]
    xa_sig = (is_f2i || is_i2f) ? 53'b0 : a_sig;
    xb_exp = use_b ? b_exp : 11'd1023;
    xb_sig = use_b ? b_sig : {1'b1, 52'b0};
    if (is_i2f)      begin xc_exp = 11'd1086; xc_sig = int_abs;         end
    else if (is_f2i) begin xc_exp = a_exp;    xc_sig = {a_sig, 11'b0};  end
    else if (c_is_b) begin xc_exp = b_exp;    xc_sig = {b_sig, 11'b0};  end
    else if (use_c)  begin xc_exp = c_exp;    xc_sig = {c_sig, 11'b0};  end
    else             begin xc_exp = min_exp;  xc_sig = 64'b0;           end
  end

  // Signs of the product and of c. Where there is no c it gets the product's,
  // so that a zero result does too.
  logic p_sign, xc_sign;
  assign p_sign  = is_i2f  ? int_neg :
                   is_add  ? a_sign :
                   is_madd ? (a_sign ^ b_sign ^ in_op[1]) :
                   (in_op == FPU_MUL) ? (a_sign ^ b_sign) : a_sign;
  assign xc_sign = is_add  ? (b_sign ^ in_op[0]) :
                   is_madd ? (c_sign ^ in_op[0]) : p_sign;

  // window[163] has exponent c_exp if c is not shifted, else p_top
  logic [12:0] p_top, shift;
  assign p_top = {2'b00, xa_exp} + {2'b00, xb_exp} - 13'd967;
  assign shift = {2'b00, xa_exp} + {2'b00, xb_exp} - {2'b00, xc_exp} - 13'd967;

  // Operand classes of the datapath operations
  logic p_zero, p_inf, xc_inf, nan, snan, inf_x_zero;
  assign p_zero     = a_zero || (use_b && b_zero);
  assign p_inf      = a_inf || (use_b && b_inf);
  assign xc_inf     = (c_is_b && b_inf) || (use_c && c_inf);
  assign nan        = a_nan || ((use_b || c_is_b) && b_nan) || (use_c && c_nan);
  assign snan       = a_snan || ((use_b || c_is_b) && b_snan) || (use_c && c_snan);
  assign inf_x_zero = use_b && ((a_inf && b_zero) || (a_zero && b_inf));

  // Magnitude compare, both formats
  logic [62:0] cmp_a, cmp_b;
  assign cmp_a = in_fmt ? in_a[62:0] : {in_a[30:0], 32'b0};
  assign cmp_b = in_fmt ? in_b[62:0] : {in_b[30:0], 32'b0};

  logic             s1_valid, s2_valid, s3_valid, s4_valid;
  logic [TAG_W-1:0] s1_tag, s2_tag, s3_tag, s4_tag;
  logic [4:0]       s1_op;
  logic [2:0]       s1_rm, s2_rm, s3_rm, s4_rm;
  logic             s1_dbl, s2_dbl, s3_dbl, s4_dbl;

  logic             s1_datapath, s1_f2i, s1_c_only;
  logic [52:0]      s1_a_sig, s1_b_sig;
  logic [63:0]      s1_c_sig;
  logic [12:0]      s1_p_top, s1_shift;
  logic [10:0]      s1_c_exp;
  logic             s1_p_sign, s1_c_sign;
  logic             s1_p_inf, s1_c_inf, s1_nan, s1_snan, s1_inf_x_zero;
  logic [63:0]      s1_a, s1_b;
  logic             s1_lt, s1_eq;                              // magnitudes
  logic             s1_sa, s1_sb, s1_a_zero, s1_b_zero, s1_a_sub, s1_a_inf, s1_a_nan, s1_a_snan;
  logic             s1_b_nan, s1_b_snan, s1_a_unboxed, s1_b_unboxed;

  always_ff @(posedge clk) begin
    s1_op         <= in_op;
    s1_rm         <= in_rm;
    s1_dbl        <= in_fmt;
    s1_tag        <= in_tag;
    s1_datapath   <= !in_op[4];
    s1_f2i        <= is_f2i;
    s1_c_only     <= is_i2f || (!is_f2i && p_zero);
    s1_a_sig      <= xa_sig;
    s1_b_sig      <= xb_sig;
    s1_c_sig      <= xc_sig;
    s1_p_top      <= p_top;
    s1_shift      <= shift;
    s1_c_exp      <= xc_exp;
    s1_p_sign     <= p_sign;
    s1_c_sign     <= xc_sign;
    s1_p_inf      <= p_inf && !is_i2f;
    s1_c_inf      <= xc_inf;
    s1_nan        <= nan && !is_i2f;
    s1_snan       <= snan;
    s1_inf_x_zero <= inf_x_zero;
    s1_a          <= in_a;
    s1_b          <= in_b;
    s1_lt         <= (cmp_a < cmp_b);
    s1_eq         <= (cmp_a == cmp_b);
    s1_sa         <= a_sign;
    s1_sb         <= b_sign;
    s1_a_zero     <= a_zero;
    s1_b_zero     <= b_zero;
    s1_a_sub      <= a_sub;
    s1_a_inf      <= a_inf;
    s1_a_nan      <= a_nan;
    s1_a_snan     <= a_snan;
    s1_b_nan      <= b_nan;
    s1_b_snan     <= b_snan;
    s1_a_unboxed  <= a_unboxed;
    s1_b_unboxed  <= b_unboxed;
  end

  // ============================================ 2: multiply, align, shortcuts
  // 53 x 53 bits as six 26 x 17 products (one DSP each) of the low 52 and 51
  // bits; the bits above are single rows, added up next to the DSPs.
  logic [42:0] s2_m00, s2_m01, s2_m02, s2_m10, s2_m11, s2_m12;
  logic [54:0] s2_mhi, mhi;
  assign mhi = (s1_a_sig[52] ? {1'b0, s1_b_sig, 1'b0} : 55'b0) +
               (s1_b_sig[51] ? {3'b0, s1_a_sig[51:0]} : 55'b0) +
               (s1_b_sig[52] ? {2'b0, s1_a_sig[51:0], 1'b0} : 55'b0);

  always_ff @(posedge clk) begin
    s2_m00 <= {17'b0, s1_a_sig[25:0]}  * {26'b0, s1_b_sig[16:0]};
    s2_m01 <= {17'b0, s1_a_sig[25:0]}  * {26'b0, s1_b_sig[33:17]};
    s2_m02 <= {17'b0, s1_a_sig[25:0]}  * {26'b0, s1_b_sig[50:34]};
    s2_m10 <= {17'b0, s1_a_sig[51:26]} * {26'b0, s1_b_sig[16:0]};
    s2_m11 <= {17'b0, s1_a_sig[51:26]} * {26'b0, s1_b_sig[33:17]};
    s2_m12 <= {17'b0, s1_a_sig[51:26]} * {26'b0, s1_b_sig[50:34]};
    s2_mhi <= mhi;
  end

  // Shift c right, coarse steps first, collecting what falls out
  logic         c_stays, gone;
  logic [7:0]   sh;
  logic [163:0] al0, al1, al2, al3, al4;
  logic         st1, st2, st3, st4;
  assign c_stays = s1_c_only || s1_shift[12];
  assign gone    = !c_stays && (s1_shift[11:8] != 4'b0);
  assign sh      = c_stays ? 8'd0 : s1_shift[7:0];
  assign al0     = {s1_c_sig, 100'b0};

  always_comb begin
    case (sh[7:6])
      2'd0:    begin al1 = al0;                    st1 = 1'b0;                  end
      2'd1:    begin al1 = {64'b0, al0[163:64]};   st1 = 1'b0;                  end
      2'd2:    begin al1 = {128'b0, al0[163:128]}; st1 = (al0[127:100] != 28'b0); end
      default: begin al1 = 164'b0;                 st1 = (s1_c_sig != 64'b0);   end
    endcase
    case (sh[5:4])
      2'd0:    begin al2 = al1;                    st2 = 1'b0;                  end
      2'd1:    begin al2 = {16'b0, al1[163:16]};   st2 = (al1[15:0] != 16'b0);  end
      2'd2:    begin al2 = {32'b0, al1[163:32]};   st2 = (al1[31:0] != 32'b0);  end
      default: begin al2 = {48'b0, al1[163:48]};   st2 = (al1[47:0] != 48'b0);  end
    endcase
    case (sh[3:2])
      2'd0:    begin al3 = al2;                    st3 = 1'b0;                  end
      2'd1:    begin al3 = {4'b0, al2[163:4]};     st3 = (al2[3:0] != 4'b0);    end
      2'd2:    begin al3 = {8'b0, al2[163:8]};     st3 = (al2[7:0] != 8'b0);    end
      default: begin al3 = {12'b0, al2[163:12]};   st3 = (al2[11:0] != 12'b0);  end
    endcase
    case (sh[1:0])
      2'd0:    begin al4 = al3;                    st4 = 1'b0;                  end
      2'd1:    begin al4 = {1'b0, al3[163:1]};     st4 = al3[0];                end
      2'd2:    begin al4 = {2'b0, al3[163:2]};     st4 = (al3[1:0] != 2'b0);    end
      default: begin al4 = {3'b0, al3[163:3]};     st4 = (al3[2:0] != 3'b0);    end
    endcase
  end

  logic [163:0] aligned;
  assign aligned = gone ? {163'b0, s1_c_sig != 64'b0}
                        : {al4[163:1], al4[0] || st1 || st2 || st3 || st4};

  // Exponent of window[163], and how far a result may be shifted left before
  // it becomes subnormal
  logic [12:0] top_exp, room;
  assign top_exp = c_stays ? {2'b00, s1_c_exp} : s1_p_top;
  assign room    = s1_f2i ? 13'd0 : top_exp - (s1_dbl ? 13'd1 : 13'd897);

  // Results that are known without the datapath
  logic sub, inf_minus_inf, sgn_x;
  assign sub           = (s1_p_sign ^ s1_c_sign);
  assign inf_minus_inf = s1_p_inf && s1_c_inf && sub;
  assign sgn_x         = (s1_op[1:0] == 2'd0) ? s1_sb :
                         (s1_op[1:0] == 2'd1) ? !s1_sb : (s1_sa ^ s1_sb);

  logic [63:0] can_nan, can_a, can_b;            // unboxed S operands replaced
  assign can_nan = s1_dbl ? NAN_D : NAN_S;
  assign can_a   = s1_a_unboxed ? NAN_S : s1_a;
  assign can_b   = s1_b_unboxed ? NAN_S : s1_b;

  logic less, less0, equal;                      // less0: with -0 < +0
  assign less0 = (s1_sa != s1_sb) ? s1_sa : s1_sa ? (!s1_lt && !s1_eq) : s1_lt;
  assign less  = less0 && !(s1_a_zero && s1_b_zero);
  assign equal = (s1_a_zero && s1_b_zero) || (s1_sa == s1_sb && s1_eq);

  logic        early, early_nv;                  // take early_res, not the sum
  logic [63:0] early_res;
  always_comb begin
    early     = 1'b1;
    early_nv  = 1'b0;
    early_res = can_nan;
    if (s1_datapath) begin
      // (conversions to integer handle NaN and infinity at the end)
      early     = !s1_f2i && (s1_nan || s1_p_inf || s1_c_inf);
      early_nv  = s1_snan || s1_inf_x_zero || (inf_minus_inf && !s1_nan);
      if (!(s1_nan || s1_inf_x_zero || inf_minus_inf))
        early_res = {s1_dbl ? {s1_p_inf ? s1_p_sign : s1_c_sign, 63'h7FF0_0000_0000_0000}
                            : {32'hFFFF_FFFF, s1_p_inf ? s1_p_sign : s1_c_sign, 31'h7F80_0000}};
    end else begin
      case (s1_op)
        FPU_SGNJ, FPU_SGNJN, FPU_SGNJX:
          early_res = s1_dbl ? {sgn_x, can_a[62:0]} : {can_a[63:32], sgn_x, can_a[30:0]};
        FPU_CLASS:
          early_res = {54'b0,
                       s1_a_nan && !s1_a_snan, s1_a_snan,
                       s1_a_inf && !s1_sa,
                       !s1_sa && !(s1_a_nan || s1_a_inf || s1_a_sub || s1_a_zero),
                       s1_a_sub && !s1_sa, s1_a_zero && !s1_sa,
                       s1_a_zero && s1_sa, s1_a_sub && s1_sa,
                       s1_sa && !(s1_a_nan || s1_a_inf || s1_a_sub || s1_a_zero),
                       s1_a_inf && s1_sa};
        FPU_MIN, FPU_MAX: begin
          early_nv = s1_a_snan || s1_b_snan;
          if (s1_a_nan && s1_b_nan) early_res = can_nan;
          else if (s1_a_nan)        early_res = can_b;
          else if (s1_b_nan)        early_res = can_a;
          else                      early_res = (less0 ^ s1_op[0]) ? can_a : can_b;
        end
        FPU_MV_X: early_res = s1_dbl ? s1_a : {{32{s1_a[31]}}, s1_a[31:0]};
        FPU_MV_F: early_res = s1_dbl ? s1_a : {32'hFFFF_FFFF, s1_a[31:0]};
        default: begin                           // compares
          early_nv  = (s1_op[1:0] == 2'd2) ? (s1_a_snan || s1_b_snan) : (s1_a_nan || s1_b_nan);
          early_res = {63'b0, !(s1_a_nan || s1_b_nan) &&
                              ((!s1_op[1] && less) || (s1_op[1:0] != 2'd1 && equal))};
        end
      endcase
    end
  end

  logic [163:0] s2_c;                            // aligned, inverted to subtract
  logic         s2_sub, s2_p_sign, s2_c_sign, s2_f2i, s2_f2i_bad, s2_f2i_neg;
  logic [1:0]   s2_ity, s3_ity, s4_ity;
  logic [12:0]  s2_top_exp;
  logic [7:0]   s2_room;
  logic         s2_room_big;
  logic         s2_early, s3_early, s4_early;
  logic         s2_early_nv, s3_early_nv, s4_early_nv;
  logic [63:0]  s2_early_res, s3_early_res, s4_early_res;

  always_ff @(posedge clk) begin
    s2_tag       <= s1_tag;
    s2_rm        <= s1_rm;
    s2_dbl       <= s1_dbl;
    s2_c         <= aligned ^ {164{sub}};
    s2_sub       <= sub;
    s2_p_sign    <= s1_p_sign;
    s2_c_sign    <= s1_c_sign;
    s2_f2i       <= s1_f2i;
    s2_f2i_bad   <= s1_shift[12] || s1_a_nan || s1_a_inf;      // 2^64 or more
    s2_f2i_neg   <= s1_sa && !s1_a_nan;
    s2_ity       <= s1_op[1:0];
    s2_top_exp   <= top_exp - (s1_dbl ? 13'd0 : 13'd896);      // result's bias
    s2_room      <= room[7:0];
    s2_room_big  <= (room[12:8] != 5'b0);
    s2_early     <= early;
    s2_early_nv  <= early_nv;
    s2_early_res <= early_res;
  end

  // ============================================ 3: add, predict the leading 1
  // Six rows (product tiles that do not overlap share one) down to two, then
  // one addition. x + y is product + c, or product - c - 1 when subtracting:
  // its complement is c - product, one more is product - c.
  logic [165:0] r0, r1, r2, r3, r4, r5;
  assign r0 = {77'b0, s2_m11, s2_m00, 3'b0};
  assign r1 = {60'b0, s2_m12, s2_m01, 20'b0};
  assign r2 = {86'b0, s2_m02, 37'b0};
  assign r3 = {94'b0, s2_m10, 29'b0};
  assign r4 = {57'b0, s2_mhi, 54'b0};
  assign r5 = {{2{s2_sub}}, s2_c};

  /* verilator lint_off UNUSEDSIGNAL */          // the carries out of the top
  logic [165:0] sa, ca, sb, cb, sc, cc, cd;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [165:0] x, y;
  assign sa = r0 ^ r1 ^ r2;
  assign ca = (r0 & r1) | (r0 & r2) | (r1 & r2);
  assign sb = r3 ^ r4 ^ r5;
  assign cb = (r3 & r4) | (r3 & r5) | (r4 & r5);
  assign sc = sa ^ {ca[164:0], 1'b0} ^ sb;
  assign cc = (sa & {ca[164:0], 1'b0}) | (sa & sb) | ({ca[164:0], 1'b0} & sb);
  assign x  = sc ^ {cc[164:0], 1'b0} ^ {cb[164:0], 1'b0};
  assign cd = (sc & {cc[164:0], 1'b0}) | (sc & {cb[164:0], 1'b0}) |
              ({cc[164:0], 1'b0} & {cb[164:0], 1'b0});
  assign y  = {cd[164:0], 1'b0};

  /* verilator lint_off UNUSEDSIGNAL */          // bit 165 is the sign
  logic [165:0] sum0, sum1;
  /* verilator lint_on UNUSEDSIGNAL */
  assign sum0 = x + y;
  assign sum1 = x + y + 166'd1;

  logic         c_larger;                        // (or equal)
  logic [167:0] differ;                          // all ones: exactly equal
  logic [5:0]   cancel;                          // finished in the next stage
  logic [163:0] mag;
  assign c_larger = s2_sub && sum0[165];
  assign differ   = {2'b11, x ^ y};
  for (genvar k = 0; k < 6; k++) begin : g_cancel
    assign cancel[k] = s2_sub && (differ[28*k +: 28] == 28'hFFF_FFFF);
  end
  assign mag      = !s2_sub  ? sum0[163:0] : c_larger ? ~sum0[163:0] : sum1[163:0];

  // The highest lead[i] = 1 is where the leading 1 of the sum is, or one place
  // above it. That needs only three neighbouring bits of x and y. Working on
  // the sign bit as well can put it at 164, where only 163 is possible.
  logic [165:1] t;
  logic [164:0] g, z, ind;
  logic [163:0] stop, lead;
  assign t   = x[165:1] ^ y[165:1];
  assign g   = x[164:0] & y[164:0];
  assign z   = ~(x[164:0] | y[164:0]);
  assign ind = (t & ((g & ~{z[163:0], 1'b1}) | (z & ~{g[163:0], 1'b0}))) |
               (~t & ((z & ~{z[163:0], 1'b1}) | (g & ~{g[163:0], 1'b0})));

  // A result must not be shifted below the smallest exponent: a 1 there stops it
  always_comb begin
    for (int i = 0; i < 164; i++)
      stop[i] = !s2_room_big && (s2_room == 8'(163 - i));
  end
  assign lead = {ind[164] | ind[163], ind[162:0]} | stop;

  // Leading 1 within each group of 16, from the top; the last has 4 bits only
  logic [175:0] lead_pad;
  logic [10:0]  grp_any;
  logic [21:0]  grp_hi;                          // which quarter of the group,
  logic [32:0]  grp_qv;                          // and that quarter: bits 3 to 1
  assign lead_pad = {lead, 12'b0};
  for (genvar k = 0; k < 11; k++) begin : g_group
    logic [15:0] v;
    logic [3:0]  q_any;                          // quarters, 3 = top
    assign v     = lead_pad[175 - 16*k -: 16];
    assign q_any = {v[15:12] != 4'b0, v[11:8] != 4'b0, v[7:4] != 4'b0, v[3:0] != 4'b0};
    assign grp_any[k]       = (q_any != 4'b0);
    assign grp_hi[2*k +: 2] = q_any[3] ? 2'd0 : q_any[2] ? 2'd1 : q_any[1] ? 2'd2 : 2'd3;
    assign grp_qv[3*k +: 3] = q_any[3] ? v[15:13] : q_any[2] ? v[11:9] : q_any[1] ? v[7:5] : v[3:1];
  end

  logic [163:0] s3_mag;
  logic [10:0]  s3_grp_any;
  logic [21:0]  s3_grp_hi;
  logic [32:0]  s3_grp_qv;
  logic [7:0]   s3_room;
  logic         s3_room_big;
  logic [12:0]  s3_top_exp;
  logic [5:0]   s3_cancel;
  logic         s3_sign, s3_f2i, s3_f2i_bad;

  always_ff @(posedge clk) begin
    s3_tag       <= s2_tag;
    s3_rm        <= s2_rm;
    s3_dbl       <= s2_dbl;
    s3_mag       <= mag;
    s3_grp_any   <= grp_any;
    s3_grp_hi    <= grp_hi;
    s3_grp_qv    <= grp_qv;
    s3_room      <= s2_room;
    s3_room_big  <= s2_room_big;
    s3_top_exp   <= s2_top_exp;
    s3_sign      <= s2_f2i ? s2_f2i_neg : c_larger ? s2_c_sign : s2_p_sign;
    s3_cancel    <= cancel;
    s3_f2i       <= s2_f2i;
    s3_f2i_bad   <= s2_f2i_bad;
    s3_ity       <= s2_ity;
    s3_early     <= s2_early;
    s3_early_nv  <= s2_early_nv;
    s3_early_res <= s2_early_res;
  end

  // ================================================ 4: leading 1 to the top
  logic [3:0]   grp, pos;                        // left by 16 * grp + pos
  logic [1:0]   quarter;
  logic [2:0]   qv;
  logic [163:0]  n1;
  /* verilator lint_off UNUSEDSIGNAL */          // below bit 82: see s4_low_a
  logic [163:0]  n2;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [163:99] n3;
  logic         at_stop, once_more;
  always_comb begin
    grp     = 4'd0;
    quarter = 2'd0;
    qv      = 3'd0;
    for (int k = 10; k >= 0; k--) begin
      if (s3_grp_any[k]) begin
        grp     = 4'(k);
        quarter = s3_grp_hi[2*k +: 2];
        qv      = s3_grp_qv[3*k +: 3];
      end
    end
  end
  assign pos       = {quarter, qv[2] ? 2'd0 : qv[1] ? 2'd1 : qv[0] ? 2'd2 : 2'd3};
  assign n1        = s3_mag << {grp, 4'b0};
  assign n2        = n1 << pos;
  assign at_stop   = !s3_room_big && ({grp, pos} == s3_room);
  assign once_more = !n2[163] && !at_stop;       // predicted one place too high
  assign n3        = once_more ? n2[162:98] : n2[163:99];

  logic [12:0] e_pred, e_less, e_norm;
  // e_less is e_pred - 1, written so that no tool makes one adder out of the two:
  // once_more comes late and should only select
  assign e_pred = s3_top_exp - {5'b0, grp, pos};
  assign e_less = ~({5'b0, grp, pos} - s3_top_exp);
  assign e_norm = once_more ? e_less : e_pred;

  logic [64:0]  s4_sig;                          // the integer and its guard bit,
  logic         s4_low_a;                        // or 53 bits and what is below;
  logic [2:0]   s4_low_b;                        // anything lower still
  logic [12:0]  s4_exp;
  logic         s4_sign, s4_f2i, s4_f2i_bad;

  always_ff @(posedge clk) begin
    s4_tag       <= s3_tag;
    s4_rm        <= s3_rm;
    s4_dbl       <= s3_dbl;
    s4_sig       <= n3[163:99];
    s4_low_a     <= (n1[82:0] != 83'b0);         // below bit 99 after any shift
    s4_low_b     <= {n2[98:93] != 6'b0, n2[92:87] != 6'b0, n2[86:82] != 5'b0};
    s4_exp       <= n3[163] ? e_norm : 13'd0;
    s4_sign      <= (s3_cancel == 6'h3F) ? (s3_rm == RM_RDN) : s3_sign;
    s4_f2i       <= s3_f2i;
    s4_f2i_bad   <= s3_f2i_bad;
    s4_ity       <= s3_ity;
    s4_early     <= s3_early;
    s4_early_nv  <= s3_early_nv;
    s4_early_res <= s3_early_res;
  end

  // ======================================================== 5: round and pack
  logic        low, fp_of, fp_uf, fp_nx;
  logic [63:0] fp_res;
  assign low = s4_low_a || (s4_low_b != 3'b0);
  rv64_fpu_round u_round (
    .dbl(s4_dbl), .rm(s4_rm), .sign(s4_sign), .exp(s4_exp),
    .sig(s4_sig[64:12]), .guard(s4_sig[11]), .next(s4_sig[10]),
    .sticky((s4_sig[9:0] != 10'b0) || low),
    .result(fp_res), .of(fp_of), .uf(fp_uf), .nx(fp_nx));

  // To integer: -(i + inc) = ~i + !inc, so one adder rounds and negates
  logic        i_nx, i_inc, i_ok, i_zero;
  logic [63:0] i_mag, i_sat, i_res, i_sum;
  assign i_mag = s4_sig[64:1];
  assign i_nx  = s4_sig[0] || low;
  assign i_inc = (s4_rm == RM_RNE && s4_sig[0] && (low || i_mag[0])) ||
                 (s4_rm == RM_RMM && s4_sig[0]) ||
                 (s4_rm == RM_RDN && s4_sign && i_nx) || (s4_rm == RM_RUP && !s4_sign && i_nx);
  assign i_sum = (i_mag ^ {64{s4_sign}}) + {63'b0, i_inc ^ s4_sign};

  // In range? No carry is lost: from 2^53 up there is no fraction to round.
  // ity: 0 W, 1 WU, 2 L, 3 LU.
  assign i_zero = (i_mag == 64'b0) && !i_inc;
  always_comb begin
    if (s4_sign)
      i_ok = i_zero || (!s4_ity[0] && i_sum[63] &&
                        (s4_ity[1] || i_sum[62:31] == 32'hFFFF_FFFF));
    else
      i_ok = (s4_ity[0] || !i_sum[63]) &&
             (s4_ity[1] || (i_sum[63:32] == 32'b0 && (s4_ity[0] || !i_sum[31])));
    // Out of range: the nearest representable value, W and WU sign-extended
    if (s4_ity[0])      i_sat = {64{!s4_sign}};
    else if (s4_ity[1]) i_sat = {s4_sign, {63{!s4_sign}}};
    else                i_sat = {{33{s4_sign}}, {31{!s4_sign}}};
  end
  assign i_res = (s4_f2i_bad || !i_ok) ? i_sat :
                 s4_ity[1]             ? i_sum : {{32{i_sum[31]}}, i_sum[31:0]};

  always_ff @(posedge clk) begin
    out_tag <= s4_tag;
    if (s4_early) begin
      out_result <= s4_early_res;
      out_flags  <= {s4_early_nv, 4'b0};
    end else if (s4_f2i) begin
      out_result <= i_res;
      out_flags  <= (s4_f2i_bad || !i_ok) ? 5'b10000 : {4'b0, i_nx};
    end else begin
      out_result <= fp_res;
      out_flags  <= {2'b00, fp_of, fp_uf, fp_nx};
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) {out_valid, s4_valid, s3_valid, s2_valid, s1_valid} <= 5'b0;
    else        {out_valid, s4_valid, s3_valid, s2_valid, s1_valid} <=
                {s4_valid, s3_valid, s2_valid, s1_valid, in_valid};
  end

endmodule
