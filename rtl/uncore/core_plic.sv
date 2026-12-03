// SPDX-License-Identifier: MIT
// SiFive PLIC v1.0 Compatible Platform-Level Interrupt Controller (16 IRQ sources, M/S Contexts)
// Register Map (offset from 0x0C00_0000):
//   0x000000 + 4*id : Source id priority (0..7), id=1..15
//   0x001000        : Pending bits [15:0] (RO)
//   0x002000        : Context 0 (M-mode) Enable bits [15:0]
//   0x002080        : Context 1 (S-mode) Enable bits [15:0]
//   0x200000        : Context 0 Threshold (0..7)
//   0x200004        : Context 0 Claim (R) / Complete (W)
//   0x201000        : Context 1 Threshold (0..7)
//   0x201004        : Context 1 Claim (R) / Complete (W)

`timescale 1ns/1ps
`include "core_mem_defs.svh"

module core_plic #(
  parameter int NUM_IRQS = 16
) (
  input  logic                clk_i,
  input  logic                rst_ni,

  input  logic [NUM_IRQS-1:0] irq_src_i,  // Level-triggered sources (bit 0 unused = 0)

  input  mmio_req_t           req_i,
  output mmio_rsp_t           rsp_o,

  output logic                irq_meip_o,
  output logic                irq_seip_o
);

  logic [2:0]          prio_q [0:NUM_IRQS-1];
  logic [NUM_IRQS-1:0] claimed_q;
  logic [NUM_IRQS-1:0] enable_m_q;
  logic [NUM_IRQS-1:0] enable_s_q;
  logic [2:0]          thresh_m_q;
  logic [2:0]          thresh_s_q;

  // Level-triggered pending = src & ~claimed (source 0 always 0)
  logic [NUM_IRQS-1:0] pending;
  assign pending = {irq_src_i[NUM_IRQS-1:1] & ~claimed_q[NUM_IRQS-1:1], 1'b0};

  // Highest-priority pending selection for Context 0 (M) and Context 1 (S)
  logic [3:0] best_m_id, best_s_id;
  logic [2:0] best_m_prio, best_s_prio;

  always_comb begin
    best_m_id   = 4'd0;
    best_m_prio = 3'd0;
    best_s_id   = 4'd0;
    best_s_prio = 3'd0;

    // PLIC v1.0 §7: Claim selects highest-priority enabled pending source (prio > 0),
    // independent of threshold; threshold gates irq_meip_o/irq_seip_o notifications only.
    for (int i = 1; i < NUM_IRQS; i = i + 1) begin
      if (pending[i] && enable_m_q[i] && (prio_q[i] > best_m_prio)) begin
        best_m_prio = prio_q[i];
        best_m_id   = i[3:0];
      end
      if (pending[i] && enable_s_q[i] && (prio_q[i] > best_s_prio)) begin
        best_s_prio = prio_q[i];
        best_s_id   = i[3:0];
      end
    end
  end

  assign irq_meip_o = (best_m_id != 4'd0) && (best_m_prio > thresh_m_q);
  assign irq_seip_o = (best_s_id != 4'd0) && (best_s_prio > thresh_s_q);

  logic [25:0] off;
  assign off = {req_i.addr[25:2], 2'b00};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      claimed_q  <= {NUM_IRQS{1'b0}};
      enable_m_q <= {NUM_IRQS{1'b0}};
      enable_s_q <= {NUM_IRQS{1'b0}};
      thresh_m_q <= 3'd0;
      thresh_s_q <= 3'd0;
      rsp_o      <= '0;
      for (int i = 0; i < NUM_IRQS; i = i + 1) prio_q[i] <= 3'd0;
    end else begin
      rsp_o.valid <= req_i.valid;
      rsp_o.err   <= 1'b0;
      rsp_o.rdata <= 32'd0;

      if (req_i.valid) begin
        if (off < 26'h000040) begin
          // Source priorities 0..15
          logic [3:0] sid;
          sid = off[5:2];
          if (req_i.we) begin
            if ((sid != 4'd0) && req_i.wstrb[0]) prio_q[sid] <= req_i.wdata[2:0];
          end else begin
            rsp_o.rdata <= {29'd0, prio_q[sid]};
          end
        end else if (off == 26'h001000) begin
          if (!req_i.we) rsp_o.rdata <= {{(32-NUM_IRQS){1'b0}}, pending};
        end else if (off == 26'h002000) begin
          if (req_i.we) begin
            if (req_i.wstrb[0]) enable_m_q[7:0]  <= {req_i.wdata[7:1], 1'b0};
            if (req_i.wstrb[1]) enable_m_q[15:8] <= req_i.wdata[15:8];
          end else begin
            rsp_o.rdata <= {{(32-NUM_IRQS){1'b0}}, enable_m_q};
          end
        end else if (off == 26'h002080) begin
          if (req_i.we) begin
            if (req_i.wstrb[0]) enable_s_q[7:0]  <= {req_i.wdata[7:1], 1'b0};
            if (req_i.wstrb[1]) enable_s_q[15:8] <= req_i.wdata[15:8];
          end else begin
            rsp_o.rdata <= {{(32-NUM_IRQS){1'b0}}, enable_s_q};
          end
        end else if (off == 26'h200000) begin
          if (req_i.we) begin
            if (req_i.wstrb[0]) thresh_m_q <= req_i.wdata[2:0];
          end else begin
            rsp_o.rdata <= {29'd0, thresh_m_q};
          end
        end else if (off == 26'h200004) begin
          if (req_i.we) begin
            // PLIC v1.0 §8: Complete ignores out-of-range IDs & disabled sources for this context
            if ((req_i.wstrb == 4'b1111) && (req_i.wdata[31:4] == 28'd0) &&
                (req_i.wdata[3:0] != 4'd0) && enable_m_q[req_i.wdata[3:0]]) begin
              claimed_q[req_i.wdata[3:0]] <= 1'b0;
            end
          end else begin
            rsp_o.rdata <= {28'd0, best_m_id};
            if (best_m_id != 4'd0) claimed_q[best_m_id] <= 1'b1;
          end
        end else if (off == 26'h201000) begin
          if (req_i.we) begin
            if (req_i.wstrb[0]) thresh_s_q <= req_i.wdata[2:0];
          end else begin
            rsp_o.rdata <= {29'd0, thresh_s_q};
          end
        end else if (off == 26'h201004) begin
          if (req_i.we) begin
            if ((req_i.wstrb == 4'b1111) && (req_i.wdata[31:4] == 28'd0) &&
                (req_i.wdata[3:0] != 4'd0) && enable_s_q[req_i.wdata[3:0]]) begin
              claimed_q[req_i.wdata[3:0]] <= 1'b0;
            end
          end else begin
            rsp_o.rdata <= {28'd0, best_s_id};
            if (best_s_id != 4'd0) claimed_q[best_s_id] <= 1'b1;
          end
        end
      end
    end
  end

endmodule
