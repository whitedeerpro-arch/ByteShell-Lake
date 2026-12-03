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
| **`core_cpu_asic_top` (`cpu_full`, `BPU=1`)** | **Upgraded Yosys/ABC + 3-Corner STA + `floorplan-place`** | `257,870` / `2.081 mm²` (`0` DRC-excl) | **4× 2 KB + 4× 1 KB** (`1.901 mm²`, 总有源 `3.982 mm²`) | `3200 × 2400 µm` (`7.68 mm²`, `55.0%`) | **`60.1 / 31.4 / 95.4 MHz`** *(Hold MET)* | `Post-Place SS 14.8 MHz`（v1.0 平铺基线） | 8 颗 OpenRAM 宏精确落位 + 全核合法布局 DEF 完成 | [sky130_cpu_full_floorplan-place.json](../../results/catalog/sky130_cpu_full_floorplan-place.json) |

---

## 5. v1.1 增量物理流、定制高速单元、全核冲频与可视化台账

> 唯一机器可读真源：[v1_1_fmax_signoff.json](../../results/catalog/v1_1_fmax_signoff.json)、[inc_synth_benchmark.json](../../results/catalog/inc_synth_benchmark.json)、[inc_pnr_macro_proof.json](../../results/catalog/inc_pnr_macro_proof.json)、[custom_cells_sky130.json](../../results/catalog/custom_cells_sky130.json)、[sky130_ck_alu_full_pnr.json](../../results/catalog/sky130_ck_alu_full_pnr.json)、[difftest_v1_1_linux_1m.json](../../results/catalog/difftest_v1_1_linux_1m.json)。

### 5.1 Track A：SHA-256 增量并行综合与 5 阶段 `.odb` 检查点 P&R（[run_incremental_flow.py](../../pnr/run_incremental_flow.py)）

| 验证项 | 实测结果 | 对比基线加速 / 证据 |
|---|---|---|
| **冷启动 4 进程并行分层综合** (`core_cpu_asic_top`, `BPU=1`) | `145.6 s`（`31` 模块全未命中，`0` DRC 禁用单元） | 相对 v1.0 单进程平铺综合（`1621 s`）提速 **`11.13×`** |
| **热增量单模块重建** (`core_alu` / `core_mdu`, `30/31` 命中) | **`23.8 s`** / **`28.9 s`** | 相对平铺提速 **`68.11×`** / **`56.13×`**（相对冷并行 `6.12×` / `5.04×`） |
| **5 阶段 `.odb` 检查点续跑 + 硬宏导出回读** (`core_alu`) | `fp -> place -> cts -> grt -> drt`、`--from-stage cts --to-stage drt` 零重跑前置阶段、`--incremental-place` 耗时 `1.86 s` | **OpenROAD `DRV=0`**、**Magic `drc(full)=0`**、**Netgen LVS=`MATCH`**、导出 `.lef`/`.lib` OpenROAD 回读 `PASS` |

### 5.2 Track B：SKY130A `unithd` 自研高速标准单元库 `sky130_ck_hs`（[lib/sky130_ck_hs/](../../lib/sky130_ck_hs/)）

> 全 4 颗单元在 SKY130A `0.46 × 2.72 µm` (`unithd`) 网格上由 Magic 全定制版图，完成 **Magic `drc(full)=0`**、与 `sky130_fd_sc_hd` 行对接 `0` DRC、**Netgen LVS=`MATCH`**、Yosys SAT 形式等价 `PASS`，并以 `ngspice 47` 对 Magic PEX 后提取寄生网表执行 3 角（`TT / SS / FF`）`5×5` NLDM 特征化。版图总览：[sky130_ck_cells.png](../../results/plots/sky130_ck_cells.png)。

| 定制单元 | 宽度 / 面积 / 晶体管 | SS (`80 ps / 15 fF`) 延时 | 对标 `sky130_fd_sc_hd` 单元 | SS 单元级提速 | 物理签核 |
|---|---|---:|---|---:|---|
| **`sky130_ck_mux4_4`** | `17.94 µm` (`48.80 µm²`, `28T`) | `0.328 ns` (data) / `0.381 ns` (sel) | `mux4_2` (`1.138 ns`) | **`3.47×`** | `DRC=0`, `LVS=MATCH` |
| **`sky130_ck_xor2_4`** | `11.96 µm` (`32.53 µm²`, `24T`) | `0.260 ns` | `xor2_1` (`0.516 ns`) | **`1.98×`** | `DRC=0`, `LVS=MATCH` |
| **`sky130_ck_fa_fast`** | `22.54 µm` (`61.31 µm²`, `44T`) | `0.279 ns` (`cin->cout`) / `0.515 ns` (`sum`) | `maj3_2` (`0.708 ns`) / `fa_1` (`0.967 ns`) | **`2.53×–3.46×`** | `DRC=0`, `LVS=MATCH` |
| **`sky130_ck_dfxtp_fast`** | `23.92 µm` (`65.06 µm²`, `36T`) | `0.363 ns` (`clk->q + setup`) | `dfxtp_2` (`0.992 ns`) | **`2.73×`** | `DRC=0`, `LVS=MATCH` |
| **混合单元烟测 PnR** (`ck_alu_mux_ff8`) | `144` 单元（含全 4 种定制单元 `80` 颗） | Post-Synth SS `306.5 MHz` / TT `569.1 MHz` | 纯 `hd` SS `160.6 MHz` / TT `300.6 MHz` | **`+90.8%`** *(Post-PnR SS `261.3 MHz` / TT `484.4 MHz`)* | **`DRV=0`, `DRC=0`, `LVS=MATCH`** |

### 5.3 Track C：全核 `core_cpu_asic_top` (`BPU=1`) 10 轮关键路径修复与混合单元物理验证

| 演进阶段 | Stdcells / 定制 `ck_hs` | Post-Synth **TT** (`25°C, 1.80V`) | Post-Synth **SS** (`100°C, 1.60V`) | Post-Synth **FF** (`-40°C, 1.95V`) | TT TNS (`ns`) | 三工具 + Linux 1M 实测 |
|---|---:|---:|---:|---:|---:|---|
| **v1.0 分层基线 (`hd` only)** | `307,093` / `0` | `45.4 MHz` | `22.7 MHz` | `75.3 MHz` | `-63,975.7` | Linux 1M `IPC 0.6662`, `diff_err=0` |
| **v1.0 平铺升级参考 (`hd` only)** | `257,870` / `0` | `60.1 MHz` | `31.4 MHz` | `95.4 MHz` | `-103,017.4` | 同上 |
| **C1 仅替换 `ck_hs`** | `306,054` / `6,893` | `45.6 MHz` | `23.0 MHz` | `75.6 MHz` | `-122,718.2` | 证明须先切跨模块反馈长链 |
| **Pass #1** (Kogge-Stone + RF/EX2/BPU) | `309,252` / `7,524` | `71.0 MHz` | `36.7 MHz` | `107.7 MHz` | `-69,224.0` | Linux 1M `IPC 0.6567`, `diff_err=0` |
| **Pass #2–#4** (`stlf_wb_q` + `mem_wkp_q` + `br_redir_q`) | `310,705` / `9,294` | `78.6–81.9 MHz` | `41.1–42.1 MHz` | `120.4–129.1 MHz` | `-57,668.7` | Linux 1M `IPC 0.6397`, VCS `x_errs=0` |
| **Pass #5–#7** (`irq/trap/ifu_redir_q` + `sq_hd_buf_q` + 零 IPC 项) | `311,896` / `9,285` | `85.8 MHz` | `44.6 MHz` | `133.6 MHz` (`TNS=0`) | `-33,650.7` | Linux 1M `IPC 0.5616`, `br_acc 94.38%`, `diff_err=0` |
| **Pass #8** (去 FTQ 零拍 `train_o` + BPU S2 并入 S3) | `308,823` / `18,877` | `104.3 MHz` | `54.9 MHz` | `164.9 MHz` (`TNS=0`) | `-1,596.5` | Linux 1M `IPC 0.5584`, `br_acc 94.32%`, VCS `x_errs=0` |
| **Pass #9** (零 IPC：ROB `free_cnt/h0_ftq` + D$ 1D 位图 + SC S2 预加 + MemBlock 解耦) | `306,602` / `18,829` | `109.4 MHz` | `57.7 MHz` | `169.8 MHz` (`TNS=0`) | `-1,976.3` | Linux 1M 逐拍一致 (`1,790,948` cyc), `diff_err=0` |
| **Pass #10 (v1.1 冻结 RTL)** (FTQ `s3_live/s2_live` 用 `comm_ptr_q`) | **`306,673` / `18,829`** | **`113.9 MHz`** (`2.51×` / `1.90×`) | **`58.0 MHz`** (`2.56×` / `1.85×`) | **`177.3 MHz`** (**`+2.36 ns` MET, `TNS=0`**) | **`-130.2`** (**降 `791×`**) | Verilator `0W` + **VCS `x_errs=0`** + **Linux 1M `IPC 0.5584, br_acc 94.32%, diff_err=0`** |

