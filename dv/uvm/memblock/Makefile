# SPDX-License-Identifier: MIT
# CoreKernel-O2 Block D (MemBlock): Synopsys VCS UVM 1.2 Verification Makefile
# Portable relative paths only (zero hardcoded home directories)

ROOT_DIR   := ../../..
RTL_INC    := $(ROOT_DIR)/rtl/inc
RTL_COMMON := $(ROOT_DIR)/rtl/common
RTL_SRAM   := $(ROOT_DIR)/rtl/sram
RTL_MB     := $(ROOT_DIR)/rtl/memblock

VCS_HOME   ?= /opt/synopsys/vcs201809
VERDI_HOME ?= /opt/synopsys/verdi201809
VCS        ?= $(if $(wildcard $(VCS_HOME)/bin/vcs),$(VCS_HOME)/bin/vcs,vcs)
VERDI      ?= $(if $(wildcard $(VERDI_HOME)/bin/verdi),$(VERDI_HOME)/bin/verdi,verdi)
SIM        := ./simv

UVM_TEST   ?= memblock_smoke_test
UVM_VERB   ?= UVM_MEDIUM
SEED       ?= 1

# Synopsys VCS 2018.09 + IEEE 1800.2 / UVM 1.2 flags (matches dv/uvm/bpu/Makefile conventions)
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

# Source compilation order: Common/SRAM -> MemBlock RTL -> Interface -> UVM Package -> Top TB
SRC        := ../$(RTL_COMMON)/core_prefix_adder.sv \
              ../$(RTL_SRAM)/core_sram_1rw1r_wrap.sv \
              ../$(RTL_MB)/core_tlb.sv \
              ../$(RTL_MB)/core_ptw.sv \
              ../$(RTL_MB)/core_dcache.sv \
              ../$(RTL_MB)/core_memblock.sv \
              ../memblock_if.sv \
              ../memblock_pkg.sv \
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
	cd work && $(SIM) +UVM_VERBOSITY=$(UVM_VERB) +UVM_TESTNAME=memblock_stress_test +ntb_random_seed=$(SEED) -l simv_stress.log

wave:
	cd work && $(VERDI) -ssf dump.fsdb -nologo &

clean:
	rm -rf work
