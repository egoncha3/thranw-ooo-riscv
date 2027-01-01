// rv64_fetch.sv - IF stage + parcel buffer + ID-side RVC aligner
//
// IF: each cycle looks up the aligned 8-byte block (or 16: below) holding `pc` (four 16-bit
// parcels) in the I$ and the predictor, and pushes the parcels from pc[2:1]
// on into a 16-entry parcel buffer:
//   * no prediction: the rest of the block; fetch continues at the next block
//   * predicted taken at parcel k (BTB): parcels up to the end of that
//     instruction (k, or k+1 if the BTB says it is 32-bit); fetch continues
//     at the target, whose first parcel is marked `tgt` (discontinuity).
//     A predicted 32-bit instruction in the last parcel straddles into the
//     next block: fetch first takes just parcel 0 of that block (`pend`),
//     then goes to the target.
// IF proceeds when the buffer has room for a whole block, not counting what ID
// takes in this cycle: that is known late, and with 16 entries it doesn't
// matter.
//
// All parcels pushed in one cycle (a fetch group) come from one 8-byte block
// and share its address, the predicted target and the predictor checkpoint.
// Those are kept once per group, in small tables with one write port
// (distributed RAM on FPGAs); a parcel holds only its group's number and its
// place in the block. A push finds at most PB - 4 parcels left, so at most
// PB - 3 groups are ever in use and PB entries can't run out.
//
// ID (combinational, from the buffer head): the aligner forms up to two
// instructions. A parcel with [1:0] != 2'b11 is a 16-bit instruction,
// expanded to its 32-bit form (rv64_rvc_expand); otherwise it and the next
// parcel form a 32-bit one, so a 32-bit instruction straddling two blocks is
// simply completed once its second half has arrived.
//   * an instruction is "predicted taken" if one of its parcels carries the
//     prediction; the instruction after it is the first of the target group
//     (so a taken branch and its target can issue together). A stray parcel
//     between it and the target group (a stale BTB length bit) is dropped.
//   * a 32-bit instruction whose second parcel is the first of a target group
//     cannot be completed (a stale BTB entry cut it in half): it is issued as
//     a "refetch" that makes EX redirect to its own pc and drop the entry
//   * so is an instruction that ends where the predictor saw the first half of a
//     straddling one (code was changed): the parcel fetched for the second half is
//     a stray that may arrive much later, or as a fault
// A redirect from EX empties the buffer and restarts fetch at the target.
//
// Wider (parameters): FB = 16 fetches 16-byte blocks, with 8 parcels per group and a buffer of 32.
// SLOTS = 3 forms a third instruction (C), by the same rules as B.
//
// Translation: with Sv39 on for fetch (below M, satp.MODE = Sv39), the I-TLB
// translates pc; the I$ is indexed by the untranslated pc[11:0] and tagged
// with the physical address. Otherwise physical = virtual.
//
// Fetch faults: when the fetch address can't be read, IF pushes one marked
// parcel instead of data and stops until the next redirect. The aligner
// turns it into an instruction for EX (mtval = that parcel's address, which
// for a 32-bit instruction can be its second half). Kinds:
//   1  access fault: the physical address isn't in cacheable RAM. Nothing is
//      read there: wrong paths lead anywhere, and reading a device can change
//      it. (The I$ prefetches only within the page of an allowed fetch)
//   2  page fault (non-canonical pc, or the I-TLB entry forbids the fetch)
//   3  I-TLB miss: EX runs the page-table walk, then either refetches from
//      the instruction's pc (I-TLB filled) or raises the walk's fault

module rv64_fetch
  import rv64_pkg::*;