- **有效吞吐率实测（`Fmax × IPC`）**：尽管 Pass #5–#8 流水线化带来了 `-16.2%` 的单核 Linux 1M IPC 代价（`0.6662 -> 0.5584`），但主频提升 **`+89.5%`（对 v1.0 平铺升级）至 `+150.9%`（对 v1.0 分层）**，实测真实 Linux 5.0 吞吐净增益 **`+58.9%` 至 `+110.3%`**；且 **3-Corner Hold 全部 `TNS = 0.0` MET**，全核 `14` 个子模块中已有 `10` 个达到 `>= 125 MHz TT`（`128–171 MHz`）。
- **混合 `hd + ck_hs` 真实执行单元物理签核**：
  - **`core_alu`**（`16× sky130_ck_mux4_4 + 15× sky130_ck_xor2_4` + Kogge-Stone `core_prefix_adder`，`1,221` 活跃单元，`13,626` 布线段，`185.1 × 185.1 µm`）：**OpenROAD DRT `DRV=0`**、**Magic `drc(full)=0`**、**Netgen LVS=`MATCH`**、硬宏 `.lef`/`.lib` OpenROAD 回读 `PASS`、Post-GRT SS `129.0 MHz` / Post-DRT OpenRCX max SPEF SS `59.7 MHz` (`FF Hold +0.603 ns MET`)，见 [sky130_inc_core_alu_layout.png](../../results/plots/sky130_inc_core_alu_layout.png)。
  - **`core_mdu`**（`412× sky130_ck_dfxtp_fast + 63× sky130_ck_xor2_4` + Kogge-Stone）：**Post-CTS SS `63.2 MHz`** / **Post-GRT SS `60.7 MHz`**（较 v1.0 Post-GRT `47.6 MHz` 提升 **`+27.5%`**），**FF Hold `+0.056 ns` MET**。
- **v1.1 分层整芯合法布局（`core_cpu_asic_top`, Pass #10）**：`3600 × 2850 µm = 10.26 mm²`（总有源 `5.284 mm²`，利用率 `54%`，`306,673` 标准单元 + `111,798` Tap/Decap + `8` OpenRAM 宏），**`100%` 保留 RTL 层次前缀**；**Post-Place SS（`repair_design`/CTS 之前）已从 v1.0 `14.8 MHz` 翻倍至 `30.4 MHz`**（`+105%`, `FF Hold +0.035 ns MET`）。

### 5.4 Track D：子系统分色硅片版图与香山风格可层次展开 HTML 架构浏览器

- **整芯子系统分色硅片版图**：[sky130_cpu_full_layout.png](../../results/plots/sky130_cpu_full_layout.png)（由 [render_real_layout.py](../../scripts/render_real_layout.py) `--color-mode subsystem` 解析真实 OpenROAD DEF 与 LEF 渲染；与交互式 HTML 架构图 1:1 配色：Frontend BPU/FTQ 天蓝 `108,672` + `4×1KB TAGE`、IFU/I$ 钴蓝 `26,461` + `2×2KB I$`、Midend 翠绿 `44,008`、Backend 琥珀 `68,477`、MemBlock 紫红 `59,032` + `2×2KB D$`）。
- **细粒度单元与金属层微距版图**：[sky130_exec_slice_layout.png](../../results/plots/sky130_exec_slice_layout.png)、[sky130_exec_slice_detail.png](../../results/plots/sky130_exec_slice_detail.png)（Magic `.mag` 50×50 µm 掩膜级微距）、[sky130_icache_layout.png](../../results/plots/sky130_icache_layout.png)、[sky130_inc_core_alu_layout.png](../../results/plots/sky130_inc_core_alu_layout.png)、[sky130_ck_cells.png](../../results/plots/sky130_ck_cells.png)。
- **香山风格可层次展开交互式架构浏览器**：[corekernel_arch_interactive.html](../../docs/figures/corekernel_arch_interactive.html)（含 L0 SoC / L1 流水线 / L2 Frontend BPU / L2 Backend & MemBlock 四层可钻取交互视图，配套静态 SVG：[arch_l0_soc_top.svg](../../docs/figures/arch_l0_soc_top.svg)、[arch_l1_cpu_pipeline.svg](../../docs/figures/arch_l1_cpu_pipeline.svg)、[arch_l2_frontend_bpu.svg](../../docs/figures/arch_l2_frontend_bpu.svg)、[arch_l2_backend_memblock.svg](../../docs/figures/arch_l2_backend_memblock.svg)，由 [gen_arch_diagrams.py](../../scripts/gen_arch_diagrams.py) 生成）。

> **v1.2 冲刺 `200 MHz TT` 诚实评估**：实测 SKY130A OpenRAM 自身并非瓶颈（2KB 宏 `.lib` 最小周期 `1.956 ns` = `511 MHz TT`，1KB 宏 `1.791 ns` = `558 MHz TT`）；在 130 nm `sky130_fd_sc_hd`（单级 FO4 约 `~220 ps TT`）上，v1.1 已将 2-Wide OoO 全核推至 `113.9 MHz TT / 58.0 MHz SS / 177.3 MHz FF`。继续向 `160–200 MHz TT` 演进需在 v1.2 推进：（1）全核 4 宏分层详布与 `repair_design` 消除 Yosys ABC 线性 `buf_2` 链（实测单条 `head_q` 链即占 `3.7 ns TT`）；（2）切分 `sky130_fd_sc_hs` 更大驱动高速库并补齐 `dfrtp_fast`（带复位高速触发器）；（3）将 I$/D$ Tag 与 PRF 拆分为低扇出多 Bank 定制阵列。详情见 [roadmap_v1_1_fmax_fpu_simd.md](../roadmap_v1_1_fmax_fpu_simd.md)。

---

## 6. v1.2 SKY130A Route B（`sky130_fd_sc_hs` 12T + Plan C 9 宏 + 死口清理 + Post-GRT）实测台账（`sky130-o2` 分支）

> 唯一机器可读真源：[v1_2_sky130_route_b.json](../../results/catalog/v1_2_sky130_route_b.json)；v1.1 基线已冻结于 `main` 标签 `v1.1-sky130-freeze`（`82baa1e`）。以下全部 3-Corner STA 均施加 `0.15 ns` Setup / `0.05 ns` Hold 时钟不确定度与保守 OpenRAM 降额（`1.85×` SS / `1.00×` TT / `0.65×` FF），严格区分 Post-Synth、Post-Repair、Post-CTS 与 Post-GRT。

