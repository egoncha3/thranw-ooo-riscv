// rv64_board_ctl.sv - what the ARM sees of the processor: AXI4-Lite slave, 64 KiB, 32 bits
//
//   0x000 R   "RV64" (0x52563634)
//   0x004 R   configuration: [0] out-of-order, [1] F and D, [15:8] virtio devices, [31:16] L2 in KiB
//   0x008 R   core clock in Hz
//   0x00C RW  CTRL: [0] RUN, [1] CON_WAIT: the processor waits when the console FIFO is full
//   0x010 R   STATUS: [0] memory works, [1] core out of reset, [2] exit code there, [3] console data there
//   0x014 R   EVENTS: [0] console data, [1] exit code, [8+n] virtio device n
//   0x018 RW  EXIT: what the processor wrote to TOHOST. Writing clears STATUS[2]
//   0x01C RW  word for the processor (0xF000_0008)
//   0x020 R   console output: [7:0] byte, [8] there was one, [31:16] bytes left before. Reading takes it
//   0x024 RW  console input: write a byte; read: free places
//   0x028 R   console bytes lost
//   0x02C RW  which EVENTS raise irq_host
//   0x030 R   committed instructions (32 bits)
//   0x034 R   PC of the last one; 0x038 its upper half, as of the last read of 0x034
//   0x03C R   core clocks since power-up (32 bits)
//   0x040 RW  scratch
//   0x1000 +  virtio, the ARM's half: rv64_virtio_regs
//
// RUN 1 -> 0: the core's memory port is stopped (rv64_axi_halt), and when everything has
// been answered the core goes into reset; STATUS[1] says when.

