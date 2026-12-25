// rv64_ptw.sv - Sv39 page-table walker
//
// Started from EX for an access that missed in the D-TLB, or for an I-TLB
// miss marker that reached EX. Reads PTEs through the D$ (the core injects
// each read into M1 and hands back the doubleword from M2), so walks see
// all older stores. Hardware never writes PTEs: A = 0, or D = 0 for a
// write, is a page fault (Svade); so is a reserved encoding (W without R,
// bits 63:54 set: no Svnapot / Svpbmt), a non-leaf with D, A or U set, a
// misaligned superpage or a leaf permission failure. A PTE address outside
// cacheable RAM, or a leaf whose physical address needs more than 32 bits,
// is an access fault.
//
// Before it reads anything it looks (one cycle) into
//  - a second-level TLB for both sides: L2_SETS x 4 pages of 4 KiB, filled by every walk that ends in
//    one. If the access isn't allowed by what is found there (or D = 0), memory is asked
//    after all: software may have changed the PTE without telling, if that only allows more
//  - the last 8 pointers to tables of 4 KiB pages and 4 to tables of 2 MiB pages, so that
//    most walks read one PTE
// SFENCE.VMA and satp writes (flush) empty all that, except that one with an address (flush_pg) only takes
// that page out of the TLB. What a walk under way has read by then is used for nothing here.
//
// `look`: only see whether the second-level TLB has it. Then nothing is read, `done` comes with a hit or not
// at all. For accesses that may not be meant to happen (rv64_ooo_lsu).
//
// Result (one-cycle pulse on done): fault = 0 ok (fill_* valid), 1 access
// fault, 2 page fault.

module rv64_ptw
  import rv64_pkg::*;
