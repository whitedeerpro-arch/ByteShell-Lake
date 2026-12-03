// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block E (Uncore) UVM Verification Wrapper
//
// Instantiates the complete SoC Uncore subsystem with flat testbench-friendly ports:
//   - core_bus_xbar   (Plane 1 64-bit Burst I$/D$ RR Arbiter + Plane 2 32-bit MMIO Decoder)
//   - core_bootrom    (Dual-port Read-Only BootROM: Port A MMIO + Port B I$ Fetch)
//   - core_clint      (msip, 64-bit mtime / mtimecmp, irq_msip_o / irq_mtip_o)
//   - core_plic       (16 IRQ sources, M/S contexts, Claim/Complete, threshold)
//   - core_uart16550  (BOTH FAST_SIM_TX=1 and FAST_SIM_TX=0 instances, muxable at 0x1000_0000!)
//   - core_syscon     (SiFive TestFinisher halt_o / exit_code_o)
//
// Compatible with Verilator 4.028 (-Wall -Wno-UNUSED --x-initial unique) and Synopsys VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module uncore_uvm_wrap #(
  parameter int MTIME_DIV = 1
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // --------------------------------------------------------------------------
  // Plane 1 Master 0: I-Cache 64-bit Burst / Single-Word Interface
  // --------------------------------------------------------------------------
  input  logic        ic_req_valid_i,
  input  logic        ic_req_we_i,
  input  logic        ic_req_burst_i,
  input  logic [31:0] ic_req_addr_i,
  input  logic [63:0] ic_req_wdata_i,
  input  logic [7:0]  ic_req_wstrb_i,
  input  logic        ic_req_wlast_i,
  output logic        ic_req_ready_o,

  output logic        ic_rsp_valid_o,
  output logic [63:0] ic_rsp_rdata_o,
  output logic        ic_rsp_rlast_o,
  output logic        ic_rsp_err_o,
  input  logic        ic_rsp_ready_i,

  // --------------------------------------------------------------------------
  // Plane 1 Master 1: D-Cache 64-bit Burst / Single-Word Interface
  // --------------------------------------------------------------------------
  input  logic        dc_req_valid_i,
  input  logic        dc_req_we_i,
  input  logic        dc_req_burst_i,
  input  logic [31:0] dc_req_addr_i,
  input  logic [63:0] dc_req_wdata_i,
  input  logic [7:0]  dc_req_wstrb_i,
  input  logic        dc_req_wlast_i,
  output logic        dc_req_ready_o,

  output logic        dc_rsp_valid_o,
  output logic [63:0] dc_rsp_rdata_o,
  output logic        dc_rsp_rlast_o,
  output logic        dc_rsp_err_o,
  input  logic        dc_rsp_ready_i,

  // --------------------------------------------------------------------------
  // Plane 1 Slave: External 64-bit Burst RAM
  // --------------------------------------------------------------------------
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

  // --------------------------------------------------------------------------
  // Plane 2 Master: CPU MemBlock 32-bit Uncached MMIO
  // --------------------------------------------------------------------------
  input  logic        mmio_req_valid_i,
  input  logic        mmio_req_we_i,
  input  logic [31:0] mmio_req_addr_i,
  input  logic [31:0] mmio_req_wdata_i,
  input  logic [3:0]  mmio_req_wstrb_i,
  output logic        mmio_req_ready_o,

  output logic        mmio_rsp_valid_o,
  output logic [31:0] mmio_rsp_rdata_o,
  output logic        mmio_rsp_err_o,

  // --------------------------------------------------------------------------
  // UART0 Mode Selection, Physical Pins & Fast-Sim Sideband
  // --------------------------------------------------------------------------
  input  logic        uart_use_phy_i,   // 0 = FAST_SIM_TX=1 instance, 1 = FAST_SIM_TX=0 instance
  input  logic        uart_loopback_i,  // 1 = connect active UART tx_pin_o -> rx_pin_i
  input  logic        uart_rx_i,
  output logic        uart_tx_o,
  output logic        sim_tx_valid_o,
  output logic [7:0]  sim_tx_byte_o,
  input  logic        sim_rx_valid_i,
  input  logic [7:0]  sim_rx_byte_i,
  output logic        sim_rx_ready_o,
  output logic        uart_irq_o,

  // --------------------------------------------------------------------------
  // CLINT / PLIC / SysCon Sidebands & Interrupt Outputs
  // --------------------------------------------------------------------------
  input  logic [15:0] plic_ext_irq_i,
  output logic [63:0] mtime_o,
  output logic        irq_msip_o,
  output logic        irq_mtip_o,
  output logic        irq_meip_o,
  output logic        irq_seip_o,
  output logic        sys_halt_o,
  output logic [15:0] sys_exit_code_o,

  // Passive observation taps
  output logic        obs_rom_ic_req_valid_o,
  output logic        obs_rom_ic_rsp_valid_o
);

  // Packed struct bundles
  mem_burst_req_t ic_req, dc_req, ram_req;
  mem_burst_rsp_t ic_rsp, dc_rsp, ram_rsp;
  mmio_req_t      cpu_mmio_req;
  mmio_rsp_t      cpu_mmio_rsp;

  mmio_req_t      rom_req, clint_req, plic_req, uart_req, syscon_req;
  mmio_rsp_t      rom_rsp, clint_rsp, plic_rsp, uart_rsp, syscon_rsp;

  mmio_req_t      uart_fast_req, uart_phy_req;
  mmio_rsp_t      uart_fast_rsp, uart_phy_rsp;

  logic           rom_ic_req_valid;
  logic [31:0]    rom_ic_req_addr;
  logic           rom_ic_rsp_valid;
  logic [31:0]    rom_ic_rsp_rdata;

  logic           uart_fast_tx_pin, uart_phy_tx_pin;
  logic           uart_fast_sim_tx_v, uart_phy_sim_tx_v;
  logic [7:0]     uart_fast_sim_tx_b, uart_phy_sim_tx_b;
  logic           uart_fast_sim_rx_r, uart_phy_sim_rx_r;
  logic           uart_fast_irq, uart_phy_irq;

  logic           uart_fast_rx_pin, uart_phy_rx_pin;
  logic           active_uart_irq;
  logic [15:0]    plic_irq_src;

  always_comb begin
    ic_req.valid = ic_req_valid_i;
    ic_req.we    = ic_req_we_i;
    ic_req.burst = ic_req_burst_i;
    ic_req.addr  = ic_req_addr_i;
    ic_req.wdata = ic_req_wdata_i;
    ic_req.wstrb = ic_req_wstrb_i;
    ic_req.wlast = ic_req_wlast_i;

    dc_req.valid = dc_req_valid_i;
    dc_req.we    = dc_req_we_i;
    dc_req.burst = dc_req_burst_i;
    dc_req.addr  = dc_req_addr_i;
    dc_req.wdata = dc_req_wdata_i;
    dc_req.wstrb = dc_req_wstrb_i;
    dc_req.wlast = dc_req_wlast_i;

    ram_rsp.valid = ram_rsp_valid_i;
    ram_rsp.rdata = ram_rsp_rdata_i;
    ram_rsp.rlast = ram_rsp_rlast_i;
    ram_rsp.err   = ram_rsp_err_i;

    cpu_mmio_req.valid = mmio_req_valid_i;
    cpu_mmio_req.we    = mmio_req_we_i;
    cpu_mmio_req.addr  = mmio_req_addr_i;
    cpu_mmio_req.wdata = mmio_req_wdata_i;
    cpu_mmio_req.wstrb = mmio_req_wstrb_i;
  end

  // Route UART0 MMIO cleanly to either FAST_SIM_TX=1 or FAST_SIM_TX=0 instance
  always_comb begin
    uart_fast_req = '0;
    uart_phy_req  = '0;
    if (uart_use_phy_i) begin
      uart_phy_req = uart_req;
      uart_rsp     = uart_phy_rsp;
    end else begin
      uart_fast_req = uart_req;
      uart_rsp      = uart_fast_rsp;
    end
  end

  assign uart_fast_rx_pin = (!uart_use_phy_i && uart_loopback_i) ? uart_fast_tx_pin :
                            (!uart_use_phy_i ? uart_rx_i : 1'b1);
  assign uart_phy_rx_pin  = ( uart_use_phy_i && uart_loopback_i) ? uart_phy_tx_pin  :
                            ( uart_use_phy_i ? uart_rx_i : 1'b1);

  assign uart_tx_o       = uart_use_phy_i ? uart_phy_tx_pin   : uart_fast_tx_pin;
  assign sim_tx_valid_o  = uart_use_phy_i ? uart_phy_sim_tx_v : uart_fast_sim_tx_v;
  assign sim_tx_byte_o   = uart_use_phy_i ? uart_phy_sim_tx_b : uart_fast_sim_tx_b;
  assign sim_rx_ready_o  = uart_use_phy_i ? uart_phy_sim_rx_r : uart_fast_sim_rx_r;
  assign active_uart_irq = uart_use_phy_i ? uart_phy_irq      : uart_fast_irq;
  assign uart_irq_o      = active_uart_irq;

  // Combine external PLIC test IRQ vector with live UART0 IRQ #10
  assign plic_irq_src    = plic_ext_irq_i | {5'd0, active_uart_irq, 10'd0};

  core_bus_xbar u_xbar (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .ic_req_i             (ic_req),
    .ic_req_ready_o       (ic_req_ready_o),
    .ic_rsp_o             (ic_rsp),
    .ic_rsp_ready_i       (ic_rsp_ready_i),
    .dc_req_i             (dc_req),
    .dc_req_ready_o       (dc_req_ready_o),
    .dc_rsp_o             (dc_rsp),
    .dc_rsp_ready_i       (dc_rsp_ready_i),
    .ram_req_o            (ram_req),
    .ram_req_ready_i      (ram_req_ready_i),
    .ram_rsp_i            (ram_rsp),
    .ram_rsp_ready_o      (ram_rsp_ready_o),
    .rom_ic_req_valid_o   (rom_ic_req_valid),
    .rom_ic_req_addr_o    (rom_ic_req_addr),
    .rom_ic_rsp_valid_i   (rom_ic_rsp_valid),
    .rom_ic_rsp_rdata_i   (rom_ic_rsp_rdata),
    .cpu_mmio_req_i       (cpu_mmio_req),
    .cpu_mmio_req_ready_o (mmio_req_ready_o),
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
    .mtime_o    (mtime_o),
    .irq_msip_o (irq_msip_o),
    .irq_mtip_o (irq_mtip_o)
  );

  core_plic u_plic (
    .clk_i      (clk_i),
    .rst_ni     (rst_ni),
    .irq_src_i  (plic_irq_src),
    .req_i      (plic_req),
    .rsp_o      (plic_rsp),
    .irq_meip_o (irq_meip_o),
    .irq_seip_o (irq_seip_o)
  );

  // Instance 0: FAST_SIM_TX = 1 (SoC fast Verilator console mode)
  core_uart16550 #(
    .FAST_SIM_TX (1'b1)
  ) u_uart_fast (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .req_i          (uart_fast_req),
    .rsp_o          (uart_fast_rsp),
    .rx_pin_i       (uart_fast_rx_pin),
    .tx_pin_o       (uart_fast_tx_pin),
    .sim_tx_valid_o (uart_fast_sim_tx_v),
    .sim_tx_byte_o  (uart_fast_sim_tx_b),
    .sim_rx_valid_i (!uart_use_phy_i && sim_rx_valid_i),
    .sim_rx_byte_i  (sim_rx_byte_i),
    .sim_rx_ready_o (uart_fast_sim_rx_r),
    .irq_o          (uart_fast_irq)
  );

  // Instance 1: FAST_SIM_TX = 0 (Real physical serial PHY LSR.THRE/TEMT & TX-drain IRQ)
  core_uart16550 #(
    .FAST_SIM_TX (1'b0)
  ) u_uart_phy (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .req_i          (uart_phy_req),
    .rsp_o          (uart_phy_rsp),
    .rx_pin_i       (uart_phy_rx_pin),
    .tx_pin_o       (uart_phy_tx_pin),
    .sim_tx_valid_o (uart_phy_sim_tx_v),
    .sim_tx_byte_o  (uart_phy_sim_tx_b),
    .sim_rx_valid_i (uart_use_phy_i && sim_rx_valid_i),
    .sim_rx_byte_i  (sim_rx_byte_i),
    .sim_rx_ready_o (uart_phy_sim_rx_r),
    .irq_o          (uart_phy_irq)
  );

  core_syscon u_syscon (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .req_i       (syscon_req),
    .rsp_o       (syscon_rsp),
    .halt_o      (sys_halt_o),
    .exit_code_o (sys_exit_code_o)
  );

  // Unpack outputs
  assign ic_rsp_valid_o   = ic_rsp.valid;
  assign ic_rsp_rdata_o   = ic_rsp.rdata;
  assign ic_rsp_rlast_o   = ic_rsp.rlast;
  assign ic_rsp_err_o     = ic_rsp.err;

  assign dc_rsp_valid_o   = dc_rsp.valid;
  assign dc_rsp_rdata_o   = dc_rsp.rdata;
  assign dc_rsp_rlast_o   = dc_rsp.rlast;
  assign dc_rsp_err_o     = dc_rsp.err;

  assign ram_req_valid_o  = ram_req.valid;
  assign ram_req_we_o     = ram_req.we;
  assign ram_req_burst_o  = ram_req.burst;
  assign ram_req_addr_o   = ram_req.addr;
  assign ram_req_wdata_o  = ram_req.wdata;
  assign ram_req_wstrb_o  = ram_req.wstrb;
  assign ram_req_wlast_o  = ram_req.wlast;

  assign mmio_rsp_valid_o = cpu_mmio_rsp.valid;
  assign mmio_rsp_rdata_o = cpu_mmio_rsp.rdata;
  assign mmio_rsp_err_o   = cpu_mmio_rsp.err;

  assign obs_rom_ic_req_valid_o = rom_ic_req_valid;
  assign obs_rom_ic_rsp_valid_o = rom_ic_rsp_valid;

endmodule
