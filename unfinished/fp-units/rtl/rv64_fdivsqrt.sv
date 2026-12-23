// rv64_fdivsqrt.sv - FDIV and FSQRT for S and D
//
// Iterative, one operation at a time, two result bits per cycle.
//   cycle 0       start: operands taken apart and latched
//   PREP          special cases finish here; subnormal operands are normalised
//                 (one more cycle each); first remainder and exponent
//   ITER          two digit steps per cycle: 28 cycles for D, 13 for S
//   FIX           normalise by one place, or shift a subnormal result right
//   ROUND         round and pack
//   DONE          `done` is high and the result stays until `take`
// done rises 32 cycles after start for D, 17 for S, 2 for special cases (NaN,
// infinity, zero, negative square root), one more per subnormal operand.
//
// Both recurrences keep `rem` scaled so that the bit being tried always has
// the same place. With q the result so far and w the weight of the next bit:
//   divide        try rem - d              (rem = 2^j (a - q d))
//   square root   try rem - (2q + w)       (rem = 2^j (a - q^2))
// If that is not negative the bit is 1 and the difference is kept; then rem
// doubles. The two steps of a cycle are chained: two 59-bit subtractions.
//
// `kill` drops whatever is in the unit, a finished result included. A start in
// the same cycle is ignored.

module rv64_fdivsqrt
  import rv64_fpu_pkg::*;
