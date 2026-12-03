// SPDX-License-Identifier: MIT
// SiFive TestFinisher / SysCon MMIO Device at 0x1000_2000
// Write 0x00005555 -> graceful PASS/poweroff; 0xXXXX3333 -> FAIL with exit code XXXX.

`timescale 1ns/1ps
`include "core_mem_defs.svh"

module core_syscon (
  input  logic        clk_i,
  input  logic        rst_ni,

  input  mmio_req_t   req_i,
  output mmio_rsp_t   rsp_o,

  output logic        halt_o,
  output logic [15:0] exit_code_o
);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      halt_o      <= 1'b0;
      exit_code_o <= 16'd0;
      rsp_o       <= '0;
    end else begin
      rsp_o.valid <= req_i.valid;
      rsp_o.err   <= 1'b0;
      rsp_o.rdata <= {exit_code_o, 15'd0, halt_o};
      if (req_i.valid && req_i.we && (req_i.addr[11:0] == 12'h000) && (req_i.wstrb[1:0] == 2'b11)) begin
        if (req_i.wdata[15:0] == 16'h5555) begin
          halt_o      <= 1'b1;
          exit_code_o <= 16'd0;
        end else if (req_i.wdata[15:0] == 16'h3333) begin
          halt_o      <= 1'b1;
          exit_code_o <= (req_i.wdata[31:16] == 16'd0) ? 16'd1 : req_i.wdata[31:16];
        end
      end
    end
  end

endmodule
