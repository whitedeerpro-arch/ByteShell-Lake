// SPDX-License-Identifier: MIT
// RISC-V Privileged v1.12 CSR & Interrupt/Trap Controller (M/S/U + Sv32)
// Exact architectural match to Rv32Iss; serialized at ROB head (zero speculative side effects).

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"

module core_csr #(
  parameter bit ENABLE_RVC = 1'b1
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // External interrupt & time inputs (from CLINT / PLIC)
  input  logic [63:0] mtime_i,
  input  logic        irq_msip_i,
  input  logic        irq_mtip_i,
  input  logic        irq_meip_i,
  input  logic        irq_seip_i,

  // Retire count from ROB commit (0, 1, or 2 per cycle)
  input  logic [1:0]  retire_cnt_i,

  // CSR access from ROB-head serialized Slot 1 execution
  input  logic        csr_req_valid_i,
  input  logic [2:0]  csr_op_i,        // funct3: 1=RW,2=RS,3=RC,5=RWI,6=RSI,7=RCI
  input  logic [11:0] csr_addr_i,
  input  logic [31:0] csr_wdata_i,     // rs1_val or zero-ext zimm
  input  logic        csr_rs1_nz_i,    // rs1 != 0 (gates write on RS/RC)
  output logic [31:0] csr_rdata_o,
  output logic        csr_illegal_o,

  // Trap / MRET / SRET commit events from ROB head
  input  logic        trap_valid_i,
  input  logic        trap_is_irq_i,
  input  logic [3:0]  trap_cause_i,
  input  logic [31:0] trap_epc_i,
  input  logic [31:0] trap_tval_i,
  input  logic        mret_valid_i,
  input  logic        sret_valid_i,

  output logic [31:0] trap_target_pc_o,
  output logic [31:0] mret_pc_o,
  output logic [31:0] sret_pc_o,
  output logic        mret_illegal_o,
  output logic        sret_illegal_o,
  output logic        sfence_illegal_o,
  output logic        wfi_illegal_o,

  // Live CSR broadcast to MMU / IFU / LSU / ROB
  output csr_live_t   csr_live_o
);

  logic [1:0]  priv_q;
  logic [31:0] mstatus_q;
  logic [31:0] medeleg_q;
  logic [31:0] mideleg_q;
  logic [31:0] mie_q;
  logic [31:0] mtvec_q;
  logic [31:0] mcounteren_q;
  logic [31:0] mcountinhibit_q;
  logic [31:0] mscratch_q;
  logic [31:0] mepc_q;
  logic [31:0] mcause_q;
  logic [31:0] mtval_q;
  logic [31:0] mip_sw_q;

  logic [31:0] stvec_q;
  logic [31:0] scounteren_q;
  logic [31:0] sscratch_q;
  logic [31:0] sepc_q;
  logic [31:0] scause_q;
  logic [31:0] stval_q;
  logic [31:0] satp_q;

  // Machine counters (0 implemented PMP entries -> Priv v1.12 §3.7.1 legal RO-0 WARL)
  logic [63:0] mcycle_q;
  logic [63:0] minstret_q;
  logic        minstret_wr_pend_q; // Suppresses commit-cycle +1 after csrw minstret/h (Priv v1.12 §3.1.11)

  // Live MIP combining software-writable bits & hardware interrupt pins
  logic [31:0] live_mip;
  always_comb begin
    live_mip = mip_sw_q & MIP_SW_WR_MASK;
    if (irq_msip_i) live_mip[IRQ_MSI_BIT] = 1'b1;
    if (irq_mtip_i) live_mip[IRQ_MTI_BIT] = 1'b1;
    if (irq_meip_i) live_mip[IRQ_MEI_BIT] = 1'b1;
    if (irq_seip_i) live_mip[IRQ_SEI_BIT] = 1'b1;
  end

  // Pending interrupt priority arbitration (Priv v1.12: MEI > MSI > MTI > SEI > SSI > STI)
  logic       irq_pending;
  logic [3:0] irq_cause;
  logic       irq_to_s;

  always_comb begin
    logic [31:0] pend;
    logic [31:0] m_pend;
    logic [31:0] s_pend;
    logic        m_en;
    logic        s_en;

    pend        = live_mip & mie_q;
    m_pend      = pend & ~mideleg_q;
    s_pend      = pend &  mideleg_q;
    m_en        = (priv_q < PRIV_M) || mstatus_q[MSTATUS_MIE_BIT];
    s_en        = (priv_q < PRIV_S) || ((priv_q == PRIV_S) && mstatus_q[MSTATUS_SIE_BIT]);

    irq_pending = 1'b0;
    irq_cause   = 4'd0;
    irq_to_s    = 1'b0;

    if (m_en && (m_pend != 32'd0)) begin
      irq_pending = 1'b1;
      irq_to_s    = 1'b0;
      if      (m_pend[11]) irq_cause = 4'd11;
      else if (m_pend[3])  irq_cause = 4'd3;
      else if (m_pend[7])  irq_cause = 4'd7;
      else if (m_pend[9])  irq_cause = 4'd9;
      else if (m_pend[1])  irq_cause = 4'd1;
      else                 irq_cause = 4'd5;
    end else if (s_en && (s_pend != 32'd0)) begin
      irq_pending = 1'b1;
      irq_to_s    = 1'b1;
      if      (s_pend[11]) irq_cause = 4'd11;
      else if (s_pend[3])  irq_cause = 4'd3;
      else if (s_pend[7])  irq_cause = 4'd7;
      else if (s_pend[9])  irq_cause = 4'd9;
      else if (s_pend[1])  irq_cause = 4'd1;
      else                 irq_cause = 4'd5;
    end
  end

  // Registered interrupt pending export (1-cycle pipeline cuts external irq_*_i and
  // mstatus/mie/mideleg/priv combinational fanout out of u_rob -> trap_flush -> whole chip;
  // cleared on any trap/MRET/SRET/CSR-write so stale IRQ can never double-fire!)
  logic       irq_pending_q;
  logic [3:0] irq_cause_q;
  logic       irq_to_s_q;

  // Trap delegation & vector computation (T1-8: decouple 30-bit vectored-IRQ adder from
  // external trap_cause_i using local 0.0ns irq_cause_q/irq_to_s_q; sync traps never vector!)
  logic        exc_to_s;
  logic        trap_to_s;
  logic [31:0] irq_tvec;
  logic [31:0] irq_vec_pc;
  logic [31:0] exc_pc;

  always_comb begin
    exc_to_s   = (priv_q <= PRIV_S) && medeleg_q[{1'b0, trap_cause_i}];
    trap_to_s  = trap_is_irq_i ? irq_to_s_q : exc_to_s;
    irq_tvec   = irq_to_s_q ? stvec_q : mtvec_q;
    if (irq_tvec[1:0] == 2'b01) begin
      irq_vec_pc = {irq_tvec[31:2], 2'b00} + {26'd0, irq_cause_q, 2'b00};
    end else begin
      irq_vec_pc = {irq_tvec[31:2], 2'b00};
    end
    exc_pc           = exc_to_s ? {stvec_q[31:2], 2'b00} : {mtvec_q[31:2], 2'b00};
    trap_target_pc_o = trap_is_irq_i ? irq_vec_pc : exc_pc;
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No-op during reset
    end else if (trap_valid_i && trap_is_irq_i) begin
      if (trap_cause_i !== irq_cause_q) begin
        $fatal(1, "core_csr: IRQ trap_cause_i=%0d != irq_cause_q=%0d", trap_cause_i, irq_cause_q);
      end
      if (irq_to_s_q !== ((priv_q <= PRIV_S) && mideleg_q[{1'b0, trap_cause_i}])) begin
        $fatal(1, "core_csr: IRQ irq_to_s_q=%0b != delegated check", irq_to_s_q);
      end
    end
  end
`endif

  assign mret_pc_o        = mepc_q;
  assign sret_pc_o        = sepc_q;
  assign mret_illegal_o   = (priv_q != PRIV_M);
  assign sret_illegal_o   = (priv_q < PRIV_S) || ((priv_q == PRIV_S) && mstatus_q[MSTATUS_TSR_BIT]);
  assign sfence_illegal_o = (priv_q < PRIV_S) || ((priv_q == PRIV_S) && mstatus_q[MSTATUS_TVM_BIT]);
  assign wfi_illegal_o    = (priv_q < PRIV_M) && mstatus_q[MSTATUS_TW_BIT];

  // Live CSR export
  always_comb begin
    csr_live_o             = '0;
    csr_live_o.priv        = priv_q;
    csr_live_o.satp        = satp_q;
    csr_live_o.mprv        = mstatus_q[MSTATUS_MPRV_BIT];
    csr_live_o.mpp         = mstatus_q[MSTATUS_MPP_HI:MSTATUS_MPP_LO];
    csr_live_o.sum         = mstatus_q[MSTATUS_SUM_BIT];
    csr_live_o.mxr         = mstatus_q[MSTATUS_MXR_BIT];
    csr_live_o.tvm         = mstatus_q[MSTATUS_TVM_BIT];
    csr_live_o.tw          = mstatus_q[MSTATUS_TW_BIT];
    csr_live_o.tsr         = mstatus_q[MSTATUS_TSR_BIT];
    csr_live_o.irq_pending = irq_pending_q;
    csr_live_o.irq_cause   = irq_cause_q;
    csr_live_o.irq_to_s    = irq_to_s_q;
  end

  // CSR Read + Legality Check
  logic csr_do_write;
  logic [31:0] csr_new_val;
  logic csr_read_ok;
  logic csr_write_ok;

  assign csr_do_write = csr_req_valid_i && ((csr_op_i[1:0] == 2'b01) || csr_rs1_nz_i);

  always_comb begin
    logic [1:0] min_priv;
    logic       ro_csr;
    logic       tvm_block;

    min_priv    = csr_addr_i[9:8];
    ro_csr      = (csr_addr_i[11:10] == 2'b11);
    tvm_block   = (csr_addr_i == CSR_SATP) && (priv_q == PRIV_S) && mstatus_q[MSTATUS_TVM_BIT];
    csr_rdata_o = 32'd0;
    csr_read_ok = 1'b1;

    if ((priv_q < min_priv) || tvm_block) begin
      csr_read_ok = 1'b0;
    end else begin
      case (csr_addr_i)
        CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MHARTID, CSR_MCONFIGPTR:
          csr_rdata_o = 32'd0;
        CSR_MSTATUS:       csr_rdata_o = mstatus_q;
        CSR_MISA:          csr_rdata_o = ENABLE_RVC ? MISA_RV32IMACSU : MISA_RV32IMASU;
        CSR_MEDELEG:       csr_rdata_o = medeleg_q;
        CSR_MIDELEG:       csr_rdata_o = mideleg_q;
        CSR_MIE:           csr_rdata_o = mie_q;
        CSR_MTVEC:         csr_rdata_o = mtvec_q;
        CSR_MCOUNTEREN:    csr_rdata_o = mcounteren_q;
        CSR_MENVCFG:       csr_rdata_o = 32'd0;
        CSR_MSTATUSH:      csr_rdata_o = 32'd0;
        CSR_MENVCFGH:      csr_rdata_o = 32'd0;
        CSR_MCOUNTINHIBIT: csr_rdata_o = mcountinhibit_q;
        CSR_MSCRATCH:      csr_rdata_o = mscratch_q;
        CSR_MEPC:          csr_rdata_o = mepc_q;
        CSR_MCAUSE:        csr_rdata_o = mcause_q;
        CSR_MTVAL:         csr_rdata_o = mtval_q;
        CSR_MIP:           csr_rdata_o = live_mip;
        CSR_MCYCLE:        csr_rdata_o = mcycle_q[31:0];
        CSR_MCYCLEH:       csr_rdata_o = mcycle_q[63:32];
        CSR_MINSTRET:      csr_rdata_o = minstret_q[31:0];
        CSR_MINSTRETH:     csr_rdata_o = minstret_q[63:32];

        CSR_SSTATUS:       csr_rdata_o = mstatus_q & SSTATUS_WR_MASK;
        CSR_SIE:           csr_rdata_o = mie_q & mideleg_q;
        CSR_STVEC:         csr_rdata_o = stvec_q;
        CSR_SCOUNTEREN:    csr_rdata_o = scounteren_q;
        CSR_SENVCFG:       csr_rdata_o = 32'd0;
        CSR_SSCRATCH:      csr_rdata_o = sscratch_q;
        CSR_SEPC:          csr_rdata_o = sepc_q;
        CSR_SCAUSE:        csr_rdata_o = scause_q;
        CSR_STVAL:         csr_rdata_o = stval_q;
        CSR_SIP:           csr_rdata_o = live_mip & mideleg_q;
        CSR_SATP:          csr_rdata_o = satp_q;

        CSR_CYCLE, CSR_CYCLEH: begin
          if ((priv_q < PRIV_M && !mcounteren_q[0]) || (priv_q == PRIV_U && !scounteren_q[0]))
            csr_read_ok = 1'b0;
          else
            csr_rdata_o = (csr_addr_i == CSR_CYCLE) ? mcycle_q[31:0] : mcycle_q[63:32];
        end
        CSR_TIME, CSR_TIMEH: begin
          if ((priv_q < PRIV_M && !mcounteren_q[1]) || (priv_q == PRIV_U && !scounteren_q[1]))
            csr_read_ok = 1'b0;
          else
            csr_rdata_o = (csr_addr_i == CSR_TIME) ? mtime_i[31:0] : mtime_i[63:32];
        end
        CSR_INSTRET, CSR_INSTRETH: begin
          if ((priv_q < PRIV_M && !mcounteren_q[2]) || (priv_q == PRIV_U && !scounteren_q[2]))
            csr_read_ok = 1'b0;
          else
            csr_rdata_o = (csr_addr_i == CSR_INSTRET) ? minstret_q[31:0] : minstret_q[63:32];
        end

        default: begin
          // 0 implemented PMP entries (Priv v1.12 §3.7.1 legal read-only-zero WARL)
          if ((csr_addr_i >= CSR_PMPCFG0 && csr_addr_i <= CSR_PMPCFG3) ||
              (csr_addr_i >= CSR_PMPADDR0 && csr_addr_i <= CSR_PMPADDR15)) begin
            csr_rdata_o = 32'd0;
          end else if ((csr_addr_i >= 12'h323 && csr_addr_i <= 12'h33F) ||
                       (csr_addr_i >= 12'hB03 && csr_addr_i <= 12'hB1F) ||
                       (csr_addr_i >= 12'hB83 && csr_addr_i <= 12'hB9F) ||
                       ((priv_q == PRIV_M) &&
                        ((csr_addr_i >= 12'hC03 && csr_addr_i <= 12'hC1F) ||
                         (csr_addr_i >= 12'hC83 && csr_addr_i <= 12'hC9F)))) begin
            csr_rdata_o = 32'd0;
          end else begin
            csr_read_ok = 1'b0;
          end
        end
      endcase
    end

    csr_write_ok  = !ro_csr && csr_read_ok;
    csr_illegal_o = csr_req_valid_i && ((!csr_read_ok) || (csr_do_write && !csr_write_ok));

    // Priv v1.12 §3.1.9: CSRRS/CSRRC on mip MUST use software-writable mip_sw_q, NOT external irq_seip_i!
    begin
      logic [31:0] csr_rmw_base;
      csr_rmw_base = (csr_addr_i == CSR_MIP) ? (mip_sw_q & MIP_SW_WR_MASK) : csr_rdata_o;
      case (csr_op_i[1:0])
        2'b01:   csr_new_val = csr_wdata_i;
        2'b10:   csr_new_val = csr_rmw_base | csr_wdata_i;
        2'b11:   csr_new_val = csr_rmw_base & ~csr_wdata_i;
        default: csr_new_val = csr_rmw_base;
      endcase
    end
  end

  logic csr_wr_en;
  logic wr_mcycle;
  logic wr_minstret;
  assign csr_wr_en   = !trap_valid_i && !(mret_valid_i && !mret_illegal_o) &&
                       !(sret_valid_i && !sret_illegal_o) && csr_do_write && !csr_illegal_o;
  assign wr_mcycle   = csr_wr_en && ((csr_addr_i == CSR_MCYCLE)   || (csr_addr_i == CSR_MCYCLEH));
  assign wr_minstret = csr_wr_en && ((csr_addr_i == CSR_MINSTRET) || (csr_addr_i == CSR_MINSTRETH));

  // Sequential CSR State Update
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      priv_q             <= PRIV_M;
      mstatus_q          <= 32'd0;
      medeleg_q          <= 32'd0;
      mideleg_q          <= 32'd0;
      mie_q              <= 32'd0;
      mtvec_q            <= 32'd0;
      mcounteren_q       <= 32'd0;
      mcountinhibit_q    <= 32'd0;
      mscratch_q         <= 32'd0;
      mepc_q             <= 32'd0;
      mcause_q           <= 32'd0;
      mtval_q            <= 32'd0;
      mip_sw_q           <= 32'd0;
      stvec_q            <= 32'd0;
      scounteren_q       <= 32'd0;
      sscratch_q         <= 32'd0;
      sepc_q             <= 32'd0;
      scause_q           <= 32'd0;
      stval_q            <= 32'd0;
      satp_q             <= 32'd0;
      mcycle_q           <= 64'd0;
      minstret_q         <= 64'd0;
      minstret_wr_pend_q <= 1'b0;
      irq_pending_q      <= 1'b0;
      irq_cause_q        <= 4'd0;
      irq_to_s_q         <= 1'b0;
    end else begin
      // Priv v1.12 §3.1.11: CSR write to mcycle/minstret suppresses increment (no carry leak or +1!)
      if (!mcountinhibit_q[0] && !wr_mcycle) begin
        mcycle_q <= mcycle_q + 64'd1;
      end

      if (wr_minstret) begin
        minstret_wr_pend_q <= (retire_cnt_i == 2'd0);
      end else if (minstret_wr_pend_q) begin
        if (trap_valid_i) begin
          minstret_wr_pend_q <= 1'b0;
        end else if (retire_cnt_i != 2'd0) begin
          minstret_wr_pend_q <= 1'b0;
          if (!mcountinhibit_q[2]) begin
            minstret_q <= minstret_q + {62'd0, retire_cnt_i - 2'd1};
          end
        end
      end else if (!mcountinhibit_q[2]) begin
        minstret_q <= minstret_q + {62'd0, retire_cnt_i};
      end

      if (trap_valid_i || mret_valid_i || sret_valid_i || csr_do_write) begin
        irq_pending_q <= 1'b0;
      end else begin
        irq_pending_q <= irq_pending;
        irq_cause_q   <= irq_cause;
        irq_to_s_q    <= irq_to_s;
      end

      if (trap_valid_i) begin
        if (trap_to_s) begin
          sepc_q                     <= trap_epc_i;
          scause_q                   <= {trap_is_irq_i, 27'd0, trap_cause_i};
          stval_q                    <= trap_tval_i;
          mstatus_q[MSTATUS_SPP_BIT] <= priv_q[0];
          mstatus_q[MSTATUS_SPIE_BIT]<= mstatus_q[MSTATUS_SIE_BIT];
          mstatus_q[MSTATUS_SIE_BIT] <= 1'b0;
          priv_q                     <= PRIV_S;
        end else begin
          mepc_q                                      <= trap_epc_i;
          mcause_q                                    <= {trap_is_irq_i, 27'd0, trap_cause_i};
          mtval_q                                     <= trap_tval_i;
          mstatus_q[MSTATUS_MPP_HI:MSTATUS_MPP_LO]    <= priv_q;
          mstatus_q[MSTATUS_MPIE_BIT]                 <= mstatus_q[MSTATUS_MIE_BIT];
          mstatus_q[MSTATUS_MIE_BIT]                  <= 1'b0;
          priv_q                                      <= PRIV_M;
        end
      end else if (mret_valid_i && !mret_illegal_o) begin
        logic [1:0] prev_mpp;
        prev_mpp = mstatus_q[MSTATUS_MPP_HI:MSTATUS_MPP_LO];
        mstatus_q[MSTATUS_MIE_BIT]               <= mstatus_q[MSTATUS_MPIE_BIT];
        mstatus_q[MSTATUS_MPIE_BIT]              <= 1'b1;
        mstatus_q[MSTATUS_MPP_HI:MSTATUS_MPP_LO] <= PRIV_U;
        if (prev_mpp != PRIV_M) mstatus_q[MSTATUS_MPRV_BIT] <= 1'b0;
        priv_q <= prev_mpp;
      end else if (sret_valid_i && !sret_illegal_o) begin
        mstatus_q[MSTATUS_SIE_BIT]  <= mstatus_q[MSTATUS_SPIE_BIT];
        mstatus_q[MSTATUS_SPIE_BIT] <= 1'b1;
        mstatus_q[MSTATUS_SPP_BIT]  <= 1'b0;
        mstatus_q[MSTATUS_MPRV_BIT] <= 1'b0;
        priv_q                      <= {1'b0, mstatus_q[MSTATUS_SPP_BIT]};
      end else if (csr_do_write && !csr_illegal_o) begin
        case (csr_addr_i)
          CSR_MSTATUS: begin
            logic [31:0] next_ms;
            next_ms = (mstatus_q & ~MSTATUS_WR_MASK) | (csr_new_val & MSTATUS_WR_MASK);
            if (next_ms[MSTATUS_MPP_HI:MSTATUS_MPP_LO] == 2'b10) begin
              next_ms[MSTATUS_MPP_HI:MSTATUS_MPP_LO] = PRIV_U;
            end
            mstatus_q <= next_ms;
          end
          CSR_MEDELEG:       medeleg_q       <= csr_new_val & 32'h0000_B3FF;
          CSR_MIDELEG:       mideleg_q       <= csr_new_val & MIDELEG_WR_MASK;
          CSR_MIE:           mie_q           <= csr_new_val & MIE_WR_MASK;
          CSR_MTVEC:         mtvec_q         <= csr_new_val & 32'hFFFF_FFFD;
          CSR_MCOUNTEREN:    mcounteren_q    <= csr_new_val & 32'h0000_0007;
          CSR_MCOUNTINHIBIT: mcountinhibit_q <= csr_new_val & 32'h0000_0005;
          CSR_MSCRATCH:      mscratch_q      <= csr_new_val;
          CSR_MEPC:          mepc_q          <= csr_new_val & (ENABLE_RVC ? 32'hFFFF_FFFE : 32'hFFFF_FFFC);
          CSR_MCAUSE:        mcause_q        <= csr_new_val;
          CSR_MTVAL:         mtval_q         <= csr_new_val;
          CSR_MIP:           mip_sw_q        <= (mip_sw_q & ~MIP_SW_WR_MASK) | (csr_new_val & MIP_SW_WR_MASK);
          CSR_MCYCLE:        mcycle_q[31:0]  <= csr_new_val;
          CSR_MCYCLEH:       mcycle_q[63:32] <= csr_new_val;
          CSR_MINSTRET:      minstret_q[31:0]<= csr_new_val;
          CSR_MINSTRETH:     minstret_q[63:32]<= csr_new_val;
          CSR_SSTATUS:       mstatus_q       <= (mstatus_q & ~SSTATUS_WR_MASK) | (csr_new_val & SSTATUS_WR_MASK);
          CSR_SIE:           mie_q           <= (mie_q & ~mideleg_q) | (csr_new_val & mideleg_q);
          CSR_STVEC:         stvec_q         <= csr_new_val & 32'hFFFF_FFFD;
          CSR_SCOUNTEREN:    scounteren_q    <= csr_new_val & 32'h0000_0007;
          CSR_SSCRATCH:      sscratch_q      <= csr_new_val;
          CSR_SEPC:          sepc_q          <= csr_new_val & (ENABLE_RVC ? 32'hFFFF_FFFE : 32'hFFFF_FFFC);
          CSR_SCAUSE:        scause_q        <= csr_new_val;
          CSR_STVAL:         stval_q         <= csr_new_val;
          CSR_SIP:           mip_sw_q[IRQ_SSI_BIT] <= mideleg_q[IRQ_SSI_BIT] ? csr_new_val[IRQ_SSI_BIT] : mip_sw_q[IRQ_SSI_BIT];
          CSR_SATP:          satp_q          <= csr_new_val;
          default: begin
            // PMP / HPM / menvcfg / senvcfg are read-only-zero WARL
          end
        endcase
      end
    end
  end

endmodule
