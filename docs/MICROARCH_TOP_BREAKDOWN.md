# CoreKernel-O2 Top-Down 微架构拆解与接口规格 (Architecture Blueprint v1.0-Draft)

> 本文档面向首席架构师视角，将 `CoreKernel-O2`（32 位双发射乱序 RISC-V Linux 处理器，无 FPU，面向 SKY130A 130nm ASIC + FPGA LUT4）从 Top 逐层拆解至各微架构域：**流水级与时序预算、前端取指与香山式 3 级覆盖 BPU（`uBTB + FTB + TAGE-SC-L + ITTAGE + RAS`）/FTQ、中端译码与重命名、后端发射槽/ROB/PRF/唤醒旁路、乱序 MemBlock（LSQ/MMU/VIPT Cache）、域间精确握手契约以及子块独立调试与并行代理协作方案**。

---

## 1. Top-Level 层次与五大架构域

```text
core_soc_top
├── core_cpu_top                                  # 处理器核心顶层（独立 SKY130A 宏观可签核边界）
│   ├── u_frontend  (core_frontend)               # 解耦前端：BPU(s1/s2/s3: uBTB/FTB/TAGE-SC-L/ITTAGE/RAS) + FTQ(16) + IFU/I$(4KB) + iTLB(8) + IBuffer(8)
│   ├── u_midend    (core_midend)                 # 2-Wide Decode(含 RVC) + 2-Wide Rename(sRAT/aRAT/4-Chkpt/Freelist) + Dispatch
│   ├── u_backend   (core_backend)                # 32-ROB + 64x32b PRF(6R3W) + 3 Split IQs(3x8) + ALU0/BRU + ALU1/MDU + CSR/Trap
│   └── u_memblock  (core_memblock)               # 8-LQ + 8-SQ(STLF) + dTLB(16) + Shared Sv32 PTW + 4KB WB D$ + AMO Engine
├── u_mem_xbar      (core_bus_xbar)               # 轻量 64b/32b 突发仲裁互联（RAM 高速通道 与 MMIO 通道物理分离）
├── u_clint         (core_clint)                  # 64-bit mtime/mtimecmp (>= 比较) + msip
├── u_plic          (core_plic)                   # SiFive PLIC v1.0 (16 IRQ, M/S 双 Context)
├── u_apb_bridge    (core_mmio_to_apb)            # 紧凑 1-cycle MMIO → APB4 外设桥
├── u_uart0         (core_uart16550)              # NS16550A 壳 + 复用 ../ip/uart/{uart_tx,uart_rx,uart_fifo} + 修复版 BRG
├── u_apb_timer     (apb_timer)                   # 可选复用 ../ip/APB_TIMER (内联 localparam)
└── u_syscon        (core_syscon)                 # TestFinisher / 复位与关机控制
```

### 全局宽度与容量黄金配比表（SKY130A `~2.0–2.5 mm²` 甜点规模）

| 参数 | 规格 | 架构选择依据（SKY130A 面积 & 时序权衡） |
|---|---|---|
| **取指窗口宽度** | **64-bit / 拍**（最多 2 条 RV32 或 4 条 RVC 原始字节） | 由 2 颗 `sky130_sram_2kbyte_1rw1r_32x512_8` 的 `1RW+1R` 双读口天然提供（Port0 读字 `k`，Port1 读字 `k+1`），零额外 Macro |
| **前端送出 / 译码 / 重命名 / 派遣 / 提交宽度** | **2-Wide** | 完美匹配双发射 ILP，保持 Rename RAW/WAW 旁路与 Freelist 2-alloc 逻辑在 1 拍内干净收敛 |
| **发射槽 (Issue Slots)** | **3 Slots (`2 Int + 1 Mem`)** | 消除访存与 ALU/Branch 的结构冲突；PRF 仅比 `4R2W` 多 ~0.07 mm² die 即可换取满血 3 路并行执行 |
| **物理寄存器堆 (PRF)** | **64 × 32-bit (`6R3W`)**，`p0=0`，`dfxtp_2` 无复位 | `32 架构 + 32 投机` 精确配对 32-ROB；超过 64 项将多一级 `mux4_2` (+0.6–1.2 ns SS) 导致破频 |
| **ROB 深度** | **32 项**（环形队列，无 CAM，不含 32b PC/数据） | 覆盖 ~16 拍双发射飞行窗口；每项仅 ~44 bit（PC 卸载至 FTQ，`tval` 用单一 `oldest_exc_tval` 寄存器） |
| **发射队列 (Split IQ)** | **3 × 8 项** (`IQ_ALU0`, `IQ_ALU1`, `IQ_MEM`) | 每队列仅 8 项：6-bit 3-CDB 唤醒 CAM + 8×8 年龄矩阵挑选仅 ~6–7 级逻辑，轻松收敛 7.5 ns SS |
| **FTQ / IBuffer** | **16-entry FTQ / 8-entry IBuffer** | 解耦前端与后端，允许前端超前预取 8–16 个基本块隐藏 I$ Miss |
| **LSQ** | **8-entry LQ + 8-entry SQ** | 满足乱序访存窗口与 STLF，8 项全相联地址 CAM 可在单拍内完成 |
| **L1 I$ / D$** | **4 KB 2-way I$** + **4 KB 2-way WB D$**（32 B Line，64 Sets） | 各 2 颗 2 KB OpenRAM（共 4 颗 = `1.14 mm²`）；64 Sets × 32B = **2 KB/Way ≤ 4 KB 页大小 → VIPT 零别名 (Zero Aliasing)**！Tag 放 FF（~1.4k bits/cache）实现单拍并行比较 |
| **L1 iTLB / dTLB** | **8-entry iTLB / 16-entry dTLB**（参数化支持 `0/2/4/8/16`） | 全相联 FF，0 拍组合命中，支持 4 KiB / 4 MiB / ASID / G；同时支持参数化消融实验 |

---

## 2. 流水级划分与 SKY130A 时序预算（8 级整数 / 9 级 Load）

### 2.1 完整流水线时序图

