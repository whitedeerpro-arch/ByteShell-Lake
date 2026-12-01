// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: 16-Entry Circular Fetch Target Queue (FTQ)
//
// Features:
//   - XiangShan-style multi-pointer ring: bpu_ptr, ifu_ptr, dec_ptr, comm_ptr, train_ptr
//   - Orthogonal split metadata arrays (s1 hist / s2 TAGE+Loop / s3 SC+ITTAGE -> 1W each!)
//   - Handles s1 enqueue, s2/s3 in-place metadata writeback & override rollback
//   - Handles IFU F2 predecode redirect, EX0 br_redir rollback + BPU recovery, trap_flush reset
//   - 4 combinational PC-offload read ports (pc_rd_idx_i -> pc_rd_start_o)
//   - Dedicated combinational EX0 predicted target port (ex0_pred_tgt_o indexed by pc_rd_idx_i[0])
//   - Zero-lag steady-state commit-time training (train_o) with lossless 2-wide ftq_end drain
//   - Payload arrays omit async reset (compact SKY130 dfxtp_2)
//
// Synthesis compatibility: Verilator 4.028 (-Wall), Yosys 0.38 / sv2v, VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_ftq #(
  parameter int BPU_PROFILE = 1
) (
  input  logic                                clk_i,
  input  logic                                rst_ni,

  // BPU <-> FTQ channel
  output logic                                ftq_ready_o,
  input  bpu_pred_t                           s1_pred_i,
  input  logic                                s2_override_i,
  input  bpu_pred_t                           s2_pred_i,
  input  logic                                s3_override_i,
  input  bpu_pred_t                           s3_pred_i,

  // IFU fetch issue channel
  output logic                                ifu_req_valid_o,
  input  logic                                ifu_req_ready_i,
  output logic [CORE_FTQ_W-1:0]               ifu_req_ftq_idx_o,
  output bpu_pred_t                           ifu_req_pred_o,

  // IFU F2 predecode redirect
  input  logic                                ifu_redir_valid_i,
  input  logic [CORE_FTQ_W-1:0]               ifu_redir_ftq_idx_i,
  input  logic [1:0]                          ifu_redir_cfi_off_i,
  input  logic                                ifu_redir_is_rvc_i,
  input  logic [2:0]                          ifu_redir_cfi_type_i,
  input  logic [30:0]                         ifu_redir_target_i,

  // Backend EX0 branch resolution / mispredict redirect
  input  br_redir_t                           br_redir_i,
  output logic [CORE_RAS_W-1:0]               br_recover_ras_tos_o,
  output logic [30:0]                         br_recover_ras_top_o,
  output logic [CORE_BPU_META_W-1:0]          br_recover_meta_o,

  // Global ROB-head commit flush
  input  trap_flush_t                         trap_flush_i,

  // 4 combinational PC-offload read ports + EX0 predicted target read port (indexed by port 0)
  input  logic [3:0][CORE_FTQ_W-1:0]          pc_rd_idx_i,
  output logic [3:0][30:0]                    pc_rd_start_o,
  output logic [30:0]                         ex0_pred_tgt_o,

  // 2-wide ROB commit interface -> drives commit-time BPU training
  input  logic [1:0]                          comm_valid_i,
  input  logic [1:0]                          comm_ftq_end_i,
  input  logic [1:0][CORE_FTQ_W-1:0]          comm_ftq_idx_i,
  input  logic [1:0]                          comm_br_taken_i,
  input  logic [1:0]                          comm_br_mispred_i,
  input  logic [1:0][30:0]                    comm_target_pc_i,

  // Commit-time training output to BPU
  output bpu_train_t                          train_o
);

  localparam int N     = CORE_FTQ_ENTRIES; // 16
  localparam int PTR_W = CORE_FTQ_W + 1;   // 5 (MSB = wrap bit)

  // ==========================================================================
  // 1. FTQ Ring Pointers & s2/s3 In-Flight Entry Trackers
  // ==========================================================================
  logic [PTR_W-1:0] bpu_ptr_q;
  logic [PTR_W-1:0] ifu_ptr_q;
  logic [PTR_W-1:0] dec_ptr_q;
  logic [PTR_W-1:0] comm_ptr_q;
  logic [PTR_W-1:0] train_ptr_q;

  logic             s2_ftq_valid_q;
  logic [PTR_W-1:0] s2_ftq_ptr_q;
  logic             s3_ftq_valid_q;
  logic [PTR_W-1:0] s3_ftq_ptr_q;

  // ==========================================================================
  // 2. FTQ Storage Arrays (unpacked, no async reset -> compact dfxtp_2)
  //    Orthogonal split metadata arrays give each stage its own single write port!
  // ==========================================================================
  logic [N-1:0]          ftq_cfi_valid_q;
  logic [30:0]           ftq_start_pc_q    [0:N-1];
  logic [1:0]            ftq_cfi_offset_q  [0:N-1];
  logic [N-1:0]          ftq_cfi_is_rvc_q;
  logic [2:0]            ftq_cfi_type_q    [0:N-1];
  logic [N-1:0]          ftq_pred_taken_q;
  logic [30:0]           ftq_pred_target_q [0:N-1];
  logic [CORE_RAS_W-1:0] ftq_ras_tos_q     [0:N-1];
  logic [30:0]           ftq_ras_top_q     [0:N-1];

  // Orthogonal split metadata:
  //   hist_meta [34:0] = meta[58:24]                 (1W: s1 only!)
  //   s2_meta   [15:0] = {meta[60], meta[59], [13:0]}(1W: s2/s1-clear!)
  //   s3_meta   [10:0] = {meta[61], meta[23:14]}     (1W: s3/s1-clear!)
  logic [34:0]           ftq_hist_meta_q   [0:N-1];
  logic [15:0]           ftq_s2_meta_q     [0:N-1];
  logic [10:0]           ftq_s3_meta_q     [0:N-1];

  // Saved commit outcomes for queued train_ptr drain on double ftq_end commits
  logic [N-1:0]          ftq_act_taken_q;
  logic [N-1:0]          ftq_act_mispred_q;
  logic [30:0]           ftq_act_target_q  [0:N-1];

  function automatic logic [CORE_BPU_META_W-1:0] pack_meta(
    input logic [34:0] hist_m,
    input logic [15:0] s2_m,
    input logic [10:0] s3_m
  );
    pack_meta = {2'b00, s3_m[10], s2_m[15], s2_m[14], hist_m, s3_m[9:0], s2_m[13:0]};
  endfunction

  function automatic logic [PTR_W-1:0] wrap_idx(
    input logic [CORE_FTQ_W-1:0] idx,
    input logic [PTR_W-1:0]      base_ptr
  );
    logic wrap_bit;
    wrap_bit = (idx < base_ptr[CORE_FTQ_W-1:0]) ? ~base_ptr[PTR_W-1] : base_ptr[PTR_W-1];
    wrap_idx = {wrap_bit, idx};
  endfunction

  function automatic logic ptr_gt(
    input logic [PTR_W-1:0] a,
    input logic [PTR_W-1:0] b,
    input logic [PTR_W-1:0] base_ptr
  );
    logic [PTR_W-1:0] da;
    logic [PTR_W-1:0] db;
    da     = a - base_ptr;
    db     = b - base_ptr;
    ptr_gt = (da > db);
  endfunction

  function automatic logic ptr_in_range(
    input logic [PTR_W-1:0] p,
    input logic [PTR_W-1:0] lo,
    input logic [PTR_W-1:0] hi
  );
    logic [PTR_W-1:0] dp;
    logic [PTR_W-1:0] span;
    dp           = p - lo;
    span         = hi - lo;
    ptr_in_range = (dp < span);
  endfunction

  // ==========================================================================
  // 3. Combinational Read Ports (4 PC-Offload + EX0 Pred Target + BR Recovery)
  // ==========================================================================
  assign pc_rd_start_o[0] = ftq_start_pc_q[pc_rd_idx_i[0]];
  assign pc_rd_start_o[1] = ftq_start_pc_q[pc_rd_idx_i[1]];
  assign pc_rd_start_o[2] = ftq_start_pc_q[pc_rd_idx_i[2]];
  assign pc_rd_start_o[3] = ftq_start_pc_q[pc_rd_idx_i[3]];

  assign ex0_pred_tgt_o = ftq_pred_target_q[pc_rd_idx_i[0]];

  // EX0 branch recovery outputs to BPU
  logic [CORE_FTQ_W-1:0] br_idx;
  logic [30:0]           br_call_ret_pc;

  assign br_idx               = br_redir_i.ftq_idx;
  assign br_call_ret_pc       = ftq_start_pc_q[br_idx] + {29'd0, br_redir_i.ftq_offset} +
                                (br_redir_i.is_rvc ? 31'd1 : 31'd2);
  assign br_recover_meta_o    = pack_meta(ftq_hist_meta_q[br_idx], ftq_s2_meta_q[br_idx],
                                          ftq_s3_meta_q[br_idx]);
  assign br_recover_ras_tos_o = ftq_ras_tos_q[br_idx];
  assign br_recover_ras_top_o = ((br_redir_i.cfi_type == CFI_CALL) && br_redir_i.actual_taken) ?
                                br_call_ret_pc : ftq_ras_top_q[br_idx];

  // ==========================================================================
  // 4. Redirect & Handshake Control Logic
  // ==========================================================================
  logic             comm_end0;
  logic             comm_end1;
  logic [PTR_W-1:0] comm_ptr_next;

  assign comm_end0     = comm_valid_i[0] && comm_ftq_end_i[0];
  assign comm_end1     = comm_valid_i[1] && comm_ftq_end_i[1];
  assign comm_ptr_next = comm_ptr_q + {4'd0, comm_end0} + {4'd0, comm_end1};

  logic do_trap_flush;
  logic do_br_redir;
  logic do_ifu_redir;
  logic ext_redir;

  assign do_trap_flush = trap_flush_i.flush_valid;
  assign do_br_redir   = !do_trap_flush && br_redir_i.valid && br_redir_i.mispred;
  assign do_ifu_redir  = !do_trap_flush && !do_br_redir && ifu_redir_valid_i;
  assign ext_redir     = do_trap_flush || do_br_redir || do_ifu_redir;

  // Guard s2/s3 in-place updates so they only touch live entries in [comm_ptr_next, bpu_ptr_q)
  logic s3_live;
  logic s2_live;
  logic do_s3_upd;
  logic do_s3_ovr;
  logic do_s2_upd;
  logic do_s2_ovr;

  assign s3_live   = s3_ftq_valid_q && ptr_in_range(s3_ftq_ptr_q, comm_ptr_next, bpu_ptr_q);
  assign s2_live   = s2_ftq_valid_q && ptr_in_range(s2_ftq_ptr_q, comm_ptr_next, bpu_ptr_q);
  assign do_s3_upd = !ext_redir && s3_pred_i.valid && s3_live;
  assign do_s3_ovr = do_s3_upd && s3_override_i;
  assign do_s2_upd = !ext_redir && !do_s3_ovr && s2_pred_i.valid && s2_live;
  assign do_s2_ovr = do_s2_upd && s2_override_i;

  // Occupancy uses train_ptr_q so an uncommitted or pending-train slot is never overwritten
  logic [PTR_W-1:0] used_count;
  logic             s1_enq;

  assign used_count  = bpu_ptr_q - train_ptr_q;
  assign ftq_ready_o = (used_count < 5'd16);
  assign s1_enq      = s1_pred_i.valid && ftq_ready_o &&
                       !ext_redir && !do_s3_ovr && !do_s2_ovr;

  // IFU fetch issue channel: only release settled FTQ entries (strictly older than in-flight
  // BPU s2/s3 override stages) so speculative wrong-path blocks before s2/s3 override NEVER leak
  // into IFU/ICache/IBuffer! Steady-state throughput remains 1.0 fetch-block/cycle.
  logic                  ifu_has_entry;
  logic                  ifu_ovr_hazard;
  logic                  ifu_fire;
  logic [CORE_FTQ_W-1:0] ifu_idx;

  assign ifu_idx           = ifu_ptr_q[CORE_FTQ_W-1:0];
  assign ifu_has_entry     = (ifu_ptr_q != bpu_ptr_q);
  assign ifu_ovr_hazard    = (BPU_PROFILE != 0) &&
                             ((s3_live && !ptr_gt(s3_ftq_ptr_q, ifu_ptr_q, train_ptr_q)) ||
                              (s2_live && !ptr_gt(s2_ftq_ptr_q, ifu_ptr_q, train_ptr_q)));
  assign ifu_req_valid_o   = ifu_has_entry && !ext_redir && !ifu_ovr_hazard;
  assign ifu_req_ftq_idx_o = ifu_idx;
  assign ifu_fire          = ifu_req_valid_o && ifu_req_ready_i;

  always_comb begin
    ifu_req_pred_o             = '0;
    ifu_req_pred_o.valid       = ifu_req_valid_o;
    ifu_req_pred_o.start_pc    = ftq_start_pc_q[ifu_idx];
    ifu_req_pred_o.cfi_valid   = ftq_cfi_valid_q[ifu_idx];
    ifu_req_pred_o.cfi_offset  = ftq_cfi_offset_q[ifu_idx];
    ifu_req_pred_o.cfi_is_rvc  = ftq_cfi_is_rvc_q[ifu_idx];
    ifu_req_pred_o.cfi_type    = ftq_cfi_type_q[ifu_idx];
    ifu_req_pred_o.pred_taken  = ftq_pred_taken_q[ifu_idx];
    ifu_req_pred_o.pred_target = ftq_pred_target_q[ifu_idx];
    ifu_req_pred_o.ras_tos     = ftq_ras_tos_q[ifu_idx];
    ifu_req_pred_o.ras_top_val = ftq_ras_top_q[ifu_idx];
    ifu_req_pred_o.meta        = pack_meta(ftq_hist_meta_q[ifu_idx], ftq_s2_meta_q[ifu_idx],
                                           ftq_s3_meta_q[ifu_idx]);
  end

  // ==========================================================================
  // 5. 2-Wide ROB Commit & Zero-Lag Lossless train_o Generation
  // ==========================================================================
  logic                  train_backlog;
  logic [PTR_W-1:0]      train_ptr_next;
  logic                  save_comm0;
  logic                  save_comm1;
  logic [CORE_FTQ_W-1:0] train_rd_idx;

  assign train_backlog = (train_ptr_q != comm_ptr_q);

  always_comb begin
    train_ptr_next = train_ptr_q;
    save_comm0     = 1'b0;
    save_comm1     = 1'b0;
    train_rd_idx   = train_ptr_q[CORE_FTQ_W-1:0];

    train_o = '0;

    if (train_backlog) begin
      train_rd_idx          = train_ptr_q[CORE_FTQ_W-1:0];
      train_o.valid         = 1'b1;
      train_o.start_pc      = ftq_start_pc_q[train_rd_idx];
      train_o.cfi_valid     = ftq_cfi_valid_q[train_rd_idx];
      train_o.cfi_offset    = ftq_cfi_offset_q[train_rd_idx];
      train_o.cfi_is_rvc    = ftq_cfi_is_rvc_q[train_rd_idx];
      train_o.cfi_type      = ftq_cfi_type_q[train_rd_idx];
      train_o.actual_taken  = ftq_act_taken_q[train_rd_idx];
      train_o.mispredicted  = ftq_act_mispred_q[train_rd_idx];
      train_o.actual_target = ftq_act_target_q[train_rd_idx];
      train_o.meta          = pack_meta(ftq_hist_meta_q[train_rd_idx], ftq_s2_meta_q[train_rd_idx],
                                        ftq_s3_meta_q[train_rd_idx]);
      train_ptr_next        = train_ptr_q + 5'd1;
      save_comm0            = comm_end0;
      save_comm1            = comm_end1;
    end else if (comm_end0) begin
      train_rd_idx          = comm_ftq_idx_i[0];
      train_o.valid         = 1'b1;
      train_o.start_pc      = ftq_start_pc_q[train_rd_idx];
      train_o.cfi_valid     = ftq_cfi_valid_q[train_rd_idx];
      train_o.cfi_offset    = ftq_cfi_offset_q[train_rd_idx];
      train_o.cfi_is_rvc    = ftq_cfi_is_rvc_q[train_rd_idx];
      train_o.cfi_type      = ftq_cfi_type_q[train_rd_idx];
      train_o.actual_taken  = comm_br_taken_i[0];
      train_o.mispredicted  = comm_br_mispred_i[0];
      train_o.actual_target = comm_target_pc_i[0];
      train_o.meta          = pack_meta(ftq_hist_meta_q[train_rd_idx], ftq_s2_meta_q[train_rd_idx],
                                        ftq_s3_meta_q[train_rd_idx]);
      train_ptr_next        = train_ptr_q + 5'd1;
      save_comm1            = comm_end1;
    end else if (comm_end1) begin
      train_rd_idx          = comm_ftq_idx_i[1];
      train_o.valid         = 1'b1;
      train_o.start_pc      = ftq_start_pc_q[train_rd_idx];
      train_o.cfi_valid     = ftq_cfi_valid_q[train_rd_idx];
      train_o.cfi_offset    = ftq_cfi_offset_q[train_rd_idx];
      train_o.cfi_is_rvc    = ftq_cfi_is_rvc_q[train_rd_idx];
      train_o.cfi_type      = ftq_cfi_type_q[train_rd_idx];
      train_o.actual_taken  = comm_br_taken_i[1];
      train_o.mispredicted  = comm_br_mispred_i[1];
      train_o.actual_target = comm_target_pc_i[1];
      train_o.meta          = pack_meta(ftq_hist_meta_q[train_rd_idx], ftq_s2_meta_q[train_rd_idx],
                                        ftq_s3_meta_q[train_rd_idx]);
      train_ptr_next        = train_ptr_q + 5'd1;
    end
  end

  // ==========================================================================
  // 6. Sequential Ring Pointer & Entry Updates
  // ==========================================================================
  logic [PTR_W-1:0]      br_entry_ptr;
  logic [PTR_W-1:0]      ifu_r_entry_ptr;
  logic [CORE_FTQ_W-1:0] bpu_idx;
  logic [CORE_FTQ_W-1:0] s2_idx;
  logic [CORE_FTQ_W-1:0] s3_idx;

  assign br_entry_ptr    = wrap_idx(br_redir_i.ftq_idx, train_ptr_q);
  assign ifu_r_entry_ptr = wrap_idx(ifu_redir_ftq_idx_i, train_ptr_q);
  assign bpu_idx         = bpu_ptr_q[CORE_FTQ_W-1:0];
  assign s2_idx          = s2_ftq_ptr_q[CORE_FTQ_W-1:0];
  assign s3_idx          = s3_ftq_ptr_q[CORE_FTQ_W-1:0];

  // Unified primary write port for mutually-exclusive pred_target writers (cuts mux area!)
  logic                  tgt_wr_en;
  logic [CORE_FTQ_W-1:0] tgt_wr_idx;
  logic [30:0]           tgt_wr_val;
  logic                  s2_nonovr_tgt_we;

  assign s2_nonovr_tgt_we = do_s2_upd && !do_s2_ovr && s2_pred_i.cfi_valid;

  always_comb begin
    tgt_wr_en  = 1'b0;
    tgt_wr_idx = bpu_idx;
    tgt_wr_val = s1_pred_i.pred_target;
    if (do_ifu_redir) begin
      tgt_wr_en  = 1'b1;
      tgt_wr_idx = ifu_redir_ftq_idx_i;
      tgt_wr_val = ifu_redir_target_i;
    end else if (do_s3_ovr) begin
      tgt_wr_en  = 1'b1;
      tgt_wr_idx = s3_idx;
      tgt_wr_val = s3_pred_i.pred_target;
    end else if (do_s2_ovr) begin
      tgt_wr_en  = 1'b1;
      tgt_wr_idx = s2_idx;
      tgt_wr_val = s2_pred_i.pred_target;
    end else if (s1_enq) begin
      tgt_wr_en  = 1'b1;
      tgt_wr_idx = bpu_idx;
      tgt_wr_val = s1_pred_i.pred_target;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bpu_ptr_q       <= '0;
      ifu_ptr_q       <= '0;
      dec_ptr_q       <= '0;
      comm_ptr_q      <= '0;
      train_ptr_q     <= '0;
      s2_ftq_valid_q  <= 1'b0;
      s2_ftq_ptr_q    <= '0;
      s3_ftq_valid_q  <= 1'b0;
      s3_ftq_ptr_q    <= '0;
      ftq_cfi_valid_q <= '0;
    end else begin
      comm_ptr_q  <= comm_ptr_next;
      train_ptr_q <= train_ptr_next;

      if (br_redir_i.valid) begin
        ftq_cfi_valid_q[br_idx] <= (br_redir_i.cfi_type != CFI_NONE);
      end

      if (do_trap_flush) begin
        bpu_ptr_q      <= comm_ptr_next;
        ifu_ptr_q      <= comm_ptr_next;
        dec_ptr_q      <= comm_ptr_next;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_br_redir) begin
        bpu_ptr_q      <= br_entry_ptr + 5'd1;
        ifu_ptr_q      <= br_entry_ptr + 5'd1;
        dec_ptr_q      <= br_entry_ptr + 5'd1;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_ifu_redir) begin
        ftq_cfi_valid_q[ifu_redir_ftq_idx_i] <= (ifu_redir_cfi_type_i != CFI_NONE);
        bpu_ptr_q      <= ifu_r_entry_ptr + 5'd1;
        ifu_ptr_q      <= ifu_r_entry_ptr + 5'd1;
        dec_ptr_q      <= ifu_r_entry_ptr + 5'd1;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_s3_ovr) begin
        bpu_ptr_q <= s3_ftq_ptr_q + 5'd1;
        if (ptr_gt(ifu_ptr_q, s3_ftq_ptr_q, train_ptr_q)) begin
          ifu_ptr_q <= s3_ftq_ptr_q;
          dec_ptr_q <= s3_ftq_ptr_q;
        end else if (ifu_fire) begin
          ifu_ptr_q <= ifu_ptr_q + 5'd1;
          dec_ptr_q <= ifu_ptr_q + 5'd1;
        end
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_s2_ovr) begin
        ftq_cfi_valid_q[s2_idx] <= s2_pred_i.cfi_valid;
        bpu_ptr_q <= s2_ftq_ptr_q + 5'd1;
        if (ptr_gt(ifu_ptr_q, s2_ftq_ptr_q, train_ptr_q)) begin
          ifu_ptr_q <= s2_ftq_ptr_q;
          dec_ptr_q <= s2_ftq_ptr_q;
        end else if (ifu_fire) begin
          ifu_ptr_q <= ifu_ptr_q + 5'd1;
          dec_ptr_q <= ifu_ptr_q + 5'd1;
        end
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= s2_live;
        s3_ftq_ptr_q   <= s2_ftq_ptr_q;
      end else begin
        if (do_s2_upd && s2_pred_i.cfi_valid) begin
          ftq_cfi_valid_q[s2_idx] <= 1'b1;
        end
        if (s1_enq) begin
          ftq_cfi_valid_q[bpu_idx] <= s1_pred_i.cfi_valid;
          bpu_ptr_q                <= bpu_ptr_q + 5'd1;
          s2_ftq_valid_q           <= 1'b1;
          s2_ftq_ptr_q             <= bpu_ptr_q;
        end else begin
          s2_ftq_valid_q           <= 1'b0;
        end
        s3_ftq_valid_q <= s2_live;
        s3_ftq_ptr_q   <= s2_ftq_ptr_q;
        if (ifu_fire) begin
          ifu_ptr_q <= ifu_ptr_q + 5'd1;
          dec_ptr_q <= ifu_ptr_q + 5'd1;
        end
      end
    end
  end

  // Payload array updates (NO async reset -> compact dfxtp_2!)
  always_ff @(posedge clk_i) begin
    // Single-write-port s1 arrays
    if (s1_enq) begin
      ftq_start_pc_q[bpu_idx]  <= s1_pred_i.start_pc;
      ftq_ras_tos_q[bpu_idx]   <= s1_pred_i.ras_tos;
      ftq_ras_top_q[bpu_idx]   <= s1_pred_i.ras_top_val;
      ftq_hist_meta_q[bpu_idx] <= s1_pred_i.meta[58:24];
      ftq_s2_meta_q[bpu_idx]   <= {s1_pred_i.meta[60], s1_pred_i.meta[59], s1_pred_i.meta[13:0]};
      ftq_s3_meta_q[bpu_idx]   <= {s1_pred_i.meta[61], s1_pred_i.meta[23:14]};
      ftq_cfi_offset_q[bpu_idx] <= s1_pred_i.cfi_offset;
      ftq_cfi_is_rvc_q[bpu_idx] <= s1_pred_i.cfi_is_rvc;
      ftq_cfi_type_q[bpu_idx]   <= s1_pred_i.cfi_type;
      ftq_pred_taken_q[bpu_idx] <= s1_pred_i.pred_taken;
    end

    // Unified primary pred_target write + non-override s2 FTB-hit target write
    if (tgt_wr_en) begin
      ftq_pred_target_q[tgt_wr_idx] <= tgt_wr_val;
    end
    if (s2_nonovr_tgt_we) begin
      ftq_pred_target_q[s2_idx] <= s2_pred_i.pred_target;
    end

    // Orthogonal s2 metadata writeback (16 bits only!)
    if (do_s2_upd) begin
      ftq_s2_meta_q[s2_idx] <= {s2_pred_i.meta[60], s2_pred_i.meta[59], s2_pred_i.meta[13:0]};
      if (do_s2_ovr || s2_pred_i.cfi_valid) begin
        ftq_cfi_offset_q[s2_idx] <= s2_pred_i.cfi_offset;
        ftq_cfi_is_rvc_q[s2_idx] <= s2_pred_i.cfi_is_rvc;
        ftq_cfi_type_q[s2_idx]   <= s2_pred_i.cfi_type;
      end
      if (do_s2_ovr) begin
        ftq_pred_taken_q[s2_idx] <= s2_pred_i.pred_taken;
      end
    end

    // Orthogonal s3 metadata writeback (11 bits only!)
    if (do_s3_upd) begin
      ftq_s3_meta_q[s3_idx] <= {s3_pred_i.meta[61], s3_pred_i.meta[23:14]};
      if (do_s3_ovr) begin
        ftq_pred_taken_q[s3_idx] <= s3_pred_i.pred_taken;
      end
    end

    if (do_ifu_redir) begin
      ftq_cfi_offset_q[ifu_redir_ftq_idx_i] <= ifu_redir_cfi_off_i;
      ftq_cfi_is_rvc_q[ifu_redir_ftq_idx_i] <= ifu_redir_is_rvc_i;
      ftq_cfi_type_q[ifu_redir_ftq_idx_i]   <= ifu_redir_cfi_type_i;
      ftq_pred_taken_q[ifu_redir_ftq_idx_i] <= (ifu_redir_cfi_type_i != CFI_NONE);
    end

    if (br_redir_i.valid) begin
      ftq_cfi_offset_q[br_idx] <= br_redir_i.ftq_offset;
      ftq_cfi_is_rvc_q[br_idx] <= br_redir_i.is_rvc;
      ftq_cfi_type_q[br_idx]   <= br_redir_i.cfi_type;
    end

    if (save_comm0) begin
      ftq_act_taken_q[comm_ftq_idx_i[0]]   <= comm_br_taken_i[0];
      ftq_act_mispred_q[comm_ftq_idx_i[0]] <= comm_br_mispred_i[0];
      ftq_act_target_q[comm_ftq_idx_i[0]]  <= comm_target_pc_i[0];
    end
    if (save_comm1) begin
      ftq_act_taken_q[comm_ftq_idx_i[1]]   <= comm_br_taken_i[1];
      ftq_act_mispred_q[comm_ftq_idx_i[1]] <= comm_br_mispred_i[1];
      ftq_act_target_q[comm_ftq_idx_i[1]]  <= comm_target_pc_i[1];
    end
  end

  // ==========================================================================
  // 7. Simulation-Only FTQ Ring Pointer Invariant Assertions
  // ==========================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No checks during reset
    end else begin
      logic [PTR_W-1:0] d_comm;
      logic [PTR_W-1:0] d_ifu;
      logic [PTR_W-1:0] d_bpu;
      d_comm = comm_ptr_q - train_ptr_q;
      d_ifu  = ifu_ptr_q  - train_ptr_q;
      d_bpu  = bpu_ptr_q  - train_ptr_q;
      if (d_bpu > 5'd16) begin
        $error("[core_ftq] FATAL: occupancy overflow d_bpu=%0d!", d_bpu);
        $fatal(1);
      end
      if (d_comm > d_bpu) begin
        $error("[core_ftq] FATAL: comm_ptr passed bpu_ptr! d_comm=%0d d_bpu=%0d", d_comm, d_bpu);
        $fatal(1);
      end
      if (d_ifu > d_bpu) begin
        $error("[core_ftq] FATAL: ifu_ptr passed bpu_ptr! d_ifu=%0d d_bpu=%0d", d_ifu, d_bpu);
        $fatal(1);
      end
      if (d_ifu < d_comm) begin
        $error("[core_ftq] FATAL: ifu_ptr behind comm_ptr! d_ifu=%0d d_comm=%0d", d_ifu, d_comm);
        $fatal(1);
      end
    end
  end
`endif

  logic unused_ok;
  assign unused_ok = &{1'b0, dec_ptr_q,
                       s1_pred_i.meta[63:62],
                       s2_pred_i.start_pc, s2_pred_i.ras_tos, s2_pred_i.ras_top_val,
                       s2_pred_i.meta[63:61], s2_pred_i.meta[58:14],
                       s3_pred_i.start_pc, s3_pred_i.cfi_valid, s3_pred_i.cfi_offset,
                       s3_pred_i.cfi_is_rvc, s3_pred_i.cfi_type, s3_pred_i.ras_tos,
                       s3_pred_i.ras_top_val,
                       s3_pred_i.meta[63:62], s3_pred_i.meta[60:24], s3_pred_i.meta[13:0],
                       br_redir_i.chkpt_id, br_redir_i.chkpt_mask, br_redir_i.rob_idx,
                       br_redir_i.target_pc,
                       trap_flush_i.flush_pc, trap_flush_i.sfence_valid, trap_flush_i.sfence_scope,
                       trap_flush_i.sfence_asid, trap_flush_i.sfence_vaddr,
                       trap_flush_i.fencei_valid};

endmodule
