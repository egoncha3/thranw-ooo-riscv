// rv64_hub_port.sv - what a core's memory port tells rv64_hub besides AXI (docs/two-cores.md). In no SoC yet
//
// rv64_biu and rv64_axi_xbar stay as they are. Both let an address through in the cycle in which it comes, so what the hub wants
// to know about it can go beside them: the read ID says which miss of the D$ (0..MSHRS-1), or that it is an I$ refill (8..11) or an
// uncached read (15). In the other direction the hub's `rexcl` needs nothing at all: it belongs to the beat that the core sees.
//
// OWN is a request without an answer on the read channel (`ownvalid` instead), so it asks for one doubleword and gets none.

module rv64_hub_port #(
  parameter int MSHRS = 4,                       // of the D$: 2..4
  parameter int WAYS  = 4
)(
  input  logic [MSHRS-1:0][1:0]      d_kind,     // of each miss: 0 SHARE, 1 WRITE, 2 OWN
  input  logic [MSHRS-1:0][WAYS-1:0] d_way,      // ... its way, one-hot

  input  logic [3:0]                 arid,       // on offer from rv64_biu
  input  logic [7:0]                 arlen_i,
  output logic [7:0]                 arlen,
  output logic [2:0]                 arkind,
  output logic [1:0]                 arway
);

  logic [1:0] kind;
  always_comb begin
    kind  = 2'd0;
    arway = 2'd0;
    for (int i = 0; i < MSHRS; i++) if (arid == 4'(i)) begin
      kind = d_kind[i];
      for (int w = 0; w < WAYS; w++) if (d_way[i][w]) arway = 2'(w);
    end
    // rv64_hub's: 0 PLAIN, 1 CODE, 2 SHARE, 3 WRITE, 4 OWN
    arkind = (arid == 4'd15) ? 3'd0 : arid[3] ? 3'd1 : 3'd2 + {1'b0, kind};
  end
  assign arlen = (arkind == 3'd4) ? 8'd0 : arlen_i;

endmodule
