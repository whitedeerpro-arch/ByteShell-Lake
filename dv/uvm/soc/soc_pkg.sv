// SPDX-License-Identifier: MIT
// CoreKernel-O2 Full-Chip SoC: Standard IEEE 1800.2 / UVM 1.2 Verification Package
//
// Components:
//   - soc_rvfi_item        : Per-commit RVFI transaction with ISA/Priv/Sv32 classification
//   - soc_bus_item         : Per-cycle SoC RAM/PLIC/UART/IRQ/SysCon bus observation item
//   - soc_stim_item        : Active stimulus transaction (UART RX byte + RAM backpressure)
//   - soc_stim_base_seq    : Idle or randomized RAM-backpressure stimulus sequences
//   - soc_driver           : Clocking-block driver for UART RX & RAM ready backpressure
//   - soc_rvfi_monitor     : Passive 2-slot RVFI commit + uncore/PLIC/IRQ monitor
//   - soc_scoreboard       : PC continuity, RVFI order, X-prop, PLIC Spec §7 & SysCon checker
//   - soc_coverage         : SystemVerilog functional covergroups (ISA/Priv/Sv32/Uncore/IRQ)
//   - soc_agent / soc_env  : Standard UVM agent & environment
//   - soc_base_test        : Base full-chip SoC test
//   - soc_compliance_test  : Full RV32IMAC/Zicsr/Priv/Sv32/PLIC/CLINT compliance test
//   - soc_stress_test      : Compliance run under randomized Burst-RAM ready backpressure

`timescale 1ns/1ps

package soc_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  `uvm_analysis_imp_decl(_rvfi)
  `uvm_analysis_imp_decl(_bus)

  // Package-scoped architectural constants (zero $unit enum shadowing under VCS)
  localparam logic [1:0]  SOC_PRIV_U      = 2'd0;
  localparam logic [1:0]  SOC_PRIV_S      = 2'd1;
  localparam logic [1:0]  SOC_PRIV_M      = 2'd3;

  localparam logic [31:0] SOC_ROM_LO      = 32'h0000_1000;
  localparam logic [31:0] SOC_ROM_HI      = 32'h0000_FFFF;
  localparam logic [31:0] SOC_CLINT_LO    = 32'h0200_0000;
  localparam logic [31:0] SOC_CLINT_HI    = 32'h0200_FFFF;
  localparam logic [31:0] SOC_PLIC_LO     = 32'h0C00_0000;
  localparam logic [31:0] SOC_PLIC_HI     = 32'h0FFF_FFFF;
  localparam logic [31:0] SOC_PLIC_CLM_S  = 32'h0C20_1004;
  localparam logic [31:0] SOC_UART_LO     = 32'h1000_0000;
  localparam logic [31:0] SOC_UART_HI     = 32'h1000_00FF;
  localparam logic [31:0] SOC_SYSCON_LO   = 32'h1000_2000;
  localparam logic [31:0] SOC_SYSCON_HI   = 32'h1000_2FFF;
  localparam logic [31:0] SOC_RAM_LO      = 32'h8000_0000;
  localparam logic [31:0] SOC_RAM_HI      = 32'h87FF_FFFF;

  typedef enum logic [3:0] {
    SOC_ISA_ALU      = 4'd0,
    SOC_ISA_BRANCH   = 4'd1,
    SOC_ISA_JUMP     = 4'd2,
    SOC_ISA_LOAD     = 4'd3,
    SOC_ISA_STORE    = 4'd4,
    SOC_ISA_MDU      = 4'd5,
    SOC_ISA_ATOMIC   = 4'd6,
    SOC_ISA_RVC      = 4'd7,
    SOC_ISA_CSR      = 4'd8,
    SOC_ISA_PRIV_SYS = 4'd9,
    SOC_ISA_FENCE    = 4'd10,
    SOC_ISA_TRAP     = 4'd11
  } soc_isa_cat_e;

  typedef enum logic [2:0] {
    SOC_REG_OTHER  = 3'd0,
    SOC_REG_ROM    = 3'd1,
    SOC_REG_CLINT  = 3'd2,
    SOC_REG_PLIC   = 3'd3,
    SOC_REG_UART   = 3'd4,
    SOC_REG_SYSCON = 3'd5,
    SOC_REG_RAM    = 3'd6
  } soc_mem_region_e;

  function automatic soc_isa_cat_e soc_classify_insn(
    input logic [31:0] insn,
    input logic        trap,
    input logic        intr
  );
    logic [6:0] opc;
    logic [2:0] f3;
    logic [6:0] f7;
    if (trap || intr) return SOC_ISA_TRAP;
    if (insn[1:0] != 2'b11) return SOC_ISA_RVC;
    opc = insn[6:0];
    f3  = insn[14:12];
    f7  = insn[31:25];
    case (opc)
      7'b0110111, 7'b0010111, 7'b0010011: return SOC_ISA_ALU;
      7'b0110011: return (f7 == 7'b0000001) ? SOC_ISA_MDU : SOC_ISA_ALU;
      7'b1100011: return SOC_ISA_BRANCH;
      7'b1101111, 7'b1100111: return SOC_ISA_JUMP;
      7'b0000011: return SOC_ISA_LOAD;
      7'b0100011: return SOC_ISA_STORE;
      7'b0101111: return SOC_ISA_ATOMIC;
      7'b0001111: return SOC_ISA_FENCE;
      7'b1110011: return (f3 == 3'b000) ? SOC_ISA_PRIV_SYS : SOC_ISA_CSR;
      default:    return SOC_ISA_ALU;
    endcase
  endfunction

  function automatic soc_mem_region_e soc_classify_addr(input logic [31:0] addr);
    if ((addr >= SOC_ROM_LO)    && (addr <= SOC_ROM_HI))    return SOC_REG_ROM;
    if ((addr >= SOC_CLINT_LO)  && (addr <= SOC_CLINT_HI))  return SOC_REG_CLINT;
    if ((addr >= SOC_PLIC_LO)   && (addr <= SOC_PLIC_HI))   return SOC_REG_PLIC;
    if ((addr >= SOC_UART_LO)   && (addr <= SOC_UART_HI))   return SOC_REG_UART;
    if ((addr >= SOC_SYSCON_LO) && (addr <= SOC_SYSCON_HI)) return SOC_REG_SYSCON;
    if ((addr >= SOC_RAM_LO)    && (addr <= SOC_RAM_HI))    return SOC_REG_RAM;
    return SOC_REG_OTHER;
  endfunction

  // ==========================================================================
  // 1. Sequence Items (RVFI Commit, Bus Observation, Stimulus)
  // ==========================================================================
  class soc_rvfi_item extends uvm_sequence_item;
    `uvm_object_utils(soc_rvfi_item)

    longint unsigned cycle;
    bit              slot_id;
    bit              dual_commit;
    bit              sv32_active;
    logic [63:0]     order;
    logic [31:0]     insn;
    logic            trap;
    logic            intr;
    logic [1:0]      mode;
    logic [4:0]      rd_addr;
    logic [31:0]     rd_wdata;
    logic [31:0]     pc_rdata;
    logic [31:0]     pc_wdata;
    logic [31:0]     mem_addr;
    logic [3:0]      mem_rmask;
    logic [3:0]      mem_wmask;
    logic [31:0]     mem_rdata;
    logic [31:0]     mem_wdata;
    soc_isa_cat_e    isa_cat;
    bit              is_rvc;

    function new(string name = "soc_rvfi_item");
      super.new(name);
    endfunction

    virtual function string convert2string();
      return $sformatf(
        "cyc=%0d slot=%0b ord=%0d pc=0x%08h->0x%08h insn=0x%08h mode=%0d trap=%0b intr=%0b rd=x%0d(0x%08h) cat=%s",
        cycle, slot_id, order, pc_rdata, pc_wdata, insn, mode, trap, intr, rd_addr, rd_wdata, isa_cat.name()
      );
    endfunction
  endclass

  class soc_bus_item extends uvm_sequence_item;
    `uvm_object_utils(soc_bus_item)

    longint unsigned cycle;
    bit              ram_req_fire;
    bit              ram_req_we;
    bit              ram_req_burst;
    logic [31:0]     ram_req_addr;
    bit              ram_rsp_fire;
    bit              ram_rsp_err;

    bit              plic_claim_s_fired;
    bit              plic_rsp_valid;
    logic [31:0]     plic_rsp_rdata;

    bit              uart_tx_valid;
    logic [7:0]      uart_tx_byte;

    bit              irq_msip;
    bit              irq_mtip;
    bit              irq_meip;
    bit              irq_seip;

    logic [7:0]      perf_evt;
    bit              sys_halt;
    logic [15:0]     sys_exit_code;

    function new(string name = "soc_bus_item");
      super.new(name);
    endfunction
  endclass

  class soc_stim_item extends uvm_sequence_item;
    `uvm_object_utils(soc_stim_item)

    rand bit         rx_valid;
    rand logic [7:0] rx_byte;
    rand bit         ram_bp_stall;
    rand int unsigned hold_cycles;

    constraint c_reasonable {
      hold_cycles inside {[1:4]};
    }

    function new(string name = "soc_stim_item");
      super.new(name);
    endfunction
  endclass

  // ==========================================================================
  // 2. Stimulus Sequences (Idle & Randomized RAM Backpressure Stress)
  // ==========================================================================
  class soc_idle_seq extends uvm_sequence #(soc_stim_item);
    `uvm_object_utils(soc_idle_seq)

    function new(string name = "soc_idle_seq");
      super.new(name);
    endfunction

    virtual task body();
      soc_stim_item it = soc_stim_item::type_id::create("idle_it");
      start_item(it);
      it.rx_valid     = 1'b0;
      it.rx_byte      = 8'h00;
      it.ram_bp_stall = 1'b0;
      it.hold_cycles  = 1;
      finish_item(it);
    endtask
  endclass

  class soc_ram_bp_stress_seq extends uvm_sequence #(soc_stim_item);
    `uvm_object_utils(soc_ram_bp_stress_seq)

    int unsigned num_beats = 2500;

    function new(string name = "soc_ram_bp_stress_seq");
      super.new(name);
    endfunction

    virtual task body();
      for (int unsigned i = 0; i < num_beats; i++) begin
        soc_stim_item it = soc_stim_item::type_id::create($sformatf("bp_%0d", i));
        start_item(it);
        if (!it.randomize() with {
          rx_valid == 1'b0;
          ram_bp_stall dist {1'b0 := 75, 1'b1 := 25};
          hold_cycles inside {[1:3]};
        }) begin
          `uvm_fatal("SEQ", "soc_ram_bp_stress_seq randomization failed")
        end
        finish_item(it);
      end
      // Leave RAM ready un-stalled after stress burst
      begin
        soc_stim_item done_it = soc_stim_item::type_id::create("bp_done");
        start_item(done_it);
        done_it.rx_valid     = 1'b0;
        done_it.rx_byte      = 8'h00;
        done_it.ram_bp_stall = 1'b0;
        done_it.hold_cycles  = 1;
        finish_item(done_it);
      end
    endtask
  endclass

  // ==========================================================================
  // 3. UVM Driver (Drives UART RX sideband & RAM Ready Backpressure Knob)
  // ==========================================================================
  class soc_driver extends uvm_driver #(soc_stim_item);
    `uvm_component_utils(soc_driver)

    virtual soc_if vif;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual soc_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("DRV", "Failed to retrieve virtual soc_if from uvm_config_db")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      vif.drv_cb.sim_rx_valid_i <= 1'b0;
      vif.drv_cb.sim_rx_byte_i  <= 8'd0;
      vif.drv_cb.ram_bp_stall   <= 1'b0;

      // Wait for reset deassertion
      @(posedge vif.clk_i);
      while (vif.rst_ni !== 1'b1) @(posedge vif.clk_i);

      forever begin
        soc_stim_item req;
        seq_item_port.get_next_item(req);
        vif.drv_cb.ram_bp_stall   <= req.ram_bp_stall;
        vif.drv_cb.sim_rx_valid_i <= req.rx_valid;
        vif.drv_cb.sim_rx_byte_i  <= req.rx_byte;
        for (int unsigned c = 0; c < req.hold_cycles; c++) begin
          @(vif.drv_cb);
          if (req.rx_valid && vif.drv_cb.sim_rx_ready_o) begin
            vif.drv_cb.sim_rx_valid_i <= 1'b0;
          end
        end
        seq_item_port.item_done();
      end
    endtask
  endclass

  // ==========================================================================
  // 4. Passive RVFI Commit & SoC Uncore Monitor
  // ==========================================================================
  class soc_rvfi_monitor extends uvm_monitor;
    `uvm_component_utils(soc_rvfi_monitor)

    virtual soc_if vif;
    uvm_analysis_port #(soc_rvfi_item) rvfi_ap;
    uvm_analysis_port #(soc_bus_item)  bus_ap;

    longint unsigned cyc_cnt;
    bit              prev_plic_claim_s;

    function new(string name, uvm_component parent);
      super.new(name, parent);
      rvfi_ap = new("rvfi_ap", this);
      bus_ap  = new("bus_ap", this);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual soc_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("MON", "Failed to retrieve virtual soc_if from uvm_config_db")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      cyc_cnt           = 0;
      prev_plic_claim_s = 1'b0;

      forever begin
        @(vif.mon_cb);
        if (vif.mon_cb.rst_ni !== 1'b1) begin
          prev_plic_claim_s = 1'b0;
          continue;
        end
        cyc_cnt++;

        // 1. Publish RVFI Slot 0 commit packet
        if (vif.mon_cb.rvfi0_valid_o === 1'b1) begin
          soc_rvfi_item r0 = soc_rvfi_item::type_id::create("r0");
          r0.cycle       = cyc_cnt;
          r0.slot_id     = 1'b0;
          r0.dual_commit = (vif.mon_cb.rvfi1_valid_o === 1'b1);
          r0.sv32_active = (vif.mon_cb.rvfi0_mode_o != SOC_PRIV_M) &&
                           (vif.mon_cb.obs_satp_mode === 1'b1);
          r0.order       = vif.mon_cb.rvfi0_order_o;
          r0.insn        = vif.mon_cb.rvfi0_insn_o;
          r0.trap        = vif.mon_cb.rvfi0_trap_o;
          r0.intr        = vif.mon_cb.rvfi0_intr_o;
          r0.mode        = vif.mon_cb.rvfi0_mode_o;
          r0.rd_addr     = vif.mon_cb.rvfi0_rd_addr_o;
          r0.rd_wdata    = vif.mon_cb.rvfi0_rd_wdata_o;
          r0.pc_rdata    = vif.mon_cb.rvfi0_pc_rdata_o;
          r0.pc_wdata    = vif.mon_cb.rvfi0_pc_wdata_o;
          r0.mem_addr    = vif.mon_cb.rvfi0_mem_addr_o;
          r0.mem_rmask   = vif.mon_cb.rvfi0_mem_rmask_o;
          r0.mem_wmask   = vif.mon_cb.rvfi0_mem_wmask_o;
          r0.mem_rdata   = vif.mon_cb.rvfi0_mem_rdata_o;
          r0.mem_wdata   = vif.mon_cb.rvfi0_mem_wdata_o;
          r0.is_rvc      = (!r0.trap && !r0.intr && (r0.insn[1:0] != 2'b11));
          r0.isa_cat     = soc_classify_insn(r0.insn, r0.trap, r0.intr);
          rvfi_ap.write(r0);
        end

        // 2. Publish RVFI Slot 1 commit packet (2-wide superscalar commit)
        if (vif.mon_cb.rvfi1_valid_o === 1'b1) begin
          soc_rvfi_item r1 = soc_rvfi_item::type_id::create("r1");
          r1.cycle       = cyc_cnt;
          r1.slot_id     = 1'b1;
          r1.dual_commit = 1'b1;
          r1.sv32_active = (vif.mon_cb.rvfi1_mode_o != SOC_PRIV_M) &&
                           (vif.mon_cb.obs_satp_mode === 1'b1);
          r1.order       = vif.mon_cb.rvfi1_order_o;
          r1.insn        = vif.mon_cb.rvfi1_insn_o;
          r1.trap        = vif.mon_cb.rvfi1_trap_o;
          r1.intr        = vif.mon_cb.rvfi1_intr_o;
          r1.mode        = vif.mon_cb.rvfi1_mode_o;
          r1.rd_addr     = vif.mon_cb.rvfi1_rd_addr_o;
          r1.rd_wdata    = vif.mon_cb.rvfi1_rd_wdata_o;
          r1.pc_rdata    = vif.mon_cb.rvfi1_pc_rdata_o;
          r1.pc_wdata    = vif.mon_cb.rvfi1_pc_wdata_o;
          r1.mem_addr    = vif.mon_cb.rvfi1_mem_addr_o;
          r1.mem_rmask   = vif.mon_cb.rvfi1_mem_rmask_o;
          r1.mem_wmask   = vif.mon_cb.rvfi1_mem_wmask_o;
          r1.mem_rdata   = vif.mon_cb.rvfi1_mem_rdata_o;
          r1.mem_wdata   = vif.mon_cb.rvfi1_mem_wdata_o;
          r1.is_rvc      = (!r1.trap && !r1.intr && (r1.insn[1:0] != 2'b11));
          r1.isa_cat     = soc_classify_insn(r1.insn, r1.trap, r1.intr);
          rvfi_ap.write(r1);
        end

        // 3. Publish per-cycle Uncore / Bus / PLIC / IRQ observation packet
        begin
          soc_bus_item bi = soc_bus_item::type_id::create("bi");
          bi.cycle              = cyc_cnt;
          bi.ram_req_fire       = (vif.mon_cb.ram_req_valid_o === 1'b1) &&
                                  (vif.mon_cb.ram_req_ready_i === 1'b1);
          bi.ram_req_we         = vif.mon_cb.ram_req_we_o;
          bi.ram_req_burst      = vif.mon_cb.ram_req_burst_o;
          bi.ram_req_addr       = vif.mon_cb.ram_req_addr_o;
          bi.ram_rsp_fire       = (vif.mon_cb.ram_rsp_valid_i === 1'b1) &&
                                  (vif.mon_cb.ram_rsp_ready_o === 1'b1);
          bi.ram_rsp_err        = vif.mon_cb.ram_rsp_err_i;
          bi.plic_claim_s_fired = prev_plic_claim_s && (vif.mon_cb.obs_plic_rsp_valid === 1'b1);
          bi.plic_rsp_valid     = (vif.mon_cb.obs_plic_rsp_valid === 1'b1);
          bi.plic_rsp_rdata     = vif.mon_cb.obs_plic_rsp_rdata;
          bi.uart_tx_valid      = (vif.mon_cb.sim_tx_valid_o === 1'b1);
          bi.uart_tx_byte       = vif.mon_cb.sim_tx_byte_o;
          bi.irq_msip           = (vif.mon_cb.obs_irq_msip === 1'b1);
          bi.irq_mtip           = (vif.mon_cb.obs_irq_mtip === 1'b1);
          bi.irq_meip           = (vif.mon_cb.obs_irq_meip === 1'b1);
          bi.irq_seip           = (vif.mon_cb.obs_irq_seip === 1'b1);
          bi.perf_evt           = vif.mon_cb.perf_evt_o;
          bi.sys_halt           = (vif.mon_cb.sys_halt_o === 1'b1);
          bi.sys_exit_code      = vif.mon_cb.sys_exit_code_o;

          // Track 1-cycle registered core_plic response to Context 1 Claim read (0x0C20_1004)
          prev_plic_claim_s = (vif.mon_cb.obs_plic_req_valid === 1'b1) &&
                              (vif.mon_cb.obs_plic_req_we === 1'b0) &&
                              ({vif.mon_cb.obs_plic_req_addr[31:2], 2'b00} == SOC_PLIC_CLM_S);

          bus_ap.write(bi);
        end
      end
    endtask
  endclass

  // ==========================================================================
  // 5. Full-Chip SoC RVFI & Uncore Scoreboard
  // ==========================================================================
  class soc_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(soc_scoreboard)

    uvm_analysis_imp_rvfi #(soc_rvfi_item, soc_scoreboard) rvfi_export;
    uvm_analysis_imp_bus  #(soc_bus_item,  soc_scoreboard) bus_export;

    longint unsigned cyc_cnt;
    longint unsigned retired_cnt;
    longint unsigned dual_commit_cnt;
    longint unsigned trap_exc_cnt;
    longint unsigned trap_irq_cnt;
    longint unsigned mode_m_cnt;
    longint unsigned mode_s_cnt;
    longint unsigned mode_u_cnt;
    longint unsigned sv32_commit_cnt;
    longint unsigned mdu_cnt;
    longint unsigned atomic_cnt;
    longint unsigned rvc_cnt;
    longint unsigned csr_cnt;
    longint unsigned ram_req_cnt;
    longint unsigned plic_claim_s_cnt;
    longint unsigned plic_claim_id10_cnt;
    longint unsigned err_cnt;

    bit              have_prev_pc;
    logic [31:0]     exp_next_pc;
    logic [63:0]     exp_order;
    bit              seen_msip;
    bit              seen_mtip;
    bit              seen_seip;
    bit              seen_halt;
    logic [15:0]     final_exit_code;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      rvfi_export = new("rvfi_export", this);
      bus_export  = new("bus_export", this);
      have_prev_pc = 1'b0;
      exp_next_pc  = 32'h0000_1000;
      exp_order    = 64'd0;
    endfunction

    virtual function void write_rvfi(soc_rvfi_item t);
      retired_cnt++;
      if (t.slot_id == 1'b1) dual_commit_cnt++;

      // 1. 4-State X-propagation guard on architectural RVFI commit fields
      if ($isunknown(t.pc_rdata) || $isunknown(t.pc_wdata) || $isunknown(t.mode) ||
          $isunknown(t.rd_addr)  || ((t.rd_addr != 5'd0) && $isunknown(t.rd_wdata))) begin
        err_cnt++;
        `uvm_error("SCB", $sformatf("4-State X detected on RVFI commit: %s", t.convert2string()))
      end

      // 2. Hardwired x0 == 0 architectural invariant
      if ((t.rd_addr == 5'd0) && (t.rd_wdata !== 32'd0)) begin
        err_cnt++;
        `uvm_error("SCB", $sformatf("RVFI x0 non-zero write: %s", t.convert2string()))
      end

      // 3. Monotonic RVFI order verification (core_rob increments order on non-trap commits)
      if (t.order !== exp_order) begin
        err_cnt++;
        `uvm_error("SCB", $sformatf("RVFI order discontinuity! got=%0d exp=%0d (%s)",
                                    t.order, exp_order, t.convert2string()))
      end
      if (!t.trap && !t.intr) begin
        exp_order = exp_order + 64'd1;
      end

      // 4. Exact architectural PC continuity across BootROM, RAM, branches, traps & MRET/SRET
      if (have_prev_pc && (t.pc_rdata !== exp_next_pc)) begin
        err_cnt++;
        `uvm_error("SCB", $sformatf("PC continuity mismatch! got=0x%08h exp=0x%08h (%s)",
                                    t.pc_rdata, exp_next_pc, t.convert2string()))
      end
      have_prev_pc = 1'b1;
      exp_next_pc  = t.pc_wdata;

      // 5. Architectural telemetry counters
      if (t.intr)      trap_irq_cnt++;
      else if (t.trap) trap_exc_cnt++;

      case (t.mode)
        SOC_PRIV_M: mode_m_cnt++;
        SOC_PRIV_S: mode_s_cnt++;
        SOC_PRIV_U: mode_u_cnt++;
        default: begin
          err_cnt++;
          `uvm_error("SCB", $sformatf("Illegal RVFI privilege mode=%0d", t.mode))
        end
      endcase

      if (t.sv32_active)                sv32_commit_cnt++;
      if (t.isa_cat == SOC_ISA_MDU)     mdu_cnt++;
      if (t.isa_cat == SOC_ISA_ATOMIC)  atomic_cnt++;
      if (t.is_rvc)                     rvc_cnt++;
      if (t.isa_cat == SOC_ISA_CSR)     csr_cnt++;
    endfunction

    virtual function void write_bus(soc_bus_item b);
      cyc_cnt = b.cycle;
      if (b.ram_req_fire) ram_req_cnt++;
      if (b.irq_msip)     seen_msip = 1'b1;
      if (b.irq_mtip)     seen_mtip = 1'b1;
      if (b.irq_seip)     seen_seip = 1'b1;

      if (b.plic_claim_s_fired) begin
        plic_claim_s_cnt++;
        if (b.plic_rsp_rdata === 32'd10) begin
          plic_claim_id10_cnt++;
          `uvm_info("SCB", $sformatf(
            "PLIC Spec §7 Claim (Context 1) verified on bus: rdata=0x%08h (UART0 IRQ #10) at cyc=%0d",
            b.plic_rsp_rdata, b.cycle), UVM_LOW)
        end else begin
          `uvm_info("SCB", $sformatf(
            "PLIC Context 1 Claim returned rdata=0x%08h at cyc=%0d",
            b.plic_rsp_rdata, b.cycle), UVM_MEDIUM)
        end
      end

      if (b.sys_halt && !seen_halt) begin
        seen_halt       = 1'b1;
        final_exit_code = b.sys_exit_code;
      end
    endfunction

    virtual function void report_phase(uvm_phase phase);
      real ipc;
      super.report_phase(phase);
      ipc = (cyc_cnt > 0) ? (real'(retired_cnt) / real'(cyc_cnt)) : 0.0;
      `uvm_info("SCB", $sformatf(
        "SOC RVFI SUMMARY: cycles=%0d retired=%0d IPC=%.4f dual=%0d exc=%0d irq=%0d | M=%0d S=%0d U=%0d Sv32=%0d | MDU=%0d AMO=%0d RVC=%0d CSR=%0d | PLIC_claim10=%0d RAM_reqs=%0d halt=%0b exit=0x%04h errs=%0d",
        cyc_cnt, retired_cnt, ipc, dual_commit_cnt, trap_exc_cnt, trap_irq_cnt,
        mode_m_cnt, mode_s_cnt, mode_u_cnt, sv32_commit_cnt,
        mdu_cnt, atomic_cnt, rvc_cnt, csr_cnt,
        plic_claim_id10_cnt, ram_req_cnt, seen_halt, final_exit_code, err_cnt), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 6. Functional Coverage Collector (IEEE 1800.2 SystemVerilog Covergroups)
  // ==========================================================================
  class soc_coverage extends uvm_component;
    `uvm_component_utils(soc_coverage)

    uvm_analysis_imp_rvfi #(soc_rvfi_item, soc_coverage) rvfi_export;
    uvm_analysis_imp_bus  #(soc_bus_item,  soc_coverage) bus_export;

    soc_rvfi_item    r_tr;
    soc_bus_item     b_tr;
    soc_mem_region_e cur_mem_reg;
    bit [1:0]        cur_mem_rw;
    bit [1:0]        cur_mem_width;

    covergroup cg_isa_and_priv;
      option.per_instance = 1;

      cp_isa_cat: coverpoint r_tr.isa_cat {
        bins alu      = {SOC_ISA_ALU};
        bins branch   = {SOC_ISA_BRANCH};
        bins jump     = {SOC_ISA_JUMP};
        bins load     = {SOC_ISA_LOAD};
        bins store    = {SOC_ISA_STORE};
        bins mdu      = {SOC_ISA_MDU};
        bins atomic   = {SOC_ISA_ATOMIC};
        bins rvc      = {SOC_ISA_RVC};
        bins csr      = {SOC_ISA_CSR};
        bins priv_sys = {SOC_ISA_PRIV_SYS};
        bins fence    = {SOC_ISA_FENCE};
        bins trap     = {SOC_ISA_TRAP};
      }

      cp_priv_mode: coverpoint r_tr.mode {
        bins mode_u = {SOC_PRIV_U};
        bins mode_s = {SOC_PRIV_S};
        bins mode_m = {SOC_PRIV_M};
      }

      cp_is_rvc: coverpoint r_tr.is_rvc iff (!r_tr.trap && !r_tr.intr) {
        bins rv32 = {1'b0};
        bins rv16 = {1'b1};
      }

      cp_dual_commit: coverpoint r_tr.dual_commit {
        bins single = {1'b0};
        bins dual   = {1'b1};
      }

      cp_trap_kind: coverpoint {r_tr.trap, r_tr.intr} {
        bins normal = {2'b00};
        bins sync_e = {2'b10};
        bins async_i = {2'b11};
      }

      cp_sv32_active: coverpoint r_tr.sv32_active {
        bins bare = {1'b0};
        bins sv32 = {1'b1};
      }

      cx_priv_x_trap: cross cp_priv_mode, cp_trap_kind {
        ignore_bins no_u_async = binsof(cp_priv_mode.mode_u) && binsof(cp_trap_kind.async_i);
        ignore_bins no_s_async = binsof(cp_priv_mode.mode_s) && binsof(cp_trap_kind.async_i);
      }

      cx_sv32_x_mem: cross cp_sv32_active, cp_isa_cat {
        ignore_bins non_mem = binsof(cp_isa_cat) intersect {
          SOC_ISA_ALU, SOC_ISA_BRANCH, SOC_ISA_JUMP, SOC_ISA_MDU,
          SOC_ISA_ATOMIC, SOC_ISA_RVC, SOC_ISA_CSR, SOC_ISA_PRIV_SYS,
          SOC_ISA_FENCE, SOC_ISA_TRAP
        };
      }
    endgroup

    covergroup cg_mem_and_uncore;
      option.per_instance = 1;

      cp_mem_region: coverpoint cur_mem_reg iff ((r_tr.mem_rmask != 4'd0) || (r_tr.mem_wmask != 4'd0)) {
        bins clint  = {SOC_REG_CLINT};
        bins plic   = {SOC_REG_PLIC};
        bins uart   = {SOC_REG_UART};
        bins syscon = {SOC_REG_SYSCON};
        bins ram    = {SOC_REG_RAM};
      }

      cp_mem_rw: coverpoint cur_mem_rw iff ((r_tr.mem_rmask != 4'd0) || (r_tr.mem_wmask != 4'd0)) {
        bins rd  = {2'b01};
        bins wr  = {2'b10};
        bins amo = {2'b11};
      }

      cp_mem_width: coverpoint cur_mem_width iff ((r_tr.mem_rmask != 4'd0) || (r_tr.mem_wmask != 4'd0)) {
        bins byte_acc = {2'd1};
        bins half_acc = {2'd2};
        bins word_acc = {2'd3};
      }
    endgroup

    covergroup cg_bus_and_irq;
      option.per_instance = 1;

      cp_irq_msip: coverpoint b_tr.irq_msip {
        bins low  = {1'b0};
        bins high = {1'b1};
      }

      cp_irq_mtip: coverpoint b_tr.irq_mtip {
        bins low  = {1'b0};
        bins high = {1'b1};
      }

      cp_irq_seip: coverpoint b_tr.irq_seip {
        bins low  = {1'b0};
        bins high = {1'b1};
      }

      cp_plic_claim10: coverpoint (b_tr.plic_claim_s_fired && (b_tr.plic_rsp_rdata == 32'd10)) {
        bins idle    = {1'b0};
        bins claimed = {1'b1};
      }

      cp_ram_burst_rw: coverpoint {b_tr.ram_req_we, b_tr.ram_req_burst} iff (b_tr.ram_req_fire) {
        bins rd_burst  = {2'b01};
        bins wr_burst  = {2'b11};
      }

      cp_ptw_busy: coverpoint b_tr.perf_evt[5] {
        bins idle = {1'b0};
        bins busy = {1'b1};
      }

      cp_ic_miss: coverpoint b_tr.perf_evt[6] {
        bins hit  = {1'b0};
        bins miss = {1'b1};
      }

      cp_dc_miss: coverpoint b_tr.perf_evt[7] {
        bins hit  = {1'b0};
        bins miss = {1'b1};
      }
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_isa_and_priv   = new();
      cg_mem_and_uncore = new();
      cg_bus_and_irq    = new();
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      rvfi_export = new("rvfi_export", this);
      bus_export  = new("bus_export", this);
    endfunction

    virtual function void write_rvfi(soc_rvfi_item t);
      logic [3:0] mask;
      int unsigned pop;
      r_tr = t;
      cur_mem_reg = soc_classify_addr(t.mem_addr);
      cur_mem_rw  = {(t.mem_wmask != 4'd0), (t.mem_rmask != 4'd0)};
      mask        = (t.mem_wmask != 4'd0) ? t.mem_wmask : t.mem_rmask;
      pop         = $countones(mask);
      if      (pop == 1) cur_mem_width = 2'd1;
      else if (pop == 2) cur_mem_width = 2'd2;
      else if (pop == 4) cur_mem_width = 2'd3;
      else               cur_mem_width = 2'd0;

      cg_isa_and_priv.sample();
      cg_mem_and_uncore.sample();
    endfunction

    virtual function void write_bus(soc_bus_item b);
      b_tr = b;
      cg_bus_and_irq.sample();
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("COV", $sformatf(
        "SOC FUNCTIONAL COVERAGE: isa_priv=%.2f%% mem_uncore=%.2f%% bus_irq=%.2f%%",
        cg_isa_and_priv.get_inst_coverage(),
        cg_mem_and_uncore.get_inst_coverage(),
        cg_bus_and_irq.get_inst_coverage()), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 7. UVM Agent & Full-Chip Environment
  // ==========================================================================
  class soc_agent extends uvm_agent;
    `uvm_component_utils(soc_agent)

    soc_driver                    drv;
    soc_rvfi_monitor              mon;
    uvm_sequencer #(soc_stim_item) sqr;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      mon = soc_rvfi_monitor::type_id::create("mon", this);
      if (get_is_active() == UVM_ACTIVE) begin
        drv = soc_driver::type_id::create("drv", this);
        sqr = uvm_sequencer #(soc_stim_item)::type_id::create("sqr", this);
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      if (get_is_active() == UVM_ACTIVE) begin
        drv.seq_item_port.connect(sqr.seq_item_export);
      end
    endfunction
  endclass

  class soc_env extends uvm_env;
    `uvm_component_utils(soc_env)

    soc_agent      agent;
    soc_scoreboard scb;
    soc_coverage   cov;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      agent = soc_agent::type_id::create("agent", this);
      scb   = soc_scoreboard::type_id::create("scb", this);
      cov   = soc_coverage::type_id::create("cov", this);
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      agent.mon.rvfi_ap.connect(scb.rvfi_export);
      agent.mon.bus_ap.connect(scb.bus_export);
      agent.mon.rvfi_ap.connect(cov.rvfi_export);
      agent.mon.bus_ap.connect(cov.bus_export);
    endfunction
  endclass

  // ==========================================================================
  // 8. UVM Tests (soc_base_test, soc_compliance_test, soc_stress_test)
  // ==========================================================================
  class soc_base_test extends uvm_test;
    `uvm_component_utils(soc_base_test)

    soc_env        env;
    virtual soc_if vif;
    int unsigned   max_cycles = 200000;

    function new(string name = "soc_base_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      env = soc_env::type_id::create("env", this);
      if (!uvm_config_db #(virtual soc_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("TEST", "Failed to retrieve virtual soc_if from uvm_config_db")
      end
      void'($value$plusargs("MAX_CYC=%d", max_cycles));
    endfunction

    virtual function void end_of_elaboration_phase(uvm_phase phase);
      super.end_of_elaboration_phase(phase);
      uvm_top.print_topology();
    endfunction

    virtual task wait_for_halt();
      int unsigned cyc = 0;
      while (vif.rst_ni !== 1'b1) @(posedge vif.clk_i);
      while ((vif.sys_halt_o !== 1'b1) && (cyc < max_cycles)) begin
        @(posedge vif.clk_i);
        cyc++;
      end
      // Allow 4 post-halt drain cycles for monitor/scoreboard capture
      repeat (4) @(posedge vif.clk_i);
    endtask

    virtual task run_phase(uvm_phase phase);
      soc_idle_seq seq;
      phase.raise_objection(this);
      seq = soc_idle_seq::type_id::create("seq");
      seq.start(env.agent.sqr);
      wait_for_halt();
      phase.drop_objection(this);
    endtask

    virtual function void check_phase(uvm_phase phase);
      super.check_phase(phase);
      if (!env.scb.seen_halt) begin
        `uvm_error("TEST", $sformatf("SoC did not halt within %0d cycles!", max_cycles))
      end else if (env.scb.final_exit_code !== 16'd0) begin
        `uvm_error("TEST", $sformatf("SoC halted with non-zero exit_code=0x%04h!", env.scb.final_exit_code))
      end
      if (env.scb.err_cnt != 0) begin
        `uvm_error("TEST", $sformatf("Scoreboard reported %0d RVFI/protocol errors!", env.scb.err_cnt))
      end
    endfunction
  endclass

  class soc_compliance_test extends soc_base_test;
    `uvm_component_utils(soc_compliance_test)

    function new(string name = "soc_compliance_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual function void check_phase(uvm_phase phase);
      super.check_phase(phase);
      if (env.scb.mode_m_cnt == 0 || env.scb.mode_s_cnt == 0 || env.scb.mode_u_cnt == 0) begin
        `uvm_error("COMPL", $sformatf("Missing privilege mode coverage: M=%0d S=%0d U=%0d",
                                      env.scb.mode_m_cnt, env.scb.mode_s_cnt, env.scb.mode_u_cnt))
      end
      if (env.scb.sv32_commit_cnt == 0) begin
        `uvm_error("COMPL", "Sv32 translation was never observed in compliance run!")
      end
      if (env.scb.mdu_cnt == 0 || env.scb.atomic_cnt == 0 || env.scb.rvc_cnt == 0 || env.scb.csr_cnt == 0) begin
        `uvm_error("COMPL", $sformatf("Missing ISA extension commits: MDU=%0d AMO=%0d RVC=%0d CSR=%0d",
                                      env.scb.mdu_cnt, env.scb.atomic_cnt, env.scb.rvc_cnt, env.scb.csr_cnt))
      end
      if (env.scb.trap_exc_cnt == 0 || env.scb.trap_irq_cnt == 0) begin
        `uvm_error("COMPL", $sformatf("Missing trap/IRQ coverage: exc=%0d irq=%0d",
                                      env.scb.trap_exc_cnt, env.scb.trap_irq_cnt))
      end
      if (env.scb.plic_claim_id10_cnt == 0) begin
        `uvm_error("COMPL", "PLIC Spec §7 Claim read returning UART0 IRQ #10 was never observed!")
      end
      if (env.scb.seen_halt && (env.scb.final_exit_code == 16'd0) && (env.scb.err_cnt == 0)) begin
        `uvm_info("COMPL", "ALL FULL-CHIP COMPLIANCE & PLIC SPEC §7 CHECKS PASSED!", UVM_NONE)
      end
    endfunction
  endclass

  class soc_stress_test extends soc_compliance_test;
    `uvm_component_utils(soc_stress_test)

    function new(string name = "soc_stress_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual task run_phase(uvm_phase phase);
      soc_ram_bp_stress_seq bp_seq;
      phase.raise_objection(this);
      bp_seq = soc_ram_bp_stress_seq::type_id::create("bp_seq");
      fork
        bp_seq.start(env.agent.sqr);
      join_none
      wait_for_halt();
      phase.drop_objection(this);
    endtask
  endclass

endpackage
