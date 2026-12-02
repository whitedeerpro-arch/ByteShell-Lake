// SPDX-License-Identifier: MIT
// RV32M Multiply / Divide Unit (Slot 1 EX1)
// - MUL/MULH/MULHSU/MULHU: 3-cycle pipelined 17x17 split multiplier (SKY130A 7.5ns SS clean)
// - DIV/DIVU/REM/REMU:     33-cycle iterative restoring divider (1-cycle special cases)
// - Full 1-cycle branch-checkpoint squash (br_redir_i) & trap flush support.
// - Single-outstanding blocking MDU busy signal (IQ_ALU1 gates new MDU issue while busy).

`timescale 1ns/1ps
`include "core_defs.svh"

module core_mdu (
  input  logic                      clk_i,
  input  logic                      rst_ni,
  input  br_redir_t                 br_redir_i,
  input  trap_flush_t               trap_flush_i,

  input  logic                      req_valid_i,
  input  logic [2:0]                req_op_i,       // mdu_op_e
  input  logic [31:0]               req_a_i,
  input  logic [31:0]               req_b_i,
  input  logic [CORE_ROB_W-1:0]     req_rob_idx_i,
  input  logic                      req_rd_en_i,
  input  logic [CORE_PRF_W-1:0]     req_pd_i,
  input  logic [CORE_BR_MASK_W-1:0] req_br_dep_i,

  output logic                      busy_o,
  output logic                      div_almost_done_o, // 2 cycles before DIV wb_o (gates IQ1)
  output logic                      wkp_valid_o,    // 1 cycle ahead of wb_o
  output logic [CORE_PRF_W-1:0]     wkp_pd_o,
  output cdb_wb_t                   wb_o
);

  typedef enum logic [1:0] {
    ST_MDU_IDLE = 2'd0,
    ST_MDU_MUL1 = 2'd1,
    ST_MDU_MUL2 = 2'd2,
    ST_MDU_DIV  = 2'd3
  } mdu_state_e;

  mdu_state_e                state_q;
  logic [2:0]                op_q;
  logic [CORE_ROB_W-1:0]     rob_idx_q;
  logic                      rd_en_q;
  logic [CORE_PRF_W-1:0]     pd_q;
  logic [CORE_BR_MASK_W-1:0] br_dep_q;

  // Split 17x17 multiplier pipeline regs (dfxtp_2: no async reset)
  logic signed [33:0]        p00_q;
  logic signed [33:0]        p01_q;
  logic signed [33:0]        p10_q;
  logic signed [33:0]        p11_q;
  logic [63:0]               mul_sum_a_q;
  logic [63:0]               mul_sum_b_q;

  // Iterative divider regs
  logic [5:0]                div_cnt_q;
  logic [31:0]               div_rem_q;
  logic [31:0]               div_quo_q;
  logic [31:0]               div_den_q;
  logic                      div_neg_q_q;
  logic                      div_neg_r_q;
  logic                      div_special_q;
  logic [31:0]               div_special_res_q;

  logic kill_active;
  logic req_killed;
  logic [CORE_BR_MASK_W-1:0] br_dep_next;

  assign kill_active = trap_flush_i.flush_valid ||
                       (br_redir_i.valid && br_redir_i.mispred &&
                        ((br_dep_q & br_redir_i.chkpt_mask) != 4'b0000));
  assign req_killed  = trap_flush_i.flush_valid ||
                       (br_redir_i.valid && br_redir_i.mispred &&
                        ((req_br_dep_i & br_redir_i.chkpt_mask) != 4'b0000));
  assign br_dep_next = (br_redir_i.valid && !br_redir_i.mispred) ?
                       (br_dep_q & ~br_redir_i.chkpt_mask) : br_dep_q;

  assign busy_o            = (state_q != ST_MDU_IDLE);
  assign div_almost_done_o = (state_q == ST_MDU_DIV) && (div_cnt_q == 6'd2);

  // Combinational final outputs for MUL2 and final cycle of DIV
  logic [63:0] mul_final;
  logic        mul_final_cout_unused;
  logic [31:0] mul_res;
  logic [31:0] div_res;
  logic        done_mul;
  logic        done_div;

  // 64-bit Kogge-Stone CPA for MUL2 final sum
  core_prefix_adder #(.WIDTH(64)) u_mul_final_add (
    .a_i    (mul_sum_a_q),
    .b_i    (mul_sum_b_q),
    .cin_i  (1'b0),
    .sum_o  (mul_final),
    .cout_o (mul_final_cout_unused)
  );
  assign mul_res = (op_q == MDU_MUL) ? mul_final[31:0] : mul_final[63:32];

  // Precomputed 64-bit Kogge-Stone sums for MUL1 stage & 33-bit Kogge-Stone subtractor for DIV
  logic [63:0] mul1_term00, mul1_term01, mul1_term10, mul1_term11;
  logic [63:0] mul1_sum_a, mul1_sum_b;
  logic        mul1_ca_unused, mul1_cb_unused;
  logic [32:0] div_rem_shift;
  logic [32:0] div_diff;
  logic        div_sub_cout_unused;

  assign mul1_term00 = {{30{p00_q[33]}}, p00_q};
  assign mul1_term01 = {{14{p01_q[33]}}, p01_q, 16'd0};
  assign mul1_term10 = {{14{p10_q[33]}}, p10_q, 16'd0};
  assign mul1_term11 = {p11_q[31:0], 32'd0};

  core_prefix_adder #(.WIDTH(64)) u_mul1_add_a (
    .a_i    (mul1_term00),
    .b_i    (mul1_term11),
    .cin_i  (1'b0),
    .sum_o  (mul1_sum_a),
    .cout_o (mul1_ca_unused)
  );

  core_prefix_adder #(.WIDTH(64)) u_mul1_add_b (
    .a_i    (mul1_term01),
    .b_i    (mul1_term10),
    .cin_i  (1'b0),
    .sum_o  (mul1_sum_b),
    .cout_o (mul1_cb_unused)
  );

  assign div_rem_shift = {div_rem_q, div_quo_q[31]};
  core_prefix_adder #(.WIDTH(33)) u_div_sub (
    .a_i    (div_rem_shift),
    .b_i    (~{1'b0, div_den_q}),
    .cin_i  (1'b1),
    .sum_o  (div_diff),
    .cout_o (div_sub_cout_unused)
  );

  logic [31:0] div_q_neg, div_r_neg;
  logic        div_qn_cout_unused, div_rn_cout_unused;
  core_prefix_adder #(.WIDTH(32)) u_div_q_neg (
    .a_i    (~div_quo_q),
    .b_i    (32'd0),
    .cin_i  (1'b1),
    .sum_o  (div_q_neg),
    .cout_o (div_qn_cout_unused)
  );
  core_prefix_adder #(.WIDTH(32)) u_div_r_neg (
    .a_i    (~div_rem_q),
    .b_i    (32'd0),
    .cin_i  (1'b1),
    .sum_o  (div_r_neg),
    .cout_o (div_rn_cout_unused)
  );

  always_comb begin
    logic [31:0] q_signed;
    logic [31:0] r_signed;
    q_signed = div_neg_q_q ? div_q_neg : div_quo_q;
    r_signed = div_neg_r_q ? div_r_neg : div_rem_q;
    if (div_special_q) begin
      div_res = div_special_res_q;
    end else if (op_q == MDU_DIV || op_q == MDU_DIVU) begin
      div_res = q_signed;
    end else begin
      div_res = r_signed;
    end
  end

  assign done_mul = (state_q == ST_MDU_MUL2) && !kill_active;
  assign done_div = (state_q == ST_MDU_DIV) && (div_cnt_q == 6'd0) && !kill_active;

  // 1-cycle-early wakeup broadcast (purely from registered state_q/pd_q; decoupled from br_redir!)
  assign wkp_valid_o = rd_en_q && (pd_q != {CORE_PRF_W{1'b0}}) &&
                       ((state_q == ST_MDU_MUL1) || ((state_q == ST_MDU_DIV) && (div_cnt_q == 6'd1)));
  assign wkp_pd_o    = pd_q;

  always_comb begin
    wb_o           = '0;
    wb_o.valid     = done_mul || done_div;
    wb_o.rob_idx   = rob_idx_q;
    wb_o.rd_en     = rd_en_q;
    wb_o.pd        = pd_q;
    wb_o.data      = done_mul ? mul_res : div_res;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q  <= ST_MDU_IDLE;
      br_dep_q <= 4'b0000;
    end else if (trap_flush_i.flush_valid) begin
      state_q  <= ST_MDU_IDLE;
      br_dep_q <= 4'b0000;
    end else begin
      case (state_q)
        ST_MDU_IDLE: begin
          if (req_valid_i && !req_killed) begin
            br_dep_q <= (br_redir_i.valid && !br_redir_i.mispred) ?
                        (req_br_dep_i & ~br_redir_i.chkpt_mask) : req_br_dep_i;
            if (req_op_i[2] == 1'b0) begin
              state_q <= ST_MDU_MUL1;
            end else begin
              state_q <= ST_MDU_DIV;
            end
          end
        end

        ST_MDU_MUL1: begin
          if (kill_active) begin
            state_q <= ST_MDU_IDLE;
          end else begin
            br_dep_q <= br_dep_next;
            state_q  <= ST_MDU_MUL2;
          end
        end

        ST_MDU_MUL2: begin
          state_q <= ST_MDU_IDLE;
        end

        ST_MDU_DIV: begin
          if (kill_active || (div_cnt_q == 6'd0)) begin
            state_q <= ST_MDU_IDLE;
          end else begin
            br_dep_q <= br_dep_next;
          end
        end
      endcase
    end
  end

  // Datapath registers (no async reset -> dfxtp_2)
  always_ff @(posedge clk_i) begin
    case (state_q)
      ST_MDU_IDLE: begin
        if (req_valid_i && !req_killed) begin
          op_q      <= req_op_i;
          rob_idx_q <= req_rob_idx_i;
          rd_en_q   <= req_rd_en_i;
          pd_q      <= req_pd_i;

          if (req_op_i[2] == 1'b0) begin
            // Split 17x17 signed/unsigned partial products
            logic               a_signed, b_signed;
            logic signed [16:0] a_lo, a_hi, b_lo, b_hi;
            a_signed = (req_op_i == MDU_MULH) || (req_op_i == MDU_MULHSU);
            b_signed = (req_op_i == MDU_MULH);
            a_lo     = $signed({1'b0, req_a_i[15:0]});
            b_lo     = $signed({1'b0, req_b_i[15:0]});
            a_hi     = $signed({a_signed ? req_a_i[31] : 1'b0, req_a_i[31:16]});
            b_hi     = $signed({b_signed ? req_b_i[31] : 1'b0, req_b_i[31:16]});
            p00_q    <= a_lo * b_lo;
            p01_q    <= a_lo * b_hi;
            p10_q    <= a_hi * b_lo;
            p11_q    <= a_hi * b_hi;
          end else begin
            // Divider setup & RV32M special-case fast path
            logic        is_signed;
            logic        is_rem;
            logic        a_neg, b_neg;
            logic [31:0] a_abs, b_abs;
            is_signed = (req_op_i == MDU_DIV) || (req_op_i == MDU_REM);
            is_rem    = (req_op_i == MDU_REM) || (req_op_i == MDU_REMU);
            a_neg     = is_signed && req_a_i[31];
            b_neg     = is_signed && req_b_i[31];
            a_abs     = a_neg ? (~req_a_i + 32'd1) : req_a_i;
            b_abs     = b_neg ? (~req_b_i + 32'd1) : req_b_i;

            if (req_b_i == 32'd0) begin
              div_special_q     <= 1'b1;
              div_special_res_q <= is_rem ? req_a_i : 32'hFFFF_FFFF;
              div_cnt_q         <= 6'd1;
            end else if (is_signed && (req_a_i == 32'h8000_0000) && (req_b_i == 32'hFFFF_FFFF)) begin
              div_special_q     <= 1'b1;
              div_special_res_q <= is_rem ? 32'd0 : 32'h8000_0000;
              div_cnt_q         <= 6'd1;
            end else begin
              div_special_q <= 1'b0;
              div_rem_q     <= 32'd0;
              div_quo_q     <= a_abs;
              div_den_q     <= b_abs;
              div_neg_q_q   <= a_neg ^ b_neg;
              div_neg_r_q   <= a_neg;
              div_cnt_q     <= 6'd32;
            end
          end
        end
      end

      ST_MDU_MUL1: begin
        mul_sum_a_q <= mul1_sum_a;
        mul_sum_b_q <= mul1_sum_b;
      end

      ST_MDU_DIV: begin
        if (div_cnt_q != 6'd0) begin
          if (!div_special_q) begin
            if (!div_diff[32]) begin
              div_rem_q <= div_diff[31:0];
              div_quo_q <= {div_quo_q[30:0], 1'b1};
            end else begin
              div_rem_q <= div_rem_shift[31:0];
              div_quo_q <= {div_quo_q[30:0], 1'b0};
            end
          end
          div_cnt_q <= div_cnt_q - 6'd1;
        end
      end

      default: begin end
    endcase
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, mul_final_cout_unused, mul1_ca_unused, mul1_cb_unused,
                       div_sub_cout_unused, div_qn_cout_unused, div_rn_cout_unused};

endmodule