#(
  parameter logic [63:0] RESET_PC = 64'h8000_0000,
  parameter int          BP_CKPTS = 16,              // predictor checkpoints
  parameter logic        FPU      = 1'b0,            // compressed FP loads / stores
  parameter int          IC_SETS  = 128,             // I$: x IC_WAYS x 32 bytes
  parameter int          IC_WAYS  = 4,
  parameter int          IC_MSHRS = 4,               // I$ refills in flight
  parameter int          IC_PF    = 2,               // I$ lines prefetched ahead
  parameter int          ITLB2    = 128,             // second-level I-TLB entries (0: none)
  parameter int          FB       = 8,               // bytes per fetch: 8 or 16
  parameter int          SLOTS    = 2,               // instructions offered: 2 or 3
  parameter logic        DEC      = 1'b0,            // decode, too (q_dec; rv64_ooo_core)
  localparam int         DVW      = 52,              // all outputs of rv64_decoder
  parameter int          CK_IW    = $clog2(BP_CKPTS), // (derived)
  parameter int          IMW      = $clog2(IC_MSHRS)
)(
  input  logic         clk,
  input  logic         rst_n,

  input  logic         redirect,
  input  logic [63:0]  redirect_pc,
  input  logic         block,          // FENCE.I in flight: don't fetch
  input  logic [1:0]   pop,            // instructions issued by ID this cycle

  // Translation (I-TLB filled by the walker in EX)
  input  logic         itrans,         // Sv39 applies to fetch
  input  logic [1:0]   priv,
  input  logic         itlb_flush,
  input  logic         itlb_flush_pg,          // only the page of itlb_flush_vpn
  input  logic [26:0]  itlb_flush_vpn,
  input  logic         itlb_fill,
  input  logic [26:0]  itlb_fill_vpn,
  input  logic [1:0]   itlb_fill_level,
  input  logic [19:0]  itlb_fill_ppn,
  input  logic [4:0]   itlb_fill_perm, // {d, u, x, w, r}

  // ID: the oldest instructions
  output logic         q_valid0,
  output logic [63:0]  q_pc0,
  output logic [31:0]  q_inst0,        // 32-bit (expanded) encoding
  output logic         q_c0,           // came from a 16-bit instruction
  output logic [15:0]  q_raw0,         // ... whose bits are these
  output logic         q_pt0,          // predicted taken
  output logic         q_pthi0,        // ... by a BTB entry at its 2nd parcel
  output logic [63:0]  q_ptgt0,        // predicted target
  output logic [CK_IW-1:0] q_ck0,      // predictor checkpoint of its fetch group
  output logic         q_after0,       // always 0: the predictor no longer needs to know what follows a not-taken branch
  output logic         q_refetch0,     // incomplete: redirect to q_pc0
  output logic [1:0]   q_fault0,       // fetch fault kind (0 = none)
  output logic [63:0]  q_ftval0,       // ... at this address
  output logic         q_valid1,
  output logic [63:0]  q_pc1,
  output logic [31:0]  q_inst1,
  output logic [15:0]  q_raw1,
  output logic [63:0]  q_ptgt1,
  output logic         q_c1,
  output logic         q_pt1,
  output logic         q_pthi1,
  output logic [CK_IW-1:0] q_ck1,
  output logic         q_after1,
  output logic         q_valid2,       // (never with SLOTS = 2)
  output logic [63:0]  q_pc2,
  output logic [31:0]  q_inst2,
  output logic [15:0]  q_raw2,
  output logic [63:0]  q_ptgt2,
  output logic         q_c2,
  output logic         q_pt2,
  output logic         q_pthi2,
  output logic [CK_IW-1:0] q_ck2,
  // (SLOTS = 3) The x registers that the second and the third one read, if an instruction before them is a copy
  // (addi rd, rs, 0 or add rd, x0, rs): the copy's source in place of its register
  output logic [4:0]   q_rs1_1, q_rs2_1, q_rs1_2, q_rs2_2,
  output logic [2:0][DVW-1:0] q_dec,   // (DEC) each one decoded

  // Predictor recovery (with redirect) and checkpoint release
  input  logic [CK_IW-1:0] rec_ck,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic         rec_after,      // (unused: see q_after0)
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic         rec_apply,
  input  logic         rel_valid,
  input  logic [CK_IW-1:0] rel_ck,

  // Predictor training / BTB kill (from EX)
  input  logic         upd_valid,
  input  logic [63:0]  upd_pc,
  input  logic         upd_c,
  input  logic         upd_branch,
  input  logic         upd_jal,
  input  logic         upd_jalr,
  input  logic         upd_taken,
  input  logic [63:0]  upd_target,
  input  logic [4:0]   upd_rd,
  input  logic [4:0]   upd_rs1,
  input  logic [CK_IW-1:0] upd_ck,
  input  logic         kill_valid,
  input  logic [63:0]  kill_pc,

  // I-cache control / BIU client
  input  logic         icache_invalidate,
  output logic         icache_inv_busy,
  output logic         icache_miss,
  output logic [IC_MSHRS-1:0]       bus_req,
  output logic [IC_MSHRS-1:0][31:0] bus_addr,
  input  logic [IC_MSHRS-1:0]       bus_sent,
  input  logic         bus_rvalid,
  input  logic [IMW-1:0] bus_rid,
  input  logic [1:0]   bus_rbeat,
  input  logic [63:0]  bus_rdata
);

  localparam int PB = 2 * FB;                     // parcel buffer entries
  localparam int BW = $clog2(PB);
  localparam int BO = $clog2(FB);                 // block offset bits of an address
  localparam int OW = BO - 1;                     // a parcel's number in its block
  localparam int NP = FB / 2;                     // parcels in a block
  localparam int HW = 7;                          // head parcels looked at: three instructions, one stray

  logic [63:0] pc;                                // halfword aligned
  (* keep = "true" *) logic [IC_WAYS*8-1:0] pc_d;  // pc[11:4] again for each way of the I$: its data RAMs are many
  logic        after_taken;                       // pc came from a prediction
  logic        pend;                              // fetch only parcel 0, then go to:
  logic [63:0] pend_tgt;
  logic        fault_hold;                        // fault parcel pushed: wait for redirect

  // ------------------------------------------------------- parcel buffer
  logic [PB-1:0][15:0]       pb_data;
  logic [PB-1:0][OW-1:0]     pb_off;               // place in the block
  logic [PB-1:0][BW-1:0]     pb_grp;               // fetch group
  logic [PB-1:0]             pb_c;                 // looks like a 16-bit instruction ([1:0] != 3)
  logic [PB-1:0]             pb_pt, pb_tgt, pb_sd;   // (sd: predicted to continue in the next block)
  logic [PB-1:0][1:0]        pb_flt;               // fault kind
  logic [BW-1:0]             head;
  logic [BW:0]               count;

  // Fetch groups. No reset (distributed RAM): an entry is only used once a
  // valid parcel points to it
  logic [63:BO]              g_blk [PB];          // block address
  logic [63:0]               g_tgt [PB];          // predicted target
  logic [CK_IW-1:0]          g_ck  [PB];          // predictor checkpoint
  logic [BW-1:0]             grp;                 // the next one

  initial
    for (int i = 0; i < PB; i++) begin
      g_blk[i] = '0;
      g_tgt[i] = '0;
      g_ck[i]  = '0;
    end

  // ------------------------------------------------------------- I-cache
  logic        ic_hit;
  logic [8*FB-1:0] ic_blk;
  logic [NP-1:0]   pc16;                          // its parcels that look like a 16-bit instruction
  logic        want;

  logic ck_full;
  // (`want` and `push` ignore a redirect in the same cycle, which comes very
  // late: it overrides everything they do, except in the I$)
  logic room;
  assign room = (count <= (BW+1)'(PB - NP));
  assign want = !block && !fault_hold && !ck_full && room;

  // Address translation
  logic        itlb_hit, it_r, it_w, it_x, it_u, it_d;
  logic [19:0] itlb_ppn;

  // The small TLB is filled by the walker or from the second level (`fl`)
  logic        t2_wait, t2_none, t2_hit, fl_v;
  logic [26:0] t2_vpn, fl_vpn;
  logic [1:0]  t2_level, fl_level;
  logic [19:0] t2_ppn, fl_ppn;
  logic [4:0]  t2_perm, fl_perm;
  assign fl_v     = itlb_fill || t2_hit;
  assign fl_vpn   = itlb_fill ? itlb_fill_vpn   : t2_vpn;
  assign fl_level = itlb_fill ? itlb_fill_level : t2_level;
  assign fl_ppn   = itlb_fill ? itlb_fill_ppn   : t2_ppn;
  assign fl_perm  = itlb_fill ? itlb_fill_perm  : t2_perm;

  localparam int TE = 8;                          // I-TLB entries
  logic [TE-1:0]    it_eh;
  logic [TE*20-1:0] it_epg;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [TE*5-1:0]  it_ep;                        // (w, d: not for fetch)
  logic it_nc;                                    // (the I$ caches such pages all the same: FENCE.I)
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_tlb #(.ENTRIES(TE)) u_itlb (
    .clk        (clk),
    .rst_n      (rst_n),
    .flush      (itlb_flush),
    .flush_pg   (itlb_flush_pg),
    .flush_vpn  (itlb_flush_vpn),
    .vpn        (pc[38:12]),
    .hit        (itlb_hit),
    .ppn        (itlb_ppn),
    .r (it_r), .w (it_w), .x (it_x), .u (it_u), .d (it_d), .nc (it_nc),
    .e_hit (it_eh), .e_pg (it_epg), .e_rwxud (it_ep),
    .fill       (fl_v),
    .fill_vpn   (fl_vpn),
    .fill_level (fl_level),
    .fill_ppn   (fl_ppn),
    .fill_r (fl_perm[0]), .fill_w (fl_perm[1]), .fill_x (fl_perm[2]),
    .fill_u (fl_perm[3]), .fill_d (fl_perm[4]), .fill_nc (1'b0)
  );

  logic        canonical, it_ok;
  logic [1:0]  f_fault;
  logic [31:0] f_paddr;
  logic        f_ram;                             // cacheable RAM, as for data (rv64_dmem)
  assign canonical = (pc[63:38] == {26{pc[38]}});
  // (package constants go through signals, not port expressions: Icarus)
  logic [1:0] acc_x;
  assign acc_x = ACC_X;
  rv64_pte_perm u_perm (.acc (acc_x), .priv (priv), .sum (1'b0), .mxr (1'b0),
                        .r (it_r), .w (it_w), .x (it_x), .u (it_u), .a (1'b1), .d (it_d),
                        .ok (it_ok));
  always_comb begin
    if (!itrans)        f_fault = (pc[63:32] != 32'b0 || !f_ram) ? 2'd1 : 2'd0;
    else if (!canonical) f_fault = 2'd2;
    else if (!itlb_hit) f_fault = 2'd3;
    else if (!it_ok)    f_fault = 2'd2;
    else if (!f_ram)    f_fault = 2'd1;
    else                f_fault = 2'd0;
  end
  assign f_paddr = itrans ? {itlb_ppn, pc[11:0]} : pc[31:0];
  assign f_ram   = f_paddr[31] && (f_paddr[31:28] != 4'hF);

  // The same once more for the hit in the I$: every entry of the I-TLB says ahead of the match whether fetch may
  // use it, and which page it is. The last candidate is for fetch without translation.
  logic [TE:0]      pg_sel;
  logic [TE*20+19:0] pg_cand;
  logic             f_go;                         // = (f_fault == 0)
  for (genvar g = 0; g < TE; g++) begin : g_pg
    logic [19:0] pn;
    logic        ok;
    assign pn = it_epg[20*g +: 20];
    rv64_pte_perm u_p (.acc (acc_x), .priv (priv), .sum (1'b0), .mxr (1'b0),
                       .r (it_ep[5*g]), .w (it_ep[5*g+1]), .x (it_ep[5*g+2]), .u (it_ep[5*g+3]), .a (1'b1), .d (it_ep[5*g+4]),
                       .ok (ok));
    assign pg_sel[g]          = itrans && canonical && it_eh[g] && ok && pn[19] && pn[19:16] != 4'hF;
    assign pg_cand[20*g +: 20] = pn;
  end
  assign pg_sel[TE]           = !itrans && pc[63:32] == 32'b0 && pc[31] && pc[31:28] != 4'hF;
  assign pg_cand[20*TE +: 20] = pc[31:12];
  assign f_go = (pg_sel != '0);

  if (ITLB2 != 0) begin : g_itlb2
    rv64_itlb2 #(.ENTRIES(ITLB2)) u_itlb2 (
      .clk (clk), .rst_n (rst_n), .flush (itlb_flush), .flush_pg (itlb_flush_pg), .flush_vpn (itlb_flush_vpn),
      .stop (redirect || fault_hold),
      .miss (want && f_fault == 2'd3), .vpn (pc[38:12]), .none (t2_none),
      .hit (t2_hit), .h_vpn (t2_vpn), .h_level (t2_level), .h_ppn (t2_ppn), .h_perm (t2_perm),
      .fill (itlb_fill), .fill_vpn (itlb_fill_vpn), .fill_level (itlb_fill_level),
      .fill_ppn (itlb_fill_ppn), .fill_perm (itlb_fill_perm)
    );
  end else begin : g_no_itlb2
    assign t2_none  = 1'b1;
    assign t2_hit   = 1'b0;
    assign t2_vpn   = 27'b0;
    assign t2_level = 2'd0;
    assign t2_ppn   = 20'b0;
    assign t2_perm  = 5'b0;
  end
  assign t2_wait = (f_fault == 2'd3) && !t2_none;  // no walk before the second level has been asked

  rv64_icache #(.SETS(IC_SETS), .WAYS(IC_WAYS), .MSHRS(IC_MSHRS), .PREFETCH(IC_PF), .FB(FB), .PAGES(TE+1)) u_icache (
    .clk        (clk),
    .rst_n      (rst_n),
    .vidx       (pc[11:0]),
    .didx       (pc_d),
    .paddr      (f_paddr),
    .pg_sel     (pg_sel),
    .pg_cand    (pg_cand),
    .fetch_req  (want && !redirect && f_go),
    .hit        (ic_hit),
    .blk        (ic_blk),
    .blk_c      (pc16),
    .invalidate (icache_invalidate),
    .inv_busy   (icache_inv_busy),
    .miss_event (icache_miss),
    .bus_req    (bus_req),
    .bus_addr   (bus_addr),
    .bus_sent   (bus_sent),
    .bus_rvalid (bus_rvalid),
    .bus_rid    (bus_rid),
    .bus_rbeat  (bus_rbeat),
    .bus_rdata  (bus_rdata)
  );

  logic [NP-1:0][15:0] p;                            // parcels of the block
  assign p = ic_blk;
  // ----------------------------------------------------------- predictor
  logic              bp_taken, bp_c, spec_valid;
  logic [OW-1:0]     bp_off;
  logic [63:0]       bp_target, spec_link;
  logic [CK_IW-1:0]  ck_id;

`ifdef BP_SMALL                                    // tests: tiny tables, where everything collides
  rv64_bpu #(.CKPTS(BP_CKPTS), .HB(FB / 8), .BTB_SETS(16), .STAMP_UNIT(3), .BIM_ENTRIES(16), .TAGE_ENTRIES(16), .ITT_ENTRIES(8),
             .RAS_DEPTH(4)) u_bpu (
`else
  rv64_bpu #(.CKPTS(BP_CKPTS), .HB(FB / 8)) u_bpu (
`endif
    .clk         (clk),
    .rst_n       (rst_n),
    .if_pc       (pc),
    .nx_valid    (nx_en[3:1]),
    .nx_pc       (nx_pc),
    .nx_group    (!pend),
    .alloc       (push),
    .spec_valid  (spec_valid),
    .spec_link   (spec_link),
    .ck_id       (ck_id),
    .ck_full     (ck_full),
    .rec_valid   (redirect),
    .rec_ck      (rec_ck),
    .rec_apply   (rec_apply),
    .rel_valid   (rel_valid),
    .rel_ck      (rel_ck),
    .pred_taken  (bp_taken),
    .pred_off    (bp_off),
    .pred_c      (bp_c),
    .pred_target (bp_target),
    .kill_valid  (kill_valid),
    .kill_pc     (kill_pc),
    .upd_valid   (upd_valid),
    .upd_pc      (upd_pc),
    .upd_c       (upd_c),
    .upd_branch  (upd_branch),
    .upd_jal     (upd_jal),
    .upd_jalr    (upd_jalr),
    .upd_taken   (upd_taken),
    .upd_target  (upd_target),
    .upd_rd      (upd_rd),
    .upd_rs1     (upd_rs1),
    .upd_ck      (upd_ck)
  );

  // ------------------------------------------------------- IF: push group
  logic [OW-1:0] s, last;
  logic       push, taken, straddle;
  assign s        = pc[OW:1];
  assign taken    = bp_taken && !pend;
  assign straddle = taken && !bp_c && bp_off == '1;   // 2nd half in the next block
  // last parcel pushed: end of the predicted instruction, or of the block
  assign last  = pend  ? '0 :
                 taken ? ((bp_c || straddle) ? bp_off : bp_off + 1'b1) : '1;
  logic       fpush, gpush;                       // push a fault parcel, or a group
  assign fpush = want && !f_go && !t2_wait;
  assign gpush = want && ic_hit;                  // (a hit needs a page that may be fetched from: never with fpush)
  assign push  = gpush || fpush;

  // The group follows the lookup, except the 2nd half of a straddling
  // instruction (`pend`): its prediction was made with the previous block
  assign spec_valid = gpush && !pend;
  assign spec_link  = {pc[63:BO], bp_off, 1'b0} + (bp_c ? 64'd2 : 64'd4);

  // Where the next group starts. The predictor reads its tables with this address
  (* keep = "true" *) logic [4:0] nx_en;         // there is one now. A gate for each group of registers: known late, wanted all over
  logic [63:0] nx_pc, pc_seq;
  assign pc_seq   = {pc[63:BO] + 1'b1, BO'(0)};
  for (genvar i = 0; i < 5; i++) begin : g_nxen
    assign nx_en[i] = redirect || gpush;
  end
  assign nx_pc    = redirect             ? redirect_pc :
                    pend                 ? pend_tgt :
                    (taken && !straddle) ? bp_target : pc_seq;

  // ------------------------------------------------------- ID: aligner
  // Up to seven head parcels are inspected (2 + 2 + 2 + one stray). Plain assigns
  // per element so Icarus tracks every change.
  /* verilator lint_off UNUSEDSIGNAL */          // not every field of every slot is used
  logic [HW-1:0][15:0]    hd;
  logic [HW-1:0][OW-1:0]  hoff;
  logic [HW-1:0][BW-1:0]  hgr;
  logic [HW-1:0]          hpt;
  logic [HW-1:0][1:0]     hfl;
  logic [HW-1:0]          hv, htg, hsd, hc;
  /* verilator lint_on UNUSEDSIGNAL */
  // The buffer is rows of 8 parcels. The eight from `head` on lie one in each column, in head's row or the next one.
  // So first each column chooses its row, once for all, and then each head parcel its column: a small multiplexer,
  // where one out of PB for each parcel would have ten times as many wires. Both choices come from registers of
  // their own (one for all would have hundreds of loads, and an adder behind it).
  localparam int RN = PB / 8;
  localparam int RW = BW - 3;
  (* keep = "true" *) logic [8*RW-1:0] hrow;      // the row, for each column
  (* keep = "true" *) logic [HW*3-1:0] hcol;      // the column of parcel head + i
  logic [7:0][15:0]       r_data;                 // the eight parcels, by column
  logic [7:0][3:0]        r_off;                  // (padded to 4 and 8 bits: an index into elements of 3 or 5 bits
  logic [7:0][7:0]        r_grp;                  // becomes a multiplier in Yosys)
  logic [7:0]             r_pt, r_tgt, r_sd, r_c;
  logic [7:0][1:0]        r_flt;
  for (genvar c = 0; c < 8; c++) begin : g_col
    logic [RW-1:0]        rs;
    logic [RN*16-1:0]    x_data;
    logic [RN*4-1:0]     x_off;
    logic [RN*8-1:0]     x_grp;
    logic [RN-1:0]        x_pt, x_tgt, x_sd, x_c;
    logic [RN*2-1:0]     x_flt;
    for (genvar r = 0; r < RN; r++) begin : g_row
      assign x_data[16*r +: 16] = pb_data[8*r+c];
      assign x_off[4*r +: 4] = 4'(pb_off[8*r+c]);
      assign x_grp[8*r +: 8] = 8'(pb_grp[8*r+c]);
      assign x_pt[r]   = pb_pt[8*r+c];
      assign x_tgt[r]  = pb_tgt[8*r+c];
      assign x_sd[r]   = pb_sd[8*r+c];
      assign x_c[r]    = pb_c[8*r+c];
      assign x_flt[2*r +: 2] = pb_flt[8*r+c];
    end
    assign rs        = hrow[RW*c +: RW];
    assign r_data[c] = x_data[16*rs +: 16];
    assign r_off[c]  = x_off[4*rs +: 4];
    assign r_grp[c]  = x_grp[8*rs +: 8];
    assign r_pt[c]   = x_pt[rs];
    assign r_tgt[c]  = x_tgt[rs];
    assign r_sd[c]   = x_sd[rs];
    assign r_c[c]    = x_c[rs];
    assign r_flt[c]  = x_flt[2*rs +: 2];
  end
  for (genvar i = 0; i < HW; i++) begin : g_head
    logic [2:0] cs;
    assign cs      = hcol[3*i +: 3];
    assign hd[i]   = r_data[cs];
    assign hoff[i] = OW'(r_off[cs]);
    assign hgr[i]  = BW'(r_grp[cs]);
    assign hv[i]   = ((BW+1)'(i) < count);
    assign hpt[i]  = r_pt[cs];
    assign htg[i]  = r_tgt[cs];
    assign hsd[i]  = r_sd[cs];
    assign hc[i]   = r_c[cs];
    assign hfl[i]  = r_flt[cs];
  end

  // The instruction that starts at each parcel, if one does. Expanded first and chosen then: at the same time
  // the length bits say where the second and third one start
  localparam int NS = (SLOTS == 3) ? 5 : 3;
  logic [NS-1:0][31:0] hi;
  for (genvar i = 0; i < NS; i++) begin : g_exp
    logic [31:0] x;
    rv64_rvc_expand #(.FPU(FPU)) u_exp (.c (hd[i]), .inst (x));
    assign hi[i] = hc[i] ? x : {hd[i+1], hd[i]};
  end

  // Decoded at each of these places, too, and both ways: as a 32-bit instruction at once, and as an expanded one.
  // (A decoder behind the expander alone is a small one: it has 16 inputs.) The lengths choose among the results
  logic [NS*DVW-1:0] dv;
  logic [DVW-1:0]    dv_nop;
  if (DEC) begin : g_dec
    logic [(2*NS+1)*32-1:0]  di;
    logic [(2*NS+1)*DVW-1:0] dq;
    for (genvar i = 0; i < NS; i++) begin : g_at
      logic [31:0] x;
      rv64_rvc_expand #(.FPU(FPU)) u_exp (.c (hd[i]), .inst (x));
      assign di[64*i +: 32]      = x;
      assign di[64*i+32 +: 32]   = {hd[i+1], hd[i]};
      assign dv[DVW*i +: DVW]    = hc[i] ? dq[2*DVW*i +: DVW] : dq[2*DVW*i+DVW +: DVW];
    end
    assign di[64*NS +: 32] = 32'h0000_0013;
    assign dv_nop          = dq[2*DVW*NS +: DVW];
    for (genvar k = 0; k < 2 * NS + 1; k++) begin : g_one
      logic [DVW-1:0] v;
      rv64_decoder #(.FPU(FPU)) u_dec (
        .inst (di[32*k +: 32]),
        .fp_arith (v[0]), .fp_op (v[5:1]), .fp_div (v[6]), .fp_sqrt (v[7]), .fp_dbl (v[8]), .fp_we (v[9]),
        .fp_use (v[12:10]), .fp_rm (v[13]), .alu_op (v[21:14]), .src_a (v[23:22]), .src_b (v[24]),
        .imm_fmt (v[27:25]), .reg_we (v[28]), .wb_sel (v[30:29]), .mem_re (v[31]), .mem_we (v[32]),
        .branch (v[33]), .jal (v[34]), .jalr (v[35]), .muldiv (v[36]), .word (v[37]), .csr (v[38]),
        .ecall (v[39]), .ebreak (v[40]), .mret (v[41]), .sret (v[42]), .wfi (v[43]), .sfence (v[44]),
        .fencei (v[45]), .amo (v[46]), .cbo (v[47]), .fence (v[48]), .uses_rs1 (v[49]), .uses_rs2 (v[50]),
        /* verilator lint_off PINCONNECTEMPTY */
        .pipe1_ok (), .illegal (v[51])
        /* verilator lint_on PINCONNECTEMPTY */
      );
      assign dq[DVW*k +: DVW] = v;
    end
  end else begin : g_no_dec
    assign dv     = '0;
    assign dv_nop = '0;
  end

  // Instruction A at parcel 0
  logic        a16, a_ok, a_pt, a_pthi, a_ref, a_sd;
  logic [2:0]  a_len, a_used;                     // parcels; used = len + stray
  assign a16    = hc[0];
  assign a_sd   = hv[0] && (a16 ? hsd[0] : hv[1] && !htg[1] && hsd[1]);
  assign a_ref  = (hv[0] && !a16 && hv[1] && htg[1]) || a_sd;
  assign a_ok   = hv[0] && (a16 || hv[1]);
  assign a_len  = a16 ? 3'd1 : 3'd2;
  assign a_pt   = !a_ref && (hpt[0] || (!a16 && hpt[1]));
  assign a_pthi = !a_ref && !a16 && !hpt[0] && hpt[1];

  // Fetch fault on A's first parcel, or on the second half of a 32-bit A
  // (a fault parcel holds zeros, so it always reads as one 16-bit parcel)
  logic       a_flt_lo, a_flt_hi;
  assign a_flt_lo = hv[0] && hfl[0] != 2'd0;
  assign a_flt_hi = hv[0] && !a16 && hv[1] && hfl[1] != 2'd0 && !a_ref;

  // Instruction B at parcel a_len
  logic [15:0] b_lo;
  logic        b_lo_v, b_hi_v, b_lo_tg, b_hi_tg, b_lo_pt, b_hi_pt;
  logic        b16, b_ok, bi_pt, b_pthi, b_sd;
  logic [2:0]  b_len;
  assign b_lo    = a16 ? hd[1]  : hd[2];
  assign b_lo_v  = a16 ? hv[1]  : hv[2];
  assign b_hi_v  = a16 ? hv[2]  : hv[3];
  assign b_lo_tg = a16 ? htg[1] : htg[2];
  assign b_hi_tg = a16 ? htg[2] : htg[3];
  assign b_sd    = b16 ? (a16 ? hsd[1] : hsd[2]) : (a16 ? hsd[2] : hsd[3]);   // (waits, to be A)
  assign b_lo_pt = a16 ? hpt[1] : hpt[2];
  assign b_hi_pt = a16 ? hpt[2] : hpt[3];
  assign b16     = a16 ? hc[1] : hc[2];
  // after a predicted-taken A, only if B is the target group's first
  logic b_lo_fl, b_hi_fl;
  assign b_lo_fl = (a16 ? hfl[1] : hfl[2]) != 2'd0;
  assign b_hi_fl = (a16 ? hfl[2] : hfl[3]) != 2'd0;
  assign b_ok    = a_ok && !a_ref && !a_flt_lo && !a_flt_hi && b_lo_v && !b_lo_fl &&
                   (!a_pt || b_lo_tg) && !b_sd && (b16 || (b_hi_v && !b_hi_tg && !b_hi_fl));
  assign b_len   = b16 ? 3'd1 : 3'd2;
  assign bi_pt   = b_lo_pt || (!b16 && b_hi_pt);
  assign b_pthi  = !b16 && !b_lo_pt && b_hi_pt;

  // A stray parcel after a predicted-taken instruction (not a target group)
  // is dropped together with it
  logic       a_stray, b_stray;
  logic [2:0] b_end;
  assign a_stray = a_pt && hv[a_len] && !htg[a_len];
  assign b_end   = a_len + b_len;
  assign b_stray = bi_pt && hv[b_end] && !htg[b_end];
  assign a_used  = a_len + {2'b0, a_stray};

  // Group table reads: the group of each instruction's first parcel, of the
  // parcel that carries its prediction, and of a faulting parcel
  logic [BW-1:0] ga, gb, gat, gbt, gf;
  assign ga  = hgr[0];
  assign gb  = a16 ? hgr[1] : hgr[2];
  assign gat = hpt[0] ? hgr[0] : hgr[1];
  assign gbt = a16 ? (b_lo_pt ? hgr[1] : hgr[2]) : (b_lo_pt ? hgr[2] : hgr[3]);
  assign gf  = a_flt_lo ? hgr[0] : hgr[1];

  assign q_valid0   = a_ok;
  assign q_pc0      = {g_blk[ga], hoff[0], 1'b0};
  assign q_inst0    = (a_ref || a_flt_lo || a_flt_hi) ? 32'h0000_0013 : hi[0];
  assign q_dec[0]   = (a_ref || a_flt_lo || a_flt_hi) ? dv_nop : dv[0 +: DVW];
  assign q_dec[1]   = a16 ? dv[DVW +: DVW] : dv[2*DVW +: DVW];
  assign q_c0       = a16;
  assign q_raw0     = hd[0];
  assign q_pt0      = a_pt;
  assign q_pthi0    = a_pthi;
  assign q_ptgt0    = g_tgt[gat];
  assign q_ck0      = g_ck[ga];
  assign q_after0   = 1'b0;
  assign q_refetch0 = a_ref;
  assign q_fault0   = a_flt_lo ? hfl[0] : a_flt_hi ? hfl[1] : 2'd0;
  assign q_ftval0   = {g_blk[gf], (a_flt_lo ? hoff[0] : hoff[1]), 1'b0};
  assign q_valid1   = b_ok;
  assign q_pc1      = {g_blk[gb], (a16 ? hoff[1] : hoff[2]), 1'b0};
  assign q_inst1    = a16 ? hi[1] : hi[2];
  assign q_c1       = b16;
  assign q_pt1      = bi_pt;
  assign q_pthi1    = b_pthi;
  assign q_raw1     = b_lo;
  assign q_ptgt1    = g_tgt[gbt];
  assign q_ck1      = g_ck[gb];
  assign q_after1   = 1'b0;

  // Instruction C at parcel b_end (2, 3 or 4), as B
  logic [3:0] c_used;                             // parcels up to its end, and a stray
  if (SLOTS == 3) begin : g_c
    logic        e2, e3, c16, c_ok, c_pt, c_stray;
    logic [15:0] c_lo;
    logic        lo_v, hi_v, lo_tg, hi_tg, lo_pt, hi_pt, lo_fl, hi_fl, c_sd;
    logic [2:0]  c_end;
    logic [OW-1:0] c_off;
    logic [BW-1:0] gc, gc1, gct;
    assign e2 = a16 && b16;
    assign e3 = a16 != b16;
    assign c_lo  = e2 ? hd[2]  : e3 ? hd[3]  : hd[4];
    assign lo_v  = e2 ? hv[2]  : e3 ? hv[3]  : hv[4];
    assign hi_v  = e2 ? hv[3]  : e3 ? hv[4]  : hv[5];
    assign lo_tg = e2 ? htg[2] : e3 ? htg[3] : htg[4];
    assign hi_tg = e2 ? htg[3] : e3 ? htg[4] : htg[5];
    assign lo_pt = e2 ? hpt[2] : e3 ? hpt[3] : hpt[4];
    assign hi_pt = e2 ? hpt[3] : e3 ? hpt[4] : hpt[5];
    assign lo_fl = (e2 ? hfl[2] : e3 ? hfl[3] : hfl[4]) != 2'd0;
    assign hi_fl = (e2 ? hfl[3] : e3 ? hfl[4] : hfl[5]) != 2'd0;
    assign c_sd  = c16 ? (e2 ? hsd[2] : e3 ? hsd[3] : hsd[4]) : (e2 ? hsd[3] : e3 ? hsd[4] : hsd[5]);
    assign c_off = e2 ? hoff[2] : e3 ? hoff[3] : hoff[4];
    assign gc    = e2 ? hgr[2]  : e3 ? hgr[3]  : hgr[4];
    assign gc1   = e2 ? hgr[3]  : e3 ? hgr[4]  : hgr[5];
    assign gct   = lo_pt ? gc : gc1;
    assign c16     = e2 ? hc[2] : e3 ? hc[3] : hc[4];
    assign c_ok    = b_ok && lo_v && !lo_fl && (!bi_pt || lo_tg) && !c_sd && (c16 || (hi_v && !hi_tg && !hi_fl));
    assign c_pt    = lo_pt || (!c16 && hi_pt);
    assign c_end   = b_end + (c16 ? 3'd1 : 3'd2);
    assign c_stray = c_pt && hv[c_end] && !htg[c_end];
    assign c_used  = {1'b0, c_end} + {3'b0, c_stray};
    assign q_valid2 = c_ok;
    assign q_pc2    = {g_blk[gc], c_off, 1'b0};
    assign q_dec[2] = e2 ? dv[2*DVW +: DVW] : e3 ? dv[3*DVW +: DVW] : dv[4*DVW +: DVW];
    assign q_inst2  = e2 ? hi[2] : e3 ? hi[3] : hi[4];
    assign q_c2     = c16;
    assign q_raw2   = c_lo;
    assign q_pt2    = c_pt;
    assign q_pthi2  = !c16 && !lo_pt && hi_pt;
    assign q_ptgt2  = g_tgt[gct];
    assign q_ck2    = g_ck[gc];

  end else begin : g_no_c
    assign c_used = 4'd0;
    assign q_dec[2] = '0;
    assign {q_valid2, q_pc2, q_inst2, q_c2, q_raw2, q_pt2, q_pthi2, q_ptgt2, q_ck2} = '0;
  end

  // Copies. Everything is ready for each parcel where an instruction may start, and for each pair of them, before
  // the lengths have chosen. Nothing between a copy and its reader writes either register, so this stays right if
  // they don't dispatch together. The second one counts as writing what its rd field says, whatever it is
  /* verilator lint_off UNUSEDSIGNAL */          // (with two slots)
  logic [2:0]       k_cp;                       // a copy starts here (rd is in the same place in both lengths)
  logic [2:0][4:0]  k_rs;                       // ... of this register
  for (genvar i = 0; i < 3; i++) begin : g_cp
    logic [31:0] w;
    logic [15:0] h;
    assign h       = hd[i];
    assign w       = {hd[i+1], hd[i]};
    assign k_cp[i] = h[11:7] != 5'd0 &&
                     (hc[i] ? (h[1:0] == 2'd1 && !h[15] && !h[13] && {h[12], h[6:2]} == 6'd0) ||     // c.addi, c.li
                              (h[1:0] == 2'd2 && h[15:12] == 4'b1000 && h[6:2] != 5'd0)              // c.mv
                            : w[14:12] == 3'd0 && ((w[6:0] == 7'h13 && w[31:20] == 12'd0) ||
                                                   (w[6:0] == 7'h33 && w[31:25] == 7'd0 && w[19:15] == 5'd0)));
    assign k_rs[i] = hc[i] ? (h[1] ? h[6:2] : h[14] ? 5'd0 : h[11:7]) : w[5] ? w[24:20] : w[19:15];
  end
  // The third one at parcel z, the second one at parcel y
  logic [2:1]       keep0;                      // the one at y writes neither the first one's register nor what that copies
  for (genvar y = 1; y < 3; y++) begin : g_k0
    assign keep0[y] = hi[y][11:7] != hd[0][11:7] && hi[y][11:7] != k_rs[0];
  end
  logic [NS-1:1][9:0] from0;                     // {rs1, rs2} of the one at z, without the first one's copy
  for (genvar z = 1; z < NS; z++) begin : g_z
    logic [1:0] is0;
    assign is0      = {k_cp[0] && hd[0][11:7] == hi[z][19:15], k_cp[0] && hd[0][11:7] == hi[z][24:20]};
    assign from0[z] = {is0[1] ? k_rs[0] : hi[z][19:15], is0[0] ? k_rs[0] : hi[z][24:20]};
  end
  assign {q_rs1_1, q_rs2_1} = a16 ? from0[1] : from0[2];
  logic [3:0][9:0]  both;                       // y = 1, 1, 2, 2; z = 2, 3, 3, 4
  if (SLOTS == 3) begin : g_both
    for (genvar q = 0; q < 4; q++) begin : g_yz
      localparam int Y = 1 + q / 2;
      localparam int Z = Y + 1 + q % 2;
      assign both[q][9:5] = (k_cp[Y] && hd[Y][11:7] == hi[Z][19:15]) ? k_rs[Y] : keep0[Y] ? from0[Z][9:5] : hi[Z][19:15];
      assign both[q][4:0] = (k_cp[Y] && hd[Y][11:7] == hi[Z][24:20]) ? k_rs[Y] : keep0[Y] ? from0[Z][4:0] : hi[Z][24:20];
    end
    assign {q_rs1_2, q_rs2_2} = a16 ? (b16 ? both[0] : both[1]) : (b16 ? both[2] : both[3]);
  end else begin : g_no_both
    assign both = '0;
    assign {q_rs1_2, q_rs2_2} = '0;
  end
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------------------------------------------------- registers
  logic [BW-1:0] tail;
  assign tail = head + count[BW-1:0];

  // Where the head is next, and how many parcels stay, for each number of instructions that ID may take (`pop`: late).
  // `c_push` is the count with a group of them pushed, without `last`: the prediction (late, too) goes through one addition
  localparam int XW = BW + 8 * RW + HW * 3 + 2 * (BW + 1);
  logic [BW-1:0]      head_nx;
  logic [8*RW-1:0]    hrow_nx;
  logic [HW*3-1:0]    hcol_nx;
  logic [BW:0]        c_pop, c_push;
  logic [3:0][XW-1:0] x_nx;
  // ... from the head (registers) alone, for each number of parcels. (Three instructions of two and a stray one: 7)
  logic [8*(BW+8*RW)-1:0] u_nx;
  for (genvar u = 0; u < 8; u++) begin : g_by
    logic [BW-1:0]   hn;
    logic [8*RW-1:0] rn;
    assign hn = head + BW'(u);
    for (genvar c = 0; c < 8; c++) begin : g_row
      assign rn[RW*c +: RW] = hn[BW-1:3] + RW'({1'b0, hn[2:0]} > 4'(c));
    end
    assign u_nx[(BW+8*RW)*u +: BW+8*RW] = {hn, rn};
  end
  for (genvar k = 0; k < 4; k++) begin : g_used
    logic [3:0]       used;                       // parcels of the first k instructions
    logic [HW*3-1:0]  cn;
    logic [BW+8*RW-1:0] un;
    always_comb begin                             // (an index times 21 would be a multiplication)
      un = '0;
      for (int u = 0; u < 8; u++) if (used[2:0] == 3'(u)) un = un | u_nx[(BW+8*RW)*u +: BW+8*RW];
    end
    logic [BW:0]      left;
    assign used = (k == 0) ? 4'd0 :
                  (k == 1) ? {1'b0, a_used} :
                  (k == 2 || SLOTS == 2) ? {1'b0, b_end} + {3'b0, b_stray} : c_used;
    assign left = count - (BW+1)'(used);
    for (genvar i = 0; i < HW; i++) begin : g_at
      assign cn[3*i +: 3] = hcol[3*i +: 3] + used[2:0];
    end
    assign x_nx[k] = {un, cn, left, left + 1'b1 - (BW+1)'(s)};
  end
  assign {head_nx, hrow_nx, hcol_nx, c_pop, c_push} =
    (pop == 2'd0) ? x_nx[0] : (pop == 2'd1) ? x_nx[1] : (pop == 2'd2) ? x_nx[2] : x_nx[3];
  logic [HW*3-1:0] hcol_0;                        // with an empty buffer
  for (genvar i = 0; i < HW; i++) begin : g_hcol0
    assign hcol_0[3*i +: 3] = 3'(i);
  end

  // A group goes to the slots from the tail on. Which parcel each one would get depends on its column only
  logic [PB-1:0][BW-1:0] w_k;                     // distance from the tail
  for (genvar i = 0; i < PB; i++) begin : g_slot
    assign w_k[i]    = BW'(i) - tail;
  end
  logic [NP-1:0][OW-1:0] w_o;                     // place in the block
  logic [NP-1:0][15:0]   w_p;                     // the parcel there
  logic [NP-1:0]         w_c, w_at;               // ... looks like a 16-bit instruction; is where the prediction is
  for (genvar j = 0; j < NP; j++) begin : g_rot
    assign w_o[j]    = s + OW'(j) - tail[OW-1:0];
    assign w_p[j]    = p[w_o[j]];                 // (zeros with a fault: nothing hits then)
    assign w_c[j]    = pc16[w_o[j]];
    assign w_at[j]   = (w_o[j] == bp_off);
  end

  always_ff @(posedge clk)
    begin                                         // (unused until `grp` moves on)
      g_blk[grp] <= pc[63:BO];
      g_tgt[grp] <= bp_target;
      g_ck[grp]  <= ck_id;
    end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        pc <= RESET_PC;
    else if (nx_en[0]) pc <= nx_pc;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        pc_d <= {IC_WAYS{RESET_PC[11:4]}};
    else if (nx_en[4]) pc_d <= {IC_WAYS{nx_pc[11:4]}};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      after_taken <= 1'b0;
      pend        <= 1'b0;
      pend_tgt    <= 64'b0;
      fault_hold  <= 1'b0;
      head        <= '0;
      hrow        <= '0;
      hcol        <= hcol_0;
      count       <= '0;
      pb_data      <= '0;
      pb_c         <= '0;
      grp         <= '0;
      pb_off       <= '0;
      pb_grp       <= '0;
      pb_pt        <= '0;
      pb_tgt       <= '0;
      pb_sd        <= '0;
      pb_flt       <= '0;
    end else if (redirect) begin
      after_taken <= 1'b0;
      pend        <= 1'b0;
      fault_hold  <= 1'b0;
      head        <= '0;
      hrow        <= '0;
      hcol        <= hcol_0;
      count       <= '0;
    end else begin
      head  <= head_nx;
      hrow  <= hrow_nx;
      hcol  <= hcol_nx;
      count <= gpush ? c_push + (BW+1)'(last) : c_pop + (BW+1)'(fpush);
      if (push) grp <= grp + 1'b1;
      // Slots past the ones pushed are free and may take anything, so whether
      // this cycle pushes at all (known late) only decides `count`.
      for (int i = 0; i < PB; i++) begin
        if (room && w_k[i] < BW'(NP)) begin   // (in the slots of one group from the tail on)
          pb_data[i]  <= w_p[i%NP];
          pb_c[i]     <= w_c[i%NP];
          pb_off[i]   <= w_o[i%NP];
          pb_grp[i]   <= grp;
          pb_pt[i]    <= f_go && taken && w_at[i%NP];
          pb_sd[i]    <= f_go && straddle && w_at[i%NP];
          pb_tgt[i]   <= (w_k[i] == '0) && after_taken;
          pb_flt[i]   <= f_fault;
        end
      end
      if (fpush) begin
        fault_hold    <= 1'b1;
      end else if (gpush) begin
        after_taken <= pend || (taken && !straddle);
        pend        <= straddle;
        if (straddle) pend_tgt <= bp_target;
      end
    end
  end

endmodule