- **功能与零 IPC 损失验证（`11ade3f` 最终 RTL）**：
  - Verilator 4.028 `-Wall` **0 告警**；裸机锁步（`iss_smoke` `563` cyc、`priv_sv32_test` `2,273` cyc、`ooo_stress` `23,466` cyc / `IPC 0.8193`）与 **Verilator `--x-initial unique`** 全通过（`diff_err=0`）；
  - **Linux 5.0 1M 锁步 RVFI Diff-Test**：**`1,789,547` cyc（`IPC 0.5588`，`br_acc 94.27%`，`MPKI 10.83`，`diff_err=0`）**，比 v1.1 冻结基线（`1,790,948` cyc）还快 `1,401` 拍（零 IPC 代价）；Wave A+B 已通过 Synopsys VCS 2018.09 4-State `x_errs=0`（`ef106b7`），本机 VCS 许可证守护进程仍受阻（状态未变）。

| 阶段 / 构型 | StdCell 数量 / 面积 | 物理布局与绕线状态 | TT (`25°C, 1.80V`) | SS (`100°C, 1.60V`, SRAM `1.85×`) | FF (`-40°C, 1.95V`, SRAM `0.65×`) | 3-Corner Hold |
|---|---:|---|---:|---:|---:|---|
| **v1.1 Freeze (`hd+ck`, Post-Synth)** | `306,673` / `3.3827 mm²` | — | `113.9 MHz` | `58.0 MHz` | `177.3 MHz` | 全角 MET |
| **v1.2 Compact `hd` 9T (Post-Synth, `T=6.5ns`)** | `254,986` / **`2.1912 mm²` (-35.2%)** | `0` DRC-excl, `0` `buf_1` | **`141.4 MHz`** (`-0.572 ns`) | **`70.4 MHz`** (`+21.4%`) | `225.8 MHz` (`TNS=0`) | 全角 MET (`+0.143 ns` FF) |
| **v1.2 Route B `hs` 12T (Post-Synth, `T=5.0ns`)** | `242,906` / **`2.9560 mm²` (-12.6%)** | 剪枝 `3,241` 死输出位，`0` DRC-excl | **`188.5 MHz`** (`-0.304 ns`, TNS `-29.5 ns`) | **`107.1 MHz`** (`+84.7%`) | `288.6 MHz` (`TNS=0`) | 全角 MET (`+0.113 ns` FF) |
| **v1.2 Route B Plan C (Post-Place, `met2` RC)** | `242,906` | `3250×2950 µm` (`9.59 mm²`), 8 宏, `PDN-0042/0040=0` | `103.7 MHz` (`-4.647 ns`) | `55.2 MHz` | — | FF Hold `+0.107 ns` MET |
| **v1.2 Route B Plan C (Post-`repair_design`)** | `245,516` / `4.3513 mm²` (行利用率 `60.1%`) | +`2,530` buf, `119k` resize, 仅 `1` 条 `>4mm` 长线, 位移 `2.9 µm` | `148.0 MHz` (`-1.758 ns`) | `87.6 MHz` | — | FF Hold `+0.106 ns` MET |
| **v1.2 Route B Plan C (Post-CTS, `met4` 平衡树)** | `+5,738` CTS / `+1,550` hold | 树深 `11–18`, `check_placement=0`, 位移 `0.1 µm` | **`160.07 MHz`** (`-1.247 ns`) | **`93.43 MHz`** | **`240.32 MHz`** (`TNS=0`) | **全角 `TNS=0` MET** (`+0.079 / +0.137 / +0.052 ns`) |
| **v1.2 Route B Plan C (Post-GRT 8 宏, 清理前)** | `250,030` 线网 (`5,739` 时钟网) | `1.66M` 通孔, 线长 `26.71 m`, 总金属利用率 `41.24%` (`met1 54.11% / met2 51.58%`), 总溢出 `2,654`, 峰值内存 `2.22 GB` / `697.2 s` | `153.67 MHz` (`-1.507 ns`, TNS `-1,324.9 ns`) | `90.44 MHz` | `227.23 MHz` (`TNS=0`, Skew `0.43 ns`) | 全角 `TNS=0` MET (`+0.093 / +0.176 / +0.055 ns`) |
| **v1.2 Stage 3.5 (死口清理 + Logo 硬宏合法化)** | `245,925` stdcells（清 `-6,979` 零负载死单元 + `-1,104` 重叠 Tap/Decap） | 6 轮严格 `SIGNAL OUTPUT` 零负载清理（`-6,979` 空线网），NE 空位落位 `u_agy_logo`（`312.0×299.7 µm`, **Magic `drc(full)=0`**），`check_placement=0`（平均位移 `0.0 µm`, ΔHPWL `0%`） | — | — | — | 见下阶段 9 宏 Post-GRT |
| **v1.2 Route B Plan C (Post-GRT 9 宏 + Logo, 真实 3D 绕线 RC)** | **`245,925`** stdcells / `246,478` 线网 (`5,739` 时钟网) | **`9` 宏**（`8× OpenRAM + 1× sky130_ck_agy_logo`），`1.63M` 通孔，线长 **`26.15 m`**（`-562 mm`），总金属利用率 **`40.93%`**（`met1 53.83% / met2 50.93% / met3 25.39% / met4 19.82% / met5 10.45%`），总溢出骤降 **`99.8%`（`2,654 -> 5`**, `met1 1 / met4 4`），峰值内存 `2.20 GB` / `167.7 s`（`4.16×` 提速） | **`156.94 MHz`** (`-1.372 ns`, TNS `-1,286.4 ns`, `+3.27 MHz`) | **`92.06 MHz`** (`-5.862 ns`, 较 v1.1 综合快 **`+58.7%`**) | **`234.80 MHz`** (`+0.741 ns` MET, `TNS=0`) | **全角 `TNS=0` MET** (`+0.108 / +0.199 / +0.058 ns`) |

- **真实硅片 Linux 5.0 启动时长推算**：基于 [linux5_full_boot.json](../../results/catalog/linux5_full_boot.json) 实测 `148,762,121` 周期（`55,926,860` 条指令启动至 BusyBox `/ #`），在 9 宏 Post-GRT 实测主频下：**TT `156.94 MHz` 仅需 `0.948 s`（亚秒级完成 Linux 5.0 全程启动）**，SS `92.06 MHz` 为 `1.616 s`，FF `234.80 MHz` 为 `0.634 s`。
- **硅片徽标硬宏（`sky130_ck_agy_logo`）**：`312.0 × 299.7 µm`（`0.0935 mm²`，`403` 个 `met5` + `100` 个 `met4` 矩形，LEF `CLASS BLOCK` 含 `li1–met5` OBS，生成与自检脚本 [build_logo_macro.py](../../lib/sky130_ck_agy_logo/build_logo_macro.py)），通过 **Magic `drc(full)=0`** 全规则签核，精确落位 NE 空位 `(2640.24, 2264.40) µm`（`FIRM`, `R0`）。
- **Post-CTS & 9 宏 Post-GRT 版图出图**：
  - 9 宏含徽标子系统分色硅片版图：[sky130_v12_hs_plan_c_logo_layout.png](../../results/plots/sky130_v12_hs_plan_c_logo_layout.png)（清理前 8 宏对照：[sky130_v12_hs_plan_c_post_grt.png](../../results/plots/sky130_v12_hs_plan_c_post_grt.png)）
  - `sky130_ck_agy_logo` `met5/met4` 掩膜微距特写：[sky130_ck_agy_logo_closeup.png](../../results/plots/sky130_ck_agy_logo_closeup.png)

---

## 7. v1.2.1 `165.6 MHz` Post-GRT 冲频、12T 定制高速单元、8-SRAM MBIST/JTAG DFT 与全套物理签核台账

> 唯一机器可读真源：[v1_2_sky130_route_b.json](../../results/catalog/v1_2_sky130_route_b.json)、[custom_cells_ck12_sky130.json](../../results/catalog/custom_cells_ck12_sky130.json)、[dft_mbist_jtag_verification.json](../../results/catalog/dft_mbist_jtag_verification.json)、[v1_2_signoff_power_ir_antenna.json](../../results/catalog/v1_2_signoff_power_ir_antenna.json)；6 面板物理签核总图：[sky130_v12_signoff_power_ir_antenna.png](../../results/plots/sky130_v12_signoff_power_ir_antenna.png)。

