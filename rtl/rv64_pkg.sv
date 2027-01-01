// rv64_pkg.sv - shared constants for the RV64 pipeline
//
// Constants are plain localparams (not enums/structs) so the RTL stays
// friendly to both Verilator and Icarus Verilog.

package rv64_pkg;

  /* verilator lint_off UNUSEDPARAM */             // a library of constants

  localparam int XLEN = 64;

  // The out-of-order core's I$ in KiB: 16 (4-way) or 32 (8-way: 2.5% fewer cycles on Ubuntu, twice its size). This line
  // is the only switch: the SoC, the board and the tests go by it
  localparam int OOO_IC_KB = 16;

  // ---------------------------------------------------------------------------
  // Major opcodes (inst[6:0])
  // ---------------------------------------------------------------------------
  localparam logic [6:0] OP_LUI      = 7'b0110111;
  localparam logic [6:0] OP_AUIPC    = 7'b0010111;
  localparam logic [6:0] OP_JAL      = 7'b1101111;
  localparam logic [6:0] OP_JALR     = 7'b1100111;
  localparam logic [6:0] OP_BRANCH   = 7'b1100011;
  localparam logic [6:0] OP_LOAD     = 7'b0000011;
  localparam logic [6:0] OP_STORE    = 7'b0100011;
  localparam logic [6:0] OP_IMM      = 7'b0010011;
  localparam logic [6:0] OP_REG      = 7'b0110011;
  localparam logic [6:0] OP_MISC_MEM = 7'b0001111;  // FENCE
  localparam logic [6:0] OP_SYSTEM   = 7'b1110011;  // ECALL / EBREAK
  localparam logic [6:0] OP_AMO      = 7'b0101111;  // A extension
  localparam logic [6:0] OP_IMM32    = 7'b0011011;  // ADDIW, SLLIW, ...
  localparam logic [6:0] OP_REG32    = 7'b0111011;  // ADDW, MULW, ...
  localparam logic [6:0] OP_LOAD_FP  = 7'b0000111;  // FLW, FLD
  localparam logic [6:0] OP_STORE_FP = 7'b0100111;  // FSW, FSD
  localparam logic [6:0] OP_MADD     = 7'b1000011;
  localparam logic [6:0] OP_MSUB     = 7'b1000111;
  localparam logic [6:0] OP_NMSUB    = 7'b1001011;
  localparam logic [6:0] OP_NMADD    = 7'b1001111;
  localparam logic [6:0] OP_FP       = 7'b1010011;

  // ---------------------------------------------------------------------------
  // ALU operations (RV64I base + Zba/Zbb/Zbs). The decoder passes an 8-bit
  // code: {uw, w, op}. w: 32-bit operation, result sign-extended (ADDW,
  // SLLW, CLZW, ...). uw: operand A zero-extended from 32 bits (ADD.UW,
  // SHxADD.UW, SLLI.UW).
  // ---------------------------------------------------------------------------
  localparam logic [5:0] ALU_ADD    = 6'd0;
  localparam logic [5:0] ALU_SUB    = 6'd1;
  localparam logic [5:0] ALU_SLL    = 6'd2;
  localparam logic [5:0] ALU_SLT    = 6'd3;
  localparam logic [5:0] ALU_SLTU   = 6'd4;
  localparam logic [5:0] ALU_XOR    = 6'd5;
  localparam logic [5:0] ALU_SRL    = 6'd6;
  localparam logic [5:0] ALU_SRA    = 6'd7;
  localparam logic [5:0] ALU_OR     = 6'd8;
  localparam logic [5:0] ALU_AND    = 6'd9;
  // Zba
  localparam logic [5:0] ALU_SH1ADD = 6'd10;
  localparam logic [5:0] ALU_SH2ADD = 6'd11;
  localparam logic [5:0] ALU_SH3ADD = 6'd12;
  // Zbb
  localparam logic [5:0] ALU_ANDN   = 6'd13;
  localparam logic [5:0] ALU_ORN    = 6'd14;
  localparam logic [5:0] ALU_XNOR   = 6'd15;
  localparam logic [5:0] ALU_CLZ    = 6'd16;
  localparam logic [5:0] ALU_CTZ    = 6'd17;
  localparam logic [5:0] ALU_CPOP   = 6'd18;
  localparam logic [5:0] ALU_MAX    = 6'd19;
  localparam logic [5:0] ALU_MAXU   = 6'd20;
  localparam logic [5:0] ALU_MIN    = 6'd21;
  localparam logic [5:0] ALU_MINU   = 6'd22;
  localparam logic [5:0] ALU_SEXTB  = 6'd23;
  localparam logic [5:0] ALU_SEXTH  = 6'd24;
  localparam logic [5:0] ALU_ZEXTH  = 6'd25;
  localparam logic [5:0] ALU_ROL    = 6'd26;
  localparam logic [5:0] ALU_ROR    = 6'd27;
  localparam logic [5:0] ALU_ORCB   = 6'd28;
  localparam logic [5:0] ALU_REV8   = 6'd29;
  // Zbs
  localparam logic [5:0] ALU_BCLR   = 6'd30;
  localparam logic [5:0] ALU_BEXT   = 6'd31;
  localparam logic [5:0] ALU_BINV   = 6'd32;
  localparam logic [5:0] ALU_BSET   = 6'd33;

  // ALU operand A select
  localparam logic [1:0] SRC_A_RS1  = 2'd0;
  localparam logic [1:0] SRC_A_PC   = 2'd1;
  localparam logic [1:0] SRC_A_ZERO = 2'd2;

  // ALU operand B select
  localparam logic SRC_B_RS2 = 1'b0;
  localparam logic SRC_B_IMM = 1'b1;

  // Write-back select
  localparam logic [1:0] WB_ALU = 2'd0;
  localparam logic [1:0] WB_MEM = 2'd1;
  localparam logic [1:0] WB_PC4 = 2'd2;

  // Immediate formats
  localparam logic [2:0] IMM_I = 3'd0;
  localparam logic [2:0] IMM_S = 3'd1;
  localparam logic [2:0] IMM_B = 3'd2;
  localparam logic [2:0] IMM_U = 3'd3;
  localparam logic [2:0] IMM_J = 3'd4;
  localparam logic [2:0] IMM_Z = 3'd5;              // zero (AMO: address = rs1)

  // Load / store funct3 encodings
  localparam logic [2:0] F3_B  = 3'b000;
  localparam logic [2:0] F3_H  = 3'b001;
  localparam logic [2:0] F3_W  = 3'b010;
  localparam logic [2:0] F3_D  = 3'b011;
  localparam logic [2:0] F3_BU = 3'b100;
  localparam logic [2:0] F3_HU = 3'b101;
  localparam logic [2:0] F3_WU = 3'b110;

  // Branch funct3 encodings
  localparam logic [2:0] F3_BEQ  = 3'b000;
  localparam logic [2:0] F3_BNE  = 3'b001;
  localparam logic [2:0] F3_BLT  = 3'b100;
  localparam logic [2:0] F3_BGE  = 3'b101;
  localparam logic [2:0] F3_BLTU = 3'b110;
  localparam logic [2:0] F3_BGEU = 3'b111;

  // Exception cause codes (mcause, interrupt bit = 0)
  // (cause 0, instruction address misaligned, cannot happen with C)
  localparam logic [4:0] CAUSE_FETCH_ACCESS     = 5'd1;
  localparam logic [4:0] CAUSE_ILLEGAL_INST     = 5'd2;
  localparam logic [4:0] CAUSE_BREAKPOINT       = 5'd3;
  localparam logic [4:0] CAUSE_MISALIGNED_LOAD  = 5'd4;
  localparam logic [4:0] CAUSE_LOAD_ACCESS      = 5'd5;
  localparam logic [4:0] CAUSE_MISALIGNED_STORE = 5'd6;   // also store/AMO
  localparam logic [4:0] CAUSE_STORE_ACCESS     = 5'd7;   // also store/AMO
  localparam logic [4:0] CAUSE_ECALL_U          = 5'd8;
  localparam logic [4:0] CAUSE_ECALL_S          = 5'd9;
  localparam logic [4:0] CAUSE_ECALL_M          = 5'd11;
  localparam logic [4:0] CAUSE_FETCH_PAGE       = 5'd12;
  localparam logic [4:0] CAUSE_LOAD_PAGE        = 5'd13;
  localparam logic [4:0] CAUSE_STORE_PAGE       = 5'd15;

  // Physical address width of the bus (RAM, CLINT, MMIO all below 4 GiB);
  // an access with any higher physical address bit set is an access fault
  localparam int PA_W = 32;

  // Privilege levels
  localparam logic [1:0] PRV_U = 2'd0;
  localparam logic [1:0] PRV_S = 2'd1;
  localparam logic [1:0] PRV_M = 2'd3;

  // Memory access types for translation
  localparam logic [1:0] ACC_X = 2'd0;      // instruction fetch
  localparam logic [1:0] ACC_R = 2'd1;      // load, LR
  localparam logic [1:0] ACC_W = 2'd2;      // store, SC, AMO

  // Canonical NOP (addi x0, x0, 0)
  localparam logic [31:0] NOP = 32'h0000_0013;

  /* verilator lint_on UNUSEDPARAM */

endpackage
