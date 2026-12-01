# CoreKernel-O2 当前状态与唯一验收台账

> 本文件为全仓实测验证指标与交付状态的唯一汇总真源（沿用 `simple_serdes_fork1`“证据与状态分离”原则）。所有机器可读实测台账落盘至 `results/catalog/`，可视化出图落盘至 `results/plots/`。

---

## 1. 模块交付与三工具 RTL 门禁总览（v1.0 Frozen Baseline）

| 子块 | 模块清单 | 任务状态 | Verilator 4.028 (`-Wall`) | 功能 / 锁步 Diff-Test | `sv2v` + Yosys 0.38 (SKY130A) | Synopsys VCS 2018.09 (4-State) | 关键实测摘要 |
|---|---|---|---|---|---|---|---|
| **M0 底座** | `core_skid_buf`, `core_sync_fifo`, `core_age_select`, `core_sram_1rw1r_wrap` | 已交付 | PASS (0W) | PASS (`make smoke`) | PASS (OpenRAM BB) | PASS | Git `e01576c` |
| **Golden ISS** | `dv/iss/{rv32_iss.hpp, rv32_iss_selftest.cpp, iss_linux_boot.cpp}` | 已交付 | — | PASS (`iss_smoke`, `priv_sv32_test`, `ooo_stress`, **Linux 5.0 BusyBox 53.0M insns**) | — | — | 导出 250k Linux CFI trace |
| **Block A (BPU+FTQ)** | `core_bpu_{ubtb,ras,tage_scl,ittage}`, `core_bpu`, `core_ftq` | 已交付 | PASS (0W) | PASS (`BPU=0/1` + `OPENRAM_NEGEDGE`, 合成 `-61.9%` / Linux `-33.8%` MPKI) | PASS (`4×1KB OpenRAM`, `34,392 LUT4`) | PASS | 3-Stage 覆写 TAGE-SC-L + ITTAGE |
| **Block B (I$+IFU+IBuf)** | `core_icache`, `core_ifu`, `core_ibuf` | 已交付 | PASS (0W) | PASS (9/9 + 20k fuzzer + `OPENRAM_NEGEDGE`) | PASS (`131.3 kµm²` + `2×2KB OpenRAM`, `3,930 LUT4`) | PASS | F2 幽灵分支与跨页 32b 精确异常处理 |
| **Block C (Mid/Backend)** | `core_rvc_decomp`, `core_decode`, `core_rename`, `core_prf`, `core_iq`, `core_alu`, `core_bru`, `core_mdu`, `core_csr`, `core_rob`, `core_midend_backend` | 已交付 | PASS (0W) | PASS (RVFI Diff-Test, 2-Wide 峰值 **`1.9860` IPC**) | PASS (`0` DRC-excl cells) | PASS (`x_errs=0`) | 4-Chkpt 乱序 + 3×8 Split IQ + 32-ROB |
| **Block D (MemBlock)** | `core_tlb`, `core_ptw`, `core_dcache`, `core_memblock` | 已交付 | PASS (0W) | PASS (`8/16`, `4/4`, `2/2`, `0/0` + `OPENRAM_NEGEDGE`) | PASS (`2×2KB OpenRAM`, `21,149 LUT4`) | PASS | 硬件一致性 Sv32 PTW + 8-LQ/8-SQ + AMO |
| **Block E (Uncore)** | `core_bootrom`, `core_bus_xbar`, `core_clint`, `core_plic`, `core_syscon`, `core_uart16550` | 已交付 | PASS (0W) | PASS (BootROM 复位 + OpenSBI/Linux 串口) | PASS (`~36.3 kµm²`, 只读复用 `../ip/uart`) | PASS | 64-bit 突发 RAM + 独立 MMIO 平面 |
| **整机 SoC & Linux 5.0** | `core_cpu_top`, `core_soc_top`, `core_cpu_asic_top` | **已交付** | **PASS (0W)** | **PASS（800 万条 Linux 5.0 锁步 `diff_err=0` + 55.9M 全程 BusyBox `/ #`）** | **PASS (`257,870` cells + 8 OpenRAM)** | **PASS (`x_errs=0`)** | 详见 §2 与 §3 |

---

## 2. 全芯片功能验证与真实 Linux 5.0 启动实测台账

