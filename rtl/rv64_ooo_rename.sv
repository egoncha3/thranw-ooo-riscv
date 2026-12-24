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
  parameter int KW  = $clog2(RCK),               // (derived)
  parameter int RW  = $clog2(ROB),               // (derived)
  parameter int AW  = $clog2(NA),                // (derived)
  parameter int PW  = $clog2(NA + ROB)           // (derived) physical register numbers
)(
  input  logic          clk,
  input  logic          rst_n,

  // Up to two instructions per cycle, slot 0 older
  input  logic [1:0]      fire,                  // dispatched this cycle
  input  logic [1:0]      rd_we,                 // writes rd (rd != x0)
  input  logic [1:0][AW-1:0] rd,
  input  logic [1:0][AW-1:0] rs1,
  input  logic [1:0][AW-1:0] rs2,
  input  logic [1:0][AW-1:0] rs3,                // (fused multiply-add only)
  output logic [1:0][PW-1:0] rs1_p,
  output logic [1:0][PW-1:0] rs2_p,
  output logic [1:0][PW-1:0] rs3_p,
  output logic [1:0][PW-1:0] rd_p,                  // new register
  output logic [1:0][PW-1:0] old_p,                 // the one it replaces
  output logic [2:0]      src1_dep,              // slot 1 reads slot 0's result {rs3, rs2, rs1}
  output logic [RW:0]      free_cnt,

  // Save a checkpoint after slot ck_slot's rename
  input  logic          ck_save,
  input  logic          ck_slot,
  input  logic [KW-1:0] ck_id,

  // Recovery
  input  logic          restore,                 // to checkpoint rs_id
  input  logic [KW-1:0] rs_id,
  input  logic          flush,                   // to the committed state

  // Commit, slot 0 older
  input  logic [1:0]      c_we,
  input  logic [1:0][AW-1:0] c_rd,
  input  logic [1:0][PW-1:0] c_new,
  input  logic [1:0][PW-1:0] c_old
);

  logic [NA-1:0][PW-1:0] rat, arat, rat1, rat2, arat_n;
  logic [ROB-1:0][PW-1:0] ring;
  logic [RW:0]       head, chead, head1, head2;   // wrap bit + index

  logic [NA*PW-1:0] ck_rat  [RCK];
  logic [RW:0]       ck_head [RCK];

  assign free_cnt = (RW+1)'(ROB) - (head - chead);

  // ---------------------------------------------------------------- lookup
  // For reading, entries padded to a power of two: an index into 6- or 7-bit ones would be
  // a multiplication. (A loop comparing the index with every entry number is about 1.5 times as big.)
  localparam int EW = 1 << $clog2(PW);
  logic [NA-1:0][EW-1:0]  rat_r;
  logic [ROB-1:0][EW-1:0] ring_r;
  for (genvar i = 0; i < NA; i++)  begin : g_rat  assign rat_r[i]  = EW'(rat[i]);  end
  for (genvar i = 0; i < ROB; i++) begin : g_ring assign ring_r[i] = EW'(ring[i]); end

  logic [PW-1:0] new0, new1, next1;
  logic [RW-1:0] hx, hx1;
  assign hx    = head[RW-1:0];
  assign hx1   = hx + 1'b1;
  assign new0  = PW'(ring_r[hx]);
  assign next1 = PW'(ring_r[hx1]);
  assign new1  = rd_we[0] ? next1 : new0;
  assign rd_p  = {rd_we[1] ? new1 : PW'(0), rd_we[0] ? new0 : PW'(0)};

  logic dep1, dep2, dep3, depd;
  assign dep1 = rd_we[0] && (rs1[1] == rd[0]);
  assign dep2 = rd_we[0] && (rs2[1] == rd[0]);
  assign depd = rd_we[0] && (rd[1] == rd[0]);
  assign dep3 = rd_we[0] && (rs3[1] == rd[0]);
  assign src1_dep = {dep3, dep2, dep1};

  assign rs1_p[0] = PW'(rat_r[rs1[0]]);
  assign rs2_p[0] = PW'(rat_r[rs2[0]]);
  assign rs3_p[0] = PW'(rat_r[rs3[0]]);
  assign rs3_p[1] = dep3 ? new0 : PW'(rat_r[rs3[1]]);
  assign old_p[0] = PW'(rat_r[rd[0]]);
  assign rs1_p[1] = dep1 ? new0 : PW'(rat_r[rs1[1]]);
  assign rs2_p[1] = dep2 ? new0 : PW'(rat_r[rs2[1]]);
  assign old_p[1] = depd ? new0 : PW'(rat_r[rd[1]]);

  // ------------------------------------------------------------ next state
  logic [RW-1:0] cx1;                            // ring slot for c_old[1]
  assign cx1 = chead[RW-1:0] + RW'(c_we[0]);
  always_comb begin
    rat1 = rat;
    for (int i = 0; i < NA; i++) if (fire[0] && rd_we[0] && rd[0] == AW'(i)) rat1[i] = new0;
    rat2 = rat1;
    for (int i = 0; i < NA; i++) if (fire[1] && rd_we[1] && rd[1] == AW'(i)) rat2[i] = new1;
    arat_n = arat;
    for (int i = 0; i < NA; i++) begin
      if (c_we[0] && c_rd[0] == AW'(i)) arat_n[i] = c_new[0];
      if (c_we[1] && c_rd[1] == AW'(i)) arat_n[i] = c_new[1];
    end
  end
  assign head1 = head  + (RW+1)'(fire[0] && rd_we[0]);
  assign head2 = head1 + (RW+1)'(fire[1] && rd_we[1]);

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
      for (int i = 0; i < ROB; i++) begin
        if (c_we[0] && chead[RW-1:0] == RW'(i)) ring[i] <= c_old[0];
        if (c_we[1] && cx1 == RW'(i))           ring[i] <= c_old[1];
      end
      chead <= chead + (RW+1)'(c_we[0]) + (RW+1)'(c_we[1]);

      if (flush) begin                           // (no commit in the same cycle)
        rat  <= arat;
        head <= chead;
      end else if (restore) begin
        rat  <= ck_rat[rs_id];
        head <= ck_head[rs_id];
      end else begin
        rat  <= rat2;
        head <= head2;
      end
    end
  end

  always_ff @(posedge clk) begin                 // guarded by the user's valid bits
    if (ck_save) begin
      ck_rat[ck_id]  <= ck_slot ? rat2  : rat1;
      ck_head[ck_id] <= ck_slot ? head2 : head1;
    end
  end

endmodule
