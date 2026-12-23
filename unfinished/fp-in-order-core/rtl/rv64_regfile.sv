// rv64_regfile.sv - 32 x 64-bit register file, 4 read / 2 write ports
//
// "Live value table" organisation: each write port has its own bank
// (1 write, 4 reads: distributed RAM on FPGAs), and a 31-bit table records
// which bank holds the newest value of each register. When both ports write
// the same register, port 1 (the younger lane) wins.
//
// x0 is hard-wired to zero (ZERO = 0: an ordinary register, for f0). Reads are combinational and write-through from
// both write ports, so WB -> ID needs no forwarding path. The arrays have no
// reset: RISC-V does not define register values after reset; they start at
// zero at configuration / simulation start.

module rv64_regfile #(
  parameter logic ZERO = 1'b1
)(
  input  logic        clk,

  input  logic [4:0]  ra0, ra1, ra2, ra3,
  output logic [63:0] rd0, rd1, rd2, rd3,

  input  logic        we0,
  input  logic [4:0]  wa0,
  input  logic [63:0] wd0,
  input  logic        we1,
  input  logic [4:0]  wa1,
  input  logic [63:0] wd1
);

  logic [63:0] bank0 [32];
  logic [63:0] bank1 [32];
  logic [31:0] lvt;                              // 1: bank1 is newest ([0] unused if ZERO)

  initial begin
    for (int i = 0; i < 32; i++) begin
      bank0[i] = 64'b0;
      bank1[i] = 64'b0;
    end
    lvt = 32'b0;
  end

  always_ff @(posedge clk) begin
    if (we0) bank0[wa0] <= wd0;
    if (we1) bank1[wa1] <= wd1;
    if (we0 && (!ZERO || wa0 != 5'd0)) lvt[wa0] <= 1'b0;
    if (we1 && (!ZERO || wa1 != 5'd0)) lvt[wa1] <= 1'b1;    // later assignment: port 1 wins
  end

  // Continuous assignments: Icarus does not re-evaluate always_* blocks when
  // an unpacked-array element changes.
  logic [63:0] v0, v1, v2, v3;
  assign v0 = lvt[ra0] ? bank1[ra0] : bank0[ra0];
  assign v1 = lvt[ra1] ? bank1[ra1] : bank0[ra1];
  assign v2 = lvt[ra2] ? bank1[ra2] : bank0[ra2];
  assign v3 = lvt[ra3] ? bank1[ra3] : bank0[ra3];

  assign rd0 = (ZERO && ra0 == 5'd0) ? 64'b0 : (we1 && wa1 == ra0) ? wd1 : (we0 && wa0 == ra0) ? wd0 : v0;
  assign rd1 = (ZERO && ra1 == 5'd0) ? 64'b0 : (we1 && wa1 == ra1) ? wd1 : (we0 && wa0 == ra1) ? wd0 : v1;
  assign rd2 = (ZERO && ra2 == 5'd0) ? 64'b0 : (we1 && wa1 == ra2) ? wd1 : (we0 && wa0 == ra2) ? wd0 : v2;
  assign rd3 = (ZERO && ra3 == 5'd0) ? 64'b0 : (we1 && wa1 == ra3) ? wd1 : (we0 && wa0 == ra3) ? wd0 : v3;

endmodule
