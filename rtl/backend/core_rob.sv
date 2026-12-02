// SPDX-License-Identifier: MIT
// 32-Entry Circular Reorder Buffer (ROB) with 2-Wide Alloc/Commit, Single Oldest-Fault tval
// Compression, 1-Cycle Branch-Checkpoint Tail Restore, System Serialization & 2-Slot RVFI
//
// Invariants:
// - Circular ring rob_head_q / rob_tail_q (6-bit wrap counters).
// - Compact entry (~48 bits) — no 32-bit PC or 32-bit data stored in ROB (PC offloaded to FTQ!).
// - Exception tval stored in ONE shared oldest_exc_tval_q register (XiangShan compression).
// - Slot 1 commits alongside Slot 0 iff both are done, non-faulting, non-serial, no pending IRQ,
//   and not both stores (max 1 store commit/cycle).

`timescale 1ns/1ps
`include "core_defs.svh"

module core_rob (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  // 2-Wide Allocation from Rename/Dispatch
  input  logic [1:0]                   disp_valid_i,
  input  rn_uop_t [1:0]                disp_uop_i,
  input  logic [1:0][31:0]             disp_raw_inst_i,
  input  logic [1:0]                   disp_exc_hi_i,
  output logic [CORE_ROB_W:0]          rob_free_cnt_o,
  output logic [CORE_ROB_W-1:0]        rob_head_idx_o,
  output logic [CORE_ROB_W-1:0]        rob_tail_idx_o,

  // 3-CDB Execution Writebacks
  input  cdb_wb_t [2:0]                cdb_wb_i,
  input  br_redir_t                    br_redir_i,

  // Serialized ROB-head system execution handshake (from EX1 CSR/Sys unit)
  input  logic                         sys_exec_valid_i,
  input  logic [CORE_ROB_W-1:0]        sys_exec_rob_idx_i,
  input  logic                         sys_do_mret_i,
  input  logic                         sys_do_sret_i,
  input  logic                         sys_do_sfence_i,
  input  logic [1:0]                   sys_sfence_scope_i,
  input  logic [CORE_ASID_W-1:0]       sys_sfence_asid_i,
  input  logic [31:0]                  sys_sfence_vaddr_i,
  input  logic                         sys_do_fencei_i,
  input  logic                         sys_flush_next_pc_i, // CSR write flush to pc+len
  input  logic                         fencei_done_i,

  // Live CSR & Trap PC inputs (from core_csr)
  input  csr_live_t                    csr_live_i,
  input  logic [31:0]                  trap_target_pc_i,
  input  logic [31:0]                  mret_pc_i,
  input  logic [31:0]                  sret_pc_i,

  // FTQ PC Offload read ports (for head & head+1 PC reconstruction)
  output logic [1:0][CORE_FTQ_W-1:0]   ftq_pc_idx_o,
  input  logic [1:0][30:0]             ftq_pc_start_i,

  // Commit notifications to Rename (aRAT/Freelist)
  output logic [1:0]                   comm_valid_o,
  output logic [1:0]                   comm_rd_en_o,
  output logic [1:0][CORE_AREG_W-1:0]  comm_arch_rd_o,
  output logic [1:0][CORE_PRF_W-1:0]   comm_pd_o,
  output logic [1:0][CORE_PRF_W-1:0]   comm_old_pd_o,

  // Commit notifications to FTQ (BPU training)
  output logic [1:0]                   comm_ftq_end_o,
  output logic [1:0][CORE_FTQ_W-1:0]   comm_ftq_idx_o,
  output logic [1:0]                   comm_br_taken_o,
  output logic [1:0]                   comm_br_mispred_o,
  output logic [1:0][30:0]             comm_target_pc_o,

  // Commit notifications to MemBlock (SQ store commit & LQ release)
  output logic                         comm_store_valid_o,
  output logic [CORE_SQ_W-1:0]         comm_sq_idx_o,
  output logic [1:0]                   comm_load_valid_o,
  output logic [1:0][CORE_LQ_W-1:0]    comm_lq_idx_o,

  // Trap / MRET / SRET / Retire count outputs to core_csr
  output logic [1:0]                   retire_cnt_o,
  output logic                         trap_valid_o,
  output logic                         trap_is_irq_o,
  output logic [3:0]                   trap_cause_o,
  output logic [31:0]                  trap_epc_o,
  output logic [31:0]                  trap_tval_o,
  output logic                         mret_valid_o,
  output logic                         sret_valid_o,

  // Global Trap / System Flush broadcast
  output trap_flush_t                  trap_flush_o,

  // RVFI sideband capture from MemBlock (for Lockstep Diff-Test)
  input  logic                         rvfi_mem_valid_i,
  input  logic [CORE_ROB_W-1:0]        rvfi_mem_rob_idx_i,
  input  logic [31:0]                  rvfi_mem_addr_i,
  input  logic [3:0]                   rvfi_mem_rmask_i,
  input  logic [3:0]                   rvfi_mem_wmask_i,
  input  logic [31:0]                  rvfi_mem_rdata_i,
  input  logic [31:0]                  rvfi_mem_wdata_i,

  // 2-Slot RVFI Commit Observation Output
  output rvfi_pkt_t [1:0]              rvfi_o
);

  typedef struct packed {
    logic                      rd_en;
    logic [CORE_AREG_W-1:0]    arch_rd;
    logic [CORE_PRF_W-1:0]     pd;
    logic [CORE_PRF_W-1:0]     old_pd;
    logic [CORE_FTQ_W-1:0]     ftq_idx;
    logic [1:0]                ftq_offset;
    logic                      is_ftq_end;
    logic                      is_rvc;
    logic                      is_store;
    logic                      is_load;
    logic                      is_branch;
    logic                      is_serial;
    logic [CORE_LQ_W-1:0]      lq_idx;
    logic [CORE_SQ_W-1:0]      sq_idx;
    logic                      exc_hi_half;
  } rob_meta_t;

  logic [CORE_ROB_ENTRIES-1:0] valid_q;
  logic [CORE_ROB_ENTRIES-1:0] done_q;
  logic [CORE_ROB_ENTRIES-1:0] exc_valid_q;
  logic [CORE_ROB_ENTRIES-1:0][3:0]               exc_code_q;
  logic [CORE_ROB_ENTRIES-1:0][CORE_BR_MASK_W-1:0] br_dep_q;
  logic [CORE_ROB_ENTRIES-1:0] br_taken_q;
  logic [CORE_ROB_ENTRIES-1:0] br_mispred_q;
  rob_meta_t                   meta_q [0:CORE_ROB_ENTRIES-1];
  logic [30:0]                 br_tgt_q [0:CORE_ROB_ENTRIES-1];

  // Shared single oldest-exception tval register (XiangShan compression)
  logic                        oldest_exc_v_q;
  logic [CORE_ROB_W-1:0]       oldest_exc_idx_q;
  logic [CORE_BR_MASK_W-1:0]   oldest_exc_br_dep_q;
  logic [31:0]                 oldest_exc_tval_q;

  // ROB-head pending system action latches (set by EX1 when head serial op completes)
  logic                        sys_pend_q;
  logic                        sys_mret_q;
  logic                        sys_sret_q;
  logic                        sys_sfence_q;
  logic [1:0]                  sys_sfence_scope_q;
  logic [CORE_ASID_W-1:0]      sys_sfence_asid_q;
  logic [31:0]                 sys_sfence_vaddr_q;
  logic                        sys_fencei_q;
  logic                        sys_flush_next_q;

  // Circular pointers (6-bit wrap counters) + pre-computed free count & head FTQ index
  logic [CORE_ROB_W:0]         head_q;
  logic [CORE_ROB_W:0]         tail_q;
  logic [CORE_ROB_W:0]         rob_free_cnt_q;
  logic [CORE_FTQ_W-1:0]       h0_ftq_idx_q;

  // RVFI auxiliary trace arrays (verification-only metadata; stripped in TARGET_SKY130)
