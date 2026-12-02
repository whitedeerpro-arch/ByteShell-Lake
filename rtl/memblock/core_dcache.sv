// SPDX-License-Identifier: MIT
// CoreKernel-O2 4 KB 2-Way VIPT Write-Back L1 Data Cache (core_dcache)
//
// Geometry & Timing Architecture:
//   - 4 KB total = 2 ways x 64 sets x 32 B/line (8 x 32-bit words/line).
//   - Index = addr[10:5] (6b), word = addr[4:2] (3b), tag = paddr[31:11] (21b).
//   - 64 sets x 32 B = 2 KB/way <= 4 KB page size -> VIPT ZERO ALIASING!
//   - Data arrays: 2x core_sram_1rw1r_wrap #(.ADDR_W(9)) (sky130 2KB OpenRAM).
//       * Port 0 (1RW): Store Commit, MSHR Refill/Eviction, CLEAN_ALL, AMO RMW.
//       * Port 1 (1R):  Pipelined Speculative Load & Coherent PTW Reads (II=1).
//   - STRICT OpenRAM Half-Cycle Timing Rule:
//       * Zero combinational logic after SRAM dout0_o / dout1_o before direct
//         capture into unreset posedge FFs (way*_dout*_cap_q).
//   - Silicon-Safe Same-Address Hazard Handling:
//       * Full-word Port 0 writes (wmask==4'hF) gate csb1 on the written way and
//         forward externally through the S0->S1->S2 pipeline.
//       * Partial-byte Port 0 writes stall Port 1 for 1 cycle (zero SRAM clash).
//       * S1-cycle Port 0 writes to a matching in-flight S1 read forward byte-wise
//         into S2.
//   - 1-Entry Non-Blocking MSHR (Hit-Under-Miss):
//       * Evicts dirty victim via 4-beat 64-bit write burst (completes on wlast
//         handshake; no write response on dmem_rsp_i), then refills 4-beat 64-bit
//         read burst on dmem_rsp_i (ending on rlast).
//       * Independent Port 1 Load / PTW hits complete at 1.0/cyc during MSHR!
//   - Supports CLEAN_ALL dirty sweep (for FENCE.I) & direct cache-line AMO RMW.
//   - Yosys 0.38 + Verilator 4.028 + VCS 2018.09 triple-tool compatible.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_mem_defs.svh"

