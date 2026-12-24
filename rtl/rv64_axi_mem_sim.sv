// rv64_axi_mem_sim.sv - simulation-only AXI4 memory with random latency
//
// Doubleword-addressed RAM (aliased: upper address bits ignored), loaded
// from the +hex=<file> plusarg (one 64-bit doubleword per line). Handles INCR
// bursts of up to 4 beats and byte strobes, up to 4 reads (each with its own
// ID) and 8 writes in flight. Writes are confirmed in order.
//
// As unhelpful as AXI allows about the order of reads and writes: a read
// returns what was there when its address was accepted, and a write takes
// effect only when its response is taken. A master that reads a line
// before its own write is confirmed gets the old data.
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
  input  logic        s_rready,

  // A device that copies dma_n doublewords, some time after dma_go
  input  logic        dma_go,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] dma_src,
  input  logic [31:0] dma_dst,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [15:0] dma_n,
  output logic        dma_busy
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
  logic [7:0]            q_left [NQ];
  logic [11:0]           q_wait [NQ];
  logic [11:0]           ar_wait;
  logic                  full;
  logic [63:0]           q_data [16][4];           // by ID: read when accepted
  logic [1:0]            q_beat [NQ];

  assign s_arready = !full && (ar_wait == 0);
  assign s_rresp   = 2'b00;

  int  sel;
  logic ok;
  /* verilator lint_off BLKSEQ */
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NQ; i++) begin
        q_v[i] = 1'b0; q_id[i] = 4'd0; q_beat[i] = 2'd0; q_left[i] = 8'd0; q_wait[i] = 12'd0;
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
          s_rdata  <= q_data[q_id[sel]][q_beat[sel]];
          s_rlast  <= (q_left[sel] == 0);
          q_beat[sel] = q_beat[sel] + 2'd1;
          q_wait[sel] = pick(lfsr >> 16, maxlat);
          if (q_left[sel] == 0) begin
            for (int j = 0; j < NQ - 1; j++)
              if (j >= sel) begin
                q_v[j] = q_v[j+1]; q_id[j] = q_id[j+1]; q_beat[j] = q_beat[j+1];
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
        q_beat[sel] = 2'd0;
        for (int b = 0; b < 4; b++) q_data[s_arid][b] = mem[s_araddr[ADDR_WIDTH+2:3] + ADDR_WIDTH'(b)];
        q_left[sel] = s_arlen;
        q_wait[sel] = pick(lfsr >> 8, maxlat) + 12'(minlat);
        ar_wait     <= pick(lfsr, maxlat);
      end
      full <= q_v[NQ-1];
    end
  end
  /* verilator lint_on BLKSEQ */

  // ---------------------------------------------------------------- writes
  // Addresses wait for their data, then each write waits for its response time.
  // The delays of several writes run at the same time.
  localparam int NW = 8;
  logic                  a_v [NW];                 // address queue, 0 = oldest
  logic [ADDR_WIDTH-1:0] a_idx [NW];
  // Written but not confirmed, by number: address, beats, data
  logic [2:0]            d_num, c_num;             // next to be written, next confirmed
  logic [1:0]            d_beat;
  logic [ADDR_WIDTH-1:0] d_idx  [NW];
  logic [1:0]            d_last [NW];
  logic [63:0]           d_data [NW][4];
  logic [7:0]            d_strb [NW][4];
  logic                  b_v [NW];                 // responses owed, 0 = oldest
  logic [11:0]           b_wait [NW];
  logic [11:0]           aw_wait, w_wait;
  logic                  aw_full, b_full;

  assign s_awready = !aw_full && (aw_wait == 0);
  assign s_wready  = a_v[0] && !b_full && (w_wait == 0);
  assign s_bvalid  = b_v[0] && (b_wait[0] == 0);
  assign s_bresp   = 2'b00;

  int wsel;
  logic [ADDR_WIDTH-1:0] c_from, c_to;             // the device
  logic [15:0]           c_left;
  logic [4:0]            c_wait;
  assign dma_busy = (c_left != 16'd0);
  /* verilator lint_off BLKSEQ */
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lfsr    <= 32'b0;
      aw_wait <= 12'd0;
      w_wait  <= 12'd0;
      aw_full <= 1'b0;
      b_full  <= 1'b0;
      d_num = 3'd0;  c_num = 3'd0;  d_beat = 2'd0;
      c_left <= 16'd0;  c_wait <= 5'd0;  c_from <= '0;  c_to <= '0;
      for (int i = 0; i < NW; i++) begin
        a_v[i] = 1'b0; a_idx[i] = '0; b_v[i] = 1'b0; b_wait[i] = 12'd0;
      end
    end else begin
      // xorshift32; the first cycle after reset loads the seed (never 0)
      lfsr <= (lfsr == 32'b0) ? (seed ^ 32'h9E37_79B9) : lfsr_next;

      if (dma_go) begin
        c_left <= dma_n;  c_wait <= 5'd20;
        c_from <= dma_src[ADDR_WIDTH+2:3];  c_to <= dma_dst[ADDR_WIDTH+2:3];
      end else if (c_wait != 5'd0) begin
        c_wait <= c_wait - 5'd1;
      end else if (c_left != 16'd0) begin
        mem[c_to] <= mem[c_from];
        c_from <= c_from + 1'b1;  c_to <= c_to + 1'b1;  c_left <= c_left - 16'd1;
      end

      if (aw_wait != 0) aw_wait <= aw_wait - 12'd1;
      if (w_wait != 0)  w_wait  <= w_wait - 12'd1;

      // response taken: now the write takes effect
      if (s_bvalid && s_bready) begin
        for (int b = 0; b <= int'(d_last[c_num]); b++)
          for (int i = 0; i < 8; i++)
            if (d_strb[c_num][b][i]) mem[d_idx[c_num] + ADDR_WIDTH'(b)][8*i +: 8] <= d_data[c_num][b][8*i +: 8];
        c_num = c_num + 3'd1;
        for (int i = 0; i < NW - 1; i++) begin b_v[i] = b_v[i+1]; b_wait[i] = b_wait[i+1]; end
        b_v[NW-1] = 1'b0;
      end
      for (int i = 0; i < NW; i++) if (b_wait[i] != 0) b_wait[i] = b_wait[i] - 12'd1;

      // data
      if (s_wvalid && s_wready) begin
        d_data[d_num][d_beat] = s_wdata;
        d_strb[d_num][d_beat] = s_wstrb;
        d_idx[d_num]          = a_idx[0];
        d_last[d_num]         = d_beat;
        d_beat                = d_beat + 2'd1;
        w_wait <= pick(lfsr >> 12, maxlat);
        if (s_wlast) begin
          d_beat = 2'd0;
          d_num  = d_num + 3'd1;
          for (int i = 0; i < NW - 1; i++) begin a_v[i] = a_v[i+1]; a_idx[i] = a_idx[i+1]; end
          a_v[NW-1] = 1'b0;
          wsel = -1;
          for (int i = 0; i < NW; i++) if (wsel < 0 && !b_v[i]) wsel = i;
          b_v[wsel]    = 1'b1;
          b_wait[wsel] = pick(lfsr >> 20, maxlat) + 12'(minlat);
        end
      end

      // address
      if (s_awvalid && s_awready) begin
        wsel = -1;
        for (int i = 0; i < NW; i++) if (wsel < 0 && !a_v[i]) wsel = i;
        a_v[wsel]   = 1'b1;
        a_idx[wsel] = s_awaddr[ADDR_WIDTH+2:3];
        aw_wait <= pick(lfsr >> 4, maxlat);
      end
      aw_full <= a_v[NW-1];
      b_full  <= b_v[NW-1];
    end
  end
  /* verilator lint_on BLKSEQ */

endmodule
