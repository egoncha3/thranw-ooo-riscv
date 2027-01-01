// rv64_core.sv - dual-issue in-order RV64IMAC_Zba_Zbb_Zbs_Zicsr_Zifencei core
//                 with M/S/U modes, Sv39 virtual memory, I/D caches and a
//                 64-bit AXI4 master port. Physical addresses are 32 bits
//                 (PA_W): an untranslated access or fetch with any higher
//                 address bit set is an access fault.
//
//   IF (I$ + predictor) -> fetch queue / ID (issue) -> EX -> M1 -> M2 -> WB
//
//   M1 : D$ lookup (tag compare, data word read), store-hit write;
//        multiplier when MUL_LATENCY = 2 (operands registered after EX)
//   M2 : D$ miss / uncached / flush handling, load alignment
// Loads (and multiplies with MUL_LATENCY = 2) are "late": their result
// exists from M2 on, so a consumer that is next in line waits one cycle in
// ID (1 bubble). MUL_LATENCY = 1 puts the multiplier in EX instead: no
// bubble, but a 64x64 multiply on the EX path.
//
// Dual issue (asymmetric):
//   lane 0 : every instruction
//   lane 1 : always the younger of a pair. ALU work (OP, OP-IMM, OP-32, OP-IMM-32,
//            LUI, AUIPC), and beside an instruction that leaves them free: a load
//            or store (the memory pipe), a branch or jump (the branch unit), and
//            an SD beside its neighbour SD
// ID issues the two oldest queued instructions together when the second is
// lane-1 capable, does not read the first's result, and neither needs a
// load-use stall; otherwise it issues one.
//
// * Forwarding from both lanes of EX, M1 and M2 into the operands ID reads, so
//   EX starts with its operands in registers (only a load or multiply that is
//   in M2 by then is picked up in EX); write-through register file (4 read / 2
//   write ports, LVT organised).
// * Branch prediction in IF; every prediction is checked in EX and a wrong
//   one costs 3 bubbles: the redirect goes through a register, and what entered
//   EX meanwhile is dropped. Traps, MRET and FENCE.I also redirect from EX.
// * C extension: IF aligns 16/32-bit instructions and expands 16-bit ones,
//   so ID/EX see 32-bit encodings plus a "compressed" bit (pc + 2 links,
//   fall-through and FENCE.I restart). With C, jump targets only need to be
//   2-byte aligned, so there are no instruction-misaligned exceptions.
// * EX is the commit point. Lane 0 detects all exceptions and takes
//   interrupts; a lane-0 redirect (trap, interrupt, MRET, FENCE.I,
//   mispredict) squashes lane 1, which is younger, so traps stay precise.
//   A load or store in lane 1 that fails leaves lane 0 alone (it commits).
// * F and D (FPU = 1): lane 0, in rv64_fpipe. An FP instruction commits in EX and
//   its result comes later; ID holds what needs it. FP loads and stores use the
//   memory pipe. CSR instructions wait in ID until no FP flags can come any more.
// * D$ (write-back, non-blocking), one access per cycle (or two SD). A load that misses leaves the pipe
//   and writes its register later; only an instruction that needs that register
//   waits. Stores wait in a small buffer. Uncached accesses (CLINT, MMIO) and
//   atomics hold M2, M1, EX and ID until they are done.
// * FENCE.I: redirects to pc+4 from EX, blocks fetch, cleans the D$ in M2,
//   then invalidates the I$.
// * Sv39: an 8-entry I-TLB in IF and a 16-entry D-TLB in EX (on its own
//   address adder), so the caches only see physical addresses and page
//   faults are taken at the commit point like any other exception. An
//   instruction that raises an exception or misses in the D-TLB is dropped
//   from EX with everything behind it; the trap, or the page-table walk,
//   works from saved registers (x_*). The walker reads PTEs through the D$
//   (each read is injected into M1 behind any older stores) while ID waits and
//   the instruction is fetched again. An I-TLB miss reaches EX as a marker
//   instruction, handled the same way, but fetched again after the walk.
//   SFENCE.VMA and satp writes flush both TLBs and refetch.

module rv64_core
  import rv64_pkg::*;
