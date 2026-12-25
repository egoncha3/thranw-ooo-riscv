// rv64_itlb2.sv - second-level I-TLB
//
// Looked at only when the small I-TLB of the fetch unit misses, from registers,
// so it lengthens no path: a direct-mapped table in distributed RAM. A
// translation found here is copied to the small one, and fetch goes on after
// three cycles, without a word to the core. Otherwise `none` tells fetch to ask
// the core for a page walk, as it would have at once without this table.
//
// Only the page walks made for fetch fill it, so every entry was once in the
// small TLB too; a flush empties both. A superpage has an entry for each 4 KiB
// page of it that missed.
//
// With flush_pg (SFENCE.VMA with an address) only what may hold flush_vpn goes: the
// entry in its place, and all superpages in the same half of the address space. So
// the kernel's superpages stay when a page of a program changes, and nothing has to
// be compared with the addresses in the table.

module rv64_itlb2 #(
  parameter int ENTRIES = 128                     // power of two, at least 4
)(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic        flush_pg,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [26:0] flush_vpn,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        stop,          // fetch goes elsewhere (or pushed the walk marker)

  input  logic        miss,          // the small TLB doesn't know the page
  input  logic [26:0] vpn,           // ... this one, until `hit` or `none`
  output logic        none,          // not here either (level)
  output logic        hit,           // to be copied (one cycle):
  output logic [26:0] h_vpn,
  output logic [1:0]  h_level,
  output logic [19:0] h_ppn,
  output logic [4:0]  h_perm,

  input  logic        fill,          // from the walker
  input  logic [26:0] fill_vpn,
  input  logic [1:0]  fill_level,
  input  logic [19:0] fill_ppn,
  input  logic [4:0]  fill_perm
);

  localparam int IW = $clog2(ENTRIES);
  localparam int TW = 27 - IW;
  localparam int DW = TW + 2 + 20 + 5;

  logic [ENTRIES-1:0] valid, big, upper;        // superpage; in the upper half
  logic [ENTRIES-1:0] drop, at_fill;              // what flush_pg removes; the entry to fill
  for (genvar g = 0; g < ENTRIES; g++) begin : g_sel
    assign drop[g]    = flush_vpn[IW-1:0] == IW'(g) || (big[g] && upper[g] == flush_vpn[26]);
    assign at_fill[g] = fill_vpn[IW-1:0] == IW'(g);
  end
  (* ram_style = "distributed" *) logic [DW-1:0] tab [ENTRIES];
  initial for (int i = 0; i < ENTRIES; i++) tab[i] = '0;

  logic          s1, s2;                          // a lookup reads the table / compares
  logic [26:0]   vpn_q;
  logic [DW-1:0] rd;
  logic          rd_v, same;
  logic [TW-1:0] rd_tag;
  assign {rd_tag, h_level, h_ppn, h_perm} = rd;
  assign h_vpn = vpn_q;
  assign same  = rd_v && rd_tag == vpn_q[26:IW];
  assign hit   = s2 && same;                      // (the small TLB ignores it while it is flushed)

  always_ff @(posedge clk) begin
    vpn_q <= (s1 || s2) ? vpn_q : vpn;
    rd    <= tab[vpn_q[IW-1:0]];
    if (fill && !flush) begin                    // (a fill during a flush is lost, also for an entry that stays)
      big <= (big & ~at_fill) | (fill_level != 2'd0 ? at_fill : '0);
      upper <= (upper & ~at_fill) | (fill_vpn[26] ? at_fill : '0);
      tab[fill_vpn[IW-1:0]] <= {fill_vpn[26:IW], fill_level, fill_ppn, fill_perm};
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid <= '0;
      s1    <= 1'b0;
      s2    <= 1'b0;
      rd_v  <= 1'b0;
      none  <= 1'b0;
    end else begin
      s1   <= miss && !s1 && !s2 && !none && !stop;
      s2   <= s1 && !stop && !flush;             // (what was read may be gone)
      rd_v <= valid[vpn_q[IW-1:0]];
      none <= (none || (s2 && !same)) && !stop;
      if (flush)     valid <= flush_pg ? valid & ~drop : '0;
      else if (fill) valid <= valid | at_fill;
    end
  end

endmodule
