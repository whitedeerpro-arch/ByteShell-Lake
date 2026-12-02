// SPDX-License-Identifier: MIT
// CoreKernel-O2 Structural Kogge-Stone Parallel Prefix Adder (WIDTH <= 64: 32, 33, 64, ...)
//
// Uses explicit per-stage wires (s0..s6) so Verilator 4.028 emits 0 UNOPTFLAT/UNUSED
// warnings, sv2v v0.0.11 lowers cleanly, and Yosys/ABC preserves O(log2 N) depth
// instead of falling back to O(N) `maj3` ripple-carry chains.
//
// Formally proven equivalent to `{cout_o, sum_o} = a_i + b_i + cin_i` via Yosys SAT
// (`equiv_status -assert`) for WIDTH = 32, 33, and 64.

`timescale 1ns/1ps

module core_prefix_adder #(
  parameter int WIDTH = 32
) (
  input  logic [WIDTH-1:0] a_i,
  input  logic [WIDTH-1:0] b_i,
  input  logic             cin_i,
  output logic [WIDTH-1:0] sum_o,
  output logic             cout_o
);

  function automatic logic [WIDTH-1:0] ks_g_step(
    input logic [WIDTH-1:0] g_in,
    input logic [WIDTH-1:0] p_in,
    input int               dist_v
  );
    logic [WIDTH-1:0] g_out;
    for (int i = 0; i < WIDTH; i = i + 1) begin
      if (i < dist_v) begin
        g_out[i] = g_in[i];
      end else begin
        g_out[i] = g_in[i] | (p_in[i] & g_in[i - dist_v]);
      end
    end
    ks_g_step = g_out;
  endfunction

  function automatic logic [WIDTH-1:0] ks_p_step(
    input logic [WIDTH-1:0] p_in,
    input int               dist_v
  );
    logic [WIDTH-1:0] p_out;
    for (int i = 0; i < WIDTH; i = i + 1) begin
      if (i < dist_v) begin
        p_out[i] = p_in[i];
      end else begin
        p_out[i] = p_in[i] & p_in[i - dist_v];
      end
    end
    ks_p_step = p_out;
  endfunction

  logic [WIDTH-1:0] p_init, g_init;
  logic [WIDTH-1:0] g_s0, p_s0;
  logic [WIDTH-1:0] g_s1, p_s1;
  logic [WIDTH-1:0] g_s2, p_s2;
  logic [WIDTH-1:0] g_s3, p_s3;
  logic [WIDTH-1:0] g_s4, p_s4;
  logic [WIDTH-1:0] g_s5;
  logic [WIDTH-1:0] g_final;

  assign p_init = a_i ^ b_i;
  assign g_init = a_i & b_i;

  // Absorb cin_i into bit 0
  assign g_s0 = {g_init[WIDTH-1:1], g_init[0] | (p_init[0] & cin_i)};
  assign p_s0 = {p_init[WIDTH-1:1], 1'b0};

  // Stage 1..5 cover up to WIDTH = 32 (dist = 1, 2, 4, 8, 16)
  assign g_s1 = ks_g_step(g_s0, p_s0, 1);
  assign p_s1 = ks_p_step(p_s0, 1);

  assign g_s2 = ks_g_step(g_s1, p_s1, 2);
  assign p_s2 = ks_p_step(p_s1, 2);

  assign g_s3 = ks_g_step(g_s2, p_s2, 4);
  assign p_s3 = ks_p_step(p_s2, 4);

  assign g_s4 = ks_g_step(g_s3, p_s3, 8);
  assign p_s4 = ks_p_step(p_s3, 8);

  assign g_s5 = ks_g_step(g_s4, p_s4, 16);

  generate
    if (WIDTH > 32) begin : gen_stage6
      logic [WIDTH-1:0] p_s5;
      assign p_s5    = ks_p_step(p_s4, 16);
      assign g_final = ks_g_step(g_s5, p_s5, 32);
    end else begin : gen_no_stage6
      assign g_final = g_s5;
    end
  endgenerate

  assign sum_o  = p_init ^ {g_final[WIDTH-2:0], cin_i};
  assign cout_o = g_final[WIDTH-1];

endmodule
