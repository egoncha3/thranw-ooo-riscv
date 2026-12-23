// rv64_div.sv - M extension divider (DIV[U][W], REM[U][W]), lives in EX
//
// Radix-4 restoring divider with leading-zero skip.
// Divide timing for an instruction sitting in EX:
//   cycle 0        start: latch |operands|, signs, and pre-shift the dividend
//                  past its leading zeros (rounded to a 2-bit boundary)
//   cycles 1..n    two quotient bits per cycle, n = ceil(bits(|a|) / 2)
//   cycle n+1      ready = 1, result valid, instruction leaves EX
// Stall = 1 + n cycles: 1 (a = 0 or b = 0) up to 33 (|a| >= 2^62).
// W forms divide the sign/zero-extended low words (at most 17 cycles) and
// sign-extend the low word of the result. Divide-by-zero and signed overflow
// follow the spec for both widths.
//
// `active` is high while a divide is in flight; the core does not take an
// interrupt then, because the divider cannot be cancelled mid-way.

module rv64_div (
  input  logic        clk,
  input  logic        rst_n,

  input  logic        valid,     // a divide is in EX
  input  logic        advance,   // ...and leaves EX this cycle
  input  logic [1:0]  op,        // funct3[1:0]: 00 DIV, 01 DIVU, 10 REM, 11 REMU
  input  logic        word,      // DIVW, DIVUW, REMW, REMUW
  input  logic [63:0] a_in,      // forwarded rs1
  input  logic [63:0] b_in,      // forwarded rs2

  output logic        ready,     // result valid this cycle (EX may advance)
  output logic        active,    // divide started and not yet consumed
  output logic [63:0] result
);

  // ----------------------------------------------------------------- divide
  logic        div_signed;
  logic        running, done;
  logic [5:0]  count;
  logic [63:0] quo, rem, divisor, dividend_orig;
  logic        neg_q, neg_r, div_by_zero, word_q;

  assign div_signed = !op[0];                    // DIV, REM

  // Operands: W forms use the low words, extended as the op's signedness says
  logic [63:0] a, b;
  assign a = !word ? a_in : div_signed ? {{32{a_in[31]}}, a_in[31:0]} : {32'b0, a_in[31:0]};
  assign b = !word ? b_in : div_signed ? {{32{b_in[31]}}, b_in[31:0]} : {32'b0, b_in[31:0]};

  // Start-cycle values
  logic [63:0] abs_a, abs_b;
  logic [6:0]  a_bits;                           // bit length of |a| (0..64)
  logic [5:0]  n_iter;                           // radix-4 steps (0..32)
  logic [6:0]  pre_shift;

  assign abs_a = (div_signed && a[63]) ? -a : a;
  assign abs_b = (div_signed && b[63]) ? -b : b;

  always_comb begin
    a_bits = 7'd0;
    for (int i = 0; i < 64; i++) begin
      if (abs_a[i]) a_bits = 7'(i + 1);
    end
  end

  assign n_iter    = (b == 64'b0) ? 6'd0 : 6'((a_bits + 7'd1) >> 1);
  assign pre_shift = 7'd64 - {n_iter, 1'b0};

  // One radix-4 step: rem < d is invariant, so {rem, 2 bits} < 4d.
  logic [65:0] rs, d1, d2, d3;
  logic [1:0]  digit;
  /* verilator lint_off UNUSEDSIGNAL */   // < divisor, so top bits are 0
  logic [65:0] rem_next;
  /* verilator lint_on UNUSEDSIGNAL */

  assign rs = {rem, quo[63:62]};
  assign d1 = {2'b00, divisor};
  assign d2 = {1'b0, divisor, 1'b0};
  assign d3 = d1 + d2;

  always_comb begin
    if (rs >= d3)      begin digit = 2'd3; rem_next = rs - d3; end
    else if (rs >= d2) begin digit = 2'd2; rem_next = rs - d2; end
    else if (rs >= d1) begin digit = 2'd1; rem_next = rs - d1; end
    else               begin digit = 2'd0; rem_next = rs;      end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      running       <= 1'b0;
      done          <= 1'b0;
      count         <= 6'd0;
      quo           <= 64'b0;
      rem           <= 64'b0;
      divisor       <= 64'b0;
      dividend_orig <= 64'b0;
      word_q        <= 1'b0;
      neg_q         <= 1'b0;
      neg_r         <= 1'b0;
      div_by_zero   <= 1'b0;
    end else if (valid && !running && !done) begin
      // start
      running       <= (n_iter != 6'd0);
      done          <= (n_iter == 6'd0);
      count         <= n_iter;
      quo           <= abs_a << pre_shift;
      rem           <= 64'b0;
      divisor       <= abs_b;
      dividend_orig <= a;
      neg_q         <= div_signed && (a[63] ^ b[63]);
      neg_r         <= div_signed && a[63];
      div_by_zero   <= (b == 64'b0);
      word_q        <= word;
    end else if (running) begin
      rem   <= rem_next[63:0];
      quo   <= {quo[61:0], digit};
      count <= count - 6'd1;
      if (count == 6'd1) begin
        running <= 1'b0;
        done    <= 1'b1;
      end
    end else if (done && advance) begin
      done <= 1'b0;                              // instruction leaves EX now
    end
  end

  logic [63:0] div_q, div_r, r;
  always_comb begin
    if (div_by_zero) begin
      div_q = 64'hFFFF_FFFF_FFFF_FFFF;
      div_r = dividend_orig;
    end else begin
      div_q = neg_q ? -quo : quo;
      div_r = neg_r ? -rem : rem;
    end
  end

  // ------------------------------------------------------------------ output
  assign ready  = done;
  assign active = running || done;
  assign r      = op[1] ? div_r : div_q;
  assign result = word_q ? {{32{r[31]}}, r[31:0]} : r;

endmodule
