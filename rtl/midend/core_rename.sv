// SPDX-License-Identifier: MIT
// 2-Wide Register Rename, 4-Slot Branch Checkpoint, 3-Pointer Zero-Leak Freelist & Dispatch
//
// Invariants:
// - p0 is hardwired x0 (never allocated/freed, always ready).
// - 3-pointer circular 32-entry Freelist (fl_head_q, fl_comm_head_q, fl_tail_q):
//     * Branch mispredict restores fl_head_q from chkpt[cid] in 1 cycle.
//     * Global trap_flush restores fl_head_q <= fl_comm_head_q in 1 cycle (zero leaks!).
// - Max 1 branch checkpoint allocated per cycle; serial instructions dispatch singly.
// - Intra-pair RAW/WAW bypass between Slot 0 and Slot 1 in same rename cycle.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_mem_defs.svh"

module core_rename (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  // 2-Wide Decoded Micro-Ops from Decode stage
  input  dec_uop_t [1:0]               dec_i,
  output logic [1:0]                   dec_ready_o,

  // Resource availability from ROB, 3 Split IQs (T1-2: 1-bit registered ge1/ge2), and MemBlock LQ/SQ
  input  logic [CORE_ROB_W:0]          rob_free_cnt_i,
  input  logic [CORE_ROB_W-1:0]        rob_tail_i,
  input  logic                         iq0_ge1_i,
  input  logic                         iq0_ge2_i,
  input  logic                         iq1_ge1_i,
  input  logic                         iq1_ge2_i,
  input  logic                         iqm_ge1_i,
  input  logic                         iqm_ge2_i,
  input  logic [CORE_LQ_W:0]           lq_free_cnt_i,
  input  logic [CORE_SQ_W:0]           sq_free_cnt_i,
  input  logic [1:0][CORE_LQ_W-1:0]    alloc_lq_idx_i,
  input  logic [1:0][CORE_SQ_W-1:0]    alloc_sq_idx_i,

  // Wakeup / Writeback ready clears (from RF-stage early wkp + CDB WB)
  input  logic [2:0]                   wkp_valid_i,
  input  logic [2:0][CORE_PRF_W-1:0]   wkp_pd_i,
  input  cdb_wb_t [2:0]                cdb_wb_i,

  // 1-cycle Branch Redirect / Resolution & Global Trap Flush
  input  br_redir_t                    br_redir_i,
  input  trap_flush_t                  trap_flush_i,

  // Commit notifications from ROB (up to 2-wide architectural update & free)
  input  logic [1:0]                   comm_valid_i,
  input  logic [1:0]                   comm_rd_en_i,
  input  logic [1:0][CORE_AREG_W-1:0]  comm_arch_rd_i,
  input  logic [1:0][CORE_PRF_W-1:0]   comm_pd_i,
  input  logic [1:0][CORE_PRF_W-1:0]   comm_old_pd_i,

  // 2-Wide Dispatched Micro-Ops to ROB / IQs / MemBlock
  output logic [1:0]                   disp_valid_o,
  output rn_uop_t [1:0]                disp_uop_o,
  output mem_alloc_t [1:0]             mem_alloc_o,
  output logic [1:0][31:0]             disp_raw_inst_o,
  output logic [1:0]                   disp_exc_hi_o
);

  // Speculative & Architectural RATs (entry 0 always 0)
  logic [CORE_PRF_W-1:0] srat_q [0:31];
  logic [CORE_PRF_W-1:0] arat_q [0:31];

  // 3-Pointer Circular 32-Entry Freelist (6-bit wrap counters)
  logic [CORE_PRF_W-1:0] fl_ring_q [0:31];
  logic [5:0]            fl_head_q;       // Speculative pop pointer
  logic [5:0]            fl_comm_head_q;  // Architectural pop pointer (tracks ROB commit)
  logic [5:0]            fl_tail_q;       // Architectural push pointer (freed old_pd at commit)

  // Physical Register Busy Bitvector (1 = result not yet woken/written)
  logic [CORE_PRF_ENTRIES-1:0] busy_q;

  // 4-Slot Branch Checkpoint Storage (chkpt_valid_q async-reset; payloads unreset dfxtp per T1-13)
  logic [CORE_BR_CHKPT_NUM-1:0]                      chkpt_valid_q;
  logic [CORE_BR_CHKPT_NUM-1:0][CORE_BR_MASK_W-1:0]  chkpt_dep_mask_q;
  logic [CORE_BR_CHKPT_NUM-1:0][5:0]                 chkpt_fl_head_q;
  logic [CORE_PRF_W-1:0]                             chkpt_srat_q [0:CORE_BR_CHKPT_NUM-1][0:31];

  // T1-2: 1-bit round-robin toggle for pure ALU IQ0/IQ1 balancing
  logic                                              alu_rr_q;

  // Active unresolved branch mask
  logic [CORE_BR_MASK_W-1:0] active_br_mask;
  assign active_br_mask = chkpt_valid_q;

  // Freelist available count
  logic [5:0] fl_free_cnt;
  assign fl_free_cnt = fl_tail_q - fl_head_q;

  // Pick a free checkpoint slot (0..3)
  logic                    chkpt_avail;
  logic [CORE_BR_ID_W-1:0] free_chkpt_id;
  always_comb begin
    chkpt_avail   = 1'b0;
    free_chkpt_id = 2'd0;
    for (int c = 0; c < CORE_BR_CHKPT_NUM; c = c + 1) begin
      if (!chkpt_valid_q[c] && !chkpt_avail) begin
        chkpt_avail   = 1'b1;
        free_chkpt_id = c[CORE_BR_ID_W-1:0];
      end
    end
  end

  // T1-2: Fast 1-bit ge1/ge2 + conflict-aware round-robin IQ routing (zero 4-bit comparators!)
  logic [1:0] iq_sel_0, iq_sel_1;
  always_comb begin
    logic pref_iq0;
    // Prefer whichever ALU IQ has >=2 free slots over one with 1; tie-break with alu_rr_q
    pref_iq0 = !iq1_ge1_i                ? 1'b1 :
               !iq0_ge1_i                ? 1'b0 :
               (iq0_ge2_i && !iq1_ge2_i) ? 1'b1 :
               (iq1_ge2_i && !iq0_ge2_i) ? 1'b0 :
               !alu_rr_q;

    iq_sel_0 = dec_i[0].iq_sel;
    iq_sel_1 = dec_i[1].iq_sel;

    if (dec_i[0].any_alu) begin
      // Steer Slot 0 pure ALU away from Slot 1's fixed IQ (BRU on IQ0 / MDU-CSR on IQ1)
      if (dec_i[1].valid && !dec_i[1].exc_valid && !dec_i[1].any_alu &&
          (dec_i[1].iq_sel == IQ_SEL_ALU0) && iq1_ge1_i) begin
        iq_sel_0 = IQ_SEL_ALU1;
      end else if (dec_i[1].valid && !dec_i[1].exc_valid && !dec_i[1].any_alu &&
                   (dec_i[1].iq_sel == IQ_SEL_ALU1) && iq0_ge1_i) begin
        iq_sel_0 = IQ_SEL_ALU0;
      end else begin
        iq_sel_0 = pref_iq0 ? IQ_SEL_ALU0 : IQ_SEL_ALU1;
      end
    end

    if (dec_i[1].any_alu) begin
      if (dec_i[0].valid && !dec_i[0].exc_valid && (iq_sel_0 == IQ_SEL_ALU0)) begin
        iq_sel_1 = iq1_ge1_i ? IQ_SEL_ALU1 : IQ_SEL_ALU0;
      end else if (dec_i[0].valid && !dec_i[0].exc_valid && (iq_sel_0 == IQ_SEL_ALU1)) begin
        iq_sel_1 = iq0_ge1_i ? IQ_SEL_ALU0 : IQ_SEL_ALU1;
      end else begin
        iq_sel_1 = pref_iq0 ? IQ_SEL_ALU0 : IQ_SEL_ALU1;
      end
    end
  end

  // Dispatch admissibility check (Slot 0, then Slot 1)
  logic stall_redirect;
  assign stall_redirect = trap_flush_i.flush_valid || (br_redir_i.valid && br_redir_i.mispred);

  logic       need_rd0, need_rd1;
  logic       need_iq0_0, need_iq1_0, need_iqm_0;
  logic       need_iq0_1, need_iq1_1, need_iqm_1;
  logic       can_disp0, can_disp1;

  assign need_rd0   = dec_i[0].valid && !dec_i[0].exc_valid && dec_i[0].rd_en && (dec_i[0].rd != 5'd0);
  assign need_rd1   = dec_i[1].valid && !dec_i[1].exc_valid && dec_i[1].rd_en && (dec_i[1].rd != 5'd0);

  assign need_iq0_0 = dec_i[0].valid && !dec_i[0].exc_valid && (iq_sel_0 == IQ_SEL_ALU0);
  assign need_iq1_0 = dec_i[0].valid && !dec_i[0].exc_valid && (iq_sel_0 == IQ_SEL_ALU1);
  assign need_iqm_0 = dec_i[0].valid && !dec_i[0].exc_valid && (iq_sel_0 == IQ_SEL_MEM);

  assign need_iq0_1 = dec_i[1].valid && !dec_i[1].exc_valid && (iq_sel_1 == IQ_SEL_ALU0);
  assign need_iq1_1 = dec_i[1].valid && !dec_i[1].exc_valid && (iq_sel_1 == IQ_SEL_ALU1);
  assign need_iqm_1 = dec_i[1].valid && !dec_i[1].exc_valid && (iq_sel_1 == IQ_SEL_MEM);

  always_comb begin
    logic [5:0]            fl_req0, fl_req01;
    logic [CORE_LQ_W:0]    lq_req0, lq_req01;
    logic [CORE_SQ_W:0]    sq_req0, sq_req01;
    logic                  br_ok0, br_ok1;
    logic                  iq_ok0, iq_ok1;

    fl_req0  = need_rd0 ? 6'd1 : 6'd0;
    fl_req01 = fl_req0 + (need_rd1 ? 6'd1 : 6'd0);

    lq_req0  = (dec_i[0].valid && !dec_i[0].exc_valid && dec_i[0].is_load)  ? 4'd1 : 4'd0;
    lq_req01 = lq_req0 + ((dec_i[1].valid && !dec_i[1].exc_valid && dec_i[1].is_load) ? 4'd1 : 4'd0);
    sq_req0  = (dec_i[0].valid && !dec_i[0].exc_valid && dec_i[0].is_store) ? 4'd1 : 4'd0;
    sq_req01 = sq_req0 + ((dec_i[1].valid && !dec_i[1].exc_valid && dec_i[1].is_store) ? 4'd1 : 4'd0);

    br_ok0   = !dec_i[0].is_branch || chkpt_avail;
    // Allow at most 1 checkpoint allocation per cycle (if slot0 is branch, slot1 cannot also be branch)
    br_ok1   = !dec_i[1].is_branch || (!dec_i[0].is_branch && chkpt_avail);

    iq_ok0   = (!need_iq0_0 || iq0_ge1_i) &&
               (!need_iq1_0 || iq1_ge1_i) &&
               (!need_iqm_0 || iqm_ge1_i);

    iq_ok1   = (!need_iq0_1 || (need_iq0_0 ? iq0_ge2_i : iq0_ge1_i)) &&
               (!need_iq1_1 || (need_iq1_0 ? iq1_ge2_i : iq1_ge1_i)) &&
               (!need_iqm_1 || (need_iqm_0 ? iqm_ge2_i : iqm_ge1_i));

    can_disp0 = !stall_redirect && dec_i[0].valid &&
                (rob_free_cnt_i >= 6'd1) &&
                (fl_free_cnt >= fl_req0) &&
                iq_ok0 &&
                (lq_free_cnt_i >= lq_req0) &&
                (sq_free_cnt_i >= sq_req0) &&
                br_ok0;

    can_disp1 = can_disp0 && dec_i[1].valid &&
                !dec_i[0].is_serial && !dec_i[1].is_serial &&
                !dec_i[0].exc_valid && !dec_i[1].exc_valid &&
                (rob_free_cnt_i >= 6'd2) &&
                (fl_free_cnt >= fl_req01) &&
                iq_ok1 &&
                (lq_free_cnt_i >= lq_req01) &&
                (sq_free_cnt_i >= sq_req01) &&
                br_ok1;
  end

  assign disp_valid_o = {can_disp1, can_disp0};
  assign dec_ready_o  = {can_disp1, can_disp0};

  // Live ready helpers:
  // - busy_live_disp uses ONLY registered busy_q + FF-driven wkp_valid_i (severs CDB/MemBlock
  //   combinational path from Rename -> IQ enqueue; MemBlock pipelined mem_wkp_valid_q catches
  //   any load completing on the dispatch cycle 1 cycle later in IQ!)
  // - busy_live also folds cdb_wb_i strictly for sequential busy_q update.
  logic [CORE_PRF_ENTRIES-1:0] busy_live_disp;
  logic [CORE_PRF_ENTRIES-1:0] busy_live;
  always_comb begin
    busy_live_disp    = busy_q;
    busy_live_disp[0] = 1'b0;
    for (int c = 0; c < 3; c = c + 1) begin
      if (wkp_valid_i[c] && (wkp_pd_i[c] != {CORE_PRF_W{1'b0}})) begin
        busy_live_disp[wkp_pd_i[c]] = 1'b0;
      end
    end

    busy_live    = busy_live_disp;
    busy_live[0] = 1'b0;
    for (int c = 0; c < 3; c = c + 1) begin
      if (cdb_wb_i[c].valid && cdb_wb_i[c].rd_en && (cdb_wb_i[c].pd != {CORE_PRF_W{1'b0}})) begin
        busy_live[cdb_wb_i[c].pd] = 1'b0;
      end
    end
  end

  // Physical register assignments & intra-pair dependency bypass
  logic [CORE_PRF_W-1:0] pd0, pd1;
  logic [CORE_PRF_W-1:0] old_pd0, old_pd1;
  logic [CORE_PRF_W-1:0] ps1_0, ps2_0, ps1_1, ps2_1;
  logic                  rdy1_0, rdy2_0, rdy1_1, rdy2_1;
  logic [CORE_BR_MASK_W-1:0] base_br_mask;
  logic [CORE_BR_MASK_W-1:0] chkpt_oh;
  logic [CORE_BR_MASK_W-1:0] mask0, mask1;
  logic [5:0]                fl_idx0, fl_idx1;

  assign base_br_mask = (br_redir_i.valid && !br_redir_i.mispred) ?
                        (active_br_mask & ~br_redir_i.chkpt_mask) : active_br_mask;
  assign chkpt_oh     = (4'b0001 << free_chkpt_id);

  assign fl_idx0 = fl_head_q;
  assign fl_idx1 = need_rd0 ? (fl_head_q + 6'd1) : fl_head_q;

  always_comb begin
    pd0     = need_rd0 ? fl_ring_q[fl_idx0[4:0]] : {CORE_PRF_W{1'b0}};
    pd1     = need_rd1 ? fl_ring_q[fl_idx1[4:0]] : {CORE_PRF_W{1'b0}};

    old_pd0 = need_rd0 ? srat_q[dec_i[0].rd] : {CORE_PRF_W{1'b0}};
    ps1_0   = dec_i[0].rs1_en ? srat_q[dec_i[0].rs1] : {CORE_PRF_W{1'b0}};
    ps2_0   = dec_i[0].rs2_en ? srat_q[dec_i[0].rs2] : {CORE_PRF_W{1'b0}};
    rdy1_0  = !dec_i[0].rs1_en || !busy_live_disp[ps1_0];
    rdy2_0  = !dec_i[0].rs2_en || !busy_live_disp[ps2_0];

    // Intra-pair RAW & WAW forwarding for Slot 1
    if (can_disp0 && need_rd0 && dec_i[1].rs1_en && (dec_i[1].rs1 == dec_i[0].rd)) begin
      ps1_1  = pd0;
      rdy1_1 = 1'b0;
    end else begin
      ps1_1  = dec_i[1].rs1_en ? srat_q[dec_i[1].rs1] : {CORE_PRF_W{1'b0}};
      rdy1_1 = !dec_i[1].rs1_en || !busy_live_disp[ps1_1];
    end

    if (can_disp0 && need_rd0 && dec_i[1].rs2_en && (dec_i[1].rs2 == dec_i[0].rd)) begin
      ps2_1  = pd0;
      rdy2_1 = 1'b0;
    end else begin
      ps2_1  = dec_i[1].rs2_en ? srat_q[dec_i[1].rs2] : {CORE_PRF_W{1'b0}};
      rdy2_1 = !dec_i[1].rs2_en || !busy_live_disp[ps2_1];
    end

    if (can_disp0 && need_rd0 && need_rd1 && (dec_i[1].rd == dec_i[0].rd)) begin
      old_pd1 = pd0;
    end else begin
      old_pd1 = need_rd1 ? srat_q[dec_i[1].rd] : {CORE_PRF_W{1'b0}};
    end

    // Branch dependency masks: if Slot 0 allocates checkpoint, Slot 1 depends on it!
    mask0 = base_br_mask;
    mask1 = (can_disp0 && dec_i[0].is_branch) ? (base_br_mask | chkpt_oh) : base_br_mask;
  end

  // Pack outputs
  always_comb begin
    for (int k = 0; k < 2; k = k + 1) begin
      disp_uop_o[k]      = '0;
      mem_alloc_o[k]     = '0;
      disp_raw_inst_o[k] = dec_i[k].raw_inst;
      disp_exc_hi_o[k]   = dec_i[k].exc_hi_half;
    end

    // Slot 0
    disp_uop_o[0].valid       = can_disp0;
    disp_uop_o[0].iq_sel      = iq_sel_0;
    disp_uop_o[0].fu_cat      = dec_i[0].fu_cat;
    disp_uop_o[0].sub_op      = dec_i[0].sub_op;
    disp_uop_o[0].amo_op      = dec_i[0].amo_op;
    disp_uop_o[0].rs1_en      = dec_i[0].rs1_en;
    disp_uop_o[0].ps1         = ps1_0;
    disp_uop_o[0].rs1_rdy     = rdy1_0;
    disp_uop_o[0].rs2_en      = dec_i[0].rs2_en;
    disp_uop_o[0].ps2         = ps2_0;
    disp_uop_o[0].rs2_rdy     = rdy2_0;
    disp_uop_o[0].rd_en       = need_rd0;
    disp_uop_o[0].arch_rd     = dec_i[0].rd;
    disp_uop_o[0].pd          = pd0;
    disp_uop_o[0].old_pd      = old_pd0;
    disp_uop_o[0].use_imm     = dec_i[0].use_imm;
    disp_uop_o[0].imm         = dec_i[0].imm;
    disp_uop_o[0].rob_idx     = rob_tail_i;
    disp_uop_o[0].lq_idx      = alloc_lq_idx_i[0];
    disp_uop_o[0].sq_idx      = alloc_sq_idx_i[0];
    disp_uop_o[0].br_dep_mask = mask0;
    disp_uop_o[0].alloc_chkpt = can_disp0 && dec_i[0].is_branch;
    disp_uop_o[0].chkpt_id    = free_chkpt_id;
    disp_uop_o[0].is_store    = dec_i[0].is_store;
    disp_uop_o[0].is_load     = dec_i[0].is_load;
    disp_uop_o[0].is_branch   = dec_i[0].is_branch;
    disp_uop_o[0].is_rvc      = dec_i[0].is_rvc;
    disp_uop_o[0].is_serial   = dec_i[0].is_serial;
    disp_uop_o[0].pred_taken  = dec_i[0].pred_taken;
    disp_uop_o[0].ftq_idx     = dec_i[0].ftq_idx;
    disp_uop_o[0].ftq_offset  = dec_i[0].ftq_offset;
    disp_uop_o[0].is_ftq_end  = dec_i[0].is_ftq_end;
    disp_uop_o[0].exc_valid   = dec_i[0].exc_valid;
    disp_uop_o[0].exc_code    = dec_i[0].exc_code;

    mem_alloc_o[0].valid       = can_disp0 && !dec_i[0].exc_valid && (dec_i[0].is_load || dec_i[0].is_store);
    mem_alloc_o[0].is_load     = dec_i[0].is_load;
    mem_alloc_o[0].is_store    = dec_i[0].is_store;
    mem_alloc_o[0].rob_idx     = rob_tail_i;
    mem_alloc_o[0].br_dep_mask = mask0;

    // Slot 1
    disp_uop_o[1].valid       = can_disp1;
    disp_uop_o[1].iq_sel      = iq_sel_1;
    disp_uop_o[1].fu_cat      = dec_i[1].fu_cat;
    disp_uop_o[1].sub_op      = dec_i[1].sub_op;
    disp_uop_o[1].amo_op      = dec_i[1].amo_op;
    disp_uop_o[1].rs1_en      = dec_i[1].rs1_en;
    disp_uop_o[1].ps1         = ps1_1;
    disp_uop_o[1].rs1_rdy     = rdy1_1;
    disp_uop_o[1].rs2_en      = dec_i[1].rs2_en;
    disp_uop_o[1].ps2         = ps2_1;
    disp_uop_o[1].rs2_rdy     = rdy2_1;
    disp_uop_o[1].rd_en       = need_rd1;
    disp_uop_o[1].arch_rd     = dec_i[1].rd;
    disp_uop_o[1].pd          = pd1;
    disp_uop_o[1].old_pd      = old_pd1;
    disp_uop_o[1].use_imm     = dec_i[1].use_imm;
    disp_uop_o[1].imm         = dec_i[1].imm;
    disp_uop_o[1].rob_idx     = rob_tail_i + 5'd1;
    disp_uop_o[1].lq_idx      = (can_disp0 && dec_i[0].is_load)  ? alloc_lq_idx_i[1] : alloc_lq_idx_i[0];
    disp_uop_o[1].sq_idx      = (can_disp0 && dec_i[0].is_store) ? alloc_sq_idx_i[1] : alloc_sq_idx_i[0];
    disp_uop_o[1].br_dep_mask = mask1;
    disp_uop_o[1].alloc_chkpt = can_disp1 && dec_i[1].is_branch;
    disp_uop_o[1].chkpt_id    = free_chkpt_id;
    disp_uop_o[1].is_store    = dec_i[1].is_store;
    disp_uop_o[1].is_load     = dec_i[1].is_load;
    disp_uop_o[1].is_branch   = dec_i[1].is_branch;
    disp_uop_o[1].is_rvc      = dec_i[1].is_rvc;
    disp_uop_o[1].is_serial   = dec_i[1].is_serial;
    disp_uop_o[1].pred_taken  = dec_i[1].pred_taken;
    disp_uop_o[1].ftq_idx     = dec_i[1].ftq_idx;
    disp_uop_o[1].ftq_offset  = dec_i[1].ftq_offset;
    disp_uop_o[1].is_ftq_end  = dec_i[1].is_ftq_end;
    disp_uop_o[1].exc_valid   = dec_i[1].exc_valid;
    disp_uop_o[1].exc_code    = dec_i[1].exc_code;

    mem_alloc_o[1].valid       = can_disp1 && !dec_i[1].exc_valid && (dec_i[1].is_load || dec_i[1].is_store);
    mem_alloc_o[1].is_load     = dec_i[1].is_load;
    mem_alloc_o[1].is_store    = dec_i[1].is_store;
    mem_alloc_o[1].rob_idx     = rob_tail_i + 5'd1;
    mem_alloc_o[1].br_dep_mask = mask1;
  end

  // Combinational next-state computation for freelist & busy_table (eliminates BLKSEQ)
  logic                        c0_alloc, c1_alloc;
  logic [5:0]                  next_fl_tail, next_fl_comm_head, next_fl_head_norm;
  logic [5:0]                  fl_head_post0;
  logic [CORE_PRF_ENTRIES-1:0] next_busy_norm;

  always_comb begin
    c0_alloc = comm_valid_i[0] && comm_rd_en_i[0] && (comm_arch_rd_i[0] != 5'd0);
    c1_alloc = comm_valid_i[1] && comm_rd_en_i[1] && (comm_arch_rd_i[1] != 5'd0);

    next_fl_tail      = fl_tail_q + (c0_alloc ? 6'd1 : 6'd0) + (c1_alloc ? 6'd1 : 6'd0);
    next_fl_comm_head = fl_comm_head_q + (c0_alloc ? 6'd1 : 6'd0) + (c1_alloc ? 6'd1 : 6'd0);

    fl_head_post0     = fl_head_q + ((can_disp0 && need_rd0) ? 6'd1 : 6'd0);
    next_fl_head_norm = fl_head_post0 + ((can_disp1 && need_rd1) ? 6'd1 : 6'd0);

    next_busy_norm = busy_live;
    if (can_disp0 && need_rd0) next_busy_norm[pd0] = 1'b1;
    if (can_disp1 && need_rd1) next_busy_norm[pd1] = 1'b1;
    next_busy_norm[0] = 1'b0;
  end

  // Sequential Update: aRAT, sRAT, 3-Pointer Freelist, Busy Table, Checkpoint Valid & ALU RR
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int i = 0; i < 32; i = i + 1) begin
        srat_q[i]    <= i[CORE_PRF_W-1:0];
        arat_q[i]    <= i[CORE_PRF_W-1:0];
        fl_ring_q[i] <= 6'd32 + i[CORE_PRF_W-1:0];
      end
      fl_head_q      <= 6'd0;
      fl_comm_head_q <= 6'd0;
      fl_tail_q      <= 6'd32;
      busy_q         <= {CORE_PRF_ENTRIES{1'b0}};
      chkpt_valid_q  <= 4'b0000;
      alu_rr_q       <= 1'b0;
    end else begin
      // 1. Architectural commit updates (always applied, even on trap_flush!)
      if (c0_alloc) begin
        arat_q[comm_arch_rd_i[0]]    <= comm_pd_i[0];
        fl_ring_q[fl_tail_q[4:0]]    <= comm_old_pd_i[0];
      end
      if (c1_alloc) begin
        arat_q[comm_arch_rd_i[1]]    <= comm_pd_i[1];
        fl_ring_q[c0_alloc ? (fl_tail_q[4:0] + 5'd1) : fl_tail_q[4:0]] <= comm_old_pd_i[1];
      end
      fl_tail_q      <= next_fl_tail;
      fl_comm_head_q <= next_fl_comm_head;

      // 2. Speculative state: Global Trap Flush vs Branch Mispredict vs Normal Rename
      if (trap_flush_i.flush_valid) begin
        // 1-cycle complete recovery from updated aRAT & architectural freelist head!
        for (int i = 0; i < 32; i = i + 1) begin
          if (c1_alloc && (comm_arch_rd_i[1] == i[4:0])) begin
            srat_q[i] <= comm_pd_i[1];
          end else if (c0_alloc && (comm_arch_rd_i[0] == i[4:0])) begin
            srat_q[i] <= comm_pd_i[0];
          end else begin
            srat_q[i] <= arat_q[i];
          end
        end
        fl_head_q     <= next_fl_comm_head;
        busy_q        <= {CORE_PRF_ENTRIES{1'b0}};
        chkpt_valid_q <= 4'b0000;
      end else if (br_redir_i.valid && br_redir_i.mispred) begin
        // 1-cycle recovery from branch checkpoint[cid]
        for (int i = 0; i < 32; i = i + 1) begin
          srat_q[i] <= chkpt_srat_q[br_redir_i.chkpt_id][i];
        end
        fl_head_q <= chkpt_fl_head_q[br_redir_i.chkpt_id];
        busy_q    <= busy_live;

        // Free this checkpoint AND kill all younger nested checkpoints depending on it
        // (gated with chkpt_valid_q[c] for VCS 4-state X-clean unreset chkpt_dep_mask_q!)
        for (int c = 0; c < CORE_BR_CHKPT_NUM; c = c + 1) begin
          if ((c[CORE_BR_ID_W-1:0] == br_redir_i.chkpt_id) ||
              (chkpt_valid_q[c] && ((chkpt_dep_mask_q[c] & br_redir_i.chkpt_mask) != 4'b0000))) begin
            chkpt_valid_q[c] <= 1'b0;
          end
        end
      end else begin
        // Normal cycle: clear resolved branch bit if any, then apply 2-wide rename
        if (br_redir_i.valid && !br_redir_i.mispred) begin
          chkpt_valid_q[br_redir_i.chkpt_id] <= 1'b0;
        end

        if (can_disp0 && need_rd0) srat_q[dec_i[0].rd] <= pd0;
        if (can_disp1 && need_rd1) srat_q[dec_i[1].rd] <= pd1;

        if ((can_disp0 && dec_i[0].is_branch) || (can_disp1 && dec_i[1].is_branch)) begin
          chkpt_valid_q[free_chkpt_id] <= 1'b1;
        end

        if ((can_disp0 && dec_i[0].any_alu) ^ (can_disp1 && dec_i[1].any_alu)) begin
          alu_rr_q <= !alu_rr_q;
        end

        busy_q    <= next_busy_norm;
        fl_head_q <= next_fl_head_norm;
      end
    end
  end

  // T1-13: Unreset checkpoint payloads (dfxtp; strictly gated by chkpt_valid_q for VCS X-clean!)
  always_ff @(posedge clk_i) begin
    if (!trap_flush_i.flush_valid && !(br_redir_i.valid && br_redir_i.mispred)) begin
      if (br_redir_i.valid && !br_redir_i.mispred) begin
        for (int c = 0; c < CORE_BR_CHKPT_NUM; c = c + 1) begin
          if (chkpt_valid_q[c]) begin
            chkpt_dep_mask_q[c] <= chkpt_dep_mask_q[c] & ~br_redir_i.chkpt_mask;
          end
        end
      end

      if (can_disp0 && dec_i[0].is_branch) begin
        chkpt_dep_mask_q[free_chkpt_id] <= base_br_mask;
        chkpt_fl_head_q[free_chkpt_id]  <= fl_head_post0;
        for (int i = 0; i < 32; i = i + 1) begin
          if (need_rd0 && (dec_i[0].rd == i[4:0])) begin
            chkpt_srat_q[free_chkpt_id][i] <= pd0;
          end else begin
            chkpt_srat_q[free_chkpt_id][i] <= srat_q[i];
          end
        end
      end

      if (can_disp1 && dec_i[1].is_branch) begin
        chkpt_dep_mask_q[free_chkpt_id] <= base_br_mask;
        chkpt_fl_head_q[free_chkpt_id]  <= next_fl_head_norm;
        for (int i = 0; i < 32; i = i + 1) begin
          if (need_rd1 && (dec_i[1].rd == i[4:0])) begin
            chkpt_srat_q[free_chkpt_id][i] <= pd1;
          end else if (can_disp0 && need_rd0 && (dec_i[0].rd == i[4:0])) begin
            chkpt_srat_q[free_chkpt_id][i] <= pd0;
          end else begin
            chkpt_srat_q[free_chkpt_id][i] <= srat_q[i];
          end
        end
      end
    end
  end

endmodule
