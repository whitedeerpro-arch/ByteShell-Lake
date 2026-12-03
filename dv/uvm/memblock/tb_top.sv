// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block D (MemBlock): Standard IEEE 1800.2 / UVM 1.2 Top-Level Testbench
// Instantiates rtl/memblock/core_memblock.sv under +define+SIM_OPENRAM_NEGEDGE

`timescale 1ns/1ps

`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module tb_top;
  import uvm_pkg::*;
  import memblock_pkg::*;
  `include "uvm_macros.svh"

  // 100 MHz clock (5 ns half-period for exact OpenRAM negedge launch) & async active-low reset
  logic clk;
  logic rst_n;

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  initial begin
    rst_n = 1'b0;
    #50;
    rst_n = 1'b1;
    `uvm_info("TB_TOP", "Reset released (core_memblock ITLB=8 DTLB=16, SIM_OPENRAM_NEGEDGE enabled)", UVM_LOW)
  end

  // Virtual Interface
  memblock_if vif (.clk_i(clk));
  assign vif.rst_ni = rst_n;

  // Tie off MBIST sideband inactive for functional verification
  assign vif.mbist_en_i     = 1'b0;
  assign vif.mbist_csb0_i   = 1'b1;
  assign vif.mbist_web0_i   = 1'b1;
  assign vif.mbist_wmask0_i = 4'h0;
  assign vif.mbist_addr0_i  = 9'd0;
  assign vif.mbist_din0_i   = 32'd0;
  assign vif.mbist_csb1_i   = 1'b1;
  assign vif.mbist_addr1_i  = 9'd0;
  assign vif.mbist_rd_p1_i  = 1'b0;

  // Packed struct adapters connecting memblock_if fields <-> core_memblock ports
  csr_live_t          dut_csr_live;
  br_redir_t          dut_br_redir;
  trap_flush_t        dut_trap_flush;
  mem_alloc_t [1:0]   dut_alloc;
  mem_issue_t         dut_mem_iss;
  cdb_wb_t            dut_mem_wb;
  mem_burst_req_t     dut_dmem_req;
  mem_burst_rsp_t     dut_dmem_rsp;
  mmio_req_t          dut_mmio_req;
  mmio_rsp_t          dut_mmio_rsp;

  always_comb begin
    dut_csr_live             = '0;
    dut_csr_live.priv        = vif.csr_priv_i;
    dut_csr_live.satp        = vif.csr_satp_i;
    dut_csr_live.mprv        = vif.csr_mprv_i;
    dut_csr_live.mpp         = vif.csr_mpp_i;
    dut_csr_live.sum         = vif.csr_sum_i;
    dut_csr_live.mxr         = vif.csr_mxr_i;

    dut_br_redir             = '0;
    dut_br_redir.valid       = vif.br_valid_i;
    dut_br_redir.mispred     = vif.br_mispred_i;
    dut_br_redir.chkpt_id    = vif.br_chkpt_id_i;
    dut_br_redir.chkpt_mask  = vif.br_chkpt_mask_i;

    dut_trap_flush              = '0;
    dut_trap_flush.flush_valid  = vif.trap_flush_valid_i;
    dut_trap_flush.flush_pc     = vif.trap_flush_pc_i;
    dut_trap_flush.sfence_valid = vif.sfence_valid_i;
    dut_trap_flush.sfence_scope = vif.sfence_scope_i;
    dut_trap_flush.sfence_asid  = vif.sfence_asid_i;
    dut_trap_flush.sfence_vaddr = vif.sfence_vaddr_i;
    dut_trap_flush.fencei_valid = vif.fencei_valid_i;

    for (int lane = 0; lane < 2; lane = lane + 1) begin
      dut_alloc[lane]             = '0;
      dut_alloc[lane].valid       = vif.alloc_valid_i[lane];
      dut_alloc[lane].is_load     = vif.alloc_is_load_i[lane];
      dut_alloc[lane].is_store    = vif.alloc_is_store_i[lane];
      dut_alloc[lane].rob_idx     = vif.alloc_rob_idx_i[lane];
      dut_alloc[lane].br_dep_mask = vif.alloc_br_dep_mask_i[lane];
    end

    dut_mem_iss             = '0;
    dut_mem_iss.valid       = vif.iss_valid_i;
    dut_mem_iss.lsu_op      = vif.iss_lsu_op_i;
    dut_mem_iss.amo_op      = vif.iss_amo_op_i;
    dut_mem_iss.is_store    = vif.iss_is_store_i;
    dut_mem_iss.is_load     = vif.iss_is_load_i;
    dut_mem_iss.is_serial   = vif.iss_is_serial_i;
    dut_mem_iss.base_val    = vif.iss_base_val_i;
    dut_mem_iss.store_val   = vif.iss_store_val_i;
    dut_mem_iss.imm         = vif.iss_imm_i;
    dut_mem_iss.rob_idx     = vif.iss_rob_idx_i;
    dut_mem_iss.pd          = vif.iss_pd_i;
    dut_mem_iss.rd_en       = vif.iss_rd_en_i;
    dut_mem_iss.lq_idx      = vif.iss_lq_idx_i;
    dut_mem_iss.sq_idx      = vif.iss_sq_idx_i;
    dut_mem_iss.br_dep_mask = vif.iss_br_dep_mask_i;

    dut_dmem_rsp       = '0;
    dut_dmem_rsp.valid = vif.dmem_rsp_valid_i;
    dut_dmem_rsp.rdata = vif.dmem_rsp_rdata_i;
    dut_dmem_rsp.rlast = vif.dmem_rsp_rlast_i;
    dut_dmem_rsp.err   = vif.dmem_rsp_err_i;

    dut_mmio_rsp       = '0;
    dut_mmio_rsp.valid = vif.mmio_rsp_valid_i;
    dut_mmio_rsp.rdata = vif.mmio_rsp_rdata_i;
    dut_mmio_rsp.err   = vif.mmio_rsp_err_i;
  end

  assign vif.wb_valid_o       = dut_mem_wb.valid;
  assign vif.wb_rob_idx_o     = dut_mem_wb.rob_idx;
  assign vif.wb_rd_en_o       = dut_mem_wb.rd_en;
  assign vif.wb_pd_o          = dut_mem_wb.pd;
  assign vif.wb_data_o        = dut_mem_wb.data;
  assign vif.wb_exc_valid_o   = dut_mem_wb.exc_valid;
  assign vif.wb_exc_code_o    = dut_mem_wb.exc_code;
  assign vif.wb_exc_tval_o    = dut_mem_wb.exc_tval;

  assign vif.dmem_req_valid_o = dut_dmem_req.valid;
  assign vif.dmem_req_we_o    = dut_dmem_req.we;
  assign vif.dmem_req_burst_o = dut_dmem_req.burst;
  assign vif.dmem_req_addr_o  = dut_dmem_req.addr;
  assign vif.dmem_req_wdata_o = dut_dmem_req.wdata;
  assign vif.dmem_req_wstrb_o = dut_dmem_req.wstrb;
  assign vif.dmem_req_wlast_o = dut_dmem_req.wlast;

  assign vif.mmio_req_valid_o = dut_mmio_req.valid;
  assign vif.mmio_req_we_o    = dut_mmio_req.we;
  assign vif.mmio_req_addr_o  = dut_mmio_req.addr;
  assign vif.mmio_req_wdata_o = dut_mmio_req.wdata;
  assign vif.mmio_req_wstrb_o = dut_mmio_req.wstrb;

  // DUT: CoreKernel-O2 Block D (core_memblock)
  core_memblock #(
    .ITLB_ENTRIES (CORE_ITLB_DEF),
    .DTLB_ENTRIES (CORE_DTLB_DEF)
  ) u_dut (
    .clk_i                   (clk),
    .rst_ni                  (vif.rst_ni),
    .csr_live_i              (dut_csr_live),
    .br_redir_i              (dut_br_redir),
    .trap_flush_i            (dut_trap_flush),

    .itlb_req_valid_i        (vif.itlb_req_valid_i),
    .itlb_req_vaddr_i        (vif.itlb_req_vaddr_i),
    .itlb_rsp_hit_o          (vif.itlb_rsp_hit_o),
    .itlb_rsp_paddr_o        (vif.itlb_rsp_paddr_o),
    .itlb_rsp_fault_o        (vif.itlb_rsp_fault_o),
    .itlb_rsp_access_fault_o (vif.itlb_rsp_access_fault_o),
    .itlb_ptw_busy_o         (vif.itlb_ptw_busy_o),

    .alloc_i                 (dut_alloc),
    .lq_free_cnt_o           (vif.lq_free_cnt_o),
    .sq_free_cnt_o           (vif.sq_free_cnt_o),
    .alloc_lq_idx_o          (vif.alloc_lq_idx_o),
    .alloc_sq_idx_o          (vif.alloc_sq_idx_o),

    .mem_iss_i               (dut_mem_iss),
    .mem_iss_ready_o         (vif.mem_iss_ready_o),
    .rob_head_idx_i          (vif.rob_head_idx_i),

    .mem_wb_o                (dut_mem_wb),
    .mem_wkp_valid_o         (vif.mem_wkp_valid_o),
    .mem_wkp_pd_o            (vif.mem_wkp_pd_o),

    .rvfi_mem_rob_idx_o      (vif.rvfi_mem_rob_idx_o),
    .rvfi_mem_addr_o         (vif.rvfi_mem_addr_o),
    .rvfi_mem_rmask_o        (vif.rvfi_mem_rmask_o),
    .rvfi_mem_wmask_o        (vif.rvfi_mem_wmask_o),
    .rvfi_mem_rdata_o        (vif.rvfi_mem_rdata_o),
    .rvfi_mem_wdata_o        (vif.rvfi_mem_wdata_o),

    .comm_store_valid_i      (vif.comm_store_valid_i),
    .comm_sq_idx_i           (vif.comm_sq_idx_i),
    .comm_load_valid_i       (vif.comm_load_valid_i),
    .comm_lq_idx_i           (vif.comm_lq_idx_i),

    .fencei_done_o           (vif.fencei_done_o),
    .sfence_done_o           (vif.sfence_done_o),
    .sq_empty_o              (vif.sq_empty_o),

    .dmem_req_o              (dut_dmem_req),
    .dmem_req_ready_i        (vif.dmem_req_ready_i),
    .dmem_rsp_i              (dut_dmem_rsp),
    .dmem_rsp_ready_o        (vif.dmem_rsp_ready_o),

    .mmio_req_o              (dut_mmio_req),
    .mmio_req_ready_i        (vif.mmio_req_ready_i),
    .mmio_rsp_i              (dut_mmio_rsp),

    .mbist_en_i              (vif.mbist_en_i),
    .mbist_csb0_i            (vif.mbist_csb0_i),
    .mbist_web0_i            (vif.mbist_web0_i),
    .mbist_wmask0_i          (vif.mbist_wmask0_i),
    .mbist_addr0_i           (vif.mbist_addr0_i),
    .mbist_din0_i            (vif.mbist_din0_i),
    .mbist_csb1_i            (vif.mbist_csb1_i),
    .mbist_addr1_i           (vif.mbist_addr1_i),
    .mbist_rd_p1_i           (vif.mbist_rd_p1_i),
    .mbist_rdata_o           (vif.mbist_rdata_o)
  );

  // Register virtual interface into uvm_config_db & start UVM test
  initial begin
    uvm_config_db #(virtual memblock_if)::set(null, "*", "vif", vif);
    run_test("memblock_smoke_test");
  end

`ifdef DUMP_FSDB
  initial begin
    $fsdbDumpfile("dump.fsdb");
    $fsdbDumpvars(0, tb_top);
  end
`endif

  // Watchdog timeout
  initial begin
    #5000000;
    `uvm_fatal("TB_TOP", "Simulation watchdog timeout (5,000,000 ns)")
  end

endmodule
