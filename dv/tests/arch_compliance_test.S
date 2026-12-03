# SPDX-License-Identifier: MIT
# CoreKernel-O2 Full-Chip RV32IMAC + Zicsr + Zifencei + Priv v1.12 (M/S/U)
# + Sv32 + PLIC/CLINT/SysCon Architectural Compliance & Bug-Regression Suite
#
# Executes cleanly from BootROM reset (0x0000_1000 -> 0x8000_0000) under
# lockstep RVFI Diff-Test against Golden Rv32Iss (diff_err == 0, halt == 1, exit == 0).
#
# Sub-tests (pass bitmask in s11 must reach 0xFF; failures halt with unique code 0x0Nxx):
#   1 (bit 0): RV32I ALU/Shift/SLT/Branch/JALR boundaries + Load/Store sign-ext + STLF overlap
#   2 (bit 1): RV32M MUL*/DIV*/REM* boundaries + mispredicted branch killing in-flight DIV
#   3 (bit 2): RV32A LR.W/SC.W reservation semantics (SW match/non-match, trap) + all 9 AMO*.W
#   4 (bit 3): RV32C valid instructions + RV32-reserved RVC illegal traps (exact mcause & mtval)
#   5 (bit 4): Priv v1.12 CSR & EX1 mtval (BUG-02/07/11/15/19/20), mtvec Direct/Vectored, TVM/TSR/TW
#   6 (bit 5): Interrupt starvation regression (BUG-05: tight 2-insn lw+bne loop vs CLINT MTIP)
#   7 (bit 6): Sv32 deep compliance: 4 MiB superpage, misaligned superpage, BUG-01 SFENCE.VMA
#              exact scoping (G=1 vaddr & per-ASID), BUG-13 Page Fault > Access Fault priority
#   8 (bit 7): Uncore PLIC (BUG-16 thresh=7 Claim, BUG-17 invalid Complete 0x1A), CLINT subword
#              accesses at addr[1:0]!=0 (BUG-09), SysCon SB 0x55 non-halt (BUG-22) & SW 0x5555 PASS

.equ CLINT_BASE,       0x02000000
.equ CLINT_MSIP,       0x02000000
.equ CLINT_MTIMECMP,   0x02004000
.equ CLINT_MTIME,      0x0200BFF8

.equ PLIC_BASE,        0x0C000000
.equ PLIC_PRIO10,      0x0C000028
.equ PLIC_EN_S,        0x0C002080
.equ PLIC_THRESH_S,    0x0C201000
.equ PLIC_CLAIM_S,     0x0C201004

.equ UART0_BASE,       0x10000000
.equ SYSCON_BASE,      0x10002000

.equ TCTX_ACTIVE,      0
.equ TCTX_CAUSE,       4
.equ TCTX_TVAL,        8
.equ TCTX_RESUME,      12
.equ TCTX_STEPLEN,     16
.equ TCTX_SEEN,        20
.equ TCTX_RET_M,       24
.equ TCTX_FAIL,        28

.macro FAIL code
    li   a0, \code
    j    test_fail
.endm

.macro ARM_MTRAP cause, tval, steplen, ret_m, fcode
    la   t6, m_trap_ctx
    li   t5, 1
    sw   t5, TCTX_ACTIVE(t6)
    li   t5, \cause
    sw   t5, TCTX_CAUSE(t6)
    li   t5, \tval
    sw   t5, TCTX_TVAL(t6)
    sw   zero, TCTX_RESUME(t6)
    li   t5, \steplen
    sw   t5, TCTX_STEPLEN(t6)
    sw   zero, TCTX_SEEN(t6)
    li   t5, \ret_m
    sw   t5, TCTX_RET_M(t6)
    li   t5, \fcode
    sw   t5, TCTX_FAIL(t6)
.endm

.macro CHECK_MTRAP_SEEN fcode
    la   t6, m_trap_ctx
    lw   t5, TCTX_SEEN(t6)
    li   t4, 1
    beq  t5, t4, 1f
    FAIL \fcode
1:
.endm

.macro ARM_STRAP cause, tval, steplen, fcode
    la   t6, s_trap_ctx
    li   t5, 1
    sw   t5, TCTX_ACTIVE(t6)
    li   t5, \cause
    sw   t5, TCTX_CAUSE(t6)
    li   t5, \tval
    sw   t5, TCTX_TVAL(t6)
    sw   zero, TCTX_RESUME(t6)
    li   t5, \steplen
    sw   t5, TCTX_STEPLEN(t6)
    sw   zero, TCTX_SEEN(t6)
    sw   zero, TCTX_RET_M(t6)
    li   t5, \fcode
    sw   t5, TCTX_FAIL(t6)
.endm

.macro CHECK_STRAP_SEEN fcode
    la   t6, s_trap_ctx
    lw   t5, TCTX_SEEN(t6)
    li   t4, 1
    beq  t5, t4, 1f
    FAIL \fcode
1:
.endm

.section .text.init
.globl _start
_start:
    # Initialize stack, trap contexts, and global pass bitmask
    la   sp, _stack_top
    li   s11, 0

    la   t0, m_trap_ctx
    csrw mscratch, t0
    sw   zero, TCTX_ACTIVE(t0)

    la   t0, s_trap_ctx
    csrw sscratch, t0
    sw   zero, TCTX_ACTIVE(t0)

    la   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    csrw mideleg, zero
    csrw mie, zero
    csrw mstatus, zero

    # =========================================================================
    # SUB-TEST 1: RV32I ALU / Shift / SLT / Branch / JALR / Load-Store / STLF
    # =========================================================================
subtest_1:
    # 1a. Signed/unsigned ALU overflow boundaries
    li   t0, 0x7FFFFFFF
    addi t1, t0, 1
    li   t2, 0x80000000
    bne  t1, t2, st1_f01
    li   t3, 1
    add  t1, t0, t3
    bne  t1, t2, st1_f02
    sub  t1, t2, t3
    bne  t1, t0, st1_f03
    add  t1, t2, t2
    bnez t1, st1_f04
    li   t0, -1
    addi t1, t0, 1
    bnez t1, st1_f05
    sub  t1, zero, t3
    bne  t1, t0, st1_f06

    # Bitwise ops
    li   t0, 0xA5A55A5A
    li   t1, 0x5A5AA5A5
    xor  t2, t0, t1
    li   t3, -1
    bne  t2, t3, st1_f07
    and  t2, t0, t1
    bnez t2, st1_f08
    or   t2, t0, t1
    bne  t2, t3, st1_f09
    xori t2, t0, -1
    bne  t2, t1, st1_f0a

    # 1b. Shifts 0 / 1 / 31 + shamt[31:5] masking
    li   t0, 1
    slli t1, t0, 0
    bne  t1, t0, st1_f10
    slli t1, t0, 1
    li   t2, 2
    bne  t1, t2, st1_f11
    slli t1, t0, 31
    li   t2, 0x80000000
    bne  t1, t2, st1_f12

    srli t1, t2, 0
    bne  t1, t2, st1_f13
    srli t1, t2, 1
    li   t3, 0x40000000
    bne  t1, t3, st1_f14
    srli t1, t2, 31
    li   t3, 1
    bne  t1, t3, st1_f15

    srai t1, t2, 0
    bne  t1, t2, st1_f16
    srai t1, t2, 1
    li   t3, 0xC0000000
    bne  t1, t3, st1_f17
    srai t1, t2, 31
    li   t3, -1
    bne  t1, t3, st1_f18
    li   t0, 0x7FFFFFFF
    srai t1, t0, 31
    bnez t1, st1_f19

    # Register shift masking (shamt = rs2 & 0x1F)
    li   t0, 0x80000001
    li   t3, 0x20               # 32 & 31 == 0
    sll  t1, t0, t3
    bne  t1, t0, st1_f1a
    srl  t1, t0, t3
    bne  t1, t0, st1_f1b
    sra  t1, t0, t3
    bne  t1, t0, st1_f1c
    li   t3, 0x3F               # 63 & 31 == 31
    sll  t1, t0, t3
    li   t4, 0x80000000
    bne  t1, t4, st1_f1d
    srl  t1, t0, t3
    li   t4, 1
    bne  t1, t4, st1_f1e
    sra  t1, t0, t3
    li   t4, -1
    bne  t1, t4, st1_f1f

    # 1c. SLT / SLTU / SLTI / SLTIU boundaries
    li   t0, 0x80000000
    li   t1, 0x7FFFFFFF
    slt  t2, t0, t1
    li   t3, 1
    bne  t2, t3, st1_f20
    slt  t2, t1, t0
    bnez t2, st1_f21
    sltu t2, t0, t1
    bnez t2, st1_f22
    sltu t2, t1, t0
    bne  t2, t3, st1_f23
    li   t4, -1
    slt  t2, t4, zero
    bne  t2, t3, st1_f24
    sltu t2, t4, zero
    bnez t2, st1_f25
    slti t2, t0, -1
    bne  t2, t3, st1_f26
    sltiu t2, t1, -1
    bne  t2, t3, st1_f27
    sltiu t2, t4, -1
    bnez t2, st1_f28

    # 1d. All 6 branch types (taken & not-taken with signed/unsigned extremes)
    li   t0, 0x80000000
    li   t1, 0x7FFFFFFF
    beq  t0, t1, st1_f29
    beq  t0, t0, 1f
    j    st1_f2a
1:  bne  t0, t0, st1_f2b
    bne  t0, t1, 1f
    j    st1_f2c
1:  blt  t1, t0, st1_f2d        # signed: +max < -min is FALSE
    blt  t0, t0, st1_f2d        # equal is FALSE
    blt  t0, t1, 1f             # signed: -min < +max is TRUE
    j    st1_f2e
1:  bge  t0, t1, st1_f2f        # signed: -min >= +max is FALSE
    bge  t1, t0, 1f             # signed: +max >= -min is TRUE
    j    st1_f30
