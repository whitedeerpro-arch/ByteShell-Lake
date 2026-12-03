// SPDX-License-Identifier: MIT
// Flat-pin Verilator wrapper for standalone Lockstep Diff-Test of Block C (core_midend_backend)

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module backend_difftest_wrap (
  input  logic        clk_i,
  input  logic        rst_ni,

  // Flat 2-wide IBuffer feed
  input  logic        ib0_valid_i,
  input  logic [31:0] ib0_inst_i,
  input  logic        ib0_is_rvc_i,
  input  logic [3:0]  ib0_ftq_idx_i,
  input  logic [1:0]  ib0_ftq_off_i,
  input  logic        ib0_pred_taken_i,
  input  logic        ib0_exc_valid_i,
  input  logic [3:0]  ib0_exc_code_i,
  input  logic        ib0_exc_hi_i,

  input  logic        ib1_valid_i,
  input  logic [31:0] ib1_inst_i,
  input  logic        ib1_is_rvc_i,
  input  logic [3:0]  ib1_ftq_idx_i,
  input  logic [1:0]  ib1_ftq_off_i,
  input  logic        ib1_pred_taken_i,
  input  logic        ib1_exc_valid_i,
  input  logic [3:0]  ib1_exc_code_i,
  input  logic        ib1_exc_hi_i,

  output logic [1:0]  ibuf_ready_o,

  // FTQ PC lookup (4 ports) & EX0 pred target
  output logic [3:0]  ftq_idx0_o,
  output logic [3:0]  ftq_idx1_o,
  output logic [3:0]  ftq_idx2_o,
  output logic [3:0]  ftq_idx3_o,
  input  logic [30:0] ftq_start0_i,
  input  logic [30:0] ftq_start1_i,
  input  logic [30:0] ftq_start2_i,
  input  logic [30:0] ftq_start3_i,
  input  logic [30:0] ftq_ex0_pred_tgt_i,

  // Branch redirect & Trap flush
  output logic        br_valid_o,
  output logic        br_mispred_o,
  output logic [3:0]  br_chkpt_mask_o,
  output logic [31:0] br_target_pc_o,
  output logic        trap_flush_o,
  output logic [31:0] trap_flush_pc_o,

  // MemBlock Issue & WB (flat)
  output logic        mem_iss_valid_o,
  output logic [3:0]  mem_iss_op_o,
  output logic [3:0]  mem_iss_amo_o,
  output logic        mem_iss_is_store_o,
  output logic        mem_iss_is_load_o,
  output logic        mem_iss_is_serial_o,
  output logic [31:0] mem_iss_base_o,
  output logic [31:0] mem_iss_sdata_o,
  output logic [31:0] mem_iss_imm_o,
  output logic [4:0]  mem_iss_rob_idx_o,
  output logic [5:0]  mem_iss_pd_o,
  output logic        mem_iss_rd_en_o,
  output logic [2:0]  mem_iss_sq_idx_o,
  output logic [3:0]  mem_iss_br_dep_o,
  output logic [4:0]  rob_head_idx_o,

  input  logic        mem_wb_valid_i,
  input  logic [4:0]  mem_wb_rob_idx_i,
  input  logic        mem_wb_rd_en_i,
  input  logic [5:0]  mem_wb_pd_i,
  input  logic [31:0] mem_wb_data_i,
  input  logic        mem_wb_exc_valid_i,
  input  logic [3:0]  mem_wb_exc_code_i,
  input  logic [31:0] mem_wb_exc_tval_i,

  output logic        comm_store_valid_o,
  output logic [2:0]  comm_sq_idx_o,
  output logic [1:0]  mem_alloc_store_o,
  output logic [1:0]  mem_alloc_load_o,
  output logic [3:0]  mem_alloc_br_dep0_o,
  output logic [3:0]  mem_alloc_br_dep1_o,
  input  logic [3:0]  lq_free_cnt_i,
  input  logic [3:0]  sq_free_cnt_i,
  input  logic [2:0]  alloc_sq_idx0_i,
  input  logic [2:0]  alloc_sq_idx1_i,
  input  logic        sq_empty_i,

  // Live CSR export (for mock Sv32 translation in TB)
  output logic [1:0]  csr_priv_o,
  output logic [31:0] csr_satp_o,
  output logic        csr_mprv_o,
  output logic [1:0]  csr_mpp_o,
  output logic        csr_sum_o,
  output logic        csr_mxr_o,

  // External timer/IRQ
  input  logic [63:0] mtime_i,
  input  logic        irq_mtip_i,

  // 2-Slot RVFI Commit Observation (flat)
  output logic        rvfi0_valid_o,
  output logic [31:0] rvfi0_insn_o,
  output logic        rvfi0_trap_o,
  output logic        rvfi0_intr_o,
  output logic [1:0]  rvfi0_mode_o,
  output logic [4:0]  rvfi0_rd_addr_o,
  output logic [31:0] rvfi0_rd_wdata_o,
  output logic [31:0] rvfi0_pc_rdata_o,
  output logic [31:0] rvfi0_pc_wdata_o,

  output logic        rvfi1_valid_o,
  output logic [31:0] rvfi1_insn_o,
  output logic        rvfi1_trap_o,
  output logic [1:0]  rvfi1_mode_o,
  output logic [4:0]  rvfi1_rd_addr_o,
  output logic [31:0] rvfi1_rd_wdata_o,
  output logic [31:0] rvfi1_pc_rdata_o,
  output logic [31:0] rvfi1_pc_wdata_o
);

  if_ibuf_pkt_t [1:0]          ib_pkt;
  logic [3:0][CORE_FTQ_W-1:0]  ftq_idx;
  logic [3:0][30:0]            ftq_start;
  br_redir_t                   br_redir;
  trap_flush_t                 trap_flush;
  mem_alloc_t [1:0]            mem_alloc;
  mem_issue_t                  mem_iss;
  cdb_wb_t                     mem_wb;
  csr_live_t                   csr_live;
  rvfi_pkt_t [1:0]             rvfi;
  logic [1:0][CORE_LQ_W-1:0]   alloc_lq_idx;
  logic [1:0][CORE_SQ_W-1:0]   alloc_sq_idx;

  always_comb begin
    ib_pkt[0]            = '0;
    ib_pkt[0].valid      = ib0_valid_i;
    ib_pkt[0].inst       = ib0_inst_i;
    ib_pkt[0].is_rvc     = ib0_is_rvc_i;
    ib_pkt[0].ftq_idx    = ib0_ftq_idx_i;
    ib_pkt[0].ftq_offset = ib0_ftq_off_i;
    ib_pkt[0].pred_taken = ib0_pred_taken_i;
    ib_pkt[0].exc_valid  = ib0_exc_valid_i;
    ib_pkt[0].exc_code   = ib0_exc_code_i;
    ib_pkt[0].exc_hi_half= ib0_exc_hi_i;

    ib_pkt[1]            = '0;
    ib_pkt[1].valid      = ib1_valid_i;
    ib_pkt[1].inst       = ib1_inst_i;
    ib_pkt[1].is_rvc     = ib1_is_rvc_i;
    ib_pkt[1].ftq_idx    = ib1_ftq_idx_i;
    ib_pkt[1].ftq_offset = ib1_ftq_off_i;
    ib_pkt[1].pred_taken = ib1_pred_taken_i;
    ib_pkt[1].exc_valid  = ib1_exc_valid_i;
    ib_pkt[1].exc_code   = ib1_exc_code_i;
    ib_pkt[1].exc_hi_half= ib1_exc_hi_i;

    ftq_start[0] = ftq_start0_i;
    ftq_start[1] = ftq_start1_i;
    ftq_start[2] = ftq_start2_i;
    ftq_start[3] = ftq_start3_i;

    alloc_lq_idx[0] = 3'd0;
    alloc_lq_idx[1] = 3'd1;
    alloc_sq_idx[0] = alloc_sq_idx0_i;
    alloc_sq_idx[1] = alloc_sq_idx1_i;

    mem_wb           = '0;
    mem_wb.valid     = mem_wb_valid_i;
    mem_wb.rob_idx   = mem_wb_rob_idx_i;
    mem_wb.rd_en     = mem_wb_rd_en_i;
    mem_wb.pd        = mem_wb_pd_i;
    mem_wb.data      = mem_wb_data_i;
    mem_wb.exc_valid = mem_wb_exc_valid_i;
    mem_wb.exc_code  = mem_wb_exc_code_i;
    mem_wb.exc_tval  = mem_wb_exc_tval_i;
  end

  logic [1:0] unused_cv, unused_fe, unused_bt, unused_bm, unused_cl;
  logic [1:0][CORE_FTQ_W-1:0] unused_fi;
  logic [1:0][30:0] unused_tp;
  logic [1:0][CORE_LQ_W-1:0] unused_lq;
  logic unused_dig_v, unused_dig_ld, unused_dig_a0;
  logic [9:0] unused_dig_d;

  core_midend_backend #(.ENABLE_RVC(1'b1)) u_dut (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .ibuf_pkt_i         (ib_pkt),
    .ibuf_ready_o       (ibuf_ready_o),
    .ftq_pc_idx_o       (ftq_idx),
    .ftq_pc_start_i     (ftq_start),
    .ftq_ex0_pred_tgt_i (ftq_ex0_pred_tgt_i),
    .br_redir_o         (br_redir),
    .trap_flush_o       (trap_flush),
    .comm_valid_o       (unused_cv),
    .comm_ftq_end_o     (unused_fe),
    .comm_ftq_idx_o     (unused_fi),
    .comm_br_taken_o    (unused_bt),
    .comm_br_mispred_o  (unused_bm),
    .comm_target_pc_o   (unused_tp),
    .mem_alloc_o        (mem_alloc),
    .lq_free_cnt_i      (lq_free_cnt_i),
    .sq_free_cnt_i      (sq_free_cnt_i),
    .alloc_lq_idx_i     (alloc_lq_idx),
    .alloc_sq_idx_i     (alloc_sq_idx),
    .mem_iss_o          (mem_iss),
    .mem_iss_ready_i    (1'b1),
    .rob_head_idx_o     (rob_head_idx_o),
    .mem_wb_i           (mem_wb),
    .mem_wkp_valid_i    (mem_wb_valid_i && mem_wb_rd_en_i),
    .mem_wkp_pd_i       (mem_wb_pd_i),
    .comm_store_valid_o (comm_store_valid_o),
    .comm_sq_idx_o      (comm_sq_idx_o),
    .comm_load_valid_o  (unused_cl),
    .comm_lq_idx_o      (unused_lq),
    .sq_empty_i         (sq_empty_i),
    .fencei_done_i      (1'b1),
    .rvfi_mem_valid_i   (1'b0),
    .rvfi_mem_rob_idx_i (5'd0),
    .rvfi_mem_addr_i    (32'd0),
    .rvfi_mem_rmask_i   (4'd0),
    .rvfi_mem_wmask_i   (4'd0),
    .rvfi_mem_rdata_i   (32'd0),
    .rvfi_mem_wdata_i   (32'd0),
    .mtime_i            (mtime_i),
    .irq_msip_i         (1'b0),
    .irq_mtip_i         (irq_mtip_i),
    .irq_meip_i         (1'b0),
    .irq_seip_i         (1'b0),
    .csr_live_o           (csr_live),
    .rvfi_o               (rvfi),
    .bpu_wb_dig_valid_o   (unused_dig_v),
    .bpu_wb_dig_is_load_o (unused_dig_ld),
    .bpu_wb_dig_is_a0_o   (unused_dig_a0),
    .bpu_wb_dig_data_o    (unused_dig_d)
  );

  assign ftq_idx0_o         = ftq_idx[0];
  assign ftq_idx1_o         = ftq_idx[1];
  assign ftq_idx2_o         = ftq_idx[2];
  assign ftq_idx3_o         = ftq_idx[3];
  assign br_valid_o         = br_redir.valid;
  assign br_mispred_o       = br_redir.mispred;
  assign br_chkpt_mask_o    = br_redir.chkpt_mask;
  assign br_target_pc_o     = br_redir.target_pc;
  assign trap_flush_o       = trap_flush.flush_valid;
  assign trap_flush_pc_o    = trap_flush.flush_pc;

  assign mem_iss_valid_o    = mem_iss.valid;
  assign mem_iss_op_o       = mem_iss.lsu_op;
  assign mem_iss_amo_o      = mem_iss.amo_op;
  assign mem_iss_is_store_o = mem_iss.is_store;
  assign mem_iss_is_load_o  = mem_iss.is_load;
  assign mem_iss_is_serial_o= mem_iss.is_serial;
  assign mem_iss_base_o     = mem_iss.base_val;
  assign mem_iss_sdata_o    = mem_iss.store_val;
  assign mem_iss_imm_o      = mem_iss.imm;
  assign mem_iss_rob_idx_o  = mem_iss.rob_idx;
  assign mem_iss_pd_o       = mem_iss.pd;
  assign mem_iss_rd_en_o    = mem_iss.rd_en;
  assign mem_iss_sq_idx_o   = mem_iss.sq_idx;
  assign mem_iss_br_dep_o   = mem_iss.br_dep_mask;
  assign mem_alloc_store_o   = {mem_alloc[1].valid && mem_alloc[1].is_store,
                                mem_alloc[0].valid && mem_alloc[0].is_store};
  assign mem_alloc_load_o    = {mem_alloc[1].valid && mem_alloc[1].is_load,
                                mem_alloc[0].valid && mem_alloc[0].is_load};
  assign mem_alloc_br_dep0_o = mem_alloc[0].br_dep_mask;
  assign mem_alloc_br_dep1_o = mem_alloc[1].br_dep_mask;

  assign csr_priv_o = csr_live.priv;
  assign csr_satp_o = csr_live.satp;
  assign csr_mprv_o = csr_live.mprv;
  assign csr_mpp_o  = csr_live.mpp;
  assign csr_sum_o  = csr_live.sum;
  assign csr_mxr_o  = csr_live.mxr;

  assign rvfi0_valid_o    = rvfi[0].valid;
  assign rvfi0_insn_o     = rvfi[0].insn;
  assign rvfi0_trap_o     = rvfi[0].trap;
  assign rvfi0_intr_o     = rvfi[0].intr;
  assign rvfi0_mode_o     = rvfi[0].mode;
  assign rvfi0_rd_addr_o  = rvfi[0].rd_addr;
  assign rvfi0_rd_wdata_o = rvfi[0].rd_wdata;
  assign rvfi0_pc_rdata_o = rvfi[0].pc_rdata;
  assign rvfi0_pc_wdata_o = rvfi[0].pc_wdata;

  assign rvfi1_valid_o    = rvfi[1].valid;
  assign rvfi1_insn_o     = rvfi[1].insn;
  assign rvfi1_trap_o     = rvfi[1].trap;
  assign rvfi1_mode_o     = rvfi[1].mode;
  assign rvfi1_rd_addr_o  = rvfi[1].rd_addr;
  assign rvfi1_rd_wdata_o = rvfi[1].rd_wdata;
  assign rvfi1_pc_rdata_o = rvfi[1].pc_rdata;
  assign rvfi1_pc_wdata_o = rvfi[1].pc_wdata;

endmodule
