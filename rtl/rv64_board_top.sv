// rv64_board_top.sv - the processor for the RFSoC 4x2 (docs/board.md): everything of ours, one clock
//
//   core -> interconnect -> halt -> merge -> L2 cache -> AXI4 master (DDR4)     0x8000_0000 ... 0xEFFF_FFFF
//   ARM  -> split -----------------^
//                        -> CLINT                                               0x0200_0000
//                        -> TOHOST (W), +8 word from the ARM (R)                0xF000_0000
//                        -> UART, 8 bytes per register                          0xF000_1000
//                        -> virtio-mmio devices, 0x1000 each                    0xF001_0000
//                        -> PLIC: source 1 UART, 2.. virtio                     0xF400_0000
//   ARM  -> control registers (rv64_board_ctl), the other half of UART and virtio
//
// rst_n: the clock is good. mem_ok (any clock domain): the memory works; until then the memory path is in reset.
// The memory path is never reset by itself: the core is stopped at its port first.
// `rv64_board.v` wraps this for Vivado's block design.

module rv64_board_top #(
  parameter bit OOO    = 1'b1,
  parameter bit FPU    = 1'b1,
  parameter int ROB    = 32,
  parameter int L2_KB  = 512,                    // (not 0: this path needs the L2)
  parameter int CLK_HZ = 100_000_000,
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
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] h_awaddr,
  /* verilator lint_on UNUSEDSIGNAL */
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
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] h_araddr,
  /* verilator lint_on UNUSEDSIGNAL */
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

  // Memory, AXI4: INCR bursts of 4 doublewords, whole lines
  output logic [31:0] m_awaddr,
  output logic [7:0]  m_awlen,
  output logic        m_awvalid,
  input  logic        m_awready,
  output logic [63:0] m_wdata,
  output logic [7:0]  m_wstrb,
  output logic        m_wlast,
  output logic        m_wvalid,
  input  logic        m_wready,
  input  logic        m_bvalid,
  output logic        m_bready,
  output logic [3:0]  m_arid,
  output logic [31:0] m_araddr,
  output logic [7:0]  m_arlen,
  output logic        m_arvalid,
  input  logic        m_arready,
  input  logic [3:0]  m_rid,
  input  logic [63:0] m_rdata,
  input  logic        m_rvalid,
  output logic        m_rready,

  output logic        irq_host,
  output logic [3:0]  led
);

  localparam int DEVS = 4;

  // mem_ok: synchronised, and stays
  (* ASYNC_REG = "TRUE" *) logic [1:0] ok_sync;
  logic       ok, ready, mem_rst_n, core_rst_n, stop, idle;      // ready: as mem_rst_n, for logic
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ok_sync   <= 2'b00;
      ok        <= 1'b0;
      mem_rst_n <= 1'b0;
      ready     <= 1'b0;
    end else begin
      ok_sync   <= {ok_sync[0], mem_ok};
      ok        <= ok || ok_sync[1];
      mem_rst_n <= ok;
      ready     <= ok;
    end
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
  logic        msip, mtip, plic_m, plic_s;
  logic [2:0]  retire;
  logic [63:0] retire_pc;

  // In-order (rv64_core) or out-of-order (rv64_ooo_core). Of the retire_*
  // trace ports the ARM sees a count and the PC; the logic of the others is removed.
  /* verilator lint_off PINCONNECTEMPTY */
  if (OOO) begin : g_ooo
    rv64_ooo_core #(.ROB (ROB), .FPU (FPU), .IC_PF (1)) u_core (
      // (one core)
      .co_excl (1'b0), .co_own (1'b0), .co_own_id (2'd0), .co_pb_valid (1'b0), .co_pb_line (27'd0), .co_pb_take (1'b0), .co_pb_id (4'd0),
      .co_kind (), .co_ways (), .co_pb_ready (), .co_an_valid (), .co_an_id (), .co_an_kept (),
      .clk (clk), .rst_n (core_rst_n),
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
      .retire_valid (retire[0]), .retire_valid1 (retire[1]), .retire_pc (retire_pc), .retire_inst (),
      .retire_we (), .retire_fflags (), .retire_fflags1 (), .retire_rd (), .retire_wdata (), .retire_st (), .retire_st_addr (),
      .retire_st_be (), .retire_st_data (), .retire_pc1 (), .retire_inst1 (), .retire_we1 (),
      .retire_rd1 (), .retire_wdata1 (), .retire_st1 (), .retire_st_addr1 (),
      .retire_st_be1 (), .retire_st_data1 (),
      .retire_valid2 (retire[2]), .retire_pc2 (), .retire_inst2 (), .retire_we2 (),
      .retire_rd2 (), .retire_fflags2 (), .retire_wdata2 (), .retire_st2 (),
      .retire_st_addr2 (), .retire_st_be2 (), .retire_st_data2 (),
      .trap_valid (), .trap_cause (), .trap_pc (), .trap_instret (), .bp_mispredict (),
      .irq_software (msip), .irq_timer (mtip), .irq_external (plic_m), .irq_external_s (plic_s), .mtime (mtime)
    );
  end else begin : g_ino
    assign retire[2] = 1'b0;
    rv64_core #(.FPU(FPU), .IC_PF(1)) u_core (
      .clk (clk), .rst_n (core_rst_n),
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
      .retire_valid (retire[0]), .retire_valid1 (retire[1]), .retire_pc (retire_pc), .retire_inst (),
      .retire_we (), .retire_rd (), .retire_wdata (), .retire_late (), .retire_lid (),
      .retire_fp (), .retire_fid (), .fp_wb_valid (), .fp_wb_id (), .fp_wb_data (), .fp_wb_fflags (),
      .late_wb_valid (), .late_wb_lid (), .late_wb_data (), .retire_st (), .retire_st_addr (),
      .retire_st_be (), .retire_st_data (), .retire_pc1 (), .retire_inst1 (), .retire_swap (), .retire_st1 (), .retire_st_addr1 (), .retire_st_data1 (), .retire_we1 (), .retire_rd1 (),
      .retire_wdata1 (),
      .trap_valid (), .trap_cause (), .trap_pc (), .trap_instret (), .bp_mispredict (),
      .irq_software (msip), .irq_timer (mtip), .irq_external (plic_m), .irq_external_s (plic_s), .mtime (mtime)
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
    .clk (clk), .rst_n (core_rst_n),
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

  // ------------------------------------------------------------------ RAM
  // k_: the core's port after `halt`, g_: the ARM's after `split`, x_: both together
  logic        k_awvalid, k_awready, k_arvalid, k_arready;
  logic [31:0] g_awaddr, g_araddr, x_awaddr, x_araddr;
  logic [7:0]  g_awlen, g_arlen, x_awlen, x_arlen, g_wstrb, x_wstrb;
  logic [63:0] g_wdata, x_wdata;
  logic [3:0]  g_arid, x_arid;
  logic        g_awvalid, g_awready, g_wlast, g_wvalid, g_wready, g_bvalid, g_bready, g_arvalid, g_arready, g_rvalid, g_rready;
  logic        x_awvalid, x_awready, x_wlast, x_wvalid, x_wready, x_bvalid, x_bready, x_arvalid, x_arready, x_rvalid, x_rready;

  rv64_axi_halt u_halt (
    .clk (clk), .rst_n (mem_rst_n), .stop (stop), .idle (idle),
    .s_awvalid (s_awvalid[0]), .s_awready (s_awready[0]), .s_arvalid (s_arvalid[0]), .s_arready (s_arready[0]),
    .m_awvalid (k_awvalid), .m_awready (k_awready), .m_arvalid (k_arvalid), .m_arready (k_arready),
    .b_go (s_bvalid[0] && s_bready[0]), .r_end (s_rvalid[0] && s_rready[0] && s_rlast[0])
  );

  rv64_axi_split u_split (
    .clk (clk), .rst_n (rst_n), .ok (ready),
    .s_awaddr ({1'b1, h_awaddr[30:0]}), .s_awlen (h_awlen), .s_awsize (h_awsize), .s_awburst (h_awburst),
    .s_awvalid (h_awvalid), .s_awready (h_awready),
    .s_wdata (h_wdata), .s_wstrb (h_wstrb), .s_wlast (h_wlast), .s_wvalid (h_wvalid), .s_wready (h_wready),
    .s_bresp (h_bresp), .s_bvalid (h_bvalid), .s_bready (h_bready),
    .s_araddr ({1'b1, h_araddr[30:0]}), .s_arlen (h_arlen), .s_arsize (h_arsize), .s_arburst (h_arburst),
    .s_arvalid (h_arvalid), .s_arready (h_arready),
    .s_rdata (h_rdata), .s_rresp (h_rresp), .s_rlast (h_rlast), .s_rvalid (h_rvalid), .s_rready (h_rready),
    .m_awaddr (g_awaddr), .m_awlen (g_awlen), .m_awvalid (g_awvalid), .m_awready (g_awready),
    .m_wdata (g_wdata), .m_wstrb (g_wstrb), .m_wlast (g_wlast), .m_wvalid (g_wvalid), .m_wready (g_wready),
    .m_bvalid (g_bvalid), .m_bready (g_bready),
    .m_arid (g_arid), .m_araddr (g_araddr), .m_arlen (g_arlen), .m_arvalid (g_arvalid), .m_arready (g_arready),
    .m_rdata (s_rdata[0]), .m_rlast (s_rlast[0]), .m_rvalid (g_rvalid), .m_rready (g_rready)
  );

  rv64_axi_merge u_merge (
    .clk (clk), .rst_n (mem_rst_n),
    .s_awaddr ({g_awaddr, s_awaddr[0]}), .s_awlen ({g_awlen, s_awlen[0]}),
    .s_awvalid ({g_awvalid, k_awvalid}), .s_awready ({g_awready, k_awready}),
    .s_wdata ({g_wdata, s_wdata[0]}), .s_wstrb ({g_wstrb, s_wstrb[0]}), .s_wlast ({g_wlast, s_wlast[0]}),
    .s_wvalid ({g_wvalid, s_wvalid[0]}), .s_wready ({g_wready, s_wready[0]}),
    .s_bvalid ({g_bvalid, s_bvalid[0]}), .s_bready ({g_bready, s_bready[0]}),
    .s_arid ({g_arid, s_arid[0]}), .s_araddr ({g_araddr, s_araddr[0]}), .s_arlen ({g_arlen, s_arlen[0]}),
    .s_arvalid ({g_arvalid, k_arvalid}), .s_arready ({g_arready, k_arready}),
    .s_rvalid ({g_rvalid, s_rvalid[0]}), .s_rready ({g_rready, s_rready[0]}),
    .m_awaddr (x_awaddr), .m_awlen (x_awlen), .m_awvalid (x_awvalid), .m_awready (x_awready),
    .m_wdata (x_wdata), .m_wstrb (x_wstrb), .m_wlast (x_wlast), .m_wvalid (x_wvalid), .m_wready (x_wready),
    .m_bvalid (x_bvalid), .m_bready (x_bready),
    .m_arid (x_arid), .m_araddr (x_araddr), .m_arlen (x_arlen), .m_arvalid (x_arvalid), .m_arready (x_arready),
    .m_rid (s_rid[0]), .m_rvalid (x_rvalid), .m_rready (x_rready)
  );

  rv64_l2 #(.KB (L2_KB)) u_l2 (
    .clk (clk), .rst_n (mem_rst_n),
    .s_awaddr (x_awaddr), .s_awlen (x_awlen), .s_awvalid (x_awvalid), .s_awready (x_awready),
    .s_wdata (x_wdata), .s_wstrb (x_wstrb), .s_wlast (x_wlast), .s_wvalid (x_wvalid), .s_wready (x_wready),
    .s_bresp (s_bresp[0]), .s_bvalid (x_bvalid), .s_bready (x_bready),
    .s_arid (x_arid), .s_arkill (1'b0), .s_araddr (x_araddr), .s_arlen (x_arlen), .s_arvalid (x_arvalid), .s_arready (x_arready),
    .s_rid (s_rid[0]), .s_rdata (s_rdata[0]), .s_rresp (s_rresp[0]), .s_rlast (s_rlast[0]),
    .s_rvalid (x_rvalid), .s_rready (x_rready),
    .m_awaddr (m_awaddr), .m_awlen (m_awlen), .m_awvalid (m_awvalid), .m_awready (m_awready),
    .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast), .m_wvalid (m_wvalid), .m_wready (m_wready),
    .m_bvalid (m_bvalid), .m_bready (m_bready),
    .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen), .m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid (m_rid), .m_rdata (m_rdata), .m_rvalid (m_rvalid), .m_rready (m_rready)
  );

  // ------------------------------------------------------------- CLINT
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] l_addr;                           // [15:0] used
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] l_wdata, l_rdata;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        l_re;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        l_we;
  logic [7:0]  l_be;

  rv64_axi_regs u_clint_regs (
    .clk (clk), .rst_n (core_rst_n),
    .s_awaddr (s_awaddr[1]), .s_awlen (s_awlen[1]), .s_awvalid (s_awvalid[1]),
    .s_awready (s_awready[1]), .s_wdata (s_wdata[1]), .s_wstrb (s_wstrb[1]),
    .s_wlast (s_wlast[1]), .s_wvalid (s_wvalid[1]), .s_wready (s_wready[1]),
    .s_bresp (s_bresp[1]), .s_bvalid (s_bvalid[1]), .s_bready (s_bready[1]),
    .s_arid (s_arid[1]), .s_araddr (s_araddr[1]), .s_arlen (s_arlen[1]), .s_arsize (arsize), .s_arvalid (s_arvalid[1]),
    .s_arready (s_arready[1]), .s_rid (s_rid[1]), .s_rdata (s_rdata[1]), .s_rresp (s_rresp[1]),
    .s_rlast (s_rlast[1]), .s_rvalid (s_rvalid[1]), .s_rready (s_rready[1]),
    .reg_addr (l_addr), .reg_we (l_we), .reg_re (l_re), .reg_wdata (l_wdata), .reg_be (l_be),
    .reg_wait (1'b0), .reg_rdata (l_rdata)
  );

  rv64_clint u_clint (
    .clk (clk), .rst_n (core_rst_n), .sel (1'b1), .addr (l_addr[15:0]), .we (l_we),
    .be (l_be), .wdata (l_wdata), .rdata (l_rdata), .mtime (mtime), .msip (msip), .mtip (mtip)
  );

  // ------------------------------------------------------------------ I/O
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] t_addr;                           // [26], [16], [13:3] decoded
  logic [15:0] uart_divisor;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] t_wdata, plic_rdata, virt_rdata;
  logic [7:0]  t_be, uart_rdata, con_data, rx_data;
  logic        t_we, t_re, t_plic, t_virt, t_uart, t_test, virt_wait, uart_irq;
  logic        con_valid, con_ready, rx_valid;
  logic [31:0] from_host;
  logic [DEVS-1:0] virt_irq;
  assign t_plic = t_addr[26];
  assign t_virt = !t_plic && t_addr[16];
  assign t_uart = !t_plic && !t_addr[16] && t_addr[12];
  assign t_test = !t_plic && !t_addr[16] && !t_addr[12];

  rv64_axi_regs u_io_regs (
    .clk (clk), .rst_n (core_rst_n),
    .s_awaddr (s_awaddr[2]), .s_awlen (s_awlen[2]), .s_awvalid (s_awvalid[2]),
    .s_awready (s_awready[2]), .s_wdata (s_wdata[2]), .s_wstrb (s_wstrb[2]),
    .s_wlast (s_wlast[2]), .s_wvalid (s_wvalid[2]), .s_wready (s_wready[2]),
    .s_bresp (s_bresp[2]), .s_bvalid (s_bvalid[2]), .s_bready (s_bready[2]),
    .s_arid (s_arid[2]), .s_araddr (s_araddr[2]), .s_arlen (s_arlen[2]), .s_arsize (arsize), .s_arvalid (s_arvalid[2]),
    .s_arready (s_arready[2]), .s_rid (s_rid[2]), .s_rdata (s_rdata[2]), .s_rresp (s_rresp[2]),
    .s_rlast (s_rlast[2]), .s_rvalid (s_rvalid[2]), .s_rready (s_rready[2]),
    .reg_addr (t_addr), .reg_we (t_we), .reg_re (t_re), .reg_wdata (t_wdata), .reg_be (t_be),
    .reg_wait (virt_wait),
    .reg_rdata (t_plic ? plic_rdata : t_virt ? virt_rdata : t_uart ? {56'b0, uart_rdata} :
                t_addr[3] ? {32'd0, from_host} : 64'd0)
  );

  rv64_uart u_uart (
    .clk (clk), .rst_n (core_rst_n), .addr (t_addr[5:3]), .we (t_we && t_uart && t_be[0]),
    .re (t_re && t_uart && t_be[0]), .wdata (t_wdata[7:0]), .rdata (uart_rdata), .irq (uart_irq),
    .tx_valid (con_valid), .tx_data (con_data), .tx_ready (con_ready), .tx_idle (1'b1),
    .rx_valid (rx_valid), .rx_data (rx_data), .divisor (uart_divisor)
  );

  rv64_plic #(.SOURCES(8)) u_plic (
    .clk (clk), .rst_n (core_rst_n), .src ({2'b0, virt_irq, uart_irq, 1'b0}),
    .addr (t_addr[21:3]), .we (t_we && t_plic), .re (t_re && t_plic), .be (t_be),
    .wdata (t_wdata), .rdata (plic_rdata), .irq_m (plic_m), .irq_s (plic_s)
  );

  logic [9:2]      v_waddr, v_raddr;
  logic [31:0]     v_wdata, v_rdata;
  logic            v_we;
  logic [DEVS-1:0] v_event;
  rv64_virtio_regs #(.DEVS (DEVS)) u_virtio (
    .clk (clk), .rst_n (rst_n), .clr_n (core_rst_n),
    .g_addr (t_addr[13:3]), .g_we (t_we && t_virt), .g_be (t_be), .g_wdata (t_wdata), .g_rsel (t_virt),
    .g_wait (virt_wait), .g_rdata (virt_rdata), .irq (virt_irq),
    .h_waddr (v_waddr), .h_we (v_we), .h_wdata (v_wdata), .h_raddr (v_raddr), .h_rdata (v_rdata), .event_dev (v_event)
  );

  rv64_board_ctl #(.CLK_HZ (CLK_HZ), .DEVS (DEVS), .RX_PACE (RX_PACE),
                   .CONFIG ((L2_KB << 16) | (DEVS << 8) | (32'(FPU) << 1) | 32'(OOO))) u_ctl (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (c_awaddr), .s_awvalid (c_awvalid), .s_awready (c_awready),
    .s_wdata (c_wdata), .s_wstrb (c_wstrb), .s_wvalid (c_wvalid), .s_wready (c_wready),
    .s_bresp (c_bresp), .s_bvalid (c_bvalid), .s_bready (c_bready),
    .s_araddr (c_araddr), .s_arvalid (c_arvalid), .s_arready (c_arready),
    .s_rdata (c_rdata), .s_rresp (c_rresp), .s_rvalid (c_rvalid), .s_rready (c_rready),
    .mem_ok (ready), .idle (idle), .stop (stop), .core_rst_n (core_rst_n),
    .con_valid (con_valid), .con_ready (con_ready), .con_data (con_data), .rx_valid (rx_valid), .rx_data (rx_data),
    .exit_we (t_we && t_test && !t_addr[3] && t_be[0]), .exit_data (t_wdata[31:0]), .from_host (from_host),
    .retire (retire), .retire_pc (retire_pc),
    .v_waddr (v_waddr), .v_we (v_we), .v_wdata (v_wdata), .v_raddr (v_raddr), .v_rdata (v_rdata), .v_event (v_event),
    .irq_host (irq_host), .led (led)
  );

endmodule
