// SPDX-License-Identifier: MIT
// Single-Cycle 32-bit RV32I ALU (instantiated x2 in Slot 0 and Slot 1)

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
  logic        lt_s;
  logic        lt_u;

  assign shamt = b_i[4:0];
  assign lt_s  = ($signed(a_i) < $signed(b_i));
  assign lt_u  = (a_i < b_i);

  always_comb begin
    case (op_i)
      ALU_ADD:   res_o = a_i + b_i;
      ALU_SUB:   res_o = a_i - b_i;
      ALU_SLL:   res_o = a_i << shamt;
      ALU_SLT:   res_o = {31'd0, lt_s};
      ALU_SLTU:  res_o = {31'd0, lt_u};
      ALU_XOR:   res_o = a_i ^ b_i;
      ALU_SRL:   res_o = a_i >> shamt;
      ALU_SRA:   res_o = $unsigned($signed(a_i) >>> shamt);
      ALU_OR:    res_o = a_i | b_i;
      ALU_AND:   res_o = a_i & b_i;
      ALU_LUI:   res_o = b_i;
      ALU_AUIPC: res_o = pc_i + b_i;
      default:   res_o = 32'd0;
    endcase
  end

endmodule
