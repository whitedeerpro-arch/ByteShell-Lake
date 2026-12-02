// SPDX-License-Identifier: MIT
// CoreKernel-O2 8-Entry 2-Wide Circular Instruction Buffer (IFU -> Mid-End Decode)
//
// Features:
//   - 2-wide enqueue (supports 0, 1, or 2 packets/cycle; partial 1-of-2 accept when free==1).
//   - 2-wide FWFT dequeue (supports 0, 1, or 2 pops/cycle in strict FIFO order).
//   - Zero combinational path from deq_ready_i to enq_ready_o / enq_can_accept_2_o.
//   - Synchronous flush_i clears pointers in 1 cycle.
//   - Payload array omits async reset so SKY130A maps storage to compact dfxtp_2 FFs.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_ibuf #(
  parameter int DEPTH = CORE_IBUF_ENTRIES,
  parameter int PTR_W = $clog2(DEPTH)
) (
  input  logic                clk_i,
  input  logic                rst_ni,
  input  logic                flush_i,

  // 2-wide enqueue from core_ifu (lane 0 is older)
  input  logic [1:0]          enq_valid_i,
  input  if_ibuf_pkt_t [1:0]  enq_pkt_i,
  output logic [1:0]          enq_ready_o,
  output logic                enq_can_accept_2_o,

  // 2-wide FWFT dequeue to core_midend (lane 0 is older)
  output logic [1:0]          deq_valid_o,
  output if_ibuf_pkt_t [1:0]  deq_pkt_o,
  input  logic [1:0]          deq_ready_i,

  output logic [PTR_W:0]      count_o
);

  localparam logic [PTR_W:0]   DEPTH_U = DEPTH[PTR_W:0];
  localparam logic [PTR_W:0]   ONE_PTR = {{PTR_W{1'b0}}, 1'b1};
  localparam logic [PTR_W:0]   TWO_PTR = {{(PTR_W-1){1'b0}}, 2'b10};
  localparam logic [PTR_W-1:0] ONE_IDX = {{(PTR_W-1){1'b0}}, 1'b1};
  localparam logic [PTR_W-1:0] TWO_IDX = {{(PTR_W-2){1'b0}}, 2'b10};

  // Payload storage (deliberately no async reset -> dfxtp_2)
  if_ibuf_pkt_t mem [0:DEPTH-1];

  logic [PTR_W:0]   wr_ptr_q;
  logic [PTR_W:0]   rd_ptr_q;
  logic [PTR_W-1:0] rd_idx1_q;

  logic [PTR_W:0]   count;
  logic [PTR_W:0]   free_slots;
  logic [PTR_W-1:0] wr_idx0;
  logic [PTR_W-1:0] wr_idx1;
  logic [PTR_W-1:0] rd_idx0;
  logic [PTR_W-1:0] rd_idx1;
  logic [PTR_W:0]   rd_ptr_p1;
  logic [PTR_W:0]   rd_ptr_p2;
  logic [PTR_W-1:0] rd_idx1_p1;
  logic [PTR_W-1:0] rd_idx1_p2;

  logic             can_enq1;
  logic             can_enq2;
  logic             enq_fire0;
  logic             enq_fire1;
  if_ibuf_pkt_t     enq_wdata0;
  if_ibuf_pkt_t     enq_wdata1;
  logic [1:0]       enq_cnt;
  logic             deq_fire0;
  logic             deq_fire1;

  if_ibuf_pkt_t     rd_pkt0_raw;
  if_ibuf_pkt_t     rd_pkt1_raw;

  assign count      = wr_ptr_q - rd_ptr_q;
  assign free_slots = DEPTH_U - count;
  assign count_o    = count;

  assign wr_idx0    = wr_ptr_q[PTR_W-1:0];
  assign wr_idx1    = wr_ptr_q[PTR_W-1:0] + ONE_IDX;
  assign rd_idx0    = rd_ptr_q[PTR_W-1:0];
  assign rd_idx1    = rd_idx1_q;
  assign rd_ptr_p1  = rd_ptr_q + ONE_PTR;
  assign rd_ptr_p2  = rd_ptr_q + TWO_PTR;
  assign rd_idx1_p1 = rd_idx1_q + ONE_IDX;
  assign rd_idx1_p2 = rd_idx1_q + TWO_IDX;

  assign can_enq1           = (free_slots >= ONE_PTR);
  assign can_enq2           = (free_slots >= TWO_PTR);
  assign enq_ready_o        = {can_enq2, can_enq1};
  assign enq_can_accept_2_o = can_enq2;

  assign deq_valid_o[0]     = (count >= ONE_PTR);
  assign deq_valid_o[1]     = (count >= TWO_PTR);

  // FWFT read outputs with masked .valid bits
  assign rd_pkt0_raw = mem[rd_idx0];
  assign rd_pkt1_raw = mem[rd_idx1];

  always_comb begin
    deq_pkt_o[0]       = rd_pkt0_raw;
    deq_pkt_o[0].valid = deq_valid_o[0];
    deq_pkt_o[1]       = rd_pkt1_raw;
    deq_pkt_o[1].valid = deq_valid_o[1];
  end

  // Enqueue arbitration (handles {00, 01, 10, 11} cleanly)
  always_comb begin
    enq_fire0  = 1'b0;
    enq_fire1  = 1'b0;
    enq_wdata0 = enq_pkt_i[0];
    enq_wdata1 = enq_pkt_i[1];
    enq_cnt    = 2'd0;

    if (enq_valid_i[0] && enq_valid_i[1]) begin
      if (can_enq2) begin
        enq_fire0  = 1'b1;
        enq_fire1  = 1'b1;
        enq_wdata0 = enq_pkt_i[0];
        enq_wdata1 = enq_pkt_i[1];
        enq_cnt    = 2'd2;
      end else if (can_enq1) begin
        enq_fire0  = 1'b1;
        enq_wdata0 = enq_pkt_i[0];
        enq_cnt    = 2'd1;
      end
    end else if (enq_valid_i[0]) begin
      if (can_enq1) begin
        enq_fire0  = 1'b1;
        enq_wdata0 = enq_pkt_i[0];
        enq_cnt    = 2'd1;
      end
    end else if (enq_valid_i[1]) begin
      if (can_enq1) begin
        enq_fire0  = 1'b1;
        enq_wdata0 = enq_pkt_i[1];
        enq_cnt    = 2'd1;
      end
    end
  end

  // Dequeue arbitration (in-order: lane 1 can pop only if lane 0 also pops)
  assign deq_fire0 = deq_valid_o[0] && deq_ready_i[0];
  assign deq_fire1 = deq_fire0 && deq_valid_o[1] && deq_ready_i[1];

  // Pointer registers (async reset + synchronous flush; precomputed p1/p2 muxes!)
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_ptr_q  <= {(PTR_W+1){1'b0}};
      rd_ptr_q  <= {(PTR_W+1){1'b0}};
      rd_idx1_q <= ONE_IDX;
    end else if (flush_i) begin
      wr_ptr_q  <= {(PTR_W+1){1'b0}};
      rd_ptr_q  <= {(PTR_W+1){1'b0}};
      rd_idx1_q <= ONE_IDX;
    end else begin
      wr_ptr_q  <= wr_ptr_q + {{(PTR_W-1){1'b0}}, enq_cnt};
      rd_ptr_q  <= deq_fire1 ? rd_ptr_p2 : (deq_fire0 ? rd_ptr_p1 : rd_ptr_q);
      rd_idx1_q <= deq_fire1 ? rd_idx1_p2 : (deq_fire0 ? rd_idx1_p1 : rd_idx1_q);
    end
  end

  // Payload array writes (no async reset -> dfxtp_2)
  always_ff @(posedge clk_i) begin
    if (!flush_i) begin
      if (enq_fire0) begin
        mem[wr_idx0] <= enq_wdata0;
      end
      if (enq_fire1) begin
        mem[wr_idx1] <= enq_wdata1;
      end
    end
  end

`ifndef SYNTHESIS
  initial begin
    if (DEPTH < 4 || ((DEPTH & (DEPTH - 1)) != 0)) begin
      $fatal(1, "core_ibuf: DEPTH (%0d) must be a power of 2 >= 4", DEPTH);
    end
  end
`endif

endmodule
