// SPDX-License-Identifier: MIT
// Compact Upper-Triangular Age Matrix & Oldest-First Ready Selector
//
// Designed for CoreKernel-O2's 3x8 Split Issue Queues (only 28 FFs for N=8!).
// Supports up to 2 simultaneous allocations per cycle (alloc0 strictly older than alloc1)
// so 2-wide dispatch into the same IQ maintains exact program age order.

`timescale 1ns/1ps

module core_age_select #(
  parameter int N     = 8,
  parameter int IDX_W = $clog2(N)
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic             flush_i,

  // Up to 2 allocations in the same cycle (alloc0 is strictly older than alloc1).
  // Pre-decoded one-hot slot masks keep slot-selection off the late alloc*_valid_i path.
  input  logic             alloc0_valid_i,
  input  logic [N-1:0]     alloc0_oh_i,
  input  logic             alloc1_valid_i,
  input  logic [N-1:0]     alloc1_oh_i,

  // Ready-and-valid request vector + optional strict-barrier mask (older barrier blocks younger)
  input  logic [N-1:0]     req_mask_i,
  input  logic [N-1:0]     barrier_mask_i,

  // Oldest ready grant (one-hot + binary index)
  output logic             grant_valid_o,
  output logic [N-1:0]     grant_oh_o,
  output logic [IDX_W-1:0] grant_idx_o
);

  // Upper-triangular storage: older_q[i][j] (for i < j) == 1 iff entry i is older than entry j.
  // Only i < j bits are read/written; unused bits optimize out completely in synthesis.
  logic [N-1:0] older_q [0:N-1];

  // Update upper triangle on allocations
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int i = 0; i < N; i = i + 1) begin
        for (int j = 0; j < N; j = j + 1) begin
          older_q[i][j] <= (i < j) ? 1'b1 : 1'b0;
        end
      end
    end else if (flush_i) begin
      for (int i = 0; i < N; i = i + 1) begin
        for (int j = 0; j < N; j = j + 1) begin
          older_q[i][j] <= (i < j) ? 1'b1 : 1'b0;
        end
      end
    end else begin
      for (int i = 0; i < N; i = i + 1) begin
        for (int j = i + 1; j < N; j = j + 1) begin
          logic i_a0, i_a1, j_a0, j_a1;
          logic i_new, j_new;
          i_a0  = alloc0_valid_i && alloc0_oh_i[i];
          i_a1  = alloc1_valid_i && alloc1_oh_i[i];
          j_a0  = alloc0_valid_i && alloc0_oh_i[j];
          j_a1  = alloc1_valid_i && alloc1_oh_i[j];
          i_new = i_a0 || i_a1;
          j_new = j_a0 || j_a1;

          if (i_new && j_new) begin
            // Both allocated this cycle: alloc0 is strictly older than alloc1
            older_q[i][j] <= i_a0;
          end else if (i_new) begin
            // i is newly allocated -> strictly younger than existing j
            older_q[i][j] <= 1'b0;
          end else if (j_new) begin
            // j is newly allocated -> existing i is strictly older than j
            older_q[i][j] <= 1'b1;
          end
        end
      end
    end
  end

  // Combinational oldest-first grant (~3 logic levels for N=8)
  // Any entry strictly younger than a valid barrier_mask_i entry is masked out.
  always_comb begin
    logic [N-1:0] eff_req;
    eff_req       = {N{1'b0}};
    grant_oh_o    = {N{1'b0}};
    grant_idx_o   = {IDX_W{1'b0}};

    for (int i = 0; i < N; i = i + 1) begin
      logic blocked;
      blocked = 1'b0;
      for (int j = 0; j < N; j = j + 1) begin
        if (j < i) begin
          if (barrier_mask_i[j] && older_q[j][i]) blocked = 1'b1;
        end else if (j > i) begin
          if (barrier_mask_i[j] && !older_q[i][j]) blocked = 1'b1;
        end
      end
      eff_req[i] = req_mask_i[i] && !blocked;
    end

    grant_valid_o = |eff_req;

    for (int i = 0; i < N; i = i + 1) begin
      logic beaten;
      beaten = 1'b0;
      for (int j = 0; j < N; j = j + 1) begin
        if (j < i) begin
          if (eff_req[j] && older_q[j][i]) begin
            beaten = 1'b1;
          end
        end else if (j > i) begin
          if (eff_req[j] && !older_q[i][j]) begin
            beaten = 1'b1;
          end
        end
      end
      grant_oh_o[i] = eff_req[i] && !beaten;
    end

    // One-hot -> binary flat OR encoder (zero serial priority chain)
    for (int i = 0; i < N; i = i + 1) begin
      if (grant_oh_o[i]) begin
        grant_idx_o = grant_idx_o | i[IDX_W-1:0];
      end
    end
  end

endmodule
