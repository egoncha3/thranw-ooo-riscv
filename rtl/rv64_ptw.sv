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
// Result (one-cycle pulse on done): fault = 0 ok (fill_* valid), 1 access
// fault, 2 page fault.

module rv64_ptw
  import rv64_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,

  input  logic        start,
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

  localparam logic [1:0] S_IDLE = 2'd0, S_REQ = 2'd1, S_WAIT = 2'd2;

  (* fsm_encoding = "none" *) logic [1:0] state;
  logic [1:0]  level;
  logic [19:0] base;                 // PPN of the current table
  logic [26:0] r_vpn;
  logic [1:0]  r_acc, r_priv;
  logic        r_sum, r_mxr;

  assign busy = (state != S_IDLE);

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
  logic        p_v, p_r, p_w, p_x, p_u, p_a, p_d;
  logic [43:0] p_ppn;
  assign {p_d, p_a} = {mem_rdata[7], mem_rdata[6]};
  assign p_u   = mem_rdata[4];
  assign {p_x, p_w, p_r, p_v} = mem_rdata[3:0];
  assign p_ppn = mem_rdata[53:10];

  logic bad, pointer, ptr_fault, next_af, leaf_pf, leaf_misaligned, leaf_af;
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
      fill_vpn <= 27'b0;  fill_level <= 2'd0;  fill_ppn <= 20'b0;
      {fill_r, fill_w, fill_x, fill_u, fill_d} <= 5'b0;
      fill_nc <= 1'b0;
    end else begin
      done <= 1'b0;
      case (state)
        S_IDLE: if (start) begin
          r_vpn  <= vpn;
          r_acc  <= acc;
          r_priv <= priv;
          r_sum  <= sum;
          r_mxr  <= mxr;
          level  <= 2'd2;
          base   <= satp_ppn[19:0];
          if (satp_ppn[43:20] != 24'b0 || !satp_ppn[19] || satp_ppn[19:16] == 4'hF) begin
            done  <= 1'b1;
            fault <= 2'd1;
          end else begin
            state <= S_REQ;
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
