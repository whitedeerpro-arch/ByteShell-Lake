// SPDX-License-Identifier: MIT
// CoreKernel-O2 Linux-Capable Full SoC Top (core_soc_top)
//
// Integrates core_cpu_top + Dual-Plane Bus Crossbar + Dual-Port BootROM + CLINT + PLIC
// + NS16550A UART0 (reusing ../ip/uart/rtls/{uart_tx,uart_rx}) + SysCon Finisher.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module core_soc_top #(
  parameter int          BPU_PROFILE  = 1,
  parameter int          ITLB_ENTRIES = CORE_ITLB_DEF,
  parameter int          DTLB_ENTRIES = CORE_DTLB_DEF,
  parameter bit          ENABLE_RVC   = 1'b1,
  parameter logic [31:0] RESET_PC     = 32'h0000_1000,
  parameter int          MTIME_DIV    = 1
) (
  input  logic            clk_i,
  input  logic            rst_ni,

  // External 64-bit Burst Main RAM Interface (0x8000_0000 .. 0x87FF_FFFF)
  output mem_burst_req_t  ram_req_o,
  input  logic            ram_req_ready_i,
  input  mem_burst_rsp_t  ram_rsp_i,
  output logic            ram_rsp_ready_o,

  // Physical UART0 Pins
  input  logic            uart_rx_i,
  output logic            uart_tx_o,

  // Fast Simulation Console Sideband (for high-speed Verilator Linux TTY)
  output logic            sim_tx_valid_o,
  output logic [7:0]      sim_tx_byte_o,
  input  logic            sim_rx_valid_i,
  input  logic [7:0]      sim_rx_byte_i,
  output logic            sim_rx_ready_o,

  // SysCon Status, 2-Slot RVFI Commit Trace & Perf Events
  output logic            sys_halt_o,
  output logic [15:0]     sys_exit_code_o,
  output rvfi_pkt_t [1:0] rvfi_o,
  output logic [7:0]      perf_evt_o
);

  // CPU <-> Crossbar Bus Wires
  mem_burst_req_t ic_req, dc_req;
  logic           ic_req_ready, dc_req_ready;
  mem_burst_rsp_t ic_rsp, dc_rsp;
  logic           ic_rsp_ready, dc_rsp_ready;

  mmio_req_t      cpu_mmio_req;
  logic           cpu_mmio_req_ready;
  mmio_rsp_t      cpu_mmio_rsp;

  // Crossbar <-> Peripherals
  mmio_req_t      rom_req, clint_req, plic_req, uart_req, syscon_req;
  mmio_rsp_t      rom_rsp, clint_rsp, plic_rsp, uart_rsp, syscon_rsp;

  // BootROM Plane 1 I-Cache Port
  logic           rom_ic_req_valid;
  logic [31:0]    rom_ic_req_addr;
  logic           rom_ic_rsp_valid;
  logic [31:0]    rom_ic_rsp_rdata;

  // Interrupts & CLINT Timebase
  logic [63:0]    mtime;
  logic           irq_msip, irq_mtip, irq_meip, irq_seip;
  logic           uart_irq;
  logic [15:0]    plic_irq_src;

  assign plic_irq_src = {5'd0, uart_irq, 10'd0}; // UART0 = PLIC IRQ #10 (QEMU virt aligned)

  logic [7:0][31:0] cpu_mbist_rdata_unused;
  logic             cpu_mbist_unused_ok;
  assign cpu_mbist_unused_ok = &{1'b0, cpu_mbist_rdata_unused};

  core_cpu_top #(
    .BPU_PROFILE  (BPU_PROFILE),
    .ITLB_ENTRIES (ITLB_ENTRIES),
    .DTLB_ENTRIES (DTLB_ENTRIES),
    .ENABLE_RVC   (ENABLE_RVC),
    .RESET_PC     (RESET_PC)
  ) u_cpu (
    .clk_i            (clk_i),
    .rst_ni           (rst_ni),
    .mtime_i          (mtime),
    .irq_msip_i       (irq_msip),
    .irq_mtip_i       (irq_mtip),
    .irq_meip_i       (irq_meip),
    .irq_seip_i       (irq_seip),
    .imem_req_o       (ic_req),
    .imem_req_ready_i (ic_req_ready),
    .imem_rsp_i       (ic_rsp),
    .imem_rsp_ready_o (ic_rsp_ready),
    .dmem_req_o       (dc_req),
    .dmem_req_ready_i (dc_req_ready),
    .dmem_rsp_i       (dc_rsp),
    .dmem_rsp_ready_o (dc_rsp_ready),
    .mmio_req_o       (cpu_mmio_req),
    .mmio_req_ready_i (cpu_mmio_req_ready),
    .mmio_rsp_i       (cpu_mmio_rsp),
    .rvfi_o           (rvfi_o),
    .perf_evt_o       (perf_evt_o),
    .mbist_en_i       (1'b0),
    .mbist_csb0_2k_i  (1'b1),
    .mbist_csb0_1k_i  (1'b1),
    .mbist_web0_i     (1'b1),
    .mbist_wmask0_i   (4'h0),
    .mbist_addr0_i    (9'd0),
    .mbist_din0_i     (32'd0),
    .mbist_csb1_2k_i  (1'b1),
    .mbist_csb1_1k_i  (1'b1),
    .mbist_addr1_i    (9'd0),
    .mbist_rd_p1_i    (1'b0),
    .mbist_rdata_o    (cpu_mbist_rdata_unused)
  );

  core_bus_xbar u_xbar (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .ic_req_i             (ic_req),
    .ic_req_ready_o       (ic_req_ready),
    .ic_rsp_o             (ic_rsp),
    .ic_rsp_ready_i       (ic_rsp_ready),
    .dc_req_i             (dc_req),
    .dc_req_ready_o       (dc_req_ready),
    .dc_rsp_o             (dc_rsp),
    .dc_rsp_ready_i       (dc_rsp_ready),
    .ram_req_o            (ram_req_o),
    .ram_req_ready_i      (ram_req_ready_i),
    .ram_rsp_i            (ram_rsp_i),
    .ram_rsp_ready_o      (ram_rsp_ready_o),
    .rom_ic_req_valid_o   (rom_ic_req_valid),
    .rom_ic_req_addr_o    (rom_ic_req_addr),
    .rom_ic_rsp_valid_i   (rom_ic_rsp_valid),
    .rom_ic_rsp_rdata_i   (rom_ic_rsp_rdata),
    .cpu_mmio_req_i       (cpu_mmio_req),
    .cpu_mmio_req_ready_o (cpu_mmio_req_ready),
    .cpu_mmio_rsp_o       (cpu_mmio_rsp),
    .rom_req_o            (rom_req),
    .rom_rsp_i            (rom_rsp),
    .clint_req_o          (clint_req),
    .clint_rsp_i          (clint_rsp),
    .plic_req_o           (plic_req),
    .plic_rsp_i           (plic_rsp),
    .uart_req_o           (uart_req),
    .uart_rsp_i           (uart_rsp),
    .syscon_req_o         (syscon_req),
    .syscon_rsp_i         (syscon_rsp)
  );

  core_bootrom u_bootrom (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .req_i          (rom_req),
    .rsp_o          (rom_rsp),
    .ic_req_valid_i (rom_ic_req_valid),
    .ic_req_addr_i  (rom_ic_req_addr),
    .ic_rsp_valid_o (rom_ic_rsp_valid),
    .ic_rsp_rdata_o (rom_ic_rsp_rdata)
  );

  core_clint #(
    .MTIME_DIV (MTIME_DIV)
  ) u_clint (
    .clk_i      (clk_i),
    .rst_ni     (rst_ni),
    .req_i      (clint_req),
    .rsp_o      (clint_rsp),
    .mtime_o    (mtime),
    .irq_msip_o (irq_msip),
    .irq_mtip_o (irq_mtip)
  );

  core_plic u_plic (
    .clk_i      (clk_i),
    .rst_ni     (rst_ni),
    .irq_src_i  (plic_irq_src),
    .req_i      (plic_req),
    .rsp_o      (plic_rsp),
    .irq_meip_o (irq_meip),
    .irq_seip_o (irq_seip)
  );

  core_uart16550 u_uart0 (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .req_i          (uart_req),
    .rsp_o          (uart_rsp),
    .rx_pin_i       (uart_rx_i),
    .tx_pin_o       (uart_tx_o),
    .sim_tx_valid_o (sim_tx_valid_o),
    .sim_tx_byte_o  (sim_tx_byte_o),
    .sim_rx_valid_i (sim_rx_valid_i),
    .sim_rx_byte_i  (sim_rx_byte_i),
    .sim_rx_ready_o (sim_rx_ready_o),
    .irq_o          (uart_irq)
  );

  core_syscon u_syscon (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .req_i       (syscon_req),
    .rsp_o       (syscon_rsp),
    .halt_o      (sys_halt_o),
    .exit_code_o (sys_exit_code_o)
  );

endmodule
