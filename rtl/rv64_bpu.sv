// rv64_bpu.sv - branch prediction unit (block-based, RVC aware)
//
// IF fetches aligned blocks of 8 bytes (four 16-bit parcels), or of 16 (HB = 2). The predictor is
// looked up once per fetch, by block address and history (no instruction bits). What follows
// describes 8 bytes. For 16 there is a set of BTB, bimodal and TAGE banks for each half, read
// together; the BTB as a whole has the same size and keeps the same entries:
//   * BTB   : BTB_SETS x 2 ways of {tag, parcel offset, compressed bit, target,
//             kind}. Two branches of one block (common with compressed code) can
//             both be known: they sit in the two ways. Way 1 has a hashed index,
//             so that blocks that collide in one way rarely do in the other.
//             The one trained longer ago is replaced (coarse time stamps).
//   * direction, for each of the block's four parcels: a bimodal counter (block
//             address) and TAGE: NT tables of tagged counters, indexed with
//             longer and longer pieces of the path history. The longest history
//             that knows the branch decides, else the bimodal counter. A table
//             has two banks, one for each half of the block.
//   * ITT   : targets of indirect jumps and calls, by path history, tagged. A miss
//             falls back to the BTB's (last) target.
//   * RAS   : RAS_DEPTH-entry return-address stack: pushed / popped in IF
//             when a predicted call / return is fetched
// Prediction: the first entry of the block, at or after the fetch offset, that
// is a jump or a branch predicted taken -> taken at parcel `pred_off`.
//
// All tables are read through registers and have one read and one write port:
//   * BTB and bimodal counters are read with the address of the next fetch (nx_pc), while
//     it is written into the PC: that is what block RAM does.
//   * TAGE and ITT are looked up one group ahead: their index is made of the PC of
//     the group *before* and the history before that one, both known at the start of its
//     cycle. The PC of the group itself is in the tag, compared when it is known. (The
//     group before and this PC together say how the last branch went, so nothing is lost.)
//     Distributed RAM: read within that cycle, so that the tag check starts from flip-flops.
//     The first group after a redirect has no group before it: it does without (3% more
//     mispredicts than with an index saved for it, but no late signal on the way to a RAM).
//
// Speculative state and checkpoints. The path history and the RAS only
// exist as speculative state, advanced as groups are fetched. The history
// gets two bits per taken branch or jump, a hash of where it was and where it went.
// Every fetch group takes a checkpoint of the state before it: history, RAS pointer,
// count and top entry. Its instructions carry the checkpoint's index.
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
// Training, with resolved outcomes (upd_*), works on what the group's lookup read, which is in the
// checkpoint too: no table is read again. Two branches in flight that share
// a counter can so lose one step of it. A cycle collects all this in registers,
// the next one writes. The first two groups after a mispredict still see the old tables.
//   TAGE: the deciding counter follows the outcome, and so does the bimodal one. An
//   entry is useful (u) if it was right where the next shorter history was wrong. After a
//   wrong direction, the branch gets an entry in a table with a longer history: the first
//   one there that isn't useful, now and then the one after. If all are, they lose u.
// The pipeline checks every prediction and redirects on a mismatch, so the predictor
// can only affect timing.
//
// ENABLE = 0 turns prediction off (always predict not-taken).
//
// RV64: tags are partial (TAG_W bits above the index) and targets / return
// addresses are kept as 39-bit values, sign-extended on use (the Sv39
// canonical form). Either can make a prediction wrong, never the program.
//
// scripts/bpmodel models all this; the sizes come from there.

