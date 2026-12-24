// Writes every doubleword from 1 MiB on up to the word from the ARM (in MiB) with a number made from
// its address, reads them all, then the same with the bits inverted. Exit code: 1, or the address of the first
// error | 2 (addresses are multiples of 8). A dot per 16 MiB.
  .globl _start
_start:
  li   s0, 0xF0001000
  li   s1, 0xF0000000
  lwu  s2, 8(s1)
  slli s2, s2, 20
  li   s3, 0x80000000
  add  s2, s2, s3            // end
  li   t0, 0x100000
  add  s3, s3, t0            // start
  li   s4, 0                 // what is added to all bits: 0, then -1
  li   s6, 0x9E3779B97F4A7C15
  li   s7, 0xFFFFFF
  fence
again:
  mv   t0, s3
1: mul  t1, t0, s6
  xor  t1, t1, s4
  sd   t1, 0(t0)
  addi t0, t0, 8
  and  t2, t0, s7
  bnez t2, 2f
  li   t3, '.'
  sb   t3, 0(s0)
2: bne  t0, s2, 1b
  mv   t0, s3
3: ld   t2, 0(t0)
  mul  t1, t0, s6
  xor  t1, t1, s4
  bne  t1, t2, bad
  addi t0, t0, 8
  bne  t0, s2, 3b
  not  s4, s4
  bnez s4, again
  li   t0, -1
bad:
  addi t0, t0, 2             // (-1 + 2 = 1: all good)
  sw   t0, 0(s1)
4: j    4b