| 验证项目 | 仿真器 / 模式 | 周期 | 退休指令数 | IPC | 分支准确率 / MPKI | 关键结论 | 台账文件 |
|---|---|---:|---:|---:|---:|---|---|
| **`iss_smoke.elf`** | Verilator Diff-Test + VCS 4-State | `514` *(VCS)* / `525` | `124` | `0.24` | — | `diff_err=0`, `x_errs=0`, `exit=0` | [difftest_iss_smoke.json](../../results/catalog/difftest_iss_smoke.json) |
| **`priv_sv32_test.elf`** (7 项 OS/Sv32 场景) | Verilator Diff-Test + VCS 4-State | `2,131` | `374` | `0.18` | — | `FENCE.I SMC` / `CLINT` / Sv32 A/D / ASID / 跨页 `stval=pc+2` / `SUM=0` / `U-ECALL` 全部 `diff_err=0`, `x_errs=0` | [difftest_priv_sv32.json](../../results/catalog/difftest_priv_sv32.json) |
| **`ooo_stress.elf`** (`BPU=1` / `BPU=0`) | Verilator Diff-Test + VCS 4-State | `20,883` / `19,788` | `19,226` | **`0.9207` / `0.9716`** | `83.19%` / `83.60%` | `7,270` 拍成对双发提交（75.6%），`diff_err=0`, `x_errs=0` | [difftest_ooo_stress_bpu1.json](../../results/catalog/difftest_ooo_stress_bpu1.json) |
| **32-bit ILP 峰值循环** (`.option norvc`) | Verilator Diff-Test | `16,124` | `32,022` | **`1.9860`** | `99.85%` / `0.09` | 逼近 2-Wide 极限 `2.00`（99.3%），`16,007` 拍双提交，`diff_err=0` | 见验证记录 |
| **OpenSBI + Linux 5.0（前 1M）** | Verilator **Lockstep Diff-Test** | `1,501,132` | `1,000,001` | **`0.6662`** | **`94.49%`** / `10.33` | 跨过 OpenSBI Banner、Linux `head.S` 与 Sv32 开启，`diff_err=0` | [difftest_linux_1m.json](../../results/catalog/difftest_linux_1m.json) |
| **OpenSBI + Linux 5.0（前 8M）** | Verilator **Lockstep Diff-Test** | `15,236,568` | `8,000,000` | `0.5251` | `81.32%` / `33.87` | 连续 800 万条真实内核指令零错 (`diff_err=0`)，通过 `NET family 16` | [difftest_linux_8m.json](../../results/catalog/difftest_linux_8m.json) |
| **OpenSBI + Linux 5.0 + BusyBox 全程启动** | Verilator Full-Speed (`--linux`) | `148,762,121` | **`55,926,860`** | `0.3759` | `68.00%` / `58.05` | **`shell_reached=true`**，成功进入 `/ #` 并执行 `uname -a; cat /proc/cpuinfo; ls /` 输出 `Linux busybear 5.0.0 ... riscv32 GNU/Linux` | [linux5_full_boot.json](../../results/catalog/linux5_full_boot.json) / [linux5_boot_console.log](../../results/catalog/linux5_boot_console.log) |

---

## 3. 微架构定量消融实测（3M 真实 Linux 5.0 Sv32 窗口）

详见 [ablation_report.md](../experiments/ablation_report.md) 与 [ablation_bpu_tlb.png](../../results/plots/ablation_bpu_tlb.png)（真源 JSON：[ablation_bpu_tlb.json](../../results/catalog/ablation_bpu_tlb.json)）：

- **Sv32 TLB 消融（对标 Astra 16B MMU 缓存实验）**：
  - `(0, 0)` 无 TLB：`12,689,665` 周期，**`IPC = 0.2364`**（`95.63%` 周期耗在硬件 PTW）
  - `(2, 2)`：`4,676,453` 周期，**`IPC = 0.6415`**（**`2.71×`** 加速）
  - `(4, 4)` 16B 级甜点：`4,547,638` 周期，**`IPC = 0.6597`**（**`2.79×`** 加速）
  - `(8, 16)` 默认：`4,547,610` 周期，**`IPC = 0.6597`**（**`2.79×`** 加速，兼顾用户态 4 KiB 多进程）
- **BPU 消融（全芯片 RTL）**：
  - `BPU_PROFILE=0` (Lite)：`br_acc = 91.40%`，`MPKI = 17.74`，`mispreds = 53,231`
  - `BPU_PROFILE=1` (Full TAGE-SC-L + ITTAGE)：`br_acc = 94.05%` (`+2.65%`)，`MPKI = 12.23`，`mispreds = 36,683`（**误预测减少 `-31.1%`**，`s2_ov=26,013`, `s3_ov=8,536`）

