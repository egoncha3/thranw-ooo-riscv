import re
p='rtl/rv64_bpu.sv'; t=open(p).read()
def e(old,new,n=1):
    global t
    assert t.count(old)==n,(t.count(old),old[:80]); t=t.replace(old,new)
a=t.index("// IF fetches aligned 8-byte blocks"); b=t.index("// Speculative state and checkpoints.")
t=t[:a]+"""// IF fetches aligned 8-byte blocks (four 16-bit parcels). The predictor is
// looked up once per fetch, by block address only (no instruction bits):
//   * BTB   : 2-way set associative, {tag, parcel offset, compressed bit,
//             target, kind} per entry. Two branches of one block (common with
//             compressed code) can both be known: they sit in the two ways.
//   * direction, for each way: a bimodal counter (block address), a gshare
//             counter (block address ^ global history), and a chooser
//             (block address) that says which of them to believe
//   * ITT   : targets of indirect jumps and calls, by block address ^ history,
//             tagged. A miss falls back to the BTB's (last) target.
//   * RAS   : RAS_DEPTH-entry return-address stack: pushed / popped in IF
//             when a predicted call / return is fetched
// Prediction: the first entry of the block, at or after the fetch offset, that
// is a jump or a branch predicted taken -> taken at parcel `pred_off`.
//
"""+t[b:]
e("""// exist as speculative state, advanced as groups are fetched. The history
// gets one bit per conditional branch the BTB knows about (its predicted
// direction). Every fetch group takes a checkpoint of the state before it:
""","""// exist as speculative state, advanced as groups are fetched. The history
// gets one bit per fetch group with a conditional branch that the BTB knows (1:
// it ends with a taken one), and PATH_BITS target bits per indirect jump, so
// that an interpreter's next jump depends on its last ones.
// Every fetch group takes a checkpoint of the state before it:
""")
e("""//     from. The state goes back to just before that instruction; with
//     rec_apply (a mispredicted control-flow instruction) its real outcome
//     (the upd_* ports) is applied on top.""","""//     from. The state goes back to just before that instruction; with
//     rec_apply (a mispredicted control-flow instruction) its real outcome
//     (the upd_* ports) is applied to the group's.""")
e("""  parameter int BTB_ENTRIES = 64,
  parameter int BHT_ENTRIES = 256,
  parameter int GHR_BITS    = 8,
""","""  parameter int BTB_SETS    = 128,          // x 2 ways
  parameter int DIR_ENTRIES = 1024,         // per table and way
  parameter int GHR_BITS    = 12,           // >= log2(DIR_ENTRIES), 2 x log2(ITT_ENTRIES)
  parameter int ITT_ENTRIES = 64,
  parameter int PATH_BITS   = 3,            // history bits per indirect jump
""")
e("""  localparam int BTB_IW  = $clog2(BTB_ENTRIES);
  localparam int BHT_IW  = $clog2(BHT_ENTRIES);
""","""  localparam int BTB_IW  = $clog2(BTB_SETS);
  localparam int DIR_IW  = $clog2(DIR_ENTRIES);
  localparam int ITT_IW  = $clog2(ITT_ENTRIES);
  localparam int ITT_TW  = 8;
""")
a=t.index("  logic              btb_valid  [BTB_ENTRIES];"); b=t.index("  logic [GHR_BITS-1:0] ghr;")
t=t[:a]+"""  // (BTB and direction tables: in g_way below)
  logic [BTB_SETS-1:0] btb_valid [2];
  logic [BTB_SETS-1:0] btb_mru;                  // way trained last: keep it
  logic                itt_valid  [ITT_ENTRIES];
  logic [ITT_TW-1:0]   itt_tag    [ITT_ENTRIES];
  logic [37:0]         itt_target [ITT_ENTRIES];
"""+t[b:]
a=t.index("  // ------------------------------------------------------------- lookup"); b=t.index("  // ------------------------------------------- speculative history and RAS")
t=t[:a]+"""  // ----------------------------------------------- what training writes
  logic is_link_rd, is_link_rs1, is_call, is_ret, is_ind;
  assign is_link_rd  = (upd_rd  == 5'd1) || (upd_rd  == 5'd5);
  assign is_link_rs1 = (upd_rs1 == 5'd1) || (upd_rs1 == 5'd5);
  assign is_call     = (upd_jal || upd_jalr) && is_link_rd;
  assign is_ret      = upd_jalr && !is_link_rd && is_link_rs1;
  assign is_ind      = upd_jalr && !is_ret;

  logic [1:0]          u_kind;
  logic [BTB_IW-1:0]   u_idx;
  logic [GHR_BITS-1:0] u_ghr;                      // history its group was fetched with
  logic [DIR_IW-1:0]   u_bx, u_gx;
  logic [1:0]          u_match;                    // the way that knows it
  logic                u_way, u_write, u_dir;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]         upd_link;                   // [0] always 0
  /* verilator lint_on UNUSEDSIGNAL */
  assign u_kind   = upd_branch ? K_BRANCH : is_ret ? K_RET : is_call ? K_CALL : K_JUMP;
  assign u_idx    = upd_pc[BTB_IW+2:3];
  assign u_ghr    = ck_ghr[upd_ck];
  assign u_bx     = upd_pc[DIR_IW+2:3];
  assign u_gx     = u_bx ^ u_ghr[DIR_IW-1:0];
  // A new entry takes an empty way, else the one not used last
  assign u_way    = u_match[1] || (!u_match[0] && btb_valid[0][u_idx] &&
                                   (!btb_valid[1][u_idx] || !btb_mru[u_idx]));
  assign u_write  = upd_valid && upd_taken;
  // A branch that was never taken has no entry, and trains nothing
  assign u_dir    = upd_valid && upd_branch && (upd_taken || u_match != 2'b00);
  assign upd_link = upd_pc + (upd_c ? 64'd2 : 64'd4);

  // ------------------------------------------------ lookup, for each way
  logic [BTB_IW-1:0] bi;
  logic [DIR_IW-1:0] p_bx, p_gx;
  assign bi   = if_pc[BTB_IW+2:3];
  assign p_bx = if_pc[DIR_IW+2:3];
  assign p_gx = p_bx ^ ghr[DIR_IW-1:0];

  logic [1:0]       w_t, w_n;                      // predicts taken / a branch not taken
  logic [1:0][1:0]  w_off, w_k;
  logic [1:0]       w_c, w_ind;
  logic [1:0][37:0] w_tgt;

  // Tables have no reset so FPGA tools map them to distributed RAM; they
  // start weakly-not-taken / empty at configuration and simulation start.
  // Only the valid bits, history and RAS pointers are reset.
  // Continuous assignments (not always_comb) so Icarus re-evaluates them
  // when array elements change.
  for (genvar w = 0; w < 2; w++) begin : g_way
    logic [TAG_W-1:0] btb_tag    [BTB_SETS];
    logic [1:0]       btb_off    [BTB_SETS];
    logic             btb_c      [BTB_SETS];
    logic [37:0]      btb_target [BTB_SETS];       // target[38:1]
    logic [1:0]       btb_kind   [BTB_SETS];
    logic             btb_ind    [BTB_SETS];       // jalr, not a return
    logic [1:0]       bim        [DIR_ENTRIES];
    logic [1:0]       gsh        [DIR_ENTRIES];
    logic [1:0]       cho        [DIR_ENTRIES];    // >= 2: believe gshare
    initial begin
      for (int i = 0; i < BTB_SETS; i++) begin
        btb_tag[i]    = '0;
        btb_off[i]    = '0;
        btb_c[i]      = 1'b0;
        btb_target[i] = '0;
        btb_kind[i]   = '0;
        btb_ind[i]    = 1'b0;
      end
      for (int i = 0; i < DIR_ENTRIES; i++) begin
        bim[i] = 2'b01;
        gsh[i] = 2'b01;
        cho[i] = 2'b01;
      end
    end

    // Prediction
    logic [TAG_W-1:0] tg;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [1:0]       pb, pg, pc;                  // only the MSBs predict
    /* verilator lint_on UNUSEDSIGNAL */
    logic             h, dir;
    assign tg       = btb_tag[bi];
    assign w_off[w] = btb_off[bi];
    assign w_c[w]   = btb_c[bi];
    assign w_tgt[w] = btb_target[bi];
    assign w_k[w]   = btb_kind[bi];
    assign w_ind[w] = btb_ind[bi];
    assign pb       = bim[p_bx];
    assign pg       = gsh[p_gx];
    assign pc       = cho[p_bx];
    assign dir      = pc[1] ? pg[1] : pb[1];
    assign h        = ENABLE && btb_valid[w][bi] && (tg == if_pc[BTB_IW+3 +: TAG_W]) &&
                      (w_off[w] >= if_pc[2:1]);
    assign w_t[w]   = h && ((w_k[w] != K_BRANCH) || dir);
    assign w_n[w]   = h && (w_k[w] == K_BRANCH) && !dir;

    // Training
    logic [TAG_W-1:0] u_tg;
    logic [1:0]       u_of, ub, ug, uc;
    assign u_tg       = btb_tag[u_idx];
    assign u_of       = btb_off[u_idx];
    assign u_match[w] = btb_valid[w][u_idx] && (u_tg == upd_pc[BTB_IW+3 +: TAG_W]) &&
                        (u_of == upd_pc[2:1]);
    assign ub         = bim[u_bx];
    assign ug         = gsh[u_gx];
    assign uc         = cho[u_bx];
    always_ff @(posedge clk) begin
      if (u_write && u_way == 1'(w)) begin
        btb_tag[u_idx]    <= upd_pc[BTB_IW+3 +: TAG_W];
        btb_off[u_idx]    <= upd_pc[2:1];
        btb_c[u_idx]      <= upd_c;
        btb_target[u_idx] <= upd_target[38:1];
        btb_kind[u_idx]   <= u_kind;
        btb_ind[u_idx]    <= is_ind;
      end
      if (u_dir && u_way == 1'(w)) begin
        bim[u_bx] <= upd_taken ? ((ub == 2'b11) ? ub : ub + 2'b01) : ((ub == 2'b00) ? ub : ub - 2'b01);
        gsh[u_gx] <= upd_taken ? ((ug == 2'b11) ? ug : ug + 2'b01) : ((ug == 2'b00) ? ug : ug - 2'b01);
        if (ub[1] != ug[1])                        // one was right: trust it more
          cho[u_bx] <= (ug[1] == upd_taken) ? ((uc == 2'b11) ? uc : uc + 2'b01)
                                            : ((uc == 2'b00) ? uc : uc - 2'b01);
      end
    end
  end

  // ---------------------------------------------- the block's prediction
  // The first taken one, else the first branch not taken
  logic       lt, sel, nt_before;
  logic [1:0] k;
  assign lt         = w_off[1] < w_off[0];
  assign pred_taken = w_t[0] || w_t[1];
  assign pred_nt    = !pred_taken && (w_n[0] || w_n[1]);
  assign sel        = pred_taken ? (w_t[1] && (!w_t[0] || lt)) : (w_n[1] && (!w_n[0] || lt));
  assign nt_before  = sel ? (w_n[0] && !lt) : (w_n[1] && lt);     // a branch not taken before it
  assign pred_off   = sel ? w_off[1] : w_off[0];
  assign pred_c     = sel ? w_c[1]   : w_c[0];
  assign k          = sel ? w_k[1]   : w_k[0];

  // Indirect jumps: the target that followed this history before
  logic [ITT_IW-1:0] p_ix, u_ix;
  logic [ITT_TW-1:0] p_itag, itg;
  logic [37:0]       itt_t;
  logic              itt_v, itt_hit, ind;
  assign p_ix    = if_pc[ITT_IW+2:3]  ^ ghr[ITT_IW-1:0]   ^ ghr[2*ITT_IW-1:ITT_IW];
  assign p_itag  = if_pc[ITT_TW+2:3]  ^ ghr[ITT_TW+1:2];
  assign u_ix    = upd_pc[ITT_IW+2:3] ^ u_ghr[ITT_IW-1:0] ^ u_ghr[2*ITT_IW-1:ITT_IW];
  assign itt_v   = itt_valid[p_ix];
  assign itg     = itt_tag[p_ix];
  assign itt_t   = itt_target[p_ix];
  assign itt_hit = itt_v && (itg == p_itag);
  assign ind     = sel ? w_ind[1] : w_ind[0];

  initial for (int i = 0; i < ITT_ENTRIES; i++) begin
    itt_valid[i]  = 1'b0;                          // (no reset: a stale target does no harm)
    itt_tag[i]    = '0;
    itt_target[i] = '0;
  end
  always_ff @(posedge clk) begin
    if (upd_valid && is_ind) begin
      itt_valid[u_ix]  <= 1'b1;
      itt_tag[u_ix]    <= upd_pc[ITT_TW+2:3] ^ u_ghr[ITT_TW+1:2];
      itt_target[u_ix] <= upd_target[38:1];
    end
  end

  logic ras_ok;                                    // the RAS has an entry
  assign ras_ok      = (cnt != '0);
  logic [37:0] tsel;
  // (loops over the entries here and below: an index into 38-bit elements would
  // become a multiplication)
  logic [37:0] tos;
  always_comb begin
    tos = 38'b0;
    for (int i = 0; i < RAS_DEPTH; i++) tos = tos | (ras[i] & {38{top == RAS_PW'(i)}});
  end
  assign tsel        = (k == K_RET && ras_ok) ? tos :
                       (ind && itt_hit)       ? itt_t :
                       sel                    ? w_tgt[1] : w_tgt[0];
  assign pred_target = {{25{tsel[37]}}, tsel, 1'b0};

"""+t[b:]
e("spec_valid && hit && (k == K_CALL)","spec_valid && pred_taken && (k == K_CALL)")
e("spec_valid && hit && (k == K_RET) &&","spec_valid && pred_taken && (k == K_RET) &&")
e("  logic [GHR_BITS-1:0] r_ck_ghr, r_ghr;","  logic [GHR_BITS-1:0] r_ck_ghr, r_ghr, s_ghr;")
e("  assign r_ghr    = rec_after ? {r_ck_ghr[GHR_BITS-2:0], 1'b0} : r_ck_ghr;\n","""  // (one bit per group: a mispredicted branch's outcome replaces the "after" one)
  assign r_ghr    = (rec_apply && upd_branch) ? {r_ck_ghr[GHR_BITS-2:0], upd_taken} :
                    (rec_apply && is_ind)     ? {r_ck_ghr[GHR_BITS-PATH_BITS-1:0], upd_target[PATH_BITS+1:2]} :
                    rec_after                 ? {r_ck_ghr[GHR_BITS-2:0], 1'b0} : r_ck_ghr;
  assign s_ghr    = (pred_taken && k == K_BRANCH) ? {ghr[GHR_BITS-2:0], 1'b1} :
                    (pred_taken && ind)           ? {ghr[GHR_BITS-PATH_BITS-1:0], pred_target[PATH_BITS+1:2]} :
                    (pred_nt || nt_before)        ? {ghr[GHR_BITS-2:0], 1'b0} : ghr;
""")
e("      ghr        <= (rec_apply && upd_branch) ? {r_ghr[GHR_BITS-2:0], upd_taken} : r_ghr;\n","      ghr        <= r_ghr;\n")
e("      if (spec_valid && hit && k == K_BRANCH) ghr <= {ghr[GHR_BITS-2:0], ctr[1]};\n","      if (spec_valid) ghr <= s_ghr;\n")
a=t.index("  // Reset state: BTB valid bits"); 
t=t[:a]+"""  // Reset state: BTB valid bits (and which way was used last)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      btb_valid[0] <= '0;
      btb_valid[1] <= '0;
      btb_mru      <= '0;
    end else begin
      if (upd_valid && (upd_taken || u_match != 2'b00)) btb_mru[u_idx] <= u_way;
      if (u_write && !u_way) btb_valid[0][u_idx] <= 1'b1;
      if (u_write &&  u_way) btb_valid[1][u_idx] <= 1'b1;
      if (kill_valid) begin                        // (both: rare, and always enough)
        btb_valid[0][kill_pc[BTB_IW+2:3]] <= 1'b0;
        btb_valid[1][kill_pc[BTB_IW+2:3]] <= 1'b0;
      end
    end
  end

endmodule
"""
open(p,'w').write(t)
