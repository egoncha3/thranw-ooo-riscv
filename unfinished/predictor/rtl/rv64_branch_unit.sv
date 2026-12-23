// rv64_branch_unit.sv - branch condition evaluation

module rv64_branch_unit
  import rv64_pkg::*;
(
  input  logic [2:0]  funct3,
  input  logic [63:0] a,
  input  logic [63:0] b,
  output logic        taken
);

  always_comb begin
    case (funct3)
      F3_BEQ:  taken = (a == b);
      F3_BNE:  taken = (a != b);
      F3_BLT:  taken = ($signed(a) <  $signed(b));
      F3_BGE:  taken = ($signed(a) >= $signed(b));
      F3_BLTU: taken = (a <  b);
      F3_BGEU: taken = (a >= b);
      default: taken = 1'b0;
    endcase
  end

endmodule
