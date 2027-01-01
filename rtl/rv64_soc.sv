// rv64_soc.sv - simulation top: dual-issue core + AXI4 interconnect +
//                random-latency memory + CLINT + test I/O
//
// Memory map (AXI slaves)
//   0x0200_0000 ... 0x0200_FFFF : CLINT (msip, mtimecmp, mtime)
//   0x8000_0000 ...             : RAM, 2 MiB aliased (rv64_axi_mem_sim,
//                                 latency set by +mem_maxlat / +mem_seed)
//   0xF000_0000  (W)  TOHOST  - test status (low word); writing it ends the
//                               test (1 = pass, (n<<1)|1 = fail in test n)
//   0xF000_0008  (W)  SIGOUT  - each word written (low word) is streamed to
//                               the testbench
//   0xF000_0010  (W)  IRQACK  - pulses irq_ack (testbench drops ext_irq)
//   0xF000_1000 ... 0xF000_103F : UART (rv64_uart, 8 bytes per register); the
//                                 testbench gets and sends whole bytes
//   0xF000_2000 ... 0xF000_201F : a device that copies memory behind the caches
//                                 (doublewords): +0 from, +8 to, +16 how many (starts it),
//                                 +24 a read that is answered when it is done
//   0xF400_0000 ... 0xF7FF_FFFF : PLIC (rv64_plic). Source 1 is the UART
// The core caches RAM; CLINT and 0xF... accesses are uncached.

