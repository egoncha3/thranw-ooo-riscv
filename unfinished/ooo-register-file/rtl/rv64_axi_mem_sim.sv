// rv64_axi_mem_sim.sv - simulation-only AXI4 memory with random latency
//
// Doubleword-addressed RAM (aliased: upper address bits ignored), loaded
// from the +hex=<file> plusarg (one 64-bit doubleword per line). Handles INCR
// bursts and byte strobes, up to 4 reads in flight and one write at a time.
//
// Latency: before every handshake (AR, each R beat, AW, each W beat, B) the
// model waits a pseudo-random 0..MAXLAT cycles.
//   +mem_maxlat=<n>  (default 0 = fastest possible, fully deterministic)
//   +mem_minlat=<n>  fixed extra delay before the first beat of every read
//                    and before every write response (a slow DRAM; default 0)
//   +mem_seed=<n>    LFSR seed (default 1)
// With MAXLAT = 0 reads are answered in order, one whole burst after the
// other. Otherwise beats of different reads are interleaved at random, as
// AXI allows for different IDs (reads with the same ID stay in order).

module rv64_axi_mem_sim #(
  parameter int ADDR_WIDTH = 18                 // 2**18 x 8 B = 2 MiB
)(
  input  logic        clk,
  input  logic        rst_n,

  /* verilator lint_off UNUSEDSIGNAL */          // low/high address bits ignored
  input  logic [31:0] s_awaddr,
  input  logic [7:0]  s_awlen,
  input  logic        s_awvalid,
  output logic        s_awready,
  input  logic [63:0] s_wdata,
  input  logic [7:0]  s_wstrb,
  input  logic        s_wlast,
  input  logic        s_wvalid,
  output logic        s_wready,
  output logic [1:0]  s_bresp,
  output logic        s_bvalid,
  input  logic        s_bready,
  input  logic [3:0]  s_arid,
  input  logic [31:0] s_araddr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [7:0]  s_arlen,
  input  logic        s_arvalid,
  output logic        s_arready,
  output logic [3:0]  s_rid,
  output logic [63:0] s_rdata,
  output logic [1:0]  s_rresp,
  output logic        s_rlast,
  output logic        s_rvalid,
  input  logic        s_rready
);

  localparam int DEPTH = 1 << ADDR_WIDTH;
  localparam int NQ    = 4;                     // reads in flight

  logic [63:0] mem [0:DEPTH-1];

  // ----------------------------------------------------------- init / args
  string       hexfile;
  int unsigned maxlat;
  /* verilator lint_off UNUSEDSIGNAL */
  int unsigned minlat;
  /* verilator lint_on UNUSEDSIGNAL */
  int unsigned seed;

  initial begin
    for (int i = 0; i < DEPTH; i++) mem[i] = 64'h0000_0013_0000_0013;   // NOPs
    if ($value$plusargs("hex=%s", hexfile)) $readmemh(hexfile, mem);
    if (!$value$plusargs("mem_maxlat=%d", maxlat)) maxlat = 0;
    if (!$value$plusargs("mem_minlat=%d", minlat)) minlat = 0;
    if (!$value$plusargs("mem_seed=%d", seed)) seed = 1;
  end

  // ------------------------------------------------- pseudo-random delays
  logic [31:0] lfsr;
  logic [31:0] lfsr_next;
  assign lfsr_next = lfsr ^ (lfsr << 13) ^ (lfsr >> 17) ^ (lfsr << 5);

  function automatic logic [11:0] pick(input logic [31:0] r, input int unsigned m);
    return (m == 0) ? 12'd0 : 12'(r % (m + 1));
  endfunction

  // ----------------------------------------------------------------- reads
  // Slots in age order (0 = oldest), compacted when a read finishes. The
  // beat being offered sits in an output register until it is taken.
  logic                  q_v    [NQ];
  logic [3:0]            q_id   [NQ];
  logic [ADDR_WIDTH-1:0] q_idx  [NQ];
  logic [7:0]            q_left [NQ];
  logic [11:0]           q_wait [NQ];
  logic [11:0]           ar_wait;
  logic                  full;

  assign s_arready = !full && (ar_wait == 0);
  assign s_rresp   = 2'b00;

  int  sel;
  logic ok;
  /* verilator lint_off BLKSEQ */
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NQ; i++) begin
        q_v[i] = 1'b0; q_id[i] = 4'd0; q_idx[i] = '0; q_left[i] = 8'd0; q_wait[i] = 12'd0;
      end
      ar_wait  <= 12'd0;
      full     <= 1'b0;
      s_rvalid <= 1'b0;
      s_rid    <= 4'd0;
      s_rdata  <= 64'b0;
      s_rlast  <= 1'b0;
    end else begin
      // offer the next beat when the output register is free
      if (!s_rvalid || s_rready) begin
        s_rvalid <= 1'b0;
        sel = -1;
        for (int k = 0; k < NQ; k++) begin
          // deterministic: oldest first; random: start the scan anywhere
          int i;
          i = (maxlat == 0) ? k : (k + int'(lfsr[25:24])) % NQ;
          ok = q_v[i] && (q_wait[i] == 0);
          for (int j = 0; j < i; j++)                    // same ID: in order
            if (q_v[j] && q_id[j] == q_id[i]) ok = 1'b0;
          if (maxlat == 0 && i != 0) ok = 1'b0;
          if (sel < 0 && ok) sel = i;
        end
        if (sel >= 0) begin
          s_rvalid <= 1'b1;
          s_rid    <= q_id[sel];
          s_rdata  <= mem[q_idx[sel]];
          s_rlast  <= (q_left[sel] == 0);
          q_idx[sel]  = q_idx[sel] + 1'b1;
          q_wait[sel] = pick(lfsr >> 16, maxlat);
          if (q_left[sel] == 0) begin
            for (int j = 0; j < NQ - 1; j++)
              if (j >= sel) begin
                q_v[j] = q_v[j+1]; q_id[j] = q_id[j+1]; q_idx[j] = q_idx[j+1];
                q_left[j] = q_left[j+1]; q_wait[j] = q_wait[j+1];
              end
            q_v[NQ-1] = 1'b0;
          end else begin
            q_left[sel] = q_left[sel] - 8'd1;
          end
        end
      end
      for (int i = 0; i < NQ; i++) if (q_wait[i] != 0) q_wait[i] = q_wait[i] - 12'd1;

      // accept a new read
      if (ar_wait != 0) ar_wait <= ar_wait - 12'd1;
      if (s_arvalid && s_arready) begin
        sel = -1;
        for (int i = 0; i < NQ; i++) if (sel < 0 && !q_v[i]) sel = i;
        q_v[sel]    = 1'b1;
        q_id[sel]   = s_arid;
        q_idx[sel]  = s_araddr[ADDR_WIDTH+2:3];
        q_left[sel] = s_arlen;
        q_wait[sel] = pick(lfsr >> 8, maxlat) + 12'(minlat);
        ar_wait     <= pick(lfsr, maxlat);
      end
      full <= q_v[NQ-1];
    end
  end
  /* verilator lint_on BLKSEQ */

  // ---------------------------------------------------------------- writes
  typedef enum logic [1:0] {W_IDLE, W_ADDR, W_DATA, W_RESP} wstate_t;
  wstate_t     ws;
  logic [11:0] w_wait;
  logic [ADDR_WIDTH-1:0] w_idx;

  assign s_awready = (ws == W_ADDR) && (w_wait == 0);
  assign s_wready  = (ws == W_DATA) && (w_wait == 0);
  assign s_bvalid  = (ws == W_RESP) && (w_wait == 0);
  assign s_bresp   = 2'b00;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lfsr   <= 32'b0;
      ws     <= W_IDLE;
      w_wait <= 12'd0;
      w_idx  <= '0;
    end else begin
      // xorshift32; the first cycle after reset loads the seed (never 0)
      lfsr <= (lfsr == 32'b0) ? (seed ^ 32'h9E37_79B9) : lfsr_next;

      if (w_wait != 0) w_wait <= w_wait - 12'd1;
      case (ws)
        W_IDLE: if (s_awvalid) begin
          ws     <= W_ADDR;
          w_wait <= pick(lfsr >> 4, maxlat);
        end
        W_ADDR: if (s_awready) begin
          ws     <= W_DATA;
          w_idx  <= s_awaddr[ADDR_WIDTH+2:3];
          w_wait <= pick(lfsr >> 12, maxlat);
        end
        W_DATA: if (s_wvalid && s_wready) begin
          for (int i = 0; i < 8; i++)
            if (s_wstrb[i]) mem[w_idx][8*i +: 8] <= s_wdata[8*i +: 8];
          w_idx  <= w_idx + 1'b1;
          w_wait <= pick(lfsr >> 20, maxlat) + (s_wlast ? 12'(minlat) : 12'd0);
          if (s_wlast) ws <= W_RESP;
        end
        W_RESP: if (s_bvalid && s_bready) ws <= W_IDLE;
        default: ws <= W_IDLE;
      endcase
    end
  end

endmodule
