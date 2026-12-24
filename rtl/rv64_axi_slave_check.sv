// rv64_axi_slave_check.sv - AXI4 rules a slave must keep (simulation only)
//
// The other half of rv64_axi_check, for slaves of ours that somebody else's master uses. One ID, so
// everything is answered in order. Up to 16 bursts of each kind in flight.

module rv64_axi_slave_check #(
  parameter int W = 64
)(
  input logic         clk,
  input logic         rst_n,
  input logic         awvalid,
  input logic         awready,
  input logic         wlast,
  input logic         wvalid,
  input logic         wready,
  input logic         bvalid,
  input logic         bready,
  input logic [7:0]   arlen,
  input logic         arvalid,
  input logic         arready,
  input logic [W-1:0] rdata,
  input logic         rlast,
  input logic         rvalid,
  input logic         rready
);

  logic         b_wait, r_wait, rlast_q;
  logic [W-1:0] rdata_q;
  logic [3:0]   aw_n, w_n, b_n, ar_n, r_n;
  logic [7:0]   len [16];
  logic [7:0]   beats;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      b_wait <= 1'b0;  r_wait <= 1'b0;  rlast_q <= 1'b0;  rdata_q <= '0;
      aw_n <= '0;  w_n <= '0;  b_n <= '0;  ar_n <= '0;  r_n <= '0;  beats <= '0;
      for (int i = 0; i < 16; i++) len[i] <= '0;
    end else begin
      b_wait <= bvalid && !bready;
      r_wait <= rvalid && !rready;  rlast_q <= rlast;  rdata_q <= rdata;
      if (b_wait && !bvalid) $fatal(1, "AXI slave: BVALID taken back");
      if (r_wait && (!rvalid || rdata != rdata_q || rlast != rlast_q)) $fatal(1, "AXI slave: R changed before RREADY");
      if (bvalid && (b_n == aw_n || b_n == w_n)) $fatal(1, "AXI slave: response before the write");
      if (rvalid && r_n == ar_n) $fatal(1, "AXI slave: data without a read");
      if (rvalid && rlast != (beats == len[r_n])) $fatal(1, "AXI slave: RLAST in the wrong place");
      if (awvalid && awready) aw_n <= aw_n + 4'd1;
      if (wvalid && wready && wlast) w_n <= w_n + 4'd1;
      if (bvalid && bready) b_n <= b_n + 4'd1;
      if (arvalid && arready) begin len[ar_n] <= arlen; ar_n <= ar_n + 4'd1; end
      if (rvalid && rready) begin
        beats <= rlast ? 8'd0 : beats + 8'd1;
        if (rlast) r_n <= r_n + 4'd1;
      end
    end
  end

endmodule
