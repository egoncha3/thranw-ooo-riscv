// rv64_icache.sv - instruction cache: 16 or 32 KiB, 4-way, 32-byte lines, pseudo-LRU,
//                   MSHRS refills in flight, prefetch of next lines and jump targets
//
// Virtually indexed, physically tagged: the set and the 8-byte block within
// the line come from untranslated address bits (the page offset, as long as a way is
// 4 KiB), the tag compare uses the physical address. Without an MMU,
// or with translation off, both are the same address.
//
// With 256 sets a way is 8 KiB, and one bit of the set comes from the virtual page number: the
// line's `side`. A line may then be there twice, once on each side. That is harmless: nobody writes to it, and
// `invalidate` clears both. But everything that names a line to find its set has to carry the side:
// refills, prefetches (the next lines of a page are on the same side), the jump table. Lines are
// {side, address [31:5]} below; the side is 0 with fewer sets.
//
// Lookup is combinational and returns one aligned fetch block of FB bytes (8 or 16). Each
// way is a doubleword-wide array (one row per {set, doubleword}), or two of them for even and
// odd doublewords, so the arrays map to distributed RAM.
//
// On a miss while `fetch_req` is high, the cache refills the line with a
// 4-beat burst; beats are written as they arrive, and a block can be fetched
// from the next cycle on. A refill always completes (even if fetch was
// redirected meanwhile); fetch simply looks up again. The victim stays
// usable until the first beat overwrites it. Two refills are never in the
// same set, so they can't pick the same way.
//
// Prefetch: after every lookup, the cache looks for the PREFETCH lines that
// follow (in the same page: the next page's address is unknown) and refills
// what is missing. Registers separate this from the lookup. A prefetch goes
// before a miss found in the same cycle: that decision is ready earlier.
//
// Jump prefetch: jumps lead to lines the above can't know. For each miss, a table
// (one block RAM) keeps the missing line under the line looked up JUMP_BACK lines
// earlier. When that one comes by again, the table's line is refilled, if it isn't
// there: in time, as a refill takes about as long as the lines in between. It is a line
// that fetch was once allowed to read, so always cacheable RAM. All of this
// starts from registers, two cycles after the lookup.
//
// `invalidate` (FENCE.I) clears every valid bit once no refill is in flight;
// `inv_busy` is high until it has been applied. Fetch asks for nothing meanwhile
// (so a lookup needn't check it), and no prefetch starts.

