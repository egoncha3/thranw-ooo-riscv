// rv64_ooo_core.sv - out-of-order RV64IMAC_Zba_Zbb_Zbs_Zicsr_Zifencei core
//                     with M/S/U modes and Sv39: a drop-in for rv64_core
//
//   IF -> [parcel buffer] -> dispatch (decode, rename, ROB, queues), 3/cycle (W)
//      -> issue (oldest ready first, register read), 4/cycle + store data
//      -> EX: port 0 ALU + branch + MUL + DIV, ports 1 and 4 ALU, port 2 memory
//      -> commit from the reorder buffer (ROB), in order, 3/cycle
//
// See docs/ooo.md for the design. In short:
// * Physical registers with a write-through register file; results are
//   written at the end of EX, so dependents of an ALU op issue back to back.
// * Branches resolve out of order in EX and restore the rename checkpoint
//   and the predictor checkpoint they were dispatched with.
// * Traps and interrupts are taken on the oldest instruction, at commit.
// * "System" instructions (CSRs, xRET, fences, illegal ones, fetch-fault
//   markers) are dispatched alone, one at a time, and execute when they are the
//   oldest, so the CSR file never sees speculation. Nothing is dispatched behind
//   them until then, except behind most CSR instructions (`sy_bg`).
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
  parameter int          IC_KB       = OOO_IC_KB,      // caches: 4 (2-way), 8 (2-way) or 16 KiB (4-way); I$ also 32 (8-way)
  parameter int          DC_KB       = 16,
  parameter int          IC_MSHRS    = 4,         // I$ refills in flight
  parameter int          IC_PF       = 2,         // I$ lines prefetched ahead
  parameter int          DPF         = 4,         // rv64_dpf: loads in equal steps fetched so many ahead (0: none)
  parameter int          W           = 3,         // decoded, dispatched, committed per cycle; ALUs: 2 or 3
  parameter int          FB          = 16,        // bytes per fetch: 8 or 16
  parameter int          IQ          = 16,        // issue queue entries
  parameter int          SQ          = 16,        // store queue (power of two)
  parameter int          LMQ         = 8,         // load-miss queue
  parameter int          MSHRS       = 4,         // D$ misses in flight (no more: read IDs 4..7 are the devices')
  parameter int          RCK         = 8,         // rename checkpoints
  parameter int          DPW         = 8,         // load-wait predictor: 2**DPW bits
  // To find out what they cost in area and clock. The program sees no difference
  parameter bit          COPIES      = 1'b1,      // readers of a copied register take the source (rv64_ooo_rename)
  parameter bit          EX_WR       = 1'b1       // results just worked out reach EX from write registers; 0: they go into the
                                                  // operand registers in the cycle before, the same cycles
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

  // Status / debug: up to three commits per cycle, lane 0 oldest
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
  output logic        retire_valid2,
  output logic [63:0] retire_pc2,
  output logic [31:0] retire_inst2,
  output logic        retire_we2,
  output logic [5:0]  retire_rd2,
  output logic [4:0]  retire_fflags2,
  output logic [63:0] retire_wdata2,
  output logic        retire_st2,
  output logic [31:0] retire_st_addr2,
  output logic [7:0]  retire_st_be2,
  output logic [63:0] retire_st_data2,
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
  localparam int NWK   = 5 + W;                  // wakeup tags
  localparam int NIP   = 2 + W;                  // issue ports

  // ===========================================================================
  // Global control
  // ===========================================================================
  logic        kill;                             // branch mispredict (EX)
  logic [RW-1:0]  kill_rob;
  logic        flush;                            // squash everything uncommitted
  logic        redirect;                         // fetch restarts at ...
  logic [63:0] redirect_pc;
  logic [RW:0]  rob_head, rob_tail;               // wrap bit + index
  logic [RW-1:0]  h0;
  logic [W-1:0][RW-1:0] hw;                      // the W oldest: number, is there one
  logic [W-1:0]   hw_v;
  logic           head_valid;
  assign h0          = rob_head[RW-1:0];
  for (genvar g = 0; g < W; g++) begin : g_hw
    assign hw[g] = h0 + RW'(g);
    if (g == 0) begin : g_0 assign hw_v[g] = head_valid; end
    else        begin : g_1 assign hw_v[g] = hw_v[g-1] && (rob_head + (RW+1)'(g) != rob_tail); end
  end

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
  logic [1:0]        pop;
  /* verilator lint_off UNUSEDSIGNAL */          // (the third slot, with W = 2)
  logic [2:0]        n_valid, n_c, n_pt, n_pthi, n_after, n_refetch;
  logic [2:0][1:0]   n_fault;
  logic [2:0][63:0]  n_pc, n_ptgt;
  logic [2:0][31:0]  n_inst;
  logic [2:0][15:0]  n_raw;
  logic [2:0][CK_IW-1:0] n_ck;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]       n_ftval, n_ptgt0;
  // Only slot 0 holds a marker
  assign n_refetch[2:1] = 2'b00;
  assign n_fault[2:1]   = '0;
  assign n_after[2]     = 1'b0;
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
               .IC_SETS(IC_SETS), .IC_WAYS(IC_WAYS), .IC_MSHRS(IC_MSHRS), .IC_PF(IC_PF),
               .FB(FB), .SLOTS(W)) u_fetch (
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
    .q_valid2          (n_valid[2]),
    .q_pc2             (n_pc[2]),
    .q_inst2           (n_inst[2]),
    .q_c2              (n_c[2]),
    .q_raw2            (n_raw[2]),
    .q_pt2             (n_pt[2]),
    .q_pthi2           (n_pthi[2]),
    .q_ptgt2           (n_ptgt[2]),
    .q_ck2             (n_ck[2]),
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
  // Decode, up to a register with W slots. Dispatch takes from there
  // ===========================================================================
  logic [W-1:0][7:0]  n_aluop, d_aluop;
  logic [W-1:0][1:0]  n_src_a, d_src_a;
  logic [W-1:0]       n_src_b, n_reg_we, n_mem_re, n_mem_we, n_branch, n_jal, n_jalr, n_muldiv;
  logic [W-1:0]       d_src_b, d_reg_we, d_mem_re, d_mem_we, d_branch, d_jal, d_jalr, d_muldiv;
  logic [W-1:0]       n_word, n_csr, n_ecall, n_ebreak, n_mret, n_sret, n_wfi, n_sfence, n_fencei;
  logic [W-1:0]       d_word, d_csr, d_ecall, d_ebreak, d_mret, d_sret, d_wfi, d_sfence, d_fencei;
  logic [W-1:0]       n_amo, n_cbo, n_fence, n_u1, n_u2, n_ill, n_link;
  logic [W-1:0]       d_amo, d_cbo, d_fence, d_illegal, d_ill, d_link;
  logic [W-1:0]       n_fp, n_fdiv, n_fsqrt, n_fdbl, n_fwe, n_frm, n_fst;
  logic [W-1:0]       d_fp, d_fdiv, d_fsqrt, d_fdbl, d_fwe, d_frm, d_fst;
  logic [W-1:0][4:0]  n_fop, d_fop;
  logic [W-1:0]       n_cp, d_cp, n_cp2, d_cp2;    // a copy of x[rs1], or of x[rs2] (rv64_ooo_rename)
  /* verilator lint_off UNUSEDSIGNAL */          // (only slot 0 takes one)
  logic [W-1:0]       n_bg, d_bg;                  // CSR instruction that others may run behind
  /* verilator lint_on UNUSEDSIGNAL */
  logic [W-1:0][2:0]  n_fuse;
  logic [W-1:0][31:0] d_imm32;
  logic [W-1:0][2:0]  n_fmt, d_fmt;                // the immediate's format: made after the register, there is time
  logic [W-1:0][4:0]  x_rs1, x_rs2;                // x registers read, copies replaced
  logic [W-1:0][4:0]  cp_rs;                       // what a copy copies
  logic [W-1:0][AW-1:0] n_ard, n_rs1, n_rs2, n_rs3, d_ard, d_rs1, d_rs2, d_rs3;      // x and f registers
  /* verilator lint_off UNUSEDSIGNAL */
  logic [W-1:0][63:0] d_imm;                       // (sign-extended again on use)
  /* verilator lint_on UNUSEDSIGNAL */

  localparam int DW = 64 + 64 + 32 + 16 + CK_IW + 7 + 8 + 2 + 27 + 5 + 5 + 3 + 4 * AW;
  logic [W-1:0]         q_valid, q_c, q_pt, q_pthi, q_after, q_refetch, fire, room;
  logic [W-1:0][1:0]    q_fault;
  logic [W-1:0][63:0]   q_pc, q_ptgt;
  logic [W-1:0][31:0]   q_inst;
  logic [W-1:0][15:0]   q_raw;
  logic [W-1:0][CK_IW-1:0] q_ck;
  logic [W-1:0][DW-1:0] n_all, q_all;
  for (genvar g = 0; g < W; g++) begin : g_dec
    logic [1:0] wb_sel;
    /* verilator lint_off UNUSEDSIGNAL */
    logic       pipe1;
    /* verilator lint_on UNUSEDSIGNAL */
    rv64_decoder #(.FPU(FPU)) u_dec (
      .fp_arith (n_fp[g]), .fp_op (n_fop[g]), .fp_div (n_fdiv[g]), .fp_sqrt (n_fsqrt[g]),
      .fp_dbl (n_fdbl[g]), .fp_we (n_fwe[g]), .fp_use (n_fuse[g]), .fp_rm (n_frm[g]),
      .inst (n_inst[g]), .alu_op (n_aluop[g]), .src_a (n_src_a[g]), .src_b (n_src_b[g]),
      .imm_fmt (n_fmt[g]), .reg_we (n_reg_we[g]), .wb_sel (wb_sel), .mem_re (n_mem_re[g]),
      .mem_we (n_mem_we[g]), .branch (n_branch[g]), .jal (n_jal[g]), .jalr (n_jalr[g]),
      .muldiv (n_muldiv[g]), .word (n_word[g]), .csr (n_csr[g]), .ecall (n_ecall[g]),
      .ebreak (n_ebreak[g]), .mret (n_mret[g]), .sret (n_sret[g]), .wfi (n_wfi[g]),
      .sfence (n_sfence[g]), .fencei (n_fencei[g]), .amo (n_amo[g]), .cbo (n_cbo[g]), .fence (n_fence[g]),
      .uses_rs1 (n_u1[g]),
      .uses_rs2 (n_u2[g]), .pipe1_ok (pipe1), .illegal (n_ill[g])
    );
    rv64_imm_gen u_imm (.inst (q_inst[g]), .fmt (d_fmt[g]), .imm (d_imm[g]));
    assign d_imm32[g] = d_imm[g][31:0];
    assign n_link[g] = (wb_sel == WB_PC4);
    // mv rd, rs: addi rd, rs, 0 or (compressed) add rd, x0, rs. li rd, 0 is one, too
    assign n_cp2[g]  = n_inst[g][5];
    assign n_cp[g]   = COPIES && n_inst[g][14:12] == 3'd0 && n_inst[g][11:7] != 5'd0 && ((n_inst[g][6:0] == 7'h13 && n_inst[g][31:20] == 12'd0) ||
                       (n_inst[g][6:0] == 7'h33 && n_inst[g][31:25] == 7'd0 && n_inst[g][19:15] == 5'd0));
    assign cp_rs[g]  = n_cp2[g] ? n_inst[g][24:20] : n_inst[g][19:15];
    // Who reads what a slot before copies reads the copy's source at once. (That stays right if they don't
    // dispatch together: nothing between them writes either register.) From instruction bits only, this stage
    // is a long one: slot 1 counts as writing what its rd field says, whatever it is
    if (g == 0) begin : g_x0
      assign x_rs1[g] = n_inst[g][19:15];
      assign x_rs2[g] = n_inst[g][24:20];
    end else begin : g_x1
      logic [g-1:0] h1, h2, still;
      for (genvar j = 0; j < g; j++) begin : g_j
        assign h1[j] = n_cp[j] && n_inst[j][11:7] == n_inst[g][19:15];
        assign h2[j] = n_cp[j] && n_inst[j][11:7] == n_inst[g][24:20];
        if (j == g - 1) begin : g_n assign still[j] = 1'b1; end
        else            begin : g_o assign still[j] = n_inst[1][11:7] != n_inst[0][11:7] && n_inst[1][11:7] != cp_rs[0]; end
      end
      always_comb begin
        x_rs1[g] = n_inst[g][19:15];
        x_rs2[g] = n_inst[g][24:20];
        for (int j = 0; j < g; j++) begin
          if (h1[j] && still[j]) x_rs1[g] = cp_rs[j];
          if (h2[j] && still[j]) x_rs2[g] = cp_rs[j];
        end
      end
    end
    // Not: what dispatch looks at (fflags, frm, fcsr; menvcfg, senvcfg), satp, and one predicted to jump
    assign n_bg[g]   = n_csr[g] && !n_pt[g] && n_inst[g][31:22] != 10'd0 && n_inst[g][31:20] != 12'h180 &&
                       {n_inst[g][31:30], n_inst[g][27:20]} != 10'h00A;
    assign n_fst[g]  = n_fp[g] || n_fwe[g] || n_fuse[g][1];                // illegal while FS is off
    // Register numbers: x0 where there is none, f registers from 32 on
    assign n_ard[g]  = AW'({n_fwe[g], n_inst[g][11:7]});
    assign n_rs1[g]  = AW'(n_fuse[g][0] ? {1'b1, n_inst[g][19:15]} : n_u1[g] ? {1'b0, x_rs1[g]} : 6'd0);
    assign n_rs2[g]  = AW'(n_fuse[g][1] ? {1'b1, n_inst[g][24:20]} : n_u2[g] ? {1'b0, x_rs2[g]} : 6'd0);
    assign n_rs3[g]  = AW'(n_fuse[g][2] ? {1'b1, n_inst[g][31:27]} : 6'd0);

    // Both lists in the same order
    assign n_all[g] = {
      n_pc[g], n_ptgt[g], n_inst[g], n_raw[g], n_ck[g],
      n_c[g], n_pt[g], n_pthi[g], n_after[g], n_refetch[g], n_fault[g],
      n_aluop[g], n_src_a[g],
      n_src_b[g], n_reg_we[g], n_mem_re[g], n_mem_we[g], n_branch[g], n_jal[g], n_jalr[g], n_muldiv[g],
      n_word[g], n_csr[g], n_ecall[g], n_ebreak[g], n_mret[g], n_sret[g], n_wfi[g], n_sfence[g], n_fencei[g],
      n_amo[g], n_cbo[g], n_fence[g], n_ill[g], n_link[g], n_fst[g], n_frm[g], n_bg[g], n_cp[g], n_cp2[g],
      n_fp[g], n_fdiv[g], n_fsqrt[g], n_fdbl[g], n_fwe[g],
      n_fop[g], n_fmt[g], n_ard[g], n_rs1[g], n_rs2[g], n_rs3[g]};
    assign {
      q_pc[g], q_ptgt[g], q_inst[g], q_raw[g], q_ck[g],
      q_c[g], q_pt[g], q_pthi[g], q_after[g], q_refetch[g], q_fault[g],
      d_aluop[g], d_src_a[g],
      d_src_b[g], d_reg_we[g], d_mem_re[g], d_mem_we[g], d_branch[g], d_jal[g], d_jalr[g], d_muldiv[g],
      d_word[g], d_csr[g], d_ecall[g], d_ebreak[g], d_mret[g], d_sret[g], d_wfi[g], d_sfence[g], d_fencei[g],
      d_amo[g], d_cbo[g], d_fence[g], d_ill[g], d_link[g], d_fst[g], d_frm[g], d_bg[g], d_cp[g], d_cp2[g],
      d_fp[g], d_fdiv[g], d_fsqrt[g], d_fdbl[g], d_fwe[g],
      d_fop[g], d_fmt[g], d_ard[g], d_rs1[g], d_rs2[g], d_rs3[g]} = q_all[g];
  end

  // What stays moves up to slot 0, what fetch offers fills the rest
  logic [W-1:0]         st_v;                    // stays: slot i after moving up
  logic [W-1:0][DW-1:0] st_all, q_nx;
  logic [W-1:0]         q_nv;
  logic [1:0]           n_go, n_stay, n_off;     // how many leave, stay, are offered
  always_comb begin
    n_go  = 2'd0;
    n_off = 2'd0;
    for (int i = 0; i < W; i++) begin
      if (room[i])    n_go  = 2'(i + 1);         // (always the first ones)
      if (n_valid[i]) n_off = 2'(i + 1);
    end
    st_v   = '0;
    st_all = q_all;
    for (int i = 0; i < W; i++)
      for (int k = 0; k < W - i; k++)
        if (n_go == 2'(k)) begin st_v[i] = q_valid[i+k]; st_all[i] = q_all[i+k]; end
    n_stay = 2'd0;
    for (int i = 0; i < W; i++) if (st_v[i]) n_stay = 2'(i + 1);
    q_nv = st_v;
    q_nx = st_all;
    for (int i = 0; i < W; i++)
      for (int k = 0; k <= i; k++)
        if (n_stay == 2'(k)) begin q_nv[i] = n_valid[i-k]; q_nx[i] = n_all[i-k]; end
  end
  assign pop = (n_off > 2'(W) - n_stay) ? 2'(W) - n_stay : n_off;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        q_valid <= '0;
    else if (redirect) q_valid <= '0;
    else               q_valid <= q_nv;
  end
  always_ff @(posedge clk) q_all <= q_nx;        // no reset: guarded by q_valid

  // ===========================================================================
  // Dispatch: legality, and what each instruction needs
  // ===========================================================================
  logic             pbmte, cbo_inval_ok, cbo_cf_ok, cbo_inval_flush;
  logic [W-1:0]       d_cf, d_st, d_sys, d_rdwe, d_fbad, d_box;
  logic [W-1:0][1:0]  d_cls;
  logic [W-1:0][4:0]  d_rd;
  logic             fs_off;
  logic [2:0]       frm;
  for (genvar g = 0; g < W; g++) begin : g_need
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
  logic [RW:0]  rob_free;
  logic [W-1:0] rob_ok;                          // there is a place. The tables below are written then, whether it goes or not
  for (genvar g = 0; g < W; g++) begin : g_robok
    assign rob_ok[g] = rob_free > (RW+1)'(g);
  end
  logic [SW:0] sq_free, sq_tail;
  logic        sy_v, sy_bg;                      // a system instruction is in flight; others may go behind it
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
  assign fire = room & {W{!redirect}};
  // Each only together with those before it, a system instruction alone. One checkpoint
  // per cycle. `u_*`: what it and those before it take
  // (physical registers can't run out before the ROB does: `rv64_ooo_rename`)
  logic [W-1:0][1:0] u_st;
  logic [W-1:0]      u_cf2;                      // a second branch or jump
  for (genvar g = 0; g < W; g++) begin : g_room
    logic ok;
    assign ok = rob_ok[g] && (d_sys[g] || iq_space > 2'(g)) &&
                (!d_st[g]   || sq_free >= (SW+1)'(u_st[g])) &&
                (!d_cf[g]   || (ck_free_v && !u_cf2[g]));
    if (g == 0) begin : g_first
      assign u_st[g]  = {1'b0, d_st[g]};
      assign u_cf2[g] = 1'b0;
      assign room[g]  = q_valid[g] && (!sy_v || (sy_bg && !d_sys[g])) && ok;
    end else begin : g_next
      assign u_st[g]  = u_st[g-1] + {1'b0, d_st[g]};
      assign u_cf2[g] = d_cf[g] && (d_cf[g-1:0] != '0);
      assign room[g]  = room[g-1] && q_valid[g] && !d_sys[0] && !d_sys[g] && ok;
    end
  end

  logic [W-1:0][RW-1:0] d_rob;
  for (genvar g = 0; g < W; g++) begin : g_drob
    assign d_rob[g] = rob_tail[RW-1:0] + RW'(g);
  end
  // Of the instructions dispatched, how many ...
  function automatic logic [1:0] ones(input logic [W-1:0] x);
    ones = 2'd0;
    for (int i = 0; i < W; i++) ones = ones + {1'b0, x[i]};
  endfunction

  // Load-wait predictor: loads that once read ahead of an older store to the
  // same address, by PC. All forgotten every 32768 cycles.
  logic [2**DPW-1:0] lw_tab;
  logic [14:0]       lw_cnt;
  logic [W-1:0]      d_wait;
  logic [DPW-1:0]    lw_set;
  logic              rp_take;                    // the oldest instruction is such a load
  logic              sy_chg;                     // or a CSR instruction that must not have others behind it (below)
  for (genvar g = 0; g < W; g++) begin : g_wait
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
      if (rp_take || sy_chg) lw_tab[lw_set] <= 1'b1;
    end
  end

  // ===========================================================================
  // Rename
  // ===========================================================================
  localparam int WW = $clog2(W);
  logic [W-1:0][PW-1:0] d_s1, d_s2, d_s3, d_new, d_old;
  logic [W-1:0][2:0] dep;
  logic            ck_save;
  logic [WW-1:0]   ck_slot;                      // the branch or jump
  logic [W-1:0]    c_we, commit;
  logic [W-1:0][AW-1:0] c_rd;
  logic [W-1:0][PW-1:0] c_new, c_old;
  logic [KW-1:0]   x0_rck;
  assign ck_save = ((fire & d_cf) != '0);
  always_comb begin
    ck_slot = '0;
    for (int i = W - 1; i >= 0; i--) if (d_cf[i]) ck_slot = WW'(i);
  end

  rv64_ooo_rename #(.COPIES(COPIES), .ROB(ROB), .NA(NA), .RCK(RCK), .W(W)) u_rename (
    .clk      (clk),
    .rst_n    (rst_n),
    .fire     (fire),
    .rd_we    (d_rdwe),
    .rd       (d_ard),
    .rs1      (d_rs1),
    .rs2      (d_rs2),
    .rs3      (d_rs3),
    .cp       (d_cp),
    .cp2      (d_cp2),
    .rs1_p    (d_s1),
    .rs2_p    (d_s2),
    .rs3_p    (d_s3),
    .rs1_m    (d_m1),
    .rs2_m    (d_m2),
    .rd_p     (d_new),
    .old_p    (d_old),
    .src_dep  (dep),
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
  logic [W-1:0][PW-1:0] d_m1, d_m2;              // where d_r1, d_b1 .. are looked up: not this group's own results
  logic [NWK-1:0]       wk_v, wq_v;
  logic [NWK-1:0]       wk_e, wk_s;              // wk_v, known early: if `wk_s` only if the load in lookup hits
  logic [NWK-1:0][PW-1:0]  wk_tag, wq_tag;
  logic [W-1:0]         d_r1, d_r2, d_r3, d_e1, d_e2, d_e3;
  // Where the register file has a source: {written in the next cycle, by which port}. The port's bank keeps it
  // for good. By wakeup (below): load hit, [ALU 4,] special access, late load, DIV / FP divide / system, MUL / FP, ALU 1, ALU 0
  localparam logic [3*NWK-1:0]    WB = (NWK*3)'((W == 3) ? {3'd2, 3'd4, 3'd2, 3'd2, 3'd3, 3'd3, 3'd1, 3'd0}
                                                         : {3'd0, 3'd2, 3'd2, 3'd2, 3'd3, 3'd3, 3'd1, 3'd0});
  localparam logic [NWK-1:0]      WF = NWK'((W == 3) ? 8'b1110_0111 : 8'b0110_0111);
  localparam int NWR = 2 + W;                    // write ports of the register file
  localparam int BKW = $clog2(NWR);
  logic [NA+ROB-1:0][BKW-1:0] lvt;
  logic [W-1:0][4:0]    d_b1, d_b2, d_b3;
  // (without the load that hits in this cycle, the last of `wk`: known late, and the queue adds it itself)
  for (genvar g = 0; g < W; g++) begin : g_rdy
    logic [NWK-1:0] m1, m2, m3, u1, u2, u3;
    logic [2:0]     dp;
    assign dp = dep[g];
    for (genvar w = 0; w < NWK; w++) begin : g_w
      assign u1[w] = w < NWK - 1 && wk_e[w] && wk_s[w] && wk_tag[w] == d_m1[g];
      assign m1[w] = (w < NWK - 1 && wk_e[w] && !wk_s[w] && wk_tag[w] == d_m1[g]) || (wq_v[w] && wq_tag[w] == d_m1[g]);
      assign u2[w] = w < NWK - 1 && wk_e[w] && wk_s[w] && wk_tag[w] == d_m2[g];
      assign m2[w] = (w < NWK - 1 && wk_e[w] && !wk_s[w] && wk_tag[w] == d_m2[g]) || (wq_v[w] && wq_tag[w] == d_m2[g]);
      assign u3[w] = w < NWK - 1 && wk_e[w] && wk_s[w] && wk_tag[w] == d_s3[g];
      assign m3[w] = (w < NWK - 1 && wk_e[w] && !wk_s[w] && wk_tag[w] == d_s3[g]) || (wq_v[w] && wq_tag[w] == d_s3[g]);
    end
    // a source may be an earlier slot's result, just allocated
    assign d_r1[g] = (prdy[d_m1[g]] || m1 != '0) && !dp[0];
    assign d_e1[g] = (u1 != '0) && !dp[0];
    assign d_r2[g] = (prdy[d_m2[g]] || m2 != '0) && !dp[1];
    assign d_e2[g] = (u2 != '0) && !dp[1];
    assign d_r3[g] = (prdy[d_s3[g]] || m3 != '0) && !dp[2];
    assign d_e3[g] = (u3 != '0) && !dp[2];
    always_comb begin
      d_b1[g] = 5'(lvt[d_m1[g]]);
      d_b2[g] = 5'(lvt[d_m2[g]]);
      d_b3[g] = 5'(lvt[d_s3[g]]);
      for (int w = 0; w < NWK; w++) begin
        if (wq_v[w] && wq_tag[w] == d_m1[g]) d_b1[g] = {1'b0, WF[w], WB[3*w +: 3]};
        if (wq_v[w] && wq_tag[w] == d_m2[g]) d_b2[g] = {1'b0, WF[w], WB[3*w +: 3]};
        if (wq_v[w] && wq_tag[w] == d_s3[g]) d_b3[g] = {1'b0, WF[w], WB[3*w +: 3]};
      end
      for (int w = 0; w < NWK - 1; w++) begin
        if (wk_e[w] && wk_tag[w] == d_m1[g]) d_b1[g] = {WF[w], !WF[w], WB[3*w +: 3]};
        if (wk_e[w] && wk_tag[w] == d_m2[g]) d_b2[g] = {WF[w], !WF[w], WB[3*w +: 3]};
        if (wk_e[w] && wk_tag[w] == d_s3[g]) d_b3[g] = {WF[w], !WF[w], WB[3*w +: 3]};
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prdy <= '1;  wq_v <= '0;  wq_tag <= '0;
    end else begin
      wq_v   <= wk_v;
      wq_tag <= wk_tag;
      for (int w = 0; w < NWK; w++) if (wq_v[w]) prdy[wq_tag[w]] <= 1'b1;
      for (int s = 0; s < W; s++)   if (rob_ok[s] && d_rdwe[s]) prdy[d_new[s]] <= 1'b0;   // (free, if it doesn't go)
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
          ck_rob[i] <= d_rob[0] + RW'(ck_slot);
        end
    end
  end

  // ===========================================================================
  // Reorder buffer and payload, by ROB number
  // ===========================================================================
  // Commit side
  logic [RW-1:0]    lk_rob;                      // the load in the D$ lookup
  logic [4:0]           rb_fl   [ROB];                // FP flags raised
  logic [ROB-1:0]      rb_done, rb_we, rb_st, rb_amo;
  logic [ROB-1:0]      rb_fa;                       // flush after commit: wrongly predicted taken
  logic [ROB-1:0]      rb_c, rb_pthi;
  logic [ROB-1:0]      rb_fp;                       // FP arithmetic: rb_fl counts
  logic [ROB-1:0]      rb_rp, viol;                 // load that read too early: run again
  logic [ROB-1:0]      pl_box;                      // FLW
  // The rest is in tables (rv64_ooo_table, u_t_* below), read for commit by the W oldest and
  // for issue by the port's instruction

  logic [W-1:0][31:0] d_ctl;
  logic [W-1:0][1:0]  d_cbop;                       // CBO: {write back, invalidate}
  logic [W-1:0][SW:0] d_sqpos;
  logic [W-1:0][31:0] d_raw;
  logic [W-1:0][9:0]  d_arch;
  logic [W-1:0][2:0]  d_kind;                       // port 0 may have to wait: {FP divide, MUL, DIV}
  logic [W-1:0]     d_fast;                       // result one cycle after issue
  logic [W-1:0][8:0]  d_fpc;
  for (genvar g = 0; g < W; g++) begin : g_ctl
    if (g == 0) begin : g_0 assign d_sqpos[g] = sq_tail; end
    else        begin : g_1 assign d_sqpos[g] = d_sqpos[g-1] + (SW+1)'(d_st[g-1]); end
    assign d_raw[g]   = q_c[g] ? {16'b0, q_raw[g]} : q_inst[g];
    assign d_arch[g]  = {q_inst[g][19:15], d_rd[g]};
    assign d_kind[g]  = {d_fdiv[g], d_muldiv[g] && !q_inst[g][14], d_muldiv[g] && q_inst[g][14]};
    assign d_fast[g]  = d_rdwe[g] && !d_kind[g][0] && !d_kind[g][1] && !d_fp[g];
    assign d_fpc[g]   = {d_fp[g], d_fdiv[g], d_fsqrt[g], d_fdbl[g], d_fop[g]};
    assign d_cbop[g]  = !d_cbo[g] ? 2'b00 : {q_inst[g][21:20] != 2'd0 || cbo_inval_flush, q_inst[g][21:20] != 2'd1};
    // {cbo, fence, amo_op, amo or fence, we, funct3, word (atomics: rl), div, mul, link, jalr, jal, branch, pt, src_b, src_a, alu_op}
    assign d_ctl[g] = {d_cbop[g], d_fence[g], q_inst[g][31:27], d_amo[g] || d_fence[g], d_mem_we[g], q_inst[g][14:12], d_word[g] || (d_amo[g] && q_inst[g][25]),
                       d_muldiv[g] &&  q_inst[g][14], d_muldiv[g] && !q_inst[g][14], d_link[g],
                       d_jalr[g], d_jal[g], d_branch[g], q_pt[g], d_src_b[g], d_src_a[g], d_aluop[g]};
  end

  // Read numbers: the issue ports with an ALU (0, 1, 4) and the W oldest
  logic [W-1:0][RW-1:0]  ra_alu;
  assign ra_alu[1:0] = i_rob[1:0];
  if (W == 3) begin : g_ra4
    assign ra_alu[2] = i_rob[4];
  end
  localparam int RGW = 2 * PW + AW;              // {rd, new, old}
  localparam int PSW = SW + 1 + KW;              // {store-queue tail, rename checkpoint}
  logic [W-1:0][63:0]        h_pc, a_pc;         // h_*: the W oldest, a_*: ALU ports
  logic [W-1:0][31:0]        h_raw;
  logic [W-1:0][RGW-1:0]     d_reg, h_reg;
  logic [W-1:0][CK_IW:0]     d_ckk, h_ck;        // {after, predictor checkpoint}
  logic [CK_IW:0]            i0_ck;
  logic [NIP-1:0][31:0]      i_ctl;
  logic [W:0][31:0]          i_im;               // ALU ports, memory port
  logic [63:0]               i0_ptgt;
  logic [W-1:0][PSW-1:0]     d_pos;
  logic [3:0][PSW-1:0]       i_posx;             // ports 0, 2, 3, store address
  logic [9:0]                i0_arch;            // {rs1, rd}: branch training hints
  logic [8:0]                i0_fp;              // {fp, fdiv, fsqrt, double, op}
  for (genvar g = 0; g < W; g++) begin : g_dpl
    assign d_reg[g] = {d_ard[g], d_new[g], d_old[g]};
    assign d_ckk[g] = {q_after[g], q_ck[g]};
    assign d_pos[g] = {d_sqpos[g], ck_free};
  end
  logic                      sa_v, sa_s1_ld, sa_done, sa_retry;
  logic [1:0]                vs_done;            // stores finished      // the store-address port
  logic [1:0][RW-1:0]        vs_rob;
  logic [RW-1:0]             sa_rob;
  logic [PW-1:0]             sa_s1;
  logic [IXW-1:0]            sa_ix, sa_aix;
  logic [31:0]               sa_im;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0]               sa_ctl;
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(64), .NR(2*W)) u_t_pc (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (q_pc), .ra ({ra_alu, hw}), .rd ({a_pc, h_pc}));
  // (PC[16:1] once more, for rv64_dpf: less than another read port of 64 bits)
  logic [W-1:0][15:0]        d_lpc;
  logic [15:0]               lk_pc;
  for (genvar g = 0; g < W; g++) begin : g_lpc
    assign d_lpc[g] = q_pc[g][16:1];
  end
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(16), .NR(1)) u_t_lpc (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_lpc), .ra (lk_rob), .rd (lk_pc));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(32), .NR(W)) u_t_raw (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_raw), .ra (hw), .rd (h_raw));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(RGW), .NR(W)) u_t_reg (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_reg), .ra (hw), .rd (h_reg));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(CK_IW+1), .NR(W+1)) u_t_ck (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_ckk), .ra ({i_rob[0], hw}), .rd ({i0_ck, h_ck}));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(32), .NR(W+2)) u_t_imm (                   // sign-extended on use
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_imm32), .ra ({sa_rob, i_rob[2], ra_alu}), .rd ({sa_im, i_im}));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(32), .NR(NIP+1)) u_t_ctl (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_ctl), .ra ({sa_rob, i_rob}), .rd ({sa_ctl, i_ctl}));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(64), .NR(1)) u_t_ptgt (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (q_ptgt), .ra (i_rob[0]), .rd (i0_ptgt));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(PSW), .NR(4)) u_t_pos (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_pos), .ra ({sa_rob, i_rob[3], i_rob[2], i_rob[0]}), .rd (i_posx));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(10), .NR(1)) u_t_arch (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_arch), .ra (i_rob[0]), .rd (i0_arch));
  rv64_ooo_table #(.ROB(ROB), .W(W), .DW(9), .NR(1)) u_t_fp (
    .clk (clk), .we (rob_ok), .wa (d_rob[0]), .wd (d_fpc), .ra (i_rob[0]), .rd (i0_fp));

  // Completions
  logic [W-2:0]   x1_v;                          // ALU ports 1 and 4
  logic [W-2:0][RW-1:0] x1_rob;
  logic        mu_v, dv_fin, wbm_v, ag_done, sd_done, fp_v, fd_fin, x0_wr;
  logic [RW-1:0]  fp_rob, fd_rob;
  logic [RW-1:0]  x0_rob, mu_rob, dv_rob, wbm_rob, ag_rob, sd_rob;
  logic        x0_mul, x0_div;

  logic hv_n;                                    // something is left behind those that commit now
  always_comb begin
    hv_n = head_valid && !commit[0];
    for (int k = 1; k < W; k++) if (commit[k-1] && !commit[k]) hv_n = hw_v[k];
    if (commit[W-1]) hv_n = (rob_head + (RW+1)'(W)) != rob_tail;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rob_head <= '0;  rob_tail <= '0;  head_valid <= 1'b0;
      rb_done <= '0;  rb_we <= '0;  rb_st <= '0;  rb_amo <= '0;  rb_fa <= '0;
      rb_c <= '0;  rb_pthi <= '0;  rb_rp <= '0;
      rb_fp <= '0;  pl_box <= '0;
    end else begin
      rb_rp <= rb_rp | viol;
      if (x0_wr && !x0_cf)            rb_done[x0_rob]  <= 1'b1;
      if (y0_v)                       rb_done[y0_rob]  <= 1'b1;    // (nothing behind it commits earlier)
      if (fp_v)                       rb_done[fp_rob]  <= 1'b1;
      if (fd_fin)                     rb_done[fd_rob]  <= 1'b1;
      for (int k = 0; k < W - 1; k++) if (x1_v[k]) rb_done[x1_rob[k]] <= 1'b1;
      if (mu_v)                       rb_done[mu_rob]  <= 1'b1;
      if (dv_fin)                     rb_done[dv_rob]  <= 1'b1;
      if (wbm_v)                      rb_done[wbm_rob] <= 1'b1;
      if (ag_done)                    rb_done[ag_rob]  <= 1'b1;
      for (int p = 0; p < 2; p++) if (vs_done[p]) rb_done[vs_rob[p]] <= 1'b1;
      if (sd_done)                    rb_done[sd_rob]  <= 1'b1;
      for (int s = 0; s < W; s++) begin
        if (rob_ok[s]) begin                     // (a free place may take anything)
          rb_done[d_rob[s]] <= 1'b0;
          rb_rp[d_rob[s]]   <= 1'b0;
          rb_we[d_rob[s]]   <= d_rdwe[s];
          rb_st[d_rob[s]]   <= d_st[s] && !d_sys[s];
          rb_amo[d_rob[s]]  <= d_amo[s] || d_fence[s];
          rb_fa[d_rob[s]]   <= q_pt[s] && !d_cf[s] && !d_sys[s];
          rb_c[d_rob[s]]    <= q_c[s];
          rb_pthi[d_rob[s]] <= q_pthi[s];
          pl_box[d_rob[s]]  <= d_box[s];
          rb_fp[d_rob[s]]   <= d_fp[s];
        end
      end
      rob_head <= rob_head + (RW+1)'(ones(commit));
      // (rob_head != rob_tail, worked out a cycle ahead: interrupts and squashes begin with it)
      head_valid <= !flush && (hv_n || fire != '0);
      if (flush)     rob_tail <= rob_head;       // (nothing commits in the same cycle)
      else if (kill) rob_tail <= rob_head + {1'b0, kill_age} + 1'b1;
      else           rob_tail <= rob_tail + (RW+1)'(ones(fire));
    end
  end

  // ===========================================================================
  // Issue
  // ===========================================================================
  /* verilator lint_off UNUSEDSIGNAL */          // (port 3 has one source, no result)
  logic [NIP-1:0]      i_v, i_s1_ld, i_s2_ld;
  logic [NIP-1:0][RW-1:0] i_rob;
  logic [NIP-1:0][PW-1:0] i_s1, i_s2, i_d;
  logic [NIP-1:0][4:0]    i_b1, i_b2;            // where the register file has the source
  logic [4:0]             i_b3, sa_b1;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [IXW-1:0]  i_ix, ag_ix, lk_ix;
  logic            iq_ag_done, iq_ag_late, iq_ag_retry, iq_lk_done, iq_lk_retry, iq_st_data, old_v;
  logic [RW-1:0]   old_rob;
  logic            div_ok, mem_ok, lk_hit, fdiv_ok, mul_ok, i_s3_ld;
  logic [PW-1:0]   i_s3;
  logic            ln_go, ln_hold;
  logic [PW-1:0]   ln_tag;
  logic [W-1:0]    i_wk, i_we, i_ws;
  logic [PW-1:0]      lk_tag;
  logic [63:0]     ld_val;                       // load align stage: EX bypass

  rv64_ooo_iq #(.ROB(ROB), .NA(NA), .ENTRIES(IQ), .NWK(NWK-1), .W(W),
              .WB(WB[3*NWK-4:0]), .WF(WF[NWK-2:0]), .LB(WB[3*NWK-1 -: 3])) u_iq (
    .clk       (clk),
    .rst_n     (rst_n),
    .rob_head  (h0),
    .d_valid   (fire & ~d_sys),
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
    .d_e1      (d_e1),
    .d_e2      (d_e2),
    .d_e3      (d_e3),
    .d_b1      (d_b1),
    .d_b2      (d_b2),
    .d_b3      (d_b3),
    .d_d       (d_new),
    .space     (iq_space),
    .wk_s      (wk_s[NWK-2:0]),
    .wk_v      (wk_e[NWK-2:0]),                  // (all but load hits: it knows those)
    .wk_tag    (wk_tag[NWK-2:0]),
    .ld_tag    (lk_tag),
    .ln_go     (ln_go),
    .ln_tag    (ln_tag),
    .ln_hold   (ln_hold),
    .ld_hit    (lk_hit),
    .p0_wait   ({!fdiv_ok, !mul_ok, !div_ok}),
    .i_wk      (i_wk),
    .i_we      (i_we),
    .i_ws      (i_ws),
    .mem_ok    (mem_ok),
    .i_valid   (i_v),
    .i_rob     (i_rob),
    .i_s1      (i_s1),
    .i_s2      (i_s2),
    .i_s1_ld   (i_s1_ld),
    .i_s2_ld   (i_s2_ld),
    .i_b1      (i_b1),
    .i_b2      (i_b2),
    .i_b3      (i_b3),
    .sa_b1     (sa_b1),
    .i_s3      (i_s3),
    .i_s3_ld   (i_s3_ld),
    .i_d       (i_d),
    .i_ix      (i_ix),
    .sa_hold   (sy_rd),
    .sa_valid  (sa_v),
    .sa_rob    (sa_rob),
    .sa_s1     (sa_s1),
    .sa_s1_ld  (sa_s1_ld),
    .sa_ix     (sa_ix),
    .sa_done   (sa_done),
    .sa_retry  (sa_retry),
    .sa_aix    (sa_aix),
    .ag_done       (iq_ag_done),
    .ag_late       (iq_ag_late),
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

  // Register file. Reads: port 0, port 1, memory (2 each), store data, port 4 (2), commit trace (W), store address,
  // port 0's third operand.
  // Writes: port 0, port 1, loads, MUL / DIV / FP / system, port 4.
  localparam int NRC = 3 + 2 * W;                // where the commit trace begins
  localparam int NRD = NRC + W + 1 + (FPU ? 1 : 0);
  logic [NRD-1:0][PW-1:0]  pr_ra;
  logic [NRD-1:0][BKW:0]   pr_src;
  logic [NRD-1:0][63:0] pr_rd;
  logic [63:0]          rd_s3;
  logic [NWR-1:0]         pr_we;
  logic [NWR-1:0][PW-1:0] pr_wa;
  logic [NWR-1:0][63:0]   pr_wd;                 // written now
  logic             sy_rd;                       // the store-address port's read port is taken for
  logic [PW-1:0]       sy_ra, sy_s1;              // a system instruction's operand (sy_ra: 0 when not)
  if (FPU) begin : g_rd3
    assign pr_ra[NRD-1]  = i_s3;
    assign pr_src[NRD-1] = {i_b3[3], i_b3[BKW-1:0]};
    assign rd_s3        = pr_op[NRD-1];
  end else begin : g_no_rd3
    assign rd_s3        = 64'b0;
  end
  assign pr_ra[6:0] = {i_s2[3], i_s2[2], i_s1[2], i_s2[1], i_s1[1], i_s2[0], i_s1[0]};
  assign pr_src[6:1] = {i_b2[3][3], i_b2[3][BKW-1:0], i_b2[2][3], i_b2[2][BKW-1:0], i_b1[2][3], i_b1[2][BKW-1:0],
                        i_b2[1][3], i_b2[1][BKW-1:0], i_b1[1][3], i_b1[1][BKW-1:0], i_b2[0][3], i_b2[0][BKW-1:0]};
  assign pr_src[0]   = {i_b1[0][3], i_b1[0][BKW-1:0]};
  if (W == 3) begin : g_rd4
    assign pr_ra[8:7]  = {i_s2[4], i_s1[4]};
    assign pr_src[8:7] = {i_b2[4][3], i_b2[4][BKW-1:0], i_b1[4][3], i_b1[4][BKW-1:0]};
  end
  assign pr_ra[NRC +: W] = c_new;
  assign pr_ra[NRC + W]  = sa_s1 | sy_ra;         // (never both; p0's bank is 0)
  assign pr_src[NRC +: W] = '0;
  assign pr_src[NRC + W]  = {sa_b1[3], sa_b1[BKW-1:0] | lvt[sy_ra]};
  rv64_ooo_prf #(.ROB(ROB), .NA(NA), .NR(NRD), .L0(NRC), .NL(W), .NW(NWR)) u_prf (
    .clk (clk), .rst_n (rst_n), .ra (pr_ra), .src (pr_src), .lvt (lvt), .rd (pr_rd), .we (pr_we), .wa (pr_wa), .wd (pr_wd),
    /* verilator lint_off PINCONNECTEMPTY */
    .wr ()                                       // (EX has its own copy: ex_wr)
    /* verilator lint_on PINCONNECTEMPTY */
  );

  // The write registers once more, for EX: there they have thirty readers, and as many in the register file
  (* keep = "true" *) logic [NWR-1:0][63:0] ex_wr;
  always_ff @(posedge clk) ex_wr <= pr_wd;

  // What the operand registers get: what was read, or without EX_WR a result that is only just being worked out
  logic [NRD-1:0][63:0] pr_op;
  logic [NRD-1:0][4:0]  pr_b;                    // where each port's value is, as in the issue queue
  always_comb begin
    pr_b = '0;
    pr_b[6:0]     = {i_b2[3], i_b2[2], i_b1[2], i_b2[1], i_b1[1], i_b2[0], i_b1[0]};
    if (W == 3) pr_b[8:7] = {i_b2[NIP-1], i_b1[NIP-1]};
    pr_b[NRC + W] = sa_b1;
    if (FPU) pr_b[NRD-1] = i_b3;
  end
  for (genvar r = 0; r < NRD; r++) begin : g_op
    logic [63:0] f;
    always_comb begin
      f = 64'b0;
      for (int w = 0; w < NWR; w++) if (pr_b[r][2:0] == 3'(w)) f = f | mx_w[w];
    end
    assign pr_op[r] = (!EX_WR && pr_b[r][4]) ? f : pr_rd[r];
  end

  // Where an operand comes from in EX, one-hot: {the write registers, align stage, read at issue}. Known at issue
  localparam int OSW = NWR + 2;
  logic [NIP-1:0][OSW-1:0] i_o1, i_o2;
  logic [OSW-1:0]          i_o3, sa_o1;
  for (genvar p = 0; p < NIP; p++) begin : g_os
    for (genvar w = 0; w < NWR; w++) begin : g_w
      assign i_o1[p][2+w] = EX_WR && i_b1[p][4] && i_b1[p][2:0] == 3'(w);
      assign i_o2[p][2+w] = EX_WR && i_b2[p][4] && i_b2[p][2:0] == 3'(w);
    end
    assign i_o1[p][1:0] = {i_s1_ld[p], !i_s1_ld[p] && !(EX_WR && i_b1[p][4])};
    assign i_o2[p][1:0] = {i_s2_ld[p], !i_s2_ld[p] && !(EX_WR && i_b2[p][4])};
  end
  for (genvar w = 0; w < NWR; w++) begin : g_os3
    assign i_o3[2+w]  = EX_WR && i_b3[4]  && i_b3[2:0]  == 3'(w);
    assign sa_o1[2+w] = EX_WR && sa_b1[4] && sa_b1[2:0] == 3'(w);
  end
  assign i_o3[1:0]  = {i_s3_ld,  !i_s3_ld  && !(EX_WR && i_b3[4])};
  assign sa_o1[1:0] = {sa_s1_ld, !sa_s1_ld && !(EX_WR && sa_b1[4])};

  // ===========================================================================
  // EX, port 0: ALU, branches, MUL, DIV, floating point
  // ===========================================================================
  logic        x0_word, x0_link, x0_pt;
  logic [OSW-1:0] x0_o1, x0_o2, x0_o3;
  logic [PW-1:0]  x0_d;
  logic [63:0] x0_r1, x0_r2, x0_op1, x0_op2, x0_imm, x0_ptgt;
  logic [7:0]  x0_aluop;
  logic [1:0]  x0_src_a;
  logic        x0_src_b;
  logic [2:0]  x0_f3;
  logic [SW:0] x0_sq;
  logic        x0_fp, x0_fdiv, x0_fsqrt, x0_fdbl;
  logic [4:0]  x0_fop;
  logic [63:0] x0_r3, x0_op3;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] c0;
  /* verilator lint_on UNUSEDSIGNAL */
  assign c0 = i_ctl[0];
  logic [31:0] i0_im;
  assign i0_im = i_im[0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x0_v <= 1'b0;  x0_rob <= '0;  x0_d <= '0;  x0_r1 <= 64'b0;  x0_r2 <= 64'b0;
      x0_o1 <= '0;  x0_o2 <= '0;  x0_imm <= 64'b0;  x0_pc <= 64'b0;  x0_ptgt <= 64'b0;
      x0_aluop <= 8'd0;  x0_src_a <= 2'd0;  x0_src_b <= 1'b0;  x0_f3 <= 3'd0;  x0_word <= 1'b0;
      x0_link <= 1'b0;  x0_pt <= 1'b0;  x0_branch <= 1'b0;  x0_jal <= 1'b0;  x0_jalr <= 1'b0;
      x0_mul <= 1'b0;  x0_div <= 1'b0;  x0_c <= 1'b0;  x0_after <= 1'b0;  x0_ck <= '0;
      x0_rck <= '0;  x0_sq <= '0;  x0_rd <= 5'd0;  x0_rs1 <= 5'd0;
      x0_r3 <= 64'b0;  x0_o3 <= '0;  {x0_fp, x0_fdiv, x0_fsqrt, x0_fdbl, x0_fop} <= '0;
    end else begin
      x0_v     <= i_v[0];
      x0_rob   <= i_rob[0];
      x0_d     <= i_d[0];
      x0_r1    <= pr_op[0];
      x0_r2    <= pr_op[1];
      x0_o1    <= i_o1[0];
      x0_o2    <= i_o2[0];
      x0_r3    <= rd_s3;
      x0_o3    <= i_o3;
      {x0_fp, x0_fdiv, x0_fsqrt, x0_fdbl, x0_fop} <= i0_fp;
      x0_imm   <= {{32{i0_im[31]}}, i0_im};
      x0_pc    <= a_pc[0];
      x0_ptgt  <= i0_ptgt;
      {x0_f3, x0_word, x0_div, x0_mul, x0_link, x0_jalr, x0_jal, x0_branch, x0_pt, x0_src_b,
       x0_src_a, x0_aluop} <= c0[21:0];
      x0_c              <= rb_c[i_rob[0]];
      {x0_after, x0_ck} <= i0_ck;
      {x0_sq, x0_rck}   <= i_posx[0];
      {x0_rs1, x0_rd}   <= i0_arch;
    end
  end

  always_comb begin
    x0_op1 = (x0_r1 & {64{x0_o1[0]}}) | (ld_val & {64{x0_o1[1]}});
    x0_op2 = (x0_r2 & {64{x0_o2[0]}}) | (ld_val & {64{x0_o2[1]}});
    x0_op3 = (x0_r3 & {64{x0_o3[0]}}) | (ld_val & {64{x0_o3[1]}});
    for (int w = 0; w < NWR; w++) begin
      x0_op1 = x0_op1 | (ex_wr[w] & {64{x0_o1[2+w]}});
      x0_op2 = x0_op2 | (ex_wr[w] & {64{x0_o2[2+w]}});
      x0_op3 = x0_op3 | (ex_wr[w] & {64{x0_o3[2+w]}});
    end
  end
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

  // MUL: product at the end of EX, written in the next cycle. Its registers have no reset, and the product is
  // stored whole: so FPGAs can use those inside the DSP blocks. (As rv64_mul otherwise)
  logic [63:0]  mu_q, mx_a, mx_b;
  logic [1:0]   mu_op;
  logic         mu_word;
  /* verilator lint_off UNUSEDSIGNAL */          // (its top 2 bits are copies of the sign)
  logic signed [129:0] mu_p;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [64:0]  mx_ax, mx_bx;
  // A result that is only just being worked out. (Everybody else takes it from the write register a cycle later)
  logic [63:0]  mx_fa, mx_fb;
  logic [NWR-1:0][63:0] mx_w;
  assign mx_w[3:0] = {mu_v ? mu_q : fp_y, ld_val, x1_y[0], x0_link ? x0_seq : x0_y};
  if (W == 3) begin : g_mx4
    assign mx_w[4] = x1_y[1];
  end
  always_comb begin
    mx_fa = 64'b0;  mx_fb = 64'b0;
    for (int w = 0; w < NWR; w++) begin
      if (i_b1[0][2:0] == 3'(w)) mx_fa = mx_fa | mx_w[w];
      if (i_b2[0][2:0] == 3'(w)) mx_fb = mx_fb | mx_w[w];
    end
  end
  assign mx_ax = {(x0_f3[1:0] == 2'b01 || x0_f3[1:0] == 2'b10) && mx_a[63], mx_a};      // MULH, MULHSU
  assign mx_bx = {(x0_f3[1:0] == 2'b01) && mx_b[63], mx_b};                             // MULH
  assign mu_q  = mu_word ? {{32{mu_p[31]}}, mu_p[31:0]} : (mu_op == 2'b00) ? mu_p[63:0] : mu_p[127:64];
  always_ff @(posedge clk) begin
    mx_a    <= i_b1[0][4] ? mx_fa : pr_rd[0];
    mx_b    <= i_b2[0][4] ? mx_fb : pr_rd[1];
    mu_p    <= $signed(mx_ax) * $signed(mx_bx);
    mu_op   <= x0_f3[1:0];
    mu_word <= x0_word;
  end
  logic [PW-1:0]  mu_d;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mu_v <= 1'b0;  mu_rob <= '0;  mu_d <= '0;
    end else begin
      mu_v   <= x0_live && x0_mul;
      mu_rob <= x0_rob;
      mu_d   <= x0_d;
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
  // EX, ports 1 and 4: ALU
  // ===========================================================================
  logic [W-2:0][PW-1:0]  x1_d;
  logic [W-2:0][63:0]    x1_y;
  for (genvar k = 0; k < W - 1; k++) begin : g_x1
    localparam int P  = (k == 0) ? 1 : 4;        // issue port
    localparam int RD = (k == 0) ? 2 : 7;        // its first register-file read port
    logic        src_b;
    logic [OSW-1:0] o1, o2;
    logic [63:0] r1, r2, op1, op2, imm, pc, a, b;
    logic [7:0]  aluop;
    logic [1:0]  src_a;
    logic [31:0] im;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] ctl;
    /* verilator lint_on UNUSEDSIGNAL */
    assign im  = i_im[k+1];
    assign ctl = i_ctl[P];
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        x1_v[k] <= 1'b0;  x1_rob[k] <= '0;  x1_d[k] <= '0;  r1 <= 64'b0;  r2 <= 64'b0;
        o1 <= '0;  o2 <= '0;  imm <= 64'b0;  pc <= 64'b0;
        aluop <= 8'd0;  src_a <= 2'd0;  src_b <= 1'b0;
      end else begin
        x1_v[k]   <= i_v[P];
        x1_rob[k] <= i_rob[P];
        x1_d[k]   <= i_d[P];
        r1        <= pr_op[RD];
        r2        <= pr_op[RD+1];
        o1        <= i_o1[P];
        o2        <= i_o2[P];
        imm       <= {{32{im[31]}}, im};
        pc        <= a_pc[k+1];
        {src_b, src_a, aluop} <= ctl[10:0];
      end
    end
    always_comb begin
      op1 = (r1 & {64{o1[0]}}) | (ld_val & {64{o1[1]}});
      op2 = (r2 & {64{o2[0]}}) | (ld_val & {64{o2[1]}});
      for (int w = 0; w < NWR; w++) begin
        op1 = op1 | (ex_wr[w] & {64{o1[2+w]}});
        op2 = op2 | (ex_wr[w] & {64{o2[2+w]}});
      end
    end
    assign a   = (src_a == SRC_A_PC) ? pc : (src_a == SRC_A_ZERO) ? 64'b0 : op1;
    assign b   = (src_b == SRC_B_IMM) ? imm : op2;
    rv64_alu u_alu (.op (aluop), .a (a), .b (b), .y (x1_y[k]));
  end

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
  logic [W-1:0][31:0] tr_addr;
  logic [W-1:0][7:0]  tr_be;
  logic [W-1:0][63:0] tr_data;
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
  logic [SW+KW:0]         i_pos, s_pos, sa_pos;
  logic [31:0]            s_ctl, m_ctl, m_im;
  /* verilator lint_on UNUSEDSIGNAL */
  assign i_pos = i_posx[1];
  assign s_pos = i_posx[2];
  assign sa_pos = i_posx[3];
  assign s_ctl = i_ctl[3];
  assign m_ctl = i_ctl[2];
  assign m_im  = i_im[W];

  rv64_ooo_lsu #(.ROB(ROB), .NA(NA), .IQ(IQ), .SQ(SQ), .LMQ(LMQ), .MSHRS(MSHRS),
                 .DC_SETS(DC_SETS), .DC_WAYS(DC_WAYS), .DPF(DPF), .W(W)) u_lsu (
    .lk_rob       (lk_rob),
    .lk_pc        (lk_pc),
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
    .sq_alloc     (ones(fire & d_st)),
    .d_free       (rob_ok),
    .d_rob        (d_rob),
    .sq_tail      (sq_tail),
    .sq_free      (sq_free),
    .i_ready      (mem_ok),
    .i_valid      (i_v[2]),
    .i_rob        (i_rob[2]),
    .i_d          (i_d[2]),
    .i_op1        (pr_op[4]),
    .i_op2        (pr_op[5]),
    .i_ix         (i_ix),
    .i_o1         (i_o1[2]),
    .i_o2         (i_o2[2]),
    .wr           (ex_wr),
    .i_imm        ({{32{m_im[31]}}, m_im}),
    .i_funct3     (m_ctl[21:19]),
    .i_box        (pl_box[i_rob[2]]),
    .i_we         (m_ctl[22]),
    .i_amo        (m_ctl[23]),
    .i_amo_op     (m_ctl[28:24]),
    .i_rl         (m_ctl[18]),
    .i_cbo        (m_ctl[31:30]),
    .i_fence      (m_ctl[29]),
    .i_sq         (i_pos[SW+KW:KW]),
    .b_valid      (sa_v),
    .b_i_rob      (sa_rob),
    .b_i_op1      (pr_op[NRC + W]),
    .b_i_o1       (sa_o1),
    .b_i_ix       (sa_ix),
    .b_i_imm      ({{32{sa_im[31]}}, sa_im}),
    .b_i_size     (sa_ctl[20:19]),
    .b_i_sq       (sa_pos[SW+KW-1:KW]),
    .iq_b_done    (sa_done),
    .iq_b_retry   (sa_retry),
    .iq_b_ix      (sa_aix),
    .vs_done      (vs_done),
    .vs_rob       (vs_rob),
    .old_v        (old_v),
    .old_rob      (old_rob),
    .iq_ag_done   (iq_ag_done),
    .iq_ag_late   (iq_ag_late),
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
    .s_op         (pr_op[6]),
    .s_o          (i_o2[3]),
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
  // The operand is read as soon as it is there: a cycle after `prdy` says so the store-address port pauses.
  // It executes when it is the oldest
  logic          sy_got, sy_head, sy_young, sy_rdy;
  logic [RW-1:0] sy_rob, sy_age;
  assign sy_rdy   = sy_v && (sy_st == Y_WAIT) && !sy_got && !sy_rd && prdy[sy_s1];
  assign sy_head  = head_valid && (sy_rob == h0);
  assign sy_age   = sy_rob - h0;
  assign sy_young = sy_age > kill_age;
  // Younger instructions may be running behind it. If it changes how they are translated or whether they are
  // legal, the cycle after it squashes them (nothing commits in that cycle), and next time it goes alone (`lw_tab`).
  // Every CSR write has such a cycle: `irq_pending` still is what the old state allowed
  logic       sy_chk, p3_busy;
  logic [4:0] sy_env, sy_env_q;
  assign sy_env = {d_priv, sum, mxr, fs_off};
  assign sy_chg = sy_chk && (sy_env != sy_env_q);
  // Its result needs the register-file port of MUL, DIV and FP
  assign p3_busy = mu_v || fp_v || dv_fin || fd_fin;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sy_chk <= 1'b0;  sy_env_q <= '0;
    end else begin
      sy_chk   <= sy_commit && sy_bg && csr_wr;
      sy_env_q <= sy_env;
    end
  end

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
          sy_commit = !sy_fencei && !p3_busy;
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
      sy_v <= 1'b0;  sy_st <= Y_WAIT;  sy_bg <= 1'b0;  sy_got <= 1'b0;  sy_rd <= 1'b0;  sy_ra <= '0;  sy_rob <= '0;
      {sy_csr, sy_ecall, sy_ebreak, sy_mret, sy_sret, sy_wfi, sy_sfence, sy_fencei, sy_illegal} <= '0;
      {sy_refetch, sy_pt, sy_pthi, sy_c, sy_after, sy_rdwe} <= '0;
      sy_fault <= 2'd0;  sy_ftval <= 64'b0;  sy_raw <= 32'b0;  sy_inst <= 32'b0;  sy_pc <= 64'b0;
      sy_op <= 64'b0;  sy_s1 <= '0;  sy_d <= '0;  sy_ck <= '0;
    end else if (fire[0] && d_sys[0]) begin
      sy_v       <= 1'b1;
      sy_st      <= Y_WAIT;
      sy_bg      <= d_bg[0] && !d_wait[0];
      sy_rob     <= d_rob[0];
      sy_got     <= d_rs1[0] == '0;              // (x0, or none)
      sy_rd      <= 1'b0;  sy_ra <= '0;
      sy_op      <= 64'b0;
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
    end else if (flush || (kill && sy_young) || sy_commit) begin
      sy_v  <= 1'b0;
      sy_st <= Y_WAIT;
      sy_rd <= 1'b0;  sy_ra <= '0;
    end else if (sy_v) begin
      case (sy_st)
        Y_WAIT: begin
          sy_rd <= sy_rdy;
          sy_ra <= sy_rdy ? sy_s1 : '0;
          if (sy_rd) begin
            sy_op  <= pr_rd[NRC + W];
            sy_got <= 1'b1;
          end
          if (sy_head && sy_got) sy_st <= Y_EXEC;
        end
        Y_EXEC: if (sy_fault == 2'd3) sy_st <= Y_WALK;            // (else it has finished, or waits for the port)
                else if (sy_fencei)   sy_st <= Y_FLUSH;
        default: ;
      endcase
    end
  end

  // ===========================================================================
  // Commit
  // ===========================================================================
  logic        exc_take, trap, c_hold;
  logic [W-1:0] c_ok;
  logic [63:0] irq_cause, cause, tval;
  assign c_hold   = fa_pend || sy_chk;           // the instruction before may still squash all others
  assign irq_take = irq_pending && head_valid && !sp_lock && !c_hold &&
                    (!sy_v || sy_st == Y_WAIT);
  assign exc_take = head_valid && ex_v && (ex_rob == h0) && rb_done[h0] && !irq_take && !c_hold;
  assign rp_take  = head_valid && rb_rp[h0] && !irq_take && !c_hold;
  assign lw_set   = sy_chk ? sy_pc[DPW:1] : hpc[DPW:1];
  // Together with the oldest go those behind it, unless one of them has to be alone
  for (genvar g = 0; g < W; g++) begin : g_cok
    logic          ok;
    logic [RW-1:0] n;
    assign n  = hw[g];
    assign ok = hw_v[g] && rb_done[n] && !(ex_v && ex_rob == n) && !rb_rp[n];   // (system instructions are never `rb_done`)
    if (g == 0) begin : g_0
      assign c_ok[g]   = ok && !irq_take && !c_hold;
      assign commit[g] = c_ok[g] || sy_commit;
    end else begin : g_1
      assign c_ok[g]   = c_ok[g-1] && ok && !rb_fa[h0] && !rb_fa[n];
      assign commit[g] = c_ok[g];
    end
  end
  assign c_any    = commit[0];
  logic [W-1:0]    c_st;                         // stores
  assign c_store  = ones(commit & c_st);

  logic [W-1:0][4:0] c_fl;
  logic [W-1:0]      c_fpr;                      // an f register is written
  logic [4:0]        c_flags;
  logic              c_fwe;
  for (genvar g = 0; g < W; g++) begin : g_cw
    logic [RW-1:0]  n;
    logic [RGW-1:0] rr;
    logic [4:0]     fl;
    assign n        = hw[g];
    assign rr       = h_reg[g];
    assign fl       = rb_fl[n];
    assign c_st[g]  = rb_st[n];
    assign c_rd[g]  = rr[2*PW +: AW];
    assign c_new[g] = rr[PW +: PW];
    assign c_old[g] = rr[0 +: PW];
    assign c_we[g]  = commit[g] && rb_we[n];
    assign c_fl[g]  = (commit[g] && rb_fp[n]) ? fl : 5'b0;
    assign c_fpr[g] = c_we[g] && rr[2*PW+AW-1];
  end
  // FP flags and FS change here, not when the instruction executes
  assign c_fwe = FPU && (c_fpr != '0);
  always_comb begin
    c_flags = 5'b0;
    for (int i = 0; i < W; i++) c_flags = c_flags | c_fl[i];
  end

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
  logic [CK_IW:0]   hck, hckn;                   // of the oldest; of the last one that commits
  /* verilator lint_on UNUSEDSIGNAL */
  assign hpc  = h_pc[0];
  assign hck  = h_ck[0];
  always_comb begin
    hckn = h_ck[0];
    for (int i = 1; i < W; i++) if (commit[i]) hckn = h_ck[i];
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fa_pend <= 1'b0;  fa_pc <= 64'b0;  fa_kpc <= 64'b0;  fa_after <= 1'b0;  fa_ck <= '0;
    end else begin
      fa_pend           <= c_ok[0] && rb_fa[h0];
      fa_pc             <= hpc + (rb_c[h0] ? 64'd2 : 64'd4);
      fa_kpc            <= hpc + (rb_pthi[h0] ? 64'd2 : 64'd0);
      {fa_after, fa_ck} <= hck;
    end
  end

  // ===========================================================================
  // Redirects and predictor
  // ===========================================================================
  logic sy_go;                                   // system instruction restarts fetch behind it
  assign flush = trap || sy_again || fa_pend || rp_take || sy_chg;
  assign sy_go = sy_commit && (sy_mret || sy_sret || sy_fencei || sy_sfence || satp_wr || sy_pt);
  assign redirect = flush || sy_go || kill;
  always_comb begin
    if (trap)          redirect_pc = trap_vec;
    else if (fa_pend)  redirect_pc = fa_pc;
    else if (sy_again) redirect_pc = sy_pc;
    else if (sy_chg)   redirect_pc = sy_seq;     // (sy_* keep their values for a cycle)
    else if (rp_take)  redirect_pc = hpc;
    else if (sy_go)    redirect_pc = sy_mret ? mepc : sy_sret ? sepc : sy_seq;
    else               redirect_pc = y0_next;
  end

  assign bp_upd_valid = y0_v && !flush;
  assign bp_rec_apply = kill;
  always_comb begin
    if (fa_pend)            {bp_rec_after, bp_rec_ck} = {fa_after, fa_ck};
    else if (sy_chg)        {bp_rec_after, bp_rec_ck} = {sy_after, sy_ck};
    else if (flush)         {bp_rec_after, bp_rec_ck} = hck;       // the oldest instruction
    else if (sy_go)         {bp_rec_after, bp_rec_ck} = {sy_after, sy_ck};
    else                    {bp_rec_after, bp_rec_ck} = {y0_after, y0_ck};
  end
  // Checkpoints older than the last committed instruction's are free
  assign bp_rel_valid = commit[0] || flush;
  assign bp_rel_ck    = fa_pend ? fa_ck : sy_chg ? sy_ck : hckn[CK_IW-1:0];
  // Stale BTB entries
  assign bp_kill_valid = fa_pend || (sy_again && sy_refetch) || (sy_commit && sy_pt);
  assign bp_kill_pc    = fa_pend ? fa_kpc : sy_pc + (sy_pthi ? 64'd2 : 64'd0);
  assign bp_mispredict = kill || bp_kill_valid;

  // ===========================================================================
  // Results and wakeups
  // ===========================================================================
  // (x0_wr: port 0 produces a result now)
  assign x0_wr = x0_v && !x0_mul && !x0_div && !x0_fp;
  assign pr_we[3:0] = {(mu_v && mu_d != '0) || (fp_v && fp_d != '0) || (dv_fin && dv_d != '0) ||
                  (fd_fin && fd_d != '0) || (sy_commit && sy_rdwe),
                  wbm_v && wbm_d != '0, x1_v[0] && x1_d[0] != '0, x0_wr && x0_d != '0};
  assign pr_wa[3:0] = {mu_v ? mu_d : fp_v ? fp_d : dv_fin ? dv_d : fd_fin ? fd_d : sy_d, wbm_d, x1_d[0], x0_d};
  assign pr_wd[3:0] = {mu_v ? mu_q : fp_v ? fp_y : dv_fin ? dv_y : fd_fin ? fd_y : csr_rdata, wbm_data, x1_y[0], x0_link ? x0_seq : x0_y};
  if (W == 3) begin : g_w4
    assign pr_we[4] = x1_v[1] && x1_d[1] != '0;
    assign pr_wa[4] = x1_d[1];
    assign pr_wd[4] = x1_y[1];
    assign wk_v[6]   = i_wk[2];
    assign wk_tag[6] = i_d[4];
  end

  always_comb begin
    wk_e = wk_v;             wk_s = '0;
    wk_e[1:0] = i_we[1:0];   wk_s[1:0] = i_ws[1:0];
    if (W == 3) begin
      wk_e[6] = i_we[W-1];   wk_s[6] = i_ws[W-1];
    end
  end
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
  assign wk_v[NWK-1]   = lw_v[0];                // (the last one: the issue queue leaves it out)
  assign wk_tag[NWK-1] = lw_tag[0];

  // ===========================================================================
  // CSR file
  // ===========================================================================
  // An interrupt acts a cycle after it is there. What may forbid it changes with system instructions and traps
  // only, and behind those the ROB is empty for longer than that
  logic        irq_now;
  logic [63:0] irq_cause_now;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      irq_pending <= 1'b0;  irq_cause <= 64'b0;
    end else begin
      irq_pending <= irq_now;  irq_cause <= irq_cause_now;
    end
  end
  // The time, a cycle old: the CLINT may be far away
  logic [63:0] mtime_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'b0;
    else        mtime_q <= mtime;
  end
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
    .instret_inc     (ones(commit)),
    .mispredict_inc  (bp_mispredict),
    .icache_miss_inc (icache_miss),
    .dcache_miss_inc (dcache_miss),
    .irq_software    (irq_software),
    .irq_timer       (irq_timer),
    .irq_external    (irq_external),
    .irq_external_s  (irq_external_s),
    .fp_flags        (c_flags),
    .fp_dirty        (c_fwe),
    .frm_o           (frm),
    .fs_off          (fs_off),
    .mtime           (mtime_q),
    .irq_pending     (irq_now),
    .irq_cause       (irq_cause_now),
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
  // Three lanes; a lane's store is the next one behind those of the lanes before
  logic [2:0]       t_v, t_we, t_st;
  logic [2:0][63:0] t_pc, t_wd, t_sd;
  logic [2:0][31:0] t_inst, t_sa;
  logic [2:0][5:0]  t_rd;
  logic [2:0][4:0]  t_fl;
  logic [2:0][7:0]  t_be;
  for (genvar g = 0; g < 3; g++) begin : g_lane
    if (g < W) begin : g_there
      logic [1:0] nst;                           // stores before it
      if (g == 0) begin : g_n0 assign nst = 2'd0; end
      else        begin : g_n1 assign nst = ones(c_st & W'((1 << g) - 1)); end
      assign t_v[g]    = commit[g];
      assign t_pc[g]   = h_pc[g];
      assign t_inst[g] = h_raw[g];
      assign t_we[g]   = c_we[g];
      assign t_rd[g]   = 6'(c_rd[g]);
      assign t_fl[g]   = c_fl[g];
      assign t_wd[g]   = (g == 0 && sy_commit) ? csr_rdata : pr_rd[NRC + g];   // (a CSR's result is being written now)
      assign t_st[g]   = commit[g] && c_st[g];
      always_comb begin
        t_sa[g] = '0;  t_be[g] = '0;  t_sd[g] = '0;
        for (int i = 0; i <= g; i++)
          if (nst == 2'(i)) begin t_sa[g] = tr_addr[i]; t_be[g] = tr_be[i]; t_sd[g] = tr_data[i]; end
      end
    end else begin : g_none
      assign {t_v[g], t_pc[g], t_inst[g], t_we[g], t_rd[g], t_fl[g], t_wd[g], t_st[g]} = '0;
      always_comb begin t_sa[g] = '0;  t_be[g] = '0;  t_sd[g] = '0; end
    end
  end
  assign retire_valid    = t_v[0];
  assign retire_pc       = t_pc[0];
  assign retire_inst     = t_inst[0];
  assign retire_we       = t_we[0];
  assign retire_rd       = t_rd[0];
  assign retire_fflags   = t_fl[0];
  assign retire_wdata    = t_wd[0];
  assign retire_st       = t_st[0] || (commit[0] && rb_amo[h0] && tr_amo_wrote);
  assign retire_st_addr  = rb_amo[h0] ? tr_amo_addr : t_sa[0];
  assign retire_st_be    = rb_amo[h0] ? tr_amo_be   : t_be[0];
  assign retire_st_data  = rb_amo[h0] ? tr_amo_data : t_sd[0];
  assign retire_valid1   = t_v[1];
  assign retire_pc1      = t_pc[1];
  assign retire_inst1    = t_inst[1];
  assign retire_we1      = t_we[1];
  assign retire_rd1      = t_rd[1];
  assign retire_fflags1  = t_fl[1];
  assign retire_wdata1   = t_wd[1];
  assign retire_st1      = t_st[1];
  assign retire_st_addr1 = t_sa[1];
  assign retire_st_be1   = t_be[1];
  assign retire_st_data1 = t_sd[1];
  assign retire_valid2   = t_v[2];
  assign retire_pc2      = t_pc[2];
  assign retire_inst2    = t_inst[2];
  assign retire_we2      = t_we[2];
  assign retire_rd2      = t_rd[2];
  assign retire_fflags2  = t_fl[2];
  assign retire_wdata2   = t_wd[2];
  assign retire_st2      = t_st[2];
  assign retire_st_addr2 = t_sa[2];
  assign retire_st_be2   = t_be[2];
  assign retire_st_data2 = t_sd[2];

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