#(
  parameter int L2_SETS = 64                     // power of two; 0: no second-level TLB
)(
  input  logic        clk,
  input  logic        rst_n,

  input  logic        start,
  input  logic        look,          // with start
  input  logic        flush,
  input  logic        flush_pg,
  input  logic [26:0] flush_vpn,
  input  logic [26:0] vpn,
  input  logic [1:0]  acc,           // ACC_X / ACC_R / ACC_W
  input  logic [1:0]  priv,          // effective privilege of the access
  input  logic        sum,
  input  logic        mxr,
  input  logic [43:0] satp_ppn,
  input  logic        pbmte,         // bits 62:61 are the memory type (else reserved)
  output logic        busy,

  // PTE reads through the D$
  output logic        mem_req,
  output logic [31:0] mem_addr,
  input  logic        mem_ack,       // the read entered M1
  input  logic        mem_rvalid,    // its data is in M2
  /* verilator lint_off UNUSEDSIGNAL */          // G and RSW bits
  input  logic [63:0] mem_rdata,
  /* verilator lint_on UNUSEDSIGNAL */

  output logic        done,
  output logic [1:0]  fault,
  output logic [26:0] fill_vpn,
  output logic [1:0]  fill_level,
  output logic [19:0] fill_ppn,
  output logic        fill_r, fill_w, fill_x, fill_u, fill_d,
  output logic        fill_nc        // memory type NC or IO: not cached
);

  localparam logic [1:0] S_IDLE = 2'd0, S_REQ = 2'd1, S_WAIT = 2'd2, S_LOOK = 2'd3;

  (* fsm_encoding = "none" *) logic [1:0] state;
  logic [1:0]  level;
  logic [19:0] base;                 // PPN of the current table
  logic [26:0] r_vpn;
  logic [1:0]  r_acc, r_priv;
  logic        r_sum, r_mxr;

  assign busy = (state != S_IDLE);
  logic [43:0] p_ppn;
  logic        filled;               // the result comes from memory
  logic        bad, pointer, ptr_fault, next_af;
  logic        r_look, stale;        // only a look; a flush since the start

  // ------------------------------------------------ second-level TLB (S_LOOK)
  // LUT-RAM. {tag, PPN, nc, d, u, x, w, r} per way; which ways are valid: flip-flops
  localparam int IW = (L2_SETS > 1) ? $clog2(L2_SETS) : 1, TW = 27 - IW, EW = TW + 26;
  logic            l2_hit, l2_fill, dropping;
  logic [25:0]     l2_e;
  logic [26:0]     drop_vpn, l2_vpn;
  logic            l2_ok;
  assign l2_vpn = dropping ? drop_vpn : r_vpn;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) dropping <= 1'b0;
    else        dropping <= flush && flush_pg;
  end
  always_ff @(posedge clk) drop_vpn <= flush_vpn;
  assign l2_fill = done && fault == 2'd0 && filled && fill_level == 2'd0 && !stale && !flush;
  if (L2_SETS != 0) begin : g_l2
    logic [3:0]      hit;
    logic [4*26-1:0] ent;
    logic [1:0]      next;
    logic [3:0]      put;                          // the entry that has the page already, if it wasn't enough
    assign put = !l2_fill ? 4'd0 : (hit != 4'd0) ? hit : 4'd1 << next;
    for (genvar w = 0; w < 4; w++) begin : g_way
      logic [EW-1:0]      mem [L2_SETS];
      logic [L2_SETS-1:0] v;
      logic [EW-1:0]      e;
      initial for (int i = 0; i < L2_SETS; i++) mem[i] = '0;
      assign e      = mem[l2_vpn[IW-1:0]];
      assign hit[w] = v[l2_vpn[IW-1:0]] && e[EW-1:26] == l2_vpn[26:IW];
      assign ent[26*w +: 26] = hit[w] ? e[25:0] : 26'b0;
      always_ff @(posedge clk)
        if (put[w])
          mem[fill_vpn[IW-1:0]] <= {fill_vpn[26:IW], fill_ppn, fill_nc, fill_d, fill_u, fill_x, fill_w, fill_r};
      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                  v <= '0;
        else if (flush && !flush_pg) v <= '0;
        else begin
          if (put[w])                   v[fill_vpn[IW-1:0]]     <= 1'b1;
          if (dropping && hit[w])       v[l2_vpn[IW-1:0]] <= 1'b0;
        end
      end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n)       next <= 2'd0;
      else if (l2_fill) next <= next + 2'd1;
    end
    assign l2_hit = hit != 4'd0 && !dropping;
    assign l2_e   = ent[0 +: 26] | ent[26 +: 26] | ent[52 +: 26] | ent[78 +: 26];
  end else begin : g_no_l2
    assign l2_hit = 1'b0;
    assign l2_e   = '0;
  end
  rv64_pte_perm u_l2_perm (.acc (r_acc), .priv (r_priv), .sum (r_sum), .mxr (r_mxr), .r (l2_e[0]), .w (l2_e[1]),
                           .x (l2_e[2]), .u (l2_e[3]), .a (1'b1), .d (l2_e[4]), .ok (l2_ok));

  // -------------------------------------------- pointers to tables (S_LOOK)
  // [0..7] by VPN[26:9] to tables of 4 KiB pages, [8..11] by VPN[26:18] to tables of 2 MiB pages
  logic [11:0]       p_valid;
  /* verilator lint_off UNUSEDSIGNAL */            // (half of the last four)
  logic [12*18-1:0]  p_tag;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [12*20-1:0]  p_base;
  logic [2:0]        p_next0;
  logic [1:0]        p_next1;
  logic [11:0]       p_hit, p_put;
  logic [12*20-1:0]  p_out;
  logic [19:0]       p_b0, p_b1;
  logic              p_fill;
  for (genvar g = 0; g < 12; g++) begin : g_ptr
    if (g < 8) begin : g_4k
      assign p_hit[g] = p_valid[g] && p_tag[18*g +: 18] == r_vpn[26:9];
      assign p_put[g] = p_fill && level == 2'd1 && p_next0 == 3'(g);
    end else begin : g_2m
      assign p_hit[g] = p_valid[g] && p_tag[18*g+9 +: 9] == r_vpn[26:18];
      assign p_put[g] = p_fill && level == 2'd2 && p_next1 == 2'(g - 8);
    end
    assign p_out[20*g +: 20] = p_hit[g] ? p_base[20*g +: 20] : 20'b0;
    always_ff @(posedge clk) if (p_put[g]) begin
      p_tag[18*g +: 18]  <= r_vpn[26:9];
      p_base[20*g +: 20] <= p_ppn[19:0];
    end
  end
  always_comb begin
    p_b0 = '0;  p_b1 = '0;
    for (int i = 0; i < 8; i++)  p_b0 = p_b0 | p_out[20*i +: 20];
    for (int i = 8; i < 12; i++) p_b1 = p_b1 | p_out[20*i +: 20];
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      p_valid <= '0;  p_next0 <= '0;  p_next1 <= '0;
    end else if (flush) begin
      p_valid <= '0;
    end else begin
      p_valid <= p_valid | p_put;
      if (p_put[7:0]  != '0) p_next0 <= p_next0 + 3'd1;
      if (p_put[11:8] != '0) p_next1 <= p_next1 + 2'd1;
    end
  end

  logic [8:0] idx;
  always_comb begin
    case (level)
      2'd2:    idx = r_vpn[26:18];
      2'd1:    idx = r_vpn[17:9];
      default: idx = r_vpn[8:0];
    endcase
  end

  assign mem_req  = (state == S_REQ);
  assign mem_addr = {base, idx, 3'b000};

  // ---- PTE evaluation (WAIT, data arriving) -------------------------------
  assign p_fill = (state == S_WAIT) && mem_rvalid && pointer && !bad && !ptr_fault && !next_af && !stale;
  logic        p_v, p_r, p_w, p_x, p_u, p_a, p_d;
  assign {p_d, p_a} = {mem_rdata[7], mem_rdata[6]};
  assign p_u   = mem_rdata[4];
  assign {p_x, p_w, p_r, p_v} = mem_rdata[3:0];
  assign p_ppn = mem_rdata[53:10];

  logic leaf_pf, leaf_misaligned, leaf_af;
  logic [1:0] p_mt;
  assign p_mt      = mem_rdata[62:61];
  assign bad       = mem_rdata[63] || (mem_rdata[60:54] != 7'b0) || !p_v || (!p_r && p_w) ||
                     (p_mt == 2'd3) || (p_mt != 2'd0 && (!pbmte || pointer));
  assign pointer   = !p_r && !p_x;
  assign ptr_fault = (level == 2'd0) || p_d || p_a || p_u;
  // next table outside cacheable RAM (0x8000_0000..0xEFFF_FFFF)
  assign next_af   = (p_ppn[43:20] != 24'b0) || !p_ppn[19] || (p_ppn[19:16] == 4'hF);
  logic leaf_ok;
  rv64_pte_perm u_perm (.acc (r_acc), .priv (r_priv), .sum (r_sum), .mxr (r_mxr),
                        .r (p_r), .w (p_w), .x (p_x), .u (p_u), .a (p_a), .d (p_d),
                        .ok (leaf_ok));
  assign leaf_pf   = !leaf_ok;
  assign leaf_misaligned = (level == 2'd2 && p_ppn[17:0] != 18'b0) ||
                           (level == 2'd1 && p_ppn[8:0]  != 9'b0);
  assign leaf_af   = (p_ppn[43:20] != 24'b0);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= S_IDLE;
      level <= 2'd2;
      base  <= 20'b0;
      r_vpn <= 27'b0;
      r_acc <= ACC_X;  r_priv <= PRV_M;  r_sum <= 1'b0;  r_mxr <= 1'b0;
      done  <= 1'b0;
      fault <= 2'd0;
      r_look <= 1'b0;  stale <= 1'b0;  filled <= 1'b0;
      fill_vpn <= 27'b0;  fill_level <= 2'd0;  fill_ppn <= 20'b0;
      {fill_r, fill_w, fill_x, fill_u, fill_d} <= 5'b0;
      fill_nc <= 1'b0;
    end else begin
      done <= 1'b0;
      if (flush) stale <= 1'b1;
      case (state)
        S_IDLE: if (start) begin
          r_vpn  <= vpn;
          r_acc  <= acc;
          r_priv <= priv;
          r_sum  <= sum;
          r_mxr  <= mxr;
          r_look <= look;
          stale  <= flush;
          filled <= 1'b0;
          level  <= 2'd2;
          base   <= satp_ppn[19:0];
          if (satp_ppn[43:20] != 24'b0 || !satp_ppn[19] || satp_ppn[19:16] == 4'hF) begin
            done  <= !look;
            fault <= 2'd1;
          end else begin
            state <= S_LOOK;
          end
        end
        S_LOOK: begin
          fill_vpn   <= r_vpn;
          fill_level <= 2'd0;
          {fill_ppn, fill_nc, fill_d, fill_u, fill_x, fill_w, fill_r} <= l2_e;
          if (p_hit[7:0] != '0)       begin level <= 2'd0; base <= p_b0; end
          else if (p_hit[11:8] != '0) begin level <= 2'd1; base <= p_b1; end
          fault <= 2'd0;
          if (l2_hit && l2_ok) begin     // (never beside or right after a flush: `dropping`)
            state <= S_IDLE;
            done  <= 1'b1;
          end else begin
            state <= r_look ? S_IDLE : S_REQ;
          end
        end
        S_REQ: if (mem_ack) state <= S_WAIT;
        S_WAIT: if (mem_rvalid) begin
          if (bad || (pointer && ptr_fault)) begin
            state <= S_IDLE;  done <= 1'b1;  fault <= 2'd2;
          end else if (pointer) begin
            if (next_af) begin
              state <= S_IDLE;  done <= 1'b1;  fault <= 2'd1;
            end else begin
              base  <= p_ppn[19:0];
              level <= level - 2'd1;
              state <= S_REQ;
            end
          end else begin
            state <= S_IDLE;
            done  <= 1'b1;
            if (leaf_pf || leaf_misaligned) fault <= 2'd2;
            else if (leaf_af)               fault <= 2'd1;
            else                            fault <= 2'd0;
            filled     <= 1'b1;
            fill_vpn   <= r_vpn;
            fill_level <= level;
            fill_ppn   <= p_ppn[19:0];
            {fill_r, fill_w, fill_x, fill_u, fill_d} <= {p_r, p_w, p_x, p_u, p_d};
            fill_nc    <= (p_mt != 2'd0);
          end
        end
        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