### 7.1 `160+ MHz` Post-GRT 时序收敛与 12-Track 定制高速单元库 `sky130_ck12_hs`（[lib/sky130_ck12_hs/](../../lib/sky130_ck12_hs/)）

- **12T 定制高速单元库（`SITE unit 0.48×3.33 µm`，无内置 Tap 4-PG 引脚，SVT PMOS + LVT NMOS，`ngspice 47` 3 角 PEX NLDM 含真实动态 `internal_power` & `leakage`）**：
  - `sky130_ck12_buf_16`（`12.00×3.33 µm`, `34T`）：TT **`0.0875 ns`** / SS **`0.1355 ns`**（`Cin = 10.40 fF`，比合法 `bufbuf_16` 快 **`2.44×` TT / `2.63×` SS**，比 DRC 禁用 `buf_16` 还快 `1.28×` 且 `Cin` 降 `36%`）；
  - `sky130_ck12_dfxtp_fast`（`15.84×3.33 µm`, `37T`）：TT `clk→Q+setup` **`0.1675 ns`** vs `dfxtp_4` `0.3772 ns`（**`2.25×` TT / `2.57×` SS**）；
  - `sky130_ck12_dfrtp_fast`（`18.72×3.33 µm`, `42T`）：TT **`0.1790 ns`** vs `dfrtp_4` `0.4326 ns`（**`2.42×` TT / `2.70×` SS**）；
  - `sky130_ck12_dfstp_fast`（`21.12×3.33 µm`, `45T`）：TT **`0.1868 ns`** vs `dfstp_2` `0.4156 ns`（**`2.22×` TT / `2.50×` SS**）；
  - **全部 6 项签核通过**：4/4 单元 Magic `drc(full)=0`、与 `sky130_fd_sc_hs__inv_2` 左右拼接 `0` DRC、Netgen LVS `MATCH`、Yosys SAT `PASS`、OpenROAD `replace_cell` 零告警、混合 12T 烟测 PnR `DRV=0 / Antennas=0 / Magic drc(full)=0 / LVS=MATCH`。
- **整芯 Post-GRT 实测演进（均经独立冷启动 OpenROAD 3D `global_route` 复验，`0` 颗 DRC 禁用单元）**：

| 检查点 | 定制单元占比 | 3D 绕线溢出 / 线长 | **TT Post-GRT** (`1.00×` SRAM) | **`160 MHz` (`T=6.25ns`) 签核** | **SS Post-GRT** (`1.85×` SRAM) | **FF Post-GRT** (`0.65×` SRAM) | 3-Corner Hold | 32-bit 原始线速 / Linux 5.0 启动 |
|---|---:|---|---:|---|---:|---:|---|---|
| **v1.2 基线 (`04_grt_logo`)** | `0` (`0%`) | `5` / `26.15 m` | `156.94 MHz` (`-1.372 ns`) | FAIL (`-0.12 ns`) | `92.06 MHz` | `234.80 MHz` | 全角 MET | `5.02 Gbps` / `0.948 s` |
| **Pure `hs` 冲频 (`04e`)** | `0` (`0%`) | **`2`** / `26.15 m` | **`161.95 MHz`** (`-1.175 ns`) | **PASS (`+0.075 ns`, `TNS=0`)** | **`94.45 MHz`** | **`241.35 MHz`** | **全角 MET** (`+0.105 / +0.200 / +0.056 ns`) | `5.18 Gbps` / `0.919 s` |
| **12T `hs + ck12_hs` 外科 ECO (`04h` 冷复验)** | **`807` (`0.328%`)** | **`5`** / `26.17 m` (`40.97%`) | **`165.56 MHz`** (`-1.040 ns`, TNS **`-38.7%`**) | **PASS (`+0.210 ns`, `TNS=0`, `2.8×` 裕量)** | **`95.78 MHz`** | **`244.97 MHz`** (`TNS=0`) | **全角 MET** (`+0.097 / +0.180 / +0.056 ns`) | **`5.30 Gbps`** / **`0.899 s` (`<0.9s`)** |

### 7.2 轻量级零时序代价 DFT：8-SRAM March C- MBIST + IEEE 1149.1 JTAG TAP

- **架构与面积**：新增 [core_mbist_ctrl.sv](../../rtl/dft/core_mbist_ctrl.sv)（`794` 单元）与 [core_jtag_tap.sv](../../rtl/dft/core_jtag_tap.sv)（`303` 单元，`IDCODE = 32'h0120_B511`，异步 `TCK <-> clk_i` 2-FF/3-FF CDC，`negedge TCK` 输出 `TDO`）及 8 颗 OpenRAM 输入端单向 2:1 多路套环（`core_sram_1rw1r_wrap.sv`），**OpenRAM `negedge` 发射的 `dout0/dout1` 关键路径零新增组合门**；总综合开销 **`2,313` 单元（`0.94%` 面积），`0` 锁存器**。
- **算法与全门禁回归**：8 宏并行 **March C- (10N) + 1-hot `wmask0[3:0]` 字节掩码巡检 + 同拍 P0W(`a`)/P1R(`a^1`) 双口干扰测试**，总耗时 **`10,756` 拍（`67.23 µs` @ 160 MHz）**；`make lint` / `make test-m0` / `make lint-soc`（0W）、`make test-dft`（**6/6 故障注入测试全通过**）、以及整机锁步 RVFI Diff-Test（含 **Linux 5.0 1M `1,789,547` 拍、`IPC 0.5588`、`br_acc 94.27%`、`diff_err=0`**）与 DFT 前 **100% 逐拍一致**。

### 7.3 全芯功耗、双封装静态 IR Drop / EM 与双轨天线效应物理签核

- **多翻转率 3-Corner 整芯功耗（`160 MHz`, OpenSTA `report_power`，已含全部 8 颗 OpenRAM 宏 **`60.09 mW`** 零重复计算）**：
  - `act = 0.08`（Linux 典型活跃，TT）：**`906.3 mW`**（Int `695.2` + Sw `210.9` + Leak `0.134 mW`）；
  - `act = 0.12`（高 IPC 活跃）：**TT `1,051.8 mW`**（3D Post-GRT `04h` 实测 `1,062 mW`，仅 `+0.97%`）、**SS (`100°C, 1.60V`) `1,012.6 mW`**（高温漏电 `166.9 mW = 16.5%`）、**FF (`-40°C, 1.95V`) `1,432.5 mW`**（高压漏电 `232.9 mW = 16.3%`）；
  - `act = 0.20`（最大压力）：TT `1,343.1 mW` / SS `1,246.0 mW` / FF `1,764.7 mW`；
  - **7 子系统 + CTS 归因（`160 MHz TT act=0.12`）**：CTS 时钟树与顶层中继 **`287.6 mW (27.3%)`**、Backend `247.7 mW (23.6%)`、BPU `226.1 mW (21.5%, 含 4×1KB TAGE SRAM 24.6 mW)`、MemBlock `157.7 mW (15.0%, 含 2×2KB D$ 17.8 mW)`、I$ `59.0 mW (5.6%, 含 2×2KB I$ 17.7 mW)`、FTQ `52.0 mW (4.9%)`、IFU+IBuf `21.7 mW (2.1%)`。
