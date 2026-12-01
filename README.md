# CoreKernel-O2

**CoreKernel-O2** is a 32-bit, **2-Wide Out-of-Order (OoO) RISC-V Linux processor** (`RV32IMAC_Zicsr_Zifencei` + Priv v1.12 `M/S/U` + `Sv32`) inspired by **XiangShan (Nanhu / Kunminghu)** and engineered for **SkyWater SKY130A 130 nm ASIC** (`sky130_fd_sc_hd` + `sky130_sram_macros` OpenRAM 1KB/2KB hard macros).

## Verified v1.0 Milestones

- **Full Real Linux 5.0.0 + OpenSBI v0.5 + BusyBox Shell Boot on RTL**: Retired **55,926,860 instructions** (`148.76M` cycles) from BootROM reset (`0x0000_1000`) through OpenSBI, Sv32 kernel init, and user-space `/init` to `/ #`, executing `uname -a; cat /proc/cpuinfo; ls /` (`Linux busybear 5.0.0 #51 SMP ... riscv32 GNU/Linux`). See [linux5_boot_console.log](results/catalog/linux5_boot_console.log) & [linux5_full_boot.json](results/catalog/linux5_full_boot.json).
- **Triple-Tool RTL Verification**:
  - **Verilator 4.028 (`-Wall`)**: **8,000,000 consecutive Linux 5.0 instructions** lockstep RVFI Diff-Test against Golden C++17 `Rv32Iss` with **`diff_err = 0`** ([difftest_linux_8m.json](results/catalog/difftest_linux_8m.json)); 2-Wide ILP peak **`IPC = 1.9860`** (99.3% of 2.00 ceiling).
  - **Synopsys VCS 2018.09 (4-State X-Prop)**: `iss_smoke`, 7-scenario `priv_sv32_test`, and `ooo_stress` all **PASS (`x_errs = 0`)**.
  - **Quantitative Ablations**: Full RTL BPU (`BPU_PROFILE=1` cuts Linux mispredicts **`-31.1%`**) and Sv32 TLB (`(4,4)` / `(8,16)` gives **`2.79×`** speedup over uncached `(0,0)` where PTW consumes `95.63%` of cycles). See [ablation_report.md](docs/experiments/ablation_report.md) & [ablation_bpu_tlb.png](results/plots/ablation_bpu_tlb.png).
- **SKY130A 130 nm ASIC Physical Implementation**:
  - **Full CPU (`core_cpu_asic_top`, `BPU=1`)**: `257,870` stdcells (`2.081 mm²`, 0 DRC-excluded cells) + **8 OpenRAM macros** (`4×2KB + 4×1KB = 1.901 mm²`) = `3.982 mm²` active silicon; placed & legalized on `3200 × 2400 µm` die (`55%` util, [sky130_cpu_full_layout.png](results/plots/sky130_cpu_full_layout.png)).
  - **Lite CPU (`BPU=0`)**: `189,170` stdcells (`1.548 mm²`) + `4×2KB` OpenRAM (`1.138 mm²`) = `2.686 mm²` ([sky130_cpu_lite_synth-sta.json](results/catalog/sky130_cpu_lite_synth-sta.json)).
  - **I-Cache (`core_icache`, `2×2KB OpenRAM`)**: Post-synth 3-corner ALL MET (`TT 186.3 MHz` / `SS 108.6 MHz` / `FF 192.1 MHz`), OpenROAD `place-grt` completed (`1650 × 950 µm`, [sky130_icache_layout.png](results/plots/sky130_icache_layout.png)).
  - **Execution Slice (`core_mdu`)**: Complete RTL-to-GDSII signoff — **OpenROAD DRT `DRV = 0`**, **Magic `drc(full) = 0`**, **Netgen LVS `MATCH`**, **GDSII generated** ([sky130_exec_slice_full-pnr.json](results/catalog/sky130_exec_slice_full-pnr.json), [sky130_exec_slice_layout.png](results/plots/sky130_exec_slice_layout.png)).

## Documentation Map

| Document | Purpose |
|---|---|
| [docs/status/current.md](docs/status/current.md) | **Authoritative single-source-of-truth** verification & SKY130A PPA ledger |
| [docs/status/open_issues.md](docs/status/open_issues.md) | Issue register (`CK-001`–`CK-012`) & closure evidence |
| [docs/SPEC.md](docs/SPEC.md) | Architecture specification, SKY130A pipeline budgeting, and M0–M5 roadmap |
| [docs/MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md) | Top-down microarchitectural decomposition & frozen interface contracts |
| [docs/experiments/ablation_report.md](docs/experiments/ablation_report.md) | BPU (`uBTB/FTB/TAGE-SC-L/ITTAGE`) & Sv32 TLB (`0/0..8/16`) quantitative ablations |
| [docs/roadmap_v1_1_fmax_fpu_simd.md](docs/roadmap_v1_1_fmax_fpu_simd.md) | v1.1 Fmax uplift (custom `unithd` stdcells/macros) & optional `Zfinx/Zhinx` + Packed-SIMD survey |
| [AGENTS.md](AGENTS.md) | Repo conventions, workspace red lines, and verification gates |

## Quick Start

```bash
# 1. Check local EDA / simulation / PDK / RISC-V toolchain readiness & repo hygiene
make doctor && make hygiene

# 2. (Optional, zero-sudo) Install user-space riscv-none-elf-gcc + dtc + sv2v into .tools/
make setup-tools

# 3. Build full-chip Verilator SoC simulator & run lockstep RVFI Diff-Test
make lint-soc && make build-soc
./build/verilator/soc_default/Vsoc_sim_wrap \
  --elf sw/linux/images/rv32ima_linux_busybox.elf \
  --dtb sw/linux/images/qemu_virt_rv32.dtb \
  --bootrom-reset --difftest --max-insns 1000000

# 4. Run SKY130A ASIC synthesis / 3-corner OpenSTA / OpenROAD P&R
python3 pnr/run_core_pnr.py --target icache --mode place-grt --period-ns 9.5 --die 1650x950
```
