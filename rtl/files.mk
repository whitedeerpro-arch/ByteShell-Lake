# SPDX-License-Identifier: MIT
# CoreKernel-O2 Canonical RTL File Lists (Single Source of Truth across Verilator / Yosys / VCS / OpenROAD)

RTL_INC_DIR := rtl/inc

RTL_HEADERS := \
	rtl/inc/core_defs.svh \
	rtl/inc/core_csr_defs.svh \
	rtl/inc/core_mem_defs.svh

RTL_COMMON := \
	rtl/common/core_skid_buf.sv \
	rtl/common/core_sync_fifo.sv \
	rtl/common/core_age_select.sv \
	rtl/common/core_prefix_adder.sv \
	rtl/sram/core_sram_1rw1r_wrap.sv

RTL_M0_SMOKE := \
	$(RTL_COMMON) \
	rtl/top/core_m0_smoke_top.sv

RTL_BLOCK_A := \
	rtl/frontend/core_bpu_ubtb.sv \
	rtl/frontend/core_bpu_ras.sv \
	rtl/frontend/core_bpu_tage_scl.sv \
	rtl/frontend/core_bpu_ittage.sv \
	rtl/frontend/core_bpu.sv \
	rtl/frontend/core_ftq.sv

RTL_BLOCK_B := \
	rtl/frontend/core_icache.sv \
	rtl/frontend/core_ifu.sv \
	rtl/frontend/core_ibuf.sv

RTL_BLOCK_C := \
	rtl/midend/core_rvc_decomp.sv \
	rtl/midend/core_decode.sv \
	rtl/midend/core_rename.sv \
	rtl/backend/core_prf.sv \
	rtl/backend/core_iq.sv \
	rtl/backend/core_alu.sv \
	rtl/backend/core_bru.sv \
	rtl/backend/core_mdu.sv \
	rtl/backend/core_csr.sv \
	rtl/backend/core_rob.sv \
	rtl/backend/core_midend_backend.sv

RTL_BLOCK_D := \
	rtl/memblock/core_tlb.sv \
	rtl/memblock/core_ptw.sv \
	rtl/memblock/core_dcache.sv \
	rtl/memblock/core_memblock.sv

RTL_BLOCK_E := \
	../ip/uart/rtls/uart_tx.v \
	../ip/uart/rtls/uart_rx.v \
	rtl/uncore/core_bootrom.sv \
	rtl/uncore/core_clint.sv \
	rtl/uncore/core_plic.sv \
	rtl/uncore/core_syscon.sv \
	rtl/uncore/core_uart16550.sv \
	rtl/uncore/core_bus_xbar.sv

RTL_CPU_TOP := \
	$(RTL_COMMON) \
	$(RTL_BLOCK_A) \
	$(RTL_BLOCK_B) \
	$(RTL_BLOCK_C) \
	$(RTL_BLOCK_D) \
	rtl/top/core_cpu_top.sv

RTL_DFT := \
	rtl/dft/core_mbist_ctrl.sv \
	rtl/dft/core_jtag_tap.sv

RTL_CPU_ASIC := \
	$(RTL_CPU_TOP) \
	$(RTL_DFT) \
	rtl/top/core_cpu_asic_top.sv

RTL_SOC_TOP := \
	$(RTL_CPU_TOP) \
	$(RTL_BLOCK_E) \
	rtl/top/core_soc_top.sv