```text
[解耦预测域 BPU]   B0/s1 (uBTB, 0-bubble + SRAM Addr)
                       │ (OpenRAM negedge launch)
                   B1/s2 (FTB + TAGE + Loop + RAS, 1-cyc override)
                       │
                   B2/s3 (SC 统计修正 + ITTAGE 间接跳转, 2-cyc override) ──► [FTQ (16)]
                                                                                │
[取指域 IFU]                                           F0 (iTLB + I$ SRAM Addr + Tag) ◄───────┘
                                                           │ (OpenRAM negedge launch)
                                                       F1 (I$ dout Capture + Way-Hit)   ◄── 零组合逻辑直接寄存 dout！
                                                           │
                                                       F2 (Way-Mux + RVC Align + Predec) ──► [IBuffer (8)]
                                                                                              │
[中端域 Mid-End]                                       D  (2-Wide RVC Decomp + Decode) ◄──────┘
                                                           │
                                                       RN (2-Wide Rename + 4-Chkpt + Dispatch -> ROB/IQ/LQ/SQ)
                                                           │
[乱序后端 Backend]                                     IQ (3-Slot Wakeup + 8x8 Age-Matrix Select)
                                                           │
                                                       RF (64x32b PRF 6R Read)
                                                           │
                                     ┌─────────────────────┼─────────────────────┐
                                     ▼                     ▼                     ▼
                               EX0 (ALU0+BRU)       EX1 (ALU1/MDU/CSR)      EX2 (AGU)
                                     │                     │                     │
                                     │                     │                 M1 (dTLB + D$ SRAM/Tag + SQ CAM)
                                     │                     │                     │ (OpenRAM negedge launch)
                                     │                     │                 M2 (D$ dout Capture + Way-Mux + STLF)
                                     ▼                     ▼                     ▼
                                    WB (3-CDB PRF Writeback + ROB Done/Exc Update + Branch Redirect)
                                                           │
                                                       CM (2-Wide In-Order ROB Commit + aRAT/Freelist + SQ Commit + FTQ Train)
```

### 2.2 每级 SKY130A (`sky130_fd_sc_hd`) 关键路径与逻辑深度预算

目标时钟：**`7.5 ns` (`133 MHz`) @ SS `100C/1.60V`**（`~4.2 ns` / `238 MHz` @ TT `25C/1.80V`）。
预算公式（来自本机 `simple_serdes_fork1` OpenRCX 实测）：$T_{\text{stage,SS}} \approx 1.70\text{ ns (seq+clk)} + N_{\text{levels}} \times 0.55\text{ ns} \le 7.5\text{ ns} \Rightarrow \mathbf{N_{\text{levels}} \le 10.5}$。

| 流水级 | 核心组合路径 | 预计逻辑级数 | 预计 SS 延迟 | 关键时序防护措施 |
|---|---|---:|---:|---|
| **`B0` (`s1`)** | 16 项 uBTB CAM 命中 + Next-PC Mux + BPU SRAM 地址发出 | 7–8 级 | ~5.8 ns | uBTB 仅比低 14 位 partial tag；同期用当前折叠历史发出 TAGE/FTB/ITTAGE OpenRAM 读址 |
| **`B1` (`s2`)** | OpenRAM `dout1` 寄存捕获后：FTB 命中 + 4-Table TAGE 优先选择 + 16-Loop 覆写 + RAS 校验 `s1` | 8–9 级 | ~6.5 ns | **关键协同**：`B0` 末尾 `negedge` SRAM 推出、`B1` 初零逻辑锁存，随后纯组合完成 TAGE+Loop 仲裁并 1 拍覆盖 `s1` |
| **`B2` (`s3`)** | SC (3 表 GEHL 6-bit 符号加法树 + 动态阈值比较) + ITTAGE (3 表标签匹配 + 间接目标覆写) | 7–8 级 | ~5.9 ns | `SC` 消费 `s2` 产出的 TAGE Provider/置信度；`ITTAGE` 仅在 FTB 标定为非返回 `JALR` 时触发 2 拍前端覆盖 |
| **`F0`** | 8-iTLB 组合命中 + 2-way FF Tag 读 + OpenRAM 地址 setup | 7–8 级 | ~6.0 ns | I$ 仅 64 Sets，VIPT 索引 `VA[10:5]` 直接驱动 OpenRAM，无需等 iTLB！ |
| **`F1` (半周期!)** | **OpenRAM `negedge clk` 读出 `dout0/1` → `posedge clk` 直接打拍** | **0 级!** | **~1.9 ns (半拍 ≤ 3.75 ns)** | **铁律：SRAM `dout` 后严禁接任何 Way-Mux 或对齐逻辑！** 同期并行完成 FF Tag 比较 |
| **`F2`** | 2:1 Way-Mux + 64b→2×32b RVC 切分对齐 + 快速分支预译码 | 8–9 级 | ~6.5 ns | 切分边界只看前两条有效指令的最低 2 bit (`!= 2'b11` 为 16b RVC) |
| **`D`** | 2× RVC 16→32 组合解压 + RV32IMA 译码 + 静态 CSR 权限检查 | 8–9 级 | ~6.4 ns | RVC 解压与主译码合并简化，避免串两套大译码器 |
| **`RN`** | sRAT 4 读 + 双槽内部 RAW 依赖旁路 + Freelist 2 分配 + 空间检查 | 8–9 级 | ~6.6 ns | sRAT 仅 32×6b，Checkpoint 并行直拷，Dispatch 满队列采用“整拍停或单发”简洁握手 |
| **`IQ`** | 3-CDB 6-bit 标签唤醒 + 8×8 年龄矩阵 Select + Ready 优先编码 | 8–9 级 | ~6.5 ns | **3 队列拆分（各 8 项）**，唤醒与挑选同拍完成以保住背靠背 1 拍 ALU 延迟 |
| **`RF`** | 64×32b PRF 6R 读出（4:1→4:1→4:1 三级 `mux4_2`） | 6–7 级 | ~5.5 ns | 独立占满 1 拍，杜绝把 PRF 读和 ALU 串在一起 |
| **`EX`** | 3-CDB 旁路 Mux → 32-bit 进位选择/Kogge-Stone ALU / 桶形移位 / BRU / AGU | 9–10 级 | ~7.0 ns | Yosys 禁用慢 `fa_2`/`maj3`；乘法走独立 3 拍流水线；分支比较与目标加法并行 |
| **`M1`** | 16-dTLB 组合命中 + 权限检查 + 8-SQ 地址 CAM + OpenRAM 地址 setup | 8–9 级 | ~6.7 ns | VIPT 索引 `VA[10:5]` 与 dTLB 并行；SQ 地址匹配输出按字节前递掩码 |
| **`M2`** | `posedge` 捕获 D$ `dout1`（前拍 `negedge` 出）→ Way-Mux + STLF 合并 + 符号扩展 | 7–8 级 | ~5.8 ns | Load 命中后在 `M2` 末广播非投机 CDB 唤醒（Load-to-Use = 3 拍，消除重放复杂度） |

