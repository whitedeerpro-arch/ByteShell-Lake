// SPDX-License-Identifier: MIT
// Single-Cycle Branch & Jump Resolution Unit (Slot 0 EX0)
// Evaluates BEQ..BGEU / JAL / JALR using Kogge-Stone parallel prefix adders
// (core_prefix_adder) for compare, jump target, and fall-through PC, then emits
// 1-cycle br_redir_t for instant 4-checkpoint recovery.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_bru #(
  parameter bit ENABLE_RVC = 1'b1
) (
  input  logic                    valid_i,
  input  logic [3:0]              op_i,
  input  logic [31:0]             rs1_i,
  input  logic [31:0]             rs2_i,
  input  logic [31:0]             imm_i,
  input  logic [31:0]             pc_i,
  input  logic                    is_rvc_i,
  input  logic                    pred_taken_i,
  input  logic [31:0]             pred_target_i,
  input  logic                    alloc_chkpt_i,
  input  logic [CORE_BR_ID_W-1:0] chkpt_id_i,
  input  logic [CORE_ROB_W-1:0]   rob_idx_i,
  input  logic [CORE_FTQ_W-1:0]   ftq_idx_i,
  input  logic [1:0]              ftq_offset_i,

  output logic [31:0]             link_val_o,
  output logic                    misalign_exc_o,
  output logic [31:0]             misalign_tval_o,
  output br_redir_t               redir_o
);

  logic [31:0] cmp_sum;
  logic        cmp_cout;
  logic        cmp_eq;
  logic        cmp_lt_u;
  logic        cmp_lt_s;

  logic [31:0] fall_thru;
  logic        ft_cout_unused;
  logic [31:0] tgt_base;
  logic [31:0] tgt_raw;
  logic        tgt_cout_unused;
  logic [31:0] jump_tgt;

  // Parallel prefix subtractor for BLT/BGE/BLTU/BGEU
  core_prefix_adder #(.WIDTH(32)) u_cmp_sub (
    .a_i    (rs1_i),
    .b_i    (~rs2_i),
    .cin_i  (1'b1),
    .sum_o  (cmp_sum),
    .cout_o (cmp_cout)
  );

  assign cmp_eq   = (rs1_i == rs2_i);
  assign cmp_lt_u = !cmp_cout;
  assign cmp_lt_s = (rs1_i[31] != rs2_i[31]) ? rs1_i[31] : cmp_sum[31];

  // Parallel prefix fall-through PC adder
  core_prefix_adder #(.WIDTH(32)) u_ft_add (
    .a_i    (pc_i),
    .b_i    (is_rvc_i ? 32'd2 : 32'd4),
    .cin_i  (1'b0),
    .sum_o  (fall_thru),
    .cout_o (ft_cout_unused)
  );

  // Parallel prefix branch/JAL/JALR target adder
  logic is_jalr;
  assign is_jalr  = (op_i == BRU_JALR) || (op_i == BRU_JALR_CALL) || (op_i == BRU_RET);
  assign tgt_base = is_jalr ? rs1_i : pc_i;

  core_prefix_adder #(.WIDTH(32)) u_tgt_add (
    .a_i    (tgt_base),
    .b_i    (imm_i),
    .cin_i  (1'b0),
    .sum_o  (tgt_raw),
    .cout_o (tgt_cout_unused)
  );

  assign jump_tgt = is_jalr ? {tgt_raw[31:1], 1'b0} : tgt_raw;

  always_comb begin
    logic        taken;
    logic [31:0] actual_next_pc;
    logic [2:0]  cfi_type;
    logic        misalign;
    logic        mispred;

    taken    = 1'b0;
    cfi_type = CFI_BR;

    case (op_i)
      BRU_BEQ:       taken = cmp_eq;
      BRU_BNE:       taken = !cmp_eq;
      BRU_BLT:       taken = cmp_lt_s;
      BRU_BGE:       taken = !cmp_lt_s;
      BRU_BLTU:      taken = cmp_lt_u;
      BRU_BGEU:      taken = !cmp_lt_u;
      BRU_JAL:       begin taken = 1'b1; cfi_type = CFI_JAL;   end
      BRU_CALL:      begin taken = 1'b1; cfi_type = CFI_CALL;  end
      BRU_JALR:      begin taken = 1'b1; cfi_type = CFI_IND;   end
      BRU_JALR_CALL: begin taken = 1'b1; cfi_type = CFI_ICALL; end
      BRU_RET:       begin taken = 1'b1; cfi_type = CFI_RET;   end
      default:       taken = 1'b0;
    endcase

    misalign       = taken && (!ENABLE_RVC) && (jump_tgt[1:0] != 2'b00);
    actual_next_pc = taken ? jump_tgt : fall_thru;
    mispred        = (!misalign) && ((taken != pred_taken_i) || (taken && (jump_tgt != pred_target_i)));

    link_val_o      = fall_thru;
    misalign_exc_o  = valid_i && misalign;
    misalign_tval_o = jump_tgt;

    redir_o              = '0;
    redir_o.valid        = valid_i && alloc_chkpt_i;
    redir_o.mispred      = valid_i && alloc_chkpt_i && mispred;
    redir_o.chkpt_id     = chkpt_id_i;
    redir_o.chkpt_mask   = (4'b0001 << chkpt_id_i);
    redir_o.rob_idx      = rob_idx_i;
    redir_o.ftq_idx      = ftq_idx_i;
    redir_o.ftq_offset   = ftq_offset_i;
    redir_o.is_rvc       = is_rvc_i;
    redir_o.cfi_type     = cfi_type;
    redir_o.actual_taken = taken;
    redir_o.target_pc    = actual_next_pc;
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, cmp_sum[30:0], ft_cout_unused, tgt_cout_unused};

endmodule
