# CoreKernel-O2 架构与工程规格说明书 (SPEC v1.0-Draft)

> **定位**：32 位双发射乱序执行（2-Wide Out-of-Order）、无 FPU、面向真实 Linux 运行与 **SKY130A 130nm ASIC 物理实现**的开源处理器核心与 SoC 子系统。
> **核心参考架构**：**香山 (XiangShan 南湖/昆明湖)** 解耦前端（多级覆盖 BPU + FTQ + IBuffer）与乱序后端（Unified PRF + Split IQ + ROB + OoO MemBlock）思想，按 SKY130A 工艺面积与时序物理边界精准等比裁剪至 32 位双发射规模。
> **对标基线**：Bilibili `BV18Y1RzMEUG`（6.2 Astra 生成的 `<1000` 行 SV、`~7000 LUT4`、可启动 Linux 的最小 `RV32IMA + Sv32` 核及 16B MMU 缓存实验）。
> **Top-Down 详细微架构拆解见**：[`MICROARCH_TOP_BREAKDOWN.md`](MICROARCH_TOP_BREAKDOWN.md)。

---

## 1. 目标水准与核心指标

| 维度 | Astra 基线 (`BV18Y1RzMEUG`) | CoreKernel-O2 目标水准 | 硬验收标准 |
|---|---|---|---|
| **指令集 (ISA)** | `RV32IMA` | **`RV32IMAC_Zicsr_Zifencei`**（**裁剪 FPU**；支持 `ENABLE_RVC=0` 回退纯 `RV32IMA`） | `riscv-tests` (`rv32ui/um/ua/uc/mi/si`) 100% PASS |
| **特权与虚存** | `M/S/U` + 无缓存 `Sv32` | 完整 **Priv v1.12 (`M/S/U`)** + **Sv32**（4 KiB / 4 MiB 巨页 / 9-bit ASID / `G` / 4 种 `SFENCE.VMA` / 软件 A/D） | 完整特权/缺页/ASID/巨页压力测试 + Linux 多进程 CoW 稳定运行 |
| **微架构形态** | 极简顺序/状态机无缓存核 | **2-Wide Fetch/Decode/Rename/Dispatch/Commit + 3-Issue-Slot 乱序执行**（香山式解耦前端 + 32-ROB + 64-PRF + 3×8-IQ + 8-LQ/8-SQ） | 稳态整数 IPC 目标 **`1.15–1.45`**；Linux 启动周期显著优于无缓存及 5 级顺序核 |
| **流水线深度与 SKY130A 主频** | 未公布 ASIC 签核主频 | **8 级整数 / 9 级 Load 流水**（平衡至 ~8–11 逻辑级，适配 SKY130 OpenRAM 下降沿读出） | SKY130A (`sky130_fd_sc_hd`): **`125–143 MHz` (`7.0–8.0 ns`) @ SS `100C/1.60V`**；**`215–250 MHz` (`4.0–4.6 ns`) @ TT `25C/1.80V`** |
| **存储与预测器** | 无 L1$、16B MMU 缓存实验 | **香山式 3 级覆盖 BPU**（`s1` uBTB / `s2` FTB+TAGE+Loop+RAS / `s3` SC+ITTAGE，即完整 **TAGE-SC-L + ITTAGE**）+ **16-FTQ** + **4 KB 2-way VIPT I$** + **4 KB 2-way VIPT WB D$**（4× 2KB + 2× 1KB SKY130 OpenRAM）+ 参数化 iTLB/dTLB + 经 D$ 一致性 Sv32 PTW | 独立子块 Trace-Driven MPKI 调优 + 复现并扩展 **TLB & BPU 消融实验**（uBTB vs TAGE vs TAGE-SC-L+ITTAGE；0/2/4/8/16 项 TLB） |
| **Linux 系统深度** | 启动日志 | **BootROM/DTB → OpenSBI (M) → Mainline Linux RV32 (S) → BusyBox 交互式 Shell (U)** | 稳定运行串口中断输入命令、`fork/exec`、定时器 `sleep`、Dhrystone/CoreMark |
| **验证与双物理签核** | Verilator + LUT4 + Layout | 四层验证（Yosys-0.38/Verilator/VCS 零告警 + `riscv-tests` + **RVFI 逐指令 Lockstep Diff-Test** + VCS/Verdi FSDB）；**Yosys LUT4 报告 + SKY130A OpenROAD RTL→GDSII** | 百万指令 Diff-Test 0 mismatch；SKY130A **~2.0–2.5 mm²** 单片、**3-Corner STA 收敛、Magic DRC=0、Netgen LVS Clean** |

