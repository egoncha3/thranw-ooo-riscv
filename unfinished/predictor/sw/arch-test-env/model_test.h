// model_test.h - riscv-arch-test target macros for this core
//
// RVMODEL_HALT streams every signature word, from begin_signature to
// end_signature, out through the SIGOUT MMIO register (0xF000_0008) and then
// writes 1 to TOHOST (0xF000_0000) to end the simulation. The testbench
// compares the streamed words with the suite's reference_output file.
// Using the core itself to dump the signature keeps the testbench
// simulator-agnostic (no backdoor memory access needed).

#ifndef _COMPLIANCE_MODEL_H
#define _COMPLIANCE_MODEL_H

#define RVMODEL_DATA_SECTION                                            \
        .pushsection .tohost,"aw",@progbits;                            \
        .align 8; .global tohost; tohost: .word 0;                      \
        .align 8; .global fromhost; fromhost: .word 0;                  \
        .popsection;

#define RVMODEL_BOOT

#define RVMODEL_HALT                                                    \
        la   t0, begin_signature;                                       \
        la   t1, end_signature;                                         \
        li   t2, 0xF0000000;                                            \
1:      bgeu t0, t1, 2f;                                                \
        lw   t3, 0(t0);                                                 \
        sw   t3, 8(t2);                                                 \
        addi t0, t0, 4;                                                 \
        j    1b;                                                        \
2:      li   t3, 1;                                                     \
        sw   t3, 0(t2);                                                 \
3:      j    3b;

#define RVMODEL_DATA_BEGIN                                              \
        RVMODEL_DATA_SECTION                                            \
        .align 4; .global begin_signature; begin_signature:

#define RVMODEL_DATA_END                                                \
        .align 4; .global end_signature; end_signature:

#define RVMODEL_IO_INIT
#define RVMODEL_IO_WRITE_STR(_R, _STR)
#define RVMODEL_IO_CHECK()
#define RVMODEL_IO_ASSERT_GPR_EQ(_S, _R, _I)
#define RVMODEL_IO_ASSERT_SFPR_EQ(_F, _R, _I)
#define RVMODEL_IO_ASSERT_DFPR_EQ(_D, _R, _I)

#define RVMODEL_SET_MSW_INT
#define RVMODEL_CLEAR_MSW_INT
#define RVMODEL_CLEAR_MTIMER_INT
#define RVMODEL_CLEAR_MEXT_INT

#endif
