// SPDX-License-Identifier: MIT
// CoreKernel-O2 RISC-V Privileged v1.12 CSR & SoC Physical Memory Map Definitions

`ifndef CORE_CSR_DEFS_SVH
`define CORE_CSR_DEFS_SVH

// ============================================================================
// 1. SoC Physical Memory Map (QEMU riscv32 virt aligned)
// ============================================================================
localparam logic [31:0] SOC_BOOTROM_BASE   = 32'h0000_1000;
localparam logic [31:0] SOC_BOOTROM_END    = 32'h0000_FFFF;
localparam logic [31:0] SOC_RESET_PC       = 32'h0000_1000;

localparam logic [31:0] SOC_CLINT_BASE     = 32'h0200_0000;
localparam logic [31:0] SOC_CLINT_END      = 32'h0200_FFFF;

localparam logic [31:0] SOC_PLIC_BASE      = 32'h0C00_0000;
localparam logic [31:0] SOC_PLIC_END       = 32'h0FFF_FFFF;

localparam logic [31:0] SOC_UART0_BASE     = 32'h1000_0000;
localparam logic [31:0] SOC_UART0_END      = 32'h1000_00FF;

localparam logic [31:0] SOC_APBTIMER_BASE  = 32'h1000_1000;
localparam logic [31:0] SOC_APBTIMER_END   = 32'h1000_1FFF;

localparam logic [31:0] SOC_SYSCON_BASE    = 32'h1000_2000;
localparam logic [31:0] SOC_SYSCON_END     = 32'h1000_2FFF;

localparam logic [31:0] SOC_RAM_BASE       = 32'h8000_0000;
localparam logic [31:0] SOC_RAM_END        = 32'h87FF_FFFF;  // 128 MiB default

// PLIC IRQ assignments
localparam int SOC_IRQ_UART0    = 10;
localparam int SOC_IRQ_APBTIMER = 11;

// ============================================================================
// 2. Machine-Mode CSR Addresses (Privileged Spec v1.12)
// ============================================================================
localparam logic [11:0] CSR_MVENDORID     = 12'hF11;
localparam logic [11:0] CSR_MARCHID       = 12'hF12;
localparam logic [11:0] CSR_MIMPID        = 12'hF13;
localparam logic [11:0] CSR_MHARTID       = 12'hF14;
localparam logic [11:0] CSR_MCONFIGPTR    = 12'hF15;

localparam logic [11:0] CSR_MSTATUS       = 12'h300;
localparam logic [11:0] CSR_MISA          = 12'h301;
localparam logic [11:0] CSR_MEDELEG       = 12'h302;
localparam logic [11:0] CSR_MIDELEG       = 12'h303;
localparam logic [11:0] CSR_MIE           = 12'h304;
localparam logic [11:0] CSR_MTVEC         = 12'h305;
localparam logic [11:0] CSR_MCOUNTEREN    = 12'h306;
localparam logic [11:0] CSR_MENVCFG       = 12'h30A;
localparam logic [11:0] CSR_MSTATUSH      = 12'h310;
localparam logic [11:0] CSR_MENVCFGH      = 12'h31A;

localparam logic [11:0] CSR_MCOUNTINHIBIT = 12'h320;
localparam logic [11:0] CSR_MSCRATCH      = 12'h340;
localparam logic [11:0] CSR_MEPC          = 12'h341;
localparam logic [11:0] CSR_MCAUSE        = 12'h342;
localparam logic [11:0] CSR_MTVAL         = 12'h343;
localparam logic [11:0] CSR_MIP           = 12'h344;

// Minimal PMP CSRs (needed for OpenSBI probe)
localparam logic [11:0] CSR_PMPCFG0       = 12'h3A0;
localparam logic [11:0] CSR_PMPCFG3       = 12'h3A3;
localparam logic [11:0] CSR_PMPADDR0      = 12'h3B0;
localparam logic [11:0] CSR_PMPADDR15     = 12'h3BF;