---

## 2. 核心架构论证：为什么 SKY130A + 乱序双发射不能选 5 级流水？

经实测本机 SKY130A PDK (`sky130_fd_sc_hd`) 与 `../simple_serdes_fork1` 的 OpenRCX 签核日志（详见 [`MICROARCH_TOP_BREAKDOWN.md`](MICROARCH_TOP_BREAKDOWN.md) 第 2 节），定量结论如下：

1. **SKY130A 工艺物理基线**：
   - `sky130_fd_sc_hd` 在 `ss_100C_1v60` 下 FO4 = `142.2 ps`，实测绕线后每级组合逻辑约 **`0.55 ns/level`**，触发器+时钟树开销约 **`1.70 ns`**（`tt_025C_1v80` 下分别为 `0.30 ns/level` 与 `0.85 ns`）。
   - 本机可用唯一高密度 SRAM Macro 为 **`sky130_sram_2kbyte_1rw1r_32x512_8`**（`0.2845 mm²/颗`，`1RW+1R`，32-bit 宽 + 4-bit 字节写掩码）。**致命时序特征**：其读出端口 `dout0/dout1` 在 **`negedge clk`** 发出（半周期路径！），下游只有 $T/2 - t_{cq,\text{fall}} - t_{\text{setup}}$ 余量。若在读出同拍串接 Way-Mux 或对齐逻辑，SS 主频会被压死在 `9–10 ns` 以下；必须将 `dout` 直接打一拍进寄存器（零组合逻辑），把 Way-Mux 挪到下一拍！
2. **5 级流水线的双重劣势**：
   - **频率吃亏**：把 BPU + iTLB + I$ + RVC 对齐挤在单拍 IF、把 Bypass + 32b ALU/AGU + dTLB + D$ 挤在 EX/MEM，在 SKY130A SS 角下主频被压制在 **`70–100 MHz` (`10–14 ns`)**；且单拍根本塞不下 TAGE。
   - **预测器收益低**：5 级顺序核分支在 EX 拍判决，误预测惩罚仅 **1–2 拍**，复杂预测器（TAGE/FTQ）的 IPC 收益远不足以抵消其面积与频率损失。
3. **8–9 级双发射乱序的最优拐点 (Sweet Spot)**：
   - 将每拍压平到 **~8–11 级组合逻辑**，并严格隔离 OpenRAM 半周期读出，SS 角主频可提升至 **`125–143 MHz` (`7.0–8.0 ns`)**（TT `215–250 MHz`），比 5 级提升 **~1.5–1.8×**。
   - 此时分支从取指到 EX 判决约 **6–7 拍**，双发射下每次误预测损失 **12–14 个发射槽**，香山式 **3 级覆盖 BPU（`s1` uBTB 零空泡 → `s2` FTB + TAGE + Loop + RAS 1 拍覆盖 → `s3` SC 统计修正 + ITTAGE 间接跳转 2 拍覆盖）+ FTQ** 的 IPC 收益极大；更妙的是，`s1/s2/s3` 天然匹配 SKY130 `1RW1R` OpenRAM 的 `negedge clk` 读出时序（`s1` 给址、`negedge s1` 推出、`s2` 捕获并完成 TAGE/Loop/FTB、`s3` 完成 SC/ITTAGE 覆盖），**完全不拖慢主频**。
   - **为何不再加深到 11–12+ 级？** 在 SKY130A 上 `1.7 ns` SS 时序开销会吃掉 >30% 周期，且把 Wakeup 与 Select 拆开会破坏背靠背 ALU 依赖链（掉 15–20% IPC），反而不划算。

---

## 3. 工作区平行 IP 深度源码审计结论（复用 vs 重写清单）

我们已对 `../VSP/components/*` 与 `../ip/*` 的全部实际 RTL 源码做了逐行微架构审计及 **Verilator 4.028 + Yosys 0.38+92** 实测，结论明确：

