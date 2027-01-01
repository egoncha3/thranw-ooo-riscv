// rv64_l2_tb.sv - the second-level cache as in rv64_soc, without a core: two masters, rv64_axi_merge,
// rv64_l2, the simulated memory, and the AXI rules checked at every port. (L2_KB = 0: no cache)

module rv64_l2_tb #(
  parameter int L2_KB   = 4,
  parameter int L2_WAYS = 4,
  parameter int L2_PF   = 4,
  parameter bit L2_URAM = 1'b0
)(
  input  logic              clk,
  input  logic              rst_n,
  input  logic [1:0][31:0]  awaddr,
  input  logic [1:0][7:0]   awlen,
  input  logic [1:0]        awvalid,
  output logic [1:0]        awready,
  input  logic [1:0][63:0]  wdata,
  input  logic [1:0][7:0]   wstrb,
  input  logic [1:0]        wlast,
  input  logic [1:0]        wvalid,
  output logic [1:0]        wready,
  output logic [1:0]        bvalid,
  input  logic [1:0]        bready,
  input  logic [1:0][3:0]   arid,
  input  logic [1:0][31:0]  araddr,
  input  logic [1:0][7:0]   arlen,
  input  logic [1:0]        arvalid,
  output logic [1:0]        arready,
  output logic [3:0]        rid,
  output logic [63:0]       rdata,
  output logic              rlast,
  output logic [1:0]        rvalid,
  input  logic [1:0]        rready
);

  logic [31:0] x_awaddr, x_araddr, y_awaddr, y_araddr;
  logic [63:0] x_wdata, y_wdata, y_rdata;
  logic [7:0]  x_awlen, x_arlen, x_wstrb, y_awlen, y_arlen, y_wstrb;
  logic        x_awvalid, x_awready, x_wlast, x_wvalid, x_wready, x_bvalid, x_bready;
  logic        x_arvalid, x_arready, x_rvalid, x_rready;
  logic        y_awvalid, y_awready, y_wlast, y_wvalid, y_wready, y_bvalid, y_bready;
  logic        y_arvalid, y_arready, y_rvalid, y_rready, y_rlast;
  logic [3:0]  x_arid, y_arid, y_rid;
  logic [1:0]  bresp, rresp, y_bresp, y_rresp;

  rv64_axi_merge u_merge (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (awaddr), .s_awlen (awlen), .s_awvalid (awvalid), .s_awready (awready),
    .s_wdata (wdata), .s_wstrb (wstrb), .s_wlast (wlast), .s_wvalid (wvalid), .s_wready (wready),
    .s_bvalid (bvalid), .s_bready (bready),
    .s_arid (arid), .s_araddr (araddr), .s_arlen (arlen), .s_arvalid (arvalid), .s_arready (arready),
    .s_rvalid (rvalid), .s_rready (rready),
    .m_awaddr (x_awaddr), .m_awlen (x_awlen), .m_awvalid (x_awvalid), .m_awready (x_awready),
    .m_wdata (x_wdata), .m_wstrb (x_wstrb), .m_wlast (x_wlast), .m_wvalid (x_wvalid), .m_wready (x_wready),
    .m_bvalid (x_bvalid), .m_bready (x_bready),
    .m_arid (x_arid), .m_araddr (x_araddr), .m_arlen (x_arlen), .m_arvalid (x_arvalid), .m_arready (x_arready),
    .m_rid (rid), .m_rvalid (x_rvalid), .m_rready (x_rready)
  );

  if (L2_KB != 0) begin : g_l2
    rv64_l2 #(.KB (L2_KB), .WAYS (L2_WAYS), .PREFETCH (L2_PF), .URAM (L2_URAM)) u_l2 (
      .clk (clk), .rst_n (rst_n),
      .s_awaddr (x_awaddr), .s_awlen (x_awlen), .s_awvalid (x_awvalid), .s_awready (x_awready),
      .s_wdata (x_wdata), .s_wstrb (x_wstrb), .s_wlast (x_wlast), .s_wvalid (x_wvalid), .s_wready (x_wready),
      .s_bresp (bresp), .s_bvalid (x_bvalid), .s_bready (x_bready),
      .s_arid (x_arid), .s_arkill (1'b0), .s_araddr (x_araddr), .s_arlen (x_arlen), .s_arvalid (x_arvalid), .s_arready (x_arready),
      .s_rid (rid), .s_rdata (rdata), .s_rresp (rresp), .s_rlast (rlast), .s_rvalid (x_rvalid), .s_rready (x_rready),
      .m_awaddr (y_awaddr), .m_awlen (y_awlen), .m_awvalid (y_awvalid), .m_awready (y_awready),
      .m_wdata (y_wdata), .m_wstrb (y_wstrb), .m_wlast (y_wlast), .m_wvalid (y_wvalid), .m_wready (y_wready),
      .m_bvalid (y_bvalid), .m_bready (y_bready),
      .m_arid (y_arid), .m_araddr (y_araddr), .m_arlen (y_arlen), .m_arvalid (y_arvalid), .m_arready (y_arready),
      .m_rid (y_rid), .m_rdata (y_rdata), .m_rvalid (y_rvalid), .m_rready (y_rready)
    );
    rv64_axi_check u_check_mem (
      .clk (clk), .rst_n (rst_n),
      .awaddr (y_awaddr), .awlen (y_awlen), .awsize (3'd3), .awvalid (y_awvalid), .awready (y_awready),
      .wdata (y_wdata), .wstrb (y_wstrb), .wlast (y_wlast), .wvalid (y_wvalid), .wready (y_wready),
      .bvalid (y_bvalid), .bready (y_bready),
      .arid (y_arid), .araddr (y_araddr), .arlen (y_arlen), .arsize (3'd3), .arvalid (y_arvalid), .arready (y_arready),
      .rid (y_rid), .rlast (y_rlast), .rvalid (y_rvalid), .rready (y_rready)
    );
  end else begin : g_no_l2
    assign {y_awaddr, y_awlen, y_awvalid, y_wdata, y_wstrb, y_wlast, y_wvalid, y_bready} =
           {x_awaddr, x_awlen, x_awvalid, x_wdata, x_wstrb, x_wlast, x_wvalid, x_bready};
    assign {y_arid, y_araddr, y_arlen, y_arvalid, y_rready} = {x_arid, x_araddr, x_arlen, x_arvalid, x_rready};
    assign {x_awready, x_wready, x_bvalid, x_arready, x_rvalid} = {y_awready, y_wready, y_bvalid, y_arready, y_rvalid};
    assign {bresp, rid, rdata, rresp, rlast} = {y_bresp, y_rid, y_rdata, y_rresp, y_rlast};
  end

  rv64_axi_mem_sim u_mem (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (y_awaddr), .s_awlen (y_awlen), .s_awvalid (y_awvalid), .s_awready (y_awready),
    .s_wdata (y_wdata), .s_wstrb (y_wstrb), .s_wlast (y_wlast), .s_wvalid (y_wvalid), .s_wready (y_wready),
    .s_bresp (y_bresp), .s_bvalid (y_bvalid), .s_bready (y_bready),
    .s_arid (y_arid), .s_araddr (y_araddr), .s_arlen (y_arlen), .s_arvalid (y_arvalid), .s_arready (y_arready),
    .s_rid (y_rid), .s_rdata (y_rdata), .s_rresp (y_rresp), .s_rlast (y_rlast), .s_rvalid (y_rvalid), .s_rready (y_rready)
  );

  for (genvar g = 0; g < 2; g++) begin : g_check
    rv64_axi_check u_check (
      .clk (clk), .rst_n (rst_n),
      .awaddr (awaddr[g]), .awlen (awlen[g]), .awsize (3'd3), .awvalid (awvalid[g]), .awready (awready[g]),
      .wdata (wdata[g]), .wstrb (wstrb[g]), .wlast (wlast[g]), .wvalid (wvalid[g]), .wready (wready[g]),
      .bvalid (bvalid[g]), .bready (bready[g]),
      .arid (arid[g]), .araddr (araddr[g]), .arlen (arlen[g]), .arsize (3'd3), .arvalid (arvalid[g]), .arready (arready[g]),
      .rid (rid), .rlast (rlast), .rvalid (rvalid[g]), .rready (rready[g])
    );
  end

endmodule
