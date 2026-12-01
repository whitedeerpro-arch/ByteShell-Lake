# SPDX-License-Identifier: MIT
# CoreKernel-O2 Top-Level Build, Verification & PPA Makefile

ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))

include $(ROOT_DIR)/config/tools.mk
include $(ROOT_DIR)/rtl/files.mk

VERILATOR_LINT_FLAGS := --lint-only -Wall -I$(RTL_INC_DIR)
VERILATOR_SIM_FLAGS  := --cc --exe --build -Wall -Wno-DECLFILENAME -I$(RTL_INC_DIR) \
                        -CFLAGS "-std=c++17 -O2"

.PHONY: help doctor setup-tools lint test-m0 synth-lut4-m0 synth-sky130-m0 vcs-lint-m0 smoke clean

help:
	@echo "CoreKernel-O2 Targets:"
	@echo "  make doctor          - Check EDA, PDK, OpenRAM, VCS, and RISC-V toolchains"
	@echo "  make setup-tools     - Zero-sudo install of local riscv-none-elf-gcc + dtc into .tools/"
	@echo "  make lint            - Verilator strict lint on M0 foundation RTL"
	@echo "  make test-m0         - Verilator C++17 unit tests (skid_buf, sync_fifo, age_select, sram)"
	@echo "  make synth-lut4-m0   - Yosys 0.38 LUT4 synthesis check on M0 harness"
	@echo "  make synth-sky130-m0 - Yosys 0.38 SKY130A stdcell + OpenRAM blackbox synthesis check"
	@echo "  make vcs-lint-m0     - Synopsys VCS 2018.09 compile check (optional)"
	@echo "  make smoke           - Run doctor + lint + test-m0 + synth-lut4-m0 + synth-sky130-m0 + vcs-lint-m0"
	@echo "  make clean           - Remove build/ artifacts only"

doctor:
	@$(PYTHON) $(ROOT_DIR)/scripts/doctor.py

setup-tools:
	@bash $(ROOT_DIR)/scripts/setup_toolchain.sh

lint: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	$(VERILATOR) $(VERILATOR_LINT_FLAGS) --top-module core_m0_smoke_top $(RTL_M0_SMOKE)
	@echo "[verilator:lint] PASS"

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

synth-lut4-m0: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	@bash $(ROOT_DIR)/syn/check_yosys.sh lut4 core_m0_smoke_top \
		$(YOSYS) $(RTL_INC_DIR) $(PDK) $(BUILD_DIR)/syn $(RTL_M0_SMOKE)

synth-sky130-m0: $(RTL_HEADERS) $(RTL_M0_SMOKE)
	@bash $(ROOT_DIR)/syn/check_yosys.sh sky130 core_m0_smoke_top \
		$(YOSYS) $(RTL_INC_DIR) $(PDK) $(BUILD_DIR)/syn $(RTL_M0_SMOKE)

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

smoke: doctor lint test-m0 synth-lut4-m0 synth-sky130-m0 vcs-lint-m0
	@echo "=== M0 TRIPLE-TOOL SMOKE GATE PASSED ==="

clean:
	@if [ "$(BUILD_DIR)" = "/" ] || [ -z "$(BUILD_DIR)" ]; then \
		echo "Refusing unsafe clean of BUILD_DIR='$(BUILD_DIR)'"; exit 1; \
	fi
	rm -rf "$(BUILD_DIR)"
