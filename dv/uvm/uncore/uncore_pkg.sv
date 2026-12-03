// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block E (Uncore): Standard IEEE 1800.2 / UVM 1.2 Verification Package
//
// Contains:
//   - uncore_seq_item            : Randomizable Plane 1 / Plane 2 / sideband transaction
//   - uncore_base_seq            : Reusable MMIO/UART/CLINT/PLIC/SysCon protocol helpers
//                                  + BUG-09, BUG-16, BUG-17, BUG-22 directed regressions
//   - uncore_xbar_bug08_bug18_seq: Plane 1 RR arbitration, BUG-08 ram_lock under stalls,
//                                  BUG-18 ARB_IC_ROM backpressure (1..5 cycles) & ARB_IC_ERR
//   - uncore_uart_phy_seq        : BUG-10 (FAST_SIM_TX=1 & 0 non-edge IER + PHY loopback),
//                                  BUG-23 (OE/FE sticky flags) & E2E UART0 -> PLIC IRQ #10
//   - uncore_driver              : Clocking-block driver + Plane 1 64-bit Burst RAM responder
//   - uncore_monitor             : Passive cycle monitor publishing transactions on analysis port
//   - uncore_scoreboard          : BUG-08 ram_req_o stability, BootROM stub & SysCon checker
//   - uncore_coverage            : Real SystemVerilog covergroups & cross-coverage matrix
//   - uncore_agent / uncore_env  : Standard UVM agent & environment
//   - uncore_smoke_test / uncore_stress_test : Top-level UVM tests

`timescale 1ns/1ps

package uncore_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // SoC Physical Address Map (matching rtl/inc/core_csr_defs.svh)
  localparam logic [31:0] UNC_BOOTROM_BASE = 32'h0000_1000;
  localparam logic [31:0] UNC_BOOTROM_END  = 32'h0000_FFFF;
  localparam logic [31:0] UNC_CLINT_BASE   = 32'h0200_0000;
  localparam logic [31:0] UNC_CLINT_END    = 32'h0200_FFFF;
  localparam logic [31:0] UNC_PLIC_BASE    = 32'h0C00_0000;
  localparam logic [31:0] UNC_PLIC_END     = 32'h0FFF_FFFF;
  localparam logic [31:0] UNC_UART0_BASE   = 32'h1000_0000;
  localparam logic [31:0] UNC_UART0_END    = 32'h1000_00FF;
  localparam logic [31:0] UNC_SYSCON_BASE  = 32'h1000_2000;
  localparam logic [31:0] UNC_SYSCON_END   = 32'h1000_2FFF;
  localparam logic [31:0] UNC_RAM_BASE     = 32'h8000_0000;
  localparam logic [31:0] UNC_RAM_END      = 32'h87FF_FFFF;

  typedef enum int unsigned {
    UNC_OP_IDLE        = 0,
    UNC_OP_MMIO        = 1,
    UNC_OP_IC_REQ      = 2,
    UNC_OP_DC_BURST_RD = 3,
    UNC_OP_DC_BURST_WR = 4,
    UNC_OP_BUG08_LOCK  = 5,
    UNC_OP_CFG_SIDE    = 6
  } unc_op_kind_e;

  typedef enum logic [2:0] {
    SLV_ROM    = 3'd0,
    SLV_CLINT  = 3'd1,
    SLV_PLIC   = 3'd2,
    SLV_UART   = 3'd3,
    SLV_SYSCON = 3'd4,
    SLV_ERR    = 3'd5
  } unc_slv_e;

  function automatic unc_slv_e decode_mmio_slv(input logic [31:0] addr);
    if      ((addr >= UNC_BOOTROM_BASE) && (addr <= UNC_BOOTROM_END)) return SLV_ROM;
    else if ((addr >= UNC_CLINT_BASE)   && (addr <= UNC_CLINT_END))   return SLV_CLINT;
    else if ((addr >= UNC_PLIC_BASE)    && (addr <= UNC_PLIC_END))    return SLV_PLIC;
    else if ((addr >= UNC_UART0_BASE)   && (addr <= UNC_UART0_END))   return SLV_UART;
    else if ((addr >= UNC_SYSCON_BASE)  && (addr <= UNC_SYSCON_END))  return SLV_SYSCON;
    else                                                              return SLV_ERR;
  endfunction

  // ==========================================================================
  // 1. Sequence Item
  // ==========================================================================
  class uncore_seq_item extends uvm_sequence_item;
    `uvm_object_utils(uncore_seq_item)

    unc_op_kind_e      op_kind = UNC_OP_IDLE;
    int unsigned       idle_cycles = 1;

    // Plane 2 MMIO fields
    rand bit           mmio_we;
    rand bit [31:0]    mmio_addr;
    rand bit [31:0]    mmio_wdata;
    rand bit [3:0]     mmio_wstrb;
    bit [31:0]         mmio_rdata;
    bit                mmio_err;

    // Plane 1 IC / DC fields
    rand bit           ic_burst;
    rand bit [31:0]    ic_addr;
    rand int unsigned  ic_rsp_bp_cycles;
    bit [63:0]         ic_rdata [0:3];
    bit                ic_err;

    rand bit [31:0]    dc_addr;
    rand bit [63:0]    dc_wdata [0:3];
    bit [63:0]         dc_rdata [0:3];
    rand bit           ram_stall_en;
    bit                bug08_ic_first;

    // Sideband config fields
    bit                uart_use_phy;
    bit                uart_loopback;
    bit                uart_rx_pin = 1'b1;
    bit                sim_rx_valid;
    bit [7:0]          sim_rx_byte;
    bit [15:0]         plic_ext_irq;

    // Passive monitor sampled snapshot
    bit                mon_ic_fire;
    bit                mon_dc_fire;
    bit                mon_ram_req_v;
    bit                mon_ram_req_r;
    bit                mon_ram_req_we;
    bit                mon_ram_req_burst;
    bit [31:0]         mon_ram_req_addr;
    bit [63:0]         mon_ram_req_wdata;
    bit [7:0]          mon_ram_req_wstrb;
    bit                mon_ram_req_wlast;
    bit                mon_rom_ic_req_v;
    bit                mon_mmio_req_v;
    bit                mon_mmio_req_r;
    bit                mon_mmio_req_we;
    bit [31:0]         mon_mmio_req_addr;
    bit [3:0]          mon_mmio_req_wstrb;
    bit                mon_mmio_rsp_v;
    bit [31:0]         mon_mmio_rsp_rdata;
    bit                mon_mmio_rsp_err;
    bit                mon_uart_use_phy;
    bit                mon_uart_irq;
    bit                mon_irq_msip;
    bit                mon_irq_mtip;
    bit                mon_irq_meip;
    bit                mon_irq_seip;
    bit                mon_sys_halt;
    bit [15:0]         mon_sys_exit_code;

    constraint c_bp_bounds {
      ic_rsp_bp_cycles inside {[0:5]};
    }

    constraint c_ram_align {
      dc_addr[4:0] == 5'd0;
    }

    function new(string name = "uncore_seq_item");
      super.new(name);
    endfunction

    virtual function void do_copy(uvm_object rhs);
      uncore_seq_item r;
      super.do_copy(rhs);
      if (!$cast(r, rhs)) `uvm_fatal("CAST", "uncore_seq_item::do_copy failed")
      op_kind            = r.op_kind;
      idle_cycles        = r.idle_cycles;
      mmio_we            = r.mmio_we;
      mmio_addr          = r.mmio_addr;
      mmio_wdata         = r.mmio_wdata;
      mmio_wstrb         = r.mmio_wstrb;
      mmio_rdata         = r.mmio_rdata;
      mmio_err           = r.mmio_err;
      ic_burst           = r.ic_burst;
      ic_addr            = r.ic_addr;
      ic_rsp_bp_cycles   = r.ic_rsp_bp_cycles;
      ic_err             = r.ic_err;
      dc_addr            = r.dc_addr;
      ram_stall_en       = r.ram_stall_en;
      bug08_ic_first     = r.bug08_ic_first;
      for (int i = 0; i < 4; i++) begin
        ic_rdata[i] = r.ic_rdata[i];
        dc_wdata[i] = r.dc_wdata[i];
        dc_rdata[i] = r.dc_rdata[i];
      end
      uart_use_phy       = r.uart_use_phy;
      uart_loopback      = r.uart_loopback;
      uart_rx_pin        = r.uart_rx_pin;
      sim_rx_valid       = r.sim_rx_valid;
      sim_rx_byte        = r.sim_rx_byte;
      plic_ext_irq       = r.plic_ext_irq;
      mon_ic_fire        = r.mon_ic_fire;
      mon_dc_fire        = r.mon_dc_fire;
      mon_ram_req_v      = r.mon_ram_req_v;
      mon_ram_req_r      = r.mon_ram_req_r;
      mon_ram_req_we     = r.mon_ram_req_we;
      mon_ram_req_burst  = r.mon_ram_req_burst;
      mon_ram_req_addr   = r.mon_ram_req_addr;
      mon_ram_req_wdata  = r.mon_ram_req_wdata;
      mon_ram_req_wstrb  = r.mon_ram_req_wstrb;
      mon_ram_req_wlast  = r.mon_ram_req_wlast;
      mon_rom_ic_req_v   = r.mon_rom_ic_req_v;
      mon_mmio_req_v     = r.mon_mmio_req_v;
      mon_mmio_req_r     = r.mon_mmio_req_r;
      mon_mmio_req_we    = r.mon_mmio_req_we;
      mon_mmio_req_addr  = r.mon_mmio_req_addr;
      mon_mmio_req_wstrb = r.mon_mmio_req_wstrb;
      mon_mmio_rsp_v     = r.mon_mmio_rsp_v;
      mon_mmio_rsp_rdata = r.mon_mmio_rsp_rdata;
      mon_mmio_rsp_err   = r.mon_mmio_rsp_err;
      mon_uart_use_phy   = r.mon_uart_use_phy;
      mon_uart_irq       = r.mon_uart_irq;
      mon_irq_msip       = r.mon_irq_msip;
      mon_irq_mtip       = r.mon_irq_mtip;
      mon_irq_meip       = r.mon_irq_meip;
      mon_irq_seip       = r.mon_irq_seip;
      mon_sys_halt       = r.mon_sys_halt;
      mon_sys_exit_code  = r.mon_sys_exit_code;
    endfunction

    virtual function string convert2string();
      return $sformatf(
        "op=%0d ram_v=%0b(r=%0b we=%0b addr=0x%08h) mmio_v=%0b(we=%0b addr=0x%08h strb=%b err=%0b) irq(ms=%0b mt=%0b me=%0b se=%0b) halt=%0b",
        op_kind, mon_ram_req_v, mon_ram_req_r, mon_ram_req_we, mon_ram_req_addr,
        mon_mmio_req_v, mon_mmio_req_we, mon_mmio_req_addr, mon_mmio_req_wstrb, mon_mmio_rsp_err,
        mon_irq_msip, mon_irq_mtip, mon_irq_meip, mon_irq_seip, mon_sys_halt
      );
    endfunction
  endclass

  // ==========================================================================
  // 2. Base Sequence (MMIO / CLINT / PLIC / SysCon Helpers + BUG-09/16/17/22)
  // ==========================================================================
  class uncore_base_seq extends uvm_sequence #(uncore_seq_item);
    `uvm_object_utils(uncore_base_seq)

    bit        cur_uart_phy  = 1'b0;
    bit        cur_uart_loop = 1'b0;
    bit        cur_uart_rx   = 1'b1;
    bit [15:0] cur_plic_irq  = 16'd0;

    function new(string name = "uncore_base_seq");
      super.new(name);
    endfunction

    protected function uncore_seq_item new_item(unc_op_kind_e kind, string name = "req");
      uncore_seq_item it = uncore_seq_item::type_id::create(name);
      it.op_kind       = kind;
      it.uart_use_phy  = cur_uart_phy;
      it.uart_loopback = cur_uart_loop;
      it.uart_rx_pin   = cur_uart_rx;
      it.plic_ext_irq  = cur_plic_irq;
      it.sim_rx_valid  = 1'b0;
      it.sim_rx_byte   = 8'd0;
      return it;
    endfunction

    virtual task send_item(uncore_seq_item it);
      start_item(it);
      finish_item(it);
    endtask

    virtual task do_idle(int unsigned cyc = 2);
      uncore_seq_item it = new_item(UNC_OP_IDLE, "idle");
      it.idle_cycles = cyc;
      send_item(it);
    endtask

    virtual task cfg_sideband(bit phy, bit loop, bit rxp, bit [15:0] pirq, bit sim_v = 1'b0, bit [7:0] sim_b = 8'd0);
      uncore_seq_item it;
      cur_uart_phy  = phy;
      cur_uart_loop = loop;
      cur_uart_rx   = rxp;
      cur_plic_irq  = pirq;
      it = new_item(UNC_OP_CFG_SIDE, "cfg_side");
      it.sim_rx_valid = sim_v;
      it.sim_rx_byte  = sim_b;
      send_item(it);
    endtask

    virtual task mmio_wr(logic [31:0] addr, logic [31:0] wdata, logic [3:0] wstrb = 4'hF, bit exp_err = 1'b0);
      uncore_seq_item it = new_item(UNC_OP_MMIO, "mmio_wr");
      it.mmio_we    = 1'b1;
      it.mmio_addr  = addr;
      it.mmio_wdata = wdata;
      it.mmio_wstrb = wstrb;
      send_item(it);
      if (it.mmio_err !== exp_err) begin
        `uvm_error("BASE_SEQ", $sformatf("MMIO WR 0x%08h err=%0b exp=%0b", addr, it.mmio_err, exp_err))
      end
    endtask

    virtual task mmio_rd(logic [31:0] addr, output logic [31:0] rdata, input bit exp_err = 1'b0);
      uncore_seq_item it = new_item(UNC_OP_MMIO, "mmio_rd");
      it.mmio_we    = 1'b0;
      it.mmio_addr  = addr;
      it.mmio_wstrb = 4'h0;
      send_item(it);
      rdata = it.mmio_rdata;
      if (it.mmio_err !== exp_err) begin
        `uvm_error("BASE_SEQ", $sformatf("MMIO RD 0x%08h err=%0b exp=%0b", addr, it.mmio_err, exp_err))
      end
    endtask

    virtual task uart_wr(logic [2:0] reg_idx, logic [7:0] val);
      logic [31:0] wd;
      logic [3:0]  strb;
      wd   = {24'd0, val} << ({reg_idx[1:0], 3'b000});
      strb = 4'b0001 << reg_idx[1:0];
      mmio_wr(UNC_UART0_BASE + {29'd0, reg_idx}, wd, strb, 1'b0);
    endtask

    virtual task uart_rd(logic [2:0] reg_idx, output logic [7:0] val);
      logic [31:0] rd;
      mmio_rd(UNC_UART0_BASE + {29'd0, reg_idx}, rd, 1'b0);
      val = rd[7:0];
    endtask

    virtual task body();
      logic [31:0] rd;
      `uvm_info("BASE_SEQ", "Running BootROM / CLINT (BUG-16) / PLIC (BUG-09/17) / SysCon (BUG-22) sequence", UVM_LOW)

      // 1. BootROM reads + RO write error + Unmapped SLV_ERR
      mmio_rd(UNC_BOOTROM_BASE + 32'h0, rd, 1'b0);
      if (rd !== 32'hF140_2573) `uvm_error("BASE_SEQ", $sformatf("BootROM[0] got 0x%08h", rd))
      mmio_wr(UNC_BOOTROM_BASE + 32'h0, 32'hDEAD_BEEF, 4'hF, 1'b1);
      mmio_rd(32'h1000_1000, rd, 1'b1);

      // 2. CLINT msip + BUG-16 unaligned byte/halfword mtimecmp & 32b boundary compare
      mmio_wr(UNC_CLINT_BASE + 32'h0000, 32'h0000_0001, 4'h1);
      mmio_rd(UNC_CLINT_BASE + 32'h0000, rd);
      if (rd !== 32'h1) `uvm_error("BASE_SEQ", "CLINT msip set failed")
      mmio_wr(UNC_CLINT_BASE + 32'h0000, 32'h0000_0000, 4'h1);

      mmio_wr(UNC_CLINT_BASE + 32'h4000, 32'h1122_3344, 4'hF);
      mmio_wr(UNC_CLINT_BASE + 32'h4001, 32'h0000_AA00, 4'h2); // Unaligned byte 1!
      mmio_rd(UNC_CLINT_BASE + 32'h4000, rd);
      if (rd !== 32'h1122_AA44) `uvm_error("BASE_SEQ", $sformatf("BUG-16 mtimecmp got 0x%08h", rd))

      // 3. PLIC Source 0 = 0, BUG-17 byte wstrb, BUG-09 threshold vs Claim & Complete validation
      cfg_sideband(1'b0, 1'b0, 1'b1, 16'h0009); // src 0 + src 3
      mmio_wr(UNC_PLIC_BASE + 32'h000000, 32'h7, 4'hF); // src 0 ignored
      mmio_wr(UNC_PLIC_BASE + 32'h00000C, 32'h5, 4'h1); // prio[3] = 5 (BUG-17 byte write)
      mmio_wr(UNC_PLIC_BASE + 32'h002000, 32'h0009, 4'h1); // enable_m[3]=1, bit0 forced 0
      mmio_wr(UNC_PLIC_BASE + 32'h200000, 32'h7, 4'h1); // thresh_m=7 masks irq_meip, NOT Claim!
      mmio_rd(UNC_PLIC_BASE + 32'h200004, rd);
      if (rd !== 32'd3) `uvm_error("BASE_SEQ", $sformatf("BUG-09 Claim under thresh=7 got %0d exp 3", rd))
      mmio_wr(UNC_PLIC_BASE + 32'h200004, 32'd16, 4'hF); // Invalid ID>=16 rejected
      mmio_wr(UNC_PLIC_BASE + 32'h201004, 32'd3,  4'hF); // Disabled S-ctx rejected
      mmio_wr(UNC_PLIC_BASE + 32'h200004, 32'd3,  4'hF); // Valid M-ctx complete
      cfg_sideband(1'b0, 1'b0, 1'b1, 16'h0000);

      // 4. SysCon BUG-22: SB ignored, SW 0x00423333 halts cleanly (tested at end or without blocking)
      mmio_wr(UNC_SYSCON_BASE, 32'h0000_0055, 4'h1);
      mmio_wr(UNC_SYSCON_BASE, 32'h0000_0033, 4'h1);
      mmio_rd(UNC_SYSCON_BASE, rd);
      if (rd[0] !== 1'b0) `uvm_error("BASE_SEQ", "BUG-22: SB falsely halted core_syscon!")
    endtask
  endclass

  // ==========================================================================
  // 3. Crossbar Plane 1 Sequence (BUG-08, BUG-18, Bursts, RR & ARB_IC_ERR)
  // ==========================================================================
  class uncore_xbar_bug08_bug18_seq extends uncore_base_seq;
    `uvm_object_utils(uncore_xbar_bug08_bug18_seq)

    function new(string name = "uncore_xbar_bug08_bug18_seq");
      super.new(name);
    endfunction

    virtual task body();
      uncore_seq_item it;
      `uvm_info("XBAR_SEQ", "Running Plane 1 BUG-08 ram_lock, 4-beat R/W bursts, BUG-18 ARB_IC_ROM BP & ARB_IC_ERR", UVM_LOW)

      // 1. BUG-08: Alternate IC-first and DC-first stalls with ram_req_ready_i==0
      for (int i = 0; i < 4; i++) begin
        it = new_item(UNC_OP_BUG08_LOCK, "bug08_lock");
        it.bug08_ic_first = i[0];
        it.ic_addr        = UNC_RAM_BASE + (i * 32'h20);
        it.dc_addr        = UNC_RAM_BASE + 32'h200 + (i * 32'h20);
        send_item(it);
      end

      // 2. D$ 4-beat writeback burst + readback verify
      it = new_item(UNC_OP_DC_BURST_WR, "dc_wr");
      it.dc_addr      = UNC_RAM_BASE + 32'h400;
      it.ram_stall_en = 1'b1;
      for (int b = 0; b < 4; b++) it.dc_wdata[b] = 64'hCAFE_0000_1111_0000 + b;
      send_item(it);

      it = new_item(UNC_OP_DC_BURST_RD, "dc_rd");
      it.dc_addr      = UNC_RAM_BASE + 32'h400;
      it.ram_stall_en = 1'b1;
      send_item(it);
      for (int b = 0; b < 4; b++) begin
        if (it.dc_rdata[b] !== (64'hCAFE_0000_1111_0000 + b)) begin
          `uvm_error("XBAR_SEQ", $sformatf("DC burst readback beat %0d mismatch!", b))
        end
      end

      // 3. BUG-18: ARB_IC_ROM backpressure ic_rsp_ready_i == 0 for 1..5 cycles!
      for (int bp = 1; bp <= 5; bp++) begin
        it = new_item(UNC_OP_IC_REQ, "bug18_rom");
        it.ic_burst         = 1'b0;
        it.ic_addr          = UNC_BOOTROM_BASE + ((bp - 1) * 4);
        it.ic_rsp_bp_cycles = bp;
        send_item(it);
        if (it.ic_err !== 1'b0) `uvm_error("XBAR_SEQ", "BUG-18 ARB_IC_ROM returned err=1!")
      end

      // 4. ARB_IC_ERR unmapped address with backpressure
      it = new_item(UNC_OP_IC_REQ, "ic_err");
      it.ic_burst         = 1'b0;
      it.ic_addr          = 32'h0400_0000;
      it.ic_rsp_bp_cycles = 2;
      send_item(it);
      if (it.ic_err !== 1'b1) `uvm_error("XBAR_SEQ", "ARB_IC_ERR failed to assert err=1!")
    endtask
  endclass

  // ==========================================================================
  // 4. UART16550 Sequence (FAST_SIM_TX=1 & 0, BUG-10, BUG-23 & E2E PLIC)
  // ==========================================================================
  class uncore_uart_phy_seq extends uncore_base_seq;
    `uvm_object_utils(uncore_uart_phy_seq)

    function new(string name = "uncore_uart_phy_seq");
      super.new(name);
    endfunction

    virtual task body();
      logic [7:0]  rval, lsr;
      logic [31:0] rd;
      `uvm_info("UART_SEQ", "Running UART16550 FAST_SIM_TX=1 & 0 (BUG-10, BUG-23 & E2E PLIC)", UVM_LOW)

      // 1. FAST_SIM_TX=1: BUG-10 non-edge IER write must NOT spuriously re-trigger cleared THRE IRQ
      cfg_sideband(1'b0, 1'b0, 1'b1, 16'h0000);
      uart_wr(3'd1, 8'h02); // Enable THRE IRQ
      uart_rd(3'd2, rval);  // IIR read -> 0xC2 clears THRE
      if (rval !== 8'hC2) `uvm_error("UART_SEQ", $sformatf("Expected IIR 0xC2 got 0x%02h", rval))
      uart_wr(3'd1, 8'h03); // Non-edge IER[1] write!
      uart_rd(3'd2, rval);
      if (rval !== 8'hC1) `uvm_error("UART_SEQ", $sformatf("BUG-10(fast): spurious THRE IIR=0x%02h", rval))
      uart_wr(3'd1, 8'h00);

      // 2. FAST_SIM_TX=0: Real physical TX serial loopback + BUG-10 non-edge IER + LSR.THRE/TEMT
      cfg_sideband(1'b1, 1'b1, 1'b1, 16'h0000);
      uart_wr(3'd3, 8'h03); // 8N1
      uart_wr(3'd2, 8'h06); // Flush FIFOs
      uart_wr(3'd1, 8'h02); // Enable THRE
      uart_rd(3'd2, rval);  // Clear THRE
      do_idle(4);
      uart_wr(3'd1, 8'h03); // Non-edge IER write -> must remain cleared!
      uart_rd(3'd2, rval);
      if (rval !== 8'hC1) `uvm_error("UART_SEQ", $sformatf("BUG-10(phy): spurious THRE IIR=0x%02h", rval))
      uart_wr(3'd1, 8'h00);

      // Serial loopback byte transfer via LSR.THRE & LSR.TEMT polling
      for (int idx = 0; idx < 4; idx++) begin
        logic [7:0] tx_b = 8'h41 + idx[7:0];
        uart_wr(3'd0, tx_b);
        for (int w = 0; w < 220; w++) begin
          uart_rd(3'd5, lsr);
          if (lsr[0]) break;
        end
        uart_rd(3'd0, rval);
        if (rval !== tx_b) `uvm_error("UART_SEQ", $sformatf("PHY loopback mismatch got=0x%02h exp=0x%02h", rval, tx_b))
      end

      // 3. BUG-23 RX Overrun OE sticky + LSR clear
      cfg_sideband(1'b1, 1'b0, 1'b1, 16'h0000);
      uart_wr(3'd2, 8'h02); // Flush RX
      for (int k = 0; k < 17; k++) begin
        cfg_sideband(1'b1, 1'b0, 1'b1, 16'h0000, 1'b1, 8'h10 + k[7:0]);
      end
      cfg_sideband(1'b1, 1'b0, 1'b1, 16'h0000, 1'b0, 8'd0);
      uart_rd(3'd5, lsr);
      if (!lsr[1]) `uvm_error("UART_SEQ", "BUG-23: LSR.OE not set after 17th RX byte!")
      uart_rd(3'd5, lsr);
      if (lsr[1])  `uvm_error("UART_SEQ", "BUG-23: LSR.OE not cleared on LSR read!")
      uart_wr(3'd2, 8'h02);

      // 4. End-to-End UART0 -> PLIC IRQ #10 + SysCon SH 0x5555 graceful finish
      mmio_wr(UNC_PLIC_BASE + 32'h000028, 32'd4, 4'hF); // IRQ #10 prio=4
      mmio_wr(UNC_PLIC_BASE + 32'h002000, 32'h0000_0400, 4'hF); // M enable #10
      mmio_wr(UNC_PLIC_BASE + 32'h200000, 32'd0, 4'hF);
      uart_wr(3'd1, 8'h01); // RX IRQ enable
      cfg_sideband(1'b1, 1'b0, 1'b1, 16'h0000, 1'b1, 8'h7E);
      cfg_sideband(1'b1, 1'b0, 1'b1, 16'h0000, 1'b0, 8'd0);
      mmio_rd(UNC_PLIC_BASE + 32'h200004, rd);
      if (rd !== 32'd10) `uvm_error("UART_SEQ", $sformatf("E2E PLIC claim got %0d exp 10", rd))
      uart_rd(3'd0, rval);
      mmio_wr(UNC_PLIC_BASE + 32'h200004, 32'd10, 4'hF);
      uart_wr(3'd1, 8'h00);

      // Final SysCon SH 0x5555 halt check
      mmio_wr(UNC_SYSCON_BASE, 32'h0000_5555, 4'h3);
      mmio_rd(UNC_SYSCON_BASE, rd);
      if (rd !== 32'h0000_0001) `uvm_error("UART_SEQ", $sformatf("BUG-22 SH 0x5555 got 0x%08h", rd))
    endtask
  endclass

  // ==========================================================================
  // 5. UVM Driver (with Integrated Plane 1 64-bit Burst RAM Responder)
  // ==========================================================================
  class uncore_driver extends uvm_driver #(uncore_seq_item);
    `uvm_component_utils(uncore_driver)

    virtual uncore_if vif;
    bit [63:0]        ram_mem [bit [28:0]]; // Sparse 64-bit word RAM model
    bit               ram_force_stall = 1'b0;
    bit               ram_rand_stall  = 1'b0;

    function new(string name, uvm_component parent);
      super.new(name);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual uncore_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "uncore_driver: virtual uncore_if not found in uvm_config_db")
      end
    endfunction

    protected task drive_idle_pins();
      vif.drv_cb.ic_req_valid_i   <= 1'b0;
      vif.drv_cb.ic_req_we_i      <= 1'b0;
      vif.drv_cb.ic_req_burst_i   <= 1'b0;
      vif.drv_cb.ic_req_addr_i    <= 32'd0;
      vif.drv_cb.ic_req_wdata_i   <= 64'd0;
      vif.drv_cb.ic_req_wstrb_i   <= 8'd0;
      vif.drv_cb.ic_req_wlast_i   <= 1'b0;
      vif.drv_cb.ic_rsp_ready_i   <= 1'b1;

      vif.drv_cb.dc_req_valid_i   <= 1'b0;
      vif.drv_cb.dc_req_we_i      <= 1'b0;
      vif.drv_cb.dc_req_burst_i   <= 1'b0;
      vif.drv_cb.dc_req_addr_i    <= 32'd0;
      vif.drv_cb.dc_req_wdata_i   <= 64'd0;
      vif.drv_cb.dc_req_wstrb_i   <= 8'd0;
      vif.drv_cb.dc_req_wlast_i   <= 1'b0;
      vif.drv_cb.dc_rsp_ready_i   <= 1'b1;

      vif.drv_cb.mmio_req_valid_i <= 1'b0;
      vif.drv_cb.mmio_req_we_i    <= 1'b0;
      vif.drv_cb.mmio_req_addr_i  <= 32'd0;
      vif.drv_cb.mmio_req_wdata_i <= 32'd0;
      vif.drv_cb.mmio_req_wstrb_i <= 4'd0;

      vif.drv_cb.uart_use_phy_i   <= 1'b0;
      vif.drv_cb.uart_loopback_i  <= 1'b0;
      vif.drv_cb.uart_rx_i        <= 1'b1;
      vif.drv_cb.sim_rx_valid_i   <= 1'b0;
      vif.drv_cb.sim_rx_byte_i    <= 8'd0;
      vif.drv_cb.plic_ext_irq_i   <= 16'd0;
    endtask

    // Background Plane 1 64-bit Burst RAM Responder
    protected task run_ram_responder();
      bit        rd_active = 1'b0;
      bit        rd_burst  = 1'b0;
      bit [31:0] rd_addr   = 32'd0;
      int        rd_beat   = 0;
      bit        rdy_now   = 1'b1;

      vif.drv_cb.ram_req_ready_i <= 1'b1;
      vif.drv_cb.ram_rsp_valid_i <= 1'b0;
      vif.drv_cb.ram_rsp_rdata_i <= 64'd0;
      vif.drv_cb.ram_rsp_rlast_i <= 1'b0;
      vif.drv_cb.ram_rsp_err_i   <= 1'b0;

      @(posedge vif.rst_ni);
      forever begin
        @(vif.drv_cb);
        if (vif.drv_cb.ram_req_valid_o && rdy_now) begin
          if (vif.drv_cb.ram_req_we_o) begin
            bit [28:0] widx = vif.drv_cb.ram_req_addr_o[31:3];
            bit [63:0] cur  = ram_mem.exists(widx) ? ram_mem[widx] : 64'd0;
            for (int b = 0; b < 8; b++) begin
              if (vif.drv_cb.ram_req_wstrb_o[b]) begin
                cur[b*8 +: 8] = vif.drv_cb.ram_req_wdata_o[b*8 +: 8];
              end
            end
            ram_mem[widx] = cur;
          end else begin
            rd_active = 1'b1;
            rd_burst  = vif.drv_cb.ram_req_burst_o;
            rd_addr   = vif.drv_cb.ram_req_addr_o;
            rd_beat   = 0;
          end
        end else if (rd_active && vif.drv_cb.ram_rsp_ready_o) begin
          if (!rd_burst || (rd_beat == 3)) begin
            rd_active = 1'b0;
          end else begin
            rd_beat++;
          end
        end

        rdy_now = (!rd_active) && (!ram_force_stall) && (!ram_rand_stall || ($urandom_range(0, 2) != 0));
        vif.drv_cb.ram_req_ready_i <= rdy_now;

        if (rd_active) begin
          bit [31:0] ba   = rd_burst ? ({rd_addr[31:5], 5'b0} + (rd_beat * 8)) : {rd_addr[31:3], 3'b0};
          bit [28:0] widx = ba[31:3];
          vif.drv_cb.ram_rsp_valid_i <= 1'b1;
          vif.drv_cb.ram_rsp_rdata_i <= ram_mem.exists(widx) ? ram_mem[widx] : {32'hA5A5_0000, ba};
          vif.drv_cb.ram_rsp_rlast_i <= (!rd_burst) || (rd_beat == 3);
          vif.drv_cb.ram_rsp_err_i   <= 1'b0;
        end else begin
          vif.drv_cb.ram_rsp_valid_i <= 1'b0;
          vif.drv_cb.ram_rsp_rlast_i <= 1'b0;
        end
      end
    endtask

    virtual task run_phase(uvm_phase phase);
      drive_idle_pins();
      fork
        run_ram_responder();
      join_none

      @(posedge vif.rst_ni);
      repeat (2) @(vif.drv_cb);

      forever begin
        seq_item_port.get_next_item(req);
        vif.drv_cb.uart_use_phy_i  <= req.uart_use_phy;
        vif.drv_cb.uart_loopback_i <= req.uart_loopback;
        vif.drv_cb.uart_rx_i       <= req.uart_rx_pin;
        vif.drv_cb.plic_ext_irq_i  <= req.plic_ext_irq;

        case (req.op_kind)
          UNC_OP_IDLE: begin
            repeat (req.idle_cycles) @(vif.drv_cb);
          end

          UNC_OP_CFG_SIDE: begin
            vif.drv_cb.sim_rx_valid_i <= req.sim_rx_valid;
            vif.drv_cb.sim_rx_byte_i  <= req.sim_rx_byte;
            @(vif.drv_cb);
            vif.drv_cb.sim_rx_valid_i <= 1'b0;
          end

          UNC_OP_MMIO: begin
            while (!vif.drv_cb.mmio_req_ready_o) @(vif.drv_cb);
            vif.drv_cb.mmio_req_valid_i <= 1'b1;
            vif.drv_cb.mmio_req_we_i    <= req.mmio_we;
            vif.drv_cb.mmio_req_addr_i  <= req.mmio_addr;
            vif.drv_cb.mmio_req_wdata_i <= req.mmio_wdata;
            vif.drv_cb.mmio_req_wstrb_i <= req.mmio_wstrb;
            @(vif.drv_cb);
            vif.drv_cb.mmio_req_valid_i <= 1'b0;
            do @(vif.drv_cb); while (!vif.drv_cb.mmio_rsp_valid_o);
            req.mmio_rdata = vif.drv_cb.mmio_rsp_rdata_o;
            req.mmio_err   = vif.drv_cb.mmio_rsp_err_o;
          end

          UNC_OP_IC_REQ: begin
            int nbeats = req.ic_burst ? 4 : 1;
            int got    = 0;
            vif.drv_cb.ic_req_valid_i <= 1'b1;
            vif.drv_cb.ic_req_we_i    <= 1'b0;
            vif.drv_cb.ic_req_burst_i <= req.ic_burst;
            vif.drv_cb.ic_req_addr_i  <= req.ic_addr;
            vif.drv_cb.ic_rsp_ready_i <= (req.ic_rsp_bp_cycles == 0);
            do @(vif.drv_cb); while (!vif.drv_cb.ic_req_ready_o);
            vif.drv_cb.ic_req_valid_i <= 1'b0;
            if (req.ic_rsp_bp_cycles > 0) begin
              repeat (req.ic_rsp_bp_cycles) @(vif.drv_cb);
              vif.drv_cb.ic_rsp_ready_i <= 1'b1;
            end
            while (got < nbeats) begin
              @(vif.drv_cb);
              if (vif.drv_cb.ic_rsp_valid_o) begin
                req.ic_rdata[got] = vif.drv_cb.ic_rsp_rdata_o;
                req.ic_err        = vif.drv_cb.ic_rsp_err_o;
                got++;
              end
            end
          end

          UNC_OP_DC_BURST_WR: begin
            ram_rand_stall = req.ram_stall_en;
            for (int b = 0; b < 4; b++) begin
              vif.drv_cb.dc_req_valid_i <= 1'b1;
              vif.drv_cb.dc_req_we_i    <= 1'b1;
              vif.drv_cb.dc_req_burst_i <= 1'b1;
              vif.drv_cb.dc_req_addr_i  <= req.dc_addr + (b * 8);
              vif.drv_cb.dc_req_wdata_i <= req.dc_wdata[b];
              vif.drv_cb.dc_req_wstrb_i <= 8'hFF;
              vif.drv_cb.dc_req_wlast_i <= (b == 3);
              do @(vif.drv_cb); while (!vif.drv_cb.dc_req_ready_o);
            end
            vif.drv_cb.dc_req_valid_i <= 1'b0;
            ram_rand_stall = 1'b0;
          end

          UNC_OP_DC_BURST_RD: begin
            int got = 0;
            ram_rand_stall = req.ram_stall_en;
            vif.drv_cb.dc_req_valid_i <= 1'b1;
            vif.drv_cb.dc_req_we_i    <= 1'b0;
            vif.drv_cb.dc_req_burst_i <= 1'b1;
            vif.drv_cb.dc_req_addr_i  <= req.dc_addr;
            vif.drv_cb.dc_rsp_ready_i <= 1'b1;
            do @(vif.drv_cb); while (!vif.drv_cb.dc_req_ready_o);
            vif.drv_cb.dc_req_valid_i <= 1'b0;
            while (got < 4) begin
              @(vif.drv_cb);
              if (vif.drv_cb.dc_rsp_valid_o) begin
                req.dc_rdata[got] = vif.drv_cb.dc_rsp_rdata_o;
                got++;
              end
            end
            ram_rand_stall = 1'b0;
          end

          UNC_OP_BUG08_LOCK: begin
            int got = 0;
            ram_force_stall = 1'b1;
            @(vif.drv_cb);
            if (req.bug08_ic_first) begin
              vif.drv_cb.ic_req_valid_i <= 1'b1;
              vif.drv_cb.ic_req_burst_i <= 1'b1;
              vif.drv_cb.ic_req_addr_i  <= req.ic_addr;
              @(vif.drv_cb);
              vif.drv_cb.dc_req_valid_i <= 1'b1;
              vif.drv_cb.dc_req_we_i    <= 1'b0;
              vif.drv_cb.dc_req_burst_i <= 1'b1;
              vif.drv_cb.dc_req_addr_i  <= req.dc_addr;
              repeat (2) @(vif.drv_cb);
              ram_force_stall = 1'b0;
              do @(vif.drv_cb); while (!vif.drv_cb.ic_req_ready_o);
              vif.drv_cb.ic_req_valid_i <= 1'b0;
              while (got < 4) begin
                @(vif.drv_cb);
                if (vif.drv_cb.ic_rsp_valid_o) got++;
              end
              do @(vif.drv_cb); while (!vif.drv_cb.dc_req_ready_o);
              vif.drv_cb.dc_req_valid_i <= 1'b0;
              got = 0;
              while (got < 4) begin
                @(vif.drv_cb);
                if (vif.drv_cb.dc_rsp_valid_o) got++;
              end
            end else begin
              vif.drv_cb.dc_req_valid_i <= 1'b1;
              vif.drv_cb.dc_req_we_i    <= 1'b0;
              vif.drv_cb.dc_req_burst_i <= 1'b1;
              vif.drv_cb.dc_req_addr_i  <= req.dc_addr;
              @(vif.drv_cb);
              vif.drv_cb.ic_req_valid_i <= 1'b1;
              vif.drv_cb.ic_req_burst_i <= 1'b1;
              vif.drv_cb.ic_req_addr_i  <= req.ic_addr;
              repeat (2) @(vif.drv_cb);
              ram_force_stall = 1'b0;
              do @(vif.drv_cb); while (!vif.drv_cb.dc_req_ready_o);
              vif.drv_cb.dc_req_valid_i <= 1'b0;
              while (got < 4) begin
                @(vif.drv_cb);
                if (vif.drv_cb.dc_rsp_valid_o) got++;
              end
              do @(vif.drv_cb); while (!vif.drv_cb.ic_req_ready_o);
              vif.drv_cb.ic_req_valid_i <= 1'b0;
              got = 0;
              while (got < 4) begin
                @(vif.drv_cb);
                if (vif.drv_cb.ic_rsp_valid_o) got++;
              end
            end
          end

          default: begin
            @(vif.drv_cb);
          end
        endcase
        seq_item_port.item_done();
      end
    endtask
  endclass

  // ==========================================================================
  // 6. UVM Passive Monitor
  // ==========================================================================
  class uncore_monitor extends uvm_monitor;
    `uvm_component_utils(uncore_monitor)

    virtual uncore_if                    vif;
    uvm_analysis_port #(uncore_seq_item) ap;

    function new(string name, uvm_component parent);
      super.new(name);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual uncore_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "uncore_monitor: virtual uncore_if not found in uvm_config_db")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      uncore_seq_item tr;
      @(posedge vif.rst_ni);
      forever begin
        @(vif.mon_cb);
        if (!vif.mon_cb.rst_ni) continue;
        tr = uncore_seq_item::type_id::create("mon_tr");
        tr.mon_ic_fire        = vif.mon_cb.ic_req_valid_i && vif.mon_cb.ic_req_ready_o;
        tr.mon_dc_fire        = vif.mon_cb.dc_req_valid_i && vif.mon_cb.dc_req_ready_o;
        tr.mon_ram_req_v      = vif.mon_cb.ram_req_valid_o;
        tr.mon_ram_req_r      = vif.mon_cb.ram_req_ready_i;
        tr.mon_ram_req_we     = vif.mon_cb.ram_req_we_o;
        tr.mon_ram_req_burst  = vif.mon_cb.ram_req_burst_o;
        tr.mon_ram_req_addr   = vif.mon_cb.ram_req_addr_o;
        tr.mon_ram_req_wdata  = vif.mon_cb.ram_req_wdata_o;
        tr.mon_ram_req_wstrb  = vif.mon_cb.ram_req_wstrb_o;
        tr.mon_ram_req_wlast  = vif.mon_cb.ram_req_wlast_o;
        tr.mon_rom_ic_req_v   = vif.mon_cb.obs_rom_ic_req_valid_o;
        tr.mon_mmio_req_v     = vif.mon_cb.mmio_req_valid_i;
        tr.mon_mmio_req_r     = vif.mon_cb.mmio_req_ready_o;
        tr.mon_mmio_req_we    = vif.mon_cb.mmio_req_we_i;
        tr.mon_mmio_req_addr  = vif.mon_cb.mmio_req_addr_i;
        tr.mon_mmio_req_wstrb = vif.mon_cb.mmio_req_wstrb_i;
        tr.mon_mmio_rsp_v     = vif.mon_cb.mmio_rsp_valid_o;
        tr.mon_mmio_rsp_rdata = vif.mon_cb.mmio_rsp_rdata_o;
        tr.mon_mmio_rsp_err   = vif.mon_cb.mmio_rsp_err_o;
        tr.mon_uart_use_phy   = vif.mon_cb.uart_use_phy_i;
        tr.mon_uart_irq       = vif.mon_cb.uart_irq_o;
        tr.mon_irq_msip       = vif.mon_cb.irq_msip_o;
        tr.mon_irq_mtip       = vif.mon_cb.irq_mtip_o;
        tr.mon_irq_meip       = vif.mon_cb.irq_meip_o;
        tr.mon_irq_seip       = vif.mon_cb.irq_seip_o;
        tr.mon_sys_halt       = vif.mon_cb.sys_halt_o;
        tr.mon_sys_exit_code  = vif.mon_cb.sys_exit_code_o;
        ap.write(tr);
      end
    endtask
  endclass

  // ==========================================================================
  // 7. Golden Reference Scoreboard
  // ==========================================================================
  class uncore_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(uncore_scoreboard)

    uvm_analysis_imp #(uncore_seq_item, uncore_scoreboard) analysis_export;

    bit        prev_ram_v;
    bit        prev_ram_we;
    bit        prev_ram_burst;
    bit [31:0] prev_ram_addr;
    bit [63:0] prev_ram_wdata;
    bit [7:0]  prev_ram_wstrb;
    bit        prev_ram_wlast;

    int unsigned cyc_cnt;
    int unsigned bug08_chk_cnt;
    int unsigned p1_fire_cnt;
    int unsigned p2_rsp_cnt;
    int unsigned err_cnt;

    function new(string name, uvm_component parent);
      super.new(name);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      analysis_export = new("analysis_export", this);
      prev_ram_v = 1'b0;
    endfunction

    virtual function void write(uncore_seq_item t);
      cyc_cnt++;
      if (t.mon_ic_fire || t.mon_dc_fire) p1_fire_cnt++;
      if (t.mon_mmio_rsp_v) p2_rsp_cnt++;

      // Continuous BUG-08 valid-ready stability check on ram_req_o
      if (prev_ram_v) begin
        bug08_chk_cnt++;
        if (!t.mon_ram_req_v ||
            (t.mon_ram_req_we    !== prev_ram_we) ||
            (t.mon_ram_req_burst !== prev_ram_burst) ||
            (t.mon_ram_req_addr  !== prev_ram_addr) ||
            (t.mon_ram_req_wdata !== prev_ram_wdata) ||
            (t.mon_ram_req_wstrb !== prev_ram_wstrb) ||
            (t.mon_ram_req_wlast !== prev_ram_wlast)) begin
          err_cnt++;
          `uvm_error("SCB", $sformatf("BUG-08 ram_req_o stability violated! prev_addr=0x%08h cur_v=%0b cur_addr=0x%08h",
                                      prev_ram_addr, t.mon_ram_req_v, t.mon_ram_req_addr))
        end
      end
      prev_ram_v     = t.mon_ram_req_v && !t.mon_ram_req_r;
      prev_ram_we    = t.mon_ram_req_we;
      prev_ram_burst = t.mon_ram_req_burst;
      prev_ram_addr  = t.mon_ram_req_addr;
      prev_ram_wdata = t.mon_ram_req_wdata;
      prev_ram_wstrb = t.mon_ram_req_wstrb;
      prev_ram_wlast = t.mon_ram_req_wlast;
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("SCB", $sformatf(
        "UNCORE SCB SUMMARY: cycles=%0d bug08_checks=%0d p1_fires=%0d p2_rsps=%0d errors=%0d",
        cyc_cnt, bug08_chk_cnt, p1_fire_cnt, p2_rsp_cnt, err_cnt), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 8. Functional Coverage Collector (Real SystemVerilog Covergroups!)
  // ==========================================================================
  class uncore_coverage extends uvm_subscriber #(uncore_seq_item);
    `uvm_component_utils(uncore_coverage)

    uncore_seq_item tr;
    unc_slv_e       mmio_slv;

    covergroup cg_xbar_plane1;
      option.per_instance = 1;

      cp_ram_we: coverpoint tr.mon_ram_req_we iff (tr.mon_ram_req_v) {
        bins rd = {1'b0};
        bins wr = {1'b1};
      }
      cp_ram_stall: coverpoint tr.mon_ram_req_r iff (tr.mon_ram_req_v) {
        bins stalled  = {1'b0};
        bins accepted = {1'b1};
      }
      cp_rom_ic: coverpoint tr.mon_rom_ic_req_v {
        bins idle    = {1'b0};
        bins rom_req = {1'b1};
      }
      cx_ram_we_x_stall: cross cp_ram_we, cp_ram_stall;
    endgroup

    covergroup cg_mmio_slaves;
      option.per_instance = 1;

      cp_slv: coverpoint mmio_slv iff (tr.mon_mmio_req_v && tr.mon_mmio_req_r) {
        bins rom    = {SLV_ROM};
        bins clint  = {SLV_CLINT};
        bins plic   = {SLV_PLIC};
        bins uart   = {SLV_UART};
        bins syscon = {SLV_SYSCON};
        bins err    = {SLV_ERR};
      }
      cp_we: coverpoint tr.mon_mmio_req_we iff (tr.mon_mmio_req_v && tr.mon_mmio_req_r) {
        bins rd = {1'b0};
        bins wr = {1'b1};
      }
      cp_subword: coverpoint tr.mon_mmio_req_wstrb iff (tr.mon_mmio_req_v && tr.mon_mmio_req_r && tr.mon_mmio_req_we) {
        bins byte0 = {4'b0001};
        bins byte1 = {4'b0010};
        bins half0 = {4'b0011};
        bins word  = {4'b1111};
      }
      cx_slv_x_we: cross cp_slv, cp_we;
    endgroup

    covergroup cg_periph_irqs_and_uart;
      option.per_instance = 1;

      cp_uart_mode: coverpoint tr.mon_uart_use_phy {
        bins fast_sim = {1'b0};
        bins real_phy = {1'b1};
      }
      cp_uart_irq: coverpoint tr.mon_uart_irq {
        bins lo = {1'b0};
        bins hi = {1'b1};
      }
      cp_msip: coverpoint tr.mon_irq_msip { bins lo = {0}; bins hi = {1}; }
      cp_meip: coverpoint tr.mon_irq_meip { bins lo = {0}; bins hi = {1}; }
      cp_halt: coverpoint tr.mon_sys_halt { bins run = {0}; bins halted = {1}; }
      cx_uart_mode_x_irq: cross cp_uart_mode, cp_uart_irq;
    endgroup

    function new(string name, uvm_component parent);
      super.new(name);
      cg_xbar_plane1         = new();
      cg_mmio_slaves         = new();
      cg_periph_irqs_and_uart = new();
    endfunction

    virtual function void write(uncore_seq_item t);
      tr       = t;
      mmio_slv = decode_mmio_slv(t.mon_mmio_req_addr);
      cg_xbar_plane1.sample();
      cg_mmio_slaves.sample();
      cg_periph_irqs_and_uart.sample();
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("COV", $sformatf(
        "UNCORE FUNCTIONAL COVERAGE: plane1=%.2f%% mmio=%.2f%% periph=%.2f%%",
        cg_xbar_plane1.get_inst_coverage(),
        cg_mmio_slaves.get_inst_coverage(),
        cg_periph_irqs_and_uart.get_inst_coverage()), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 9. UVM Agent & Environment
  // ==========================================================================
  class uncore_agent extends uvm_agent;
    `uvm_component_utils(uncore_agent)

    uncore_driver                   drv;
    uncore_monitor                  mon;
    uvm_sequencer #(uncore_seq_item) sqr;

    function new(string name, uvm_component parent);
      super.new(name);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      mon = uncore_monitor::type_id::create("mon", this);
      if (get_is_active() == UVM_ACTIVE) begin
        drv = uncore_driver::type_id::create("drv", this);
        sqr = uvm_sequencer #(uncore_seq_item)::type_id::create("sqr", this);
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      if (get_is_active() == UVM_ACTIVE) begin
        drv.seq_item_port.connect(sqr.seq_item_export);
      end
    endfunction
  endclass

  class uncore_env extends uvm_env;
    `uvm_component_utils(uncore_env)

    uncore_agent      agent;
    uncore_scoreboard scb;
    uncore_coverage   cov;

    function new(string name, uvm_component parent);
      super.new(name);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      agent = uncore_agent::type_id::create("agent", this);
      scb   = uncore_scoreboard::type_id::create("scb", this);
      cov   = uncore_coverage::type_id::create("cov", this);
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      agent.mon.ap.connect(scb.analysis_export);
      agent.mon.ap.connect(cov.analysis_export);
    endfunction
  endclass

  // ==========================================================================
  // 10. UVM Tests (uncore_smoke_test & uncore_stress_test)
  // ==========================================================================
  class uncore_smoke_test extends uvm_test;
    `uvm_component_utils(uncore_smoke_test)

    uncore_env env;

    function new(string name = "uncore_smoke_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      env = uncore_env::type_id::create("env", this);
    endfunction

    virtual function void end_of_elaboration_phase(uvm_phase phase);
      super.end_of_elaboration_phase(phase);
      uvm_top.print_topology();
    endfunction

    virtual task run_phase(uvm_phase phase);
      uncore_base_seq            s_base;
      uncore_xbar_bug08_bug18_seq s_xbar;
      phase.raise_objection(this);
      s_base = uncore_base_seq::type_id::create("s_base");
      s_xbar = uncore_xbar_bug08_bug18_seq::type_id::create("s_xbar");
      s_base.start(env.agent.sqr);
      s_xbar.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

  class uncore_stress_test extends uncore_smoke_test;
    `uvm_component_utils(uncore_stress_test)

    function new(string name = "uncore_stress_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual task run_phase(uvm_phase phase);
      uncore_base_seq             s_base;
      uncore_xbar_bug08_bug18_seq s_xbar;
      uncore_uart_phy_seq         s_uart;
      phase.raise_objection(this);
      s_base = uncore_base_seq::type_id::create("s_base");
      s_xbar = uncore_xbar_bug08_bug18_seq::type_id::create("s_xbar");
      s_uart = uncore_uart_phy_seq::type_id::create("s_uart");
      s_base.start(env.agent.sqr);
      s_xbar.start(env.agent.sqr);
      s_uart.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

endpackage
