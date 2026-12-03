# SPDX-License-Identifier: MIT
# CoreKernel-O2 Full-Chip SoC: Synopsys VCS IEEE 1800.2 / UVM 1.2 Makefile
# Portable relative paths only (zero hardcoded home directories)

ROOT_DIR   := ../../..
WORK_DIR   := $(ROOT_DIR)/build/uvm/soc
TEST_DIR   := $(ROOT_DIR)/build/tests

include $(ROOT_DIR)/config/tools.mk
include $(ROOT_DIR)/rtl/files.mk

VCS_HOME   ?= /opt/synopsys/vcs201809
VERDI_HOME ?= /opt/synopsys/verdi201809
VCS        := $(if $(wildcard $(VCS_HOME)/bin/vcs),$(VCS_HOME)/bin/vcs,vcs)
VERDI      := $(if $(wildcard $(VERDI_HOME)/bin/verdi),$(VERDI_HOME)/bin/verdi,verdi)
SIM        := $(WORK_DIR)/simv

UVM_TEST   ?= soc_compliance_test
UVM_VERB   ?= UVM_LOW
SEED       ?= 1
MAX_CYC    ?= 200000
HEX_FILE   ?= $(TEST_DIR)/arch_compliance_test.hex

RTL_SOC_PATHS := $(addprefix $(ROOT_DIR)/,$(RTL_SOC_TOP))

VCS_FLAGS  := -full64 \
              -sverilog \
              -ntb_opts uvm-1.2 \
              -timescale=1ns/1ps \
              -Mdir=$(WORK_DIR)/csrc \
              -l $(WORK_DIR)/vcs_compile.log \
              -o $(SIM) \
              +incdir+$(ROOT_DIR)/$(RTL_INC_DIR) \
              +incdir+. \
              +define+UVM_NO_DPI \
              +define+SIM_OPENRAM_NEGEDGE \
              -LDFLAGS -Wl,--no-as-needed

SRC        := $(RTL_SOC_PATHS) \
              $(ROOT_DIR)/dv/verilator/soc_sim_wrap.sv \
              soc_if.sv \
              soc_pkg.sv \
              tb_top.sv

SIM_FLAGS  := +UVM_VERBOSITY=$(UVM_VERB) \
              +UVM_TESTNAME=$(UVM_TEST) \
              +ntb_random_seed=$(SEED) \
              +HEX=$(HEX_FILE) \
              +MAX_CYC=$(MAX_CYC) \
              -l $(WORK_DIR)/simv.log

.PHONY: all hex compile run run-stress wave clean

all: hex compile run

hex: $(ROOT_DIR)/dv/tests/arch_compliance_test.S $(ROOT_DIR)/dv/tests/link.ld
	@mkdir -p $(TEST_DIR)
	$(RISCV_PREFIX)gcc -march=rv32imac_zicsr_zifencei -mabi=ilp32 -nostdlib -nostartfiles -O2 \
		-T $(ROOT_DIR)/dv/tests/link.ld $(ROOT_DIR)/dv/tests/arch_compliance_test.S \
		-o $(TEST_DIR)/arch_compliance_test.elf
	$(RISCV_PREFIX)objcopy -O binary $(TEST_DIR)/arch_compliance_test.elf $(TEST_DIR)/arch_compliance_test.bin
	$(PYTHON) -c "import pathlib, struct; data = pathlib.Path('$(TEST_DIR)/arch_compliance_test.bin').read_bytes(); data += b'\x00' * ((-len(data)) % 8); lines = [f'{struct.unpack_from(\"<Q\", data, i)[0]:016x}\n' for i in range(0, len(data), 8)]; pathlib.Path('$(HEX_FILE)').write_text(''.join(lines))"
	@echo "[uvm:soc] Built 64-bit RAM image $(HEX_FILE)"

compile:
	@mkdir -p $(WORK_DIR)
	$(VCS) $(VCS_FLAGS) $(SRC)

run: hex
	$(SIM) $(SIM_FLAGS)

run-stress: hex
	$(SIM) +UVM_VERBOSITY=$(UVM_VERB) +UVM_TESTNAME=soc_stress_test +ntb_random_seed=$(SEED) \
		+HEX=$(HEX_FILE) +MAX_CYC=$(MAX_CYC) -l $(WORK_DIR)/simv_stress.log

wave:
	cd $(WORK_DIR) && $(VERDI) -ssf dump.fsdb -nologo &

clean:
	rm -rf $(WORK_DIR)
