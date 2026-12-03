// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block B UVM Verification Wrapper: core_icache + core_ifu + core_ibuf
//
// Extends the flat Block B boundary with ifu_req_ras_top_val_i (for v1.3 F2 cold-RET
// self-redirect verification) and passive observation taps for UVM functional coverage.
// Leaves existing dv/unit/ifu/ifu_icache_wrap.sv untouched.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_mem_defs.svh"

module ifu_icache_uvm_wrap #(
  parameter bit ENABLE_RVC = 1'b1
) (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  // Global Flush / Redirect / FENCE.I
  input  logic                  br_redir_valid_i,
  input  logic                  br_redir_mispred_i,
  input  logic                  trap_flush_valid_i,
  input  logic                  fencei_inv_i,
  output logic                  fencei_done_o,

  // FTQ -> IFU Fetch Request Port (including v1.3 ras_top_val for F2 cold-RET!)
  input  logic                  ifu_req_valid_i,
  output logic                  ifu_req_ready_o,
  input  logic [CORE_FTQ_W-1:0] ifu_req_ftq_idx_i,
  input  logic [30:0]           ifu_req_start_pc_i,     // PC[31:1]
  input  logic                  ifu_req_cfi_valid_i,
  input  logic [1:0]            ifu_req_cfi_offset_i,
  input  logic                  ifu_req_cfi_is_rvc_i,
  input  logic                  ifu_req_pred_taken_i,
  input  logic [30:0]           ifu_req_ras_top_val_i,  // Pre-block RAS top PC[31:1]

  // F2 Predecode Self-Redirect -> BPU/FTQ
  output logic                  ifu_redir_valid_o,
  output logic [31:0]           ifu_redir_pc_o,
  output logic [CORE_FTQ_W-1:0] ifu_redir_ftq_idx_o,
  output logic [1:0]            ifu_redir_cfi_off_o,
  output logic                  ifu_redir_is_rvc_o,
  output logic [2:0]            ifu_redir_cfi_type_o,

  // Flat Combinational iTLB Query Interface
  output logic                  itlb_req_valid_o,
  output logic [31:0]           itlb_req_vaddr_o,
  input  logic                  itlb_rsp_hit_i,
  input  logic [31:0]           itlb_rsp_paddr_i,
  input  logic                  itlb_rsp_fault_i,
  input  logic                  itlb_rsp_access_fault_i,
  input  logic                  itlb_ptw_busy_i,

  // Physical 64-bit Burst / Single-Word Memory Bus (I$ <-> RAM/BootROM)
  output logic                  mem_req_valid_o,
  output logic                  mem_req_we_o,
  output logic                  mem_req_burst_o,
  output logic [31:0]           mem_req_addr_o,
  input  logic                  mem_req_ready_i,
  input  logic                  mem_rsp_valid_i,
  input  logic [63:0]           mem_rsp_rdata_i,
  input  logic                  mem_rsp_rlast_i,
  input  logic                  mem_rsp_err_i,
  output logic                  mem_rsp_ready_o,

  // IBuffer 2-Wide FWFT Dequeue Interface (to Decode)
  output logic [1:0]            ibuf_deq_valid_o,
  input  logic [1:0]            ibuf_deq_ready_i,
  output logic [3:0]            ibuf_count_o,

  // Lane 0 decoded packet fields
  output logic [31:0]           deq0_inst_o,
  output logic                  deq0_is_rvc_o,
  output logic [CORE_FTQ_W-1:0] deq0_ftq_idx_o,
  output logic [1:0]            deq0_ftq_offset_o,
  output logic                  deq0_is_ftq_end_o,
  output logic                  deq0_pred_taken_o,
  output logic                  deq0_exc_valid_o,
  output logic [3:0]            deq0_exc_code_o,
  output logic                  deq0_exc_hi_half_o,

  // Lane 1 decoded packet fields
  output logic [31:0]           deq1_inst_o,
  output logic                  deq1_is_rvc_o,
  output logic [CORE_FTQ_W-1:0] deq1_ftq_idx_o,
  output logic [1:0]            deq1_ftq_offset_o,
  output logic                  deq1_is_ftq_end_o,
  output logic                  deq1_pred_taken_o,
  output logic                  deq1_exc_valid_o,
  output logic [3:0]            deq1_exc_code_o,
  output logic                  deq1_exc_hi_half_o,

  // Passive observation taps for UVM scoreboard & functional coverage
  output logic                  obs_ic_req_valid_o,
  output logic                  obs_ic_req_ready_o,
  output logic                  obs_ic_req_uncached_o,
  output logic                  obs_ic_rsp_valid_o,
  output logic                  obs_ic_rsp_word1_valid_o,
  output logic                  obs_ic_rsp_err_o,
  output logic                  obs_ic_kill_o,
  output logic [1:0]            obs_ibuf_enq_valid_o,
  output logic [1:0]            obs_ibuf_enq_ready_o
);

  // Assemble frozen packed structs from flat wrapper ports
  br_redir_t      br_redir;
  trap_flush_t    trap_flush;
  ftq_ifu_req_t   ifu_req_pred;
  mem_burst_req_t mem_req;
  mem_burst_rsp_t mem_rsp;

  // Internal Block B interconnect wires
  logic                ic_kill;
  logic                ic_req_valid;
  logic                ic_req_ready;
  logic [31:0]         ic_req_va;
  logic [31:0]         ic_req_pa;
  logic                ic_req_uncached;
  logic                ic_rsp_valid;
  logic [63:0]         ic_rsp_data64;
  logic                ic_rsp_word1_valid;
  logic                ic_rsp_err;

  logic [1:0]          ibuf_enq_valid;
  if_ibuf_pkt_t [1:0]  ibuf_enq_pkt;
  logic [1:0]          ibuf_enq_ready;
  logic                ibuf_enq_can_accept_2;
  if_ibuf_pkt_t [1:0]  ibuf_deq_pkt;
  logic                ibuf_flush;

  always_comb begin
    br_redir         = '0;
    br_redir.valid   = br_redir_valid_i;
    br_redir.mispred = br_redir_mispred_i;

    trap_flush              = '0;
    trap_flush.flush_valid  = trap_flush_valid_i;
    trap_flush.fencei_valid = fencei_inv_i;

    ifu_req_pred             = '0;
    ifu_req_pred.start_pc    = ifu_req_start_pc_i;
    ifu_req_pred.cfi_valid   = ifu_req_cfi_valid_i;
    ifu_req_pred.cfi_offset  = ifu_req_cfi_offset_i;
    ifu_req_pred.cfi_is_rvc  = ifu_req_cfi_is_rvc_i;
    ifu_req_pred.pred_taken  = ifu_req_pred_taken_i;
    ifu_req_pred.ras_top_val = ifu_req_ras_top_val_i;

    mem_rsp       = '0;
    mem_rsp.valid = mem_rsp_valid_i;
    mem_rsp.rdata = mem_rsp_rdata_i;
    mem_rsp.rlast = mem_rsp_rlast_i;
    mem_rsp.err   = mem_rsp_err_i;
  end

  // External flush clears IBuffer; F2 self-redirect does NOT clear IBuffer
  assign ibuf_flush = (br_redir_valid_i && br_redir_mispred_i) || trap_flush_valid_i;

  logic [1:0][31:0] ic_mbist_rdata_unused;

  core_icache u_icache (
    .clk_i             (clk_i),
    .rst_ni            (rst_ni),
    .kill_i            (ic_kill),
    .fencei_inv_i      (fencei_inv_i),
    .fencei_done_o     (fencei_done_o),
    .req_valid_i       (ic_req_valid),
    .req_ready_o       (ic_req_ready),
    .req_va_i          (ic_req_va),
    .req_pa_i          (ic_req_pa),
    .req_uncached_i    (ic_req_uncached),
    .rsp_valid_o       (ic_rsp_valid),
    .rsp_data64_o      (ic_rsp_data64),
    .rsp_word1_valid_o (ic_rsp_word1_valid),
    .rsp_err_o         (ic_rsp_err),
    .mem_req_o         (mem_req),
    .mem_req_ready_i   (mem_req_ready_i),
    .mem_rsp_i         (mem_rsp),
    .mem_rsp_ready_o   (mem_rsp_ready_o),
    .mbist_en_i        (1'b0),
    .mbist_csb0_i      (1'b1),
    .mbist_web0_i      (1'b1),
    .mbist_wmask0_i    (4'b0),
    .mbist_addr0_i     (9'b0),
    .mbist_din0_i      (32'b0),
    .mbist_csb1_i      (1'b1),
    .mbist_addr1_i     (9'b0),
    .mbist_rd_p1_i     (1'b0),
    .mbist_rdata_o     (ic_mbist_rdata_unused)
  );

  core_ifu #(
    .ENABLE_RVC (ENABLE_RVC)
  ) u_ifu (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .br_redir_i              (br_redir),
    .trap_flush_i            (trap_flush),
    .ifu_req_valid_i         (ifu_req_valid_i),
    .ifu_req_ready_o         (ifu_req_ready_o),
    .ifu_req_ftq_idx_i       (ifu_req_ftq_idx_i),
    .ifu_req_pred_i          (ifu_req_pred),
    .ifu_redir_valid_o       (ifu_redir_valid_o),
    .ifu_redir_pc_o          (ifu_redir_pc_o),
    .ifu_redir_ftq_idx_o     (ifu_redir_ftq_idx_o),
    .ifu_redir_cfi_off_o     (ifu_redir_cfi_off_o),
    .ifu_redir_is_rvc_o      (ifu_redir_is_rvc_o),
    .ifu_redir_cfi_type_o    (ifu_redir_cfi_type_o),
    .itlb_req_valid_o        (itlb_req_valid_o),
    .itlb_req_vaddr_o        (itlb_req_vaddr_o),
    .itlb_rsp_hit_i          (itlb_rsp_hit_i),
    .itlb_rsp_paddr_i        (itlb_rsp_paddr_i),
    .itlb_rsp_fault_i        (itlb_rsp_fault_i),
    .itlb_rsp_access_fault_i (itlb_rsp_access_fault_i),
    .itlb_ptw_busy_i         (itlb_ptw_busy_i),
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

  core_ibuf #(
    .DEPTH (CORE_IBUF_ENTRIES)
  ) u_ibuf (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .flush_i            (ibuf_flush),
    .enq_valid_i        (ibuf_enq_valid),
    .enq_pkt_i          (ibuf_enq_pkt),
    .enq_ready_o        (ibuf_enq_ready),
    .enq_can_accept_2_o (ibuf_enq_can_accept_2),
    .deq_valid_o        (ibuf_deq_valid_o),
    .deq_pkt_o          (ibuf_deq_pkt),
    .deq_ready_i        (ibuf_deq_ready_i),
    .count_o            (ibuf_count_o)
  );

  // Unpack bus request & IBuffer output packets
  assign mem_req_valid_o = mem_req.valid;
  assign mem_req_we_o    = mem_req.we;
  assign mem_req_burst_o = mem_req.burst;
  assign mem_req_addr_o  = mem_req.addr;

  assign deq0_inst_o        = ibuf_deq_pkt[0].inst;
  assign deq0_is_rvc_o      = ibuf_deq_pkt[0].is_rvc;
  assign deq0_ftq_idx_o     = ibuf_deq_pkt[0].ftq_idx;
  assign deq0_ftq_offset_o  = ibuf_deq_pkt[0].ftq_offset;
  assign deq0_is_ftq_end_o  = ibuf_deq_pkt[0].is_ftq_end;
  assign deq0_pred_taken_o  = ibuf_deq_pkt[0].pred_taken;
  assign deq0_exc_valid_o   = ibuf_deq_pkt[0].exc_valid;
  assign deq0_exc_code_o    = ibuf_deq_pkt[0].exc_code;
  assign deq0_exc_hi_half_o = ibuf_deq_pkt[0].exc_hi_half;

  assign deq1_inst_o        = ibuf_deq_pkt[1].inst;
  assign deq1_is_rvc_o      = ibuf_deq_pkt[1].is_rvc;
  assign deq1_ftq_idx_o     = ibuf_deq_pkt[1].ftq_idx;
  assign deq1_ftq_offset_o  = ibuf_deq_pkt[1].ftq_offset;
  assign deq1_is_ftq_end_o  = ibuf_deq_pkt[1].is_ftq_end;
  assign deq1_pred_taken_o  = ibuf_deq_pkt[1].pred_taken;
  assign deq1_exc_valid_o   = ibuf_deq_pkt[1].exc_valid;
  assign deq1_exc_code_o    = ibuf_deq_pkt[1].exc_code;
  assign deq1_exc_hi_half_o = ibuf_deq_pkt[1].exc_hi_half;

  assign obs_ic_req_valid_o       = ic_req_valid;
  assign obs_ic_req_ready_o       = ic_req_ready;
  assign obs_ic_req_uncached_o    = ic_req_uncached;
  assign obs_ic_rsp_valid_o       = ic_rsp_valid;
  assign obs_ic_rsp_word1_valid_o = ic_rsp_word1_valid;
  assign obs_ic_rsp_err_o         = ic_rsp_err;
  assign obs_ic_kill_o            = ic_kill;
  assign obs_ibuf_enq_valid_o     = ibuf_enq_valid;
  assign obs_ibuf_enq_ready_o     = ibuf_enq_ready;

  logic unused_wrap;
  assign unused_wrap = &{
    1'b0,
    ic_mbist_rdata_unused,
    ibuf_enq_can_accept_2,
    ibuf_deq_pkt[0].valid,
    ibuf_deq_pkt[1].valid,
    mem_req.wdata,
    mem_req.wstrb,
    mem_req.wlast
  };

endmodule
