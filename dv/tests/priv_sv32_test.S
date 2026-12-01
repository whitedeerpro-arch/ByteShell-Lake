# SPDX-License-Identifier: MIT
# Comprehensive Directed Privileged + Sv32 + RVC Cross-Page + FENCE.I + CLINT Timer Test
# Exercises every tricky Linux/OS architectural corner before full kernel boot:
#   1. Sv32 4 MiB Megapage (L1 leaf PTE) + 4 KiB 2-level page (L0 leaf PTE)
#   2. Software-managed A/D page faults (A=0 read fault, D=0 store fault, trap handler upgrades PTE + SFENCE.VMA)
#   3. Cross-page 32-bit instruction fetch split across 0x...FFE (valid page) and 0x...000 (unmapped page -> mtval = pc+2!)
#   4. FENCE.I self-modifying code (store new instruction to RAM -> FENCE.I -> execute modified instruction!)
#   5. ASID isolation (same VA mapped to two different PAs under ASID=1 vs ASID=2, plus SFENCE.VMA per-ASID)
#   6. M-mode CLINT timer interrupt (mtimecmp = mtime + 40 -> wait -> take MTIP trap -> clear mtimecmp)
#   7. M -> S -> U privilege transitions, S-mode delegated ECALL, SUM=0/1 protection check
# Halts cleanly via SysCon write (0x10002000 = 0x5555) with a0 = 0xCAFE_0007 on full pass!

.section .text.init
.globl _start
_start:
    # Set M-mode trap handler
    la   t0, m_trap_handler
    csrw mtvec, t0

    # Delegate S-mode exceptions: insn page fault (12), load page fault (13), store page fault (15), U-ecall (8)
    li   t0, (1 << 8) | (1 << 12) | (1 << 13) | (1 << 15)
    csrw medeleg, t0
    la   t0, s_trap_handler
    csrw stvec, t0

    # Initialize pass bitmask in s11 (must reach 0x7F = 7 tests)
    li   s11, 0
    la   sp, _stack_top

    # =========================================================================
    # TEST 1: FENCE.I Self-Modifying Code (in M-mode physical RAM)
    # =========================================================================
    la   t0, smc_target
    # Patch `addi a0, zero, 0x11` (0x01100513) -> `addi a0, zero, 0x55` (0x05500513)
    li   t1, 0x05500513
    sw   t1, 0(t0)
    fence.i
    jal  ra, smc_target
    li   t2, 0x55
    bne  a0, t2, test_fail
    ori  s11, s11, 0x01

    # =========================================================================
    # TEST 2: M-mode CLINT Timer Interrupt (MTIP)
    # =========================================================================
    li   s10, 0                 # timer_irq_seen = 0
    li   t0, 0x0200BFF8         # CLINT mtime low
    lw   t1, 0(t0)
    addi t1, t1, 64             # fire in 64 ticks
    li   t2, 0x02004000         # CLINT mtimecmp low
    li   t3, 0
    sw   t3, 4(t2)              # mtimecmp_hi = 0
    sw   t1, 0(t2)              # mtimecmp_lo = mtime + 64
    li   t0, (1 << 7)           # MIE.MTIE
    csrs mie, t0
    csrsi mstatus, 8            # MSTATUS.MIE = 1
