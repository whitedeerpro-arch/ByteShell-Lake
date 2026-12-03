// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block E (Uncore): Standard IEEE 1800.2 / UVM 1.2 Top-Level Testbench
// Instantiates uncore_uvm_wrap (core_bus_xbar + core_bootrom + core_clint + core_plic +
// core_uart16550[FAST_SIM_TX=1 & 0] + core_syscon) wired port-for-port to uncore_if.

`timescale 1ns/1ps

module tb_top;
  import uvm_pkg::*;
  import uncore_pkg::*;
  `include "uvm_macros.svh"

  // 100 MHz clock & active-low async reset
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
    `uvm_info("TB_TOP", "Uncore UVM 1.2 reset released (MTIME_DIV=1, FAST_SIM_TX=1 & 0)", UVM_LOW)
  end

  // Virtual Interface
  uncore_if vif (.clk_i(clk));
  assign vif.rst_ni = rst_n;

  // DUT: CoreKernel-O2 Complete Uncore Subsystem
  uncore_uvm_wrap #(
    .MTIME_DIV (1)
  ) u_dut (
    .clk_i                  (clk),
    .rst_ni                 (vif.rst_ni),

    .ic_req_valid_i         (vif.ic_req_valid_i),
    .ic_req_we_i            (vif.ic_req_we_i),
    .ic_req_burst_i         (vif.ic_req_burst_i),
    .ic_req_addr_i          (vif.ic_req_addr_i),
    .ic_req_wdata_i         (vif.ic_req_wdata_i),
    .ic_req_wstrb_i         (vif.ic_req_wstrb_i),
    .ic_req_wlast_i         (vif.ic_req_wlast_i),
    .ic_req_ready_o         (vif.ic_req_ready_o),

    .ic_rsp_valid_o         (vif.ic_rsp_valid_o),
    .ic_rsp_rdata_o         (vif.ic_rsp_rdata_o),
    .ic_rsp_rlast_o         (vif.ic_rsp_rlast_o),
    .ic_rsp_err_o           (vif.ic_rsp_err_o),
    .ic_rsp_ready_i         (vif.ic_rsp_ready_i),

    .dc_req_valid_i         (vif.dc_req_valid_i),
    .dc_req_we_i            (vif.dc_req_we_i),
    .dc_req_burst_i         (vif.dc_req_burst_i),
    .dc_req_addr_i          (vif.dc_req_addr_i),
    .dc_req_wdata_i         (vif.dc_req_wdata_i),
    .dc_req_wstrb_i         (vif.dc_req_wstrb_i),
    .dc_req_wlast_i         (vif.dc_req_wlast_i),
    .dc_req_ready_o         (vif.dc_req_ready_o),

    .dc_rsp_valid_o         (vif.dc_rsp_valid_o),
    .dc_rsp_rdata_o         (vif.dc_rsp_rdata_o),
    .dc_rsp_rlast_o         (vif.dc_rsp_rlast_o),
    .dc_rsp_err_o           (vif.dc_rsp_err_o),
    .dc_rsp_ready_i         (vif.dc_rsp_ready_i),

    .ram_req_valid_o        (vif.ram_req_valid_o),
    .ram_req_we_o           (vif.ram_req_we_o),
    .ram_req_burst_o        (vif.ram_req_burst_o),
    .ram_req_addr_o         (vif.ram_req_addr_o),
    .ram_req_wdata_o        (vif.ram_req_wdata_o),
    .ram_req_wstrb_o        (vif.ram_req_wstrb_o),
    .ram_req_wlast_o        (vif.ram_req_wlast_o),
    .ram_req_ready_i        (vif.ram_req_ready_i),

    .ram_rsp_valid_i        (vif.ram_rsp_valid_i),
    .ram_rsp_rdata_i        (vif.ram_rsp_rdata_i),
    .ram_rsp_rlast_i        (vif.ram_rsp_rlast_i),
    .ram_rsp_err_i          (vif.ram_rsp_err_i),
    .ram_rsp_ready_o        (vif.ram_rsp_ready_o),

    .mmio_req_valid_i       (vif.mmio_req_valid_i),
    .mmio_req_we_i          (vif.mmio_req_we_i),
    .mmio_req_addr_i        (vif.mmio_req_addr_i),
    .mmio_req_wdata_i       (vif.mmio_req_wdata_i),
    .mmio_req_wstrb_i       (vif.mmio_req_wstrb_i),
    .mmio_req_ready_o       (vif.mmio_req_ready_o),

    .mmio_rsp_valid_o       (vif.mmio_rsp_valid_o),
    .mmio_rsp_rdata_o       (vif.mmio_rsp_rdata_o),
    .mmio_rsp_err_o         (vif.mmio_rsp_err_o),

    .uart_use_phy_i         (vif.uart_use_phy_i),
    .uart_loopback_i        (vif.uart_loopback_i),
    .uart_rx_i              (vif.uart_rx_i),
    .uart_tx_o              (vif.uart_tx_o),
    .sim_tx_valid_o         (vif.sim_tx_valid_o),
    .sim_tx_byte_o          (vif.sim_tx_byte_o),
    .sim_rx_valid_i         (vif.sim_rx_valid_i),
    .sim_rx_byte_i          (vif.sim_rx_byte_i),
    .sim_rx_ready_o         (vif.sim_rx_ready_o),
    .uart_irq_o             (vif.uart_irq_o),

    .plic_ext_irq_i         (vif.plic_ext_irq_i),
    .mtime_o                (vif.mtime_o),
    .irq_msip_o             (vif.irq_msip_o),
    .irq_mtip_o             (vif.irq_mtip_o),
    .irq_meip_o             (vif.irq_meip_o),
    .irq_seip_o             (vif.irq_seip_o),
    .sys_halt_o             (vif.sys_halt_o),
    .sys_exit_code_o        (vif.sys_exit_code_o),

    .obs_rom_ic_req_valid_o (vif.obs_rom_ic_req_valid_o),
    .obs_rom_ic_rsp_valid_o (vif.obs_rom_ic_rsp_valid_o)
  );

  // Register virtual interface & run UVM test
  initial begin
    uvm_config_db #(virtual uncore_if)::set(null, "*", "vif", vif);
    run_test("uncore_smoke_test");
  end

`ifdef DUMP_FSDB
  initial begin
    $fsdbDumpfile("dump.fsdb");
    $fsdbDumpvars(0, tb_top);
  end
`endif

  // Simulation watchdog
  initial begin
    #2000000;
    `uvm_fatal("TB_TOP", "Uncore UVM simulation watchdog timeout (2,000,000 ns)")
  end

endmodule
