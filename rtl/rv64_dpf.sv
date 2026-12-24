// rv64_dpf.sv - data prefetcher: loads that walk through memory in equal steps
//
// A table remembers, by the load's PC, the last address and the step from the one before. Once the
// same step has come three times in a row, the line AHEAD steps further on is asked for (for steps smaller
// than a line: AHEAD lines), within the 4 KiB page. Loads arrive as they look up the D$, also on wrong
// paths and in any order: a wrong guess costs a refill, nothing else.
//
// Everything works from registers, three cycles behind the lookup. The lines wait in a queue of four;
// the D$ takes one when it has nothing better to do. A line that is among the last four isn't asked for again;
// when the queue is full, the oldest is forgotten.
//
// `clear` (a cache-control, atomic or device access is waiting for its turn) empties everything that is
// under way: a line that software has just dropped from the cache must not come back because of a load
// from before that.

module rv64_dpf #(
  parameter int ENTRIES = 64,                    // power of two
  parameter int AHEAD   = 4                      // 1, 2 or 4
)(
  input  logic         clk,
  input  logic         rst_n,
  input  logic         clear,
  input  logic         ld_v,                     // a load from cacheable memory; may repeat
  input  logic [15:0]  ld_pc,                    // PC[16:1]
  input  logic [31:0]  ld_addr,                  // physical
  output logic         req,
  output logic [26:0]  line,
  input  logic         done                      // the D$ has it, or won't fetch it
);

  localparam int IW = $clog2(ENTRIES);
  localparam int PW = 16 - IW;                   // PC tag

  // -------------------------------------------------- 1: the load, registered
  logic         v1;
  logic [15:0]  pc1;
  logic [31:0]  a1;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) v1 <= 1'b0;
    else        v1 <= ld_v && !clear;
  end
  always_ff @(posedge clk) begin
    pc1 <= ld_pc;
    a1  <= ld_addr;
  end

  // ----------------------------------- 2: table. {tag, last address, step, times seen}
  logic [PW+29:0] tab [ENTRIES];                 // LUT-RAM; whatever is in it at the start is harmless
  initial for (int i = 0; i < ENTRIES; i++) tab[i] = '0;
  logic [PW+29:0] e;
  logic [IW-1:0]  ix;
  logic [15:0]    d;
  logic [11:0]    step;
  logic [1:0]     n, n_new;
  logic           known, small_d, same;
  assign ix      = pc1[IW-1:0];
  assign e       = tab[ix];
  assign step    = e[13:2];
  assign n       = e[1:0];
  assign known   = e[PW+29:30] == pc1[15:IW];
  assign d       = a1[15:0] - e[29:14];
  assign small_d = d[15:11] == 5'b0 || d[15:11] == 5'h1F;       // less than half a page
  assign same    = small_d && d[11:0] == step;
  assign n_new   = !same ? 2'd0 : (n == 2'd3) ? 2'd3 : n + 2'd1;
  always_ff @(posedge clk) begin
    if (v1 && !known)          tab[ix] <= {pc1[15:IW], a1[15:0], 14'b0};
    else if (v1 && d != 16'd0) tab[ix] <= {pc1[15:IW], a1[15:0], small_d ? d[11:0] : 12'd0, n_new};
  end

  // ------------------------------------------------------- 3: which line
  logic         v2;
  logic [31:0]  a2;
  logic [11:0]  s2;                              // step, at least a line
  /* verilator lint_off UNUSEDSIGNAL */
  logic [14:0]  t2;                              // place in the page, with bits to see it leave
  /* verilator lint_on UNUSEDSIGNAL */
  logic [26:0]  new_line;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) v2 <= 1'b0;
    else        v2 <= !clear && v1 && known && d != 16'd0 && same && n >= 2'd1;
  end
  always_ff @(posedge clk) begin
    a2 <= a1;
    s2 <= (step[11:5] == 7'd0) ? 12'd32 : (step[11:5] == 7'h7F) ? -12'd32 : step;
  end
  assign t2       = {3'b0, a2[11:0]} + 15'({{3{s2[11]}}, s2} * 15'(AHEAD));
  assign new_line = {a2[31:12], t2[11:5]};

  // --------------------------------------------------------------- queue
  logic [26:0] q [4];
  logic [3:0]  q_v;                              // still to be fetched (the others: only remembered)
  logic [1:0]  q_wr, q_rd;                       // next to be written; the oldest that waits
  logic        push, there;
  always_comb begin
    there = 1'b0;
    for (int i = 0; i < 4; i++) if (q[i] == new_line) there = 1'b1;
    q_rd = q_wr;
    for (int i = 3; i >= 0; i--) if (q_v[q_wr + 2'(i)]) q_rd = q_wr + 2'(i);
  end
  assign push = v2 && t2[14:12] == 3'd0 && !there;
  assign req  = q_v != 4'd0;
  assign line = q[q_rd];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      q_v  <= '0;
      q_wr <= '0;
      for (int i = 0; i < 4; i++) q[i] <= '0;
    end else begin
      if (done) q_v[q_rd] <= 1'b0;
      if (clear) q_v <= '0;
      else if (push) begin
        q[q_wr]   <= new_line;
        q_v[q_wr] <= 1'b1;
        q_wr      <= q_wr + 2'd1;
      end
    end
  end

endmodule
