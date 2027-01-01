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
//
// Copies (mv, li 0) run like any other instruction and get a register of their own. But whoever reads the copy
// later takes the source's register instead, and so doesn't wait for the copy, as long as the source hasn't been
// written again. That is always safe: the source's register is freed when the instruction that replaces it
// commits, and everyone who reads it by way of the copy is older than that one. Hence no reference counts. For
// x1..x31 (`rd_q`: the map for readers, `of_q`: whose register that is, its own number if it isn't a copy):
//     rd_q[r] == rat[of_q[r]]
// Readers in the copy's own dispatch group take the copy's register: that keeps their path short.

module rv64_ooo_rename #(
  parameter int ROB = 32,                        // reorder buffer entries (power of two)
  parameter int NA  = 32,                        // architectural registers: 32 or 64
  parameter int RCK = 8,                         // branch checkpoints
  parameter bit COPIES = 1'b1,                   // 0: `cp` is never set, and no map for it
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
  input  logic [W-1:0]      cp,                    // copies x[rs1], or with cp2 x[rs2]
  input  logic [W-1:0]      cp2,
  input  logic [W-1:0][AW-1:0] rs3,                // (fused multiply-add only)
  output logic [W-1:0][PW-1:0] rs1_p,
  output logic [W-1:0][PW-1:0] rs2_p,
  output logic [W-1:0][PW-1:0] rs3_p,
  output logic [W-1:0][PW-1:0] rs1_m,              // the same before this group's own results are looked at (src_dep):
  output logic [W-1:0][PW-1:0] rs2_m,              // enough to look up whether it is ready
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

  logic [31:0][PW-1:0]   rd_q;                   // copies: above
  logic [31:0][4:0]      of_q;
  logic [W-1:0][32*PW-1:0] rd_n;                 // after each slot
  logic [W-1:0][32*5-1:0]  of_n;

  logic [NA*PW-1:0] ck_rat  [RCK];
  logic [32*PW-1:0] ck_rd   [RCK];
  logic [32*5-1:0]  ck_of   [RCK];
  logic [RW:0]       ck_head [RCK];


  // ---------------------------------------------------------------- lookup
  // For reading, entries padded to a power of two: an index into 6- or 7-bit ones would be
  // a multiplication. (A loop comparing the index with every entry number is about 1.5 times as big.)
  localparam int EW = 1 << $clog2(PW);
  logic [NA-1:0][EW-1:0]  rat_r;
  logic [ROB-1:0][EW-1:0] ring_r;
  logic [NA-1:0][EW-1:0]  rd_r;                  // (f registers: as in `rat`)
  logic [NA-1:0][7:0]     of_r;
  for (genvar i = 0; i < NA; i++)  begin : g_rat  assign rat_r[i]  = EW'(rat[i]);  end
  for (genvar i = 0; i < NA; i++)  begin : g_rdr
    if (i < 32 && COPIES) begin : g_x assign rd_r[i] = EW'(rd_q[i]);  assign of_r[i] = 8'(of_q[i]); end
    else        begin : g_f assign rd_r[i] = EW'(rat[i]);   assign of_r[i] = 8'(i); end
  end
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
  // last one of those counts. If one writes what a source is a copy of, it is read from its own register
  logic [W-1:0][PW-1:0] cu;                      // a copy's: what its readers take
  logic [W-1:0][4:0]    co;                      // ... whose that is
  for (genvar i = 0; i < W; i++) begin : g_src
    logic [AW-1:0] a1, a2, a3, ad;
    logic [PW-1:0] m1, m2, m3, md, w1, w2;
    logic [AW-1:0] o1, o2;
    logic          d1, d2, d3, k1, k2;
    assign a1 = rs1[i];
    assign a2 = rs2[i];
    assign a3 = rs3[i];
    assign ad = rd[i];
    assign m1 = PW'(rd_r[a1]);
    assign m2 = PW'(rd_r[a2]);
    assign w1 = PW'(rat_r[a1]);
    assign w2 = PW'(rat_r[a2]);
    assign o1 = AW'(of_r[a1]);
    assign o2 = AW'(of_r[a2]);
    assign m3 = PW'(rat_r[a3]);
    assign md = PW'(rat_r[ad]);
    always_comb begin
      k1 = 1'b0;      k2 = 1'b0;
      for (int j = 0; j < i; j++) begin
        if (rd_we[j] && rd[j] == o1) k1 = 1'b1;
        if (rd_we[j] && rd[j] == o2) k2 = 1'b1;
      end
      rs1_m[i] = k1 ? w1 : m1;  rs2_m[i] = k2 ? w2 : m2;
      rs1_p[i] = rs1_m[i];      rs2_p[i] = rs2_m[i];      rs3_p[i] = m3;  old_p[i] = md;
      d1 = 1'b0;      d2 = 1'b0;      d3 = 1'b0;
      for (int j = 0; j < i; j++) begin
        if (rd_we[j] && rd[j] == a1) begin rs1_p[i] = got[j]; d1 = 1'b1; end
        if (rd_we[j] && rd[j] == a2) begin rs2_p[i] = got[j]; d2 = 1'b1; end
        if (rd_we[j] && rd[j] == a3) begin rs3_p[i] = got[j]; d3 = 1'b1; end
        if (rd_we[j] && rd[j] == ad) old_p[i] = got[j];
      end
    end
    assign src_dep[i] = {d3, d2, d1};

    // A copy of a copy is one of the first source. But if that is what it writes, it isn't a copy any more
    logic [4:0] os;
    logic       bk;
    assign os    = cp2[i] ? ((d2 || k2) ? a2[4:0] : o2[4:0]) : ((d1 || k1) ? a1[4:0] : o1[4:0]);
    assign bk    = !cp[i] || os == ad[4:0];
    assign cu[i] = bk ? got[i] : cp2[i] ? rs2_p[i] : rs1_p[i];
    assign co[i] = bk ? ad[4:0] : os;
  end

  // ------------------------------------------------------------ next state
  // The maps after each slot, as if it and those before it were dispatched. How many are (always the first ones) is
  // known last: it only chooses among them. A checkpoint is saved only if its slot is dispatched, and needn't ask
  for (genvar i = 0; i < W; i++) begin : g_next
    for (genvar r = 0; r < NA; r++) begin : g_r
      logic [PW-1:0] was;
      if (i == 0) begin : g_f assign was = rat[r]; end
      else        begin : g_l assign was = rat_n[i-1][PW*r +: PW]; end
      assign rat_n[i][PW*r +: PW] = (rd_we[i] && rd[i] == AW'(r)) ? got[i] : was;
    end
    for (genvar r = 0; r < 32; r++) begin : g_c
      logic [PW-1:0] mp, own;
      logic [4:0]    of;
      if (i == 0) begin : g_f assign mp = rd_q[r];              assign of = of_q[r];            assign own = rat[r]; end
      else        begin : g_l assign mp = rd_n[i-1][PW*r +: PW]; assign of = of_n[i-1][5*r +: 5]; assign own = rat_n[i-1][PW*r +: PW]; end
      always_comb begin
        rd_n[i][PW*r +: PW] = mp;
        of_n[i][5*r +: 5]   = of;
        if (rd_we[i] && rd[i] == AW'(of)) begin rd_n[i][PW*r +: PW] = own;   of_n[i][5*r +: 5] = 5'(r); end
        if (rd_we[i] && rd[i] == AW'(r))  begin rd_n[i][PW*r +: PW] = cu[i]; of_n[i][5*r +: 5] = co[i]; end
      end
    end
    if (i == 0) begin : g_h0 assign head_n[i] = head        + (RW+1)'(rd_we[i]); end
    else        begin : g_h1 assign head_n[i] = head_n[i-1] + (RW+1)'(rd_we[i]); end
  end
  logic [NA*PW-1:0] rat_nx;
  logic [32*PW-1:0] rd_nx;
  logic [32*5-1:0]  of_nx;
  logic [RW:0]      head_nx;
  always_comb begin
    rat_nx = rat;  rd_nx = rd_q;  of_nx = of_q;  head_nx = head;
    for (int i = 0; i < W; i++)
      if (fire[i]) begin rat_nx = rat_n[i]; rd_nx = rd_n[i]; of_nx = of_n[i]; head_nx = head_n[i]; end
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
      for (int i = 0; i < 32; i++) begin
        rd_q[i] <= PW'(i);
        of_q[i] <= 5'(i);
      end
      head  <= '0;
      chead <= '0;
    end else begin
      arat <= arat_n;
      for (int k = 0; k < W; k++)
        for (int i = 0; i < ROB; i++) if (c_we[k] && cx_ix[k] == RW'(i)) ring[i] <= c_old[k];
      chead <= cx[W];

      if (flush) begin                           // (no commit in the same cycle)
        rat  <= arat;
        for (int i = 0; i < 32; i++) begin
          rd_q[i] <= arat[i];
          of_q[i] <= 5'(i);
        end
        head <= chead;
      end else if (restore) begin
        rat  <= ck_rat[rs_id];
        rd_q <= ck_rd[rs_id];
        of_q <= ck_of[rs_id];
        head <= ck_head[rs_id];
      end else begin
        rat  <= rat_nx;
        rd_q <= rd_nx;
        of_q <= of_nx;
        head <= head_nx;
      end
    end
  end

  logic [NA*PW-1:0] ck_rat_n;
  logic [RW:0]      ck_head_n;
  logic [32*PW-1:0] ck_rd_n;
  logic [32*5-1:0]  ck_of_n;
  always_comb begin
    ck_rat_n  = rat_n[0];
    ck_head_n = head_n[0];
    ck_rd_n   = rd_n[0];
    ck_of_n   = of_n[0];
    for (int i = 1; i < W; i++)
      if (ck_slot == WW'(i)) begin ck_rat_n = rat_n[i]; ck_head_n = head_n[i]; ck_rd_n = rd_n[i]; ck_of_n = of_n[i]; end
  end
  always_ff @(posedge clk) begin                 // guarded by the user's valid bits
    if (ck_save) begin
      ck_rat[ck_id]  <= ck_rat_n;
      ck_head[ck_id] <= ck_head_n;
      ck_rd[ck_id]   <= ck_rd_n;
      ck_of[ck_id]   <= ck_of_n;
    end
  end

endmodule
