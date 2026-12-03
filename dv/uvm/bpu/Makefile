# SPDX-License-Identifier: MIT
# CoreKernel-O2 Block A (v1.3): Synopsys VCS UVM 1.2 Verification Makefile
# Portable relative paths only (zero hardcoded home directories)

ROOT_DIR   := ../../..
RTL_INC    := $(ROOT_DIR)/rtl/inc
RTL_SRAM   := $(ROOT_DIR)/rtl/sram
RTL_FE     := $(ROOT_DIR)/rtl/frontend
UNIT_BPU   := $(ROOT_DIR)/dv/unit/bpu

VCS_HOME   ?= /opt/synopsys/vcs201809
VERDI_HOME ?= /opt/synopsys/verdi201809
VCS        ?= $(if $(wildcard $(VCS_HOME)/bin/vcs),$(VCS_HOME)/bin/vcs,vcs)
VERDI      ?= $(if $(wildcard $(VERDI_HOME)/bin/verdi),$(VERDI_HOME)/bin/verdi,verdi)
SIM        := ./simv

UVM_TEST   ?= bpu_smoke_test
UVM_VERB   ?= UVM_MEDIUM
SEED       ?= 1

# Synopsys VCS 2018.09 + IEEE 1800.2 / UVM 1.2 flags (matches ../UVM_BASE/Makefile conventions)
VCS_FLAGS  := -full64 \
              -sverilog \
              -ntb_opts uvm-1.2 \
              -timescale=1ns/1ps \
              -l vcs_compile.log \
              +incdir+../$(RTL_INC) \
              +incdir+.. \
              +define+UVM_NO_DPI \
              +define+SIM_OPENRAM_NEGEDGE \
              -LDFLAGS -Wl,--no-as-needed

# Source compilation order: RTL -> Wrapper -> Interface -> UVM Package -> Top TB
SRC        := ../$(RTL_SRAM)/core_sram_1rw1r_wrap.sv \
              ../$(RTL_FE)/core_bpu_ubtb.sv \
              ../$(RTL_FE)/core_bpu_ras.sv \
              ../$(RTL_FE)/core_bpu_tage_scl.sv \
              ../$(RTL_FE)/core_bpu_ittage.sv \
              ../$(RTL_FE)/core_bpu.sv \
              ../$(RTL_FE)/core_ftq.sv \
              ../$(UNIT_BPU)/bpu_ftq_wrap.sv \
              ../bpu_if.sv \
              ../bpu_pkg.sv \
              ../tb_top.sv

SIM_FLAGS  := +UVM_VERBOSITY=$(UVM_VERB) \
              +UVM_TESTNAME=$(UVM_TEST) \
              +ntb_random_seed=$(SEED) \
              -l simv.log

.PHONY: all compile run run-stress wave clean

all: compile run

compile:
	@mkdir -p work
	cd work && $(VCS) $(VCS_FLAGS) $(SRC)

run:
	cd work && $(SIM) $(SIM_FLAGS)

run-stress:
	cd work && $(SIM) +UVM_VERBOSITY=$(UVM_VERB) +UVM_TESTNAME=bpu_stress_test +ntb_random_seed=$(SEED) -l simv_stress.log

wave:
	cd work && $(VERDI) -ssf dump.fsdb -nologo &

clean:
	rm -rf work
