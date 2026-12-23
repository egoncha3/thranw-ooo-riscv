// rv64_ooo_prf.sv - physical register file, write-through
//
// 32 + ROB registers of 64 bits, p0 reads as 0. A register written this cycle reads as its new
// value, so a dependent selected while its producer finishes gets the result.
// (Written for clarity: an FPGA version would bank it per write port with a
// live-value table, like rv64_regfile.)

module rv64_ooo_prf #(
  parameter int ROB = 32,
  parameter int NR  = 8,
  parameter int NW  = 4,
  parameter int PW  = $clog2(32 + ROB)           // (derived)
)(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [NR-1:0][PW-1:0]  ra,
  output logic [NR-1:0][63:0] rd,
  input  logic [NW-1:0]       we,                // never two for one register
  input  logic [NW-1:0][PW-1:0]  wa,
  input  logic [NW-1:0][63:0] wd
);

  logic [32+ROB-1:0][63:0] mem;

  for (genvar r = 0; r < NR; r++) begin : g_read
    logic [63:0] v, a;
    logic [PW-1:0]  ix;
    assign ix = ra[r];
    assign a  = mem[ix];
    always_comb begin
      v = a;
      for (int w = 0; w < NW; w++)
        if (we[w] && wa[w] == ix) v = wd[w];
    end
    assign rd[r] = (ix == '0) ? 64'b0 : v;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mem <= '0;
    else for (int w = 0; w < NW; w++) if (we[w]) mem[wa[w]] <= wd[w];
  end

endmodule
