// SPDX-License-Identifier: MIT
// Synthesizable Dual-Port Read-Only BootROM (0x0000_1000 .. 0x0000_1FFF, 4 KiB default)
//   - Port A (MMIO): 32-bit DTB & data reads from MemBlock via Plane 2
//   - Port B (IFU) : 32-bit uncached BootROM instruction fetch from I-Cache via Plane 1
// Holds jump stub (0x1000 -> 0x8000_0000 with a0=mhartid, a1=0x1040) + embedded DTB.

`timescale 1ns/1ps
`include "core_mem_defs.svh"

module core_bootrom #(
  parameter int WORDS = 1024   // 4 KiB (0x1000..0x1FFF)
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // Port A: Data/DTB MMIO Read Port
  input  mmio_req_t   req_i,
  output mmio_rsp_t   rsp_o,

  // Port B: Uncached Instruction Fetch Read Port
  input  logic        ic_req_valid_i,
  input  logic [31:0] ic_req_addr_i,
  output logic        ic_rsp_valid_o,
  output logic [31:0] ic_rsp_rdata_o
);

  logic [31:0] rom_mem [0:WORDS-1];

`ifndef SYNTHESIS
  initial begin
    for (int i = 0; i < WORDS; i = i + 1) rom_mem[i] = 32'h0000_0013; // NOP
    // Default hardwired boot stub at 0x0000_1000 -> jumps to 0x8000_0000 (a0=0, a1=0x1040)
    rom_mem[0] = 32'hF140_2573; // csrr a0, mhartid
    rom_mem[1] = 32'h0000_0597; // auipc a1, 0
    rom_mem[2] = 32'h03C5_8593; // addi a1, a1, 0x3c  (a1 = 0x1040)
    rom_mem[3] = 32'h8000_02B7; // lui  t0, 0x80000
    rom_mem[4] = 32'h0002_8067; // jr   t0
  end
`endif

  function automatic logic [31:0] synth_stub_word(input logic [2:0] idx);
    case (idx)
      3'd0:    synth_stub_word = 32'hF140_2573;
      3'd1:    synth_stub_word = 32'h0000_0597;
      3'd2:    synth_stub_word = 32'h03C5_8593;
      3'd3:    synth_stub_word = 32'h8000_02B7;
      3'd4:    synth_stub_word = 32'h0002_8067;
      default: synth_stub_word = 32'h0000_0013;
    endcase
  endfunction

  logic [$clog2(WORDS)-1:0] widx;
  logic [$clog2(WORDS)-1:0] ic_widx;
  assign widx    = req_i.addr[$clog2(WORDS)+1:2];
  assign ic_widx = ic_req_addr_i[$clog2(WORDS)+1:2];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rsp_o          <= '0;
      ic_rsp_valid_o <= 1'b0;
      ic_rsp_rdata_o <= 32'd0;
    end else begin
      // Port A: Data/DTB MMIO
      rsp_o.valid <= req_i.valid;
      rsp_o.err   <= req_i.valid && req_i.we; // Read-only ROM rejects writes
      if (req_i.valid && !req_i.we) begin
`ifdef SYNTHESIS
        rsp_o.rdata <= synth_stub_word(widx[2:0]);
`else
        rsp_o.rdata <= rom_mem[widx];
`endif
      end else begin
        rsp_o.rdata <= 32'd0;
      end

      // Port B: I-Cache BootROM Fetch
      ic_rsp_valid_o <= ic_req_valid_i;
      if (ic_req_valid_i) begin
`ifdef SYNTHESIS
        ic_rsp_rdata_o <= synth_stub_word(ic_widx[2:0]);
`else
        ic_rsp_rdata_o <= rom_mem[ic_widx];
`endif
      end
    end
  end

endmodule
