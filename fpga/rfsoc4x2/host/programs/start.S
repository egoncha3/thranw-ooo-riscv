// What the processor runs first: hart 0, the device tree's address, and on into the firmware (rv64host.c)
  .globl _start
_start:
  li   a0, 0
  li   a1, 0x82200000
  li   a2, 0
  li   t0, 0x80080000
  jr   t0
