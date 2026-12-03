// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block D (MemBlock): Standard IEEE 1800.2 / UVM 1.2 Virtual Interface
// Connects directly to rtl/memblock/core_memblock.sv via tb_top.sv struct adapters.

`timescale 1ns/1ps

interface memblock_if (input logic clk_i);

  localparam int ROB_W  = 5;
  localparam int PRF_W  = 6;
  localparam int LQ_W   = 3;
  localparam int SQ_W   = 3;
  localparam int ASID_W = 9;
  localparam int BR_W   = 4;

  // Reset
  logic                    rst_ni;

  // Live architectural CSR state (csr_live_t)
  logic [1:0]              csr_priv_i;
  logic [31:0]             csr_satp_i;
  logic                    csr_mprv_i;
  logic [1:0]              csr_mpp_i;
  logic                    csr_sum_i;
  logic                    csr_mxr_i;

  // 1-cycle branch resolution / mispredict broadcast (br_redir_t)
  logic                    br_valid_i;
  logic                    br_mispred_i;
  logic [1:0]              br_chkpt_id_i;
  logic [BR_W-1:0]         br_chkpt_mask_i;

  // Global ROB-head trap / SFENCE.VMA / FENCE.I broadcast (trap_flush_t)
  logic                    trap_flush_valid_i;
  logic [31:0]             trap_flush_pc_i;
  logic                    sfence_valid_i;
  logic [1:0]              sfence_scope_i;
  logic [ASID_W-1:0]       sfence_asid_i;
  logic [19:0]             sfence_vaddr_i;
  logic                    fencei_valid_i;

  // iTLB client ports (for core_ifu)
  logic                    itlb_req_valid_i;
  logic [31:0]             itlb_req_vaddr_i;
  logic                    itlb_rsp_hit_o;
  logic [31:0]             itlb_rsp_paddr_o;
  logic                    itlb_rsp_fault_o;
  logic                    itlb_rsp_access_fault_o;
  logic                    itlb_ptw_busy_o;

  // 2-wide LQ/SQ allocation from Rename/Dispatch (mem_alloc_t [1:0])
  logic [1:0]              alloc_valid_i;
  logic [1:0]              alloc_is_load_i;
  logic [1:0]              alloc_is_store_i;
  logic [1:0][ROB_W-1:0]   alloc_rob_idx_i;
  logic [1:0][BR_W-1:0]    alloc_br_dep_mask_i;
  logic [3:0]              lq_free_cnt_o;
  logic [3:0]              sq_free_cnt_o;
  logic [1:0][LQ_W-1:0]    alloc_lq_idx_o;
  logic [1:0][SQ_W-1:0]    alloc_sq_idx_o;

  // Slot 2 issue from Backend (mem_issue_t)
  logic                    iss_valid_i;
  logic [3:0]              iss_lsu_op_i;
  logic [3:0]              iss_amo_op_i;
  logic                    iss_is_store_i;
  logic                    iss_is_load_i;
  logic                    iss_is_serial_i;
  logic [31:0]             iss_base_val_i;
  logic [31:0]             iss_store_val_i;
  logic [31:0]             iss_imm_i;
  logic [ROB_W-1:0]        iss_rob_idx_i;
  logic [PRF_W-1:0]        iss_pd_i;
  logic                    iss_rd_en_i;
  logic [LQ_W-1:0]         iss_lq_idx_i;
  logic [SQ_W-1:0]         iss_sq_idx_i;
  logic [BR_W-1:0]         iss_br_dep_mask_i;
  logic                    mem_iss_ready_o;
  logic [ROB_W-1:0]        rob_head_idx_i;

  // CDB Slot 2 writeback & 1-cycle pipelined wakeup (cdb_wb_t)
  logic                    wb_valid_o;
  logic [ROB_W-1:0]        wb_rob_idx_o;
  logic                    wb_rd_en_o;
  logic [PRF_W-1:0]        wb_pd_o;
  logic [31:0]             wb_data_o;
  logic                    wb_exc_valid_o;
  logic [3:0]              wb_exc_code_o;
  logic [31:0]             wb_exc_tval_o;
  logic                    mem_wkp_valid_o;
  logic [PRF_W-1:0]        mem_wkp_pd_o;

  // RVFI memory observation sideband
  logic [ROB_W-1:0]        rvfi_mem_rob_idx_o;
  logic [31:0]             rvfi_mem_addr_o;
  logic [3:0]              rvfi_mem_rmask_o;
  logic [3:0]              rvfi_mem_wmask_o;
  logic [31:0]             rvfi_mem_rdata_o;
  logic [31:0]             rvfi_mem_wdata_o;

  // ROB commit notifications
  logic                    comm_store_valid_i;
  logic [SQ_W-1:0]         comm_sq_idx_i;
  logic [1:0]              comm_load_valid_i;
  logic [1:0][LQ_W-1:0]    comm_lq_idx_i;

  // Fence / sync status
  logic                    fencei_done_o;
  logic                    sfence_done_o;
  logic                    sq_empty_o;

  // 64-bit physical burst RAM bus (mem_burst_req_t / mem_burst_rsp_t)
  logic                    dmem_req_valid_o;
  logic                    dmem_req_we_o;
  logic                    dmem_req_burst_o;
  logic [31:0]             dmem_req_addr_o;
  logic [63:0]             dmem_req_wdata_o;
  logic [7:0]              dmem_req_wstrb_o;
  logic                    dmem_req_wlast_o;
  logic                    dmem_req_ready_i;
  logic                    dmem_rsp_valid_i;
  logic [63:0]             dmem_rsp_rdata_i;
  logic                    dmem_rsp_rlast_i;
  logic                    dmem_rsp_err_i;
  logic                    dmem_rsp_ready_o;

  // 32-bit uncached MMIO bus (mmio_req_t / mmio_rsp_t)
  logic                    mmio_req_valid_o;
  logic                    mmio_req_we_o;
  logic [31:0]             mmio_req_addr_o;
  logic [31:0]             mmio_req_wdata_o;
  logic [3:0]              mmio_req_wstrb_o;
  logic                    mmio_req_ready_i;
  logic                    mmio_rsp_valid_i;
  logic [31:0]             mmio_rsp_rdata_i;
  logic                    mmio_rsp_err_i;

  // Timing-safe MBIST sideband (tied inactive during functional UVM tests)
  logic                    mbist_en_i;
  logic                    mbist_csb0_i;
  logic                    mbist_web0_i;
  logic [3:0]              mbist_wmask0_i;
  logic [8:0]              mbist_addr0_i;
  logic [31:0]             mbist_din0_i;
  logic                    mbist_csb1_i;
  logic [8:0]              mbist_addr1_i;
  logic                    mbist_rd_p1_i;
  logic [1:0][31:0]        mbist_rdata_o;

  // Synchronous driver clocking block (CPU-side master inputs)
  clocking drv_cb @(posedge clk_i);
    default input #1step output #1ns;
    output csr_priv_i, csr_satp_i, csr_mprv_i, csr_mpp_i, csr_sum_i, csr_mxr_i;
    output br_valid_i, br_mispred_i, br_chkpt_id_i, br_chkpt_mask_i;
    output trap_flush_valid_i, trap_flush_pc_i;
    output sfence_valid_i, sfence_scope_i, sfence_asid_i, sfence_vaddr_i, fencei_valid_i;
    output itlb_req_valid_i, itlb_req_vaddr_i;
    output alloc_valid_i, alloc_is_load_i, alloc_is_store_i, alloc_rob_idx_i, alloc_br_dep_mask_i;
    output iss_valid_i, iss_lsu_op_i, iss_amo_op_i, iss_is_store_i, iss_is_load_i, iss_is_serial_i;
    output iss_base_val_i, iss_store_val_i, iss_imm_i, iss_rob_idx_i, iss_pd_i, iss_rd_en_i;
    output iss_lq_idx_i, iss_sq_idx_i, iss_br_dep_mask_i, rob_head_idx_i;
    output comm_store_valid_i, comm_sq_idx_i, comm_load_valid_i, comm_lq_idx_i;

    input  itlb_rsp_hit_o, itlb_rsp_paddr_o, itlb_rsp_fault_o, itlb_rsp_access_fault_o, itlb_ptw_busy_o;
    input  lq_free_cnt_o, sq_free_cnt_o, alloc_lq_idx_o, alloc_sq_idx_o;
    input  mem_iss_ready_o;
    input  wb_valid_o, wb_rob_idx_o, wb_rd_en_o, wb_pd_o, wb_data_o;
    input  wb_exc_valid_o, wb_exc_code_o, wb_exc_tval_o;
    input  mem_wkp_valid_o, mem_wkp_pd_o;
    input  rvfi_mem_rob_idx_o, rvfi_mem_addr_o, rvfi_mem_rmask_o, rvfi_mem_wmask_o;
    input  rvfi_mem_rdata_o, rvfi_mem_wdata_o;
    input  fencei_done_o, sfence_done_o, sq_empty_o;
  endclocking

  // Synchronous slave clocking block (Backing Burst RAM + MMIO slave responder)
  clocking slv_cb @(posedge clk_i);
    default input #1step output #1ns;
    input  rst_ni;
    input  dmem_req_valid_o, dmem_req_we_o, dmem_req_burst_o, dmem_req_addr_o;
    input  dmem_req_wdata_o, dmem_req_wstrb_o, dmem_req_wlast_o, dmem_rsp_ready_o;
    output dmem_req_ready_i, dmem_rsp_valid_i, dmem_rsp_rdata_i, dmem_rsp_rlast_i, dmem_rsp_err_i;

    input  mmio_req_valid_o, mmio_req_we_o, mmio_req_addr_o, mmio_req_wdata_o, mmio_req_wstrb_o;
    output mmio_req_ready_i, mmio_rsp_valid_i, mmio_rsp_rdata_i, mmio_rsp_err_i;
  endclocking

  // Synchronous passive monitor clocking block
  clocking mon_cb @(posedge clk_i);
    default input #1step output #1ns;
    input  rst_ni;
    input  csr_priv_i, csr_satp_i, csr_mprv_i, csr_mpp_i, csr_sum_i, csr_mxr_i;
    input  br_valid_i, br_mispred_i, br_chkpt_id_i, br_chkpt_mask_i;
    input  trap_flush_valid_i, sfence_valid_i, sfence_scope_i, sfence_asid_i, sfence_vaddr_i, fencei_valid_i;
    input  itlb_req_valid_i, itlb_req_vaddr_i;
    input  itlb_rsp_hit_o, itlb_rsp_paddr_o, itlb_rsp_fault_o, itlb_rsp_access_fault_o, itlb_ptw_busy_o;
    input  alloc_valid_i, alloc_is_load_i, alloc_is_store_i, alloc_rob_idx_i, alloc_br_dep_mask_i;
    input  lq_free_cnt_o, sq_free_cnt_o, alloc_lq_idx_o, alloc_sq_idx_o;
    input  iss_valid_i, iss_lsu_op_i, iss_amo_op_i, iss_is_store_i, iss_is_load_i, iss_is_serial_i;
    input  iss_base_val_i, iss_store_val_i, iss_imm_i, iss_rob_idx_i, iss_pd_i, iss_rd_en_i;
    input  iss_lq_idx_i, iss_sq_idx_i, iss_br_dep_mask_i, mem_iss_ready_o, rob_head_idx_i;
    input  wb_valid_o, wb_rob_idx_o, wb_rd_en_o, wb_pd_o, wb_data_o;
    input  wb_exc_valid_o, wb_exc_code_o, wb_exc_tval_o;
    input  mem_wkp_valid_o, mem_wkp_pd_o;
    input  rvfi_mem_rob_idx_o, rvfi_mem_addr_o, rvfi_mem_rmask_o, rvfi_mem_wmask_o;
    input  rvfi_mem_rdata_o, rvfi_mem_wdata_o;
    input  comm_store_valid_i, comm_sq_idx_i, comm_load_valid_i, comm_lq_idx_i;
    input  fencei_done_o, sfence_done_o, sq_empty_o;
    input  dmem_req_valid_o, dmem_req_we_o, dmem_req_burst_o, dmem_req_addr_o, dmem_req_wlast_o, dmem_req_ready_i;
    input  dmem_rsp_valid_i, dmem_rsp_rlast_i, dmem_rsp_err_i, dmem_rsp_ready_o;
    input  mmio_req_valid_o, mmio_req_we_o, mmio_req_addr_o, mmio_req_ready_i;
    input  mmio_rsp_valid_i, mmio_rsp_err_i;
  endclocking

  // Protocol & Architectural Safety SVA Assertions
  property p_ctrl_outputs_known;
    @(posedge clk_i) disable iff (!rst_ni)
      (!$isunknown(mem_iss_ready_o) && !$isunknown(wb_valid_o) &&
       !$isunknown(mem_wkp_valid_o) && !$isunknown(sq_empty_o) &&
       !$isunknown(fencei_done_o)   && !$isunknown(sfence_done_o) &&
       !$isunknown(dmem_req_valid_o) && !$isunknown(mmio_req_valid_o));
  endproperty
  a_ctrl_outputs_known: assert property (p_ctrl_outputs_known)
    else $error("[memblock_if] Unknown X/Z on MemBlock control output!");

  property p_free_cnt_bounds;
    @(posedge clk_i) disable iff (!rst_ni)
      ((lq_free_cnt_o <= 4'd8) && (sq_free_cnt_o <= 4'd8));
  endproperty
  a_free_cnt_bounds: assert property (p_free_cnt_bounds)
    else $error("[memblock_if] Queue free count out of range: lq=%0d sq=%0d", lq_free_cnt_o, sq_free_cnt_o);

  property p_no_flush_and_comm_store;
    @(posedge clk_i) disable iff (!rst_ni)
      !(trap_flush_valid_i && comm_store_valid_i);
  endproperty
  a_no_flush_and_comm_store: assert property (p_no_flush_and_comm_store)
    else $error("[memblock_if] Illegal simultaneous trap_flush_valid_i and comm_store_valid_i!");

  property p_dmem_burst_32b_aligned;
    @(posedge clk_i) disable iff (!rst_ni)
      dmem_req_valid_o |-> (dmem_req_burst_o && (dmem_req_addr_o[4:0] == 5'd0));
  endproperty
  a_dmem_burst_32b_aligned: assert property (p_dmem_burst_32b_aligned)
    else $error("[memblock_if] Unaligned or non-burst dmem_req_o addr=0x%08h burst=%0b",
                dmem_req_addr_o, dmem_req_burst_o);

  property p_wb_payload_known;
    @(posedge clk_i) disable iff (!rst_ni)
      wb_valid_o |-> (!$isunknown(wb_rob_idx_o) && !$isunknown(wb_exc_valid_o) &&
                      !$isunknown(wb_rd_en_o));
  endproperty
  a_wb_payload_known: assert property (p_wb_payload_known)
    else $error("[memblock_if] Unknown X/Z on valid mem_wb_o payload!");

endinterface
