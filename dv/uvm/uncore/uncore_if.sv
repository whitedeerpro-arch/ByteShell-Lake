// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block E (Uncore): Standard IEEE 1800.2 / UVM 1.2 Virtual Interface
// Matches dv/unit/uncore/uncore_uvm_wrap.sv port-for-port with SVA protocol assertions.

`timescale 1ns/1ps

interface uncore_if (input logic clk_i);

  // Reset
  logic        rst_ni;

  // Plane 1 Master 0: I-Cache
  logic        ic_req_valid_i;
  logic        ic_req_we_i;
  logic        ic_req_burst_i;
  logic [31:0] ic_req_addr_i;
  logic [63:0] ic_req_wdata_i;
  logic [7:0]  ic_req_wstrb_i;
  logic        ic_req_wlast_i;
  logic        ic_req_ready_o;

  logic        ic_rsp_valid_o;
  logic [63:0] ic_rsp_rdata_o;
  logic        ic_rsp_rlast_o;
  logic        ic_rsp_err_o;
  logic        ic_rsp_ready_i;

  // Plane 1 Master 1: D-Cache
  logic        dc_req_valid_i;
  logic        dc_req_we_i;
  logic        dc_req_burst_i;
  logic [31:0] dc_req_addr_i;
  logic [63:0] dc_req_wdata_i;
  logic [7:0]  dc_req_wstrb_i;
  logic        dc_req_wlast_i;
  logic        dc_req_ready_o;

  logic        dc_rsp_valid_o;
  logic [63:0] dc_rsp_rdata_o;
  logic        dc_rsp_rlast_o;
  logic        dc_rsp_err_o;
  logic        dc_rsp_ready_i;

  // Plane 1 Slave: External 64-bit Burst RAM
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

  // Plane 2 Master: 32-bit Uncached MMIO
  logic        mmio_req_valid_i;
  logic        mmio_req_we_i;
  logic [31:0] mmio_req_addr_i;
  logic [31:0] mmio_req_wdata_i;
  logic [3:0]  mmio_req_wstrb_i;
  logic        mmio_req_ready_o;

  logic        mmio_rsp_valid_o;
  logic [31:0] mmio_rsp_rdata_o;
  logic        mmio_rsp_err_o;

  // UART0 Mode Selection, Physical Serial Pins & Fast-Sim Sideband
  logic        uart_use_phy_i;
  logic        uart_loopback_i;
  logic        uart_rx_i;
  logic        uart_tx_o;
  logic        sim_tx_valid_o;
  logic [7:0]  sim_tx_byte_o;
  logic        sim_rx_valid_i;
  logic [7:0]  sim_rx_byte_i;
  logic        sim_rx_ready_o;
  logic        uart_irq_o;

  // CLINT / PLIC / SysCon Sidebands & Interrupts
  logic [15:0] plic_ext_irq_i;
  logic [63:0] mtime_o;
  logic        irq_msip_o;
  logic        irq_mtip_o;
  logic        irq_meip_o;
  logic        irq_seip_o;
  logic        sys_halt_o;
  logic [15:0] sys_exit_code_o;

  // Observation taps
  logic        obs_rom_ic_req_valid_o;
  logic        obs_rom_ic_rsp_valid_o;

  // Synchronous driver clocking block
  clocking drv_cb @(posedge clk_i);
    default input #1step output #1ns;
    output ic_req_valid_i, ic_req_we_i, ic_req_burst_i, ic_req_addr_i;
    output ic_req_wdata_i, ic_req_wstrb_i, ic_req_wlast_i, ic_rsp_ready_i;
    output dc_req_valid_i, dc_req_we_i, dc_req_burst_i, dc_req_addr_i;
    output dc_req_wdata_i, dc_req_wstrb_i, dc_req_wlast_i, dc_rsp_ready_i;
    output ram_req_ready_i, ram_rsp_valid_i, ram_rsp_rdata_i, ram_rsp_rlast_i, ram_rsp_err_i;
    output mmio_req_valid_i, mmio_req_we_i, mmio_req_addr_i, mmio_req_wdata_i, mmio_req_wstrb_i;
    output uart_use_phy_i, uart_loopback_i, uart_rx_i, sim_rx_valid_i, sim_rx_byte_i;
    output plic_ext_irq_i;

    input  ic_req_ready_o, ic_rsp_valid_o, ic_rsp_rdata_o, ic_rsp_rlast_o, ic_rsp_err_o;
    input  dc_req_ready_o, dc_rsp_valid_o, dc_rsp_rdata_o, dc_rsp_rlast_o, dc_rsp_err_o;
    input  ram_req_valid_o, ram_req_we_o, ram_req_burst_o, ram_req_addr_o;
    input  ram_req_wdata_o, ram_req_wstrb_o, ram_req_wlast_o, ram_rsp_ready_o;
    input  mmio_req_ready_o, mmio_rsp_valid_o, mmio_rsp_rdata_o, mmio_rsp_err_o;
    input  uart_tx_o, sim_tx_valid_o, sim_tx_byte_o, sim_rx_ready_o, uart_irq_o;
    input  mtime_o, irq_msip_o, irq_mtip_o, irq_meip_o, irq_seip_o;
    input  sys_halt_o, sys_exit_code_o;
    input  obs_rom_ic_req_valid_o, obs_rom_ic_rsp_valid_o;
  endclocking

  // Synchronous passive monitor clocking block
  clocking mon_cb @(posedge clk_i);
    default input #1step output #1ns;
    input  rst_ni;
    input  ic_req_valid_i, ic_req_we_i, ic_req_burst_i, ic_req_addr_i, ic_req_ready_o;
    input  ic_rsp_valid_o, ic_rsp_rdata_o, ic_rsp_rlast_o, ic_rsp_err_o, ic_rsp_ready_i;
    input  dc_req_valid_i, dc_req_we_i, dc_req_burst_i, dc_req_addr_i, dc_req_ready_o;
    input  dc_rsp_valid_o, dc_rsp_rdata_o, dc_rsp_rlast_o, dc_rsp_err_o, dc_rsp_ready_i;
    input  ram_req_valid_o, ram_req_we_o, ram_req_burst_o, ram_req_addr_o;
    input  ram_req_wdata_o, ram_req_wstrb_o, ram_req_wlast_o, ram_req_ready_i;
    input  ram_rsp_valid_i, ram_rsp_rlast_i, ram_rsp_err_i, ram_rsp_ready_o;
    input  mmio_req_valid_i, mmio_req_we_i, mmio_req_addr_i, mmio_req_wdata_i, mmio_req_wstrb_i;
    input  mmio_req_ready_o, mmio_rsp_valid_o, mmio_rsp_rdata_o, mmio_rsp_err_o;
    input  uart_use_phy_i, uart_loopback_i, uart_tx_o, sim_tx_valid_o, sim_tx_byte_o;
    input  sim_rx_valid_i, sim_rx_ready_o, uart_irq_o;
    input  plic_ext_irq_i, mtime_o, irq_msip_o, irq_mtip_o, irq_meip_o, irq_seip_o;
    input  sys_halt_o, sys_exit_code_o;
    input  obs_rom_ic_req_valid_o, obs_rom_ic_rsp_valid_o;
  endclocking

  // --------------------------------------------------------------------------
  // Protocol & BUG-08 Valid-Ready Stability SVA Assertions
  // --------------------------------------------------------------------------
  property p_bug08_ram_req_stable;
    @(posedge clk_i) disable iff (!rst_ni)
      (ram_req_valid_o && !ram_req_ready_i) |=>
      (ram_req_valid_o &&
       $stable(ram_req_we_o) &&
       $stable(ram_req_burst_o) &&
       $stable(ram_req_addr_o) &&
       $stable(ram_req_wdata_o) &&
       $stable(ram_req_wstrb_o) &&
       $stable(ram_req_wlast_o));
  endproperty
  a_bug08_ram_req_stable: assert property (p_bug08_ram_req_stable)
    else $error("[uncore_if] BUG-08 violation: ram_req_o mutated/retracted while ram_req_ready_i==0!");

  property p_ctrl_outputs_known;
    @(posedge clk_i) disable iff (!rst_ni)
      (!$isunknown(ic_req_ready_o) &&
       !$isunknown(dc_req_ready_o) &&
       !$isunknown(ram_req_valid_o) &&
       !$isunknown(mmio_req_ready_o) &&
       !$isunknown(mmio_rsp_valid_o) &&
       !$isunknown(sys_halt_o));
  endproperty
  a_ctrl_outputs_known: assert property (p_ctrl_outputs_known)
    else $error("[uncore_if] Unknown X/Z on uncore control outputs!");

  property p_mmio_rsp_payload_known;
    @(posedge clk_i) disable iff (!rst_ni)
      mmio_rsp_valid_o |-> (!$isunknown(mmio_rsp_err_o) && !$isunknown(mmio_rsp_rdata_o));
  endproperty
  a_mmio_rsp_payload_known: assert property (p_mmio_rsp_payload_known)
    else $error("[uncore_if] Unknown X/Z on valid MMIO response payload!");

endinterface
