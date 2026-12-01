# CoreKernel-O2 接手约定（AGENTS.md）

> 面向接手本项目的 Agent 与项目所有者。架构与规格真源见 [SPEC.md](docs/SPEC.md) 与 [MICROARCH_TOP_BREAKDOWN.md](docs/MICROARCH_TOP_BREAKDOWN.md)；当前验收状态与实测指标唯一真源见 [docs/status/current.md](docs/status/current.md)；风险与阻塞台账见 [docs/status/open_issues.md](docs/status/open_issues.md)。

## 1. 仓库定位与跨目录红线

- **目标**：面向 **SKY130A 130 nm ASIC** 的 32-bit 2-Wide Out-of-Order RISC-V Linux 处理器核 `CoreKernel-O2`（`RV32IMAC_Zicsr_Zifencei` + `M/S/U` + `Sv32`，无 FPU，3-Stage Overriding `uBTB+FTB+TAGE-SC-L+ITTAGE+RAS` + `16-FTQ` + `32-ROB` + `3×8 IQ` + `8-LQ/8-SQ` + 4 KB VIPT I$/D$）。
- **跨目录红线（沿用 `../WORKSPACE_INDEX.md`）**：
  - 仅**只读引用** `../ip/uart/rtls/{uart_tx.v, uart_rx.v}`，严禁修改/重命名 `../VSP/`、`../ip/`、`../simple_serdes_fork1/` 等同级仓库。
  - **严禁硬编码本机绝对路径**（如 `/home/<user>/...`）进任何受追踪脚本、Makefile 或文档；统一使用相对路径、`Path(__file__)`、环境变量（`PDK_ROOT`）或 git-ignored 本机配置。

## 2. 环境与一键门禁

| 项目 | 解析方式与验收命令 |
|---|---|
| 本机工具链 | 零 sudo 安装至 git-ignored `.tools/`：`bash scripts/setup_toolchain.sh`（`riscv-none-elf-gcc 15.2.0`、`dtc 1.5.0`、`sv2v v0.0.11`） |
| 环境自检 | `python3 scripts/doctor.py`（必须 `FAIL=0`） |
| 仓库卫生 | `python3 scripts/check_hygiene.py`（阻断硬编码路径、断链与源码区残留产物） |
| 三工具 RTL 门禁 | Verilator 4.028（`-Wall`）+ `sv2v -> Yosys 0.38`（SKY130A OpenRAM 黑盒 + 可选 LUT4）+ Synopsys VCS 2018.09（`-LDFLAGS -Wl,--no-as-needed`） |

## 3. 工程纪律（从同工作区 `simple_serdes_fork1` 模板沿用并面向 CPU 深化）

1. **契约冻结优先**：跨子块结构体与常量唯一定义在 `rtl/inc/{core_defs,core_csr_defs,core_mem_defs}.svh`，由 Top 架构师统一维护；并行子代理按严格文件所有权开发，不得越界修改公共头文件或其他子块源码。
2. **证据与状态分离**：
   - “仿真跑完 / 编译通过 / 综合成功” $\neq$ “功能或时序签核通过”；
   - 每类实测数字只维护在 [docs/status/current.md](docs/status/current.md) 与机器可读台账 `results/catalog/*.json`，不在 README/SPEC/计划里重复抄数。
3. **真源与产物分离**：
   - 入库：源码（`rtl/`、`dv/`、`sw/bootrom/`、`syn/`、`pnr/*.py`）、文档（`docs/`）、技能（`.agents/skills/`）与轻量台账/版图图（`results/catalog/*.json`、`results/plots/*.png`）。
   - 严禁入库（已在 `.gitignore`）：`build/`、`.tools/`、`pnr/work/`、`sw/linux/images/` 及任何 `.gds/.def/.spef/.ext/.fsdb/.vpd/.vcd/.elf`。
4. **项目级工程技能**：见 [`.agents/skills/rv32-ooo-triple-tool-rtl/SKILL.md`](.agents/skills/rv32-ooo-triple-tool-rtl/SKILL.md)（沉淀了本机 `sv2v v0.0.11`、OpenRAM `negedge`、VCS 2018 链接、OoO RVFI Diff-Test 与 SKY130A PnR 的全部避坑防线）。
