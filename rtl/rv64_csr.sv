// rv64_csr.sv - CSR file and privilege state (M, S, U modes)
//
// Accessed from EX, which is the commit point of the pipeline: an
// instruction in EX either traps there or is guaranteed to complete, so CSR
// writes, MRET, SRET and interrupts happen when the instruction leaves EX. The
// in-order core enters an exception's trap one cycle later, from saved registers.
//
// Implemented CSRs (others are illegal):
//   Machine:    misa, mvendorid, marchid, mimpid, mhartid, mconfigptr (RO)
//               mstatus, medeleg, mideleg, mie, mip, mtvec (direct mode
//               only), mepc, mcause, mtval, mscratch, mcounteren, menvcfg
//               (reads zero), mcountinhibit (CY, IR, HPM3..5)
//               mcycle, minstret, mhpmcounter3..31, mhpmevent3..31
//               pmpcfg0,2,..14, pmpaddr0..63   (read-only zero: no PMP)
//   Supervisor: sstatus, sie, sip, stvec (direct), sepc, scause, stval,
//               sscratch, scounteren, senvcfg, satp (Bare or
//               Sv39; ASIDLEN = 0)
//   User:       cycle, time, instret, hpmcounter3..31 (gated by
//               mcounteren / scounteren below M; time reads the CLINT)
//
// mstatus: SIE, MIE, SPIE, MPIE, SPP, MPP (WARL: 2 becomes U), MPRV, SUM,
// MXR, TVM, TW, TSR writable; UXL = SXL = 2; VS/XS/UBE zero. FS and SD: with
// FPU = 1, else zero. FS becomes Dirty when an f register is written or a flag is
// raised, and by any write to fflags / frm / fcsr. While it is Off these don't exist.
// mip: MSIP / MTIP / MEIP come from the pins; SSIP, STIP and SEIP are
// written by software (M; SSIP also through sip when delegated). SEIP reads as
// that bit OR its pin; CSRRS / CSRRC on mip see only the bit (`rdata_rmw`), or
// firmware that clears STIP would latch a device's interrupt.
// mideleg: SSI, STI, SEI delegable. medeleg: causes 0-9, 12, 13, 15.
//
// Interrupts: M-level (not delegated) ones are taken when the hart is below
// M or MIE = 1; delegated ones when it is below S or in S with SIE = 1.
// Priority MEI > MSI > MTI > SEI > SSI > STI.

module rv64_csr
  import rv64_pkg::*;
