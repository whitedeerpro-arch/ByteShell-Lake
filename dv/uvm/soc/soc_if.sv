// SPDX-License-Identifier: MIT
// CoreKernel-O2 Full-Chip SoC: Standard IEEE 1800.2 / UVM 1.2 Virtual Interface
// Wraps soc_sim_wrap (core_soc_top) with flat RVFI, Burst RAM, UART, PLIC & IRQ taps
// plus 4-state X-propagation and RVFI protocol SVA assertions.

`timescale 1ns/1ps

interface soc_if (input logic clk_i);

  // Async active-low reset
  logic        rst_ni;

  // External 64-bit Burst Main RAM Interface
  logic        ram_req_valid_o;
  logic        ram_req_we_o;
  logic        ram_req_burst_o;
  logic [31:0] ram_req_addr_o;
  logic [63:0] ram_req_wdata_o;
  logic [7:0]  ram_req_wstrb_o;
  logic        ram_req_wlast_o;
  logic        ram_req_ready_i;

  logic        ram_rsp_valid_i;
  logic [63:0] ram_rsp_rdata_i;
  logic        ram_rsp_rlast_i;
  logic        ram_rsp_err_i;
  logic        ram_rsp_ready_o;

  // Testbench RAM backpressure control knob (driven by UVM driver)
  logic        ram_bp_stall;

  // Fast simulation UART console sideband
  logic        sim_tx_valid_o;
  logic [7:0]  sim_tx_byte_o;
  logic        sim_rx_valid_i;
  logic [7:0]  sim_rx_byte_i;
  logic        sim_rx_ready_o;

  // SysCon, CLINT & Perf Events
  logic        sys_halt_o;
  logic [15:0] sys_exit_code_o;
  logic [7:0]  perf_evt_o;
  logic [63:0] clint_mtime_o;

  // BPU / RAS Telemetry Taps
  logic        obs_br_valid_o;
  logic        obs_br_mispred_o;
  logic [2:0]  obs_br_cfi_type_o;
  logic        obs_tr_valid_o;
  logic        obs_tr_cfi_valid_o;
  logic [2:0]  obs_tr_cfi_type_o;
  logic        obs_tr_mispred_o;
  logic        obs_tr_taken_o;
  logic        obs_ras_tr_call_o;
  logic        obs_ras_tr_ret_o;

  // Uncore PLIC, IRQ & MMU Observation Taps (wired in tb_top from u_dut.u_soc)
  logic        obs_plic_req_valid;
  logic        obs_plic_req_we;
  logic [31:0] obs_plic_req_addr;
  logic [31:0] obs_plic_req_wdata;
  logic [3:0]  obs_plic_req_wstrb;
  logic        obs_plic_rsp_valid;
  logic [31:0] obs_plic_rsp_rdata;
  logic        obs_irq_msip;
  logic        obs_irq_mtip;
  logic        obs_irq_meip;
  logic        obs_irq_seip;
  logic        obs_satp_mode;

  // Flat RVFI Commit Slot 0
  logic        rvfi0_valid_o;
  logic [63:0] rvfi0_order_o;
  logic [31:0] rvfi0_insn_o;
  logic        rvfi0_trap_o;
  logic        rvfi0_intr_o;
  logic [1:0]  rvfi0_mode_o;
  logic [4:0]  rvfi0_rd_addr_o;
  logic [31:0] rvfi0_rd_wdata_o;
  logic [31:0] rvfi0_pc_rdata_o;
  logic [31:0] rvfi0_pc_wdata_o;
  logic [31:0] rvfi0_mem_addr_o;
  logic [3:0]  rvfi0_mem_rmask_o;
  logic [3:0]  rvfi0_mem_wmask_o;
  logic [31:0] rvfi0_mem_rdata_o;
  logic [31:0] rvfi0_mem_wdata_o;

  // Flat RVFI Commit Slot 1
  logic        rvfi1_valid_o;
  logic [63:0] rvfi1_order_o;
  logic [31:0] rvfi1_insn_o;
  logic        rvfi1_trap_o;
  logic        rvfi1_intr_o;
  logic [1:0]  rvfi1_mode_o;
  logic [4:0]  rvfi1_rd_addr_o;
  logic [31:0] rvfi1_rd_wdata_o;
  logic [31:0] rvfi1_pc_rdata_o;
  logic [31:0] rvfi1_pc_wdata_o;
  logic [31:0] rvfi1_mem_addr_o;
  logic [3:0]  rvfi1_mem_rmask_o;
  logic [3:0]  rvfi1_mem_wmask_o;
  logic [31:0] rvfi1_mem_rdata_o;
  logic [31:0] rvfi1_mem_wdata_o;

  // Synchronous Driver Clocking Block (UART RX injection + RAM backpressure knob)
  clocking drv_cb @(posedge clk_i);
    default input #1step output #1ns;
    output sim_rx_valid_i;
    output sim_rx_byte_i;
    output ram_bp_stall;

    input  rst_ni;
    input  sim_rx_ready_o;
    input  sys_halt_o;
    input  sys_exit_code_o;
  endclocking

  // Synchronous Passive Monitor Clocking Block
  clocking mon_cb @(posedge clk_i);
    default input #1step output #1ns;
    input  rst_ni;
    input  ram_req_valid_o, ram_req_we_o, ram_req_burst_o, ram_req_addr_o;
    input  ram_req_wdata_o, ram_req_wstrb_o, ram_req_wlast_o, ram_req_ready_i;
    input  ram_rsp_valid_i, ram_rsp_rdata_i, ram_rsp_rlast_i, ram_rsp_err_i, ram_rsp_ready_o;
    input  sim_tx_valid_o, sim_tx_byte_o, sim_rx_valid_i, sim_rx_byte_i, sim_rx_ready_o;
    input  sys_halt_o, sys_exit_code_o, perf_evt_o, clint_mtime_o;
    input  obs_br_valid_o, obs_br_mispred_o, obs_br_cfi_type_o;
    input  obs_tr_valid_o, obs_tr_cfi_valid_o, obs_tr_cfi_type_o, obs_tr_mispred_o, obs_tr_taken_o;
    input  obs_ras_tr_call_o, obs_ras_tr_ret_o;
    input  obs_plic_req_valid, obs_plic_req_we, obs_plic_req_addr, obs_plic_req_wdata, obs_plic_req_wstrb;
    input  obs_plic_rsp_valid, obs_plic_rsp_rdata;
    input  obs_irq_msip, obs_irq_mtip, obs_irq_meip, obs_irq_seip, obs_satp_mode;

    input  rvfi0_valid_o, rvfi0_order_o, rvfi0_insn_o, rvfi0_trap_o, rvfi0_intr_o, rvfi0_mode_o;
    input  rvfi0_rd_addr_o, rvfi0_rd_wdata_o, rvfi0_pc_rdata_o, rvfi0_pc_wdata_o;
    input  rvfi0_mem_addr_o, rvfi0_mem_rmask_o, rvfi0_mem_wmask_o, rvfi0_mem_rdata_o, rvfi0_mem_wdata_o;

    input  rvfi1_valid_o, rvfi1_order_o, rvfi1_insn_o, rvfi1_trap_o, rvfi1_intr_o, rvfi1_mode_o;
    input  rvfi1_rd_addr_o, rvfi1_rd_wdata_o, rvfi1_pc_rdata_o, rvfi1_pc_wdata_o;
    input  rvfi1_mem_addr_o, rvfi1_mem_rmask_o, rvfi1_mem_wmask_o, rvfi1_mem_rdata_o, rvfi1_mem_wdata_o;
  endclocking

  // ==========================================================================
  // Protocol & 4-State X-Propagation SVA Assertions
  // ==========================================================================
  property p_ctrl_known;
    @(posedge clk_i) disable iff (!rst_ni)
      (!$isunknown(ram_req_valid_o) && !$isunknown(sys_halt_o) &&
       !$isunknown(rvfi0_valid_o)   && !$isunknown(rvfi1_valid_o));
  endproperty
  a_ctrl_known: assert property (p_ctrl_known)
    else $error("[soc_if] Unknown X/Z on top-level control/valid outputs!");

  property p_ram_req_payload_known;
    @(posedge clk_i) disable iff (!rst_ni)
      ram_req_valid_o |-> (!$isunknown(ram_req_we_o) &&
                           !$isunknown(ram_req_burst_o) &&
                           !$isunknown(ram_req_addr_o) &&
                           !$isunknown(ram_req_wlast_o));
  endproperty
  a_ram_req_payload_known: assert property (p_ram_req_payload_known)
    else $error("[soc_if] Unknown X/Z on valid RAM request payload!");

  property p_rvfi0_payload_known;
    @(posedge clk_i) disable iff (!rst_ni)
      rvfi0_valid_o |-> (!$isunknown(rvfi0_pc_rdata_o) &&
                         !$isunknown(rvfi0_pc_wdata_o) &&
                         !$isunknown(rvfi0_mode_o)     &&
                         !$isunknown(rvfi0_trap_o)     &&
                         !$isunknown(rvfi0_intr_o)     &&
                         !$isunknown(rvfi0_rd_addr_o)  &&
                         ((rvfi0_rd_addr_o == 5'd0) || !$isunknown(rvfi0_rd_wdata_o)));
  endproperty
  a_rvfi0_payload_known: assert property (p_rvfi0_payload_known)
    else $error("[soc_if] Unknown X/Z on RVFI Slot 0 commit packet!");

  property p_rvfi1_payload_known;
    @(posedge clk_i) disable iff (!rst_ni)
      rvfi1_valid_o |-> (!$isunknown(rvfi1_pc_rdata_o) &&
                         !$isunknown(rvfi1_pc_wdata_o) &&
                         !$isunknown(rvfi1_mode_o)     &&
                         !$isunknown(rvfi1_trap_o)     &&
                         !$isunknown(rvfi1_intr_o)     &&
                         !$isunknown(rvfi1_rd_addr_o)  &&
                         ((rvfi1_rd_addr_o == 5'd0) || !$isunknown(rvfi1_rd_wdata_o)));
  endproperty
  a_rvfi1_payload_known: assert property (p_rvfi1_payload_known)
    else $error("[soc_if] Unknown X/Z on RVFI Slot 1 commit packet!");

  property p_rvfi_slot1_implies_slot0;
    @(posedge clk_i) disable iff (!rst_ni)
      rvfi1_valid_o |-> (rvfi0_valid_o && !rvfi0_trap_o && !rvfi1_trap_o &&
                         (rvfi1_order_o == (rvfi0_order_o + 64'd1)));
  endproperty
  a_rvfi_slot1_implies_slot0: assert property (p_rvfi_slot1_implies_slot0)
    else $error("[soc_if] RVFI Slot 1 commit invariant violated!");

endinterface
