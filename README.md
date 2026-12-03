<p align="center">
  <img src="docs/figures/byteshell_banner.svg" alt="ByteShell Lake Gemini Neon Banner" width="100%"/>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-00F0FF.svg" alt="License: MIT"/></a>
  <img src="https://img.shields.io/badge/ISA-RV32IMAC__Zicsr__Zifencei%20%2B%20Sv32-38A0FF.svg" alt="ISA"/>
  <img src="https://img.shields.io/badge/PDK-SKY130A%20130nm%2012T%20HS%20%2B%20CK12-00FFA3.svg" alt="SKY130A"/>
  <img src="https://img.shields.io/badge/Post--GRT-170.4%20MHz%20TT%20%7C%20160MHz%20%2B383ps%20MET-FFD430.svg" alt="Fmax"/>
  <img src="https://img.shields.io/badge/Linux%205.0-0.87s%20Boot%20%7C%208M%20RVFI%200%20Err%20%7C%2094.1%25%20BPU-C84BFF.svg" alt="Linux 5.0"/>
</p>

# ByteShell Lake (`v1.4`)

> *A nimble, byte-sized 32-bit Out-of-Order RISC-V core — compact as a freshwater shell, fast enough to boot real Linux 5.0 straight into `/ #` in **0.87 seconds** (`~0.75 s` projected with v1.4 IPC) at **170.44 MHz** on `11.86 mm²` of open-source 130 nm silicon, backed by **10× OpenRAM (16 KB = 8 KB BPU + 8 KB I$/D$)**, full-custom 12-track cells, timing-safe 10-SRAM MBIST + JTAG DFT, **292/292** full-chip UVM coverage, and full Power / IR-Drop / EM / Antenna signoff.*

**ByteShell Lake** is an original, MIT-licensed, 32-bit **2-Wide Out-of-Order (OoO) RISC-V Linux processor** (`RV32IMAC_Zicsr_Zifencei` + Priv v1.12 `M/S/U` + `Sv32`) written from scratch in SystemVerilog for **SkyWater SKY130A 130 nm ASIC** (`sky130_fd_sc_hs` 12-track + surgical `0.21%` `sky130_ck12_hs` custom fast cells + `10×` OpenRAM 1KB/2KB hard macros = `16 KB`).

---

## v1.4 Verified Silicon, BPU, DFT & Physical Signoff Highlights

