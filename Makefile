# SPDX-License-Identifier: MIT
# CoreKernel-O2 Top-Level Build, Verification & PPA Makefile

ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))

include $(ROOT_DIR)/config/tools.mk
include $(ROOT_DIR)/rtl/files.mk

VERILATOR_LINT_FLAGS := --lint-only -Wall -I$(RTL_INC_DIR)

.PHONY: help doctor hygiene setup-tools lint lint-soc test-m0 test-dft build-soc \
        synth-lut4-m0 synth-sky130-m0 synth-cpu-sky130 synth-cpu-lut4 \
        vcs-lint-m0 vcs-soc smoke clean

help:
	@echo "CoreKernel-O2 Targets:"
	@echo "  make doctor           - Check EDA, PDK, OpenRAM, VCS, and RISC-V toolchains"
	@echo "  make hygiene          - Check zero hardcoded paths, zero bad binaries, zero broken links"
	@echo "  make setup-tools      - Zero-sudo install of local riscv-none-elf-gcc + dtc + sv2v"
	@echo "  make lint             - Verilator strict lint on M0 foundation RTL"
	@echo "  make lint-soc         - Verilator strict lint on full CoreKernel-O2 SoC"
	@echo "  make test-m0          - Verilator C++17 unit tests for M0 primitives"
	@echo "  make build-soc        - Build full-chip Verilator C++17 SoC + RVFI Diff-Test simulator"
	@echo "  make vcs-soc          - Synopsys VCS 2018.09 compile of full CoreKernel-O2 SoC"
	@echo "  make synth-cpu-sky130 - Yosys 0.38 SKY130A synthesis of core_cpu_asic_top"
	@echo "  make synth-cpu-lut4   - Yosys 0.38 LUT4 synthesis of core_cpu_asic_top (secondary ref)"
	@echo "  make smoke            - Run M0 triple-tool smoke gate"
	@echo "  make clean            - Remove build/ artifacts only"

doctor:
	@$(PYTHON) $(ROOT_DIR)/scripts/doctor.py

hygiene:
	@$(PYTHON) $(ROOT_DIR)/scripts/check_hygiene.py

setup-tools:
	@bash $(ROOT_DIR)/scripts/setup_toolchain.sh

lint: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	$(VERILATOR) $(VERILATOR_LINT_FLAGS) --top-module core_m0_smoke_top $(RTL_M0_SMOKE)
	@echo "[verilator:lint-m0] PASS"

lint-soc: $(RTL_HEADERS) $(RTL_SOC_TOP) $(RTL_CPU_ASIC) $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv
	$(VERILATOR) $(VERILATOR_LINT_FLAGS) -Wno-UNUSED --top-module soc_sim_wrap \
		$(RTL_SOC_TOP) $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv
	$(VERILATOR) $(VERILATOR_LINT_FLAGS) -Wno-UNUSED --top-module core_cpu_asic_top \
		$(RTL_CPU_ASIC)
	@echo "[verilator:lint-soc] PASS"

M0_OBJ_DIR := $(BUILD_DIR)/verilator/m0_smoke
M0_SIM_BIN := $(M0_OBJ_DIR)/Vcore_m0_smoke_top

test-m0: $(RTL_HEADERS) $(RTL_M0_SMOKE) $(ROOT_DIR)/dv/unit/m0_primitives_tb.cpp
	@mkdir -p $(M0_OBJ_DIR)
	$(VERILATOR) --cc --exe -Wall -I$(RTL_INC_DIR) \
		--Mdir $(M0_OBJ_DIR) --top-module core_m0_smoke_top \
		-CFLAGS "-std=c++17 -O2" \
		$(RTL_M0_SMOKE) $(ROOT_DIR)/dv/unit/m0_primitives_tb.cpp
	$(MAKE) -C $(M0_OBJ_DIR) -f Vcore_m0_smoke_top.mk
	$(M0_SIM_BIN)

DFT_OBJ_DIR := $(BUILD_DIR)/verilator/dft_mbist_jtag
DFT_SIM_BIN := $(DFT_OBJ_DIR)/Vtb_dft_mbist_jtag

test-dft: $(RTL_HEADERS) $(RTL_CPU_ASIC) $(ROOT_DIR)/dv/tb/tb_dft_mbist_jtag.sv $(ROOT_DIR)/dv/tb/tb_dft_mbist_jtag.cpp
	@mkdir -p $(DFT_OBJ_DIR)
	$(VERILATOR) --cc --exe -Wall -Wno-UNUSED -DSIM_OPENRAM_NEGEDGE -I$(RTL_INC_DIR) \
		--Mdir $(DFT_OBJ_DIR) --top-module tb_dft_mbist_jtag \
		-CFLAGS "-std=c++17 -O2" \
		$(RTL_CPU_ASIC) $(ROOT_DIR)/dv/tb/tb_dft_mbist_jtag.sv $(ROOT_DIR)/dv/tb/tb_dft_mbist_jtag.cpp
	$(MAKE) -j4 -C $(DFT_OBJ_DIR) -f Vtb_dft_mbist_jtag.mk
	$(DFT_SIM_BIN)

