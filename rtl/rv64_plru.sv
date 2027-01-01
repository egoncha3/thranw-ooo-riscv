// rv64_plru.sv - which way of a cache set to replace next (tree pseudo-LRU)
//
// One bit per set for 2 ways (true LRU), three for 4, seven for 8: `top` names the half
// to replace in, `lo` / `hi` the way within each half (8 ways: the quarter, `q` the way in it). Using a way points
// the bits on its path away from it. R lookups, T updates per cycle; of
// two updates to the same set, the one with the higher number counts.

module rv64_plru #(
  parameter int SETS = 128,
  parameter int WAYS = 4,                        // 2, 4 or 8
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

  // What was used counts a cycle later: known late (a tag compare), and wanted by every set's bits
  logic [T-1:0]           q_en;
  logic [T-1:0][IW-1:0]   q_idx;
  logic [T-1:0][WAYS-1:0] q_way;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) q_en <= '0;
    else        q_en <= t_en;
  end
  always_ff @(posedge clk) begin
    q_idx <= t_idx;
    q_way <= t_way;
  end

  // Which set that is, decoded once for each update. (Written as `x[q_idx[t]] <= ...`, Vivado took 15 LUTs for each
  // bit of the D$'s, three times what Yosys does)
  logic [T-1:0][SETS-1:0] m;
  for (genvar g = 0; g < T; g++) begin : g_dec
    assign m[g] = SETS'(q_en[g]) << q_idx[g];
  end

  logic [SETS-1:0] top, top_nx;                  // 1: replace in the upper half
  logic [T-1:0]    t_low;                        // a way of the lower half was used
  for (genvar g = 0; g < T; g++) begin : g_low
    assign t_low[g] = |q_way[g][WAYS/2-1:0];
  end

  always_comb begin
    top_nx = top;
    for (int t = 0; t < T; t++) top_nx = (top_nx & ~m[t]) | (m[t] & {SETS{t_low[t]}});
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) top <= '0;
    else        top <= top_nx;
  end

  if (WAYS == 2) begin : g_2
    for (genvar g = 0; g < R; g++) begin : g_r
      assign r_way[g] = {top[r_idx[g]], !top[r_idx[g]]};
    end
  end else if (WAYS == 4) begin : g_4
    logic [SETS-1:0] lo, hi, lo_nx, hi_nx;       // 1: replace the upper way of the half
    logic [T-1:0]    t_w0, t_w2;
    for (genvar g = 0; g < T; g++) begin : g_t
      assign t_w0[g] = q_way[g][0];
      assign t_w2[g] = q_way[g][2];
    end
    always_comb begin
      lo_nx = lo;
      hi_nx = hi;
      for (int t = 0; t < T; t++)
        if (t_low[t]) lo_nx = (lo_nx & ~m[t]) | (m[t] & {SETS{t_w0[t]}});
        else          hi_nx = (hi_nx & ~m[t]) | (m[t] & {SETS{t_w2[t]}});
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        lo <= '0;
        hi <= '0;
      end else begin
        lo <= lo_nx;
        hi <= hi_nx;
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

  if (WAYS == 8) begin : g_8
    logic [SETS-1:0]   lo, hi, lo_nx, hi_nx;     // 1: replace in the upper quarter of the half
    logic [4*SETS-1:0] q, q_nx;                        // {quarter, set}; 1: replace the quarter's upper way
    logic [T-1:0]      t_lo, t_hi, t_even;
    logic [2*T-1:0]    t_q;                      // the quarter used
    for (genvar g = 0; g < T; g++) begin : g_t
      assign t_lo[g]        = |q_way[g][1:0];
      assign t_hi[g]        = |q_way[g][5:4];
      assign t_even[g]      = q_way[g][0] || q_way[g][2] || q_way[g][4] || q_way[g][6];
      assign t_q[2*g +: 2]  = {!t_low[g], |q_way[g][7:6] || |q_way[g][3:2]};
    end
    always_comb begin
      lo_nx = lo;
      hi_nx = hi;
      q_nx  = q;
      for (int t = 0; t < T; t++) begin
        if (t_low[t]) lo_nx = (lo_nx & ~m[t]) | (m[t] & {SETS{t_lo[t]}});
        else          hi_nx = (hi_nx & ~m[t]) | (m[t] & {SETS{t_hi[t]}});
        for (int k = 0; k < 4; k++) if (t_q[2*t +: 2] == 2'(k)) 
          q_nx[SETS*k +: SETS] = (q_nx[SETS*k +: SETS] & ~m[t]) | (m[t] & {SETS{t_even[t]}});
      end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        lo <= '0;
        hi <= '0;
        q  <= '0;
      end else begin
        lo <= lo_nx;
        hi <= hi_nx;
        q  <= q_nx;
      end
    end
    for (genvar g = 0; g < R; g++) begin : g_r
      logic       a, b, c;
      logic [3:0] e;
      assign a = top[r_idx[g]];
      assign b = lo[r_idx[g]];
      assign c = hi[r_idx[g]];
      for (genvar k = 0; k < 4; k++) begin : g_q
        assign e[k] = q[{2'(k), r_idx[g]}];
      end
      assign r_way[g] = { a &&  c &&  e[3],  a &&  c && !e[3],  a && !c &&  e[2],  a && !c && !e[2],
                         !a &&  b &&  e[1], !a &&  b && !e[1], !a && !b &&  e[0], !a && !b && !e[0]};
    end
  end

endmodule
