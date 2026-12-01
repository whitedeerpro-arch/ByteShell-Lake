// SPDX-License-Identifier: MIT
// Yosys-0.38-Native Synchronous FWFT FIFO with Synchronous Flush
//
// - Power-of-two DEPTH (>= 2).
// - True combinational FWFT read output (mem[rd_ptr]) without stale-word bugs.
// - No combinational pop_ready -> push_ready path (push_ready_o = !full).
// - Payload storage omits async reset (dfxtp_2 friendly).

`timescale 1ns/1ps

module core_sync_fifo #(
  parameter int DATA_W = 32,
  parameter int DEPTH  = 8,
  parameter int PTR_W  = $clog2(DEPTH)
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              flush_i,

  input  logic              push_valid_i,
  output logic              push_ready_o,
  input  logic [DATA_W-1:0] push_data_i,

  output logic              pop_valid_o,
  input  logic              pop_ready_i,
  output logic [DATA_W-1:0] pop_data_o,

  output logic [PTR_W:0]    count_o
);

  logic [DATA_W-1:0] mem [0:DEPTH-1];
  logic [PTR_W:0]    wr_ptr_q;
  logic [PTR_W:0]    rd_ptr_q;

  logic [PTR_W-1:0]  wr_idx;
  logic [PTR_W-1:0]  rd_idx;
  logic              full;
  logic              empty;
  logic              do_push;
  logic              do_pop;

  assign wr_idx       = wr_ptr_q[PTR_W-1:0];
  assign rd_idx       = rd_ptr_q[PTR_W-1:0];
  assign empty        = (wr_ptr_q == rd_ptr_q);
  assign full         = (wr_ptr_q[PTR_W] != rd_ptr_q[PTR_W]) && (wr_idx == rd_idx);
  assign count_o      = wr_ptr_q - rd_ptr_q;

  assign push_ready_o = !full;
  assign pop_valid_o  = !empty;
  assign pop_data_o   = mem[rd_idx];

  assign do_push      = push_valid_i && !full;
  assign do_pop       = pop_ready_i && !empty;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_ptr_q <= {(PTR_W+1){1'b0}};
      rd_ptr_q <= {(PTR_W+1){1'b0}};
    end else if (flush_i) begin
      wr_ptr_q <= {(PTR_W+1){1'b0}};
      rd_ptr_q <= {(PTR_W+1){1'b0}};
    end else begin
      if (do_push) begin
        wr_ptr_q <= wr_ptr_q + {{PTR_W{1'b0}}, 1'b1};
      end
      if (do_pop) begin
        rd_ptr_q <= rd_ptr_q + {{PTR_W{1'b0}}, 1'b1};
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (!flush_i && do_push) begin
      mem[wr_idx] <= push_data_i;
    end
  end

endmodule
