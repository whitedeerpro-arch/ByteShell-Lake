// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: Parameterized Speculative + Architectural Return Address Stack (RAS)
//
// Optimized for SKY130A stdcell area & sv2v/Yosys/Verilator/VCS:
//   - Unpacked per-entry registers + generate-for eliminates sv2v packed-vector shifters
//   - Dual write ports (wr0 repairs pre-block top, wr1 pushes call_ret_pc on s3_ovr / br_redir / ifu_redir)
//   - Payload stack arrays omit async reset (dfxtp_2), gated by valid mask (zero X-prop)
//   - Exports 6-bit drift-free spec/arch RAS context hash for SC_RAS (zero extra checkpoint state)

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bpu_ras (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  // Current speculative top-of-stack & 6-bit context hash (for s1 prediction, checkpoint & SC_RAS)
  output logic [CORE_RAS_W-1:0] ras_tos_o,
  output logic [30:0]           ras_top_val_o,
  output logic [5:0]            ras_hash_o,
  output logic [5:0]            arch_ras_hash_o,

  // s1 speculative update
  input  logic                  s1_push_i,
  input  logic [30:0]           s1_push_pc_i,
  input  logic                  s1_pop_i,

  // s2 override recovery (pre-block snapshot + s2 own action)
  input  logic                  s2_ovr_i,
  input  logic [CORE_RAS_W-1:0] s2_pre_tos_i,
  input  logic [30:0]           s2_pre_top_i,
  input  logic                  s2_push_i,
  input  logic [30:0]           s2_push_pc_i,
  input  logic                  s2_pop_i,

  // s3 override recovery (pre-block snapshot + s3 own action)
  input  logic                  s3_ovr_i,
  input  logic [CORE_RAS_W-1:0] s3_pre_tos_i,
  input  logic [30:0]           s3_pre_top_i,
  input  logic                  s3_push_i,
  input  logic [30:0]           s3_push_pc_i,
  input  logic                  s3_pop_i,

  // Unified EX0 br_redir + IFU F2 ifu_redir recovery (repairs slot T + pushes call_pc to T+1)
  input  logic                  br_redir_mispred_i,
  input  logic [2:0]            br_redir_cfi_type_i,
  input  logic                  br_redir_actual_taken_i,
  input  logic [CORE_RAS_W-1:0] br_recover_tos_i,
  input  logic [30:0]           br_recover_top_i,
  input  logic [30:0]           br_recover_call_pc_i,

  // ROB-head trap/CSR flush (fired once FTQ train_backlog == 0)
  input  logic                  trap_flush_i,

  // Commit-time training (maintains exact architectural shadow RAS)
  input  bpu_train_t            train_i
);

  localparam logic [CORE_RAS_W-1:0] RAS_ZERO = {CORE_RAS_W{1'b0}};
  localparam logic [CORE_RAS_W-1:0] RAS_ONE  = {{(CORE_RAS_W-1){1'b0}}, 1'b1};

  // Speculative RAS (unpacked payload -> zero sv2v barrel shifters!)
  logic [CORE_RAS_W-1:0]     spec_tos_q;
  logic [CORE_RAS_DEPTH-1:0] spec_valid_q;
  logic [30:0]               spec_stack_q [0:CORE_RAS_DEPTH-1];

  // Architectural (committed) shadow RAS
  logic [CORE_RAS_W-1:0]     arch_tos_q;
  logic [CORE_RAS_DEPTH-1:0] arch_valid_q;
  logic [30:0]               arch_stack_q [0:CORE_RAS_DEPTH-1];
  logic [5:0]                arch_ras_hash_q;

  logic                      tr_call;
  logic                      tr_ret;
  logic [30:0]               tr_ret_pc;
  logic [CORE_RAS_W-1:0]     arch_tos_p1;
  logic [CORE_RAS_W-1:0]     arch_tos_m1;
  logic [CORE_RAS_W-1:0]     arch_tos_next;
  logic [CORE_RAS_DEPTH-1:0] arch_valid_next;
  logic [11:0]               arch_pop_val12;

  assign tr_call        = train_i.valid && train_i.cfi_valid && train_i.actual_taken &&
                          ((train_i.cfi_type == CFI_CALL) || (train_i.cfi_type == CFI_ICALL));
  assign tr_ret         = train_i.valid && train_i.cfi_valid && train_i.actual_taken &&
                          (train_i.cfi_type == CFI_RET);
  assign tr_ret_pc      = train_i.start_pc + {29'd0, train_i.cfi_offset} +
                          (train_i.cfi_is_rvc ? 31'd1 : 31'd2);
  assign arch_tos_p1    = arch_tos_q + RAS_ONE;
  assign arch_tos_m1    = arch_tos_q - RAS_ONE;
  assign arch_pop_val12 = arch_stack_q[arch_tos_m1][11:0];

  always_comb begin
    arch_tos_next   = arch_tos_q;
    arch_valid_next = arch_valid_q;
    if (tr_call) begin
      arch_tos_next                = arch_tos_p1;
      arch_valid_next[arch_tos_p1] = 1'b1;
    end else if (tr_ret) begin
      arch_tos_next = arch_tos_m1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      arch_tos_q      <= RAS_ZERO;
      arch_valid_q    <= '0;
      arch_ras_hash_q <= 6'd0;
    end else begin
      arch_tos_q   <= arch_tos_next;
      arch_valid_q <= arch_valid_next;
      if (tr_call) begin
        arch_ras_hash_q <= {{(6-CORE_RAS_W){1'b0}}, arch_tos_p1} ^ tr_ret_pc[5:0] ^ tr_ret_pc[11:6];
      end else if (tr_ret) begin
        arch_ras_hash_q <= arch_valid_q[arch_tos_m1]
                           ? ({{(6-CORE_RAS_W){1'b0}}, arch_tos_m1} ^ arch_pop_val12[5:0] ^ arch_pop_val12[11:6])
                           : 6'd0;
      end
    end
  end

  // Unified speculative write port arbitration:
  //   - hi_wr0/wr1 handle early registered recovery sources (br_redir / s3_ovr)
  //   - late s1_push_i bypasses wr0_idx/wr0_val muxing and directly targets fixed slot spec_tos_p1!
  logic [CORE_RAS_W-1:0] br_tos_p1;
  logic [CORE_RAS_W-1:0] s3_tos_p1;
  logic [CORE_RAS_W-1:0] spec_tos_p1;

  logic                  hi_ovr_active;
  logic                  hi_wr0_en;
  logic [CORE_RAS_W-1:0] hi_wr0_idx;
  logic [30:0]           hi_wr0_val;
  logic                  wr1_en;
  logic [CORE_RAS_W-1:0] wr1_idx;
  logic [30:0]           wr1_val;
  logic [CORE_RAS_W-1:0] spec_tos_next;

  assign br_tos_p1     = br_recover_tos_i + RAS_ONE;
  assign s3_tos_p1     = s3_pre_tos_i + RAS_ONE;
  assign spec_tos_p1   = spec_tos_q + RAS_ONE;
  assign hi_ovr_active = trap_flush_i || br_redir_mispred_i || s3_ovr_i;

  always_comb begin
    hi_wr0_en     = 1'b0;
    hi_wr0_idx    = RAS_ZERO;
    hi_wr0_val    = 31'd0;
    wr1_en        = 1'b0;
    wr1_idx       = RAS_ZERO;
    wr1_val       = 31'd0;
    spec_tos_next = spec_tos_q;

    if (trap_flush_i) begin
      spec_tos_next = arch_tos_next;
    end else if (br_redir_mispred_i) begin
      // Always repair pre-block slot T via hi_wr0, then push call_pc to T+1 via wr1 if CALL/ICALL!
      hi_wr0_en  = 1'b1;
      hi_wr0_idx = br_recover_tos_i;
      hi_wr0_val = br_recover_top_i;
      if (((br_redir_cfi_type_i == CFI_CALL) || (br_redir_cfi_type_i == CFI_ICALL)) &&
          br_redir_actual_taken_i) begin
        spec_tos_next = br_tos_p1;
        wr1_en        = 1'b1;
        wr1_idx       = br_tos_p1;
        wr1_val       = br_recover_call_pc_i;
      end else if ((br_redir_cfi_type_i == CFI_RET) && br_redir_actual_taken_i) begin
        spec_tos_next = br_recover_tos_i - RAS_ONE;
      end else begin
        spec_tos_next = br_recover_tos_i;
      end
    end else if (s3_ovr_i) begin
      hi_wr0_en  = 1'b1;
      hi_wr0_idx = s3_pre_tos_i;
      hi_wr0_val = s3_pre_top_i;
      if (s3_push_i) begin
        spec_tos_next = s3_tos_p1;
        wr1_en        = 1'b1;
        wr1_idx       = s3_tos_p1;
        wr1_val       = s3_push_pc_i;
      end else if (s3_pop_i) begin
        spec_tos_next = s3_pre_tos_i - RAS_ONE;
      end else begin
        spec_tos_next = s3_pre_tos_i;
      end
    end else if (s1_push_i) begin
      spec_tos_next = spec_tos_p1;
    end else if (s1_pop_i) begin
      spec_tos_next = spec_tos_q - RAS_ONE;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      spec_tos_q   <= RAS_ZERO;
      spec_valid_q <= '0;
    end else begin
      spec_tos_q <= spec_tos_next;
      if (trap_flush_i) begin
        spec_valid_q <= arch_valid_next;
      end else begin
        if (hi_wr0_en)                    spec_valid_q[hi_wr0_idx]  <= 1'b1;
        if (wr1_en)                       spec_valid_q[wr1_idx]     <= 1'b1;
        if (!hi_ovr_active && s1_push_i)  spec_valid_q[spec_tos_p1] <= 1'b1;
      end
    end
  end

  // Per-entry unpacked stack storage (no async reset -> dfxtp_2, zero shifters!)
  genvar gi;
  generate
    for (gi = 0; gi < CORE_RAS_DEPTH; gi = gi + 1) begin : gen_ras_slot
      logic [30:0] arch_slot_next;
      logic        is_s1_slot;
      assign arch_slot_next = (tr_call && (arch_tos_p1 == gi[CORE_RAS_W-1:0])) ? tr_ret_pc : arch_stack_q[gi];
      assign is_s1_slot     = (spec_tos_p1 == gi[CORE_RAS_W-1:0]);

      always_ff @(posedge clk_i) begin
        if (tr_call && (arch_tos_p1 == gi[CORE_RAS_W-1:0])) begin
          arch_stack_q[gi] <= tr_ret_pc;
        end
        if (trap_flush_i) begin
          spec_stack_q[gi] <= arch_slot_next;
        end else if (wr1_en && (wr1_idx == gi[CORE_RAS_W-1:0])) begin
          spec_stack_q[gi] <= wr1_val;
        end else if (hi_wr0_en && (hi_wr0_idx == gi[CORE_RAS_W-1:0])) begin
          spec_stack_q[gi] <= hi_wr0_val;
        end else if (s1_push_i && !hi_ovr_active && is_s1_slot) begin
          spec_stack_q[gi] <= s1_push_pc_i;
        end
      end
    end
  endgenerate

  assign ras_tos_o     = spec_tos_q;
  assign ras_top_val_o = spec_valid_q[spec_tos_q] ? spec_stack_q[spec_tos_q] : 31'd0;

  // 6-bit drift-free spec & registered arch RAS context hashes for SC_RAS (0.26ns FF -> u_tage_scl!)
  assign ras_hash_o      = spec_valid_q[spec_tos_q]
                           ? ({{(6-CORE_RAS_W){1'b0}}, spec_tos_q} ^ ras_top_val_o[5:0] ^ ras_top_val_o[11:6])
                           : 6'd0;
  assign arch_ras_hash_o = arch_ras_hash_q;

  logic unused_ok;
  assign unused_ok = &{1'b0, s2_ovr_i, s2_pre_tos_i, s2_pre_top_i, s2_push_i, s2_push_pc_i, s2_pop_i,
                       train_i.mispredicted, train_i.actual_target, train_i.meta};

endmodule