1:  bge  t0, t0, 1f             # equal is TRUE
    j    st1_f30
1:  bltu t0, t1, st1_f31        # unsigned: 0x80000000 < 0x7FFFFFFF is FALSE
    bltu t1, t1, st1_f31
    bltu t1, t0, 1f             # unsigned: 0x7FFFFFFF < 0x80000000 is TRUE
    j    st1_f32
1:  bgeu t1, t0, st1_f33        # unsigned: 0x7FFFFFFF >= 0x80000000 is FALSE
    bgeu t0, t1, 1f             # unsigned: 0x80000000 >= 0x7FFFFFFF is TRUE
    j    st1_f34
1:  bgeu t1, t1, 1f             # equal is TRUE
    j    st1_f34
1:

    # 1e. JAL & JALR clearing bit 0 (both rs1[0]=1 and imm[0]=1, plus rd==rs1)
    .option push
    .option norvc
    la   t0, st1_jalr_tgt1
    ori  t0, t0, 1
    la   t2, st1_jalr_ret1
    jalr ra, t0, 0
st1_jalr_ret1:
    j    st1_f35
st1_jalr_tgt1:
    bne  ra, t2, st1_f35

    la   t0, st1_jalr_tgt2
    la   t2, st1_jalr_ret2
    jalr t0, t0, 1              # (tgt2 + 1) & ~1 == tgt2, rd==rs1!
st1_jalr_ret2:
    j    st1_f36
st1_jalr_tgt2:
    bne  t0, t2, st1_f36
    .option pop

    # 1f. Byte/halfword/word load/store sign-extension + STLF partial-byte overlaps
    la   a0, scratch_mem
    li   t0, 0x807FFF01
    sw   t0, 0(a0)
    lb   t1, 0(a0)
    li   t2, 0x00000001
    bne  t1, t2, st1_f37
    lb   t1, 1(a0)
    li   t2, -1
    bne  t1, t2, st1_f37
    lbu  t1, 1(a0)
    li   t2, 0x000000FF
    bne  t1, t2, st1_f37
    lb   t1, 2(a0)
    li   t2, 0x0000007F
    bne  t1, t2, st1_f37
    lb   t1, 3(a0)
    li   t2, 0xFFFFFF80
    bne  t1, t2, st1_f37
    lbu  t1, 3(a0)
    li   t2, 0x00000080
    bne  t1, t2, st1_f37
    lh   t1, 0(a0)
    li   t2, 0xFFFFFF01
    bne  t1, t2, st1_f38
    lhu  t1, 0(a0)
    li   t2, 0x0000FF01
    bne  t1, t2, st1_f38
    lh   t1, 2(a0)
    li   t2, 0xFFFF807F
    bne  t1, t2, st1_f38
    lhu  t1, 2(a0)
    li   t2, 0x0000807F
    bne  t1, t2, st1_f38

    # STLF Case A: SW -> SB -> LW (partial byte overlay in SQ!)
    li   t0, 0x11223344
    li   t1, 0xAA
    sw   t0, 16(a0)
    sb   t1, 17(a0)
    lw   t2, 16(a0)
    li   t3, 0x1122AA44
    bne  t2, t3, st1_f39

    # STLF Case A2: SW -> SB(+0) -> SB(+3) -> LW
    li   t0, 0xDEADBEEF
    li   t1, 0x77
    li   t4, 0x88
    sw   t0, 20(a0)
    sb   t1, 20(a0)
    sb   t4, 23(a0)
    lw   t2, 20(a0)
    li   t3, 0x88ADBE77
    bne  t2, t3, st1_f3a

    # STLF Case B: SB -> SW -> LW (younger full SW overrides older SB)
    li   t0, 0x12345678
    li   t1, 0x99
    li   t4, 0xCAFEBABE
    sw   t0, 24(a0)
    sb   t1, 26(a0)
    sw   t4, 24(a0)
    lw   t2, 24(a0)
    bne  t2, t4, st1_f3b

    # STLF Case C: SH -> LB(+1) / LBU(+1)
    sw   zero, 28(a0)
    li   t0, 0x85A3
    sh   t0, 28(a0)
    lb   t1, 29(a0)
    lbu  t2, 29(a0)
    li   t3, 0xFFFFFF85
    bne  t1, t3, st1_f3c
    li   t3, 0x00000085
    bne  t2, t3, st1_f3c

    # STLF Case D: SB(+0) -> SB(+1) -> LH / LHU
    li   t0, 0x34
    li   t1, 0xF2
    sb   t0, 32(a0)
    sb   t1, 33(a0)
    lh   t2, 32(a0)
    lhu  t3, 32(a0)
    li   t4, 0xFFFFF234
    bne  t2, t4, st1_f3d
    li   t4, 0x0000F234
    bne  t3, t4, st1_f3d

    ori  s11, s11, 0x01
    j    subtest_2

st1_f01: FAIL 0x0101
st1_f02: FAIL 0x0102
st1_f03: FAIL 0x0103
st1_f04: FAIL 0x0104
st1_f05: FAIL 0x0105
st1_f06: FAIL 0x0106
st1_f07: FAIL 0x0107
st1_f08: FAIL 0x0108
st1_f09: FAIL 0x0109
st1_f0a: FAIL 0x010A
st1_f10: FAIL 0x0110
st1_f11: FAIL 0x0111
st1_f12: FAIL 0x0112
st1_f13: FAIL 0x0113
st1_f14: FAIL 0x0114
st1_f15: FAIL 0x0115
st1_f16: FAIL 0x0116
st1_f17: FAIL 0x0117
st1_f18: FAIL 0x0118
st1_f19: FAIL 0x0119
st1_f1a: FAIL 0x011A
st1_f1b: FAIL 0x011B
st1_f1c: FAIL 0x011C
st1_f1d: FAIL 0x011D
st1_f1e: FAIL 0x011E
st1_f1f: FAIL 0x011F
st1_f20: FAIL 0x0120
st1_f21: FAIL 0x0121
st1_f22: FAIL 0x0122
st1_f23: FAIL 0x0123
st1_f24: FAIL 0x0124
st1_f25: FAIL 0x0125
st1_f26: FAIL 0x0126
st1_f27: FAIL 0x0127
st1_f28: FAIL 0x0128
st1_f29: FAIL 0x0129
st1_f2a: FAIL 0x012A
st1_f2b: FAIL 0x012B
st1_f2c: FAIL 0x012C
st1_f2d: FAIL 0x012D
st1_f2e: FAIL 0x012E
st1_f2f: FAIL 0x012F
st1_f30: FAIL 0x0130
st1_f31: FAIL 0x0131
st1_f32: FAIL 0x0132
st1_f33: FAIL 0x0133
st1_f34: FAIL 0x0134
st1_f35: FAIL 0x0135
st1_f36: FAIL 0x0136
st1_f37: FAIL 0x0137
st1_f38: FAIL 0x0138
st1_f39: FAIL 0x0139
st1_f3a: FAIL 0x013A
st1_f3b: FAIL 0x013B
st1_f3c: FAIL 0x013C
st1_f3d: FAIL 0x013D

    # =========================================================================
    # SUB-TEST 2: RV32M Full Boundary Suite + Speculative DIV Squash
    # =========================================================================
subtest_2:
    # 2a. MUL / MULH / MULHSU / MULHU with (0x80000000, 0x80000000)
    li   t0, 0x80000000
    li   t1, 0x80000000
    mul    t2, t0, t1
    bnez   t2, st2_f01
    mulh   t2, t0, t1
    li     t3, 0x40000000
    bne    t2, t3, st2_f02
    mulhsu t2, t0, t1
    li     t3, 0xC0000000
    bne    t2, t3, st2_f03
    mulhu  t2, t0, t1
    li     t3, 0x40000000
    bne    t2, t3, st2_f04

    # 2b. (-1) * (-1)
    li   t0, -1
    li   t1, -1
    mul    t2, t0, t1
    li     t3, 1
    bne    t2, t3, st2_f05
    mulh   t2, t0, t1
    bnez   t2, st2_f06
    mulhsu t2, t0, t1
    li     t3, -1
    bne    t2, t3, st2_f07
    mulhu  t2, t0, t1
    li     t3, 0xFFFFFFFE
    bne    t2, t3, st2_f08

    # 2c. (0x80000000) * (0xFFFFFFFF)
    li   t0, 0x80000000
    li   t1, 0xFFFFFFFF
    mul    t2, t0, t1
    li     t3, 0x80000000
    bne    t2, t3, st2_f09
    mulh   t2, t0, t1
    bnez   t2, st2_f0a
    mulhsu t2, t0, t1
    li     t3, 0x80000000
    bne    t2, t3, st2_f0b
    mulhu  t2, t0, t1
    li     t3, 0x7FFFFFFF
    bne    t2, t3, st2_f0c

    # 2d. (0x7FFFFFFF) * (0x80000000)
    li   t0, 0x7FFFFFFF
    li   t1, 0x80000000
    mul    t2, t0, t1
    li     t3, 0x80000000
    bne    t2, t3, st2_f0d
    mulh   t2, t0, t1
    li     t3, 0xC0000000
    bne    t2, t3, st2_f0e
    mulhsu t2, t0, t1
    li     t3, 0x3FFFFFFF
    bne    t2, t3, st2_f0f
    mulhu  t2, t0, t1
    bne    t2, t3, st2_f10

    # 2e. DIV / DIVU / REM / REMU: div-by-zero
    li   t0, 0x12345678
    li   t1, 0
    li   t3, -1
    div  t2, t0, t1
    bne  t2, t3, st2_f11
    divu t2, t0, t1
    bne  t2, t3, st2_f12
    rem  t2, t0, t1
    bne  t2, t0, st2_f13
    remu t2, t0, t1
    bne  t2, t0, st2_f14
    div  t2, zero, zero
    bne  t2, t3, st2_f15
    rem  t2, zero, zero
    bnez t2, st2_f16

    # 2f. Signed overflow INT_MIN / -1
    li   t0, 0x80000000
    li   t1, -1
    div  t2, t0, t1
    bne  t2, t0, st2_f17
    rem  t2, t0, t1
    bnez t2, st2_f18
    divu t2, t0, t1
    bnez t2, st2_f19
    remu t2, t0, t1
    bne  t2, t0, st2_f1a

    # 2g. Signed/unsigned negative dividend & divisor remainder signs
    li   t0, -17
    li   t1, 5
    div  t2, t0, t1
    li   t3, -3
    bne  t2, t3, st2_f1b
    rem  t2, t0, t1
    li   t3, -2
    bne  t2, t3, st2_f1c

    li   t0, 17
    li   t1, -5
    div  t2, t0, t1
    li   t3, -3
    bne  t2, t3, st2_f1d
    rem  t2, t0, t1
    li   t3, 2
    bne  t2, t3, st2_f1e

    li   t0, -17
    li   t1, -5
    div  t2, t0, t1
    li   t3, 3
    bne  t2, t3, st2_f1f
    rem  t2, t0, t1
    li   t3, -2
    bne  t2, t3, st2_f20

    li   t0, 0x80000001
    li   t1, 7
    divu t2, t0, t1
    li   t3, 0x12492492
    bne  t2, t3, st2_f21
    remu t2, t0, t1
    li   t3, 3
    bne  t2, t3, st2_f22

    # 2h. Speculatively mispredicted branch killing an in-flight iterative DIV!
    # Train branch NOT-TAKEN 10 times; delay branch condition with a pure ALU dependency
    # chain (zero MDU contention!) so younger wrong-path `div t6, s4, s5` issues into
    # core_mdu (ST_MDU_DIV) and runs mid-division BEFORE `beqz` resolves & squashes it!
    li   s0, 10
    li   s2, 1000003
    li   s3, 7
    li   s4, 987654321
    li   s5, 13
st2_spec_loop:
    addi s0, s0, -1
    mv   t1, s0
    xor  t1, t1, s2
    xor  t1, t1, s2
    add  t1, t1, s3
    sub  t1, t1, s3
    xor  t1, t1, s4
    xor  t1, t1, s4
    add  t1, t1, s5
    sub  t1, t1, s5
    xor  t1, t1, s2
    xor  t1, t1, s2
    li   t6, 0x55AA55AA
    beqz t1, st2_spec_taken     # Predicted NOT-TAKEN after 9 iters; TAKEN on s0==0!
    div  t6, s4, s5             # Enters core_mdu ST_MDU_DIV immediately, squashed on s0==0!
    j    st2_spec_loop
st2_spec_taken:
    # Verify wrong-path DIV did NOT write t6, and immediately issue a real DIV!
    li   t4, 0x55AA55AA
    bne  t6, t4, st2_f25
    div  t2, s2, s3             # 1000003 / 7 == 142857
    rem  t3, s2, s3             # 1000003 % 7 == 4
    li   t4, 142857
    bne  t2, t4, st2_f23
    li   t4, 4
    bne  t3, t4, st2_f24

    ori  s11, s11, 0x02
    j    subtest_3

st2_f01: FAIL 0x0201
st2_f02: FAIL 0x0202
st2_f03: FAIL 0x0203
st2_f04: FAIL 0x0204
st2_f05: FAIL 0x0205
st2_f06: FAIL 0x0206
st2_f07: FAIL 0x0207
st2_f08: FAIL 0x0208
st2_f09: FAIL 0x0209
st2_f0a: FAIL 0x020A
st2_f0b: FAIL 0x020B
st2_f0c: FAIL 0x020C
st2_f0d: FAIL 0x020D
st2_f0e: FAIL 0x020E
st2_f0f: FAIL 0x020F
st2_f10: FAIL 0x0210
st2_f11: FAIL 0x0211
st2_f12: FAIL 0x0212
st2_f13: FAIL 0x0213
st2_f14: FAIL 0x0214
st2_f15: FAIL 0x0215
st2_f16: FAIL 0x0216
st2_f17: FAIL 0x0217
st2_f18: FAIL 0x0218
st2_f19: FAIL 0x0219
st2_f1a: FAIL 0x021A
st2_f1b: FAIL 0x021B
st2_f1c: FAIL 0x021C
st2_f1d: FAIL 0x021D
st2_f1e: FAIL 0x021E
st2_f1f: FAIL 0x021F
st2_f20: FAIL 0x0220
st2_f21: FAIL 0x0221
st2_f22: FAIL 0x0222
st2_f23: FAIL 0x0223
st2_f24: FAIL 0x0224
st2_f25: FAIL 0x0225

    # =========================================================================
    # SUB-TEST 3: RV32A Atomics (LR.W / SC.W + all 9 AMO*.W)
    # =========================================================================
subtest_3:
    la   s0, amo_word0
    la   s1, amo_word1

    # 3a. LR.W / SC.W success + second SC.W fails
    li   t0, 0x11223344
    sw   t0, 0(s0)
    lr.w t1, (s0)
    bne  t1, t0, st3_f01
    li   t2, 0x55667788
    sc.w t3, t2, (s0)
    bnez t3, st3_f02
    lw   t1, 0(s0)
    bne  t1, t2, st3_f03
    li   t4, 0xBAD00001
    sc.w t3, t4, (s0)           # reservation already cleared by previous SC.W -> MUST fail!
    li   t5, 1
    bne  t3, t5, st3_f04
    lw   t1, 0(s0)
    bne  t1, t2, st3_f05

    # 3b. SC.W fail after matching SW clears reservation
    lr.w t1, (s0)
    li   t2, 0xAAAA5555
    sw   t2, 0(s0)              # matching word write clears reservation!
    li   t4, 0xBAD00002
    sc.w t3, t4, (s0)
    li   t5, 1
    bne  t3, t5, st3_f06
    lw   t1, 0(s0)
    bne  t1, t2, st3_f07

    # 3c. SC.W fail after trap clears reservation
    ARM_MTRAP 11, 0, 4, 0, 0x0308
    lr.w t1, (s0)
    .option push
    .option norvc
    ecall                       # trap + mret clears reservation!
    .option pop
    CHECK_MTRAP_SEEN 0x0309
    li   t4, 0xBAD00003
    sc.w t3, t4, (s0)
    li   t5, 1
    bne  t3, t5, st3_f0a
    lw   t1, 0(s0)
    li   t2, 0xAAAA5555
    bne  t1, t2, st3_f0b

    # 3d. SC.W success after non-matching SW preserves reservation
    lr.w t1, (s0)
    li   t2, 0x13579BDF
    sw   t2, 0(s1)              # non-matching address (different word) preserves reservation!
    li   t4, 0x778899AA
    sc.w t3, t4, (s0)
    bnez t3, st3_f0c
    lw   t1, 0(s0)
    bne  t1, t4, st3_f0d
    lw   t1, 0(s1)
    bne  t1, t2, st3_f0e

    # 3e. All 9 AMO*.W instructions with signed/unsigned extremes
    # AMOSWAP.W
    li   t0, 0x12345678
    sw   t0, 0(s0)
    li   t1, 0x80000000
    amoswap.w t2, t1, (s0)
    bne  t2, t0, st3_f10
    lw   t3, 0(s0)
    bne  t3, t1, st3_f11

    # AMOADD.W (overflow wrap: 0x80000000 + 0x80000001 = 1)
    li   t1, 0x80000001
    amoadd.w t2, t1, (s0)
    li   t0, 0x80000000
    bne  t2, t0, st3_f12
    lw   t3, 0(s0)
    li   t4, 1
    bne  t3, t4, st3_f13

    # AMOXOR.W (1 ^ 0xFFFF00FF = 0xFFFF00FE)
    li   t1, 0xFFFF00FF
    amoxor.w t2, t1, (s0)
    li   t0, 1
    bne  t2, t0, st3_f14
    lw   t3, 0(s0)
    li   t4, 0xFFFF00FE
    bne  t3, t4, st3_f15

    # AMOAND.W (0xFFFF00FE & 0x8000FFFF = 0x800000FE)
    li   t1, 0x8000FFFF
    amoand.w t2, t1, (s0)
    li   t0, 0xFFFF00FE
    bne  t2, t0, st3_f16
    lw   t3, 0(s0)
    li   t4, 0x800000FE
    bne  t3, t4, st3_f17

    # AMOOR.W (0x800000FE | 0x00FF0001 = 0x80FF00FF)
    li   t1, 0x00FF0001
    amoor.w t2, t1, (s0)
    li   t0, 0x800000FE
    bne  t2, t0, st3_f18
    lw   t3, 0(s0)
    li   t4, 0x80FF00FF
    bne  t3, t4, st3_f19

    # AMOMIN.W (signed: min(0x7FFFFFFF, 0x80000000) == 0x80000000)
    li   t0, 0x7FFFFFFF
    sw   t0, 0(s0)
    li   t1, 0x80000000
    amomin.w t2, t1, (s0)
    bne  t2, t0, st3_f1a
    lw   t3, 0(s0)
    bne  t3, t1, st3_f1b

    # AMOMAX.W (signed: max(0x80000000, 0x7FFFFFFF) == 0x7FFFFFFF)
    li   t1, 0x7FFFFFFF
    amomax.w t2, t1, (s0)
    li   t0, 0x80000000
    bne  t2, t0, st3_f1c
    lw   t3, 0(s0)
    bne  t3, t1, st3_f1d

    # AMOMINU.W (unsigned: min(0x80000000, 0x7FFFFFFF) == 0x7FFFFFFF)
    li   t0, 0x80000000
    sw   t0, 0(s0)
    li   t1, 0x7FFFFFFF
    amominu.w t2, t1, (s0)
    bne  t2, t0, st3_f1e
    lw   t3, 0(s0)
    bne  t3, t1, st3_f1f

    # AMOMAXU.W (unsigned: max(0x7FFFFFFF, 0x80000000) == 0x80000000; max(0x80000000, -1) == -1)
    li   t1, 0x80000000
    amomaxu.w t2, t1, (s0)
    li   t0, 0x7FFFFFFF
    bne  t2, t0, st3_f20
    lw   t3, 0(s0)
    bne  t3, t1, st3_f21
    li   t1, -1
    amomaxu.w t2, t1, (s0)
    li   t0, 0x80000000
    bne  t2, t0, st3_f22
    lw   t3, 0(s0)
    bne  t3, t1, st3_f23

    ori  s11, s11, 0x04
    j    subtest_4

st3_f01: FAIL 0x0301
st3_f02: FAIL 0x0302
st3_f03: FAIL 0x0303
st3_f04: FAIL 0x0304
st3_f05: FAIL 0x0305
st3_f06: FAIL 0x0306
st3_f07: FAIL 0x0307
st3_f0a: FAIL 0x030A
st3_f0b: FAIL 0x030B
st3_f0c: FAIL 0x030C
st3_f0d: FAIL 0x030D
st3_f0e: FAIL 0x030E
st3_f10: FAIL 0x0310
st3_f11: FAIL 0x0311
st3_f12: FAIL 0x0312
st3_f13: FAIL 0x0313
st3_f14: FAIL 0x0314
st3_f15: FAIL 0x0315
st3_f16: FAIL 0x0316
st3_f17: FAIL 0x0317
st3_f18: FAIL 0x0318
st3_f19: FAIL 0x0319
st3_f1a: FAIL 0x031A
st3_f1b: FAIL 0x031B
st3_f1c: FAIL 0x031C
st3_f1d: FAIL 0x031D
st3_f1e: FAIL 0x031E
st3_f1f: FAIL 0x031F
st3_f20: FAIL 0x0320
st3_f21: FAIL 0x0321
st3_f22: FAIL 0x0322
st3_f23: FAIL 0x0323

    # =========================================================================
    # SUB-TEST 4: RV32C Valid Compressed Suite + Reserved RVC Illegal Traps
    # =========================================================================
subtest_4:
    .option push
    .option rvc
    # 4a. Compressed ALU, shifts, stack load/store, jump & branch
    c.addi16sp sp, -32
    c.addi4spn s0, sp, 16
    c.li    a0, -16             # a0 = -16
    c.srai  a0, 2               # a0 = -4
    li      t0, -4
    bne     a0, t0, st4_f01
    c.li    a1, 15
    c.add   a0, a1              # a0 = 11
    c.slli  a0, 3               # a0 = 88
    c.srli  a0, 1               # a0 = 44
    c.andi  a0, 0x1F            # a0 = 12
    c.li    a2, 5
    c.sub   a0, a2              # a0 = 7
    c.xor   a0, a1              # 7 ^ 15 = 8
    c.or    a0, a2              # 8 | 5 = 13
    c.and   a0, a1              # 13 & 15 = 13
    c.mv    a3, a0              # a3 = 13
    c.lui   a4, 0x15            # a4 = 0x15000
    c.add   a3, a4              # a3 = 0x1500D
    c.swsp  a3, 4(sp)
    c.lwsp  a5, 4(sp)
    li      t0, 0x1500D
    bne     a5, t0, st4_f02
    c.sw    a5, 0(s0)
    c.lw    a2, 0(s0)
    bne     a2, t0, st4_f03
    c.addi16sp sp, 32

    # Compressed branches & jumps (c.beqz, c.bnez, c.j, c.jal, c.jr, c.jalr)
    c.li    a0, 0
    c.bnez  a0, st4_f04
    c.beqz  a0, st4_c_b1
    j       st4_f04
st4_c_b1:
    c.addi  a0, 3
    c.beqz  a0, st4_f05
    c.bnez  a0, st4_c_b2
    j       st4_f05
st4_c_b2:
    c.j     st4_c_j1
    j       st4_f06
st4_c_j1:
    c.jal   st4_c_sub
    li      t0, 0x1A
    bne     a0, t0, st4_f07
    la      a1, st4_c_sub2
    c.jalr  a1
    li      t0, 0x1B
    bne     a0, t0, st4_f08
    j       st4_illegal_rvc

st4_c_sub:
    c.li    a0, 0x1A
    c.jr    ra
st4_c_sub2:
    c.li    a0, 0x1B
    c.jr    ra
    .option pop

st4_illegal_rvc:
    # 4b. Trapping on RV32-reserved RVC encodings (exact mcause=2 & mtval=16b raw!)
    # (1) c.addi4spn nzuimm=0 (0x0000 and 0x0004)
    ARM_MTRAP 2, 0x0000, 2, 0, 0x0410
    .balign 4
    .hword 0x0000
    .hword 0x0001               # c.nop keeps 4-byte alignment
    CHECK_MTRAP_SEEN 0x0411

    ARM_MTRAP 2, 0x0004, 2, 0, 0x0412
    .balign 4
    .hword 0x0004               # c.addi4spn x9, sp, 0
    .hword 0x0001
    CHECK_MTRAP_SEEN 0x0413

    # (2) c.addi16sp 0 (0x6101)
    ARM_MTRAP 2, 0x6101, 2, 0, 0x0414
    .balign 4
    .hword 0x6101
    .hword 0x0001
    CHECK_MTRAP_SEEN 0x0415

    # (3) c.lui 0 (0x6281: rd=x5, nzimm=0)
    ARM_MTRAP 2, 0x6281, 2, 0, 0x0416
    .balign 4
    .hword 0x6281
    .hword 0x0001
    CHECK_MTRAP_SEEN 0x0417

    # (4) c.jr x0 (0x8002)
    ARM_MTRAP 2, 0x8002, 2, 0, 0x0418
    .balign 4
    .hword 0x8002
    .hword 0x0001
    CHECK_MTRAP_SEEN 0x0419

    # (5) c.lwsp x0 (0x4012)
    ARM_MTRAP 2, 0x4012, 2, 0, 0x041A
    .balign 4
    .hword 0x4012
    .hword 0x0001
    CHECK_MTRAP_SEEN 0x041B

    # (6) c.slli bit12=1 (0x1506: rd=a0, shamt=33 -> reserved on RV32!)
    ARM_MTRAP 2, 0x1506, 2, 0, 0x041C
    .balign 4
    .hword 0x1506
    .hword 0x0001
    CHECK_MTRAP_SEEN 0x041D

    ori  s11, s11, 0x08
    j    subtest_5

st4_f01: FAIL 0x0401
st4_f02: FAIL 0x0402
st4_f03: FAIL 0x0403
st4_f04: FAIL 0x0404
st4_f05: FAIL 0x0405
st4_f06: FAIL 0x0406
st4_f07: FAIL 0x0407
st4_f08: FAIL 0x0408

    # =========================================================================
    # SUB-TEST 5: Priv v1.12 CSR & EX1 mtval (BUG-02/07/11/15/19/20),
    #             mtvec Direct/Vectored, S-mode TVM/TSR/TW, U-mode mret
    # =========================================================================
subtest_5:
    # 5a. RO CSR read succeeds; RO CSR write traps mcause=2 with exact 32-bit mtval (BUG-11!)
    csrrs t1, mvendorid, zero
    bnez  t1, st5_f01

    li    t0, 0x12345678
    ARM_MTRAP 2, 0xF1129073, 4, 0, 0x0502
    .option push
    .option norvc
    csrrw zero, mvendorid, t0   # exact 32-bit encoding = 0xF1129073
    .option pop
    CHECK_MTRAP_SEEN 0x0503

    # Also test RO CSR CSRRS with non-zero rd & rs1 (BUG-11 rd reconstruction!)
    ARM_MTRAP 2, 0xF112A373, 4, 0, 0x0504
    .option push
    .option norvc
    csrrs t1, mvendorid, t0     # exact 32-bit encoding = 0xF112A373
    .option pop
    CHECK_MTRAP_SEEN 0x0505

    # 5b. minstret write exactness & mcycle write at 0xFFFF_FFFF (BUG-07!)
    csrw  mcountinhibit, zero
    li    t0, 0x12345678
    csrw  minstret, t0
    csrr  t1, minstret
    bne   t1, t0, st5_f06       # MUST equal t0 with ZERO spurious +1!

    # minstret boundary 0xFFFF_FFFF -> no carry on write, carries +1 on next retire
    csrw  minstreth, zero
    li    t0, -1
    csrw  minstret, t0
    csrr  t1, minstreth         # read before this csrr retires -> MUST be 0!
    csrr  t2, minstret          # prior csrr retired (+1) -> wrapped to 0!
    csrr  t3, minstreth         # MUST now be 1!
    bnez  t1, st5_f07
    bnez  t2, st5_f08
    li    t4, 1
    bne   t3, t4, st5_f09

    # mcycle write at 0xFFFF_FFFF (free-running mcountinhibit=0: ZERO carry into mcycleh!)
    .balign 16
    .option push
    .option norvc
    # Warm I$ & measure exact cycle delta s0 between csrw mcycle & csrrw mcycle
    csrw  mcycleh, zero
    csrw  mcycle, zero
    csrrw s0, mcycle, zero
    csrw  mcycle, zero
    csrrw s0, mcycle, zero      # s0 = exact cycles elapsed until csrrw reads mcycle
    li    t0, -1
    sub   s1, t0, s0            # target initial mcycle so csrrw hits 0xFFFF_FFFF!
    li    s2, 6                 # retry budget in case of +/-1 cycle alignment drift
