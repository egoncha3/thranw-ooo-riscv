// rv64_axi_halt.sv - stops a master so that it can be reset
//
// A reset in the middle of a burst would leave the memory side waiting for ever. With `stop` high
// no new address goes through; `idle` says that everything before has been answered. Until then the
// master has to go on running (it delivers write data and takes responses).
//
// Only valid / ready of the address channels pass through here, the rest is watched.

module rv64_axi_halt (
  input  logic clk,
  input  logic rst_n,
  input  logic stop,
  output logic idle,

  input  logic s_awvalid,
  output logic s_awready,
  input  logic s_arvalid,
  output logic s_arready,
  output logic m_awvalid,
  input  logic m_awready,
  output logic m_arvalid,
  input  logic m_arready,

  input  logic b_go,                             // a write response was taken
  input  logic r_end                             // the last beat of a read was taken
);

  logic       aw_held, ar_held;                  // offered and not taken yet: has to stay
  logic       aw_open, ar_open;
  logic [4:0] n_w, n_r;                          // in flight (the core has at most 16 of each)
  assign aw_open   = !stop || aw_held;
  assign ar_open   = !stop || ar_held;
  assign m_awvalid = s_awvalid && aw_open;
  assign s_awready = m_awready && aw_open;
  assign m_arvalid = s_arvalid && ar_open;
  assign s_arready = m_arready && ar_open;
  assign idle      = stop && !aw_held && !ar_held && n_w == 5'd0 && n_r == 5'd0;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      aw_held <= 1'b0;  ar_held <= 1'b0;  n_w <= '0;  n_r <= '0;
    end else begin
      aw_held <= m_awvalid && !m_awready;
      ar_held <= m_arvalid && !m_arready;
      n_w     <= n_w + 5'(m_awvalid && m_awready) - 5'(b_go);
      n_r     <= n_r + 5'(m_arvalid && m_arready) - 5'(r_end);
    end
  end

endmodule
