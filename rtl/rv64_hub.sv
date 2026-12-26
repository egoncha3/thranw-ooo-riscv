// rv64_hub.sv - keeps the D$s of two cores coherent, in front of the L2 (docs/two-cores.md)
//
// Not in any SoC yet. Between the cores' memory ports and rv64_l2: addresses pass in the cycle in which they come,
// so a request that finds no other core in its way costs no extra cycle.
//
// The hub holds a copy of the tags of every D$ (`g_copy`: valid, exclusive, tag). It may list a line that a D$ has dropped
// quietly (or the same line in two ways), but never misses one that a D$ holds. A request (`arkind`) says what it is for:
//   PLAIN   uncached: goes through, the hub looks at nothing
//   CODE    an I$ refill: gets the latest data, isn't listed. A D$ that may have changed the line is asked first, the own one too
//   SHARE   a D$ refill for loads. Exclusive if no other D$ holds the line (`rexcl`)
//   WRITE   a D$ refill for a store or atomic: all other copies are taken away first
//   OWN     the same without the data, for stores that write the whole line: `ownvalid` instead of data
// For the last three `arway` is the way that the line will get. What that way held before is forgotten, so the D$ sends the
// request only when the address of every write-back of the old line has been accepted here.
//
// Probes: `p_take` = 1 take the line away, 0 share it. A D$ answers (`a_valid`, `a_kept`: it still has a shared copy) when it has no
// write-back of that line of its own left that isn't confirmed, and always, even if a request of its own for the line waits.
//
// One request per line at a time: later ones wait for all earlier ones (`dep`), so the cores are served in turn. A line is
// free again with the last beat of its refill. (The D$ has it in the next cycle, and no probe can be there sooner.)
//
// Entries: one per core and read ID (0..3 D$, 8..11 I$), as at most one read per ID is in flight. In each cycle one of them, or a
// new request, gets the `slot`: the only place where the tag copies are read and written, and where addresses go to the L2.
//   wait  -> (slot: look up) -> probe -> answer -> (slot: copies up to date) -> read -> (slot: to the L2) -> fill
//   with short cuts for whatever isn't needed. A new request does it all at once if it can, in the cycle in which it comes.
// Slot order: answers, reads, waiting ones, new ones. Each entry comes from a new request, so none of them waits for ever.
//
// Writes pass in the order of their addresses, whatever else waits. A read is sent only when all writes to its line that came
// before it are confirmed.

