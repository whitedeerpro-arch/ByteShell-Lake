# SPDX-License-Identifier: MIT
# CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR):
# Synopsys VCS 2018.09 IEEE 1800.2 / UVM 1.2 Verification Makefile
# Portable relative paths only (zero hardcoded home directories)

ROOT_DIR   := ../../..
RTL_INC    := $(ROOT_DIR)/rtl/inc
RTL_COMMON := $(ROOT_DIR)/rtl/common
RTL_MID    := $(ROOT_DIR)/rtl/midend
RTL_BE     := $(ROOT_DIR)/rtl/backend

VCS_HOME   ?= /opt/synopsys/vcs201809
VERDI_HOME ?= /opt/synopsys/verdi201809
VCS        ?= $(if $(wildcard $(VCS_HOME)/bin/vcs),$(VCS_HOME)/bin/vcs,vcs)
VERDI      ?= $(if $(wildcard $(VERDI_HOME)/bin/verdi),$(VERDI_HOME)/bin/verdi,verdi)
SIM        := ./simv

UVM_TEST   ?= backend_smoke_test
UVM_VERB   ?= UVM_MEDIUM
SEED       ?= 1

# Synopsys VCS 2018.09 + IEEE 1800.2 / UVM 1.2 flags (Ubuntu 20.04 link-safe)
VCS_FLAGS  := -full64 \
              -sverilog \
              -ntb_opts uvm-1.2 \
              -timescale=1ns/1ps \
              -l vcs_compile.log \
              +incdir+../$(RTL_INC) \
              +incdir+.. \
              +define+UVM_NO_DPI \
              -LDFLAGS -Wl,--no-as-needed

# Source compilation order: Common -> Block C RTL -> Interface -> UVM Package -> Top TB
SRC        := ../$(RTL_COMMON)/core_skid_buf.sv \
              ../$(RTL_COMMON)/core_sync_fifo.sv \
              ../$(RTL_COMMON)/core_age_select.sv \
              ../$(RTL_COMMON)/core_prefix_adder.sv \
              ../$(RTL_MID)/core_rvc_decomp.sv \
              ../$(RTL_MID)/core_decode.sv \
              ../$(RTL_MID)/core_rename.sv \
              ../$(RTL_BE)/core_prf.sv \
              ../$(RTL_BE)/core_iq.sv \
              ../$(RTL_BE)/core_alu.sv \
              ../$(RTL_BE)/core_bru.sv \
              ../$(RTL_BE)/core_mdu.sv \
              ../$(RTL_BE)/core_csr.sv \
              ../$(RTL_BE)/core_rob.sv \
              ../$(RTL_BE)/core_midend_backend.sv \
              ../backend_if.sv \
              ../backend_pkg.sv \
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
	cd work && $(SIM) +UVM_VERBOSITY=$(UVM_VERB) +UVM_TESTNAME=backend_stress_test +ntb_random_seed=$(SEED) -l simv_stress.log

wave:
	cd work && $(VERDI) -ssf dump.fsdb -nologo &

clean:
	rm -rf work
