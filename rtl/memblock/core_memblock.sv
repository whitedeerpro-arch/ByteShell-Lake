// SPDX-License-Identifier: MIT
// CoreKernel-O2 Out-of-Order Memory Subsystem (core_memblock)
//
// Integrates:
//   - Parameterized L1 iTLB (ITLB_ENTRIES: 0/2/4/8/16, exported to core_ifu)
//   - Parameterized L1 dTLB (DTLB_ENTRIES: 0/2/4/8/16)
//   - Shared abortable 3-state Sv32 PTW (core_ptw) with coherent SQ-snoop ->
//     L1 D-Cache PTE read path (100% coherent with dirty D$ page tables!)
//   - 4 KB 2-way VIPT Write-Back L1 D-Cache (core_dcache) with 1-entry
//     non-blocking MSHR (Hit-Under-Miss), CLEAN_ALL (FENCE.I), and AMO RMW
//   - 8-entry Circular Load Queue (LQ) + 8-entry Circular Store Queue (SQ)
//     with full-coverage STLF, partial-overlap stall, and 1-cycle branch
//     mispredict tail rollback
//   - ROB-head serialized LR.W / SC.W / AMO* atomic engine & Uncached MMIO path
//   - Pipeline: EX2 (AGU) -> M1 (dTLB + PMA + SQ CAM + D$ S0) -> S1 -> M2 (S2 + WB)
//   - Yosys 0.38 + Verilator 4.028 + VCS 2018.09 triple-tool compatible.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module core_memblock #(
  parameter int ITLB_ENTRIES = CORE_ITLB_DEF,
  parameter int DTLB_ENTRIES = CORE_DTLB_DEF
) (
  input  logic                          clk_i,
  input  logic                          rst_ni,
  input  csr_live_t                     csr_live_i,
  input  br_redir_t                     br_redir_i,
  input  trap_flush_t                   trap_flush_i,

  // --------------------------------------------------------------------------
  // iTLB Client Ports (for core_ifu)
  // --------------------------------------------------------------------------
  input  logic                          itlb_req_valid_i,
  input  logic [31:0]                   itlb_req_vaddr_i,
  output logic                          itlb_rsp_hit_o,
  output logic [31:0]                   itlb_rsp_paddr_o,
  output logic                          itlb_rsp_fault_o,
  output logic                          itlb_rsp_access_fault_o,
  output logic                          itlb_ptw_busy_o,

  // --------------------------------------------------------------------------
  // Rename/Dispatch 2-Wide LQ/SQ Allocation
  // --------------------------------------------------------------------------
  input  mem_alloc_t [1:0]              alloc_i,
  output logic [3:0]                    lq_free_cnt_o,
  output logic [3:0]                    sq_free_cnt_o,
  output logic [1:0][CORE_LQ_W-1:0]     alloc_lq_idx_o,
  output logic [1:0][CORE_SQ_W-1:0]     alloc_sq_idx_o,

  // --------------------------------------------------------------------------
  // Slot 2 Issue from Backend
  // --------------------------------------------------------------------------
  input  mem_issue_t                    mem_iss_i,
  output logic                          mem_iss_ready_o,
  input  logic [CORE_ROB_W-1:0]         rob_head_idx_i,

  // --------------------------------------------------------------------------
  // Writeback & Non-Speculative Wakeup to Backend (CDB Slot 2)
  // --------------------------------------------------------------------------
  output cdb_wb_t                       mem_wb_o,
  output logic                          mem_wkp_valid_o,
  output logic [CORE_PRF_W-1:0]         mem_wkp_pd_o,

  // --------------------------------------------------------------------------
  // RVFI Memory Observation Sideband (for ROB/RVFI)
  // --------------------------------------------------------------------------
  output logic [CORE_ROB_W-1:0]         rvfi_mem_rob_idx_o,
  output logic [31:0]                   rvfi_mem_addr_o,
  output logic [3:0]                    rvfi_mem_rmask_o,
  output logic [3:0]                    rvfi_mem_wmask_o,
  output logic [31:0]                   rvfi_mem_rdata_o,
  output logic [31:0]                   rvfi_mem_wdata_o,

  // --------------------------------------------------------------------------
  // Commit Notifications from ROB
  // --------------------------------------------------------------------------
  input  logic                          comm_store_valid_i,
  input  logic [CORE_SQ_W-1:0]          comm_sq_idx_i,
  input  logic [1:0]                    comm_load_valid_i,
  input  logic [1:0][CORE_LQ_W-1:0]     comm_lq_idx_i,

  // --------------------------------------------------------------------------
  // Fence / Sync Status
  // --------------------------------------------------------------------------
  output logic                          fencei_done_o,
  output logic                          sfence_done_o,
  output logic                          sq_empty_o,

  // --------------------------------------------------------------------------
  // Lower Physical Bus Interfaces (Burst RAM + Uncached MMIO)
  // --------------------------------------------------------------------------
  output mem_burst_req_t                dmem_req_o,
  input  logic                          dmem_req_ready_i,
  input  mem_burst_rsp_t                dmem_rsp_i,
  output logic                          dmem_rsp_ready_o,

  output mmio_req_t                     mmio_req_o,
  input  logic                          mmio_req_ready_i,
  input  mmio_rsp_t                     mmio_rsp_i
);

  // ==========================================================================
  // 1. Pure Combinational Helper Functions (Yosys-0.38 safe: no 'return')
  // ==========================================================================
  function automatic logic pma_is_ram(input logic [31:0] addr);
    pma_is_ram = (addr[31] == 1'b1) && (addr <= SOC_RAM_END);
  endfunction

  function automatic logic pma_is_bootrom(input logic [31:0] addr);
    pma_is_bootrom = (addr >= SOC_BOOTROM_BASE) && (addr <= SOC_BOOTROM_END);
  endfunction

  function automatic logic pma_is_mmio_rw(input logic [31:0] addr);
    pma_is_mmio_rw =
      ((addr >= SOC_CLINT_BASE)    && (addr <= SOC_CLINT_END))    ||
      ((addr >= SOC_PLIC_BASE)     && (addr <= SOC_PLIC_END))     ||
      ((addr >= SOC_UART0_BASE)    && (addr <= SOC_UART0_END))    ||
      ((addr >= SOC_APBTIMER_BASE) && (addr <= SOC_APBTIMER_END)) ||
      ((addr >= SOC_SYSCON_BASE)   && (addr <= SOC_SYSCON_END));
  endfunction

  function automatic logic pma_is_mmio_r(input logic [31:0] addr);
    pma_is_mmio_r = pma_is_bootrom(addr) || pma_is_mmio_rw(addr);
  endfunction

  // Returns 1'b1 if Sv32 permission or A/D check FAULTS on a leaf PTE
  function automatic logic sv32_perm_fault(
    input logic [1:0] priv,
    input logic       mprv,
    input logic [1:0] mpp,
    input logic       sum,
    input logic       mxr,
    input logic       is_data,
    input logic       is_store,
    input logic [7:0] flags
  );
    logic [1:0] eff_p;
    logic       priv_ok;
    logic       rwx_ok;
    logic       ad_ok;
    begin
      eff_p = is_data ? (mprv ? mpp : priv) : priv;

      if (eff_p == PRIV_U) begin
        priv_ok = flags[4];
      end else begin
        priv_ok = is_data ? (!flags[4] || sum) : !flags[4];
      end

      if (!is_data) begin
        rwx_ok = flags[3];
      end else if (is_store) begin
        rwx_ok = flags[2];
      end else begin
        rwx_ok = flags[1] || (mxr && flags[3]);
      end

      ad_ok = flags[6] && (!is_data || !is_store || flags[7]);
      sv32_perm_fault = !(flags[0] && priv_ok && rwx_ok && ad_ok) || (1'b0 & flags[5]);
    end
  endfunction

  function automatic logic calc_misaligned(
    input logic [3:0] op,
    input logic [1:0] off
  );
    begin
      case (op)
        LSU_LH, LSU_LHU, LSU_SH:
          calc_misaligned = off[0];
        LSU_LW, LSU_SW, LSU_LR, LSU_SC, LSU_AMO:
          calc_misaligned = |off;
        default:
          calc_misaligned = 1'b0;
      endcase
    end
  endfunction

  function automatic logic [3:0] calc_byte_mask(
    input logic [3:0] op,
    input logic [1:0] off
  );
    begin
      case (op)
        LSU_LB, LSU_LBU, LSU_SB:
          calc_byte_mask = 4'b0001 << off;
        LSU_LH, LSU_LHU, LSU_SH:
          calc_byte_mask = off[1] ? 4'b1100 : 4'b0011;
        default:
          calc_byte_mask = 4'b1111;
      endcase
    end
  endfunction

  function automatic logic [31:0] align_store_data(
    input logic [3:0]  op,
    input logic [31:0] val
  );
    begin
      case (op)
        LSU_SB:  align_store_data = {4{val[7:0]}};
        LSU_SH:  align_store_data = {2{val[15:0]}};
        default: align_store_data = val;
      endcase
    end
  endfunction

  function automatic logic [31:0] load_extract(
    input logic [3:0]  op,
    input logic [1:0]  off,
    input logic [31:0] word
  );
    logic [7:0]  b;
    logic [15:0] h;
    begin
      case (off)
        2'd0: b = word[7:0];
        2'd1: b = word[15:8];
        2'd2: b = word[23:16];
        default: b = word[31:24];
      endcase
      h = off[1] ? word[31:16] : word[15:0];

      case (op)
        LSU_LB:  load_extract = {{24{b[7]}}, b};
        LSU_LBU: load_extract = {24'd0, b};
        LSU_LH:  load_extract = {{16{h[15]}}, h};
        LSU_LHU: load_extract = {16'd0, h};
        default: load_extract = word;
      endcase
    end
  endfunction

  // ==========================================================================
  // 2. Internal State Declarations (LQ, SQ, EX2->M1, PTW Arb, Atomic, MMIO, Fence)
  // ==========================================================================
  typedef enum logic [2:0] {
    LQ_ALLOC       = 3'd0,
    LQ_NEED_TLB    = 3'd1,
    LQ_WAIT_DISAMB = 3'd2,
    LQ_RD_SENT     = 3'd3,
    LQ_WAIT_MSHR   = 3'd4,
    LQ_WAIT_MMIO   = 3'd5,
    LQ_FAULT_WB    = 3'd6,
    LQ_DONE        = 3'd7
  } lq_state_e;

  typedef enum logic [1:0] {
    PTW_OWN_NONE = 2'd0,
    PTW_OWN_ITLB = 2'd1,
    PTW_OWN_LQ   = 2'd2,
    PTW_OWN_SQ   = 2'd3
  } ptw_own_e;

  typedef enum logic [1:0] {
    PR_IDLE      = 2'd0,
    PR_WAIT_DC   = 2'd1,
    PR_WAIT_MSHR = 2'd2,
    PR_RETRY_DC  = 2'd3
  } ptw_rd_state_e;

  typedef enum logic [2:0] {
    AE_IDLE         = 3'd0,
    AE_NEED_TLB     = 3'd1,
    AE_LR_RD        = 3'd2,
    AE_LR_WAIT_DC   = 3'd3,
    AE_LR_WAIT_MSHR = 3'd4,
    AE_WR_DC        = 3'd5,
    AE_AMO_WAIT_RSP = 3'd6,
    AE_WB           = 3'd7
  } ae_state_e;

  typedef enum logic [1:0] {
    FI_IDLE     = 2'd0,
    FI_DRAIN_SQ = 2'd1,
    FI_CLEAN_DC = 2'd2
  } fencei_state_e;

  // 8-Entry Load Queue (control reset, data payloads unreset -> compact dfxtp_2)
  logic [3:0]                lq_head_q, lq_tail_q;
  logic [7:0]                lq_valid_q;
  lq_state_e                 lq_state_q         [0:CORE_LQ_ENTRIES-1];
  logic [CORE_ROB_W-1:0]     lq_rob_idx_q       [0:CORE_LQ_ENTRIES-1];
  logic [CORE_BR_MASK_W-1:0] lq_br_mask_q       [0:CORE_LQ_ENTRIES-1];
  logic [7:0]                lq_older_sq_mask_q [0:CORE_LQ_ENTRIES-1];
  logic [CORE_PRF_W-1:0]     lq_pd_q            [0:CORE_LQ_ENTRIES-1];
  logic [7:0]                lq_rd_en_q;
  logic [3:0]                lq_op_q            [0:CORE_LQ_ENTRIES-1];
  logic [31:0]               lq_vaddr_q         [0:CORE_LQ_ENTRIES-1];
  logic [19:0]               lq_ppn_q           [0:CORE_LQ_ENTRIES-1];
  logic [3:0]                lq_rmask_q         [0:CORE_LQ_ENTRIES-1];
  logic [7:0]                lq_is_mmio_q;
  logic [3:0]                lq_exc_code_q      [0:CORE_LQ_ENTRIES-1];
  logic [2:0]                lq_replay_rr_q;

  // 8-Entry Store Queue (control reset, data payloads unreset -> compact dfxtp_2)
  logic [3:0]                sq_head_q, sq_tail_q;
  logic [7:0]                sq_valid_q;
  logic [7:0]                sq_committed_q;
  logic [7:0]                sq_addr_valid_q;
  logic [7:0]                sq_need_tlb_q;
  logic [7:0]                sq_wb_pend_q;
  logic [7:0]                sq_exc_q;
  logic [7:0]                sq_already_done_q;
  logic [CORE_ROB_W-1:0]     sq_rob_idx_q       [0:CORE_SQ_ENTRIES-1];
  logic [CORE_BR_MASK_W-1:0] sq_br_mask_q       [0:CORE_SQ_ENTRIES-1];
  logic [31:0]               sq_vaddr_q         [0:CORE_SQ_ENTRIES-1];
  logic [19:0]               sq_ppn_q           [0:CORE_SQ_ENTRIES-1];
  logic [31:0]               sq_data_q          [0:CORE_SQ_ENTRIES-1];
  logic [3:0]                sq_wstrb_q         [0:CORE_SQ_ENTRIES-1];
  logic [7:0]                sq_is_mmio_q;
  logic [3:0]                sq_exc_code_q      [0:CORE_SQ_ENTRIES-1];

  // EX2 (AGU) -> M1 Pipeline Register (breaks AGU adder from dTLB + SQ CAM!)
  logic                      m1_valid_q;
  logic [3:0]                m1_op_q;
  logic [3:0]                m1_amo_op_q;
  logic                      m1_is_store_q;
  logic                      m1_is_load_q;
  logic                      m1_is_atomic_q;
  logic [31:0]               m1_vaddr_q;
  logic [31:0]               m1_store_data_q;
  logic [3:0]                m1_byte_mask_q;
  logic                      m1_misaligned_q;
  logic [CORE_ROB_W-1:0]     m1_rob_idx_q;
  logic [CORE_PRF_W-1:0]     m1_pd_q;
  logic                      m1_rd_en_q;
  logic [CORE_LQ_W-1:0]      m1_lq_idx_q;
  logic [CORE_SQ_W-1:0]      m1_sq_idx_q;
  logic [CORE_BR_MASK_W-1:0] m1_br_mask_q;

  // PTW Ownership & Coherent PTE Reader State
  ptw_own_e                  ptw_owner_q;
  logic                      ptw_for_amo_q;
  logic [2:0]                ptw_idx_q;
  logic                      ptw_is_store_q;
  logic [31:0]               ptw_vaddr_q;

  ptw_rd_state_e             pr_state_q;
  logic [31:0]               pr_paddr_q;
  logic                      pr_imm_valid_q;
  logic [31:0]               pr_imm_rdata_q;
  logic                      pr_imm_err_q;

  // Atomic Engine (LR.W / SC.W / AMO* at ROB head) + Reservation Registers
  ae_state_e                 ae_state_q;
  logic [3:0]                ae_op_q;
  logic [3:0]                ae_amo_op_q;
  logic [CORE_ROB_W-1:0]     ae_rob_idx_q;
  logic [CORE_PRF_W-1:0]     ae_pd_q;
  logic                      ae_rd_en_q;
  logic [CORE_SQ_W-1:0]      ae_sq_idx_q;
  logic                      ae_has_sq_q;
  logic [CORE_LQ_W-1:0]      ae_lq_idx_q;
  logic                      ae_has_lq_q;
  logic [31:0]               ae_vaddr_q;
  logic [31:0]               ae_paddr_q;
  logic [31:0]               ae_wdata_q;
  logic [31:0]               ae_wb_data_q;
  logic [31:0]               ae_rvfi_rdata_q;
  logic [31:0]               ae_rvfi_wdata_q;
  logic [3:0]                ae_rvfi_rmask_q;
  logic [3:0]                ae_rvfi_wmask_q;
  logic                      ae_exc_valid_q;
  logic [3:0]                ae_exc_code_q;

  logic                      resv_valid_q;
  logic [29:0]               resv_paddr_q;

  // Uncached MMIO Channel State (1 outstanding transaction)
  logic                      mmio_busy_q;
  logic                      mmio_req_sent_q;
  logic                      mmio_is_load_q;
  logic [2:0]                mmio_lq_idx_q;
  logic [31:0]               mmio_addr_q;
  logic [31:0]               mmio_wdata_q;
  logic [3:0]                mmio_wstrb_q;
  logic                      mmio_wb_valid_q;
  logic [31:0]               mmio_wb_rdata_q;
  logic                      mmio_wb_err_q;
  logic [2:0]                mmio_wb_lq_idx_q;

  // Fence / SFENCE State
  fencei_state_e             fi_state_q;
  logic                      fencei_done_q;
  logic                      sfence_done_q;

  // ==========================================================================
  // 3. Submodule Interconnect Wires
  // ==========================================================================
  logic        sfence_fire;
  assign sfence_fire = trap_flush_i.sfence_valid && !sfence_done_q;

  // iTLB wires
  logic                   itlb_cam_hit;
  logic [31:0]            itlb_cam_paddr;
  logic                   itlb_cam_fault;
  logic                   itlb_cam_rewalk_unused;
  logic                   itlb_refill_valid;

  // dTLB wires
  logic                   dtlb_req_valid;
  logic [31:0]            dtlb_req_vaddr;
  logic                   dtlb_req_is_store;
  logic                   dtlb_hit;
  logic [31:0]            dtlb_paddr;
  logic                   dtlb_fault;
  logic                   dtlb_need_rewalk;
  logic                   dtlb_refill_valid;

  // PTW wires
  ptw_req_t               ptw_req;
  logic                   ptw_req_ready;
  logic                   ptw_kill;
  ptw_rsp_t               ptw_rsp;
  logic [CORE_ASID_W-1:0] ptw_rsp_asid;
  logic                   ptw_rsp_stale;
  logic                   ptw_mem_req_valid;
  logic                   ptw_mem_req_ready;
  logic [31:0]            ptw_mem_req_paddr;
  logic                   ptw_mem_rsp_valid;
  logic [31:0]            ptw_mem_rsp_rdata;
  logic                   ptw_mem_rsp_err;
  logic                   ptw_busy;
  logic                   ptw_cur_is_data_unused;
  logic [31:0]            ptw_cur_vaddr_unused;

  // D-Cache wires
  logic        dc_rd_req_valid;
  logic        dc_rd_req_ready;
  logic [31:0] dc_rd_req_paddr;
  logic [3:0]  dc_rd_req_id;
  logic        dc_rd_req_is_ptw;
  logic        dc_rd_kill_s1;
  logic        dc_rd_s1_valid;
  logic [3:0]  dc_rd_s1_id;
  logic        dc_rd_s1_is_ptw;
  logic        dc_rd_rsp_valid;
  logic        dc_rd_rsp_hit;
  logic        dc_rd_rsp_mshr_alloc;
  logic [31:0] dc_rd_rsp_rdata;
  logic [3:0]  dc_rd_rsp_id;
  logic        dc_rd_rsp_is_ptw;
  logic [31:0] dc_rd_rsp_paddr;

  logic        dc_wr_req_valid;
  logic        dc_wr_req_ready;
  logic [31:0] dc_wr_req_paddr;
  logic [31:0] dc_wr_req_wdata;
  logic [3:0]  dc_wr_req_wmask;
  logic        dc_wr_req_is_amo;
  logic [3:0]  dc_wr_req_amo_op;
  logic        dc_amo_rsp_valid;
  logic [31:0] dc_amo_rsp_rdata;
  logic [31:0] dc_amo_rsp_wdata;

  logic        dc_mshr_busy;
  logic        dc_mshr_done_valid;
  logic        dc_mshr_done_err;
  logic [26:0] dc_mshr_done_line;
  logic        dc_clean_all_req;
  logic        dc_clean_all_busy;
  logic        dc_clean_all_done;

  // ==========================================================================
  // 4. Submodule Instantiations (iTLB, dTLB, PTW, D-Cache)
  // ==========================================================================
  core_tlb #(
    .ENTRIES (ITLB_ENTRIES),
    .IS_DATA (1'b0)
  ) u_itlb (
    .clk_i             (clk_i),
    .rst_ni            (rst_ni),
    .csr_live_i        (csr_live_i),
    .req_valid_i       (itlb_req_valid_i),
    .req_vaddr_i       (itlb_req_vaddr_i),
    .req_is_store_i    (1'b0),
    .rsp_hit_o         (itlb_cam_hit),
    .rsp_paddr_o       (itlb_cam_paddr),
    .rsp_fault_o       (itlb_cam_fault),
    .rsp_need_rewalk_o (itlb_cam_rewalk_unused),
    .refill_valid_i    (itlb_refill_valid),
    .refill_vpn_i      (ptw_rsp.vpn),
    .refill_ppn_i      (ptw_rsp.ppn),
    .refill_asid_i     (ptw_rsp_asid),
    .refill_is_super_i (ptw_rsp.is_superpage),
    .refill_flags_i    (ptw_rsp.pte_flags),
    .sfence_valid_i    (sfence_fire),
    .sfence_scope_i    (trap_flush_i.sfence_scope),
    .sfence_asid_i     (trap_flush_i.sfence_asid),
    .sfence_vaddr_i    (trap_flush_i.sfence_vaddr)
  );

  core_tlb #(
    .ENTRIES (DTLB_ENTRIES),
    .IS_DATA (1'b1)
  ) u_dtlb (
    .clk_i             (clk_i),
    .rst_ni            (rst_ni),
    .csr_live_i        (csr_live_i),
    .req_valid_i       (dtlb_req_valid),
    .req_vaddr_i       (dtlb_req_vaddr),
    .req_is_store_i    (dtlb_req_is_store),
    .rsp_hit_o         (dtlb_hit),
    .rsp_paddr_o       (dtlb_paddr),
    .rsp_fault_o       (dtlb_fault),
    .rsp_need_rewalk_o (dtlb_need_rewalk),
    .refill_valid_i    (dtlb_refill_valid),
    .refill_vpn_i      (ptw_rsp.vpn),
    .refill_ppn_i      (ptw_rsp.ppn),
    .refill_asid_i     (ptw_rsp_asid),
    .refill_is_super_i (ptw_rsp.is_superpage),
    .refill_flags_i    (ptw_rsp.pte_flags),
    .sfence_valid_i    (sfence_fire),
    .sfence_scope_i    (trap_flush_i.sfence_scope),
    .sfence_asid_i     (trap_flush_i.sfence_asid),
    .sfence_vaddr_i    (trap_flush_i.sfence_vaddr)
  );

  core_ptw u_ptw (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .req_i           (ptw_req),
    .req_asid_i      (csr_live_i.satp[30:22]),
    .req_ready_o     (ptw_req_ready),
    .kill_i          (ptw_kill),
    .sfence_i        (sfence_fire),
    .rsp_o           (ptw_rsp),
    .rsp_asid_o      (ptw_rsp_asid),
    .rsp_stale_o     (ptw_rsp_stale),
    .mem_req_valid_o (ptw_mem_req_valid),
    .mem_req_ready_i (ptw_mem_req_ready),
    .mem_req_paddr_o (ptw_mem_req_paddr),
    .mem_rsp_valid_i (ptw_mem_rsp_valid),
    .mem_rsp_rdata_i (ptw_mem_rsp_rdata),
    .mem_rsp_err_i   (ptw_mem_rsp_err),
    .busy_o          (ptw_busy),
    .cur_is_data_o   (ptw_cur_is_data_unused),
    .cur_vaddr_o     (ptw_cur_vaddr_unused)
  );

  core_dcache u_dcache (
    .clk_i               (clk_i),
    .rst_ni              (rst_ni),
    .rd_req_valid_i      (dc_rd_req_valid),
    .rd_req_ready_o      (dc_rd_req_ready),
    .rd_req_paddr_i      (dc_rd_req_paddr),
    .rd_req_id_i         (dc_rd_req_id),
    .rd_req_is_ptw_i     (dc_rd_req_is_ptw),
    .rd_kill_s1_i        (dc_rd_kill_s1),
    .rd_s1_valid_o       (dc_rd_s1_valid),
    .rd_s1_id_o          (dc_rd_s1_id),
    .rd_s1_is_ptw_o      (dc_rd_s1_is_ptw),
    .rd_rsp_valid_o      (dc_rd_rsp_valid),
    .rd_rsp_hit_o        (dc_rd_rsp_hit),
    .rd_rsp_mshr_alloc_o (dc_rd_rsp_mshr_alloc),
    .rd_rsp_rdata_o      (dc_rd_rsp_rdata),
    .rd_rsp_id_o         (dc_rd_rsp_id),
    .rd_rsp_is_ptw_o     (dc_rd_rsp_is_ptw),
    .rd_rsp_paddr_o      (dc_rd_rsp_paddr),
    .wr_req_valid_i      (dc_wr_req_valid),
    .wr_req_ready_o      (dc_wr_req_ready),
    .wr_req_paddr_i      (dc_wr_req_paddr),
    .wr_req_wdata_i      (dc_wr_req_wdata),
    .wr_req_wmask_i      (dc_wr_req_wmask),
    .wr_req_is_amo_i     (dc_wr_req_is_amo),
    .wr_req_amo_op_i     (dc_wr_req_amo_op),
    .amo_rsp_valid_o     (dc_amo_rsp_valid),
    .amo_rsp_rdata_o     (dc_amo_rsp_rdata),
    .amo_rsp_wdata_o     (dc_amo_rsp_wdata),
    .mshr_busy_o         (dc_mshr_busy),
    .mshr_done_valid_o   (dc_mshr_done_valid),
    .mshr_done_err_o     (dc_mshr_done_err),
    .mshr_done_line_o    (dc_mshr_done_line),
    .clean_all_req_i     (dc_clean_all_req),
    .clean_all_busy_o    (dc_clean_all_busy),
    .clean_all_done_o    (dc_clean_all_done),
    .dmem_req_o          (dmem_req_o),
    .dmem_req_ready_i    (dmem_req_ready_i),
    .dmem_rsp_i          (dmem_rsp_i),
    .dmem_rsp_ready_o    (dmem_rsp_ready_o)
  );

  // ==========================================================================
  // 5. Global Squash Helpers & LQ/SQ Free Counts / Alloc Indices
  // ==========================================================================
  logic br_mispred;
  logic br_resolve;
  logic global_flush;
  logic no_committed_sq;
  logic fencei_busy;

  assign br_mispred      = br_redir_i.valid &&  br_redir_i.mispred;
  assign br_resolve      = br_redir_i.valid && !br_redir_i.mispred;
  assign global_flush    = trap_flush_i.flush_valid;
  assign no_committed_sq = ~|(sq_valid_q & sq_committed_q) && !(mmio_busy_q && !mmio_is_load_q);
  // Assert sq_empty_o whenever NO committed (draining) stores remain in SQ or in-flight MMIO,
  // so ROB-head serial ops never deadlock on younger uncommitted speculative SQ entries!
  assign sq_empty_o      = no_committed_sq;
  assign fencei_busy     = (fi_state_q != FI_IDLE) || (trap_flush_i.fencei_valid && !fencei_done_q);
  assign fencei_done_o   = fencei_done_q;
  assign sfence_done_o   = sfence_done_q;

  logic [3:0] lq_used;
  logic [3:0] sq_used;
  logic       lq_alloc0, lq_alloc1;
  logic       sq_alloc0, sq_alloc1;

  assign lq_used       = lq_tail_q - lq_head_q;
  assign sq_used       = sq_tail_q - sq_head_q;
  assign lq_free_cnt_o = 4'd8 - lq_used;
  assign sq_free_cnt_o = 4'd8 - sq_used;

  assign lq_alloc0 = !global_flush && !br_mispred && alloc_i[0].valid && alloc_i[0].is_load;
  assign lq_alloc1 = !global_flush && !br_mispred && alloc_i[1].valid && alloc_i[1].is_load;
  assign sq_alloc0 = !global_flush && !br_mispred && alloc_i[0].valid && alloc_i[0].is_store;
  assign sq_alloc1 = !global_flush && !br_mispred && alloc_i[1].valid && alloc_i[1].is_store;

  // Expose raw tail and tail+1 (zero combinational loop with alloc_i!)
  assign alloc_lq_idx_o[0] = lq_tail_q[CORE_LQ_W-1:0];
  assign alloc_lq_idx_o[1] = lq_tail_q[CORE_LQ_W-1:0] + 3'd1;
  assign alloc_sq_idx_o[0] = sq_tail_q[CORE_SQ_W-1:0];
  assign alloc_sq_idx_o[1] = sq_tail_q[CORE_SQ_W-1:0] + 3'd1;

  logic [CORE_LQ_W-1:0] lq_slot0_idx, lq_slot1_idx;
  logic [CORE_SQ_W-1:0] sq_slot0_idx, sq_slot1_idx;
  assign lq_slot0_idx = alloc_lq_idx_o[0];
  assign lq_slot1_idx = lq_alloc0 ? alloc_lq_idx_o[1] : alloc_lq_idx_o[0];
  assign sq_slot0_idx = alloc_sq_idx_o[0];
  assign sq_slot1_idx = sq_alloc0 ? alloc_sq_idx_o[1] : alloc_sq_idx_o[0];

  // ==========================================================================
  // 6. EX2 (AGU) Issue Acceptance & M1 Active Qualification
  // ==========================================================================
  logic iss_is_atomic;
  logic iss_killed;
  logic iss_fire;
  logic [31:0] iss_vaddr;

  assign iss_is_atomic = (mem_iss_i.lsu_op == LSU_LR) ||
                         (mem_iss_i.lsu_op == LSU_SC) ||
                         (mem_iss_i.lsu_op == LSU_AMO);

  assign iss_killed = global_flush ||
                      (br_mispred && |(mem_iss_i.br_dep_mask & br_redir_i.chkpt_mask));

  // Normal Loads/Stores accept at full 1/cycle rate (unless fencei or atomic active).
  // Serialized LR/SC/AMO wait until ROB head, no older committed SQ, and empty M1.
  always_comb begin
    if (fencei_busy || (ae_state_q != AE_IDLE)) begin
      mem_iss_ready_o = 1'b0;
    end else if (mem_iss_i.valid && iss_is_atomic) begin
      mem_iss_ready_o = !m1_valid_q && no_committed_sq && !mmio_busy_q &&
                        (mem_iss_i.rob_idx == rob_head_idx_i);
    end else begin
      mem_iss_ready_o = 1'b1;
    end
  end

  logic [31:0] agu_sum;
  logic        agu_cout_unused;

  core_prefix_adder #(.WIDTH(32)) u_agu_add (
    .a_i    (mem_iss_i.base_val),
    .b_i    (mem_iss_i.imm),
    .cin_i  (1'b0),
    .sum_o  (agu_sum),
    .cout_o (agu_cout_unused)
  );

  assign iss_fire  = mem_iss_i.valid && mem_iss_ready_o && !iss_killed;
  assign iss_vaddr = iss_is_atomic ? mem_iss_i.base_val : agu_sum;

  // M1 stage qualification
  logic m1_active;
  assign m1_active = m1_valid_q && !global_flush &&
                     !(br_mispred && |(m1_br_mask_q & br_redir_i.chkpt_mask));

  // Drive dTLB directly from M1 stage (pure comb read with zero side effects:
  // decoupled from br_redir_i so EX0 BRU never enters u_dtlb / STLF CAM!)
  assign dtlb_req_valid    = m1_valid_q && !m1_misaligned_q;
  assign dtlb_req_vaddr    = m1_vaddr_q;
  assign dtlb_req_is_store = m1_is_store_q || (m1_op_q == LSU_SC) || (m1_op_q == LSU_AMO);

  // ==========================================================================
  // 7. PTW Response Evaluation & iTLB Client Response (Supports ENTRIES = 0!)
  // ==========================================================================
  logic        ptw_rsp_valid_clean;
  logic [31:0] ptw_rsp_paddr;
  logic        ptw_rsp_perm_fault;
  logic        ptw_rsp_any_page_fault;
  logic        ptw_rsp_any_acc_fault;

  assign ptw_rsp_valid_clean = ptw_rsp.valid && !ptw_rsp_stale;
  assign ptw_rsp_paddr = ptw_rsp.is_superpage
                         ? {ptw_rsp.ppn[19:10], ptw_vaddr_q[21:0]}
                         : {ptw_rsp.ppn[19:0],  ptw_vaddr_q[11:0]};

  assign ptw_rsp_perm_fault = sv32_perm_fault(
    csr_live_i.priv, csr_live_i.mprv, csr_live_i.mpp, csr_live_i.sum, csr_live_i.mxr,
    ptw_rsp.is_data, ptw_is_store_q, ptw_rsp.pte_flags
  );
  assign ptw_rsp_any_acc_fault  = ptw_rsp.access_fault;
  assign ptw_rsp_any_page_fault = ptw_rsp.fault || (!ptw_rsp.access_fault && ptw_rsp_perm_fault);

  // Refill iTLB/dTLB ONLY when V=1, A=1, no structural/access fault, and (for store) no fault!
  // Crucially: A=0 NEVER installs; Load caching A=1,D=0 installs; Store re-walk with D=0 faults
  // without clobbering, and Store re-walk with D=1 overwrites in-place!
  assign itlb_refill_valid = ptw_rsp_valid_clean && !ptw_rsp.is_data &&
                             !ptw_rsp.fault && !ptw_rsp.access_fault &&
                             ptw_rsp.pte_flags[0] && ptw_rsp.pte_flags[6];
  assign dtlb_refill_valid = ptw_rsp_valid_clean &&  ptw_rsp.is_data &&
                             !ptw_rsp.fault && !ptw_rsp.access_fault &&
                             !ptw_rsp_perm_fault &&
                             ptw_rsp.pte_flags[0] && ptw_rsp.pte_flags[6];

  // iTLB direct response (combines 0-cycle iTLB hit + direct PTW completion for ENTRIES=0/faults)
  logic itlb_ptw_direct_hit;
  logic itlb_pma_ok_cam;
  logic itlb_pma_ok_ptw;

  assign itlb_ptw_direct_hit = ptw_rsp_valid_clean && (ptw_owner_q == PTW_OWN_ITLB) &&
                               !ptw_rsp.is_data && itlb_req_valid_i &&
                               (itlb_req_vaddr_i[31:12] == ptw_rsp.vpn);
  assign itlb_pma_ok_cam = pma_is_ram(itlb_cam_paddr) || pma_is_bootrom(itlb_cam_paddr);
  assign itlb_pma_ok_ptw = pma_is_ram(ptw_rsp_paddr)  || pma_is_bootrom(ptw_rsp_paddr);

  always_comb begin
    itlb_rsp_hit_o          = 1'b0;
    itlb_rsp_paddr_o        = itlb_req_vaddr_i;
    itlb_rsp_fault_o        = 1'b0;
    itlb_rsp_access_fault_o = 1'b0;

    if (itlb_req_valid_i) begin
      if (itlb_cam_hit) begin
        itlb_rsp_hit_o          = 1'b1;
        itlb_rsp_paddr_o        = itlb_cam_paddr;
        itlb_rsp_fault_o        = itlb_cam_fault;
        itlb_rsp_access_fault_o = !itlb_cam_fault && !itlb_pma_ok_cam;
      end else if (itlb_ptw_direct_hit) begin
        itlb_rsp_hit_o          = 1'b1;
        itlb_rsp_paddr_o        = ptw_rsp_paddr;
        itlb_rsp_fault_o        = ptw_rsp_any_page_fault;
        itlb_rsp_access_fault_o = ptw_rsp_any_acc_fault ||
                                  (!ptw_rsp_any_page_fault && !itlb_pma_ok_ptw);
      end
    end
  end

  assign itlb_ptw_busy_o = (ptw_busy && (ptw_owner_q == PTW_OWN_ITLB)) ||
                           (itlb_req_valid_i && !itlb_rsp_hit_o);

  // ==========================================================================
  // 8. Shared PTW Arbitration (dTLB > iTLB) & Speculative Kill
  // ==========================================================================
  logic       has_sq_tlb_pend;
  logic [2:0] sq_tlb_idx;
  logic       has_lq_tlb_pend;
  logic [2:0] lq_tlb_idx;
  logic       amo_tlb_pend;
  logic       itlb_miss_req;

  always_comb begin
    logic [7:0] sq_tlb_vec;
    logic [7:0] lq_tlb_vec;
    for (int i = 0; i < 8; i = i + 1) begin
      sq_tlb_vec[i] = sq_valid_q[i] && sq_need_tlb_q[i];
      lq_tlb_vec[i] = lq_valid_q[i] && (lq_state_q[i] == LQ_NEED_TLB);
    end

    has_sq_tlb_pend = 1'b0;
    sq_tlb_idx      = 3'd0;
    for (int k = 7; k >= 0; k = k - 1) begin
      logic [2:0] s;
      s = sq_head_q[2:0] + k[2:0];
      if (sq_tlb_vec[s]) begin
        has_sq_tlb_pend = 1'b1;
        sq_tlb_idx      = s;
      end
    end

    has_lq_tlb_pend = 1'b0;
    lq_tlb_idx      = 3'd0;
    for (int k = 7; k >= 0; k = k - 1) begin
      logic [2:0] l;
      l = lq_head_q[2:0] + k[2:0];
      if (lq_tlb_vec[l]) begin
        has_lq_tlb_pend = 1'b1;
        lq_tlb_idx      = l;
      end
    end
  end

  assign amo_tlb_pend  = (ae_state_q == AE_NEED_TLB);
  assign itlb_miss_req = itlb_req_valid_i && !itlb_rsp_hit_o;

  ptw_own_e ptw_next_owner;
  logic     ptw_next_for_amo;
  logic [2:0] ptw_next_idx;
  logic     ptw_next_is_store;

  always_comb begin
    ptw_req           = '0;
    ptw_req.root_ppn  = csr_live_i.satp[21:0];
    ptw_next_owner    = PTW_OWN_NONE;
    ptw_next_for_amo  = 1'b0;
    ptw_next_idx      = 3'd0;
    ptw_next_is_store = 1'b0;

    if (ptw_req_ready && !global_flush && !sfence_fire) begin
      if (amo_tlb_pend) begin
        ptw_req.valid     = 1'b1;
        ptw_req.is_data   = 1'b1;
        ptw_req.vaddr     = ae_vaddr_q;
        ptw_next_owner    = PTW_OWN_SQ;
        ptw_next_for_amo  = 1'b1;
        ptw_next_is_store = (ae_op_q != LSU_LR);
      end else if (has_sq_tlb_pend) begin
        ptw_req.valid     = 1'b1;
        ptw_req.is_data   = 1'b1;
        ptw_req.vaddr     = sq_vaddr_q[sq_tlb_idx];
        ptw_next_owner    = PTW_OWN_SQ;
        ptw_next_idx      = sq_tlb_idx;
        ptw_next_is_store = 1'b1;
      end else if (has_lq_tlb_pend) begin
        ptw_req.valid     = 1'b1;
        ptw_req.is_data   = 1'b1;
        ptw_req.vaddr     = lq_vaddr_q[lq_tlb_idx];
        ptw_next_owner    = PTW_OWN_LQ;
        ptw_next_idx      = lq_tlb_idx;
        ptw_next_is_store = 1'b0;
      end else if (itlb_miss_req && !br_mispred) begin
        ptw_req.valid     = 1'b1;
        ptw_req.is_data   = 1'b0;
        ptw_req.vaddr     = itlb_req_vaddr_i;
        ptw_next_owner    = PTW_OWN_ITLB;
        ptw_next_is_store = 1'b0;
      end
    end
  end

  // Speculative walk cancellation
  always_comb begin
    ptw_kill = 1'b0;
    if (ptw_busy) begin
      if (global_flush) begin
        ptw_kill = 1'b1;
      end else if (ptw_owner_q == PTW_OWN_ITLB) begin
        if (!itlb_req_valid_i || (itlb_req_vaddr_i[31:12] != ptw_vaddr_q[31:12])) begin
          ptw_kill = 1'b1;
        end
      end else if (ptw_owner_q == PTW_OWN_LQ) begin
        if (!lq_valid_q[ptw_idx_q] ||
            (br_mispred && |(lq_br_mask_q[ptw_idx_q] & br_redir_i.chkpt_mask))) begin
          ptw_kill = 1'b1;
        end
      end else if ((ptw_owner_q == PTW_OWN_SQ) && !ptw_for_amo_q) begin
        if (!sq_valid_q[ptw_idx_q] ||
            (br_mispred && !sq_committed_q[ptw_idx_q] &&
             |(sq_br_mask_q[ptw_idx_q] & br_redir_i.chkpt_mask))) begin
          ptw_kill = 1'b1;
        end
      end
    end
  end

  // ==========================================================================
  // 9. Coherent PTW PTE Reader (Committed SQ Snoop -> L1 D-Cache Port 1)
  // ==========================================================================
  logic        ptw_pma_ok;
  logic        sq_pte_full_hit;
  logic        sq_pte_partial_hit;
  logic [31:0] sq_pte_data;
  logic        pr_want_dc;
  logic [31:0] pr_dc_paddr;

  assign ptw_pma_ok = pma_is_ram(ptw_mem_req_paddr);

  always_comb begin
    logic [7:0] sq_pte_full_vec;
    logic [7:0] sq_pte_part_vec;
    logic [2:0] sq_pte_win_idx;

    // Constant-index compare across all 8 SQ entries (zero dynamic 30b/32b array muxes!)
    for (int i = 0; i < 8; i = i + 1) begin
      logic pte_elig;
      pte_elig = sq_valid_q[i] && sq_committed_q[i] && sq_addr_valid_q[i] &&
                 !sq_exc_q[i] && !sq_is_mmio_q[i] && !sq_already_done_q[i] &&
                 ({sq_ppn_q[i], sq_vaddr_q[i][11:2]} == ptw_mem_req_paddr[31:2]);
      sq_pte_full_vec[i] = pte_elig && (sq_wstrb_q[i] == 4'hF);
      sq_pte_part_vec[i] = pte_elig && (sq_wstrb_q[i] != 4'hF);
    end

    sq_pte_full_hit    = 1'b0;
    sq_pte_partial_hit = 1'b0;
    sq_pte_win_idx     = 3'd0;

    // Visit 1-bit match vectors in strict oldest-to-youngest order from sq_head_q
    for (int k = 0; k < 8; k = k + 1) begin
      logic [2:0] s;
      s = sq_head_q[2:0] + k[2:0];
      if (sq_pte_full_vec[s]) begin
        sq_pte_full_hit    = 1'b1;
        sq_pte_partial_hit = 1'b0;
        sq_pte_win_idx     = s;
      end else if (sq_pte_part_vec[s]) begin
        sq_pte_full_hit    = 1'b0;
        sq_pte_partial_hit = 1'b1;
      end
    end

    // Single 8:1 32-bit data read mux
    sq_pte_data = sq_data_q[sq_pte_win_idx];
  end

  always_comb begin
    ptw_mem_req_ready = 1'b0;
    pr_want_dc        = 1'b0;
    pr_dc_paddr       = pr_paddr_q;

    if ((pr_state_q == PR_IDLE) && ptw_mem_req_valid && !pr_imm_valid_q) begin
      if (!ptw_pma_ok) begin
        ptw_mem_req_ready = 1'b1;
      end else if (sq_pte_full_hit) begin
        ptw_mem_req_ready = 1'b1;
      end else if (sq_pte_partial_hit) begin
        // Wait for committed partial PTE write (e.g. SB) to drain into D-Cache
        ptw_mem_req_ready = 1'b0;
      end else begin
        pr_want_dc        = 1'b1;
        pr_dc_paddr       = ptw_mem_req_paddr;
        ptw_mem_req_ready = dc_rd_req_ready;
      end
    end else if (pr_state_q == PR_RETRY_DC) begin
      pr_want_dc  = 1'b1;
      pr_dc_paddr = pr_paddr_q;
    end
  end

  // Deliver PTE response back to core_ptw
  always_comb begin
    ptw_mem_rsp_valid = 1'b0;
    ptw_mem_rsp_rdata = 32'd0;
    ptw_mem_rsp_err   = 1'b0;

    if (pr_imm_valid_q) begin
      ptw_mem_rsp_valid = 1'b1;
      ptw_mem_rsp_rdata = pr_imm_rdata_q;
      ptw_mem_rsp_err   = pr_imm_err_q;
    end else if ((pr_state_q == PR_WAIT_DC) && dc_rd_rsp_valid && dc_rd_rsp_is_ptw && dc_rd_rsp_hit) begin
      ptw_mem_rsp_valid = 1'b1;
      ptw_mem_rsp_rdata = dc_rd_rsp_rdata;
      ptw_mem_rsp_err   = 1'b0;
    end else if ((pr_state_q == PR_WAIT_MSHR) && dc_mshr_done_valid && dc_mshr_done_err &&
                 (dc_mshr_done_line == pr_paddr_q[31:5])) begin
      ptw_mem_rsp_valid = 1'b1;
      ptw_mem_rsp_rdata = 32'd0;
      ptw_mem_rsp_err   = 1'b1;
    end
  end

  // ==========================================================================
  // 10. SQ Disambiguation & STLF CAM (Shared by LQ Replay & M1 Fast-Path Load)
  // ==========================================================================
  logic       has_lq_replay;
  logic [2:0] lq_replay_idx;
  logic       has_lq_mmio_rdy;
  logic [2:0] lq_mmio_idx;

  always_comb begin
    logic [7:0] lq_rpl_vec;
    logic [7:0] lq_mmio_vec;

    for (int i = 0; i < 8; i = i + 1) begin
      logic older_unk;
      older_unk      = |(lq_older_sq_mask_q[i] & sq_valid_q & ~sq_addr_valid_q);
      lq_rpl_vec[i]  = lq_valid_q[i] && (lq_state_q[i] == LQ_WAIT_DISAMB) &&
                       !lq_is_mmio_q[i] && !older_unk;
      lq_mmio_vec[i] = lq_valid_q[i] && (lq_state_q[i] == LQ_WAIT_DISAMB) &&
                       lq_is_mmio_q[i] && (lq_rob_idx_q[i] == rob_head_idx_i) &&
                       no_committed_sq && !mmio_busy_q && !mmio_wb_valid_q;
    end

    has_lq_replay   = 1'b0;
    lq_replay_idx   = 3'd0;
    has_lq_mmio_rdy = 1'b0;
    lq_mmio_idx     = 3'd0;

    // Rotating scan on 1-bit ready vector
    for (int k = 7; k >= 0; k = k - 1) begin
      logic [2:0] l;
      l = lq_replay_rr_q + k[2:0];
      if (lq_rpl_vec[l]) begin
        has_lq_replay = 1'b1;
        lq_replay_idx = l;
      end
    end

    // ROB-head MMIO Load eligibility
    for (int k = 7; k >= 0; k = k - 1) begin
      logic [2:0] l;
      l = lq_head_q[2:0] + k[2:0];
      if (lq_mmio_vec[l]) begin
        has_lq_mmio_rdy = 1'b1;
        lq_mmio_idx     = l;
      end
    end
  end

  // Pipeline M1 dTLB from SQ STLF CAM & D$ S0 launch: M1 completes dTLB+PMA into LQ_WAIT_DISAMB
  // (~7.7ns SS), and M2 (has_lq_replay) executes SQ STLF CAM + D$ S0 (~11.3ns SS) cleanly from
  // registered lq_ppn_q (cuts 19.07ns M1->dTLB->CAM->D$ super-path by -7.7ns!).
  logic m1_is_normal_load;
  logic m1_is_normal_store;
  logic m1_load_ram_hit;
  logic m1_use_cam;

  assign m1_is_normal_load  = m1_active && m1_is_load_q  && !m1_is_atomic_q;
  assign m1_is_normal_store = m1_active && m1_is_store_q && !m1_is_atomic_q;
  assign m1_load_ram_hit    = 1'b0;
  assign m1_use_cam         = 1'b0;

  logic [7:0]  cam_older_mask;
  logic [31:0] cam_paddr;
  logic [3:0]  cam_rmask;

  logic        cam_older_unk;
  logic        cam_stlf_full;
  logic        cam_partial_ovl;
  logic [31:0] cam_stlf_data;

  always_comb begin
    logic [7:0] stlf_unk_vec;
    logic [7:0] stlf_full_vec;
    logic [7:0] stlf_part_vec;
    logic [2:0] stlf_win_idx;

    cam_older_mask = lq_older_sq_mask_q[lq_replay_idx];
    cam_paddr      = {lq_ppn_q[lq_replay_idx], lq_vaddr_q[lq_replay_idx][11:0]};
    cam_rmask      = lq_rmask_q[lq_replay_idx];

    // Constant-index parallel SQ CAM across all 8 entries (zero dynamic 30b/32b muxes!)
    for (int i = 0; i < 8; i = i + 1) begin
      logic act_older;
      logic addr_eq;
      logic ovl;
      logic full_cov;
      act_older = cam_older_mask[i] && sq_valid_q[i];
      addr_eq   = ({sq_ppn_q[i], sq_vaddr_q[i][11:2]} == cam_paddr[31:2]);
      ovl       = |(sq_wstrb_q[i] & cam_rmask);
      full_cov  = ((sq_wstrb_q[i] & cam_rmask) == cam_rmask);

      stlf_unk_vec[i]  = act_older && !sq_addr_valid_q[i];
      stlf_full_vec[i] = act_older && sq_addr_valid_q[i] && !sq_exc_q[i] &&
                         !sq_is_mmio_q[i] && !sq_already_done_q[i] &&
                         addr_eq && ovl && full_cov;
      stlf_part_vec[i] = act_older && sq_addr_valid_q[i] &&
                         (sq_exc_q[i] || (!sq_is_mmio_q[i] && !sq_already_done_q[i] &&
                                          addr_eq && ovl && !full_cov));
    end

    cam_older_unk   = |stlf_unk_vec;
    cam_stlf_full   = 1'b0;
    cam_partial_ovl = 1'b0;
    stlf_win_idx    = 3'd0;

    // Visit 1-bit match vectors in strict oldest-to-youngest order from sq_head_q
    for (int k = 0; k < 8; k = k + 1) begin
      logic [2:0] s;
      s = sq_head_q[2:0] + k[2:0];
      if (stlf_full_vec[s]) begin
        cam_stlf_full   = 1'b1;
        cam_partial_ovl = 1'b0;
        stlf_win_idx    = s;
      end else if (stlf_part_vec[s]) begin
        cam_stlf_full   = 1'b0;
        cam_partial_ovl = 1'b1;
      end
    end

    // Single 8:1 32-bit STLF data read mux
    cam_stlf_data = sq_data_q[stlf_win_idx];
  end

  // ==========================================================================
  // 11. D-Cache Port 1 & Port 0 Arbitration + S1 Speculative Kill
  // ==========================================================================
  logic lq_replay_want_dc;
  logic m1_load_want_dc;
  logic lq_replay_dc_fire;
  logic m1_load_dc_fire;
  logic ae_lr_dc_fire;

  assign lq_replay_want_dc = has_lq_replay && !cam_older_unk && !cam_partial_ovl && !cam_stlf_full;
  assign m1_load_want_dc   = m1_use_cam    && !cam_older_unk && !cam_partial_ovl && !cam_stlf_full;

  always_comb begin
    dc_rd_req_valid  = 1'b0;
    dc_rd_req_paddr  = 32'd0;
    dc_rd_req_id     = 4'd0;
    dc_rd_req_is_ptw = 1'b0;

    lq_replay_dc_fire = 1'b0;
    m1_load_dc_fire   = 1'b0;
    ae_lr_dc_fire     = 1'b0;

    if (pr_want_dc) begin
      dc_rd_req_valid  = 1'b1;
      dc_rd_req_paddr  = pr_dc_paddr;
      dc_rd_req_id     = 4'd0;
      dc_rd_req_is_ptw = 1'b1;
    end else if (ae_state_q == AE_LR_RD) begin
      dc_rd_req_valid  = 1'b1;
      dc_rd_req_paddr  = ae_paddr_q;
      dc_rd_req_id     = 4'hF;
      dc_rd_req_is_ptw = 1'b0;
      ae_lr_dc_fire    = dc_rd_req_ready;
    end else if (lq_replay_want_dc) begin
      dc_rd_req_valid   = 1'b1;
      dc_rd_req_paddr   = {lq_ppn_q[lq_replay_idx], lq_vaddr_q[lq_replay_idx][11:0]};
      dc_rd_req_id      = {1'b0, lq_replay_idx};
      dc_rd_req_is_ptw  = 1'b0;
      lq_replay_dc_fire = dc_rd_req_ready;
    end else if (m1_load_want_dc) begin
      dc_rd_req_valid = 1'b1;
      dc_rd_req_paddr = dtlb_paddr;
      dc_rd_req_id    = {1'b0, m1_lq_idx_q};
      dc_rd_req_is_ptw = 1'b0;
      m1_load_dc_fire = dc_rd_req_ready;
    end
  end

  // Kill speculative load in D$ Stage S1 if squashed by branch mispredict or trap flush
  always_comb begin
    dc_rd_kill_s1 = 1'b0;
    if (dc_rd_s1_valid && !dc_rd_s1_is_ptw) begin
      if (global_flush) begin
        dc_rd_kill_s1 = 1'b1;
      end else if (!dc_rd_s1_id[3]) begin
        logic [2:0] l;
        l = dc_rd_s1_id[2:0];
        if (!lq_valid_q[l] || (br_mispred && |(lq_br_mask_q[l] & br_redir_i.chkpt_mask))) begin
          dc_rd_kill_s1 = 1'b1;
        end
      end
    end
  end

  // D-Cache Port 0 Arbitration (Atomic SC/AMO vs Committed SQ Head RAM Drain)
  logic [2:0] sq_hd;
  logic       sq_hd_can_drain;
  logic       sq_drain_noop_pop;
  logic       sq_drain_ram_req;
  logic       sq_drain_ram_fire;
  logic       sq_drain_mmio_req;
  logic       sq_drain_mmio_done;
  logic       sq_drain_pop;
  logic       ae_wr_dc_fire;

  assign sq_hd             = sq_head_q[2:0];
  assign sq_hd_can_drain   = sq_valid_q[sq_hd] && sq_committed_q[sq_hd] &&
                             sq_addr_valid_q[sq_hd] && (ae_state_q == AE_IDLE) &&
                             !dc_clean_all_busy;
  assign sq_drain_noop_pop = sq_hd_can_drain && (sq_exc_q[sq_hd] || sq_already_done_q[sq_hd]);
  assign sq_drain_ram_req  = sq_hd_can_drain && !sq_exc_q[sq_hd] && !sq_already_done_q[sq_hd] &&
                             !sq_is_mmio_q[sq_hd];
  assign sq_drain_mmio_req = sq_hd_can_drain && !sq_exc_q[sq_hd] && !sq_already_done_q[sq_hd] &&
                             sq_is_mmio_q[sq_hd] && !mmio_busy_q;

  // 1-Entry Registered SQ Head RAM-Drain Buffer (drives D$ Port 0 purely from 0.0ns FFs,
  // severing 8:1 sq_ppn/sq_vaddr muxes & sq_head_q fanout from u_dcache 64:1 tag lookup!)
  logic        sq_hd_buf_valid_q;
  logic [31:0] sq_hd_buf_paddr_q;
  logic [31:0] sq_hd_buf_data_q;
  logic [3:0]  sq_hd_buf_wstrb_q;

  always_comb begin
    dc_wr_req_valid   = (ae_state_q == AE_WR_DC) ||
                        ((ae_state_q == AE_IDLE) && !dc_clean_all_busy && sq_hd_buf_valid_q);
    dc_wr_req_paddr   = (ae_state_q == AE_WR_DC) ? ae_paddr_q : sq_hd_buf_paddr_q;
    dc_wr_req_wdata   = (ae_state_q == AE_WR_DC) ? ae_wdata_q : sq_hd_buf_data_q;
    dc_wr_req_wmask   = (ae_state_q == AE_WR_DC) ? 4'hF       : sq_hd_buf_wstrb_q;
    dc_wr_req_is_amo  = (ae_state_q == AE_WR_DC) && (ae_op_q == LSU_AMO);
    dc_wr_req_amo_op  = (ae_state_q == AE_WR_DC) ? ae_amo_op_q : 4'd0;
    ae_wr_dc_fire     = (ae_state_q == AE_WR_DC) && dc_wr_req_ready;
    sq_drain_ram_fire = (ae_state_q == AE_IDLE) && !dc_clean_all_busy &&
                        sq_hd_buf_valid_q && dc_wr_req_ready;
  end

  assign sq_drain_mmio_done = mmio_busy_q && !mmio_is_load_q && mmio_req_sent_q && mmio_rsp_i.valid;
  assign sq_drain_pop       = sq_drain_noop_pop || sq_drain_ram_fire || sq_drain_mmio_done;

  // FENCE.I CLEAN_ALL trigger
  assign dc_clean_all_req = (fi_state_q == FI_DRAIN_SQ) && no_committed_sq &&
                            !dc_mshr_busy && !mmio_busy_q && !dc_clean_all_busy;

  // Uncached MMIO Channel Outputs
  always_comb begin
    mmio_req_o = '0;
    if (mmio_busy_q && !mmio_req_sent_q) begin
      mmio_req_o.valid = 1'b1;
      mmio_req_o.we    = !mmio_is_load_q;
      mmio_req_o.addr  = mmio_addr_q;
      mmio_req_o.wdata = mmio_wdata_q;
      mmio_req_o.wstrb = mmio_wstrb_q;
    end
  end

  // ==========================================================================
  // 12. CDB Slot 2 Writeback, Wakeup & RVFI Sideband Arbitration
  // ==========================================================================
  logic       dc_load_hit_valid;
  logic [2:0] dc_load_hit_idx;
  logic       has_lq_fault_wb;
  logic [2:0] lq_fault_wb_idx;
  logic       has_sq_wb_pend;
  logic [2:0] sq_wb_pend_idx;

  // Note: core_rob already filters cdb_wb_i[2] with its own br_dep_q & br_redir_i.chkpt_mask,
  // and core_memblock squashes matching LQ/SQ entries in the same always_ff cycle; keeping
  // br_mispred off mem_wb_o completely severs u_backend(br_redir_q) -> u_memblock -> u_rob!
  assign dc_load_hit_idx   = dc_rd_rsp_id[2:0];
  assign dc_load_hit_valid = dc_rd_rsp_valid && dc_rd_rsp_hit && !dc_rd_rsp_is_ptw &&
                             !dc_rd_rsp_id[3] && lq_valid_q[dc_load_hit_idx] &&
                             (lq_state_q[dc_load_hit_idx] == LQ_RD_SENT) &&
                             !global_flush;

  always_comb begin
    logic [7:0] lq_fwb_vec;
    logic [7:0] sq_wb_vec;

    for (int i = 0; i < 8; i = i + 1) begin
      lq_fwb_vec[i] = lq_valid_q[i] && (lq_state_q[i] == LQ_FAULT_WB);
      sq_wb_vec[i]  = sq_valid_q[i] && sq_wb_pend_q[i];
    end

    has_lq_fault_wb = 1'b0;
    lq_fault_wb_idx = 3'd0;
    for (int k = 7; k >= 0; k = k - 1) begin
      logic [2:0] l;
      l = lq_head_q[2:0] + k[2:0];
      if (lq_fwb_vec[l]) begin
        has_lq_fault_wb = 1'b1;
        lq_fault_wb_idx = l;
      end
    end

    has_sq_wb_pend = 1'b0;
    sq_wb_pend_idx = 3'd0;
    for (int k = 7; k >= 0; k = k - 1) begin
      logic [2:0] s;
      s = sq_head_q[2:0] + k[2:0];
      if (sq_wb_vec[s]) begin
        has_sq_wb_pend = 1'b1;
        sq_wb_pend_idx = s;
      end
    end
  end

  // 1-Entry Registered STLF Writeback Buffer (decouples u_dtlb + SQ STLF CAM
  // from CDB2 mem_wb_o / mem_wkp_valid_o -> IQ / PRF / Rename / ROB!)
  logic        stlf_wb_valid_q;
  logic [2:0]  stlf_wb_lq_idx_q;
  logic [31:0] stlf_wb_data_q;
  logic        stlf_wb_killed;
  logic        stlf_wb_rdy;
  logic        wb_take_stlf;
  logic        stlf_take_replay;
  logic        stlf_take_m1;

  logic wb_take_dc_load;
  logic wb_take_ae;
  logic wb_take_mmio_load;
  logic wb_take_lq_fault;
  logic wb_take_sq_pend;

  logic lq_replay_stlf_rdy;
  logic m1_stlf_rdy;
  assign lq_replay_stlf_rdy = has_lq_replay && !cam_older_unk && !cam_partial_ovl && cam_stlf_full &&
                              !(br_mispred && |(lq_br_mask_q[lq_replay_idx] & br_redir_i.chkpt_mask));
  assign m1_stlf_rdy        = m1_use_cam && !cam_older_unk && !cam_partial_ovl && cam_stlf_full;

  assign stlf_wb_killed     = global_flush || !lq_valid_q[stlf_wb_lq_idx_q] ||
                              (br_mispred && |(lq_br_mask_q[stlf_wb_lq_idx_q] & br_redir_i.chkpt_mask));
  assign stlf_wb_rdy        = stlf_wb_valid_q && !global_flush && lq_valid_q[stlf_wb_lq_idx_q];
  assign stlf_take_replay   = !stlf_wb_valid_q && !global_flush && lq_replay_stlf_rdy;
  assign stlf_take_m1       = !stlf_wb_valid_q && !global_flush && !lq_replay_stlf_rdy && m1_stlf_rdy;

  always_comb begin
    wb_take_dc_load     = 1'b0;
    wb_take_ae          = 1'b0;
    wb_take_mmio_load   = 1'b0;
    wb_take_lq_fault    = 1'b0;
    wb_take_sq_pend     = 1'b0;
    wb_take_stlf        = 1'b0;

    mem_wb_o            = '0;
    rvfi_mem_rob_idx_o  = {CORE_ROB_W{1'b0}};
    rvfi_mem_addr_o     = 32'd0;
    rvfi_mem_rmask_o    = 4'd0;
    rvfi_mem_wmask_o    = 4'd0;
    rvfi_mem_rdata_o    = 32'd0;
    rvfi_mem_wdata_o    = 32'd0;

    if (!global_flush) begin
      if (dc_load_hit_valid) begin
        wb_take_dc_load    = 1'b1;
        mem_wb_o.valid     = 1'b1;
        mem_wb_o.rob_idx   = lq_rob_idx_q[dc_load_hit_idx];
        mem_wb_o.rd_en     = lq_rd_en_q[dc_load_hit_idx];
        mem_wb_o.pd        = lq_pd_q[dc_load_hit_idx];
        mem_wb_o.data      = load_extract(lq_op_q[dc_load_hit_idx],
                                          lq_vaddr_q[dc_load_hit_idx][1:0],
                                          dc_rd_rsp_rdata);
        rvfi_mem_rob_idx_o = lq_rob_idx_q[dc_load_hit_idx];
        rvfi_mem_addr_o    = {lq_vaddr_q[dc_load_hit_idx][31:2], 2'b00};
        rvfi_mem_rmask_o   = lq_rmask_q[dc_load_hit_idx];
        rvfi_mem_rdata_o   = dc_rd_rsp_rdata;
      end else if (ae_state_q == AE_WB) begin
        wb_take_ae         = 1'b1;
        mem_wb_o.valid     = 1'b1;
        mem_wb_o.rob_idx   = ae_rob_idx_q;
        mem_wb_o.rd_en     = ae_rd_en_q && !ae_exc_valid_q;
        mem_wb_o.pd        = ae_pd_q;
        mem_wb_o.data      = ae_wb_data_q;
        mem_wb_o.exc_valid = ae_exc_valid_q;
        mem_wb_o.exc_code  = ae_exc_code_q;
        mem_wb_o.exc_tval  = ae_vaddr_q;
        if (!ae_exc_valid_q) begin
          rvfi_mem_rob_idx_o = ae_rob_idx_q;
          rvfi_mem_addr_o    = {ae_vaddr_q[31:2], 2'b00};
          rvfi_mem_rmask_o   = ae_rvfi_rmask_q;
          rvfi_mem_wmask_o   = ae_rvfi_wmask_q;
          rvfi_mem_rdata_o   = ae_rvfi_rdata_q;
          rvfi_mem_wdata_o   = ae_rvfi_wdata_q;
        end
      end else if (mmio_wb_valid_q && lq_valid_q[mmio_wb_lq_idx_q]) begin
        wb_take_mmio_load  = 1'b1;
        mem_wb_o.valid     = 1'b1;
        mem_wb_o.rob_idx   = lq_rob_idx_q[mmio_wb_lq_idx_q];
        mem_wb_o.rd_en     = lq_rd_en_q[mmio_wb_lq_idx_q] && !mmio_wb_err_q;
        mem_wb_o.pd        = lq_pd_q[mmio_wb_lq_idx_q];
        mem_wb_o.data      = load_extract(lq_op_q[mmio_wb_lq_idx_q],
                                          lq_vaddr_q[mmio_wb_lq_idx_q][1:0],
                                          mmio_wb_rdata_q);
        mem_wb_o.exc_valid = mmio_wb_err_q;
        mem_wb_o.exc_code  = EXC_LOAD_ACCESS_FAULT;
        mem_wb_o.exc_tval  = lq_vaddr_q[mmio_wb_lq_idx_q];
        if (!mmio_wb_err_q) begin
          rvfi_mem_rob_idx_o = lq_rob_idx_q[mmio_wb_lq_idx_q];
          rvfi_mem_addr_o    = {lq_vaddr_q[mmio_wb_lq_idx_q][31:2], 2'b00};
          rvfi_mem_rmask_o   = lq_rmask_q[mmio_wb_lq_idx_q];
          rvfi_mem_rdata_o   = mmio_wb_rdata_q;
        end
      end else if (has_lq_fault_wb) begin
        wb_take_lq_fault   = 1'b1;
        mem_wb_o.valid     = 1'b1;
        mem_wb_o.rob_idx   = lq_rob_idx_q[lq_fault_wb_idx];
        mem_wb_o.rd_en     = 1'b0;
        mem_wb_o.exc_valid = 1'b1;
        mem_wb_o.exc_code  = lq_exc_code_q[lq_fault_wb_idx];
        mem_wb_o.exc_tval  = lq_vaddr_q[lq_fault_wb_idx];
      end else if (has_sq_wb_pend) begin
        wb_take_sq_pend    = 1'b1;
        mem_wb_o.valid     = 1'b1;
        mem_wb_o.rob_idx   = sq_rob_idx_q[sq_wb_pend_idx];
        mem_wb_o.rd_en     = 1'b0;
        mem_wb_o.exc_valid = sq_exc_q[sq_wb_pend_idx];
        mem_wb_o.exc_code  = sq_exc_code_q[sq_wb_pend_idx];
        mem_wb_o.exc_tval  = sq_vaddr_q[sq_wb_pend_idx];
        if (!sq_exc_q[sq_wb_pend_idx]) begin
          rvfi_mem_rob_idx_o = sq_rob_idx_q[sq_wb_pend_idx];
          rvfi_mem_addr_o    = {sq_vaddr_q[sq_wb_pend_idx][31:2], 2'b00};
          rvfi_mem_wmask_o   = sq_wstrb_q[sq_wb_pend_idx];
          rvfi_mem_wdata_o   = sq_data_q[sq_wb_pend_idx];
        end
      end else if (stlf_wb_rdy) begin
        wb_take_stlf        = 1'b1;
        mem_wb_o.valid      = 1'b1;
        mem_wb_o.rob_idx    = lq_rob_idx_q[stlf_wb_lq_idx_q];
        mem_wb_o.rd_en      = lq_rd_en_q[stlf_wb_lq_idx_q];
        mem_wb_o.pd         = lq_pd_q[stlf_wb_lq_idx_q];
        mem_wb_o.data       = load_extract(lq_op_q[stlf_wb_lq_idx_q],
                                           lq_vaddr_q[stlf_wb_lq_idx_q][1:0],
                                           stlf_wb_data_q);
        rvfi_mem_rob_idx_o  = lq_rob_idx_q[stlf_wb_lq_idx_q];
        rvfi_mem_addr_o     = {lq_vaddr_q[stlf_wb_lq_idx_q][31:2], 2'b00};
        rvfi_mem_rmask_o    = lq_rmask_q[stlf_wb_lq_idx_q];
        rvfi_mem_rdata_o    = stlf_wb_data_q;
      end
    end
  end

  // Registered 1-cycle pipelined load wakeup (0.0ns FF output into all 3 IQs,
  // completely severing MemBlock/BRU from IQ wakeup CAM + age-select + 8:1 mux!)
  logic                  mem_wkp_comb;
  logic                  mem_wkp_br_killed;
  logic                  mem_wkp_valid_q;
  logic [CORE_PRF_W-1:0] mem_wkp_pd_q;

  assign mem_wkp_br_killed = br_mispred &&
                             ((wb_take_dc_load && |(lq_br_mask_q[dc_load_hit_idx]  & br_redir_i.chkpt_mask)) ||
                              (wb_take_stlf    && |(lq_br_mask_q[stlf_wb_lq_idx_q] & br_redir_i.chkpt_mask)));
  assign mem_wkp_comb    = mem_wb_o.valid && mem_wb_o.rd_en && !mem_wb_o.exc_valid &&
                           (mem_wb_o.pd != {CORE_PRF_W{1'b0}}) && !mem_wkp_br_killed;
  assign mem_wkp_valid_o = mem_wkp_valid_q;
  assign mem_wkp_pd_o    = mem_wkp_pd_q;

  // ==========================================================================
  // 13. Branch Mispredict & Trap Flush Tail Rollback Helpers
  // ==========================================================================
  logic [3:0] lq_head_next;
  logic [3:0] sq_head_next;
  logic [3:0] lq_survive_cnt;
  logic [3:0] sq_survive_cnt;
  logic [3:0] sq_comm_survive_cnt;

  assign lq_head_next = lq_head_q + {3'd0, comm_load_valid_i[0]} + {3'd0, comm_load_valid_i[1]};
  assign sq_head_next = sq_head_q + {3'd0, sq_drain_pop};

  // Mathematical identity: popping/retiring the queue head removes 1 valid non-killed entry from
  // survive_cnt while advancing head_next by +1 (net delta 0 on tail_q!). Computing survive_cnt
  // WITHOUT s_pop / l_retire and adding to registered sq_head_q / lq_head_q cuts the 7.7ns
  // D$ wr_req_ready_o -> sq_drain_pop -> popcount -> sq_tail_q critical path completely!
  always_comb begin
    lq_survive_cnt      = 4'd0;
    sq_survive_cnt      = 4'd0;
    sq_comm_survive_cnt = 4'd0;

    for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
      logic l_kill;
      l_kill = br_mispred && |(lq_br_mask_q[i] & br_redir_i.chkpt_mask);
      if (lq_valid_q[i] && !l_kill) begin
        lq_survive_cnt = lq_survive_cnt + 4'd1;
      end
    end

    for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
      logic s_comm;
      logic s_kill;
      s_comm = sq_committed_q[i] || (comm_store_valid_i && (comm_sq_idx_i == i[2:0]));
      s_kill = br_mispred && !s_comm && |(sq_br_mask_q[i] & br_redir_i.chkpt_mask);
      if (sq_valid_q[i] && !s_kill) begin
        sq_survive_cnt = sq_survive_cnt + 4'd1;
      end
      if (sq_valid_q[i] && s_comm) begin
        sq_comm_survive_cnt = sq_comm_survive_cnt + 4'd1;
      end
    end
  end

  // Live SQ mask after same-cycle drains & squashes (for newly allocated LQ entries)
  logic [7:0] sq_live_mask_now;
  logic [7:0] sq_live_mask_lane1;
  always_comb begin
    sq_live_mask_now = sq_valid_q;
    if (sq_drain_pop) begin
      sq_live_mask_now[sq_hd] = 1'b0;
    end
    sq_live_mask_lane1 = sq_live_mask_now;
    if (sq_alloc0) begin
      // Lane 0 Store is strictly older than Lane 1 Load in the same 2-wide dispatch!
      sq_live_mask_lane1[alloc_sq_idx_o[0]] = 1'b1;
    end
  end

  // ==========================================================================
  // 14. Main Sequential State Machine Updates
  // ==========================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lq_head_q       <= 4'd0;
      lq_tail_q       <= 4'd0;
      lq_valid_q      <= 8'd0;
      lq_replay_rr_q  <= 3'd0;
      for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
        lq_state_q[i] <= LQ_ALLOC;
      end

      sq_head_q         <= 4'd0;
      sq_tail_q         <= 4'd0;
      sq_valid_q        <= 8'd0;
      sq_committed_q    <= 8'd0;
      sq_addr_valid_q   <= 8'd0;
      sq_need_tlb_q     <= 8'd0;
      sq_wb_pend_q      <= 8'd0;
      sq_exc_q          <= 8'd0;
      sq_already_done_q <= 8'd0;

      m1_valid_q      <= 1'b0;

      ptw_owner_q     <= PTW_OWN_NONE;
      ptw_for_amo_q   <= 1'b0;
      ptw_idx_q       <= 3'd0;
      ptw_is_store_q  <= 1'b0;
      ptw_vaddr_q     <= 32'd0;

      pr_state_q      <= PR_IDLE;
      pr_paddr_q      <= 32'd0;
      pr_imm_valid_q  <= 1'b0;
      pr_imm_rdata_q  <= 32'd0;
      pr_imm_err_q    <= 1'b0;

      ae_state_q      <= AE_IDLE;
      ae_exc_valid_q  <= 1'b0;
      resv_valid_q    <= 1'b0;
      resv_paddr_q    <= 30'd0;

      mmio_busy_q      <= 1'b0;
      mmio_req_sent_q  <= 1'b0;
      mmio_is_load_q   <= 1'b0;
      mmio_lq_idx_q    <= 3'd0;
      mmio_wb_valid_q  <= 1'b0;
      mmio_wb_rdata_q  <= 32'd0;
      mmio_wb_err_q    <= 1'b0;
      mmio_wb_lq_idx_q <= 3'd0;
      stlf_wb_valid_q  <= 1'b0;
      stlf_wb_lq_idx_q <= 3'd0;
      stlf_wb_data_q   <= 32'd0;
      mem_wkp_valid_q   <= 1'b0;
      mem_wkp_pd_q      <= {CORE_PRF_W{1'b0}};
      sq_hd_buf_valid_q <= 1'b0;
      sq_hd_buf_paddr_q <= 32'd0;
      sq_hd_buf_data_q  <= 32'd0;
      sq_hd_buf_wstrb_q <= 4'd0;

      fi_state_q      <= FI_IDLE;
      fencei_done_q   <= 1'b0;
      sfence_done_q   <= 1'b0;
    end else begin
      // 1-cycle completion pulses clear by default
      fencei_done_q  <= 1'b0;
      sfence_done_q  <= sfence_fire;
      pr_imm_valid_q <= 1'b0;

      // ----------------------------------------------------------------------
      // A. EX2 -> M1 Pipeline Register Advance
      // ----------------------------------------------------------------------
      m1_valid_q <= iss_fire;

      // ----------------------------------------------------------------------
      // B. Branch Resolution Mask Clear (on non-mispred resolve)
      // ----------------------------------------------------------------------
      if (br_resolve) begin
        for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
          lq_br_mask_q[i] <= lq_br_mask_q[i] & ~br_redir_i.chkpt_mask;
        end
        for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
          sq_br_mask_q[i] <= sq_br_mask_q[i] & ~br_redir_i.chkpt_mask;
        end
      end

      // ----------------------------------------------------------------------
      // C. LQ Replay Rotating Cursor Advance
      // ----------------------------------------------------------------------
      if (has_lq_replay) begin
        lq_replay_rr_q <= lq_replay_idx + 3'd1;
      end

      // ----------------------------------------------------------------------
      // D. M1 Stage Processing (Normal Loads, Normal Stores, Atomics)
      // ----------------------------------------------------------------------
      if (m1_is_normal_store) begin
        if (m1_misaligned_q) begin
          sq_addr_valid_q[m1_sq_idx_q] <= 1'b1;
          sq_need_tlb_q[m1_sq_idx_q]   <= 1'b0;
          sq_exc_q[m1_sq_idx_q]        <= 1'b1;
          sq_wb_pend_q[m1_sq_idx_q]    <= 1'b1;
        end else if (!dtlb_hit) begin
          // dTLB miss or cached A=1,D=0 re-walk -> park in SQ and run PTW
          sq_addr_valid_q[m1_sq_idx_q] <= 1'b0;
          sq_need_tlb_q[m1_sq_idx_q]   <= 1'b1;
        end else if (dtlb_fault) begin
          sq_addr_valid_q[m1_sq_idx_q] <= 1'b1;
          sq_need_tlb_q[m1_sq_idx_q]   <= 1'b0;
          sq_exc_q[m1_sq_idx_q]        <= 1'b1;
          sq_wb_pend_q[m1_sq_idx_q]    <= 1'b1;
        end else if (!pma_is_ram(dtlb_paddr) && !pma_is_mmio_rw(dtlb_paddr)) begin
          sq_addr_valid_q[m1_sq_idx_q] <= 1'b1;
          sq_need_tlb_q[m1_sq_idx_q]   <= 1'b0;
          sq_exc_q[m1_sq_idx_q]        <= 1'b1;
          sq_wb_pend_q[m1_sq_idx_q]    <= 1'b1;
        end else begin
          sq_addr_valid_q[m1_sq_idx_q] <= 1'b1;
          sq_need_tlb_q[m1_sq_idx_q]   <= 1'b0;
          sq_exc_q[m1_sq_idx_q]        <= 1'b0;
          sq_wb_pend_q[m1_sq_idx_q]    <= 1'b1;
        end
      end

      if (m1_is_normal_load) begin
        if (m1_misaligned_q) begin
          lq_state_q[m1_lq_idx_q] <= LQ_FAULT_WB;
        end else if (!dtlb_hit) begin
          lq_state_q[m1_lq_idx_q] <= LQ_NEED_TLB;
        end else if (dtlb_fault) begin
          lq_state_q[m1_lq_idx_q] <= LQ_FAULT_WB;
        end else if (!pma_is_ram(dtlb_paddr) && !pma_is_mmio_r(dtlb_paddr)) begin
          lq_state_q[m1_lq_idx_q] <= LQ_FAULT_WB;
        end else if (!pma_is_ram(dtlb_paddr)) begin
          // Uncached MMIO / BootROM Load -> wait for ROB head
          lq_state_q[m1_lq_idx_q] <= LQ_WAIT_DISAMB;
        end else if (stlf_take_m1) begin
          lq_state_q[m1_lq_idx_q] <= LQ_DONE;
        end else if (m1_load_dc_fire) begin
          lq_state_q[m1_lq_idx_q] <= LQ_RD_SENT;
        end else begin
          lq_state_q[m1_lq_idx_q] <= LQ_WAIT_DISAMB;
        end
      end

      // ----------------------------------------------------------------------
      // E. LQ State Transitions (Replay, D$ Response, MSHR Wakeup, WB Done)
      // ----------------------------------------------------------------------
      if (lq_replay_dc_fire) begin
        lq_state_q[lq_replay_idx] <= LQ_RD_SENT;
      end
      if (stlf_take_replay) begin
        lq_state_q[lq_replay_idx] <= LQ_DONE;
      end
      // Registered load wakeup pipeline FF (cleared on global_flush)
      if (global_flush) begin
        mem_wkp_valid_q <= 1'b0;
      end else begin
        mem_wkp_valid_q <= mem_wkp_comb;
        if (mem_wkp_comb) begin
          mem_wkp_pd_q <= mem_wb_o.pd;
        end
      end

      // Registered STLF writeback pipeline register update
      if (stlf_take_replay) begin
        stlf_wb_valid_q  <= 1'b1;
        stlf_wb_lq_idx_q <= lq_replay_idx;
        stlf_wb_data_q   <= cam_stlf_data;
      end else if (stlf_take_m1) begin
        stlf_wb_valid_q  <= 1'b1;
        stlf_wb_lq_idx_q <= m1_lq_idx_q;
        stlf_wb_data_q   <= cam_stlf_data;
      end else if (stlf_wb_valid_q && (wb_take_stlf || stlf_wb_killed)) begin
        stlf_wb_valid_q  <= 1'b0;
      end
      if (wb_take_dc_load) begin
        lq_state_q[dc_load_hit_idx] <= LQ_DONE;
      end
      if (wb_take_lq_fault) begin
        lq_state_q[lq_fault_wb_idx] <= LQ_DONE;
      end
      if (wb_take_sq_pend) begin
        sq_wb_pend_q[sq_wb_pend_idx] <= 1'b0;
      end
      if (wb_take_mmio_load) begin
        mmio_wb_valid_q               <= 1'b0;
        lq_state_q[mmio_wb_lq_idx_q]  <= LQ_DONE;
      end

      // D-Cache Load Miss handling (for normal LQ loads)
      if (dc_rd_rsp_valid && !dc_rd_rsp_hit && !dc_rd_rsp_is_ptw && !dc_rd_rsp_id[3]) begin
        logic [2:0] l;
        l = dc_rd_rsp_id[2:0];
        if (lq_valid_q[l] && (lq_state_q[l] == LQ_RD_SENT)) begin
          // If MSHR finished/freed on this exact cycle, retry immediately (zero hang!)
          if (dc_mshr_done_valid || !dc_mshr_busy) begin
            lq_state_q[l] <= LQ_WAIT_DISAMB;
          end else begin
            lq_state_q[l] <= LQ_WAIT_MSHR;
          end
        end
      end

      // Wake up all LQ_WAIT_MSHR entries whenever MSHR completes or goes idle
      if (dc_mshr_done_valid || !dc_mshr_busy) begin
        for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
          if (lq_valid_q[i] && (lq_state_q[i] == LQ_WAIT_MSHR)) begin
            if (dc_mshr_done_valid && dc_mshr_done_err &&
                ({lq_ppn_q[i], lq_vaddr_q[i][11:5]} == dc_mshr_done_line)) begin
              lq_state_q[i] <= LQ_FAULT_WB;
            end else begin
              lq_state_q[i] <= LQ_WAIT_DISAMB;
            end
          end
        end
      end

      // ----------------------------------------------------------------------
      // F. PTW Launch & Completion Delivery (iTLB / LQ / SQ / Atomic)
      // ----------------------------------------------------------------------
      if (ptw_req.valid && ptw_req_ready) begin
        ptw_owner_q    <= ptw_next_owner;
        ptw_for_amo_q  <= ptw_next_for_amo;
        ptw_idx_q      <= ptw_next_idx;
        ptw_is_store_q <= ptw_next_is_store;
        ptw_vaddr_q    <= ptw_req.vaddr;
      end else if (ptw_kill && !ptw_busy) begin
        ptw_owner_q <= PTW_OWN_NONE;
      end

      if (ptw_rsp_valid_clean) begin
        if ((ptw_owner_q == PTW_OWN_LQ) && lq_valid_q[ptw_idx_q] &&
            (lq_state_q[ptw_idx_q] == LQ_NEED_TLB)) begin
          if (ptw_rsp_any_acc_fault || ptw_rsp_any_page_fault ||
              (!pma_is_ram(ptw_rsp_paddr) && !pma_is_mmio_r(ptw_rsp_paddr))) begin
            lq_state_q[ptw_idx_q] <= LQ_FAULT_WB;
          end else begin
            lq_state_q[ptw_idx_q] <= LQ_WAIT_DISAMB;
          end
        end else if ((ptw_owner_q == PTW_OWN_SQ) && !ptw_for_amo_q &&
                     sq_valid_q[ptw_idx_q] && sq_need_tlb_q[ptw_idx_q]) begin
          sq_need_tlb_q[ptw_idx_q]   <= 1'b0;
          sq_addr_valid_q[ptw_idx_q] <= 1'b1;
          sq_wb_pend_q[ptw_idx_q]    <= 1'b1;
          if (ptw_rsp_any_acc_fault || ptw_rsp_any_page_fault ||
              (!pma_is_ram(ptw_rsp_paddr) && !pma_is_mmio_rw(ptw_rsp_paddr))) begin
            sq_exc_q[ptw_idx_q] <= 1'b1;
          end else begin
            sq_exc_q[ptw_idx_q] <= 1'b0;
          end
        end
      end

      // ----------------------------------------------------------------------
      // G. Coherent PTW PTE Reader FSM
      // ----------------------------------------------------------------------
      case (pr_state_q)
        PR_IDLE: begin
          if (ptw_mem_req_valid && !pr_imm_valid_q) begin
            if (!ptw_pma_ok) begin
              pr_imm_valid_q <= 1'b1;
              pr_imm_rdata_q <= 32'd0;
              pr_imm_err_q   <= 1'b1;
            end else if (sq_pte_full_hit) begin
              pr_imm_valid_q <= 1'b1;
              pr_imm_rdata_q <= sq_pte_data;
              pr_imm_err_q   <= 1'b0;
            end else if (!sq_pte_partial_hit && dc_rd_req_ready) begin
              pr_paddr_q <= ptw_mem_req_paddr;
              pr_state_q <= PR_WAIT_DC;
            end
          end
        end

        PR_WAIT_DC: begin
          if (dc_rd_rsp_valid && dc_rd_rsp_is_ptw) begin
            if (dc_rd_rsp_hit) begin
              pr_state_q <= PR_IDLE;
            end else if (dc_mshr_done_valid || !dc_mshr_busy) begin
              pr_state_q <= PR_RETRY_DC;
            end else begin
              pr_state_q <= PR_WAIT_MSHR;
            end
          end
        end

        PR_WAIT_MSHR: begin
          if (dc_mshr_done_valid || !dc_mshr_busy) begin
            if (dc_mshr_done_valid && dc_mshr_done_err &&
                (dc_mshr_done_line == pr_paddr_q[31:5])) begin
              pr_state_q <= PR_IDLE;
            end else begin
              pr_state_q <= PR_RETRY_DC;
            end
          end
        end

        PR_RETRY_DC: begin
          if (dc_rd_req_ready) begin
            pr_state_q <= PR_WAIT_DC;
          end
        end

        default: pr_state_q <= PR_IDLE;
      endcase

      // ----------------------------------------------------------------------
      // H. SQ Head RAM-Drain Buffer, Atomic Engine & Reservation
      // ----------------------------------------------------------------------
      if (sq_drain_ram_fire || dc_clean_all_busy || (ae_state_q != AE_IDLE)) begin
        sq_hd_buf_valid_q <= 1'b0;
      end else if (!sq_hd_buf_valid_q && sq_drain_ram_req) begin
        sq_hd_buf_valid_q <= 1'b1;
        sq_hd_buf_paddr_q <= {sq_ppn_q[sq_hd], sq_vaddr_q[sq_hd][11:0]};
        sq_hd_buf_data_q  <= sq_data_q[sq_hd];
        sq_hd_buf_wstrb_q <= sq_wstrb_q[sq_hd];
      end

      // Clear reservation on any committed RAM store draining to the reserved word
      if (sq_drain_ram_fire && resv_valid_q && (sq_hd_buf_paddr_q[31:2] == resv_paddr_q)) begin
        resv_valid_q <= 1'b0;
      end

      case (ae_state_q)
        AE_IDLE: begin
          if (m1_active && m1_is_atomic_q) begin
            if (m1_misaligned_q) begin
              ae_exc_valid_q <= 1'b1;
              ae_state_q     <= AE_WB;
            end else if (!dtlb_hit) begin
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_NEED_TLB;
            end else if (dtlb_fault) begin
              ae_exc_valid_q <= 1'b1;
              ae_state_q     <= AE_WB;
            end else if (!pma_is_ram(dtlb_paddr)) begin
              ae_exc_valid_q <= 1'b1;
              ae_state_q     <= AE_WB;
            end else if (m1_op_q == LSU_LR) begin
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_LR_RD;
            end else if (m1_op_q == LSU_SC) begin
              resv_valid_q   <= 1'b0;
              ae_exc_valid_q <= 1'b0;
              if (resv_valid_q && (resv_paddr_q == dtlb_paddr[31:2])) begin
                ae_state_q <= AE_WR_DC;
              end else begin
                ae_state_q <= AE_WB;
              end
            end else begin
              // AMO*: clear matching reservation, issue RMW directly on D-Cache
              if (resv_valid_q && (resv_paddr_q == dtlb_paddr[31:2])) begin
                resv_valid_q <= 1'b0;
              end
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_WR_DC;
            end
          end
        end

        AE_NEED_TLB: begin
          if (ptw_rsp_valid_clean && (ptw_owner_q == PTW_OWN_SQ) && ptw_for_amo_q) begin
            if (ptw_rsp_any_acc_fault || ptw_rsp_any_page_fault || !pma_is_ram(ptw_rsp_paddr)) begin
              ae_exc_valid_q <= 1'b1;
              ae_state_q     <= AE_WB;
            end else if (ae_op_q == LSU_LR) begin
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_LR_RD;
            end else if (ae_op_q == LSU_SC) begin
              resv_valid_q   <= 1'b0;
              ae_exc_valid_q <= 1'b0;
              if (resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2])) begin
                ae_state_q <= AE_WR_DC;
              end else begin
                ae_state_q <= AE_WB;
              end
            end else begin
              if (resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2])) begin
                resv_valid_q <= 1'b0;
              end
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_WR_DC;
            end
          end
        end

        AE_LR_RD: begin
          if (ae_lr_dc_fire) begin
            ae_state_q <= AE_LR_WAIT_DC;
          end
        end

        AE_LR_WAIT_DC: begin
          if (dc_rd_rsp_valid && !dc_rd_rsp_is_ptw && dc_rd_rsp_id[3]) begin
            if (dc_rd_rsp_hit) begin
              resv_valid_q   <= 1'b1;
              resv_paddr_q   <= ae_paddr_q[31:2];
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_WB;
            end else if (dc_mshr_done_valid || !dc_mshr_busy) begin
              ae_state_q <= AE_LR_RD;
            end else begin
              ae_state_q <= AE_LR_WAIT_MSHR;
            end
          end
        end

        AE_LR_WAIT_MSHR: begin
          if (dc_mshr_done_valid || !dc_mshr_busy) begin
            if (dc_mshr_done_valid && dc_mshr_done_err &&
                (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
              ae_exc_valid_q <= 1'b1;
              ae_state_q     <= AE_WB;
            end else begin
              ae_state_q <= AE_LR_RD;
            end
          end
        end

        AE_WR_DC: begin
          if (ae_wr_dc_fire) begin
            if (ae_op_q == LSU_AMO) begin
              ae_state_q <= AE_AMO_WAIT_RSP;
            end else begin
              // SC.W succeeded in writing D-Cache!
              ae_exc_valid_q <= 1'b0;
              ae_state_q     <= AE_WB;
            end
          end else if (dc_mshr_done_valid && dc_mshr_done_err &&
                       (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
            ae_exc_valid_q <= 1'b1;
            ae_state_q     <= AE_WB;
          end
        end

        AE_AMO_WAIT_RSP: begin
          if (dc_amo_rsp_valid) begin
            ae_exc_valid_q <= 1'b0;
            ae_state_q     <= AE_WB;
          end
        end

        AE_WB: begin
          if (wb_take_ae) begin
            if (ae_has_sq_q && sq_valid_q[ae_sq_idx_q]) begin
              sq_addr_valid_q[ae_sq_idx_q]   <= 1'b1;
              sq_already_done_q[ae_sq_idx_q] <= 1'b1;
            end
            if (ae_has_lq_q && lq_valid_q[ae_lq_idx_q]) begin
              lq_state_q[ae_lq_idx_q] <= LQ_DONE;
            end
            ae_state_q <= AE_IDLE;
          end
        end

        default: ae_state_q <= AE_IDLE;
      endcase

      // ----------------------------------------------------------------------
      // I. Uncached MMIO Channel FSM
      // ----------------------------------------------------------------------
      if (!mmio_busy_q) begin
        if (sq_drain_mmio_req) begin
          mmio_busy_q     <= 1'b1;
          mmio_req_sent_q <= 1'b0;
          mmio_is_load_q  <= 1'b0;
        end else if (has_lq_mmio_rdy && !global_flush) begin
          mmio_busy_q             <= 1'b1;
          mmio_req_sent_q         <= 1'b0;
          mmio_is_load_q          <= 1'b1;
          mmio_lq_idx_q           <= lq_mmio_idx;
          lq_state_q[lq_mmio_idx] <= LQ_WAIT_MMIO;
        end
      end else begin
        if (!mmio_req_sent_q) begin
          if (mmio_req_ready_i) begin
            mmio_req_sent_q <= 1'b1;
          end
        end else if (mmio_rsp_i.valid) begin
          mmio_busy_q     <= 1'b0;
          mmio_req_sent_q <= 1'b0;
          if (mmio_is_load_q && !global_flush && lq_valid_q[mmio_lq_idx_q]) begin
            mmio_wb_valid_q  <= 1'b1;
            mmio_wb_rdata_q  <= mmio_rsp_i.rdata;
            mmio_wb_err_q    <= mmio_rsp_i.err;
            mmio_wb_lq_idx_q <= mmio_lq_idx_q;
          end
        end
      end

      // ----------------------------------------------------------------------
      // J. FENCE.I State Machine (Drain Committed SQ -> D$ CLEAN_ALL -> Done)
      // ----------------------------------------------------------------------
      case (fi_state_q)
        FI_IDLE: begin
          if (trap_flush_i.fencei_valid && !fencei_done_q) begin
            fi_state_q <= FI_DRAIN_SQ;
          end
        end

        FI_DRAIN_SQ: begin
          if (dc_clean_all_req) begin
            fi_state_q <= FI_CLEAN_DC;
          end
        end

        FI_CLEAN_DC: begin
          if (dc_clean_all_done) begin
            fencei_done_q <= 1'b1;
            fi_state_q    <= FI_IDLE;
          end
        end

        default: fi_state_q <= FI_IDLE;
      endcase

      // ----------------------------------------------------------------------
      // K. ROB Commit Notifications (Store Commit & Load Retire) + SQ Drain
      // ----------------------------------------------------------------------
      if (comm_store_valid_i) begin
        sq_committed_q[comm_sq_idx_i] <= 1'b1;
      end

      if (sq_drain_pop) begin
        sq_valid_q[sq_hd]        <= 1'b0;
        sq_committed_q[sq_hd]    <= 1'b0;
        sq_addr_valid_q[sq_hd]   <= 1'b0;
        sq_need_tlb_q[sq_hd]     <= 1'b0;
        sq_wb_pend_q[sq_hd]      <= 1'b0;
        sq_exc_q[sq_hd]          <= 1'b0;
        sq_already_done_q[sq_hd] <= 1'b0;
        sq_head_q                <= sq_head_next;
        for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
          lq_older_sq_mask_q[i][sq_hd] <= 1'b0;
        end
      end

      if (comm_load_valid_i[0]) begin
        lq_valid_q[comm_lq_idx_i[0]] <= 1'b0;
        lq_state_q[comm_lq_idx_i[0]] <= LQ_ALLOC;
      end
      if (comm_load_valid_i[1]) begin
        lq_valid_q[comm_lq_idx_i[1]] <= 1'b0;
        lq_state_q[comm_lq_idx_i[1]] <= LQ_ALLOC;
      end
      if (|comm_load_valid_i) begin
        lq_head_q <= lq_head_next;
      end

      // ----------------------------------------------------------------------
      // L. 2-Wide Allocation, Branch Mispredict Rollback & Global Trap Flush
      // ----------------------------------------------------------------------
      if (global_flush) begin
        // Trap / MRET / SRET / FENCE flush: clear ALL speculative LQ/M1/Atomic & reservation,
        // while STRICTLY preserving committed SQ entries so they finish draining!
        lq_head_q       <= 4'd0;
        lq_tail_q       <= 4'd0;
        lq_valid_q      <= 8'd0;
        for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
          lq_state_q[i] <= LQ_ALLOC;
        end

        for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
          logic s_comm_keep;
          s_comm_keep = (sq_committed_q[i] || (comm_store_valid_i && (comm_sq_idx_i == i[2:0]))) &&
                        !(sq_drain_pop && (sq_hd == i[2:0]));
          if (!s_comm_keep) begin
            sq_valid_q[i]        <= 1'b0;
            sq_committed_q[i]    <= 1'b0;
            sq_addr_valid_q[i]   <= 1'b0;
            sq_need_tlb_q[i]     <= 1'b0;
            sq_wb_pend_q[i]      <= 1'b0;
            sq_exc_q[i]          <= 1'b0;
            sq_already_done_q[i] <= 1'b0;
          end
        end
        sq_tail_q       <= sq_head_q + sq_comm_survive_cnt;
        m1_valid_q      <= 1'b0;
        ae_state_q      <= AE_IDLE;
        resv_valid_q    <= 1'b0;
        mmio_wb_valid_q <= 1'b0;
        stlf_wb_valid_q <= 1'b0;
      end else if (br_mispred) begin
        // 1-Cycle Branch Mispredict Squash & Exact Circular Tail Rollback
        for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
          if (lq_valid_q[i] && |(lq_br_mask_q[i] & br_redir_i.chkpt_mask)) begin
            lq_valid_q[i] <= 1'b0;
            lq_state_q[i] <= LQ_ALLOC;
          end
        end
        lq_tail_q <= lq_head_q + lq_survive_cnt;

        for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
          logic s_comm;
          s_comm = sq_committed_q[i] || (comm_store_valid_i && (comm_sq_idx_i == i[2:0]));
          if (sq_valid_q[i] && !s_comm && |(sq_br_mask_q[i] & br_redir_i.chkpt_mask)) begin
            sq_valid_q[i]        <= 1'b0;
            sq_addr_valid_q[i]   <= 1'b0;
            sq_need_tlb_q[i]     <= 1'b0;
            sq_wb_pend_q[i]      <= 1'b0;
            sq_exc_q[i]          <= 1'b0;
            sq_already_done_q[i] <= 1'b0;
            for (int l = 0; l < CORE_LQ_ENTRIES; l = l + 1) begin
              lq_older_sq_mask_q[l][i] <= 1'b0;
            end
          end
        end
        sq_tail_q <= sq_head_q + sq_survive_cnt;
      end else begin
        // Normal 2-Wide Dispatch Allocation into LQ & SQ
        if (lq_alloc0) begin
          lq_valid_q[lq_slot0_idx]         <= 1'b1;
          lq_state_q[lq_slot0_idx]         <= LQ_ALLOC;
          lq_rob_idx_q[lq_slot0_idx]       <= alloc_i[0].rob_idx;
          lq_br_mask_q[lq_slot0_idx]       <= br_resolve
                                              ? (alloc_i[0].br_dep_mask & ~br_redir_i.chkpt_mask)
                                              :  alloc_i[0].br_dep_mask;
          lq_older_sq_mask_q[lq_slot0_idx] <= sq_live_mask_now;
        end
        if (lq_alloc1) begin
          lq_valid_q[lq_slot1_idx]         <= 1'b1;
          lq_state_q[lq_slot1_idx]         <= LQ_ALLOC;
          lq_rob_idx_q[lq_slot1_idx]       <= alloc_i[1].rob_idx;
          lq_br_mask_q[lq_slot1_idx]       <= br_resolve
                                              ? (alloc_i[1].br_dep_mask & ~br_redir_i.chkpt_mask)
                                              :  alloc_i[1].br_dep_mask;
          lq_older_sq_mask_q[lq_slot1_idx] <= sq_live_mask_lane1;
        end
        if (lq_alloc0 || lq_alloc1) begin
          lq_tail_q <= lq_tail_q + {3'd0, lq_alloc0} + {3'd0, lq_alloc1};
        end

        if (sq_alloc0) begin
          sq_valid_q[sq_slot0_idx]        <= 1'b1;
          sq_committed_q[sq_slot0_idx]    <= 1'b0;
          sq_addr_valid_q[sq_slot0_idx]   <= 1'b0;
          sq_need_tlb_q[sq_slot0_idx]     <= 1'b0;
          sq_wb_pend_q[sq_slot0_idx]      <= 1'b0;
          sq_exc_q[sq_slot0_idx]          <= 1'b0;
          sq_already_done_q[sq_slot0_idx] <= 1'b0;
          sq_rob_idx_q[sq_slot0_idx]      <= alloc_i[0].rob_idx;
          sq_br_mask_q[sq_slot0_idx]      <= br_resolve
                                             ? (alloc_i[0].br_dep_mask & ~br_redir_i.chkpt_mask)
                                             :  alloc_i[0].br_dep_mask;
        end
        if (sq_alloc1) begin
          sq_valid_q[sq_slot1_idx]        <= 1'b1;
          sq_committed_q[sq_slot1_idx]    <= 1'b0;
          sq_addr_valid_q[sq_slot1_idx]   <= 1'b0;
          sq_need_tlb_q[sq_slot1_idx]     <= 1'b0;
          sq_wb_pend_q[sq_slot1_idx]      <= 1'b0;
          sq_exc_q[sq_slot1_idx]          <= 1'b0;
          sq_already_done_q[sq_slot1_idx] <= 1'b0;
          sq_rob_idx_q[sq_slot1_idx]      <= alloc_i[1].rob_idx;
          sq_br_mask_q[sq_slot1_idx]      <= br_resolve
                                             ? (alloc_i[1].br_dep_mask & ~br_redir_i.chkpt_mask)
                                             :  alloc_i[1].br_dep_mask;
        end
        if (sq_alloc0 || sq_alloc1) begin
          sq_tail_q <= sq_tail_q + {3'd0, sq_alloc0} + {3'd0, sq_alloc1};
        end
      end
    end
  end

  // ==========================================================================
  // 15. Unreset Payload FF Arrays (Compact SKY130 dfxtp_2 Cells)
  // ==========================================================================
  always_ff @(posedge clk_i) begin
    // EX2 -> M1 payload capture
    if (iss_fire) begin
      m1_op_q         <= mem_iss_i.lsu_op;
      m1_amo_op_q     <= mem_iss_i.amo_op;
      m1_is_store_q   <= mem_iss_i.is_store;
      m1_is_load_q    <= mem_iss_i.is_load;
      m1_is_atomic_q  <= iss_is_atomic;
      m1_vaddr_q      <= iss_vaddr;
      m1_store_data_q <= align_store_data(mem_iss_i.lsu_op, mem_iss_i.store_val);
      m1_byte_mask_q  <= calc_byte_mask(mem_iss_i.lsu_op, iss_vaddr[1:0]);
      m1_misaligned_q <= calc_misaligned(mem_iss_i.lsu_op, iss_vaddr[1:0]);
      m1_rob_idx_q    <= mem_iss_i.rob_idx;
      m1_pd_q         <= mem_iss_i.pd;
      m1_rd_en_q      <= mem_iss_i.rd_en;
      m1_lq_idx_q     <= mem_iss_i.lq_idx;
      m1_sq_idx_q     <= mem_iss_i.sq_idx;
      m1_br_mask_q    <= br_resolve
                         ? (mem_iss_i.br_dep_mask & ~br_redir_i.chkpt_mask)
                         :  mem_iss_i.br_dep_mask;
    end else if (br_resolve && m1_valid_q) begin
      m1_br_mask_q    <= m1_br_mask_q & ~br_redir_i.chkpt_mask;
    end

    // M1 -> SQ payload capture
    if (m1_is_normal_store) begin
      sq_vaddr_q[m1_sq_idx_q] <= m1_vaddr_q;
      sq_data_q[m1_sq_idx_q]  <= m1_store_data_q;
      sq_wstrb_q[m1_sq_idx_q] <= m1_byte_mask_q;
      if (m1_misaligned_q) begin
        sq_exc_code_q[m1_sq_idx_q] <= EXC_STORE_MISALIGNED;
      end else if (dtlb_hit) begin
        sq_ppn_q[m1_sq_idx_q]     <= dtlb_paddr[31:12];
        sq_is_mmio_q[m1_sq_idx_q] <= !pma_is_ram(dtlb_paddr);
        if (dtlb_fault) begin
          sq_exc_code_q[m1_sq_idx_q] <= EXC_STORE_PAGE_FAULT;
        end else if (!pma_is_ram(dtlb_paddr) && !pma_is_mmio_rw(dtlb_paddr)) begin
          sq_exc_code_q[m1_sq_idx_q] <= EXC_STORE_ACCESS_FAULT;
        end else begin
          sq_exc_code_q[m1_sq_idx_q] <= EXC_NONE;
        end
      end
    end

    // M1 -> LQ payload capture
    if (m1_is_normal_load) begin
      lq_pd_q[m1_lq_idx_q]    <= m1_pd_q;
      lq_rd_en_q[m1_lq_idx_q] <= m1_rd_en_q;
      lq_op_q[m1_lq_idx_q]    <= m1_op_q;
      lq_vaddr_q[m1_lq_idx_q] <= m1_vaddr_q;
      lq_rmask_q[m1_lq_idx_q] <= m1_byte_mask_q;
      if (m1_misaligned_q) begin
        lq_exc_code_q[m1_lq_idx_q] <= EXC_LOAD_MISALIGNED;
      end else if (dtlb_hit) begin
        lq_ppn_q[m1_lq_idx_q]     <= dtlb_paddr[31:12];
        lq_is_mmio_q[m1_lq_idx_q] <= !pma_is_ram(dtlb_paddr);
        if (dtlb_fault) begin
          lq_exc_code_q[m1_lq_idx_q] <= EXC_LOAD_PAGE_FAULT;
        end else if (!pma_is_ram(dtlb_paddr) && !pma_is_mmio_r(dtlb_paddr)) begin
          lq_exc_code_q[m1_lq_idx_q] <= EXC_LOAD_ACCESS_FAULT;
        end else begin
          lq_exc_code_q[m1_lq_idx_q] <= EXC_NONE;
        end
      end
    end

    // MSHR bus error payload update for LQ_WAIT_MSHR entries
    if (dc_mshr_done_valid && dc_mshr_done_err) begin
      for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
        if (lq_valid_q[i] && (lq_state_q[i] == LQ_WAIT_MSHR) &&
            ({lq_ppn_q[i], lq_vaddr_q[i][11:5]} == dc_mshr_done_line)) begin
          lq_exc_code_q[i] <= EXC_LOAD_ACCESS_FAULT;
        end
      end
    end

    // PTW completion payload updates for LQ & SQ
    if (ptw_rsp_valid_clean) begin
      if ((ptw_owner_q == PTW_OWN_LQ) && lq_valid_q[ptw_idx_q] &&
          (lq_state_q[ptw_idx_q] == LQ_NEED_TLB)) begin
        lq_ppn_q[ptw_idx_q]     <= ptw_rsp_paddr[31:12];
        lq_is_mmio_q[ptw_idx_q] <= !pma_is_ram(ptw_rsp_paddr);
        if (ptw_rsp_any_acc_fault) begin
          lq_exc_code_q[ptw_idx_q] <= EXC_LOAD_ACCESS_FAULT;
        end else if (ptw_rsp_any_page_fault) begin
          lq_exc_code_q[ptw_idx_q] <= EXC_LOAD_PAGE_FAULT;
        end else if (!pma_is_ram(ptw_rsp_paddr) && !pma_is_mmio_r(ptw_rsp_paddr)) begin
          lq_exc_code_q[ptw_idx_q] <= EXC_LOAD_ACCESS_FAULT;
        end else begin
          lq_exc_code_q[ptw_idx_q] <= EXC_NONE;
        end
      end else if ((ptw_owner_q == PTW_OWN_SQ) && !ptw_for_amo_q &&
                   sq_valid_q[ptw_idx_q] && sq_need_tlb_q[ptw_idx_q]) begin
        sq_ppn_q[ptw_idx_q]     <= ptw_rsp_paddr[31:12];
        sq_is_mmio_q[ptw_idx_q] <= !pma_is_ram(ptw_rsp_paddr);
        if (ptw_rsp_any_acc_fault) begin
          sq_exc_code_q[ptw_idx_q] <= EXC_STORE_ACCESS_FAULT;
        end else if (ptw_rsp_any_page_fault) begin
          sq_exc_code_q[ptw_idx_q] <= EXC_STORE_PAGE_FAULT;
        end else if (!pma_is_ram(ptw_rsp_paddr) && !pma_is_mmio_rw(ptw_rsp_paddr)) begin
          sq_exc_code_q[ptw_idx_q] <= EXC_STORE_ACCESS_FAULT;
        end else begin
          sq_exc_code_q[ptw_idx_q] <= EXC_NONE;
        end
      end
    end

    // Atomic engine payload capture
    if ((ae_state_q == AE_IDLE) && m1_active && m1_is_atomic_q) begin
      ae_op_q         <= m1_op_q;
      ae_amo_op_q     <= m1_amo_op_q;
      ae_rob_idx_q    <= m1_rob_idx_q;
      ae_pd_q         <= m1_pd_q;
      ae_rd_en_q      <= m1_rd_en_q;
      ae_sq_idx_q     <= m1_sq_idx_q;
      ae_has_sq_q     <= sq_valid_q[m1_sq_idx_q] && (sq_rob_idx_q[m1_sq_idx_q] == m1_rob_idx_q);
      ae_lq_idx_q     <= m1_lq_idx_q;
      ae_has_lq_q     <= lq_valid_q[m1_lq_idx_q] && (lq_rob_idx_q[m1_lq_idx_q] == m1_rob_idx_q);
      ae_vaddr_q      <= m1_vaddr_q;
      ae_paddr_q      <= dtlb_paddr;
      ae_wdata_q      <= m1_store_data_q;
      ae_wb_data_q    <= 32'd1; // Default for failed SC.W
      ae_rvfi_rmask_q <= 4'd0;
      ae_rvfi_wmask_q <= 4'd0;
      ae_rvfi_rdata_q <= 32'd0;
      ae_rvfi_wdata_q <= 32'd0;

      if (m1_misaligned_q) begin
        ae_exc_code_q <= (m1_op_q == LSU_LR) ? EXC_LOAD_MISALIGNED : EXC_STORE_MISALIGNED;
      end else if (dtlb_hit && dtlb_fault) begin
        ae_exc_code_q <= (m1_op_q == LSU_LR) ? EXC_LOAD_PAGE_FAULT : EXC_STORE_PAGE_FAULT;
      end else if (dtlb_hit && !pma_is_ram(dtlb_paddr)) begin
        ae_exc_code_q <= (m1_op_q == LSU_LR) ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      end else begin
        ae_exc_code_q <= EXC_NONE;
      end
    end else if ((ae_state_q == AE_NEED_TLB) && ptw_rsp_valid_clean &&
                 (ptw_owner_q == PTW_OWN_SQ) && ptw_for_amo_q) begin
      ae_paddr_q <= ptw_rsp_paddr;
      if (ptw_rsp_any_acc_fault) begin
        ae_exc_code_q <= (ae_op_q == LSU_LR) ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      end else if (ptw_rsp_any_page_fault) begin
        ae_exc_code_q <= (ae_op_q == LSU_LR) ? EXC_LOAD_PAGE_FAULT : EXC_STORE_PAGE_FAULT;
      end else if (!pma_is_ram(ptw_rsp_paddr)) begin
        ae_exc_code_q <= (ae_op_q == LSU_LR) ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      end else if ((ae_op_q == LSU_SC) && !(resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2]))) begin
        ae_wb_data_q    <= 32'd1;
        ae_rvfi_wmask_q <= 4'd0;
      end
    end else if ((ae_state_q == AE_LR_WAIT_DC) && dc_rd_rsp_valid &&
                 !dc_rd_rsp_is_ptw && dc_rd_rsp_id[3] && dc_rd_rsp_hit) begin
      ae_wb_data_q    <= dc_rd_rsp_rdata;
      ae_rvfi_rmask_q <= 4'hF;
      ae_rvfi_wmask_q <= 4'd0;
      ae_rvfi_rdata_q <= dc_rd_rsp_rdata;
    end else if ((ae_state_q == AE_LR_WAIT_MSHR) && dc_mshr_done_valid && dc_mshr_done_err &&
                 (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
      ae_exc_code_q <= EXC_LOAD_ACCESS_FAULT;
    end else if ((ae_state_q == AE_WR_DC) && ae_wr_dc_fire && (ae_op_q == LSU_SC)) begin
      ae_wb_data_q    <= 32'd0;
      ae_rvfi_rmask_q <= 4'd0;
      ae_rvfi_wmask_q <= 4'hF;
      ae_rvfi_wdata_q <= ae_wdata_q;
    end else if ((ae_state_q == AE_WR_DC) && !ae_wr_dc_fire &&
                 dc_mshr_done_valid && dc_mshr_done_err &&
                 (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
      ae_exc_code_q <= EXC_STORE_ACCESS_FAULT;
    end else if ((ae_state_q == AE_AMO_WAIT_RSP) && dc_amo_rsp_valid) begin
      ae_wb_data_q    <= dc_amo_rsp_rdata;
      ae_rvfi_rmask_q <= 4'hF;
      ae_rvfi_wmask_q <= 4'hF;
      ae_rvfi_rdata_q <= dc_amo_rsp_rdata;
      ae_rvfi_wdata_q <= dc_amo_rsp_wdata;
    end

    // MMIO request payload capture
    if (!mmio_busy_q) begin
      if (sq_drain_mmio_req) begin
        mmio_addr_q  <= {sq_ppn_q[sq_hd], sq_vaddr_q[sq_hd][11:0]};
        mmio_wdata_q <= sq_data_q[sq_hd];
        mmio_wstrb_q <= sq_wstrb_q[sq_hd];
      end else if (has_lq_mmio_rdy && !global_flush) begin
        mmio_addr_q  <= {lq_ppn_q[lq_mmio_idx], lq_vaddr_q[lq_mmio_idx][11:0]};
        mmio_wdata_q <= 32'd0;
        mmio_wstrb_q <= lq_rmask_q[lq_mmio_idx];
      end
    end
  end

  // Unused signal sink (silences Verilator -Wall cleanly on unused struct fields)
  logic unused_mb_ok;
  assign unused_mb_ok = &{
    1'b0,
    agu_cout_unused,
    cam_paddr[1:0],
    itlb_cam_rewalk_unused,
    dtlb_need_rewalk,
    ptw_cur_is_data_unused,
    ptw_cur_vaddr_unused,
    dc_rd_rsp_mshr_alloc,
    dc_rd_rsp_paddr,
    mem_iss_i.is_serial,
    br_redir_i.chkpt_id,
    br_redir_i.rob_idx,
    br_redir_i.ftq_idx,
    br_redir_i.ftq_offset,
    br_redir_i.is_rvc,
    br_redir_i.cfi_type,
    br_redir_i.actual_taken,
    br_redir_i.target_pc,
    trap_flush_i.flush_pc,
    csr_live_i.tvm,
    csr_live_i.tw,
    csr_live_i.tsr,
    csr_live_i.irq_pending,
    csr_live_i.irq_cause,
    csr_live_i.irq_to_s
  };

endmodule
