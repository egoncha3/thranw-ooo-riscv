// rv64_dmem.sv - the in-order core's data memory pipe (M1 / M2) on top of the
//                non-blocking D$: store buffer, load-miss queue, sequencing
//
//   M1 : a load looks up the D$ and the store buffer together. A store enters
//        the store buffer (it has committed: EX is the commit point).
//   M2 : result of a hit. A load that missed does not stop the pipe: it gets
//        a load-miss queue (LMQ) entry and leaves M2 marked "late"; its data
//        comes out of the `late` port when the line arrives. The core keeps
//        dependents waiting. If there is no room for the miss (LMQ, MSHRs or
//        write-back buffer busy), the load stays in M2 and looks up again.
//
// Store buffer: SB_DEPTH doubleword entries, drained in order into the D$ as
// it accepts them. Loads see it byte by byte: the youngest older store to
// each byte wins, whatever the D$ returns for the rest. A waiting load keeps
// the bytes it found, so later stores can't change them.
//
// Two SD in the same 16 bytes of offset may come at once (m1_st2), into two entries.
//
// Whole lines: four doublewords in ascending order that fill a line are marked
// (sb_line), and the D$ takes the line without reading it from memory. While
// such a run is still growing, its first store waits a few cycles for the rest.
//
// Atomics, uncached accesses and FENCE.I run alone: they wait in M2 until
// the store buffer and the LMQ are empty, and hold the pipe until done. So
// device accesses stay in program order with all earlier memory accesses.
// So do CBOs, and all accesses to pages that are not cached (m1_nc). FENCE
// (before loads) waits in M2 until the LMQ is empty: the loads behind it then
// read memory later than the ones before it. (Not in M1: a load that missed
// only gives its result once it has left M2.)

