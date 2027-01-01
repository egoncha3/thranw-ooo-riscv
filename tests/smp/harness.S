# Runs litmus tests on two harts, without an operating system. litmus.py appends the tests and the table.
# Output, 32-bit words: for every test 0x4C540000 + its number, the number of different outcomes, then per outcome how often,
# and its doublewords (low half first): registers of hart 0, of hart 1, final memory. In the end 0x4C54FFFF.
# QEMU: to the UART of its "virt" machine, in hex; else to our SoC's signature register.
# s0 hart, s1 iterations left, s2 own random numbers, s3 common ones, s4 table, s5 RES of this hart, s6 warm-up bits, s7 round of the barrier
#define MAXOUT 64
#define WORDS 15                       /* per outcome: count, up to 2 * 6 registers, memory: at most 14 in all */

.macro xorshift r
    slli t0, \r, 13
    xor  \r, \r, t0
    srli t0, \r, 7
    xor  \r, \r, t0
    slli t0, \r, 17
    xor  \r, \r, t0
.endm

.macro barrier                         # everything before it is seen by both harts, and no hart goes on before the other is here
    addi s7, s7, 1
    la   t0, flags
    slli t1, s0, 6
    add  t1, t1, t0
    fence iorw, iorw
    sd   s7, 0(t1)
    fence iorw, iorw
    xori t1, s0, 1
    slli t1, t1, 6
    add  t1, t1, t0
77: ld   t2, 0(t1)
    bltu t2, s7, 77b
    fence iorw, iorw
.endm

.section .text.init
.globl _start
_start:
    la   t0, trap
    csrw mtvec, t0
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, park
    la   s4, table
    li   s7, 0
    li   s2, SEED
    addi t0, s0, 1
    slli t0, t0, 40
    xor  s2, s2, t0
    li   s3, SEED + 77
    la   s5, res
    slli t0, s0, 7
    add  s5, s5, t0
next_test:
    ld   s1, 32(s4)                    # iterations
    beqz s1, all_done
    bnez s0, 1f
    la   t0, hist_n
    sd   zero, 0(t0)
1:
iteration:
    xorshift s3
    # where the locations are: one of the placements of PLACES, in `pool`
    srli t1, s3, 20
    andi t1, t1, NPLACES - 1
    slli t1, t1, 4
    la   t2, places
    add  t1, t1, t2
    la   t2, pool
    lw   a0, 0(t1)
    add  a0, a0, t2
    lw   a1, 4(t1)
    add  a1, a1, t2
    lw   a2, 8(t1)
    add  a2, a2, t2
    ld   t1, 56(s4)                    # a test with a device: location 2 is mtimecmp of hart 0 (its interrupt is off)
    beqz t1, 1f
    li   a2, 0x02004000
1:
    # one of the harts, now this one and now that, sets them to 0
    srli t1, s3, 9
    andi t1, t1, 1
    bne  t1, s0, 1f
    sd   zero, 0(a0)
    sd   zero, 0(a1)
    sd   zero, 0(a2)
1:  barrier
    # each hart has read some of them before, perhaps
    xorshift s2
    srli s6, s2, 11
    andi t1, s6, 1
    beqz t1, 1f
    ld   t1, 0(a0)
1:  andi t1, s6, 2
    beqz t1, 1f
    ld   t1, 0(a1)
1:  andi t1, s6, 4
    beqz t1, 1f
    ld   t1, 0(a2)
1:  ld   s8, 0(s4)
    beqz s0, 1f
    ld   s8, 8(s4)
1:  barrier
    # a delay: mostly short
    srli t1, s2, 30
    andi t1, t1, 7
    andi t2, s6, 0x38
    bnez t2, 1f
    slli t1, t1, 4
1:  beqz t1, 2f
    addi t1, t1, -1
    j    1b
2:  jalr ra, s8                        # the test; it leaves its registers in `res`
    barrier
    bnez s0, 9f
    # hart 0 collects: key = registers and memory, behind each other
    ld   a3, 16(s4)                    # registers of hart 0
    ld   a4, 24(s4)                    # of hart 1
    ld   a5, 40(s4)                    # locations
    la   t1, key
    mv   t2, s5
1:  beqz a3, 2f
    ld   t3, 0(t2)
    sd   t3, 0(t1)
    addi t1, t1, 8
    addi t2, t2, 8
    addi a3, a3, -1
    j    1b
