// rv64_board.v - rv64_board_top for Vivado's block design
//
// Vivado takes a module reference only if its top is Verilog, not SystemVerilog. The names and attributes
// make it recognise the AXI ports; nothing else happens here.

module rv64_board #(
  parameter OOO    = 1,
  parameter FPU    = 1,
  parameter L2_KB  = 512,
  parameter L2_URAM = 0,
  parameter ROB    = 32,
  parameter CLK_HZ = 100000000
)(
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF S_AXI_CTL:S_AXI_MEM:M_AXI, ASSOCIATED_RESET rst_n" *)
  input  wire        clk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rst_n RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input  wire        rst_n,
  input  wire        mem_ok,

  input  wire [15:0] S_AXI_CTL_awaddr,
  input  wire [2:0]  S_AXI_CTL_awprot,
  input  wire        S_AXI_CTL_awvalid,
  output wire        S_AXI_CTL_awready,
  input  wire [31:0] S_AXI_CTL_wdata,
  input  wire [3:0]  S_AXI_CTL_wstrb,
  input  wire        S_AXI_CTL_wvalid,
  output wire        S_AXI_CTL_wready,
  output wire [1:0]  S_AXI_CTL_bresp,
  output wire        S_AXI_CTL_bvalid,
  input  wire        S_AXI_CTL_bready,
  input  wire [15:0] S_AXI_CTL_araddr,
  input  wire [2:0]  S_AXI_CTL_arprot,
  input  wire        S_AXI_CTL_arvalid,
  output wire        S_AXI_CTL_arready,
  output wire [31:0] S_AXI_CTL_rdata,
  output wire [1:0]  S_AXI_CTL_rresp,
  output wire        S_AXI_CTL_rvalid,
  input  wire        S_AXI_CTL_rready,

  input  wire [31:0] S_AXI_MEM_awaddr,
  input  wire [7:0]  S_AXI_MEM_awlen,
  input  wire [2:0]  S_AXI_MEM_awsize,
  input  wire [1:0]  S_AXI_MEM_awburst,
  input  wire [3:0]  S_AXI_MEM_awcache,
  input  wire [2:0]  S_AXI_MEM_awprot,
  input  wire        S_AXI_MEM_awvalid,
  output wire        S_AXI_MEM_awready,
  input  wire [63:0] S_AXI_MEM_wdata,
  input  wire [7:0]  S_AXI_MEM_wstrb,
  input  wire        S_AXI_MEM_wlast,
  input  wire        S_AXI_MEM_wvalid,
  output wire        S_AXI_MEM_wready,
  output wire [1:0]  S_AXI_MEM_bresp,
  output wire        S_AXI_MEM_bvalid,
  input  wire        S_AXI_MEM_bready,
  input  wire [31:0] S_AXI_MEM_araddr,
  input  wire [7:0]  S_AXI_MEM_arlen,
  input  wire [2:0]  S_AXI_MEM_arsize,
  input  wire [1:0]  S_AXI_MEM_arburst,
  input  wire [3:0]  S_AXI_MEM_arcache,
  input  wire [2:0]  S_AXI_MEM_arprot,
  input  wire        S_AXI_MEM_arvalid,
  output wire        S_AXI_MEM_arready,
  output wire [63:0] S_AXI_MEM_rdata,
  output wire [1:0]  S_AXI_MEM_rresp,
  output wire        S_AXI_MEM_rlast,
  output wire        S_AXI_MEM_rvalid,
  input  wire        S_AXI_MEM_rready,

  output wire [3:0]  M_AXI_awid,
  output wire [31:0] M_AXI_awaddr,
  output wire [7:0]  M_AXI_awlen,
  output wire [2:0]  M_AXI_awsize,
  output wire [1:0]  M_AXI_awburst,
  output wire [3:0]  M_AXI_awcache,
  output wire [2:0]  M_AXI_awprot,
  output wire        M_AXI_awvalid,
  input  wire        M_AXI_awready,
  output wire [63:0] M_AXI_wdata,
  output wire [7:0]  M_AXI_wstrb,
  output wire        M_AXI_wlast,
  output wire        M_AXI_wvalid,
  input  wire        M_AXI_wready,
  input  wire [3:0]  M_AXI_bid,
  input  wire [1:0]  M_AXI_bresp,
  input  wire        M_AXI_bvalid,
  output wire        M_AXI_bready,
  output wire [3:0]  M_AXI_arid,
  output wire [31:0] M_AXI_araddr,
  output wire [7:0]  M_AXI_arlen,
  output wire [2:0]  M_AXI_arsize,
  output wire [1:0]  M_AXI_arburst,
  output wire [3:0]  M_AXI_arcache,
  output wire [2:0]  M_AXI_arprot,
  output wire        M_AXI_arvalid,
  input  wire        M_AXI_arready,
  input  wire [3:0]  M_AXI_rid,
  input  wire [63:0] M_AXI_rdata,
  input  wire [1:0]  M_AXI_rresp,
  input  wire        M_AXI_rlast,
  input  wire        M_AXI_rvalid,
  output wire        M_AXI_rready,

  output wire        irq_host,
  output wire [3:0]  led
);

  assign M_AXI_awid    = 4'd0;
  assign M_AXI_awsize  = 3'd3;
  assign M_AXI_arsize  = 3'd3;
  assign M_AXI_awburst = 2'b01;
  assign M_AXI_arburst = 2'b01;
  assign M_AXI_awcache = 4'b0011;                // normal memory: may be merged and widened
  assign M_AXI_arcache = 4'b0011;
  assign M_AXI_awprot  = 3'b000;
  assign M_AXI_arprot  = 3'b000;

  rv64_board_top #(.OOO (OOO), .FPU (FPU), .L2_KB (L2_KB), .L2_URAM (L2_URAM), .ROB (ROB), .CLK_HZ (CLK_HZ)) u_top (
    .clk (clk), .rst_n (rst_n), .mem_ok (mem_ok),
    .c_awaddr (S_AXI_CTL_awaddr), .c_awvalid (S_AXI_CTL_awvalid), .c_awready (S_AXI_CTL_awready), .c_wdata (S_AXI_CTL_wdata),
    .c_wstrb (S_AXI_CTL_wstrb), .c_wvalid (S_AXI_CTL_wvalid), .c_wready (S_AXI_CTL_wready), .c_bresp (S_AXI_CTL_bresp),
    .c_bvalid (S_AXI_CTL_bvalid), .c_bready (S_AXI_CTL_bready), .c_araddr (S_AXI_CTL_araddr), .c_arvalid (S_AXI_CTL_arvalid),
    .c_arready (S_AXI_CTL_arready), .c_rdata (S_AXI_CTL_rdata), .c_rresp (S_AXI_CTL_rresp), .c_rvalid (S_AXI_CTL_rvalid),
    .c_rready (S_AXI_CTL_rready), .h_awaddr (S_AXI_MEM_awaddr), .h_awlen (S_AXI_MEM_awlen), .h_awsize (S_AXI_MEM_awsize),
    .h_awburst (S_AXI_MEM_awburst), .h_awvalid (S_AXI_MEM_awvalid), .h_awready (S_AXI_MEM_awready), .h_wdata (S_AXI_MEM_wdata),
    .h_wstrb (S_AXI_MEM_wstrb), .h_wlast (S_AXI_MEM_wlast), .h_wvalid (S_AXI_MEM_wvalid), .h_wready (S_AXI_MEM_wready),
    .h_bresp (S_AXI_MEM_bresp), .h_bvalid (S_AXI_MEM_bvalid), .h_bready (S_AXI_MEM_bready), .h_araddr (S_AXI_MEM_araddr),
    .h_arlen (S_AXI_MEM_arlen), .h_arsize (S_AXI_MEM_arsize), .h_arburst (S_AXI_MEM_arburst), .h_arvalid (S_AXI_MEM_arvalid),
    .h_arready (S_AXI_MEM_arready), .h_rdata (S_AXI_MEM_rdata), .h_rresp (S_AXI_MEM_rresp), .h_rlast (S_AXI_MEM_rlast),
    .h_rvalid (S_AXI_MEM_rvalid), .h_rready (S_AXI_MEM_rready), .m_awaddr (M_AXI_awaddr), .m_awlen (M_AXI_awlen),
    .m_awvalid (M_AXI_awvalid), .m_awready (M_AXI_awready), .m_wdata (M_AXI_wdata), .m_wstrb (M_AXI_wstrb),
    .m_wlast (M_AXI_wlast), .m_wvalid (M_AXI_wvalid), .m_wready (M_AXI_wready), .m_bvalid (M_AXI_bvalid),
    .m_bready (M_AXI_bready), .m_arid (M_AXI_arid), .m_araddr (M_AXI_araddr), .m_arlen (M_AXI_arlen),
    .m_arvalid (M_AXI_arvalid), .m_arready (M_AXI_arready), .m_rid (M_AXI_rid), .m_rdata (M_AXI_rdata),
    .m_rvalid (M_AXI_rvalid), .m_rready (M_AXI_rready),
    .irq_host (irq_host), .led (led)
  );

endmodule
