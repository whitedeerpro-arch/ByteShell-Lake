# CoreKernel-O2 Authoritative RTL Source Manifest
# Organized strictly by architectural sub-block for independent unit testing & synthesis.

RTL_DIR := $(ROOT_DIR)/rtl
RTL_INC_DIR := $(RTL_DIR)/inc

RTL_HEADERS := \
	$(RTL_INC_DIR)/core_defs.svh \
	$(RTL_INC_DIR)/core_csr_defs.svh

RTL_COMMON := \
	$(RTL_DIR)/common/core_skid_buf.sv \
	$(RTL_DIR)/common/core_sync_fifo.sv \
	$(RTL_DIR)/common/core_age_select.sv

RTL_SRAM := \
	$(RTL_DIR)/sram/core_sram_1rw1r_wrap.sv

# Sub-block source lists (populated across M1-M3)
RTL_BLOCK_A_BPU    :=
RTL_BLOCK_B_IFU    :=
RTL_BLOCK_C_CORE   :=
RTL_BLOCK_D_MEM    :=
RTL_BLOCK_E_UNCORE :=

RTL_M0_SMOKE := \
	$(RTL_COMMON) \
	$(RTL_SRAM) \
	$(RTL_DIR)/top/core_m0_smoke_top.sv
