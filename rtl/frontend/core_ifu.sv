// SPDX-License-Identifier: MIT
// CoreKernel-O2 Instruction Fetch Unit (IFU: F0 iTLB/I$ Launch -> F2 2-Wide RVC Aligner & Predecode)
//
// Microarchitecture:
//   - Consumes decoupled fetch blocks from core_ftq (ifu_req_valid_i / ifu_req_ready_o / bpu_pred_t).
//   - Flat combinational iTLB lookup interface (holds F0 on miss until hit/fault; aborts cleanly on flush).
//   - Drives core_icache with credit-based flow control (resp_q + ic_meta_q <= 4) ensuring 1.0 fetch/cyc
//     streaming throughput and zero OpenRAM dout capture hazards under IBuffer backpressure.
//   - Uncached BootROM (PA[31]==0): transparently issues 1 or 2 single-word (burst=0) reads to match
//     the universal dual-word 32B-line-capped FTQ block geometry.
//   - F2 2-Wide RVC/RV32 Aligner (ENABLE_RVC parameterized):
//     * Handles all 4 halfword alignments (pc[2:1] = 00/01/10/11) and any 16/32 combination
//       (32+32, 32+16, 16+32, 16+16) emitting up to 2 if_ibuf_pkt_t packets/cycle into core_ibuf.
//     * Cross-line / Cross-block / Cross-page 32-bit RVC boundary via cross_line_buf (xbuf):
//       - Sequential straddle splices with next FTQ block's first halfword; if upper half faults
//         (e.g. 4 KiB page fault), emits exc_valid=1 with exc_hi_half=1 (mtval = pc + 2).
//       - Taken straddle (pred_taken=1 on straddling 32b insn) triggers an internal hi-half
//         micro-fetch at pc+2 without disturbing the already-queued target FTQ block.
//     * F2 Predecode Self-Redirect: detects cold-miss unconditional JAL / C.J / C.JAL when BPU
//       did not predict taken, emitting the jump into core_ibuf with pred_taken=1, is_ftq_end=1
//       and asserting ifu_redir_valid_o / ifu_redir_pc_o / ifu_redir_ftq_idx_o immediately.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_mem_defs.svh"

