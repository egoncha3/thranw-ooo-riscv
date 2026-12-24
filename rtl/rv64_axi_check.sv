// rv64_axi_check.sv - AXI4 rules a master must keep (simulation only)
//
// Ends the simulation when the core breaks one of them, or fetches instructions
// from anything but RAM. Slaves here are forgiving, so most of these would
// otherwise go unnoticed.

module rv64_axi_check (
  input logic        clk,
  input logic        rst_n,
  input logic [31:0] awaddr,
  input logic [7:0]  awlen,
  input logic [2:0]  awsize,
  input logic        awvalid,
  input logic        awready,
  input logic [63:0] wdata,
  input logic [7:0]  wstrb,
  input logic        wlast,
  input logic        wvalid,
  input logic        wready,
  input logic        bvalid,
  input logic        bready,
  input logic [3:0]  arid,
  input logic [31:0] araddr,
  input logic [7:0]  arlen,
  input logic [2:0]  arsize,
  input logic        arvalid,
  input logic        arready,
  input logic [3:0]  rid,
  input logic        rlast,
  input logic        rvalid,
  input logic        rready
);

  logic [42:0] aw, aw_q;
  logic [72:0] w, w_q;
  logic [46:0] ar, ar_q;
  logic        aw_wait, w_wait, ar_wait;         // offered and not taken: must stay
  logic [15:0] busy;                             // reads in flight, by ID
  logic [3:0]  aw_n, w_n, b_n;                   // writes: addresses, data, responses so far
  logic [7:0]  len [16];                         // by address number
  logic [26:0] wline [16];                       // ... and its cache line
  logic [7:0]  beats;
  assign aw = {awsize, awlen, awaddr};
  assign w  = {wlast, wstrb, wdata};
  assign ar = {arid, arsize, arlen, araddr};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      aw_wait <= 1'b0;  w_wait <= 1'b0;  ar_wait <= 1'b0;
      aw_q <= '0;  w_q <= '0;  ar_q <= '0;  busy <= '0;
      aw_n <= '0;  w_n <= '0;  b_n <= '0;  beats <= '0;
      for (int i = 0; i < 16; i++) begin len[i] <= '0; wline[i] <= '0; end
    end else begin
      aw_wait <= awvalid && !awready;  aw_q <= aw;
      w_wait  <= wvalid && !wready;    w_q  <= w;
      ar_wait <= arvalid && !arready;  ar_q <= ar;
      if (awvalid && awready) begin len[aw_n] <= awlen; wline[aw_n] <= awaddr[31:5]; aw_n <= aw_n + 4'd1; end
      if (wvalid && wready) begin
        // (this core sends data with its address or after it)
        if (w_n == aw_n && !(awvalid && awready)) $fatal(1, "AXI: write data before its address");
        if (wlast != (beats == (w_n == aw_n ? awlen : len[w_n]))) $fatal(1, "AXI: WLAST in the wrong place");
        beats <= wlast ? 8'd0 : beats + 8'd1;
        if (wlast) w_n <= w_n + 4'd1;
      end
      if (bvalid && bready) begin
        if (b_n == w_n) $fatal(1, "AXI: response without a write");
        b_n <= b_n + 4'd1;
      end
      if (rvalid && rready && rlast) busy[rid]  <= 1'b0;
      if (arvalid && arready)        busy[arid] <= 1'b1;
      if (aw_wait && (!awvalid || aw != aw_q)) $fatal(1, "AXI: AW changed before AWREADY");
      if (w_wait  && (!wvalid  || w  != w_q))  $fatal(1, "AXI: W changed before WREADY");
      if (ar_wait && (!arvalid || ar != ar_q)) $fatal(1, "AXI: AR changed before ARREADY");
      if (arvalid && busy[arid])               $fatal(1, "AXI: read ID used twice at a time");
      // Reads and writes have no order on the bus. (The I$ may read an old line: FENCE.I)
      if (arvalid && !arid[3])
        for (int i = 0; i < 16; i++)
          if (4'(i) - b_n < aw_n - b_n && wline[i] == araddr[31:5])
            $fatal(1, "AXI: D$ reads a line whose write is not confirmed");
      // (the second-level cache takes nothing longer)
      if ((arvalid && 10'(araddr[4:3]) + 10'(arlen) > 10'd3) || (awvalid && 10'(awaddr[4:3]) + 10'(awlen) > 10'd3))
        $fatal(1, "AXI: burst crosses a 32-byte line");
      if (arvalid && arlen != 8'd0 && (13'(araddr[11:0]) + 13'({arlen, 3'b0}) >= 13'd4096))
        $fatal(1, "AXI: read burst crosses 4 KiB");
      if (awvalid && awlen != 8'd0 && (13'(awaddr[11:0]) + 13'({awlen, 3'b0}) >= 13'd4096))
        $fatal(1, "AXI: write burst crosses 4 KiB");
      // I$ refills (IDs 8..11 of rv64_biu): from cacheable RAM only. Reading a device can change it
      if (arvalid && arid[3:2] == 2'b10 && (!araddr[31] || araddr[31:28] == 4'hF))
        $fatal(1, "AXI: instruction fetch outside RAM");
    end
  end

endmodule
