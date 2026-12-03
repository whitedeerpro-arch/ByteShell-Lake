# SPDX-License-Identifier: MIT
# CoreKernel-O2 Block E (Uncore): Synopsys VCS UVM 1.2 Verification Makefile
# Portable relative paths only (zero hardcoded home directories)

ROOT_DIR    := ../../..
RTL_INC     := $(ROOT_DIR)/rtl/inc
RTL_COMMON  := $(ROOT_DIR)/rtl/common
RTL_UNCORE  := $(ROOT_DIR)/rtl/uncore
UART_IP_DIR := $(ROOT_DIR)/../ip/uart/rtls
UNIT_UNCORE := $(ROOT_DIR)/dv/unit/uncore

VCS_HOME    ?= /opt/synopsys/vcs201809
VERDI_HOME  ?= /opt/synopsys/verdi201809
VCS         ?= $(if $(wildcard $(VCS_HOME)/bin/vcs),$(VCS_HOME)/bin/vcs,vcs)
VERDI       ?= $(if $(wildcard $(VERDI_HOME)/bin/verdi),$(VERDI_HOME)/bin/verdi,verdi)
SIM         := ./simv

UVM_TEST    ?= uncore_smoke_test
UVM_VERB    ?= UVM_MEDIUM
SEED        ?= 1

# Synopsys VCS 2018.09 + IEEE 1800.2 / UVM 1.2 flags (Ubuntu 20.04 link-safe)
VCS_FLAGS   := -full64 \
               -sverilog \
               -ntb_opts uvm-1.2 \
               -timescale=1ns/1ps \
               -l vcs_compile.log \
               +incdir+../$(RTL_INC) \
               +incdir+.. \
               +define+UVM_NO_DPI \
               -LDFLAGS -Wl,--no-as-needed

# Source compilation order: Common/PHY -> Uncore RTL -> Wrapper -> Interface -> UVM Package -> Top TB
SRC         := ../$(RTL_COMMON)/core_sync_fifo.sv \
               ../$(UART_IP_DIR)/uart_tx.v \
               ../$(UART_IP_DIR)/uart_rx.v \
               ../$(RTL_UNCORE)/core_bootrom.sv \
               ../$(RTL_UNCORE)/core_clint.sv \
               ../$(RTL_UNCORE)/core_plic.sv \
               ../$(RTL_UNCORE)/core_syscon.sv \
               ../$(RTL_UNCORE)/core_uart16550.sv \
               ../$(RTL_UNCORE)/core_bus_xbar.sv \
               ../$(UNIT_UNCORE)/uncore_uvm_wrap.sv \
               ../uncore_if.sv \
               ../uncore_pkg.sv \
               ../tb_top.sv

SIM_FLAGS   := +UVM_VERBOSITY=$(UVM_VERB) \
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
	cd work && $(SIM) +UVM_VERBOSITY=$(UVM_VERB) +UVM_TESTNAME=uncore_stress_test +ntb_random_seed=$(SEED) -l simv_stress.log

wave:
	cd work && $(VERDI) -ssf dump.fsdb -nologo &

clean:
	rm -rf work