module rv64_dmem #(
  parameter int SB_DEPTH = 8,                    // power of two
  parameter int LMQ      = 4,                    // loads waiting for a refill
  parameter int MSHRS    = 2,
  parameter int DC_SETS  = 128,                  // D$: x DC_WAYS x 32 bytes
  parameter int DC_WAYS  = 4,
  parameter int DPF      = 4,                    // rv64_dpf: how far ahead (0: none)
  parameter int ID_W     = 12,                   // caller's tag for late loads
  parameter int LW       = $clog2(LMQ),          // (derived)
  parameter int MW       = $clog2(MSHRS)         // (derived)
)(
  input  logic          clk,
  input  logic          rst_n,

  // M1 access
  input  logic          m1_req,                  // load, store or atomic
  input  logic          m1_we,
  input  logic [31:0]   m1_addr,                 // physical
  input  logic [15:0]   m1_pc,                   // PC[16:1], for rv64_dpf
  input  logic          m1_ptw,                  // a page-table walk
  input  logic [63:0]   m1_wdata,                // already in byte lanes
  input  logic [7:0]    m1_be,                   // bytes accessed (loads too)
  input  logic          m1_st2,                  // a second store behind this one, both to the cache: a doubleword ...
  input  logic [11:3]   m1_addr2,                // ... in the same page
  input  logic [63:0]   m1_wdata2,
  input  logic          m1_flush,                // FENCE.I
  input  logic          m1_fence,                // FENCE that later loads wait for
  input  logic          m1_nc,                   // RAM, but not through the cache
  input  logic          m1_amo,
  input  logic [1:0]    m1_cbo,                  // (with m1_amo) {write back, invalidate}
  input  logic [4:0]    m1_amo_op,
  input  logic          m1_amo_d,
  output logic          lk_retry,                // the load looking up now is in M2, not M1
  input  logic [ID_W-1:0] lk_id,                 // its tag, returned with a late result

  // M2 result (valid when the access leaves M2, i.e. !stall)
  output logic          stall,                   // hold M2, M1 and everything behind
  output logic [63:0]   m2_rdata,                // doubleword, before alignment
  output logic          m2_late,                 // no data yet: see the late port
  output logic [LW-1:0] m2_lid,                  // ... LMQ entry (commit trace)
  output logic          m2_next_late,            // the load entering M2 will be late
  output logic          m2_amo_wrote,            // the atomic in M2 wrote ...
  output logic [63:0]   m2_amo_new,              // ... this doubleword

  // Late load results
  output logic          late_valid,
  input  logic          late_ready,
  output logic [ID_W-1:0] late_id,
  output logic [LW-1:0] late_lid,
  output logic [63:0]   late_data,               // doubleword, before alignment

  output logic          miss_event,

  // BIU
  output logic [MSHRS-1:0]       rd_req,
  output logic [MSHRS-1:0][31:0] rd_addr,
  input  logic [MSHRS-1:0]       rd_sent,
  input  logic                   rd_valid,
  input  logic [MW-1:0]          rd_id,
  input  logic [1:0]             rd_beat,
  input  logic [63:0]            rd_data,
  output logic                   ur_req,
  output logic [31:0]            ur_addr,
  output logic [7:0]             ur_be,
  input  logic                   ur_valid,
  output logic                   wr_req,
  output logic                   wr_burst,
  output logic [31:0]            wr_addr,
  output logic [7:0]             wr_strb,
  input  logic [1:0]             wr_beat,
  output logic [63:0]            wr_data,
  input  logic                   wr_sent,
  input  logic                   wr_ack
);

  localparam int SW = $clog2(SB_DEPTH);

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] nw,
                                        input logic [7:0] m);
    for (int b = 0; b < 8; b++) merge[8*b +: 8] = m[b] ? nw[8*b +: 8] : old[8*b +: 8];
  endfunction

  // ---------------------------------------------------- classify the M1 access
  logic m1_cacheable, m1_sp, m1_ld, m1_st;
  assign m1_cacheable = m1_addr[31] && (m1_addr[31:28] != 4'hF) && !m1_nc;
  assign m1_sp = m1_flush || (m1_req && (m1_amo || !m1_cacheable));
  assign m1_ld = m1_req && !m1_flush && !m1_sp && !m1_we;
  assign m1_st = m1_req && !m1_flush && !m1_sp &&  m1_we;

  // ------------------------------------------------------------ M2 registers
  logic            m2_retry;                     // load: look up again
  logic            m2_sp, m2_sp_done, m2_flush, m2_we, m2_amo, m2_amo_d, m2_fence;
  logic [4:0]      m2_amo_op;
  logic [1:0]      m2_cbo;
  logic [31:0]     m2_addr;
  logic [63:0]     m2_wdata;
  logic [7:0]      m2_be;

  logic sb_full;
  logic [LMQ-1:0] q_v;                           // load-miss queue entries in use
  assign stall = m2_retry || (m2_sp && !m2_sp_done) || (m1_st && sb_full) || (m2_fence && q_v != '0);

  // ============================================================ store buffer
  logic [SB_DEPTH-1:0][28:0] sb_addr;            // [31:3]
  logic [SB_DEPTH-1:0][63:0] sb_data;
  logic [SB_DEPTH-1:0][7:0]  sb_be;
  logic [SW-1:0]             sb_head;
  logic [SW:0]               sb_cnt;
  logic                      sb_push, sb_pop;
  logic [SW-1:0]             sb_tail;
  assign sb_tail = sb_head + sb_cnt[SW-1:0];
  assign sb_full = (sb_cnt == (SW+1)'(SB_DEPTH)) || (m1_st2 && sb_cnt == (SW+1)'(SB_DEPTH - 1));
  assign sb_push = m1_st && !stall;
  // (two at once: the second goes behind the first)
  logic                      sb_push2;
  logic [SW-1:0]             sb_tail2;
  logic [28:0]               addr2;
  assign sb_push2 = sb_push && m1_st2;
  assign sb_tail2 = sb_tail + 1'b1;
  assign addr2    = {m1_addr[31:12], m1_addr2};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sb_addr <= '0;
      sb_data <= '0;
      sb_be   <= '0;
      sb_head <= '0;
      sb_cnt  <= '0;
    end else begin
      // (loops: an index into 29-bit elements would become a multiplication)
      for (int i = 0; i < SB_DEPTH; i++)
        if (sb_push && sb_tail == SW'(i)) begin
          sb_addr[i] <= m1_addr[31:3];
          sb_data[i] <= m1_wdata;
          sb_be[i]   <= m1_be;
        end else if (sb_push2 && sb_tail2 == SW'(i)) begin
          sb_addr[i] <= addr2;
          sb_data[i] <= m1_wdata2;
          sb_be[i]   <= 8'hFF;
        end
      if (sb_pop) sb_head <= sb_head + 1'b1;
      sb_cnt <= sb_cnt + (SW+1)'(sb_push) + (SW+1)'(sb_push2) - (SW+1)'(sb_pop);
    end
  end

  // Four stores one behind the other that write a whole line, in ascending order and a doubleword each: it needn't be
  // read (rv64_dcache). `run_n`: so many of the last stores begin such a line. While they are all there is in the buffer,
  // the first waits for the rest, but not for long: 15 cycles, as in a copy the rest waits for loads that miss
  logic [SB_DEPTH-1:0] sb_line, sb_skip;         // the first of the four; refill asked for already, or not needed
  logic [1:0]          run_n;
  logic [26:0]         last_line;                // of the youngest store
  logic                run_on, same_line, st_full, st_soon;
  logic [1:0]          run_1;                    // `run_n` after the first of two
  logic                run_on2, same_line2;
  logic [3:0]          st_late;
  assign same_line = (m1_addr[31:5] == last_line);
  assign run_on    = (m1_be == 8'hFF) && (m1_addr[4:3] == run_n) && (run_n == 2'd0 || same_line);
  assign run_1     = run_on ? run_n + 2'd1 : {1'b0, (m1_be == 8'hFF) && (m1_addr[4:3] == 2'd0)};
  assign same_line2 = (m1_addr2[11:5] == m1_addr[11:5]);
  assign run_on2   = (addr2[1:0] == run_1) && (run_1 == 2'd0 || same_line2);
  assign st_full   = sb_line[sb_head];
  assign st_soon   = (run_n != 2'd0) && (sb_cnt == (SW+1)'(run_n)) && !m2_sp && (st_late != 4'd15);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sb_line   <= '0;
      sb_skip   <= '0;
      run_n     <= '0;
      last_line <= '0;
      st_late   <= '0;
    end else begin
      if (sb_push) begin
        last_line        <= m1_st2 ? addr2[28:2] : m1_addr[31:5];
        run_n            <= !m1_st2 ? run_1 : run_on2 ? run_1 + 2'd1 : {1'b0, addr2[1:0] == 2'd0};
        sb_line[sb_tail] <= 1'b0;
        sb_skip[sb_tail] <= same_line;
        if (m1_st2) begin
          sb_line[sb_tail2] <= 1'b0;
          sb_skip[sb_tail2] <= same_line2;
        end
        if (run_on && run_n == 2'd3) begin
          sb_line[sb_tail - SW'(3)] <= 1'b1;
          sb_skip[sb_tail - SW'(3)] <= 1'b1;
        end
        if (m1_st2 && run_on2 && run_1 == 2'd3) begin
          sb_line[sb_tail2 - SW'(3)] <= 1'b1;
          sb_skip[sb_tail2 - SW'(3)] <= 1'b1;
        end
      end
      st_late <= (st_soon && !sb_pop) ? st_late + 4'd1 : (run_n != 2'd0 && !sb_pop && !sb_push) ? st_late : 4'd0;
    end
  end

  // Refills for the stores behind the head: the first pf_n entries (the head and
  // at least itself) need nothing more
  logic [SW:0]   pf_n;
  logic [SW-1:0] pf_ix;
  logic          pf_done, pf_v, pf_skip, pf_hold;
  assign pf_v    = (pf_n < sb_cnt);
  assign pf_hold = (run_n != 2'd0) && (pf_n + (SW+1)'(run_n) == sb_cnt);   // the first of a run: it may become a whole line
  assign pf_skip = pf_v && sb_skip[pf_ix];
  logic [28:0]   hd_addr, pf_addr;
  assign pf_ix = sb_head + pf_n[SW-1:0];
  always_comb begin
    hd_addr = '0;
    pf_addr = '0;
    for (int i = 0; i < SB_DEPTH; i++) begin
      if (sb_head == SW'(i)) hd_addr = sb_addr[i];
      if (pf_ix == SW'(i))   pf_addr = sb_addr[i];
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)                                pf_n <= (SW+1)'(1);
    else if ((pf_done || pf_skip) && !sb_pop)  pf_n <= pf_n + 1'b1;
    else if (sb_pop && !(pf_done || pf_skip) && pf_n != (SW+1)'(1)) pf_n <= pf_n - 1'b1;
  end

  // ============================================================= load lookup
  // The load in M1, or the one held in M2 (nothing else moves meanwhile)
  logic        lk;
  logic [31:0] lk_addr;
  logic [7:0]  lk_be;
  assign lk      = m2_retry || (m1_ld && !stall);
  assign lk_addr = m2_retry ? m2_addr : m1_addr;
  assign lk_be   = m2_retry ? m2_be   : m1_be;

  // Bytes found in the store buffer, youngest first
  logic [7:0]  fw_mask;
  logic [63:0] fw_data;
  logic [SB_DEPTH-1:0]       age_hit;            // by age: 0 = oldest
  logic [8*SB_DEPTH-1:0]     age_be;             // (flat: Icarus)
  logic [64*SB_DEPTH-1:0]    age_data;
  for (genvar g = 0; g < SB_DEPTH; g++) begin : g_age
    logic [SW-1:0] ix;
    assign ix          = sb_head + SW'(g);
    assign age_hit[g]  = ((SW+1)'(g) < sb_cnt) && (sb_addr[ix] == lk_addr[31:3]);
    assign age_be[8*g +: 8]     = sb_be[ix];
    assign age_data[64*g +: 64] = sb_data[ix];
  end
  always_comb begin
    fw_mask = 8'b0;
    fw_data = 64'b0;
    for (int i = 0; i < SB_DEPTH; i++)
      for (int b = 0; b < 8; b++)
        if (age_hit[i] && age_be[8*i + b]) begin
          fw_mask[b]       = 1'b1;
          fw_data[8*b +: 8] = age_data[64*i + 8*b +: 8];
        end
  end

  logic          covered, dc_hit, dc_wait, lmq_free_v;
  logic [MW-1:0] dc_mshr;
  logic [LW-1:0] lmq_free;
  logic [63:0]   dc_data;
  assign covered      = ((lk_be & ~fw_mask) == 8'b0);     // all from the store buffer
  assign m2_next_late = lk && dc_wait;
  assign lk_retry     = m2_retry;

  // ========================================================= load-miss queue
  logic [LMQ-1:0]           q_got;
  logic [LMQ-1:0][MW-1:0]   q_mshr;
  logic [LMQ-1:0][1:0]      q_beat;
  logic [LMQ-1:0][7:0]      q_mask;
  logic [LMQ-1:0][63:0]     q_data;              // found bytes, then the result
  logic [LMQ-1:0][ID_W-1:0] q_id;
  logic                     fill_valid;
  logic [MW-1:0]            fill_mshr;
  logic [1:0]               fill_beat;
  logic [63:0]              fill_data;

  always_comb begin
    lmq_free_v = 1'b0;
    lmq_free   = '0;
    late_valid = 1'b0;
    late_lid   = '0;
    for (int i = LMQ - 1; i >= 0; i--) begin
      if (!q_v[i]) begin lmq_free_v = 1'b1; lmq_free = LW'(i); end
      // not before its load has left M2 (keeps the commit trace simple)
      if (q_v[i] && q_got[i] && !(m2_late && m2_lid == LW'(i))) begin
        late_valid = 1'b1;
        late_lid   = LW'(i);
      end
    end
  end
  assign late_id   = q_id[late_lid];
  assign late_data = q_data[late_lid];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      q_v    <= '0;
      q_got  <= '0;
      q_mshr <= '0;
      q_beat <= '0;
      q_mask <= '0;
      q_data <= '0;
      q_id   <= '0;
    end else begin
      for (int i = 0; i < LMQ; i++)
        if (q_v[i] && !q_got[i] && fill_valid && fill_mshr == q_mshr[i] && fill_beat == q_beat[i]) begin
          q_got[i]  <= 1'b1;
          q_data[i] <= merge(fill_data, q_data[i], q_mask[i]);
        end
      if (late_valid && late_ready) q_v[late_lid] <= 1'b0;
      for (int i = 0; i < LMQ; i++)
        if (lk && dc_wait && lmq_free == LW'(i)) begin
          q_v[i]    <= 1'b1;
          q_got[i]  <= 1'b0;
          q_mshr[i] <= dc_mshr;
          q_beat[i] <= lk_addr[4:3];
          q_mask[i] <= fw_mask;
          q_data[i] <= fw_data;
          q_id[i]   <= lk_id;
        end
    end
  end

  // =================================================================== M2
  logic        sp_req, sp_done, sp_wrote;
  logic [63:0] sp_rdata, sp_new;
  assign sp_req  = m2_sp && !m2_sp_done && (sb_cnt == '0) && (q_v == '0);
  assign ur_addr = m2_addr;
  assign ur_be   = m2_be;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m2_retry     <= 1'b0;
      m2_late      <= 1'b0;
      m2_lid       <= '0;
      m2_sp        <= 1'b0;
      m2_sp_done   <= 1'b0;
      m2_fence     <= 1'b0;
      m2_flush     <= 1'b0;
      m2_we        <= 1'b0;
      m2_amo       <= 1'b0;
      m2_amo_op    <= 5'b0;
      m2_cbo       <= 2'b0;
      m2_amo_d     <= 1'b0;
      m2_addr      <= 32'b0;
      m2_wdata     <= 64'b0;
      m2_be        <= 8'b0;
      m2_rdata     <= 64'b0;
      m2_amo_wrote <= 1'b0;
      m2_amo_new   <= 64'b0;
    end else begin
      if (!stall) begin
        m2_sp        <= m1_sp;
        m2_sp_done   <= 1'b0;
        m2_fence     <= m1_fence;
        m2_flush     <= m1_flush;
        m2_we        <= m1_we;
        m2_amo       <= m1_amo;
        m2_amo_op    <= m1_amo_op;
        m2_cbo       <= m1_amo ? m1_cbo : 2'b0;
        m2_amo_d     <= m1_amo_d;
        m2_addr      <= m1_addr;
        m2_wdata     <= m1_wdata;
        m2_be        <= m1_be;
        m2_amo_wrote <= 1'b0;
        m2_late      <= 1'b0;
      end
      if (lk) begin
        m2_rdata <= merge(dc_data, fw_data, fw_mask);
        m2_retry <= !(dc_hit || covered || dc_wait);
        m2_late  <= dc_wait;
        m2_lid   <= lmq_free;
      end
      if (sp_done) begin
        m2_sp_done   <= 1'b1;
        m2_rdata     <= sp_rdata;
        m2_amo_wrote <= sp_wrote;
        m2_amo_new   <= sp_new;
      end
    end
  end

  // ============================================================ prefetches
  logic        hp_req, hp_done;
  logic [26:0] hp_line;
  if (DPF != 0) begin : g_dpf
    rv64_dpf #(.AHEAD (DPF)) u_dpf (
      .clk (clk), .rst_n (rst_n), .clear (sp_req), .ld_v (m1_ld && !m1_ptw), .ld_pc (m1_pc), .ld_addr (m1_addr),
      .req (hp_req), .line (hp_line), .done (hp_done)
    );
  end else begin : g_no_dpf
    assign {hp_req, hp_line} = '0;
  end

  // ================================================================== D$
  rv64_dcache #(.SETS(DC_SETS), .WAYS(DC_WAYS), .MSHRS(MSHRS), .PF_FILL(1'b1)) u_dcache (
    .clk        (clk),
    .rst_n      (rst_n),
    .ld_req     (lk),
    .ld_addr    (lk_addr),
    .ld_miss_ok (lmq_free_v && !covered),
    .ld_f3      (3'd3),                          // (aligned a stage later here)
    .ld_box     (1'b0),
    .ld_fw      (64'b0),
    .ld_fwm     (8'b0),
    /* verilator lint_off PINCONNECTEMPTY */
    .ld_val     (),
    /* verilator lint_on PINCONNECTEMPTY */
    .ld_hit     (dc_hit),
    .ld_data    (dc_data),
    .ld_wait    (dc_wait),
    .ld_mshr    (dc_mshr),
    .st_req     (sb_cnt != '0),
    .st_addr    ({hd_addr, 3'b0}),
    .st_data    (sb_data[sb_head]),
    .st_be      (sb_be[sb_head]),
    .st_full    (st_full),
    .st_soon    (st_soon),
    .st_ack     (sb_pop),
    .pf_req     (pf_v && !pf_skip && !pf_hold),
    .pf_addr    ({pf_addr, 3'b0}),
    .pf_done    (pf_done),
    .hp_req     (hp_req),
    .hp_line    (hp_line),
    .hp_done    (hp_done),
    .fill_valid (fill_valid),
    .fill_mshr  (fill_mshr),
    .fill_beat  (fill_beat),
    .fill_data  (fill_data),
    .sp_req     (sp_req),
    .sp_soon    (1'b0),
    .sp_flush   (m2_flush),
    .sp_amo     (m2_amo),
    .sp_cbo     (m2_cbo),
    .sp_we      (m2_we),
    .sp_addr    (m2_addr),
    .sp_wdata   (m2_wdata),
    .sp_be      (m2_be),
    .sp_amo_op  (m2_amo_op),
    .sp_amo_d   (m2_amo_d),
    .sp_done    (sp_done),
    .sp_rdata   (sp_rdata),
    .sp_wrote   (sp_wrote),
    .sp_new     (sp_new),
    .miss_event (miss_event),
    .rd_req     (rd_req),
    .rd_addr    (rd_addr),
    .rd_sent    (rd_sent),
    .rd_valid   (rd_valid),
    .rd_id      (rd_id),
    .rd_beat    (rd_beat),
    .rd_data    (rd_data),
    .ur_req     (ur_req),
    .ur_valid   (ur_valid),
    .wr_req     (wr_req),
    .wr_burst   (wr_burst),
    .wr_addr    (wr_addr),
    .wr_strb    (wr_strb),
    .wr_beat    (wr_beat),
    .wr_data    (wr_data),
    .wr_sent    (wr_sent),
    .wr_ack     (wr_ack),
    // (two cores: docs/two-cores.md)
    .rd_excl (1'b0), .own_valid (1'b0), .own_id ('0), .wr_aw (1'b0), .pf_full (1'b0), .pb_valid (1'b0), .pb_line ('0), .pb_take (1'b0), .pb_id ('0),
    /* verilator lint_off PINCONNECTEMPTY */
    .rd_kind (), .rd_ways (), .pb_ready (), .an_valid (), .an_id (), .an_kept (), .lost_valid (), .lost_line ()
    /* verilator lint_on PINCONNECTEMPTY */
  );

endmodule
