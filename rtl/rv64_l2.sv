// rv64_l2.sv - second-level cache in front of the RAM, in block RAM
//
// A memory-side cache: AXI4 slave towards the system, master towards the memory. Everything that
// accesses the RAM goes through it, devices too, so nobody can see it. Physical addresses,
// 32-byte lines like the first-level caches, write-back, tree pseudo-LRU.
//
// What it expects: INCR bursts of doublewords that stay within a line, at most one read per ID in
// flight, all writes with the same ID. Reads of different IDs overtake each other and their
// beats interleave.
//
// Order: a write counts from its response on. It may still sit in the write queue then,
// but a read looks there first (below). Towards the memory nothing is assumed: a line
// isn't read before the memory has confirmed that it was written.
//
// One operation at a time looks up the RAMs, 4 cycles each (`ph`), as a line has 4 beats:
//   ph 0  the oldest request that can go gives the address: tags and first doubleword, all ways
//   ph 1  compare, decide (`go_*`). A read that hits puts its first beat into the output register:
//         the third cycle after its address was taken. Other beats follow one per cycle
//   ph 2  tags written, if they change. For writes: first doubleword written
// So an operation never sees another one half done. What can't be done now (below) goes back and
// waits for a change (`rel`), and others go first.
//   read, miss    a miss register (MSHR) gets the line from memory; its beats go out as they
//                 come, and into the RAM. The line being replaced is read in ph 0..3, into the
//                 write-back queue if it is dirty
//   whole line written, miss    replaces a line without reading memory
//   part of a line written, miss    the line is fetched, then the write tried again
//   prefetch      a read that misses also fetches the next PREFETCH lines, and the first read
//                 of a prefetched line the one PREFETCH further on, within 4 KiB. (A tag bit
//                 says "prefetched, not read yet".) A read that finds its line on its way as a
//                 prefetch takes it over. What can't start at once is forgotten.
//                 Programs that jump around use hardly any of these lines, and wait for them: while
//                 fewer than one in PF_GOOD gets read (`pf_score`), a miss fetches one line, not PREFETCH
// Can't be done now: the line is on its way in or out, no free MSHR, write-back queue full,
// the way to replace is itself being filled, or (reads) the line is in the write queue.
//
// URAM: the data (not the tags) go into UltraRAM, which has eight times as much per block. It is slower, above all with
// several blocks one behind the other, so its output goes into another register. The tags answer as before,
// so the way is known when the data come: only the beats to the requester and to the write-back queue are a
// cycle later, nothing else waits, and operations still follow every 4 cycles. What is being written at the same
// address isn't read with UltraRAM either (`behind`); it can't be initialised, and need not be.
//
// After reset it clears its tags, one set per cycle, and accepts nothing meanwhile.

