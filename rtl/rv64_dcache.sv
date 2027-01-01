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
//
// Two cores (COH = 1, docs/two-cores.md section 6; with 0 all of this is gone): rv64_hub keeps the D$s coherent.
//   A line is shared or exclusive (`excl`; dirty only if exclusive). Stores and atomics need it exclusive: a shared line is a miss
//   into the way that it is in. Each miss tells the hub what for (`rd_kind`: 0 share, 1 write, 2 own: without data, for four stores that
//   write the whole line) and its way, and is sent only when the address of its victim's write-back has been accepted (`wr_aw`).
//   Probes (`pb_*`): one at a time. Every other cycle it gets port 1, and does its work in one without a load lookup; after 7 that
//   had one, the load has to look up again. Then it is answered, once no write-back of its line is left unconfirmed.
//   A probe waits only, and the line isn't replaced only, while
//    - the store at the head of the queue, an atomic or a CBO has just got the line and not used it yet (`keep`, 16 cycles at most).
//      Never for a line fetched for a store behind (`pf`): two cores would block each other for ever
//    - not all of a line that is being written whole has been written (`own`). No atomic starts meanwhile, for the same reason
//    - LR has read the line, for 127 cycles or until SC. An LR that finds a probe waiting lets it go first
//   Four stores that write a whole line need it exclusive, but not its data (`OWN`). It is asked for while the line before is
//   still written (`pf_full`), and then only noted (`ah`): the line isn't in the cache before its first store is at the head (`ah_take`).
//   Until then whoever wants it gets it at once: a probe, or a miss that takes its way. Its data is in the L2, so nothing is lost.
//   `lost`: a line has left the cache (for the load queue), a cycle later.

