// rv64_axi_regs.sv - AXI4 slave -> simple register interface
//
// For small register blocks (CLINT, UART, test I/O). Each beat is treated as an
// individual register access at the beat's address (INCR); in practice the
// core only issues single-beat uncached accesses here.
//
// Register side: one-cycle `we` pulse with addr/wdata/be (64-bit data,
// doubleword-aligned addr, byte enables select the bytes), combinational
// read data for `addr` (read address is held for the read beat). `re` pulses
// when the beat is taken, for registers that a read changes; `be` are then the bytes
// the read asks for.

module rv64_axi_regs (
  input  logic        clk,
  input  logic        rst_n,

  input  logic [31:0] s_awaddr,
  input  logic [7:0]  s_awlen,
  input  logic        s_awvalid,
  output logic        s_awready,
  input  logic [63:0] s_wdata,
  input  logic [7:0]  s_wstrb,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic        s_wlast,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        s_wvalid,
  output logic        s_wready,
  output logic [1:0]  s_bresp,
  output logic        s_bvalid,
  input  logic        s_bready,
  input  logic [3:0]  s_arid,
  input  logic [31:0] s_araddr,
  input  logic [7:0]  s_arlen,
  input  logic [2:0]  s_arsize,
  input  logic        s_arvalid,
  output logic        s_arready,
  output logic [3:0]  s_rid,
  output logic [63:0] s_rdata,
  output logic [1:0]  s_rresp,
  output logic        s_rlast,
  output logic        s_rvalid,
  input  logic        s_rready,

  // Register interface
  output logic [31:0] reg_addr,
  output logic        reg_we,
  output logic        reg_re,
  output logic [63:0] reg_wdata,
  output logic [7:0]  reg_be,
  input  logic        reg_wait,          // the register read isn't ready yet
  input  logic [63:0] reg_rdata
);

  // ------------------------------------------------------------ write path
  logic        w_active;
  logic [31:0] w_addr;
  logic [7:0]  w_left;

  assign s_awready = !w_active && !s_bvalid;
  assign s_wready  = w_active;
  assign s_bresp   = 2'b00;

  // ------------------------------------------------------------- read path
  logic        r_active;
  logic [31:0] r_addr;
  logic [7:0]  r_left, r_be;

  assign s_arready = !r_active;
  // (the port may be busy with a write. Not `do_write`: whether data comes would be a path from the master and back)
  assign s_rvalid  = r_active && !w_active && !reg_wait;
  assign s_rresp   = 2'b00;
  assign s_rlast   = (r_left == 8'd0);

  // Register port: a write beat takes priority over a read beat
  logic do_write;
  assign do_write  = w_active && s_wvalid;
  assign reg_addr  = {(do_write ? w_addr[31:3] : r_addr[31:3]), 3'b000};
  assign reg_we    = do_write;
  assign reg_re    = s_rvalid && s_rready;
  assign reg_wdata = s_wdata;
  assign reg_be    = do_write ? s_wstrb : r_be;
  assign s_rdata   = reg_rdata;          // stable: r_addr is held

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      w_active <= 1'b0;
      w_addr   <= 32'b0;
      w_left   <= 8'd0;
      s_bvalid <= 1'b0;
      r_active <= 1'b0;
      r_addr   <= 32'b0;
      r_left   <= 8'd0;
      r_be     <= 8'd0;
      s_rid    <= 4'd0;
    end else begin
      if (s_awvalid && s_awready) begin
        w_active <= 1'b1;
        w_addr   <= s_awaddr;
        w_left   <= s_awlen;
      end else if (do_write) begin
        w_addr <= w_addr + 32'd8;
        w_left <= w_left - 8'd1;
        if (w_left == 8'd0) begin
          w_active <= 1'b0;
          s_bvalid <= 1'b1;
        end
      end
      if (s_bvalid && s_bready) s_bvalid <= 1'b0;

      if (s_arvalid && s_arready) begin
        r_active <= 1'b1;
        r_addr   <= s_araddr;
        r_left   <= s_arlen;
        r_be     <= (s_arsize == 3'd0) ? 8'h01 << s_araddr[2:0] :
                    (s_arsize == 3'd1) ? 8'h03 << {s_araddr[2:1], 1'b0} :
                    (s_arsize == 3'd2) ? (s_araddr[2] ? 8'hF0 : 8'h0F) : 8'hFF;
        s_rid    <= s_arid;
      end else if (s_rvalid && s_rready) begin
        r_addr <= r_addr + 32'd8;
        r_left <= r_left - 8'd1;
        if (r_left == 8'd0) r_active <= 1'b0;
      end
    end
  end

endmodule