#(
  parameter int TAG_W = 8
) (
  input  logic             clk,
  input  logic             rst_n,

  input  logic             start,       // taken when !busy && !kill
  input  logic             kill,
  input  logic             in_sqrt,     // sqrt(a), else a / b
  input  logic             in_fmt,      // 0 S, 1 D
  input  logic [2:0]       in_rm,       // rounding mode, never DYN
  input  logic [63:0]      in_a,        // as in the register (S: NaN-boxed)
  input  logic [63:0]      in_b,
  input  logic [TAG_W-1:0] in_tag,

  output logic             busy,        // from the cycle after start until take or kill
  output logic             done,        // result valid
  input  logic             take,        // result consumed this cycle (with done)
  output logic [TAG_W-1:0] tag,
  output logic [63:0]      result,
  output logic [4:0]       flags        // NV DZ OF UF NX
);

  typedef enum logic [2:0] {IDLE, PREP, ITER, FIX, ROUND, DONE} state_t;
  (* fsm_encoding = "none" *) state_t state;

  assign busy = (state != IDLE);
  assign done = (state == DONE);

  // --------------------------------------------------------------- operands
  logic        a_sign, a_zero, a_inf, a_nan, a_snan;
  logic        b_sign, b_zero, b_inf, b_nan, b_snan;
  logic [10:0] a_exp, b_exp;
  logic [52:0] a_sig, b_sig;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        a_sub, b_sub, a_unboxed, b_unboxed;
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_fpu_unpack u_a (.dbl(in_fmt), .raw(in_a), .sign(a_sign), .exp(a_exp), .sig(a_sig),
                       .is_zero(a_zero), .is_sub(a_sub), .is_inf(a_inf), .is_nan(a_nan),
                       .is_snan(a_snan), .unboxed(a_unboxed));
  rv64_fpu_unpack u_b (.dbl(in_fmt), .raw(in_b), .sign(b_sign), .exp(b_exp), .sig(b_sig),
                       .is_zero(b_zero), .is_sub(b_sub), .is_inf(b_inf), .is_nan(b_nan),
                       .is_snan(b_snan), .unboxed(b_unboxed));

  logic        sqrt, dbl, sign;
  logic [2:0]  rm;
  logic        az, ai, an, bz, bi, bn, sn;       // zero, inf, NaN; any signalling
  logic [52:0] ma, mb;                           // significands
  logic [12:0] ea, eb;                           // two's complement

  // ------------------------------------------------------------------- PREP
  logic        special;
  logic [63:0] sp_result;
  logic [4:0]  sp_flags;
  always_comb begin
    logic invalid;
    invalid   = sqrt ? (sign && !az && !an) : ((az && bz) || (ai && bi));
    special   = az || ai || an || bz || bi || bn;
    sp_flags  = 5'b0;
    if (an || bn || invalid) begin
      sp_result = dbl ? NAN_D : NAN_S;
      sp_flags  = {sn || (invalid && !an && !bn), 4'b0};
    end else begin
      // zero for 0/x, x/inf and sqrt(0), else infinity
      sp_result = dbl ? {sign, {11{!(az || bi)}}, 52'b0}
                      : {32'hFFFF_FFFF, sign, {8{!(az || bi)}}, 23'b0};
      sp_flags  = {1'b0, bz && !ai, 3'b0};
    end
    if (invalid) special = 1'b1;
  end

  // Normalise a, then b, one at a time
  logic [55:0] nrm_in, nrm_mid;                  // in whole bytes first
  /* verilator lint_off UNUSEDSIGNAL */          // the low three stay 0
  logic [55:0] nrm_out;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]  nrm_bytes, nrm_bits;
  assign nrm_in  = {ma[52] ? mb : ma, 3'b0};
  always_comb begin
    nrm_bytes = 3'd0;
    nrm_bits  = 3'd0;
    for (int i = 0; i < 7; i++)
      if (nrm_in[8*i +: 8] != 8'b0) nrm_bytes = 3'(6 - i);
    for (int i = 0; i < 8; i++)
      if (nrm_mid[48 + i]) nrm_bits = 3'(7 - i);
  end
  assign nrm_mid = nrm_in << {nrm_bytes, 3'b0};
  assign nrm_out = nrm_mid << nrm_bits;

  // ------------------------------------------------------------------- ITER
  // 1.0 is bit 55 everywhere; rem < 8.
  logic [27:0] pos;                              // one-hot: cycle number
  logic [55:0] q, w0, w1, q0, q1;
  logic [57:0] rem, rem0, rem1;
  logic [58:0] f0, f1;
  /* verilator lint_off UNUSEDSIGNAL */          // a difference that is kept is < 4
  logic [58:0] try0, try1;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        bit0, bit1;

  for (genvar k = 0; k < 28; k++) begin : g_weight
    assign w0[55 - 2*k] = pos[k];
    assign w0[54 - 2*k] = 1'b0;
    assign w1[55 - 2*k] = 1'b0;
    assign w1[54 - 2*k] = pos[k];
  end

  assign f0   = sqrt ? {2'b0, q, 1'b0} | {3'b0, w0} : {3'b0, mb, 3'b0};
  assign try0 = {1'b0, rem} - f0;
  assign bit0 = !try0[58];
  assign rem0 = {bit0 ? try0[56:0] : rem[56:0], 1'b0};
  assign q0   = q | (w0 & {56{bit0}});

  assign f1   = sqrt ? {2'b0, q0, 1'b0} | {3'b0, w1} : {3'b0, mb, 3'b0};
  assign try1 = {1'b0, rem0} - f1;
  assign bit1 = !try1[58];
  assign rem1 = {bit1 ? try1[56:0] : rem0[56:0], 1'b0};
  assign q1   = q0 | (w1 & {56{bit1}});

  // -------------------------------------------------------------------- FIX
  // ea is now the exponent of q's bit 55, with D's bias
  logic [55:0] qn, qs;
  logic [12:0] en, below, field;
  logic        subnormal, lost;
  assign qn        = q[55] ? q : {q[54:0], 1'b0};
  assign en        = q[55] ? ea : ea - 13'd1;
  assign below     = (dbl ? 13'd1 : 13'd897) - en;           // places under the smallest
  assign subnormal = !below[12] && (below != 13'd0);
  assign field     = en - (dbl ? 13'd0 : 13'd896);

  always_comb begin
    qs   = qn;
    lost = 1'b0;
    if (subnormal) begin
      if (below[12:6] != 7'b0) begin
        qs   = 56'b0;
        lost = 1'b1;
      end else begin
        for (int i = 0; i < 6; i++) begin
          if (below[i]) begin
            for (int j = 0; j < (1 << i); j++) begin
              lost = lost | qs[0];
              qs   = {1'b0, qs[55:1]};
            end
          end
        end
      end
    end
  end

  // ------------------------------------------------------------------ ROUND
  logic        exp_big, sticky, r_of, r_uf, r_nx;
  logic [63:0] r_result;
  rv64_fpu_round u_round (
    .dbl(dbl), .rm(rm), .sign(sign), .exp_big(exp_big), .exp(ea[10:0]),
    .sig(q[55:3]), .guard(q[2]), .next(q[1]), .sticky(sticky),
    .result(r_result), .of(r_of), .uf(r_uf), .nx(r_nx));

  // --------------------------------------------------------------- registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= IDLE;
    end else if (kill) begin
      state <= IDLE;
    end else begin
      case (state)
        IDLE:    if (start) state <= PREP;
        PREP:    if (special) state <= DONE;
                 else if (ma[52] && mb[52]) state <= ITER;
        ITER:    if (dbl ? pos[27] : pos[12]) state <= FIX;
        FIX:     state <= ROUND;
        ROUND:   state <= DONE;
        default: if (take) state <= IDLE;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    case (state)
      IDLE: begin
        sqrt <= in_sqrt;
        dbl  <= in_fmt;
        rm   <= in_rm;
        tag  <= in_tag;
        sign <= a_sign ^ (b_sign && !in_sqrt);
        az   <= a_zero;
        ai   <= a_inf;
        an   <= a_nan;
        bz   <= b_zero && !in_sqrt;
        bi   <= b_inf  && !in_sqrt;
        bn   <= b_nan  && !in_sqrt;
        sn   <= a_snan || (b_snan && !in_sqrt);
        ma   <= a_sig;
        mb   <= b_sig | {in_sqrt, 52'b0};        // a square root has no b to normalise
        ea   <= {2'b00, a_exp};
        eb   <= {2'b00, b_exp};
      end
      PREP: begin
        result <= sp_result;
        flags  <= sp_flags;
        pos    <= 28'd1;
        q      <= 56'b0;
        // a square root needs an even exponent: double a if it is odd
        rem    <= (sqrt && !ea[0]) ? {1'b0, ma, 4'b0} : {2'b0, ma, 3'b0};
        if (!ma[52]) begin
          ma <= nrm_out[55:3];
          ea <= ea - {7'b0, nrm_bytes, nrm_bits};
        end else if (!mb[52]) begin
          mb <= nrm_out[55:3];
          eb <= eb - {7'b0, nrm_bytes, nrm_bits};
        end else if (sqrt) begin
          ea <= 13'((ea + 13'd1023) >> 1);       // (cannot be negative)
        end else begin
          ea <= ea - eb + 13'd1023;
        end
      end
      ITER: begin
        rem <= rem1;
        q   <= q1;
        pos <= {pos[26:0], 1'b0};
      end
      FIX: begin
        q       <= qs;
        sticky  <= lost || qs[0] || (rem != 58'b0);
        ea      <= subnormal ? 13'd0 : field;
        exp_big <= !subnormal && ((field[12:11] != 2'b0) || (!dbl && field[10:8] != 3'b0));
      end
      ROUND: begin
        result <= r_result;
        flags  <= {2'b00, r_of, r_uf, r_nx};
      end
      default: ;
    endcase
  end

endmodule
