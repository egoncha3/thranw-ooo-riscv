// rv64_ooo_iq.sv - unified issue queue: wakeup and oldest-first select
//
// An entry holds an instruction's ROB number, class, source tags with ready
// bits and destination tag; everything else is read by ROB number at issue.
// Classes: ALU (either ALU port), P0 (port 0 only: branches, MUL, DIV, floating
// point) and MEM. Only floating point (fused multiply-add) has a third source.
//
// Wakeup: a tag on `wk` makes matching sources ready from the next cycle on.
// The destination of the load that is in the D$ lookup right now counts as ready
// for this cycle's select, and if the lookup turns out to miss (`ld_hit` = 0)
// whatever was selected with its help is cancelled. The issued operand then has
// its `_ld` flag set: the value is taken from the load's align stage in the next
// cycle. Which sources wait for that load is found a cycle ahead, as the load
// enters the lookup stage (`ln_*`), and kept in l1 / l2 / l3.
//
// Decided a cycle ahead, so that the select starts from registers: `rq`, `rq2` (operands ready) from the wakeups
// as they arrive, and `clr` (no older memory instruction in the way) from the state before. The latter may be a cycle
// late in letting something go, never in holding it back: what is older only gets less.
//
// Whether a new load enters the lookup stage (`ln_go`) is known last of all. So what depends on it is kept twice, for
// both answers, and the answer in a register of its own (`lg`).
//
// Every source also carries where its value is (b1 .. b3): the register file's bank and whether it isn't there yet. A
// result is worked out in one cycle, stands in the write register of its bank in the next, and then is in the bank.
// Its wakeup says when that is.
//
// Ages: `older` holds, for every entry, which others were there before it.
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
//   - a store's address goes through a port of its own (`sa_*`). That one never waits: a store that isn't
//     ordinary (TLB miss, fault, device) comes back (`sa_retry`) and then goes through port 2 like the loads
//   - loads may pass older stores whose address isn't known yet (the load/store
//     unit finds out if that was wrong), unless `d_wait` says that this load
//     has been caught before
//   - nothing passes an atomic, and an atomic passes nothing

