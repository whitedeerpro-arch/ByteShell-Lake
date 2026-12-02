// CoreKernel-O2 SKY130A Custom High-Speed Standard Cell Verilog Models (sky130_ck_hs)
// Compatible with Verilator, VCS, Icarus Verilog, Yosys, and OpenROAD post-PnR simulation.
`timescale 1ns/1ps

module sky130_ck_mux4_4 (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
`endif
    input  A0,
    input  A1,
    input  A2,
    input  A3,
    input  S0,
    input  S1,
    output X
);
    assign X = S1 ? (S0 ? A3 : A2) : (S0 ? A1 : A0);
endmodule

module sky130_ck_xor2_4 (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
`endif
    input  A,
    input  B,
    output X
);
    assign X = A ^ B;
endmodule

module sky130_ck_fa_fast (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
`endif
    input  A,
    input  B,
    input  CIN,
    output COUT,
    output SUM
);
    assign {COUT, SUM} = A + B + CIN;
endmodule

module sky130_ck_dfxtp_fast (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
`endif
    input  CLK,
    input  D,
    output reg Q
);
    always @(posedge CLK) begin
        Q <= D;
    end
endmodule