`ifndef TARGET_SKY130
  logic [31:0] rvfi_insn_q   [0:CORE_ROB_ENTRIES-1];
  logic [31:0] rvfi_wdata_q  [0:CORE_ROB_ENTRIES-1];
  logic [31:0] rvfi_maddr_q  [0:CORE_ROB_ENTRIES-1];
  logic [3:0]  rvfi_mrmask_q [0:CORE_ROB_ENTRIES-1];
  logic [3:0]  rvfi_mwmask_q [0:CORE_ROB_ENTRIES-1];
  logic [31:0] rvfi_mrdata_q [0:CORE_ROB_ENTRIES-1];
  logic [31:0] rvfi_mwdata_q [0:CORE_ROB_ENTRIES-1];
  logic [63:0] rvfi_order_q;
`endif

  logic [CORE_ROB_W-1:0] h0, h1, h2, t0, t1;
  assign h0 = head_q[CORE_ROB_W-1:0];
  assign h1 = h0 + 5'd1;
  assign h2 = h0 + 5'd2;
  assign t0 = tail_q[CORE_ROB_W-1:0];
  assign t1 = t0 + 5'd1;

  assign rob_head_idx_o = h0;
  assign rob_tail_idx_o = t0;
  assign rob_free_cnt_o = rob_free_cnt_q;

  // FTQ PC lookup for head (direct registered h0_ftq_idx_q cuts 4ns head_q->32:1 mux!) & head+1
  assign ftq_pc_idx_o[0] = h0_ftq_idx_q;
  assign ftq_pc_idx_o[1] = meta_q[h1].ftq_idx;

  // Parallel Kogge-Stone prefix adders for ROB head PC & sequential next-PC / cross-page +2 tval
  // (eliminates chained ripple adders on ftq_pc_start_i[0] -> pc_h0 + 2 -> u_csr!)
  logic [30:0] pc_h0_hw, next_pc_h0_seq_hw;
  logic        pc_h0_cout_unused, next_pc_h0_cout_unused;
  logic [2:0]  h0_next_hw_off;
  assign h0_next_hw_off = {1'b0, meta_q[h0].ftq_offset} + ((meta_q[h0].is_rvc || exc_valid_q[h0]) ? 3'd1 : 3'd2);

  core_prefix_adder #(.WIDTH(31)) u_pc_h0_add (
    .a_i    (ftq_pc_start_i[0]),
    .b_i    ({29'd0, meta_q[h0].ftq_offset}),
    .cin_i  (1'b0),
    .sum_o  (pc_h0_hw),
    .cout_o (pc_h0_cout_unused)
  );

  core_prefix_adder #(.WIDTH(31)) u_next_pc_h0_add (
    .a_i    (ftq_pc_start_i[0]),
    .b_i    ({28'd0, h0_next_hw_off}),
    .cin_i  (1'b0),
    .sum_o  (next_pc_h0_seq_hw),
    .cout_o (next_pc_h0_cout_unused)
  );

  logic [31:0] pc_h0, pc_h1, next_pc_h0, next_pc_h1;
  assign pc_h0      = {pc_h0_hw, 1'b0};
  assign pc_h1      = {ftq_pc_start_i[1], 1'b0} + {29'd0, meta_q[h1].ftq_offset, 1'b0};
  assign next_pc_h0 = meta_q[h0].is_branch ? {br_tgt_q[h0], 1'b0} : {next_pc_h0_seq_hw, 1'b0};
  assign next_pc_h1 = meta_q[h1].is_branch ? {br_tgt_q[h1], 1'b0} : (pc_h1 + (meta_q[h1].is_rvc ? 32'd2 : 32'd4));

  // Age helper: returns 1 if idx_a is older than idx_b relative to head_q
  function automatic logic rob_is_older(
    input logic [CORE_ROB_W-1:0] idx_a,
    input logic [CORE_ROB_W-1:0] idx_b,
    input logic [CORE_ROB_W-1:0] head_idx
  );
    logic [CORE_ROB_W-1:0] dist_a, dist_b;
    dist_a = idx_a - head_idx;
    dist_b = idx_b - head_idx;
    rob_is_older = (dist_a < dist_b);
  endfunction

  // Commit Decision Logic (In-Order at ROB Head)
  // Hold branch commit 1 cycle while registered br_redir_i updates br_taken_q/br_mispred_q/br_tgt_q!
  logic h0_br_pend, h1_br_pend;
  logic h0_ready, h1_ready;
  logic take_irq;
  logic take_exc;
  logic do_comm0, do_comm1;
  logic wait_fencei;

  assign h0_br_pend  = br_redir_i.valid && (br_redir_i.rob_idx == h0);
  assign h1_br_pend  = br_redir_i.valid && (br_redir_i.rob_idx == h1);
  assign wait_fencei = sys_pend_q && sys_fencei_q && !fencei_done_i;
  assign h0_ready    = valid_q[h0] && done_q[h0] && !wait_fencei && !h0_br_pend;
  assign h1_ready    = valid_q[h1] && done_q[h1] && !h1_br_pend;

  // Take pending interrupt cleanly before executing/committing a valid ROB head entry.
  // Never abort a serialized op (CSR/AMO/FENCE/MRET/SRET/ECALL) or ROB-head load (could be
  // launching an uncached MMIO read with side effects when trap_flush_q is 1-cycle pipelined!).
  assign take_irq = valid_q[h0] && csr_live_i.irq_pending &&
                    !wait_fencei && !sys_pend_q && !meta_q[h0].is_serial && !meta_q[h0].is_load;
  assign take_exc = !take_irq && h0_ready && exc_valid_q[h0];

  assign do_comm0 = !take_irq && !take_exc && h0_ready;
  assign do_comm1 = do_comm0 && h1_ready &&
                    !exc_valid_q[h1] &&
                    !meta_q[h0].is_serial && !meta_q[h1].is_serial &&
                    !sys_pend_q &&
                    !(meta_q[h0].is_store && meta_q[h1].is_store);

  // Outputs to Rename, FTQ, MemBlock, CSR
  assign comm_valid_o      = {do_comm1, do_comm0};
  assign comm_rd_en_o      = {meta_q[h1].rd_en,   meta_q[h0].rd_en};
  assign comm_arch_rd_o[0] = meta_q[h0].arch_rd;
  assign comm_arch_rd_o[1] = meta_q[h1].arch_rd;
  assign comm_pd_o[0]      = meta_q[h0].pd;
  assign comm_pd_o[1]      = meta_q[h1].pd;
  assign comm_old_pd_o[0]  = meta_q[h0].old_pd;
  assign comm_old_pd_o[1]  = meta_q[h1].old_pd;

  assign comm_ftq_end_o    = {meta_q[h1].is_ftq_end | br_mispred_q[h1], meta_q[h0].is_ftq_end | br_mispred_q[h0]};
  assign comm_ftq_idx_o[0] = meta_q[h0].ftq_idx;
  assign comm_ftq_idx_o[1] = meta_q[h1].ftq_idx;
  assign comm_br_taken_o   = {br_taken_q[h1],   br_taken_q[h0]};
  assign comm_br_mispred_o = {br_mispred_q[h1], br_mispred_q[h0]};
  assign comm_target_pc_o[0] = br_tgt_q[h0];
  assign comm_target_pc_o[1] = br_tgt_q[h1];

  assign comm_store_valid_o = (do_comm0 && meta_q[h0].is_store) || (do_comm1 && meta_q[h1].is_store);
  assign comm_sq_idx_o      = (do_comm0 && meta_q[h0].is_store) ? meta_q[h0].sq_idx : meta_q[h1].sq_idx;
  assign comm_load_valid_o  = {(do_comm1 && meta_q[h1].is_load), (do_comm0 && meta_q[h0].is_load)};
  assign comm_lq_idx_o[0]   = meta_q[h0].lq_idx;
  assign comm_lq_idx_o[1]   = meta_q[h1].lq_idx;

  assign retire_cnt_o = do_comm1 ? 2'd2 : (do_comm0 ? 2'd1 : 2'd0);

  // Trap / MRET / SRET / Global Flush Generation
  // 1-cycle registered trap_flush_q severs u_rob -> global flush broadcast (3,000+ sinks
  // across BPU/FTQ/IFU/ICache/Rename/IQ/PRF/MemBlock); ROB clears immediately on cycle t
  // so zero younger ops can commit while trap_flush_q broadcasts from 0.0ns FFs on cycle t+1!
  trap_flush_t trap_flush_comb;
  trap_flush_t trap_flush_q;

  always_comb begin
    logic [31:0] exc_tval;
    if (exc_code_q[h0] == EXC_INSN_ACCESS_FAULT || exc_code_q[h0] == EXC_INSN_PAGE_FAULT) begin
      exc_tval = meta_q[h0].exc_hi_half ? {next_pc_h0_seq_hw, 1'b0} : pc_h0;
    end else if (exc_code_q[h0] == EXC_BREAKPOINT) begin
      exc_tval = pc_h0;
    end else if (exc_code_q[h0] == EXC_ECALL_U || exc_code_q[h0] == EXC_ECALL_S || exc_code_q[h0] == EXC_ECALL_M) begin
      exc_tval = 32'd0;
    end else begin
      exc_tval = (oldest_exc_v_q && (oldest_exc_idx_q == h0)) ? oldest_exc_tval_q : 32'd0;
    end

    trap_valid_o  = take_irq || take_exc;
    trap_is_irq_o = take_irq;
    trap_cause_o  = take_irq ? csr_live_i.irq_cause : exc_code_q[h0];
    trap_epc_o    = pc_h0;
    trap_tval_o   = take_irq ? 32'd0 : exc_tval;

    mret_valid_o  = do_comm0 && sys_pend_q && sys_mret_q;
    sret_valid_o  = do_comm0 && sys_pend_q && sys_sret_q;

    trap_flush_comb              = '0;
    trap_flush_comb.sfence_scope = sys_sfence_scope_q;
    trap_flush_comb.sfence_asid  = sys_sfence_asid_q;
    trap_flush_comb.sfence_vaddr = sys_sfence_vaddr_q;

    if (take_irq || take_exc) begin
      trap_flush_comb.flush_valid = 1'b1;
      trap_flush_comb.flush_pc    = trap_target_pc_i;
    end else if (wait_fencei) begin
      // Request D$ CLEAN_ALL + I$ invalidate BEFORE committing FENCE.I and flushing pipeline
      trap_flush_comb.fencei_valid = 1'b1;
    end else if (do_comm0 && sys_pend_q) begin
      if (sys_mret_q) begin
        trap_flush_comb.flush_valid = 1'b1;
        trap_flush_comb.flush_pc    = mret_pc_i;
      end else if (sys_sret_q) begin
        trap_flush_comb.flush_valid = 1'b1;
        trap_flush_comb.flush_pc    = sret_pc_i;
      end else if (sys_sfence_q) begin
        trap_flush_comb.flush_valid  = 1'b1;
        trap_flush_comb.sfence_valid = 1'b1;
        trap_flush_comb.flush_pc     = next_pc_h0;
      end else if (sys_fencei_q) begin
        trap_flush_comb.flush_valid  = 1'b1;
        trap_flush_comb.flush_pc     = next_pc_h0;
      end else if (sys_flush_next_q) begin
        trap_flush_comb.flush_valid = 1'b1;
        trap_flush_comb.flush_pc    = next_pc_h0;
      end
    end

    trap_flush_o              = trap_flush_q;
    trap_flush_o.fencei_valid = trap_flush_comb.fencei_valid;
  end

  // RVFI Observation Output
  always_comb begin
    rvfi_o[0] = '0;
    rvfi_o[1] = '0;
`ifndef TARGET_SKY130
    if (take_irq || take_exc || do_comm0) begin
      rvfi_o[0].valid     = 1'b1;
      rvfi_o[0].order     = rvfi_order_q;
      rvfi_o[0].insn      = take_irq ? 32'd0 : rvfi_insn_q[h0];
      rvfi_o[0].trap      = take_irq || take_exc;
      rvfi_o[0].intr      = take_irq;
      rvfi_o[0].mode      = csr_live_i.priv;
      rvfi_o[0].rd_addr   = (do_comm0 && meta_q[h0].rd_en) ? meta_q[h0].arch_rd : 5'd0;
      rvfi_o[0].rd_wdata  = (do_comm0 && meta_q[h0].rd_en) ? rvfi_wdata_q[h0] : 32'd0;
      rvfi_o[0].pc_rdata  = pc_h0;
      rvfi_o[0].pc_wdata  = trap_flush_comb.flush_valid ? trap_flush_comb.flush_pc : next_pc_h0;
      rvfi_o[0].mem_addr  = rvfi_maddr_q[h0];
      rvfi_o[0].mem_rmask = do_comm0 ? rvfi_mrmask_q[h0] : 4'd0;
      rvfi_o[0].mem_wmask = do_comm0 ? rvfi_mwmask_q[h0] : 4'd0;
      rvfi_o[0].mem_rdata = rvfi_mrdata_q[h0];
      rvfi_o[0].mem_wdata = rvfi_mwdata_q[h0];
    end
    if (do_comm1) begin
      rvfi_o[1].valid     = 1'b1;
      rvfi_o[1].order     = rvfi_order_q + 64'd1;
      rvfi_o[1].insn      = rvfi_insn_q[h1];
      rvfi_o[1].trap      = 1'b0;
      rvfi_o[1].intr      = 1'b0;
      rvfi_o[1].mode      = csr_live_i.priv;
      rvfi_o[1].rd_addr   = meta_q[h1].rd_en ? meta_q[h1].arch_rd : 5'd0;
      rvfi_o[1].rd_wdata  = meta_q[h1].rd_en ? rvfi_wdata_q[h1] : 32'd0;
      rvfi_o[1].pc_rdata  = pc_h1;
      rvfi_o[1].pc_wdata  = next_pc_h1;
      rvfi_o[1].mem_addr  = rvfi_maddr_q[h1];
      rvfi_o[1].mem_rmask = rvfi_mrmask_q[h1];
      rvfi_o[1].mem_wmask = rvfi_mwmask_q[h1];
      rvfi_o[1].mem_rdata = rvfi_mrdata_q[h1];
      rvfi_o[1].mem_wdata = rvfi_mwdata_q[h1];
    end
`endif
  end

  // Sequential ROB Update
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_q             <= 32'd0;
      done_q              <= 32'd0;
      exc_valid_q         <= 32'd0;
      br_taken_q          <= 32'd0;
      br_mispred_q        <= 32'd0;
      head_q              <= 6'd0;
      tail_q              <= 6'd0;
      rob_free_cnt_q      <= 6'd32;
      h0_ftq_idx_q        <= {CORE_FTQ_W{1'b0}};
      oldest_exc_v_q      <= 1'b0;
      oldest_exc_idx_q    <= 5'd0;
      oldest_exc_br_dep_q <= 4'd0;
      oldest_exc_tval_q   <= 32'd0;
      sys_pend_q          <= 1'b0;
      sys_mret_q          <= 1'b0;
      sys_sret_q          <= 1'b0;
      sys_sfence_q        <= 1'b0;
      sys_sfence_scope_q  <= 2'd0;
      sys_sfence_asid_q   <= 9'd0;
      sys_sfence_vaddr_q  <= 32'd0;
      sys_fencei_q        <= 1'b0;
      sys_flush_next_q    <= 1'b0;
      trap_flush_q        <= '0;
      for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
        exc_code_q[i] <= 4'd0;
        br_dep_q[i]   <= 4'd0;
      end
`ifndef TARGET_SKY130
      rvfi_order_q <= 64'd0;
`endif
    end else begin
`ifndef TARGET_SKY130
      rvfi_order_q <= rvfi_order_q + {62'd0, retire_cnt_o};
`endif

      if (trap_flush_q.flush_valid) begin
        trap_flush_q.flush_valid  <= 1'b0;
        trap_flush_q.sfence_valid <= 1'b0;
      end else if (trap_flush_comb.flush_valid) begin
        trap_flush_q <= trap_flush_comb;
      end else begin
        trap_flush_q.flush_valid  <= 1'b0;
        trap_flush_q.sfence_valid <= 1'b0;
      end

      if (trap_flush_comb.flush_valid || trap_flush_q.flush_valid) begin
        // Complete ROB flush immediately on cycle t (and hold empty on cycle t+1 broadcast)
        valid_q        <= 32'd0;
        done_q         <= 32'd0;
        exc_valid_q    <= 32'd0;
        head_q         <= 6'd0;
        tail_q         <= 6'd0;
        rob_free_cnt_q <= 6'd32;
        h0_ftq_idx_q   <= {CORE_FTQ_W{1'b0}};
        oldest_exc_v_q <= 1'b0;
        sys_pend_q     <= 1'b0;
      end else begin
        logic [CORE_ROB_W:0] next_head;
        logic [CORE_ROB_W:0] next_tail;
        next_head = head_q;
        next_tail = tail_q;

        // 1. Commit retirement
        if (do_comm0) begin
          valid_q[h0] <= 1'b0;
          next_head    = head_q + 6'd1;
          if (oldest_exc_v_q && (oldest_exc_idx_q == h0)) oldest_exc_v_q <= 1'b0;
          if (sys_pend_q) sys_pend_q <= 1'b0;
        end
        if (do_comm1) begin
          valid_q[h1] <= 1'b0;
          next_head    = head_q + 6'd2;
          if (oldest_exc_v_q && (oldest_exc_idx_q == h1)) oldest_exc_v_q <= 1'b0;
        end

        // 2. Branch mispredict squash OR branch resolve mask clear
        if (br_redir_i.valid && br_redir_i.mispred) begin
          logic [CORE_ROB_W:0] br_wrap_dist;
          for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
            if (valid_q[i] && ((br_dep_q[i] & br_redir_i.chkpt_mask) != 4'b0000)) begin
              valid_q[i]     <= 1'b0;
              done_q[i]      <= 1'b0;
              exc_valid_q[i] <= 1'b0;
            end
          end
          // Recompute tail_q = next_head + dist(br_idx, next_head) + 1
          br_wrap_dist = {1'b0, (br_redir_i.rob_idx - next_head[CORE_ROB_W-1:0])} + 6'd1;
          next_tail    = next_head + br_wrap_dist;
          if (oldest_exc_v_q && ((oldest_exc_br_dep_q & br_redir_i.chkpt_mask) != 4'b0000)) begin
            oldest_exc_v_q <= 1'b0;
          end
        end else if (br_redir_i.valid && !br_redir_i.mispred) begin
          for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
            br_dep_q[i] <= br_dep_q[i] & ~br_redir_i.chkpt_mask;
          end
          oldest_exc_br_dep_q <= oldest_exc_br_dep_q & ~br_redir_i.chkpt_mask;
        end

        // Record branch taken/mispred/target metadata for ROB entry
        if (br_redir_i.valid) begin
          br_taken_q[br_redir_i.rob_idx]   <= br_redir_i.actual_taken;
          br_mispred_q[br_redir_i.rob_idx] <= br_redir_i.mispred;
        end

        // 3. Execution CDB writebacks (ignore squashed ops on mispredict)
        for (int c = 0; c < 3; c = c + 1) begin
          if (cdb_wb_i[c].valid && valid_q[cdb_wb_i[c].rob_idx]) begin
            logic wb_killed;
            wb_killed = br_redir_i.valid && br_redir_i.mispred &&
                        ((br_dep_q[cdb_wb_i[c].rob_idx] & br_redir_i.chkpt_mask) != 4'b0000);
            if (!wb_killed) begin
              done_q[cdb_wb_i[c].rob_idx] <= 1'b1;
              if (cdb_wb_i[c].exc_valid) begin
                exc_valid_q[cdb_wb_i[c].rob_idx] <= 1'b1;
                exc_code_q[cdb_wb_i[c].rob_idx]  <= cdb_wb_i[c].exc_code;
                if (!oldest_exc_v_q || rob_is_older(cdb_wb_i[c].rob_idx, oldest_exc_idx_q, h0)) begin
                  oldest_exc_v_q      <= 1'b1;
                  oldest_exc_idx_q    <= cdb_wb_i[c].rob_idx;
                  oldest_exc_br_dep_q <= br_dep_q[cdb_wb_i[c].rob_idx];
                  oldest_exc_tval_q   <= cdb_wb_i[c].exc_tval;
                end
              end
            end
          end
        end

        // 4. ROB-head system execution handshake
        if (sys_exec_valid_i && (sys_exec_rob_idx_i == h0)) begin
          sys_pend_q         <= 1'b1;
          sys_mret_q         <= sys_do_mret_i;
          sys_sret_q         <= sys_do_sret_i;
          sys_sfence_q       <= sys_do_sfence_i;
          sys_sfence_scope_q <= sys_sfence_scope_i;
          sys_sfence_asid_q  <= sys_sfence_asid_i;
          sys_sfence_vaddr_q <= sys_sfence_vaddr_i;
          sys_fencei_q       <= sys_do_fencei_i;
          sys_flush_next_q   <= sys_flush_next_pc_i;
        end

        // 5. 2-Wide Allocation (blocked automatically by Rename on branch mispredict)
        if (disp_valid_i[0]) begin
          valid_q[t0]      <= 1'b1;
          done_q[t0]       <= disp_uop_i[0].exc_valid; // Pre-decoded fault completes immediately!
          exc_valid_q[t0]  <= disp_uop_i[0].exc_valid;
          exc_code_q[t0]   <= disp_uop_i[0].exc_code;
          br_dep_q[t0]     <= disp_uop_i[0].br_dep_mask;
          br_taken_q[t0]   <= 1'b0;
          br_mispred_q[t0] <= 1'b0;
          next_tail         = tail_q + 6'd1;
          if (disp_uop_i[0].exc_valid) begin
            if (!oldest_exc_v_q || rob_is_older(t0, oldest_exc_idx_q, h0)) begin
              oldest_exc_v_q      <= 1'b1;
              oldest_exc_idx_q    <= t0;
              oldest_exc_br_dep_q <= disp_uop_i[0].br_dep_mask;
              oldest_exc_tval_q   <= disp_raw_inst_i[0];
            end
          end
        end
        if (disp_valid_i[1]) begin
          valid_q[t1]      <= 1'b1;
          done_q[t1]       <= disp_uop_i[1].exc_valid;
          exc_valid_q[t1]  <= disp_uop_i[1].exc_valid;
          exc_code_q[t1]   <= disp_uop_i[1].exc_code;
          br_dep_q[t1]     <= disp_uop_i[1].br_dep_mask;
          br_taken_q[t1]   <= 1'b0;
          br_mispred_q[t1] <= 1'b0;
          next_tail         = tail_q + 6'd2;
        end

        head_q         <= next_head;
        tail_q         <= next_tail;
        rob_free_cnt_q <= 6'd32 - (next_tail - next_head);
        if (disp_valid_i[0] && (t0 == next_head[CORE_ROB_W-1:0])) begin
          h0_ftq_idx_q <= disp_uop_i[0].ftq_idx;
        end else if (disp_valid_i[1] && (t1 == next_head[CORE_ROB_W-1:0])) begin
          h0_ftq_idx_q <= disp_uop_i[1].ftq_idx;
        end else if (do_comm1) begin
          if (valid_q[h2]) h0_ftq_idx_q <= meta_q[h2].ftq_idx;
        end else if (do_comm0) begin
          if (valid_q[h1]) h0_ftq_idx_q <= meta_q[h1].ftq_idx;
        end
      end
    end
  end

  // Payload arrays without async reset (dfxtp_2)
  always_ff @(posedge clk_i) begin
    if (br_redir_i.valid) begin
      br_tgt_q[br_redir_i.rob_idx] <= br_redir_i.target_pc[31:1];
    end
    if (disp_valid_i[0]) begin
      meta_q[t0].rd_en       <= disp_uop_i[0].rd_en;
      meta_q[t0].arch_rd     <= disp_uop_i[0].arch_rd;
      meta_q[t0].pd          <= disp_uop_i[0].pd;
      meta_q[t0].old_pd      <= disp_uop_i[0].old_pd;
      meta_q[t0].ftq_idx     <= disp_uop_i[0].ftq_idx;
      meta_q[t0].ftq_offset  <= disp_uop_i[0].ftq_offset;
      meta_q[t0].is_ftq_end  <= disp_uop_i[0].is_ftq_end;
      meta_q[t0].is_rvc      <= disp_uop_i[0].is_rvc;
      meta_q[t0].is_store    <= disp_uop_i[0].is_store;
      meta_q[t0].is_load     <= disp_uop_i[0].is_load;
      meta_q[t0].is_branch   <= disp_uop_i[0].is_branch;
      meta_q[t0].is_serial   <= disp_uop_i[0].is_serial;
      meta_q[t0].lq_idx      <= disp_uop_i[0].lq_idx;
      meta_q[t0].sq_idx      <= disp_uop_i[0].sq_idx;
      meta_q[t0].exc_hi_half <= disp_exc_hi_i[0];
`ifndef TARGET_SKY130
      rvfi_insn_q[t0]   <= disp_raw_inst_i[0];
      rvfi_wdata_q[t0]  <= 32'd0;
      rvfi_maddr_q[t0]  <= 32'd0;
      rvfi_mrmask_q[t0] <= 4'd0;
      rvfi_mwmask_q[t0] <= 4'd0;
      rvfi_mrdata_q[t0] <= 32'd0;
      rvfi_mwdata_q[t0] <= 32'd0;
`endif
    end
    if (disp_valid_i[1]) begin
      meta_q[t1].rd_en       <= disp_uop_i[1].rd_en;
      meta_q[t1].arch_rd     <= disp_uop_i[1].arch_rd;
      meta_q[t1].pd          <= disp_uop_i[1].pd;
      meta_q[t1].old_pd      <= disp_uop_i[1].old_pd;
      meta_q[t1].ftq_idx     <= disp_uop_i[1].ftq_idx;
      meta_q[t1].ftq_offset  <= disp_uop_i[1].ftq_offset;
      meta_q[t1].is_ftq_end  <= disp_uop_i[1].is_ftq_end;
      meta_q[t1].is_rvc      <= disp_uop_i[1].is_rvc;
      meta_q[t1].is_store    <= disp_uop_i[1].is_store;
      meta_q[t1].is_load     <= disp_uop_i[1].is_load;
      meta_q[t1].is_branch   <= disp_uop_i[1].is_branch;
      meta_q[t1].is_serial   <= disp_uop_i[1].is_serial;
      meta_q[t1].lq_idx      <= disp_uop_i[1].lq_idx;
      meta_q[t1].sq_idx      <= disp_uop_i[1].sq_idx;
      meta_q[t1].exc_hi_half <= disp_exc_hi_i[1];
`ifndef TARGET_SKY130
      rvfi_insn_q[t1]   <= disp_raw_inst_i[1];
      rvfi_wdata_q[t1]  <= 32'd0;
      rvfi_maddr_q[t1]  <= 32'd0;
      rvfi_mrmask_q[t1] <= 4'd0;
      rvfi_mwmask_q[t1] <= 4'd0;
      rvfi_mrdata_q[t1] <= 32'd0;
      rvfi_mwdata_q[t1] <= 32'd0;
`endif
    end
`ifndef TARGET_SKY130
    for (int c = 0; c < 3; c = c + 1) begin
      if (cdb_wb_i[c].valid && cdb_wb_i[c].rd_en) begin
        rvfi_wdata_q[cdb_wb_i[c].rob_idx] <= cdb_wb_i[c].data;
      end
    end
    if (rvfi_mem_valid_i) begin
      rvfi_maddr_q[rvfi_mem_rob_idx_i]  <= rvfi_mem_addr_i;
      rvfi_mrmask_q[rvfi_mem_rob_idx_i] <= rvfi_mem_rmask_i;
      rvfi_mwmask_q[rvfi_mem_rob_idx_i] <= rvfi_mem_wmask_i;
      rvfi_mrdata_q[rvfi_mem_rob_idx_i] <= rvfi_mem_rdata_i;
      rvfi_mwdata_q[rvfi_mem_rob_idx_i] <= rvfi_mem_wdata_i;
    end
`endif
  end

endmodule
