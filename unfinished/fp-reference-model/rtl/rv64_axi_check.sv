// rv64_axi_check.sv - AXI4 rules a master must keep (simulation only)
//
// Ends the simulation when the core breaks one of them. Slaves here are
// forgiving, so most of these would otherwise go unnoticed.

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
  assign aw = {awsize, awlen, awaddr};
  assign w  = {wlast, wstrb, wdata};
  assign ar = {arid, arsize, arlen, araddr};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      aw_wait <= 1'b0;  w_wait <= 1'b0;  ar_wait <= 1'b0;
      aw_q <= '0;  w_q <= '0;  ar_q <= '0;  busy <= '0;
    end else begin
      aw_wait <= awvalid && !awready;  aw_q <= aw;
      w_wait  <= wvalid && !wready;    w_q  <= w;
      ar_wait <= arvalid && !arready;  ar_q <= ar;
      if (rvalid && rready && rlast) busy[rid]  <= 1'b0;
      if (arvalid && arready)        busy[arid] <= 1'b1;
      if (aw_wait && (!awvalid || aw != aw_q)) $fatal(1, "AXI: AW changed before AWREADY");
      if (w_wait  && (!wvalid  || w  != w_q))  $fatal(1, "AXI: W changed before WREADY");
      if (ar_wait && (!arvalid || ar != ar_q)) $fatal(1, "AXI: AR changed before ARREADY");
      if (arvalid && busy[arid])               $fatal(1, "AXI: read ID used twice at a time");
      if (arvalid && arlen != 8'd0 && (13'(araddr[11:0]) + 13'({arlen, 3'b0}) >= 13'd4096))
        $fatal(1, "AXI: read burst crosses 4 KiB");
      if (awvalid && awlen != 8'd0 && (13'(awaddr[11:0]) + 13'({awlen, 3'b0}) >= 13'd4096))
        $fatal(1, "AXI: write burst crosses 4 KiB");
    end
  end

endmodule
