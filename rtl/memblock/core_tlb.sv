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
//   - Linux software A/D safety:
//       * Refill strictly ignores entries with V=0 or A=0.
//       * STORE hitting cached entry with (A=1, D=0, W=1, priv OK) asserts
//         rsp_need_rewalk_o=1 and rsp_hit_o=0 (miss -> re-walk PTE; if RAM now
//         has D=1, same-key in-place overwrite updates TLB cleanly!).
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
  input  logic [31:0]               sfence_vaddr_i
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

      // Valid bits reset asynchronously; payload arrays omit reset for compact SKY130 dfxtp_2 FFs.
      logic [ENTRIES-1:0]     valid_q;
      logic [19:0]            vpn_q      [0:ENTRIES-1];
      logic [19:0]            ppn_q      [0:ENTRIES-1];
      logic [CORE_ASID_W-1:0] asid_q     [0:ENTRIES-1];
      logic [ENTRIES-1:0]     is_super_q;
      logic [7:0]             flags_q    [0:ENTRIES-1];
      logic [PTR_W-1:0]       rr_ptr_q;

      // ----------------------------------------------------------------------
      // 1. Combinational CAM Lookup (4 KiB priority over 4 MiB superpage)
      // ----------------------------------------------------------------------
      logic [ENTRIES-1:0] hit_4k_vec;
      logic [ENTRIES-1:0] hit_4m_vec;
      logic [ENTRIES-1:0] hit_sel_oh;
      logic               any_hit_4k;
      logic               any_hit_4m;
      logic               cam_hit;
      logic [19:0]        sel_ppn;
      logic               sel_is_super;
      logic [7:0]         sel_flags;

      always_comb begin
        hit_4k_vec = {ENTRIES{1'b0}};
        hit_4m_vec = {ENTRIES{1'b0}};

        for (int i = 0; i < ENTRIES; i = i + 1) begin
          logic asid_ok;
          logic vpn1_ok;
          logic vpn0_ok;
          asid_ok = flags_q[i][5] || (asid_q[i] == satp_asid);
          vpn1_ok = (vpn_q[i][19:10] == req_vaddr_i[31:22]);
          vpn0_ok = (vpn_q[i][9:0]   == req_vaddr_i[21:12]);

          hit_4k_vec[i] = valid_q[i] && asid_ok && !is_super_q[i] && vpn1_ok && vpn0_ok;
          hit_4m_vec[i] = valid_q[i] && asid_ok &&  is_super_q[i] && vpn1_ok;
        end

        any_hit_4k   = |hit_4k_vec;
        any_hit_4m   = |hit_4m_vec;
        cam_hit      = any_hit_4k || any_hit_4m;
        sel_is_super = !any_hit_4k && any_hit_4m;

        // Guarantee strictly one-hot selection (4 KiB priority over 4 MiB) -> balanced AND-OR mux!
        hit_sel_oh = {ENTRIES{1'b0}};
        if (any_hit_4k) begin
          logic found;
          found = 1'b0;
          for (int i = 0; i < ENTRIES; i = i + 1) begin
            if (hit_4k_vec[i] && !found) begin
              hit_sel_oh[i] = 1'b1;
              found         = 1'b1;
            end
          end
        end else if (any_hit_4m) begin
          logic found;
          found = 1'b0;
          for (int i = 0; i < ENTRIES; i = i + 1) begin
            if (hit_4m_vec[i] && !found) begin
              hit_sel_oh[i] = 1'b1;
              found         = 1'b1;
            end
          end
        end

        sel_ppn   = 20'd0;
        sel_flags = 8'd0;
        for (int i = 0; i < ENTRIES; i = i + 1) begin
          sel_ppn   = sel_ppn   | ({20{hit_sel_oh[i]}} & ppn_q[i]);
          sel_flags = sel_flags | ({8{hit_sel_oh[i]}}  & flags_q[i]);
        end
      end

      // ----------------------------------------------------------------------
      // 2. Live Sv32 Permission & Software A/D Evaluation
      // ----------------------------------------------------------------------
      logic pte_v, pte_r, pte_w, pte_x, pte_u, pte_a, pte_d;
      logic priv_ok;
      logic rwx_ok;
      logic is_store_eff;
      logic [31:0] xlated_paddr;

      always_comb begin
        pte_v = sel_flags[0];
        pte_r = sel_flags[1];
        pte_w = sel_flags[2];
        pte_x = sel_flags[3];
        pte_u = sel_flags[4];
        pte_a = sel_flags[6];
        pte_d = sel_flags[7];

        is_store_eff = IS_DATA ? req_is_store_i : 1'b0;

        // Privilege check (U vs S with SUM; S-mode NEVER executes U=1 pages)
        if (eff_priv == PRIV_U) begin
          priv_ok = pte_u;
        end else begin
          if (IS_DATA) begin
            priv_ok = !pte_u || csr_live_i.sum;
          end else begin
            priv_ok = !pte_u;
          end
        end

        // R/W/X check (with MXR for data loads)
        if (!IS_DATA) begin
          rwx_ok = pte_x;
        end else if (is_store_eff) begin
          rwx_ok = pte_w;
        end else begin
          rwx_ok = pte_r || (csr_live_i.mxr && pte_x);
        end

        if (sel_is_super) begin
          xlated_paddr = {sel_ppn[19:10], req_vaddr_i[21:0]};
        end else begin
          xlated_paddr = {sel_ppn[19:0], req_vaddr_i[11:0]};
        end

        // Response mux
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
            if (IS_DATA && is_store_eff && pte_v && pte_a && priv_ok && rwx_ok && !pte_d) begin
              // Cached clean writable page hit by a STORE: treat as miss and trigger PTW re-walk!
              rsp_hit_o         = 1'b0;
              rsp_fault_o       = 1'b0;
              rsp_need_rewalk_o = 1'b1;
            end else begin
              rsp_hit_o         = 1'b1;
              rsp_fault_o       = !(pte_v && pte_a && priv_ok && rwx_ok);
              rsp_need_rewalk_o = 1'b0;
            end
          end
        end
      end

      // ----------------------------------------------------------------------
      // 3. Refill Selection (In-Place Same-Key Overwrite > Lowest Invalid > RR)
      // ----------------------------------------------------------------------
      logic               refill_allow;
      logic [ENTRIES-1:0] same_key_vec;
      logic               has_same_key;
      logic               has_invalid;
      logic [PTR_W-1:0]   same_key_idx;
      logic [PTR_W-1:0]   first_inv_idx;
      logic [PTR_W-1:0]   alloc_idx;
      logic               used_rr;

      // Never install entries with V=0 or A=0, or during a concurrent SFENCE.VMA
      assign refill_allow = refill_valid_i && !sfence_valid_i &&
                            refill_flags_i[0] && refill_flags_i[6];

      always_comb begin
        same_key_vec  = {ENTRIES{1'b0}};
        has_same_key  = 1'b0;
        has_invalid   = 1'b0;
        same_key_idx  = {PTR_W{1'b0}};
        first_inv_idx = {PTR_W{1'b0}};

        for (int i = 0; i < ENTRIES; i = i + 1) begin
          logic vpn_eq;
          logic scope_eq;
          vpn_eq = (vpn_q[i][19:10] == refill_vpn_i[19:10]) &&
                   (is_super_q[i] || (vpn_q[i][9:0] == refill_vpn_i[9:0]));
          scope_eq = (flags_q[i][5] == refill_flags_i[5]) &&
                     (flags_q[i][5] || (asid_q[i] == refill_asid_i));
          same_key_vec[i] = valid_q[i] && (is_super_q[i] == refill_is_super_i) &&
                            vpn_eq && scope_eq;
        end

        for (int i = ENTRIES - 1; i >= 0; i = i - 1) begin
          if (same_key_vec[i]) begin
            has_same_key = 1'b1;
            same_key_idx = i[PTR_W-1:0];
          end
          if (!valid_q[i]) begin
            has_invalid   = 1'b1;
            first_inv_idx = i[PTR_W-1:0];
          end
        end

        if (has_same_key) begin
          alloc_idx = same_key_idx;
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

            sf_vpn_hit = (vpn_q[i][19:10] == sfence_vaddr_i[31:22]) &&
                         (is_super_q[i] || (vpn_q[i][9:0] == sfence_vaddr_i[21:12]));
            sf_asid_hit = (asid_q[i] == sfence_asid_i);
            is_global   = flags_q[i][5];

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
            valid_q[alloc_idx] <= 1'b1;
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
          flags_q[alloc_idx]    <= refill_flags_i;
        end
      end

      logic unused_fa_ok;
      assign unused_fa_ok = &{
        1'b0,
        sel_flags[5],
        csr_live_i.satp[21:0],
        csr_live_i.tvm, csr_live_i.tw, csr_live_i.tsr,
        csr_live_i.irq_pending, csr_live_i.irq_cause, csr_live_i.irq_to_s,
        sfence_vaddr_i[11:0]
      };
    end
  endgenerate

endmodule
