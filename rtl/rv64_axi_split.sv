// rv64_axi_split.sv - cuts any AXI4 burst into pieces that the second-level cache takes
//
// rv64_l2 wants whole doublewords within one 32-byte line. This block stands between it (behind
// rv64_axi_merge) and a master that sends anything AXI4 allows: up to 256 beats, INCR, WRAP or
// FIXED, any size up to 8 bytes, unaligned starts. No IDs: one read burst and one write burst at
// a time, answered in order.
//
// A piece ends at the end of a line, where a WRAP burst wraps, or after one beat if beats are
// smaller than a doubleword or FIXED. Reads: the next piece is asked for when the last one
// has arrived. Writes: address, then its data, then the next piece; the response comes when all
// pieces have theirs. (It offers data only after the address was taken: the cache behind it
// never waits for data first.)
//
// `ok` low: there is no memory yet. Reads then return DEAD, writes vanish, and nothing goes out:
// better than a bus that hangs the ARM. It may rise at any time, but not fall.

module rv64_axi_split (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        ok,

  input  logic [31:0] s_awaddr,
  input  logic [7:0]  s_awlen,
  input  logic [2:0]  s_awsize,
  input  logic [1:0]  s_awburst,
  input  logic        s_awvalid,
  output logic        s_awready,
  input  logic [63:0] s_wdata,
  input  logic [7:0]  s_wstrb,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic        s_wlast,                   // (beats are counted)
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        s_wvalid,
  output logic        s_wready,
  output logic [1:0]  s_bresp,
  output logic        s_bvalid,
  input  logic        s_bready,
  input  logic [31:0] s_araddr,
  input  logic [7:0]  s_arlen,
  input  logic [2:0]  s_arsize,
  input  logic [1:0]  s_arburst,
  input  logic        s_arvalid,
  output logic        s_arready,
  output logic [63:0] s_rdata,
  output logic [1:0]  s_rresp,
  output logic        s_rlast,
  output logic        s_rvalid,
  input  logic        s_rready,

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

  localparam logic [1:0] IDLE = 2'd0, ADDR = 2'd1, DATA = 2'd2, RESP = 2'd3;

  // [0] writes, [1] reads: the burst under way
  logic [1:0][1:0]  st;
  logic [1:0][31:0] a_in, addr, addr_n;          // of the next piece; of the one after it
  logic [1:0][7:0]  len_in, len, left;           // beats - 1: of the burst; not yet in a piece
  logic [1:0][2:0]  size_in, size;
  logic [1:0][1:0]  burst_in, burst;
  logic [1:0]       dead, last, take, sent;      // no memory; last piece; burst accepted; piece's address accepted
  logic [1:0][1:0]  n;                           // beats - 1 of the next piece
  assign a_in     = {s_araddr, s_awaddr};
  assign len_in   = {s_arlen, s_awlen};
  assign size_in  = {s_arsize, s_awsize};
  assign burst_in = {s_arburst, s_awburst};

  for (genvar g = 0; g < 2; g++) begin : g_piece
    logic [31:0] step, base, mask;
    logic [31:0] ad;
    logic [1:0]  room;                           // beats - 1 up to the end of the line, or where it wraps
    logic        single;
    assign ad     = addr[g];
    assign single = size[g] != 3'd3 || burst[g] == 2'b00;
    assign room   = (burst[g] == 2'b10 && len[g] == 8'd1) ? {1'b0, !ad[3]} : ~ad[4:3];
    assign n[g]   = single ? 2'd0 : (left[g] < {6'd0, room}) ? left[g][1:0] : room;
    assign last[g] = left[g] == {6'd0, n[g]};
    assign base   = ad & ~((32'd1 << size[g]) - 32'd1);
    assign step   = (burst[g] == 2'b00) ? 32'd0 : ({30'd0, n[g]} + 32'd1) << size[g];
    assign mask   = (burst[g] == 2'b10) ? (({24'd0, len[g]} + 32'd1) << size[g]) - 32'd1 : 32'hFFFF_FFFF;
    assign addr_n[g] = (burst[g] == 2'b00) ? ad : (ad & ~mask) | ((base + step) & mask);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      addr <= '0;  len <= '0;  left <= '0;  size <= '0;  burst <= '0;  dead <= '0;
    end else begin
      for (int g = 0; g < 2; g++) begin
        if (take[g]) begin
          addr[g]  <= a_in[g];
          len[g]   <= len_in[g];
          left[g]  <= len_in[g];
          size[g]  <= size_in[g];
          burst[g] <= burst_in[g];
          dead[g]  <= !ok;
        end else if (sent[g]) begin
          addr[g]  <= addr_n[g];
          left[g]  <= left[g] - {6'd0, n[g]} - 8'd1;   // (wraps after the last piece: not used again)
        end
      end
    end
  end

  // --------------------------------------------------------------- writes
  logic [1:0] w_n, w_beat;                       // of the piece whose data is under way
  logic       w_last;
  logic [8:0] owed;                              // responses still to come
  logic       w_go;
  assign s_awready = st[0] == IDLE;
  assign take[0]   = s_awvalid && s_awready;
  assign m_awvalid = st[0] == ADDR && !dead[0];
  assign m_awaddr  = {addr[0][31:3], 3'b000};
  assign m_awlen   = {6'd0, n[0]};
  assign sent[0]   = st[0] == ADDR && (m_awready || dead[0]);
  assign m_wvalid  = st[0] == DATA && s_wvalid && !dead[0];
  assign m_wdata   = s_wdata;
  assign m_wstrb   = s_wstrb;
  assign m_wlast   = w_beat == w_n;
  assign s_wready  = st[0] == DATA && (m_wready || dead[0]);
  assign w_go      = s_wvalid && s_wready;
  assign m_bready  = 1'b1;
  assign s_bvalid  = st[0] == RESP && owed == 9'd0;
  assign s_bresp   = 2'b00;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st[0] <= IDLE;  w_n <= '0;  w_beat <= '0;  w_last <= 1'b0;  owed <= '0;
    end else begin
      if (take[0]) st[0] <= ADDR;
      if (sent[0]) begin
        st[0]  <= DATA;
        w_n    <= n[0];
        w_last <= last[0];
        w_beat <= 2'd0;
      end
      if (w_go) begin
        w_beat <= w_beat + 2'd1;
        if (m_wlast) st[0] <= w_last ? RESP : ADDR;
      end
      if (s_bvalid && s_bready) st[0] <= IDLE;
      owed <= owed + 9'(m_awvalid && m_awready) - 9'(m_bvalid);
    end
  end

  // ---------------------------------------------------------------- reads
  logic r_last, r_end;
  assign s_arready = st[1] == IDLE;
  assign take[1]   = s_arvalid && s_arready;
  assign m_arvalid = st[1] == ADDR && !dead[1];
  assign m_arid    = 4'd4;                       // (a device's: rv64_axi_merge)
  assign m_araddr  = {addr[1][31:3], 3'b000};
  assign m_arlen   = {6'd0, n[1]};
  assign sent[1]   = st[1] == ADDR && (m_arready || dead[1]);
  logic [1:0] r_n;                               // beats left, only for `dead`
  assign s_rvalid  = st[1] == DATA && (m_rvalid || dead[1]);
  assign s_rdata   = dead[1] ? 64'hDEAD_DEAD_DEAD_DEAD : m_rdata;
  assign s_rresp   = 2'b00;
  assign r_end     = dead[1] ? r_n == 2'd0 : m_rlast;
  assign s_rlast   = r_end && r_last;
  assign m_rready  = st[1] == DATA && s_rready;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st[1] <= IDLE;  r_last <= 1'b0;  r_n <= '0;
    end else begin
      if (take[1]) st[1] <= ADDR;
      if (sent[1]) begin
        st[1]  <= DATA;
        r_last <= last[1];
        r_n    <= n[1];
      end
      if (s_rvalid && s_rready) begin
        r_n <= r_n - 2'd1;
        if (r_end) st[1] <= r_last ? IDLE : ADDR;
      end
    end
  end

endmodule
