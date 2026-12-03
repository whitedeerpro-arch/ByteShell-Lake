// SPDX-License-Identifier: MIT
// CoreKernel-O2 4 KB 2-Way VIPT Read-Only L1 Instruction Cache
//
// Microarchitecture:
//   - Geometry: 4 KB total, 2 ways x 64 sets x 32 B cache line (2 KB/way <= 4 KB page -> zero VIPT aliasing).
//   - Indexing: VA[10:5] (6-bit set), VA[4:2] (3-bit word), PA[31:11] (21-bit physical tag).
//   - Data Arrays: 2x core_sram_1rw1r_wrap #(.ADDR_W(9)) (sky130_sram_2kbyte_1rw1r_32x512_8).
//     * F0 Lookup: Port 0 reads word VA[10:2]; Port 1 reads VA[10:2]+1 (when VA[4:2] != 3'b111)
//       delivering a 64-bit aligned/unaligned dual-word window in 1 cycle.
//     * Refill Write: Port 0 writes incoming 64-bit beats unpacked over 2 cycles (low32 then high32)
//       with mem_rsp_ready_o backpressure, guaranteeing zero Port 0 / Port 1 conflict.
//   - OpenRAM Half-Cycle Timing Rule (STRICTLY ENFORCED):
//     * Both ways' dout0_o/dout1_o are captured unconditionally on posedge clk (F1 -> F2) with
//       ZERO combinational logic before the capture flops.
//     * Tag compare & way-hit execute in parallel in F1; 2:1 way-mux executes in F2.
//   - Tag Arrays: 2 x 64 x 21-bit flip-flops WITHOUT async reset (dfxtp_2); only 128 valid bits
//     and 64 PLRU bits reset on rst_ni; valid bits clear in 1 cycle on fencei_inv_i.
//   - Speculative kill_i: drops in-flight lookup/response immediately; drains any already-issued
//     external bus refill cleanly without returning stale data to IFU.
//   - Uncached / BootROM (req_uncached_i || !req_pa_i[31]): bypasses cache refill and issues a
//     single 32-bit word read (burst=0) on mem_req_o, returning data via the same response path.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_mem_defs.svh"