2:  addi t2, s5, 128
1:  beqz a4, 2f
    ld   t3, 0(t2)
    sd   t3, 0(t1)
    addi t1, t1, 8
    addi t2, t2, 8
    addi a4, a4, -1
    j    1b
2:  ld   t3, 0(a0)
    sd   t3, 0(t1)
    ld   t3, 0(a1)
    sd   t3, 8(t1)
    ld   t3, 0(a2)
    sd   t3, 16(t1)
    ld   t2, 16(s4)
    ld   t3, 24(s4)
    add  a5, a5, t2
    add  a5, a5, t3                    # doublewords of the key
    la   a6, hist
    la   t0, hist_n
    ld   a7, 0(t0)
3:  beqz a7, 6f
    la   t1, key
    addi t2, a6, 8
    mv   t3, a5
4:  ld   t4, 0(t1)
    ld   t5, 0(t2)
    bne  t4, t5, 5f
    addi t1, t1, 8
    addi t2, t2, 8
    addi t3, t3, -1
    bnez t3, 4b
    j    8f
5:  addi a6, a6, WORDS * 8
    addi a7, a7, -1
    j    3b
6:  ld   t1, 0(t0)                     # a new one
    addi t1, t1, 1
    li   t2, MAXOUT
    bgtu t1, t2, trap
    sd   t1, 0(t0)
    sd   zero, 0(a6)
    la   t1, key
    addi t2, a6, 8
    mv   t3, a5
7:  ld   t4, 0(t1)
    sd   t4, 0(t2)
    addi t1, t1, 8
    addi t2, t2, 8
    addi t3, t3, -1
    bnez t3, 7b
8:  ld   t1, 0(a6)
    addi t1, t1, 1
    sd   t1, 0(a6)
9:  barrier
    addi s1, s1, -1
    bnez s1, iteration
    bnez s0, 9f
    # tell the outcomes
    ld   a0, 48(s4)
    call emit
    la   t0, hist_n
    ld   s8, 0(t0)
    mv   a0, s8
    call emit
    la   s9, hist
1:  beqz s8, 9f
    lw   a0, 0(s9)
    call emit
    ld   s10, 40(s4)
    ld   t0, 16(s4)
    add  s10, s10, t0
    ld   t0, 24(s4)
    add  s10, s10, t0
    addi s11, s9, 8
2:  lw   a0, 0(s11)
    call emit
    lw   a0, 4(s11)
    call emit
    addi s11, s11, 8
    addi s10, s10, -1
    bnez s10, 2b
    addi s9, s9, WORDS * 8
    addi s8, s8, -1
    j    1b
9:  addi s4, s4, 64
    j    next_test
all_done:
    bnez s0, park
    li   a0, 0x4C54FFFF
    call emit
    li   a0, 1
finish:
#ifdef QEMU
    li   t0, 0x100000
    li   t1, 0x5555
    sw   t1, 0(t0)
#else
    li   t0, 0xF0000000
    sw   a0, 0(t0)
#endif
park:
    j    park
.align 2
trap:                                  # nothing here should trap
    li   a0, 0x4C54DEAD
    call emit
    csrr a0, mcause
    call emit
    csrr a0, mepc
    call emit
    li   a0, 3
    j    finish

emit:                                  # a0, 32 bits. Changes t0 to t3
#ifdef QEMU
    li   t0, 0x10000000
    li   t1, 28
1:  srlw t2, a0, t1
    andi t2, t2, 15
    addi t2, t2, 48
    li   t3, 58
    bltu t2, t3, 2f
    addi t2, t2, 39
2:  lbu  t3, 5(t0)
    andi t3, t3, 0x20
    beqz t3, 2b
    sb   t2, 0(t0)
    addi t1, t1, -4
    bgez t1, 1b
3:  lbu  t3, 5(t0)
    andi t3, t3, 0x20
    beqz t3, 3b
    li   t2, 10
    sb   t2, 0(t0)
#else
    li   t0, 0xF0000008
    sw   a0, 0(t0)
#endif
    ret

.data                                  # (in the image, so that it starts as 0; .bss doesn't)
.align 7
flags:  .space 128
.bss
.align 7
res:    .space 256
key:    .space 128
hist_n: .space 128
hist:   .space MAXOUT * WORDS * 8
.align 14
pool:   .space 32768
.text