module rv64_bpu #(
  parameter bit ENABLE       = 1'b1,
  parameter int BTB_SETS     = 4096,         // x 2 ways
  parameter int STAMP_UNIT   = 12,           // a time stamp counts 2^this trainings
  parameter int BIM_ENTRIES  = 1024,         // x 4 parcels
  parameter int TAGE_ENTRIES = 512,          // per table and bank; log2 must not be TT
  parameter int ITT_ENTRIES  = 512,          // the same
  parameter int RAS_DEPTH    = 8,
  parameter int TAG_W        = 16,
  parameter int CKPTS        = 16,           // power of two, >= 4
  parameter int HB           = 1,            // halves of 8 bytes in a fetch block: 1 or 2
  parameter int OW           = 1 + HB,       // (derived) a parcel's number in the block
  parameter int CK_IW        = $clog2(CKPTS) // (derived)
)(
  input  logic        clk,
  input  logic        rst_n,

  /* verilator lint_off UNUSEDSIGNAL */
  // IF lookup (fetch address, halfword aligned)
  input  logic [63:0] if_pc,
  input  logic [2:0]  nx_valid,     // if_pc becomes nx_pc at the end of this cycle
  input  logic [63:0] nx_pc,
  input  logic        nx_group,     // ... behind a group of its own, not the 2nd half of a straddling instruction
  input  logic        alloc,        // a fetch group entered the queue: checkpoint it
  input  logic        spec_valid,   // ... and it follows this cycle's prediction
  input  logic [63:0] spec_link,    // pc + length of the predicted instruction
  output logic [CK_IW-1:0] ck_id,   // checkpoint the group gets
  output logic        ck_full,      // none free: don't fetch
  output logic        pred_taken,
  output logic [OW-1:0] pred_off,    // parcel holding the predicted instruction's start
  output logic        pred_c,       // ... which is a 16-bit instruction
  output logic [63:0] pred_target,

  // Redirect: recover the speculative state (overrides alloc / spec_valid)
  input  logic        rec_valid,
  input  logic [CK_IW-1:0] rec_ck,  // redirecting instruction's checkpoint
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

  localparam int BTB_IW  = $clog2(BTB_SETS);       // (both halves together)
  localparam int BIM_IW  = $clog2(BIM_ENTRIES) - (HB - 1);
  localparam int BO      = 2 + HB;                 // block offset bits of an address
  localparam int XW      = BTB_IW - (HB - 1);      // BTB index within a half
  localparam int NP      = 4 * HB;                 // parcels
  localparam int NB      = 2 * HB;                 // TAGE banks: one for two parcels
  localparam int NE      = 2 * HB;                 // BTB entries read: two ways, for each half
  localparam int RAS_PW  = $clog2(RAS_DEPTH);

  // Tagged tables. Table NT is the ITT. The tag and the index are folded from the same
  // history, so their widths must differ to say different things
  localparam int NT  = 5;
  localparam int TIW = $clog2(TAGE_ENTRIES);
  localparam int IIW = $clog2(ITT_ENTRIES);
  localparam int TT  = 8;                            // tag bits
  localparam int PHR = 200;                          // path history: the longest one used
  function automatic int hist_len(input int t);
    case (t)
      0:       hist_len = 4;
      1:       hist_len = 12;
      2:       hist_len = 30;
      3:       hist_len = 80;
      4:       hist_len = PHR;
      default: hist_len = 32;                        // ITT
    endcase
  endfunction
  // The history bits that end up in bit b of a fold to w bits
  function automatic logic [PHR-1:0] fold_mask(input int len, input int w, input int b);
    fold_mask = '0;
    for (int i = b; i < len; i += w) fold_mask[i] = 1'b1;
  endfunction

  localparam logic [1:0] K_BRANCH = 2'd0;
  localparam logic [1:0] K_JUMP   = 2'd1;
  localparam logic [1:0] K_RET    = 2'd2;
  localparam logic [1:0] K_CALL   = 2'd3;

  // --------------------------------------------------- speculative state
  logic [PHR-1:0] phr;                               // path history, newest bits in [1:0]
  // RAS: a packed array, so Icarus tracks changes
  logic [RAS_DEPTH-1:0][37:0] ras;                   // [38:1]
  logic [RAS_PW-1:0]          top;
  logic [RAS_PW:0]            cnt;

  // Checkpoints: a circular buffer, one entry per fetch group.
  // To recover: the state before the group
  localparam int LKW = NT * (TIW + TT) + IIW + TT;   // one lookup: indices and history parts of the tags
  localparam int RDW = NE * 3 + HB + 2 * NP + NT * NB * 6 + 4; // what a group read, for training (rd_now)
  logic [PHR-1:0]      ck_phr [CKPTS];
  logic [RAS_PW-1:0]   ck_top [CKPTS];
  logic [RAS_PW:0]     ck_cnt [CKPTS];
  logic [37:0]         ck_tos [CKPTS];
  // To train: the group's own lookup and what it read
  logic [LKW-1:0]      ck_lk  [CKPTS];
  logic [RDW-1:0]      ck_rd  [CKPTS];
  logic [CK_IW:0]      ck_head, ck_tail;             // extra wrap bit
  assign ck_id   = ck_tail[CK_IW-1:0];
  assign ck_full = ((ck_tail - ck_head) == (CK_IW+1)'(CKPTS));

  // ----------------------------------------------- the resolved instruction
  logic is_link_rd, is_link_rs1, is_call, is_ret, is_ind;
  assign is_link_rd  = (upd_rd  == 5'd1) || (upd_rd  == 5'd5);
  assign is_link_rs1 = (upd_rs1 == 5'd1) || (upd_rs1 == 5'd5);
  assign is_call     = (upd_jal || upd_jalr) && is_link_rd;
  assign is_ret      = upd_jalr && !is_link_rd && is_link_rs1;
  // (auipc ra + jalr ra, ra is a direct call: always the same target)
  assign is_ind      = upd_jalr && !is_ret && !(is_link_rd && upd_rd == upd_rs1);
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]         upd_link;                     // [0] always 0
  /* verilator lint_on UNUSEDSIGNAL */
  assign upd_link    = upd_pc + (upd_c ? 64'd2 : 64'd4);

  // Training, first cycle: collect
  logic             u_v, u_kill, u_c, u_br, u_ind, u_tk, u_miss;
  logic [1:0]       u_kind;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]      u_pc, u_kpc;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [37:0]      u_tgt;
  logic [LKW-1:0]   u_lk;
  logic [RDW-1:0]   u_rd;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      u_v    <= 1'b0;
      u_kill <= 1'b0;
    end else begin
      u_v    <= upd_valid;
      u_kill <= kill_valid;
    end
  end
  always_ff @(posedge clk) begin
    u_pc   <= upd_pc;
    u_kpc  <= kill_pc;
    u_c    <= upd_c;
    u_br   <= upd_branch;
    u_ind  <= is_ind;
    u_tk   <= upd_taken;
    u_miss <= rec_valid && rec_apply;
    u_kind <= upd_branch ? K_BRANCH : is_ret ? K_RET : is_call ? K_CALL : K_JUMP;
    u_tgt  <= upd_target[38:1];
    u_lk   <= ck_lk[upd_ck];
    u_rd   <= ck_rd[upd_ck];
  end

  // ------------------------------------------------------ BTB and bimodal
  // Tables have no reset; they start empty (all zero) at configuration and simulation start.
  // Whatever they hold after a later reset does no harm.
  localparam int BEW = 1 + TAG_W + 2 + 1 + 2 + 1 + 38;
  logic             rd_ok;                           // the registers behind the tables hold a lookup
  logic             bk_we;                           // training writes an entry
  logic             u_way;
  logic [3:0]       now, u_now;                      // time, for the stamps
  logic             u_know;                          // training: branch or jump with an entry
  logic [BEW-1:0]   u_ent;
  assign u_ent = u_kill ? '0 : {1'b1, u_pc[BTB_IW+3 +: TAG_W], u_pc[2:1], u_c, u_kind, u_ind, u_tgt};

  logic [NE-1:0]         w_m, w_h, w_c, w_ind;       // the block's entries (2 * half + way): match, and not behind us
  logic [2*NE-1:0]       w_lo;                       // parcel within the half
  logic [NE-1:0][OW-1:0] w_off;                      // ... within the block
  logic [NE-1:0][1:0]    w_k;
  logic [NE-1:0][37:0]   w_tgt;
  logic [NE-1:0][3:0]    w_age;
  logic [NP-1:0][1:0]    bc;                         // bimodal counters
  logic [NP-1:0]         bim_we;
  logic [1:0]       bim_new;

  // (index of way 1: folded with the bits above. No two blocks have the same index and tag)
  logic [XW-1:0] nx_i, u_i, k_i, nx_hi, u_hi, k_hi;
  assign nx_i  = nx_pc[BO +: XW];
  assign u_i   = u_pc [BO +: XW];
  assign k_i   = u_kpc[BO +: XW];
  assign nx_hi = nx_pc[3+BTB_IW +: XW];
  assign u_hi  = u_pc [3+BTB_IW +: XW];
  assign k_hi  = u_kpc[3+BTB_IW +: XW];
  logic [HB-1:0] u_half, k_half;                     // the half that training is about, one-hot
  assign u_half = (HB == 1) ? HB'(1) : HB'(1) << u_pc[3];
  assign k_half = (HB == 1) ? HB'(1) : HB'(1) << u_kpc[3];

  for (genvar x = 0; x < NE; x++) begin : g_way
    localparam int W = x % 2;
    // (block RAM: UltraRAM would take a third of a cycle longer to answer)
    (* no_rw_check, ram_style = "block" *) logic [BEW-1:0] btb   [BTB_SETS / HB];
    (* no_rw_check *) logic [3:0]     stamp [BTB_SETS / HB];
    logic [BEW-1:0]    e;
    logic [3:0]        st;
    logic [XW-1:0]     ra, wa, sa;
    logic              v;
    logic [TAG_W-1:0]  tg;
    // (two loops: Yosys refuses loop variables above 4000)
  // (Yosys takes minutes to unroll these loops. A predictor may start with anything)
