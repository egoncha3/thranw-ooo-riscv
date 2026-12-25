// rv64_decoder.sv - instruction decoder / main control
//                    (RV64IMA + Zba/Zbb/Zbs + Zicsr + Zifencei; C is
//                    expanded to 32-bit encodings before it gets here;
//                    F and D with FPU = 1)
//
// Unknown encodings set `illegal`; the instruction then raises an
// illegal-instruction exception when it reaches EX. CSR existence and
// privilege checks need the CSR address map / current mode, so they
// happen in EX.

module rv64_decoder
  import rv64_pkg::*;
#(
  parameter logic FPU = 1'b0
)(
  input  logic [31:0] inst,

  output logic [7:0]  alu_op,    // {uw, w, op}: see rv64_alu
  output logic [1:0]  src_a,
  output logic        src_b,
  output logic [2:0]  imm_fmt,
  output logic        reg_we,
  output logic [1:0]  wb_sel,
  output logic        mem_re,
  output logic        mem_we,
  output logic        branch,
  output logic        jal,
  output logic        jalr,
  output logic        muldiv,    // M extension (funct3 selects the op)
  output logic        word,      // OP-32 M op: MULW, DIVW, ...
  output logic        csr,       // CSRRW/S/C[I]
  output logic        ecall,
  output logic        ebreak,
  output logic        mret,
  output logic        sret,
  output logic        wfi,
  output logic        sfence,    // SFENCE.VMA
  output logic        fencei,    // FENCE.I: flush and refetch
  output logic        amo,       // LR / SC / AMO*.W/.D (mem_re = 1; mem_we unless LR); CBO too
  output logic        cbo,       // CBO.INVAL / CLEAN / FLUSH (inst[21:20]): amo and mem_we
  output logic        fence,     // FENCE that later loads must wait for
  output logic        uses_rs1,
  output logic        uses_rs2,
  // Floating point (FPU = 1). FLW and FLD are loads (mem_re), FSW and FSD stores
  output logic        fp_arith,  // for the FP units; reg_we if the result is for an x register
  output logic [4:0]  fp_op,     // fpu_op_t (divide and square root: fp_div)
  output logic        fp_div,
  output logic        fp_sqrt,
  output logic        fp_dbl,    // format: 0 S, 1 D
  output logic        fp_we,     // writes f[rd]
  output logic [2:0]  fp_use,    // reads f[rs3], f[rs2], f[rs1]
  output logic        fp_rm,     // funct3 is a rounding mode
  output logic        pipe1_ok,  // may issue in the second (ALU-only) pipe
  output logic        illegal
);

  logic [6:0] opcode;
  logic [2:0] funct3;
  logic [6:0] funct7;
  logic [5:0] funct6;                          // RV64 shift-immediate funct
  logic [4:0] rs2f;                            // rs2 field (selects unary Zbb ops)
  logic [4:0] f5;                              // AMO funct5
  logic [5:0] op6;                             // ALU op (w / uw bits added below)
  logic       w, uw;

  assign opcode = inst[6:0];
  assign funct3 = inst[14:12];
  assign funct7 = inst[31:25];
  assign funct6 = inst[31:26];
  assign rs2f   = inst[24:20];
  assign f5     = inst[31:27];
  assign alu_op = {uw, w, op6};

  always_comb begin
    // Safe defaults: behaves like a NOP
    op6      = ALU_ADD;
    w        = 1'b0;
    uw       = 1'b0;
    src_a    = SRC_A_RS1;
    src_b    = SRC_B_IMM;
    imm_fmt  = IMM_I;
    reg_we   = 1'b0;
    wb_sel   = WB_ALU;
    mem_re   = 1'b0;
    mem_we   = 1'b0;
    branch   = 1'b0;
    jal      = 1'b0;
    jalr     = 1'b0;
    muldiv   = 1'b0;
    word     = 1'b0;
    csr      = 1'b0;
    ecall    = 1'b0;
    ebreak   = 1'b0;
    mret     = 1'b0;
    sret     = 1'b0;
    wfi      = 1'b0;
    sfence   = 1'b0;
    fencei   = 1'b0;
    amo      = 1'b0;
    cbo      = 1'b0;
    fence    = 1'b0;
    uses_rs1 = 1'b0;
    uses_rs2 = 1'b0;
    illegal  = 1'b0;
    fp_arith = 1'b0;
    fp_op    = 5'd0;
    fp_div   = 1'b0;
    fp_sqrt  = 1'b0;
    fp_dbl   = inst[25];
    fp_we    = 1'b0;
    fp_use   = 3'b000;
    fp_rm    = 1'b0;

    case (opcode)
      OP_LUI: begin
        src_a   = SRC_A_ZERO;
        imm_fmt = IMM_U;
        reg_we  = 1'b1;
      end

      OP_AUIPC: begin
        src_a   = SRC_A_PC;
        imm_fmt = IMM_U;
        reg_we  = 1'b1;
      end

      OP_JAL: begin
        jal     = 1'b1;
        imm_fmt = IMM_J;
        reg_we  = 1'b1;
        wb_sel  = WB_PC4;
      end

      OP_JALR: begin
        if (funct3 == 3'b000) begin
          jalr     = 1'b1;
          imm_fmt  = IMM_I;
          reg_we   = 1'b1;
          wb_sel   = WB_PC4;
          uses_rs1 = 1'b1;
        end else illegal = 1'b1;
      end

      OP_BRANCH: begin
        if (funct3 != 3'b010 && funct3 != 3'b011) begin
          branch   = 1'b1;
          imm_fmt  = IMM_B;
          uses_rs1 = 1'b1;
          uses_rs2 = 1'b1;
        end else illegal = 1'b1;
      end

      OP_LOAD: begin
        if (funct3 != 3'b111) begin                 // LB LH LW LD LBU LHU LWU
          mem_re   = 1'b1;
          imm_fmt  = IMM_I;
          reg_we   = 1'b1;
          wb_sel   = WB_MEM;
          uses_rs1 = 1'b1;
        end else illegal = 1'b1;
      end

      OP_STORE: begin
        if (!funct3[2]) begin                       // SB SH SW SD
          mem_we   = 1'b1;
          imm_fmt  = IMM_S;
          uses_rs1 = 1'b1;
          uses_rs2 = 1'b1;
        end else illegal = 1'b1;
      end

      OP_IMM: begin
        imm_fmt  = IMM_I;
        reg_we   = 1'b1;
        uses_rs1 = 1'b1;
        case (funct3)
          3'b000: op6 = ALU_ADD;
          3'b010: op6 = ALU_SLT;
          3'b011: op6 = ALU_SLTU;
          3'b100: op6 = ALU_XOR;
          3'b110: op6 = ALU_OR;
          3'b111: op6 = ALU_AND;
          3'b001: begin
            if      (funct6 == 6'b000000) op6 = ALU_SLL;     // slli
            else if (funct6 == 6'b010010) op6 = ALU_BCLR;    // bclri
            else if (funct6 == 6'b011010) op6 = ALU_BINV;    // binvi
            else if (funct6 == 6'b001010) op6 = ALU_BSET;    // bseti
            else if (funct7 == 7'b0110000) begin              // unary Zbb
              case (rs2f)
                5'd0:    op6 = ALU_CLZ;
                5'd1:    op6 = ALU_CTZ;
                5'd2:    op6 = ALU_CPOP;
                5'd4:    op6 = ALU_SEXTB;
                5'd5:    op6 = ALU_SEXTH;
                default: illegal = 1'b1;
              endcase
            end else illegal = 1'b1;
          end
          default: begin                                      // 3'b101
            if      (funct6 == 6'b000000)    op6 = ALU_SRL;   // srli
            else if (funct6 == 6'b010000)    op6 = ALU_SRA;   // srai
            else if (funct6 == 6'b011000)    op6 = ALU_ROR;   // rori
            else if (funct6 == 6'b010010)    op6 = ALU_BEXT;  // bexti
            else if (inst[31:20] == 12'h287) op6 = ALU_ORCB;  // orc.b
            else if (inst[31:20] == 12'h6B8) op6 = ALU_REV8;  // rev8 (RV64)
            else                             illegal = 1'b1;
          end
        endcase
      end

      OP_IMM32: begin
        imm_fmt  = IMM_I;
        reg_we   = 1'b1;
        uses_rs1 = 1'b1;
        w        = 1'b1;
        case (funct3)
          3'b000: op6 = ALU_ADD;                              // addiw
          3'b001: begin
            if (funct7 == 7'b0000000) op6 = ALU_SLL;          // slliw
            else if (funct6 == 6'b000010) begin               // slli.uw (64-bit shift)
              op6 = ALU_SLL; w = 1'b0; uw = 1'b1;
            end else if (funct7 == 7'b0110000) begin
              case (rs2f)
                5'd0:    op6 = ALU_CLZ;                       // clzw
                5'd1:    op6 = ALU_CTZ;                       // ctzw
                5'd2:    op6 = ALU_CPOP;                      // cpopw
                default: illegal = 1'b1;
              endcase
            end else illegal = 1'b1;
          end
          3'b101: begin
            if      (funct7 == 7'b0000000) op6 = ALU_SRL;     // srliw
            else if (funct7 == 7'b0100000) op6 = ALU_SRA;     // sraiw
            else if (funct7 == 7'b0110000) op6 = ALU_ROR;     // roriw
            else                           illegal = 1'b1;
          end
          default: illegal = 1'b1;
        endcase
      end

      OP_REG: begin
        src_b    = SRC_B_RS2;
        reg_we   = 1'b1;
        uses_rs1 = 1'b1;
        uses_rs2 = 1'b1;
        case (funct7)
          7'b0000000: begin
            case (funct3)
              3'b000: op6 = ALU_ADD;
              3'b001: op6 = ALU_SLL;
              3'b010: op6 = ALU_SLT;
              3'b011: op6 = ALU_SLTU;
              3'b100: op6 = ALU_XOR;
              3'b101: op6 = ALU_SRL;
              3'b110: op6 = ALU_OR;
              default: op6 = ALU_AND;
            endcase
          end
          7'b0100000: begin
            case (funct3)
              3'b000: op6 = ALU_SUB;
              3'b101: op6 = ALU_SRA;
              3'b100: op6 = ALU_XNOR;
              3'b110: op6 = ALU_ORN;
              3'b111: op6 = ALU_ANDN;
              default: illegal = 1'b1;
            endcase
          end
          7'b0000001: muldiv = 1'b1;                          // MUL..REMU
          7'b0010000: begin                                   // Zba
            case (funct3)
              3'b010: op6 = ALU_SH1ADD;
              3'b100: op6 = ALU_SH2ADD;
              3'b110: op6 = ALU_SH3ADD;
              default: illegal = 1'b1;
            endcase
          end
          7'b0000101: begin                                   // min / max
            case (funct3)
              3'b100: op6 = ALU_MIN;
              3'b101: op6 = ALU_MINU;
              3'b110: op6 = ALU_MAX;
              3'b111: op6 = ALU_MAXU;
              default: illegal = 1'b1;
            endcase
          end
          7'b0110000: begin                                   // rol / ror
            if      (funct3 == 3'b001) op6 = ALU_ROL;
            else if (funct3 == 3'b101) op6 = ALU_ROR;
            else                       illegal = 1'b1;
          end
          7'b0100100: begin                                   // bclr / bext
            if      (funct3 == 3'b001) op6 = ALU_BCLR;
            else if (funct3 == 3'b101) op6 = ALU_BEXT;
            else                       illegal = 1'b1;
          end
          7'b0110100: begin                                   // binv
            if (funct3 == 3'b001) op6 = ALU_BINV;
            else                  illegal = 1'b1;
          end
          7'b0010100: begin                                   // bset
            if (funct3 == 3'b001) op6 = ALU_BSET;
            else                  illegal = 1'b1;
          end
          default: illegal = 1'b1;
        endcase
      end

      OP_REG32: begin
        src_b    = SRC_B_RS2;
        reg_we   = 1'b1;
        uses_rs1 = 1'b1;
        uses_rs2 = 1'b1;
        w        = 1'b1;
        case (funct7)
          7'b0000000: begin
            case (funct3)
              3'b000: op6 = ALU_ADD;                          // addw
              3'b001: op6 = ALU_SLL;                          // sllw
              3'b101: op6 = ALU_SRL;                          // srlw
              default: illegal = 1'b1;
            endcase
          end
          7'b0100000: begin
            if      (funct3 == 3'b000) op6 = ALU_SUB;         // subw
            else if (funct3 == 3'b101) op6 = ALU_SRA;         // sraw
            else                       illegal = 1'b1;
          end
          7'b0000001: begin                                   // mulw, divw, ...
            if (funct3 == 3'b000 || funct3[2]) begin
              muldiv = 1'b1;
              word   = 1'b1;
            end else illegal = 1'b1;
          end
          7'b0000100: begin
            if (funct3 == 3'b000) begin                       // add.uw
              op6 = ALU_ADD; w = 1'b0; uw = 1'b1;
            end else if (funct3 == 3'b100 && rs2f == 5'd0) begin   // zext.h (RV64)
              op6 = ALU_ZEXTH; w = 1'b0; uses_rs2 = 1'b0;
            end else illegal = 1'b1;
          end
          7'b0010000: begin                                   // shNadd.uw
            w  = 1'b0;
            uw = 1'b1;
            case (funct3)
              3'b010: op6 = ALU_SH1ADD;
              3'b100: op6 = ALU_SH2ADD;
              3'b110: op6 = ALU_SH3ADD;
              default: illegal = 1'b1;
            endcase
          end
          7'b0110000: begin                                   // rolw / rorw
            if      (funct3 == 3'b001) op6 = ALU_ROL;
            else if (funct3 == 3'b101) op6 = ALU_ROR;
            else                       illegal = 1'b1;
          end
          default: illegal = 1'b1;
        endcase
      end

      OP_AMO: begin
        // funct5 = inst[31:27]; aq/rl (inst[26:25]) need nothing here
        if ((funct3 == 3'b010 || funct3 == 3'b011) &&
            (f5 == 5'b00000 || f5 == 5'b00001 ||                    // add, swap
             (f5 == 5'b00010 && rs2f == 5'd0) || f5 == 5'b00011 ||  // lr, sc
             f5 == 5'b00100 || f5 == 5'b01000 || f5 == 5'b01100 ||  // xor, or, and
             f5 == 5'b10000 || f5 == 5'b10100 ||                    // min, max
             f5 == 5'b11000 || f5 == 5'b11100)) begin               // minu, maxu
          amo      = 1'b1;
          imm_fmt  = IMM_Z;
          reg_we   = 1'b1;
          wb_sel   = WB_MEM;
          mem_re   = 1'b1;
          mem_we   = (f5 != 5'b00010);
          uses_rs1 = 1'b1;
          uses_rs2 = (f5 != 5'b00010);
        end else illegal = 1'b1;
      end

      OP_MISC_MEM: begin
        // FENCE  : later loads (succ has I or R) wait until all older accesses are
        //          done. Nothing to do if only stores follow: accesses that a
        //          device can see (uncached ones, CBOs) wait for everything
        //          older by themselves.
        // FENCE.I: refetch everything younger (self-modifying code).
        // CBO.*  : on the block of rs1, through the atomics' path.
        if (funct3 == 3'b000)      fence   = (inst[27:24] != 4'd0) && (inst[23] || inst[21]);
        else if (funct3 == 3'b001) fencei  = 1'b1;
        else if (funct3 == 3'b010 && inst[11:7] == 5'd0 && inst[31:22] == 10'd0 && inst[21:20] != 2'd3) begin
          cbo      = 1'b1;
          amo      = 1'b1;
          mem_we   = 1'b1;
          imm_fmt  = IMM_Z;
          uses_rs1 = 1'b1;
        end else illegal = 1'b1;
      end

      OP_SYSTEM: begin
        if (funct3 == 3'b000) begin
          if (inst == 32'h0000_0073)       ecall  = 1'b1;
          else if (inst == 32'h0010_0073)  ebreak = 1'b1;
          else if (inst == 32'h3020_0073)  mret   = 1'b1;
          else if (inst == 32'h1020_0073)  sret   = 1'b1;
          else if (inst == 32'h1050_0073)  wfi    = 1'b1;
          else if (funct7 == 7'b0001001 && inst[11:7] == 5'd0) begin   // sfence.vma
            sfence   = 1'b1;
            uses_rs1 = 1'b1;                        // (the address; rs2 would be the ASID: there are none)
            uses_rs1 = 1'b1;
            uses_rs2 = 1'b1;
          end else illegal = 1'b1;
        end else if (funct3 == 3'b100) begin
          illegal = 1'b1;
        end else begin
          csr      = 1'b1;
          reg_we   = 1'b1;
          uses_rs1 = !funct3[2];               // CSRR*I use the zimm field
        end
      end

      OP_LOAD_FP: begin
        if (FPU && (funct3 == F3_W || funct3 == F3_D)) begin
          mem_re   = 1'b1;
          imm_fmt  = IMM_I;
          wb_sel   = WB_MEM;
          uses_rs1 = 1'b1;
          fp_we    = 1'b1;
        end else illegal = 1'b1;
      end

      OP_STORE_FP: begin
        if (FPU && (funct3 == F3_W || funct3 == F3_D)) begin
          mem_we   = 1'b1;
          imm_fmt  = IMM_S;
          uses_rs1 = 1'b1;
          fp_use   = 3'b010;
        end else illegal = 1'b1;
      end

      OP_MADD, OP_MSUB, OP_NMSUB, OP_NMADD: begin
        fp_arith = 1'b1;
        fp_op    = {3'b001, opcode[3:2]};
        fp_we    = 1'b1;
        fp_use   = 3'b111;
        fp_rm    = 1'b1;
        illegal  = !FPU || inst[26];
      end

      OP_FP: begin                                 // funct5 = inst[31:27]
        fp_arith = 1'b1;
        fp_we    = 1'b1;
        fp_use   = 3'b011;
        illegal  = !FPU || inst[26];
        case (f5)
          5'b00000: begin fp_op = 5'd0; fp_rm = 1'b1; end             // fadd
          5'b00001: begin fp_op = 5'd1; fp_rm = 1'b1; end             // fsub
          5'b00010: begin fp_op = 5'd2; fp_rm = 1'b1; end             // fmul
          5'b00011: begin fp_div = 1'b1; fp_rm = 1'b1; end            // fdiv
          5'b01011: begin                                             // fsqrt
            fp_div  = 1'b1;
            fp_sqrt = 1'b1;
            fp_rm   = 1'b1;
            fp_use  = 3'b001;
            if (rs2f != 5'd0) illegal = 1'b1;
          end
          5'b00100: begin                                             // fsgnj, fsgnjn, fsgnjx
            fp_op = {3'b100, funct3[1:0]};
            if (funct3[2] || funct3[1:0] == 2'b11) illegal = 1'b1;
          end
          5'b00101: begin                                             // fmin, fmax
            fp_op = {4'b1010, funct3[0]};
            if (funct3[2:1] != 2'b00) illegal = 1'b1;
          end
          5'b01000: begin                                             // fcvt.s.d, fcvt.d.s
            fp_op  = 5'd3;
            fp_rm  = 1'b1;
            fp_use = 3'b001;
            if (rs2f != {4'b0, !inst[25]}) illegal = 1'b1;
          end
          5'b10100: begin                                             // fle, flt, feq
            fp_op  = {3'b110, funct3[1:0]};
            fp_we  = 1'b0;
            reg_we = 1'b1;
            if (funct3[2] || funct3[1:0] == 2'b11) illegal = 1'b1;
          end
          5'b11000: begin                                             // fcvt to integer
            fp_op  = {3'b010, rs2f[1:0]};
            fp_rm  = 1'b1;
            fp_use = 3'b001;
            fp_we  = 1'b0;
            reg_we = 1'b1;
            if (rs2f[4:2] != 3'b000) illegal = 1'b1;
          end
          5'b11010: begin                                             // fcvt from integer
            fp_op    = {3'b011, rs2f[1:0]};
            fp_rm    = 1'b1;
            fp_use   = 3'b000;
            uses_rs1 = 1'b1;
            if (rs2f[4:2] != 3'b000) illegal = 1'b1;
          end
          5'b11100: begin                                             // fmv.x, fclass
            fp_op  = funct3[0] ? 5'd19 : 5'd22;
            fp_use = 3'b001;
            fp_we  = 1'b0;
            reg_we = 1'b1;
            if (rs2f != 5'd0 || funct3[2:1] != 2'b00) illegal = 1'b1;
          end
          5'b11110: begin                                             // fmv.w.x, fmv.d.x
            fp_op    = 5'd23;
            fp_use   = 3'b000;
            uses_rs1 = 1'b1;
            if (rs2f != 5'd0 || funct3 != 3'b000) illegal = 1'b1;
          end
          default: illegal = 1'b1;
        endcase
      end

      default: illegal = 1'b1;
    endcase
    // Reserved rounding modes (a dynamic one is checked in EX)
    if (fp_rm && (funct3 == 3'd5 || funct3 == 3'd6)) illegal = 1'b1;

    // Second issue slot: plain ALU work only (OP, OP-IMM, their -32 forms,
    // LUI, AUIPC)
    pipe1_ok = !illegal && !muldiv &&
               (opcode == OP_REG || opcode == OP_IMM || opcode == OP_REG32 ||
                opcode == OP_IMM32 || opcode == OP_LUI || opcode == OP_AUIPC);

    // Illegal instructions get no side effects of their own; the trap is
    // raised in EX from the carried `illegal` flag.
    if (illegal) begin
      reg_we   = 1'b0;
      mem_re   = 1'b0;
      mem_we   = 1'b0;
      branch   = 1'b0;
      jal      = 1'b0;
      jalr     = 1'b0;
      muldiv   = 1'b0;
      word     = 1'b0;
      csr      = 1'b0;
      fencei   = 1'b0;
      amo      = 1'b0;
      uses_rs1 = 1'b0;
      uses_rs2 = 1'b0;
      fp_arith = 1'b0;
      fp_div   = 1'b0;
      fp_we    = 1'b0;
      fp_use   = 3'b000;
      fp_rm    = 1'b0;
    end
  end

endmodule
