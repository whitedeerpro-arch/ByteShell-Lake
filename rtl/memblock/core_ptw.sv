// SPDX-License-Identifier: MIT
// CoreKernel-O2 Abortable Fused 3-State Sv32 Page Table Walker (core_ptw)
//
// Features:
//   - Compact 3-state fused FSM (PTW_IDLE -> PTW_PTE_REQ -> PTW_PTE_WAIT),
//     walking Sv32 Level 1 (4 MiB) and Level 0 (4 KiB).
//   - T1-9 : Decouples mem_req_valid_o from combinational kill_i/sfence_i using
//            killed_q/walk_stale_q (severs u_ifu -> u_ptw -> u_memblock/pr_state_q!).
//   - T1-13: Only control FFs (state_q, level_q, killed_q, walk_stale_q, rsp_v_q)
//            use async reset; ~120 payload FFs use compact unreset dfxtp (VCS X-clean).
//   - Yosys 0.38 + Verilator 4.028 + VCS 2018.09 triple-tool compatible.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_mem_defs.svh"

module core_ptw (
  input  logic                   clk_i,
  input  logic                   rst_ni,

  // Walk request interface
  input  ptw_req_t               req_i,
  input  logic [CORE_ASID_W-1:0] req_asid_i,
  output logic                   req_ready_o,

  // Abort & SFENCE.VMA staleness controls
  input  logic                   kill_i,
  input  logic                   sfence_i,

  // Walk response (1-cycle registered pulse)
  output ptw_rsp_t               rsp_o,
  output logic [CORE_ASID_W-1:0] rsp_asid_o,
  output logic                   rsp_stale_o,

  // Coherent 32-bit physical PTE read port (routed to SQ-snoop -> L1 D-Cache)
  output logic                   mem_req_valid_o,
  input  logic                   mem_req_ready_i,
  output logic [31:0]            mem_req_paddr_o,

  input  logic                   mem_rsp_valid_i,
  input  logic [31:0]            mem_rsp_rdata_i,
  input  logic                   mem_rsp_err_i,

  // Status sideband
  output logic                   busy_o,
  output logic                   cur_is_data_o,
  output logic [31:0]            cur_vaddr_o
);

  typedef enum logic [1:0] {
    PTW_IDLE     = 2'd0,
    PTW_PTE_REQ  = 2'd1,
    PTW_PTE_WAIT = 2'd2
  } ptw_state_e;

  // Async-reset control FFs ONLY (~6 FFs)
  ptw_state_e             state_q;
  logic                   level_q;       // 1 = Level 1 (4 MiB), 0 = Level 0 (4 KiB)
  logic                   killed_q;
  logic                   walk_stale_q;
  logic                   rsp_v_q;

  // Unreset payload FFs (dfxtp; strictly gated by state_q / rsp_v_q for VCS X-clean!)
  logic                   is_data_q;
  logic [31:0]            vaddr_q;
  logic [CORE_ASID_W-1:0] asid_q;
  logic [21:0]            table_ppn_q;
  logic                   ancestor_g_q;
  ptw_rsp_t               rsp_pay_q;
  logic [CORE_ASID_W-1:0] rsp_asid_q;

  // --------------------------------------------------------------------------
  // 1. PTE Physical Address Formation & 34-bit -> 32-bit Range Check
  // --------------------------------------------------------------------------
  logic [9:0]  cur_vpn_idx;
  logic        pte_addr_fits;
  logic [31:0] pte_paddr;

  always_comb begin
    cur_vpn_idx   = level_q ? vaddr_q[31:22] : vaddr_q[21:12];
    pte_addr_fits = ~|table_ppn_q[21:20];
    pte_paddr     = {table_ppn_q[19:0], cur_vpn_idx, 2'b00};
  end

  // --------------------------------------------------------------------------
  // 2. Fused Combinational Sv32 PTE Decode (in PTW_PTE_WAIT on mem_rsp_valid)
  // --------------------------------------------------------------------------
  logic        pte_v;
  logic        pte_r;
  logic        pte_w;
  logic        pte_x;
  logic        pte_u;
  logic        pte_g;
  logic        pte_a;
  logic        pte_d;
  logic [21:0] pte_ppn;
  logic        pte_is_leaf;
  logic        pte_is_malformed;
  logic        pte_nonleaf_rsvd_ok;
  logic        superpage_aligned;
  logic        decoded_ppn_fits;
  logic [7:0]  final_flags;

  always_comb begin
    pte_v   = mem_rsp_rdata_i[0];
    pte_r   = mem_rsp_rdata_i[1];
    pte_w   = mem_rsp_rdata_i[2];
    pte_x   = mem_rsp_rdata_i[3];
    pte_u   = mem_rsp_rdata_i[4];
    pte_g   = mem_rsp_rdata_i[5];
    pte_a   = mem_rsp_rdata_i[6];
    pte_d   = mem_rsp_rdata_i[7];
    pte_ppn = mem_rsp_rdata_i[31:10];

    pte_is_leaf         = pte_r || pte_x;
    pte_is_malformed    = !pte_v || (pte_w && !pte_r);
    pte_nonleaf_rsvd_ok = !(pte_u || pte_a || pte_d);
    superpage_aligned   = ~|pte_ppn[9:0];
    decoded_ppn_fits    = ~|pte_ppn[21:20];

    final_flags = {
      pte_d,
      pte_a,
      (pte_g || ancestor_g_q),
      pte_u,
      pte_x,
      pte_w,
      pte_r,
      pte_v
    };
  end

  // --------------------------------------------------------------------------
  // 3. Outputs (T1-9: mem_req_valid_o purely from local FFs, decoupled from kill_i/sfence_i!)
  // --------------------------------------------------------------------------
  assign req_ready_o     = rst_ni && (state_q == PTW_IDLE) && !rsp_v_q;
  assign mem_req_valid_o = (state_q == PTW_PTE_REQ) && pte_addr_fits &&
                           !killed_q && !walk_stale_q;
  assign mem_req_paddr_o = pte_paddr;

  always_comb begin
    rsp_o       = rsp_pay_q;
    rsp_o.valid = rsp_v_q && !sfence_i;
  end

  assign rsp_asid_o    = rsp_asid_q;
  assign rsp_stale_o   = sfence_i || walk_stale_q;
  assign busy_o        = (state_q != PTW_IDLE) || rsp_v_q;
  assign cur_is_data_o = is_data_q;
  assign cur_vaddr_o   = vaddr_q;

  // --------------------------------------------------------------------------
  // 4. Fused 3-State FSM (Async-Reset Control FFs ONLY)
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q      <= PTW_IDLE;
      level_q      <= 1'b1;
      killed_q     <= 1'b0;
      walk_stale_q <= 1'b0;
      rsp_v_q      <= 1'b0;
    end else begin
      // Default: 1-cycle response pulse clears automatically
      rsp_v_q <= 1'b0;

      case (state_q)
        PTW_IDLE: begin
          killed_q     <= 1'b0;
          walk_stale_q <= 1'b0;
          if (req_i.valid && req_ready_o && !kill_i && !sfence_i) begin
            level_q <= 1'b1;
            state_q <= PTW_PTE_REQ;
          end
        end

        PTW_PTE_REQ: begin
          if (killed_q || walk_stale_q) begin
            // Already killed prior to issuing PTE request (mem_req_valid_o == 0)
            killed_q     <= 1'b0;
            walk_stale_q <= 1'b0;
            state_q      <= PTW_IDLE;
          end else if (!pte_addr_fits) begin
            // Table physical address exceeds 32-bit physical space -> Access Fault (mem_req_valid_o == 0)
            if (kill_i || sfence_i) begin
              killed_q     <= 1'b0;
              walk_stale_q <= 1'b0;
              state_q      <= PTW_IDLE;
            end else begin
              rsp_v_q <= 1'b1;
              state_q <= PTW_IDLE;
            end
          end else if (mem_req_ready_i) begin
            // Request was accepted by coherent reader -> MUST wait for response & discard if killed!
            if (kill_i)   killed_q     <= 1'b1;
            if (sfence_i) walk_stale_q <= 1'b1;
            state_q <= PTW_PTE_WAIT;
          end else if (kill_i || sfence_i) begin
            // Unaccepted request aborted cleanly with zero bus side-effect
            killed_q     <= 1'b0;
            walk_stale_q <= 1'b0;
            state_q      <= PTW_IDLE;
          end
        end

        PTW_PTE_WAIT: begin
          if (mem_rsp_valid_i) begin
            if (killed_q || kill_i || walk_stale_q || sfence_i) begin
              // Discard response from aborted or SFENCE-invalidated walk
              killed_q     <= 1'b0;
              walk_stale_q <= 1'b0;
              state_q      <= PTW_IDLE;
            end else if (mem_rsp_err_i || pte_is_malformed || pte_is_leaf ||
                         !level_q || !pte_nonleaf_rsvd_ok) begin
              rsp_v_q <= 1'b1;
              state_q <= PTW_IDLE;
            end else begin
              // Valid L1 non-leaf pointer -> descend to L0
              level_q <= 1'b0;
              state_q <= PTW_PTE_REQ;
            end
          end else begin
            // Latch any kill or SFENCE arriving while memory read is in flight
            if (kill_i)   killed_q     <= 1'b1;
            if (sfence_i) walk_stale_q <= 1'b1;
          end
        end

        default: begin
          state_q      <= PTW_IDLE;
          killed_q     <= 1'b0;
          walk_stale_q <= 1'b0;
        end
      endcase
    end
  end

  // Unreset Payload Registers (dfxtp; strictly written on state transitions before any read!)
  always_ff @(posedge clk_i) begin
    case (state_q)
      PTW_IDLE: begin
        if (req_i.valid && req_ready_o && !kill_i && !sfence_i) begin
          is_data_q    <= req_i.is_data;
          vaddr_q      <= req_i.vaddr;
          asid_q       <= req_asid_i;
          table_ppn_q  <= req_i.root_ppn;
          ancestor_g_q <= 1'b0;
        end
      end

      PTW_PTE_REQ: begin
        if (!killed_q && !walk_stale_q && !pte_addr_fits && !kill_i && !sfence_i) begin
          rsp_pay_q              <= '0;
          rsp_pay_q.is_data      <= is_data_q;
          rsp_pay_q.vpn          <= vaddr_q[31:12];
          rsp_pay_q.access_fault <= 1'b1;
          rsp_asid_q             <= asid_q;
        end
      end

      PTW_PTE_WAIT: begin
        if (mem_rsp_valid_i && !(killed_q || kill_i || walk_stale_q || sfence_i)) begin
          if (mem_rsp_err_i) begin
            rsp_pay_q              <= '0;
            rsp_pay_q.is_data      <= is_data_q;
            rsp_pay_q.vpn          <= vaddr_q[31:12];
            rsp_pay_q.access_fault <= 1'b1;
            rsp_asid_q             <= asid_q;
          end else if (pte_is_malformed) begin
            rsp_pay_q         <= '0;
            rsp_pay_q.is_data <= is_data_q;
            rsp_pay_q.vpn     <= vaddr_q[31:12];
            rsp_pay_q.fault   <= 1'b1;
            rsp_asid_q        <= asid_q;
          end else if (pte_is_leaf) begin
            rsp_pay_q         <= '0;
            rsp_pay_q.is_data <= is_data_q;
            rsp_pay_q.vpn     <= vaddr_q[31:12];
            rsp_asid_q        <= asid_q;
            if (level_q && !superpage_aligned) begin
              rsp_pay_q.fault <= 1'b1;
            end else if (!decoded_ppn_fits) begin
              // Forward final_flags so Step 5/7 Page Faults take precedence over Step 8 Access Fault!
              rsp_pay_q.access_fault <= 1'b1;
              rsp_pay_q.pte_flags    <= final_flags;
            end else begin
              rsp_pay_q.ppn          <= pte_ppn[19:0];
              rsp_pay_q.is_superpage <= level_q;
              rsp_pay_q.pte_flags    <= final_flags;
            end
          end else if (!level_q || !pte_nonleaf_rsvd_ok) begin
            rsp_pay_q         <= '0;
            rsp_pay_q.is_data <= is_data_q;
            rsp_pay_q.vpn     <= vaddr_q[31:12];
            rsp_pay_q.fault   <= 1'b1;
            rsp_asid_q        <= asid_q;
          end else begin
            table_ppn_q  <= pte_ppn;
            ancestor_g_q <= ancestor_g_q || pte_g;
          end
        end
      end

      default: begin end
    endcase
  end

  logic unused_ptw_ok;
  assign unused_ptw_ok = &{1'b0, mem_rsp_rdata_i[9:8]};

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No-op in reset
    end else if (mem_req_valid_o) begin
      if (mem_req_paddr_o[1:0] != 2'b00) begin
        $error("core_ptw: emitted unaligned PTE physical address 0x%08x", mem_req_paddr_o);
      end
    end
  end
`endif

endmodule
