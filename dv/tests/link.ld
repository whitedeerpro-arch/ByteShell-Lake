OUTPUT_ARCH("riscv")
ENTRY(_start)

SECTIONS {
  . = 0x80000000;
  .text : { *(.text.init) *(.text*) }
  . = ALIGN(4096);
  .rodata : { *(.rodata*) }
  . = ALIGN(4096);
  .data : { *(.data*) }
  . = ALIGN(4096);
  .bss : { *(.bss*) }
  . = ALIGN(4096);
  _stack_top = . + 0x4000;
}
