// rv64_ooo_lsu.sv - load/store unit of the out-of-order core
//
//   AGU    : address, D-TLB (and the page-table walker), exceptions. Memory
//            instructions come as soon as their address operand is ready, not
//            in program order.
//   lookup : loads and PTE reads search the D$ and the store queue together
//   align  : a hit's result is written back and bypassed to EX. (It has been
//            aligned and extended before its source was chosen: rv64_ldfmt)
// A load that misses leaves the lookup stage for the load-miss queue (LMQ)
// and writes back when its data arrives; one that finds no room stays and
// looks up again.
//
// Store queue: a ring with three pointers.
//     head .. cmt  : committed, waiting for the D$ (drained in order)
//     cmt  .. tail : in flight; allocated at dispatch. The AGU fills in the
//                    address, the store-data port the data, in either order
// Every memory instruction knows `sq`, the tail at its dispatch: the entries
// before it are its older stores. A load takes each byte from the youngest
// of those that wrote it. If one of them still lacks the data for a byte the
// load wants, the load has to wait.
//
// Memory-order speculation: a load doesn't wait for older stores whose address
// is still unknown. The load table notes, by ROB number, what every load in
// flight has read. A store that gets its address looks for younger loads that
// read the same bytes too early and reports them in `viol`; the core runs
// them again, and everything after them, once they are the oldest instruction.
//
// Two cores (COH = 1): loads of the same bytes may not swap if the other core writes them in between. The load table also
// notes which loads' lines have left the D$ since (`lt_lost`: a probe or a replacement; from then on the D$ hears of no write).
// A load that looks up reports the younger ones of them that have read the same bytes in `viol`, as a store does.
//
// Never block an older instruction: only the oldest memory instruction that
// isn't done (`old_rob`, from the issue queue) may sit in the AGU or the lookup
// stage for something that depends on older ones: a page-table walk, its turn
// for a special access, a store's data. Any other goes back to the issue queue
// (`iq_ag_retry`, `iq_lk_retry`).
//
// Special accesses (atomics, uncached): stay in the AGU until they are the
// oldest instruction and the committed stores have drained, then run in the
// D$'s special port. From then on the instruction must commit (`sp_lock`
// keeps interrupts out; one taken in the very cycle before squashes it).
//
// Squash: `kill` removes everything younger than kill_rob, `flush`
// everything uncommitted. A walk under way goes on; its fault is ignored.

module rv64_ooo_lsu
  import rv64_pkg::*;
