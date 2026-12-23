# crt0.S - minimal start-up for the freestanding benchmarks
#
# Sets up a stack, clears .bss, runs main(), then reports through the test
# SoC: every word main() put in `results` is streamed to SIGOUT
# (0xF000_0008), followed by a TOHOST write of 1 (0xF000_0000).

    .section .text.init
    .globl _start
_start:
    la   sp, __stack_top
    la   t0, __bss_start
    la   t1, _end
1:  bgeu t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:  call main
    la   t0, results
    la   t1, results_end
    li   t2, 0xF0000000
3:  bgeu t0, t1, 4f
    lw   t3, 0(t0)
    sw   t3, 8(t2)
    addi t0, t0, 4
    j    3b
4:  li   t3, 1
    sw   t3, 0(t2)
5:  j    5b

    .section .bss
    .align 4
    .space 16384
__stack_top:
