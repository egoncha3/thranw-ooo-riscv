// rv64_fpu_round.sv - round a normalised result and pack it as S or D
//
// Purely combinational; used by rv64_fpu and rv64_fdivsqrt.
//
// The significand has its leading 1 in sig[52]. A result below the smallest
// normal number has a 0 there and exp = 0. S results use sig[52:29]; what is
// below only matters for rounding.
//
// Underflow: RISC-V detects tininess after rounding, as if the exponent had no
// lower limit. So a result just below the smallest normal number is not tiny if
// it would round up to that number with one more bit of precision. That is why
// the first two bits below the last place come in separately from the rest.

module rv64_fpu_round
  import rv64_fpu_pkg::*;
(
  input  logic        dbl,       // result format
  input  logic [2:0]  rm,        // RM_*
  input  logic        sign,
  input  logic        exp_big,   // the exponent does not even fit its field
  input  logic [10:0] exp,       // biased for the result format
  input  logic [52:0] sig,
  input  logic        guard,     // the first bit below sig,
  input  logic        next,      // the second,
  input  logic        sticky,    // and whether any lower one is set

  output logic [63:0] result,    // S results are NaN-boxed
  output logic        of,
  output logic        uf,
  output logic        nx
);

  // Last place, first and second bit below it, and the rest
  logic l, g, r, s;
  assign l = dbl ? sig[0] : sig[29];
  assign g = dbl ? guard  : sig[28];
  assign r = dbl ? next   : sig[27];
  assign s = dbl ? sticky : ((sig[26:0] != 27'b0) || guard || next || sticky);

  logic inexact, away, inc, inc_fine, ones, tiny;
  assign inexact = g || r || s;
  assign away    = (rm == RM_RUP && !sign) || (rm == RM_RDN && sign);
  assign inc     = (rm == RM_RNE && g && (l || r || s)) || (rm == RM_RMM && g) ||
                   (away && inexact);

  // Tininess: 0.111..1 (all the bits, then guard) that a rounding one place
  // lower would carry into the leading place
  assign ones     = (sig[51:29] == 23'h7F_FFFF) && (!dbl || sig[28:0] == 29'h1FFF_FFFF) && g;
  assign inc_fine = ((rm == RM_RNE || rm == RM_RMM) && r) || (away && (r || s));
  assign tiny     = !sig[52] && !(ones && inc_fine);

  // The carry runs through the unused low bits of an S result, and from the
  // fraction into the exponent
  logic [62:0] packed_up;
  assign packed_up = {exp, sig[51:29], dbl ? sig[28:0] : 29'h1FFF_FFFF} + {62'b0, inc};

  logic too_big, to_inf;
  assign too_big = exp_big ||                    // or is all ones, before or after rounding
                   (dbl ? (exp       == 11'h7FF) : (exp[7:0]         == 8'hFF)) ||
                   (dbl ? (packed_up[62:52] == 11'h7FF) : (packed_up[59:52] == 8'hFF));
  assign to_inf  = (rm == RM_RNE) || (rm == RM_RMM) || away;

  always_comb begin
    if (dbl)
      result = {sign, !too_big ? packed_up : {10'h3FF, to_inf, {52{!to_inf}}}};
    else
      result = {32'hFFFF_FFFF, sign,
                !too_big ? packed_up[59:29] : {7'h7F, to_inf, {23{!to_inf}}}};
  end

  assign of = too_big;
  assign uf = tiny && inexact;
  assign nx = inexact || too_big;

endmodule
