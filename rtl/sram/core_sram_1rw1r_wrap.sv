// SPDX-License-Identifier: MIT
// SKY130 OpenRAM 1RW1R SRAM Wrapper (2 KB: 512x32, 1 KB: 256x32)
//
// Pin-for-pin aligned with:
//   - sky130_sram_2kbyte_1rw1r_32x512_8  (ADDR_W = 9)
//   - sky130_sram_1kbyte_1rw1r_32x256_8  (ADDR_W = 8)
//
// Architectural Timing Contract (MANDATORY for SKY130A 133+ MHz SS closure):
//   - Inputs (csb, web, wmask, addr, din) are captured on posedge clk.
//   - OpenRAM executes read/write on negedge clk and launches dout0/dout1 after negedge.
//   - Consumers MUST register dout0/dout1 directly on the next posedge clk with ZERO
//     combinational logic between SRAM dout and the capture flop!
//   - Same-address Port 0 write + Port 1 read is architecturally undefined in OpenRAM;
//     callers must provide external bypass or mutual exclusion.

`timescale 1ns/1ps

module core_sram_1rw1r_wrap #(
  parameter int ADDR_W = 9   // 9 = 2KB (512x32), 8 = 1KB (256x32)
) (
  input  logic              clk_i,

  // Port 0: 1RW (active-low csb0, web0; active-high byte wmask0)
  input  logic              csb0_i,
  input  logic              web0_i,
  input  logic [3:0]        wmask0_i,
  input  logic [ADDR_W-1:0] addr0_i,
  input  logic [31:0]       din0_i,
  output logic [31:0]       dout0_o,

  // Port 1: 1R (active-low csb1)
  input  logic              csb1_i,
  input  logic [ADDR_W-1:0] addr1_i,
  output logic [31:0]       dout1_o
);

`ifdef TARGET_SKY130
  generate
    if (ADDR_W == 9) begin : gen_2kb
      sky130_sram_2kbyte_1rw1r_32x512_8 u_sram (
        .clk0   (clk_i),
        .csb0   (csb0_i),
        .web0   (web0_i),
        .wmask0 (wmask0_i),
        .addr0  (addr0_i),
        .din0   (din0_i),
        .dout0  (dout0_o),
        .clk1   (clk_i),
        .csb1   (csb1_i),
        .addr1  (addr1_i),
        .dout1  (dout1_o)
      );
    end else begin : gen_1kb
      sky130_sram_1kbyte_1rw1r_32x256_8 u_sram (
        .clk0   (clk_i),
        .csb0   (csb0_i),
        .web0   (web0_i),
        .wmask0 (wmask0_i),
        .addr0  (addr0_i),
        .din0   (din0_i),
        .dout0  (dout0_o),
        .clk1   (clk_i),
        .csb1   (csb1_i),
        .addr1  (addr1_i),
        .dout1  (dout1_o)
      );
    end
  endgenerate
`else
  // Portable behavioral / FPGA / Yosys-LUT4 synchronous model.
  // Deliberately omits reset on mem[] so synthesis maps to BRAM or dfxtp_2 FFs.
  localparam int DEPTH = (1 << ADDR_W);
  logic [31:0] mem [0:DEPTH-1];

`ifdef SIM_OPENRAM_NEGEDGE
  // Optional cycle-exact OpenRAM negedge-launch timing check model (simulation only).
  logic              csb0_q, web0_q, csb1_q;
  logic [3:0]        wmask0_q;
  logic [ADDR_W-1:0] addr0_q, addr1_q;
  logic [31:0]       din0_q;
  logic [31:0]       dout0_q, dout1_q;

  always_ff @(posedge clk_i) begin
    csb0_q   <= csb0_i;
    web0_q   <= web0_i;
    wmask0_q <= wmask0_i;
    addr0_q  <= addr0_i;
    din0_q   <= din0_i;
    csb1_q   <= csb1_i;
    addr1_q  <= addr1_i;
  end

  always_ff @(negedge clk_i) begin
    if (!csb0_q && !web0_q) begin
      if (wmask0_q[0]) mem[addr0_q][7:0]   <= din0_q[7:0];
      if (wmask0_q[1]) mem[addr0_q][15:8]  <= din0_q[15:8];
      if (wmask0_q[2]) mem[addr0_q][23:16] <= din0_q[23:16];
      if (wmask0_q[3]) mem[addr0_q][31:24] <= din0_q[31:24];
    end
    if (!csb0_q && web0_q) begin
      dout0_q <= mem[addr0_q];
    end
    if (!csb1_q) begin
      dout1_q <= mem[addr1_q];
    end
  end

  assign dout0_o = dout0_q;
  assign dout1_o = dout1_q;
`else
  // Standard single-edge synchronous model (1-cycle posedge-to-posedge, Verilator/Yosys friendly).
  logic [31:0] dout0_q;
  logic [31:0] dout1_q;

  always_ff @(posedge clk_i) begin
    if (!csb0_i) begin
      if (!web0_i) begin
        if (wmask0_i[0]) mem[addr0_i][7:0]   <= din0_i[7:0];
        if (wmask0_i[1]) mem[addr0_i][15:8]  <= din0_i[15:8];
        if (wmask0_i[2]) mem[addr0_i][23:16] <= din0_i[23:16];
        if (wmask0_i[3]) mem[addr0_i][31:24] <= din0_i[31:24];
      end else begin
        dout0_q <= mem[addr0_i];
      end
    end
    if (!csb1_i) begin
      dout1_q <= mem[addr1_i];
    end
  end

  assign dout0_o = dout0_q;
  assign dout1_o = dout1_q;
`endif
`endif

endmodule
