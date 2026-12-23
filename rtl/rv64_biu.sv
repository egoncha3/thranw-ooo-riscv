// rv64_biu.sv - bus interface unit: caches -> one AXI4 master
//
// Reads: several in flight, one AXI ID per source, each source at most one:
//   ID 0..MSHRS-1  D$ line refills (one per MSHR)
//   ID 8..8+IMSHRS-1  I$ line refills, likewise
//   ID 15          uncached read
// Beats may come back interleaved between IDs; a beat counter per ID gives
// each one its position. Every source can always take its beats, so rready
// is constant 1. Address priority: uncached, D$, I$; once offered, an
// address stays on the bus until it is accepted.
//
// Writes: one at a time, either a 4-beat line (write-back buffer) or a
// single uncached doubleword with byte strobes. wr_ack pulses when the
// write response has arrived. The D$ never reads a line whose write-back is
// still in flight, so reads and writes need no ordering here.
//
// AXI4: INCR bursts, 64-bit data. AxSIZE = 3, but an uncached read has the size of the
// load: the register beside the one it wants may change when read. (Uncached writes say so
// with their strobes.) Error responses are ignored.

module rv64_biu #(
  parameter int MSHRS  = 2,                      // of the D$
  parameter int IMSHRS = 4,                      // of the I$ (up to 4)
  parameter int MW     = $clog2(MSHRS),          // (derived)
  parameter int IMW    = $clog2(IMSHRS)
)(
  input  logic         clk,
  input  logic         rst_n,

  // D$ line reads
  input  logic [MSHRS-1:0]       d_req,          // level, until d_sent
  input  logic [MSHRS-1:0][31:0] d_addr,
  output logic [MSHRS-1:0]       d_sent,
  output logic                   d_rvalid,
  output logic [MW-1:0]          d_rid,
  output logic [1:0]             d_rbeat,

  // Uncached read: level request until u_rvalid
  input  logic         u_req,
  input  logic [31:0]  u_addr,
  input  logic [7:0]   u_be,                     // the bytes it wants
  output logic         u_rvalid,

  // D$ writes: level request until w_ack; w_data for beat w_beat
  input  logic         w_req,
  input  logic         w_burst,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0]  w_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [7:0]   w_strb,
  output logic [1:0]   w_beat,
  input  logic [63:0]  w_data,
  output logic         w_ack,

  // I$ line reads
  input  logic [IMSHRS-1:0]       i_req,         // level, until i_sent
  input  logic [IMSHRS-1:0][31:0] i_addr,
  output logic [IMSHRS-1:0]       i_sent,
  output logic                    i_rvalid,
  output logic [IMW-1:0]          i_rid,
  output logic [1:0]              i_rbeat,

  output logic [63:0]  r_data,                   // read data, all sources

  // AXI4 master
  output logic [3:0]   m_axi_awid,
  output logic [31:0]  m_axi_awaddr,
  output logic [7:0]   m_axi_awlen,
  output logic [2:0]   m_axi_awsize,
  output logic [1:0]   m_axi_awburst,
  output logic [3:0]   m_axi_awcache,
  output logic [2:0]   m_axi_awprot,
  output logic         m_axi_awvalid,
  input  logic         m_axi_awready,
  output logic [63:0]  m_axi_wdata,
  output logic [7:0]   m_axi_wstrb,
  output logic         m_axi_wlast,
  output logic         m_axi_wvalid,
  input  logic         m_axi_wready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [3:0]   m_axi_bid,
  input  logic [1:0]   m_axi_bresp,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic         m_axi_bvalid,
  output logic         m_axi_bready,
  output logic [3:0]   m_axi_arid,
  output logic [31:0]  m_axi_araddr,
  output logic [7:0]   m_axi_arlen,
  output logic [2:0]   m_axi_arsize,
  output logic [1:0]   m_axi_arburst,
  output logic [3:0]   m_axi_arcache,
  output logic [2:0]   m_axi_arprot,
  output logic         m_axi_arvalid,
  input  logic         m_axi_arready,
  input  logic [3:0]   m_axi_rid,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [1:0]   m_axi_rresp,
  input  logic         m_axi_rlast,       // beats are counted here
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0]  m_axi_rdata,
  input  logic         m_axi_rvalid,
  output logic         m_axi_rready
);

  localparam logic [3:0] ID_I = 4'd8, ID_U = 4'd15;

  assign m_axi_awid    = 4'd0;
  assign m_axi_awsize  = 3'd3;
  assign m_axi_awburst = 2'b01;           // INCR
  assign m_axi_arburst = 2'b01;
  assign m_axi_awcache = 4'b0011;
  assign m_axi_arcache = 4'b0011;
  assign m_axi_awprot  = 3'b000;
  assign m_axi_arprot  = 3'b000;

  // ====================================================== read addresses
  logic       u_sent;                     // address accepted, data pending
  logic [3:0] pick, held_id;
  logic       pick_v, held;
  always_comb begin
    pick_v = 1'b1;
    pick   = ID_U;
    if (!(u_req && !u_sent)) begin
      pick_v = 1'b0;
      for (int k = IMSHRS - 1; k >= 0; k--)
        if (i_req[k]) begin pick_v = 1'b1; pick = ID_I | 4'(k); end
      for (int k = MSHRS - 1; k >= 0; k--)
        if (d_req[k]) begin pick_v = 1'b1; pick = 4'(k); end
    end
    if (held) begin pick_v = 1'b1; pick = held_id; end
  end

  assign m_axi_arvalid = pick_v;
  assign m_axi_arid    = pick;
  logic [3:0] u_half;
  assign u_half        = u_be[3:0] | u_be[7:4];
  assign m_axi_arsize  = (pick != ID_U || u_be == 8'hFF)      ? 3'd3 :
                         (u_half == 4'hF)                     ? 3'd2 :
                         (u_half == 4'h3 || u_half == 4'hC)   ? 3'd1 : 3'd0;
  assign m_axi_arlen   = (pick == ID_U) ? 8'd0 : 8'd3;
  assign m_axi_araddr  = (pick == ID_U) ? u_addr :
                         pick[3]        ? i_addr[pick[IMW-1:0]] : d_addr[pick[MW-1:0]];

  for (genvar g = 0; g < MSHRS; g++) begin : g_sent
    assign d_sent[g] = m_axi_arvalid && m_axi_arready && (pick == 4'(g));
  end
  for (genvar g = 0; g < IMSHRS; g++) begin : g_isent
    assign i_sent[g] = m_axi_arvalid && m_axi_arready && (pick == (ID_I | 4'(g)));
  end

  // =========================================================== read data
  logic [MSHRS-1:0][1:0]  d_cnt;
  logic [IMSHRS-1:0][1:0] i_cnt;
  assign m_axi_rready = 1'b1;
  assign r_data       = m_axi_rdata;
  assign d_rvalid     = m_axi_rvalid && !m_axi_rid[3];
  assign d_rid        = m_axi_rid[MW-1:0];
  assign d_rbeat      = d_cnt[d_rid];
  assign i_rvalid     = m_axi_rvalid && m_axi_rid[3] && (m_axi_rid != ID_U);
  assign i_rid        = m_axi_rid[IMW-1:0];
  assign i_rbeat      = i_cnt[i_rid];
  assign u_rvalid     = m_axi_rvalid && (m_axi_rid == ID_U);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      held    <= 1'b0;
      held_id <= 4'd0;
      u_sent  <= 1'b0;
      d_cnt   <= '0;
      i_cnt   <= '0;
    end else begin
      held    <= m_axi_arvalid && !m_axi_arready;
      held_id <= pick;
      if (u_rvalid)                                                u_sent <= 1'b0;
      else if (m_axi_arvalid && m_axi_arready && pick == ID_U)     u_sent <= 1'b1;
      if (d_rvalid) d_cnt[d_rid] <= d_cnt[d_rid] + 2'd1;           // wraps after a line
      if (i_rvalid) i_cnt[i_rid] <= i_cnt[i_rid] + 2'd1;
    end
  end

  // ============================================================== writes
  typedef enum logic [1:0] {W_IDLE, W_SEND, W_RESP} wstate_t;
  (* fsm_encoding = "none" *) wstate_t ws;
  logic [1:0] beat;
  logic       aw_done, w_done;

  assign w_beat        = beat;
  assign m_axi_awaddr  = w_burst ? {w_addr[31:5], 5'b0} : {w_addr[31:3], 3'b0};
  assign m_axi_awlen   = w_burst ? 8'd3 : 8'd0;
  assign m_axi_awvalid = (ws == W_SEND) && !aw_done;
  assign m_axi_wvalid  = (ws == W_SEND) && !w_done;
  assign m_axi_wdata   = w_data;
  assign m_axi_wstrb   = w_burst ? 8'hFF : w_strb;
  assign m_axi_wlast   = !w_burst || (beat == 2'd3);
  assign m_axi_bready  = (ws == W_RESP);
  assign w_ack         = (ws == W_RESP) && m_axi_bvalid;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ws      <= W_IDLE;
      beat    <= 2'd0;
      aw_done <= 1'b0;
      w_done  <= 1'b0;
    end else begin
      case (ws)
        W_IDLE: begin
          beat    <= 2'd0;
          aw_done <= 1'b0;
          w_done  <= 1'b0;
          if (w_req) ws <= W_SEND;
        end
        W_SEND: begin
          if (m_axi_awvalid && m_axi_awready) aw_done <= 1'b1;
          if (m_axi_wvalid && m_axi_wready) begin
            beat <= beat + 2'd1;
            if (m_axi_wlast) w_done <= 1'b1;
          end
          if ((aw_done || m_axi_awready) && (w_done || (m_axi_wready && m_axi_wlast)))
            ws <= W_RESP;
        end
        W_RESP: if (m_axi_bvalid) ws <= W_IDLE;
        default: ws <= W_IDLE;
      endcase
    end
  end

endmodule
