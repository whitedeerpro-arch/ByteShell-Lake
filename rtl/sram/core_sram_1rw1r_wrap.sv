// SPDX-License-Identifier: MIT
// SKY130 OpenRAM 1RW1R SRAM Wrapper with Timing-Safe MBIST Collar (2 KB: 512x32, 1 KB: 256x32)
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
//   - MBIST Collar preserves 100% of the negedge->posedge half-cycle timing budget:
//       * Only SRAM inputs are 2:1 muxed on mbist_en_i.
//       * Functional dout0_o/dout1_o pass straight through with ZERO added logic.
//       * Dedicated unreset posedge dfxtp capture flops (mbist_dout0_q_o/mbist_dout1_q_o)
//         sample dout0/dout1 directly with ZERO combinational logic before D!
//   - Same-address Port 0 write + Port 1 read is architecturally undefined in OpenRAM;
//     callers must provide external bypass or mutual exclusion.

`timescale 1ns/1ps

module core_sram_1rw1r_wrap #(
  parameter int ADDR_W = 9   // 9 = 2KB (512x32), 8 = 1KB (256x32)
) (
  input  logic              clk_i,

  // Functional Port 0: 1RW (active-low csb0, web0; active-high byte wmask0)
  input  logic              csb0_i,
  input  logic              web0_i,
  input  logic [3:0]        wmask0_i,
  input  logic [ADDR_W-1:0] addr0_i,
  input  logic [31:0]       din0_i,
  output logic [31:0]       dout0_o,

  // Functional Port 1: 1R (active-low csb1)
  input  logic              csb1_i,
  input  logic [ADDR_W-1:0] addr1_i,
  output logic [31:0]       dout1_o,

  // Timing-Safe MBIST Collar Sideband (input-only mux; registered posedge capture outputs)
  input  logic              mbist_en_i,
  input  logic              mbist_csb0_i,
  input  logic              mbist_web0_i,
  input  logic [3:0]        mbist_wmask0_i,
  input  logic [ADDR_W-1:0] mbist_addr0_i,
  input  logic [31:0]       mbist_din0_i,
  input  logic              mbist_csb1_i,
  input  logic [ADDR_W-1:0] mbist_addr1_i,
  output logic [31:0]       mbist_dout0_q_o,
  output logic [31:0]       mbist_dout1_q_o
);

  // --------------------------------------------------------------------------
  // Input-Only MBIST Mux (zero combinational logic on SRAM dout0/dout1!)
  // --------------------------------------------------------------------------
  logic              eff_csb0;
  logic              eff_web0;
  logic [3:0]        eff_wmask0;
  logic [ADDR_W-1:0] eff_addr0;
  logic [31:0]       eff_din0;
  logic              eff_csb1;
  logic [ADDR_W-1:0] eff_addr1;

  logic [31:0]       sram_dout0;
  logic [31:0]       sram_dout1;

  assign eff_csb0   = mbist_en_i ? mbist_csb0_i   : csb0_i;
  assign eff_web0   = mbist_en_i ? mbist_web0_i   : web0_i;
  assign eff_wmask0 = mbist_en_i ? mbist_wmask0_i : wmask0_i;
  assign eff_addr0  = mbist_en_i ? mbist_addr0_i  : addr0_i;
  assign eff_din0   = mbist_en_i ? mbist_din0_i   : din0_i;
  assign eff_csb1   = mbist_en_i ? mbist_csb1_i   : csb1_i;
  assign eff_addr1  = mbist_en_i ? mbist_addr1_i  : addr1_i;

`ifdef TARGET_SKY130
  generate
    if (ADDR_W == 9) begin : gen_2kb
      sky130_sram_2kbyte_1rw1r_32x512_8 u_sram (
        .clk0   (clk_i),
        .csb0   (eff_csb0),
        .web0   (eff_web0),
        .wmask0 (eff_wmask0),
        .addr0  (eff_addr0),
        .din0   (eff_din0),
        .dout0  (sram_dout0),
        .clk1   (clk_i),
        .csb1   (eff_csb1),
        .addr1  (eff_addr1),
        .dout1  (sram_dout1)
      );
    end else begin : gen_1kb
      sky130_sram_1kbyte_1rw1r_32x256_8 u_sram (
        .clk0   (clk_i),
        .csb0   (eff_csb0),
        .web0   (eff_web0),
        .wmask0 (eff_wmask0),
        .addr0  (eff_addr0),
        .din0   (eff_din0),
        .dout0  (sram_dout0),
        .clk1   (clk_i),
        .csb1   (eff_csb1),
        .addr1  (eff_addr1),
        .dout1  (sram_dout1)
      );
    end
  endgenerate
`else
  // Portable behavioral / FPGA / Yosys-LUT4 synchronous model.
  // Deliberately omits reset on mem[] so synthesis maps to BRAM or dfxtp_2 FFs.
  localparam int DEPTH = (1 << ADDR_W);
  logic [31:0] mem [0:DEPTH-1];

`ifndef SYNTHESIS
  // Simulation-only MBIST fault-injection hook (zero gates in synthesis):
  //   sim_fault_mode:
  //     2'b00 = disabled
  //     2'b01 = bitcell XOR fault on Port 0 and Port 1 reads at sim_fault_addr
  //     2'b10 = Port-1-only read disturb XOR fault at sim_fault_addr
  //     2'b11 = byte-mask leak fault (forces wmask0[1]=1 when writing byte 0 at sim_fault_addr)
  logic [1:0]        sim_fault_mode;
  logic [ADDR_W-1:0] sim_fault_addr;
  logic [31:0]       sim_fault_mask;

  initial begin
    sim_fault_mode = 2'b00;
    sim_fault_addr = '0;
    sim_fault_mask = 32'd0;
  end

  task automatic set_sim_fault(
    input logic [1:0]        mode,
    input logic [ADDR_W-1:0] addr,
    input logic [31:0]       mask
  );
    sim_fault_mode <= mode;
    sim_fault_addr <= addr;
    sim_fault_mask <= mask;
  endtask