- **双封装三构型静态 IR Drop & EM（OpenROAD PSM, `160 MHz TT act=0.12 = 1.052 W`, `0` 浮空条）**：
  - **场景 A（Flip-Chip C4 80-Bump，基线 `m4/m5 1.6 µm @ 50 µm`）**：`VPWR` 平均 `11.3 mV` / 最坏 **`66.5 mV (3.70% VDD, PASS)`**、EM `13.9 mA`；`VGND` 最坏 **`51.1 mV (2.84% VDD, PASS)`**、EM `14.7 mA`。
  - **场景 B1（Wire-Bond 22-Pad 外围供电，基线薄网格无环）**：`VPWR` 最坏 **`213.9 mV (11.88% VDD, FAIL)`**、EM `77.0 mA`；`VGND` 最坏 **`145.3 mV (8.07% VDD, FAIL)`**，定量证明薄网格不可直接用于纯打线封装。
  - **场景 B2（Wire-Bond 22-Pad 外围供电，硬化 PDN：`4.0 µm` 外围环 + `m4 2.4 µm @ 25 µm` + `m5 4.8 µm @ 25 µm`）**：`VPWR` 骤降至平均 `26.5 mV` / 最坏 **`48.2 mV (2.68% VDD, PASS, -77.5%)`**、EM `51.2 mA`；`VGND` 降至最坏 **`44.5 mV (2.47% VDD, PASS, -69.3%)`**、`410k/414k` 电阻网络零浮空！
- **双轨天线效应签核**：
  - **轨道 1（全芯 246,494 线网 PDK 精确解析审计，[audit_grt_antennas.py](../../scripts/audit_grt_antennas.py)）**：按官方 `sky130_fd_sc_hs__nom.tlef` 厚度与 PWL 规则，无保护二极管下共有 **`4,149` 条风险线网（`1.683%`**，`met1 980 / met2 781 / met3 2,170 / met4 1,028 / met5 510`，峰值 `PAR 9,920`）；插入 **`4,149× sky130_fd_sc_hs__diode_2`**（仅占芯片面积 **`0.1383%`**）即可 **`100%` 清零违例**；
  - **轨道 2（真实 Stage-5 DRT 原生 `check_antennas` + 二极管闭环实证）**：宽通道 12T `sky130_fd_sc_hs` `core_alu`（`432.0 × 199.8 µm`、`1,183` 条真实金属线网）Pass 1 详布 `0 DRV` 并检出 **`3` 处原生天线违例**（`a_i[5]` `met1 PAR 431.34*`、`pc_i[25]` `met3 PAR 800.69*`、`pc_i[4]` `met3 PAR 701.62*`）；经 OpenDB 精准插入 **`3× sky130_fd_sc_hs__diode_2`** 并二次详布后，达成 **原生 `check_antennas = 0`（`3 -> 0`）、DRT `DRV = 0`、Magic `drc(full) = 0`、Netgen LVS = `MATCH`**！

---

## 8. v1.3 零新增宏预测器升级、全芯片 38 项深度排雷与 286-Bin 全设计 UVM 覆盖率台账

> 唯一机器可读真源：[bpu_v13_uvm_coverage.json](../../results/catalog/bpu_v13_uvm_coverage.json)、[ifu_icache_uvm_coverage.json](../../results/catalog/ifu_icache_uvm_coverage.json)、[backend_uvm_coverage.json](../../results/catalog/backend_uvm_coverage.json)、[memblock_uvm_coverage.json](../../results/catalog/memblock_uvm_coverage.json)、[uncore_uvm_coverage.json](../../results/catalog/uncore_uvm_coverage.json)、[difftest_arch_compliance.json](../../results/catalog/difftest_arch_compliance.json)、[difftest_v1_3_linux_1m.json](../../results/catalog/difftest_v1_3_linux_1m.json)、[difftest_v1_3_linux_8m.json](../../results/catalog/difftest_v1_3_linux_8m.json)、[v1_3_sky130_hs_synth_sta.json](../../results/catalog/v1_3_sky130_hs_synth_sta.json)。

### 8.1 全芯片 38 项实锤缺陷清零（14 项前端 + 24 项整片非 BPU 子系统）

- **前端 14 项实锤缺陷清零**：修复 `core_decode`/`core_bru` RISC-V Table 2.1 `CFI_CALL/CFI_ICALL/CFI_RET` 识别透传缺陷（此前 RAS 从未在全芯片训练）、`core_ifu` Sub-mode 1B 跳过幽灵分支与跨行回退 2 处架构缺陷、`core_ftq` 丢失 `meta[13:12]` 与乱序非误预测 NT 分支覆盖同块 `CALL/RET` 缺陷、`core_bpu` `do_ifu_redir` 未恢复历史/RAS 与 `trap_flush` 早于 FTQ 训练排空导致 `rec_delta` 下溢、`core_bpu_ubtb` `!actual_taken` 污染 offset/type、`core_bpu_ittage` 未检 tag 更新与单态污染、`core_bpu_tage_scl` `use_alt` 漏检 `!u` / Loop 误预测死循环 / `>1023` 溢出 / SC `weak_na` 反号与冷分支假零训练、`core_sram_1rw1r_wrap` 补齐 P0W/P1R 同字冲突 `$fatal` 断言、`core_mbist_ctrl` 4-state `!==` 保护。
- **全芯片非 BPU 子系统 24 项实锤缺陷清零（四路并行审计 + UVM 复测抓获）**：
  - **4 CRITICAL**：`core_decode` `SFENCE.VMA` `{rs1!=0, rs2!=0}` 作用域位序与 `core_tlb` 写反；`core_csr` (+ `rv32_iss.hpp`) `mip.SEIP` RMW 读改写将外部 `irq_seip_i` 锁入 `mip_sw_q[9]` 引发永久中断风暴；`core_cpu_asic_top` `mbist_en==1` 期间未用 `cpu_rst_ni = rst_ni & ~mbist_en` 隔离 CPU 总线与清 Cache 标签；`core_icache` Refill 总线出错（`miss_err_q`）覆写 OpenRAM 后未清旧 Victim Way 有效位；
  - **7 HIGH**：`core_rob` `do_comm1` 补 `!csr_live_i.irq_pending` 消除 `lw; j` 偶长循环永久中断饿死；`core_memblock` `itlb_ptw_direct_hit` 改用实时页内偏移 `itlb_req_vaddr_i[11:0]`；`core_csr` (+ `rv32_iss.hpp`) 修复 `minstret` 写入误 `+1` 与 `mcycle` 写低 32 位进位泄漏至 `mcycleh`；`core_bus_xbar` 补 `ram_lock_q` 守住 `ram_req_ready_i==0` Valid-Ready 稳定性；`core_plic` 修正 Threshold 不屏蔽 Claim（Spec §7）且 Complete 校验高位与 Enable（Spec §8）；`core_uart16550` 修复 `IER` 非边沿误重触发 THRE、补 `FAST_SIM_TX` 真实 PHY LSR 与 FIFO 排空边沿重触发；
  - **8 MEDIUM + 5 LOW**：补齐 EX1 非法指令（CSR/MRET/SRET/WFI/SFENCE.VMA）零新增 FF 精确 `mtval/stval` 重建、修复 4-State VCS 早期唤醒 `32'hX` 污染、Sv32 叶子 PTE `PPN[21:20]!=0` Page Fault 优先于 Access Fault、RAM Store MSHR 错误防死锁、`pmpcfg/pmpaddr` RO-0 WARL（净省 639 颗 `dfrtp` FF）、`menvcfg/h` 与 M 态 `hpmcounter3..31/h`、`core_clint` 字节偏移/`mtime` 写进位防泄漏、`core_bus_xbar` `ARB_IC_ROM` 防背压死锁、`core_syscon` `wstrb` 校验及 `core_uart16550` RX 错误粘滞位与 `phy_rx` 优先。
