// rv64_fpu_unpack.sv - take one FP register value apart
//
// Purely combinational. Both formats come out in one form: the exponent has
// the bias of D (1023) and the significand has 53 bits, S values at the top.
// Subnormals are not shifted: they get the smallest normal exponent and a 0 in
// front, so value = sig * 2^(exp - 1023 - 52) always holds.
// An S value whose upper 32 bits are not all ones counts as the canonical NaN.

module rv64_fpu_unpack (
  input  logic        dbl,       // the value is a D
  input  logic [63:0] raw,

  output logic        sign,
  output logic [10:0] exp,       // meaningless for infinities and NaNs
  output logic [52:0] sig,
  output logic        is_zero,
  output logic        is_sub,    // subnormal, not zero
  output logic        is_inf,
  output logic        is_nan,
  output logic        is_snan,
  output logic        unboxed    // S, but not NaN-boxed
);

  logic e_zero, e_ones, f_zero, quiet;

  assign unboxed = !dbl && (raw[63:32] != 32'hFFFF_FFFF);
  assign e_zero  = dbl ? (raw[62:52] == 11'b0)     : (raw[30:23] == 8'b0);
  assign e_ones  = dbl ? (raw[62:52] == 11'h7FF)   : (raw[30:23] == 8'hFF);
  assign f_zero  = dbl ? (raw[51:0]  == 52'b0)     : (raw[22:0]  == 23'b0);
  assign quiet   = dbl ? raw[51] : raw[22];

  assign sign = (dbl ? raw[63] : raw[31]) && !unboxed;

  // S: exponent + 896 (= 1023 - 127) without an adder
  assign exp = (dbl ? raw[62:52] : {raw[30], {3{!raw[30]}}, raw[29:23]}) | {10'b0, e_zero};
  assign sig = {!e_zero, dbl ? raw[51:0] : {raw[22:0], 29'b0}};

  assign is_zero = !unboxed && e_zero && f_zero;
  assign is_sub  = !unboxed && e_zero && !f_zero;
  assign is_inf  = !unboxed && e_ones && f_zero;
  assign is_nan  = unboxed || (e_ones && !f_zero);
  assign is_snan = !unboxed && e_ones && !f_zero && !quiet;

endmodule
