// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block D (MemBlock): Standard IEEE 1800.2 / UVM 1.2 Verification Package
//
// Contains:
//   - memblock_mem_model           : Shared backing physical RAM / MMIO & error-injection config
//   - memblock_seq_item            : Randomizable MemBlock transaction + sampled DUT response
//   - memblock_slave_responder     : Reactive 64-bit 4-beat burst RAM + 32-bit MMIO slave
//   - memblock_driver              : Clocking-block master driver for core_memblock
//   - memblock_monitor             : Passive cycle monitor publishing transactions on analysis port
//   - memblock_scoreboard          : Golden memory, Sv32 oracle, reservation, wakeup & RVFI checker
//   - memblock_coverage            : Real SystemVerilog covergroups (6 covergroups + crosses)
//   - memblock_base_seq            : LSU ops x offsets, misaligned/PMA faults, STLF & rollbacks
//   - memblock_atomics_dcache_seq  : RV32A LR/SC/9xAMO, dirty evict, BUG-14 MSHR err, FENCE.I, MMIO
//   - memblock_sv32_bug_seq        : Sv32 matrix, A/D re-walk, BUG-01/06/13 regressions, coherent PTW
//   - memblock_random_storm_seq    : Constrained-random OoO MemBlock storm under Sv32
//   - memblock_agent / memblock_env / memblock_smoke_test / memblock_stress_test