> **分支误预测延迟核算**：从 `F0` 到 `EX0 (BRU)` 为 `F0→F1→F2→D→RN→IQ→RF→EX0`，若 `IBuffer` 无堆积最短 **7 拍**（`s2` 前端覆盖仅 **1 拍**！）。在 2-Wide 下每次后端误预测代价约 14 个发射槽，这正是引入香山式 `s1/s2` 覆盖 BPU + 4-Branch-Checkpoint（1 拍恢复 Rename/ROB，不等提交！）的高收益根源。

---

## 3. 前端详细架构（取指、2 级覆盖 BPU、FTQ、RVC 拼接）

### 3.1 取指情况与 RVC 跨边界处理（64-bit 双口取指窗口）

32 位架构支持 `RV32IMAC`（16-bit 压缩指令 + 32-bit 标准指令混排），最容易出 Bug 的是 **32-bit 指令跨 32-bit 字边界甚至跨 32B Cache Line 边界**。我们的工程级解法：

1. **硬件物理对齐窗口（利用 SKY130 `1RW1R` 双读口红利）**：
   - 每路 2 KB I-Cache 由 1 颗 `sky130_sram_2kbyte_1rw1r_32x512_8`（512×32b）构成。
   - 当 `F0` 取指地址为 `pc`（保证 2-byte 对齐，`pc[0]==0`）：
     - 若 `pc[4:2] != 3'b111`（非 Cache Line 末尾字）：**Port 0 读 `word_addr = pc[10:2]`，Port 1 读 `word_addr + 1`** → 同拍无条件拿到连续 **64 bit（4 个 halfword `H0, H1, H2, H3`）**！
     - 若 `pc[4:2] == 3'b111`（Cache Line 最后一个 32-bit 字）：只读当前行末尾 `H0, H1`（32 bit）；如果 `pc[1]==1` 且末尾半字 `H1[1:0] == 2'b11`（32-bit 指令的低 16 位跨到了下一个 Cache Line 或下一页！），`F2` 将该低 16 位暂存入 **16-bit `cross_line_buf`（连同其 `ftq_idx/offset` 与可能的原页无异常状态）**，下一拍取下一个 Cache Line（可能触发独立 iTLB/页错误，此时 `mtval = pc + 2` 精确符合 RISC-V 规范！）后在 `F2` 拼接成完整 32-bit 指令送入 `IBuffer`！
2. **2-Wide 切分规则（`F2` 级，每拍最多送出 2 条完整指令至 `IBuffer`）**：
   - 根据 `pc[1]` 选定起始半字流 `S[0..3]`（最多 4 个 16-bit 半字，若跨行或命中预测跳转点则截断有效半字数）：
     - **Inst 0**：若 `S[0][1:0] != 2'b11` → 16-bit RVC（占 1 半字，下条起点为 `S[1]`）；否则 → 32-bit `{S[1], S[0]}`（占 2 半字，下条起点为 `S[2]`）。
     - **Inst 1**：若剩余有效半字足够（且 Inst 0 未被预测跳转 taken）→ 同理切出 16-bit 或 32-bit Inst 1。
   - **最大有效带宽**：任意对齐组合（`32+32`、`32+16`、`16+32`、`16+16`）在行内均保证 **100% 满 2 条/拍**！

### 3.2 香山式 3 级覆盖 BPU（`uBTB + FTB + TAGE-SC-L + ITTAGE + RAS`）

完整汲取**香山南湖/昆明湖**多预测器协同架构，同时严格规避 `../ip/tage/rtl` 审计暴露的 6K FF useful bits、128b 组合异或树、PC-Path 缺陷与 commit-GHR 误恢复问题，并利用 **2 颗 `sky130_sram_1kbyte_1rw1r_32x256_8` (`0.38 mm²` 总面积)** 承载大表体（**Port 1 专供预测读、Port 0 专供提交训练写，零读写端口冲突！**）：

- **O(1) 增量折叠历史引擎 (Folded History CSR)**：
  - 维护全局分支历史 `GHR[79:0]` 与路径历史 `PHR[15:0]`，以及对应各 TAGE / SC / ITTAGE 表的增量折叠寄存器 `FH_idx` / `FH_tag`。每次预测仅做 **1 次移位 + 2 个 2-input XOR**。
  - FTQ 与 4-Branch-Checkpoint 仅保存压缩后的折叠历史快照（~64 bit，而非 `ip/tage` 的 592 bit），支持**前端 `s2/s3` 覆盖与后端 Execute 乱序误预测 1 拍精准回滚**！
- **`s1` 级（`B0`，0 空泡快速预测 + 启动大表 SRAM 读）**：
  - **16 项全相联 `uBTB`**（FF，FTB 预测块格式）：存 `{valid, pc_tag[15:1], br_slot0_off, br_slot1_off, tail_slot_type (BR/JAL/CALL/RET/IND_JMP), target[31:1], fast_taken}`。命中即同拍零空泡跳转！
  - 同步向 `FTB` / `TAGE` / `SC` / `ITTAGE` 的 OpenRAM Port 1 发出地址（该拍 `negedge clk` 推出数据，下拍 `B1` 初零逻辑锁存）。
