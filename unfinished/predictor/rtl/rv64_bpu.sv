// rv64_bpu.sv - branch prediction unit (block-based, RVC aware)
//
// IF fetches aligned 8-byte blocks (four 16-bit parcels). The predictor is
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
// Speculative state and checkpoints. The global history and the RAS only
// exist as speculative state, advanced as groups are fetched. The history
// gets one bit per fetch group with a conditional branch that the BTB knows (1:
// it ends with a taken one), and PATH_BITS target bits per indirect jump, so
// that an interpreter's next jump depends on its last ones.
// Every fetch group takes a checkpoint of the state before it:
// history, RAS pointer, count and top entry. Its instructions carry the
// checkpoint's index plus an "after" bit (they follow the group's
// predicted-not-taken branch, whose 0 is then part of their history).
//   * recovery: a redirect names the checkpoint of the instruction it comes
//     from. The state goes back to just before that instruction; with
//     rec_apply (a mispredicted control-flow instruction) its real outcome
//     (the upd_* ports) is applied to the group's. Younger checkpoints are freed. It
//     may be any live checkpoint, not just the oldest: nothing here depends
//     on older instructions having committed.
//   * release: rel_ck names the oldest checkpoint still needed; older ones
//     are freed. ck_full stops fetch while all CKPTS are in use.
// Pointer + top-entry repair restores the return address on top of the
// stack exactly. A wrong path that pops several entries and then pushes can
// still damage deeper ones, which costs a misprediction later.
//
// Counters and BTB train with resolved outcomes (upd_*), using the history
// in the instruction's checkpoint. The pipeline checks every prediction and
// redirects on a mismatch, so the predictor can only affect timing.
//
// ENABLE = 0 turns prediction off (always predict not-taken).
//
// RV64: tags are partial (TAG_W bits above the index) and targets / return
// addresses are kept as 39-bit values, sign-extended on use (the Sv39
// canonical form). Either can make a prediction wrong, never the program.