wait_timer:
    beqz s10, wait_timer
    csrci mstatus, 8
    li   t0, (1 << 7)
    csrc mie, t0
    ori  s11, s11, 0x02

    # =========================================================================
    # Setup Sv32 Page Tables (ASID 1 root_pt1, ASID 2 root_pt2)
    #   VPN1[0x200] (VA 0x8000_0000..0x803F_FFFF): 4 MiB identity Megapage (R/W/X/U/G/A/D)
    #   VPN1[0x040] (VA 0x1000_0000..0x103F_FFFF): 4 MiB identity Megapage for SysCon/UART (R/W/G/A/D)
    #   VPN1[0x004] (VA 0x0100_0000..0x013F_FFFF): Pointer to l0_pt_asid1 / l0_pt_asid2
    #     - VA 0x0100_0000 (VPN0=0): mapped to data_page_a (ASID1) / data_page_b (ASID2)
    #                                initially A=0, D=0 on ASID1 to test software A/D upgrade!
    #     - VA 0x0100_1000 (VPN0=1): mapped to xpage_code_page (R/X/U/A/D)
    #     - VA 0x0100_2000 (VPN0=2): UNMAPPED (V=0) -> triggers cross-page fetch fault at 0x0100_1FFE!
    # =========================================================================
    la   t0, root_pt1
    la   t1, root_pt2

    # 4 MiB Megapage for 0x8000_0000 (VPN1 = 0x200): PPN = 0x80000 -> (PPN << 10) | DAG_XWRV (0xEF, U=0 for S-mode exec!)
    li   t2, (0x80000 << 10) | 0xEF
    li   t3, 0x200 * 4
    add  t4, t0, t3
    sw   t2, 0(t4)
    add  t4, t1, t3
    sw   t2, 0(t4)

    # 4 MiB Megapage for 0x1000_0000 (VPN1 = 0x040): PPN = 0x10000 -> DAG_WRV (0xE7)
    li   t2, (0x10000 << 10) | 0xE7
    li   t3, 0x040 * 4
    add  t4, t0, t3
    sw   t2, 0(t4)
    add  t4, t1, t3
    sw   t2, 0(t4)

    # Non-leaf L1 PTE for VPN1 = 0x004 -> l0_pt_asid1 / l0_pt_asid2
    la   t2, l0_pt_asid1
    srli t2, t2, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01           # V=1 (pointer)
    sw   t2, (0x004 * 4)(t0)

    la   t2, l0_pt_asid2
    srli t2, t2, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01
    sw   t2, (0x004 * 4)(t1)

    # L0 PTE[0] for ASID1 -> data_page_a with V=1,R=1,W=1,U=1, A=0, D=0 (0x17)!
    la   t5, l0_pt_asid1
    la   t2, data_page_a
    li   t3, 0xAAAA1111
    sw   t3, 0(t2)
    srli t2, t2, 12
    slli t2, t2, 10
    ori  t2, t2, 0x17           # U=1,W=1,R=1,V=1 (A=0, D=0!)
    sw   t2, 0(t5)

    # L0 PTE[1] for ASID1 -> xpage_code_page with V=1,R=1,X=1,U=0,A=1,D=1 (0xCB, S-mode exec!)
    la   t2, xpage_code_page
    # Place a 32-bit `addi a0, zero, 1` (0x00100513) straddling offset 0xFFE..0x1001!
    li   t3, 0x0513
    li   t4, 0xFFE
    add  t4, t2, t4
    sh   t3, 0(t4)              # lower halfword of 32-bit insn at 0x...FFE (bits [1:0]=2'b11 -> 32-bit!)
    srli t2, t2, 12
    slli t2, t2, 10
    ori  t2, t2, 0xCB           # D=1,A=1,U=0,X=1,R=1,V=1 (S-mode exec!)
    sw   t2, 4(t5)
    # L0 PTE[2] = 0 (unmapped!)
    sw   zero, 8(t5)
    # L0 PTE[3] (VA 0x0100_3000) -> u_code_page (U=1, X=1, R=1, A=1, D=1 = 0xDB)
    la   t2, u_code_page
    # Copy 8 words (32 bytes) from u_mode_entry_src to u_code_page
    la   t3, u_mode_entry_src
    li   t4, 8
copy_u_code:
    lw   t6, 0(t3)
    sw   t6, 0(t2)
    addi t3, t3, 4
    addi t2, t2, 4
    addi t4, t4, -1
    bnez t4, copy_u_code
    la   t2, u_code_page
    srli t2, t2, 12
    slli t2, t2, 10
    ori  t2, t2, 0xDB           # U=1, X=1, R=1, A=1, D=1
    sw   t2, 12(t5)

    # L0 PTE[0] for ASID2 -> data_page_b with V=1,R=1,W=1,U=1,A=1,D=1 (0xD7)
    la   t5, l0_pt_asid2
    la   t2, data_page_b
    li   t3, 0xBBBB2222
    sw   t3, 0(t2)
    srli t2, t2, 12
    slli t2, t2, 10
    ori  t2, t2, 0xD7
    sw   t2, 0(t5)

    fence
    fence.i

    # Enter S-mode with Sv32 enabled (ASID=1, root_pt1)
    la   t0, root_pt1
    srli t0, t0, 12
    li   t1, (1 << 31) | (1 << 22) # MODE=Sv32, ASID=1
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma

    # MRET to S-mode (MPP = 01)
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11)
    csrs mstatus, t0
    la   t0, s_mode_entry
    csrw mepc, t0
    mret

