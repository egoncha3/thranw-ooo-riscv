// rv64_axi_copy.sv - simulation-only device that copies memory: an AXI4 master of its own
//
// Copies n doublewords from src to dst, some time after go. It never sees the core's
// caches, only the RAM behind the bus. Up to a cache line at a time: read (ID 4), write,
// wait for the response, next. busy falls when the last write is confirmed.

module rv64_axi_copy (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        go,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] src,
  input  logic [31:0] dst,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [15:0] n,
  output logic        busy,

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
  input  logic [63:0] m_rdata,
  input  logic        m_rlast,
  input  logic        m_rvalid,
  output logic        m_rready
);

  typedef enum logic [2:0] {IDLE, PAUSE, AR, R, AW, W, B} state_t;
  (* fsm_encoding = "none" *) state_t state;
  logic [28:0] from, to;                         // doublewords
  logic [15:0] left;
  logic [4:0]  pause;
  logic [1:0]  k;                                // beat
  logic [63:0] data [4];

  // This burst: to the end of the line of either address, or of the copy
  logic [1:0] at, last;                          // the later of the two places in a line; beats - 1
  assign at   = (from[1:0] > to[1:0]) ? from[1:0] : to[1:0];
  assign last = (left <= 16'(2'd3 - at)) ? 2'(left - 16'd1) : 2'd3 - at;

  assign busy      = state != IDLE;
  assign m_arid    = 4'd4;
  assign m_araddr  = {from, 3'b0};
  assign m_arlen   = {6'b0, last};
  assign m_arvalid = state == AR;
  assign m_rready  = state == R;
  assign m_awaddr  = {to, 3'b0};
  assign m_awlen   = {6'b0, last};
  assign m_awvalid = state == AW;
  assign m_wdata   = data[k];
  assign m_wstrb   = 8'hFF;
  assign m_wlast   = k == last;
  assign m_wvalid  = state == W;
  assign m_bready  = state == B;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= IDLE;
      from  <= '0;  to <= '0;  left <= '0;  pause <= '0;  k <= '0;
      for (int i = 0; i < 4; i++) data[i] <= '0;
    end else if (go) begin
      if (state != IDLE) $fatal(1, "copying device started while it is busy");
      state <= (n == 16'd0) ? IDLE : PAUSE;
      from  <= src[31:3];  to <= dst[31:3];  left <= n;  pause <= 5'd20;  k <= '0;
    end else case (state)
      PAUSE: begin
        pause <= pause - 5'd1;
        if (pause == 5'd0) state <= AR;
      end
      AR: if (m_arready) state <= R;
      R:  if (m_rvalid) begin
        data[k] <= m_rdata;
        k       <= m_rlast ? 2'd0 : k + 2'd1;
        if (m_rlast) state <= AW;
      end
      AW: if (m_awready) state <= W;
      W:  if (m_wready) begin
        k <= m_wlast ? 2'd0 : k + 2'd1;
        if (m_wlast) state <= B;
      end
      B:  if (m_bvalid) begin
        from  <= from + 29'(last) + 29'd1;
        to    <= to + 29'(last) + 29'd1;
        left  <= left - 16'(last) - 16'd1;
        state <= (left == 16'(last) + 16'd1) ? IDLE : AR;
      end
      default: ;
    endcase
  end

endmodule
