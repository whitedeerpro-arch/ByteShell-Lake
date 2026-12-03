// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: Unit-Test & Synthesis Wrapper connecting core_bpu + core_ftq
//
// Used by:
//   - dv/unit/bpu/bpu_ftq_tb.cpp (Verilator C++17 unit TB for BPU_PROFILE=0 and BPU_PROFILE=1)
//   - syn/check_yosys.sh sky130 & lut4 (independent Block A synthesis & area signoff)
//   - Synopsys VCS 2018.09 compile & lint check

`timescale 1ns/1ps
`include "core_defs.svh"

module bpu_ftq_wrap #(
  parameter int          BPU_PROFILE = 1,
  parameter logic [31:0] RESET_PC    = 32'h0000_1000
) (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  // IFU fetch issue channel
  output logic                         ifu_req_valid_o,
  input  logic                         ifu_req_ready_i,
  output logic [CORE_FTQ_W-1:0]        ifu_req_ftq_idx_o,
  output logic [30:0]                  ifu_req_start_pc_o,
  output logic                         ifu_req_cfi_valid_o,
  output logic [1:0]                   ifu_req_cfi_offset_o,
  output logic                         ifu_req_cfi_is_rvc_o,
  output logic [2:0]                   ifu_req_cfi_type_o,
  output logic                         ifu_req_pred_taken_o,
  output logic [30:0]                  ifu_req_pred_target_o,
  output logic [CORE_RAS_W-1:0]        ifu_req_ras_tos_o,
  output logic [30:0]                  ifu_req_ras_top_val_o,
  output logic [CORE_BPU_META_W-1:0]   ifu_req_meta_o,

  // IFU F2 predecode redirect
  input  logic                         ifu_redir_valid_i,
  input  logic [31:0]                  ifu_redir_pc_i,
  input  logic [CORE_FTQ_W-1:0]        ifu_redir_ftq_idx_i,
  input  logic [1:0]                   ifu_redir_cfi_off_i,
  input  logic                         ifu_redir_is_rvc_i,
  input  logic [2:0]                   ifu_redir_cfi_type_i,

  // EX0 BRU resolution / mispredict redirect
  input  logic                         br_valid_i,
  input  logic                         br_mispred_i,
  input  logic [CORE_FTQ_W-1:0]        br_ftq_idx_i,
  input  logic [1:0]                   br_ftq_offset_i,
  input  logic                         br_is_rvc_i,
  input  logic [2:0]                   br_cfi_type_i,
  input  logic                         br_actual_taken_i,
  input  logic [31:0]                  br_target_pc_i,

  // ROB-head trap/CSR flush
  input  logic                         trap_flush_valid_i,
  input  logic [31:0]                  trap_flush_pc_i,

  // 4 combinational PC-offload read ports + EX0 predicted target read port
  input  logic [3:0][CORE_FTQ_W-1:0]   pc_rd_idx_i,
  output logic [3:0][30:0]             pc_rd_start_o,
  output logic [30:0]                  ex0_pred_tgt_o,

  // 2-wide ROB commit interface
  input  logic [1:0]                   comm_valid_i,
  input  logic [1:0]                   comm_ftq_end_i,
  input  logic [1:0][CORE_FTQ_W-1:0]   comm_ftq_idx_i,
  input  logic [1:0]                   comm_br_taken_i,
  input  logic [1:0]                   comm_br_mispred_i,
  input  logic [1:0][30:0]             comm_target_pc_i,

  // Backend DataSC writeback digest tap (pred-lab ck_deploy_4kb)
  input  logic                         wb_dig_valid_i,
  input  logic                         wb_dig_is_load_i,
  input  logic                         wb_dig_is_a0_i,
  input  logic [9:0]                   wb_dig_data_i,

  // Observation taps for DV verification (zero synthesis overhead)
  output logic                         obs_ftq_ready_o,
  output logic                         obs_s1_valid_o,
  output logic [30:0]                  obs_s1_start_pc_o,
  output logic                         obs_s1_pred_taken_o,
  output logic [30:0]                  obs_s1_pred_target_o,
  output logic                         obs_s2_override_o,
  output logic                         obs_s2_valid_o,
  output logic                         obs_s2_pred_taken_o,
  output logic [30:0]                  obs_s2_pred_target_o,
  output logic                         obs_s3_override_o,
  output logic                         obs_s3_valid_o,
  output logic                         obs_s3_pred_taken_o,
  output logic [30:0]                  obs_s3_pred_target_o,
  output logic                         obs_train_valid_o
);

  logic                        ftq_ready;
  bpu_pred_t                   s1_pred;
  logic                        s2_override;
  bpu_pred_t                   s2_pred;
  logic                        s3_override;
  bpu_pred_t                   s3_pred;
  ftq_ifu_req_t                ifu_req_pred;

  logic [CORE_RAS_W-1:0]       br_recover_ras_tos;
  logic [30:0]                 br_recover_ras_top;
  logic [30:0]                 br_recover_call_pc;
  logic [CORE_BPU_META_W-1:0]  br_recover_meta;
  logic                        ftq_train_busy;
  bpu_train_t                  train_pkt;

  br_redir_t                   br_redir;
  trap_flush_t                 trap_flush;

  always_comb begin
    br_redir              = '0;
    br_redir.valid        = br_valid_i;
    br_redir.mispred      = br_mispred_i;
    br_redir.ftq_idx      = br_ftq_idx_i;
    br_redir.ftq_offset   = br_ftq_offset_i;
    br_redir.is_rvc       = br_is_rvc_i;
    br_redir.cfi_type     = br_cfi_type_i;
    br_redir.actual_taken = br_actual_taken_i;
    br_redir.target_pc    = br_target_pc_i;

    trap_flush             = '0;
    trap_flush.flush_valid = trap_flush_valid_i;
    trap_flush.flush_pc    = trap_flush_pc_i;
  end

  /* verilator lint_off UNUSED */
  logic [5:0][31:0] bpu_mbist_rdata_unused;
  /* verilator lint_on UNUSED */

  core_bpu #(
    .BPU_PROFILE (BPU_PROFILE),
    .RESET_PC    (RESET_PC)
  ) u_bpu (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .ftq_ready_i          (ftq_ready),
    .s1_pred_o            (s1_pred),
    .s2_override_o        (s2_override),
    .s2_pred_o            (s2_pred),
    .s3_override_o        (s3_override),
    .s3_pred_o            (s3_pred),
    .ifu_redir_valid_i    (ifu_redir_valid_i),
    .ifu_redir_pc_i       (ifu_redir_pc_i),
    .ifu_redir_cfi_type_i (ifu_redir_cfi_type_i),
    .br_redir_i           (br_redir),
    .br_recover_ras_tos_i (br_recover_ras_tos),
    .br_recover_ras_top_i (br_recover_ras_top),
    .br_recover_call_pc_i (br_recover_call_pc),
    .br_recover_meta_i    (br_recover_meta),
    .ftq_train_busy_i     (ftq_train_busy),
    .trap_flush_i         (trap_flush),
    .train_i              (train_pkt),
    .wb_dig_valid_i       (wb_dig_valid_i),
    .wb_dig_is_load_i     (wb_dig_is_load_i),
    .wb_dig_is_a0_i       (wb_dig_is_a0_i),
    .wb_dig_data_i        (wb_dig_data_i),
    .mbist_en_i           (1'b0),
    .mbist_csb0_2k_i      (1'b1),
    .mbist_csb0_1k_i      (1'b1),
    .mbist_web0_i         (1'b1),
    .mbist_wmask0_i       (4'b0),
    .mbist_addr0_i        (9'b0),
    .mbist_din0_i         (32'b0),
    .mbist_csb1_2k_i      (1'b1),
    .mbist_csb1_1k_i      (1'b1),
    .mbist_addr1_i        (9'b0),
    .mbist_rd_p1_i        (1'b0),
    .mbist_rdata_o        (bpu_mbist_rdata_unused)
  );

  core_ftq #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_ftq (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .ftq_ready_o          (ftq_ready),
    .s1_pred_i            (s1_pred),
    .s2_override_i        (s2_override),
    .s2_pred_i            (s2_pred),
    .s3_override_i        (s3_override),
    .s3_pred_i            (s3_pred),
    .ifu_req_valid_o      (ifu_req_valid_o),
    .ifu_req_ready_i      (ifu_req_ready_i),
    .ifu_req_ftq_idx_o    (ifu_req_ftq_idx_o),
    .ifu_req_pred_o       (ifu_req_pred),
    .ifu_redir_valid_i    (ifu_redir_valid_i),
    .ifu_redir_ftq_idx_i  (ifu_redir_ftq_idx_i),
    .ifu_redir_cfi_off_i  (ifu_redir_cfi_off_i),
    .ifu_redir_is_rvc_i   (ifu_redir_is_rvc_i),
    .ifu_redir_cfi_type_i (ifu_redir_cfi_type_i),
    .ifu_redir_target_i   (ifu_redir_pc_i[31:1]),
    .br_redir_i           (br_redir),
    .br_recover_ras_tos_o (br_recover_ras_tos),
    .br_recover_ras_top_o (br_recover_ras_top),
    .br_recover_call_pc_o (br_recover_call_pc),
    .br_recover_meta_o    (br_recover_meta),
    .ftq_train_busy_o     (ftq_train_busy),
    .trap_flush_i         (trap_flush),
    .pc_rd_idx_i          (pc_rd_idx_i),
    .pc_rd_start_o        (pc_rd_start_o),
    .ex0_pred_tgt_o       (ex0_pred_tgt_o),
    .comm_valid_i         (comm_valid_i),
    .comm_ftq_end_i       (comm_ftq_end_i),
    .comm_ftq_idx_i       (comm_ftq_idx_i),
    .comm_br_taken_i      (comm_br_taken_i),
    .comm_br_mispred_i    (comm_br_mispred_i),
    .comm_target_pc_i     (comm_target_pc_i),
    .train_o              (train_pkt)
  );

  assign ifu_req_start_pc_o    = ifu_req_pred.start_pc;
  assign ifu_req_cfi_valid_o   = ifu_req_pred.cfi_valid;
  assign ifu_req_cfi_offset_o  = ifu_req_pred.cfi_offset;
  assign ifu_req_cfi_is_rvc_o  = ifu_req_pred.cfi_is_rvc;
  assign ifu_req_cfi_type_o    = CFI_NONE;
  assign ifu_req_pred_taken_o  = ifu_req_pred.pred_taken;
  assign ifu_req_pred_target_o = 31'd0;
  assign ifu_req_ras_tos_o     = {CORE_RAS_W{1'b0}};
  assign ifu_req_ras_top_val_o = ifu_req_pred.ras_top_val;
  assign ifu_req_meta_o        = {CORE_BPU_META_W{1'b0}};

  assign obs_ftq_ready_o       = ftq_ready;
  assign obs_s1_valid_o        = s1_pred.valid;
  assign obs_s1_start_pc_o     = s1_pred.start_pc;
  assign obs_s1_pred_taken_o   = s1_pred.pred_taken;
  assign obs_s1_pred_target_o  = s1_pred.pred_target;
  assign obs_s2_override_o     = s2_override;
  assign obs_s2_valid_o        = s2_pred.valid;
  assign obs_s2_pred_taken_o   = s2_pred.pred_taken;
  assign obs_s2_pred_target_o  = s2_pred.pred_target;
  assign obs_s3_override_o     = s3_override;
  assign obs_s3_valid_o        = s3_pred.valid;
  assign obs_s3_pred_taken_o   = s3_pred.pred_taken;
  assign obs_s3_pred_target_o  = s3_pred.pred_target;
  assign obs_train_valid_o     = train_pkt.valid;

endmodule
