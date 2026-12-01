// SPDX-License-Identifier: MIT
// Clean SKY130A ASIC Synthesis / OpenROAD P&R Wrapper for CoreKernel-O2 CPU Core
// Leaves simulation-only RVFI & perf_evt ports unconnected so Yosys DCE strips
// observation-only hardware cleanly, yielding true silicon area & timing.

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

  core_cpu_top #(
    .BPU_PROFILE  (BPU_PROFILE),
    .ITLB_ENTRIES (ITLB_ENTRIES),
    .DTLB_ENTRIES (DTLB_ENTRIES),
    .ENABLE_RVC   (ENABLE_RVC),
    .RESET_PC     (RESET_PC)
  ) u_cpu (
    .clk_i            (clk_i),
    .rst_ni           (rst_ni),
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
    .perf_evt_o       (perf_unused)
  );

endmodule
