// SPDX-License-Identifier: MIT
// Unified 64 x 32-bit Physical Register File (6R3W) for CoreKernel-O2
//
// - p0 is hardwired zero.
// - Storage flops omit async reset so SKY130A synthesizes to compact dfxtp_2 cells.
// - Combinational read + same-cycle WB forwarding (for RF stage).

`timescale 1ns/1ps
`include "core_defs.svh"

module core_prf (
  input  logic                                 clk_i,

  // 6 Read Ports (Slot0: 0,1 | Slot1: 2,3 | Slot2: 4,5)
  input  logic [5:0][CORE_PRF_W-1:0]           raddr_i,
  output logic [5:0][31:0]                     rdata_o,

  // 3 Write Ports (CDB 0, 1, 2)
  input  logic [2:0]                           we_i,
  input  logic [2:0][CORE_PRF_W-1:0]           waddr_i,
  input  logic [2:0][31:0]                     wdata_i
);

  logic [31:0] regs_q [1:CORE_PRF_ENTRIES-1];

  always_ff @(posedge clk_i) begin
    for (int w = 0; w < 3; w = w + 1) begin
      if (we_i[w] && (waddr_i[w] != {CORE_PRF_W{1'b0}})) begin
        regs_q[waddr_i[w]] <= wdata_i[w];
      end
    end
  end

  always_comb begin
    for (int r = 0; r < 6; r = r + 1) begin
      if (raddr_i[r] == {CORE_PRF_W{1'b0}}) begin
        rdata_o[r] = 32'd0;
      end else if (we_i[0] && (waddr_i[0] == raddr_i[r])) begin
        rdata_o[r] = wdata_i[0];
      end else if (we_i[1] && (waddr_i[1] == raddr_i[r])) begin
        rdata_o[r] = wdata_i[1];
      end else if (we_i[2] && (waddr_i[2] == raddr_i[r])) begin
        rdata_o[r] = wdata_i[2];
      end else begin
        rdata_o[r] = regs_q[raddr_i[r]];
      end
    end
  end

endmodule
