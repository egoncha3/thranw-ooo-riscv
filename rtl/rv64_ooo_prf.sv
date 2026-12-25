// rv64_ooo_prf.sv - physical register file, write-through
//
// NA + ROB registers of 64 bits (NA: architectural ones, 64 with floating point), p0 reads as 0. A register written this cycle reads as its new
// value, so a dependent selected while its producer finishes gets the result.
//
// "Live value table" organisation, like rv64_regfile: each write port has its own bank (1 write,
// NR reads: distributed RAM on FPGAs), and a table records which bank holds the newest value of
// each register. The banks have no reset: RISC-V does not define register values after reset.
// They start at zero at configuration / simulation start, and p0 is never written.

module rv64_ooo_prf #(
  parameter int ROB = 32,
  parameter int NA  = 32,
  parameter int NR  = 8,
  parameter int NW  = 4,
  parameter int PW  = $clog2(NA + ROB),          // (derived)
  parameter int BW  = $clog2(NW)                 // (derived)
)(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [NR-1:0][PW-1:0]  ra,
  output logic [NR-1:0][63:0] rd,
  input  logic [NW-1:0]       we,                // never two for one register
  input  logic [NW-1:0][PW-1:0]  wa,
  input  logic [NW-1:0][63:0] wd
);

  // ---- banks: q has what each bank holds for each read port (flat for Icarus) ----
  logic [64*NW*NR-1:0] q;
  for (genvar w = 0; w < NW; w++) begin : g_bank
    // (without the attribute Yosys takes flip-flops from 13 read ports on: ten times the LUTs)
    (* ram_style = "distributed" *) logic [63:0] bank [NA+ROB];
    initial for (int i = 0; i < NA + ROB; i++) bank[i] = 64'b0;
    always_ff @(posedge clk) if (we[w] && wa[w] != '0) bank[wa[w]] <= wd[w];
    // Continuous assignments: Icarus does not re-evaluate always_* blocks when
    // an unpacked-array element changes.
    for (genvar r = 0; r < NR; r++) begin : g_q
      assign q[64*(NW*r + w) +: 64] = bank[ra[r]];
    end
  end

  // ---- live value table: the bank written last (one compare per register: indexing the
  //      table by wa makes Yosys build wide shifters) ----
  logic [NA+ROB-1:0][BW-1:0] lvt;
  for (genvar i = 0; i < NA + ROB; i++) begin : g_lvt
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) lvt[i] <= '0;
      else for (int w = 0; w < NW; w++) if (we[w] && wa[w] == PW'(i)) lvt[i] <= BW'(w);
    end
  end

  // ---- read ports: the value being written now, else the live bank's ----
  for (genvar r = 0; r < NR; r++) begin : g_read
    logic [PW-1:0]    ix;
    logic             hit;                       // written this cycle, by `port`
    logic [BW-1:0]    port, live;
    logic [64*NW-1:0] held;
    assign ix   = ra[r];
    assign live = lvt[ix];
    assign held = q[64*NW*r +: 64*NW];
    always_comb begin
      hit  = 1'b0;
      port = '0;
      for (int w = 0; w < NW; w++)
        if (we[w] && wa[w] == ix && ix != '0) begin
          hit  = 1'b1;
          port = BW'(w);
        end
    end
    assign rd[r] = hit ? wd[port] : held[64*live +: 64];
  end

endmodule
