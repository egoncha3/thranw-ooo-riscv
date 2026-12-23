// rv64_plic.sv - platform-level interrupt controller (RISC-V PLIC 1.0 layout)
//
// Up to 31 level-triggered sources (source 0 doesn't exist) for one hart with two
// contexts: 0 = machine mode, 1 = supervisor mode. Registers are 32 bits wide,
// two to a doubleword:
//
//   0x00_0000 + 4*id    priority of a source (3 bits, 0 = never interrupts)
//   0x00_1000           pending, one bit per source (read only)
//   0x00_2000 + 0x80*c  enable bits of context c
//   0x20_0000 + 0x1000*c    priority threshold of context c
//   0x20_0004 + 0x1000*c    claim (read) / complete (write)
//
// Reading "claim" returns the pending enabled source with the highest priority
// (lowest number among equals), whatever the threshold, or 0. It is then no longer
// pending, and can't become so again until it is completed.

module rv64_plic #(
  parameter int SOURCES = 8                      // including 0; 2..32
)(
  input  logic               clk,
  input  logic               rst_n,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [SOURCES-1:0] src,                // [0] unused
  /* verilator lint_on UNUSEDSIGNAL */

  // Register port. A read of "claim" has side effects: `re` is one cycle per read,
  // `be` tells which half is read or written
  input  logic [21:3]        addr,
  input  logic               we,
  input  logic               re,
  input  logic [7:0]         be,
  input  logic [63:0]        wdata,
  output logic [63:0]        rdata,

  output logic               irq_m,
  output logic               irq_s
);

  logic [SOURCES-1:0][2:0]   prio;
  logic [2*SOURCES-1:0]      enable;             // context 1 in the upper half
  logic [1:0][2:0]           threshold;
  logic [SOURCES-1:0]        pending, serving;   // serving: claimed, not completed

  // ------------------------------------------------------------- decoding
  logic is_prio, is_pend, is_en, is_ctx, cx, lo_we, hi_we;
  assign is_prio = !addr[21] && (addr[20:7] == 14'h0);
  assign is_pend = !addr[21] && (addr[20:3] == 18'h200);
  assign is_en   = !addr[21] && (addr[20:8] == 13'h20) && (addr[6:3] == 4'd0);
  assign is_ctx  = addr[21] && (addr[20:13] == 8'd0) && (addr[11:3] == 9'd0);
  assign cx      = is_ctx ? addr[12] : addr[7];
  assign lo_we   = we && (be[3:0] == 4'hF);
  assign hi_we   = we && (be[7:4] == 4'hF);

  // ------------------------------------------------- best source per context
  logic [1:0][4:0] best;
  logic [1:0][2:0] best_prio;
  always_comb begin
    for (int c = 0; c < 2; c++) begin
      best[c]      = 5'd0;
      best_prio[c] = 3'd0;
      for (int i = 1; i < SOURCES; i++)
        if (pending[i] && enable[c*SOURCES+i] && prio[i] > best_prio[c]) begin
          best[c]      = 5'(i);
          best_prio[c] = prio[i];
        end
    end
  end

  logic               claim, complete;
  logic [SOURCES-1:0] en_cx;
  assign en_cx    = cx ? enable[2*SOURCES-1:SOURCES] : enable[SOURCES-1:0];
  assign claim    = re && is_ctx && be[7];
  assign complete = hi_we && is_ctx;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prio      <= '0;
      enable    <= '0;
      threshold <= '0;
      pending   <= '0;
      serving   <= '0;
      irq_m     <= 1'b0;
      irq_s     <= 1'b0;
    end else begin
      irq_m <= best_prio[0] > threshold[0];
      irq_s <= best_prio[1] > threshold[1];
      for (int i = 1; i < SOURCES; i++) begin
        if (src[i] && !serving[i]) pending[i] <= 1'b1;
        if (claim && best[cx] == 5'(i)) begin
          pending[i] <= 1'b0;
          serving[i] <= 1'b1;
        end
        // (a source that isn't enabled for this context can't be completed by it)
        if (complete && wdata[63:32] == 32'(i) && en_cx[i]) serving[i] <= 1'b0;
        if (is_prio && addr[6:3] == 4'(i / 2) && ((i % 2 == 0) ? lo_we : hi_we))
          prio[i] <= (i % 2 == 0) ? wdata[2:0] : wdata[34:32];
      end
      if (lo_we && is_en)
        for (int i = 1; i < SOURCES; i++)
          if (cx) enable[SOURCES+i] <= wdata[i];
          else    enable[i]         <= wdata[i];
      if (lo_we && is_ctx) threshold[cx] <= wdata[2:0];
    end
  end

  // ----------------------------------------------------------------- read
  always_comb begin
    rdata = 64'b0;
    if (is_prio)
      for (int i = 1; i < SOURCES; i++)
        if (addr[6:3] == 4'(i / 2)) begin
          if (i % 2 == 0) rdata[2:0]   = prio[i];
          else            rdata[34:32] = prio[i];
        end
    if (is_pend) rdata[SOURCES-1:0] = pending;
    if (is_en)   rdata[SOURCES-1:0] = en_cx;
    if (is_ctx)  rdata = {27'b0, best[cx], 29'b0, threshold[cx]};
  end

endmodule
