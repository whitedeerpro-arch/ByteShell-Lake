// SPDX-License-Identifier: MIT
// Lightweight Dual-Plane SoC Interconnect:
//   Plane 1 (High-Speed 64-bit Burst RAM Arbiter): Round-Robin between I-Cache & D-Cache -> Main RAM
//           + Direct Uncached I-Cache BootROM Fetch Route (0x0000_1000..0x0000_FFFF -> core_bootrom Port B)
//   Plane 2 (32-bit MMIO Decoder): Independent zero-blocking route to BootROM / CLINT / PLIC / UART0 / SysCon
// Slow MMIO accesses NEVER head-of-line block RAM cache refills or writebacks!

`timescale 1ns/1ps
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module core_bus_xbar (
  input  logic           clk_i,
  input  logic           rst_ni,

  // Plane 1 Masters: I-Cache (M0) and D-Cache (M1)
  input  mem_burst_req_t ic_req_i,
  output logic           ic_req_ready_o,
  output mem_burst_rsp_t ic_rsp_o,
  input  logic           ic_rsp_ready_i,

  input  mem_burst_req_t dc_req_i,
  output logic           dc_req_ready_o,
  output mem_burst_rsp_t dc_rsp_o,
  input  logic           dc_rsp_ready_i,

  // Plane 1 External RAM Slave (64-bit Burst)
  output mem_burst_req_t ram_req_o,
  input  logic           ram_req_ready_i,
  input  mem_burst_rsp_t ram_rsp_i,
  output logic           ram_rsp_ready_o,

  // Plane 1 Dedicated BootROM Instruction Fetch Port (32-bit)
  output logic           rom_ic_req_valid_o,
  output logic [31:0]    rom_ic_req_addr_o,
  input  logic           rom_ic_rsp_valid_i,
  input  logic [31:0]    rom_ic_rsp_rdata_i,

  // Plane 2 Master: CPU MemBlock Uncached MMIO
  input  mmio_req_t      cpu_mmio_req_i,
  output logic           cpu_mmio_req_ready_o,
  output mmio_rsp_t      cpu_mmio_rsp_o,

  // Plane 2 Slaves: BootROM, CLINT, PLIC, UART0, SysCon
  output mmio_req_t      rom_req_o,
  input  mmio_rsp_t      rom_rsp_i,
  output mmio_req_t      clint_req_o,
  input  mmio_rsp_t      clint_rsp_i,
  output mmio_req_t      plic_req_o,
  input  mmio_rsp_t      plic_rsp_i,
  output mmio_req_t      uart_req_o,
  input  mmio_rsp_t      uart_rsp_i,
  output mmio_req_t      syscon_req_o,
  input  mmio_rsp_t      syscon_rsp_i
);

  // ==========================================================================
  // Plane 1: 2-Master Transaction-Locked Round-Robin Burst Arbiter (I$ vs D$)
  // ==========================================================================
  typedef enum logic [2:0] {
    ARB_IDLE   = 3'd0,
    ARB_IC_RAM = 3'd1,
    ARB_DC_R   = 3'd2,
    ARB_DC_W   = 3'd3,
    ARB_IC_ROM = 3'd4,
    ARB_IC_ERR = 3'd5
  } arb_state_e;

  arb_state_e arb_q;
  logic       rr_prio_dc_q; // 1 = prefer D$ next, 0 = prefer I$ next
  logic [1:0] ram_lock_q;   // 2'd0 = unlocked, 2'd1 = locked DC, 2'd2 = locked IC (valid-ready stability!)

  wire ic_is_rom = (ic_req_i.addr >= SOC_BOOTROM_BASE) && (ic_req_i.addr <= SOC_BOOTROM_END);
  wire ic_is_ram = (ic_req_i.addr >= SOC_RAM_BASE)     && (ic_req_i.addr <= SOC_RAM_END);

  always_comb begin
    ic_req_ready_o     = 1'b0;
    dc_req_ready_o     = 1'b0;
    ram_req_o          = '0;
    ic_rsp_o           = '0;
    dc_rsp_o           = '0;
    ram_rsp_ready_o    = 1'b0;
    rom_ic_req_valid_o = 1'b0;
    rom_ic_req_addr_o  = ic_req_i.addr;

    case (arb_q)
      ARB_IDLE: begin
        logic pick_dc, pick_ic;
        if (ram_lock_q == 2'd1) begin
          pick_dc = dc_req_i.valid;
          pick_ic = 1'b0;
        end else if (ram_lock_q == 2'd2) begin
          pick_dc = 1'b0;
          pick_ic = ic_req_i.valid;
        end else if (ic_req_i.valid && dc_req_i.valid) begin
          pick_dc = rr_prio_dc_q;
          pick_ic = !rr_prio_dc_q;
        end else begin
          pick_dc = dc_req_i.valid;
          pick_ic = ic_req_i.valid;
        end

        if (pick_dc) begin
          ram_req_o      = dc_req_i;
          dc_req_ready_o = ram_req_ready_i;
        end else if (pick_ic) begin
          if (ic_is_ram) begin
            ram_req_o      = ic_req_i;
            ic_req_ready_o = ram_req_ready_i;
          end else if (ic_is_rom) begin
            rom_ic_req_valid_o = 1'b1;
            ic_req_ready_o     = 1'b1;
          end else begin
            ic_req_ready_o     = 1'b1;
          end
        end
      end

      ARB_IC_RAM: begin
        ic_rsp_o        = ram_rsp_i;
        ram_rsp_ready_o = ic_rsp_ready_i;
      end

      ARB_IC_ROM: begin
        // core_bootrom responds deterministically in 1 cycle & holds rdata steady until next req
        ic_rsp_o.valid = 1'b1;
        ic_rsp_o.rdata = {rom_ic_rsp_rdata_i, rom_ic_rsp_rdata_i};
        ic_rsp_o.rlast = 1'b1;
        ic_rsp_o.err   = 1'b0;
      end

      ARB_IC_ERR: begin
        ic_rsp_o.valid = 1'b1;
        ic_rsp_o.rdata = 64'd0;
        ic_rsp_o.rlast = 1'b1;
        ic_rsp_o.err   = 1'b1;
      end

      ARB_DC_R: begin
        dc_rsp_o        = ram_rsp_i;
        ram_rsp_ready_o = dc_rsp_ready_i;
      end

      ARB_DC_W: begin
        // Subsequent write beats of a 4-beat dirty writeback burst
        ram_req_o      = dc_req_i;
        dc_req_ready_o = ram_req_ready_i;
      end

      default: begin end
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      arb_q        <= ARB_IDLE;
      rr_prio_dc_q <= 1'b1;
      ram_lock_q   <= 2'd0;
    end else begin
      case (arb_q)
        ARB_IDLE: begin
          if (dc_req_i.valid && dc_req_ready_o) begin
            rr_prio_dc_q <= 1'b0;
            ram_lock_q   <= 2'd0;
            if (dc_req_i.we) begin
              if (dc_req_i.burst && !dc_req_i.wlast) arb_q <= ARB_DC_W;
              else                                   arb_q <= ARB_IDLE;
            end else begin
              arb_q <= ARB_DC_R;
            end
          end else if (ic_req_i.valid && ic_req_ready_o) begin
            rr_prio_dc_q <= 1'b1;
            ram_lock_q   <= 2'd0;
            if (ic_is_ram)      arb_q <= ARB_IC_RAM;
            else if (ic_is_rom) arb_q <= ARB_IC_ROM;
            else                arb_q <= ARB_IC_ERR;
          end else if (ram_req_o.valid && !ram_req_ready_i) begin
            // Lock winning master onto ram_req_o until handshake completes
            if (ram_lock_q == 2'd0) begin
              if (ic_req_i.valid && dc_req_i.valid)
                ram_lock_q <= rr_prio_dc_q ? 2'd1 : 2'd2;
              else
                ram_lock_q <= dc_req_i.valid ? 2'd1 : 2'd2;
            end
          end else begin
            ram_lock_q <= 2'd0;
          end
        end

        ARB_IC_RAM: begin
          if (ram_rsp_i.valid && ic_rsp_ready_i && ram_rsp_i.rlast) begin
            arb_q <= ARB_IDLE;
          end
        end

        ARB_IC_ROM: begin
          if (ic_rsp_ready_i) begin
            arb_q <= ARB_IDLE;
          end
        end

        ARB_IC_ERR: begin
          if (ic_rsp_ready_i) begin
            arb_q <= ARB_IDLE;
          end
        end

        ARB_DC_R: begin
          if (ram_rsp_i.valid && dc_rsp_ready_i && ram_rsp_i.rlast) begin
            arb_q <= ARB_IDLE;
          end
        end

        ARB_DC_W: begin
          if (dc_req_i.valid && ram_req_ready_i && dc_req_i.wlast) begin
            arb_q <= ARB_IDLE;
          end
        end

        default: arb_q <= ARB_IDLE;
      endcase
    end
  end

  // ==========================================================================
  // Plane 2: Single-Outstanding MMIO Decoder
  // ==========================================================================
  typedef enum logic [2:0] {
    SLV_NONE   = 3'd0,
    SLV_ROM    = 3'd1,
    SLV_CLINT  = 3'd2,
    SLV_PLIC   = 3'd3,
    SLV_UART   = 3'd4,
    SLV_SYSCON = 3'd5,
    SLV_ERR    = 3'd6
  } mmio_slv_e;

  mmio_slv_e mmio_sel_comb;
  mmio_slv_e mmio_owner_q;
  logic      mmio_busy_q;

  always_comb begin
    if      (cpu_mmio_req_i.addr >= SOC_BOOTROM_BASE && cpu_mmio_req_i.addr <= SOC_BOOTROM_END) mmio_sel_comb = SLV_ROM;
    else if (cpu_mmio_req_i.addr >= SOC_CLINT_BASE   && cpu_mmio_req_i.addr <= SOC_CLINT_END)   mmio_sel_comb = SLV_CLINT;
    else if (cpu_mmio_req_i.addr >= SOC_PLIC_BASE    && cpu_mmio_req_i.addr <= SOC_PLIC_END)    mmio_sel_comb = SLV_PLIC;
    else if (cpu_mmio_req_i.addr >= SOC_UART0_BASE   && cpu_mmio_req_i.addr <= SOC_UART0_END)   mmio_sel_comb = SLV_UART;
    else if (cpu_mmio_req_i.addr >= SOC_SYSCON_BASE  && cpu_mmio_req_i.addr <= SOC_SYSCON_END)  mmio_sel_comb = SLV_SYSCON;
    else                                                                                         mmio_sel_comb = SLV_ERR;
  end

  assign cpu_mmio_req_ready_o = !mmio_busy_q;

  always_comb begin
    rom_req_o    = '0;
    clint_req_o  = '0;
    plic_req_o   = '0;
    uart_req_o   = '0;
    syscon_req_o = '0;

    if (cpu_mmio_req_i.valid && !mmio_busy_q) begin
      case (mmio_sel_comb)
        SLV_ROM:    rom_req_o    = cpu_mmio_req_i;
        SLV_CLINT:  clint_req_o  = cpu_mmio_req_i;
        SLV_PLIC:   plic_req_o   = cpu_mmio_req_i;
        SLV_UART:   uart_req_o   = cpu_mmio_req_i;
        SLV_SYSCON: syscon_req_o = cpu_mmio_req_i;
        default:    begin end
      endcase
    end
  end

  always_comb begin
    cpu_mmio_rsp_o = '0;
    if (mmio_busy_q) begin
      case (mmio_owner_q)
        SLV_ROM:    cpu_mmio_rsp_o = rom_rsp_i;
        SLV_CLINT:  cpu_mmio_rsp_o = clint_rsp_i;
        SLV_PLIC:   cpu_mmio_rsp_o = plic_rsp_i;
        SLV_UART:   cpu_mmio_rsp_o = uart_rsp_i;
        SLV_SYSCON: cpu_mmio_rsp_o = syscon_rsp_i;
        SLV_ERR:    begin cpu_mmio_rsp_o.valid = 1'b1; cpu_mmio_rsp_o.err = 1'b1; end
        default:    begin end
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      mmio_busy_q  <= 1'b0;
      mmio_owner_q <= SLV_NONE;
    end else begin
      if (!mmio_busy_q && cpu_mmio_req_i.valid) begin
        mmio_busy_q  <= 1'b1;
        mmio_owner_q <= mmio_sel_comb;
      end else if (mmio_busy_q && cpu_mmio_rsp_o.valid) begin
        mmio_busy_q  <= 1'b0;
      end
    end
  end

endmodule
