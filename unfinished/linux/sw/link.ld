/* link.ld - shared linker script for all test programs
 * RAM starts at 0x8000_0000 (the core's reset PC).
 * The .tohost section (riscv-tests / arch-test convention) is placed on the
 * SoC's TOHOST MMIO register and is NOLOAD, so it is not part of the image. */
OUTPUT_ARCH("riscv")
ENTRY(_start)

SECTIONS
{
  . = 0x80000000;
  .text.init : { *(.text.init) }
  . = ALIGN(0x1000);
  .text      : { *(.text) *(.text.*) }
  . = ALIGN(0x1000);
  .data      : { *(.data) *(.data.*) *(.sdata) *(.rodata) *(.rodata.*) }
  .bss       : { __bss_start = .; *(.sbss) *(.sbss.*) *(.bss) *(.bss.*) *(COMMON) }
  _end = .;
  .tohost 0xF0000000 (NOLOAD) : { *(.tohost) }
}