- **零新增 OpenRAM 宏预测器升级**：
  - 4 块既有 1 KB OpenRAM 100% 紧致双槽打包为 **`4×512×16b` TAGE**（`11b tag + 1b valid + 3b ctr + 1b u`），历史长度扩至 **`{6, 16, 44, 128}`**（128b GHR + O(1) 折叠历史），99% 热写走单拍字节掩码零 RMW，256 拍 MBIST-safe 清零 FSM 省去 512 个 `tbl_valid_q` 触发器；
  - 升级为 **5 表早读 SC**（`Early 4-way SC_Bias + G1 + G2 + IMLI + 6b SC_RAS`，其中 `arch_ras_hash_q` 寄存器化消除 `u_ras -> u_tage_scl` 组合瓶颈）；
  - **16 项双写口 RAS**（S1 `s1_is_call/s1_is_ret/s1_call_delta` 预译旁路切断 `u_bpu -> u_ras` 关键路径）+ **IFU F2 冷 RET 快速重定向**（4 半字并行预译）+ S2 2-Way FTB 扩容（默认 `64-entry` 紧凑版，另测 `128-entry` 高性能版对照）。

### 8.2 全芯片 UVM 风格随机交叉覆盖率闭环（`286 / 286 bins = 100.00%`）与标准 VCS UVM 1.2 套件

| 验证域 | 覆盖率闭环 | 实跑规模与关键检查 | 标准 VCS UVM 1.2 套件 *(本机许可离线，结构已审计)* | 机器可读真源 |
|---|---:|---|---|---|
| **Block A (BPU + FTQ)** | **`55 / 55 (100.00%)`** | `20,740` 拍、`8,566` 提交块、`-DSIM_OPENRAM_NEGEDGE --x-initial unique`、`0` 错、`0` 冲突 | `dv/uvm/bpu/` | [bpu_v13_uvm_coverage.json](../../results/catalog/bpu_v13_uvm_coverage.json) |
| **Block B (IFU + I$ + IBuf)** | **`52 / 52 (100.00%)`** | `13,067` 拍（11,992 拍随机风暴）、`8,140` 指令、BUG-04/冷 RET/幽灵/跨页、`-DSIM_OPENRAM_NEGEDGE`、`0` 错 | *(含于整芯 `dv/uvm/soc/`)* | [ifu_icache_uvm_coverage.json](../../results/catalog/ifu_icache_uvm_coverage.json) |
| **Block C (Mid/Backend + CSR)** | **`64 / 64 (100.00%)`** | `33,257` 拍、`11,751` 退休指令、12 轮 64-preg 双射零泄漏证明、BUG-01/02/05/07/11/15/19/20、`0` 错 | `dv/uvm/backend/` (46/46 口审计) | [backend_uvm_coverage.json](../../results/catalog/backend_uvm_coverage.json) |
| **Block D (MemBlock + Sv32)** | **`65 / 65 (100.00%)`** | `18,210` 拍（12,001 拍乱序 Sv32 风暴）、`1,332` 写回、`1,246` iTLB、STLF/AMO/BUG-01/06/13/14、`OPENRAM_NEGEDGE`、`0` 错 | `dv/uvm/memblock/` (53/53 口审计) | [memblock_uvm_coverage.json](../../results/catalog/memblock_uvm_coverage.json) |
| **Block E (Uncore + Xbar)** | **`50 / 50 (100.00%)`** | `11,814` 拍、`1,007` 次 BUG-08 监测、`FAST_SIM_TX=0` 物理串口 24B 回环零丢包、BUG-08/09/10/16/17/18/22/23、`0` 错 | `dv/uvm/uncore/` (70/70 口审计) | [uncore_uvm_coverage.json](../../results/catalog/uncore_uvm_coverage.json) |
| **整芯架构合规 (`arch_compliance_test.S`)** | **`8 / 8 套件 (100%)`** | `8,837` 拍、`2,624` 退休指令、RV32IMAC+Zicsr+Priv v1.12+Sv32+外设、默认/`OPENRAM_NEGEDGE`/`ram-lat 4` 全 `diff_err=0` | `dv/uvm/soc/` | [difftest_arch_compliance.json](../../results/catalog/difftest_arch_compliance.json) |
| **全芯片合计** | **`286 / 286 bins (100.00%)`** | **`97,088` UVM 拍 + `84,898` DFT 拍（6/6 故障注入）+ 4 套裸机 + Linux 8M 锁步，全程 `0` 错 / `0` OpenRAM 冲突** | **5 套完整 UVM 1.2 环境** | 全部 `HYGIENE PASS` |

### 8.3 全芯锁步 Diff-Test、DFT 与 SKY130A 12T Post-Synth 实测（38 项修雷后最终版）

| 验证 / 综合项 | `v1.2.1` 基线 (`32-FTB`) | **`v1.3` 最终版 (`64-FTB` + 38 项修雷)** | `v1.3` 对照 (`128-FTB` 高性能) | 状态与真源 |
|---|---:|---:|---:|---|
| **Linux 5.0 1M 锁步** (`diff_err=0`) | `1,789,547` cyc / `IPC 0.5588` / `94.27%` / `MPKI 10.83` | **`1,722,025` cyc / `IPC 0.5807` / `97.24%` / `MPKI 5.21`** (`RET 99.97%`) | `1,705,296` cyc / `IPC 0.5864` / `97.82%` / `MPKI 4.09` (`RET 99.97%`) | PASS ([1M JSON](../../results/catalog/difftest_v1_3_linux_1m.json)) |
| **Linux 5.0 8M 锁步** (`diff_err=0`) | `17,412,762` cyc / `IPC 0.4594` / `80.94%` / `MPKI 35.22` | **`16,109,723` cyc / `IPC 0.4966` / `89.75%` / `MPKI 18.74`** (`RET 99.65%`) | `15,502,439` cyc / `IPC 0.5160` / `91.83%` / `MPKI 14.87` (`RET 99.67%`) | PASS ([8M JSON](../../results/catalog/difftest_v1_3_linux_8m.json)) |
| **裸机 + 架构合规 + M0 + DFT** | `iss_smoke` / `priv_sv32` / `ooo_stress` / `6/6 DFT` | **全绿**（含 `arch_compliance_test` `diff_err=0`、`test-m0`、`test-dft 6/6`、`lint-soc 0W`、`sv2v PASS`） | 同左 | PASS |
| **SKY130A 12T `hs` Post-Synth** | `242,906` cells (`2.956 mm²`), `8` OpenRAM | **`267,182` cells (`3.2087 mm²`, `3,788` `dfrtp`), `8` OpenRAM (`0` 新宏, `0` DRC-excl)** | `286,910` cells (`3.472 mm²`), `8` OpenRAM | PASS ([STA JSON](../../results/catalog/v1_3_sky130_hs_synth_sta.json)) |
| **3-Corner Post-Synth OpenSTA (`TT / SS / FF`)** | `188.5 / 107.1 / 288.6 MHz` (Hold MET) | **`178.3 / 99.7 / 275.8 MHz`** (**三角 Hold 全 MET**, TT TNS `-251.4 ns`) | `174.3 / 98.1 / 270.3 MHz` *(优化前)* | 24 项整片修雷零主频退化，瓶颈仍在 `u_ifu` |

---

## 9. v1.4 `8 KB` OpenRAM 预测器升级（`2×2KB` 512 项全宽 SRAM-FTB + `pred-lab` DataSC + Mini-MP-SC + 10 宏 MBIST）实测台账

> 唯一机器可读真源：[bpu_v14_uvm_coverage.json](../../results/catalog/bpu_v14_uvm_coverage.json)、[difftest_v1_4_arch_compliance.json](../../results/catalog/difftest_v1_4_arch_compliance.json)、[difftest_v1_4_linux_1m.json](../../results/catalog/difftest_v1_4_linux_1m.json)、[difftest_v1_4_linux_8m.json](../../results/catalog/difftest_v1_4_linux_8m.json)、[v1_4_sky130_hs_synth_sta.json](../../results/catalog/v1_4_sky130_hs_synth_sta.json)、[v1_4_sky130_hs_plan_c10_grt.json](../../results/catalog/v1_4_sky130_hs_plan_c10_grt.json)、[v1_4_signoff_power_ir_antenna.json](../../results/catalog/v1_4_signoff_power_ir_antenna.json)；10 宏硅片版图：[sky130_v14_hs_plan_c10_post_grt.png](../../results/plots/sky130_v14_hs_plan_c10_post_grt.png)，6 面板物理签核总图：[sky130_v14_signoff_power_ir_antenna.png](../../results/plots/sky130_v14_signoff_power_ir_antenna.png)。**I$/D$ 保持 100% 不变**（`4×2KB = 8 KB`），全芯 OpenRAM 为 `10` 颗（`6×2KB + 4×1KB = 16 KB`，综合 bitcell 利用率 **`98.4%`**）。

