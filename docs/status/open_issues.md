# CoreKernel-O2 风险与阻塞登记（Open Issues）

> 稳定编号登记已知集成风险、已修复缺陷与下阶段演进项；解除后标注关闭原因与验证依据。

| ID | 级别 | 模块 | 现象 / 风险描述 | 处置方案 / 解除条件 | 状态 |
|---|---|---|---|---|---|
| **CK-001** | 高 | `core_bus_xbar` + `core_bootrom` | `core_icache` 复位取指 `0x0000_1000` 需从真实 BootROM 读取而非主 RAM。 | 为 `core_bootrom` 增加独立 Port B 取指口，`core_bus_xbar` Plane 1 增加 `ARB_IC_ROM` 路由；已通过全部裸机测试与 Linux 5.0 启动验证。 | Resolved |
| **CK-002** | 高 | `core_rob` + `core_cpu_top` | `core_rob` 原先在 `do_comm0` 下才发 `fencei_valid` 导致与 `core_memblock` 互锁；且需保证 `D$ CLEAN_ALL -> I$ INV -> ROB Commit` 顺序。 | 在 `core_rob` `wait_fencei` 期间独立发 `fencei_valid`，在 `core_cpu_top` 增加 3 态有序定序器；`priv_sv32_test` Test 1 自修改代码双工具 100% 通过。 | Resolved |
| **CK-003** | 中 | `core_dcache` + TB | `core_dcache` 4-beat 脏行写回维持 32B 行基址（符合 `core_mem_defs.svh` 契约），TB RAM 初始未递增 `wr_beat`。 | 修正 `soc_tb.cpp` 与 `vcs_soc_tb.sv` 写突发 `wr_beat` 偏移；脏行写回与 `FENCE.I` 双工具通过。 | Resolved |
| **CK-004** | 中 | `pnr` (SKY130A) | 单块平铺（Flat）全核 `core_cpu_asic_top` 详细布线耗时过长，且 v1.0 跨模块反馈长链与 `buf_1` 链压低全核主频至 `SS 22.7–31.4 MHz / TT 45.4–60.1 MHz`。 | **v1.1 已完成核心突破**：建成 SHA-256 增量并行综合（`11.1×` 冷 / `68.1×` 热）与 5 阶段 `.odb` 检查点 P&R、交付 4 颗 `sky130_ck_hs` 自研高速单元（全 `Magic DRC=0` / `Netgen LVS=MATCH`）、完成 10 轮关键路径修复将全核 3-Corner Post-Synth 推升至 **`TT 113.9 / SS 58.0 / FF 177.3 MHz`**（`TT TNS` 降 `791×` 至 `-130.2 ns`）、混合单元 `core_alu` 全签核 `DRV=0 / DRC=0 / LVS=MATCH`，并完成 100% 层次保留的整芯合法布局（Post-Place SS `14.8 -> 30.4 MHz`）。剩余 v1.2 演进项：4 宏分层全芯片详布（DRT）与带复位 `dfrtp_fast` 冲刺 `160–200 MHz TT`。 | Mitigated (v1.1) |
| **CK-005** | 低 | `core_uart16550` | 物理 `uart_tx` 串口移位慢会导致 Linux 仿真打印忙等。 | 已实现双通路（真实 `../ip/uart` 物理引脚 + 即时 `THRE` 与 `sim_tx/rx` 旁路），已完整运行 OpenSBI + Linux 5.0 + BusyBox 交互式串口。 | Resolved |
| **CK-006** | 高 | `core_rob` + `core_ftq` | 8B 取指块中段分支预测错误时，`is_ftq_end=0` 导致提交后 `comm_ptr` 未推进，连续 16 次误预测后 FTQ 满死锁。 | 在 `core_rob` 改为 `comm_ftq_end_o = is_ftq_end \| br_mispred_q`；解除死锁并恢复全部 BPU 训练。 | Resolved |
| **CK-007** | 高 | `core_ftq` + `core_bpu` | `BPU_PROFILE=1` 下 `IFU` 提前取出未经 `s2/s3` 覆盖定型的 FTQ 块，导致 ITTAGE `s3_override` 覆写 `start_pc` 后 `IBuf` 残留旧目标指令。 | v1.0 在 `core_ftq` 仅向 IFU 释放严格老于 `s2/s3` 的定型条目（彻底消除脏取指）；v1.1 可改为 `ftq_gen` 投机冲刷标签消除 1–2 拍前端气泡。 | Resolved (v1.0) |
| **CK-008** | 高 | `core_bpu_ubtb` + `core_ifu` | 14-bit uBTB 标签在 32 KB 跨度下发生别名碰撞，且 Linux `fork/exec` VA 复用会产生幽灵分支。 | 三重防线：`uBTB`/`FTB` 扩至完整 31-bit PC 标签 + `core_ifu` F2 预译码幽灵分支即刻自重定向 + 提交期毒化清除；通过全程 Linux 5.0 + BusyBox `fork/exec`。 | Resolved |
| **CK-009** | 高 | `core_midend_backend` | `rfm_uop_q` 在 `!mem_iss_ready_i` 保持期间遇非误预测分支解析未清除 `br_dep_mask`，复用 `chkpt_id` 时误杀老 Store 导致 SQ 死锁。 | 在 `core_midend_backend.sv` 保持分支补齐 `rfm_uop_q.br_dep_mask &= ~chkpt_mask`；审计确认全核其余寄存器均同步清除。 | Resolved |
| **CK-010** | 高 | `core_iq` + `core_midend_backend` | `sq_empty_i==0` 时用 `rob_head_idx_o ^ 5'h1F` 门控序列化指令，会在 32-ROB 内误匹配年轻投机序列化指令并锁死粘滞寄存器 `iq1_serial_busy_q`（导致 Linux `0xc000b4c8` 死锁）。 | 在 `core_iq` 增加显式 `serial_allow_i` 门控并移除粘滞寄存器 `iq1_serial_busy_q`（改由 `rf1/ex1` 组合判定）；彻底消除死锁。 | Resolved |
| **CK-011** | 高 | `core_rob` | `take_irq` 原先允许在 ROB 队头已有 `is_serial` 指令（如 `csrs sstatus, s1` 开启 `SIE`）已于 EX1 执行完但尚未提交时抢占中断，导致 `sepc` 指回 CSR 指令本身并破坏 Linux `local_irq_restore`。 | 在 `core_rob.sv` 限制 `take_irq` 不得打断 `meta_q[h0].is_serial \|\| sys_pend_q \|\| wait_fencei`；800 万条 Linux 5.0 锁步 Diff-Test `diff_err=0` 且全程启动至 BusyBox `/ #` 通过。 | Resolved |
| **CK-012** | 低 | `core_ifu` + `core_icache` | 16-bit RVC 8B 取指块吐两拍时存在 1 拍 F2→F0 反压气泡（RVC 峰值 IPC `1.33` vs 32-bit 峰值 `1.986`）；且 4 KB I$ 在 Linux `initramfs` 解压阶段缺失较高（`114 MPKI`）。 | 登记为 v1.1 IPC 优化项：F1→F2 补 1-entry 预取缓冲 + I$ 增补零面积代价的 Next-Line 预取器。 | Open (v1.1) |
