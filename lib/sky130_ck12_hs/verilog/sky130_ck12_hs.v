// CoreKernel-O2 SKY130A 12-Track High-Speed Custom Standard Cell Verilog Models (sky130_ck12_hs)
// Pin-for-pin and PG-for-PG compatible with sky130_fd_sc_hs (VPWR/VGND/VPB/VNB).
// Compatible with Verilator, VCS, Icarus Verilog, Yosys, and OpenROAD post-PnR simulation.
`timescale 1ns/1ps

module sky130_ck12_buf_16 (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
    inout  VPB,
    inout  VNB,
`endif
    input  A,
    output X
);
    assign X = A;
endmodule

module sky130_ck12_dfxtp_fast (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
    inout  VPB,
    inout  VNB,
`endif
    input  CLK,
    input  D,
    output reg Q
);
    always @(posedge CLK) begin
        Q <= D;
    end
endmodule

module sky130_ck12_dfrtp_fast (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
    inout  VPB,
    inout  VNB,
`endif
    input  CLK,
    input  D,
    input  RESET_B,
    output reg Q
);
    always @(posedge CLK or negedge RESET_B) begin
        if (!RESET_B)
            Q <= 1'b0;
        else
            Q <= D;
    end
endmodule

module sky130_ck12_dfstp_fast (
`ifdef USE_POWER_PINS
    inout  VPWR,
    inout  VGND,
    inout  VPB,
    inout  VNB,
`endif
    input  CLK,
    input  D,
    input  SET_B,
    output reg Q
);
    always @(posedge CLK or negedge SET_B) begin
        if (!SET_B)
            Q <= 1'b1;
        else
            Q <= D;
    end
endmodule
