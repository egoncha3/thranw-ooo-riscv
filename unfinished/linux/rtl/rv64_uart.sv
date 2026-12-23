// rv64_uart.sv - 16550-compatible UART registers and FIFOs
//
// The register set that OpenSBI's and Linux's "ns16550a" drivers use. Each
// register is the low byte of its own doubleword (device tree: reg-shift = 3).
//
//   0  RBR (R) / THR (W), DLL with LCR.DLAB    4  MCR
//   1  IER, DLM with DLAB                      5  LSR (R)
//   2  IIR (R) / FCR (W)                       6  MSR (R)
//   3  LCR                                     7  SCR
//
// The line side is a stream of bytes each way: a testbench can take them as
// they are, a board needs a serialiser behind it that uses `divisor` (baud
// rate = clock / (16 x divisor)). Frames are always 8N1; LCR is only stored.
// MCR.LOOP connects transmitter to receiver and MCR to MSR.
// No receive timeout: any received byte raises the interrupt. The FIFOs are always
// in use; FCR only clears them and shows in IIR.

module rv64_uart #(
  parameter int DEPTH = 16                       // both FIFOs, power of two
)(
  input  logic        clk,
  input  logic        rst_n,

  // Registers. A read has side effects, so `re` is one cycle per read
  input  logic [2:0]  addr,
  input  logic        we,
  input  logic        re,
  input  logic [7:0]  wdata,
  output logic [7:0]  rdata,
  output logic        irq,

  // Line side
  output logic        tx_valid,
  output logic [7:0]  tx_data,
  input  logic        tx_ready,
  input  logic        tx_idle,                   // the serialiser has nothing left
  input  logic        rx_valid,                  // one cycle per byte
  input  logic [7:0]  rx_data,
  output logic [15:0] divisor
);

  localparam int AW = $clog2(DEPTH);

  logic [7:0]  lcr, scr;
  logic [3:0]  ier;
  logic [4:0]  mcr;
  logic        fifo_en, overrun, thre_irq;

  // ---------------------------------------------------------------- FIFOs
  logic [7:0]  tx_mem [DEPTH];
  logic [7:0]  rx_mem [DEPTH];
  logic [AW:0] tx_rp, tx_wp, rx_rp, rx_wp;       // extra wrap bit
  logic        tx_empty, tx_full, rx_empty, rx_full;
  logic        dlab, loop, tx_push, tx_pop, rx_push, rx_pop, fcr_we;
  logic [7:0]  rx_in, rx_out;
  assign dlab     = lcr[7];
  assign loop     = mcr[4];
  assign tx_empty = (tx_rp == tx_wp);
  assign rx_empty = (rx_rp == rx_wp);
  assign tx_full  = (tx_wp - tx_rp) == (AW+1)'(DEPTH);
  assign rx_full  = (rx_wp - rx_rp) == (AW+1)'(DEPTH);
  assign fcr_we   = we && (addr == 3'd2);
  assign tx_push  = we && (addr == 3'd0) && !dlab && !tx_full;
  assign tx_valid = !tx_empty && !loop;
  assign tx_pop   = !tx_empty && (loop || tx_ready);
  assign tx_data  = tx_mem[tx_rp[AW-1:0]];
  assign rx_in    = loop ? tx_data : rx_data;
  assign rx_push  = loop ? tx_pop : rx_valid;
  assign rx_pop   = re && (addr == 3'd0) && !dlab && !rx_empty;
  assign rx_out   = rx_mem[rx_rp[AW-1:0]];

  always_ff @(posedge clk) begin
    if (tx_push)             tx_mem[tx_wp[AW-1:0]] <= wdata;
    if (rx_push && !rx_full) rx_mem[rx_wp[AW-1:0]] <= rx_in;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tx_rp <= '0;  tx_wp <= '0;  rx_rp <= '0;  rx_wp <= '0;
      overrun <= 1'b0;
    end else begin
      if (tx_push)             tx_wp <= tx_wp + 1'b1;
      if (tx_pop)              tx_rp <= tx_rp + 1'b1;
      if (rx_push && !rx_full) rx_wp <= rx_wp + 1'b1;
      if (rx_pop)              rx_rp <= rx_rp + 1'b1;
      if (rx_push && rx_full)           overrun <= 1'b1;
      else if (re && addr == 3'd5)      overrun <= 1'b0;
      if (fcr_we && wdata[1]) rx_rp <= rx_wp;    // (a byte arriving now stays)
      if (fcr_we && wdata[2]) tx_rp <= tx_wp;
    end
  end

  // ------------------------------------------------------------- registers
  // "Transmitter empty" interrupt: raised when the FIFO runs empty, is cleared, or
  // when enabled while empty; reading IIR when it says so, or writing data, clears it
  logic [7:0] iir;
  logic       tx_last, ier_we;
  assign tx_last = tx_pop && (tx_wp - tx_rp == (AW+1)'(1)) && !tx_push;
  assign ier_we  = we && (addr == 3'd1) && !dlab;
  always_comb begin
    iir = {fifo_en, fifo_en, 6'b00_0001};
    if (ier[2] && overrun)        iir[3:0] = 4'b0110;
    else if (ier[0] && !rx_empty) iir[3:0] = 4'b0100;
    else if (ier[1] && thre_irq)  iir[3:0] = 4'b0010;
  end
  assign irq = !iir[0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lcr <= 8'h03;  scr <= 8'h00;  ier <= 4'h0;  mcr <= 5'h00;
      fifo_en <= 1'b0;  thre_irq <= 1'b0;  divisor <= 16'd1;
    end else begin
      if (tx_push)                                       thre_irq <= 1'b0;
      else if (tx_last || (fcr_we && wdata[2]) || (ier_we && wdata[1] && !ier[1] && tx_empty))
                                                         thre_irq <= 1'b1;
      else if (re && addr == 3'd2 && iir[3:0] == 4'b0010) thre_irq <= 1'b0;
      if (we) begin
        case (addr)
          3'd0: if (dlab) divisor[7:0]  <= wdata;
          3'd1: if (dlab) divisor[15:8] <= wdata; else ier <= wdata[3:0];
          3'd2: fifo_en <= wdata[0];
          3'd3: lcr <= wdata;
          3'd4: mcr <= wdata[4:0];
          3'd7: scr <= wdata;
          default: ;
        endcase
      end
    end
  end

  always_comb begin
    case (addr)
      3'd0:    rdata = dlab ? divisor[7:0] : rx_empty ? 8'h00 : rx_out;
      3'd1:    rdata = dlab ? divisor[15:8] : {4'h0, ier};
      3'd2:    rdata = iir;
      3'd3:    rdata = lcr;
      3'd4:    rdata = {3'b0, mcr};
      3'd5:    rdata = {1'b0, tx_empty && tx_idle, tx_empty, 3'b0, overrun, !rx_empty};
      3'd6:    rdata = loop ? {mcr[3], mcr[2], mcr[0], mcr[1], 4'h0} : 8'hB0;   // DCD, DSR, CTS
      default: rdata = scr;
    endcase
  end

endmodule
