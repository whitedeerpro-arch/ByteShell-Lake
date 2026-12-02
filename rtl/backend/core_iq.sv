// SPDX-License-Identifier: MIT
// Parameterized Split Issue Queue (8 entries, 2-wide alloc, 3-CDB wakeup, oldest-first select)
// Instantiated x3 in core_midend_backend:
//   - IQ_KIND=0: IQ_ALU0 (ALU0 + BRU)
//   - IQ_KIND=1: IQ_ALU1 (ALU1 + MDU + CSR + SYS)
//   - IQ_KIND=2: IQ_MEM  (LSU + RV32A, SERIAL_BARRIER=1, 12-bit sign-extended imm)
// T1-1: Registered free_cnt_q / free_ge1_q / free_ge2_q (0.0ns output to Rename).
// T1-3: Pre-decoded 1-hot free0_oh/free1_oh into core_age_select + narrowed per-IQ payloads.

`timescale 1ns/1ps
`include "core_defs.svh"

module core_iq #(
  parameter int DEPTH          = CORE_IQ_ENTRIES,
  parameter int IDX_W          = CORE_IQ_W,
  parameter bit SERIAL_BARRIER = 1'b0,
  parameter int IQ_KIND        = 0        // 0=ALU0/BRU, 1=ALU1/MDU/CSR/SYS, 2=MEM
) (
  input  logic                        clk_i,
  input  logic                        rst_ni,
  input  br_redir_t                   br_redir_i,
  input  trap_flush_t                 trap_flush_i,

  // Up to 2-wide enqueue from Dispatch (enq0 strictly older than enq1)
  input  logic [1:0]                  enq_valid_i,
  input  rn_uop_t [1:0]               enq_uop_i,
  output logic [IDX_W:0]              free_cnt_o,
  output logic                        free_ge1_o,
  output logic                        free_ge2_o,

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

  // Narrowed per-IQ payload structs (T1-3: strips ~1,184 dead/unused FFs across the 3 IQs)
  typedef struct packed {
    logic                        is_bru;
    logic [3:0]                  sub_op;
    logic                        rs1_en;
    logic [CORE_PRF_W-1:0]       ps1;
    logic                        rs2_en;
    logic [CORE_PRF_W-1:0]       ps2;
    logic                        rd_en;
    logic [CORE_PRF_W-1:0]       pd;
    logic                        use_imm;
    logic [31:0]                 imm;
    logic [CORE_ROB_W-1:0]       rob_idx;
    logic                        alloc_chkpt;
    logic [CORE_BR_ID_W-1:0]     chkpt_id;
    logic                        is_rvc;
    logic                        pred_taken;
    logic [CORE_FTQ_W-1:0]       ftq_idx;
    logic [1:0]                  ftq_offset;
  } iq_alu0_pay_t;

  typedef struct packed {
    logic [1:0]                  fu_sel;       // 0=ALU, 1=MDU, 2=CSR, 3=SYS
    logic [3:0]                  sub_op;
    logic                        rs1_en;
    logic [CORE_PRF_W-1:0]       ps1;
    logic                        rs2_en;
    logic [CORE_PRF_W-1:0]       ps2;
    logic                        rd_en;
    logic [CORE_PRF_W-1:0]       pd;
    logic                        use_imm;
    logic [31:0]                 imm;
    logic [CORE_ROB_W-1:0]       rob_idx;
    logic                        is_serial;
    logic [CORE_FTQ_W-1:0]       ftq_idx;
    logic [1:0]                  ftq_offset;
  } iq_alu1_pay_t;

  typedef struct packed {
    logic [3:0]                  sub_op;
    logic [3:0]                  amo_op;
    logic                        rs1_en;
    logic [CORE_PRF_W-1:0]       ps1;
    logic                        rs2_en;
    logic [CORE_PRF_W-1:0]       ps2;
    logic                        rd_en;
    logic [CORE_PRF_W-1:0]       pd;
    logic [11:0]                 imm12;        // Sign-extended to 32b on issue
    logic [CORE_ROB_W-1:0]       rob_idx;
    logic [CORE_LQ_W-1:0]        lq_idx;
    logic [CORE_SQ_W-1:0]        sq_idx;
    logic                        is_store;
    logic                        is_load;
    logic                        is_serial;
  } iq_mem_pay_t;

  localparam logic [IDX_W:0] DEPTH_U = DEPTH[IDX_W:0];

  logic [DEPTH-1:0]                     valid_q;
  logic [DEPTH-1:0]                     rs1_rdy_q;
  logic [DEPTH-1:0]                     rs2_rdy_q;
  logic [DEPTH-1:0][CORE_BR_MASK_W-1:0] br_dep_q;
  logic [IDX_W:0]                       free_cnt_q;
  logic                                 free_ge1_q;
  logic                                 free_ge2_q;

  assign free_cnt_o = free_cnt_q;
  assign free_ge1_o = free_ge1_q;
  assign free_ge2_o = free_ge2_q;

  // Pre-decoded one-hot lowest-index & second-lowest-index free slots (purely from 0.0ns valid_q!)
  logic [DEPTH-1:0] free_vec;
  logic [DEPTH-1:0] free0_oh;
  logic [DEPTH-1:0] free_rem;
  logic [DEPTH-1:0] free1_oh;

  always_comb begin
    logic seen0, seen1;
    free_vec = ~valid_q;
    free0_oh = {DEPTH{1'b0}};
    free1_oh = {DEPTH{1'b0}};
    seen0    = 1'b0;
    for (int i = 0; i < DEPTH; i = i + 1) begin
      free0_oh[i] = free_vec[i] && !seen0;
      seen0       = seen0 || free_vec[i];
    end
    free_rem = free_vec & ~free0_oh;
    seen1    = 1'b0;
    for (int i = 0; i < DEPTH; i = i + 1) begin
      free1_oh[i] = free_rem[i] && !seen1;
      seen1       = seen1 || free_rem[i];
    end
  end

  // Enqueue slot assignment (enq0 strictly older than enq1).
  // Rename guarantees enq_valid_i==2'b00 on trap_flush/br_mispred and sufficient free slots.
  logic    a0_v, a1_v;
  rn_uop_t a0_uop, a1_uop;

  always_comb begin
    a0_v   = enq_valid_i[0] || enq_valid_i[1];
    a1_v   = enq_valid_i[0] && enq_valid_i[1];
    a0_uop = enq_valid_i[0] ? enq_uop_i[0] : enq_uop_i[1];
    a1_uop = enq_uop_i[1];
  end

  // Per-entry extracted fields from narrowed payload arrays
  logic [DEPTH-1:0]                 ent_rs1_en;
  logic [DEPTH-1:0]                 ent_rs2_en;
  logic [DEPTH-1:0][CORE_PRF_W-1:0] ent_ps1;
  logic [DEPTH-1:0][CORE_PRF_W-1:0] ent_ps2;
  logic [DEPTH-1:0][CORE_ROB_W-1:0] ent_rob_idx;
  logic [DEPTH-1:0]                 ent_is_serial;
  logic [DEPTH-1:0]                 ent_is_mdu;

  logic             grant_valid;
  logic [DEPTH-1:0] grant_oh;
  logic [IDX_W-1:0] grant_idx;
  logic             do_issue;
  rn_uop_t          grant_uop;

  generate
    if (IQ_KIND == 0) begin : gen_pay_alu0
      iq_alu0_pay_t pay_q [0:DEPTH-1];
      iq_alu0_pay_t a0_pay, a1_pay;

      always_comb begin
        a0_pay.is_bru      = (a0_uop.fu_cat == FU_BRU);
        a0_pay.sub_op      = a0_uop.sub_op;
        a0_pay.rs1_en      = a0_uop.rs1_en;
        a0_pay.ps1         = a0_uop.ps1;
        a0_pay.rs2_en      = a0_uop.rs2_en;
        a0_pay.ps2         = a0_uop.ps2;
        a0_pay.rd_en       = a0_uop.rd_en;
        a0_pay.pd          = a0_uop.pd;
        a0_pay.use_imm     = a0_uop.use_imm;
        a0_pay.imm         = a0_uop.imm;
        a0_pay.rob_idx     = a0_uop.rob_idx;
        a0_pay.alloc_chkpt = a0_uop.alloc_chkpt;
        a0_pay.chkpt_id    = a0_uop.chkpt_id;
        a0_pay.is_rvc      = a0_uop.is_rvc;
        a0_pay.pred_taken  = a0_uop.pred_taken;
        a0_pay.ftq_idx     = a0_uop.ftq_idx;
        a0_pay.ftq_offset  = a0_uop.ftq_offset;

        a1_pay.is_bru      = (a1_uop.fu_cat == FU_BRU);
        a1_pay.sub_op      = a1_uop.sub_op;
        a1_pay.rs1_en      = a1_uop.rs1_en;
        a1_pay.ps1         = a1_uop.ps1;
        a1_pay.rs2_en      = a1_uop.rs2_en;
        a1_pay.ps2         = a1_uop.ps2;
        a1_pay.rd_en       = a1_uop.rd_en;
        a1_pay.pd          = a1_uop.pd;
        a1_pay.use_imm     = a1_uop.use_imm;
        a1_pay.imm         = a1_uop.imm;
        a1_pay.rob_idx     = a1_uop.rob_idx;
        a1_pay.alloc_chkpt = a1_uop.alloc_chkpt;
        a1_pay.chkpt_id    = a1_uop.chkpt_id;
        a1_pay.is_rvc      = a1_uop.is_rvc;
        a1_pay.pred_taken  = a1_uop.pred_taken;
        a1_pay.ftq_idx     = a1_uop.ftq_idx;
        a1_pay.ftq_offset  = a1_uop.ftq_offset;

        for (int i = 0; i < DEPTH; i = i + 1) begin
          ent_rs1_en[i]    = pay_q[i].rs1_en;
          ent_rs2_en[i]    = pay_q[i].rs2_en;
          ent_ps1[i]       = pay_q[i].ps1;
          ent_ps2[i]       = pay_q[i].ps2;
          ent_rob_idx[i]   = pay_q[i].rob_idx;
          ent_is_serial[i] = 1'b0;
          ent_is_mdu[i]    = 1'b0;
        end

        grant_uop             = '0;
        grant_uop.iq_sel      = IQ_SEL_ALU0;
        grant_uop.fu_cat      = pay_q[grant_idx].is_bru ? FU_BRU : FU_ALU;
        grant_uop.sub_op      = pay_q[grant_idx].sub_op;
        grant_uop.rs1_en      = pay_q[grant_idx].rs1_en;
        grant_uop.ps1         = pay_q[grant_idx].ps1;
        grant_uop.rs2_en      = pay_q[grant_idx].rs2_en;
        grant_uop.ps2         = pay_q[grant_idx].ps2;
        grant_uop.rd_en       = pay_q[grant_idx].rd_en;
        grant_uop.pd          = pay_q[grant_idx].pd;
        grant_uop.use_imm     = pay_q[grant_idx].use_imm;
        grant_uop.imm         = pay_q[grant_idx].imm;
        grant_uop.rob_idx     = pay_q[grant_idx].rob_idx;
        grant_uop.alloc_chkpt = pay_q[grant_idx].alloc_chkpt;
        grant_uop.chkpt_id    = pay_q[grant_idx].chkpt_id;
        grant_uop.is_rvc      = pay_q[grant_idx].is_rvc;
        grant_uop.pred_taken  = pay_q[grant_idx].pred_taken;
        grant_uop.ftq_idx     = pay_q[grant_idx].ftq_idx;
        grant_uop.ftq_offset  = pay_q[grant_idx].ftq_offset;
      end

      always_ff @(posedge clk_i) begin
        for (int i = 0; i < DEPTH; i = i + 1) begin
          if (a0_v && free0_oh[i])      pay_q[i] <= a0_pay;
          else if (a1_v && free1_oh[i]) pay_q[i] <= a1_pay;
        end
      end
    end else if (IQ_KIND == 1) begin : gen_pay_alu1
      iq_alu1_pay_t pay_q [0:DEPTH-1];
      iq_alu1_pay_t a0_pay, a1_pay;

      always_comb begin
        a0_pay.fu_sel     = (a0_uop.fu_cat == FU_MDU) ? 2'd1 :
                            (a0_uop.fu_cat == FU_CSR) ? 2'd2 :
                            (a0_uop.fu_cat == FU_SYS) ? 2'd3 : 2'd0;
        a0_pay.sub_op     = a0_uop.sub_op;
        a0_pay.rs1_en     = a0_uop.rs1_en;
        a0_pay.ps1        = a0_uop.ps1;
        a0_pay.rs2_en     = a0_uop.rs2_en;
        a0_pay.ps2        = a0_uop.ps2;
        a0_pay.rd_en      = a0_uop.rd_en;
        a0_pay.pd         = a0_uop.pd;
        a0_pay.use_imm    = a0_uop.use_imm;
        a0_pay.imm        = a0_uop.imm;
        a0_pay.rob_idx    = a0_uop.rob_idx;
        a0_pay.is_serial  = a0_uop.is_serial;
        a0_pay.ftq_idx    = a0_uop.ftq_idx;
        a0_pay.ftq_offset = a0_uop.ftq_offset;

        a1_pay.fu_sel     = (a1_uop.fu_cat == FU_MDU) ? 2'd1 :
                            (a1_uop.fu_cat == FU_CSR) ? 2'd2 :
                            (a1_uop.fu_cat == FU_SYS) ? 2'd3 : 2'd0;
        a1_pay.sub_op     = a1_uop.sub_op;
        a1_pay.rs1_en     = a1_uop.rs1_en;
        a1_pay.ps1        = a1_uop.ps1;
        a1_pay.rs2_en     = a1_uop.rs2_en;
        a1_pay.ps2        = a1_uop.ps2;
        a1_pay.rd_en      = a1_uop.rd_en;
        a1_pay.pd         = a1_uop.pd;
        a1_pay.use_imm    = a1_uop.use_imm;
        a1_pay.imm        = a1_uop.imm;
        a1_pay.rob_idx    = a1_uop.rob_idx;
        a1_pay.is_serial  = a1_uop.is_serial;
        a1_pay.ftq_idx    = a1_uop.ftq_idx;
        a1_pay.ftq_offset = a1_uop.ftq_offset;

        for (int i = 0; i < DEPTH; i = i + 1) begin
          ent_rs1_en[i]    = pay_q[i].rs1_en;
          ent_rs2_en[i]    = pay_q[i].rs2_en;
          ent_ps1[i]       = pay_q[i].ps1;
          ent_ps2[i]       = pay_q[i].ps2;
          ent_rob_idx[i]   = pay_q[i].rob_idx;
          ent_is_serial[i] = pay_q[i].is_serial;
          ent_is_mdu[i]    = (pay_q[i].fu_sel == 2'd1);
        end

        grant_uop        = '0;
        grant_uop.iq_sel = IQ_SEL_ALU1;
        case (pay_q[grant_idx].fu_sel)
          2'd1:    grant_uop.fu_cat = FU_MDU;
          2'd2:    grant_uop.fu_cat = FU_CSR;
          2'd3:    grant_uop.fu_cat = FU_SYS;
          default: grant_uop.fu_cat = FU_ALU;
        endcase
        grant_uop.sub_op     = pay_q[grant_idx].sub_op;
        grant_uop.rs1_en     = pay_q[grant_idx].rs1_en;
        grant_uop.ps1        = pay_q[grant_idx].ps1;
        grant_uop.rs2_en     = pay_q[grant_idx].rs2_en;
        grant_uop.ps2        = pay_q[grant_idx].ps2;
        grant_uop.rd_en      = pay_q[grant_idx].rd_en;
        grant_uop.pd         = pay_q[grant_idx].pd;
        grant_uop.use_imm    = pay_q[grant_idx].use_imm;
        grant_uop.imm        = pay_q[grant_idx].imm;
        grant_uop.rob_idx    = pay_q[grant_idx].rob_idx;
        grant_uop.is_serial  = pay_q[grant_idx].is_serial;
        grant_uop.ftq_idx    = pay_q[grant_idx].ftq_idx;
        grant_uop.ftq_offset = pay_q[grant_idx].ftq_offset;
      end

      always_ff @(posedge clk_i) begin
        for (int i = 0; i < DEPTH; i = i + 1) begin
          if (a0_v && free0_oh[i])      pay_q[i] <= a0_pay;
          else if (a1_v && free1_oh[i]) pay_q[i] <= a1_pay;
        end
      end
    end else begin : gen_pay_mem
      iq_mem_pay_t pay_q [0:DEPTH-1];
      iq_mem_pay_t a0_pay, a1_pay;

      always_comb begin
        a0_pay.sub_op    = a0_uop.sub_op;
        a0_pay.amo_op    = a0_uop.amo_op;
        a0_pay.rs1_en    = a0_uop.rs1_en;
        a0_pay.ps1       = a0_uop.ps1;
        a0_pay.rs2_en    = a0_uop.rs2_en;
        a0_pay.ps2       = a0_uop.ps2;
        a0_pay.rd_en     = a0_uop.rd_en;
        a0_pay.pd        = a0_uop.pd;
        a0_pay.imm12     = a0_uop.imm[11:0];
        a0_pay.rob_idx   = a0_uop.rob_idx;
        a0_pay.lq_idx    = a0_uop.lq_idx;
        a0_pay.sq_idx    = a0_uop.sq_idx;
        a0_pay.is_store  = a0_uop.is_store;
        a0_pay.is_load   = a0_uop.is_load;
        a0_pay.is_serial = a0_uop.is_serial;

        a1_pay.sub_op    = a1_uop.sub_op;
        a1_pay.amo_op    = a1_uop.amo_op;
        a1_pay.rs1_en    = a1_uop.rs1_en;
        a1_pay.ps1       = a1_uop.ps1;
        a1_pay.rs2_en    = a1_uop.rs2_en;
        a1_pay.ps2       = a1_uop.ps2;
        a1_pay.rd_en     = a1_uop.rd_en;
        a1_pay.pd        = a1_uop.pd;
        a1_pay.imm12     = a1_uop.imm[11:0];
        a1_pay.rob_idx   = a1_uop.rob_idx;
        a1_pay.lq_idx    = a1_uop.lq_idx;
        a1_pay.sq_idx    = a1_uop.sq_idx;
        a1_pay.is_store  = a1_uop.is_store;
        a1_pay.is_load   = a1_uop.is_load;
        a1_pay.is_serial = a1_uop.is_serial;

        for (int i = 0; i < DEPTH; i = i + 1) begin
          ent_rs1_en[i]    = pay_q[i].rs1_en;
          ent_rs2_en[i]    = pay_q[i].rs2_en;
          ent_ps1[i]       = pay_q[i].ps1;
          ent_ps2[i]       = pay_q[i].ps2;
          ent_rob_idx[i]   = pay_q[i].rob_idx;
          ent_is_serial[i] = pay_q[i].is_serial;
          ent_is_mdu[i]    = 1'b0;
        end

        grant_uop           = '0;
        grant_uop.iq_sel    = IQ_SEL_MEM;
        grant_uop.fu_cat    = FU_LSU;
        grant_uop.sub_op    = pay_q[grant_idx].sub_op;
        grant_uop.amo_op    = pay_q[grant_idx].amo_op;
        grant_uop.rs1_en    = pay_q[grant_idx].rs1_en;
        grant_uop.ps1       = pay_q[grant_idx].ps1;
        grant_uop.rs2_en    = pay_q[grant_idx].rs2_en;
        grant_uop.ps2       = pay_q[grant_idx].ps2;
        grant_uop.rd_en     = pay_q[grant_idx].rd_en;
        grant_uop.pd        = pay_q[grant_idx].pd;
        grant_uop.imm       = {{20{pay_q[grant_idx].imm12[11]}}, pay_q[grant_idx].imm12};
        grant_uop.rob_idx   = pay_q[grant_idx].rob_idx;
        grant_uop.lq_idx    = pay_q[grant_idx].lq_idx;
        grant_uop.sq_idx    = pay_q[grant_idx].sq_idx;
        grant_uop.is_store  = pay_q[grant_idx].is_store;
        grant_uop.is_load   = pay_q[grant_idx].is_load;
        grant_uop.is_serial = pay_q[grant_idx].is_serial;
      end

      always_ff @(posedge clk_i) begin
        for (int i = 0; i < DEPTH; i = i + 1) begin
          if (a0_v && free0_oh[i])      pay_q[i] <= a0_pay;
          else if (a1_v && free1_oh[i]) pay_q[i] <= a1_pay;
        end
      end
    end
  endgenerate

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
          if (ent_ps1[i] == wkp_pd_i[c]) w1 = 1'b1;
          if (ent_ps2[i] == wkp_pd_i[c]) w2 = 1'b1;
        end
      end
      rs1_woken[i] = rs1_rdy_q[i] || w1 || !ent_rs1_en[i];
      rs2_woken[i] = rs2_rdy_q[i] || w2 || !ent_rs2_en[i];

      killed = trap_flush_i.flush_valid ||
               (br_redir_i.valid && br_redir_i.mispred &&
                ((br_dep_q[i] & br_redir_i.chkpt_mask) != 4'b0000));
      entry_killed[i] = killed;

      serial_ok = !ent_is_serial[i] ||
                  (serial_allow_i && (ent_rob_idx[i] == rob_head_idx_i));
      mdu_ok    = !ent_is_mdu[i] || !mdu_busy_i;

      // Decouple age-matrix selection from br_redir/trap_flush (gate do_issue at output: 0 IPC cost!)
      req_mask[i] = valid_q[i] && rs1_woken[i] && rs2_woken[i] && serial_ok && mdu_ok;
    end
  end

  logic [DEPTH-1:0] barrier_mask;
  always_comb begin
    for (int i = 0; i < DEPTH; i = i + 1) begin
      barrier_mask[i] = SERIAL_BARRIER && valid_q[i] && ent_is_serial[i];
    end
  end

  core_age_select #(.N(DEPTH), .IDX_W(IDX_W)) u_age (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .flush_i        (trap_flush_i.flush_valid),
    .alloc0_valid_i (a0_v),
    .alloc0_oh_i    (free0_oh),
    .alloc1_valid_i (a1_v),
    .alloc1_oh_i    (free1_oh),
    .req_mask_i     (req_mask),
    .barrier_mask_i (barrier_mask),
    .grant_valid_o  (grant_valid),
    .grant_oh_o     (grant_oh),
    .grant_idx_o    (grant_idx)
  );

  assign do_issue    = grant_valid && issue_ready_i && !entry_killed[grant_idx];
  assign iss_valid_o = do_issue;

  always_comb begin
    iss_uop_o             = grant_uop;
    iss_uop_o.valid       = do_issue;
    iss_uop_o.br_dep_mask = (br_redir_i.valid && !br_redir_i.mispred) ?
                            (br_dep_q[grant_idx] & ~br_redir_i.chkpt_mask) :
                            br_dep_q[grant_idx];
  end

  // Shared wakeup/br_dep initialization for incoming a0 / a1 allocations
  logic                       a0_rdy1_init, a0_rdy2_init;
  logic                       a1_rdy1_init, a1_rdy2_init;
  logic [CORE_BR_MASK_W-1:0]  a0_dep_init, a1_dep_init;

  always_comb begin
    logic w1_0, w2_0, w1_1, w2_1;
    w1_0 = 1'b0;
    w2_0 = 1'b0;
    w1_1 = 1'b0;
    w2_1 = 1'b0;
    for (int c = 0; c < 3; c = c + 1) begin
      if (wkp_valid_i[c] && (wkp_pd_i[c] != {CORE_PRF_W{1'b0}})) begin
        if (a0_uop.ps1 == wkp_pd_i[c]) w1_0 = 1'b1;
        if (a0_uop.ps2 == wkp_pd_i[c]) w2_0 = 1'b1;
        if (a1_uop.ps1 == wkp_pd_i[c]) w1_1 = 1'b1;
        if (a1_uop.ps2 == wkp_pd_i[c]) w2_1 = 1'b1;
      end
    end
    a0_rdy1_init = a0_uop.rs1_rdy || w1_0 || !a0_uop.rs1_en;
    a0_rdy2_init = a0_uop.rs2_rdy || w2_0 || !a0_uop.rs2_en;
    a0_dep_init  = (br_redir_i.valid && !br_redir_i.mispred) ?
                   (a0_uop.br_dep_mask & ~br_redir_i.chkpt_mask) :
                   a0_uop.br_dep_mask;

    a1_rdy1_init = a1_uop.rs1_rdy || w1_1 || !a1_uop.rs1_en;
    a1_rdy2_init = a1_uop.rs2_rdy || w2_1 || !a1_uop.rs2_en;
    a1_dep_init  = (br_redir_i.valid && !br_redir_i.mispred) ?
                   (a1_uop.br_dep_mask & ~br_redir_i.chkpt_mask) :
                   a1_uop.br_dep_mask;
  end

  // Next free_cnt calculation: hoist late do_issue completely out of popcount & arithmetic!
  // do_issue only ever grants an unkilled valid entry, so with_iss == no_iss + 1 identically.
  logic [DEPTH-1:0] surv_vec_base;
  logic [IDX_W:0]   surv_cnt_base;
  logic [IDX_W:0]   cnt_no_iss;
  logic [IDX_W:0]   cnt_with_iss;
  logic [IDX_W:0]   next_free_cnt;
  logic             next_free_ge1;
  logic             next_free_ge2;

  always_comb begin
    logic [IDX_W:0] br_no_iss;
    logic [IDX_W:0] norm_no_iss;
    logic [IDX_W:0] enq_cnt;
    logic           ge1_no_iss, ge1_with_iss;
    logic           ge2_no_iss, ge2_with_iss;

    for (int i = 0; i < DEPTH; i = i + 1) begin
      surv_vec_base[i] = valid_q[i] && !entry_killed[i];
    end

    if (DEPTH == 8) begin
      logic [1:0] p0, p1, p2, p3;
      logic [2:0] q0, q1;
      p0 = {1'b0, surv_vec_base[0]} + {1'b0, surv_vec_base[1]};
      p1 = {1'b0, surv_vec_base[2]} + {1'b0, surv_vec_base[3]};
      p2 = {1'b0, surv_vec_base[4]} + {1'b0, surv_vec_base[5]};
      p3 = {1'b0, surv_vec_base[6]} + {1'b0, surv_vec_base[7]};
      q0 = {1'b0, p0} + {1'b0, p1};
      q1 = {1'b0, p2} + {1'b0, p3};
      surv_cnt_base = {1'b0, q0} + {1'b0, q1};
    end else begin
      surv_cnt_base = {(IDX_W+1){1'b0}};
      for (int i = 0; i < DEPTH; i = i + 1) begin
        surv_cnt_base = surv_cnt_base + {{IDX_W{1'b0}}, surv_vec_base[i]};
      end
    end

    enq_cnt      = {{IDX_W{1'b0}}, a0_v} + {{IDX_W{1'b0}}, a1_v};
    br_no_iss    = DEPTH_U - surv_cnt_base;
    norm_no_iss  = free_cnt_q - enq_cnt;
    cnt_no_iss   = (br_redir_i.valid && br_redir_i.mispred) ? br_no_iss : norm_no_iss;
    cnt_with_iss = cnt_no_iss + {{IDX_W{1'b0}}, 1'b1};

    ge1_no_iss   = (cnt_no_iss   != {(IDX_W+1){1'b0}});
    ge1_with_iss = (cnt_with_iss != {(IDX_W+1){1'b0}});
    ge2_no_iss   = (cnt_no_iss   >= {{(IDX_W-1){1'b0}}, 2'd2});
    ge2_with_iss = (cnt_with_iss >= {{(IDX_W-1){1'b0}}, 2'd2});

    next_free_cnt = do_issue ? cnt_with_iss : cnt_no_iss;
    next_free_ge1 = do_issue ? ge1_with_iss : ge1_no_iss;
    next_free_ge2 = do_issue ? ge2_with_iss : ge2_no_iss;
  end

  // Control state registers
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_q    <= {DEPTH{1'b0}};
      rs1_rdy_q  <= {DEPTH{1'b0}};
      rs2_rdy_q  <= {DEPTH{1'b0}};
      free_cnt_q <= DEPTH_U;
      free_ge1_q <= 1'b1;
      free_ge2_q <= (DEPTH >= 2);
      for (int i = 0; i < DEPTH; i = i + 1) begin
        br_dep_q[i] <= 4'b0000;
      end
    end else if (trap_flush_i.flush_valid) begin
      valid_q    <= {DEPTH{1'b0}};
      free_cnt_q <= DEPTH_U;
      free_ge1_q <= 1'b1;
      free_ge2_q <= (DEPTH >= 2);
    end else begin
      free_cnt_q <= next_free_cnt;
      free_ge1_q <= next_free_ge1;
      free_ge2_q <= next_free_ge2;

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
        end else if (a0_v && free0_oh[i]) begin
          valid_q[i]   <= 1'b1;
          rs1_rdy_q[i] <= a0_rdy1_init;
          rs2_rdy_q[i] <= a0_rdy2_init;
          br_dep_q[i]  <= a0_dep_init;
        end else if (a1_v && free1_oh[i]) begin
          valid_q[i]   <= 1'b1;
          rs1_rdy_q[i] <= a1_rdy1_init;
          rs2_rdy_q[i] <= a1_rdy2_init;
          br_dep_q[i]  <= a1_dep_init;
        end
      end
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // No-op during reset
    end else begin
      logic [IDX_W:0] ref_free;
      ref_free = {(IDX_W+1){1'b0}};
      for (int i = 0; i < DEPTH; i = i + 1) begin
        if (!valid_q[i]) ref_free = ref_free + {{IDX_W{1'b0}}, 1'b1};
      end
      if (free_cnt_q !== ref_free ||
          free_ge1_q !== (ref_free >= {{IDX_W{1'b0}}, 1'b1}) ||
          free_ge2_q !== (ref_free >= {{(IDX_W-1){1'b0}}, 2'd2})) begin
        $fatal(1, "core_iq(KIND=%0d): free_cnt_q=%0d ge1=%0b ge2=%0b != ref_free=%0d",
               IQ_KIND, free_cnt_q, free_ge1_q, free_ge2_q, ref_free);
      end
      if (a0_v) begin
        if (trap_flush_i.flush_valid || (br_redir_i.valid && br_redir_i.mispred) || !(|free0_oh)) begin
          $fatal(1, "core_iq(KIND=%0d): illegal a0_v enqueue (flush=%0b mispred=%0b free0_oh=%b)",
                 IQ_KIND, trap_flush_i.flush_valid, br_redir_i.valid && br_redir_i.mispred, free0_oh);
        end
        if (IQ_KIND == 0 && ((a0_uop.fu_cat != FU_ALU && a0_uop.fu_cat != FU_BRU) || a0_uop.is_serial)) begin
          $fatal(1, "core_iq(ALU0): unexpected fu_cat=%0d serial=%0b", a0_uop.fu_cat, a0_uop.is_serial);
        end
        if (IQ_KIND == 2 && (a0_uop.imm[31:12] !== {20{a0_uop.imm[11]}})) begin
          $fatal(1, "core_iq(MEM): non-12b sign-extended imm=0x%08x", a0_uop.imm);
        end
      end
      if (a1_v) begin
        if (!(|free1_oh)) begin
          $fatal(1, "core_iq(KIND=%0d): illegal a1_v enqueue (free1_oh=%b)", IQ_KIND, free1_oh);
        end
        if (IQ_KIND == 0 && ((a1_uop.fu_cat != FU_ALU && a1_uop.fu_cat != FU_BRU) || a1_uop.is_serial)) begin
          $fatal(1, "core_iq(ALU0): unexpected a1 fu_cat=%0d serial=%0b", a1_uop.fu_cat, a1_uop.is_serial);
        end
        if (IQ_KIND == 2 && (a1_uop.imm[31:12] !== {20{a1_uop.imm[11]}})) begin
          $fatal(1, "core_iq(MEM): non-12b sign-extended a1 imm=0x%08x", a1_uop.imm);
        end
      end
    end
  end
`endif

endmodule