module rv64_bpu #(
  parameter bit ENABLE      = 1'b1,
  parameter int BTB_SETS    = 128,          // x 2 ways
  parameter int DIR_ENTRIES = 1024,         // per table and way
  parameter int GHR_BITS    = 12,           // >= log2(DIR_ENTRIES), log2(ITT_ENTRIES)
  parameter int ITT_ENTRIES = 256,          // direct mapped
  parameter int PATH_BITS   = 3,            // history bits per indirect jump
  parameter int RAS_DEPTH   = 4,
  parameter int TAG_W       = 20,
  parameter int CKPTS       = 16,           // power of two, >= 4
  parameter int CK_IW       = $clog2(CKPTS) // (derived)
)(
  input  logic        clk,
  input  logic        rst_n,

  /* verilator lint_off UNUSEDSIGNAL */
  // IF lookup (fetch address, halfword aligned)
  input  logic [63:0] if_pc,
  input  logic        alloc,        // a fetch group entered the queue: checkpoint it
  input  logic        spec_valid,   // ... and it follows this cycle's prediction
  input  logic [63:0] spec_link,    // pc + length of the predicted instruction
  output logic [CK_IW-1:0] ck_id,   // checkpoint the group gets
  output logic        ck_full,      // none free: don't fetch
  output logic        pred_taken,
  output logic        pred_nt,      // branch at pred_off predicted not taken
  output logic [1:0]  pred_off,     // parcel holding the predicted instruction's start
  output logic        pred_c,       // ... which is a 16-bit instruction
  output logic [63:0] pred_target,

  // Redirect: recover the speculative state (overrides alloc / spec_valid)
  input  logic        rec_valid,
  input  logic [CK_IW-1:0] rec_ck,  // redirecting instruction's checkpoint
  input  logic        rec_after,    // ... and its "after" bit
  input  logic        rec_apply,    // apply the outcome on upd_*

  // Checkpoints older than rel_ck are no longer needed
  input  logic        rel_valid,
  input  logic [CK_IW-1:0] rel_ck,

  // Drop the BTB entry of a block that predicted a non-control-flow
  // instruction (aliasing or self-modified code)
  input  logic        kill_valid,
  input  logic [63:0] kill_pc,

  // Training (resolved control-flow instruction)
  input  logic        upd_valid,
  input  logic [63:0] upd_pc,
  input  logic        upd_c,        // 16-bit instruction
  input  logic        upd_branch,
  input  logic        upd_jal,
  input  logic        upd_jalr,
  input  logic        upd_taken,
  input  logic [63:0] upd_target,
  input  logic [4:0]  upd_rd,
  input  logic [4:0]  upd_rs1,
  input  logic [CK_IW-1:0] upd_ck
  /* verilator lint_on UNUSEDSIGNAL */
);

  localparam int BTB_IW  = $clog2(BTB_SETS);
  localparam int DIR_IW  = $clog2(DIR_ENTRIES);
  localparam int ITT_IW  = $clog2(ITT_ENTRIES);
  localparam int ITT_TW  = 8;
  localparam int RAS_PW  = $clog2(RAS_DEPTH);

  localparam logic [1:0] K_BRANCH = 2'd0;
  localparam logic [1:0] K_JUMP   = 2'd1;
  localparam logic [1:0] K_RET    = 2'd2;
  localparam logic [1:0] K_CALL   = 2'd3;

  // ------------------------------------------------------------- storage
  // (BTB and direction tables: in g_way below)
  logic [BTB_SETS-1:0] btb_valid [2];
  logic [BTB_SETS-1:0] btb_mru;                  // way trained last: keep it
  logic                itt_valid  [ITT_ENTRIES];
  logic [ITT_TW-1:0]   itt_tag    [ITT_ENTRIES];
  logic [37:0]         itt_target [ITT_ENTRIES];
  logic [GHR_BITS-1:0] ghr;
  // RAS: a packed array, so Icarus tracks changes
  logic [RAS_DEPTH-1:0][37:0] ras;                        // [38:1]
  logic [RAS_PW-1:0]          top;
  logic [RAS_PW:0]            cnt;

  // Checkpoints: a circular buffer, one entry per fetch group
  logic [GHR_BITS-1:0] ck_ghr [CKPTS];
  logic [RAS_PW-1:0]   ck_top [CKPTS];
  logic [RAS_PW:0]     ck_cnt [CKPTS];
  logic [37:0]         ck_tos [CKPTS];
  logic [CK_IW:0]      ck_head, ck_tail;          // extra wrap bit
  assign ck_id   = ck_tail[CK_IW-1:0];
  assign ck_full = ((ck_tail - ck_head) == (CK_IW+1)'(CKPTS));

  // ----------------------------------------------- what training writes
  logic is_link_rd, is_link_rs1, is_call, is_ret, is_ind;
  assign is_link_rd  = (upd_rd  == 5'd1) || (upd_rd  == 5'd5);
  assign is_link_rs1 = (upd_rs1 == 5'd1) || (upd_rs1 == 5'd5);
  assign is_call     = (upd_jal || upd_jalr) && is_link_rd;
  assign is_ret      = upd_jalr && !is_link_rd && is_link_rs1;
  // (auipc ra + jalr ra, ra is a direct call: always the same target)
  assign is_ind      = upd_jalr && !is_ret && !(is_link_rd && upd_rd == upd_rs1);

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
    logic             btb_ind    [BTB_SETS];       // indirect jump or call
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
  assign p_ix    = if_pc[ITT_IW+2:3]  ^ ghr[ITT_IW-1:0]   ^ ITT_IW'(ghr >> ITT_IW);
  assign p_itag  = if_pc[ITT_TW+2:3]  ^ ghr[ITT_TW+1:2];
  assign u_ix    = upd_pc[ITT_IW+2:3] ^ u_ghr[ITT_IW-1:0] ^ ITT_IW'(u_ghr >> ITT_IW);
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

  // ------------------------------------------- speculative history and RAS
  // At most one predicted call / return is fetched per cycle (it ends the
  // fetch group).
  logic spec_push, spec_pop;
  assign spec_push = spec_valid && pred_taken && (k == K_CALL);
  assign spec_pop  = spec_valid && pred_taken && (k == K_RET) && (cnt != '0);

  // State to go back to: just before the redirecting instruction
  logic [GHR_BITS-1:0] r_ck_ghr, r_ghr, s_ghr;
  logic [RAS_PW-1:0]   r_top;
  logic [RAS_PW:0]     r_cnt;
  logic [37:0]         r_tos;
  assign r_ck_ghr = ck_ghr[rec_ck];
  // (one bit per group: a mispredicted branch's outcome replaces the "after" one)
  assign r_ghr    = (rec_apply && upd_branch) ? {r_ck_ghr[GHR_BITS-2:0], upd_taken} :
                    (rec_apply && is_ind)     ? {r_ck_ghr[GHR_BITS-PATH_BITS-1:0], upd_target[PATH_BITS+1:2]} :
                    rec_after                 ? {r_ck_ghr[GHR_BITS-2:0], 1'b0} : r_ck_ghr;
  assign s_ghr    = (pred_taken && k == K_BRANCH) ? {ghr[GHR_BITS-2:0], 1'b1} :
                    (pred_taken && ind)           ? {ghr[GHR_BITS-PATH_BITS-1:0], pred_target[PATH_BITS+1:2]} :
                    (pred_nt || nt_before)        ? {ghr[GHR_BITS-2:0], 1'b0} : ghr;
  assign r_top    = ck_top[rec_ck];
  assign r_cnt    = ck_cnt[rec_ck];
  assign r_tos    = ck_tos[rec_ck];

  logic rec_push, rec_pop;
  assign rec_push = rec_apply && is_call;
  assign rec_pop  = rec_apply && is_ret && (r_cnt != '0);

  // RAS contents
  logic [RAS_PW-1:0] r_top1, top1;
  assign r_top1 = r_top + 1'b1;
  assign top1   = top + 1'b1;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ras <= '0;
    else for (int i = 0; i < RAS_DEPTH; i++) begin
      if (rec_valid) begin
        if (r_top == RAS_PW'(i))              ras[i] <= r_tos;
        if (rec_push && r_top1 == RAS_PW'(i)) ras[i] <= upd_link[38:1];
      end else if (spec_push && top1 == RAS_PW'(i)) begin
        ras[i] <= spec_link[38:1];
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ghr <= '0;
      top <= '0;
      cnt <= '0;
    end else if (rec_valid) begin
      ghr        <= r_ghr;
      top        <= r_top;
      cnt        <= r_cnt;
      if (rec_push) begin
        top <= r_top1;
        if (r_cnt != (RAS_PW+1)'(RAS_DEPTH)) cnt <= r_cnt + 1'b1;
      end else if (rec_pop) begin
        top <= r_top - 1'b1;
        cnt <= r_cnt - 1'b1;
      end
    end else begin
      if (spec_valid) ghr <= s_ghr;
      if (spec_push) begin
        top <= top1;
        if (cnt != (RAS_PW+1)'(RAS_DEPTH)) cnt <= cnt + 1'b1;
      end else if (spec_pop) begin
        top <= top - 1'b1;
        cnt <= cnt - 1'b1;
      end
    end
  end

  // -------------------------------------------------- checkpoint buffer
  // Indices are turned back into full pointers by their distance from the
  // head (always < CKPTS for a live entry).
  logic [CK_IW-1:0] rec_dist, rel_dist;
  assign rec_dist = rec_ck - ck_head[CK_IW-1:0];
  assign rel_dist = rel_ck - ck_head[CK_IW-1:0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ck_head <= '0;
      ck_tail <= '0;
    end else begin
      if (rec_valid)  ck_tail <= ck_head + {1'b0, rec_dist} + 1'b1;   // rec_ck stays live
      else if (alloc) ck_tail <= ck_tail + 1'b1;
      if (rel_valid)  ck_head <= ck_head + {1'b0, rel_dist};
    end
  end

  // Contents need no reset (guarded by the pointers): LUT-RAM friendly
  // (with a redirect in the same cycle the entry written is a free one)
  always_ff @(posedge clk) begin
    if (alloc) begin
      ck_ghr[ck_id] <= ghr;
      ck_top[ck_id] <= top;
      ck_cnt[ck_id] <= cnt;
      ck_tos[ck_id] <= tos;
    end
  end

  // Reset state: BTB valid bits (and which way was used last)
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
