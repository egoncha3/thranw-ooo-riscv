// rv64_axi_merge.sv - 2 masters -> 1 slave, for a RAM that devices share with the core
//
// Master 0 is the core (behind rv64_axi_xbar), master 1 a device. They share the 4-bit IDs:
// the device reads with IDs 4..7, which the core doesn't use, so nothing has to be renamed.
//
// Addresses: the core first; a device waits for a cycle without a request, but not for
// more than 15. Once offered, an address stays. Write data follows in the order of the
// addresses, and so do the responses (the slave gives them in order): up to 15 writes.
// The slave has to take an address without seeing its data, which AXI doesn't promise: rv64_l2 does.

module rv64_axi_merge (
  input  logic              clk,
  input  logic              rst_n,

  // Slave ports, from the masters
  input  logic [1:0][31:0]  s_awaddr,
  input  logic [1:0][7:0]   s_awlen,
  input  logic [1:0]        s_awvalid,
  output logic [1:0]        s_awready,
  input  logic [1:0][63:0]  s_wdata,
  input  logic [1:0][7:0]   s_wstrb,
  input  logic [1:0]        s_wlast,
  input  logic [1:0]        s_wvalid,
  output logic [1:0]        s_wready,
  output logic [1:0]        s_bvalid,
  input  logic [1:0]        s_bready,
  input  logic [1:0][3:0]   s_arid,
  input  logic [1:0][31:0]  s_araddr,
  input  logic [1:0][7:0]   s_arlen,
  input  logic [1:0]        s_arvalid,
  output logic [1:0]        s_arready,
  output logic [1:0]        s_rvalid,            // (the rest of R and B goes to both)
  input  logic [1:0]        s_rready,

  // Master port, to the slave
  output logic [31:0]       m_awaddr,
  output logic [7:0]        m_awlen,
  output logic              m_awvalid,
  input  logic              m_awready,
  output logic [63:0]       m_wdata,
  output logic [7:0]        m_wstrb,
  output logic              m_wlast,
  output logic              m_wvalid,
  input  logic              m_wready,
  input  logic              m_bvalid,
  output logic              m_bready,
  output logic [3:0]        m_arid,
  output logic [31:0]       m_araddr,
  output logic [7:0]        m_arlen,
  output logic              m_arvalid,
  input  logic              m_arready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [3:0]        m_rid,               // [3:2] says whose
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic              m_rvalid,
  output logic              m_rready
);

  // ---------------------------------------------------------------- reads
  logic       ar_held, ar_sel_q, ar_sel, r_dev;
  logic [3:0] ar_late, aw_late;                  // cycles the device has waited
  assign ar_sel    = ar_held ? ar_sel_q : (s_arvalid[1] && (!s_arvalid[0] || ar_late == 4'd15));
  assign m_arvalid = s_arvalid[ar_sel];
  assign m_arid    = s_arid[ar_sel];
  assign m_araddr  = s_araddr[ar_sel];
  assign m_arlen   = s_arlen[ar_sel];
  assign s_arready = {ar_sel && m_arready, !ar_sel && m_arready};
  assign r_dev     = m_rid[3:2] == 2'b01;
  assign s_rvalid  = {r_dev && m_rvalid, !r_dev && m_rvalid};
  assign m_rready  = s_rready[r_dev];

  // --------------------------------------------------------------- writes
  // who[k]: master of the k-th write; aw_n, w_n, b_n: addresses, data and responses so far
  logic        aw_held, aw_sel_q, aw_sel, aw_go, w_sel, w_ok, room;
  logic [15:0] who;
  logic [3:0]  aw_n, w_n, b_n;
  assign room      = (aw_n - b_n) != 4'd15;
  assign aw_sel    = aw_held ? aw_sel_q : (s_awvalid[1] && (!s_awvalid[0] || aw_late == 4'd15));
  assign m_awvalid = s_awvalid[aw_sel] && room;
  assign m_awaddr  = s_awaddr[aw_sel];
  assign m_awlen   = s_awlen[aw_sel];
  assign s_awready = {aw_sel && m_awready && room, !aw_sel && m_awready && room};
  assign aw_go     = m_awvalid && m_awready;

  assign w_ok      = (w_n != aw_n) || aw_go;     // data with its address, or later
  assign w_sel     = (w_n != aw_n) ? who[w_n] : aw_sel;
  assign m_wvalid  = s_wvalid[w_sel] && w_ok;
  assign m_wdata   = s_wdata[w_sel];
  assign m_wstrb   = s_wstrb[w_sel];
  assign m_wlast   = s_wlast[w_sel];
  assign s_wready  = {w_sel && m_wready && w_ok, !w_sel && m_wready && w_ok};

  assign s_bvalid  = {who[b_n] && m_bvalid, !who[b_n] && m_bvalid};
  assign m_bready  = s_bready[who[b_n]];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ar_held <= 1'b0;  ar_sel_q <= 1'b0;  ar_late <= 4'd0;
      aw_held <= 1'b0;  aw_sel_q <= 1'b0;  aw_late <= 4'd0;
      who     <= '0;
      aw_n    <= 4'd0;  w_n <= 4'd0;  b_n <= 4'd0;
    end else begin
      ar_held  <= m_arvalid && !m_arready;
      ar_sel_q <= ar_sel;
      aw_held  <= m_awvalid && !m_awready;
      aw_sel_q <= aw_sel;
      if (!s_arvalid[1] || s_arready[1]) ar_late <= 4'd0;
      else if (ar_late != 4'd15)         ar_late <= ar_late + 4'd1;
      if (!s_awvalid[1] || s_awready[1]) aw_late <= 4'd0;
      else if (aw_late != 4'd15)         aw_late <= aw_late + 4'd1;
      if (aw_go) begin
        who[aw_n] <= aw_sel;
        aw_n      <= aw_n + 4'd1;
      end
      if (m_wvalid && m_wready && m_wlast) w_n <= w_n + 4'd1;
      if (m_bvalid && m_bready)            b_n <= b_n + 4'd1;
    end
  end

endmodule