> **关键工具链发现**：本机 `/opt/eda_pnr/envs/pnr/bin/` **未安装 `sv2v` 或 `yosys-slang`**。实测 Yosys 0.38 原生 `read_verilog -sv` 不支持模块内 `import pkg::*;`、`pkg::type_t` 端口、SV `interface`/`modport`、非打包数组端口、`PARAM'(...)` 强转及未包裹 `` `ifndef SYNTHESIS `` 的 `initial $fatal`。因此 `../VSP/*`、`../ip/CACHE_MODULE`、`../ip/AMBA` 的源码均无法直通本机 Yosys 0.38 综合。

| 平行 IP 目录 | 审计发现的硬伤（对 2-Wide OoO + SKY130A） | 最终决策 |
|---|---|---|
| `../ip/tage/rtl/` | RAM 初始化含不可综合 `$urandom`/`$test$plusargs`；6,144 个 useful-bit FF；592b 冗余快照；**`commit_ghr` 回滚破坏乱序执行**；默认开启的 `ENABLE_PC_PATH=1` 有死锁清零 Bug；单拍 128b GHR 组合异或树 | **完全重写**（仅借鉴其 Seznec TAGE 更新规则；放弃 PC-Path 特征，改用 O(1) 增量折叠历史 CSR + 每分支 Checkpoint） |
| `../ip/CACHE_MODULE/` | 严格非流水单拍阻塞：**2 拍命中延迟、3 拍 II（最高 `0.33 req/cyc` 饿死双发射）**；严格 PIPT；无 `kill_i` 投机取消；写穿阻塞全部 Load；256b 宽 SRAM 不匹配 SKY130 32b OpenRAM | **完全重写**（保留 `STATE_INIT` 清空有效位范式；新建双发射 VIPT I$ 与 VIPT Write-Back D$，原生适配 `sky130_sram_2kbyte_1rw1r_32x512_8`） |
| `../VSP/components/VSP_TLB` | **2 拍 II（最高 0.5/cyc）**；无分支误预测冲刷；3 组独立 CAM + 串行 32-bit `integer` 计数器；16-bit 饱和 Epoch 满 65,535 次 `sfence.vma` 会永久锁死 Linux | **完全重写**（新建 0 拍组合命中/1 拍流水 L1 iTLB/dTLB，内联权限检查与 1-bit `walk_stale` 保护） |
| `../VSP/components/VSP_MMU` | **3 拍命中延迟 / 4 拍 II**；无 M-mode/`MPRV`；改上下文需全停机串行配置；**存在 Linux 无限缺页 Bug**（先 refill `A=0/D=0` 进 TLB 再做权限检查） | **完全重写**（新建 `core_sv32_mmu`，CSR 实时直连，`A=0` 不入 TLB，`STORE` 命中 `D=0` 自动重走 PTW 原位更新） |
| `../VSP/components/VSP_PTW` | Sv32 解码/对齐/G 传递逻辑非常干净（~2-3 LUT4 级），但不通 Yosys 0.38、多 5 拍 FSM 开销、不支持投机取消 | **逻辑移植重写**（将已验证的 Sv32 解码契约移植为 ~180 行 Yosys-0.38 原生可取消 3 状态融合 PTW，且经 D$ 一致性读取 PTE） |
| `../VSP/components/VSP_LSU_BACKEND` | 10 状态串行 FSM（单次 L1 命中 **14–16 拍**）；拒绝非字对齐；无 LQ/SQ/前递/AMO/冲刷 | **完全重写**（新建乱序 8-LQ + 8-SQ + STLF + 非投机 Store Commit + ROB 队头 AMO/MMIO） |
| `../VSP/components/VSP_PHYSICAL_FABRIC` | 全局单主锁；非流水逐拍展开（8-beat refill 需 **26 拍**）；**明确拒绝 `WRITEBACK` 与多拍写** | **完全重写**（新建轻量 64b/32b 流水突发互联，RAM 通道与慢速 MMIO 通道解耦，原生支持脏行写回） |
| `../ip/AMBA/` | 全线 SV `interface`/`modport` 不通 Yosys 0.38；无 AXI4 Crossbar；2×2 串行延迟 8–10 拍；`axi4_to_axi4lite` 综合出 33×9 乘法器；`skid_buffer` 未切断 `ready`/`valid` 路径 | **仅参考局部算法，重写扁平端口互联**（借鉴其 RR 仲裁/字节合并思路；自建真正断时序的 double-buffered skid buffer 与紧凑 APB 桥） |
| `../ip/fifo/` | **`sync_fifo.v` FWFT 模式存在功能 Bug**（丢字/重复读）；**`async_fifo.v` 存在 2 处经典 CDC Bug**（组合格雷码跨时钟域 + 共用单复位） | **严禁使用** |
| `../ip/uart/` | `uart_tx.v`/`uart_rx.v`/`uart_fifo.v` 为干净纯 Verilog-2001；但 `uart_regs.v` 非 16550A、单周期脉冲 IRQ 不兼容 PLIC、隐藏 `r_rx_done`；`uart_brg.v` 在 `div<16` 时下溢卡死 | **部分复用 + 封装**（直接复用 `uart_tx.v` / `uart_rx.v` / 重命名后的 `uart_fifo.v`；修复 `uart_brg.v`；新建 ~180 行 **NS16550A** 寄存器壳 + 电平中断输出） |
| `../ip/APB_TIMER/` | 123 行干净 APB3 定时器，电平中断（仅需内联 10 个 `localparam` 即可直通 Yosys 0.38）；但不可替代 RISC-V 64-bit CLINT | **可选直接复用**（作为辅助外设定时器；另建标准 64-bit CLINT + PLIC） |

---

## 4. RTL 编码与综合硬性契约（确保 Yosys 0.38 + Verilator 4.028 + VCS 2018.09 三通）

为确保 RTL 从 M1 第一天起就能同时通过 **Verilator 高速仿真、VCS/Verdi 波形调试、Yosys 0.38 LUT4 统计与 SKY130A OpenROAD 综合**，全仓强制执行以下编码子集（已实测验证）：

1. **禁止项**：禁止模块内 `import pkg::*;`、禁止端口使用 `pkg::type_t`、禁止 SV `interface`/`modport`、禁止非打包数组端口、禁止 `PARAM'(expr)` 静态强转与 `'{a:x}` 赋值模式、禁止 `function` 内用 `return`、禁止未包裹 `` `ifndef SYNTHESIS `` 的 `initial $fatal`/`$error`。
2. **推荐项**：用 `` `include "core_defs.svh" `` 定义文件级 `localparam` / `typedef struct packed` / `typedef enum`；端口用打包多维向量 (`logic [N-1:0][W-1:0]`)；`always_ff`/`always_comb`/`unique case`；**PRF/ROB/IQ/LSQ 的数据载荷 FF 一律不接异步复位**（综合为 `dfxtp_2`，比 `dfrtp_2` 面积小 19%、速度快 14%），仅对 `valid`/指针/控制态复位。
3. **SRAM 抽象层**：所有 L1 I$/D$ 数据体统一经 `rtl/sram/sram_2kb_1rw1r_wrap.sv` 例化——仿真/FPGA 模式自动展开为行为级同步 RAM，SKY130A 综合模式通过 `` `ifdef TARGET_SKY130 `` 无缝切换为黑盒 `sky130_sram_2kbyte_1rw1r_32x512_8`（保持与 OpenRAM 完全一致的同步时序契约）。
4. **路径卫生**：遵循 `../WORKSPACE_INDEX.md`，绝不在任何脚本/Makefile 中硬编码本机绝对路径。

---

## 5. SoC 物理地址空间与系统规范

保持与 QEMU `riscv32 virt` 高度对齐，保证主线 OpenSBI + Linux RV32 零驱动魔改启动：

| 物理地址区间 | 大小 | PMA 属性 | 设备 | 说明 |
|---|---|---|---|---|
| `0x0000_1000 – 0x0000_FFFF` | 60 KiB | RO / Uncached | **BootROM + DTB** | 复位入口 `0x0000_1000`，置 `a0=0, a1=dtb` 跳 `0x8000_0000` |
| `0x0200_0000 – 0x0200_FFFF` | 64 KiB | Device / Uncached | **CLINT** | 64-bit `mtime`/`mtimecmp` (`>=` 比较) + `msip` |
| `0x0C00_0000 – 0x0FFF_FFFF` | 64 MiB | Device / Uncached | **PLIC** | `sifive,plic-1.0.0`（16 路电平中断源，M/S 双 Context） |
| `0x1000_0000 – 0x1000_00FF` | 256 B | Device / Uncached | **UART0 (NS16550A)** | 复用 `../ip/uart` TX/RX/FIFO，电平中断接 PLIC IRQ #10 |
| `0x1000_1000 – 0x1000_1FFF` | 4 KiB | Device / Uncached | **APB_TIMER (可选)** | 复用 `../ip/APB_TIMER`，接 PLIC IRQ #11 |
| `0x1000_2000 – 0x1000_2FFF` | 4 KiB | Device / Uncached | **SysCon / TestFinisher** | 兼容 `sifive,test0` 关机与回归退出码 |
| `0x8000_0000 – 0x87FF_FFFF` | 128 MiB | Cacheable / RWX | **Main RAM** | OpenSBI (`0x8000_0000`)、Linux Kernel、Initramfs |

---

## 6. 参考资料清单

- **乱序微架构参考**：**香山 (XiangShan Nanhu / Kunminghu)**（解耦前端 BPU-FTQ-IBuffer、FTQ PC 卸载、Split IQ、ROB 压缩与异常处理）、**SonicBOOM (SmallBoom 2-wide)**（64-PRF / 4-Branch-Checkpoint 快速恢复、VIPT 缓存与 LSQ 消歧）、**lowRISC Ibex / CVA6**（RVFI 退休接口、SV32 边缘行为）。
- **架构与系统标准**：RISC-V Unprivileged Spec (`RV32IMAC_Zicsr_Zifencei`)、Privileged Spec v1.12 (`M/S/U + Sv32`)、SBI v2.0、SiFive CLINT/PLIC v1.0、NS16550A、QEMU `virt` DTS。
- **物理签核与工具基线**：本机 `../simple_serdes_fork1/digital/pnr/run_pnr.py`（`sky130_fd_sc_hd` Liberty 裁剪规则、`clkbuf` hold-fix 禁忌、OpenRCX 3-Corner STA、Magic DRC 与 Netgen LVS 经验）。

---

## 7. 分阶段里程碑 (M0–M5)

| 阶段 | 核心交付 | 硬退出门禁 (Exit Gate) |
|---|---|---|
| **M0: 架构冻结与工程骨架** | 冻结 `SPEC.md` + `MICROARCH_TOP_BREAKDOWN.md`、建目录/Makefile/三通 Lint 与 Yosys-0.38 冒烟检查 | 空壳模块三通（Verilator + VCS + Yosys 0.38）0 warning |
| **M1: 乱序核心主干 (`RV32IMAC` M-mode) + Diff-Test** | 解耦前端（uBTB/BHT + FTQ + IBuffer）+ 2-Wide Decode/Rename(64-PRF/4-Chkpt) + 3-Issue-Slot(`ALU0/BRU`, `ALU1/MDU/CSR`, `LSU`) + 32-ROB + 8-LQ/8-SQ + 内置 C++ Golden ISS | `riscv-tests` (`rv32ui/um/ua/uc/mi`) 100% PASS；100 万条随机乱序指令 Lockstep Diff-Test 0 mismatch；核心级 Yosys 0.38 综合通过 |
| **M2: 完整香山式 BPU (TAGE-SC-L + ITTAGE) + M/S/U + Sv32 MMU** | 独立 BPU 子代理并行交付并调优 `FTB + TAGE-SC-L + ITTAGE + RAS`（含 C++ Trace MPKI 基准与乱序回滚回归）接入固定 FTQ 接口；同步完成 S/U 特权、委托、L1 iTLB/dTLB（参数化 0/2/4/8/16 项）与经 D$ 一致性的可取消 Sv32 PTW | BPU 独立回归 + MPKI 报告达标；`riscv-tests` (`rv32si`) + Sv32 压力套件（4K/4M、ASID、A/D 陷阱与原位刷新、跨页 RVC 取指、投机取消）100% PASS |
| **M3: VIPT L1 I$/D$ + 互联 + Linux 外设 SoC** | 4 KB 2-way VIPT I$ & WB D$（OpenRAM 封装）、64b/32b 突发互联、CLINT、PLIC、NS16550A UART（复用 `../ip/uart` PHY/FIFO） | Verilator + VCS/Verdi 端到端多中断、Cache/PTW/AMO/FENCE.I 一致性回归全绿，导出 FSDB |
| **M4: OpenSBI + Linux RV32 + TLB/BPU 消融实验** | 跑通 OpenSBI → Linux RV32 → BusyBox 交互 Shell；完成 0/2/4/8/16-entry TLB 及 uBTB vs TAGE 消融实验 | 交互式 Linux 稳定执行命令与基准；归档 IPC / 周期 / PTW 占比 / 预测准确率报告 |
| **M5: 双目标 PPA 签核 (Yosys LUT4 + SKY130A GDSII)** | Yosys 0.38 LUT4 面积对比报表；SKY130A OpenROAD 含 4× 2KB + 2× 1KB OpenRAM 宏的全芯片 P&R + 3-Corner STA + Magic DRC + Netgen LVS | LUT4 报告归档；SKY130A 达成 **~125–143 MHz SS**（总面积 `~2.4–2.8 mm²`）、**DRC=0**、**LVS Clean** 与高清版图出图 |