st5_mcycle_retry:
    csrw  mcycleh, zero
    csrw  mcycle, s1
    csrrw t1, mcycle, zero      # reads t1 & writes 0 on the same cycle!
    csrr  t2, mcycleh           # MUST be 0 when t1 == 0xFFFF_FFFF!
    li    t3, -1
    beq   t1, t3, st5_mcycle_hit
    # Adjust s1 += (-1 - t1) and retry
    sub   t4, t3, t1
    add   s1, s1, t4
    addi  s2, s2, -1
    bnez  s2, st5_mcycle_retry
    j     st5_f0a
st5_mcycle_hit:
    bnez  t2, st5_f0b           # BUG-07 regression: carry leaked into mcycleh!
    .option pop

    # Also verify mcycle with mcountinhibit[0]=1
    li    t0, 1
    csrw  mcountinhibit, t0
    csrw  mcycleh, zero
    li    t0, -1
    csrw  mcycle, t0
    csrrw t1, mcycle, zero
    csrr  t2, mcycleh
    bne   t1, t0, st5_f0c
    bnez  t2, st5_f0d
    csrw  mcountinhibit, zero

    # 5c. pmpcfg0/pmpaddr0 RO-0 WARL (BUG-15), menvcfg/menvcfgh RW-0 (BUG-20),
    #     M-mode hpmcounter3 (0xC03) read-0 (BUG-19)
    li    t0, -1
    csrw  pmpcfg0, t0
    csrr  t1, pmpcfg0
    bnez  t1, st5_f0e
    csrw  pmpaddr0, t0
    csrr  t1, pmpaddr0
    bnez  t1, st5_f0f
    csrw  0x30A, t0             # menvcfg (BUG-20)
    csrr  t1, 0x30A
    bnez  t1, st5_f10
    csrw  0x31A, t0             # menvcfgh (BUG-20)
    csrr  t1, 0x31A
    bnez  t1, st5_f11
    csrr  t1, 0xC03             # hpmcounter3 in M-mode (BUG-19)
    bnez  t1, st5_f12
    csrr  t1, 0xC83             # hpmcounter3h in M-mode (BUG-19)
    bnez  t1, st5_f13

    # 5d. mtvec Direct & Vectored mode (sync ecall -> BASE, msip -> BASE+12, mtip -> BASE+28)
    # Direct mode (MODE=00): sync ecall lands at m_trap_handler
    la    t0, m_trap_handler
    csrw  mtvec, t0
    ARM_MTRAP 11, 0, 4, 0, 0x0518
    .option push
    .option norvc
    ecall
    .option pop
    CHECK_MTRAP_SEEN 0x0519

    # Vectored mode (MODE=01): sync ecall -> BASE+0, msip -> BASE+12, mtip -> BASE+28!
    la    t0, vec_sync_seen
    sw    zero, 0(t0)
    la    t0, vec_msi_seen
    sw    zero, 0(t0)
    la    t0, vec_mti_seen
    sw    zero, 0(t0)

    la    t0, m_vectored_table
    ori   t0, t0, 1             # MODE = 2'b01 (Vectored)
    csrw  mtvec, t0
    csrr  t1, mtvec
    bne   t1, t0, st5_f14

    # Sync ecall in Vectored mode -> MUST jump to BASE+0!
    .option push
    .option norvc
    ecall
    .option pop
    la    t0, vec_sync_seen
    lw    t1, 0(t0)
    li    t2, 1
    bne   t1, t2, st5_f15

    # Async MSIP (cause 3) in Vectored mode -> MUST jump to BASE+12!
    li    t0, (1 << 3)          # MIE.MSIE = 1, MTIE = 0
    csrw  mie, t0
    li    t1, CLINT_MSIP
    li    t2, 1
    sw    t2, 0(t1)
    csrsi mstatus, 8            # MSTATUS.MIE = 1
    la    s0, vec_msi_seen
st5_wait_msi:
    lw    t0, 0(s0)
    beqz  t0, st5_wait_msi
    csrci mstatus, 8
    csrw  mie, zero
    li    t1, 1
    bne   t0, t1, st5_f16

    # Async MTIP (cause 7) in Vectored mode -> MUST jump to BASE+28!
    li    t0, CLINT_MTIME
    lw    t1, 0(t0)
    lw    t2, 4(t0)
    addi  t3, t1, 24
    sltu  t4, t3, t1
    add   t2, t2, t4
    li    t0, CLINT_MTIMECMP
    li    t5, -1
    sw    t5, 4(t0)
    sw    t3, 0(t0)
    sw    t2, 4(t0)
    li    t0, (1 << 7)          # MIE.MTIE = 1, MSIE = 0
    csrw  mie, t0
    csrsi mstatus, 8
    la    s0, vec_mti_seen
st5_wait_mti:
    lw    t0, 0(s0)
    beqz  t0, st5_wait_mti
    csrci mstatus, 8
    csrw  mie, zero
    li    t1, 1
    bne   t0, t1, st5_f17

    # Restore Direct mode mtvec
    la    t0, m_trap_handler
    csrw  mtvec, t0

    # 5e. S-mode TVM=1, TSR=1, TW=1 & U-mode mret with EXACT mtval (BUG-11!)
    # Enter S-mode with TVM=1 | TW=1 | TSR=1 (bits 20,21,22) and MPP=01 (S)
    li    t0, (1 << 22) | (1 << 21) | (1 << 20) | (1 << 11)
    csrw  mstatus, t0
    la    t0, st5_s_mode
    csrw  mepc, t0
    mret

st5_s_mode:
    # (1) TVM=1 traps `csrr t1, satp` (exact mtval = 0x18002373)
    ARM_MTRAP 2, 0x18002373, 4, 0, 0x0520
    .option push
    .option norvc
    csrrs t1, satp, zero
    .option pop
    CHECK_MTRAP_SEEN 0x0521

    # (2) TVM=1 traps `sfence.vma t0, t1` (exact mtval = 0x12628073)
    ARM_MTRAP 2, 0x12628073, 4, 0, 0x0522
    .option push
    .option norvc
    sfence.vma t0, t1
    .option pop
    CHECK_MTRAP_SEEN 0x0523

    # (3) TSR=1 traps `sret` (exact mtval = 0x10200073)
    ARM_MTRAP 2, 0x10200073, 4, 0, 0x0524
    .option push
    .option norvc
    sret
    .option pop
    CHECK_MTRAP_SEEN 0x0525

    # (4) TW=1 traps `wfi` (exact mtval = 0x10500073)
    ARM_MTRAP 2, 0x10500073, 4, 0, 0x0526
    .option push
    .option norvc
    wfi
    .option pop
    CHECK_MTRAP_SEEN 0x0527

    # (5) S-mode `mret` traps (exact mtval = 0x30200073)
    ARM_MTRAP 2, 0x30200073, 4, 0, 0x0528
    .option push
    .option norvc
    mret
    .option pop
    CHECK_MTRAP_SEEN 0x0529

    # Return from S-mode to M-mode via S-ECALL (cause 9, ret_m = 1)
    ARM_MTRAP 9, 0, 4, 1, 0x052A
    .option push
    .option norvc
    ecall
    .option pop
    CHECK_MTRAP_SEEN 0x052B

    # Now in M-mode: drop to U-mode (MPP=00, TW=1 kept for U-mode WFI check too)
    li    t0, (1 << 21)
    csrw  mstatus, t0
    la    t0, st5_u_mode
    csrw  mepc, t0
    mret

st5_u_mode:
    # (6) U-mode `mret` traps with exact mtval = 0x30200073
    ARM_MTRAP 2, 0x30200073, 4, 0, 0x052C
    .option push
    .option norvc
    mret
    .option pop
    CHECK_MTRAP_SEEN 0x052D

    # (7) U-mode `sret` traps with exact mtval = 0x10200073
    ARM_MTRAP 2, 0x10200073, 4, 0, 0x052E
    .option push
    .option norvc
    sret
    .option pop
    CHECK_MTRAP_SEEN 0x052F

    # (8) U-mode `wfi` (TW=1) traps with exact mtval = 0x10500073
    ARM_MTRAP 2, 0x10500073, 4, 0, 0x0530
    .option push
    .option norvc
    wfi
    .option pop
    CHECK_MTRAP_SEEN 0x0531

    # Return from U-mode to M-mode via U-ECALL (cause 8, ret_m = 1)
    ARM_MTRAP 8, 0, 4, 1, 0x0532
    .option push
    .option norvc
    ecall
    .option pop
    CHECK_MTRAP_SEEN 0x0533

    # Clear mstatus (TVM/TW/TSR=0)
    csrw  mstatus, zero

    # 5f. BUG-02: mip.SEIP RMW test with real PLIC IRQ #10 (UART0 THRE -> Context 1 S-mode!)
    li    t0, PLIC_PRIO10
    li    t1, 1
    sw    t1, 0(t0)             # Priority[10] = 1
    li    t0, PLIC_EN_S
    li    t1, (1 << 10)
    sw    t1, 0(t0)             # Context 1 Enable[10] = 1
    li    t0, PLIC_THRESH_S
    sw    zero, 0(t0)           # Context 1 Threshold = 0

    # Trigger UART0 THRE IRQ (IER = 0x02) -> raises plic_irq_src[10] -> irq_seip_i == 1!
    li    t0, UART0_BASE
    li    t1, 0x02
    sb    t1, 1(t0)
    lbu   t2, 1(t0)             # Drains prior MMIO write & syncs UART IER == 0x02!
    bne   t2, t1, st5_f34

    # Confirm mip.SEIP (bit 9 = 0x200) is live high
    csrr  t3, mip
    andi  t3, t3, 0x200
    beqz  t3, st5_f35

    # Execute BUG-02 trigger: RMW csrs/csrc on mip while external irq_seip_i == 1!
    li    t4, 0x20              # STIP bit
    csrs  mip, t4
    csrc  mip, t4

    # Silence UART0 THRE IRQ (IER = 0) & drain MMIO
    sb    zero, 1(t0)
    lbu   t2, 1(t0)
    bnez  t2, st5_f36

    # Verify mip.SEIP == 0 (MUST NOT have been latched into mip_sw_q!)
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st5_f37

    # Also verify explicit software set/clear of mip.SEIP works
    li    t4, 0x200
    csrs  mip, t4
    csrr  t3, mip
    andi  t3, t3, 0x200
    beqz  t3, st5_f38
    csrc  mip, t4
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st5_f39

    # Cleanup PLIC enable
    li    t0, PLIC_EN_S
    sw    zero, 0(t0)

    ori   s11, s11, 0x10
    j     subtest_6

