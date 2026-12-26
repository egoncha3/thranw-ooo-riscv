// rv64_tlb.sv - small fully associative Sv39 TLB (no ASIDs)
//
// Holds leaf translations of 4 KiB, 2 MiB and 1 GiB pages. Only walks that
// succeeded are filled, so every entry has A = 1; D and the R/W/X/U bits
// are kept and checked against each access (the privilege, SUM and MXR in
// force can change without an SFENCE.VMA). Physical addresses are 32 bits,
// so a PPN is 20 bits (the walker never fills a translation above that).
//
// Lookup is combinational. A fill goes to the next entry in round-robin
// order; flush (SFENCE.VMA, satp write) invalidates everything, or with flush_pg
// (SFENCE.VMA with an address) the entry of whatever page holds flush_vpn.

module rv64_tlb
  import rv64_pkg::*;
#(
  parameter int ENTRIES = 8
)(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic        flush_pg,
  input  logic [26:0] flush_vpn,

  // lookup
  input  logic [26:0] vpn,
  output logic        hit,
  output logic [19:0] ppn,          // of the 4 KiB page holding the address
  output logic        r, w, x, u, d,
  output logic        nc,           // not cached (page-based memory type)
  // the same, before the entry is chosen: which one matches, and what each would answer
  output logic [ENTRIES-1:0]    e_hit,
  output logic [ENTRIES*20-1:0] e_pg,
  output logic [ENTRIES*5-1:0]  e_rwxud,        // {d, u, x, w, r}

  // fill (from the walker)
  input  logic        fill,
  input  logic [26:0] fill_vpn,
  input  logic [1:0]  fill_level,   // 0: 4 KiB, 1: 2 MiB, 2: 1 GiB
  input  logic [19:0] fill_ppn,
  input  logic        fill_r, fill_w, fill_x, fill_u, fill_d, fill_nc
);

  localparam int IW = $clog2(ENTRIES);

  // Per-entry storage in flat vectors (Icarus: no variable-indexed
  // sub-ranges of multi-dimensional arrays, no unpacked arrays in
  // always_comb sensitivity)
  logic [ENTRIES-1:0]    valid;
  logic [ENTRIES*27-1:0] e_vpn;
  logic [ENTRIES*2-1:0]  e_level;
  logic [ENTRIES*20-1:0] e_ppn;
  logic [ENTRIES*5-1:0]  e_perm;          // {d, u, x, w, r} per entry
  logic [ENTRIES-1:0]    e_nc;
  logic [IW-1:0]         next;

  // ---- lookup: one-hot match, AND-OR result --------------------------------
  logic [ENTRIES-1:0]    match;
  logic [ENTRIES-1:0]    over;            // shares addresses with the one to fill
  assign e_hit   = match;
  assign e_rwxud = e_perm;
  logic [ENTRIES*20-1:0] m_ppn;           // per entry: page PPN if matched, else 0
  logic [ENTRIES*5-1:0]  m_perm;
  logic [ENTRIES-1:0]    drop;            // holds the page to flush

  for (genvar g = 0; g < ENTRIES; g++) begin : g_entry
    logic [26:0] ev;
    logic [1:0]  el;
    logic [19:0] ep, pg;
    assign ev = e_vpn[g*27 +: 27];
    assign el = e_level[g*2 +: 2];
    assign ep = e_ppn[g*20 +: 20];
    assign match[g] = valid[g] && (ev[26:18] == vpn[26:18]) &&
                      (el == 2'd2 || ev[17:9] == vpn[17:9]) &&
                      (el != 2'd0 || ev[8:0]  == vpn[8:0]);
    assign drop[g]  = (ev[26:18] == flush_vpn[26:18]) &&
                      (el == 2'd2 || ev[17:9] == flush_vpn[17:9]) &&
                      (el != 2'd0 || ev[8:0]  == flush_vpn[8:0]);
    assign over[g]  = (ev[26:18] == fill_vpn[26:18]) &&
                      (el == 2'd2 || fill_level == 2'd2 || ev[17:9] == fill_vpn[17:9]) &&
                      (el != 2'd0 || fill_level != 2'd0 || ev[8:0]  == fill_vpn[8:0]);
    // superpages: the low VPN fields come from the address
    assign pg = (el == 2'd2) ? {ep[19:18], vpn[17:0]} :
                (el == 2'd1) ? {ep[19:9],  vpn[8:0]}  : ep;
    assign e_pg[g*20 +: 20]  = pg;
    assign m_ppn[g*20 +: 20] = match[g] ? pg : 20'b0;
    assign m_perm[g*5 +: 5]  = match[g] ? e_perm[g*5 +: 5] : 5'b0;
  end

  logic [19:0] ppn_or;
  logic [4:0]  perm_or;
  always_comb begin
    ppn_or  = 20'b0;
    perm_or = 5'b0;
    for (int i = 0; i < ENTRIES; i++) begin
      ppn_or  = ppn_or  | m_ppn[i*20 +: 20];
      perm_or = perm_or | m_perm[i*5 +: 5];
    end
  end

  assign hit = (match != '0);
  assign ppn = ppn_or;
  assign {d, u, x, w, r} = perm_or;
  assign nc  = ((match & e_nc) != '0);

  // ---- fill / flush ---------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid <= '0;
      next  <= '0;
    end else if (flush) begin
      valid <= flush_pg ? valid & ~drop : '0;
    end else if (fill) begin
      valid       <= valid & ~over;       // (or both would match: an access gets the OR of their PPNs)
      valid[next] <= 1'b1;
      next        <= next + 1'b1;
    end
  end

  // entry contents: no reset needed (guarded by valid)
  always_ff @(posedge clk) begin
    if (fill && !flush) begin
      for (int i = 0; i < ENTRIES; i++)          // (an index times 27 would be a multiplier)
        if (next == IW'(i)) begin
          e_vpn[i*27 +: 27] <= fill_vpn;
          e_level[i*2 +: 2] <= fill_level;
          e_ppn[i*20 +: 20] <= fill_ppn;
          e_perm[i*5 +: 5]  <= {fill_d, fill_u, fill_x, fill_w, fill_r};
          e_nc[i]           <= fill_nc;
        end
    end
  end

endmodule
