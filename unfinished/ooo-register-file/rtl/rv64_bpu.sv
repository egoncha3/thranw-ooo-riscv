// rv64_bpu.sv - branch prediction unit (block-based, RVC aware)
//
// IF fetches aligned 8-byte blocks (four 16-bit parcels). The predictor is
// looked up once per fetch, by block address only (no instruction bits):
//   * BTB   : direct-mapped by block, BTB_ENTRIES x {tag, parcel offset,
//             compressed bit, target, kind}: at most one taken control-flow
//             instruction per block (the block where it starts).
//   * gshare: BHT_ENTRIES 2-bit counters indexed by hash(PC) ^ global history
//   * RAS   : RAS_DEPTH-entry return-address stack: pushed / popped in IF
//             when a predicted call / return is fetched
// Prediction: BTB hit, entry offset >= fetch offset, and (jump, or branch
// with counter >= 2) -> taken at parcel `pred_off`, to the BTB target, or to
// the RAS top for returns.
//
// Speculative state and checkpoints. The global history and the RAS only
// exist as speculative state, advanced as groups are fetched. The history
// gets one bit per conditional branch the BTB knows about (its predicted
// direction). Every fetch group takes a checkpoint of the state before it:
// history, RAS pointer, count and top entry. Its instructions carry the
// checkpoint's index plus an "after" bit (they follow the group's
// predicted-not-taken branch, whose 0 is then part of their history).
//   * recovery: a redirect names the checkpoint of the instruction it comes
//     from. The state goes back to just before that instruction; with
//     rec_apply (a mispredicted control-flow instruction) its real outcome
//     (the upd_* ports) is applied on top. Younger checkpoints are freed. It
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
  parameter int BTB_ENTRIES = 64,
  parameter int BHT_ENTRIES = 256,
  parameter int GHR_BITS    = 8,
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

  localparam int BTB_IW  = $clog2(BTB_ENTRIES);
  localparam int BHT_IW  = $clog2(BHT_ENTRIES);
  localparam int RAS_PW  = $clog2(RAS_DEPTH);

  localparam logic [1:0] K_BRANCH = 2'd0;
  localparam logic [1:0] K_JUMP   = 2'd1;
  localparam logic [1:0] K_RET    = 2'd2;
  localparam logic [1:0] K_CALL   = 2'd3;

  // ------------------------------------------------------------- storage
  logic              btb_valid  [BTB_ENTRIES];
  logic [TAG_W-1:0]  btb_tag    [BTB_ENTRIES];
  logic [1:0]        btb_off    [BTB_ENTRIES];
  logic              btb_c      [BTB_ENTRIES];
  logic [37:0]       btb_target [BTB_ENTRIES];   // target[38:1]
  logic [1:0]        btb_kind   [BTB_ENTRIES];
  logic [1:0]        bht        [BHT_ENTRIES];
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

  // ------------------------------------------------------------- lookup
  logic [BTB_IW-1:0] bi;
  assign bi = if_pc[BTB_IW+2:3];

  // Continuous assignments (not always_comb) so Icarus re-evaluates them
  // when array elements change.
  logic             v;
  logic [TAG_W-1:0] tg;
  logic [1:0]       off;
  logic             cc;
  logic [37:0]      tt;
  logic [1:0]       k;
  assign v   = btb_valid[bi];
  assign tg  = btb_tag[bi];
  assign off = btb_off[bi];
  assign cc  = btb_c[bi];
  assign tt  = btb_target[bi];
  assign k   = btb_kind[bi];

  // Direction counter of the instruction the BTB points at
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]       bpc;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [BHT_IW-1:0] bx;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]        ctr;                          // only the MSB predicts
  /* verilator lint_on UNUSEDSIGNAL */
  assign bpc = {if_pc[63:3], off, 1'b0};
  assign bx  = bpc[BHT_IW+1:2] ^ {bpc[1], {(BHT_IW-1){1'b0}}} ^ BHT_IW'(ghr);

  // The same index for training, with the history the group was fetched with
  logic [GHR_BITS-1:0] u_ghr;
  logic [BHT_IW-1:0]   upd_bht_idx;
  assign u_ghr       = ck_ghr[upd_ck];
  assign upd_bht_idx = upd_pc[BHT_IW+1:2] ^ {upd_pc[1], {(BHT_IW-1){1'b0}}} ^ BHT_IW'(u_ghr);
  assign ctr = bht[bx];

  logic hit;
  assign hit = ENABLE && v && (tg == if_pc[BTB_IW+3 +: TAG_W]) && (off >= if_pc[2:1]);

  logic ras_ok;                                    // the RAS has an entry
  assign ras_ok      = (cnt != '0);
  assign pred_taken  = hit && ((k != K_BRANCH) || ctr[1]);
  assign pred_nt     = hit && (k == K_BRANCH) && !ctr[1];
  assign pred_off    = off;
  assign pred_c      = cc;
  logic [37:0] tsel;
  // (loops over the entries here and below: an index into 38-bit elements would
  // become a multiplication)
  logic [37:0] tos;
  always_comb begin
    tos = 38'b0;
    for (int i = 0; i < RAS_DEPTH; i++) tos = tos | (ras[i] & {38{top == RAS_PW'(i)}});
  end
  assign tsel        = (k == K_RET && ras_ok) ? tos : tt;
  assign pred_target = {{25{tsel[37]}}, tsel, 1'b0};

  // ------------------------------------------------------------- training
  logic is_link_rd, is_link_rs1, is_call, is_ret;
  assign is_link_rd  = (upd_rd  == 5'd1) || (upd_rd  == 5'd5);
  assign is_link_rs1 = (upd_rs1 == 5'd1) || (upd_rs1 == 5'd5);
  assign is_call     = (upd_jal || upd_jalr) && is_link_rd;
  assign is_ret      = upd_jalr && !is_link_rd && is_link_rs1;

  logic [BTB_IW-1:0] u_idx;
  logic              u_alloc;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]       upd_link;                     // [0] always 0
  /* verilator lint_on UNUSEDSIGNAL */
  assign u_idx    = upd_pc[BTB_IW+2:3];
  assign u_alloc  = upd_valid && upd_taken;
  assign upd_link = upd_pc + (upd_c ? 64'd2 : 64'd4);

  // Tables have no reset so FPGA tools map them to distributed RAM; they
  // start weakly-not-taken / empty at configuration and simulation start.
  // Only the BTB valid bits, history and RAS pointers are reset.
  initial begin
    for (int i = 0; i < BHT_ENTRIES; i++) bht[i] = 2'b01;
    for (int i = 0; i < BTB_ENTRIES; i++) begin
      btb_tag[i]    = '0;
      btb_off[i]    = '0;
      btb_c[i]      = 1'b0;
      btb_target[i] = '0;
      btb_kind[i]   = '0;
    end
  end

  // Direction counters (conditional branches only)
  logic [1:0] bht_old;
  assign bht_old = bht[upd_bht_idx];

  always_ff @(posedge clk) begin
    if (upd_valid && upd_branch) begin
      if (upd_taken && bht[upd_bht_idx] != 2'b11)
        bht[upd_bht_idx] <= bht_old + 2'b01;
      else if (!upd_taken && bht[upd_bht_idx] != 2'b00)
        bht[upd_bht_idx] <= bht_old - 2'b01;
    end
  end

  // BTB entry payload for anything that was taken
  always_ff @(posedge clk) begin
    if (u_alloc) begin
      btb_tag[u_idx]    <= upd_pc[BTB_IW+3 +: TAG_W];
      btb_off[u_idx]    <= upd_pc[2:1];
      btb_c[u_idx]      <= upd_c;
      btb_target[u_idx] <= upd_target[38:1];
      btb_kind[u_idx]   <= upd_branch ? K_BRANCH :
                           is_ret     ? K_RET    :
                           is_call    ? K_CALL   : K_JUMP;
    end
  end

  // ------------------------------------------- speculative history and RAS
  // At most one predicted call / return is fetched per cycle (it ends the
  // fetch group).
  logic spec_push, spec_pop;
  assign spec_push = spec_valid && hit && (k == K_CALL);
  assign spec_pop  = spec_valid && hit && (k == K_RET) && (cnt != '0);

  // State to go back to: just before the redirecting instruction
  logic [GHR_BITS-1:0] r_ck_ghr, r_ghr;
  logic [RAS_PW-1:0]   r_top;
  logic [RAS_PW:0]     r_cnt;
  logic [37:0]         r_tos;
  assign r_ck_ghr = ck_ghr[rec_ck];
  assign r_ghr    = rec_after ? {r_ck_ghr[GHR_BITS-2:0], 1'b0} : r_ck_ghr;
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
      ghr        <= (rec_apply && upd_branch) ? {r_ghr[GHR_BITS-2:0], upd_taken} : r_ghr;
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
      if (spec_valid && hit && k == K_BRANCH) ghr <= {ghr[GHR_BITS-2:0], ctr[1]};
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

  // Reset state: BTB valid bits
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < BTB_ENTRIES; i++) btb_valid[i] <= 1'b0;
    end else begin
      if (u_alloc) btb_valid[u_idx] <= 1'b1;
      if (kill_valid) btb_valid[kill_pc[BTB_IW+2:3]] <= 1'b0;
    end
  end

endmodule