- **`s2` 级（`B1`，1 拍高精度覆盖预测：`FTB + TAGE + Loop(L) + RAS`）**：
  - **`FTB`（64 项 2 路组相联 Fetch Target Buffer）**：香山标志性预测块结构！每个表项描述一个 64-bit 取指块内最多 **2 个条件分支槽 + 1 个尾部跳转槽 (`JAL/JALR/CALL/RET`)** 及精确 `fall_thru` 与 `target`，大幅减少 uBTB 容量缺失。
  - **`TAGE`（主条件方向预测器）**：Base Bimodal `512×2b` + **4 张 Tagged 表 `T1..T4`**（几何历史长度 `{8, 16, 36, 80}`，每表 `128 项 × (1b valid + 9b tag + 3b signed ctr + 1b useful)` ≈ `8.2 Kbit`）。`useful` 位存 SRAM 内、用后台单行周期衰减（每 256 次分支清 1 行）彻底消灭 `ip/tage` 的 6K FF 清零树！
  - **`Loop Predictor (L)`（16 项全相联 FF，仅 ~576 FFs / ~3.5 kGE）**：存 `{valid, tag[9:0], spec_cnt[9:0], trip_cnt[9:0], conf[2:0], age[2:0]}`。对固定/半固定次数循环（CoreMark、Dhrystone、内核内存拷贝与页表扫描），当 `conf >= 4` 且 `spec_cnt == trip_cnt` 时直接覆写 TAGE 准确预测跳出循环！
  - **`RAS`（8 层投机栈 + 提交备份指针）**：专攻函数返回 `JALR x0, x1/x5`；`CALL` 压 `pc + len`，`RET` 弹出并支持 Checkpoint 恢复。
  - **`s2` 覆盖**：若 `FTB / TAGE / Loop / RAS` 结果与 `s1` 不一致，拉高 `bpu_s2_override`，仅 1 拍气泡修正 FTQ 并回滚投机 GHR/RAS。
- **`s3` 级（`B2`，2 拍统计修正 + 间接跳转目标覆盖：`SC + ITTAGE`）**：
  - **`SC`（Statistical Corrector，精简 3 表 GEHL）**：消费 `s2` 产出的 TAGE Provider 计数器与置信度，叠加 3 张 6-bit 有符号偏置/短历史表（`SC_Bias 64×6b` + `SC_G1(L=4) 64×6b` + `SC_G2(L=12) 64×6b`，共 `1.15 Kbit`）做 4 输入 8-bit 符号求和并与自适应 `UpdateThreshold` 比较；专治弱统计相关分支（TAGE 容易抖动而偏置明显的分支），仅在低置信或总和越界时翻转 `s2` 决策！
  - **`ITTAGE`（Indirect Target TAGE，专攻非返回间接跳转 `JALR`）**：
    - 触发条件：当 `FTB` 标识当前块尾槽为非返回间接跳转（`JALR` 且非 `RET`，典型场景：Linux VFS 函数指针分派、C `switch` 跳转表、OpenSBI Trap 向量分派）。
    - 结构：默认目标取自 `FTB`，叠加 **3 张 Tagged 间接目标表 `IT1..IT3`**（历史长度 `{6, 16, 40}`，每表 `32 项 × (1b valid + 9b tag + 31b target + 2b ctr + 1b useful)` ≈ `4.2 Kbit`，与 `FTB/TAGE` 共享 2 颗 1KB OpenRAM 的富余行，或采用双 Bank 布局）。
    - 若 `ITTAGE` 命中且目标不同于 `s1/s2` 预测，拉高 `bpu_s3_override`，以 **2 拍前端代价替代 7 拍后端乱序清空**！
- **参数化双模式 (`BPU_PROFILE`)**：
  - `BPU_PROFILE = 0 (Lite)`：仅启用 `uBTB + Base Bimodal + RAS`（供 M1 极速联调核心后端与消融基线对比）；
  - `BPU_PROFILE = 1 (Full)`：完整启用 `uBTB + FTB + TAGE-SC-L + ITTAGE + RAS`（无缝插拔同一 FTQ 接口，零改动后端！）。
- **`F2` 快速预译码兜底**：若 `B0/B1/B2` 均冷缺失，但 `F2` 在指令流中发现无条件 `JAL` 或后向分支，立即发起 2 拍前端自重定向。

### 3.3 FTQ (16 项取指目标队列) 生命周期

完全贯彻香山 FTQ 核心哲学——**四指针环 (`bpuPtr`, `ifuPtr`, `decPtr`, `commPtr`)**：

| 字段 | 位宽 | 用途 |
|---|---:|---|
| `start_pc[31:1]` | 31 b | 该取指块起始半字对齐 PC（后端通过 `ftq_idx + offset` 重建任意指令完整 PC） |
| `cfi_valid / cfi_offset[1:0] / cfi_is_rvc` | 4 b | 块内预测控制流指令位置与长度 |
| `pred_taken / pred_target[31:1]` | 32 b | 预测跳转方向与目标地址 |
| `bpu_meta` (`provider[1:0], alt_diff, ghr_snap, ras_tos[2:0]`) | ~28 b | 提交时精准训练 uBTB/TAGE/RAS + 后端重定向恢复 |

- **后端重定向**：EX0 (BRU) 发现误预测 → 用 `ftq_idx` 查出原预测并立即将 `bpuPtr/ifuPtr/decPtr` 回退、恢复 GHR/RAS，送入正确 `redirect_pc`！
- **提交训练**：ROB 提交一条带 `ftq_end` 标记的指令时，推进 `commPtr`，将真实 `taken/target` 与保存的 `bpu_meta` 一起回传 BPU 更新 uBTB 与 TAGE。

---

## 4. 中端详细架构（2-Wide Decode, Rename & Dispatch）

### 4.1 2-Wide Decode (`D` 级)
- 从 `IBuffer` 队头最多弹出 2 条原始指令 + `{ftq_idx, ftq_offset, is_rvc, if_exc}`。
- 2 个独立组合 RVC 16→32 解压器（`ENABLE_RVC=0` 时直接直通）+ 2 个 RV32IMA 译码器。
- 译出统一微操作结构 `dec_uop_t`：`{rs1_en, rs1[4:0], rs2_en, rs2[4:0], rd_en, rd[4:0], imm[31:0], iq_sel[1:0] (ALU0/ALU1/MEM), fu_op, mem_size/sign, is_branch/jump/amo/csr/fence/sys, illegal_exc}`。
- **序列化指令识别**：`CSR*`, `MRET/SRET`, `SFENCE.VMA`, `FENCE.I`, `WFI`, `ECALL/EBREAK`, `LR/SC/AMO` 标记为 `is_serial=1`；这类低频系统指令始终路由到指定槽并在到达 **ROB 队头** 时才真正触发副作用，保证零投机污染。

