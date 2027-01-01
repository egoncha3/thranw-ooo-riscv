// rv64_ldfmt.sv - a load's result from one source of its doubleword
//
// The out-of-order core aligns and extends the data of every source (cache way, store-queue entry, refill
// beat) before it knows which one is right: that takes as long as finding out, and leaves the result ready.
// `mask` says which bytes of the doubleword the source has; `fmask` the same for the result's bytes. Bytes that
// come from an extension belong to the byte with the sign; those that are always 0 (or 1, FLW's box) are there anyway.

module rv64_ldfmt (
  input  logic [2:0]  funct3,
  input  logic [2:0]  lo,                        // address [2:0], aligned
  input  logic        box,                       // FLW: ones above the word
  input  logic [63:0] data,
  input  logic [7:0]  mask,
  output logic [63:0] fdata,
  output logic [7:0]  fmask
);

  logic [7:0] b0, b1, b2, b3, ext;
  logic       m0, m1, m2, m3, sg, ms, one;       // sg, ms: the sign, and whether the source has it
  assign b0 = data[8*lo +: 8];
  assign m0 = mask[lo];
  assign b1 = data[16*lo[2:1]+8 +: 8];
  assign m1 = mask[{lo[2:1], 1'b1}];
  assign b2 = lo[2] ? data[55:48] : data[23:16];
  assign m2 = lo[2] ? mask[6]     : mask[2];
  assign b3 = lo[2] ? data[63:56] : data[31:24];
  assign m3 = lo[2] ? mask[7]     : mask[3];
  assign one = funct3[2] || box;                 // nothing to fetch for the bytes above
  assign sg  = (funct3[1:0] == 2'd0) ? b0[7] : (funct3[1:0] == 2'd1) ? b1[7] : b3[7];
  assign ms  = one || ((funct3[1:0] == 2'd0) ? m0 : (funct3[1:0] == 2'd1) ? m1 : m3);
  assign ext = {8{box || (sg && !funct3[2])}};

  always_comb begin
    case (funct3[1:0])
      2'd0:    begin fdata = {{7{ext}}, b0};              fmask = {{7{ms}}, m0};             end
      2'd1:    begin fdata = {{6{ext}}, b1, b0};          fmask = {{6{ms}}, m1, m0};         end
      2'd2:    begin fdata = {{4{ext}}, b3, b2, b1, b0};  fmask = {{4{ms}}, m3, m2, m1, m0}; end
      default: begin fdata = data;                        fmask = mask;                      end
    endcase
  end

endmodule