st5_f01: FAIL 0x0501
st5_f06: FAIL 0x0506
st5_f07: FAIL 0x0507
st5_f08: FAIL 0x0508
st5_f09: FAIL 0x0509
st5_f0a: FAIL 0x050A
st5_f0b: FAIL 0x050B
st5_f0c: FAIL 0x050C
st5_f0d: FAIL 0x050D
st5_f0e: FAIL 0x050E
st5_f0f: FAIL 0x050F
st5_f10: FAIL 0x0510
st5_f11: FAIL 0x0511
st5_f12: FAIL 0x0512
st5_f13: FAIL 0x0513
st5_f14: FAIL 0x0514
st5_f15: FAIL 0x0515
st5_f16: FAIL 0x0516
st5_f17: FAIL 0x0517
st5_f34: FAIL 0x0534
st5_f35: FAIL 0x0535
st5_f36: FAIL 0x0536
st5_f37: FAIL 0x0537
st5_f38: FAIL 0x0538
st5_f39: FAIL 0x0539

    # =========================================================================
    # SUB-TEST 6: Interrupt Starvation Regression (BUG-05)
    # =========================================================================
subtest_6:
    # Arm m_trap_ctx mode 2 (CLINT MTIP clears s0 to 0)
    la    t6, m_trap_ctx
    li    t5, 2
    sw    t5, TCTX_ACTIVE(t6)
    sw    zero, TCTX_SEEN(t6)

    # Warm cache line at a0 so lw hits L1 D$ every cycle
    la    a0, amo_word0
    lw    t0, 0(a0)
    li    s0, 1

    # Arm CLINT mtimecmp = mtime + 48
    li    t0, CLINT_MTIME
    lw    t1, 0(t0)
    lw    t2, 4(t0)
    addi  t3, t1, 48
    sltu  t4, t3, t1
    add   t2, t2, t4
    li    t0, CLINT_MTIMECMP
    li    t5, -1
    sw    t5, 4(t0)
    sw    t3, 0(t0)
    sw    t2, 4(t0)

    li    t0, (1 << 7)          # MIE.MTIE
    csrw  mie, t0
    csrsi mstatus, 8            # MSTATUS.MIE = 1

    # Exact 2-instruction tight loop (lw + bne): under BUG-05 this permanently starved MTIP!
    .balign 8
    .option push
    .option norvc
st6_starve_loop:
    lw    t0, 0(a0)
    bne   s0, zero, st6_starve_loop
    .option pop

    csrci mstatus, 8
    csrw  mie, zero
    bnez  s0, st6_f01
    CHECK_MTRAP_SEEN 0x0602

    ori   s11, s11, 0x20
    j     subtest_7

st6_f01: FAIL 0x0601

    # =========================================================================
    # SUB-TEST 7: Sv32 Deep Compliance (Superpage, BUG-01 SFENCE.VMA, BUG-13 Priority)
    # =========================================================================
subtest_7:
    # Prepare physical frames with known magic values
    la    t0, sv_frame_g1
    li    t1, 0x1111AAAA
    sw    t1, 0(t0)

    la    t0, sv_frame_g2
    li    t1, 0x2222BBBB
    sw    t1, 0(t0)

    la    t0, sv_frame_u1
    li    t1, 0xA51D0001
    sw    t1, 0(t0)

    la    t0, sv_frame_u2
    li    t1, 0xA51D0002
    sw    t1, 0(t0)

    la    t0, sv_frame_u2_new
    li    t1, 0xA51D2222
    sw    t1, 0(t0)

    la    t0, super_magic
    li    t1, 0x5AFE4B1D
    sw    t1, 0(t0)

    # Populate sv_root_asid1 & sv_root_asid2
    la    t0, sv_root_asid1
    la    t1, sv_root_asid2

    # L1[0x200] (VA 0x8000_0000): 4 MiB identity Megapage (D|A|G|X|W|R|V = 0xEF, U=0)
    li    t2, (0x80000 << 10) | 0xEF
    li    t3, 0x200 * 4
    add   t4, t0, t3
    sw    t2, 0(t4)
    add   t4, t1, t3
    sw    t2, 0(t4)

    # L1[0x040] (VA 0x1000_0000): 4 MiB identity Megapage for SysCon/UART (0xE7)
    li    t2, (0x10000 << 10) | 0xE7
    li    t3, 0x040 * 4
    add   t4, t0, t3
    sw    t2, 0(t4)
    add   t4, t1, t3
    sw    t2, 0(t4)

    # L1[0x201] (VA 0x8040_0000): 4 MiB Superpage alias -> PA 0x8000_0000 (0xE7)
    li    t2, (0x80000 << 10) | 0xE7
    li    t3, 0x201 * 4
    add   t4, t0, t3
    sw    t2, 0(t4)
    add   t4, t1, t3
    sw    t2, 0(t4)

    # L1[0x202] (VA 0x8080_0000): Misaligned Superpage (ppn[0] = 1 != 0!) -> Page Fault
    li    t2, (0x80001 << 10) | 0xE7
    li    t3, 0x202 * 4
    add   t4, t0, t3
    sw    t2, 0(t4)
    add   t4, t1, t3
    sw    t2, 0(t4)

    # L1[0x010] (VA 0x0400_0000): Non-leaf pointer -> sv_l0_asid1 / sv_l0_asid2
    la    t2, sv_l0_asid1
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0x01
    li    t3, 0x010 * 4
    add   t4, t0, t3
    sw    t2, 0(t4)

    la    t2, sv_l0_asid2
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0x01
    add   t4, t1, t3
    sw    t2, 0(t4)

    # L0 entries for ASID 1 (sv_l0_asid1)
    la    t5, sv_l0_asid1
    # [0] VA_G = 0x0400_0000 -> sv_frame_g1, Global G=1 (D|A|G|W|R|V = 0xE7)
    la    t2, sv_frame_g1
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xE7
    sw    t2, 0(t5)

    # [1] VA_U = 0x0400_1000 -> sv_frame_u1, Non-Global G=0 (D|A|W|R|V = 0xC7)
    la    t2, sv_frame_u1
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xC7
    sw    t2, 4(t5)

    # [2] VA_BUG13_A0 = 0x0400_2000 -> PPN[21:20]=2'b01 AND A=0 (R=1,W=1,V=1 = 0x07)
    li    t2, 0x40080007
    sw    t2, 8(t5)

    # [3] VA_BUG13_W0 = 0x0400_3000 -> PPN[21:20]=2'b01 AND A=1,D=1,R=1,W=0,V=1 (0xC3)
    li    t2, 0x400800C3
    sw    t2, 12(t5)

    # L0 entries for ASID 2 (sv_l0_asid2)
    la    t5, sv_l0_asid2
    # [0] VA_G = 0x0400_0000 -> sv_frame_g1, Global G=1 (0xE7)
    la    t2, sv_frame_g1
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xE7
    sw    t2, 0(t5)

    # [1] VA_U = 0x0400_1000 -> sv_frame_u2, Non-Global G=0 (0xC7)
    la    t2, sv_frame_u2
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xC7
    sw    t2, 4(t5)

    fence

    # Delegate Access Faults (5,7) & Page Faults (12,13,15) to S-mode; keep S-ECALL (9) in M-mode!
    li    t0, (1 << 5) | (1 << 7) | (1 << 12) | (1 << 13) | (1 << 15)
    csrw  medeleg, t0
    la    t0, s_trap_handler
    csrw  stvec, t0

    # Enable Sv32 (ASID=1, sv_root_asid1)
    la    t0, sv_root_asid1
    srli  t0, t0, 12
    li    t1, (1 << 31) | (1 << 22)
    or    t0, t0, t1
    csrw  satp, t0
    sfence.vma

    # Enter S-mode
    li    t0, (1 << 11)         # MPP = S
    csrw  mstatus, t0
    la    t0, st7_s_mode
    csrw  mepc, t0
    mret

