// rv64_icache.sv - instruction cache: 4 KiB, 2-way, 32-byte lines, LRU
//
// Virtually indexed, physically tagged: the set and the 8-byte block within
// the line come from untranslated address bits (a way is 2 KiB, inside the
// 4 KiB page offset), the tag compare uses the physical address. Without an
// MMU, or with translation off, both are the same address.
//
// Lookup is combinational and returns one aligned 8-byte fetch block. Each
// way is a doubleword-wide array (one row per {set, block}), so the arrays
// map to distributed RAM.
//
// On a miss while `fetch_req` is high, the cache refills the line with a
// 4-beat burst; beats are written as they arrive. A refill always completes
// (even if fetch was redirected meanwhile); fetch simply looks up again.
//
// `invalidate` (FENCE.I) clears every valid bit once no refill is in flight;
// `inv_busy` is high until it has been applied.

module rv64_icache #(
  parameter int SETS = 64                       // 64 sets x 2 ways x 32 B = 4 KiB
)(
  input  logic         clk,
  input  logic         rst_n,

  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [11:0]  vidx,                   // untranslated address bits
  input  logic [31:0]  paddr,                  // physical address (tag, refill)
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic         fetch_req,
  output logic         hit,
  output logic [63:0]  blk,                    // the 8-byte block at paddr[31:3]

  input  logic         invalidate,
  output logic         inv_busy,
  output logic         miss_event,             // pulses when a refill starts

  // BIU client
  output logic         bus_req,
  output logic [31:0]  bus_addr,
  input  logic         bus_rvalid,
  input  logic [1:0]   bus_rbeat,
  input  logic [63:0]  bus_rdata,
  input  logic         bus_ack
);

  localparam int IW = $clog2(SETS);
  localparam int TW = 32 - 5 - IW;
  localparam int RW = IW + 2;                    // row: {set, block in line}

  // ---------------------------------------------------------------- arrays
  logic [TW-1:0]   tag0 [SETS];
  logic [TW-1:0]   tag1 [SETS];
  logic [63:0]     dat0 [4*SETS];
  logic [63:0]     dat1 [4*SETS];
  logic [SETS-1:0] valid0, valid1, lru;          // lru = way to replace next

  initial begin
    for (int i = 0; i < SETS; i++) begin
      tag0[i] = '0; tag1[i] = '0;
    end
    for (int i = 0; i < 4 * SETS; i++) begin
      dat0[i] = '0; dat1[i] = '0;
    end
  end

  // ---------------------------------------------------------------- lookup
  logic [IW-1:0] idx;
  logic [TW-1:0] tag, t0, t1;
  logic [RW-1:0] row;
  logic [63:0]   d0, d1;
  logic          h0, h1;

  assign idx = vidx[IW+4:5];
  assign row = vidx[IW+4:3];
  assign tag = paddr[31:IW+5];
  assign t0  = tag0[idx];
  assign t1  = tag1[idx];
  assign d0  = dat0[row];
  assign d1  = dat1[row];
  assign h0  = valid0[idx] && (t0 == tag);
  assign h1  = valid1[idx] && (t1 == tag);

  assign hit = (h0 || h1) && !inv_busy;
  assign blk = h1 ? d1 : d0;

  // ---------------------------------------------------------------- refill
  logic          refilling;
  logic [31:0]   r_addr;
  logic [IW-1:0] r_idx;
  logic          r_way;
  logic          inv_pending;
  logic [RW-1:0] r_row;

  assign r_idx    = r_addr[IW+4:5];
  assign r_row    = {r_idx, bus_rbeat};
  assign bus_req  = refilling;
  assign bus_addr = r_addr;
  assign inv_busy = inv_pending || invalidate;

  logic start;
  assign start      = fetch_req && !(h0 || h1) && !refilling && !inv_busy;
  assign miss_event = start;

  // Data / tag arrays: no reset (distributed RAM friendly)
  always_ff @(posedge clk) begin
    if (refilling && bus_rvalid) begin
      if (r_way) begin
        dat1[r_row] <= bus_rdata;
        tag1[r_idx] <= r_addr[31:IW+5];
      end else begin
        dat0[r_row] <= bus_rdata;
        tag0[r_idx] <= r_addr[31:IW+5];
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid0      <= '0;
      valid1      <= '0;
      lru         <= '0;
      refilling   <= 1'b0;
      r_addr      <= 32'b0;
      r_way       <= 1'b0;
      inv_pending <= 1'b0;
    end else begin
      if (invalidate) inv_pending <= 1'b1;

      // (`start` is late: the address is taken whenever no refill needs it)
      if (!refilling) begin
        r_addr <= {paddr[31:5], 5'b0};
        r_way  <= !valid0[idx] ? 1'b0 : (!valid1[idx] ? 1'b1 : lru[idx]);
      end
      if (start) begin
        refilling <= 1'b1;
        // the victim way is invalid until its refill completes
        if (!valid0[idx])      valid0[idx] <= 1'b0;
        else if (!valid1[idx]) valid1[idx] <= 1'b0;
        else if (lru[idx])     valid1[idx] <= 1'b0;
        else                   valid0[idx] <= 1'b0;
      end else if (refilling && bus_ack) begin
        refilling <= 1'b0;
        if (r_way) valid1[r_idx] <= 1'b1;
        else       valid0[r_idx] <= 1'b1;
        lru[r_idx] <= !r_way;
      end else if (fetch_req && (h0 || h1) && !inv_busy) begin
        lru[idx] <= h0;                          // hit way 0 -> replace way 1 next
      end

      // Apply a pending invalidation once no refill is in flight
      if (inv_pending && !refilling) begin
        valid0      <= '0;
        valid1      <= '0;
        inv_pending <= 1'b0;
      end
    end
  end

endmodule
