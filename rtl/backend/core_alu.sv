// SPDX-License-Identifier: MIT
// Single-Cycle 32-bit RV32I ALU (instantiated x2 in Slot 0 and Slot 1)
// Uses a single shared 32-bit Kogge-Stone parallel prefix adder (core_prefix_adder)
// for ADD, SUB, SLT, SLTU, and AUIPC to eliminate O(N) ripple-carry chains.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_alu (
  input  logic [3:0]  op_i,
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  input  logic [31:0] pc_i,
  output logic [31:0] res_o
);

  logic [4:0]  shamt;
  logic        is_sub;
  logic [31:0] add_a;
  logic [31:0] add_b;
  logic [31:0] add_sum;
  logic        add_cout;
  logic        lt_s;
  logic        lt_u;

  assign shamt  = b_i[4:0];
  assign is_sub = (op_i == ALU_SUB) || (op_i == ALU_SLT) || (op_i == ALU_SLTU);
  assign add_a  = (op_i == ALU_AUIPC) ? pc_i : a_i;
  assign add_b  = is_sub ? ~b_i : b_i;

  core_prefix_adder #(.WIDTH(32)) u_add (
    .a_i    (add_a),
    .b_i    (add_b),
    .cin_i  (is_sub),
    .sum_o  (add_sum),
    .cout_o (add_cout)
  );

  // Unsigned a < b iff borrow occurs on (a + ~b + 1); signed handles sign-diff without overflow
  assign lt_u = !add_cout;
  assign lt_s = (a_i[31] != b_i[31]) ? a_i[31] : add_sum[31];

  always_comb begin
    case (op_i)
      ALU_ADD:   res_o = add_sum;
      ALU_SUB:   res_o = add_sum;
      ALU_SLL:   res_o = a_i << shamt;
      ALU_SLT:   res_o = {31'd0, lt_s};
      ALU_SLTU:  res_o = {31'd0, lt_u};
      ALU_XOR:   res_o = a_i ^ b_i;
      ALU_SRL:   res_o = a_i >> shamt;
      ALU_SRA:   res_o = $unsigned($signed(a_i) >>> shamt);
      ALU_OR:    res_o = a_i | b_i;
      ALU_AND:   res_o = a_i & b_i;
      ALU_LUI:   res_o = b_i;
      ALU_AUIPC: res_o = add_sum;
      default:   res_o = 32'd0;
    endcase
  end

endmodule
