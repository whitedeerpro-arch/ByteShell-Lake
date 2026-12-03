// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A (v1.3): Standard IEEE 1800.2 / UVM 1.2 Top-Level Testbench
// Instantiates bpu_ftq_wrap #(.BPU_PROFILE(1)) under +define+SIM_OPENRAM_NEGEDGE

`timescale 1ns/1ps

module tb_top;
  import uvm_pkg::*;
  import bpu_pkg::*;
  `include "uvm_macros.svh"

  // Clock & async active-low reset (100 MHz -> 5 ns half-period for OpenRAM negedge launch)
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
    `uvm_info("TB_TOP", "Reset released (BPU_PROFILE=1, SIM_OPENRAM_NEGEDGE enabled)", UVM_LOW)
  end

  // Virtual Interface
  bpu_if vif (.clk_i(clk));
  assign vif.rst_ni = rst_n;

  // DUT: CoreKernel-O2 Block A (core_bpu + core_ftq)
  bpu_ftq_wrap #(
    .BPU_PROFILE (1),
    .RESET_PC    (32'h0000_1000)
  ) u_dut (
    .clk_i                 (clk),
    .rst_ni                (vif.rst_ni),

    .ifu_req_valid_o       (vif.ifu_req_valid_o),
    .ifu_req_ready_i       (vif.ifu_req_ready_i),
    .ifu_req_ftq_idx_o     (vif.ifu_req_ftq_idx_o),
    .ifu_req_start_pc_o    (vif.ifu_req_start_pc_o),
    .ifu_req_cfi_valid_o   (vif.ifu_req_cfi_valid_o),
    .ifu_req_cfi_offset_o  (vif.ifu_req_cfi_offset_o),
    .ifu_req_cfi_is_rvc_o  (vif.ifu_req_cfi_is_rvc_o),
    .ifu_req_cfi_type_o    (vif.ifu_req_cfi_type_o),
    .ifu_req_pred_taken_o  (vif.ifu_req_pred_taken_o),
    .ifu_req_pred_target_o (vif.ifu_req_pred_target_o),
    .ifu_req_ras_tos_o     (vif.ifu_req_ras_tos_o),
    .ifu_req_ras_top_val_o (vif.ifu_req_ras_top_val_o),
    .ifu_req_meta_o        (vif.ifu_req_meta_o),

    .ifu_redir_valid_i     (vif.ifu_redir_valid_i),
    .ifu_redir_pc_i        (vif.ifu_redir_pc_i),
    .ifu_redir_ftq_idx_i   (vif.ifu_redir_ftq_idx_i),
    .ifu_redir_cfi_off_i   (vif.ifu_redir_cfi_off_i),
    .ifu_redir_is_rvc_i    (vif.ifu_redir_is_rvc_i),
    .ifu_redir_cfi_type_i  (vif.ifu_redir_cfi_type_i),

    .br_valid_i            (vif.br_valid_i),
    .br_mispred_i          (vif.br_mispred_i),
    .br_ftq_idx_i          (vif.br_ftq_idx_i),
    .br_ftq_offset_i       (vif.br_ftq_offset_i),
    .br_is_rvc_i           (vif.br_is_rvc_i),
    .br_cfi_type_i         (vif.br_cfi_type_i),
    .br_actual_taken_i     (vif.br_actual_taken_i),
    .br_target_pc_i        (vif.br_target_pc_i),

    .trap_flush_valid_i    (vif.trap_flush_valid_i),
    .trap_flush_pc_i       (vif.trap_flush_pc_i),

    .pc_rd_idx_i           (vif.pc_rd_idx_i),
    .pc_rd_start_o         (vif.pc_rd_start_o),
    .ex0_pred_tgt_o        (vif.ex0_pred_tgt_o),

    .comm_valid_i          (vif.comm_valid_i),
    .comm_ftq_end_i        (vif.comm_ftq_end_i),
    .comm_ftq_idx_i        (vif.comm_ftq_idx_i),
    .comm_br_taken_i       (vif.comm_br_taken_i),
    .comm_br_mispred_i     (vif.comm_br_mispred_i),
    .comm_target_pc_i      (vif.comm_target_pc_i),

    .wb_dig_valid_i        (1'b0),
    .wb_dig_is_load_i      (1'b0),
    .wb_dig_is_a0_i        (1'b0),
    .wb_dig_data_i         (10'd0),

    .obs_ftq_ready_o       (vif.obs_ftq_ready_o),
    .obs_s1_valid_o        (vif.obs_s1_valid_o),
    .obs_s1_start_pc_o     (vif.obs_s1_start_pc_o),
    .obs_s1_pred_taken_o   (vif.obs_s1_pred_taken_o),
    .obs_s1_pred_target_o  (vif.obs_s1_pred_target_o),
    .obs_s2_override_o     (vif.obs_s2_override_o),
    .obs_s2_valid_o        (vif.obs_s2_valid_o),
    .obs_s2_pred_taken_o   (vif.obs_s2_pred_taken_o),
    .obs_s2_pred_target_o  (vif.obs_s2_pred_target_o),
    .obs_s3_override_o     (vif.obs_s3_override_o),
    .obs_s3_valid_o        (vif.obs_s3_valid_o),
    .obs_s3_pred_taken_o   (vif.obs_s3_pred_taken_o),
    .obs_s3_pred_target_o  (vif.obs_s3_pred_target_o),
    .obs_train_valid_o     (vif.obs_train_valid_o)
  );

  // Register virtual interface into uvm_config_db & start UVM test
  initial begin
    uvm_config_db #(virtual bpu_if)::set(null, "*", "vif", vif);
    run_test("bpu_smoke_test");
  end

`ifdef DUMP_FSDB
  initial begin
    $fsdbDumpfile("dump.fsdb");
    $fsdbDumpvars(0, tb_top);
  end
`endif

  // Watchdog timeout
  initial begin
    #2000000;
    `uvm_fatal("TB_TOP", "Simulation watchdog timeout (2,000,000 ns)")
  end

endmodule
