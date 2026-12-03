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

  // IFU fetch issue channel (narrowed 36-bit ftq_ifu_req_t)
  output logic                                ifu_req_valid_o,
  input  logic                                ifu_req_ready_i,
  output logic [CORE_FTQ_W-1:0]               ifu_req_ftq_idx_o,
  output ftq_ifu_req_t                        ifu_req_pred_o,

  // IFU F2 predecode redirect
  input  logic                                ifu_redir_valid_i,
  input  logic [CORE_FTQ_W-1:0]               ifu_redir_ftq_idx_i,
  input  logic [1:0]                          ifu_redir_cfi_off_i,
  input  logic                                ifu_redir_is_rvc_i,
  input  logic [2:0]                          ifu_redir_cfi_type_i,
  input  logic [30:0]                         ifu_redir_target_i,

  // Backend EX0 branch resolution / mispredict redirect (+ unified IFU F2 recovery outputs)
  input  br_redir_t                           br_redir_i,
  output logic [CORE_RAS_W-1:0]               br_recover_ras_tos_o,
  output logic [30:0]                         br_recover_ras_top_o,
  output logic [30:0]                         br_recover_call_pc_o,
  output logic [CORE_BPU_META_W-1:0]          br_recover_meta_o,
  output logic                                ftq_train_busy_o,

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
  logic [PTR_W-1:0] comm_ptr_q;
  logic [PTR_W-1:0] train_ptr_q;    // Frees slot immediately on latch into train_pay_q (full 16/16 capacity!)

  logic             s2_ftq_valid_q;
  logic [PTR_W-1:0] s2_ftq_ptr_q;
  logic             s3_ftq_valid_q;
  logic [PTR_W-1:0] s3_ftq_ptr_q;

  // 1-entry shadow register holding ftq_start_pc_q[ifu_ptr_q] at 0.21ns FF-out delay!
  logic [30:0]      ifu_head_pc_q;

  // Registered 1-cycle commit training output flop (cuts -1.61ns off ALL 8,386 Cluster C endpoints!)
  logic             train_valid_q;
  bpu_train_t       train_pay_q;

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
  // Shared pred_target ([comm_ptr, bpu_ptr)) & act_target ([train_rd_ptr, comm_ptr)): 100% disjoint (-496 FFs)!
  logic [30:0]           ftq_pred_target_q [0:N-1];
  logic [CORE_RAS_W-1:0] ftq_ras_tos_q     [0:N-1];
  logic [30:0]           ftq_ras_top_q     [0:N-1];

  // Compact orthogonal split metadata (v1.4: carries s2_ftb_hit + s2_sc_data_valid/idx in meta[63:0]!):
  //   hist_meta [34:0] = meta[58:24]                                                 (1W: s1 only!)
  //   s2_meta   [22:0] = {meta[63], meta[62], meta[60], meta[23:19], meta[14], meta[13:0]}
  //                      (meta[59]===meta[5])
  //   s3_meta   [ 4:0] = {meta[61], meta[18:15]}
  logic [34:0]           ftq_hist_meta_q   [0:N-1];
  logic [22:0]           ftq_s2_meta_q     [0:N-1];
  logic [4:0]            ftq_s3_meta_q     [0:N-1];

  // Saved commit outcomes for queued train_rd_ptr drain on double ftq_end commits
  logic [N-1:0]          ftq_act_taken_q;
  logic [N-1:0]          ftq_act_mispred_q;

  function automatic logic [CORE_BPU_META_W-1:0] pack_meta(
    input logic [34:0] hist_m,
    input logic [22:0] s2_m,
    input logic [4:0]  s3_m
  );
    // Reconstruct bit 59 = s2_m[5] (prov_ctr[2] === prov_pred); preserve FTB hit [62], DataSC [63,23:19,14]!
    pack_meta = {s2_m[22], s2_m[21], s3_m[4], s2_m[20], s2_m[5], hist_m,
                 s2_m[19:15], s3_m[3:0], s2_m[14], s2_m[13:0]};
  endfunction

  function automatic logic [PTR_W-1:0] wrap_idx(
    input logic [CORE_FTQ_W-1:0] idx,
    input logic [PTR_W-1:0]      base_ptr
  );
    logic wrap_bit;
    wrap_bit = (idx < base_ptr[CORE_FTQ_W-1:0]) ? ~base_ptr[PTR_W-1] : base_ptr[PTR_W-1];
    wrap_idx = {wrap_bit, idx};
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

  // Unified EX0 br_redir + IFU F2 ifu_redir recovery outputs to BPU (strictly mutually exclusive!)
  logic [CORE_FTQ_W-1:0] br_idx;
  logic [CORE_FTQ_W-1:0] rec_idx;
  logic [1:0]            rec_off;
  logic                  rec_rvc;
  logic                  rec_sel_br;

  assign br_idx               = br_redir_i.ftq_idx;
  assign rec_sel_br           = br_redir_i.valid && br_redir_i.mispred;
  assign rec_idx              = rec_sel_br ? br_redir_i.ftq_idx    : ifu_redir_ftq_idx_i;
  assign rec_off              = rec_sel_br ? br_redir_i.ftq_offset : ifu_redir_cfi_off_i;
  assign rec_rvc              = rec_sel_br ? br_redir_i.is_rvc     : ifu_redir_is_rvc_i;
  assign br_recover_meta_o    = pack_meta(ftq_hist_meta_q[rec_idx], ftq_s2_meta_q[rec_idx],
                                          ftq_s3_meta_q[rec_idx]);
  assign br_recover_ras_tos_o = ftq_ras_tos_q[rec_idx];
  assign br_recover_ras_top_o = ftq_ras_top_q[rec_idx];
  assign br_recover_call_pc_o = ftq_start_pc_q[rec_idx] + {29'd0, rec_off} +
                                (rec_rvc ? 31'd1 : 31'd2);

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

  // Guard s3 in-place updates so they only touch live entries in [comm_ptr_q, bpu_ptr_q).
  // (S2 override/writeback is pipelined into S3 in core_bpu; s2_override_i / s2_pred_i are 0.)
  logic s3_live;
  logic do_s3_upd;
  logic do_s3_ovr;

  assign s3_live   = s3_ftq_valid_q && ptr_in_range(s3_ftq_ptr_q, comm_ptr_q, bpu_ptr_q);
  assign do_s3_upd = !ext_redir && s3_pred_i.valid && s3_live;
  assign do_s3_ovr = do_s3_upd && s3_override_i;

  // Occupancy uses train_ptr_q so an uncommitted or pending-train slot is never overwritten.
  // s1_pred_i.valid is already 0 when s3_override_i is asserted, so !do_s3_ovr is redundant!
  logic [PTR_W-1:0] used_count;
  logic             s1_enq;

  assign used_count  = bpu_ptr_q - train_ptr_q;
  assign ftq_ready_o = (used_count < 5'd16);
  assign s1_enq      = s1_pred_i.valid && ftq_ready_o && !ext_redir;

  // IFU fetch issue channel: only release settled FTQ entries (strictly older than in-flight
  // BPU s2/s3 override stages). Precompute ifu_ptr_p1 & shadow ifu_head_pc_q for 0.21ns VA launch!
  logic                  ifu_has_entry;
  logic                  ifu_ovr_hazard;
  logic                  ifu_fire;
  logic [CORE_FTQ_W-1:0] ifu_idx;
  logic [PTR_W-1:0]      ifu_ptr_p1;
  logic [CORE_FTQ_W-1:0] ifu_idx_p1;
  logic [PTR_W-1:0]      ifu_ptr_normal;
  logic [30:0]           ifu_next_pc_arr;

  assign ifu_idx           = ifu_ptr_q[CORE_FTQ_W-1:0];
  assign ifu_ptr_p1        = ifu_ptr_q + 5'd1;
  assign ifu_idx_p1        = ifu_ptr_p1[CORE_FTQ_W-1:0];
  assign ifu_has_entry     = (ifu_ptr_q != bpu_ptr_q);
  assign ifu_ovr_hazard    = (BPU_PROFILE != 0) &&
                             ((s3_ftq_valid_q && (ifu_ptr_q == s3_ftq_ptr_q)) ||
                              (s2_ftq_valid_q && (ifu_ptr_q == s2_ftq_ptr_q)));
  assign ifu_req_valid_o   = ifu_has_entry && !ifu_ovr_hazard;
  assign ifu_req_ftq_idx_o = ifu_idx;
  assign ifu_fire          = ifu_req_valid_o && ifu_req_ready_i && !ext_redir;
  assign ifu_ptr_normal    = ifu_fire ? ifu_ptr_p1 : ifu_ptr_q;
  assign ifu_next_pc_arr   = ftq_start_pc_q[ifu_idx_p1];

  always_comb begin
    ifu_req_pred_o.start_pc    = ifu_head_pc_q;
    ifu_req_pred_o.cfi_valid   = ftq_cfi_valid_q[ifu_idx];
    ifu_req_pred_o.cfi_offset  = ftq_cfi_offset_q[ifu_idx];
    ifu_req_pred_o.cfi_is_rvc  = ftq_cfi_is_rvc_q[ifu_idx];
    ifu_req_pred_o.pred_taken  = ftq_pred_taken_q[ifu_idx];
    ifu_req_pred_o.ras_top_val = ftq_ras_top_q[ifu_idx];
  end

  // ==========================================================================
  // 5. 2-Wide ROB Commit & Registered 1-Cycle Lossless train_o (train_q)
  //    Latches ftq[train_idx] into train_pay_q and frees the slot immediately (16/16 capacity!)
  // ==========================================================================
  logic                  train_backlog;
  logic [PTR_W-1:0]      train_ptr_next;
  logic                  save_comm0;
  logic                  save_comm1;
  logic [CORE_FTQ_W-1:0] train_rd_idx;
  bpu_train_t            train_rd_pkt;

  assign train_backlog    = (train_ptr_q != comm_ptr_q);
  assign ftq_train_busy_o = train_backlog;
  assign save_comm0     = comm_end0;
  assign save_comm1     = comm_end1;
  assign train_rd_idx   = train_ptr_q[CORE_FTQ_W-1:0];
  assign train_ptr_next = train_backlog ? (train_ptr_q + 5'd1) : train_ptr_q;

  always_comb begin
    train_rd_pkt               = '0;
    train_rd_pkt.valid         = train_backlog;
    train_rd_pkt.start_pc      = ftq_start_pc_q[train_rd_idx];
    train_rd_pkt.cfi_valid     = ftq_cfi_valid_q[train_rd_idx];
    train_rd_pkt.cfi_offset    = ftq_cfi_offset_q[train_rd_idx];
    train_rd_pkt.cfi_is_rvc    = ftq_cfi_is_rvc_q[train_rd_idx];
    train_rd_pkt.cfi_type      = ftq_cfi_type_q[train_rd_idx];
    train_rd_pkt.actual_taken  = ftq_act_taken_q[train_rd_idx];
    train_rd_pkt.mispredicted  = ftq_act_mispred_q[train_rd_idx];
    train_rd_pkt.actual_target = ftq_pred_target_q[train_rd_idx];
    train_rd_pkt.meta          = pack_meta(ftq_hist_meta_q[train_rd_idx], ftq_s2_meta_q[train_rd_idx],
                                           ftq_s3_meta_q[train_rd_idx]);

    train_o       = train_pay_q;
    train_o.valid = train_valid_q;
  end

  // ==========================================================================
  // 6. Sequential Ring Pointer & Entry Updates
  // ==========================================================================
  logic [PTR_W-1:0]      br_entry_ptr;
  logic [PTR_W-1:0]      ifu_r_entry_ptr;
  logic [CORE_FTQ_W-1:0] bpu_idx;
  logic [CORE_FTQ_W-1:0] s3_idx;

  assign br_entry_ptr    = wrap_idx(br_redir_i.ftq_idx, train_ptr_q);
  assign ifu_r_entry_ptr = wrap_idx(ifu_redir_ftq_idx_i, train_ptr_q);
  assign bpu_idx         = bpu_ptr_q[CORE_FTQ_W-1:0];
  assign s3_idx          = s3_ftq_ptr_q[CORE_FTQ_W-1:0];

  // Unified primary write port for mutually-exclusive pred_target writers (cuts mux area!)
  logic                  tgt_wr_en;
  logic [CORE_FTQ_W-1:0] tgt_wr_idx;
  logic [30:0]           tgt_wr_val;
  logic                  s3_nonovr_tgt_we;

  assign s3_nonovr_tgt_we = do_s3_upd && !do_s3_ovr && s3_pred_i.cfi_valid;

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
    end else if (s1_enq) begin
      tgt_wr_en  = 1'b1;
      tgt_wr_idx = bpu_idx;
      tgt_wr_val = s1_pred_i.pred_target;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bpu_ptr_q      <= '0;
      ifu_ptr_q      <= '0;
      comm_ptr_q     <= '0;
      train_ptr_q    <= '0;
      train_valid_q  <= 1'b0;
      s2_ftq_valid_q <= 1'b0;
      s3_ftq_valid_q <= 1'b0;
    end else begin
      comm_ptr_q     <= comm_ptr_next;
      train_ptr_q    <= train_ptr_next;
      train_valid_q  <= train_backlog;

      if (do_trap_flush) begin
        bpu_ptr_q      <= comm_ptr_next;
        ifu_ptr_q      <= comm_ptr_next;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_br_redir) begin
        bpu_ptr_q      <= br_entry_ptr + 5'd1;
        ifu_ptr_q      <= br_entry_ptr + 5'd1;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_ifu_redir) begin
        bpu_ptr_q      <= ifu_r_entry_ptr + 5'd1;
        ifu_ptr_q      <= ifu_r_entry_ptr + 5'd1;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else if (do_s3_ovr) begin
        bpu_ptr_q      <= s3_ftq_ptr_q + 5'd1;
        ifu_ptr_q      <= ifu_ptr_normal;
        s2_ftq_valid_q <= 1'b0;
        s3_ftq_valid_q <= 1'b0;
      end else begin
        if (s1_enq) begin
          bpu_ptr_q      <= bpu_ptr_q + 5'd1;
          s2_ftq_valid_q <= (BPU_PROFILE != 0);
        end else begin
          s2_ftq_valid_q <= 1'b0;
        end
        s3_ftq_valid_q <= s2_ftq_valid_q;
        ifu_ptr_q      <= ifu_ptr_normal;
      end
    end
  end

  // Guard EX0 BRU FTQ metadata updates against OoO multi-branch clobbering & same-cycle ifu_redir:
  // An earlier non-mispred NT branch in a 64-bit block must NEVER overwrite a taken or later CFI!
  logic br_meta_we;
  assign br_meta_we = !do_trap_flush && !do_ifu_redir && br_redir_i.valid &&
                      (br_redir_i.mispred || br_redir_i.actual_taken ||
                       (!ftq_pred_taken_q[br_idx] &&
                        (!ftq_cfi_valid_q[br_idx] || (br_redir_i.ftq_offset >= ftq_cfi_offset_q[br_idx]))));

  // Payload array updates (NO async reset -> compact dfxtp_2!)
  always_ff @(posedge clk_i) begin
    // Registered 1-cycle commit training payload (gated by train_valid_q -> dfxtp!)
    if (train_backlog) begin
      train_pay_q <= train_rd_pkt;
    end

    // s2/s3 pointer trackers (gated by s2/s3_ftq_valid_q -> dfxtp!)
    if (!ext_redir && !do_s3_ovr) begin
      if (s1_enq) begin
        s2_ftq_ptr_q <= bpu_ptr_q;
      end
      if (s2_ftq_valid_q) begin
        s3_ftq_ptr_q <= s2_ftq_ptr_q;
      end
    end

    // Shadow register ifu_head_pc_q == ftq_start_pc_q[ifu_ptr_q] whenever ifu_has_entry == 1
    if (do_s3_ovr) begin
      if (ifu_fire) begin
        ifu_head_pc_q <= ifu_next_pc_arr;
      end
    end else if (!ext_redir) begin
      if (ifu_fire) begin
        ifu_head_pc_q <= (s1_enq && (ifu_ptr_p1 == bpu_ptr_q))
                         ? s1_pred_i.start_pc
                         : ifu_next_pc_arr;
      end else if (s1_enq && (ifu_ptr_q == bpu_ptr_q)) begin
        ifu_head_pc_q <= s1_pred_i.start_pc;
      end
    end

    // ftq_cfi_valid_q (unreset dfxtp: written on s1_enq before entry becomes live!)
    if (br_meta_we) begin
      ftq_cfi_valid_q[br_idx] <= (br_redir_i.cfi_type != CFI_NONE);
    end
    if (do_ifu_redir) begin
      ftq_cfi_valid_q[ifu_redir_ftq_idx_i] <= (ifu_redir_cfi_type_i != CFI_NONE);
    end else if (do_s3_ovr) begin
      ftq_cfi_valid_q[s3_idx] <= s3_pred_i.cfi_valid;
    end else if (!ext_redir) begin
      if (do_s3_upd && s3_pred_i.cfi_valid) begin
        ftq_cfi_valid_q[s3_idx] <= 1'b1;
      end
      if (s1_enq) begin
        ftq_cfi_valid_q[bpu_idx] <= s1_pred_i.cfi_valid;
      end
    end

    // Single-write-port s1 arrays
    if (s1_enq) begin
      ftq_start_pc_q[bpu_idx]   <= s1_pred_i.start_pc;
      ftq_ras_tos_q[bpu_idx]    <= s1_pred_i.ras_tos;
      ftq_ras_top_q[bpu_idx]    <= s1_pred_i.ras_top_val;
      ftq_hist_meta_q[bpu_idx]  <= s1_pred_i.meta[58:24];
      ftq_s2_meta_q[bpu_idx]    <= {s1_pred_i.meta[63], s1_pred_i.meta[62], s1_pred_i.meta[60],
                                    s1_pred_i.meta[23:19], s1_pred_i.meta[14], s1_pred_i.meta[13:0]};
      ftq_s3_meta_q[bpu_idx]    <= {s1_pred_i.meta[61], s1_pred_i.meta[18:15]};
      ftq_cfi_offset_q[bpu_idx] <= s1_pred_i.cfi_offset;
      ftq_cfi_is_rvc_q[bpu_idx] <= s1_pred_i.cfi_is_rvc;
      ftq_cfi_type_q[bpu_idx]   <= s1_pred_i.cfi_type;
      ftq_pred_taken_q[bpu_idx] <= s1_pred_i.pred_taken;
    end

    // Unified primary pred_target write + non-override FTB-hit target write + disjoint commit target
    if (tgt_wr_en) begin
      ftq_pred_target_q[tgt_wr_idx] <= tgt_wr_val;
    end
    if (s3_nonovr_tgt_we) begin
      ftq_pred_target_q[s3_idx] <= s3_pred_i.pred_target;
    end

    // Unified s2+s3 metadata & CFI writeback in s3 (when s2 override is pipelined into s3!)
    if (do_s3_upd) begin
      ftq_s2_meta_q[s3_idx] <= {s3_pred_i.meta[63], s3_pred_i.meta[62], s3_pred_i.meta[60],
                                s3_pred_i.meta[23:19], s3_pred_i.meta[14], s3_pred_i.meta[13:0]};
      ftq_s3_meta_q[s3_idx] <= {s3_pred_i.meta[61], s3_pred_i.meta[18:15]};
      if (do_s3_ovr || s3_pred_i.cfi_valid) begin
        ftq_cfi_offset_q[s3_idx] <= s3_pred_i.cfi_offset;
        ftq_cfi_is_rvc_q[s3_idx] <= s3_pred_i.cfi_is_rvc;
        ftq_cfi_type_q[s3_idx]   <= s3_pred_i.cfi_type;
      end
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

    if (br_meta_we) begin
      ftq_cfi_offset_q[br_idx] <= br_redir_i.ftq_offset;
      ftq_cfi_is_rvc_q[br_idx] <= br_redir_i.is_rvc;
      ftq_cfi_type_q[br_idx]   <= br_redir_i.cfi_type;
    end

    if (save_comm0) begin
      ftq_act_taken_q[comm_ftq_idx_i[0]]   <= comm_br_taken_i[0];
      ftq_act_mispred_q[comm_ftq_idx_i[0]] <= comm_br_mispred_i[0];
      ftq_pred_target_q[comm_ftq_idx_i[0]] <= comm_target_pc_i[0];
    end
    if (save_comm1) begin
      ftq_act_taken_q[comm_ftq_idx_i[1]]   <= comm_br_taken_i[1];
      ftq_act_mispred_q[comm_ftq_idx_i[1]] <= comm_br_mispred_i[1];
      ftq_pred_target_q[comm_ftq_idx_i[1]] <= comm_target_pc_i[1];
    end
  end

  // ==========================================================================
  // 7. Simulation-Only FTQ Ring Pointer & Shadow PC Invariant Assertions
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
      if (ifu_has_entry && (ifu_head_pc_q !== ftq_start_pc_q[ifu_idx])) begin
        $error("[core_ftq] FATAL: ifu_head_pc_q=%h != ftq_start_pc_q[%0d]=%h",
               ifu_head_pc_q, ifu_idx, ftq_start_pc_q[ifu_idx]);
        $fatal(1);
      end
      if (do_s3_ovr && ((ifu_ptr_q - train_ptr_q) > (s3_ftq_ptr_q - train_ptr_q))) begin
        $error("[core_ftq] FATAL: ifu_ptr passed s3_ftq_ptr on do_s3_ovr!");
        $fatal(1);
      end
    end
  end
`endif

  logic unused_ok;
  assign unused_ok = &{1'b0,
                       s1_pred_i.meta[63:62], s1_pred_i.meta[59], s1_pred_i.meta[23:19], s1_pred_i.meta[14:12],
                       s2_override_i, s2_pred_i,
                       s3_pred_i.start_pc, s3_pred_i.ras_tos, s3_pred_i.ras_top_val,
                       s3_pred_i.meta[63:62], s3_pred_i.meta[59:24], s3_pred_i.meta[23:19], s3_pred_i.meta[14:12],
                       train_pay_q.valid,
                       br_redir_i.chkpt_id, br_redir_i.chkpt_mask, br_redir_i.rob_idx,
                       br_redir_i.target_pc,
                       trap_flush_i.flush_pc, trap_flush_i.sfence_valid, trap_flush_i.sfence_scope,
                       trap_flush_i.sfence_asid, trap_flush_i.sfence_vaddr,
                       trap_flush_i.fencei_valid};

endmodule