### 9.1 架构与 DFT / 物理流同步升级
- **`2×2KB` `512` 项全宽 64b OpenRAM SRAM-FTB（[core_bpu_ubtb.sv](../../rtl/frontend/core_bpu_ubtb.sv)）**：容量相对 v1.3（`64` 项 FF-FTB）暴涨 **`8×`**；双射索引 `pc[8:0] ^ pc[17:9]` + `22b` 标签（`0%` PC 别名）+ 完整 `31b` 目标地址（跨 MB 内核跳转零截断），bitcell 利用率 `93.8%`（`60/64b`）；512 拍 MBIST-safe 清零 FSM、单拍整字写零 RMW、`meta[62]` 精准幽灵毒杀（直行块零误清）、零组合 `negedge` 捕获与 P0W/P1R 同址冲突保护；删去 64 项 FF-FTB 使全芯标准单元反降 **`-17,433` 颗（`-0.170 mm²`）**。
- **`pred-lab` DataSC + M3 `Mini-MP-SC` 6 表早读 SC（[core_bpu_tage_scl.sv](../../rtl/frontend/core_bpu_tage_scl.sv)、[core_midend_backend.sv](../../rtl/backend/core_midend_backend.sv)）**：
  - Backend `cdb_wb` 写回口旁路纯组合 ~40 门 `rv32_digest_10b(v32)` 并经 1 级触发器打拍，仅拉 **`13` 根跨区线**（`valid + is_load + is_a0 + dig[9:0]`，**0 新增 PRF 读口**）进入 BPU 驱动 `SC_DataMerged`（LoadVal > `a0` > `Seq-RBias >>> 1` 三级通道，精确预测期索引经 `meta[63,23:19,14]` 无损透传至提交训练）；
  - M3 `Mini-MP-SC`（`32×6b` 局部历史 `LHT` + `6b` 粗粒度 `Blurry Path`）将 LHT 读前移至 S1 打拍（仅 +6 FF）彻底消除 S2 `32:1 → 64:1` 串联，6 表 SC 仍零新增 S2 晚路径级数。
- **10 宏并行 MBIST & JTAG TAP（[core_mbist_ctrl.sv](../../rtl/dft/core_mbist_ctrl.sv)、[core_jtag_tap.sv](../../rtl/dft/core_jtag_tap.sv)）与 Plan C 10 宏布局（[run_incremental_flow.py](../../pnr/run_incremental_flow.py)）**：扩展至 `10` 通道（`0..1=I$`, `2..3=D$`, `4..7=TAGE`, `8..9=SRAM-FTB`），并行总测试时长不变（`10,756` 拍 / `67.22 µs @ 160 MHz`），新增 **Test 4D（Macro #8 SRAM-FTB HI 故障 `fail_mask=0x100 @ 0x1D5`）** 达成 **7/7 DFT 全绿**。

### 9.2 全门禁实测对比（`v1.2.1` → `v1.3` → **`v1.4`**）

| 验证 / 综合项 | `v1.2.1` (`32-FTB`, 8 宏) | `v1.3` (`64-FTB`, 8 宏) | **`v1.4` (`512` 项 SRAM-FTB + DataSC + Mini-MP, 10 宏)** | 相对 `v1.3` / `v1.2.1` 收益 |
|---|---:|---:|---:|---|
| **Block A UVM 覆盖率** (`OPENRAM_NEGEDGE`) | — | `55 / 55 (100%)` | **`61 / 61 (100.00%)`**（全芯 **`292 / 292`**，0 错 / 0 冲突） | 新增 6 项 SRAM-FTB/DataSC/Mini-MP 交叉仓全闭环 |
| **Linux 5.0 1M 锁步** (`diff_err=0`) | `1,789,547` cyc / `IPC 0.5588`<br>`94.27%` / `MPKI 10.83` | `1,722,025` cyc / `IPC 0.5807`<br>`97.24%` / `MPKI 5.21` | **`1,680,344` cyc / `IPC 0.5951`**<br>**`98.38%` / `MPKI 3.05`** (`BR 2.35`, `ICALL 93.67%`, `RET 99.97%`) | **MPKI `-41.5%` / `-71.8%`**，IPC `+2.5%` / `+6.5%` |
| **Linux 5.0 8M 锁步** (`diff_err=0`) | `17,412,762` cyc / `IPC 0.4594`<br>`80.94%` / `MPKI 35.22` | `16,109,723` cyc / `IPC 0.4966`<br>`89.75%` / `MPKI 18.74` (`ICALL 57.15%`, `ifu_r 193k`) | **`14,942,578` cyc / `IPC 0.5354`**<br>**`94.09%` / `MPKI 10.71`** (`BR 8.44`, **`ICALL 81.52%`**, `RET 99.60%`, `ifu_r 78.8k`) | **MPKI `-42.8%` / `-69.6%`**，**IPC `+7.8%` / `+16.5%`**，少跑 **`117` 万拍**，`ICALL +24.4%`，`ifu_r -59.2%` |
| **裸机 + 架构合规 + M0 + DFT + `sv2v`** | 6/6 DFT | 6/6 DFT + 合规 PASS | **7/7 10-SRAM DFT** + 4 套裸机/合规 `diff_err=0` + `bpu_ftq_tb (0/1)` + `lint-soc 0W` + `sv2v PASS` | 全绿（VCS 本机许可仍离线，UVM 套件端口同步） |
| **SKY130A 12T `hs` StdCell / OpenRAM** | `242,906` (`2.956 mm²`)<br>8 宏 (`1.901 mm²`) = `4.857 mm²` | `267,182` (`3.2087 mm²`)<br>8 宏 (`1.9010 mm²`) = `5.1097 mm²` | **`249,749` (`3.0389 mm²`, `-17.4k` cells, `-3,039` FFs)**<br>**10 宏 (`2.4701 mm²`) = 总有源 `5.5090 mm²`**（`0` DRC-excl / `0` `buf_1`） | StdCell 反减 `-5.3%`，总有源面积仅 **`+0.399 mm²` (`+7.8%`)** |
| **3-Corner Post-Synth OpenSTA (`TT / SS / FF`)** | `188.5 / 107.1 / 288.6 MHz` | `178.3 / 99.7 / 275.8 MHz`<br>TT TNS `-251.4 ns` | **`178.3 / 99.7 / 275.8 MHz`**<br>**TT TNS `-110.6 ns` (`-56.0%`!)**，三角 Hold 全 MET (`+0.123 / +0.160 / +0.113 ns`) | **主频 0 退化**，BPU 退出关键路径，TT TNS 骤降过半 |

### 9.3 10 宏 Plan C-10 `170.44 MHz` 冷启动 Post-GRT 与全套物理签核台账

- **Plan C-10 物理版图架构（`3650 × 3250 µm = 11.8625 mm²`，`10` 颗 OpenRAM = `2.4701 mm²`，`PDN-0042 = 0 / PDN-0040 = 0`）**：
  - NW `2×2` `4×1KB` TAGE + North-Center `2×2KB` SRAM-FTB（`R180` 面向 TAGE 与 BPU/FTQ 主区）+ SW `2×2KB` L1 I$ + SE `2×2KB` L1 D$；
  - 新增 **6 块外周宏背禁布缝 `dbBlockage`**（杜绝标准单元落入 683 µm 宏背面窄缝引发 8–9 mm 绕行）、**全无遮挡 IO 窗口**（`imem` 西侧主脊、`dmem` 南侧通道、`clk/rst` 越过 FTB 东侧直降核心区）、`global_placement` 前置悬空单元清理（`-6,865` 颗）、`-routability_driven -timing_driven`（`TargetDensity=0.52`）、完整 `cpu_rst_n` 复位树与 `u_mbist_ctrl` 2-cycle 工厂测试多周期约束；
  - 3D 绕线溢出仅 **`4`**（`li1=0, met1=0, met2=0, met3=0, met4=4, met5=0`），总金属利用率 **`38.12%`**（`met1 49.9% / met2 46.3% / met3 25.7% / met4 18.2% / met5 10.2%`），总绕线长 **`29.704 m`**（`1,701,980` 过孔，`258,179` 信号网）。

