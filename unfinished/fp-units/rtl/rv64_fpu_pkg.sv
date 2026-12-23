// rv64_fpu_pkg.sv - names shared by the floating-point units
//
// Kept apart from rv64_pkg so that the FPU can be built and tested alone.

package rv64_fpu_pkg;

  // Operations of rv64_fpu. `fmt` is always the instruction's own format field
  // (0 = S, 1 = D). For FCVT.S.D and FCVT.D.S that is the result's format.
  // The low two bits of the integer conversions are the instruction's rs2
  // field: 0 W, 1 WU, 2 L, 3 LU.
  typedef enum logic [4:0] {
    FPU_ADD   = 5'd0,     // a + b
    FPU_SUB   = 5'd1,     // a - b
    FPU_MUL   = 5'd2,     // a * b
    FPU_CVT_F = 5'd3,     // a in the other format -> fmt
    FPU_MADD  = 5'd4,     //   a * b + c      (the low two bits are opcode[3:2])
    FPU_MSUB  = 5'd5,     //   a * b - c
    FPU_NMSUB = 5'd6,     // -(a * b) + c
    FPU_NMADD = 5'd7,     // -(a * b) - c
    FPU_F2W   = 5'd8,     // a -> integer
    FPU_F2WU  = 5'd9,
    FPU_F2L   = 5'd10,
    FPU_F2LU  = 5'd11,
    FPU_W2F   = 5'd12,    // integer a -> fmt
    FPU_WU2F  = 5'd13,
    FPU_L2F   = 5'd14,
    FPU_LU2F  = 5'd15,
    FPU_SGNJ  = 5'd16,
    FPU_SGNJN = 5'd17,
    FPU_SGNJX = 5'd18,
    FPU_CLASS = 5'd19,
    FPU_MIN   = 5'd20,
    FPU_MAX   = 5'd21,
    FPU_MV_X  = 5'd22,    // FMV.X.W, FMV.X.D: the bits of a, to an integer register
    FPU_MV_F  = 5'd23,    // FMV.W.X, FMV.D.X: the bits of a, to an FP register
    FPU_LE    = 5'd24,    // the low two bits are funct3
    FPU_LT    = 5'd25,
    FPU_EQ    = 5'd26
  } fpu_op_t;

  /* verilator lint_off UNUSEDPARAM */         // not every unit needs all of these

  // Rounding modes, encoded as in the instruction. DYN never reaches the units.
  localparam logic [2:0] RM_RNE = 3'd0;   // to nearest, ties to even
  localparam logic [2:0] RM_RTZ = 3'd1;   // towards zero
  localparam logic [2:0] RM_RDN = 3'd2;   // down
  localparam logic [2:0] RM_RUP = 3'd3;   // up
  localparam logic [2:0] RM_RMM = 3'd4;   // to nearest, ties away from zero

  // Flags, in the order of fcsr[4:0]: {NV, DZ, OF, UF, NX}
  typedef logic [4:0] fflags_t;

  localparam logic [63:0] NAN_S = 64'hFFFF_FFFF_7FC0_0000;   // canonical NaN, boxed
  localparam logic [63:0] NAN_D = 64'h7FF8_0000_0000_0000;

  // rv64_fpu: out_valid comes this many cycles after in_valid, for every operation
  localparam int FPU_LATENCY = 5;

  /* verilator lint_on UNUSEDPARAM */

endpackage