module rv64_soc #(
  parameter logic [63:0] RESET_PC       = 64'h8000_0000,
  parameter int          RAM_ADDR_WIDTH = 18,
  parameter int          MUL_LATENCY    = 2,
  parameter bit          OOO            = 1'b0,     // 1: out-of-order core
  parameter bit          FPU            = 1'b1,     // F and D
  parameter int          IC_KB          = OOO ? rv64_pkg::OOO_IC_KB : 16,     // caches: 4, 8 or 16 KiB; I$ also 32
  parameter int          DC_KB          = 16,
  parameter int          IC_MSHRS       = 4,        // I$ refills in flight
  parameter int          DPF            = 4,        // loads in equal steps fetched so many ahead (0: off)
  parameter int          BP_CKPTS       = OOO ? 32 : 16,
  parameter int          ROB            = 32,       // its reorder buffer entries
  parameter int          WIDTH          = OOO ? 3 : 2,   // instructions per cycle (out-of-order: 2 or 3)
  parameter int          L2_KB          = 0,        // second-level cache (0: none), its ways, ...
  parameter int          L2_WAYS        = 4,
  parameter int          L2_PF          = 4,        // ... lines it prefetches ahead
  parameter int          IC_PF          = (L2_KB != 0) ? 1 : 2  // I$ lines prefetched ahead: fewer if a refill is quick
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
  output logic        bp_mispredict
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

  // 2-flop synchronizer for the asynchronous external interrupt pin
  logic [1:0]  ext_irq_sync;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ext_irq_sync <= 2'b00;
    else        ext_irq_sync <= {ext_irq_sync[0], ext_irq};
  end

  // The core: in-order (rv64_core) or out-of-order (rv64_ooo_core)
  if (OOO) begin : g_ooo
    rv64_ooo_core #(.RESET_PC(RESET_PC), .BP_CKPTS(BP_CKPTS), .ROB(ROB), .W(WIDTH), .FPU(FPU),
                    .IC_KB(IC_KB), .DC_KB(DC_KB), .IC_MSHRS(IC_MSHRS), .IC_PF(IC_PF), .DPF(DPF)) u_core (
      // (one core)
      .co_excl (1'b0), .co_own (1'b0), .co_own_id (2'd0), .co_pb_valid (1'b0), .co_pb_line (27'd0), .co_pb_take (1'b0), .co_pb_id (4'd0),
      /* verilator lint_off PINCONNECTEMPTY */
      .co_kind (), .co_ways (), .co_pb_ready (), .co_an_valid (), .co_an_id (), .co_an_kept (),
      /* verilator lint_on PINCONNECTEMPTY */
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
  end else begin : g_ino
    assign retire_rd1[5]  = 1'b0;                // lane 1 has no floating point
    assign retire_fflags  = 5'b0;
    assign retire_fflags1 = 5'b0;
    rv64_core #(.RESET_PC(RESET_PC), .MUL_LATENCY(MUL_LATENCY), .BP_CKPTS(BP_CKPTS), .FPU(FPU),
                .IC_KB(IC_KB), .DC_KB(DC_KB), .IC_MSHRS(IC_MSHRS), .IC_PF(IC_PF), .DPF(DPF)) u_core (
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
      .retire_we (retire_we), .retire_rd (retire_rd), .retire_wdata (retire_wdata),
      .retire_late (retire_late), .retire_lid (retire_lid), .late_wb_valid (late_wb_valid),
      .late_wb_lid (late_wb_lid), .late_wb_data (late_wb_data),
      .retire_fp (retire_fp), .retire_fid (retire_fid), .fp_wb_valid (fp_wb_valid),
      .fp_wb_id (fp_wb_id), .fp_wb_data (fp_wb_data), .fp_wb_fflags (fp_wb_fflags),
      .retire_st (retire_st), .retire_st_addr (retire_st_addr), .retire_st_be (retire_st_be),
      .retire_st_data (retire_st_data), .retire_pc1 (retire_pc1), .retire_we1 (retire_we1),
      .retire_rd1 (retire_rd1[4:0]), .retire_wdata1 (retire_wdata1),
      .retire_inst1 (retire_inst1), .retire_swap (retire_swap),
      .retire_st1 (retire_st1), .retire_st_addr1 (retire_st_addr1), .retire_st_data1 (retire_st_data1),
      .trap_valid (trap_valid), .trap_cause (trap_cause), .trap_pc (trap_pc),
      .trap_instret (trap_instret), .bp_mispredict (bp_mispredict),
      .irq_software (msip), .irq_timer (mtip), .irq_external (ext_irq_sync[1] || plic_m),
      .irq_external_s (plic_s),
      .mtime (mtime)
    );
    assign retire_st_be1   = 8'hFF;              // (lane 1 stores doublewords only)
    assign {retire_valid2, retire_pc2, retire_inst2, retire_we2, retire_rd2, retire_fflags2,
            retire_wdata2, retire_st2, retire_st_addr2, retire_st_be2, retire_st_data2} = '0;
  end

  rv64_axi_check u_axi_check (
    .clk (clk), .rst_n (rst_n),
    .awaddr (awaddr), .awlen (awlen), .awsize (awsize), .awvalid (awvalid), .awready (awready),
    .wdata (wdata), .wstrb (wstrb), .wlast (wlast), .wvalid (wvalid), .wready (wready),
    .bvalid (bvalid), .bready (bready),
    .arid (arid), .araddr (araddr), .arlen (arlen), .arsize (arsize),
    .arvalid (arvalid), .arready (arready),
    .rid (rid), .rlast (rlast), .rvalid (rvalid), .rready (rready)
  );

  // ------------------------------------------------------------ interconnect
  logic [2:0][31:0] s_awaddr, s_araddr;
  logic [2:0][63:0] s_wdata, s_rdata;
  logic [2:0][7:0]  s_awlen, s_arlen;
  logic [2:0][7:0]  s_wstrb;
  logic [2:0][1:0]  s_bresp, s_rresp;
  logic [2:0][3:0]  s_arid, s_rid;
  logic [2:0]       s_awvalid, s_awready, s_wlast, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [2:0]       s_arvalid, s_arready, s_rlast, s_rvalid, s_rready;

  rv64_axi_xbar u_xbar (
    .clk (clk), .rst_n (rst_n),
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

  // ---------------------------------------------------------- slave 0: RAM
  // Test I/O (slave 2, below): its register port
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] c_addr_hi;
  assign c_addr_hi = c_addr[31:16];
  /* verilator lint_on UNUSEDSIGNAL */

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
  logic [31:0] dma_src, dma_dst;
  logic        dma_busy;

  // The copying device: a master of its own, beside the core
  logic [31:0] v_awaddr, v_araddr;
  logic [63:0] v_wdata;
  logic [7:0]  v_awlen, v_arlen, v_wstrb;
  logic        v_awvalid, v_awready, v_wlast, v_wvalid, v_wready, v_bvalid, v_bready;
  logic [3:0]  v_arid;
  logic        v_arvalid, v_arready, v_rvalid, v_rready;
  logic        dma_go;
  assign dma_go = t_we && t_dma && t_addr[4:3] == 2'd2;

  rv64_axi_copy u_copy (
    .clk (clk), .rst_n (rst_n), .go (dma_go), .src (dma_src), .dst (dma_dst), .n (t_wdata[15:0]), .busy (dma_busy),
    .m_awaddr (v_awaddr), .m_awlen (v_awlen), .m_awvalid (v_awvalid), .m_awready (v_awready),
    .m_wdata (v_wdata), .m_wstrb (v_wstrb), .m_wlast (v_wlast), .m_wvalid (v_wvalid), .m_wready (v_wready),
    .m_bvalid (v_bvalid), .m_bready (v_bready),
    .m_arid (v_arid), .m_araddr (v_araddr), .m_arlen (v_arlen), .m_arvalid (v_arvalid), .m_arready (v_arready),
    .m_rdata (s_rdata[0]), .m_rlast (s_rlast[0]), .m_rvalid (v_rvalid), .m_rready (v_rready)
  );

  rv64_axi_check u_copy_check (
    .clk (clk), .rst_n (rst_n),
    .awaddr (v_awaddr), .awlen (v_awlen), .awsize (3'd3), .awvalid (v_awvalid), .awready (v_awready),
    .wdata (v_wdata), .wstrb (v_wstrb), .wlast (v_wlast), .wvalid (v_wvalid), .wready (v_wready),
    .bvalid (v_bvalid), .bready (v_bready),
    .arid (v_arid), .araddr (v_araddr), .arlen (v_arlen), .arsize (3'd3), .arvalid (v_arvalid), .arready (v_arready),
    .rid (s_rid[0]), .rlast (s_rlast[0]), .rvalid (v_rvalid), .rready (v_rready)
  );

  // x_: what reaches the RAM, from both. y_: what reaches the memory behind the second-level cache
  logic [31:0] x_awaddr, x_araddr, y_awaddr, y_araddr;
  logic [63:0] x_wdata, y_wdata, y_rdata;
  logic [7:0]  x_awlen, x_arlen, x_wstrb, y_awlen, y_arlen, y_wstrb;
  logic        x_awvalid, x_awready, x_wlast, x_wvalid, x_wready, x_bvalid, x_bready;
  logic        x_arvalid, x_arready, x_rvalid, x_rready;
  logic        y_awvalid, y_awready, y_wlast, y_wvalid, y_wready, y_bvalid, y_bready;
  logic        y_arvalid, y_arready, y_rvalid, y_rready, y_rlast;
  logic [3:0]  x_arid, y_arid, y_rid;
  logic [1:0]  y_bresp, y_rresp;

  rv64_axi_merge u_merge (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr ({v_awaddr, s_awaddr[0]}), .s_awlen ({v_awlen, s_awlen[0]}),
    .s_awvalid ({v_awvalid, s_awvalid[0]}), .s_awready ({v_awready, s_awready[0]}),
    .s_wdata ({v_wdata, s_wdata[0]}), .s_wstrb ({v_wstrb, s_wstrb[0]}), .s_wlast ({v_wlast, s_wlast[0]}),
    .s_wvalid ({v_wvalid, s_wvalid[0]}), .s_wready ({v_wready, s_wready[0]}),
    .s_bvalid ({v_bvalid, s_bvalid[0]}), .s_bready ({v_bready, s_bready[0]}),
    .s_arid ({v_arid, s_arid[0]}), .s_araddr ({v_araddr, s_araddr[0]}), .s_arlen ({v_arlen, s_arlen[0]}),
    .s_arvalid ({v_arvalid, s_arvalid[0]}), .s_arready ({v_arready, s_arready[0]}),
    .s_rvalid ({v_rvalid, s_rvalid[0]}), .s_rready ({v_rready, s_rready[0]}),
    .m_awaddr (x_awaddr), .m_awlen (x_awlen), .m_awvalid (x_awvalid), .m_awready (x_awready),
    .m_wdata (x_wdata), .m_wstrb (x_wstrb), .m_wlast (x_wlast), .m_wvalid (x_wvalid), .m_wready (x_wready),
    .m_bvalid (x_bvalid), .m_bready (x_bready),
    .m_arid (x_arid), .m_araddr (x_araddr), .m_arlen (x_arlen), .m_arvalid (x_arvalid), .m_arready (x_arready),
    .m_rid (s_rid[0]), .m_rvalid (x_rvalid), .m_rready (x_rready)
  );

  if (L2_KB != 0) begin : g_l2
    rv64_l2 #(.KB (L2_KB), .WAYS (L2_WAYS), .PREFETCH (L2_PF)) u_l2 (
      .clk (clk), .rst_n (rst_n),
      .s_awaddr (x_awaddr), .s_awlen (x_awlen), .s_awvalid (x_awvalid), .s_awready (x_awready),
      .s_wdata (x_wdata), .s_wstrb (x_wstrb), .s_wlast (x_wlast), .s_wvalid (x_wvalid), .s_wready (x_wready),
      .s_bresp (s_bresp[0]), .s_bvalid (x_bvalid), .s_bready (x_bready),
      .s_arid (x_arid), .s_arkill (1'b0), .s_araddr (x_araddr), .s_arlen (x_arlen), .s_arvalid (x_arvalid), .s_arready (x_arready),
      .s_rid (s_rid[0]), .s_rdata (s_rdata[0]), .s_rresp (s_rresp[0]), .s_rlast (s_rlast[0]),
      .s_rvalid (x_rvalid), .s_rready (x_rready),
      .m_awaddr (y_awaddr), .m_awlen (y_awlen), .m_awvalid (y_awvalid), .m_awready (y_awready),
      .m_wdata (y_wdata), .m_wstrb (y_wstrb), .m_wlast (y_wlast), .m_wvalid (y_wvalid), .m_wready (y_wready),
      .m_bvalid (y_bvalid), .m_bready (y_bready),
      .m_arid (y_arid), .m_araddr (y_araddr), .m_arlen (y_arlen), .m_arvalid (y_arvalid), .m_arready (y_arready),
      .m_rid (y_rid), .m_rdata (y_rdata), .m_rvalid (y_rvalid), .m_rready (y_rready)
    );
    rv64_axi_check u_mem_check (
      .clk (clk), .rst_n (rst_n),
      .awaddr (y_awaddr), .awlen (y_awlen), .awsize (3'd3), .awvalid (y_awvalid), .awready (y_awready),
      .wdata (y_wdata), .wstrb (y_wstrb), .wlast (y_wlast), .wvalid (y_wvalid), .wready (y_wready),
      .bvalid (y_bvalid), .bready (y_bready),
      .arid (y_arid), .araddr (y_araddr), .arlen (y_arlen), .arsize (3'd3), .arvalid (y_arvalid), .arready (y_arready),
      .rid (y_rid), .rlast (y_rlast), .rvalid (y_rvalid), .rready (y_rready)
    );
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0] unused;
    assign unused = {y_bresp, y_rresp};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_no_l2
    assign {y_awaddr, y_awlen, y_awvalid, y_wdata, y_wstrb, y_wlast, y_wvalid, y_bready} =
           {x_awaddr, x_awlen, x_awvalid, x_wdata, x_wstrb, x_wlast, x_wvalid, x_bready};
    assign {y_arid, y_araddr, y_arlen, y_arvalid, y_rready} = {x_arid, x_araddr, x_arlen, x_arvalid, x_rready};
    assign {x_awready, x_wready, x_bvalid, x_arready, x_rvalid} = {y_awready, y_wready, y_bvalid, y_arready, y_rvalid};
    assign {s_bresp[0], s_rid[0], s_rdata[0], s_rresp[0], s_rlast[0]} = {y_bresp, y_rid, y_rdata, y_rresp, y_rlast};
  end

  rv64_axi_mem_sim #(.ADDR_WIDTH (RAM_ADDR_WIDTH)) u_mem (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (y_awaddr), .s_awlen (y_awlen), .s_awvalid (y_awvalid), .s_awready (y_awready),
    .s_wdata (y_wdata), .s_wstrb (y_wstrb), .s_wlast (y_wlast), .s_wvalid (y_wvalid), .s_wready (y_wready),
    .s_bresp (y_bresp), .s_bvalid (y_bvalid), .s_bready (y_bready),
    .s_arid (y_arid), .s_araddr (y_araddr), .s_arlen (y_arlen), .s_arvalid (y_arvalid), .s_arready (y_arready),
    .s_rid (y_rid), .s_rdata (y_rdata), .s_rresp (y_rresp), .s_rlast (y_rlast), .s_rvalid (y_rvalid), .s_rready (y_rready)
  );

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

  rv64_axi_regs u_io_regs (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (s_awaddr[2]), .s_awlen (s_awlen[2]), .s_awvalid (s_awvalid[2]),
    .s_awready (s_awready[2]), .s_wdata (s_wdata[2]), .s_wstrb (s_wstrb[2]),
    .s_wlast (s_wlast[2]), .s_wvalid (s_wvalid[2]), .s_wready (s_wready[2]),
    .s_bresp (s_bresp[2]), .s_bvalid (s_bvalid[2]), .s_bready (s_bready[2]),
    .s_arid (s_arid[2]), .s_araddr (s_araddr[2]), .s_arlen (s_arlen[2]), .s_arsize (arsize), .s_arvalid (s_arvalid[2]),
    .s_arready (s_arready[2]), .s_rid (s_rid[2]), .s_rdata (s_rdata[2]), .s_rresp (s_rresp[2]),
    .s_rlast (s_rlast[2]), .s_rvalid (s_rvalid[2]), .s_rready (s_rready[2]),
    .reg_addr (t_addr), .reg_we (t_we), .reg_re (t_re), .reg_wdata (t_wdata), .reg_be (t_be),
    .reg_wait (t_dma && t_addr[4:3] == 2'd3 && dma_busy),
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
      dma_src      <= 32'b0;
      dma_dst      <= 32'b0;
    end else begin
      if (t_we && t_dma && t_addr[4:3] == 2'd0) dma_src <= t_wdata[31:0];
      if (t_we && t_dma && t_addr[4:3] == 2'd1) dma_dst <= t_wdata[31:0];
      // registers are the low words of doublewords 0, 1, 2
      tohost_valid <= t_we && t_be[0] && t_test && (t_addr[4:3] == 2'd0);
      sig_valid    <= t_we && t_be[0] && t_test && (t_addr[4:3] == 2'd1);
      irq_ack      <= t_we && t_be[0] && t_test && (t_addr[4:3] == 2'd2);
      if (t_we && t_be[0] && t_test && t_addr[4:3] == 2'd0) tohost_data <= t_wdata[31:0];
      if (t_we && t_be[0] && t_test && t_addr[4:3] == 2'd1) sig_data    <= t_wdata[31:0];
    end
  end

endmodule
