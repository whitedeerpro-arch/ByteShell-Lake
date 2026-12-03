// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: Standard IEEE 1800.2 / UVM 1.2 Virtual Interface for bpu_ftq_wrap

`timescale 1ns/1ps

interface bpu_if (input logic clk_i);

  localparam int FTQ_W  = 4;
  localparam int RAS_W  = 4;
  localparam int META_W = 64;

  // Reset
  logic                        rst_ni;

  // IFU fetch issue channel
  logic                        ifu_req_valid_o;
  logic                        ifu_req_ready_i;
  logic [FTQ_W-1:0]            ifu_req_ftq_idx_o;
  logic [30:0]                 ifu_req_start_pc_o;
  logic                        ifu_req_cfi_valid_o;
  logic [1:0]                  ifu_req_cfi_offset_o;
  logic                        ifu_req_cfi_is_rvc_o;
  logic [2:0]                  ifu_req_cfi_type_o;
  logic                        ifu_req_pred_taken_o;
  logic [30:0]                 ifu_req_pred_target_o;
  logic [RAS_W-1:0]            ifu_req_ras_tos_o;
  logic [30:0]                 ifu_req_ras_top_val_o;
  logic [META_W-1:0]           ifu_req_meta_o;

  // IFU F2 predecode redirect
  logic                        ifu_redir_valid_i;
  logic [31:0]                 ifu_redir_pc_i;
  logic [FTQ_W-1:0]            ifu_redir_ftq_idx_i;
  logic [1:0]                  ifu_redir_cfi_off_i;
  logic                        ifu_redir_is_rvc_i;
  logic [2:0]                  ifu_redir_cfi_type_i;

  // EX0 BRU resolution / mispredict redirect
  logic                        br_valid_i;
  logic                        br_mispred_i;
  logic [FTQ_W-1:0]            br_ftq_idx_i;
  logic [1:0]                  br_ftq_offset_i;
  logic                        br_is_rvc_i;
  logic [2:0]                  br_cfi_type_i;
  logic                        br_actual_taken_i;
  logic [31:0]                 br_target_pc_i;

  // ROB-head trap/CSR flush
  logic                        trap_flush_valid_i;
  logic [31:0]                 trap_flush_pc_i;

  // 4 combinational PC-offload read ports + EX0 predicted target read port
  logic [3:0][FTQ_W-1:0]       pc_rd_idx_i;
  logic [3:0][30:0]            pc_rd_start_o;
  logic [30:0]                 ex0_pred_tgt_o;

  // 2-wide ROB commit interface
  logic [1:0]                  comm_valid_i;
  logic [1:0]                  comm_ftq_end_i;
  logic [1:0][FTQ_W-1:0]       comm_ftq_idx_i;
  logic [1:0]                  comm_br_taken_i;
  logic [1:0]                  comm_br_mispred_i;
  logic [1:0][30:0]            comm_target_pc_i;

  // Observation taps from bpu_ftq_wrap
  logic                        obs_ftq_ready_o;
  logic                        obs_s1_valid_o;
  logic [30:0]                 obs_s1_start_pc_o;
  logic                        obs_s1_pred_taken_o;
  logic [30:0]                 obs_s1_pred_target_o;
  logic                        obs_s2_override_o;
  logic                        obs_s2_valid_o;
  logic                        obs_s2_pred_taken_o;
  logic [30:0]                 obs_s2_pred_target_o;
  logic                        obs_s3_override_o;
  logic                        obs_s3_valid_o;
  logic                        obs_s3_pred_taken_o;
  logic [30:0]                 obs_s3_pred_target_o;
  logic                        obs_train_valid_o;

  // Synchronous driver clocking block
  clocking drv_cb @(posedge clk_i);
    default input #1step output #1ns;
    output ifu_req_ready_i;
    output ifu_redir_valid_i, ifu_redir_pc_i, ifu_redir_ftq_idx_i;
    output ifu_redir_cfi_off_i, ifu_redir_is_rvc_i, ifu_redir_cfi_type_i;
    output br_valid_i, br_mispred_i, br_ftq_idx_i, br_ftq_offset_i;
    output br_is_rvc_i, br_cfi_type_i, br_actual_taken_i, br_target_pc_i;
    output trap_flush_valid_i, trap_flush_pc_i;
    output comm_valid_i, comm_ftq_end_i, comm_ftq_idx_i;
    output comm_br_taken_i, comm_br_mispred_i, comm_target_pc_i;

    input  ifu_req_valid_o, ifu_req_ftq_idx_o, ifu_req_start_pc_o;
    input  ifu_req_cfi_valid_o, ifu_req_cfi_offset_o, ifu_req_cfi_is_rvc_o;
    input  ifu_req_pred_taken_o, pc_rd_start_o, ex0_pred_tgt_o;
    input  obs_ftq_ready_o, obs_s2_override_o, obs_s3_override_o, obs_train_valid_o;
  endclocking

  // Synchronous passive monitor clocking block
  clocking mon_cb @(posedge clk_i);
    default input #1step output #1ns;
    input  rst_ni;
    input  ifu_req_valid_o, ifu_req_ready_i, ifu_req_ftq_idx_o, ifu_req_start_pc_o;
    input  ifu_req_cfi_valid_o, ifu_req_cfi_offset_o, ifu_req_cfi_is_rvc_o;
    input  ifu_req_pred_taken_o;
    input  ifu_redir_valid_i, ifu_redir_pc_i, ifu_redir_ftq_idx_i;
    input  ifu_redir_cfi_off_i, ifu_redir_is_rvc_i, ifu_redir_cfi_type_i;
    input  br_valid_i, br_mispred_i, br_ftq_idx_i, br_ftq_offset_i;
    input  br_is_rvc_i, br_cfi_type_i, br_actual_taken_i, br_target_pc_i;
    input  trap_flush_valid_i, trap_flush_pc_i;
    input  pc_rd_idx_i, pc_rd_start_o, ex0_pred_tgt_o;
    input  comm_valid_i, comm_ftq_end_i, comm_ftq_idx_i;
    input  comm_br_taken_i, comm_br_mispred_i, comm_target_pc_i;
    input  obs_ftq_ready_o, obs_s1_valid_o, obs_s1_start_pc_o;
    input  obs_s1_pred_taken_o, obs_s1_pred_target_o;
    input  obs_s2_override_o, obs_s3_override_o, obs_s3_valid_o;
    input  obs_s3_pred_taken_o, obs_s3_pred_target_o, obs_train_valid_o;
  endclocking

  // Protocol & v1.3 Invariant SVA Assertions
  property p_no_s2_override_v13;
    @(posedge clk_i) disable iff (!rst_ni)
      (obs_s2_override_o === 1'b0);
  endproperty
  a_no_s2_override_v13: assert property (p_no_s2_override_v13)
    else $error("[bpu_if] v1.3 invariant violated: obs_s2_override_o asserted!");

  property p_ifu_req_ctrl_known;
    @(posedge clk_i) disable iff (!rst_ni)
      (!$isunknown(ifu_req_valid_o) && !$isunknown(obs_ftq_ready_o));
  endproperty
  a_ifu_req_ctrl_known: assert property (p_ifu_req_ctrl_known)
    else $error("[bpu_if] Unknown X/Z on ifu_req_valid_o or obs_ftq_ready_o!");

  property p_ifu_req_payload_known;
    @(posedge clk_i) disable iff (!rst_ni)
      ifu_req_valid_o |-> (!$isunknown(ifu_req_ftq_idx_o) &&
                           !$isunknown(ifu_req_start_pc_o) &&
                           !$isunknown(ifu_req_pred_taken_o));
  endproperty
  a_ifu_req_payload_known: assert property (p_ifu_req_payload_known)
    else $error("[bpu_if] Unknown X/Z on valid IFU fetch request payload!");

endinterface
