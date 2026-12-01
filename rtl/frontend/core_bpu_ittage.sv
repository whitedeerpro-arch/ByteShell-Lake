// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: Indirect Target TAGE (ITTAGE) Predictor (s3, 2-cycle override)
//   - 3 tagged indirect-target tables IT1..IT3, geometric history {6, 16, 40}, 32 entries each
//   - Pipelined s2 read -> s3 tag compare & longest-history target override for CFI_IND
//   - Unpacked per-table arrays + generate-for eliminates ALL sv2v packed-vector shifters!
//   - Large tag/target FF arrays omit async reset (compact SKY130 dfxtp_2)
//
// Synthesis compatibility: Verilator 4.028 (-Wall), Yosys 0.38 / sv2v, VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu_ittage #(
  parameter int BPU_PROFILE = 1
) (
  input  logic             clk_i,
  input  logic             rst_ni,

  // s2 -> s3 pipelined lookup inputs
  input  logic             s2_valid_i,
  input  logic             s2_is_ind_i,
  input  logic [2:0][4:0]  s2_idx_i,
  input  logic [2:0][8:0]  s2_tag_i,
  input  logic             s3_advance_i,
  input  logic             s3_flush_i,

  // s3 (B2) indirect target prediction outputs
  output logic             s3_hit_o,
  output logic [30:0]      s3_target_o,
  output logic [1:0]       s3_prov_o,
  output logic [1:0]       s3_prov_ctr_o,
  output logic [2:0]       s3_u_vec_o,

  // Commit-time training
  input  bpu_train_t       train_i,
  input  logic [2:0][4:0]  train_idx_i,
  input  logic [2:0][8:0]  train_tag_i
);

  generate
    if (BPU_PROFILE != 0) begin : gen_ittage
      localparam int IT_N = 32;

      // Periodic 1-row / 256-indirect-branch useful-bit scrub
      logic [7:0]  it_scrub_cnt_q;
      logic [4:0]  it_scrub_row_q;
      logic        do_scrub_pulse;

      // Commit-time control decode
      logic        tr_ind;
      logic [1:0]  tr_prov;
      logic [2:0]  tr_prov_sel;
      logic [2:0]  tr_prov_tgt_match;
      logic [2:0]  tr_valid_at_tr;
      logic [2:0]  tr_u_at_tr;
      logic [2:0]  tr_alloc_en;
      logic [2:0]  tr_clr_u;

      // s3 pipeline registers (scalar per table -> zero packed-array shifters!)
      logic        s3_en_q;
      logic [2:0]  s3_valid_q;
      logic [2:0]  s3_u_q;
      logic [1:0]  s3_ctr_q     [0:2];
      logic [8:0]  s3_rd_tag_q  [0:2];
      logic [8:0]  s3_exp_tag_q [0:2];
      logic [30:0] s3_tgt_q     [0:2];

      assign tr_ind         = train_i.valid && train_i.cfi_valid && train_i.actual_taken &&
                              (train_i.cfi_type == CFI_IND);
      assign tr_prov        = train_i.meta[61] ? train_i.meta[18:17] : 2'd0;
      assign do_scrub_pulse = tr_ind && (it_scrub_cnt_q == 8'hFF);

      always_comb begin
        tr_prov_sel = 3'b000;
        if (tr_ind && (tr_prov != 2'd0)) begin
          tr_prov_sel[tr_prov - 2'd1] = 1'b1;
        end

        tr_alloc_en = 3'b000;
        tr_clr_u    = 3'b000;
        if (tr_ind && (train_i.mispredicted || (tr_prov == 2'd0)) && (tr_prov < 2'd3)) begin
          logic found_free;
          found_free = 1'b0;
          for (int k = 0; k < 3; k = k + 1) begin
            if ((k[1:0] >= tr_prov) && !found_free) begin
              if (!tr_valid_at_tr[k] || !tr_u_at_tr[k]) begin
                tr_alloc_en[k] = 1'b1;
                found_free     = 1'b1;
              end
            end
          end
          if (!found_free) begin
            for (int k = 0; k < 3; k = k + 1) begin
              if (k[1:0] >= tr_prov) begin
                tr_clr_u[k] = 1'b1;
              end
            end
          end
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s3_en_q        <= 1'b0;
          it_scrub_cnt_q <= 8'd0;
          it_scrub_row_q <= 5'd0;
        end else begin
          if (s3_flush_i) begin
            s3_en_q <= 1'b0;
          end else if (s3_advance_i) begin
            s3_en_q <= s2_valid_i && s2_is_ind_i;
          end else begin
            s3_en_q <= 1'b0;
          end

          if (tr_ind) begin
            it_scrub_cnt_q <= it_scrub_cnt_q + 8'd1;
            if (it_scrub_cnt_q == 8'hFF) begin
              it_scrub_row_q <= it_scrub_row_q + 5'd1;
            end
          end
        end
      end

      // Generate 3 independent unpacked indirect tables IT1..IT3 (zero sv2v shifters!)
      genvar gt;
      for (gt = 0; gt < 3; gt = gt + 1) begin : gen_it_tbl
        logic [IT_N-1:0] tbl_valid_q;
        logic [IT_N-1:0] tbl_u_q;
        logic [1:0]      tbl_ctr_q [0:IT_N-1];
        logic [8:0]      tbl_tag_q [0:IT_N-1];
        logic [30:0]     tbl_tgt_q [0:IT_N-1];

        logic [4:0]      r_idx;
        logic [4:0]      w_idx;
        logic [8:0]      w_tag;
        logic [1:0]      w_ctr_cur;
        logic            w_prov_hit;
        logic            w_tgt_eq;
        logic            w_alloc;
        logic            w_clru;

        assign r_idx                 = s2_idx_i[gt];
        assign w_idx                 = train_idx_i[gt];
        assign w_tag                 = train_tag_i[gt];
        assign tr_valid_at_tr[gt]    = tbl_valid_q[w_idx];
        assign tr_u_at_tr[gt]        = tbl_u_q[w_idx];
        assign w_ctr_cur             = tbl_ctr_q[w_idx];
        assign w_tgt_eq              = (tbl_tgt_q[w_idx] == train_i.actual_target);
        assign tr_prov_tgt_match[gt] = w_tgt_eq;
        assign w_prov_hit            = tr_prov_sel[gt];
        assign w_alloc               = tr_alloc_en[gt];
        assign w_clru                = tr_clr_u[gt];

        // s2 -> s3 pipeline registers
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            s3_valid_q[gt] <= 1'b0;
            s3_u_q[gt]     <= 1'b0;
            s3_ctr_q[gt]   <= 2'd0;
          end else if (s3_advance_i) begin
            s3_valid_q[gt] <= tbl_valid_q[r_idx];
            s3_u_q[gt]     <= tbl_u_q[r_idx];
            s3_ctr_q[gt]   <= tbl_ctr_q[r_idx];
          end
        end

        always_ff @(posedge clk_i) begin
          if (s3_advance_i) begin
            s3_rd_tag_q[gt]  <= tbl_tag_q[r_idx];
            s3_exp_tag_q[gt] <= s2_tag_i[gt];
            s3_tgt_q[gt]     <= tbl_tgt_q[r_idx];
          end
        end

        // Valid & useful 1D bitvectors (native bit-set, zero shifters!)
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            tbl_valid_q <= '0;
            tbl_u_q     <= '0;
          end else if (tr_ind) begin
            if (w_prov_hit) begin
              if (w_tgt_eq) begin
                tbl_u_q[w_idx] <= 1'b1;
              end else if (w_ctr_cur != 2'd0) begin
                tbl_u_q[w_idx] <= 1'b0;
              end
            end
            if (w_alloc) begin
              tbl_valid_q[w_idx] <= 1'b1;
              tbl_u_q[w_idx]     <= 1'b0;
            end else if (w_clru) begin
              tbl_u_q[w_idx] <= 1'b0;
            end
            if (do_scrub_pulse) begin
              tbl_u_q[it_scrub_row_q] <= 1'b0;
            end
          end
        end

        // 2-bit ctr (unpacked, no async reset -> initialized on alloc, gated by valid -> dfxtp_2!)
        logic       ctr_we;
        logic [1:0] ctr_wdata;
        always_comb begin
          ctr_we    = 1'b0;
          ctr_wdata = w_ctr_cur;
          if (tr_ind) begin
            if (w_alloc) begin
              ctr_we    = 1'b1;
              ctr_wdata = 2'd1;
            end else if (w_prov_hit) begin
              ctr_we = 1'b1;
              if (w_tgt_eq) begin
                ctr_wdata = (w_ctr_cur == 2'd3) ? 2'd3 : (w_ctr_cur + 2'd1);
              end else begin
                ctr_wdata = (w_ctr_cur == 2'd0) ? 2'd1 : (w_ctr_cur - 2'd1);
              end
            end
          end
        end

        always_ff @(posedge clk_i) begin
          if (ctr_we) begin
            tbl_ctr_q[w_idx] <= ctr_wdata;
          end
          if (tr_ind && (w_alloc || (w_prov_hit && !w_tgt_eq && (w_ctr_cur == 2'd0)))) begin
            tbl_tgt_q[w_idx] <= train_i.actual_target;
          end
          if (tr_ind && w_alloc) begin
            tbl_tag_q[w_idx] <= w_tag;
          end
        end
      end

      // s3 tag match & longest-history selection (IT3 > IT2 > IT1)
      logic [2:0] s3_match;

      always_comb begin
        for (int t = 0; t < 3; t = t + 1) begin
          s3_match[t] = s3_valid_q[t] && (s3_rd_tag_q[t] == s3_exp_tag_q[t]);
        end

        s3_u_vec_o    = s3_valid_q & s3_u_q;
        s3_hit_o      = 1'b0;
        s3_prov_o     = 2'd0;
        s3_prov_ctr_o = 2'd0;
        s3_target_o   = 31'd0;

        if (s3_en_q) begin
          if (s3_match[2]) begin
            s3_hit_o      = 1'b1;
            s3_prov_o     = 2'd3;
            s3_prov_ctr_o = s3_ctr_q[2];
            s3_target_o   = s3_tgt_q[2];
          end else if (s3_match[1]) begin
            s3_hit_o      = 1'b1;
            s3_prov_o     = 2'd2;
            s3_prov_ctr_o = s3_ctr_q[1];
            s3_target_o   = s3_tgt_q[1];
          end else if (s3_match[0]) begin
            s3_hit_o      = 1'b1;
            s3_prov_o     = 2'd1;
            s3_prov_ctr_o = s3_ctr_q[0];
            s3_target_o   = s3_tgt_q[0];
          end
        end
      end

      logic unused_gen_ok;
      assign unused_gen_ok = &{1'b0, tr_prov_tgt_match};
    end else begin : gen_no_ittage
      assign s3_hit_o      = 1'b0;
      assign s3_target_o   = 31'd0;
      assign s3_prov_o     = 2'd0;
      assign s3_prov_ctr_o = 2'd0;
      assign s3_u_vec_o    = 3'd0;
    end
  endgenerate

  logic unused_ok;
  assign unused_ok = &{1'b0, clk_i, rst_ni, s2_valid_i, s2_is_ind_i, s2_idx_i, s2_tag_i,
                       s3_advance_i, s3_flush_i, train_i, train_idx_i, train_tag_i};

endmodule
