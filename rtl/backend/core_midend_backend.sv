// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block C Integrated Top: 2-Wide Mid-End + 3-Issue-Slot OoO Backend
//
// Pipeline stages inside Block C:
//   D  : 2-wide RVC Decompress + RV32IMAC Decode -> D/RN register
//   RN : 2-wide Rename (sRAT/aRAT/4-Chkpt/3-Ptr Freelist/busy_table) + Dynamic Dispatch
//   IQ : 3x8 Split Issue Queues (IQ_ALU0, IQ_ALU1, IQ_MEM) with oldest-first age matrix
//   RF : 64x32b 6R3W PRF read + single-level EX/CDB->RF bypass -> RF/EX register
//   EX : Slot 0 (ALU0 + BRU), Slot 1 (ALU1 + MDU + CSR/SYS), Slot 2 (to MemBlock)
//   WB : 3-CDB Writeback to PRF & 32-entry ROB
//   CM : 2-wide In-Order ROB Commit + CSR/Trap + 2-slot RVFI observation

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module core_midend_backend #(
  parameter bit ENABLE_RVC = 1'b1
) (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  // From Frontend IBuffer (2-wide instruction delivery)
  input  if_ibuf_pkt_t [1:0]           ibuf_pkt_i,
  output logic [1:0]                   ibuf_ready_o,

  // FTQ PC Offload & Prediction Lookup (4 read ports: 0=EX0, 1=EX1, 2=CM0, 3=CM1)
  output logic [3:0][CORE_FTQ_W-1:0]   ftq_pc_idx_o,
  input  logic [3:0][30:0]             ftq_pc_start_i,
  input  logic [30:0]                  ftq_ex0_pred_tgt_i,

  // Commit training & Redirects to Frontend (FTQ / BPU / IFU / IBuffer)
  output br_redir_t                    br_redir_o,
  output trap_flush_t                  trap_flush_o,
  output logic [1:0]                   comm_valid_o,
  output logic [1:0]                   comm_ftq_end_o,
  output logic [1:0][CORE_FTQ_W-1:0]   comm_ftq_idx_o,
  output logic [1:0]                   comm_br_taken_o,
  output logic [1:0]                   comm_br_mispred_o,
  output logic [1:0][30:0]             comm_target_pc_o,

  // MemBlock Allocation, Issue, Writeback & Commit Interface
  output mem_alloc_t [1:0]             mem_alloc_o,
  input  logic [CORE_LQ_W:0]           lq_free_cnt_i,
  input  logic [CORE_SQ_W:0]           sq_free_cnt_i,
  input  logic [1:0][CORE_LQ_W-1:0]    alloc_lq_idx_i,
  input  logic [1:0][CORE_SQ_W-1:0]    alloc_sq_idx_i,

  output mem_issue_t                   mem_iss_o,
  input  logic                         mem_iss_ready_i,
  output logic [CORE_ROB_W-1:0]        rob_head_idx_o,

  input  cdb_wb_t                      mem_wb_i,
  input  logic                         mem_wkp_valid_i,
  input  logic [CORE_PRF_W-1:0]        mem_wkp_pd_i,

  output logic                         comm_store_valid_o,
  output logic [CORE_SQ_W-1:0]         comm_sq_idx_o,
  output logic [1:0]                   comm_load_valid_o,
  output logic [1:0][CORE_LQ_W-1:0]    comm_lq_idx_o,
  input  logic                         sq_empty_i,
  input  logic                         fencei_done_i,

  // RVFI sideband from MemBlock
  input  logic                         rvfi_mem_valid_i,
  input  logic [CORE_ROB_W-1:0]        rvfi_mem_rob_idx_i,
  input  logic [31:0]                  rvfi_mem_addr_i,
  input  logic [3:0]                   rvfi_mem_rmask_i,
  input  logic [3:0]                   rvfi_mem_wmask_i,
  input  logic [31:0]                  rvfi_mem_rdata_i,
  input  logic [31:0]                  rvfi_mem_wdata_i,

  // External CLINT/PLIC interrupts & timer
  input  logic [63:0]                  mtime_i,
  input  logic                         irq_msip_i,
  input  logic                         irq_mtip_i,
  input  logic                         irq_meip_i,
  input  logic                         irq_seip_i,

  // Live CSR broadcast & 2-Slot RVFI Commit Output
  output csr_live_t                    csr_live_o,
  output rvfi_pkt_t [1:0]              rvfi_o,

  // 1-Cycle Flopped DataSC Writeback Digest Tap to BPU (13 wires, zero PRF/ALU timing cost!)
  output logic                         bpu_wb_dig_valid_o,
  output logic                         bpu_wb_dig_is_load_o,
  output logic                         bpu_wb_dig_is_a0_o,
  output logic [9:0]                   bpu_wb_dig_data_o
);

  // ==========================================================================
  // 1. Decode Stage (2-Wide Combinational + D/RN Pipeline Latch)
  //    T1-13: Async-reset dec_v_q[1:0] ONLY; payloads use unreset dfxtp!
  // ==========================================================================
  dec_uop_t [1:0] dec_comb;
  logic [1:0]     dec_v_q;
  dec_uop_t [1:0] dec_pay_q;
  dec_uop_t [1:0] dec_q;
  logic [1:0]     dec_ready;

  core_decode #(.ENABLE_RVC(ENABLE_RVC)) u_dec0 (.pkt_i(ibuf_pkt_i[0]), .uop_o(dec_comb[0]));
  core_decode #(.ENABLE_RVC(ENABLE_RVC)) u_dec1 (.pkt_i(ibuf_pkt_i[1]), .uop_o(dec_comb[1]));

  always_comb begin
    dec_q[0]       = dec_pay_q[0];
    dec_q[0].valid = dec_v_q[0];
    dec_q[1]       = dec_pay_q[1];
    dec_q[1].valid = dec_v_q[1];
  end

  logic front_squash;
  assign front_squash = trap_flush_o.flush_valid || (br_redir_o.valid && br_redir_o.mispred);

  always_comb begin
    if (front_squash) begin
      ibuf_ready_o = 2'b00;
    end else if (!dec_v_q[0] || (dec_ready == 2'b11)) begin
      ibuf_ready_o = 2'b11;
    end else if (dec_ready == 2'b01) begin
      ibuf_ready_o = dec_v_q[1] ? 2'b01 : 2'b11;
    end else begin
      ibuf_ready_o = 2'b00;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dec_v_q <= 2'b00;
    end else if (front_squash) begin
      dec_v_q <= 2'b00;
    end else if (!dec_v_q[0] || (dec_ready == 2'b11)) begin
      dec_v_q[0] <= dec_comb[0].valid;
      dec_v_q[1] <= dec_comb[1].valid;
    end else if (dec_ready == 2'b01) begin
      if (dec_v_q[1]) begin
        dec_v_q[0] <= 1'b1;
        dec_v_q[1] <= dec_comb[0].valid;
      end else begin
        dec_v_q[0] <= dec_comb[0].valid;
        dec_v_q[1] <= dec_comb[1].valid;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (!front_squash) begin
      if (!dec_v_q[0] || (dec_ready == 2'b11)) begin
        if (dec_comb[0].valid) dec_pay_q[0] <= dec_comb[0];
        if (dec_comb[1].valid) dec_pay_q[1] <= dec_comb[1];
      end else if (dec_ready == 2'b01) begin
        if (dec_v_q[1]) begin
          dec_pay_q[0] <= dec_pay_q[1];
          if (dec_comb[0].valid) dec_pay_q[1] <= dec_comb[0];
        end else begin
          if (dec_comb[0].valid) dec_pay_q[0] <= dec_comb[0];
          if (dec_comb[1].valid) dec_pay_q[1] <= dec_comb[1];
        end
      end
    end
  end

  // ==========================================================================
  // 2. Rename & 2-Wide Dispatch
  // ==========================================================================
  logic [CORE_ROB_W:0]          rob_free_cnt;
  logic [CORE_ROB_W-1:0]        rob_tail_idx;
  logic [CORE_IQ_W:0]           iq0_free_cnt, iq1_free_cnt, iqm_free_cnt;
  logic                         iq0_ge1, iq0_ge2, iq1_ge1, iq1_ge2, iqm_ge1, iqm_ge2;
  logic [1:0]                   disp_valid;
  rn_uop_t [1:0]                disp_uop;
  logic [1:0][31:0]             disp_raw_inst;
  logic [1:0]                   disp_exc_hi;

  logic [1:0]                   comm_rd_en;
  logic [1:0][CORE_AREG_W-1:0]  comm_arch_rd;
  logic [1:0][CORE_PRF_W-1:0]   comm_pd;
  logic [1:0][CORE_PRF_W-1:0]   comm_old_pd;

  logic [2:0]                   wkp_valid;
  logic [2:0][CORE_PRF_W-1:0]   wkp_pd;
  cdb_wb_t [2:0]                cdb_wb;

  core_rename u_rename (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .dec_i           (dec_q),
    .dec_ready_o     (dec_ready),
    .rob_free_cnt_i  (rob_free_cnt),
    .rob_tail_i      (rob_tail_idx),
    .iq0_ge1_i       (iq0_ge1),
    .iq0_ge2_i       (iq0_ge2),
    .iq1_ge1_i       (iq1_ge1),
    .iq1_ge2_i       (iq1_ge2),
    .iqm_ge1_i       (iqm_ge1),
    .iqm_ge2_i       (iqm_ge2),
    .lq_free_cnt_i   (lq_free_cnt_i),
    .sq_free_cnt_i   (sq_free_cnt_i),
    .alloc_lq_idx_i  (alloc_lq_idx_i),
    .alloc_sq_idx_i  (alloc_sq_idx_i),
    .wkp_valid_i     (wkp_valid),
    .wkp_pd_i        (wkp_pd),
    .cdb_wb_i        (cdb_wb),
    .br_redir_i      (br_redir_o),
    .trap_flush_i    (trap_flush_o),
    .comm_valid_i    (comm_valid_o),
    .comm_rd_en_i    (comm_rd_en),
    .comm_arch_rd_i  (comm_arch_rd),
    .comm_pd_i       (comm_pd),
    .comm_old_pd_i   (comm_old_pd),
    .disp_valid_o    (disp_valid),
    .disp_uop_o      (disp_uop),
    .mem_alloc_o     (mem_alloc_o),
    .disp_raw_inst_o (disp_raw_inst),
    .disp_exc_hi_o   (disp_exc_hi)
  );

  // ==========================================================================
  // 3. Three Split Issue Queues (IQ_ALU0, IQ_ALU1, IQ_MEM)
  // ==========================================================================
  logic [1:0] iq0_enq_v, iq1_enq_v, iqm_enq_v;
  assign iq0_enq_v[0] = disp_valid[0] && !disp_uop[0].exc_valid && (disp_uop[0].iq_sel == IQ_SEL_ALU0);
  assign iq0_enq_v[1] = disp_valid[1] && !disp_uop[1].exc_valid && (disp_uop[1].iq_sel == IQ_SEL_ALU0);
  assign iq1_enq_v[0] = disp_valid[0] && !disp_uop[0].exc_valid && (disp_uop[0].iq_sel == IQ_SEL_ALU1);
  assign iq1_enq_v[1] = disp_valid[1] && !disp_uop[1].exc_valid && (disp_uop[1].iq_sel == IQ_SEL_ALU1);
  assign iqm_enq_v[0] = disp_valid[0] && !disp_uop[0].exc_valid && (disp_uop[0].iq_sel == IQ_SEL_MEM);
  assign iqm_enq_v[1] = disp_valid[1] && !disp_uop[1].exc_valid && (disp_uop[1].iq_sel == IQ_SEL_MEM);

  logic    iss0_v, iss1_v, issm_v;
  rn_uop_t iss0_uop, iss1_uop, issm_uop;
  logic    mdu_busy, mdu_div_almost_done;
  logic    iq1_issue_ready;

  // T1-13: Split async-reset valid bits from unreset dfxtp payloads for RF & EX latches
  logic    rf0_v_q, rf1_v_q, rfm_v_q;
  rn_uop_t rf0_pay_q, rf1_pay_q, rfm_pay_q;
  rn_uop_t rf0_uop_q, rf1_uop_q, rfm_uop_q;

  logic    ex0_v_q, ex1_v_q, ex2_v_q;
  rn_uop_t ex0_pay_q, ex1_pay_q, ex2_pay_q;
  rn_uop_t ex0_uop_q, ex1_uop_q, ex2_uop_q;

  always_comb begin
    rf0_uop_q       = rf0_pay_q;
    rf0_uop_q.valid = rf0_v_q;
    rf1_uop_q       = rf1_pay_q;
    rf1_uop_q.valid = rf1_v_q;
    rfm_uop_q       = rfm_pay_q;
    rfm_uop_q.valid = rfm_v_q;
    ex0_uop_q       = ex0_pay_q;
    ex0_uop_q.valid = ex0_v_q;
    ex1_uop_q       = ex1_pay_q;
    ex1_uop_q.valid = ex1_v_q;
    ex2_uop_q       = ex2_pay_q;
    ex2_uop_q.valid = ex2_v_q;
  end

  logic    ex2_ready, rfm_ready;

  assign ex2_ready = !ex2_v_q || mem_iss_ready_i;
  assign rfm_ready = !rfm_v_q || ex2_ready;

  assign iq1_issue_ready = !(rf1_v_q && (rf1_pay_q.fu_cat == FU_MDU)) &&
                           !(ex1_v_q && (ex1_pay_q.fu_cat == FU_MDU)) &&
                           !mdu_div_almost_done &&
                           !(rf1_v_q && rf1_pay_q.is_serial) &&
                           !(ex1_v_q && ex1_pay_q.is_serial);

  core_iq #(.DEPTH(CORE_IQ_ENTRIES), .IQ_KIND(0)) u_iq_alu0 (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .br_redir_i     (br_redir_o),
    .trap_flush_i   (trap_flush_o),
    .enq_valid_i    (iq0_enq_v),
    .enq_uop_i      (disp_uop),
    .free_cnt_o     (iq0_free_cnt),
    .free_ge1_o     (iq0_ge1),
    .free_ge2_o     (iq0_ge2),
    .wkp_valid_i    (wkp_valid),
    .wkp_pd_i       (wkp_pd),
    .rob_head_idx_i (rob_head_idx_o),
    .serial_allow_i (1'b1),
    .issue_ready_i  (1'b1),
    .mdu_busy_i     (1'b0),
    .iss_valid_o    (iss0_v),
    .iss_uop_o      (iss0_uop)
  );

  core_iq #(.DEPTH(CORE_IQ_ENTRIES), .IQ_KIND(1)) u_iq_alu1 (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .br_redir_i     (br_redir_o),
    .trap_flush_i   (trap_flush_o),
    .enq_valid_i    (iq1_enq_v),
    .enq_uop_i      (disp_uop),
    .free_cnt_o     (iq1_free_cnt),
    .free_ge1_o     (iq1_ge1),
    .free_ge2_o     (iq1_ge2),
    .wkp_valid_i    (wkp_valid),
    .wkp_pd_i       (wkp_pd),
    .rob_head_idx_i (rob_head_idx_o),
    .serial_allow_i (sq_empty_i),
    .issue_ready_i  (iq1_issue_ready),
    .mdu_busy_i     (mdu_busy),
    .iss_valid_o    (iss1_v),
    .iss_uop_o      (iss1_uop)
  );

  core_iq #(.DEPTH(CORE_IQ_ENTRIES), .SERIAL_BARRIER(1'b1), .IQ_KIND(2)) u_iq_mem (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .br_redir_i     (br_redir_o),
    .trap_flush_i   (trap_flush_o),
    .enq_valid_i    (iqm_enq_v),
    .enq_uop_i      (disp_uop),
    .free_cnt_o     (iqm_free_cnt),
    .free_ge1_o     (iqm_ge1),
    .free_ge2_o     (iqm_ge2),
    .wkp_valid_i    (wkp_valid),
    .wkp_pd_i       (wkp_pd),
    .rob_head_idx_i (rob_head_idx_o),
    .serial_allow_i (sq_empty_i),
    .issue_ready_i  (rfm_ready &&
                     !(rfm_v_q && rfm_pay_q.is_serial) &&
                     !(ex2_v_q && ex2_pay_q.is_serial)),
    .mdu_busy_i     (1'b0),
    .iss_valid_o    (issm_v),
    .iss_uop_o      (issm_uop)
  );

  // ==========================================================================
  // 4. IQ -> RF Stage + 64x32b 6R3W PRF + EX/CDB -> RF Single-Level Bypass
  // ==========================================================================
  logic rf0_killed, rf1_killed, rfm_killed, ex2_killed;
  assign rf0_killed = trap_flush_o.flush_valid ||
                      (br_redir_o.valid && br_redir_o.mispred &&
                       ((rf0_pay_q.br_dep_mask & br_redir_o.chkpt_mask) != 4'b0000));
  assign rf1_killed = trap_flush_o.flush_valid ||
                      (br_redir_o.valid && br_redir_o.mispred &&
                       ((rf1_pay_q.br_dep_mask & br_redir_o.chkpt_mask) != 4'b0000));
  assign rfm_killed = trap_flush_o.flush_valid ||
                      (br_redir_o.valid && br_redir_o.mispred &&
                       ((rfm_pay_q.br_dep_mask & br_redir_o.chkpt_mask) != 4'b0000));
  assign ex2_killed = trap_flush_o.flush_valid ||
                      (br_redir_o.valid && br_redir_o.mispred &&
                       ((ex2_pay_q.br_dep_mask & br_redir_o.chkpt_mask) != 4'b0000));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rf0_v_q <= 1'b0;
      rf1_v_q <= 1'b0;
      rfm_v_q <= 1'b0;
    end else if (trap_flush_o.flush_valid) begin
      rf0_v_q <= 1'b0;
      rf1_v_q <= 1'b0;
      rfm_v_q <= 1'b0;
    end else begin
      rf0_v_q <= iss0_v;
      rf1_v_q <= iss1_v;
      if (rfm_ready) begin
        rfm_v_q <= issm_v;
      end else if (rfm_killed) begin
        rfm_v_q <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (!trap_flush_o.flush_valid) begin
      if (iss0_v) rf0_pay_q <= iss0_uop;
      if (iss1_v) rf1_pay_q <= iss1_uop;
      if (rfm_ready) begin
        if (issm_v) rfm_pay_q <= issm_uop;
      end else if (rfm_v_q && !rfm_killed && br_redir_o.valid && !br_redir_o.mispred) begin
        rfm_pay_q.br_dep_mask <= rfm_pay_q.br_dep_mask & ~br_redir_o.chkpt_mask;
      end
    end
  end

  // 6R3W PRF
  logic [5:0][CORE_PRF_W-1:0] prf_raddr;
  logic [5:0][31:0]           prf_rdata;
  logic [5:0][31:0]           rf_bypassed;
  logic [2:0]                 prf_we;
  logic [2:0][CORE_PRF_W-1:0] prf_waddr;
  logic [2:0][31:0]           prf_wdata;

  assign prf_raddr[0] = rf0_uop_q.ps1;
  assign prf_raddr[1] = rf0_uop_q.ps2;
  assign prf_raddr[2] = rf1_uop_q.ps1;
  assign prf_raddr[3] = rf1_uop_q.ps2;
  assign prf_raddr[4] = rfm_uop_q.ps1;
  assign prf_raddr[5] = rfm_uop_q.ps2;

  // On trapping BRU (!ENABLE_RVC misalign) or CSR (csr_illegal) ops that already broadcast
  // 1-cycle-ahead RF wakeup, write 32'd0 to their speculative pd (never committed to aRAT)
  // so 4-state VCS never forwards 32'hX to younger instructions before registered trap_flush_v_q.
  // (Assigned below EX0/EX1 declarations for strict declare-before-use across sv2v/VCS.)
  logic slot0_trapping_wkp;
  logic slot1_trapping_wkp;

  assign prf_we[0]    = (cdb_wb[0].valid && cdb_wb[0].rd_en && !cdb_wb[0].exc_valid) || slot0_trapping_wkp;
  assign prf_waddr[0] = slot0_trapping_wkp ? ex0_uop_q.pd : cdb_wb[0].pd;
  assign prf_wdata[0] = slot0_trapping_wkp ? 32'd0 : cdb_wb[0].data;

  assign prf_we[1]    = (cdb_wb[1].valid && cdb_wb[1].rd_en && !cdb_wb[1].exc_valid) || slot1_trapping_wkp;
  assign prf_waddr[1] = slot1_trapping_wkp ? ex1_uop_q.pd : cdb_wb[1].pd;
  assign prf_wdata[1] = slot1_trapping_wkp ? 32'd0 : cdb_wb[1].data;

  assign prf_we[2]    = cdb_wb[2].valid && cdb_wb[2].rd_en && !cdb_wb[2].exc_valid;
  assign prf_waddr[2] = cdb_wb[2].pd;
  assign prf_wdata[2] = cdb_wb[2].data;

  core_prf u_prf (
    .clk_i   (clk_i),
    .raddr_i (prf_raddr),
    .rdata_o (prf_rdata),
    .we_i    (prf_we),
    .waddr_i (prf_waddr),
    .wdata_i (prf_wdata)
  );

  // Notice: core_prf already forwards same-cycle cdb_wb[0..2] internally!
  assign rf_bypassed = prf_rdata;

  // Early 1-cycle-ahead wakeup from RF stage (purely from registered flops:
  // consumers of any killed producer are strictly younger and already squashed by br_redir!)
  logic mdu_wkp_valid;
  logic [CORE_PRF_W-1:0] mdu_wkp_pd;

  assign wkp_valid[0] = rf0_uop_q.valid && rf0_uop_q.rd_en &&
                        (rf0_uop_q.pd != {CORE_PRF_W{1'b0}});
  assign wkp_pd[0]    = rf0_uop_q.pd;

  assign wkp_valid[1] = mdu_wkp_valid ||
                        (rf1_uop_q.valid && rf1_uop_q.rd_en &&
                         ((rf1_uop_q.fu_cat == FU_ALU) || (rf1_uop_q.fu_cat == FU_CSR)) &&
                         (rf1_uop_q.pd != {CORE_PRF_W{1'b0}}));
  assign wkp_pd[1]    = mdu_wkp_valid ? mdu_wkp_pd : rf1_uop_q.pd;

  assign wkp_valid[2] = mem_wkp_valid_i;
  assign wkp_pd[2]    = mem_wkp_pd_i;

  // ==========================================================================
  // 5. RF -> EX Pipeline Latches & Execution Units (Slot 0, Slot 1 & Slot 2 EX2)
  // ==========================================================================
  // Pre-read FTQ start PC & predicted target in RF stage (0 IPC cost, cuts -7.4ns SS off EX0 BRU!)
  assign ftq_pc_idx_o[0] = rf0_uop_q.ftq_idx;
  assign ftq_pc_idx_o[1] = rf1_uop_q.ftq_idx;

  logic [31:0] rf0_pc, rf1_pc;
  assign rf0_pc = {ftq_pc_start_i[0], 1'b0} + {29'd0, rf0_uop_q.ftq_offset, 1'b0};
  assign rf1_pc = {ftq_pc_start_i[1], 1'b0} + {29'd0, rf1_uop_q.ftq_offset, 1'b0};

  logic [31:0] ex0_rs1_q, ex0_rs2_q, ex0_pc_q, ex0_pred_tgt_q;
  logic [31:0] ex1_rs1_q, ex1_rs2_q, ex1_pc_q;
  logic [31:0] ex2_rs1_q, ex2_rs2_q;

  // T1-13: Async-reset ex*_v_q ONLY; ex*_pay_q use unreset dfxtp!
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ex0_v_q <= 1'b0;
      ex1_v_q <= 1'b0;
      ex2_v_q <= 1'b0;
    end else if (trap_flush_o.flush_valid) begin
      ex0_v_q <= 1'b0;
      ex1_v_q <= 1'b0;
      ex2_v_q <= 1'b0;
    end else begin
      ex0_v_q <= rf0_v_q && !rf0_killed;
      ex1_v_q <= rf1_v_q && !rf1_killed;
      if (ex2_ready) begin
        ex2_v_q <= rfm_v_q && !rfm_killed;
      end else if (ex2_killed) begin
        ex2_v_q <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (!trap_flush_o.flush_valid) begin
      if (rf0_v_q && !rf0_killed) begin
        ex0_pay_q <= rf0_pay_q;
        if (br_redir_o.valid && !br_redir_o.mispred)
          ex0_pay_q.br_dep_mask <= rf0_pay_q.br_dep_mask & ~br_redir_o.chkpt_mask;
      end
      if (rf1_v_q && !rf1_killed) begin
        ex1_pay_q <= rf1_pay_q;
        if (br_redir_o.valid && !br_redir_o.mispred)
          ex1_pay_q.br_dep_mask <= rf1_pay_q.br_dep_mask & ~br_redir_o.chkpt_mask;
      end
      if (ex2_ready) begin
        if (rfm_v_q && !rfm_killed) begin
          ex2_pay_q <= rfm_pay_q;
          if (br_redir_o.valid && !br_redir_o.mispred)
            ex2_pay_q.br_dep_mask <= rfm_pay_q.br_dep_mask & ~br_redir_o.chkpt_mask;
        end
      end else if (ex2_v_q && !ex2_killed && br_redir_o.valid && !br_redir_o.mispred) begin
        ex2_pay_q.br_dep_mask <= ex2_pay_q.br_dep_mask & ~br_redir_o.chkpt_mask;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    ex0_rs1_q      <= rf_bypassed[0];
    ex0_rs2_q      <= rf_bypassed[1];
    ex0_pc_q       <= rf0_pc;
    ex0_pred_tgt_q <= {ftq_ex0_pred_tgt_i, 1'b0};
    ex1_rs1_q      <= rf_bypassed[2];
    ex1_rs2_q      <= rf_bypassed[3];
    ex1_pc_q       <= rf1_pc;
    if (ex2_ready) begin
      ex2_rs1_q <= rf_bypassed[4];
      ex2_rs2_q <= rf_bypassed[5];
    end
  end

  // Slot 2 Issue Output (EX2 Flip-Flops -> MemBlock AGU, cleanly severed from PRF CDB bypass!)
  always_comb begin
    mem_iss_o             = '0;
    mem_iss_o.valid       = ex2_uop_q.valid && !ex2_killed;
    mem_iss_o.lsu_op      = ex2_uop_q.sub_op;
    mem_iss_o.amo_op      = ex2_uop_q.amo_op;
    mem_iss_o.is_store    = ex2_uop_q.is_store;
    mem_iss_o.is_load     = ex2_uop_q.is_load;
    mem_iss_o.is_serial   = ex2_uop_q.is_serial;
    mem_iss_o.base_val    = ex2_rs1_q;
    mem_iss_o.store_val   = ex2_rs2_q;
    mem_iss_o.imm         = ex2_uop_q.imm;
    mem_iss_o.rob_idx     = ex2_uop_q.rob_idx;
    mem_iss_o.pd          = ex2_uop_q.pd;
    mem_iss_o.rd_en       = ex2_uop_q.rd_en;
    mem_iss_o.lq_idx      = ex2_uop_q.lq_idx;
    mem_iss_o.sq_idx      = ex2_uop_q.sq_idx;
    mem_iss_o.br_dep_mask = (br_redir_o.valid && !br_redir_o.mispred) ?
                            (ex2_uop_q.br_dep_mask & ~br_redir_o.chkpt_mask) :
                            ex2_uop_q.br_dep_mask;
  end

  // Slot 0: ALU0 + BRU (1-cycle registered br_redir_q; T1-13 async-reset valid/mispred only!)
  logic [31:0] alu0_res, bru_link_val, bru_misalign_tval;
  logic        bru_misalign_exc;
  logic        ex0_is_bru;
  logic        ex0_killed;
  br_redir_t   bru_redir_comb;
  logic        br_redir_valid_q;
  logic        br_redir_mispred_q;
  br_redir_t   br_redir_pay_q;
  br_redir_t   br_redir_q;

  always_comb begin
    br_redir_q         = br_redir_pay_q;
    br_redir_q.valid   = br_redir_valid_q;
    br_redir_q.mispred = br_redir_mispred_q;
  end

  assign ex0_is_bru = ex0_v_q && (ex0_pay_q.fu_cat == FU_BRU);
  assign ex0_killed = trap_flush_o.flush_valid ||
                      (br_redir_valid_q && br_redir_mispred_q &&
                       ((ex0_pay_q.br_dep_mask & br_redir_pay_q.chkpt_mask) != 4'b0000));

  core_alu u_alu0 (
    .op_i  (ex0_uop_q.sub_op),
    .a_i   (ex0_rs1_q),
    .b_i   (ex0_uop_q.use_imm ? ex0_uop_q.imm : ex0_rs2_q),
    .pc_i  (ex0_pc_q),
    .res_o (alu0_res)
  );

  core_bru #(.ENABLE_RVC(ENABLE_RVC)) u_bru (
    .valid_i         (ex0_is_bru),
    .op_i            (ex0_uop_q.sub_op),
    .rs1_i           (ex0_rs1_q),
    .rs2_i           (ex0_rs2_q),
    .imm_i           (ex0_uop_q.imm),
    .pc_i            (ex0_pc_q),
    .is_rvc_i        (ex0_uop_q.is_rvc),
    .pred_taken_i    (ex0_uop_q.pred_taken),
    .pred_target_i   (ex0_pred_tgt_q),
    .alloc_chkpt_i   (ex0_uop_q.alloc_chkpt),
    .chkpt_id_i      (ex0_uop_q.chkpt_id),
    .rob_idx_i       (ex0_uop_q.rob_idx),
    .ftq_idx_i       (ex0_uop_q.ftq_idx),
    .ftq_offset_i    (ex0_uop_q.ftq_offset),
    .link_val_o      (bru_link_val),
    .misalign_exc_o  (bru_misalign_exc),
    .misalign_tval_o (bru_misalign_tval),
    .redir_o         (bru_redir_comb)
  );

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      br_redir_valid_q   <= 1'b0;
      br_redir_mispred_q <= 1'b0;
    end else if (trap_flush_o.flush_valid) begin
      br_redir_valid_q   <= 1'b0;
      br_redir_mispred_q <= 1'b0;
    end else if (bru_redir_comb.valid && !ex0_killed) begin
      br_redir_valid_q   <= 1'b1;
      br_redir_mispred_q <= bru_redir_comb.mispred;
    end else begin
      br_redir_valid_q   <= 1'b0;
      br_redir_mispred_q <= 1'b0;
    end
  end

  always_ff @(posedge clk_i) begin
    if (!trap_flush_o.flush_valid && bru_redir_comb.valid && !ex0_killed) begin
      br_redir_pay_q <= bru_redir_comb;
    end
  end

  assign br_redir_o = br_redir_q;

  // CDB 0 Output
  always_comb begin
    cdb_wb[0]           = '0;
    cdb_wb[0].valid     = ex0_uop_q.valid && !ex0_killed;
    cdb_wb[0].rob_idx   = ex0_uop_q.rob_idx;
    cdb_wb[0].rd_en     = ex0_uop_q.rd_en && !bru_misalign_exc;
    cdb_wb[0].pd        = ex0_uop_q.pd;
    cdb_wb[0].data      = ex0_is_bru ? bru_link_val : alu0_res;
    cdb_wb[0].exc_valid = bru_misalign_exc;
    cdb_wb[0].exc_code  = EXC_INSN_MISALIGNED;
    cdb_wb[0].exc_tval  = bru_misalign_tval;
  end

  // Slot 1: ALU1 + MDU + CSR/SYS
  logic [31:0] alu1_res;
  cdb_wb_t     mdu_wb;
  logic        ex1_killed;
  assign ex1_killed = trap_flush_o.flush_valid ||
                      (br_redir_o.valid && br_redir_o.mispred &&
                       ((ex1_uop_q.br_dep_mask & br_redir_o.chkpt_mask) != 4'b0000));

  core_alu u_alu1 (
    .op_i  (ex1_uop_q.sub_op),
    .a_i   (ex1_rs1_q),
    .b_i   (ex1_uop_q.use_imm ? ex1_uop_q.imm : ex1_rs2_q),
    .pc_i  (ex1_pc_q),
    .res_o (alu1_res)
  );

  core_mdu u_mdu (
    .clk_i             (clk_i),
    .rst_ni            (rst_ni),
    .br_redir_i        (br_redir_o),
    .trap_flush_i      (trap_flush_o),
    .req_valid_i       (ex1_uop_q.valid && !ex1_killed && (ex1_uop_q.fu_cat == FU_MDU)),
    .req_op_i          (ex1_uop_q.sub_op[2:0]),
    .req_a_i           (ex1_rs1_q),
    .req_b_i           (ex1_rs2_q),
    .req_rob_idx_i     (ex1_uop_q.rob_idx),
    .req_rd_en_i       (ex1_uop_q.rd_en),
    .req_pd_i          (ex1_uop_q.pd),
    .req_br_dep_i      (ex1_uop_q.br_dep_mask),
    .busy_o            (mdu_busy),
    .div_almost_done_o (mdu_div_almost_done),
    .wkp_valid_o       (mdu_wkp_valid),
    .wkp_pd_o          (mdu_wkp_pd),
    .wb_o              (mdu_wb)
  );

  // CSR & System unit (ROB-head serialized)
  logic        csr_req_v;
  logic [31:0] csr_rdata;
  logic        csr_illegal;
  logic [31:0] trap_target_pc, mret_pc, sret_pc;
  logic        mret_illegal, sret_illegal, sfence_illegal, wfi_illegal;
  logic [1:0]  retire_cnt;
  logic        trap_valid, trap_is_irq, mret_valid, sret_valid;
  logic [3:0]  trap_cause;
  logic [31:0] trap_epc, trap_tval;

  assign csr_req_v = ex1_uop_q.valid && !ex1_killed && (ex1_uop_q.fu_cat == FU_CSR);

  core_csr #(.ENABLE_RVC(ENABLE_RVC)) u_csr (
    .clk_i            (clk_i),
    .rst_ni           (rst_ni),
    .mtime_i          (mtime_i),
    .irq_msip_i       (irq_msip_i),
    .irq_mtip_i       (irq_mtip_i),
    .irq_meip_i       (irq_meip_i),
    .irq_seip_i       (irq_seip_i),
    .retire_cnt_i     (retire_cnt),
    .csr_req_valid_i  (csr_req_v),
    .csr_op_i         (ex1_uop_q.sub_op[2:0]),
    .csr_addr_i       (ex1_uop_q.imm[11:0]),
    .csr_wdata_i      (ex1_uop_q.sub_op[2] ? {27'd0, ex1_uop_q.imm[20:16]} : ex1_rs1_q),
    .csr_rs1_nz_i     (ex1_uop_q.imm[24]),
    .csr_rdata_o      (csr_rdata),
    .csr_illegal_o    (csr_illegal),
    .trap_valid_i     (trap_valid),
    .trap_is_irq_i    (trap_is_irq),
    .trap_cause_i     (trap_cause),
    .trap_epc_i       (trap_epc),
    .trap_tval_i      (trap_tval),
    .mret_valid_i     (mret_valid),
    .sret_valid_i     (sret_valid),
    .trap_target_pc_o (trap_target_pc),
    .mret_pc_o        (mret_pc),
    .sret_pc_o        (sret_pc),
    .mret_illegal_o   (mret_illegal),
    .sret_illegal_o   (sret_illegal),
    .sfence_illegal_o (sfence_illegal),
    .wfi_illegal_o    (wfi_illegal),
    .csr_live_o       (csr_live_o)
  );

  assign slot0_trapping_wkp = ex0_uop_q.valid && !ex0_killed && (ex0_uop_q.fu_cat == FU_BRU) &&
                              bru_misalign_exc && ex0_uop_q.rd_en;
  assign slot1_trapping_wkp = ex1_uop_q.valid && !ex1_killed && (ex1_uop_q.fu_cat == FU_CSR) &&
                              csr_illegal && ex1_uop_q.rd_en;

  // System execution decode -> ROB handshake & CDB 1 mux
  logic                  sys_exec_v;
  logic                  sys_do_mret, sys_do_sret, sys_do_sfence, sys_do_fencei, sys_flush_next;
  logic [1:0]            sys_sfence_scope;
  logic [CORE_ASID_W-1:0] sys_sfence_asid;
  logic [19:0]           sys_sfence_vaddr;

  always_comb begin
    sys_exec_v       = 1'b0;
    sys_do_mret      = 1'b0;
    sys_do_sret      = 1'b0;
    sys_do_sfence    = 1'b0;
    sys_do_fencei    = 1'b0;
    sys_flush_next   = 1'b0;
    sys_sfence_scope = ex1_uop_q.imm[1:0];
    sys_sfence_asid  = ex1_rs2_q[CORE_ASID_W-1:0];
    sys_sfence_vaddr = ex1_rs1_q[31:12];

    cdb_wb[1] = '0;

    if (mdu_wb.valid) begin
      cdb_wb[1].valid   = mdu_wb.valid;
      cdb_wb[1].rob_idx = mdu_wb.rob_idx;
      cdb_wb[1].rd_en   = mdu_wb.rd_en;
      cdb_wb[1].pd      = mdu_wb.pd;
      cdb_wb[1].data    = mdu_wb.data;
    end else if (ex1_uop_q.valid && !ex1_killed && (ex1_uop_q.fu_cat != FU_MDU)) begin
      cdb_wb[1].valid   = 1'b1;
      cdb_wb[1].rob_idx = ex1_uop_q.rob_idx;
      cdb_wb[1].rd_en   = ex1_uop_q.rd_en;
      cdb_wb[1].pd      = ex1_uop_q.pd;

      if (ex1_uop_q.fu_cat == FU_ALU) begin
        cdb_wb[1].data = alu1_res;
      end else if (ex1_uop_q.fu_cat == FU_CSR) begin
        if (csr_illegal) begin
          cdb_wb[1].rd_en = 1'b0;
        end else begin
          cdb_wb[1].data = csr_rdata;
          // Flush pipeline after any CSR write so satp/mstatus/sstatus take immediate effect
          if ((ex1_uop_q.sub_op[1:0] == 2'b01) || ex1_uop_q.imm[24]) begin
            sys_exec_v     = 1'b1;
            sys_flush_next = 1'b1;
          end
        end
      end else if (ex1_uop_q.fu_cat == FU_SYS) begin
        cdb_wb[1].rd_en = 1'b0;
        case (ex1_uop_q.sub_op)
          4'd4: begin // MRET
            if (!mret_illegal) begin
              sys_exec_v  = 1'b1;
              sys_do_mret = 1'b1;
            end
          end
          4'd5: begin // SRET
            if (!sret_illegal) begin
              sys_exec_v  = 1'b1;
              sys_do_sret = 1'b1;
            end
          end
          4'd9: begin // FENCE.I
            sys_exec_v    = 1'b1;
            sys_do_fencei = 1'b1;
          end
          4'd10: begin // SFENCE.VMA
            if (!sfence_illegal) begin
              sys_exec_v    = 1'b1;
              sys_do_sfence = 1'b1;
            end
          end
          default: begin end
        endcase
      end
    end

    // Decouple CDB1 exc_valid/exc_code from mdu_wb.valid (mdu_wb never raises exceptions, and
    // ROB-head serialized CSR/SYS can never coincide with mdu_wb.valid -> severs u_mdu -> u_rob!)
    if (ex1_uop_q.valid && !ex1_killed) begin
      if (ex1_uop_q.fu_cat == FU_CSR) begin
        if (csr_illegal) begin
          cdb_wb[1].exc_valid = 1'b1;
          cdb_wb[1].exc_code  = EXC_ILLEGAL_INSN;
          cdb_wb[1].exc_tval  = {ex1_uop_q.imm[11:0], ex1_uop_q.imm[20:16],
                                 ex1_uop_q.sub_op[2:0], ex1_uop_q.imm[29:25], 7'b1110011};
        end
      end else if (ex1_uop_q.fu_cat == FU_SYS) begin
        case (ex1_uop_q.sub_op)
          4'd2: begin // ECALL
            cdb_wb[1].exc_valid = 1'b1;
            cdb_wb[1].exc_code  = (csr_live_o.priv == PRIV_U) ? EXC_ECALL_U :
                                  (csr_live_o.priv == PRIV_S) ? EXC_ECALL_S : EXC_ECALL_M;
          end
          4'd3: begin // EBREAK
            cdb_wb[1].exc_valid = 1'b1;
            cdb_wb[1].exc_code  = EXC_BREAKPOINT;
          end
          4'd4: begin // MRET
            if (mret_illegal) begin
              cdb_wb[1].exc_valid = 1'b1;
              cdb_wb[1].exc_code  = EXC_ILLEGAL_INSN;
              cdb_wb[1].exc_tval  = 32'h3020_0073;
            end
          end
          4'd5: begin // SRET
            if (sret_illegal) begin
              cdb_wb[1].exc_valid = 1'b1;
              cdb_wb[1].exc_code  = EXC_ILLEGAL_INSN;
              cdb_wb[1].exc_tval  = 32'h1020_0073;
            end
          end
          4'd6: begin // WFI
            if (wfi_illegal) begin
              cdb_wb[1].exc_valid = 1'b1;
              cdb_wb[1].exc_code  = EXC_ILLEGAL_INSN;
              cdb_wb[1].exc_tval  = 32'h1050_0073;
            end
          end
          4'd10: begin // SFENCE.VMA
            if (sfence_illegal) begin
              cdb_wb[1].exc_valid = 1'b1;
              cdb_wb[1].exc_code  = EXC_ILLEGAL_INSN;
              cdb_wb[1].exc_tval  = {7'b0001001, ex1_uop_q.imm[11:7], ex1_uop_q.imm[6:2],
                                     3'b000, 5'd0, 7'b1110011};
            end
          end
          default: begin end
        endcase
      end
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (rst_ni && mdu_wb.valid && ex1_uop_q.valid && !ex1_killed &&
        ((ex1_uop_q.fu_cat == FU_CSR) || (ex1_uop_q.fu_cat == FU_SYS))) begin
      $fatal(1, "core_midend_backend: mdu_wb.valid overlapped serialized CSR/SYS in EX1!");
    end
  end
`endif

  // CDB 2 from MemBlock
  assign cdb_wb[2] = mem_wb_i;

  // ==========================================================================
  // 5B. Flopped pred-lab rv32_digest_10b Writeback Tap to BPU DataSC (13 wires)
  //     Priority: MEM Load (cdb_wb[2]) > ALU0 (cdb_wb[0]) > ALU1/MDU/CSR (cdb_wb[1])
  // ==========================================================================
  function automatic logic [9:0] rv32_digest_10b(input logic [31:0] v32);
    logic        is_zero;
    logic        sign32;
    logic [31:0] mag32;
    logic [1:0]  qclz2;
    is_zero = (v32 == 32'd0);
    sign32  = v32[31];
    mag32   = sign32 ? ~v32 : v32;
    if (~|mag32[31:6])       qclz2 = 2'd3;
    else if (~|mag32[31:16]) qclz2 = 2'd2;
    else if (~|mag32[31:28]) qclz2 = 2'd1;
    else                     qclz2 = 2'd0;
    rv32_digest_10b = {is_zero, sign32, qclz2, v32[5:0]};
  endfunction

  logic        wb_tap_v2, wb_tap_v0, wb_tap_v1;
  logic        wb_tap_any;
  logic        wb_tap_is_load;
  logic        wb_tap_is_a0;
  logic [31:0] wb_tap_raw;
  logic [9:0]  wb_tap_dig;

  logic        bpu_wb_dig_valid_q;
  logic        bpu_wb_dig_is_load_q;
  logic        bpu_wb_dig_is_a0_q;
  logic [9:0]  bpu_wb_dig_data_q;

  assign wb_tap_v2 = cdb_wb[2].valid && cdb_wb[2].rd_en && !cdb_wb[2].exc_valid &&
                     (cdb_wb[2].pd != {CORE_PRF_W{1'b0}});
  assign wb_tap_v0 = cdb_wb[0].valid && cdb_wb[0].rd_en && !cdb_wb[0].exc_valid &&
                     (cdb_wb[0].pd != {CORE_PRF_W{1'b0}});
  assign wb_tap_v1 = cdb_wb[1].valid && cdb_wb[1].rd_en && !cdb_wb[1].exc_valid &&
                     (cdb_wb[1].pd != {CORE_PRF_W{1'b0}});

  always_comb begin
    wb_tap_any     = wb_tap_v2 || wb_tap_v0 || wb_tap_v1;
    wb_tap_is_load = 1'b0;
    wb_tap_is_a0   = 1'b0;
    wb_tap_raw     = 32'd0;
    if (wb_tap_v2) begin
      wb_tap_is_load = 1'b1;
      wb_tap_raw     = cdb_wb[2].data;
    end else if (wb_tap_v0) begin
      wb_tap_is_a0   = (ex0_uop_q.arch_rd == 5'd10);
      wb_tap_raw     = cdb_wb[0].data;
    end else if (wb_tap_v1) begin
      wb_tap_is_a0   = (!mdu_wb.valid && (ex1_uop_q.arch_rd == 5'd10));
      wb_tap_raw     = cdb_wb[1].data;
    end
    wb_tap_dig = rv32_digest_10b(wb_tap_raw);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bpu_wb_dig_valid_q <= 1'b0;
    end else begin
      bpu_wb_dig_valid_q <= wb_tap_any;
    end
  end

  always_ff @(posedge clk_i) begin
    if (wb_tap_any) begin
      bpu_wb_dig_is_load_q <= wb_tap_is_load;
      bpu_wb_dig_is_a0_q   <= wb_tap_is_a0;
      bpu_wb_dig_data_q    <= wb_tap_dig;
    end
  end

  assign bpu_wb_dig_valid_o   = bpu_wb_dig_valid_q;
  assign bpu_wb_dig_is_load_o = bpu_wb_dig_is_load_q;
  assign bpu_wb_dig_is_a0_o   = bpu_wb_dig_is_a0_q;
  assign bpu_wb_dig_data_o    = bpu_wb_dig_data_q;

  // ==========================================================================
  // 6. 32-Entry Reorder Buffer & 2-Wide Commit
  // ==========================================================================
  logic [1:0][CORE_FTQ_W-1:0] rob_ftq_idx;
  logic [1:0][30:0]           rob_ftq_start;

  assign ftq_pc_idx_o[2]  = rob_ftq_idx[0];
  assign ftq_pc_idx_o[3]  = rob_ftq_idx[1];
  assign rob_ftq_start[0] = ftq_pc_start_i[2];
  assign rob_ftq_start[1] = ftq_pc_start_i[3];

  core_rob u_rob (
    .clk_i               (clk_i),
    .rst_ni              (rst_ni),
    .disp_valid_i        (disp_valid),
    .disp_uop_i          (disp_uop),
    .disp_raw_inst_i     (disp_raw_inst),
    .disp_exc_hi_i       (disp_exc_hi),
    .rob_free_cnt_o      (rob_free_cnt),
    .rob_head_idx_o      (rob_head_idx_o),
    .rob_tail_idx_o      (rob_tail_idx),
    .cdb_wb_i            (cdb_wb),
    .br_redir_i          (br_redir_o),
    .sys_exec_valid_i    (sys_exec_v),
    .sys_exec_rob_idx_i  (ex1_uop_q.rob_idx),
    .sys_do_mret_i       (sys_do_mret),
    .sys_do_sret_i       (sys_do_sret),
    .sys_do_sfence_i     (sys_do_sfence),
    .sys_sfence_scope_i  (sys_sfence_scope),
    .sys_sfence_asid_i   (sys_sfence_asid),
    .sys_sfence_vaddr_i  (sys_sfence_vaddr),
    .sys_do_fencei_i     (sys_do_fencei),
    .sys_flush_next_pc_i (sys_flush_next),
    .fencei_done_i       (fencei_done_i),
    .csr_live_i          (csr_live_o),
    .trap_target_pc_i    (trap_target_pc),
    .mret_pc_i           (mret_pc),
    .sret_pc_i           (sret_pc),
    .ftq_pc_idx_o        (rob_ftq_idx),
    .ftq_pc_start_i      (rob_ftq_start),
    .comm_valid_o        (comm_valid_o),
    .comm_rd_en_o        (comm_rd_en),
    .comm_arch_rd_o      (comm_arch_rd),
    .comm_pd_o           (comm_pd),
    .comm_old_pd_o       (comm_old_pd),
    .comm_ftq_end_o      (comm_ftq_end_o),
    .comm_ftq_idx_o      (comm_ftq_idx_o),
    .comm_br_taken_o     (comm_br_taken_o),
    .comm_br_mispred_o   (comm_br_mispred_o),
    .comm_target_pc_o    (comm_target_pc_o),
    .comm_store_valid_o  (comm_store_valid_o),
    .comm_sq_idx_o       (comm_sq_idx_o),
    .comm_load_valid_o   (comm_load_valid_o),
    .comm_lq_idx_o       (comm_lq_idx_o),
    .retire_cnt_o        (retire_cnt),
    .trap_valid_o        (trap_valid),
    .trap_is_irq_o       (trap_is_irq),
    .trap_cause_o        (trap_cause),
    .trap_epc_o          (trap_epc),
    .trap_tval_o         (trap_tval),
    .mret_valid_o        (mret_valid),
    .sret_valid_o        (sret_valid),
    .trap_flush_o        (trap_flush_o),
    .rvfi_mem_valid_i    (rvfi_mem_valid_i),
    .rvfi_mem_rob_idx_i  (rvfi_mem_rob_idx_i),
    .rvfi_mem_addr_i     (rvfi_mem_addr_i),
    .rvfi_mem_rmask_i    (rvfi_mem_rmask_i),
    .rvfi_mem_wmask_i    (rvfi_mem_wmask_i),
    .rvfi_mem_rdata_i    (rvfi_mem_rdata_i),
    .rvfi_mem_wdata_i    (rvfi_mem_wdata_i),
    .rvfi_o              (rvfi_o)
  );

endmodule
