// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A (v1.4): DataTAGE + Mini-MP-SC Conditional Branch Predictor
//   - Base Bimodal : 512 x 2-bit saturating counters (unpacked + genvar -> zero sv2v shifters!)
//   - TAGE T1..T4  : 4 x 512-entry tagged tables, geometric history {6, 16, 44, 128}
//                    100% bitcell packing on 4 x 1KB OpenRAM (2 entries / 32-bit word!):
//                      Halfword [15:0] (slot 0: [15:0], slot 1: [31:16]):
//                        Byte_lo [ 7: 0] = tag[7:0]
//                        Byte_hi [15: 8] = { u[0], ctr[2:0], valid[0], tag[10:8] }
//                    256-cycle MBIST-safe reset-clear FSM replaces 512 tbl_valid_q FFs!
//                    1-cycle zero-RMW alloc & provider writes via byte-lane wmask0;
//                    3-cycle Port-0 RMW FSM (reusing zero-comb capture flop) for u-decay & u-scrub.
//                    ZERO combinational logic between OpenRAM dout0/dout1 and capture flops!
//   - Loop (L)     : 16-entry FA loop predictor with mispredict confidence kill & overflow guard
//   - SC (6-Table) : Early-read 4-way SC_Bias({pc[3:0], tage_pred, weak}) +
//                    Early 5-table parallel CSA: G1(L=4+PHR4) + Mini-MP(32x6b LHT + Blurry6) +
//                    IMLI(8b) + RAS(6b) + pred-lab SC_DataMerged(LoadVal / a0 / Seq-RBias)
//                    + dynamic threshold (ZERO added latency on S2 late path!)
//
// Synthesis compatibility: Verilator 4.028 (-Wall), sv2v + Yosys 0.38, VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu_tage_scl #(
  parameter int BPU_PROFILE = 1
) (
  input  logic             clk_i,
  input  logic             rst_ni,

  // BPU_PROFILE == 0: combinational s1 Base Bimodal read; BPU_PROFILE == 1: S1 LHT pre-read
  input  logic             s1_fire_i,
  input  logic [30:0]      s1_pc_i,
  input  logic [5:0]       s1_blurry_i,
  output logic             s1_base_pred_o,

  // B0 -> B1 OpenRAM Port 1 prediction read launch (9-bit index: [7:0]=row, [8]=halfword slot)
  input  logic             sram_rd_en_i,
  input  logic [3:0][8:0]  sram_rd_idx_i,

  // s2 (B1) TAGE + Loop + SC pre-sum evaluation inputs
  input  logic             s2_valid_i,
  input  logic             s2_is_br_i,
  input  logic [30:0]      s2_pc_i,
  input  logic [3:0][10:0] s2_tage_tag_i,
  input  logic [11:0]      s2_ghr_lo_i,
  input  logic [3:0]       s2_phr_lo_i,
  input  logic [7:0]       s2_imli_i,
  input  logic [5:0]       s2_ras_hash_i,
  input  logic [5:0]       s2_blurry_i,
  input  logic             s2_sc_data_valid_i,
  input  logic             s2_sc_data_half_i,
  input  logic [5:0]       s2_sc_data_idx_i,

  // s2 (B1) outputs (TAGE + Loop)
  output logic             s2_pred_taken_o,
  output logic [2:0]       s2_tage_prov_o,
  output logic [2:0]       s2_tage_prov_ctr_o,
  output logic             s2_tage_prov_pred_o,
  output logic             s2_tage_alt_pred_o,
  output logic             s2_tage_pred_o,
  output logic [3:0]       s2_tage_u_vec_o,
  output logic             s2_loop_use_o,
  output logic             s2_loop_pred_o,

  // s2 -> s3 pipeline control & s3 (B2) SC evaluation outputs
  input  logic             s3_advance_i,
  input  logic             s3_flush_i,
  output logic             s3_sc_flip_o,
  output logic             s3_sc_used_o,
  output logic             s3_sc_pred_o,
  output logic             s3_sc_low_conf_o,

  // Loop speculative counter bulk recovery (trap_flush only, once ROB is drained)
  input  logic             loop_recover_i,

  // Commit-time training + committed architectural indices/tags/histories
  input  bpu_train_t       train_i,
  input  logic [3:0][8:0]  train_tage_idx_i,
  input  logic [3:0][10:0] train_tage_tag_i,
  input  logic [11:0]      arch_ghr_lo_i,
  input  logic [3:0]       arch_phr_lo_i,
  input  logic [7:0]       arch_imli_i,
  input  logic [5:0]       arch_ras_hash_i,
  input  logic [5:0]       arch_blurry_i,

  // Timing-Safe MBIST Sideband (4x 1KB OpenRAM TAGE Tables T1..T4)
  input  logic             mbist_en_i,
  input  logic             mbist_csb0_i,
  input  logic             mbist_web0_i,
  input  logic [3:0]       mbist_wmask0_i,
  input  logic [7:0]       mbist_addr0_i,
  input  logic [31:0]      mbist_din0_i,
  input  logic             mbist_csb1_i,
  input  logic [7:0]       mbist_addr1_i,
  input  logic             mbist_rd_p1_i,
  output logic [3:0][31:0] mbist_rdata_o
);

  // ==========================================================================
  // 1. Base Bimodal Predictor (512 x 2-bit, unpacked -> zero sv2v shifters!)
  // ==========================================================================
  localparam int BASE_N = 512;
  logic [1:0] base_q [0:BASE_N-1];

  logic       tr_br;
  logic [2:0] tr_prov;
  logic       tr_s2_valid;
  logic       tr_s3_valid;

  assign tr_br       = train_i.valid && train_i.cfi_valid && (train_i.cfi_type == CFI_BR);
  assign tr_prov     = train_i.meta[2:0];
  assign tr_s2_valid = train_i.meta[60];
  assign tr_s3_valid = train_i.meta[61];

  logic [8:0] tr_base_idx;
  logic [1:0] tr_base_cur;
  logic [1:0] tr_base_next;
  logic       tr_base_we;

  assign tr_base_idx = train_i.start_pc[8:0];
  assign tr_base_cur = base_q[tr_base_idx];
  assign tr_base_we  = tr_br && ((BPU_PROFILE == 0) || !tr_s2_valid || (tr_prov == 3'd0));

  always_comb begin
    if (train_i.actual_taken) begin
      tr_base_next = (tr_base_cur == 2'd3) ? 2'd3 : (tr_base_cur + 2'd1);
    end else begin
      tr_base_next = (tr_base_cur == 2'd0) ? 2'd0 : (tr_base_cur - 2'd1);
    end
  end

  genvar gb;
  generate
    for (gb = 0; gb < BASE_N; gb = gb + 1) begin : gen_base
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          base_q[gb] <= 2'b01; // Weakly not-taken
        end else if (tr_base_we && (tr_base_idx == gb[8:0])) begin
          base_q[gb] <= tr_base_next;
        end
      end
    end
  endgenerate

  generate
    if (BPU_PROFILE == 0) begin : gen_s1_base_rd
      assign s1_base_pred_o = base_q[s1_pc_i[8:0]][1];
    end else begin : gen_s1_base_tie
      assign s1_base_pred_o = 1'b0;
    end
  endgenerate

  // ==========================================================================
  // 2. Full 4x512 TAGE + Loop + 5-Table SC (BPU_PROFILE == 1 only)
  // ==========================================================================
  generate
    if (BPU_PROFILE != 0) begin : gen_full_tage_scl
      localparam int LOOP_N = 16;
      localparam int SC_N   = 64;

      // Local FSM enum states prefixed ST_RMW_* (VCS global-enum hygiene)
      typedef enum logic [1:0] {
        ST_RMW_IDLE = 2'd0,
        ST_RMW_CAP  = 2'd1,
        ST_RMW_WR   = 2'd2
      } rmw_state_e;

      // ----------------------------------------------------------------------
      // 2A. 4 x 512 x 16-bit Packed TAGE Tables on 4 x 1KB OpenRAM (ADDR_W=8)
      //
      // 16-bit Halfword Layout (slot = idx[8]: 0 = [15:0], 1 = [31:16]):
      //   Byte_lo [ 7: 0] : tag[7:0]
      //   Byte_hi [15: 8] : { u[0], ctr[2:0], valid[0], tag[10:8] }
      // ----------------------------------------------------------------------
      logic        clr_active_q;
      logic [7:0]  clr_addr_q;

      rmw_state_e  rmw_state_q;
      logic [3:0]  rmw_en_q;
      logic        rmw_is_scrub_q;
      logic        rmw_both_q;
      logic [7:0]  rmw_addr_q     [0:3];
      logic [3:0]  rmw_slot_q;

      logic [3:0]  p1_valid_q;
      logic [3:0]  p1_slot_q;
      logic [3:0]  s2_row_valid_q;
      logic [3:0]  s2_slot_q;
      logic [31:0] sram_dout0     [0:3];
      logic [31:0] sram_dout1     [0:3];
      logic [31:0] s2_sram_dout_q [0:3]; // Direct capture flop: ZERO combinational logic!
      logic [31:0] p0_cap_dout_q  [0:3]; // Shared with MBIST collar capture flop (zero comb on dout0!)

      logic [3:0]  p0_csb0;
      logic [3:0]  p0_web0;
      logic [3:0]  p0_we;
      logic [3:0]  p0_wmask       [0:3];
      logic [7:0]  p0_addr        [0:3];
      logic [31:0] p0_din         [0:3];

      logic [3:0]  sram_p1_coll;
      logic [3:0]  sram_csb1;

      // Periodic 1-row / 256-branch useful-bit scrub controller (sweeps all 256 rows = 512 entries)
      logic [7:0]        scrub_br_cnt_q;
      logic              scrub_pend_q;
      logic [7:0]        scrub_row_q;
      logic              do_scrub_rd;

      // use_alt_on_na signed 4-bit counter (-8..+7) + maximal-length period-255 LFSR
      logic signed [3:0] use_alt_q;
      logic [7:0]        alloc_lfsr_q;

      // Commit training decode for TAGE
      logic [2:0]        tr_prov_ctr;
      logic              tr_alt_pred;
      logic              tr_tage_pred;
      logic [3:0]        tr_u_vec;
      logic              tr_loop_use;
      logic              tr_loop_pred;
      logic              tr_prov_pred;
      logic              tr_tage_wrong;
      logic              tr_upd_en;
      logic              tr_sram_upd_en;

      assign tr_prov_ctr    = train_i.meta[5:3];
      assign tr_alt_pred    = train_i.meta[6];
      assign tr_tage_pred   = train_i.meta[7];
      assign tr_u_vec       = train_i.meta[11:8];
      assign tr_loop_use    = train_i.meta[12];
      assign tr_loop_pred   = train_i.meta[13];
      assign tr_prov_pred   = tr_prov_ctr[2];
      assign tr_upd_en      = tr_br && tr_s2_valid;
      assign tr_sram_upd_en = tr_upd_en && !clr_active_q && !mbist_en_i;
      assign tr_tage_wrong  = (tr_tage_pred != train_i.actual_taken);
      assign do_scrub_rd    = !clr_active_q && !mbist_en_i && (rmw_state_q == ST_RMW_IDLE) &&
                              scrub_pend_q && !tr_sram_upd_en;

      // Pre-compute table-level provider/alloc/decay selects cleanly
      logic [3:0] tr_prov_sel;
      logic [3:0] tr_alloc_sel;
      logic [3:0] tr_decay_sel;
      logic [2:0] tr_ctr_next;
      logic       tr_u_we;
      logic       tr_u_next;
      logic [2:0] tr_alloc_ctr;
      logic       tr_need_alloc;

      always_comb begin
        tr_prov_sel   = 4'b0000;
        tr_alloc_sel  = 4'b0000;
        tr_decay_sel  = 4'b0000;
        tr_alloc_ctr  = train_i.actual_taken ? 3'd4 : 3'd3;

        if (train_i.actual_taken) begin
          tr_ctr_next = (tr_prov_ctr == 3'd7) ? 3'd7 : (tr_prov_ctr + 3'd1);
        end else begin
          tr_ctr_next = (tr_prov_ctr == 3'd0) ? 3'd0 : (tr_prov_ctr - 3'd1);
        end
        tr_u_we   = (tr_prov_pred != tr_alt_pred);
        tr_u_next = (tr_prov_pred == train_i.actual_taken) ? 1'b1 : 1'b0;

        // Skip redundant allocation when weak_na overrode a correct provider
        tr_need_alloc = tr_tage_wrong && ((tr_prov == 3'd0) || (tr_prov_pred != train_i.actual_taken));

        if (tr_sram_upd_en) begin
          if (tr_prov != 3'd0) begin
            tr_prov_sel[tr_prov[1:0] - 2'd1] = 1'b1;
          end

          if (tr_need_alloc && (tr_prov < 3'd4)) begin
            logic       any_free;
            logic [1:0] first_free;
            logic [1:0] second_free;
            logic       has_second;
            logic [1:0] pick_tbl;
            any_free    = 1'b0;
            first_free  = 2'd0;
            second_free = 2'd0;
            has_second  = 1'b0;
            for (int k = 0; k < 4; k = k + 1) begin
              if ((k[2:0] >= tr_prov) && !tr_u_vec[k]) begin
                if (!any_free) begin
                  any_free   = 1'b1;
                  first_free = k[1:0];
                end else if (!has_second) begin
                  has_second  = 1'b1;
                  second_free = k[1:0];
                end
              end
            end
            if (any_free) begin
              pick_tbl               = (has_second && (alloc_lfsr_q[1:0] == 2'b00)) ?
                                       second_free : first_free;
              tr_alloc_sel[pick_tbl] = 1'b1;
            end else begin
              for (int k = 0; k < 4; k = k + 1) begin
                if (k[2:0] >= tr_prov) tr_decay_sel[k] = 1'b1;
              end
            end
          end
        end
      end

      // Generate 4 independent OpenRAM-backed 512x16b TAGE tables T1..T4
      // Preserve exact hierarchy path gen_full_tage_scl.gen_tage_sram[gt].u_tage_sram for MBIST TB!
      genvar gt;
      for (gt = 0; gt < 4; gt = gt + 1) begin : gen_tage_sram
        logic [8:0]  rd_idx_t;
        logic [8:0]  tr_idx_t;
        logic [10:0] tr_tag_t;
        logic [15:0] alloc_hw;
        logic [7:0]  prov_hi_byte;
        logic        prov_new_u;
        logic        rmw_wr_fire;

        assign rd_idx_t     = sram_rd_idx_i[gt];
        assign tr_idx_t     = train_tage_idx_i[gt];
        assign tr_tag_t     = train_tage_tag_i[gt];
        assign prov_new_u   = tr_u_we ? tr_u_next : tr_u_vec[gt];
        assign alloc_hw     = {1'b0, tr_alloc_ctr, 1'b1, tr_tag_t[10:8], tr_tag_t[7:0]};
        assign prov_hi_byte = {prov_new_u, tr_ctr_next, 1'b1, tr_tag_t[10:8]};
        assign rmw_wr_fire  = !clr_active_q && !mbist_en_i && (rmw_state_q == ST_RMW_WR) &&
                              rmw_en_q[gt] && !(rmw_is_scrub_q && tr_sram_upd_en);

        always_comb begin
          p0_csb0[gt]  = 1'b1;
          p0_web0[gt]  = 1'b1;
          p0_wmask[gt] = 4'b0000;
          p0_addr[gt]  = tr_idx_t[7:0];
          p0_din[gt]   = 32'd0;

          if (clr_active_q && !mbist_en_i) begin
            // 256-cycle reset/post-MBIST clear: zeroes valid bit in both halfwords!
            p0_csb0[gt]  = 1'b0;
            p0_web0[gt]  = 1'b0;
            p0_wmask[gt] = 4'b1111;
            p0_addr[gt]  = clr_addr_q;
            p0_din[gt]   = 32'd0;
          end else if (tr_alloc_sel[gt]) begin
            // 1-cycle zero-RMW allocate (writes only target halfword via 2-byte wmask0!)
            p0_csb0[gt]  = 1'b0;
            p0_web0[gt]  = 1'b0;
            p0_wmask[gt] = tr_idx_t[8] ? 4'b1100 : 4'b0011;
            p0_addr[gt]  = tr_idx_t[7:0];
            p0_din[gt]   = {alloc_hw, alloc_hw};
          end else if (tr_prov_sel[gt]) begin
            // 1-cycle zero-RMW provider update (writes only target Byte_hi via 1-byte wmask0!)
            p0_csb0[gt]  = 1'b0;
            p0_web0[gt]  = 1'b0;
            p0_wmask[gt] = tr_idx_t[8] ? 4'b1000 : 4'b0010;
            p0_addr[gt]  = tr_idx_t[7:0];
            p0_din[gt]   = {prov_hi_byte, 8'd0, prov_hi_byte, 8'd0};
          end else if (rmw_wr_fire) begin
            // Cycle 2 of 3-cycle RMW: write back captured word with u-bit(s) cleared!
            p0_csb0[gt]  = 1'b0;
            p0_web0[gt]  = 1'b0;
            p0_wmask[gt] = rmw_both_q ? 4'b1010 : (rmw_slot_q[gt] ? 4'b1000 : 4'b0010);
            p0_addr[gt]  = rmw_addr_q[gt];
            p0_din[gt]   = p0_cap_dout_q[gt] & 32'h7FFF_7FFF;
          end else if ((rmw_state_q == ST_RMW_IDLE) && tr_decay_sel[gt]) begin
            // Cycle 0 of RMW for alloc-fail u-decay: Port-0 read
            p0_csb0[gt]  = 1'b0;
            p0_web0[gt]  = 1'b1;
            p0_addr[gt]  = tr_idx_t[7:0];
          end else if (do_scrub_rd) begin
            // Cycle 0 of RMW for periodic 1-row/256-br u-scrub: Port-0 read
            p0_csb0[gt]  = 1'b0;
            p0_web0[gt]  = 1'b1;
            p0_addr[gt]  = scrub_row_q;
          end

          p0_we[gt] = !p0_csb0[gt] && !p0_web0[gt];
          // CRITICAL OpenRAM contract: compare 8-bit WORD addresses (both slots share 1 word!)
          sram_p1_coll[gt] = p0_we[gt] && (p0_addr[gt] == rd_idx_t[7:0]);
          sram_csb1[gt]    = !(sram_rd_en_i && !clr_active_q && !mbist_en_i && !sram_p1_coll[gt]);
        end

        logic [31:0] sram_mbist_d0_q;
        logic [31:0] sram_mbist_d1_q;

        core_sram_1rw1r_wrap #(
          .ADDR_W (8)
        ) u_tage_sram (
          .clk_i           (clk_i),
          .csb0_i          (p0_csb0[gt]),
          .web0_i          (p0_web0[gt]),
          .wmask0_i        (p0_wmask[gt]),
          .addr0_i         (p0_addr[gt]),
          .din0_i          (p0_din[gt]),
          .dout0_o         (sram_dout0[gt]),
          .csb1_i          (sram_csb1[gt]),
          .addr1_i         (rd_idx_t[7:0]),
          .dout1_o         (sram_dout1[gt]),
          .mbist_en_i      (mbist_en_i),
          .mbist_csb0_i    (mbist_csb0_i),
          .mbist_web0_i    (mbist_web0_i),
          .mbist_wmask0_i  (mbist_wmask0_i),
          .mbist_addr0_i   (mbist_addr0_i),
          .mbist_din0_i    (mbist_din0_i),
          .mbist_csb1_i    (mbist_csb1_i),
          .mbist_addr1_i   (mbist_addr1_i),
          .mbist_dout0_q_o (sram_mbist_d0_q),
          .mbist_dout1_q_o (sram_mbist_d1_q)
        );

        // Reuse zero-comb posedge capture flop inside SRAM wrapper for RMW & MBIST!
        assign p0_cap_dout_q[gt] = sram_mbist_d0_q;
        assign mbist_rdata_o[gt] = mbist_rd_p1_i ? sram_mbist_d1_q : sram_mbist_d0_q;

        // MANDATORY OpenRAM negedge-launch timing contract:
        // Register dout1_o directly with ZERO combinational logic and NO async reset!
        always_ff @(posedge clk_i) begin
          s2_sram_dout_q[gt] <= sram_dout1[gt];
        end

        // 2-stage valid & slot select tracking aligned with OpenRAM Port-1 capture flop
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            p1_valid_q[gt]     <= 1'b0;
            p1_slot_q[gt]      <= 1'b0;
            s2_row_valid_q[gt] <= 1'b0;
            s2_slot_q[gt]      <= 1'b0;
          end else if (clr_active_q || mbist_en_i) begin
            p1_valid_q[gt]     <= 1'b0;
            p1_slot_q[gt]      <= 1'b0;
            s2_row_valid_q[gt] <= p1_valid_q[gt] && !clr_active_q && !mbist_en_i;
            s2_slot_q[gt]      <= p1_slot_q[gt];
          end else begin
            p1_valid_q[gt]     <= !sram_csb1[gt];
            p1_slot_q[gt]      <= rd_idx_t[8];
            s2_row_valid_q[gt] <= p1_valid_q[gt];
            s2_slot_q[gt]      <= p1_slot_q[gt];
          end
        end
      end

      // Reset/post-MBIST 256-cycle SRAM clear FSM + 3-cycle Port-0 RMW FSM + scrub/use_alt/LFSR
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          clr_active_q   <= 1'b1;
          clr_addr_q     <= 8'd0;
          rmw_state_q    <= ST_RMW_IDLE;
          rmw_en_q       <= 4'b0000;
          rmw_is_scrub_q <= 1'b0;
          rmw_both_q     <= 1'b0;
          scrub_br_cnt_q <= 8'd0;
          scrub_pend_q   <= 1'b0;
          scrub_row_q    <= 8'd0;
          use_alt_q      <= 4'sd0;
          alloc_lfsr_q   <= 8'h5A;
          for (int k = 0; k < 4; k = k + 1) begin
            rmw_addr_q[k] <= 8'd0;
          end
          rmw_slot_q     <= 4'b0000;
        end else begin
          // Re-arm 256-cycle SRAM clear whenever MBIST takes over (MBIST leaves non-zero patterns!)
          if (mbist_en_i) begin
            clr_active_q   <= 1'b1;
            clr_addr_q     <= 8'd0;
            rmw_state_q    <= ST_RMW_IDLE;
            rmw_en_q       <= 4'b0000;
            rmw_is_scrub_q <= 1'b0;
          end else if (clr_active_q) begin
            if (clr_addr_q == 8'hFF) begin
              clr_active_q <= 1'b0;
              clr_addr_q   <= 8'd0;
            end else begin
              clr_addr_q   <= clr_addr_q + 8'd1;
            end
            rmw_state_q    <= ST_RMW_IDLE;
            rmw_en_q       <= 4'b0000;
            rmw_is_scrub_q <= 1'b0;
          end else begin
            // 3-cycle Port-0 RMW FSM (for alloc-fail u-decay & periodic u-scrub ONLY)
            case (rmw_state_q)
              ST_RMW_IDLE: begin
                if (tr_sram_upd_en && (tr_decay_sel != 4'b0000)) begin
                  rmw_state_q    <= ST_RMW_CAP;
                  rmw_en_q       <= tr_decay_sel;
                  rmw_is_scrub_q <= 1'b0;
                  rmw_both_q     <= 1'b0;
                  for (int k = 0; k < 4; k = k + 1) begin
                    rmw_addr_q[k] <= train_tage_idx_i[k][7:0];
                    rmw_slot_q[k] <= train_tage_idx_i[k][8];
                  end
                end else if (do_scrub_rd) begin
                  rmw_state_q    <= ST_RMW_CAP;
                  rmw_en_q       <= 4'b1111;
                  rmw_is_scrub_q <= 1'b1;
                  rmw_both_q     <= 1'b1;
                  for (int k = 0; k < 4; k = k + 1) begin
                    rmw_addr_q[k] <= scrub_row_q;
                    rmw_slot_q[k] <= 1'b0;
                  end
                end
              end

              ST_RMW_CAP: begin
                // Abort scrub if a commit train arrives (retry cleanly on next idle cycle!)
                if (rmw_is_scrub_q && tr_sram_upd_en) begin
                  rmw_state_q    <= ST_RMW_IDLE;
                  rmw_en_q       <= 4'b0000;
                  rmw_is_scrub_q <= 1'b0;
                end else begin
                  // Cancel any per-table decay whose row was freshly written during RMW_CAP!
                  for (int k = 0; k < 4; k = k + 1) begin
                    if ((tr_alloc_sel[k] || tr_prov_sel[k]) &&
                        (train_tage_idx_i[k][7:0] == rmw_addr_q[k])) begin
                      rmw_en_q[k] <= 1'b0;
                    end
                  end
                  rmw_state_q <= ST_RMW_WR;
                end
              end

              ST_RMW_WR: begin
                if (rmw_is_scrub_q && !tr_sram_upd_en) begin
                  scrub_pend_q <= 1'b0;
                  scrub_row_q  <= scrub_row_q + 8'd1;
                end
                rmw_state_q    <= ST_RMW_IDLE;
                rmw_en_q       <= 4'b0000;
                rmw_is_scrub_q <= 1'b0;
              end

              default: begin
                rmw_state_q    <= ST_RMW_IDLE;
                rmw_en_q       <= 4'b0000;
                rmw_is_scrub_q <= 1'b0;
              end
            endcase
          end

          // Global TAGE use_alt_q (guarded by !u!), maximal-length LFSR (period 255), scrub counter
          if (tr_sram_upd_en) begin
            if ((tr_prov != 3'd0) && !tr_u_vec[tr_prov[1:0] - 2'd1] &&
                ((tr_prov_ctr == 3'd3) || (tr_prov_ctr == 3'd4)) &&
                (tr_prov_pred != tr_alt_pred)) begin
              if (tr_alt_pred == train_i.actual_taken) begin
                if (use_alt_q != 4'sd7) use_alt_q <= use_alt_q + 4'sd1;
              end else begin
                if (use_alt_q != -4'sd8) use_alt_q <= use_alt_q - 4'sd1;
              end
            end
            if (tr_need_alloc) begin
              // Primitive polynomial x^8 + x^6 + x^5 + x^4 + 1 (XNOR taps 7,5,4,3 -> period 255!)
              alloc_lfsr_q <= {alloc_lfsr_q[6:0],
                               ~(alloc_lfsr_q[7] ^ alloc_lfsr_q[5] ^ alloc_lfsr_q[4] ^ alloc_lfsr_q[3])};
            end
            scrub_br_cnt_q <= scrub_br_cnt_q + 8'd1;
            if (scrub_br_cnt_q == 8'hFF) begin
              scrub_pend_q <= 1'b1;
            end
          end
        end
      end

      // ----------------------------------------------------------------------
      // 2B. s2 (B1) Packed 16-bit TAGE Provider / Alternate Evaluation
      // ----------------------------------------------------------------------
      logic [1:0]  s2_base_ctr;
      logic        s2_base_pred;
      logic [15:0] s2_entry_hw [0:3];
      logic [3:0]  s2_entry_v;
      logic [10:0] s2_rd_tag   [0:3];
      logic [2:0]  s2_rd_ctr   [0:3];
      logic [3:0]  s2_rd_u;
      logic [3:0]  s2_hit;
      logic        s2_weak_na;
      logic        s2_weak_prov;

      assign s2_base_ctr  = base_q[s2_pc_i[8:0]];
      assign s2_base_pred = s2_base_ctr[1];

      always_comb begin
        for (int t = 0; t < 4; t = t + 1) begin
          s2_entry_hw[t] = s2_slot_q[t] ? s2_sram_dout_q[t][31:16] : s2_sram_dout_q[t][15:0];
          s2_entry_v[t]  = s2_row_valid_q[t] && s2_entry_hw[t][11];
          s2_rd_tag[t]   = s2_entry_hw[t][10:0];
          s2_rd_ctr[t]   = s2_entry_hw[t][14:12];
          s2_rd_u[t]     = s2_entry_hw[t][15];
          s2_hit[t]      = s2_entry_v[t] && (s2_rd_tag[t] == s2_tage_tag_i[t]);
        end

        s2_tage_u_vec_o = s2_entry_v & s2_rd_u;

        s2_tage_prov_o     = 3'd0;
        s2_tage_alt_pred_o = s2_base_pred;
        for (int t = 0; t < 4; t = t + 1) begin
          if (s2_hit[t]) begin
            if (s2_tage_prov_o == 3'd0) begin
              s2_tage_alt_pred_o = s2_base_pred;
            end else begin
              s2_tage_alt_pred_o = s2_rd_ctr[s2_tage_prov_o[1:0] - 2'd1][2];
            end
            s2_tage_prov_o = t[2:0] + 3'd1;
          end
        end

        s2_weak_na = 1'b0;
        if (s2_tage_prov_o == 3'd0) begin
          s2_tage_prov_pred_o = s2_base_pred;
          s2_tage_prov_ctr_o  = {s2_base_ctr, 1'b1};
          s2_tage_pred_o      = s2_base_pred;
          s2_weak_prov        = (s2_base_ctr == 2'd1) || (s2_base_ctr == 2'd2);
        end else begin
          logic [1:0] pi;
          pi                  = s2_tage_prov_o[1:0] - 2'd1;
          s2_tage_prov_pred_o = s2_rd_ctr[pi][2];
          s2_tage_prov_ctr_o  = s2_rd_ctr[pi];
          s2_weak_prov        = (s2_rd_ctr[pi] == 3'd3) || (s2_rd_ctr[pi] == 3'd4);
          s2_weak_na          = s2_weak_prov && !s2_rd_u[pi] && !use_alt_q[3];
          s2_tage_pred_o      = s2_weak_na ? s2_tage_alt_pred_o : s2_rd_ctr[pi][2];
        end
      end

      // ----------------------------------------------------------------------
      // 2C. 16-Entry Fully-Associative Loop Predictor (L) in s2
      //     Hardened: XOR-folded tag, mispred conf-kill, 1023 overflow guard, >= exit
      // ----------------------------------------------------------------------
      logic [LOOP_N-1:0] loop_valid_q;
      logic [9:0]        loop_tag_q      [0:LOOP_N-1]; // No async reset (dfxtp_2)
      logic [9:0]        loop_spec_cnt_q [0:LOOP_N-1];
      logic [9:0]        loop_arch_cnt_q [0:LOOP_N-1];
      logic [9:0]        loop_trip_cnt_q [0:LOOP_N-1];
      logic [2:0]        loop_conf_q     [0:LOOP_N-1];
      logic [2:0]        loop_age_q      [0:LOOP_N-1];
      logic [LOOP_N-1:0] loop_dir_q;

      logic [9:0]        s2_loop_tag;
      logic [9:0]        tr_loop_tag;
      logic [LOOP_N-1:0] s2_loop_match;
      logic              s2_loop_hit;
      logic [3:0]        s2_loop_hit_idx;

      assign s2_loop_tag = s2_pc_i[9:0] ^ s2_pc_i[19:10];
      assign tr_loop_tag = train_i.start_pc[9:0] ^ train_i.start_pc[19:10];

      // Balanced 1-hot AND-OR CAM readout
      always_comb begin
        logic [2:0] conf_g [0:3];
        logic [9:0] trip_g [0:3];
        logic [9:0] spec_g [0:3];
        logic [3:0] dir_g;
        logic [2:0] s2_loop_conf;
        logic [9:0] s2_loop_trip;
        logic [9:0] s2_loop_spec;
        logic       s2_loop_dir;

        for (int i = 0; i < LOOP_N; i = i + 1) begin
          s2_loop_match[i] = loop_valid_q[i] && (loop_tag_q[i] == s2_loop_tag);
        end

        s2_loop_hit        = |s2_loop_match;
        s2_loop_hit_idx[0] = |(s2_loop_match & 16'hAAAA);
        s2_loop_hit_idx[1] = |(s2_loop_match & 16'hCCCC);
        s2_loop_hit_idx[2] = |(s2_loop_match & 16'hF0F0);
        s2_loop_hit_idx[3] = |(s2_loop_match & 16'hFF00);

        for (int g = 0; g < 4; g = g + 1) begin
          conf_g[g] = ({3{s2_loop_match[g*4+0]}}  & loop_conf_q[g*4+0])     |
                      ({3{s2_loop_match[g*4+1]}}  & loop_conf_q[g*4+1])     |
                      ({3{s2_loop_match[g*4+2]}}  & loop_conf_q[g*4+2])     |
                      ({3{s2_loop_match[g*4+3]}}  & loop_conf_q[g*4+3]);
          trip_g[g] = ({10{s2_loop_match[g*4+0]}} & loop_trip_cnt_q[g*4+0]) |
                      ({10{s2_loop_match[g*4+1]}} & loop_trip_cnt_q[g*4+1]) |
                      ({10{s2_loop_match[g*4+2]}} & loop_trip_cnt_q[g*4+2]) |
                      ({10{s2_loop_match[g*4+3]}} & loop_trip_cnt_q[g*4+3]);
          spec_g[g] = ({10{s2_loop_match[g*4+0]}} & loop_spec_cnt_q[g*4+0]) |
                      ({10{s2_loop_match[g*4+1]}} & loop_spec_cnt_q[g*4+1]) |
                      ({10{s2_loop_match[g*4+2]}} & loop_spec_cnt_q[g*4+2]) |
                      ({10{s2_loop_match[g*4+3]}} & loop_spec_cnt_q[g*4+3]);
          dir_g[g]  = (s2_loop_match[g*4+0] & loop_dir_q[g*4+0]) |
                      (s2_loop_match[g*4+1] & loop_dir_q[g*4+1]) |
                      (s2_loop_match[g*4+2] & loop_dir_q[g*4+2]) |
                      (s2_loop_match[g*4+3] & loop_dir_q[g*4+3]);
        end

        s2_loop_conf   = (conf_g[0] | conf_g[1]) | (conf_g[2] | conf_g[3]);
        s2_loop_trip   = (trip_g[0] | trip_g[1]) | (trip_g[2] | trip_g[3]);
        s2_loop_spec   = (spec_g[0] | spec_g[1]) | (spec_g[2] | spec_g[3]);
        s2_loop_dir    = |dir_g;

        s2_loop_use_o  = s2_loop_hit && (s2_loop_conf >= 3'd4) && (s2_loop_trip >= 10'd4);
        s2_loop_pred_o = s2_loop_use_o
                         ? ((s2_loop_spec >= s2_loop_trip) ? ~s2_loop_dir : s2_loop_dir)
                         : s2_tage_pred_o;
        s2_pred_taken_o = s2_loop_use_o ? s2_loop_pred_o : s2_tage_pred_o;
      end

      // Commit-time Loop CAM lookup & victim selection
      logic [LOOP_N-1:0] tr_loop_match;
      logic              tr_loop_hit;
      logic [3:0]        tr_loop_hit_idx;
      logic              tr_loop_has_vic;
      logic [3:0]        tr_loop_vic_idx;
      logic              tr_loop_alloc;
      logic              tr_loop_age_dec;

      always_comb begin
        tr_loop_has_vic = 1'b0;
        tr_loop_vic_idx = 4'd0;

        for (int i = 0; i < LOOP_N; i = i + 1) begin
          tr_loop_match[i] = loop_valid_q[i] && (loop_tag_q[i] == tr_loop_tag);
          if (!loop_valid_q[i] && !tr_loop_has_vic) begin
            tr_loop_has_vic = 1'b1;
            tr_loop_vic_idx = i[3:0];
          end
        end

        tr_loop_hit        = |tr_loop_match;
        tr_loop_hit_idx[0] = |(tr_loop_match & 16'hAAAA);
        tr_loop_hit_idx[1] = |(tr_loop_match & 16'hCCCC);
        tr_loop_hit_idx[2] = |(tr_loop_match & 16'hF0F0);
        tr_loop_hit_idx[3] = |(tr_loop_match & 16'hFF00);

        if (!tr_loop_has_vic) begin
          for (int i = 0; i < LOOP_N; i = i + 1) begin
            if ((loop_age_q[i] == 3'd0) && !tr_loop_has_vic) begin
              tr_loop_has_vic = 1'b1;
              tr_loop_vic_idx = i[3:0];
            end
          end
        end
        tr_loop_alloc   = tr_upd_en && !tr_loop_hit && tr_tage_wrong && tr_loop_has_vic;
        tr_loop_age_dec = tr_upd_en && !tr_loop_hit && tr_tage_wrong && !tr_loop_has_vic;
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          loop_valid_q <= '0;
        end else if (tr_loop_alloc) begin
          loop_valid_q[tr_loop_vic_idx] <= 1'b1;
        end
      end

      genvar gl;
      for (gl = 0; gl < LOOP_N; gl = gl + 1) begin : gen_loop_slot
        logic       is_tr_hit;
        logic       is_tr_alloc;
        logic       is_s2_hit;
        logic [9:0] arch_n;
        logic [9:0] trip_n;
        logic [2:0] conf_n;
        logic [2:0] age_n;
        logic       dir_n;
        logic       retrain_sync;

        assign is_tr_hit   = tr_upd_en && tr_loop_hit && (tr_loop_hit_idx == gl[3:0]);
        assign is_tr_alloc = tr_loop_alloc && (tr_loop_vic_idx == gl[3:0]);
        assign is_s2_hit   = s2_valid_i && s2_is_br_i && s2_loop_hit && (s2_loop_hit_idx == gl[3:0]);

        always_comb begin
          arch_n       = loop_arch_cnt_q[gl];
          trip_n       = loop_trip_cnt_q[gl];
          conf_n       = loop_conf_q[gl];
          age_n        = loop_age_q[gl];
          dir_n        = loop_dir_q[gl];
          retrain_sync = 1'b0;

          if (is_tr_hit) begin
            if (train_i.actual_taken == loop_dir_q[gl]) begin
              if (loop_arch_cnt_q[gl] == 10'd1023) begin
                // >1023-iter overflow guard: invalidate trip/conf cleanly (prevents 1023 lockup!)
                arch_n       = 10'd1023;
                trip_n       = 10'd0;
                conf_n       = 3'd0;
                retrain_sync = 1'b1;
              end else begin
                arch_n = loop_arch_cnt_q[gl] + 10'd1;
                if ((loop_trip_cnt_q[gl] != 10'd0) &&
                    (loop_arch_cnt_q[gl] >= loop_trip_cnt_q[gl])) begin
                  conf_n       = 3'd0;
                  trip_n       = 10'd0;
                  retrain_sync = 1'b1;
                end
              end
            end else begin
              if ((loop_arch_cnt_q[gl] == 10'd0) && (loop_conf_q[gl] == 3'd0) &&
                  (loop_trip_cnt_q[gl] == 10'd0)) begin
                dir_n        = train_i.actual_taken;
                arch_n       = 10'd1;
                retrain_sync = 1'b1;
              end else begin
                if ((loop_trip_cnt_q[gl] == 10'd0) && (loop_arch_cnt_q[gl] >= 10'd4) &&
                    (loop_arch_cnt_q[gl] < 10'd1023)) begin
                  trip_n = loop_arch_cnt_q[gl];
                  conf_n = 3'd1;
                  age_n  = 3'd7;
                end else if ((loop_arch_cnt_q[gl] == loop_trip_cnt_q[gl]) &&
                             (loop_trip_cnt_q[gl] >= 10'd4)) begin
                  conf_n = (loop_conf_q[gl] == 3'd7) ? 3'd7 : (loop_conf_q[gl] + 3'd1);
                  age_n  = 3'd7;
                end else begin
                  trip_n = ((loop_arch_cnt_q[gl] >= 10'd4) && (loop_arch_cnt_q[gl] < 10'd1023))
                           ? loop_arch_cnt_q[gl] : 10'd0;
                  conf_n = 3'd0;
                  age_n  = (loop_age_q[gl] == 3'd0) ? 3'd0 : (loop_age_q[gl] - 3'd1);
                end
                arch_n = 10'd0;
                if (conf_n <= 3'd4) retrain_sync = 1'b1;
              end
            end
            // CRITICAL Death-Spiral Breaker: if Loop override mispredicted, drop conf & resync!
            if (tr_loop_use && (tr_loop_pred != train_i.actual_taken)) begin
              conf_n       = 3'd0;
              retrain_sync = 1'b1;
            end
          end else if (is_tr_alloc) begin
            arch_n       = 10'd0;
            trip_n       = 10'd0;
            conf_n       = 3'd0;
            age_n        = 3'd7;
            dir_n        = ~train_i.actual_taken;
            retrain_sync = 1'b1;
          end else if (tr_loop_age_dec) begin
            age_n = (loop_age_q[gl] == 3'd0) ? 3'd0 : (loop_age_q[gl] - 3'd1);
          end
        end

        always_ff @(posedge clk_i) begin
          loop_arch_cnt_q[gl] <= arch_n;
          loop_trip_cnt_q[gl] <= trip_n;
          loop_conf_q[gl]     <= conf_n;
          loop_age_q[gl]      <= age_n;
          loop_dir_q[gl]      <= dir_n;
          if (is_tr_alloc) begin
            loop_tag_q[gl] <= tr_loop_tag;
          end

          if (loop_recover_i || retrain_sync) begin
            loop_spec_cnt_q[gl] <= arch_n;
          end else if (is_s2_hit) begin
            if (s2_loop_use_o) begin
              if (loop_spec_cnt_q[gl] >= loop_trip_cnt_q[gl]) begin
                loop_spec_cnt_q[gl] <= 10'd0;
              end else begin
                loop_spec_cnt_q[gl] <= loop_spec_cnt_q[gl] + 10'd1;
              end
            end else begin
              loop_spec_cnt_q[gl] <= arch_n;
            end
          end
        end
      end

      // ----------------------------------------------------------------------
      // 2D. Upgraded 6-Table DataSC + Mini-MP Statistical Corrector (SC):
      //     Late 4-Way SC_Bias + Early 5-Table Parallel CSA:
      //       G1(4+PHR4) + Mini-MP(32x6b LHT + Blurry6) + IMLI(8) + RAS(6) + DataMerged(LoadVal/a0/Seq)
      //     (Early 5-table CSA tree completes well inside 2.3ns TAGE tag compare -> 0.0ns S2 cost!)
      // ----------------------------------------------------------------------
      localparam int LHT_N = 32;

      logic [LHT_N-1:0]  lht_valid_q;
      logic [5:0]        lht_q         [0:LHT_N-1];

      logic [SC_N-1:0]   sc_bias_valid_q;
      logic [SC_N-1:0]   sc_g1_valid_q;
      logic [SC_N-1:0]   sc_mp_valid_q;
      logic [SC_N-1:0]   sc_imli_valid_q;
      logic [SC_N-1:0]   sc_ras_valid_q;
      logic [SC_N-1:0]   sc_data_valid_q;

      logic signed [5:0] sc_bias_q [0:SC_N-1];
      logic signed [5:0] sc_g1_q   [0:SC_N-1];
      logic signed [5:0] sc_mp_q   [0:SC_N-1];
      logic signed [5:0] sc_imli_q [0:SC_N-1];
      logic signed [5:0] sc_ras_q  [0:SC_N-1];
      logic signed [5:0] sc_data_q [0:SC_N-1];

      logic [7:0]        sc_thresh_q;
      logic [7:0]        sc_tm1_q;
      logic [4:0]        sc_tc_q;

      // Early S1->S2 pre-read for Mini-MP LHT+Blurry (eliminates 32:1 LHT -> 64:1 SC_MP cascade!)
      logic [5:0]        s1_lhr_val;
      logic [5:0]        s1_sc_mp_idx;
      logic [5:0]        s2_sc_mp_idx_q;

      // Early S2 reads (all driven from 0.0ns FF inputs, parallel to TAGE tag match!)
      logic [5:0]        s2_sc_g1_idx;
      logic [5:0]        s2_sc_imli_idx;
      logic [5:0]        s2_sc_ras_idx;

      logic signed [5:0] s2_sc_b_cand [0:3];
      logic signed [5:0] s2_sc_b_val;
      logic signed [5:0] s2_sc_g1_val;
      logic signed [5:0] s2_sc_mp_val;
      logic signed [5:0] s2_sc_imli_val;
      logic signed [5:0] s2_sc_ras_val;
      logic signed [5:0] s2_sc_data_raw;
      logic signed [5:0] s2_sc_data_val;
      logic signed [6:0] s2_tage_w;

      assign s1_lhr_val     = lht_valid_q[s1_pc_i[4:0]] ? lht_q[s1_pc_i[4:0]] : 6'd0;
      assign s1_sc_mp_idx   = s1_pc_i[5:0] ^ s1_lhr_val ^ s1_blurry_i;

      always_ff @(posedge clk_i) begin
        if (s1_fire_i) begin
          s2_sc_mp_idx_q <= s1_sc_mp_idx;
        end
      end

      assign s2_sc_g1_idx   = s2_pc_i[5:0] ^ {2'b00, s2_ghr_lo_i[3:0]} ^ {s2_phr_lo_i[3:0], 2'b00};
      assign s2_sc_imli_idx = s2_pc_i[5:0] ^ s2_imli_i[5:0] ^ {4'b0000, s2_imli_i[7:6]};
      assign s2_sc_ras_idx  = s2_pc_i[5:0] ^ s2_ras_hash_i;

      always_comb begin
        for (int c = 0; c < 4; c = c + 1) begin
          s2_sc_b_cand[c] = sc_bias_valid_q[{s2_pc_i[3:0], c[1:0]}]
                            ? sc_bias_q[{s2_pc_i[3:0], c[1:0]}] : 6'sd0;
        end
      end

      // Late 4:1 select on {s2_tage_pred_o, s2_weak_prov} (replaces slow 64:1 late mux!)
      assign s2_sc_b_val    = s2_sc_b_cand[{s2_tage_pred_o, s2_weak_prov}];
      assign s2_sc_g1_val   = sc_g1_valid_q[s2_sc_g1_idx]      ? sc_g1_q[s2_sc_g1_idx]      : 6'sd0;
      assign s2_sc_mp_val   = sc_mp_valid_q[s2_sc_mp_idx_q]   ? sc_mp_q[s2_sc_mp_idx_q]   : 6'sd0;
      assign s2_sc_imli_val = sc_imli_valid_q[s2_sc_imli_idx] ? sc_imli_q[s2_sc_imli_idx] : 6'sd0;
      assign s2_sc_ras_val  = sc_ras_valid_q[s2_sc_ras_idx]   ? sc_ras_q[s2_sc_ras_idx]   : 6'sd0;
      assign s2_sc_data_raw = (s2_sc_data_valid_i && sc_data_valid_q[s2_sc_data_idx_i])
                              ? sc_data_q[s2_sc_data_idx_i] : 6'sd0;
      assign s2_sc_data_val = s2_sc_data_half_i
                              ? {s2_sc_data_raw[5], s2_sc_data_raw[5:1]} : s2_sc_data_raw;

      // Exact TAGE logit (scale = 4 for 6 SC tables; fixes weak_na sign inversion!)
      // In ALL cases s2_tage_w[2:0] === 3'b100 (+4), preserving the early +4 CSA fold!
      always_comb begin
        if (s2_tage_prov_o == 3'd0) begin
          s2_tage_w = {{3{~s2_base_ctr[1]}}, s2_base_ctr[0], 3'b100};
        end else if (s2_weak_na) begin
          s2_tage_w = s2_tage_pred_o ? 7'sd4 : -7'sd4;
        end else begin
          s2_tage_w = {{2{~s2_tage_prov_ctr_o[2]}}, s2_tage_prov_ctr_o[1:0], 3'b100};
        end
      end

      // Balanced early 5-table + 4 CSA pre-sum tree -> late 3:2 CSA + 9-bit adder into s3_sc_sum_q!
      logic              s3_sc_en_q;
      logic              s3_is_br_q;
      logic              s3_loop_use_q;
      logic              s3_tage_pred_q;
      logic signed [8:0] s3_sc_sum_q;

      logic signed [6:0] s2_sc_e0;
      logic signed [6:0] s2_sc_e1;
      logic signed [6:0] s2_sc_e2;
      logic [8:0]        s2_ea, s2_eb, s2_ec;
      logic [8:0]        s2_ecsa_s, s2_ecsa_c;
      logic signed [8:0] s2_sc_early_p4;
      logic [8:0]        s2_sc_a, s2_sc_b, s2_sc_c;
      logic [8:0]        s2_csa_s, s2_csa_c;
      logic signed [8:0] s2_sc_sum;

      assign s2_sc_e0       = {{1{s2_sc_g1_val[5]}},   s2_sc_g1_val} +
                              {{1{s2_sc_mp_val[5]}},   s2_sc_mp_val};
      assign s2_sc_e1       = {{1{s2_sc_imli_val[5]}}, s2_sc_imli_val} +
                              {{1{s2_sc_ras_val[5]}},  s2_sc_ras_val};
      assign s2_sc_e2       = {{1{s2_sc_data_val[5]}}, s2_sc_data_val} + 7'sd4;
      assign s2_ea          = {{2{s2_sc_e0[6]}}, s2_sc_e0};
      assign s2_eb          = {{2{s2_sc_e1[6]}}, s2_sc_e1};
      assign s2_ec          = {{2{s2_sc_e2[6]}}, s2_sc_e2};
      assign s2_ecsa_s      = s2_ea ^ s2_eb ^ s2_ec;
      assign s2_ecsa_c      = {((s2_ea[7:0] & s2_eb[7:0]) |
                                (s2_ea[7:0] & s2_ec[7:0]) |
                                (s2_eb[7:0] & s2_ec[7:0])), 1'b0};
      assign s2_sc_early_p4 = s2_ecsa_s + s2_ecsa_c;

      assign s2_sc_a        = s2_sc_early_p4;
      assign s2_sc_b        = {{3{s2_sc_b_val[5]}}, s2_sc_b_val};
      assign s2_sc_c        = {{2{s2_tage_w[6]}}, s2_tage_w[6:3], 3'b000};
      assign s2_csa_s       = s2_sc_a ^ s2_sc_b ^ s2_sc_c;
      assign s2_csa_c       = {((s2_sc_a[7:0] & s2_sc_b[7:0]) |
                                (s2_sc_a[7:0] & s2_sc_c[7:0]) |
                                (s2_sc_b[7:0] & s2_sc_c[7:0])), 1'b0};
      assign s2_sc_sum      = s2_csa_s + s2_csa_c;

      // Latch s3_sc_en_q on ALL valid s2 blocks (fixes fake-0 SC training on cold/NT/evicted branches!),
      // and gate s3_sc_flip_o / s3_sc_used_o cleanly with s3_is_br_q!
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s3_sc_en_q <= 1'b0;
          s3_is_br_q <= 1'b0;
        end else if (s3_flush_i) begin
          s3_sc_en_q <= 1'b0;
          s3_is_br_q <= 1'b0;
        end else if (s3_advance_i) begin
          s3_sc_en_q <= s2_valid_i;
          s3_is_br_q <= s2_valid_i && s2_is_br_i;
        end else begin
          s3_sc_en_q <= 1'b0;
          s3_is_br_q <= 1'b0;
        end
      end

      always_ff @(posedge clk_i) begin
        if (!s3_flush_i && s3_advance_i) begin
          s3_loop_use_q  <= s2_loop_use_o;
          s3_tage_pred_q <= s2_tage_pred_o;
          s3_sc_sum_q    <= s2_sc_sum;
        end
      end

      // 3-level parallel-prefix 8-bit unsigned >= comparator (cuts S3 SC compare to ~0.45ns!)
      function automatic logic cmp8_ge(
        input logic [7:0] a,
        input logic [7:0] b
      );
        logic [7:0] gt0, eq0;
        logic [3:0] gt1, eq1;
        logic [1:0] gt2, eq2;
        gt0 = a & ~b;
        eq0 = ~(a ^ b);
        for (int i = 0; i < 4; i = i + 1) begin
          gt1[i] = gt0[2*i + 1] | (eq0[2*i + 1] & gt0[2*i]);
          eq1[i] = eq0[2*i + 1] & eq0[2*i];
        end
        for (int i = 0; i < 2; i = i + 1) begin
          gt2[i] = gt1[2*i + 1] | (eq1[2*i + 1] & gt1[2*i]);
          eq2[i] = eq1[2*i + 1] & eq1[2*i];
        end
        cmp8_ge = gt2[1] | (eq2[1] & (gt2[0] | eq2[0]));
      endfunction

      // s3 combinational GEHL threshold compare directly from 0.0ns s3_sc_sum_q & sc_thresh_q/sc_tm1_q!
      logic s3_sc_ge_thresh;
      logic s3_sc_dir;

      always_comb begin
        logic ge_pos;
        logic ge_neg;

        ge_pos           = cmp8_ge( s3_sc_sum_q[7:0], sc_thresh_q);
        ge_neg           = cmp8_ge(~s3_sc_sum_q[7:0], sc_tm1_q);
        s3_sc_dir        = ~s3_sc_sum_q[8];
        s3_sc_ge_thresh  = s3_sc_sum_q[8] ? ge_neg : ge_pos;
        s3_sc_pred_o     = s3_sc_en_q ? s3_sc_dir : 1'b0;
        s3_sc_low_conf_o = s3_sc_en_q ? !s3_sc_ge_thresh : 1'b0;
        s3_sc_used_o     = s3_is_br_q && !s3_loop_use_q &&
                           (s3_sc_dir != s3_tage_pred_q) && s3_sc_ge_thresh;
        s3_sc_flip_o     = s3_sc_used_o;
      end

`ifndef SYNTHESIS
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (rst_ni && s3_sc_en_q) begin
          logic ref_dir;
          logic ref_ge;
          ref_dir = ~s3_sc_sum_q[8];
          ref_ge  = s3_sc_sum_q[8] ? (~s3_sc_sum_q[7:0] >= (sc_thresh_q - 8'd1)) :
                                     ( s3_sc_sum_q[7:0] >= sc_thresh_q);
          if ((s3_sc_dir !== ref_dir) || (s3_sc_ge_thresh !== ref_ge) ||
              (sc_tm1_q !== (sc_thresh_q - 8'd1))) begin
            $error("[core_bpu_tage_scl] FATAL: SC cmp8 mismatch! sum=%0d T=%0d tm1=%0d got=(%b,%b) exp=(%b,%b)",
                   s3_sc_sum_q, sc_thresh_q, sc_tm1_q, s3_sc_dir, s3_sc_ge_thresh, ref_dir, ref_ge);
            $fatal(1);
          end
        end
      end
`endif

      // Commit-time 6-table SC (incl. Mini-MP LHT + DataMerged) & dynamic threshold training
      logic              tr_weak_prov;
      logic [4:0]        tr_lht_idx;
      logic [5:0]        tr_lht_cur;
      logic [5:0]        tr_lht_next;
      logic [5:0]        tr_sc_b_idx;
      logic [5:0]        tr_sc_g1_idx;
      logic [5:0]        tr_sc_mp_idx;
      logic [5:0]        tr_sc_imli_idx;
      logic [5:0]        tr_sc_ras_idx;
      logic              tr_sc_data_valid;
      logic [5:0]        tr_sc_data_idx;
      logic              tr_sc_pred;
      logic              tr_sc_low_conf;
      logic              tr_sc_en;
      logic              tr_sc_tbl_we;
      logic              tr_sc_data_we;

      logic signed [5:0] tr_sc_b_cur;
      logic signed [5:0] tr_sc_g1_cur;
      logic signed [5:0] tr_sc_mp_cur;
      logic signed [5:0] tr_sc_imli_cur;
      logic signed [5:0] tr_sc_ras_cur;
      logic signed [5:0] tr_sc_data_cur;

      logic signed [5:0] tr_sc_b_next;
      logic signed [5:0] tr_sc_g1_next;
      logic signed [5:0] tr_sc_mp_next;
      logic signed [5:0] tr_sc_imli_next;
      logic signed [5:0] tr_sc_ras_next;
      logic signed [5:0] tr_sc_data_next;

      assign tr_weak_prov     = (tr_prov == 3'd0)
                                ? ((tr_prov_ctr == 3'b011) || (tr_prov_ctr == 3'b101))
                                : ((tr_prov_ctr == 3'd3)   || (tr_prov_ctr == 3'd4));
      assign tr_lht_idx       = train_i.start_pc[4:0];
      assign tr_lht_cur       = lht_valid_q[tr_lht_idx] ? lht_q[tr_lht_idx] : 6'd0;
      assign tr_lht_next      = {tr_lht_cur[4:0], train_i.actual_taken};

      assign tr_sc_pred       = train_i.meta[15];
      assign tr_sc_low_conf   = train_i.meta[16];
      assign tr_sc_data_valid = train_i.meta[63];
      assign tr_sc_data_idx   = {train_i.meta[23:19], train_i.meta[14]};
      assign tr_sc_en         = tr_br && tr_s3_valid;
      assign tr_sc_tbl_we     = tr_sc_en && ((tr_sc_pred != train_i.actual_taken) || tr_sc_low_conf);
      assign tr_sc_data_we    = tr_sc_tbl_we && tr_sc_data_valid;

      assign tr_sc_b_idx      = {train_i.start_pc[3:0], tr_tage_pred, tr_weak_prov};
      assign tr_sc_g1_idx     = train_i.start_pc[5:0] ^ {2'b00, arch_ghr_lo_i[3:0]} ^ {arch_phr_lo_i[3:0], 2'b00};
      assign tr_sc_mp_idx     = train_i.start_pc[5:0] ^ tr_lht_cur ^ arch_blurry_i;
      assign tr_sc_imli_idx   = train_i.start_pc[5:0] ^ arch_imli_i[5:0] ^ {4'b0000, arch_imli_i[7:6]};
      assign tr_sc_ras_idx    = train_i.start_pc[5:0] ^ arch_ras_hash_i;

      function automatic logic signed [5:0] sat6_upd(
        input logic signed [5:0] cur_v,
        input logic              inc_i
      );
        if (inc_i) begin
          sat6_upd = (cur_v == 6'sd31) ? 6'sd31 : (cur_v + 6'sd1);
        end else begin
          sat6_upd = (cur_v == -6'sd32) ? -6'sd32 : (cur_v - 6'sd1);
        end
      endfunction

      assign tr_sc_b_cur     = sc_bias_valid_q[tr_sc_b_idx]    ? sc_bias_q[tr_sc_b_idx]    : 6'sd0;
      assign tr_sc_g1_cur    = sc_g1_valid_q[tr_sc_g1_idx]     ? sc_g1_q[tr_sc_g1_idx]     : 6'sd0;
      assign tr_sc_mp_cur    = sc_mp_valid_q[tr_sc_mp_idx]     ? sc_mp_q[tr_sc_mp_idx]     : 6'sd0;
      assign tr_sc_imli_cur  = sc_imli_valid_q[tr_sc_imli_idx] ? sc_imli_q[tr_sc_imli_idx] : 6'sd0;
      assign tr_sc_ras_cur   = sc_ras_valid_q[tr_sc_ras_idx]   ? sc_ras_q[tr_sc_ras_idx]   : 6'sd0;
      assign tr_sc_data_cur  = sc_data_valid_q[tr_sc_data_idx] ? sc_data_q[tr_sc_data_idx] : 6'sd0;

      assign tr_sc_b_next    = sat6_upd(tr_sc_b_cur,    train_i.actual_taken);
      assign tr_sc_g1_next   = sat6_upd(tr_sc_g1_cur,   train_i.actual_taken);
      assign tr_sc_mp_next   = sat6_upd(tr_sc_mp_cur,   train_i.actual_taken);
      assign tr_sc_imli_next = sat6_upd(tr_sc_imli_cur, train_i.actual_taken);
      assign tr_sc_ras_next  = sat6_upd(tr_sc_ras_cur,  train_i.actual_taken);
      assign tr_sc_data_next = sat6_upd(tr_sc_data_cur, train_i.actual_taken);

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          lht_valid_q     <= '0;
          sc_bias_valid_q <= '0;
          sc_g1_valid_q   <= '0;
          sc_mp_valid_q   <= '0;
          sc_imli_valid_q <= '0;
          sc_ras_valid_q  <= '0;
          sc_data_valid_q <= '0;
        end else begin
          if (tr_br) begin
            lht_valid_q[tr_lht_idx] <= 1'b1;
          end
          if (tr_sc_tbl_we) begin
            sc_bias_valid_q[tr_sc_b_idx]    <= 1'b1;
            sc_g1_valid_q[tr_sc_g1_idx]     <= 1'b1;
            sc_mp_valid_q[tr_sc_mp_idx]     <= 1'b1;
            sc_imli_valid_q[tr_sc_imli_idx] <= 1'b1;
            sc_ras_valid_q[tr_sc_ras_idx]   <= 1'b1;
          end
          if (tr_sc_data_we) begin
            sc_data_valid_q[tr_sc_data_idx] <= 1'b1;
          end
        end
      end

      genvar glh;
      for (glh = 0; glh < LHT_N; glh = glh + 1) begin : gen_lht
        always_ff @(posedge clk_i) begin
          if (tr_br && (tr_lht_idx == glh[4:0])) begin
            lht_q[glh] <= tr_lht_next;
          end
        end
      end

      genvar gs;
      for (gs = 0; gs < SC_N; gs = gs + 1) begin : gen_sc_tbl
        always_ff @(posedge clk_i) begin
          if (tr_sc_tbl_we) begin
            if (tr_sc_b_idx    == gs[5:0]) sc_bias_q[gs] <= tr_sc_b_next;
            if (tr_sc_g1_idx   == gs[5:0]) sc_g1_q[gs]   <= tr_sc_g1_next;
            if (tr_sc_mp_idx   == gs[5:0]) sc_mp_q[gs]   <= tr_sc_mp_next;
            if (tr_sc_imli_idx == gs[5:0]) sc_imli_q[gs] <= tr_sc_imli_next;
            if (tr_sc_ras_idx  == gs[5:0]) sc_ras_q[gs]  <= tr_sc_ras_next;
          end
          if (tr_sc_data_we && (tr_sc_data_idx == gs[5:0])) begin
            sc_data_q[gs] <= tr_sc_data_next;
          end
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          sc_thresh_q <= 8'd28;
          sc_tm1_q    <= 8'd27;
          sc_tc_q     <= 5'd16;
        end else if (tr_sc_en && (tr_sc_pred != tr_tage_pred)) begin
          if (tr_sc_pred == train_i.actual_taken) begin
            if (sc_tc_q != 5'd0) begin
              sc_tc_q <= sc_tc_q - 5'd1;
            end else begin
              if (sc_thresh_q > 8'd14) begin
                sc_thresh_q <= sc_thresh_q - 8'd2;
                sc_tm1_q    <= sc_tm1_q    - 8'd2;
              end
              sc_tc_q <= 5'd16;
            end
          end else begin
            if (sc_tc_q != 5'd31) begin
              sc_tc_q <= sc_tc_q + 5'd1;
            end else begin
              if (sc_thresh_q < 8'd84) begin
                sc_thresh_q <= sc_thresh_q + 8'd2;
                sc_tm1_q    <= sc_tm1_q    + 8'd2;
              end
              sc_tc_q <= 5'd16;
            end
          end
        end
      end

      logic unused_gen_ok;
      assign unused_gen_ok = &{1'b0, s2_tage_w[2:0],
                               sram_dout0[0], sram_dout0[1], sram_dout0[2], sram_dout0[3]};
    end else begin : gen_lite_only
      assign s2_pred_taken_o     = 1'b0;
      assign s2_tage_prov_o      = 3'd0;
      assign s2_tage_prov_ctr_o  = 3'd0;
      assign s2_tage_prov_pred_o = 1'b0;
      assign s2_tage_alt_pred_o  = 1'b0;
      assign s2_tage_pred_o      = 1'b0;
      assign s2_tage_u_vec_o     = 4'd0;
      assign s2_loop_use_o       = 1'b0;
      assign s2_loop_pred_o      = 1'b0;
      assign s3_sc_flip_o        = 1'b0;
      assign s3_sc_used_o        = 1'b0;
      assign s3_sc_pred_o        = 1'b0;
      assign s3_sc_low_conf_o    = 1'b0;
      assign mbist_rdata_o       = '0;
    end
  endgenerate

  logic unused_ok;
  assign unused_ok = &{1'b0, tr_s3_valid, s1_fire_i, s1_pc_i, s1_blurry_i, sram_rd_en_i, sram_rd_idx_i, s2_valid_i, s2_is_br_i,
                       s2_pc_i, s2_tage_tag_i, s2_ghr_lo_i, s2_phr_lo_i, s2_imli_i, s2_ras_hash_i,
                       s2_blurry_i, s2_sc_data_valid_i, s2_sc_data_half_i, s2_sc_data_idx_i,
                       s3_advance_i, s3_flush_i, loop_recover_i,
                       train_i.start_pc[30:20], train_i.cfi_offset, train_i.cfi_is_rvc,
                       train_i.mispredicted, train_i.actual_target, train_i.meta,
                       train_tage_idx_i, train_tage_tag_i, arch_ghr_lo_i, arch_phr_lo_i,
                       arch_imli_i, arch_ras_hash_i, arch_blurry_i,
                       mbist_en_i, mbist_csb0_i, mbist_web0_i, mbist_wmask0_i,
                       mbist_addr0_i, mbist_din0_i, mbist_csb1_i, mbist_addr1_i, mbist_rd_p1_i};

endmodule
