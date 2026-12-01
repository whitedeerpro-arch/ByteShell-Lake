.section .text.init
.globl _start
_start:
    la sp, _stack_top

    # 1. RV32I + RVC arithmetic & branch
    li a0, 100
    li a1, 23
    c.add a0, a1          # 123
    c.addi a0, 7          # 130
    li t0, 130
    bne a0, t0, fail

    # 2. RV32M mul / div / rem including corner cases
    li a0, -2147483648    # INT32_MIN
    li a1, -1
    div a2, a0, a1        # must be INT32_MIN
    bne a2, a0, fail
    rem a3, a0, a1        # must be 0
    bnez a3, fail
    li a1, 0
    divu a2, a0, a1       # must be -1
    li t0, -1
    bne a2, t0, fail
    li a0, 70000
    li a1, 70000
    mulh a2, a0, a1       # 4900000000 >> 32 = 1
    li t0, 1
    bne a2, t0, fail

    # 3. RV32A LR/SC + AMOADD
    la t1, scratch_word
    li t2, 10
    sw t2, 0(t1)
    lr.w a0, (t1)
    li t3, 25
    sc.w a1, t3, (t1)     # should succeed -> a1 == 0
    bnez a1, fail
    li t4, 5
    amoadd.w a2, t4, (t1) # old=25, new=30
    li t0, 25
    bne a2, t0, fail
    lw a3, 0(t1)
    li t0, 30
    bne a3, t0, fail

    # 4. Sv32 2-level 4KiB page table + M -> S -> U privilege switch + delegated ECALL
    # L1 PTE[0x200] -> non-leaf pointer to l0_pt (V=1 only)
    la t0, root_pt
    la t1, l0_pt
    srli t2, t1, 12       # l0_pt PPN
    slli t2, t2, 10
    ori t2, t2, 0x01      # V=1 (non-leaf)
    li t3, 0x800          # VPN1=0x200 * 4
    add t4, t0, t3
    sw t2, 0(t4)

    # L0 PTE[0]: VA 0x8000_0000 -> PA 0x8000_0000, S-mode (D|A|X|W|R|V = 0xCF, U=0)
    li t4, 0x200000CF
    sw t4, 0(t1)

    # L0 PTE[1]: VA 0x8000_1000 -> PA 0x8000_1000, U-mode (D|A|U|X|W|R|V = 0xDF, U=1)
    li t4, 0x200004DF
    sw t4, 4(t1)

    # Set satp = (1 << 31) | root_ppn
    srli t2, t0, 12
    li t5, 0x80000000
    or t5, t5, t2
    csrw satp, t5
    sfence.vma

    # Delegate U-mode ECALL (cause 8) to S-mode
    li t0, (1 << 8)
    csrw medeleg, t0
    la t0, m_trap_vec
    csrw mtvec, t0
    la t0, s_trap_vec
    csrw stvec, t0

    # Drop M -> S via mret
    li t0, (1 << 11)      # MPP = S (01)
    csrw mstatus, t0
    la t0, s_entry
    csrw mepc, t0
    mret

s_entry:
    # Now in S-mode on U=0 4KiB page with Sv32 active! Drop S -> U via sret
    li t0, (1 << 8)
    csrc sstatus, t0      # SPP = U (0)
    la t0, u_entry
    csrw sepc, t0
    sret

.align 2
s_trap_vec:
    csrr t0, scause
    li t1, 8
    bne t0, t1, fail
    li t1, 0x1234
    beq a7, t1, s_reply
    # Second ecall from U -> escalate via S-mode ecall to M-mode
    ecall
s_reply:
    li a0, 0x5678
    csrr t0, sepc
    addi t0, t0, 4
    csrw sepc, t0
    sret

.align 2
m_trap_vec:
    csrr t0, mcause
    li t1, 9              # ECALL from S-mode
    bne t0, t1, fail
pass:
    li t0, 0x10002000     # SysCon TestFinisher
    li t1, 0x00005555     # PASS (exit_code = 0)
    sw t1, 0(t0)
1:  j 1b

fail:
    li t0, 0x10002000
    li t1, 0x00013333     # FAIL (exit_code = 1)
    sw t1, 0(t0)
2:  j 2b

# Put U-mode code on its own 4KiB page (0x8000_1000) with U=1!
.align 12
u_entry:
    li a7, 0x1234
    ecall                  # Traps to s_trap_vec (delegated!)
    li t0, 0x5678
    bne a0, t0, fail_u
    li a7, 0x9999
    ecall
fail_u:
    li a7, 0xDEAD
    ecall

.section .data
.align 4
scratch_word:
    .word 0
.align 12
root_pt:
    .space 4096
.align 12
l0_pt:
    .space 4096
