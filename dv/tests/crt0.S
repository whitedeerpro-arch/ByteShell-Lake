.section .text.init
.globl _start
_start:
    # Zero callee-saved registers so 4-state silicon/VCS simulation sees zero X-prop on stack save/restore
    li s0, 0
    li s1, 0
    li s2, 0
    li s3, 0
    li s4, 0
    li s5, 0
    li s6, 0
    li s7, 0
    li s8, 0
    li s9, 0
    li s10, 0
    li s11, 0
    la sp, _stack_top
    call main
    # Exit via SysCon TestFinisher: a0==0 -> PASS (0x5555), else FAIL ((a0<<16)|0x3333)
    li t0, 0x10002000
    beqz a0, 1f
    slli t1, a0, 16
    li   t2, 0x3333
    or   t1, t1, t2
    sw   t1, 0(t0)
    j 2f
1:
    li   t1, 0x00005555
    sw   t1, 0(t0)
2:
    j 2b