`endif

`ifdef SIM_OPENRAM_NEGEDGE
  // Optional cycle-exact OpenRAM negedge-launch timing check model (simulation only).
  logic              csb0_q, web0_q, csb1_q;
  logic [3:0]        wmask0_q;
  logic [ADDR_W-1:0] addr0_q, addr1_q;
  logic [31:0]       din0_q;
  logic [31:0]       dout0_q, dout1_q;

  always_ff @(posedge clk_i) begin
    csb0_q   <= eff_csb0;
    web0_q   <= eff_web0;
    wmask0_q <= eff_wmask0;
    addr0_q  <= eff_addr0;
    din0_q   <= eff_din0;
    csb1_q   <= eff_csb1;
    addr1_q  <= eff_addr1;
  end

  always_ff @(negedge clk_i) begin
    if (!csb0_q && !web0_q) begin
      if (wmask0_q[0]) mem[addr0_q][7:0]   <= din0_q[7:0];
`ifndef SYNTHESIS
      if (wmask0_q[1] ||
          ((sim_fault_mode == 2'b11) && (addr0_q == sim_fault_addr) && (wmask0_q == 4'b0001))) begin
        mem[addr0_q][15:8] <= din0_q[15:8];
      end
`else
      if (wmask0_q[1]) mem[addr0_q][15:8]  <= din0_q[15:8];
`endif
      if (wmask0_q[2]) mem[addr0_q][23:16] <= din0_q[23:16];
      if (wmask0_q[3]) mem[addr0_q][31:24] <= din0_q[31:24];
    end
    if (!csb0_q && web0_q) begin
`ifndef SYNTHESIS
      dout0_q <= mem[addr0_q] ^
                 (((sim_fault_mode == 2'b01) && (addr0_q == sim_fault_addr)) ?
                  sim_fault_mask : 32'd0);
`else
      dout0_q <= mem[addr0_q];
`endif
    end else begin
`ifndef SYNTHESIS
      dout0_q <= 32'hxxxx_xxxx;
`endif
    end
    if (!csb1_q) begin
`ifndef SYNTHESIS
      dout1_q <= mem[addr1_q] ^
                 ((((sim_fault_mode == 2'b01) || (sim_fault_mode == 2'b10)) &&
                   (addr1_q == sim_fault_addr)) ? sim_fault_mask : 32'd0);
`else
      dout1_q <= mem[addr1_q];
`endif
    end else begin
`ifndef SYNTHESIS
      dout1_q <= 32'hxxxx_xxxx;
`endif
    end
  end

  assign sram_dout0 = dout0_q;
  assign sram_dout1 = dout1_q;
`else
  // Standard single-edge synchronous model (1-cycle posedge-to-posedge, Verilator/Yosys friendly).
  logic [31:0] dout0_q;
  logic [31:0] dout1_q;

  always_ff @(posedge clk_i) begin
    if (!eff_csb0) begin
      if (!eff_web0) begin
        if (eff_wmask0[0]) mem[eff_addr0][7:0]   <= eff_din0[7:0];
`ifndef SYNTHESIS
        if (eff_wmask0[1] ||
            ((sim_fault_mode == 2'b11) && (eff_addr0 == sim_fault_addr) && (eff_wmask0 == 4'b0001))) begin
          mem[eff_addr0][15:8] <= eff_din0[15:8];
        end
`else
        if (eff_wmask0[1]) mem[eff_addr0][15:8]  <= eff_din0[15:8];
`endif
        if (eff_wmask0[2]) mem[eff_addr0][23:16] <= eff_din0[23:16];
        if (eff_wmask0[3]) mem[eff_addr0][31:24] <= eff_din0[31:24];
      end else begin
`ifndef SYNTHESIS
        dout0_q <= mem[eff_addr0] ^
                   (((sim_fault_mode == 2'b01) && (eff_addr0 == sim_fault_addr)) ?
                    sim_fault_mask : 32'd0);
`else
        dout0_q <= mem[eff_addr0];
`endif
      end
    end
    if (!eff_csb1) begin
`ifndef SYNTHESIS
      dout1_q <= mem[eff_addr1] ^
                 ((((sim_fault_mode == 2'b01) || (sim_fault_mode == 2'b10)) &&
                   (eff_addr1 == sim_fault_addr)) ? sim_fault_mask : 32'd0);
`else
      dout1_q <= mem[eff_addr1];
`endif
    end
  end

  assign sram_dout0 = dout0_q;
  assign sram_dout1 = dout1_q;
`endif

`ifndef SYNTHESIS
  // Architectural OpenRAM contract check: simultaneous P0-write + P1-read to same word is illegal!
  always_ff @(posedge clk_i) begin
    if (!eff_csb0 && !eff_web0 && !eff_csb1 && (eff_addr0 == eff_addr1)) begin
      $error("[core_sram_1rw1r_wrap] FATAL: Same-word P0-write/P1-read collision! addr=0x%0h wmask=%b",
             eff_addr0, eff_wmask0);
      $fatal(1);
    end
  end
`endif
`endif

  // Functional outputs: 100% untouched direct pass-through (zero added comb delay!)
  assign dout0_o = sram_dout0;
  assign dout1_o = sram_dout1;

  // Dedicated MBIST posedge capture flops (unreset dfxtp, ZERO comb logic before D!)
  always_ff @(posedge clk_i) begin
    mbist_dout0_q_o <= sram_dout0;
    mbist_dout1_q_o <= sram_dout1;
  end

endmodule
