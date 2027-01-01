// slots_inorder.sv - where the issue slots of the in-order core go. Bound into it for simulation only:
// CORE=inorder scripts/profile/run.sh. Every cycle has two slots in EX, where instructions commit. A lost one is charged to
// what holds EX, or, if EX (or its lane 1) is empty, to what ID saw when it issued nothing (or one) into it.
// A wait for a missed load is charged when its data comes: by then it is clear whether the L2 had it.
// +slots_user: from the first instruction in user mode on.

module slots_inorder #(parameter int LMQ = 4, SPLIT = 16) (
  input logic clk, rst_n, commit0, commit1, mem_stall, ex_opwait, ex0_valid, ex_hold, redirect_q,
  input logic div_wait, chk_wait, irq_take, x_exc, x_walk, exc_q, walking, x_fetch, lane0_redirect, mispredict0, mispredict1, refetch_take,
  input logic mret_take, sret_take, fencei_take, sfence_take, satp_take, trap_take, fence_busy, icache_inv_busy, ex_adv, ex0_csr, ex0_amo,
  input logic q_valid0, q_valid1, a_load_use, fp_wait, a_csr, a_serial, b_pipe1, b_raw_on_a, b_load_use, a_pipe1, issue_a,
  input logic b_mem_re, b_mem_we, b_branch, b_jal, b_jalr, b_muldiv, a_mem_re, a_mem_we, a_branch, a_jal, a_jalr,
  input logic [31:0] q_inst0, q_inst1, input logic [63:0] a_imm, b_imm,
  input logic [1:0] priv, f0,
  input logic want, ic_hit, input logic [1:0] f_fault,
  // memory
  input logic m2_retry, m2_sp, m2_sp_done, m2_amo, m2_flush, m1_st, sb_full, input logic [1:0] m2_cbo, input logic [3:0] sb_cnt,
  input logic [LMQ-1:0] q_v, q_got, input logic [2:0] dc_state, input logic [3:0] mshrs, input logic wbs, st_hit
);
  typedef enum int {
    USED, BP, F_IC, F_TLB, F_BUB, R_TRAP, R_XRET, R_FENCE, R_FA, WALK, CSR_FP, FPW,
    L_L2, L_MEM, L_USE, L_ROOM, SB_FULL, AMO_ST, AMO_LD, AMO_REF, AMO_RUN, CBO, UNC, FENCE, FENCEI, DIV, CHK,
    P_EMPTY, P_SERIAL, P_RAWI, P_RAWM, P_RAW, P_LUSE, P_MEM, P_LD2, P_ST2, P_MEM2, P_MEM3, P_BR, P_BRM, P_BR2, P_BR3, P_MUL, P_OTHER, NC } cat_t;
  string nm [NC] = '{"used", "mispredict", "I$ miss", "I-TLB miss", "fetch bubble", "after a trap or interrupt", "after xRET", "after a fence that refetches",
    "wrongly predicted non-branch", "D-TLB walk", "CSR waits for FP", "FP operand", "missed load's data: L2", "missed load's data: memory", "load or multiply: next cycle too early",
    "load: no room for its miss", "store buffer full", "atomic waits for stores", "atomic waits for loads", "atomic waits for refills, write-backs", "atomic runs", "CBO", "uncached",
    "FENCE", "FENCE.I", "divide", "load/store waits for its own check",
    "one: second not fetched", "one: first goes alone", "one: second needs a constant (LUI, LI)", "one: second needs a copy (MV)", "one: second needs the first", "one: second needs a load", "one: ALU + load/store", "one: LD + LD, neighbours, same base", "one: SD + SD, neighbours, same base", "one: other two loads/stores", "one: other + load/store",
    "one: ALU + branch or jump", "one: load/store + branch or jump", "one: both are branches", "one: other + branch or jump", "one: second is MUL/DIV", "one: second is another"};
  longint n [2][NC], cyc [2], ev [8], both, acc [2], sbm [5], sbw;
  string en [8] = '{"mispredicts", "traps", "xRET", "CSR instructions", "atomics", "SFENCE/satp/FENCE.I", "D-TLB walks", "I-TLB walks"};
  logic on; initial on = !$test$plusargs("slots_user");
  cat_t e0, e1, c0, c1, rk, c;  logic [2:0] rec_ic, rec_tlb;  logic recov;  int lt [LMQ], u, longest;
  // (.D both, no atomics)
  wire near = q_inst0[14:12] == 3'd3 && q_inst1[14:12] == 3'd3 && q_inst0[6:0] == q_inst1[6:0] && !q_inst0[3] && q_inst0[19:15] == q_inst1[19:15] &&
              (a_imm - b_imm == 64'd8 || b_imm - a_imm == 64'd8);
  wire li = q_inst0[6:0] == 7'h37 || (q_inst0[6:0] == 7'h13 && q_inst0[14:12] == 3'd0 && q_inst0[19:15] == 5'd0);
  wire mv = (q_inst0[6:0] == 7'h13 && q_inst0[31:20] == 12'd0 && q_inst0[14:12] == 3'd0 && !li) || (q_inst0[6:0] == 7'h33 && q_inst0[31:25] == 7'd0 && q_inst0[14:12] == 3'd0 && (q_inst0[19:15] == 5'd0 || q_inst0[24:20] == 5'd0));
  wire miss_ic = want && f_fault == 2'd0 && !ic_hit, miss_tlb = want && f_fault == 2'd3;

  always @(posedge clk) if (rst_n) begin
    u = priv == 2'd0 ? 1 : 0;
    if (priv == 2'd0 && commit0) on <= 1'b1;
    rec_ic <= {rec_ic[1:0], miss_ic};  rec_tlb <= {rec_tlb[1:0], miss_tlb};
    // ---- what a redirect was
    if (ex_adv || exc_q) begin
      if (trap_take || x_exc) rk = R_TRAP;
      else if (x_walk) rk = WALK;
      else if (mret_take || sret_take) rk = R_XRET;
      else if (fencei_take || sfence_take || satp_take) rk = R_FENCE;
      else if (refetch_take) rk = R_FA;
      else if (mispredict0 || mispredict1) rk = BP;
    end
    if (redirect_q) recov <= 1'b1; else if (q_valid0) recov <= 1'b0;
    // ---- what ID gives EX
    if (redirect_q) begin e0 = rk;  e1 = rk; end
    else if (!ex_hold) begin
      e0 = walking ? (x_fetch ? F_TLB : WALK) : fence_busy || icache_inv_busy ? R_FENCE :
           !q_valid0 ? ((miss_tlb || rec_tlb != 0) ? F_TLB : (miss_ic || rec_ic != 0) ? F_IC : recov ? rk : F_BUB) :
           a_load_use ? L_USE : fp_wait ? (a_csr ? CSR_FP : FPW) : F_BUB;
      e1 = !issue_a ? e0 : !q_valid1 ? P_EMPTY : a_serial ? P_SERIAL : b_raw_on_a ? (li ? P_RAWI : mv ? P_RAWM : P_RAW) : b_load_use ? P_LUSE :
           (b_mem_re || b_mem_we) ? ((a_mem_re || a_mem_we) ? (!near ? P_MEM2 : a_mem_re && b_mem_re ? P_LD2 : a_mem_we && b_mem_we ? P_ST2 : P_MEM2) : a_pipe1 ? P_MEM : P_MEM3) :
           (b_branch || b_jal || b_jalr) ? ((a_branch || a_jal || a_jalr) ? P_BR2 : (a_mem_re || a_mem_we) ? P_BRM : a_pipe1 ? P_BR : P_BR3) :
           b_muldiv ? P_MUL : P_OTHER;
    end
    // ---- the slots (e0, e1 of the cycle before: c0, c1)
    if (on) begin
      cyc[u]++;
      n[u][USED] += 64'(commit0) + 64'(commit1);
      if (commit0 && commit1) both++;
      else if (commit0) n[u][lane0_redirect ? rk : c1]++;
      else begin
        c = c0;
        if (mem_stall) c = m2_retry ? L_ROOM : (m2_sp && !m2_sp_done) ? (m2_flush ? FENCEI : m2_cbo != 0 ? CBO : !m2_amo ? UNC : sb_cnt != 0 ? AMO_ST : q_v != 0 ? AMO_LD :
                              dc_state == 0 && (mshrs != 0 || wbs) ? AMO_REF : AMO_RUN) : (m1_st && sb_full) ? SB_FULL : FENCE;
        else if (!ex0_valid) c = c0;
        else if (irq_take || x_exc) c = R_TRAP;
        else if (ex_opwait) c = L_MEM;
        else if (div_wait) c = DIV;  else if (chk_wait) c = CHK;  else if (x_walk) c = rk;
        else if (refetch_take) c = R_FA;
        if (c == L_MEM) begin longest = 0;  for (int i = 0; i < LMQ; i++) if (q_v[i] && lt[i] > longest) longest = lt[i];  acc[u] += 2; end
        else n[u][c] += 2;
        if (c == SB_FULL) begin sbm[$countones(mshrs)]++;  if (st_hit) sbw++; end
      end
      ev[0] += (mispredict0 || mispredict1);  ev[1] += trap_take;  ev[2] += (mret_take || sret_take);  ev[3] += (commit0 && ex0_csr);  ev[4] += (commit0 && ex0_amo);
      ev[5] += (sfence_take || satp_take || fencei_take);  ev[6] += (x_walk && f0 != 2'd3);  ev[7] += (x_walk && f0 == 2'd3);
    end
    // (how long the oldest miss had been under way when the wait ended)
    for (int i = 0; i < LMQ; i++) lt[i] = (q_v[i] && !q_got[i]) ? lt[i] + 1 : q_v[i] ? lt[i] : 0;
    if (!ex_opwait && !mem_stall) for (int p = 0; p < 2; p++) begin n[p][longest > SPLIT ? L_MEM : L_L2] += acc[p];  acc[p] = 0; end
    c0 = e0;  c1 = e1;
  end

  final begin
    longint t;  t = 2 * (cyc[0] + cyc[1]);
    $display("\nSLOTS cycles %0d (user mode %0d), %0d slots; both used in %0.1f%% of the cycles", cyc[0] + cyc[1], cyc[1], t, 100.0 * both / (cyc[0] + cyc[1]));
    for (int i = 0; i < NC; i++) $display("SLOT %-40s %12d %5.1f%%   kernel %5.1f%%  user %5.1f%%", nm[i], n[0][i] + n[1][i], 100.0 * (n[0][i] + n[1][i]) / t,
      100.0 * n[0][i] / (2 * cyc[0] + 1), 100.0 * n[1][i] / (2 * cyc[1] + 1));
    $display("CYCLES store buffer full with 0..4 refills: %0d %0d %0d %0d %0d; the oldest store hits: %0d", sbm[0], sbm[1], sbm[2], sbm[3], sbm[4], sbw);
    for (int e = 0; e < 8; e++) $display("EVENT %s %0d", en[e], ev[e]);
  end
endmodule

bind rv64_core slots_inorder u_slots (
  .f0 (ex0_fault), .want (u_fetch.want), .ic_hit (u_fetch.ic_hit), .f_fault (u_fetch.f_fault),
  .m2_retry (u_dmem.m2_retry), .m2_sp (u_dmem.m2_sp), .m2_sp_done (u_dmem.m2_sp_done), .m2_amo (u_dmem.m2_amo),
  .m2_flush (u_dmem.m2_flush), .m1_st (u_dmem.m1_st), .sb_full (u_dmem.sb_full), .m2_cbo (u_dmem.m2_cbo), .sb_cnt (u_dmem.sb_cnt),
  .q_v (u_dmem.q_v), .q_got (u_dmem.q_got), .dc_state (3'(u_dmem.u_dcache.state)), .mshrs (u_dmem.u_dcache.m_v), .wbs (u_dmem.u_dcache.wb_v != 0),
  .st_hit (u_dmem.u_dcache.st_hit), .*);
