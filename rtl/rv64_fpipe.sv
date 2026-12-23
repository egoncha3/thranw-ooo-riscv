// rv64_fpipe.sv - floating point for the in-order core: registers, scoreboard, units
//
// An FP instruction commits in EX like any other and starts here in that cycle. Its
// result comes later (5 cycles for everything but divide and square root), and
// nothing waits for it but an instruction that needs it: `pend` marks f registers
// whose value is still on its way, and ID holds an instruction that reads or
// writes one. A register written this cycle can be read this cycle, so an
// instruction that depends on the one before enters EX 6 cycles after it.
//
// Two write ports: one for the units (the pipe never waits, a finished divide
// takes a cycle that the pipe leaves free) and one for loads.
//
// Results for an x register (compares, FMV.X, FCVT to integer) go into a small
// queue, from which the core writes them like the data of a load that missed. It
// can't overflow: such an instruction leaves a write port free when it passes M2,
// so only results that arrive later pile up (3), those held behind M1 and M2 (2),
// and one for each missed load that takes a port (4). The units don't stop when the
// memory pipe does, so a result may be there before its instruction has passed M2:
// it waits (`fi_behind`), or an older instruction could overwrite it.

module rv64_fpipe
  import rv64_fpu_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,

  // ID: the next instruction for lane 0
  input  logic [4:0]  id_rs1, id_rs2, id_rs3, id_rd,
  input  logic [2:0]  id_use,          // reads f[rs3], f[rs2], f[rs1]
  input  logic        id_we,           // writes f[rd]
  input  logic        id_div,          // divide or square root
  output logic [63:0] id_a, id_b, id_c,
  output logic        id_wait,

  // EX: the FP instruction in it, and whether it commits
  input  logic        ex_valid,
  input  logic        ex_we, ex_div, ex_fi,
  input  logic [4:0]  ex_rd,
  input  logic        start,           // an arithmetic instruction commits
  input  logic        start_load,      // an FP load commits
  input  logic [4:0]  op,              // fpu_op_t
  input  logic        sqrt,
  input  logic        fmt,             // 0 S, 1 D
  input  logic [2:0]  rm,              // resolved
  input  logic [63:0] a, b, c,

  // Load data
  input  logic        ld_we,
  input  logic [4:0]  ld_rd,
  input  logic [63:0] ld_data,         // singles are NaN-boxed already

  // Results for x registers
  input  logic [1:0]  fi_behind,       // instructions with such a result in M1 and M2
  output logic        fi_valid,
  output logic [4:0]  fi_rd,
  output logic [63:0] fi_data,
  input  logic        fi_take,

  output logic        busy,            // flags may still change
  output logic [4:0]  flags,           // raised this cycle

  // Trace: `start_id` names the instruction that starts, wb_* gives its result
  output logic [4:0]  start_id,
  output logic        wb_valid,
  output logic [4:0]  wb_id,
  output logic [63:0] wb_data
);

  localparam int FIQ = 16;                       // queue for x results, power of two

  // ------------------------------------------------------------ registers
  logic        u_we;                             // write port of the units
  logic [4:0]  u_rd;
  logic [63:0] u_data;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] unused_rd3;
  /* verilator lint_on UNUSEDSIGNAL */
  rv64_regfile #(.ZERO(1'b0)) u_fregs (
    .clk (clk),
    .ra0 (id_rs1), .ra1 (id_rs2), .ra2 (id_rs3), .ra3 (5'd0),
    .rd0 (id_a),   .rd1 (id_b),   .rd2 (id_c),   .rd3 (unused_rd3),
    .we0 (u_we),   .wa0 (u_rd),   .wd0 (u_data),
    .we1 (ld_we),  .wa1 (ld_rd),  .wd1 (ld_data)
  );

  // ----------------------------------------------------------- scoreboard
  logic [31:0] pend, coming;
  logic [4:0]  fi_cnt;                           // x results started and not taken
  logic        d_busy;
  always_comb begin
    coming = pend;
    if (u_we)  coming[u_rd]  = 1'b0;
    if (ld_we) coming[ld_rd] = 1'b0;
    if (ex_valid && ex_we) coming[ex_rd] = 1'b1;
  end
  assign id_wait = (id_use[0] && coming[id_rs1]) || (id_use[1] && coming[id_rs2]) ||
                   (id_use[2] && coming[id_rs3]) || (id_we && coming[id_rd]) ||
                   (id_div && (d_busy || (ex_valid && ex_div)));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) pend <= 32'b0;
    else begin
      if (u_we)                              pend[u_rd]  <= 1'b0;
      if (ld_we)                             pend[ld_rd] <= 1'b0;
      if ((start && ex_we) || start_load)    pend[ex_rd] <= 1'b1;
    end
  end

  // ---------------------------------------------------------------- units
  logic        p_valid, p_fi, d_done, d_take, go_d, go_p;
  logic [9:0]  p_tag;                            // {sequence number, x result, rd}
  logic [8:0]  d_tag;
  logic [63:0] p_result, d_result;
  logic [4:0]  p_flags, d_flags;
  logic [3:0]  seq;
  assign go_d = start &&  ex_div;
  assign go_p = start && !ex_div;

  rv64_fpu #(.TAG_W(10)) u_fpu (
    .clk (clk), .rst_n (rst_n),
    .in_valid (go_p), .in_op (op), .in_fmt (fmt), .in_rm (rm), .in_a (a), .in_b (b), .in_c (c),
    .in_tag ({seq, ex_fi, ex_rd}),
    .out_valid (p_valid), .out_tag (p_tag), .out_result (p_result), .out_flags (p_flags)
  );

  rv64_fdivsqrt #(.TAG_W(9)) u_div (
    .clk (clk), .rst_n (rst_n),
    .start (go_d), .kill (1'b0), .in_sqrt (sqrt), .in_fmt (fmt), .in_rm (rm), .in_a (a), .in_b (b),
    .in_tag ({seq, ex_rd}),
    .busy (d_busy), .done (d_done), .take (d_take), .tag (d_tag), .result (d_result), .flags (d_flags)
  );

  assign p_fi   = p_tag[5];
  assign d_take = d_done && !p_valid;
  assign u_we   = (p_valid && !p_fi) || d_take;
  assign u_rd   = p_valid ? p_tag[4:0] : d_tag[4:0];
  assign u_data = p_valid ? p_result   : d_result;
  assign flags  = p_valid ? p_flags : d_take ? d_flags : 5'b0;

  // How many are on their way
  logic [3:0] running;
  assign busy = (running != 4'd0);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      running <= 4'd0;
      seq     <= 4'd0;
    end else begin
      running <= running + {3'b0, start} - {3'b0, p_valid || d_take};
      if (start) seq <= seq + 4'd1;
    end
  end

  // ----------------------------------------------------- x register results
  logic [68:0] fiq [FIQ];
  logic [4:0]  fi_wp, fi_rp;                     // extra wrap bit
  logic [68:0] fi_head;
  logic        fi_push, fi_start;
  assign fi_start = start && ex_fi && (ex_rd != 5'd0);
  assign fi_push  = p_valid && p_fi && (p_tag[4:0] != 5'd0);
  assign fi_valid = (fi_wp != fi_rp) && (fi_cnt > {3'b000, fi_behind});
  assign fi_head  = fiq[fi_rp[3:0]];
  assign fi_rd    = fi_head[68:64];
  assign fi_data  = fi_head[63:0];
  always_ff @(posedge clk) if (fi_push) fiq[fi_wp[3:0]] <= {p_tag[4:0], p_result};
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fi_wp  <= 5'd0;
      fi_rp  <= 5'd0;
      fi_cnt <= 5'd0;
    end else begin
      if (fi_push) fi_wp <= fi_wp + 5'd1;
      if (fi_take) fi_rp <= fi_rp + 5'd1;
      fi_cnt <= fi_cnt + {4'b0, fi_start} - {4'b0, fi_take};
    end
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk or negedge rst_n)
    if (rst_n && fi_push && (fi_wp - fi_rp) == 5'(FIQ)) $fatal(1, "rv64_fpipe: x result queue overflows");
`endif

  assign start_id = {ex_div, seq};
  assign wb_valid = p_valid || d_take;
  assign wb_id    = p_valid ? {1'b0, p_tag[9:6]} : {1'b1, d_tag[8:5]};
  assign wb_data  = u_data;

endmodule
