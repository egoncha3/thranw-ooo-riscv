// boom_soc.sv - BOOM (BoomTop, from generate.sh) as rv64_soc is: the same memory model, UART, TOHOST and SIGOUT
//
// Differences a program can't see: bursts of 8 beats (BOOM's lines have 64 bytes, ours 32).
/* verilator lint_off UNUSEDSIGNAL */
module boom_soc #(
  parameter int RAM_ADDR_WIDTH = 20,
  parameter int READS          = 4                 // the memory takes so many reads at once
)(
  input  logic        clk,
  input  logic        rst_n,
  output logic        uart_tx_valid,
  output logic [7:0]  uart_tx_data,
  output logic        tohost_valid,
  output logic [31:0] tohost_data,
  output logic        sig_valid,
  output logic [31:0] sig_data
);
  logic        awv, awr, wv, wr, wl, bv, br, arv, arr, rv, rr, rl;
  logic [3:0]  awid, arid, rid;
  logic [31:0] awaddr, araddr;
  logic [7:0]  awlen, arlen, wstrb;
  logic [63:0] wdata, rdata;
  logic [1:0]  bresp, rresp;

  // The model confirms writes in order but without their ID: kept here
  logic [3:0] ids [16];
  logic [3:0] id_in, id_out;
  always_ff @(posedge clk)
    if (!rst_n) {id_in, id_out} <= '0;
    else begin
      if (awv && awr) begin ids[id_in] <= awid; id_in <= id_in + 4'd1; end
      if (bv && br) id_out <= id_out + 4'd1;
    end

  rv64_axi_mem_sim #(.ADDR_WIDTH (RAM_ADDR_WIDTH), .BEATS (8), .READS (READS)) u_mem (
    .clk (clk), .rst_n (rst_n),
    .s_awaddr (awaddr), .s_awlen (awlen), .s_awvalid (awv), .s_awready (awr),
    .s_wdata (wdata), .s_wstrb (wstrb), .s_wlast (wl), .s_wvalid (wv), .s_wready (wr),
    .s_bresp (bresp), .s_bvalid (bv), .s_bready (br),
    .s_arid (arid), .s_araddr (araddr), .s_arlen (arlen), .s_arvalid (arv), .s_arready (arr),
    .s_rid (rid), .s_rdata (rdata), .s_rresp (rresp), .s_rlast (rl), .s_rvalid (rv), .s_rready (rr)
  );

  // I/O: one access of one beat at a time; reads give 0
  logic        iawv, iwv, ibr, iarv, irr, have_a, have_b, have_r;
  logic [3:0]  iawid, iarid, ibid, irid;
  logic [31:0] iawaddr, ia;
  logic [63:0] iwdata;
  logic [7:0]  iwstrb;
  wire  go = have_a && iwv;
  always_ff @(posedge clk)
    if (!rst_n) {have_a, have_b, have_r} <= '0;
    else begin
      if (iawv && !have_a && !have_b) begin have_a <= 1'b1; ia <= iawaddr; ibid <= iawid; end
      if (go) begin have_a <= 1'b0; have_b <= 1'b1; end
      if (have_b && ibr) have_b <= 1'b0;
      if (iarv && !have_r) begin have_r <= 1'b1; irid <= iarid; end
      if (have_r && irr) have_r <= 1'b0;
    end
  assign tohost_valid  = go && ia[15:3] == 13'h0;
  assign sig_valid     = go && ia[15:3] == 13'h1;
  assign uart_tx_valid = go && ia[15:3] == 13'h200;
  assign tohost_data   = iwdata[31:0];
  assign sig_data      = iwdata[31:0];
  assign uart_tx_data  = iwdata[7:0];

  /* verilator lint_off PINMISSING */
  BoomTop u_boom (
    .clock (clk), .reset (!rst_n),
    .mem_aw_ready (awr), .mem_aw_valid (awv), .mem_aw_bits_id (awid), .mem_aw_bits_addr (awaddr), .mem_aw_bits_len (awlen),
    .mem_w_ready (wr), .mem_w_valid (wv), .mem_w_bits_data (wdata), .mem_w_bits_strb (wstrb), .mem_w_bits_last (wl),
    .mem_b_ready (br), .mem_b_valid (bv), .mem_b_bits_id (ids[id_out]), .mem_b_bits_resp (bresp),
    .mem_ar_ready (arr), .mem_ar_valid (arv), .mem_ar_bits_id (arid), .mem_ar_bits_addr (araddr), .mem_ar_bits_len (arlen),
    .mem_r_ready (rr), .mem_r_valid (rv), .mem_r_bits_id (rid), .mem_r_bits_data (rdata), .mem_r_bits_resp (rresp), .mem_r_bits_last (rl),
    .mmio_aw_ready (!have_a && !have_b), .mmio_aw_valid (iawv), .mmio_aw_bits_id (iawid), .mmio_aw_bits_addr (iawaddr),
    .mmio_w_ready (have_a), .mmio_w_valid (iwv), .mmio_w_bits_data (iwdata), .mmio_w_bits_strb (iwstrb),
    .mmio_b_ready (ibr), .mmio_b_valid (have_b), .mmio_b_bits_id (ibid), .mmio_b_bits_resp (2'b00),
    .mmio_ar_ready (!have_r), .mmio_ar_valid (iarv), .mmio_ar_bits_id (iarid),
    .mmio_r_ready (irr), .mmio_r_valid (have_r), .mmio_r_bits_id (irid), .mmio_r_bits_data (64'd0),
    .mmio_r_bits_resp (2'b00), .mmio_r_bits_last (1'b1)
  );
endmodule