### 4.2 2-Wide Rename (`RN` 级) 与 1 拍分支恢复机制

```text
               ┌──────────────────────────────────────────┐
Slot 0 (rs1,rs2,rd) ──►│  sRAT (32 x 6b, 4R2W)   │◄── Rollback (1-cyc from 4-Branch-Checkpoint)
Slot 1 (rs1,rs2,rd) ──►│  + Intra-Pair RAW Mux   │◄── Full Flush (1-cyc from aRAT on Trap/CSR)
               └────────────────┬─────────────────────────┘
                                │ (ps1, ps2, old_pd)
               ┌────────────────▼─────────────────────────┐
               │   32-Entry Circular Freelist (2-Alloc / 2-Free)  │
               │   + 64-bit PRF Ready Bitvector (busy_table)      │
               └──────────────────────────────────────────┘
```

- **物理寄存器 `p0` 永远映射到 `x0`**：写 `x0` 的指令不分配新物理寄存器（`pd=0, old_pd=0`），不消耗 Freelist！
- **双槽同拍内部依赖处理（经典超标量关键逻辑）**：
  - `Slot 1` 的 `rs1/rs2` 若等于 `Slot 0` 的有效 `rd (rd != 0)`：直接前递 `Slot 0` 新分配的 `pd0`（不读旧 sRAT）。
  - `Slot 1` 的 `old_pd` 若 `rd1 == rd0 != 0`：令 `old_pd1 = pd0`（于是 `Slot 0` 提交时释放原 `old_pd0`，`Slot 1` 提交时释放 `pd0`，完美零泄漏！），同拍 sRAT 写入由 `Slot 1` 胜出。
- **4 槽分支检查点 (4-Slot Branch Checkpoint)**：
  - 每当一条条件分支或 `JALR` 通过 `RN` 级时，从 4 个检查点槽中分配一个 `br_mask` (4-bit one-hot) 并单拍快照 `{sRAT, Freelist_head, SQ_tail, LQ_tail}`！
  - 每个飞行中的年轻指令在 IQ/ROB/LQ/SQ 中携带一个 **4-bit `br_dep_mask`**（表示它依赖于哪几个未决分支）。
  - **1 拍精准误预测恢复**：一旦 `EX0 (BRU)` 判定分支 `k` 误预测，全核广播 `br_kill_mask = (1 << k)`：
    - 所有 `IQ / RF / EX / LQ / SQ` 中 `br_dep_mask[k] == 1` 的指令**同拍清零**！
    - `sRAT / Freelist_head / ROB_tail / LQ_tail / SQ_tail` **同拍从 Checkpoint `k` 恢复**！
    - 若分支 `k` 预测正确，广播 `br_resolve_mask = (1 << k)` 清除所有指令的 `br_dep_mask[k]` 并回收 Checkpoint `k`！
  - 若 4 个 Checkpoint 全满，后续分支在 `RN` 级暂停 1–2 拍直到最老分支判决（极少发生，且彻底省去复杂的 ROB 逐拍回滚状态机！）。
- **异常/CSR 串行冲刷**：仅在 ROB 队头提交时发生，直接 `sRAT <= aRAT`、`Freelist` 重置为非 aRAT 全部 32 项（或直接复位成连续 32 项映射，1 拍完成！）。

### 4.3 2-Wide Dispatch 路由策略
- 两条指令按以下规则原子进入队列（支持“双发”或“仅发 Slot 0，Slot 1 留待下拍”，杜绝死锁）：
  - **纯 ALU 指令**：负载均衡动态路由至空闲项更多的 `IQ_ALU0` 或 `IQ_ALU1`（双 ALU 同拍分别入 `IQ_ALU0` 和 `IQ_ALU1`）。
  - **Branch / JAL / JALR**：固定路由至 **`IQ_ALU0`**（唯一 BRU）。
  - **MUL / DIV / REM / CSR / System**：固定路由至 **`IQ_ALU1`**（唯一 MDU + CSR 执行口）。
  - **LOAD / STORE / AMO / FENCE**：固定路由至 **`IQ_MEM`**（同时在 `LQ` 或 `SQ` 分配有序表项）。

---

## 5. 后端发射槽、PRF、ROB 与执行单元设计

### 5.1 三大独立发射槽 (3 Issue Slots) 与功能单元划分

| 发射槽 | 队列容量 | 绑定功能单元 | 延迟 | 所需 PRF 端口 | 特殊规则 |
|---|---:|---|---:|---|---|
| **Slot 0 (`IQ_ALU0`)** | **8 项** | `ALU0` + **`BRU`** | 1 拍 | `2R1W` | 负责全部条件分支、`JAL/JALR` 计算、目标校验与 1 拍 Checkpoint 重定向广播 |
| **Slot 1 (`IQ_ALU1`)** | **8 项** | `ALU1` + **`MDU`** + **`CSR/Sys`** | ALU 1 拍 / MUL 3 拍 / DIV 17–33 拍 | `2R1W` | `MUL/MULH*` 采用 3 拍流水线（Radix-4/部分积切拍满足 SKY130A 7.5 ns）；`DIV/REM` 采用基-2/基-4 迭代除法器；CSR/Sys 仅在到达 **ROB 队头** (`is_rob_head`) 时才允许发射 |
| **Slot 2 (`IQ_MEM`)** | **8 项** | **`AGU + LSU (Load/Store/AMO)`** | Load 命中 2 拍 (`M1+M2`) | `2R1W` | Store 发射后完成 `AGU + dTLB + SQ 写入`（不写 D$）；MMIO Load 与 `LR/SC/AMO` 仅在到达 **ROB 队头** 时才允许发射 |