#(
  parameter int ROB   = 32,
  parameter int SQ    = 8,                       // power of two
  parameter int LMQ   = 8,
  parameter int IQ    = 16,                      // issue-queue entries
  parameter int MSHRS = 4,
  parameter int DC_SETS = 128,                   // D$: x DC_WAYS x 32 bytes
  parameter int DC_WAYS = 4,
  parameter int DPF   = 4,                       // rv64_dpf: how far ahead (0: none)
  parameter int COH   = 0,                       // 1: coherent with another core's D$
  parameter int NA    = 32,                      // architectural registers
  parameter int W     = 3,                       // dispatched, committed per cycle
  parameter int RW    = $clog2(ROB),             // (derived)
  parameter int PW    = $clog2(NA + ROB),
  parameter int SW    = $clog2(SQ),
  parameter int IXW   = $clog2(IQ),
  parameter int LW    = $clog2(LMQ),
  parameter int MW    = $clog2(MSHRS)
)(
  input  logic          clk,
  input  logic          rst_n,

  // The load in the lookup stage, for rv64_dpf
  output logic [RW-1:0]    lk_rob,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [15:0]      lk_pc,                // PC[16:1]
  /* verilator lint_on UNUSEDSIGNAL */

  // ROB head, squash
  input  logic [RW-1:0]    rob_head,
  input  logic          head_valid,
  input  logic          kill,
  input  logic [RW-1:0]    kill_rob,
  input  logic [SW:0]   kill_sq,                 // store-queue tail to go back to
  input  logic          flush,

  // Translation state
  input  logic          dtrans,
  input  logic [1:0]    d_priv,
  input  logic          sum,
  input  logic          mxr,
  input  logic [43:0]   satp_ppn,
  input  logic          pbmte,
  input  logic          tlb_flush,
  input  logic          tlb_flush_pg,            // only the page of tlb_flush_vpn
  input  logic [26:0]   tlb_flush_vpn,

  // Dispatch: stores entering this cycle
  input  logic [1:0]    sq_alloc,
  input  logic [W-1:0]  d_fire,                  // anything entering, and where
  input  logic [W-1:0][RW-1:0] d_rob,
  output logic [SW:0]   sq_tail,
  output logic [SW:0]   sq_free,

  // Issue
  output logic          i_ready,
  input  logic          i_valid,
  input  logic [RW-1:0]    i_rob,
  input  logic [PW-1:0]    i_d,
  input  logic [63:0]   i_op1,
  input  logic [63:0]   i_op2,
  input  logic [IXW-1:0] i_ix,                   // issue-queue entry
  input  logic [W+3:0]  i_o1,                    // which operand it is, one-hot: {write registers, align stage, i_op1}
  input  logic [W+3:0]  i_o2,
  input  logic [W+1:0][63:0] wr,                 // the register file's write registers
  input  logic [63:0]   i_imm,
  input  logic [2:0]    i_funct3,
  input  logic          i_box,                   // FLW: NaN-box the word
  input  logic          i_we,                    // store, SC, AMO
  input  logic          i_amo,                   // atomic, CBO or FENCE
  input  logic [1:0]    i_cbo,                   // CBO: {write back, invalidate}
  input  logic          i_fence,
  input  logic [4:0]    i_amo_op,
  input  logic          i_rl,                    // atomic: after all stores before it
  input  logic [SW:0]   i_sq,

  // Issue, second port: a store that only wants its address translated. Never held up
  input  logic          b_valid,
  input  logic [RW-1:0] b_i_rob,
  input  logic [63:0]   b_i_op1,
  input  logic [W+3:0]  b_i_o1,
  input  logic [IXW-1:0] b_i_ix,
  input  logic [63:0]   b_i_imm,
  input  logic [1:0]    b_i_size,
  input  logic [SW-1:0] b_i_sq,
  output logic          iq_b_done,
  output logic          iq_b_retry,              // not an ordinary one: to the first port
  output logic [IXW-1:0] iq_b_ix,
  output logic [1:0]    vs_done,                 // stores finished: address (a cycle ago) and data are there
  output logic [1:0][RW-1:0] vs_rob,

  // Answers to the issue queue
  input  logic          old_v,
  input  logic [RW-1:0] old_rob,
  output logic          iq_ag_done,
  output logic          iq_ag_retry,
  output logic [IXW-1:0] iq_ag_ix,
  output logic          iq_lk_done,
  output logic          iq_lk_retry,
  output logic [IXW-1:0] iq_lk_ix,
  output logic          iq_st_data,

  // Store data
  input  logic          s_valid,
  input  logic [RW-1:0] s_rob,
  input  logic [SW-1:0] s_sq,
  input  logic [1:0]    s_size,
  input  logic [63:0]   s_op,
  input  logic [W+3:0]  s_o,

  // The load in the lookup stage, for early wakeup
  output logic [PW-1:0]    lk_tag,
  output logic          lk_hit,
  output logic          ln_go,                   // and in the next cycle: a new one with
  output logic [PW-1:0] ln_tag,                  // destination ln_tag, or the same again
  output logic          ln_hold,
  output logic [63:0]   ld_val,                  // align stage

  // Results
  output logic          wb_v,
  output logic [RW-1:0]    wb_rob,
  output logic [PW-1:0]    wb_d,
  output logic [63:0]   wb_data,
  output logic [2:0]      wk_v,                  // wakeups: hit, late load, special access
  output logic [2:0][PW-1:0] wk_tag,
  output logic          ag_done,                 // finished in the AGU (stores, exceptions)
  output logic [RW-1:0]    ag_rob,
  output logic          sd_done,                 // a store has got its data (and address)
  output logic [RW-1:0] sd_rob,
  output logic [ROB-1:0] viol,                   // loads that read too early, by ROB number
  output logic          exc_v,
  output logic [4:0]    exc_code,
  output logic [63:0]   exc_tval,

  // Commit
  input  logic [1:0]    c_store,                 // stores committed this cycle
  input  logic          c_any,
  output logic          sp_lock,
  output logic [W-1:0][31:0] tr_addr,            // the next W stores to commit (trace)
  output logic [W-1:0][7:0]  tr_be,
  output logic [W-1:0][63:0] tr_data,
  output logic          tr_amo_wrote,            // last atomic
  output logic [31:0]   tr_amo_addr,
  output logic [7:0]    tr_amo_be,
  output logic [63:0]   tr_amo_data,

  // FENCE.I: write back the D$ (level request until fl_done)
  input  logic          fl_req,
  output logic          fl_done,

  // Page-table walk for a fetch address (level request until iw_done)
  input  logic          iw_req,
  input  logic [26:0]   iw_vpn,
  input  logic [1:0]    iw_priv,
  output logic          iw_done,
  output logic [1:0]    iw_fault,
  output logic          itlb_fill,
  output logic [26:0]   fill_vpn,
  output logic [1:0]    fill_level,
  output logic [19:0]   fill_ppn,
  output logic [4:0]    fill_perm,               // {d, u, x, w, r}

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
  input  logic                   wr_ack,
  // Another core (COH = 1, docs/two-cores.md; else tie the inputs to 0). See rv64_dcache
  output logic [MSHRS-1:0][1:0] co_kind,
  output logic [MSHRS-1:0][DC_WAYS-1:0] co_ways,
  input  logic                  co_excl,
  input  logic                  co_own,
  input  logic [1:0]            co_own_id,
  input  logic                  co_pb_valid,
  input  logic [26:0]           co_pb_line,
  input  logic                  co_pb_take,
  input  logic [3:0]            co_pb_id,
  output logic                  co_pb_ready,
  output logic                  co_an_valid,
  output logic [3:0]            co_an_id,
  output logic                  co_an_kept,
  input  logic                  co_aw            // the address of a write-back was accepted
);

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] nw,
                                        input logic [7:0] m);
    for (int b = 0; b < 8; b++) merge[8*b +: 8] = m[b] ? nw[8*b +: 8] : old[8*b +: 8];
  endfunction

  logic [RW-1:0] kill_age;
  assign kill_age = kill_rob - rob_head;

  // ================================================================== AGU
  logic          a_v, a_we, a_amo, a_rl, a_old, a_retry, a_box, a_fence;
  logic [1:0]    a_cbo;
  logic [IXW-1:0] a_ix;
  logic [RW-1:0] a_rob;
  logic [4:0]    a_amo_op;
  logic [PW-1:0]    a_d;
  logic [63:0]   a_imm;
  logic [2:0]    a_f3;
  logic [SW:0]   a_sq;
  logic          a_kill, a_leave;
  logic [63:0]   op1, op2, va;
  assign a_old  = old_v && (old_rob == a_rob);
  assign a_kill = a_sq_k[rp];
  assign va     = op1 + a_imm;

  // ---- translation
  logic        tl_hit, tl_r, tl_w, tl_x, tl_u, tl_d, tl_nc, perm_ok, canon, dtlb_fill, fill_nc;
  logic [19:0] tl_ppn;
  logic [1:0]  a_acc;
  logic [31:0] pa;
  // LR translates as a load; so does a CBO, but its faults are a store's
  assign a_acc = (a_we && a_cbo == '0) ? ACC_W : ACC_R;
  rv64_tlb #(.ENTRIES(8)) u_dtlb (
    .clk        (clk),
    .rst_n      (rst_n),
    .flush      (tlb_flush),
    .flush_pg   (tlb_flush_pg),
    .flush_vpn  (tlb_flush_vpn),
    .vpn        (va[38:12]),
    .hit        (tl_hit),
    .ppn        (tl_ppn),
    .r (tl_r), .w (tl_w), .x (tl_x), .u (tl_u), .d (tl_d), .nc (tl_nc),
    /* verilator lint_off PINCONNECTEMPTY */
    .e_hit (), .e_pg (), .e_rwxud (),
    /* verilator lint_on PINCONNECTEMPTY */
    .fill       (dtlb_fill),
    .fill_vpn   (fill_vpn),
    .fill_level (fill_level),
    .fill_ppn   (fill_ppn),
    .fill_r (fill_perm[0]), .fill_w (fill_perm[1]), .fill_x (fill_perm[2]),
    .fill_u (fill_perm[3]), .fill_d (fill_perm[4]), .fill_nc (fill_nc)
  );
  rv64_pte_perm u_perm (.acc (a_acc), .priv (d_priv), .sum (sum), .mxr (mxr),
                        .r (tl_r), .w (tl_w), .x (tl_x), .u (tl_u), .a (1'b1), .d (tl_d),
                        .ok (perm_ok));
  assign canon = (va[63:38] == {26{va[38]}});
  assign pa    = dtrans ? {tl_ppn, va[11:0]} : va[31:0];

  // ---- exceptions: misaligned, then translation, then the physical address
  logic       mis, walk_v, need_walk, a_exc, amo_bad, ram;
  logic [1:0] walk_f;                            // result of the walk for this access
  always_comb begin
    case (a_f3[1:0])
      2'b00:   mis = 1'b0;
      2'b01:   mis = va[0];
      2'b10:   mis = (va[1:0] != 2'b00);
      default: mis = (va[2:0] != 3'b000);
    endcase
    if (a_cbo != '0) mis = 1'b0;
  end
  // Atomics: cacheable only. CBOs: any address in RAM, however the page is mapped
  assign ram       = pa[31] && pa[31:28] != 4'hF;
  assign amo_bad   = a_amo && (!ram || (a_cbo == '0 && dtrans && tl_nc));
  assign need_walk = dtrans && canon && !tl_hit && !mis && !(walk_v && walk_f != 2'd0) && !a_fence;
  assign exc_tval  = va;
  always_comb begin
    a_exc    = 1'b1;
    exc_code = a_we ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
    if (mis)
      exc_code = a_we ? CAUSE_MISALIGNED_STORE : CAUSE_MISALIGNED_LOAD;
    else if (dtrans) begin
      if (!canon || (tl_hit && !perm_ok) || (!tl_hit && walk_v && walk_f == 2'd2))
        exc_code = a_we ? CAUSE_STORE_PAGE : CAUSE_LOAD_PAGE;
      else if (!((!tl_hit && walk_v && walk_f == 2'd1) || (tl_hit && amo_bad)))
        a_exc = 1'b0;                            // hit, or walk pending
    end else if (va[63:PA_W] == '0 && !amo_bad)
      a_exc = 1'b0;
    if (a_fence) a_exc = 1'b0;                   // (no address)
  end

  // ---- where it goes
  logic a_live, a_ready, a_sp, a_go_ld, a_go_st, a_go_sp, a_go_fn, m1_free, sp_busy, sp_done;
  logic [SW:0] sq_head, sq_cmt;
  assign a_live  = a_v && !a_kill;
  assign a_ready = a_live && !a_exc && !need_walk;               // physical address known
  assign a_sp    = a_amo || !ram || (dtrans && tl_nc);
  assign a_go_ld = a_ready && !a_sp && !a_we && m1_free;
  assign a_go_st = a_ready && !a_sp &&  a_we;
  assign exc_v   = a_live && a_exc;
  assign a_retry = a_live && !a_exc && !a_old && (need_walk || a_sp);
  assign a_leave = exc_v || a_go_ld || a_go_st || a_retry || (sp_busy && sp_done) || a_go_fn;
  assign iq_ag_done  = exc_v || a_go_st || (sp_busy && sp_done) || a_go_fn;
  assign iq_ag_retry = a_retry;
  assign iq_ag_ix    = a_ix;
  assign ag_done = exc_v || a_go_fn ||
                   (sp_busy && sp_done && a_we && !a_amo);
  assign ag_rob  = a_rob;

  // Two places, used in turn: the one that `rp` points to is the AGU, the other takes the next instruction. So
  // the issue queue learns from a register whether there is room, not from what the translation says in this
  // cycle. One that waits behind another is younger or not the oldest: nobody needs it to go first.
  localparam int AC = RW + PW + IXW + 64 + 3 + 1 + 1 + 1 + 1 + 5 + 2 + 1 + SW + 1;
  logic               rp, wp, a_gone, ot_kill;   // read, write; the AGU's leaves, the other one is squashed
  logic [1:0]         as_v, a_sq_k;              // valid; squashed now
  logic [1:0][AC-1:0] as_c;
  logic [1:0][63:0]   as_1, as_2;
  logic [1:0][W+3:0]  as_o1, as_o2;              // where the operands come from in this cycle: in the first one only
  logic [1:0][63:0]   as_v1, as_v2;              // the operands
  assign i_ready = !as_v[wp];
  assign a_gone  = a_v && (a_leave || a_kill);
  assign ot_kill = as_v[!rp] && a_sq_k[!rp];
  for (genvar g = 0; g < 2; g++) begin : g_as
    logic [RW-1:0] rob, age;
    logic [AC-RW-1:0] c;
    assign as_c[g]   = {rob, c};
    assign age       = rob - rob_head;
    assign a_sq_k[g] = flush || (kill && age > kill_age);
    always_comb begin
      as_v1[g] = (as_1[g] & {64{as_o1[g][0]}}) | (ld_val & {64{as_o1[g][1]}});
      as_v2[g] = (as_2[g] & {64{as_o2[g][0]}}) | (ld_val & {64{as_o2[g][1]}});
      for (int w = 0; w < W + 2; w++) begin
        as_v1[g] = as_v1[g] | (wr[w] & {64{as_o1[g][2+w]}});
        as_v2[g] = as_v2[g] | (wr[w] & {64{as_o2[g][2+w]}});
      end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        as_v[g] <= 1'b0;  rob <= '0;  c <= '0;  as_1[g] <= 64'b0;  as_2[g] <= 64'b0;  as_o1[g] <= '0;  as_o2[g] <= '0;
      end else if (!as_v[g] && wp == 1'(g)) begin        // (free: may take anything)
        as_v[g]  <= i_valid;                     // (the issue queue has applied the squash)
        rob      <= i_rob;
        c        <= {i_d, i_ix, i_imm, i_funct3, i_box, i_we, i_amo, i_rl, i_amo_op, i_cbo, i_fence, i_sq};
        as_1[g]  <= i_op1;
        as_2[g]  <= i_op2;
        as_o1[g] <= i_o1;
        as_o2[g] <= i_o2;
      end else begin
        if ((rp == 1'(g)) ? a_gone : a_sq_k[g]) as_v[g] <= 1'b0;
        as_1[g]  <= as_v1[g];                    // the bypass is there for one cycle
        as_2[g]  <= as_v2[g];
        as_o1[g] <= (W+4)'(1);
        as_o2[g] <= (W+4)'(1);
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rp <= 1'b0;  wp <= 1'b0;
    end else begin
      if (a_gone)       rp <= !rp;
      if (i_valid)      wp <= !wp;
      else if (ot_kill) wp <= !rp;               // (its place is free again, and the next one)
    end
  end
  assign a_v = as_v[rp];
  assign {a_rob, a_d, a_ix, a_imm, a_f3, a_box, a_we, a_amo, a_rl, a_amo_op, a_cbo, a_fence, a_sq} = as_c[rp];
  assign op1      = as_v1[rp];
  assign op2      = as_v2[rp];

  // ---- store formatting
  logic [63:0] st_wdata;
  logic [7:0]  a_be;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] st_unused;
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_lsu u_fmt (.funct3 (a_f3), .addr_lo (va[2:0]), .store_data (op2), .wdata (st_wdata),
                  .be (a_be), .rdata (64'b0), .load_data (st_unused));

  // =================================================== second AGU: stores
  // It takes ordinary stores: aligned, cached, page in the D-TLB, allowed. All others go back to the issue
  // queue after a cycle and then through the first AGU: faults, walks and devices start in one place only.
  // Its TLB is a copy: the contents depend on fills and flushes alone.
  logic           b_v, b_ok, b_go, b_mis, b_canon;
  logic [RW-1:0]  b_rob;
  logic [63:0]    b_op1, b_imm, b_va, b_base;
  logic [W+3:0]   b_o1;
  logic [IXW-1:0] b_ix;
  logic [1:0]     b_size;
  logic [SW-1:0]  bx;
  /* verilator lint_off UNUSEDSIGNAL */          // (the offset is in b_va)
  logic [31:0]    b_pa;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]     b_be;
  logic           bt_hit, bt_r, bt_w, bt_x, bt_u, bt_d, bt_nc, b_perm;
  logic [19:0]    bt_ppn;
  always_comb begin
    b_base = (b_op1 & {64{b_o1[0]}}) | (ld_val & {64{b_o1[1]}});
    for (int w = 0; w < W + 2; w++) b_base = b_base | (wr[w] & {64{b_o1[2+w]}});
  end
  assign b_va   = b_base + b_imm;
  rv64_tlb #(.ENTRIES(8)) u_btlb (
    .clk        (clk),
    .rst_n      (rst_n),
    .flush      (tlb_flush),
    .flush_pg   (tlb_flush_pg),
    .flush_vpn  (tlb_flush_vpn),
    .vpn        (b_va[38:12]),
    .hit        (bt_hit),
    .ppn        (bt_ppn),
    .r (bt_r), .w (bt_w), .x (bt_x), .u (bt_u), .d (bt_d), .nc (bt_nc),
    /* verilator lint_off PINCONNECTEMPTY */
    .e_hit (), .e_pg (), .e_rwxud (),
    /* verilator lint_on PINCONNECTEMPTY */
    .fill       (dtlb_fill),
    .fill_vpn   (fill_vpn),
    .fill_level (fill_level),
    .fill_ppn   (fill_ppn),
    .fill_r (fill_perm[0]), .fill_w (fill_perm[1]), .fill_x (fill_perm[2]),
    .fill_u (fill_perm[3]), .fill_d (fill_perm[4]), .fill_nc (fill_nc)
  );
  rv64_pte_perm u_bperm (.acc (ACC_W), .priv (d_priv), .sum (sum), .mxr (mxr),
                         .r (bt_r), .w (bt_w), .x (bt_x), .u (bt_u), .a (1'b1), .d (bt_d),
                         .ok (b_perm));
  assign b_canon = (b_va[63:38] == {26{b_va[38]}});
  assign b_pa    = dtrans ? {bt_ppn, b_va[11:0]} : b_va[31:0];
  always_comb begin
    case (b_size)
      2'b00:   begin b_mis = 1'b0;               b_be = 8'h01 << b_va[2:0]; end
      2'b01:   begin b_mis = b_va[0];            b_be = 8'h03 << b_va[2:0]; end
      2'b10:   begin b_mis = (b_va[1:0] != '0);  b_be = 8'h0F << b_va[2:0]; end
      default: begin b_mis = (b_va[2:0] != '0);  b_be = 8'hFF; end
    endcase
  end
  assign b_ok = !b_mis && b_pa[31] && b_pa[31:28] != 4'hF &&
                (dtrans ? b_canon && bt_hit && b_perm && !bt_nc : b_va[63:PA_W] == '0);
  // (one that is squashed in this cycle does no harm: its entries are not handed out again before the next)
  assign b_go       = b_v && b_ok;
  assign iq_b_done  = b_go;
  assign iq_b_retry = b_v && !b_ok;
  assign iq_b_ix    = b_ix;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      b_v <= 1'b0;  b_rob <= '0;  b_op1 <= 64'b0;  b_o1 <= '0;  b_ix <= '0;  b_imm <= 64'b0;
      b_size <= 2'd0;  bx <= '0;
    end else begin
      b_v      <= b_valid;                       // (the issue queue has applied the squash)
      b_rob    <= b_i_rob;
      b_op1    <= b_i_op1;
      b_o1     <= b_i_o1;
      b_ix     <= b_i_ix;
      b_imm    <= b_i_imm;
      b_size   <= b_i_size;
      bx       <= b_i_sq;
    end
  end

  // ===================================================== page-table walker
  logic        pt_start, pt_busy, pt_done, pt_req, pt_ack, pt_rvalid;
  logic        pt_fetch, pt_own, pt_nofill;      // for fetch; AGU op still alive; stale
  logic [1:0]  pt_fault, pt_acc, pt_priv;
  logic [31:0] pt_addr;
  logic [63:0] pt_rdata;
  logic        walk_q;
  logic [1:0]  walk_fq;
  // A walk reads committed memory only: with a wrong-path store's PTE it would
  // leave a translation in the TLB that never existed. So it first waits for
  // the older stores to commit.
  // Until then, and for accesses that aren't the oldest, the walker only looks into its second-level TLB (pt_look).
  // Whatever is there was put there by a walk that was meant to happen, and a wrong path may use it like any
  // translation in the first level. The access itself goes on as if nothing had been asked: it tries again.
  logic pt_look;
  assign pt_start = !pt_busy && !pt_done && (iw_req || (a_live && need_walk && !walk_v));
  assign pt_look  = !iw_req && !(a_old && a_sq == sq_cmt);
  assign pt_acc   = iw_req ? ACC_X : a_acc;
  assign pt_priv  = iw_req ? iw_priv : d_priv;
  assign walk_v   = walk_q || (pt_done && pt_own);
  assign walk_f   = walk_q ? walk_fq : pt_fault;
  assign iw_done  = pt_done && pt_fetch;
  assign iw_fault = pt_fault;
  assign itlb_fill = pt_done && pt_fault == 2'd0 &&  pt_fetch && !pt_nofill && !tlb_flush;
  assign dtlb_fill = pt_done && pt_fault == 2'd0 && !pt_fetch && !pt_nofill && !tlb_flush;

  rv64_ptw u_ptw (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (pt_start),
    .look       (pt_look),
    .flush      (tlb_flush),
    .flush_pg   (tlb_flush_pg),
    .flush_vpn  (tlb_flush_vpn),
    .vpn        (iw_req ? iw_vpn : va[38:12]),
    .acc        (pt_acc),
    .priv       (pt_priv),
    .sum        (sum),
    .mxr        (mxr),
    .satp_ppn   (satp_ppn),
    .pbmte      (pbmte),
    .busy       (pt_busy),
    .mem_req    (pt_req),
    .mem_addr   (pt_addr),
    .mem_ack    (pt_ack),
    .mem_rvalid (pt_rvalid),
    .mem_rdata  (pt_rdata),
    .done       (pt_done),
    .fault      (pt_fault),
    .fill_vpn   (fill_vpn),
    .fill_level (fill_level),
    .fill_ppn   (fill_ppn),
    .fill_r (fill_perm[0]), .fill_w (fill_perm[1]), .fill_x (fill_perm[2]),
    .fill_u (fill_perm[3]), .fill_d (fill_perm[4]), .fill_nc (fill_nc)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pt_fetch <= 1'b0;  pt_own <= 1'b0;  pt_nofill <= 1'b0;
      walk_q <= 1'b0;    walk_fq <= 2'd0;
    end else begin
      if (pt_start) begin
        pt_fetch  <= iw_req;
        pt_own    <= !iw_req && !pt_look;
        pt_nofill <= tlb_flush;
      end else begin
        if (a_kill || pt_done) pt_own <= 1'b0;
        if (tlb_flush)         pt_nofill <= 1'b1;
      end
      if (a_kill || a_leave)      walk_q <= 1'b0;
      else if (pt_done && pt_own) begin walk_q <= 1'b1; walk_fq <= pt_fault; end
    end
  end

  // =============================================================== lookup
  logic          m1_v, m1_ptw, m1_kill, m1_acc, m1_retry, m1_back, m1_gone, m1_box;
  logic [IXW-1:0] m1_ix;
  logic [RW-1:0]    m1_rob, m1_age;
  logic [PW-1:0]    m1_d;
  logic [2:0]    m1_f3;
  logic [31:0]   m1_addr;
  logic [7:0]    m1_be;
  logic [SW:0]   m1_sq;
  logic          covered, dc_hit, dc_wait, lq_room;
  logic          dc_hit0, dc_wait0;              // before the store queue has its say
  logic [MW-1:0] dc_mshr;
  logic [63:0]   dc_val, fw_data;                // results already, not doublewords
  logic [7:0]    fw_mask;
  assign m1_age  = m1_rob - rob_head;
  assign m1_kill = !m1_ptw && (flush || (kill && m1_age > kill_age));
  assign m1_acc  = m1_v && (dc_hit || covered || dc_wait);
  assign m1_back  = m1_v && !m1_ptw && fw_block && !(old_v && old_rob == m1_rob);
  assign m1_retry = m1_back && !m1_kill;
  assign m1_gone = !m1_v || m1_acc || m1_back;           // (squashed: it is free in the next cycle)
  assign m1_free = m1_gone && !pt_req;
  assign pt_ack  = pt_req && m1_gone;
  assign iq_lk_done  = m1_acc && !m1_ptw && !m1_kill;
  assign iq_lk_retry = m1_retry;
  assign iq_lk_ix    = m1_ix;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m1_v <= 1'b0;  m1_ptw <= 1'b0;  m1_rob <= '0;  m1_d <= '0;  m1_f3 <= 3'd0;
      m1_addr <= 32'b0;  m1_be <= 8'b0;  m1_sq <= '0;  m1_ix <= '0;
      m1_box <= 1'b0;
    end else if (pt_ack) begin
      m1_v <= 1'b1;  m1_ptw <= 1'b1;  m1_d <= '0;  m1_f3 <= F3_D;  m1_box <= 1'b0;
      m1_addr <= pt_addr;  m1_be <= 8'hFF;
    end else if (a_go_ld) begin
      m1_v <= 1'b1;  m1_ptw <= 1'b0;  m1_rob <= a_rob;  m1_d <= a_d;  m1_f3 <= a_f3;
      m1_addr <= pa;  m1_be <= a_be;  m1_sq <= a_sq;  m1_ix <= a_ix;
      m1_box <= a_box;
    end else if (m1_acc || m1_kill || m1_retry) begin
      m1_v <= 1'b0;
    end
  end

  // ---- store queue
  logic [SQ-1:0][28:0] sq_addr;
  logic [SQ-1:0][63:0] sq_data;
  logic [SQ-1:0][7:0]  sq_be;
  logic [SQ-1:0]       sq_nop;                   // written already (uncached)
  logic [SQ-1:0]       sq_av, sq_dv;             // address, data valid
  logic                sq_pop, st_req, st_ack;
  logic [SW-1:0]       hx, ax;
  assign hx      = sq_head[SW-1:0];
  assign ax      = a_sq[SW-1:0];
  assign sq_free = (SW+1)'(SQ) - (sq_tail - sq_head);
  logic [SQ-1:0] sq_dw, sq_next, sq_line, sq_skip;   // sq_dw: all of a doubleword; sq_line: first of four; sq_skip: no refill
  // The two entries at the head once more, in registers, by the last bit of their number: the D$ gets its store
  // from there. A committed entry doesn't change, and has been as it is since the cycle before at least
  logic [1:0][28:0] hs_addr;
  logic [1:0][63:0] hs_data;
  logic [1:0][7:0]  hs_be;
  logic [1:0]       hs_nop, hs_line;             // hs_line: sq_line, below
  for (genvar g = 0; g < 2; g++) begin : g_hs
    logic [SW-1:0] ix;
    logic [28:0]   ad;
    logic [63:0]   dt;
    logic [7:0]    be;
    logic          nop, ln;
    assign ix = {hx[SW-1:1] + (SW-1)'(hx[0] && g == 0), 1'(g)};
    always_comb begin
      ad = '0;  dt = '0;  be = '0;  nop = 1'b0;  ln = 1'b0;
      for (int i = 0; i < SQ; i++)
        if (ix == SW'(i)) begin
          ad = ad | sq_addr[i];  dt = dt | sq_data[i];  be = be | sq_be[i];  nop = nop | sq_nop[i];
          ln = ln | sq_line[i];
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        hs_addr[g] <= '0;  hs_data[g] <= '0;  hs_be[g] <= '0;  hs_nop[g] <= 1'b0;  hs_line[g] <= 1'b0;
      end else begin
        hs_addr[g] <= ad;  hs_data[g] <= dt;  hs_be[g] <= be;  hs_nop[g] <= nop;  hs_line[g] <= ln;
      end
    end
  end
  assign st_req  = (sq_head != sq_cmt) && !hs_nop[hx[0]];
  assign sq_pop  = (sq_head != sq_cmt) && (hs_nop[hx[0]] || st_ack);

  // Four stores one behind the other that write a whole line: it needn't be read (rv64_dcache). `sq_next`:
  // the entry is the doubleword after the one before it, in the same line. Known a cycle after the addresses.
  // If not all four have committed yet, the first waits for the others, but not for long: something between
  // them may be waiting until the store queue is empty
  logic          st_line, st_full, st_soon;
  logic [2:0]    st_late;
  for (genvar g = 0; g < SQ; g++) begin : g_line
    localparam int P1 = (g + SQ - 1) % SQ, N1 = (g + 1) % SQ, N2 = (g + 2) % SQ, N3 = (g + 3) % SQ;
    logic in_line;
    assign in_line = sq_av[g] && sq_av[P1] && sq_addr[g][28:2] == sq_addr[P1][28:2];
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        sq_next[g] <= 1'b0;  sq_skip[g] <= 1'b0;
      end else begin
        sq_next[g] <= in_line && sq_dw[g] && sq_addr[g][1:0] == sq_addr[P1][1:0] + 2'd1 && sq_addr[g][1:0] != 2'd0;
        // (the line of the one before: asked for already. With another core, one that is written whole is asked for, too)
        sq_skip[g] <= (COH == 0 && sq_line[g]) || in_line;
      end
    end
    assign sq_dw[g]   = sq_be[g] == 8'hFF && !sq_nop[g];
    // (three that follow each other in one line can only follow doubleword 0)
    assign sq_line[g] = sq_av[g] && sq_dw[g] && sq_next[N1] && sq_next[N2] && sq_next[N3];
  end
  assign st_line = hs_line[hx[0]];               // (a cycle late: once four have committed, nothing changes any more)
  assign st_full = st_line && (sq_cmt - sq_head) >= (SW+1)'(4);
  assign st_soon = st_line && !st_full && st_late != 3'd7;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)                 st_late <= 3'd0;
    else if (drained)           st_late <= 3'd0; // (the first hasn't committed either)
    else if (!st_soon || sq_pop) st_late <= (st_line && !st_full && !sq_pop) ? st_late : 3'd0;
    else                        st_late <= st_late + 3'd1;
  end

  // Refills for the committed stores behind the head: the first pf_n of them need
  // nothing more
  logic [SW:0]   pf_n;
  logic [SW-1:0] pf_ix;
  logic          pf_v, pf_done, pf_skip, pf_full, pf_part;   // pf_full: four stores for a whole line; pf_part: not all of them have committed yet
  logic [28:0]   pf_addr;
  assign pf_ix   = hx + pf_n[SW-1:0];
  assign pf_v    = (pf_n < sq_cmt - sq_head);
  assign pf_skip = pf_v && (sq_nop[pf_ix] || sq_skip[pf_ix]);
  always_comb begin
    pf_addr = '0;
    for (int i = 0; i < SQ; i++) if (pf_ix == SW'(i)) pf_addr = sq_addr[i];
  end
  logic [SW:0] pf_left;
  assign pf_left = (sq_cmt - sq_head) - pf_n;
  assign pf_full = COH != 0 && sq_line[pf_ix] && pf_left >= (SW+1)'(4);
  assign pf_part = COH != 0 && sq_line[pf_ix] && pf_left <  (SW+1)'(4);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) pf_n <= (SW+1)'(1);
    else if ((pf_done || pf_skip) && !sq_pop)                            pf_n <= pf_n + 1'b1;
    else if (sq_pop && !(pf_done || pf_skip) && pf_n != (SW+1)'(1))      pf_n <= pf_n - 1'b1;
  end

  logic [SQ-1:0] sq_new;                         // entries being allocated: less than sq_alloc behind the tail
  for (genvar g = 0; g < SQ; g++) begin : g_new
    logic [SW-1:0] behind;
    assign behind    = SW'(g) - sq_tail[SW-1:0];
    assign sq_new[g] = {1'b0, behind} < (SW+1)'(sq_alloc);
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sq_addr <= '0;  sq_data <= '0;  sq_be <= '0;  sq_nop <= '0;  sq_av <= '0;  sq_dv <= '0;
      sq_head <= '0;  sq_cmt  <= '0;  sq_tail <= '0;
    end else begin
      // (here and below, loops: an index into elements of 29, 7, 5 or 3 bits would be a multiplication)
      for (int i = 0; i < SQ; i++)
        if (sq_wr[i]) begin
          sq_addr[i] <= pa[31:3];
          sq_be[i]   <= a_be;
          sq_nop[i]  <= sp_busy;                 // (then it goes when that is done)
          sq_av[i]   <= a_go_st || (sp_busy && sp_done);
        end else if (sq_wb[i]) begin
          sq_addr[i] <= b_pa[31:3];
          sq_be[i]   <= b_be;
          sq_nop[i]  <= 1'b0;
          sq_av[i]   <= b_go;
        end
      if (sd_v) begin
        sq_data[sd_ix] <= sd_data;
        sq_dv[sd_ix]   <= 1'b1;
      end
      for (int i = 0; i < SQ; i++) if (sq_new[i]) begin sq_av[i] <= 1'b0; sq_dv[i] <= 1'b0; end
      if (sq_pop) sq_head <= sq_head + 1'b1;
      sq_cmt <= sq_cmt + (SW+1)'(c_store);
      if (flush)     sq_tail <= sq_cmt;          // (nothing commits in the same cycle)
      else if (kill) sq_tail <= kill_sq;
      else           sq_tail <= sq_tail + (SW+1)'(sq_alloc);
    end
  end

  // ---- store data: registered with the operand, written the next cycle
  logic          sd_v;
  logic [W+3:0]  sd_o;
  logic [SW-1:0] sd_ix;
  logic [1:0]    sd_size;
  logic [63:0]   sd_val, sd_op, sd_data;
  always_comb begin
    sd_op = (sd_val & {64{sd_o[0]}}) | (ld_val & {64{sd_o[1]}});
    for (int w = 0; w < W + 2; w++) sd_op = sd_op | (wr[w] & {64{sd_o[2+w]}});
  end
  assign iq_st_data = sd_v;
  assign sd_done = sd_v && sq_av[sd_ix];         // (one whose address comes now is finished in the next cycle: vs_done)
  always_comb begin                              // aligned, so copies in every lane will do
    case (sd_size)
      2'd0:    sd_data = {8{sd_op[7:0]}};
      2'd1:    sd_data = {4{sd_op[15:0]}};
      2'd2:    sd_data = {2{sd_op[31:0]}};
      default: sd_data = sd_op;
    endcase
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sd_v <= 1'b0;  sd_o <= '0;  sd_ix <= '0;  sd_size <= 2'd0;  sd_val <= 64'b0;  sd_rob <= '0;
    end else begin
      sd_v    <= s_valid;                        // (a squashed one does no harm: its entry is
      sd_o    <= s_o;                            //  not handed out again this soon)
      sd_ix   <= s_sq;
      sd_size <= s_size;
      sd_val  <= s_op;
      sd_rob  <= s_rob;
    end
  end

  // ---- bytes of older stores, from the youngest that has them
  // Entries stay where they are; what depends on their age is known from the cycle before, with the head of
  // that cycle: which are older than the load (`sq_old`) and which of two is the younger one (`sq_yng`). An
  // entry that has left since may still answer: the D$ has the same, or a younger entry does.
  logic [SQ-1:0]    sq_old, sq_past, sq_hit, sq_nd;
  logic [SQ-1:0]    old_a, old_m, old_c;         // older than: the load in the AGU, the one in lookup; committed
  logic [SQ-1:0][SQ-1:0] sq_yng;                 // [i][j]: j is younger than i
  logic             fw_block;
  logic [SQ-1:0][63:0] sf_data;                  // the entry's data as the load would get it, and what it has of it
  logic [SQ-1:0][7:0]  sf_mask;
  for (genvar g = 0; g < SQ; g++) begin : g_old
    logic [SW-1:0] at;                           // its distance from the head
    assign at         = SW'(g) - hx;
    assign old_a[g]   = {1'b0, at} < (a_sq   - sq_head);
    assign old_m[g]   = {1'b0, at} < (m1_sq  - sq_head);
    assign old_c[g]   = {1'b0, at} < (sq_cmt - sq_head);
    if (g == SQ - 1) begin : g_l assign sq_past[g] = 1'b1; end
    else             begin : g_n assign sq_past[g] = {1'b0, hx} < (SW+1)'(g + 1); end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sq_old <= '0;  sq_yng <= '0;
    end else begin
      sq_old <= nx_sel ? (pt_req ? old_c : old_a) : m1_ptw ? old_c : old_m;
      for (int i = 0; i < SQ; i++)
        for (int j = 0; j < SQ; j++)
          sq_yng[i][j] <= (sq_past[i] == sq_past[j]) ? (j > i) : sq_past[i];
    end
  end
  // sq_same: the entry has the load's doubleword (sq_addr == m1_addr). Found a cycle
  // ahead, as either address arrives
  logic [SQ-1:0]    sq_same, sq_wr, sq_wb;       // sq_wr, sq_wb: may get its address now, first / second AGU (it counts with sq_av)
  logic             nx_sel, wr_same, wb_same;    // for what may enter now, not for what is in lookup
  logic [28:0]      nx_dw;                       // what is looked up next
  assign nx_sel  = m1_gone;            // (without a load in lookup the answer doesn't matter)
  assign nx_dw   = pt_req ? pt_addr[31:3] : pa[31:3];
  assign wr_same = !nx_sel ? (pa[31:3] == m1_addr[31:3]) : (!pt_req || pa[31:3] == pt_addr[31:3]);
  assign wb_same = (b_pa[31:3] == (nx_sel ? nx_dw : m1_addr[31:3]));
  for (genvar g = 0; g < SQ; g++) begin : g_same
    assign sq_wb[g] = b_v && (bx == SW'(g));
    assign sq_wr[g] = a_v && a_we && !a_amo && !a_fence && (ax == SW'(g));
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n)        sq_same[g] <= 1'b1;     // (both addresses are 0)
      else if (sq_wr[g]) sq_same[g] <= wr_same;
      else if (sq_wb[g]) sq_same[g] <= wb_same;
      else if (nx_sel)   sq_same[g] <= (sq_addr[g] == nx_dw);
    end
  end
  for (genvar g = 0; g < SQ; g++) begin : g_fw
    assign sq_hit[g] = m1_v && sq_old[g] && sq_av[g] && sq_same[g] && !sq_nop[g];
    assign sq_nd[g]  = sq_hit[g] && !sq_dv[g] && ((sq_be[g] & m1_be) != 8'b0);
    rv64_ldfmt u_fmt (.funct3 (m1_f3), .lo (m1_addr[2:0]), .box (m1_box), .data (sq_data[g]), .mask (sq_be[g]),
                      .fdata (sf_data[g]), .fmask (sf_mask[g]));
  end
  for (genvar b = 0; b < 8; b++) begin : g_fb
    logic [SQ-1:0] h, y;                         // has the byte; and no younger one does
    logic [7:0]    v;
    for (genvar g = 0; g < SQ; g++) begin : g_e
      assign h[g] = sq_hit[g] && sf_mask[g][b];
      assign y[g] = h[g] && ((h & sq_yng[g]) == '0);
    end
    always_comb begin
      v = 8'b0;
      for (int i = 0; i < SQ; i++) v = v | (sf_data[i][8*b +: 8] & {8{y[i]}});
    end
    assign fw_mask[b]        = (h != '0);
    assign fw_data[8*b +: 8] = v;
  end
  assign fw_block = (sq_nd != '0);
  // Does it get everything here? From the bytes of the doubleword, which is quicker than `fw_mask` == all
  logic [7:0] cov;
  always_comb begin
    cov = ~m1_be;
    for (int i = 0; i < SQ; i++) cov = cov | (sq_be[i] & {8{sq_hit[i]}});
  end
  assign covered = (cov == 8'hFF) && !fw_block;
  // All this is known too late to tell the D$ whether it may start a refill. So a load with an older store to its
  // doubleword waits a cycle for that, and then goes by what was found out before
  logic m1_stay, cov_q, miss_ok;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m1_stay <= 1'b0;  cov_q <= 1'b0;
    end else begin
      m1_stay <= m1_v && !(m1_acc || m1_kill || m1_retry);
      cov_q   <= covered || fw_block;
    end
  end
  assign miss_ok = lq_room && ((sq_hit == '0) || (m1_stay && !cov_q));
  assign dc_hit  = dc_hit0 && !fw_block;
  assign dc_wait = dc_wait0 && !fw_block && !covered;

  logic lk_v;
  assign lk_v   = m1_v && !m1_ptw && (m1_d != '0);
  assign lk_tag = m1_d;
  assign lk_hit = dc_hit || covered;
  assign ln_go   = a_go_ld && (a_d != '0);
  assign ln_tag  = a_d;
  assign ln_hold = lk_v && !(m1_acc || m1_back);     // (whether it is squashed doesn't matter: its readers are, too)

  // =========================================================== load table
  // What each load in flight has read. A store that has got its address looks there in the next cycle, from
  // registers (vq_*): then the load that was in the lookup stage beside it is in the table as well, and one that
  // is there now has seen the store. Only with that look the store is finished, so no load behind it commits
  // before. (A load that took all its bytes from a store in between is run again for nothing; that is rare.)
  logic [1:0]           vq_v;                    // first and second AGU
  logic [1:0][RW-1:0]   vq_rob;
  logic [1:0][28:0]     vq_addr;
  logic [1:0][7:0]      vq_be;
  logic [1:0][SW-1:0]   vq_ix;
  logic [1:0][RW-1:0]   vq_age;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      vq_v <= '0;  vq_rob <= '0;  vq_addr <= '0;  vq_be <= '0;  vq_ix <= '0;
    end else begin
      vq_v    <= {b_go, a_go_st};                // (a squashed one does no harm: what it marks is squashed, too)
      vq_rob  <= {b_rob, a_rob};
      vq_addr <= {b_pa[31:3], pa[31:3]};
      vq_be   <= {b_be, a_be};
      vq_ix   <= {bx, ax};
    end
  end
  for (genvar p = 0; p < 2; p++) begin : g_vq
    assign vq_age[p]  = vq_rob[p] - rob_head;
    assign vs_done[p] = vq_v[p] && sq_dv[vq_ix[p]];
    assign vs_rob[p]  = vq_rob[p];
  end
  // With another core: the load that has just looked up, and the loads whose line has left since they did. Compared with
  // a part of the address only: a load that is run again for nothing does no harm.
  // The bit comes two cycles after the line has gone. That is soon enough: in the cycle in which a line goes no load reads the D$
  // besides the one that replaces it, and its next refill takes longer than that
  logic                 vl_v;
  logic [RW-1:0]        vl_rob, vl_age;
  logic [8:0]           vl_addr;                 // doubleword in its page
  logic [7:0]           vl_be;
  logic [ROB-1:0]       lt_lost;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 lost_v;
  logic [26:0]          lost_line;               // (16 KiB of it used)
  /* verilator lint_on UNUSEDSIGNAL */
  assign vl_age = vl_rob - rob_head;
  if (COH != 0) begin : g_vl
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        vl_v <= 1'b0;  vl_rob <= '0;  vl_addr <= '0;  vl_be <= '0;  lt_lost <= '0;
      end else begin
        vl_v    <= iq_lk_done;
        vl_rob  <= m1_rob;
        vl_addr <= m1_addr[11:3];
        vl_be   <= m1_be;
        for (int i = 0; i < ROB; i++) begin
          if (lost_v && lt_addr[i][12:2] == lost_line[10:0]) lt_lost[i] <= 1'b1;
          if (iq_lk_done && m1_rob == RW'(i))                lt_lost[i] <= 1'b0;
        end
      end
    end
  end else begin : g_no_vl
    assign {vl_v, vl_rob, vl_addr, vl_be, lt_lost} = '0;
  end
  logic [ROB-1:0]       lt_v;
  logic [ROB-1:0][28:0] lt_addr;
  logic [ROB-1:0][7:0]  lt_be;
  for (genvar g = 0; g < ROB; g++) begin : g_viol
    logic [RW-1:0] age;
    logic [1:0]    vh;
    assign age     = RW'(g) - rob_head;
    for (genvar p = 0; p < 2; p++) begin : g_p
      assign vh[p] = vq_v[p] && (age > vq_age[p]) && lt_addr[g] == vq_addr[p] && (lt_be[g] & vq_be[p]) != 8'b0;
    end
    assign viol[g] = lt_v[g] && (vh != '0 || (vl_v && lt_lost[g] && (age > vl_age) && lt_addr[g][8:0] == vl_addr && (lt_be[g] & vl_be) != 8'b0));
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lt_v <= '0;  lt_addr <= '0;  lt_be <= '0;
    end else begin
      for (int i = 0; i < ROB; i++)
        if (iq_lk_done && m1_rob == RW'(i)) begin
          lt_v[i]    <= 1'b1;
          lt_addr[i] <= m1_addr[31:3];
          lt_be[i]   <= m1_be;
        end
      for (int k = 0; k < W; k++) if (d_fire[k]) lt_v[d_rob[k]] <= 1'b0;
    end
  end

  // ====================================================== load-miss queue
  logic [LMQ-1:0]           q_v, q_got, q_ptw, q_young, q_box;
  logic [LMQ-1:0][MW-1:0]   q_mshr;
  logic [LMQ-1:0][1:0]      q_beat;
  logic [LMQ-1:0][7:0]      q_mask;
  logic [LMQ-1:0][63:0]     q_data;
  logic [LMQ-1:0][RW-1:0]      q_rob;
  logic [LMQ-1:0][PW-1:0]      q_d;
  logic [LMQ-1:0][2:0]      q_f3, q_lo;
  logic                     fl_v, late_v, late_ok;
  logic [MW-1:0]            fl_mshr;
  logic [1:0]               fl_beat;
  logic [63:0]              fl_data, late_val;
  logic [LW-1:0]            q_free, late;
  logic [RW-1:0]            late_rob;            // fields of entry `late`
  logic [PW-1:0]            late_d;
  for (genvar g = 0; g < LMQ; g++) begin : g_young
    logic [RW-1:0] age;
    assign age        = q_rob[g] - rob_head;
    assign q_young[g] = !q_ptw[g] && (flush || (kill && age > kill_age));
  end
  // (its data is the result, as in the lookup stage)
  logic [LMQ-1:0][63:0]     q_fill;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [LMQ-1:0][7:0]      q_fm;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar g = 0; g < LMQ; g++) begin : g_fill
    rv64_ldfmt u_fmt (.funct3 (q_f3[g]), .lo (q_lo[g]), .box (q_box[g]), .data (fl_data), .mask (8'hFF),
                      .fdata (q_fill[g]), .fmask (q_fm[g]));
  end
  always_comb begin
    lq_room = 1'b0;  q_free = '0;
    late_v  = 1'b0;  late   = '0;
    for (int i = LMQ - 1; i >= 0; i--) begin
      if (!q_v[i])            begin lq_room = 1'b1; q_free = LW'(i); end
      if (q_v[i] && q_got[i]) begin late_v  = 1'b1; late   = LW'(i); end
    end
  end
  always_comb begin
    late_rob = '0;  late_d = '0;
    for (int i = 0; i < LMQ; i++)
      if (late == LW'(i)) begin
        late_rob = q_rob[i];  late_d = q_d[i];
      end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      q_v <= '0;  q_got <= '0;  q_ptw <= '0;  q_mshr <= '0;  q_beat <= '0;  q_mask <= '0;
      q_data <= '0;  q_rob <= '0;  q_d <= '0;  q_f3 <= '0;  q_lo <= '0;
      q_box <= '0;
    end else begin
      for (int i = 0; i < LMQ; i++) begin
        if (q_v[i] && !q_got[i] && fl_v && fl_mshr == q_mshr[i] && fl_beat == q_beat[i]) begin
          q_got[i]  <= 1'b1;
          q_data[i] <= merge(q_fill[i], q_data[i], q_mask[i]);
        end
        if (q_young[i]) q_v[i] <= 1'b0;
      end
      if (late_v && late_ok) q_v[late] <= 1'b0;
      for (int i = 0; i < LMQ; i++)
        if (!q_v[i] && q_free == LW'(i)) begin   // (a free entry may take anything: whether it counts is known late)
          q_v[i]    <= m1_v && !m1_kill && dc_wait;
          q_got[i]  <= 1'b0;
          q_ptw[i]  <= m1_ptw;
          q_mshr[i] <= dc_mshr;
          q_beat[i] <= m1_addr[4:3];
          q_mask[i] <= fw_mask;
          q_data[i] <= fw_data;
          q_rob[i]  <= m1_rob;
          q_d[i]    <= m1_d;
          q_f3[i]   <= m1_f3;
          q_box[i]  <= m1_box;
          q_lo[i]   <= m1_addr[2:0];
        end
    end
  end

  // ================================================================ align
  logic        m2_v, m2_ptw;
  logic [RW-1:0]  m2_rob;
  logic [PW-1:0]  m2_d;
  (* max_fanout = 16 *) logic [63:0] m2_dw;      // the load's result: wanted all over the core
  logic [63:0] sp_rdata, sp_new;
  logic [63:0] sp_val;
  logic [31:0] sp_pa;                            // its address (below)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]  sp_m;
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_ldfmt u_fmt_sp (.funct3 (a_f3), .lo (sp_pa[2:0]), .box (a_box), .data (sp_rdata), .mask (8'hFF),
                       .fdata (sp_val), .fmask (sp_m));
  logic        sp_ld;                            // a special access with a result
  assign sp_ld = sp_busy && sp_done && (a_amo || !a_we);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m2_v <= 1'b0;  m2_ptw <= 1'b0;  m2_rob <= '0;  m2_d <= '0;
    end else if (sp_ld) begin                    // (the lookup stage is empty)
      m2_v  <= 1'b1;   m2_ptw <= 1'b0;   m2_rob <= a_rob;  m2_d <= a_d;
    end else begin
      m2_v   <= m1_v && !m1_kill && lk_hit;
      m2_ptw <= m1_ptw;
      m2_rob <= m1_rob;
      m2_d   <= m1_d;
    end
  end

  assign ld_val   = m2_dw;
  // (one of the two is 0)
  always_ff @(posedge clk) m2_dw <= dc_val | (sp_val & {64{sp_ld}});
  assign late_val = q_data[late];

  // Write-back: a hit, else a late load. PTE reads go to the walker instead.
  logic m2_reg, late_ptw;
  assign m2_reg    = m2_v && !m2_ptw;
  assign late_ptw  = late_v && q_ptw[late];
  assign late_ok   = late_ptw || !m2_reg;
  assign wb_v      = m2_reg || (late_v && !late_ptw);
  assign wb_rob    = m2_reg ? m2_rob : late_rob;
  assign wb_d      = m2_reg ? m2_d   : late_d;
  assign wb_data   = m2_reg ? ld_val : late_val;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pt_rvalid <= 1'b0;  pt_rdata <= 64'b0;
    end else begin
      pt_rvalid <= (m2_v && m2_ptw) || late_ptw;
      pt_rdata  <= late_ptw ? late_val : m2_dw;
    end
  end

  // Dependents of a hit (or special access) may read the register next cycle,
  // when it is in the align stage; those of a late load after its write
  assign wk_v[0]   = lk_v && lk_hit;
  assign wk_tag[0] = m1_d;
  assign wk_v[2]   = sp_ld && (a_d != '0);
  assign wk_tag[2] = a_d;
  assign wk_v[1]   = late_v && !late_ptw && !m2_reg && (late_d != '0);
  assign wk_tag[1] = late_d;

  // ===================================================== special accesses
  logic drained, sp_wrote, fl_busy;
  assign drained = (sq_head == sq_cmt);
  // An atomic without `rl` needn't wait until the stores before it are written: only for those of the
  // same doubleword (told by the address in the page) and those before the last FENCE. It looks at them
  // in its first cycle at the head, when all of them have committed, and starts in the next
  logic          a_head, am_pass, fn_wait;
  logic [SW:0]   fn_sq;
  logic [SW:0]   n_cmt;
  logic [SQ-1:0] am_hit;
  assign a_head = a_live && head_valid && (a_rob == rob_head);
  assign n_cmt  = sq_cmt - sq_head;
  for (genvar g = 0; g < SQ; g++) begin : g_am
    logic [SW-1:0] pos;
    assign pos       = SW'(g) - hx;
    assign am_hit[g] = {1'b0, pos} < n_cmt && !sq_nop[g] && sq_addr[g][8:0] == va[11:3];
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      am_pass <= 1'b0;  fn_wait <= 1'b0;  fn_sq <= '0;
    end else begin
      am_pass <= a_head && a_amo && !a_fence && !a_rl && a_cbo == '0 && !fn_wait && am_hit == '0 && !a_leave;
      if (a_go_fn) begin
        fn_wait <= !drained;
        fn_sq   <= sq_cmt;
      end else if (sq_head == fn_sq) begin
        fn_wait <= 1'b0;
      end
    end
  end
  // FENCE: at the head of the ROB all older loads have their data. The younger ones
  // have been waiting in the issue queue, as behind an atomic.
  // With another core, one that orders stores before loads (`rl`) also waits until the stores are written
  assign a_go_fn = a_live && a_fence && head_valid && (a_rob == rob_head) && !(COH != 0 && a_rl && !drained);
  // A walk may still be under way for a load that is gone (wrong path, interrupt). Nothing special starts
  // beside it: an atomic would read the PTE, the align stage has one place for both results, and a
  // PTE's miss during a flush would lose the dirty line it evicts. Nor in the cycle in which a walk ends:
  // its translation may evict the special access's own one, which then would walk beside itself
  logic sp_turn, sp_soon;
  assign sp_turn = !sp_busy && head_valid && (a_rob == rob_head) && (drained || am_pass) && !m1_v && !m2_v && !pt_busy && !pt_done;
  assign a_go_sp = a_ready && a_sp && !a_fence && sp_turn && (a_amo || !a_we || sq_dv[ax]);
  // The D$ hears of an atomic before its address is translated and checked: nearly always it starts now. If
  // not, the D$ has looked for nothing
  assign sp_soon = a_v && a_amo && !a_fence && a_cbo == '0 && sp_turn;
  assign fl_done = fl_busy && sp_done;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sp_busy <= 1'b0;  sp_lock <= 1'b0;  fl_busy <= 1'b0;
      tr_amo_wrote <= 1'b0;  tr_amo_addr <= 32'b0;  tr_amo_be <= 8'b0;  tr_amo_data <= 64'b0;
    end else begin
      if (a_go_sp)      sp_busy <= 1'b1;
      else if (sp_done) sp_busy <= 1'b0;
      if (a_go_sp)      sp_lock <= 1'b1;
      else if (c_any)   sp_lock <= 1'b0;
      if (fl_done)                                                 fl_busy <= 1'b0;
      else if (fl_req && drained && !m1_v && !sp_busy && !pt_busy) fl_busy <= 1'b1;
      if (a_go_sp || a_go_fn) tr_amo_wrote <= 1'b0;
      if (sp_busy && sp_done && a_amo) begin
        tr_amo_wrote <= sp_wrote;
        tr_amo_addr  <= {pa[31:3], 3'b000};
        tr_amo_be    <= a_be;
        tr_amo_data  <= sp_new;
      end
    end
  end

  // The line of an atomic that waits for its turn is asked for ahead, once
  logic        am_ask, am_asked, am_seen;
  logic [26:0] am_line;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      am_ask <= 1'b0;  am_asked <= 1'b0;  am_seen <= 1'b0;  am_line <= '0;
    end else begin
      am_seen  <= a_live && !a_leave && (am_seen || (a_ready && a_amo && a_cbo == '0));
      am_ask   <= a_live && !a_leave && !a_go_sp && !(hp_done && am_asked) && (am_seen ? am_ask : (a_ready && a_amo && a_cbo == '0));
      am_asked <= am_ask;                        // (hp_done comes a cycle after the line was taken)
      if (!am_seen) am_line <= pa[31:5];
    end
  end

  // A special access uses its address from a register: straight from the AGU it would be a
  // path through the TLB, the D$ and the whole bus. (It starts the cycle after a_go_sp anyway.) The rest likewise
  logic [7:0]  sp_be;
  logic        sp_amo, sp_we, sp_dbl;
  logic [1:0]  sp_cbo;
  logic [4:0]  sp_op;
  logic [63:0] sp_wdata;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sp_pa <= 32'b0;  sp_be <= 8'b0;  sp_wdata <= 64'b0;
      {sp_amo, sp_we, sp_dbl, sp_cbo, sp_op} <= '0;
    end else if (a_go_sp) begin
      sp_pa <= pa;     sp_be <= a_be;
      sp_wdata <= a_amo ? st_wdata : sq_data[ax];
      {sp_amo, sp_we, sp_dbl, sp_cbo, sp_op} <= {a_amo, a_we, a_f3[0], a_cbo, a_amo_op};
    end
  end
  assign ur_addr = sp_pa;
  assign ur_be   = sp_be;
  for (genvar g = 0; g < W; g++) begin : g_tr
    logic [SW-1:0] cx;
    assign cx         = sq_cmt[SW-1:0] + SW'(g);
    assign tr_be[g]   = sq_be[cx];
    assign tr_data[g] = sq_data[cx];
    always_comb begin
      tr_addr[g] = '0;
      for (int i = 0; i < SQ; i++) if (cx == SW'(i)) tr_addr[g] = {sq_addr[i], 3'b000};
    end
  end

  // =================================================================== D$
  // Lines to prefetch. Loads come from wrong paths too, and in any order
  /* verilator lint_off UNUSEDSIGNAL */
  logic        hp_req, hp_done;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [26:0] hp_line;
  assign lk_rob = m1_rob;
  if (DPF != 0) begin : g_dpf
    rv64_dpf #(.AHEAD (DPF)) u_dpf (
      .clk (clk), .rst_n (rst_n), .clear ((sp_busy || fl_busy) && !sp_done), .ld_v (m1_v && !m1_ptw),
      .ld_pc (lk_pc), .ld_addr (m1_addr), .req (hp_req), .line (hp_line), .done (hp_done && !am_asked)
    );
  end else begin : g_no_dpf
    assign {hp_req, hp_line} = '0;
  end

  rv64_dcache #(.SETS(DC_SETS), .WAYS(DC_WAYS), .MSHRS(MSHRS), .COH(COH)) u_dcache (
    .clk        (clk),
    .rst_n      (rst_n),
    .ld_req     (m1_v),
    .ld_addr    (m1_addr),
    .ld_miss_ok (miss_ok),
    .ld_hit     (dc_hit0),
    /* verilator lint_off PINCONNECTEMPTY */
    .ld_data    (),
    /* verilator lint_on PINCONNECTEMPTY */
    .ld_f3      (m1_f3),
    .ld_box     (m1_box),
    .ld_fw      (fw_data),
    .ld_fwm     (fw_mask),
    .ld_val     (dc_val),
    .ld_wait    (dc_wait0),
    .ld_mshr    (dc_mshr),
    .st_req     (st_req),
    .st_addr    ({hs_addr[hx[0]], 3'b000}),
    .st_data    (hs_data[hx[0]]),
    .st_be      (hs_be[hx[0]]),
    .st_full    (st_full),
    .st_soon    (st_soon),
    .st_ack     (st_ack),
    .pf_req     (pf_v && !pf_skip && !pf_part),
    .pf_addr    ({pf_addr, 3'b000}),
    .pf_done    (pf_done),
    .hp_req     (hp_req || am_ask),
    .hp_line    (am_ask ? am_line : hp_line),
    .hp_done    (hp_done),
    .fill_valid (fl_v),
    .fill_mshr  (fl_mshr),
    .fill_beat  (fl_beat),
    .fill_data  (fl_data),
    .sp_req     ((sp_busy || fl_busy) && !sp_done),
    .sp_soon    (sp_soon),
    .sp_flush   (fl_busy),
    .sp_amo     (sp_amo),
    .sp_cbo     (sp_cbo),                        // (sp_flush goes first)
    .sp_we      (sp_we),
    .sp_addr    (sp_pa),
    .sp_wdata   (sp_wdata),
    .sp_be      (sp_be),
    .sp_amo_op  (sp_op),
    .sp_amo_d   (sp_dbl),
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
    .rd_kind (co_kind), .rd_ways (co_ways), .rd_excl (co_excl), .own_valid (co_own), .own_id (co_own_id[MW-1:0]), .wr_aw (co_aw), .pf_full (pf_full),
    .pb_valid (co_pb_valid), .pb_line (co_pb_line), .pb_take (co_pb_take), .pb_id (co_pb_id), .pb_ready (co_pb_ready),
    .an_valid (co_an_valid), .an_id (co_an_id), .an_kept (co_an_kept), .lost_valid (lost_v), .lost_line (lost_line)
  );

endmodule