#(
  parameter logic [63:0] RESET_PC    = 64'h8000_0000,
  parameter logic [63:0] MTVEC_RESET = 64'h8000_0000,
  parameter int          MUL_LATENCY = 2,         // 1: multiply in EX, 2: in M1
  parameter logic        FPU         = 1'b0,      // F and D extensions
  parameter int          IC_KB       = 16,        // caches: 4 (2-way), 8 (2-way) or 16 KiB (4-way); I$ also 32 (8-way)
  parameter int          DC_KB       = 16,
  parameter int          DC_MSHRS    = 4,         // D$ misses in flight
  parameter int          IC_MSHRS    = 4,         // I$ refills in flight
  parameter int          IC_PF       = 2,         // I$ lines prefetched ahead
  parameter int          DPF         = 4,         // rv64_dpf: loads in equal steps fetched so many ahead (0: none)
  parameter int          BP_CKPTS    = 16         // branch predictor checkpoints (2^n, >= 4)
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

  // Status / debug
  output logic        retire_valid,  // lane 0 retired an instruction
  output logic        retire_valid1, // lane 1 retired an instruction
  output logic [63:0] retire_pc,     // lane 0
  output logic [31:0] retire_inst,   // lane 0
  // Commit trace (verification; unused outputs are optimised away)
  output logic        retire_we,     // lane 0 writes retire_rd (rd != x0)
  output logic [5:0]  retire_rd,     // [5]: an f register
  output logic [63:0] retire_wdata,
  output logic        retire_late,   // lane 0 is a load whose data comes later ...
  output logic [1:0]  retire_lid,    // ... with this number, on the late port
  output logic        late_wb_valid, // late load data (after its retire_late)
  output logic [1:0]  late_wb_lid,
  output logic [63:0] late_wb_data,
  output logic        retire_fp,     // lane 0's result and flags come on the FP port ...
  output logic [4:0]  retire_fid,    // ... with this number, before or after
  output logic        fp_wb_valid,
  output logic [4:0]  fp_wb_id,
  output logic [63:0] fp_wb_data,
  output logic [4:0]  fp_wb_fflags,
  output logic        retire_st,     // lane 0 wrote memory (stores, AMO, SC)
  output logic [31:0] retire_st_addr,// its physical address
  output logic [7:0]  retire_st_be,  // byte lanes of the doubleword
  output logic [63:0] retire_st_data,// data in those lanes
  output logic [63:0] retire_pc1,    // lane 1
  output logic [31:0] retire_inst1,
  output logic        retire_swap,   // lane 1's is the older of the two
  output logic        retire_st1,    // lane 1 wrote a doubleword
  output logic [31:0] retire_st_addr1,
  output logic [63:0] retire_st_data1,
  output logic        retire_we1,
  output logic [4:0]  retire_rd1,
  output logic [63:0] retire_wdata1,
  output logic        trap_valid,    // a trap (exception or interrupt) was taken
  output logic [63:0] trap_cause,
  output logic [63:0] trap_pc,       // mepc written by that trap
  output logic [31:0] trap_instret,  // minstret[31:0] when it was taken
  output logic        bp_mispredict, // EX redirected because of a misprediction

  // Interrupt sources (level-sensitive, synchronous) and the CLINT's mtime
  input  logic        irq_software,
  input  logic        irq_timer,
  input  logic        irq_external,     // to machine mode
  input  logic        irq_external_s,   // to supervisor mode (mip.SEIP)
  input  logic [63:0] mtime
);

  localparam int CK_IW = $clog2(BP_CKPTS);         // predictor checkpoint index

  // ===========================================================================
  // Cross-stage control
  // ===========================================================================
  logic        ex_redirect;            // found in EX ...
  logic [63:0] ex_target;
  logic        redirect_q;             // ... and carried out in the next cycle
  logic [63:0] target_q;
  logic        mem_stall;              // D$ busy: M2, M1, EX, ID hold
  logic        fence_busy;             // FENCE.I between EX commit and done
  logic        icache_inv, icache_inv_busy;

  // Privilege / translation state (from the CSR file)
  logic [1:0]  priv, mpp, d_priv;
  logic        mprv, sum, mxr, tvm, tw, tsr, sv39, itrans, dtrans;
  logic [43:0] satp_ppn;
  assign d_priv = mprv ? mpp : priv;              // data accesses honour MPRV
  assign itrans = sv39 && priv != PRV_M;
  assign dtrans = sv39 && d_priv != PRV_M;

  // TLB maintenance and walker results
  logic        tlb_flush, itlb_fill, dtlb_fill;
  logic        tlb_flush_pg;                     // only one page: SFENCE.VMA with an address
  logic [26:0] tlb_flush_vpn;
  logic [26:0] ptw_fill_vpn;
  logic [1:0]  ptw_fill_level;
  logic [19:0] ptw_fill_ppn;
  logic [4:0]  ptw_fill_perm;                     // {d, u, x, w, r}

  logic [63:0] bus_rdata;                        // read data from the BIU

  // ===========================================================================
  // IF + fetch queue
  // ===========================================================================
  logic              q_valid0, q_valid1, q_pt0, q_pt1, q_c0, q_c1, q_pthi0, q_pthi1;
  logic              q_refetch0;
  logic [1:0]        q_fault0;
  logic [63:0]       q_pc0, q_pc1, q_ptgt0, q_ftval0;
  logic [31:0]       q_inst0, q_inst1;
  logic [15:0]       q_raw0, q_raw1;
  logic [63:0]       q_ptgt1;
  logic [CK_IW-1:0]  q_ck0, q_ck1;
  logic              q_after0, q_after1;
  logic [1:0]        pop;

  logic              bp_upd_valid, bp_kill_valid;
  logic [63:0]       bp_kill_pc;
  logic              icache_miss, dcache_miss;

  // Caches: a way is at most 4 KiB, the page offset
  localparam int IC_SETS = (IC_KB == 4) ? 64 : 128, IC_WAYS = IC_KB * 32 / IC_SETS;
  localparam int DC_SETS = (DC_KB == 4) ? 64 : 128, DC_WAYS = DC_KB * 32 / DC_SETS;
  localparam int IMW     = $clog2(IC_MSHRS);

  logic [IC_MSHRS-1:0]       ic_bus_req, ic_bus_sent;
  logic [IC_MSHRS-1:0][31:0] ic_bus_addr;
  logic                      ic_bus_rvalid;
  logic [IMW-1:0]            ic_bus_rid;
  logic [1:0]                ic_bus_rbeat;

  // EX lane-0 fields used for training (declared with ID/EX below)
  logic              ex0_branch, ex0_jal, ex0_jalr, ex0_c;
  logic [63:0]       ex0_pc;
  logic [4:0]        ex0_rd, ex0_rs1;
  logic [CK_IW-1:0]  ex0_ck, ex1_ck, bp_rec_ck;
  logic              ex0_after, ex1_after, bp_rec_after, bp_rec_apply, bp_rel_valid;
  logic              jump_taken;
  logic [63:0]       jump_target;

  // What fetch and the predictor hear from EX, a cycle later (like the redirect)
  typedef struct packed {
    logic              upd_valid, kill_valid, rel_valid, rec_after, rec_apply;
    logic              c, branch, jal, jalr, taken;
    logic [4:0]        rd, rs1;
    logic [CK_IW-1:0]  ck, rec_ck;
    logic [63:0]       pc, target, kill_pc;
  } bp_msg_t;
  bp_msg_t bq;

  rv64_fetch #(.RESET_PC(RESET_PC), .BP_CKPTS(BP_CKPTS), .FPU(FPU),
               .IC_SETS(IC_SETS), .IC_WAYS(IC_WAYS), .IC_MSHRS(IC_MSHRS), .IC_PF(IC_PF),
               .FB(8), .SLOTS(2)) u_fetch (
    .clk               (clk),
    .rst_n             (rst_n),
    .redirect          (redirect_q),
    .redirect_pc       (target_q),
    .block             (fence_busy || icache_inv_busy),
    .pop               (pop),
    .itrans            (itrans),
    .priv              (priv),
    .itlb_flush        (tlb_flush),
    .itlb_flush_pg     (tlb_flush_pg),
    .itlb_flush_vpn    (tlb_flush_vpn),
    .itlb_fill         (itlb_fill),
    .itlb_fill_vpn     (ptw_fill_vpn),
    .itlb_fill_level   (ptw_fill_level),
    .itlb_fill_ppn     (ptw_fill_ppn),
    .itlb_fill_perm    (ptw_fill_perm),
    .q_valid0          (q_valid0),
    .q_pc0             (q_pc0),
    .q_inst0           (q_inst0),
    .q_c0              (q_c0),
    .q_raw0            (q_raw0),
    .q_pt0             (q_pt0),
    .q_pthi0           (q_pthi0),
    .q_ptgt0           (q_ptgt0),
    .q_ck0             (q_ck0),
    .q_after0          (q_after0),
    .q_ck1             (q_ck1),
    .q_after1          (q_after1),
    /* verilator lint_off PINCONNECTEMPTY */        // (a third instruction: not here)
    .q_valid2 (), .q_pc2 (), .q_inst2 (), .q_c2 (), .q_raw2 (), .q_pt2 (), .q_pthi2 (), .q_ptgt2 (), .q_ck2 (),
    .q_rs1_1 (), .q_rs2_1 (), .q_rs1_2 (), .q_rs2_2 (), .q_dec (),
    /* verilator lint_on PINCONNECTEMPTY */
    .rec_ck            (bq.rec_ck),
    .rec_after         (bq.rec_after),
    .rec_apply         (bq.rec_apply),
    .rel_valid         (bq.rel_valid),
    .rel_ck            (bq.rec_ck),
    .q_refetch0        (q_refetch0),
    .q_fault0          (q_fault0),
    .q_ftval0          (q_ftval0),
    .q_valid1          (q_valid1),
    .q_pc1             (q_pc1),
    .q_inst1           (q_inst1),
    .q_c1              (q_c1),
    .q_raw1            (q_raw1),
    .q_ptgt1           (q_ptgt1),
    .q_pt1             (q_pt1),
    .q_pthi1           (q_pthi1),
    .upd_valid         (bq.upd_valid),
    .upd_pc            (bq.pc),
    .upd_c             (bq.c),
    .upd_branch        (bq.branch),
    .upd_jal           (bq.jal),
    .upd_jalr          (bq.jalr),
    .upd_taken         (bq.taken),
    .upd_target        (bq.target),
    .upd_rd            (bq.rd),
    .upd_rs1           (bq.rs1),
    .upd_ck            (bq.ck),
    .kill_valid        (bq.kill_valid),
    .kill_pc           (bq.kill_pc),
    .icache_invalidate (icache_inv),
    .icache_inv_busy   (icache_inv_busy),
    .icache_miss       (icache_miss),
    .bus_req           (ic_bus_req),
    .bus_addr          (ic_bus_addr),
    .bus_sent          (ic_bus_sent),
    .bus_rvalid        (ic_bus_rvalid),
    .bus_rid           (ic_bus_rid),
    .bus_rbeat         (ic_bus_rbeat),
    .bus_rdata         (bus_rdata)
  );

  // ===========================================================================
  // ID: decode the two oldest queued instructions, decide what issues
  // ===========================================================================
  // ---- slot A (older) -------------------------------------------------------
  logic [7:0]  a_alu_op;  logic [1:0] a_src_a;  logic a_src_b;  logic [2:0] a_imm_fmt;
  logic        a_reg_we, a_mem_re, a_mem_we, a_branch, a_jal, a_jalr, a_muldiv, a_csr;
  logic        a_ecall, a_ebreak, a_mret, a_fencei, a_amo, a_cbo, a_fence, a_uses_rs1, a_uses_rs2, a_illegal;
  logic        a_word, a_sret, a_wfi, a_sfence, a_illegal_dec;
  logic        a_wfi_nop;                        // WFI executes as a NOP (where legal)
  /* verilator lint_off UNUSEDSIGNAL */
  logic        a_pipe1;                          // (the pairing rules look at the opcode)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  a_wb_sel;
  logic [63:0] a_imm;
  logic        a_fp, a_fp_div, a_fp_sqrt, a_fp_dbl, a_fp_we, a_fp_rm;
  logic [4:0]  a_fp_op;
  logic [2:0]  a_fp_use;

  rv64_decoder #(.FPU(FPU)) u_dec_a (
    .inst (q_inst0), .alu_op (a_alu_op), .src_a (a_src_a), .src_b (a_src_b),
    .imm_fmt (a_imm_fmt), .reg_we (a_reg_we), .wb_sel (a_wb_sel), .mem_re (a_mem_re),
    .mem_we (a_mem_we), .branch (a_branch), .jal (a_jal), .jalr (a_jalr),
    .muldiv (a_muldiv), .word (a_word), .csr (a_csr), .ecall (a_ecall), .ebreak (a_ebreak),
    .mret (a_mret), .sret (a_sret), .wfi (a_wfi), .sfence (a_sfence),
    .fencei (a_fencei), .amo (a_amo), .cbo (a_cbo), .fence (a_fence), .uses_rs1 (a_uses_rs1),
    .uses_rs2 (a_uses_rs2), .pipe1_ok (a_pipe1), .illegal (a_illegal_dec),
    .fp_arith (a_fp), .fp_op (a_fp_op), .fp_div (a_fp_div), .fp_sqrt (a_fp_sqrt), .fp_dbl (a_fp_dbl),
    .fp_we (a_fp_we), .fp_use (a_fp_use), .fp_rm (a_fp_rm)
  );
  // SRET, SFENCE.VMA, WFI and MRET are checked against the privilege in EX
  assign a_illegal = a_illegal_dec;
  assign a_wfi_nop = a_wfi;
  rv64_imm_gen u_imm_a (.inst (q_inst0), .fmt (a_imm_fmt), .imm (a_imm));

  // ---- slot B (younger) -----------------------------------------------------
  logic [7:0]  b_alu_op;  logic [1:0] b_src_a;  logic b_src_b;  logic [2:0] b_imm_fmt;
  logic        b_reg_we, b_uses_rs1, b_uses_rs2, b_pipe1;
  logic [63:0] b_imm;
  /* verilator lint_off UNUSEDSIGNAL */          // lane 1: ALU, loads and stores, branches and jumps
  logic        b_mem_re, b_mem_we, b_branch, b_jal, b_jalr, b_muldiv, b_csr;
  logic        b_ecall, b_ebreak, b_mret, b_fencei, b_amo, b_cbo, b_fence, b_illegal;
  logic        b_word, b_sret, b_wfi, b_sfence;
  logic [1:0]  b_wb_sel;
  logic        b_fp, b_fp_div, b_fp_sqrt, b_fp_dbl, b_fp_we, b_fp_rm;
  logic [4:0]  b_fp_op;
  logic [2:0]  b_fp_use;
  /* verilator lint_on UNUSEDSIGNAL */

  rv64_decoder #(.FPU(1'b0)) u_dec_b (           // FP instructions use lane 0
    .inst (q_inst1), .alu_op (b_alu_op), .src_a (b_src_a), .src_b (b_src_b),
    .imm_fmt (b_imm_fmt), .reg_we (b_reg_we), .wb_sel (b_wb_sel), .mem_re (b_mem_re),
    .mem_we (b_mem_we), .branch (b_branch), .jal (b_jal), .jalr (b_jalr),
    .muldiv (b_muldiv), .word (b_word), .csr (b_csr), .ecall (b_ecall), .ebreak (b_ebreak),
    .mret (b_mret), .sret (b_sret), .wfi (b_wfi), .sfence (b_sfence),
    .fencei (b_fencei), .amo (b_amo), .cbo (b_cbo), .fence (b_fence), .uses_rs1 (b_uses_rs1),
    .uses_rs2 (b_uses_rs2), .pipe1_ok (b_pipe1), .illegal (b_illegal),
    .fp_arith (b_fp), .fp_op (b_fp_op), .fp_div (b_fp_div), .fp_sqrt (b_fp_sqrt), .fp_dbl (b_fp_dbl),
    .fp_we (b_fp_we), .fp_use (b_fp_use), .fp_rm (b_fp_rm)
  );
  rv64_imm_gen u_imm_b (.inst (q_inst1), .fmt (b_imm_fmt), .imm (b_imm));

  logic [4:0] a_rs1, a_rs2, a_rd, b_rs1, b_rs2, b_rd;
  assign a_rs1 = q_inst0[19:15];
  assign a_rs2 = q_inst0[24:20];
  assign a_rd  = q_inst0[11:7];
  assign b_rs1 = q_inst1[19:15];
  assign b_rs2 = q_inst1[24:20];
  assign b_rd  = q_inst1[11:7];

  // ---- register file --------------------------------------------------------
  logic [63:0] a_rs1_data, a_rs2_data, b_rs1_data, b_rs2_data;
  logic        wb0_we, wb1_we;
  logic [4:0]  wb0_rd, wb1_rd;
  logic [63:0] wb0_data, wb1_data;

  rv64_regfile u_regfile (
    .clk (clk),
    .ra0 (a_rs1), .ra1 (a_rs2), .ra2 (b_rs1), .ra3 (b_rs2),
    .rd0 (a_rs1_data), .rd1 (a_rs2_data), .rd2 (b_rs1_data), .rd3 (b_rs2_data),
    .we0 (wb0_we), .wa0 (wb0_rd), .wd0 (wb0_data),
    .we1 (wb1_we), .wa1 (wb1_rd), .wd1 (wb1_data)
  );

  // ---- issue rules ----------------------------------------------------------
  logic        ex0_valid, ex0_v, ex0_mem_re, ex0_muldiv, ex0_fp, ex0_fp_we;
  logic [2:0]  ex0_funct3;
  logic        ex_hold;                  // EX can't accept: see below
  logic        ex_opwait;                // EX waits for the data of a missed load
  logic        ex_busy;

  // Late producer in EX: a load or a multiply (result first available in M2)
  logic ex0_mul, ex0_late;
  logic ex1_mem_re, ex1_mem_we;
  logic [4:0] exl_rd;                            // its register: at most one of the two in EX is one
  assign ex0_mul  = ex0_muldiv && !ex0_funct3[2];
  assign ex0_late = ex0_valid && (ex0_mem_re || ex1_mem_re || (ex0_mul && MUL_LATENCY == 2)) &&
                    (exl_rd != 5'd0) && !ex0_fp_we;

  logic a_load_use, b_load_use, b_raw_on_a, a_serial, issue_a, issue_b;

  assign a_load_use = ex0_late &&
                      ((a_uses_rs1 && a_rs1 == exl_rd) || (a_uses_rs2 && a_rs2 == exl_rd));
  assign b_load_use = ex0_late &&
                      ((b_uses_rs1 && b_rs1 == exl_rd) || (b_uses_rs2 && b_rs2 == exl_rd));
  assign b_raw_on_a = a_reg_we && (a_rd != 5'd0) &&
                      ((b_uses_rs1 && b_rs1 == a_rd) || (b_uses_rs2 && b_rs2 == a_rd));
  // Instructions that always redirect: no point pairing anything behind them. Nor behind a CSR write: if it allows
  // an interrupt that is pending, that comes before the next instruction
  assign a_serial   = (a_csr && (q_inst0[13:12] == 2'b01 || a_rs1 != 5'd0)) ||
                      a_ecall || a_ebreak || a_mret || a_sret || a_sfence || a_fencei ||
                      a_illegal || q_refetch0 || (q_fault0 != 2'd0);

  assign ex_hold = mem_stall || ex_opwait || ex_busy;
  logic        pop_a, pop_b;
  // Floating point: registers that are still being computed, and CSR instructions,
  // which see (or set) flags and FS only when everything older has raised its own.
  // An x register written by the FP unit comes late: a pair must not write it twice
  logic        a_fi, fp_wait, fp_id_wait, fp_busy, b_waw_fi;
  assign a_fi     = a_fp && a_reg_we;
  assign fp_wait  = fp_id_wait || (a_csr && (fp_busy || (ex0_valid && ex0_fp)));
  assign b_waw_fi = a_fi && b_reg_we && (b_rd == a_rd);
  // What lane 1 takes besides ALU work, as there is one memory pipe and one branch unit: a load or store behind ALU
  // work, a branch or a jump; a branch or jump behind ALU work, MUL / DIV, a load or a store. Not beside a stale
  // prediction (one of an instruction that doesn't jump) that would need the other's checks
  // Two SD with the same base and offsets in the same 16 bytes go together: one address check for both. If the base isn't
  // aligned to 16 bytes, the second may still be in the next page (or before the first): see `s2_fail`
  logic a_op, a_md, a_cf, a_mem, b_cf, b_mem, b_waw, pair_mem, pair_cf, pair_sd, no_sd2;
  assign pair_sd  = (q_inst0[6:0] == 7'h23) && (q_inst1[6:0] == 7'h23) && (q_inst0[14:12] == 3'd3) && (q_inst1[14:12] == 3'd3) &&
                    (a_rs1 == b_rs1) && (q_inst0[31:25] == q_inst1[31:25]) && (q_inst0[11] == q_inst1[11]) &&
                    (q_inst0[9:7] == 3'd0) && (q_inst1[9:7] == 3'd0) && !q_pt0 && !q_pt1 && !no_sd2;
  // (Straight from the opcodes, as this decides what leaves the fetch queue, a long path. An illegal A never pairs: a_serial)
  assign a_op     = (q_inst0[6:0] == 7'h13) || (q_inst0[6:0] == 7'h1B) || (q_inst0[6:0] == 7'h33) || (q_inst0[6:0] == 7'h3B) ||
                    (q_inst0[6:0] == 7'h17) || (q_inst0[6:0] == 7'h37);                              // with MUL and DIV
  assign a_md     = q_inst0[5] && !q_inst0[2] && q_inst0[25] && !q_inst0[27];                          // (bit 27: MIN, MAX)
  assign a_cf     = (q_inst0[6:0] == 7'h63) || (q_inst0[6:0] == 7'h67) || (q_inst0[6:0] == 7'h6F);
  assign a_mem    = (q_inst0[6:0] == 7'h03) || (q_inst0[6:0] == 7'h23) || (q_inst0[6:0] == 7'h07) || (q_inst0[6:0] == 7'h27);
  assign b_cf     = (q_inst1[6:0] == 7'h6F) || (q_inst1[6:0] == 7'h67 && q_inst1[14:12] == 3'd0) ||
                    (q_inst1[6:0] == 7'h63 && q_inst1[14:13] != 2'b01);
  assign b_mem    = (q_inst1[6:0] == 7'h03 && q_inst1[14:12] != 3'd7) || (q_inst1[6:0] == 7'h23 && !q_inst1[14]);
  assign b_waw    = !q_inst1[5] && (b_rd == a_rd) && (q_inst0[6:0] != 7'h63);                       // (B is a load)
  assign pair_mem = b_mem && ((a_op && !a_md) || a_cf) && !q_pt1 && !b_waw;
  assign pair_cf  = b_cf && (a_op || a_mem) && !q_pt0;
  assign pop_a   = q_valid0 && !a_load_use && !ex_hold && !walking && !fp_wait;
  assign pop_b   = pop_a && q_valid1 && ((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !b_load_use && !a_serial;
  // A redirect is only seen in the cycle after EX found it: what issued
  // meanwhile is in EX then and is dropped there, along with ID and fetch
  assign issue_a   = pop_a && !redirect_q;
  assign issue_b   = pop_b && !redirect_q;
  assign ex0_valid = ex0_v && !redirect_q;
  assign ex1_valid = ex1_v && !redirect_q;
  assign pop     = {1'b0, pop_a} + {1'b0, pop_b};

  // ===========================================================================
  // ID/EX
  // ===========================================================================
  /* verilator lint_off UNUSEDSIGNAL */            // only CSR / AMO fields are read
  logic [31:0] ex0_inst;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] ex0_rs1_data, ex0_rs2_data, ex0_imm, ex0_ptgt, ex0_ftval;
  logic [1:0]  ex0_fault;
  logic        ex0_word;
  logic [4:0]  ex0_rs2;
  logic [7:0]  ex0_alu_op;
  logic [1:0]  ex0_src_a, ex0_wb_sel;
  logic        ex0_src_b, ex0_reg_we, ex0_mem_we, ex0_csr;
  logic        ex0_ecall, ex0_ebreak, ex0_mret, ex0_fencei, ex0_illegal, ex0_pt, ex0_amo, ex0_cbo, ex0_fence;
  logic        ex0_pthi, ex0_refetch, ex0_sret, ex0_sfence, ex0_wfi;
  logic        ex0_fi, ex0_fp_any, ex0_fp_div, ex0_fp_sqrt, ex0_fp_dbl, ex0_fp_rm;
  logic [4:0]  ex0_fp_op;
  logic [63:0] ex0_fc, a_fa, a_fb, a_fc;           // third operand; f registers read in ID
  logic [31:0] ex0_raw;                            // original bits (16-bit: zero-extended)

  logic        ex1_valid, ex1_v, ex1_reg_we, ex1_src_b, ex1_pt, ex1_pthi, ex1_c;
  logic [63:0] ex1_pc, ex1_rs1_data, ex1_rs2_data, ex1_imm;
  logic [4:0]  ex1_rd, ex1_rs1, ex1_rs2;
  logic [7:0]  ex1_alu_op;
  logic [1:0]  ex1_src_a;
  logic        ex_m1, ex_c1;                     // the load or store / the branch or jump is in lane 1
  logic        ex_s2;                            // both lanes: SD
  logic        ex1_branch, ex1_jal, ex1_jalr;
  logic [2:0]  ex1_funct3;
  logic [63:0] ex1_ptgt;
  logic [31:0] ex1_raw;

  // Operand values: forwarded in ID, final in EX, and what to keep on a hold
  logic [63:0] a_rs1_fwd, a_rs2_fwd, b_rs1_fwd, b_rs2_fwd;
  logic        a_rs1_late, a_rs2_late, b_rs1_late, b_rs2_late;
  logic        ex0_rs1_late, ex0_rs2_late, ex1_rs1_late, ex1_rs2_late;
  logic [63:0] ex0_rs1_val, ex0_rs2_val, ex1_rs1_val, ex1_rs2_val;
  logic [63:0] ex0_rs1_keep, ex0_rs2_keep, ex1_rs1_keep, ex1_rs2_keep;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ex0_v <= 1'b0;  ex0_reg_we <= 1'b0;  ex0_mem_re <= 1'b0;  ex0_mem_we <= 1'b0;
      ex0_branch <= 1'b0; ex0_jal <= 1'b0;     ex0_jalr <= 1'b0;    ex0_muldiv <= 1'b0;
      ex0_csr <= 1'b0;    ex0_ecall <= 1'b0;   ex0_ebreak <= 1'b0;  ex0_mret <= 1'b0;
      ex0_fencei <= 1'b0; ex0_illegal <= 1'b0; ex0_pt <= 1'b0; ex0_amo <= 1'b0;
      ex0_cbo <= 1'b0; ex0_fence <= 1'b0;
      ex0_pthi <= 1'b0;   ex0_c <= 1'b0;       ex0_raw <= NOP;  ex0_refetch <= 1'b0;
      ex1_pthi <= 1'b0;   ex1_c <= 1'b0;       ex0_word <= 1'b0;
      ex0_sret <= 1'b0;   ex0_sfence <= 1'b0;  ex0_wfi <= 1'b0;
      ex0_fp <= 1'b0;     ex0_fp_we <= 1'b0;   ex0_fi <= 1'b0;      ex0_fp_any <= 1'b0;
      ex0_fp_div <= 1'b0; ex0_fp_sqrt <= 1'b0; ex0_fp_dbl <= 1'b0;  ex0_fp_rm <= 1'b0;
      ex0_fp_op <= 5'd0;  ex0_fc <= 64'b0;
      ex0_fault <= 2'd0;  ex0_ftval <= 64'b0;
      ex0_pc <= 64'b0;    ex0_inst <= NOP;     ex0_rd <= 5'd0;      ex0_rs1 <= 5'd0;
      ex0_rs2 <= 5'd0;    ex0_rs1_data <= 64'b0; ex0_rs2_data <= 64'b0; ex0_imm <= 64'b0;
      ex0_funct3 <= 3'b0; ex0_alu_op <= {2'b00, ALU_ADD}; ex0_src_a <= SRC_A_RS1; ex0_src_b <= SRC_B_IMM;
      ex0_wb_sel <= WB_ALU; ex0_ptgt <= 64'b0;
      ex0_ck <= '0;       ex0_after <= 1'b0;   ex1_ck <= '0;        ex1_after <= 1'b0;
      ex1_v <= 1'b0;  ex1_reg_we <= 1'b0;  ex1_pt <= 1'b0;      ex1_pc <= 64'b0;
      ex1_rd <= 5'd0;      ex1_rs1 <= 5'd0;     ex1_rs2 <= 5'd0;
      ex1_rs1_data <= 64'b0; ex1_rs2_data <= 64'b0; ex1_imm <= 64'b0;
      ex1_alu_op <= {2'b00, ALU_ADD}; ex1_src_a <= SRC_A_RS1; ex1_src_b <= SRC_B_IMM;
      ex0_rs1_late <= 1'b0; ex0_rs2_late <= 1'b0; ex1_rs1_late <= 1'b0; ex1_rs2_late <= 1'b0;
      ex_m1 <= 1'b0;      ex_c1 <= 1'b0;       ex_s2 <= 1'b0;       ex1_mem_re <= 1'b0;  ex1_mem_we <= 1'b0; exl_rd <= 5'd0;
      ex1_branch <= 1'b0; ex1_jal <= 1'b0;     ex1_jalr <= 1'b0;    ex1_funct3 <= 3'b0;
      ex1_ptgt <= 64'b0;  ex1_raw <= NOP;
    end else if (ex_hold) begin
      // Keep the instructions, but capture operands that arrive meanwhile
      ex0_rs1_data <= ex0_rs1_keep;
      ex0_rs2_data <= ex0_rs2_keep;
      ex1_rs1_data <= ex1_rs1_keep;
      ex1_rs2_data <= ex1_rs2_keep;
      ex0_v        <= ex0_valid;
      ex1_v        <= ex1_valid;
      ex0_rs1_late <= ex0_rs1_late && mem_stall;   // (M2's result is taken when M2 moves)
      ex0_rs2_late <= ex0_rs2_late && mem_stall;
      ex1_rs1_late <= ex1_rs1_late && mem_stall;
      ex1_rs2_late <= ex1_rs2_late && mem_stall;
    end else begin
      // ---- lane 0 ----
      ex0_v    <= issue_a;
      ex0_reg_we   <= issue_a && a_reg_we && !a_fp;
      ex0_fp       <= issue_a && a_fp;
      ex0_fp_we    <= issue_a && a_fp_we;
      ex0_fi       <= issue_a && a_fi;
      ex0_fp_any   <= issue_a && (a_fp || a_fp_we || a_fp_use[1]);
      ex0_fp_div   <= issue_a && a_fp_div;
      ex0_fp_sqrt  <= a_fp_sqrt;
      ex0_fp_dbl   <= a_fp_dbl;
      ex0_fp_rm    <= issue_a && a_fp_rm;
      ex0_fp_op    <= a_fp_op;
      ex0_fc       <= a_fc;
      ex0_mem_re   <= issue_a && a_mem_re;
      ex0_mem_we   <= issue_a && a_mem_we;
      ex0_branch   <= issue_a && a_branch;
      ex0_jal      <= issue_a && a_jal;
      ex0_jalr     <= issue_a && a_jalr;
      ex0_muldiv   <= issue_a && a_muldiv;
      ex0_csr      <= issue_a && a_csr;
      ex0_ecall    <= issue_a && a_ecall;
      ex0_ebreak   <= issue_a && a_ebreak;
      ex0_mret     <= issue_a && a_mret;
      ex0_sret     <= issue_a && a_sret;
      ex0_sfence   <= issue_a && a_sfence;
      ex0_wfi      <= issue_a && a_wfi_nop;
      ex0_fencei   <= issue_a && a_fencei;
      ex0_amo      <= issue_a && a_amo;
      ex0_cbo      <= issue_a && a_cbo;
      ex0_fence    <= issue_a && a_fence;
      ex0_illegal  <= issue_a && a_illegal;
      ex0_pt       <= issue_a && q_pt0;
      ex0_pthi     <= q_pthi0;
      ex0_refetch  <= issue_a && q_refetch0;
      ex0_fault    <= issue_a ? q_fault0 : 2'd0;
      ex0_ftval    <= q_ftval0;
      ex0_word     <= a_word;
      ex0_c        <= q_c0;
      ex0_raw      <= q_c0 ? {16'b0, q_raw0} : q_inst0;
      ex0_pc       <= q_pc0;
      ex0_inst     <= q_inst0;
      ex0_rd       <= a_rd;
      ex0_rs1      <= a_uses_rs1 ? a_rs1 : 5'd0;
      ex0_rs2      <= a_uses_rs2 ? a_rs2 : 5'd0;
      ex0_rs1_data <= a_fp_use[0] ? a_fa : a_rs1_fwd;
      ex0_rs2_data <= a_fp_use[1] ? a_fb : a_rs2_fwd;
      ex0_rs1_late <= a_rs1_late && !a_fp_use[0];
      ex0_rs2_late <= a_rs2_late && !a_fp_use[1];
      ex0_imm      <= a_imm;
      ex0_funct3   <= q_inst0[14:12];
      ex0_alu_op   <= a_alu_op;
      ex0_src_a    <= a_src_a;
      ex0_src_b    <= a_src_b;
      ex0_wb_sel   <= a_wb_sel;
      ex0_ptgt     <= q_ptgt0;
      ex0_ck       <= q_ck0;
      ex0_after    <= q_after0;
      // ---- lane 1 ----
      ex1_v    <= issue_b;
      ex1_reg_we   <= issue_b && b_reg_we;
      ex1_pt       <= issue_b && q_pt1;
      ex1_pthi     <= q_pthi1;
      ex1_ck       <= q_ck1;
      ex1_after    <= q_after1;
      ex1_c        <= q_c1;
      ex1_pc       <= q_pc1;
      ex1_rd       <= b_rd;
      ex1_rs1      <= b_uses_rs1 ? b_rs1 : 5'd0;
      ex1_rs2      <= b_uses_rs2 ? b_rs2 : 5'd0;
      ex1_rs1_data <= b_rs1_fwd;
      ex1_rs2_data <= b_rs2_fwd;
      ex1_rs1_late <= b_rs1_late;
      ex1_rs2_late <= b_rs2_late;
      ex1_imm      <= b_imm;
      ex1_alu_op   <= b_alu_op;
      ex1_src_a    <= b_cf ? SRC_A_PC : b_src_a;          // (a jump: the ALU makes the link)
      ex1_src_b    <= b_src_b;
      ex_m1        <= issue_b && b_mem && !a_mem;
      ex_s2        <= issue_b && b_mem && a_mem;
      ex_c1        <= issue_b && b_cf;
      ex1_mem_re   <= issue_b && b_mem_re;
      ex1_mem_we   <= issue_b && b_mem_we && !a_mem;      // (the memory pipe's one)
      ex1_branch   <= issue_b && b_branch;
      ex1_jal      <= issue_b && b_jal;
      ex1_jalr     <= issue_b && b_jalr;
      exl_rd       <= (a_mem_re || a_muldiv) ? a_rd : b_rd;
      ex1_funct3   <= q_inst1[14:12];
      ex1_ptgt     <= q_ptgt1;
      ex1_raw      <= q_c1 ? {16'b0, q_raw1} : q_inst1;
    end
  end

  // ===========================================================================
  // EX
  // ===========================================================================
  // Pipeline registers further down (declared here for forwarding)
  // EX/M1
  logic        m1a_valid, m1a_reg_we, m1a_mem_re, m1a_mem_we, m1a_fencei, m1a_mul, m1a_amo;
  logic        m1a_word, m1a_ptw, m2a_ptw;     // PTE read of the walker
  // FP: arithmetic, with a result for an x register; load of an f register
  logic        m1a_fp, m1a_fi, m1a_fld, m2a_fp, m2a_fi, m2a_fld, mw0_fp, mw0_fi, mw0_fld;
  logic        m1a_fd, m2a_fd, mw0_fd;         // (trace) rd is an f register
  logic [4:0]  m1a_fid, m2a_fid, mw0_fid;      // (trace) FP result number
  logic [63:0] mw0_fdata;                      // (trace)
  logic [63:0] m1a_pc, m1a_result, m1a_store_data;
  logic [31:0] m1a_raw;
  logic [4:0]  m1a_amo_op;
  logic [1:0]  m1a_cbo;                          // {write back, invalidate}
  logic        m1a_fence, m1a_nc;                // m1a_nc: page not cached
  logic [4:0]  m1a_rd;
  logic [2:0]  m1a_funct3;
  logic        m1b_valid, m1b_reg_we;
  logic [63:0] m1b_result, m1b_pc;
  logic [31:0] m1b_raw, m2b_raw, mw1_raw;        // (trace)
  logic        m1_swap, m2_swap, mw_swap;        // (trace) the first is the younger one
  logic        m1_st2, m2_st2, mw_st2;           // a store in lane 1: SD, beside another (from M2 on: trace)
  logic [63:0] m1b_store_data, m2b_st_data, mw1_st_data;
  logic [31:0] m2b_st_addr, mw1_st_addr;
  logic [4:0]  m1b_rd;
  // M1/M2
  logic        m2a_valid, m2a_reg_we, m2a_mem_re, m2a_fencei;
  logic [63:0] m2a_pc, m2a_result, m2a_data;
  logic [31:0] m2a_inst;
  logic [4:0]  m2a_rd;
  logic [2:0]  m2a_funct3;
  logic [2:0]  m2a_addr_lo;
  logic        m2b_valid, m2b_reg_we;
  logic [63:0] m2b_result, m2b_pc;
  logic        m2a_st;                           // commit trace: store details
  logic [31:0] m2a_st_addr;
  logic [7:0]  m2a_st_be;
  logic [63:0] m2a_st_data;
  logic [4:0]  m2b_rd;
  // M2/WB
  logic        mw0_valid, mw0_reg_we, mw1_valid, mw1_reg_we;
  // (mw*_reg_we: a register write, by the instruction or by a late load)
  logic        m2_late;                          // the load in M2 missed
  logic        ptw_late;                         // PTE read data arriving late
  logic [63:0] late_dword;
  logic        ex_adv;
  logic [63:0] mw0_pc, mw0_data, mw1_data, mw1_pc;
  logic        mw0_st;
  logic        mw0_own, mw1_own;                 // commit trace: its own register write
  logic        mw0_late;                         // ... which will come late
  logic [1:0]  mw0_lid;
  logic [4:0]  mw0_lrd;
  logic [31:0] mw0_st_addr;
  logic [7:0]  mw0_st_be;
  logic [63:0] mw0_st_data;
  logic [31:0] mw0_inst;
  logic [4:0]  mw0_rd, mw1_rd;

  // Operands: chosen in ID (see "forwarding" at the end). Only the result of a
  // load or multiply that is in M2 now still has to be picked up here.
  assign ex0_rs1_val = ex0_rs1_late ? m2a_data : ex0_rs1_data;
  assign ex0_rs2_val = ex0_rs2_late ? m2a_data : ex0_rs2_data;
  assign ex1_rs1_val = ex1_rs1_late ? m2a_data : ex1_rs1_data;
  assign ex1_rs2_val = ex1_rs2_late ? m2a_data : ex1_rs2_data;

  // ---- loads that missed ---------------------------------------------------
  // A missed load leaves the pipe without its data. `pend` marks its rd until
  // the data is written; an instruction that reads or writes a pending
  // register waits in EX (nothing else does). Its operands are already in the EX
  // registers, so it picks the value up there when it arrives (`snoop`, *_keep).
  logic [31:0] pend;
  assign ex_opwait = (ex0_valid && (pend[ex0_rs1] || pend[ex0_rs2] || ((ex0_reg_we || ex0_fi) && pend[ex0_rd]))) ||
                     (ex1_valid && (pend[ex1_rs1] || pend[ex1_rs2] || (ex1_reg_we && pend[ex1_rd])));
  assign ex_adv    = !mem_stall && !ex_opwait;

  // ---- lane 0 ALU / branch -------------------------------------------------
  logic [63:0] alu0_a, alu0_b, alu0_y;

  always_comb begin
    case (ex0_src_a)
      SRC_A_PC:   alu0_a = ex0_pc;
      SRC_A_ZERO: alu0_a = 64'b0;
      default:    alu0_a = ex0_rs1_val;
    endcase
    alu0_b = (ex0_src_b == SRC_B_IMM) ? ex0_imm : ex0_rs2_val;
  end

  rv64_alu u_alu0 (.op (ex0_alu_op), .a (alu0_a), .b (alu0_b), .y (alu0_y));

  // ---- the branch unit and the memory address serve one instruction, in either lane: cc_*, mm_*.
  // (Which one comes from a register, and is chosen together with the late operand: no level more on its way)
  logic        cc_branch, cc_jal, cc_jalr, cc_c, cc_pt, mm_re, mm_we;
  logic [2:0]  cc_funct3, mm_funct3;
  logic [4:0]  cc_rd, cc_rs1f;
  logic [CK_IW-1:0] cc_ck;
  logic [63:0] cc_rs1, cc_rs2, cc_pc, cc_imm, cc_ptgt, cc_seq, mm_rs1, mm_rs2, mm_imm;
  assign cc_branch = ex0_branch || ex1_branch;
  assign cc_jal    = ex0_jal    || ex1_jal;
  assign cc_jalr   = ex0_jalr   || ex1_jalr;
  assign cc_funct3 = ex_c1 ? ex1_funct3 : ex0_funct3;
  assign cc_rs1    = (ex_c1 ? ex1_rs1_late : ex0_rs1_late) ? m2a_data : ex_c1 ? ex1_rs1_data : ex0_rs1_data;
  assign cc_rs2    = (ex_c1 ? ex1_rs2_late : ex0_rs2_late) ? m2a_data : ex_c1 ? ex1_rs2_data : ex0_rs2_data;
  assign cc_pc     = ex_c1 ? ex1_pc    : ex0_pc;
  assign cc_imm    = ex_c1 ? ex1_imm   : ex0_imm;
  assign cc_c      = ex_c1 ? ex1_c     : ex0_c;
  assign cc_pt     = ex_c1 ? ex1_pt    : ex0_pt;
  assign cc_ptgt   = ex_c1 ? ex1_ptgt  : ex0_ptgt;
  assign cc_rd     = ex_c1 ? ex1_rd    : ex0_rd;
  assign cc_rs1f   = ex_c1 ? ex1_rs1   : ex0_rs1;
  assign cc_ck     = ex_c1 ? ex1_ck    : ex0_ck;
  assign mm_re     = ex0_mem_re || ex1_mem_re;
  assign mm_we     = ex0_mem_we || ex1_mem_we;
  assign mm_funct3 = ex_m1 ? ex1_funct3 : ex0_funct3;
  assign mm_rs1    = (ex_m1 ? ex1_rs1_late : ex0_rs1_late) ? m2a_data : ex_m1 ? ex1_rs1_data : ex0_rs1_data;
  assign mm_rs2    = (ex_m1 ? ex1_rs2_late : ex0_rs2_late) ? m2a_data : ex_m1 ? ex1_rs2_data : ex0_rs2_data;
  assign mm_imm    = ex_m1 ? ex1_imm : ex0_imm;

  logic br_taken;
  rv64_branch_unit u_branch (.funct3 (cc_funct3), .a (cc_rs1), .b (cc_rs2), .taken (br_taken));

  assign jump_taken  = cc_jal || cc_jalr || (cc_branch && br_taken);
  assign jump_target = ((cc_jalr ? cc_rs1 : cc_pc) + cc_imm) & ~64'd1;

  // ---- lane 1 ALU ----------------------------------------------------------
  logic [63:0] alu1_a, alu1_b, alu1_y;

  always_comb begin
    case (ex1_src_a)
      SRC_A_PC:   alu1_a = ex1_pc;
      SRC_A_ZERO: alu1_a = 64'b0;
      default:    alu1_a = ex1_rs1_val;
    endcase
    alu1_b = ex_c1 ? (ex1_c ? 64'd2 : 64'd4) : (ex1_src_b == SRC_B_IMM) ? ex1_imm : ex1_rs2_val;
  end

  rv64_alu u_alu1 (.op (ex1_alu_op), .a (alu1_a), .b (alu1_b), .y (alu1_y));

  // ---- divider (lane 0, EX); multiplies run in M1 --------------------------
  logic        div_ready, div_active;
  logic [63:0] div_result;
  logic        irq_take, commit0;
  logic        ex0_div;

  assign ex0_div = ex0_muldiv && ex0_funct3[2];

  rv64_div u_div (
    .clk     (clk),
    .rst_n   (rst_n),
    .valid   (ex0_valid && ex0_div && !irq_take && ex_adv),       // operands final
    .advance (commit0),
    .op      (ex0_funct3[1:0]),
    .word    (ex0_word),
    .a_in    (ex0_rs1_val),
    .b_in    (ex0_rs2_val),
    .ready   (div_ready),
    .active  (div_active),
    .result  (div_result)
  );

  // (ex_busy: a divide in progress, or a load / store that waits a cycle for its
  // own checks; see `go` below)

  // ---- CSR access (lane 0) -------------------------------------------------
  logic [11:0] csr_addr;
  logic [63:0] csr_rdata, csr_rmw, csr_src, csr_wdata;
  logic        csr_access_ok, csr_write_req, csr_illegal;
  logic [63:0] trap_vec, mepc, sepc;

  assign csr_addr      = ex0_inst[31:20];
  assign csr_src       = ex0_funct3[2] ? {59'b0, ex0_inst[19:15]} : ex0_rs1_val;
  assign csr_write_req = (ex0_funct3[1:0] == 2'b01) || (ex0_inst[19:15] != 5'd0);

  always_comb begin
    case (ex0_funct3[1:0])
      2'b01:   csr_wdata = csr_src;
      2'b10:   csr_wdata = csr_rmw | csr_src;
      default: csr_wdata = csr_rmw & ~csr_src;
    endcase
  end

  assign csr_illegal = ex0_csr && !csr_access_ok;

  // Privileged instructions below their level (or trapped by TW/TVM/TSR)
  // FP instructions with FS = Off or a reserved dynamic rounding mode
  logic       fp_illegal, fs_off;
  logic [2:0] frm;
  assign fp_illegal = (ex0_fp_any && fs_off) ||
                      (ex0_fp_rm && ex0_funct3 == 3'd7 && frm[2] && (frm[1:0] != 2'b00));
  logic priv_illegal, pbmte, cbo_inval_ok, cbo_cf_ok, cbo_inval_flush;
  assign priv_illegal = (ex0_mret   && priv != PRV_M) ||
                        (ex0_sret   && (priv == PRV_U || (priv == PRV_S && tsr))) ||
                        (ex0_wfi    && (priv == PRV_U || (priv == PRV_S && tw))) ||
                        (ex0_sfence && (priv == PRV_U || (priv == PRV_S && tvm))) || fp_illegal ||
                        (ex0_cbo    && !(ex0_inst[21:20] == 2'd0 ? cbo_inval_ok : cbo_cf_ok));

  // ---- MMU: D-TLB lookup on the EX address, page-table walker --------------
  // The address has its own adder: going through the whole ALU would be slower
  logic [63:0] mem_va;
  assign mem_va = mm_rs1 + mm_imm;                 // (atomics: the immediate is 0)

  logic        ex0_mem, mm_mem, ex0_itlb;
  logic [1:0]  d_acc;
  assign ex0_mem  = ex0_mem_re || ex0_mem_we;       // loads, stores, atomics
  assign mm_mem   = ex0_mem || ex_m1;
  assign ex0_itlb = (ex0_fault == 2'd3);            // I-TLB miss marker
  // LR translates as a load; so does a CBO, but its faults are a store's
  assign d_acc    = (mm_we && !ex0_cbo) ? ACC_W : ACC_R;

  logic        dtlb_hit, dt_r, dt_w, dt_x, dt_u, dt_d, dt_nc, d_canon, d_perm_ok;
  logic [19:0] dtlb_ppn;
  logic [31:0] paddr;

  logic        ptw_fill_nc;
  rv64_tlb #(.ENTRIES(16)) u_dtlb (
    .clk        (clk),
    .rst_n      (rst_n),
    .flush      (tlb_flush),
    .flush_pg   (tlb_flush_pg),
    .flush_vpn  (tlb_flush_vpn),
    .vpn        (mem_va[38:12]),
    .hit        (dtlb_hit),
    .ppn        (dtlb_ppn),
    .r (dt_r), .w (dt_w), .x (dt_x), .u (dt_u), .d (dt_d), .nc (dt_nc),
    /* verilator lint_off PINCONNECTEMPTY */
    .e_hit (), .e_pg (), .e_rwxud (),
    /* verilator lint_on PINCONNECTEMPTY */
    .fill       (dtlb_fill),
    .fill_vpn   (ptw_fill_vpn),
    .fill_level (ptw_fill_level),
    .fill_ppn   (ptw_fill_ppn),
    .fill_r (ptw_fill_perm[0]), .fill_w (ptw_fill_perm[1]), .fill_x (ptw_fill_perm[2]),
    .fill_u (ptw_fill_perm[3]), .fill_d (ptw_fill_perm[4]), .fill_nc (ptw_fill_nc)
  );

  assign d_canon   = (mem_va[63:38] == {26{mem_va[38]}});
  rv64_pte_perm u_dperm (.acc (d_acc), .priv (d_priv), .sum (sum), .mxr (mxr),
                         .r (dt_r), .w (dt_w), .x (dt_x), .u (dt_u), .a (1'b1), .d (dt_d),
                         .ok (d_perm_ok));
  assign paddr     = dtrans ? {dtlb_ppn, mem_va[11:0]} : mem_va[31:0];

  logic        ptw_start, ptw_busy, ptw_done;
  logic [1:0]  ptw_fault;
  logic        ptw_mem_req, ptw_mem_ack, ptw_rvalid;
  logic [31:0] ptw_mem_addr;

  // A data access that needs a walk (none for a misaligned one: that
  // exception comes first, and none for an FP access or a CBO that is illegal
  // here: a trap and a walk together would end in a second trap)
  logic mem_misaligned, d_miss;
  assign d_miss    = dtrans && mm_mem && d_canon && !dtlb_hit && !mem_misaligned && !priv_illegal;

  // ---- exceptions (lane 0) -------------------------------------------------
  logic        ld_misaligned, st_misaligned, mem_beyond_pa;
  logic        amo_misaligned, amo_uncached, amo_is_lr;
  logic        exc;
  logic [4:0]  exc_code;
  logic [63:0] exc_cause, exc_tval;

  function automatic logic misaligned(input logic [1:0] size, input logic [2:0] lo);
    case (size)
      2'b00:   misaligned = 1'b0;
      2'b01:   misaligned = lo[0];
      2'b10:   misaligned = (lo[1:0] != 2'b00);
      default: misaligned = (lo != 3'b000);
    endcase
  endfunction

  assign ld_misaligned  = mm_re && !ex0_amo && misaligned(mm_funct3[1:0], mem_va[2:0]);
  assign st_misaligned  = mm_we && !ex0_amo && misaligned(mm_funct3[1:0], mem_va[2:0]);
  // Untranslated loads / stores above the 32-bit physical address space
  assign mem_beyond_pa  = !dtrans && mm_mem && (mem_va[63:PA_W] != '0);
  // Atomics: naturally aligned, in cacheable RAM only (physical address). CBOs:
  // any address in RAM, however the page is mapped
  assign amo_is_lr      = (ex0_inst[31:27] == 5'b00010);
  assign amo_misaligned = ex0_amo && !ex0_cbo && misaligned(ex0_funct3[1:0], mem_va[2:0]);
  assign amo_uncached   = ex0_amo && (!paddr[31] || paddr[31:28] == 4'hF ||
                                      (dtrans && dt_nc && !ex0_cbo));
  assign mem_misaligned = amo_misaligned || ld_misaligned || st_misaligned;

  // The exceptions that don't depend on a memory address (all there are, except
  // for loads and stores)
  logic exc_early;
  assign exc_early = (ex0_fault == 2'd1) || (ex0_fault == 2'd2) ||
                     (!ex0_itlb &&
                      (ex0_illegal || csr_illegal || priv_illegal || ex0_ecall || ex0_ebreak));

  // Priority: fetch faults, illegal, ECALL / EBREAK, misaligned, then
  // translation (page faults), then physical-address
  // checks. Stores, SC and AMOs report store causes, loads and LR load ones.
  always_comb begin
    exc      = 1'b1;
    exc_code = 5'd0;
    // (loads and stores: whichever exception it is, the address)
    exc_tval = mm_mem ? mem_va : 64'b0;
    if (ex0_fault == 2'd1 || ex0_fault == 2'd2) begin
      exc_code = (ex0_fault == 2'd2) ? CAUSE_FETCH_PAGE : CAUSE_FETCH_ACCESS;
      exc_tval = ex0_ftval;
    end else if (ex0_itlb) begin
      exc = 1'b0;                                  // needs a walk
    end else if (ex0_illegal || csr_illegal || priv_illegal) begin
      exc_code = CAUSE_ILLEGAL_INST;
      exc_tval = {32'b0, ex0_raw};
    end else if (ex0_ecall) begin
      exc_code = CAUSE_ECALL_U + {3'b0, priv};     // 8 / 9 / 11
    end else if (ex0_ebreak) begin
      exc_code = CAUSE_BREAKPOINT;
      exc_tval = ex0_pc;
    end else if (amo_misaligned || ld_misaligned) begin
      exc_code = (amo_misaligned && !amo_is_lr) ? CAUSE_MISALIGNED_STORE : CAUSE_MISALIGNED_LOAD;
    end else if (st_misaligned) begin
      exc_code = CAUSE_MISALIGNED_STORE;
    end else if (dtrans && mm_mem) begin
      if (!d_canon || (dtlb_hit && !d_perm_ok))
        exc_code = mm_we ? CAUSE_STORE_PAGE : CAUSE_LOAD_PAGE;
      else if (dtlb_hit && amo_uncached)
        exc_code = mm_we ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
      else
        exc = 1'b0;                                // hit, or needs a walk
    end else if (amo_uncached || mem_beyond_pa) begin
      exc_code = mm_we ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
    end else begin
      exc = 1'b0;
    end
  end

  // An instruction that can't complete in EX (exception, or a TLB miss) is
  // dropped, with everything behind it, and handled from these registers with EX
  // empty: a trap in the next cycle, or a page-table walk.
  logic              exc_q, walk_q;                // take the trap / start the walk
  logic              x_fetch, x_store, x_cbo;      // instruction fetch / store, AMO or CBO
  logic [63:0]       x_pc, x_tval;
  logic [4:0]        x_code;
  logic [CK_IW-1:0]  x_ck;
  logic              x_after;
  assign exc_cause = {59'b0, x_code};

  // ---- commit / redirect ---------------------------------------------------
  // Nothing leaves EX while M1/M2 are stalled or an operand is missing.
  logic        irq_pending;
  logic [63:0] irq_cause;
  logic        trap_take, mret_take, sret_take, fencei_take, refetch_take;
  logic        sfence_take, satp_take;
  logic        mispredict0, mispredict1, lane0_redirect, commit1;
  logic [63:0] pred_next0, actual_next0, ex0_seq, ex1_seq;


  // Interrupts are taken on the lane-0 instruction (it becomes mepc and does
  // not execute), never while a divide is in flight (or a page-table walk: EX is
  // empty then).
  logic irq_sel;
  assign irq_sel     = irq_pending && !div_active;
  assign irq_take    = ex_adv && ex0_valid && irq_sel;
  assign trap_take   = irq_take || exc_q;

  // `go`: lane 0 is executed, for everything but loads and stores. Whether those
  // may commit is known late (D-TLB, exceptions), so nothing that the rest of
  // the pipeline waits for depends on it: EX moves on, and one that failed
  // (`x_fail`) redirects to itself. Only a stale prediction (its own, or lane 1's
  // beside it) makes a load or store that commits redirect: it then waits a
  // cycle, until `chk_q` says that it passed.
  // A load or store in lane 1 that fails leaves lane 0 alone. A branch in lane 1 beside a load or store doesn't know in
  // time whether that one passes: it redirects as if it did, and if not, `refail_q` does so again a cycle later.
  logic div_wait, chk_wait, chk_q, go, go_c1, x_exc, x_walk, x_fail, x_fail0, x_sq, refail_q, walking;
  // Two SD whose second is in another page than the first (then its address is all zeros or all ones where the first's
  // is the opposite), or that don't go to the cache: both are fetched again, and go one by one
  logic s2_fail, x_split;
  assign s2_fail  = (mem_va[11:4] == {8{!alu1_y[4]}} && alu1_y[11:4] == {8{alu1_y[4]}}) || !paddr[31] || paddr[31:28] == 4'hF || (dtrans && dt_nc);
  assign x_split  = ex_adv && ex0_valid && !irq_take && ex_s2 && s2_fail;
  assign div_wait = ex0_div && !div_ready;
  assign chk_wait = ex0_mem && !chk_q && (ex0_pt || (ex1_valid && ex1_pt && !ex_c1));
  assign ex_busy  = ex0_valid && (div_wait || chk_wait) && !irq_take;
  assign go       = ex_adv && ex0_valid && !irq_take && !div_wait && !ex0_itlb && !exc_early &&
                    !(ex0_mem && !chk_q);
  assign go_c1    = ex_adv && ex0_valid && !irq_take && !div_wait && ex_c1;
  assign x_sq     = ex_m1 && mispredict0;                 // the load or store is on the wrong path
  assign x_exc    = ex_adv && ex0_valid && !irq_take && exc && !x_sq;
  assign x_walk   = ex_adv && ex0_valid && !irq_take && (d_miss || ex0_itlb) && !x_sq;
  assign x_fail   = x_exc || x_walk || x_split;
  assign x_fail0  = x_fail && !ex_m1;
  assign walking  = walk_q || ptw_busy || ptw_done;       // ID waits

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      exc_q   <= 1'b0;
      walk_q  <= 1'b0;
      chk_q   <= 1'b0;
      refail_q <= 1'b0;
      no_sd2  <= 1'b0;
      x_fetch <= 1'b0;
      x_store <= 1'b0;
      x_cbo   <= 1'b0;
      x_pc    <= 64'b0;
      x_tval  <= 64'b0;
      x_code  <= 5'd0;
      x_ck    <= '0;
      x_after <= 1'b0;
    end else begin
      exc_q  <= x_exc || (ptw_done && ptw_fault != 2'd0);
      walk_q <= x_walk;
      refail_q <= x_walk && ex_c1;
      no_sd2 <= x_split || (no_sd2 && !issue_a);
      chk_q  <= ex_adv && ex0_valid && chk_wait;    // (if it failed, EX is empty then)
      if (ex0_valid) begin
        x_fetch <= ex0_itlb;
        x_store <= mm_we;
        x_cbo   <= ex0_cbo;
        x_pc    <= ex_m1 ? ex1_pc : ex0_pc;
        x_tval  <= ex0_itlb ? ex0_ftval : exc_tval;
        x_code  <= exc_code;
        x_ck    <= ex_m1 ? ex1_ck : ex0_ck;
        x_after <= ex_m1 ? ex1_after : ex0_after;
      end else if (ptw_done) begin
        case ({ptw_fault == 2'd2, x_fetch})
          2'b11:   x_code <= CAUSE_FETCH_PAGE;
          2'b01:   x_code <= CAUSE_FETCH_ACCESS;
          2'b10:   x_code <= x_store ? CAUSE_STORE_PAGE : CAUSE_LOAD_PAGE;
          default: x_code <= x_store ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
        endcase
      end
    end
  end

  // Redirects that don't come from an instruction in EX: a trap, and the end of
  // a walk for fetch (a data access is fetched again while its walk runs, and
  // waits in ID; if the walk faults, the trap drops it)
  logic x_redirect;
  assign x_redirect = exc_q || (ptw_done && x_fetch) || refail_q;

  assign mret_take   = go && ex0_mret;
  assign sret_take   = go && ex0_sret;
  assign sfence_take = go && ex0_sfence;
  assign fencei_take = go && ex0_fencei;
  // An instruction the fetch unit could not complete (stale BTB entry):
  // nothing executes, fetch restarts at its pc and the entry is dropped
  assign refetch_take = go && ex0_refetch;

  assign ex0_seq      = ex0_pc + (ex0_c ? 64'd2 : 64'd4);
  assign ex1_seq      = ex1_pc + (ex1_c ? 64'd2 : 64'd4);
  assign cc_seq       = ex_c1 ? ex1_seq : ex0_seq;
  assign pred_next0   = cc_pt ? cc_ptgt : cc_seq;
  assign actual_next0 = jump_taken ? jump_target : cc_seq;
  assign mispredict0  = go && !ex_c1 && !ex0_mret && !ex0_sret && !ex0_refetch &&
                        (pred_next0 != actual_next0);

  assign commit0        = ex_adv && ex0_valid && !irq_take && !div_wait && !chk_wait &&
                          !x_fail0 && !ex0_refetch;
  // A satp write changes the translation of everything fetched after it
  assign satp_take      = go && ex0_csr && csr_write_req && csr_addr == 12'h180;
  assign lane0_redirect = trap_take || mret_take || sret_take || fencei_take || sfence_take ||
                          satp_take || mispredict0 || refetch_take;
  // Lane 1 is younger: it commits only if lane 0 commits without redirecting
  assign commit1        = ex1_valid && commit0 && !lane0_redirect && !x_fail;
  // A taken prediction on an instruction in lane 1 that doesn't jump is always wrong
  // (commit1, with `go` instead of commit0)
  assign mispredict1    = ex_c1 ? go_c1 && (pred_next0 != actual_next0)
                                : go && !ex0_refetch && ex1_valid && ex1_pt && !lane0_redirect;

  assign ex_redirect = lane0_redirect || mispredict1 || x_fail || x_redirect;

  always_comb begin
    if (trap_take)                                    ex_target = trap_vec;
    else if (!ex0_valid)                              ex_target = x_pc;      // after a walk
    else if (ex0_itlb || (ex0_mem && !chk_q && !ex_c1)) ex_target = ex0_pc;  // x_fail
    else if (mret_take)                               ex_target = mepc;
    else if (sret_take)                               ex_target = sepc;
    else if (fencei_take || sfence_take || satp_take) ex_target = ex0_seq;
    else if (refetch_take)                            ex_target = ex0_pc;
    else if (mispredict0 || ex_c1)                    ex_target = actual_next0;
    else if (ex_m1)                                   ex_target = ex1_pc;    // x_fail
    else                                              ex_target = ex1_seq;   // mispredict1
  end

  assign tlb_flush     = sfence_take || satp_take;
  assign tlb_flush_pg  = ex0_sfence && ex0_inst[19:15] != 5'd0;
  assign tlb_flush_vpn = ex0_rs1_val[38:12];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      redirect_q <= 1'b0;
      target_q   <= 64'b0;
      bq         <= '0;
    end else begin
      redirect_q    <= ex_redirect;
      target_q      <= ex_target;
      bq.upd_valid  <= bp_upd_valid;
      bq.kill_valid <= bp_kill_valid;
      bq.rel_valid  <= bp_rel_valid;
      bq.rec_after  <= bp_rec_after;
      bq.rec_apply  <= bp_rec_apply;
      bq.rec_ck     <= bp_rec_ck;
      bq.c          <= cc_c;
      bq.branch     <= cc_branch;
      bq.jal        <= cc_jal;
      bq.jalr       <= cc_jalr;
      bq.taken      <= jump_taken;
      bq.rd         <= cc_rd;
      bq.rs1        <= cc_rs1f;
      bq.ck         <= cc_ck;
      bq.pc         <= cc_pc;
      bq.target     <= jump_target;
      bq.kill_pc    <= bp_kill_pc;
    end
  end

  // ---- page-table walker ----------------------------------------------------
  assign ptw_start = walk_q;

  // (package constants go through signals, not port expressions: Icarus
  // turns them into implicit nets there)
  logic [4:0] ptw_fill_rwxud;
  logic [1:0] ptw_acc, ptw_priv;
  assign ptw_acc  = x_fetch ? ACC_X : (x_store && !x_cbo) ? ACC_W : ACC_R;
  assign ptw_priv = x_fetch ? priv : d_priv;
  rv64_ptw u_ptw (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (ptw_start),
    .look       (1'b0),
    .flush      (tlb_flush),
    .flush_pg   (tlb_flush_pg),
    .flush_vpn  (tlb_flush_vpn),
    .vpn        (x_tval[38:12]),
    .acc        (ptw_acc),
    .priv       (ptw_priv),
    .sum        (sum),
    .mxr        (mxr),
    .satp_ppn   (satp_ppn),
    .pbmte      (pbmte),
    .busy       (ptw_busy),
    .mem_req    (ptw_mem_req),
    .mem_addr   (ptw_mem_addr),
    .mem_ack    (ptw_mem_ack),
    .mem_rvalid (ptw_rvalid),
    .mem_rdata  (ptw_late ? late_dword : ld_data),
    .done       (ptw_done),
    .fault      (ptw_fault),
    .fill_vpn   (ptw_fill_vpn),
    .fill_level (ptw_fill_level),
    .fill_ppn   (ptw_fill_ppn),
    .fill_r (ptw_fill_rwxud[0]), .fill_w (ptw_fill_rwxud[1]), .fill_x (ptw_fill_rwxud[2]),
    .fill_u (ptw_fill_rwxud[3]), .fill_d (ptw_fill_rwxud[4]), .fill_nc (ptw_fill_nc)
  );
  assign ptw_fill_perm = ptw_fill_rwxud;
  assign ptw_mem_ack   = ptw_mem_req && !mem_stall;
  assign itlb_fill     = ptw_done && ptw_fault == 2'd0 &&  x_fetch;
  assign dtlb_fill     = ptw_done && ptw_fault == 2'd0 && !x_fetch;

  // Predictor training (lane 0 control flow) and BTB cleanup for
  // non-control-flow instructions that were predicted taken
  assign bp_upd_valid  = (ex_c1 ? go_c1 && !x_fail0 : go) && (cc_branch || cc_jal || cc_jalr);
  assign bp_kill_valid = (mispredict0 && !(ex0_branch || ex0_jal || ex0_jalr)) || (mispredict1 && !ex_c1) ||
                         refetch_take;
  // The stale BTB entry belongs to the block of the parcel that carried the
  // prediction (the 2nd parcel of a 32-bit instruction when pthi is set)
  assign bp_kill_pc    = mispredict1 && !mispredict0 ? ex1_pc + (ex1_pthi ? 64'd2 : 64'd0)
                                                     : ex0_pc + (ex0_pthi ? 64'd2 : 64'd0);
  // Predictor recovery: back to the state before the redirecting instruction
  // (lane 1's own on mispredict1), plus the real outcome of a mispredicted
  // lane-0 branch / jump. EX is the commit point, so everything older has
  // committed and the same checkpoint is also the oldest one still needed.
  logic bp_from1;
  assign bp_from1     = !lane0_redirect && !x_fail0 && ex1_valid;  // (only used with a commit or redirect)
  assign bp_rec_ck    = !ex0_valid ? x_ck    : bp_from1 ? ex1_ck    : ex0_ck;
  assign bp_rec_after = !ex0_valid ? x_after : bp_from1 ? ex1_after : ex0_after;
  assign bp_rec_apply = (mispredict0 || (ex_c1 && mispredict1)) && bp_upd_valid;
  assign bp_rel_valid = commit0 || ex_redirect;
  assign bp_mispredict = mispredict0 || mispredict1 || refetch_take;

  rv64_csr #(.MTVEC_RESET(MTVEC_RESET), .FPU(FPU)) u_csr (
    .clk             (clk),
    .rst_n           (rst_n),
    .addr            (csr_addr),
    .wr_check        (csr_write_req),
    .rdata           (csr_rdata),
    .rdata_rmw       (csr_rmw),
    .access_ok       (csr_access_ok),
    .we              (go && ex0_csr && csr_write_req),
    .wdata           (csr_wdata),
    .trap            (trap_take),
    .trap_pc         (trap_pc),
    .trap_cause      (trap_cause),
    .trap_tval       (exc_q ? x_tval : 64'b0),
    .trap_vec        (trap_vec),
    .mret            (mret_take),
    .sret            (sret_take),
    .mepc_o          (mepc),
    .sepc_o          (sepc),
    .instret_inc     ({commit1, commit0 && !commit1}),    // 0, 1 or 2
    .mispredict_inc  (bp_mispredict),
    .icache_miss_inc (icache_miss),
    .dcache_miss_inc (dcache_miss),
    .irq_software    (irq_software),
    .irq_timer       (irq_timer),
    .irq_external    (irq_external),
    .irq_external_s  (irq_external_s),
    .fp_flags        (fp_flags),
    .fp_dirty        (commit0 && ex0_fp_we),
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

  assign trap_valid = trap_take;
  assign trap_cause = exc_q ? exc_cause : irq_cause;       // (never both)
  assign trap_pc    = exc_q ? x_pc : ex0_pc;

  // FENCE.I bookkeeping: fetch is blocked from the moment FENCE.I commits
  // until the D$ has been cleaned (FENCE.I leaves M2); the I$ is then
  // invalidated and fetch waits for that too (icache_inv_busy).
  logic fencei_done;
  assign fencei_done = m2a_valid && m2a_fencei && !mem_stall;
  assign icache_inv  = fencei_done;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)           fence_busy <= 1'b0;
    else if (fencei_take) fence_busy <= 1'b1;
    else if (fencei_done) fence_busy <= 1'b0;
  end

  // ---- multiplier: in EX (MUL_LATENCY = 1) or M1 (2) ----------------------
  logic [63:0] mul_y;
  logic [63:0] m1a_mul_a;                          // EX/M1 operand a (declared early)
  logic [63:0] m1a_store_data_q;

  rv64_mul u_mul (
    .op (MUL_LATENCY == 1 ? ex0_funct3[1:0] : m1a_funct3[1:0]),
    .word (MUL_LATENCY == 1 ? ex0_word      : m1a_word),
    .a  (MUL_LATENCY == 1 ? ex0_rs1_val     : m1a_mul_a),
    .b  (MUL_LATENCY == 1 ? ex0_rs2_val     : m1a_store_data_q),
    .y  (mul_y)
  );

  // ---- floating point -------------------------------------------------------
  logic        fl_we, fi_valid, fi_take;
  logic [4:0]  fl_rd, fi_rd, fp_flags, fp_start_id;
  logic [63:0] fl_data, fi_data;
  if (FPU) begin : g_fp
    rv64_fpipe u_fp (
      .clk (clk), .rst_n (rst_n),
      .id_rs1 (a_rs1), .id_rs2 (a_rs2), .id_rs3 (q_inst0[31:27]), .id_rd (a_rd),
      .id_use (a_fp_use), .id_we (a_fp_we), .id_div (a_fp_div),
      .id_a (a_fa), .id_b (a_fb), .id_c (a_fc), .id_wait (fp_id_wait),
      .ex_valid (ex0_valid), .ex_we (ex0_fp_we), .ex_div (ex0_fp_div), .ex_fi (ex0_fi), .ex_rd (ex0_rd),
      .start (commit0 && ex0_fp), .start_load (commit0 && ex0_fp_we && ex0_mem_re),
      .op (ex0_fp_op), .sqrt (ex0_fp_sqrt), .fmt (ex0_fp_dbl),
      .rm (ex0_funct3 == 3'd7 ? frm : ex0_funct3),
      .a (ex0_rs1_val), .b (ex0_rs2_val), .c (ex0_fc),
      .ld_we (fl_we), .ld_rd (fl_rd), .ld_data (fl_data),
      .fi_behind ({1'b0, m1a_fi && m1a_rd != 5'd0} + {1'b0, m2a_fi && m2a_rd != 5'd0}),
      .fi_valid (fi_valid), .fi_rd (fi_rd), .fi_data (fi_data), .fi_take (fi_take),
      .busy (fp_busy), .flags (fp_flags),
      .start_id (fp_start_id), .wb_valid (fp_wb_valid), .wb_id (fp_wb_id), .wb_data (fp_wb_data)
    );
  end else begin : g_no_fp
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused;
    assign unused = &{1'b0, a_fp_use, ex0_fp_div, ex0_fp_sqrt, ex0_fp_dbl, ex0_fp_op, ex0_fc, fl_we, fl_rd,
                      fl_data, fi_take, commit0};
    /* verilator lint_on UNUSEDSIGNAL */
    assign {a_fa, a_fb, a_fc, fp_id_wait} = '0;
    assign {fi_valid, fi_rd, fi_data, fp_busy, fp_flags} = '0;
    assign {fp_start_id, fp_wb_valid, fp_wb_id, fp_wb_data} = '0;
  end
  assign fp_wb_fflags = fp_flags;

  // ---- results -------------------------------------------------------------
  logic [63:0] ex0_result, ex0_fwd;
  always_comb begin
    if (ex0_csr)                   ex0_fwd = csr_rdata;
    else if (ex0_div)              ex0_fwd = div_result;
    else if (ex0_mul && MUL_LATENCY == 1) ex0_fwd = mul_y;
    else if (ex0_wb_sel == WB_PC4) ex0_fwd = ex0_seq;         // link: pc + 2 / 4
    else                           ex0_fwd = alu0_y;
  end
  // Loads and stores: the physical address (never forwarded)
  assign ex0_result = mm_mem ? {32'b0, paddr} : ex0_fwd;

  // ===========================================================================
  // EX/M1
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m1a_valid <= 1'b0; m1a_reg_we <= 1'b0; m1a_mem_re <= 1'b0; m1a_mem_we <= 1'b0;
      m1a_fencei <= 1'b0; m1a_mul <= 1'b0; m1a_amo <= 1'b0; m1a_rd <= 5'd0; m1a_funct3 <= 3'b0;
      m1a_word <= 1'b0;   m1a_ptw <= 1'b0;
      m1a_result <= 64'b0; m1a_store_data <= 64'b0; m1a_mul_a <= 64'b0;
      m1a_pc <= 64'b0; m1a_amo_op <= 5'b0; m1a_raw <= NOP;
      m1a_cbo <= 2'b0; m1a_fence <= 1'b0; m1a_nc <= 1'b0;
      m1b_valid <= 1'b0; m1b_reg_we <= 1'b0; m1b_rd <= 5'd0; m1b_result <= 64'b0;
      m1b_pc <= 64'b0; m1b_raw <= NOP; m1_swap <= 1'b0; m1_st2 <= 1'b0; m1b_store_data <= 64'b0;
      m1a_fp <= 1'b0; m1a_fi <= 1'b0; m1a_fld <= 1'b0; m1a_fd <= 1'b0; m1a_fid <= 5'd0;
    end else if (!mem_stall) begin
      // (a load or store always takes the first of the two: with one from lane 1, they swap)
      m1a_valid      <= ex_m1 ? commit1 : commit0;
      m1a_reg_we     <= ex_m1 ? commit1 && ex1_reg_we : commit0 && ex0_reg_we;
      m1a_fp         <= commit0 && ex0_fp;
      m1a_fi         <= commit0 && ex0_fi;
      m1a_fld        <= commit0 && ex0_fp_we && ex0_mem_re;
      m1a_fd         <= ex0_fp_we;
      m1a_fid        <= fp_start_id;
      m1a_mem_re     <= ex_m1 ? commit1 && ex1_mem_re : commit0 && ex0_mem_re;
      m1a_mem_we     <= ex_m1 ? commit1 && ex1_mem_we : commit0 && ex0_mem_we;
      m1a_fencei     <= commit0 && ex0_fencei;
      m1a_amo        <= commit0 && ex0_amo;
      m1a_mul        <= commit0 && ex0_mul && (MUL_LATENCY == 2);
      m1a_rd         <= ex_m1 ? ex1_rd : ex0_rd;
      m1a_funct3     <= mm_funct3;
      m1a_word       <= ex0_word;
      m1a_result     <= ex0_result;
      m1a_store_data <= mm_rs2;          // store data, or multiplier operand b
      m1a_mul_a      <= ex0_rs1_val;
      m1a_pc         <= ex_m1 ? ex1_pc : ex0_pc;
      m1a_amo_op     <= ex0_inst[31:27];
      m1a_cbo        <= !ex0_cbo ? 2'b00 : {ex0_inst[21:20] != 2'd0 || cbo_inval_flush, ex0_inst[21:20] != 2'd1};
      m1a_fence      <= commit0 && ex0_fence;
      m1a_nc         <= dtrans && dt_nc;
      m1a_raw        <= ex_m1 ? ex1_raw : ex0_raw;
      m1b_valid      <= ex_m1 ? commit0 : commit1;
      m1b_reg_we     <= ex_m1 ? commit0 && ex0_reg_we : commit1 && ex1_reg_we;
      m1b_rd         <= ex_m1 ? ex0_rd  : ex1_rd;
      m1b_result     <= ex_m1 ? ex0_fwd : alu1_y;
      m1b_pc         <= ex_m1 ? ex0_pc  : ex1_pc;
      m1b_raw        <= ex_m1 ? ex0_raw : ex1_raw;
      m1_swap        <= ex_m1;
      m1_st2         <= commit1 && ex_s2;
      m1b_store_data <= ex1_rs2_val;
      // The walker's PTE read takes the slot: nothing commits from EX while
      // a walk is in progress
      m1a_ptw        <= ptw_mem_req;
      if (ptw_mem_req) begin
        m1a_result   <= {32'b0, ptw_mem_addr};
        m1a_funct3   <= F3_D;
      end
    end
  end

  // ===========================================================================
  // M1: D$ lookup, store formatting, multiply
  // ===========================================================================
  logic [63:0] st_wdata;
  logic [7:0]  st_be;
  /* verilator lint_off UNUSEDSIGNAL */            // load path unused in M1
  logic [63:0] m1_unused_load;
  /* verilator lint_on UNUSEDSIGNAL */

  rv64_lsu u_lsu_st (
    .funct3     (m1a_funct3),
    .addr_lo    (m1a_result[2:0]),
    .store_data (m1a_store_data),
    .wdata      (st_wdata),
    .be         (st_be),
    .rdata      (64'b0),
    .load_data  (m1_unused_load)
  );

  assign m1a_store_data_q = m1a_store_data;

  logic [DC_MSHRS-1:0]         dl_req, dl_sent;
  logic [DC_MSHRS-1:0][31:0]   dl_addr;
  logic [$clog2(DC_MSHRS)-1:0] dl_rid;
  logic              dl_rvalid, du_req, du_rvalid, dw_req, dw_burst, dw_sent, dw_ack;
  logic [1:0]        dl_rbeat, dw_beat, m2_lid, late_lid;
  logic [31:0]       du_addr, dw_addr;
  logic [7:0]        dw_strb, du_be;
  logic [63:0]       dw_data, dc_rdata, m2_amo_new;
  logic              m2_next_late, m2_amo_wrote, late_valid, late_ready;
  logic [12:0]       lk_id, late_id;
  logic              lk_retry;
  logic [4:0]        lk_rd;

  // Tag of a load: {FP load, PTE read, rd, funct3, addr[2:0]}
  assign lk_rd   = lk_retry ? m2a_rd : m1a_rd;
  assign lk_id   = lk_retry ? {m2a_fld, m2a_ptw, lk_rd, m2a_funct3, m2a_addr_lo}
                            : {m1a_fld, m1a_ptw, lk_rd, m1a_funct3, m1a_result[2:0]};

  // If something younger that has already committed writes the same register, a
  // late load's data must not: its rd becomes x0. Found while the load is in M2
  // (everything that committed without seeing it in `pend` is in M2 or M1).
  // (f registers: ID never lets two writers of one be on their way.)
  logic       m2_over, m2_over_fi;
  logic [3:0] lq_over;                             // by load-miss queue entry
  assign m2_over = (m2b_valid && m2b_reg_we && m2b_rd == m2a_rd) ||
                   (m1a_valid && m1a_reg_we && m1a_rd == m2a_rd) ||
                   (m1b_valid && m1b_reg_we && m1b_rd == m2a_rd) || m2_over_fi;
  // (an FP instruction with a result for that x register: the register stays pending)
  assign m2_over_fi = m1a_valid && m1a_fi && m1a_rd == m2a_rd;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)       lq_over <= 4'b0;
    else if (m2_late) lq_over[m2_lid] <= m2_over && !m2a_fld;
  end

  rv64_dmem #(.ID_W(13), .MSHRS(DC_MSHRS), .DC_SETS(DC_SETS), .DC_WAYS(DC_WAYS), .DPF(DPF)) u_dmem (
    .clk          (clk),
    .rst_n        (rst_n),
    .m1_req       ((m1a_valid && (m1a_mem_re || m1a_mem_we)) || m1a_ptw),
    .m1_we        (m1a_mem_we),
    .m1_addr      (m1a_result[31:0]),
    .m1_pc        (m1a_pc[16:1]),
    .m1_ptw       (m1a_ptw),
    .m1_wdata     (st_wdata),
    .m1_be        (st_be),
    .m1_st2       (m1_st2),
    .m1_addr2     (m1b_result[11:3]),
    .m1_wdata2    (m1b_store_data),
    .m1_flush     (m1a_valid && m1a_fencei),
    .m1_nc        (m1a_nc && !m1a_ptw),
    .m1_fence     (m1a_valid && m1a_fence),
    .m1_amo       (m1a_amo),
    .m1_cbo       (m1a_cbo),
    .m1_amo_op    (m1a_amo_op),
    .m1_amo_d     (m1a_funct3[0]),
    .lk_retry     (lk_retry),
    .lk_id        (lk_id),
    .stall        (mem_stall),
    .m2_rdata     (dc_rdata),
    .m2_late      (m2_late),
    .m2_lid       (m2_lid),
    .m2_next_late (m2_next_late),
    .m2_amo_wrote (m2_amo_wrote),
    .m2_amo_new   (m2_amo_new),
    .late_valid   (late_valid),
    .late_ready   (late_ready),
    .late_id      (late_id),
    .late_lid     (late_lid),
    .late_data    (late_dword),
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

  // ===========================================================================
  // M1/M2
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m2a_valid <= 1'b0; m2a_reg_we <= 1'b0; m2a_mem_re <= 1'b0; m2a_fencei <= 1'b0;
      m2a_rd <= 5'd0; m2a_funct3 <= 3'b0; m2a_addr_lo <= 3'b0; m2a_result <= 64'b0;
      m2a_pc <= 64'b0; m2a_inst <= NOP; m2a_ptw <= 1'b0;
      m2b_valid <= 1'b0; m2b_reg_we <= 1'b0; m2b_rd <= 5'd0; m2b_result <= 64'b0;
      m2b_pc <= 64'b0; m2b_raw <= NOP; m2_swap <= 1'b0; m2_st2 <= 1'b0; m2b_st_addr <= 32'b0; m2b_st_data <= 64'b0; m2a_st <= 1'b0; m2a_st_addr <= 32'b0; m2a_st_be <= 8'b0;
      m2a_st_data <= 64'b0;
      m2a_fp <= 1'b0; m2a_fi <= 1'b0; m2a_fld <= 1'b0; m2a_fd <= 1'b0; m2a_fid <= 5'd0;
    end else if (!mem_stall) begin
      m2a_fp      <= m1a_fp;
      m2a_fi      <= m1a_fi;
      m2a_fld     <= m1a_fld;
      m2a_fd      <= m1a_fd;
      m2a_fid     <= m1a_fid;
      m2a_valid   <= m1a_valid;
      m2a_reg_we  <= m1a_reg_we;
      m2a_mem_re  <= m1a_mem_re;
      m2a_fencei  <= m1a_fencei;
      m2a_rd      <= m1a_rd;
      m2a_funct3  <= m1a_funct3;
      m2a_addr_lo <= m1a_result[2:0];
      m2a_result  <= m1a_mul ? mul_y : m1a_result;
      m2a_pc      <= m1a_pc;
      m2a_inst    <= m1a_raw;
      m2a_ptw     <= m1a_ptw;
      m2b_valid   <= m1b_valid;
      m2b_reg_we  <= m1b_reg_we;
      m2b_rd      <= m1b_rd;
      m2b_result  <= m1b_result;
      m2b_pc      <= m1b_pc;
      m2b_raw     <= m1b_raw;
      m2_swap     <= m1_swap;
      m2_st2      <= m1_st2;
      m2b_st_addr <= {m1a_result[31:12], m1b_result[11:3], 3'b000};
      m2b_st_data <= m1b_store_data;
      m2a_st      <= m1a_valid && m1a_mem_we && !m1a_amo;
      m2a_st_addr <= {m1a_result[31:3], 3'b000};
      m2a_st_be   <= st_be;
      m2a_st_data <= st_wdata;
    end
  end

  // ===========================================================================
  // M2: D$ miss handling (inside the cache), load alignment
  // ===========================================================================
  logic [63:0] ld_data;
  /* verilator lint_off UNUSEDSIGNAL */            // store path unused in M2
  logic [63:0] m2_unused_wdata;
  logic [7:0]  m2_unused_be;
  /* verilator lint_on UNUSEDSIGNAL */

  rv64_lsu u_lsu_ld (
    .funct3     (m2a_funct3),
    .addr_lo    (m2a_addr_lo),
    .store_data (64'b0),
    .wdata      (m2_unused_wdata),
    .be         (m2_unused_be),
    .rdata      (dc_rdata),
    .load_data  (ld_data)
  );

  assign m2a_data   = m2a_mem_re ? ld_data : m2a_result;
  // PTE in ld_data, or late if the read missed
  assign ptw_rvalid = (m2a_ptw && !mem_stall && !m2_late) || ptw_late;

  // Late loads, and FP results for x registers: into whichever WB lane has no
  // register write this cycle
  logic [63:0] late_val;
  logic [4:0]  late_rd;
  logic        late_reg, take0, take1, m2a_wr, m2b_wr;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] late_unused_wdata;
  logic [7:0]  late_unused_be;
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_lsu u_lsu_late (
    .funct3     (late_id[5:3]),
    .addr_lo    (late_id[2:0]),
    .store_data (64'b0),
    .wdata      (late_unused_wdata),
    .be         (late_unused_be),
    .rdata      (late_dword),
    .load_data  (late_val)
  );
  logic        late_fl, m2a_fwr;
  logic [4:0]  lw_rd;                              // what is written late: a load's data
  logic [63:0] lw_val;                             // or, if there is none, an FP result
  assign lw_rd      = late_reg ? late_rd  : fi_rd;
  assign lw_val     = late_reg ? late_val : fi_data;
  assign fi_take    = !late_reg && (take0 || take1);
  assign late_rd    = lq_over[late_lid] ? 5'd0 : late_id[10:6];
  assign ptw_late   = late_valid && late_id[11];
  assign late_reg   = late_valid && !late_id[11] && !late_id[12];
  assign late_fl    = late_valid && late_id[12];
  assign m2a_wr     = m2a_valid && m2a_reg_we && !mem_stall && !m2_late;
  assign m2b_wr     = m2b_valid && m2b_reg_we && !mem_stall;
  assign take0      = (late_reg || fi_valid) && !m2a_wr;
  assign take1      = (late_reg || fi_valid) &&  m2a_wr && !m2b_wr;
  assign late_ready = ptw_late || (late_fl ? !m2a_fwr : (!m2a_wr || !m2b_wr));

  // FP loads: their own write port. Singles are NaN-boxed
  logic [63:0] fl_raw;
  assign m2a_fwr = m2a_valid && m2a_fld && !mem_stall && !m2_late;
  assign fl_we   = m2a_fwr || late_fl;
  assign fl_rd   = m2a_fwr ? m2a_rd  : late_id[10:6];
  assign fl_raw  = m2a_fwr ? ld_data : late_val;
  assign fl_data = (m2a_fwr ? m2a_funct3[0] : late_id[3]) ? fl_raw : {32'hFFFF_FFFF, fl_raw[31:0]};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pend <= 32'b0;
    end else begin
      if (take0 || take1) pend[lw_rd] <= 1'b0;
      if (m2_late && !m2a_ptw && !m2a_fld && m2_over && !m2_over_fi)      pend[m2a_rd] <= 1'b0;
      if (m2_next_late && !lk_id[11] && !lk_id[12] && lk_rd != 5'd0)      pend[lk_rd]  <= 1'b1;   // (wins)
      if (commit0 && ex0_fi && ex0_rd != 5'd0)                            pend[ex0_rd] <= 1'b1;
    end
  end

  // While M2 is stalled, M2/WB receives bubbles (WB still drains)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mw0_valid <= 1'b0; mw0_reg_we <= 1'b0; mw0_rd <= 5'd0; mw0_data <= 64'b0;
      mw0_pc <= 64'b0; mw0_inst <= NOP;
      mw1_valid <= 1'b0; mw1_reg_we <= 1'b0; mw1_rd <= 5'd0; mw1_data <= 64'b0;
      mw0_own <= 1'b0; mw1_own <= 1'b0; mw0_late <= 1'b0; mw0_lid <= 2'd0; mw0_lrd <= 5'd0;
      late_wb_valid <= 1'b0; late_wb_lid <= 2'd0; late_wb_data <= 64'b0;
      mw1_pc <= 64'b0; mw1_raw <= NOP; mw_swap <= 1'b0; mw_st2 <= 1'b0; mw1_st_addr <= 32'b0; mw1_st_data <= 64'b0; mw0_st <= 1'b0; mw0_st_addr <= 32'b0; mw0_st_be <= 8'b0;
      mw0_st_data <= 64'b0;
      mw0_fp <= 1'b0; mw0_fi <= 1'b0; mw0_fld <= 1'b0; mw0_fd <= 1'b0; mw0_fid <= 5'd0;
      mw0_fdata <= 64'b0;
    end else begin
      mw0_fp     <= m2a_valid && !mem_stall && m2a_fp;
      mw0_fi     <= m2a_fi;
      mw0_fld    <= m2a_fwr;
      mw0_fd     <= m2a_fd;
      mw0_fid    <= m2a_fid;
      mw0_fdata  <= fl_data;
      mw0_valid  <= m2a_valid && !mem_stall;
      mw0_reg_we <= m2a_wr || take0;
      mw0_rd     <= take0 ? lw_rd  : m2a_rd;
      mw0_data   <= take0 ? lw_val : m2a_data;
      mw0_own    <= m2a_wr;
      mw0_late   <= m2a_valid && !mem_stall && m2_late;
      mw0_lid    <= m2_lid;
      mw0_lrd    <= m2a_rd;
      late_wb_valid <= (late_reg || late_fl) && late_ready;
      late_wb_lid   <= late_lid;
      late_wb_data  <= late_fl ? fl_data : late_val;
      mw0_pc     <= m2a_pc;
      mw0_inst   <= m2a_inst;
      mw1_valid  <= m2b_valid && !mem_stall;
      mw1_reg_we <= m2b_wr || take1;
      mw1_rd     <= take1 ? lw_rd  : m2b_rd;
      mw1_data   <= take1 ? lw_val : m2b_result;
      mw1_own    <= m2b_wr;
      mw1_pc     <= m2b_pc;
      mw1_raw    <= m2b_raw;
      mw_swap    <= m2_swap;
      mw_st2     <= m2_st2;
      mw1_st_addr <= m2b_st_addr;
      mw1_st_data <= m2b_st_data;
      mw0_st     <= m2a_st || (m2a_valid && m2_amo_wrote);
      mw0_st_addr <= m2a_st_addr;
      mw0_st_be  <= m2a_st_be;
      mw0_st_data <= m2_amo_wrote ? m2_amo_new : m2a_st_data;
    end
  end

  // ===========================================================================
  // Forwarding (4 operands x 6 sources), for the instructions in ID
  // ===========================================================================
  // By the next cycle EX will be in M1, M1 in M2, and M2 (or a late load) in WB.
  // An instruction only enters EX if everything ahead of it moves on, so none of
  // this needs to know about stalls or whether EX commits.
  logic        n_m2a_late, n_wbb_we, n_wba_we;
  logic [4:0]  n_wbb_rd, n_wba_rd;
  logic [63:0] n_wbb_val, n_wba_val;
  assign n_m2a_late = m1a_mem_re || m1a_mul;
  assign n_wbb_we   = (m2b_valid && m2b_reg_we) || take1;
  assign n_wbb_rd   = take1 ? lw_rd  : m2b_rd;
  assign n_wbb_val  = take1 ? lw_val : m2b_result;
  assign n_wba_we   = (m2a_valid && m2a_reg_we && !m2_late) || take0;
  assign n_wba_rd   = take0 ? lw_rd  : m2a_rd;
  assign n_wba_val  = take0 ? lw_val : m2a_data;

`define RV_FWD_SOURCES \
    .m1b_we (ex1_valid && ex1_reg_we), .m1b_rd (ex1_rd), .m1b_val (alu1_y),     \
    .m1a_we (ex0_valid && ex0_reg_we), .m1a_rd (ex0_rd), .m1a_val (ex0_fwd),    \
    .m2b_we (m1b_valid && m1b_reg_we), .m2b_rd (m1b_rd), .m2b_val (m1b_result), \
    .m2a_we (m1a_valid && m1a_reg_we), .m2a_rd (m1a_rd), .m2a_val (m1a_result), \
    .wbb_we (n_wbb_we), .wbb_rd (n_wbb_rd), .wbb_val (n_wbb_val),               \
    .wba_we (n_wba_we), .wba_rd (n_wba_rd), .wba_val (n_wba_val),               \
    .m2a_late (n_m2a_late)

  rv64_forward_unit u_fwd_0a (.rs (a_rs1), .reg_val (a_rs1_data), `RV_FWD_SOURCES,
                              .late (a_rs1_late), .val (a_rs1_fwd));
  rv64_forward_unit u_fwd_0b (.rs (a_rs2), .reg_val (a_rs2_data), `RV_FWD_SOURCES,
                              .late (a_rs2_late), .val (a_rs2_fwd));
  rv64_forward_unit u_fwd_1a (.rs (b_rs1), .reg_val (b_rs1_data), `RV_FWD_SOURCES,
                              .late (b_rs1_late), .val (b_rs1_fwd));
  rv64_forward_unit u_fwd_1b (.rs (b_rs2), .reg_val (b_rs2_data), `RV_FWD_SOURCES,
                              .late (b_rs2_late), .val (b_rs2_fwd));

`undef RV_FWD_SOURCES

  // An instruction held in EX keeps its operands, and takes in the data of a
  // missed load it waits for (`pend`) when that is written back.
  logic snoop;
  assign snoop        = take0 || take1;
  assign ex0_rs1_keep = (snoop && ex0_rs1 != 5'd0 && lw_rd == ex0_rs1) ? lw_val : ex0_rs1_val;
  assign ex0_rs2_keep = (snoop && ex0_rs2 != 5'd0 && lw_rd == ex0_rs2) ? lw_val : ex0_rs2_val;
  assign ex1_rs1_keep = (snoop && ex1_rs1 != 5'd0 && lw_rd == ex1_rs1) ? lw_val : ex1_rs1_val;
  assign ex1_rs2_keep = (snoop && ex1_rs2 != 5'd0 && lw_rd == ex1_rs2) ? lw_val : ex1_rs2_val;

  // ===========================================================================
  // WB
  // ===========================================================================
  assign wb0_we   = mw0_reg_we;
  assign wb0_rd   = mw0_rd;
  assign wb0_data = mw0_data;
  assign wb1_we   = mw1_reg_we;
  assign wb1_rd   = mw1_rd;
  assign wb1_data = mw1_data;

  assign retire_valid  = mw0_valid;
  assign retire_valid1 = mw1_valid;
  assign retire_pc     = mw0_pc;
  assign retire_inst   = mw0_inst;
  assign retire_late   = mw0_valid && mw0_late && (mw0_lrd != 5'd0 || mw0_fd);
  assign retire_fp     = mw0_fp;
  assign retire_fid    = mw0_fid;
  assign retire_lid    = mw0_lid;
  assign retire_we     = (mw0_valid && mw0_own && wb0_rd != 5'd0) || retire_late || mw0_fld ||
                         (mw0_fp && (!mw0_fi || mw0_lrd != 5'd0));
  assign retire_rd     = (mw0_late || mw0_fld || mw0_fp) ? {mw0_fd, mw0_lrd} : {1'b0, wb0_rd};
  assign retire_wdata  = mw0_fld ? mw0_fdata : wb0_data;
  assign retire_st     = mw0_valid && mw0_st;
  assign retire_st_addr = mw0_st_addr;
  assign retire_st_be  = mw0_st_be;
  assign retire_st_data = mw0_st_data;
  assign retire_pc1    = mw1_pc;
  assign retire_inst1  = mw1_raw;
  assign retire_swap   = mw_swap;
  assign retire_st1    = mw1_valid && mw_st2;
  assign retire_st_addr1 = mw1_st_addr;
  assign retire_st_data1 = mw1_st_data;
  assign retire_we1    = mw1_valid && mw1_own && wb1_rd != 5'd0;
  assign retire_rd1    = wb1_rd;
  assign retire_wdata1 = wb1_data;

  // ===========================================================================
  // Bus interface unit
  // ===========================================================================
  rv64_biu #(.MSHRS(DC_MSHRS), .IMSHRS(IC_MSHRS)) u_biu (
    .clk (clk), .rst_n (rst_n),
    .d_req (dl_req), .d_addr (dl_addr), .d_sent (dl_sent),
    .d_rvalid (dl_rvalid), .d_rid (dl_rid), .d_rbeat (dl_rbeat),
    .u_req (du_req), .u_addr (du_addr), .u_be (du_be), .u_rvalid (du_rvalid),
    .w_req (dw_req), .w_burst (dw_burst), .w_addr (dw_addr), .w_strb (dw_strb),
    .w_beat (dw_beat), .w_data (dw_data), .w_sent (dw_sent), .w_ack (dw_ack),
    .i_req (ic_bus_req), .i_addr (ic_bus_addr), .i_sent (ic_bus_sent),
    .i_rvalid (ic_bus_rvalid), .i_rid (ic_bus_rid), .i_rbeat (ic_bus_rbeat),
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