module rv64_hub #(
  parameter int SETS  = 128,                     // of the D$s
  parameter int WAYS  = 4
)(
  input  logic              clk,
  input  logic              rst_n,

  // Cores: reads
  input  logic [1:0]        s_arvalid,
  output logic [1:0]        s_arready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [1:0][31:0]  s_araddr,
  input  logic [1:0][7:0]   s_arlen,             // 0..3
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [1:0][3:0]   s_arid,
  input  logic [1:0][2:0]   s_arkind,
  input  logic [1:0][1:0]   s_arway,
  output logic [1:0]        s_rvalid,            // (the rest goes to both)
  output logic [3:0]        s_rid,
  output logic [63:0]       s_rdata,
  output logic              s_rlast,
  output logic              s_rexcl,             // the line is exclusive
  input  logic [1:0]        s_rready,
  output logic [1:0]        s_ownvalid,          // OWN: granted
  output logic [1:0]        s_ownid,             // (for both)

  // Cores: writes
  input  logic [1:0][31:0]  s_awaddr,
  input  logic [1:0][7:0]   s_awlen,
  input  logic [1:0]        s_awvalid,
  output logic [1:0]        s_awready,
  input  logic [1:0][63:0]  s_wdata,
  input  logic [1:0][7:0]   s_wstrb,
  input  logic [1:0]        s_wlast,
  input  logic [1:0]        s_wvalid,
  output logic [1:0]        s_wready,
  output logic [1:0]        s_bvalid,
  input  logic [1:0]        s_bready,

  // Cores: probes and answers. Several may be under way; answers come in any order, with the probe's number
  output logic [1:0]        p_valid,
  input  logic [1:0]        p_ready,
  output logic [1:0][26:0]  p_line,
  output logic [1:0]        p_take,
  output logic [1:0][3:0]   p_id,
  input  logic [1:0]        a_valid,
  input  logic [1:0][3:0]   a_id,
  input  logic [1:0]        a_kept,

  // To the L2. ID: {core, the core's ID}
  output logic              m_arvalid,
  input  logic              m_arready,
  output logic [31:0]       m_araddr,
  output logic [7:0]        m_arlen,
  output logic [4:0]        m_arid,
  input  logic              m_rvalid,
  output logic              m_rready,
  input  logic [4:0]        m_rid,
  input  logic [63:0]       m_rdata,
  input  logic              m_rlast,
  output logic              m_awvalid,
  input  logic              m_awready,
  output logic [31:0]       m_awaddr,
  output logic [7:0]        m_awlen,
  output logic              m_wvalid,
  input  logic              m_wready,
  output logic [63:0]       m_wdata,
  output logic [7:0]        m_wstrb,
  output logic              m_wlast,
  input  logic              m_bvalid,
  output logic              m_bready
);

  localparam int IW = $clog2(SETS), TW = 27 - IW;
  localparam int E  = 16;                        // entries: {core, I$, number}
  localparam int WF = 8;                         // writes under way
  localparam logic [2:0] PLAIN = 3'd0, CODE = 3'd1, SHARE = 3'd2, OWN = 3'd4;    // (3: WRITE)

  // =============================================================== writes
  // A ring: addresses taken up to wf_a, data up to wf_w, confirmed up to wf_b
  logic [WF-1:0]       wf_v, wf_who, wf_same, b_now;
  logic [WF-1:0][26:0] wf_line;
  logic [2:0]          wf_a, wf_w, wf_b;
  logic                aw_held, aw_sel_q, aw_sel, aw_last, aw_go, w_sel, w_ok, w_open;
  logic [WF-1:0]       wf_d;                     // the data is still to come
  assign aw_sel    = aw_held ? aw_sel_q : (s_awvalid[1] && (!s_awvalid[0] || !aw_last));
  assign m_awvalid = s_awvalid[aw_sel] && !wf_v[wf_a];
  assign m_awaddr  = s_awaddr[aw_sel];
  assign m_awlen   = s_awlen[aw_sel];
  assign s_awready = {aw_sel, !aw_sel} & {2{m_awready && !wf_v[wf_a]}};
  assign aw_go     = m_awvalid && m_awready;
  assign w_open    = wf_d[wf_w];                 // a write whose address went before
  assign w_ok      = w_open || aw_go;
  assign w_sel     = w_open ? wf_who[wf_w] : aw_sel;
  assign m_wvalid  = s_wvalid[w_sel] && w_ok;
  assign m_wdata   = s_wdata[w_sel];
  assign m_wstrb   = s_wstrb[w_sel];
  assign m_wlast   = s_wlast[w_sel];
  assign s_wready  = {w_sel, !w_sel} & {2{m_wready && w_ok}};
  assign s_bvalid  = {wf_who[wf_b], !wf_who[wf_b]} & {2{m_bvalid}};
  assign m_bready  = s_bready[wf_who[wf_b]];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wf_v <= '0;  wf_d <= '0;  wf_who <= '0;  wf_line <= '0;
      wf_a <= 3'd0;  wf_w <= 3'd0;  wf_b <= 3'd0;
      aw_held <= 1'b0;  aw_sel_q <= 1'b0;  aw_last <= 1'b0;
    end else begin
      aw_held  <= m_awvalid && !m_awready;
      aw_sel_q <= aw_sel;
      if (aw_go) begin
        aw_last <= aw_sel;
        wf_a    <= wf_a + 3'd1;
        for (int i = 0; i < WF; i++) if (wf_a == 3'(i)) begin
          wf_v[i] <= 1'b1;  wf_d[i] <= 1'b1;  wf_who[i] <= aw_sel;  wf_line[i] <= m_awaddr[31:5];
        end
      end
      if (m_wvalid && m_wready && m_wlast) begin wf_d[wf_w] <= 1'b0;  wf_w <= wf_w + 3'd1; end
      if (m_bvalid && m_bready)            begin wf_v[wf_b] <= 1'b0;  wf_b <= wf_b + 3'd1; end
    end
  end

  // ============================================================== entries
  logic [E-1:0]        e_wait, e_probe, e_ans, e_read, e_fill, e_act;     // state, at most one of them
  logic [E-1:0][26:0]  e_line;
  logic [E-1:0][2:0]   e_kind;
  logic [E-1:0][1:0]   e_way, e_off, e_len;
  logic [E-1:0]        e_tgt, e_take, e_kept, e_psent;                    // probe: to whom, take away, answer; it is sent
  logic [E-1:0]        e_excl;                                            // what the refill gives
  logic [E-1:0][E-1:0] dep;                                               // waits for these, on the same line
  logic [E-1:0][WF-1:0] e_wm;                                             // read: waits for these writes
  logic [E-1:0]        go_read, go_wait, freed;
  assign e_act = e_wait | e_probe | e_ans | e_read | e_fill;
  for (genvar g = 0; g < E; g++) begin : g_go
    assign go_read[g] = e_read[g] && e_wm[g] == '0;
    assign go_wait[g] = e_wait[g] && dep[g] == '0;
  end

  // ================================================================= slot
  logic          init;                           // clearing the copies
  logic [IW-1:0] init_idx;
  // Who has the slot is known from registers, so that a new request gets to the tag copies at once: the address that is on offer to
  // the L2 and has to stay (`held`), else an entry that was chosen in the cycle before (`nx`), else a new request
  logic          held, held_new, ar_last, ar_c;  // held_new: a PLAIN one, still outside
  logic          nx_v, nx_ans, nx_read, nx_tgt, nx_kept, nx_use;
  logic [3:0]    nx_e, held_e;
  logic [26:0]   nx_line, held_line;
  logic [2:0]    nx_kind, held_kind;
  logic [1:0]    nx_way, nx_off, nx_len, held_off, held_len;
  logic          sl_v, sl_new, sl_ans, sl_read, sl_c, from_wait;          // sl_new: straight from core sl_c
  logic [3:0]    sl_e;                                                    // the entry
  logic [26:0]   sl_line;
  logic [2:0]    sl_kind;
  logic [1:0]    sl_way, sl_off, sl_len;
  logic          plain, listed;                  // listed: the D$ will hold it
  assign ar_c      = held ? held_e[3] : s_arvalid[1] && (!s_arvalid[0] || !ar_last);
  assign nx_use    = nx_v && !held;
  assign sl_new    = held ? held_new : !nx_v;
  assign sl_read   = held ? !held_new : nx_v && nx_read;
  assign sl_ans    = nx_use && nx_ans;
  assign from_wait = nx_use && !nx_ans && !nx_read;
  assign sl_c      = sl_new ? ar_c : sl_e[3];
  assign sl_e      = held ? held_e : nx_v ? nx_e : {ar_c, s_arid[ar_c][3], s_arid[ar_c][1:0]};
  assign sl_line   = held ? held_line : nx_v ? nx_line : s_araddr[ar_c][31:5];
  assign sl_off    = held ? held_off  : nx_v ? nx_off  : s_araddr[ar_c][4:3];
  assign sl_len    = held ? held_len  : nx_v ? nx_len  : s_arlen[ar_c][1:0];
  assign sl_kind   = held ? held_kind : nx_v ? nx_kind : s_arkind[ar_c];
  assign sl_way    = nx_v ? nx_way  : s_arway[ar_c];
  assign sl_v      = !init && (!sl_new || s_arvalid[sl_c]);
  assign plain     = sl_new && sl_kind == PLAIN;
  assign listed    = sl_kind[2:1] != 2'd0;

  // The next one: answers, reads, waiting ones. (An entry that can go stays so until it does.)
  logic [E-1:0] c_ans, c_read, c_wait, not_now;
  logic [3:0]   ch;
  assign not_now = (sl_v && !sl_new) ? ~(E'(1) << sl_e) : '1;             // it is in the slot now
  assign c_ans   = e_ans   & not_now;
  assign c_read  = go_read & not_now;
  assign c_wait  = go_wait & not_now;
  always_comb begin
    ch = 4'd0;
    for (int i = E - 1; i >= 0; i--)
      if (c_ans != '0 ? c_ans[i] : c_read != '0 ? c_read[i] : c_wait[i]) ch = 4'(i);
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      nx_v <= 1'b0;  nx_ans <= 1'b0;  nx_read <= 1'b0;  nx_tgt <= 1'b0;  nx_kept <= 1'b0;  nx_e <= 4'd0;
      nx_line <= '0;  nx_kind <= '0;  nx_way <= '0;  nx_off <= '0;  nx_len <= '0;
    end else begin                               // (not used, as something is held: chosen again)
      nx_v    <= (c_ans | c_read | c_wait) != '0;
      nx_ans  <= c_ans != '0;
      nx_read <= c_ans == '0 && c_read != '0;
      nx_e    <= ch;          nx_tgt <= e_tgt[ch];   nx_kept <= e_kept[ch];
      nx_line <= e_line[ch];  nx_kind <= e_kind[ch];
      nx_way  <= e_way[ch];   nx_off <= e_off[ch];   nx_len  <= e_len[ch];
    end
  end

  // The requests for the same line that came before (one that ends in this cycle is no longer in the way)
  logic [E-1:0] same;
  logic         blocked;
  for (genvar g = 0; g < E; g++) begin : g_same
    assign same[g] = e_act[g] && !freed[g] && e_line[g] == sl_line;
  end
  assign blocked = sl_new && same != '0;
  for (genvar g = 0; g < WF; g++) begin : g_wsame
    assign b_now[g]   = m_bvalid && m_bready && wf_b == 3'(g);
    assign wf_same[g] = wf_v[g] && wf_line[g] == sl_line;     // (also one confirmed just now: it counts from the next cycle on)
  end

  // ------------------------------------------- the copies of the tags
  logic [IW-1:0]        idx;
  logic [1:0][WAYS-1:0] hit, hit_x;              // per D$: ways that list the line; ... exclusively
  logic                 commit, excl, other, own_x, oth_x, oth_any, need, tgt;
  assign idx = init ? init_idx : sl_line[IW-1:0];
  for (genvar c = 0; c < 2; c++) begin : g_copy
    for (genvar w = 0; w < WAYS; w++) begin : g_way
      logic [TW+1:0] mem [SETS];                 // LUT-RAM. {valid, exclusive, tag}
      logic [TW+1:0] q;
      logic          put, probed, we, v, x;
      assign q           = mem[idx];
      assign hit[c][w]   = q[TW+1] && q[TW-1:0] == sl_line[26:IW];
      assign hit_x[c][w] = hit[c][w] && q[TW];
      assign put    = commit && listed && sl_c == 1'(c) && sl_way == 2'(w);
      // answered: taken away, or shared from now on
      assign probed = commit && sl_ans && nx_tgt == 1'(c) && hit[c][w];
      assign we     = init || put || probed;
      assign v      = put || (probed && nx_kept);
      assign x      = put && excl;
      always_ff @(posedge clk) if (we) mem[idx] <= init ? '0 : {v, x, sl_line[26:IW]};
    end
  end
  assign other   = !sl_c;
  assign own_x   = hit_x[sl_c]  != '0;
  assign oth_x   = hit_x[other] != '0;
  assign oth_any = hit[other]   != '0;

  // ----------------------------------------------------------- decision
  logic send, own, wait_w, look;
  assign look      = sl_v && (from_wait || (sl_new && !plain && !blocked));    // looks the line up for the first time
  assign need      = (sl_kind == CODE) ? (own_x || oth_x) : (sl_kind == SHARE) ? oth_x : oth_any;
  assign tgt       = (sl_kind == CODE && own_x) ? sl_c : other;
  assign commit    = (look && !need) || (sl_v && sl_ans);
  assign excl      = sl_kind != SHARE || (sl_ans ? !nx_kept : !oth_any);
  assign own       = commit && sl_kind == OWN;
  assign wait_w    = wf_same != '0;
  assign send      = sl_v && (sl_read || (sl_new && plain) || (commit && !own && !wait_w));
  assign m_arvalid = send;
  assign m_araddr  = {sl_line, sl_off, 3'b000};
  assign m_arlen   = {6'd0, sl_len};
  assign m_arid    = plain ? {sl_c, s_arid[sl_c]} : {sl_e[3:2], 1'b0, sl_e[1:0]};
  // A request that can't go on has its entry to wait in: only a PLAIN one has to stay outside
  assign s_arready = {sl_c, !sl_c} & {2{sl_v && sl_new && (!plain || m_arready)}};

  // =============================================================== refills
  logic r_c, r_end;
  assign r_c      = m_rid[4];
  assign s_rvalid = {r_c, !r_c} & {2{m_rvalid}};
  assign s_rid    = m_rid[3:0];
  assign s_rdata  = m_rdata;
  assign s_rlast  = m_rlast;
  assign s_rexcl  = e_excl[{m_rid[4:3], m_rid[1:0]}];
  assign m_rready = s_rready[r_c];
  assign r_end    = m_rvalid && m_rready && m_rlast && !m_rid[3];
  for (genvar g = 0; g < E; g++) begin : g_free
    assign freed[g] = (r_end && {m_rid[4:3], m_rid[1:0]} == 4'(g));
  end

  // ================================================================ probes
  logic [1:0][3:0] p_pick, p_from;               // p_from: the last one sent. The others go first
  logic [1:0]      p_any;
  for (genvar c = 0; c < 2; c++) begin : g_pick
    logic [E-1:0] cand, late;
    assign late = cand & ({E{1'b1}} << p_from[c] << 1);
    for (genvar g = 0; g < E; g++) begin : g_c
      assign cand[g] = e_probe[g] && !e_psent[g] && e_tgt[g] == 1'(c);
    end
    always_comb begin
      p_pick[c] = 4'd0;
      for (int i = E - 1; i >= 0; i--) if (cand[i]) p_pick[c] = 4'(i);
      for (int i = E - 1; i >= 0; i--) if (late[i]) p_pick[c] = 4'(i);
    end
    assign p_any[c] = cand != '0;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        p_valid[c] <= 1'b0;  p_line[c] <= '0;  p_take[c] <= 1'b0;  p_id[c] <= 4'd0;  p_from[c] <= 4'd0;
      end else if (!p_valid[c] || p_ready[c]) begin
        p_valid[c] <= p_any[c];
        if (p_any[c]) begin
          p_line[c] <= e_line[p_pick[c]];  p_take[c] <= e_take[p_pick[c]];
          p_id[c]   <= p_pick[c];          p_from[c] <= p_pick[c];
        end
      end
    end
  end

  // ================================================================= state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      init <= 1'b1;  init_idx <= '0;
      held <= 1'b0;  held_new <= 1'b0;  held_e <= 4'd0;  ar_last <= 1'b0;
      held_line <= '0;  held_kind <= '0;  held_off <= '0;  held_len <= '0;
      e_wait <= '0;  e_probe <= '0;  e_ans <= '0;  e_read <= '0;  e_fill <= '0;
      e_line <= '0;  e_kind <= '0;  e_way <= '0;  e_off <= '0;  e_len <= '0;
      e_tgt <= '0;  e_take <= '0;  e_kept <= '0;  e_psent <= '0;  e_excl <= '0;
      dep <= '0;  e_wm <= '0;
      s_ownvalid <= 2'b00;  s_ownid <= 2'd0;
    end else begin
      if (init) begin
        init_idx <= init_idx + 1'b1;
        if (init_idx == '1) init <= 1'b0;
      end
      held     <= m_arvalid && !m_arready;
      held_new <= plain;
      held_e   <= sl_e;
      held_line <= sl_line;  held_kind <= sl_kind;  held_off <= sl_off;  held_len <= sl_len;
      s_ownvalid <= {sl_c, !sl_c} & {2{own}};
      s_ownid    <= sl_e[1:0];
      if (sl_v && sl_new && !held) ar_last <= sl_c;

      for (int i = 0; i < E; i++) begin
        // --- whatever ends elsewhere
        if (freed[i]) e_fill[i] <= 1'b0;
        dep[i]  <= dep[i]  & ~freed;
        e_wm[i] <= e_wm[i] & ~b_now;
        for (int c = 0; c < 2; c++) begin
          if (a_valid[c] && a_id[c] == 4'(i)) begin
            e_probe[i] <= 1'b0;  e_ans[i] <= 1'b1;  e_kept[i] <= a_kept[c];
          end
          if (p_any[c] && (!p_valid[c] || p_ready[c]) && p_pick[c] == 4'(i)) e_psent[i] <= 1'b1;
        end
        // --- the slot
        if (sl_v && !plain && sl_e == 4'(i)) begin
          if (sl_new) begin
            e_line[i] <= sl_line;  e_kind[i] <= sl_kind;  e_way[i] <= sl_way;  e_off[i] <= sl_off;  e_len[i] <= sl_len;
            dep[i]    <= same;
          end
          e_wait[i] <= blocked;
          e_ans[i]  <= 1'b0;
          if (look) begin
            e_probe[i] <= need;  e_psent[i] <= 1'b0;  e_tgt[i] <= tgt;  e_take[i] <= sl_kind != SHARE && sl_kind != CODE;
          end
          if (commit) begin
            e_excl[i] <= excl;
            e_wm[i]   <= wf_same & ~b_now;
          end
          // sent: an I$ refill is no longer our business. Can't be sent now, or the L2 doesn't take it: later
          e_read[i] <= (commit && !own && !(send && m_arready)) || (sl_read && !m_arready);
          if (send && m_arready && listed) e_fill[i] <= 1'b1;
        end
      end
      // Entries that end in the slot, for those that wait for them
      if (sl_v && (own || (send && m_arready && !listed && !plain)))
        for (int i = 0; i < E; i++) dep[i][sl_e] <= 1'b0;
    end
  end

endmodule