---

## 4. SKY130A 130 nm ASIC 物理实现、3-Corner OpenSTA 与签核台账

> 主目标为 **SKY130A 130 nm ASIC**（`sky130_fd_sc_hd` + `sky130_sram_macros` OpenRAM 1KB/2KB 硬宏）；`OpenRAM` 仅提供 TT `.lib`，在 SS/FF 角显式施加保守降额（`1.85×` SS / `0.65×` FF）。严格区分 **Post-Synth STA**、**Post-Place/GRT** 与 **Full-PnR + Magic DRC + Netgen LVS 签核**。

| 实现目标 | 流程深度 | 标准单元数 / 面积 | OpenRAM 硬宏 / 面积 | 版图尺寸 & 利用率 | Post-Synth 3-Corner OpenSTA (`TT / SS / FF`) | Post-PnR 实测时序 | 物理签核 (`DRT / Magic DRC / Netgen LVS`) | 台账与版图 |
|---|---|---|---|---|---|---|---|---|
| **`core_mdu` (`exec_slice`)** | **Full RTL-to-GDSII + 签核** | `7,031` / `50.5 kµm²` *(upgraded)* | 0 | `458.3 × 458.3 µm` (`0.21 mm²`, `42.0%`) | **`110.7 / 59.7 / 164.5 MHz`** *(Hold MET)* | Post-GRT SS `47.6 MHz` *(pre-booth)*, **FF Hold `+0.061 ns` MET** | **DRV=`0`**, **Magic `drc(full)=0`**, **Netgen LVS=`MATCH`**, **GDSII 已出** | [sky130_exec_slice_full-pnr.json](../../results/catalog/sky130_exec_slice_full-pnr.json) / [版图](../../results/plots/sky130_exec_slice_layout.png) |
| **`core_icache`** | **Synth + 3-Corner STA + `place-grt`** | `11,170` / `131.3 kµm²` | **2× 2 KB** (`0.569 mm²`) | `1650 × 950 µm` (`1.568 mm²`, `52.0%`) | **`186.3 / 108.6 / 192.1 MHz`** *(3 角全 MET)* | Post-GRT SS **`52.5 MHz`**, **FF Hold `+0.104 ns` MET** | 2× 2KB 宏精确 `met3` 轨道对齐 + PDN + CTS + GRT 完成 | [sky130_icache_place-grt.json](../../results/catalog/sky130_icache_place-grt.json) / [版图](../../results/plots/sky130_icache_layout.png) |
| **`core_cpu_asic_top` (`cpu_lite`, `BPU=0`)** | **Upgraded Yosys/ABC + 3-Corner STA** | `189,170` / `1.548 mm²` (`0` DRC-excl) | **4× 2 KB** (`1.138 mm²`, 总有源 `2.686 mm²`) | — | **`57.5 / 30.1 / 91.7 MHz`** *(Hold MET)* | — | 3 角 Post-Synth STA 完成 | [sky130_cpu_lite_synth-sta.json](../../results/catalog/sky130_cpu_lite_synth-sta.json) |
| **`core_cpu_asic_top` (`cpu_full`, `BPU=1`)** | **Upgraded Yosys/ABC + 3-Corner STA + `floorplan-place`** | `257,870` / `2.081 mm²` (`0` DRC-excl) | **4× 2 KB + 4× 1 KB** (`1.901 mm²`, 总有源 `3.982 mm²`) | `3200 × 2400 µm` (`7.68 mm²`, `55.0%`) | **`60.1 / 31.4 / 95.4 MHz`** *(Hold MET)* | 335.9k 实例 + 8 宏合法布局 & PDN 完成（详布前需按 v1.1 路线做分层 4 宏拼装与去长链） | 8 颗 OpenRAM 宏精确落位 + 全核合法布局 DEF & 出图完成 | [sky130_cpu_full_floorplan-place.json](../../results/catalog/sky130_cpu_full_floorplan-place.json) / [版图](../../results/plots/sky130_cpu_full_layout.png) |

> **v1.1 冲频与扩展路线图**：已完成只读深度调研（含全核关键路径逐门溯源、4 颗 `unithd` 定制高速标准单元 + 定制 RegFile 宏、以及上级目录 `../VSP` Packed-SIMD 与 `../ip/FPU_PROJECT` `Zfinx/Zhinx` 复用评估），见 [roadmap_v1_1_fmax_fpu_simd.md](../roadmap_v1_1_fmax_fpu_simd.md)。