module core_dcache (
  input  logic            clk_i,
  input  logic            rst_ni,

  // --------------------------------------------------------------------------
  // Port A: Pipelined Read Channel (Speculative Loads & Coherent PTW Reads)
  // --------------------------------------------------------------------------
  input  logic            rd_req_valid_i,
  output logic            rd_req_ready_o,
  input  logic [31:0]     rd_req_paddr_i,
  input  logic [3:0]      rd_req_id_i,
  input  logic            rd_req_is_ptw_i,

  // Kill speculative read currently in S1 (e.g. branch mispredict / trap flush)
  input  logic            rd_kill_s1_i,
  output logic            rd_s1_valid_o,
  output logic [3:0]      rd_s1_id_o,
  output logic            rd_s1_is_ptw_o,

  output logic            rd_rsp_valid_o,
  output logic            rd_rsp_hit_o,
  output logic            rd_rsp_mshr_alloc_o,
  output logic [31:0]     rd_rsp_rdata_o,
  output logic [3:0]      rd_rsp_id_o,
  output logic            rd_rsp_is_ptw_o,
  output logic [31:0]     rd_rsp_paddr_o,

  // --------------------------------------------------------------------------
  // Port B: Non-Speculative Store Commit & AMO RMW Channel
  // --------------------------------------------------------------------------
  input  logic            wr_req_valid_i,
  output logic            wr_req_ready_o,
  input  logic [31:0]     wr_req_paddr_i,
  input  logic [31:0]     wr_req_wdata_i,
  input  logic [3:0]      wr_req_wmask_i,
  input  logic            wr_req_is_amo_i,
  input  logic [3:0]      wr_req_amo_op_i,

  output logic            amo_rsp_valid_o,
  output logic [31:0]     amo_rsp_rdata_o,
  output logic [31:0]     amo_rsp_wdata_o,

  // --------------------------------------------------------------------------
  // MSHR Status & Refill Completion Broadcast
  // --------------------------------------------------------------------------
  output logic            mshr_busy_o,
  output logic            mshr_done_valid_o,
  output logic            mshr_done_err_o,
  output logic [26:0]     mshr_done_line_o,   // paddr[31:5]

  // --------------------------------------------------------------------------
  // CLEAN_ALL Dirty Writeback Sweep (for FENCE.I)
  // --------------------------------------------------------------------------
  input  logic            clean_all_req_i,
  output logic            clean_all_busy_o,
  output logic            clean_all_done_o,

  // --------------------------------------------------------------------------
  // 64-Bit Physical Burst Memory Channel (to Bus Xbar / Backing RAM)
  // --------------------------------------------------------------------------
  output mem_burst_req_t  dmem_req_o,
  input  logic            dmem_req_ready_i,
  input  mem_burst_rsp_t  dmem_rsp_i,
  output logic            dmem_rsp_ready_o
);

  // --------------------------------------------------------------------------
  // 1. Tag / Valid / Dirty / PLRU Storage (1D 64-bit bitmaps -> zero sv2v shifters!)
  // --------------------------------------------------------------------------
  logic [CORE_DCACHE_SETS-1:0]   valid0_q;
  logic [CORE_DCACHE_SETS-1:0]   valid1_q;
  logic [CORE_DCACHE_SETS-1:0]   dirty0_q;
  logic [CORE_DCACHE_SETS-1:0]   dirty1_q;
  logic [CORE_DCACHE_SETS-1:0]   plru_q;

  // Unreset tag arrays -> compact SKY130 dfxtp_2 cells
  logic [20:0]                   tag_way0_q [0:CORE_DCACHE_SETS-1];
  logic [20:0]                   tag_way1_q [0:CORE_DCACHE_SETS-1];

  // --------------------------------------------------------------------------
  // 2. Port 0 / MSHR / AMO / CLEAN_ALL FSM State
  // --------------------------------------------------------------------------
  typedef enum logic [3:0] {
    DC_IDLE        = 4'd0,
    DC_AMO_CAP     = 4'd1,
    DC_AMO_WB      = 4'd2,
    DC_CLEAN_SCAN  = 4'd3,
    DC_EVICT_RD0   = 4'd4,
    DC_EVICT_RD1   = 4'd5,
    DC_EVICT_CAP1  = 4'd6,
    DC_EVICT_SEND  = 4'd7,
    DC_REFILL_REQ  = 4'd8,
    DC_REFILL_WAIT = 4'd9
  } dc_state_e;

  dc_state_e   state_q;

  // MSHR refill metadata
  logic [20:0] mshr_tag_q;
  logic [5:0]  mshr_set_q;
  logic        mshr_way_q;
  logic [1:0]  refill_beat_q;
  logic        refill_hi_pend_q;
  logic [31:0] refill_hi_q;
  logic        refill_last_q;
  logic        refill_err_q;

  logic        mshr_done_valid_q;
  logic        mshr_done_err_q;
  logic [26:0] mshr_done_line_q;

  // Eviction / CLEAN_ALL writeback metadata
  logic [20:0] wb_tag_q;
  logic [5:0]  wb_set_q;
  logic        wb_way_q;
  logic [1:0]  wb_beat_q;
  logic        wb_for_clean_q;
  logic [31:0] wb_lo_q;
  logic [31:0] wb_hi_q;
  logic        wb_hi_held_q;

  logic [6:0]  clean_cnt_q;   // {set[5:0], way}
  logic        clean_all_done_q;

  // AMO state registers
  logic [31:0] amo_paddr_q;
  logic        amo_way_q;
  logic [3:0]  amo_op_q;
  logic [31:0] amo_rs2_q;

  // --------------------------------------------------------------------------
  // 3. Port 1 Read Pipeline Registers (S0 -> S1 -> S2)
  // --------------------------------------------------------------------------
  logic        s1_valid_q;
  logic [31:0] s1_paddr_q;
  logic [3:0]  s1_id_q;
  logic        s1_is_ptw_q;
  logic        s1_byp_en_q;
  logic        s1_byp_way_q;
  logic [31:0] s1_byp_data_q;

  logic        s2_valid_q;
  logic        s2_hit_q;
  logic        s2_hit_way_q;
  logic        s2_mshr_alloc_q;
  logic [31:0] s2_paddr_q;
  logic [3:0]  s2_id_q;
  logic        s2_is_ptw_q;
  logic        s2_byp_en_q;
  logic [31:0] s2_byp_data_q;
  logic [3:0]  s2_fwd_mask_q;
  logic [31:0] s2_fwd_data_q;

  // --------------------------------------------------------------------------
  // 4. OpenRAM Data Arrays (2 x 2 KB 1RW1R) + Pure Capture Flops
  // --------------------------------------------------------------------------
  logic        p0_way0_csb, p0_way1_csb;
  logic        p0_web;
  logic [3:0]  p0_wmask;
  logic [8:0]  p0_addr;
  logic [31:0] p0_din;

  logic        p1_way0_csb, p1_way1_csb;
  logic [8:0]  p1_addr;

  logic [31:0] way0_dout0_raw, way1_dout0_raw;
  logic [31:0] way0_dout1_raw, way1_dout1_raw;

  // Unreset pure capture FFs: ZERO combinational logic between SRAM dout & FF D!
  logic [31:0] way0_dout0_cap_q, way1_dout0_cap_q;
  logic [31:0] way0_dout1_cap_q, way1_dout1_cap_q;

  core_sram_1rw1r_wrap #(.ADDR_W(9)) u_data_way0 (
    .clk_i    (clk_i),
    .csb0_i   (p0_way0_csb),
    .web0_i   (p0_web),
    .wmask0_i (p0_wmask),
    .addr0_i  (p0_addr),
    .din0_i   (p0_din),
    .dout0_o  (way0_dout0_raw),
    .csb1_i   (p1_way0_csb),
    .addr1_i  (p1_addr),
    .dout1_o  (way0_dout1_raw)
  );

  core_sram_1rw1r_wrap #(.ADDR_W(9)) u_data_way1 (
    .clk_i    (clk_i),
    .csb0_i   (p0_way1_csb),
    .web0_i   (p0_web),
    .wmask0_i (p0_wmask),
    .addr0_i  (p0_addr),
    .din0_i   (p0_din),
    .dout0_o  (way1_dout0_raw),
    .csb1_i   (p1_way1_csb),
    .addr1_i  (p1_addr),
    .dout1_o  (way1_dout1_raw)
  );

  always_ff @(posedge clk_i) begin
    way0_dout0_cap_q <= way0_dout0_raw;
    way1_dout0_cap_q <= way1_dout0_raw;
    way0_dout1_cap_q <= way0_dout1_raw;
    way1_dout1_cap_q <= way1_dout1_raw;
  end

  // --------------------------------------------------------------------------
  // 5. Combinational Tag Lookups (Shared 2-Port Tag Read: Port B/CLEAN + S1)
  // --------------------------------------------------------------------------
  logic [5:0]  wr_set;
  logic [20:0] wr_tag;
  logic [5:0]  p0_tag_set;
  logic [20:0] p0_tag0_rd, p0_tag1_rd;
  logic [1:0]  p0_val_rd,  p0_drt_rd;
  logic        wr_hit0, wr_hit1, wr_hit, wr_hit_way;
  logic        wr_store_hit_fire;
  logic        wr_amo_hit_fire;
  logic        wr_alloc_mshr;

  assign wr_set     = wr_req_paddr_i[10:5];
  assign wr_tag     = wr_req_paddr_i[31:11];
  // Share Port B tag/valid/dirty read mux with CLEAN_ALL and DC_EVICT_RD0 (mutually exclusive!)
  assign p0_tag_set = (state_q == DC_CLEAN_SCAN) ? clean_cnt_q[6:1] :
                      (state_q == DC_EVICT_RD0)  ? wb_set_q         : wr_set;
  assign p0_tag0_rd = tag_way0_q[p0_tag_set];
  assign p0_tag1_rd = tag_way1_q[p0_tag_set];
  assign p0_val_rd  = {valid1_q[p0_tag_set], valid0_q[p0_tag_set]};
  assign p0_drt_rd  = {dirty1_q[p0_tag_set], dirty0_q[p0_tag_set]};

  assign wr_hit0    = p0_val_rd[0] && (p0_tag0_rd == wr_tag);
  assign wr_hit1    = p0_val_rd[1] && (p0_tag1_rd == wr_tag);
  assign wr_hit     = wr_hit0 || wr_hit1;
  assign wr_hit_way = wr_hit1;

  assign wr_store_hit_fire = (state_q == DC_IDLE) && !clean_all_req_i &&
                             wr_req_valid_i && !wr_req_is_amo_i && wr_hit;
  assign wr_amo_hit_fire   = (state_q == DC_IDLE) && !clean_all_req_i &&
                             wr_req_valid_i &&  wr_req_is_amo_i && wr_hit;
  assign wr_alloc_mshr     = (state_q == DC_IDLE) && !clean_all_req_i &&
                             wr_req_valid_i && !wr_hit;

  // Normal stores complete in 1 cycle on hit; AMOs accept on hit (complete 2 cycles later on amo_rsp_valid_o)
  assign wr_req_ready_o = wr_store_hit_fire || wr_amo_hit_fire;

  // Stage S1 tag lookup (dedicated Port A tag read)
  logic [5:0]  s1_set;
  logic [20:0] s1_tag;
  logic [20:0] s1_tag0_rd, s1_tag1_rd;
  logic [1:0]  s1_val_rd,  s1_drt_rd;
  logic        s1_hit0, s1_hit1, s1_hit, s1_hit_way;
  logic        s1_active;
  logic        mshr_is_active;
  logic        s1_same_as_mshr;
  logic        s1_alloc_mshr;
  logic        s1_mshr_accepted;

  assign s1_set     = s1_paddr_q[10:5];
  assign s1_tag     = s1_paddr_q[31:11];
  assign s1_tag0_rd = tag_way0_q[s1_set];
  assign s1_tag1_rd = tag_way1_q[s1_set];
  assign s1_val_rd  = {valid1_q[s1_set], valid0_q[s1_set]};
  assign s1_drt_rd  = {dirty1_q[s1_set], dirty0_q[s1_set]};

  assign s1_hit0    = s1_val_rd[0] && (s1_tag0_rd == s1_tag);
  assign s1_hit1    = s1_val_rd[1] && (s1_tag1_rd == s1_tag);
  assign s1_hit     = s1_hit0 || s1_hit1;
  assign s1_hit_way = s1_hit1;
  assign s1_active  = s1_valid_q && !rd_kill_s1_i;

  assign mshr_is_active  = ((state_q == DC_EVICT_RD0) || (state_q == DC_EVICT_RD1) ||
                            (state_q == DC_EVICT_CAP1) || (state_q == DC_EVICT_SEND)) ? !wb_for_clean_q :
                           ((state_q == DC_REFILL_REQ) || (state_q == DC_REFILL_WAIT));
  assign s1_same_as_mshr = mshr_is_active && (s1_paddr_q[31:5] == {mshr_tag_q, mshr_set_q});
  assign s1_alloc_mshr   = (state_q == DC_IDLE) && !clean_all_req_i &&
                           !wr_req_valid_i && s1_active && !s1_hit;
  assign s1_mshr_accepted = s1_same_as_mshr || s1_alloc_mshr;

  // --------------------------------------------------------------------------
  // 6. AMO ALU (RV32A: all 9 AMO operations)
  // --------------------------------------------------------------------------
  logic [31:0]        amo_old_val;
  logic [31:0]        amo_new_val;
  logic signed [31:0] amo_old_s;
  logic signed [31:0] amo_rs2_s;

  assign amo_old_val = amo_way_q ? way1_dout0_cap_q : way0_dout0_cap_q;
  assign amo_old_s   = amo_old_val;
  assign amo_rs2_s   = amo_rs2_q;

  always_comb begin
    case (amo_op_q)
      AMO_SWAP: amo_new_val = amo_rs2_q;
      AMO_ADD:  amo_new_val = amo_old_val + amo_rs2_q;
      AMO_XOR:  amo_new_val = amo_old_val ^ amo_rs2_q;
      AMO_AND:  amo_new_val = amo_old_val & amo_rs2_q;
      AMO_OR:   amo_new_val = amo_old_val | amo_rs2_q;
      AMO_MIN:  amo_new_val = (amo_old_s < amo_rs2_s) ? amo_old_val : amo_rs2_q;
      AMO_MAX:  amo_new_val = (amo_old_s > amo_rs2_s) ? amo_old_val : amo_rs2_q;
      AMO_MINU: amo_new_val = (amo_old_val < amo_rs2_q) ? amo_old_val : amo_rs2_q;
      AMO_MAXU: amo_new_val = (amo_old_val > amo_rs2_q) ? amo_old_val : amo_rs2_q;
      default:  amo_new_val = amo_rs2_q;
    endcase
  end

  assign amo_rsp_valid_o = (state_q == DC_AMO_WB);
  assign amo_rsp_rdata_o = amo_old_val;
  assign amo_rsp_wdata_o = amo_new_val;

  // --------------------------------------------------------------------------
  // 7. SRAM Port 0 & Port 1 Drive + Write-to-Read Bypass Logic
  // --------------------------------------------------------------------------
  logic p0_wr_en_way0;
  logic p0_wr_en_way1;
  logic rd_fire;
  logic s0_byp_way0;
  logic s0_byp_way1;
  logic s1_fwd_hit;

  always_comb begin
    p0_way0_csb = 1'b1;
    p0_way1_csb = 1'b1;
    p0_web      = 1'b1;
    p0_wmask    = 4'b0000;
    p0_addr     = 9'd0;
    p0_din      = 32'd0;

    case (state_q)
      DC_IDLE: begin
        if (wr_store_hit_fire) begin
          p0_way0_csb =  wr_hit_way;
          p0_way1_csb = !wr_hit_way;
          p0_web      = 1'b0;
          p0_wmask    = wr_req_wmask_i;
          p0_addr     = wr_req_paddr_i[10:2];
          p0_din      = wr_req_wdata_i;
        end else if (wr_amo_hit_fire) begin
          p0_way0_csb =  wr_hit_way;
          p0_way1_csb = !wr_hit_way;
          p0_web      = 1'b1;
          p0_addr     = wr_req_paddr_i[10:2];
        end
      end

      DC_AMO_WB: begin
        p0_way0_csb =  amo_way_q;
        p0_way1_csb = !amo_way_q;
        p0_web      = 1'b0;
        p0_wmask    = 4'hF;
        p0_addr     = amo_paddr_q[10:2];
        p0_din      = amo_new_val;
      end

      DC_EVICT_RD0: begin
        p0_way0_csb =  wb_way_q;
        p0_way1_csb = !wb_way_q;
        p0_web      = 1'b1;
        p0_addr     = {wb_set_q, wb_beat_q, 1'b0};
      end

      DC_EVICT_RD1: begin
        p0_way0_csb =  wb_way_q;
        p0_way1_csb = !wb_way_q;
        p0_web      = 1'b1;
        p0_addr     = {wb_set_q, wb_beat_q, 1'b1};
      end

      DC_REFILL_WAIT: begin
        if (!refill_hi_pend_q && dmem_rsp_i.valid) begin
          p0_way0_csb =  mshr_way_q;
          p0_way1_csb = !mshr_way_q;
          p0_web      = 1'b0;
          p0_wmask    = 4'hF;
          p0_addr     = {mshr_set_q, refill_beat_q, 1'b0};
          p0_din      = dmem_rsp_i.rdata[31:0];
        end else if (refill_hi_pend_q) begin
          p0_way0_csb =  mshr_way_q;
          p0_way1_csb = !mshr_way_q;
          p0_web      = 1'b0;
          p0_wmask    = 4'hF;
          p0_addr     = {mshr_set_q, refill_beat_q, 1'b1};
          p0_din      = refill_hi_q;
        end
      end

      default: begin
        p0_way0_csb = 1'b1;
        p0_way1_csb = 1'b1;
      end
    endcase
  end

  assign p0_wr_en_way0 = !p0_way0_csb && !p0_web;
  assign p0_wr_en_way1 = !p0_way1_csb && !p0_web;

  // Stall Port 1 ONLY for 1 cycle on a partial-byte Store Commit request (avoids OpenRAM clash).
  // Decoupled from 64:1 wr_hit tag lookup so wr_hit never leaks onto rd_req_ready_o -> MemBlock/PTW!
  // Full-word writes (SW / Refill / AMO) NEVER stall Port 1: they gate csb1 & bypass externally!
  assign rd_req_ready_o = !((state_q == DC_IDLE) && !clean_all_req_i &&
                            wr_req_valid_i && !wr_req_is_amo_i && (wr_req_wmask_i != 4'hF));
  assign rd_fire        = rd_req_valid_i && rd_req_ready_o;

  assign s0_byp_way0 = rd_fire && p0_wr_en_way0 && (p0_addr == rd_req_paddr_i[10:2]);
  assign s0_byp_way1 = rd_fire && p0_wr_en_way1 && (p0_addr == rd_req_paddr_i[10:2]);

  assign p1_way0_csb = !(rd_fire && !s0_byp_way0);
  assign p1_way1_csb = !(rd_fire && !s0_byp_way1);
  assign p1_addr     = rd_req_paddr_i[10:2];

  // S1-cycle Port 0 write byte-forward into S2
  assign s1_fwd_hit = s1_active && s1_hit &&
                      ((s1_hit_way ? p0_wr_en_way1 : p0_wr_en_way0) &&
                       (p0_addr == s1_paddr_q[10:2]));

  // --------------------------------------------------------------------------
  // 8. Stage S2 Read Output (Way-Mux + External Write-to-Read Bypass)
  // --------------------------------------------------------------------------
  logic [31:0] s2_sram_word;
  logic [31:0] s2_base_word;
  logic [31:0] s2_final_word;

  always_comb begin
    s2_sram_word = s2_hit_way_q ? way1_dout1_cap_q : way0_dout1_cap_q;
    s2_base_word = s2_byp_en_q  ? s2_byp_data_q    : s2_sram_word;

    s2_final_word[7:0]   = s2_fwd_mask_q[0] ? s2_fwd_data_q[7:0]   : s2_base_word[7:0];
    s2_final_word[15:8]  = s2_fwd_mask_q[1] ? s2_fwd_data_q[15:8]  : s2_base_word[15:8];
    s2_final_word[23:16] = s2_fwd_mask_q[2] ? s2_fwd_data_q[23:16] : s2_base_word[23:16];
    s2_final_word[31:24] = s2_fwd_mask_q[3] ? s2_fwd_data_q[31:24] : s2_base_word[31:24];
  end

  assign rd_s1_valid_o       = s1_valid_q;
  assign rd_s1_id_o          = s1_id_q;
  assign rd_s1_is_ptw_o      = s1_is_ptw_q;

  assign rd_rsp_valid_o      = s2_valid_q;
  assign rd_rsp_hit_o        = s2_hit_q;
  assign rd_rsp_mshr_alloc_o = s2_mshr_alloc_q;
  assign rd_rsp_rdata_o      = s2_final_word;
  assign rd_rsp_id_o         = s2_id_q;
  assign rd_rsp_is_ptw_o     = s2_is_ptw_q;
  assign rd_rsp_paddr_o      = s2_paddr_q;

  // --------------------------------------------------------------------------
  // 9. 64-Bit Physical Burst Memory Interface
  // --------------------------------------------------------------------------
  logic [31:0] wb_hi_cur;
  assign wb_hi_cur = wb_hi_held_q ? wb_hi_q : (wb_way_q ? way1_dout0_cap_q : way0_dout0_cap_q);

  always_comb begin
    dmem_req_o       = '0;
    dmem_rsp_ready_o = 1'b0;

    if (state_q == DC_EVICT_SEND) begin
      dmem_req_o.valid = 1'b1;
      dmem_req_o.we    = 1'b1;
      dmem_req_o.burst = 1'b1;
      dmem_req_o.addr  = {wb_tag_q, wb_set_q, 5'd0};
      dmem_req_o.wdata = {wb_hi_cur, wb_lo_q};
      dmem_req_o.wstrb = 8'hFF;
      dmem_req_o.wlast = (wb_beat_q == 2'd3);
    end else if (state_q == DC_REFILL_REQ) begin
      dmem_req_o.valid = 1'b1;
      dmem_req_o.we    = 1'b0;
      dmem_req_o.burst = 1'b1;
      dmem_req_o.addr  = {mshr_tag_q, mshr_set_q, 5'd0};
      dmem_req_o.wdata = 64'd0;
      dmem_req_o.wstrb = 8'd0;
      dmem_req_o.wlast = 1'b0;
    end else if (state_q == DC_REFILL_WAIT) begin
      dmem_rsp_ready_o = !refill_hi_pend_q;
    end
  end

  assign mshr_busy_o       = mshr_is_active;
  assign mshr_done_valid_o = mshr_done_valid_q;
  assign mshr_done_err_o   = mshr_done_err_q;
  assign mshr_done_line_o  = mshr_done_line_q;

  assign clean_all_busy_o  = (state_q == DC_CLEAN_SCAN) ||
                             (wb_for_clean_q && ((state_q == DC_EVICT_RD0) ||
                                                 (state_q == DC_EVICT_RD1) ||
                                                 (state_q == DC_EVICT_CAP1) ||
                                                 (state_q == DC_EVICT_SEND)));
  assign clean_all_done_o  = clean_all_done_q;

  // --------------------------------------------------------------------------
  // 10. Victim Way Selection Helper (Reuses Already-Read Tag/Valid/Dirty!)
  // --------------------------------------------------------------------------
  logic [5:0]  alloc_set;
  logic [20:0] alloc_tag;
  logic [1:0]  alloc_val;
  logic [1:0]  alloc_drt;
  logic        alloc_plru;
  logic        alloc_vic_way;
  logic        alloc_vic_dirty;

  always_comb begin
    alloc_set  = wr_alloc_mshr ? wr_set    : s1_set;
    alloc_tag  = wr_alloc_mshr ? wr_tag    : s1_tag;
    alloc_val  = wr_alloc_mshr ? p0_val_rd : s1_val_rd;
    alloc_drt  = wr_alloc_mshr ? p0_drt_rd : s1_drt_rd;
    alloc_plru = wr_alloc_mshr ? plru_q[wr_set] : plru_q[s1_set];

    if (!alloc_val[0]) begin
      alloc_vic_way = 1'b0;
    end else if (!alloc_val[1]) begin
      alloc_vic_way = 1'b1;
    end else begin
      alloc_vic_way = alloc_plru;
    end

    alloc_vic_dirty = alloc_val[alloc_vic_way] && alloc_drt[alloc_vic_way];
  end

  // Unified Port-0 Valid/Dirty/PLRU Write Port:
  // dc_upd_set is 100% independent of wr_hit / s1_hit so the 6->64 set decode runs
  // in parallel with the 21-bit tag compare (eliminates 6-level or4/or3 tree after wr_hit!).
  logic [5:0] dc_upd_set;
  logic       dc_upd_val0_we, dc_upd_val0_d;
  logic       dc_upd_val1_we, dc_upd_val1_d;
  logic       dc_upd_drt0_we, dc_upd_drt0_d;
  logic       dc_upd_drt1_we, dc_upd_drt1_d;
  logic       dc_upd_plru_we, dc_upd_plru_d;

  always_comb begin
    case (state_q)
      DC_IDLE:       dc_upd_set = wr_req_valid_i ? wr_set : s1_set;
      DC_AMO_WB:     dc_upd_set = amo_paddr_q[10:5];
      DC_EVICT_SEND: dc_upd_set = wb_set_q;
      default:       dc_upd_set = mshr_set_q;
    endcase

    dc_upd_val0_we = 1'b0; dc_upd_val0_d = 1'b0;
    dc_upd_val1_we = 1'b0; dc_upd_val1_d = 1'b0;
    dc_upd_drt0_we = 1'b0; dc_upd_drt0_d = 1'b0;
    dc_upd_drt1_we = 1'b0; dc_upd_drt1_d = 1'b0;
    dc_upd_plru_we = 1'b0; dc_upd_plru_d = 1'b0;

    case (state_q)
      DC_IDLE: begin
        if (wr_store_hit_fire) begin
          dc_upd_drt0_we = !wr_hit_way; dc_upd_drt0_d = 1'b1;
          dc_upd_drt1_we =  wr_hit_way; dc_upd_drt1_d = 1'b1;
          dc_upd_plru_we = 1'b1;        dc_upd_plru_d = ~wr_hit_way;
        end else if (wr_alloc_mshr || s1_alloc_mshr) begin
          dc_upd_val0_we = !alloc_vic_way; dc_upd_val0_d = 1'b0;
          dc_upd_val1_we =  alloc_vic_way; dc_upd_val1_d = 1'b0;
          dc_upd_drt0_we = !alloc_vic_way; dc_upd_drt0_d = 1'b0;
          dc_upd_drt1_we =  alloc_vic_way; dc_upd_drt1_d = 1'b0;
        end
      end
      DC_AMO_WB: begin
        dc_upd_drt0_we = !amo_way_q; dc_upd_drt0_d = 1'b1;
        dc_upd_drt1_we =  amo_way_q; dc_upd_drt1_d = 1'b1;
        dc_upd_plru_we = 1'b1;       dc_upd_plru_d = ~amo_way_q;
      end
      DC_EVICT_SEND: begin
        if (dmem_req_ready_i && (wb_beat_q == 2'd3) && wb_for_clean_q) begin
          dc_upd_drt0_we = !wb_way_q; dc_upd_drt0_d = 1'b0;
          dc_upd_drt1_we =  wb_way_q; dc_upd_drt1_d = 1'b0;
        end
      end
      DC_REFILL_WAIT: begin
        if (refill_hi_pend_q && refill_last_q && !refill_err_q) begin
          dc_upd_val0_we = !mshr_way_q; dc_upd_val0_d = 1'b1;
          dc_upd_val1_we =  mshr_way_q; dc_upd_val1_d = 1'b1;
          dc_upd_drt0_we = !mshr_way_q; dc_upd_drt0_d = 1'b0;
          dc_upd_drt1_we =  mshr_way_q; dc_upd_drt1_d = 1'b0;
          dc_upd_plru_we = 1'b1;        dc_upd_plru_d = ~mshr_way_q;
        end
      end
      default: ;
    endcase
  end

  // --------------------------------------------------------------------------
  // 11. Sequential Logic
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q           <= DC_IDLE;
      mshr_tag_q        <= 21'd0;
      mshr_set_q        <= 6'd0;
      mshr_way_q        <= 1'b0;
      refill_beat_q     <= 2'd0;
      refill_hi_pend_q  <= 1'b0;
      refill_hi_q       <= 32'd0;
      refill_last_q     <= 1'b0;
      refill_err_q      <= 1'b0;
      mshr_done_valid_q <= 1'b0;
      mshr_done_err_q   <= 1'b0;
      mshr_done_line_q  <= 27'd0;

      wb_tag_q          <= 21'd0;
      wb_set_q          <= 6'd0;
      wb_way_q          <= 1'b0;
      wb_beat_q         <= 2'd0;
      wb_for_clean_q    <= 1'b0;
      wb_lo_q           <= 32'd0;
      wb_hi_q           <= 32'd0;
      wb_hi_held_q      <= 1'b0;

      clean_cnt_q       <= 7'd0;
      clean_all_done_q  <= 1'b0;

      amo_paddr_q       <= 32'd0;
      amo_way_q         <= 1'b0;
      amo_op_q          <= 4'd0;
      amo_rs2_q         <= 32'd0;

      s1_valid_q        <= 1'b0;
      s1_paddr_q        <= 32'd0;
      s1_id_q           <= 4'd0;
      s1_is_ptw_q       <= 1'b0;
      s1_byp_en_q       <= 1'b0;
      s1_byp_way_q      <= 1'b0;
      s1_byp_data_q     <= 32'd0;

      s2_valid_q        <= 1'b0;
      s2_hit_q          <= 1'b0;
      s2_hit_way_q      <= 1'b0;
      s2_mshr_alloc_q   <= 1'b0;
      s2_paddr_q        <= 32'd0;
      s2_id_q           <= 4'd0;
      s2_is_ptw_q       <= 1'b0;
      s2_byp_en_q       <= 1'b0;
      s2_byp_data_q     <= 32'd0;
      s2_fwd_mask_q     <= 4'd0;
      s2_fwd_data_q     <= 32'd0;

      valid0_q          <= {CORE_DCACHE_SETS{1'b0}};
      valid1_q          <= {CORE_DCACHE_SETS{1'b0}};
      dirty0_q          <= {CORE_DCACHE_SETS{1'b0}};
      dirty1_q          <= {CORE_DCACHE_SETS{1'b0}};
      plru_q            <= {CORE_DCACHE_SETS{1'b0}};
    end else begin
      // 1-cycle completion pulses clear by default
      mshr_done_valid_q <= 1'b0;
      clean_all_done_q  <= 1'b0;

      // Constant-index 1D bitmap updates for valid/dirty/plru (zero sv2v dynamic shifters!)
      for (int i = 0; i < CORE_DCACHE_SETS; i = i + 1) begin
        if (s1_active && s1_hit && (s1_set == i[5:0])) begin
          plru_q[i] <= ~s1_hit_way;
        end
        if (dc_upd_set == i[5:0]) begin
          if (dc_upd_val0_we) valid0_q[i] <= dc_upd_val0_d;
          if (dc_upd_val1_we) valid1_q[i] <= dc_upd_val1_d;
          if (dc_upd_drt0_we) dirty0_q[i] <= dc_upd_drt0_d;
          if (dc_upd_drt1_we) dirty1_q[i] <= dc_upd_drt1_d;
          if (dc_upd_plru_we) plru_q[i]   <= dc_upd_plru_d;
        end
      end

      // ----------------------------------------------------------------------
      // Port 1 Read Pipeline Advance (runs independently -> Hit-Under-Miss!)
      // ----------------------------------------------------------------------
      s1_valid_q    <= rd_fire;
      if (rd_fire) begin
        s1_paddr_q    <= rd_req_paddr_i;
        s1_id_q       <= rd_req_id_i;
        s1_is_ptw_q   <= rd_req_is_ptw_i;
        s1_byp_en_q   <= s0_byp_way0 || s0_byp_way1;
        s1_byp_way_q  <= s0_byp_way1;
        s1_byp_data_q <= p0_din;
      end

      s2_valid_q      <= s1_active;
      if (s1_active) begin
        s2_hit_q        <= s1_hit;
        s2_hit_way_q    <= s1_hit_way;
        s2_mshr_alloc_q <= !s1_hit && s1_mshr_accepted;
        s2_paddr_q      <= s1_paddr_q;
        s2_id_q         <= s1_id_q;
        s2_is_ptw_q     <= s1_is_ptw_q;
        s2_byp_en_q     <= s1_byp_en_q && (s1_byp_way_q == s1_hit_way);
        s2_byp_data_q   <= s1_byp_data_q;
        s2_fwd_mask_q   <= s1_fwd_hit ? p0_wmask : 4'b0000;
        s2_fwd_data_q   <= p0_din;
      end

      // ----------------------------------------------------------------------
      // Port 0 / MSHR / AMO / CLEAN_ALL FSM
      // ----------------------------------------------------------------------
      case (state_q)
        DC_IDLE: begin
          wb_for_clean_q <= 1'b0;
          if (clean_all_req_i) begin
            clean_cnt_q <= 7'd0;
            state_q     <= DC_CLEAN_SCAN;
          end else if (wr_store_hit_fire) begin
            // dirty & plru updated via unified 1D bitmap loop above
          end else if (wr_amo_hit_fire) begin
            amo_paddr_q <= wr_req_paddr_i;
            amo_way_q   <= wr_hit_way;
            amo_op_q    <= wr_req_amo_op_i;
            amo_rs2_q   <= wr_req_wdata_i;
            state_q     <= DC_AMO_CAP;
          end else if (wr_alloc_mshr || s1_alloc_mshr) begin
            // Allocate 1-entry MSHR; immediately invalidate victim way via unified bitmap loop
            mshr_tag_q <= alloc_tag;
            mshr_set_q <= alloc_set;
            mshr_way_q <= alloc_vic_way;

            if (alloc_vic_dirty) begin
              wb_set_q       <= alloc_set;
              wb_way_q       <= alloc_vic_way;
              wb_beat_q      <= 2'd0;
              wb_for_clean_q <= 1'b0;
              wb_hi_held_q   <= 1'b0;
              state_q        <= DC_EVICT_RD0;
            end else begin
              state_q <= DC_REFILL_REQ;
            end
          end
        end

        DC_AMO_CAP: begin
          // OpenRAM dout0_raw captures into way*_dout0_cap_q on this posedge
          state_q <= DC_AMO_WB;
        end

        DC_AMO_WB: begin
          state_q <= DC_IDLE;
        end

        DC_CLEAN_SCAN: begin
          if (p0_val_rd[clean_cnt_q[0]] && p0_drt_rd[clean_cnt_q[0]]) begin
            wb_set_q       <= clean_cnt_q[6:1];
            wb_way_q       <= clean_cnt_q[0];
            wb_beat_q      <= 2'd0;
            wb_for_clean_q <= 1'b1;
            wb_hi_held_q   <= 1'b0;
            state_q        <= DC_EVICT_RD0;
          end else if (clean_cnt_q == 7'h7F) begin
            clean_all_done_q <= 1'b1;
            state_q          <= DC_IDLE;
          end else begin
            clean_cnt_q <= clean_cnt_q + 7'd1;
          end
        end

        DC_EVICT_RD0: begin
          // Capture victim tag in DC_EVICT_RD0 (1 cycle after DC_IDLE/DC_CLEAN_SCAN ->
          // cuts ~4.5ns alloc_vic_tag mux off DC_IDLE wr_hit -> wb_tag_q critical path!)
          wb_tag_q <= wb_way_q ? p0_tag1_rd : p0_tag0_rd;
          state_q  <= DC_EVICT_RD1;
        end

        DC_EVICT_RD1: begin
          state_q <= DC_EVICT_CAP1;
        end

        DC_EVICT_CAP1: begin
          wb_lo_q      <= wb_way_q ? way1_dout0_cap_q : way0_dout0_cap_q;
          wb_hi_held_q <= 1'b0;
          state_q      <= DC_EVICT_SEND;
        end

        DC_EVICT_SEND: begin
          if (dmem_req_ready_i) begin
            wb_hi_held_q <= 1'b0;
            if (wb_beat_q != 2'd3) begin
              wb_beat_q <= wb_beat_q + 2'd1;
              state_q   <= DC_EVICT_RD0;
            end else if (wb_for_clean_q) begin
              wb_for_clean_q <= 1'b0;
              if (clean_cnt_q == 7'h7F) begin
                clean_all_done_q <= 1'b1;
                state_q          <= DC_IDLE;
              end else begin
                clean_cnt_q <= clean_cnt_q + 7'd1;
                state_q     <= DC_CLEAN_SCAN;
              end
            end else begin
              state_q <= DC_REFILL_REQ;
            end
          end else if (!wb_hi_held_q) begin
            wb_hi_q      <= wb_way_q ? way1_dout0_cap_q : way0_dout0_cap_q;
            wb_hi_held_q <= 1'b1;
          end
        end

        DC_REFILL_REQ: begin
          if (dmem_req_ready_i) begin
            refill_beat_q    <= 2'd0;
            refill_hi_pend_q <= 1'b0;
            refill_last_q    <= 1'b0;
            refill_err_q     <= 1'b0;
            state_q          <= DC_REFILL_WAIT;
          end
        end

        DC_REFILL_WAIT: begin
          if (!refill_hi_pend_q) begin
            if (dmem_rsp_i.valid) begin
              refill_hi_q      <= dmem_rsp_i.rdata[63:32];
              refill_hi_pend_q <= 1'b1;
              refill_last_q    <= dmem_rsp_i.rlast || (refill_beat_q == 2'd3);
              refill_err_q     <= refill_err_q || dmem_rsp_i.err;
            end
          end else begin
            refill_hi_pend_q <= 1'b0;
            if (refill_last_q) begin
              mshr_done_valid_q <= 1'b1;
              mshr_done_err_q   <= refill_err_q;
              mshr_done_line_q  <= {mshr_tag_q, mshr_set_q};
              state_q           <= DC_IDLE;
            end else begin
              refill_beat_q <= refill_beat_q + 2'd1;
            end
          end
        end

        default: begin
          state_q <= DC_IDLE;
        end
      endcase
    end
  end

  // Unreset tag write (maps cleanly to compact SKY130 dfxtp_2 FFs)
  always_ff @(posedge clk_i) begin
    if ((state_q == DC_REFILL_WAIT) && refill_hi_pend_q && refill_last_q && !refill_err_q) begin
      if (mshr_way_q) begin
        tag_way1_q[mshr_set_q] <= mshr_tag_q;
      end else begin
        tag_way0_q[mshr_set_q] <= mshr_tag_q;
      end
    end
  end

  logic unused_dc_ok;
  assign unused_dc_ok = &{1'b0, wr_req_paddr_i[1:0], amo_paddr_q[31:11], amo_paddr_q[1:0]};

endmodule
