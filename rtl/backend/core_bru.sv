// SPDX-License-Identifier: MIT
// Single-Cycle Branch & Jump Resolution Unit (Slot 0 EX0)
// Evaluates BEQ..BGEU / JAL / JALR, compares against FTQ prediction, and emits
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

  always_comb begin
    logic        taken;
    logic [31:0] fall_thru;
    logic [31:0] jump_tgt;
    logic [31:0] actual_next_pc;
    logic [2:0]  cfi_type;
    logic        misalign;
    logic        mispred;

    fall_thru = pc_i + (is_rvc_i ? 32'd2 : 32'd4);
    taken     = 1'b0;
    jump_tgt  = pc_i + imm_i;
    cfi_type  = CFI_BR;

    case (op_i)
      BRU_BEQ:  taken = (rs1_i == rs2_i);
      BRU_BNE:  taken = (rs1_i != rs2_i);
      BRU_BLT:  taken = ($signed(rs1_i) <  $signed(rs2_i));
      BRU_BGE:  taken = ($signed(rs1_i) >= $signed(rs2_i));
      BRU_BLTU: taken = (rs1_i <  rs2_i);
      BRU_BGEU: taken = (rs1_i >= rs2_i);
      BRU_JAL:  begin taken = 1'b1; cfi_type = CFI_JAL; end
      BRU_JALR: begin
        taken    = 1'b1;
        jump_tgt = (rs1_i + imm_i) & 32'hFFFF_FFFE;
        cfi_type = CFI_IND;
      end
      default:  taken = 1'b0;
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

endmodule