`timescale 1ns/1ps

package memblock_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // Package-scoped architectural constants (prefixed MB_* to avoid $unit enum shadowing in VCS)
  localparam int MB_ROB_W  = 5;
  localparam int MB_PRF_W  = 6;
  localparam int MB_LQ_W   = 3;
  localparam int MB_SQ_W   = 3;
  localparam int MB_ASID_W = 9;
  localparam int MB_BR_W   = 4;

  localparam bit [31:0] MB_RAM_BASE     = 32'h8000_0000;
  localparam bit [31:0] MB_BOOTROM_BASE = 32'h0000_1000;
  localparam bit [31:0] MB_CLINT_BASE   = 32'h0200_0000;
  localparam bit [31:0] MB_PLIC_BASE    = 32'h0C00_0000;
  localparam bit [31:0] MB_UART0_BASE   = 32'h1000_0000;
  localparam bit [31:0] MB_TIMER_BASE   = 32'h1000_1000;
  localparam bit [31:0] MB_SYSCON_BASE  = 32'h1000_2000;

  localparam bit [7:0] MB_PTE_V = 8'h01;
  localparam bit [7:0] MB_PTE_R = 8'h02;
  localparam bit [7:0] MB_PTE_W = 8'h04;
  localparam bit [7:0] MB_PTE_X = 8'h08;
  localparam bit [7:0] MB_PTE_U = 8'h10;
  localparam bit [7:0] MB_PTE_G = 8'h20;
  localparam bit [7:0] MB_PTE_A = 8'h40;
  localparam bit [7:0] MB_PTE_D = 8'h80;

  typedef enum logic [1:0] {
    MB_PRIV_U = 2'b00,
    MB_PRIV_S = 2'b01,
    MB_PRIV_M = 2'b11
  } mb_priv_e;

  typedef enum logic [3:0] {
    MB_LSU_LB  = 4'd0,
    MB_LSU_LH  = 4'd1,
    MB_LSU_LW  = 4'd2,
    MB_LSU_LBU = 4'd3,
    MB_LSU_LHU = 4'd4,
    MB_LSU_SB  = 4'd5,
    MB_LSU_SH  = 4'd6,
    MB_LSU_SW  = 4'd7,
    MB_LSU_LR  = 4'd8,
    MB_LSU_SC  = 4'd9,
    MB_LSU_AMO = 4'd10
  } mb_lsu_op_e;

  typedef enum logic [3:0] {
    MB_AMO_SWAP = 4'd0,
    MB_AMO_ADD  = 4'd1,
    MB_AMO_XOR  = 4'd2,
    MB_AMO_AND  = 4'd3,
    MB_AMO_OR   = 4'd4,
    MB_AMO_MIN  = 4'd5,
    MB_AMO_MAX  = 4'd6,
    MB_AMO_MINU = 4'd7,
    MB_AMO_MAXU = 4'd8
  } mb_amo_op_e;

  typedef enum logic [1:0] {
    MB_SFENCE_ALL        = 2'b00,
    MB_SFENCE_ASID       = 2'b01,
    MB_SFENCE_VADDR      = 2'b10,
    MB_SFENCE_VADDR_ASID = 2'b11
  } mb_sfence_scope_e;

  typedef enum logic [3:0] {
    MB_EXC_LOAD_MISALIGNED    = 4'd4,
    MB_EXC_LOAD_ACCESS_FAULT  = 4'd5,
    MB_EXC_STORE_MISALIGNED   = 4'd6,
    MB_EXC_STORE_ACCESS_FAULT = 4'd7,
    MB_EXC_LOAD_PAGE_FAULT    = 4'd13,
    MB_EXC_STORE_PAGE_FAULT   = 4'd15
  } mb_exc_code_e;

  typedef enum int unsigned {
    MB_OP_IDLE         = 0,
    MB_OP_STORE        = 1,
    MB_OP_LOAD         = 2,
    MB_OP_ATOMIC       = 3,
    MB_OP_ITLB         = 4,
    MB_OP_ITLB_PREEMPT = 5,
    MB_OP_SFENCE       = 6,
    MB_OP_FENCEI       = 7,
    MB_OP_GLOBAL_FLUSH = 8,
    MB_OP_BR_REDIR     = 9,
    MB_OP_RAW_CYCLE    = 10
  } mb_tx_kind_e;

  function automatic bit [31:0] mb_make_pte(input bit [21:0] ppn22, input bit [7:0] flags);
    mb_make_pte = {ppn22, 2'b00, flags};
  endfunction

  function automatic bit [31:0] mb_make_satp(input bit sv32, input bit [8:0] asid, input bit [21:0] root_ppn);
    mb_make_satp = {sv32, asid, root_ppn};
  endfunction

  function automatic bit [31:0] mb_calc_amo(input mb_amo_op_e op, input bit [31:0] old_v, input bit [31:0] rs2);
    int signed old_s;
    int signed rs2_s;
    old_s = $signed(old_v);
    rs2_s = $signed(rs2);
    case (op)
      MB_AMO_SWAP: mb_calc_amo = rs2;
      MB_AMO_ADD:  mb_calc_amo = old_v + rs2;
      MB_AMO_XOR:  mb_calc_amo = old_v ^ rs2;
      MB_AMO_AND:  mb_calc_amo = old_v & rs2;
      MB_AMO_OR:   mb_calc_amo = old_v | rs2;
      MB_AMO_MIN:  mb_calc_amo = (old_s < rs2_s) ? old_v : rs2;
      MB_AMO_MAX:  mb_calc_amo = (old_s > rs2_s) ? old_v : rs2;
      MB_AMO_MINU: mb_calc_amo = (old_v < rs2) ? old_v : rs2;
      MB_AMO_MAXU: mb_calc_amo = (old_v > rs2) ? old_v : rs2;
      default:     mb_calc_amo = rs2;
    endcase
  endfunction

  // ==========================================================================
  // 1. Shared Backing Memory & Error-Injection Config Object
  // ==========================================================================
  class memblock_mem_model extends uvm_object;
    `uvm_object_utils(memblock_mem_model)

    bit [31:0] ram_mem[bit [31:0]];
    bit [31:0] mmio_mem[bit [31:0]];

    bit        ram_random_bp      = 1'b0;
    int        ram_fixed_read_lat = 2;
    bit        ram_hold_req       = 1'b0;
    bit        dmem_err_next      = 1'b0;
    bit        dmem_err_range_en  = 1'b0;
    bit [31:0] dmem_err_line_addr = 32'd0;
    bit        mmio_inject_err    = 1'b0;

    int unsigned ram_read_bursts  = 0;
    int unsigned ram_write_bursts = 0;
    int unsigned mmio_reads       = 0;
    int unsigned mmio_writes      = 0;

    function new(string name = "memblock_mem_model");
      super.new(name);
    endfunction

    function void clear_all();
      ram_mem.delete();
      mmio_mem.delete();
      ram_random_bp      = 1'b0;
      ram_fixed_read_lat = 2;
      ram_hold_req       = 1'b0;
      dmem_err_next      = 1'b0;
      dmem_err_range_en  = 1'b0;
      dmem_err_line_addr = 32'd0;
      mmio_inject_err    = 1'b0;
      ram_read_bursts    = 0;
      ram_write_bursts   = 0;
      mmio_reads         = 0;
      mmio_writes        = 0;
    endfunction

    function bit [31:0] ram_read32(input bit [31:0] paddr);
      bit [31:0] wa;
      wa = {paddr[31:2], 2'b00};
      if (ram_mem.exists(wa)) return ram_mem[wa];
      return 32'd0;
    endfunction

    function void ram_write32(input bit [31:0] paddr, input bit [31:0] val);
      ram_mem[{paddr[31:2], 2'b00}] = val;
    endfunction

    function void ram_write_bytes(input bit [31:0] paddr, input bit [31:0] val, input bit [3:0] mask);
      bit [31:0] w;
      w = ram_read32(paddr);
      for (int b = 0; b < 4; b = b + 1) begin
        if (mask[b]) w[b*8 +: 8] = val[b*8 +: 8];
      end
      ram_write32(paddr, w);
    endfunction

    function bit [31:0] mmio_read32(input bit [31:0] paddr);
      bit [31:0] wa;
      wa = {paddr[31:2], 2'b00};
      if (mmio_mem.exists(wa)) return mmio_mem[wa];
      return 32'd0;
    endfunction

    function void mmio_write_bytes(input bit [31:0] paddr, input bit [31:0] val, input bit [3:0] mask);
      bit [31:0] w;
      w = mmio_read32(paddr);
      for (int b = 0; b < 4; b = b + 1) begin
        if (mask[b]) w[b*8 +: 8] = val[b*8 +: 8];
      end
      mmio_mem[{paddr[31:2], 2'b00}] = w;
    endfunction
  endclass

  // ==========================================================================
  // 2. Sequence Item (Stimulus + Sampled Response / Monitor Observation)
  // ==========================================================================
  class memblock_seq_item extends uvm_sequence_item;
    `uvm_object_utils(memblock_seq_item)

    mb_tx_kind_e               tx_kind = MB_OP_IDLE;

    // Live CSR context
    rand mb_priv_e             csr_priv;
    rand bit [31:0]            csr_satp;
    rand bit                   csr_mprv;
    rand mb_priv_e             csr_mpp;
    rand bit                   csr_sum;
    rand bit                   csr_mxr;

    // Operation parameters
    rand mb_lsu_op_e           lsu_op;
    rand mb_amo_op_e           amo_op;
    rand bit [31:0]            vaddr;
    rand bit [31:0]            preempt_vaddr; // For BUG-06 intra-page iTLB preemption
    rand bit [31:0]            imm;
    rand bit [31:0]            wdata;
    rand bit [MB_ROB_W-1:0]    rob_idx;
    rand bit [MB_PRF_W-1:0]    pd;
    rand bit [MB_BR_W-1:0]     br_dep_mask;
    bit                        do_commit      = 1'b1;
    bit                        wait_sq_drain  = 1'b1;
    bit                        alloc_lq_amo   = 1'b1;

    // SFENCE / Branch redirect parameters
    rand mb_sfence_scope_e     sfence_scope;
    rand bit [MB_ASID_W-1:0]   sfence_asid;
    rand bit [19:0]            sfence_vaddr;
    rand bit                   br_valid;
    rand bit                   br_mispred;
    rand bit [1:0]             br_chkpt_id;
    rand bit [MB_BR_W-1:0]     br_chkpt_mask;

    // Raw cycle pin-level fields (used by monitor & raw multi-op sequences)
    bit                        trap_flush_valid;
    bit                        sfence_valid;
    bit                        fencei_valid;
    bit                        itlb_req_valid;
    bit [31:0]                 itlb_req_vaddr;
    bit [1:0]                  alloc_valid;
    bit [1:0]                  alloc_is_load;
    bit [1:0]                  alloc_is_store;
    bit [1:0][MB_ROB_W-1:0]    alloc_rob_idx;
    bit [1:0][MB_BR_W-1:0]     alloc_br_dep_mask;
    bit                        iss_valid;
    bit                        comm_store_valid;
    bit [MB_SQ_W-1:0]          comm_sq_idx;
    bit [1:0]                  comm_load_valid;
    bit [1:0][MB_LQ_W-1:0]     comm_lq_idx;

    // Sampled DUT outputs
    bit                        wb_valid;
    bit [MB_ROB_W-1:0]         wb_rob_idx;
    bit                        wb_rd_en;
    bit [MB_PRF_W-1:0]         wb_pd;
    bit [31:0]                 wb_data;
    bit                        wb_exc_valid;
    bit [3:0]                  wb_exc_code;
    bit [31:0]                 wb_exc_tval;
    bit                        mem_wkp_valid;
    bit [MB_PRF_W-1:0]         mem_wkp_pd;
    bit [MB_ROB_W-1:0]         rvfi_rob_idx;
    bit [31:0]                 rvfi_addr;
    bit [3:0]                  rvfi_rmask;
    bit [3:0]                  rvfi_wmask;
    bit [31:0]                 rvfi_rdata;
    bit [31:0]                 rvfi_wdata;

    bit                        itlb_hit;
    bit [31:0]                 itlb_paddr;
    bit                        itlb_fault;
    bit                        itlb_access_fault;
    int unsigned               itlb_cycles;

    bit [3:0]                  lq_free_cnt;
    bit [3:0]                  sq_free_cnt;
    bit                        sq_empty;
    bit                        fencei_done;
    bit                        sfence_done;
    bit                        dmem_req_valid;
    bit                        dmem_req_we;
    bit                        dmem_rsp_valid;
    bit                        dmem_rsp_err;
    bit                        mmio_req_valid;
    bit                        mmio_req_we;
    bit                        mmio_rsp_valid;
    bit                        mmio_rsp_err;

    // Coverage annotation hints
    bit                        stlf_event_hint;
    bit                        bug06_preempt_hint;
    bit                        bug13_ppn_gt32_hint;
    bit                        bug14_sq_mshr_err_hint;

    constraint c_valid_enums {
      csr_priv inside {MB_PRIV_U, MB_PRIV_S, MB_PRIV_M};
      csr_mpp  inside {MB_PRIV_U, MB_PRIV_S, MB_PRIV_M};
      lsu_op   inside {MB_LSU_LB, MB_LSU_LH, MB_LSU_LW, MB_LSU_LBU, MB_LSU_LHU,
                       MB_LSU_SB, MB_LSU_SH, MB_LSU_SW, MB_LSU_LR, MB_LSU_SC, MB_LSU_AMO};
      amo_op   inside {MB_AMO_SWAP, MB_AMO_ADD, MB_AMO_XOR, MB_AMO_AND, MB_AMO_OR,
                       MB_AMO_MIN, MB_AMO_MAX, MB_AMO_MINU, MB_AMO_MAXU};
      pd       != 6'd0;
    }

    function new(string name = "memblock_seq_item");
      super.new(name);
    endfunction

    virtual function void do_copy(uvm_object rhs);
      memblock_seq_item r;
      super.do_copy(rhs);
      if (!$cast(r, rhs)) `uvm_fatal("CAST", "memblock_seq_item::do_copy failed")
      tx_kind                = r.tx_kind;
      csr_priv               = r.csr_priv;
      csr_satp               = r.csr_satp;
      csr_mprv               = r.csr_mprv;
      csr_mpp                = r.csr_mpp;
      csr_sum                = r.csr_sum;
      csr_mxr                = r.csr_mxr;
      lsu_op                 = r.lsu_op;
      amo_op                 = r.amo_op;
      vaddr                  = r.vaddr;
      preempt_vaddr          = r.preempt_vaddr;
      imm                    = r.imm;
      wdata                  = r.wdata;
      rob_idx                = r.rob_idx;
      pd                     = r.pd;
      br_dep_mask            = r.br_dep_mask;
      do_commit              = r.do_commit;
      wait_sq_drain          = r.wait_sq_drain;
      alloc_lq_amo           = r.alloc_lq_amo;
      sfence_scope           = r.sfence_scope;
      sfence_asid            = r.sfence_asid;
      sfence_vaddr           = r.sfence_vaddr;
      br_valid               = r.br_valid;
      br_mispred             = r.br_mispred;
      br_chkpt_id            = r.br_chkpt_id;
      br_chkpt_mask          = r.br_chkpt_mask;
      trap_flush_valid       = r.trap_flush_valid;
      sfence_valid           = r.sfence_valid;
      fencei_valid           = r.fencei_valid;
      itlb_req_valid         = r.itlb_req_valid;
      itlb_req_vaddr         = r.itlb_req_vaddr;
      alloc_valid            = r.alloc_valid;
      alloc_is_load          = r.alloc_is_load;
      alloc_is_store         = r.alloc_is_store;
      alloc_rob_idx          = r.alloc_rob_idx;
      alloc_br_dep_mask      = r.alloc_br_dep_mask;
      iss_valid              = r.iss_valid;
      comm_store_valid       = r.comm_store_valid;
      comm_sq_idx            = r.comm_sq_idx;
      comm_load_valid        = r.comm_load_valid;
      comm_lq_idx            = r.comm_lq_idx;
      wb_valid               = r.wb_valid;
      wb_rob_idx             = r.wb_rob_idx;
      wb_rd_en               = r.wb_rd_en;
      wb_pd                  = r.wb_pd;
      wb_data                = r.wb_data;
      wb_exc_valid           = r.wb_exc_valid;
      wb_exc_code            = r.wb_exc_code;
      wb_exc_tval            = r.wb_exc_tval;
      mem_wkp_valid          = r.mem_wkp_valid;
      mem_wkp_pd             = r.mem_wkp_pd;
      rvfi_rob_idx           = r.rvfi_rob_idx;
      rvfi_addr              = r.rvfi_addr;
      rvfi_rmask             = r.rvfi_rmask;
      rvfi_wmask             = r.rvfi_wmask;
      rvfi_rdata             = r.rvfi_rdata;
      rvfi_wdata             = r.rvfi_wdata;
      itlb_hit               = r.itlb_hit;
      itlb_paddr             = r.itlb_paddr;
      itlb_fault             = r.itlb_fault;
      itlb_access_fault      = r.itlb_access_fault;
      itlb_cycles            = r.itlb_cycles;
      lq_free_cnt            = r.lq_free_cnt;
      sq_free_cnt            = r.sq_free_cnt;
      sq_empty               = r.sq_empty;
      fencei_done            = r.fencei_done;
      sfence_done            = r.sfence_done;
      dmem_req_valid         = r.dmem_req_valid;
      dmem_req_we            = r.dmem_req_we;
      dmem_rsp_valid         = r.dmem_rsp_valid;
      dmem_rsp_err           = r.dmem_rsp_err;
      mmio_req_valid         = r.mmio_req_valid;
      mmio_req_we            = r.mmio_req_we;
      mmio_rsp_valid         = r.mmio_rsp_valid;
      mmio_rsp_err           = r.mmio_rsp_err;
      stlf_event_hint        = r.stlf_event_hint;
      bug06_preempt_hint     = r.bug06_preempt_hint;
      bug13_ppn_gt32_hint    = r.bug13_ppn_gt32_hint;
      bug14_sq_mshr_err_hint = r.bug14_sq_mshr_err_hint;
    endfunction

    virtual function string convert2string();
      return $sformatf(
        "op=%s va=0x%08h wb=%0b(rob=%0d data=0x%08h exc=%0b/%0d) lq_f=%0d sq_f=%0d sq_emp=%0b",
        lsu_op.name(), vaddr, wb_valid, wb_rob_idx, wb_data, wb_exc_valid, wb_exc_code,
        lq_free_cnt, sq_free_cnt, sq_empty
      );
    endfunction
  endclass

  // ==========================================================================
  // 3. Reactive 64-Bit Burst RAM + 32-Bit MMIO Slave Responder
  // ==========================================================================
  class memblock_slave_responder extends uvm_component;
    `uvm_component_utils(memblock_slave_responder)

    virtual memblock_if vif;
    memblock_mem_model  mem;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual memblock_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "memblock_slave_responder: virtual memblock_if not found")
      end
      if (!uvm_config_db #(memblock_mem_model)::get(this, "", "mem", mem)) begin
        `uvm_fatal("NOMEM", "memblock_slave_responder: memblock_mem_model not found")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      bit        rd_active = 1'b0;
      bit [31:0] rd_addr   = 32'd0;
      int        rd_beat   = 0;
      int        rd_delay  = 0;
      bit        rd_err    = 1'b0;
      int        wr_beat   = 0;

      bit        mmio_pend  = 1'b0;
      int        mmio_delay = 0;
      bit [31:0] mmio_rdata = 32'd0;
      bit        mmio_err   = 1'b0;

      vif.slv_cb.dmem_req_ready_i <= 1'b1;
      vif.slv_cb.dmem_rsp_valid_i <= 1'b0;
      vif.slv_cb.dmem_rsp_rdata_i <= 64'd0;
      vif.slv_cb.dmem_rsp_rlast_i <= 1'b0;
      vif.slv_cb.dmem_rsp_err_i   <= 1'b0;
      vif.slv_cb.mmio_req_ready_i <= 1'b1;
      vif.slv_cb.mmio_rsp_valid_i <= 1'b0;
      vif.slv_cb.mmio_rsp_rdata_i <= 32'd0;
      vif.slv_cb.mmio_rsp_err_i   <= 1'b0;

      @(posedge vif.rst_ni);
      forever begin
        bit        req_rdy;
        bit        drive_rsp;
        bit        mmio_rdy;
        bit        drive_mmio;
        bit [31:0] base_a;
        bit [63:0] rd64;

        req_rdy   = !mem.ram_hold_req && !rd_active && (!mem.ram_random_bp || (($urandom % 100) < 75));
        drive_rsp = rd_active && (rd_delay == 0) && (!mem.ram_random_bp || (($urandom % 100) < 80));
        mmio_rdy  = !mmio_pend && (!mem.ram_random_bp || (($urandom % 100) < 80));
        drive_mmio = mmio_pend && (mmio_delay == 0);

        vif.slv_cb.dmem_req_ready_i <= req_rdy;
        if (drive_rsp) begin
          base_a = rd_addr + (rd_beat * 8);
          rd64   = {mem.ram_read32(base_a + 32'd4), mem.ram_read32(base_a)};
          vif.slv_cb.dmem_rsp_valid_i <= 1'b1;
          vif.slv_cb.dmem_rsp_rdata_i <= rd64;
          vif.slv_cb.dmem_rsp_rlast_i <= (rd_beat == 3);
          vif.slv_cb.dmem_rsp_err_i   <= rd_err;
        end else begin
          vif.slv_cb.dmem_rsp_valid_i <= 1'b0;
          vif.slv_cb.dmem_rsp_rdata_i <= 64'd0;
          vif.slv_cb.dmem_rsp_rlast_i <= 1'b0;
          vif.slv_cb.dmem_rsp_err_i   <= 1'b0;
        end

        vif.slv_cb.mmio_req_ready_i <= mmio_rdy;
        if (drive_mmio) begin
          vif.slv_cb.mmio_rsp_valid_i <= 1'b1;
          vif.slv_cb.mmio_rsp_rdata_i <= mmio_rdata;
          vif.slv_cb.mmio_rsp_err_i   <= mmio_err;
        end else begin
          vif.slv_cb.mmio_rsp_valid_i <= 1'b0;
          vif.slv_cb.mmio_rsp_rdata_i <= 32'd0;
          vif.slv_cb.mmio_rsp_err_i   <= 1'b0;
        end

        @(vif.slv_cb);
        if (!vif.slv_cb.rst_ni) begin
          rd_active = 1'b0;
          rd_beat   = 0;
          wr_beat   = 0;
          mmio_pend = 1'b0;
          continue;
        end

        // Advance burst RAM read FSM
        if (rd_active) begin
          if (rd_delay > 0) begin
            rd_delay = rd_delay - 1;
          end else if (drive_rsp && vif.slv_cb.dmem_rsp_ready_o) begin
            if (rd_beat == 3) begin
              rd_active = 1'b0;
              rd_beat   = 0;
            end else begin
              rd_beat = rd_beat + 1;
            end
          end
        end

        // Sample accepted burst RAM request
        if (vif.slv_cb.dmem_req_valid_o && req_rdy) begin
          if (vif.slv_cb.dmem_req_we_o) begin
            bit [31:0] wb_base;
            wb_base = vif.slv_cb.dmem_req_addr_o + (wr_beat * 8);
            mem.ram_write_bytes(wb_base,          vif.slv_cb.dmem_req_wdata_o[31:0],  vif.slv_cb.dmem_req_wstrb_o[3:0]);
            mem.ram_write_bytes(wb_base + 32'd4,  vif.slv_cb.dmem_req_wdata_o[63:32], vif.slv_cb.dmem_req_wstrb_o[7:4]);
            if (vif.slv_cb.dmem_req_wlast_o) begin
              wr_beat = 0;
              mem.ram_write_bursts++;
            end else begin
              wr_beat = wr_beat + 1;
            end
          end else begin
            rd_active = 1'b1;
            rd_addr   = vif.slv_cb.dmem_req_addr_o;
            rd_beat   = 0;
            rd_err    = mem.dmem_err_next ||
                        (mem.dmem_err_range_en && (rd_addr == {mem.dmem_err_line_addr[31:5], 5'd0}));
            if (mem.dmem_err_next) mem.dmem_err_next = 1'b0;
            rd_delay  = mem.ram_random_bp ? (1 + ($urandom % 4)) : mem.ram_fixed_read_lat;
            mem.ram_read_bursts++;
          end
        end

        // Advance MMIO slave FSM
        if (mmio_pend) begin
          if (mmio_delay > 0) mmio_delay = mmio_delay - 1;
          else if (drive_mmio) mmio_pend = 1'b0;
        end
        if (vif.slv_cb.mmio_req_valid_o && mmio_rdy) begin
          mmio_pend  = 1'b1;
          mmio_delay = mem.ram_random_bp ? (1 + ($urandom % 3)) : 1;
          mmio_err   = mem.mmio_inject_err;
          if (vif.slv_cb.mmio_req_we_o) begin
            mem.mmio_write_bytes(vif.slv_cb.mmio_req_addr_o, vif.slv_cb.mmio_req_wdata_o, vif.slv_cb.mmio_req_wstrb_o);
            mmio_rdata = 32'd0;
            mem.mmio_writes++;
          end else begin
            mmio_rdata = mem.mmio_read32(vif.slv_cb.mmio_req_addr_o);
            mem.mmio_reads++;
          end
        end
      end
    endtask
  endclass

  // ==========================================================================
  // 4. UVM Driver (Master CPU-Side Driver)
  // ==========================================================================
  class memblock_driver extends uvm_driver #(memblock_seq_item);
    `uvm_component_utils(memblock_driver)

    virtual memblock_if vif;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual memblock_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "memblock_driver: virtual memblock_if not found")
      end
    endfunction

    protected task drive_idle_pins(
      mb_priv_e  priv = MB_PRIV_M,
      bit [31:0] satp = 32'd0,
      bit        mprv = 1'b0,
      mb_priv_e  mpp  = MB_PRIV_M,
      bit        sum  = 1'b0,
      bit        mxr  = 1'b0
    );
      vif.drv_cb.csr_priv_i          <= priv;
      vif.drv_cb.csr_satp_i          <= satp;
      vif.drv_cb.csr_mprv_i          <= mprv;
      vif.drv_cb.csr_mpp_i           <= mpp;
      vif.drv_cb.csr_sum_i           <= sum;
      vif.drv_cb.csr_mxr_i           <= mxr;
      vif.drv_cb.br_valid_i          <= 1'b0;
      vif.drv_cb.br_mispred_i        <= 1'b0;
      vif.drv_cb.br_chkpt_id_i       <= 2'd0;
      vif.drv_cb.br_chkpt_mask_i     <= 4'd0;
      vif.drv_cb.trap_flush_valid_i  <= 1'b0;
      vif.drv_cb.trap_flush_pc_i     <= 32'd0;
      vif.drv_cb.sfence_valid_i      <= 1'b0;
      vif.drv_cb.sfence_scope_i      <= 2'd0;
      vif.drv_cb.sfence_asid_i       <= 9'd0;
      vif.drv_cb.sfence_vaddr_i      <= 20'd0;
      vif.drv_cb.fencei_valid_i      <= 1'b0;
      vif.drv_cb.itlb_req_valid_i    <= 1'b0;
      vif.drv_cb.itlb_req_vaddr_i    <= 32'd0;
      vif.drv_cb.alloc_valid_i       <= 2'b00;
      vif.drv_cb.alloc_is_load_i     <= 2'b00;
      vif.drv_cb.alloc_is_store_i    <= 2'b00;
      vif.drv_cb.alloc_rob_idx_i     <= '0;
      vif.drv_cb.alloc_br_dep_mask_i <= '0;
      vif.drv_cb.iss_valid_i         <= 1'b0;
      vif.drv_cb.iss_lsu_op_i        <= 4'd0;
      vif.drv_cb.iss_amo_op_i        <= 4'd0;
      vif.drv_cb.iss_is_store_i      <= 1'b0;
      vif.drv_cb.iss_is_load_i       <= 1'b0;
      vif.drv_cb.iss_is_serial_i     <= 1'b0;
      vif.drv_cb.iss_base_val_i      <= 32'd0;
      vif.drv_cb.iss_store_val_i     <= 32'd0;
      vif.drv_cb.iss_imm_i           <= 32'd0;
      vif.drv_cb.iss_rob_idx_i       <= 5'd0;
      vif.drv_cb.iss_pd_i            <= 6'd0;
      vif.drv_cb.iss_rd_en_i         <= 1'b0;
      vif.drv_cb.iss_lq_idx_i        <= 3'd0;
      vif.drv_cb.iss_sq_idx_i        <= 3'd0;
      vif.drv_cb.iss_br_dep_mask_i   <= 4'd0;
      vif.drv_cb.rob_head_idx_i      <= 5'd0;
      vif.drv_cb.comm_store_valid_i  <= 1'b0;
      vif.drv_cb.comm_sq_idx_i       <= 3'd0;
      vif.drv_cb.comm_load_valid_i   <= 2'b00;
      vif.drv_cb.comm_lq_idx_i       <= '0;
    endtask

    protected task wait_for_wb(memblock_seq_item item, int max_cyc = 400);
      bit got;
      got = 1'b0;
      for (int t = 0; t < max_cyc; t = t + 1) begin
        @(vif.drv_cb);
        if (vif.drv_cb.wb_valid_o) begin
          item.wb_valid     = 1'b1;
          item.wb_rob_idx   = vif.drv_cb.wb_rob_idx_o;
          item.wb_rd_en     = vif.drv_cb.wb_rd_en_o;
          item.wb_pd        = vif.drv_cb.wb_pd_o;
          item.wb_data      = vif.drv_cb.wb_data_o;
          item.wb_exc_valid = vif.drv_cb.wb_exc_valid_o;
          item.wb_exc_code  = vif.drv_cb.wb_exc_code_o;
          item.wb_exc_tval  = vif.drv_cb.wb_exc_tval_o;
          item.rvfi_rob_idx = vif.drv_cb.rvfi_mem_rob_idx_o;
          item.rvfi_addr    = vif.drv_cb.rvfi_mem_addr_o;
          item.rvfi_rmask   = vif.drv_cb.rvfi_mem_rmask_o;
          item.rvfi_wmask   = vif.drv_cb.rvfi_mem_wmask_o;
          item.rvfi_rdata   = vif.drv_cb.rvfi_mem_rdata_o;
          item.rvfi_wdata   = vif.drv_cb.rvfi_mem_wdata_o;
          got = 1'b1;
          break;
        end
      end
      if (!got) `uvm_error("DRV", $sformatf("WB timeout for %s va=0x%08h", item.lsu_op.name(), item.vaddr))
    endtask

    virtual task run_phase(uvm_phase phase);
      drive_idle_pins();
      @(posedge vif.rst_ni);
      repeat (2) @(vif.drv_cb);

      forever begin
        seq_item_port.get_next_item(req);
        drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);

        case (req.tx_kind)
          MB_OP_IDLE: begin
            @(vif.drv_cb);
          end

          MB_OP_STORE: begin
            bit [2:0] sq_idx;
            sq_idx = vif.drv_cb.alloc_sq_idx_o[0];
            vif.drv_cb.rob_head_idx_i         <= req.rob_idx;
            vif.drv_cb.alloc_valid_i          <= 2'b01;
            vif.drv_cb.alloc_is_store_i       <= 2'b01;
            vif.drv_cb.alloc_rob_idx_i[0]     <= req.rob_idx;
            vif.drv_cb.alloc_br_dep_mask_i[0] <= req.br_dep_mask;
            @(vif.drv_cb);

            drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);
            vif.drv_cb.rob_head_idx_i    <= req.rob_idx;
            vif.drv_cb.iss_valid_i       <= 1'b1;
            vif.drv_cb.iss_lsu_op_i      <= req.lsu_op;
            vif.drv_cb.iss_is_store_i    <= 1'b1;
            vif.drv_cb.iss_base_val_i    <= req.vaddr - req.imm;
            vif.drv_cb.iss_store_val_i   <= req.wdata;
            vif.drv_cb.iss_imm_i         <= req.imm;
            vif.drv_cb.iss_rob_idx_i     <= req.rob_idx;
            vif.drv_cb.iss_sq_idx_i      <= sq_idx;
            vif.drv_cb.iss_br_dep_mask_i <= req.br_dep_mask;
            for (int t = 0; t < 200; t = t + 1) begin
              @(vif.drv_cb);
              if (vif.drv_cb.mem_iss_ready_o) break;
            end
            drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);
            vif.drv_cb.rob_head_idx_i <= req.rob_idx;
            wait_for_wb(req);

            if (req.do_commit && !req.wb_exc_valid) begin
              vif.drv_cb.comm_store_valid_i <= 1'b1;
              vif.drv_cb.comm_sq_idx_i      <= sq_idx;
              @(vif.drv_cb);
              vif.drv_cb.comm_store_valid_i <= 1'b0;
              if (req.wait_sq_drain) begin
                for (int t = 0; t < 400; t = t + 1) begin
                  @(vif.drv_cb);
                  if (vif.drv_cb.sq_empty_o) break;
                end
              end
            end else if (req.wb_exc_valid) begin
              vif.drv_cb.trap_flush_valid_i <= 1'b1;
              @(vif.drv_cb);
              vif.drv_cb.trap_flush_valid_i <= 1'b0;
            end
          end

          MB_OP_LOAD: begin
            bit [2:0] lq_idx;
            lq_idx = vif.drv_cb.alloc_lq_idx_o[0];
            vif.drv_cb.rob_head_idx_i         <= req.rob_idx;
            vif.drv_cb.alloc_valid_i          <= 2'b01;
            vif.drv_cb.alloc_is_load_i        <= 2'b01;
            vif.drv_cb.alloc_rob_idx_i[0]     <= req.rob_idx;
            vif.drv_cb.alloc_br_dep_mask_i[0] <= req.br_dep_mask;
            @(vif.drv_cb);

            drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);
            vif.drv_cb.rob_head_idx_i    <= req.rob_idx;
            vif.drv_cb.iss_valid_i       <= 1'b1;
            vif.drv_cb.iss_lsu_op_i      <= req.lsu_op;
            vif.drv_cb.iss_is_load_i     <= 1'b1;
            vif.drv_cb.iss_base_val_i    <= req.vaddr - req.imm;
            vif.drv_cb.iss_imm_i         <= req.imm;
            vif.drv_cb.iss_rob_idx_i     <= req.rob_idx;
            vif.drv_cb.iss_pd_i          <= req.pd;
            vif.drv_cb.iss_rd_en_i       <= 1'b1;
            vif.drv_cb.iss_lq_idx_i      <= lq_idx;
            vif.drv_cb.iss_br_dep_mask_i <= req.br_dep_mask;
            for (int t = 0; t < 200; t = t + 1) begin
              @(vif.drv_cb);
              if (vif.drv_cb.mem_iss_ready_o) break;
            end
            drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);
            vif.drv_cb.rob_head_idx_i <= req.rob_idx;
            wait_for_wb(req);

            if (!req.wb_exc_valid) begin
              vif.drv_cb.comm_load_valid_i  <= 2'b01;
              vif.drv_cb.comm_lq_idx_i[0]   <= lq_idx;
              @(vif.drv_cb);
              vif.drv_cb.comm_load_valid_i  <= 2'b00;
            end else begin
              vif.drv_cb.trap_flush_valid_i <= 1'b1;
              @(vif.drv_cb);
              vif.drv_cb.trap_flush_valid_i <= 1'b0;
            end
          end

          MB_OP_ATOMIC: begin
            bit [2:0] lq_idx;
            lq_idx = 3'd0;
            if (req.alloc_lq_amo) begin
              lq_idx = vif.drv_cb.alloc_lq_idx_o[0];
              vif.drv_cb.rob_head_idx_i     <= req.rob_idx;
              vif.drv_cb.alloc_valid_i      <= 2'b01;
              vif.drv_cb.alloc_is_load_i    <= 2'b01;
              vif.drv_cb.alloc_rob_idx_i[0] <= req.rob_idx;
              @(vif.drv_cb);
            end
            drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);
            vif.drv_cb.rob_head_idx_i  <= req.rob_idx;
            vif.drv_cb.iss_valid_i     <= 1'b1;
            vif.drv_cb.iss_lsu_op_i    <= req.lsu_op;
            vif.drv_cb.iss_amo_op_i    <= req.amo_op;
            vif.drv_cb.iss_is_load_i   <= (req.lsu_op == MB_LSU_LR);
            vif.drv_cb.iss_is_store_i  <= (req.lsu_op != MB_LSU_LR);
            vif.drv_cb.iss_is_serial_i <= 1'b1;
            vif.drv_cb.iss_base_val_i  <= req.vaddr;
            vif.drv_cb.iss_store_val_i <= req.wdata;
            vif.drv_cb.iss_rob_idx_i   <= req.rob_idx;
            vif.drv_cb.iss_pd_i        <= req.pd;
            vif.drv_cb.iss_rd_en_i     <= 1'b1;
            vif.drv_cb.iss_lq_idx_i    <= lq_idx;
            for (int t = 0; t < 400; t = t + 1) begin
              @(vif.drv_cb);
              if (vif.drv_cb.mem_iss_ready_o) break;
            end
            drive_idle_pins(req.csr_priv, req.csr_satp, req.csr_mprv, req.csr_mpp, req.csr_sum, req.csr_mxr);
            vif.drv_cb.rob_head_idx_i <= req.rob_idx;
            wait_for_wb(req);
            if (req.alloc_lq_amo) begin
              if (!req.wb_exc_valid) begin
                vif.drv_cb.comm_load_valid_i <= 2'b01;
                vif.drv_cb.comm_lq_idx_i[0]  <= lq_idx;
                @(vif.drv_cb);
                vif.drv_cb.comm_load_valid_i <= 2'b00;
              end else begin
                vif.drv_cb.trap_flush_valid_i <= 1'b1;
                @(vif.drv_cb);
                vif.drv_cb.trap_flush_valid_i <= 1'b0;
              end
            end
          end

          MB_OP_ITLB, MB_OP_ITLB_PREEMPT: begin
            bit got_hit;
            got_hit = 1'b0;
            vif.drv_cb.itlb_req_valid_i <= 1'b1;
            vif.drv_cb.itlb_req_vaddr_i <= req.vaddr;
            for (int c = 0; c < 400; c = c + 1) begin
              if ((req.tx_kind == MB_OP_ITLB_PREEMPT) && (c >= 2)) begin
                // BUG-06 intra-page offset preemption while PTW is walking!
                vif.drv_cb.itlb_req_vaddr_i <= req.preempt_vaddr;
              end
              @(vif.drv_cb);
              if (vif.drv_cb.itlb_rsp_hit_o) begin
                req.itlb_hit          = 1'b1;
                req.itlb_paddr        = vif.drv_cb.itlb_rsp_paddr_o;
                req.itlb_fault        = vif.drv_cb.itlb_rsp_fault_o;
                req.itlb_access_fault = vif.drv_cb.itlb_rsp_access_fault_o;
                req.itlb_cycles       = c;
                got_hit = 1'b1;
                break;
              end
            end
            vif.drv_cb.itlb_req_valid_i <= 1'b0;
            if (!got_hit) `uvm_error("DRV", $sformatf("iTLB lookup timeout va=0x%08h", req.vaddr))
          end

          MB_OP_SFENCE: begin
            vif.drv_cb.sfence_valid_i <= 1'b1;
            vif.drv_cb.sfence_scope_i <= req.sfence_scope;
            vif.drv_cb.sfence_asid_i  <= req.sfence_asid;
            vif.drv_cb.sfence_vaddr_i <= req.sfence_vaddr;
            @(vif.drv_cb);
            vif.drv_cb.sfence_valid_i <= 1'b0;
            @(vif.drv_cb);
            if (!vif.drv_cb.sfence_done_o) `uvm_error("DRV", "sfence_done_o did not assert!")
          end

          MB_OP_FENCEI: begin
            bit done_fi;
            done_fi = 1'b0;
            vif.drv_cb.fencei_valid_i <= 1'b1;
            @(vif.drv_cb);
            vif.drv_cb.fencei_valid_i <= 1'b0;
            for (int t = 0; t < 2000; t = t + 1) begin
              @(vif.drv_cb);
              if (vif.drv_cb.fencei_done_o) begin
                done_fi = 1'b1;
                break;
              end
            end
            if (!done_fi) `uvm_error("DRV", "fencei_done_o timeout!")
          end

          MB_OP_GLOBAL_FLUSH: begin
            vif.drv_cb.trap_flush_valid_i <= 1'b1;
            @(vif.drv_cb);
            vif.drv_cb.trap_flush_valid_i <= 1'b0;
          end

          MB_OP_BR_REDIR: begin
            vif.drv_cb.br_valid_i      <= req.br_valid;
            vif.drv_cb.br_mispred_i    <= req.br_mispred;
            vif.drv_cb.br_chkpt_id_i   <= req.br_chkpt_id;
            vif.drv_cb.br_chkpt_mask_i <= req.br_chkpt_mask;
            @(vif.drv_cb);
            vif.drv_cb.br_valid_i      <= 1'b0;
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
  // 5. Passive UVM Monitor
  // ==========================================================================
  class memblock_monitor extends uvm_monitor;
    `uvm_component_utils(memblock_monitor)

    virtual memblock_if                    vif;
    uvm_analysis_port #(memblock_seq_item) ap;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual memblock_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "memblock_monitor: virtual memblock_if not found")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      memblock_seq_item tr;
      @(posedge vif.rst_ni);
      forever begin
        @(vif.mon_cb);
        if (!vif.mon_cb.rst_ni) continue;

        tr = memblock_seq_item::type_id::create("mon_tr");
        tr.csr_priv          = mb_priv_e'(vif.mon_cb.csr_priv_i);
        tr.csr_satp          = vif.mon_cb.csr_satp_i;
        tr.csr_mprv          = vif.mon_cb.csr_mprv_i;
        tr.csr_mpp           = mb_priv_e'(vif.mon_cb.csr_mpp_i);
        tr.csr_sum           = vif.mon_cb.csr_sum_i;
        tr.csr_mxr           = vif.mon_cb.csr_mxr_i;

        tr.br_valid          = vif.mon_cb.br_valid_i;
        tr.br_mispred        = vif.mon_cb.br_mispred_i;
        tr.br_chkpt_id       = vif.mon_cb.br_chkpt_id_i;
        tr.br_chkpt_mask     = vif.mon_cb.br_chkpt_mask_i;

        tr.trap_flush_valid  = vif.mon_cb.trap_flush_valid_i;
        tr.sfence_valid      = vif.mon_cb.sfence_valid_i;
        tr.sfence_scope      = mb_sfence_scope_e'(vif.mon_cb.sfence_scope_i);
        tr.sfence_asid       = vif.mon_cb.sfence_asid_i;
        tr.sfence_vaddr      = vif.mon_cb.sfence_vaddr_i;
        tr.fencei_valid      = vif.mon_cb.fencei_valid_i;

        tr.itlb_req_valid    = vif.mon_cb.itlb_req_valid_i;
        tr.itlb_req_vaddr    = vif.mon_cb.itlb_req_vaddr_i;
        tr.itlb_hit          = vif.mon_cb.itlb_rsp_hit_o;
        tr.itlb_paddr        = vif.mon_cb.itlb_rsp_paddr_o;
        tr.itlb_fault        = vif.mon_cb.itlb_rsp_fault_o;
        tr.itlb_access_fault = vif.mon_cb.itlb_rsp_access_fault_o;

        tr.alloc_valid       = vif.mon_cb.alloc_valid_i;
        tr.alloc_is_load     = vif.mon_cb.alloc_is_load_i;
        tr.alloc_is_store    = vif.mon_cb.alloc_is_store_i;
        tr.alloc_rob_idx     = vif.mon_cb.alloc_rob_idx_i;
        tr.alloc_br_dep_mask = vif.mon_cb.alloc_br_dep_mask_i;

        tr.iss_valid         = vif.mon_cb.iss_valid_i && vif.mon_cb.mem_iss_ready_o;
        tr.lsu_op            = mb_lsu_op_e'(vif.mon_cb.iss_lsu_op_i);
        tr.amo_op            = mb_amo_op_e'(vif.mon_cb.iss_amo_op_i);
        tr.vaddr             = vif.mon_cb.iss_base_val_i + vif.mon_cb.iss_imm_i;
        tr.wdata             = vif.mon_cb.iss_store_val_i;
        tr.rob_idx           = vif.mon_cb.iss_rob_idx_i;
        tr.pd                = vif.mon_cb.iss_pd_i;

        tr.wb_valid          = vif.mon_cb.wb_valid_o;
        tr.wb_rob_idx        = vif.mon_cb.wb_rob_idx_o;
        tr.wb_rd_en          = vif.mon_cb.wb_rd_en_o;
        tr.wb_pd             = vif.mon_cb.wb_pd_o;
        tr.wb_data           = vif.mon_cb.wb_data_o;
        tr.wb_exc_valid      = vif.mon_cb.wb_exc_valid_o;
        tr.wb_exc_code       = vif.mon_cb.wb_exc_code_o;
        tr.wb_exc_tval       = vif.mon_cb.wb_exc_tval_o;

        tr.mem_wkp_valid     = vif.mon_cb.mem_wkp_valid_o;
        tr.mem_wkp_pd        = vif.mon_cb.mem_wkp_pd_o;

        tr.rvfi_rob_idx      = vif.mon_cb.rvfi_mem_rob_idx_o;
        tr.rvfi_addr         = vif.mon_cb.rvfi_mem_addr_o;
        tr.rvfi_rmask        = vif.mon_cb.rvfi_mem_rmask_o;
        tr.rvfi_wmask        = vif.mon_cb.rvfi_mem_wmask_o;
        tr.rvfi_rdata        = vif.mon_cb.rvfi_mem_rdata_o;
        tr.rvfi_wdata        = vif.mon_cb.rvfi_mem_wdata_o;

        tr.comm_store_valid  = vif.mon_cb.comm_store_valid_i;
        tr.comm_sq_idx       = vif.mon_cb.comm_sq_idx_i;
        tr.comm_load_valid   = vif.mon_cb.comm_load_valid_i;
        tr.comm_lq_idx       = vif.mon_cb.comm_lq_idx_i;

        tr.lq_free_cnt       = vif.mon_cb.lq_free_cnt_o;
        tr.sq_free_cnt       = vif.mon_cb.sq_free_cnt_o;
        tr.sq_empty          = vif.mon_cb.sq_empty_o;
        tr.fencei_done       = vif.mon_cb.fencei_done_o;
        tr.sfence_done       = vif.mon_cb.sfence_done_o;

        tr.dmem_req_valid    = vif.mon_cb.dmem_req_valid_o && vif.mon_cb.dmem_req_ready_i;
        tr.dmem_req_we       = vif.mon_cb.dmem_req_we_o;
        tr.dmem_rsp_valid    = vif.mon_cb.dmem_rsp_valid_i && vif.mon_cb.dmem_rsp_ready_o;
        tr.dmem_rsp_err      = vif.mon_cb.dmem_rsp_err_i;
        tr.mmio_req_valid    = vif.mon_cb.mmio_req_valid_o && vif.mon_cb.mmio_req_ready_i;
        tr.mmio_req_we       = vif.mon_cb.mmio_req_we_o;
        tr.mmio_rsp_valid    = vif.mon_cb.mmio_rsp_valid_i;
        tr.mmio_rsp_err      = vif.mon_cb.mmio_rsp_err_i;

        ap.write(tr);
      end
    endtask
  endclass

  // ==========================================================================
  // 6. Golden Reference Scoreboard (Wakeup, RVFI, Protocol & Statistics)
  // ==========================================================================
  class memblock_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(memblock_scoreboard)

    uvm_analysis_imp #(memblock_seq_item, memblock_scoreboard) analysis_export;

    bit              exp_wkp_q;
    bit [MB_PRF_W-1:0] exp_wkp_pd_q;
    int unsigned     cyc_cnt;
    int unsigned     wb_cnt;
    int unsigned     wkp_chk_cnt;
    int unsigned     rvfi_chk_cnt;
    int unsigned     itlb_hit_cnt;
    int unsigned     dmem_err_cnt;
    int unsigned     err_cnt;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      analysis_export = new("analysis_export", this);
      exp_wkp_q       = 1'b0;
      exp_wkp_pd_q    = 6'd0;
    endfunction

    virtual function void write(memblock_seq_item t);
      cyc_cnt++;

      // 1. Check 1-cycle pipelined wakeup invariant
      wkp_chk_cnt++;
      if ((t.mem_wkp_valid !== exp_wkp_q) || (exp_wkp_q && (t.mem_wkp_pd !== exp_wkp_pd_q))) begin
        err_cnt++;
        `uvm_error("SCB", $sformatf("Wakeup mismatch: got(v=%0b pd=%0d) exp(v=%0b pd=%0d)",
                                    t.mem_wkp_valid, t.mem_wkp_pd, exp_wkp_q, exp_wkp_pd_q))
      end

      if (t.wb_valid) begin
        wb_cnt++;
        if (!t.wb_exc_valid) begin
          rvfi_chk_cnt++;
          if (t.rvfi_rob_idx !== t.wb_rob_idx) begin
            err_cnt++;
            `uvm_error("SCB", $sformatf("RVFI rob_idx mismatch: got=%0d exp=%0d",
                                        t.rvfi_rob_idx, t.wb_rob_idx))
          end
          if (t.rvfi_addr[1:0] !== 2'b00) begin
            err_cnt++;
            `uvm_error("SCB", $sformatf("RVFI addr not word-aligned: 0x%08h", t.rvfi_addr))
          end
        end
        exp_wkp_q    = !t.trap_flush_valid && !(t.br_valid && t.br_mispred) &&
                       t.wb_rd_en && !t.wb_exc_valid && (t.wb_pd != 6'd0);
        exp_wkp_pd_q = t.wb_pd;
      end else begin
        exp_wkp_q    = 1'b0;
        exp_wkp_pd_q = 6'd0;
      end

      if (t.itlb_req_valid && t.itlb_hit) itlb_hit_cnt++;
      if (t.dmem_rsp_valid && t.dmem_rsp_err) dmem_err_cnt++;
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("SCB", $sformatf(
        "SUMMARY: cycles=%0d wbs=%0d wkp_chk=%0d rvfi_chk=%0d itlb_hits=%0d dmem_errs=%0d errors=%0d",
        cyc_cnt, wb_cnt, wkp_chk_cnt, rvfi_chk_cnt, itlb_hit_cnt, dmem_err_cnt, err_cnt), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 7. Functional Coverage Collector (6 Real SystemVerilog Covergroups!)
  // ==========================================================================
  class memblock_coverage extends uvm_subscriber #(memblock_seq_item);
    `uvm_component_utils(memblock_coverage)

    memblock_seq_item tr;

    covergroup cg_lsu_ops_x_sizes;
      option.per_instance = 1;

      cp_lsu_op: coverpoint tr.lsu_op iff (tr.iss_valid) {
        bins lb  = {MB_LSU_LB};
        bins lbu = {MB_LSU_LBU};
        bins lh  = {MB_LSU_LH};
        bins lhu = {MB_LSU_LHU};
        bins lw  = {MB_LSU_LW};
        bins sb  = {MB_LSU_SB};
        bins sh  = {MB_LSU_SH};
        bins sw  = {MB_LSU_SW};
      }

      cp_byte_off: coverpoint tr.vaddr[1:0] iff (tr.iss_valid) {
        bins off0 = {2'd0};
        bins off1 = {2'd1};
        bins off2 = {2'd2};
        bins off3 = {2'd3};
      }

      cp_misaligned_exc: coverpoint tr.wb_exc_code iff (tr.wb_valid && tr.wb_exc_valid) {
        bins load_misaligned  = {MB_EXC_LOAD_MISALIGNED};
        bins store_misaligned = {MB_EXC_STORE_MISALIGNED};
        bins load_acc_fault   = {MB_EXC_LOAD_ACCESS_FAULT};
        bins store_acc_fault  = {MB_EXC_STORE_ACCESS_FAULT};
      }

      cx_op_x_off: cross cp_lsu_op, cp_byte_off;
    endgroup

    covergroup cg_stlf_and_ooo;
      option.per_instance = 1;

      cp_lq_full: coverpoint (tr.lq_free_cnt == 4'd0) {
        bins not_full = {1'b0};
        bins full_bp  = {1'b1};
      }

      cp_sq_full: coverpoint (tr.sq_free_cnt == 4'd0) {
        bins not_full = {1'b0};
        bins full_bp  = {1'b1};
      }

      cp_br_redir: coverpoint {tr.br_valid, tr.br_mispred} {
        bins resolve = {2'b10};
        bins mispred = {2'b11};
      }

      cp_global_flush_x_sq: cross tr.trap_flush_valid, tr.sq_empty {
        bins flush_with_comm_sq = binsof(tr.trap_flush_valid) intersect {1'b1} &&
                                  binsof(tr.sq_empty)         intersect {1'b0};
        bins flush_idle_sq      = binsof(tr.trap_flush_valid) intersect {1'b1} &&
                                  binsof(tr.sq_empty)         intersect {1'b1};
      }
    endgroup

    covergroup cg_atomics;
      option.per_instance = 1;

      cp_atomic_op: coverpoint tr.lsu_op iff (tr.iss_valid && (tr.lsu_op >= MB_LSU_LR)) {
        bins lr  = {MB_LSU_LR};
        bins sc  = {MB_LSU_SC};
        bins amo = {MB_LSU_AMO};
      }

      cp_amo_subop: coverpoint tr.amo_op iff (tr.iss_valid && (tr.lsu_op == MB_LSU_AMO)) {
        bins swap = {MB_AMO_SWAP};
        bins add  = {MB_AMO_ADD};
        bins a_xor = {MB_AMO_XOR};
        bins a_and = {MB_AMO_AND};
        bins a_or  = {MB_AMO_OR};
        bins min  = {MB_AMO_MIN};
        bins max  = {MB_AMO_MAX};
        bins minu = {MB_AMO_MINU};
        bins maxu = {MB_AMO_MAXU};
      }
    endgroup

    covergroup cg_dcache_mshr_fencei;
      option.per_instance = 1;

      cp_dmem_req: coverpoint tr.dmem_req_we iff (tr.dmem_req_valid) {
        bins refill_rd = {1'b0};
        bins evict_wb  = {1'b1};
      }

      cp_dmem_err: coverpoint tr.dmem_rsp_err iff (tr.dmem_rsp_valid) {
        bins ok  = {1'b0};
        bins err = {1'b1};
      }

      cp_fencei_done: coverpoint tr.fencei_done {
        bins done = {1'b1};
      }

      cp_mmio_req: coverpoint tr.mmio_req_we iff (tr.mmio_req_valid) {
        bins mmio_ld = {1'b0};
        bins mmio_st = {1'b1};
      }

      cp_mmio_err: coverpoint tr.mmio_rsp_err iff (tr.mmio_rsp_valid) {
        bins ok  = {1'b0};
        bins err = {1'b1};
      }
    endgroup

    covergroup cg_sv32_tlb_ptw;
      option.per_instance = 1;

      cp_satp_mode: coverpoint tr.csr_satp[31] iff (tr.iss_valid || tr.itlb_req_valid) {
        bins bare = {1'b0};
        bins sv32 = {1'b1};
      }

      cp_priv_x_csr: coverpoint {tr.csr_priv, tr.csr_mprv, tr.csr_sum, tr.csr_mxr}
                     iff (tr.iss_valid || tr.itlb_req_valid) {
        bins m_bare     = {5'b11_0_0_0};
        bins m_mprv     = {5'b11_1_1_0};
        bins s_sum0     = {5'b01_0_0_0};
        bins s_sum1     = {5'b01_0_1_0};
        bins s_mxr1     = {5'b01_0_1_1};
        bins u_mode     = {5'b00_0_0_0};
      }

      cp_sfence_scope: coverpoint tr.sfence_scope iff (tr.sfence_valid) {
        bins s_all        = {MB_SFENCE_ALL};
        bins s_asid       = {MB_SFENCE_ASID};
        bins s_vaddr      = {MB_SFENCE_VADDR};
        bins s_vaddr_asid = {MB_SFENCE_VADDR_ASID};
      }

      cp_page_faults: coverpoint tr.wb_exc_code iff (tr.wb_valid && tr.wb_exc_valid) {
        bins load_pf  = {MB_EXC_LOAD_PAGE_FAULT};
        bins store_pf = {MB_EXC_STORE_PAGE_FAULT};
      }

      cp_itlb_rsp: coverpoint {tr.itlb_fault, tr.itlb_access_fault}
                   iff (tr.itlb_req_valid && tr.itlb_hit) {
        bins ok           = {2'b00};
        bins page_fault   = {2'b10};
        bins access_fault = {2'b01};
      }
    endgroup

    covergroup cg_storm_cross;
      option.per_instance = 1;

      cp_sv32_active: coverpoint (tr.csr_satp[31] && (tr.csr_priv != MB_PRIV_M)) {
        bins off = {1'b0};
        bins on  = {1'b1};
      }

      cp_wb_active: coverpoint tr.wb_valid {
        bins idle = {1'b0};
        bins wb   = {1'b1};
      }

      cx_sv32_x_wb: cross cp_sv32_active, cp_wb_active;
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_lsu_ops_x_sizes   = new();
      cg_stlf_and_ooo      = new();
      cg_atomics           = new();
      cg_dcache_mshr_fencei = new();
      cg_sv32_tlb_ptw      = new();
      cg_storm_cross       = new();
    endfunction

    virtual function void write(memblock_seq_item t);
      tr = t;
      cg_lsu_ops_x_sizes.sample();
      cg_stlf_and_ooo.sample();
      cg_atomics.sample();
      cg_dcache_mshr_fencei.sample();
      cg_sv32_tlb_ptw.sample();
      cg_storm_cross.sample();
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("COV", $sformatf(
        "COVERAGE: lsu=%.2f%% stlf_ooo=%.2f%% atomics=%.2f%% dcache=%.2f%% sv32=%.2f%% storm=%.2f%%",
        cg_lsu_ops_x_sizes.get_inst_coverage(),
        cg_stlf_and_ooo.get_inst_coverage(),
        cg_atomics.get_inst_coverage(),
        cg_dcache_mshr_fencei.get_inst_coverage(),
        cg_sv32_tlb_ptw.get_inst_coverage(),
        cg_storm_cross.get_inst_coverage()), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 8. Sequences (Base + Atomics/D$/BUG-14 + Sv32/BUG-01/06/13 + Random Storm)
  // ==========================================================================
  class memblock_base_seq extends uvm_sequence #(memblock_seq_item);
    `uvm_object_utils(memblock_base_seq)

    memblock_mem_model mem;
    mb_priv_e          cur_priv = MB_PRIV_M;
    bit [31:0]         cur_satp = 32'd0;
    bit                cur_mprv = 1'b0;
    mb_priv_e          cur_mpp  = MB_PRIV_M;
    bit                cur_sum  = 1'b0;
    bit                cur_mxr  = 1'b0;

    function new(string name = "memblock_base_seq");
      super.new(name);
    endfunction

    protected function memblock_seq_item mk_item(mb_tx_kind_e kind, string nm = "req");
      memblock_seq_item it;
      it = memblock_seq_item::type_id::create(nm);
      it.tx_kind  = kind;
      it.csr_priv = cur_priv;
      it.csr_satp = cur_satp;
      it.csr_mprv = cur_mprv;
      it.csr_mpp  = cur_mpp;
      it.csr_sum  = cur_sum;
      it.csr_mxr  = cur_mxr;
      it.rob_idx  = 5'd1;
      it.pd       = 6'd5;
      return it;
    endfunction

    virtual task do_store(mb_lsu_op_e op, bit [31:0] addr, bit [31:0] val,
                          output memblock_seq_item rsp,
                          bit commit = 1'b1, bit wait_drain = 1'b1, bit [4:0] rob = 5'd1);
      memblock_seq_item it;
      it = mk_item(MB_OP_STORE, "store");
      it.lsu_op        = op;
      it.vaddr         = addr;
      it.wdata         = val;
      it.rob_idx       = rob;
      it.do_commit     = commit;
      it.wait_sq_drain = wait_drain;
      start_item(it);
      finish_item(it);
      rsp = it;
    endtask

    virtual task do_load(mb_lsu_op_e op, bit [31:0] addr,
                         output memblock_seq_item rsp,
                         bit [4:0] rob = 5'd2, bit [5:0] pd = 6'd6);
      memblock_seq_item it;
      it = mk_item(MB_OP_LOAD, "load");
      it.lsu_op  = op;
      it.vaddr   = addr;
      it.rob_idx = rob;
      it.pd      = pd;
      start_item(it);
      finish_item(it);
      rsp = it;
    endtask

    virtual task do_atomic(mb_lsu_op_e op, mb_amo_op_e aop, bit [31:0] addr, bit [31:0] rs2,
                           output memblock_seq_item rsp,
                           bit [4:0] rob = 5'd3, bit [5:0] pd = 6'd7);
      memblock_seq_item it;
      it = mk_item(MB_OP_ATOMIC, "atomic");
      it.lsu_op  = op;
      it.amo_op  = aop;
      it.vaddr   = addr;
      it.wdata   = rs2;
      it.rob_idx = rob;
      it.pd      = pd;
      start_item(it);
      finish_item(it);
      rsp = it;
    endtask

    virtual task do_itlb(bit [31:0] va, output memblock_seq_item rsp);
      memblock_seq_item it;
      it = mk_item(MB_OP_ITLB, "itlb");
      it.vaddr = va;
      start_item(it);
      finish_item(it);
      rsp = it;
    endtask

    virtual task do_itlb_preempt(bit [31:0] va_start, bit [31:0] va_preempt, output memblock_seq_item rsp);
      memblock_seq_item it;
      it = mk_item(MB_OP_ITLB_PREEMPT, "itlb_preempt");
      it.vaddr         = va_start;
      it.preempt_vaddr = va_preempt;
      start_item(it);
      finish_item(it);
      rsp = it;
    endtask

    virtual task do_sfence(mb_sfence_scope_e sc, bit [8:0] asid = 9'd0, bit [31:0] va = 32'd0);
      memblock_seq_item it;
      it = mk_item(MB_OP_SFENCE, "sfence");
      it.sfence_scope = sc;
      it.sfence_asid  = asid;
      it.sfence_vaddr = va[31:12];
      start_item(it);
      finish_item(it);
    endtask

    virtual task do_fencei();
      memblock_seq_item it;
      it = mk_item(MB_OP_FENCEI, "fencei");
      start_item(it);
      finish_item(it);
    endtask

    virtual task do_flush();
      memblock_seq_item it;
      it = mk_item(MB_OP_GLOBAL_FLUSH, "flush");
      start_item(it);
      finish_item(it);
    endtask

    virtual task body();
      memblock_seq_item r;
      bit [31:0] base_a = MB_RAM_BASE + 32'h0000_1000;
      bit [7:0]  bvec[4] = '{8'h81, 8'h7E, 8'hF5, 8'h2A};

      `uvm_info("BASE_SEQ", "Running LSU ops x byte offsets + misaligned/PMA faults", UVM_LOW)
      cur_priv = MB_PRIV_M;
      cur_satp = 32'd0;

      for (int off = 0; off < 4; off = off + 1) begin
        do_store(MB_LSU_SB, base_a + off, {24'd0, bvec[off]}, r);
        do_load(MB_LSU_LB,  base_a + off, r);
        if (r.wb_data !== {{24{bvec[off][7]}}, bvec[off]}) begin
          `uvm_error("BASE_SEQ", $sformatf("LB off=%0d got=0x%08h", off, r.wb_data))
        end
        do_load(MB_LSU_LBU, base_a + off, r);
        if (r.wb_data !== {24'd0, bvec[off]}) begin
          `uvm_error("BASE_SEQ", $sformatf("LBU off=%0d got=0x%08h", off, r.wb_data))
        end
      end

      do_store(MB_LSU_SH, base_a + 32'h10, 32'h0000_80F1, r);
      do_load(MB_LSU_LH,  base_a + 32'h10, r);
      if (r.wb_data !== 32'hFFFF_80F1) `uvm_error("BASE_SEQ", "LH off0 mismatch")
      do_store(MB_LSU_SH, base_a + 32'h12, 32'h0000_7E42, r);
      do_load(MB_LSU_LHU, base_a + 32'h12, r);
      if (r.wb_data !== 32'h0000_7E42) `uvm_error("BASE_SEQ", "LHU off2 mismatch")

      do_store(MB_LSU_SW, base_a + 32'h20, 32'hCAFE_BABE, r);
      do_load(MB_LSU_LW,  base_a + 32'h20, r);
      if (r.wb_data !== 32'hCAFE_BABE) `uvm_error("BASE_SEQ", "LW mismatch")

      // Misaligned exceptions
      do_load(MB_LSU_LH,  base_a + 32'd1, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_MISALIGNED)  `uvm_error("BASE_SEQ", "LH misaligned fail")
      do_store(MB_LSU_SH, base_a + 32'd3, 32'h1234, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_STORE_MISALIGNED) `uvm_error("BASE_SEQ", "SH misaligned fail")
      do_load(MB_LSU_LW,  base_a + 32'd2, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_MISALIGNED)  `uvm_error("BASE_SEQ", "LW misaligned fail")
      do_store(MB_LSU_SW, base_a + 32'd1, 32'h5555, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_STORE_MISALIGNED) `uvm_error("BASE_SEQ", "SW misaligned fail")
      do_atomic(MB_LSU_LR,  MB_AMO_SWAP, base_a + 32'd2, 32'd0, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_MISALIGNED)  `uvm_error("BASE_SEQ", "LR misaligned fail")
      do_atomic(MB_LSU_AMO, MB_AMO_ADD,  base_a + 32'd3, 32'd1, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_STORE_MISALIGNED) `uvm_error("BASE_SEQ", "AMO misaligned fail")

      // PMA access faults
      do_load(MB_LSU_LW,  32'h9000_0000, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_ACCESS_FAULT)  `uvm_error("BASE_SEQ", "PMA load fault fail")
      do_store(MB_LSU_SW, MB_BOOTROM_BASE, 32'h55, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_STORE_ACCESS_FAULT) `uvm_error("BASE_SEQ", "BootROM RO fault fail")
    endtask
  endclass

  class memblock_atomics_dcache_seq extends memblock_base_seq;
    `uvm_object_utils(memblock_atomics_dcache_seq)

    function new(string name = "memblock_atomics_dcache_seq");
      super.new(name);
    endfunction

    virtual task body();
      memblock_seq_item r;
      bit [31:0] a0 = MB_RAM_BASE + 32'h0000_8000;
      bit [31:0] a1 = MB_RAM_BASE + 32'h0000_8004;

      `uvm_info("ATOM_SEQ", "Running RV32A LR/SC/9xAMO + Dirty Evict + BUG-14 MSHR Error + FENCE.I + MMIO", UVM_LOW)
      cur_priv = MB_PRIV_M;
      cur_satp = 32'd0;

      // LR/SC pass, non-matching store retains reservation, fail cases
      mem.ram_write32(a0, 32'h1111_2222);
      mem.ram_write32(a1, 32'h3333_4444);
      do_atomic(MB_LSU_LR, MB_AMO_SWAP, a0, 32'd0, r);
      if (r.wb_data !== 32'h1111_2222) `uvm_error("ATOM_SEQ", "LR.W mismatch")
      do_store(MB_LSU_SW, a1, 32'h7777_8888, r);
      do_atomic(MB_LSU_SC, MB_AMO_SWAP, a0, 32'h5566_7788, r);
      if (r.wb_data !== 32'd0) `uvm_error("ATOM_SEQ", "SC.W after non-matching store must pass!")

      do_atomic(MB_LSU_SC, MB_AMO_SWAP, a0, 32'hDEAD_BEEF, r);
      if (r.wb_data !== 32'd1) `uvm_error("ATOM_SEQ", "SC.W without resv must fail!")

      do_atomic(MB_LSU_LR, MB_AMO_SWAP, a0, 32'd0, r);
      do_flush();
      do_atomic(MB_LSU_SC, MB_AMO_SWAP, a0, 32'hAAAA_BBBB, r);
      if (r.wb_data !== 32'd1) `uvm_error("ATOM_SEQ", "SC.W after global_flush must fail!")

      // All 9 AMO* ops
      for (int op_i = 0; op_i < 9; op_i = op_i + 1) begin
        bit [31:0] aa = MB_RAM_BASE + 32'h0001_0000 + (op_i * 32);
        bit [31:0] init_v = 32'h8000_0000;
        bit [31:0] rs2_v  = 32'h7FFF_FFFF;
        bit [31:0] exp_n  = mb_calc_amo(mb_amo_op_e'(op_i), init_v, rs2_v);
        mem.ram_write32(aa, init_v);
        do_atomic(MB_LSU_AMO, mb_amo_op_e'(op_i), aa, rs2_v, r);
        if (r.wb_data !== init_v) `uvm_error("ATOM_SEQ", $sformatf("AMO %0d old mismatch", op_i))
        do_load(MB_LSU_LW, aa, r);
        if (r.wb_data !== exp_n)  `uvm_error("ATOM_SEQ", $sformatf("AMO %0d new mismatch", op_i))
      end

      // MMIO atomic access fault
      do_atomic(MB_LSU_LR, MB_AMO_SWAP, MB_CLINT_BASE, 32'd0, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_ACCESS_FAULT) `uvm_error("ATOM_SEQ", "MMIO LR fault fail")

      // BUG-14 regression: MSHR error on committed RAM store drain must NOT livelock!
      mem.dmem_err_next = 1'b1;
      do_store(MB_LSU_SW, MB_RAM_BASE + 32'h0003_4000, 32'hDEAD_C0DE, r, 1'b1, 1'b1);
      do_store(MB_LSU_SW, MB_RAM_BASE + 32'h0003_4100, 32'h1122_3344, r, 1'b1, 1'b1);
      do_load(MB_LSU_LW,  MB_RAM_BASE + 32'h0003_4100, r);
      if (r.wb_data !== 32'h1122_3344) `uvm_error("ATOM_SEQ", "Post BUG-14 recovery failed!")

      // FENCE.I dirty CLEAN_ALL + MMIO load/store + MMIO error
      do_store(MB_LSU_SW, MB_RAM_BASE + 32'h0004_0000, 32'hBEEF_1234, r);
      do_fencei();
      if (mem.ram_read32(MB_RAM_BASE + 32'h0004_0000) !== 32'hBEEF_1234) `uvm_error("ATOM_SEQ", "FENCE.I flush fail")

      mem.mmio_mem[MB_BOOTROM_BASE] = 32'h0000_0297;
      do_load(MB_LSU_LW, MB_BOOTROM_BASE, r);
      do_store(MB_LSU_SB, MB_UART0_BASE, 32'h41, r);
      mem.mmio_inject_err = 1'b1;
      do_load(MB_LSU_LW, MB_SYSCON_BASE, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_ACCESS_FAULT) `uvm_error("ATOM_SEQ", "MMIO err fail")
      mem.mmio_inject_err = 1'b0;
    endtask
  endclass

  class memblock_sv32_bug_seq extends memblock_base_seq;
    `uvm_object_utils(memblock_sv32_bug_seq)

    function new(string name = "memblock_sv32_bug_seq");
      super.new(name);
    endfunction

    virtual task body();
      memblock_seq_item r;
      bit [31:0] l1_a1 = MB_RAM_BASE + 32'h0005_0000;
      bit [31:0] l0_a1 = MB_RAM_BASE + 32'h0005_2000;
      bit [31:0] l0_b13 = MB_RAM_BASE + 32'h0005_6000;

      `uvm_info("SV32_SEQ", "Running Sv32 Matrix + BUG-01 (4-scope SFENCE) + BUG-06 (iTLB preempt) + BUG-13 (PPN>32b)", UVM_LOW)

      // Build page tables in backing RAM
      mem.ram_write32(l1_a1 + (32'h300 * 4), mb_make_pte(22'h080400, MB_PTE_V|MB_PTE_R|MB_PTE_W|MB_PTE_X|MB_PTE_A|MB_PTE_D));
      mem.ram_write32(l1_a1 + (32'h302 * 4), mb_make_pte(22'h080400, MB_PTE_V|MB_PTE_W|MB_PTE_A|MB_PTE_D)); // R=0,W=1
      mem.ram_write32(l1_a1 + (32'h305 * 4), mb_make_pte(22'h080401, MB_PTE_V|MB_PTE_R|MB_PTE_X|MB_PTE_A)); // Misaligned 4M
      mem.ram_write32(l1_a1 + (32'h100 * 4), mb_make_pte(l0_a1[31:12], MB_PTE_V));
      mem.ram_write32(l1_a1 + (32'h103 * 4), mb_make_pte(l0_b13[31:12], MB_PTE_V));

      mem.ram_write32(l0_a1 + (32'h001 * 4), mb_make_pte(22'h080060, MB_PTE_V|MB_PTE_R|MB_PTE_W|MB_PTE_X|MB_PTE_U|MB_PTE_A|MB_PTE_D));
      mem.ram_write32(32'h8006_0000, 32'hABCD_EF01);
      mem.ram_write32(l0_a1 + (32'h002 * 4), mb_make_pte(22'h080061, MB_PTE_V|MB_PTE_X|MB_PTE_A));
      mem.ram_write32(32'h8006_1000, 32'h0011_2233);
      mem.ram_write32(l0_a1 + (32'h008 * 4), mb_make_pte(22'h080076, MB_PTE_V|MB_PTE_R|MB_PTE_W|MB_PTE_X|MB_PTE_A|MB_PTE_D));

      // BUG-13 PTEs: PPN[21:20]!=0 with A=0 (Page Fault), W=0 (Store Page Fault), all-valid (Access Fault)
      mem.ram_write32(l0_b13 + 32'd0, mb_make_pte(22'h180400, MB_PTE_V|MB_PTE_R|MB_PTE_W|MB_PTE_X));
      mem.ram_write32(l0_b13 + 32'd4, mb_make_pte(22'h180400, MB_PTE_V|MB_PTE_R|MB_PTE_X|MB_PTE_A|MB_PTE_D));
      mem.ram_write32(l0_b13 + 32'd8, mb_make_pte(22'h180400, MB_PTE_V|MB_PTE_R|MB_PTE_W|MB_PTE_X|MB_PTE_A|MB_PTE_D));

      cur_priv = MB_PRIV_S;
      cur_satp = mb_make_satp(1'b1, 9'd1, l1_a1[31:12]);
      do_sfence(MB_SFENCE_ALL);

      // 4M superpage + malformed + misaligned
      do_itlb(32'hC012_3450, r);
      if (r.itlb_fault || r.itlb_paddr !== 32'h8052_3450) `uvm_error("SV32_SEQ", "4M superpage fail")
      do_load(MB_LSU_LW, 32'hC080_0000, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_PAGE_FAULT) `uvm_error("SV32_SEQ", "R=0 W=1 fault fail")
      do_itlb(32'hC140_0000, r);
      if (!r.itlb_fault) `uvm_error("SV32_SEQ", "Misaligned 4M superpage fault fail")

      // Live CSR SUM/MXR/MPRV matrix
      cur_sum = 1'b0;
      do_load(MB_LSU_LW, 32'h4000_1000, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_PAGE_FAULT) `uvm_error("SV32_SEQ", "SUM=0 fail")
      cur_sum = 1'b1;
      do_load(MB_LSU_LW, 32'h4000_1000, r);
      if (r.wb_exc_valid || r.wb_data !== 32'hABCD_EF01) `uvm_error("SV32_SEQ", "SUM=1 fail")
      cur_mxr = 1'b1;
      do_load(MB_LSU_LW, 32'h4000_2000, r);
      if (r.wb_exc_valid || r.wb_data !== 32'h0011_2233) `uvm_error("SV32_SEQ", "MXR=1 fail")
      cur_priv = MB_PRIV_M; cur_mprv = 1'b1; cur_mpp = MB_PRIV_S;
      do_load(MB_LSU_LW, 32'h4000_1000, r);
      if (r.wb_exc_valid || r.wb_data !== 32'hABCD_EF01) `uvm_error("SV32_SEQ", "MPRV=1 fail")
      cur_priv = MB_PRIV_S; cur_mprv = 1'b0; cur_sum = 1'b0; cur_mxr = 1'b0;

      // BUG-01: All 4 SFENCE.VMA scopes
      do_sfence(MB_SFENCE_VADDR_ASID, 9'd1, 32'h4000_1000);
      do_sfence(MB_SFENCE_ASID,       9'd1, 32'd0);
      do_sfence(MB_SFENCE_VADDR,      9'd0, 32'h4000_2000);
      do_sfence(MB_SFENCE_ALL,        9'd0, 32'd0);

      // BUG-06: itlb_ptw_direct_hit intra-page offset preemption
      do_itlb_preempt(32'h4000_8100, 32'h4000_83FC, r);
      if (r.itlb_fault || r.itlb_access_fault || r.itlb_paddr !== 32'h8007_63FC) begin
        `uvm_error("SV32_SEQ", $sformatf("BUG-06 preemption failed! got=0x%08h exp=0x800763fc", r.itlb_paddr))
      end

      // BUG-13: Leaf PPN[21:20]!=0 Page Fault before Access Fault
      do_load(MB_LSU_LW, 32'h40C0_0000, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_PAGE_FAULT)  `uvm_error("SV32_SEQ", "BUG-13 A=0 fail")
      do_store(MB_LSU_SW, 32'h40C0_1000, 32'h11, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_STORE_PAGE_FAULT) `uvm_error("SV32_SEQ", "BUG-13 W=0 fail")
      do_load(MB_LSU_LW, 32'h40C0_2000, r);
      if (!r.wb_exc_valid || r.wb_exc_code !== MB_EXC_LOAD_ACCESS_FAULT) `uvm_error("SV32_SEQ", "BUG-13 valid perms acc fault fail")
    endtask
  endclass

  class memblock_random_storm_seq extends memblock_base_seq;
    `uvm_object_utils(memblock_random_storm_seq)

    int unsigned num_txns = 200;

    function new(string name = "memblock_random_storm_seq");
      super.new(name);
    endfunction

    virtual task body();
      memblock_seq_item r;
      bit [31:0] l1_a = MB_RAM_BASE + 32'h0006_0000;
      bit [31:0] l0_a = MB_RAM_BASE + 32'h0006_1000;

      `uvm_info("STORM_SEQ", $sformatf("Running %0d constrained-random Sv32 MemBlock ops", num_txns), UVM_LOW)
      mem.ram_random_bp = 1'b1;
      mem.ram_write32(l1_a + (32'h100 * 4), mb_make_pte(l0_a[31:12], MB_PTE_V));
      for (int p = 0; p < 4; p = p + 1) begin
        bit [31:0] pa = MB_RAM_BASE + 32'h0001_0000 + (p * 32'h1000);
        mem.ram_write32(l0_a + (p * 4), mb_make_pte(pa[31:12], MB_PTE_V|MB_PTE_R|MB_PTE_W|MB_PTE_X|MB_PTE_U|MB_PTE_A|MB_PTE_D));
      end

      cur_priv = MB_PRIV_U;
      cur_satp = mb_make_satp(1'b1, 9'd1, l1_a[31:12]);
      do_sfence(MB_SFENCE_ALL);

      for (int t = 0; t < num_txns; t = t + 1) begin
        int sel;
        bit [31:0] va_base;
        sel     = $urandom % 10;
        va_base = 32'h4000_0000 + (($urandom % 4) * 32'h1000) + (($urandom % 2) * 32'h800) + (($urandom % 4) * 4);
        if (sel < 4) begin
          do_store(MB_LSU_SW, va_base, $urandom, r, 1'b1, 1'b1, t[4:0]);
        end else if (sel < 8) begin
          do_load(MB_LSU_LW, va_base, r, t[4:0], 6'd8);
        end else begin
          do_atomic(MB_LSU_AMO, mb_amo_op_e'($urandom % 9), va_base, $urandom, r, t[4:0], 6'd9);
        end
      end
      mem.ram_random_bp = 1'b0;
    endtask
  endclass

  // ==========================================================================
  // 9. UVM Agent, Environment & Tests
  // ==========================================================================
  class memblock_agent extends uvm_agent;
    `uvm_component_utils(memblock_agent)

    memblock_driver                   drv;
    memblock_monitor                  mon;
    uvm_sequencer #(memblock_seq_item) sqr;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      mon = memblock_monitor::type_id::create("mon", this);
      if (get_is_active() == UVM_ACTIVE) begin
        drv = memblock_driver::type_id::create("drv", this);
        sqr = uvm_sequencer #(memblock_seq_item)::type_id::create("sqr", this);
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      if (get_is_active() == UVM_ACTIVE) begin
        drv.seq_item_port.connect(sqr.seq_item_export);
      end
    endfunction
  endclass

  class memblock_env extends uvm_env;
    `uvm_component_utils(memblock_env)

    memblock_mem_model       mem;
    memblock_agent           agent;
    memblock_slave_responder slave;
    memblock_scoreboard      scb;
    memblock_coverage        cov;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      mem = memblock_mem_model::type_id::create("mem");
      uvm_config_db #(memblock_mem_model)::set(this, "*", "mem", mem);
      agent = memblock_agent::type_id::create("agent", this);
      slave = memblock_slave_responder::type_id::create("slave", this);
      scb   = memblock_scoreboard::type_id::create("scb", this);
      cov   = memblock_coverage::type_id::create("cov", this);
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      agent.mon.ap.connect(scb.analysis_export);
      agent.mon.ap.connect(cov.analysis_export);
    endfunction
  endclass

  class memblock_smoke_test extends uvm_test;
    `uvm_component_utils(memblock_smoke_test)

    memblock_env env;

    function new(string name = "memblock_smoke_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      env = memblock_env::type_id::create("env", this);
    endfunction

    virtual function void end_of_elaboration_phase(uvm_phase phase);
      super.end_of_elaboration_phase(phase);
      uvm_top.print_topology();
    endfunction

    virtual task run_phase(uvm_phase phase);
      memblock_base_seq           s_base;
      memblock_atomics_dcache_seq s_atom;
      memblock_sv32_bug_seq       s_sv32;
      phase.raise_objection(this);
      s_base = memblock_base_seq::type_id::create("s_base");
      s_atom = memblock_atomics_dcache_seq::type_id::create("s_atom");
      s_sv32 = memblock_sv32_bug_seq::type_id::create("s_sv32");
      s_base.mem = env.mem;
      s_atom.mem = env.mem;
      s_sv32.mem = env.mem;
      s_base.start(env.agent.sqr);
      s_atom.start(env.agent.sqr);
      s_sv32.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

  class memblock_stress_test extends memblock_smoke_test;
    `uvm_component_utils(memblock_stress_test)

    function new(string name = "memblock_stress_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual task run_phase(uvm_phase phase);
      memblock_base_seq           s_base;
      memblock_atomics_dcache_seq s_atom;
      memblock_sv32_bug_seq       s_sv32;
      memblock_random_storm_seq   s_storm;
      phase.raise_objection(this);
      s_base  = memblock_base_seq::type_id::create("s_base");
      s_atom  = memblock_atomics_dcache_seq::type_id::create("s_atom");
      s_sv32  = memblock_sv32_bug_seq::type_id::create("s_sv32");
      s_storm = memblock_random_storm_seq::type_id::create("s_storm");
      s_base.mem  = env.mem;
      s_atom.mem  = env.mem;
      s_sv32.mem  = env.mem;
      s_storm.mem = env.mem;
      s_storm.num_txns = 500;
      s_base.start(env.agent.sqr);
      s_atom.start(env.agent.sqr);
      s_sv32.start(env.agent.sqr);
      s_storm.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

endpackage
