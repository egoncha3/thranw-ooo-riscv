// rv64_axi_bram.sv - synthesizable AXI4 slave on block RAM
//
// One read and one write transaction at a time, INCR bursts, byte strobes.
// The RAM has a registered read port, so it maps to BRAM (Xilinx RAMB36,
// Lattice DP16KD): each read beat takes the address one cycle ahead.
// Optional initial contents from INIT_HEX ($readmemh, one 64-bit doubleword
// per line, as tests/common/toolchain.py writes them).

module rv64_axi_bram #(
  parameter int    WORDS    = 8192,               // doublewords: 64 KiB
  parameter        INIT_HEX = ""
)(
  input  logic        clk,
  input  logic        rst_n,

  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] s_awaddr,
  input  logic [7:0]  s_awlen,
  input  logic        s_awvalid,
  output logic        s_awready,
  input  logic [63:0] s_wdata,
  input  logic [7:0]  s_wstrb,
  input  logic        s_wlast,
  input  logic        s_wvalid,
  output logic        s_wready,
  output logic [1:0]  s_bresp,
  output logic        s_bvalid,
  input  logic        s_bready,
  input  logic [3:0]  s_arid,
  input  logic [31:0] s_araddr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [7:0]  s_arlen,
  input  logic        s_arvalid,
  output logic        s_arready,
  output logic [3:0]  s_rid,
  output logic [63:0] s_rdata,
  output logic [1:0]  s_rresp,
  output logic        s_rlast,
  output logic        s_rvalid,
  input  logic        s_rready
);

  localparam int AW = $clog2(WORDS);

  logic [63:0] mem [WORDS];

  initial begin
    if (INIT_HEX != "") $readmemh(INIT_HEX, mem);
  end

  // ------------------------------------------------------------------ write
  logic          w_busy;
  logic [AW-1:0] w_idx;

  assign s_awready = !w_busy && !s_bvalid;
  assign s_wready  = w_busy;
  assign s_bresp   = 2'b00;

  always_ff @(posedge clk) begin
    if (w_busy && s_wvalid)
      for (int i = 0; i < 8; i++)
        if (s_wstrb[i]) mem[w_idx][8*i +: 8] <= s_wdata[8*i +: 8];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      w_busy   <= 1'b0;
      w_idx    <= '0;
      s_bvalid <= 1'b0;
    end else begin
      if (s_awvalid && s_awready) begin
        w_busy <= 1'b1;
        w_idx  <= s_awaddr[AW+2:3];
      end else if (w_busy && s_wvalid) begin
        w_idx <= w_idx + 1'b1;
        if (s_wlast) begin
          w_busy   <= 1'b0;
          s_bvalid <= 1'b1;
        end
      end
      if (s_bvalid && s_bready) s_bvalid <= 1'b0;
    end
  end

  // ------------------------------------------------------------------- read
  // r_idx is the address presented to the BRAM; rdata appears next cycle.
  logic          r_busy, r_have;      // transaction active / rdata register valid
  logic [AW-1:0] r_idx;
  logic [7:0]    r_left;
  logic [63:0]   rdata_q;

  // Read enable: load a doubleword when starting a burst or when a beat is taken,
  // so a stalled beat (rvalid && !rready) stays on the bus unchanged.
  logic r_en;
  assign r_en = (r_busy && !r_have) || (r_have && s_rready);

  always_ff @(posedge clk) begin
    if (r_en) rdata_q <= mem[r_idx];
  end

  assign s_arready = !r_busy;
  assign s_rvalid  = r_have;
  assign s_rdata   = rdata_q;
  assign s_rresp   = 2'b00;
  assign s_rlast   = (r_left == 8'd0);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_busy <= 1'b0;
      r_have <= 1'b0;
      r_idx  <= '0;
      r_left <= 8'd0;
      s_rid  <= 4'd0;
    end else begin
      if (s_arvalid && s_arready) begin
        r_busy <= 1'b1;
        r_idx  <= s_araddr[AW+2:3];
        r_left <= s_arlen;
        s_rid  <= s_arid;
        r_have <= 1'b0;
      end else if (r_busy && !r_have) begin
        r_have <= 1'b1;                      // rdata_q now holds mem[r_idx]
        r_idx  <= r_idx + 1'b1;              // prefetch the next beat
      end else if (r_have && s_rready) begin
        if (r_left == 8'd0) begin
          r_busy <= 1'b0;
          r_have <= 1'b0;
        end else begin
          r_left <= r_left - 8'd1;
          r_idx  <= r_idx + 1'b1;            // rdata_q gets the next doubleword now
        end
      end
    end
  end

endmodule
