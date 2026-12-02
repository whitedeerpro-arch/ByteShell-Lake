// SPDX-License-Identifier: MIT
// Parameterized Split Issue Queue (8 entries, 2-wide alloc, 3-CDB wakeup, oldest-first select)
// Instantiated x3 in core_backend: IQ_ALU0 (ALU0+BRU), IQ_ALU1 (ALU1+MDU+CSR), IQ_MEM (LSU).
// Uses core_age_select for O(3-level) oldest-first issue; payload flops omit async reset (dfxtp_2).

`timescale 1ns/1ps
`include "core_defs.svh"

module core_iq #(
  parameter int DEPTH          = CORE_IQ_ENTRIES,
  parameter int IDX_W          = CORE_IQ_W,
  parameter bit SERIAL_BARRIER = 1'b0
) (
  input  logic                        clk_i,
  input  logic                        rst_ni,
  input  br_redir_t                   br_redir_i,
  input  trap_flush_t                 trap_flush_i,

  // Up to 2-wide enqueue from Dispatch (enq0 strictly older than enq1)
  input  logic [1:0]                  enq_valid_i,
  input  rn_uop_t [1:0]               enq_uop_i,
  output logic [IDX_W:0]              free_cnt_o,

  // 3-CDB tag wakeup broadcast (from ALU0, ALU1/MDU, MEM)
  input  logic [2:0]                  wkp_valid_i,
  input  logic [2:0][CORE_PRF_W-1:0]  wkp_pd_i,

  // ROB-head serialization & downstream execution-unit readiness
  input  logic [CORE_ROB_W-1:0]       rob_head_idx_i,
  input  logic                        serial_allow_i,
  input  logic                        issue_ready_i,
  input  logic                        mdu_busy_i,     // Gates FU_MDU on IQ_ALU1 (tie 0 on others)

  // Oldest-ready issue output to RF stage
  output logic                        iss_valid_o,
  output rn_uop_t                     iss_uop_o
);

  logic [DEPTH-1:0]              valid_q;
  logic [DEPTH-1:0]              rs1_rdy_q;
  logic [DEPTH-1:0]              rs2_rdy_q;
  logic [DEPTH-1:0][CORE_BR_MASK_W-1:0] br_dep_q;
  rn_uop_t                       payload_q [0:DEPTH-1];

  // Find up to 2 free slots combinationally (lowest-index & second-lowest-index)
  logic             free0_found, free1_found;
  logic [IDX_W-1:0] free0_idx, free1_idx;
  logic [IDX_W:0]   free_cnt;

  always_comb begin
    free0_found = 1'b0;
    free1_found = 1'b0;
    free0_idx   = {IDX_W{1'b0}};
    free1_idx   = {IDX_W{1'b0}};
    free_cnt    = {(IDX_W+1){1'b0}};

    for (int i = 0; i < DEPTH; i = i + 1) begin
      if (!valid_q[i]) begin
        free_cnt = free_cnt + {{IDX_W{1'b0}}, 1'b1};
        if (!free0_found) begin
          free0_found = 1'b1;
          free0_idx   = i[IDX_W-1:0];
        end else if (!free1_found) begin
          free1_found = 1'b1;
          free1_idx   = i[IDX_W-1:0];
        end
      end
    end
  end

  assign free_cnt_o = free_cnt;

  // Wakeup matching (combinational check so newly woken ops can be selected THIS cycle!)
  logic [DEPTH-1:0] rs1_woken;
  logic [DEPTH-1:0] rs2_woken;
  logic [DEPTH-1:0] entry_killed;
  logic [DEPTH-1:0] req_mask;

  always_comb begin
    for (int i = 0; i < DEPTH; i = i + 1) begin
      logic w1, w2, killed, serial_ok, mdu_ok;
      w1 = 1'b0;
      w2 = 1'b0;
      for (int c = 0; c < 3; c = c + 1) begin
        if (wkp_valid_i[c] && (wkp_pd_i[c] != {CORE_PRF_W{1'b0}})) begin
          if (payload_q[i].ps1 == wkp_pd_i[c]) w1 = 1'b1;
          if (payload_q[i].ps2 == wkp_pd_i[c]) w2 = 1'b1;
        end
      end
      rs1_woken[i] = rs1_rdy_q[i] || w1 || !payload_q[i].rs1_en;
      rs2_woken[i] = rs2_rdy_q[i] || w2 || !payload_q[i].rs2_en;

      killed = trap_flush_i.flush_valid ||
               (br_redir_i.valid && br_redir_i.mispred &&
                ((br_dep_q[i] & br_redir_i.chkpt_mask) != 4'b0000));
      entry_killed[i] = killed;

      serial_ok = !payload_q[i].is_serial ||
                  (serial_allow_i && (payload_q[i].rob_idx == rob_head_idx_i));
      mdu_ok    = (payload_q[i].fu_cat != FU_MDU) || !mdu_busy_i;

      // Decouple age-matrix selection from br_redir/trap_flush (gate do_issue at output: 0 IPC cost!)
      req_mask[i] = valid_q[i] && rs1_woken[i] && rs2_woken[i] && serial_ok && mdu_ok;
    end
  end

  // Enqueue slot assignment (enq0 strictly older than enq1)
  logic             a0_v, a1_v;
  logic [IDX_W-1:0] a0_idx, a1_idx;
  rn_uop_t          a0_uop, a1_uop;

  always_comb begin
    a0_v   = 1'b0;
    a1_v   = 1'b0;
    a0_idx = free0_idx;
    a1_idx = free1_idx;
    a0_uop = enq_uop_i[0];
    a1_uop = enq_uop_i[1];

    if (!trap_flush_i.flush_valid && !(br_redir_i.valid && br_redir_i.mispred)) begin
      if (enq_valid_i[0] && enq_valid_i[1]) begin
        a0_v   = free0_found;
        a1_v   = free1_found;
      end else if (enq_valid_i[0]) begin
        a0_v   = free0_found;
      end else if (enq_valid_i[1]) begin
        a0_v   = free0_found;
        a0_uop = enq_uop_i[1];
      end
    end
  end

  logic [DEPTH-1:0] barrier_mask;
  always_comb begin
    for (int i = 0; i < DEPTH; i = i + 1) begin
      barrier_mask[i] = SERIAL_BARRIER && valid_q[i] && payload_q[i].is_serial;
    end
  end

  logic             grant_valid;
  logic [DEPTH-1:0] grant_oh;
  logic [IDX_W-1:0] grant_idx;

  core_age_select #(.N(DEPTH), .IDX_W(IDX_W)) u_age (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .flush_i        (trap_flush_i.flush_valid),
    .alloc0_valid_i (a0_v),
    .alloc0_idx_i   (a0_idx),
    .alloc1_valid_i (a1_v),
    .alloc1_idx_i   (a1_idx),
    .req_mask_i     (req_mask),
    .barrier_mask_i (barrier_mask),
    .grant_valid_o  (grant_valid),
    .grant_oh_o     (grant_oh),
    .grant_idx_o    (grant_idx)
  );

  logic do_issue;
  assign do_issue    = grant_valid && issue_ready_i && !entry_killed[grant_idx];
  assign iss_valid_o = do_issue;

  always_comb begin
    iss_uop_o             = payload_q[grant_idx];
    iss_uop_o.valid       = do_issue;
    iss_uop_o.br_dep_mask = (br_redir_i.valid && !br_redir_i.mispred) ?
                            (br_dep_q[grant_idx] & ~br_redir_i.chkpt_mask) :
                            br_dep_q[grant_idx];
  end

  // Control state registers
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_q   <= {DEPTH{1'b0}};
      rs1_rdy_q <= {DEPTH{1'b0}};
      rs2_rdy_q <= {DEPTH{1'b0}};
      for (int i = 0; i < DEPTH; i = i + 1) begin
        br_dep_q[i] <= 4'b0000;
      end
    end else if (trap_flush_i.flush_valid) begin
      valid_q <= {DEPTH{1'b0}};
    end else begin
      for (int i = 0; i < DEPTH; i = i + 1) begin
        if (valid_q[i]) begin
          if (entry_killed[i] || (do_issue && grant_oh[i])) begin
            valid_q[i] <= 1'b0;
          end else begin
            rs1_rdy_q[i] <= rs1_woken[i];
            rs2_rdy_q[i] <= rs2_woken[i];
            if (br_redir_i.valid && !br_redir_i.mispred) begin
              br_dep_q[i] <= br_dep_q[i] & ~br_redir_i.chkpt_mask;
            end
          end
        end
      end

      if (a0_v) begin
        logic w1_0, w2_0;
        w1_0 = 1'b0;
        w2_0 = 1'b0;
        for (int c = 0; c < 3; c = c + 1) begin
          if (wkp_valid_i[c] && (wkp_pd_i[c] != {CORE_PRF_W{1'b0}})) begin
            if (a0_uop.ps1 == wkp_pd_i[c]) w1_0 = 1'b1;
            if (a0_uop.ps2 == wkp_pd_i[c]) w2_0 = 1'b1;
          end
        end
        valid_q[a0_idx]   <= 1'b1;
        rs1_rdy_q[a0_idx] <= a0_uop.rs1_rdy || w1_0 || !a0_uop.rs1_en;
        rs2_rdy_q[a0_idx] <= a0_uop.rs2_rdy || w2_0 || !a0_uop.rs2_en;
        br_dep_q[a0_idx]  <= (br_redir_i.valid && !br_redir_i.mispred) ?
                             (a0_uop.br_dep_mask & ~br_redir_i.chkpt_mask) :
                             a0_uop.br_dep_mask;
      end

      if (a1_v) begin
        logic w1_1, w2_1;
        w1_1 = 1'b0;
        w2_1 = 1'b0;
        for (int c = 0; c < 3; c = c + 1) begin
          if (wkp_valid_i[c] && (wkp_pd_i[c] != {CORE_PRF_W{1'b0}})) begin
            if (a1_uop.ps1 == wkp_pd_i[c]) w1_1 = 1'b1;
            if (a1_uop.ps2 == wkp_pd_i[c]) w2_1 = 1'b1;
          end
        end
        valid_q[a1_idx]   <= 1'b1;
        rs1_rdy_q[a1_idx] <= a1_uop.rs1_rdy || w1_1 || !a1_uop.rs1_en;
        rs2_rdy_q[a1_idx] <= a1_uop.rs2_rdy || w2_1 || !a1_uop.rs2_en;
        br_dep_q[a1_idx]  <= (br_redir_i.valid && !br_redir_i.mispred) ?
                             (a1_uop.br_dep_mask & ~br_redir_i.chkpt_mask) :
                             a1_uop.br_dep_mask;
      end
    end
  end

  // Payload array without async reset (dfxtp_2)
  always_ff @(posedge clk_i) begin
    if (a0_v) payload_q[a0_idx] <= a0_uop;
    if (a1_v) payload_q[a1_idx] <= a1_uop;
  end

endmodule
