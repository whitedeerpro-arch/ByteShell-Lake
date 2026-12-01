# CoreKernel-O2

**CoreKernel-O2** is a 32-bit, 2-wide Out-of-Order (OoO) RISC-V Linux processor (`RV32IMAC_Zicsr_Zifencei`, `M/S/U`, `Sv32`, no FPU) inspired by **XiangShan (Nanhu / Kunminghu)** and sized for both **FPGA LUT4** and **SkyWater SKY130A (130 nm)** ASIC physical implementation.

## Documentation

- [SPEC.md](docs/SPEC.md) — Architecture specification, benchmark targets, sibling IP audit, Yosys-0.38 RTL subset contract, and M0–M5 roadmap.
- [MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md) — Top-down microarchitectural decomposition: 8/9-stage SKY130A pipeline, 3-stage overriding BPU (`uBTB + FTB + TAGE-SC-L + ITTAGE + RAS`) + 16-FTQ, 2-wide Decode/Rename (`64-PRF`, 4-branch checkpoints), 3 split issue slots (`3×8` IQ), 32-ROB, OoO `8-LQ/8-SQ`, coherent Sv32 MMU/PTW, and VIPT `4KB I$ + 4KB WB D$`.

## Quick Start (Environment & Gates)

```bash
# 1. Check local EDA / simulation / PDK / RISC-V toolchain readiness
make doctor

# 2. (Optional, zero-sudo) Install user-space RISC-V RV32 toolchain + dtc into .tools/
make setup-tools

# 3. Run triple-tool smoke gate (Verilator lint + Yosys 0.38 synth + optional VCS)
make smoke
```

## Directory Layout

```text
core_kernel/
├── config/       # Tool defaults (tools.mk) & git-ignored local overrides (local.mk)
├── docs/         # SPEC, top-down microarchitecture blueprint, ablation reports
├── rtl/
│   ├── inc/      # Shared Yosys-0.38-native .svh definitions & domain interface macros
│   ├── common/   # Verified primitives (skid buffer, sync FIFO, age matrix, arbiter)
│   ├── sram/     # SKY130 OpenRAM 1RW1R (2KB/1KB) behavioral/macro wrappers
│   ├── frontend/ # Block A (BPU + FTQ) & Block B (IFU + VIPT I$ + RVC Aligner + IBuffer)
│   ├── midend/   # Block C (2-wide Decode + Rename/4-Chkpt + Freelist + Dispatch)
│   ├── backend/  # Block C (32-ROB + 64-PRF + 3×8 Split IQ + ALU/BRU/MDU + CSR/RVFI)
│   ├── memblock/ # Block D (8-LQ/8-SQ + STLF + L1 iTLB/dTLB + Fused PTW + WB D$ + AMO)
│   ├── uncore/   # Block E (Burst Xbar + CLINT + PLIC + NS16550A UART + SysCon)
│   └── top/      # core_cpu_top & core_soc_top
├── dv/
│   ├── iss/      # Standalone C++17 RV32IMAC+Sv32 Lockstep Golden ISS
│   ├── unit/     # Standalone subsystem testbenches (bpu, ifu, backend, memblock)
│   ├── verilator/# Full-chip Verilator harness (ELF/DTB/UART/RVFI checker)
│   └── vcs/      # Synopsys VCS + Verdi FSDB harness
├── sw/           # BootROM, core_kernel.dts, OpenSBI + Linux RV32 + BusyBox recipes
├── syn/          # Yosys 0.38 LUT4 & SKY130A synthesis scripts
├── pnr/          # OpenROAD / OpenSTA / Magic / Netgen SKY130A PnR flow
└── scripts/      # Environment doctor & zero-sudo toolchain setup
```
