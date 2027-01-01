// slots.sv - where the commit slots of the out-of-order core go. Bound into it for simulation only:
// scripts/profile/run.sh. Every cycle has W slots. A slot that commits nothing is charged to the oldest
// instruction that doesn't commit in it: what it is and what it waits for. If the reorder buffer holds
// no such instruction, to why none came: what the front end last waited for when decode was empty.
// A load that misses is charged when its data comes: by then it is clear whether the L2 had it.
// +slots_user: from the first instruction in user mode on.

module slots #(parameter int W = 3, ROB = 32, RW = 5, LMQ = 8, SPLIT = 16) (
  input logic clk, rst_n,
  input logic [W-1:0] commit, fire, hw_v, q_valid, room, d_cf, d_muldiv, d_fp, d_fdiv, d_mem_re, d_mem_we, d_amo, d_fence, d_sys, d_st,
  input logic [W-1:0][31:0] q_inst,
  input logic [W-1:0][RW-1:0] hw, d_rob,
  input logic [ROB-1:0] rb_done, rb_rp, rb_fa,
  input logic [1:0] priv,
  input logic kill, trap, irq_take, fa_pend, sy_again, rp_take, sy_go, sy_commit, redirect, sy_v, sy_csr, sy_mret, sy_sret, sy_wfi, sy_sfence, sy_fencei, sy_refetch,
  input logic [1:0] sy_fault, sy_st,
  input logic [31:0] sy_inst,
  input logic [RW:0] rob_free, input logic [1:0] iq_space, input logic ck_free_v,
  input logic [2:0] sq_low, input logic [63:0] at_pc, input logic [3:0] mshrs, input logic [2:0] dc_state,
  input logic drained, a_ready, sp_busy, st_wait,
  // fetch
  input logic want, ic_hit, ck_full, icache_inv_busy, input logic [1:0] f_fault,
  // memory
  input logic a_v, pt_busy, m1_v, input logic [RW-1:0] a_rob, m1_rob,
  input logic [LMQ-1:0] lq_v, lq_got, lq_ptw, input logic [LMQ-1:0][RW-1:0] lq_rob
);
  typedef enum int {
    USED, BP, F_IC, F_TLB, F_BUB, F_CK, R_TRAP, R_IRQ, R_XRET, R_FENCE, R_REPLAY, R_FA,
    S_CSR, S_FENCE, S_XRET, S_WFI, S_OTHER,
    L_L2, L_MEM, L_WALK, L_PIPE, L_ISSUE, ST, AMO, ALU, BR, MUL, DIV, FP, D_CF, D_NARROW, C_RULE, B_CSR, B_SYS, D_SQ, D_IQ, NC } cat_t;
  string nm [NC] = '{"used", "mispredict", "I$ miss", "I-TLB miss", "fetch bubble", "predictor checkpoints", "after exception", "after interrupt", "after xRET",
    "after a fence that refetches", "load read too early", "wrongly predicted non-branch", "CSR waits/executes", "SFENCE/FENCE.I waits/executes", "xRET, ECALL wait/execute", "WFI", "other system",
    "load: L2 hit", "load: memory", "load: D-TLB walk", "load: D$ hit latency", "load: not issued", "store: address or data", "atomic/fence", "ALU", "branch", "MUL", "DIV", "FP",
    "two branches at dispatch", "fetched too few", "commits alone", "empty behind a CSR instruction", "empty behind another system instr.", "store queue full", "issue queue full"};
  longint n [2][NC];
  longint cyc [2], rf, rfl, iqf, sqf, ckf, cf2, full3, ev [8];
  string en [8] = '{"mispredicts", "traps", "interrupts", "replays", "CSR instructions", "xRET", "SFENCE/FENCE.I", "I-TLB walks"};
  // store queue full: where, and how many refills are under way; atomics: what they wait for
  longint sqpc [longint], sqm [5], sqh, am [9];
  string an [9] = '{"not in the AGU", "translation, walk", "stores", "walk of another", "starting", "D$ idle -> look", "look (miss)", "write", "done, commit"};
  logic on; initial on = !$test$plusargs("slots_user");

  logic [3:0] ty [ROB];
  cat_t sticky, rkind;  logic recov;  logic [2:0] rec_ic, rec_tlb;  int since;
  int lt [LMQ];  longint acc [2][LMQ];  logic [LMQ-1:0] done_q;
  wire miss_ic = want && f_fault == 2'd0 && !ic_hit, miss_tlb = want && f_fault == 2'd3;

  always @(posedge clk) begin
    int k, u;  cat_t c;  logic [RW-1:0] h;  int lm;
    if (rst_n) begin
      u = priv == 2'd0 ? 1 : 0;
      if (priv == 2'd0 && commit[0]) on <= 1'b1;
      for (int s = 0; s < W; s++)
        if (fire[s]) ty[d_rob[s]] <= d_sys[s] ? 4'd9 : (d_amo[s] || d_fence[s]) ? 4'd8 : d_mem_we[s] ? 4'd7 : d_mem_re[s] ? 4'd6 : d_fdiv[s] ? 4'd5 : d_fp[s] ? 4'd4 :
                                     d_muldiv[s] ? (q_inst[s][14] ? 4'd3 : 4'd2) : d_cf[s] ? 4'd1 : 4'd0;
      // ---- front end
      rec_ic  <= {rec_ic[1:0], miss_ic};
      rec_tlb <= {rec_tlb[1:0], miss_tlb};
      if (redirect) begin
        recov <= 1'b1;
        rkind = kill && !(trap || fa_pend || sy_again || rp_take || sy_go) ? BP : irq_take ? R_IRQ : trap ? R_TRAP : fa_pend ? R_FA : sy_again ? (sy_refetch ? R_FA : F_TLB) :
                rp_take ? R_REPLAY : (sy_mret || sy_sret) ? R_XRET : R_FENCE;
        sticky = rkind;  since <= 0;
      end else if (!q_valid[0]) begin
        sticky = (miss_tlb || rec_tlb != 0) ? F_TLB : (miss_ic || rec_ic != 0) ? F_IC : recov ? rkind : ck_full ? F_CK : F_BUB;
        since <= 0;
      end else begin
        recov <= 1'b0;  since <= since + 1;
        if (sy_v || (d_sys[0] && rob_free != 0)) begin        // nothing goes behind or beside it: the reorder buffer runs dry
          sticky = (sy_v ? sy_csr : q_inst[0][6:0] == 7'h73 && q_inst[0][14:12] != 0) ? B_CSR : B_SYS;  since <= 0;
        end else if (since > 6) sticky = !q_valid[W-1] ? D_NARROW : room[W-1] ? sticky : (d_st != 0 && sq_low < W) ? D_SQ : iq_space < W ? D_IQ : D_CF;
      end
      // ---- the slots
      if (on) begin
        cyc[u]++;
        k = 0;
        for (int s = 0; s < W; s++) if (commit[s]) k++;
        n[u][USED] += k;
        if (k < W) begin
          c = sticky;  h = hw[k];  lm = -1;
          if (redirect && !kill) c = rkind;
          else if (hw_v[k] && (rb_done[h] || rb_rp[h])) c = rb_rp[h] ? R_REPLAY : C_RULE;
          else if (hw_v[k]) case (ty[h])
            4'd0: c = ALU;  4'd1: c = BR;  4'd2: c = MUL;  4'd3: c = DIV;  4'd4, 4'd5: c = FP;  4'd7: c = ST;  4'd8: c = AMO;
            4'd6: begin
              c = L_ISSUE;
              if ((a_v && a_rob == h) || (m1_v && m1_rob == h)) c = (pt_busy && a_v && a_rob == h) ? L_WALK : L_PIPE;
              for (int i = 0; i < LMQ; i++) if (lq_v[i] && !lq_ptw[i] && lq_rob[i] == h) begin lm = i; c = L_PIPE; end
              if (since_load[h] != 0 && c == L_ISSUE) c = L_PIPE;
            end
            default: c = sy_fault == 2'd3 ? F_TLB : sy_csr ? S_CSR : (sy_sfence || sy_fencei) ? S_FENCE : (sy_mret || sy_sret || sy_fault == 0 && sy_inst[6:0] == 7'h73 && !sy_wfi) ? S_XRET : sy_wfi ? S_WFI : S_OTHER;
          endcase
          if (lm >= 0 && !lq_got[lm]) acc[u][lm] += W - k;
          else n[u][c] += W - k;
          if (c == AMO && hw_v[k]) am[!(a_v && a_rob == h) ? (sp_busy ? 8 : 0) : sp_busy ? (dc_state == 0 ? 5 : dc_state == 4 ? 6 : dc_state == 5 ? 7 : 8) : !a_ready ? 1 : k != 0 ? 0 : pt_busy ? 3 : !drained ? 2 : 4] += W - k;
        end
        if (k == W) full3++;
        if (rob_free < W) begin rf++; if (hw_v[0] && !rb_done[hw[0]] && ty[hw[0]] == 6) rfl++; end
        else if (q_valid[0] && !redirect && !sy_v && !d_sys[0] && !room[W-1]) begin
          if (iq_space < W) iqf++; else if (d_st[0] && sq_low == 0) begin
            sqf++;  sqpc[at_pc]++;  sqm[$countones(mshrs)]++;  if (!st_wait) sqh++; end else if (d_cf[0] && !ck_free_v) ckf++; end
        ev[0] += kill;  ev[1] += trap && !irq_take;  ev[2] += irq_take;  ev[3] += rp_take;  ev[4] += sy_commit && sy_csr;  ev[5] += sy_commit && (sy_mret || sy_sret);
        ev[6] += sy_commit && (sy_sfence || sy_fencei);  ev[7] += sy_again && !sy_refetch;
      end
      // ---- misses: whose were they?
      for (int i = 0; i < LMQ; i++) begin
        done_q[i] <= lq_v[i] && !lq_got[i];
        if (lq_v[i] && !lq_got[i]) lt[i] = done_q[i] ? lt[i] + 1 : 1;
        else if (done_q[i]) for (int p = 0; p < 2; p++) begin n[p][lt[i] > SPLIT ? L_MEM : L_L2] += acc[p][i];  acc[p][i] = 0; end
      end
    end
  end
  // a load that hit: a cycle or two between lookup and `rb_done`
  logic [1:0] since_load [ROB];
  always @(posedge clk) for (int i = 0; i < ROB; i++)
    since_load[i] <= (m1_v && m1_rob == RW'(i)) ? 2'd2 : since_load[i] != 0 ? since_load[i] - 2'd1 : 2'd0;

  final begin
    longint t;  t = W * (cyc[0] + cyc[1]);
    $display("\nSLOTS cycles %0d (user mode %0d), %0d slots; all %0d used in %0.1f%% of the cycles", cyc[0] + cyc[1], cyc[1], t, W, 100.0 * full3 / (cyc[0] + cyc[1]));
    for (int c = 0; c < NC; c++) $display("SLOT %-34s %12d %5.1f%%   kernel %5.1f%%  user %5.1f%%", nm[c], n[0][c] + n[1][c], 100.0 * (n[0][c] + n[1][c]) / t,
      100.0 * n[0][c] / (W * cyc[0] + 1), 100.0 * n[1][c] / (W * cyc[1] + 1));
    $display("CYCLES ROB full %0d (load at its head %0d), issue queue full %0d, store queue full %0d, no rename checkpoint %0d", rf, rfl, iqf, sqf, ckf);
    $display("CYCLES store queue full with 0..4 refills: %0d %0d %0d %0d %0d; oldest store has its line: %0d", sqm[0], sqm[1], sqm[2], sqm[3], sqm[4], sqh);
    for (int e = 0; e < 9; e++) $display("SLOT atomic/fence: %-20s %0d", an[e], am[e]);
    foreach (sqpc[p]) if (sqpc[p] > sqf / 200) $display("SQFULL %x %0d", p, sqpc[p]);
    for (int e = 0; e < 8; e++) $display("EVENT %s %0d", en[e], ev[e]);
  end
endmodule

bind rv64_ooo_core slots #(.W(W), .ROB(ROB), .RW(RW), .LMQ(LMQ)) u_slots (
  .at_pc (q_pc[0]), .mshrs (4'(u_lsu.u_dcache.m_v)), .dc_state (3'(u_lsu.u_dcache.state)), .drained (u_lsu.drained),
  .a_ready (u_lsu.a_ready), .sp_busy (u_lsu.sp_busy), .st_wait (u_lsu.st_req && !u_lsu.st_ack),
  .sq_low (sq_free > 7 ? 3'd7 : 3'(sq_free)), .sy_st (2'(sy_st)),
  .want (u_fetch.want), .ic_hit (u_fetch.ic_hit), .ck_full (u_fetch.ck_full), .f_fault (u_fetch.f_fault),
  .a_v (u_lsu.a_v), .pt_busy (u_lsu.pt_busy), .m1_v (u_lsu.m1_v && !u_lsu.m1_ptw), .a_rob (u_lsu.a_rob), .m1_rob (u_lsu.m1_rob),
  .lq_v (u_lsu.q_v), .lq_got (u_lsu.q_got), .lq_ptw (u_lsu.q_ptw), .lq_rob (u_lsu.q_rob), .*);
