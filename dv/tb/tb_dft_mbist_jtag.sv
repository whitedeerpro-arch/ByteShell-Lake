// SPDX-License-Identifier: MIT
// Verification Wrapper for CoreKernel-O2 Lightweight DFT Subsystem:
//   IEEE 1149.1 JTAG TAP + Parallel 10-SRAM Timing-Safe MBIST on core_cpu_asic_top.
//
// Drives core_cpu_asic_top strictly through its 5 JTAG pins + clk_i/rst_ni, while
// exposing simulation-only SRAM fault injection controls (via core_sram_1rw1r_wrap
// set_sim_fault hooks) and cycle-count observability signals.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module tb_dft_mbist_jtag (
  input  logic        clk_i,
  input  logic        rst_ni,

  // IEEE 1149.1 5-Pin JTAG Interface (async to clk_i)
  input  logic        jtag_tck_i,
  input  logic        jtag_tms_i,
  input  logic        jtag_tdi_i,
  output logic        jtag_tdo_o,
  input  logic        jtag_trst_ni,

  // Simulation-only SRAM fault injection controls:
  //   Macro 0 (I$ Way 0, 2KB), Macro 3 (D$ Way 1, 2KB), Macro 6 (TAGE Table 2, 1KB), Macro 8 (FTB HI, 2KB)
  input  logic [1:0]  inj_ic0_mode_i,
  input  logic [8:0]  inj_ic0_addr_i,
  input  logic [31:0] inj_ic0_mask_i,

  input  logic [1:0]  inj_dc1_mode_i,
  input  logic [8:0]  inj_dc1_addr_i,
  input  logic [31:0] inj_dc1_mask_i,

  input  logic [1:0]  inj_tage2_mode_i,
  input  logic [7:0]  inj_tage2_addr_i,
  input  logic [31:0] inj_tage2_mask_i,

  input  logic [1:0]  inj_ftb0_mode_i,
  input  logic [8:0]  inj_ftb0_addr_i,
  input  logic [31:0] inj_ftb0_mask_i,

  // Read-only cycle/timing observability (all functional checks go through JTAG TDO!)
  output logic        dbg_mbist_en_o,
  output logic        dbg_mbist_busy_o,
  output logic        dbg_mbist_done_o
);

  mem_burst_req_t imem_req_unused;
  logic           imem_rsp_ready_unused;
  mem_burst_req_t dmem_req_unused;
  logic           dmem_rsp_ready_unused;
  mmio_req_t      mmio_req_unused;

  core_cpu_asic_top #(
    .BPU_PROFILE  (1),
    .ITLB_ENTRIES (CORE_ITLB_DEF),
    .DTLB_ENTRIES (CORE_DTLB_DEF),
    .ENABLE_RVC   (1'b1),
    .RESET_PC     (32'h0000_1000)
  ) u_dut (
    .clk_i            (clk_i),
    .rst_ni           (rst_ni),
    .mtime_i          (64'd0),
    .irq_msip_i       (1'b0),
    .irq_mtip_i       (1'b0),
    .irq_meip_i       (1'b0),
    .irq_seip_i       (1'b0),
    .jtag_tck_i       (jtag_tck_i),
    .jtag_tms_i       (jtag_tms_i),
    .jtag_tdi_i       (jtag_tdi_i),
    .jtag_tdo_o       (jtag_tdo_o),
    .jtag_trst_ni     (jtag_trst_ni),
    .imem_req_o       (imem_req_unused),
    .imem_req_ready_i (1'b0),
    .imem_rsp_i       ('0),
    .imem_rsp_ready_o (imem_rsp_ready_unused),
    .dmem_req_o       (dmem_req_unused),
    .dmem_req_ready_i (1'b0),
    .dmem_rsp_i       ('0),
    .dmem_rsp_ready_o (dmem_rsp_ready_unused),
    .mmio_req_o       (mmio_req_unused),
    .mmio_req_ready_i (1'b0),
    .mmio_rsp_i       ('0)
  );

  // Drive simulation-only fault hooks into representative 2KB (I$/D$/FTB) & 1KB (TAGE) macros
  always @(posedge clk_i) begin
    u_dut.u_cpu.u_icache.u_way0_sram.set_sim_fault(
      inj_ic0_mode_i, inj_ic0_addr_i, inj_ic0_mask_i
    );
    u_dut.u_cpu.u_memblock.u_dcache.u_data_way1.set_sim_fault(
      inj_dc1_mode_i, inj_dc1_addr_i, inj_dc1_mask_i
    );
    u_dut.u_cpu.u_bpu.u_tage_scl.gen_full_tage_scl.gen_tage_sram[2].u_tage_sram.set_sim_fault(
      inj_tage2_mode_i, inj_tage2_addr_i, inj_tage2_mask_i
    );
    u_dut.u_cpu.u_bpu.u_ubtb.gen_ftb.u_ftb_hi_sram.set_sim_fault(
      inj_ftb0_mode_i, inj_ftb0_addr_i, inj_ftb0_mask_i
    );
  end

  assign dbg_mbist_en_o   = u_dut.mbist_en;
  assign dbg_mbist_busy_o = u_dut.mbist_busy;
  assign dbg_mbist_done_o = u_dut.mbist_done;

  logic unused_ok;
  assign unused_ok = &{1'b0, imem_req_unused, imem_rsp_ready_unused,
                       dmem_req_unused, dmem_rsp_ready_unused, mmio_req_unused};

endmodule