module rv64_board_ctl #(
  parameter int CLK_HZ  = 100_000_000,
  parameter int CONFIG  = 0,
  parameter int DEVS    = 4,
  parameter int CON_LOG = 11,                    // console FIFO: 2 KiB
  parameter int RX_PACE = 12,                    // console input: a byte per 2^this clocks, as from a line
  parameter int DW      = $clog2(DEVS)           // (derived)
)(
  input  logic        clk,
  input  logic        rst_n,

  // AXI4-Lite
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [15:0] s_awaddr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        s_awvalid,
  output logic        s_awready,
  input  logic [31:0] s_wdata,
  input  logic [3:0]  s_wstrb,                   // whole words only, others are ignored
  input  logic        s_wvalid,
  output logic        s_wready,
  output logic [1:0]  s_bresp,
  output logic        s_bvalid,
  input  logic        s_bready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [15:0] s_araddr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        s_arvalid,
  output logic        s_arready,
  output logic [31:0] s_rdata,
  output logic [1:0]  s_rresp,
  output logic        s_rvalid,
  input  logic        s_rready,

  // Reset of the core
  input  logic        mem_ok,
  input  logic        idle,
  output logic        stop,
  output logic        core_rst_n,

  // The processor's side
  input  logic        con_valid,
  output logic        con_ready,
  input  logic [7:0]  con_data,
  output logic        rx_valid,
  output logic [7:0]  rx_data,
  input  logic        exit_we,
  input  logic [31:0] exit_data,
  output logic [31:0] from_host,
  input  logic [2:0]  retire,
  input  logic [63:0] retire_pc,

  // rv64_virtio_regs
  output logic [DW+7:2]   v_waddr,
  output logic            v_we,
  output logic [31:0]     v_wdata,
  output logic [DW+7:2]   v_raddr,
  input  logic [31:0]     v_rdata,
  input  logic [DEVS-1:0] v_event,

  output logic        irq_host,
  output logic [3:0]  led                        // heartbeat, memory, core runs, console
);

  // -------------------------------------------------------------- AXI4-Lite
  logic        we, rd_go;
  logic [15:2] wa, ra;
  assign s_awready = s_awvalid && s_wvalid && !s_bvalid;
  assign s_wready  = s_awready;
  assign s_bresp   = 2'b00;
  assign s_rresp   = 2'b00;
  assign s_arready = !rd_go && !s_rvalid;
  assign we        = s_awready && s_wstrb == 4'hF;
  assign wa        = s_awaddr[15:2];
  assign v_we      = we && wa[15:12] == 4'd1;
  assign v_waddr   = wa[DW+7:2];
  assign v_wdata   = s_wdata;
  assign v_raddr   = ra[DW+7:2];

  logic [31:0] rmux;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s_bvalid <= 1'b0;  s_rvalid <= 1'b0;  s_rdata <= '0;  rd_go <= 1'b0;  ra <= '0;
    end else begin
      if (s_awready)                  s_bvalid <= 1'b1;
      else if (s_bready)              s_bvalid <= 1'b0;
      rd_go <= s_arvalid && s_arready;
      if (s_arvalid && s_arready) ra <= s_araddr[15:2];
      if (rd_go) begin
        s_rvalid <= 1'b1;
        s_rdata  <= rmux;
      end else if (s_rready) s_rvalid <= 1'b0;
    end
  end

  logic reg_w, reg_r;
  assign reg_w = we && wa[15:8] == 8'd0;
  assign reg_r = rd_go && ra[15:8] == 8'd0;

  // -------------------------------------------------------- run and reset
  logic       run, con_wait;
  logic       on;                                // (core_rst_n follows it: a register that only resets)
  logic [3:0] hold;                              // at least 16 clocks in reset
  assign stop = !run || !on;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      run <= 1'b0;  con_wait <= 1'b0;  on <= 1'b0;  core_rst_n <= 1'b0;  hold <= '1;
    end else begin
      if (reg_w && wa[7:2] == 6'h03) {con_wait, run} <= s_wdata[1:0];
      core_rst_n <= on;
      if (on) begin
        hold <= '1;
        if (!run && idle) on <= 1'b0;
      end else begin
        if (hold != 4'd0) hold <= hold - 4'd1;
        if (run && mem_ok && hold == 4'd0) on <= 1'b1;
      end
    end
  end

  // ------------------------------------------------------- console output
  logic [7:0]         con_mem [1 << CON_LOG];
  logic [CON_LOG:0]   con_wp, con_wq, con_rp, con_n;     // wq: one clock behind, as the RAM is
  logic [7:0]         con_q;
  logic               con_full, con_push, con_pop, con_any;
  logic [15:0]        lost;
  assign con_full  = (con_wp - con_rp) == {1'b1, {CON_LOG{1'b0}}};
  assign con_ready = !con_full || !con_wait;
  assign con_push  = con_valid && !con_full;
  assign con_n     = con_wq - con_rp;
  assign con_any   = con_n != '0;
  assign con_pop   = reg_r && ra[7:2] == 6'h08 && con_any;
  always_ff @(posedge clk) begin
    con_q <= con_mem[con_rp[CON_LOG-1:0]];
    if (con_push) con_mem[con_wp[CON_LOG-1:0]] <= con_data;
  end

  // ---------------------------------- console input: paced, the UART has 16 places
  logic [7:0]         rx_mem [64];
  logic [6:0]         rx_wp, rx_rp, rx_n;
  logic [RX_PACE-1:0] pace;
  logic               rx_push;
  assign rx_n     = rx_wp - rx_rp;
  assign rx_push  = reg_w && wa[7:2] == 6'h09 && !rx_n[6];
  assign rx_valid = rx_n != 7'd0 && pace == '0 && on;
  assign rx_data  = rx_mem[rx_rp[5:0]];
  always_ff @(posedge clk) if (rx_push) rx_mem[rx_wp[5:0]] <= s_wdata[7:0];

  // ---------------------------------------------------------------- others
  logic        exit_v;
  logic [31:0] exit_q, scratch, cycles, insts, pc_hi;
  logic [63:0] pc;
  logic [2:0]  ret_q;
  logic [15:0] ev, ev_en;
  always_comb begin
    ev    = '0;
    ev[0] = con_any;
    ev[1] = exit_v;
    for (int d = 0; d < DEVS; d++) ev[8+d] = v_event[d];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      con_wp <= '0;  con_wq <= '0;  con_rp <= '0;  lost <= '0;
      rx_wp <= '0;  rx_rp <= '0;  pace <= '0;
      exit_v <= 1'b0;  exit_q <= '0;  from_host <= '0;  scratch <= '0;  cycles <= '0;
      insts <= '0;  pc <= '0;  pc_hi <= '0;  ret_q <= '0;  ev_en <= '0;  irq_host <= 1'b0;
    end else begin
      if (con_push) con_wp <= con_wp + 1'b1;
      con_wq <= con_wp;
      if (con_pop) con_rp <= con_rp + 1'b1;
      if (con_valid && con_full && !con_wait && lost != '1) lost <= lost + 16'd1;
      if (rx_push)  rx_wp <= rx_wp + 7'd1;
      if (rx_valid) rx_rp <= rx_rp + 7'd1;
      if (rx_valid || pace != '0) pace <= pace + 1'b1;
      if (exit_we) begin
        exit_v <= 1'b1;
        exit_q <= exit_data;
      end else if (reg_w && wa[7:2] == 6'h06) exit_v <= 1'b0;
      if (reg_w && wa[7:2] == 6'h07) from_host <= s_wdata;
      if (reg_w && wa[7:2] == 6'h0B) ev_en     <= s_wdata[15:0];
      if (reg_w && wa[7:2] == 6'h10) scratch   <= s_wdata;
      cycles <= cycles + 32'd1;
      ret_q  <= retire;                          // (registers first: these come late in the clock)
      insts  <= insts + {30'd0, {1'b0, ret_q[0]} + {1'b0, ret_q[1]} + {1'b0, ret_q[2]}};
      if (retire[0]) pc <= retire_pc;
      if (reg_r && ra[7:2] == 6'h0D) pc_hi <= pc[63:32];
      irq_host <= (ev & ev_en) != '0;
    end
  end
  assign led = {con_any, on, mem_ok, cycles[25]};

  always_comb begin
    rmux = 32'd0;
    if (ra[15:12] == 4'd1) rmux = v_rdata;
    else if (ra[15:8] == 8'd0)
      case (ra[7:2])
        6'h00:   rmux = 32'h5256_3634;
        6'h01:   rmux = CONFIG;
        6'h02:   rmux = CLK_HZ;
        6'h03:   rmux = {30'd0, con_wait, run};
        6'h04:   rmux = {28'd0, con_any, exit_v, on, mem_ok};
        6'h05:   rmux = {16'd0, ev};
        6'h06:   rmux = exit_q;
        6'h07:   rmux = from_host;
        6'h08:   rmux = {16'(con_n), 7'd0, con_any, con_any ? con_q : 8'd0};
        6'h09:   rmux = 32'd64 - {25'd0, rx_n};
        6'h0A:   rmux = {16'd0, lost};
        6'h0B:   rmux = {16'd0, ev_en};
        6'h0C:   rmux = insts;
        6'h0D:   rmux = pc[31:0];
        6'h0E:   rmux = pc_hi;
        6'h0F:   rmux = cycles;
        6'h10:   rmux = scratch;
        default: ;
      endcase
  end

endmodule
