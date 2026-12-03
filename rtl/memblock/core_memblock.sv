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
  input  mmio_rsp_t                     mmio_rsp_i,

  // --------------------------------------------------------------------------
  // Timing-Safe MBIST Sideband (2x 2KB OpenRAM D-Cache Data Arrays)
  // --------------------------------------------------------------------------
  input  logic                          mbist_en_i,
  input  logic                          mbist_csb0_i,
  input  logic                          mbist_web0_i,
  input  logic [3:0]                    mbist_wmask0_i,
  input  logic [8:0]                    mbist_addr0_i,
  input  logic [31:0]                   mbist_din0_i,
  input  logic                          mbist_csb1_i,
  input  logic [8:0]                    mbist_addr1_i,
  input  logic                          mbist_rd_p1_i,
  output logic [1:0][31:0]              mbist_rdata_o
);

  // ==========================================================================
  // 1. Pure Combinational Helper Functions (Yosys-0.38 safe: no 'return')
  //    T1-10: Exact power-of-2 bit-slice PMA matching core_csr_defs.svh bit-for-bit!
  // ==========================================================================
  function automatic logic pma_is_ram(input logic [31:0] addr);
    // SOC_RAM: 0x8000_0000 .. 0x87FF_FFFF (128 MiB)
    pma_is_ram = (addr[31:27] == 5'b10000) || (&{1'b0, addr[26:0]});
  endfunction

  function automatic logic pma_is_bootrom(input logic [31:0] addr);
    // SOC_BOOTROM: 0x0000_1000 .. 0x0000_FFFF (excludes page 0 NULL 0x0000_0000..0x0000_0FFF!)
    pma_is_bootrom = ((addr[31:16] == 16'h0000) && (|addr[15:12])) || (&{1'b0, addr[11:0]});
  endfunction

  function automatic logic pma_is_mmio_rw(input logic [31:0] addr);
    // CLINT 0x0200_0000..0x0200_FFFF | PLIC 0x0C00_0000..0x0FFF_FFFF |
    // UART0 0x1000_0000..0x1000_00FF | APBTIMER 0x1000_1000..0x1000_1FFF |
    // SYSCON 0x1000_2000..0x1000_2FFF
    logic is_1000;
    is_1000 = (addr[31:16] == 16'h1000);
    pma_is_mmio_rw =
      (addr[31:16] == 16'h0200) ||
      (addr[31:26] == 6'b000011) ||
      (is_1000 && ((addr[15:8]  == 8'h00) ||
                   (addr[15:12] == 4'h1)  ||
                   (addr[15:12] == 4'h2))) ||
      (&{1'b0, addr[7:0]});
  endfunction

  function automatic logic pma_is_mmio_r(input logic [31:0] addr);
    pma_is_mmio_r = pma_is_bootrom(addr) || pma_is_mmio_rw(addr);
  endfunction

  // Balanced 8-bit lowest-index priority encoder (3-bit idx)
  function automatic logic [2:0] pe8_lo(input logic [7:0] v);
    logic lo4_any;
    logic [1:0] lo_idx, hi_idx;
    lo4_any = |v[3:0];
    lo_idx  = v[0] ? 2'd0 : (v[1] ? 2'd1 : (v[2] ? 2'd2 : 2'd3));
    hi_idx  = v[4] ? 2'd0 : (v[5] ? 2'd1 : (v[6] ? 2'd2 : (v[7] ? 2'd3 : 2'd3)));
    pe8_lo  = lo4_any ? {1'b0, lo_idx} : {1'b1, hi_idx};
  endfunction

  // Balanced 2-level 8-bit popcount tree
  function automatic logic [3:0] popcnt8(input logic [7:0] v);
    logic [1:0] p0, p1, p2, p3;
    logic [2:0] q0, q1;
    p0 = {1'b0, v[0]} + {1'b0, v[1]};
    p1 = {1'b0, v[2]} + {1'b0, v[3]};
    p2 = {1'b0, v[4]} + {1'b0, v[5]};
    p3 = {1'b0, v[6]} + {1'b0, v[7]};
    q0 = {1'b0, p0} + {1'b0, p1};
    q1 = {1'b0, p2} + {1'b0, p3};
    popcnt8 = {1'b0, q0} + {1'b0, q1};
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
  logic [3:0]                lq_head_q, lq_tail_q, lq_free_cnt_q;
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
  logic [3:0]                sq_head_q, sq_tail_q, sq_free_cnt_q;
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

  // T2-2: Registered iTLB miss handoff before u_ptw (severs 9.3mm u_ftq->u_ifu->u_ptw path!)
  logic                      itlb_miss_req_q;
  logic [31:0]               itlb_miss_vaddr_q;

  // T2-1: Registered S1 SQ STLF CAM pipeline registers (parallel with D$ S1 tag compare!)
  logic                      s1_stlf_valid_q;
  logic [2:0]                s1_stlf_lq_idx_q;
  logic [31:0]               s1_stlf_paddr_q;
  logic [3:0]                s1_stlf_rmask_q;
  logic [7:0]                s1_stlf_older_mask_q;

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
`ifndef TARGET_SKY130
  logic [31:0]               ae_rvfi_rdata_q;
  logic [31:0]               ae_rvfi_wdata_q;
  logic [3:0]                ae_rvfi_rmask_q;
  logic [3:0]                ae_rvfi_wmask_q;
`endif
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
  logic [CORE_ROB_W-1:0]     mmio_wb_rob_idx_q;
  logic                      mmio_wb_rd_en_q;
  logic [CORE_PRF_W-1:0]     mmio_wb_pd_q;
  logic [31:0]               mmio_wb_data_q;
  logic [31:0]               mmio_wb_vaddr_q;
  logic                      mmio_wb_err_q;
  logic [2:0]                mmio_wb_lq_idx_q;
`ifndef TARGET_SKY130
  logic [31:0]               mmio_wb_rdata_q;
`endif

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
    .dmem_rsp_ready_o    (dmem_rsp_ready_o),
    .mbist_en_i          (mbist_en_i),
    .mbist_csb0_i        (mbist_csb0_i),
    .mbist_web0_i        (mbist_web0_i),
    .mbist_wmask0_i      (mbist_wmask0_i),
    .mbist_addr0_i       (mbist_addr0_i),
    .mbist_din0_i        (mbist_din0_i),
    .mbist_csb1_i        (mbist_csb1_i),
    .mbist_addr1_i       (mbist_addr1_i),
    .mbist_rd_p1_i       (mbist_rd_p1_i),
    .mbist_rdata_o       (mbist_rdata_o)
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

  logic       lq_alloc0, lq_alloc1;
  logic       sq_alloc0, sq_alloc1;

  // Registered 0.0ns free-count outputs (cuts u_memblock -> u_rename -> u_iq by -1.1ns!)
  assign lq_free_cnt_o = lq_free_cnt_q;
  assign sq_free_cnt_o = sq_free_cnt_q;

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
  assign ptw_rsp_any_page_fault = ptw_rsp.fault || (ptw_rsp.pte_flags[0] && ptw_rsp_perm_fault);
  assign ptw_rsp_any_acc_fault  = ptw_rsp.access_fault && !ptw_rsp_any_page_fault;

  // iTLB direct response & PMA pre-filtering:
  // Only executable RAM/BootROM non-zero-superpage entries ever install into u_itlb, so
  // Sv32 CAM hits are guaranteed PMA-OK; bare/M-mode checks PMA on itlb_req_vaddr_i in parallel!
  logic itlb_sv32_en;
  logic itlb_ptw_direct_hit;
  logic itlb_pma_ok_cam;
  logic itlb_pma_ok_ptw;

  assign itlb_sv32_en    = (csr_live_i.priv != PRIV_M) && csr_live_i.satp[31];
  assign itlb_pma_ok_ptw = pma_is_ram(ptw_rsp_paddr) || pma_is_bootrom(ptw_rsp_paddr);
  assign itlb_pma_ok_cam = itlb_sv32_en ? 1'b1
                                        : (pma_is_ram(itlb_req_vaddr_i) || pma_is_bootrom(itlb_req_vaddr_i));

  // Refill iTLB/dTLB ONLY when V=1, A=1, no structural/access fault, and (for store) no fault!
  // Crucially: A=0 NEVER installs; Load caching A=1,D=0 installs; Store re-walk with D=0 faults
  // without clobbering, and Store re-walk with D=1 overwrites in-place!
  assign itlb_refill_valid = ptw_rsp_valid_clean && !ptw_rsp.is_data &&
                             !ptw_rsp.fault && !ptw_rsp.access_fault &&
                             ptw_rsp.pte_flags[0] && ptw_rsp.pte_flags[6] &&
                             itlb_pma_ok_ptw &&
                             !(ptw_rsp.is_superpage && (ptw_rsp.ppn[19:10] == 10'd0));
  assign dtlb_refill_valid = ptw_rsp_valid_clean &&  ptw_rsp.is_data &&
                             !ptw_rsp.fault && !ptw_rsp.access_fault &&
                             !ptw_rsp_perm_fault &&
                             ptw_rsp.pte_flags[0] && ptw_rsp.pte_flags[6];

  assign itlb_ptw_direct_hit = ptw_rsp_valid_clean && (ptw_owner_q == PTW_OWN_ITLB) &&
                               !ptw_rsp.is_data && itlb_req_valid_i &&
                               (itlb_req_vaddr_i[31:12] == ptw_rsp.vpn);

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
        // Use live itlb_req_vaddr_i[11:0] so intra-page f0_do_hi_fetch preemption never gets stale offset!
        itlb_rsp_paddr_o        = {ptw_rsp_paddr[31:12], itlb_req_vaddr_i[11:0]};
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
      end else if (itlb_miss_req_q && !br_mispred) begin
        // T2-2: Registered 0.0ns iTLB miss handoff (severs 9.3mm u_ftq->u_ifu->u_ptw wire!)
        ptw_req.valid     = 1'b1;
        ptw_req.is_data   = 1'b0;
        ptw_req.vaddr     = itlb_miss_vaddr_q;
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
  // 10. Fast Balanced LQ Replay Select (S0) & Next-Cycle S1 SQ STLF CAM (T2-1)
  // ==========================================================================
  logic       has_lq_replay;
  logic [2:0] lq_replay_idx;
  logic       has_lq_mmio_rdy;
  logic [2:0] lq_mmio_idx;

  always_comb begin
    logic [7:0] lq_rpl_vec;
    logic [7:0] lq_mmio_vec;
    logic [7:0] rr_mask;
    logic [7:0] rpl_hi_vec;

    for (int i = 0; i < 8; i = i + 1) begin
      logic older_unk;
      older_unk      = |(lq_older_sq_mask_q[i] & sq_valid_q & ~sq_addr_valid_q);
      lq_rpl_vec[i]  = lq_valid_q[i] && (lq_state_q[i] == LQ_WAIT_DISAMB) &&
                       !lq_is_mmio_q[i] && !older_unk;
      lq_mmio_vec[i] = lq_valid_q[i] && (lq_state_q[i] == LQ_WAIT_DISAMB) &&
                       lq_is_mmio_q[i] && (lq_rob_idx_q[i] == rob_head_idx_i) &&
                       no_committed_sq && !mmio_busy_q && !mmio_wb_valid_q;
    end

    // T2-1: 2-part masked balanced priority encoder for lq_replay_idx (replaces 8-step rotate!)
    rr_mask       = 8'hFF << lq_replay_rr_q;
    rpl_hi_vec    = lq_rpl_vec & rr_mask;
    has_lq_replay = |lq_rpl_vec;
    lq_replay_idx = (|rpl_hi_vec) ? pe8_lo(rpl_hi_vec) : pe8_lo(lq_rpl_vec);

    // ROB-head MMIO Load eligibility
    has_lq_mmio_rdy = |lq_mmio_vec;
    lq_mmio_idx     = pe8_lo(lq_mmio_vec);
  end

  logic m1_is_normal_load;
  logic m1_is_normal_store;

  assign m1_is_normal_load  = m1_active && m1_is_load_q  && !m1_is_atomic_q;
  assign m1_is_normal_store = m1_active && m1_is_store_q && !m1_is_atomic_q;

  // T2-1: S1-stage SQ STLF CAM runs in parallel with u_dcache S1 tag compare from 0.0ns FFs!
  logic        s1_any_sq_ovl;
  logic        s1_stlf_full;
  logic        s1_partial_ovl;
  logic [31:0] s1_stlf_data;

  always_comb begin
    logic [7:0] s1_sq_hit_any;
    logic [7:0] s1_stlf_full_vec;
    logic [7:0] s1_stlf_part_vec;
    logic [2:0] stlf_win_idx;

    for (int i = 0; i < 8; i = i + 1) begin
      logic act_older;
      logic addr_eq;
      logic ovl;
      logic full_cov;
      act_older = s1_stlf_older_mask_q[i] && sq_valid_q[i];
      addr_eq   = ({sq_ppn_q[i], sq_vaddr_q[i][11:2]} == s1_stlf_paddr_q[31:2]);
      ovl       = |(sq_wstrb_q[i] & s1_stlf_rmask_q);
      full_cov  = ((sq_wstrb_q[i] & s1_stlf_rmask_q) == s1_stlf_rmask_q);

      // Zero-loop overlap indicator for fast dc_rd_kill_s1!
      s1_sq_hit_any[i]    = act_older && (!sq_addr_valid_q[i] || sq_exc_q[i] ||
                                          (!sq_is_mmio_q[i] && !sq_already_done_q[i] &&
                                           addr_eq && ovl));
      s1_stlf_full_vec[i] = act_older && sq_addr_valid_q[i] && !sq_exc_q[i] &&
                            !sq_is_mmio_q[i] && !sq_already_done_q[i] &&
                            addr_eq && ovl && full_cov;
      s1_stlf_part_vec[i] = act_older && (!sq_addr_valid_q[i] || sq_exc_q[i] ||
                                          (!sq_is_mmio_q[i] && !sq_already_done_q[i] &&
                                           addr_eq && ovl && !full_cov));
    end

    s1_any_sq_ovl  = |s1_sq_hit_any;
    s1_stlf_full   = 1'b0;
    s1_partial_ovl = 1'b0;
    stlf_win_idx   = 3'd0;

    // Visit 1-bit match vectors in strict oldest-to-youngest order from sq_head_q
    for (int k = 0; k < 8; k = k + 1) begin
      logic [2:0] s;
      s = sq_head_q[2:0] + k[2:0];
      if (s1_stlf_full_vec[s]) begin
        s1_stlf_full   = 1'b1;
        s1_partial_ovl = 1'b0;
        stlf_win_idx   = s;
      end else if (s1_stlf_part_vec[s]) begin
        s1_stlf_full   = 1'b0;
        s1_partial_ovl = 1'b1;
      end
    end

    s1_stlf_data = sq_data_q[stlf_win_idx];
  end

  // ==========================================================================
  // 11. D-Cache Port 1 & Port 0 Arbitration + S1 Speculative Kill
  // ==========================================================================
  logic lq_replay_want_dc;
  logic lq_replay_dc_fire;
  logic ae_lr_dc_fire;

  // T2-1: Speculative D$ Port 1 launch completely decoupled from SQ STLF CAM!
  assign lq_replay_want_dc = has_lq_replay && !global_flush;

  always_comb begin
    dc_rd_req_valid   = 1'b0;
    dc_rd_req_paddr   = 32'd0;
    dc_rd_req_id      = 4'd0;
    dc_rd_req_is_ptw  = 1'b0;
    lq_replay_dc_fire = 1'b0;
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
    end
  end

  // Kill speculative load in D$ Stage S1 on branch mispredict, trap flush, OR S1 SQ overlap!
  always_comb begin
    dc_rd_kill_s1 = 1'b0;
    if (dc_rd_s1_valid && !dc_rd_s1_is_ptw) begin
      if (global_flush) begin
        dc_rd_kill_s1 = 1'b1;
      end else if (!dc_rd_s1_id[3]) begin
        logic [2:0] l;
        l = dc_rd_s1_id[2:0];
        if (!lq_valid_q[l] || (br_mispred && |(lq_br_mask_q[l] & br_redir_i.chkpt_mask)) ||
            (s1_stlf_valid_q && s1_any_sq_ovl)) begin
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

  // Unified Registered D$ Port-0 Request Buffer (SQ Head RAM-Drain + Atomic AE_WR_DC):
  // drives ALL u_dcache wr_req_* ports purely from 0.0ns FFs with ZERO ae_state_q decode/mux!
  logic        ae_wr_dc_q;
  logic        sq_hd_buf_valid_q;
  logic [31:0] dc_wr_paddr_q;
  logic [31:0] dc_wr_wdata_q;
  logic [3:0]  dc_wr_wmask_q;
  logic        dc_wr_is_amo_q;
  logic [3:0]  dc_wr_amo_op_q;

  logic        ae_enter_wr_dc_idle;
  logic        ae_enter_wr_dc_ptw;
  logic        ae_enter_wr_dc;

  assign ae_enter_wr_dc_idle = !global_flush && (ae_state_q == AE_IDLE) &&
                               m1_active && m1_is_atomic_q && !m1_misaligned_q &&
                               dtlb_hit && !dtlb_fault && pma_is_ram(dtlb_paddr) &&
                               (m1_op_q != LSU_LR) &&
                               ((m1_op_q != LSU_SC) || (resv_valid_q && (resv_paddr_q == dtlb_paddr[31:2])));
  assign ae_enter_wr_dc_ptw  = !global_flush && (ae_state_q == AE_NEED_TLB) &&
                               ptw_rsp_valid_clean && (ptw_owner_q == PTW_OWN_SQ) && ptw_for_amo_q &&
                               !ptw_rsp_any_acc_fault && !ptw_rsp_any_page_fault &&
                               pma_is_ram(ptw_rsp_paddr) &&
                               (ae_op_q != LSU_LR) &&
                               ((ae_op_q != LSU_SC) || (resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2])));
  assign ae_enter_wr_dc      = ae_enter_wr_dc_idle || ae_enter_wr_dc_ptw;

  assign dc_wr_req_valid   = ae_wr_dc_q || (!dc_clean_all_busy && sq_hd_buf_valid_q);
  assign dc_wr_req_paddr   = dc_wr_paddr_q;
  assign dc_wr_req_wdata   = dc_wr_wdata_q;
  assign dc_wr_req_wmask   = dc_wr_wmask_q;
  assign dc_wr_req_is_amo  = dc_wr_is_amo_q;
  assign dc_wr_req_amo_op  = dc_wr_amo_op_q;
  logic sq_drain_ram_err;
  assign ae_wr_dc_fire     = ae_wr_dc_q && dc_wr_req_ready;
  assign sq_drain_ram_fire = !dc_clean_all_busy && sq_hd_buf_valid_q && dc_wr_req_ready;
  // Drop committed RAM store on MSHR bus error to prevent permanent SQ drain livelock!
  assign sq_drain_ram_err  = !dc_clean_all_busy && sq_hd_buf_valid_q &&
                             dc_mshr_done_valid && dc_mshr_done_err &&
                             (dc_wr_paddr_q[31:5] == dc_mshr_done_line);

  assign sq_drain_mmio_done = mmio_busy_q && !mmio_is_load_q && mmio_req_sent_q && mmio_rsp_i.valid;
  assign sq_drain_pop       = sq_drain_noop_pop || sq_drain_ram_fire ||
                              sq_drain_ram_err  || sq_drain_mmio_done;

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
  // and core_dcache kills squashed/STLF loads in Stage S1 (s2_valid_q <= s1_active), so every
  // non-PTW non-LR S2 load hit is guaranteed valid & LQ_RD_SENT (asserted in !SYNTHESIS)!
  assign dc_load_hit_idx   = dc_rd_rsp_id[2:0];
  assign dc_load_hit_valid = dc_rd_rsp_valid && dc_rd_rsp_hit && !dc_rd_rsp_is_ptw &&
                             !dc_rd_rsp_id[3] && !global_flush;

  always_comb begin
    logic [7:0] lq_fwb_vec;
    logic [7:0] sq_wb_vec;

    for (int i = 0; i < 8; i = i + 1) begin
      lq_fwb_vec[i] = lq_valid_q[i] && (lq_state_q[i] == LQ_FAULT_WB);
      sq_wb_vec[i]  = sq_valid_q[i] && sq_wb_pend_q[i];
    end

    // T1-5: Fixed 0..7 balanced priority encoders (cuts ~1.2ns off mem_wb_o -> u_rob/u_prf!)
    has_lq_fault_wb = |lq_fwb_vec;
    lq_fault_wb_idx = pe8_lo(lq_fwb_vec);

    has_sq_wb_pend  = |sq_wb_vec;
    sq_wb_pend_idx  = pe8_lo(sq_wb_vec);
  end

  // 1-Entry Registered STLF Writeback Buffer (decouples S1 SQ STLF CAM & 8:1 LQ mux from CDB2!)
  logic                  stlf_wb_valid_q;
  logic [2:0]            stlf_wb_lq_idx_q;
  logic [CORE_ROB_W-1:0] stlf_wb_rob_idx_q;
  logic                  stlf_wb_rd_en_q;
  logic [CORE_PRF_W-1:0] stlf_wb_pd_q;
  logic [31:0]           stlf_wb_ext_data_q;
`ifndef TARGET_SKY130
  logic [31:0]           stlf_wb_data_q;
`endif
  logic        stlf_wb_killed;
  logic        stlf_wb_rdy;
  logic        wb_take_stlf;

  logic        s1_stlf_killed;
  logic        s1_stlf_take;
  logic        s1_stlf_retry;

  logic wb_take_dc_load;
  logic wb_take_ae;
  logic wb_take_mmio_load;
  logic wb_take_lq_fault;
  logic wb_take_sq_pend;

  assign s1_stlf_killed = global_flush || !lq_valid_q[s1_stlf_lq_idx_q] ||
                          (br_mispred && |(lq_br_mask_q[s1_stlf_lq_idx_q] & br_redir_i.chkpt_mask));
  assign s1_stlf_take   = s1_stlf_valid_q && !s1_stlf_killed && s1_any_sq_ovl &&
                          s1_stlf_full && !stlf_wb_valid_q;
  assign s1_stlf_retry  = s1_stlf_valid_q && !s1_stlf_killed && s1_any_sq_ovl &&
                          (!s1_stlf_full || stlf_wb_valid_q);

  assign stlf_wb_killed = global_flush || !lq_valid_q[stlf_wb_lq_idx_q] ||
                          (br_mispred && |(lq_br_mask_q[stlf_wb_lq_idx_q] & br_redir_i.chkpt_mask));
  assign stlf_wb_rdy    = stlf_wb_valid_q && !global_flush && lq_valid_q[stlf_wb_lq_idx_q];

  // Pre-select non-D$-load writeback candidates purely from 0.0ns local FFs, completely
  // parallel to u_dcache S2 hit! Cuts 6-level priority chain off u_dcache -> u_rob/oldest_exc!
  logic                  alt_take_ae;
  logic                  alt_take_mmio;
  logic                  alt_take_lq_fault;
  logic                  alt_take_sq_pend;
  logic                  alt_take_stlf;
  logic                  alt_wb_valid;
  logic [CORE_ROB_W-1:0] alt_wb_rob_idx;
  logic                  alt_wb_rd_en;
  logic [CORE_PRF_W-1:0] alt_wb_pd;
  logic [31:0]           alt_wb_data;
  logic                  alt_wb_exc_valid;
  logic [3:0]            alt_wb_exc_code;
  logic [31:0]           alt_wb_exc_tval;
  logic [31:0]           dc_load_wb_data;
`ifndef TARGET_SKY130
  logic [CORE_ROB_W-1:0] alt_rvfi_rob_idx;
  logic [31:0]           alt_rvfi_addr;
  logic [3:0]            alt_rvfi_rmask;
  logic [3:0]            alt_rvfi_wmask;
  logic [31:0]           alt_rvfi_rdata;
  logic [31:0]           alt_rvfi_wdata;
`endif

  always_comb begin
    alt_take_ae       = 1'b0;
    alt_take_mmio     = 1'b0;
    alt_take_lq_fault = 1'b0;
    alt_take_sq_pend  = 1'b0;
    alt_take_stlf     = 1'b0;

    alt_wb_valid      = 1'b0;
    alt_wb_rob_idx    = {CORE_ROB_W{1'b0}};
    alt_wb_rd_en      = 1'b0;
    alt_wb_pd         = {CORE_PRF_W{1'b0}};
    alt_wb_data       = 32'd0;
    alt_wb_exc_valid  = 1'b0;
    alt_wb_exc_code   = EXC_NONE;
    alt_wb_exc_tval   = 32'd0;
`ifndef TARGET_SKY130
    alt_rvfi_rob_idx  = {CORE_ROB_W{1'b0}};
    alt_rvfi_addr     = 32'd0;
    alt_rvfi_rmask    = 4'd0;
    alt_rvfi_wmask    = 4'd0;
    alt_rvfi_rdata    = 32'd0;
    alt_rvfi_wdata    = 32'd0;
`endif

    if (ae_state_q == AE_WB) begin
      alt_take_ae       = 1'b1;
      alt_wb_valid      = 1'b1;
      alt_wb_rob_idx    = ae_rob_idx_q;
      alt_wb_rd_en      = ae_rd_en_q && !ae_exc_valid_q;
      alt_wb_pd         = ae_pd_q;
      alt_wb_data       = ae_wb_data_q;
      alt_wb_exc_valid  = ae_exc_valid_q;
      alt_wb_exc_code   = ae_exc_code_q;
      alt_wb_exc_tval   = ae_vaddr_q;
`ifndef TARGET_SKY130
      if (!ae_exc_valid_q) begin
        alt_rvfi_rob_idx = ae_rob_idx_q;
        alt_rvfi_addr    = {ae_vaddr_q[31:2], 2'b00};
        alt_rvfi_rmask   = ae_rvfi_rmask_q;
        alt_rvfi_wmask   = ae_rvfi_wmask_q;
        alt_rvfi_rdata   = ae_rvfi_rdata_q;
        alt_rvfi_wdata   = ae_rvfi_wdata_q;
      end
`endif
    end else if (mmio_wb_valid_q && lq_valid_q[mmio_wb_lq_idx_q]) begin
      alt_take_mmio     = 1'b1;
      alt_wb_valid      = 1'b1;
      alt_wb_rob_idx    = mmio_wb_rob_idx_q;
      alt_wb_rd_en      = mmio_wb_rd_en_q && !mmio_wb_err_q;
      alt_wb_pd         = mmio_wb_pd_q;
      alt_wb_data       = mmio_wb_data_q;
      alt_wb_exc_valid  = mmio_wb_err_q;
      alt_wb_exc_code   = EXC_LOAD_ACCESS_FAULT;
      alt_wb_exc_tval   = mmio_wb_vaddr_q;
`ifndef TARGET_SKY130
      if (!mmio_wb_err_q) begin
        alt_rvfi_rob_idx = mmio_wb_rob_idx_q;
        alt_rvfi_addr    = {mmio_wb_vaddr_q[31:2], 2'b00};
        alt_rvfi_rmask   = lq_rmask_q[mmio_wb_lq_idx_q];
        alt_rvfi_rdata   = mmio_wb_rdata_q;
      end
`endif
    end else if (has_lq_fault_wb) begin
      alt_take_lq_fault = 1'b1;
      alt_wb_valid      = 1'b1;
      alt_wb_rob_idx    = lq_rob_idx_q[lq_fault_wb_idx];
      alt_wb_rd_en      = 1'b0;
      alt_wb_exc_valid  = 1'b1;
      alt_wb_exc_code   = lq_exc_code_q[lq_fault_wb_idx];
      alt_wb_exc_tval   = lq_vaddr_q[lq_fault_wb_idx];
    end else if (has_sq_wb_pend) begin
      alt_take_sq_pend  = 1'b1;
      alt_wb_valid      = 1'b1;
      alt_wb_rob_idx    = sq_rob_idx_q[sq_wb_pend_idx];
      alt_wb_rd_en      = 1'b0;
      alt_wb_exc_valid  = sq_exc_q[sq_wb_pend_idx];
      alt_wb_exc_code   = sq_exc_code_q[sq_wb_pend_idx];
      alt_wb_exc_tval   = sq_vaddr_q[sq_wb_pend_idx];
`ifndef TARGET_SKY130
      if (!sq_exc_q[sq_wb_pend_idx]) begin
        alt_rvfi_rob_idx = sq_rob_idx_q[sq_wb_pend_idx];
        alt_rvfi_addr    = {sq_vaddr_q[sq_wb_pend_idx][31:2], 2'b00};
        alt_rvfi_wmask   = sq_wstrb_q[sq_wb_pend_idx];
        alt_rvfi_wdata   = sq_data_q[sq_wb_pend_idx];
      end
`endif
    end else if (stlf_wb_rdy) begin
      alt_take_stlf     = 1'b1;
      alt_wb_valid      = 1'b1;
      alt_wb_rob_idx    = stlf_wb_rob_idx_q;
      alt_wb_rd_en      = stlf_wb_rd_en_q;
      alt_wb_pd         = stlf_wb_pd_q;
      alt_wb_data       = stlf_wb_ext_data_q;
`ifndef TARGET_SKY130
      alt_rvfi_rob_idx  = stlf_wb_rob_idx_q;
      alt_rvfi_addr     = {lq_vaddr_q[stlf_wb_lq_idx_q][31:2], 2'b00};
      alt_rvfi_rmask    = lq_rmask_q[stlf_wb_lq_idx_q];
      alt_rvfi_rdata    = stlf_wb_data_q;
`endif
    end
  end

  assign dc_load_wb_data = load_extract(lq_op_q[dc_load_hit_idx],
                                        lq_vaddr_q[dc_load_hit_idx][1:0],
                                        dc_rd_rsp_rdata);

  always_comb begin
    wb_take_dc_load    = dc_load_hit_valid;
    wb_take_ae         = !global_flush && !dc_load_hit_valid && alt_take_ae;
    wb_take_mmio_load  = !global_flush && !dc_load_hit_valid && alt_take_mmio;
    wb_take_lq_fault   = !global_flush && !dc_load_hit_valid && alt_take_lq_fault;
    wb_take_sq_pend    = !global_flush && !dc_load_hit_valid && alt_take_sq_pend;
    wb_take_stlf       = !global_flush && !dc_load_hit_valid && alt_take_stlf;

    mem_wb_o.valid     = !global_flush && (dc_load_hit_valid || alt_wb_valid);
    mem_wb_o.rob_idx   = dc_load_hit_valid ? lq_rob_idx_q[dc_load_hit_idx] : alt_wb_rob_idx;
    mem_wb_o.rd_en     = dc_load_hit_valid ? lq_rd_en_q[dc_load_hit_idx]   : alt_wb_rd_en;
    mem_wb_o.pd        = dc_load_hit_valid ? lq_pd_q[dc_load_hit_idx]      : alt_wb_pd;
    mem_wb_o.data      = dc_load_hit_valid ? dc_load_wb_data               : alt_wb_data;
    mem_wb_o.exc_valid = !global_flush && !dc_load_hit_valid && alt_wb_exc_valid;
    mem_wb_o.exc_code  = alt_wb_exc_code;
    mem_wb_o.exc_tval  = alt_wb_exc_tval;

    rvfi_mem_rob_idx_o = {CORE_ROB_W{1'b0}};
    rvfi_mem_addr_o    = 32'd0;
    rvfi_mem_rmask_o   = 4'd0;
    rvfi_mem_wmask_o   = 4'd0;
    rvfi_mem_rdata_o   = 32'd0;
    rvfi_mem_wdata_o   = 32'd0;
`ifndef TARGET_SKY130
    if (dc_load_hit_valid) begin
      rvfi_mem_rob_idx_o = lq_rob_idx_q[dc_load_hit_idx];
      rvfi_mem_addr_o    = {lq_vaddr_q[dc_load_hit_idx][31:2], 2'b00};
      rvfi_mem_rmask_o   = lq_rmask_q[dc_load_hit_idx];
      rvfi_mem_rdata_o   = dc_rd_rsp_rdata;
    end else if (!global_flush) begin
      rvfi_mem_rob_idx_o = alt_rvfi_rob_idx;
      rvfi_mem_addr_o    = alt_rvfi_addr;
      rvfi_mem_rmask_o   = alt_rvfi_rmask;
      rvfi_mem_wmask_o   = alt_rvfi_wmask;
      rvfi_mem_rdata_o   = alt_rvfi_rdata;
      rvfi_mem_wdata_o   = alt_rvfi_wdata;
    end
`endif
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
  // 13. Branch Mispredict & Trap Flush Tail Rollback Helpers (T1-7!)
  // ==========================================================================
  logic [3:0] lq_head_next;
  logic [3:0] sq_head_next;
  logic [3:0] lq_survive_cnt;
  logic [3:0] sq_survive_cnt;
  logic [3:0] sq_comm_survive_cnt;

  assign lq_head_next = lq_head_q + {3'd0, comm_load_valid_i[0]} + {3'd0, comm_load_valid_i[1]};
  assign sq_head_next = sq_head_q + {3'd0, sq_drain_pop};

  // T1-7: Remove redundant comm_store_valid_i from sq_survive_cnt & sq_comm_survive_cnt
  // (on br_mispred committing stores are older than the branch -> !kill; on global_flush
  // core_rob already cleared valid_q 1 cycle earlier so comm_store_valid_i == 0!) + balanced popcnt8!
  always_comb begin
    logic [7:0] lq_surv_vec;
    logic [7:0] sq_surv_vec;
    logic [7:0] sq_comm_vec;

    for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
      logic l_kill;
      l_kill = br_mispred && |(lq_br_mask_q[i] & br_redir_i.chkpt_mask);
      lq_surv_vec[i] = lq_valid_q[i] && !l_kill;
    end

    for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
      logic s_kill;
      s_kill = br_mispred && !sq_committed_q[i] && |(sq_br_mask_q[i] & br_redir_i.chkpt_mask);
      sq_surv_vec[i] = sq_valid_q[i] && !s_kill;
      sq_comm_vec[i] = sq_valid_q[i] && sq_committed_q[i];
    end

    lq_survive_cnt      = popcnt8(lq_surv_vec);
    sq_survive_cnt      = popcnt8(sq_surv_vec);
    sq_comm_survive_cnt = popcnt8(sq_comm_vec);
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
  // 14. Main Sequential Control State Machine Updates (Async-Reset dfrtp ONLY!)
  // ==========================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lq_head_q         <= 4'd0;
      lq_tail_q         <= 4'd0;
      lq_free_cnt_q     <= 4'd8;
      lq_valid_q        <= 8'd0;
      lq_replay_rr_q    <= 3'd0;

      sq_head_q         <= 4'd0;
      sq_tail_q         <= 4'd0;
      sq_free_cnt_q     <= 4'd8;
      sq_valid_q        <= 8'd0;
      sq_committed_q    <= 8'd0;
      sq_addr_valid_q   <= 8'd0;
      sq_need_tlb_q     <= 8'd0;
      sq_wb_pend_q      <= 8'd0;
      sq_exc_q          <= 8'd0;
      sq_already_done_q <= 8'd0;

      m1_valid_q        <= 1'b0;
      itlb_miss_req_q   <= 1'b0;
      s1_stlf_valid_q   <= 1'b0;

      ptw_owner_q       <= PTW_OWN_NONE;
      pr_state_q        <= PR_IDLE;
      pr_imm_valid_q    <= 1'b0;

      ae_state_q        <= AE_IDLE;
      ae_wr_dc_q        <= 1'b0;
      resv_valid_q      <= 1'b0;

      mmio_busy_q       <= 1'b0;
      mmio_req_sent_q   <= 1'b0;
      mmio_wb_valid_q   <= 1'b0;
      stlf_wb_valid_q   <= 1'b0;
      mem_wkp_valid_q   <= 1'b0;
      sq_hd_buf_valid_q <= 1'b0;

      fi_state_q        <= FI_IDLE;
      fencei_done_q     <= 1'b0;
      sfence_done_q     <= 1'b0;
    end else begin
      // 1-cycle completion pulses clear by default
      fencei_done_q  <= 1'b0;
      sfence_done_q  <= sfence_fire;
      pr_imm_valid_q <= 1'b0;

      // A. EX2 -> M1 Pipeline Register Advance
      m1_valid_q <= iss_fire;

      // B. T2-2: Registered iTLB miss handoff before u_ptw
      if (global_flush || sfence_fire || br_mispred ||
          (ptw_rsp_valid_clean && (ptw_owner_q == PTW_OWN_ITLB)) ||
          (ptw_req.valid && ptw_req_ready && (ptw_next_owner == PTW_OWN_ITLB))) begin
        itlb_miss_req_q <= 1'b0;
      end else begin
        itlb_miss_req_q <= itlb_miss_req && !ptw_busy;
      end

      // C. T2-1: S1 STLF pipeline valid & LQ Replay Rotating Cursor Advance
      if (global_flush) begin
        s1_stlf_valid_q <= 1'b0;
      end else begin
        s1_stlf_valid_q <= lq_replay_dc_fire;
      end
      if (has_lq_replay) begin
        lq_replay_rr_q <= lq_replay_idx + 3'd1;
      end

      // D. M1 Stage Store Control Updates
      if (m1_is_normal_store) begin
        if (m1_misaligned_q) begin
          sq_addr_valid_q[m1_sq_idx_q] <= 1'b1;
          sq_need_tlb_q[m1_sq_idx_q]   <= 1'b0;
          sq_exc_q[m1_sq_idx_q]        <= 1'b1;
          sq_wb_pend_q[m1_sq_idx_q]    <= 1'b1;
        end else if (!dtlb_hit) begin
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

      // E. Load Wakeup, STLF WB Buffer & CDB2 Completion Control Updates
      if (global_flush) begin
        mem_wkp_valid_q <= 1'b0;
      end else begin
        mem_wkp_valid_q <= mem_wkp_comb;
      end

      if (s1_stlf_take) begin
        stlf_wb_valid_q <= 1'b1;
      end else if (stlf_wb_valid_q && (wb_take_stlf || stlf_wb_killed)) begin
        stlf_wb_valid_q <= 1'b0;
      end

      if (wb_take_sq_pend) begin
        sq_wb_pend_q[sq_wb_pend_idx] <= 1'b0;
      end
      if (wb_take_mmio_load) begin
        mmio_wb_valid_q <= 1'b0;
      end

      // F. PTW Ownership & Store PTW Completion Control
      if (ptw_req.valid && ptw_req_ready) begin
        ptw_owner_q <= ptw_next_owner;
      end else if (!ptw_busy) begin
        ptw_owner_q <= PTW_OWN_NONE;
      end

      if (ptw_rsp_valid_clean) begin
        if ((ptw_owner_q == PTW_OWN_SQ) && !ptw_for_amo_q &&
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

      // G. Coherent PTW PTE Reader Control FSM
      case (pr_state_q)
        PR_IDLE: begin
          if (ptw_mem_req_valid && !pr_imm_valid_q) begin
            if (!ptw_pma_ok || sq_pte_full_hit) begin
              pr_imm_valid_q <= 1'b1;
            end else if (!sq_pte_partial_hit && dc_rd_req_ready) begin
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

      // H. Unified D$ Port-0 Request Buffer Valid, Atomic Control FSM & Reservation Valid
      if (sq_drain_ram_fire || sq_drain_ram_err || dc_clean_all_busy ||
          (ae_state_q != AE_IDLE) || ae_enter_wr_dc) begin
        sq_hd_buf_valid_q <= 1'b0;
      end else if (!sq_hd_buf_valid_q && sq_drain_ram_req) begin
        sq_hd_buf_valid_q <= 1'b1;
      end

      if (sq_drain_ram_fire && resv_valid_q && (dc_wr_paddr_q[31:2] == resv_paddr_q)) begin
        resv_valid_q <= 1'b0;
      end

      case (ae_state_q)
        AE_IDLE: begin
          if (m1_active && m1_is_atomic_q) begin
            if (m1_misaligned_q) begin
              ae_state_q <= AE_WB;
            end else if (!dtlb_hit) begin
              ae_state_q <= AE_NEED_TLB;
            end else if (dtlb_fault || !pma_is_ram(dtlb_paddr)) begin
              ae_state_q <= AE_WB;
            end else if (m1_op_q == LSU_LR) begin
              ae_state_q <= AE_LR_RD;
            end else if (m1_op_q == LSU_SC) begin
              resv_valid_q <= 1'b0;
              if (resv_valid_q && (resv_paddr_q == dtlb_paddr[31:2])) begin
                ae_state_q <= AE_WR_DC;
                ae_wr_dc_q <= 1'b1;
              end else begin
                ae_state_q <= AE_WB;
              end
            end else begin
              if (resv_valid_q && (resv_paddr_q == dtlb_paddr[31:2])) begin
                resv_valid_q <= 1'b0;
              end
              ae_state_q <= AE_WR_DC;
              ae_wr_dc_q <= 1'b1;
            end
          end
        end

        AE_NEED_TLB: begin
          if (ptw_rsp_valid_clean && (ptw_owner_q == PTW_OWN_SQ) && ptw_for_amo_q) begin
            if (ptw_rsp_any_acc_fault || ptw_rsp_any_page_fault || !pma_is_ram(ptw_rsp_paddr)) begin
              ae_state_q <= AE_WB;
            end else if (ae_op_q == LSU_LR) begin
              ae_state_q <= AE_LR_RD;
            end else if (ae_op_q == LSU_SC) begin
              resv_valid_q <= 1'b0;
              if (resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2])) begin
                ae_state_q <= AE_WR_DC;
                ae_wr_dc_q <= 1'b1;
              end else begin
                ae_state_q <= AE_WB;
              end
            end else begin
              if (resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2])) begin
                resv_valid_q <= 1'b0;
              end
              ae_state_q <= AE_WR_DC;
              ae_wr_dc_q <= 1'b1;
            end
          end
        end

        AE_LR_RD: begin
          if (ae_lr_dc_fire) ae_state_q <= AE_LR_WAIT_DC;
        end

        AE_LR_WAIT_DC: begin
          if (dc_rd_rsp_valid && !dc_rd_rsp_is_ptw && dc_rd_rsp_id[3]) begin
            if (dc_rd_rsp_hit) begin
              resv_valid_q <= 1'b1;
              ae_state_q   <= AE_WB;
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
              ae_state_q <= AE_WB;
            end else begin
              ae_state_q <= AE_LR_RD;
            end
          end
        end

        AE_WR_DC: begin
          if (ae_wr_dc_fire) begin
            ae_wr_dc_q <= 1'b0;
            if (ae_op_q == LSU_AMO) ae_state_q <= AE_AMO_WAIT_RSP;
            else                    ae_state_q <= AE_WB;
          end else if (dc_mshr_done_valid && dc_mshr_done_err &&
                       (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
            ae_wr_dc_q <= 1'b0;
            ae_state_q <= AE_WB;
          end
        end

        AE_AMO_WAIT_RSP: begin
          if (dc_amo_rsp_valid) ae_state_q <= AE_WB;
        end

        AE_WB: begin
          if (wb_take_ae) begin
            if (ae_has_sq_q && sq_valid_q[ae_sq_idx_q]) begin
              sq_addr_valid_q[ae_sq_idx_q]   <= 1'b1;
              sq_already_done_q[ae_sq_idx_q] <= 1'b1;
            end
            ae_state_q <= AE_IDLE;
          end
        end

        default: ae_state_q <= AE_IDLE;
      endcase

      // I. Uncached MMIO Channel Control FSM
      if (!mmio_busy_q) begin
        if (sq_drain_mmio_req) begin
          mmio_busy_q     <= 1'b1;
          mmio_req_sent_q <= 1'b0;
        end else if (has_lq_mmio_rdy && !global_flush) begin
          mmio_busy_q     <= 1'b1;
          mmio_req_sent_q <= 1'b0;
        end
      end else begin
        if (!mmio_req_sent_q) begin
          if (mmio_req_ready_i) mmio_req_sent_q <= 1'b1;
        end else if (mmio_rsp_i.valid) begin
          mmio_busy_q     <= 1'b0;
          mmio_req_sent_q <= 1'b0;
          if (mmio_is_load_q && !global_flush && lq_valid_q[mmio_lq_idx_q]) begin
            mmio_wb_valid_q <= 1'b1;
          end
        end
      end

      // J. FENCE.I State Machine
      case (fi_state_q)
        FI_IDLE: begin
          if (trap_flush_i.fencei_valid && !fencei_done_q) fi_state_q <= FI_DRAIN_SQ;
        end
        FI_DRAIN_SQ: begin
          if (dc_clean_all_req) fi_state_q <= FI_CLEAN_DC;
        end
        FI_CLEAN_DC: begin
          if (dc_clean_all_done) begin
            fencei_done_q <= 1'b1;
            fi_state_q    <= FI_IDLE;
          end
        end
        default: fi_state_q <= FI_IDLE;
      endcase

      // K. ROB Commit Notifications & SQ Drain Control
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
      end

      if (comm_load_valid_i[0]) lq_valid_q[comm_lq_idx_i[0]] <= 1'b0;
      if (comm_load_valid_i[1]) lq_valid_q[comm_lq_idx_i[1]] <= 1'b0;
      if (|comm_load_valid_i)   lq_head_q <= lq_head_next;

      // L. 2-Wide Allocation, Branch Mispredict Rollback & Global Trap Flush Control
      if (global_flush) begin
        lq_head_q     <= 4'd0;
        lq_tail_q     <= 4'd0;
        lq_free_cnt_q <= 4'd8;
        lq_valid_q    <= 8'd0;

        for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
          logic s_comm_keep;
          // T1-7: comm_store_valid_i is guaranteed 0 on global_flush!
          s_comm_keep = sq_committed_q[i] && !(sq_drain_pop && (sq_hd == i[2:0]));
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
        sq_free_cnt_q   <= 4'd8 - (sq_comm_survive_cnt - {3'd0, sq_drain_pop});
        m1_valid_q      <= 1'b0;
        ae_state_q      <= AE_IDLE;
        ae_wr_dc_q      <= 1'b0;
        resv_valid_q    <= 1'b0;
        mmio_wb_valid_q <= 1'b0;
        stlf_wb_valid_q <= 1'b0;
      end else if (br_mispred) begin
        for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
          if (lq_valid_q[i] && |(lq_br_mask_q[i] & br_redir_i.chkpt_mask)) begin
            lq_valid_q[i] <= 1'b0;
          end
        end
        lq_tail_q     <= lq_head_q + lq_survive_cnt;
        lq_free_cnt_q <= 4'd8 - (lq_survive_cnt - ({3'd0, comm_load_valid_i[0]} + {3'd0, comm_load_valid_i[1]}));

        for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
          if (sq_valid_q[i] && !sq_committed_q[i] && |(sq_br_mask_q[i] & br_redir_i.chkpt_mask)) begin
            sq_valid_q[i]        <= 1'b0;
            sq_addr_valid_q[i]   <= 1'b0;
            sq_need_tlb_q[i]     <= 1'b0;
            sq_wb_pend_q[i]      <= 1'b0;
            sq_exc_q[i]          <= 1'b0;
            sq_already_done_q[i] <= 1'b0;
          end
        end
        sq_tail_q     <= sq_head_q + sq_survive_cnt;
        sq_free_cnt_q <= 4'd8 - (sq_survive_cnt - {3'd0, sq_drain_pop});
      end else begin
        if (lq_alloc0) lq_valid_q[lq_slot0_idx] <= 1'b1;
        if (lq_alloc1) lq_valid_q[lq_slot1_idx] <= 1'b1;
        if (lq_alloc0 || lq_alloc1) begin
          lq_tail_q <= lq_tail_q + {3'd0, lq_alloc0} + {3'd0, lq_alloc1};
        end
        lq_free_cnt_q <= lq_free_cnt_q +
                         ({3'd0, comm_load_valid_i[0]} + {3'd0, comm_load_valid_i[1]}) -
                         ({3'd0, lq_alloc0} + {3'd0, lq_alloc1});

        if (sq_alloc0) begin
          sq_valid_q[sq_slot0_idx]        <= 1'b1;
          sq_committed_q[sq_slot0_idx]    <= 1'b0;
          sq_addr_valid_q[sq_slot0_idx]   <= 1'b0;
          sq_need_tlb_q[sq_slot0_idx]     <= 1'b0;
          sq_wb_pend_q[sq_slot0_idx]      <= 1'b0;
          sq_exc_q[sq_slot0_idx]          <= 1'b0;
          sq_already_done_q[sq_slot0_idx] <= 1'b0;
        end
        if (sq_alloc1) begin
          sq_valid_q[sq_slot1_idx]        <= 1'b1;
          sq_committed_q[sq_slot1_idx]    <= 1'b0;
          sq_addr_valid_q[sq_slot1_idx]   <= 1'b0;
          sq_need_tlb_q[sq_slot1_idx]     <= 1'b0;
          sq_wb_pend_q[sq_slot1_idx]      <= 1'b0;
          sq_exc_q[sq_slot1_idx]          <= 1'b0;
          sq_already_done_q[sq_slot1_idx] <= 1'b0;
        end
        if (sq_alloc0 || sq_alloc1) begin
          sq_tail_q <= sq_tail_q + {3'd0, sq_alloc0} + {3'd0, sq_alloc1};
        end
        sq_free_cnt_q <= sq_free_cnt_q + {3'd0, sq_drain_pop} -
                         ({3'd0, sq_alloc0} + {3'd0, sq_alloc1});
      end
    end
  end

  // ==========================================================================
  // 15. Unreset Payload & Datapath FF Arrays (Compact SKY130 dfxtp Cells, T1-13!)
  // ==========================================================================
  always_ff @(posedge clk_i) begin
    // T2-2: iTLB miss vaddr capture
    if (itlb_miss_req && !ptw_busy) begin
      itlb_miss_vaddr_q <= itlb_req_vaddr_i;
    end

    // T2-1: S1 STLF pipeline payload capture
    if (lq_replay_dc_fire) begin
      s1_stlf_lq_idx_q     <= lq_replay_idx;
      s1_stlf_paddr_q      <= {lq_ppn_q[lq_replay_idx], lq_vaddr_q[lq_replay_idx][11:0]};
      s1_stlf_rmask_q      <= lq_rmask_q[lq_replay_idx];
      s1_stlf_older_mask_q <= lq_older_sq_mask_q[lq_replay_idx] &
                              ~(sq_drain_pop ? (8'b0000_0001 << sq_hd) : 8'd0);
    end

    // Branch resolution mask clear (valid entries only)
    if (br_resolve) begin
      for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
        if (lq_valid_q[i]) lq_br_mask_q[i] <= lq_br_mask_q[i] & ~br_redir_i.chkpt_mask;
      end
      for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
        if (sq_valid_q[i]) sq_br_mask_q[i] <= sq_br_mask_q[i] & ~br_redir_i.chkpt_mask;
      end
    end

    // Clear drained / mispredict-squashed SQ bits in LQ older_sq_mask_q
    if (sq_drain_pop) begin
      for (int i = 0; i < CORE_LQ_ENTRIES; i = i + 1) begin
        lq_older_sq_mask_q[i][sq_hd] <= 1'b0;
      end
    end
    if (!global_flush && br_mispred) begin
      for (int i = 0; i < CORE_SQ_ENTRIES; i = i + 1) begin
        if (sq_valid_q[i] && !sq_committed_q[i] && |(sq_br_mask_q[i] & br_redir_i.chkpt_mask)) begin
          for (int l = 0; l < CORE_LQ_ENTRIES; l = l + 1) begin
            lq_older_sq_mask_q[l][i] <= 1'b0;
          end
        end
      end
    end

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

    // M1 -> LQ payload & state capture
    if (m1_is_normal_load) begin
      lq_pd_q[m1_lq_idx_q]    <= m1_pd_q;
      lq_rd_en_q[m1_lq_idx_q] <= m1_rd_en_q;
      lq_op_q[m1_lq_idx_q]    <= m1_op_q;
      lq_vaddr_q[m1_lq_idx_q] <= m1_vaddr_q;
      lq_rmask_q[m1_lq_idx_q] <= m1_byte_mask_q;
      if (m1_misaligned_q) begin
        lq_exc_code_q[m1_lq_idx_q] <= EXC_LOAD_MISALIGNED;
        lq_state_q[m1_lq_idx_q]    <= LQ_FAULT_WB;
      end else if (!dtlb_hit) begin
        lq_state_q[m1_lq_idx_q] <= LQ_NEED_TLB;
      end else begin
        lq_ppn_q[m1_lq_idx_q]     <= dtlb_paddr[31:12];
        lq_is_mmio_q[m1_lq_idx_q] <= !pma_is_ram(dtlb_paddr);
        if (dtlb_fault) begin
          lq_exc_code_q[m1_lq_idx_q] <= EXC_LOAD_PAGE_FAULT;
          lq_state_q[m1_lq_idx_q]    <= LQ_FAULT_WB;
        end else if (!pma_is_ram(dtlb_paddr) && !pma_is_mmio_r(dtlb_paddr)) begin
          lq_exc_code_q[m1_lq_idx_q] <= EXC_LOAD_ACCESS_FAULT;
          lq_state_q[m1_lq_idx_q]    <= LQ_FAULT_WB;
        end else begin
          lq_exc_code_q[m1_lq_idx_q] <= EXC_NONE;
          lq_state_q[m1_lq_idx_q]    <= LQ_WAIT_DISAMB;
        end
      end
    end

    // LQ state transitions (Replay D$ launch, S1 STLF hit/retry, WB done, D$ miss, MSHR wakeup)
    if (lq_replay_dc_fire) begin
      lq_state_q[lq_replay_idx] <= LQ_RD_SENT;
    end
    if (s1_stlf_take) begin
      lq_state_q[s1_stlf_lq_idx_q] <= LQ_DONE;
      stlf_wb_lq_idx_q             <= s1_stlf_lq_idx_q;
      stlf_wb_rob_idx_q            <= lq_rob_idx_q[s1_stlf_lq_idx_q];
      stlf_wb_rd_en_q              <= lq_rd_en_q[s1_stlf_lq_idx_q];
      stlf_wb_pd_q                 <= lq_pd_q[s1_stlf_lq_idx_q];
      stlf_wb_ext_data_q           <= load_extract(lq_op_q[s1_stlf_lq_idx_q],
                                                   lq_vaddr_q[s1_stlf_lq_idx_q][1:0],
                                                   s1_stlf_data);
`ifndef TARGET_SKY130
      stlf_wb_data_q               <= s1_stlf_data;
`endif
    end else if (s1_stlf_retry) begin
      lq_state_q[s1_stlf_lq_idx_q] <= LQ_WAIT_DISAMB;
    end

    if (!global_flush && mem_wkp_comb) begin
      mem_wkp_pd_q <= mem_wb_o.pd;
    end

    if (wb_take_dc_load)   lq_state_q[dc_load_hit_idx]  <= LQ_DONE;
    if (wb_take_lq_fault)  lq_state_q[lq_fault_wb_idx]  <= LQ_DONE;
    if (wb_take_mmio_load) lq_state_q[mmio_wb_lq_idx_q] <= LQ_DONE;

    // D-Cache Load Miss handling (for normal LQ loads)
    if (dc_rd_rsp_valid && !dc_rd_rsp_hit && !dc_rd_rsp_is_ptw && !dc_rd_rsp_id[3]) begin
      logic [2:0] l;
      l = dc_rd_rsp_id[2:0];
      if (lq_valid_q[l] && (lq_state_q[l] == LQ_RD_SENT)) begin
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
            lq_state_q[i]    <= LQ_FAULT_WB;
            lq_exc_code_q[i] <= EXC_LOAD_ACCESS_FAULT;
          end else begin
            lq_state_q[i] <= LQ_WAIT_DISAMB;
          end
        end
      end
    end

    // PTW metadata & completion payload/state updates for LQ & SQ
    if (ptw_req.valid && ptw_req_ready) begin
      ptw_for_amo_q  <= ptw_next_for_amo;
      ptw_idx_q      <= ptw_next_idx;
      ptw_is_store_q <= ptw_next_is_store;
      ptw_vaddr_q    <= ptw_req.vaddr;
    end

    if (ptw_rsp_valid_clean) begin
      if ((ptw_owner_q == PTW_OWN_LQ) && lq_valid_q[ptw_idx_q] &&
          (lq_state_q[ptw_idx_q] == LQ_NEED_TLB)) begin
        lq_ppn_q[ptw_idx_q]     <= ptw_rsp_paddr[31:12];
        lq_is_mmio_q[ptw_idx_q] <= !pma_is_ram(ptw_rsp_paddr);
        if (ptw_rsp_any_acc_fault) begin
          lq_exc_code_q[ptw_idx_q] <= EXC_LOAD_ACCESS_FAULT;
          lq_state_q[ptw_idx_q]    <= LQ_FAULT_WB;
        end else if (ptw_rsp_any_page_fault) begin
          lq_exc_code_q[ptw_idx_q] <= EXC_LOAD_PAGE_FAULT;
          lq_state_q[ptw_idx_q]    <= LQ_FAULT_WB;
        end else if (!pma_is_ram(ptw_rsp_paddr) && !pma_is_mmio_r(ptw_rsp_paddr)) begin
          lq_exc_code_q[ptw_idx_q] <= EXC_LOAD_ACCESS_FAULT;
          lq_state_q[ptw_idx_q]    <= LQ_FAULT_WB;
        end else begin
          lq_exc_code_q[ptw_idx_q] <= EXC_NONE;
          lq_state_q[ptw_idx_q]    <= LQ_WAIT_DISAMB;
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

    // Coherent PTW PTE reader payload capture
    if ((pr_state_q == PR_IDLE) && ptw_mem_req_valid && !pr_imm_valid_q) begin
      if (!ptw_pma_ok) begin
        pr_imm_rdata_q <= 32'd0;
        pr_imm_err_q   <= 1'b1;
      end else if (sq_pte_full_hit) begin
        pr_imm_rdata_q <= sq_pte_data;
        pr_imm_err_q   <= 1'b0;
      end else if (!sq_pte_partial_hit && dc_rd_req_ready) begin
        pr_paddr_q <= ptw_mem_req_paddr;
      end
    end

    // Unified D$ Port-0 Request Buffer payload capture (Atomic AE_WR_DC + SQ Head RAM-Drain)
    if (ae_enter_wr_dc_idle) begin
      dc_wr_paddr_q  <= dtlb_paddr;
      dc_wr_wdata_q  <= m1_store_data_q;
      dc_wr_wmask_q  <= 4'hF;
      dc_wr_is_amo_q <= (m1_op_q == LSU_AMO);
      dc_wr_amo_op_q <= m1_amo_op_q;
    end else if (ae_enter_wr_dc_ptw) begin
      dc_wr_paddr_q  <= ptw_rsp_paddr;
      dc_wr_wdata_q  <= ae_wdata_q;
      dc_wr_wmask_q  <= 4'hF;
      dc_wr_is_amo_q <= (ae_op_q == LSU_AMO);
      dc_wr_amo_op_q <= ae_amo_op_q;
    end else if (!(sq_drain_ram_fire || sq_drain_ram_err || dc_clean_all_busy || (ae_state_q != AE_IDLE)) &&
                 !sq_hd_buf_valid_q && sq_drain_ram_req) begin
      dc_wr_paddr_q  <= {sq_ppn_q[sq_hd], sq_vaddr_q[sq_hd][11:0]};
      dc_wr_wdata_q  <= sq_data_q[sq_hd];
      dc_wr_wmask_q  <= sq_wstrb_q[sq_hd];
      dc_wr_is_amo_q <= 1'b0;
      dc_wr_amo_op_q <= 4'd0;
    end

    // Atomic engine payload & exception capture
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
`ifndef TARGET_SKY130
      ae_rvfi_rmask_q <= 4'd0;
      ae_rvfi_wmask_q <= 4'd0;
      ae_rvfi_rdata_q <= 32'd0;
      ae_rvfi_wdata_q <= 32'd0;
`endif
      if (m1_misaligned_q) begin
        ae_exc_valid_q <= 1'b1;
        ae_exc_code_q  <= (m1_op_q == LSU_LR) ? EXC_LOAD_MISALIGNED : EXC_STORE_MISALIGNED;
      end else if (!dtlb_hit) begin
        ae_exc_valid_q <= 1'b0;
        ae_exc_code_q  <= EXC_NONE;
      end else if (dtlb_fault) begin
        ae_exc_valid_q <= 1'b1;
        ae_exc_code_q  <= (m1_op_q == LSU_LR) ? EXC_LOAD_PAGE_FAULT : EXC_STORE_PAGE_FAULT;
      end else if (!pma_is_ram(dtlb_paddr)) begin
        ae_exc_valid_q <= 1'b1;
        ae_exc_code_q  <= (m1_op_q == LSU_LR) ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      end else begin
        ae_exc_valid_q <= 1'b0;
        ae_exc_code_q  <= EXC_NONE;
      end
    end else if ((ae_state_q == AE_NEED_TLB) && ptw_rsp_valid_clean &&
                 (ptw_owner_q == PTW_OWN_SQ) && ptw_for_amo_q) begin
      ae_paddr_q <= ptw_rsp_paddr;
      if (ptw_rsp_any_acc_fault) begin
        ae_exc_valid_q <= 1'b1;
        ae_exc_code_q  <= (ae_op_q == LSU_LR) ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      end else if (ptw_rsp_any_page_fault) begin
        ae_exc_valid_q <= 1'b1;
        ae_exc_code_q  <= (ae_op_q == LSU_LR) ? EXC_LOAD_PAGE_FAULT : EXC_STORE_PAGE_FAULT;
      end else if (!pma_is_ram(ptw_rsp_paddr)) begin
        ae_exc_valid_q <= 1'b1;
        ae_exc_code_q  <= (ae_op_q == LSU_LR) ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      end else begin
        ae_exc_valid_q <= 1'b0;
        if ((ae_op_q == LSU_SC) && !(resv_valid_q && (resv_paddr_q == ptw_rsp_paddr[31:2]))) begin
          ae_wb_data_q    <= 32'd1;
`ifndef TARGET_SKY130
          ae_rvfi_wmask_q <= 4'd0;
`endif
        end
      end
    end else if ((ae_state_q == AE_LR_WAIT_DC) && dc_rd_rsp_valid &&
                 !dc_rd_rsp_is_ptw && dc_rd_rsp_id[3] && dc_rd_rsp_hit) begin
      resv_paddr_q    <= ae_paddr_q[31:2];
      ae_exc_valid_q  <= 1'b0;
      ae_wb_data_q    <= dc_rd_rsp_rdata;
`ifndef TARGET_SKY130
      ae_rvfi_rmask_q <= 4'hF;
      ae_rvfi_wmask_q <= 4'd0;
      ae_rvfi_rdata_q <= dc_rd_rsp_rdata;
`endif
    end else if ((ae_state_q == AE_LR_WAIT_MSHR) && dc_mshr_done_valid && dc_mshr_done_err &&
                 (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
      ae_exc_valid_q <= 1'b1;
      ae_exc_code_q  <= EXC_LOAD_ACCESS_FAULT;
    end else if ((ae_state_q == AE_WR_DC) && ae_wr_dc_fire && (ae_op_q == LSU_SC)) begin
      ae_exc_valid_q  <= 1'b0;
      ae_wb_data_q    <= 32'd0;
`ifndef TARGET_SKY130
      ae_rvfi_rmask_q <= 4'd0;
      ae_rvfi_wmask_q <= 4'hF;
      ae_rvfi_wdata_q <= ae_wdata_q;
`endif
    end else if ((ae_state_q == AE_WR_DC) && !ae_wr_dc_fire &&
                 dc_mshr_done_valid && dc_mshr_done_err &&
                 (ae_paddr_q[31:5] == dc_mshr_done_line)) begin
      ae_exc_valid_q <= 1'b1;
      ae_exc_code_q  <= EXC_STORE_ACCESS_FAULT;
    end else if ((ae_state_q == AE_AMO_WAIT_RSP) && dc_amo_rsp_valid) begin
      ae_exc_valid_q  <= 1'b0;
      ae_wb_data_q    <= dc_amo_rsp_rdata;
`ifndef TARGET_SKY130
      ae_rvfi_rmask_q <= 4'hF;
      ae_rvfi_wmask_q <= 4'hF;
      ae_rvfi_rdata_q <= dc_amo_rsp_rdata;
      ae_rvfi_wdata_q <= dc_amo_rsp_wdata;
`endif
    end else if ((ae_state_q == AE_WB) && wb_take_ae) begin
      if (ae_has_lq_q && lq_valid_q[ae_lq_idx_q]) begin
        lq_state_q[ae_lq_idx_q] <= LQ_DONE;
      end
    end

    // MMIO request & response payload capture
    if (!mmio_busy_q) begin
      if (sq_drain_mmio_req) begin
        mmio_is_load_q <= 1'b0;
        mmio_addr_q    <= {sq_ppn_q[sq_hd], sq_vaddr_q[sq_hd][11:0]};
        mmio_wdata_q   <= sq_data_q[sq_hd];
        mmio_wstrb_q   <= sq_wstrb_q[sq_hd];
      end else if (has_lq_mmio_rdy && !global_flush) begin
        mmio_is_load_q          <= 1'b1;
        mmio_lq_idx_q           <= lq_mmio_idx;
        mmio_addr_q             <= {lq_ppn_q[lq_mmio_idx], lq_vaddr_q[lq_mmio_idx][11:0]};
        mmio_wdata_q            <= 32'd0;
        mmio_wstrb_q            <= lq_rmask_q[lq_mmio_idx];
        lq_state_q[lq_mmio_idx] <= LQ_WAIT_MMIO;
      end
    end else if (mmio_req_sent_q && mmio_rsp_i.valid &&
                 mmio_is_load_q && !global_flush && lq_valid_q[mmio_lq_idx_q]) begin
      mmio_wb_rob_idx_q <= lq_rob_idx_q[mmio_lq_idx_q];
      mmio_wb_rd_en_q   <= lq_rd_en_q[mmio_lq_idx_q];
      mmio_wb_pd_q      <= lq_pd_q[mmio_lq_idx_q];
      mmio_wb_vaddr_q   <= lq_vaddr_q[mmio_lq_idx_q];
      mmio_wb_data_q    <= load_extract(lq_op_q[mmio_lq_idx_q],
                                        lq_vaddr_q[mmio_lq_idx_q][1:0],
                                        mmio_rsp_i.rdata);
      mmio_wb_err_q     <= mmio_rsp_i.err;
      mmio_wb_lq_idx_q  <= mmio_lq_idx_q;
`ifndef TARGET_SKY130
      mmio_wb_rdata_q   <= mmio_rsp_i.rdata;
`endif
    end

    // Normal 2-wide LQ/SQ allocation metadata capture (placed last so re-alloc cleanly sets LQ_ALLOC)
    if (!global_flush && !br_mispred) begin
      if (lq_alloc0) begin
        lq_state_q[lq_slot0_idx]         <= LQ_ALLOC;
        lq_rob_idx_q[lq_slot0_idx]       <= alloc_i[0].rob_idx;
        lq_br_mask_q[lq_slot0_idx]       <= br_resolve
                                            ? (alloc_i[0].br_dep_mask & ~br_redir_i.chkpt_mask)
                                            :  alloc_i[0].br_dep_mask;
        lq_older_sq_mask_q[lq_slot0_idx] <= sq_live_mask_now;
      end
      if (lq_alloc1) begin
        lq_state_q[lq_slot1_idx]         <= LQ_ALLOC;
        lq_rob_idx_q[lq_slot1_idx]       <= alloc_i[1].rob_idx;
        lq_br_mask_q[lq_slot1_idx]       <= br_resolve
                                            ? (alloc_i[1].br_dep_mask & ~br_redir_i.chkpt_mask)
                                            :  alloc_i[1].br_dep_mask;
        lq_older_sq_mask_q[lq_slot1_idx] <= sq_live_mask_lane1;
      end
      if (sq_alloc0) begin
        sq_rob_idx_q[sq_slot0_idx] <= alloc_i[0].rob_idx;
        sq_br_mask_q[sq_slot0_idx] <= br_resolve
                                      ? (alloc_i[0].br_dep_mask & ~br_redir_i.chkpt_mask)
                                      :  alloc_i[0].br_dep_mask;
      end
      if (sq_alloc1) begin
        sq_rob_idx_q[sq_slot1_idx] <= alloc_i[1].rob_idx;
        sq_br_mask_q[sq_slot1_idx] <= br_resolve
                                      ? (alloc_i[1].br_dep_mask & ~br_redir_i.chkpt_mask)
                                      :  alloc_i[1].br_dep_mask;
      end
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No-op during reset
    end else begin
      if (s1_stlf_valid_q) begin
        if (!(dc_rd_s1_valid && !dc_rd_s1_is_ptw && !dc_rd_s1_id[3] &&
              (dc_rd_s1_id[2:0] == s1_stlf_lq_idx_q))) begin
          $fatal(1, "core_memblock: s1_stlf_valid_q out of sync with D$ S1 (s1_v=%0b ptw=%0b id=%0d lq=%0d)",
                 dc_rd_s1_valid, dc_rd_s1_is_ptw, dc_rd_s1_id, s1_stlf_lq_idx_q);
        end
        if (!s1_stlf_killed && (s1_any_sq_ovl !== (s1_stlf_full || s1_partial_ovl))) begin
          $fatal(1, "core_memblock: s1_any_sq_ovl=%0b != (full=%0b || part=%0b)",
                 s1_any_sq_ovl, s1_stlf_full, s1_partial_ovl);
        end
      end
      if (global_flush && comm_store_valid_i) begin
        $fatal(1, "core_memblock: comm_store_valid_i asserted simultaneously with global_flush!");
      end
      if (lq_free_cnt_q !== (4'd8 - (lq_tail_q - lq_head_q))) begin
        $fatal(1, "core_memblock: lq_free_cnt_q=%0d != ref=%0d", lq_free_cnt_q, 4'd8 - (lq_tail_q - lq_head_q));
      end
      if (sq_free_cnt_q !== (4'd8 - (sq_tail_q - sq_head_q))) begin
        $fatal(1, "core_memblock: sq_free_cnt_q=%0d != ref=%0d", sq_free_cnt_q, 4'd8 - (sq_tail_q - sq_head_q));
      end
      if (dc_load_hit_valid && !(lq_valid_q[dc_load_hit_idx] && (lq_state_q[dc_load_hit_idx] == LQ_RD_SENT))) begin
        $fatal(1, "core_memblock: dc_load_hit_valid with invalid/non-RD_SENT LQ[%0d] v=%b st=%0d",
               dc_load_hit_idx, lq_valid_q[dc_load_hit_idx], lq_state_q[dc_load_hit_idx]);
      end
      if (ae_wr_dc_q !== (ae_state_q == AE_WR_DC)) begin
        $fatal(1, "core_memblock: ae_wr_dc_q=%b out of sync with ae_state_q=%0d", ae_wr_dc_q, ae_state_q);
      end
      if (sq_hd_buf_valid_q && (ae_state_q != AE_IDLE)) begin
        $fatal(1, "core_memblock: sq_hd_buf_valid_q asserted while ae_state_q=%0d != AE_IDLE", ae_state_q);
      end
      if (ae_wr_dc_q && ((dc_wr_paddr_q !== ae_paddr_q) || (dc_wr_wdata_q !== ae_wdata_q) ||
                         (dc_wr_is_amo_q !== (ae_op_q == LSU_AMO)))) begin
        $fatal(1, "core_memblock: dc_wr_*_q out of sync with ae_*_q in AE_WR_DC");
      end
      if (itlb_req_valid_i && itlb_cam_hit &&
          (itlb_pma_ok_cam !== (pma_is_ram(itlb_cam_paddr) || pma_is_bootrom(itlb_cam_paddr)))) begin
        $fatal(1, "core_memblock: itlb_pma_ok_cam=%b != ref for paddr=%h", itlb_pma_ok_cam, itlb_cam_paddr);
      end
    end
  end
`endif

  // Unused signal sink (silences Verilator -Wall cleanly on unused struct fields)
  logic unused_mb_ok;
  assign unused_mb_ok = &{
    1'b0,
    agu_cout_unused,
    s1_stlf_paddr_q[1:0],
    s1_partial_ovl,
    dc_amo_rsp_wdata,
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
