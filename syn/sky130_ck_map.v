// CoreKernel-O2 SKY130A Custom High-Speed Standard Cell Techmap (Yosys)
// Maps:
//   - $alu    -> ripple-carry chain of sky130_ck_fa_fast (0.28 ns SS carry vs 0.75 ns maj3_2)
//   - $fa     -> sky130_ck_fa_fast
//   - $_MUX4_ -> sky130_ck_mux4_4 (0.33 ns SS vs 1.15 ns sky130_fd_sc_hd__mux4_2)
// Pair with `read_liberty -lib lib/sky130_ck_hs/lib/sky130_ck_hs__ss_100C_1v60.lib`
// so `dfflibmap` and `abc` also instantiate `sky130_ck_dfxtp_fast` and `sky130_ck_xor2_4`
// on timing-critical paths alongside `sky130_fd_sc_hd`.

(* techmap_celltype = "$alu" *)
module _ck_80_alu (A, B, CI, BI, X, Y, CO);
    parameter A_SIGNED = 0;
    parameter B_SIGNED = 0;
    parameter A_WIDTH = 1;
    parameter B_WIDTH = 1;
    parameter Y_WIDTH = 1;

    (* force_downto *)
    input  [A_WIDTH-1:0] A;
    (* force_downto *)
    input  [B_WIDTH-1:0] B;
    input                CI;
    input                BI;
    (* force_downto *)
    output [Y_WIDTH-1:0] X;
    (* force_downto *)
    output [Y_WIDTH-1:0] Y;
    (* force_downto *)
    output [Y_WIDTH-1:0] CO;

    // Map short adders (4..8 bits) to the fast mirror ripple chain; leave wide >=12b
    // adders to ABC parallel-prefix trees / structural core_prefix_adder so 32b/64b
    // paths never serialize into a 32-stage ripple chain!
    wire _TECHMAP_FAIL_ = (Y_WIDTH < 4) || (Y_WIDTH > 8);

    (* force_downto *)
    wire [Y_WIDTH-1:0] A_buf;
    (* force_downto *)
    wire [Y_WIDTH-1:0] B_buf;
    \$pos #(.A_SIGNED(A_SIGNED), .A_WIDTH(A_WIDTH), .Y_WIDTH(Y_WIDTH)) A_conv (.A(A), .Y(A_buf));
    \$pos #(.A_SIGNED(B_SIGNED), .A_WIDTH(B_WIDTH), .Y_WIDTH(Y_WIDTH)) B_conv (.A(B), .Y(B_buf));

    (* force_downto *)
    wire [Y_WIDTH-1:0] AA = A_buf;
    (* force_downto *)
    wire [Y_WIDTH-1:0] BB = BI ? ~B_buf : B_buf;
    assign X = AA ^ BB;

    genvar i;
    generate
        for (i = 0; i < Y_WIDTH; i = i + 1) begin : gen_alu_fa
            sky130_ck_fa_fast _TECHMAP_CK_ALU_FA_ (
                .A   (AA[i]),
                .B   (BB[i]),
                .CIN (i == 0 ? CI : CO[i-1]),
                .COUT(CO[i]),
                .SUM (Y[i])
            );
        end
    endgenerate
endmodule

(* techmap_celltype = "$fa" *)
module _ck_90_fa (A, B, C, X, Y);
    parameter WIDTH = 1;

    (* force_downto *)
    input  [WIDTH-1:0] A;
    (* force_downto *)
    input  [WIDTH-1:0] B;
    (* force_downto *)
    input  [WIDTH-1:0] C;
    (* force_downto *)
    output [WIDTH-1:0] X;
    (* force_downto *)
    output [WIDTH-1:0] Y;

    genvar i;
    generate
        for (i = 0; i < WIDTH; i = i + 1) begin : gen_fa
            sky130_ck_fa_fast _TECHMAP_CK_FA_ (
                .A   (A[i]),
                .B   (B[i]),
                .CIN (C[i]),
                .COUT(X[i]),
                .SUM (Y[i])
            );
        end
    endgenerate
endmodule

module \$_MUX4_ (
    input  A,
    input  B,
    input  C,
    input  D,
    input  S,
    input  T,
    output Y
);
    sky130_ck_mux4_4 _TECHMAP_CK_MUX4_ (
        .A0(A),
        .A1(B),
        .A2(C),
        .A3(D),
        .S0(S),
        .S1(T),
        .X (Y)
    );
endmodule
