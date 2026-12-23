// rv64_fpga_top.sv - synthesizable SoC for FPGA estimates / bring-up
//
//   core (I$ + D$, AXI4) -> interconnect -> 64 KiB BRAM  @ 0x8000_0000
//                                        -> CLINT        @ 0x0200_0000
//                                        -> LED register @ 0xF000_0000 (W)
// Writing 0xF000_0000 (the riscv-tests TOHOST address) sets the LEDs, so a
// test image in BRAM shows pass (1) / fail ((n<<1)|1) on the board.
// Reset and the external interrupt pin are synchronised here.

module rv64_fpga_top #(
  parameter int RAM_WORDS = 8192,                // doublewords: 64 KiB
  parameter     INIT_HEX  = "",
  parameter bit OOO       = 1'b0,                // 1: out-of-order core
  parameter bit FPU       = 1'b0,                // F and D
  parameter int ROB       = 32                   // its reorder buffer entries
)(
  input  logic       clk,
  input  logic       rst_n,
  input  logic       ext_irq,
  output logic [7:0] led
);

  // Reset synchronizer (async assert, sync release) and IRQ synchronizer
  logic [1:0] rst_sync, irq_sync;
  logic       rst_n_i;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rst_sync <= 2'b00;
    else        rst_sync <= {rst_sync[0], 1'b1};
  end
  assign rst_n_i = rst_sync[1];

  always_ff @(posedge clk or negedge rst_n_i) begin
    if (!rst_n_i) irq_sync <= 2'b00;
    else          irq_sync <= {irq_sync[0], ext_irq};
  end

  // ------------------------------------------------------------ core <-> xbar
  logic [31:0] awaddr, araddr;
  logic [63:0] wdata, rdata;
  logic [7:0]  awlen, arlen;
  logic [7:0]  wstrb;
  logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready;
  logic        arvalid, arready, rlast, rvalid, rready;
  logic [1:0]  bresp, rresp;
  logic [3:0]  arid, rid;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0]  awid, awcache, arcache;
  logic [2:0]  awsize, arsize, awprot, arprot;
  logic [1:0]  awburst, arburst;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] mtime;
  logic        msip, mtip;

  // In-order (rv64_core) or out-of-order (rv64_ooo_core). The retire_* trace
  // ports are open: that logic is removed.
  /* verilator lint_off PINCONNECTEMPTY */
  if (OOO) begin : g_ooo
    rv64_ooo_core #(.ROB (ROB), .FPU (FPU)) u_core (
      .clk (clk), .rst_n (rst_n_i),
      .m_axi_awid (awid), .m_axi_awaddr (awaddr), .m_axi_awlen (awlen), .m_axi_awsize (awsize),
      .m_axi_awburst (awburst), .m_axi_awcache (awcache), .m_axi_awprot (awprot),
      .m_axi_awvalid (awvalid), .m_axi_awready (awready),
      .m_axi_wdata (wdata), .m_axi_wstrb (wstrb), .m_axi_wlast (wlast),
      .m_axi_wvalid (wvalid), .m_axi_wready (wready),
      .m_axi_bid (4'd0), .m_axi_bresp (bresp), .m_axi_bvalid (bvalid), .m_axi_bready (bready),
      .m_axi_arid (arid), .m_axi_araddr (araddr), .m_axi_arlen (arlen), .m_axi_arsize (arsize),
      .m_axi_arburst (arburst), .m_axi_arcache (arcache), .m_axi_arprot (arprot),
      .m_axi_arvalid (arvalid), .m_axi_arready (arready),
      .m_axi_rid (rid), .m_axi_rdata (rdata), .m_axi_rresp (rresp), .m_axi_rlast (rlast),
      .m_axi_rvalid (rvalid), .m_axi_rready (rready),
      .retire_valid (), .retire_valid1 (), .retire_pc (), .retire_inst (),
      .retire_we (), .retire_fflags (), .retire_fflags1 (), .retire_rd (), .retire_wdata (), .retire_st (), .retire_st_addr (),
      .retire_st_be (), .retire_st_data (), .retire_pc1 (), .retire_inst1 (), .retire_we1 (),
      .retire_rd1 (), .retire_wdata1 (), .retire_st1 (), .retire_st_addr1 (),
      .retire_st_be1 (), .retire_st_data1 (),
      .trap_valid (), .trap_cause (), .trap_pc (), .trap_instret (), .bp_mispredict (),
      .irq_software (msip), .irq_timer (mtip), .irq_external (irq_sync[1]), .irq_external_s (1'b0), .mtime (mtime)
    );
  end else begin : g_ino
    rv64_core #(.FPU(FPU)) u_core (
      .clk (clk), .rst_n (rst_n_i),
      .m_axi_awid (awid), .m_axi_awaddr (awaddr), .m_axi_awlen (awlen), .m_axi_awsize (awsize),
      .m_axi_awburst (awburst), .m_axi_awcache (awcache), .m_axi_awprot (awprot),
      .m_axi_awvalid (awvalid), .m_axi_awready (awready),
      .m_axi_wdata (wdata), .m_axi_wstrb (wstrb), .m_axi_wlast (wlast),
      .m_axi_wvalid (wvalid), .m_axi_wready (wready),
      .m_axi_bid (4'd0), .m_axi_bresp (bresp), .m_axi_bvalid (bvalid), .m_axi_bready (bready),
      .m_axi_arid (arid), .m_axi_araddr (araddr), .m_axi_arlen (arlen), .m_axi_arsize (arsize),
      .m_axi_arburst (arburst), .m_axi_arcache (arcache), .m_axi_arprot (arprot),
      .m_axi_arvalid (arvalid), .m_axi_arready (arready),
      .m_axi_rid (rid), .m_axi_rdata (rdata), .m_axi_rresp (rresp), .m_axi_rlast (rlast),
      .m_axi_rvalid (rvalid), .m_axi_rready (rready),
      .retire_valid (), .retire_valid1 (), .retire_pc (), .retire_inst (),
      .retire_we (), .retire_rd (), .retire_wdata (), .retire_late (), .retire_lid (),
      .retire_fp (), .retire_fid (), .fp_wb_valid (), .fp_wb_id (), .fp_wb_data (), .fp_wb_fflags (),
      .late_wb_valid (), .late_wb_lid (), .late_wb_data (), .retire_st (), .retire_st_addr (),
      .retire_st_be (), .retire_st_data (), .retire_pc1 (), .retire_we1 (), .retire_rd1 (),
      .retire_wdata1 (),
      .trap_valid (), .trap_cause (), .trap_pc (), .trap_instret (), .bp_mispredict (),
      .irq_software (msip), .irq_timer (mtip), .irq_external (irq_sync[1]), .irq_external_s (1'b0), .mtime (mtime)
    );
  end
  /* verilator lint_on PINCONNECTEMPTY */

  logic [2:0][31:0] s_awaddr, s_araddr;
  logic [2:0][63:0] s_wdata, s_rdata;
  logic [2:0][7:0]  s_awlen, s_arlen;
  logic [2:0][7:0]  s_wstrb;
  logic [2:0][1:0]  s_bresp, s_rresp;
  logic [2:0][3:0]  s_arid, s_rid;
  logic [2:0]       s_awvalid, s_awready, s_wlast, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [2:0]       s_arvalid, s_arready, s_rlast, s_rvalid, s_rready;

  rv64_axi_xbar u_xbar (
    .clk (clk), .rst_n (rst_n_i),
    .s_awaddr (awaddr), .s_awlen (awlen), .s_awvalid (awvalid), .s_awready (awready),
    .s_wdata (wdata), .s_wstrb (wstrb), .s_wlast (wlast), .s_wvalid (wvalid), .s_wready (wready),
    .s_bresp (bresp), .s_bvalid (bvalid), .s_bready (bready),
    .s_arid (arid), .s_araddr (araddr), .s_arlen (arlen), .s_arvalid (arvalid), .s_arready (arready),
    .s_rid (rid), .s_rdata (rdata), .s_rresp (rresp), .s_rlast (rlast), .s_rvalid (rvalid), .s_rready (rready),
    .m_awaddr (s_awaddr), .m_awlen (s_awlen), .m_awvalid (s_awvalid), .m_awready (s_awready),
    .m_wdata (s_wdata), .m_wstrb (s_wstrb), .m_wlast (s_wlast), .m_wvalid (s_wvalid),
    .m_wready (s_wready), .m_bresp (s_bresp), .m_bvalid (s_bvalid), .m_bready (s_bready),
    .m_arid (s_arid), .m_araddr (s_araddr), .m_arlen (s_arlen), .m_arvalid (s_arvalid), .m_arready (s_arready),
    .m_rid (s_rid), .m_rdata (s_rdata), .m_rresp (s_rresp), .m_rlast (s_rlast), .m_rvalid (s_rvalid),
    .m_rready (s_rready)
  );

  // ------------------------------------------------------------- BRAM
  rv64_axi_bram #(.WORDS (RAM_WORDS), .INIT_HEX (INIT_HEX)) u_bram (
    .clk (clk), .rst_n (rst_n_i),
    .s_awaddr (s_awaddr[0]), .s_awlen (s_awlen[0]), .s_awvalid (s_awvalid[0]),
    .s_awready (s_awready[0]), .s_wdata (s_wdata[0]), .s_wstrb (s_wstrb[0]),
    .s_wlast (s_wlast[0]), .s_wvalid (s_wvalid[0]), .s_wready (s_wready[0]),
    .s_bresp (s_bresp[0]), .s_bvalid (s_bvalid[0]), .s_bready (s_bready[0]),
    .s_arid (s_arid[0]), .s_araddr (s_araddr[0]), .s_arlen (s_arlen[0]), .s_arvalid (s_arvalid[0]),
    .s_arready (s_arready[0]), .s_rid (s_rid[0]), .s_rdata (s_rdata[0]), .s_rresp (s_rresp[0]),
    .s_rlast (s_rlast[0]), .s_rvalid (s_rvalid[0]), .s_rready (s_rready[0])
  );

  // ------------------------------------------------------------- CLINT
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] c_addr;                           // [15:0] used
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] c_wdata, c_rdata;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        c_re, l_re;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        c_we;
  logic [7:0]  c_be;

  rv64_axi_regs u_clint_regs (
    .clk (clk), .rst_n (rst_n_i),
    .s_awaddr (s_awaddr[1]), .s_awlen (s_awlen[1]), .s_awvalid (s_awvalid[1]),
    .s_awready (s_awready[1]), .s_wdata (s_wdata[1]), .s_wstrb (s_wstrb[1]),
    .s_wlast (s_wlast[1]), .s_wvalid (s_wvalid[1]), .s_wready (s_wready[1]),
    .s_bresp (s_bresp[1]), .s_bvalid (s_bvalid[1]), .s_bready (s_bready[1]),
    .s_arid (s_arid[1]), .s_araddr (s_araddr[1]), .s_arlen (s_arlen[1]), .s_arsize (arsize), .s_arvalid (s_arvalid[1]),
    .s_arready (s_arready[1]), .s_rid (s_rid[1]), .s_rdata (s_rdata[1]), .s_rresp (s_rresp[1]),
    .s_rlast (s_rlast[1]), .s_rvalid (s_rvalid[1]), .s_rready (s_rready[1]),
    .reg_addr (c_addr), .reg_we (c_we), .reg_re (c_re), .reg_wdata (c_wdata), .reg_be (c_be),
    .reg_wait (1'b0), .reg_rdata (c_rdata)
  );

  rv64_clint u_clint (
    .clk (clk), .rst_n (rst_n_i), .sel (1'b1), .addr (c_addr[15:0]), .we (c_we),
    .be (c_be), .wdata (c_wdata), .rdata (c_rdata), .mtime (mtime), .msip (msip), .mtip (mtip)
  );

  // ------------------------------------------------------------- LEDs
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] l_addr;
  logic [63:0] l_wdata;
  logic [7:0]  l_be;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        l_we;

  rv64_axi_regs u_io_regs (
    .clk (clk), .rst_n (rst_n_i),
    .s_awaddr (s_awaddr[2]), .s_awlen (s_awlen[2]), .s_awvalid (s_awvalid[2]),
    .s_awready (s_awready[2]), .s_wdata (s_wdata[2]), .s_wstrb (s_wstrb[2]),
    .s_wlast (s_wlast[2]), .s_wvalid (s_wvalid[2]), .s_wready (s_wready[2]),
    .s_bresp (s_bresp[2]), .s_bvalid (s_bvalid[2]), .s_bready (s_bready[2]),
    .s_arid (s_arid[2]), .s_araddr (s_araddr[2]), .s_arlen (s_arlen[2]), .s_arsize (arsize), .s_arvalid (s_arvalid[2]),
    .s_arready (s_arready[2]), .s_rid (s_rid[2]), .s_rdata (s_rdata[2]), .s_rresp (s_rresp[2]),
    .s_rlast (s_rlast[2]), .s_rvalid (s_rvalid[2]), .s_rready (s_rready[2]),
    .reg_addr (l_addr), .reg_we (l_we), .reg_re (l_re), .reg_wdata (l_wdata), .reg_be (l_be),
    .reg_wait (1'b0), .reg_rdata ({56'b0, led})
  );

  always_ff @(posedge clk or negedge rst_n_i) begin
    if (!rst_n_i)                          led <= 8'h00;
    else if (l_we && l_addr[3:0] == 4'h0 && l_wdata[31:0] != 32'b0) led <= l_wdata[7:0];
  end

endmodule
