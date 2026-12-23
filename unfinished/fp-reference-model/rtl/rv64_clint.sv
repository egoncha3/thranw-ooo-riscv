// rv64_clint.sv - core-local interruptor (SiFive-compatible layout)
//
//   base + 0x0000  msip       bit 0 = machine software interrupt pending
//   base + 0x4000  mtimecmp   64-bit (reset: all ones = never)
//   base + 0xBFF8  mtime      64-bit (read/write)
// Registers are accessed as doublewords; byte enables allow 32-bit halves.
//
// mtime counts every TICK_DIV cycles (default: every cycle).
// Timer interrupt: mtip = (mtime >= mtimecmp).

module rv64_clint #(
  parameter int TICK_DIV = 1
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
  output logic        msip,
  output logic        mtip
);

  logic [63:0] mtimecmp;
  logic        msip_r;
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
      msip_r   <= 1'b0;
    end else begin
      if (tick) mtime <= mtime + 64'd1;
      if (wr) begin
        case ({addr[15:3], 3'b000})
          16'h0000: if (be[0]) msip_r <= wdata[0];
          16'h4000: mtimecmp <= merge(mtimecmp, wdata, be);
          16'hBFF8: mtime    <= merge(mtime,    wdata, be);
          default: ;
        endcase
      end
    end
  end

  always_comb begin
    case ({addr[15:3], 3'b000})
      16'h0000: rdata = {63'b0, msip_r};
      16'h4000: rdata = mtimecmp;
      16'hBFF8: rdata = mtime;
      default:  rdata = 64'b0;
    endcase
  end

  assign msip = msip_r;
  assign mtip = (mtime >= mtimecmp);

endmodule
