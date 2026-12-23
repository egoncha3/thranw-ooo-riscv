// rv64_ooo_iq.sv - unified issue queue: wakeup and oldest-first select
//
// An entry holds an instruction's ROB number, class, source tags with ready
// bits and destination tag; everything else is read by ROB number at issue.
// Classes: ALU (either ALU port), P0 (port 0 only: branches, MUL, DIV, floating
// point) and MEM. Only floating point (fused multiply-add) has a third source.
//
// Wakeup: a tag on `wk` makes matching sources ready from the next cycle on.
// `ld_tag` is the destination of the load that is in the D$ lookup right now:
// it counts as ready for this cycle's select, and if the lookup turns out to
// miss (`ld_hit` = 0) whatever was selected with its help is cancelled. The
// issued operand then has its `_ld` flag set: the value is taken from the
// load's align stage in the next cycle.
//
// Memory instructions issue through port 2 as soon as their address operand is
// ready, oldest first, but not necessarily in program order. They stay in the
// queue until the load/store unit reports back:
//   done   : a load got its data or a place in the load-miss queue, a store its
//            address translated, a special access finished
//   retry  : it can't go on now and must not block the port, because something
//            older may need it. It comes back when it is the oldest memory
//            instruction in the queue (`_old`), or when a store has got its
//            data (`_data`).
// Order:
//   - stores compute addresses in any order; their data goes through port 3
//     independently
//   - loads may pass older stores whose address isn't known yet (the load/store
//     unit finds out if that was wrong), unless `d_wait` says that this load
//     has been caught before
//   - nothing passes an atomic, and an atomic passes nothing