# =============================================================================
# S-Mode Entry (running under Sv32 Megapage + 2-level Page Tables!)
# =============================================================================
s_mode_entry:
    # Enable SUM=1 so S-mode can access U-pages for Tests 3/4/5
    li   t0, (1 << 18)
    csrs sstatus, t0

    # TEST 3: Software A/D Page Fault Upgrade!
    # Load from VA 0x0100_0000 -> A=0 triggers Load Page Fault (cause=13);
    # s_trap_handler sets A=1 + sfence.vma + returns to retry -> reads 0xAAAA1111!
    li   s8, 0                  # load_pf_cnt = 0
    li   s9, 0                  # store_pf_cnt = 0
    li   s1, 0x01000000         # callee-saved across trap retry!
    lw   t1, 0(s1)
    li   t2, 0xAAAA1111
    bne  t1, t2, test_fail
    li   t2, 1
    bne  s8, t2, test_fail      # must have taken exactly 1 Load Page Fault!

    # Store to VA 0x0100_0000 -> D=0 triggers Store Page Fault (cause=15);
    # s_trap_handler sets D=1 + sfence.vma + returns to retry -> writes 0xCCCC3333!
    li   s2, 0xCCCC3333         # callee-saved across trap retry!
    sw   s2, 0(s1)
    lw   t1, 0(s1)
    bne  t1, s2, test_fail
    li   t2, 1
    bne  s9, t2, test_fail      # must have taken exactly 1 Store Page Fault!
    ori  s11, s11, 0x04

    # TEST 4: ASID Isolation (ASID=1 vs ASID=2 without global flush!)
    # Switch satp to ASID=2 (root_pt2) WITHOUT sfence.vma -> TLB MUST NOT hit ASID=1 entry!
    la   t0, root_pt2
    srli t0, t0, 12
    li   t1, (1 << 31) | (2 << 22)
    or   t0, t0, t1
    csrw satp, t0
    li   t2, 0x01000000
    lw   t3, 0(t2)
    li   t4, 0xBBBB2222
    bne  t3, t4, test_fail

    # Switch back to ASID=1 -> must still see 0xCCCC3333!
    la   t0, root_pt1
    srli t0, t0, 12
    li   t1, (1 << 31) | (1 << 22)
    or   t0, t0, t1
    csrw satp, t0
    lw   t3, 0(t2)
    li   t4, 0xCCCC3333
    bne  t3, t4, test_fail
    ori  s11, s11, 0x08

    # TEST 5: Cross-Page 32-bit Instruction Fetch Fault (0x0100_1FFE -> 0x0100_2000!)
    # Jump to VA 0x0100_1FFE: low 16 bits are valid (bits[1:0]=11 => 32-bit insn),
    # upper 16 bits lie on unmapped page 0x0100_2000 -> MUST trap with scause=12, sepc=0x0100_1FFE, stval=0x0100_2000!
    li   s7, 0                  # xpage_pf_ok = 0
    la   t0, after_xpage_fault
    mv   s6, t0                 # handler resumes here
    li   t1, 0x01001FFE
    jr   t1
after_xpage_fault:
    li   t2, 1
    bne  s7, t2, test_fail
    ori  s11, s11, 0x10

    # TEST 6: SUM=0 Protection Check (S-mode load from U=1 page must fault!)
    li   t0, (1 << 18)
    csrc sstatus, t0            # SUM = 0
    li   s5, 0                  # sum_pf_ok = 0
    la   s6, after_sum_fault
    li   t0, 0x01000000
    lw   t1, 0(t0)              # MUST fault (scause=13, stval=0x01000000)!
after_sum_fault:
    li   t2, 1
    bne  s5, t2, test_fail
    ori  s11, s11, 0x20

    # TEST 7: S -> U mode transition + U-mode execution (at VA 0x0100_3000) + delegated U-ECALL
    li   t0, (1 << 8)           # SPP = 0 (U-mode)
    csrc sstatus, t0
    li   t0, 0x01003000
    csrw sepc, t0
    sret

.align 4
u_mode_entry_src:
    # Position-independent U-mode stub copied to VA 0x0100_3000:
    # Reads U=1 page 0x0100_0000 -> puts result in a6, a7 = 0x999, ecall!
    li   t0, 0x01000000
    lw   a6, 0(t0)
    li   a7, 0x999
    ecall                       # Delegated to S-mode!
    nop
    nop

