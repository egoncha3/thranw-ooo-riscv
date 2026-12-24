// Prints a line on the UART, then echoes what is typed until "q" ends it with exit code 1
  .globl _start
_start:
  li   s0, 0xF0001000
  la   a0, text
1: lbu  a1, 0(a0)
  beqz a1, 3f
  jal  put
  addi a0, a0, 1
  j    1b
3: lbu  t2, 40(s0)
  andi t2, t2, 1
  beqz t2, 3b
  lbu  a1, 0(s0)
  jal  put
  li   t3, 'q'
  bne  a1, t3, 3b
  li   t3, 1
  li   t4, 0xF0000000
  sw   t3, 0(t4)
4: j    4b
put:
  lbu  t2, 40(s0)
  andi t2, t2, 0x20
  beqz t2, put
  sb   a1, 0(s0)
  ret
text: .asciz "hello from the RISC-V processor\r\n"
