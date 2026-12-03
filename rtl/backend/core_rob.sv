// SPDX-License-Identifier: MIT
// 32-Entry Circular Reorder Buffer (ROB) with 2-Wide Alloc/Commit, Single Oldest-Fault tval
// Compression, 1-Cycle Branch-Checkpoint Tail Restore, System Serialization & 2-Slot RVFI
//
// Optimizations (v1.2):
// - T1-4 : Per-entry local entry_alive[i] CDB writeback (cuts 32:1 mux round-trip off MemBlock->ROB).
// - T1-6 : Pre-cached h1_q / h0_meta_q / h1_meta_q (cuts 76x 32:1 head_q muxes), 20-bit VPN
//          sfence_vaddr, and TARGET_SKY130 dead FTQ Port 3 + is_branch pruning.
// - T1-13: Only control/valid FFs use async reset; payload arrays/buffers use unreset dfxtp (VCS X-clean).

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
  input  logic [19:0]                  sys_sfence_vaddr_i,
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
`ifndef TARGET_SKY130
    logic                      is_branch;
`endif
    logic                      is_serial;
    logic [CORE_LQ_W-1:0]      lq_idx;
    logic [CORE_SQ_W-1:0]      sq_idx;
    logic                      exc_hi_half;
  } rob_meta_t;

  // Async-reset control/status FFs
  logic [CORE_ROB_ENTRIES-1:0] valid_q;
  logic [CORE_ROB_ENTRIES-1:0] done_q;
  logic [CORE_ROB_ENTRIES-1:0] exc_valid_q;
  logic                        oldest_exc_v_q;
  logic                        mem_exc_pipe_v_q;
  logic                        sys_pend_q;
  logic [CORE_ROB_W:0]         head_q;
  logic [CORE_ROB_W-1:0]       h1_q;
  logic [CORE_ROB_W:0]         tail_q;
  logic [CORE_ROB_W:0]         rob_free_cnt_q;
  logic [CORE_FTQ_W-1:0]       h0_ftq_idx_q;
  logic                        trap_flush_v_q;
  logic                        trap_flush_sfence_v_q;

  // Unreset payload FFs (dfxtp; strictly gated by valid_q / oldest_exc_v_q / sys_pend_q / trap_flush_v_q)
  logic [CORE_ROB_ENTRIES-1:0][3:0]               exc_code_q;
  logic [CORE_ROB_ENTRIES-1:0][CORE_BR_MASK_W-1:0] br_dep_q;
  logic [CORE_ROB_ENTRIES-1:0]                    br_taken_q;
  logic [CORE_ROB_ENTRIES-1:0]                    br_mispred_q;
  rob_meta_t                                      meta_q [0:CORE_ROB_ENTRIES-1];
  rob_meta_t                                      h0_meta_q;
  rob_meta_t                                      h1_meta_q;
  logic [30:0]                                    br_tgt_q [0:CORE_ROB_ENTRIES-1];

  logic [CORE_ROB_W-1:0]       oldest_exc_idx_q;
  logic [CORE_BR_MASK_W-1:0]   oldest_exc_br_dep_q;
  logic [31:0]                 oldest_exc_tval_q;
  logic [CORE_ROB_W-1:0]       mem_exc_pipe_idx_q;
  logic [31:0]                 mem_exc_pipe_tval_q;

  logic                        sys_mret_q;
  logic                        sys_sret_q;
  logic                        sys_sfence_q;
  logic [1:0]                  sys_sfence_scope_q;
  logic [CORE_ASID_W-1:0]      sys_sfence_asid_q;
  logic [19:0]                 sys_sfence_vaddr_q;
  logic                        sys_fencei_q;
  logic                        sys_flush_next_q;

  logic [31:0]                 trap_flush_pc_q;
  logic [1:0]                  trap_flush_sf_scope_q;
  logic [CORE_ASID_W-1:0]      trap_flush_sf_asid_q;
  logic [19:0]                 trap_flush_sf_vaddr_q;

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

  logic [CORE_ROB_W-1:0] h0, h1, h2, h3, t0, t1;
  assign h0 = head_q[CORE_ROB_W-1:0];
  assign h1 = h1_q;
  assign h2 = h0 + 5'd2;
  assign h3 = h0 + 5'd3;
  assign t0 = tail_q[CORE_ROB_W-1:0];
  assign t1 = t0 + 5'd1;

  assign rob_head_idx_o = h0;
  assign rob_tail_idx_o = t0;
  assign rob_free_cnt_o = rob_free_cnt_q;

  // FTQ PC lookup for head (direct registered h0_ftq_idx_q) & head+1 (RVFI-only; pruned in TARGET_SKY130)
  assign ftq_pc_idx_o[0] = h0_ftq_idx_q;
