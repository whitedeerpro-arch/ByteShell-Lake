// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR):
// Standard IEEE 1800.2 / UVM 1.2 Virtual Interface for core_midend_backend

`timescale 1ns/1ps

interface backend_if (input logic clk_i);

  localparam int FTQ_W  = 4;
  localparam int ROB_W  = 5;
  localparam int PRF_W  = 6;
  localparam int LQ_W   = 3;
  localparam int SQ_W   = 3;
  localparam int ASID_W = 9;

  // Reset
  logic                    rst_ni;

  // 2-wide IBuffer delivery (Lane 0 & Lane 1)
  logic                    ib0_valid_i;
  logic [31:0]             ib0_inst_i;
  logic                    ib0_is_rvc_i;
  logic [FTQ_W-1:0]        ib0_ftq_idx_i;
  logic [1:0]              ib0_ftq_off_i;
  logic                    ib0_is_ftq_end_i;
  logic                    ib0_pred_taken_i;
  logic                    ib0_exc_valid_i;
  logic [3:0]              ib0_exc_code_i;
  logic                    ib0_exc_hi_i;

  logic                    ib1_valid_i;
  logic [31:0]             ib1_inst_i;
  logic                    ib1_is_rvc_i;
  logic [FTQ_W-1:0]        ib1_ftq_idx_i;
  logic [1:0]              ib1_ftq_off_i;
  logic                    ib1_is_ftq_end_i;
  logic                    ib1_pred_taken_i;
  logic                    ib1_exc_valid_i;
  logic [3:0]              ib1_exc_code_i;
  logic                    ib1_exc_hi_i;

  logic [1:0]              ibuf_ready_o;

  // FTQ PC offload (4 ports) & EX0 predicted target
  logic [3:0][FTQ_W-1:0]   ftq_pc_idx_o;
  logic [3:0][30:0]        ftq_pc_start_i;
  logic [30:0]             ftq_ex0_pred_tgt_i;

  // 1-cycle Branch Redirect / Resolution (br_redir_t)
  logic                    br_valid_o;
  logic                    br_mispred_o;
  logic [1:0]              br_chkpt_id_o;
  logic [3:0]              br_chkpt_mask_o;
  logic [ROB_W-1:0]        br_rob_idx_o;
  logic [FTQ_W-1:0]        br_ftq_idx_o;
  logic [1:0]              br_ftq_offset_o;
  logic                    br_is_rvc_o;
  logic [2:0]              br_cfi_type_o;
  logic                    br_actual_taken_o;
  logic [31:0]             br_target_pc_o;

  // Global ROB-head Trap / CSR / SFENCE.VMA / FENCE.I Flush (trap_flush_t)
  logic                    trap_flush_valid_o;
  logic [31:0]             trap_flush_pc_o;
  logic                    trap_sfence_valid_o;
  logic [1:0]              trap_sfence_scope_o;
  logic [ASID_W-1:0]       trap_sfence_asid_o;
  logic [19:0]             trap_sfence_vaddr_o;
  logic                    trap_fencei_valid_o;

  // 2-wide Commit training outputs
  logic [1:0]              comm_valid_o;
  logic [1:0]              comm_ftq_end_o;
  logic [1:0][FTQ_W-1:0]   comm_ftq_idx_o;
  logic [1:0]              comm_br_taken_o;
  logic [1:0]              comm_br_mispred_o;
  logic [1:0][30:0]        comm_target_pc_o;

  // MemBlock Allocation, Issue, Writeback & Commit Interface
  logic [1:0]              mem_alloc_valid_o;
  logic [1:0]              mem_alloc_load_o;
  logic [1:0]              mem_alloc_store_o;
  logic [3:0]              mem_alloc_br_dep0_o;
  logic [3:0]              mem_alloc_br_dep1_o;
  logic [LQ_W:0]           lq_free_cnt_i;
  logic [SQ_W:0]           sq_free_cnt_i;
  logic [1:0][LQ_W-1:0]    alloc_lq_idx_i;
  logic [1:0][SQ_W-1:0]    alloc_sq_idx_i;

  logic                    mem_iss_valid_o;
  logic [3:0]              mem_iss_op_o;
  logic [3:0]              mem_iss_amo_o;
  logic                    mem_iss_is_store_o;
  logic                    mem_iss_is_load_o;
  logic                    mem_iss_is_serial_o;
  logic [31:0]             mem_iss_base_o;
  logic [31:0]             mem_iss_sdata_o;
  logic [31:0]             mem_iss_imm_o;
  logic [ROB_W-1:0]        mem_iss_rob_idx_o;
  logic [PRF_W-1:0]        mem_iss_pd_o;
  logic                    mem_iss_rd_en_o;
  logic [LQ_W-1:0]         mem_iss_lq_idx_o;
  logic [SQ_W-1:0]         mem_iss_sq_idx_o;
  logic [3:0]              mem_iss_br_dep_o;
  logic                    mem_iss_ready_i;
  logic [ROB_W-1:0]        rob_head_idx_o;

  logic                    mem_wb_valid_i;
  logic [ROB_W-1:0]        mem_wb_rob_idx_i;
  logic                    mem_wb_rd_en_i;
  logic [PRF_W-1:0]        mem_wb_pd_i;
  logic [31:0]             mem_wb_data_i;
  logic                    mem_wb_exc_valid_i;
  logic [3:0]              mem_wb_exc_code_i;
  logic [31:0]             mem_wb_exc_tval_i;
  logic                    mem_wkp_valid_i;
  logic [PRF_W-1:0]        mem_wkp_pd_i;

  logic                    comm_store_valid_o;
  logic [SQ_W-1:0]         comm_sq_idx_o;
  logic [1:0]              comm_load_valid_o;
  logic [1:0][LQ_W-1:0]    comm_lq_idx_o;
  logic                    sq_empty_i;
  logic                    fencei_done_i;

  // External CLINT/PLIC interrupts & timer
  logic [63:0]             mtime_i;
  logic                    irq_msip_i;
  logic                    irq_mtip_i;
  logic                    irq_meip_i;
  logic                    irq_seip_i;

  // Live CSR export (csr_live_t)
  logic [1:0]              csr_priv_o;
  logic [31:0]             csr_satp_o;
  logic                    csr_mprv_o;
  logic [1:0]              csr_mpp_o;
  logic                    csr_sum_o;
  logic                    csr_mxr_o;
  logic                    csr_tvm_o;
  logic                    csr_tw_o;
  logic                    csr_tsr_o;
  logic                    csr_irq_pending_o;
  logic [3:0]              csr_irq_cause_o;
  logic                    csr_irq_to_s_o;

  // 2-Slot RVFI Commit Observation
  logic                    rvfi0_valid_o;
  logic [63:0]             rvfi0_order_o;
  logic [31:0]             rvfi0_insn_o;
  logic                    rvfi0_trap_o;
  logic                    rvfi0_intr_o;
  logic [1:0]              rvfi0_mode_o;
  logic [4:0]              rvfi0_rd_addr_o;
  logic [31:0]             rvfi0_rd_wdata_o;
  logic [31:0]             rvfi0_pc_rdata_o;
  logic [31:0]             rvfi0_pc_wdata_o;

  logic                    rvfi1_valid_o;
  logic [63:0]             rvfi1_order_o;
  logic [31:0]             rvfi1_insn_o;
  logic                    rvfi1_trap_o;
  logic                    rvfi1_intr_o;
  logic [1:0]              rvfi1_mode_o;
  logic [4:0]              rvfi1_rd_addr_o;
  logic [31:0]             rvfi1_rd_wdata_o;
  logic [31:0]             rvfi1_pc_rdata_o;
  logic [31:0]             rvfi1_pc_wdata_o;

  // Synchronous driver clocking block
  clocking drv_cb @(posedge clk_i);
    default input #1step output #1ns;
    output ib0_valid_i, ib0_inst_i, ib0_is_rvc_i, ib0_ftq_idx_i, ib0_ftq_off_i;
    output ib0_is_ftq_end_i, ib0_pred_taken_i, ib0_exc_valid_i, ib0_exc_code_i, ib0_exc_hi_i;
    output ib1_valid_i, ib1_inst_i, ib1_is_rvc_i, ib1_ftq_idx_i, ib1_ftq_off_i;
    output ib1_is_ftq_end_i, ib1_pred_taken_i, ib1_exc_valid_i, ib1_exc_code_i, ib1_exc_hi_i;
    output lq_free_cnt_i, sq_free_cnt_i, alloc_lq_idx_i, alloc_sq_idx_i;
    output mem_iss_ready_i, sq_empty_i, fencei_done_i;
    output mem_wb_valid_i, mem_wb_rob_idx_i, mem_wb_rd_en_i, mem_wb_pd_i, mem_wb_data_i;
    output mem_wb_exc_valid_i, mem_wb_exc_code_i, mem_wb_exc_tval_i;
    output mem_wkp_valid_i, mem_wkp_pd_i;
    output mtime_i, irq_msip_i, irq_mtip_i, irq_meip_i, irq_seip_i;

    input  ibuf_ready_o, br_valid_o, br_mispred_o, br_chkpt_mask_o, br_ftq_idx_o, br_target_pc_o;
    input  trap_flush_valid_o, trap_flush_pc_o, trap_sfence_valid_o, trap_fencei_valid_o;
    input  comm_valid_o, comm_ftq_end_o, comm_store_valid_o, comm_sq_idx_o, comm_load_valid_o;
    input  mem_alloc_valid_o, mem_alloc_load_o, mem_alloc_store_o;
    input  mem_alloc_br_dep0_o, mem_alloc_br_dep1_o;
    input  mem_iss_valid_o, mem_iss_op_o, mem_iss_amo_o, mem_iss_base_o, mem_iss_sdata_o;
    input  mem_iss_imm_o, mem_iss_rob_idx_o, mem_iss_pd_o, mem_iss_rd_en_o, mem_iss_sq_idx_o;
    input  mem_iss_br_dep_o, csr_priv_o, csr_satp_o, csr_irq_pending_o;
    input  rvfi0_valid_o, rvfi1_valid_o;
  endclocking

  // Synchronous passive monitor clocking block
  clocking mon_cb @(posedge clk_i);
    default input #1step output #1ns;
    input  rst_ni;
    input  ib0_valid_i, ib0_inst_i, ib0_is_rvc_i, ib0_exc_valid_i, ib0_exc_hi_i;
    input  ib1_valid_i, ib1_inst_i, ib1_is_rvc_i, ib1_exc_valid_i, ib1_exc_hi_i;
    input  ibuf_ready_o;
    input  br_valid_o, br_mispred_o, br_chkpt_id_o, br_chkpt_mask_o, br_rob_idx_o;
    input  br_ftq_idx_o, br_ftq_offset_o, br_is_rvc_o, br_cfi_type_o, br_actual_taken_o, br_target_pc_o;
    input  trap_flush_valid_o, trap_flush_pc_o, trap_sfence_valid_o, trap_sfence_scope_o;
    input  trap_sfence_asid_o, trap_sfence_vaddr_o, trap_fencei_valid_o;
    input  comm_valid_o, comm_ftq_end_o, comm_store_valid_o, comm_load_valid_o;
    input  mem_iss_valid_o, mem_iss_op_o, mem_iss_is_load_o, mem_iss_is_store_o, mem_iss_is_serial_o;
    input  mem_iss_ready_i, sq_empty_i, fencei_done_i;
    input  irq_msip_i, irq_mtip_i, irq_meip_i, irq_seip_i;
    input  csr_priv_o, csr_satp_o, csr_mprv_o, csr_mpp_o, csr_sum_o, csr_mxr_o;
    input  csr_tvm_o, csr_tw_o, csr_tsr_o, csr_irq_pending_o, csr_irq_cause_o, csr_irq_to_s_o;
    input  rvfi0_valid_o, rvfi0_order_o, rvfi0_insn_o, rvfi0_trap_o, rvfi0_intr_o;
    input  rvfi0_mode_o, rvfi0_rd_addr_o, rvfi0_rd_wdata_o, rvfi0_pc_rdata_o, rvfi0_pc_wdata_o;
    input  rvfi1_valid_o, rvfi1_order_o, rvfi1_insn_o, rvfi1_trap_o, rvfi1_intr_o;
    input  rvfi1_mode_o, rvfi1_rd_addr_o, rvfi1_rd_wdata_o, rvfi1_pc_rdata_o, rvfi1_pc_wdata_o;
  endclocking

  // ==========================================================================
  // Protocol & Architectural Invariant SVA Assertions
  // ==========================================================================
  property p_ctrl_known;
    @(posedge clk_i) disable iff (!rst_ni)
      (!$isunknown(ibuf_ready_o) && !$isunknown(br_valid_o) &&
       !$isunknown(trap_flush_valid_o) && !$isunknown(rvfi0_valid_o) &&
       !$isunknown(rvfi1_valid_o));
  endproperty
  a_ctrl_known: assert property (p_ctrl_known)
    else $error("[backend_if] Unknown X/Z on top-level control outputs!");

  // Slot 1 cannot commit without Slot 0
  property p_rvfi1_requires_rvfi0;
    @(posedge clk_i) disable iff (!rst_ni)
      rvfi1_valid_o |-> (rvfi0_valid_o && !rvfi0_trap_o && !rvfi0_intr_o);
  endproperty
  a_rvfi1_requires_rvfi0: assert property (p_rvfi1_requires_rvfi0)
    else $error("[backend_if] rvfi1_valid_o asserted without clean rvfi0_valid_o!");

  // BUG-05 structural invariant: 2-wide commit must be suppressed while irq_pending is asserted
  property p_no_dual_commit_during_irq_pending;
    @(posedge clk_i) disable iff (!rst_ni)
      csr_irq_pending_o |-> !rvfi1_valid_o;
  endproperty
  a_no_dual_commit_during_irq_pending: assert property (p_no_dual_commit_during_irq_pending)
    else $error("[backend_if] BUG-05 violation: dual commit occurred while csr_irq_pending_o==1!");

  // Hardwired x0 architectural invariant on both RVFI commit lanes
  property p_rvfi_x0_zero;
    @(posedge clk_i) disable iff (!rst_ni)
      ((rvfi0_valid_o && (rvfi0_rd_addr_o == 5'd0)) |-> (rvfi0_rd_wdata_o == 32'd0)) and
      ((rvfi1_valid_o && (rvfi1_rd_addr_o == 5'd0)) |-> (rvfi1_rd_wdata_o == 32'd0));
  endproperty
  a_rvfi_x0_zero: assert property (p_rvfi_x0_zero)
    else $error("[backend_if] RVFI x0 writeback non-zero!");

  // SFENCE.VMA broadcast must always accompany global trap_flush_valid_o
  property p_sfence_implies_flush;
    @(posedge clk_i) disable iff (!rst_ni)
      trap_sfence_valid_o |-> trap_flush_valid_o;
  endproperty
  a_sfence_implies_flush: assert property (p_sfence_implies_flush)
    else $error("[backend_if] trap_sfence_valid_o asserted without trap_flush_valid_o!");

  // Privilege mode encoding must never take illegal 2'b10
  property p_priv_legal;
    @(posedge clk_i) disable iff (!rst_ni)
      (csr_priv_o != 2'b10);
  endproperty
  a_priv_legal: assert property (p_priv_legal)
    else $error("[backend_if] Illegal privilege mode 2'b10 observed on csr_priv_o!");

endinterface
