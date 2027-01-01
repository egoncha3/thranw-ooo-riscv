// rv64_fpga_top.sv - synthesizable SoC for FPGA estimates / bring-up
//
//   core (I$ + D$, AXI4) -> interconnect -> (L2 cache ->) 64 KiB BRAM  @ 0x8000_0000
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
  parameter int ROB       = 32,                  // its reorder buffer entries
  parameter int L2_KB     = 0,                   // second-level cache: only of use with a slower memory
  parameter int L2_WAYS   = 4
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
      // (one core)
      .co_excl (1'b0), .co_own (1'b0), .co_own_id (2'd0), .co_pb_valid (1'b0), .co_pb_line (27'd0), .co_pb_take (1'b0), .co_pb_id (4'd0),
      .co_kind (), .co_ways (), .co_pb_ready (), .co_an_valid (), .co_an_id (), .co_an_kept (),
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
      .retire_valid2 (), .retire_pc2 (), .retire_inst2 (), .retire_we2 (),
      .retire_rd2 (), .retire_fflags2 (), .retire_wdata2 (), .retire_st2 (),
      .retire_st_addr2 (), .retire_st_be2 (), .retire_st_data2 (),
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
      .retire_st_be (), .retire_st_data (), .retire_pc1 (), .retire_inst1 (), .retire_swap (), .retire_st1 (), .retire_st_addr1 (), .retire_st_data1 (), .retire_we1 (), .retire_rd1 (),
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
  // y_: behind the second-level cache
  logic [31:0] y_awaddr, y_araddr;
  logic [63:0] y_wdata, y_rdata;
  logic [7:0]  y_awlen, y_arlen, y_wstrb;
  logic        y_awvalid, y_awready, y_wlast, y_wvalid, y_wready, y_bvalid, y_bready;
  logic        y_arvalid, y_arready, y_rvalid, y_rready;
  logic [3:0]  y_arid, y_rid;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        y_rlast;
  logic [1:0]  y_bresp, y_rresp;
  /* verilator lint_on UNUSEDSIGNAL */

  if (L2_KB != 0) begin : g_l2
    rv64_l2 #(.KB (L2_KB), .WAYS (L2_WAYS)) u_l2 (
      .clk (clk), .rst_n (rst_n_i),
      .s_awaddr (s_awaddr[0]), .s_awlen (s_awlen[0]), .s_awvalid (s_awvalid[0]), .s_awready (s_awready[0]),
      .s_wdata (s_wdata[0]), .s_wstrb (s_wstrb[0]), .s_wlast (s_wlast[0]), .s_wvalid (s_wvalid[0]), .s_wready (s_wready[0]),
      .s_bresp (s_bresp[0]), .s_bvalid (s_bvalid[0]), .s_bready (s_bready[0]),
      .s_arid (s_arid[0]), .s_arkill (1'b0), .s_araddr (s_araddr[0]), .s_arlen (s_arlen[0]), .s_arvalid (s_arvalid[0]), .s_arready (s_arready[0]),
      .s_rid (s_rid[0]), .s_rdata (s_rdata[0]), .s_rresp (s_rresp[0]), .s_rlast (s_rlast[0]),
      .s_rvalid (s_rvalid[0]), .s_rready (s_rready[0]),
      .m_awaddr (y_awaddr), .m_awlen (y_awlen), .m_awvalid (y_awvalid), .m_awready (y_awready),
      .m_wdata (y_wdata), .m_wstrb (y_wstrb), .m_wlast (y_wlast), .m_wvalid (y_wvalid), .m_wready (y_wready),
      .m_bvalid (y_bvalid), .m_bready (y_bready),
      .m_arid (y_arid), .m_araddr (y_araddr), .m_arlen (y_arlen), .m_arvalid (y_arvalid), .m_arready (y_arready),
      .m_rid (y_rid), .m_rdata (y_rdata), .m_rvalid (y_rvalid), .m_rready (y_rready)
    );
  end else begin : g_no_l2
    assign {y_awaddr, y_awlen, y_awvalid, y_wdata, y_wstrb, y_wlast, y_wvalid, y_bready} =
           {s_awaddr[0], s_awlen[0], s_awvalid[0], s_wdata[0], s_wstrb[0], s_wlast[0], s_wvalid[0], s_bready[0]};
    assign {y_arid, y_araddr, y_arlen, y_arvalid, y_rready} = {s_arid[0], s_araddr[0], s_arlen[0], s_arvalid[0], s_rready[0]};
    assign {s_awready[0], s_wready[0], s_bvalid[0], s_arready[0], s_rvalid[0]} = {y_awready, y_wready, y_bvalid, y_arready, y_rvalid};
    assign {s_bresp[0], s_rid[0], s_rdata[0], s_rresp[0], s_rlast[0]} = {y_bresp, y_rid, y_rdata, y_rresp, y_rlast};
  end

  rv64_axi_bram #(.WORDS (RAM_WORDS), .INIT_HEX (INIT_HEX)) u_bram (
    .clk (clk), .rst_n (rst_n_i),
    .s_awaddr (y_awaddr), .s_awlen (y_awlen), .s_awvalid (y_awvalid), .s_awready (y_awready),
    .s_wdata (y_wdata), .s_wstrb (y_wstrb), .s_wlast (y_wlast), .s_wvalid (y_wvalid), .s_wready (y_wready),
    .s_bresp (y_bresp), .s_bvalid (y_bvalid), .s_bready (y_bready),
    .s_arid (y_arid), .s_araddr (y_araddr), .s_arlen (y_arlen), .s_arvalid (y_arvalid), .s_arready (y_arready),
    .s_rid (y_rid), .s_rdata (y_rdata), .s_rresp (y_rresp), .s_rlast (y_rlast), .s_rvalid (y_rvalid), .s_rready (y_rready)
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