- **全阶段与独立冷启动复验 Post-GRT 实测演进（显式 SKY130A OpenRAM derate `1.85× SS / 1.00× TT / 0.65× FF`、`0` DRC 禁用单元、`0` `buf_1`、`check_placement == 0`）**：

| 检查点 | 定制单元占比 | 3D 溢出 / 线长 / 金属利用率 | **TT Post-GRT** (`1.00×` SRAM) | **`160 MHz` (`T=6.25ns`) / `166.7 MHz` 签核** | **SS Post-GRT** (`1.85×` SRAM) | **FF Post-GRT** (`0.65×` SRAM) | 3-Corner Hold (`TT / SS / FF`) | 32-bit 线速 / Linux 5.0 启动 |
|---|---:|---|---:|---|---:|---:|---|---|
| **Stage 2 Place / Repair** | `0` (`0%`) | Placement RC | `64.80 → 150.53 MHz` | — | `29.31 → 85.68 MHz` | — | FF `+0.111 ns` | — |
| **Stage 3 Post-CTS** (`39,245` sinks) | `0` (`0%`) | Placement RC (`5,910` clk nets) | `167.82 MHz` (`-0.959 ns`) | — | `99.06 MHz` | — | — | — |
| **Stage 4 GRT 基线 (Pure `hs`)** | `0` (`0%`) | `4` / `29.66 m` / `38.05%` | `164.79 MHz` (`-1.068 ns`) | — | `96.69 MHz` | `232.14 MHz` | 内部 `+0.04 ns`（输出口 `-0.20 ns` 待补） | — |
| **Stage 4E Pure `hs` 冷复验** | `0` (`0%`) | `4` / `29.68 m` / `38.10%` | **`162.88 MHz`** (`-1.140 ns`) | `160M` **PASS (`+0.110 ns`, `TNS=0`)** | `96.78 MHz` | `235.71 MHz` (`TNS=0`) | `+0.097 / -0.038 / +0.039 ns` | `5.21 Gbps` |
| **Stage 4H `hs+ck12` 一阶冷复验** | `480` (`0.187%`) | `4` / `29.73 m` / `38.15%` | **`164.55 MHz`** (`-1.077 ns`, TNS `-41.8%`) | `160M` **PASS (`+0.173 ns`, `TNS=0`)** | `97.20 MHz` | `232.31 MHz` (`TNS=0`) | **全角 MET** (`+0.108 / +0.057 / +0.058 ns`) | `5.27 Gbps` |
| **Stage 4I `hs+ck12` 终版冷复验** | **`530` (`0.206%`)**<br>(`182 buf_16 + 321 dfxtp + 27 dfrtp`) | **`4`** / `29.70 m` / **`38.12%`** | **`170.44 MHz`** (`-0.867 ns`, TNS `-1,681 ns`) | `160M` **PASS (`+0.383 ns`, `TNS=0`)**<br>`166.7M` **PASS (`+0.133 ns`, `TNS=0`)** | **`98.33 MHz`** (`-5.170 ns`) | **`232.39 MHz`** (`+0.697 ns`, `TNS=0`) | **全角 MET (`+0.115 / +0.054 / +0.063 ns`)** | **`5.45 Gbps`** / **`0.873 s` 基线拍**<br>（按 v1.4 8M IPC `+16.5%` 折算 **`~0.749 s`**） |

- **全套物理签核汇总（基于 `04i` `170.44 MHz` 冷复验库，在 `160.0 MHz` 真实 3D Post-GRT 寄生下由 OpenSTA + OpenROAD PSM + PDK TLEF/LEF 实测）**：
  - **多活性 3 角全芯功耗（已原生计入全部 10 颗 OpenRAM 共 `77.93 mW / 6.78%`，零重复计算）**：
    - `TT 25°C 1.80V`：`act=0.08` **`985.3 mW`**、`act=0.12` **`1,149.3 mW`**（`857.1` 内耗 + `292.1` 翻转 + `0.173` 漏电）、`act=0.20` **`1,478.2 mW`**；
    - `SS 100°C 1.60V`：`act=0.12` **`1,108.4 mW`**（漏电 `182.1 mW`）、`act=0.20` **`1,370.5 mW`**；
    - `FF -40°C 1.95V`：`act=0.12` **`1,565.0 mW`**（漏电 `254.4 mW`）、`act=0.20` **`1,943.2 mW`**；
    - 子系统归因（`160 MHz TT act=0.12`）：CTS+Top `326.8 mW (28.4%)`、BPU 8KB `261.0 mW (22.7%, 含 TAGE 24.7 + FTB 17.8 mW)`、Backend OoO `247.4 mW (21.5%)`、MemBlock/D$ `163.4 mW (14.2%, 含 D$ 17.8 mW)`、I$ `62.2 mW (5.4%, 含 I$ 17.7 mW)`、FTQ `61.4 mW (5.3%)`、IFU+IBuf `27.1 mW (2.4%)`。
  - **静态 IR Drop & EM（`160 MHz TT act=0.12 = 1.149 W`，全场景 `0` 浮空电源条，预算 `<5% VDD = 90 mV`）**：
    - **场景 A（Flip-Chip C4 96-Bump · 基线 PDN）**：`VPWR` 最坏 **`65.5 mV`（`3.64% VDD`）** / 均值 `9.66 mV` / EM `10.9 mA`；`VGND` 最坏 **`51.7 mV`（`2.87% VDD`）** / EM `10.9 mA` → **PASS**；
    - **场景 B1（Wire-Bond 26-Pad 周界 · 基线细网格）**：`VPWR` 最坏 `286.0 mV (15.89% VDD)`、`VGND` `272.0 mV (15.11% VDD)` → FAIL（证明 `11.86 mm²` 线焊封装必须加固 PDN）；
    - **场景 B2（Wire-Bond 同 26-Pad 周界 · 加固 PDN：`4.0 µm` 核环 + `met4 2.8/20 µm` + `met5 4.0/18 µm`）**：`VPWR` 最坏 **`68.3 mV`（`3.79% VDD`，较 B1 `-76.1%`）** / 均值 `35.4 mV` / EM `78.3 mA`；`VGND` 最坏 **`66.7 mV`（`3.71% VDD`，`-75.5%`）** / EM `76.7 mA` → **PASS**。
  - **3D Post-GRT 天线效应全芯审计（`258,179` 信号网）**：无二极管超 PAR 400 风险网 `5,280` 条（`2.045%`，其中 2 条超长网需 `2×` 二极管），总计 **`5,282` 颗 `sky130_fd_sc_hs__diode_2`**（`16,885.5 µm²` = 芯片面积 **`0.1423%`**）即可实现 **`0` 残留违例**（配合实测 `core_alu` Stage-5 DRT `3→0` 真实闭环证明）。
- **10 宏硅片版图与 6 面板物理签核总图**：
  - 10 宏 Plan C-10 子系统分色硅片版图：[sky130_v14_hs_plan_c10_post_grt.png](../../results/plots/sky130_v14_hs_plan_c10_post_grt.png)
  - 功耗 / 静态 IR Drop & EM / 258k 网天线 6 面板签核总图：[sky130_v14_signoff_power_ir_antenna.png](../../results/plots/sky130_v14_signoff_power_ir_antenna.png)
