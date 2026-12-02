<p align="center">
  <img src="docs/figures/byteshell_banner.svg" alt="ByteShell Lake Gemini Neon Banner" width="100%"/>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-00F0FF.svg" alt="License: MIT"/></a>
  <img src="https://img.shields.io/badge/ISA-RV32IMAC__Zicsr__Zifencei%20%2B%20Sv32-38A0FF.svg" alt="ISA"/>
  <img src="https://img.shields.io/badge/PDK-SKY130A%20130nm%2012T%20HS%20%2B%20CK12-00FFA3.svg" alt="SKY130A"/>
  <img src="https://img.shields.io/badge/Post--GRT-165.6%20MHz%20TT%20%7C%20160MHz%20%2B210ps%20MET-FFD430.svg" alt="Fmax"/>
  <img src="https://img.shields.io/badge/Linux%205.0-0.90s%20Silicon%20Boot%20%2F%208M%20RVFI%200%20Err-C84BFF.svg" alt="Linux 5.0"/>
</p>

# ByteShell Lake (`v1.2.1`)

> *A nimble, byte-sized 32-bit Out-of-Order RISC-V core — compact as a freshwater shell, fast enough to boot real Linux 5.0 straight into `/ #` in **0.90 seconds** on `9.59 mm²` of open-source 130 nm silicon, backed by full-custom 12-track cells, timing-safe 8-SRAM MBIST + JTAG DFT, and full Power / IR-Drop / EM / Antenna signoff.*

**ByteShell Lake** is an original, MIT-licensed, 32-bit **2-Wide Out-of-Order (OoO) RISC-V Linux processor** (`RV32IMAC_Zicsr_Zifencei` + Priv v1.12 `M/S/U` + `Sv32`) written from scratch in SystemVerilog for **SkyWater SKY130A 130 nm ASIC** (`sky130_fd_sc_hs` 12-track + surgical `sky130_ck12_hs` custom fast cells + `8×` OpenRAM 1KB/2KB hard macros + custom NE `met5` emblem macro).

---

## v1.2.1 Verified Silicon, DFT & Physical Signoff Highlights

| Dimension | Authoritative v1.2.1 (`SKY130A` Route B Plan C) Metric | Evidence Ledger |
|---|---|---|
| **ISA & Microarchitecture** | `RV32IMAC_Zicsr_Zifencei` + `M/S/U` + `Sv32`; 3-Stage Overriding BPU (`uBTB + FTB + 4×1KB TAGE-SC-L + ITTAGE + RAS`), `16-FTQ`, `4KB VIPT L1 I$/D$`, `2W Rename (4-Chkpt)`, `64-PRF`, `3×8 Split IQ`, `32-ROB`, `8-LQ/8-SQ`, `8I/16D-TLB` + Coherent PTW | [SPEC.md](docs/SPEC.md) · [MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md) |
| **Linux 5.0 Full Boot** | **`55,926,860` retired insns (`148.76M` cycles)** from BootROM (`0x0000_1000`) → OpenSBI v0.5 → Linux 5.0.0 → BusyBox `/ #` (**`0.899 s`** @ `165.56 MHz TT`) | [linux5_boot_console.log](results/catalog/linux5_boot_console.log) · [linux5_full_boot.json](results/catalog/linux5_full_boot.json) |
| **RTL Verification** | **8,000,000 consecutive Linux 5.0 insns** lockstep RVFI Diff-Test **`diff_err = 0`**; Peak 2-Wide ILP **`1.9860 IPC`**; 4-State VCS X-Prop (`iss_smoke`, 7-case `priv_sv32`, `ooo_stress`) **`x_errs = 0`** | [difftest_linux_8m.json](results/catalog/difftest_linux_8m.json) · [current.md](docs/status/current.md) |
| **DFT (MBIST + JTAG)** | Parallel 8-SRAM **March C- (10N) + `wmask0` + P0W/P1R disturb** (`10,756` cyc = `67.2 µs` @ 160 MHz) + **IEEE 1149.1 JTAG TAP** (`IDCODE=0x0120B511`, async CDC); **`0.94%` area**, **`0` comb gates on OpenRAM `dout`**, `6/6` fault tests PASS, 100% cycle-identical Linux 1M Diff-Test | [dft_mbist_jtag_verification.json](results/catalog/dft_mbist_jtag_verification.json) |
| **SKY130A Physical Size** | `3250 × 2950 µm` (**`9.59 mm²`**), `245,941` placed stdcells (`807` surgical `sky130_ck12_hs` = `0.33%`, `0` DRC-excl), **`8× OpenRAM` + `1× NE met5 Logo` (`Magic DRC = 0`)**, `246,494` routed nets | [v1_2_sky130_route_b.json](results/catalog/v1_2_sky130_route_b.json) |
| **3-Corner Post-GRT Timing** | **Pure `hs` (`04e`)**: **TT `161.95 MHz`** (`160 MHz +75 ps MET`), **SS `94.45 MHz`**, **FF `241.35 MHz`** · **With `0.33%` `ck12_hs` (`04h`, cold-verified)**: **TT `165.56 MHz`** (**`160 MHz +210 ps MET, TNS=0`**, raw 32b **`5.30 Gbps`**), **SS `95.78 MHz`**, **FF `244.97 MHz`**, **Hold ALL 3 Corners MET (`TNS=0`)**, `5` GRT overflow (`40.97%` usage) | [v1_2_sky130_route_b.json](results/catalog/v1_2_sky130_route_b.json) |
| **Custom 12T Cell Pack** | 4 full-custom `SITE unit (0.48×3.33 µm)` cells (`lib/sky130_ck12_hs/`: `buf_16`, `dfxtp_fast`, `dfrtp_fast`, `dfstp_fast`, **`2.22×–2.70×` faster** via `ngspice 47` 3-corner PEX NLDM + `internal_power`); **Magic `drc(full)=0`**, abutment DRC=`0`, **Netgen LVS=`MATCH`**, Yosys SAT=`PASS`, mixed 12T PnR `DRV=0 / Ant=0 / DRC=0 / LVS=MATCH` | [custom_cells_ck12_sky130.json](results/catalog/custom_cells_ck12_sky130.json) |
| **Power, IR Drop, EM & Antenna** | **`906 / 1,052 / 1,343 mW`** @ `160 MHz TT (act=0.08/0.12/0.20, incl. 60.1 mW 8× OpenRAM)`; **Flip-Chip C4 IR**: `66.5 mV (3.70% PASS)`; **Wire-Bond 22-Pad Hardened PDN**: **`48.2 mV (2.68% PASS, -77.5%)`**; **246k-net Antenna Audit**: `4,149` risk nets → `0` (`0.138%` die `diode_2`) + real 12T DRT block proof (`3→0` Ant / `0 DRV` / `0 Magic DRC` / `LVS MATCH`) | [v1_2_signoff_power_ir_antenna.json](results/catalog/v1_2_signoff_power_ir_antenna.json) |

---

## Real Silicon Layout, Physical Signoff, Architecture & 3D Showcase

### 1. Plan C Full-Chip Real Silicon Layout (`245,941` StdCells · `9` Macros · `met1–met5`)
<p align="center">
  <img src="results/plots/sky130_v12_hs_plan_c_logo_layout.png" alt="ByteShell Lake SKY130A 130nm Plan C 9-Macro Silicon Die Shot" width="88%"/>
</p>

### 2. Full-Chip Power, Static IR Drop / EM (Flip-Chip vs Wire-Bond Hardening) & Antenna Signoff
<p align="center">
  <img src="results/plots/sky130_v12_signoff_power_ir_antenna.png" alt="ByteShell Lake Full-Chip 6-Panel Power, IR-Drop, EM and Antenna Signoff" width="96%"/>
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

### 4. 139-Second Continuous-Clock 3D Real-Silicon OoO Execution Showcase Pipeline
Reproducible Python renderer ([scripts/render_ooo_3d_video.py](scripts/render_ooo_3d_video.py)) + 1,000-cycle deterministic OoO trace & $C^1$ clock integrator ([scripts/ooo_trace_sim.py](scripts/ooo_trace_sim.py)) + synced felt-piano score synthesizer ([scripts/synth_video_audio.py](scripts/synth_video_audio.py)) — see [docs/video/corekernel_o2_storyboard.md](docs/video/corekernel_o2_storyboard.md):

<p align="center">
  <img src="results/plots/video_ooo_3d_preview_grid.png" alt="ByteShell Lake 139s 3D Real-Silicon OoO Execution 12-Keyframe Preview" width="96%"/>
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
| [docs/video/corekernel_o2_storyboard.md](docs/video/corekernel_o2_storyboard.md) | 139s continuous-clock 3D showcase storyboard & cue sheet |
| [AGENTS.md](AGENTS.md) | Engineering conventions, triple-tool gates, and workspace rules |

---

## Quick Start

```bash
# 1. Check local EDA / simulation / PDK / RISC-V toolchain readiness & repo hygiene
make doctor && make hygiene

# 2. (Optional, zero-sudo) Install user-space riscv-none-elf-gcc + dtc + sv2v
make setup-tools

# 3. Build full-chip Verilator SoC simulator, run DFT (8-SRAM MBIST + JTAG) & lockstep RVFI Diff-Test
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

# 6. Render 12-keyframe preview or full 139s 1080p 3D silicon showcase + synced score
python3 scripts/render_ooo_3d_video.py --preview-only
python3 scripts/synth_video_audio.py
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
