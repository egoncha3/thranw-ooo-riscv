// rv64_forward_unit.sv - one EX operand's forwarding mux (dual-issue, 6 sources)
//
// Picks the youngest in-flight producer of `rs`, in priority order
//   M1 lane 1 > M1 lane 0 > M2 lane 1 > M2 lane 0 > WB lane 1 > WB lane 0 > regfile
// (lane 1 is always younger than lane 0 in the same stage). Late results
// (load data, multiply product) are not available in M1: the issue logic
// keeps their consumers out of EX until the producer reaches M2, so the
// core clears m1a_we for those. Plain assigns so Icarus re-evaluates.

module rv64_forward_unit (
  input  logic [4:0]  rs,
  input  logic [63:0] reg_val,     // value read in ID (captured in ID/EX)

  input  logic        m1b_we,  input logic [4:0] m1b_rd,  input logic [63:0] m1b_val,
  input  logic        m1a_we,  input logic [4:0] m1a_rd,  input logic [63:0] m1a_val,
  input  logic        m2b_we,  input logic [4:0] m2b_rd,  input logic [63:0] m2b_val,
  input  logic        m2a_we,  input logic [4:0] m2a_rd,  input logic [63:0] m2a_val,
  input  logic        wbb_we,  input logic [4:0] wbb_rd,  input logic [63:0] wbb_val,
  input  logic        wba_we,  input logic [4:0] wba_rd,  input logic [63:0] wba_val,

  output logic [63:0] val
);

  logic nz, h_m1b, h_m1a, h_m2b, h_m2a, h_wbb, h_wba;
  assign nz    = (rs != 5'd0);
  assign h_m1b = nz && m1b_we && (m1b_rd == rs);
  assign h_m1a = nz && m1a_we && (m1a_rd == rs);
  assign h_m2b = nz && m2b_we && (m2b_rd == rs);
  assign h_m2a = nz && m2a_we && (m2a_rd == rs);
  assign h_wbb = nz && wbb_we && (wbb_rd == rs);
  assign h_wba = nz && wba_we && (wba_rd == rs);

  assign val = h_m1b ? m1b_val :
               h_m1a ? m1a_val :
               h_m2b ? m2b_val :
               h_m2a ? m2a_val :
               h_wbb ? wbb_val :
               h_wba ? wba_val : reg_val;

endmodule
