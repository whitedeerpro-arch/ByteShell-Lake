// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: TAGE-SC-L Conditional Branch Predictor
//   - Base Bimodal: 512 x 2-bit saturating counters (unpacked + genvar -> zero sv2v shifters!)
//   - TAGE T1..T4 : 4 x 128-entry tagged tables, geometric history {8, 16, 36, 80}
//                   backed by 4 x core_sram_1rw1r_wrap #(.ADDR_W(8)) (1KB OpenRAM)
//                   Port 1 = prediction read, Port 0 = commit write + 1-row/256-br u-scrub
//                   ZERO combinational logic between SRAM dout1_o and s2 capture flop!
//   - Loop (L)    : 16-entry fully-assoc loop predictor (spec_cnt/arch_cnt/trip_cnt/conf/age/dir)
//   - SC          : 3 x 64 x 6-bit signed GEHL tables (Bias + G1(L=4) + G2(L=12)) + dynamic threshold
//
// Synthesis compatibility: Verilator 4.028 (-Wall), Yosys 0.38 / sv2v, VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu_tage_scl #(
  parameter int BPU_PROFILE = 1
) (
  input  logic             clk_i,
  input  logic             rst_ni,

  // BPU_PROFILE == 0: combinational s1 Base Bimodal read
  input  logic [30:0]      s1_pc_i,
  output logic             s1_base_pred_o,

  // B0 -> B1 OpenRAM Port 1 prediction read launch (driven from next_pc/next_fh)
  input  logic             sram_rd_en_i,
  input  logic [3:0][6:0]  sram_rd_idx_i,

  // s2 (B1) TAGE + Loop evaluation inputs
  input  logic             s2_valid_i,
  input  logic             s2_is_br_i,
  input  logic [30:0]      s2_pc_i,
  input  logic [3:0][9:0]  s2_tage_tag_i,
  input  logic [11:0]      s2_ghr_lo_i,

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

  // Loop speculative counter recovery on br_redir / trap_flush
  input  logic             loop_recover_i,

  // Commit-time training + committed architectural indices/tags/ghr
  input  bpu_train_t       train_i,
  input  logic [3:0][6:0]  train_tage_idx_i,
  input  logic [3:0][9:0]  train_tage_tag_i,
  input  logic [11:0]      arch_ghr_lo_i,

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
  // 2. Full TAGE + Loop + SC (BPU_PROFILE == 1 only)
  // ==========================================================================
  generate
    if (BPU_PROFILE != 0) begin : gen_full_tage_scl
      localparam int LOOP_N = 16;
      localparam int SC_N   = 64;

      // ----------------------------------------------------------------------
      // 2A. 4 Tagged TAGE Tables T1..T4 backed by 4 x 1KB OpenRAM (ADDR_W=8)
      //
      // 32-bit SRAM word byte-lane layout (zero-RMW updates & scrub!):
      //   Byte 0 [ 7: 0] : tag[7:0]
      //   Byte 1 [15: 8] : {1'b1, 5'b0, tag[9:8]}
      //   Byte 2 [23:16] : {5'b0, ctr[2:0]}
      //   Byte 3 [31:24] : {7'b0, u}
      // ----------------------------------------------------------------------
      logic [3:0]   p1_valid_q;
      logic [3:0]   s2_row_valid_q;
      logic [31:0]  sram_dout0     [0:3];
      logic [31:0]  sram_dout1     [0:3];
      logic [31:0]  s2_sram_dout_q [0:3]; // Direct capture flop: ZERO combinational logic!

      // Port 0 commit training & periodic 1-row/256-branch useful-bit scrub
      logic [3:0]   p0_we;
      logic [3:0]   p0_wmask       [0:3];
      logic [6:0]   p0_addr        [0:3];
      logic [31:0]  p0_din         [0:3];
      logic [3:0]   p0_set_valid;

      logic [3:0]   sram_p1_coll;
      logic [3:0]   sram_csb1;

      // Periodic 1-row / 256-branch useful-bit scrub controller
      logic [7:0]        scrub_br_cnt_q;
      logic              scrub_pend_q;
      logic [6:0]        scrub_row_q;
      logic              do_scrub;

      // use_alt_on_na signed 4-bit counter (-8..+7) + allocation LFSR
      logic signed [3:0] use_alt_q;
      logic [7:0]        alloc_lfsr_q;

      // Commit training decode for TAGE
      logic [2:0]        tr_prov_ctr;
      logic              tr_alt_pred;
      logic              tr_tage_pred;
      logic [3:0]        tr_u_vec;
      logic              tr_prov_pred;
      logic              tr_tage_wrong;
      logic              tr_upd_en;

      assign tr_prov_ctr   = train_i.meta[5:3];
      assign tr_alt_pred   = train_i.meta[6];
      assign tr_tage_pred  = train_i.meta[7];
      assign tr_u_vec      = train_i.meta[11:8];
      assign tr_prov_pred  = tr_prov_ctr[2]; // Bit-identical to s2_tage_prov_pred_o (saves 16 FFs in FTQ)
      assign tr_upd_en     = tr_br && tr_s2_valid;
      assign tr_tage_wrong = (tr_tage_pred != train_i.actual_taken);
      assign do_scrub      = scrub_pend_q && !tr_upd_en;

      // Pre-compute table-level provider/alloc/decay selects cleanly (zero packed shifters!)
      logic [3:0] tr_prov_sel;
      logic [3:0] tr_alloc_sel;
      logic [3:0] tr_decay_sel;
      logic [2:0] tr_ctr_next;
      logic       tr_u_we;
      logic       tr_u_next;
      logic [2:0] tr_alloc_ctr;

      always_comb begin
        tr_prov_sel  = 4'b0000;
        tr_alloc_sel = 4'b0000;
        tr_decay_sel = 4'b0000;
        tr_alloc_ctr = train_i.actual_taken ? 3'd4 : 3'd3;

        if (train_i.actual_taken) begin
          tr_ctr_next = (tr_prov_ctr == 3'd7) ? 3'd7 : (tr_prov_ctr + 3'd1);
        end else begin
          tr_ctr_next = (tr_prov_ctr == 3'd0) ? 3'd0 : (tr_prov_ctr - 3'd1);
        end
        tr_u_we   = (tr_prov_pred != tr_alt_pred);
        tr_u_next = (tr_prov_pred == train_i.actual_taken) ? 1'b1 : 1'b0;

        if (tr_upd_en) begin
          if (tr_prov != 3'd0) begin
            tr_prov_sel[tr_prov[1:0] - 2'd1] = 1'b1;
          end

          if (tr_tage_wrong && (tr_prov < 3'd4)) begin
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

      // Generate 4 independent OpenRAM-backed TAGE tables T1..T4
      genvar gt;
      for (gt = 0; gt < 4; gt = gt + 1) begin : gen_tage_sram
        logic [127:0] tbl_valid_q; // 128b 1D valid bitmap -> zero packed shifters!
        logic [6:0]   rd_idx_t;
        logic [6:0]   tr_idx_t;
        logic [9:0]   tr_tag_t;

        assign rd_idx_t = sram_rd_idx_i[gt];
        assign tr_idx_t = train_tage_idx_i[gt];
        assign tr_tag_t = train_tage_tag_i[gt];

        always_comb begin
          p0_we[gt]        = 1'b0;
          p0_set_valid[gt] = 1'b0;
          p0_wmask[gt]     = 4'b0000;
          p0_addr[gt]      = tr_idx_t;
          p0_din[gt]       = 32'd0;

          if (tr_alloc_sel[gt]) begin
            p0_we[gt]        = 1'b1;
            p0_set_valid[gt] = 1'b1;
            p0_addr[gt]      = tr_idx_t;
            p0_wmask[gt]     = 4'b1111;
            p0_din[gt]       = {8'd0, 5'd0, tr_alloc_ctr, 1'b1, 5'd0, tr_tag_t[9:8], tr_tag_t[7:0]};
          end else if (tr_decay_sel[gt]) begin
            p0_we[gt]        = 1'b1;
            p0_addr[gt]      = tr_idx_t;
            p0_wmask[gt]     = 4'b1000;
            p0_din[gt]       = 32'd0;
          end else if (tr_prov_sel[gt]) begin
            p0_we[gt]        = 1'b1;
            p0_addr[gt]      = tr_idx_t;
            p0_wmask[gt]     = {tr_u_we, 1'b1, 2'b00};
            p0_din[gt]       = {7'd0, tr_u_next, 5'd0, tr_ctr_next, 16'd0};
          end else if (do_scrub) begin
            p0_we[gt]        = 1'b1;
            p0_addr[gt]      = scrub_row_q;
            p0_wmask[gt]     = 4'b1000;
            p0_din[gt]       = 32'd0;
          end

          sram_p1_coll[gt] = p0_we[gt] && (p0_addr[gt] == rd_idx_t);
          sram_csb1[gt]    = !(sram_rd_en_i && !sram_p1_coll[gt]);
        end

        logic [31:0]  sram_mbist_d0_q;
        logic [31:0]  sram_mbist_d1_q;

        core_sram_1rw1r_wrap #(
          .ADDR_W (8)
        ) u_tage_sram (
          .clk_i           (clk_i),
          .csb0_i          (!p0_we[gt]),
          .web0_i          (1'b0),
          .wmask0_i        (p0_wmask[gt]),
          .addr0_i         ({1'b0, p0_addr[gt]}),
          .din0_i          (p0_din[gt]),
          .dout0_o         (sram_dout0[gt]),
          .csb1_i          (sram_csb1[gt]),
          .addr1_i         ({1'b0, rd_idx_t}),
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

        // Post-capture-flop MBIST readback port select (full clock-cycle timing budget!)
        assign mbist_rdata_o[gt] = mbist_rd_p1_i ? sram_mbist_d1_q : sram_mbist_d0_q;

        // MANDATORY OpenRAM negedge-launch timing contract:
        // Register dout1_o directly with ZERO combinational logic and NO async reset!
        always_ff @(posedge clk_i) begin
          s2_sram_dout_q[gt] <= sram_dout1[gt];
        end

        // Defer 128:1 tbl_valid_q mux to stage 2 (from registered p1_rd_idx_q):
        // zero extra cycles, zero IPC impact, cuts 4.55ns 3x-mux4_2 chain off sram_rd_idx!
        logic [6:0] p1_rd_idx_q;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            tbl_valid_q        <= '0;
            p1_valid_q[gt]     <= 1'b0;
            p1_rd_idx_q        <= 7'd0;
            s2_row_valid_q[gt] <= 1'b0;
          end else begin
            p1_valid_q[gt]     <= sram_rd_en_i && !sram_p1_coll[gt];
            p1_rd_idx_q        <= rd_idx_t;
            s2_row_valid_q[gt] <= p1_valid_q[gt] && tbl_valid_q[p1_rd_idx_q];
            if (p0_set_valid[gt]) begin
              tbl_valid_q[tr_idx_t] <= 1'b1;
            end
          end
        end
      end

      // Global TAGE scrub counters, use_alt_q, alloc_lfsr_q
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          scrub_br_cnt_q <= 8'd0;
          scrub_pend_q   <= 1'b0;
          scrub_row_q    <= 7'd0;
          use_alt_q      <= 4'sd0;
          alloc_lfsr_q   <= 8'h5A;
        end else begin
          if (tr_upd_en) begin
            if ((tr_prov != 3'd0) && ((tr_prov_ctr == 3'd3) || (tr_prov_ctr == 3'd4)) &&
                (tr_prov_pred != tr_alt_pred)) begin
              if (tr_alt_pred == train_i.actual_taken) begin
                if (use_alt_q != 4'sd7) use_alt_q <= use_alt_q + 4'sd1;
              end else begin
                if (use_alt_q != -4'sd8) use_alt_q <= use_alt_q - 4'sd1;
              end
            end
            if (tr_tage_wrong) begin
              alloc_lfsr_q <= {alloc_lfsr_q[6:0], (alloc_lfsr_q[7] ^ alloc_lfsr_q[5] ^ 1'b1)};
            end
            scrub_br_cnt_q <= scrub_br_cnt_q + 8'd1;
            if (scrub_br_cnt_q == 8'hFF) begin
              scrub_pend_q <= 1'b1;
            end
          end
          if (do_scrub) begin
            scrub_pend_q <= 1'b0;
            scrub_row_q  <= scrub_row_q + 7'd1;
          end
        end
      end

      // ----------------------------------------------------------------------
      // 2B. s2 (B1) TAGE Provider / Alternate Evaluation (pure FF inputs!)
      // ----------------------------------------------------------------------
      logic [1:0] s2_base_ctr;
      logic       s2_base_pred;
      logic [9:0] s2_rd_tag [0:3];
      logic [2:0] s2_rd_ctr [0:3];
      logic [3:0] s2_rd_u;
      logic [3:0] s2_hit;

      assign s2_base_ctr  = base_q[s2_pc_i[8:0]];
      assign s2_base_pred = s2_base_ctr[1];

      always_comb begin
        for (int t = 0; t < 4; t = t + 1) begin
          s2_rd_tag[t] = {s2_sram_dout_q[t][9:8], s2_sram_dout_q[t][7:0]};
          s2_rd_ctr[t] = s2_sram_dout_q[t][18:16];
          s2_rd_u[t]   = s2_sram_dout_q[t][24];
          s2_hit[t]    = s2_row_valid_q[t] && (s2_rd_tag[t] == s2_tage_tag_i[t]);
        end

        s2_tage_u_vec_o = s2_row_valid_q & s2_rd_u;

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

        if (s2_tage_prov_o == 3'd0) begin
          s2_tage_prov_pred_o = s2_base_pred;
          s2_tage_prov_ctr_o  = {s2_base_ctr, 1'b1};
          s2_tage_pred_o      = s2_base_pred;
        end else begin
          logic [1:0] pi;
          logic       weak_na;
          pi                  = s2_tage_prov_o[1:0] - 2'd1;
          s2_tage_prov_pred_o = s2_rd_ctr[pi][2];
          s2_tage_prov_ctr_o  = s2_rd_ctr[pi];
          weak_na             = ((s2_rd_ctr[pi] == 3'd3) || (s2_rd_ctr[pi] == 3'd4)) &&
                                !s2_rd_u[pi] && !use_alt_q[3];
          s2_tage_pred_o      = weak_na ? s2_tage_alt_pred_o : s2_rd_ctr[pi][2];
        end
      end

      // ----------------------------------------------------------------------
      // 2C. 16-Entry Fully-Associative Loop Predictor (L) in s2
      //     Unpacked arrays + genvar per-slot flops -> zero sv2v shifters!
      // ----------------------------------------------------------------------
      logic [LOOP_N-1:0] loop_valid_q;
      logic [9:0]        loop_tag_q      [0:LOOP_N-1]; // No async reset (dfxtp_2)
      logic [9:0]        loop_spec_cnt_q [0:LOOP_N-1];
      logic [9:0]        loop_arch_cnt_q [0:LOOP_N-1];
      logic [9:0]        loop_trip_cnt_q [0:LOOP_N-1];
      logic [2:0]        loop_conf_q     [0:LOOP_N-1];
      logic [2:0]        loop_age_q      [0:LOOP_N-1];
      logic [LOOP_N-1:0] loop_dir_q;

      logic [LOOP_N-1:0] s2_loop_match;
      logic              s2_loop_hit;
      logic [3:0]        s2_loop_hit_idx;

      // Balanced 1-hot AND-OR CAM readout (eliminates 16-step serial loop & 15 dup 10b comparators!)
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
          s2_loop_match[i] = loop_valid_q[i] && (loop_tag_q[i] == s2_pc_i[9:0]);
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
                         ? ((s2_loop_spec == s2_loop_trip) ? ~s2_loop_dir : s2_loop_dir)
                         : s2_tage_pred_o;
        s2_pred_taken_o = s2_loop_use_o ? s2_loop_pred_o : s2_tage_pred_o;
      end

      // Commit-time Loop CAM lookup & victim selection (flat 1-hot match encoder!)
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
          tr_loop_match[i] = loop_valid_q[i] && (loop_tag_q[i] == train_i.start_pc[9:0]);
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
              if (loop_arch_cnt_q[gl] != 10'd1023) arch_n = loop_arch_cnt_q[gl] + 10'd1;
              // Parallel to arch_n adder: (arch_n > trip) iff (arch >= trip) && (trip != 1023)!
              if ((loop_trip_cnt_q[gl] != 10'd0) && (loop_trip_cnt_q[gl] != 10'd1023) &&
                  (loop_arch_cnt_q[gl] >= loop_trip_cnt_q[gl])) begin
                conf_n       = 3'd0;
                trip_n       = 10'd0;
                retrain_sync = 1'b1;
              end
            end else begin
              if ((loop_arch_cnt_q[gl] == 10'd0) && (loop_conf_q[gl] == 3'd0) &&
                  (loop_trip_cnt_q[gl] == 10'd0)) begin
                dir_n        = train_i.actual_taken;
                arch_n       = 10'd1;
                retrain_sync = 1'b1;
              end else begin
                if ((loop_trip_cnt_q[gl] == 10'd0) && (loop_arch_cnt_q[gl] >= 10'd4)) begin
                  trip_n = loop_arch_cnt_q[gl];
                  conf_n = 3'd1;
                  age_n  = 3'd7;
                end else if ((loop_arch_cnt_q[gl] == loop_trip_cnt_q[gl]) &&
                             (loop_trip_cnt_q[gl] >= 10'd4)) begin
                  conf_n = (loop_conf_q[gl] == 3'd7) ? 3'd7 : (loop_conf_q[gl] + 3'd1);
                  age_n  = 3'd7;
                end else begin
                  trip_n = (loop_arch_cnt_q[gl] >= 10'd4) ? loop_arch_cnt_q[gl] : 10'd0;
                  conf_n = 3'd0;
                  age_n  = (loop_age_q[gl] == 3'd0) ? 3'd0 : (loop_age_q[gl] - 3'd1);
                end
                arch_n = 10'd0;
                if (conf_n <= 3'd4) retrain_sync = 1'b1;
              end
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
            loop_tag_q[gl] <= train_i.start_pc[9:0];
          end

          if (loop_recover_i || retrain_sync) begin
            loop_spec_cnt_q[gl] <= arch_n;
          end else if (is_s2_hit) begin
            if (s2_loop_use_o) begin
              if (loop_spec_cnt_q[gl] == loop_trip_cnt_q[gl]) begin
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
      // 2D. Statistical Corrector (SC) in s3: 3 x 64 x 6-bit Signed GEHL Tables
      //     Valid-gated unreset dfxtp arrays (192 dfrtp valid bits vs 1,152 dfrtp!)
      // ----------------------------------------------------------------------
      logic [SC_N-1:0]   sc_bias_valid_q;
      logic [SC_N-1:0]   sc_g1_valid_q;
      logic [SC_N-1:0]   sc_g2_valid_q;
      logic signed [5:0] sc_bias_q [0:SC_N-1];
      logic signed [5:0] sc_g1_q   [0:SC_N-1];
      logic signed [5:0] sc_g2_q   [0:SC_N-1];

      logic [7:0]        sc_thresh_q;
      logic [7:0]        sc_tm1_q;
      logic [4:0]        sc_tc_q;

      // s2 read indices for SC -> pre-summed in S2 into 9-bit s3_sc_sum_q!
      logic [5:0]        s2_sc_b_idx;
      logic [5:0]        s2_sc_g1_idx;
      logic [5:0]        s2_sc_g2_idx;
      logic signed [5:0] s2_sc_b_val;
      logic signed [5:0] s2_sc_g1_val;
      logic signed [5:0] s2_sc_g2_val;
      logic signed [6:0] s2_tage_w;

      assign s2_sc_b_idx  = {s2_pc_i[4:0], s2_tage_pred_o};
      assign s2_sc_g1_idx = s2_pc_i[5:0] ^ {2'b00, s2_ghr_lo_i[3:0]};
      assign s2_sc_g2_idx = s2_pc_i[5:0] ^ s2_ghr_lo_i[5:0] ^ s2_ghr_lo_i[11:6];
      assign s2_sc_b_val  = sc_bias_valid_q[s2_sc_b_idx] ? sc_bias_q[s2_sc_b_idx] : 6'sd0;
      assign s2_sc_g1_val = sc_g1_valid_q[s2_sc_g1_idx]  ? sc_g1_q[s2_sc_g1_idx]   : 6'sd0;
      assign s2_sc_g2_val = sc_g2_valid_q[s2_sc_g2_idx]  ? sc_g2_q[s2_sc_g2_idx]   : 6'sd0;

      always_comb begin
        if (s2_tage_prov_o == 3'd0) begin
          s2_tage_w = {{3{~s2_base_ctr[1]}}, s2_base_ctr[0], 3'b100};
        end else begin
          s2_tage_w = {{2{~s2_tage_prov_ctr_o[2]}}, s2_tage_prov_ctr_o[1:0], 3'b100};
        end
      end

      // s3 pipeline registers for SC (9-bit pre-summed s3_sc_sum_q; 3:2 CSA in S2, 3-level cmp8_ge in S3!)
      logic              s3_sc_en_q;
      logic              s3_loop_use_q;
      logic              s3_tage_pred_q;
      logic signed [8:0] s3_sc_sum_q;

      logic signed [7:0] s2_sc_g12_p4;
      logic [8:0]        s2_sc_a, s2_sc_b, s2_sc_c;
      logic [8:0]        s2_csa_s, s2_csa_c;
      logic signed [8:0] s2_sc_sum;

      // s2_tage_w[2:0] is always 3'b100 (+4): fold +4 into early g1+g2 so late s2_tage_w enters 1 CSA + 1 add!
      assign s2_sc_g12_p4 = {{2{s2_sc_g1_val[5]}}, s2_sc_g1_val} +
                            {{2{s2_sc_g2_val[5]}}, s2_sc_g2_val} + 8'sd4;
      assign s2_sc_a      = {s2_sc_g12_p4[7], s2_sc_g12_p4};
      assign s2_sc_b      = {{3{s2_sc_b_val[5]}}, s2_sc_b_val};
      assign s2_sc_c      = {{2{s2_tage_w[6]}}, s2_tage_w[6:3], 3'b000};
      assign s2_csa_s     = s2_sc_a ^ s2_sc_b ^ s2_sc_c;
      assign s2_csa_c     = {((s2_sc_a[7:0] & s2_sc_b[7:0]) |
                              (s2_sc_a[7:0] & s2_sc_c[7:0]) |
                              (s2_sc_b[7:0] & s2_sc_c[7:0])), 1'b0};
      assign s2_sc_sum    = s2_csa_s + s2_csa_c;

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s3_sc_en_q <= 1'b0;
        end else if (s3_flush_i) begin
          s3_sc_en_q <= 1'b0;
        end else if (s3_advance_i) begin
          s3_sc_en_q <= s2_valid_i && s2_is_br_i;
        end else begin
          s3_sc_en_q <= 1'b0;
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
        s3_sc_used_o     = s3_sc_en_q && !s3_loop_use_q &&
                           (s3_sc_dir != s3_tage_pred_q) && s3_sc_ge_thresh;
        s3_sc_flip_o     = s3_sc_used_o;
      end

`ifndef SYNTHESIS
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (rst_ni && s3_sc_en_q) begin
          logic              ref_dir;
          logic              ref_ge;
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

      // Commit-time SC table & dynamic threshold training
      logic [5:0]        tr_sc_b_idx;
      logic [5:0]        tr_sc_g1_idx;
      logic [5:0]        tr_sc_g2_idx;
      logic              tr_sc_pred;
      logic              tr_sc_low_conf;
      logic              tr_sc_en;
      logic              tr_sc_tbl_we;
      logic signed [5:0] tr_sc_b_cur;
      logic signed [5:0] tr_sc_g1_cur;
      logic signed [5:0] tr_sc_g2_cur;
      logic signed [5:0] tr_sc_b_next;
      logic signed [5:0] tr_sc_g1_next;
      logic signed [5:0] tr_sc_g2_next;

      assign tr_sc_pred     = train_i.meta[15];
      assign tr_sc_low_conf = train_i.meta[16];
      assign tr_sc_en       = tr_br && tr_s3_valid;
      assign tr_sc_tbl_we   = tr_sc_en && ((tr_sc_pred != train_i.actual_taken) || tr_sc_low_conf);
      assign tr_sc_b_idx    = {train_i.start_pc[4:0], tr_tage_pred};
      assign tr_sc_g1_idx   = train_i.start_pc[5:0] ^ {2'b00, arch_ghr_lo_i[3:0]};
      assign tr_sc_g2_idx   = train_i.start_pc[5:0] ^ arch_ghr_lo_i[5:0] ^ arch_ghr_lo_i[11:6];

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

      assign tr_sc_b_cur   = sc_bias_valid_q[tr_sc_b_idx] ? sc_bias_q[tr_sc_b_idx] : 6'sd0;
      assign tr_sc_g1_cur  = sc_g1_valid_q[tr_sc_g1_idx]  ? sc_g1_q[tr_sc_g1_idx]   : 6'sd0;
      assign tr_sc_g2_cur  = sc_g2_valid_q[tr_sc_g2_idx]  ? sc_g2_q[tr_sc_g2_idx]   : 6'sd0;
      assign tr_sc_b_next  = sat6_upd(tr_sc_b_cur,  train_i.actual_taken);
      assign tr_sc_g1_next = sat6_upd(tr_sc_g1_cur, train_i.actual_taken);
      assign tr_sc_g2_next = sat6_upd(tr_sc_g2_cur, train_i.actual_taken);

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          sc_bias_valid_q <= '0;
          sc_g1_valid_q   <= '0;
          sc_g2_valid_q   <= '0;
        end else if (tr_sc_tbl_we) begin
          sc_bias_valid_q[tr_sc_b_idx] <= 1'b1;
          sc_g1_valid_q[tr_sc_g1_idx]  <= 1'b1;
          sc_g2_valid_q[tr_sc_g2_idx]  <= 1'b1;
        end
      end

      genvar gs;
      for (gs = 0; gs < SC_N; gs = gs + 1) begin : gen_sc_tbl
        always_ff @(posedge clk_i) begin
          if (tr_sc_tbl_we) begin
            if (tr_sc_b_idx  == gs[5:0]) sc_bias_q[gs] <= tr_sc_b_next;
            if (tr_sc_g1_idx == gs[5:0]) sc_g1_q[gs]   <= tr_sc_g1_next;
            if (tr_sc_g2_idx == gs[5:0]) sc_g2_q[gs]   <= tr_sc_g2_next;
          end
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          sc_thresh_q <= 8'd22;
          sc_tm1_q    <= 8'd21;
          sc_tc_q     <= 5'd16;
        end else if (tr_sc_en && (tr_sc_pred != tr_tage_pred)) begin
          if (tr_sc_pred == train_i.actual_taken) begin
            if (sc_tc_q != 5'd0) begin
              sc_tc_q <= sc_tc_q - 5'd1;
            end else begin
              if (sc_thresh_q > 8'd12) begin
                sc_thresh_q <= sc_thresh_q - 8'd2;
                sc_tm1_q    <= sc_tm1_q    - 8'd2;
              end
              sc_tc_q <= 5'd16;
            end
          end else begin
            if (sc_tc_q != 5'd31) begin
              sc_tc_q <= sc_tc_q + 5'd1;
            end else begin
              if (sc_thresh_q < 8'd64) begin
                sc_thresh_q <= sc_thresh_q + 8'd2;
                sc_tm1_q    <= sc_tm1_q    + 8'd2;
              end
              sc_tc_q <= 5'd16;
            end
          end
        end
      end

      logic unused_gen_ok;
      assign unused_gen_ok = &{1'b0,
                               s2_tage_w[2:0],
                               sram_dout0[0], sram_dout0[1], sram_dout0[2], sram_dout0[3],
                               s2_sram_dout_q[0][31:25], s2_sram_dout_q[0][23:19], s2_sram_dout_q[0][15:10],
                               s2_sram_dout_q[1][31:25], s2_sram_dout_q[1][23:19], s2_sram_dout_q[1][15:10],
                               s2_sram_dout_q[2][31:25], s2_sram_dout_q[2][23:19], s2_sram_dout_q[2][15:10],
                               s2_sram_dout_q[3][31:25], s2_sram_dout_q[3][23:19], s2_sram_dout_q[3][15:10]};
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
  assign unused_ok = &{1'b0, tr_s3_valid, s1_pc_i, sram_rd_en_i, sram_rd_idx_i, s2_valid_i, s2_is_br_i,
                       s2_pc_i, s2_tage_tag_i, s2_ghr_lo_i, s3_advance_i, s3_flush_i, loop_recover_i,
                       train_i.start_pc[30:10], train_i.cfi_offset, train_i.cfi_is_rvc,
                       train_i.mispredicted, train_i.actual_target, train_i.meta,
                       train_tage_idx_i, train_tage_tag_i, arch_ghr_lo_i,
                       mbist_en_i, mbist_csb0_i, mbist_web0_i, mbist_wmask0_i,
                       mbist_addr0_i, mbist_din0_i, mbist_csb1_i, mbist_addr1_i, mbist_rd_p1_i};

endmodule
