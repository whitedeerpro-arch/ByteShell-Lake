// SPDX-License-Identifier: MIT
// M0 Triple-Tool Gate Harness: Exercises core_defs.svh, core_csr_defs.svh,
// core_skid_buf, core_sync_fifo, core_age_select, and both 2KB & 1KB OpenRAM wrappers
// simultaneously across Verilator 4.028, Yosys 0.38 (LUT4 + SKY130A), and VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"

module core_m0_smoke_top (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        flush_i,

  // Skid buffer test ports
  input  logic        skid_in_valid_i,
  output logic        skid_in_ready_o,
  input  logic [31:0] skid_in_data_i,
  output logic        skid_out_valid_o,
  input  logic        skid_out_ready_i,
  output logic [31:0] skid_out_data_o,

  // Sync FIFO test ports
  input  logic        fifo_push_valid_i,
  output logic        fifo_push_ready_o,
  input  logic [31:0] fifo_push_data_i,
  output logic        fifo_pop_valid_o,
  input  logic        fifo_pop_ready_i,
  output logic [31:0] fifo_pop_data_o,
  output logic [3:0]  fifo_count_o,

  // Age-matrix oldest-first selector test ports (N=8)
  input  logic        age_alloc0_valid_i,
  input  logic [2:0]  age_alloc0_idx_i,
  input  logic        age_alloc1_valid_i,
  input  logic [2:0]  age_alloc1_idx_i,
  input  logic [7:0]  age_req_mask_i,
  output logic        age_grant_valid_o,
  output logic [7:0]  age_grant_oh_o,
  output logic [2:0]  age_grant_idx_o,

  // OpenRAM 2KB wrapper test ports
  input  logic        sram2k_csb0_i,
  input  logic        sram2k_web0_i,
  input  logic [3:0]  sram2k_wmask0_i,
  input  logic [8:0]  sram2k_addr0_i,
  input  logic [31:0] sram2k_din0_i,
  output logic [31:0] sram2k_dout0_o,
  input  logic        sram2k_csb1_i,
  input  logic [8:0]  sram2k_addr1_i,
  output logic [31:0] sram2k_dout1_o,

  // OpenRAM 1KB wrapper test ports
  input  logic        sram1k_csb0_i,
  input  logic        sram1k_web0_i,
  input  logic [3:0]  sram1k_wmask0_i,
  input  logic [7:0]  sram1k_addr0_i,
  input  logic [31:0] sram1k_din0_i,
  output logic [31:0] sram1k_dout0_o,
  input  logic        sram1k_csb1_i,
  input  logic [7:0]  sram1k_addr1_i,
  output logic [31:0] sram1k_dout1_o,

  // Packed struct elaboration sanity port (verifies core_defs.svh packed structs)
  input  cdb_wb_t     wb_in_i,
  output cdb_wb_t     wb_out_o
);

  // Registered capture of OpenRAM outputs (enforcing zero-comb-after-dout rule)
  logic [31:0] sram2k_dout0_raw, sram2k_dout1_raw;
  logic [31:0] sram1k_dout0_raw, sram1k_dout1_raw;

  core_skid_buf #(.DATA_W(CORE_XLEN)) u_skid (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .flush_i     (flush_i),
    .in_valid_i  (skid_in_valid_i),
    .in_ready_o  (skid_in_ready_o),
    .in_data_i   (skid_in_data_i),
    .out_valid_o (skid_out_valid_o),
    .out_ready_i (skid_out_ready_i),
    .out_data_o  (skid_out_data_o)
  );

  core_sync_fifo #(.DATA_W(CORE_XLEN), .DEPTH(CORE_IBUF_ENTRIES)) u_fifo (
    .clk_i        (clk_i),
    .rst_ni       (rst_ni),
    .flush_i      (flush_i),
    .push_valid_i (fifo_push_valid_i),
    .push_ready_o (fifo_push_ready_o),
    .push_data_i  (fifo_push_data_i),
    .pop_valid_o  (fifo_pop_valid_o),
    .pop_ready_i  (fifo_pop_ready_i),
    .pop_data_o   (fifo_pop_data_o),
    .count_o      (fifo_count_o)
  );

  core_age_select #(.N(CORE_IQ_ENTRIES)) u_age (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .flush_i        (flush_i),
    .alloc0_valid_i (age_alloc0_valid_i),
    .alloc0_oh_i    (8'b0000_0001 << age_alloc0_idx_i),
    .alloc1_valid_i (age_alloc1_valid_i),
    .alloc1_oh_i    (8'b0000_0001 << age_alloc1_idx_i),
    .req_mask_i     (age_req_mask_i),
    .barrier_mask_i (8'b0),
    .grant_valid_o  (age_grant_valid_o),
    .grant_oh_o     (age_grant_oh_o),
    .grant_idx_o    (age_grant_idx_o)
  );

  /* verilator lint_off UNUSED */
  logic [31:0] sram2k_mbist_d0_unused, sram2k_mbist_d1_unused;
  logic [31:0] sram1k_mbist_d0_unused, sram1k_mbist_d1_unused;
  /* verilator lint_on UNUSED */

  core_sram_1rw1r_wrap #(.ADDR_W(9)) u_sram2k (
    .clk_i           (clk_i),
    .csb0_i          (sram2k_csb0_i),
    .web0_i          (sram2k_web0_i),
    .wmask0_i        (sram2k_wmask0_i),
    .addr0_i         (sram2k_addr0_i),
    .din0_i          (sram2k_din0_i),
    .dout0_o         (sram2k_dout0_raw),
    .csb1_i          (sram2k_csb1_i),
    .addr1_i         (sram2k_addr1_i),
    .dout1_o         (sram2k_dout1_raw),
    .mbist_en_i      (1'b0),
    .mbist_csb0_i    (1'b1),
    .mbist_web0_i    (1'b1),
    .mbist_wmask0_i  (4'b0),
    .mbist_addr0_i   (9'b0),
    .mbist_din0_i    (32'b0),
    .mbist_csb1_i    (1'b1),
    .mbist_addr1_i   (9'b0),
    .mbist_dout0_q_o (sram2k_mbist_d0_unused),
    .mbist_dout1_q_o (sram2k_mbist_d1_unused)
  );

  core_sram_1rw1r_wrap #(.ADDR_W(8)) u_sram1k (
    .clk_i           (clk_i),
    .csb0_i          (sram1k_csb0_i),
    .web0_i          (sram1k_web0_i),
    .wmask0_i        (sram1k_wmask0_i),
    .addr0_i         (sram1k_addr0_i),
    .din0_i          (sram1k_din0_i),
    .dout0_o         (sram1k_dout0_raw),
    .csb1_i          (sram1k_csb1_i),
    .addr1_i         (sram1k_addr1_i),
    .dout1_o         (sram1k_dout1_raw),
    .mbist_en_i      (1'b0),
    .mbist_csb0_i    (1'b1),
    .mbist_web0_i    (1'b1),
    .mbist_wmask0_i  (4'b0),
    .mbist_addr0_i   (8'b0),
    .mbist_din0_i    (32'b0),
    .mbist_csb1_i    (1'b1),
    .mbist_addr1_i   (8'b0),
    .mbist_dout0_q_o (sram1k_mbist_d0_unused),
    .mbist_dout1_q_o (sram1k_mbist_d1_unused)
  );

  always_ff @(posedge clk_i) begin
    sram2k_dout0_o <= sram2k_dout0_raw;
    sram2k_dout1_o <= sram2k_dout1_raw;
    sram1k_dout0_o <= sram1k_dout0_raw;
    sram1k_dout1_o <= sram1k_dout1_raw;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wb_out_o <= '0;
    end else if (flush_i) begin
      wb_out_o.valid <= 1'b0;
    end else begin
      wb_out_o <= wb_in_i;
    end
  end

endmodule
