// SPDX-License-Identifier: MIT
// Combinational RV32C (16-bit Compressed) -> RV32I (32-bit) Decompressor
// Exact architectural mirror of Rv32Iss::expand_rvc; Yosys-0.38/Verilator/VCS clean.

`timescale 1ns/1ps

module core_rvc_decomp (
  input  logic [15:0] rvc_i,
  output logic [31:0] rv32_o,
  output logic        illegal_o
);

  logic [1:0] op;
  logic [2:0] f3;
  logic [4:0] rd_p;
  logic [4:0] rs1_p;
  logic [4:0] rs2_p;
  logic [4:0] rd_full;
  logic [4:0] rs2_full;

  assign op       = rvc_i[1:0];
  assign f3       = rvc_i[15:13];
  assign rd_p     = {2'b01, rvc_i[4:2]};
  assign rs1_p    = {2'b01, rvc_i[9:7]};
  assign rs2_p    = {2'b01, rvc_i[4:2]};
  assign rd_full  = rvc_i[11:7];
  assign rs2_full = rvc_i[6:2];

  always_comb begin
    logic [11:0] imm_i;
    logic [11:0] imm_s;
    logic [12:0] imm_b;
    logic [20:0] imm_j;
    logic [9:0]  nzuimm;
    logic [7:0]  uimm_ls;
    logic [9:0]  imm_16sp;
    logic [5:0]  shamt6;

    rv32_o    = 32'h0000_0000;
    illegal_o = 1'b1;

    imm_i    = {{6{rvc_i[12]}}, rvc_i[12], rvc_i[6:2]};
    imm_s    = 12'd0;
    imm_b    = {{4{rvc_i[12]}}, rvc_i[12], rvc_i[6:5], rvc_i[2], rvc_i[11:10], rvc_i[4:3], 1'b0};
    imm_j    = {{9{rvc_i[12]}}, rvc_i[12], rvc_i[8], rvc_i[10:9], rvc_i[6], rvc_i[7],
                rvc_i[2], rvc_i[11], rvc_i[5:3], 1'b0};
    nzuimm   = {rvc_i[10:7], rvc_i[12:11], rvc_i[5], rvc_i[6], 2'b00};
    uimm_ls  = {1'b0, rvc_i[5], rvc_i[12:10], rvc_i[6], 2'b00};
    imm_16sp = {rvc_i[12], rvc_i[4:3], rvc_i[5], rvc_i[2], rvc_i[6], 4'b0000};
    shamt6   = {rvc_i[12], rvc_i[6:2]};

    case (op)
      2'b00: begin
        case (f3)
          3'b000: begin // C.ADDI4SPN
            if (nzuimm != 10'd0) begin
              rv32_o    = {2'b00, nzuimm, 5'd2, 3'b000, rd_p, 7'b0010011};
              illegal_o = 1'b0;
            end
          end
          3'b010: begin // C.LW
            rv32_o    = {4'b0000, uimm_ls, rs1_p, 3'b010, rd_p, 7'b0000011};
            illegal_o = 1'b0;
          end
          3'b110: begin // C.SW
            imm_s     = {4'b0000, uimm_ls};
            rv32_o    = {imm_s[11:5], rs2_p, rs1_p, 3'b010, imm_s[4:0], 7'b0100011};
            illegal_o = 1'b0;
          end
          default: begin end
        endcase
      end

      2'b01: begin
        case (f3)
          3'b000: begin // C.NOP / C.ADDI
            rv32_o    = {imm_i, rd_full, 3'b000, rd_full, 7'b0010011};
            illegal_o = 1'b0;
          end
          3'b001: begin // C.JAL (rd = x1)
            rv32_o    = {imm_j[20], imm_j[10:1], imm_j[11], imm_j[19:12], 5'd1, 7'b1101111};
            illegal_o = 1'b0;
          end
          3'b010: begin // C.LI
            rv32_o    = {imm_i, 5'd0, 3'b000, rd_full, 7'b0010011};
            illegal_o = 1'b0;
          end
          3'b011: begin
            if (rd_full == 5'd2) begin // C.ADDI16SP
              if (imm_16sp != 10'd0) begin
                rv32_o    = {{{2{imm_16sp[9]}}, imm_16sp}, 5'd2, 3'b000, 5'd2, 7'b0010011};
                illegal_o = 1'b0;
              end
            end else begin // C.LUI
              if ({rvc_i[12], rvc_i[6:2]} != 6'd0) begin
                rv32_o    = {{{14{rvc_i[12]}}, rvc_i[12], rvc_i[6:2]}, rd_full, 7'b0110111};
                illegal_o = 1'b0;
              end
            end
          end
          3'b100: begin
            case (rvc_i[11:10])
              2'b00: begin // C.SRLI
                if (!shamt6[5]) begin
                  rv32_o    = {7'b0000000, shamt6[4:0], rs1_p, 3'b101, rs1_p, 7'b0010011};
                  illegal_o = 1'b0;
                end
              end
              2'b01: begin // C.SRAI
                if (!shamt6[5]) begin
                  rv32_o    = {7'b0100000, shamt6[4:0], rs1_p, 3'b101, rs1_p, 7'b0010011};
                  illegal_o = 1'b0;
                end
              end
              2'b10: begin // C.ANDI
                rv32_o    = {imm_i, rs1_p, 3'b111, rs1_p, 7'b0010011};
                illegal_o = 1'b0;
              end
              2'b11: begin
                if (!rvc_i[12]) begin
                  case (rvc_i[6:5])
                    2'b00: begin // C.SUB
                      rv32_o    = {7'b0100000, rs2_p, rs1_p, 3'b000, rs1_p, 7'b0110011};
                      illegal_o = 1'b0;
                    end
                    2'b01: begin // C.XOR
                      rv32_o    = {7'b0000000, rs2_p, rs1_p, 3'b100, rs1_p, 7'b0110011};
                      illegal_o = 1'b0;
                    end
                    2'b10: begin // C.OR
                      rv32_o    = {7'b0000000, rs2_p, rs1_p, 3'b110, rs1_p, 7'b0110011};
                      illegal_o = 1'b0;
                    end
                    2'b11: begin // C.AND
                      rv32_o    = {7'b0000000, rs2_p, rs1_p, 3'b111, rs1_p, 7'b0110011};
                      illegal_o = 1'b0;
                    end
                  endcase
                end
              end
            endcase
          end
          3'b101: begin // C.J (rd = x0)
            rv32_o    = {imm_j[20], imm_j[10:1], imm_j[11], imm_j[19:12], 5'd0, 7'b1101111};
            illegal_o = 1'b0;
          end
          3'b110: begin // C.BEQZ
            rv32_o    = {imm_b[12], imm_b[10:5], 5'd0, rs1_p, 3'b000, imm_b[4:1], imm_b[11], 7'b1100011};
            illegal_o = 1'b0;
          end
          3'b111: begin // C.BNEZ
            rv32_o    = {imm_b[12], imm_b[10:5], 5'd0, rs1_p, 3'b001, imm_b[4:1], imm_b[11], 7'b1100011};
            illegal_o = 1'b0;
          end
        endcase
      end

      2'b10: begin
        case (f3)
          3'b000: begin // C.SLLI
            if (!shamt6[5]) begin
              rv32_o    = {7'b0000000, shamt6[4:0], rd_full, 3'b001, rd_full, 7'b0010011};
              illegal_o = 1'b0;
            end
          end
          3'b010: begin // C.LWSP
            if (rd_full != 5'd0) begin
              rv32_o    = {4'b0000, rvc_i[3:2], rvc_i[12], rvc_i[6:4], 2'b00, 5'd2, 3'b010, rd_full, 7'b0000011};
              illegal_o = 1'b0;
            end
          end
          3'b100: begin
            if (!rvc_i[12]) begin
              if (rs2_full == 5'd0) begin // C.JR
                if (rd_full != 5'd0) begin
                  rv32_o    = {12'd0, rd_full, 3'b000, 5'd0, 7'b1100111};
                  illegal_o = 1'b0;
                end
              end else begin // C.MV
                rv32_o    = {7'b0000000, rs2_full, 5'd0, 3'b000, rd_full, 7'b0110011};
                illegal_o = 1'b0;
              end
            end else begin
              if (rd_full == 5'd0 && rs2_full == 5'd0) begin // C.EBREAK
                rv32_o    = 32'h0010_0073;
                illegal_o = 1'b0;
              end else if (rs2_full == 5'd0) begin // C.JALR
                rv32_o    = {12'd0, rd_full, 3'b000, 5'd1, 7'b1100111};
                illegal_o = 1'b0;
              end else begin // C.ADD
                rv32_o    = {7'b0000000, rs2_full, rd_full, 3'b000, rd_full, 7'b0110011};
                illegal_o = 1'b0;
              end
            end
          end
          3'b110: begin // C.SWSP
            imm_s     = {4'b0000, rvc_i[8:7], rvc_i[12:9], 2'b00};
            rv32_o    = {imm_s[11:5], rs2_full, 5'd2, 3'b010, imm_s[4:0], 7'b0100011};
            illegal_o = 1'b0;
          end
          default: begin end
        endcase
      end

      default: begin end
    endcase
  end

endmodule
