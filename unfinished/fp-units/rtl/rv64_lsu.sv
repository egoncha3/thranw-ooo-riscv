// rv64_lsu.sv - load/store byte-lane alignment (64-bit data path)
//
// Stores: replicate the data across byte lanes and generate byte enables.
// Loads : pick the addressed byte/half/word out of the 64-bit doubleword and
//         sign- or zero-extend it. Misaligned accesses trap before they get
//         here.

module rv64_lsu
  import rv64_pkg::*;
(
  input  logic [2:0]  funct3,
  input  logic [2:0]  addr_lo,

  // Store path
  input  logic [63:0] store_data,
  output logic [63:0] wdata,
  output logic [7:0]  be,

  // Load path
  input  logic [63:0] rdata,
  output logic [63:0] load_data
);

  // Store formatting
  always_comb begin
    case (funct3[1:0])
      2'b00: begin                                  // SB
        wdata = {8{store_data[7:0]}};
        be    = 8'b0000_0001 << addr_lo;
      end
      2'b01: begin                                  // SH
        wdata = {4{store_data[15:0]}};
        be    = 8'b0000_0011 << {addr_lo[2:1], 1'b0};
      end
      2'b10: begin                                  // SW
        wdata = {2{store_data[31:0]}};
        be    = addr_lo[2] ? 8'b1111_0000 : 8'b0000_1111;
      end
      default: begin                                // SD
        wdata = store_data;
        be    = 8'hFF;
      end
    endcase
  end

  // Load extraction
  logic [7:0]  byte_sel;
  logic [15:0] half_sel;
  logic [31:0] word_sel;

  always_comb begin
    byte_sel = rdata[8*addr_lo +: 8];
    half_sel = rdata[16*addr_lo[2:1] +: 16];
    word_sel = addr_lo[2] ? rdata[63:32] : rdata[31:0];

    case (funct3)
      F3_B:    load_data = {{56{byte_sel[7]}}, byte_sel};
      F3_BU:   load_data = {56'b0, byte_sel};
      F3_H:    load_data = {{48{half_sel[15]}}, half_sel};
      F3_HU:   load_data = {48'b0, half_sel};
      F3_W:    load_data = {{32{word_sel[31]}}, word_sel};
      F3_WU:   load_data = {32'b0, word_sel};
      default: load_data = rdata;                   // LD
    endcase
  end

endmodule