module rv64_icache #(
  parameter int SETS     = 128,                  // 64, 128 or 256: 128 sets x 4 ways x 32 B = 16 KiB
  parameter int WAYS     = 4,                    // 2 or 4
  parameter int MSHRS    = 4,                    // refills in flight (2..4)
  parameter int PREFETCH = 2,                    // lines ahead (0..3; 0: none)
  parameter int JUMP_ENTRIES = 1024,             // jump prefetch: table entries (0: none)
  parameter int JUMP_BACK    = 4,                // ... and lines between trigger and miss (>= 2)
  parameter int FB       = 8,                    // bytes per lookup: 8 or 16
  parameter int PAGES    = 1,                    // candidates for the page (below)
  parameter int MW       = $clog2(MSHRS)         // (derived)
)(
  input  logic         clk,
  input  logic         rst_n,

  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [12:0]  vidx,                   // virtual address bits
  input  logic [31:0]  paddr,                  // physical address (tag, refill)
  /* verilator lint_on UNUSEDSIGNAL */
  // The page once more, for the tag compare: PAGES candidates, and which of them it is (one-hot; none: no hit).
  // Compared before that is known, so the I-TLB's match and the compare take place at the same time
  input  logic [PAGES-1:0]    pg_sel,
  input  logic [PAGES*20-1:0] pg_cand,
  input  logic         fetch_req,
  output logic         hit,
  output logic [8*FB-1:0] blk,                 // the aligned block that holds paddr

  input  logic         invalidate,
  output logic         inv_busy,
  output logic         miss_event,             // a refill starts that fetch waits for

  // BIU client: line reads, one per MSHR
  output logic [MSHRS-1:0]       bus_req,
  output logic [MSHRS-1:0][31:0] bus_addr,
  input  logic [MSHRS-1:0]       bus_sent,     // address accepted
  input  logic                   bus_rvalid,   // a beat for MSHR bus_rid
  input  logic [MW-1:0]          bus_rid,
  input  logic [1:0]             bus_rbeat,
  input  logic [63:0]            bus_rdata
);

  localparam int IW = $clog2(SETS);
  localparam int PI = (IW > 7) ? 7 : IW;          // index bits from the page offset
  localparam int TW = 32 - 5 - PI;
  localparam int LW = 28;                         // a line: {side, address [31:5]}

  function automatic logic [WAYS-1:0] lowest(input logic [WAYS-1:0] x);
    lowest = x & (~x + 1'b1);
  endfunction

  // ---------------------------------------------------------------- state
  logic [MSHRS-1:0]           m_v, m_sent;
  logic [MSHRS-1:0][LW-1:0]   m_line;
  logic [MSHRS-1:0][WAYS-1:0] m_way;             // one-hot
  logic [MSHRS-1:0][3:0]      m_got;             // blocks already written
  logic                       inv_pending;

  // Prefetch candidate, and where it comes from: the lines after `pf_base`, the line
  // looked up last, or a jump target
  logic                       pf_v;
  logic [LW-1:0]              pf_line, pf_base;
  logic [2:0]                 pf_n;              // next of the lines after it (0: no lookup yet)
  logic                       jp_v;              // a jump target waits to be the candidate
  logic [LW-1:0]              jp_line;

  // --------------------------------------------------------------- lookup
  logic [LW-1:0]         line;
  logic                  side;
  logic [IW-1:0]         idx, pf_idx, f_idx;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [LW-1:0]         f_line;                 // the refill whose beat arrives
  /* verilator lint_on UNUSEDSIGNAL */
  logic [WAYS-1:0]       f_way;
  logic [WAYS-1:0]       h, v, pf_h, pf_vl, sel;
  logic [WAYS*8*FB-1:0]  d;
  assign side   = (IW > 7) && vidx[12];
  assign line   = {side, paddr[31:5]};
  if (IW > 7) begin : g_sides
    assign idx    = vidx[12:5];
    assign pf_idx = {pf_line[LW-1], pf_line[6:0]};
    assign f_idx  = {f_line[LW-1],  f_line[6:0]};
  end else begin : g_page
    assign idx    = vidx[IW+4:5];
    assign pf_idx = pf_line[IW-1:0];
    assign f_idx  = f_line[IW-1:0];
  end
  always_comb begin                              // (an index into 28-bit elements would be a multiplication)
    f_line = '0;
    for (int i = 0; i < MSHRS; i++) if (bus_rid == MW'(i)) f_line = m_line[i];
  end
  assign f_way  = m_way[bus_rid];

  logic [PAGES-1:0][LW-1:0] c_line;                // the line looked up, for each candidate
  for (genvar e = 0; e < PAGES; e++) begin : g_cand
    assign c_line[e] = {side, pg_cand[20*e +: 20], vidx[11:5]};
  end

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic [PAGES-1:0] ceq;
    logic [TW-1:0]   tag [SETS];
    logic [SETS-1:0] valid;
    initial for (int i = 0; i < SETS; i++) tag[i] = '0;
    assign v[w]     = valid[idx];
    for (genvar e = 0; e < PAGES; e++) begin : g_c
      assign ceq[e] = (tag[idx] == c_line[e][26:PI]);
    end
    assign h[w]     = valid[idx] && (ceq & pg_sel) != '0;
    assign pf_vl[w] = valid[pf_idx];
    assign pf_h[w]  = valid[pf_idx] && (tag[pf_idx] == pf_line[26:PI]);

    always_ff @(posedge clk) begin               // no reset: distributed RAM
      if (bus_rvalid && f_way[w]) begin
        tag[f_idx] <= f_line[26:PI];
      end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n)                           valid <= '0;
      else if (inv_pending && m_v == '0)    valid <= '0;
      else if (bus_rvalid && f_way[w])      valid[f_idx] <= (bus_rbeat == 2'd3);
    end

    if (FB == 8) begin : g_one
      logic [63:0] dat [4*SETS];
      initial for (int i = 0; i < 4 * SETS; i++) dat[i] = '0;
      always_ff @(posedge clk) if (bus_rvalid && f_way[w]) dat[{f_idx, bus_rbeat}] <= bus_rdata;
      assign d[64*w +: 64] = dat[{idx, vidx[4:3]}];
    end else begin : g_two
      for (genvar b = 0; b < 2; b++) begin : g_bank
        logic [63:0] dat [2*SETS];
        initial for (int i = 0; i < 2 * SETS; i++) dat[i] = '0;
        always_ff @(posedge clk)
          if (bus_rvalid && f_way[w] && bus_rbeat[0] == 1'(b)) dat[{f_idx, bus_rbeat[1]}] <= bus_rdata;
        assign d[64*(2*w+b) +: 64] = dat[{idx, vidx[4]}];
      end
    end
  end

  // Refills in flight: the line looked up, the candidate, and their sets
  logic [MSHRS-1:0][IW-1:0] m_idx;
  logic [MSHRS-1:0] m_hit, m_early, m_same, pf_mh, pf_same;
  for (genvar g = 0; g < MSHRS; g++) begin : g_m
    logic [3:0] got;
    logic [PAGES-1:0] ceq;
    for (genvar e = 0; e < PAGES; e++) begin : g_c
      assign ceq[e] = (m_line[g] == c_line[e]);
    end
    assign got         = m_got[g];
    assign m_hit[g]    = m_v[g] && (ceq & pg_sel) != '0;
    // (beats come in order: with the odd doubleword of 16 bytes the even one is there, too)
    assign m_early[g]  = m_hit[g] && got[(FB == 8) ? vidx[4:3] : {vidx[4], 1'b1}];
    if (IW > 7) begin : g_s assign m_idx[g] = {m_line[g][LW-1], m_line[g][6:0]}; end
    else        begin : g_p assign m_idx[g] = m_line[g][IW-1:0]; end
    assign m_same[g]   = m_v[g] && (m_idx[g] == idx);
    assign pf_mh[g]    = m_v[g] && (m_line[g] == pf_line);
    assign pf_same[g]  = m_v[g] && (m_idx[g] == pf_idx);
    assign bus_req[g]  = m_v[g] && !m_sent[g];
    assign bus_addr[g] = {m_line[g][26:0], 5'b0};
  end

  // A line in flight isn't valid, so at most one bit of `sel` is set
  always_comb begin
    sel = h;
    for (int k = 0; k < MSHRS; k++) if (m_hit[k]) sel = sel | m_way[k];
    blk = '0;
    for (int w = 0; w < WAYS; w++) if (sel[w]) blk = blk | d[8*FB*w +: 8*FB];
  end
  assign inv_busy = inv_pending || invalidate;
  assign hit      = (h != '0 || m_early != '0);

  // --------------------------------------------------------------- refill
  logic            start, pf_go, pf_there, pf_next, free_v;
  logic            look;                         // a new line is looked up
  logic [7:0]      pf_seq;                       // place in the page of line pf_n (bit 7: in the next page)
  logic [MW-1:0]   free_id;
  logic [WAYS-1:0] lru, pf_lru, vic, pf_vic;
  always_comb begin
    free_v = 1'b0;  free_id = '0;
    for (int k = MSHRS - 1; k >= 0; k--)
      if (!m_v[k]) begin free_v = 1'b1; free_id = MW'(k); end
  end
  assign vic        = (v     != '1) ? lowest(~v)     : lru;
  assign pf_vic     = (pf_vl != '1) ? lowest(~pf_vl) : pf_lru;
  assign pf_there   = (pf_h != '0) || (pf_mh != '0);
  assign pf_go      = pf_v && !pf_there && free_v && pf_same == '0 && !inv_busy;
  assign start      = fetch_req && h == '0 && free_v && m_same == '0 && !pf_go;
  assign miss_event = start;
  assign look       = fetch_req && (line != pf_base || pf_n == '0);
  assign pf_next    = !pf_v || pf_there || pf_go;  // done with the candidate
  assign pf_seq     = {1'b0, pf_base[6:0]} + {5'b0, pf_n};

  rv64_plru #(.SETS(SETS), .WAYS(WAYS), .R(2), .T(2)) u_lru (
    .clk (clk), .rst_n (rst_n),
    .r_idx ({pf_idx, idx}), .r_way ({pf_lru, lru}),
    .t_en  ({fetch_req && hit, bus_rvalid && bus_rbeat == 2'd0}),
    .t_idx ({idx, f_idx}), .t_way ({sel, f_way})
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m_v         <= '0;
      m_sent      <= '0;
      m_line      <= '0;
      m_way       <= '0;
      m_got       <= '0;
      inv_pending <= 1'b0;
      pf_v        <= 1'b0;
      pf_line     <= '0;
      pf_base     <= '0;
      pf_n        <= '0;
    end else begin
      if (invalidate)                      inv_pending <= 1'b1;
      else if (inv_pending && m_v == '0)   inv_pending <= 1'b0;

      // (`start` is late: a free entry always takes the address)
      for (int k = 0; k < MSHRS; k++) begin
        if (!m_v[k]) begin
          m_line[k] <= pf_go ? pf_line : line;
          m_way[k]  <= pf_go ? pf_vic : vic;
          m_sent[k] <= 1'b0;
          m_got[k]  <= '0;
          if ((start || pf_go) && free_id == MW'(k)) m_v[k] <= 1'b1;
        end else begin
          if (bus_sent[k]) m_sent[k] <= 1'b1;
          if (bus_rvalid && bus_rid == MW'(k)) begin
            m_got[k] <= {bus_rbeat == 2'd3, bus_rbeat >= 2'd2, bus_rbeat >= 2'd1, 1'b1};
            if (bus_rbeat == 2'd3) m_v[k] <= 1'b0;
          end
        end
      end

      if (look) begin
        pf_base <= line;
        pf_line <= {line[LW-1:7], line[6:0] + 7'd1};
        pf_v    <= (PREFETCH != 0) && line[6:0] != '1;
        pf_n    <= 3'd2;
      end else if (pf_next) begin
        pf_v    <= 1'b0;
        if (jp_v) begin
          pf_v    <= 1'b1;
          pf_line <= jp_line;
        end else if (pf_n != '0 && pf_n <= 3'(PREFETCH) && !pf_seq[7]) begin
          pf_v    <= 1'b1;
          pf_line <= {pf_base[LW-1:7], pf_seq[6:0]};
          pf_n    <= pf_n + 3'd1;
        end
      end
    end
  end

  // -------------------------------------------------------- jump prefetch
  if (JUMP_ENTRIES != 0) begin : g_jump
    localparam int JW = $clog2(JUMP_ENTRIES);
    localparam int JL = (IW > 7) ? 28 : 27;      // a line: the side only if there are two
    localparam int JT = 35 - JL;                 // tag bits (a wrong match only costs a refill); 36 bits are a block RAM's width
    // {valid, tag, line}. (No no_rw_check: a mixture of two lines might not be in RAM, and is never to be fetched)
    logic [JT+JL:0] tab [JUMP_ENTRIES];
    logic [JL*(JUMP_BACK+1)-1:0] past;           // the last lines looked up, the newest in the lowest bits
    /* verilator lint_off UNUSEDSIGNAL */
    logic [JL-1:0]           src;                // (the side isn't part of the index)
    /* verilator lint_on UNUSEDSIGNAL */
    logic [JW-1:0]           r_i, s_i, w_i;
    logic [JT-1:0]           r_t, r_tq, s_t;
    logic [JT+JL:0]          rd, w_d;
    logic                    look_q, look_q2, miss_q, miss_q2, w_v;
    initial begin
      for (int i = 0; i < JUMP_ENTRIES; i++) tab[i] = '0;
      past = '0;
    end
    assign src = past[JL*JUMP_BACK +: JL];
    assign r_i = pf_base[JW-1:0] ^ pf_base[2*JW-1:JW];
    assign s_i = src[JW-1:0]     ^ src[2*JW-1:JW];
    assign r_t = pf_base[18 -: JT] ^ pf_base[26 -: JT];
    assign s_t = src[18 -: JT]     ^ src[26 -: JT];

    always_ff @(posedge clk) begin
      if (look_q) past <= {past[JL*JUMP_BACK-1:0], pf_base[JL-1:0]};
      rd   <= tab[r_i];
      r_tq <= r_t;
      w_i  <= s_i;
      w_d  <= {1'b1, s_t, past[JL-1:0]};         // (`past` has the missing line two cycles after `start`)
      if (w_v) tab[w_i] <= w_d;
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        look_q  <= 1'b0;
        look_q2 <= 1'b0;
        miss_q  <= 1'b0;
        miss_q2 <= 1'b0;
        w_v     <= 1'b0;
        jp_v    <= 1'b0;
        jp_line <= '0;
      end else begin
        look_q  <= look;
        look_q2 <= look_q;
        miss_q  <= start;
        miss_q2 <= miss_q;
        w_v     <= miss_q2;
        if (look_q2 && rd[JT+JL] && rd[JL +: JT] == r_tq) begin
          jp_v    <= 1'b1;
          jp_line <= LW'(rd[JL-1:0]);
        end else if (pf_next && !look) begin
          jp_v    <= 1'b0;
        end
      end
    end
  end else begin : g_no_jump
    assign jp_v    = 1'b0;
    assign jp_line = '0;
  end

endmodule
