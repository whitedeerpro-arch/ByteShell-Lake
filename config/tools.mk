# CoreKernel-O2 Tool & PDK Discovery Configuration
# Keep portable: never hardcode user home absolute paths; override via env or config/local.mk.

ROOT_DIR ?= $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
WORKSPACE_ROOT ?= $(abspath $(ROOT_DIR)/..)
BUILD_DIR ?= $(ROOT_DIR)/build
TOOLS_DIR ?= $(ROOT_DIR)/.tools

# Optional per-host overrides (git-ignored)
-include $(ROOT_DIR)/config/local.mk

# Simulators & host compiler
VERILATOR ?= verilator
CXX       ?= g++
PYTHON    ?= python3
VCS       ?= vcs
VERDI     ?= verdi
VCS_LDFLAGS ?= -Wl,--no-as-needed

# Prefer Yosys 0.38+ and OpenROAD from standard PnR prefix if present
EDA_PNR_BIN ?= /opt/eda_pnr/envs/pnr/bin
ifeq ($(origin YOSYS), undefined)
  ifneq ($(wildcard $(EDA_PNR_BIN)/yosys),)
    YOSYS := $(EDA_PNR_BIN)/yosys
  else
    YOSYS := yosys
  endif
endif

ifeq ($(origin OPENROAD), undefined)
  ifneq ($(wildcard $(EDA_PNR_BIN)/openroad),)
    OPENROAD := $(EDA_PNR_BIN)/openroad
  else
    OPENROAD := openroad
  endif
endif

ifeq ($(origin OPENSTA), undefined)
  ifneq ($(wildcard $(EDA_PNR_BIN)/sta),)
    OPENSTA := $(EDA_PNR_BIN)/sta
  else
    OPENSTA := sta
  endif
endif

MAGIC  ?= magic
NETGEN ?= netgen
KLAYOUT ?= klayout

# SKY130A PDK discovery (respects PDK_ROOT, then /opt/eda_pdk, then ~/.volare)
ifeq ($(origin PDK_ROOT), undefined)
  ifneq ($(wildcard /opt/eda_pdk/sky130A),)
    PDK_ROOT := /opt/eda_pdk
  else
    PDK_ROOT := $(HOME)/.volare
  endif
endif
PDK      ?= $(PDK_ROOT)/sky130A
SKY130_SC_HD   := $(PDK)/libs.ref/sky130_fd_sc_hd
SKY130_SRAM    := $(PDK)/libs.ref/sky130_sram_macros
SKY130_OL_TECH := $(PDK)/libs.tech/openlane

# RISC-V Cross-Compiler & DTC discovery (prefers EDA_TOOLS_DIR / repo .tools / /opt/eda_tools)
EDA_TOOLS_DIR ?= /opt/eda_tools
LOCAL_XPACK_BIN := $(TOOLS_DIR)/riscv-gcc/bin
SHARED_XPACK_BIN := $(EDA_TOOLS_DIR)/riscv-gcc/bin
ifeq ($(origin RISCV_PREFIX), undefined)
  ifneq ($(wildcard $(LOCAL_XPACK_BIN)/riscv-none-elf-gcc),)
    RISCV_PREFIX := $(LOCAL_XPACK_BIN)/riscv-none-elf-
  else ifneq ($(wildcard $(SHARED_XPACK_BIN)/riscv-none-elf-gcc),)
    RISCV_PREFIX := $(SHARED_XPACK_BIN)/riscv-none-elf-
  else ifneq ($(shell command -v riscv-none-elf-gcc 2>/dev/null),)
    RISCV_PREFIX := riscv-none-elf-
  else ifneq ($(shell command -v riscv32-unknown-elf-gcc 2>/dev/null),)
    RISCV_PREFIX := riscv32-unknown-elf-
  else ifneq ($(shell command -v riscv64-unknown-elf-gcc 2>/dev/null),)
    RISCV_PREFIX := riscv64-unknown-elf-
  else ifneq ($(shell command -v riscv64-linux-gnu-gcc 2>/dev/null),)
    RISCV_PREFIX := riscv64-linux-gnu-
  else
    RISCV_PREFIX := riscv-none-elf-
  endif
endif

LOCAL_DTC_BIN := $(TOOLS_DIR)/dtc/usr/bin/dtc
SHARED_DTC_BIN := $(EDA_TOOLS_DIR)/bin/dtc
ifeq ($(origin DTC), undefined)
  ifneq ($(wildcard $(LOCAL_DTC_BIN)),)
    DTC := $(LOCAL_DTC_BIN)
  else ifneq ($(wildcard $(SHARED_DTC_BIN)),)
    DTC := $(SHARED_DTC_BIN)
  else
    DTC := dtc
  endif
endif

# Read-only sibling IP anchors (never mutated by core_kernel)
SIBLING_UART_RTL := $(WORKSPACE_ROOT)/ip/uart/rtls
SIBLING_APBT_RTL := $(WORKSPACE_ROOT)/ip/APB_TIMER/rtl
