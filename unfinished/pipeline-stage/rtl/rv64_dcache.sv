// rv64_dcache.sv - non-blocking data cache: 4 KiB, 2-way, 32-byte lines, LRU,
//                   write-back + write-allocate, MSHRS misses in flight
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
//            misses starts a refill and simply stays until it hits.
//   fill   : every refill beat, as it arrives (for loads that wait)
//   special: atomics, uncached accesses and the FENCE.I flush, one at a time.
//            They start once every miss and write-back has finished; the user
//            drains its stores first and sends no loads meanwhile.
//
// Miss handling: the victim way is invalidated when the miss starts, and a
// dirty victim's line moves to the write-back buffer in the same cycle (the
// four doubleword banks are read together), so the refill is requested at
// once. A miss to the line in the write-back buffer waits until the write
// has completed. Stores never write a line that is still being refilled.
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
  parameter int SETS  = 64,                      // 64 sets x 2 ways x 32 B = 4 KiB
  parameter int MSHRS = 2,                       // 2..8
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
  output logic          ld_hit,
  output logic [63:0]   ld_data,
  output logic          ld_wait,
  output logic [MW-1:0] ld_mshr,

  // Committed store (cacheable addresses only)
  input  logic          st_req,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0]   st_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0]   st_data,                 // in byte lanes
  input  logic [7:0]    st_be,
  output logic          st_ack,

  // Refill beats
  output logic          fill_valid,
  output logic [MW-1:0] fill_mshr,
  output logic [1:0]    fill_beat,
  output logic [63:0]   fill_data,

  // Special operations (level request, held until sp_done)
  input  logic          sp_req,
  input  logic          sp_flush,                // write back all dirty lines
  input  logic          sp_amo,                  // LR / SC / AMO (else uncached)
  input  logic          sp_we,
  input  logic [31:0]   sp_addr,
  input  logic [63:0]   sp_wdata,
  input  logic [7:0]    sp_be,
  input  logic [4:0]    sp_amo_op,               // inst[31:27]
  input  logic          sp_amo_d,                // .D (else .W)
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
  input  logic                   wr_ack
);

  localparam int IW = $clog2(SETS);
  localparam int TW = 32 - 5 - IW;

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] nw,
                                        input logic [7:0] m);
    for (int b = 0; b < 8; b++) merge[8*b +: 8] = m[b] ? nw[8*b +: 8] : old[8*b +: 8];
  endfunction

  // ---------------------------------------------------------------- state
  logic [TW-1:0]   tag0 [SETS];
  logic [TW-1:0]   tag1 [SETS];
  logic [SETS-1:0] valid0, valid1, dirty0, dirty1, lru;   // lru: way to replace next

  initial begin
    for (int i = 0; i < SETS; i++) begin
      tag0[i] = '0; tag1[i] = '0;
    end
  end

  // MSHRs
  logic [MSHRS-1:0]       m_v, m_sent, m_way;
  logic [MSHRS-1:0][26:0] m_line;                 // address [31:5]
  logic [4*MSHRS-1:0]     m_got;                  // {mshr, doubleword}: already written
  logic [MSHRS-1:0][IW-1:0] m_set;                // (Icarus: no variable index + part-select)
  for (genvar g = 0; g < MSHRS; g++) begin : g_set
    assign m_set[g] = m_line[g][IW-1:0];
  end

  // Write-back buffer (one line)
  logic                   wb_v;
  logic [26:0]            wb_line;
  logic [3:0][63:0]       wb_data;

  // Special-operation sequencer
  typedef enum logic [2:0] {S_IDLE, S_FLUSH, S_DRAIN, S_UNC, S_LOOK, S_AMO, S_DONE} state_t;
  (* fsm_encoding = "none" *) state_t state;
  logic          amo_way;
  logic [63:0]   amo_dw;
  logic [IW:0]   f_cnt;                           // flush scan: {set, way}

  // ============================================================== lookups
  // Port 0: loads. Port 1: stores, atomics and the flush scan.
  logic [IW-1:0] p0_idx, p1_idx;
  logic [26:0]   p0_line, p1_line;
  logic          p1_req;
  assign p0_line = ld_addr[31:5];
  assign p1_line = (state == S_IDLE) ? st_addr[31:5] : sp_addr[31:5];
  assign p0_idx  = p0_line[IW-1:0];
  assign p1_idx  = (state == S_FLUSH) ? f_cnt[IW:1] : p1_line[IW-1:0];
  assign p1_req  = (st_req && state == S_IDLE) || (state == S_LOOK);

  logic [TW-1:0] p0_t0, p0_t1, p1_t0, p1_t1;
  assign p0_t0 = tag0[p0_idx];
  assign p0_t1 = tag1[p0_idx];
  assign p1_t0 = tag0[p1_idx];
  assign p1_t1 = tag1[p1_idx];

  logic p0_h0, p0_h1, p1_h0, p1_h1;
  assign p0_h0 = valid0[p0_idx] && (p0_t0 == p0_line[26:IW]);
  assign p0_h1 = valid1[p0_idx] && (p0_t1 == p0_line[26:IW]);
  assign p1_h0 = valid0[p1_idx] && (p1_t0 == p1_line[26:IW]);
  assign p1_h1 = valid1[p1_idx] && (p1_t1 == p1_line[26:IW]);

  // MSHRs: match, free one, ways already promised to a refill
  logic          p0_mm, p1_mm, p0_pw0, p0_pw1, p1_pw0, p1_pw1, free_v;
  logic [MW-1:0] p0_mid, free_id;
  always_comb begin
    p0_mm = 1'b0;  p1_mm = 1'b0;  p0_mid = '0;
    p0_pw0 = 1'b0; p0_pw1 = 1'b0; p1_pw0 = 1'b0; p1_pw1 = 1'b0;
    free_v = 1'b0; free_id = '0;
    for (int i = 0; i < MSHRS; i++) begin
      if (m_v[i]) begin
        if (m_line[i] == p0_line) begin p0_mm = 1'b1; p0_mid = MW'(i); end
        if (m_line[i] == p1_line) p1_mm = 1'b1;
        if (m_set[i] == p0_idx) begin
          if (m_way[i]) p0_pw1 = 1'b1; else p0_pw0 = 1'b1;
        end
        if (m_set[i] == p1_idx) begin
          if (m_way[i]) p1_pw1 = 1'b1; else p1_pw0 = 1'b1;
        end
      end
    end
    for (int i = MSHRS - 1; i >= 0; i--)
      if (!m_v[i]) begin free_v = 1'b1; free_id = MW'(i); end
  end

  // Victims: an empty way, else LRU. If that way is being refilled the miss
  // waits, rather than evict the line used more recently.
  logic p0_e0, p0_e1, p1_e0, p1_e1;               // empty (and not promised)
  logic p0_vw, p1_vw, p0_vd, p1_vd, p0_ok, p1_ok;
  assign p0_e0 = !valid0[p0_idx] && !p0_pw0;
  assign p0_e1 = !valid1[p0_idx] && !p0_pw1;
  assign p1_e0 = !valid0[p1_idx] && !p1_pw0;
  assign p1_e1 = !valid1[p1_idx] && !p1_pw1;
  assign p0_vw = !p0_e0 && (p0_e1 || lru[p0_idx]);
  assign p1_vw = !p1_e0 && (p1_e1 || lru[p1_idx]);
  assign p0_vd = p0_vw ? (valid1[p0_idx] && dirty1[p0_idx]) : (valid0[p0_idx] && dirty0[p0_idx]);
  assign p1_vd = p1_vw ? (valid1[p1_idx] && dirty1[p1_idx]) : (valid0[p1_idx] && dirty0[p1_idx]);
  // A miss can start: free MSHR and way, room for a dirty victim, and the
  // line itself is not still on its way to memory
  assign p0_ok = free_v && !p0_mm && !(p0_vw ? p0_pw1 : p0_pw0) && (!p0_vd || !wb_v) &&
                 !(wb_v && wb_line == p0_line);
  assign p1_ok = free_v && !p1_mm && !(p1_vw ? p1_pw1 : p1_pw0) && (!p1_vd || !wb_v) &&
                 !(wb_v && wb_line == p1_line);

  // Starting a miss: loads first. A store miss with a dirty victim needs the
  // data read port, which a load may be using.
  logic          go0, go1, go, go_way, go_dirty;
  logic [26:0]   go_line;
  logic [IW-1:0] go_idx;
  assign go0 = ld_req && ld_miss_ok && !p0_h0 && !p0_h1 && p0_ok;
  assign go1 = p1_req && !p1_h0 && !p1_h1 && p1_ok && !go0 && (!p1_vd || !ld_req);
  assign go       = go0 || go1;
  assign go_way   = go0 ? p0_vw : p1_vw;
  assign go_dirty = go0 ? p0_vd : p1_vd;
  assign go_line  = go0 ? p0_line : p1_line;
  assign go_idx   = go_line[IW-1:0];
  assign miss_event = go;

  // ========================================================== data arrays
  logic [IW-1:0]    r_idx;
  logic [3:0][63:0] r0, r1;                       // whole line, per way
  assign r_idx = ld_req ? p0_idx : p1_idx;

  // Write port per bank: a refill beat, else a store or atomic
  logic             w_st, w_way, f_way;
  logic [IW-1:0]    w_idx;
  logic [1:0]       w_off;
  logic [7:0]       w_be;
  logic [63:0]      w_data, amo_new;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [26:0]      f_line;                       // (set index used)
  /* verilator lint_on UNUSEDSIGNAL */
  assign f_way  = m_way[fill_mshr];
  assign f_line = m_line[fill_mshr];

  for (genvar g = 0; g < 4; g++) begin : g_bank
    logic [63:0]   dat0 [SETS];
    logic [63:0]   dat1 [SETS];
    logic          fill_me, st_me;
    logic [IW-1:0] wi;
    logic [7:0]    we0, we1;
    logic [63:0]   wd;
    initial for (int i = 0; i < SETS; i++) begin dat0[i] = '0; dat1[i] = '0; end
    assign fill_me = fill_valid && (fill_beat == 2'(g));
    assign st_me   = w_st && (w_off == 2'(g));
    assign wi      = fill_me ? f_line[IW-1:0] : w_idx;
    assign wd      = fill_me ? fill_data : w_data;
    assign we0     = fill_me ? {8{!f_way}} : (w_be & {8{st_me && !w_way}});
    assign we1     = fill_me ? {8{f_way}}  : (w_be & {8{st_me &&  w_way}});
    always_ff @(posedge clk) begin
      for (int b = 0; b < 8; b++) begin
        if (we0[b]) dat0[wi][8*b +: 8] <= wd[8*b +: 8];
        if (we1[b]) dat1[wi][8*b +: 8] <= wd[8*b +: 8];
      end
    end
    assign r0[g] = dat0[r_idx];
    assign r1[g] = dat1[r_idx];
  end

  // ================================================================ loads
  // A doubleword of a line being refilled can be used once it has arrived
  // (from the array), or in the very cycle it arrives (from the bus)
  logic [1:0] ld_off;
  logic       ld_early, ld_byp, ld_way;
  assign ld_off   = ld_addr[4:3];
  assign ld_early = p0_mm && m_got[{p0_mid, ld_off}];
  assign ld_byp   = p0_mm && fill_valid && (fill_mshr == p0_mid) && (fill_beat == ld_off);
  assign ld_way   = p0_mm ? m_way[p0_mid] : p0_h1;
  assign ld_hit   = ld_req && (p0_h0 || p0_h1 || ld_early || ld_byp);
  assign ld_data  = ld_byp ? fill_data : ld_way ? r1[ld_off] : r0[ld_off];
  assign ld_wait  = ld_req && ld_miss_ok && !ld_hit && (p0_mm || go0);
  assign ld_mshr  = p0_mm ? p0_mid : free_id;

  // =============================================================== stores
  logic st_hit, st_clash;
  assign st_hit   = st_req && (state == S_IDLE) && (p1_h0 || p1_h1);
  // the bank is taking a refill beat, or a load miss is evicting this line
  assign st_clash = (fill_valid && fill_beat == st_addr[4:3]) ||
                    (go0 && go_idx == p1_idx && go_way == p1_h1);
  assign st_ack   = st_hit && !st_clash;

  logic amo_write;
  assign w_st   = st_ack || amo_write;
  assign w_way  = amo_write ? amo_way : p1_h1;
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

  assign rd_req = m_v & ~m_sent;
  for (genvar g = 0; g < MSHRS; g++) begin : g_rd
    assign rd_addr[g] = {m_line[g], 5'b0};
  end
  assign ur_req   = (state == S_UNC) && !sp_we;
  assign wr_req   = wb_v || (state == S_UNC && sp_we);
  assign wr_burst = wb_v;
  assign wr_addr  = wb_v ? {wb_line, 5'b0} : sp_addr;
  assign wr_strb  = sp_be;
  assign wr_data  = wb_v ? wb_data[wr_beat] : sp_wdata;

  // Flush scan
  logic f_dirty;
  assign f_dirty = f_cnt[0] ? (valid1[f_cnt[IW:1]] && dirty1[f_cnt[IW:1]])
                            : (valid0[f_cnt[IW:1]] && dirty0[f_cnt[IW:1]]);
  assign sp_done = (state == S_DONE);

  // ================================================================= state
  always_ff @(posedge clk) begin                    // tags: LUT-RAM, no reset
    if (go) begin
      if (go_way) tag1[go_idx] <= go_line[26:IW];
      else        tag0[go_idx] <= go_line[26:IW];
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state      <= S_IDLE;
      valid0     <= '0;
      valid1     <= '0;
      dirty0     <= '0;
      dirty1     <= '0;
      lru        <= '0;
      m_v        <= '0;
      m_sent     <= '0;
      m_way      <= '0;
      m_line     <= '0;
      m_got      <= '0;
      wb_v       <= 1'b0;
      wb_line    <= '0;
      wb_data    <= '0;
      f_cnt      <= '0;
      amo_way    <= 1'b0;
      amo_dw     <= 64'b0;
      resv_valid <= 1'b0;
      resv_addr  <= '0;
      sp_rdata   <= 64'b0;
      sp_wrote   <= 1'b0;
      sp_new     <= 64'b0;
    end else begin
      // ---- hits
      if (ld_req && (p0_h0 || p0_h1)) lru[p0_idx] <= p0_h0;     // replace the other way next
      if (ld_req && p0_mm)            lru[p0_idx] <= !m_way[p0_mid];   // (a line on its way)
      if (st_ack) begin
        lru[p1_idx] <= p1_h0;
        if (p1_h1) dirty1[p1_idx] <= 1'b1;
        else       dirty0[p1_idx] <= 1'b1;
      end

      // ---- write-back done
      if (wb_v && wr_ack) wb_v <= 1'b0;

      // ---- refills
      m_sent <= m_sent | (rd_sent & m_v);
      if (fill_valid) begin
        m_got[{fill_mshr, fill_beat}] <= 1'b1;
        if (fill_beat == 2'd3) begin                            // beats come in order
          m_v[fill_mshr] <= 1'b0;
          if (f_way) valid1[f_line[IW-1:0]] <= 1'b1;
          else       valid0[f_line[IW-1:0]] <= 1'b1;
        end
      end

      // ---- a new miss
      if (go) begin
        m_v[free_id]    <= 1'b1;
        m_sent[free_id] <= 1'b0;
        m_got[{free_id, 2'b00} +: 4] <= 4'b0;
        m_way[free_id]  <= go_way;
        m_line[free_id] <= go_line;
        lru[go_idx]     <= !go_way;                             // as used now
        if (go_way) begin valid1[go_idx] <= 1'b0; dirty1[go_idx] <= 1'b0; end
        else        begin valid0[go_idx] <= 1'b0; dirty0[go_idx] <= 1'b0; end
        if (go_dirty) begin
          wb_v    <= 1'b1;
          wb_line <= go0 ? {(p0_vw ? p0_t1 : p0_t0), go_idx} : {(p1_vw ? p1_t1 : p1_t0), go_idx};
          wb_data <= go_way ? r1 : r0;
        end
      end

      // ---- special operations
      case (state)
        S_IDLE: if (sp_req && m_v == '0 && !wb_v && !go) begin
          sp_wrote <= 1'b0;
          f_cnt    <= '0;
          state    <= sp_flush ? S_FLUSH : sp_amo ? S_LOOK : S_UNC;
        end

        S_FLUSH: begin                              // one {set, way} per cycle
          if (f_dirty) begin
            if (!wb_v) begin
              wb_v    <= 1'b1;
              wb_line <= {(f_cnt[0] ? p1_t1 : p1_t0), f_cnt[IW:1]};
              wb_data <= f_cnt[0] ? r1 : r0;
              if (f_cnt[0]) dirty1[f_cnt[IW:1]] <= 1'b0;
              else          dirty0[f_cnt[IW:1]] <= 1'b0;
            end
          end else begin
            f_cnt <= f_cnt + 1'b1;
            if (f_cnt == '1) state <= S_DRAIN;
          end
        end

        S_DRAIN: if (!wb_v) state <= S_DONE;

        S_UNC: begin
          if (ur_valid) sp_rdata <= rd_data;
          if (ur_valid || (sp_we && wr_ack)) state <= S_DONE;
        end

        S_LOOK: if (p1_h0 || p1_h1) begin           // (a miss refills first, via port 1)
          amo_way     <= p1_h1;
          amo_dw      <= p1_h1 ? r1[sp_addr[4:3]] : r0[sp_addr[4:3]];
          lru[p1_idx] <= p1_h0;
          state       <= S_AMO;
        end

        S_AMO: begin
          // SC result: the load alignment reads the addressed lane
          if (sp_amo_op == AMO_SC) sp_rdata <= sp_amo_d ? {63'b0, !sc_ok}
                                                        : {31'b0, !sc_ok, 31'b0, !sc_ok};
          else                     sp_rdata <= amo_dw;
          sp_wrote <= amo_write;
          sp_new   <= amo_new;
          if (amo_write) begin
            if (amo_way) dirty1[p1_idx] <= 1'b1;
            else         dirty0[p1_idx] <= 1'b1;
          end
          if (sp_amo_op == AMO_LR) begin
            resv_valid <= 1'b1;
            resv_addr  <= sp_addr[31:2];
          end else if (sp_amo_op == AMO_SC) begin
            resv_valid <= 1'b0;
          end
          state <= S_DONE;
        end

        S_DONE: state <= S_IDLE;

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
