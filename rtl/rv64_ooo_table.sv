// rv64_ooo_table.sv - what dispatch notes per instruction, by reorder-buffer number
//
// Up to W instructions are dispatched per cycle, into consecutive entries. With the entries
// spread over 2 or 4 banks (the lowest bits of the number) a bank never gets more than one
// of them: each has one write port and fits distributed RAM. No reset: an entry is read only
// after it has been written.

module rv64_ooo_table #(
  parameter int ROB = 32,                        // entries (power of two)
  parameter int W   = 3,                         // written per cycle: 2..4
  parameter int DW  = 64,                        // bits per entry
  parameter int NR  = 1,                         // read ports
  parameter int RW  = $clog2(ROB)                // (derived)
)(
  input  logic                  clk,
  input  logic [W-1:0]          we,
  input  logic [RW-1:0]         wa,              // entry of slot 0; slot i has wa + i
  input  logic [W-1:0][DW-1:0]  wd,
  input  logic [NR-1:0][RW-1:0] ra,
  output logic [NR-1:0][DW-1:0] rd
);
  localparam int NB = (W == 2) ? 2 : 4;
  localparam int BW = $clog2(NB);

  logic [DW*NB*NR-1:0] q;                        // what each bank holds for each read port
  for (genvar k = 0; k < NB; k++) begin : g_bank
    logic [DW-1:0]    mem [ROB/NB];
    logic [BW-1:0]    slot;                      // the slot that writes here, if there are so many
    logic [RW-BW-1:0] row;
    logic             en;
    logic [DW-1:0]    d;
    assign slot = BW'(k) - wa[BW-1:0];
    // (past the last bank: the next row)
    if (k == NB - 1) begin : g_last assign row = wa[RW-1:BW]; end
    else begin : g_wrap assign row = wa[RW-1:BW] + (RW-BW)'(wa[BW-1:0] > BW'(k)); end
    always_comb begin
      en = 1'b0;
      d  = '0;
      for (int s = 0; s < W; s++)
        if (slot == BW'(s)) begin
          en = we[s];
          d  = wd[s];
        end
    end
    always_ff @(posedge clk) if (en) mem[row] <= d;
    for (genvar r = 0; r < NR; r++) begin : g_q
      logic [RW-BW-1:0] rr;
      assign rr = ra[r][RW-1:BW];
      assign q[DW*(NB*r + k) +: DW] = mem[rr];
    end
  end

  for (genvar r = 0; r < NR; r++) begin : g_read
    logic [BW-1:0]    b;
    logic [DW*NB-1:0] held;
    assign b    = ra[r][BW-1:0];
    assign held = q[DW*NB*r +: DW*NB];
    // (its own variable: blocks that read and write one `rd` wake each other up for ever in Icarus)
    logic [DW-1:0] one;
    always_comb begin
      one = '0;
      for (int k = 0; k < NB; k++) one = one | (held[DW*k +: DW] & {DW{b == BW'(k)}});
    end
    assign rd[r] = one;
  end

endmodule