### 5.2 唤醒、挑选与旁路网络 (Wakeup / Select / Bypass)
- **唤醒矩阵 (3-CDB Wakeup)**：
  - 每个 IQ 项仅跟踪 `rs1_rdy / ps1[5:0]` 与 `rs2_rdy / ps2[5:0]`。
  - **3 条唤醒广播通道**：
    1. `WKP0`: `ALU0/BRU` 在 `IQ` 选中当拍**提前 1 拍投机唤醒**（下拍进入 `RF` 时，生产者已在 `EX0` 算出结果，经 EX→EX 旁路无缝衔接，实现 **1 拍背靠背 ALU 依赖链**！）。
    2. `WKP1`: `ALU1` 同上 1 拍唤醒；`MDU`（多周期）在结果就绪前 1 拍广播唤醒。
    3. `WKP2`: `LSU Load` 在 **`M2` 确认 D$ 命中或 STLF 命中当拍**广播非投机唤醒（Load-to-Use 延迟 = 3 拍，但零 D$ Miss 投机唤醒重放 Bug！）。
- **挑选策略 (Oldest-First Age Matrix)**：
  - 每条 8 项 IQ 内部维护一个极轻量的 **8×8 上三角年龄矩阵**（仅 28 个触发器！），保证多个就绪项同时竞争时**最老指令优先发射**，兼顾最大关键路径推进与绝对无饥饿。
- **旁路网络 (Forwarding)**：
  - 在 `RF → EX` 边界提供 3 路 EX/WB 写回值旁路（`ALU0_res`, `ALU1_MDU_res`, `MEM_load_res`），并与 `busy_table` 一致，覆盖所有 1 拍背靠背与写读同拍场景。

### 5.3 32 项 ROB 与精确异常 / 提交设计
- **环形结构**：`head[4:0]`, `tail[4:0]`，双发射分配 `tail+0 / tail+1`，双提交退休 `head+0 / head+1`。
- **紧凑表项（每项 ~44 bit，全表仅 ~1,408 FFs）**：
  - `{valid, done, exc_valid, exc_code[3:0], rd_en, arch_rd[4:0], pd[5:0], old_pd[5:0], ftq_idx[3:0], ftq_offset[1:0], is_rvc, is_store, is_branch, is_serial, br_taken, is_ftq_end}`。
  - **异常 `tval` 压缩（香山技巧）**：全核仅保留 1 组 `{oldest_exc_valid, oldest_exc_rob_idx[4:0], oldest_exc_tval[31:0]}`，仅当更老指令发生异常时覆盖更新，省去 `32×32 = 1,024` 个触发器！
- **双提交约束 (2-Wide Commit)**：
  - `Slot 0 (head)`：`valid && done` 且无挂起中断时提交；若带 `exc_valid` 或 `is_serial`，则**同拍禁止 Slot 1 提交**，由 `Slot 0` 独占触发 Trap / CSR / Flush。
  - `Slot 1 (head+1)`：仅当 `Slot 0` 正常无异常提交、且 `Slot 1` 满足 `valid && done && !exc_valid && !is_serial`、且 `Slot 0` 和 `Slot 1` 不都是 Store（限制每拍最多提交 1 条 Store 进 SQ Drain，简化 D$ Port 0 接口！）时，双提交成功！
- **RVFI 退休观测口**：ROB 提交的 0/1/2 条指令每拍输出完整 `rvfi_valid[1:0]` 退休记录（含从 FTQ 读回的 PC、写回数据与内存访存轨迹），直连 Verilator/VCS Lockstep Golden ISS！

---

## 6. MemBlock 详细架构（乱序 LSQ + 一致性 Sv32 MMU + VIPT Write-Back Cache）

### 6.1 乱序 Load/Store Queue (`8-LQ` + `8-SQ`)
- **分配**：在 `RN` 级按程序序分配 `lq_idx[2:0]` 或 `sq_idx[2:0]`；每条 Load 记录它出生时最新的 `sq_tail_snap`（精确界定哪些 Store 比自己老）。
- **Store 生命周期**：
  1. `EX2 (AGU) → M1 (dTLB)`：乱序完成地址计算与 Sv32 翻译；若发生 Store Misaligned / Access / Page Fault，立即向 ROB 写回 `done + exc`；若合法，将 `{paddr[31:0], data[31:0], wstrb[3:0], addr_valid=1}` 填入 `SQ[sq_idx]` 并标记 ROB `done=1`（**绝不提前修改 D$ 或主存！**）。
  2. `CM`：ROB 提交该 Store → 置 `SQ[sq_idx].committed = 1`。
  3. **后台 Drain**：`SQ` 队头已提交表项按序写入 **D-Cache Port 0 (`1RW`, 4-bit `wmask0`)**（若命中直接单拍写脏；若 Miss 发起 Allocate Refill；若 `paddr[31]==0` 则走 Uncached MMIO 总线）。
- **Load 生命周期与内存消歧 (Disambiguation + STLF)**：
  1. **保守-高效消歧（v1 主线）**：当 Load 发射进入 `M1` 时，并发查 `dTLB` + `D$ Port 1` + `SQ` 中全部比自己老的表项：
     - 若存在任意比自己老的 Store 尚未算出地址 (`!addr_valid`)：Load 在 `LQ` 挂起等待（零误猜测重放复杂度，覆盖 ~90% 乱序收益！）。
     - 若存在比自己老的 Store 地址重叠：
       - **完全覆盖**（最年轻匹配的 Older Store 的 `wstrb` 完全包含 Load 所需字节）：**直接 Store-to-Load Forwarding (STLF)**，无需等 D$！
       - **部分字节重叠**（如先 `SB` 后 `LW`）：Load 在 `LQ` 等待该 Older Store 提交刷入 D$ 后再重发（极少见，彻底杜绝复杂多表项字节拼接 Bug！）。
     - 若无重叠：直接采纳 `M2` 拍 D-Cache 读出结果写回 PRF 与 ROB！
  2. **D-Cache Miss 处理**：`M2` 发现 D$ Miss 时，将请求挂入 **1-Entry Non-Blocking Miss Buffer (MSHR)**（单 MSHR + Hit-Under-Miss：允许后续不冲突的 D$ Hit Load 或已提交 Store Hit 继续推进，同时 MSHR 在后台完成 32B 脏行写回与 4×64b 突发 Refill，填回后唤醒挂在 `LQ` 中的该 Load！）。

### 6.2 自定义高性能 Sv32 MMU + 经 D-Cache 一致性 PTW

彻底解决审计中发现的 `VSP_TLB`/`VSP_MMU` 四大痛点：