module rv64_dcache #(
  parameter int SETS  = 128,                     // 128 sets x 4 ways x 32 B = 16 KiB
  parameter int WAYS  = 4,                       // 2 or 4
  parameter int MSHRS = 2,                       // 2..8
  parameter int WBS   = 4,                       // write-back queue (power of two, >= 2)
  parameter int COH   = 0,                       // 1: coherent with another D$, through rv64_hub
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
  input  logic                   wr_ack,         // confirmed (in order)

  // Another core (COH = 1; else tie the inputs to 0)
  output logic [MSHRS-1:0][1:0]      rd_kind,    // of each line read, and its way
  output logic [MSHRS-1:0][WAYS-1:0] rd_ways,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic                   rd_excl,        // with the last beat: the line is exclusive
  input  logic                   own_valid,      // the line of MSHR own_id is ours, without data
  input  logic [MW-1:0]          own_id,
  input  logic                   pf_full,        // pf_addr: the first of four committed stores that write the whole line
  input  logic                   wr_aw,          // the address of the next write-back (in order) was accepted
  input  logic                   pb_valid,       // probe: take the line away, or share it
  input  logic [26:0]            pb_line,
  input  logic                   pb_take,
  input  logic [3:0]             pb_id,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic                   pb_ready,
  output logic                   an_valid,       // its answer; a shared copy stays
  output logic [3:0]             an_id,
  output logic                   an_kept,
  output logic                   lost_valid,
  output logic [26:0]            lost_line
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
  typedef enum logic [3:0] {S_IDLE = 4'd0, S_GET = 4'd8, S_FLUSH = 4'd9, S_DRAIN, S_UNC, S_LOOK, S_AMO, S_CBO, S_DONE} state_t;
  (* fsm_encoding = "none" *) state_t state;
  logic [WAYS-1:0] amo_way;
  logic [63:0]     amo_dw;
  logic [IW-1:0]   f_set;                         // flush scan

  // ---------------------------------------------------- with another core
  // (Driven in g_coh, at the end)
  logic            pb_turn;                       // port 1 belongs to the probe in this cycle
  logic            pb_go;                         // ... in the next one
  logic            pb_act, pb_push;               // the probe does its work now; it writes the line back
  logic            ldq;                           // ld_req, unless the probe needs the cycle
  logic [26:0]     pr_line;                       // the probe's line
  logic            pr_take;
  logic [WAYS-1:0] p0_prot, p1_prot;              // ways that must not be replaced now
  logic            lr_wait;                       // LR lets a probe go first
  logic            own_busy;                      // a line is being written whole, or will be
  logic [MSHRS-1:0] m_hold;                       // not to be sent yet: the victim's write address
  logic            go_v;                          // the line that is replaced now is valid
  logic [WAYS-1:0] p1_x, p1_hw;                   // exclusive; the line is there, exclusive if that is needed
  logic            p1_wx;                         // ... it is needed
  logic            cbo_go;                        // the CBO does its work
  /* verilator lint_off UNUSEDSIGNAL */
  logic            pf_own;                        // pf_turn is for a line that is written whole
  /* verilator lint_on UNUSEDSIGNAL */
  logic            ah_take;                       // the line that was asked for ahead belongs to the store at the head now
  logic            pr_full;                       // the probe has found the write-back queue full: nobody else gets the next place
  logic            pf_more;                       // time to ask for the next one
  logic            pf_hold;                       // ... but there is one already, or under way
  logic [WAYS-1:0] ah_way, p0_ah, p1_ah;          // its way; that way, if it is in the set that port 0, 1 looks at
  logic [IW-1:0]   ah_idx;
  logic            own_now;                       // the line granted now is for the store at the head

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
  assign p1_line = pb_turn ? pr_line : !idle ? sp_addr[31:5] : pf_turn ? alt_line : st_addr[31:5];
  assign p0_idx  = p0_line[IW-1:0];
  assign p1_idx  = (state == S_FLUSH) ? f_set : p1_line[IW-1:0];
  assign p1_req  = (((pf_turn || st_req) && idle) || (state == S_LOOK && sp_req) || (COH != 0 && state == S_GET)) && !pb_turn;

  // Per way: tag, valid and dirty bit at each port's set
  logic [WAYS-1:0][TW-1:0] p0_t, p1_t;
  logic [WAYS-1:0]         p0_v, p1_v, p0_d, p1_d, p0_h, p1_h;   // (dirty: and valid)

  // Set by what follows
  logic            go, go0, go_new;                 // go_new: a new line without a refill
  logic            amo_write, fl_wb, fill_last;
  logic [WAYS-1:0] go_way, fl_way, f_way, own_way;
  logic [IW-1:0]   own_idx;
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
        if (cbo_go && p1_h[w]) begin
          dirty[p1_idx] <= 1'b0;
          if (sp_cbo[0]) valid[p1_idx] <= 1'b0;
        end
        if (fill_last && f_way[w])   valid[f_line[IW-1:0]] <= 1'b1;
        if (go && go_way[w]) begin
          valid[go_idx] <= go_new;
          dirty[go_idx] <= 1'b0;
        end
        if (COH != 0) begin
          if (own_now && own_way[w])   valid[own_idx] <= 1'b1;
          if (ah_take && ah_way[w])    valid[ah_idx] <= 1'b1;
          if (pb_act && p1_h[w]) begin
            dirty[p1_idx] <= 1'b0;
            if (pr_take) valid[p1_idx] <= 1'b0;
          end
        end
      end
    end
    if (COH != 0) begin : g_excl
      logic [SETS-1:0] excl;
      assign p1_x[w] = excl[p1_idx];
      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) excl <= '0;
        else begin
          if (fill_last && f_way[w])   excl[f_line[IW-1:0]] <= rd_excl;
          if (own_now && own_way[w])   excl[own_idx] <= 1'b1;
          if (ah_take && ah_way[w])    excl[ah_idx] <= 1'b1;
          if (pb_act && p1_h[w])       excl[p1_idx] <= 1'b0;
        end
      end
    end else begin : g_no_excl
      assign p1_x[w] = 1'b1;
    end
  end
  assign p1_hw = (COH != 0 && p1_wx) ? p1_h & p1_x : p1_h;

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
  assign p0_e  = ~p0_v & ~p0_pw & ~p0_ah;                    // empty (and not promised)
  assign p1_e  = ~p1_v & ~p1_pw & ~p1_ah;
  assign p0_vw = (p0_e != '0) ? lowest(p0_e) : p0_lru;
  assign p1_vw = (COH != 0 && p1_h != '0) ? p1_h : (p1_e != '0) ? lowest(p1_e) : p1_lru;
  assign p0_vd = (p0_vw & p0_d) != '0;
  assign p1_vd = (p1_vw & p1_d) != '0;
  // A miss can start: free MSHR and way, room for a dirty victim. And for a store's: the line itself is not still
  // on its way to memory. (A load's starts all the same, but isn't sent before: `m_wb`)
  assign p0_ok = free_v && !p0_mm && (p0_vw & p0_prot) == '0 && (p0_vw & p0_pw) == '0 && (!p0_vd || !(wb_full || pr_full));
  assign p1_ok = (free_v || (p1_new && COH == 0)) && !p1_mm && (p1_vw & p1_prot) == '0 && (p1_vw & p1_pw) == '0 && (!p1_vd || !(wb_full || pr_full)) &&
                 !p1_wbh && !(st_soon && idle && !pf_turn) && !pf_hold && !ah_take;
  assign p1_new = st_full && idle && !pf_turn;

  // Used: by a load (also one of a line on its way), by a store or atomic, and
  // a new line as its refill starts
  logic look_hit;
  assign look_hit = (state == S_LOOK) && sp_req && p1_hw != '0 && !pb_turn && !lr_wait;
  rv64_plru #(.SETS(SETS), .WAYS(WAYS), .R(2), .T(3)) u_lru (
    .clk (clk), .rst_n (rst_n),
    .r_idx ({p1_idx, p0_idx}), .r_way ({p1_lru, p0_lru}),
    .t_en  ({go, st_ack || look_hit, ldq && ld_way != '0}),
    .t_idx ({go_idx, p1_idx, p0_idx}), .t_way ({go_way, p1_h, ld_way})
  );

  // Starting a miss: loads first. A store miss with a dirty victim needs the
  // data read port, which a load may be using.
  logic go1, go_dirty;
  assign go0 = ldq && ld_miss_ok && p0_h == '0 && p0_ok;
  assign go1 = p1_req && p1_hw == '0 && p1_ok && !go0 && (!p1_vd || !ldq);
  assign go       = go0 || go1;
  assign go_new   = COH == 0 && p1_new && !go0;
  assign go_way   = go0 ? p0_vw : p1_vw;
  assign go_dirty = go0 ? p0_vd : p1_vd;
  assign go_line  = go0 ? p0_line : p1_line;
  assign go_idx   = go_line[IW-1:0];
  assign miss_event = go && !go_new && (go0 || !pf_hw);        // (not those that rv64_dpf asked for)

  // ========================================================== data arrays
  logic [IW-1:0]    r_idx;
  logic [WAYS-1:0][3:0][63:0] rl;                 // whole line, per way
  assign r_idx = ldq ? p0_idx : p1_idx;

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
  assign v_way = (state == S_FLUSH) ? fl_way : (state == S_CBO)   ? p1_h : go_way;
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
    assign rw[w] = rl[w][ldq ? ld_off : sp_addr[4:3]];
  end
  assign ld_off   = ld_addr[4:3];
  assign ld_early = p0_mm && m_got[{p0_mid, ld_off}];
  assign ld_byp   = p0_mm && fill_valid && (fill_mshr == p0_mid) && (fill_beat == ld_off);
  assign ld_way   = p0_h | p0_mway;                // (a line on its way is not valid)
  assign ld_hit   = ldq && (p0_h != '0 || ld_early || ld_byp);
  always_comb begin
    rd_way = 64'b0;
    for (int w = 0; w < WAYS; w++)
      if (ldq ? ld_way[w] : p1_h[w]) rd_way = rd_way | rw[w];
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
        if (ldq && ld_way[w] && !ld_byp && !ld_fwm[b]) ld_val[8*b +: 8] = ld_val[8*b +: 8] | fw[w][8*b +: 8];
      if (ldq && ld_byp && !ld_fwm[b])                 ld_val[8*b +: 8] = ld_val[8*b +: 8] | f_byp[8*b +: 8];
    end
  end
  assign ld_wait  = ldq && ld_miss_ok && !ld_hit && (p0_mm || go0);
  assign ld_mshr  = p0_mm ? p0_mid : free_id;

  // =============================================================== stores
  logic st_hit, st_clash;
  assign st_hit   = st_req && !pf_turn && !pb_turn && idle && p1_hw != '0;
  // the bank is taking a refill beat, or a load that misses would evict this line
  // (whether its refill starts now isn't waited for: that is known late)
  // (A line that is protected isn't evicted: then the load waits for this store)
  assign st_clash = (fill_valid && fill_beat == st_addr[4:3]) ||
                    (ldq && p0_h == '0 && !p0_mm && p0_idx == p1_idx && (p0_vw & p1_h & ~p0_prot) != '0);
  assign st_ack   = st_hit && !st_clash;
  assign hp_done  = pf_hw;
  assign pf_done  = pf_turn && !pf_hw && idle && (p1_hw != '0 || p1_mm || go1);

  // An atomic of a line that is there needn't wait for refills, only for the bank if a beat takes it
  logic amo_clash;
  assign amo_clash = (fill_valid && fill_beat == sp_addr[4:3]) || pb_turn;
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
  assign amo_write = (state == S_AMO) && !pb_turn && (sp_amo_op != AMO_LR) &&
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
  assign rd_req = m_v & ~m_sent & ~m_wb & ~m_hold;
  for (genvar g = 0; g < MSHRS; g++) begin : g_rd
    assign rd_addr[g] = {m_line[g], 5'b0};
  end
  assign ur_req   = (state == S_UNC) && !sp_we;
  // (With another core, a probe may write a line back beside an uncached access: after it, and its confirmation is the second)
  logic unc_on;                                  // an uncached write is being sent
  assign wr_burst = (wb_todo != '0) && !(COH != 0 && unc_on);
  assign wr_req   = wr_burst || (state == S_UNC && sp_we && !unc_sent);
  assign wr_strb  = sp_be;
  // (a CBO: its line's address is its own)
  assign cbo_wb   = cbo_go && sp_cbo[1] && (p1_h & p1_d) != '0;
  assign wb_push  = (go && go_dirty) || fl_wb || cbo_wb || pb_push;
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
  assign hp_go = hp_req && !pb_go && !pf_hw && !sp_req && idle && !pf_turn && two_free && (!st_req || hp_late == 3'd7) && !(st_req && pf_req && p1_mm);

  // ======================================================= another core
  // (Not inside g_coh: Yosys)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [MSHRS-1:0][1:0]    m_kind;
  logic [MSHRS-1:0][WW-1:0] m_awi;
  /* verilator lint_on UNUSEDSIGNAL */
  if (COH != 0) begin : g_coh
    // ---- what the misses are for, and when they may be sent
    logic [MSHRS-1:0]         m_aw;               // the miss waits for the address of write-back m_awi
    logic [WBS-1:0]           wb_open, wb_still;  // address not accepted yet; the line may still be here (cleaned, shared)
    logic [WW-1:0]            wb_aw;
    assign rd_kind = m_kind;
    assign rd_ways = m_way;
    assign go_v    = go0 ? (p0_vw & p0_v) != '0 : (p1_vw & p1_v) != '0;
    for (genvar g = 0; g < MSHRS; g++) begin : g_m
      assign m_hold[g] = m_aw[g] && wb_open[m_awi[g]];
    end
    // Port 1 needs the line exclusive, except for prefetched loads and CBO.CLEAN
    assign p1_wx = (idle && pf_turn) ? !pf_hw : (state == S_GET) ? sp_cbo[0] : 1'b1;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        m_kind <= '0;  m_aw <= '0;  m_awi <= '0;  wb_open <= '0;  wb_still <= '0;  wb_aw <= '0;
      end else begin
        for (int i = 0; i < MSHRS; i++) begin
          if (!wb_open[m_awi[i]]) m_aw[i] <= 1'b0;
          if (go && free_id == MW'(i)) begin
            m_kind[i] <= (go0 || !p1_wx) ? 2'd0 : (p1_new || pf_own) ? 2'd2 : 2'd1;
            // a clean line may have been dirty a moment ago: then all write-backs up to now have to go first
            m_aw[i]   <= go_dirty || (go_v && (wb_open & wb_still) != '0);
            m_awi[i]  <= go_dirty ? wb_tail : wb_tail - 1'b1;
          end
        end
        if (wr_aw) begin
          wb_open[wb_aw] <= 1'b0;
          wb_aw          <= wb_aw + 1'b1;
        end
        if (wb_push) begin
          wb_open[wb_tail]  <= 1'b1;
          wb_still[wb_tail] <= cbo_wb || pb_push;
        end
      end
    end

    // ---- a line without data, for four stores
    logic [26:0]     own_line, o_line;            // the one that is being written; the one granted now
    logic [3:0]      own_left;                    // doublewords still to come
    logic [WAYS-1:0] own_w;
    logic            own_ask;                     // asked for, by miss register own_m
    logic [MW-1:0]   own_m;
    /* verilator lint_off UNUSEDSIGNAL */
    logic            amo_wait;                    // (for the test) an atomic waits for it
    /* verilator lint_on UNUSEDSIGNAL */
    assign amo_wait = idle && own_busy && (sp_soon || sp_req);
    always_comb begin
      o_line = '0;
      for (int i = 0; i < MSHRS; i++) if (own_id == MW'(i)) o_line = m_line[i];
    end
    assign own_way  = m_way[own_id];
    assign own_idx  = o_line[IW-1:0];
    assign own_busy = own_ask || own_left != 4'd0 || (go1 && p1_new) || ah_take;
    assign own_now  = own_valid && own_ask && own_id == own_m;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        own_line <= '0;  own_left <= 4'd0;  own_w <= '0;  own_ask <= 1'b0;  own_m <= '0;
      end else begin
        if (go1 && p1_new) begin own_ask <= 1'b1;  own_m <= free_id; end
        if (own_now) begin
          own_ask <= 1'b0;  own_left <= 4'hF;  own_line <= o_line;  own_w <= own_way;
        end else if (ah_take) begin
          own_left <= 4'hF;  own_line <= ah_line;  own_w <= ah_way;
        end else if (st_ack && st_addr[31:5] == own_line) begin
          own_left[st_addr[4:3]] <= 1'b0;
        end
      end
    end

    // ---- the same for the line behind, ahead of time. One at a time: asked for, then ours
    logic            ah_ask, ah_v, ah_go, ah_hit, pf_was;
    logic [26:0]     ah_line;
    assign ah_idx  = ah_line[IW-1:0];
    assign ah_hit  = ah_v && ah_line == st_addr[31:5];
    // (not if a load's miss may take the way just now)
    assign ah_take = ah_hit && st_req && st_full && idle && !pf_turn && !pb_turn && p1_h == '0 &&
                     !(ldq && p0_h == '0 && !p0_mm && p0_idx == ah_idx && (p0_vw & ah_way) != '0);
    assign pf_own  = pf_turn && !pf_hw && pf_was;   // (pf_full of the cycle before)
    assign ah_go   = go1 && pf_own;
    assign pf_hold = pf_own && (ah_v || ah_ask);
    assign pf_more = idle && !pf_turn && !pb_turn && !pb_go && st_req && own_left != 4'd0 && pf_req && pf_full && !ah_v && !ah_ask;
    assign p0_ah   = (ah_v && p0_idx == ah_idx) ? ah_way : '0;
    assign p1_ah   = (ah_v && p1_idx == ah_idx) ? ah_way : '0;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        ah_ask <= 1'b0;  ah_v <= 1'b0;  ah_line <= '0;  ah_way <= '0;  pf_was <= 1'b0;
      end else begin
        pf_was <= pf_full;
        if (ah_go) begin
          ah_ask  <= 1'b1;
          ah_line <= go_line;
          ah_way  <= go_way;
        end
        if (own_valid && !own_now) begin
          ah_ask <= 1'b0;
          ah_v   <= 1'b1;
        end
        // used, wanted by the other core, or something else gets the way or fetches the line
        if (ah_take || (pb_turn && pr_line == ah_line) ||
            (go && ((go_idx == ah_idx && go_way == ah_way) || go_line == ah_line))) ah_v <= 1'b0;
      end
    end

    // ---- a line that has just come for whoever waits at port 1; LR's line
    logic            keep_v, keep_hit, sp_hit, lr_hit, own_hit, lr_v, used;
    logic [26:0]     keep_line, want;
    logic [WAYS-1:0] keep_w, lr_w;
    logic [3:0]      keep_n;
    logic [6:0]      lr_n;
    assign want  = idle ? st_addr[31:5] : sp_addr[31:5];
    assign lr_v  = resv_valid && lr_n != 7'd0;
    assign used  = st_ack || look_hit || cbo_go;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        keep_v <= 1'b0;  keep_line <= '0;  keep_w <= '0;  keep_n <= 4'd0;  lr_n <= 7'd0;  lr_w <= '0;
      end else begin
        keep_n <= keep_n - 4'd1;
        if (fill_last && f_line == want && (idle ? st_req && rd_excl : (state == S_LOOK || state == S_GET) && (rd_excl || !p1_wx))) begin
          keep_v <= 1'b1;  keep_line <= f_line;  keep_w <= f_way;  keep_n <= 4'd15;
        end else if ((used && p1_line == keep_line) || keep_n == 4'd0) begin
          keep_v <= 1'b0;
        end
        if (state == S_AMO && sp_amo_op == AMO_LR) begin
          lr_n <= 7'd127;  lr_w <= amo_way;
        end else if (lr_n != 7'd0) begin
          lr_n <= lr_n - 7'd1;
        end
      end
    end
    for (genvar g = 0; g < 2; g++) begin : g_prot
      logic [IW-1:0]   ix;
      logic [WAYS-1:0] w;
      assign ix = (g == 0) ? p0_idx : p1_idx;
      assign w  = ((keep_v && keep_line[IW-1:0] == ix)            ? keep_w : '0) |
                  ((own_left != 4'd0 && own_line[IW-1:0] == ix)   ? own_w  : '0) |
                  ((lr_v && resv_addr[5 +: IW] == ix)             ? lr_w   : '0);
    end
    assign p0_prot = g_prot[0].w;
    assign p1_prot = g_prot[1].w;

    // ---- the probe
    logic       pr_v, pr_force, stays, need, late;
    logic [3:0] pr_id;
    logic [2:0] pr_n;                             // turns in which a load was in the way
    assign pb_ready = !pr_v;
    assign pb_go    = pr_v && !pb_turn;
    assign keep_hit = keep_v && keep_line == pr_line;
    assign own_hit  = own_left != 4'd0 && own_line == pr_line;
    assign lr_hit   = lr_v && resv_addr[31:5] == pr_line;
    assign sp_hit   = (state == S_AMO || state == S_CBO) && sp_addr[31:5] == pr_line;
    assign stays    = keep_hit || own_hit || lr_hit || sp_hit;
    assign lr_wait  = pr_v && sp_addr[31:5] == pr_line && !keep_hit && (state == S_GET || sp_amo_op == AMO_LR);
    assign ldq      = ld_req && !(pb_turn && pr_force);
    assign need     = (p1_h & (p1_x | {WAYS{pr_take}})) != '0;              // there is something to do
    assign late     = pb_turn && need && !stays && ldq;
    assign pb_act   = pb_turn && need && !stays && !ldq && ((p1_h & p1_d) == '0 || !wb_full);
    assign pb_push  = pb_act && (p1_h & p1_d) != '0;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        pr_v <= 1'b0;  pr_line <= '0;  pr_take <= 1'b0;  pr_id <= 4'd0;  pb_turn <= 1'b0;  pr_n <= 3'd0;  pr_force <= 1'b0;
        an_valid <= 1'b0;  an_id <= 4'd0;  an_kept <= 1'b0;
        lost_valid <= 1'b0;  lost_line <= '0;  pr_full <= 1'b0;
      end else begin
        if (pb_valid && pb_ready) begin
          pr_v <= 1'b1;  pr_line <= pb_line;  pr_take <= pb_take;  pr_id <= pb_id;
        end
        pb_turn  <= pb_go;
        if (late && !pr_force) pr_n <= pr_n + 3'd1;
        if (pb_act)            pr_n <= 3'd0;
        if (pb_turn) pr_full <= need && !stays && (p1_h & p1_d) != '0 && wb_full;
        pr_force <= pr_force ? !pb_act && pr_v : late && pr_n == 3'd6;
        // Nothing (more) to do, and the line isn't on its way to the L2
        an_valid <= pb_turn && !need && !p1_wbh;
        an_id    <= pr_id;
        an_kept  <= p1_h != '0;
        if (pb_turn && !need && !p1_wbh) begin pr_v <= 1'b0;  pr_force <= 1'b0;  pr_n <= 3'd0; end
        lost_valid <= (pb_act && pr_take) || (go && go_v) || (cbo_go && sp_cbo[0]);
        lost_line  <= go ? {go0 ? p0_vt : p1_vt, go_idx} : p1_line;
      end
    end
    assign cbo_go = (state == S_CBO) && !pb_turn && !wb_full;
  end else begin : g_alone
    assign {pb_turn, pb_go, pb_act, pb_push, pr_take, lr_wait, own_busy, p1_wx, go_v} = '0;
    assign {ah_take, pf_own, pf_more, pf_hold, ah_way, p0_ah, p1_ah, ah_idx, own_now, pr_full} = '0;
    assign {rd_kind, rd_ways, m_hold, p0_prot, p1_prot, pr_line, own_way, own_idx} = '0;
    assign {pb_ready, an_valid, an_id, an_kept, lost_valid, lost_line} = '0;
    assign ldq    = ld_req;
    assign cbo_go = state == S_CBO;
    assign {m_kind, m_awi} = '0;
  end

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
      unc_on     <= 1'b0;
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
      pf_turn <= (idle && !pf_turn && !pb_turn && !pb_go && st_req && p1_mm && !(PF_FILL ? p1_fill : fill_valid) && pf_req) || (COH != 0 && pf_more) || hp_go;
      pf_hw   <= hp_go;
      alt_line <= hp_go ? hp_line : pf_addr[31:5];     // (pf_req and pf_addr stay as they are for the next cycle)
      hp_late <= (!hp_req || pf_hw) ? 3'd0 : (hp_late == 3'd7) ? 3'd7 : hp_late + 3'd1;

      // ---- write-back queue
      if (wb_push) begin
        for (int i = 0; i < WBS; i++) if (wb_tail == WW'(i)) wb_line[i] <= wb_new;
        wb_v[wb_tail] <= 1'b1;
        wb_tail       <= wb_tail + 1'b1;
      end
      unc_on <= COH != 0 && wr_req && !wr_burst && !wr_sent;
      if (wr_burst && wr_sent) wb_snd <= wb_snd + 1'b1;
      if (wb_v[wb_head] && wr_ack && !(COH != 0 && state == S_UNC && sp_we)) begin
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
      if (COH != 0 && own_valid) m_v[own_id] <= 1'b0;

      // ---- a new miss
      if (go && !go_new) begin
        m_v[free_id]    <= 1'b1;
        m_sent[free_id] <= 1'b0;
        m_got[{free_id, 2'b00} +: 4] <= 4'b0;
        m_way[free_id]  <= go_way;
        for (int i = 0; i < MSHRS; i++) if (free_id == MW'(i)) m_line[i] <= go_line;
      end

      // ---- the reservation ends when its line goes: taken, replaced, or fetched again to write it
      if (COH != 0 && ((pb_act && pr_take && pr_line == resv_addr[31:5]) ||
                       (go && go_v && {go0 ? p0_vt : p1_vt, go_idx} == resv_addr[31:5]))) resv_valid <= 1'b0;

      // ---- special operations
      case (state)
        // (a CBO needn't wait until earlier write-backs are confirmed: device
        // accesses do, and so does a miss to one of those lines)
        S_IDLE: if (sp_soon && !own_busy) begin
          sp_wrote <= 1'b0;
          state    <= S_LOOK;
        end else if (sp_req && m_v == '0 && (wb_v == '0 || (sp_cbo != '0 && !wb_full)) && !go && !pb_push && !own_busy) begin
          sp_wrote <= 1'b0;
          unc_sent <= 1'b0;
          f_set    <= '0;
          state    <= sp_flush ? (COH != 0 ? S_DONE : S_FLUSH) :       // (the hub gets dirty lines for the I$)
                      sp_cbo != '0 ? (COH != 0 ? S_GET : S_CBO) : sp_amo ? S_LOOK : S_UNC;
        end

        S_FLUSH: if (p1_d == '0) begin              // one set per cycle
          f_set <= f_set + 1'b1;
          if (f_set == '1) state <= S_DRAIN;
        end

        S_DRAIN: if (wb_v == '0) state <= S_DONE;

        // First the line, so that the other core's copy is written back or gone. (INVAL and FLUSH: exclusive)
        S_GET: if (p1_hw != '0 && !pb_turn && !lr_wait) state <= S_CBO;

        S_CBO: if (cbo_go) state <= S_DONE;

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
