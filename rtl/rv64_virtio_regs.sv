// rv64_virtio_regs.sv - the registers of virtio-mmio devices whose device side is software elsewhere
//
// DEVS devices with QUEUES queues each. Two ports to the same registers:
//   g_*  the processor's: the layout of virtio 1.2, 4.2.2 (version 2), 0x1000 per device
//   h_*  the ARM's (below), 0x100 per device, 32 bits
// Nothing here waits for the ARM, with one exception: after the processor has reset a device
// (Status = 0), reading Status takes until the ARM says it no longer uses the old
// queues, or 2^WAIT cycles, for when nobody is there.
//
//   +00 RW  device ID (0: no device)      +18 R   QueueReady, a bit per queue
//   +04 R   Status                        +20 W   device features, +24 upper half
//   +08 R   QueueNotify, a bit per queue; writing 1 clears
//   +0C R   InterruptStatus; writing 1 sets
//   +10 R   reset pending; writing 1: old queues are no longer used
//   +14 RW  ConfigGeneration              +28 R   driver features, +2C upper half
//   +40 + 10 q  R  QueueNum, addresses of descriptors, driver ring, device ring (32 bits)
//   +80..BF W   configuration space
//
// clr_n: the processor's half (reset with the core). The ARM's settings stay.

module rv64_virtio_regs #(
  parameter int DEVS   = 4,                      // power of two
  parameter int QUEUES = 2,                      // power of two
  parameter int QMAX   = 128,                    // entries per queue
  parameter int WAIT   = 24,
  parameter int DW     = $clog2(DEVS),           // (derived)
  parameter int QW     = $clog2(QUEUES)
)(
  input  logic            clk,
  input  logic            rst_n,
  input  logic            clr_n,

  input  logic [DW+11:3]  g_addr,
  input  logic            g_we,
  input  logic [7:0]      g_be,
  input  logic [63:0]     g_wdata,
  input  logic            g_rsel,                // a read of g_addr is waiting
  output logic            g_wait,
  output logic [63:0]     g_rdata,
  output logic [DEVS-1:0] irq,

  input  logic [DW+7:2]   h_waddr,
  input  logic            h_we,
  input  logic [31:0]     h_wdata,
  input  logic [DW+7:2]   h_raddr,
  output logic [31:0]     h_rdata,
  output logic [DEVS-1:0] event_dev              // QueueNotify or a reset
);

  localparam int QT = DEVS * QUEUES;

  // ------------------------------------------------- the processor's writes
  logic [DW-1:0] gd, hw, hr;                     // device: of the processor's access, the ARM's write, its read
  logic [8:0]    ga;                             // doubleword within the device
  logic          lo, hi;                         // write of the lower / upper word
  assign gd = g_addr[DW+11:12];
  assign ga = g_addr[11:3];
  assign lo = g_we && g_be[3:0] == 4'hF;
  assign hi = g_we && g_be[7:4] == 4'hF;
  assign hw = h_waddr[DW+7:8];
  assign hr = h_raddr[DW+7:8];

  logic [DEVS-1:0]      f_sel, f_none, d_sel, d_none;       // feature words: which half; none of the two
  logic [DEVS*QW-1:0]   q_sel;
  logic [DEVS-1:0]      q_none;
  logic [DEVS*8-1:0]    status;
  logic [DEVS*2-1:0]    int_st;
  logic [DEVS-1:0]      rst_pend;
  logic [QT-1:0]        ready, notify;
  logic [DEVS*32-1:0]   dev_id;
  logic [DEVS*8-1:0]    gen;
  logic [WAIT-1:0]      timer;

  logic [QW-1:0]        qs;                      // selected queue of this device
  logic [DW+QW-1:0]     qx;
  logic                 q_ok, g_reset;
  always_comb begin
    qs   = '0;
    q_ok = 1'b0;
    for (int d = 0; d < DEVS; d++) if (gd == DW'(d)) begin
      qs   = q_sel[d*QW +: QW];
      q_ok = !q_none[d];
    end
  end
  assign qx      = {gd, qs};
  assign g_reset = lo && ga == 9'h00E && g_wdata[7:0] == 8'd0;

  for (genvar d = 0; d < DEVS; d++) begin : g_dev
    logic me, h_me, clear;
    assign me    = gd == DW'(d);
    assign h_me  = h_we && hw == DW'(d);
    assign clear = me && g_reset;
    assign irq[d]       = int_st[2*d +: 2] != 2'b00;
    assign event_dev[d] = rst_pend[d] || notify[d*QUEUES +: QUEUES] != '0;

    always_ff @(posedge clk or negedge clr_n) begin
      if (!clr_n) begin
        f_sel[d] <= 1'b0;  f_none[d] <= 1'b0;  d_sel[d] <= 1'b0;  d_none[d] <= 1'b0;
        q_sel[d*QW +: QW] <= '0;  q_none[d] <= 1'b0;
        status[8*d +: 8] <= 8'd0;  int_st[2*d +: 2] <= 2'b00;  rst_pend[d] <= 1'b0;
      end else begin
        if (me && hi && ga == 9'h002) begin f_sel[d] <= g_wdata[32];  f_none[d] <= g_wdata[63:33] != '0; end
        if (me && hi && ga == 9'h004) begin d_sel[d] <= g_wdata[32];  d_none[d] <= g_wdata[63:33] != '0; end
        if (me && lo && ga == 9'h006) begin
          q_sel[d*QW +: QW] <= g_wdata[QW-1:0];
          q_none[d]         <= g_wdata[31:QW] != '0;
        end
        if (me && lo && ga == 9'h00E) status[8*d +: 8] <= g_wdata[7:0];
        if (clear)                                          rst_pend[d] <= 1'b1;
        else if (h_me && h_waddr[7:2] == 6'h04 && h_wdata[0]) rst_pend[d] <= 1'b0;
        // (an interrupt that arrives while another is acknowledged stays)
        if (clear) int_st[2*d +: 2] <= 2'b00;
        else       int_st[2*d +: 2] <= (int_st[2*d +: 2] & ~((me && hi && ga == 9'h00C) ? g_wdata[33:32] : 2'b00))
                                     | ((h_me && h_waddr[7:2] == 6'h03 && !rst_pend[d]) ? h_wdata[1:0] : 2'b00);
      end
    end

    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        dev_id[32*d +: 32] <= '0;  gen[8*d +: 8] <= '0;
      end else if (h_me) begin
        if (h_waddr[7:2] == 6'h00) dev_id[32*d +: 32] <= h_wdata;
        if (h_waddr[7:2] == 6'h05) gen[8*d +: 8]      <= h_wdata[7:0];
      end
    end

    for (genvar q = 0; q < QUEUES; q++) begin : g_q
      always_ff @(posedge clk or negedge clr_n) begin
        if (!clr_n) begin
          ready[d*QUEUES+q] <= 1'b0;  notify[d*QUEUES+q] <= 1'b0;
        end else begin
          if (clear) ready[d*QUEUES+q] <= 1'b0;
          else if (me && hi && ga == 9'h008 && q_ok && qs == QW'(q)) ready[d*QUEUES+q] <= g_wdata[32];
          if (clear) notify[d*QUEUES+q] <= 1'b0;
          else if (me && lo && ga == 9'h00A && g_wdata[31:0] == 32'(q)) notify[d*QUEUES+q] <= 1'b1;
          else if (h_me && h_waddr[7:2] == 6'h02 && h_wdata[q]) notify[d*QUEUES+q] <= 1'b0;
        end
      end
    end
  end

  always_ff @(posedge clk or negedge clr_n) begin
    if (!clr_n)            timer <= '0;
    else if (g_reset)      timer <= '1;
    else if (timer != '0)  timer <= timer - 1'b1;
  end

  // ------------------------------------------- small memories, one writer each
  logic [31:0] q_mem [QT*4];                     // {device, queue, what}: number, descriptors, driver, device ring
  logic [31:0] df_mem [DEVS*2];                  // device features, from the ARM
  logic [31:0] gf_mem [DEVS*2];                  // driver features, from the processor
  logic [31:0] c0_mem [DEVS*8];                  // configuration space, even and odd words
  logic [31:0] c1_mem [DEVS*8];
  logic        q_we;
  logic [1:0]  q_what;
  assign q_we   = lo && q_ok && (ga == 9'h007 || ga == 9'h010 || ga == 9'h012 || ga == 9'h014);
  assign q_what = (ga == 9'h007) ? 2'd0 : (ga == 9'h010) ? 2'd1 : (ga == 9'h012) ? 2'd2 : 2'd3;
  always_ff @(posedge clk) begin
    if (q_we)                                          q_mem[{qx, q_what}] <= g_wdata[31:0];
    if (lo && ga == 9'h004 && !d_none[gd])             gf_mem[{gd, d_sel[gd]}] <= g_wdata[31:0];
    if (h_we && h_waddr[7:3] == 5'h04)                 df_mem[{hw, h_waddr[2]}] <= h_wdata;
    if (h_we && h_waddr[7:6] == 2'b10 && !h_waddr[2])  c0_mem[{hw, h_waddr[5:3]}] <= h_wdata;
    if (h_we && h_waddr[7:6] == 2'b10 &&  h_waddr[2])  c1_mem[{hw, h_waddr[5:3]}] <= h_wdata;
  end

  // --------------------------------------------------------------- reads
  logic [31:0] g_id;
  logic [7:0]  g_st, g_gen;
  logic [1:0]  g_int;
  logic        g_pend, g_fnone, g_fsel, g_rdy;
  always_comb begin
    g_id = '0;  g_st = '0;  g_gen = '0;  g_int = '0;  g_pend = 1'b0;  g_fnone = 1'b0;  g_fsel = 1'b0;
    for (int d = 0; d < DEVS; d++) if (gd == DW'(d)) begin
      g_id    = dev_id[32*d +: 32];
      g_st    = status[8*d +: 8];
      g_gen   = gen[8*d +: 8];
      g_int   = int_st[2*d +: 2];
      g_pend  = rst_pend[d];
      g_fnone = f_none[d];
      g_fsel  = f_sel[d];
    end
    g_rdy = 1'b0;
    for (int i = 0; i < QT; i++) if (qx == (DW+QW)'(i)) g_rdy = ready[i] && q_ok;
  end
  assign g_wait = g_rsel && ga == 9'h00E && g_pend && timer != '0;

  always_comb begin
    g_rdata = 64'd0;
    case (ga)
      9'h000:  g_rdata = {32'd2, 32'h7472_6976};                          // version, "virt"
      9'h001:  g_rdata = {32'h3436_5652, g_id};                           // vendor "RV64", device
      9'h002:  g_rdata = {32'd0, g_fnone ? 32'd0 : df_mem[{gd, g_fsel}]};
      9'h006:  g_rdata = {q_ok ? 32'(QMAX) : 32'd0, 32'd0};
      9'h008:  g_rdata = {31'd0, g_rdy, 32'd0};
      9'h00C:  g_rdata = {62'd0, g_int};
      9'h00E:  g_rdata = {56'd0, g_st};
      9'h01F:  g_rdata = {24'd0, g_gen, 32'd0};
      default: if (ga[8:3] == 6'b000100) g_rdata = {c1_mem[{gd, ga[2:0]}], c0_mem[{gd, ga[2:0]}]};
    endcase
  end

  logic [31:0] h_reg;
  always_comb begin
    h_reg = 32'd0;
    for (int d = 0; d < DEVS; d++) if (hr == DW'(d))
      case (h_raddr[7:2])
        6'h00:   h_reg = dev_id[32*d +: 32];
        6'h01:   h_reg = {24'd0, status[8*d +: 8]};
        6'h02:   h_reg = 32'(notify[d*QUEUES +: QUEUES]);
        6'h03:   h_reg = {30'd0, int_st[2*d +: 2]};
        6'h04:   h_reg = {31'd0, rst_pend[d]};
        6'h05:   h_reg = {24'd0, gen[8*d +: 8]};
        6'h06:   h_reg = 32'(ready[d*QUEUES +: QUEUES]);
        default: ;
      endcase
    if (h_raddr[7:3] == 5'h05) h_reg = gf_mem[{hr, h_raddr[2]}];
    if (h_raddr[7:6] == 2'b01) h_reg = q_mem[{hr, h_raddr[4 +: QW], h_raddr[3:2]}];
  end
  assign h_rdata = h_reg;

endmodule