1. **L1 iTLB (8 项) & L1 dTLB (16 项)**（参数化支持 `0/2/4/8/16` 项，供 MMU 消融实验）：
   - 全相联 FF，**0 拍组合命中**，**1 拍 II (`1.0 lookup/cyc`)**，4 KiB 优先于 4 MiB 巨页。
   - **实时直连 CSR**：权限检查直接使用核内实时 `satp.{MODE,ASID,PPN}`、`priv`、`mstatus.{MPRV,MPP,SUM,MXR}`，切换特权级或改 `SUM/MXR` 零周期生效、零 TLB 清空！
   - **`SFENCE.VMA (rs1, rs2)` 4 模式精确支持**：单拍按掩码清除 `ALL / ASID / VADDR / VADDR_ASID`（保留 `G=1` 项除非 `ALL`），同时置位 1-bit `walk_stale_q` 阻止任何在途旧 PTW 填回（彻底移除 `VSP_TLB` 会锁死 Linux 的 16-bit 饱和 Epoch！）。
   - **彻底修复 Linux 软件 A/D 无限缺页 Bug**：
     - PTW 返回 `A=0` 时：**直接上报 Page Fault，绝不写入 TLB**！
     - `STORE` 命中 dTLB 中 `A=1, D=0` 表项时：**不立刻报错，强制触发一次 PTW 重查**——若 Linux 已在内存中置 `D=1`，则原位覆盖更新 TLB 并放行；若仍为 `D=0`，上报 Store Page Fault！
2. **共享可取消 Sv32 PTW（移植 `VSP_PTW` 解码规则 + 经 D-Cache 一致性读 PTE）**：
   - 紧凑 3 状态融合 FSM（`IDLE → PTE_REQ → PTE_WAIT`，4K 页遍历仅 `2 + 2M` 拍，比 `VSP_PTW` 快 5 拍），支持分支误预测 `kill_i` 中途取消投机遍历！
   - **Write-Back D$ 一致性铁律**：PTW 读 32-bit 物理 PTE 时，**不绕过 D$ 直读 DRAM**，而是走 **`SQ 已提交表项嗅探 → L1 D-Cache 读口`**！因此：
     - Linux 修改页表写进 SQ/D$ 脏行后，PTW 永远读到最新 PTE，**100% 消除脏页表一致性 Bug**！
     - 热门页表目录自然缓存在 4 KB D$ 中，顺带白嫖一个高速 Page-Table Walk Cache！

### 6.3 原子指令 (`RV32A`) 与 `FENCE.I` 一致性方案
- **`LR.W / SC.W / AMO*`**：均标记 `is_serial=1`，在 **ROB 队头** 独占 `MEM` 通道执行。
  - `LR.W` 读取 D$（若 Miss 先 Refill）并置位核内 `resv_valid = 1, resv_paddr = paddr[31:2]`（任意 Trap / `SRET` / `MRET` / `SC.W` / 同地址外部或本地写均清除 `resv_valid`）。
  - `SC.W` 校验 `resv_valid && resv_paddr == paddr[31:2]`，成功则写 D$ 并返回 `0`，否则不写并返回 `1`。
  - `AMO*` 直接在 D$ 上原子完成 `Read (Hit/Refill) → ALU_AMO → Write Dirty`，天然与所有缓存读写强一致！
- **`FENCE.I`**：ROB 队头触发 → (1) 排空全部已提交 `SQ` 到 D$ → (2) D$ 执行 `CLEAN_ALL` 将全部脏行写回 RAM → (3) I$ 执行 `INVALIDATE_ALL` → (4) 冲刷前端流水线从 `pc + len` 重取！

---

## 7. 域间核心握手契约总览（Top 级连线边界）

所有模块接口一律采用**扁平打包信号（无 SV `interface`/`modport`）**，严守 Yosys 0.38 规范：

| 接口通道 | 源域 → 目的域 | 关键信号与握手语义 |
|---|---|---|
| `if_to_dec` (`IBuffer` 出队) | `u_frontend` → `u_midend` | `valid[1:0]`, `ready[1:0]` (支持单/双消费), `inst[1:0][31:0]`, `is_rvc[1:0]`, `ftq_idx[1:0][3:0]`, `ftq_off[1:0][1:0]`, `if_exc[1:0][3:0]` |
| `disp_to_be` (2-Wide Dispatch) | `u_midend` → `u_backend` + `u_memblock` | `disp_valid[1:0]`, `disp_ready[1:0]`, `uop[1:0]` (含 `ps1/ps2/pd/old_pd/rob_idx/br_dep_mask/lq_idx/sq_idx/ftq_idx`) |
| `iq_to_mem` (Slot 2 发射) | `u_backend` → `u_memblock` | `mem_iss_valid`, `mem_iss_uop`, `rs1_val[31:0]`, `rs2_val[31:0]`, `rob_head_idx[4:0]` |
| `be_cdb` (3-CDB 写回与唤醒) | `u_backend` + `u_memblock` → 全后端 | `wkp_valid[2:0]`, `wkp_pd[2:0][5:0]`; `wb_valid[2:0]`, `wb_pd[2:0][5:0]`, `wb_data[2:0][31:0]`, `wb_rob_idx[2:0][4:0]`, `wb_exc[2:0]` |
| `br_redirect` (1 拍分支恢复) | `u_backend (BRU)` → `u_frontend` / `u_midend` / `u_backend` / `u_memblock` | `br_mispred`, `br_resolve`, `br_slot_mask[3:0]`, `br_ftq_idx[3:0]`, `br_target_pc[31:0]`, `br_taken` |
| `trap_flush` (全局提交冲刷) | `u_backend (ROB/CSR)` → 全核 | `flush_valid`, `flush_pc[31:0]`, `sfence_valid/scope/vaddr/asid`, `fencei_valid`, 实时 CSR 总线 (`satp`, `priv`, `mstatus_*`) |
| `commit_to_ftq_sq` (提交广播) | `u_backend (ROB)` → `u_frontend (FTQ)` + `u_memblock (SQ)` | `comm_valid[1:0]`, `comm_ftq_end[1:0]`, `comm_br_taken[1:0]`, `comm_store_valid`, `comm_sq_idx[2:0]` |
| `cpu_mem_bus` (双端口物理总线) | `u_frontend (I$)` + `u_memblock (D$/Uncached)` → `u_mem_xbar` | 轻量 64-bit 突发通道（Refill 4×64b / Writeback 4×64b）+ 32-bit Uncached MMIO 通道，互不阻塞 |

