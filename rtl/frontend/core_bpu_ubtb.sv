// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A (v1.4): s1 16-entry Fully-Associative uBTB
//                             + s2 512-entry Full-64b OpenRAM SRAM-FTB (2 x 2KB, BPU_PROFILE == 1)
//
// SRAM-FTB Packing (2 x sky130_sram_2kbyte_1rw1r_32x512_8, ADDR_W = 9, ZERO aliasing!):
//   Bijective index: idx[8:0] = pc[8:0] ^ pc[17:9], Tag = pc[30:9] (22b -> 100% exact 31b PC match!)
//   FTB_HI (Macro #8): { valid[31], tag[30:9], cfi_offset[8:7], cfi_is_rvc[6], cfi_type[5:3], 3'b000 }
//   FTB_LO (Macro #9): { 1'b0, full_target[30:0] }
//   - 512-cycle MBIST-safe reset-clear FSM zeroes valid bits without 512 valid FFs.
//   - 1-cycle zero-RMW commit write on taken CFI; exact meta[62]-qualified 1-cycle poison on ghost CFI.
//   - ZERO combinational logic between OpenRAM dout1 and s2 capture flops (negedge-launch compliant!).
//   - Strict Port-0-Write / Port-1-Read same-address collision guard (0 OpenRAM violations).
//
// Synthesis compatibility: Verilator 4.028 (-Wall), Yosys 0.38 / sv2v, VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu_ubtb #(
  parameter int BPU_PROFILE = 1
) (
  input  logic             clk_i,
  input  logic             rst_ni,

  // s1 (B0) fast 0-bubble uBTB lookup
  input  logic             s1_fire_i,
  input  logic [30:0]      s1_pc_i,
  output logic             s1_hit_o,
  output logic [1:0]       s1_cfi_offset_o,
  output logic             s1_cfi_is_rvc_o,
  output logic [2:0]       s1_cfi_type_o,
  output logic [30:0]      s1_target_o,
  output logic             s1_taken_o,
  // Fast pre-decoded RAS push/pop & call-delta bypass (breaks uBTB -> u_bpu -> u_ras critical path!)
  output logic             s1_is_call_o,
  output logic             s1_is_ret_o,
  output logic [2:0]       s1_call_delta_o,

  // B0 -> B1 OpenRAM Port 1 SRAM-FTB read launch (aligned with TAGE sram_rd_idx_i on pc_next!)
  input  logic             ftb_rd_en_i,
  input  logic [8:0]       ftb_rd_idx_i,

  // s2 (B1) 512-entry SRAM-FTB lookup outputs (BPU_PROFILE == 1)
  input  logic [30:0]      s2_pc_i,
  output logic             s2_hit_o,
  output logic [1:0]       s2_cfi_offset_o,
  output logic             s2_cfi_is_rvc_o,
  output logic [2:0]       s2_cfi_type_o,
  output logic [30:0]      s2_target_o,
  output logic             s2_taken_o,

  // Commit-time training
  input  bpu_train_t       train_i,

  // Timing-Safe MBIST Sideband (2 x 2KB OpenRAM SRAM-FTB HI/LO, Macros 8..9)
  input  logic             mbist_en_i,
  input  logic             mbist_csb0_i,
  input  logic             mbist_web0_i,
  input  logic [3:0]       mbist_wmask0_i,
  input  logic [8:0]       mbist_addr0_i,
  input  logic [31:0]      mbist_din0_i,
  input  logic             mbist_csb1_i,
  input  logic [8:0]       mbist_addr1_i,
  input  logic             mbist_rd_p1_i,
  output logic [1:0][31:0] mbist_rdata_o
);

  localparam int UBTB_N = 16;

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
  // 2. s2 512-Entry Full-64b OpenRAM SRAM-FTB (2 x 2KB, BPU_PROFILE == 1 only)
  //    Bijective index: pc[8:0] ^ pc[17:9] + 22-bit tag pc[30:9] -> 0% PC aliasing!
  //    FTB_HI (Macro #8): { valid[31], tag[30:9], off[8:7], rvc[6], type[5:3], 3'b000 }
  //    FTB_LO (Macro #9): { 1'b0, full_target[30:0] }
  // ==========================================================================
  generate
    if (BPU_PROFILE != 0) begin : gen_ftb
      // 512-cycle MBIST-safe reset-clear FSM (eliminates 512 valid FFs & clears post-MBIST residue!)
      logic        ftb_clr_active_q;
      logic [8:0]  ftb_clr_addr_q;

      // 2-stage valid tracking aligned with OpenRAM Port-1 negedge-launch + posedge capture flop
      logic        p1_ftb_valid_q;
      logic        s2_ftb_valid_q;

      logic [31:0] ftb_hi_dout0, ftb_hi_dout1;
      logic [31:0] ftb_lo_dout0, ftb_lo_dout1;
      logic [31:0] ftb_hi_mbist_d0_q, ftb_hi_mbist_d1_q;
      logic [31:0] ftb_lo_mbist_d0_q, ftb_lo_mbist_d1_q;

      // Direct capture flops: ZERO combinational logic between OpenRAM dout1 and D (no async reset!)
      logic [31:0] s2_ftb_hi_q;
      logic [31:0] s2_ftb_lo_q;

      // Commit-time Port-0 write control (1-cycle zero-RMW!)
      logic [8:0]  tr_ftb_idx;
      logic [21:0] tr_ftb_tag;
      logic        tr_ftb_alloc;
      logic        tr_ftb_poison;

      logic        p0_hi_csb0, p0_hi_web0;
      logic [3:0]  p0_hi_wmask;
      logic [8:0]  p0_hi_addr;
      logic [31:0] p0_hi_din;

      logic        p0_lo_csb0, p0_lo_web0;
      logic [3:0]  p0_lo_wmask;
      logic [8:0]  p0_lo_addr;
      logic [31:0] p0_lo_din;

      logic        ftb_p0_we;
      logic        ftb_p1_coll;
      logic        ftb_csb1;

      assign tr_ftb_idx    = train_i.start_pc[8:0] ^ train_i.start_pc[17:9];
      assign tr_ftb_tag    = train_i.start_pc[30:9];
      assign tr_ftb_alloc  = tr_en && train_i.actual_taken && !ftb_clr_active_q && !mbist_en_i;
      // Only invalidate on ghost block if S2 FTB actually hit (meta[62]==1 -> zero false wipes!)
      assign tr_ftb_poison = tr_poison && train_i.meta[62] && !ftb_clr_active_q && !mbist_en_i;

      always_comb begin
        p0_hi_csb0  = 1'b1;
        p0_hi_web0  = 1'b1;
        p0_hi_wmask = 4'b0000;
        p0_hi_addr  = tr_ftb_idx;
        p0_hi_din   = 32'd0;

        p0_lo_csb0  = 1'b1;
        p0_lo_web0  = 1'b1;
        p0_lo_wmask = 4'b0000;
        p0_lo_addr  = tr_ftb_idx;
        p0_lo_din   = 32'd0;

        if (ftb_clr_active_q && !mbist_en_i) begin
          p0_hi_csb0  = 1'b0;
          p0_hi_web0  = 1'b0;
          p0_hi_wmask = 4'b1111;
          p0_hi_addr  = ftb_clr_addr_q;
          p0_hi_din   = 32'd0;

          p0_lo_csb0  = 1'b0;
          p0_lo_web0  = 1'b0;
          p0_lo_wmask = 4'b1111;
          p0_lo_addr  = ftb_clr_addr_q;
          p0_lo_din   = 32'd0;
        end else if (tr_ftb_alloc) begin
          p0_hi_csb0  = 1'b0;
          p0_hi_web0  = 1'b0;
          p0_hi_wmask = 4'b1111;
          p0_hi_addr  = tr_ftb_idx;
          p0_hi_din   = {1'b1, tr_ftb_tag, train_i.cfi_offset,
                         train_i.cfi_is_rvc, train_i.cfi_type, 3'b000};

          p0_lo_csb0  = 1'b0;
          p0_lo_web0  = 1'b0;
          p0_lo_wmask = 4'b1111;
          p0_lo_addr  = tr_ftb_idx;
          p0_lo_din   = {1'b0, train_i.actual_target};
        end else if (tr_ftb_poison) begin
          // Clear valid bit [31] in 1 cycle via Byte-3 mask (zero RMW!)
          p0_hi_csb0  = 1'b0;
          p0_hi_web0  = 1'b0;
          p0_hi_wmask = 4'b1000;
          p0_hi_addr  = tr_ftb_idx;
          p0_hi_din   = 32'd0;
        end

        ftb_p0_we   = (!p0_hi_csb0 && !p0_hi_web0) || (!p0_lo_csb0 && !p0_lo_web0);
        ftb_p1_coll = ftb_p0_we && (p0_hi_addr == ftb_rd_idx_i);
        ftb_csb1    = !(ftb_rd_en_i && !ftb_clr_active_q && !mbist_en_i && !ftb_p1_coll);
      end

      // Preserve clean hierarchy names u_ftb_hi_sram / u_ftb_lo_sram for MBIST & Plan C PnR!
      core_sram_1rw1r_wrap #(
        .ADDR_W (9)
      ) u_ftb_hi_sram (
        .clk_i           (clk_i),
        .csb0_i          (p0_hi_csb0),
        .web0_i          (p0_hi_web0),
        .wmask0_i        (p0_hi_wmask),
        .addr0_i         (p0_hi_addr),
        .din0_i          (p0_hi_din),
        .dout0_o         (ftb_hi_dout0),
        .csb1_i          (ftb_csb1),
        .addr1_i         (ftb_rd_idx_i),
        .dout1_o         (ftb_hi_dout1),
        .mbist_en_i      (mbist_en_i),
        .mbist_csb0_i    (mbist_csb0_i),
        .mbist_web0_i    (mbist_web0_i),
        .mbist_wmask0_i  (mbist_wmask0_i),
        .mbist_addr0_i   (mbist_addr0_i),
        .mbist_din0_i    (mbist_din0_i),
        .mbist_csb1_i    (mbist_csb1_i),
        .mbist_addr1_i   (mbist_addr1_i),
        .mbist_dout0_q_o (ftb_hi_mbist_d0_q),
        .mbist_dout1_q_o (ftb_hi_mbist_d1_q)
      );

      core_sram_1rw1r_wrap #(
        .ADDR_W (9)
      ) u_ftb_lo_sram (
        .clk_i           (clk_i),
        .csb0_i          (p0_lo_csb0),
        .web0_i          (p0_lo_web0),
        .wmask0_i        (p0_lo_wmask),
        .addr0_i         (p0_lo_addr),
        .din0_i          (p0_lo_din),
        .dout0_o         (ftb_lo_dout0),
        .csb1_i          (ftb_csb1),
        .addr1_i         (ftb_rd_idx_i),
        .dout1_o         (ftb_lo_dout1),
        .mbist_en_i      (mbist_en_i),
        .mbist_csb0_i    (mbist_csb0_i),
        .mbist_web0_i    (mbist_web0_i),
        .mbist_wmask0_i  (mbist_wmask0_i),
        .mbist_addr0_i   (mbist_addr0_i),
        .mbist_din0_i    (mbist_din0_i),
        .mbist_csb1_i    (mbist_csb1_i),
        .mbist_addr1_i   (mbist_addr1_i),
        .mbist_dout0_q_o (ftb_lo_mbist_d0_q),
        .mbist_dout1_q_o (ftb_lo_mbist_d1_q)
      );

      assign mbist_rdata_o[0] = mbist_rd_p1_i ? ftb_hi_mbist_d1_q : ftb_hi_mbist_d0_q;
      assign mbist_rdata_o[1] = mbist_rd_p1_i ? ftb_lo_mbist_d1_q : ftb_lo_mbist_d0_q;

      // Direct posedge capture flops (ZERO combinational logic before D, no async reset!)
      always_ff @(posedge clk_i) begin
        s2_ftb_hi_q <= ftb_hi_dout1;
        s2_ftb_lo_q <= ftb_lo_dout1;
      end

      // Reset-clear FSM & 2-stage Port-1 valid tracking
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ftb_clr_active_q <= 1'b1;
          ftb_clr_addr_q   <= 9'd0;
          p1_ftb_valid_q   <= 1'b0;
          s2_ftb_valid_q   <= 1'b0;
        end else begin
          if (mbist_en_i) begin
            // Re-arm 512-cycle clear after MBIST (MBIST leaves non-zero test patterns!)
            ftb_clr_active_q <= 1'b1;
            ftb_clr_addr_q   <= 9'd0;
            p1_ftb_valid_q   <= 1'b0;
            s2_ftb_valid_q   <= 1'b0;
          end else if (ftb_clr_active_q) begin
            p1_ftb_valid_q <= 1'b0;
            s2_ftb_valid_q <= 1'b0;
            if (ftb_clr_addr_q == 9'h1FF) begin
              ftb_clr_active_q <= 1'b0;
              ftb_clr_addr_q   <= 9'd0;
            end else begin
              ftb_clr_addr_q <= ftb_clr_addr_q + 9'd1;
            end
          end else begin
            p1_ftb_valid_q <= !ftb_csb1;
            s2_ftb_valid_q <= p1_ftb_valid_q;
          end
        end
      end

      // S2 fast 22-bit exact tag compare directly from 0.0ns capture flops!
      assign s2_hit_o        = s2_ftb_valid_q && s2_ftb_hi_q[31] &&
                               (s2_ftb_hi_q[30:9] == s2_pc_i[30:9]);
      assign s2_cfi_offset_o = s2_ftb_hi_q[8:7];
      assign s2_cfi_is_rvc_o = s2_ftb_hi_q[6];
      assign s2_cfi_type_o   = s2_ftb_hi_q[5:3];
      assign s2_target_o     = s2_ftb_lo_q[30:0];
      assign s2_taken_o      = 1'b0;

      logic unused_ftb_gen_ok;
      assign unused_ftb_gen_ok = &{1'b0, ftb_hi_dout0, ftb_lo_dout0,
                                   s2_ftb_hi_q[2:0], s2_ftb_lo_q[31], s2_pc_i[8:0]};
    end else begin : gen_no_ftb
      assign s2_hit_o        = 1'b0;
      assign s2_cfi_offset_o = 2'd0;
      assign s2_cfi_is_rvc_o = 1'b0;
      assign s2_cfi_type_o   = CFI_NONE;
      assign s2_target_o     = 31'd0;
      assign s2_taken_o      = 1'b0;
      assign mbist_rdata_o   = '0;
    end
  endgenerate

  logic unused_ok;
  assign unused_ok = &{1'b0, s1_pc_i[30:14], s2_pc_i, ftb_rd_en_i, ftb_rd_idx_i,
                       train_i.start_pc[30:18], train_i.mispredicted, train_i.meta,
                       mbist_en_i, mbist_csb0_i, mbist_web0_i, mbist_wmask0_i,
                       mbist_addr0_i, mbist_din0_i, mbist_csb1_i, mbist_addr1_i, mbist_rd_p1_i};

endmodule