after_u_ecall:
    li   t2, 0xCCCC3333
    bne  a6, t2, test_fail
    ori  s11, s11, 0x40
    li   t0, 0x7F
    bne  s11, t0, test_fail

    # ALL 7 DIRECTED TESTS PASSED! Halt via SysCon (mapped via 4 MiB Megapage at 0x1000_2000!)
    li   a0, 0xCAFE0007
    li   t0, 0x10002000
    li   t1, 0x5555
    sw   t1, 0(t0)
halt_pass:
    j    halt_pass

test_fail:
    li   a0, 0xDEAD0000
    or   a0, a0, s11
    li   t0, 0x10002000
    li   t1, 0x3333
    sw   t1, 0(t0)
halt_fail:
    j    halt_fail

# =============================================================================
# S-Mode Trap Handler
# =============================================================================
.align 4
s_trap_handler:
    csrr t0, scause
    csrr t1, stval
    csrr t2, sepc

    # Case 1: U-mode ECALL (scause == 8)
    li   t3, 8
    beq  t0, t3, handle_u_ecall

    # Case 2: Instruction Page Fault (scause == 12) for cross-page test
    li   t3, 12
    beq  t0, t3, handle_insn_pf

    # Case 3: Load Page Fault (scause == 13)
    li   t3, 13
    beq  t0, t3, handle_load_pf

    # Case 4: Store Page Fault (scause == 15)
    li   t3, 15
    beq  t0, t3, handle_store_pf

    j    test_fail

handle_u_ecall:
    li   t3, 0x999
    bne  a7, t3, test_fail
    la   t3, after_u_ecall
    csrw sepc, t3
    # Return to S-mode (set SPP=1)
    li   t3, (1 << 8)
    csrs sstatus, t3
    sret

handle_insn_pf:
    # Verify exact RISC-V Priv v1.12 cross-page semantics: sepc=0x01001FFE, stval=0x01002000!
    li   t3, 0x01001FFE
    bne  t2, t3, test_fail
    li   t3, 0x01002000
    bne  t1, t3, test_fail
    li   s7, 1
    csrw sepc, s6
    sret

handle_load_pf:
    # Check if this is SUM=0 fault (s8 == 1 already)
    bnez s8, handle_sum_pf
    # Upgrade A bit (bit 6) in l0_pt_asid1[0]
    li   t3, 0x01000000
    bne  t1, t3, test_fail
    la   t4, l0_pt_asid1
    lw   t5, 0(t4)
    ori  t5, t5, 0x40           # Set A=1
    sw   t5, 0(t4)
    sfence.vma t1, zero
    addi s8, s8, 1
    sret

handle_sum_pf:
    li   t3, 0x01000000
    bne  t1, t3, test_fail
    li   s5, 1
    csrw sepc, s6
    sret

handle_store_pf:
    li   t3, 0x01000000
    bne  t1, t3, test_fail
    la   t4, l0_pt_asid1
    lw   t5, 0(t4)
    ori  t5, t5, 0x80           # Set D=1
    sw   t5, 0(t4)
    sfence.vma t1, zero
    addi s9, s9, 1
    sret

# =============================================================================
# M-Mode Trap Handler (CLINT Timer IRQ)
# =============================================================================
.align 4
m_trap_handler:
    csrr t0, mcause
    li   t1, 0x80000007         # M-mode timer interrupt
    bne  t0, t1, test_fail
    # Clear MTIP by setting mtimecmp = 0xFFFF_FFFF_FFFF_FFFF
    li   t2, 0x02004000
    li   t3, -1
    sw   t3, 4(t2)
    sw   t3, 0(t2)
    li   s10, 1
    mret

# =============================================================================
# Self-modifying code target
# =============================================================================
.align 4
.option push
.option norvc
smc_target:
    addi a0, zero, 0x11
    ret
.option pop

# =============================================================================
# 4 KiB-Aligned Page Tables & Data Pages
# =============================================================================
.section .data
.balign 4096
root_pt1:
    .space 4096
.balign 4096
root_pt2:
    .space 4096
.balign 4096
l0_pt_asid1:
    .space 4096
.balign 4096
l0_pt_asid2:
    .space 4096
.balign 4096
data_page_a:
    .space 4096
.balign 4096
data_page_b:
    .space 4096
.balign 4096
xpage_code_page:
    .space 4096
.balign 4096
u_code_page:
    .space 4096

.section .bss
.balign 16
    .space 4096
_stack_top:
