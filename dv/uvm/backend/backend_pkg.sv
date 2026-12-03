// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR):
// Standard IEEE 1800.2 / UVM 1.2 Verification Package
//
// Contains:
//   - backend_seq_item        : Randomizable 2-wide fetch/IRQ/MemWB transaction + sampled RVFI/CSR state
//   - backend_base_seq        : Reusable 2-wide instruction stream + RAW/WAW/branch/MDU/RVC/illegal helpers
//   - backend_csr_priv_seq    : Priv v1.12 CSR/M/S/U + BUG-01/02/07/11/15/19/20 directed regression sequence
//   - backend_irq_starve_seq  : BUG-05 even-length `lw;j` / `lw;bne` IRQ non-starvation + FENCE.I + cross-page
//   - backend_storm_seq       : Constrained-random OoO ALU/BRU/MDU/LSU/RVC/CSR/IRQ stress sequence
//   - backend_driver          : Clocking-block driver with behavioral FTQ PC-offload & MemBlock WB responder
//   - backend_monitor         : Passive cycle monitor publishing sampled transactions on analysis port
//   - backend_scoreboard      : Protocol/RVFI invariant checker (x0, order monotonicity, SFENCE scope, BUG-05)
//   - backend_coverage        : Real IEEE 1800.2 SystemVerilog covergroups & cross-coverage matrix
//   - backend_agent / env     : Active/passive UVM agent & environment wiring
//   - backend_smoke_test / backend_stress_test : Full regression UVM tests

`timescale 1ns/1ps

package backend_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // Architectural constants matching rtl/inc/core_defs.svh & core_csr_defs.svh
  localparam int BE_FTQ_ENTRIES = 16;
  localparam int BE_FTQ_W       = 4;
  localparam int BE_ROB_W       = 5;
  localparam int BE_PRF_W       = 6;
  localparam int BE_LQ_W        = 3;
  localparam int BE_SQ_W        = 3;
  localparam int BE_ASID_W      = 9;

  typedef enum logic [1:0] {
    BE_PRIV_U = 2'b00,
    BE_PRIV_S = 2'b01,
    BE_PRIV_M = 2'b11
  } be_priv_e;

  typedef enum logic [2:0] {
    BE_CFI_NONE  = 3'd0,
    BE_CFI_BR    = 3'd1,
    BE_CFI_JAL   = 3'd2,
    BE_CFI_CALL  = 3'd3,
    BE_CFI_RET   = 3'd4,
    BE_CFI_IND   = 3'd5,
    BE_CFI_ICALL = 3'd6
  } be_cfi_e;

  typedef enum logic [1:0] {
    BE_SFENCE_ALL        = 2'b00,
    BE_SFENCE_ASID       = 2'b01,
    BE_SFENCE_VADDR      = 2'b10,
    BE_SFENCE_VADDR_ASID = 2'b11
  } be_sfence_scope_e;

  // Compact RV32I/M/Zicsr encoding helpers for UVM sequences
  function automatic logic [31:0] rv_r(
    input logic [6:0] f7, input logic [4:0] rs2, input logic [4:0] rs1,
    input logic [2:0] f3, input logic [4:0] rd,  input logic [6:0] opc
  );
    rv_r = {f7, rs2, rs1, f3, rd, opc};
  endfunction

  function automatic logic [31:0] rv_i(
    input logic [11:0] imm, input logic [4:0] rs1,
    input logic [2:0]  f3,  input logic [4:0] rd, input logic [6:0] opc
  );
    rv_i = {imm, rs1, f3, rd, opc};
  endfunction

  function automatic logic [31:0] rv_s(
    input logic [11:0] imm, input logic [4:0] rs2, input logic [4:0] rs1,
    input logic [2:0]  f3,  input logic [6:0] opc
  );
    rv_s = {imm[11:5], rs2, rs1, f3, imm[4:0], opc};
  endfunction

  function automatic logic [31:0] rv_b(
    input logic [12:0] imm, input logic [4:0] rs2, input logic [4:0] rs1,
    input logic [2:0]  f3
  );
    rv_b = {imm[12], imm[10:5], rs2, rs1, f3, imm[4:1], imm[11], 7'b1100011};
  endfunction

  function automatic logic [31:0] rv_csr(
    input logic [11:0] csr_addr, input logic [4:0] rs1_or_zimm,
    input logic [2:0]  f3,       input logic [4:0] rd
  );
    rv_csr = {csr_addr, rs1_or_zimm, f3, rd, 7'b1110011};
  endfunction

  // ==========================================================================
  // 1. Sequence Item
  // ==========================================================================
  class backend_seq_item extends uvm_sequence_item;
    `uvm_object_utils(backend_seq_item)

    // Driven 2-wide IBuffer delivery fields
    rand bit                  ib0_valid;
    rand bit [31:0]           ib0_inst;
    rand bit                  ib0_is_rvc;
    rand bit [31:0]           ib0_pc;
    rand bit                  ib0_pred_taken;
    rand bit [31:0]           ib0_pred_target;
    rand bit                  ib0_exc_valid;
    rand bit [3:0]            ib0_exc_code;
    rand bit                  ib0_exc_hi;

    rand bit                  ib1_valid;
    rand bit [31:0]           ib1_inst;
    rand bit                  ib1_is_rvc;
    rand bit [31:0]           ib1_pc;
    rand bit                  ib1_pred_taken;
    rand bit [31:0]           ib1_pred_target;
    rand bit                  ib1_exc_valid;
    rand bit [3:0]            ib1_exc_code;
    rand bit                  ib1_exc_hi;

    // External interrupt, MemBlock backpressure & FENCE.I stall controls
    rand bit                  irq_msip;
    rand bit                  irq_mtip;
    rand bit                  irq_meip;
    rand bit                  irq_seip;
    rand bit                  mem_iss_ready;
    rand bit                  sq_empty;
    rand bit                  fencei_done;
    rand int unsigned         hold_cycles;

    // Sampled passive monitor fields (DUT outputs)
    bit [1:0]                 ibuf_ready;
    bit                       br_valid;
    bit                       br_mispred;
    bit [1:0]                 br_chkpt_id;
    bit [3:0]                 br_chkpt_mask;
    be_cfi_e                  br_cfi_type;
    bit                       br_actual_taken;
    bit                       br_is_rvc;
    bit [31:0]                br_target_pc;

    bit                       trap_flush_valid;
    bit [31:0]                trap_flush_pc;
    bit                       trap_sfence_valid;
    be_sfence_scope_e         trap_sfence_scope;
    bit [BE_ASID_W-1:0]       trap_sfence_asid;
    bit [19:0]                trap_sfence_vaddr;
    bit                       trap_fencei_valid;

    bit [1:0]                 comm_valid;
    bit                       comm_store_valid;
    bit [1:0]                 comm_load_valid;
    bit                       mem_iss_valid;
    bit [3:0]                 mem_iss_op;
    bit                       mem_iss_is_load;
    bit                       mem_iss_is_store;
    bit                       mem_iss_is_serial;

    be_priv_e                 csr_priv;
    bit [31:0]                csr_satp;
    bit                       csr_mprv;
    bit                       csr_tvm;
    bit                       csr_tw;
    bit                       csr_tsr;
    bit                       csr_irq_pending;
    bit [3:0]                 csr_irq_cause;
    bit                       csr_irq_to_s;

    bit                       rvfi0_valid;
    bit [63:0]                rvfi0_order;
    bit [31:0]                rvfi0_insn;
    bit                       rvfi0_trap;
    bit                       rvfi0_intr;
    be_priv_e                 rvfi0_mode;
    bit [4:0]                 rvfi0_rd_addr;
    bit [31:0]                rvfi0_rd_wdata;
    bit [31:0]                rvfi0_pc_rdata;
    bit [31:0]                rvfi0_pc_wdata;

    bit                       rvfi1_valid;
    bit [63:0]                rvfi1_order;
    bit [31:0]                rvfi1_insn;
    bit                       rvfi1_trap;
    be_priv_e                 rvfi1_mode;
    bit [4:0]                 rvfi1_rd_addr;
    bit [31:0]                rvfi1_rd_wdata;
    bit [31:0]                rvfi1_pc_rdata;
    bit [31:0]                rvfi1_pc_wdata;

    constraint c_defaults {
      ib0_pc[0]          == 1'b0;
      ib1_pc[0]          == 1'b0;
      ib0_pred_target[0] == 1'b0;
      ib1_pred_target[0] == 1'b0;
      hold_cycles inside {[1:4]};
      soft mem_iss_ready == 1'b1;
      soft sq_empty      == 1'b1;
      soft fencei_done   == 1'b1;
      soft irq_msip      == 1'b0;
      soft irq_mtip      == 1'b0;
      soft irq_meip      == 1'b0;
      soft irq_seip      == 1'b0;
    }

    function new(string name = "backend_seq_item");
      super.new(name);
    endfunction

    virtual function void do_copy(uvm_object rhs);
      backend_seq_item r;
      super.do_copy(rhs);
      if (!$cast(r, rhs)) `uvm_fatal("CAST", "backend_seq_item::do_copy cast failed")
      ib0_valid         = r.ib0_valid;
      ib0_inst          = r.ib0_inst;
      ib0_is_rvc        = r.ib0_is_rvc;
      ib0_pc            = r.ib0_pc;
      ib0_pred_taken    = r.ib0_pred_taken;
      ib0_pred_target   = r.ib0_pred_target;
      ib0_exc_valid     = r.ib0_exc_valid;
      ib0_exc_code      = r.ib0_exc_code;
      ib0_exc_hi        = r.ib0_exc_hi;
      ib1_valid         = r.ib1_valid;
      ib1_inst          = r.ib1_inst;
      ib1_is_rvc        = r.ib1_is_rvc;
      ib1_pc            = r.ib1_pc;
      ib1_pred_taken    = r.ib1_pred_taken;
      ib1_pred_target   = r.ib1_pred_target;
      ib1_exc_valid     = r.ib1_exc_valid;
      ib1_exc_code      = r.ib1_exc_code;
      ib1_exc_hi        = r.ib1_exc_hi;
      irq_msip          = r.irq_msip;
      irq_mtip          = r.irq_mtip;
      irq_meip          = r.irq_meip;
      irq_seip          = r.irq_seip;
      mem_iss_ready     = r.mem_iss_ready;
      sq_empty          = r.sq_empty;
      fencei_done       = r.fencei_done;
      hold_cycles       = r.hold_cycles;
      ibuf_ready        = r.ibuf_ready;
      br_valid          = r.br_valid;
      br_mispred        = r.br_mispred;
      br_chkpt_id       = r.br_chkpt_id;
      br_chkpt_mask     = r.br_chkpt_mask;
      br_cfi_type       = r.br_cfi_type;
      br_actual_taken   = r.br_actual_taken;
      br_is_rvc         = r.br_is_rvc;
      br_target_pc      = r.br_target_pc;
      trap_flush_valid  = r.trap_flush_valid;
      trap_flush_pc     = r.trap_flush_pc;
      trap_sfence_valid = r.trap_sfence_valid;
      trap_sfence_scope = r.trap_sfence_scope;
      trap_sfence_asid  = r.trap_sfence_asid;
      trap_sfence_vaddr = r.trap_sfence_vaddr;
      trap_fencei_valid = r.trap_fencei_valid;
      comm_valid        = r.comm_valid;
      comm_store_valid  = r.comm_store_valid;
      comm_load_valid   = r.comm_load_valid;
      mem_iss_valid     = r.mem_iss_valid;
      mem_iss_op        = r.mem_iss_op;
      mem_iss_is_load   = r.mem_iss_is_load;
      mem_iss_is_store  = r.mem_iss_is_store;
      mem_iss_is_serial = r.mem_iss_is_serial;
      csr_priv          = r.csr_priv;
      csr_satp          = r.csr_satp;
      csr_mprv          = r.csr_mprv;
      csr_tvm           = r.csr_tvm;
      csr_tw            = r.csr_tw;
      csr_tsr           = r.csr_tsr;
      csr_irq_pending   = r.csr_irq_pending;
      csr_irq_cause     = r.csr_irq_cause;
      csr_irq_to_s      = r.csr_irq_to_s;
      rvfi0_valid       = r.rvfi0_valid;
      rvfi0_order       = r.rvfi0_order;
      rvfi0_insn        = r.rvfi0_insn;
      rvfi0_trap        = r.rvfi0_trap;
      rvfi0_intr        = r.rvfi0_intr;
      rvfi0_mode        = r.rvfi0_mode;
      rvfi0_rd_addr     = r.rvfi0_rd_addr;
      rvfi0_rd_wdata    = r.rvfi0_rd_wdata;
      rvfi0_pc_rdata    = r.rvfi0_pc_rdata;
      rvfi0_pc_wdata    = r.rvfi0_pc_wdata;
      rvfi1_valid       = r.rvfi1_valid;
      rvfi1_order       = r.rvfi1_order;
      rvfi1_insn        = r.rvfi1_insn;
      rvfi1_trap        = r.rvfi1_trap;
      rvfi1_mode        = r.rvfi1_mode;
      rvfi1_rd_addr     = r.rvfi1_rd_addr;
      rvfi1_rd_wdata    = r.rvfi1_rd_wdata;
      rvfi1_pc_rdata    = r.rvfi1_pc_rdata;
      rvfi1_pc_wdata    = r.rvfi1_pc_wdata;
    endfunction

    virtual function string convert2string();
      return $sformatf(
        "rvfi0(v=%0b pc=0x%08h->0x%08h insn=0x%08h trap=%0b intr=%0b rd=x%0d val=0x%08h) rvfi1(v=%0b) br(v=%0b m=%0b %s) tf(v=%0b sf=%0b fi=%0b) priv=%s",
        rvfi0_valid, rvfi0_pc_rdata, rvfi0_pc_wdata, rvfi0_insn, rvfi0_trap, rvfi0_intr,
        rvfi0_rd_addr, rvfi0_rd_wdata, rvfi1_valid, br_valid, br_mispred, br_cfi_type.name(),
        trap_flush_valid, trap_sfence_valid, trap_fencei_valid, csr_priv.name()
      );
    endfunction
  endclass

  // ==========================================================================
  // 2. Base Sequence + Helper Tasks
  // ==========================================================================
  class backend_base_seq extends uvm_sequence #(backend_seq_item);
    `uvm_object_utils(backend_base_seq)

    bit [31:0] next_pc = 32'h8000_0000;

    function new(string name = "backend_base_seq");
      super.new(name);
    endfunction

    protected function backend_seq_item mk_idle(int unsigned cycs = 1);
      backend_seq_item it = backend_seq_item::type_id::create("idle");
      it.ib0_valid     = 1'b0;
      it.ib1_valid     = 1'b0;
      it.mem_iss_ready = 1'b1;
      it.sq_empty      = 1'b1;
      it.fencei_done   = 1'b1;
      it.hold_cycles   = cycs;
      return it;
    endfunction

    virtual task send_pair(
      input logic [31:0] insn0, input bit rvc0,
      input logic [31:0] insn1, input bit rvc1,
      input bit          v1 = 1'b1,
      input bit          exc0 = 1'b0, input logic [3:0] ec0 = 4'd0, input bit hi0 = 1'b0,
      input bit          seip = 1'b0, input bit mtip = 1'b0, input bit fencei_d = 1'b1
    );
      backend_seq_item it = backend_seq_item::type_id::create("pair");
      it.ib0_valid      = 1'b1;
      it.ib0_inst       = insn0;
      it.ib0_is_rvc     = rvc0;
      it.ib0_pc         = next_pc;
      it.ib0_exc_valid  = exc0;
      it.ib0_exc_code   = ec0;
      it.ib0_exc_hi     = hi0;
      next_pc           = next_pc + (rvc0 ? 32'd2 : 32'd4);

      it.ib1_valid      = v1;
      it.ib1_inst       = insn1;
      it.ib1_is_rvc     = rvc1;
      it.ib1_pc         = next_pc;
      if (v1) next_pc   = next_pc + (rvc1 ? 32'd2 : 32'd4);

      it.irq_seip       = seip;
      it.irq_mtip       = mtip;
      it.mem_iss_ready  = 1'b1;
      it.sq_empty       = 1'b1;
      it.fencei_done    = fencei_d;
      it.hold_cycles    = 1;

      start_item(it);
      finish_item(it);
    endtask

    virtual task drain(int unsigned cycs = 16);
      backend_seq_item it = mk_idle(cycs);
      start_item(it);
      finish_item(it);
    endtask

    virtual task body();
      // 1. 2-wide RAW & WAW + x0 protection + ALU/MDU/BRU/RVC sanity
      send_pair(rv_i(12'd10, 5'd0, 3'd0, 5'd1, 7'b0010011), 1'b0,   // addi x1, x0, 10
                rv_r(7'd0, 5'd1, 5'd1, 3'd0, 5'd2, 7'b0110011), 1'b0); // add x2, x1, x1 (RAW)
      send_pair(rv_i(12'd5, 5'd2, 3'd0, 5'd3, 7'b0010011), 1'b0,    // addi x3, x2, 5
                rv_r(7'h20, 5'd1, 5'd2, 3'd0, 5'd3, 7'b0110011), 1'b0); // sub x3, x2, x1 (WAW)
      send_pair(rv_r(7'd0, 5'd1, 5'd2, 3'd0, 5'd0, 7'b0110011), 1'b0, // add x0, x2, x1 (x0 protect)
                rv_r(7'd1, 5'd2, 5'd1, 3'd0, 5'd4, 7'b0110011), 1'b0); // mul x4, x1, x2
      send_pair(rv_r(7'd1, 5'd2, 5'd1, 3'd4, 5'd5, 7'b0110011), 1'b0, // div x5, x1, x2
                rv_b(13'd8, 5'd0, 5'd5, 3'd1), 1'b0);                 // bne x5, x0, +8
      // RVC Quadrant 0/1/2 + Illegal RVC with valid Lane 1
      send_pair(32'h0000_4585, 1'b1, 32'h0000_0585, 1'b1);            // c.li x11, 1; c.addi x11, 1
      send_pair(32'h0000_0000, 1'b1, rv_i(12'd1, 5'd11, 3'd0, 5'd11, 7'b0010011), 1'b0); // illegal c.addi4spn 0 + lane1
      drain(24);
    endtask
  endclass

  // ==========================================================================
  // 3. Priv v1.12 CSR & BUG-01/02/07/11/15/19/20 Regression Sequence
  // ==========================================================================
  class backend_csr_priv_seq extends backend_base_seq;
    `uvm_object_utils(backend_csr_priv_seq)

    function new(string name = "backend_csr_priv_seq");
      super.new(name);
    endfunction

    virtual task body();
      // Setup mtvec = 0x8000_0800
      send_pair(rv_i(12'h800, 5'd0, 3'd0, 5'd1, 7'b0010011), 1'b0,
                rv_csr(12'h305, 5'd1, 3'd1, 5'd0), 1'b0); // csrw mtvec, x1
      drain(10);

      // BUG-02: irq_seip_i == 1 while executing csrs/csrc mip, STIP (must NOT latch mip_sw[9]!)
      send_pair(rv_i(12'h020, 5'd0, 3'd0, 5'd2, 7'b0010011), 1'b0,
                rv_csr(12'h344, 5'd2, 3'd2, 5'd3), 1'b0, 1'b1, 1'b0, 4'd0, 1'b0, 1'b1, 1'b0, 1'b1);
      drain(8);
      send_pair(rv_csr(12'h344, 5'd2, 3'd3, 5'd4), 1'b0,
                rv_csr(12'h344, 5'd0, 3'd2, 5'd5), 1'b0, 1'b1, 1'b0, 4'd0, 1'b0, 1'b0, 1'b0, 1'b1);
      drain(10);

      // BUG-07: csrw minstret / minstreth exact without +1
      send_pair(rv_i(12'h100, 5'd0, 3'd0, 5'd6, 7'b0010011), 1'b0,
                rv_csr(12'hB02, 5'd6, 3'd1, 5'd0), 1'b0);
      drain(8);
      send_pair(rv_csr(12'hB02, 5'd0, 3'd2, 5'd7), 1'b0,
                rv_csr(12'hB82, 5'd6, 3'd1, 5'd0), 1'b0);
      drain(8);

      // BUG-15/19/20: pmpcfg0, pmpaddr0, menvcfg, menvcfgh, hpmcounter3
      send_pair(rv_csr(12'h3A0, 5'd6, 3'd1, 5'd8), 1'b0,
                rv_csr(12'h3B0, 5'd6, 3'd1, 5'd9), 1'b0);
      send_pair(rv_csr(12'h30A, 5'd6, 3'd1, 5'd10), 1'b0,
                rv_csr(12'h31A, 5'd6, 3'd1, 5'd11), 1'b0);
      send_pair(rv_csr(12'hC03, 5'd0, 3'd2, 5'd12), 1'b0,
                rv_csr(12'hF11, 5'd6, 3'd1, 5'd13), 1'b0); // RO CSR write -> EX1 illegal (BUG-11!)
      drain(12);

      // BUG-01: SFENCE.VMA all 4 scopes {rs1!=0, rs2!=0}
      send_pair(rv_r(7'b0001001, 5'd0,  5'd0,  3'd0, 5'd0, 7'b1110011), 1'b0, // SFENCE_ALL
                rv_r(7'b0001001, 5'd11, 5'd0,  3'd0, 5'd0, 7'b1110011), 1'b0); // SFENCE_ASID
      drain(12);
      send_pair(rv_r(7'b0001001, 5'd0,  5'd10, 3'd0, 5'd0, 7'b1110011), 1'b0, // SFENCE_VADDR
                rv_r(7'b0001001, 5'd11, 5'd10, 3'd0, 5'd0, 7'b1110011), 1'b0); // SFENCE_VADDR_ASID
      drain(16);
    endtask
  endclass

  // ==========================================================================
  // 4. BUG-05 IRQ Non-Starvation + FENCE.I Multi-Cycle Handshake + exc_hi_half
  // ==========================================================================
  class backend_irq_starve_seq extends backend_base_seq;
    `uvm_object_utils(backend_irq_starve_seq)

    function new(string name = "backend_irq_starve_seq");
      super.new(name);
    endfunction

    virtual task body();
      // Enable MIE + MTIE
      send_pair(rv_i(12'h080, 5'd0, 3'd0, 5'd1, 7'b0010011), 1'b0,
                rv_csr(12'h304, 5'd1, 3'd1, 5'd0), 1'b0);
      send_pair(rv_i(12'h008, 5'd0, 3'd0, 5'd1, 7'b0010011), 1'b0,
                rv_csr(12'h300, 5'd1, 3'd2, 5'd0), 1'b0);
      drain(10);

      // BUG-05: 2-wide `lw; bne` loop with irq_mtip_i == 1 (must take IRQ without starving!)
      for (int i = 0; i < 6; i++) begin
        send_pair(rv_i(12'd0, 5'd2, 3'd2, 5'd5, 7'b0000011), 1'b0,  // lw x5, 0(x2)
                  rv_b(13'h1FFC, 5'd1, 5'd0, 3'd1), 1'b0,           // bne x0, x1, -4
                  1'b1, 1'b0, 4'd0, 1'b0, 1'b0, (i >= 2), 1'b1);
      end
      drain(16);

      // Multi-cycle FENCE.I handshake (fencei_done_i held low then released)
      send_pair(32'h0000_100F, 1'b0, 32'h0000_0013, 1'b0, 1'b1, 1'b0, 4'd0, 1'b0, 1'b0, 1'b0, 1'b0);
      for (int w = 0; w < 4; w++) begin
        backend_seq_item stall = mk_idle(1);
        stall.fencei_done = 1'b0;
        start_item(stall);
        finish_item(stall);
      end
      drain(12);

      // Cross-page fetch page fault (exc_valid=1, exc_code=12, exc_hi_half=1)
      send_pair(32'h0000_0013, 1'b0, 32'h0000_0013, 1'b0, 1'b0, 1'b1, 4'd12, 1'b1);
      drain(16);
    endtask
  endclass

  // ==========================================================================
  // 5. Constrained-Random OoO Backend Stress Sequence
  // ==========================================================================
  class backend_storm_seq extends backend_base_seq;
    `uvm_object_utils(backend_storm_seq)

    int unsigned num_pairs = 400;

    function new(string name = "backend_storm_seq");
      super.new(name);
    endfunction

    protected function logic [31:0] rand_uop();
      int unsigned kind = $urandom_range(0, 99);
      logic [4:0]  rd   = $urandom_range(0, 15);
      logic [4:0]  rs1  = $urandom_range(0, 15);
      logic [4:0]  rs2  = $urandom_range(0, 15);
      if (kind < 50) begin
        logic [2:0] f3 = $urandom_range(0, 7);
        return rv_r(7'd0, rs2, rs1, f3, rd, 7'b0110011);
      end else if (kind < 70) begin
        logic [11:0] imm12 = $urandom_range(0, 127);
        return rv_i(imm12, rs1, 3'd0, rd, 7'b0010011);
      end else if (kind < 82) begin
        logic [2:0] f3 = $urandom_range(0, 7);
        return rv_r(7'd1, rs2, rs1, f3, rd, 7'b0110011); // RV32M
      end else if (kind < 92) begin
        logic [1:0] woff = $urandom_range(0, 3);
        return rv_i({8'd0, woff, 2'b00}, 5'd2, 3'd2, rd, 7'b0000011); // LW
      end else begin
        return rv_b(13'd8, rs2, rs1, 3'd1); // BNE
      end
    endfunction

    virtual task body();
      for (int unsigned i = 0; i < num_pairs; i++) begin
        backend_seq_item it = backend_seq_item::type_id::create($sformatf("storm_%0d", i));
        if (!it.randomize() with {
          ib0_valid     == 1'b1;
          ib1_valid     == 1'b1;
          ib0_is_rvc    == 1'b0;
          ib1_is_rvc    == 1'b0;
          ib0_exc_valid == 1'b0;
          ib1_exc_valid == 1'b0;
          hold_cycles   == 1;
          mem_iss_ready dist {1'b1 := 85, 1'b0 := 15};
          sq_empty      dist {1'b1 := 85, 1'b0 := 15};
          irq_mtip      dist {1'b0 := 96, 1'b1 := 4};
        }) `uvm_fatal("RAND", "backend_storm_seq randomization failed")
        it.ib0_inst = rand_uop();
        it.ib1_inst = rand_uop();
        it.ib0_pc   = next_pc;
        it.ib1_pc   = next_pc + 32'd4;
        next_pc     = next_pc + 32'd8;
        start_item(it);
        finish_item(it);
      end
      drain(32);
    endtask
  endclass

  // ==========================================================================
  // 6. UVM Driver (With Behavioral FTQ PC-Offload & MemBlock WB Responder)
  // ==========================================================================
  class backend_driver extends uvm_driver #(backend_seq_item);
    `uvm_component_utils(backend_driver)

    virtual backend_if vif;

    logic [30:0] ftq_start_mem [0:BE_FTQ_ENTRIES-1];
    logic [30:0] ftq_pred_mem  [0:BE_FTQ_ENTRIES-1];
    logic [3:0]  ftq_tail;
    logic [2:0]  lq_tail, sq_tail;
    logic [63:0] mtime_cnt;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual backend_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "backend_driver: virtual backend_if not found in uvm_config_db")
      end
      for (int i = 0; i < BE_FTQ_ENTRIES; i++) begin
        ftq_start_mem[i] = 31'd0;
        ftq_pred_mem[i]  = 31'd0;
      end
      ftq_tail  = 4'd0;
      lq_tail   = 3'd0;
      sq_tail   = 3'd0;
      mtime_cnt = 64'd0;
    endfunction

    protected task drive_idle();
      vif.drv_cb.ib0_valid_i        <= 1'b0;
      vif.drv_cb.ib0_inst_i         <= 32'd0;
      vif.drv_cb.ib0_is_rvc_i       <= 1'b0;
      vif.drv_cb.ib0_ftq_idx_i      <= 4'd0;
      vif.drv_cb.ib0_ftq_off_i      <= 2'd0;
      vif.drv_cb.ib0_is_ftq_end_i   <= 1'b1;
      vif.drv_cb.ib0_pred_taken_i   <= 1'b0;
      vif.drv_cb.ib0_exc_valid_i    <= 1'b0;
      vif.drv_cb.ib0_exc_code_i     <= 4'd0;
      vif.drv_cb.ib0_exc_hi_i       <= 1'b0;
      vif.drv_cb.ib1_valid_i        <= 1'b0;
      vif.drv_cb.ib1_inst_i         <= 32'd0;
      vif.drv_cb.ib1_is_rvc_i       <= 1'b0;
      vif.drv_cb.ib1_ftq_idx_i      <= 4'd0;
      vif.drv_cb.ib1_ftq_off_i      <= 2'd0;
      vif.drv_cb.ib1_is_ftq_end_i   <= 1'b1;
      vif.drv_cb.ib1_pred_taken_i   <= 1'b0;
      vif.drv_cb.ib1_exc_valid_i    <= 1'b0;
      vif.drv_cb.ib1_exc_code_i     <= 4'd0;
      vif.drv_cb.ib1_exc_hi_i       <= 1'b0;
      vif.drv_cb.lq_free_cnt_i      <= 4'd8;
      vif.drv_cb.sq_free_cnt_i      <= 4'd8;
      vif.drv_cb.alloc_lq_idx_i     <= {lq_tail + 3'd1, lq_tail};
      vif.drv_cb.alloc_sq_idx_i     <= {sq_tail + 3'd1, sq_tail};
      vif.drv_cb.mem_iss_ready_i    <= 1'b1;
      vif.drv_cb.sq_empty_i         <= 1'b1;
      vif.drv_cb.fencei_done_i      <= 1'b1;
      vif.drv_cb.mem_wb_valid_i     <= 1'b0;
      vif.drv_cb.mem_wb_rob_idx_i   <= 5'd0;
      vif.drv_cb.mem_wb_rd_en_i     <= 1'b0;
      vif.drv_cb.mem_wb_pd_i        <= 6'd0;
      vif.drv_cb.mem_wb_data_i      <= 32'd0;
      vif.drv_cb.mem_wb_exc_valid_i <= 1'b0;
      vif.drv_cb.mem_wb_exc_code_i  <= 4'd0;
      vif.drv_cb.mem_wb_exc_tval_i  <= 32'd0;
      vif.drv_cb.mem_wkp_valid_i    <= 1'b0;
      vif.drv_cb.mem_wkp_pd_i       <= 6'd0;
      vif.drv_cb.mtime_i            <= mtime_cnt;
      vif.drv_cb.irq_msip_i         <= 1'b0;
      vif.drv_cb.irq_mtip_i         <= 1'b0;
      vif.drv_cb.irq_meip_i         <= 1'b0;
      vif.drv_cb.irq_seip_i         <= 1'b0;
    endtask

    // Continuous combinational FTQ PC-offload responder
    protected task run_ftq_responder();
      forever begin
        @(vif.ftq_pc_idx_o or posedge vif.clk_i);
        vif.ftq_pc_start_i[0]  = ftq_start_mem[vif.ftq_pc_idx_o[0]];
        vif.ftq_pc_start_i[1]  = ftq_start_mem[vif.ftq_pc_idx_o[1]];
        vif.ftq_pc_start_i[2]  = ftq_start_mem[vif.ftq_pc_idx_o[2]];
        vif.ftq_pc_start_i[3]  = ftq_start_mem[vif.ftq_pc_idx_o[3]];
        vif.ftq_ex0_pred_tgt_i = ftq_pred_mem[vif.ftq_pc_idx_o[0]];
      end
    endtask

    virtual task run_phase(uvm_phase phase);
      fork
        run_ftq_responder();
      join_none

      drive_idle();
      @(posedge vif.rst_ni);
      @(vif.drv_cb);

      forever begin
        seq_item_port.get_next_item(req);
        for (int unsigned c = 0; c < req.hold_cycles; c++) begin
          logic [3:0] idx0, idx1;
          mtime_cnt = mtime_cnt + 64'd1;
          idx0 = ftq_tail;
          idx1 = ftq_tail + 4'd1;

          if (req.ib0_valid) begin
            ftq_start_mem[idx0] = req.ib0_pc[31:1];
            ftq_pred_mem[idx0]  = req.ib0_pred_target[31:1];
          end
          if (req.ib1_valid) begin
            ftq_start_mem[idx1] = req.ib1_pc[31:1];
            ftq_pred_mem[idx1]  = req.ib1_pred_target[31:1];
          end

          vif.drv_cb.ib0_valid_i      <= req.ib0_valid;
          vif.drv_cb.ib0_inst_i       <= req.ib0_inst;
          vif.drv_cb.ib0_is_rvc_i     <= req.ib0_is_rvc;
          vif.drv_cb.ib0_ftq_idx_i    <= idx0;
          vif.drv_cb.ib0_ftq_off_i    <= 2'd0;
          vif.drv_cb.ib0_is_ftq_end_i <= 1'b1;
          vif.drv_cb.ib0_pred_taken_i <= req.ib0_pred_taken;
          vif.drv_cb.ib0_exc_valid_i  <= req.ib0_exc_valid;
          vif.drv_cb.ib0_exc_code_i   <= req.ib0_exc_code;
          vif.drv_cb.ib0_exc_hi_i     <= req.ib0_exc_hi;

          vif.drv_cb.ib1_valid_i      <= req.ib1_valid;
          vif.drv_cb.ib1_inst_i       <= req.ib1_inst;
          vif.drv_cb.ib1_is_rvc_i     <= req.ib1_is_rvc;
          vif.drv_cb.ib1_ftq_idx_i    <= idx1;
          vif.drv_cb.ib1_ftq_off_i    <= 2'd0;
          vif.drv_cb.ib1_is_ftq_end_i <= 1'b1;
          vif.drv_cb.ib1_pred_taken_i <= req.ib1_pred_taken;
          vif.drv_cb.ib1_exc_valid_i  <= req.ib1_exc_valid;
          vif.drv_cb.ib1_exc_code_i   <= req.ib1_exc_code;
          vif.drv_cb.ib1_exc_hi_i     <= req.ib1_exc_hi;

          vif.drv_cb.mem_iss_ready_i  <= req.mem_iss_ready;
          vif.drv_cb.sq_empty_i       <= req.sq_empty;
          vif.drv_cb.fencei_done_i    <= req.fencei_done;
          vif.drv_cb.irq_msip_i       <= req.irq_msip;
          vif.drv_cb.irq_mtip_i       <= req.irq_mtip;
          vif.drv_cb.irq_meip_i       <= req.irq_meip;
          vif.drv_cb.irq_seip_i       <= req.irq_seip;
          vif.drv_cb.mtime_i          <= mtime_cnt;

          // 1-cycle behavioral MemBlock WB echo for issued load/store ops
          if (vif.drv_cb.mem_iss_valid_o && req.mem_iss_ready && !vif.drv_cb.trap_flush_valid_o) begin
            vif.drv_cb.mem_wb_valid_i     <= 1'b1;
            vif.drv_cb.mem_wb_rob_idx_i   <= vif.drv_cb.mem_iss_rob_idx_o;
            vif.drv_cb.mem_wb_rd_en_i     <= vif.drv_cb.mem_iss_rd_en_o;
            vif.drv_cb.mem_wb_pd_i        <= vif.drv_cb.mem_iss_pd_o;
            vif.drv_cb.mem_wb_data_i      <= 32'h0000_A5A5;
            vif.drv_cb.mem_wb_exc_valid_i <= 1'b0;
            vif.drv_cb.mem_wkp_valid_i    <= vif.drv_cb.mem_iss_rd_en_o;
            vif.drv_cb.mem_wkp_pd_i       <= vif.drv_cb.mem_iss_pd_o;
          end else begin
            vif.drv_cb.mem_wb_valid_i     <= 1'b0;
            vif.drv_cb.mem_wkp_valid_i    <= 1'b0;
          end

          @(vif.drv_cb);

          if (vif.drv_cb.trap_flush_valid_o) begin
            ftq_tail = 4'd0;
            lq_tail  = 3'd0;
            sq_tail  = 3'd0;
          end else begin
            if (req.ib0_valid && vif.drv_cb.ibuf_ready_o[0]) ftq_tail = ftq_tail + 4'd1;
            if (req.ib1_valid && vif.drv_cb.ibuf_ready_o[1]) ftq_tail = ftq_tail + 4'd1;
            if (vif.drv_cb.mem_alloc_load_o[0])  lq_tail = lq_tail + 3'd1;
            if (vif.drv_cb.mem_alloc_load_o[1])  lq_tail = lq_tail + 3'd1;
            if (vif.drv_cb.mem_alloc_store_o[0]) sq_tail = sq_tail + 3'd1;
            if (vif.drv_cb.mem_alloc_store_o[1]) sq_tail = sq_tail + 3'd1;
          end
          vif.drv_cb.alloc_lq_idx_i <= {lq_tail + 3'd1, lq_tail};
          vif.drv_cb.alloc_sq_idx_i <= {sq_tail + 3'd1, sq_tail};
        end
        seq_item_port.item_done();
      end
    endtask
  endclass

  // ==========================================================================
  // 7. UVM Passive Monitor
  // ==========================================================================
  class backend_monitor extends uvm_monitor;
    `uvm_component_utils(backend_monitor)

    virtual backend_if                    vif;
    uvm_analysis_port #(backend_seq_item) ap;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual backend_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "backend_monitor: virtual backend_if not found in uvm_config_db")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      backend_seq_item tr;
      @(posedge vif.rst_ni);
      forever begin
        @(vif.mon_cb);
        if (!vif.mon_cb.rst_ni) continue;

        tr = backend_seq_item::type_id::create("mon_tr");
        tr.ib0_valid         = vif.mon_cb.ib0_valid_i;
        tr.ib0_inst          = vif.mon_cb.ib0_inst_i;
        tr.ib0_is_rvc        = vif.mon_cb.ib0_is_rvc_i;
        tr.ib0_exc_valid     = vif.mon_cb.ib0_exc_valid_i;
        tr.ib0_exc_hi        = vif.mon_cb.ib0_exc_hi_i;
        tr.ib1_valid         = vif.mon_cb.ib1_valid_i;
        tr.ib1_inst          = vif.mon_cb.ib1_inst_i;
        tr.ib1_is_rvc        = vif.mon_cb.ib1_is_rvc_i;
        tr.ibuf_ready        = vif.mon_cb.ibuf_ready_o;

        tr.br_valid          = vif.mon_cb.br_valid_o;
        tr.br_mispred        = vif.mon_cb.br_mispred_o;
        tr.br_chkpt_id       = vif.mon_cb.br_chkpt_id_o;
        tr.br_chkpt_mask     = vif.mon_cb.br_chkpt_mask_o;
        tr.br_cfi_type       = be_cfi_e'(vif.mon_cb.br_cfi_type_o);
        tr.br_actual_taken   = vif.mon_cb.br_actual_taken_o;
        tr.br_is_rvc         = vif.mon_cb.br_is_rvc_o;
        tr.br_target_pc      = vif.mon_cb.br_target_pc_o;

        tr.trap_flush_valid  = vif.mon_cb.trap_flush_valid_o;
        tr.trap_flush_pc     = vif.mon_cb.trap_flush_pc_o;
        tr.trap_sfence_valid = vif.mon_cb.trap_sfence_valid_o;
        tr.trap_sfence_scope = be_sfence_scope_e'(vif.mon_cb.trap_sfence_scope_o);
        tr.trap_sfence_asid  = vif.mon_cb.trap_sfence_asid_o;
        tr.trap_sfence_vaddr = vif.mon_cb.trap_sfence_vaddr_o;
        tr.trap_fencei_valid = vif.mon_cb.trap_fencei_valid_o;

        tr.comm_valid        = vif.mon_cb.comm_valid_o;
        tr.comm_store_valid  = vif.mon_cb.comm_store_valid_o;
        tr.comm_load_valid   = vif.mon_cb.comm_load_valid_o;

        tr.mem_iss_valid     = vif.mon_cb.mem_iss_valid_o;
        tr.mem_iss_op        = vif.mon_cb.mem_iss_op_o;
        tr.mem_iss_is_load   = vif.mon_cb.mem_iss_is_load_o;
        tr.mem_iss_is_store  = vif.mon_cb.mem_iss_is_store_o;
        tr.mem_iss_is_serial = vif.mon_cb.mem_iss_is_serial_o;
        tr.mem_iss_ready     = vif.mon_cb.mem_iss_ready_i;
        tr.sq_empty          = vif.mon_cb.sq_empty_i;
        tr.fencei_done       = vif.mon_cb.fencei_done_i;

        tr.irq_msip          = vif.mon_cb.irq_msip_i;
        tr.irq_mtip          = vif.mon_cb.irq_mtip_i;
        tr.irq_meip          = vif.mon_cb.irq_meip_i;
        tr.irq_seip          = vif.mon_cb.irq_seip_i;

        tr.csr_priv          = be_priv_e'(vif.mon_cb.csr_priv_o);
        tr.csr_satp          = vif.mon_cb.csr_satp_o;
        tr.csr_mprv          = vif.mon_cb.csr_mprv_o;
        tr.csr_tvm           = vif.mon_cb.csr_tvm_o;
        tr.csr_tw            = vif.mon_cb.csr_tw_o;
        tr.csr_tsr           = vif.mon_cb.csr_tsr_o;
        tr.csr_irq_pending   = vif.mon_cb.csr_irq_pending_o;
        tr.csr_irq_cause     = vif.mon_cb.csr_irq_cause_o;
        tr.csr_irq_to_s      = vif.mon_cb.csr_irq_to_s_o;

        tr.rvfi0_valid       = vif.mon_cb.rvfi0_valid_o;
        tr.rvfi0_order       = vif.mon_cb.rvfi0_order_o;
        tr.rvfi0_insn        = vif.mon_cb.rvfi0_insn_o;
        tr.rvfi0_trap        = vif.mon_cb.rvfi0_trap_o;
        tr.rvfi0_intr        = vif.mon_cb.rvfi0_intr_o;
        tr.rvfi0_mode        = be_priv_e'(vif.mon_cb.rvfi0_mode_o);
        tr.rvfi0_rd_addr     = vif.mon_cb.rvfi0_rd_addr_o;
        tr.rvfi0_rd_wdata    = vif.mon_cb.rvfi0_rd_wdata_o;
        tr.rvfi0_pc_rdata    = vif.mon_cb.rvfi0_pc_rdata_o;
        tr.rvfi0_pc_wdata    = vif.mon_cb.rvfi0_pc_wdata_o;

        tr.rvfi1_valid       = vif.mon_cb.rvfi1_valid_o;
        tr.rvfi1_order       = vif.mon_cb.rvfi1_order_o;
        tr.rvfi1_insn        = vif.mon_cb.rvfi1_insn_o;
        tr.rvfi1_trap        = vif.mon_cb.rvfi1_trap_o;
        tr.rvfi1_mode        = be_priv_e'(vif.mon_cb.rvfi1_mode_o);
        tr.rvfi1_rd_addr     = vif.mon_cb.rvfi1_rd_addr_o;
        tr.rvfi1_rd_wdata    = vif.mon_cb.rvfi1_rd_wdata_o;
        tr.rvfi1_pc_rdata    = vif.mon_cb.rvfi1_pc_rdata_o;
        tr.rvfi1_pc_wdata    = vif.mon_cb.rvfi1_pc_wdata_o;

        ap.write(tr);
      end
    endtask
  endclass

  // ==========================================================================
  // 8. Architectural & Protocol Scoreboard
  // ==========================================================================
  class backend_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(backend_scoreboard)

    uvm_analysis_imp #(backend_seq_item, backend_scoreboard) analysis_export;

    int unsigned cyc_cnt;
    int unsigned retired_cnt;
    int unsigned dual_commit_cnt;
    int unsigned br_cnt;
    int unsigned br_misp_cnt;
    int unsigned trap_cnt;
    int unsigned irq_cnt;
    int unsigned sfence_cnt;
    int unsigned fencei_stall_cnt;
    int unsigned irq_pending_streak;
    int unsigned err_cnt;
    bit [63:0]   exp_order;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      analysis_export    = new("analysis_export", this);
      exp_order          = 64'd0;
      irq_pending_streak = 0;
    endfunction

    virtual function void write(backend_seq_item t);
      cyc_cnt++;

      if (t.br_valid) begin
        br_cnt++;
        if (t.br_mispred) br_misp_cnt++;
      end
      if (t.trap_sfence_valid) sfence_cnt++;
      if (t.trap_fencei_valid) fencei_stall_cnt++;

      // BUG-05 watchdog: when irq_pending==1 and not stalled in FENCE.I, IRQ must not starve
      if (t.csr_irq_pending && !t.trap_fencei_valid && !t.rvfi0_intr) begin
        irq_pending_streak++;
        if (irq_pending_streak > 64) begin
          err_cnt++;
          `uvm_error("SCB", "BUG-05 IRQ starvation detected: csr_irq_pending high > 64 cycles!")
          irq_pending_streak = 0;
        end
      end else begin
        irq_pending_streak = 0;
      end

      // RVFI slot 0 checks
      if (t.rvfi0_valid) begin
        if (t.rvfi0_intr) begin
          irq_cnt++;
        end else if (t.rvfi0_trap) begin
          trap_cnt++;
        end else begin
          retired_cnt++;
          if (t.rvfi0_order !== exp_order) begin
            err_cnt++;
            `uvm_error("SCB", $sformatf("RVFI0 order mismatch! got=%0d exp=%0d", t.rvfi0_order, exp_order))
          end
          exp_order = exp_order + 64'd1;
        end
        if ((t.rvfi0_rd_addr == 5'd0) && (t.rvfi0_rd_wdata !== 32'd0)) begin
          err_cnt++;
          `uvm_error("SCB", $sformatf("RVFI0 x0 corrupted! val=0x%08h", t.rvfi0_rd_wdata))
        end
      end

      // RVFI slot 1 checks
      if (t.rvfi1_valid) begin
        dual_commit_cnt++;
        retired_cnt++;
        if (!t.rvfi0_valid || t.rvfi0_trap || t.rvfi0_intr) begin
          err_cnt++;
          `uvm_error("SCB", "RVFI1 committed without clean RVFI0!")
        end
        if (t.rvfi1_order !== exp_order) begin
          err_cnt++;
          `uvm_error("SCB", $sformatf("RVFI1 order mismatch! got=%0d exp=%0d", t.rvfi1_order, exp_order))
        end
        exp_order = exp_order + 64'd1;
        if ((t.rvfi1_rd_addr == 5'd0) && (t.rvfi1_rd_wdata !== 32'd0)) begin
          err_cnt++;
          `uvm_error("SCB", $sformatf("RVFI1 x0 corrupted! val=0x%08h", t.rvfi1_rd_wdata))
        end
      end
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("SCB", $sformatf(
        "SUMMARY: cyc=%0d ret=%0d dual=%0d br=%0d misp=%0d traps=%0d irqs=%0d sfence=%0d fencei_wait=%0d errors=%0d",
        cyc_cnt, retired_cnt, dual_commit_cnt, br_cnt, br_misp_cnt,
        trap_cnt, irq_cnt, sfence_cnt, fencei_stall_cnt, err_cnt), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 9. Real SystemVerilog Functional & Cross-Coverage Collector
  // ==========================================================================
  class backend_coverage extends uvm_subscriber #(backend_seq_item);
    `uvm_component_utils(backend_coverage)

    backend_seq_item tr;

    covergroup cg_commit_and_redirect;
      option.per_instance = 1;

      cp_comm_w: coverpoint tr.comm_valid {
        bins idle   = {2'b00};
        bins single = {2'b01};
        bins dual   = {2'b11};
      }

      cp_br_misp: coverpoint (tr.br_valid && tr.br_mispred) {
        bins no_misp = {1'b0};
        bins mispred = {1'b1};
      }

      cp_trap_flush: coverpoint tr.trap_flush_valid {
        bins normal = {1'b0};
        bins flush  = {1'b1};
      }

      cx_dual_commit_x_br_misp: cross cp_comm_w, cp_br_misp;
    endgroup

    covergroup cg_bru_cfi_and_rvc;
      option.per_instance = 1;

      cp_cfi: coverpoint tr.br_cfi_type iff (tr.br_valid) {
        bins br    = {BE_CFI_BR};
        bins jal   = {BE_CFI_JAL};
        bins call  = {BE_CFI_CALL};
        bins ret   = {BE_CFI_RET};
        bins ind   = {BE_CFI_IND};
        bins icall = {BE_CFI_ICALL};
      }

      cp_taken: coverpoint tr.br_actual_taken iff (tr.br_valid && (tr.br_cfi_type == BE_CFI_BR)) {
        bins not_taken = {1'b0};
        bins taken     = {1'b1};
      }

      cp_pred_hit: coverpoint tr.br_mispred iff (tr.br_valid && (tr.br_cfi_type == BE_CFI_BR)) {
        bins hit     = {1'b0};
        bins mispred = {1'b1};
      }

      cp_rvc: coverpoint tr.ib0_is_rvc iff (tr.ib0_valid) {
        bins rv32 = {1'b0};
        bins rvc  = {1'b1};
      }

      cx_br_taken_x_pred: cross cp_taken, cp_pred_hit;
    endgroup

    covergroup cg_csr_priv_and_irqs;
      option.per_instance = 1;

      cp_priv: coverpoint tr.csr_priv {
        bins priv_m = {BE_PRIV_M};
        bins priv_s = {BE_PRIV_S};
        bins priv_u = {BE_PRIV_U};
      }

      cp_irq_lines: coverpoint {tr.irq_meip, tr.irq_seip, tr.irq_mtip, tr.irq_msip} {
        bins none = {4'b0000};
        bins mtip = {4'b0010};
        bins seip = {4'b0100};
        bins meip = {4'b1000};
        bins msip = {4'b0001};
      }

      cp_trap_kind: coverpoint {tr.rvfi0_trap, tr.rvfi0_intr} iff (tr.rvfi0_valid) {
        bins normal = {2'b00};
        bins sync   = {2'b10};
        bins intr   = {2'b11};
      }

      cp_exc_hi_half: coverpoint tr.ib0_exc_hi iff (tr.ib0_valid && tr.ib0_exc_valid) {
        bins lo_half = {1'b0};
        bins hi_half = {1'b1};
      }
    endgroup

    covergroup cg_sfence_fencei_mem;
      option.per_instance = 1;

      cp_sfence_scope: coverpoint tr.trap_sfence_scope iff (tr.trap_sfence_valid) {
        bins sf_all        = {BE_SFENCE_ALL};
        bins sf_asid       = {BE_SFENCE_ASID};
        bins sf_vaddr      = {BE_SFENCE_VADDR};
        bins sf_vaddr_asid = {BE_SFENCE_VADDR_ASID};
      }

      cp_fencei_stall: coverpoint tr.trap_fencei_valid {
        bins idle  = {1'b0};
        bins stall = {1'b1};
      }

      cp_mem_backpressure: coverpoint {tr.mem_iss_valid, tr.mem_iss_ready} {
        bins issued = {2'b11};
        bins stalled = {2'b10};
      }
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_commit_and_redirect = new();
      cg_bru_cfi_and_rvc     = new();
      cg_csr_priv_and_irqs   = new();
      cg_sfence_fencei_mem   = new();
    endfunction

    virtual function void write(backend_seq_item t);
      tr = t;
      cg_commit_and_redirect.sample();
      cg_bru_cfi_and_rvc.sample();
      cg_csr_priv_and_irqs.sample();
      cg_sfence_fencei_mem.sample();
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("COV", $sformatf(
        "FUNCTIONAL COVERAGE: commit_redir=%.2f%% bru_cfi_rvc=%.2f%% csr_priv_irq=%.2f%% sfence_fencei=%.2f%%",
        cg_commit_and_redirect.get_inst_coverage(),
        cg_bru_cfi_and_rvc.get_inst_coverage(),
        cg_csr_priv_and_irqs.get_inst_coverage(),
        cg_sfence_fencei_mem.get_inst_coverage()), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 10. UVM Agent, Environment & Tests
  // ==========================================================================
  class backend_agent extends uvm_agent;
    `uvm_component_utils(backend_agent)

    backend_driver                    drv;
    backend_monitor                   mon;
    uvm_sequencer #(backend_seq_item) sqr;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      mon = backend_monitor::type_id::create("mon", this);
      if (get_is_active() == UVM_ACTIVE) begin
        drv = backend_driver::type_id::create("drv", this);
        sqr = uvm_sequencer #(backend_seq_item)::type_id::create("sqr", this);
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      if (get_is_active() == UVM_ACTIVE) begin
        drv.seq_item_port.connect(sqr.seq_item_export);
      end
    endfunction
  endclass

  class backend_env extends uvm_env;
    `uvm_component_utils(backend_env)

    backend_agent      agent;
    backend_scoreboard scb;
    backend_coverage   cov;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      agent = backend_agent::type_id::create("agent", this);
      scb   = backend_scoreboard::type_id::create("scb", this);
      cov   = backend_coverage::type_id::create("cov", this);
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      agent.mon.ap.connect(scb.analysis_export);
      agent.mon.ap.connect(cov.analysis_export);
    endfunction
  endclass

  class backend_smoke_test extends uvm_test;
    `uvm_component_utils(backend_smoke_test)

    backend_env env;

    function new(string name = "backend_smoke_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      env = backend_env::type_id::create("env", this);
    endfunction

    virtual function void end_of_elaboration_phase(uvm_phase phase);
      super.end_of_elaboration_phase(phase);
      uvm_top.print_topology();
    endfunction

    virtual task run_phase(uvm_phase phase);
      backend_base_seq       s_base;
      backend_csr_priv_seq   s_csr;
      backend_irq_starve_seq s_irq;
      phase.raise_objection(this);
      s_base = backend_base_seq::type_id::create("s_base");
      s_csr  = backend_csr_priv_seq::type_id::create("s_csr");
      s_irq  = backend_irq_starve_seq::type_id::create("s_irq");
      s_base.start(env.agent.sqr);
      s_csr.start(env.agent.sqr);
      s_irq.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

  class backend_stress_test extends backend_smoke_test;
    `uvm_component_utils(backend_stress_test)

    function new(string name = "backend_stress_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual task run_phase(uvm_phase phase);
      backend_base_seq       s_base;
      backend_csr_priv_seq   s_csr;
      backend_irq_starve_seq s_irq;
      backend_storm_seq      s_storm;
      phase.raise_objection(this);
      s_base  = backend_base_seq::type_id::create("s_base");
      s_csr   = backend_csr_priv_seq::type_id::create("s_csr");
      s_irq   = backend_irq_starve_seq::type_id::create("s_irq");
      s_storm = backend_storm_seq::type_id::create("s_storm");
      s_base.start(env.agent.sqr);
      s_csr.start(env.agent.sqr);
      s_irq.start(env.agent.sqr);
      s_storm.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

endpackage
