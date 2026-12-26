// rv64_clint.sv - core-local interruptor (SiFive-compatible layout)
//
//   base + 0x0000 + 4*h  msip       bit 0 = machine software interrupt pending, hart h
//   base + 0x4000 + 8*h  mtimecmp   64-bit (reset: all ones = never)
//   base + 0xBFF8  mtime      64-bit (read/write)
// Registers are accessed as doublewords; byte enables allow 32-bit halves.
//
// mtime counts every TICK_DIV cycles (default: every cycle).
// Timer interrupt: mtip = (mtime >= mtimecmp).

module rv64_clint #(
  parameter int TICK_DIV = 1,
  parameter int HARTS    = 1
)(
  input  logic        clk,
  input  logic        rst_n,

  input  logic        sel,          // access targets the CLINT region
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [15:0] addr,         // offset within the region ([2:0] = 0)
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        we,
  input  logic [7:0]  be,
  input  logic [63:0] wdata,
  output logic [63:0] rdata,

  output logic [63:0] mtime,
  output logic [HARTS-1:0] msip,
  output logic [HARTS-1:0] mtip
);

  logic [HARTS-1:0][63:0] mtimecmp;
  logic [HARTS-1:0]       msip_r;
  logic        tick;

  // Optional prescaler
  generate
    if (TICK_DIV <= 1) begin : g_tick
      assign tick = 1'b1;
    end else begin : g_prescale
      logic [$clog2(TICK_DIV)-1:0] div_cnt;
      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                                  div_cnt <= '0;
        else if (div_cnt == $clog2(TICK_DIV)'(TICK_DIV - 1)) div_cnt <= '0;
        else                                         div_cnt <= div_cnt + 1'b1;
      end
      assign tick = (div_cnt == '0);
    end
  endgenerate

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] nw,
                                        input logic [7:0] m);
    for (int i = 0; i < 8; i++) merge[8*i +: 8] = m[i] ? nw[8*i +: 8] : old[8*i +: 8];
  endfunction

  logic wr;
  assign wr = sel && we;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mtime    <= 64'b0;
      mtimecmp <= '1;
      msip_r   <= '0;
    end else begin
      if (tick) mtime <= mtime + 64'd1;
      if (wr) begin
        for (int h = 0; h < HARTS; h++) begin
          if (addr[15:3] == 13'(h / 2) && be[h % 2 * 4]) msip_r[h] <= wdata[h % 2 * 32];
          if (addr[15:3] == 13'h0800 + 13'(h))           mtimecmp[h] <= merge(mtimecmp[h], wdata, be);
        end
        if (addr[15:3] == 13'h17FF) mtime <= merge(mtime, wdata, be);
      end
    end
  end

  always_comb begin
    rdata = (addr[15:3] == 13'h17FF) ? mtime : 64'b0;
    for (int h = 0; h < HARTS; h++) begin
      if (addr[15:3] == 13'(h / 2))        rdata[h % 2 * 32] = msip_r[h];
      if (addr[15:3] == 13'h0800 + 13'(h)) rdata = mtimecmp[h];
    end
  end

  assign msip = msip_r;
  for (genvar h = 0; h < HARTS; h++) begin : g_mtip
    assign mtip[h] = (mtime >= mtimecmp[h]);
  end

endmodule
