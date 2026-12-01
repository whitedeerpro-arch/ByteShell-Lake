// SPDX-License-Identifier: MIT
// True Timing-Breaking 2-Entry Ready/Valid Skid Buffer with Synchronous Flush
//
// Breaks BOTH combinational paths:
//   - out_valid_o / out_data_o are purely registered (no in_valid_i -> out_valid_o path)
//   - in_ready_o               is purely registered  (no out_ready_i -> in_ready_o path)
// Sustains full 1.0 transfer/cycle throughput; payload flops omit async reset (dfxtp_2).

`timescale 1ns/1ps

module core_skid_buf #(
  parameter int DATA_W = 32
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              flush_i,

  input  logic              in_valid_i,
  output logic              in_ready_o,
  input  logic [DATA_W-1:0] in_data_i,

  output logic              out_valid_o,
  input  logic              out_ready_i,
  output logic [DATA_W-1:0] out_data_o
);

  logic              main_valid_q;
  logic              skid_valid_q;
  logic [DATA_W-1:0] main_data_q;
  logic [DATA_W-1:0] skid_data_q;

  logic in_fire;
  logic out_fire;

  assign out_valid_o = main_valid_q;
  assign out_data_o  = main_data_q;
  assign in_ready_o  = !skid_valid_q;

  assign in_fire  = in_valid_i && !skid_valid_q;
  assign out_fire = main_valid_q && out_ready_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      main_valid_q <= 1'b0;
      skid_valid_q <= 1'b0;
    end else if (flush_i) begin
      main_valid_q <= 1'b0;
      skid_valid_q <= 1'b0;
    end else begin
      if (!main_valid_q) begin
        // Buffer empty: skid_valid_q is guaranteed 0
        if (in_fire) begin
          main_valid_q <= 1'b1;
        end
      end else if (!skid_valid_q) begin
        // 1 item in main slot
        if (out_fire && !in_fire) begin
          main_valid_q <= 1'b0;
        end else if (!out_fire && in_fire) begin
          skid_valid_q <= 1'b1;
        end
      end else begin
        // 2 items (main + skid): in_fire is guaranteed 0
        if (out_fire) begin
          skid_valid_q <= 1'b0;
        end
      end
    end
  end

  // Payload flops intentionally omit async reset -> synthesizes to compact dfxtp_2
  always_ff @(posedge clk_i) begin
    if (!flush_i) begin
      if (!main_valid_q) begin
        if (in_fire) begin
          main_data_q <= in_data_i;
        end
      end else if (!skid_valid_q) begin
        if (out_fire && in_fire) begin
          main_data_q <= in_data_i;
        end else if (!out_fire && in_fire) begin
          skid_data_q <= in_data_i;
        end
      end else begin
        if (out_fire) begin
          main_data_q <= skid_data_q;
        end
      end
    end
  end

endmodule
