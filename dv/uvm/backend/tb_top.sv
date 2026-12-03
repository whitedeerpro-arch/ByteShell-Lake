// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR):
// Standard IEEE 1800.2 / UVM 1.2 Top-Level Testbench
// Directly instantiates core_midend_backend #(.ENABLE_RVC(1'b1)) with full IRQ/FENCE.I/SFENCE pins

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module tb_top;
  import uvm_pkg::*;
  import backend_pkg::*;
  `include "uvm_macros.svh"

  // 100 MHz clock & async active-low reset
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
    `uvm_info("TB_TOP", "Reset released for core_midend_backend (ENABLE_RVC=1)", UVM_LOW)
  end

  // Virtual Interface
  backend_if vif (.clk_i(clk));
  assign vif.rst_ni = rst_n;

  // Packed struct bridges between flat backend_if and core_midend_backend
  if_ibuf_pkt_t [1:0]          ib_pkt;
  br_redir_t                   br_redir;
  trap_flush_t                 trap_flush;
  mem_alloc_t [1:0]            mem_alloc;
  mem_issue_t                  mem_iss;
  cdb_wb_t                     mem_wb;
  csr_live_t                   csr_live;
  rvfi_pkt_t [1:0]             rvfi;

  always_comb begin
    ib_pkt[0]             = '0;
    ib_pkt[0].valid       = vif.ib0_valid_i;
    ib_pkt[0].inst        = vif.ib0_inst_i;
    ib_pkt[0].is_rvc      = vif.ib0_is_rvc_i;
    ib_pkt[0].ftq_idx     = vif.ib0_ftq_idx_i;
    ib_pkt[0].ftq_offset  = vif.ib0_ftq_off_i;
    ib_pkt[0].is_ftq_end  = vif.ib0_is_ftq_end_i;
    ib_pkt[0].pred_taken  = vif.ib0_pred_taken_i;
    ib_pkt[0].exc_valid   = vif.ib0_exc_valid_i;
    ib_pkt[0].exc_code    = vif.ib0_exc_code_i;
    ib_pkt[0].exc_hi_half = vif.ib0_exc_hi_i;

    ib_pkt[1]             = '0;
    ib_pkt[1].valid       = vif.ib1_valid_i;
    ib_pkt[1].inst        = vif.ib1_inst_i;
    ib_pkt[1].is_rvc      = vif.ib1_is_rvc_i;
    ib_pkt[1].ftq_idx     = vif.ib1_ftq_idx_i;
    ib_pkt[1].ftq_offset  = vif.ib1_ftq_off_i;
    ib_pkt[1].is_ftq_end  = vif.ib1_is_ftq_end_i;
    ib_pkt[1].pred_taken  = vif.ib1_pred_taken_i;
    ib_pkt[1].exc_valid   = vif.ib1_exc_valid_i;
    ib_pkt[1].exc_code    = vif.ib1_exc_code_i;
    ib_pkt[1].exc_hi_half = vif.ib1_exc_hi_i;

    mem_wb           = '0;
    mem_wb.valid     = vif.mem_wb_valid_i;
    mem_wb.rob_idx   = vif.mem_wb_rob_idx_i;
    mem_wb.rd_en     = vif.mem_wb_rd_en_i;
    mem_wb.pd        = vif.mem_wb_pd_i;
    mem_wb.data      = vif.mem_wb_data_i;
    mem_wb.exc_valid = vif.mem_wb_exc_valid_i;
    mem_wb.exc_code  = vif.mem_wb_exc_code_i;
    mem_wb.exc_tval  = vif.mem_wb_exc_tval_i;
  end

  // DUT: CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR)
  core_midend_backend #(
    .ENABLE_RVC (1'b1)
  ) u_dut (
    .clk_i              (clk),
    .rst_ni             (vif.rst_ni),

    .ibuf_pkt_i         (ib_pkt),
    .ibuf_ready_o       (vif.ibuf_ready_o),

    .ftq_pc_idx_o       (vif.ftq_pc_idx_o),
    .ftq_pc_start_i     (vif.ftq_pc_start_i),
    .ftq_ex0_pred_tgt_i (vif.ftq_ex0_pred_tgt_i),

    .br_redir_o         (br_redir),
    .trap_flush_o       (trap_flush),
    .comm_valid_o       (vif.comm_valid_o),
    .comm_ftq_end_o     (vif.comm_ftq_end_o),
    .comm_ftq_idx_o     (vif.comm_ftq_idx_o),
    .comm_br_taken_o    (vif.comm_br_taken_o),
    .comm_br_mispred_o  (vif.comm_br_mispred_o),
    .comm_target_pc_o   (vif.comm_target_pc_o),

    .mem_alloc_o        (mem_alloc),
    .lq_free_cnt_i      (vif.lq_free_cnt_i),
    .sq_free_cnt_i      (vif.sq_free_cnt_i),
    .alloc_lq_idx_i     (vif.alloc_lq_idx_i),
    .alloc_sq_idx_i     (vif.alloc_sq_idx_i),

    .mem_iss_o          (mem_iss),
    .mem_iss_ready_i    (vif.mem_iss_ready_i),
    .rob_head_idx_o     (vif.rob_head_idx_o),

    .mem_wb_i           (mem_wb),
    .mem_wkp_valid_i    (vif.mem_wkp_valid_i),
    .mem_wkp_pd_i       (vif.mem_wkp_pd_i),

    .comm_store_valid_o (vif.comm_store_valid_o),
    .comm_sq_idx_o      (vif.comm_sq_idx_o),
    .comm_load_valid_o  (vif.comm_load_valid_o),
    .comm_lq_idx_o      (vif.comm_lq_idx_o),
    .sq_empty_i         (vif.sq_empty_i),
    .fencei_done_i      (vif.fencei_done_i),

    .rvfi_mem_valid_i   (1'b0),
    .rvfi_mem_rob_idx_i (5'd0),
    .rvfi_mem_addr_i    (32'd0),
    .rvfi_mem_rmask_i   (4'd0),
    .rvfi_mem_wmask_i   (4'd0),
    .rvfi_mem_rdata_i   (32'd0),
    .rvfi_mem_wdata_i   (32'd0),

    .mtime_i            (vif.mtime_i),
    .irq_msip_i         (vif.irq_msip_i),
    .irq_mtip_i         (vif.irq_mtip_i),
    .irq_meip_i         (vif.irq_meip_i),
    .irq_seip_i         (vif.irq_seip_i),

    .csr_live_o           (csr_live),
    .rvfi_o               (rvfi),
    .bpu_wb_dig_valid_o   (),
    .bpu_wb_dig_is_load_o (),
    .bpu_wb_dig_is_a0_o   (),
    .bpu_wb_dig_data_o    ()
  );

  // Unpack DUT outputs onto virtual interface
  assign vif.br_valid_o          = br_redir.valid;
  assign vif.br_mispred_o        = br_redir.mispred;
  assign vif.br_chkpt_id_o       = br_redir.chkpt_id;
  assign vif.br_chkpt_mask_o     = br_redir.chkpt_mask;
  assign vif.br_rob_idx_o        = br_redir.rob_idx;
  assign vif.br_ftq_idx_o        = br_redir.ftq_idx;
  assign vif.br_ftq_offset_o     = br_redir.ftq_offset;
  assign vif.br_is_rvc_o         = br_redir.is_rvc;
  assign vif.br_cfi_type_o       = br_redir.cfi_type;
  assign vif.br_actual_taken_o   = br_redir.actual_taken;
  assign vif.br_target_pc_o      = br_redir.target_pc;

  assign vif.trap_flush_valid_o  = trap_flush.flush_valid;
  assign vif.trap_flush_pc_o     = trap_flush.flush_pc;
  assign vif.trap_sfence_valid_o = trap_flush.sfence_valid;
  assign vif.trap_sfence_scope_o = trap_flush.sfence_scope;
  assign vif.trap_sfence_asid_o  = trap_flush.sfence_asid;
  assign vif.trap_sfence_vaddr_o = trap_flush.sfence_vaddr;
  assign vif.trap_fencei_valid_o = trap_flush.fencei_valid;

  assign vif.mem_alloc_valid_o   = {mem_alloc[1].valid, mem_alloc[0].valid};
  assign vif.mem_alloc_load_o    = {mem_alloc[1].valid && mem_alloc[1].is_load,
                                    mem_alloc[0].valid && mem_alloc[0].is_load};
  assign vif.mem_alloc_store_o   = {mem_alloc[1].valid && mem_alloc[1].is_store,
                                    mem_alloc[0].valid && mem_alloc[0].is_store};
  assign vif.mem_alloc_br_dep0_o = mem_alloc[0].br_dep_mask;
  assign vif.mem_alloc_br_dep1_o = mem_alloc[1].br_dep_mask;

  assign vif.mem_iss_valid_o     = mem_iss.valid;
  assign vif.mem_iss_op_o        = mem_iss.lsu_op;
  assign vif.mem_iss_amo_o       = mem_iss.amo_op;
  assign vif.mem_iss_is_store_o  = mem_iss.is_store;
  assign vif.mem_iss_is_load_o   = mem_iss.is_load;
  assign vif.mem_iss_is_serial_o = mem_iss.is_serial;
  assign vif.mem_iss_base_o      = mem_iss.base_val;
  assign vif.mem_iss_sdata_o     = mem_iss.store_val;
  assign vif.mem_iss_imm_o       = mem_iss.imm;
  assign vif.mem_iss_rob_idx_o   = mem_iss.rob_idx;
  assign vif.mem_iss_pd_o        = mem_iss.pd;
  assign vif.mem_iss_rd_en_o     = mem_iss.rd_en;
  assign vif.mem_iss_lq_idx_o    = mem_iss.lq_idx;
  assign vif.mem_iss_sq_idx_o    = mem_iss.sq_idx;
  assign vif.mem_iss_br_dep_o    = mem_iss.br_dep_mask;

  assign vif.csr_priv_o          = csr_live.priv;
  assign vif.csr_satp_o          = csr_live.satp;
  assign vif.csr_mprv_o          = csr_live.mprv;
  assign vif.csr_mpp_o           = csr_live.mpp;
  assign vif.csr_sum_o           = csr_live.sum;
  assign vif.csr_mxr_o           = csr_live.mxr;
  assign vif.csr_tvm_o           = csr_live.tvm;
  assign vif.csr_tw_o            = csr_live.tw;
  assign vif.csr_tsr_o           = csr_live.tsr;
  assign vif.csr_irq_pending_o   = csr_live.irq_pending;
  assign vif.csr_irq_cause_o     = csr_live.irq_cause;
  assign vif.csr_irq_to_s_o      = csr_live.irq_to_s;

  assign vif.rvfi0_valid_o       = rvfi[0].valid;
  assign vif.rvfi0_order_o       = rvfi[0].order;
  assign vif.rvfi0_insn_o        = rvfi[0].insn;
  assign vif.rvfi0_trap_o        = rvfi[0].trap;
  assign vif.rvfi0_intr_o        = rvfi[0].intr;
  assign vif.rvfi0_mode_o        = rvfi[0].mode;
  assign vif.rvfi0_rd_addr_o     = rvfi[0].rd_addr;
  assign vif.rvfi0_rd_wdata_o    = rvfi[0].rd_wdata;
  assign vif.rvfi0_pc_rdata_o    = rvfi[0].pc_rdata;
  assign vif.rvfi0_pc_wdata_o    = rvfi[0].pc_wdata;

  assign vif.rvfi1_valid_o       = rvfi[1].valid;
  assign vif.rvfi1_order_o       = rvfi[1].order;
  assign vif.rvfi1_insn_o        = rvfi[1].insn;
  assign vif.rvfi1_trap_o        = rvfi[1].trap;
  assign vif.rvfi1_intr_o        = rvfi[1].intr;
  assign vif.rvfi1_mode_o        = rvfi[1].mode;
  assign vif.rvfi1_rd_addr_o     = rvfi[1].rd_addr;
  assign vif.rvfi1_rd_wdata_o    = rvfi[1].rd_wdata;
  assign vif.rvfi1_pc_rdata_o    = rvfi[1].pc_rdata;
  assign vif.rvfi1_pc_wdata_o    = rvfi[1].pc_wdata;

  // Register virtual interface & start UVM test
  initial begin
    uvm_config_db #(virtual backend_if)::set(null, "*", "vif", vif);
    run_test("backend_smoke_test");
  end

`ifdef DUMP_FSDB
  initial begin
    $fsdbDumpfile("dump.fsdb");
    $fsdbDumpvars(0, tb_top);
  end
`endif

  // Watchdog timeout
  initial begin
    #4000000;
    `uvm_fatal("TB_TOP", "Simulation watchdog timeout (4,000,000 ns)")
  end

endmodule