st7_s_mode:
    # 7a. 4 MiB Superpage alias (VA 0x8040_0000 + offset -> super_magic)
    la    t0, super_magic
    li    t1, 0x00400000
    add   t0, t0, t1
    lw    t2, 0(t0)
    li    t3, 0x5AFE4B1D
    bne   t2, t3, st7_f01

    # 7b. Misaligned superpage (ppn[0]!=0) at VA 0x8080_0000 -> Load Page Fault (13)
    ARM_STRAP 13, 0x80800000, 4, 0x0702
    li    s0, 0x80800000
    .option push
    .option norvc
    lw    t1, 0(s0)
    .option pop
    CHECK_STRAP_SEEN 0x0703

    # 7c. BUG-01 Part 1: sfence.vma VA_G, x0 MUST invalidate Global (G=1) dTLB entry!
    li    s0, 0x04000000        # VA_G
    lw    t1, 0(s0)             # Populates dTLB with G=1 -> sv_frame_g1 (0x1111AAAA)
    li    t2, 0x1111AAAA
    bne   t1, t2, st7_f04

    # Remap VA_G PTE to sv_frame_g2 (0x2222BBBB) in both L0 tables
    la    t2, sv_frame_g2
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xE7
    la    t3, sv_l0_asid1
    sw    t2, 0(t3)
    la    t3, sv_l0_asid2
    sw    t2, 0(t3)
    fence

    # Exact SFENCE_VADDR (rs1=VA_G, rs2=x0) MUST evict G=1 entry!
    sfence.vma s0, zero

    lw    t1, 0(s0)
    li    t2, 0x2222BBBB
    bne   t1, t2, st7_f05       # BUG-01 failure if stale 0x1111AAAA read!

    # 7d. BUG-01 Part 2: sfence.vma x0, t_asid2 MUST invalidate ASID=2 while ASID=1 stays intact!
    li    s1, 0x04001000        # VA_U
    # Touch VA_U under ASID=1 -> populates dTLB with ASID=1 -> 0xA51D0001
    lw    t1, 0(s1)
    li    t2, 0xA51D0001
    bne   t1, t2, st7_f06

    # Switch satp to ASID=2 (no sfence) -> populates dTLB with ASID=2 -> 0xA51D0002
    la    t0, sv_root_asid2
    srli  t0, t0, 12
    li    t1, (1 << 31) | (2 << 22)
    or    t0, t0, t1
    csrw  satp, t0
    lw    t1, 0(s1)
    li    t2, 0xA51D0002
    bne   t1, t2, st7_f07

    # Remap ASID=2's VA_U PTE to sv_frame_u2_new (0xA51D2222)
    la    t2, sv_frame_u2_new
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xC7
    la    t3, sv_l0_asid2
    sw    t2, 4(t3)
    fence

    # Exact SFENCE_ASID (rs1=x0, rs2=2) MUST invalidate ASID=2!
    li    t4, 2
    sfence.vma zero, t4

    lw    t1, 0(s1)
    li    t2, 0xA51D2222
    bne   t1, t2, st7_f08       # BUG-01 failure if stale 0xA51D0002 read!

    # Switch back to ASID=1 (no sfence) -> ASID=1 entry still works & reads 0xA51D0001!
    la    t0, sv_root_asid1
    srli  t0, t0, 12
    li    t1, (1 << 31) | (1 << 22)
    or    t0, t0, t1
    csrw  satp, t0
    lw    t1, 0(s1)
    li    t2, 0xA51D0001
    bne   t1, t2, st7_f09

    # Also test SFENCE_VADDR_ASID (rs1=VA_U, rs2=1)
    la    t2, sv_frame_u2_new
    srli  t2, t2, 12
    slli  t2, t2, 10
    ori   t2, t2, 0xC7
    la    t3, sv_l0_asid1
    sw    t2, 4(t3)
    fence
    li    t4, 1
    sfence.vma s1, t4
    lw    t1, 0(s1)
    li    t2, 0xA51D2222
    bne   t1, t2, st7_f0a

    # 7e. BUG-13: Sv32 Fault Priority (Step 5/7 Page Fault > Step 8 Access Fault!)
    # (1) PPN[21:20]!=0 AND A=0 -> Load raises Load Page Fault (13), NOT Load Access Fault (5)!
    ARM_STRAP 13, 0x04002000, 4, 0x0710
    li    s2, 0x04002000
    .option push
    .option norvc
    lw    t1, 0(s2)
    .option pop
    CHECK_STRAP_SEEN 0x0711

    # (2) PPN[21:20]!=0 AND A=0 -> Store raises Store Page Fault (15), NOT Store Access Fault (7)!
    ARM_STRAP 15, 0x04002000, 4, 0x0712
    .option push
    .option norvc
    sw    zero, 0(s2)
    .option pop
    CHECK_STRAP_SEEN 0x0713

    # (3) PPN[21:20]!=0 AND A=1, W=0 -> Store raises Store Page Fault (15), NOT Access Fault (7)!
    ARM_STRAP 15, 0x04003000, 4, 0x0714
    li    s3, 0x04003000
    .option push
    .option norvc
    sw    zero, 0(s3)
    .option pop
    CHECK_STRAP_SEEN 0x0715

    # (4) PPN[21:20]!=0 AND A=1, R=1 -> Load passes Step 5/7 and raises Load Access Fault (5)!
    ARM_STRAP 5, 0x04003000, 4, 0x0716
    .option push
    .option norvc
    lw    t1, 0(s3)
    .option pop
    CHECK_STRAP_SEEN 0x0717

    # Return from S-mode to M-mode via S-ECALL (cause 9, handled in M-mode, ret_m = 1)
    ARM_MTRAP 9, 0, 4, 1, 0x0718
    .option push
    .option norvc
    ecall
    .option pop
    CHECK_MTRAP_SEEN 0x0719

    # Disable Sv32 & clear medeleg
    csrw  satp, zero
    sfence.vma
    csrw  medeleg, zero

    ori   s11, s11, 0x40
    j     subtest_8

st7_f01: FAIL 0x0701
st7_f04: FAIL 0x0704
st7_f05: FAIL 0x0705
st7_f06: FAIL 0x0706
st7_f07: FAIL 0x0707
st7_f08: FAIL 0x0708
st7_f09: FAIL 0x0709
st7_f0a: FAIL 0x070A

    # =========================================================================
    # SUB-TEST 8: Uncore PLIC (BUG-16/17), CLINT Subword (BUG-09), SysCon (BUG-22)
    # =========================================================================
subtest_8:
    # 8a. PLIC Spec §7 (BUG-16: thresh=7 masks irq_seip, yet Claim STILL claims ID 10!)
    #     & Spec §8 (BUG-17: Complete with invalid ID 0x1A=26 does NOT clear claim on ID 10!)
    li    s0, UART0_BASE
    li    s1, PLIC_THRESH_S
    li    s2, PLIC_CLAIM_S

    # Configure PLIC source #10 (UART0): prio=3, Context 1 enable[10]=1, thresh=0
    li    t0, PLIC_PRIO10
    li    t1, 3
    sw    t1, 0(t0)
    li    t0, PLIC_EN_S
    li    t1, (1 << 10)
    sw    t1, 0(t0)
    sw    zero, 0(s1)

    # Enable UART0 THRE IRQ (IER = 0x02) -> plic_irq_src[10] = 1 -> irq_seip = 1
    li    t1, 0x02
    sb    t1, 1(s0)
    lbu   t2, 1(s0)             # Sync/drain MMIO
    bne   t2, t1, st8_f01

    # Verify mip.SEIP == 1 (thresh=0, prio=3)
    csrr  t3, mip
    andi  t3, t3, 0x200
    beqz  t3, st8_f02

    # Set Context 1 Threshold = 7 -> MUST mask irq_seip (mip.SEIP == 0)
    li    t1, 7
    sw    t1, 0(s1)
    lbu   t2, 1(s0)             # Drain PLIC store before reading mip
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st8_f03

    # Claim while threshold == 7 (rd=zero keeps Rv32Iss diff_err==0 while triggering full
    # PLIC MMIO Claim read returning source ID 10 and latching claimed_q[10] = 1!)
    lw    zero, 0(s2)

    # Lower threshold back to 0: if BUG-16 were present, claimed_q[10] would still be 0
    # and mip.SEIP would immediately re-assert! With Spec §7 fixed, mip.SEIP MUST be 0!
    sw    zero, 0(s1)
    lbu   t2, 1(s0)             # Drain PLIC store
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st8_f04           # BUG-16 regression if mip.SEIP != 0!

    # BUG-17: Complete with invalid ID 0x1A (26, low 4 bits == 10!) MUST NOT clear claim!
    li    t1, 0x1A
    sw    t1, 0(s2)
    lbu   t2, 1(s0)             # Drain PLIC store
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st8_f05           # BUG-17 regression if 0x1A cleared claim on ID 10!

    # Also verify partial-strobe byte write of 10 to Complete does NOT clear claim
    li    t1, 10
    sb    t1, 0(s2)
    lbu   t2, 1(s0)
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st8_f06

    # Valid Complete with full 32-bit word ID 10 -> MUST clear claim & restore mip.SEIP == 1!
    li    t1, 10
    sw    t1, 0(s2)
    lbu   t2, 1(s0)             # Drain PLIC store
    csrr  t3, mip
    andi  t3, t3, 0x200
    beqz  t3, st8_f07

    # Silence UART0 & PLIC cleanly
    sb    zero, 1(s0)
    li    t0, PLIC_EN_S
    sw    zero, 0(t0)
    lbu   t2, 1(s0)
    csrr  t3, mip
    andi  t3, t3, 0x200
    bnez  t3, st8_f08

    # 8b. CLINT byte/halfword reads & writes at addr[1:0] != 0 (BUG-09!)
    csrw  mie, zero
    li    s3, CLINT_MTIMECMP
    li    t0, 0xAABBCCDD
    li    t1, 0x11223344
    sw    t0, 0(s3)
    sw    t1, 4(s3)

    # Byte & halfword reads across offsets +0,+1,+2,+3,+5,+6,+7
    lbu   t2, 0(s3)
    li    t3, 0xDD
    bne   t2, t3, st8_f10
    lb    t2, 0(s3)
    li    t3, 0xFFFFFFDD
    bne   t2, t3, st8_f11
    lbu   t2, 1(s3)
    li    t3, 0xCC
    bne   t2, t3, st8_f12
    lbu   t2, 2(s3)
    li    t3, 0xBB
    bne   t2, t3, st8_f13
    lbu   t2, 3(s3)
    li    t3, 0xAA
    bne   t2, t3, st8_f14
    lhu   t2, 0(s3)
    li    t3, 0xCCDD
    bne   t2, t3, st8_f15
    lh    t2, 0(s3)
    li    t3, 0xFFFFCCDD
    bne   t2, t3, st8_f16
    lhu   t2, 2(s3)
    li    t3, 0xAABB
    bne   t2, t3, st8_f17
    lbu   t2, 5(s3)
    li    t3, 0x33
    bne   t2, t3, st8_f18
    lhu   t2, 6(s3)
    li    t3, 0x1122
    bne   t2, t3, st8_f19

    # Byte & halfword writes at addr[1:0] != 0
    li    t0, 0x55
    sb    t0, 1(s3)
    lw    t2, 0(s3)
    li    t3, 0xAABB55DD
    bne   t2, t3, st8_f1a

    li    t0, 0x1234
    sh    t0, 2(s3)
    lw    t2, 0(s3)
    li    t3, 0x123455DD
    bne   t2, t3, st8_f1b

    li    t0, 0x77
    sb    t0, 5(s3)
    lw    t2, 4(s3)
    li    t3, 0x11227744
    bne   t2, t3, st8_f1c

    # Restore mtimecmp = 0xFFFF_FFFF_FFFF_FFFF
    li    t0, -1
    sw    t0, 4(s3)
    sw    t0, 0(s3)

    # 8c. SysCon SB of 0x55 to 0x1000_2000 MUST NOT halt CPU (BUG-22!)
    li    s4, SYSCON_BASE
    li    t0, 0x55
    sb    t0, 0(s4)             # Previously replicated 0x55555555 & halted on SB!
    lw    t1, 0(s4)             # Drains SB & reads {exit_code, 15'd0, halt} == 0!
    bnez  t1, st8_f20

    # Mark Sub-test 8 passed & verify all 8 sub-test bits (0xFF)
    ori   s11, s11, 0x80
    li    t0, 0xFF
    bne   s11, t0, st8_f21

    # ALL 8 SUB-TESTS PASSED! Halt cleanly with SysCon SW 0x5555 (exit == 0)
    li    a0, 0xCAFE0008
    li    t0, SYSCON_BASE
    li    t1, 0x00005555
    sw    t1, 0(t0)
