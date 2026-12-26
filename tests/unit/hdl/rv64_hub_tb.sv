// rv64_hub_tb.sv - the hub with the real rv64_l2 and the simulated memory behind it. Same ports as rv64_hub, so that tb_hub.py
// can watch what passes between hub and L2; its m_* inputs aren't used, `x_*` tells what the L2 answers.
// The L2 has 4-bit IDs: enough here, as the test uses no ID 11 (15, the uncached read, takes its place).

module rv64_hub_tb #(
  parameter int L2_KB = 4
)(
  input  logic              clk, rst_n,
  input  logic [1:0]        s_arvalid,
  output logic [1:0]        s_arready,
  input  logic [1:0][31:0]  s_araddr,
  input  logic [1:0][7:0]   s_arlen,
  input  logic [1:0][3:0]   s_arid,
  input  logic [1:0][2:0]   s_arkind,
  input  logic [1:0][1:0]   s_arway,
  output logic [1:0]        s_rvalid,
  output logic [3:0]        s_rid,
  output logic [63:0]       s_rdata,
  output logic              s_rlast, s_rexcl,
  input  logic [1:0]        s_rready,
  output logic [1:0]        s_ownvalid, s_ownid,
  input  logic [1:0][31:0]  s_awaddr,
  input  logic [1:0][7:0]   s_awlen,
  input  logic [1:0]        s_awvalid,
  output logic [1:0]        s_awready,
  input  logic [1:0][63:0]  s_wdata,
  input  logic [1:0][7:0]   s_wstrb,
  input  logic [1:0]        s_wlast, s_wvalid,
  output logic [1:0]        s_wready, s_bvalid,
  input  logic [1:0]        s_bready,
  output logic [1:0]        p_valid,
  input  logic [1:0]        p_ready,
  output logic [1:0][26:0]  p_line,
  output logic [1:0]        p_take,
  output logic [1:0][3:0]   p_id,
  input  logic [1:0]        a_valid,
  input  logic [1:0][3:0]   a_id,
  input  logic [1:0]        a_kept,
  output logic              m_arvalid, m_awvalid, m_wvalid, m_wlast,
  input  logic              m_arready, m_awready, m_wready, m_rvalid, m_rlast, m_bvalid,
  output logic [31:0]       m_araddr, m_awaddr,
  output logic [7:0]        m_arlen, m_awlen, m_wstrb,
  output logic [4:0]        m_arid,
  output logic              m_arkill,
  output logic [63:0]       m_wdata,
  input  logic [4:0]        m_rid,
  input  logic [63:0]       m_rdata,
  output logic              x_arready, x_awready, x_wready
);

  logic [31:0] y_awaddr, y_araddr;
  logic [63:0] x_rdata, y_wdata, y_rdata;
  logic [7:0]  y_awlen, y_arlen, y_wstrb;
  logic [3:0]  x_rid, y_arid, y_rid;
  logic        x_rvalid, x_rready, x_rlast, x_bvalid, x_bready;
  logic        y_awvalid, y_awready, y_wlast, y_wvalid, y_wready, y_bvalid, y_bready, y_arvalid, y_arready, y_rvalid, y_rready, y_rlast;
  logic [1:0]  bresp, rresp, y_bresp, y_rresp;

  rv64_hub u_hub (
    .m_arready (x_arready), .m_awready (x_awready), .m_wready (x_wready),
    .m_rvalid (x_rvalid), .m_rready (x_rready), .m_rid ({x_rid[3:2], (x_rid[2:0] == 3'b111), x_rid[1:0]}), .m_rdata (x_rdata), .m_rlast (x_rlast),
    .m_bvalid (x_bvalid), .m_bready (x_bready), .*
  );

  rv64_l2 #(.KB (L2_KB)) u_l2 (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (m_awaddr), .s_awlen (m_awlen), .s_awvalid (m_awvalid), .s_awready (x_awready),
    .s_wdata (m_wdata), .s_wstrb (m_wstrb), .s_wlast (m_wlast), .s_wvalid (m_wvalid), .s_wready (x_wready),
    .s_bresp (bresp), .s_bvalid (x_bvalid), .s_bready (x_bready),
    .s_arid ({m_arid[4:3], m_arid[1:0]}), .s_arkill (m_arkill), .s_araddr (m_araddr), .s_arlen (m_arlen), .s_arvalid (m_arvalid), .s_arready (x_arready),
    .s_rid (x_rid), .s_rdata (x_rdata), .s_rresp (rresp), .s_rlast (x_rlast), .s_rvalid (x_rvalid), .s_rready (x_rready),
    .m_awaddr (y_awaddr), .m_awlen (y_awlen), .m_awvalid (y_awvalid), .m_awready (y_awready),
    .m_wdata (y_wdata), .m_wstrb (y_wstrb), .m_wlast (y_wlast), .m_wvalid (y_wvalid), .m_wready (y_wready),
    .m_bvalid (y_bvalid), .m_bready (y_bready),
    .m_arid (y_arid), .m_araddr (y_araddr), .m_arlen (y_arlen), .m_arvalid (y_arvalid), .m_arready (y_arready),
    .m_rid (y_rid), .m_rdata (y_rdata), .m_rvalid (y_rvalid), .m_rready (y_rready)
  );

  rv64_axi_mem_sim u_mem (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (y_awaddr), .s_awlen (y_awlen), .s_awvalid (y_awvalid), .s_awready (y_awready),
    .s_wdata (y_wdata), .s_wstrb (y_wstrb), .s_wlast (y_wlast), .s_wvalid (y_wvalid), .s_wready (y_wready),
    .s_bresp (y_bresp), .s_bvalid (y_bvalid), .s_bready (y_bready),
    .s_arid (y_arid), .s_araddr (y_araddr), .s_arlen (y_arlen), .s_arvalid (y_arvalid), .s_arready (y_arready),
    .s_rid (y_rid), .s_rdata (y_rdata), .s_rresp (y_rresp), .s_rlast (y_rlast), .s_rvalid (y_rvalid), .s_rready (y_rready)
  );

  rv64_axi_check u_check (
    .clk (clk), .rst_n (rst_n),
    .awaddr (m_awaddr), .awlen (m_awlen), .awsize (3'd3), .awvalid (m_awvalid), .awready (x_awready),
    .wdata (m_wdata), .wstrb (m_wstrb), .wlast (m_wlast), .wvalid (m_wvalid), .wready (x_wready),
    .bvalid (x_bvalid), .bready (x_bready),
    .arid ({m_arid[4:3], m_arid[1:0]}), .araddr (m_araddr), .arlen (m_arlen), .arsize (3'd3), .arvalid (1'b0), .arready (1'b0),    // (reads: some are called back, which AXI doesn't know)
    .rid (x_rid), .rlast (x_rlast), .rvalid (1'b0), .rready (1'b0)
  );

endmodule
