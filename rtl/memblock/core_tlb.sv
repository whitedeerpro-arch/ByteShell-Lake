// SPDX-License-Identifier: MIT
// CoreKernel-O2 Parameterized Fully-Associative Sv32 TLB (L1 iTLB / L1 dTLB)
//
// Features:
//   - Parameterized capacity: supports ENTRIES = 0 (uncached bypass mode for
//     ablation), 2, 4, 8, 16 (or any non-negative integer).
//   - 0-cycle combinational lookup hit, 1.0 lookup/cycle throughput (1-cycle II).
//   - 4 KiB page priority over 4 MiB superpage; 9-bit ASID + Global (G) bit.
//   - Live CSR permission checks directly from csr_live_i (zero latency on
//     satp / priv / MPRV / SUM / MXR updates, zero spurious TLB flushes).
//   - T1-10 Optimizations:
//       * Dedup-on-refill invalidates any overlapping entry (matching G/ASID/VPN/size)
//         so hit_4k_vec and hit_4m_vec are mathematically guaranteed at-most-one-hot.
//       * Balanced parallel 1-hot AND-OR muxes eliminate 8/16-step serial priority loops.
//       * Drops constant V/A bits (always 1 on refill) and R/W/D in iTLB (-72 FFs).
//   - Single-cycle 4-scope SFENCE.VMA (ALL, ASID, VADDR, VADDR_ASID) per
//     RISC-V Privileged Spec v1.12 Section 4.2.1.
//   - Yosys 0.38 + Verilator 4.028 + VCS 2018.09 triple-tool compatible.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_tlb #(
  parameter int ENTRIES = 16,
  parameter bit IS_DATA = 1'b1
) (
  input  logic                      clk_i,
  input  logic                      rst_ni,

  // Live architectural CSR state
  input  csr_live_t                 csr_live_i,

  // Combinational lookup request (0-cycle hit)
  input  logic                      req_valid_i,
  input  logic [31:0]               req_vaddr_i,
  input  logic                      req_is_store_i,

  // Combinational lookup response
  output logic                      rsp_hit_o,
  output logic [31:0]               rsp_paddr_o,
  output logic                      rsp_fault_o,
  output logic                      rsp_need_rewalk_o,

  // PTW refill port (ignored if ENTRIES == 0, V == 0, A == 0, or concurrent SFENCE)
  input  logic                      refill_valid_i,
  input  logic [19:0]               refill_vpn_i,
  input  logic [19:0]               refill_ppn_i,
  input  logic [CORE_ASID_W-1:0]    refill_asid_i,
  input  logic                      refill_is_super_i,
  input  logic [7:0]                refill_flags_i,   // {D, A, G, U, X, W, R, V}

  // Single-cycle 4-scope SFENCE.VMA invalidation
  input  logic                      sfence_valid_i,
  input  logic [1:0]                sfence_scope_i,   // sfence_scope_e
  input  logic [CORE_ASID_W-1:0]    sfence_asid_i,
  input  logic [19:0]               sfence_vaddr_i    // VPN[31:12]
);

  // Live translation enable & effective privilege
  logic [1:0]             eff_priv;
  logic                   satp_mode;
  logic [CORE_ASID_W-1:0] satp_asid;
  logic                   xlate_en;

  assign satp_mode = csr_live_i.satp[31];
  assign satp_asid = csr_live_i.satp[30:22];
  assign eff_priv  = IS_DATA ? (csr_live_i.mprv ? csr_live_i.mpp : csr_live_i.priv)
                             : csr_live_i.priv;
  assign xlate_en  = (eff_priv != PRIV_M) && satp_mode;

  generate
    if (ENTRIES == 0) begin : gen_uncached_bypass
      // Uncached ablation mode: BARE/M-mode bypasses in 0 cycles; Sv32 always misses to PTW.
      logic unused_bypass_ok;
      assign unused_bypass_ok = &{
        1'b0, clk_i, rst_ni, req_is_store_i, satp_asid,
        csr_live_i, refill_valid_i, refill_vpn_i, refill_ppn_i,
        refill_asid_i, refill_is_super_i, refill_flags_i,
        sfence_valid_i, sfence_scope_i, sfence_asid_i, sfence_vaddr_i
      };

      always_comb begin
        rsp_paddr_o       = req_vaddr_i;
        rsp_hit_o         = req_valid_i && !xlate_en;
        rsp_fault_o       = 1'b0;
        rsp_need_rewalk_o = 1'b0;
      end
    end else begin : gen_fa_tlb
      localparam int PTR_W = (ENTRIES > 1) ? $clog2(ENTRIES) : 1;

      // Valid bits & RR ptr reset asynchronously; payloads omit reset (compact SKY130 dfxtp).
      // T1-10: V and A are always 1 on refill (never stored); R/W/D are only stored for dTLB!
      logic [ENTRIES-1:0]     valid_q;
      logic [19:0]            vpn_q      [0:ENTRIES-1];
      logic [19:0]            ppn_q      [0:ENTRIES-1];
      logic [CORE_ASID_W-1:0] asid_q     [0:ENTRIES-1];
      logic [ENTRIES-1:0]     is_super_q;
      logic [ENTRIES-1:0]     flag_g_q;
      logic [ENTRIES-1:0]     flag_u_q;
      logic [ENTRIES-1:0]     flag_x_q;
      logic [PTR_W-1:0]       rr_ptr_q;

      // Optional data-only permission bits (pruned completely for IS_DATA==0 iTLB -> -40 FFs)
      logic [ENTRIES-1:0]     ent_r;
      logic [ENTRIES-1:0]     ent_w;
      logic [ENTRIES-1:0]     ent_d;

      logic                   refill_allow;
      logic [PTR_W-1:0]       alloc_idx;

      if (IS_DATA) begin : gen_data_flags
        logic [ENTRIES-1:0] flag_r_q;
        logic [ENTRIES-1:0] flag_w_q;
        logic [ENTRIES-1:0] flag_d_q;

        always_ff @(posedge clk_i) begin
          if (refill_allow) begin
            flag_r_q[alloc_idx] <= refill_flags_i[1];
            flag_w_q[alloc_idx] <= refill_flags_i[2];
            flag_d_q[alloc_idx] <= refill_flags_i[7];
          end
        end

        assign ent_r = flag_r_q;
        assign ent_w = flag_w_q;
        assign ent_d = flag_d_q;
      end else begin : gen_inst_flags
        assign ent_r = {ENTRIES{1'b0}};
        assign ent_w = {ENTRIES{1'b0}};
        assign ent_d = {ENTRIES{1'b0}};
      end

      // ----------------------------------------------------------------------
      // 1. Combinational CAM Lookup (Parallel 1-Hot AND-OR Trees, 4 KiB > 4 MiB)
      // ----------------------------------------------------------------------
      logic [ENTRIES-1:0] hit_4k_vec;
      logic [ENTRIES-1:0] hit_4m_vec;
      logic               any_hit_4k;
      logic               any_hit_4m;
      logic               cam_hit;
      logic               sel_is_super;
      logic [19:0]        sel_ppn;
      logic               sel_r, sel_w, sel_x, sel_u, sel_d;

      always_comb begin
        logic [19:0] ppn_4k, ppn_4m;
        logic        r_4k, w_4k, x_4k, u_4k, d_4k;
        logic        r_4m, w_4m, x_4m, u_4m, d_4m;

        hit_4k_vec = {ENTRIES{1'b0}};
        hit_4m_vec = {ENTRIES{1'b0}};

        for (int i = 0; i < ENTRIES; i = i + 1) begin
          logic asid_ok;
          logic vpn1_ok;
          logic vpn0_ok;
          asid_ok = flag_g_q[i] || (asid_q[i] == satp_asid);
          vpn1_ok = (vpn_q[i][19:10] == req_vaddr_i[31:22]);
          vpn0_ok = (vpn_q[i][9:0]   == req_vaddr_i[21:12]);

          hit_4k_vec[i] = valid_q[i] && asid_ok && !is_super_q[i] && vpn1_ok && vpn0_ok;
          hit_4m_vec[i] = valid_q[i] && asid_ok &&  is_super_q[i] && vpn1_ok;
        end

        any_hit_4k   = |hit_4k_vec;
        any_hit_4m   = |hit_4m_vec;
        cam_hit      = any_hit_4k || any_hit_4m;
        sel_is_super = !any_hit_4k && any_hit_4m;

        // Dedup-on-refill guarantees hit_4k_vec & hit_4m_vec are strictly at-most-one-hot!
        ppn_4k = 20'd0; ppn_4m = 20'd0;
        r_4k = 1'b0; w_4k = 1'b0; x_4k = 1'b0; u_4k = 1'b0; d_4k = 1'b0;
        r_4m = 1'b0; w_4m = 1'b0; x_4m = 1'b0; u_4m = 1'b0; d_4m = 1'b0;

        for (int i = 0; i < ENTRIES; i = i + 1) begin
          ppn_4k = ppn_4k | ({20{hit_4k_vec[i]}} & ppn_q[i]);
          ppn_4m = ppn_4m | ({20{hit_4m_vec[i]}} & ppn_q[i]);
          r_4k   = r_4k | (hit_4k_vec[i] & ent_r[i]);
          w_4k   = w_4k | (hit_4k_vec[i] & ent_w[i]);
          x_4k   = x_4k | (hit_4k_vec[i] & flag_x_q[i]);
          u_4k   = u_4k | (hit_4k_vec[i] & flag_u_q[i]);
          d_4k   = d_4k | (hit_4k_vec[i] & ent_d[i]);
          r_4m   = r_4m | (hit_4m_vec[i] & ent_r[i]);
          w_4m   = w_4m | (hit_4m_vec[i] & ent_w[i]);
          x_4m   = x_4m | (hit_4m_vec[i] & flag_x_q[i]);
          u_4m   = u_4m | (hit_4m_vec[i] & flag_u_q[i]);
          d_4m   = d_4m | (hit_4m_vec[i] & ent_d[i]);
        end

        sel_ppn = any_hit_4k ? ppn_4k : ppn_4m;
        sel_r   = any_hit_4k ? r_4k   : r_4m;
        sel_w   = any_hit_4k ? w_4k   : w_4m;
        sel_x   = any_hit_4k ? x_4k   : x_4m;
        sel_u   = any_hit_4k ? u_4k   : u_4m;
        sel_d   = any_hit_4k ? d_4k   : d_4m;
      end

      // ----------------------------------------------------------------------
      // 2. Live Sv32 Permission & Software A/D Evaluation
      // ----------------------------------------------------------------------
      logic priv_ok;
      logic rwx_ok;
      logic is_store_eff;
      logic [31:0] xlated_paddr;

      always_comb begin
        is_store_eff = IS_DATA ? req_is_store_i : 1'b0;

        // Privilege check (U vs S with SUM; S-mode NEVER executes U=1 pages regardless of SUM!)
        if (eff_priv == PRIV_U) begin
          priv_ok = sel_u;
        end else begin
          if (IS_DATA) begin
            priv_ok = !sel_u || csr_live_i.sum;
          end else begin
            priv_ok = !sel_u;
          end
        end

        // R/W/X check (with MXR for data loads)
        if (!IS_DATA) begin
          rwx_ok = sel_x;
        end else if (is_store_eff) begin
          rwx_ok = sel_w;
        end else begin
          rwx_ok = sel_r || (csr_live_i.mxr && sel_x);
        end

        if (sel_is_super) begin
          xlated_paddr = {sel_ppn[19:10], req_vaddr_i[21:0]};
        end else begin
          xlated_paddr = {sel_ppn[19:0], req_vaddr_i[11:0]};
        end

        // Response mux (every cached entry is guaranteed V=1 and A=1 by refill_allow)
        rsp_hit_o         = 1'b0;
        rsp_paddr_o       = req_vaddr_i;
        rsp_fault_o       = 1'b0;
        rsp_need_rewalk_o = 1'b0;

        if (req_valid_i) begin
          if (!xlate_en) begin
            // BARE mode or M-mode effective privilege: 0-cycle direct physical pass-through
            rsp_hit_o   = 1'b1;
            rsp_paddr_o = req_vaddr_i;
          end else if (cam_hit) begin
            rsp_paddr_o = xlated_paddr;
            if (IS_DATA && is_store_eff && priv_ok && rwx_ok && !sel_d) begin
              // Cached clean writable page hit by a STORE: treat as miss and trigger PTW re-walk!
              rsp_hit_o         = 1'b0;
              rsp_fault_o       = 1'b0;
              rsp_need_rewalk_o = 1'b1;
            end else begin
              rsp_hit_o         = 1'b1;
              rsp_fault_o       = !(priv_ok && rwx_ok);
              rsp_need_rewalk_o = 1'b0;
            end
          end
        end
      end

      // ----------------------------------------------------------------------
      // 3. Dedup-on-Refill Selection (Overlap Overwrite > Lowest Invalid > RR)
      // ----------------------------------------------------------------------
      logic [ENTRIES-1:0] overlap_vec;
      logic               has_overlap;
      logic               has_invalid;
      logic [PTR_W-1:0]   overlap_idx;
      logic [PTR_W-1:0]   first_inv_idx;
      logic               used_rr;

      // Never install entries with V=0 or A=0, or during a concurrent SFENCE.VMA
      assign refill_allow = refill_valid_i && !sfence_valid_i &&
                            refill_flags_i[0] && refill_flags_i[6];

      always_comb begin
        overlap_vec   = {ENTRIES{1'b0}};
        has_overlap   = 1'b0;
        has_invalid   = 1'b0;
        overlap_idx   = {PTR_W{1'b0}};
        first_inv_idx = {PTR_W{1'b0}};

        for (int i = 0; i < ENTRIES; i = i + 1) begin
          logic vpn_eq;
          logic scope_ovl;
          vpn_eq = (vpn_q[i][19:10] == refill_vpn_i[19:10]) &&
                   (refill_is_super_i || (vpn_q[i][9:0] == refill_vpn_i[9:0]));
          // Any existing entry that could simultaneously match ANY (vpn, asid) with the refill!
          scope_ovl = flag_g_q[i] || refill_flags_i[5] || (asid_q[i] == refill_asid_i);
          overlap_vec[i] = valid_q[i] && (is_super_q[i] == refill_is_super_i) &&
                           vpn_eq && scope_ovl;
        end

        for (int i = ENTRIES - 1; i >= 0; i = i - 1) begin
          if (overlap_vec[i]) begin
            has_overlap = 1'b1;
            overlap_idx = i[PTR_W-1:0];
          end
          if (!valid_q[i]) begin
            has_invalid   = 1'b1;
            first_inv_idx = i[PTR_W-1:0];
          end
        end

        if (has_overlap) begin
          alloc_idx = overlap_idx;
          used_rr   = 1'b0;
        end else if (has_invalid) begin
          alloc_idx = first_inv_idx;
          used_rr   = 1'b0;
        end else begin
          alloc_idx = rr_ptr_q;
          used_rr   = 1'b1;
        end
      end

      // ----------------------------------------------------------------------
      // 4. Single-Cycle 4-Scope SFENCE.VMA Invalidation Mask
      // ----------------------------------------------------------------------
      logic [ENTRIES-1:0] sfence_kill_vec;

      always_comb begin
        sfence_kill_vec = {ENTRIES{1'b0}};
        if (sfence_valid_i) begin
          for (int i = 0; i < ENTRIES; i = i + 1) begin
            logic sf_vpn_hit;
            logic sf_asid_hit;
            logic is_global;

            sf_vpn_hit = (vpn_q[i][19:10] == sfence_vaddr_i[19:10]) &&
                         (is_super_q[i] || (vpn_q[i][9:0] == sfence_vaddr_i[9:0]));
            sf_asid_hit = (asid_q[i] == sfence_asid_i);
            is_global   = flag_g_q[i];

            case (sfence_scope_i)
              SFENCE_ALL:        sfence_kill_vec[i] = 1'b1;
              SFENCE_ASID:       sfence_kill_vec[i] = !is_global && sf_asid_hit;
              SFENCE_VADDR:      sfence_kill_vec[i] = sf_vpn_hit;
              SFENCE_VADDR_ASID: sfence_kill_vec[i] = !is_global && sf_vpn_hit && sf_asid_hit;
              default:           sfence_kill_vec[i] = 1'b1;
            endcase
          end
        end
      end

      // ----------------------------------------------------------------------
      // 5. Sequential State Updates (Reset valid/rr_ptr only; unreset payload)
      // ----------------------------------------------------------------------
      localparam int LAST_INT = ENTRIES - 1;
      localparam int ONE_INT  = 1;
      localparam logic [PTR_W-1:0] LAST_PTR = LAST_INT[PTR_W-1:0];
      localparam logic [PTR_W-1:0] ONE_PTR  = ONE_INT[PTR_W-1:0];

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          valid_q  <= {ENTRIES{1'b0}};
          rr_ptr_q <= {PTR_W{1'b0}};
        end else begin
          if (sfence_valid_i) begin
            valid_q <= valid_q & ~sfence_kill_vec;
          end else if (refill_allow) begin
            // Dedup: invalidate any overlapping entries while installing alloc_idx!
            for (int i = 0; i < ENTRIES; i = i + 1) begin
              if (i[PTR_W-1:0] == alloc_idx) begin
                valid_q[i] <= 1'b1;
              end else if (overlap_vec[i]) begin
                valid_q[i] <= 1'b0;
              end
            end
            if (used_rr) begin
              if (ENTRIES > 1) begin
                if (rr_ptr_q == LAST_PTR) begin
                  rr_ptr_q <= {PTR_W{1'b0}};
                end else begin
                  rr_ptr_q <= rr_ptr_q + ONE_PTR;
                end
              end
            end
          end
        end
      end

      always_ff @(posedge clk_i) begin
        if (refill_allow) begin
          vpn_q[alloc_idx]      <= refill_vpn_i;
          ppn_q[alloc_idx]      <= refill_ppn_i;
          asid_q[alloc_idx]     <= refill_asid_i;
          is_super_q[alloc_idx] <= refill_is_super_i;
          flag_g_q[alloc_idx]   <= refill_flags_i[5];
          flag_u_q[alloc_idx]   <= refill_flags_i[4];
          flag_x_q[alloc_idx]   <= refill_flags_i[3];
        end
      end

`ifndef SYNTHESIS
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          // No-op during reset
        end else if (req_valid_i && xlate_en) begin
          int c4k, c4m;
          c4k = 0;
          c4m = 0;
          for (int i = 0; i < ENTRIES; i = i + 1) begin
            if (hit_4k_vec[i]) c4k = c4k + 1;
            if (hit_4m_vec[i]) c4m = c4m + 1;
          end
          if (c4k > 1 || c4m > 1) begin
            $fatal(1, "core_tlb(IS_DATA=%0d): multi-hit detected c4k=%0d c4m=%0d", IS_DATA, c4k, c4m);
          end
        end
      end
`endif

      logic unused_fa_ok;
      assign unused_fa_ok = &{
        1'b0,
        sel_r, sel_w, sel_d,
        refill_flags_i[7], refill_flags_i[2:1],
        csr_live_i.satp[21:0],
        csr_live_i.tvm, csr_live_i.tw, csr_live_i.tsr,
        csr_live_i.irq_pending, csr_live_i.irq_cause, csr_live_i.irq_to_s
      };
    end
  endgenerate

endmodule
