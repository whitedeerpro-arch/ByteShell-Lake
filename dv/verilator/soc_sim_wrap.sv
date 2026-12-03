// SPDX-License-Identifier: MIT
// Flat-Port Simulation Wrapper for CoreKernel-O2 Full SoC (core_soc_top)
// Unpacks mem_burst_req/rsp & 2-slot RVFI structs cleanly for Verilator C++17 TB.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module soc_sim_wrap #(
  parameter int          BPU_PROFILE  = 1,
  parameter int          ITLB_ENTRIES = CORE_ITLB_DEF,
  parameter int          DTLB_ENTRIES = CORE_DTLB_DEF,
  parameter bit          ENABLE_RVC   = 1'b1,
  parameter logic [31:0] RESET_PC     = 32'h0000_1000,
  parameter int          MTIME_DIV    = 1
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // Flat External 64-bit Burst Main RAM Interface
  output logic        ram_req_valid_o,
  output logic        ram_req_we_o,
  output logic        ram_req_burst_o,
  output logic [31:0] ram_req_addr_o,
  output logic [63:0] ram_req_wdata_o,
  output logic [7:0]  ram_req_wstrb_o,
  output logic        ram_req_wlast_o,
  input  logic        ram_req_ready_i,

  input  logic        ram_rsp_valid_i,
  input  logic [63:0] ram_rsp_rdata_i,
  input  logic        ram_rsp_rlast_i,
  input  logic        ram_rsp_err_i,
  output logic        ram_rsp_ready_o,

  // Fast Simulation Console Sideband
  output logic        sim_tx_valid_o,
  output logic [7:0]  sim_tx_byte_o,
  input  logic        sim_rx_valid_i,
  input  logic [7:0]  sim_rx_byte_i,
  output logic        sim_rx_ready_o,

  // SysCon & Perf Events
  output logic        sys_halt_o,
  output logic [15:0] sys_exit_code_o,
  output logic [7:0]  perf_evt_o,
  output logic [63:0] clint_mtime_o,

  // Simulation-only per-CFI BPU/RAS telemetry (zero ASIC pin overhead!)
  output logic        obs_br_valid_o,
  output logic        obs_br_mispred_o,
  output logic [2:0]  obs_br_cfi_type_o,
  output logic        obs_tr_valid_o,
  output logic        obs_tr_cfi_valid_o,
  output logic [2:0]  obs_tr_cfi_type_o,
  output logic        obs_tr_mispred_o,
  output logic        obs_tr_taken_o,
  output logic        obs_ras_tr_call_o,
  output logic        obs_ras_tr_ret_o,

  // Flat RVFI Commit Slot 0
  output logic        rvfi0_valid_o,
  output logic [63:0] rvfi0_order_o,
  output logic [31:0] rvfi0_insn_o,
  output logic        rvfi0_trap_o,
  output logic        rvfi0_intr_o,
  output logic [1:0]  rvfi0_mode_o,
  output logic [4:0]  rvfi0_rd_addr_o,
  output logic [31:0] rvfi0_rd_wdata_o,
  output logic [31:0] rvfi0_pc_rdata_o,
  output logic [31:0] rvfi0_pc_wdata_o,
  output logic [31:0] rvfi0_mem_addr_o,
  output logic [3:0]  rvfi0_mem_rmask_o,
  output logic [3:0]  rvfi0_mem_wmask_o,
  output logic [31:0] rvfi0_mem_rdata_o,
  output logic [31:0] rvfi0_mem_wdata_o,

  // Flat RVFI Commit Slot 1
  output logic        rvfi1_valid_o,
  output logic [63:0] rvfi1_order_o,
  output logic [31:0] rvfi1_insn_o,
  output logic        rvfi1_trap_o,
  output logic        rvfi1_intr_o,
  output logic [1:0]  rvfi1_mode_o,
  output logic [4:0]  rvfi1_rd_addr_o,
  output logic [31:0] rvfi1_rd_wdata_o,
  output logic [31:0] rvfi1_pc_rdata_o,
  output logic [31:0] rvfi1_pc_wdata_o,
  output logic [31:0] rvfi1_mem_addr_o,
  output logic [3:0]  rvfi1_mem_rmask_o,
  output logic [3:0]  rvfi1_mem_wmask_o,
  output logic [31:0] rvfi1_mem_rdata_o,
  output logic [31:0] rvfi1_mem_wdata_o
);

  mem_burst_req_t  ram_req;
  mem_burst_rsp_t  ram_rsp;
  rvfi_pkt_t [1:0] rvfi;
  logic            uart_tx_unused;

  assign ram_req_valid_o = ram_req.valid;
  assign ram_req_we_o    = ram_req.we;
  assign ram_req_burst_o = ram_req.burst;
  assign ram_req_addr_o  = ram_req.addr;
  assign ram_req_wdata_o = ram_req.wdata;
  assign ram_req_wstrb_o = ram_req.wstrb;
  assign ram_req_wlast_o = ram_req.wlast;

  assign ram_rsp.valid   = ram_rsp_valid_i;
  assign ram_rsp.rdata   = ram_rsp_rdata_i;
  assign ram_rsp.rlast   = ram_rsp_rlast_i;
  assign ram_rsp.err     = ram_rsp_err_i;

  core_soc_top #(
    .BPU_PROFILE  (BPU_PROFILE),
    .ITLB_ENTRIES (ITLB_ENTRIES),
    .DTLB_ENTRIES (DTLB_ENTRIES),
    .ENABLE_RVC   (ENABLE_RVC),
    .RESET_PC     (RESET_PC),
    .MTIME_DIV    (MTIME_DIV)
  ) u_soc (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .ram_req_o       (ram_req),
    .ram_req_ready_i (ram_req_ready_i),
    .ram_rsp_i       (ram_rsp),
    .ram_rsp_ready_o (ram_rsp_ready_o),
    .uart_rx_i       (1'b1),
    .uart_tx_o       (uart_tx_unused),
    .sim_tx_valid_o  (sim_tx_valid_o),
    .sim_tx_byte_o   (sim_tx_byte_o),
    .sim_rx_valid_i  (sim_rx_valid_i),
    .sim_rx_byte_i   (sim_rx_byte_i),
    .sim_rx_ready_o  (sim_rx_ready_o),
    .sys_halt_o      (sys_halt_o),
    .sys_exit_code_o (sys_exit_code_o),
    .rvfi_o          (rvfi),
    .perf_evt_o      (perf_evt_o)
  );

  assign clint_mtime_o      = u_soc.mtime;
  assign obs_br_valid_o     = u_soc.u_cpu.br_redir.valid;
  assign obs_br_mispred_o   = u_soc.u_cpu.br_redir.mispred;
  assign obs_br_cfi_type_o  = u_soc.u_cpu.br_redir.cfi_type;
  assign obs_tr_valid_o     = u_soc.u_cpu.bpu_train.valid;
  assign obs_tr_cfi_valid_o = u_soc.u_cpu.bpu_train.cfi_valid;
  assign obs_tr_cfi_type_o  = u_soc.u_cpu.bpu_train.cfi_type;
  assign obs_tr_mispred_o   = u_soc.u_cpu.bpu_train.mispredicted;
  assign obs_tr_taken_o     = u_soc.u_cpu.bpu_train.actual_taken;
  assign obs_ras_tr_call_o  = u_soc.u_cpu.u_bpu.u_ras.tr_call;
  assign obs_ras_tr_ret_o   = u_soc.u_cpu.u_bpu.u_ras.tr_ret;

  assign rvfi0_valid_o     = rvfi[0].valid;
  assign rvfi0_order_o     = rvfi[0].order;
  assign rvfi0_insn_o      = rvfi[0].insn;
  assign rvfi0_trap_o      = rvfi[0].trap;
  assign rvfi0_intr_o      = rvfi[0].intr;
  assign rvfi0_mode_o      = rvfi[0].mode;
  assign rvfi0_rd_addr_o   = rvfi[0].rd_addr;
  assign rvfi0_rd_wdata_o  = rvfi[0].rd_wdata;
  assign rvfi0_pc_rdata_o  = rvfi[0].pc_rdata;
  assign rvfi0_pc_wdata_o  = rvfi[0].pc_wdata;
  assign rvfi0_mem_addr_o  = rvfi[0].mem_addr;
  assign rvfi0_mem_rmask_o = rvfi[0].mem_rmask;
  assign rvfi0_mem_wmask_o = rvfi[0].mem_wmask;
  assign rvfi0_mem_rdata_o = rvfi[0].mem_rdata;
  assign rvfi0_mem_wdata_o = rvfi[0].mem_wdata;

  assign rvfi1_valid_o     = rvfi[1].valid;
  assign rvfi1_order_o     = rvfi[1].order;
  assign rvfi1_insn_o      = rvfi[1].insn;
  assign rvfi1_trap_o      = rvfi[1].trap;
  assign rvfi1_intr_o      = rvfi[1].intr;
  assign rvfi1_mode_o      = rvfi[1].mode;
  assign rvfi1_rd_addr_o   = rvfi[1].rd_addr;
  assign rvfi1_rd_wdata_o  = rvfi[1].rd_wdata;
  assign rvfi1_pc_rdata_o  = rvfi[1].pc_rdata;
  assign rvfi1_pc_wdata_o  = rvfi[1].pc_wdata;
  assign rvfi1_mem_addr_o  = rvfi[1].mem_addr;
  assign rvfi1_mem_rmask_o = rvfi[1].mem_rmask;
  assign rvfi1_mem_wmask_o = rvfi[1].mem_wmask;
  assign rvfi1_mem_rdata_o = rvfi[1].mem_rdata;
  assign rvfi1_mem_wdata_o = rvfi[1].mem_wdata;

endmodule
