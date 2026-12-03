// SPDX-License-Identifier: MIT
// Clean SKY130A ASIC Synthesis / OpenROAD P&R Wrapper for CoreKernel-O2 CPU Core
// Integrates core_cpu_top + IEEE 1149.1 JTAG TAP (core_jtag_tap) + Parallel 10-SRAM MBIST
// Controller (core_mbist_ctrl). Leaves simulation-only RVFI & perf_evt ports unconnected
// so Yosys DCE strips observation-only hardware cleanly, yielding true silicon area & timing.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module core_cpu_asic_top #(
  parameter int          BPU_PROFILE  = 1,
  parameter int          ITLB_ENTRIES = CORE_ITLB_DEF,
  parameter int          DTLB_ENTRIES = CORE_DTLB_DEF,
  parameter bit          ENABLE_RVC   = 1'b1,
  parameter logic [31:0] RESET_PC     = 32'h0000_1000
) (
  input  logic           clk_i,
  input  logic           rst_ni,
  input  logic [63:0]    mtime_i,
  input  logic           irq_msip_i,
  input  logic           irq_mtip_i,
  input  logic           irq_meip_i,
  input  logic           irq_seip_i,

  // IEEE 1149.1 5-Pin JTAG DFT Interface
  input  logic           jtag_tck_i,
  input  logic           jtag_tms_i,
  input  logic           jtag_tdi_i,
  output logic           jtag_tdo_o,
  input  logic           jtag_trst_ni,

  output mem_burst_req_t imem_req_o,
  input  logic           imem_req_ready_i,
  input  mem_burst_rsp_t imem_rsp_i,
  output logic           imem_rsp_ready_o,

  output mem_burst_req_t dmem_req_o,
  input  logic           dmem_req_ready_i,
  input  mem_burst_rsp_t dmem_rsp_i,
  output logic           dmem_rsp_ready_o,

  output mmio_req_t      mmio_req_o,
  input  logic           mmio_req_ready_i,
  input  mmio_rsp_t      mmio_rsp_i
);

  rvfi_pkt_t [1:0] rvfi_unused;
  logic [7:0]      perf_unused;

  // JTAG TAP <-> MBIST Controller Handshake (clk_i domain)
  logic            mbist_start_pulse;
  logic            mbist_hold_en;
  logic            mbist_clear_pulse;
  logic            mbist_busy;
  logic            mbist_done;
  logic            mbist_pass;
  logic [9:0]      mbist_fail_mask;
  logic [8:0]      mbist_fail_addr;
  logic [3:0]      mbist_fail_phase;

  // Registered Broadcast MBIST Bus <-> Core 10 OpenRAM Collars
  logic            mbist_en;
  logic            mbist_csb0_2k;
  logic            mbist_csb0_1k;
  logic            mbist_web0;
  logic [3:0]      mbist_wmask0;
  logic [8:0]      mbist_addr0;
  logic [31:0]     mbist_din0;
  logic            mbist_csb1_2k;
  logic            mbist_csb1_1k;
  logic [8:0]      mbist_addr1;
  logic            mbist_rd_p1;
  logic [9:0][31:0] mbist_rdata;

  core_jtag_tap #(
    .IDCODE_VAL (32'h0120_B511)
  ) u_jtag_tap (
    .jtag_tck_i          (jtag_tck_i),
    .jtag_tms_i          (jtag_tms_i),
    .jtag_tdi_i          (jtag_tdi_i),
    .jtag_tdo_o          (jtag_tdo_o),
    .jtag_trst_ni        (jtag_trst_ni),
    .clk_i               (clk_i),
    .rst_ni              (rst_ni),
    .mbist_start_pulse_o (mbist_start_pulse),
    .mbist_hold_en_o     (mbist_hold_en),
    .mbist_clear_pulse_o (mbist_clear_pulse),
    .mbist_busy_i        (mbist_busy),
    .mbist_done_i        (mbist_done),
    .mbist_pass_i        (mbist_pass),
    .mbist_fail_mask_i   (mbist_fail_mask),
    .mbist_fail_addr_i   (mbist_fail_addr),
    .mbist_fail_phase_i  (mbist_fail_phase)
  );

  core_mbist_ctrl #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_mbist_ctrl (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .start_pulse_i      (mbist_start_pulse),
    .hold_en_i          (mbist_hold_en),
    .clear_pulse_i      (mbist_clear_pulse),
    .mbist_busy_o       (mbist_busy),
    .mbist_done_o       (mbist_done),
    .mbist_pass_o       (mbist_pass),
    .mbist_fail_mask_o  (mbist_fail_mask),
    .mbist_fail_addr_o  (mbist_fail_addr),
    .mbist_fail_phase_o (mbist_fail_phase),
    .mbist_en_o         (mbist_en),
    .mbist_csb0_2k_o    (mbist_csb0_2k),
    .mbist_csb0_1k_o    (mbist_csb0_1k),
    .mbist_web0_o       (mbist_web0),
    .mbist_wmask0_o     (mbist_wmask0),
    .mbist_addr0_o      (mbist_addr0),
    .mbist_din0_o       (mbist_din0),
    .mbist_csb1_2k_o    (mbist_csb1_2k),
    .mbist_csb1_1k_o    (mbist_csb1_1k),
    .mbist_addr1_o      (mbist_addr1),
    .mbist_rd_p1_o      (mbist_rd_p1),
    .mbist_rdata_i      (mbist_rdata)
  );

  // Hold CPU core cleanly in reset throughout MBIST (mbist_en is a clk_i-domain flop in u_mbist_ctrl):
  // prevents rogue bus requests during MBIST & wipes cache valid/dirty tags before functional release
  // while leaving OpenRAM wrappers (no rst_ni) and u_mbist_ctrl/u_jtag_tap status intact!
  logic cpu_rst_ni;
  assign cpu_rst_ni = rst_ni & ~mbist_en;

  core_cpu_top #(
    .BPU_PROFILE  (BPU_PROFILE),
    .ITLB_ENTRIES (ITLB_ENTRIES),
    .DTLB_ENTRIES (DTLB_ENTRIES),
    .ENABLE_RVC   (ENABLE_RVC),
    .RESET_PC     (RESET_PC)
  ) u_cpu (
    .clk_i            (clk_i),
    .rst_ni           (cpu_rst_ni),
    .mtime_i          (mtime_i),
    .irq_msip_i       (irq_msip_i),
    .irq_mtip_i       (irq_mtip_i),
    .irq_meip_i       (irq_meip_i),
    .irq_seip_i       (irq_seip_i),
    .imem_req_o       (imem_req_o),
    .imem_req_ready_i (imem_req_ready_i),
    .imem_rsp_i       (imem_rsp_i),
    .imem_rsp_ready_o (imem_rsp_ready_o),
    .dmem_req_o       (dmem_req_o),
    .dmem_req_ready_i (dmem_req_ready_i),
    .dmem_rsp_i       (dmem_rsp_i),
    .dmem_rsp_ready_o (dmem_rsp_ready_o),
    .mmio_req_o       (mmio_req_o),
    .mmio_req_ready_i (mmio_req_ready_i),
    .mmio_rsp_i       (mmio_rsp_i),
    .rvfi_o           (rvfi_unused),
    .perf_evt_o       (perf_unused),
    .mbist_en_i       (mbist_en),
    .mbist_csb0_2k_i  (mbist_csb0_2k),
    .mbist_csb0_1k_i  (mbist_csb0_1k),
    .mbist_web0_i     (mbist_web0),
    .mbist_wmask0_i   (mbist_wmask0),
    .mbist_addr0_i    (mbist_addr0),
    .mbist_din0_i     (mbist_din0),
    .mbist_csb1_2k_i  (mbist_csb1_2k),
    .mbist_csb1_1k_i  (mbist_csb1_1k),
    .mbist_addr1_i    (mbist_addr1),
    .mbist_rd_p1_i    (mbist_rd_p1),
    .mbist_rdata_o    (mbist_rdata)
  );

endmodule
