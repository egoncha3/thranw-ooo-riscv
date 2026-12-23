// rv64_plru.sv - which way of a cache set to replace next (tree pseudo-LRU)
//
// One bit per set for 2 ways (true LRU), three for 4: `top` names the half
// to replace in, `lo` / `hi` the way within each half. Using a way points
// the bits on its path away from it. R lookups, T updates per cycle; of
// two updates to the same set, the one with the higher number counts.

module rv64_plru #(
  parameter int SETS = 128,
  parameter int WAYS = 4,                        // 2 or 4
  parameter int R    = 1,
  parameter int T    = 1,
  parameter int IW   = $clog2(SETS)              // (derived)
)(
  input  logic                   clk,
  input  logic                   rst_n,
  input  logic [R-1:0][IW-1:0]   r_idx,
  output logic [R-1:0][WAYS-1:0] r_way,          // one-hot: replace this one
  input  logic [T-1:0]           t_en,
  input  logic [T-1:0][IW-1:0]   t_idx,
  input  logic [T-1:0][WAYS-1:0] t_way           // one-hot: this one was used
);

  logic [SETS-1:0] top;                          // 1: replace in the upper half
  logic [T-1:0]    t_low;                        // a way of the lower half was used
  for (genvar g = 0; g < T; g++) begin : g_low
    assign t_low[g] = |t_way[g][WAYS/2-1:0];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) top <= '0;
    else for (int t = 0; t < T; t++) if (t_en[t]) top[t_idx[t]] <= t_low[t];
  end

  if (WAYS == 2) begin : g_2
    for (genvar g = 0; g < R; g++) begin : g_r
      assign r_way[g] = {top[r_idx[g]], !top[r_idx[g]]};
    end
  end else begin : g_4
    logic [SETS-1:0] lo, hi;                     // 1: replace the upper way of the half
    logic [T-1:0]    t_w0, t_w2;
    for (genvar g = 0; g < T; g++) begin : g_t
      assign t_w0[g] = t_way[g][0];
      assign t_w2[g] = t_way[g][2];
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        lo <= '0;
        hi <= '0;
      end else for (int t = 0; t < T; t++) if (t_en[t]) begin
        if (t_low[t]) lo[t_idx[t]] <= t_w0[t];
        else          hi[t_idx[t]] <= t_w2[t];
      end
    end
    for (genvar g = 0; g < R; g++) begin : g_r
      logic a, b, c;
      assign a = top[r_idx[g]];
      assign b = lo[r_idx[g]];
      assign c = hi[r_idx[g]];
      assign r_way[g] = {a && c, a && !c, !a && b, !a && !b};
    end
  end

endmodule