---

## 8. 预估 SKY130A 全芯片面积与模块规模清单

基于 `sky130_fd_sc_hd` 实测密度（`1 GE = 3.7536 µm²`，60% 可绕通利用率下 `~6,300 µm²/kGE`）：

| 子系统 | 预计核心 RTL 代码量 | 预计标准单元规模 | 预计 SKY130A 芯片占比 |
|---|---:|---:|---:|
| `u_frontend` (uBTB + FTB + TAGE-SC-L + ITTAGE + RAS + 16-FTQ + IFU + I$ Ctrl + 8-iTLB + 8-IBuf) | ~2,600 LOC | ~32 kGE | ~0.20 mm² (+ 2×2KB I$ SRAM `0.57 mm²` + 2×1KB BPU SRAM `0.38 mm²`) |
| `u_midend` (2×RVC/Decode + sRAT/aRAT/4-Chkpt + Freelist + Dispatch) | ~1,000 LOC | ~18 kGE | ~0.11 mm² |
| `u_backend` (32-ROB + 64×32b `6R3W` PRF + 3×8-IQ + 2×ALU/BRU/MDU + CSR) | ~2,200 LOC | ~46 kGE | ~0.29 mm² |
| `u_memblock` (8-LQ + 8-SQ + 16-dTLB + PTW + WB D$ Ctrl + 1-MSHR + AMO) | ~1,800 LOC | ~24 kGE | ~0.15 mm² (+ 2×2KB D$ SRAM `0.57 mm²`) |
| `u_uncore` (Burst Xbar + CLINT + PLIC + NS16550A + SysCon) | ~900 LOC | ~8 kGE | ~0.05 mm² |
| **总计 (`CoreKernel-O2` 完整香山级前端 + Linux OoO SoC)** | **~8,500 LOC** | **~128 kGE** | **~0.80 mm² 逻辑 + 1.52 mm² SRAM + PDN/通道 ≈ `2.5–2.8 mm²` (`1.65×1.65 mm`)** |

*(注：若在 M5 同时运行无 SRAM 宏的纯逻辑 `Core-Only` LUT4 对比，可在 `Yosys 0.38` 中精确拆分输出 Core Logic / BPU(uBTB/TAGE/SC/Loop/ITTAGE) / Cache / MMU 各分项 LUT4 面积，便于与 Astra `~7000 LUT4` 做逐项透明剖析。)*

---

## 9. 子块解耦与子代理并行工程方案（像真实芯片团队一样分工调试）

为避免把 8,500 行乱序处理器搅成一锅粥，我们在 **M0 阶段先冻结全局头文件 `rtl/inc/core_defs.svh` 与域间扁平端口契约**，将整颗芯片拆为 **5 个拥有独立 Testbench、独立 Yosys 综合门禁的子工程**，必要时随时派专项子代理针对单一子块深度迭代、调优与除错：

| 子块编号与所有权 | 独立验证 / 调优闭环 | 并行协作价值 |
|---|---|---|
| **Block A: `core_bpu_ftq`**<br>(`uBTB + FTB + TAGE-SC-L + ITTAGE + RAS + FTQ`) | 1. 独立 **C++ Trace-Driven BPU 评测台**（跑真实分支 Trace，量化对比 `uBTB` / `TAGE` / `TAGE-SC` / `TAGE-SC-L` / `+ITTAGE` 的 MPKI）；<br>2. RTL vs C++ 逐周期预测等价检查 + 随机乱序分支 Checkpoint 回滚压测；<br>3. 独立 Yosys 0.38 综合与 SKY130A `B0/B1/B2` 时序验收 | **主线不阻塞**：M1 主干先用 `BPU_PROFILE=0` (`uBTB+RAS`) 跑通乱序后端与 `riscv-tests`；与此同时专项 BPU 子代理集中精力打磨调试 `TAGE-SC-L + ITTAGE`，达标后无缝切 `BPU_PROFILE=1` 插入同一 FTQ 端口！ |
| **Block B: `core_ifu_icache`**<br>(`IFU + 4KB VIPT I$ + RVC Cross-Line Aligner + IBuffer`) | 穷举 16b/32b 对齐组合、跨 Cache Line / 跨页 RVC 缺页 (`mtval=pc+2`)、OpenRAM `negedge` 半拍捕获、投机 `kill_i` 与 `FENCE.I` 回归 | 彻底提前根除 RV32C 跨界取指这一乱序核头号暗坑 |
| **Block C: `core_midend_backend`**<br>(`Decode + Rename/4-Chkpt + 64-PRF + 3×8-IQ + 32-ROB + ALU/BRU/MDU + CSR`) | 接理想低延迟 Mock-Mem + **RVFI Lockstep Golden ISS** 跑百万条随机乱序指令 + `riscv-tests` (`ui/um/ua/uc/mi`) | 纯化后端调试，零 Cache/MMU 干扰快速定位重命名/唤醒/Checkpoint 缺陷 |
| **Block D: `core_memblock`**<br>(`8-LQ/8-SQ + STLF + iTLB/dTLB + Fused PTW + 4KB WB D$ + 1-MSHR + AMO`) | 随机访存一致性 Fuzzer（STLF 全覆盖/部分重叠、Hit-Under-Miss、脏页表 PTW 读取、A/D 陷阱与原位刷新、`LR/SC/AMO`、`SFENCE.VMA`、`FENCE.I`）对比黄金内存模型 | 把最难的虚存与写回一致性在进系统前单独打穿 |
| **Block E: `core_uncore_linux` & PPA**<br>(`Xbar + CLINT + PLIC + NS16550A + Linux + LUT4 + SKY130A PnR`) | 全芯片集成、OpenSBI + Linux RV32 + BusyBox 交互启动、TLB/BPU 全维度消融报表、Yosys LUT4 + OpenROAD/Magic/Netgen 物理签核 | 专注系统级集成、性能剖析与最终物理版图签核 |
