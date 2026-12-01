.section .text.init
.globl _bootrom_start
_bootrom_start:
    csrr a0, mhartid
    auipc a1, 0
    addi a1, a1, 0x3c      # Points to embedded DTB at 0x0000_1040 (offset +0x40)
    li   t0, 0x80000000    # OpenSBI / bare-metal entry in Main RAM
    jr   t0
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