module core_ifu #(
  parameter bit ENABLE_RVC = 1'b1
) (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  // Global Redirect & Commit Flush (from Backend EX0 BRU & ROB Commit)
  input  br_redir_t             br_redir_i,
  input  trap_flush_t           trap_flush_i,

  // FTQ -> IFU Fetch Block Handshake
  input  logic                  ifu_req_valid_i,
  output logic                  ifu_req_ready_o,
  input  logic [CORE_FTQ_W-1:0] ifu_req_ftq_idx_i,
  input  ftq_ifu_req_t          ifu_req_pred_i,

  // F2 Predecode Self-Redirect -> BPU/FTQ (matches core_ftq ifu_redir_* directly!)
  output logic                  ifu_redir_valid_o,
  output logic [31:0]           ifu_redir_pc_o,
  output logic [CORE_FTQ_W-1:0] ifu_redir_ftq_idx_o,
  output logic [1:0]            ifu_redir_cfi_off_o,
  output logic                  ifu_redir_is_rvc_o,
  output logic [2:0]            ifu_redir_cfi_type_o,

  // Flat Combinational iTLB Query Interface (to core_tlb)
  output logic                  itlb_req_valid_o,
  output logic [31:0]           itlb_req_vaddr_o,
  input  logic                  itlb_rsp_hit_i,
  input  logic [31:0]           itlb_rsp_paddr_i,
  input  logic                  itlb_rsp_fault_i,
  input  logic                  itlb_rsp_access_fault_i,
  input  logic                  itlb_ptw_busy_i,

  // I-Cache Interface (to core_icache)
  output logic                  ic_kill_o,
  output logic                  ic_req_valid_o,
  input  logic                  ic_req_ready_i,
  output logic [31:0]           ic_req_va_o,
  output logic [31:0]           ic_req_pa_o,
  output logic                  ic_req_uncached_o,
  input  logic                  ic_rsp_valid_i,
  input  logic [63:0]           ic_rsp_data64_i,
  input  logic                  ic_rsp_word1_valid_i,
  input  logic                  ic_rsp_err_i,

  // IFU -> IBuffer 2-Wide Push Interface (to core_ibuf)
  output logic [1:0]            ibuf_enq_valid_o,
  output if_ibuf_pkt_t [1:0]    ibuf_enq_pkt_o,
  input  logic [1:0]            ibuf_enq_ready_i
);

  // --------------------------------------------------------------------------
  // Internal Packed Queue Entry Types
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [CORE_FTQ_W-1:0] ftq_idx;
    logic [30:0]           start_pc;    // VA[31:1]
    logic                  cfi_valid;
    logic [1:0]            cfi_offset;
    logic                  pred_taken;
    logic [30:0]           ras_top_val; // Pre-block RAS top for F2 cold-RET redirect
    logic                  ras_top_nz;  // Registered (ras_top_val != 0) precomputed at F0
    logic                  is_hi_fetch; // Internal micro-fetch for taken straddling 32b insn
    logic                  is_unc_w0;   // Word 0 of 2-word uncached BootROM fetch
    logic                  is_unc_w1;   // Word 1 of 2-word uncached BootROM fetch
  } ic_meta_t;

  typedef struct packed {
    logic [63:0]           data64;
    logic                  word1_valid;
    logic                  exc_valid;
    logic                  exc_is_pf;   // 1 = EXC_INSN_PAGE_FAULT, 0 = EXC_INSN_ACCESS_FAULT
    logic                  w1_err;      // Bus error specifically on word 1 of 2-word uncached fetch
    logic [CORE_FTQ_W-1:0] ftq_idx;
    logic [30:0]           start_pc;    // VA[31:1]
    logic                  cfi_valid;
    logic [1:0]            cfi_offset;
    logic                  pred_taken;
    logic [30:0]           ras_top_val;
    logic                  ras_top_nz;
  } f2_resp_t;

  // --------------------------------------------------------------------------
  // Helper Immediate Decoders (signed 20-bit halfword offsets -> inlined 20b + carry-select!)
  // --------------------------------------------------------------------------
  // Input: inst[31:12] -> J-type signed 20-bit halfword offset (bits [20:1]; [31:21] = sign)
  function automatic logic [19:0] decode_jal_imm_lo20(input logic [19:0] j);
    begin
      decode_jal_imm_lo20 = {j[19], j[7:0], j[8], j[18:9]};
    end
  endfunction

  // Input: h[12:2] -> CJ-type signed 20-bit halfword offset (bits [20:1]; [31:21] = sign)
  function automatic logic [19:0] decode_cj_imm_lo20(input logic [10:0] c);
    begin
      decode_cj_imm_lo20 = {{10{c[10]}}, c[6], c[8:7], c[4], c[5], c[0], c[9], c[3:1]};
    end
  endfunction

  // Architectural CFI predecode helper (detects BPU phantom predictions on VA reuse / SMC)
  function automatic logic is_cfi_insn(input logic is_rvc, input logic [15:0] inst_lo);
    logic [6:0] op7;
    logic [1:0] cop;
    logic [2:0] cf3;
    begin
      op7 = inst_lo[6:0];
      cop = inst_lo[1:0];
      cf3 = inst_lo[15:13];
      if (!is_rvc) begin
        is_cfi_insn = ((op7 == 7'b1100011) && (inst_lo[14:13] != 2'b01)) ||
                      (op7 == 7'b1101111) ||
                      ((op7 == 7'b1100111) && (inst_lo[14:12] == 3'b000));
      end else begin
        is_cfi_insn = ((cop == 2'b01) && ((cf3 == 3'b001) || (cf3 == 3'b101) ||
                                          (cf3 == 3'b110) || (cf3 == 3'b111))) ||
                      ((cop == 2'b10) && (cf3 == 3'b100) && (inst_lo[6:2] == 5'd0) && (inst_lo[11:7] != 5'd0));
      end
    end
  endfunction

  // --------------------------------------------------------------------------
  // Registers: In-Flight I$ Metadata Queue, F2 Response Queue, Uncached & XBuf
  // --------------------------------------------------------------------------
  // 4-entry in-flight metadata FIFO tracking requests inside core_icache
  ic_meta_t              ic_meta_q [0:3];
  logic [2:0]            ic_meta_wr_q;
  logic [2:0]            ic_meta_rd_q;

  // 4-entry F2 response FIFO (with 0-cycle bypass when empty)
  f2_resp_t              resp_q [0:3];
  logic [2:0]            resp_wr_q;
  logic [2:0]            resp_rd_q;
  logic [1:0]            f2_hw_off_q;
  logic                  f0_has_space_q;

  // Uncached 2-word BootROM assembly state (word-aligned [31:2])
  logic                  unc_active_q;
  logic                  unc_w1_pend_q;
  logic [29:0]           unc_va_w1_q;
  logic [29:0]           unc_pa_w1_q;
  logic [31:0]           unc_w0_data_q;
  ic_meta_t              unc_meta_q;

  // Cross-line / Cross-block / Cross-page 32-bit RVC buffer (xbuf; halfword-aligned [31:1])
  logic                  xbuf_valid_q;
  logic [15:0]           xbuf_lo16_q;
  logic [CORE_FTQ_W-1:0] xbuf_ftq_idx_q;
  logic [1:0]            xbuf_ftq_off_q;
  logic [30:0]           xbuf_pc_q;
  logic [30:0]           xbuf_hi_pc_q;
  logic                  xbuf_pred_taken_q;
  logic                  xbuf_need_fetch_q;
  logic                  xbuf_hi_issued_q;
  logic                  xbuf_hi_ready_q;
  logic                  f0_do_hi_fetch_q;
  logic [15:0]           xbuf_hi16_q;
  logic                  xbuf_hi_err_q;
  logic                  xbuf_hi_is_pf_q;

  // --------------------------------------------------------------------------
  // Global Flush & Unused Input Signal Hygiene
  // --------------------------------------------------------------------------
  logic                  ext_flush;
  logic                  ifu_flush_local;
  logic                  f2_self_redir;
  logic                  f2_redir_sel_i1;
  logic                  f2_redir_is_ret;
  logic [19:0]           f2_redir0_base_lo;
  logic [19:0]           f2_redir0_off_lo;
  logic [19:0]           f2_redir1_base_lo;
  logic [19:0]           f2_redir1_off_lo;
  logic [30:0]           f2_redir0_sum_hw;
  logic [30:0]           f2_redir1_sum_hw;
  logic [30:0]           f2_self_redir_pc_hw;
`ifndef SYNTHESIS
  logic [30:0]           f2_redir0_base_dbg;
  logic [30:0]           f2_redir1_base_dbg;
`endif
  logic [CORE_FTQ_W-1:0] f2_self_redir_ftq_idx;
  logic [1:0]            f2_self_redir_cfi_off;
  logic                  f2_self_redir_is_rvc;
  logic [2:0]            f2_self_redir_cfi_type;

  // 1-Cycle Registered F2 Predecode Redirect Outputs (0.0ns FFs into u_ftq, u_bpu & u_icache!)
  // Only ifu_redir_valid_q needs async reset; 41-bit payload maps to compact dfxtp!
  logic                  ifu_redir_valid_q;
  logic [30:0]           ifu_redir_pc_q;
  logic [CORE_FTQ_W-1:0] ifu_redir_ftq_idx_q;
  logic [1:0]            ifu_redir_cfi_off_q;
  logic                  ifu_redir_is_rvc_q;
  logic [2:0]            ifu_redir_cfi_type_q;

  assign ext_flush       = (br_redir_i.valid && br_redir_i.mispred) || trap_flush_i.flush_valid;
  assign ifu_flush_local = ext_flush || f2_self_redir || ifu_redir_valid_q;
  // Decouple ic_kill_o from combinational f2_self_redir (breaks u_icache -> u_ifu -> u_icache loop!)
  assign ic_kill_o       = ext_flush || ifu_redir_valid_q;

  assign ifu_redir_valid_o    = ifu_redir_valid_q;
  assign ifu_redir_pc_o       = {ifu_redir_pc_q, 1'b0};
  assign ifu_redir_ftq_idx_o  = ifu_redir_ftq_idx_q;
  assign ifu_redir_cfi_off_o  = ifu_redir_cfi_off_q;
  assign ifu_redir_is_rvc_o   = ifu_redir_is_rvc_q;
  assign ifu_redir_cfi_type_o = ifu_redir_cfi_type_q;

  // 5-level Kogge-Stone 20-bit parallel-prefix adder (returns {cout, sum[19:0]}):
  // Inlined inside core_ifu (zero blackbox boundary, ~0.75ns vs ~2.3ns 20b ripple!)
  function automatic logic [20:0] add20_ks(
    input logic [19:0] a,
    input logic [19:0] b
  );
    logic [19:0] p0, g0, p1, g1, p2, g2, p3, g3, g4, g5;
    logic [19:16] p4;
    logic [19:0] c;
    p0 = a ^ b;
    g0 = a & b;
    p1[0] = p0[0]; g1[0] = g0[0];
    for (int i = 1; i < 20; i = i + 1) begin
      g1[i] = g0[i] | (p0[i] & g0[i-1]);
      p1[i] = p0[i] & p0[i-1];
    end
    for (int i = 0; i < 2; i = i + 1) begin
      p2[i] = p1[i]; g2[i] = g1[i];
    end
    for (int i = 2; i < 20; i = i + 1) begin
      g2[i] = g1[i] | (p1[i] & g1[i-2]);
      p2[i] = p1[i] & p1[i-2];
    end
    for (int i = 0; i < 4; i = i + 1) begin
      p3[i] = p2[i]; g3[i] = g2[i];
    end
    for (int i = 4; i < 20; i = i + 1) begin
      g3[i] = g2[i] | (p2[i] & g2[i-4]);
      p3[i] = p2[i] & p2[i-4];
    end
    for (int i = 0; i < 8; i = i + 1) begin
      g4[i] = g3[i];
    end
    for (int i = 8; i < 20; i = i + 1) begin
      g4[i] = g3[i] | (p3[i] & g3[i-8]);
    end
    for (int i = 16; i < 20; i = i + 1) begin
      p4[i] = p3[i] & p3[i-8];
    end
    for (int i = 0; i < 16; i = i + 1) begin
      g5[i] = g4[i];
    end
    for (int i = 16; i < 20; i = i + 1) begin
      g5[i] = g4[i] | (p4[i] & g4[i-16]);
    end
    c = {g5[18:0], 1'b0};
    add20_ks = {g5[19], (p0 ^ c)};
  endfunction

  // Exact inlined 20-bit Kogge-Stone adder + carry-select upper 11 bits [30:20] (xbuf/i0 vs i1):
  // All JAL/C.J/C.JAL/phantom offsets fit in signed 20-bit halfword range (off[30:19] == sign),
  // eliminating blackbox 31-bit prefix adders & 12-pin unbuffered sign-extension fanout!
  logic [10:0] f2_hi_base;
  logic [10:0] f2_hi_inc;
  logic [10:0] f2_hi_dec;
  logic [10:0] xbuf_hi_base;
  logic [10:0] xbuf_hi_inc;
  logic [10:0] xbuf_hi_dec;
  logic [10:0] f2_r0_hi_base;
  logic [10:0] f2_r0_hi_inc;
  logic [10:0] f2_r0_hi_dec;
  logic        f2_r0_c20;
  logic [19:0] f2_r0_sum_lo;
  logic [10:0] f2_r0_sum_hi;
  logic        f2_r1_c20;
  logic [19:0] f2_r1_sum_lo;
  logic [10:0] f2_r1_sum_hi;

  assign xbuf_hi_base  = xbuf_pc_q[30:20];
  assign xbuf_hi_inc   = xbuf_hi_base + 11'd1;
  assign xbuf_hi_dec   = xbuf_hi_base - 11'd1;
  assign f2_r0_hi_base = xbuf_valid_q ? xbuf_hi_base : f2_hi_base;
  assign f2_r0_hi_inc  = xbuf_valid_q ? xbuf_hi_inc  : f2_hi_inc;
  assign f2_r0_hi_dec  = xbuf_valid_q ? xbuf_hi_dec  : f2_hi_dec;

  assign {f2_r0_c20, f2_r0_sum_lo} = add20_ks(f2_redir0_base_lo, f2_redir0_off_lo);
  assign f2_r0_sum_hi  = (!f2_redir0_off_lo[19] &&  f2_r0_c20) ? f2_r0_hi_inc :
                         (( f2_redir0_off_lo[19] && !f2_r0_c20) ? f2_r0_hi_dec : f2_r0_hi_base);
  assign f2_redir0_sum_hw = {f2_r0_sum_hi, f2_r0_sum_lo};

  assign {f2_r1_c20, f2_r1_sum_lo} = add20_ks(f2_redir1_base_lo, f2_redir1_off_lo);
  assign f2_r1_sum_hi  = (!f2_redir1_off_lo[19] &&  f2_r1_c20) ? f2_hi_inc :
                         (( f2_redir1_off_lo[19] && !f2_r1_c20) ? f2_hi_dec : f2_hi_base);
  assign f2_redir1_sum_hw = {f2_r1_sum_hi, f2_r1_sum_lo};

  assign f2_self_redir_pc_hw = f2_redir_is_ret
                               ? f2_entry.ras_top_val
                               : (f2_redir_sel_i1 ? f2_redir1_sum_hw : f2_redir0_sum_hw);

  logic unused_inputs;
  assign unused_inputs = &{
    1'b0,
    itlb_ptw_busy_i,
    br_redir_i.chkpt_id, br_redir_i.chkpt_mask, br_redir_i.rob_idx,
    br_redir_i.ftq_idx, br_redir_i.ftq_offset, br_redir_i.is_rvc,
    br_redir_i.cfi_type, br_redir_i.actual_taken, br_redir_i.target_pc,
    trap_flush_i.flush_pc, trap_flush_i.sfence_valid, trap_flush_i.sfence_scope,
    trap_flush_i.sfence_asid, trap_flush_i.sfence_vaddr, trap_flush_i.fencei_valid
  };

  // --------------------------------------------------------------------------
  // Queue Occupancy & Incoming I-Cache Response Classification
  // --------------------------------------------------------------------------
  logic [2:0] ic_inflight_cnt;
  logic [2:0] resp_cnt;
  logic       resp_empty;
  logic       f0_has_space;
  ic_meta_t   ic_meta_head;

  assign ic_inflight_cnt = ic_meta_wr_q - ic_meta_rd_q;
  assign resp_cnt        = resp_wr_q - resp_rd_q;
  assign resp_empty      = (resp_cnt == 3'd0);
  assign f0_has_space    = ({1'b0, resp_cnt} + {1'b0, ic_inflight_cnt} < 4'd4);
  assign ic_meta_head    = ic_meta_q[ic_meta_rd_q[1:0]];

  // Classify incoming ic_rsp_valid_i (strictly gated by !ifu_redir_valid_q to drop 1-cyc stale rsp)
  logic     ic_rsp_is_hi;
  logic     ic_rsp_is_unc_w0_ok;
  logic     ic_rsp_to_f2;
  f2_resp_t ic_rsp_entry;

  always_comb begin
    ic_rsp_is_hi        = ic_rsp_valid_i && !ifu_redir_valid_q && ic_meta_head.is_hi_fetch;
    ic_rsp_is_unc_w0_ok = ic_rsp_valid_i && !ifu_redir_valid_q && ic_meta_head.is_unc_w0 && !ic_rsp_err_i;
    ic_rsp_to_f2        = ic_rsp_valid_i && !ifu_redir_valid_q && !ic_rsp_is_hi && !ic_rsp_is_unc_w0_ok;

    ic_rsp_entry             = '0;
    ic_rsp_entry.ftq_idx     = ic_meta_head.ftq_idx;
    ic_rsp_entry.start_pc    = ic_meta_head.start_pc;
    ic_rsp_entry.cfi_valid   = ic_meta_head.cfi_valid;
    ic_rsp_entry.cfi_offset  = ic_meta_head.cfi_offset;
    ic_rsp_entry.pred_taken  = ic_meta_head.pred_taken;
    ic_rsp_entry.ras_top_val = ic_meta_head.ras_top_val;
    ic_rsp_entry.ras_top_nz  = ic_meta_head.ras_top_nz;

    if (ic_meta_head.is_unc_w1) begin
      ic_rsp_entry.data64      = {ic_rsp_data64_i[31:0], unc_w0_data_q};
      ic_rsp_entry.word1_valid = !ic_rsp_err_i;
      ic_rsp_entry.exc_valid   = 1'b0;
      ic_rsp_entry.exc_is_pf   = 1'b0;
      ic_rsp_entry.w1_err      = ic_rsp_err_i;
    end else if (ic_meta_head.is_unc_w0) begin
      // Only reaches here if word 0 itself errored
      ic_rsp_entry.data64      = 64'd0;
      ic_rsp_entry.word1_valid = 1'b0;
      ic_rsp_entry.exc_valid   = 1'b1;
      ic_rsp_entry.exc_is_pf   = 1'b0;
      ic_rsp_entry.w1_err      = 1'b0;
    end else begin
      ic_rsp_entry.data64      = ic_rsp_data64_i;
      ic_rsp_entry.word1_valid = ic_rsp_word1_valid_i;
      ic_rsp_entry.exc_valid   = ic_rsp_err_i;
      ic_rsp_entry.exc_is_pf   = 1'b0;
      ic_rsp_entry.w1_err      = 1'b0;
    end
  end

  // --------------------------------------------------------------------------
  // F2 Stage: 2-Wide RVC/32b Instruction Extraction, Cross-Line Splice & Predecode
  // (Purely depends on registered resp_q, registered xbuf, registered ic_rsp_*,
  //  registered ibuf_enq_ready_i, and ext_flush -> STRICT ACYCLIC DAG!)
  // --------------------------------------------------------------------------
  logic         f2_from_bypass;
  logic         f2_valid;
  f2_resp_t     f2_entry;

  logic         f2_block_done;
  logic [1:0]   f2_next_hw_off;
  logic         f2_set_xbuf;
  logic [15:0]  f2_xbuf_lo16;
  logic [CORE_FTQ_W-1:0] f2_xbuf_ftq_idx;
  logic [1:0]   f2_xbuf_ftq_off;
  logic [30:0]  f2_xbuf_pc_hw;
  logic         f2_xbuf_pred_taken;
  logic         f2_clear_xbuf;
  logic         f2_xbuf_trigger_fetch;

  assign f2_from_bypass = resp_empty;
  assign f2_valid       = resp_empty ? ic_rsp_to_f2 : 1'b1;
  assign f2_entry       = resp_empty ? ic_rsp_entry : resp_q[resp_rd_q[1:0]];
  assign f2_hi_base     = f2_entry.start_pc[30:20];
  assign f2_hi_inc      = f2_hi_base + 11'd1;
  assign f2_hi_dec      = f2_hi_base - 11'd1;

  always_comb begin
    // Local working variables
    logic [15:0] s_hw [0:3];
    logic [3:0]  hw_is_rvc;
    logic [3:0]  hw_is_cfi;
    logic [3:0]  hw_is_jal32;
    logic [3:0]  hw_is_cjal;
    logic [3:0]  hw_is_cj;
    logic [3:0]  hw_is_ret;
    logic [2:0]  w0_hw_cnt;
    logic [2:0]  raw_hw_cnt;
    logic [2:0]  off0;
    logic [2:0]  rem0;
    logic [15:0] i0_h0;
    logic [15:0] i0_h1;
    logic        i0_is_rvc;
    logic [2:0]  i0_len;
    logic        i0_straddle;
    logic [31:0] i0_inst;
    logic [30:0] i0_pc_hw;
    logic        i0_bpu_taken;
    logic        i0_is_jal32;
    logic        i0_is_cj;
    logic        i0_is_cjal;
    logic        i0_f2_redir;
    logic [19:0] i0_redir_off_lo;
    logic [2:0]  i0_redir_type;
    logic        i0_taken;
    logic        i0_stop;
    logic [2:0]  off1;
    logic [2:0]  rem1;
    logic        i0_is_last;

    logic [15:0] i1_h0;
    logic [15:0] i1_h1;
    logic        i1_is_rvc;
    logic [2:0]  i1_len;
    logic        i1_straddle;
    logic [31:0] i1_inst;
    logic [30:0] i1_pc_hw;
    logic        i1_bpu_taken;
    logic        i1_is_jal32;
    logic        i1_is_cj;
    logic        i1_is_cjal;
    logic        i0_is_cfi, i0_cold_jal, i0_cold_ret;
    logic        i0_end_phantom, i0_skip_phantom, i0_phantom;
    logic        i1_is_cfi, i1_cold_jal, i1_cold_ret;
    logic        i1_end_phantom, i1_phantom;
    logic        i1_f2_redir;
    logic [19:0] i1_redir_off_lo;
    logic [2:0]  i1_redir_type;
    logic        i1_taken;
    logic        i1_stop;
    logic [2:0]  off2;
    logic [2:0]  rem2;
    logic        i1_is_last;

    logic [15:0] xbuf_hi16_sel;
    logic [31:0] xbuf_inst32;
    logic        xbuf_is_jal32;
    logic [19:0] xbuf_jal_off_lo;
    logic [2:0]  xbuf_jal_type;
    logic        xbuf_a_cold_jal;
    logic        xbuf_a_phantom;
    logic        i0_w1_hi_fault;
    logic        i1_w1_fault_block;

    // Defaults
    ibuf_enq_valid_o       = 2'b00;
    ibuf_enq_pkt_o[0]      = '0;
    ibuf_enq_pkt_o[1]      = '0;
    f2_self_redir          = 1'b0;
    f2_redir_sel_i1        = 1'b0;
    f2_redir_is_ret        = 1'b0;
    f2_self_redir_ftq_idx  = {CORE_FTQ_W{1'b0}};
    f2_self_redir_cfi_off  = 2'd0;
    f2_self_redir_is_rvc   = 1'b0;
    f2_self_redir_cfi_type = CFI_NONE;

    f2_block_done         = 1'b0;
    f2_next_hw_off        = f2_hw_off_q;
    f2_set_xbuf           = 1'b0;
    f2_xbuf_lo16          = 16'd0;
    f2_xbuf_ftq_idx       = {CORE_FTQ_W{1'b0}};
    f2_xbuf_ftq_off       = 2'd0;
    f2_xbuf_pc_hw         = 31'd0;
    f2_xbuf_pred_taken    = 1'b0;
    f2_clear_xbuf         = 1'b0;
    f2_xbuf_trigger_fetch = 1'b0;

    // Shift raw 64-bit window by start_pc[0] (VA[1]) so s_hw[0] is at entry_va
    if (!f2_entry.start_pc[0]) begin
      s_hw[0]    = f2_entry.data64[15:0];
      s_hw[1]    = f2_entry.data64[31:16];
      s_hw[2]    = f2_entry.data64[47:32];
      s_hw[3]    = f2_entry.data64[63:48];
      w0_hw_cnt  = 3'd2;
      raw_hw_cnt = f2_entry.word1_valid ? 3'd4 : 3'd2;
    end else begin
      s_hw[0]    = f2_entry.data64[31:16];
      s_hw[1]    = f2_entry.data64[47:32];
      s_hw[2]    = f2_entry.data64[63:48];
      s_hw[3]    = 16'd0;
      w0_hw_cnt  = 3'd1;
      raw_hw_cnt = f2_entry.word1_valid ? 3'd3 : 3'd1;
    end

    // Parallel 4-halfword predecode across all 4 shifted halfwords (hides i1 CFI/RET decode off critical path!)
    for (int k = 0; k < 4; k = k + 1) begin
      logic        k_rvc;
      logic        k_cret;
      logic        k_ret32;
      logic [15:0] k_h0;
      logic [15:0] k_h1;
      k_h0           = s_hw[k];
      k_h1           = (k < 3) ? s_hw[k+1] : 16'd0;
      k_rvc          = ENABLE_RVC && (k_h0[1:0] != 2'b11);
      hw_is_rvc[k]   = k_rvc;
      hw_is_cfi[k]   = is_cfi_insn(k_rvc, k_h0);
      hw_is_jal32[k] = !k_rvc && (k_h0[6:0] == 7'b1101111);
      hw_is_cjal[k]  =  k_rvc && (k_h0[1:0] == 2'b01) && (k_h0[15:13] == 3'b001);
      hw_is_cj[k]    =  k_rvc && (k_h0[1:0] == 2'b01) && (k_h0[15:13] == 3'b101);
      k_cret         =  k_rvc && (k_h0[1:0] == 2'b10) && (k_h0[15:12] == 4'b1000) &&
                       (k_h0[6:2] == 5'd0) && ((k_h0[11:7] == 5'd1) || (k_h0[11:7] == 5'd5));
      k_ret32        = (k < 3) && !k_rvc && (k_h0[6:0] == 7'b1100111) && (k_h0[14:12] == 3'b000) &&
                       (k_h0[11:7] != 5'd1) && (k_h0[11:7] != 5'd5) &&
                       (({k_h1[3:0], k_h0[15]} == 5'd1) || ({k_h1[3:0], k_h0[15]} == 5'd5)) &&
                       (k_h1[15:4] == 12'd0);
      hw_is_ret[k]   = k_cret || k_ret32;
    end

    off0 = {1'b0, f2_hw_off_q};
    rem0 = (raw_hw_cnt > off0) ? (raw_hw_cnt - off0) : 3'd0;

    case (f2_hw_off_q)
      2'd0: begin i0_h0 = s_hw[0]; i0_h1 = s_hw[1]; end
      2'd1: begin i0_h0 = s_hw[1]; i0_h1 = s_hw[2]; end
      2'd2: begin i0_h0 = s_hw[2]; i0_h1 = s_hw[3]; end
      default: begin i0_h0 = s_hw[3]; i0_h1 = 16'd0; end
    endcase

    i0_is_rvc      = hw_is_rvc[f2_hw_off_q];
    i0_len         = i0_is_rvc ? 3'd1 : 3'd2;
    i0_straddle    = !i0_is_rvc && (rem0 == 3'd1);
    i0_inst        = i0_is_rvc ? {16'd0, i0_h0} : {i0_h1, i0_h0};
    // 4-bit intra-line PC add (FTQ block never crosses 32B cache line -> zero carry into [30:4]!)
    i0_pc_hw       = {f2_entry.start_pc[30:4], f2_entry.start_pc[3:0] + {2'b00, f2_hw_off_q}};
    i0_bpu_taken   = f2_entry.cfi_valid && f2_entry.pred_taken && (f2_entry.cfi_offset == f2_hw_off_q);
    i0_is_cfi      = hw_is_cfi[f2_hw_off_q];
    i0_is_jal32    = hw_is_jal32[f2_hw_off_q];
    i0_is_cjal     = hw_is_cjal[f2_hw_off_q];
    i0_is_cj       = hw_is_cj[f2_hw_off_q];
    i0_cold_jal    = (i0_is_jal32 || i0_is_cj || i0_is_cjal) && !i0_bpu_taken;
    i0_cold_ret    = hw_is_ret[f2_hw_off_q] && !i0_bpu_taken && f2_entry.ras_top_nz;
    off1           = off0 + i0_len;
    rem1           = (raw_hw_cnt > off1) ? (raw_hw_cnt - off1) : 3'd0;
    i0_stop        = !i0_is_rvc && f2_entry.cfi_valid && f2_entry.pred_taken &&
                     ({1'b0, f2_entry.cfi_offset} == (off0 + 3'd1));
    i0_end_phantom  = (rem1 == 3'd0) && !f2_entry.w1_err && f2_entry.cfi_valid && f2_entry.pred_taken &&
                      ({1'b0, f2_entry.cfi_offset} >= off1);
    i0_skip_phantom = f2_entry.cfi_valid && f2_entry.pred_taken && (f2_entry.cfi_offset < f2_hw_off_q);
    i0_phantom      = !i0_cold_jal && !i0_cold_ret &&
                      ((i0_bpu_taken && !i0_is_cfi) || i0_stop || i0_end_phantom || i0_skip_phantom);
    i0_f2_redir     = i0_cold_jal || i0_cold_ret || i0_phantom;
    i0_redir_off_lo = i0_cold_jal
                      ? (i0_is_rvc ? decode_cj_imm_lo20(i0_h0[12:2]) : decode_jal_imm_lo20(i0_inst[31:12]))
                      : (i0_is_rvc ? 20'd1 : 20'd2);
    i0_redir_type   = i0_cold_jal
                      ? ((i0_is_cjal || (i0_is_jal32 && ((i0_h0[11:7] == 5'd1) || (i0_h0[11:7] == 5'd5))))
                         ? CFI_CALL : CFI_JAL)
                      : (i0_cold_ret ? CFI_RET : CFI_NONE);
    i0_taken        = i0_cold_jal || i0_cold_ret || (i0_bpu_taken && i0_is_cfi);
    i0_is_last      = i0_taken || i0_phantom || ((rem1 == 3'd0) && !f2_entry.w1_err);

    case (off1[1:0])
      2'd0: begin i1_h0 = s_hw[0]; i1_h1 = s_hw[1]; end
      2'd1: begin i1_h0 = s_hw[1]; i1_h1 = s_hw[2]; end
      2'd2: begin i1_h0 = s_hw[2]; i1_h1 = s_hw[3]; end
      default: begin i1_h0 = s_hw[3]; i1_h1 = 16'd0; end
    endcase

    i1_is_rvc      = hw_is_rvc[off1[1:0]];
    i1_len         = i1_is_rvc ? 3'd1 : 3'd2;
    i1_straddle    = !i1_is_rvc && (rem1 == 3'd1);
    i1_inst        = i1_is_rvc ? {16'd0, i1_h0} : {i1_h1, i1_h0};
    i1_pc_hw       = {f2_entry.start_pc[30:4], f2_entry.start_pc[3:0] + {2'b00, off1[1:0]}};
    i1_bpu_taken   = f2_entry.cfi_valid && f2_entry.pred_taken && (f2_entry.cfi_offset == off1[1:0]);
    i1_is_cfi      = hw_is_cfi[off1[1:0]];
    i1_is_jal32    = hw_is_jal32[off1[1:0]];
    i1_is_cjal     = hw_is_cjal[off1[1:0]];
    i1_is_cj       = hw_is_cj[off1[1:0]];
    i1_cold_jal    = (i1_is_jal32 || i1_is_cj || i1_is_cjal) && !i1_bpu_taken;
    i1_cold_ret    = hw_is_ret[off1[1:0]] && !i1_bpu_taken && f2_entry.ras_top_nz;
    off2           = off1 + i1_len;
    rem2           = (raw_hw_cnt > off2) ? (raw_hw_cnt - off2) : 3'd0;
    i1_stop        = !i1_is_rvc && f2_entry.cfi_valid && f2_entry.pred_taken &&
                     ({1'b0, f2_entry.cfi_offset} == (off1 + 3'd1));
    i1_end_phantom = (rem2 == 3'd0) && !f2_entry.w1_err && f2_entry.cfi_valid && f2_entry.pred_taken &&
                     ({1'b0, f2_entry.cfi_offset} >= off2);
    i1_phantom     = !i1_cold_jal && !i1_cold_ret && ((i1_bpu_taken && !i1_is_cfi) || i1_stop || i1_end_phantom);
    i1_f2_redir    = i1_cold_jal || i1_cold_ret || i1_phantom;
    i1_redir_off_lo = i1_cold_jal
                      ? (i1_is_rvc ? decode_cj_imm_lo20(i1_h0[12:2]) : decode_jal_imm_lo20(i1_inst[31:12]))
                      : (i1_is_rvc ? 20'd1 : 20'd2);
    i1_redir_type  = i1_cold_jal
                     ? ((i1_is_cjal || (i1_is_jal32 && ((i1_h0[11:7] == 5'd1) || (i1_h0[11:7] == 5'd5))))
                        ? CFI_CALL : CFI_JAL)
                     : (i1_cold_ret ? CFI_RET : CFI_NONE);
    i1_taken       = i1_cold_jal || i1_cold_ret || (i1_bpu_taken && i1_is_cfi);
    i1_is_last     = i1_taken || i1_phantom || ((rem2 == 3'd0) && !f2_entry.w1_err);

    i0_w1_hi_fault    = f2_entry.w1_err && (rem0 == 3'd1) && !i0_is_rvc;
    i1_w1_fault_block = f2_entry.w1_err && ((rem1 == 3'd0) || ((rem1 == 3'd1) && !i1_is_rvc));

    xbuf_hi16_sel   = xbuf_need_fetch_q ? xbuf_hi16_q : f2_entry.data64[15:0];
    xbuf_inst32     = {xbuf_hi16_sel, xbuf_lo16_q};
    xbuf_is_jal32   = (xbuf_lo16_q[6:0] == 7'b1101111);
    xbuf_jal_off_lo = decode_jal_imm_lo20(xbuf_inst32[31:12]);
    xbuf_jal_type   = ((xbuf_lo16_q[11:7] == 5'd1) || (xbuf_lo16_q[11:7] == 5'd5))
                      ? CFI_CALL : CFI_JAL;
    xbuf_a_cold_jal = !xbuf_hi_err_q && !xbuf_pred_taken_q && xbuf_is_jal32;
    xbuf_a_phantom  = !xbuf_hi_err_q && (!xbuf_pred_taken_q ? !xbuf_is_jal32 : !is_cfi_insn(1'b0, xbuf_lo16_q));

    // Feed parallel 20-bit speculative redirect target adders BEFORE late F2 control muxes!
    f2_redir0_base_lo = xbuf_valid_q ? xbuf_pc_q[19:0] : i0_pc_hw[19:0];
    f2_redir0_off_lo  = xbuf_valid_q
                        ? ((!xbuf_need_fetch_q || xbuf_a_cold_jal) ? xbuf_jal_off_lo : 20'd2)
                        : i0_redir_off_lo;
    f2_redir1_base_lo = i1_pc_hw[19:0];
    f2_redir1_off_lo  = i1_redir_off_lo;
`ifndef SYNTHESIS
    f2_redir0_base_dbg = xbuf_valid_q ? xbuf_pc_q : i0_pc_hw;
    f2_redir1_base_dbg = i1_pc_hw;
`endif

    if (!ext_flush && !ifu_redir_valid_q) begin
      if (xbuf_valid_q) begin
        // ------------------------------------------------------------------
        // Mode 1: Completing a straddling 32-bit instruction in cross_line_buf
        // ------------------------------------------------------------------
        if (xbuf_need_fetch_q) begin
          // Sub-mode 1A: Internal hi-half micro-fetch (taken straddling insn or 1B fallback)
          if (xbuf_hi_ready_q) begin
            ibuf_enq_valid_o              = 2'b01;
            ibuf_enq_pkt_o[0].valid       = 1'b1;
            ibuf_enq_pkt_o[0].inst        = xbuf_hi_err_q ? 32'd0 : xbuf_inst32;
            ibuf_enq_pkt_o[0].is_rvc      = 1'b0;
            ibuf_enq_pkt_o[0].ftq_idx     = xbuf_ftq_idx_q;
            ibuf_enq_pkt_o[0].ftq_offset  = xbuf_ftq_off_q;
            ibuf_enq_pkt_o[0].is_ftq_end  = 1'b1;
            ibuf_enq_pkt_o[0].pred_taken  = xbuf_a_cold_jal || (xbuf_pred_taken_q && !xbuf_a_phantom);
            ibuf_enq_pkt_o[0].exc_valid   = xbuf_hi_err_q;
            ibuf_enq_pkt_o[0].exc_code    = xbuf_hi_err_q
                                            ? (xbuf_hi_is_pf_q ? EXC_INSN_PAGE_FAULT : EXC_INSN_ACCESS_FAULT)
                                            : EXC_NONE;
            ibuf_enq_pkt_o[0].exc_hi_half = xbuf_hi_err_q;

            if (ibuf_enq_ready_i[0]) begin
              f2_clear_xbuf = 1'b1;
              if (xbuf_a_cold_jal || xbuf_a_phantom) begin
                f2_self_redir          = 1'b1;
                f2_self_redir_ftq_idx  = xbuf_ftq_idx_q;
                f2_self_redir_cfi_off  = xbuf_ftq_off_q;
                f2_self_redir_is_rvc   = 1'b0;
                f2_self_redir_cfi_type = xbuf_a_cold_jal ? xbuf_jal_type : CFI_NONE;
              end
            end
          end
        end else if (f2_valid) begin
          // Sub-mode 1B: Sequential splice with next FTQ block at xbuf_hi_pc_q
          if (f2_entry.start_pc == xbuf_hi_pc_q) begin
            if (f2_entry.exc_valid) begin
              // Upper half faulted (e.g., 4 KiB cross-page iTLB Page Fault!)
              ibuf_enq_valid_o              = 2'b01;
              ibuf_enq_pkt_o[0].valid       = 1'b1;
              ibuf_enq_pkt_o[0].inst        = 32'd0;
              ibuf_enq_pkt_o[0].is_rvc      = 1'b0;
              ibuf_enq_pkt_o[0].ftq_idx     = xbuf_ftq_idx_q;
              ibuf_enq_pkt_o[0].ftq_offset  = xbuf_ftq_off_q;
              ibuf_enq_pkt_o[0].is_ftq_end  = 1'b1;
              ibuf_enq_pkt_o[0].pred_taken  = 1'b0;
              ibuf_enq_pkt_o[0].exc_valid   = 1'b1;
              ibuf_enq_pkt_o[0].exc_code    = f2_entry.exc_is_pf ? EXC_INSN_PAGE_FAULT : EXC_INSN_ACCESS_FAULT;
              ibuf_enq_pkt_o[0].exc_hi_half = 1'b1;

              if (ibuf_enq_ready_i[0]) begin
                f2_clear_xbuf  = 1'b1;
                f2_block_done  = 1'b1;
                f2_next_hw_off = 2'd0;
              end
            end else begin
              // Assemble {S[0], xbuf_lo16_q} and check cold-miss JAL self-redirect
              ibuf_enq_valid_o              = 2'b01;
              ibuf_enq_pkt_o[0].valid       = 1'b1;
              ibuf_enq_pkt_o[0].inst        = xbuf_inst32;
              ibuf_enq_pkt_o[0].is_rvc      = 1'b0;
              ibuf_enq_pkt_o[0].ftq_idx     = xbuf_ftq_idx_q;
              ibuf_enq_pkt_o[0].ftq_offset  = xbuf_ftq_off_q;
              ibuf_enq_pkt_o[0].is_ftq_end  = 1'b1;
              ibuf_enq_pkt_o[0].pred_taken  = xbuf_is_jal32;
              ibuf_enq_pkt_o[0].exc_valid   = 1'b0;
              ibuf_enq_pkt_o[0].exc_code    = EXC_NONE;
              ibuf_enq_pkt_o[0].exc_hi_half = 1'b0;

              if (ibuf_enq_ready_i[0]) begin
                f2_clear_xbuf = 1'b1;
                if (xbuf_is_jal32) begin
                  f2_self_redir          = 1'b1;
                  f2_self_redir_ftq_idx  = xbuf_ftq_idx_q;
                  f2_self_redir_cfi_off  = xbuf_ftq_off_q;
                  f2_self_redir_is_rvc   = 1'b0;
                  f2_self_redir_cfi_type = xbuf_jal_type;
                  f2_block_done          = 1'b1;
                  f2_next_hw_off         = 2'd0;
                end else begin
                  // Advance next block past its consumed S[0] halfword
                  f2_block_done  = 1'b0;
                  f2_next_hw_off = 2'd1;
                end
              end
            end
          end else begin
            // Fallback if next queued FTQ block does not start at xbuf_hi_pc_q
            f2_xbuf_trigger_fetch = 1'b1;
          end
        end
      end else if (f2_valid) begin
        // ------------------------------------------------------------------
        // Mode 2: Normal 2-Wide Extraction from f2_entry
        // ------------------------------------------------------------------
        if (f2_entry.exc_valid) begin
          // Whole-block iTLB Page Fault / Access Fault / Word0 Bus Error
          ibuf_enq_valid_o              = 2'b01;
          ibuf_enq_pkt_o[0].valid       = 1'b1;
          ibuf_enq_pkt_o[0].inst        = 32'd0;
          ibuf_enq_pkt_o[0].is_rvc      = 1'b0;
          ibuf_enq_pkt_o[0].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[0].ftq_offset  = f2_hw_off_q;
          ibuf_enq_pkt_o[0].is_ftq_end  = 1'b1;
          ibuf_enq_pkt_o[0].pred_taken  = 1'b0;
          ibuf_enq_pkt_o[0].exc_valid   = 1'b1;
          ibuf_enq_pkt_o[0].exc_code    = f2_entry.exc_is_pf ? EXC_INSN_PAGE_FAULT : EXC_INSN_ACCESS_FAULT;
          ibuf_enq_pkt_o[0].exc_hi_half = 1'b0;

          if (ibuf_enq_ready_i[0]) begin
            f2_block_done  = 1'b1;
            f2_next_hw_off = 2'd0;
          end
        end else if (f2_entry.w1_err && (off0 >= w0_hw_cnt)) begin
          // Word 1 bus error reached at instruction boundary
          ibuf_enq_valid_o              = 2'b01;
          ibuf_enq_pkt_o[0].valid       = 1'b1;
          ibuf_enq_pkt_o[0].inst        = 32'd0;
          ibuf_enq_pkt_o[0].is_rvc      = 1'b0;
          ibuf_enq_pkt_o[0].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[0].ftq_offset  = f2_hw_off_q;
          ibuf_enq_pkt_o[0].is_ftq_end  = 1'b1;
          ibuf_enq_pkt_o[0].pred_taken  = 1'b0;
          ibuf_enq_pkt_o[0].exc_valid   = 1'b1;
          ibuf_enq_pkt_o[0].exc_code    = EXC_INSN_ACCESS_FAULT;
          ibuf_enq_pkt_o[0].exc_hi_half = 1'b0;

          if (ibuf_enq_ready_i[0]) begin
            f2_block_done  = 1'b1;
            f2_next_hw_off = 2'd0;
          end
        end else if (i0_w1_hi_fault) begin
          // 32-bit instruction straddling valid Word 0 into bus-erroring Word 1
          ibuf_enq_valid_o              = 2'b01;
          ibuf_enq_pkt_o[0].valid       = 1'b1;
          ibuf_enq_pkt_o[0].inst        = 32'd0;
          ibuf_enq_pkt_o[0].is_rvc      = 1'b0;
          ibuf_enq_pkt_o[0].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[0].ftq_offset  = f2_hw_off_q;
          ibuf_enq_pkt_o[0].is_ftq_end  = 1'b1;
          ibuf_enq_pkt_o[0].pred_taken  = 1'b0;
          ibuf_enq_pkt_o[0].exc_valid   = 1'b1;
          ibuf_enq_pkt_o[0].exc_code    = EXC_INSN_ACCESS_FAULT;
          ibuf_enq_pkt_o[0].exc_hi_half = 1'b1;

          if (ibuf_enq_ready_i[0]) begin
            f2_block_done  = 1'b1;
            f2_next_hw_off = 2'd0;
          end
        end else if (i0_straddle) begin
          // Final halfword of block is low 16b of a 32-bit instruction -> save in xbuf!
          f2_set_xbuf        = 1'b1;
          f2_xbuf_lo16       = i0_h0;
          f2_xbuf_ftq_idx    = f2_entry.ftq_idx;
          f2_xbuf_ftq_off    = f2_hw_off_q;
          f2_xbuf_pc_hw      = i0_pc_hw;
          f2_xbuf_pred_taken = i0_bpu_taken;
          f2_block_done      = 1'b1;
          f2_next_hw_off     = 2'd0;
        end else if (i0_is_last || i1_w1_fault_block) begin
          // Emit Inst 0 only (last in block, taken jump, or Inst 1 hits w1_err next cycle)
          ibuf_enq_valid_o              = 2'b01;
          ibuf_enq_pkt_o[0].valid       = 1'b1;
          ibuf_enq_pkt_o[0].inst        = i0_inst;
          ibuf_enq_pkt_o[0].is_rvc      = i0_is_rvc;
          ibuf_enq_pkt_o[0].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[0].ftq_offset  = f2_hw_off_q;
          ibuf_enq_pkt_o[0].is_ftq_end  = i0_is_last;
          ibuf_enq_pkt_o[0].pred_taken  = i0_taken;
          ibuf_enq_pkt_o[0].exc_valid   = 1'b0;
          ibuf_enq_pkt_o[0].exc_code    = EXC_NONE;
          ibuf_enq_pkt_o[0].exc_hi_half = 1'b0;

          if (ibuf_enq_ready_i[0]) begin
            if (i0_f2_redir) begin
              f2_self_redir          = 1'b1;
              f2_redir_is_ret        = i0_cold_ret;
              f2_self_redir_ftq_idx  = f2_entry.ftq_idx;
              f2_self_redir_cfi_off  = f2_hw_off_q;
              f2_self_redir_is_rvc   = i0_is_rvc;
              f2_self_redir_cfi_type = i0_redir_type;
              f2_block_done          = 1'b1;
              f2_next_hw_off         = 2'd0;
            end else if (i0_is_last) begin
              f2_block_done  = 1'b1;
              f2_next_hw_off = 2'd0;
            end else begin
              f2_block_done  = 1'b0;
              f2_next_hw_off = off1[1:0];
            end
          end
        end else if (i1_straddle) begin
          // Inst 0 is complete AND Inst 1 straddles end of block -> emit Inst 0 & latch Inst 1 into xbuf
          ibuf_enq_valid_o              = 2'b01;
          ibuf_enq_pkt_o[0].valid       = 1'b1;
          ibuf_enq_pkt_o[0].inst        = i0_inst;
          ibuf_enq_pkt_o[0].is_rvc      = i0_is_rvc;
          ibuf_enq_pkt_o[0].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[0].ftq_offset  = f2_hw_off_q;
          ibuf_enq_pkt_o[0].is_ftq_end  = 1'b0;
          ibuf_enq_pkt_o[0].pred_taken  = 1'b0;
          ibuf_enq_pkt_o[0].exc_valid   = 1'b0;
          ibuf_enq_pkt_o[0].exc_code    = EXC_NONE;
          ibuf_enq_pkt_o[0].exc_hi_half = 1'b0;

          if (ibuf_enq_ready_i[0]) begin
            f2_set_xbuf        = 1'b1;
            f2_xbuf_lo16       = i1_h0;
            f2_xbuf_ftq_idx    = f2_entry.ftq_idx;
            f2_xbuf_ftq_off    = off1[1:0];
            f2_xbuf_pc_hw      = i1_pc_hw;
            f2_xbuf_pred_taken = i1_bpu_taken;
            f2_block_done      = 1'b1;
            f2_next_hw_off     = 2'd0;
          end
        end else begin
          // Full 2-Wide emission: Inst 0 (lane 0) + Inst 1 (lane 1)
          ibuf_enq_valid_o              = 2'b11;
          ibuf_enq_pkt_o[0].valid       = 1'b1;
          ibuf_enq_pkt_o[0].inst        = i0_inst;
          ibuf_enq_pkt_o[0].is_rvc      = i0_is_rvc;
          ibuf_enq_pkt_o[0].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[0].ftq_offset  = f2_hw_off_q;
          ibuf_enq_pkt_o[0].is_ftq_end  = 1'b0;
          ibuf_enq_pkt_o[0].pred_taken  = 1'b0;
          ibuf_enq_pkt_o[0].exc_valid   = 1'b0;
          ibuf_enq_pkt_o[0].exc_code    = EXC_NONE;
          ibuf_enq_pkt_o[0].exc_hi_half = 1'b0;

          ibuf_enq_pkt_o[1].valid       = 1'b1;
          ibuf_enq_pkt_o[1].inst        = i1_inst;
          ibuf_enq_pkt_o[1].is_rvc      = i1_is_rvc;
          ibuf_enq_pkt_o[1].ftq_idx     = f2_entry.ftq_idx;
          ibuf_enq_pkt_o[1].ftq_offset  = off1[1:0];
          ibuf_enq_pkt_o[1].is_ftq_end  = i1_is_last;
          ibuf_enq_pkt_o[1].pred_taken  = i1_taken;
          ibuf_enq_pkt_o[1].exc_valid   = 1'b0;
          ibuf_enq_pkt_o[1].exc_code    = EXC_NONE;
          ibuf_enq_pkt_o[1].exc_hi_half = 1'b0;

          if (ibuf_enq_ready_i[1]) begin
            // Both lanes accepted
            if (i1_f2_redir) begin
              f2_self_redir          = 1'b1;
              f2_redir_sel_i1        = 1'b1;
              f2_redir_is_ret        = i1_cold_ret;
              f2_self_redir_ftq_idx  = f2_entry.ftq_idx;
              f2_self_redir_cfi_off  = off1[1:0];
              f2_self_redir_is_rvc   = i1_is_rvc;
              f2_self_redir_cfi_type = i1_redir_type;
              f2_block_done          = 1'b1;
              f2_next_hw_off         = 2'd0;
            end else if (i1_is_last) begin
              f2_block_done  = 1'b1;
              f2_next_hw_off = 2'd0;
            end else begin
              f2_block_done  = 1'b0;
              f2_next_hw_off = off2[1:0];
            end
          end else if (ibuf_enq_ready_i[0]) begin
            // Partial accept: lane 0 accepted, lane 1 deferred to next cycle
            f2_block_done  = 1'b0;
            f2_next_hw_off = off1[1:0];
          end
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // F0 Stage: iTLB Lookup & I-Cache Request Launch
  // Priority: 1. Internal xbuf hi-half fetch -> 2. Uncached Word 1 -> 3. FTQ Req
  // --------------------------------------------------------------------------
  logic       f0_do_hi_fetch;
  logic       f0_do_unc_w1;
  logic       f0_do_ftq;

  logic       itlb_fault_any;
  logic       itlb_ok_hit;

  logic [31:0] f0_ftq_va;
  logic        f0_ftq_uncached;
  logic        f0_ftq_taken_in_w0;
  logic        f0_ftq_need_unc_w1;

  logic        ic_req_fire;
  ic_meta_t    ic_req_meta;

  logic        f0_hi_tlb_fault;
  logic        f0_hi_ic_fire;
  logic        f0_unc_w1_fire;
  logic        f0_ftq_unc_w0_fire;
  logic        f0_ftq_fault_push;
  f2_resp_t    f0_fault_entry;

  assign itlb_fault_any = itlb_rsp_fault_i || itlb_rsp_access_fault_i;
  assign itlb_ok_hit    = itlb_rsp_hit_i && !itlb_fault_any;

  assign f0_ftq_va          = {ifu_req_pred_i.start_pc, 1'b0};
  assign f0_ftq_uncached    = !itlb_rsp_paddr_i[31];
  assign f0_ftq_taken_in_w0 = ifu_req_pred_i.cfi_valid && ifu_req_pred_i.pred_taken &&
                              (!f0_ftq_va[1]) &&
                              ((ifu_req_pred_i.cfi_offset == 2'd0) ||
                               ((ifu_req_pred_i.cfi_offset == 2'd1) && ifu_req_pred_i.cfi_is_rvc));
  assign f0_ftq_need_unc_w1 = f0_ftq_uncached && (f0_ftq_va[4:2] != 3'b111) && !f0_ftq_taken_in_w0;

  assign f0_do_hi_fetch = f0_do_hi_fetch_q;
  assign f0_do_unc_w1   = !f0_do_hi_fetch_q && unc_w1_pend_q;
  // Use registered f0_has_space_q (0.21ns FF!) to cut PAIR_20 u_ifu -> u_memblock -> u_ptw!
  assign f0_do_ftq      = !f0_do_hi_fetch_q && !unc_active_q && ifu_req_valid_i && f0_has_space_q;

  // Factor ifu_req_ready_o directly at output pin (itlb_fault_any implies itlb_rsp_hit_i!)
  logic f0_ftq_en;
  logic f0_ftq_rdy_ok;
  logic f0_ftq_rdy_flt;
  assign f0_ftq_en       = f0_do_ftq && !f0_do_unc_w1 && !ext_flush && !ic_kill_o;
  assign f0_ftq_rdy_ok   = f0_ftq_en && ic_req_ready_i;
  assign f0_ftq_rdy_flt  = f0_ftq_en && (ic_inflight_cnt == 3'd0);
  assign ifu_req_ready_o = itlb_rsp_hit_i && (itlb_fault_any ? f0_ftq_rdy_flt : f0_ftq_rdy_ok);

  always_comb begin
    itlb_req_valid_o   = 1'b0;
    itlb_req_vaddr_o   = f0_ftq_va;
    ic_req_valid_o     = 1'b0;
    // Unconditional VIPT VA mux straight from registered FTQ/xbuf/unc flops:
    // decouples I-Cache SRAM addr0/addr1 from iTLB+PMA, ext_flush, and ic_kill_o!
    ic_req_va_o        = f0_do_hi_fetch ? {xbuf_hi_pc_q, 1'b0} :
                         (f0_do_unc_w1  ? {unc_va_w1_q, 2'b00} : f0_ftq_va);
    ic_req_pa_o        = itlb_rsp_paddr_i;
    ic_req_uncached_o  = 1'b0;

    ic_req_meta        = '0;
    f0_hi_tlb_fault    = 1'b0;
    f0_hi_ic_fire      = 1'b0;
    f0_unc_w1_fire     = 1'b0;
    f0_ftq_unc_w0_fire = 1'b0;
    f0_ftq_fault_push  = 1'b0;
    f0_fault_entry     = '0;

    // Drive pure combinational iTLB lookup straight from registered FTQ/xbuf flops
    // (decoupled from ext_flush so ROB trap_flush / EX0 br_redir never enter iTLB!)
    if (f0_do_hi_fetch) begin
      itlb_req_valid_o = 1'b1;
      itlb_req_vaddr_o = {xbuf_hi_pc_q, 1'b0};
    end else if (!f0_do_unc_w1 && f0_do_ftq) begin
      itlb_req_valid_o = 1'b1;
      itlb_req_vaddr_o = f0_ftq_va;
    end

    if (!ext_flush) begin
      if (f0_do_hi_fetch) begin
        // Priority 1: Internal micro-fetch for upper 16b of taken straddling 32b insn
        if (!ic_kill_o) begin
          if (itlb_fault_any) begin
            f0_hi_tlb_fault = 1'b1;
          end else if (itlb_ok_hit && (ic_inflight_cnt < 3'd4)) begin
            ic_req_valid_o          = 1'b1;
            ic_req_pa_o             = itlb_rsp_paddr_i;
            ic_req_uncached_o       = !itlb_rsp_paddr_i[31];
            ic_req_meta.start_pc    = xbuf_hi_pc_q;
            ic_req_meta.is_hi_fetch = 1'b1;
            f0_hi_ic_fire           = ic_req_ready_i;
          end
        end
      end else if (f0_do_unc_w1) begin
        // Priority 2: Word 1 of active 2-word uncached BootROM fetch (same 4 KiB page)
        if (!ic_kill_o && (ic_inflight_cnt < 3'd4)) begin
          ic_req_valid_o        = 1'b1;
          ic_req_pa_o           = {unc_pa_w1_q, 2'b00};
          ic_req_uncached_o     = 1'b1;
          ic_req_meta           = unc_meta_q;
          ic_req_meta.is_unc_w0 = 1'b0;
          ic_req_meta.is_unc_w1 = 1'b1;
          f0_unc_w1_fire        = ic_req_ready_i;
        end
      end else if (f0_do_ftq) begin
        // Priority 3: Normal FTQ block fetch
        if (!ic_kill_o) begin
          if (itlb_fault_any) begin
            // Drain any older in-flight I-Cache fetches to maintain strict FIFO order
            if (ic_inflight_cnt == 3'd0) begin
              f0_ftq_fault_push        = 1'b1;
              f0_fault_entry.exc_valid = 1'b1;
              f0_fault_entry.exc_is_pf = itlb_rsp_fault_i;
              f0_fault_entry.ftq_idx    = ifu_req_ftq_idx_i;
              f0_fault_entry.start_pc   = ifu_req_pred_i.start_pc;
              f0_fault_entry.cfi_valid   = ifu_req_pred_i.cfi_valid;
              f0_fault_entry.cfi_offset  = ifu_req_pred_i.cfi_offset;
              f0_fault_entry.pred_taken  = ifu_req_pred_i.pred_taken;
              f0_fault_entry.ras_top_val = ifu_req_pred_i.ras_top_val;
            end
          end else if (itlb_ok_hit) begin
            ic_req_valid_o          = 1'b1;
            ic_req_pa_o             = itlb_rsp_paddr_i;
            ic_req_uncached_o       = f0_ftq_uncached;
            ic_req_meta.ftq_idx     = ifu_req_ftq_idx_i;
            ic_req_meta.start_pc    = ifu_req_pred_i.start_pc;
            ic_req_meta.cfi_valid   = ifu_req_pred_i.cfi_valid;
            ic_req_meta.cfi_offset  = ifu_req_pred_i.cfi_offset;
            ic_req_meta.pred_taken  = ifu_req_pred_i.pred_taken;
            ic_req_meta.ras_top_val = ifu_req_pred_i.ras_top_val;
            ic_req_meta.ras_top_nz  = (ifu_req_pred_i.ras_top_val != 31'd0);
            ic_req_meta.is_unc_w0   = f0_ftq_need_unc_w1;
            if (ic_req_ready_i) begin
              f0_ftq_unc_w0_fire = f0_ftq_need_unc_w1;
            end
          end
        end
      end
    end
  end

  assign ic_req_fire = ic_req_valid_o && ic_req_ready_i && !ifu_flush_local;

  // --------------------------------------------------------------------------
  // Response Queue Push / Pop Arbitration
  // --------------------------------------------------------------------------
  logic     f2_consume_bypass;
  logic     resp_push;
  logic     resp_pop;
  f2_resp_t resp_push_data;

  assign f2_consume_bypass = f2_from_bypass && f2_block_done;
  assign resp_push         = !ifu_flush_local && (f0_ftq_fault_push ||
                             (ic_rsp_to_f2 && (!resp_empty || !f2_consume_bypass)));
  assign resp_pop          = !ifu_flush_local && !resp_empty && f2_block_done;
  assign resp_push_data    = f0_ftq_fault_push ? f0_fault_entry : ic_rsp_entry;

  // Next pointer values & decoupled credit count for registered f0_has_space_q:
  // Hoists BOTH late f0_credit_add & f2_block_done to a 2-gate mux at D-pin!
  logic [2:0] ic_meta_wr_next;
  logic [2:0] ic_meta_rd_next;
  logic [2:0] resp_wr_next;
  logic [2:0] resp_rd_next;
  logic [3:0] total_base;
  logic       f0_credit_add;
  logic       space_lt3, space_lt4, space_lt5;
  logic       f0_has_space_next;

  assign ic_meta_wr_next   = ic_req_fire    ? (ic_meta_wr_q + 3'd1) : ic_meta_wr_q;
  assign ic_meta_rd_next   = ic_rsp_valid_i ? (ic_meta_rd_q + 3'd1) : ic_meta_rd_q;
  assign resp_wr_next      = resp_push      ? (resp_wr_q + 3'd1)    : resp_wr_q;
  assign resp_rd_next      = resp_pop       ? (resp_rd_q + 3'd1)    : resp_rd_q;
  assign f0_credit_add     = f0_hi_ic_fire || f0_unc_w1_fire || ifu_req_ready_o;
  assign total_base        = {1'b0, resp_cnt} + {1'b0, ic_inflight_cnt} -
                             {3'd0, (ic_rsp_valid_i && !ic_rsp_to_f2)};
  assign space_lt3         = (total_base < 4'd3);
  assign space_lt4         = (total_base < 4'd4);
  assign space_lt5         = (total_base < 4'd5);
  assign f0_has_space_next = (f0_credit_add == f2_block_done) ? space_lt4 :
                             (f0_credit_add ? space_lt3 : space_lt5);

  // --------------------------------------------------------------------------
  // Sequential Control Registers (async reset)
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ic_meta_wr_q      <= 3'd0;
      ic_meta_rd_q      <= 3'd0;
      resp_wr_q         <= 3'd0;
      resp_rd_q         <= 3'd0;
      f2_hw_off_q       <= 2'd0;
      f0_has_space_q    <= 1'b1;
      unc_active_q      <= 1'b0;
      unc_w1_pend_q     <= 1'b0;
      xbuf_valid_q      <= 1'b0;
      xbuf_need_fetch_q <= 1'b0;
      xbuf_hi_issued_q  <= 1'b0;
      xbuf_hi_ready_q   <= 1'b0;
      f0_do_hi_fetch_q  <= 1'b0;
      ifu_redir_valid_q <= 1'b0;
    end else begin
      if (ext_flush) begin
        ifu_redir_valid_q <= 1'b0;
      end else if (f2_self_redir) begin
        ifu_redir_valid_q <= 1'b1;
      end else begin
        ifu_redir_valid_q <= 1'b0;
      end

      if (ifu_flush_local) begin
        // Flush all speculative IFU state (external flush, F2 self-redirect, or 1-cyc redir shadow)
        ic_meta_wr_q      <= 3'd0;
        ic_meta_rd_q      <= 3'd0;
        resp_wr_q         <= 3'd0;
        resp_rd_q         <= 3'd0;
        f2_hw_off_q       <= 2'd0;
        f0_has_space_q    <= 1'b1;
        unc_active_q      <= 1'b0;
        unc_w1_pend_q     <= 1'b0;
        xbuf_valid_q      <= 1'b0;
        xbuf_need_fetch_q <= 1'b0;
        xbuf_hi_issued_q  <= 1'b0;
        xbuf_hi_ready_q   <= 1'b0;
        f0_do_hi_fetch_q  <= 1'b0;
      end else begin
        // 1. In-flight I-Cache metadata & F2 response FIFO pointers + space flag
        ic_meta_wr_q   <= ic_meta_wr_next;
        ic_meta_rd_q   <= ic_meta_rd_next;
        resp_wr_q      <= resp_wr_next;
        resp_rd_q      <= resp_rd_next;
        f0_has_space_q <= f0_has_space_next;
        f2_hw_off_q    <= f2_next_hw_off;

        // 2. Uncached 2-word fetch FSM flags
        if (f0_ftq_unc_w0_fire) begin
          unc_active_q  <= 1'b1;
          unc_w1_pend_q <= 1'b0;
        end else if (ic_rsp_valid_i && ic_meta_head.is_unc_w0) begin
          if (ic_rsp_err_i) begin
            unc_active_q  <= 1'b0;
            unc_w1_pend_q <= 1'b0;
          end else begin
            unc_w1_pend_q <= 1'b1;
          end
        end else if (f0_unc_w1_fire) begin
          unc_w1_pend_q <= 1'b0;
        end else if (ic_rsp_valid_i && ic_meta_head.is_unc_w1) begin
          unc_active_q <= 1'b0;
        end

        // 3. Cross-line 32-bit RVC buffer flags (+ registered f0_do_hi_fetch_q for 0.0ns iTLB mux)
        if (f2_set_xbuf) begin
          xbuf_valid_q      <= 1'b1;
          xbuf_need_fetch_q <= f2_xbuf_pred_taken;
          xbuf_hi_issued_q  <= 1'b0;
          xbuf_hi_ready_q   <= 1'b0;
          f0_do_hi_fetch_q  <= f2_xbuf_pred_taken;
        end else if (f2_clear_xbuf) begin
          xbuf_valid_q      <= 1'b0;
          xbuf_need_fetch_q <= 1'b0;
          xbuf_hi_issued_q  <= 1'b0;
          xbuf_hi_ready_q   <= 1'b0;
          f0_do_hi_fetch_q  <= 1'b0;
        end else begin
          logic next_xnf, next_xhi;
          next_xnf = f2_xbuf_trigger_fetch ? 1'b1 : xbuf_need_fetch_q;
          next_xhi = (f0_hi_tlb_fault || f0_hi_ic_fire) ? 1'b1 :
                     (f2_xbuf_trigger_fetch ? 1'b0 : xbuf_hi_issued_q);
          f0_do_hi_fetch_q <= xbuf_valid_q && next_xnf && !next_xhi;
          if (f2_xbuf_trigger_fetch) begin
            xbuf_need_fetch_q <= 1'b1;
            xbuf_hi_issued_q  <= 1'b0;
            xbuf_hi_ready_q   <= 1'b0;
          end
          if (f0_hi_tlb_fault) begin
            xbuf_hi_issued_q <= 1'b1;
            xbuf_hi_ready_q  <= 1'b1;
          end else if (f0_hi_ic_fire) begin
            xbuf_hi_issued_q <= 1'b1;
          end
          if (ic_rsp_is_hi) begin
            xbuf_hi_ready_q <= 1'b1;
          end
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // Payload & Queue Storage Registers (NO async reset -> SKY130A dfxtp_2)
  // Decoupled from late f2_self_redir / ifu_flush_local / f2_consume_bypass:
  // FIFO slots at wr_q[1:0] are guaranteed free, and flush resets wr_q/rd_q/valid!
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    if (!ext_flush && f2_self_redir) begin
      ifu_redir_pc_q       <= f2_self_redir_pc_hw;
      ifu_redir_ftq_idx_q  <= f2_self_redir_ftq_idx;
      ifu_redir_cfi_off_q  <= f2_self_redir_cfi_off;
      ifu_redir_is_rvc_q   <= f2_self_redir_is_rvc;
      ifu_redir_cfi_type_q <= f2_self_redir_cfi_type;
    end
    if (ic_req_valid_o && ic_req_ready_i) begin
      ic_meta_q[ic_meta_wr_q[1:0]] <= ic_req_meta;
    end
    if (f0_ftq_fault_push || ic_rsp_to_f2) begin
      resp_q[resp_wr_q[1:0]] <= resp_push_data;
    end
    if (f0_ftq_unc_w0_fire) begin
      // f0_ftq_need_unc_w1 guarantees va[4:2] != 3'b111 (same 32B line -> 3-bit increment,
      // zero carry, cuts 6.0ns 30-bit ripple adder off u_itlb -> unc_pa_w1_q!)
      unc_va_w1_q <= {f0_ftq_va[31:5],       f0_ftq_va[4:2] + 3'd1};
      unc_pa_w1_q <= {itlb_rsp_paddr_i[31:5], itlb_rsp_paddr_i[4:2] + 3'd1};
      unc_meta_q  <= ic_req_meta;
    end
    if (ic_rsp_is_unc_w0_ok) begin
      unc_w0_data_q <= ic_rsp_data64_i[31:0];
    end
    if (!xbuf_valid_q) begin
      // A straddling 32b insn always starts at the final halfword of the block!
      xbuf_lo16_q <= f2_entry.word1_valid ? f2_entry.data64[63:48] : f2_entry.data64[31:16];
    end
    if (f2_set_xbuf) begin
      xbuf_ftq_idx_q    <= f2_xbuf_ftq_idx;
      xbuf_ftq_off_q    <= f2_xbuf_ftq_off;
      xbuf_pc_q         <= f2_xbuf_pc_hw;
      xbuf_hi_pc_q      <= f2_xbuf_pc_hw + 31'd1;
      xbuf_pred_taken_q <= f2_xbuf_pred_taken;
    end
    if (f0_hi_tlb_fault) begin
      xbuf_hi16_q     <= 16'd0;
      xbuf_hi_err_q   <= 1'b1;
      xbuf_hi_is_pf_q <= itlb_rsp_fault_i;
    end else if (ic_rsp_is_hi) begin
      xbuf_hi16_q     <= ic_rsp_data64_i[15:0];
      xbuf_hi_err_q   <= ic_rsp_err_i;
      xbuf_hi_is_pf_q <= 1'b0;
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // idle in reset
    end else begin
      if (f0_has_space_q !== f0_has_space) begin
        $fatal(1, "core_ifu: f0_has_space_q=%b != f0_has_space=%b", f0_has_space_q, f0_has_space);
      end
      if (f0_do_hi_fetch_q !== (xbuf_valid_q && xbuf_need_fetch_q && !xbuf_hi_issued_q)) begin
        $fatal(1, "core_ifu: f0_do_hi_fetch_q=%b out of sync with xbuf flags", f0_do_hi_fetch_q);
      end
      if (f2_set_xbuf && (f2_xbuf_lo16 !== (f2_entry.word1_valid ? f2_entry.data64[63:48] : f2_entry.data64[31:16]))) begin
        $fatal(1, "core_ifu: f2_xbuf_lo16=%h != last_hw=%h",
               f2_xbuf_lo16, f2_entry.word1_valid ? f2_entry.data64[63:48] : f2_entry.data64[31:16]);
      end
      if (f2_self_redir) begin
        logic [30:0] ref_r0, ref_r1;
        if (!f2_redir_sel_i1) begin
          ref_r0 = f2_redir0_base_dbg + {{11{f2_redir0_off_lo[19]}}, f2_redir0_off_lo};
          if (f2_redir0_sum_hw !== ref_r0) begin
            $fatal(1, "core_ifu: f2_redir0_sum_hw=%h != ref=%h", f2_redir0_sum_hw, ref_r0);
          end
        end else begin
          ref_r1 = f2_redir1_base_dbg + {{11{f2_redir1_off_lo[19]}}, f2_redir1_off_lo};
          if (f2_redir1_sum_hw !== ref_r1) begin
            $fatal(1, "core_ifu: f2_redir1_sum_hw=%h != ref=%h", f2_redir1_sum_hw, ref_r1);
          end
        end
      end
      if (!ifu_flush_local) begin
        if (ic_rsp_valid_i && (ic_inflight_cnt == 3'd0)) begin
          $fatal(1, "core_ifu: ic_rsp_valid_i received with empty ic_meta_q");
        end
        if (ic_req_fire && (ic_inflight_cnt == 3'd4)) begin
          $fatal(1, "core_ifu: ic_meta_q overflow");
        end
        if (resp_push && !resp_pop && (resp_cnt == 3'd4)) begin
          $fatal(1, "core_ifu: resp_q overflow");
        end
        if (f0_ftq_fault_push && ic_rsp_to_f2) begin
          $fatal(1, "core_ifu: simultaneous f0_ftq_fault_push and ic_rsp_to_f2");
        end
      end
    end
  end
`endif

endmodule
