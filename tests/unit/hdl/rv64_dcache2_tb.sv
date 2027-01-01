// rv64_dcache2_tb.sv - two real D$s (COH = 1), each with rv64_biu, rv64_axi_xbar and rv64_hub_port, behind them rv64_hub and the
// real L2 with 5-bit IDs, or (L2_KB = 0) the memory of tb_hub.py at the m_* ports. tb_dcache2.py plays the load/store units
// and the I$s.

module rv64_dcache2_tb #(
  parameter int L2_KB = 0
)(
  input  logic                  clk, rst_n,
  // loads, stores, special accesses, per core: see rv64_dcache
  input  logic [1:0]            ld_req, ld_miss_ok,
  input  logic [1:0][31:0]      ld_addr,
  output logic [1:0]            ld_hit, ld_wait,
  output logic [1:0][63:0]      ld_data,
  output logic [1:0][1:0]       ld_mshr,
  input  logic [1:0]            st_req, st_full, st_soon, pf_req, pf_full, hp_req,
  input  logic [1:0][31:0]      st_addr, pf_addr,
  input  logic [1:0][63:0]      st_data,
  input  logic [1:0][7:0]       st_be,
  input  logic [1:0][26:0]      hp_line,
  output logic [1:0]            st_ack, pf_done, hp_done,
  input  logic [1:0]            sp_req, sp_flush, sp_amo, sp_we, sp_amo_d, sp_soon,
  input  logic [1:0][1:0]       sp_cbo,
  input  logic [1:0][31:0]      sp_addr,
  input  logic [1:0][63:0]      sp_wdata,
  input  logic [1:0][7:0]       sp_be,
  input  logic [1:0][4:0]       sp_amo_op,
  output logic [1:0]            sp_done, sp_wrote,
  output logic [1:0][63:0]      sp_rdata, sp_new,
  output logic [1:0]            fill_valid,
  output logic [1:0][1:0]       fill_mshr, fill_beat,
  output logic [1:0][63:0]      fill_data,
  output logic [1:0]            lost_valid,
  output logic [1:0][26:0]      lost_line,
  // I$ misses
  input  logic [1:0][3:0]       i_req,
  input  logic [1:0][3:0][31:0] i_addr,
  output logic [1:0][3:0]       i_sent,
  output logic [1:0]            i_rvalid,
  output logic [1:0][1:0]       i_rid, i_rbeat,
  output logic [1:0][63:0]      r_data,
  // behind the hub
  output logic                  m_arvalid, m_awvalid, m_wvalid, m_wlast, m_arkill,
  output logic [31:0]           m_araddr, m_awaddr,
  output logic [7:0]            m_arlen, m_awlen, m_wstrb,
  output logic [4:0]            m_arid,
  output logic [63:0]           m_wdata,
  input  logic                  m_arready, m_awready, m_wready, m_rvalid, m_rlast, m_bvalid,
  input  logic [4:0]            m_rid,
  input  logic [63:0]           m_rdata
);

  logic [1:0]       s_arvalid, s_arready, s_rready, s_awvalid, s_awready, s_wlast, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [1:0][31:0] s_araddr, s_awaddr;
  logic [1:0][7:0]  s_arlen, s_awlen, s_wstrb;
  logic [1:0][3:0]  s_arid;
  logic [1:0][2:0]  s_arkind;
  logic [1:0][1:0]  s_arway;
  logic [1:0][63:0] s_wdata;
  logic [1:0]       s_rvalid, s_ownvalid, s_ownid, p_valid, p_ready, p_take, a_valid, a_kept;
  logic [3:0]       s_rid;
  logic [63:0]      s_rdata;
  logic             s_rlast, s_rexcl, x_arready, x_awready, x_wready;
  logic [1:0][26:0] p_line;
  logic [1:0][3:0]  p_id, a_id;

  for (genvar c = 0; c < 2; c++) begin : g_core
    logic [31:0] awaddr, araddr;
    logic [63:0] wdata, rdata, wr_data, ld_val;
    logic [3:0]       rd_req, rd_sent;
    logic [3:0][31:0] rd_addr;
    logic [3:0][1:0]  rd_kind;
    logic [3:0][3:0]  rd_ways;
    logic             rd_valid, ur_req, ur_valid, wr_req, wr_burst, wr_sent, wr_ack, miss_event;
    logic [1:0]       rd_id, rd_beat;
    logic [31:0]      wr_addr;
    logic [7:0]       wr_strb;

    rv64_dcache #(.MSHRS (4), .COH (1)) u_dc (
      .clk (clk), .rst_n (rst_n), .ld_req (ld_req[c]), .ld_addr (ld_addr[c]), .ld_miss_ok (ld_miss_ok[c]), .ld_f3 (3'd3), .ld_box (1'b0),
      .ld_hit (ld_hit[c]), .ld_data (ld_data[c]), .ld_val (ld_val), .ld_fw (64'b0), .ld_fwm (8'b0), .ld_wait (ld_wait[c]), .ld_mshr (ld_mshr[c]),
      .st_req (st_req[c]), .st_addr (st_addr[c]), .st_data (st_data[c]), .st_be (st_be[c]), .st_full (st_full[c]), .st_soon (st_soon[c]),
      .st_ack (st_ack[c]), .pf_req (pf_req[c]), .pf_addr (pf_addr[c]), .pf_done (pf_done[c]), .pf_full (pf_full[c]), .hp_req (hp_req[c]), .hp_line (hp_line[c]),
      .hp_done (hp_done[c]), .fill_valid (fill_valid[c]), .fill_mshr (fill_mshr[c]), .fill_beat (fill_beat[c]), .fill_data (fill_data[c]),
      .sp_req (sp_req[c]), .sp_flush (sp_flush[c]), .sp_cbo (sp_cbo[c]), .sp_amo (sp_amo[c]), .sp_we (sp_we[c]), .sp_addr (sp_addr[c]),
      .sp_wdata (sp_wdata[c]), .sp_be (sp_be[c]), .sp_amo_op (sp_amo_op[c]), .sp_amo_d (sp_amo_d[c]), .sp_soon (sp_soon[c]),
      .sp_done (sp_done[c]), .sp_rdata (sp_rdata[c]), .sp_wrote (sp_wrote[c]), .sp_new (sp_new[c]), .miss_event (miss_event),
      .rd_req (rd_req), .rd_addr (rd_addr), .rd_sent (rd_sent), .rd_valid (rd_valid), .rd_id (rd_id), .rd_beat (rd_beat), .rd_data (r_data[c]),
      .ur_req (ur_req), .ur_valid (ur_valid), .wr_req (wr_req), .wr_burst (wr_burst), .wr_addr (wr_addr), .wr_strb (wr_strb),
      .wr_beat (w_beat), .wr_data (wr_data), .wr_sent (wr_sent), .wr_ack (wr_ack),
      .rd_kind (rd_kind), .rd_ways (rd_ways), .rd_excl (s_rexcl), .own_valid (s_ownvalid[c]), .own_id (s_ownid),
      .wr_aw (awvalid && awready && wr_burst), .pb_valid (p_valid[c]), .pb_ready (p_ready[c]), .pb_line (p_line[c]), .pb_take (p_take[c]),
      .pb_id (p_id[c]), .an_valid (a_valid[c]), .an_id (a_id[c]), .an_kept (a_kept[c]), .lost_valid (lost_valid[c]), .lost_line (lost_line[c])
    );
    always @(posedge clk) if (rst_n && ld_hit[c] && ld_val != ld_data[c]) $fatal(1, "core %0d: ld_val isn't ld_data", c);
    logic [7:0]  awlen, arlen, wstrb, len_i;
    logic [3:0]  awid, arid, rid, awcache, arcache;
    logic [2:0]  awsize, arsize, awprot, arprot;
    logic [1:0]  awburst, arburst, bresp, rresp, w_beat;
    logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready, arvalid, arready, rlast, rvalid, rready;

    rv64_biu #(.MSHRS (4), .IMSHRS (4)) u_biu (
      .clk (clk), .rst_n (rst_n),
      .d_req (rd_req), .d_addr (rd_addr), .d_sent (rd_sent), .d_rvalid (rd_valid), .d_rid (rd_id), .d_rbeat (rd_beat),
      .u_req (ur_req), .u_addr (sp_addr[c]), .u_be (sp_be[c]), .u_rvalid (ur_valid),
      .w_req (wr_req), .w_burst (wr_burst), .w_addr (wr_addr), .w_strb (wr_strb), .w_beat (w_beat), .w_data (wr_data),
      .w_sent (wr_sent), .w_ack (wr_ack),
      .i_req (i_req[c]), .i_addr (i_addr[c]), .i_sent (i_sent[c]), .i_rvalid (i_rvalid[c]), .i_rid (i_rid[c]), .i_rbeat (i_rbeat[c]),
      .r_data (r_data[c]),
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
    rv64_hub_port u_port (.d_kind (rd_kind), .d_way (rd_ways), .arid (s_arid[c]), .arlen_i (len_i), .arlen (s_arlen[c]),
                          .arkind (s_arkind[c]), .arway (s_arway[c]));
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

  if (L2_KB != 0) begin : g_l2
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
  end else begin : g_mem
    assign {x_arready, x_awready, x_wready, x_rvalid, x_rid, x_rdata, x_rlast, x_bvalid} =
           {m_arready, m_awready, m_wready, m_rvalid, m_rid, m_rdata, m_rlast, m_bvalid};
  end

endmodule