SOC_OBJ_DIR ?= $(BUILD_DIR)/verilator/soc_default
SOC_GFLAGS  ?=
SOC_SIM_BIN := $(SOC_OBJ_DIR)/Vsoc_sim_wrap

build-soc: $(RTL_HEADERS) $(RTL_SOC_TOP) $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv $(ROOT_DIR)/dv/verilator/soc_tb.cpp
	@mkdir -p $(SOC_OBJ_DIR)
	$(VERILATOR) --cc --exe -O3 --x-assign fast --x-initial fast -Wno-UNUSED -Wno-WIDTH \
		-I$(RTL_INC_DIR) $(SOC_GFLAGS) \
		--Mdir $(SOC_OBJ_DIR) --top-module soc_sim_wrap \
		-CFLAGS "-std=c++17 -O3 -I$(ROOT_DIR)/dv/iss" \
		$(RTL_SOC_TOP) $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv $(ROOT_DIR)/dv/verilator/soc_tb.cpp
	$(MAKE) -j4 -C $(SOC_OBJ_DIR) -f Vsoc_sim_wrap.mk
	@echo "[verilator:build-soc] BUILT $(SOC_SIM_BIN)"

synth-lut4-m0: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	@bash $(ROOT_DIR)/syn/check_yosys.sh lut4 core_m0_smoke_top \
		$(YOSYS) $(RTL_INC_DIR) $(PDK) $(BUILD_DIR)/syn $(RTL_M0_SMOKE)

synth-sky130-m0: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	@bash $(ROOT_DIR)/syn/check_yosys.sh sky130 core_m0_smoke_top \
		$(YOSYS) $(RTL_INC_DIR) $(PDK) $(BUILD_DIR)/syn $(RTL_M0_SMOKE)

synth-cpu-sky130: $(RTL_HEADERS) $(RTL_CPU_ASIC)
	@bash $(ROOT_DIR)/syn/check_yosys.sh sky130 core_cpu_asic_top \
		$(YOSYS) $(RTL_INC_DIR) $(PDK) $(BUILD_DIR)/syn_cpu $(RTL_CPU_ASIC)

synth-cpu-lut4: $(RTL_HEADERS) $(RTL_CPU_ASIC)
	@bash $(ROOT_DIR)/syn/check_yosys.sh lut4 core_cpu_asic_top \
		$(YOSYS) $(RTL_INC_DIR) $(PDK) $(BUILD_DIR)/syn_cpu $(RTL_CPU_ASIC)

VCS_M0_DIR := $(BUILD_DIR)/vcs/m0_smoke
vcs-lint-m0: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	@mkdir -p $(VCS_M0_DIR)
	cd $(VCS_M0_DIR) && $(VCS) -full64 -sverilog -timescale=1ns/1ps \
		+incdir+$(RTL_INC_DIR) \
		-LDFLAGS $(VCS_LDFLAGS) \
		-Mdir=$(VCS_M0_DIR)/csrc \
		-l compile.log \
		-o $(VCS_M0_DIR)/simv $(RTL_M0_SMOKE)
	@echo "[vcs:lint] PASS (log: $(VCS_M0_DIR)/compile.log)"

VCS_SOC_DIR := $(BUILD_DIR)/vcs/soc
vcs-soc: $(RTL_HEADERS) $(RTL_SOC_TOP) $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv
	@mkdir -p $(VCS_SOC_DIR)
	$(VCS) -full64 -sverilog -timescale=1ns/1ps \
		+incdir+$(RTL_INC_DIR) \
		-LDFLAGS $(VCS_LDFLAGS) \
		-Mdir=$(VCS_SOC_DIR)/csrc \
		-l $(VCS_SOC_DIR)/compile.log \
		-o $(VCS_SOC_DIR)/simv $(RTL_SOC_TOP) $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv
	@echo "[vcs:soc] PASS (log: $(VCS_SOC_DIR)/compile.log)"

smoke: doctor lint test-m0 synth-lut4-m0 synth-sky130-m0 vcs-lint-m0
	@echo "=== M0 TRIPLE-TOOL SMOKE GATE PASSED ==="

clean:
	@if [ "$(BUILD_DIR)" = "/" ] || [ -z "$(BUILD_DIR)" ]; then \
		echo "Refusing unsafe clean of BUILD_DIR='$(BUILD_DIR)'"; exit 1; \
	fi
	rm -rf "$(BUILD_DIR)"