`ifdef TARGET_SKY130
  assign ftq_pc_idx_o[1] = {CORE_FTQ_W{1'b0}};
`else
  assign ftq_pc_idx_o[1] = valid_q[h1] ? h1_meta_q.ftq_idx : {CORE_FTQ_W{1'b0}};
`endif

  // Parallel Kogge-Stone prefix adders for ROB head PC & sequential next-PC / cross-page +2 tval
  logic [30:0] pc_h0_hw, next_pc_h0_seq_hw;
  logic        pc_h0_cout_unused, next_pc_h0_cout_unused;
  logic [2:0]  h0_next_hw_off;
  assign h0_next_hw_off = {1'b0, h0_meta_q.ftq_offset} + ((h0_meta_q.is_rvc || exc_valid_q[h0]) ? 3'd1 : 3'd2);

  core_prefix_adder #(.WIDTH(31)) u_pc_h0_add (
    .a_i    (ftq_pc_start_i[0]),
    .b_i    ({29'd0, h0_meta_q.ftq_offset}),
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

  logic [31:0] pc_h0, next_pc_h0;
  assign pc_h0 = {pc_h0_hw, 1'b0};
`ifdef TARGET_SKY130
  // In TARGET_SKY130 next_pc_h0 is only used by SFENCE/FENCE.I/CSR flush (never branches!)
  assign next_pc_h0 = {next_pc_h0_seq_hw, 1'b0};
`else
  logic [31:0] pc_h1, next_pc_h1;
  assign pc_h1      = {ftq_pc_start_i[1], 1'b0} + {29'd0, h1_meta_q.ftq_offset, 1'b0};
  assign next_pc_h0 = h0_meta_q.is_branch ? {br_tgt_q[h0], 1'b0} : {next_pc_h0_seq_hw, 1'b0};
  assign next_pc_h1 = h1_meta_q.is_branch ? {br_tgt_q[h1], 1'b0} : (pc_h1 + (h1_meta_q.is_rvc ? 32'd2 : 32'd4));
`endif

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

  // Pack incoming dispatch metadata
  rob_meta_t disp_meta0, disp_meta1;
  always_comb begin
    disp_meta0.rd_en       = disp_uop_i[0].rd_en;
    disp_meta0.arch_rd     = disp_uop_i[0].arch_rd;
    disp_meta0.pd          = disp_uop_i[0].pd;
    disp_meta0.old_pd      = disp_uop_i[0].old_pd;
    disp_meta0.ftq_idx     = disp_uop_i[0].ftq_idx;
    disp_meta0.ftq_offset  = disp_uop_i[0].ftq_offset;
    disp_meta0.is_ftq_end  = disp_uop_i[0].is_ftq_end;
    disp_meta0.is_rvc      = disp_uop_i[0].is_rvc;
    disp_meta0.is_store    = disp_uop_i[0].is_store;
    disp_meta0.is_load     = disp_uop_i[0].is_load;
`ifndef TARGET_SKY130
    disp_meta0.is_branch   = disp_uop_i[0].is_branch;
`endif
    disp_meta0.is_serial   = disp_uop_i[0].is_serial;
    disp_meta0.lq_idx      = disp_uop_i[0].lq_idx;
    disp_meta0.sq_idx      = disp_uop_i[0].sq_idx;
    disp_meta0.exc_hi_half = disp_exc_hi_i[0];

    disp_meta1.rd_en       = disp_uop_i[1].rd_en;
    disp_meta1.arch_rd     = disp_uop_i[1].arch_rd;
    disp_meta1.pd          = disp_uop_i[1].pd;
    disp_meta1.old_pd      = disp_uop_i[1].old_pd;
    disp_meta1.ftq_idx     = disp_uop_i[1].ftq_idx;
    disp_meta1.ftq_offset  = disp_uop_i[1].ftq_offset;
    disp_meta1.is_ftq_end  = disp_uop_i[1].is_ftq_end;
    disp_meta1.is_rvc      = disp_uop_i[1].is_rvc;
    disp_meta1.is_store    = disp_uop_i[1].is_store;
    disp_meta1.is_load     = disp_uop_i[1].is_load;
`ifndef TARGET_SKY130
    disp_meta1.is_branch   = disp_uop_i[1].is_branch;
`endif
    disp_meta1.is_serial   = disp_uop_i[1].is_serial;
    disp_meta1.lq_idx      = disp_uop_i[1].lq_idx;
    disp_meta1.sq_idx      = disp_uop_i[1].sq_idx;
    disp_meta1.exc_hi_half = disp_exc_hi_i[1];
  end

  // Commit Decision Logic (In-Order at ROB Head; driven from 0.0ns h0_meta_q / h1_meta_q!)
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

  assign take_irq = valid_q[h0] && csr_live_i.irq_pending &&
                    !wait_fencei && !sys_pend_q && !h0_meta_q.is_serial && !h0_meta_q.is_load;
  assign take_exc = !take_irq && h0_ready && exc_valid_q[h0];

  assign do_comm0 = !take_irq && !take_exc && h0_ready;
  // Suppress 2-wide commit while irq_pending so an even-length load+branch loop cannot starve take_irq!
  assign do_comm1 = do_comm0 && h1_ready &&
                    !csr_live_i.irq_pending &&
                    !exc_valid_q[h1] &&
                    !h0_meta_q.is_serial && !h1_meta_q.is_serial &&
                    !sys_pend_q &&
                    !(h0_meta_q.is_store && h1_meta_q.is_store);

  // Outputs to Rename, FTQ, MemBlock, CSR (all from 0.0ns h0_meta_q / h1_meta_q!)
  assign comm_valid_o        = {do_comm1, do_comm0};
  assign comm_rd_en_o        = {h1_meta_q.rd_en,   h0_meta_q.rd_en};
  assign comm_arch_rd_o[0]   = h0_meta_q.arch_rd;
  assign comm_arch_rd_o[1]   = h1_meta_q.arch_rd;
  assign comm_pd_o[0]        = h0_meta_q.pd;
  assign comm_pd_o[1]        = h1_meta_q.pd;
  assign comm_old_pd_o[0]    = h0_meta_q.old_pd;
  assign comm_old_pd_o[1]    = h1_meta_q.old_pd;

  assign comm_ftq_end_o      = {h1_meta_q.is_ftq_end | br_mispred_q[h1], h0_meta_q.is_ftq_end | br_mispred_q[h0]};
  assign comm_ftq_idx_o[0]   = h0_meta_q.ftq_idx;
  assign comm_ftq_idx_o[1]   = h1_meta_q.ftq_idx;
  assign comm_br_taken_o     = {br_taken_q[h1],   br_taken_q[h0]};
  assign comm_br_mispred_o   = {br_mispred_q[h1], br_mispred_q[h0]};
  assign comm_target_pc_o[0] = br_tgt_q[h0];
  assign comm_target_pc_o[1] = br_tgt_q[h1];

  assign comm_store_valid_o  = (do_comm0 && h0_meta_q.is_store) || (do_comm1 && h1_meta_q.is_store);
  assign comm_sq_idx_o       = (do_comm0 && h0_meta_q.is_store) ? h0_meta_q.sq_idx : h1_meta_q.sq_idx;
  assign comm_load_valid_o   = {(do_comm1 && h1_meta_q.is_load), (do_comm0 && h0_meta_q.is_load)};
  assign comm_lq_idx_o[0]    = h0_meta_q.lq_idx;
  assign comm_lq_idx_o[1]    = h1_meta_q.lq_idx;

  assign retire_cnt_o        = do_comm1 ? 2'd2 : (do_comm0 ? 2'd1 : 2'd0);

  // Trap / MRET / SRET / Global Flush Generation
  trap_flush_t trap_flush_comb;

  always_comb begin
    logic [31:0] exc_tval;
    if (exc_code_q[h0] == EXC_INSN_ACCESS_FAULT || exc_code_q[h0] == EXC_INSN_PAGE_FAULT) begin
      exc_tval = h0_meta_q.exc_hi_half ? {next_pc_h0_seq_hw, 1'b0} : pc_h0;
    end else if (exc_code_q[h0] == EXC_BREAKPOINT) begin
      exc_tval = pc_h0;
    end else if (exc_code_q[h0] == EXC_ECALL_U || exc_code_q[h0] == EXC_ECALL_S || exc_code_q[h0] == EXC_ECALL_M) begin
      exc_tval = 32'd0;
    end else begin
      exc_tval = (mem_exc_pipe_v_q && (mem_exc_pipe_idx_q == h0)) ? mem_exc_pipe_tval_q :
                 ((oldest_exc_v_q  && (oldest_exc_idx_q   == h0)) ? oldest_exc_tval_q   : 32'd0);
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

    trap_flush_o              = '0;
    trap_flush_o.flush_valid  = trap_flush_v_q;
    trap_flush_o.flush_pc     = trap_flush_pc_q;
    trap_flush_o.sfence_valid = trap_flush_sfence_v_q;
    trap_flush_o.sfence_scope = trap_flush_sf_scope_q;
    trap_flush_o.sfence_asid  = trap_flush_sf_asid_q;
    trap_flush_o.sfence_vaddr = trap_flush_sf_vaddr_q;
    trap_flush_o.fencei_valid = trap_flush_comb.fencei_valid;
  end

  // T1-4: Per-entry local entry_alive[i] CDB writeback decode (cuts 32:1 mux round-trip!)
  logic [CORE_ROB_ENTRIES-1:0] entry_alive;
  logic [CORE_ROB_ENTRIES-1:0] wb_set_done;
  logic [CORE_ROB_ENTRIES-1:0] wb_set_exc;
  logic [3:0]                  wb_exc_code [0:CORE_ROB_ENTRIES-1];

  always_comb begin
    for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
      logic c0, c1, c2;
      logic e0, e1, e2;
      entry_alive[i] = valid_q[i] &&
                       !(br_redir_i.valid && br_redir_i.mispred &&
                         ((br_dep_q[i] & br_redir_i.chkpt_mask) != 4'b0000));
      c0 = cdb_wb_i[0].valid && (cdb_wb_i[0].rob_idx == i[CORE_ROB_W-1:0]);
      c1 = cdb_wb_i[1].valid && (cdb_wb_i[1].rob_idx == i[CORE_ROB_W-1:0]);
      c2 = cdb_wb_i[2].valid && (cdb_wb_i[2].rob_idx == i[CORE_ROB_W-1:0]);
      e0 = c0 && cdb_wb_i[0].exc_valid;
      e1 = c1 && cdb_wb_i[1].exc_valid;
      e2 = c2 && cdb_wb_i[2].exc_valid;

      wb_set_done[i] = entry_alive[i] && (c0 || c1 || c2);
      wb_set_exc[i]  = entry_alive[i] && (e0 || e1 || e2);
      wb_exc_code[i] = e0 ? cdb_wb_i[0].exc_code :
                       (e1 ? cdb_wb_i[1].exc_code : cdb_wb_i[2].exc_code);
    end
  end

  // Parallel 2-level oldest-exception tournament with 1-cycle pipelined CDB2 (MemBlock) tval
  // staging (severs u_memblock -> u_rob 2-level age tournament completely, 0-cycle IPC impact!)
  logic                      mem_exc_in_v;
  logic                      next_exc_v;
  logic                      exc_pay_we;
  logic [CORE_ROB_W-1:0]     next_exc_idx;
  logic [CORE_BR_MASK_W-1:0] next_exc_dep;
  logic [31:0]               next_exc_tval;

  assign mem_exc_in_v = cdb_wb_i[2].valid && cdb_wb_i[2].exc_valid && entry_alive[cdb_wb_i[2].rob_idx];

  always_comb begin
    logic                      cur_v, v0, v1, v2, vd;
    logic [CORE_ROB_W-1:0]     d_cur, d_0, d_1, d_2;
    logic                      wa_v, wb_v, wab_v;
    logic                      pick_0, pick_2, pick_b;
    logic [CORE_ROB_W-1:0]     wa_idx, wa_d, wb_idx, wb_d, wab_idx;
    logic [31:0]               wa_tval, wb_tval, wab_tval;
    logic [CORE_BR_MASK_W-1:0] cur_dep_m, dep0_m, dep1_m, dep2_m;
    logic [CORE_BR_MASK_W-1:0] wa_dep, wb_dep, wab_dep;
    logic                      br_clr;

    br_clr = br_redir_i.valid && !br_redir_i.mispred;

    cur_v = oldest_exc_v_q;
    if (cur_v) begin
      if (do_comm0 && (oldest_exc_idx_q == h0)) cur_v = 1'b0;
      if (do_comm1 && (oldest_exc_idx_q == h1)) cur_v = 1'b0;
      if (br_redir_i.valid && br_redir_i.mispred &&
          ((oldest_exc_br_dep_q & br_redir_i.chkpt_mask) != 4'b0000)) begin
        cur_v = 1'b0;
      end
    end

    v0 = cdb_wb_i[0].valid && cdb_wb_i[0].exc_valid && entry_alive[cdb_wb_i[0].rob_idx];
    v1 = cdb_wb_i[1].valid && cdb_wb_i[1].exc_valid && entry_alive[cdb_wb_i[1].rob_idx];
    v2 = mem_exc_pipe_v_q && entry_alive[mem_exc_pipe_idx_q];
    vd = disp_valid_i[0] && disp_uop_i[0].exc_valid;

    // Parallel 5-bit relative ages from h0 (all inputs from 0.0ns FFs / fast ALU/CSR!)
    d_cur = oldest_exc_idx_q    - h0;
    d_0   = cdb_wb_i[0].rob_idx - h0;
    d_1   = cdb_wb_i[1].rob_idx - h0;
    d_2   = mem_exc_pipe_idx_q  - h0;

    cur_dep_m = br_clr ? (oldest_exc_br_dep_q            & ~br_redir_i.chkpt_mask) : oldest_exc_br_dep_q;
    dep0_m    = br_clr ? (br_dep_q[cdb_wb_i[0].rob_idx]  & ~br_redir_i.chkpt_mask) : br_dep_q[cdb_wb_i[0].rob_idx];
    dep1_m    = br_clr ? (br_dep_q[cdb_wb_i[1].rob_idx]  & ~br_redir_i.chkpt_mask) : br_dep_q[cdb_wb_i[1].rob_idx];
    dep2_m    = br_clr ? (br_dep_q[mem_exc_pipe_idx_q]   & ~br_redir_i.chkpt_mask) : br_dep_q[mem_exc_pipe_idx_q];

    // Level 1A: older of (cur, cdb0)
    pick_0  = v0 && (!cur_v || (d_0 < d_cur));
    wa_v    = cur_v || v0;
    wa_idx  = pick_0 ? cdb_wb_i[0].rob_idx : oldest_exc_idx_q;
    wa_d    = pick_0 ? d_0                 : d_cur;
    wa_dep  = pick_0 ? dep0_m              : cur_dep_m;
    wa_tval = pick_0 ? cdb_wb_i[0].exc_tval : oldest_exc_tval_q;

    // Level 1B: older of (cdb1, pipelined cdb2)
    pick_2  = v2 && (!v1 || (d_2 < d_1));
    wb_v    = v1 || v2;
    wb_idx  = pick_2 ? mem_exc_pipe_idx_q  : cdb_wb_i[1].rob_idx;
    wb_d    = pick_2 ? d_2                 : d_1;
    wb_dep  = pick_2 ? dep2_m              : dep1_m;
    wb_tval = pick_2 ? mem_exc_pipe_tval_q : cdb_wb_i[1].exc_tval;

    // Level 2: older of (wa, wb)
    pick_b   = wb_v && (!wa_v || (wb_d < wa_d));
    wab_v    = wa_v || wb_v;
    wab_idx  = pick_b ? wb_idx  : wa_idx;
    wab_dep  = pick_b ? wb_dep  : wa_dep;
    wab_tval = pick_b ? wb_tval : wa_tval;

    // Newly dispatched t0 is strictly younger than every existing ROB entry -> only taken if !wab_v!
    next_exc_v    = wab_v || vd;
    exc_pay_we    = wab_v || vd;
    next_exc_idx  = wab_v ? wab_idx  : t0;
    next_exc_dep  = wab_v ? wab_dep  : disp_uop_i[0].br_dep_mask;
    next_exc_tval = wab_v ? wab_tval : disp_raw_inst_i[0];
  end

  // Next head / tail pointer computation (shared between async-reset and unreset FF blocks)
  logic                  do_flush_all;
  logic [CORE_ROB_W:0]   next_head_c;
  logic [CORE_ROB_W:0]   next_tail_c;
  logic [CORE_ROB_W-1:0] next_h0_c, next_h1_c;

  assign do_flush_all = trap_flush_comb.flush_valid || trap_flush_v_q;

  always_comb begin
    logic [CORE_ROB_W:0] br_wrap_dist;
    next_head_c = do_comm1 ? (head_q + 6'd2) :
                  (do_comm0 ? (head_q + 6'd1) : head_q);
    next_tail_c = tail_q;
    if (br_redir_i.valid && br_redir_i.mispred) begin
      br_wrap_dist = {1'b0, (br_redir_i.rob_idx - next_head_c[CORE_ROB_W-1:0])} + 6'd1;
      next_tail_c  = next_head_c + br_wrap_dist;
    end else if (disp_valid_i[1]) begin
      next_tail_c  = tail_q + 6'd2;
    end else if (disp_valid_i[0]) begin
      next_tail_c  = tail_q + 6'd1;
    end
    next_h0_c = next_head_c[CORE_ROB_W-1:0];
    next_h1_c = next_h0_c + 5'd1;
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
      rvfi_o[0].rd_addr   = (do_comm0 && h0_meta_q.rd_en) ? h0_meta_q.arch_rd : 5'd0;
      rvfi_o[0].rd_wdata  = (do_comm0 && h0_meta_q.rd_en) ? rvfi_wdata_q[h0] : 32'd0;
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
      rvfi_o[1].rd_addr   = h1_meta_q.rd_en ? h1_meta_q.arch_rd : 5'd0;
      rvfi_o[1].rd_wdata  = h1_meta_q.rd_en ? rvfi_wdata_q[h1] : 32'd0;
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

  // Sequential ROB Control Update (async-reset dfrtp FFs ONLY: ~127 FFs)
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_q               <= 32'd0;
      done_q                <= 32'd0;
      exc_valid_q           <= 32'd0;
      head_q                <= 6'd0;
      h1_q                  <= 5'd1;
      tail_q                <= 6'd0;
      rob_free_cnt_q        <= 6'd32;
      h0_ftq_idx_q          <= {CORE_FTQ_W{1'b0}};
      oldest_exc_v_q        <= 1'b0;
      mem_exc_pipe_v_q      <= 1'b0;
      sys_pend_q            <= 1'b0;
      trap_flush_v_q        <= 1'b0;
      trap_flush_sfence_v_q <= 1'b0;
`ifndef TARGET_SKY130
      rvfi_order_q          <= 64'd0;
`endif
    end else begin
`ifndef TARGET_SKY130
      rvfi_order_q <= rvfi_order_q + {62'd0, retire_cnt_o};
`endif

      if (trap_flush_v_q) begin
        trap_flush_v_q        <= 1'b0;
        trap_flush_sfence_v_q <= 1'b0;
      end else if (trap_flush_comb.flush_valid) begin
        trap_flush_v_q        <= 1'b1;
        trap_flush_sfence_v_q <= trap_flush_comb.sfence_valid;
      end else begin
        trap_flush_v_q        <= 1'b0;
        trap_flush_sfence_v_q <= 1'b0;
      end

      if (do_flush_all) begin
        valid_q        <= 32'd0;
        done_q         <= 32'd0;
        exc_valid_q    <= 32'd0;
        head_q         <= 6'd0;
        h1_q           <= 5'd1;
        tail_q         <= 6'd0;
        rob_free_cnt_q <= 6'd32;
        h0_ftq_idx_q   <= {CORE_FTQ_W{1'b0}};
        oldest_exc_v_q   <= 1'b0;
        mem_exc_pipe_v_q <= 1'b0;
        sys_pend_q       <= 1'b0;
      end else begin
        // 1. Commit retirement
        if (do_comm0) begin
          valid_q[h0] <= 1'b0;
          if (sys_pend_q) sys_pend_q <= 1'b0;
        end
        if (do_comm1) begin
          valid_q[h1] <= 1'b0;
        end

        // 2. Branch mispredict squash + 3. Per-entry CDB writeback
        for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
          if (br_redir_i.valid && br_redir_i.mispred &&
              valid_q[i] && ((br_dep_q[i] & br_redir_i.chkpt_mask) != 4'b0000)) begin
            valid_q[i]     <= 1'b0;
            done_q[i]      <= 1'b0;
            exc_valid_q[i] <= 1'b0;
          end else if (wb_set_done[i]) begin
            done_q[i] <= 1'b1;
            if (wb_set_exc[i]) exc_valid_q[i] <= 1'b1;
          end
        end

        oldest_exc_v_q   <= next_exc_v;
        mem_exc_pipe_v_q <= mem_exc_in_v;

        // 4. ROB-head system execution handshake
        if (sys_exec_valid_i && (sys_exec_rob_idx_i == h0)) begin
          sys_pend_q <= 1'b1;
        end

        // 5. 2-Wide Allocation
        if (disp_valid_i[0]) begin
          valid_q[t0]     <= 1'b1;
          done_q[t0]      <= disp_uop_i[0].exc_valid;
          exc_valid_q[t0] <= disp_uop_i[0].exc_valid;
        end
        if (disp_valid_i[1]) begin
          valid_q[t1]     <= 1'b1;
          done_q[t1]      <= disp_uop_i[1].exc_valid;
          exc_valid_q[t1] <= disp_uop_i[1].exc_valid;
        end

        head_q         <= next_head_c;
        h1_q           <= next_h1_c;
        tail_q         <= next_tail_c;
        rob_free_cnt_q <= 6'd32 - (next_tail_c - next_head_c);

        if (disp_valid_i[0] && (t0 == next_h0_c)) begin
          h0_ftq_idx_q <= disp_uop_i[0].ftq_idx;
        end else if (disp_valid_i[1] && (t1 == next_h0_c)) begin
          h0_ftq_idx_q <= disp_uop_i[1].ftq_idx;
        end else if (do_comm1) begin
          if (valid_q[h2]) h0_ftq_idx_q <= meta_q[h2].ftq_idx;
        end else if (do_comm0) begin
          if (valid_q[h1]) h0_ftq_idx_q <= h1_meta_q.ftq_idx;
        end
      end
    end
  end

  // Unreset Payload Registers (dfxtp; 100% gated by async-reset control bits for VCS X-clean!)
  always_ff @(posedge clk_i) begin
    if (!trap_flush_v_q && trap_flush_comb.flush_valid) begin
      trap_flush_pc_q       <= trap_flush_comb.flush_pc;
      trap_flush_sf_scope_q <= trap_flush_comb.sfence_scope;
      trap_flush_sf_asid_q  <= trap_flush_comb.sfence_asid;
      trap_flush_sf_vaddr_q <= trap_flush_comb.sfence_vaddr;
    end

    if (!do_flush_all) begin
      if (br_redir_i.valid && !br_redir_i.mispred) begin
        for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
          if (valid_q[i]) br_dep_q[i] <= br_dep_q[i] & ~br_redir_i.chkpt_mask;
        end
      end

      if (br_redir_i.valid) begin
        br_taken_q[br_redir_i.rob_idx]   <= br_redir_i.actual_taken;
        br_mispred_q[br_redir_i.rob_idx] <= br_redir_i.mispred;
        br_tgt_q[br_redir_i.rob_idx]     <= br_redir_i.target_pc[31:1];
      end

      for (int i = 0; i < CORE_ROB_ENTRIES; i = i + 1) begin
        if (wb_set_exc[i]) begin
          exc_code_q[i] <= wb_exc_code[i];
        end
      end

      if (exc_pay_we) begin
        oldest_exc_idx_q    <= next_exc_idx;
        oldest_exc_br_dep_q <= next_exc_dep;
        oldest_exc_tval_q   <= next_exc_tval;
      end
      if (mem_exc_in_v) begin
        mem_exc_pipe_idx_q  <= cdb_wb_i[2].rob_idx;
        mem_exc_pipe_tval_q <= cdb_wb_i[2].exc_tval;
      end

      if (sys_exec_valid_i && (sys_exec_rob_idx_i == h0)) begin
        sys_mret_q         <= sys_do_mret_i;
        sys_sret_q         <= sys_do_sret_i;
        sys_sfence_q       <= sys_do_sfence_i;
        sys_sfence_scope_q <= sys_sfence_scope_i;
        sys_sfence_asid_q  <= sys_sfence_asid_i;
        sys_sfence_vaddr_q <= sys_sfence_vaddr_i;
        sys_fencei_q       <= sys_do_fencei_i;
        sys_flush_next_q   <= sys_flush_next_pc_i;
      end

      if (disp_valid_i[0]) begin
        exc_code_q[t0]   <= disp_uop_i[0].exc_code;
        br_dep_q[t0]     <= disp_uop_i[0].br_dep_mask;
        br_taken_q[t0]   <= 1'b0;
        br_mispred_q[t0] <= 1'b0;
        meta_q[t0]       <= disp_meta0;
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
        exc_code_q[t1]   <= disp_uop_i[1].exc_code;
        br_dep_q[t1]     <= disp_uop_i[1].br_dep_mask;
        br_taken_q[t1]   <= 1'b0;
        br_mispred_q[t1] <= 1'b0;
        meta_q[t1]       <= disp_meta1;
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

      // Pre-cached h0_meta_q / h1_meta_q (T1-6)
      if (disp_valid_i[0] && (t0 == next_h0_c)) begin
        h0_meta_q <= disp_meta0;
      end else if (disp_valid_i[1] && (t1 == next_h0_c)) begin
        h0_meta_q <= disp_meta1;
      end else if (do_comm1) begin
        h0_meta_q <= meta_q[h2];
      end else if (do_comm0) begin
        h0_meta_q <= h1_meta_q;
      end

      if (disp_valid_i[0] && (t0 == next_h1_c)) begin
        h1_meta_q <= disp_meta0;
      end else if (disp_valid_i[1] && (t1 == next_h1_c)) begin
        h1_meta_q <= disp_meta1;
      end else if (do_comm1) begin
        h1_meta_q <= meta_q[h3];
      end else if (do_comm0) begin
        h1_meta_q <= meta_q[h2];
      end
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

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No-op during reset
    end else begin
      if (h1_q !== (h0 + 5'd1)) begin
        $fatal(1, "core_rob: h1_q=%0d != h0+1=%0d", h1_q, (h0 + 5'd1));
      end
      if (valid_q[h0] && (h0_meta_q !== meta_q[h0])) begin
        $fatal(1, "core_rob: h0_meta_q mismatch at h0=%0d", h0);
      end
      if (valid_q[h1] && (h1_meta_q !== meta_q[h1])) begin
        $fatal(1, "core_rob: h1_meta_q mismatch at h1=%0d", h1);
      end
    end
  end
`endif

endmodule
