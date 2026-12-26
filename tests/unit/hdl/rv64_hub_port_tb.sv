// rv64_hub_port_tb.sv - two complete memory ports: for each core rv64_biu, rv64_axi_xbar and rv64_hub_port, then rv64_hub, rv64_l2
// with 5-bit IDs and the simulated memory. tb_hub.py's D$ models are connected to the rv64_biu's as the real ones would be.
// The m_* ports show what passes between hub and L2, as in rv64_hub_tb.

module rv64_hub_port_tb #(
  parameter int L2_KB = 4
)(
  input  logic                  clk, rst_n,
  // D$ and I$ misses, uncached read, per core
  input  logic [1:0][3:0]       d_req,
  input  logic [1:0][3:0][31:0] d_addr,
  input  logic [1:0][3:0][1:0]  d_kind,
  input  logic [1:0][3:0][3:0]  d_way,
  output logic [1:0][3:0]       d_sent,
  input  logic [1:0][3:0]       i_req,
  input  logic [1:0][3:0][31:0] i_addr,
  output logic [1:0][3:0]       i_sent,
  input  logic [1:0]            u_req,
  input  logic [1:0][31:0]      u_addr,
  output logic [1:0]            u_rvalid, d_rvalid, i_rvalid,
  output logic [1:0][1:0]       d_rid, d_rbeat, i_rid, i_rbeat,
  // writes
  input  logic [1:0]            w_req, w_burst,
  input  logic [1:0][31:0]      w_addr,
  input  logic [1:0][3:0][63:0] w_line,
  output logic [1:0]            w_sent, w_ack, aw_go,
  // hub
  output logic [1:0]            s_rvalid,
  output logic [3:0]            s_rid,
  output logic [63:0]           s_rdata,
  output logic                  s_rlast, s_rexcl,
  output logic [1:0]            s_ownvalid, s_ownid,
  output logic [1:0]            p_valid,
  input  logic [1:0]            p_ready,
  output logic [1:0][26:0]      p_line,
  output logic [1:0]            p_take,
  output logic [1:0][3:0]       p_id,
  input  logic [1:0]            a_valid,
  input  logic [1:0][3:0]       a_id,
  input  logic [1:0]            a_kept,
  output logic                  m_arvalid, m_awvalid, m_wvalid, m_wlast,
  output logic [31:0]           m_araddr, m_awaddr,
  output logic [7:0]            m_arlen, m_awlen, m_wstrb,
  output logic [4:0]            m_arid,
  output logic                  m_arkill,
  output logic [63:0]           m_wdata,
  output logic                  x_arready, x_awready, x_wready
);

  logic [1:0]       s_arvalid, s_arready, s_rready, s_awvalid, s_awready, s_wlast, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [1:0][31:0] s_araddr, s_awaddr;
  logic [1:0][7:0]  s_arlen, s_awlen, s_wstrb;
  logic [1:0][3:0]  s_arid;
  logic [1:0][2:0]  s_arkind;
  logic [1:0][1:0]  s_arway;
  logic [1:0][63:0] s_wdata;

  for (genvar c = 0; c < 2; c++) begin : g_core
    logic [31:0] awaddr, araddr;
    logic [63:0] wdata, rdata, r_data;
    logic [7:0]  awlen, arlen, wstrb, len_i;
    logic [3:0]  awid, arid, rid, awcache, arcache;
    logic [2:0]  awsize, arsize, awprot, arprot;
    logic [1:0]  awburst, arburst, bresp, rresp, w_beat;
    logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready, arvalid, arready, rlast, rvalid, rready;

    rv64_biu #(.MSHRS (4), .IMSHRS (4)) u_biu (
      .clk (clk), .rst_n (rst_n),
      .d_req (d_req[c]), .d_addr (d_addr[c]), .d_sent (d_sent[c]), .d_rvalid (d_rvalid[c]), .d_rid (d_rid[c]), .d_rbeat (d_rbeat[c]),
      .u_req (u_req[c]), .u_addr (u_addr[c]), .u_be (8'hFF), .u_rvalid (u_rvalid[c]),
      .w_req (w_req[c]), .w_burst (w_burst[c]), .w_addr (w_addr[c]), .w_strb (8'hFF), .w_beat (w_beat), .w_data (w_line[c][w_beat]),
      .w_sent (w_sent[c]), .w_ack (w_ack[c]),
      .i_req (i_req[c]), .i_addr (i_addr[c]), .i_sent (i_sent[c]), .i_rvalid (i_rvalid[c]), .i_rid (i_rid[c]), .i_rbeat (i_rbeat[c]),
      .r_data (r_data),
      .m_axi_awid (awid), .m_axi_awaddr (awaddr), .m_axi_awlen (awlen), .m_axi_awsize (awsize), .m_axi_awburst (awburst),
      .m_axi_awcache (awcache), .m_axi_awprot (awprot), .m_axi_awvalid (awvalid), .m_axi_awready (awready),
      .m_axi_wdata (wdata), .m_axi_wstrb (wstrb), .m_axi_wlast (wlast), .m_axi_wvalid (wvalid), .m_axi_wready (wready),
      .m_axi_bresp (bresp), .m_axi_bvalid (bvalid), .m_axi_bready (bready),
      .m_axi_arid (arid), .m_axi_araddr (araddr), .m_axi_arlen (arlen), .m_axi_arsize (arsize), .m_axi_arburst (arburst),
      .m_axi_arcache (arcache), .m_axi_arprot (arprot), .m_axi_arvalid (arvalid), .m_axi_arready (arready),
      .m_axi_rid (rid), .m_axi_rresp (rresp), .m_axi_rlast (rlast), .m_axi_rdata (rdata), .m_axi_rvalid (rvalid), .m_axi_rready (rready)
    );

    // Slaves 1 and 2 (CLINT, I/O) aren't there
    logic [1:0][31:0] n_awaddr, n_araddr;
    logic [1:0][7:0]  n_awlen, n_wstrb, n_arlen;
    logic [1:0][63:0] n_wdata;
    logic [1:0][3:0]  n_arid;
    logic [1:0]       n_awvalid, n_wlast, n_wvalid, n_bready, n_arvalid, n_rready;
    rv64_axi_xbar u_xbar (
      .clk (clk), .rst_n (rst_n),
      .s_awaddr (awaddr), .s_awlen (awlen), .s_awvalid (awvalid), .s_awready (awready),
      .s_wdata (wdata), .s_wstrb (wstrb), .s_wlast (wlast), .s_wvalid (wvalid), .s_wready (wready),
      .s_bresp (bresp), .s_bvalid (bvalid), .s_bready (bready),
      .s_arid (arid), .s_araddr (araddr), .s_arlen (arlen), .s_arvalid (arvalid), .s_arready (arready),
      .s_rid (rid), .s_rdata (rdata), .s_rresp (rresp), .s_rlast (rlast), .s_rvalid (rvalid), .s_rready (rready),
      .m_awaddr ({n_awaddr, s_awaddr[c]}), .m_awlen ({n_awlen, s_awlen[c]}), .m_awvalid ({n_awvalid, s_awvalid[c]}), .m_awready ({2'b0, s_awready[c]}),
      .m_wdata ({n_wdata, s_wdata[c]}), .m_wstrb ({n_wstrb, s_wstrb[c]}), .m_wlast ({n_wlast, s_wlast[c]}), .m_wvalid ({n_wvalid, s_wvalid[c]}),
      .m_wready ({2'b0, s_wready[c]}), .m_bresp ('0), .m_bvalid ({2'b0, s_bvalid[c]}), .m_bready ({n_bready, s_bready[c]}),
      .m_arid ({n_arid, s_arid[c]}), .m_araddr ({n_araddr, s_araddr[c]}), .m_arlen ({n_arlen, len_i}), .m_arvalid ({n_arvalid, s_arvalid[c]}),
      .m_arready ({2'b0, s_arready[c]}), .m_rid ({8'b0, s_rid}), .m_rdata ({128'b0, s_rdata}), .m_rresp ('0), .m_rlast ({2'b0, s_rlast}),
      .m_rvalid ({2'b0, s_rvalid[c]}), .m_rready ({n_rready, s_rready[c]})
    );
    rv64_hub_port u_port (.d_kind (d_kind[c]), .d_way (d_way[c]), .arid (s_arid[c]), .arlen_i (len_i), .arlen (s_arlen[c]),
                          .arkind (s_arkind[c]), .arway (s_arway[c]));
    assign aw_go[c] = s_awvalid[c] && s_awready[c];
    // What the biu hands on is what the hub sent
    always @(posedge clk) if (rst_n && s_rvalid[c] && (r_data != s_rdata || rid != s_rid)) $fatal(1, "core %0d: refill beat changed on its way", c);
  end

  logic [31:0] y_awaddr, y_araddr;
  logic [63:0] x_rdata, y_wdata, y_rdata;
  logic [7:0]  y_awlen, y_arlen, y_wstrb;
  logic [4:0]  x_rid;
  logic [3:0]  y_arid, y_rid;
  logic        x_rvalid, x_rready, x_rlast, x_bvalid, x_bready;
  logic        y_awvalid, y_awready, y_wlast, y_wvalid, y_wready, y_bvalid, y_bready, y_arvalid, y_arready, y_rvalid, y_rready, y_rlast;
  logic [1:0]  bresp, rresp, y_bresp, y_rresp;

  rv64_hub u_hub (
    .m_arready (x_arready), .m_awready (x_awready), .m_wready (x_wready), .m_rvalid (x_rvalid), .m_rready (x_rready), .m_rid (x_rid),
    .m_rdata (x_rdata), .m_rlast (x_rlast), .m_bvalid (x_bvalid), .m_bready (x_bready), .*
  );

  rv64_l2 #(.KB (L2_KB), .IDW (5)) u_l2 (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (m_awaddr), .s_awlen (m_awlen), .s_awvalid (m_awvalid), .s_awready (x_awready),
    .s_wdata (m_wdata), .s_wstrb (m_wstrb), .s_wlast (m_wlast), .s_wvalid (m_wvalid), .s_wready (x_wready),
    .s_bresp (bresp), .s_bvalid (x_bvalid), .s_bready (x_bready),
    .s_arid (m_arid), .s_arkill (m_arkill), .s_araddr (m_araddr), .s_arlen (m_arlen), .s_arvalid (m_arvalid), .s_arready (x_arready),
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

endmodule