#(
  parameter logic [63:0] MTVEC_RESET = 64'h8000_0000,
  parameter logic        FPU         = 1'b0,
  parameter int          HARTID      = 0         // mhartid
)(
  input  logic        clk,
  input  logic        rst_n,

  // CSR instruction port (from EX)
  input  logic [11:0] addr,
  input  logic        wr_check,    // the instruction would write (legality check)
  output logic [63:0] rdata,
  output logic [63:0] rdata_rmw,   // what CSRRS / CSRRC set or clear bits in
  output logic        access_ok,   // exists and is accessible at this privilege
  input  logic        we,          // commit a write (already legality-checked)
  input  logic [63:0] wdata,

  // Trap entry (from EX)
  input  logic        trap,
  input  logic [63:0] trap_pc,
  input  logic [63:0] trap_cause,
  input  logic [63:0] trap_tval,
  output logic [63:0] trap_vec,    // mtvec or stvec, per delegation of trap_cause

  // MRET / SRET (from EX)
  input  logic        mret,
  input  logic        sret,
  output logic [63:0] mepc_o,
  output logic [63:0] sepc_o,

  // Instructions committed this cycle (0..3)
  input  logic [1:0]  instret_inc,
  // Events for mhpmcounter3..5. They are known late and count a cycle afterwards
  input  logic        mispredict_inc,
  input  logic        icache_miss_inc,
  input  logic        dcache_miss_inc,

  // Interrupt sources and status
  input  logic        irq_software,
  input  logic        irq_timer,
  input  logic        irq_external,
  input  logic        irq_external_s,

  // Floating point (FPU = 1)
  input  logic [4:0]  fp_flags,    // raised this cycle: NV DZ OF UF NX
  input  logic        fp_dirty,    // an f register is going to change
  output logic [2:0]  frm_o,
  output logic        fs_off,      // mstatus.FS = Off: FP instructions are illegal
  input  logic [63:0] mtime,
  output logic        irq_pending,
  output logic [63:0] irq_cause,
  output logic [31:0] minstret_lo,

  // Privilege / translation state
  output logic [1:0]  priv_o,
  output logic [1:0]  mpp_o,
  output logic        mprv_o,
  output logic        sum_o,
  output logic        mxr_o,
  output logic        tvm_o,
  output logic        tw_o,
  output logic        tsr_o,
  output logic        sv39_o,      // satp.MODE = Sv39
  output logic        pbmte_o,     // menvcfg.PBMTE: page-based memory types
  // CBO instructions at the present privilege: allowed (INVAL; CLEAN and FLUSH),
  // and INVAL writes back too
  output logic        cbo_inval_ok,
  output logic        cbo_cf_ok,
  output logic        cbo_inval_flush,
  output logic [43:0] satp_ppn_o
);

  // MXL=2; I M A B C S U, and F D
  localparam logic [63:0] MISA = 64'h8000_0000_0014_1107 | (FPU ? 64'h28 : 64'h0);
  localparam logic [11:0] MIE_W     = 12'hAAA;
  localparam logic [11:0] MIDELEG_W = 12'h222;
  localparam logic [15:0] MEDELEG_W = 16'hB3FF;

  logic [1:0]  priv;
  logic        st_sie, st_mie, st_spie, st_mpie, st_spp, st_mprv, st_sum, st_mxr;
  logic        st_tvm, st_tw, st_tsr;
  logic [1:0]  st_mpp;
  logic [63:0] mtvec, mepc, mcause, mtval, mscratch;
  logic [63:0] stvec, sepc, scause, stval, sscratch;
  logic [11:0] mie_bits, mideleg;
  logic [15:0] medeleg;
  logic        ssip, stip, seip;
  logic [1:0]  st_fs;                            // Off, Initial, Clean, Dirty
  logic [2:0]  frm;
  logic [4:0]  fflags;
  logic [31:0] mcounteren, scounteren;
  logic        satp_sv39;
  // menvcfg, senvcfg: FIOM (no effect: FENCE treats device and memory accesses
  // alike), CBIE, CBCFE; menvcfg.PBMTE
  logic        me_fiom, se_fiom, me_cbcfe, se_cbcfe, me_pbmte;
  logic [1:0]  me_cbie, se_cbie;
  logic [43:0] satp_ppn;
  logic [63:0] mcycle, minstret, mhpm3, mhpm4, mhpm5;
  logic        ev_h3, ev_h4, ev_h5;
  logic        inhibit_cy, inhibit_ir, inhibit_h3, inhibit_h4, inhibit_h5;

  assign mepc_o      = mepc;
  assign sepc_o      = sepc;
  assign minstret_lo = minstret[31:0];

  // How many instructions commit is known late: the sums are ready by then.
  // (keep: else Yosys turns this back into one adder behind the choice)
  (* keep *) logic [63:0] minstret_p1, minstret_p2, minstret_p3, wdata_p1;
  assign minstret_p1 = minstret + 64'd1;
  assign minstret_p2 = minstret + 64'd2;
  assign minstret_p3 = minstret + 64'd3;         // (three only on the out-of-order core)
  assign wdata_p1    = wdata + 64'd1;
  assign priv_o      = priv;
  assign mpp_o       = st_mpp;
  assign mprv_o      = st_mprv;
  assign sum_o       = st_sum;
  assign mxr_o       = st_mxr;
  assign tvm_o       = st_tvm;
  assign tw_o        = st_tw;
  assign tsr_o       = st_tsr;
  assign sv39_o      = satp_sv39;
  assign satp_ppn_o  = satp_ppn;
  assign pbmte_o     = me_pbmte;
  logic below_m, is_u;
  assign below_m         = (priv != PRV_M);
  assign is_u            = (priv == PRV_U);
  assign cbo_cf_ok       = !below_m || (me_cbcfe && (!is_u || se_cbcfe));
  assign cbo_inval_ok    = !below_m || (me_cbie != 2'b00 && (!is_u || se_cbie != 2'b00));
  assign cbo_inval_flush = below_m && (me_cbie == 2'b01 || (is_u && se_cbie == 2'b01));

  // ------------------------------------------------------------ interrupts
  logic [11:0] mip_r, pending, m_int, s_int;
  logic        m_en, s_en;
  assign mip_r   = {irq_external, 1'b0, seip || irq_external_s, 1'b0, irq_timer, 1'b0, stip, 1'b0,
                    irq_software, 1'b0, ssip, 1'b0};
  assign pending = mip_r & mie_bits;
  assign m_en    = (priv != PRV_M) || st_mie;
  assign s_en    = (priv == PRV_U) || (priv == PRV_S && st_sie);
  assign m_int   = pending & ~mideleg & {12{m_en}};
  assign s_int   = pending &  mideleg & {12{s_en}};
  // Those for M first, supervisor interrupts that aren't delegated among them
  logic [11:0] irqs;
  assign irqs        = (m_int != 12'b0) ? m_int : s_int;
  assign irq_pending = (irqs != 12'b0);

  always_comb begin
    if      (irqs[11]) irq_cause = {1'b1, 63'd11};    // machine external
    else if (irqs[3])  irq_cause = {1'b1, 63'd3};     // machine software
    else if (irqs[7])  irq_cause = {1'b1, 63'd7};     // machine timer
    else if (irqs[9])  irq_cause = {1'b1, 63'd9};     // supervisor external
    else if (irqs[1])  irq_cause = {1'b1, 63'd1};     // supervisor software
    else               irq_cause = {1'b1, 63'd5};     // supervisor timer
  end

  // ------------------------------------------------------ trap delegation
  logic deleg;
  always_comb begin
    if (priv == PRV_M)        deleg = 1'b0;
    else if (trap_cause[63])  deleg = mideleg[trap_cause[3:0]];
    else                      deleg = medeleg[trap_cause[3:0]];
  end
  assign trap_vec = deleg ? stvec : mtvec;

  // ------------------------------------------------------------------ read
  logic [63:0] mstatus_r, sstatus_r, satp_r;
  assign frm_o     = frm;
  assign fs_off    = (st_fs == 2'd0);
  assign mstatus_r = {st_fs == 2'd3, 27'b0, 2'b10, 2'b10, 9'b0, st_tsr, st_tw, st_tvm, st_mxr, st_sum,
                      st_mprv, 2'b0, st_fs, st_mpp, 2'b0, st_spp, st_mpie, 1'b0, st_spie, 1'b0,
                      st_mie, 1'b0, st_sie, 1'b0};
  assign sstatus_r = {st_fs == 2'd3, 27'b0, 2'b00, 2'b10, 12'b0, st_mxr, st_sum, 3'b0, st_fs, 4'b0, st_spp,
                      2'b0, st_spie, 3'b0, st_sie, 1'b0};
  assign satp_r    = {satp_sv39 ? 4'h8 : 4'h0, 16'b0, satp_ppn};

  logic hpm_lo, hpm_event, hpm_user_lo, pmp, exists;
  assign hpm_lo      = (addr >= 12'hB03 && addr <= 12'hB1F);
  assign hpm_event   = (addr >= 12'h323 && addr <= 12'h33F);
  assign hpm_user_lo = (addr >= 12'hC03 && addr <= 12'hC1F);
  // RV64: only the even pmpcfg registers exist
  assign pmp         = (addr >= 12'h3B0 && addr <= 12'h3EF) ||
                       (addr >= 12'h3A0 && addr <= 12'h3AF && !addr[0]);

  assign rdata_rmw = {rdata[63:10], rdata[9] && !(addr == 12'h344 && !seip), rdata[8:0]};

  always_comb begin
    exists = 1'b1;
    rdata  = 64'b0;
    case (addr)
      12'h001, 12'h002, 12'h003: begin                // fflags, frm, fcsr
        exists = !fs_off;
        rdata  = {56'b0, addr[1] ? frm : 3'b0, addr[0] ? fflags : 5'b0};
        if (!addr[0]) rdata = {61'b0, frm};
      end
      12'h301: rdata = MISA;
      12'hF11, 12'hF12, 12'hF13, 12'hF15: rdata = 64'b0;
      12'hF14: rdata = 64'(HARTID);
      12'h300: rdata = mstatus_r;
      12'h302: rdata = {48'b0, medeleg};
      12'h303: rdata = {52'b0, mideleg};
      12'h304: rdata = {52'b0, mie_bits};
      12'h344: rdata = {52'b0, mip_r};
      12'h305: rdata = mtvec;
      12'h341: rdata = mepc;
      12'h342: rdata = mcause;
      12'h343: rdata = mtval;
      12'h340: rdata = mscratch;
      12'h306: rdata = {32'b0, mcounteren};
      12'h30A: rdata = {1'b0, me_pbmte, 55'b0, me_cbcfe, me_cbie, 3'b0, me_fiom};
      12'h10A: rdata = {57'b0, se_cbcfe, se_cbie, 3'b0, se_fiom};
      12'h100: rdata = sstatus_r;
      12'h104: rdata = {52'b0, mie_bits & mideleg};
      12'h144: rdata = {52'b0, mip_r & mideleg};
      12'h105: rdata = stvec;
      12'h141: rdata = sepc;
      12'h142: rdata = scause;
      12'h143: rdata = stval;
      12'h140: rdata = sscratch;
      12'h106: rdata = {32'b0, scounteren};
      12'h180: rdata = satp_r;
      12'h320: rdata = {58'b0, inhibit_h5, inhibit_h4, inhibit_h3, inhibit_ir, 1'b0, inhibit_cy};
      12'hB03, 12'hC03: rdata = mhpm3;
      12'hB04, 12'hC04: rdata = mhpm4;
      12'hB05, 12'hC05: rdata = mhpm5;
      12'hB00, 12'hC00: rdata = mcycle;
      12'hC01: rdata = mtime;
      12'hB02, 12'hC02: rdata = minstret;
      default: begin
        rdata  = 64'b0;
        exists = hpm_lo || hpm_event || hpm_user_lo || pmp;
      end
    endcase
  end

  // Access checks: privilege level in addr[9:8], read-only in addr[11:10],
  // satp under TVM, user counters under mcounteren / scounteren
  logic counter_ok;
  always_comb begin
    counter_ok = 1'b1;
    if (addr[11:5] == 7'b1100_000 && priv != PRV_M)       // 0xC00..0xC1F
      counter_ok = mcounteren[addr[4:0]] && (priv == PRV_S || scounteren[addr[4:0]]);
  end
  assign access_ok = exists && (priv >= addr[9:8]) && !(wr_check && addr[11:10] == 2'b11) &&
                     !(addr == 12'h180 && priv == PRV_S && st_tvm) && counter_ok;

  // ----------------------------------------------------------------- write
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      priv       <= PRV_M;
      st_sie     <= 1'b0;  st_mie  <= 1'b0;  st_spie <= 1'b0;  st_mpie <= 1'b0;
      st_spp     <= 1'b0;  st_mpp  <= PRV_U; st_mprv <= 1'b0;  st_sum  <= 1'b0;
      st_mxr     <= 1'b0;  st_tvm  <= 1'b0;  st_tw   <= 1'b0;  st_tsr  <= 1'b0;
      mtvec      <= MTVEC_RESET;
      mepc       <= 64'b0;
      mcause     <= 64'b0;
      mtval      <= 64'b0;
      mscratch   <= 64'b0;
      stvec      <= 64'b0;
      sepc       <= 64'b0;
      scause     <= 64'b0;
      stval      <= 64'b0;
      sscratch   <= 64'b0;
      mie_bits   <= 12'b0;
      mideleg    <= 12'b0;
      medeleg    <= 16'b0;
      ssip       <= 1'b0;  stip <= 1'b0;  seip <= 1'b0;
      st_fs      <= 2'd0;  frm  <= 3'd0;  fflags <= 5'd0;
      mcounteren <= 32'b0;
      scounteren <= 32'b0;
      satp_sv39  <= 1'b0;
      {me_fiom, me_cbie, me_cbcfe, me_pbmte} <= '0;
      {se_fiom, se_cbie, se_cbcfe} <= '0;
      satp_ppn   <= 44'b0;
      mcycle     <= 64'b0;
      minstret   <= 64'b0;
      mhpm3      <= 64'b0;
      mhpm4      <= 64'b0;
      mhpm5      <= 64'b0;
      {ev_h5, ev_h4, ev_h3} <= 3'b0;
      inhibit_cy <= 1'b0;
      inhibit_ir <= 1'b0;
      inhibit_h3 <= 1'b0;
      inhibit_h4 <= 1'b0;
      inhibit_h5 <= 1'b0;
    end else begin
      // Free-running counters; an explicit CSR write below takes priority
      if (!inhibit_cy) mcycle   <= mcycle + 64'd1;
      if (!inhibit_ir)
        case (instret_inc)
          2'd3:    minstret <= minstret_p3;
          2'd2:    minstret <= minstret_p2;
          2'd1:    minstret <= minstret_p1;
          default: minstret <= minstret;
        endcase
      {ev_h5, ev_h4, ev_h3} <= {dcache_miss_inc, icache_miss_inc, mispredict_inc};
      if (!inhibit_h3 && ev_h3) mhpm3 <= mhpm3 + 64'd1;
      if (!inhibit_h4 && ev_h4) mhpm4 <= mhpm4 + 64'd1;
      if (!inhibit_h5 && ev_h5) mhpm5 <= mhpm5 + 64'd1;

      if (FPU) begin
        fflags <= fflags | fp_flags;               // (CSR instructions wait until none can come)
        if (fp_dirty || fp_flags != 5'd0) st_fs <= 2'd3;
      end

      if (trap) begin
        if (deleg) begin
          sepc    <= trap_pc;                     // always 2-byte aligned
          scause  <= trap_cause;
          stval   <= trap_tval;
          st_spp  <= priv[0];
          st_spie <= st_sie;
          st_sie  <= 1'b0;
          priv    <= PRV_S;
        end else begin
          mepc    <= trap_pc;
          mcause  <= trap_cause;
          mtval   <= trap_tval;
          st_mpp  <= priv;
          st_mpie <= st_mie;
          st_mie  <= 1'b0;
          priv    <= PRV_M;
        end
      end else if (mret) begin
        priv    <= st_mpp;
        st_mie  <= st_mpie;
        st_mpie <= 1'b1;
        st_mpp  <= PRV_U;
        if (st_mpp != PRV_M) st_mprv <= 1'b0;
      end else if (sret) begin
        priv    <= {1'b0, st_spp};
        st_sie  <= st_spie;
        st_spie <= 1'b1;
        st_spp  <= 1'b0;
        st_mprv <= 1'b0;
      end else if (we) begin
        case (addr)
          12'h300: begin
            st_sie  <= wdata[1];
            st_mie  <= wdata[3];
            st_spie <= wdata[5];
            st_mpie <= wdata[7];
            st_spp  <= wdata[8];
            st_mpp  <= (wdata[12:11] == 2'b10) ? PRV_U : wdata[12:11];
            st_mprv <= wdata[17];
            st_sum  <= wdata[18];
            st_mxr  <= wdata[19];
            st_tvm  <= wdata[20];
            st_tw   <= wdata[21];
            st_tsr  <= wdata[22];
            if (FPU) st_fs <= wdata[14:13];
          end
          12'h100: begin
            st_sie  <= wdata[1];
            st_spie <= wdata[5];
            st_spp  <= wdata[8];
            st_sum  <= wdata[18];
            st_mxr  <= wdata[19];
            if (FPU) st_fs <= wdata[14:13];
          end
          12'h001, 12'h002, 12'h003: if (FPU) begin
            st_fs <= 2'd3;
            if (addr[0]) fflags <= wdata[4:0];
            if (addr[1]) frm    <= addr[0] ? wdata[7:5] : wdata[2:0];
          end
          12'h302: medeleg  <= wdata[15:0] & MEDELEG_W;
          12'h303: mideleg  <= wdata[11:0] & MIDELEG_W;
          12'h304: mie_bits <= wdata[11:0] & MIE_W;
          12'h104: mie_bits <= (mie_bits & ~mideleg) | (wdata[11:0] & mideleg);
          12'h344: begin
            ssip <= wdata[1];
            stip <= wdata[5];
            seip <= wdata[9];
          end
          12'h144: if (mideleg[1]) ssip <= wdata[1];
          12'h305: mtvec    <= {wdata[63:2], 2'b00};  // MODE forced to direct
          12'h341: mepc     <= {wdata[63:1], 1'b0};   // IALIGN = 16 (C)
          12'h342: mcause   <= wdata;
          12'h343: mtval    <= wdata;
          12'h340: mscratch <= wdata;
          12'h105: stvec    <= {wdata[63:2], 2'b00};
          12'h141: sepc     <= {wdata[63:1], 1'b0};
          12'h142: scause   <= wdata;
          12'h143: stval    <= wdata;
          12'h140: sscratch <= wdata;
          12'h306: mcounteren <= wdata[31:0];
          12'h106: scounteren <= wdata[31:0];
          12'h30A: begin                             // (CBIE = 2 is reserved)
            me_fiom  <= wdata[0];
            me_cbie  <= {wdata[5] && wdata[4], wdata[4]};
            me_cbcfe <= wdata[6];
            me_pbmte <= wdata[62];
          end
          12'h10A: begin
            se_fiom  <= wdata[0];
            se_cbie  <= {wdata[5] && wdata[4], wdata[4]};
            se_cbcfe <= wdata[6];
          end
          12'h180: begin                             // other modes: write ignored
            if (wdata[63:60] == 4'h0 || wdata[63:60] == 4'h8) begin
              satp_sv39 <= wdata[63];
              satp_ppn  <= wdata[43:0];
            end
          end
          12'h320: begin
            inhibit_cy <= wdata[0];
            inhibit_ir <= wdata[2];
            // The writer (lane 0) counts under the old setting, a younger
            // lane-1 instruction in the same cycle under the new one.
            case ({!inhibit_ir, !wdata[2] && instret_inc[1]})
              2'b11:   minstret <= minstret_p2;
              2'b00:   minstret <= minstret;
              default: minstret <= minstret_p1;
            endcase
            inhibit_h3 <= wdata[3];
            inhibit_h4 <= wdata[4];
            inhibit_h5 <= wdata[5];
          end
          // A write replaces this cycle's increment
          12'hB00: mcycle   <= wdata;
          // The writing instruction (lane 0) doesn't count itself, but a
          // younger lane-1 instruction committing in the same cycle does.
          12'hB02: minstret <= (!inhibit_ir && instret_inc[1]) ? wdata_p1 : wdata;
          12'hB03: mhpm3    <= wdata;
          12'hB04: mhpm4    <= wdata;
          12'hB05: mhpm5    <= wdata;
          default: ;                                   // WARL / read-only-zero
        endcase
      end
    end
  end

endmodule
