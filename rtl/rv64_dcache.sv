// rv64_dcache.sv - non-blocking data cache: 16 KiB, 4-way, 32-byte lines,
//                   pseudo-LRU, write-back + write-allocate, MSHRS misses in flight
//
// The cache itself has no pipeline registers for loads and stores: the
// in-order core's memory pipe (rv64_dmem) and the out-of-order core's
// load/store unit both sit on top of it. Four ports:
//
//   load   : combinational lookup. The answer is one of
//              ld_hit  : ld_data is valid (also for a line still being
//                        refilled, once its doubleword has arrived)
//              ld_wait : a miss was started or joined; the doubleword will
//                        come by on the fill bus, tagged with ld_mshr
//              neither : no room now (or ld_miss_ok = 0); look up again
//   store  : a committed store. st_ack = written this cycle. A store that
//            misses starts a refill and simply stays until it hits. While
//            it waits, every other cycle looks up one of the stores behind
//            it (`pf`), to start the refill that one will need.
//            If it and the three behind it write the whole line (`st_full`),
//            the line isn't read: it gets its way at once and the stores hit.
//            Until the last of them is written the user has the rest (loads
//            find it in the store queue). `st_soon`: that may still become so;
//            the store doesn't start a refill.
//   fill   : every refill beat, as it arrives (for loads that wait)
//   special: atomics, uncached accesses, CBOs and the FENCE.I flush, one at a time.
//            They start once every miss and write-back has finished; the user
//            drains its stores first and sends no loads meanwhile. Only an atomic
//            announced by `sp_soon` waits for nothing: it is like a store that is served
//            before those in the queue. The flush
//            looks at one set per cycle, and stays while it has a dirty line.
//
// Miss handling: the victim way is invalidated when the miss starts, and a
// dirty victim's line moves to the write-back queue in the same cycle (the
// four doubleword banks are read together), so the refill is requested at
// once. The queue holds WBS lines until memory has confirmed them; they are
// sent one after the other without waiting for that. A miss to a line in the
// queue waits until its write is confirmed. Stores never write a line that is
// still being refilled.
//
// Arrays: per way, 4 banks of doublewords with byte write enables, one read
// and one write port each. Load lookups own the read port; refill beats own
// the write port of their bank, and a store to that bank waits a cycle.
//
// Atomics: naturally aligned, in cacheable memory only (the core traps
// otherwise). LR sets a word-granular reservation; SC succeeds (0) only with
// a valid reservation for its address and always clears it. Plain stores do
// not affect the reservation.

