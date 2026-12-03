// SPDX-License-Identifier: MIT
// Single-Lane RV32IMAC_Zicsr_Zifencei + Priv v1.12 Combinational Decoder
// Instantiated x2 in core_midend for 2-wide Decode.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_decode #(
  parameter bit ENABLE_RVC = 1'b1
) (
  input  if_ibuf_pkt_t pkt_i,
  output dec_uop_t     uop_o
);

  logic [31:0] rvc_expanded;
  logic        rvc_illegal;
  logic [31:0] insn;

  core_rvc_decomp u_rvc (
    .rvc_i     (pkt_i.inst[15:0]),
    .rv32_o    (rvc_expanded),
    .illegal_o (rvc_illegal)
  );

  assign insn = (ENABLE_RVC && pkt_i.is_rvc) ? rvc_expanded : pkt_i.inst;

  always_comb begin
    logic [6:0]  opc;
    logic [4:0]  rd;
    logic [2:0]  f3;
    logic [4:0]  rs1;
    logic [4:0]  rs2;
    logic [6:0]  f7;
    logic [4:0]  f5;
    logic [31:0] imm_i, imm_s, imm_b, imm_u, imm_j;
    logic        illegal;

    opc = insn[6:0];
    rd  = insn[11:7];
    f3  = insn[14:12];
    rs1 = insn[19:15];
    rs2 = insn[24:20];
    f7  = insn[31:25];
    f5  = insn[31:27];

    imm_i = {{20{insn[31]}}, insn[31:20]};
    imm_s = {{20{insn[31]}}, insn[31:25], insn[11:7]};
    imm_b = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
    imm_u = {insn[31:12], 12'd0};
    imm_j = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};

    uop_o             = '0;
    uop_o.valid       = pkt_i.valid;
    uop_o.is_rvc      = pkt_i.is_rvc;
    uop_o.pred_taken  = pkt_i.pred_taken;
    uop_o.ftq_idx     = pkt_i.ftq_idx;
    uop_o.ftq_offset  = pkt_i.ftq_offset;
    uop_o.is_ftq_end  = pkt_i.is_ftq_end;
    uop_o.raw_inst    = pkt_i.inst;

    illegal = 1'b0;

    if (!pkt_i.valid) begin
      illegal = 1'b0;
    end else if (pkt_i.exc_valid) begin
      // Frontend fetch fault propagates straight to ROB without execution
      uop_o.exc_valid   = 1'b1;
      uop_o.exc_code    = pkt_i.exc_code;
      uop_o.exc_hi_half = pkt_i.exc_hi_half;
      uop_o.is_serial   = 1'b1;
    end else if (pkt_i.is_rvc && (!ENABLE_RVC || rvc_illegal)) begin
      illegal = 1'b1;
    end else begin
      case (opc)
        7'b0110111: begin // LUI
          uop_o.iq_sel  = IQ_SEL_ALU0;
          uop_o.any_alu = 1'b1;
          uop_o.fu_cat  = FU_ALU;
          uop_o.sub_op  = ALU_LUI;
          uop_o.rd_en   = (rd != 5'd0);
          uop_o.rd      = rd;
          uop_o.use_imm = 1'b1;
          uop_o.imm     = imm_u;
        end

        7'b0010111: begin // AUIPC
          uop_o.iq_sel  = IQ_SEL_ALU0;
          uop_o.any_alu = 1'b1;
          uop_o.fu_cat  = FU_ALU;
          uop_o.sub_op  = ALU_AUIPC;
          uop_o.rd_en   = (rd != 5'd0);
          uop_o.rd      = rd;
          uop_o.use_imm = 1'b1;
          uop_o.imm     = imm_u;
        end

        7'b1101111: begin // JAL (RISC-V RAS hint: rd in {x1,x5} => CALL)
          uop_o.iq_sel    = IQ_SEL_ALU0;
          uop_o.fu_cat    = FU_BRU;
          uop_o.sub_op    = ((rd == 5'd1) || (rd == 5'd5)) ? BRU_CALL : BRU_JAL;
          uop_o.rd_en     = (rd != 5'd0);
          uop_o.rd        = rd;
          uop_o.use_imm   = 1'b1;
          uop_o.imm       = imm_j;
          uop_o.is_branch = 1'b1;
        end

        7'b1100111: begin // JALR (RISC-V Spec Table 2.1 RAS push/pop hints)
          if (f3 != 3'b000) begin
            illegal = 1'b1;
          end else begin
            logic link_rd;
            logic link_rs1;
            link_rd         = (rd  == 5'd1) || (rd  == 5'd5);
            link_rs1        = (rs1 == 5'd1) || (rs1 == 5'd5);
            uop_o.iq_sel    = IQ_SEL_ALU0;
            uop_o.fu_cat    = FU_BRU;
            if (!link_rd && link_rs1) begin
              uop_o.sub_op  = BRU_RET;
            end else if (link_rd && (!link_rs1 || (rd == rs1))) begin
              uop_o.sub_op  = BRU_JALR_CALL;
            end else begin
              uop_o.sub_op  = BRU_JALR;
            end
            uop_o.rs1_en    = 1'b1;
            uop_o.rs1       = rs1;
            uop_o.rd_en     = (rd != 5'd0);
            uop_o.rd        = rd;
            uop_o.use_imm   = 1'b1;
            uop_o.imm       = imm_i;
            uop_o.is_branch = 1'b1;
          end
        end

        7'b1100011: begin // BRANCH
          uop_o.iq_sel    = IQ_SEL_ALU0;
          uop_o.fu_cat    = FU_BRU;
          uop_o.rs1_en    = 1'b1;
          uop_o.rs1       = rs1;
          uop_o.rs2_en    = 1'b1;
          uop_o.rs2       = rs2;
          uop_o.use_imm   = 1'b1;
          uop_o.imm       = imm_b;
          uop_o.is_branch = 1'b1;
          case (f3)
            3'b000: uop_o.sub_op = BRU_BEQ;
            3'b001: uop_o.sub_op = BRU_BNE;
            3'b100: uop_o.sub_op = BRU_BLT;
            3'b101: uop_o.sub_op = BRU_BGE;
            3'b110: uop_o.sub_op = BRU_BLTU;
            3'b111: uop_o.sub_op = BRU_BGEU;
            default: illegal = 1'b1;
          endcase
        end

        7'b0000011: begin // LOAD
          uop_o.iq_sel  = IQ_SEL_MEM;
          uop_o.fu_cat  = FU_LSU;
          uop_o.rs1_en  = 1'b1;
          uop_o.rs1     = rs1;
          uop_o.rd_en   = (rd != 5'd0);
          uop_o.rd      = rd;
          uop_o.use_imm = 1'b1;
          uop_o.imm     = imm_i;
          uop_o.is_load = 1'b1;
          case (f3)
            3'b000: uop_o.sub_op = LSU_LB;
            3'b001: uop_o.sub_op = LSU_LH;
            3'b010: uop_o.sub_op = LSU_LW;
            3'b100: uop_o.sub_op = LSU_LBU;
            3'b101: uop_o.sub_op = LSU_LHU;
            default: illegal = 1'b1;
          endcase
        end

        7'b0100011: begin // STORE
          uop_o.iq_sel   = IQ_SEL_MEM;
          uop_o.fu_cat   = FU_LSU;
          uop_o.rs1_en   = 1'b1;
          uop_o.rs1      = rs1;
          uop_o.rs2_en   = 1'b1;
          uop_o.rs2      = rs2;
          uop_o.use_imm  = 1'b1;
          uop_o.imm      = imm_s;
          uop_o.is_store = 1'b1;
          case (f3)
            3'b000: uop_o.sub_op = LSU_SB;
            3'b001: uop_o.sub_op = LSU_SH;
            3'b010: uop_o.sub_op = LSU_SW;
            default: illegal = 1'b1;
          endcase
        end

        7'b0010011: begin // OP-IMM
          uop_o.iq_sel  = IQ_SEL_ALU0;
          uop_o.any_alu = 1'b1;
          uop_o.fu_cat  = FU_ALU;
          uop_o.rs1_en  = 1'b1;
          uop_o.rs1     = rs1;
          uop_o.rd_en   = (rd != 5'd0);
          uop_o.rd      = rd;
          uop_o.use_imm = 1'b1;
          uop_o.imm     = imm_i;
          case (f3)
            3'b000: uop_o.sub_op = ALU_ADD;
            3'b010: uop_o.sub_op = ALU_SLT;
            3'b011: uop_o.sub_op = ALU_SLTU;
            3'b100: uop_o.sub_op = ALU_XOR;
            3'b110: uop_o.sub_op = ALU_OR;
            3'b111: uop_o.sub_op = ALU_AND;
            3'b001: begin
              if (f7 == 7'b0000000) uop_o.sub_op = ALU_SLL;
              else illegal = 1'b1;
            end
            3'b101: begin
              if (f7 == 7'b0000000)      uop_o.sub_op = ALU_SRL;
              else if (f7 == 7'b0100000) uop_o.sub_op = ALU_SRA;
              else illegal = 1'b1;
            end
          endcase
        end

        7'b0110011: begin // OP + M-EXT
          uop_o.rs1_en = 1'b1;
          uop_o.rs1    = rs1;
          uop_o.rs2_en = 1'b1;
          uop_o.rs2    = rs2;
          uop_o.rd_en  = (rd != 5'd0);
          uop_o.rd     = rd;
          if (f7 == 7'b0000001) begin // RV32M -> IQ_ALU1
            uop_o.iq_sel = IQ_SEL_ALU1;
            uop_o.fu_cat = FU_MDU;
            uop_o.sub_op = {1'b0, f3}; // Matches mdu_op_e exactly
          end else if (f7 == 7'b0000000) begin
            uop_o.iq_sel  = IQ_SEL_ALU0;
            uop_o.any_alu = 1'b1;
            uop_o.fu_cat  = FU_ALU;
            case (f3)
              3'b000: uop_o.sub_op = ALU_ADD;
              3'b001: uop_o.sub_op = ALU_SLL;
              3'b010: uop_o.sub_op = ALU_SLT;
              3'b011: uop_o.sub_op = ALU_SLTU;
              3'b100: uop_o.sub_op = ALU_XOR;
              3'b101: uop_o.sub_op = ALU_SRL;
              3'b110: uop_o.sub_op = ALU_OR;
              3'b111: uop_o.sub_op = ALU_AND;
            endcase
          end else if (f7 == 7'b0100000 && f3 == 3'b000) begin
            uop_o.iq_sel  = IQ_SEL_ALU0;
            uop_o.any_alu = 1'b1;
            uop_o.fu_cat  = FU_ALU;
            uop_o.sub_op  = ALU_SUB;
          end else if (f7 == 7'b0100000 && f3 == 3'b101) begin
            uop_o.iq_sel  = IQ_SEL_ALU0;
            uop_o.any_alu = 1'b1;
            uop_o.fu_cat  = FU_ALU;
            uop_o.sub_op  = ALU_SRA;
          end else begin
            illegal = 1'b1;
          end
        end

        7'b0001111: begin // FENCE / FENCE.I
          if (f3 == 3'b000 || f3 == 3'b001) begin
            uop_o.iq_sel    = IQ_SEL_ALU1;
            uop_o.fu_cat    = FU_SYS;
            uop_o.sub_op    = (f3 == 3'b001) ? 4'd9 : 4'd8; // 8=FENCE, 9=FENCE.I
            uop_o.is_serial = 1'b1;
          end else begin
            illegal = 1'b1;
          end
        end

        7'b0101111: begin // RV32A (LR.W / SC.W / AMO*.W) - serialized at ROB head
          if (f3 != 3'b010) begin
            illegal = 1'b1;
          end else begin
            uop_o.iq_sel    = IQ_SEL_MEM;
            uop_o.fu_cat    = FU_LSU;
            uop_o.rs1_en    = 1'b1;
            uop_o.rs1       = rs1;
            uop_o.rd_en     = (rd != 5'd0);
            uop_o.rd        = rd;
            uop_o.is_serial = 1'b1;
            uop_o.is_load   = 1'b1; // Allocates LQ entry for completion tracking
            case (f5)
              5'b00010: begin // LR.W
                if (rs2 != 5'd0) illegal = 1'b1;
                uop_o.sub_op = LSU_LR;
              end
              5'b00011: begin // SC.W
                uop_o.rs2_en = 1'b1;
                uop_o.rs2    = rs2;
                uop_o.sub_op = LSU_SC;
              end
              5'b00001: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_SWAP; end
              5'b00000: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_ADD;  end
              5'b00100: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_XOR;  end
              5'b01100: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_AND;  end
              5'b01000: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_OR;   end
              5'b10000: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_MIN;  end
              5'b10100: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_MAX;  end
              5'b11000: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_MINU; end
              5'b11100: begin uop_o.rs2_en = 1'b1; uop_o.rs2 = rs2; uop_o.sub_op = LSU_AMO; uop_o.amo_op = AMO_MAXU; end
              default: illegal = 1'b1;
            endcase
          end
        end

        7'b1110011: begin // SYSTEM & CSR (serialized at ROB head on IQ_ALU1)
          uop_o.iq_sel    = IQ_SEL_ALU1;
          uop_o.is_serial = 1'b1;
          if (f3 == 3'b000) begin
            uop_o.fu_cat = FU_SYS;
            if (insn == 32'h0000_0073) begin
              uop_o.sub_op = 4'd2; // ECALL
            end else if (insn == 32'h0010_0073) begin
              uop_o.sub_op = 4'd3; // EBREAK
            end else if (insn == 32'h3020_0073) begin
              uop_o.sub_op = 4'd4; // MRET
            end else if (insn == 32'h1020_0073) begin
              uop_o.sub_op = 4'd5; // SRET
            end else if (insn == 32'h1050_0073) begin
              uop_o.sub_op = 4'd6; // WFI
            end else if (f7 == 7'b0001001 && rd == 5'd0) begin
              // SFENCE.VMA rs1, rs2 -> sub_op = 10; imm[1:0] = {rs1!=0, rs2!=0} matching sfence_scope_e,
              // plus rs2/rs1 in imm[11:2] for exact EX1 illegal-instruction mtval reconstruction
              uop_o.sub_op = 4'd10;
              uop_o.rs1_en = (rs1 != 5'd0);
              uop_o.rs1    = rs1;
              uop_o.rs2_en = (rs2 != 5'd0);
              uop_o.rs2    = rs2;
              uop_o.imm    = {20'd0, rs2, rs1, (rs1 != 5'd0), (rs2 != 5'd0)};
            end else begin
              illegal = 1'b1;
            end
          end else if (f3 != 3'b100) begin
            // CSRRW / CSRRS / CSRRC / CSRRWI / CSRRSI / CSRRCI
            uop_o.fu_cat  = FU_CSR;
            uop_o.sub_op  = {1'b0, f3};
            uop_o.rs1_en  = !f3[2];
            uop_o.rs1     = rs1;
            uop_o.rd_en   = (rd != 5'd0);
            uop_o.rd      = rd;
            // Pack CSR addr[11:0], rs1/zimm[20:16], rs1_nz[24], and rd[29:25] (for EX1 illegal mtval!)
            uop_o.imm     = {2'd0, rd, (rs1 != 5'd0), 3'd0, rs1, 4'd0, insn[31:20]};
          end else begin
            illegal = 1'b1;
          end
        end

        default: illegal = 1'b1;
      endcase
    end

    if (illegal) begin
      uop_o.exc_valid = 1'b1;
      uop_o.exc_code  = EXC_ILLEGAL_INSN;
      uop_o.rd_en     = 1'b0;
      uop_o.rs1_en    = 1'b0;
      uop_o.rs2_en    = 1'b0;
      uop_o.is_load   = 1'b0;
      uop_o.is_store  = 1'b0;
      uop_o.is_branch = 1'b0;
      uop_o.is_serial = 1'b1;
    end
  end

endmodule
