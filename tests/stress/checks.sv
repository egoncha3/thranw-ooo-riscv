// checks.sv - invariants, bound into the cores for simulation only (tests/stress/run.py)
//
// They hold in every cycle, whatever the program does. A broken one ends the simulation at
// once, often thousands of cycles before a wrong result shows, or where none ever would.
// LIMIT: how long anything may wait. More than the slowest honest case: a whole D$
// written back to a slow memory.
`ifndef STRESS_LIMIT
 `define STRESS_LIMIT 60000
`endif
`define NEVER(what, bad) \
  always @(posedge clk) if (rst_n && (bad)) $fatal(1, "INVARIANT %m: %s (%0t)", what, $time);
`define WAITS(name, what, busy) \
  int name = 0; \
  always @(posedge clk) begin \
    name <= (rst_n && (busy)) ? name + 1 : 0; \
    if (rst_n && name > `STRESS_LIMIT) $fatal(1, "INVARIANT %m: %s waits for ever (%0t)", what, $time); \
  end

// One answer for every PTE read that the walker waits for, wherever it is
module chk_ooo_lsu #(parameter int LMQ = 8, MSHRS = 4, SQ = 16, MW = 2, SW = 4) (
  input logic clk, rst_n, pt_req, pt_busy, m1_v, m1_ptw, m1_acc, m1_kill, m1_retry, m2_v, m2_ptw, a_v, a_kill, a_leave, sp_busy, sp_done, sp_ld, fl_busy, a_go_sp, sp_lock,
  input logic flush, kill, tlb_flush, dtlb_fill, itlb_fill, sq_pop, st_req, sp_we_amo, pt_tlb,
  input logic [LMQ-1:0] q_v, q_got, q_ptw,
  input logic [LMQ-1:0][MW-1:0] q_mshr,
  input logic [LMQ-1:0][1:0] q_beat,
  input logic [MSHRS-1:0] m_v,
  input logic [4*MSHRS-1:0] m_got,
  input logic [SW:0] sq_head, sq_cmt, sq_tail,
  input logic [SQ-1:0] sq_av, sq_dv, sq_nop,
  input logic pt_rvalid,
  input logic b_go, input logic [SW-1:0] bx
);
  // (pt_tlb: the walker looks into its own TLB, in versions that have one; it reads nothing then)
  int reads;
  logic lost, half;
  always_comb begin
    reads = int'(m1_v && m1_ptw) + int'(m2_v && m2_ptw) + int'(pt_rvalid);
    lost = 1'b0;  half = 1'b0;
    for (int i = 0; i < LMQ; i++) begin
      reads += int'(q_v[i] && q_ptw[i]);
      lost |= q_v[i] && !q_got[i] && (!m_v[q_mshr[i]] || m_got[{q_mshr[i], q_beat[i]}]);
    end
    for (int i = 0; i < SQ; i++)
      half |= (SW+1)'(SW'(i) - sq_head[SW-1:0]) < (sq_cmt - sq_head) && !sq_nop[i] && !(sq_av[i] && sq_dv[i]);
  end
  `NEVER("a PTE read got lost, or there are two", reads != int'(pt_busy && !pt_req && !pt_tlb))
  `NEVER("a missed load waits for a doubleword that won't come", lost)
  `NEVER("a committed store without address or data", half)
  // (the second AGU; a store that is squashed in the same cycle may still write its entry)
  `NEVER("a store gets a second address", b_go && !kill && !flush && sq_av[bx])
  `NEVER("the address of a committed store is overwritten", b_go && {1'b0, bx - sq_head[SW-1:0]} < (sq_cmt - sq_head))
  `NEVER("store queue pointers", (sq_cmt - sq_head) > (sq_tail - sq_head) || (sq_tail - sq_head) > (SW+1)'(SQ))
  `NEVER("something in the lookup stage beside a special access", (sp_busy || fl_busy) && m1_v)
  `NEVER("a special access takes the align stage from another load", sp_ld && m1_v)
  always @(posedge clk)
    if (rst_n && (sp_busy || fl_busy) && pt_busy)
      $fatal(1, "INVARIANT %m: a page-table walk beside a special access or a flush (%0t): special %b, flush %b, AGU %b, walker asks %b", $time, sp_busy, fl_busy, a_v, pt_req);
  `NEVER("a special access and a flush", sp_busy && fl_busy)
  `NEVER("a special access lost its instruction", sp_busy && (!a_v || a_kill))
  `NEVER("squash while a special access must commit", sp_lock && flush)
  `NEVER("a TLB entry written during a TLB flush", tlb_flush && (dtlb_fill || itlb_fill))
  `WAITS(w_pt, "the page-table walker", pt_busy)
  `WAITS(w_a,  "the AGU", a_v && !a_leave)   // (a new operation can follow every cycle)
  `WAITS(w_m1, "the lookup stage", m1_v && !(m1_acc || m1_kill || m1_retry))
  `WAITS(w_st, "a committed store", st_req && !sq_pop)
endmodule

module chk_dcache #(parameter int MSHRS = 4, WAYS = 4, MW = 2, WBS = 2) (
  input logic clk, rst_n, ld_req, st_ack, amo_write, fill_valid, go, go0, go_new, p1_mm, st_req, pf_turn, wb_push, wb_full, sp_req,
  input logic [2:0] state,
  input logic [MW-1:0] fill_mshr, free_id,
  input logic [1:0] fill_beat,
  input logic [WAYS-1:0] p0_h, p1_h,
  input logic [MSHRS-1:0] m_v,
  input logic [4*MSHRS-1:0] m_got,
  input logic [MSHRS-1:0][26:0] m_line,
  input logic [MSHRS-1:0][WAYS-1:0] m_way,
  input logic [MSHRS-1:0] rd_sent,
  input logic [WBS-1:0] wb_v,
  input logic [WBS-1:0][26:0] wb_line,
  input logic [26:0] wb_new,
  input logic [7:0] SETBITS
);
  logic twice, way2, early, back;
  always_comb begin
    twice = 1'b0;  way2 = 1'b0;  early = 1'b0;  back = 1'b0;
    for (int i = 0; i < MSHRS; i++) begin
      for (int j = 0; j < WBS; j++) early |= rd_sent[i] && m_v[i] && wb_v[j] && wb_line[j] == m_line[i];
      back |= wb_push && m_v[i] && wb_new == m_line[i];
    end
    for (int i = 0; i < MSHRS; i++)
      for (int j = 0; j < i; j++) begin
        twice |= m_v[i] && m_v[j] && m_line[i] == m_line[j];
        way2  |= m_v[i] && m_v[j] && ((m_line[i] ^ m_line[j]) & ((27'd1 << SETBITS) - 27'd1)) == '0 && (m_way[i] & m_way[j]) != '0;
      end
  end
  `NEVER("a line is there twice", !$onehot0(p0_h) || !$onehot0(p1_h))
  `NEVER("two refills of one line", twice)
  `NEVER("two refills into one way", way2)
  `NEVER("data for a refill that isn't there, or twice", fill_valid && (!m_v[fill_mshr] || m_got[{fill_mshr, fill_beat}]))
  `NEVER("a refill replaces another", go && !go_new && m_v[free_id])
  `NEVER("a new line that is there or on its way", go && go_new && (p1_h != '0 || p1_mm))
  `NEVER("a new line for something other than a store", go && go_new && !(st_req && state == 3'd0 && !pf_turn))
  `NEVER("the write-back queue runs over", wb_push && wb_full)
  `NEVER("a refill for an atomic that didn't come", go && !go0 && state == 3'd4 && !sp_req)
  // Together: no read, whoever wants the line, overtakes the write of the same line
  `NEVER("a line is read while it is being written back", early)
  `NEVER("a line is written back while it is being fetched", back)
  `NEVER("a refill during a flush, a CBO or an uncached access", go && state != 3'd0 && state != 3'd4)
  `NEVER("an atomic and a store write in one cycle", amo_write && st_ack)
  `NEVER("a load beside a special operation", ld_req && state != 3'd0)
  `NEVER("a refill in flight beside a flush, a CBO or an uncached access", (state == 3'd1 || state == 3'd3 || state == 3'd6) && m_v != '0)
  for (genvar g = 0; g < MSHRS; g++) begin : g_m
    `WAITS(w_m, "a refill", m_v[g])
  end
  `WAITS(w_sp, "a special operation", (state != 3'd0 || sp_req) && state != 3'd7)   // (7: done, and the next can follow at once)
endmodule

module chk_icache #(parameter int MSHRS = 4, WAYS = 4, FB = 8, PAGES = 1) (
  input logic clk, rst_n, bus_rvalid, fetch_req, inv_busy, start, pf_go,
  input logic [8*FB-1:0] blk,
  input logic [PAGES-1:0] pg_sel,
  input logic [$clog2(MSHRS)-1:0] bus_rid, free_id,
  input logic [WAYS-1:0] h,
  input logic [MSHRS-1:0] m_v, m_hit
);
  `NEVER("a line is there twice", fetch_req && (!$onehot0(h) || !$onehot0(m_hit)))
  `NEVER("data for a refill that isn't there", bus_rvalid && !m_v[bus_rid])
  `NEVER("a refill replaces another", (start || pf_go) && m_v[free_id])
  `NEVER("code from a page that may not be fetched from", pg_sel == '0 && blk != '0)       // (rv64_fetch counts on zeros)
  `NEVER("a fetch during an invalidation", inv_busy && fetch_req)
  for (genvar g = 0; g < MSHRS; g++) begin : g_m
    `WAITS(w_m, "a refill", m_v[g])
  end
endmodule

// The I$'s hit and the I-TLB's verdict on the page come by different ways
module chk_fetch (input logic clk, rst_n, push, fpush, input logic [1:0] f_fault);
  `NEVER("instructions from a page that may not be fetched from", push && !fpush && f_fault != 2'd0)
  `NEVER("a fetch fault without a reason", fpush && f_fault == 2'd0)
endmodule

// (two matches would OR their addresses. `vpn` is whatever stands there, so only real
// lookups count: a page and a superpage over it never exist together in these programs)
module chk_tlb #(parameter int ENTRIES = 8) (input logic clk, rst_n, input logic [ENTRIES-1:0] match);
  `NEVER("two entries for one page", !$onehot0(match))
endmodule

// A CSR write commits alone, on both cores: rv64_csr counts on it for minstret
module chk_csr (input logic clk, rst_n, we, input logic [1:0] instret_inc);
  `NEVER("an instruction commits together with a CSR write", we && instret_inc != 2'd1)
endmodule

// Results: only for instructions in flight, once each, one writer per register
module chk_ooo_core #(parameter int ROB = 32, W = 3, RW = 5, PW = 7, NWR = 5) (
  input logic clk, rst_n, flush, kill, wbm_v, mu_v, dv_fin, fp_v, fd_fin, head_valid, irq_take, sy_v, sy_bg, sy_commit, sy_csr, csr_wr, sy_trap, sy_again, sy_chk, sy_chg, sy_rd, sa_v, trap, rp_take, fa_pend,
  input logic [RW-1:0] sy_rob, input logic [W-1:0] commit, d_sys,
  input logic ln_go, ln_hold, lk_hit,
  input logic [W-1:0] fire,
  input logic [RW:0] rob_head, rob_tail,
  input logic [W+1:0] i_v, i_s2_ld,
  input logic [31:0] m_ctl,
  input logic [RW-1:0] wbm_rob, mu_rob, dv_rob, fp_rob, fd_rob,
  input logic [ROB-1:0] rb_done,
  input logic [NWR-1:0] pr_we,
  input logic [NWR-1:0][PW-1:0] pr_wa
);
  function automatic logic bad(input logic [RW-1:0] r);     // not in flight, or finished already
    bad = {1'b0, r - rob_head[RW-1:0]} >= (rob_tail - rob_head) || rb_done[r];
  endfunction
  logic two;
  always_comb begin
    two = 1'b0;
    for (int i = 0; i < NWR; i++) for (int j = 0; j < i; j++) two |= pr_we[i] && pr_we[j] && pr_wa[i] == pr_wa[j];
  end
  // (what allows it was looked at a cycle earlier)
  logic changed;
  always @(posedge clk) changed <= rst_n && ((sy_commit && !(sy_csr && !csr_wr)) || flush);     // (a CSR that is only read changes nothing)
  `NEVER("an interrupt right after something that may forbid it", irq_take && changed)
  // (the issue queue chooses its ready bits by these three)
  `NEVER("a load stays in lookup, and hits or another one enters", ln_hold && (ln_go || lk_hit))
  `NEVER("whether the ROB is empty", head_valid != (rob_head != rob_tail))
  `NEVER("an atomic's data still on its way", i_v[2] && m_ctl[23] && !m_ctl[29] && m_ctl[31:30] == 2'b00 && i_s2_ld[2])
  `NEVER("two results for one register", two)
  `NEVER("a load's result for an instruction that isn't waiting", wbm_v && bad(wbm_rob))
  `NEVER("a product for an instruction that isn't waiting", mu_v && bad(mu_rob))
  `NEVER("a quotient for an instruction that isn't waiting", dv_fin && bad(dv_rob))
  `NEVER("an FP result for an instruction that isn't waiting", fp_v && bad(fp_rob))
  `NEVER("an FP quotient for an instruction that isn't waiting", fd_fin && bad(fd_rob))
  `NEVER("results collide on a write port", $countones({mu_v, dv_fin, fp_v, fd_fin}) > 1)
  // System instructions: one at a time, only as the oldest. Others behind it: only if it is a harmless CSR instruction
  `NEVER("results collide on a write port: system instruction", sy_commit && (mu_v || dv_fin || fp_v || fd_fin))
  `NEVER("a system instruction acts before it is the oldest", (sy_commit || sy_trap || sy_again) && !(sy_v && head_valid && sy_rob == rob_head[RW-1:0]))
  `NEVER("a system instruction that is no longer there", sy_v && {1'b0, sy_rob - rob_head[RW-1:0]} >= (rob_tail - rob_head))
  `NEVER("something behind an instruction that must be the last", sy_v && !sy_bg && sy_rob != RW'(rob_tail - 1'b1))
  `NEVER("two system instructions", sy_v && fire[0] && d_sys[0])
  `NEVER("something happens before a CSR write's effect is known", sy_chk && (commit != '0 || trap || rp_take || fa_pend))
  `NEVER("operand of a system instruction and a store's base on one read port", sy_rd && sa_v)
  `NEVER("dispatch during a squash", (flush || kill) && fire != '0)
  `NEVER("more in flight than the ROB holds", (rob_tail - rob_head) > (RW+1)'(ROB))
endmodule

// A reader of the register file knows where its value is: the answer is the one the table and the write ports give.
// fr: it is only being worked out (then EX takes it from the write register, and `src` says of which bank)
module chk_prf #(parameter int NR = 8, L0 = 0, NL = 1, NW = 4, PW = 7, BW = 2, N = 96) (
  input logic clk, rst_n,
  input logic [NR-1:0][PW-1:0] ra,
  input logic [NR-1:0][BW:0] src,
  input logic [N-1:0][BW-1:0] lvt,
  input logic [NW-1:0] we, we_q,
  input logic [NW-1:0][PW-1:0] wa, wa_q,
  input logic [NR-1:0] rv, fr                             // reads that count
);
  logic wrong;
  always_comb begin
    logic now;
    logic [BW:0] want;
    wrong = 1'b0;  want = '0;  now = 1'b0;
    for (int r = 0; r < NR; r++) begin
      want = {1'b0, lvt[ra[r]]};  now = 1'b0;
      for (int w = 0; w < NW; w++) if (we_q[w] && wa_q[w] == ra[r]) want = {1'b1, BW'(w)};
      for (int w = 0; w < NW; w++) if (we[w] && wa[w] == ra[r]) begin want = {1'b0, BW'(w)}; now = 1'b1; end
      if (rv[r] && ra[r] != '0 && !(r >= L0 && r < L0 + NL) && {fr[r], src[r]} != {now, want}) wrong = 1'b1;
    end
  end
  `NEVER("an operand is read from the wrong bank", wrong)
endmodule

// In-order core: an instruction traps or needs a walk, not both, and nothing traps while a walk runs
module chk_core (
  input logic clk, rst_n, x_exc, x_walk, trap_take, walking, walk_q, ptw_busy, commit0
);
  `NEVER("an exception and a page-table walk for one instruction", x_exc && x_walk)
  `NEVER("a trap during a page-table walk", trap_take && walking)
  `NEVER("a walk starts beside another", walk_q && ptw_busy)
  `NEVER("a commit during a page-table walk", commit0 && walking)
endmodule

`ifndef NO_OOO
bind rv64_ooo_lsu chk_ooo_lsu #(.LMQ(LMQ), .MSHRS(MSHRS), .SQ(SQ), .MW(MW), .SW(SW)) u_chk (
  .m_v (u_dcache.m_v), .m_got (u_dcache.m_got), .sp_we_amo (1'b0), .pt_tlb (u_ptw.state == 2'd3), .*);
bind rv64_ooo_core chk_prf #(.NR(NRD), .L0(NRC), .NL(W), .NW(NWR), .PW(PW), .BW(BKW), .N(NA+ROB)) u_chk_prf (
  .ra (pr_ra), .src (pr_src), .lvt (lvt), .we (pr_we), .wa (pr_wa), .we_q (u_prf.we_q), .wa_q (u_prf.wa_q),
  .fr ((W == 3) ? NRD'({i_b3[4], sa_b1[4], 3'b000, i_b2[NIP-1][4], i_b1[NIP-1][4], i_b2[3][4], i_b2[2][4], i_b1[2][4], i_b2[1][4], i_b1[1][4], i_b2[0][4], i_b1[0][4]})
                : NRD'({i_b3[4], sa_b1[4], 2'b00, i_b2[3][4], i_b2[2][4], i_b1[2][4], i_b2[1][4], i_b1[1][4], i_b2[0][4], i_b1[0][4]})), .*,
  .rv ((W == 3) ? NRD'({i_v[0] && !i_s3_ld, sa_v && !sa_s1_ld, 3'b000, i_v[NIP-1] && !i_s2_ld[NIP-1], i_v[NIP-1] && !i_s1_ld[NIP-1],
                        i_v[3] && !i_s2_ld[3], i_v[2] && !i_s2_ld[2], i_v[2] && !i_s1_ld[2], i_v[1] && !i_s2_ld[1], i_v[1] && !i_s1_ld[1],
                        i_v[0] && !i_s2_ld[0], i_v[0] && !i_s1_ld[0]})
                : NRD'({i_v[0] && !i_s3_ld, sa_v && !sa_s1_ld, 2'b00,
                        i_v[3] && !i_s2_ld[3], i_v[2] && !i_s2_ld[2], i_v[2] && !i_s1_ld[2], i_v[1] && !i_s2_ld[1], i_v[1] && !i_s1_ld[1],
                        i_v[0] && !i_s2_ld[0], i_v[0] && !i_s1_ld[0]})));
bind rv64_ooo_core chk_ooo_core #(.ROB(ROB), .W(W), .RW(RW), .PW(PW), .NWR(NWR)) u_chk (.*);
`else
bind rv64_core chk_core u_chk (.*);
`endif
bind rv64_dcache chk_dcache #(.MSHRS(MSHRS), .WAYS(WAYS), .MW(MW), .WBS(WBS)) u_chk (.state (3'(state)), .SETBITS (8'(IW)), .*);
bind rv64_fetch chk_fetch u_chk (.*);
bind rv64_csr chk_csr u_chk (.*);
bind rv64_icache chk_icache #(.MSHRS(MSHRS), .WAYS(WAYS), .FB(FB), .PAGES(PAGES)) u_chk (.*);
bind rv64_tlb chk_tlb #(.ENTRIES(ENTRIES)) u_chk (.*);