module rv64_ooo_iq #(
  parameter int ROB     = 32,
  parameter int ENTRIES = 16,
  parameter int NWK     = 6,
  parameter int W       = 3,                     // dispatched per cycle, and ports for ALU operations: 2 or 3
  parameter int NP      = 2 + W,                 // (derived) issue ports
  parameter int NA      = 32,                    // architectural registers
  parameter int RW      = $clog2(ROB),           // (derived)
  parameter int PW      = $clog2(NA + ROB),
  parameter int EW      = $clog2(ENTRIES),
  // Which bank of the register file a wakeup's result is written to, and whether that happens in the next cycle
  // (else in this one). A load hit: bank LB, in the next cycle
  parameter logic [3*NWK-1:0] WB = '0,         // (flat: Yosys)
  parameter logic [NWK-1:0]      WF = '0,
  parameter logic [2:0]          LB = 3'd2
)(
  input  logic            clk,
  input  logic            rst_n,
  input  logic [RW-1:0]      rob_head,              // for ages

  // Dispatch, up to W, slot 0 first
  input  logic [W-1:0]      d_valid,
  input  logic [W-1:0][RW-1:0] d_rob,
  input  logic [W-1:0][1:0] d_cls,
  input  logic [W-1:0][2:0] d_kind,                // {FP divide, MUL, DIV}: `p0_wait` applies
  input  logic [W-1:0]      d_fast,                // has a result, one cycle after it issues
  input  logic [W-1:0]      d_st,                  // store
  input  logic [W-1:0]      d_amo,                 // atomic
  input  logic [W-1:0]      d_wait,                // load: wait for older store addresses
  input  logic [W-1:0][PW-1:0] d_s1,
  input  logic [W-1:0][PW-1:0] d_s2,
  input  logic [W-1:0][PW-1:0] d_s3,
  input  logic [W-1:0]      d_r1,                  // ready already (wakeups of this
  input  logic [W-1:0]      d_r2,                  // cycle included)
  input  logic [W-1:0]      d_r3,
  input  logic [W-1:0]      d_e1,                  // ready, if the load in lookup hits (woken by `wk_s`)
  input  logic [W-1:0]      d_e2,
  input  logic [W-1:0]      d_e3,
  input  logic [W-1:0][4:0] d_b1,                  // where its value will be next cycle, if ready (as b1 below)
  input  logic [W-1:0][4:0] d_b2,
  input  logic [W-1:0][4:0] d_b3,
  input  logic [W-1:0][PW-1:0] d_d,                   // destination (p0: none)
  output logic [1:0]      space,                 // free entries: 0, 1, 2, 3 or more (up to W)

  // Wakeup
  input  logic [NWK-1:0]      wk_v,
  input  logic [NWK-1:0]      wk_s,              // ... but only if the load in lookup hits: known late
  input  logic [NWK-1:0][PW-1:0] wk_tag,
  input  logic [PW-1:0]       ld_tag,            // the load in the lookup stage: destination
  input  logic                ld_hit,
  input  logic                ln_go,             // a load with destination ln_tag is there next
  input  logic [PW-1:0]       ln_tag,
  input  logic                ln_hold,           // the one that is there stays (never both)

  // Issue: port 0 (ALU, P0), port 1 (ALU), port 2 (MEM), port 3 (store data), port 4 (ALU)
  input  logic [2:0]      p0_wait,               // by d_kind: port 0 can't take these now
  input  logic            mem_ok,                // the AGU can take one
  output logic [NP-1:0]      i_valid,
  output logic [NP-1:0][RW-1:0] i_rob,
  output logic [NP-1:0][PW-1:0] i_s1,
  output logic [NP-1:0][PW-1:0] i_s2,
  output logic [NP-1:0]      i_s1_ld,
  output logic [NP-1:0]      i_s2_ld,
  output logic [NP-1:0][4:0] i_b1,               // where to read it (as b1 below)
  output logic [NP-1:0][4:0] i_b2,
  output logic [4:0]      i_b3,
  output logic [PW-1:0]   i_s3,                  // port 0 only
  output logic            i_s3_ld,
  output logic [NP-1:0][PW-1:0] i_d,
  output logic [EW-1:0]   i_ix,                  // port 2: entry number, for the answer
  output logic [W-1:0]    i_we,                  // the same, if `i_ws` only if the load hits
  output logic [W-1:0]    i_ws,
  output logic [W-1:0]    i_wk,                  // ports 0, 1 and 4: wakes up what needs i_d
  // ... and the store-address port
  input  logic            sa_hold,                 // not in this cycle
  output logic            sa_valid,
  output logic [RW-1:0]   sa_rob,
  output logic [PW-1:0]   sa_s1,
  output logic            sa_s1_ld,
  output logic [4:0]      sa_b1,
  output logic [EW-1:0]   sa_ix,

  // Answers of the load/store unit: from the AGU and from the lookup stage
  input  logic            ag_done,               // (known early)
  input  logic            ag_late,               // the same, known late: an address, an exception
  input  logic            ag_retry_old,
  input  logic [EW-1:0]   ag_ix,
  input  logic            sa_done,               // the store that issued through sa_* a cycle ago
  input  logic            sa_retry,
  input  logic [EW-1:0]   sa_aix,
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
  logic [ENTRIES-1:0]      c_alu, c_p0, c_mem;   // class, one-hot
  logic [ENTRIES-1:0]      kdiv, kmul, kfdiv, fast;
  logic [ENTRIES-1:0][PW-1:0] s1, s2, s3, d;
  // memory instructions only
  logic [ENTRIES-1:0]      st, amo, wt;          // kind; load must wait for store addresses
  logic [ENTRIES-1:0]      fl;                   // in the AGU or lookup stage
  logic [ENTRIES-1:0]      ad, dd;               // store: address known, data sent
  logic [ENTRIES-1:0]      ho, hd;               // held until oldest / until some store data
  logic [ENTRIES-1:0]      ga;                   // store: takes port 2, the other one couldn't do it
  logic [ENTRIES-1:0][4:0] b1, b2, b3;           // where the value is: {being worked out now, in the write register, bank}
  logic [ENTRIES-1:0]      rq, rq2;              // operands ready, if valid; the second one (store data)
  // Three answers of the last cycle come too late to go further than into a register each: a new load entered the
  // lookup stage (lg); the one that was there has hit (lh); it stays (lo, then neither of the others). Everything that
  // depends on them is worked out for each case and chosen now: _g new load, _h hit, _gh both, _s stays, _n nothing
  logic                    lg, lh, lo;
  logic [ENTRIES-1:0]      rq_gh, rq_g, rq_h, rq_s, rq_n, rq2_gh, rq2_g, rq2_h, rq2_s, rq2_n, l1_g, l2_g, l3_g;
  logic [ENTRIES-1:0]      p1, p2, p3;           // source is the load that was in lookup in the last cycle
  logic [ENTRIES-1:0]      r1e, r2e, r3e;        // operand ready, that hit counted
  logic [ENTRIES-1:0][4:0] b1e, b2e, b3e;
  logic [ENTRIES-1:0]      e1, e2, e3;           // source is the result of something that issued for that load: if it hit
  logic [ENTRIES-1:0]      clr;                  // memory: nothing older in the way
  logic [ENTRIES-1:0]      l1, l2, l3;           // source is the load in the lookup stage
  logic [ENTRIES-1:0][ENTRIES-1:0] older;        // [g][h]: h was there before g

  // ------------------------------------------------------ per-entry status
  logic [ENTRIES-1:0]      ready;                // counts the load in lookup
  logic [ENTRIES-1:0][4:0] b1_n, b2_n, b3_n;
  logic [ENTRIES-1:0]      w1, w2, w3, young, todo;
  logic [ENTRIES-1:0]      u1, u2, u3;           // woken, if the load hits
  logic [ENTRIES-1:0]      t1, t2, t3;           // is the load that may enter
  assign l1  = lg ? l1_g : (p1 & {ENTRIES{lo}});
  assign l2  = lg ? l2_g : (p2 & {ENTRIES{lo}});
  assign l3  = lg ? l3_g : (p3 & {ENTRIES{lo}});
  assign rq  = lo ? rq_s  : lg ? (lh ? rq_gh  : rq_g)  : (lh ? rq_h  : rq_n);
  assign rq2 = lo ? rq2_s : lg ? (lh ? rq2_gh : rq2_g) : (lh ? rq2_h : rq2_n);
  assign r1e = r1 | ((p1 | e1) & {ENTRIES{lh}});
  assign r2e = r2 | ((p2 | e2) & {ENTRIES{lh}});
  assign r3e = r3 | ((p3 | e3) & {ENTRIES{lh}});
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
    assign w1[g]    = (m1 & ~wk_s) != '0;
    assign u1[g]    = (m1 &  wk_s) != '0;
    assign b1e[g]   = (p1[g] && lh) ? {2'b10, LB} : b1[g];
    assign w2[g]    = (m2 & ~wk_s) != '0;
    assign u2[g]    = (m2 &  wk_s) != '0;
    assign b2e[g]   = (p2[g] && lh) ? {2'b10, LB} : b2[g];
    assign w3[g]    = (m3 & ~wk_s) != '0;
    assign u3[g]    = (m3 &  wk_s) != '0;
    assign b3e[g]   = (p3[g] && lh) ? {2'b10, LB} : b3[g];
    assign t1[g]    = (ln_tag == s1[g]);
    assign t2[g]    = (ln_tag == s2[g]);
    assign t3[g]    = (ln_tag == s3[g]);
    // (a multiplication doesn't take its operands from the align stage, that path is too long:
    // it issues a cycle after the hit)
    assign ready[g] = v[g] && rq[g];
    always_comb begin
      b1_n[g] = {1'b0, b1e[g][4], b1e[g][2:0]};
      b2_n[g] = {1'b0, b2e[g][4], b2e[g][2:0]};
      b3_n[g] = {1'b0, b3e[g][4], b3e[g][2:0]};
      for (int w = 0; w < NWK; w++) begin
        if (m1[w]) b1_n[g] = {WF[w], !WF[w], WB[3*w +: 3]};
        if (m2[w]) b2_n[g] = {WF[w], !WF[w], WB[3*w +: 3]};
        if (m3[w]) b3_n[g] = {WF[w], !WF[w], WB[3*w +: 3]};
      end
    end
    assign age[g]   = rob[g] - rob_head;
    assign young[g] = age[g] > kill_age;
    assign todo[g]  = v[g] && c_mem[g] && !ad[g];
  end

  // --------------------------------------------- memory: who may go when
  // Everything is decided by pairs, all at once: is anything older in the way?
  logic [ENTRIES-1:0] clr_n;
  logic [ENTRIES-1:0] may, sma, oldest;          // port 2, store-address port; oldest: memory instruction not done
  assign old_v = (todo != '0);
  always_comb begin
    old_rob = '0;
    for (int i = 0; i < ENTRIES; i++) old_rob = old_rob | (rob[i] & {RW{oldest[i]}});
  end
  for (genvar g = 0; g < ENTRIES; g++) begin : g_may
    logic free;
    assign oldest[g] = todo[g] && ((todo & older[g]) == '0);
    assign free   = !amo[g] && !ho[g] && !hd[g] &&
                    (st[g] || (((todo & amo & older[g]) == '0) &&             // no atomic before it
                               (!wt[g] || (todo & st & older[g]) == '0)));      // no store without address
    // (one that comes back may go once more before `ho` or `hd` holds it, and then comes back again)
    assign clr_n[g] = oldest[g] || free;
    assign may[g] = todo[g] && !fl[g] && ready[g] && clr[g] && (!st[g] || ga[g]);
    assign sma[g] = todo[g] && !fl[g] && ready[g] && st[g] && !ga[g] && !sa_hold;
  end

  // --------------------------------------------------------------- select
  // The oldest of each group is the one with no older one in it. The choice stays one-hot
  // up to the reads.
  // a1 / a2 / a3: oldest, second and third oldest ready ALU op. bo, mo, so: port 0 only, memory, store data.
  localparam int LV = $clog2(ENTRIES);
  localparam int TR = 1 << LV;
  logic [ENTRIES-1:0][2:0]         na;                     // ALU operations ahead of each (below)
  logic [ENTRIES-1:0]              alu, own, sdt;          // ready: ALU, P0, store data
  logic [ENTRIES-1:0]              a1, a2, a3, al, bo, mo, so, ao;
  for (genvar g = 0; g < ENTRIES; g++) begin : g_sel
    logic [ENTRIES-1:0] ahead;                             // ready ALU ops before this one
    assign alu[g] = ready[g] && c_alu[g];
    assign own[g] = ready[g] && c_p0[g] &&
                    !(kdiv[g] && p0_wait[0]) && !(kmul[g] && p0_wait[1]) && !(kfdiv[g] && p0_wait[2]);
    assign sdt[g] = v[g] && st[g] && !dd[g] && rq2[g];
    assign ahead  = alu & older[g];
    assign a1[g]  = alu[g] && (ahead == '0);
    // How many are ahead, up to three, as a thermometer, summed in a tree ({3 or more, 2 or more, 1 or more})
    always_comb begin
      logic [2:0]        a, b;
      logic [6*TR-1:0]   ct;                               // node n is the sum of nodes 2n and 2n + 1
      ct = '0;  a = '0;  b = '0;
      for (int i = 0; i < ENTRIES; i++) ct[3*(TR+i)] = ahead[i];
      for (int n = TR - 1; n > 0; n--) begin
        a = ct[6*n +: 3];
        b = ct[6*n+3 +: 3];
        ct[3*n +: 3] = {a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]), a[1] | b[1] | (a[0] & b[0]), a[0] | b[0]};
      end
      na[g] = ct[5:3];
    end
    assign a2[g]  = alu[g] && na[g][0] && !na[g][1];       // exactly one
    assign a3[g]  = alu[g] && na[g][1] && !na[g][2] && W == 3;       // exactly two
    assign bo[g]  = own[g] && ((own & older[g]) == '0);
    assign mo[g]  = may[g] && ((may & older[g]) == '0);
    assign ao[g]  = sma[g] && ((sma & older[g]) == '0);
    assign so[g]  = sdt[g] && ((sdt & older[g]) == '0);
  end

  logic [NP-1:0]              pk_v, pk_ok;
  logic [NP-1:0]              pk_rd;                       // all operands are there, whatever the load does
  logic [NP-1:0]              i_go;                        // issues, unless it is squashed just now: enough for what is kept
  logic                       sa_go;                       // here, as the squash clears the entry itself
  logic [NP-1:0][ENTRIES-1:0] pk;                          // one-hot, or nothing
  assign al        = (W == 3) ? a3 : a2;                   // the youngest that still gets a port: port 0, if that is free
  assign pk_v[3:0] = {sdt != '0, (may != '0) && mem_ok, alu != '0, (own != '0) || (al != '0)};
  assign pk[3:0]   = {so,        mo,                    a1,        (own != '0) ? bo : al};
  if (W == 3) begin : g_p4
    assign pk_v[4] = (a2 != '0);
    assign pk[4]   = a2;
  end

  for (genvar p = 0; p < NP; p++) begin : g_port
    logic [ENTRIES-1:0] ix;
    logic [RW-1:0]      q_rob;
    logic [PW-1:0]      q_s1, q_s2, q_d;
    logic [4:0]         q_b1, q_b2;
    logic               q_r1, q_r2, q_r3, q_st, q_young;
    assign ix = pk[p];
    always_comb begin
      q_rob = '0;  q_s1 = '0;  q_s2 = '0;  q_d = '0;  q_b1 = '0;  q_b2 = '0;
      for (int i = 0; i < ENTRIES; i++) begin
        q_rob = q_rob | (rob[i] & {RW{ix[i]}});
        q_s1  = q_s1  | (s1[i]  & {PW{ix[i]}});
        q_s2  = q_s2  | (s2[i]  & {PW{ix[i]}});
        q_d   = q_d   | (d[i]   & {PW{ix[i]}});
        q_b1  = q_b1  | (b1e[i] & {5{ix[i]}});
        q_b2  = q_b2  | (b2e[i] & {5{ix[i]}});
      end
    end
    assign q_r1       = ((ix & r1e) != '0);
    assign q_r2       = ((ix & r2e) != '0);
    assign q_r3       = ((ix & r3e) != '0);
    assign q_st       = ((ix & st) != '0);
    assign q_young    = ((ix & young) != '0);
    assign i_rob[p]   = q_rob;
    assign i_s1[p]    = q_s1;
    assign i_s2[p]    = q_s2;
    assign i_d[p]     = q_d;
    assign i_b1[p]    = q_b1;
    assign i_b2[p]    = q_b2;
    assign i_s1_ld[p] = !q_r1;
    assign i_s2_ld[p] = !q_r2;
    // cancelled if it counted on a load that missed, or squashed
    assign pk_rd[p]   = (q_r1 || p == 3) && (q_r2 || (p == 2 && q_st)) && (q_r3 || p != 0);
    assign pk_ok[p]   = pk_rd[p] || ld_hit;
    assign i_go[p]    = pk_v[p] && pk_ok[p];
    assign i_valid[p] = i_go[p] && !flush && !(kill && q_young);
  end

  // The store-address port
  always_comb begin
    sa_rob = '0;  sa_s1 = '0;  sa_ix = '0;  sa_b1 = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      sa_rob = sa_rob | (rob[i] & {RW{ao[i]}});
      sa_s1  = sa_s1  | (s1[i]  & {PW{ao[i]}});
      sa_b1  = sa_b1  | (b1e[i] & {5{ao[i]}});
      if (ao[i]) sa_ix = sa_ix | EW'(i);
    end
  end
  assign sa_s1_ld = ((ao & r1e) == '0);
  assign sa_go    = (sma != '0) && (!sa_s1_ld || ld_hit);
  assign sa_valid = sa_go && !flush && !(kill && (ao & young) != '0);

  // Port 0's third operand, port 2's entry number
  always_comb begin
    i_s3 = '0;
    i_b3 = '0;
    i_ix = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      i_s3 = i_s3 | (s3[i] & {PW{pk[0][i]}});
      i_b3 = i_b3 | (b3e[i] & {5{pk[0][i]}});
      if (mo[i]) i_ix = i_ix | EW'(i);
    end
  end
  assign i_s3_ld = ((pk[0] & r3e) == '0);
  // (even if it is squashed in this cycle: who waits for it is younger and is squashed, too, and nothing dispatches
  // in the cycle after. So no wakeup hangs on the late kill and flush.) Nor on whether the load hits for which
  // something issues: i_ws says that it has to, and i_wk is the whole truth
  assign i_we[1:0] = {pk_v[1] && (pk[1] & fast) != '0, pk_v[0] && (pk[0] & fast) != '0};
  assign i_ws[1:0] = {!pk_rd[1], !pk_rd[0]};
  if (W == 3) begin : g_wk4
    assign i_we[2] = pk_v[4] && (pk[4] & fast) != '0;
    assign i_ws[2] = !pk_rd[4];
  end
  assign i_wk = i_we & (~i_ws | {W{ld_hit}});

  // ---------------------------------------------------------------- leave
  // ALU and P0 at issue, loads and atomics when done, stores when both halves are
  // What the AGU and the lookup stage say is known late: it counts a cycle later, and the entry stays as it is so long.
  // (If it was squashed meanwhile, its place isn't taken yet: nothing dispatches in that cycle)
  logic               agl_q, agr_q, lkd_q, lkr_q, std_q;
  logic [LV-1:0]      agl_ix, lkq_ix;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      {agl_q, agr_q, lkd_q, lkr_q, std_q} <= '0;  agl_ix <= '0;  lkq_ix <= '0;
    end else begin
      agl_q  <= ag_late;        agr_q  <= ag_retry_old;   agl_ix <= ag_ix;
      lkd_q  <= lk_done;        lkr_q  <= lk_retry_data;  lkq_ix <= lk_ix;
      std_q  <= st_data;
    end
  end
  logic [ENTRIES-1:0] ad_n, dd_n, gone;
  always_comb begin
    ad_n = ad;
    dd_n = dd;
    if (ag_done && st[ag_ix]) ad_n[ag_ix] = 1'b1;
    if (agl_q && st[agl_ix])  ad_n[agl_ix] = 1'b1;
    if (sa_done)              ad_n[sa_aix] = 1'b1;
    if (i_go[3])              dd_n = dd_n | pk[3];
    gone = st & ad_n & dd_n;
    if (i_go[0]) gone = gone | pk[0];
    if (i_go[1]) gone = gone | pk[1];
    if (i_go[NP-1] && W == 3) gone = gone | pk[NP-1];
    if (ag_done && !st[ag_ix]) gone[ag_ix] = 1'b1;
    if (agl_q && !st[agl_ix])  gone[agl_ix] = 1'b1;
    if (lkd_q)                 gone[lkq_ix] = 1'b1;
  end

  // ------------------------------------------------------------- allocate
  // Free entries before each one, up to three, as a thermometer: {3 or more, 2 or more, 1 or more}.
  // Summed in a tree, not one after the other
  logic [W-1:0][ENTRIES-1:0] fr;                 // the first W free entries, one-hot
  logic [3*(ENTRIES+1)*(LV+1)-1:0] nf;           // [l][i]: among the 2^l entries before i
  // (one block and flat vectors: Icarus takes for ever over many assignments to one packed array)
  always_comb begin
    logic [2:0] a, b;
    nf = '0;  a = '0;  b = '0;
    for (int i = 1; i <= ENTRIES; i++) nf[3*i] = !v[i-1];
    for (int l = 0; l < LV; l++)
      for (int i = 0; i <= ENTRIES; i++) begin
        a = nf[3*((ENTRIES+1)*l+i) +: 3];
        b = (i > (1 << l)) ? nf[3*((ENTRIES+1)*l+i-(1 << l)) +: 3] : 3'b000;
        nf[3*((ENTRIES+1)*(l+1)+i) +: 3] = {a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]), a[1] | b[1] | (a[0] & b[0]), a[0] | b[0]};
      end
  end
  logic [ENTRIES:0][2:0] nb;                     // before each entry, all levels summed
  assign nb = nf[3*(ENTRIES+1)*LV +: 3*(ENTRIES+1)];
  for (genvar i = 0; i < ENTRIES; i++) begin : g_fr
    assign fr[0][i] = !v[i] && !nb[i][0];
    assign fr[1][i] = !v[i] &&  nb[i][0] && !nb[i][1];
    if (W == 3) begin : g_3
      assign fr[2][i] = !v[i] && nb[i][1] && !nb[i][2];
    end
  end
  always_comb begin
    space = (nb[ENTRIES][2] && W == 3) ? 2'd3 : nb[ENTRIES][1] ? 2'd2 : {1'b0, nb[ENTRIES][0]};
  end

  // New entries' sources: the load that may enter the lookup stage, the one that is there. (Never p0: that is always
  // ready, and also the destination of a page walk's read.) Whether that one hits isn't counted in d_r1 .. d_r3
  logic [W-1:0] dt1, dt2, dt3, de1, de2, dl1, dl2, dl3;
  for (genvar k = 0; k < W; k++) begin : g_dl
    assign dt1[k] = (ln_tag == d_s1[k]);
    assign dt2[k] = (ln_tag == d_s2[k]);
    assign dt3[k] = (ln_tag == d_s3[k]);
    assign de1[k] = dt1[k] && !d_kind[k][1];
    assign de2[k] = dt2[k] && !d_kind[k][1];
    assign dl1[k] = (ld_tag == d_s1[k]) && d_s1[k] != '0;
    assign dl2[k] = (ld_tag == d_s2[k]) && d_s2[k] != '0;
    assign dl3[k] = (ld_tag == d_s3[k]) && d_s3[k] != '0;
  end

  // Slot k gets the k-th free entry (none is valid without those before it). Whether it really dispatches is known
  // late (flush), and only the valid bit waits for that: a free entry may take anything, it is written again until
  // it is used. A new entry comes after all that are there and after those of the slots before its own
  logic [W-1:0][ENTRIES-1:0] there;              // ... all those, for each slot
  for (genvar k = 0; k < W; k++) begin : g_take
    if (k == 0) begin : g_f assign there[k] = v; end
    else        begin : g_l assign there[k] = there[k-1] | fr[k-1]; end
  end
  // May a new memory instruction go at once? As above, from what is there now and the slots before its own
  logic [W-1:0] d_clr;
  always_comb begin
    logic any, at, sta;
    any = (todo != '0);
    at  = ((todo & amo) != '0);
    sta = ((todo & st)  != '0);
    d_clr = '0;
    for (int k = 0; k < W; k++) begin
      d_clr[k] = !any || (!d_amo[k] && (d_st[k] || (!at && (!d_wait[k] || !sta))));
      if (d_cls[k] == CLS_MEM) begin           // (it counts only if this one goes; then the slots before went, too)
        any = 1'b1;
        at  = at  || d_amo[k];
        sta = sta || d_st[k];
      end
    end
  end
  logic [W*ENTRIES-1:0] take_f;                  // (flat, for Icarus)
  logic [ENTRIES-1:0]   v_new;
  assign take_f = fr;
  always_comb begin
    v_new = '0;
    for (int k = 0; k < W; k++) v_new = v_new | (fr[k] & {ENTRIES{d_valid[k]}});
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) older <= '0;
    else for (int g = 0; g < ENTRIES; g++) begin
      older[g] <= older[g] & ~(there[W-1] & ~v) & ~fr[W-1];
      for (int k = 0; k < W; k++) if (take_f[ENTRIES*k+g]) older[g] <= there[k];
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v   <= '0;  r1 <= '0;  r2 <= '0;  r3 <= '0;  s3 <= '0;
      kdiv <= '0; kmul <= '0;  kfdiv <= '0;  fast <= '0;
      rob <= '0;  c_alu <= '0;  c_p0 <= '0;  c_mem <= '0;  s1 <= '0;  s2 <= '0;  d <= '0;
      st  <= '0;  amo <= '0; wt <= '0;  fl <= '0;  ad <= '0;  dd <= '0;  ho <= '0;  hd <= '0;  ga <= '0;
      b1  <= '0;  b2 <= '0;  b3 <= '0;  clr <= '0;
      {lg, lh, lo} <= '0;  {rq_gh, rq_g, rq_h, rq_s, rq_n, rq2_gh, rq2_g, rq2_h, rq2_s, rq2_n} <= '0;
      {l1_g, l2_g, l3_g, p1, p2, p3, e1, e2, e3} <= '0;
    end else begin
      b1  <= b1_n;
      b2  <= b2_n;
      b3  <= b3_n;
      lg  <= ln_go;
      lh  <= ld_hit;
      lo  <= ln_hold;
      {l1_g, l2_g, l3_g} <= {t1, t2, t3};
      {p1, p2, p3}       <= {l1, l2, l3};
      {e1, e2, e3}       <= {u1, u2, u3};
      // (MUL doesn't go for a load that only enters, or stays)
      rq_gh  <= (r1e | w1 | l1 | u1 | (t1 & ~kmul)) & (r2e | w2 | l2 | u2 | (t2 & ~kmul) | st) & (r3e | w3 | l3 | u3 | t3);
      rq_g   <= (r1e | w1 |           (t1 & ~kmul)) & (r2e | w2 |           (t2 & ~kmul) | st) & (r3e | w3 |           t3);
      rq_h   <= (r1e | w1 | l1 | u1)                & (r2e | w2 | l2 | u2                | st) & (r3e | w3 | l3 | u3);
      rq_s   <= (r1e | w1 | (l1 & ~kmul))           & (r2e | w2 | (l2 & ~kmul)           | st) & (r3e | w3 | l3);
      rq_n   <= (r1e | w1)                          & (r2e | w2                          | st) & (r3e | w3);
      rq2_gh <= r2e | w2 | l2 | u2 | t2;
      rq2_g  <= r2e | w2 | t2;
      rq2_h  <= r2e | w2 | l2 | u2;
      rq2_s  <= r2e | w2 | l2;
      rq2_n  <= r2e | w2;
      clr <= clr_n;
      r1 <= r1e | w1;
      r2 <= r2e | w2;
      r3 <= r3e | w3;
      v  <= (v & ~gone & ~(young & {ENTRIES{kill}}) & {ENTRIES{!flush}}) | v_new;
      ad <= ad_n;
      dd <= dd_n;
      if (st_data)       hd        <= '0;
      fl <= fl | (mo & {ENTRIES{i_go[2]}}) | (ao & {ENTRIES{sa_go}});
      if (sa_retry)      begin fl[sa_aix] <= 1'b0; ga[sa_aix] <= 1'b1; end
      if (agr_q)         begin fl[agl_ix] <= 1'b0; ho[agl_ix] <= 1'b1; end
      if (lkr_q)         begin fl[lkq_ix] <= 1'b0; hd[lkq_ix] <= !(st_data || std_q); end
      for (int k = 0; k < W; k++) begin
        for (int i = 0; i < ENTRIES; i++) begin    // (no index into 5- or 7-bit elements: a multiplication)
          if (take_f[ENTRIES*k+i]) begin
            rob[i] <= d_rob[k];
            c_alu[i] <= (d_cls[k] == CLS_ALU);  c_p0[i] <= (d_cls[k] == CLS_P0);  c_mem[i] <= (d_cls[k] == CLS_MEM);
            s1[i]  <= d_s1[k];  s2[i]  <= d_s2[k];  d[i]   <= d_d[k];
            r1[i]  <= d_r1[k];  r2[i]  <= d_r2[k];
            s3[i]  <= d_s3[k];  r3[i]  <= d_r3[k];
            l1_g[i] <= dt1[k];  l2_g[i] <= dt2[k];  l3_g[i] <= dt3[k];
            p1[i]  <= dl1[k];   p2[i]  <= dl2[k];   p3[i]  <= dl3[k];
            e1[i]  <= d_e1[k];  e2[i]  <= d_e2[k];  e3[i]  <= d_e3[k];
            {kfdiv[i], kmul[i], kdiv[i]} <= d_kind[k];  fast[i] <= d_fast[k];
            st[i]  <= d_st[k];  amo[i] <= d_amo[k]; wt[i]  <= d_wait[k];
            fl[i]  <= 1'b0;     ad[i]  <= 1'b0;     dd[i]  <= 1'b0;
            ho[i]  <= 1'b0;     hd[i]  <= 1'b0;     ga[i]  <= 1'b0;
            b1[i]  <= d_b1[k];  b2[i]  <= d_b2[k];  b3[i]  <= d_b3[k];
            rq_gh[i]  <= (d_r1[k] || dl1[k] || d_e1[k] || de1[k]) && (d_r2[k] || dl2[k] || d_e2[k] || de2[k] || d_st[k]) &&
                         (d_r3[k] || dl3[k] || d_e3[k] || dt3[k]);
            rq_g[i]   <= (d_r1[k] || de1[k])                      && (d_r2[k] || de2[k] || d_st[k]) && (d_r3[k] || dt3[k]);
            rq_h[i]   <= (d_r1[k] || dl1[k] || d_e1[k])           && (d_r2[k] || dl2[k] || d_e2[k] || d_st[k]) &&
                         (d_r3[k] || dl3[k] || d_e3[k]);
            rq_s[i]   <= (d_r1[k] || dl1[k] && !d_kind[k][1])     && (d_r2[k] || dl2[k] && !d_kind[k][1] || d_st[k]) &&
                         (d_r3[k] || dl3[k]);
            rq_n[i]   <= d_r1[k]                                  && (d_r2[k] || d_st[k])           && d_r3[k];
            rq2_gh[i] <= d_r2[k] || dl2[k] || d_e2[k] || dt2[k];
            rq2_g[i]  <= d_r2[k] || dt2[k];
            rq2_h[i]  <= d_r2[k] || dl2[k] || d_e2[k];
            rq2_s[i]  <= d_r2[k] || dl2[k];
            rq2_n[i]  <= d_r2[k];
            clr[i] <= d_clr[k];
          end
        end
      end
    end
  end

endmodule
