// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: s1 16-entry Fully-Associative FTB-style uBTB
//                        + s2 32-entry 2-Way Set-Associative FTB (BPU_PROFILE == 1)
//
// Synthesis compatibility: Verilator 4.028 (-Wall), Yosys 0.38 / sv2v, VCS 2018.09.
// Large payload arrays intentionally omit async reset to map to compact SKY130 dfxtp_2 FFs.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu_ubtb #(
  parameter int BPU_PROFILE = 1
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // s1 (B0) fast 0-bubble uBTB lookup
  input  logic        s1_fire_i,
  input  logic [30:0] s1_pc_i,
  output logic        s1_hit_o,
  output logic [1:0]  s1_cfi_offset_o,
  output logic        s1_cfi_is_rvc_o,
  output logic [2:0]  s1_cfi_type_o,
  output logic [30:0] s1_target_o,
  output logic        s1_taken_o,
  // Fast pre-decoded RAS push/pop & call-delta bypass (breaks uBTB -> u_bpu -> u_ras critical path!)
  output logic        s1_is_call_o,
  output logic        s1_is_ret_o,
  output logic [2:0]  s1_call_delta_o,

  // s2 (B1) 64-entry 2-way FTB lookup (BPU_PROFILE == 1)
  input  logic [30:0] s2_pc_i,
  output logic        s2_hit_o,
  output logic [1:0]  s2_cfi_offset_o,
  output logic        s2_cfi_is_rvc_o,
  output logic [2:0]  s2_cfi_type_o,
  output logic [30:0] s2_target_o,
  output logic        s2_taken_o,

  // Commit-time training
  input  bpu_train_t  train_i
);

  localparam int UBTB_N   = 16;
  localparam int FTB_SETS = 32; // 64-entry 2-way FTB (2x v1.2 capacity, compact area, zero new SRAMs!)

  // ==========================================================================
  // 1. s1 16-Entry Fully-Associative uBTB (Clock-LRU replacement)
  // ==========================================================================
  logic [UBTB_N-1:0]       ubtb_valid_q;
  logic [UBTB_N-1:0]       ubtb_used_q;
  logic [3:0]              ubtb_hand_q;

  // Payload arrays (no async reset -> compact dfxtp_2; full 31-bit PC[31:1] tag = zero aliasing!)
  logic [30:0]             ubtb_tag_q  [0:UBTB_N-1];
  logic [1:0]              ubtb_off_q  [0:UBTB_N-1];
  logic [UBTB_N-1:0]       ubtb_rvc_q;
  logic [2:0]              ubtb_type_q [0:UBTB_N-1];
  logic [30:0]             ubtb_tgt_q  [0:UBTB_N-1];
  logic [1:0]              ubtb_ctr_q  [0:UBTB_N-1];

  logic [UBTB_N-1:0]       s1_match_vec;
  logic [3:0]              s1_hit_idx;

  always_comb begin
    logic [1:0]  off_g  [0:3];
    logic [2:0]  type_g [0:3];
    logic [2:0]  cdel_g [0:3];
    logic [30:0] tgt_g  [0:3];
    logic [3:0]  rvc_g;
    logic [3:0]  ctr_g;
    logic [UBTB_N-1:0] entry_is_call;
    logic [UBTB_N-1:0] entry_is_ret;
    logic [2:0]        entry_cdel [0:UBTB_N-1];

    for (int i = 0; i < UBTB_N; i = i + 1) begin
      s1_match_vec[i]  = ubtb_valid_q[i] && (ubtb_tag_q[i] == s1_pc_i);
      entry_is_call[i] = (ubtb_type_q[i] == CFI_CALL) || (ubtb_type_q[i] == CFI_ICALL);
      entry_is_ret[i]  = (ubtb_type_q[i] == CFI_RET);
      entry_cdel[i]    = {1'b0, ubtb_off_q[i]} + (ubtb_rvc_q[i] ? 3'd1 : 3'd2);
    end

    // Strictly at-most-one-hot CAM: balanced 1-hot index encoder & 4x4 AND-OR reduction trees
    s1_hit_o      = |s1_match_vec;
    s1_is_call_o  = |(s1_match_vec & entry_is_call);
    s1_is_ret_o   = |(s1_match_vec & entry_is_ret);
    s1_hit_idx[0] = |(s1_match_vec & 16'hAAAA);
    s1_hit_idx[1] = |(s1_match_vec & 16'hCCCC);
    s1_hit_idx[2] = |(s1_match_vec & 16'hF0F0);
    s1_hit_idx[3] = |(s1_match_vec & 16'hFF00);

    for (int g = 0; g < 4; g = g + 1) begin
      off_g[g]  = ({2{s1_match_vec[g*4+0]}}  & ubtb_off_q[g*4+0])  |
                  ({2{s1_match_vec[g*4+1]}}  & ubtb_off_q[g*4+1])  |
                  ({2{s1_match_vec[g*4+2]}}  & ubtb_off_q[g*4+2])  |
                  ({2{s1_match_vec[g*4+3]}}  & ubtb_off_q[g*4+3]);
      type_g[g] = ({3{s1_match_vec[g*4+0]}}  & ubtb_type_q[g*4+0]) |
                  ({3{s1_match_vec[g*4+1]}}  & ubtb_type_q[g*4+1]) |
                  ({3{s1_match_vec[g*4+2]}}  & ubtb_type_q[g*4+2]) |
                  ({3{s1_match_vec[g*4+3]}}  & ubtb_type_q[g*4+3]);
      cdel_g[g] = ({3{s1_match_vec[g*4+0]}}  & entry_cdel[g*4+0])  |
                  ({3{s1_match_vec[g*4+1]}}  & entry_cdel[g*4+1])  |
                  ({3{s1_match_vec[g*4+2]}}  & entry_cdel[g*4+2])  |
                  ({3{s1_match_vec[g*4+3]}}  & entry_cdel[g*4+3]);
      tgt_g[g]  = ({31{s1_match_vec[g*4+0]}} & ubtb_tgt_q[g*4+0])  |
                  ({31{s1_match_vec[g*4+1]}} & ubtb_tgt_q[g*4+1])  |
                  ({31{s1_match_vec[g*4+2]}} & ubtb_tgt_q[g*4+2])  |
                  ({31{s1_match_vec[g*4+3]}} & ubtb_tgt_q[g*4+3]);
      rvc_g[g]  = (s1_match_vec[g*4+0] & ubtb_rvc_q[g*4+0]) |
                  (s1_match_vec[g*4+1] & ubtb_rvc_q[g*4+1]) |
                  (s1_match_vec[g*4+2] & ubtb_rvc_q[g*4+2]) |
                  (s1_match_vec[g*4+3] & ubtb_rvc_q[g*4+3]);
      ctr_g[g]  = (s1_match_vec[g*4+0] & ubtb_ctr_q[g*4+0][1]) |
                  (s1_match_vec[g*4+1] & ubtb_ctr_q[g*4+1][1]) |
                  (s1_match_vec[g*4+2] & ubtb_ctr_q[g*4+2][1]) |
                  (s1_match_vec[g*4+3] & ubtb_ctr_q[g*4+3][1]);
    end

    s1_cfi_offset_o = (off_g[0]  | off_g[1])  | (off_g[2]  | off_g[3]);
    s1_cfi_type_o   = (type_g[0] | type_g[1]) | (type_g[2] | type_g[3]);
    s1_call_delta_o = (cdel_g[0] | cdel_g[1]) | (cdel_g[2] | cdel_g[3]);
    s1_target_o     = (tgt_g[0]  | tgt_g[1])  | (tgt_g[2]  | tgt_g[3]);
    s1_cfi_is_rvc_o = |rvc_g;
    // Non-BR entries always store ubtb_ctr_q = 2'd3 (bit 1 == 1), so ctr[1] directly gives s1_taken_o!
    s1_taken_o      = |ctr_g;
  end

  // Commit training lookup & Clock-LRU victim selection for uBTB
  logic                    tr_en;
  logic [UBTB_N-1:0]       tr_match_vec;
  logic                    tr_ubtb_hit;
  logic [3:0]              tr_ubtb_hit_idx;
  logic                    tr_ubtb_has_inv;
  logic [3:0]              tr_ubtb_inv_idx;
  logic                    tr_ubtb_has_unused;
  logic [3:0]              tr_ubtb_unused_idx;
  logic [3:0]              tr_ubtb_vic_idx;
  logic                    tr_ubtb_clear_used;
  logic [1:0]              tr_ubtb_ctr_next;

  logic tr_poison;
  assign tr_en     = train_i.valid && train_i.cfi_valid && (train_i.cfi_type != CFI_NONE);
  assign tr_poison = train_i.valid && (!train_i.cfi_valid || (train_i.cfi_type == CFI_NONE));

  always_comb begin
    tr_ubtb_has_inv    = 1'b0;
    tr_ubtb_inv_idx    = 4'd0;
    tr_ubtb_has_unused = 1'b0;
    tr_ubtb_unused_idx = ubtb_hand_q;

    for (int i = 0; i < UBTB_N; i = i + 1) begin
      tr_match_vec[i] = ubtb_valid_q[i] && (ubtb_tag_q[i] == train_i.start_pc);
      if (!ubtb_valid_q[i] && !tr_ubtb_has_inv) begin
        tr_ubtb_has_inv = 1'b1;
        tr_ubtb_inv_idx = i[3:0];
      end
    end

    tr_ubtb_hit        = |tr_match_vec;
    tr_ubtb_hit_idx[0] = |(tr_match_vec & 16'hAAAA);
    tr_ubtb_hit_idx[1] = |(tr_match_vec & 16'hCCCC);
    tr_ubtb_hit_idx[2] = |(tr_match_vec & 16'hF0F0);
    tr_ubtb_hit_idx[3] = |(tr_match_vec & 16'hFF00);

    for (int step = 0; step < UBTB_N; step = step + 1) begin
      logic [3:0] cand;
      cand = ubtb_hand_q + step[3:0];
      if (!ubtb_used_q[cand] && !tr_ubtb_has_unused) begin
        tr_ubtb_has_unused = 1'b1;
        tr_ubtb_unused_idx = cand;
      end
    end

    if (tr_ubtb_has_inv) begin
      tr_ubtb_vic_idx    = tr_ubtb_inv_idx;
      tr_ubtb_clear_used = 1'b0;
    end else if (tr_ubtb_has_unused) begin
      tr_ubtb_vic_idx    = tr_ubtb_unused_idx;
      tr_ubtb_clear_used = 1'b0;
    end else begin
      tr_ubtb_vic_idx    = ubtb_hand_q;
      tr_ubtb_clear_used = 1'b1;
    end

    // Saturating 2-bit counter update on hit
    if (train_i.actual_taken) begin
      tr_ubtb_ctr_next = (ubtb_ctr_q[tr_ubtb_hit_idx] == 2'd3) ? 2'd3 :
                         (ubtb_ctr_q[tr_ubtb_hit_idx] + 2'd1);
    end else begin
      tr_ubtb_ctr_next = (ubtb_ctr_q[tr_ubtb_hit_idx] == 2'd0) ? 2'd0 :
                         (ubtb_ctr_q[tr_ubtb_hit_idx] - 2'd1);
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ubtb_valid_q <= '0;
      ubtb_hand_q  <= 4'd0;
    end else begin
      if (tr_poison && tr_ubtb_hit) begin
        ubtb_valid_q[tr_ubtb_hit_idx] <= 1'b0;
      end else if (tr_en) begin
        if (!tr_ubtb_hit && train_i.actual_taken) begin
          ubtb_valid_q[tr_ubtb_vic_idx] <= 1'b1;
          if (!tr_ubtb_has_inv) begin
            ubtb_hand_q <= tr_ubtb_vic_idx + 4'd1;
          end
        end
      end
    end
  end

  // Payload & clock-LRU used bits (NO async reset -> dfxtp; 100% VCS X-clean via tr_ubtb_has_inv priority!)
  always_ff @(posedge clk_i) begin
    if (s1_fire_i && s1_hit_o) begin
      ubtb_used_q[s1_hit_idx] <= 1'b1;
    end
    if (!tr_poison && tr_en) begin
      if (tr_ubtb_hit) begin
        ubtb_used_q[tr_ubtb_hit_idx] <= 1'b1;
      end else if (train_i.actual_taken) begin
        if (tr_ubtb_clear_used) begin
          ubtb_used_q <= '0;
        end
        ubtb_used_q[tr_ubtb_vic_idx] <= 1'b1;
      end
    end

    if (tr_en) begin
      if (tr_ubtb_hit) begin
        if (train_i.actual_taken) begin
          ubtb_off_q[tr_ubtb_hit_idx]  <= train_i.cfi_offset;
          ubtb_rvc_q[tr_ubtb_hit_idx]  <= train_i.cfi_is_rvc;
          ubtb_type_q[tr_ubtb_hit_idx] <= train_i.cfi_type;
          ubtb_tgt_q[tr_ubtb_hit_idx]  <= train_i.actual_target;
          ubtb_ctr_q[tr_ubtb_hit_idx]  <= (train_i.cfi_type == CFI_BR) ? tr_ubtb_ctr_next : 2'd3;
        end else if ((train_i.cfi_offset == ubtb_off_q[tr_ubtb_hit_idx]) &&
                     (ubtb_type_q[tr_ubtb_hit_idx] == CFI_BR)) begin
          // Only decrement direction counter when the NT branch matches a cached BR entry!
          ubtb_ctr_q[tr_ubtb_hit_idx]  <= (train_i.cfi_type == CFI_BR) ? tr_ubtb_ctr_next : 2'd3;
        end
      end else if (train_i.actual_taken) begin
        ubtb_tag_q[tr_ubtb_vic_idx]  <= train_i.start_pc;
        ubtb_off_q[tr_ubtb_vic_idx]  <= train_i.cfi_offset;
        ubtb_rvc_q[tr_ubtb_vic_idx]  <= train_i.cfi_is_rvc;
        ubtb_type_q[tr_ubtb_vic_idx] <= train_i.cfi_type;
        ubtb_tgt_q[tr_ubtb_vic_idx]  <= train_i.actual_target;
        ubtb_ctr_q[tr_ubtb_vic_idx]  <= (train_i.cfi_type == CFI_BR) ? 2'd2 : 2'd3;
      end
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (rst_ni) begin
      int s1_m_cnt;
      s1_m_cnt = 0;
      for (int i = 0; i < UBTB_N; i = i + 1) begin
        if (s1_match_vec[i]) s1_m_cnt = s1_m_cnt + 1;
      end
      if (s1_m_cnt > 1) begin
        $error("[core_bpu_ubtb] FATAL: s1_match_vec not 1-hot! cnt=%0d vec=%h", s1_m_cnt, s1_match_vec);
        $fatal(1);
      end
    end
  end
`endif

  // ==========================================================================
  // 2. s2 64-Entry 2-Way Set-Associative FTB (BPU_PROFILE == 1 only)
  //    Bijective XOR-folded set index: pc[4:0] ^ {pc[7:5], pc[9:8]} -> 26-bit tag pc[30:5] (0% aliasing!)
  // ==========================================================================
  generate
    if (BPU_PROFILE != 0) begin : gen_ftb
      logic [FTB_SETS-1:0] ftb_valid0_q;
      logic [FTB_SETS-1:0] ftb_valid1_q;
      logic [FTB_SETS-1:0] ftb_lru_q; // Unreset dfxtp (guarded by !valid0 / !valid1!)

      // Payload arrays (no async reset -> compact dfxtp_2)
      logic [25:0] ftb_tag0_q  [0:FTB_SETS-1];
      logic [25:0] ftb_tag1_q  [0:FTB_SETS-1];
      logic [1:0]  ftb_off0_q  [0:FTB_SETS-1];
      logic [1:0]  ftb_off1_q  [0:FTB_SETS-1];
      logic [FTB_SETS-1:0] ftb_rvc0_q;
      logic [FTB_SETS-1:0] ftb_rvc1_q;
      logic [2:0]  ftb_type0_q [0:FTB_SETS-1];
      logic [2:0]  ftb_type1_q [0:FTB_SETS-1];
      logic [30:0] ftb_tgt0_q  [0:FTB_SETS-1];
      logic [30:0] ftb_tgt1_q  [0:FTB_SETS-1];

      // Pipeline FTB lookup into S1 (using s1_pc_i = pc_q, latched on s1_fire_i -> s2_ftb_*_q)
      logic [4:0]  s1_ftb_set;
      logic [25:0] s1_ftb_tag;
      logic        s1_ftb_hit0;
      logic        s1_ftb_hit1;
      logic        s1_ftb_hit_comb;
      logic [1:0]  s1_ftb_off_comb;
      logic        s1_ftb_rvc_comb;
      logic [2:0]  s1_ftb_type_comb;
      logic [30:0] s1_ftb_tgt_comb;

      logic        s2_hit_q;
      logic [1:0]  s2_off_q;
      logic        s2_rvc_q;
      logic [2:0]  s2_type_q;
      logic [30:0] s2_tgt_q;

      // Bijective XOR-folded set index avoiding pc[7:6] <-> RVC +1/+2 return-offset collisions!
      assign s1_ftb_set  = s1_pc_i[4:0] ^ {s1_pc_i[7:5], s1_pc_i[9:8]};
      assign s1_ftb_tag  = s1_pc_i[30:5];
      assign s1_ftb_hit0 = ftb_valid0_q[s1_ftb_set] && (ftb_tag0_q[s1_ftb_set] == s1_ftb_tag);
      assign s1_ftb_hit1 = ftb_valid1_q[s1_ftb_set] && (ftb_tag1_q[s1_ftb_set] == s1_ftb_tag);

      always_comb begin
        s1_ftb_hit_comb = s1_ftb_hit0 || s1_ftb_hit1;
        if (s1_ftb_hit0) begin
          s1_ftb_off_comb   = ftb_off0_q[s1_ftb_set];
          s1_ftb_rvc_comb   = ftb_rvc0_q[s1_ftb_set];
          s1_ftb_type_comb  = ftb_type0_q[s1_ftb_set];
          s1_ftb_tgt_comb   = ftb_tgt0_q[s1_ftb_set];
        end else if (s1_ftb_hit1) begin
          s1_ftb_off_comb   = ftb_off1_q[s1_ftb_set];
          s1_ftb_rvc_comb   = ftb_rvc1_q[s1_ftb_set];
          s1_ftb_type_comb  = ftb_type1_q[s1_ftb_set];
          s1_ftb_tgt_comb   = ftb_tgt1_q[s1_ftb_set];
        end else begin
          s1_ftb_off_comb   = 2'd0;
          s1_ftb_rvc_comb   = 1'b0;
          s1_ftb_type_comb  = CFI_NONE;
          s1_ftb_tgt_comb   = 31'd0;
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s2_hit_q <= 1'b0;
        end else if (s1_fire_i) begin
          s2_hit_q <= s1_ftb_hit_comb;
        end
      end

      // s2 FTB payload flops omit async reset (gated by s2_hit_q -> dfxtp!)
      always_ff @(posedge clk_i) begin
        if (s1_fire_i) begin
          s2_off_q  <= s1_ftb_off_comb;
          s2_rvc_q  <= s1_ftb_rvc_comb;
          s2_type_q <= s1_ftb_type_comb;
          s2_tgt_q  <= s1_ftb_tgt_comb;
        end
      end

      assign s2_hit_o        = s2_hit_q;
      assign s2_cfi_offset_o = s2_off_q;
      assign s2_cfi_is_rvc_o = s2_rvc_q;
      assign s2_cfi_type_o   = s2_type_q;
      assign s2_target_o     = s2_tgt_q;
      assign s2_taken_o      = 1'b0;

      logic unused_s2_pc_ok;
      assign unused_s2_pc_ok = &{1'b0, s2_pc_i};

      // Commit training for FTB
      logic [4:0]  tr_set;
      logic [25:0] tr_tag;
      logic        tr_hit0;
      logic        tr_hit1;
      logic        tr_alloc_w;

      assign tr_set     = train_i.start_pc[4:0] ^ {train_i.start_pc[7:5], train_i.start_pc[9:8]};
      assign tr_tag     = train_i.start_pc[30:5];
      assign tr_hit0    = ftb_valid0_q[tr_set] && (ftb_tag0_q[tr_set] == tr_tag);
      assign tr_hit1    = ftb_valid1_q[tr_set] && (ftb_tag1_q[tr_set] == tr_tag);
      assign tr_alloc_w = !ftb_valid0_q[tr_set] ? 1'b0 :
                          (!ftb_valid1_q[tr_set] ? 1'b1 : ftb_lru_q[tr_set]);

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ftb_valid0_q <= '0;
          ftb_valid1_q <= '0;
        end else if (tr_poison) begin
          if (tr_hit0) ftb_valid0_q[tr_set] <= 1'b0;
          if (tr_hit1) ftb_valid1_q[tr_set] <= 1'b0;
        end else if (tr_en && !tr_hit0 && !tr_hit1 && train_i.actual_taken) begin
          if (!tr_alloc_w) ftb_valid0_q[tr_set] <= 1'b1;
          else             ftb_valid1_q[tr_set] <= 1'b1;
        end
      end

      always_ff @(posedge clk_i) begin
        if (!tr_poison && tr_en) begin
          if (tr_hit0) begin
            ftb_lru_q[tr_set] <= 1'b1;
            if (train_i.actual_taken) begin
              ftb_off0_q[tr_set]  <= train_i.cfi_offset;
              ftb_rvc0_q[tr_set]  <= train_i.cfi_is_rvc;
              ftb_type0_q[tr_set] <= train_i.cfi_type;
              ftb_tgt0_q[tr_set]  <= train_i.actual_target;
            end
          end else if (tr_hit1) begin
            ftb_lru_q[tr_set] <= 1'b0;
            if (train_i.actual_taken) begin
              ftb_off1_q[tr_set]  <= train_i.cfi_offset;
              ftb_rvc1_q[tr_set]  <= train_i.cfi_is_rvc;
              ftb_type1_q[tr_set] <= train_i.cfi_type;
              ftb_tgt1_q[tr_set]  <= train_i.actual_target;
            end
          end else if (train_i.actual_taken) begin
            ftb_lru_q[tr_set] <= ~tr_alloc_w;
            if (!tr_alloc_w) begin
              ftb_tag0_q[tr_set]  <= tr_tag;
              ftb_off0_q[tr_set]  <= train_i.cfi_offset;
              ftb_rvc0_q[tr_set]  <= train_i.cfi_is_rvc;
              ftb_type0_q[tr_set] <= train_i.cfi_type;
              ftb_tgt0_q[tr_set]  <= train_i.actual_target;
            end else begin
              ftb_tag1_q[tr_set]  <= tr_tag;
              ftb_off1_q[tr_set]  <= train_i.cfi_offset;
              ftb_rvc1_q[tr_set]  <= train_i.cfi_is_rvc;
              ftb_type1_q[tr_set] <= train_i.cfi_type;
              ftb_tgt1_q[tr_set]  <= train_i.actual_target;
            end
          end
        end
      end
    end else begin : gen_no_ftb
      assign s2_hit_o        = 1'b0;
      assign s2_cfi_offset_o = 2'd0;
      assign s2_cfi_is_rvc_o = 1'b0;
      assign s2_cfi_type_o   = CFI_NONE;
      assign s2_target_o     = 31'd0;
      assign s2_taken_o      = 1'b0;
    end
  endgenerate

  logic unused_ok;
  assign unused_ok = &{1'b0, s1_pc_i[30:14], s2_pc_i[30:18], s2_pc_i[17:0],
                       train_i.start_pc[30:18], train_i.mispredicted, train_i.meta};

endmodule
