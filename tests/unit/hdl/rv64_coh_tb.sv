// rv64_coh_tb.sv - one out-of-order core (COH = 1) and a second D$ ("peer") that the test plays the load/store unit for, kept
// coherent by rv64_hub in front of the real L2. Around the core what rv64_soc has: CLINT, UART, PLIC, test I/O. Not a SoC, only for tests:
// program_tb.py runs programs on it, tb_peer.py drives the peer (ports q_*: see rv64_dcache).

module rv64_coh_tb #(
  parameter logic [63:0] RESET_PC       = 64'h8000_0000,
  parameter int          RAM_ADDR_WIDTH = 18,
  parameter bit          FPU            = 1'b1,
  parameter int          IC_KB          = rv64_pkg::OOO_IC_KB,
  parameter int          DC_KB          = 16,
  parameter int          IC_MSHRS       = 4,
  parameter int          DPF            = 4,
  parameter int          BP_CKPTS       = 32,
  parameter int          ROB            = 32,
  parameter int          WIDTH          = 3,
  parameter int          L2_KB          = 64,
  parameter int          IC_PF          = 1
)(
  input  logic        clk,
  input  logic        rst_n,

  input  logic        ext_irq,        // machine external interrupt (level, async)
  output logic        irq_ack,        // pulses on a write to IRQACK

  output logic        uart_tx_valid,  // a byte per cycle
  output logic [7:0]  uart_tx_data,
  input  logic        uart_rx_valid,
  input  logic [7:0]  uart_rx_data,

  output logic        tohost_valid,   // pulses for one cycle per TOHOST write
  output logic [31:0] tohost_data,
  output logic        sig_valid,      // pulses for one cycle per SIGOUT write
  output logic [31:0] sig_data,

  output logic        retire_valid,   // lane 0
  output logic        retire_valid1,  // lane 1
  output logic [63:0] retire_pc,
  output logic [31:0] retire_inst,
  output logic        retire_we,
  output logic [5:0]  retire_rd,      // [5]: an f register
  output logic [63:0] retire_wdata,
  output logic        retire_late,
  output logic [1:0]  retire_lid,
  output logic        late_wb_valid,
  output logic [1:0]  late_wb_lid,
  output logic [63:0] late_wb_data,
  output logic        retire_fp,      // result and flags come on the FP port (rv64_core)
  output logic [4:0]  retire_fid,
  output logic        fp_wb_valid,
  output logic [4:0]  fp_wb_id,
  output logic [63:0] fp_wb_data,
  output logic [4:0]  fp_wb_fflags,
  output logic        core_fpu,       // constant: does the core have F and D?
  output logic        retire_st,
  output logic [31:0] retire_st_addr,
  output logic [7:0]  retire_st_be,
  output logic [63:0] retire_st_data,
  output logic [63:0] retire_pc1,
  output logic        retire_we1,
  output logic [5:0]  retire_rd1,
  output logic [4:0]  retire_fflags,  // FP flags raised (out-of-order core; in-order: FP port)
  output logic [4:0]  retire_fflags1,
  output logic [63:0] retire_wdata1,
  output logic [31:0] retire_inst1,
  output logic        retire_swap,        // lane 1's instruction is the older one (in-order core)
  output logic        retire_st1,
  output logic [31:0] retire_st_addr1,
  output logic [7:0]  retire_st_be1,
  output logic [63:0] retire_st_data1,
  output logic        retire_valid2,       // lane 2 (3-wide out-of-order core only)
  output logic [63:0] retire_pc2,
  output logic [31:0] retire_inst2,
  output logic        retire_we2,
  output logic [5:0]  retire_rd2,
  output logic [4:0]  retire_fflags2,
  output logic [63:0] retire_wdata2,
  output logic        retire_st2,
  output logic [31:0] retire_st_addr2,
  output logic [7:0]  retire_st_be2,
  output logic [63:0] retire_st_data2,
  output logic        trap_valid,
  output logic [63:0] trap_cause,
  output logic [63:0] trap_pc,
  output logic [31:0] trap_instret,
  output logic        bp_mispredict,

  // the peer
  input  logic  q_ld_req, q_ld_miss_ok,
  input  logic [31:0] q_ld_addr,
  output logic  q_ld_hit, q_ld_wait,
  output logic [63:0] q_ld_data,
  output logic [1:0] q_ld_mshr,
  input  logic  q_st_req, q_st_full, q_st_soon, q_pf_req, q_hp_req,
  input  logic [31:0] q_st_addr, q_pf_addr,
  input  logic [63:0] q_st_data,
  input  logic [7:0] q_st_be,
  input  logic [26:0] q_hp_line,
  output logic  q_st_ack, q_pf_done, q_hp_done,
  input  logic  q_sp_req, q_sp_flush, q_sp_amo, q_sp_we, q_sp_amo_d, q_sp_soon,
  input  logic [1:0] q_sp_cbo,
  input  logic [31:0] q_sp_addr,
  input  logic [63:0] q_sp_wdata,
  input  logic [7:0] q_sp_be,
  input  logic [4:0] q_sp_amo_op,
  output logic  q_sp_done, q_sp_wrote,
  output logic [63:0] q_sp_rdata, q_sp_new,
  output logic  q_fill_valid,
  output logic [1:0] q_fill_mshr, q_fill_beat,
  output logic [63:0] q_fill_data,
  output logic  q_lost_valid,
  output logic [26:0] q_lost_line,
  // I$ misses
  input  logic [3:0] q_i_req,
  input  logic [3:0][31:0] q_i_addr,
  output logic [3:0] q_i_sent,
  output logic  q_i_rvalid,
  output logic [1:0] q_i_rid, q_i_rbeat,
  output logic [63:0] q_r_data
);

  assign core_fpu = FPU;

  // ------------------------------------------------------------ core <-> xbar
  logic [31:0] awaddr, araddr;
  logic [63:0] wdata, rdata;
  logic [7:0]  awlen, arlen;
  logic [7:0]  wstrb;
  logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready;
  logic        arvalid, arready, rlast, rvalid, rready;
  logic [1:0]  bresp, rresp;
  logic [3:0]  arid, rid;
  /* verilator lint_off UNUSEDSIGNAL */          // constant / unused AXI sidebands
  logic [3:0]  awid, awcache, arcache;
  logic [2:0]  awsize, arsize, awprot, arprot;
  logic [1:0]  awburst, arburst;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [63:0] mtime;
  logic        msip, mtip, plic_m, plic_s;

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

  logic                  m_arvalid, m_awvalid, m_wvalid, m_wlast, m_arkill;
  logic [31:0]           m_araddr, m_awaddr;
  logic [7:0]            m_arlen, m_awlen, m_wstrb;
  logic [4:0]            m_arid;
  logic [63:0]           m_wdata;
  logic [3:0][1:0] kind0;
  logic [3:0][3:0] ways0;

  // 2-flop synchronizer for the asynchronous external interrupt pin
  logic [1:0]  ext_irq_sync;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ext_irq_sync <= 2'b00;
    else        ext_irq_sync <= {ext_irq_sync[0], ext_irq};
  end

  // The core: in-order (rv64_core) or out-of-order (rv64_ooo_core)
  if (1) begin : g_ooo
    rv64_ooo_core #(.RESET_PC(RESET_PC), .BP_CKPTS(BP_CKPTS), .ROB(ROB), .W(WIDTH), .FPU(FPU),
                    .IC_KB(IC_KB), .DC_KB(DC_KB), .IC_MSHRS(IC_MSHRS), .IC_PF(IC_PF), .DPF(DPF), .COH(1)) u_core (
      .co_kind (kind0), .co_ways (ways0), .co_excl (s_rexcl), .co_own (s_ownvalid[0]), .co_own_id (s_ownid),
      .co_pb_valid (p_valid[0]), .co_pb_line (p_line[0]), .co_pb_take (p_take[0]), .co_pb_id (p_id[0]), .co_pb_ready (p_ready[0]),
      .co_an_valid (a_valid[0]), .co_an_id (a_id[0]), .co_an_kept (a_kept[0]),
      .clk (clk), .rst_n (rst_n),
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
      .retire_valid (retire_valid), .retire_valid1 (retire_valid1),
      .retire_pc (retire_pc), .retire_inst (retire_inst),
      .retire_we (retire_we), .retire_rd (retire_rd), .retire_fflags (retire_fflags),
      .retire_fflags1 (retire_fflags1), .retire_wdata (retire_wdata),
      .retire_st (retire_st), .retire_st_addr (retire_st_addr), .retire_st_be (retire_st_be),
      .retire_st_data (retire_st_data), .retire_pc1 (retire_pc1), .retire_we1 (retire_we1),
      .retire_rd1 (retire_rd1), .retire_wdata1 (retire_wdata1),
      .retire_inst1 (retire_inst1), .retire_st1 (retire_st1), .retire_st_addr1 (retire_st_addr1),
      .retire_st_be1 (retire_st_be1), .retire_st_data1 (retire_st_data1),
      .retire_valid2 (retire_valid2), .retire_pc2 (retire_pc2), .retire_inst2 (retire_inst2), .retire_we2 (retire_we2),
      .retire_rd2 (retire_rd2), .retire_fflags2 (retire_fflags2), .retire_wdata2 (retire_wdata2), .retire_st2 (retire_st2),
      .retire_st_addr2 (retire_st_addr2), .retire_st_be2 (retire_st_be2), .retire_st_data2 (retire_st_data2),
      .trap_valid (trap_valid), .trap_cause (trap_cause), .trap_pc (trap_pc),
      .trap_instret (trap_instret), .bp_mispredict (bp_mispredict),
      .irq_software (msip), .irq_timer (mtip), .irq_external (ext_irq_sync[1] || plic_m),
      .irq_external_s (plic_s),
      .mtime (mtime)
    );
    assign retire_late   = 1'b0;                 // values are known at commit
    assign retire_lid    = 2'd0;
    assign retire_swap   = 1'b0;
    assign late_wb_valid = 1'b0;
    assign late_wb_lid   = 2'd0;
    assign late_wb_data  = 64'b0;
    assign {retire_fp, retire_fid, fp_wb_valid, fp_wb_id, fp_wb_data, fp_wb_fflags} = '0;
  end

  logic own_ask;                                 // (is granted beside AXI, without an answer)
  assign own_ask = arid[3:2] == 2'd0 && kind0[arid[1:0]] == 2'd2;
  rv64_axi_check u_axi_check (
    .clk (clk), .rst_n (rst_n),
    .awaddr (awaddr), .awlen (awlen), .awsize (awsize), .awvalid (awvalid), .awready (awready),
    .wdata (wdata), .wstrb (wstrb), .wlast (wlast), .wvalid (wvalid), .wready (wready),
    .bvalid (bvalid), .bready (bready),
    .arid (arid), .araddr (araddr), .arlen (arlen), .arsize (arsize),
    .arvalid (arvalid && !own_ask), .arready (arready),
    .rid (rid), .rlast (rlast), .rvalid (rvalid), .rready (rready)
  );

  // ------------------------------------------------------------ interconnect
  logic [2:0][31:0] z_awaddr, z_araddr;
  logic [2:0][63:0] z_wdata, z_rdata;
  logic [2:0][7:0]  z_awlen, z_arlen;
  logic [2:0][7:0]  z_wstrb;
  logic [2:0][1:0]  z_bresp, z_rresp;
  logic [2:0][3:0]  z_arid, z_rid;
  logic [2:0]       z_awvalid, z_awready, z_wlast, z_wvalid, z_wready, z_bvalid, z_bready;
  logic [2:0]       z_arvalid, z_arready, z_rlast, z_rvalid, z_rready;

  rv64_axi_xbar u_xbar (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (awaddr), .s_awlen (awlen), .s_awvalid (awvalid), .s_awready (awready),
    .s_wdata (wdata), .s_wstrb (wstrb), .s_wlast (wlast), .s_wvalid (wvalid), .s_wready (wready),
    .s_bresp (bresp), .s_bvalid (bvalid), .s_bready (bready),
    .s_arid (arid), .s_araddr (araddr), .s_arlen (arlen), .s_arvalid (arvalid), .s_arready (arready),
    .s_rid (rid), .s_rdata (rdata), .s_rresp (rresp), .s_rlast (rlast), .s_rvalid (rvalid), .s_rready (rready),
    .m_awaddr (z_awaddr), .m_awlen (z_awlen), .m_awvalid (z_awvalid), .m_awready (z_awready),
    .m_wdata (z_wdata), .m_wstrb (z_wstrb), .m_wlast (z_wlast), .m_wvalid (z_wvalid),
    .m_wready (z_wready), .m_bresp (z_bresp), .m_bvalid (z_bvalid), .m_bready (z_bready),
    .m_arid (z_arid), .m_araddr (z_araddr), .m_arlen (z_arlen), .m_arvalid (z_arvalid), .m_arready (z_arready),
    .m_rid (z_rid), .m_rdata (z_rdata), .m_rresp (z_rresp), .m_rlast (z_rlast), .m_rvalid (z_rvalid),
    .m_rready (z_rready)
  );


  // The core's memory port: one side of the hub
  rv64_hub_port u_port0 (.d_kind (kind0), .d_way (ways0), .arid (z_arid[0]), .arlen_i (z_arlen[0]), .arlen (s_arlen[0]),
                         .arkind (s_arkind[0]), .arway (s_arway[0]));
  assign {s_arvalid[0], s_araddr[0], s_arid[0], s_rready[0]} = {z_arvalid[0], z_araddr[0], z_arid[0], z_rready[0]};
  assign {s_awvalid[0], s_awaddr[0], s_awlen[0], s_wvalid[0], s_wdata[0], s_wstrb[0], s_wlast[0], s_bready[0]} =
         {z_awvalid[0], z_awaddr[0], z_awlen[0], z_wvalid[0], z_wdata[0], z_wstrb[0], z_wlast[0], z_bready[0]};
  assign {z_arready[0], z_rvalid[0], z_rid[0], z_rdata[0], z_rlast[0], z_rresp[0]} = {s_arready[0], s_rvalid[0], s_rid, s_rdata, s_rlast, 2'b0};
  assign {z_awready[0], z_wready[0], z_bvalid[0], z_bresp[0]} = {s_awready[0], s_wready[0], s_bvalid[0], 2'b0};

  rv64_clint u_clint (
    .clk (clk), .rst_n (rst_n), .sel (1'b1), .addr (c_addr[15:0]), .we (c_we),
    .be (c_be), .wdata (c_wdata), .rdata (c_rdata), .mtime (mtime), .msip (msip), .mtip (mtip)
  );

  // ----------------------------------------------------- slave 2: test I/O
  logic        t_we, t_re, t_plic, t_uart, t_test, t_dma;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] t_wdata;                        // low word used
  logic [31:0] t_addr;                         // only [26], [21:12], [11:3] decoded
  logic [7:0]  t_be;
  /* verilator lint_on UNUSEDSIGNAL */

  // -------------------------------------------------------- slave 1: CLINT
  logic [31:0] c_addr;
  logic [63:0] c_wdata, c_rdata;
  logic        c_we;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        c_re;                           // (reading the CLINT changes nothing)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]  c_be;

  rv64_axi_regs u_clint_regs (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (z_awaddr[1]), .s_awlen (z_awlen[1]), .s_awvalid (z_awvalid[1]),
    .s_awready (z_awready[1]), .s_wdata (z_wdata[1]), .s_wstrb (z_wstrb[1]),
    .s_wlast (z_wlast[1]), .s_wvalid (z_wvalid[1]), .s_wready (z_wready[1]),
    .s_bresp (z_bresp[1]), .s_bvalid (z_bvalid[1]), .s_bready (z_bready[1]),
    .s_arid (z_arid[1]), .s_araddr (z_araddr[1]), .s_arlen (z_arlen[1]), .s_arsize (arsize), .s_arvalid (z_arvalid[1]),
    .s_arready (z_arready[1]), .s_rid (z_rid[1]), .s_rdata (z_rdata[1]), .s_rresp (z_rresp[1]),
    .s_rlast (z_rlast[1]), .s_rvalid (z_rvalid[1]), .s_rready (z_rready[1]),
    .reg_addr (c_addr), .reg_we (c_we), .reg_re (c_re), .reg_wdata (c_wdata), .reg_be (c_be),
    .reg_wait (1'b0), .reg_rdata (c_rdata)
  );

  rv64_axi_regs u_io_regs (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (z_awaddr[2]), .s_awlen (z_awlen[2]), .s_awvalid (z_awvalid[2]),
    .s_awready (z_awready[2]), .s_wdata (z_wdata[2]), .s_wstrb (z_wstrb[2]),
    .s_wlast (z_wlast[2]), .s_wvalid (z_wvalid[2]), .s_wready (z_wready[2]),
    .s_bresp (z_bresp[2]), .s_bvalid (z_bvalid[2]), .s_bready (z_bready[2]),
    .s_arid (z_arid[2]), .s_araddr (z_araddr[2]), .s_arlen (z_arlen[2]), .s_arsize (arsize), .s_arvalid (z_arvalid[2]),
    .s_arready (z_arready[2]), .s_rid (z_rid[2]), .s_rdata (z_rdata[2]), .s_rresp (z_rresp[2]),
    .s_rlast (z_rlast[2]), .s_rvalid (z_rvalid[2]), .s_rready (z_rready[2]),
    .reg_addr (t_addr), .reg_we (t_we), .reg_re (t_re), .reg_wdata (t_wdata), .reg_be (t_be),
    .reg_wait (1'b0),
    .reg_rdata (t_plic ? plic_rdata : t_uart ? {56'b0, uart_rdata} : 64'b0)
  );

  logic [7:0]  uart_rdata;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] uart_divisor;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        uart_irq;
  logic [63:0] plic_rdata;
  assign t_plic = t_addr[26];
  assign t_uart = !t_plic && t_addr[12];
  assign t_dma  = !t_plic && !t_addr[12] && t_addr[13];
  assign t_test = !t_plic && !t_addr[12] && !t_addr[13];

  rv64_uart u_uart (
    .clk (clk), .rst_n (rst_n), .addr (t_addr[5:3]), .we (t_we && t_uart && t_be[0]),
    .re (t_re && t_uart && t_be[0]), .wdata (t_wdata[7:0]), .rdata (uart_rdata), .irq (uart_irq),
    .tx_valid (uart_tx_valid), .tx_data (uart_tx_data), .tx_ready (1'b1), .tx_idle (1'b1),
    .rx_valid (uart_rx_valid), .rx_data (uart_rx_data), .divisor (uart_divisor)
  );

  rv64_plic #(.SOURCES(8)) u_plic (
    .clk (clk), .rst_n (rst_n), .src ({6'b0, uart_irq, 1'b0}),
    .addr (t_addr[21:3]), .we (t_we && t_plic), .re (t_re && t_plic), .be (t_be),
    .wdata (t_wdata), .rdata (plic_rdata), .irq_m (plic_m), .irq_s (plic_s)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tohost_valid <= 1'b0;
      tohost_data  <= 32'b0;
      sig_valid    <= 1'b0;
      sig_data     <= 32'b0;
      irq_ack      <= 1'b0;
    end else begin
      // registers are the low words of doublewords 0, 1, 2
      tohost_valid <= t_we && t_be[0] && t_test && (t_addr[4:3] == 2'd0);
      sig_valid    <= t_we && t_be[0] && t_test && (t_addr[4:3] == 2'd1);
      irq_ack      <= t_we && t_be[0] && t_test && (t_addr[4:3] == 2'd2);
      if (t_we && t_be[0] && t_test && t_addr[4:3] == 2'd0) tohost_data <= t_wdata[31:0];
      if (t_we && t_be[0] && t_test && t_addr[4:3] == 2'd1) sig_data    <= t_wdata[31:0];
    end
  end

  // ============================================================== the peer, hub, L2
  for (genvar c = 1; c < 2; c++) begin : g_peer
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
      .clk (clk), .rst_n (rst_n), .ld_req (q_ld_req), .ld_addr (q_ld_addr), .ld_miss_ok (q_ld_miss_ok), .ld_f3 (3'd3), .ld_box (1'b0),
      .ld_hit (q_ld_hit), .ld_data (q_ld_data), .ld_val (ld_val), .ld_fw (64'b0), .ld_fwm (8'b0), .ld_wait (q_ld_wait), .ld_mshr (q_ld_mshr),
      .st_req (q_st_req), .st_addr (q_st_addr), .st_data (q_st_data), .st_be (q_st_be), .st_full (q_st_full), .st_soon (q_st_soon),
      .st_ack (q_st_ack), .pf_req (q_pf_req), .pf_addr (q_pf_addr), .pf_done (q_pf_done), .pf_full (1'b0), .hp_req (q_hp_req), .hp_line (q_hp_line),
      .hp_done (q_hp_done), .fill_valid (q_fill_valid), .fill_mshr (q_fill_mshr), .fill_beat (q_fill_beat), .fill_data (q_fill_data),
      .sp_req (q_sp_req), .sp_flush (q_sp_flush), .sp_cbo (q_sp_cbo), .sp_amo (q_sp_amo), .sp_we (q_sp_we), .sp_addr (q_sp_addr),
      .sp_wdata (q_sp_wdata), .sp_be (q_sp_be), .sp_amo_op (q_sp_amo_op), .sp_amo_d (q_sp_amo_d), .sp_soon (q_sp_soon),
      .sp_done (q_sp_done), .sp_rdata (q_sp_rdata), .sp_wrote (q_sp_wrote), .sp_new (q_sp_new), .miss_event (miss_event),
      .rd_req (rd_req), .rd_addr (rd_addr), .rd_sent (rd_sent), .rd_valid (rd_valid), .rd_id (rd_id), .rd_beat (rd_beat), .rd_data (q_r_data),
      .ur_req (ur_req), .ur_valid (ur_valid), .wr_req (wr_req), .wr_burst (wr_burst), .wr_addr (wr_addr), .wr_strb (wr_strb),
      .wr_beat (w_beat), .wr_data (wr_data), .wr_sent (wr_sent), .wr_ack (wr_ack),
      .rd_kind (rd_kind), .rd_ways (rd_ways), .rd_excl (s_rexcl), .own_valid (s_ownvalid[c]), .own_id (s_ownid),
      .wr_aw (awvalid && awready && wr_burst), .pb_valid (p_valid[c]), .pb_ready (p_ready[c]), .pb_line (p_line[c]), .pb_take (p_take[c]),
      .pb_id (p_id[c]), .an_valid (a_valid[c]), .an_id (a_id[c]), .an_kept (a_kept[c]), .lost_valid (q_lost_valid), .lost_line (q_lost_line)
    );
    always @(posedge clk) if (rst_n && q_ld_hit && ld_val != q_ld_data) $fatal(1, "core %0d: ld_val isn't ld_data", c);
    logic [7:0]  awlen, arlen, wstrb, len_i;
    logic [3:0]  awid, arid, rid, awcache, arcache;
    logic [2:0]  awsize, arsize, awprot, arprot;
    logic [1:0]  awburst, arburst, bresp, rresp, w_beat;
    logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready, arvalid, arready, rlast, rvalid, rready;

    rv64_biu #(.MSHRS (4), .IMSHRS (4)) u_biu (
      .clk (clk), .rst_n (rst_n),
      .d_req (rd_req), .d_addr (rd_addr), .d_sent (rd_sent), .d_rvalid (rd_valid), .d_rid (rd_id), .d_rbeat (rd_beat),
      .u_req (ur_req), .u_addr (q_sp_addr), .u_be (q_sp_be), .u_rvalid (ur_valid),
      .w_req (wr_req), .w_burst (wr_burst), .w_addr (wr_addr), .w_strb (wr_strb), .w_beat (w_beat), .w_data (wr_data),
      .w_sent (wr_sent), .w_ack (wr_ack),
      .i_req (q_i_req), .i_addr (q_i_addr), .i_sent (q_i_sent), .i_rvalid (q_i_rvalid), .i_rid (q_i_rid), .i_rbeat (q_i_rbeat),
      .r_data (q_r_data),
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
  logic [1:0]  l_bresp, l_rresp, y_bresp, y_rresp;

  rv64_hub u_hub (
    .m_arready (x_arready), .m_awready (x_awready), .m_wready (x_wready), .m_rvalid (x_rvalid), .m_rready (x_rready), .m_rid (x_rid),
    .m_rdata (x_rdata), .m_rlast (x_rlast), .m_bvalid (x_bvalid), .m_bready (x_bready), .*
  );

  rv64_l2 #(.KB (L2_KB), .IDW (5)) u_l2 (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (m_awaddr), .s_awlen (m_awlen), .s_awvalid (m_awvalid), .s_awready (x_awready),
    .s_wdata (m_wdata), .s_wstrb (m_wstrb), .s_wlast (m_wlast), .s_wvalid (m_wvalid), .s_wready (x_wready),
    .s_bresp (l_bresp), .s_bvalid (x_bvalid), .s_bready (x_bready),
    .s_arid (m_arid), .s_arkill (m_arkill), .s_araddr (m_araddr), .s_arlen (m_arlen), .s_arvalid (m_arvalid), .s_arready (x_arready),
    .s_rid (x_rid), .s_rdata (x_rdata), .s_rresp (l_rresp), .s_rlast (x_rlast), .s_rvalid (x_rvalid), .s_rready (x_rready),
    .m_awaddr (y_awaddr), .m_awlen (y_awlen), .m_awvalid (y_awvalid), .m_awready (y_awready),
    .m_wdata (y_wdata), .m_wstrb (y_wstrb), .m_wlast (y_wlast), .m_wvalid (y_wvalid), .m_wready (y_wready),
    .m_bvalid (y_bvalid), .m_bready (y_bready),
    .m_arid (y_arid), .m_araddr (y_araddr), .m_arlen (y_arlen), .m_arvalid (y_arvalid), .m_arready (y_arready),
    .m_rid (y_rid), .m_rdata (y_rdata), .m_rvalid (y_rvalid), .m_rready (y_rready)
  );

  rv64_axi_mem_sim #(.ADDR_WIDTH (RAM_ADDR_WIDTH)) u_mem (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (y_awaddr), .s_awlen (y_awlen), .s_awvalid (y_awvalid), .s_awready (y_awready),
    .s_wdata (y_wdata), .s_wstrb (y_wstrb), .s_wlast (y_wlast), .s_wvalid (y_wvalid), .s_wready (y_wready),
    .s_bresp (y_bresp), .s_bvalid (y_bvalid), .s_bready (y_bready),
    .s_arid (y_arid), .s_araddr (y_araddr), .s_arlen (y_arlen), .s_arvalid (y_arvalid), .s_arready (y_arready),
    .s_rid (y_rid), .s_rdata (y_rdata), .s_rresp (y_rresp), .s_rlast (y_rlast), .s_rvalid (y_rvalid), .s_rready (y_rready)
  );

endmodule
