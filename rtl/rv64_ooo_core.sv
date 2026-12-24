// rv64_ooo_core.sv - out-of-order RV64IMAC_Zba_Zbb_Zbs_Zicsr_Zifencei core
//                     with M/S/U modes and Sv39: a drop-in for rv64_core
//
//   IF -> [parcel buffer] -> dispatch (decode, rename, ROB, queues), 2/cycle
//      -> issue (oldest ready first, register read), 3/cycle + store data
//      -> EX: port 0 ALU + branch + MUL + DIV, port 1 ALU, port 2 memory
//      -> commit from the reorder buffer (ROB), in order, 2/cycle
//
// See docs/ooo.md for the design. In short:
// * Physical registers with a write-through register file; results are
//   written at the end of EX, so dependents of an ALU op issue back to back.
// * Branches resolve out of order in EX and restore the rename checkpoint
//   and the predictor checkpoint they were dispatched with.
// * Traps and interrupts are taken on the oldest instruction, at commit.
// * "System" instructions (CSRs, xRET, fences, illegal ones, fetch-fault
//   markers) are dispatched alone and execute when they are the oldest and
//   only instruction, so the CSR file never sees speculation.
// * Memory instructions issue when their address is ready. A load may run
//   ahead of older stores with unknown addresses; if that was wrong it is
//   fetched again when it is the oldest instruction (rv64_ooo_lsu).
//   A small table remembers such loads and makes them wait next time.
// * F and D (FPU = 1): x and f registers share the physical registers and all
//   that goes with them (f0..f31 are numbers 32..63). Arithmetic issues through
//   port 0. The flags an instruction raises wait in the ROB until it commits.

module rv64_ooo_core
  import rv64_pkg::*;
