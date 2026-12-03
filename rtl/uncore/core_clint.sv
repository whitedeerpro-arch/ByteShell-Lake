// SPDX-License-Identifier: MIT
// RISC-V Standard CLINT (Core-Local Interruptor) at 0x0200_0000
// Implements msip (+0x0000), mtimecmp (+0x4000/+0x4004), mtime (+0xBFF8/+0xBFFC)
// with exact 64-bit unsigned (mtime >= mtimecmp) timer interrupt generation.

`timescale 1ns/1ps
`include "core_mem_defs.svh"

module core_clint #(
  parameter int MTIME_DIV = 1   // Clock ticks per mtime increment (1 for fast sim, configurable)
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  input  mmio_req_t   req_i,
  output mmio_rsp_t   rsp_o,

  output logic [63:0] mtime_o,
  output logic        irq_msip_o,
  output logic        irq_mtip_o
);

  logic        msip_q;
  logic [63:0] mtime_q;
  logic [63:0] mtimecmp_q;
  logic [15:0] div_cnt_q;

  assign mtime_o    = mtime_q;
  assign irq_msip_o = msip_q;
  assign irq_mtip_o = (mtime_q >= mtimecmp_q);

  logic [15:0] off;
  logic        wr_mtime;
  assign off      = {req_i.addr[15:2], 2'b00};
  assign wr_mtime = req_i.valid && req_i.we && ((off == 16'hBFF8) || (off == 16'hBFFC));

  // 1-cycle registered MMIO response
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      msip_q     <= 1'b0;
      mtime_q    <= 64'd0;
      mtimecmp_q <= 64'hFFFF_FFFF_FFFF_FFFF;
      div_cnt_q  <= 16'd0;
      rsp_o      <= '0;
    end else begin
      // Free-running mtime counter (suppressed on direct MMIO write to prevent carry leak into mtime_hi!)
      if (MTIME_DIV <= 1) begin
        if (!wr_mtime) mtime_q <= mtime_q + 64'd1;
      end else if (div_cnt_q == (MTIME_DIV[15:0] - 16'd1)) begin
        div_cnt_q <= 16'd0;
        if (!wr_mtime) mtime_q <= mtime_q + 64'd1;
      end else begin
        div_cnt_q <= div_cnt_q + 16'd1;
      end

      rsp_o.valid <= req_i.valid;
      rsp_o.err   <= 1'b0;
      rsp_o.rdata <= 32'd0;

      if (req_i.valid) begin
        if (req_i.we) begin
          case (off)
            16'h0000: if (req_i.wstrb[0]) msip_q <= req_i.wdata[0];
            16'h4000: begin
              if (req_i.wstrb[0]) mtimecmp_q[7:0]   <= req_i.wdata[7:0];
              if (req_i.wstrb[1]) mtimecmp_q[15:8]  <= req_i.wdata[15:8];
              if (req_i.wstrb[2]) mtimecmp_q[23:16] <= req_i.wdata[23:16];
              if (req_i.wstrb[3]) mtimecmp_q[31:24] <= req_i.wdata[31:24];
            end
            16'h4004: begin
              if (req_i.wstrb[0]) mtimecmp_q[39:32] <= req_i.wdata[7:0];
              if (req_i.wstrb[1]) mtimecmp_q[47:40] <= req_i.wdata[15:8];
              if (req_i.wstrb[2]) mtimecmp_q[55:48] <= req_i.wdata[23:16];
              if (req_i.wstrb[3]) mtimecmp_q[63:56] <= req_i.wdata[31:24];
            end
            16'hBFF8: begin
              if (req_i.wstrb[0]) mtime_q[7:0]   <= req_i.wdata[7:0];
              if (req_i.wstrb[1]) mtime_q[15:8]  <= req_i.wdata[15:8];
              if (req_i.wstrb[2]) mtime_q[23:16] <= req_i.wdata[23:16];
              if (req_i.wstrb[3]) mtime_q[31:24] <= req_i.wdata[31:24];
            end
            16'hBFFC: begin
              if (req_i.wstrb[0]) mtime_q[39:32] <= req_i.wdata[7:0];
              if (req_i.wstrb[1]) mtime_q[47:40] <= req_i.wdata[15:8];
              if (req_i.wstrb[2]) mtime_q[55:48] <= req_i.wdata[23:16];
              if (req_i.wstrb[3]) mtime_q[63:56] <= req_i.wdata[31:24];
            end
            default: begin end
          endcase
        end else begin
          case (off)
            16'h0000: rsp_o.rdata <= {31'd0, msip_q};
            16'h4000: rsp_o.rdata <= mtimecmp_q[31:0];
            16'h4004: rsp_o.rdata <= mtimecmp_q[63:32];
            16'hBFF8: rsp_o.rdata <= mtime_q[31:0];
            16'hBFFC: rsp_o.rdata <= mtime_q[63:32];
            default:  rsp_o.rdata <= 32'd0;
          endcase
        end
      end
    end
  end

endmodule
