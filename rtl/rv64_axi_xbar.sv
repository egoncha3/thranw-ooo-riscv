// rv64_axi_xbar.sv - 1 master -> 3 slaves AXI4 address decoder
//
//   slave 0 : main memory   (everything not below)
//   slave 1 : CLINT         0x0200_0000 - 0x0200_FFFF
//   slave 2 : I/O           0xF000_0000 - 0xFFFF_FFFF
//
// Reads: any number in flight, with at most one per ID (true for rv64_biu),
// so no ordering is needed between slaves. The read data channel takes
// whichever slave has a beat (lowest index first) and keeps it until the
// beat is accepted. Writes: up to 15 in flight, all to one slave.

module rv64_axi_xbar (
  input  logic         clk,
  input  logic         rst_n,

  // Slave port (from the master)
  input  logic [31:0]  s_awaddr,
  input  logic [7:0]   s_awlen,
  input  logic         s_awvalid,
  output logic         s_awready,
  input  logic [63:0]  s_wdata,
  input  logic [7:0]   s_wstrb,
  input  logic         s_wlast,
  input  logic         s_wvalid,
  output logic         s_wready,
  output logic [1:0]   s_bresp,
  output logic         s_bvalid,
  input  logic         s_bready,
  input  logic [3:0]   s_arid,
  input  logic [31:0]  s_araddr,
  input  logic [7:0]   s_arlen,
  input  logic         s_arvalid,
  output logic         s_arready,
  output logic [3:0]   s_rid,
  output logic [63:0]  s_rdata,
  output logic [1:0]   s_rresp,
  output logic         s_rlast,
  output logic         s_rvalid,
  input  logic         s_rready,

  // Master ports (to the slaves), index 0..2
  output  logic [2:0][31:0] m_awaddr,
  output  logic [2:0][7:0] m_awlen,
  output  logic [2:0]        m_awvalid,
  input   logic [2:0]        m_awready,
  output  logic [2:0][63:0] m_wdata,
  output  logic [2:0][7:0] m_wstrb,
  output  logic [2:0]        m_wlast,
  output  logic [2:0]        m_wvalid,
  input   logic [2:0]        m_wready,
  input   logic [2:0][1:0] m_bresp,
  input   logic [2:0]        m_bvalid,
  output  logic [2:0]        m_bready,
  output  logic [2:0][3:0]  m_arid,
  output  logic [2:0][31:0] m_araddr,
  output  logic [2:0][7:0] m_arlen,
  output  logic [2:0]        m_arvalid,
  input   logic [2:0]        m_arready,
  input   logic [2:0][3:0]  m_rid,
  input   logic [2:0][63:0] m_rdata,
  input   logic [2:0][1:0] m_rresp,
  input   logic [2:0]        m_rlast,
  input   logic [2:0]        m_rvalid,
  output  logic [2:0]        m_rready
);

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [1:0] decode(input logic [31:0] a);
    if (a[31:28] == 4'hF)          decode = 2'd2;
    else if (a[31:16] == 16'h0200) decode = 2'd1;
    else                           decode = 2'd0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Writes in flight all go to the same slave: an address for another one waits
  // until every response is back. Data is passed on with its address or later.
  logic [1:0] ar_sel, aw_sel_now, aw_sel_q, w_sel;
  logic [1:0] r_sel, r_sel_q;
  logic       r_held;                           // beat offered, not yet taken
  logic [3:0] b_cnt, w_cnt;                     // accepted writes without response / all data
  logic       aw_ok, aw_go, w_ok;

  assign r_sel      = r_held ? r_sel_q : m_rvalid[0] ? 2'd0 : m_rvalid[1] ? 2'd1 : 2'd2;
  assign ar_sel     = decode(s_araddr);
  assign aw_sel_now = decode(s_awaddr);
  assign aw_ok      = (b_cnt == 4'd0) || (aw_sel_now == aw_sel_q && b_cnt != 4'd15);
  assign aw_go      = s_awvalid && s_awready;
  assign w_ok       = (w_cnt != 4'd0) || aw_go;
  assign w_sel      = (w_cnt != 4'd0) ? aw_sel_q : aw_sel_now;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_sel_q  <= 2'd0;
      r_held   <= 1'b0;
      aw_sel_q <= 2'd0;
      b_cnt    <= 4'd0;
      w_cnt    <= 4'd0;
    end else begin
      r_sel_q <= r_sel;
      r_held  <= s_rvalid && !s_rready;
      if (aw_go) aw_sel_q <= aw_sel_now;
      b_cnt <= b_cnt + 4'(aw_go) - 4'(s_bvalid && s_bready);
      w_cnt <= w_cnt + 4'(aw_go) - 4'(s_wvalid && s_wready && s_wlast);
    end
  end

  always_comb begin
    for (int i = 0; i < 3; i++) begin
      m_awaddr[i]  = s_awaddr;
      m_awlen[i]   = s_awlen;
      m_awvalid[i] = s_awvalid && (aw_sel_now == 2'(i)) && aw_ok;
      m_wdata[i]   = s_wdata;
      m_wstrb[i]   = s_wstrb;
      m_wlast[i]   = s_wlast;
      m_wvalid[i]  = s_wvalid && (w_sel == 2'(i)) && w_ok;
      m_bready[i]  = s_bready && (aw_sel_q == 2'(i));
      m_arid[i]    = s_arid;
      m_araddr[i]  = s_araddr;
      m_arlen[i]   = s_arlen;
      m_arvalid[i] = s_arvalid && (ar_sel == 2'(i));
      m_rready[i]  = s_rready && (r_sel == 2'(i));
    end
    s_awready = m_awready[aw_sel_now] && aw_ok;
    s_wready  = m_wready[w_sel] && w_ok;
    s_bresp   = m_bresp[aw_sel_q];
    s_bvalid  = m_bvalid[aw_sel_q];
    s_arready = m_arready[ar_sel];
    s_rid     = m_rid[r_sel];
    s_rdata   = m_rdata[r_sel];
    s_rresp   = m_rresp[r_sel];
    s_rlast   = m_rlast[r_sel];
    s_rvalid  = m_rvalid[r_sel];
  end

endmodule
