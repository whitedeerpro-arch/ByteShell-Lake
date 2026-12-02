// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: XiangShan-Style 3-Stage Overriding BPU
//   - BPU_PROFILE = 0 (Lite): s1 16-entry uBTB + 512x2b Base Bimodal + 8-entry RAS
//                             (s2_override_o = 0, s3_override_o = 0)
//   - BPU_PROFILE = 1 (Full):
//       s1 (B0, 0-bubble)       : 16-entry uBTB + RAS peek + OpenRAM Port 1 read launch
//       s2 (B1, 1-cycle override): 32-entry 2-way FTB + TAGE (512B + 4x128 OpenRAM {8,16,36,80})
//                                  + 16-entry Loop (L) + 8-entry RAS
//       s3 (B2, 2-cycle override): SC (3x64x6b GEHL Bias+G1(4)+G2(12)) + ITTAGE (3x32 {6,16,40})
//   - O(1) Incremental Folded History CSR + Exact 80-bit GHR / 16-bit PHR / RAS recovery
//     across s2_override, s3_override, ifu_redir, EX0 br_redir, and trap_flush!
//
// Synthesis compatibility: Verilator 4.028 (-Wall), Yosys 0.38 / sv2v, VCS 2018.09.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu #(
  parameter int          BPU_PROFILE = 1,
  parameter logic [31:0] RESET_PC    = 32'h0000_1000
) (
  input  logic                        clk_i,
  input  logic                        rst_ni,
  input  logic                        ftq_ready_i,

  output bpu_pred_t                   s1_pred_o,
  output logic                        s2_override_o,
  output bpu_pred_t                   s2_pred_o,
  output logic                        s3_override_o,
  output bpu_pred_t                   s3_pred_o,

  input  logic                        ifu_redir_valid_i,
  input  logic [31:0]                 ifu_redir_pc_i,

  input  br_redir_t                   br_redir_i,
  input  logic [CORE_RAS_W-1:0]       br_recover_ras_tos_i,
  input  logic [30:0]                 br_recover_ras_top_i,
  input  logic [CORE_BPU_META_W-1:0]  br_recover_meta_i,

  input  trap_flush_t                 trap_flush_i,
  input  bpu_train_t                  train_i,

  // Timing-Safe MBIST Sideband (4x 1KB OpenRAM TAGE Tables T1..T4)
  input  logic                        mbist_en_i,
  input  logic                        mbist_csb0_i,
  input  logic                        mbist_web0_i,
  input  logic [3:0]                  mbist_wmask0_i,
  input  logic [7:0]                  mbist_addr0_i,
  input  logic [31:0]                 mbist_din0_i,
  input  logic                        mbist_csb1_i,
  input  logic [7:0]                  mbist_addr1_i,
  input  logic                        mbist_rd_p1_i,
  output logic [3:0][31:0]            mbist_rdata_o
);

  // ==========================================================================
  // 1. O(1) Incremental Folded History CSR Bundle (104 bits total)
  // ==========================================================================
  typedef struct packed {
    logic [6:0] i8;    // L=8,  W=7  (8%7=1)
    logic [6:0] i16;   // L=16, W=7  (16%7=2)
    logic [9:0] t16a;  // L=16, W=10 (16%10=6)
    logic [8:0] t16b;  // L=16, W=9  (16%9=7)  -- also reused by ITTAGE IT2 tag
    logic [6:0] i36;   // L=36, W=7  (36%7=1)
    logic [9:0] t36a;  // L=36, W=10 (36%10=6)
    logic [8:0] t36b;  // L=36, W=9  (36%9=0)
    logic [6:0] i80;   // L=80, W=7  (80%7=3)
    logic [9:0] t80a;  // L=80, W=10 (80%10=0)
    logic [8:0] t80b;  // L=80, W=9  (80%9=8)
    logic [4:0] it16i; // L=16, W=5  (16%5=1)
    logic [4:0] it40i; // L=40, W=5  (40%5=0)
    logic [8:0] it40t; // L=40, W=9  (40%9=4)
  } fh_bundle_t;

  // Helper: 64-bit fetch window fall-through aligned to 32-byte cache line
  function automatic logic [30:0] fall_thru_pc(input logic [29:0] start_pc_hi);
    if (start_pc_hi[2:0] == 3'b111) begin
      fall_thru_pc = {start_pc_hi[29:3] + 27'd1, 4'b0000};
    end else begin
      fall_thru_pc = {start_pc_hi + 30'd2, 1'b0};
    end
  endfunction

  // Helper: CALL return address (halfword PC[31:1])
  function automatic logic [30:0] call_ret_pc(
    input logic [30:0] start_pc,
    input logic [1:0]  cfi_off,
    input logic        is_rvc
  );
    call_ret_pc = start_pc + {29'd0, cfi_off} + (is_rvc ? 31'd1 : 31'd2);
  endfunction

  // Helper: PHR input bit (100% consistent across s1/s2/s3, br_redir, train)
  function automatic logic phr_in_bit(
    input logic taken,
    input logic tgt_b4,
    input logic tgt_b1
  );
    phr_in_bit = taken ? (tgt_b1 ^ tgt_b4) : 1'b0;
  endfunction

  // O(1) incremental step for 7-bit, 10-bit, 9-bit, 5-bit folded histories
  function automatic logic [6:0] fh7_step(
    input logic [6:0] cur,
    input logic       in_b,
    input logic       out_b,
    input logic [2:0] out_pos
  );
    logic [6:0] nxt;
    nxt          = {cur[5:0], cur[6]};
    nxt[0]       = nxt[0] ^ in_b;
    nxt[out_pos] = nxt[out_pos] ^ out_b;
    fh7_step     = nxt;
  endfunction

  function automatic logic [9:0] fh10_step(
    input logic [9:0] cur,
    input logic       in_b,
    input logic       out_b,
    input logic [3:0] out_pos
  );
    logic [9:0] nxt;
    nxt          = {cur[8:0], cur[9]};
    nxt[0]       = nxt[0] ^ in_b;
    nxt[out_pos] = nxt[out_pos] ^ out_b;
    fh10_step    = nxt;
  endfunction

  function automatic logic [8:0] fh9_step(
    input logic [8:0] cur,
    input logic       in_b,
    input logic       out_b,
    input logic [3:0] out_pos
  );
    logic [8:0] nxt;
    nxt          = {cur[7:0], cur[8]};
    nxt[0]       = nxt[0] ^ in_b;
    nxt[out_pos] = nxt[out_pos] ^ out_b;
    fh9_step     = nxt;
  endfunction

  function automatic logic [4:0] fh5_step(
    input logic [4:0] cur,
    input logic       in_b,
    input logic       out_b,
    input logic [2:0] out_pos
  );
    logic [4:0] nxt;
    nxt          = {cur[3:0], cur[4]};
    nxt[0]       = nxt[0] ^ in_b;
    nxt[out_pos] = nxt[out_pos] ^ out_b;
    fh5_step     = nxt;
  endfunction

  // O(1) full bundle step (1 rotate + 2 XOR2 per register!)
  function automatic fh_bundle_t fh_bundle_step(
    input fh_bundle_t cur,
    input logic       g7,
    input logic       g15,
    input logic       g35,
    input logic       g39,
    input logic       g79,
    input logic       in_b
  );
    fh_bundle_t nxt;
    nxt.i8    = fh7_step (cur.i8,    in_b, g7,  3'd1);
    nxt.i16   = fh7_step (cur.i16,   in_b, g15, 3'd2);
    nxt.t16a  = fh10_step(cur.t16a,  in_b, g15, 4'd6);
    nxt.t16b  = fh9_step (cur.t16b,  in_b, g15, 4'd7);
    nxt.i36   = fh7_step (cur.i36,   in_b, g35, 3'd1);
    nxt.t36a  = fh10_step(cur.t36a,  in_b, g35, 4'd6);
    nxt.t36b  = fh9_step (cur.t36b,  in_b, g35, 4'd0);
    nxt.i80   = fh7_step (cur.i80,   in_b, g79, 3'd3);
    nxt.t80a  = fh10_step(cur.t80a,  in_b, g79, 4'd0);
    nxt.t80b  = fh9_step (cur.t80b,  in_b, g79, 4'd8);
    nxt.it16i = fh5_step (cur.it16i, in_b, g15, 3'd1);
    nxt.it40i = fh5_step (cur.it40i, in_b, g39, 3'd0);
    nxt.it40t = fh9_step (cur.it40t, in_b, g39, 4'd4);
    fh_bundle_step = nxt;
  endfunction

  // Full GHR fold (used ONLY on EX0 br_redir recovery & simulation invariant check)
  function automatic fh_bundle_t fh_from_ghr(input logic [CORE_GHR_W-1:0] g);
    fh_bundle_t f;
    f = '0;
    for (int i = 0; i < 8; i = i + 1)  f.i8[i % 7]     = f.i8[i % 7]     ^ g[i];
    for (int i = 0; i < 16; i = i + 1) f.i16[i % 7]    = f.i16[i % 7]    ^ g[i];
    for (int i = 0; i < 16; i = i + 1) f.t16a[i % 10]  = f.t16a[i % 10]  ^ g[i];
    for (int i = 0; i < 16; i = i + 1) f.t16b[i % 9]   = f.t16b[i % 9]   ^ g[i];
    for (int i = 0; i < 36; i = i + 1) f.i36[i % 7]    = f.i36[i % 7]    ^ g[i];
    for (int i = 0; i < 36; i = i + 1) f.t36a[i % 10]  = f.t36a[i % 10]  ^ g[i];
    for (int i = 0; i < 36; i = i + 1) f.t36b[i % 9]   = f.t36b[i % 9]   ^ g[i];
    for (int i = 0; i < 80; i = i + 1) f.i80[i % 7]    = f.i80[i % 7]    ^ g[i];
    for (int i = 0; i < 80; i = i + 1) f.t80a[i % 10]  = f.t80a[i % 10]  ^ g[i];
    for (int i = 0; i < 80; i = i + 1) f.t80b[i % 9]   = f.t80b[i % 9]   ^ g[i];
    for (int i = 0; i < 16; i = i + 1) f.it16i[i % 5]  = f.it16i[i % 5]  ^ g[i];
    for (int i = 0; i < 40; i = i + 1) f.it40i[i % 5]  = f.it40i[i % 5]  ^ g[i];
    for (int i = 0; i < 40; i = i + 1) f.it40t[i % 9]  = f.it40t[i % 9]  ^ g[i];
    fh_from_ghr = f;
  endfunction

  // Hash helpers matching bpu_trace_bench.cpp bit-for-bit!
  function automatic logic [3:0][6:0] calc_tage_idx(
    input logic [13:0]           pc_lo,
    input logic [6:0]            i8,
    input logic [6:0]            i16,
    input logic [6:0]            i36,
    input logic [6:0]            i80,
    input logic [CORE_PHR_W-1:0] phr
  );
    logic [3:0][6:0] res;
    res[0] = pc_lo[6:0] ^ pc_lo[13:7] ^ i8  ^ phr[6:0];
    res[1] = pc_lo[6:0] ^ pc_lo[13:7] ^ i16 ^ phr[13:7];
    res[2] = pc_lo[6:0] ^ pc_lo[13:7] ^ i36 ^ phr[9:3];
    res[3] = pc_lo[6:0] ^ pc_lo[13:7] ^ i80 ^ phr[15:9];
    calc_tage_idx = res;
  endfunction

  function automatic logic [3:0][9:0] calc_tage_tag(
    input logic [9:0] pc_lo,
    input logic [9:0] t16a,
    input logic [8:0] t16b,
    input logic [9:0] t36a,
    input logic [8:0] t36b,
    input logic [9:0] t80a,
    input logic [8:0] t80b,
    input logic [7:0] ghr_lo8
  );
    logic [3:0][9:0] res;
    res[0] = pc_lo ^ {2'b00, ghr_lo8} ^ {1'b0, ghr_lo8, 1'b0};
    res[1] = pc_lo ^ t16a             ^ {t16b, 1'b0};
    res[2] = pc_lo ^ t36a             ^ {t36b, 1'b0};
    res[3] = pc_lo ^ t80a             ^ {t80b, 1'b0};
    calc_tage_tag = res;
  endfunction

  function automatic logic [2:0][4:0] calc_ittage_idx(
    input logic [4:0]  pc_lo,
    input logic [4:0]  it16i,
    input logic [4:0]  it40i,
    input logic [5:0]  ghr_lo6,
    input logic [13:0] phr_lo
  );
    logic [2:0][4:0] res;
    res[0] = pc_lo ^ ghr_lo6[4:0] ^ {4'd0, ghr_lo6[5]} ^ {1'b0, phr_lo[3:0]};
    res[1] = pc_lo ^ it16i        ^ phr_lo[8:4];
    res[2] = pc_lo ^ it40i        ^ phr_lo[13:9];
    calc_ittage_idx = res;
  endfunction

  function automatic logic [2:0][8:0] calc_ittage_tag(
    input logic [8:0]  pc_lo,
    input logic [8:0]  t16b,
    input logic [8:0]  it40t,
    input logic [5:0]  ghr_lo6,
    input logic [14:0] phr_lo
  );
    logic [2:0][8:0] res;
    res[0] = pc_lo ^ {3'd0, ghr_lo6} ^ {phr_lo[5:0], 3'b000};
    res[1] = pc_lo ^ t16b            ^ phr_lo[10:2];
    res[2] = pc_lo ^ it40t           ^ phr_lo[14:6];
    calc_ittage_tag = res;
  endfunction

  // ==========================================================================
  // 2. Architectural (Committed) & Speculative PC + History State
  // ==========================================================================
  logic [30:0]           pc_q;
  logic [30:0]           pc_next;

  // Committed architectural history (updated strictly in-order on train_i.valid)
  logic [CORE_GHR_W-1:0] arch_ghr_q;
  logic [CORE_PHR_W-1:0] arch_phr_q;
  fh_bundle_t            arch_fh_q;
  logic [4:0]            arch_br_cnt_q;

  logic [CORE_GHR_W-1:0] arch_ghr_next;
  logic [CORE_PHR_W-1:0] arch_phr_next;
  fh_bundle_t            arch_fh_next;
  logic [4:0]            arch_br_cnt_next;

  // Speculative history at s1 front
  logic [CORE_GHR_W-1:0] spec_ghr_q;
  logic [CORE_PHR_W-1:0] spec_phr_q;
  fh_bundle_t            spec_fh_q;
  logic [4:0]            spec_br_cnt_q;

  logic [CORE_GHR_W-1:0] spec_ghr_next;
  logic [CORE_PHR_W-1:0] spec_phr_next;
  fh_bundle_t            spec_fh_next;
  logic [4:0]            spec_br_cnt_next;

  // Committed history step (every retiring FTQ block advances arch history by 1 bit)
  logic tr_taken_bit;
  logic tr_phr_bit;

  assign tr_taken_bit = train_i.cfi_valid && train_i.actual_taken;
  assign tr_phr_bit   = phr_in_bit(tr_taken_bit, train_i.actual_target[4], train_i.actual_target[1]);

  always_comb begin
    arch_ghr_next    = arch_ghr_q;
    arch_phr_next    = arch_phr_q;
    arch_fh_next     = arch_fh_q;
    arch_br_cnt_next = arch_br_cnt_q;
    if (train_i.valid) begin
      arch_ghr_next    = {arch_ghr_q[CORE_GHR_W-2:0], tr_taken_bit};
      arch_phr_next    = {arch_phr_q[CORE_PHR_W-2:0], tr_phr_bit};
      arch_fh_next     = fh_bundle_step(arch_fh_q, arch_ghr_q[7], arch_ghr_q[15],
                                        arch_ghr_q[35], arch_ghr_q[39], arch_ghr_q[79],
                                        tr_taken_bit);
      arch_br_cnt_next = arch_br_cnt_q + 5'd1;
    end
  end

  // ==========================================================================
  // 3. Pipeline Registers: s1 -> s2 (B1) and s2 -> s3 (B2)
  // ==========================================================================
  logic                  s2_valid_q;
  bpu_pred_t             s2_s1_pred_q;
  logic [CORE_GHR_W-1:0] s2_pre_ghr_q;
  logic [CORE_PHR_W-1:0] s2_pre_phr_q;
  fh_bundle_t            s2_pre_fh_q;
  logic [4:0]            s2_pre_br_cnt_q;
  logic [3:0][9:0]       s2_tage_tag_q;

  logic                  s3_valid_q;
  logic                  s3_s2_diff_q;
  bpu_pred_t             s3_s2_pred_q;
  logic [CORE_GHR_W-1:0] s3_pre_ghr_q;
  logic [CORE_PHR_W-1:0] s3_pre_phr_q;
  fh_bundle_t            s3_pre_fh_q;
  logic [4:0]            s3_pre_br_cnt_q;

  // External redirect arbitration (1-cycle pipelined recovery for trap_flush, EX0 br_redir,
  // and F2 ifu_redir severs all external redirect PCs from pc_next -> sram_rd_idx -> u_tage_scl!)
  logic do_trap_raw;
  logic do_trap_rec;
  logic do_br_redir_raw;
  logic do_br_redir;
  logic do_ifu_raw;
  logic do_ifu_rec;
  logic ext_redir;

  logic                  trap_rec_pend_q;
  logic                  br_rec_pend_q;
  logic                  ifu_rec_pend_q;
  logic [30:0]           rec_pc_q;
  logic [30:0]           br_rec_tgt_hw_q;
  logic                  br_rec_taken_q;
  logic [2:0]            br_rec_cfi_type_q;
  logic [34:0]           br_rec_meta_hist_q; // {br_cnt[4:0], phr[14:0], ghr[14:0]}
  logic [CORE_RAS_W-1:0] br_rec_ras_tos_q;
  logic [30:0]           br_rec_ras_top_q;
  logic [CORE_GHR_W-1:0] br_rec_arch_ghr_q;
  logic [CORE_PHR_W-1:0] br_rec_arch_phr_q;
  logic [4:0]            br_rec_arch_cnt_q;

  assign do_trap_raw     = trap_flush_i.flush_valid;
  assign do_br_redir_raw = !do_trap_raw && br_redir_i.valid && br_redir_i.mispred;
  assign do_ifu_raw      = !do_trap_raw && !do_br_redir_raw && !trap_rec_pend_q &&
                           !br_rec_pend_q && ifu_redir_valid_i;
  assign do_trap_rec     = !do_trap_raw && trap_rec_pend_q;
  assign do_br_redir     = !do_trap_raw && !do_br_redir_raw && !trap_rec_pend_q && br_rec_pend_q;
  assign do_ifu_rec      = !do_trap_raw && !do_br_redir_raw && !trap_rec_pend_q &&
                           !br_rec_pend_q && ifu_rec_pend_q;
  assign ext_redir       = do_trap_raw || do_br_redir_raw || do_ifu_raw ||
                           trap_rec_pend_q || br_rec_pend_q || ifu_rec_pend_q;

  // ==========================================================================
  // 4. Sub-Module Interconnect Signals
  // ==========================================================================
  // uBTB + FTB
  logic        s1_ubtb_hit;
  logic [1:0]  s1_ubtb_off;
  logic        s1_ubtb_rvc;
  logic [2:0]  s1_ubtb_type;
  logic [30:0] s1_ubtb_tgt;
  logic        s1_ubtb_taken;

  logic        s2_ftb_hit;
  logic [1:0]  s2_ftb_off;
  logic        s2_ftb_rvc;
  logic [2:0]  s2_ftb_type;
  logic [30:0] s2_ftb_tgt;
  logic        s2_ftb_taken;

  // RAS
  logic [CORE_RAS_W-1:0] ras_tos;
  logic [30:0]           ras_top_val;

  // TAGE-SC-L
  logic        s1_base_pred;
  logic [3:0][6:0] sram_rd_idx;
  logic [3:0][9:0] s2_tage_tag;
  logic [3:0][6:0] tr_tage_idx;
  logic [3:0][9:0] tr_tage_tag;

  logic        s2_tage_scl_taken;
  logic [2:0]  s2_tage_prov;
  logic [2:0]  s2_tage_prov_ctr;
  logic        s2_tage_prov_pred;
  logic        s2_tage_alt_pred;
  logic        s2_tage_pred;
  logic [3:0]  s2_tage_u_vec;
  logic        s2_loop_use;
  logic        s2_loop_pred;

  logic        s3_sc_flip;
  logic        s3_sc_used;
  logic        s3_sc_pred;
  logic        s3_sc_low_conf;

  // ITTAGE
  logic [2:0][4:0] s2_it_idx;
  logic [2:0][8:0] s2_it_tag;
  logic [2:0][4:0] tr_it_idx;
  logic [2:0][8:0] tr_it_tag;

  logic        s3_it_hit;
  logic [30:0] s3_it_tgt;
  logic [1:0]  s3_it_prov;
  logic [1:0]  s3_it_prov_ctr;
  logic [2:0]  s3_it_u_vec;

  // ==========================================================================
  // 5. s3 (B2) Evaluation: SC Direction Flip + ITTAGE Indirect Target Override
  // ==========================================================================
  logic        s3_active;
  logic        s3_sc_ovr;
  logic        s3_it_ovr;
  logic        s3_final_taken;
  logic [30:0] s3_final_tgt;
  logic [30:0] s3_next_pc;

  always_comb begin
    s3_active      = (BPU_PROFILE != 0) && s3_valid_q && !ext_redir;
    s3_sc_ovr      = s3_active && s3_s2_pred_q.cfi_valid &&
                     (s3_s2_pred_q.cfi_type == CFI_BR) && s3_sc_flip;
    s3_it_ovr      = s3_active && s3_s2_pred_q.cfi_valid &&
                     (s3_s2_pred_q.cfi_type == CFI_IND) && s3_s2_pred_q.pred_taken &&
                     s3_it_hit && (s3_it_tgt != s3_s2_pred_q.pred_target);
    // Unified S2+S3 override in S3 (breaks 22.04ns S2 TAGE -> BPU -> FTQ combinational loop!)
    s3_override_o  = s3_active && (s3_s2_diff_q || s3_sc_ovr || s3_it_ovr);

    s3_final_taken = s3_sc_ovr ? s3_sc_pred : s3_s2_pred_q.pred_taken;
    s3_final_tgt   = s3_it_ovr ? s3_it_tgt  : s3_s2_pred_q.pred_target;
    s3_next_pc     = s3_final_taken ? s3_final_tgt : fall_thru_pc(s3_s2_pred_q.start_pc[30:1]);

    s3_pred_o               = s3_s2_pred_q;
    s3_pred_o.valid         = s3_active;
    s3_pred_o.pred_taken    = s3_final_taken;
    s3_pred_o.pred_target   = s3_final_tgt;
    s3_pred_o.meta[14]      = s3_sc_used;
    s3_pred_o.meta[15]      = s3_sc_pred;
    s3_pred_o.meta[16]      = s3_sc_low_conf;
    s3_pred_o.meta[18:17]   = s3_it_prov;
    s3_pred_o.meta[20:19]   = s3_it_prov_ctr;
    s3_pred_o.meta[23:21]   = s3_it_u_vec;
    s3_pred_o.meta[61]      = s3_active;
  end

  // ==========================================================================
  // 6. s2 (B1) Evaluation: FTB + TAGE + Loop (override pipelined into S3!)
  // ==========================================================================
  logic        s2_active;
  logic        s2_cfi_valid;
  logic [1:0]  s2_cfi_off;
  logic        s2_cfi_rvc;
  logic [2:0]  s2_cfi_type;
  logic [30:0] s2_btb_tgt;
  logic        s2_final_taken;
  logic [30:0] s2_final_tgt;
  logic        s2_diff;
  bpu_pred_t   s2_pred_stage;

  always_comb begin
    s2_active = (BPU_PROFILE != 0) && s2_valid_q && !ext_redir && !s3_override_o;

    if (s2_ftb_hit) begin
      s2_cfi_valid = 1'b1;
      s2_cfi_off   = s2_ftb_off;
      s2_cfi_rvc   = s2_ftb_rvc;
      s2_cfi_type  = s2_ftb_type;
      s2_btb_tgt   = s2_ftb_tgt;
    end else if (s2_s1_pred_q.cfi_valid) begin
      s2_cfi_valid = 1'b1;
      s2_cfi_off   = s2_s1_pred_q.cfi_offset;
      s2_cfi_rvc   = s2_s1_pred_q.cfi_is_rvc;
      s2_cfi_type  = s2_s1_pred_q.cfi_type;
      s2_btb_tgt   = s2_s1_pred_q.pred_target;
    end else begin
      s2_cfi_valid = 1'b0;
      s2_cfi_off   = 2'd0;
      s2_cfi_rvc   = 1'b0;
      s2_cfi_type  = CFI_NONE;
      s2_btb_tgt   = fall_thru_pc(s2_s1_pred_q.start_pc[30:1]);
    end

    if (!s2_cfi_valid) begin
      s2_final_taken = 1'b0;
      s2_final_tgt   = fall_thru_pc(s2_s1_pred_q.start_pc[30:1]);
    end else if (s2_cfi_type == CFI_BR) begin
      s2_final_taken = s2_tage_scl_taken;
      s2_final_tgt   = s2_btb_tgt;
    end else if (s2_cfi_type == CFI_RET) begin
      s2_final_taken = 1'b1;
      s2_final_tgt   = s2_s1_pred_q.ras_top_val;
    end else begin
      s2_final_taken = 1'b1;
      s2_final_tgt   = s2_btb_tgt;
    end

    s2_diff = (s2_final_taken != s2_s1_pred_q.pred_taken) ||
              (s2_final_taken && (
                (s2_final_tgt != s2_s1_pred_q.pred_target) ||
                (s2_cfi_off   != s2_s1_pred_q.cfi_offset)  ||
                (s2_cfi_rvc   != s2_s1_pred_q.cfi_is_rvc)  ||
                (s2_cfi_type  != s2_s1_pred_q.cfi_type)
              ));

    // Override & FTQ writeback deferred 1 cycle to S3 (zero combinational exit from u_tage_scl!)
    s2_override_o = 1'b0;

    s2_pred_stage               = s2_s1_pred_q;
    s2_pred_stage.valid         = s2_active;
    s2_pred_stage.cfi_valid     = s2_cfi_valid;
    s2_pred_stage.cfi_offset    = s2_cfi_off;
    s2_pred_stage.cfi_is_rvc    = s2_cfi_rvc;
    s2_pred_stage.cfi_type      = s2_cfi_type;
    s2_pred_stage.pred_taken    = s2_final_taken;
    s2_pred_stage.pred_target   = s2_final_tgt;
    s2_pred_stage.meta[2:0]     = s2_tage_prov;
    s2_pred_stage.meta[5:3]     = s2_tage_prov_ctr;
    s2_pred_stage.meta[6]       = s2_tage_alt_pred;
    s2_pred_stage.meta[7]       = s2_tage_pred;
    s2_pred_stage.meta[11:8]    = s2_tage_u_vec;
    s2_pred_stage.meta[12]      = s2_loop_use;
    s2_pred_stage.meta[13]      = s2_loop_pred;
    s2_pred_stage.meta[59]      = s2_tage_prov_pred;
    s2_pred_stage.meta[60]      = s2_active;

    s2_pred_o       = '0;
    s2_pred_o.valid = 1'b0;
  end

  // ==========================================================================
  // 7. s1 (B0) Fast 0-Bubble Prediction: uBTB + RAS (+ Bimodal in Lite mode)
  // ==========================================================================
  logic [26:0] s1_pc_line_p1;
  logic [30:0] s1_fall_thru_pc;
  logic        s1_fire;
  logic [30:0] s1_next_pc;

  // Shared 27-bit cache-line incrementer (used by BOTH fall_thru_pc AND carry-select call_ret_pc!)
  assign s1_pc_line_p1   = pc_q[30:4] + 27'd1;
  assign s1_fall_thru_pc = (pc_q[3:1] >= 3'd6) ? {s1_pc_line_p1, 4'b0000} :
                                                 {pc_q[30:4], pc_q[3:1] + 3'd2, 1'b0};

  always_comb begin
    s1_pred_o             = '0;
    s1_pred_o.valid       = !ext_redir && !s3_override_o;
    s1_pred_o.start_pc    = pc_q;
    s1_pred_o.ras_tos     = ras_tos;
    s1_pred_o.ras_top_val = ras_top_val;

    // Pre-block exact recovery metadata (preserved through s2/s3 into FTQ!)
    s1_pred_o.meta[38:24] = spec_ghr_q[14:0];
    s1_pred_o.meta[53:39] = spec_phr_q[14:0];
    s1_pred_o.meta[58:54] = spec_br_cnt_q;

    s1_pred_o.cfi_valid  = s1_ubtb_hit;
    s1_pred_o.cfi_offset = s1_ubtb_hit ? s1_ubtb_off : 2'd0;
    s1_pred_o.cfi_is_rvc = s1_ubtb_hit ? s1_ubtb_rvc : 1'b0;
    s1_pred_o.cfi_type   = s1_ubtb_hit ? s1_ubtb_type : CFI_NONE;

    // Direct s1_pred_o.pred_taken decouples uBTB type decode from s1_next_pc -> TAGE SRAM csb1!
    if (BPU_PROFILE != 0) begin
      s1_pred_o.pred_taken = s1_ubtb_hit && s1_ubtb_taken;
    end else begin
      s1_pred_o.pred_taken = s1_ubtb_hit &&
                             ((s1_ubtb_type == CFI_BR) ? s1_base_pred : 1'b1);
    end

    if (s1_ubtb_hit) begin
      s1_pred_o.pred_target = (s1_ubtb_type == CFI_RET) ? ras_top_val : s1_ubtb_tgt;
    end else begin
      s1_pred_o.pred_target = s1_fall_thru_pc;
    end

    s1_next_pc = s1_pred_o.pred_taken ? s1_pred_o.pred_target : s1_fall_thru_pc;
    s1_fire    = s1_pred_o.valid && ftq_ready_i;
  end

  // ==========================================================================
  // 8. Exact Redirect Arbitration & Next PC / Speculative History Mux
  //    Priority: trap_flush > br_redir > ifu_redir > s3_override > s1_fire
  // ==========================================================================
  logic [4:0]            rec_delta_full;
  logic [3:0]            rec_delta;
  logic [CORE_GHR_W-1:0] rec_ghr_mask;
  logic [CORE_PHR_W-1:0] rec_phr_mask;
  logic [CORE_GHR_W-1:0] rec_pre_ghr;
  logic [CORE_PHR_W-1:0] rec_pre_phr;
  logic [CORE_GHR_W-1:0] rec_post_ghr;
  logic [CORE_PHR_W-1:0] rec_post_phr;
  logic [30:0]           br_tgt_hw;
  logic                  br_phr_b;

  assign br_tgt_hw      = br_rec_tgt_hw_q;
  assign br_phr_b       = phr_in_bit(br_rec_taken_q, br_tgt_hw[4], br_tgt_hw[1]);
  assign rec_delta_full = br_rec_meta_hist_q[34:30] - br_rec_arch_cnt_q;
  assign rec_delta      = rec_delta_full[3:0];
  assign rec_ghr_mask   = (80'd1 << rec_delta) - 80'd1;
  assign rec_phr_mask   = (16'd1 << rec_delta) - 16'd1;
  assign rec_pre_ghr    = (br_rec_arch_ghr_q << rec_delta) |
                          ({65'd0, br_rec_meta_hist_q[14:0]} & rec_ghr_mask);
  assign rec_pre_phr    = (br_rec_arch_phr_q << rec_delta) |
                          ({1'b0,  br_rec_meta_hist_q[29:15]} & rec_phr_mask);
  assign rec_post_ghr   = {rec_pre_ghr[CORE_GHR_W-2:0], br_rec_taken_q};
  assign rec_post_phr   = {rec_pre_phr[CORE_PHR_W-2:0], br_phr_b};

  // Precompute s1 folded-history next values & pre-XORed TAGE SRAM read indices in parallel with uBTB!
  fh_bundle_t            s1_fh_nt;
  fh_bundle_t            s1_fh_tk;
  logic [3:0][6:0]       s1_idx_nt;
  logic [3:0][6:0]       s1_idx_tk_ras;
  logic [3:0][6:0]       s1_hist_tk_base;
  logic [6:0]            s1_btb_pc_fold;
  logic                  s1_btb_pb;
  logic [3:0][6:0]       s1_idx_tk_btb;
  logic [3:0][6:0]       s1_sram_rd_idx;

  logic [30:0]           other_pc_next;
  logic [CORE_PHR_W-1:0] other_phr_next;
  fh_bundle_t            other_fh_next;
  logic [3:0][6:0]       sram_rd_idx_other;

  assign s1_fh_nt = fh_bundle_step(spec_fh_q, spec_ghr_q[7], spec_ghr_q[15],
                                   spec_ghr_q[35], spec_ghr_q[39], spec_ghr_q[79], 1'b0);
  assign s1_fh_tk = fh_bundle_step(spec_fh_q, spec_ghr_q[7], spec_ghr_q[15],
                                   spec_ghr_q[35], spec_ghr_q[39], spec_ghr_q[79], 1'b1);

  assign s1_idx_nt     = calc_tage_idx(s1_fall_thru_pc[13:0], s1_fh_nt.i8, s1_fh_nt.i16,
                                       s1_fh_nt.i36, s1_fh_nt.i80, {spec_phr_q[CORE_PHR_W-2:0], 1'b0});
  assign s1_idx_tk_ras = calc_tage_idx(ras_top_val[13:0], s1_fh_tk.i8, s1_fh_tk.i16,
                                       s1_fh_tk.i36, s1_fh_tk.i80,
                                       {spec_phr_q[CORE_PHR_W-2:0], ras_top_val[1] ^ ras_top_val[4]});

  assign s1_hist_tk_base[0] = s1_fh_tk.i8  ^ {spec_phr_q[5:0], 1'b0};
  assign s1_hist_tk_base[1] = s1_fh_tk.i16 ^ spec_phr_q[12:6];
  assign s1_hist_tk_base[2] = s1_fh_tk.i36 ^ spec_phr_q[8:2];
  assign s1_hist_tk_base[3] = s1_fh_tk.i80 ^ spec_phr_q[14:8];

  assign s1_btb_pc_fold   = s1_ubtb_tgt[6:0] ^ s1_ubtb_tgt[13:7];
  assign s1_btb_pb        = s1_ubtb_tgt[1] ^ s1_ubtb_tgt[4];
  assign s1_idx_tk_btb[0] = s1_btb_pc_fold ^ s1_hist_tk_base[0] ^ {6'd0, s1_btb_pb};
  assign s1_idx_tk_btb[1] = s1_btb_pc_fold ^ s1_hist_tk_base[1];
  assign s1_idx_tk_btb[2] = s1_btb_pc_fold ^ s1_hist_tk_base[2];
  assign s1_idx_tk_btb[3] = s1_btb_pc_fold ^ s1_hist_tk_base[3];

  assign s1_sram_rd_idx   = s1_pred_o.pred_taken
                            ? ((s1_ubtb_type == CFI_RET) ? s1_idx_tk_ras : s1_idx_tk_btb)
                            : s1_idx_nt;

  always_comb begin
    other_pc_next    = pc_q;
    other_phr_next   = spec_phr_q;
    other_fh_next    = spec_fh_q;

    pc_next          = pc_q;
    spec_ghr_next    = spec_ghr_q;
    spec_phr_next    = spec_phr_q;
    spec_fh_next     = spec_fh_q;
    spec_br_cnt_next = spec_br_cnt_q;

    if (do_trap_raw || do_br_redir_raw || do_ifu_raw) begin
      // Cycle 0 of external redirect: stall fetch 1 cycle while target/history latches cleanly
    end else if (do_trap_rec) begin
      other_pc_next    = rec_pc_q;
      other_phr_next   = arch_phr_next;
      other_fh_next    = arch_fh_next;
      pc_next          = rec_pc_q;
      spec_ghr_next    = arch_ghr_next;
      spec_phr_next    = arch_phr_next;
      spec_fh_next     = arch_fh_next;
      spec_br_cnt_next = arch_br_cnt_next;
    end else if (do_br_redir) begin
      other_pc_next    = br_tgt_hw;
      other_phr_next   = rec_post_phr;
      other_fh_next    = fh_from_ghr(rec_post_ghr);
      pc_next          = br_tgt_hw;
      spec_ghr_next    = rec_post_ghr;
      spec_phr_next    = rec_post_phr;
      spec_fh_next     = other_fh_next;
      spec_br_cnt_next = br_rec_meta_hist_q[34:30] + 5'd1;
    end else if (do_ifu_rec) begin
      other_pc_next    = rec_pc_q;
      other_phr_next   = spec_phr_q;
      other_fh_next    = spec_fh_q;
      pc_next          = rec_pc_q;
      // Keep spec history consistent (next br_redir/trap_flush snaps exact if cold-miss shifted)
      spec_ghr_next    = spec_ghr_q;
      spec_phr_next    = spec_phr_q;
      spec_fh_next     = spec_fh_q;
      spec_br_cnt_next = spec_br_cnt_q;
    end else if (s3_override_o) begin
      logic s3_pb;
      s3_pb            = phr_in_bit(s3_final_taken, s3_final_tgt[4], s3_final_tgt[1]);
      other_pc_next    = s3_next_pc;
      other_phr_next   = {s3_pre_phr_q[CORE_PHR_W-2:0], s3_pb};
      other_fh_next    = fh_bundle_step(s3_pre_fh_q, s3_pre_ghr_q[7], s3_pre_ghr_q[15],
                                        s3_pre_ghr_q[35], s3_pre_ghr_q[39], s3_pre_ghr_q[79],
                                        s3_final_taken);
      pc_next          = s3_next_pc;
      spec_ghr_next    = {s3_pre_ghr_q[CORE_GHR_W-2:0], s3_final_taken};
      spec_phr_next    = other_phr_next;
      spec_fh_next     = other_fh_next;
      spec_br_cnt_next = s3_pre_br_cnt_q + 5'd1;
    end else if (s1_fire) begin
      logic s1_pb;
      s1_pb            = phr_in_bit(s1_pred_o.pred_taken, s1_pred_o.pred_target[4],
                                    s1_pred_o.pred_target[1]);
      pc_next          = s1_next_pc;
      spec_ghr_next    = {spec_ghr_q[CORE_GHR_W-2:0], s1_pred_o.pred_taken};
      spec_phr_next    = {spec_phr_q[CORE_PHR_W-2:0], s1_pb};
      spec_fh_next     = s1_pred_o.pred_taken ? s1_fh_tk : s1_fh_nt;
      spec_br_cnt_next = spec_br_cnt_q + 5'd1;
    end
  end

  // Hash calculations (s1_fire uses pre-XORed indices parallel with uBTB -> cuts TAGE SRAM csb1!)
  assign sram_rd_idx_other = calc_tage_idx(other_pc_next[13:0], other_fh_next.i8, other_fh_next.i16,
                                           other_fh_next.i36, other_fh_next.i80, other_phr_next);
  assign sram_rd_idx       = s1_fire ? s1_sram_rd_idx : sram_rd_idx_other;
  assign s2_tage_tag = s2_tage_tag_q;
  assign tr_tage_idx = calc_tage_idx(train_i.start_pc[13:0], arch_fh_q.i8, arch_fh_q.i16,
                                     arch_fh_q.i36, arch_fh_q.i80, arch_phr_q);
  assign tr_tage_tag = calc_tage_tag(train_i.start_pc[9:0], arch_fh_q.t16a, arch_fh_q.t16b,
                                     arch_fh_q.t36a, arch_fh_q.t36b, arch_fh_q.t80a,
                                     arch_fh_q.t80b, arch_ghr_q[7:0]);

  assign s2_it_idx   = calc_ittage_idx(s2_s1_pred_q.start_pc[4:0], s2_pre_fh_q.it16i,
                                       s2_pre_fh_q.it40i, s2_pre_ghr_q[5:0], s2_pre_phr_q[13:0]);
  assign s2_it_tag   = calc_ittage_tag(s2_s1_pred_q.start_pc[8:0], s2_pre_fh_q.t16b,
                                       s2_pre_fh_q.it40t, s2_pre_ghr_q[5:0], s2_pre_phr_q[14:0]);
  assign tr_it_idx   = calc_ittage_idx(train_i.start_pc[4:0], arch_fh_q.it16i, arch_fh_q.it40i,
                                       arch_ghr_q[5:0], arch_phr_q[13:0]);
  assign tr_it_tag   = calc_ittage_tag(train_i.start_pc[8:0], arch_fh_q.t16b, arch_fh_q.it40t,
                                       arch_ghr_q[5:0], arch_phr_q[14:0]);

  // ==========================================================================
  // 9. Sequential State & Pipeline Registers
  // ==========================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pc_q           <= RESET_PC[31:1];
      arch_ghr_q     <= '0;
      arch_phr_q     <= '0;
      arch_fh_q      <= '0;
      arch_br_cnt_q  <= 5'd0;
      spec_ghr_q     <= '0;
      spec_phr_q     <= '0;
      spec_fh_q      <= '0;
      spec_br_cnt_q  <= 5'd0;
      s2_valid_q      <= 1'b0;
      s3_valid_q      <= 1'b0;
      s3_s2_diff_q    <= 1'b0;
      trap_rec_pend_q <= 1'b0;
      br_rec_pend_q   <= 1'b0;
      ifu_rec_pend_q  <= 1'b0;
    end else begin
      pc_q           <= pc_next;
      arch_ghr_q     <= arch_ghr_next;
      arch_phr_q     <= arch_phr_next;
      arch_fh_q      <= arch_fh_next;
      arch_br_cnt_q  <= arch_br_cnt_next;
      spec_ghr_q     <= spec_ghr_next;
      spec_phr_q     <= spec_phr_next;
      spec_fh_q      <= spec_fh_next;
      spec_br_cnt_q  <= spec_br_cnt_next;
      if (do_trap_raw) begin
        trap_rec_pend_q <= 1'b1;
        br_rec_pend_q   <= 1'b0;
        ifu_rec_pend_q  <= 1'b0;
      end else if (do_br_redir_raw) begin
        trap_rec_pend_q <= 1'b0;
        br_rec_pend_q   <= 1'b1;
        ifu_rec_pend_q  <= 1'b0;
      end else if (do_ifu_raw) begin
        trap_rec_pend_q <= 1'b0;
        br_rec_pend_q   <= 1'b0;
        ifu_rec_pend_q  <= 1'b1;
      end else begin
        trap_rec_pend_q <= 1'b0;
        br_rec_pend_q   <= 1'b0;
        ifu_rec_pend_q  <= 1'b0;
      end

      if (BPU_PROFILE != 0) begin
        // s1 -> s2 valid
        if (ext_redir || s3_override_o) begin
          s2_valid_q <= 1'b0;
        end else begin
          s2_valid_q <= s1_fire;
        end
        // s2 -> s3 valid + deferred s2_diff flag (drains even when ftq_ready_i == 0!)
        if (ext_redir || s3_override_o) begin
          s3_valid_q   <= 1'b0;
          s3_s2_diff_q <= 1'b0;
        end else begin
          s3_valid_q   <= s2_valid_q;
          s3_s2_diff_q <= s2_valid_q && s2_diff;
        end
      end else begin
        s2_valid_q   <= 1'b0;
        s3_valid_q   <= 1'b0;
        s3_s2_diff_q <= 1'b0;
      end
    end
  end

  // Pipeline data registers (no async reset -> compact dfxtp_2)
  always_ff @(posedge clk_i) begin
    if (do_trap_raw) begin
      rec_pc_q <= trap_flush_i.flush_pc[31:1];
    end else if (do_ifu_raw) begin
      rec_pc_q <= ifu_redir_pc_i[31:1];
    end
    if (do_br_redir_raw) begin
      br_rec_tgt_hw_q    <= br_redir_i.target_pc[31:1];
      br_rec_taken_q     <= br_redir_i.actual_taken;
      br_rec_cfi_type_q  <= br_redir_i.cfi_type;
      br_rec_meta_hist_q <= br_recover_meta_i[58:24];
      br_rec_ras_tos_q   <= br_recover_ras_tos_i;
      br_rec_ras_top_q   <= br_recover_ras_top_i;
      br_rec_arch_ghr_q  <= arch_ghr_next;
      br_rec_arch_phr_q  <= arch_phr_next;
      br_rec_arch_cnt_q  <= arch_br_cnt_next;
    end
    if ((BPU_PROFILE != 0) && s1_fire) begin
      s2_s1_pred_q    <= s1_pred_o;
      s2_pre_ghr_q    <= spec_ghr_q;
      s2_pre_phr_q    <= spec_phr_q;
      s2_pre_fh_q     <= spec_fh_q;
      s2_pre_br_cnt_q <= spec_br_cnt_q;
      s2_tage_tag_q   <= calc_tage_tag(pc_q[9:0], spec_fh_q.t16a, spec_fh_q.t16b,
                                       spec_fh_q.t36a, spec_fh_q.t36b, spec_fh_q.t80a,
                                       spec_fh_q.t80b, spec_ghr_q[7:0]);
    end
    if ((BPU_PROFILE != 0) && s2_valid_q && !ext_redir && !s3_override_o) begin
      s3_s2_pred_q    <= s2_pred_stage;
      s3_pre_ghr_q    <= s2_pre_ghr_q;
      s3_pre_phr_q    <= s2_pre_phr_q;
      s3_pre_fh_q     <= s2_pre_fh_q;
      s3_pre_br_cnt_q <= s2_pre_br_cnt_q;
    end
  end

  // ==========================================================================
  // 10. Sub-Module Instantiations
  // ==========================================================================
  core_bpu_ubtb #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_ubtb (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .s1_fire_i       (s1_fire),
    .s1_pc_i         (pc_q),
    .s1_hit_o        (s1_ubtb_hit),
    .s1_cfi_offset_o (s1_ubtb_off),
    .s1_cfi_is_rvc_o (s1_ubtb_rvc),
    .s1_cfi_type_o   (s1_ubtb_type),
    .s1_target_o     (s1_ubtb_tgt),
    .s1_taken_o      (s1_ubtb_taken),
    .s2_pc_i         (s2_s1_pred_q.start_pc),
    .s2_hit_o        (s2_ftb_hit),
    .s2_cfi_offset_o (s2_ftb_off),
    .s2_cfi_is_rvc_o (s2_ftb_rvc),
    .s2_cfi_type_o   (s2_ftb_type),
    .s2_target_o     (s2_ftb_tgt),
    .s2_taken_o      (s2_ftb_taken),
    .train_i         (train_i)
  );

  logic        s1_ras_push;
  logic        s1_ras_pop;
  logic [2:0]  s1_call_delta;
  logic [4:0]  s1_call_lo_sum;
  logic [30:0] s1_ras_push_pc;
  logic        s3_ras_push;
  logic        s3_ras_pop;
  logic [30:0] s3_ras_push_pc;

  assign s1_ras_push    = s1_fire && s1_pred_o.cfi_valid && s1_pred_o.pred_taken &&
                          (s1_pred_o.cfi_type == CFI_CALL);
  assign s1_ras_pop     = s1_fire && s1_pred_o.cfi_valid && s1_pred_o.pred_taken &&
                          (s1_pred_o.cfi_type == CFI_RET);
  // Carry-select call_ret_pc sharing s1_pc_line_p1 (4-bit adder + 2:1 mux vs 31-bit ripple adder!)
  assign s1_call_delta  = {1'b0, s1_pred_o.cfi_offset} + (s1_pred_o.cfi_is_rvc ? 3'd1 : 3'd2);
  assign s1_call_lo_sum = {1'b0, pc_q[3:0]} + {2'b00, s1_call_delta};
  assign s1_ras_push_pc = {(s1_call_lo_sum[4] ? s1_pc_line_p1 : pc_q[30:4]), s1_call_lo_sum[3:0]};

  assign s3_ras_push    = s3_s2_pred_q.cfi_valid && s3_final_taken &&
                          (s3_s2_pred_q.cfi_type == CFI_CALL);
  assign s3_ras_pop     = s3_s2_pred_q.cfi_valid && s3_final_taken &&
                          (s3_s2_pred_q.cfi_type == CFI_RET);
  assign s3_ras_push_pc = call_ret_pc(s3_s2_pred_q.start_pc, s3_s2_pred_q.cfi_offset,
                                      s3_s2_pred_q.cfi_is_rvc);

  core_bpu_ras u_ras (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .ras_tos_o               (ras_tos),
    .ras_top_val_o           (ras_top_val),
    .s1_push_i               (s1_ras_push),
    .s1_push_pc_i            (s1_ras_push_pc),
    .s1_pop_i                (s1_ras_pop),
    .s2_ovr_i                (1'b0),
    .s2_pre_tos_i            (3'd0),
    .s2_pre_top_i            (31'd0),
    .s2_push_i               (1'b0),
    .s2_push_pc_i            (31'd0),
    .s2_pop_i                (1'b0),
    .s3_ovr_i                (s3_override_o),
    .s3_pre_tos_i            (s3_s2_pred_q.ras_tos),
    .s3_pre_top_i            (s3_s2_pred_q.ras_top_val),
    .s3_push_i               (s3_ras_push),
    .s3_push_pc_i            (s3_ras_push_pc),
    .s3_pop_i                (s3_ras_pop),
    .br_redir_mispred_i      (do_br_redir),
    .br_redir_cfi_type_i     (br_rec_cfi_type_q),
    .br_redir_actual_taken_i (br_rec_taken_q),
    .br_recover_tos_i        (br_rec_ras_tos_q),
    .br_recover_top_i        (br_rec_ras_top_q),
    .trap_flush_i            (do_trap_rec),
    .train_i                 (train_i)
  );

  core_bpu_tage_scl #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_tage_scl (
    .clk_i               (clk_i),
    .rst_ni              (rst_ni),
    .s1_pc_i             (pc_q),
    .s1_base_pred_o      (s1_base_pred),
    .sram_rd_en_i        (1'b1),
    .sram_rd_idx_i       (sram_rd_idx),
    .s2_valid_i          (s2_active),
    .s2_is_br_i          (s2_cfi_valid && (s2_cfi_type == CFI_BR)),
    .s2_pc_i             (s2_s1_pred_q.start_pc),
    .s2_tage_tag_i       (s2_tage_tag),
    .s2_ghr_lo_i         (s2_pre_ghr_q[11:0]),
    .s2_pred_taken_o     (s2_tage_scl_taken),
    .s2_tage_prov_o      (s2_tage_prov),
    .s2_tage_prov_ctr_o  (s2_tage_prov_ctr),
    .s2_tage_prov_pred_o (s2_tage_prov_pred),
    .s2_tage_alt_pred_o  (s2_tage_alt_pred),
    .s2_tage_pred_o      (s2_tage_pred),
    .s2_tage_u_vec_o     (s2_tage_u_vec),
    .s2_loop_use_o       (s2_loop_use),
    .s2_loop_pred_o      (s2_loop_pred),
    .s3_advance_i        (s2_active),
    .s3_flush_i          (ext_redir || s3_override_o),
    .s3_sc_flip_o        (s3_sc_flip),
    .s3_sc_used_o        (s3_sc_used),
    .s3_sc_pred_o        (s3_sc_pred),
    .s3_sc_low_conf_o    (s3_sc_low_conf),
    .loop_recover_i      (do_trap_rec || do_br_redir),
    .train_i             (train_i),
    .train_tage_idx_i    (tr_tage_idx),
    .train_tage_tag_i    (tr_tage_tag),
    .arch_ghr_lo_i       (arch_ghr_q[11:0]),
    .mbist_en_i          (mbist_en_i),
    .mbist_csb0_i        (mbist_csb0_i),
    .mbist_web0_i        (mbist_web0_i),
    .mbist_wmask0_i      (mbist_wmask0_i),
    .mbist_addr0_i       (mbist_addr0_i),
    .mbist_din0_i        (mbist_din0_i),
    .mbist_csb1_i        (mbist_csb1_i),
    .mbist_addr1_i       (mbist_addr1_i),
    .mbist_rd_p1_i       (mbist_rd_p1_i),
    .mbist_rdata_o       (mbist_rdata_o)
  );

  core_bpu_ittage #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_ittage (
    .clk_i         (clk_i),
    .rst_ni        (rst_ni),
    .s2_valid_i    (s2_active),
    .s2_is_ind_i   (s2_cfi_valid && (s2_cfi_type == CFI_IND) && s2_final_taken),
    .s2_idx_i      (s2_it_idx),
    .s2_tag_i      (s2_it_tag),
    .s3_advance_i  (s2_active),
    .s3_flush_i    (ext_redir || s3_override_o),
    .s3_hit_o      (s3_it_hit),
    .s3_target_o   (s3_it_tgt),
    .s3_prov_o     (s3_it_prov),
    .s3_prov_ctr_o (s3_it_prov_ctr),
    .s3_u_vec_o    (s3_it_u_vec),
    .train_i       (train_i),
    .train_idx_i   (tr_it_idx),
    .train_tag_i   (tr_it_tag)
  );

  // ==========================================================================
  // 11. Simulation-Only O(1) Folded History Mathematical Invariant Assertions
  // ==========================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No checks during reset
    end else begin
      if (spec_fh_q !== fh_from_ghr(spec_ghr_q)) begin
        $error("[core_bpu] FATAL: spec_fh_q drifted from fh_from_ghr(spec_ghr_q)!");
        $fatal(1);
      end
      if (arch_fh_q !== fh_from_ghr(arch_ghr_q)) begin
        $error("[core_bpu] FATAL: arch_fh_q drifted from fh_from_ghr(arch_ghr_q)!");
        $fatal(1);
      end
      if (s1_fall_thru_pc !== fall_thru_pc(pc_q[30:1])) begin
        $error("[core_bpu] FATAL: s1_fall_thru_pc mismatch!");
        $fatal(1);
      end
      if (s1_ras_push_pc !== call_ret_pc(pc_q, s1_pred_o.cfi_offset, s1_pred_o.cfi_is_rvc)) begin
        $error("[core_bpu] FATAL: s1_ras_push_pc mismatch!");
        $fatal(1);
      end
      if (sram_rd_idx !== calc_tage_idx(pc_next[13:0], spec_fh_next.i8, spec_fh_next.i16,
                                        spec_fh_next.i36, spec_fh_next.i80, spec_phr_next)) begin
        $error("[core_bpu] FATAL: pre-XOR sram_rd_idx mismatch!");
        $fatal(1);
      end
    end
  end
`endif

  logic unused_ok;
  assign unused_ok = &{1'b0, RESET_PC[0], ifu_redir_pc_i[0], s2_ftb_taken,
                       s1_ubtb_tgt[30:14], ras_top_val[30:14],
                       other_pc_next[30:14], s1_fall_thru_pc[30:14],
                       s3_pre_phr_q[15], rec_pre_ghr[79], rec_pre_phr[15],
                       rec_delta_full[4],
                       br_redir_i.chkpt_id, br_redir_i.chkpt_mask, br_redir_i.rob_idx,
                       br_redir_i.ftq_idx, br_redir_i.ftq_offset, br_redir_i.is_rvc,
                       br_redir_i.target_pc[0],
                       br_recover_meta_i[63:59], br_recover_meta_i[23:0],
                       trap_flush_i.flush_pc[0], trap_flush_i.sfence_valid,
                       trap_flush_i.sfence_scope, trap_flush_i.sfence_asid,
                       trap_flush_i.sfence_vaddr, trap_flush_i.fencei_valid};

endmodule