module core_icache (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            kill_i,
  input  logic            fencei_inv_i,
  output logic            fencei_done_o,

  // F0 Fetch Lookup Request (from core_ifu)
  input  logic            req_valid_i,
  output logic            req_ready_o,
  input  logic [31:0]     req_va_i,
  input  logic [31:0]     req_pa_i,
  input  logic            req_uncached_i,

  // F2 Fetch Response (to core_ifu)
  output logic            rsp_valid_o,
  output logic [63:0]     rsp_data64_o,
  output logic            rsp_word1_valid_o,
  output logic            rsp_err_o,

  // Physical 64-bit Burst / Single-Word Memory Bus (to core_bus_xbar)
  output mem_burst_req_t  mem_req_o,
  input  logic            mem_req_ready_i,
  input  mem_burst_rsp_t  mem_rsp_i,
  output logic            mem_rsp_ready_o,

  // Timing-Safe MBIST Sideband (2x 2KB OpenRAM Data Arrays: Way 0, Way 1)
  input  logic            mbist_en_i,
  input  logic            mbist_csb0_i,
  input  logic            mbist_web0_i,
  input  logic [3:0]      mbist_wmask0_i,
  input  logic [8:0]      mbist_addr0_i,
  input  logic [31:0]     mbist_din0_i,
  input  logic            mbist_csb1_i,
  input  logic [8:0]      mbist_addr1_i,
  input  logic            mbist_rd_p1_i,
  output logic [1:0][31:0] mbist_rdata_o
);

  localparam int SETS  = CORE_ICACHE_SETS;  // 64
  localparam int IDX_W = CORE_ICACHE_IDX_W; // 6
  localparam int TAG_W = 21;                // PA[31:11]

  typedef enum logic [2:0] {
    IC_LOOKUP      = 3'd0,
    IC_REFILL_REQ  = 3'd1,
    IC_REFILL_WAIT = 3'd2,
    IC_UNC_REQ     = 3'd3,
    IC_UNC_WAIT    = 3'd4
  } ic_state_e;

  // --------------------------------------------------------------------------
  // State, Tag, Valid, and Replacement Storage
  // --------------------------------------------------------------------------
  ic_state_e              state_q;
  logic [SETS-1:0]        valid_way0_q;
  logic [SETS-1:0]        valid_way1_q;
  logic [SETS-1:0]        repl_q;

  // Tag arrays omit async reset so SKY130A maps them to compact dfxtp_2 FFs
  logic [TAG_W-1:0]       tag_way0_q [0:SETS-1];
  logic [TAG_W-1:0]       tag_way1_q [0:SETS-1];

  // F1 pipeline registers (captured at F0 -> F1 posedge; compact bit-slices)
  logic                   f1_valid_q;
  logic [8:0]             f1_va_idx_q;   // VA[10:2] = {set[5:0], word[2:0]}
  logic [29:0]            f1_pa_w_q;     // PA[31:2]
  logic                   f1_uncached_q;

  // F2 pipeline registers (captured at F1 -> F2 posedge)
  // Replicate f2_hit_way_q (4x) & f2_use_buf_q (2x) to cut 64-bit way-mux fanout!
  logic                   f2_valid_q;
  (* keep *) logic        f2_hit_way_q0;
  (* keep *) logic        f2_hit_way_q1;
  (* keep *) logic        f2_hit_way_q2;
  (* keep *) logic        f2_hit_way_q3;
  logic                   f2_word1_valid_q;
  logic                   f2_err_q;
  (* keep *) logic        f2_use_buf_q0;
  (* keep *) logic        f2_use_buf_q1;

  // Unconditional OpenRAM capture flops (ZERO combinational logic after dout!)
  logic [31:0]            w0_dout0_raw;
  logic [31:0]            w0_dout1_raw;
  logic [31:0]            w1_dout0_raw;
  logic [31:0]            w1_dout1_raw;
  logic [31:0]            w0_d0_f2_q;
  logic [31:0]            w0_d1_f2_q;
  logic [31:0]            w1_d0_f2_q;
  logic [31:0]            w1_d1_f2_q;

  // Miss / Uncached transaction registers
  logic [8:0]             miss_va_idx_q; // VA[10:2]
  logic [29:0]            miss_pa_w_q;   // PA[31:2]
  logic                   miss_way_q;
  logic                   miss_killed_q;
  logic                   req_sent_q;
  logic                   miss_err_q;
  logic [1:0]             beat_cnt_q;
  logic                   write_hi_q;
  logic                   refill_last_q;
  logic [31:0]            refill_hi_q;
  logic [31:0]            refill_rsp_d0_q;
  logic [31:0]            refill_rsp_d1_q;

  // FENCE.I invalidation tracking
  logic                   fencei_pend_q;
  logic                   fencei_done_q;

  // --------------------------------------------------------------------------
  // Combinational Decode: F0 Request, F1 Tag Compare, SRAM Controls, Bus I/F
  // --------------------------------------------------------------------------
  logic                   fencei_trigger;
  logic                   f0_is_uncached;
  logic [IDX_W-1:0]       f0_set;
  logic [2:0]             f0_word0;
  logic [2:0]             f0_word1;
  logic                   f0_has_word1;

  logic [IDX_W-1:0]       f1_set;
  logic [2:0]             f1_word0;
  logic [TAG_W-1:0]       f1_tag;
  logic                   f1_hit0;
  logic                   f1_hit1;
  logic                   f1_hit;
  logic                   f1_need_service;
  logic                   f1_victim_way;

  logic [IDX_W-1:0]       miss_set;
  logic [TAG_W-1:0]       miss_tag;
  logic [2:0]             miss_word0;
  logic [2:0]             miss_word1;
  logic                   miss_has_word1;
  logic [2:0]             beat_word_lo;
  logic [2:0]             beat_word_hi;

  logic                   accept_f0;

  // SRAM control signals for Way 0 & Way 1
  logic                   w0_csb0, w0_web0, w0_csb1;
  logic                   w1_csb0, w1_web0, w1_csb1;
  logic [8:0]             sram_addr0;
  logic [8:0]             sram_addr1;
  logic [31:0]            sram_din0;

  // Explicitly sink unused upper VA / sub-word PA bits for Verilator -Wall hygiene
  logic                   unused_addr_bits;
  assign unused_addr_bits = &{1'b0, req_va_i[31:11], req_va_i[1:0], req_pa_i[1:0]};

  assign fencei_trigger = fencei_inv_i && !fencei_done_q;
  assign fencei_done_o  = fencei_done_q;

  // F0 request decode
  assign f0_is_uncached = req_uncached_i || !req_pa_i[31];
  assign f0_set         = req_va_i[10:5];
  assign f0_word0       = req_va_i[4:2];
  assign f0_word1       = req_va_i[4:2] + 3'd1;
  assign f0_has_word1   = (req_va_i[4:2] != 3'b111);

  // F1 tag comparison (parallel with OpenRAM read)
  assign f1_set          = f1_va_idx_q[8:3];
  assign f1_word0        = f1_va_idx_q[2:0];
  assign f1_tag          = f1_pa_w_q[29:9];  // PA[31:11]
  assign f1_hit0         = valid_way0_q[f1_set] && (tag_way0_q[f1_set] == f1_tag);
  assign f1_hit1         = valid_way1_q[f1_set] && (tag_way1_q[f1_set] == f1_tag);
  assign f1_hit          = !f1_uncached_q && (f1_hit0 || f1_hit1);
  assign f1_need_service = f1_valid_q && !f1_hit;

  // Fill invalid way first, then use 2-way LRU bit
  always_comb begin
    if (!valid_way0_q[f1_set]) begin
      f1_victim_way = 1'b0;
    end else if (!valid_way1_q[f1_set]) begin
      f1_victim_way = 1'b1;
    end else begin
      f1_victim_way = repl_q[f1_set];
    end
  end

  // Miss / Refill address fields
  assign miss_set       = miss_va_idx_q[8:3];
  assign miss_word0     = miss_va_idx_q[2:0];
  assign miss_word1     = miss_va_idx_q[2:0] + 3'd1;
  assign miss_has_word1 = (miss_va_idx_q[2:0] != 3'b111);
  assign miss_tag       = miss_pa_w_q[29:9]; // PA[31:11]
  assign beat_word_lo   = {beat_cnt_q, 1'b0};
  assign beat_word_hi   = {beat_cnt_q, 1'b1};

  // req_ready_o intentionally does NOT depend on kill_i or req_valid_i (zero comb loop)
  assign req_ready_o    = (state_q == IC_LOOKUP) && !f1_need_service &&
                          !fencei_trigger && !fencei_pend_q;
  assign accept_f0      = req_valid_i && req_ready_o && !kill_i;

  // --------------------------------------------------------------------------
  // OpenRAM Port Control (F0 Read vs Refill Write)
  // --------------------------------------------------------------------------
  always_comb begin
    w0_csb0    = 1'b1;
    w0_web0    = 1'b1;
    w0_csb1    = 1'b1;
    w1_csb0    = 1'b1;
    w1_web0    = 1'b1;
    w1_csb1    = 1'b1;
    sram_addr0 = {f0_set, f0_word0};
    sram_addr1 = {f0_set, f0_word1};
    sram_din0  = 32'd0;

    if (state_q == IC_LOOKUP) begin
      // Speculative read on lookup (no dependence on F1 tag compare -> short setup path!)
      if (req_valid_i && !f0_is_uncached) begin
        w0_csb0 = 1'b0;
        w0_web0 = 1'b1;
        w1_csb0 = 1'b0;
        w1_web0 = 1'b1;
        if (f0_has_word1) begin
          w0_csb1 = 1'b0;
          w1_csb1 = 1'b0;
        end
      end
    end else if (state_q == IC_REFILL_WAIT) begin
      if (write_hi_q) begin
        sram_addr0 = {miss_set, beat_word_hi};
        sram_din0  = refill_hi_q;
        if (!miss_way_q) begin
          w0_csb0 = 1'b0;
          w0_web0 = 1'b0;
        end else begin
          w1_csb0 = 1'b0;
          w1_web0 = 1'b0;
        end
      end else if (mem_rsp_i.valid) begin
        sram_addr0 = {miss_set, beat_word_lo};
        sram_din0  = mem_rsp_i.rdata[31:0];
        if (!miss_way_q) begin
          w0_csb0 = 1'b0;
          w0_web0 = 1'b0;
        end else begin
          w1_csb0 = 1'b0;
          w1_web0 = 1'b0;
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // 2x 2 KB SKY130 OpenRAM 1RW1R Data Arrays (512 x 32b per way)
  // --------------------------------------------------------------------------
  logic [31:0]            w0_mbist_d0_q;
  logic [31:0]            w0_mbist_d1_q;
  logic [31:0]            w1_mbist_d0_q;
  logic [31:0]            w1_mbist_d1_q;

  core_sram_1rw1r_wrap #(.ADDR_W(9)) u_way0_sram (
    .clk_i           (clk_i),
    .csb0_i          (w0_csb0),
    .web0_i          (w0_web0),
    .wmask0_i        (4'hF),
    .addr0_i         (sram_addr0),
    .din0_i          (sram_din0),
    .dout0_o         (w0_dout0_raw),
    .csb1_i          (w0_csb1),
    .addr1_i         (sram_addr1),
    .dout1_o         (w0_dout1_raw),
    .mbist_en_i      (mbist_en_i),
    .mbist_csb0_i    (mbist_csb0_i),
    .mbist_web0_i    (mbist_web0_i),
    .mbist_wmask0_i  (mbist_wmask0_i),
    .mbist_addr0_i   (mbist_addr0_i),
    .mbist_din0_i    (mbist_din0_i),
    .mbist_csb1_i    (mbist_csb1_i),
    .mbist_addr1_i   (mbist_addr1_i),
    .mbist_dout0_q_o (w0_mbist_d0_q),
    .mbist_dout1_q_o (w0_mbist_d1_q)
  );

  core_sram_1rw1r_wrap #(.ADDR_W(9)) u_way1_sram (
    .clk_i           (clk_i),
    .csb0_i          (w1_csb0),
    .web0_i          (w1_web0),
    .wmask0_i        (4'hF),
    .addr0_i         (sram_addr0),
    .din0_i          (sram_din0),
    .dout0_o         (w1_dout0_raw),
    .csb1_i          (w1_csb1),
    .addr1_i         (sram_addr1),
    .dout1_o         (w1_dout1_raw),
    .mbist_en_i      (mbist_en_i),
    .mbist_csb0_i    (mbist_csb0_i),
    .mbist_web0_i    (mbist_web0_i),
    .mbist_wmask0_i  (mbist_wmask0_i),
    .mbist_addr0_i   (mbist_addr0_i),
    .mbist_din0_i    (mbist_din0_i),
    .mbist_csb1_i    (mbist_csb1_i),
    .mbist_addr1_i   (mbist_addr1_i),
    .mbist_dout0_q_o (w1_mbist_d0_q),
    .mbist_dout1_q_o (w1_mbist_d1_q)
  );

  // Post-capture-flop MBIST readback port select (full clock-cycle timing budget!)
  assign mbist_rdata_o[0] = mbist_rd_p1_i ? w0_mbist_d1_q : w0_mbist_d0_q;
  assign mbist_rdata_o[1] = mbist_rd_p1_i ? w1_mbist_d1_q : w1_mbist_d0_q;

  // MANDATORY OpenRAM Half-Cycle Capture: ZERO combinational logic after dout0/dout1!
  always_ff @(posedge clk_i) begin
    w0_d0_f2_q <= w0_dout0_raw;
    w0_d1_f2_q <= w0_dout1_raw;
    w1_d0_f2_q <= w1_dout0_raw;
    w1_d1_f2_q <= w1_dout1_raw;
  end

  // --------------------------------------------------------------------------
  // F2 Way-Mux & Registered Response Output (no comb kill_i -> rsp_valid_o!)
  // --------------------------------------------------------------------------
  logic [63:0] hit_data64;
  assign hit_data64[15:0]  = f2_hit_way_q0 ? w1_d0_f2_q[15:0]  : w0_d0_f2_q[15:0];
  assign hit_data64[31:16] = f2_hit_way_q1 ? w1_d0_f2_q[31:16] : w0_d0_f2_q[31:16];
  assign hit_data64[47:32] = f2_hit_way_q2 ? w1_d1_f2_q[15:0]  : w0_d1_f2_q[15:0];
  assign hit_data64[63:48] = f2_hit_way_q3 ? w1_d1_f2_q[31:16] : w0_d1_f2_q[31:16];
  assign rsp_valid_o       = f2_valid_q;
  assign rsp_data64_o[31:0]  = f2_use_buf_q0 ? refill_rsp_d0_q : hit_data64[31:0];
  assign rsp_data64_o[63:32] = f2_use_buf_q1 ? refill_rsp_d1_q : hit_data64[63:32];
  assign rsp_word1_valid_o = f2_word1_valid_q;
  assign rsp_err_o         = f2_err_q;

  // --------------------------------------------------------------------------
  // External Memory Bus Request / Response Handshake
  // --------------------------------------------------------------------------
  always_comb begin
    mem_req_o       = '0;
    mem_rsp_ready_o = 1'b0;

    if (state_q == IC_REFILL_REQ) begin
      mem_req_o.valid = req_sent_q || (!kill_i && !fencei_trigger && !fencei_pend_q);
      mem_req_o.we    = 1'b0;
      mem_req_o.burst = 1'b1;
      mem_req_o.addr  = {miss_pa_w_q[29:3], 5'b00000};
    end else if (state_q == IC_UNC_REQ) begin
      mem_req_o.valid = req_sent_q || (!kill_i && !fencei_trigger && !fencei_pend_q);
      mem_req_o.we    = 1'b0;
      mem_req_o.burst = 1'b0;
      mem_req_o.addr  = {miss_pa_w_q, 2'b00};
    end else if (state_q == IC_REFILL_WAIT) begin
      mem_rsp_ready_o = !write_hi_q;
    end else if (state_q == IC_UNC_WAIT) begin
      mem_rsp_ready_o = 1'b1;
    end
  end

  // --------------------------------------------------------------------------
  // Sequential Control & Valid/PLRU FSM (async reset)
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q        <= IC_LOOKUP;
      valid_way0_q   <= {SETS{1'b0}};
      valid_way1_q   <= {SETS{1'b0}};
      f1_valid_q     <= 1'b0;
      f2_valid_q     <= 1'b0;
      miss_killed_q  <= 1'b0;
      req_sent_q     <= 1'b0;
      miss_err_q     <= 1'b0;
      beat_cnt_q     <= 2'd0;
      write_hi_q     <= 1'b0;
      refill_last_q  <= 1'b0;
      fencei_pend_q  <= 1'b0;
      fencei_done_q  <= 1'b0;
    end else begin
      // Default: single-cycle fencei_done_q pulse & clear f2_valid_q unless driven below
      fencei_done_q <= 1'b0;
      f2_valid_q    <= 1'b0;

      // Global FENCE.I invalidation request handling
      if (fencei_trigger) begin
        valid_way0_q <= {SETS{1'b0}};
        valid_way1_q <= {SETS{1'b0}};
        if (state_q == IC_LOOKUP) begin
          f1_valid_q    <= 1'b0;
          f2_valid_q    <= 1'b0;
          fencei_pend_q <= 1'b0;
          fencei_done_q <= 1'b1;
        end else begin
          // Refill or uncached read already on external bus: drain cleanly before done
          fencei_pend_q <= 1'b1;
          miss_killed_q <= 1'b1;
        end
      end

      case (state_q)
        IC_LOOKUP: begin
          if (fencei_trigger || fencei_pend_q) begin
            f1_valid_q <= 1'b0;
            if (fencei_pend_q) begin
              fencei_pend_q <= 1'b0;
              fencei_done_q <= 1'b1;
            end
          end else if (kill_i) begin
            // Speculative kill flushes F0 & F1 immediately without launching a miss
            f1_valid_q <= 1'b0;
            f2_valid_q <= 1'b0;
          end else if (f1_need_service) begin
            // F1 missed or is uncached -> transition to bus service (F0 held by req_ready_o=0)
            f1_valid_q    <= 1'b0;
            miss_killed_q <= 1'b0;
            req_sent_q    <= 1'b0;
            miss_err_q    <= 1'b0;
            beat_cnt_q    <= 2'd0;
            write_hi_q    <= 1'b0;
            refill_last_q <= 1'b0;
            if (f1_uncached_q) begin
              state_q <= IC_UNC_REQ;
            end else begin
              state_q <= IC_REFILL_REQ;
            end
          end else begin
            // Normal pipelined hit / idle cycle
            if (f1_valid_q) begin
              f2_valid_q <= 1'b1;
            end
            f1_valid_q <= accept_f0;
          end
        end

        IC_REFILL_REQ: begin
          if (!req_sent_q && (fencei_trigger || fencei_pend_q)) begin
            state_q       <= IC_LOOKUP;
            fencei_pend_q <= 1'b0;
            fencei_done_q <= 1'b1;
          end else if (!req_sent_q && kill_i) begin
            // Speculative kill on 1st cycle in IC_REFILL_REQ (before valid asserted) -> abort cleanly!
            state_q <= IC_LOOKUP;
          end else begin
            if (kill_i) begin
              miss_killed_q <= 1'b1;
            end
            if (mem_req_ready_i) begin
              state_q       <= IC_REFILL_WAIT;
              req_sent_q    <= 1'b0;
              beat_cnt_q    <= 2'd0;
              write_hi_q    <= 1'b0;
              refill_last_q <= 1'b0;
            end else begin
              // Lock valid=1 until handshake completes (strict AXI valid-ready stability!)
              req_sent_q    <= 1'b1;
            end
          end
        end

        IC_REFILL_WAIT: begin
          if (kill_i) begin
            miss_killed_q <= 1'b1;
          end

          if (!write_hi_q) begin
            if (mem_rsp_i.valid) begin
              write_hi_q    <= 1'b1;
              miss_err_q    <= miss_err_q | mem_rsp_i.err;
              refill_last_q <= mem_rsp_i.rlast || (beat_cnt_q == 2'd3);
            end
          end else begin
            // High word written to OpenRAM this cycle
            write_hi_q <= 1'b0;
            if (refill_last_q) begin
              state_q <= IC_LOOKUP;
              // Install cache line if bus had no error and no FENCE.I invalidated it;
              // on miss_err_q, explicitly invalidate victim way whose OpenRAM was overwritten!
              if (!miss_err_q && !fencei_pend_q && !fencei_trigger) begin
                if (!miss_way_q) begin
                  valid_way0_q[miss_set] <= 1'b1;
                end else begin
                  valid_way1_q[miss_set] <= 1'b1;
                end
              end else if (miss_err_q) begin
                if (!miss_way_q) begin
                  valid_way0_q[miss_set] <= 1'b0;
                end else begin
                  valid_way1_q[miss_set] <= 1'b0;
                end
              end
              if (fencei_pend_q || fencei_trigger) begin
                fencei_pend_q <= 1'b0;
                fencei_done_q <= 1'b1;
              end
              // Return response directly to F2 unless speculatively killed or invalidated
              if (!miss_killed_q && !kill_i && !fencei_pend_q && !fencei_trigger) begin
                f2_valid_q <= 1'b1;
              end
            end else begin
              beat_cnt_q <= beat_cnt_q + 2'd1;
            end
          end
        end

        IC_UNC_REQ: begin
          if (!req_sent_q && (fencei_trigger || fencei_pend_q)) begin
            state_q       <= IC_LOOKUP;
            fencei_pend_q <= 1'b0;
            fencei_done_q <= 1'b1;
          end else if (!req_sent_q && kill_i) begin
            // Speculative kill on 1st cycle in IC_UNC_REQ (before valid asserted) -> abort cleanly!
            state_q <= IC_LOOKUP;
          end else begin
            if (kill_i) begin
              miss_killed_q <= 1'b1;
            end
            if (mem_req_ready_i) begin
              state_q    <= IC_UNC_WAIT;
              req_sent_q <= 1'b0;
            end else begin
              req_sent_q <= 1'b1;
            end
          end
        end

        IC_UNC_WAIT: begin
          if (kill_i) begin
            miss_killed_q <= 1'b1;
          end
          if (mem_rsp_i.valid) begin
            state_q <= IC_LOOKUP;
            if (fencei_pend_q || fencei_trigger) begin
              fencei_pend_q <= 1'b0;
              fencei_done_q <= 1'b1;
            end
            if (!miss_killed_q && !kill_i && !fencei_pend_q && !fencei_trigger) begin
              f2_valid_q <= 1'b1;
            end
          end
        end

        default: begin
          state_q <= IC_LOOKUP;
        end
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // Payload & Tag Registers (NO async reset -> compact SKY130A dfxtp_2 FFs)
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    case (state_q)
      IC_LOOKUP: begin
        if (!fencei_trigger && !fencei_pend_q && !kill_i) begin
          if (f1_need_service) begin
            miss_va_idx_q <= f1_va_idx_q;
            miss_pa_w_q   <= f1_pa_w_q;
            miss_way_q    <= f1_victim_way;
          end else begin
            if (f1_valid_q) begin
              repl_q[f1_set]   <= ~f1_hit1;
              f2_hit_way_q0    <= f1_hit1;
              f2_hit_way_q1    <= f1_hit1;
              f2_hit_way_q2    <= f1_hit1;
              f2_hit_way_q3    <= f1_hit1;
              f2_word1_valid_q <= (f1_word0 != 3'b111);
              f2_err_q         <= 1'b0;
              f2_use_buf_q0    <= 1'b0;
              f2_use_buf_q1    <= 1'b0;
            end
            if (accept_f0) begin
              f1_va_idx_q   <= req_va_i[10:2];
              f1_pa_w_q     <= req_pa_i[31:2];
              f1_uncached_q <= f0_is_uncached;
            end
          end
        end
      end

      IC_REFILL_WAIT: begin
        if (!write_hi_q && mem_rsp_i.valid) begin
          refill_hi_q <= mem_rsp_i.rdata[63:32];
          if (miss_word0 == beat_word_lo) begin
            refill_rsp_d0_q <= mem_rsp_i.rdata[31:0];
          end else if (miss_word0 == beat_word_hi) begin
            refill_rsp_d0_q <= mem_rsp_i.rdata[63:32];
          end
          if (miss_has_word1) begin
            if (miss_word1 == beat_word_lo) begin
              refill_rsp_d1_q <= mem_rsp_i.rdata[31:0];
            end else if (miss_word1 == beat_word_hi) begin
              refill_rsp_d1_q <= mem_rsp_i.rdata[63:32];
            end
          end
        end else if (write_hi_q && refill_last_q) begin
          if (!miss_err_q && !fencei_pend_q && !fencei_trigger) begin
            if (!miss_way_q) begin
              tag_way0_q[miss_set] <= miss_tag;
            end else begin
              tag_way1_q[miss_set] <= miss_tag;
            end
            repl_q[miss_set] <= ~miss_way_q;
          end
          f2_word1_valid_q <= miss_has_word1;
          f2_err_q         <= miss_err_q;
          f2_use_buf_q0    <= 1'b1;
          f2_use_buf_q1    <= 1'b1;
        end
      end

      IC_UNC_WAIT: begin
        if (mem_rsp_i.valid) begin
          refill_rsp_d0_q  <= miss_pa_w_q[0] ? mem_rsp_i.rdata[63:32] : mem_rsp_i.rdata[31:0];
          refill_rsp_d1_q  <= 32'd0;
          f2_word1_valid_q <= 1'b0;
          f2_err_q         <= mem_rsp_i.err;
          f2_use_buf_q0    <= 1'b1;
          f2_use_buf_q1    <= 1'b1;
        end
      end

      default: begin
      end
    endcase
  end

`ifndef SYNTHESIS
  // Architectural sanity assertion: both ways must never simultaneously hold the same tag
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // nothing to check during reset
    end else if (state_q == IC_LOOKUP && f1_valid_q && !f1_uncached_q) begin
      if (f1_hit0 && f1_hit1) begin
        $fatal(1, "core_icache: duplicate tag hit in both ways for set=%0d tag=0x%06x",
               f1_set, f1_tag);
      end
    end
  end
`endif

endmodule