module rv64_dcache #(
  parameter int SETS  = 128,                     // 128 sets x 4 ways x 32 B = 16 KiB
  parameter int WAYS  = 4,                       // 2 or 4
  parameter int MSHRS = 2,                       // 2..8
  parameter int WBS   = 4,                       // write-back queue (power of two, >= 2)
  parameter bit PF_FILL = 1'b0,                  // look up later stores while a refill of another line comes in, too
  parameter int MW    = $clog2(MSHRS)            // (derived)
)(
  input  logic          clk,
  input  logic          rst_n,

  // Load lookup (cacheable addresses only)
  input  logic          ld_req,
  /* verilator lint_off UNUSEDSIGNAL */          // byte offset
  input  logic [31:0]   ld_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic          ld_miss_ok,              // may start / join a miss
  input  logic [2:0]    ld_f3,                   // for ld_val only
  input  logic          ld_box,
  output logic          ld_hit,
  output logic [63:0]   ld_data,                 // the doubleword
  output logic [63:0]   ld_val,                  // the load's result: aligned and extended (rv64_ldfmt), ORed with
  input  logic [63:0]   ld_fw,                   // ... what the user has for it, in the same form (0 elsewhere)
  input  logic [7:0]    ld_fwm,                  // ... and which bytes
  output logic          ld_wait,
  output logic [MW-1:0] ld_mshr,

  // Committed store (cacheable addresses only)
  input  logic          st_req,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0]   st_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0]   st_data,                 // in byte lanes
  input  logic [7:0]    st_be,
  input  logic          st_full, st_soon,
  output logic          st_ack,
  input  logic          pf_req,                  // a later store ...
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0]   pf_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic          pf_done,                 // ... whose line is here or on its way
  input  logic          hp_req,                  // a line that may be wanted soon (rv64_dpf)
  input  logic [26:0]   hp_line,
  output logic          hp_done,                 // it has had its chance

  // Refill beats
  output logic          fill_valid,
  output logic [MW-1:0] fill_mshr,
  output logic [1:0]    fill_beat,
  output logic [63:0]   fill_data,

  // Special operations (level request, held until sp_done)
  input  logic          sp_req,
  input  logic          sp_flush,                // write back all dirty lines
  input  logic [1:0]    sp_cbo,                  // CBO: {write back, invalidate} (0: none)
  input  logic          sp_amo,                  // LR / SC / AMO (else uncached)
  input  logic          sp_we,
  input  logic [31:0]   sp_addr,
  input  logic [63:0]   sp_wdata,
  input  logic [7:0]    sp_be,
  input  logic [4:0]    sp_amo_op,               // inst[31:27]
  input  logic          sp_amo_d,                // .D (else .W)
  input  logic          sp_soon,                 // an atomic, sp_req probably comes in the next cycle: may start already
  output logic          sp_done,                 // one-cycle pulse, results valid
  output logic [63:0]   sp_rdata,
  output logic          sp_wrote,                // the atomic wrote memory ...
  output logic [63:0]   sp_new,                  // ... this doubleword

  output logic          miss_event,              // a refill starts

  // BIU: line reads (one per MSHR), write-back / uncached write, uncached read
  output logic [MSHRS-1:0]       rd_req,
  output logic [MSHRS-1:0][31:0] rd_addr,
  input  logic [MSHRS-1:0]       rd_sent,        // address accepted
  input  logic                   rd_valid,       // a beat for MSHR rd_id
  input  logic [MW-1:0]          rd_id,
  input  logic [1:0]             rd_beat,
  input  logic [63:0]            rd_data,        // (also the uncached read data)
  output logic                   ur_req,
  input  logic                   ur_valid,
  output logic                   wr_req,
  output logic                   wr_burst,
  output logic [31:0]            wr_addr,
  output logic [7:0]             wr_strb,
  input  logic [1:0]             wr_beat,
  output logic [63:0]            wr_data,
  input  logic                   wr_sent,        // address and data are out: the next one
  input  logic                   wr_ack          // confirmed (in order)
);

  localparam int IW = $clog2(SETS);
  localparam int TW = 32 - 5 - IW;

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] nw,
                                        input logic [7:0] m);
    for (int b = 0; b < 8; b++) merge[8*b +: 8] = m[b] ? nw[8*b +: 8] : old[8*b +: 8];
  endfunction

  function automatic logic [WAYS-1:0] lowest(input logic [WAYS-1:0] x);
    lowest = x & (~x + 1'b1);
  endfunction

  // ---------------------------------------------------------------- state
  // (Everything about ways is one-hot. Tags, valid and dirty bits: g_way below)
  // MSHRs
  logic [MSHRS-1:0]       m_v, m_sent;
  logic [MSHRS-1:0][WAYS-1:0] m_way;
  logic [MSHRS-1:0][26:0] m_line;                 // address [31:5]
  logic [4*MSHRS-1:0]     m_got;                  // {mshr, doubleword}: already written
  logic [MSHRS-1:0][IW-1:0] m_set;                // (Icarus: no variable index + part-select)
  for (genvar g = 0; g < MSHRS; g++) begin : g_set
    assign m_set[g] = m_line[g][IW-1:0];
  end

  // Write-back queue. Between wb_head and wb_snd: sent, not confirmed yet
  localparam int WW = $clog2(WBS);
  logic [WBS-1:0]         wb_v;
  logic [WBS-1:0][26:0]   wb_line;
  logic [WW-1:0]          wb_head, wb_snd, wb_tail;
  logic [WW:0]            wb_todo;                // lines not sent yet
  logic                   wb_full, wb_push, cbo_wb;
  logic [26:0]            wb_new;
  logic                   unc_sent;               // the uncached write is on its way
  assign wb_full = wb_v[wb_tail];

  // Special-operation sequencer
  // (bit 3: not idle. Port 1's address hangs on it)
  typedef enum logic [3:0] {S_IDLE = 4'd0, S_FLUSH = 4'd9, S_DRAIN, S_UNC, S_LOOK, S_AMO, S_CBO, S_DONE} state_t;
  (* fsm_encoding = "none" *) state_t state;
  logic [WAYS-1:0] amo_way;
  logic [63:0]     amo_dw;
  logic [IW-1:0]   f_set;                         // flush scan

  // ============================================================== lookups
  // Port 0: loads. Port 1: stores, atomics and the flush scan.
  logic [IW-1:0] p0_idx, p1_idx;
  logic [26:0]   p0_line, p1_line;
  logic          p1_req, p1_wbh;                  // (wbh: in the write-back queue)
  assign p0_line = ld_addr[31:5];
  logic          pf_turn;                         // port 1 looks up `pf`, not the store
  logic          pf_hw;                           // ... no, `hp`
  logic [26:0]   alt_line;                        // the line of either, chosen the cycle before
  logic          idle;
  assign idle    = !state[3];
  assign p1_line = !idle ? sp_addr[31:5] : pf_turn ? alt_line : st_addr[31:5];
  assign p0_idx  = p0_line[IW-1:0];
  assign p1_idx  = (state == S_FLUSH) ? f_set : p1_line[IW-1:0];
  assign p1_req  = ((pf_turn || st_req) && idle) || (state == S_LOOK && sp_req);

  // Per way: tag, valid and dirty bit at each port's set
  logic [WAYS-1:0][TW-1:0] p0_t, p1_t;
  logic [WAYS-1:0]         p0_v, p1_v, p0_d, p1_d, p0_h, p1_h;   // (dirty: and valid)

  // Set by what follows
  logic            go, go0, go_new;                 // go_new: a new line without a refill
  logic            amo_write, fl_wb, fill_last;
  logic [WAYS-1:0] go_way, fl_way, f_way;
  logic [26:0]     go_line;
  logic [IW-1:0]   go_idx;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [26:0]     f_line;                        // (set index used)
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic [TW-1:0]   tag [SETS];
    logic [SETS-1:0] valid, dirty;
    initial for (int i = 0; i < SETS; i++) tag[i] = '0;
    assign p0_t[w] = tag[p0_idx];
    assign p1_t[w] = tag[p1_idx];
    assign p0_v[w] = valid[p0_idx];
    assign p1_v[w] = valid[p1_idx];
    assign p0_d[w] = valid[p0_idx] && dirty[p0_idx];
    assign p1_d[w] = valid[p1_idx] && dirty[p1_idx];
    assign p0_h[w] = valid[p0_idx] && (tag[p0_idx] == p0_line[26:IW]);
    assign p1_h[w] = valid[p1_idx] && (tag[p1_idx] == p1_line[26:IW]);

    always_ff @(posedge clk) begin                 // LUT-RAM, no reset
      if (go && go_way[w]) tag[go_idx] <= go_line[26:IW];
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        valid <= '0;
        dirty <= '0;
      end else begin
        if (st_ack && p1_h[w])       dirty[p1_idx] <= 1'b1;
        if (amo_write && amo_way[w]) dirty[p1_idx] <= 1'b1;
        if (fl_wb && fl_way[w])      dirty[f_set]  <= 1'b0;
        if (state == S_CBO && p1_h[w]) begin
          dirty[p1_idx] <= 1'b0;
          if (sp_cbo[0]) valid[p1_idx] <= 1'b0;
        end
        if (fill_last && f_way[w])   valid[f_line[IW-1:0]] <= 1'b1;
        if (go && go_way[w]) begin
          valid[go_idx] <= go_new;
          dirty[go_idx] <= 1'b0;
        end
      end
    end
  end

  // MSHRs: match, free one, ways already promised to a refill
  logic            p0_mm, p1_mm, free_v, p1_fill;  // p1_fill: a beat of p1_line comes in
  logic [MW-1:0]   p0_mid, free_id;
  logic [WAYS-1:0] p0_pw, p1_pw, p0_mway;          // p0_mway: of the line being refilled
  always_comb begin
    p0_mm = 1'b0;  p1_mm = 1'b0;  p0_mid = '0;  p1_fill = 1'b0;
    p0_pw = '0;    p1_pw = '0;    p0_mway = '0;
    p1_wbh = 1'b0;
    for (int i = 0; i < WBS; i++) begin
      if (wb_v[i] && wb_line[i] == p1_line) p1_wbh = 1'b1;
    end
    free_v = 1'b0; free_id = '0;
    for (int i = 0; i < MSHRS; i++) begin
      if (m_v[i]) begin
        if (m_line[i] == p0_line) begin p0_mm = 1'b1; p0_mid = MW'(i); p0_mway = m_way[i]; end
        if (m_line[i] == p1_line) begin p1_mm = 1'b1; p1_fill = fill_valid && (fill_mshr == MW'(i)); end
        if (m_set[i] == p0_idx) p0_pw = p0_pw | m_way[i];
        if (m_set[i] == p1_idx) p1_pw = p1_pw | m_way[i];
      end
    end
    for (int i = MSHRS - 1; i >= 0; i--)
      if (!m_v[i]) begin free_v = 1'b1; free_id = MW'(i); end
  end

  // Victims: an empty way, else the (pseudo) least recently used one. If that
  // way is being refilled the miss waits, rather than evict a line used later.
  logic [WAYS-1:0] p0_e, p1_e, p0_lru, p1_lru, p0_vw, p1_vw, ld_way;
  logic            p0_vd, p1_vd, p0_ok, p1_ok, p1_new;
  assign p0_e  = ~p0_v & ~p0_pw;                    // empty (and not promised)
  assign p1_e  = ~p1_v & ~p1_pw;
  assign p0_vw = (p0_e != '0) ? lowest(p0_e) : p0_lru;
  assign p1_vw = (p1_e != '0) ? lowest(p1_e) : p1_lru;
  assign p0_vd = (p0_vw & p0_d) != '0;
  assign p1_vd = (p1_vw & p1_d) != '0;
  // A miss can start: free MSHR and way, room for a dirty victim. And for a store's: the line itself is not still
  // on its way to memory. (A load's starts all the same, but isn't sent before: `m_wb`)
  assign p0_ok = free_v && !p0_mm && (p0_vw & p0_pw) == '0 && (!p0_vd || !wb_full);
  assign p1_ok = (free_v || p1_new) && !p1_mm && (p1_vw & p1_pw) == '0 && (!p1_vd || !wb_full) &&
                 !p1_wbh && !(st_soon && idle && !pf_turn);
  assign p1_new = st_full && idle && !pf_turn;

  // Used: by a load (also one of a line on its way), by a store or atomic, and
  // a new line as its refill starts
  logic look_hit;
  assign look_hit = (state == S_LOOK) && sp_req && p1_h != '0;
  rv64_plru #(.SETS(SETS), .WAYS(WAYS), .R(2), .T(3)) u_lru (
    .clk (clk), .rst_n (rst_n),
    .r_idx ({p1_idx, p0_idx}), .r_way ({p1_lru, p0_lru}),
    .t_en  ({go, st_ack || look_hit, ld_req && ld_way != '0}),
    .t_idx ({go_idx, p1_idx, p0_idx}), .t_way ({go_way, p1_h, ld_way})
  );

  // Starting a miss: loads first. A store miss with a dirty victim needs the
  // data read port, which a load may be using.
  logic go1, go_dirty;
  assign go0 = ld_req && ld_miss_ok && p0_h == '0 && p0_ok;
  assign go1 = p1_req && p1_h == '0 && p1_ok && !go0 && (!p1_vd || !ld_req);
  assign go       = go0 || go1;
  assign go_new   = p1_new && !go0;
  assign go_way   = go0 ? p0_vw : p1_vw;
  assign go_dirty = go0 ? p0_vd : p1_vd;
  assign go_line  = go0 ? p0_line : p1_line;
  assign go_idx   = go_line[IW-1:0];
  assign miss_event = go && !go_new && (go0 || !pf_hw);        // (not those that rv64_dpf asked for)

  // ========================================================== data arrays
  logic [IW-1:0]    r_idx;
  logic [WAYS-1:0][3:0][63:0] rl;                 // whole line, per way
  assign r_idx = ld_req ? p0_idx : p1_idx;

  // Write port per bank: a refill beat, else a store or atomic
  logic             w_st;
  logic [WAYS-1:0]  w_way;
  logic [IW-1:0]    w_idx;
  logic [1:0]       w_off;
  logic [7:0]       w_be;
  logic [63:0]      w_data, amo_new;
  assign f_way  = m_way[fill_mshr];
  always_comb begin                                // (an index into 27-bit elements would be a multiplication)
    f_line = '0;
    for (int i = 0; i < MSHRS; i++) if (fill_mshr == MW'(i)) f_line = m_line[i];
  end

  for (genvar g = 0; g < 4; g++) begin : g_bank
    logic          fill_me, st_me;
    logic [IW-1:0] wi;
    logic [63:0]   wd;
    assign fill_me = fill_valid && (fill_beat == 2'(g));
    assign st_me   = w_st && (w_off == 2'(g));
    assign wi      = fill_me ? f_line[IW-1:0] : w_idx;
    assign wd      = fill_me ? fill_data : w_data;
    for (genvar w = 0; w < WAYS; w++) begin : g_w
      logic [63:0] dat [SETS];
      logic [7:0]  we;
      initial for (int i = 0; i < SETS; i++) dat[i] = '0;
      assign we = fill_me ? {8{f_way[w]}} : (w_be & {8{st_me && w_way[w]}});
      always_ff @(posedge clk) begin
        for (int b = 0; b < 8; b++) if (we[b]) dat[wi][8*b +: 8] <= wd[8*b +: 8];
      end
      assign rl[w][g] = dat[r_idx];
    end
  end

  // One line for the write-back queue: the victim's, or the flush scan's
  logic [WAYS-1:0]  v_way;
  logic [3:0][63:0] v_data;
  logic [TW-1:0]    p0_vt, p1_vt;
  assign v_way = (state == S_FLUSH) ? fl_way : (state == S_CBO) ? p1_h : go_way;
  always_comb begin
    v_data = '0;  p0_vt = '0;  p1_vt = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (v_way[w]) v_data = v_data | rl[w];
      if (p0_vw[w]) p0_vt  = p0_vt | p0_t[w];
      if ((state == S_FLUSH) ? fl_way[w] : p1_vw[w]) p1_vt = p1_vt | p1_t[w];
    end
  end

  // ================================================================ loads
  // A doubleword of a line being refilled can be used once it has arrived
  // (from the array), or in the very cycle it arrives (from the bus)
  logic [1:0] ld_off;
  logic       ld_early, ld_byp;
  logic [WAYS-1:0][63:0] rw;                       // the wanted doubleword, per way
  logic [63:0] rd_way;                             // ... of the way that has it
  for (genvar w = 0; w < WAYS; w++) begin : g_rw
    assign rw[w] = rl[w][ld_req ? ld_off : sp_addr[4:3]];
  end
  assign ld_off   = ld_addr[4:3];
  assign ld_early = p0_mm && m_got[{p0_mid, ld_off}];
  assign ld_byp   = p0_mm && fill_valid && (fill_mshr == p0_mid) && (fill_beat == ld_off);
  assign ld_way   = p0_h | p0_mway;                // (a line on its way is not valid)
  assign ld_hit   = ld_req && (p0_h != '0 || ld_early || ld_byp);
  always_comb begin
    rd_way = 64'b0;
    for (int w = 0; w < WAYS; w++)
      if (ld_req ? ld_way[w] : p1_h[w]) rd_way = rd_way | rw[w];
  end
  assign ld_data  = ld_byp ? fill_data : rd_way;
  // The result: each way's aligned before the way is known
  logic [WAYS-1:0][63:0] fw;
  logic [63:0]           f_byp;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [WAYS:0][7:0]    f_m;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar w = 0; w < WAYS; w++) begin : g_fmt
    logic [63:0] dw;
    assign dw = rl[w][ld_off];
    rv64_ldfmt u_fmt (.funct3 (ld_f3), .lo (ld_addr[2:0]), .box (ld_box), .data (dw), .mask (8'hFF),
                      .fdata (fw[w]), .fmask (f_m[w]));
  end
  rv64_ldfmt u_fmt_byp (.funct3 (ld_f3), .lo (ld_addr[2:0]), .box (ld_box), .data (fill_data), .mask (8'hFF),
                        .fdata (f_byp), .fmask (f_m[WAYS]));
  // (one-hot over all sources, byte by byte, 0 without a load: so the choice is made in one go)
  always_comb begin
    ld_val = ld_fw;
    for (int b = 0; b < 8; b++) begin
      for (int w = 0; w < WAYS; w++)
        if (ld_req && ld_way[w] && !ld_byp && !ld_fwm[b]) ld_val[8*b +: 8] = ld_val[8*b +: 8] | fw[w][8*b +: 8];
      if (ld_req && ld_byp && !ld_fwm[b])                 ld_val[8*b +: 8] = ld_val[8*b +: 8] | f_byp[8*b +: 8];
    end
  end
  assign ld_wait  = ld_req && ld_miss_ok && !ld_hit && (p0_mm || go0);
  assign ld_mshr  = p0_mm ? p0_mid : free_id;

  // =============================================================== stores
  logic st_hit, st_clash;
  assign st_hit   = st_req && !pf_turn && idle && p1_h != '0;
  // the bank is taking a refill beat, or a load that misses would evict this line
  // (whether its refill starts now isn't waited for: that is known late)
  assign st_clash = (fill_valid && fill_beat == st_addr[4:3]) ||
                    (ld_req && p0_h == '0 && !p0_mm && p0_idx == p1_idx && (p0_vw & p1_h) != '0);
  assign st_ack   = st_hit && !st_clash;
  assign hp_done  = pf_hw;
  assign pf_done  = pf_turn && !pf_hw && idle && (p1_h != '0 || p1_mm || go1);

  // An atomic of a line that is there needn't wait for refills, only for the bank if a beat takes it
  logic amo_clash;
  assign amo_clash = fill_valid && fill_beat == sp_addr[4:3];
  assign w_st   = st_ack || amo_write;
  assign w_way  = amo_write ? amo_way : p1_h;
  assign w_idx  = p1_idx;
  assign w_off  = amo_write ? sp_addr[4:3] : st_addr[4:3];
  assign w_be   = amo_write ? 8'hFF        : st_be;
  assign w_data = amo_write ? amo_new      : st_data;

  // ============================================================== atomics
  localparam logic [4:0] AMO_ADD = 5'b00000,                      AMO_LR  = 5'b00010,
                         AMO_SC  = 5'b00011, AMO_XOR  = 5'b00100, AMO_OR  = 5'b01000,
                         AMO_AND = 5'b01100, AMO_MIN  = 5'b10000, AMO_MAX = 5'b10100,
                         AMO_MINU = 5'b11000, AMO_MAXU = 5'b11100;

  // .W operates on the addressed word (its lane in the doubleword; the store
  // data is already replicated into both lanes), .D on the whole doubleword.
  // The old value goes back whole; the core's load alignment picks the word.
  logic        resv_valid, sc_ok, amo_lt, amo_ltu;
  logic [31:2] resv_addr;
  logic [63:0] op_a, op_b, amo_res, amo_old;
  logic [31:0] w_old;
  assign w_old   = sp_addr[2] ? amo_dw[63:32] : amo_dw[31:0];
  assign amo_old = sp_amo_d ? amo_dw : {{32{w_old[31]}}, w_old};
  assign op_a    = amo_old;
  assign op_b    = sp_amo_d ? sp_wdata : {{32{sp_wdata[31]}}, sp_wdata[31:0]};
  assign amo_lt  = $signed(op_a) < $signed(op_b);
  assign amo_ltu = sp_amo_d ? (op_a < op_b) : (op_a[31:0] < op_b[31:0]);
  assign sc_ok   = resv_valid && (resv_addr == sp_addr[31:2]);

  always_comb begin
    case (sp_amo_op)
      AMO_ADD:  amo_res = op_a + op_b;
      AMO_XOR:  amo_res = op_a ^ op_b;
      AMO_OR:   amo_res = op_a | op_b;
      AMO_AND:  amo_res = op_a & op_b;
      AMO_MIN:  amo_res = amo_lt  ? op_a : op_b;
      AMO_MAX:  amo_res = amo_lt  ? op_b : op_a;
      AMO_MINU: amo_res = amo_ltu ? op_a : op_b;
      AMO_MAXU: amo_res = amo_ltu ? op_b : op_a;
      default:  amo_res = op_b;                     // SWAP (00001), SC
    endcase
    amo_new = merge(amo_dw, sp_amo_d ? amo_res : {2{amo_res[31:0]}}, sp_be);
  end
  assign amo_write = (state == S_AMO) && (sp_amo_op != AMO_LR) &&
                     ((sp_amo_op != AMO_SC) || sc_ok);

  // ================================================================== bus
  assign fill_valid = rd_valid;
  assign fill_mshr  = rd_id;
  assign fill_beat  = rd_beat;
  assign fill_data  = rd_data;
  assign fill_last  = fill_valid && (fill_beat == 2'd3);      // beats come in order

  // The line may still be on its way to memory: its read has to wait until that write is confirmed
  logic [MSHRS-1:0] m_wb;
  always_comb begin
    m_wb = '0;
    for (int i = 0; i < MSHRS; i++) for (int j = 0; j < WBS; j++) if (wb_v[j] && wb_line[j] == m_line[i]) m_wb[i] = 1'b1;
  end
  assign rd_req = m_v & ~m_sent & ~m_wb;
  for (genvar g = 0; g < MSHRS; g++) begin : g_rd
    assign rd_addr[g] = {m_line[g], 5'b0};
  end
  assign ur_req   = (state == S_UNC) && !sp_we;
  assign wr_burst = (wb_todo != '0);
  assign wr_req   = wr_burst || (state == S_UNC && sp_we && !unc_sent);
  assign wr_strb  = sp_be;
  // (a CBO: its line's address is its own)
  assign cbo_wb   = (state == S_CBO) && sp_cbo[1] && (p1_h & p1_d) != '0;
  assign wb_push  = (go && go_dirty) || fl_wb || cbo_wb;
  assign wb_new   = (state == S_CBO)   ? p1_line :
                    (state == S_FLUSH) ? {p1_vt, f_set} : {go0 ? p0_vt : p1_vt, go_idx};
  logic [26:0]      snd_line;
  logic [3:0][63:0] snd_data;
  always_comb begin                                // (loop: 27-bit elements)
    snd_line = '0;
    for (int i = 0; i < WBS; i++) if (wb_snd == WW'(i)) snd_line = wb_line[i];
  end
  for (genvar g = 0; g < 4; g++) begin : g_wb
    logic [63:0] dat [WBS];                        // LUT-RAM, no reset
    always_ff @(posedge clk) if (wb_push) dat[wb_tail] <= v_data[g];
    assign snd_data[g] = dat[wb_snd];
  end
  assign wr_addr  = wr_burst ? {snd_line, 5'b0} : sp_addr;
  assign wr_data  = wr_burst ? snd_data[wr_beat] : sp_wdata;

  // Flush scan: the first dirty line of the set
  assign fl_way = lowest(p1_d);
  assign fl_wb  = (state == S_FLUSH) && p1_d != '0 && !wb_full;
  assign sp_done = (state == S_DONE);

  // A line for rv64_dpf gets port 1 for a cycle when no store wants it (or after 7 cycles), and only while
  // two MSHRs are free: loads and stores that miss come first. One try, then it is forgotten
  logic       hp_go;
  logic [2:0] hp_late;
  logic       two_free;
  always_comb begin
    two_free = 1'b0;
    for (int i = 0; i < MSHRS; i++) for (int j = 0; j < i; j++) if (!m_v[i] && !m_v[j]) two_free = 1'b1;
  end
  assign hp_go = hp_req && !pf_hw && !sp_req && idle && !pf_turn && two_free && (!st_req || hp_late == 3'd7) && !(st_req && pf_req && p1_mm);

  // ================================================================= state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state      <= S_IDLE;
      m_v        <= '0;
      m_sent     <= '0;
      m_way      <= '0;
      m_line     <= '0;
      m_got      <= '0;
      wb_v       <= '0;
      wb_line    <= '0;
      wb_head    <= '0;
      wb_snd     <= '0;
      wb_tail    <= '0;
      wb_todo    <= '0;
      unc_sent   <= 1'b0;
      pf_turn    <= 1'b0;
      pf_hw      <= 1'b0;
      alt_line   <= '0;
      hp_late    <= '0;
      f_set      <= '0;
      amo_way    <= '0;
      amo_dw     <= 64'b0;
      resv_valid <= 1'b0;
      resv_addr  <= '0;
      sp_rdata   <= 64'b0;
      sp_wrote   <= 1'b0;
      sp_new     <= 64'b0;
    end else begin
      // The store's line is on its way, no beat of it yet (without PF_FILL: of no line): time for a later store
      pf_turn <= (idle && !pf_turn && st_req && p1_mm && !(PF_FILL ? p1_fill : fill_valid) && pf_req) || hp_go;
      pf_hw   <= hp_go;
      alt_line <= hp_go ? hp_line : pf_addr[31:5];     // (pf_req and pf_addr stay as they are for the next cycle)
      hp_late <= (!hp_req || pf_hw) ? 3'd0 : (hp_late == 3'd7) ? 3'd7 : hp_late + 3'd1;

      // ---- write-back queue
      if (wb_push) begin
        for (int i = 0; i < WBS; i++) if (wb_tail == WW'(i)) wb_line[i] <= wb_new;
        wb_v[wb_tail] <= 1'b1;
        wb_tail       <= wb_tail + 1'b1;
      end
      if (wr_burst && wr_sent) wb_snd <= wb_snd + 1'b1;
      if (wb_v[wb_head] && wr_ack) begin
        wb_v[wb_head] <= 1'b0;
        wb_head       <= wb_head + 1'b1;
      end
      wb_todo <= wb_todo + (WW+1)'(wb_push) - (WW+1)'(wr_burst && wr_sent);

      // ---- refills
      m_sent <= m_sent | (rd_sent & m_v);
      if (fill_valid) begin
        m_got[{fill_mshr, fill_beat}] <= 1'b1;
        if (fill_last) m_v[fill_mshr] <= 1'b0;
      end

      // ---- a new miss
      if (go && !go_new) begin
        m_v[free_id]    <= 1'b1;
        m_sent[free_id] <= 1'b0;
        m_got[{free_id, 2'b00} +: 4] <= 4'b0;
        m_way[free_id]  <= go_way;
        for (int i = 0; i < MSHRS; i++) if (free_id == MW'(i)) m_line[i] <= go_line;
      end

      // ---- special operations
      case (state)
        // (a CBO needn't wait until earlier write-backs are confirmed: device
        // accesses do, and so does a miss to one of those lines)
        S_IDLE: if (sp_soon) begin
          sp_wrote <= 1'b0;
          state    <= S_LOOK;
        end else if (sp_req && m_v == '0 && (wb_v == '0 || (sp_cbo != '0 && !wb_full)) && !go) begin
          sp_wrote <= 1'b0;
          unc_sent <= 1'b0;
          f_set    <= '0;
          state    <= sp_flush ? S_FLUSH : sp_cbo != '0 ? S_CBO : sp_amo ? S_LOOK : S_UNC;
        end

        S_FLUSH: if (p1_d == '0) begin              // one set per cycle
          f_set <= f_set + 1'b1;
          if (f_set == '1) state <= S_DRAIN;
        end

        S_DRAIN: if (wb_v == '0) state <= S_DONE;

        S_CBO: state <= S_DONE;

        S_UNC: begin
          if (ur_valid) sp_rdata <= rd_data;
          if (wr_sent)  unc_sent <= 1'b1;
          if (ur_valid || (sp_we && wr_ack)) state <= S_DONE;
        end

        S_LOOK: if (!sp_req) begin                  // announced, but it didn't come
          if (!sp_soon) state <= S_IDLE;
        end else if (look_hit) begin                 // (a miss refills first, via port 1)
          amo_way <= p1_h;
          amo_dw  <= rd_way;
          state   <= S_AMO;
        end

        S_AMO: begin
          // SC result: the load alignment reads the addressed lane
          if (sp_amo_op == AMO_SC) sp_rdata <= sp_amo_d ? {63'b0, !sc_ok}
                                                        : {31'b0, !sc_ok, 31'b0, !sc_ok};
          else                     sp_rdata <= amo_dw;
          sp_wrote <= amo_write;
          sp_new   <= amo_new;
          if (sp_amo_op == AMO_LR) begin
            resv_valid <= 1'b1;
            resv_addr  <= sp_addr[31:2];
          end else if (sp_amo_op == AMO_SC && !amo_clash) begin
            resv_valid <= 1'b0;
          end
          if (!amo_clash) state <= S_DONE;          // (else the same again)
        end

        S_DONE: state <= S_IDLE;

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