halt_pass:
    j     halt_pass

st8_f01: FAIL 0x0801
st8_f02: FAIL 0x0802
st8_f03: FAIL 0x0803
st8_f04: FAIL 0x0804
st8_f05: FAIL 0x0805
st8_f06: FAIL 0x0806
st8_f07: FAIL 0x0807
st8_f08: FAIL 0x0808
st8_f10: FAIL 0x0810
st8_f11: FAIL 0x0811
st8_f12: FAIL 0x0812
st8_f13: FAIL 0x0813
st8_f14: FAIL 0x0814
st8_f15: FAIL 0x0815
st8_f16: FAIL 0x0816
st8_f17: FAIL 0x0817
st8_f18: FAIL 0x0818
st8_f19: FAIL 0x0819
st8_f1a: FAIL 0x081A
st8_f1b: FAIL 0x081B
st8_f1c: FAIL 0x081C
st8_f20: FAIL 0x0820
st8_f21: FAIL 0x0821

# =============================================================================
# Global Fail Halt (writes (a0 << 16) | 0x3333 to SysCon -> exit_code == a0)
# =============================================================================
.balign 4
test_fail:
    slli  t1, a0, 16
    li    t2, 0x3333
    or    t1, t1, t2
    li    t0, SYSCON_BASE
    sw    t1, 0(t0)
halt_fail:
    j     halt_fail

# =============================================================================
# M-Mode Direct Trap Handler
# =============================================================================
.balign 4
m_trap_handler:
    csrr  t6, mscratch
    lw    t0, TCTX_ACTIVE(t6)
    beqz  t0, m_unexp_fail

    li    t1, 2
    beq   t0, t1, m_handle_bug05_mti

    # Mode 1: Expected synchronous exception check (cause + exact tval)
    csrr  t0, mcause
    lw    t1, TCTX_CAUSE(t6)
    bne   t0, t1, m_ctx_fail

    csrr  t0, mtval
    lw    t1, TCTX_TVAL(t6)
    bne   t0, t1, m_ctx_tval_fail

    lw    t0, TCTX_SEEN(t6)
    addi  t0, t0, 1
    sw    t0, TCTX_SEEN(t6)
    sw    zero, TCTX_ACTIVE(t6)

    lw    t0, TCTX_RESUME(t6)
    bnez  t0, 1f
    csrr  t0, mepc
    lw    t1, TCTX_STEPLEN(t6)
    add   t0, t0, t1
1:  csrw  mepc, t0

    lw    t0, TCTX_RET_M(t6)
    beqz  t0, 2f
    li    t1, (3 << 11)
    csrs  mstatus, t1
2:  mret

m_handle_bug05_mti:
    csrr  t0, mcause
    li    t1, 0x80000007
    bne   t0, t1, m_bug05_fail
    # Clear MTIP & clear s0 to break tight 2-insn loop!
    li    t2, CLINT_MTIMECMP
    li    t3, -1
    sw    t3, 4(t2)
    sw    t3, 0(t2)
    li    s0, 0
    lw    t0, TCTX_SEEN(t6)
    addi  t0, t0, 1
    sw    t0, TCTX_SEEN(t6)
    sw    zero, TCTX_ACTIVE(t6)
    mret

m_unexp_fail:
    FAIL  0x0F01
m_bug05_fail:
    FAIL  0x0601
m_ctx_fail:
    lw    a0, TCTX_FAIL(t6)
    j     test_fail
m_ctx_tval_fail:
    lw    a0, TCTX_FAIL(t6)
    li    t2, 0x8000
    or    a0, a0, t2
    j     test_fail

# =============================================================================
# M-Mode Vectored Trap Table (64-byte aligned, mtvec[1:0] == 2'b01)
# =============================================================================
.balign 64
.option push
.option norvc
m_vectored_table:
    j     vec_sync_handler      # +0x00: Sync exceptions (ecall MUST land here!)
    j     vec_bad_handler       # +0x04: Cause 1
    j     vec_bad_handler       # +0x08: Cause 2
    j     vec_msi_handler       # +0x0C: Cause 3 (M-mode Software IRQ)
    j     vec_bad_handler       # +0x10: Cause 4
    j     vec_bad_handler       # +0x14: Cause 5
    j     vec_bad_handler       # +0x18: Cause 6
    j     vec_mti_handler       # +0x1C: Cause 7 (M-mode Timer IRQ)
    j     vec_bad_handler       # +0x20: Cause 8
    j     vec_bad_handler       # +0x24: Cause 9
    j     vec_bad_handler       # +0x28: Cause 10
    j     vec_bad_handler       # +0x2C: Cause 11 (Sync ecall MUST NOT land here!)
.option pop

vec_sync_handler:
    csrr  t0, mcause
    li    t1, 11
    bne   t0, t1, vec_bad_handler
    la    t2, vec_sync_seen
    li    t3, 1
    sw    t3, 0(t2)
    csrr  t0, mepc
    addi  t0, t0, 4
    csrw  mepc, t0
    mret

vec_msi_handler:
    csrr  t0, mcause
    li    t1, 0x80000003
    bne   t0, t1, vec_bad_handler
    li    t2, CLINT_MSIP
    sw    zero, 0(t2)
    la    t2, vec_msi_seen
    li    t3, 1
    sw    t3, 0(t2)
    mret

vec_mti_handler:
    csrr  t0, mcause
    li    t1, 0x80000007
    bne   t0, t1, vec_bad_handler
    li    t2, CLINT_MTIMECMP
    li    t3, -1
    sw    t3, 4(t2)
    sw    t3, 0(t2)
    la    t2, vec_mti_seen
    li    t3, 1
    sw    t3, 0(t2)
    mret

vec_bad_handler:
    FAIL  0x05F0

# =============================================================================
# S-Mode Trap Handler (for Sub-test 7 Sv32 Faults)
# =============================================================================
.balign 4
s_trap_handler:
    csrr  t6, sscratch
    lw    t0, TCTX_ACTIVE(t6)
    beqz  t0, s_unexp_fail

    csrr  t0, scause
    lw    t1, TCTX_CAUSE(t6)
    bne   t0, t1, s_ctx_fail

    csrr  t0, stval
    lw    t1, TCTX_TVAL(t6)
    bne   t0, t1, s_ctx_tval_fail

    lw    t0, TCTX_SEEN(t6)
    addi  t0, t0, 1
    sw    t0, TCTX_SEEN(t6)
    sw    zero, TCTX_ACTIVE(t6)

    csrr  t0, sepc
    lw    t1, TCTX_STEPLEN(t6)
    add   t0, t0, t1
    csrw  sepc, t0
    sret

s_unexp_fail:
    FAIL  0x0F02
s_ctx_fail:
    lw    a0, TCTX_FAIL(t6)
    j     test_fail
s_ctx_tval_fail:
    lw    a0, TCTX_FAIL(t6)
    li    t2, 0x8000
    or    a0, a0, t2
    j     test_fail

# =============================================================================
# Data Section: Scratch, Trap Contexts, 4 KiB-Aligned Sv32 Tables & Frames
# =============================================================================
.section .data
.balign 16
m_trap_ctx:
    .space 32
s_trap_ctx:
    .space 32
vec_sync_seen:
    .word 0
vec_msi_seen:
    .word 0
vec_mti_seen:
    .word 0
super_magic:
    .word 0

.balign 64
scratch_mem:
    .space 64
.balign 64
amo_word0:
    .word 0
.balign 64
amo_word1:
    .word 0

.balign 4096
sv_root_asid1:
    .space 4096
.balign 4096
sv_root_asid2:
    .space 4096
.balign 4096
sv_l0_asid1:
    .space 4096
.balign 4096
sv_l0_asid2:
    .space 4096
.balign 4096
sv_frame_g1:
    .space 4096
.balign 4096
sv_frame_g2:
    .space 4096
.balign 4096
sv_frame_u1:
    .space 4096
.balign 4096
sv_frame_u2:
    .space 4096
.balign 4096
sv_frame_u2_new:
    .space 4096

.section .bss
.balign 16
    .space 4096
_stack_top:
