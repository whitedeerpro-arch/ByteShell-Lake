<p align="center">
  <img src="docs/figures/byteshell_banner.svg" alt="ByteShell Lake (白蚬湖 · CoreKernel-O2) Gemini Neon Banner" width="100%"/>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-00F0FF.svg" alt="License: MIT"/></a>
  <img src="https://img.shields.io/badge/ISA-RV32IMAC__Zicsr__Zifencei%20%2B%20Sv32-38A0FF.svg" alt="ISA"/>
  <img src="https://img.shields.io/badge/PDK-SKY130A%20130nm%2012T%20HS-00FFA3.svg" alt="SKY130A"/>
  <img src="https://img.shields.io/badge/Post--GRT-156.9%20MHz%20TT%20%7C%20Hold%20All%20MET-FFD430.svg" alt="Fmax"/>
  <img src="https://img.shields.io/badge/Linux%205.0-0.95s%20Silicon%20Boot%20%2F%208M%20RVFI%200%20Err-C84BFF.svg" alt="Linux 5.0"/>
</p>

# ByteShell Lake（白蚬湖 · `CoreKernel-O2` v1.2）

> **Named after Baixian Lake (白蚬湖, *"White Clam / White Shell Lake"*) in Suzhou Zhouzhuang, China.**  
> Whereas **XiangShan (香山)** names its giant 64-bit out-of-order cores after vast northern lakes (*Yanqihu*, *Nanhu*, *Kunminghu*), **ByteShell Lake** takes its name from a petite Jiangnan freshwater-shell lake (**白蚬湖**) — a playful triple wordplay:
> - **Byte** — compact, nimble **32-bit 2-Wide Out-of-Order** scale (`9.59 mm²` on open-source `SKY130A 130 nm`);
> - **Shell (蚬)** — literally the tiny freshwater *clam shell* (*ByteClam / White-Shell*) cradling a real silicon pearl, echoing **`whitedeerpro-arch`** (*White Deer × White Shell*);
> - **Shell (`/ #`)** — boots **OpenSBI v0.5 + real Linux 5.0.0 + BusyBox** straight to an interactive **`/ #` shell** in **`0.95 seconds`** of real silicon time (`148.76M cycles ÷ 156.94 MHz`).

**ByteShell Lake** (codename `CoreKernel-O2`) is an original, MIT-licensed, 32-bit **2-Wide Out-of-Order (OoO) RISC-V Linux processor** (`RV32IMAC_Zicsr_Zifencei` + Priv v1.12 `M/S/U` + `Sv32`) written from scratch in SystemVerilog for **SkyWater SKY130A 130 nm ASIC** (`sky130_fd_sc_hs` 12-track + `8×` OpenRAM 1KB/2KB hard macros + custom NE `met5` emblem macro).

---

## v1.2 Verified Silicon & Verification Highlights

| Dimension | Authoritative v1.2 (`sky130-o2` Route B Plan C) Metric | Evidence Ledger |
|---|---|---|
| **ISA & Microarchitecture** | `RV32IMAC_Zicsr_Zifencei` + `M/S/U` + `Sv32`; 3-Stage Overriding BPU (`uBTB + FTB + 4×1KB TAGE-SC-L + ITTAGE + RAS`), `16-FTQ`, `4KB VIPT L1 I$/D$`, `2W Rename (4-Chkpt)`, `64-PRF`, `3×8 Split IQ`, `32-ROB`, `8-LQ/8-SQ`, `8I/16D-TLB` + Coherent PTW | [SPEC.md](docs/SPEC.md) · [MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md) |
| **Linux 5.0 Full Boot** | **`55,926,860` retired insns (`148.76M` cycles)** from BootROM (`0x0000_1000`) → OpenSBI v0.5 → Linux 5.0.0 → BusyBox `/ #` (**`0.948 s`** @ `156.94 MHz TT`) | [linux5_boot_console.log](results/catalog/linux5_boot_console.log) · [linux5_full_boot.json](results/catalog/linux5_full_boot.json) |
| **RTL Verification** | **8,000,000 consecutive Linux 5.0 insns** lockstep RVFI Diff-Test **`diff_err = 0`**; Peak 2-Wide ILP **`1.9860 IPC`**; 4-State VCS X-Prop (`iss_smoke`, 7-case `priv_sv32`, `ooo_stress`) **`x_errs = 0`** | [difftest_linux_8m.json](results/catalog/difftest_linux_8m.json) · [current.md](docs/status/current.md) |
| **Quantitative Ablations** | `TAGE-SC-L` **`94.3%` accuracy (`-31.1%` Linux mispredicts)**; `8I/16D` Sv32 TLB **`2.79×` Linux speedup** (`0.24 → 0.66 IPC`, PTW cycles `95.63% → 0.002%`) | [ablation_report.md](docs/experiments/ablation_report.md) |
| **SKY130A Physical Size** | `3250 × 2950 µm` (**`9.59 mm²`**), `245,925` placed stdcells (`6,979` zero-load dead shells purged), **`8× OpenRAM` + `1× NE met5 Logo` (`Magic DRC = 0`)**, `246,478` routed nets | [v1_2_sky130_route_b.json](results/catalog/v1_2_sky130_route_b.json) |
| **3-Corner Timing (Post-Synth)** | **TT `188.5 MHz`** · **SS `107.1 MHz`** · **FF `288.6 MHz`** (12-Track `sky130_fd_sc_hs`) | [v1_2_sky130_route_b.json](results/catalog/v1_2_sky130_route_b.json) |
| **3-Corner Timing (Post-CTS)** | **TT `160.1 MHz`** · **SS `93.4 MHz`** · **FF `240.3 MHz`** · **Hold ALL 3 Corners MET (`TNS = 0`)** | [v1_2_sky130_route_b.json](results/catalog/v1_2_sky130_route_b.json) |
| **3-Corner Timing (Post-GRT)** | **TT `156.94 MHz`** · **SS `92.06 MHz`** · **FF `234.80 MHz`** · **Hold ALL MET** · **`5` total GRT overflow (`0.00018%` of `2.79M` demand, `40.93%` usage)** | [v1_2_sky130_route_b.json](results/catalog/v1_2_sky130_route_b.json) |
| **Full GDSII + LVS Proof** | Execution slice (`core_mdu`) & 4 full-custom `unithd` high-speed cells (`lib/sky130_ck_hs/`) signed off with **OpenROAD DRT `DRV = 0`**, **Magic `drc(full) = 0`**, **Netgen LVS `MATCH`** | [sky130_exec_slice_full-pnr.json](results/catalog/sky130_exec_slice_full-pnr.json) · [custom_cells_sky130.json](results/catalog/custom_cells_sky130.json) |

---

## Real Silicon Layout, Architecture & 3D Visualization Showcase

### 1. Plan C Full-Chip Real Silicon Layout (`245,925` StdCells · `9` Macros · `met1–met5`)
<p align="center">
  <img src="results/plots/sky130_v12_hs_plan_c_logo_layout.png" alt="ByteShell SKY130A 130nm Plan C 9-Macro Silicon Die Shot" width="88%"/>
</p>

### 2. Clean 4-Level Architecture Schematics & Interactive Explorer
Open [docs/figures/corekernel_arch_interactive.html](docs/figures/corekernel_arch_interactive.html) locally for the interactive drill-down explorer, or browse the 4 standalone bright SVGs:
- **Level 0 SoC Overview (3-Hero Pillar Spotlight)**: [arch_l0_soc_top.svg](docs/figures/arch_l0_soc_top.svg)
- **Level 1 2-Wide OoO Pipeline**: [arch_l1_cpu_pipeline.svg](docs/figures/arch_l1_cpu_pipeline.svg)
- **Level 2A 2-Tier Overriding BPU & 4KB VIPT L1 I$**: [arch_l2_frontend_bpu.svg](docs/figures/arch_l2_frontend_bpu.svg)
- **Level 2B OoO Backend & Coherent Sv32 MemBlock**: [arch_l2_backend_memblock.svg](docs/figures/arch_l2_backend_memblock.svg)
- **Dark Presentation Overview**: [arch_presentation_dark.svg](docs/figures/arch_presentation_dark.svg)

<p align="center">
  <img src="docs/figures/arch_l1_cpu_pipeline.svg" alt="ByteShell Level 1 2-Wide Out-of-Order Pipeline" width="96%"/>
</p>

### 3. 139-Second Continuous-Clock 3D Real-Silicon OoO Execution Showcase Pipeline
Reproducible Python renderer ([scripts/render_ooo_3d_video.py](scripts/render_ooo_3d_video.py)) + 1,000-cycle deterministic OoO trace & $C^1$ clock integrator ([scripts/ooo_trace_sim.py](scripts/ooo_trace_sim.py)) + synced felt-piano score synthesizer ([scripts/synth_video_audio.py](scripts/synth_video_audio.py)) — see [docs/video/corekernel_o2_storyboard.md](docs/video/corekernel_o2_storyboard.md):

<p align="center">
  <img src="results/plots/video_ooo_3d_preview_grid.png" alt="ByteShell 139s 3D Real-Silicon OoO Execution 12-Keyframe Preview" width="96%"/>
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

# 3. Build full-chip Verilator SoC simulator & run lockstep RVFI Diff-Test
#    Note: core_uart16550.sv wraps external serial PHY files ../ip/uart/rtls/{uart_tx.v, uart_rx.v}
#    in the multi-repo workspace layout; provide compatible 8N1 UART TX/RX modules for standalone SoC builds.
make lint-soc && make build-soc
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

## License

Released under the **[MIT License](LICENSE)** — 100% original SystemVerilog RTL & tooling (architecturally inspired by public XiangShan / Berkeley BOOM literature; no third-party GPL/MulanPSL source code redistributed).
