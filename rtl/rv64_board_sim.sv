// rv64_board_sim.sv - simulation top: rv64_board_top with a memory in place of the DDR4, and all AXI
// ports watched. The ARM's two ports are outside: a test bench, or linux/board_sim.cpp.

module rv64_board_sim #(
  parameter int RAM_ADDR_WIDTH = 18,             // doublewords
  parameter bit OOO     = 1'b1,
  parameter bit FPU     = 1'b1,
  parameter int L2_KB   = 256,
  parameter int CLK_HZ  = 100_000_000,
  parameter int RX_PACE = 12
)(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        mem_ok,

  // ARM: registers, AXI4-Lite
  input  logic [15:0] c_awaddr,
  input  logic        c_awvalid,
  output logic        c_awready,
  input  logic [31:0] c_wdata,
  input  logic [3:0]  c_wstrb,
  input  logic        c_wvalid,
  output logic        c_wready,
  output logic [1:0]  c_bresp,
  output logic        c_bvalid,
  input  logic        c_bready,
  input  logic [15:0] c_araddr,
  input  logic        c_arvalid,
  output logic        c_arready,
  output logic [31:0] c_rdata,
  output logic [1:0]  c_rresp,
  output logic        c_rvalid,
  input  logic        c_rready,

  // ARM: memory window (2 GiB), AXI4
  input  logic [31:0] h_awaddr,
  input  logic [7:0]  h_awlen,
  input  logic [2:0]  h_awsize,
  input  logic [1:0]  h_awburst,
  input  logic        h_awvalid,
  output logic        h_awready,
  input  logic [63:0] h_wdata,
  input  logic [7:0]  h_wstrb,
  input  logic        h_wlast,
  input  logic        h_wvalid,
  output logic        h_wready,
  output logic [1:0]  h_bresp,
  output logic        h_bvalid,
  input  logic        h_bready,
  input  logic [31:0] h_araddr,
  input  logic [7:0]  h_arlen,
  input  logic [2:0]  h_arsize,
  input  logic [1:0]  h_arburst,
  input  logic        h_arvalid,
  output logic        h_arready,
  output logic [63:0] h_rdata,
  output logic [1:0]  h_rresp,
  output logic        h_rlast,
  output logic        h_rvalid,
  input  logic        h_rready,

  output logic        irq_host,
  output logic [3:0]  led
);

  logic [31:0] m_awaddr, m_araddr;
  logic [7:0]  m_awlen, m_arlen, m_wstrb;
  logic [63:0] m_wdata, m_rdata;
  logic [3:0]  m_arid, m_rid;
  logic        m_awvalid, m_awready, m_wlast, m_wvalid, m_wready, m_bvalid, m_bready;
  logic        m_arvalid, m_arready, m_rlast, m_rvalid, m_rready;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]  m_bresp, m_rresp;
  /* verilator lint_on UNUSEDSIGNAL */

  rv64_board_top #(.OOO (OOO), .FPU (FPU), .L2_KB (L2_KB), .CLK_HZ (CLK_HZ), .RX_PACE (RX_PACE)) dut (
    .clk (clk), .rst_n (rst_n), .mem_ok (mem_ok),
    .c_awaddr (c_awaddr), .c_awvalid (c_awvalid), .c_awready (c_awready), .c_wdata (c_wdata), .c_wstrb (c_wstrb),
    .c_wvalid (c_wvalid), .c_wready (c_wready), .c_bresp (c_bresp), .c_bvalid (c_bvalid), .c_bready (c_bready),
    .c_araddr (c_araddr), .c_arvalid (c_arvalid), .c_arready (c_arready), .c_rdata (c_rdata), .c_rresp (c_rresp),
    .c_rvalid (c_rvalid), .c_rready (c_rready), .h_awaddr (h_awaddr), .h_awlen (h_awlen), .h_awsize (h_awsize),
    .h_awburst (h_awburst), .h_awvalid (h_awvalid), .h_awready (h_awready), .h_wdata (h_wdata), .h_wstrb (h_wstrb),
    .h_wlast (h_wlast), .h_wvalid (h_wvalid), .h_wready (h_wready), .h_bresp (h_bresp), .h_bvalid (h_bvalid),
    .h_bready (h_bready), .h_araddr (h_araddr), .h_arlen (h_arlen), .h_arsize (h_arsize), .h_arburst (h_arburst),
    .h_arvalid (h_arvalid), .h_arready (h_arready), .h_rdata (h_rdata), .h_rresp (h_rresp), .h_rlast (h_rlast),
    .h_rvalid (h_rvalid), .h_rready (h_rready),
    .m_awaddr (m_awaddr), .m_awlen (m_awlen), .m_awvalid (m_awvalid), .m_awready (m_awready),
    .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast), .m_wvalid (m_wvalid), .m_wready (m_wready),
    .m_bvalid (m_bvalid), .m_bready (m_bready),
    .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen), .m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid (m_rid), .m_rdata (m_rdata), .m_rvalid (m_rvalid), .m_rready (m_rready),
    .irq_host (irq_host), .led (led)
  );

  rv64_axi_mem_sim #(.ADDR_WIDTH (RAM_ADDR_WIDTH)) u_mem (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (m_awaddr), .s_awlen (m_awlen), .s_awvalid (m_awvalid), .s_awready (m_awready),
    .s_wdata (m_wdata), .s_wstrb (m_wstrb), .s_wlast (m_wlast), .s_wvalid (m_wvalid), .s_wready (m_wready),
    .s_bresp (m_bresp), .s_bvalid (m_bvalid), .s_bready (m_bready),
    .s_arid (m_arid), .s_araddr (m_araddr), .s_arlen (m_arlen), .s_arvalid (m_arvalid), .s_arready (m_arready),
    .s_rid (m_rid), .s_rdata (m_rdata), .s_rresp (m_rresp), .s_rlast (m_rlast), .s_rvalid (m_rvalid), .s_rready (m_rready)
  );

  // Ours as a master: towards the memory, the ARM's pieces, and the core behind `halt`
  rv64_axi_check u_mem_check (
    .clk (clk), .rst_n (rst_n),
    .awaddr (m_awaddr), .awlen (m_awlen), .awsize (3'd3), .awvalid (m_awvalid), .awready (m_awready),
    .wdata (m_wdata), .wstrb (m_wstrb), .wlast (m_wlast), .wvalid (m_wvalid), .wready (m_wready),
    .bvalid (m_bvalid), .bready (m_bready),
    .arid (m_arid), .araddr (m_araddr), .arlen (m_arlen), .arsize (3'd3), .arvalid (m_arvalid), .arready (m_arready),
    .rid (m_rid), .rlast (m_rlast), .rvalid (m_rvalid), .rready (m_rready)
  );
  rv64_axi_check u_split_check (
    .clk (clk), .rst_n (rst_n),
    .awaddr (dut.g_awaddr), .awlen (dut.g_awlen), .awsize (3'd3), .awvalid (dut.g_awvalid), .awready (dut.g_awready),
    .wdata (dut.g_wdata), .wstrb (dut.g_wstrb), .wlast (dut.g_wlast), .wvalid (dut.g_wvalid), .wready (dut.g_wready),
    .bvalid (dut.g_bvalid), .bready (dut.g_bready),
    .arid (dut.g_arid), .araddr (dut.g_araddr), .arlen (dut.g_arlen), .arsize (3'd3), .arvalid (dut.g_arvalid), .arready (dut.g_arready),
    .rid (dut.s_rid[0]), .rlast (dut.s_rlast[0]), .rvalid (dut.g_rvalid), .rready (dut.g_rready)
  );
  // (its reset is the memory path's, not the core's: whatever the core began has to end)
  rv64_axi_check u_core_check (
    .clk (clk), .rst_n (dut.mem_rst_n),
    .awaddr (dut.s_awaddr[0]), .awlen (dut.s_awlen[0]), .awsize (3'd3), .awvalid (dut.k_awvalid), .awready (dut.k_awready),
    .wdata (dut.s_wdata[0]), .wstrb (dut.s_wstrb[0]), .wlast (dut.s_wlast[0]),
    .wvalid (dut.s_wvalid[0] && (dut.s_wready[0] || !dut.stop)), .wready (dut.s_wready[0]),
    .bvalid (dut.s_bvalid[0]), .bready (dut.s_bready[0]),
    .arid (dut.s_arid[0]), .araddr (dut.s_araddr[0]), .arlen (dut.s_arlen[0]), .arsize (3'd3), .arvalid (dut.k_arvalid), .arready (dut.k_arready),
    .rid (dut.s_rid[0]), .rlast (dut.s_rlast[0]), .rvalid (dut.s_rvalid[0]), .rready (dut.s_rready[0])
  );
  // Ours as a slave
  rv64_axi_slave_check u_window_check (
    .clk (clk), .rst_n (rst_n),
    .awvalid (h_awvalid), .awready (h_awready), .wlast (h_wlast), .wvalid (h_wvalid), .wready (h_wready),
    .bvalid (h_bvalid), .bready (h_bready), .arlen (h_arlen), .arvalid (h_arvalid), .arready (h_arready),
    .rdata (h_rdata), .rlast (h_rlast), .rvalid (h_rvalid), .rready (h_rready)
  );
  rv64_axi_slave_check #(.W (32)) u_ctl_check (
    .clk (clk), .rst_n (rst_n),
    .awvalid (c_awvalid), .awready (c_awready), .wlast (1'b1), .wvalid (c_wvalid), .wready (c_wready),
    .bvalid (c_bvalid), .bready (c_bready), .arlen (8'd0), .arvalid (c_arvalid), .arready (c_arready),
    .rdata (c_rdata), .rlast (1'b1), .rvalid (c_rvalid), .rready (c_rready)
  );

endmodule
