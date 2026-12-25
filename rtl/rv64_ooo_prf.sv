// rv64_ooo_prf.sv - physical register file, write-through
//
// NA + ROB registers of 64 bits (NA: architectural ones, 64 with floating point), p0 reads as 0. A register
// written this cycle can be read as its new value, so a dependent selected while its producer finishes gets
// the result.
//
// "Live value table" organisation, like rv64_regfile: each write port has its own bank (1 write,
// NR reads: distributed RAM on FPGAs), and a table records which bank holds the newest value of
// each register. The banks have no reset: RISC-V does not define register values after reset.
// They start at zero at configuration / simulation start, and p0 is never written.
//
// Looking up that table and comparing with the registers written now would be the longest part of a read. So
// a reader brings the answer along (`src`): it is known since the register's wakeup, or since dispatch, for
// which the table is an output. NL ports are for everybody else and look it up themselves.

module rv64_ooo_prf #(
  parameter int ROB = 32,
  parameter int NA  = 32,
  parameter int NR  = 8,
  parameter int L0  = 0,                         // read ports L0 .. L0+NL-1 look up where to read
  parameter int NL  = 1,
  parameter int NW  = 4,
  parameter int PW  = $clog2(NA + ROB),          // (derived)
  parameter int BW  = $clog2(NW)                 // (derived)
)(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [NR-1:0][PW-1:0]  ra,
  /* verilator lint_off UNUSEDSIGNAL */          // (of those NL)
  input  logic [NR-1:0][BW:0] src,               // {written in this cycle, by which port}
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NR-1:0][63:0] rd,
  output logic [NA+ROB-1:0][BW-1:0] lvt,         // the bank written last
  input  logic [NW-1:0]       we,                // never two for one register
  input  logic [NW-1:0][PW-1:0]  wa,
  input  logic [NW-1:0][63:0] wd,
  input  logic [NW-1:0][63:0] wq                 // the same, for `src`: right only for results that are read in
                                                 // the cycle of their write (the others may be late)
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

  // ---- live value table (one compare per register: indexing the
  //      table by wa makes Yosys build wide shifters) ----
  for (genvar i = 0; i < NA + ROB; i++) begin : g_lvt
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) lvt[i] <= '0;
      else for (int w = 0; w < NW; w++) if (we[w] && wa[w] == PW'(i)) lvt[i] <= BW'(w);
    end
  end

  // ---- read ports: the value being written now, or a bank's ----
  for (genvar r = 0; r < NR; r++) begin : g_read
    logic [BW:0]   s;
    logic [63:0]   v;
    if (r >= L0 && r < L0 + NL) begin : g_look
      always_comb begin
        s = {1'b0, lvt[ra[r]]};
        for (int w = 0; w < NW; w++) if (we[w] && wa[w] == ra[r] && ra[r] != '0) s = {1'b1, BW'(w)};
      end
    end else begin : g_told
      assign s = src[r];
    end
    always_comb begin
      v = 64'b0;
      for (int w = 0; w < NW; w++) if (s[BW-1:0] == BW'(w)) v = v | (s[BW] ? ((r >= L0 && r < L0 + NL) ? wd[w] : wq[w]) : q[64*(NW*r + w) +: 64]);
    end
    assign rd[r] = v;
  end

endmodule
