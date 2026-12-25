// rv64_ooo_rename.sv - register renaming: maps, free ring, branch checkpoints
//
// NA architectural registers: x0..x31, and with floating point f0..f31 behind them.
// NA + ROB physical registers: p0 is x0 (always 0, never allocated), and ROB
// of the others are free when nothing is in flight, so dispatch runs out of
// ROB entries first. The free ring has one slot per free register:
//     chead .. head-1 : registers allocated to instructions in flight
//     head  .. chead+ROB-1 : free
// Dispatch takes from head. Commit writes the register that the instruction
// replaced into slot chead and advances it. Recovery moves head back.

module rv64_ooo_rename #(
  parameter int ROB = 32,                        // reorder buffer entries (power of two)
  parameter int NA  = 32,                        // architectural registers: 32 or 64
  parameter int RCK = 8,                         // branch checkpoints
  parameter int W   = 3,                         // instructions per cycle: 2 or 3
  parameter int WW  = $clog2(W),                 // (derived)
  parameter int KW  = $clog2(RCK),               // (derived)
  parameter int RW  = $clog2(ROB),               // (derived)
  parameter int AW  = $clog2(NA),                // (derived)
  parameter int PW  = $clog2(NA + ROB)           // (derived) physical register numbers
)(
  input  logic          clk,
  input  logic          rst_n,

  // Up to W instructions per cycle, slot 0 older
  input  logic [W-1:0]      fire,                  // dispatched this cycle
  input  logic [W-1:0]      rd_we,                 // writes rd (rd != x0)
  input  logic [W-1:0][AW-1:0] rd,
  input  logic [W-1:0][AW-1:0] rs1,
  input  logic [W-1:0][AW-1:0] rs2,
  input  logic [W-1:0][AW-1:0] rs3,                // (fused multiply-add only)
  output logic [W-1:0][PW-1:0] rs1_p,
  output logic [W-1:0][PW-1:0] rs2_p,
  output logic [W-1:0][PW-1:0] rs3_p,
  output logic [W-1:0][PW-1:0] rd_p,                  // new register
  output logic [W-1:0][PW-1:0] old_p,                 // the one it replaces
  output logic [W-1:0][2:0]  src_dep,            // {rs3, rs2, rs1} is the result of an earlier slot

  // Save a checkpoint after slot ck_slot's rename
  input  logic          ck_save,
  input  logic [WW-1:0] ck_slot,
  input  logic [KW-1:0] ck_id,

  // Recovery
  input  logic          restore,                 // to checkpoint rs_id
  input  logic [KW-1:0] rs_id,
  input  logic          flush,                   // to the committed state

  // Commit, slot 0 older
  input  logic [W-1:0]      c_we,
  input  logic [W-1:0][AW-1:0] c_rd,
  input  logic [W-1:0][PW-1:0] c_new,
  input  logic [W-1:0][PW-1:0] c_old
);

  logic [NA-1:0][PW-1:0] rat, arat, arat_n;
  logic [W-1:0][NA*PW-1:0] rat_n;                // the map after each slot
  logic [W-1:0][RW:0]      head_n;               // ... and the free ring's head
  logic [ROB-1:0][PW-1:0] ring;
  logic [RW:0]       head, chead;                 // wrap bit + index

  logic [NA*PW-1:0] ck_rat  [RCK];
  logic [RW:0]       ck_head [RCK];


  // ---------------------------------------------------------------- lookup
  // For reading, entries padded to a power of two: an index into 6- or 7-bit ones would be
  // a multiplication. (A loop comparing the index with every entry number is about 1.5 times as big.)
  localparam int EW = 1 << $clog2(PW);
  logic [NA-1:0][EW-1:0]  rat_r;
  logic [ROB-1:0][EW-1:0] ring_r;
  for (genvar i = 0; i < NA; i++)  begin : g_rat  assign rat_r[i]  = EW'(rat[i]);  end
  for (genvar i = 0; i < ROB; i++) begin : g_ring assign ring_r[i] = EW'(ring[i]); end

  // New registers: slot i takes the one behind those of the slots before it
  logic [W-1:0][PW-1:0] nw;                      // the next ones in the ring
  logic [W-1:0][PW-1:0] got;                     // each slot's
  for (genvar i = 0; i < W; i++) begin : g_new
    logic [RW-1:0] hx;
    assign hx    = head[RW-1:0] + RW'(i);
    assign nw[i] = PW'(ring_r[hx]);
    if (i == 0)      begin : g_0 assign got[i] = nw[0]; end
    else if (i == 1) begin : g_1 assign got[i] = rd_we[0] ? nw[1] : nw[0]; end
    else             begin : g_2
      assign got[i] = (rd_we[0] && rd_we[1]) ? nw[2] : (rd_we[0] || rd_we[1]) ? nw[1] : nw[0];
    end
    assign rd_p[i] = rd_we[i] ? got[i] : PW'(0);
  end

  // Sources and the replaced register: from the map, unless a slot before writes them. The
  // last one of those counts
  for (genvar i = 0; i < W; i++) begin : g_src
    logic [AW-1:0] a1, a2, a3, ad;
    logic [PW-1:0] m1, m2, m3, md;
    logic          d1, d2, d3;
    assign a1 = rs1[i];
    assign a2 = rs2[i];
    assign a3 = rs3[i];
    assign ad = rd[i];
    assign m1 = PW'(rat_r[a1]);
    assign m2 = PW'(rat_r[a2]);
    assign m3 = PW'(rat_r[a3]);
    assign md = PW'(rat_r[ad]);
    always_comb begin
      rs1_p[i] = m1;  rs2_p[i] = m2;  rs3_p[i] = m3;  old_p[i] = md;
      d1 = 1'b0;      d2 = 1'b0;      d3 = 1'b0;
      for (int j = 0; j < i; j++) begin
        if (rd_we[j] && rd[j] == a1) begin rs1_p[i] = got[j]; d1 = 1'b1; end
        if (rd_we[j] && rd[j] == a2) begin rs2_p[i] = got[j]; d2 = 1'b1; end
        if (rd_we[j] && rd[j] == a3) begin rs3_p[i] = got[j]; d3 = 1'b1; end
        if (rd_we[j] && rd[j] == ad) old_p[i] = got[j];
      end
    end
    assign src_dep[i] = {d3, d2, d1};
  end

  // ------------------------------------------------------------ next state
  for (genvar i = 0; i < W; i++) begin : g_next
    for (genvar r = 0; r < NA; r++) begin : g_r
      logic [PW-1:0] was;
      if (i == 0) begin : g_f assign was = rat[r]; end
      else        begin : g_l assign was = rat_n[i-1][PW*r +: PW]; end
      assign rat_n[i][PW*r +: PW] = (fire[i] && rd_we[i] && rd[i] == AW'(r)) ? got[i] : was;
    end
    if (i == 0) begin : g_h0 assign head_n[i] = head        + (RW+1)'(fire[i] && rd_we[i]); end
    else        begin : g_h1 assign head_n[i] = head_n[i-1] + (RW+1)'(fire[i] && rd_we[i]); end
  end
  // Commit: ring slots for the replaced registers
  logic [W:0][RW:0] cx;
  logic [W-1:0][RW-1:0] cx_ix;                   // (without the wrap bit)
  assign cx[0] = chead;
  for (genvar i = 0; i < W; i++) begin : g_cx
    assign cx[i+1]  = cx[i] + (RW+1)'(c_we[i]);
    assign cx_ix[i] = cx[i][RW-1:0];
  end
  always_comb begin
    arat_n = arat;
    for (int k = 0; k < W; k++)
      for (int i = 0; i < NA; i++) if (c_we[k] && c_rd[k] == AW'(i)) arat_n[i] = c_new[k];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NA; i++) begin
        rat[i]  <= PW'(i);
        arat[i] <= PW'(i);
      end
      for (int i = 0; i < ROB; i++) ring[i] <= PW'(i + NA);
      head  <= '0;
      chead <= '0;
    end else begin
      arat <= arat_n;
      for (int k = 0; k < W; k++)
        for (int i = 0; i < ROB; i++) if (c_we[k] && cx_ix[k] == RW'(i)) ring[i] <= c_old[k];
      chead <= cx[W];

      if (flush) begin                           // (no commit in the same cycle)
        rat  <= arat;
        head <= chead;
      end else if (restore) begin
        rat  <= ck_rat[rs_id];
        head <= ck_head[rs_id];
      end else begin
        rat  <= rat_n[W-1];
        head <= head_n[W-1];
      end
    end
  end

  logic [NA*PW-1:0] ck_rat_n;
  logic [RW:0]      ck_head_n;
  always_comb begin
    ck_rat_n  = rat_n[0];
    ck_head_n = head_n[0];
    for (int i = 1; i < W; i++)
      if (ck_slot == WW'(i)) begin ck_rat_n = rat_n[i]; ck_head_n = head_n[i]; end
  end
  always_ff @(posedge clk) begin                 // guarded by the user's valid bits
    if (ck_save) begin
      ck_rat[ck_id]  <= ck_rat_n;
      ck_head[ck_id] <= ck_head_n;
    end
  end

endmodule