`ifndef YOSYS
    initial for (int i = 0; i < BTB_SETS / HB / 8; i++) for (int j = 0; j < 8; j++) begin
      btb[8*i+j]   = '0;
      stamp[8*i+j] = '0;
    end
`endif
    assign ra = (W == 0) ? nx_i : nx_i ^ nx_hi;
    assign sa = (W == 0) ? u_i  : u_i ^ u_hi;
    assign wa = !u_kill ? sa : (W == 0) ? k_i : k_i ^ k_hi;
    always_ff @(posedge clk) begin
      if (nx_valid[0]) begin
        e  <= btb[ra];
        st <= stamp[ra];
      end
      // (dropping an entry is rare: it drops both ways, and comes before training)
      if (u_kill ? k_half[x/2] : (bk_we && u_half[x/2] && u_way == 1'(W))) btb[wa] <= u_ent;
      if (u_know && u_half[x/2] && u_way == 1'(W))                         stamp[sa] <= u_now;
    end
    assign {v, tg, w_lo[2*x +: 2], w_c[x], w_k[x], w_ind[x], w_tgt[x]} = e;
    assign w_off[x] = OW'(4 * (x / 2)) | OW'(w_lo[2*x +: 2]);
    assign w_m[x]   = ENABLE && rd_ok && v && (tg == if_pc[BTB_IW+3 +: TAG_W]);
    assign w_h[x]   = w_m[x] && (w_off[x] >= if_pc[OW:1]);
    assign w_age[x] = now - st;
  end

  for (genvar o = 0; o < NP; o++) begin : g_bim
    // (block RAM although it is small: its address is the end of the longest loop, and it takes that in a register)
    (* no_rw_check, ram_style = "block" *) logic [1:0] bim [BIM_ENTRIES / HB];
    logic [1:0] q;
`ifndef YOSYS
    initial for (int i = 0; i < BIM_ENTRIES / HB; i++) bim[i] = 2'b01;
`endif
    always_ff @(posedge clk) begin
      if (nx_valid[1])  q <= bim[nx_pc[BO +: BIM_IW]];
      if (bim_we[o]) bim[u_pc[BO +: BIM_IW]] <= bim_new;
    end
    assign bc[o] = q;
  end

  // ------------------------------------------------------- tagged tables
  // The lookup for the next group: index = the start of this one ^ folded history before it, and
  // the history's part of the tag
  logic [LKW-1:0] lk_nx, lk;                         // from this group; for this group
  logic           lk_v;                              // there was one
  logic           lk_en;
  assign lk_en = nx_valid[2] && nx_group;               // (what a redirect reads isn't used: lk_v)
  always_ff @(posedge clk) if (lk_en) lk <= lk_nx;

  logic [TT-1:0]  pc_t, u_pc_t;                      // the PC's part of the tag
  assign pc_t   = if_pc[BO +: TT] ^ if_pc[BO+TT +: TT] ^ if_pc[BO+2*TT +: TT];
  assign u_pc_t = u_pc [BO +: TT] ^ u_pc [BO+TT +: TT] ^ u_pc [BO+2*TT +: TT];

  // Per table and bank: tag match (without the bit that says which parcel), that bit, counter, useful
  logic [NB*NT-1:0]     t_m, t_lo, t_u;
  logic [NB*NT*3-1:0]   t_c;
  logic [NT-1:0]        tw_en, tw_u;                 // training writes: an entry, its useful bit
  logic                 tw_uv;
  logic [NT-1:0][2:0]   tw_c;

  for (genvar t = 0; t <= NT; t++) begin : g_fold
    localparam int IW = (t == NT) ? IIW : TIW;
    localparam int AT = t * (TIW + TT);
    for (genvar b = 0; b < IW; b++) begin : g_i
      localparam logic [PHR-1:0] M = fold_mask(hist_len(t), IW, b);
      assign lk_nx[AT + b] = (^(phr & M)) ^ if_pc[1+b] ^ if_pc[1+IW+b] ^ if_pc[1+2*IW+b];
    end
    for (genvar b = 0; b < TT; b++) begin : g_t
      localparam logic [PHR-1:0] M = fold_mask(hist_len(t), TT, b);
      assign lk_nx[AT + IW + b] = ^(phr & M);
    end
  end

  for (genvar t = 0; t < NT; t++) begin : g_tab
    localparam int AT = t * (TIW + TT);
    logic [TT-1:0] tg_want, u_tg;
    assign tg_want = pc_t   ^ lk  [AT + TIW +: TT];
    assign u_tg    = u_pc_t ^ u_lk[AT + TIW +: TT];
    for (genvar h = 0; h < NB; h++) begin : g_bank   // two parcels of the block
      (* no_rw_check, ram_style = "distributed" *) logic [TT+3:0] tab  [TAGE_ENTRIES];   // {tag, parcel, counter}
      (* no_rw_check, ram_style = "distributed" *) logic          use_ [TAGE_ENTRIES];
      logic [TT+3:0] e;
      logic          u;
`ifndef YOSYS
      initial for (int i = 0; i < TAGE_ENTRIES; i++) begin
        tab[i]  = '0;
        use_[i] = 1'b0;
      end
`endif
      always_ff @(posedge clk) begin
        if (lk_en) begin
          e <= tab [lk_nx[AT +: TIW]];
          u <= use_[lk_nx[AT +: TIW]];
        end
        if (tw_en[t] && u_pc[OW:2] == (OW-1)'(h)) tab [u_lk[AT +: TIW]] <= {u_tg, u_pc[1], tw_c[t]};
        if (tw_u[t]  && u_pc[OW:2] == (OW-1)'(h)) use_[u_lk[AT +: TIW]] <= tw_uv;
      end
      assign t_m [NB*t+h]      = lk_v && (e[TT+3:4] == tg_want);
      assign t_lo[NB*t+h]      = e[3];
      assign t_c [3*(NB*t+h) +: 3] = e[2:0];
      assign t_u [NB*t+h]      = u;
    end
  end

  // Direction of a branch at each parcel: the longest history that knows it
  logic [NP-1:0] dir;
  for (genvar o = 0; o < NP; o++) begin : g_dir
    logic [NT-1:0] h, d;
    for (genvar t = 0; t < NT; t++) begin : g_h
      assign h[t] = t_m[NB*t+o/2] && (t_lo[NB*t+o/2] == 1'(o%2));
      assign d[t] = t_c[3*(NB*t+o/2)+2];
    end
    assign dir[o] = (h == '0) ? bc[o][1] : h[4] ? d[4] : h[3] ? d[3] : h[2] ? d[2] : h[1] ? d[1] : d[0];
  end

  // Indirect jumps: the target that followed this path before
  localparam int AI = NT * (TIW + TT);
  (* no_rw_check, ram_style = "distributed" *) logic [TT:0] itt_g [ITT_ENTRIES];     // {valid, tag}
  (* no_rw_check *) logic [37:0] itt   [ITT_ENTRIES];        // target
  (* no_rw_check *) logic [1:0]  itt_c [ITT_ENTRIES];        // confidence
  logic [TT:0]    ig;
  logic [37:0]    ie;
  logic [1:0]     ic;
  logic           itt_hit, iw_en, iw_c;
  logic [1:0]     iw_cv;
  initial for (int i = 0; i < ITT_ENTRIES; i++) begin
    itt_g[i] = '0;
    itt[i]   = '0;
    itt_c[i] = '0;
  end
  always_ff @(posedge clk) begin
    if (lk_en) begin
      ig <= itt_g[lk_nx[AI +: IIW]];
      ie <= itt  [lk_nx[AI +: IIW]];
      ic <= itt_c[lk_nx[AI +: IIW]];
    end
    if (iw_en) itt_g[u_lk[AI +: IIW]] <= {1'b1, u_pc_t ^ u_lk[AI + IIW +: TT]};
    if (iw_en) itt  [u_lk[AI +: IIW]] <= u_tgt;
    if (iw_c)  itt_c[u_lk[AI +: IIW]] <= iw_cv;
  end
  assign itt_hit = lk_v && ig[TT] && (ig[TT-1:0] == (pc_t ^ lk[AI + IIW +: TT]));

  // ------------------------------------------------ prediction, for each entry
  logic [NE-1:0]    w_t;                             // predicts taken
  for (genvar x = 0; x < NE; x++) begin : g_pred
    logic d;
    assign d      = (w_lo[2*x +: 2] == 2'd0) ? dir[4*(x/2)]   : (w_lo[2*x +: 2] == 2'd1) ? dir[4*(x/2)+1] :
                    (w_lo[2*x +: 2] == 2'd2) ? dir[4*(x/2)+2] : dir[4*(x/2)+3];
    assign w_t[x] = w_h[x] && ((w_k[x] != K_BRANCH) || d);
  end

  // ---------------------------------------------- the block's prediction
  // The first taken one. One-hot: of the two ways the earlier parcel, and the lower half first
  logic [NE-1:0] sel;
  for (genvar h = 0; h < HB; h++) begin : g_sel
    logic one, none;                                 // way 1 is the one; nothing in the halves before
    assign one  = w_t[2*h+1] && (!w_t[2*h] || w_lo[4*h+2 +: 2] < w_lo[4*h +: 2]);
    assign none = (h == 0) || (w_t[1:0] == 2'b00);
    assign sel[2*h]   = none && w_t[2*h] && !one;
    assign sel[2*h+1] = none && one;
  end
  logic [1:0]  k, p_ph;
  logic [37:0] tsel;
  assign pred_taken = (w_t != '0);
  always_comb begin
    pred_off = '0;  pred_c = 1'b0;  k = '0;  tsel = '0;  p_ph = '0;
    for (int x = 0; x < NE; x++) begin
      pred_off = pred_off | (w_off[x] & {OW{sel[x]}});
      pred_c   = pred_c   | (w_c[x]   && sel[x]);
      k        = k        | (w_k[x]   & {2{sel[x]}});
      tsel     = tsel     | (t_tgt[x] & {38{sel[x]}});
      p_ph     = p_ph     | (t_ph[x]  & {2{sel[x]}});
    end
  end

  logic ras_ok;                                      // the RAS has an entry
  assign ras_ok      = (cnt != '0);
  // (loops over the entries here and below: an index into 38-bit elements would
  // become a multiplication)
  logic [37:0] tos;
  logic        rw_v;                                 // a predicted call's return address, still to be written: it is the top
  logic [37:0] rw_d;
  always_comb begin
    tos = 38'b0;
    for (int i = 0; i < RAS_DEPTH; i++) tos = tos | (ras[i] & {38{top == RAS_PW'(i)}});
    if (rw_v) tos = rw_d;
  end
  // Each entry's target is ready before one is chosen, and so is what it adds to the history
  logic [NE-1:0][37:0] t_tgt;
  logic [NE-1:0][1:0]  t_ph;
  for (genvar w = 0; w < NE; w++) begin : g_tgt
    assign t_tgt[w] = (w_k[w] == K_RET && ras_ok) ? tos :
                      (w_ind[w] && itt_hit)       ? ie : w_tgt[w];
    assign t_ph[w]  = t_tgt[w][1:0] ^ t_tgt[w][4:3] ^ w_lo[2*w +: 2];
  end
  assign pred_target = {{25{tsel[37]}}, tsel, 1'b0};

  // ------------------------------------------- speculative history and RAS
  // At most one predicted call / return is fetched per cycle (it ends the
  // fetch group).
  logic spec_push, spec_pop;
  assign spec_push = spec_valid && pred_taken && (k == K_CALL);
  assign spec_pop  = spec_valid && pred_taken && (k == K_RET) && (cnt != '0);

  // State to go back to: just before the redirecting instruction
  logic [PHR-1:0]      r_phr;
  logic [RAS_PW-1:0]   r_top;
  logic [RAS_PW:0]     r_cnt;
  logic [37:0]         r_tos;
  logic [1:0]          u_ph;
  assign r_phr    = ck_phr[rec_ck];
  assign r_top    = ck_top[rec_ck];
  assign r_cnt    = ck_cnt[rec_ck];
  assign r_tos    = ck_tos[rec_ck];
  assign u_ph     = upd_target[2:1] ^ upd_target[5:4] ^ upd_pc[2:1];

  logic rec_push, rec_pop;
  assign rec_push = rec_apply && is_call;
  assign rec_pop  = rec_apply && is_ret && (r_cnt != '0);

  // RAS contents. A predicted call writes one cycle later, from registers: whether there is one is known late
  logic [RAS_PW-1:0] r_top1, top1;
  assign r_top1 = r_top + 1'b1;
  assign top1   = top + 1'b1;
  always_ff @(posedge clk) rw_d <= spec_link[38:1];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rw_v <= 1'b0;
    else        rw_v <= spec_push && !rec_valid;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ras <= '0;
    else for (int i = 0; i < RAS_DEPTH; i++) begin
      if (rw_v && top == RAS_PW'(i))          ras[i] <= rw_d;
      if (rec_valid) begin
        if (r_top == RAS_PW'(i))              ras[i] <= r_tos;
        if (rec_push && r_top1 == RAS_PW'(i)) ras[i] <= upd_link[38:1];
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      phr   <= '0;
      top   <= '0;
      cnt   <= '0;
      rd_ok <= 1'b0;
      lk_v  <= 1'b0;
    end else begin
      if (nx_valid[2])    rd_ok <= 1'b1;
      if (rec_valid)      lk_v  <= 1'b0;
      else if (lk_en)     lk_v  <= 1'b1;
      if (rec_valid) begin
        phr        <= (rec_apply && upd_taken) ? {r_phr[PHR-3:0], u_ph} : r_phr;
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
        if (spec_valid && pred_taken) phr <= {phr[PHR-3:0], p_ph};
        if (spec_push) begin
          top <= top1;
          if (cnt != (RAS_PW+1)'(RAS_DEPTH)) cnt <= cnt + 1'b1;
        end else if (spec_pop) begin
          top <= top - 1'b1;
          cnt <= cnt - 1'b1;
        end
      end
    end
  end

  logic [STAMP_UNIT+3:0] clock;                      // counts trainings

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

  // What the lookup read, as training needs it. The way to replace: the one trained longer ago, and
  // either of them if that is no difference (always the same one would leave the other way unused)
  logic [HB-1:0]  older;
  logic [RDW-1:0] rd_now;
  for (genvar h = 0; h < HB; h++) begin : g_older
    assign older[h] = (w_age[2*h] < w_age[2*h+1]) || (w_age[2*h] == w_age[2*h+1] && clock[0]);
  end
  assign rd_now = {lk_v, itt_hit, ic, t_m, t_lo, t_u, t_c, bc, older, w_m, w_lo};

  // Contents need no reset (guarded by the pointers): LUT-RAM friendly
  // (with a redirect in the same cycle the entry written is a free one; `alloc` is late, and a free one may be
  // written any time)
  always_ff @(posedge clk) begin
    if (!ck_full) begin
      ck_phr[ck_id] <= phr;
      ck_top[ck_id] <= top;
      ck_cnt[ck_id] <= cnt;
      ck_tos[ck_id] <= tos;
      ck_lk[ck_id]  <= lk;
      ck_rd[ck_id]  <= rd_now;
    end
  end

  // ------------------------------------------ training, second cycle: write
  logic                r_lk, r_ih, x_vic;
  logic [1:0]          r_ic, u_match, x_m;
  logic [HB-1:0]       r_vic;
  logic [NE-1:0]       r_m;
  logic [2*NE-1:0]     r_off;
  logic [3:0]          x_off;
  logic [NB*NT-1:0]    r_tm, r_tlo, r_tu;
  logic [NB*NT*3-1:0]  r_tc;
  logic [2*NP-1:0]     r_bc;
  assign {r_lk, r_ih, r_ic, r_tm, r_tlo, r_tu, r_tc, r_bc, r_vic, r_m, r_off} = u_rd;

  // Of all that, what is about the branch's half: BTB entries and bimodal counters
  logic [7:0]          x_bc;
  assign {x_vic, x_m, x_off, x_bc} = (HB == 2 && u_pc[3]) ?
                     {r_vic[HB-1], r_m[NE-1 -: 2], r_off[2*NE-1 -: 4], r_bc[2*NP-1 -: 8]} : {r_vic[0], r_m[1:0], r_off[3:0], r_bc[7:0]};
  assign u_match = {x_m[1] && x_off[3:2] == u_pc[2:1], x_m[0] && x_off[1:0] == u_pc[2:1]};
  assign u_way   = u_match[1] || (!u_match[0] && x_vic);
  // A branch that was never taken has no entry, and trains nothing
  assign u_know  = u_v && (u_tk || u_match != 2'b00);
  assign bk_we   = u_v && u_tk;

  assign now   = clock[STAMP_UNIT +: 4];
  assign u_now = now;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)   clock <= '0;
    else if (u_v) clock <= clock + 1'b1;
  end

  // Direction. The branch's bank and place there choose what of the tables' answers was about it
  logic [1:0]          ub;                           // its bimodal counter
  logic [NT-1:0]       uh, uu, ud;                   // tables that knew it; their useful bits and directions
  logic [NT-1:0][2:0]  uc;
  logic [NT-1:0]       prov, longer;                 // the one that decided, those with a longer history
  logic                pd, ad;                       // its direction (or the bimodal counter's), and that of the next shorter one
  assign ub = (u_pc[2:1] == 2'd0) ? x_bc[1:0] : (u_pc[2:1] == 2'd1) ? x_bc[3:2] : (u_pc[2:1] == 2'd2) ? x_bc[5:4] : x_bc[7:6];
  for (genvar t = 0; t < NT; t++) begin : g_train
    logic [NB-1:0]   tm, tl, tu;
    logic [3*NB-1:0] tc;
    assign tm = r_tm [NB*t +: NB];
    assign tl = r_tlo[NB*t +: NB];
    assign tu = r_tu [NB*t +: NB];
    assign tc = r_tc [3*NB*t +: 3*NB];
    always_comb begin
      uh[t] = 1'b0;  uu[t] = 1'b0;  uc[t] = 3'd0;
      for (int h = 0; h < NB; h++)
        if (u_pc[OW:2] == (OW-1)'(h)) begin
          uh[t] = tm[h] && tl[h] == u_pc[1];
          uu[t] = tu[h];
          uc[t] = tc[3*h +: 3];
        end
    end
    assign ud[t]     = uc[t][2];
  end
  always_comb begin
    prov = '0; longer = '1;
    pd = ub[1]; ad = ub[1];
    for (int t = 0; t < NT; t++)
      if (uh[t]) begin
        prov = '0;  prov[t] = 1'b1;
        ad    = pd;    pd   = ud[t];
        for (int j = 0; j <= t; j++) longer[j] = 1'b0;
      end
  end

  // A new entry: in the first longer table where nothing useful is in the way; one time in
  // four not in the very first one
  logic          u_dir, want, skip;
  logic [NT-1:0] free, pick;
  logic [7:0]    rnd;
  assign u_dir = u_know && u_br;
  assign want  = u_dir && r_lk && u_match != 2'b00 && pd != u_tk;
  assign skip  = (rnd[1:0] == 2'b00);
  always_comb begin
    free = longer & ~uu;
    pick = '0;
    for (int t = NT - 1; t >= 0; t--)
      if (free[t] && !(skip && t < NT - 1 && (t == 0 ? longer[0] : longer[t] && !longer[t-1]))) begin
        pick = '0;  pick[t] = 1'b1;
      end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)     rnd <= 8'h1;
    else if (u_dir) rnd <= {rnd[6:0], rnd[7] ^ rnd[5] ^ rnd[4] ^ rnd[3]};
  end

  always_comb begin
    tw_uv = (pd == u_tk);
    for (int t = 0; t < NT; t++) begin
      tw_en[t] = u_dir && (prov[t] || (want && pick[t]));
      tw_c[t]  = !prov[t] ? (u_tk ? 3'd4 : 3'd3) :                    // new: weakly
                 u_tk     ? ((uc[t] == 3'd7) ? uc[t] : uc[t] + 3'd1)
                          : ((uc[t] == 3'd0) ? uc[t] : uc[t] - 3'd1);
      // (useful or not: seen where the two differ. Cleared in a new entry, and in all that were in the way)
      tw_u[t]  = u_dir && ((prov[t] && pd != ad) || (want && (pick[t] || (pick == '0 && longer[t]))));
    end
    for (int o = 0; o < NP; o++) bim_we[o] = u_dir && (u_pc[OW:1] == OW'(o));
    bim_new = u_tk ? ((ub == 2'b11) ? ub : ub + 2'b01) : ((ub == 2'b00) ? ub : ub - 2'b01);
  end

  // Indirect targets: a wrong one goes once its confidence is used up
  logic i_v, i_good;
  assign i_v    = u_v && u_ind && r_lk;
  assign i_good = r_ih && !u_miss;
  assign iw_en  = i_v && !i_good && r_ic == 2'd0;
  assign iw_c   = i_v;
  assign iw_cv  = i_good ? ((r_ic == 2'd3) ? r_ic : r_ic + 2'd1) : ((r_ic == 2'd0) ? r_ic : r_ic - 2'd1);

endmodule