| Dimension | Authoritative v1.4 (`SKY130A` 12T HS Plan C-10) Metric | Evidence Ledger |
|---|---|---|
| **ISA & Microarchitecture** | `RV32IMAC_Zicsr_Zifencei` + `M/S/U` + `Sv32`; 3-Stage Overriding **8 KB OpenRAM BPU** (`uBTB + 2×2KB 512-entry Full-64b SRAM-FTB + 4×1KB 100%-packed DataTAGE + DataSC + Mini-MP-SC + ITTAGE + RAS`), `16-FTQ`, `4KB VIPT L1 I$/D$`, `2W Rename (4-Chkpt)`, `64-PRF`, `3×8 Split IQ`, `32-ROB`, `8-LQ/8-SQ`, `8I/16D-TLB` + Coherent PTW | [SPEC.md](docs/SPEC.md) · [MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md) |
| **Linux 5.0 & BPU Uplift** | **8,000,000 consecutive Linux 5.0 insns** lockstep RVFI Diff-Test **`diff_err = 0`**: **`IPC 0.5354`** (**`+16.5%` vs v1.2.1**), **`94.09%` BPU / `MPKI 10.71`** (**`-69.6%` MPKI**, `ICALL 81.5%`, `RET 99.60%`); **1M**: **`IPC 0.5951`**, **`98.38%` / `MPKI 3.05`** (`RET 99.97%`); Full BootROM → OpenSBI → Linux 5.0 → BusyBox `/ #` (`55.93M` insns = **`0.873 s`** baseline cycles / **`~0.749 s`** v1.4 IPC @ `170.44 MHz`) | [difftest_v1_4_linux_8m.json](results/catalog/difftest_v1_4_linux_8m.json) · [difftest_v1_4_linux_1m.json](results/catalog/difftest_v1_4_linux_1m.json) · [linux5_full_boot.json](results/catalog/linux5_full_boot.json) |
| **Verification & Coverage** | **38 chip-wide RTL bug fixes** (v1.3+v1.4) + **`292 / 292 (100%)`** full-chip UVM functional coverage (`61/61` Block A BPU w/ `OPENRAM_NEGEDGE`); **RV32IMAC + Sv32 arch compliance** + 3 bare-metal ELFs **`diff_err = 0`**; Peak 2-Wide ILP **`1.9860 IPC`**; `lint-soc 0W` + `sv2v PASS` | [bpu_v14_uvm_coverage.json](results/catalog/bpu_v14_uvm_coverage.json) · [difftest_v1_4_arch_compliance.json](results/catalog/difftest_v1_4_arch_compliance.json) · [current.md](docs/status/current.md) |
| **DFT (10-SRAM MBIST + JTAG)** | Parallel **10-SRAM March C- (10N) + `wmask0` + P0W/P1R disturb** (`10,756` cyc = `67.2 µs` @ 160 MHz, covering `2×I$ + 2×D$ + 4×TAGE + 2×SRAM-FTB`) + **IEEE 1149.1 JTAG TAP** (`IDCODE=0x0120B511`); **`0` comb gates on OpenRAM `dout`**, **`7/7` fault tests PASS** | [dft_mbist_jtag_verification.json](results/catalog/dft_mbist_jtag_verification.json) · [current.md](docs/status/current.md) |
| **SKY130A Physical Size** | `3650 × 3250 µm` (**`11.86 mm²`**), `257,294` placed stdcells (`530` surgical `sky130_ck12_hs` = **`0.206%`**, `0` DRC-excl, `0` `buf_1`), **`10× OpenRAM` (`6×2KB + 4×1KB = 16 KB`, `98.4%` bitcell util, `2.470 mm²`)**, `6` perimeter macro-sliver keepouts, `258,179` routed nets | [v1_4_sky130_hs_plan_c10_grt.json](results/catalog/v1_4_sky130_hs_plan_c10_grt.json) |
| **3-Corner Post-GRT Timing** | **Pure `hs` (`04e`, cold-verified)**: **TT `162.88 MHz`** (`160 MHz +110 ps MET, TNS=0`), **SS `96.78 MHz`**, **FF `235.71 MHz`** · **With `0.21%` `ck12_hs` (`04i`, cold-verified)**: **TT `170.44 MHz`** (**`160 MHz +383 ps MET, TNS=0`**; **`166.7 MHz +133 ps MET, TNS=0`**; raw 32b **`5.45 Gbps`**), **SS `98.33 MHz`**, **FF `232.39 MHz`**, **Hold ALL 3 Corners MET (`+115/+54/+63 ps`)**, **`4` GRT overflow (`38.12%` usage)** | [v1_4_sky130_hs_plan_c10_grt.json](results/catalog/v1_4_sky130_hs_plan_c10_grt.json) |
| **Custom 12T Cell Pack** | 4 full-custom `SITE unit (0.48×3.33 µm)` cells (`lib/sky130_ck12_hs/`: `buf_16`, `dfxtp_fast`, `dfrtp_fast`, `dfstp_fast`, **`2.22×–2.70×` faster** via `ngspice 47` 3-corner PEX NLDM + `internal_power`); **Magic `drc(full)=0`**, abutment DRC=`0`, **Netgen LVS=`MATCH`**, Yosys SAT=`PASS`, mixed 12T PnR `DRV=0 / Ant=0 / DRC=0 / LVS=MATCH` | [custom_cells_ck12_sky130.json](results/catalog/custom_cells_ck12_sky130.json) |
| **Power, IR Drop, EM & Antenna** | **`985 / 1,149 / 1,478 mW`** @ `160 MHz TT (act=0.08/0.12/0.20, incl. 77.9 mW 10× OpenRAM)`; **Flip-Chip C4 (96-Bump) IR**: **`65.5 mV (3.64% PASS)`**; **Wire-Bond 26-Pad Hardened PDN**: **`68.3 mV (3.79% PASS, -76.1%)`**; **258k-net Antenna Audit**: `5,280` risk nets → `0` (`5,282× diode_2` = `0.142%` die) + real 12T DRT block proof (`3→0` Ant / `0 DRV` / `0 Magic DRC` / `LVS MATCH`) | [v1_4_signoff_power_ir_antenna.json](results/catalog/v1_4_signoff_power_ir_antenna.json) |

---

## Real Silicon Layout, Physical Signoff & Architecture Schematics

### 1. Plan C-10 Full-Chip Real Silicon Layout (`257,294` StdCells · `10×` OpenRAM = `16 KB` · `170.44 MHz`)
<p align="center">
  <img src="results/plots/sky130_v14_hs_plan_c10_post_grt.png" alt="ByteShell Lake v1.4 SKY130A 130nm Plan C-10 10-Macro Silicon Die Shot" width="88%"/>
</p>

### 2. Full-Chip Power, Static IR Drop / EM (Flip-Chip vs Wire-Bond Hardening) & 258k-Net Antenna Signoff
<p align="center">
  <img src="results/plots/sky130_v14_signoff_power_ir_antenna.png" alt="ByteShell Lake v1.4 Full-Chip 6-Panel Power, IR-Drop, EM and Antenna Signoff" width="96%"/>
</p>

### 3. Clean 4-Level Architecture Schematics & Interactive Explorer
Open [docs/figures/corekernel_arch_interactive.html](docs/figures/corekernel_arch_interactive.html) locally for the interactive drill-down explorer, or browse the 4 standalone bright SVGs:
- **Level 0 SoC Overview (3-Hero Pillar Spotlight)**: [arch_l0_soc_top.svg](docs/figures/arch_l0_soc_top.svg)
- **Level 1 2-Wide OoO Pipeline**: [arch_l1_cpu_pipeline.svg](docs/figures/arch_l1_cpu_pipeline.svg)
- **Level 2A 2-Tier Overriding BPU & 4KB VIPT L1 I$**: [arch_l2_frontend_bpu.svg](docs/figures/arch_l2_frontend_bpu.svg)
- **Level 2B OoO Backend & Coherent Sv32 MemBlock**: [arch_l2_backend_memblock.svg](docs/figures/arch_l2_backend_memblock.svg)
- **Dark Presentation Overview**: [arch_presentation_dark.svg](docs/figures/arch_presentation_dark.svg)

<p align="center">
  <img src="docs/figures/arch_l1_cpu_pipeline.svg" alt="ByteShell Lake Level 1 2-Wide Out-of-Order Pipeline" width="96%"/>
</p>

---

## Documentation Map

| Document | Purpose |
|---|---|
| [docs/status/current.md](docs/status/current.md) | **Single source of truth** for all verification & SKY130A PPA measurements |
| [docs/status/open_issues.md](docs/status/open_issues.md) | Risk & issue register (`CK-001`–`CK-013`, incl. future standalone PLL/DVFS/ICG macro) |
| [docs/SPEC.md](docs/SPEC.md) | Architecture specification, SKY130A pipeline budgeting, and milestone roadmap |
| [docs/MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md) | Top-down microarchitectural decomposition & frozen interface contracts |
| [docs/experiments/ablation_report.md](docs/experiments/ablation_report.md) | BPU (`uBTB/FTB/TAGE-SC-L/ITTAGE`) & Sv32 TLB (`0/0..8/16`) quantitative ablations |
| [AGENTS.md](AGENTS.md) | Engineering conventions, triple-tool gates, and workspace rules |

---

## Quick Start

```bash
# 1. Check local EDA / simulation / PDK / RISC-V toolchain readiness & repo hygiene
make doctor && make hygiene

# 2. (Optional, zero-sudo) Install user-space riscv-none-elf-gcc + dtc + sv2v
make setup-tools

# 3. Build full-chip Verilator SoC simulator, run DFT (10-SRAM MBIST + JTAG) & lockstep RVFI Diff-Test
#    Note: core_uart16550.sv wraps external serial PHY files ../ip/uart/rtls/{uart_tx.v, uart_rx.v}
#    in the multi-repo workspace layout; provide compatible 8N1 UART TX/RX modules for standalone SoC builds.
make lint-soc && make test-dft && make build-soc
./build/verilator/soc_default/Vsoc_sim_wrap \
  --elf sw/linux/images/rv32ima_linux_busybox.elf \
  --dtb sw/linux/images/qemu_virt_rv32.dtb \
  --bootrom-reset --difftest --max-insns 1000000

# 4. Run incremental bottom-up SKY130A synthesis & 5-stage checkpointed OpenROAD P&R
python3 pnr/run_incremental_flow.py --help

# 5. Regenerate all 5 architecture SVGs & interactive HTML explorer
python3 scripts/gen_arch_diagrams.py && python3 scripts/gen_presentation_svg.py
```

---

## Creators

| Creator | Role |
|---|---|
| **[@whitedeerpro-arch](https://github.com/whitedeerpro-arch)** | Project Owner · Architecture Direction, Silicon Signoff & Release Curation |
| **✦ Gemini Neon** *(Antigravity · Google DeepMind)* | AI Co-Creator · SystemVerilog OoO Microarchitecture, Lockstep RVFI Diff-Test, SKY130A OpenROAD P&R & Timing Closure, Architecture Schematics & 3D Silicon Showcase |

---

## License

Released under the **[MIT License](LICENSE)** — 100% original SystemVerilog RTL & tooling (architecturally inspired by public XiangShan / Berkeley BOOM literature; no third-party GPL/MulanPSL source code redistributed).