#(
  parameter logic [63:0] RESET_PC    = 64'h8000_0000,
  parameter logic [63:0] MTVEC_RESET = 64'h8000_0000,
  parameter int          BP_CKPTS    = 32,        // predictor checkpoints (fetch groups in flight)
  parameter int          ROB         = 32,        // reorder buffer entries (power of two);
                                                  // 32 + ROB physical registers
  parameter logic        FPU         = 1'b0,      // F and D (64 + ROB physical registers)
  parameter int          IC_KB       = 16,        // caches: 4 (2-way), 8 (2-way) or 16 KiB (4-way)
  parameter int          DC_KB       = 16,
  parameter int          IC_MSHRS    = 4,         // I$ refills in flight
  parameter int          IC_PF       = 2,         // I$ lines prefetched ahead
  parameter int          DPF         = 4,         // rv64_dpf: loads in equal steps fetched so many ahead (0: none)
  parameter int          IQ          = 16,        // issue queue entries
  parameter int          SQ          = 8,         // store queue (power of two)
  parameter int          LMQ         = 8,         // load-miss queue
  parameter int          MSHRS       = 4,         // D$ misses in flight
  parameter int          RCK         = 8,         // rename checkpoints
  parameter int          DPW         = 8          // load-wait predictor: 2**DPW bits
)(
  input  logic        clk,
  input  logic        rst_n,

  // AXI4 master
  output logic [3:0]  m_axi_awid,
  output logic [31:0] m_axi_awaddr,
  output logic [7:0]  m_axi_awlen,
  output logic [2:0]  m_axi_awsize,
  output logic [1:0]  m_axi_awburst,
  output logic [3:0]  m_axi_awcache,
  output logic [2:0]  m_axi_awprot,
  output logic        m_axi_awvalid,
  input  logic        m_axi_awready,
  output logic [63:0] m_axi_wdata,
  output logic [7:0]  m_axi_wstrb,
  output logic        m_axi_wlast,
  output logic        m_axi_wvalid,
  input  logic        m_axi_wready,
  input  logic [3:0]  m_axi_bid,
  input  logic [1:0]  m_axi_bresp,
  input  logic        m_axi_bvalid,
  output logic        m_axi_bready,
  output logic [3:0]  m_axi_arid,
  output logic [31:0] m_axi_araddr,
  output logic [7:0]  m_axi_arlen,
  output logic [2:0]  m_axi_arsize,
  output logic [1:0]  m_axi_arburst,
  output logic [3:0]  m_axi_arcache,
  output logic [2:0]  m_axi_arprot,
  output logic        m_axi_arvalid,
  input  logic        m_axi_arready,
  input  logic [3:0]  m_axi_rid,
  input  logic [63:0] m_axi_rdata,
  input  logic [1:0]  m_axi_rresp,
  input  logic        m_axi_rlast,
  input  logic        m_axi_rvalid,
  output logic        m_axi_rready,

  // Status / debug: up to two commits per cycle, lane 0 older
  output logic        retire_valid,
  output logic        retire_valid1,
  output logic [63:0] retire_pc,
  output logic [31:0] retire_inst,
  output logic        retire_we,
  output logic [5:0]  retire_rd,      // [5]: an f register
  output logic [4:0]  retire_fflags,  // FP flags it raised
  output logic [63:0] retire_wdata,
  output logic        retire_st,     // wrote memory
  output logic [31:0] retire_st_addr,
  output logic [7:0]  retire_st_be,
  output logic [63:0] retire_st_data,
  output logic [63:0] retire_pc1,
  output logic [31:0] retire_inst1,
  output logic        retire_we1,
  output logic [5:0]  retire_rd1,
  output logic [4:0]  retire_fflags1,
  output logic [63:0] retire_wdata1,
  output logic        retire_st1,
  output logic [31:0] retire_st_addr1,
  output logic [7:0]  retire_st_be1,
  output logic [63:0] retire_st_data1,
  output logic        trap_valid,
  output logic [63:0] trap_cause,
  output logic [63:0] trap_pc,
  output logic [31:0] trap_instret,
  output logic        bp_mispredict,

  input  logic        irq_software,
  input  logic        irq_timer,
  input  logic        irq_external,     // to machine mode
  input  logic        irq_external_s,   // to supervisor mode (mip.SEIP)
  input  logic [63:0] mtime
);

  localparam int CK_IW = $clog2(BP_CKPTS);
  localparam int SW    = $clog2(SQ);
  localparam int KW    = $clog2(RCK);
  localparam int MW    = $clog2(MSHRS);
  localparam int RW    = $clog2(ROB);            // ROB number
  localparam int NA    = FPU ? 64 : 32;          // architectural registers
  localparam int AW    = $clog2(NA);
  localparam int PW    = $clog2(NA + ROB);       // physical register number
  localparam int IXW   = $clog2(IQ);             // issue-queue entry
  localparam int NWK   = 7;                      // wakeup tags

  // ===========================================================================
  // Global control
  // ===========================================================================
  logic        kill;                             // branch mispredict (EX)
  logic [RW-1:0]  kill_rob;
  logic        flush;                            // squash everything uncommitted
  logic        redirect;                         // fetch restarts at ...
  logic [63:0] redirect_pc;
  logic [RW:0]  rob_head, rob_tail;               // wrap bit + index
  logic [RW-1:0]  h0, h1;
  logic        head_valid, head1_valid;
  assign h0          = rob_head[RW-1:0];
  assign h1          = h0 + 1'b1;
  assign head_valid  = (rob_head != rob_tail);
  assign head1_valid = head_valid && (rob_head + 1'b1 != rob_tail);

  logic [1:0]  priv, mpp, d_priv;
  logic        mprv, sum, mxr, tvm, tw, tsr, sv39, itrans, dtrans, tlb_flush;
  logic        tlb_flush_pg;                     // only one page: SFENCE.VMA with an address
  logic [26:0] tlb_flush_vpn;
  logic [43:0] satp_ppn;
  assign d_priv = mprv ? mpp : priv;
  assign itrans = sv39 && priv != PRV_M;
  assign dtrans = sv39 && d_priv != PRV_M;

  logic [63:0] bus_rdata;

  // ===========================================================================
  // Fetch
  // ===========================================================================
  // (n_*: what fetch offers. Decoded and registered it is q_* and d_*)
  logic [1:0]        n_valid, n_c, n_pt, n_pthi, n_after, n_refetch, pop;
  logic [1:0][1:0]   n_fault;
  logic [1:0][63:0]  n_pc, n_ptgt;
  logic [1:0][31:0]  n_inst;
  logic [1:0][15:0]  n_raw;
  logic [1:0][CK_IW-1:0] n_ck;
  logic [63:0]       n_ftval, n_ptgt0;
  // Slot 1 never holds a marker
  assign n_refetch[1] = 1'b0;
  assign n_fault[1]   = 2'd0;
  assign n_ptgt[0]    = (n_fault[0] != 2'd0) ? n_ftval : n_ptgt0;     // (a fault marker has no target)

  logic              bp_upd_valid, bp_kill_valid, bp_rec_after, bp_rec_apply, bp_rel_valid;
  logic [63:0]       bp_kill_pc;
  logic [CK_IW-1:0]  bp_rec_ck, bp_rel_ck;
  logic              icache_inv, icache_inv_busy, icache_miss, dcache_miss;
  // Caches: a way is at most 4 KiB, the page offset
  localparam int IC_SETS = (IC_KB == 4) ? 64 : 128, IC_WAYS = IC_KB * 32 / IC_SETS;
  localparam int DC_SETS = (DC_KB == 4) ? 64 : 128, DC_WAYS = DC_KB * 32 / DC_SETS;
  localparam int IMW     = $clog2(IC_MSHRS);

  logic [IC_MSHRS-1:0]       ic_req, ic_sent;
  logic [IC_MSHRS-1:0][31:0] ic_addr;
  logic              ic_rvalid;
  logic [IMW-1:0]    ic_rid;
  logic [1:0]        ic_rbeat;
  logic              itlb_fill;
  logic [26:0]       fill_vpn;
  logic [1:0]        fill_level;
  logic [19:0]       fill_ppn;
  logic [4:0]        fill_perm;

  // EX port 0
  logic              x0_v, x0_branch, x0_jal, x0_jalr, x0_c, x0_after;
  logic [63:0]       x0_pc, x0_target;
  logic              x0_taken;
  logic [4:0]        x0_rd, x0_rs1;              // architectural (call / return hints)
  logic [CK_IW-1:0]  x0_ck;
  // The cycle after it: a resolved branch or jump. A mispredict acts and the predictor learns
  // from here, so that EX ends in a register
  logic              y0_v, y0_miss, y0_branch, y0_jal, y0_jalr, y0_c, y0_after, y0_taken;
  logic [63:0]       y0_pc, y0_target, y0_next;
  logic [4:0]        y0_rd, y0_rs1;
  logic [CK_IW-1:0]  y0_ck;
  logic [RW-1:0]     y0_rob;
  logic [SW:0]       y0_sq;
  logic [KW-1:0]     y0_rck;

  rv64_fetch #(.RESET_PC(RESET_PC), .BP_CKPTS(BP_CKPTS), .FPU(FPU),
               .IC_SETS(IC_SETS), .IC_WAYS(IC_WAYS), .IC_MSHRS(IC_MSHRS), .IC_PF(IC_PF)) u_fetch (
    .clk               (clk),
    .rst_n             (rst_n),
    .redirect          (redirect),
    .redirect_pc       (redirect_pc),
    .block             (icache_inv_busy),
    .pop               (pop),
    .itrans            (itrans),
    .priv              (priv),
    .itlb_flush        (tlb_flush),
    .itlb_flush_pg     (tlb_flush_pg),
    .itlb_flush_vpn    (tlb_flush_vpn),
    .itlb_fill         (itlb_fill),
    .itlb_fill_vpn     (fill_vpn),
    .itlb_fill_level   (fill_level),
    .itlb_fill_ppn     (fill_ppn),
    .itlb_fill_perm    (fill_perm),
    .q_valid0          (n_valid[0]),
    .q_pc0             (n_pc[0]),
    .q_inst0           (n_inst[0]),
    .q_c0              (n_c[0]),
    .q_raw0            (n_raw[0]),
    .q_pt0             (n_pt[0]),
    .q_pthi0           (n_pthi[0]),
    .q_ptgt0           (n_ptgt0),
    .q_ck0             (n_ck[0]),
    .q_after0          (n_after[0]),
    .q_refetch0        (n_refetch[0]),
    .q_fault0          (n_fault[0]),
    .q_ftval0          (n_ftval),
    .q_valid1          (n_valid[1]),
    .q_pc1             (n_pc[1]),
    .q_inst1           (n_inst[1]),
    .q_c1              (n_c[1]),
    .q_raw1            (n_raw[1]),
    .q_pt1             (n_pt[1]),
    .q_pthi1           (n_pthi[1]),
    .q_ptgt1           (n_ptgt[1]),
    .q_ck1             (n_ck[1]),
    .q_after1          (n_after[1]),
    .rec_ck            (bp_rec_ck),
    .rec_after         (bp_rec_after),
    .rec_apply         (bp_rec_apply),
    .rel_valid         (bp_rel_valid),
    .rel_ck            (bp_rel_ck),
    .upd_valid         (bp_upd_valid),
    .upd_pc            (y0_pc),
    .upd_c             (y0_c),
    .upd_branch        (y0_branch),
    .upd_jal           (y0_jal),
    .upd_jalr          (y0_jalr),
    .upd_taken         (y0_taken),
    .upd_target        (y0_target),
    .upd_rd            (y0_rd),
    .upd_rs1           (y0_rs1),
    .upd_ck            (y0_ck),
    .kill_valid        (bp_kill_valid),
    .kill_pc           (bp_kill_pc),
    .icache_invalidate (icache_inv),
    .icache_inv_busy   (icache_inv_busy),
    .icache_miss       (icache_miss),
    .bus_req           (ic_req),
    .bus_addr          (ic_addr),
    .bus_sent          (ic_sent),
    .bus_rvalid        (ic_rvalid),
    .bus_rid           (ic_rid),
    .bus_rbeat         (ic_rbeat),
    .bus_rdata         (bus_rdata)
  );

  // ===========================================================================
  // Decode, up to a register with two slots. Dispatch takes from there
  // ===========================================================================
  logic [1:0][7:0]  n_aluop, d_aluop;
  logic [1:0][1:0]  n_src_a, d_src_a;
  logic [1:0]       n_src_b, n_reg_we, n_mem_re, n_mem_we, n_branch, n_jal, n_jalr, n_muldiv;
  logic [1:0]       d_src_b, d_reg_we, d_mem_re, d_mem_we, d_branch, d_jal, d_jalr, d_muldiv;
  logic [1:0]       n_word, n_csr, n_ecall, n_ebreak, n_mret, n_sret, n_wfi, n_sfence, n_fencei;
  logic [1:0]       d_word, d_csr, d_ecall, d_ebreak, d_mret, d_sret, d_wfi, d_sfence, d_fencei;
  logic [1:0]       n_amo, n_cbo, n_fence, n_u1, n_u2, n_ill, n_link;
  logic [1:0]       d_amo, d_cbo, d_fence, d_illegal, d_ill, d_link;
  logic [1:0]       n_fp, n_fdiv, n_fsqrt, n_fdbl, n_fwe, n_frm, n_fst;
  logic [1:0]       d_fp, d_fdiv, d_fsqrt, d_fdbl, d_fwe, d_frm, d_fst;
  logic [1:0][4:0]  n_fop, d_fop;
  logic [1:0][2:0]  n_fuse;
  logic [1:0][31:0] n_imm32, d_imm32;
  logic [1:0][AW-1:0] n_ard, n_rs1, n_rs2, n_rs3, d_ard, d_rs1, d_rs2, d_rs3;      // x and f registers
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0][63:0] n_imm;                       // (sign-extended again on use)
  /* verilator lint_on UNUSEDSIGNAL */

  localparam int DW = 64 + 64 + 32 + 16 + CK_IW + 7 + 8 + 2 + 24 + 5 + 5 + 32 + 4 * AW;
  logic [1:0]         q_valid, q_c, q_pt, q_pthi, q_after, q_refetch, fire, room;
  logic [1:0][1:0]    q_fault;
  logic [1:0][63:0]   q_pc, q_ptgt;
  logic [1:0][31:0]   q_inst;
  logic [1:0][15:0]   q_raw;
  logic [1:0][CK_IW-1:0] q_ck;
  logic [1:0][DW-1:0] n_all, q_all;
  logic               q_free0, q_free1;          // empty, or leaves in this cycle
  for (genvar g = 0; g < 2; g++) begin : g_dec
    logic [2:0] fmt;
    logic [1:0] wb_sel;
    /* verilator lint_off UNUSEDSIGNAL */
    logic       pipe1;
    /* verilator lint_on UNUSEDSIGNAL */
    rv64_decoder #(.FPU(FPU)) u_dec (
      .fp_arith (n_fp[g]), .fp_op (n_fop[g]), .fp_div (n_fdiv[g]), .fp_sqrt (n_fsqrt[g]),
      .fp_dbl (n_fdbl[g]), .fp_we (n_fwe[g]), .fp_use (n_fuse[g]), .fp_rm (n_frm[g]),
      .inst (n_inst[g]), .alu_op (n_aluop[g]), .src_a (n_src_a[g]), .src_b (n_src_b[g]),
      .imm_fmt (fmt), .reg_we (n_reg_we[g]), .wb_sel (wb_sel), .mem_re (n_mem_re[g]),
      .mem_we (n_mem_we[g]), .branch (n_branch[g]), .jal (n_jal[g]), .jalr (n_jalr[g]),
      .muldiv (n_muldiv[g]), .word (n_word[g]), .csr (n_csr[g]), .ecall (n_ecall[g]),
      .ebreak (n_ebreak[g]), .mret (n_mret[g]), .sret (n_sret[g]), .wfi (n_wfi[g]),
      .sfence (n_sfence[g]), .fencei (n_fencei[g]), .amo (n_amo[g]), .cbo (n_cbo[g]), .fence (n_fence[g]),
      .uses_rs1 (n_u1[g]),
      .uses_rs2 (n_u2[g]), .pipe1_ok (pipe1), .illegal (n_ill[g])
    );
    rv64_imm_gen u_imm (.inst (n_inst[g]), .fmt (fmt), .imm (n_imm[g]));
    assign n_imm32[g] = n_imm[g][31:0];
    assign n_link[g] = (wb_sel == WB_PC4);
    assign n_fst[g]  = n_fp[g] || n_fwe[g] || n_fuse[g][1];                // illegal while FS is off
    // Register numbers: x0 where there is none, f registers from 32 on
    assign n_ard[g]  = AW'({n_fwe[g], n_inst[g][11:7]});
    assign n_rs1[g]  = AW'(n_fuse[g][0] ? {1'b1, n_inst[g][19:15]} : n_u1[g] ? {1'b0, n_inst[g][19:15]} : 6'd0);
    assign n_rs2[g]  = AW'(n_fuse[g][1] ? {1'b1, n_inst[g][24:20]} : n_u2[g] ? {1'b0, n_inst[g][24:20]} : 6'd0);
    assign n_rs3[g]  = AW'(n_fuse[g][2] ? {1'b1, n_inst[g][31:27]} : 6'd0);

    // Both lists in the same order
    assign n_all[g] = {
      n_pc[g], n_ptgt[g], n_inst[g], n_raw[g], n_ck[g],
      n_c[g], n_pt[g], n_pthi[g], n_after[g], n_refetch[g], n_fault[g],
      n_aluop[g], n_src_a[g],
      n_src_b[g], n_reg_we[g], n_mem_re[g], n_mem_we[g], n_branch[g], n_jal[g], n_jalr[g], n_muldiv[g],
      n_word[g], n_csr[g], n_ecall[g], n_ebreak[g], n_mret[g], n_sret[g], n_wfi[g], n_sfence[g], n_fencei[g],
      n_amo[g], n_cbo[g], n_fence[g], n_ill[g], n_link[g], n_fst[g], n_frm[g],
      n_fp[g], n_fdiv[g], n_fsqrt[g], n_fdbl[g], n_fwe[g],
      n_fop[g], n_imm32[g], n_ard[g], n_rs1[g], n_rs2[g], n_rs3[g]};
    assign {
      q_pc[g], q_ptgt[g], q_inst[g], q_raw[g], q_ck[g],
      q_c[g], q_pt[g], q_pthi[g], q_after[g], q_refetch[g], q_fault[g],
      d_aluop[g], d_src_a[g],
      d_src_b[g], d_reg_we[g], d_mem_re[g], d_mem_we[g], d_branch[g], d_jal[g], d_jalr[g], d_muldiv[g],
      d_word[g], d_csr[g], d_ecall[g], d_ebreak[g], d_mret[g], d_sret[g], d_wfi[g], d_sfence[g], d_fencei[g],
      d_amo[g], d_cbo[g], d_fence[g], d_ill[g], d_link[g], d_fst[g], d_frm[g],
      d_fp[g], d_fdiv[g], d_fsqrt[g], d_fdbl[g], d_fwe[g],
      d_fop[g], d_imm32[g], d_ard[g], d_rs1[g], d_rs2[g], d_rs3[g]} = q_all[g];
  end

  // What stays moves up to slot 0, what fetch offers fills the rest
  assign q_free0 = !q_valid[0] || room[0];
  assign q_free1 = !q_valid[1] || room[1];
  assign pop     = (q_free0 && q_free1) ? {n_valid[1], n_valid[0] && !n_valid[1]} :
                   (q_free0 || q_free1) ? {1'b0, n_valid[0]} : 2'd0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        q_valid <= 2'b00;
    else if (redirect) q_valid <= 2'b00;
    else if (q_free0)  q_valid <= q_free1 ? n_valid : {n_valid[0], 1'b1};
    else if (q_free1)  q_valid <= {n_valid[0], 1'b1};
  end
  always_ff @(posedge clk) begin                 // no reset: guarded by q_valid
    if (q_free0) q_all[0] <= q_free1 ? n_all[0] : q_all[1];
    if (q_free1 || q_free0) q_all[1] <= (q_free0 && q_free1) ? n_all[1] : n_all[0];
  end

  // ===========================================================================
  // Dispatch: legality, and what each instruction needs
  // ===========================================================================
  logic             pbmte, cbo_inval_ok, cbo_cf_ok, cbo_inval_flush;
  logic [1:0]       d_cf, d_st, d_sys, d_rdwe, d_fbad, d_box;
  logic [1:0][1:0]  d_cls;
  logic [1:0][4:0]  d_rd;
  logic             fs_off;
  logic [2:0]       frm;
  for (genvar g = 0; g < 2; g++) begin : g_need
    assign d_rd[g]   = q_inst[g][11:7];
    // FS and frm only change by CSR instructions, which go alone: what they are
    // at dispatch is what they are when this instruction commits
    assign d_fbad[g]    = (d_fst[g] && fs_off) ||
                          (d_frm[g] && q_inst[g][14:12] == 3'd7 && frm[2] && frm[1:0] != 2'b00);
    // (the same goes for the CSRs that allow CBOs)
    assign d_illegal[g] = d_ill[g] || d_fbad[g] ||
                          (d_cbo[g] && !(q_inst[g][21:20] == 2'd0 ? cbo_inval_ok : cbo_cf_ok));
    assign d_box[g]     = d_fwe[g] && d_mem_re[g] && !q_inst[g][12];        // FLW
    assign d_cf[g]   = d_branch[g] || d_jal[g] || d_jalr[g];
    assign d_st[g]   = d_mem_we[g] && !d_amo[g] && !d_fbad[g];                  // takes a store-queue entry
    assign d_rdwe[g] = ((d_reg_we[g] && (d_rd[g] != 5'd0)) || d_fwe[g]) && !d_fbad[g];
    assign d_cls[g]  = (d_mem_re[g] || d_mem_we[g] || d_fence[g]) ? 2'd2 : (d_cf[g] || d_muldiv[g] || d_fp[g]) ? 2'd1 : 2'd0;
    assign d_sys[g]  = d_csr[g] || d_ecall[g] || d_ebreak[g] || d_mret[g] || d_sret[g] || d_wfi[g] ||
                       d_sfence[g] || d_fencei[g] || d_illegal[g] || q_refetch[g] || (q_fault[g] != 2'd0);
  end

  // ===========================================================================
  // Dispatch: what goes this cycle
  // ===========================================================================
  logic [1:0]  iq_space;
  logic [RW:0]  rob_free, preg_free;
  logic [SW:0] sq_free, sq_tail;
  logic        sy_v;                             // a system instruction is in flight
  logic        ck_free_v;
  logic [KW-1:0] ck_free;
  logic [RCK-1:0] ck_v;                          // rename checkpoints in use
  logic [RCK-1:0][RW-1:0] ck_rob;
  assign rob_free = (RW+1)'(ROB) - (rob_tail - rob_head);

  always_comb begin
    ck_free_v = 1'b0;
    ck_free   = '0;
    for (int i = RCK - 1; i >= 0; i--)
      if (!ck_v[i]) begin ck_free_v = 1'b1; ck_free = KW'(i); end
  end

  // (a redirect comes late, and the decode register needn't know: it is emptied anyway)
  assign fire    = room & {2{!redirect}};
  assign room[0] = q_valid[0] && !sy_v && (rob_free != '0) &&
                   (d_sys[0] || iq_space != 2'd0) &&
                   (!d_rdwe[0] || preg_free != '0) &&
                   (!d_st[0]   || sq_free != '0) &&
                   (!d_cf[0]   || ck_free_v);
  // The second one only together with the first, and never next to a system
  // instruction. One checkpoint per cycle.
  assign room[1] = room[0] && !d_sys[0] && q_valid[1] && !d_sys[1] && (rob_free >= (RW+1)'(2)) &&
                   (iq_space == 2'd2) &&
                   (preg_free >= (RW+1)'(d_rdwe[0]) + (RW+1)'(d_rdwe[1])) &&
                   (sq_free >= (SW+1)'(d_st[0]) + (SW+1)'(d_st[1])) &&
                   !(d_cf[0] && d_cf[1]) && (!d_cf[1] || ck_free_v);

  logic [1:0][RW-1:0] d_rob;
  assign d_rob[0] = rob_tail[RW-1:0];
  assign d_rob[1] = rob_tail[RW-1:0] + 1'b1;

  // Load-wait predictor: loads that once read ahead of an older store to the
  // same address, by PC. All forgotten every 32768 cycles.
  logic [2**DPW-1:0] lw_tab;
  logic [14:0]       lw_cnt;
  logic [1:0]        d_wait;
  logic [DPW-1:0]    lw_set;
  logic              rp_take;                    // the oldest instruction is such a load
  for (genvar g = 0; g < 2; g++) begin : g_wait
    logic [DPW-1:0] ix;
    assign ix        = q_pc[g][DPW:1];
    assign d_wait[g] = lw_tab[ix];
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lw_tab <= '0;
      lw_cnt <= 15'd0;
    end else begin
      lw_cnt <= lw_cnt + 15'd1;
      if (lw_cnt == '1) lw_tab         <= '0;
      if (rp_take)      lw_tab[lw_set] <= 1'b1;
    end
  end

  // ===========================================================================
  // Rename
  // ===========================================================================
  logic [1:0][PW-1:0] d_s1, d_s2, d_s3, d_new, d_old;
  logic [2:0]      dep;
  logic            ck_save, ck_slot;
  logic [1:0]      c_we, commit;
  logic [1:0][AW-1:0] c_rd;
  logic [1:0][PW-1:0] c_new, c_old;
  logic [KW-1:0]   x0_rck;
  assign ck_slot = !d_cf[0];
  assign ck_save = (fire[0] && d_cf[0]) || (fire[1] && d_cf[1]);

  rv64_ooo_rename #(.ROB(ROB), .NA(NA), .RCK(RCK)) u_rename (
    .clk      (clk),
    .rst_n    (rst_n),
    .fire     (fire),
    .rd_we    (d_rdwe),
    .rd       (d_ard),
    .rs1      (d_rs1),
    .rs2      (d_rs2),
    .rs3      (d_rs3),
    .rs1_p    (d_s1),
    .rs2_p    (d_s2),
    .rs3_p    (d_s3),
    .rd_p     (d_new),
    .old_p    (d_old),
    .src1_dep (dep),
    .free_cnt (preg_free),
    .ck_save  (ck_save),
    .ck_slot  (ck_slot),
    .ck_id    (ck_free),
    .restore  (kill),
    .rs_id    (y0_rck),
    .flush    (flush),
    .c_we     (c_we),
    .c_rd     (c_rd),
    .c_new    (c_new),
    .c_old    (c_old)
  );

  // Ready table. A wakeup reaches it one cycle later, so dispatch looks at the tags of this
  // cycle and the last one, too. (No register is handed out again that soon.)
  logic [NA+ROB-1:0]          prdy;
  logic [NWK-1:0]       wk_v, wq_v;
  logic [NWK-1:0][PW-1:0]  wk_tag, wq_tag;
  logic [1:0]           d_r1, d_r2, d_r3;
  for (genvar g = 0; g < 2; g++) begin : g_rdy
    logic [NWK-1:0] m1, m2, m3;
    for (genvar w = 0; w < NWK; w++) begin : g_w
      assign m1[w] = (wk_v[w] && wk_tag[w] == d_s1[g]) || (wq_v[w] && wq_tag[w] == d_s1[g]);
      assign m2[w] = (wk_v[w] && wk_tag[w] == d_s2[g]) || (wq_v[w] && wq_tag[w] == d_s2[g]);
      assign m3[w] = (wk_v[w] && wk_tag[w] == d_s3[g]) || (wq_v[w] && wq_tag[w] == d_s3[g]);
    end
    // slot 1's sources may be slot 0's result, just allocated
    assign d_r1[g] = (prdy[d_s1[g]] || m1 != '0) && !(g == 1 && dep[0]);
    assign d_r2[g] = (prdy[d_s2[g]] || m2 != '0) && !(g == 1 && dep[1]);
    assign d_r3[g] = (prdy[d_s3[g]] || m3 != '0) && !(g == 1 && dep[2]);
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prdy <= '1;  wq_v <= '0;  wq_tag <= '0;
    end else begin
      wq_v   <= wk_v;
      wq_tag <= wk_tag;
      for (int w = 0; w < NWK; w++) if (wq_v[w]) prdy[wq_tag[w]] <= 1'b1;
      for (int s = 0; s < 2; s++)   if (fire[s] && d_rdwe[s]) prdy[d_new[s]] <= 1'b0;
    end
  end

  // Checkpoint bookkeeping
  logic [RCK-1:0] ck_young;
  logic [RW-1:0]     kill_age;
  logic           x0_cf;
  assign kill_age = kill_rob - h0;
  for (genvar g = 0; g < RCK; g++) begin : g_cky
    logic [RW-1:0] age;
    assign age         = ck_rob[g] - h0;
    assign ck_young[g] = kill && (age > kill_age);
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ck_v   <= '0;
      ck_rob <= '0;
    end else if (flush) begin
      ck_v <= '0;
    end else begin
      ck_v <= ck_v & ~ck_young;
      if (y0_v) ck_v[y0_rck] <= 1'b0;                    // resolved
      for (int i = 0; i < RCK; i++)              // (an index into 5-bit elements would be a multiplication)
        if (ck_save && ck_free == KW'(i)) begin
          ck_v[i]   <= 1'b1;
          ck_rob[i] <= ck_slot ? d_rob[1] : d_rob[0];
        end
    end
  end

  // ===========================================================================
  // Reorder buffer and payload, by ROB number
  // ===========================================================================
  // Commit side
  logic [RW-1:0]    lk_rob;                      // the load in the D$ lookup
  logic [63:0]      rb_pc   [ROB];
  logic [31:0]      rb_raw  [ROB];
  logic [2*PW+AW-1:0]   rb_reg  [ROB];                // {rd, new, old}
  logic [4:0]           rb_fl   [ROB];                // FP flags raised
  logic [CK_IW:0]   rb_ck   [ROB];                // {after, predictor checkpoint}
  logic [ROB-1:0]      rb_done, rb_we, rb_st, rb_amo, rb_sys;
  logic [ROB-1:0]      rb_fa;                       // flush after commit: wrongly predicted taken
  logic [ROB-1:0]      rb_c, rb_pthi;
  logic [ROB-1:0]      rb_fp;                       // FP arithmetic: rb_fl counts
  logic [ROB-1:0]      rb_rp, viol;                 // load that read too early: run again
  // Issue side
  logic [31:0]      pl_imm  [ROB];                // sign-extended on use
  logic [63:0]      pl_ptgt [ROB];
  logic [31:0]      pl_ctl  [ROB];
  logic [SW+KW:0]   pl_pos  [ROB];                // {store-queue tail, rename checkpoint}
  logic [9:0]       pl_arch [ROB];                // {rs1, rd}: branch training hints
  logic [ROB-1:0]      pl_box;                      // FLW
  logic [8:0]       pl_fp   [ROB];                // {fp, fdiv, fsqrt, double, op}

  logic [1:0][31:0] d_ctl;
  logic [1:0][1:0]  d_cbop;                       // CBO: {write back, invalidate}
  logic [1:0][SW:0] d_sqpos;
  assign d_sqpos[0] = sq_tail;
  assign d_sqpos[1] = sq_tail + (SW+1)'(d_st[0]);
  logic [1:0][31:0] d_raw;
  logic [1:0][9:0]  d_arch;
  logic [1:0][2:0]  d_kind;                       // port 0 may have to wait: {FP divide, MUL, DIV}
  logic [1:0]       d_fast;                       // result one cycle after issue
  logic [1:0][8:0]  d_fpc;
  for (genvar g = 0; g < 2; g++) begin : g_ctl
    assign d_raw[g]   = q_c[g] ? {16'b0, q_raw[g]} : q_inst[g];
    assign d_arch[g]  = {q_inst[g][19:15], d_rd[g]};
    assign d_kind[g]  = {d_fdiv[g], d_muldiv[g] && !q_inst[g][14], d_muldiv[g] && q_inst[g][14]};
    assign d_fast[g]  = d_rdwe[g] && !d_kind[g][0] && !d_kind[g][1] && !d_fp[g];
    assign d_fpc[g]   = {d_fp[g], d_fdiv[g], d_fsqrt[g], d_fdbl[g], d_fop[g]};
    assign d_cbop[g]  = !d_cbo[g] ? 2'b00 : {q_inst[g][21:20] != 2'd0 || cbo_inval_flush, q_inst[g][21:20] != 2'd1};
    // {cbo, fence, amo_op, amo or fence, we, funct3, word, div, mul, link, jalr, jal, branch, pt, src_b, src_a, alu_op}
    assign d_ctl[g] = {d_cbop[g], d_fence[g], q_inst[g][31:27], d_amo[g] || d_fence[g], d_mem_we[g], q_inst[g][14:12], d_word[g],
                       d_muldiv[g] &&  q_inst[g][14], d_muldiv[g] && !q_inst[g][14], d_link[g],
                       d_jalr[g], d_jal[g], d_branch[g], q_pt[g], d_src_b[g], d_src_a[g], d_aluop[g]};
  end

  always_ff @(posedge clk) begin                  // no reset: guarded by the pointers
    for (int s = 0; s < 2; s++) begin
      if (fire[s]) begin
        rb_pc[d_rob[s]]   <= q_pc[s];
        rb_raw[d_rob[s]]  <= d_raw[s];
        rb_reg[d_rob[s]]  <= {d_ard[s], d_new[s], d_old[s]};
        pl_fp[d_rob[s]]   <= d_fpc[s];
        rb_ck[d_rob[s]]   <= {q_after[s], q_ck[s]};
        pl_imm[d_rob[s]]  <= d_imm32[s];
        pl_ptgt[d_rob[s]] <= q_ptgt[s];
        pl_ctl[d_rob[s]]  <= d_ctl[s];
        pl_pos[d_rob[s]]  <= {d_sqpos[s], ck_free};
        pl_arch[d_rob[s]] <= d_arch[s];
      end
    end
  end

  // Completions
  logic        x1_v, mu_v, dv_fin, wbm_v, ag_done, sd_done, fp_v, fd_fin, x0_wr;
  logic [RW-1:0]  fp_rob, fd_rob;
  logic [RW-1:0]  x0_rob, x1_rob, mu_rob, dv_rob, wbm_rob, ag_rob, sd_rob;
  logic        x0_mul, x0_div;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rob_head <= '0;  rob_tail <= '0;
      rb_done <= '0;  rb_we <= '0;  rb_st <= '0;  rb_amo <= '0;  rb_sys <= '0;  rb_fa <= '0;
      rb_c <= '0;  rb_pthi <= '0;  rb_rp <= '0;
      rb_fp <= '0;  pl_box <= '0;
    end else begin
      rb_rp <= rb_rp | viol;
      if (x0_wr && !x0_cf)            rb_done[x0_rob]  <= 1'b1;
      if (y0_v)                       rb_done[y0_rob]  <= 1'b1;    // (nothing behind it commits earlier)
      if (fp_v)                       rb_done[fp_rob]  <= 1'b1;
      if (fd_fin)                     rb_done[fd_rob]  <= 1'b1;
      if (x1_v)                       rb_done[x1_rob]  <= 1'b1;
      if (mu_v)                       rb_done[mu_rob]  <= 1'b1;
      if (dv_fin)                     rb_done[dv_rob]  <= 1'b1;
      if (wbm_v)                      rb_done[wbm_rob] <= 1'b1;
      if (ag_done)                    rb_done[ag_rob]  <= 1'b1;
      if (sd_done)                    rb_done[sd_rob]  <= 1'b1;
      for (int s = 0; s < 2; s++) begin
        if (fire[s]) begin
          rb_done[d_rob[s]] <= 1'b0;
          rb_rp[d_rob[s]]   <= 1'b0;
          rb_we[d_rob[s]]   <= d_rdwe[s];
          rb_st[d_rob[s]]   <= d_st[s] && !d_sys[s];
          rb_amo[d_rob[s]]  <= d_amo[s] || d_fence[s];
          rb_sys[d_rob[s]]  <= d_sys[s];
          rb_fa[d_rob[s]]   <= q_pt[s] && !d_cf[s] && !d_sys[s];
          rb_c[d_rob[s]]    <= q_c[s];
          rb_pthi[d_rob[s]] <= q_pthi[s];
          pl_box[d_rob[s]]  <= d_box[s];
          rb_fp[d_rob[s]]   <= d_fp[s];
        end
      end
      rob_head <= rob_head + (RW+1)'(commit[0]) + (RW+1)'(commit[1]);
      if (flush)     rob_tail <= rob_head;       // (nothing commits in the same cycle)
      else if (kill) rob_tail <= rob_head + {1'b0, kill_age} + 1'b1;
      else           rob_tail <= rob_tail + (RW+1)'(fire[0]) + (RW+1)'(fire[1]);
    end
  end

  // ===========================================================================
  // Issue
  // ===========================================================================
  /* verilator lint_off UNUSEDSIGNAL */          // (port 3 has one source, no result)
  logic [3:0]      i_v, i_s1_ld, i_s2_ld;
  logic [3:0][RW-1:0] i_rob;
  logic [3:0][PW-1:0] i_s1, i_s2, i_d;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [IXW-1:0]  i_ix, ag_ix, lk_ix;
  logic            iq_ag_done, iq_ag_retry, iq_lk_done, iq_lk_retry, iq_st_data, old_v;
  logic [RW-1:0]   old_rob;
  logic            div_ok, mem_ok, lk_hit, fdiv_ok, mul_ok, i_s3_ld;
  logic [PW-1:0]   i_s3;
  logic            ln_go, ln_hold;
  logic [PW-1:0]   ln_tag;
  logic [1:0]      i_wk;
  logic [PW-1:0]      lk_tag;
  logic [63:0]     ld_val;                       // load align stage: EX bypass

  rv64_ooo_iq #(.ROB(ROB), .NA(NA), .ENTRIES(IQ), .NWK(NWK-1)) u_iq (
    .clk       (clk),
    .rst_n     (rst_n),
    .rob_head  (h0),
    .d_valid   ({fire[1], fire[0] && !d_sys[0]}),
    .d_rob     (d_rob),
    .d_cls     (d_cls),
    .d_kind    (d_kind),
    .d_fast    (d_fast),
    .d_st      (d_st),
    .d_amo     (d_amo | d_fence),
    .d_wait    (d_wait),
    .d_s1      (d_s1),
    .d_s2      (d_s2),
    .d_s3      (d_s3),
    .d_r1      (d_r1),
    .d_r2      (d_r2),
    .d_r3      (d_r3),
    .d_d       (d_new),
    .space     (iq_space),
    .wk_v      (wk_v[NWK-2:0]),                  // (all but load hits: it knows those)
    .wk_tag    (wk_tag[NWK-2:0]),
    .ld_tag    (lk_tag),
    .ln_go     (ln_go),
    .ln_tag    (ln_tag),
    .ln_hold   (ln_hold),
    .ld_hit    (lk_hit),
    .p0_wait   ({!fdiv_ok, !mul_ok, !div_ok}),
    .i_wk      (i_wk),
    .mem_ok    (mem_ok),
    .i_valid   (i_v),
    .i_rob     (i_rob),
    .i_s1      (i_s1),
    .i_s2      (i_s2),
    .i_s1_ld   (i_s1_ld),
    .i_s2_ld   (i_s2_ld),
    .i_s3      (i_s3),
    .i_s3_ld   (i_s3_ld),
    .i_d       (i_d),
    .i_ix      (i_ix),
    .ag_done       (iq_ag_done),
    .ag_retry_old  (iq_ag_retry),
    .ag_ix         (ag_ix),
    .lk_done       (iq_lk_done),
    .lk_retry_data (iq_lk_retry),
    .lk_ix         (lk_ix),
    .st_data       (iq_st_data),
    .old_v         (old_v),
    .old_rob       (old_rob),
    .kill      (kill),
    .kill_rob  (kill_rob),
    .flush     (flush)
  );

  logic [2:0][31:0] i_ctl;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0][63:0] i_imm, i_pc;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar g = 0; g < 3; g++) begin : g_pay
    logic [RW-1:0]  ix;
    logic [31:0] im;
    assign ix       = i_rob[g];
    assign im       = pl_imm[ix];
    assign i_ctl[g] = pl_ctl[ix];
    assign i_imm[g] = {{32{im[31]}}, im};
    assign i_pc[g]  = rb_pc[ix];
  end

  // Register file. Reads: port 0, port 1, memory (2 each), commit trace (2),
  // store data, port 0's third operand.
  // Writes: port 0, port 1, loads, MUL / DIV / FP / system.
  localparam int NRD = FPU ? 10 : 9;
  logic [NRD-1:0][PW-1:0]  pr_ra;
  logic [NRD-1:0][63:0] pr_rd;
  logic [63:0]          rd_s3;
  logic [3:0]       pr_we;
  logic [3:0][PW-1:0]  pr_wa;
  logic [3:0][63:0] pr_wd;
  logic             sy_read;
  logic [PW-1:0]       sy_s1;
  if (FPU) begin : g_rd3
    assign pr_ra[NRD-1] = i_s3;
    assign rd_s3        = pr_rd[NRD-1];
  end else begin : g_no_rd3
    assign rd_s3        = 64'b0;
  end
  assign pr_ra[8:0] = {i_s2[3], c_new[1], c_new[0], i_s2[2], i_s1[2], i_s2[1], i_s1[1], i_s2[0],
                  sy_read ? sy_s1 : i_s1[0]};
  rv64_ooo_prf #(.ROB(ROB), .NA(NA), .NR(NRD), .NW(4)) u_prf (
    .clk (clk), .rst_n (rst_n), .ra (pr_ra), .rd (pr_rd), .we (pr_we), .wa (pr_wa), .wd (pr_wd)
  );

  // ===========================================================================
  // EX, port 0: ALU, branches, MUL, DIV, floating point
  // ===========================================================================
  logic        x0_s1_ld, x0_s2_ld, x0_word, x0_link, x0_pt;
  logic [PW-1:0]  x0_d;
  logic [63:0] x0_r1, x0_r2, x0_op1, x0_op2, x0_imm, x0_ptgt;
  logic [7:0]  x0_aluop;
  logic [1:0]  x0_src_a;
  logic        x0_src_b;
  logic [2:0]  x0_f3;
  logic [SW:0] x0_sq;
  logic        x0_s3_ld, x0_fp, x0_fdiv, x0_fsqrt, x0_fdbl;
  logic [4:0]  x0_fop;
  logic [63:0] x0_r3, x0_op3;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] c0;
  /* verilator lint_on UNUSEDSIGNAL */
  assign c0 = i_ctl[0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x0_v <= 1'b0;  x0_rob <= '0;  x0_d <= '0;  x0_r1 <= 64'b0;  x0_r2 <= 64'b0;
      x0_s1_ld <= 1'b0;  x0_s2_ld <= 1'b0;  x0_imm <= 64'b0;  x0_pc <= 64'b0;  x0_ptgt <= 64'b0;
      x0_aluop <= 8'd0;  x0_src_a <= 2'd0;  x0_src_b <= 1'b0;  x0_f3 <= 3'd0;  x0_word <= 1'b0;
      x0_link <= 1'b0;  x0_pt <= 1'b0;  x0_branch <= 1'b0;  x0_jal <= 1'b0;  x0_jalr <= 1'b0;
      x0_mul <= 1'b0;  x0_div <= 1'b0;  x0_c <= 1'b0;  x0_after <= 1'b0;  x0_ck <= '0;
      x0_rck <= '0;  x0_sq <= '0;  x0_rd <= 5'd0;  x0_rs1 <= 5'd0;
      x0_r3 <= 64'b0;  x0_s3_ld <= 1'b0;  {x0_fp, x0_fdiv, x0_fsqrt, x0_fdbl, x0_fop} <= '0;
    end else begin
      x0_v     <= i_v[0];
      x0_rob   <= i_rob[0];
      x0_d     <= i_d[0];
      x0_r1    <= pr_rd[0];
      x0_r2    <= pr_rd[1];
      x0_s1_ld <= i_s1_ld[0];
      x0_s2_ld <= i_s2_ld[0];
      x0_r3    <= rd_s3;
      x0_s3_ld <= i_s3_ld;
      {x0_fp, x0_fdiv, x0_fsqrt, x0_fdbl, x0_fop} <= pl_fp[i_rob[0]];
      x0_imm   <= i_imm[0];
      x0_pc    <= i_pc[0];
      x0_ptgt  <= pl_ptgt[i_rob[0]];
      {x0_f3, x0_word, x0_div, x0_mul, x0_link, x0_jalr, x0_jal, x0_branch, x0_pt, x0_src_b,
       x0_src_a, x0_aluop} <= c0[21:0];
      x0_c              <= rb_c[i_rob[0]];
      {x0_after, x0_ck} <= rb_ck[i_rob[0]];
      {x0_sq, x0_rck}   <= pl_pos[i_rob[0]];
      {x0_rs1, x0_rd}   <= pl_arch[i_rob[0]];
    end
  end

  assign x0_op1 = x0_s1_ld ? ld_val : x0_r1;
  assign x0_op2 = x0_s2_ld ? ld_val : x0_r2;
  assign x0_op3 = x0_s3_ld ? ld_val : x0_r3;
  assign x0_cf  = x0_branch || x0_jal || x0_jalr;

  logic [63:0] x0_a, x0_b, x0_y, x0_seq, x0_next, x0_pred;
  logic        br_taken;
  assign x0_a = (x0_src_a == SRC_A_PC) ? x0_pc : (x0_src_a == SRC_A_ZERO) ? 64'b0 : x0_op1;
  assign x0_b = (x0_src_b == SRC_B_IMM) ? x0_imm : x0_op2;
  rv64_alu u_alu0 (.op (x0_aluop), .a (x0_a), .b (x0_b), .y (x0_y));
  rv64_branch_unit u_branch (.funct3 (x0_f3), .a (x0_op1), .b (x0_op2), .taken (br_taken));
  assign x0_taken  = x0_jal || x0_jalr || (x0_branch && br_taken);
  assign x0_target = x0_jalr ? ((x0_op1 + x0_imm) & ~64'd1) : (x0_pc + x0_imm);
  assign x0_seq    = x0_pc + (x0_c ? 64'd2 : 64'd4);
  assign x0_next   = x0_taken ? x0_target : x0_seq;
  assign x0_pred   = x0_pt ? x0_ptgt : x0_seq;

  // What a mispredict finds in EX a cycle later may be younger and has to go, too
  logic          x0_live;
  logic [RW-1:0] x0_age;
  assign x0_age    = x0_rob - h0;
  assign x0_live   = x0_v && !flush && !(kill && x0_age > kill_age);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      {y0_v, y0_miss, y0_branch, y0_jal, y0_jalr, y0_c, y0_after, y0_taken} <= '0;
      y0_pc <= 64'b0;  y0_target <= 64'b0;  y0_next <= 64'b0;  y0_rd <= 5'd0;  y0_rs1 <= 5'd0;
      y0_ck <= '0;  y0_rob <= '0;  y0_sq <= '0;  y0_rck <= '0;
    end else begin
      y0_v      <= x0_live && x0_cf;
      y0_miss   <= (x0_next != x0_pred);
      y0_branch <= x0_branch;  y0_jal    <= x0_jal;     y0_jalr  <= x0_jalr;
      y0_c      <= x0_c;       y0_after  <= x0_after;   y0_taken <= x0_taken;
      y0_pc     <= x0_pc;      y0_target <= x0_target;  y0_next  <= x0_next;
      y0_rd     <= x0_rd;      y0_rs1    <= x0_rs1;     y0_ck    <= x0_ck;
      y0_rob    <= x0_rob;     y0_sq     <= x0_sq;      y0_rck   <= x0_rck;
    end
  end
  assign kill      = y0_v && y0_miss && !flush;
  assign kill_rob  = y0_rob;

  // MUL: product at the end of EX, written in the next cycle
  logic [63:0] mu_y, mu_q;
  logic [PW-1:0]  mu_d;
  rv64_mul u_mul (.op (x0_f3[1:0]), .word (x0_word), .a (x0_r1), .b (x0_r2), .y (mu_y));
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mu_v <= 1'b0;  mu_rob <= '0;  mu_d <= '0;  mu_q <= 64'b0;
    end else begin
      mu_v   <= x0_live && x0_mul;
      mu_rob <= x0_rob;
      mu_d   <= x0_d;
      mu_q   <= mu_y;
    end
  end

  // DIV: one at a time; a squashed one runs to its end and is dropped
  logic        dv_v, dv_dead, dv_word, dv_ready, dv_leave;
  logic [PW-1:0]  dv_d;
  logic [1:0]  dv_op;
  logic [63:0] dv_a, dv_b, dv_y;
  logic [RW-1:0]  dv_age;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        dv_active;
  /* verilator lint_on UNUSEDSIGNAL */
  assign dv_age   = dv_rob - h0;
  assign div_ok   = !dv_v && !(x0_v && x0_div);
  assign dv_leave = dv_v && dv_ready && (dv_dead || !(mu_v || fp_v));    // MUL and FP own the write port
  assign dv_fin   = dv_leave && !dv_dead;
  rv64_div u_div (
    .clk (clk), .rst_n (rst_n), .valid (dv_v), .advance (dv_leave), .op (dv_op), .word (dv_word),
    .a_in (dv_a), .b_in (dv_b), .ready (dv_ready), .active (dv_active), .result (dv_y)
  );
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dv_v <= 1'b0;  dv_dead <= 1'b0;  dv_word <= 1'b0;  dv_rob <= '0;  dv_d <= '0;
      dv_op <= 2'd0;  dv_a <= 64'b0;  dv_b <= 64'b0;
    end else if (x0_v && x0_div) begin
      dv_v    <= x0_live;
      dv_dead <= 1'b0;
      dv_word <= x0_word;
      dv_rob  <= x0_rob;
      dv_d    <= x0_d;
      dv_op   <= x0_f3[1:0];
      dv_a    <= x0_op1;
      dv_b    <= x0_op2;
    end else begin
      if (dv_leave) dv_v <= 1'b0;
      if (flush || (kill && dv_age > kill_age)) dv_dead <= 1'b1;
    end
  end

  // Floating point. The pipe takes one operation per cycle and never waits; `fs_*`
  // follows what is in it, so that a squashed operation leaves without a trace. Its
  // result shares the write port with MUL, which isn't selected when that would
  // clash (`mul_ok`): 5 cycles in the pipe against 1.
  logic [63:0]   fp_y, fd_y;
  logic [4:0]    fp_fl, fd_fl;
  logic [PW-1:0] fp_d, fp_wk_d, fd_d;
  logic          fp_wk;                          // a result in the next cycle
  localparam int FL = rv64_fpu_pkg::FPU_LATENCY;
  // (here and not in the generate block: Yosys can't slice arrays declared in one)
  logic [FL:1]           fs_v;
  logic [FL:1][RW-1:0]   fs_rob;
  logic [FL:1][PW-1:0]   fs_d;
  if (FPU) begin : g_fp
    logic          go, fd_go, fd_busy, fd_done, fd_kill;
    logic [2:0]    rm;
    logic [FL-1:1]         fs_dead;
    logic [RW-1:0]         fd_age;
    /* verilator lint_off UNUSEDSIGNAL */
    logic          u_valid, u_tag;               // (fs_* says the same, and what is squashed)
    /* verilator lint_on UNUSEDSIGNAL */
    assign go    = x0_live && x0_fp && !x0_fdiv;
    assign fd_go = x0_live && x0_fp &&  x0_fdiv;
    assign rm    = (x0_f3 == 3'd7) ? frm : x0_f3;
    rv64_fpu #(.TAG_W(1)) u_fpu (
      .clk (clk), .rst_n (rst_n), .in_valid (go), .in_op (x0_fop), .in_fmt (x0_fdbl), .in_rm (rm),
      .in_a (x0_op1), .in_b (x0_op2), .in_c (x0_op3), .in_tag (1'b0),
      .out_valid (u_valid), .out_tag (u_tag), .out_result (fp_y), .out_flags (fp_fl)
    );
    for (genvar g = 1; g < FL; g++) begin : g_fs
      logic [RW-1:0] age;
      assign age        = fs_rob[g] - h0;
      assign fs_dead[g] = flush || (kill && age > kill_age);
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        fs_v <= '0;  fs_rob <= '0;  fs_d <= '0;
      end else begin
        fs_v   <= {fs_v[FL-1:1] & ~fs_dead, go};
        fs_rob <= {fs_rob[FL-1:1], x0_rob};
        fs_d   <= {fs_d[FL-1:1], x0_d};
      end
    end
    assign fp_v    = fs_v[FL];
    assign fp_rob  = fs_rob[FL];
    assign fp_d    = fs_d[FL];
    assign fp_wk   = fs_v[FL-1];
    assign fp_wk_d = fs_d[FL-1];
    assign mul_ok  = !fs_v[FL-2];

    // Divide and square root: one at a time
    rv64_fdivsqrt #(.TAG_W(RW + PW)) u_fdiv (
      .clk (clk), .rst_n (rst_n), .start (fd_go), .kill (fd_kill), .in_sqrt (x0_fsqrt),
      .in_fmt (x0_fdbl), .in_rm (rm), .in_a (x0_op1), .in_b (x0_op2), .in_tag ({x0_rob, x0_d}),
      .busy (fd_busy), .done (fd_done), .take (fd_fin), .tag ({fd_rob, fd_d}), .result (fd_y), .flags (fd_fl)
    );
    assign fd_age  = fd_rob - h0;
    assign fd_kill = fd_busy && (flush || (kill && fd_age > kill_age));
    assign fd_fin  = fd_done && !mu_v && !fp_v && !dv_fin;
    assign fdiv_ok = !fd_busy && !(x0_v && x0_fp && x0_fdiv);
  end else begin : g_no_fp
    assign {fp_v, fp_rob, fp_d, fp_y, fp_fl, fp_wk, fp_wk_d, fd_rob, fd_d, fd_y, fd_fl, fd_fin} = '0;
    assign {mul_ok, fdiv_ok} = 2'b11;
    assign {fs_v, fs_rob, fs_d} = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused;
    assign unused = &{1'b0, fs_v, fs_rob, fs_d, x0_op3, x0_fdiv, x0_fsqrt, x0_fdbl, x0_fop, i_s3};
    /* verilator lint_on UNUSEDSIGNAL */
  end
  always_ff @(posedge clk) begin
    if (fp_v)        rb_fl[fp_rob] <= fp_fl;
    else if (fd_fin) rb_fl[fd_rob] <= fd_fl;
  end

  // ===========================================================================
  // EX, port 1: ALU
  // ===========================================================================
  logic        x1_s1_ld, x1_s2_ld, x1_src_b;
  logic [PW-1:0]  x1_d;
  logic [63:0] x1_r1, x1_r2, x1_op1, x1_op2, x1_imm, x1_pc, x1_a, x1_b, x1_y;
  logic [7:0]  x1_aluop;
  logic [1:0]  x1_src_a;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x1_v <= 1'b0;  x1_rob <= '0;  x1_d <= '0;  x1_r1 <= 64'b0;  x1_r2 <= 64'b0;
      x1_s1_ld <= 1'b0;  x1_s2_ld <= 1'b0;  x1_imm <= 64'b0;  x1_pc <= 64'b0;
      x1_aluop <= 8'd0;  x1_src_a <= 2'd0;  x1_src_b <= 1'b0;
    end else begin
      x1_v     <= i_v[1];
      x1_rob   <= i_rob[1];
      x1_d     <= i_d[1];
      x1_r1    <= pr_rd[2];
      x1_r2    <= pr_rd[3];
      x1_s1_ld <= i_s1_ld[1];
      x1_s2_ld <= i_s2_ld[1];
      x1_imm   <= i_imm[1];
      x1_pc    <= i_pc[1];
      {x1_src_b, x1_src_a, x1_aluop} <= i_ctl[1][10:0];
    end
  end
  assign x1_op1 = x1_s1_ld ? ld_val : x1_r1;
  assign x1_op2 = x1_s2_ld ? ld_val : x1_r2;
  assign x1_a   = (x1_src_a == SRC_A_PC) ? x1_pc : (x1_src_a == SRC_A_ZERO) ? 64'b0 : x1_op1;
  assign x1_b   = (x1_src_b == SRC_B_IMM) ? x1_imm : x1_op2;
  rv64_alu u_alu1 (.op (x1_aluop), .a (x1_a), .b (x1_b), .y (x1_y));

  // ===========================================================================
  // Memory
  // ===========================================================================
  logic              irq_pending, sp_lock, fa_pend, c_any;
  logic [1:0]        c_store;
  logic [2:0]        lw_v;
  logic [2:0][PW-1:0]   lw_tag;
  logic [PW-1:0]        wbm_d;
  logic [63:0]       wbm_data, lsu_tval;
  logic              lsu_exc;
  logic [4:0]        lsu_code;
  logic [1:0][31:0]  tr_addr;
  logic [1:0][7:0]   tr_be;
  logic [1:0][63:0]  tr_data;
  logic              tr_amo_wrote;
  logic [31:0]       tr_amo_addr;
  logic [7:0]        tr_amo_be;
  logic [63:0]       tr_amo_data;
  logic              fl_req, fl_done, iw_req, iw_done;
  logic [1:0]        iw_fault;
  logic [63:0]       sy_ftval;
  logic [MSHRS-1:0]       dl_req, dl_sent;
  logic [MSHRS-1:0][31:0] dl_addr;
  logic                   dl_rvalid, du_req, du_rvalid, dw_req, dw_burst, dw_sent, dw_ack;
  logic [MW-1:0]          dl_rid;
  logic [1:0]             dl_rbeat, dw_beat;
  logic [31:0]            du_addr, dw_addr;
  logic [7:0]             dw_strb, du_be;
  logic [63:0]            dw_data;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [SW+KW:0]         i_pos, s_pos;
  logic [31:0]            s_ctl;
  /* verilator lint_on UNUSEDSIGNAL */
  assign i_pos = pl_pos[i_rob[2]];
  assign s_pos = pl_pos[i_rob[3]];
  assign s_ctl = pl_ctl[i_rob[3]];

  rv64_ooo_lsu #(.ROB(ROB), .NA(NA), .IQ(IQ), .SQ(SQ), .LMQ(LMQ), .MSHRS(MSHRS),
                 .DC_SETS(DC_SETS), .DC_WAYS(DC_WAYS), .DPF(DPF)) u_lsu (
    .lk_rob       (lk_rob),
    .lk_pc        (rb_pc[lk_rob][16:1]),
    .clk          (clk),
    .rst_n        (rst_n),
    .rob_head     (h0),
    .head_valid   (head_valid),
    .kill         (kill),
    .kill_rob     (kill_rob),
    .kill_sq      (y0_sq),
    .flush        (flush),
    .dtrans       (dtrans),
    .d_priv       (d_priv),
    .sum          (sum),
    .mxr          (mxr),
    .satp_ppn     (satp_ppn),
    .pbmte        (pbmte),
    .tlb_flush    (tlb_flush),
    .tlb_flush_pg (tlb_flush_pg),
    .tlb_flush_vpn (tlb_flush_vpn),
    .sq_alloc     ({1'b0, fire[0] && d_st[0]} + {1'b0, fire[1] && d_st[1]}),
    .d_fire       (fire),
    .d_rob        (d_rob),
    .sq_tail      (sq_tail),
    .sq_free      (sq_free),
    .i_ready      (mem_ok),
    .i_valid      (i_v[2]),
    .i_rob        (i_rob[2]),
    .i_d          (i_d[2]),
    .i_op1        (pr_rd[4]),
    .i_op2        (pr_rd[5]),
    .i_ix         (i_ix),
    .i_op1_ld     (i_s1_ld[2]),
    .i_op2_ld     (i_s2_ld[2]),
    .i_imm        (i_imm[2]),
    .i_funct3     (i_ctl[2][21:19]),
    .i_box        (pl_box[i_rob[2]]),
    .i_we         (i_ctl[2][22]),
    .i_amo        (i_ctl[2][23]),
    .i_amo_op     (i_ctl[2][28:24]),
    .i_cbo        (i_ctl[2][31:30]),
    .i_fence      (i_ctl[2][29]),
    .i_sq         (i_pos[SW+KW:KW]),
    .old_v        (old_v),
    .old_rob      (old_rob),
    .iq_ag_done   (iq_ag_done),
    .iq_ag_retry  (iq_ag_retry),
    .iq_ag_ix     (ag_ix),
    .iq_lk_done   (iq_lk_done),
    .iq_lk_retry  (iq_lk_retry),
    .iq_lk_ix     (lk_ix),
    .iq_st_data   (iq_st_data),
    .s_valid      (i_v[3]),
    .s_rob        (i_rob[3]),
    .s_sq         (s_pos[SW+KW-1:KW]),
    .s_size       (s_ctl[20:19]),
    .s_op         (pr_rd[8]),
    .s_op_ld      (i_s2_ld[3]),
    .lk_tag       (lk_tag),
    .lk_hit       (lk_hit),
    .ln_go        (ln_go),
    .ln_tag       (ln_tag),
    .ln_hold      (ln_hold),
    .ld_val       (ld_val),
    .wb_v         (wbm_v),
    .wb_rob       (wbm_rob),
    .wb_d         (wbm_d),
    .wb_data      (wbm_data),
    .wk_v         (lw_v),
    .wk_tag       (lw_tag),
    .ag_done      (ag_done),
    .ag_rob       (ag_rob),
    .sd_done      (sd_done),
    .sd_rob       (sd_rob),
    .viol         (viol),
    .exc_v        (lsu_exc),
    .exc_code     (lsu_code),
    .exc_tval     (lsu_tval),
    .c_store      (c_store),
    .c_any        (c_any),
    .sp_lock      (sp_lock),
    .tr_addr      (tr_addr),
    .tr_be        (tr_be),
    .tr_data      (tr_data),
    .tr_amo_wrote (tr_amo_wrote),
    .tr_amo_addr  (tr_amo_addr),
    .tr_amo_be    (tr_amo_be),
    .tr_amo_data  (tr_amo_data),
    .fl_req       (fl_req),
    .fl_done      (fl_done),
    .iw_req       (iw_req),
    .iw_vpn       (sy_ftval[38:12]),
    .iw_priv      (priv),
    .iw_done      (iw_done),
    .iw_fault     (iw_fault),
    .itlb_fill    (itlb_fill),
    .fill_vpn     (fill_vpn),
    .fill_level   (fill_level),
    .fill_ppn     (fill_ppn),
    .fill_perm    (fill_perm),
    .miss_event   (dcache_miss),
    .rd_req       (dl_req),
    .rd_addr      (dl_addr),
    .rd_sent      (dl_sent),
    .rd_valid     (dl_rvalid),
    .rd_id        (dl_rid),
    .rd_beat      (dl_rbeat),
    .rd_data      (bus_rdata),
    .ur_req       (du_req),
    .ur_addr      (du_addr),
    .ur_be        (du_be),
    .ur_valid     (du_rvalid),
    .wr_req       (dw_req),
    .wr_burst     (dw_burst),
    .wr_addr      (dw_addr),
    .wr_strb      (dw_strb),
    .wr_beat      (dw_beat),
    .wr_data      (dw_data),
    .wr_sent      (dw_sent),
    .wr_ack       (dw_ack)
  );

  // The oldest memory exception (they arrive in any order)
  logic        ex_v;
  logic [RW-1:0] ex_rob, ex_age, ag_age;
  logic [4:0]  ex_code;
  logic [63:0] ex_tval;
  assign ex_age = ex_rob - h0;
  assign ag_age = ag_rob - h0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ex_v <= 1'b0;  ex_rob <= '0;  ex_code <= 5'd0;  ex_tval <= 64'b0;
    end else if (flush) begin
      ex_v <= 1'b0;
    end else if (lsu_exc && (!ex_v || ag_age < ex_age)) begin
      ex_v    <= 1'b1;
      ex_rob  <= ag_rob;
      ex_code <= lsu_code;
      ex_tval <= lsu_tval;
    end else if (kill && ex_age > kill_age) begin
      ex_v <= 1'b0;
    end
  end

  // ===========================================================================
  // System instructions: alone in the machine, at the head of the ROB
  // ===========================================================================
  typedef enum logic [1:0] {Y_WAIT, Y_EXEC, Y_WALK, Y_FLUSH} ystate_t;
  (* fsm_encoding = "none" *) ystate_t sy_st;
  logic        sy_csr, sy_ecall, sy_ebreak, sy_mret, sy_sret, sy_wfi, sy_sfence, sy_fencei, sy_illegal;
  logic        sy_refetch, sy_pt, sy_pthi, sy_c, sy_after, sy_rdwe;
  logic [1:0]  sy_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] sy_raw, sy_inst;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] sy_pc, sy_op, sy_seq;
  logic [PW-1:0]  sy_d;
  logic [CK_IW-1:0] sy_ck;
  logic        sy_commit, sy_trap, sy_again, irq_take;
  logic [4:0]  sy_code;
  logic [63:0] sy_tval;

  assign sy_seq  = sy_pc + (sy_c ? 64'd2 : 64'd4);
  // everything older has committed: nothing issues, so port 0's read port is free
  assign sy_read = sy_v && (sy_st == Y_WAIT) && head_valid && rb_sys[h0];

  // ---- CSR access and legality, as in the in-order core's EX
  logic [11:0] csr_addr;
  logic [63:0] csr_rdata, csr_rmw, csr_src, csr_wdata, trap_vec, mepc, sepc;
  logic        csr_ok, csr_wr, sy_bad, sy_bad_n, satp_wr;
  assign csr_addr = sy_inst[31:20];
  assign csr_src  = sy_inst[14] ? {59'b0, sy_inst[19:15]} : sy_op;
  assign csr_wr   = (sy_inst[13:12] == 2'b01) || (sy_inst[19:15] != 5'd0);
  assign satp_wr  = sy_csr && csr_wr && (csr_addr == 12'h180);
  always_comb begin
    case (sy_inst[13:12])
      2'b01:   csr_wdata = csr_src;
      2'b10:   csr_wdata = csr_rmw | csr_src;
      default: csr_wdata = csr_rmw & ~csr_src;
    endcase
  end
  // Is it legal? Decided in Y_WAIT: nothing that it depends on changes from then on
  assign sy_bad_n = sy_illegal || (sy_csr && !csr_ok) ||
                    (sy_mret   && priv != PRV_M) ||
                    (sy_sret   && (priv == PRV_U || (priv == PRV_S && tsr))) ||
                    (sy_wfi    && (priv == PRV_U || (priv == PRV_S && tw))) ||
                    (sy_sfence && (priv == PRV_U || (priv == PRV_S && tvm)));
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) sy_bad <= 1'b0;
    else        sy_bad <= sy_bad_n;
  end

  always_comb begin
    sy_commit = 1'b0;
    sy_trap   = 1'b0;
    sy_again  = 1'b0;                            // fetch this instruction once more
    sy_code   = CAUSE_ILLEGAL_INST;
    sy_tval   = {32'b0, sy_raw};
    case (sy_st)
      Y_EXEC: begin
        if (sy_fault == 2'd1 || sy_fault == 2'd2) begin
          sy_trap = 1'b1;
          sy_code = (sy_fault == 2'd2) ? CAUSE_FETCH_PAGE : CAUSE_FETCH_ACCESS;
          sy_tval = sy_ftval;
        end else if (sy_fault == 2'd3) begin
          sy_trap = 1'b0;                        // I-TLB miss: walk
        end else if (sy_refetch) begin
          sy_again = 1'b1;
        end else if (sy_bad) begin
          sy_trap = 1'b1;
        end else if (sy_ecall) begin
          sy_trap = 1'b1;
          sy_code = CAUSE_ECALL_U + {3'b0, priv};
          sy_tval = 64'b0;
        end else if (sy_ebreak) begin
          sy_trap = 1'b1;
          sy_code = CAUSE_BREAKPOINT;
          sy_tval = sy_pc;
        end else begin
          sy_commit = !sy_fencei;
        end
      end
      Y_WALK: if (iw_done) begin
        sy_again = (iw_fault == 2'd0);
        sy_trap  = (iw_fault != 2'd0);
        sy_code  = (iw_fault == 2'd2) ? CAUSE_FETCH_PAGE : CAUSE_FETCH_ACCESS;
        sy_tval  = sy_ftval;
      end
      Y_FLUSH: sy_commit = fl_done;
      default: ;
    endcase
  end
  assign iw_req     = sy_v && (sy_st == Y_WALK);
  assign fl_req     = sy_v && (sy_st == Y_FLUSH);
  assign icache_inv = sy_commit && sy_fencei;
  assign tlb_flush  = sy_commit && (sy_sfence || satp_wr);
  assign tlb_flush_pg  = sy_sfence && sy_inst[19:15] != 5'd0;
  assign tlb_flush_vpn = sy_op[38:12];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sy_v <= 1'b0;  sy_st <= Y_WAIT;
      {sy_csr, sy_ecall, sy_ebreak, sy_mret, sy_sret, sy_wfi, sy_sfence, sy_fencei, sy_illegal} <= '0;
      {sy_refetch, sy_pt, sy_pthi, sy_c, sy_after, sy_rdwe} <= '0;
      sy_fault <= 2'd0;  sy_ftval <= 64'b0;  sy_raw <= 32'b0;  sy_inst <= 32'b0;  sy_pc <= 64'b0;
      sy_op <= 64'b0;  sy_s1 <= '0;  sy_d <= '0;  sy_ck <= '0;
    end else if (fire[0] && d_sys[0]) begin
      sy_v       <= 1'b1;
      sy_st      <= Y_WAIT;
      sy_csr     <= d_csr[0];
      sy_ecall   <= d_ecall[0];
      sy_ebreak  <= d_ebreak[0];
      sy_mret    <= d_mret[0];
      sy_sret    <= d_sret[0];
      sy_wfi     <= d_wfi[0];
      sy_sfence  <= d_sfence[0];
      sy_fencei  <= d_fencei[0];
      sy_illegal <= d_illegal[0];
      sy_refetch <= q_refetch[0];
      sy_pt      <= q_pt[0];
      sy_pthi    <= q_pthi[0];
      sy_c       <= q_c[0];
      sy_after   <= q_after[0];
      sy_rdwe    <= d_rdwe[0];
      sy_fault   <= q_fault[0];
      sy_ftval   <= q_ptgt[0];                 // (of a fault marker)
      sy_raw     <= q_c[0] ? {16'b0, q_raw[0]} : q_inst[0];
      sy_inst    <= q_inst[0];
      sy_pc      <= q_pc[0];
      sy_s1      <= d_s1[0];
      sy_d       <= d_new[0];
      sy_ck      <= q_ck[0];
    end else if (flush || kill || sy_commit) begin               // (it is the youngest: any kill hits it)
      sy_v  <= 1'b0;
      sy_st <= Y_WAIT;
    end else if (sy_v) begin
      case (sy_st)
        Y_WAIT: if (sy_read) begin
          sy_op <= pr_rd[0];
          sy_st <= Y_EXEC;
        end
        Y_EXEC: sy_st <= (sy_fault == 2'd3) ? Y_WALK : Y_FLUSH;   // (else it has finished)
        default: ;
      endcase
    end
  end

  // ===========================================================================
  // Commit
  // ===========================================================================
  logic        exc_take, c0_ok, c1_ok, trap;
  logic [63:0] irq_cause, cause, tval;
  assign irq_take = irq_pending && head_valid && !sp_lock && !fa_pend &&
                    (!sy_v || sy_st == Y_WAIT);
  assign exc_take = head_valid && ex_v && (ex_rob == h0) && rb_done[h0] && !irq_take && !fa_pend;
  assign rp_take  = head_valid && rb_rp[h0] && !irq_take && !fa_pend;
  assign lw_set   = hpc[DPW:1];
  assign c0_ok    = head_valid && rb_done[h0] && !rb_sys[h0] && !(ex_v && ex_rob == h0) && !rb_rp[h0] &&
                    !irq_take && !fa_pend;
  assign c1_ok    = c0_ok && head1_valid && rb_done[h1] && !rb_sys[h1] && !(ex_v && ex_rob == h1) && !rb_rp[h1] &&
                    !rb_fa[h0] && !rb_fa[h1];
  assign commit   = {c1_ok, c0_ok || sy_commit};
  assign c_any    = commit[0];
  assign c_store  = {1'b0, commit[0] && rb_st[h0]} + {1'b0, commit[1] && rb_st[h1]};

  logic [2*PW+AW-1:0] rr0, rr1;
  assign rr0   = rb_reg[h0];
  assign rr1   = rb_reg[h1];
  assign c_rd  = {rr1[2*PW +: AW], rr0[2*PW +: AW]};
  assign c_new = {rr1[PW +: PW],  rr0[PW +: PW]};
  assign c_old = {rr1[0 +: PW],   rr0[0 +: PW]};
  assign c_we  = {commit[1] && rb_we[h1], commit[0] && rb_we[h0]};
  // FP flags and FS change here, not when the instruction executes
  logic [1:0][4:0] c_fl;
  logic            c_fwe;                        // an f register is written
  assign c_fl[0] = (commit[0] && rb_fp[h0]) ? rb_fl[h0] : 5'b0;
  assign c_fl[1] = (commit[1] && rb_fp[h1]) ? rb_fl[h1] : 5'b0;
  assign c_fwe   = FPU && ((c_we[0] && c_rd[0][AW-1]) || (c_we[1] && c_rd[1][AW-1]));

  assign trap  = irq_take || exc_take || sy_trap;
  assign cause = irq_take ? irq_cause : exc_take ? {59'b0, ex_code} : {59'b0, sy_code};
  assign tval  = irq_take ? 64'b0     : exc_take ? ex_tval          : sy_tval;

  // An instruction that was predicted taken but isn't a branch commits alone;
  // the next cycle squashes what was fetched after it
  logic [63:0]      fa_pc, fa_kpc;
  logic             fa_after;
  logic [CK_IW-1:0] fa_ck;
  logic [63:0]      hpc;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CK_IW:0]   hck, hck1;
  /* verilator lint_on UNUSEDSIGNAL */
  assign hpc  = rb_pc[h0];
  assign hck  = rb_ck[h0];
  assign hck1 = rb_ck[h1];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fa_pend <= 1'b0;  fa_pc <= 64'b0;  fa_kpc <= 64'b0;  fa_after <= 1'b0;  fa_ck <= '0;
    end else begin
      fa_pend           <= c0_ok && rb_fa[h0];
      fa_pc             <= hpc + (rb_c[h0] ? 64'd2 : 64'd4);
      fa_kpc            <= hpc + (rb_pthi[h0] ? 64'd2 : 64'd0);
      {fa_after, fa_ck} <= hck;
    end
  end

  // ===========================================================================
  // Redirects and predictor
  // ===========================================================================
  logic sy_go;                                   // system instruction restarts fetch behind it
  assign flush = trap || sy_again || fa_pend || rp_take;
  assign sy_go = sy_commit && (sy_mret || sy_sret || sy_fencei || sy_sfence || satp_wr || sy_pt);
  assign redirect = flush || sy_go || kill;
  always_comb begin
    if (trap)          redirect_pc = trap_vec;
    else if (fa_pend)  redirect_pc = fa_pc;
    else if (sy_again) redirect_pc = sy_pc;
    else if (rp_take)  redirect_pc = hpc;
    else if (sy_go)    redirect_pc = sy_mret ? mepc : sy_sret ? sepc : sy_seq;
    else               redirect_pc = y0_next;
  end

  assign bp_upd_valid = y0_v && !flush;
  assign bp_rec_apply = kill;
  always_comb begin
    if (fa_pend)            {bp_rec_after, bp_rec_ck} = {fa_after, fa_ck};
    else if (flush)         {bp_rec_after, bp_rec_ck} = hck;       // the oldest instruction
    else if (sy_go)         {bp_rec_after, bp_rec_ck} = {sy_after, sy_ck};
    else                    {bp_rec_after, bp_rec_ck} = {y0_after, y0_ck};
  end
  // Checkpoints older than the last committed instruction's are free
  assign bp_rel_valid = commit[0] || flush;
  assign bp_rel_ck    = commit[1] ? hck1[CK_IW-1:0] : fa_pend ? fa_ck : hck[CK_IW-1:0];
  // Stale BTB entries
  assign bp_kill_valid = fa_pend || (sy_again && sy_refetch) || (sy_commit && sy_pt);
  assign bp_kill_pc    = fa_pend ? fa_kpc : sy_pc + (sy_pthi ? 64'd2 : 64'd0);
  assign bp_mispredict = kill || bp_kill_valid;

  // ===========================================================================
  // Results and wakeups
  // ===========================================================================
  // (x0_wr: port 0 produces a result now)
  assign x0_wr = x0_v && !x0_mul && !x0_div && !x0_fp;
  assign pr_we = {(mu_v && mu_d != '0) || (fp_v && fp_d != '0) || (dv_fin && dv_d != '0) ||
                  (fd_fin && fd_d != '0) || (sy_commit && sy_rdwe),
                  wbm_v && wbm_d != '0, x1_v && x1_d != '0, x0_wr && x0_d != '0};
  assign pr_wa = {mu_v ? mu_d : fp_v ? fp_d : dv_fin ? dv_d : fd_fin ? fd_d : sy_d, wbm_d, x1_d, x0_d};
  assign pr_wd = {mu_v ? mu_q : fp_v ? fp_y : dv_fin ? dv_y : fd_fin ? fd_y : csr_rdata, wbm_data, x1_y, x0_link ? x0_seq : x0_y};

  assign wk_v[0]   = i_wk[0];                    // ALU operations and links: next cycle
  assign wk_tag[0] = i_d[0];
  assign wk_v[1]   = i_wk[1];
  assign wk_tag[1] = i_d[1];
  assign wk_v[2]   = fp_wk ? (fp_wk_d != '0) : (x0_v && x0_mul && x0_d != '0);      // (never both)
  assign wk_tag[2] = fp_wk ? fp_wk_d : x0_d;
  assign wk_v[3]   = (dv_fin && dv_d != '0) || (fd_fin && fd_d != '0) || (sy_commit && sy_rdwe);
  assign wk_tag[3] = dv_fin ? dv_d : fd_fin ? fd_d : sy_d;
  assign wk_v[4]   = lw_v[1];
  assign wk_tag[4] = lw_tag[1];
  assign wk_v[5]   = lw_v[2];
  assign wk_tag[5] = lw_tag[2];
  assign wk_v[6]   = lw_v[0];
  assign wk_tag[6] = lw_tag[0];

  // ===========================================================================
  // CSR file
  // ===========================================================================
  rv64_csr #(.MTVEC_RESET(MTVEC_RESET), .FPU(FPU)) u_csr (
    .clk             (clk),
    .rst_n           (rst_n),
    .addr            (csr_addr),
    .wr_check        (csr_wr),
    .rdata           (csr_rdata),
    .rdata_rmw       (csr_rmw),
    .access_ok       (csr_ok),
    .we              (sy_commit && sy_csr && csr_wr),
    .wdata           (csr_wdata),
    .trap            (trap),
    .trap_pc         (hpc),
    .trap_cause      (cause),
    .trap_tval       (tval),
    .trap_vec        (trap_vec),
    .mret            (sy_commit && sy_mret),
    .sret            (sy_commit && sy_sret),
    .mepc_o          (mepc),
    .sepc_o          (sepc),
    .instret_inc     ({1'b0, commit[0]} + {1'b0, commit[1]}),
    .mispredict_inc  (bp_mispredict),
    .icache_miss_inc (icache_miss),
    .dcache_miss_inc (dcache_miss),
    .irq_software    (irq_software),
    .irq_timer       (irq_timer),
    .irq_external    (irq_external),
    .irq_external_s  (irq_external_s),
    .fp_flags        (c_fl[0] | c_fl[1]),
    .fp_dirty        (c_fwe),
    .frm_o           (frm),
    .fs_off          (fs_off),
    .mtime           (mtime),
    .irq_pending     (irq_pending),
    .irq_cause       (irq_cause),
    .minstret_lo     (trap_instret),
    .priv_o          (priv),
    .mpp_o           (mpp),
    .mprv_o          (mprv),
    .sum_o           (sum),
    .mxr_o           (mxr),
    .tvm_o           (tvm),
    .tw_o            (tw),
    .tsr_o           (tsr),
    .sv39_o          (sv39),
    .pbmte_o         (pbmte),
    .cbo_inval_ok    (cbo_inval_ok),
    .cbo_cf_ok       (cbo_cf_ok),
    .cbo_inval_flush (cbo_inval_flush),
    .satp_ppn_o      (satp_ppn)
  );

  assign trap_valid = trap;
  assign trap_cause = cause;
  assign trap_pc    = hpc;

  // ===========================================================================
  // Commit trace
  // ===========================================================================
  logic st1_ix;                                  // lane 1's store is the second one
  assign st1_ix          = rb_st[h0];
  assign retire_valid    = commit[0];
  assign retire_pc       = hpc;
  assign retire_inst     = rb_raw[h0];
  assign retire_we       = c_we[0];
  assign retire_rd       = 6'(c_rd[0]);
  assign retire_fflags   = c_fl[0];
  assign retire_fflags1  = c_fl[1];
  assign retire_wdata    = pr_rd[6];
  assign retire_st       = commit[0] && (rb_st[h0] || (rb_amo[h0] && tr_amo_wrote));
  assign retire_st_addr  = rb_amo[h0] ? tr_amo_addr : tr_addr[0];
  assign retire_st_be    = rb_amo[h0] ? tr_amo_be   : tr_be[0];
  assign retire_st_data  = rb_amo[h0] ? tr_amo_data : tr_data[0];
  assign retire_valid1   = commit[1];
  assign retire_pc1      = rb_pc[h1];
  assign retire_inst1    = rb_raw[h1];
  assign retire_we1      = c_we[1];
  assign retire_rd1      = 6'(c_rd[1]);
  assign retire_wdata1   = pr_rd[7];
  assign retire_st1      = commit[1] && rb_st[h1];
  assign retire_st_addr1 = tr_addr[st1_ix];
  assign retire_st_be1   = tr_be[st1_ix];
  assign retire_st_data1 = tr_data[st1_ix];

  // ===========================================================================
  // Bus interface unit
  // ===========================================================================
  rv64_biu #(.MSHRS(MSHRS), .IMSHRS(IC_MSHRS)) u_biu (
    .clk (clk), .rst_n (rst_n),
    .d_req (dl_req), .d_addr (dl_addr), .d_sent (dl_sent),
    .d_rvalid (dl_rvalid), .d_rid (dl_rid), .d_rbeat (dl_rbeat),
    .u_req (du_req), .u_addr (du_addr), .u_be (du_be), .u_rvalid (du_rvalid),
    .w_req (dw_req), .w_burst (dw_burst), .w_addr (dw_addr), .w_strb (dw_strb),
    .w_beat (dw_beat), .w_data (dw_data), .w_sent (dw_sent), .w_ack (dw_ack),
    .i_req (ic_req), .i_addr (ic_addr), .i_sent (ic_sent),
    .i_rvalid (ic_rvalid), .i_rid (ic_rid), .i_rbeat (ic_rbeat),
    .r_data (bus_rdata),
    .m_axi_awid (m_axi_awid), .m_axi_awaddr (m_axi_awaddr), .m_axi_awlen (m_axi_awlen),
    .m_axi_awsize (m_axi_awsize), .m_axi_awburst (m_axi_awburst), .m_axi_awcache (m_axi_awcache),
    .m_axi_awprot (m_axi_awprot), .m_axi_awvalid (m_axi_awvalid), .m_axi_awready (m_axi_awready),
    .m_axi_wdata (m_axi_wdata), .m_axi_wstrb (m_axi_wstrb), .m_axi_wlast (m_axi_wlast),
    .m_axi_wvalid (m_axi_wvalid), .m_axi_wready (m_axi_wready),
    .m_axi_bid (m_axi_bid), .m_axi_bresp (m_axi_bresp), .m_axi_bvalid (m_axi_bvalid),
    .m_axi_bready (m_axi_bready),
    .m_axi_arid (m_axi_arid), .m_axi_araddr (m_axi_araddr), .m_axi_arlen (m_axi_arlen),
    .m_axi_arsize (m_axi_arsize), .m_axi_arburst (m_axi_arburst), .m_axi_arcache (m_axi_arcache),
    .m_axi_arprot (m_axi_arprot), .m_axi_arvalid (m_axi_arvalid), .m_axi_arready (m_axi_arready),
    .m_axi_rid (m_axi_rid), .m_axi_rdata (m_axi_rdata), .m_axi_rresp (m_axi_rresp),
    .m_axi_rlast (m_axi_rlast), .m_axi_rvalid (m_axi_rvalid), .m_axi_rready (m_axi_rready)
  );

endmodule