// Machine Counters
localparam logic [11:0] CSR_MCYCLE        = 12'hB00;
localparam logic [11:0] CSR_MINSTRET      = 12'hB02;
localparam logic [11:0] CSR_MCYCLEH       = 12'hB80;
localparam logic [11:0] CSR_MINSTRETH     = 12'hB82;

// ============================================================================
// 3. Supervisor-Mode CSR Addresses
// ============================================================================
localparam logic [11:0] CSR_SSTATUS       = 12'h100;
localparam logic [11:0] CSR_SIE           = 12'h104;
localparam logic [11:0] CSR_STVEC         = 12'h105;
localparam logic [11:0] CSR_SCOUNTEREN    = 12'h106;
localparam logic [11:0] CSR_SENVCFG       = 12'h10A;
localparam logic [11:0] CSR_SSCRATCH      = 12'h140;
localparam logic [11:0] CSR_SEPC          = 12'h141;
localparam logic [11:0] CSR_SCAUSE        = 12'h142;
localparam logic [11:0] CSR_STVAL         = 12'h143;
localparam logic [11:0] CSR_SIP           = 12'h144;
localparam logic [11:0] CSR_SATP          = 12'h180;

// ============================================================================
// 4. User Read-Only Counters
// ============================================================================
localparam logic [11:0] CSR_CYCLE         = 12'hC00;
localparam logic [11:0] CSR_TIME          = 12'hC01;
localparam logic [11:0] CSR_INSTRET       = 12'hC02;
localparam logic [11:0] CSR_CYCLEH        = 12'hC80;
localparam logic [11:0] CSR_TIMEH         = 12'hC81;
localparam logic [11:0] CSR_INSTRETH      = 12'hC82;

// ============================================================================
// 5. Key Bitfield Masks & Interrupt Causes
// ============================================================================
// mstatus / sstatus bit positions
localparam int MSTATUS_SIE_BIT  = 1;
localparam int MSTATUS_MIE_BIT  = 3;
localparam int MSTATUS_SPIE_BIT = 5;
localparam int MSTATUS_MPIE_BIT = 7;
localparam int MSTATUS_SPP_BIT  = 8;
localparam int MSTATUS_MPP_LO   = 11;
localparam int MSTATUS_MPP_HI   = 12;
localparam int MSTATUS_MPRV_BIT = 17;
localparam int MSTATUS_SUM_BIT  = 18;
localparam int MSTATUS_MXR_BIT  = 19;
localparam int MSTATUS_TVM_BIT  = 20;
localparam int MSTATUS_TW_BIT   = 21;
localparam int MSTATUS_TSR_BIT  = 22;

localparam logic [31:0] SSTATUS_WR_MASK = 32'h000C_0122; // MXR | SUM | SPP | SPIE | SIE
localparam logic [31:0] MSTATUS_WR_MASK = 32'h007E_19AA; // TSR|TW|TVM|MXR|SUM|MPRV|MPP|SPP|MPIE|SPIE|MIE|SIE

// Interrupt bit positions in mip/mie/mideleg
localparam int IRQ_SSI_BIT = 1;
localparam int IRQ_MSI_BIT = 3;
localparam int IRQ_STI_BIT = 5;
localparam int IRQ_MTI_BIT = 7;
localparam int IRQ_SEI_BIT = 9;
localparam int IRQ_MEI_BIT = 11;

localparam logic [31:0] MIP_SW_WR_MASK  = 32'h0000_0222; // SEIP | STIP | SSIP
localparam logic [31:0] MIE_WR_MASK     = 32'h0000_0AAA; // MEIE|SEIE|MTIE|STIE|MSIE|SSIE
localparam logic [31:0] MIDELEG_WR_MASK = 32'h0000_0222; // SEI | STI | SSI

// MISA encoding: RV32 + I + M + A + C + S + U (MXL=1 at [31:30])
localparam logic [31:0] MISA_RV32IMACSU = 32'h4014_1105; // MXL=01 | U(20) | S(18) | M(12) | I(8) | C(2) | A(0)
localparam logic [31:0] MISA_RV32IMASU  = 32'h4014_1101; // Same without C(2)

`endif // CORE_CSR_DEFS_SVH
