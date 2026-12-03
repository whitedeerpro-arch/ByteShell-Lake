// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A (v1.4): 8 KB OpenRAM 3-Stage Overriding DataTAGE + SRAM-FTB BPU
//   - BPU_PROFILE = 0 (Lite): s1 16-entry uBTB + 512x2b Base Bimodal + 16-entry RAS
//                             (s2_override_o = 0, s3_override_o = 0, 0 BPU SRAMs)
//   - BPU_PROFILE = 1 (Full, 8.0 KB OpenRAM = 4x1KB TAGE + 2x2KB SRAM-FTB):
//       s1 (B0, 0-bubble)        : 16-entry FA uBTB + 16-entry RAS peek + parallel OpenRAM Port 1 launch
//       s2 (B1, deferred to s3)  : 512-entry Full-64b OpenRAM SRAM-FTB (2x2KB, 0% aliasing)
//                                  + 4x512x16b Packed TAGE {6, 16, 44, 128} (4x1KB) + 16-entry Loop
//       s3 (B2, 2-cycle override): 6-table DataSC + Mini-MP SC
//                                  (Bias + G1 + Mini-MP[32x6b LHT + Blurry6] + IMLI + RAS + DataMerged)
//                                  + 3x32 ITTAGE {6, 16, 40} (CFI_IND + CFI_ICALL)
//   - O(1) Incremental Folded History CSR + Exact 128-bit GHR / 16-bit PHR / 16-entry RAS / IMLI / Blurry
//     recovery unified across s3_override, IFU F2 ifu_redir, EX0 br_redir, and drained trap_flush!
//
// Synthesis compatibility: Verilator 4.028 (-Wall), sv2v + Yosys 0.38, VCS 2018.09.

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
  input  logic [2:0]                  ifu_redir_cfi_type_i,

  input  br_redir_t                   br_redir_i,
  input  logic [CORE_RAS_W-1:0]       br_recover_ras_tos_i,
  input  logic [30:0]                 br_recover_ras_top_i,
  input  logic [30:0]                 br_recover_call_pc_i,
  input  logic [CORE_BPU_META_W-1:0]  br_recover_meta_i,
  input  logic                        ftq_train_busy_i,

  input  trap_flush_t                 trap_flush_i,
  input  bpu_train_t                  train_i,

  // 1-Cycle Flopped Backend Writeback Digest Bus (13 wires -> pred-lab DataSC, zero PRF read ports!)
  input  logic                        wb_dig_valid_i,
  input  logic                        wb_dig_is_load_i,
  input  logic                        wb_dig_is_a0_i,
  input  logic [9:0]                  wb_dig_data_i,

  // Timing-Safe MBIST Sideband (6 BPU OpenRAMs: [3:0]=4x1KB TAGE T1..T4, [5:4]=2x2KB SRAM-FTB HI/LO)
  input  logic                        mbist_en_i,
  input  logic                        mbist_csb0_2k_i,
  input  logic                        mbist_csb0_1k_i,
  input  logic                        mbist_web0_i,
  input  logic [3:0]                  mbist_wmask0_i,
  input  logic [8:0]                  mbist_addr0_i,
  input  logic [31:0]                 mbist_din0_i,
  input  logic                        mbist_csb1_2k_i,
  input  logic                        mbist_csb1_1k_i,
  input  logic [8:0]                  mbist_addr1_i,
  input  logic                        mbist_rd_p1_i,
  output logic [5:0][31:0]            mbist_rdata_o
);

  // ==========================================================================
  // 1. O(1) Incremental Folded History CSR Bundle (109 bits total)
  //    TAGE {6, 16, 44, 128} (9-bit idx, 11-bit tag) + ITTAGE {6, 16, 40}
  // ==========================================================================
  typedef struct packed {
    logic [8:0]  i16;   // L=16,  W=9  (16%9=7)   -- also reused by ITTAGE IT2 tag!
    logic [10:0] t16a;  // L=16,  W=11 (16%11=5)
    logic [9:0]  t16b;  // L=16,  W=10 (16%10=6)
    logic [8:0]  i44;   // L=44,  W=9  (44%9=8)
    logic [10:0] t44a;  // L=44,  W=11 (44%11=0)
    logic [9:0]  t44b;  // L=44,  W=10 (44%10=4)
    logic [8:0]  i128;  // L=128, W=9  (128%9=2)
    logic [10:0] t128a; // L=128, W=11 (128%11=7)
    logic [9:0]  t128b; // L=128, W=10 (128%10=8)
    logic [4:0]  it16i; // L=16,  W=5  (16%5=1)
    logic [4:0]  it40i; // L=40,  W=5  (40%5=0)
    logic [8:0]  it40t; // L=40,  W=9  (40%9=4)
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

  // Helper: PHR input bit (100% consistent across s1/s2/s3, br_redir, ifu_redir, train)
  function automatic logic phr_in_bit(
    input logic taken,
    input logic tgt_b4,
    input logic tgt_b1
  );
    phr_in_bit = taken ? (tgt_b1 ^ tgt_b4) : 1'b0;
  endfunction

  // O(1) incremental step for 11-bit, 10-bit, 9-bit, 5-bit folded histories
  function automatic logic [10:0] fh11_step(
    input logic [10:0] cur,
    input logic        in_b,
    input logic        out_b,
    input logic [3:0]  out_pos
  );
    logic [10:0] nxt;
    nxt          = {cur[9:0], cur[10]};
    nxt[0]       = nxt[0] ^ in_b;
    nxt[out_pos] = nxt[out_pos] ^ out_b;
    fh11_step    = nxt;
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
    input logic       g15,
    input logic       g39,
    input logic       g43,
    input logic       g127,
    input logic       in_b
  );
    fh_bundle_t nxt;
    nxt.i16   = fh9_step (cur.i16,   in_b, g15,  4'd7);
    nxt.t16a  = fh11_step(cur.t16a,  in_b, g15,  4'd5);
    nxt.t16b  = fh10_step(cur.t16b,  in_b, g15,  4'd6);
    nxt.i44   = fh9_step (cur.i44,   in_b, g43,  4'd8);
    nxt.t44a  = fh11_step(cur.t44a,  in_b, g43,  4'd0);
    nxt.t44b  = fh10_step(cur.t44b,  in_b, g43,  4'd4);
    nxt.i128  = fh9_step (cur.i128,  in_b, g127, 4'd2);
    nxt.t128a = fh11_step(cur.t128a, in_b, g127, 4'd7);
    nxt.t128b = fh10_step(cur.t128b, in_b, g127, 4'd8);
    nxt.it16i = fh5_step (cur.it16i, in_b, g15,  3'd1);
    nxt.it40i = fh5_step (cur.it40i, in_b, g39,  3'd0);
    nxt.it40t = fh9_step (cur.it40t, in_b, g39,  4'd4);
    fh_bundle_step = nxt;
  endfunction

  // Full 128-bit GHR fold (used ONLY on EX0 br_redir / IFU ifu_redir recovery & sim invariant check)
  function automatic fh_bundle_t fh_from_ghr(input logic [CORE_GHR_W-1:0] g);
    fh_bundle_t f;
    f = '0;
    for (int i = 0; i < 16;  i = i + 1) f.i16[i % 9]    = f.i16[i % 9]    ^ g[i];
    for (int i = 0; i < 16;  i = i + 1) f.t16a[i % 11]  = f.t16a[i % 11]  ^ g[i];
    for (int i = 0; i < 16;  i = i + 1) f.t16b[i % 10]  = f.t16b[i % 10]  ^ g[i];
    for (int i = 0; i < 44;  i = i + 1) f.i44[i % 9]    = f.i44[i % 9]    ^ g[i];
    for (int i = 0; i < 44;  i = i + 1) f.t44a[i % 11]  = f.t44a[i % 11]  ^ g[i];
    for (int i = 0; i < 44;  i = i + 1) f.t44b[i % 10]  = f.t44b[i % 10]  ^ g[i];
    for (int i = 0; i < 128; i = i + 1) f.i128[i % 9]   = f.i128[i % 9]   ^ g[i];
    for (int i = 0; i < 128; i = i + 1) f.t128a[i % 11] = f.t128a[i % 11] ^ g[i];
    for (int i = 0; i < 128; i = i + 1) f.t128b[i % 10] = f.t128b[i % 10] ^ g[i];
    for (int i = 0; i < 16;  i = i + 1) f.it16i[i % 5]  = f.it16i[i % 5]  ^ g[i];
    for (int i = 0; i < 40;  i = i + 1) f.it40i[i % 5]  = f.it40i[i % 5]  ^ g[i];
    for (int i = 0; i < 40;  i = i + 1) f.it40t[i % 9]  = f.it40t[i % 9]  ^ g[i];
    fh_from_ghr = f;
  endfunction

  // 9-bit TAGE indices (512 entries/table) & 11-bit TAGE tags
  function automatic logic [3:0][8:0] calc_tage_idx(
    input logic [17:0]           pc_lo,
    input logic [8:0]            i16,
    input logic [8:0]            i44,
    input logic [8:0]            i128,
    input logic [5:0]            ghr_lo6,
    input logic [CORE_PHR_W-1:0] phr
  );
    logic [3:0][8:0] res;
    logic [8:0]      pc_fold;
    pc_fold = pc_lo[8:0] ^ pc_lo[17:9];
    res[0]  = pc_fold ^ {ghr_lo6[2:0], ghr_lo6} ^ phr[8:0];
    res[1]  = pc_fold ^ i16                     ^ phr[15:7];
    res[2]  = pc_fold ^ i44                     ^ phr[11:3];
    res[3]  = pc_fold ^ i128                    ^ phr[14:6];
    calc_tage_idx = res;
  endfunction

  function automatic logic [3:0][10:0] calc_tage_tag(
    input logic [10:0] pc_lo,
    input logic [10:0] t16a,
    input logic [9:0]  t16b,
    input logic [10:0] t44a,
    input logic [9:0]  t44b,
    input logic [10:0] t128a,
    input logic [9:0]  t128b,
    input logic [5:0]  ghr_lo6
  );
    logic [3:0][10:0] res;
    res[0] = pc_lo ^ {5'd0, ghr_lo6} ^ {4'd0, ghr_lo6, 1'b0};
    res[1] = pc_lo ^ t16a            ^ {t16b, 1'b0};
    res[2] = pc_lo ^ t44a            ^ {t44b, 1'b0};
    res[3] = pc_lo ^ t128a           ^ {t128b, 1'b0};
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
    input logic [8:0]  i16,
    input logic [8:0]  it40t,
    input logic [5:0]  ghr_lo6,
    input logic [14:0] phr_lo
  );
    logic [2:0][8:0] res;
    res[0] = pc_lo ^ {3'd0, ghr_lo6} ^ {phr_lo[5:0], 3'b000};
    res[1] = pc_lo ^ i16             ^ phr_lo[10:2];
    res[2] = pc_lo ^ it40t           ^ phr_lo[14:6];
    calc_ittage_tag = res;
  endfunction

  // Innermost-Loop Iteration (IMLI) counter step helper
  function automatic logic [19:0] imli_step(
    input logic [7:0]  cur_cnt,
    input logic [11:0] cur_pc,
    input logic        is_br,
    input logic        taken,
    input logic [30:0] start_pc,
    input logic [30:0] target_pc
  );
    logic [7:0]  nxt_cnt;
    logic [11:0] nxt_pc;
    nxt_cnt = cur_cnt;
    nxt_pc  = cur_pc;
    if (is_br) begin
      if (taken && (target_pc < start_pc)) begin
        if (start_pc[11:0] == cur_pc) begin
          nxt_cnt = (cur_cnt == 8'hFF) ? 8'hFF : (cur_cnt + 8'd1);
        end else begin
          nxt_pc  = start_pc[11:0];
          nxt_cnt = 8'd1;
        end
      end else if (!taken && (start_pc[11:0] == cur_pc)) begin
        nxt_cnt = 8'd0;
      end
    end
    imli_step = {nxt_pc, nxt_cnt};
  endfunction

  // M3 Blurry Path coarse region signature step (64B region pc[10:5], shifts only on region change!)
  function automatic logic [5:0] blurry_step(
    input logic [5:0] cur_b,
    input logic [5:0] coarse_pc
  );
    if (coarse_pc != cur_b) begin
      blurry_step = {cur_b[4:0], cur_b[5]} ^ coarse_pc;
    end else begin
      blurry_step = cur_b;
    end
  endfunction

  // ==========================================================================
  // 2. Architectural (Committed) & Speculative PC + History + IMLI + Blurry State
  // ==========================================================================
  logic [30:0]           pc_q;
  logic [30:0]           pc_next;

  // Committed architectural history (updated strictly in-order on train_i.valid)
  logic [CORE_GHR_W-1:0] arch_ghr_q;
  logic [CORE_PHR_W-1:0] arch_phr_q;
  fh_bundle_t            arch_fh_q;
  logic [4:0]            arch_br_cnt_q;
  logic [7:0]            arch_imli_q;
  logic [11:0]           arch_imli_pc_q;
  logic [5:0]            arch_blurry_q;

  logic [CORE_GHR_W-1:0] arch_ghr_next;
  logic [CORE_PHR_W-1:0] arch_phr_next;
  fh_bundle_t            arch_fh_next;
  logic [4:0]            arch_br_cnt_next;
  logic [7:0]            arch_imli_next;
  logic [11:0]           arch_imli_pc_next;
  logic [5:0]            arch_blurry_next;

  // Speculative history at s1 front
  logic [CORE_GHR_W-1:0] spec_ghr_q;
  logic [CORE_PHR_W-1:0] spec_phr_q;
  fh_bundle_t            spec_fh_q;
  logic [4:0]            spec_br_cnt_q;
  logic [7:0]            spec_imli_q;
  logic [11:0]           spec_imli_pc_q;
  logic [5:0]            spec_blurry_q;

  logic [CORE_GHR_W-1:0] spec_ghr_next;
  logic [CORE_PHR_W-1:0] spec_phr_next;
  fh_bundle_t            spec_fh_next;
  logic [4:0]            spec_br_cnt_next;
  logic [7:0]            spec_imli_next;
  logic [11:0]           spec_imli_pc_next;
  logic [5:0]            spec_blurry_next;

  // Backend Writeback Data Digest State (pred-lab ck_deploy_4kb LoadVal + a0 + Seq-RBias!)
  logic [9:0]            wb_load_dig_q;
  logic [2:0]            wb_load_fresh_q;
  logic [9:0]            wb_a0_dig_q;
  logic [2:0]            wb_a0_fresh_q;
  logic                  wb_seq_valid_q;
  logic [5:0]            wb_seq_ring0_q;
  logic [5:0]            wb_seq_ring1_q;

  // Committed history step (every retiring FTQ block advances arch history by 1 bit)
  logic tr_taken_bit;
  logic tr_phr_bit;

  assign tr_taken_bit = train_i.cfi_valid && train_i.actual_taken;
  assign tr_phr_bit   = phr_in_bit(tr_taken_bit, train_i.actual_target[4], train_i.actual_target[1]);

  always_comb begin
    logic [19:0] arch_imli_res;
    arch_ghr_next     = arch_ghr_q;
    arch_phr_next     = arch_phr_q;
    arch_fh_next      = arch_fh_q;
    arch_br_cnt_next  = arch_br_cnt_q;
    arch_imli_next    = arch_imli_q;
    arch_imli_pc_next = arch_imli_pc_q;
    arch_blurry_next  = arch_blurry_q;
    if (train_i.valid) begin
      arch_ghr_next    = {arch_ghr_q[CORE_GHR_W-2:0], tr_taken_bit};
      arch_phr_next    = {arch_phr_q[CORE_PHR_W-2:0], tr_phr_bit};
      arch_fh_next     = fh_bundle_step(arch_fh_q, arch_ghr_q[15], arch_ghr_q[39],
                                        arch_ghr_q[43], arch_ghr_q[127], tr_taken_bit);
      arch_br_cnt_next = arch_br_cnt_q + 5'd1;
      arch_imli_res    = imli_step(arch_imli_q, arch_imli_pc_q,
                                   train_i.cfi_valid && (train_i.cfi_type == CFI_BR),
                                   train_i.actual_taken, train_i.start_pc, train_i.actual_target);
      arch_imli_pc_next = arch_imli_res[19:8];
      arch_imli_next    = arch_imli_res[7:0];
      arch_blurry_next  = blurry_step(arch_blurry_q, train_i.start_pc[10:5]);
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
  logic [7:0]            s2_pre_imli_q;
  logic [11:0]           s2_pre_imli_pc_q;
  logic [5:0]            s2_pre_blurry_q;
  logic [5:0]            s2_ras_hash_q;
  logic [3:0][10:0]      s2_tage_tag_q;
  logic                  s2_data_valid_q;
  logic                  s2_data_half_q;
  logic [5:0]            s2_data_idx_q;

  logic                  s3_valid_q;
  logic                  s3_s2_diff_q;
  bpu_pred_t             s3_s2_pred_q;
  logic [CORE_GHR_W-1:0] s3_pre_ghr_q;
  logic [CORE_PHR_W-1:0] s3_pre_phr_q;
  fh_bundle_t            s3_pre_fh_q;
  logic [4:0]            s3_pre_br_cnt_q;
  logic [7:0]            s3_pre_imli_q;
  logic [11:0]           s3_pre_imli_pc_q;
  logic [5:0]            s3_pre_blurry_q;

  // External redirect arbitration:
  //   - trap_flush waits until ftq_train_busy_i == 0 so arch_* is 100% caught up (zero br_cnt underflow!)
  //   - EX0 br_redir AND IFU F2 ifu_redir share unified 1-cycle recovery (exact GHR/PHR/FH/br_cnt/RAS!)
  logic do_trap_raw;
  logic do_trap_rec;
  logic do_br_redir_raw;
  logic do_ifu_raw;
  logic do_br_redir;
  logic ext_redir;

  logic                  trap_rec_pend_q;
  logic                  br_rec_pend_q;
  logic [30:0]           rec_pc_q;
  logic [30:0]           br_rec_tgt_hw_q;
  logic                  br_rec_taken_q;
  logic [2:0]            br_rec_cfi_type_q;
  logic [34:0]           br_rec_meta_hist_q; // {br_cnt[4:0], phr[14:0], ghr[14:0]}
  logic [CORE_RAS_W-1:0] br_rec_ras_tos_q;
  logic [30:0]           br_rec_ras_top_q;
  logic [30:0]           br_rec_call_pc_q;

  assign do_trap_raw     = trap_flush_i.flush_valid;
  assign do_br_redir_raw = !do_trap_raw && !trap_rec_pend_q && br_redir_i.valid && br_redir_i.mispred;
  assign do_ifu_raw      = !do_trap_raw && !do_br_redir_raw && !trap_rec_pend_q &&
                           !br_rec_pend_q && ifu_redir_valid_i;
  assign do_trap_rec     = !do_trap_raw && trap_rec_pend_q && !ftq_train_busy_i;
  assign do_br_redir     = !do_trap_raw && !do_br_redir_raw && !trap_rec_pend_q && br_rec_pend_q;
  assign ext_redir       = do_trap_raw || do_br_redir_raw || do_ifu_raw ||
                           trap_rec_pend_q || br_rec_pend_q;

  // ==========================================================================
  // 4. Sub-Module Interconnect Signals
  // ==========================================================================
  logic        s1_ubtb_hit;
  logic [1:0]  s1_ubtb_off;
  logic        s1_ubtb_rvc;
  logic [2:0]  s1_ubtb_type;
  logic [30:0] s1_ubtb_tgt;
  logic        s1_ubtb_taken;
  logic        s1_ubtb_is_call;
  logic        s1_ubtb_is_ret;
  logic [2:0]  s1_ubtb_call_delta;

  logic        s2_ftb_hit;
  logic [1:0]  s2_ftb_off;
  logic        s2_ftb_rvc;
  logic [2:0]  s2_ftb_type;
  logic [30:0] s2_ftb_tgt;
  logic        s2_ftb_taken;

  // RAS
  logic [CORE_RAS_W-1:0] ras_tos;
  logic [30:0]           ras_top_val;
  logic [5:0]            ras_hash;
  logic [5:0]            arch_ras_hash;

  // TAGE-SC-L (9-bit indices, 11-bit tags)
  logic             s1_base_pred;
  logic [3:0][8:0]  sram_rd_idx;
  logic [3:0][10:0] s2_tage_tag;
  logic [3:0][8:0]  tr_tage_idx;
  logic [3:0][10:0] tr_tage_tag;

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
                     ((s3_s2_pred_q.cfi_type == CFI_IND) || (s3_s2_pred_q.cfi_type == CFI_ICALL)) &&
                     s3_s2_pred_q.pred_taken &&
                     s3_it_hit && (s3_it_tgt != s3_s2_pred_q.pred_target);
    // Unified S2+S3 override in S3
    s3_override_o  = s3_active && (s3_s2_diff_q || s3_sc_ovr || s3_it_ovr);

    s3_final_taken = s3_sc_ovr ? s3_sc_pred : s3_s2_pred_q.pred_taken;
    s3_final_tgt   = s3_it_ovr ? s3_it_tgt  : s3_s2_pred_q.pred_target;
    s3_next_pc     = s3_final_taken ? s3_final_tgt : fall_thru_pc(s3_s2_pred_q.start_pc[30:1]);

    s3_pred_o               = s3_s2_pred_q;
    s3_pred_o.valid         = s3_active;
    s3_pred_o.pred_taken    = s3_final_taken;
    s3_pred_o.pred_target   = s3_final_tgt;
    // Preserve s3_s2_pred_q.meta[14] & meta[23:19] (s2_sc_data_idx[5:0]) & meta[63:62]!
    s3_pred_o.meta[15]      = s3_sc_pred;
    s3_pred_o.meta[16]      = s3_sc_low_conf;
    s3_pred_o.meta[18:17]   = s3_it_prov;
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
    s2_pred_stage.meta[14]      = s2_data_idx_q[0];
    s2_pred_stage.meta[23:19]   = s2_data_idx_q[5:1];
    s2_pred_stage.meta[59]      = s2_tage_prov_pred;
    s2_pred_stage.meta[60]      = s2_active;
    s2_pred_stage.meta[62]      = s2_ftb_hit;
    s2_pred_stage.meta[63]      = s2_data_valid_q;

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
  //    Priority: trap_flush > unified(br_redir/ifu_redir) > s3_override > s1_fire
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

  // arch_{ghr,phr,br_cnt}_q on Cycle T+1 ALREADY equals Cycle T's arch_*_next (saves 149 FFs!)
  assign br_tgt_hw      = br_rec_tgt_hw_q;
  assign br_phr_b       = phr_in_bit(br_rec_taken_q, br_tgt_hw[4], br_tgt_hw[1]);
  assign rec_delta_full = br_rec_meta_hist_q[34:30] - arch_br_cnt_q;
  assign rec_delta      = rec_delta_full[3:0];
  assign rec_ghr_mask   = (128'd1 << rec_delta) - 128'd1;
  assign rec_phr_mask   = (16'd1 << rec_delta) - 16'd1;
  assign rec_pre_ghr    = (arch_ghr_q << rec_delta) |
                          ({113'd0, br_rec_meta_hist_q[14:0]} & rec_ghr_mask);
  assign rec_pre_phr    = (arch_phr_q << rec_delta) |
                          ({1'b0,   br_rec_meta_hist_q[29:15]} & rec_phr_mask);
  assign rec_post_ghr   = {rec_pre_ghr[CORE_GHR_W-2:0], br_rec_taken_q};
  assign rec_post_phr   = {rec_pre_phr[CORE_PHR_W-2:0], br_phr_b};

  // Precompute s1 DataSC index from 0.0ns digest flops (latched into s2_data_*_q -> 0.0ns S2 arrival!)
  logic       s1_data_valid;
  logic       s1_data_half;
  logic [5:0] s1_data_idx;

  always_comb begin
    if (wb_load_fresh_q != 3'd0) begin
      s1_data_valid = 1'b1;
      s1_data_half  = 1'b0;
      s1_data_idx   = pc_q[5:0] ^ {2'b00, wb_load_dig_q[9:6]} ^ wb_load_dig_q[5:0];
    end else if (wb_a0_fresh_q != 3'd0) begin
      s1_data_valid = 1'b1;
      s1_data_half  = 1'b0;
      s1_data_idx   = pc_q[5:0] ^ {2'b01, wb_a0_dig_q[9:6]} ^ wb_a0_dig_q[5:0];
    end else if (wb_seq_valid_q) begin
      s1_data_valid = 1'b1;
      s1_data_half  = 1'b1; // Half weight (>>> 1) for Seq-RBias fallback per ck_deploy_4kb
      s1_data_idx   = pc_q[5:0] ^ {2'b10, wb_seq_ring0_q[3:0]} ^
                      {wb_seq_ring1_q[3:0], wb_seq_ring0_q[5:4]};
    end else begin
      s1_data_valid = 1'b0;
      s1_data_half  = 1'b0;
      s1_data_idx   = 6'd0;
    end
  end

  // Precompute s1 folded-history next values & pre-XORed 9-bit TAGE & SRAM-FTB read indices parallel to uBTB!
  fh_bundle_t            s1_fh_nt;
  fh_bundle_t            s1_fh_tk;
  logic [5:0]            s1_ghr_nt_lo6;
  logic [5:0]            s1_ghr_tk_lo6;
  logic [3:0][8:0]       s1_idx_nt;
  logic [3:0][8:0]       s1_idx_tk_ras;
  logic [3:0][8:0]       s1_hist_tk_base;
  logic [8:0]            s1_btb_pc_fold;
  logic                  s1_btb_pb;
  logic [3:0][8:0]       s1_idx_tk_btb;
  logic [3:0][8:0]       s1_sram_rd_idx;

  logic [8:0]            s1_ftb_idx_nt;
  logic [8:0]            s1_ftb_idx_ras;
  logic [8:0]            s1_ftb_rd_idx;
  logic [8:0]            sram_ftb_rd_idx;

  logic [30:0]           other_pc_next;
  logic [CORE_PHR_W-1:0] other_phr_next;
  logic [5:0]            other_ghr_lo6_next;
  fh_bundle_t            other_fh_next;
  logic [3:0][8:0]       sram_rd_idx_other;

  assign s1_fh_nt      = fh_bundle_step(spec_fh_q, spec_ghr_q[15], spec_ghr_q[39],
                                        spec_ghr_q[43], spec_ghr_q[127], 1'b0);
  assign s1_fh_tk      = fh_bundle_step(spec_fh_q, spec_ghr_q[15], spec_ghr_q[39],
                                        spec_ghr_q[43], spec_ghr_q[127], 1'b1);
  assign s1_ghr_nt_lo6 = {spec_ghr_q[4:0], 1'b0};
  assign s1_ghr_tk_lo6 = {spec_ghr_q[4:0], 1'b1};

  assign s1_idx_nt     = calc_tage_idx(s1_fall_thru_pc[17:0], s1_fh_nt.i16, s1_fh_nt.i44,
                                       s1_fh_nt.i128, s1_ghr_nt_lo6,
                                       {spec_phr_q[CORE_PHR_W-2:0], 1'b0});
  assign s1_idx_tk_ras = calc_tage_idx(ras_top_val[17:0], s1_fh_tk.i16, s1_fh_tk.i44,
                                       s1_fh_tk.i128, s1_ghr_tk_lo6,
                                       {spec_phr_q[CORE_PHR_W-2:0], ras_top_val[1] ^ ras_top_val[4]});

  assign s1_hist_tk_base[0] = {s1_ghr_tk_lo6[2:0], s1_ghr_tk_lo6} ^ {spec_phr_q[7:0], 1'b0};
  assign s1_hist_tk_base[1] = s1_fh_tk.i16  ^ spec_phr_q[14:6];
  assign s1_hist_tk_base[2] = s1_fh_tk.i44  ^ spec_phr_q[10:2];
  assign s1_hist_tk_base[3] = s1_fh_tk.i128 ^ spec_phr_q[13:5];

  assign s1_btb_pc_fold   = s1_ubtb_tgt[8:0] ^ s1_ubtb_tgt[17:9];
  assign s1_btb_pb        = s1_ubtb_tgt[1] ^ s1_ubtb_tgt[4];
  assign s1_idx_tk_btb[0] = s1_btb_pc_fold ^ s1_hist_tk_base[0] ^ {8'd0, s1_btb_pb};
  assign s1_idx_tk_btb[1] = s1_btb_pc_fold ^ s1_hist_tk_base[1];
  assign s1_idx_tk_btb[2] = s1_btb_pc_fold ^ s1_hist_tk_base[2];
  assign s1_idx_tk_btb[3] = s1_btb_pc_fold ^ s1_hist_tk_base[3];

  assign s1_sram_rd_idx   = s1_pred_o.pred_taken
                            ? ((s1_ubtb_type == CFI_RET) ? s1_idx_tk_ras : s1_idx_tk_btb)
                            : s1_idx_nt;

  assign s1_ftb_idx_nt    = s1_fall_thru_pc[8:0] ^ s1_fall_thru_pc[17:9];
  assign s1_ftb_idx_ras   = ras_top_val[8:0]     ^ ras_top_val[17:9];
  assign s1_ftb_rd_idx    = s1_pred_o.pred_taken
                            ? ((s1_ubtb_type == CFI_RET) ? s1_ftb_idx_ras : s1_btb_pc_fold)
                            : s1_ftb_idx_nt;

  always_comb begin
    logic [19:0] spec_imli_res;

    other_pc_next      = pc_q;
    other_phr_next     = spec_phr_q;
    other_ghr_lo6_next = spec_ghr_q[5:0];
    other_fh_next      = spec_fh_q;

    pc_next            = pc_q;
    spec_ghr_next      = spec_ghr_q;
    spec_phr_next      = spec_phr_q;
    spec_fh_next       = spec_fh_q;
    spec_br_cnt_next   = spec_br_cnt_q;
    spec_imli_next     = spec_imli_q;
    spec_imli_pc_next  = spec_imli_pc_q;
    spec_blurry_next   = spec_blurry_q;

    if (do_trap_raw || do_br_redir_raw || do_ifu_raw || (trap_rec_pend_q && ftq_train_busy_i)) begin
      // Cycle 0 of redirect or draining FTQ train_backlog on trap_flush: hold fetch cleanly
    end else if (do_trap_rec) begin
      other_pc_next      = rec_pc_q;
      other_phr_next     = arch_phr_next;
      other_ghr_lo6_next = arch_ghr_next[5:0];
      other_fh_next      = arch_fh_next;
      pc_next            = rec_pc_q;
      spec_ghr_next      = arch_ghr_next;
      spec_phr_next      = arch_phr_next;
      spec_fh_next       = arch_fh_next;
      spec_br_cnt_next   = arch_br_cnt_next;
      spec_imli_next     = arch_imli_next;
      spec_imli_pc_next  = arch_imli_pc_next;
      spec_blurry_next   = arch_blurry_next;
    end else if (do_br_redir) begin
      other_pc_next      = br_tgt_hw;
      other_phr_next     = rec_post_phr;
      other_ghr_lo6_next = rec_post_ghr[5:0];
      other_fh_next      = fh_from_ghr(rec_post_ghr);
      pc_next            = br_tgt_hw;
      spec_ghr_next      = rec_post_ghr;
      spec_phr_next      = rec_post_phr;
      spec_fh_next       = other_fh_next;
      spec_br_cnt_next   = br_rec_meta_hist_q[34:30] + 5'd1;
      spec_imli_next     = ((br_rec_cfi_type_q == CFI_BR) && !br_rec_taken_q) ? 8'd0 : arch_imli_next;
      spec_imli_pc_next  = arch_imli_pc_next;
      spec_blurry_next   = arch_blurry_next;
    end else if (s3_override_o) begin
      logic s3_pb;
      s3_pb              = phr_in_bit(s3_final_taken, s3_final_tgt[4], s3_final_tgt[1]);
      other_pc_next      = s3_next_pc;
      other_phr_next     = {s3_pre_phr_q[CORE_PHR_W-2:0], s3_pb};
      other_ghr_lo6_next = {s3_pre_ghr_q[4:0], s3_final_taken};
      other_fh_next      = fh_bundle_step(s3_pre_fh_q, s3_pre_ghr_q[15], s3_pre_ghr_q[39],
                                          s3_pre_ghr_q[43], s3_pre_ghr_q[127], s3_final_taken);
      pc_next            = s3_next_pc;
      spec_ghr_next      = {s3_pre_ghr_q[CORE_GHR_W-2:0], s3_final_taken};
      spec_phr_next      = other_phr_next;
      spec_fh_next       = other_fh_next;
      spec_br_cnt_next   = s3_pre_br_cnt_q + 5'd1;
      spec_imli_res      = imli_step(s3_pre_imli_q, s3_pre_imli_pc_q,
                                     s3_s2_pred_q.cfi_valid && (s3_s2_pred_q.cfi_type == CFI_BR),
                                     s3_final_taken, s3_s2_pred_q.start_pc, s3_final_tgt);
      spec_imli_pc_next  = spec_imli_res[19:8];
      spec_imli_next     = spec_imli_res[7:0];
      spec_blurry_next   = blurry_step(s3_pre_blurry_q, s3_s2_pred_q.start_pc[10:5]);
    end else if (s1_fire) begin
      logic s1_pb;
      s1_pb              = phr_in_bit(s1_pred_o.pred_taken, s1_pred_o.pred_target[4],
                                      s1_pred_o.pred_target[1]);
      pc_next            = s1_next_pc;
      spec_ghr_next      = {spec_ghr_q[CORE_GHR_W-2:0], s1_pred_o.pred_taken};
      spec_phr_next      = {spec_phr_q[CORE_PHR_W-2:0], s1_pb};
      spec_fh_next       = s1_pred_o.pred_taken ? s1_fh_tk : s1_fh_nt;
      spec_br_cnt_next   = spec_br_cnt_q + 5'd1;
      spec_imli_res      = imli_step(spec_imli_q, spec_imli_pc_q,
                                     s1_pred_o.cfi_valid && (s1_pred_o.cfi_type == CFI_BR),
                                     s1_pred_o.pred_taken, pc_q, s1_pred_o.pred_target);
      spec_imli_pc_next  = spec_imli_res[19:8];
      spec_imli_next     = spec_imli_res[7:0];
      spec_blurry_next   = blurry_step(spec_blurry_q, pc_q[10:5]);
    end
  end

  // Hash calculations (s1_fire uses pre-XORed indices parallel with uBTB -> cuts TAGE & FTB SRAM addr1!)
  assign sram_rd_idx_other = calc_tage_idx(other_pc_next[17:0], other_fh_next.i16, other_fh_next.i44,
                                           other_fh_next.i128, other_ghr_lo6_next, other_phr_next);
  assign sram_rd_idx       = s1_fire ? s1_sram_rd_idx : sram_rd_idx_other;
  assign sram_ftb_rd_idx   = s1_fire ? s1_ftb_rd_idx  : (other_pc_next[8:0] ^ other_pc_next[17:9]);
  assign s2_tage_tag       = s2_tage_tag_q;
  assign tr_tage_idx       = calc_tage_idx(train_i.start_pc[17:0], arch_fh_q.i16, arch_fh_q.i44,
                                           arch_fh_q.i128, arch_ghr_q[5:0], arch_phr_q);
  assign tr_tage_tag       = calc_tage_tag(train_i.start_pc[10:0], arch_fh_q.t16a, arch_fh_q.t16b,
                                           arch_fh_q.t44a, arch_fh_q.t44b, arch_fh_q.t128a,
                                           arch_fh_q.t128b, arch_ghr_q[5:0]);

  assign s2_it_idx   = calc_ittage_idx(s2_s1_pred_q.start_pc[4:0], s2_pre_fh_q.it16i,
                                       s2_pre_fh_q.it40i, s2_pre_ghr_q[5:0], s2_pre_phr_q[13:0]);
  assign s2_it_tag   = calc_ittage_tag(s2_s1_pred_q.start_pc[8:0], s2_pre_fh_q.i16,
                                       s2_pre_fh_q.it40t, s2_pre_ghr_q[5:0], s2_pre_phr_q[14:0]);
  assign tr_it_idx   = calc_ittage_idx(train_i.start_pc[4:0], arch_fh_q.it16i, arch_fh_q.it40i,
                                       arch_ghr_q[5:0], arch_phr_q[13:0]);
  assign tr_it_tag   = calc_ittage_tag(train_i.start_pc[8:0], arch_fh_q.i16, arch_fh_q.it40t,
                                       arch_ghr_q[5:0], arch_phr_q[14:0]);

  // ==========================================================================
  // 9. Sequential State & Pipeline Registers
  // ==========================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pc_q            <= RESET_PC[31:1];
      arch_ghr_q      <= '0;
      arch_phr_q      <= '0;
      arch_fh_q       <= '0;
      arch_br_cnt_q   <= 5'd0;
      arch_imli_q     <= 8'd0;
      arch_imli_pc_q  <= 12'd0;
      arch_blurry_q   <= 6'd0;
      spec_ghr_q      <= '0;
      spec_phr_q      <= '0;
      spec_fh_q       <= '0;
      spec_br_cnt_q   <= 5'd0;
      spec_imli_q     <= 8'd0;
      spec_imli_pc_q  <= 12'd0;
      spec_blurry_q   <= 6'd0;
      wb_load_fresh_q <= 3'd0;
      wb_a0_fresh_q   <= 3'd0;
      wb_seq_valid_q  <= 1'b0;
      s2_valid_q      <= 1'b0;
      s3_valid_q      <= 1'b0;
      s3_s2_diff_q    <= 1'b0;
      trap_rec_pend_q <= 1'b0;
      br_rec_pend_q   <= 1'b0;
    end else begin
      pc_q           <= pc_next;
      arch_ghr_q     <= arch_ghr_next;
      arch_phr_q     <= arch_phr_next;
      arch_fh_q      <= arch_fh_next;
      arch_br_cnt_q  <= arch_br_cnt_next;
      arch_imli_q    <= arch_imli_next;
      arch_imli_pc_q <= arch_imli_pc_next;
      arch_blurry_q  <= arch_blurry_next;
      spec_ghr_q     <= spec_ghr_next;
      spec_phr_q     <= spec_phr_next;
      spec_fh_q      <= spec_fh_next;
      spec_br_cnt_q  <= spec_br_cnt_next;
      spec_imli_q    <= spec_imli_next;
      spec_imli_pc_q <= spec_imli_pc_next;
      spec_blurry_q  <= spec_blurry_next;

      // Backend DataSC freshness counters & seq valid
      if (BPU_PROFILE != 0) begin
        if (wb_dig_valid_i && wb_dig_is_load_i) begin
          wb_load_fresh_q <= 3'd6;
        end else if (s1_fire && (wb_load_fresh_q != 3'd0)) begin
          wb_load_fresh_q <= wb_load_fresh_q - 3'd1;
        end
        if (wb_dig_valid_i && wb_dig_is_a0_i) begin
          wb_a0_fresh_q <= 3'd6;
        end else if (s1_fire && (wb_a0_fresh_q != 3'd0)) begin
          wb_a0_fresh_q <= wb_a0_fresh_q - 3'd1;
        end
        if (wb_dig_valid_i) begin
          wb_seq_valid_q <= 1'b1;
        end
      end

      if (do_trap_raw) begin
        trap_rec_pend_q <= 1'b1;
        br_rec_pend_q   <= 1'b0;
      end else if (trap_rec_pend_q && ftq_train_busy_i) begin
        // Wait for FTQ train_backlog to drain before snapping arch_* to spec_*!
        trap_rec_pend_q <= 1'b1;
        br_rec_pend_q   <= 1'b0;
      end else if (do_br_redir_raw || do_ifu_raw) begin
        trap_rec_pend_q <= 1'b0;
        br_rec_pend_q   <= 1'b1;
      end else begin
        trap_rec_pend_q <= 1'b0;
        br_rec_pend_q   <= 1'b0;
      end

      if (BPU_PROFILE != 0) begin
        if (ext_redir || s3_override_o) begin
          s2_valid_q <= 1'b0;
        end else begin
          s2_valid_q <= s1_fire;
        end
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
    end
    if (do_br_redir_raw) begin
      br_rec_tgt_hw_q    <= br_redir_i.target_pc[31:1];
      br_rec_taken_q     <= br_redir_i.actual_taken;
      br_rec_cfi_type_q  <= br_redir_i.cfi_type;
      br_rec_meta_hist_q <= br_recover_meta_i[58:24];
      br_rec_ras_tos_q   <= br_recover_ras_tos_i;
      br_rec_ras_top_q   <= br_recover_ras_top_i;
      br_rec_call_pc_q   <= br_recover_call_pc_i;
    end else if (do_ifu_raw) begin
      // Unified IFU F2 recovery: restores exact GHR/PHR/FH/br_cnt + RAS (incl. cold CALL push)!
      br_rec_tgt_hw_q    <= ifu_redir_pc_i[31:1];
      br_rec_taken_q     <= (ifu_redir_cfi_type_i != CFI_NONE);
      br_rec_cfi_type_q  <= ifu_redir_cfi_type_i;
      br_rec_meta_hist_q <= br_recover_meta_i[58:24];
      br_rec_ras_tos_q   <= br_recover_ras_tos_i;
      br_rec_ras_top_q   <= br_recover_ras_top_i;
      br_rec_call_pc_q   <= br_recover_call_pc_i;
    end
    if ((BPU_PROFILE != 0) && wb_dig_valid_i) begin
      if (wb_dig_is_load_i) begin
        wb_load_dig_q <= wb_dig_data_i;
      end
      if (wb_dig_is_a0_i) begin
        wb_a0_dig_q <= wb_dig_data_i;
      end
      wb_seq_ring1_q <= wb_seq_ring0_q;
      wb_seq_ring0_q <= wb_dig_data_i[9:4] ^ wb_dig_data_i[5:0];
    end
    if ((BPU_PROFILE != 0) && s1_fire) begin
      s2_s1_pred_q     <= s1_pred_o;
      s2_pre_ghr_q     <= spec_ghr_q;
      s2_pre_phr_q     <= spec_phr_q;
      s2_pre_fh_q      <= spec_fh_q;
      s2_pre_br_cnt_q  <= spec_br_cnt_q;
      s2_pre_imli_q    <= spec_imli_q;
      s2_pre_imli_pc_q <= spec_imli_pc_q;
      s2_pre_blurry_q  <= spec_blurry_q;
      s2_ras_hash_q    <= ras_hash;
      s2_data_valid_q  <= s1_data_valid;
      s2_data_half_q   <= s1_data_half;
      s2_data_idx_q    <= s1_data_idx;
      s2_tage_tag_q    <= calc_tage_tag(pc_q[10:0], spec_fh_q.t16a, spec_fh_q.t16b,
                                        spec_fh_q.t44a, spec_fh_q.t44b, spec_fh_q.t128a,
                                        spec_fh_q.t128b, spec_ghr_q[5:0]);
    end
    if ((BPU_PROFILE != 0) && s2_valid_q && !ext_redir && !s3_override_o) begin
      s3_s2_pred_q     <= s2_pred_stage;
      s3_pre_ghr_q     <= s2_pre_ghr_q;
      s3_pre_phr_q     <= s2_pre_phr_q;
      s3_pre_fh_q      <= s2_pre_fh_q;
      s3_pre_br_cnt_q  <= s2_pre_br_cnt_q;
      s3_pre_imli_q    <= s2_pre_imli_q;
      s3_pre_imli_pc_q <= s2_pre_imli_pc_q;
      s3_pre_blurry_q  <= s2_pre_blurry_q;
    end
  end

  // ==========================================================================
  // 10. Sub-Module Instantiations
  // ==========================================================================
  logic [1:0][31:0] ftb_mbist_rdata;
  logic [3:0][31:0] tage_mbist_rdata;

  assign mbist_rdata_o[3:0] = tage_mbist_rdata;
  assign mbist_rdata_o[5:4] = ftb_mbist_rdata;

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
    .s1_is_call_o    (s1_ubtb_is_call),
    .s1_is_ret_o     (s1_ubtb_is_ret),
    .s1_call_delta_o (s1_ubtb_call_delta),
    .ftb_rd_en_i     (1'b1),
    .ftb_rd_idx_i    (sram_ftb_rd_idx),
    .s2_pc_i         (s2_s1_pred_q.start_pc),
    .s2_hit_o        (s2_ftb_hit),
    .s2_cfi_offset_o (s2_ftb_off),
    .s2_cfi_is_rvc_o (s2_ftb_rvc),
    .s2_cfi_type_o   (s2_ftb_type),
    .s2_target_o     (s2_ftb_tgt),
    .s2_taken_o      (s2_ftb_taken),
    .train_i         (train_i),
    .mbist_en_i      (mbist_en_i),
    .mbist_csb0_i    (mbist_csb0_2k_i),
    .mbist_web0_i    (mbist_web0_i),
    .mbist_wmask0_i  (mbist_wmask0_i),
    .mbist_addr0_i   (mbist_addr0_i),
    .mbist_din0_i    (mbist_din0_i),
    .mbist_csb1_i    (mbist_csb1_2k_i),
    .mbist_addr1_i   (mbist_addr1_i),
    .mbist_rd_p1_i   (mbist_rd_p1_i),
    .mbist_rdata_o   (ftb_mbist_rdata)
  );

  logic        s1_ras_push;
  logic        s1_ras_pop;
  logic [4:0]  s1_call_lo_sum;
  logic [30:0] s1_ras_push_pc;
  logic        s3_ras_push;
  logic        s3_ras_pop;
  logic [30:0] s3_ras_push_pc;

  // Fast pre-decoded RAS push/pop bypassing s1_pred_o fanout tree & call-delta adder!
  assign s1_ras_push    = s1_fire && s1_ubtb_is_call;
  assign s1_ras_pop     = s1_fire && s1_ubtb_is_ret;
  assign s1_call_lo_sum = {1'b0, pc_q[3:0]} + {2'b00, s1_ubtb_call_delta};
  assign s1_ras_push_pc = {(s1_call_lo_sum[4] ? s1_pc_line_p1 : pc_q[30:4]), s1_call_lo_sum[3:0]};

  assign s3_ras_push    = s3_s2_pred_q.cfi_valid && s3_final_taken &&
                          ((s3_s2_pred_q.cfi_type == CFI_CALL) || (s3_s2_pred_q.cfi_type == CFI_ICALL));
  assign s3_ras_pop     = s3_s2_pred_q.cfi_valid && s3_final_taken &&
                          (s3_s2_pred_q.cfi_type == CFI_RET);
  assign s3_ras_push_pc = call_ret_pc(s3_s2_pred_q.start_pc, s3_s2_pred_q.cfi_offset,
                                      s3_s2_pred_q.cfi_is_rvc);

  core_bpu_ras u_ras (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .ras_tos_o               (ras_tos),
    .ras_top_val_o           (ras_top_val),
    .ras_hash_o              (ras_hash),
    .arch_ras_hash_o         (arch_ras_hash),
    .s1_push_i               (s1_ras_push),
    .s1_push_pc_i            (s1_ras_push_pc),
    .s1_pop_i                (s1_ras_pop),
    .s2_ovr_i                (1'b0),
    .s2_pre_tos_i            ({CORE_RAS_W{1'b0}}),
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
    .br_recover_call_pc_i    (br_rec_call_pc_q),
    .trap_flush_i            (do_trap_rec),
    .train_i                 (train_i)
  );

  core_bpu_tage_scl #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_tage_scl (
    .clk_i               (clk_i),
    .rst_ni              (rst_ni),
    .s1_fire_i           (s1_fire),
    .s1_pc_i             (pc_q),
    .s1_blurry_i         (spec_blurry_q),
    .s1_base_pred_o      (s1_base_pred),
    .sram_rd_en_i        (1'b1),
    .sram_rd_idx_i       (sram_rd_idx),
    .s2_valid_i          (s2_active),
    .s2_is_br_i          (s2_cfi_valid && (s2_cfi_type == CFI_BR)),
    .s2_pc_i             (s2_s1_pred_q.start_pc),
    .s2_tage_tag_i       (s2_tage_tag),
    .s2_ghr_lo_i         (s2_pre_ghr_q[11:0]),
    .s2_phr_lo_i         (s2_pre_phr_q[3:0]),
    .s2_imli_i           (s2_pre_imli_q),
    .s2_ras_hash_i       (s2_ras_hash_q),
    .s2_blurry_i         (s2_pre_blurry_q),
    .s2_sc_data_valid_i  (s2_data_valid_q),
    .s2_sc_data_half_i   (s2_data_half_q),
    .s2_sc_data_idx_i    (s2_data_idx_q),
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
    // Bulk loop spec_cnt sync ONLY on drained trap_flush (prevents lagging arch_n drift!)
    .loop_recover_i      (do_trap_rec),
    .train_i             (train_i),
    .train_tage_idx_i    (tr_tage_idx),
    .train_tage_tag_i    (tr_tage_tag),
    .arch_ghr_lo_i       (arch_ghr_q[11:0]),
    .arch_phr_lo_i       (arch_phr_q[3:0]),
    .arch_imli_i         (arch_imli_q),
    .arch_ras_hash_i     (arch_ras_hash),
    .arch_blurry_i       (arch_blurry_q),
    .mbist_en_i          (mbist_en_i),
    .mbist_csb0_i        (mbist_csb0_1k_i),
    .mbist_web0_i        (mbist_web0_i),
    .mbist_wmask0_i      (mbist_wmask0_i),
    .mbist_addr0_i       (mbist_addr0_i[7:0]),
    .mbist_din0_i        (mbist_din0_i),
    .mbist_csb1_i        (mbist_csb1_1k_i),
    .mbist_addr1_i       (mbist_addr1_i[7:0]),
    .mbist_rd_p1_i       (mbist_rd_p1_i),
    .mbist_rdata_o       (tage_mbist_rdata)
  );

  core_bpu_ittage #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_ittage (
    .clk_i         (clk_i),
    .rst_ni        (rst_ni),
    .s2_valid_i    (s2_active),
    .s2_is_ind_i   (s2_cfi_valid && ((s2_cfi_type == CFI_IND) || (s2_cfi_type == CFI_ICALL)) && s2_final_taken),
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
  // 11. Simulation-Only O(1) Folded History & br_cnt Mathematical Invariants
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
      if (do_br_redir && rec_delta_full[4]) begin
        $error("[core_bpu] FATAL: rec_delta underflow/overflow! meta_cnt=%0d arch_cnt=%0d delta=%0d",
               br_rec_meta_hist_q[34:30], arch_br_cnt_q, rec_delta_full);
        $fatal(1);
      end
      if (s1_fall_thru_pc !== fall_thru_pc(pc_q[30:1])) begin
        $error("[core_bpu] FATAL: s1_fall_thru_pc mismatch!");
        $fatal(1);
      end
      if (s1_ras_push &&
          (s1_ras_push_pc !== call_ret_pc(pc_q, s1_pred_o.cfi_offset, s1_pred_o.cfi_is_rvc))) begin
        $error("[core_bpu] FATAL: s1_ras_push_pc mismatch!");
        $fatal(1);
      end
      if (s1_ras_push !== (s1_fire && s1_pred_o.cfi_valid && s1_pred_o.pred_taken &&
                           ((s1_pred_o.cfi_type == CFI_CALL) || (s1_pred_o.cfi_type == CFI_ICALL)))) begin
        $error("[core_bpu] FATAL: fast s1_ras_push mismatch!");
        $fatal(1);
      end
      if (s1_ras_pop !== (s1_fire && s1_pred_o.cfi_valid && s1_pred_o.pred_taken &&
                          (s1_pred_o.cfi_type == CFI_RET))) begin
        $error("[core_bpu] FATAL: fast s1_ras_pop mismatch!");
        $fatal(1);
      end
      if (sram_rd_idx !== calc_tage_idx(pc_next[17:0], spec_fh_next.i16, spec_fh_next.i44,
                                        spec_fh_next.i128, spec_ghr_next[5:0], spec_phr_next)) begin
        $error("[core_bpu] FATAL: pre-XOR sram_rd_idx mismatch!");
        $fatal(1);
      end
      if (sram_ftb_rd_idx !== (pc_next[8:0] ^ pc_next[17:9])) begin
        $error("[core_bpu] FATAL: pre-XOR sram_ftb_rd_idx mismatch!");
        $fatal(1);
      end
    end
  end
`endif

  logic unused_ok;
  assign unused_ok = &{1'b0, RESET_PC[0], ifu_redir_pc_i[0], s2_ftb_taken,
                       s3_sc_used, s3_it_prov_ctr, s3_it_u_vec,
                       wb_dig_valid_i, wb_dig_is_load_i, wb_dig_is_a0_i, wb_dig_data_i,
                       wb_seq_ring1_q[5:4],
                       s1_ubtb_tgt[30:18], ras_top_val[30:18],
                       other_pc_next[30:18], s1_fall_thru_pc[30:18],
                       s3_pre_phr_q[15], rec_pre_ghr[127], rec_pre_phr[15],
                       rec_delta_full[4],
                       br_redir_i.chkpt_id, br_redir_i.chkpt_mask, br_redir_i.rob_idx,
                       br_redir_i.ftq_idx, br_redir_i.ftq_offset, br_redir_i.is_rvc,
                       br_redir_i.target_pc[0],
                       br_recover_meta_i[63:59], br_recover_meta_i[23:0],
                       trap_flush_i.flush_pc[0], trap_flush_i.sfence_valid,
                       trap_flush_i.sfence_scope, trap_flush_i.sfence_asid,
                       trap_flush_i.sfence_vaddr, trap_flush_i.fencei_valid};

endmodule