module rv64_ooo_iq #(
  parameter int ROB     = 32,
  parameter int ENTRIES = 16,
  parameter int NWK     = 6,
  parameter int NA      = 32,                    // architectural registers
  parameter int RW      = $clog2(ROB),           // (derived)
  parameter int PW      = $clog2(NA + ROB),
  parameter int EW      = $clog2(ENTRIES)
)(
  input  logic            clk,
  input  logic            rst_n,
  input  logic [RW-1:0]      rob_head,              // for ages

  // Dispatch, up to two
  input  logic [1:0]      d_valid,
  input  logic [1:0][RW-1:0] d_rob,
  input  logic [1:0][1:0] d_cls,
  input  logic [1:0]      d_st,                  // store
  input  logic [1:0]      d_amo,                 // atomic
  input  logic [1:0]      d_wait,                // load: wait for older store addresses
  input  logic [1:0][PW-1:0] d_s1,
  input  logic [1:0][PW-1:0] d_s2,
  input  logic [1:0][PW-1:0] d_s3,
  input  logic [1:0]      d_r1,                  // ready already (wakeups of this
  input  logic [1:0]      d_r2,                  // cycle included)
  input  logic [1:0]      d_r3,
  input  logic [1:0][PW-1:0] d_d,                   // destination (p0: none)
  output logic [1:0]      space,                 // free entries: 0, 1, 2 or more

  // Wakeup
  input  logic [NWK-1:0]      wk_v,
  input  logic [NWK-1:0][PW-1:0] wk_tag,
  input  logic                ld_v,
  input  logic [PW-1:0]          ld_tag,
  input  logic                ld_hit,

  // Issue: port 0 (ALU, P0), port 1 (ALU), port 2 (MEM), port 3 (store data)
  input  logic [ROB-1:0]  p0_wait,               // by ROB number: port 0 can't take it now
  input  logic            mem_ok,                // the AGU can take one
  output logic [3:0]      i_valid,
  output logic [3:0][RW-1:0] i_rob,
  output logic [3:0][PW-1:0] i_s1,
  output logic [3:0][PW-1:0] i_s2,
  output logic [3:0]      i_s1_ld,
  output logic [3:0]      i_s2_ld,
  output logic [PW-1:0]   i_s3,                  // port 0 only
  output logic            i_s3_ld,
  output logic [3:0][PW-1:0] i_d,
  output logic [EW-1:0]   i_ix,                  // port 2: entry number, for the answer

  // Answers of the load/store unit: from the AGU and from the lookup stage
  input  logic            ag_done,
  input  logic            ag_retry_old,
  input  logic [EW-1:0]   ag_ix,
  input  logic            lk_done,
  input  logic            lk_retry_data,
  input  logic [EW-1:0]   lk_ix,
  input  logic            st_data,               // some store gets its data this cycle
  output logic            old_v,                 // oldest memory instruction that isn't
  output logic [RW-1:0]   old_rob,               // done (stores: address)

  // Squash
  input  logic            kill,                  // younger than kill_rob
  input  logic [RW-1:0]      kill_rob,
  input  logic            flush                  // everything
);

  localparam logic [1:0] CLS_ALU = 2'd0, CLS_P0 = 2'd1, CLS_MEM = 2'd2;

  logic [ENTRIES-1:0]      v, r1, r2, r3;
  logic [ENTRIES-1:0][RW-1:0] rob;
  logic [ENTRIES-1:0][1:0] cls;
  logic [ENTRIES-1:0][PW-1:0] s1, s2, s3, d;
  // memory instructions only
  logic [ENTRIES-1:0]      st, amo, wt;          // kind; load must wait for store addresses
  logic [ENTRIES-1:0]      fl;                   // in the AGU or lookup stage
  logic [ENTRIES-1:0]      ad, dd;               // store: address known, data sent
  logic [ENTRIES-1:0]      ho, hd;               // held until oldest / until some store data

  // ------------------------------------------------------ per-entry status
  logic [ENTRIES-1:0]      ok1, ok2, ok3, ready; // these count the load in lookup
  logic [ENTRIES-1:0]      w1, w2, w3, young, todo;
  logic [ENTRIES-1:0][RW-1:0] age;
  logic [RW-1:0]              kill_age;
  assign kill_age = kill_rob - rob_head;

  for (genvar g = 0; g < ENTRIES; g++) begin : g_e
    logic [NWK-1:0] m1, m2, m3;
    for (genvar w = 0; w < NWK; w++) begin : g_w
      assign m3[w] = wk_v[w] && (wk_tag[w] == s3[g]);
      assign m1[w] = wk_v[w] && (wk_tag[w] == s1[g]);
      assign m2[w] = wk_v[w] && (wk_tag[w] == s2[g]);
    end
    assign w1[g]    = (m1 != '0);
    assign w2[g]    = (m2 != '0);
    assign w3[g]    = (m3 != '0);
    assign ok1[g]   = r1[g] || (ld_v && ld_tag == s1[g]);
    assign ok2[g]   = r2[g] || (ld_v && ld_tag == s2[g]);
    assign ok3[g]   = r3[g] || (ld_v && ld_tag == s3[g]);
    assign ready[g] = v[g] && ok1[g] && (ok2[g] || st[g]) && ok3[g];
    assign age[g]   = rob[g] - rob_head;
    assign young[g] = age[g] > kill_age;
    assign todo[g]  = v[g] && (cls[g] == CLS_MEM) && !ad[g];
  end

  // --------------------------------------------- memory: who may go when
  // Oldest instruction not done, oldest atomic not done, oldest store without
  // an address (each as valid + age)
  logic          amo_v, sta_v;
  logic [RW-1:0] old_age, amo_age, sta_age;
  logic [ENTRIES-1:0] may;
  always_comb begin
    old_v = 1'b0; amo_v = 1'b0; sta_v = 1'b0;
    old_age = '0; amo_age = '0; sta_age = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      if (todo[i]           && (!old_v || age[i] < old_age)) begin old_v = 1'b1; old_age = age[i]; end
      if (todo[i] && amo[i] && (!amo_v || age[i] < amo_age)) begin amo_v = 1'b1; amo_age = age[i]; end
      if (todo[i] && st[i]  && (!sta_v || age[i] < sta_age)) begin sta_v = 1'b1; sta_age = age[i]; end
    end
  end
  assign old_rob = old_age + rob_head;
  for (genvar g = 0; g < ENTRIES; g++) begin : g_may
    logic oldest, free;
    assign oldest = (age[g] == old_age);
    assign free   = !amo[g] && !ho[g] && !hd[g] &&
                    (st[g] || ((!amo_v || age[g] < amo_age) &&
                               (!wt[g] || !sta_v || age[g] < sta_age)));
    assign may[g] = todo[g] && !fl[g] && ready[g] && (oldest || free);
  end

  // --------------------------------------------------------------- select
  // Oldest of each group. a1 / a2: oldest and second oldest ready ALU op.
  logic          a1_v, a2_v, b_v, m_v, s_v;
  logic [EW-1:0] a1, a2, bi, mi, si;
  always_comb begin
    a1_v = 1'b0; a2_v = 1'b0; b_v = 1'b0; m_v = 1'b0; s_v = 1'b0;
    a1 = '0; a2 = '0; bi = '0; mi = '0; si = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      if (ready[i] && cls[i] == CLS_ALU) begin
        if (!a1_v || age[i] < age[a1]) begin
          a2_v = a1_v; a2 = a1;
          a1_v = 1'b1; a1 = EW'(i);
        end else if (!a2_v || age[i] < age[a2]) begin
          a2_v = 1'b1; a2 = EW'(i);
        end
      end
      if (ready[i] && cls[i] == CLS_P0 && !p0_wait[rob[i]] &&
          (!b_v || age[i] < age[bi])) begin
        b_v = 1'b1; bi = EW'(i);
      end
      if (may[i] && (!m_v || age[i] < age[mi])) begin
        m_v = 1'b1; mi = EW'(i);
      end
      if (v[i] && st[i] && !dd[i] && ok2[i] && (!s_v || age[i] < age[si])) begin
        s_v = 1'b1; si = EW'(i);
      end
    end
  end

  logic [3:0]         pk_v, pk_ok;
  logic [3:0][EW-1:0] pk;
  assign pk_v = {s_v, m_v && mem_ok, a1_v, b_v || a2_v};
  assign pk   = {si,  mi,            a1,   b_v ? bi : a2};
  assign i_ix = mi;
  assign i_s3    = s3[pk[0]];
  assign i_s3_ld = !r3[pk[0]];

  for (genvar p = 0; p < 4; p++) begin : g_port
    logic [EW-1:0] ix;
    assign ix         = pk[p];
    assign i_rob[p]   = rob[ix];
    assign i_s1[p]    = s1[ix];
    assign i_s2[p]    = s2[ix];
    assign i_d[p]     = d[ix];
    assign i_s1_ld[p] = !r1[ix];
    assign i_s2_ld[p] = !r2[ix];
    // cancelled if it counted on a load that missed, or squashed
    assign pk_ok[p]   = ((r1[ix] || p == 3) && (r2[ix] || (p == 2 && st[ix])) && (r3[ix] || p != 0)) || ld_hit;
    assign i_valid[p] = pk_v[p] && pk_ok[p] && !flush && !(kill && young[ix]);
  end

  // ---------------------------------------------------------------- leave
  // ALU and P0 at issue, loads and atomics when done, stores when both halves are
  logic [ENTRIES-1:0] ad_n, dd_n, gone;
  always_comb begin
    ad_n = ad;
    dd_n = dd;
    if (ag_done && st[ag_ix]) ad_n[ag_ix] = 1'b1;
    if (i_valid[3])           dd_n[pk[3]] = 1'b1;
    gone = st & ad_n & dd_n;
    if (i_valid[0]) gone[pk[0]] = 1'b1;
    if (i_valid[1]) gone[pk[1]] = 1'b1;
    if (ag_done && !st[ag_ix]) gone[ag_ix] = 1'b1;
    if (lk_done)               gone[lk_ix] = 1'b1;
  end

  // ------------------------------------------------------------- allocate
  logic [EW-1:0] f0, f1;
  always_comb begin
    space = 2'd0; f0 = '0; f1 = '0;
    for (int i = 0; i < ENTRIES; i++)
      if (!v[i]) begin
        if (space == 2'd0)      begin f0 = EW'(i); space = 2'd1; end
        else if (space == 2'd1) begin f1 = EW'(i); space = 2'd2; end
      end
  end

  // slot 1 takes the first free entry if slot 0 needs none
  logic [1:0][EW-1:0] al;
  assign al = {d_valid[0] ? f1 : f0, f0};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v   <= '0;  r1 <= '0;  r2 <= '0;  r3 <= '0;  s3 <= '0;
      rob <= '0;  cls <= '0; s1 <= '0;  s2 <= '0;  d <= '0;
      st  <= '0;  amo <= '0; wt <= '0;  fl <= '0;  ad <= '0;  dd <= '0;  ho <= '0;  hd <= '0;
    end else begin
      r1 <= r1 | w1;
      r2 <= r2 | w2;
      r3 <= r3 | w3;
      v  <= v & ~gone & ~(young & {ENTRIES{kill}}) & {ENTRIES{!flush}};
      ad <= ad_n;
      dd <= dd_n;
      if (st_data)       hd        <= '0;
      if (i_valid[2])    fl[mi]    <= 1'b1;
      if (ag_retry_old)  begin fl[ag_ix] <= 1'b0; ho[ag_ix] <= 1'b1; end
      if (lk_retry_data) begin fl[lk_ix] <= 1'b0; hd[lk_ix] <= !st_data; end
      for (int k = 0; k < 2; k++) begin
        if (d_valid[k]) begin
          v[al[k]]   <= 1'b1;     rob[al[k]] <= d_rob[k]; cls[al[k]] <= d_cls[k];
          s1[al[k]]  <= d_s1[k];  s2[al[k]]  <= d_s2[k];  d[al[k]]   <= d_d[k];
          r1[al[k]]  <= d_r1[k];  r2[al[k]]  <= d_r2[k];
          s3[al[k]]  <= d_s3[k];  r3[al[k]]  <= d_r3[k];
          st[al[k]]  <= d_st[k];  amo[al[k]] <= d_amo[k]; wt[al[k]]  <= d_wait[k];
          fl[al[k]]  <= 1'b0;     ad[al[k]]  <= 1'b0;     dd[al[k]]  <= 1'b0;
          ho[al[k]]  <= 1'b0;     hd[al[k]]  <= 1'b0;
        end
      end
    end
  end

endmodule