module rv64_l2 #(
  parameter int KB       = 256,
  parameter int WAYS     = 4,                    // 4 or 8
  parameter int MSHRS    = 8,                    // misses in flight (up to 16)
  parameter int PREFETCH = 4,                    // lines ahead (0..7; 0: none)
  parameter int PF_GOOD  = 4,                    // it pays if one line in so many gets read
  parameter bit URAM     = 1'b0,                 // 1: data in UltraRAM, a hit takes a cycle longer (below)
  parameter int IDW      = 4                     // width of the slave port's read IDs
)(
  input  logic        clk,
  input  logic        rst_n,

  // Slave port
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] s_awaddr,
  input  logic [7:0]  s_awlen,                   // (WLAST says it)
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        s_awvalid,
  output logic        s_awready,
  input  logic [63:0] s_wdata,
  input  logic [7:0]  s_wstrb,
  input  logic        s_wlast,
  input  logic        s_wvalid,
  output logic        s_wready,
  output logic [1:0]  s_bresp,
  output logic        s_bvalid,
  input  logic        s_bready,
  input  logic [IDW-1:0] s_arid,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] s_araddr,
  input  logic [7:0]  s_arlen,                   // 0..3
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        s_arvalid,
  output logic        s_arready,
  input  logic        s_arkill,                  // the read accepted in the cycle before is void: no answer (rv64_hub; else 0)
  output logic [IDW-1:0] s_rid,
  output logic [63:0] s_rdata,
  output logic [1:0]  s_rresp,
  output logic        s_rlast,
  output logic        s_rvalid,
  input  logic        s_rready,

  // Master port: whole lines only. Reads have the MSHR's number as ID, writes ID 0
  output logic [31:0] m_awaddr,
  output logic [7:0]  m_awlen,
  output logic        m_awvalid,
  input  logic        m_awready,
  output logic [63:0] m_wdata,
  output logic [7:0]  m_wstrb,
  output logic        m_wlast,
  output logic        m_wvalid,
  input  logic        m_wready,
  input  logic        m_bvalid,
  output logic        m_bready,
  output logic [3:0]  m_arid,
  output logic [31:0] m_araddr,
  output logic [7:0]  m_arlen,
  output logic        m_arvalid,
  input  logic        m_arready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [3:0]  m_rid,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0] m_rdata,
  input  logic        m_rvalid,
  output logic        m_rready
);

  localparam int SETS = KB * 1024 / 32 / WAYS;
  localparam int IW   = $clog2(SETS);
  localparam int TW   = 27 - IW;
  localparam int WW   = $clog2(WAYS);
  localparam int KW   = $clog2(MSHRS);
  localparam int RQ   = 4;                       // reads waiting for a lookup
  localparam int WQ   = 4;                       // writes accepted
  localparam int EQ   = 4;                       // lines to write back
  localparam logic [1:0] READ = 2'd0, WRITE = 2'd1, FETCH = 2'd2;

  // ============================================================ block RAMs
  // Tags: {prefetched, valid, dirty, tag} per way. Data: {set, beat}. One read and one write port each;
  // the pseudo-LRU tree of a set is stored alike.
  logic [IW-1:0]           rd_idx;               // read address ...
  logic [1:0]              rd_beat;
  logic                    rd_first;             // ... of a new operation: tags too
  logic [WAYS*(TW+3)-1:0]  tag_q;
  logic [WAYS*64-1:0]      data_q;
  logic [WAYS-2:0]         lru_q;
  logic [WAYS-1:0]         tw_en;
  logic [IW-1:0]           tw_idx;
  logic [TW+2:0]           tw_data;
  logic                    lw_en;
  logic [WAYS-2:0]         lw_data;
  logic [WAYS-1:0]         dw_en;
  logic [IW+1:0]           dw_addr;
  logic [7:0]              dw_be;
  logic [63:0]             dw_data;

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    (* ram_style = "block" *) logic [TW+2:0] tags [SETS];   // (never UltraRAM: the answer is needed in the next cycle)
    logic [TW+2:0] tq;
    logic [63:0]   dq;
    always_ff @(posedge clk) begin
      if (rd_first) tq <= tags[rd_idx];
      if (tw_en[w]) tags[tw_idx] <= tw_data;
    end
    if (URAM) begin : g_ultra
      (* ram_style = "ultra" *) logic [63:0] data [SETS*4];
      logic [63:0] d1;
      always_ff @(posedge clk) begin
        d1 <= data[{rd_idx, rd_beat}];
        dq <= d1;
        for (int b = 0; b < 8; b++)
          if (dw_en[w] && dw_be[b]) data[dw_addr][8*b +: 8] <= dw_data[8*b +: 8];
      end
    end else begin : g_block
      logic [63:0] data [SETS*4];
      always_ff @(posedge clk) begin
        dq <= data[{rd_idx, rd_beat}];
        for (int b = 0; b < 8; b++)
          if (dw_en[w] && dw_be[b]) data[dw_addr][8*b +: 8] <= dw_data[8*b +: 8];
      end
    end
    assign tag_q[w*(TW+3) +: TW+3] = tq;
    assign data_q[w*64 +: 64]      = dq;
  end

  (* ram_style = "block" *) logic [WAYS-2:0] lru [SETS];
  always_ff @(posedge clk) begin
    if (rd_first) lru_q <= lru[rd_idx];
    if (lw_en) lru[tw_idx] <= lw_data;
  end

  // ============================================================ read queue
  // [0] is the oldest. `rq_w`: tried in vain, waits for `rel`
  logic [2:0]  rq_n;
  logic [IDW-1:0] rq_id [RQ];
  logic [26:0] rq_line [RQ];
  logic [1:0]  rq_off  [RQ];
  logic [1:0]  rq_len  [RQ];
  logic [RQ-1:0] rq_v, rq_w;
  logic        init;                             // clearing the tags
  logic        rq_push, rq_pop;
  logic [1:0]  rq_sel, op_src;                   // chosen now; of the operation under way
  logic [2:0]  rq_at;                            // where a new one goes
  assign s_arready = !rq_n[2] && !init;
  // Called back: taken out by an operation that does nothing. It can't have begun to do anything yet
  logic [RQ-1:0] rq_dead, dead_now;
  logic          op_dead, new_v;
  logic [1:0]    new_at;                         // where the last one went
  for (genvar g = 0; g < RQ; g++) begin : g_dead
    assign dead_now[g] = rq_dead[g] || (s_arkill && new_v && new_at == 2'(g));
  end
  assign rq_push   = s_arvalid && s_arready;
  assign rq_at     = rq_n - 3'(rq_pop);

  // =========================================================== write queue
  // A ring. Entries from *_ap on are not in the RAM yet, those before *_w have all their data;
  // from *_b on, the response has not been given. An entry is free once both passed it.
  logic [2:0]  wq_aw, wq_w, wq_ap, wq_b;         // next address, data, to be applied, response
  logic [1:0]  wq_beat;                          // of the data coming in: beats so far
  logic [26:0] wq_line [WQ];
  logic [1:0]  wq_off  [WQ];
  logic [31:0] wq_be   [WQ];
  logic [63:0] wq_data [WQ*4];
  logic        wq_wait;                          // the oldest one was tried in vain
  logic        wq_go, w_go;
  logic [1:0]  w_at;                             // place in the line of the beat coming in
  assign s_awready = (wq_aw - wq_ap) < 3'd4 && (wq_aw - wq_b) < 3'd4 && !init;
  assign s_wready  = wq_w != wq_aw;
  assign s_bvalid  = wq_b != wq_w;
  assign s_bresp   = 2'b00;
  assign wq_go     = s_awvalid && s_awready;
  assign w_go      = s_wvalid && s_wready;
  assign w_at      = wq_off[wq_w[1:0]] + wq_beat;

  always_ff @(posedge clk) begin
    if (w_go) wq_data[{wq_w[1:0], w_at}] <= s_wdata;
  end

  // ============================================================= MSHRs, write-backs
  logic [MSHRS-1:0] ms_v, ms_sent, ms_dem;       // in use; address sent; somebody waits for it
  logic [26:0]      ms_line [MSHRS];
  logic [WW-1:0]    ms_way  [MSHRS];
  logic [IDW-1:0]   ms_id   [MSHRS];
  logic [1:0]       ms_off  [MSHRS];
  logic [1:0]       ms_len  [MSHRS];
  logic [1:0]       ms_cnt  [MSHRS];             // beats written
  logic [KW-1:0]    ms_free;
  logic             ms_full;

  logic [2:0]  eq_a, eq_f, eq_aw, eq_w, eq_b;    // next: free, complete, address, data, response
  logic [1:0]  eq_beat;
  logic [26:0] eq_line [EQ];
  logic [63:0] eq_data [EQ*4];

  // A line came in, went out, or a write was applied: whatever waited may try again
  logic        rel, fill_done, wr_done;
  assign rel = fill_done || (m_bvalid && m_bready) || wr_done;

  logic          fr_v;                           // a beat came from memory: for which MSHR, which one
  logic [KW-1:0] fr_ms;
  logic [1:0]    fr_beat;
  logic          wr_v;                           // a doubleword of a write goes into the RAM now

  // ========================================================= choice (ph 0)
  logic [1:0]  ph;
  logic        op_v;                             // an operation is under way
  logic [1:0]  op_kind;
  logic [26:0] op_line;
  logic [1:0]  op_off, op_len;
  logic [IDW-1:0] op_id;
  logic        can_rd, can_wr, wr_urgent, w_first;
  logic        start, behind;
  logic [1:0]  st_kind;
  logic [26:0] st_line;
  logic [1:0]  st_off;
  // Lines to prefetch: two jobs of `n` lines each, from `line` on
  logic [2:0]  pf_n0, pf_n1;
  logic [26:0] pf_line, pf_line1;
  logic        pf_v;
  assign pf_v = pf_n0 != 3'd0;
  logic [3:0]  of_n;                             // output queue: beats in it
  logic [2:0]  late;                             // a beat from memory has waited this long
  logic [2:0]  wq_have;                          // complete writes
  logic [2:0]  wq_nx;                            // (an operation starts while the last beat of the one before is read)
  assign wq_nx     = wq_ap + 3'(wr_done);
  assign wq_have   = wq_w - wq_nx;
  assign wr_urgent = w_first || wq_have > 3'd2;

  always_comb begin
    rq_sel = 2'd0;
    for (int i = RQ - 1; i >= 0; i--) if (rq_v[i] && !rq_w[i]) rq_sel = 2'(i);
  end
  assign can_rd  = (rq_v & ~rq_w) != '0 && of_n < (URAM ? 4'd3 : 4'd4);  // (4 + the last beat of the one before; or the last two)
  assign can_wr  = wq_have != 3'd0 && !wq_wait && late != 3'd7;
  // A read that begins in the upper half of the line would be too early for a doubleword that is
  // being written just now: by the write before (its beats 2 and 3), or the last one from memory
  assign behind  = st_off[1] && (wr_v || (fr_v && fr_beat == 2'd3));
  assign start   = ph == 2'd0 && !init && (can_rd || can_wr || pf_v) && !behind;
  assign st_kind = (can_wr && (wr_urgent || !can_rd)) ? WRITE : can_rd ? READ : FETCH;
  assign st_line = (st_kind == WRITE) ? wq_line[wq_nx[1:0]] : (st_kind == READ) ? rq_line[rq_sel] : pf_line;
  assign st_off  = (st_kind == READ) ? rq_off[rq_sel] : 2'd0;

  logic [1:0] beat;                              // read in this cycle: from op_off on, wrapping
  assign rd_first = ph == 2'd0;
  assign beat     = rd_first ? st_off : op_off + ph;
  assign rd_beat  = beat;
  assign rd_idx   = rd_first ? st_line[IW-1:0] : op_line[IW-1:0];

  // ======================================================= decision (ph 1)
  logic [WAYS-1:0]  hit_w, vic_w, use_w;         // ways, one-hot
  logic             hit, vic_dirty, dec;
  logic [TW-1:0]    vic_tag;
  logic [WW-1:0]    vic;
  logic [MSHRS-1:0] ms_same, ms_clash, ms_begun;
  logic             in_wq, in_eq, coming, free, take;
  logic             op_full;                     // a write of the whole line
  logic             go_hit, go_miss, go_join;
  logic             go_evict;
  logic             was_pf, first_use;           // the line was prefetched; and this is its first read
  assign dec     = op_v && ph == 2'd1;
  assign op_full = op_kind == WRITE && wq_be[wq_ap[1:0]] == 32'hFFFF_FFFF;

  for (genvar w = 0; w < WAYS; w++) begin : g_hit
    assign hit_w[w] = tag_q[w*(TW+3) + TW+1] && tag_q[w*(TW+3) +: TW] == op_line[26:IW];
    assign vic_w[w] = vic == WW'(w);
  end
  if (WAYS == 8) begin : g_vic8                  // the tree: 0 top, 1 2 halves, 3..6 quarters; 1: upper one next
    logic [1:0] q;
    assign vic[2] = lru_q[0];
    assign vic[1] = vic[2] ? lru_q[2] : lru_q[1];
    assign q      = vic[2:1];
    assign vic[0] = (q == 2'd0) ? lru_q[3] : (q == 2'd1) ? lru_q[4] : (q == 2'd2) ? lru_q[5] : lru_q[6];
  end else begin : g_vic4
    assign vic[1] = lru_q[0];
    assign vic[0] = vic[1] ? lru_q[2] : lru_q[1];
  end
  always_comb begin
    vic_dirty = 1'b0;
    vic_tag   = '0;
    for (int w = 0; w < WAYS; w++) if (vic_w[w]) begin
      vic_dirty = tag_q[w*(TW+3) + TW] && tag_q[w*(TW+3) + TW+1];
      vic_tag   = vic_tag | tag_q[w*(TW+3) +: TW];
    end
  end

  for (genvar k = 0; k < MSHRS; k++) begin : g_ms
    assign ms_same[k]  = ms_v[k] && ms_line[k] == op_line;
    assign ms_clash[k] = ms_v[k] && ms_line[k][IW-1:0] == op_line[IW-1:0] && ms_way[k] == vic;
    assign ms_begun[k] = ms_cnt[k] != 2'd0 || (fr_v && fr_ms == KW'(k));
  end
  always_comb begin
    in_wq = 1'b0;
    in_eq = 1'b0;
    for (int i = 0; i < WQ; i++)
      if ({1'b0, 2'(i) - wq_nx[1:0]} < wq_have && wq_line[i] == op_line) in_wq = 1'b1;
    for (int i = 0; i < EQ; i++)
      if ({1'b0, 2'(i) - eq_b[1:0]} < (eq_a - eq_b) && eq_line[i] == op_line) in_eq = 1'b1;
    ms_free = '0;
    for (int k = MSHRS - 1; k >= 0; k--) if (!ms_v[k]) ms_free = KW'(k);
  end
  assign ms_full  = &ms_v;
  assign hit      = hit_w != '0;                 // (also a line that is still coming)
  assign coming   = ms_same != '0;
  assign free     = !in_eq && ms_clash == '0 && !(vic_dirty && (eq_a - eq_b) == 3'd4) && (op_full || !ms_full);
  assign take     = dec && !op_dead && !(op_kind == READ && in_wq);
  assign go_hit   = take && hit && !coming;
  assign go_miss  = take && !hit && free;
  assign go_join  = take && op_kind == READ && (ms_same & ~ms_dem & ~ms_begun) != '0;
  assign go_evict = go_miss && vic_dirty;
  assign use_w    = hit ? hit_w : vic_w;
  always_comb begin
    was_pf = 1'b0;
    for (int w = 0; w < WAYS; w++) if (hit_w[w]) was_pf = tag_q[w*(TW+3) + TW+2];
  end
  assign first_use = (go_hit || go_join) && op_kind == READ && was_pf;

  logic [26:0] line_q;                           // of the operation whose beats are under way (to ph 0)

  // What to prefetch (ph 2): from which line on, how many (up to the end of the 4 KiB)
  logic        pa_first, pa_miss, pa_fetch;      // the operation was a first use / a miss of a read / of a prefetch
  logic [6:0]  pa_at, pa_max;
  logic [2:0]  pa_n;
  logic [7:0]  pf_score;                         // +PF_GOOD for a prefetched line read, -1 for each one fetched
  logic [2:0]  pf_ahead;                         // lines after a miss
  assign pf_ahead = (PREFETCH > 1 && !pf_score[7]) ? 3'd1 : 3'(PREFETCH);
  always_comb begin
    pa_at  = line_q[6:0] + (pa_first ? 7'(PREFETCH) : 7'd1);
    pa_max = 7'd127 - line_q[6:0];              // lines after this one
    pa_n   = 3'd0;
    if (pa_first)                       pa_n = ({1'b0, pa_max} + 8'd1 > 8'(PREFETCH)) ? 3'd1 : 3'd0;
    else if (pa_miss) pa_n = ({1'b0, pa_max} + 8'd1 > 8'(pf_ahead)) ? pf_ahead : pa_max[2:0];
    if (PREFETCH == 0) pa_n = 3'd0;
  end

  logic go_read, go_write, go_fetch, retry;
  assign go_read  = go_hit && op_kind == READ;
  assign go_write = (go_hit && op_kind == WRITE) || (go_miss && op_full);
  assign go_fetch = go_miss && !op_full;
  assign retry    = dec && !op_dead && !(go_read || go_write || go_join || (go_miss && op_kind == READ));
  assign rq_pop   = dec && op_kind == READ && !retry;

  // ========================================== the beats of an operation (ph 1..3, 0)
  // Beat by beat, a cycle after its address (b_*): into the RAM. Out to the requester or the write-back queue
  // in the same cycle, or a cycle later with UltraRAM (r_*)
  logic [WAYS-1:0] way_q, b_way;
  logic            b_read_q, b_evict_q, b_write_q;     // decided in ph 1, for the beats after the first
  logic            b_read, b_evict, b_write;
  logic [1:0]      b_n, b_at;                    // which beat of the operation; its place in the line
  logic            b_v;
  logic [63:0]     b_data, e_data;               // of the way that hits; of the one that is replaced
  assign b_v     = op_v && ph != 2'd0;
  logic            b_last_q;                     // the fourth one comes while the next operation starts
  assign b_n     = b_last_q ? 2'd3 : ph - 2'd1;
  logic [1:0]      off_q, len_q;
  logic [IDW-1:0]  id_q;
  assign b_way   = dec ? use_w : way_q;
  assign b_read  = dec ? go_read  : b_read_q  && (b_v || b_last_q);
  assign b_evict = dec ? go_evict : b_evict_q && (b_v || b_last_q);
  assign b_write = dec ? go_write : b_write_q && (b_v || b_last_q);
  assign b_at    = off_q + b_n;
  logic            r_read, r_evict;
  logic [WAYS-1:0] r_way, r_vic;                 // the way read, or replaced
  logic [1:0]      r_n, r_at, r_len;
  logic [IDW-1:0]  r_id;
  if (URAM) begin : g_later
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        r_read <= 1'b0;  r_evict <= 1'b0;  r_way <= '0;
        r_n    <= '0;    r_at    <= '0;    r_len <= '0;  r_id <= '0;
      end else begin
        r_read <= b_read;  r_evict <= b_evict;  r_way <= b_way;
        r_n    <= b_n;     r_at    <= b_at;     r_len <= len_q;  r_id <= id_q;
      end
    end
    assign r_vic = r_way;
  end else begin : g_now
    assign r_read = b_read;
    assign r_evict = b_evict;
    assign r_way  = dec ? hit_w : way_q;         // (rather than `use_w`: less to wait for)
    assign r_vic  = dec ? vic_w : way_q;
    assign r_n    = b_n;
    assign r_at   = b_at;
    assign r_len  = len_q;
    assign r_id   = id_q;
  end
  always_comb begin
    b_data = '0;
    e_data = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (r_way[w]) b_data = b_data | data_q[w*64 +: 64];
      if (r_vic[w]) e_data = e_data | data_q[w*64 +: 64];
    end
  end

  always_ff @(posedge clk) begin
    if (r_evict) eq_data[{eq_f[1:0], r_at}] <= e_data;
  end

  // Writing: one register between the write queue and the RAM
  logic [WAYS-1:0] wr_way;
  logic [IW+1:0]   wr_addr;
  logic [7:0]      wr_be;
  logic [63:0]     wr_data;
  logic [31:0]     be_now;
  assign be_now  = wq_be[wq_ap[1:0]];
  assign wr_done = b_write_q && b_last_q;        // (its last beat is being read from the queue)

  // ================================================= beats from the memory
  // A beat goes into the RAM, and out if somebody waits for it, in the same cycle: when neither the
  // write port nor the output is taken.
  logic [63:0]   fr_data;
  logic [1:0]    fr_rel;
  logic          fr_out, fr_go, fr_last;
  logic          o_ld, o_fill;                   // output register can be loaded; from the memory's beat
  assign fr_beat   = ms_cnt[fr_ms];
  assign fr_rel    = fr_beat - ms_off[fr_ms];
  assign fr_out    = ms_dem[fr_ms] && fr_beat >= ms_off[fr_ms] && fr_rel <= ms_len[fr_ms];
  assign fr_last   = fr_rel == ms_len[fr_ms];
  assign fr_go     = fr_v && !wr_v && (!fr_out || o_fill);
  assign fill_done = fr_go && fr_beat == 2'd3;
  assign m_rready  = !fr_v || fr_go;

  assign dw_addr = wr_v ? wr_addr : {ms_line[fr_ms][IW-1:0], fr_beat};
  assign dw_be   = wr_v ? wr_be   : 8'hFF;
  assign dw_data = wr_v ? wr_data : fr_data;
  for (genvar w = 0; w < WAYS; w++) begin : g_dw
    assign dw_en[w] = wr_v ? wr_way[w] : fr_go && ms_way[fr_ms] == WW'(w);
  end

  // ================================================================ output
  // Beats of hits that find the output register taken wait in a queue
  logic [IDW+64:0] of_data [8];
  logic [2:0]  of_rd, of_wr;
  logic        of_push, of_pop, h_v, turn;       // turn: the memory's beat goes first
  logic [IDW+64:0] h_beat, b_beat;                   // {last, ID, data}
  assign b_beat  = {r_n == r_len, r_id, b_data};
  assign h_beat  = (of_n != 4'd0) ? of_data[of_rd] : b_beat;
  logic        b_out, h_may;                     // (h_may: before it is known whether a read hits)
  assign h_may   = of_n != 4'd0 || ((dec && !URAM) ? op_kind == READ : b_out);
  assign b_out   = r_read && r_n <= r_len;
  assign h_v     = of_n != 4'd0 || b_out;
  assign o_ld    = !s_rvalid || s_rready;
  assign o_fill  = o_ld && fr_v && fr_out && !wr_v && (!h_may || turn);
  assign of_pop  = of_n != 4'd0 && o_ld && !o_fill;
  assign of_push = b_out && !(of_n == 4'd0 && o_ld && !o_fill);
  assign s_rresp = 2'b00;
  always_ff @(posedge clk) begin
    if (of_push) of_data[of_wr] <= b_beat;
  end

  // ================================================================== tags
  // Written in ph 2: the new line, or that this one is dirty now. The LRU tree points away from the way
  logic            t_tag, t_lru;
  logic [WAYS-1:0] t_way;
  logic            t_dirty, t_pf;
  logic [WAYS-2:0] t_tree, tree_n;
  logic [IW-1:0]   init_idx;
  if (WAYS == 8) begin : g_tree8
    logic lo, a, b;                              // used: lower half; lower quarter; lower way of a pair
    assign lo = |use_w[3:0];
    assign a  = lo ? |use_w[1:0] : |use_w[5:4];
    assign b  = use_w[0] || use_w[2] || use_w[4] || use_w[6];
    assign tree_n = {(|use_w[7:6]) ? b : lru_q[6], (|use_w[5:4]) ? b : lru_q[5],
                     (|use_w[3:2]) ? b : lru_q[4], (|use_w[1:0]) ? b : lru_q[3],
                     lo ? lru_q[2] : a, lo ? a : lru_q[1], lo};
  end else begin : g_tree4
    logic lo;
    assign lo     = |use_w[1:0];
    assign tree_n = {lo ? lru_q[2] : use_w[2], lo ? use_w[0] : lru_q[1], lo};
  end
  assign tw_en   = init ? '1 : t_way & {WAYS{t_tag}};
  assign tw_idx  = init ? init_idx : line_q[IW-1:0];
  assign tw_data = init ? '0 : {t_pf, 1'b1, t_dirty, line_q[26:IW]};
  assign lw_en   = init || t_lru;
  assign lw_data = init ? '0 : t_tree;

  // ============================================================ to the memory
  logic          ar_free, pick_v;
  logic [KW-1:0] pick;                           // the next address to send: a prefetch last
  always_comb begin
    pick = '0;
    for (int k = MSHRS - 1; k >= 0; k--) if (ms_v[k] && !ms_sent[k]) pick = KW'(k);
    for (int k = MSHRS - 1; k >= 0; k--) if (ms_v[k] && !ms_sent[k] && ms_dem[k]) pick = KW'(k);
  end
  assign pick_v  = (ms_v & ~ms_sent) != '0;
  assign ar_free = !m_arvalid || m_arready;
  assign m_arlen = 8'd3;

  assign m_awaddr  = {eq_line[eq_aw[1:0]], 5'b0};
  assign m_awlen   = 8'd3;
  assign m_awvalid = eq_aw != eq_f;
  assign m_wdata   = eq_data[{eq_w[1:0], eq_beat}];
  assign m_wstrb   = 8'hFF;
  assign m_wlast   = eq_beat == 2'd3;
  assign m_wvalid  = eq_w != eq_f;               // (never waits for AWREADY: the memory may wait for data first)
  assign m_bready  = 1'b1;

  // ================================================================= state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      init     <= 1'b1;
      init_idx <= '0;
      ph       <= 2'd0;
      op_v     <= 1'b0;
      op_kind  <= READ;
      op_line  <= '0;  op_off <= '0;  op_len <= '0;  op_id <= '0;  op_src <= '0;
      line_q   <= '0;  off_q  <= '0;  len_q  <= '0;  id_q  <= '0;
      b_last_q <= 1'b0;
      way_q    <= '0;
      b_read_q <= 1'b0;  b_evict_q <= 1'b0;  b_write_q <= 1'b0;
      pa_first <= 1'b0;  pa_miss <= 1'b0;  pa_fetch <= 1'b0;  pf_score <= 8'd255;
      t_tag    <= 1'b0;  t_lru <= 1'b0;  t_way <= '0;  t_dirty <= 1'b0;  t_pf <= 1'b0;  t_tree <= '0;
      wr_v     <= 1'b0;  wr_way <= '0;  wr_addr <= '0;  wr_be <= '0;  wr_data <= '0;
      rq_n     <= '0;  rq_v <= '0;  rq_w <= '0;
      rq_dead  <= '0;  op_dead <= 1'b0;  new_v <= 1'b0;  new_at <= '0;
      wq_aw    <= '0;  wq_w <= '0;  wq_ap <= '0;  wq_b <= '0;  wq_beat <= '0;
      wq_wait  <= 1'b0;  w_first <= 1'b0;
      eq_a     <= '0;  eq_f <= '0;  eq_aw <= '0;  eq_w <= '0;  eq_b <= '0;  eq_beat <= '0;
      ms_v     <= '0;  ms_sent <= '0;  ms_dem <= '0;
      pf_n0    <= '0;  pf_n1 <= '0;  pf_line <= '0;  pf_line1 <= '0;
      fr_v     <= 1'b0;  fr_ms <= '0;  fr_data <= '0;  late <= '0;
      of_n     <= '0;  of_rd <= '0;  of_wr <= '0;  turn <= 1'b0;
      s_rvalid <= 1'b0;  s_rid <= '0;  s_rdata <= '0;  s_rlast <= 1'b0;
      m_arvalid <= 1'b0;  m_arid <= '0;  m_araddr <= '0;
      for (int i = 0; i < RQ; i++) begin rq_id[i] <= '0; rq_line[i] <= '0; rq_off[i] <= '0; rq_len[i] <= '0; end
      for (int i = 0; i < WQ; i++) begin wq_line[i] <= '0; wq_off[i] <= '0; wq_be[i] <= '0; end
      for (int i = 0; i < EQ; i++) eq_line[i] <= '0;
      for (int k = 0; k < MSHRS; k++) begin
        ms_line[k] <= '0; ms_way[k] <= '0; ms_id[k] <= '0; ms_off[k] <= '0; ms_len[k] <= '0; ms_cnt[k] <= '0;
      end
    end else begin
      if (init) begin
        init_idx <= init_idx + 1'b1;
        if (init_idx == '1) init <= 1'b0;
      end

      // --- the operation
      if (start) begin
        op_v <= 1'b1;  ph <= 2'd1;
        op_dead <= st_kind == READ && dead_now[rq_sel];
        op_kind <= st_kind;  op_line <= st_line;  op_off <= st_off;
        op_len  <= rq_len[rq_sel];  op_id <= rq_id[rq_sel];  op_src <= rq_sel;
        line_q  <= st_line;  off_q <= st_off;  len_q <= rq_len[rq_sel];  id_q <= rq_id[rq_sel];
      end else if (ph != 2'd0) begin
        ph <= ph + 2'd1;
      end else begin
        op_v <= 1'b0;
      end
      b_last_q <= ph == 2'd3;
      // --- what to prefetch: the job under way, and one more. A third replaces the second
      if (pa_n != 3'd0) begin
        if (pf_v) begin pf_n1 <= pa_n;  pf_line1 <= {line_q[26:7], pa_at}; end
        else      begin pf_n0 <= pa_n;  pf_line  <= {line_q[26:7], pa_at}; end
      end else if (start && st_kind == FETCH) begin
        if (pf_n0 == 3'd1) begin pf_n0 <= pf_n1;  pf_line <= pf_line1;  pf_n1 <= 3'd0; end
        else               begin pf_n0 <= pf_n0 - 3'd1;  pf_line[6:0] <= pf_line[6:0] + 7'd1; end
      end
      if (dec) begin
        way_q <= use_w;  b_read_q <= go_read;  b_evict_q <= go_evict;  b_write_q <= go_write;
      end
      if (pa_first) pf_score <= (pf_score > 8'd255 - 8'(PF_GOOD)) ? 8'd255 : pf_score + 8'(PF_GOOD);
      else if (pa_fetch && pf_score != 8'd0) pf_score <= pf_score - 8'd1;
      pa_fetch <= go_miss && op_kind == FETCH;
      pa_first <= first_use;
      pa_miss  <= go_miss && op_kind == READ;
      t_tag   <= go_miss || go_write || first_use;   // (a prefetched line isn't dirty before its first use)
      t_lru   <= go_miss || (go_hit && op_kind != FETCH);
      t_way   <= use_w;
      t_dirty <= go_write;
      t_pf    <= op_kind == FETCH;
      t_tree  <= tree_n;
      if (go_evict) begin
        eq_line[eq_a[1:0]] <= {vic_tag, op_line[IW-1:0]};
        eq_a               <= eq_a + 3'd1;
      end
      if (r_evict && r_n == 2'd3) eq_f <= eq_f + 3'd1;
      wr_v    <= b_write;
      wr_way  <= b_way;
      wr_addr <= {line_q[IW-1:0], b_at};
      wr_be   <= be_now[8*b_at +: 8];
      wr_data <= wq_data[{wq_ap[1:0], b_at}];

      // --- read queue
      if (rq_pop)
        for (int i = 0; i < RQ - 1; i++) if (2'(i) >= op_src) begin
          rq_id[i] <= rq_id[i+1];  rq_line[i] <= rq_line[i+1];
          rq_off[i] <= rq_off[i+1];  rq_len[i] <= rq_len[i+1];
        end
      if (rq_push) begin
        rq_id[rq_at[1:0]]   <= s_arid;
        rq_line[rq_at[1:0]] <= s_araddr[31:5];
        rq_off[rq_at[1:0]]  <= s_araddr[4:3];
        rq_len[rq_at[1:0]]  <= s_arlen[1:0];
      end
      rq_n   <= rq_at + 3'(rq_push);
      new_v  <= rq_push;
      new_at <= rq_at[1:0];
      for (int i = 0; i < RQ; i++) begin
        if (rq_pop && 2'(i) >= op_src) rq_dead[i] <= (i < RQ - 1) && dead_now[(i + 1) % RQ];    // (free places: 0)
        else                           rq_dead[i] <= dead_now[i];
      end
      for (int i = 0; i < RQ; i++) begin
        rq_v[i] <= 3'(i) < rq_at + 3'(rq_push);
        if (rel) rq_w[i] <= 1'b0;
        else if (rq_pop && 2'(i) >= op_src) rq_w[i] <= (i < RQ - 1) && rq_w[(i + 1) % RQ];
        else if (retry && op_kind == READ && 2'(i) == op_src) rq_w[i] <= 1'b1;
      end

      // --- write queue
      if (wq_go) begin
        wq_line[wq_aw[1:0]] <= s_awaddr[31:5];
        wq_off[wq_aw[1:0]]  <= s_awaddr[4:3];
        wq_be[wq_aw[1:0]]   <= '0;
        wq_aw               <= wq_aw + 3'd1;
      end
      if (w_go) begin
        wq_be[wq_w[1:0]][8*w_at +: 8] <= s_wstrb;
        wq_beat <= s_wlast ? 2'd0 : wq_beat + 2'd1;
        if (s_wlast) wq_w <= wq_w + 3'd1;
      end
      if (s_bvalid && s_bready) wq_b <= wq_b + 3'd1;
      wq_ap <= wq_nx;
      if (rel) wq_wait <= 1'b0;
      else if (retry && op_kind == WRITE) wq_wait <= 1'b1;
      // A read waits for a write: the writes go first until none is left
      if (dec && op_kind == READ && in_wq) w_first <= 1'b1;
      else if (wq_have == 3'd0)            w_first <= 1'b0;

      // --- MSHRs
      if (go_fetch) begin
        ms_v[ms_free]    <= 1'b1;
        ms_sent[ms_free] <= 1'b0;
        ms_dem[ms_free]  <= op_kind == READ;
        ms_line[ms_free] <= op_line;
        ms_way[ms_free]  <= vic;
        ms_cnt[ms_free]  <= 2'd0;
        ms_id[ms_free]   <= op_id;
        ms_off[ms_free]  <= op_off;
        ms_len[ms_free]  <= op_len;
      end
      for (int k = 0; k < MSHRS; k++) if (go_join && ms_same[k]) begin
        ms_dem[k] <= 1'b1;  ms_id[k] <= op_id;  ms_off[k] <= op_off;  ms_len[k] <= op_len;
      end
      if (ar_free) begin                         // (straight from the decision if nothing else waits)
        m_arvalid <= pick_v || go_fetch;
        m_arid    <= pick_v ? 4'(pick) : 4'(ms_free);
        m_araddr  <= pick_v ? {ms_line[pick], 5'b0} : {op_line, 5'b0};
        if (pick_v)        ms_sent[pick]    <= 1'b1;
        else if (go_fetch) ms_sent[ms_free] <= 1'b1;
      end

      // --- beats from memory
      if (m_rready) begin
        fr_v    <= m_rvalid;
        fr_ms   <= m_rid[KW-1:0];
        fr_data <= m_rdata;
      end
      if (fr_go) begin
        ms_cnt[fr_ms] <= fr_beat + 2'd1;
        if (fill_done) ms_v[fr_ms] <= 1'b0;
      end
      late <= (!fr_v || fr_go) ? 3'd0 : (late == 3'd7) ? 3'd7 : late + 3'd1;

      // --- output
      if (o_ld) begin
        s_rvalid <= h_v || o_fill;
        {s_rlast, s_rid, s_rdata} <= o_fill ? {fr_last, ms_id[fr_ms], fr_data} : h_beat;
        turn <= h_may && !o_fill;
      end
      if (of_push) of_wr <= of_wr + 3'd1;
      if (of_pop)  of_rd <= of_rd + 3'd1;
      of_n <= of_n + 4'(of_push) - 4'(of_pop);

      // --- write-backs
      if (m_awvalid && m_awready) eq_aw <= eq_aw + 3'd1;
      if (m_wvalid && m_wready) begin
        eq_beat <= eq_beat + 2'd1;
        if (m_wlast) eq_w <= eq_w + 3'd1;
      end
      if (m_bvalid) eq_b <= eq_b + 3'd1;
    end
  end

endmodule
