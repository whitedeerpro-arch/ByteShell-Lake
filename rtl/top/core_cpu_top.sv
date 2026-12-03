// SPDX-License-Identifier: MIT
// CoreKernel-O2 Integrated 2-Wide Out-of-Order RISC-V CPU Core Top (core_cpu_top)
//
// Integrates:
//   - Block A: XiangShan-style 3-stage overriding BPU (uBTB+FTB+TAGE-SC-L+ITTAGE+RAS) + 16-entry FTQ
//   - Block B: 4 KB 2-way VIPT L1 I-Cache (2x 2KB OpenRAM) + 2-wide RVC Aligner IFU + 8-entry IBuffer
//   - Block C: 2-wide Mid-End (Decode/Rename/4-Chkpt/3-Ptr Freelist) + 3x8 IQ + 64x32b PRF + 32-ROB + CSR
//   - Block D: Parameterized iTLB/dTLB + Coherent Sv32 PTW + 4 KB 2-way VIPT WB D$ (2x 2KB OpenRAM) + 8-LQ/8-SQ
//
// Parameters:
//   - BPU_PROFILE : 0 = Lite (uBTB+Bimodal+RAS), 1 = Full (uBTB+FTB+TAGE-SC-L+ITTAGE+RAS)
//   - ITLB_ENTRIES / DTLB_ENTRIES : 0 (uncached bypass) / 2 / 4 / 8 / 16 (Astra ablation ready!)
//   - ENABLE_RVC  : 1 = RV32IMAC, 0 = RV32IMA
//   - RESET_PC    : Reset vector (default 0x0000_1000 BootROM; overrideable to 0x8000_0000 for direct RAM boot)

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module core_cpu_top #(
  parameter int          BPU_PROFILE  = 1,
  parameter int          ITLB_ENTRIES = CORE_ITLB_DEF,
  parameter int          DTLB_ENTRIES = CORE_DTLB_DEF,
  parameter bit          ENABLE_RVC   = 1'b1,
  parameter logic [31:0] RESET_PC     = 32'h0000_1000
) (
  input  logic            clk_i,
  input  logic            rst_ni,

  // External Interrupts & CLINT Timebase
  input  logic [63:0]     mtime_i,
  input  logic            irq_msip_i,
  input  logic            irq_mtip_i,
  input  logic            irq_meip_i,
  input  logic            irq_seip_i,

  // Plane 1A: 64-bit Burst Instruction Cache Bus (to core_bus_xbar)
  output mem_burst_req_t  imem_req_o,
  input  logic            imem_req_ready_i,
  input  mem_burst_rsp_t  imem_rsp_i,
  output logic            imem_rsp_ready_o,

  // Plane 1B: 64-bit Burst Data Cache Bus (to core_bus_xbar)
  output mem_burst_req_t  dmem_req_o,
  input  logic            dmem_req_ready_i,
  input  mem_burst_rsp_t  dmem_rsp_i,
  output logic            dmem_rsp_ready_o,

  // Plane 2: 32-bit Uncached MMIO Bus (to core_bus_xbar)
  output mmio_req_t       mmio_req_o,
  input  logic            mmio_req_ready_i,
  input  mmio_rsp_t       mmio_rsp_i,

  // 2-Slot RVFI Commit Observation & Lightweight Performance Event Strobes
  output rvfi_pkt_t [1:0]  rvfi_o,
  output logic [7:0]       perf_evt_o,

  // Timing-Safe Parallel 10-SRAM MBIST Bus (0..1=I$, 2..3=D$, 4..7=TAGE, 8..9=SRAM-FTB)
  input  logic             mbist_en_i,
  input  logic             mbist_csb0_2k_i,
  input  logic             mbist_csb0_1k_i,
  input  logic             mbist_web0_i,
  input  logic [3:0]       mbist_wmask0_i,
  input  logic [8:0]       mbist_addr0_i,
  input  logic [31:0]      mbist_din0_i,
  input  logic             mbist_csb1_2k_i,
  input  logic             mbist_csb1_1k_i,
  input  logic [8:0]       mbist_addr1_i,
  input  logic             mbist_rd_p1_i,
  output logic [9:0][31:0] mbist_rdata_o
);

  // ==========================================================================
  // 1. Inter-Block Wires
  // ==========================================================================
  // Global redirects / flushes / live CSR
  br_redir_t                      br_redir;
  trap_flush_t                    trap_flush;
  csr_live_t                      csr_live;

  // Block A (BPU <-> FTQ)
  logic                           ftq_ready;
  bpu_pred_t                      bpu_s1_pred, bpu_s2_pred, bpu_s3_pred;
  logic                           bpu_s2_override, bpu_s3_override;
  bpu_train_t                     bpu_train;
  logic [CORE_RAS_W-1:0]          br_recover_ras_tos;
  logic [30:0]                    br_recover_ras_top;
  logic [30:0]                    br_recover_call_pc;
  logic [CORE_BPU_META_W-1:0]     br_recover_meta;
  logic                           ftq_train_busy;

  // Block A <-> Block B (FTQ <-> IFU)
  logic                           ifu_req_valid;
  logic                           ifu_req_ready;
  logic [CORE_FTQ_W-1:0]          ifu_req_ftq_idx;
  ftq_ifu_req_t                   ifu_req_pred;

  logic                           ifu_redir_valid;
  logic [31:0]                    ifu_redir_pc;
  logic [CORE_FTQ_W-1:0]          ifu_redir_ftq_idx;
  logic [1:0]                     ifu_redir_cfi_off;
  logic                           ifu_redir_is_rvc;
  logic [2:0]                     ifu_redir_cfi_type;

  // Block B internal (IFU <-> ICache <-> IBuffer)
  logic                           ic_kill;
  logic                           ic_req_valid, ic_req_ready;
  logic [31:0]                    ic_req_va, ic_req_pa;
  logic                           ic_req_uncached;
  logic                           ic_rsp_valid, ic_rsp_word1_valid, ic_rsp_err;
  logic [63:0]                    ic_rsp_data64;

  logic [1:0]                     ibuf_enq_valid, ibuf_enq_ready;
  if_ibuf_pkt_t [1:0]             ibuf_enq_pkt;
  logic                           ibuf_enq_can_accept_2_unused;
  logic [1:0]                     ibuf_deq_valid_unused;
  if_ibuf_pkt_t [1:0]             ibuf_deq_pkt;
  logic [1:0]                     ibuf_deq_ready;
  logic [$clog2(CORE_IBUF_ENTRIES):0] ibuf_count_unused;

  // Block B <-> Block D (IFU <-> MemBlock iTLB)
  logic                           itlb_req_valid;
  logic [31:0]                    itlb_req_vaddr;
  logic                           itlb_rsp_hit;
  logic [31:0]                    itlb_rsp_paddr;
  logic                           itlb_rsp_fault;
  logic                           itlb_rsp_access_fault;
  logic                           itlb_ptw_busy;

  // Block C <-> Block A (Backend <-> FTQ PC offload & commit training)
  logic [3:0][CORE_FTQ_W-1:0]     ftq_pc_idx;
  logic [3:0][30:0]               ftq_pc_start;
  logic [30:0]                    ftq_ex0_pred_tgt;
  logic [1:0]                     comm_valid;
  logic [1:0]                     comm_ftq_end;
  logic [1:0][CORE_FTQ_W-1:0]     comm_ftq_idx;
  logic [1:0]                     comm_br_taken;
  logic [1:0]                     comm_br_mispred;
  logic [1:0][30:0]               comm_target_pc;

  // Block C <-> Block D (Backend <-> MemBlock)
  mem_alloc_t [1:0]               mem_alloc;
  logic [CORE_LQ_W:0]             lq_free_cnt;
  logic [CORE_SQ_W:0]             sq_free_cnt;
  logic [1:0][CORE_LQ_W-1:0]      alloc_lq_idx;
  logic [1:0][CORE_SQ_W-1:0]      alloc_sq_idx;

  mem_issue_t                     mem_iss;
  logic                           mem_iss_ready;
  logic [CORE_ROB_W-1:0]          rob_head_idx;

  cdb_wb_t                        mem_wb;
  logic                           mem_wkp_valid;
  logic [CORE_PRF_W-1:0]          mem_wkp_pd;

  logic                           comm_store_valid;
  logic [CORE_SQ_W-1:0]           comm_sq_idx;
  logic [1:0]                     comm_load_valid;
  logic [1:0][CORE_LQ_W-1:0]      comm_lq_idx;
  logic                           sq_empty;

  logic [CORE_ROB_W-1:0]          rvfi_mem_rob_idx;
  logic [31:0]                    rvfi_mem_addr;
  logic [3:0]                     rvfi_mem_rmask;
  logic [3:0]                     rvfi_mem_wmask;
  logic [31:0]                    rvfi_mem_rdata;
  logic [31:0]                    rvfi_mem_wdata;
  logic                           rvfi_mem_valid;

  assign rvfi_mem_valid = (rvfi_mem_rmask != 4'b0000) || (rvfi_mem_wmask != 4'b0000);

  // Backend -> BPU 1-cycle flopped DataSC writeback digest bus (13 wires)
  logic             bpu_wb_dig_valid;
  logic             bpu_wb_dig_is_load;
  logic             bpu_wb_dig_is_a0;
  logic [9:0]       bpu_wb_dig_data;

  // MBIST post-capture readback aggregation across all 10 OpenRAM macros
  logic [1:0][31:0] ic_mbist_rdata;
  logic [1:0][31:0] dc_mbist_rdata;
  logic [5:0][31:0] bpu_mbist_rdata;

  assign mbist_rdata_o[1:0] = ic_mbist_rdata;
  assign mbist_rdata_o[3:2] = dc_mbist_rdata;
  assign mbist_rdata_o[9:4] = bpu_mbist_rdata;

  // ==========================================================================
  // 2. Ordered FENCE.I Sequencer: D$ CLEAN_ALL -> I$ Invalidate -> ROB Commit
  // ==========================================================================
  typedef enum logic [1:0] {
    FI_TOP_IDLE = 2'd0,
    FI_TOP_MEM  = 2'd1,
    FI_TOP_IC   = 2'd2
  } fi_top_state_e;

  fi_top_state_e fi_top_q;
  logic          mem_fencei_done;
  logic          mem_sfence_done_unused;
  logic          ic_fencei_inv;
  logic          ic_fencei_done;
  logic          backend_fencei_done;
  trap_flush_t   mem_trap_flush;

  always_comb begin
    mem_trap_flush              = trap_flush;
    mem_trap_flush.fencei_valid = (fi_top_q == FI_TOP_IDLE) && trap_flush.fencei_valid;
    ic_fencei_inv               = (fi_top_q == FI_TOP_MEM)  && mem_fencei_done;
    backend_fencei_done         = (fi_top_q == FI_TOP_IC)   && ic_fencei_done;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      fi_top_q <= FI_TOP_IDLE;
    end else if (trap_flush.flush_valid) begin
      fi_top_q <= FI_TOP_IDLE;
    end else begin
      case (fi_top_q)
        FI_TOP_IDLE: if (trap_flush.fencei_valid) fi_top_q <= FI_TOP_MEM;
        FI_TOP_MEM:  if (mem_fencei_done)         fi_top_q <= FI_TOP_IC;
        FI_TOP_IC:   if (ic_fencei_done)          fi_top_q <= FI_TOP_IDLE;
        default:                                  fi_top_q <= FI_TOP_IDLE;
      endcase
    end
  end

  // ==========================================================================
  // 3. Block A: 3-Stage Overriding BPU + 16-Entry FTQ
  // ==========================================================================
  core_bpu #(
    .BPU_PROFILE (BPU_PROFILE),
    .RESET_PC    (RESET_PC)
  ) u_bpu (
    .clk_i                 (clk_i),
    .rst_ni                (rst_ni),
    .ftq_ready_i           (ftq_ready),
    .s1_pred_o             (bpu_s1_pred),
    .s2_override_o         (bpu_s2_override),
    .s2_pred_o             (bpu_s2_pred),
    .s3_override_o         (bpu_s3_override),
    .s3_pred_o             (bpu_s3_pred),
    .ifu_redir_valid_i     (ifu_redir_valid),
    .ifu_redir_pc_i        (ifu_redir_pc),
    .ifu_redir_cfi_type_i  (ifu_redir_cfi_type),
    .br_redir_i            (br_redir),
    .br_recover_ras_tos_i  (br_recover_ras_tos),
    .br_recover_ras_top_i  (br_recover_ras_top),
    .br_recover_call_pc_i  (br_recover_call_pc),
    .br_recover_meta_i     (br_recover_meta),
    .ftq_train_busy_i      (ftq_train_busy),
    .trap_flush_i          (trap_flush),
    .train_i               (bpu_train),
    .wb_dig_valid_i        (bpu_wb_dig_valid),
    .wb_dig_is_load_i      (bpu_wb_dig_is_load),
    .wb_dig_is_a0_i        (bpu_wb_dig_is_a0),
    .wb_dig_data_i         (bpu_wb_dig_data),
    .mbist_en_i            (mbist_en_i),
    .mbist_csb0_2k_i       (mbist_csb0_2k_i),
    .mbist_csb0_1k_i       (mbist_csb0_1k_i),
    .mbist_web0_i          (mbist_web0_i),
    .mbist_wmask0_i        (mbist_wmask0_i),
    .mbist_addr0_i         (mbist_addr0_i),
    .mbist_din0_i          (mbist_din0_i),
    .mbist_csb1_2k_i       (mbist_csb1_2k_i),
    .mbist_csb1_1k_i       (mbist_csb1_1k_i),
    .mbist_addr1_i         (mbist_addr1_i),
    .mbist_rd_p1_i         (mbist_rd_p1_i),
    .mbist_rdata_o         (bpu_mbist_rdata)
  );

  core_ftq #(
    .BPU_PROFILE (BPU_PROFILE)
  ) u_ftq (
    .clk_i                 (clk_i),
    .rst_ni                (rst_ni),
    .ftq_ready_o           (ftq_ready),
    .s1_pred_i             (bpu_s1_pred),
    .s2_override_i         (bpu_s2_override),
    .s2_pred_i             (bpu_s2_pred),
    .s3_override_i         (bpu_s3_override),
    .s3_pred_i             (bpu_s3_pred),
    .ifu_req_valid_o       (ifu_req_valid),
    .ifu_req_ready_i       (ifu_req_ready),
    .ifu_req_ftq_idx_o     (ifu_req_ftq_idx),
    .ifu_req_pred_o        (ifu_req_pred),
    .ifu_redir_valid_i     (ifu_redir_valid),
    .ifu_redir_ftq_idx_i   (ifu_redir_ftq_idx),
    .ifu_redir_cfi_off_i   (ifu_redir_cfi_off),
    .ifu_redir_is_rvc_i    (ifu_redir_is_rvc),
    .ifu_redir_cfi_type_i  (ifu_redir_cfi_type),
    .ifu_redir_target_i    (ifu_redir_pc[31:1]),
    .br_redir_i            (br_redir),
    .br_recover_ras_tos_o  (br_recover_ras_tos),
    .br_recover_ras_top_o  (br_recover_ras_top),
    .br_recover_call_pc_o  (br_recover_call_pc),
    .br_recover_meta_o     (br_recover_meta),
    .ftq_train_busy_o      (ftq_train_busy),
    .trap_flush_i          (trap_flush),
    .pc_rd_idx_i           (ftq_pc_idx),
    .pc_rd_start_o         (ftq_pc_start),
    .ex0_pred_tgt_o        (ftq_ex0_pred_tgt),
    .comm_valid_i          (comm_valid),
    .comm_ftq_end_i        (comm_ftq_end),
    .comm_ftq_idx_i        (comm_ftq_idx),
    .comm_br_taken_i       (comm_br_taken),
    .comm_br_mispred_i     (comm_br_mispred),
    .comm_target_pc_i      (comm_target_pc),
    .train_o               (bpu_train)
  );

  // ==========================================================================
  // 4. Block B: 4 KB VIPT L1 I-Cache + 2-Wide RVC IFU + 8-Entry IBuffer
  // ==========================================================================
  core_icache u_icache (
    .clk_i             (clk_i),
    .rst_ni            (rst_ni),
    .kill_i            (ic_kill),
    .fencei_inv_i      (ic_fencei_inv),
    .fencei_done_o     (ic_fencei_done),
    .req_valid_i       (ic_req_valid),
    .req_ready_o       (ic_req_ready),
    .req_va_i          (ic_req_va),
    .req_pa_i          (ic_req_pa),
    .req_uncached_i    (ic_req_uncached),
    .rsp_valid_o       (ic_rsp_valid),
    .rsp_data64_o      (ic_rsp_data64),
    .rsp_word1_valid_o (ic_rsp_word1_valid),
    .rsp_err_o         (ic_rsp_err),
    .mem_req_o         (imem_req_o),
    .mem_req_ready_i   (imem_req_ready_i),
    .mem_rsp_i         (imem_rsp_i),
    .mem_rsp_ready_o   (imem_rsp_ready_o),
    .mbist_en_i        (mbist_en_i),
    .mbist_csb0_i      (mbist_csb0_2k_i),
    .mbist_web0_i      (mbist_web0_i),
    .mbist_wmask0_i    (mbist_wmask0_i),
    .mbist_addr0_i     (mbist_addr0_i),
    .mbist_din0_i      (mbist_din0_i),
    .mbist_csb1_i      (mbist_csb1_2k_i),
    .mbist_addr1_i     (mbist_addr1_i),
    .mbist_rd_p1_i     (mbist_rd_p1_i),
    .mbist_rdata_o     (ic_mbist_rdata)
  );

  core_ifu #(
    .ENABLE_RVC (ENABLE_RVC)
  ) u_ifu (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .br_redir_i              (br_redir),
    .trap_flush_i            (trap_flush),
    .ifu_req_valid_i         (ifu_req_valid),
    .ifu_req_ready_o         (ifu_req_ready),
    .ifu_req_ftq_idx_i       (ifu_req_ftq_idx),
    .ifu_req_pred_i          (ifu_req_pred),
    .ifu_redir_valid_o       (ifu_redir_valid),
    .ifu_redir_pc_o          (ifu_redir_pc),
    .ifu_redir_ftq_idx_o     (ifu_redir_ftq_idx),
    .ifu_redir_cfi_off_o     (ifu_redir_cfi_off),
    .ifu_redir_is_rvc_o      (ifu_redir_is_rvc),
    .ifu_redir_cfi_type_o    (ifu_redir_cfi_type),
    .itlb_req_valid_o        (itlb_req_valid),
    .itlb_req_vaddr_o        (itlb_req_vaddr),
    .itlb_rsp_hit_i          (itlb_rsp_hit),
    .itlb_rsp_paddr_i        (itlb_rsp_paddr),
    .itlb_rsp_fault_i        (itlb_rsp_fault),
    .itlb_rsp_access_fault_i (itlb_rsp_access_fault),
    .itlb_ptw_busy_i         (itlb_ptw_busy),
    .ic_kill_o               (ic_kill),
    .ic_req_valid_o          (ic_req_valid),
    .ic_req_ready_i          (ic_req_ready),
    .ic_req_va_o             (ic_req_va),
    .ic_req_pa_o             (ic_req_pa),
    .ic_req_uncached_o       (ic_req_uncached),
    .ic_rsp_valid_i          (ic_rsp_valid),
    .ic_rsp_data64_i         (ic_rsp_data64),
    .ic_rsp_word1_valid_i    (ic_rsp_word1_valid),
    .ic_rsp_err_i            (ic_rsp_err),
    .ibuf_enq_valid_o        (ibuf_enq_valid),
    .ibuf_enq_pkt_o          (ibuf_enq_pkt),
    .ibuf_enq_ready_i        (ibuf_enq_ready)
  );

  logic ibuf_flush;
  assign ibuf_flush = trap_flush.flush_valid || (br_redir.valid && br_redir.mispred);

  core_ibuf u_ibuf (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .flush_i            (ibuf_flush),
    .enq_valid_i        (ibuf_enq_valid),
    .enq_pkt_i          (ibuf_enq_pkt),
    .enq_ready_o        (ibuf_enq_ready),
    .enq_can_accept_2_o (ibuf_enq_can_accept_2_unused),
    .deq_valid_o        (ibuf_deq_valid_unused),
    .deq_pkt_o          (ibuf_deq_pkt),
    .deq_ready_i        (ibuf_deq_ready),
    .count_o            (ibuf_count_unused)
  );

  // ==========================================================================
  // 5. Block C: 2-Wide Mid-End + 3-Issue-Slot OoO Backend + ROB + CSR
  // ==========================================================================
  core_midend_backend #(
    .ENABLE_RVC (ENABLE_RVC)
  ) u_backend (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .ibuf_pkt_i         (ibuf_deq_pkt),
    .ibuf_ready_o       (ibuf_deq_ready),
    .ftq_pc_idx_o       (ftq_pc_idx),
    .ftq_pc_start_i     (ftq_pc_start),
    .ftq_ex0_pred_tgt_i (ftq_ex0_pred_tgt),
    .br_redir_o         (br_redir),
    .trap_flush_o       (trap_flush),
    .comm_valid_o       (comm_valid),
    .comm_ftq_end_o     (comm_ftq_end),
    .comm_ftq_idx_o     (comm_ftq_idx),
    .comm_br_taken_o    (comm_br_taken),
    .comm_br_mispred_o  (comm_br_mispred),
    .comm_target_pc_o   (comm_target_pc),
    .mem_alloc_o        (mem_alloc),
    .lq_free_cnt_i      (lq_free_cnt),
    .sq_free_cnt_i      (sq_free_cnt),
    .alloc_lq_idx_i     (alloc_lq_idx),
    .alloc_sq_idx_i     (alloc_sq_idx),
    .mem_iss_o          (mem_iss),
    .mem_iss_ready_i    (mem_iss_ready),
    .rob_head_idx_o     (rob_head_idx),
    .mem_wb_i           (mem_wb),
    .mem_wkp_valid_i    (mem_wkp_valid),
    .mem_wkp_pd_i       (mem_wkp_pd),
    .comm_store_valid_o (comm_store_valid),
    .comm_sq_idx_o      (comm_sq_idx),
    .comm_load_valid_o  (comm_load_valid),
    .comm_lq_idx_o      (comm_lq_idx),
    .sq_empty_i         (sq_empty),
    .fencei_done_i      (backend_fencei_done),
    .rvfi_mem_valid_i   (rvfi_mem_valid),
    .rvfi_mem_rob_idx_i (rvfi_mem_rob_idx),
    .rvfi_mem_addr_i    (rvfi_mem_addr),
    .rvfi_mem_rmask_i   (rvfi_mem_rmask),
    .rvfi_mem_wmask_i   (rvfi_mem_wmask),
    .rvfi_mem_rdata_i   (rvfi_mem_rdata),
    .rvfi_mem_wdata_i   (rvfi_mem_wdata),
    .mtime_i            (mtime_i),
    .irq_msip_i         (irq_msip_i),
    .irq_mtip_i         (irq_mtip_i),
    .irq_meip_i         (irq_meip_i),
    .irq_seip_i         (irq_seip_i),
    .csr_live_o         (csr_live),
    .rvfi_o             (rvfi_o),
    .bpu_wb_dig_valid_o   (bpu_wb_dig_valid),
    .bpu_wb_dig_is_load_o (bpu_wb_dig_is_load),
    .bpu_wb_dig_is_a0_o   (bpu_wb_dig_is_a0),
    .bpu_wb_dig_data_o    (bpu_wb_dig_data)
  );

  // ==========================================================================
  // 6. Block D: OoO MemBlock (TLB + Coherent Sv32 PTW + 4KB WB D$ + 8-LQ/8-SQ)
  // ==========================================================================
  core_memblock #(
    .ITLB_ENTRIES (ITLB_ENTRIES),
    .DTLB_ENTRIES (DTLB_ENTRIES)
  ) u_memblock (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .csr_live_i              (csr_live),
    .br_redir_i              (br_redir),
    .trap_flush_i            (mem_trap_flush),
    .itlb_req_valid_i        (itlb_req_valid),
    .itlb_req_vaddr_i        (itlb_req_vaddr),
    .itlb_rsp_hit_o          (itlb_rsp_hit),
    .itlb_rsp_paddr_o        (itlb_rsp_paddr),
    .itlb_rsp_fault_o        (itlb_rsp_fault),
    .itlb_rsp_access_fault_o (itlb_rsp_access_fault),
    .itlb_ptw_busy_o         (itlb_ptw_busy),
    .alloc_i                 (mem_alloc),
    .lq_free_cnt_o           (lq_free_cnt),
    .sq_free_cnt_o           (sq_free_cnt),
    .alloc_lq_idx_o          (alloc_lq_idx),
    .alloc_sq_idx_o          (alloc_sq_idx),
    .mem_iss_i               (mem_iss),
    .mem_iss_ready_o         (mem_iss_ready),
    .rob_head_idx_i          (rob_head_idx),
    .mem_wb_o                (mem_wb),
    .mem_wkp_valid_o         (mem_wkp_valid),
    .mem_wkp_pd_o            (mem_wkp_pd),
    .rvfi_mem_rob_idx_o      (rvfi_mem_rob_idx),
    .rvfi_mem_addr_o         (rvfi_mem_addr),
    .rvfi_mem_rmask_o        (rvfi_mem_rmask),
    .rvfi_mem_wmask_o        (rvfi_mem_wmask),
    .rvfi_mem_rdata_o        (rvfi_mem_rdata),
    .rvfi_mem_wdata_o        (rvfi_mem_wdata),
    .comm_store_valid_i      (comm_store_valid),
    .comm_sq_idx_i           (comm_sq_idx),
    .comm_load_valid_i       (comm_load_valid),
    .comm_lq_idx_i           (comm_lq_idx),
    .fencei_done_o           (mem_fencei_done),
    .sfence_done_o           (mem_sfence_done_unused),
    .sq_empty_o              (sq_empty),
    .dmem_req_o              (dmem_req_o),
    .dmem_req_ready_i        (dmem_req_ready_i),
    .dmem_rsp_i              (dmem_rsp_i),
    .dmem_rsp_ready_o        (dmem_rsp_ready_o),
    .mmio_req_o              (mmio_req_o),
    .mmio_req_ready_i        (mmio_req_ready_i),
    .mmio_rsp_i              (mmio_rsp_i),
    .mbist_en_i              (mbist_en_i),
    .mbist_csb0_i            (mbist_csb0_2k_i),
    .mbist_web0_i            (mbist_web0_i),
    .mbist_wmask0_i          (mbist_wmask0_i),
    .mbist_addr0_i           (mbist_addr0_i),
    .mbist_din0_i            (mbist_din0_i),
    .mbist_csb1_i            (mbist_csb1_2k_i),
    .mbist_addr1_i           (mbist_addr1_i),
    .mbist_rd_p1_i           (mbist_rd_p1_i),
    .mbist_rdata_o           (dc_mbist_rdata)
  );

  // ==========================================================================
  // 7. Zero-Cost Performance Event Observation Strobes (for BPU/TLB Ablation)
  // ==========================================================================
  assign perf_evt_o[0] = br_redir.valid;                             // Branch resolved
  assign perf_evt_o[1] = br_redir.valid && br_redir.mispred;         // Branch mispredicted
  assign perf_evt_o[2] = bpu_s2_override;                            // BPU S2 override
  assign perf_evt_o[3] = bpu_s3_override;                            // BPU S3 override
  assign perf_evt_o[4] = ifu_redir_valid;                            // IFU F2 JAL redirect
  assign perf_evt_o[5] = itlb_ptw_busy;                              // PTW active cycle
  assign perf_evt_o[6] = imem_req_o.valid && imem_req_ready_i;       // I-Cache bus miss
  assign perf_evt_o[7] = dmem_req_o.valid && dmem_req_ready_i && !dmem_req_o.we; // D-Cache read miss

endmodule
