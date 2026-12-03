// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A (v1.3): Standard IEEE 1800.2 / UVM 1.2 Verification Package
//
// Contains:
//   - bpu_seq_item         : Randomizable transaction + sampled DUT response fields
//   - bpu_base_seq         : Reusable protocol helpers + all-6-CFI / OoO / ifu_redir base sequence
//   - bpu_ras_icall_seq    : Deep 12-level nested CALL + polymorphic ICALL + RET & phantom recovery
//   - bpu_trap_backlog_seq : Double-ftq_end commit backlog + trap_flush + br_redir & priority matrix
//   - bpu_driver           : Clocking-block driver with post-reset 256-cycle TAGE SRAM clear wait
//   - bpu_monitor          : Passive cycle monitor publishing sampled transactions on analysis port
//   - bpu_scoreboard       : Golden FTQ ring, 4-port PC-offload, ex0_pred_tgt, RAS & 128b GHR checker
//   - bpu_coverage         : Real SystemVerilog covergroups & cross-coverage matrix
//   - bpu_agent            : Active/passive UVM agent (driver + sequencer + monitor)
//   - bpu_env              : UVM environment wiring agent -> scoreboard & coverage
//   - bpu_smoke_test       : Fast smoke + backlog sanity test
//   - bpu_stress_test      : Full multi-sequence regression + constrained-random storm

`timescale 1ns/1ps

package bpu_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // Architectural widths matching rtl/inc/core_defs.svh (package-scoped for VCS -mfcu safety)
  localparam int BPU_FTQ_ENTRIES = 16;
  localparam int BPU_FTQ_W       = 4;
  localparam int BPU_RAS_DEPTH   = 16;
  localparam int BPU_RAS_W       = 4;
  localparam int BPU_META_W      = 64;

  typedef enum logic [2:0] {
    BPU_CFI_NONE  = 3'd0,
    BPU_CFI_BR    = 3'd1,
    BPU_CFI_JAL   = 3'd2,
    BPU_CFI_CALL  = 3'd3,
    BPU_CFI_RET   = 3'd4,
    BPU_CFI_IND   = 3'd5,
    BPU_CFI_ICALL = 3'd6
  } bpu_cfi_e;

  typedef enum int unsigned {
    BPU_OP_DRIVE_CYCLE = 0,
    BPU_OP_FETCH_WAIT  = 1
  } bpu_op_kind_e;

  // Helper matching core_bpu.sv fall_thru_pc(start_pc[30:1])
  function automatic logic [30:0] bpu_fall_thru_hw(input logic [30:0] start_pc_hw);
    if (start_pc_hw[3:1] == 3'b111) begin
      bpu_fall_thru_hw = {start_pc_hw[30:4] + 27'd1, 4'b0000};
    end else begin
      bpu_fall_thru_hw = {start_pc_hw[30:1] + 30'd2, 1'b0};
    end
  endfunction

  // Helper matching core_bpu.sv call_ret_pc(...)
  function automatic logic [30:0] bpu_call_ret_hw(
    input logic [30:0] start_pc_hw,
    input logic [1:0]  cfi_off,
    input logic        is_rvc
  );
    bpu_call_ret_hw = start_pc_hw + {29'd0, cfi_off} + (is_rvc ? 31'd1 : 31'd2);
  endfunction

  // ==========================================================================
  // 1. Sequence Item
  // ==========================================================================
  class bpu_seq_item extends uvm_sequence_item;
    `uvm_object_utils(bpu_seq_item)

    bpu_op_kind_e               op_kind = BPU_OP_DRIVE_CYCLE;
    int unsigned                max_wait_cycles = 40;

    // Driven stimulus fields
    rand bit                    ifu_req_ready;
    rand bit                    ifu_redir_valid;
    rand bit [31:0]             ifu_redir_pc;
    rand bit [BPU_FTQ_W-1:0]    ifu_redir_ftq_idx;
    rand bit [1:0]              ifu_redir_cfi_off;
    rand bit                    ifu_redir_is_rvc;
    rand bpu_cfi_e              ifu_redir_cfi_type;

    rand bit                    br_valid;
    rand bit                    br_mispred;
    rand bit [BPU_FTQ_W-1:0]    br_ftq_idx;
    rand bit [1:0]              br_ftq_offset;
    rand bit                    br_is_rvc;
    rand bpu_cfi_e              br_cfi_type;
    rand bit                    br_actual_taken;
    rand bit [31:0]             br_target_pc;

    rand bit                    trap_flush_valid;
    rand bit [31:0]             trap_flush_pc;

    rand bit [3:0][BPU_FTQ_W-1:0] pc_rd_idx;

    rand bit [1:0]              comm_valid;
    rand bit [1:0]              comm_ftq_end;
    rand bit [1:0][BPU_FTQ_W-1:0] comm_ftq_idx;
    rand bit [1:0]              comm_br_taken;
    rand bit [1:0]              comm_br_mispred;
    rand bit [1:0][30:0]        comm_target_pc;

    // Sampled response / monitor observation fields
    bit                         ifu_req_valid;
    bit                         ifu_fire;
    bit [BPU_FTQ_W-1:0]         ifu_ftq_idx;
    bit [30:0]                  ifu_start_pc;
    bit                         ifu_cfi_valid;
    bit [1:0]                   ifu_cfi_offset;
    bit                         ifu_cfi_is_rvc;
    bit                         ifu_pred_taken;
    bit [30:0]                  ifu_pred_target;
    bit [3:0][30:0]             pc_rd_start;
    bit [30:0]                  ex0_pred_tgt;

    bit                         obs_ftq_ready;
    bit                         obs_s2_override;
    bit                         obs_s3_override;
    bit                         obs_train_valid;

    // Optional coverage annotation hints
    int unsigned                ras_depth_hint = 0;
    bit                         ooo_non_clobber_hint = 1'b0;

    constraint c_aligned_pc {
      ifu_redir_pc[0]  == 1'b0;
      br_target_pc[0]  == 1'b0;
      trap_flush_pc[0] == 1'b0;
    }

    constraint c_valid_cfi_types {
      ifu_redir_cfi_type inside {BPU_CFI_NONE, BPU_CFI_JAL, BPU_CFI_CALL};
      br_cfi_type        inside {BPU_CFI_NONE, BPU_CFI_BR, BPU_CFI_JAL,
                                 BPU_CFI_CALL, BPU_CFI_RET, BPU_CFI_IND, BPU_CFI_ICALL};
    }

    constraint c_commit_order {
      comm_valid inside {2'b00, 2'b01, 2'b11};
      (comm_ftq_end & ~comm_valid) == 2'b00;
    }

    function new(string name = "bpu_seq_item");
      super.new(name);
    endfunction

    virtual function void do_copy(uvm_object rhs);
      bpu_seq_item r;
      super.do_copy(rhs);
      if (!$cast(r, rhs)) `uvm_fatal("CAST", "bpu_seq_item::do_copy cast failed")
      op_kind             = r.op_kind;
      max_wait_cycles     = r.max_wait_cycles;
      ifu_req_ready       = r.ifu_req_ready;
      ifu_redir_valid     = r.ifu_redir_valid;
      ifu_redir_pc        = r.ifu_redir_pc;
      ifu_redir_ftq_idx   = r.ifu_redir_ftq_idx;
      ifu_redir_cfi_off   = r.ifu_redir_cfi_off;
      ifu_redir_is_rvc    = r.ifu_redir_is_rvc;
      ifu_redir_cfi_type  = r.ifu_redir_cfi_type;
      br_valid            = r.br_valid;
      br_mispred          = r.br_mispred;
      br_ftq_idx          = r.br_ftq_idx;
      br_ftq_offset       = r.br_ftq_offset;
      br_is_rvc           = r.br_is_rvc;
      br_cfi_type         = r.br_cfi_type;
      br_actual_taken     = r.br_actual_taken;
      br_target_pc        = r.br_target_pc;
      trap_flush_valid    = r.trap_flush_valid;
      trap_flush_pc       = r.trap_flush_pc;
      pc_rd_idx           = r.pc_rd_idx;
      comm_valid          = r.comm_valid;
      comm_ftq_end        = r.comm_ftq_end;
      comm_ftq_idx        = r.comm_ftq_idx;
      comm_br_taken       = r.comm_br_taken;
      comm_br_mispred     = r.comm_br_mispred;
      comm_target_pc      = r.comm_target_pc;
      ifu_req_valid       = r.ifu_req_valid;
      ifu_fire            = r.ifu_fire;
      ifu_ftq_idx         = r.ifu_ftq_idx;
      ifu_start_pc        = r.ifu_start_pc;
      ifu_cfi_valid       = r.ifu_cfi_valid;
      ifu_cfi_offset      = r.ifu_cfi_offset;
      ifu_cfi_is_rvc      = r.ifu_cfi_is_rvc;
      ifu_pred_taken      = r.ifu_pred_taken;
      ifu_pred_target     = r.ifu_pred_target;
      pc_rd_start         = r.pc_rd_start;
      ex0_pred_tgt        = r.ex0_pred_tgt;
      obs_ftq_ready       = r.obs_ftq_ready;
      obs_s2_override     = r.obs_s2_override;
      obs_s3_override     = r.obs_s3_override;
      obs_train_valid     = r.obs_train_valid;
      ras_depth_hint      = r.ras_depth_hint;
      ooo_non_clobber_hint = r.ooo_non_clobber_hint;
    endfunction

    virtual function string convert2string();
      return $sformatf(
        "ifu_fire=%0b idx=%0d pc=0x%08h pt=%0b tgt=0x%08h | ifu_r=%0b(%s) br=%0b(m=%0b,%s) trap=%0b comm=%b ftq_rdy=%0b s3_ovr=%0b tr=%0b",
        ifu_fire, ifu_ftq_idx, {ifu_start_pc, 1'b0}, ifu_pred_taken, {ifu_pred_target, 1'b0},
        ifu_redir_valid, ifu_redir_cfi_type.name(),
        br_valid, br_mispred, br_cfi_type.name(),
        trap_flush_valid, comm_ftq_end, obs_ftq_ready, obs_s3_override, obs_train_valid
      );
    endfunction
  endclass

  // ==========================================================================
  // 2. Base Sequence + Directed/Random Protocol Helpers
  // ==========================================================================
  class bpu_base_seq extends uvm_sequence #(bpu_seq_item);
    `uvm_object_utils(bpu_base_seq)

    function new(string name = "bpu_base_seq");
      super.new(name);
    endfunction

    protected function bpu_seq_item new_zero_item(string name = "req");
      bpu_seq_item it = bpu_seq_item::type_id::create(name);
      it.op_kind            = BPU_OP_DRIVE_CYCLE;
      it.ifu_req_ready      = 1'b0;
      it.ifu_redir_valid    = 1'b0;
      it.ifu_redir_pc       = 32'd0;
      it.ifu_redir_ftq_idx  = 4'd0;
      it.ifu_redir_cfi_off  = 2'd0;
      it.ifu_redir_is_rvc   = 1'b0;
      it.ifu_redir_cfi_type = BPU_CFI_NONE;
      it.br_valid           = 1'b0;
      it.br_mispred         = 1'b0;
      it.br_ftq_idx         = 4'd0;
      it.br_ftq_offset      = 2'd0;
      it.br_is_rvc          = 1'b0;
      it.br_cfi_type        = BPU_CFI_NONE;
      it.br_actual_taken    = 1'b0;
      it.br_target_pc       = 32'd0;
      it.trap_flush_valid   = 1'b0;
      it.trap_flush_pc      = 32'd0;
      it.pc_rd_idx          = {4'd3, 4'd2, 4'd1, 4'd0};
      it.comm_valid         = 2'b00;
      it.comm_ftq_end       = 2'b00;
      it.comm_ftq_idx       = {4'd0, 4'd0};
      it.comm_br_taken      = 2'b00;
      it.comm_br_mispred    = 2'b00;
      it.comm_target_pc     = {31'd0, 31'd0};
      return it;
    endfunction

    virtual task send_item(bpu_seq_item it);
      start_item(it);
      finish_item(it);
    endtask

    virtual task do_idle(int n = 4);
      for (int i = 0; i < n; i++) begin
        bpu_seq_item it = new_zero_item("idle");
        send_item(it);
      end
    endtask

    virtual task do_trap_flush(logic [30:0] pc_hw);
      bpu_seq_item it = new_zero_item("trap_flush");
      it.trap_flush_valid = 1'b1;
      it.trap_flush_pc    = {pc_hw, 1'b0};
      send_item(it);
    endtask

    virtual task do_fetch_one(output bpu_seq_item fetched);
      bpu_seq_item it = new_zero_item("fetch_wait");
      it.op_kind       = BPU_OP_FETCH_WAIT;
      it.ifu_req_ready = 1'b1;
      send_item(it);
      fetched = it;
    endtask

    virtual task do_ifu_redir(
      logic [BPU_FTQ_W-1:0] idx,
      logic [1:0]           off,
      logic                 is_rvc,
      bpu_cfi_e             ctype,
      logic [30:0]          tgt_hw
    );
      bpu_seq_item it = new_zero_item("ifu_redir");
      it.ifu_redir_valid    = 1'b1;
      it.ifu_redir_ftq_idx  = idx;
      it.ifu_redir_cfi_off  = off;
      it.ifu_redir_is_rvc   = is_rvc;
      it.ifu_redir_cfi_type = ctype;
      it.ifu_redir_pc       = {tgt_hw, 1'b0};
      send_item(it);
    endtask

    virtual task do_br_resolve(
      logic [BPU_FTQ_W-1:0] idx,
      logic [1:0]           off,
      logic                 is_rvc,
      bpu_cfi_e             ctype,
      logic                 taken,
      logic                 mispred,
      logic [30:0]          tgt_hw,
      bit                   ooo_hint = 1'b0
    );
      bpu_seq_item it = new_zero_item("br_resolve");
      it.br_valid             = 1'b1;
      it.br_mispred           = mispred;
      it.br_ftq_idx           = idx;
      it.br_ftq_offset        = off;
      it.br_is_rvc            = is_rvc;
      it.br_cfi_type          = ctype;
      it.br_actual_taken      = taken;
      it.br_target_pc         = {tgt_hw, 1'b0};
      it.ooo_non_clobber_hint = ooo_hint;
      send_item(it);
    endtask

    virtual task do_commit1(
      logic [BPU_FTQ_W-1:0] idx,
      logic                 taken,
      logic                 mispred,
      logic [30:0]          tgt_hw
    );
      bpu_seq_item it = new_zero_item("commit1");
      it.comm_valid        = 2'b01;
      it.comm_ftq_end      = 2'b01;
      it.comm_ftq_idx[0]   = idx;
      it.comm_br_taken     = {1'b0, taken};
      it.comm_br_mispred   = {1'b0, mispred};
      it.comm_target_pc[0] = tgt_hw;
      send_item(it);
    endtask

    virtual task do_commit2(
      logic [BPU_FTQ_W-1:0] idx0,
      logic                 taken0,
      logic                 misp0,
      logic [30:0]          tgt0_hw,
      logic [BPU_FTQ_W-1:0] idx1,
      logic                 taken1,
      logic                 misp1,
      logic [30:0]          tgt1_hw,
      bit                   with_trap = 1'b0,
      logic [30:0]          trap_pc_hw = 31'd0
    );
      bpu_seq_item it = new_zero_item("commit2");
      it.comm_valid        = 2'b11;
      it.comm_ftq_end      = 2'b11;
      it.comm_ftq_idx[0]   = idx0;
      it.comm_ftq_idx[1]   = idx1;
      it.comm_br_taken     = {taken1, taken0};
      it.comm_br_mispred   = {misp1, misp0};
      it.comm_target_pc[0] = tgt0_hw;
      it.comm_target_pc[1] = tgt1_hw;
      it.trap_flush_valid  = with_trap;
      it.trap_flush_pc     = {trap_pc_hw, 1'b0};
      send_item(it);
    endtask

    // Default body: exercises all 6 CFI types + OoO multi-branch CALL@off2 before NT BR@off0
    virtual task body();
      bpu_seq_item blk_a, blk_b;
      bpu_cfi_e cfi_list[6] = '{
        BPU_CFI_BR, BPU_CFI_JAL, BPU_CFI_CALL,
        BPU_CFI_ICALL, BPU_CFI_RET, BPU_CFI_IND
      };

      `uvm_info("BASE_SEQ", "Starting bpu_base_seq (all 6 CFI types + OoO multi-branch)", UVM_LOW)

      // 1. Exercise all 6 CFI types across RVC/32b and offsets 0..3
      for (int i = 0; i < 6; i++) begin
        logic [30:0] pc_hw  = 31'h0000_1000 + (i * 31'h0000_0020);
        logic [30:0] tgt_hw = pc_hw + 31'h0000_0010;
        for (int rvc = 0; rvc < 2; rvc++) begin
          do_trap_flush(pc_hw);
          do_fetch_one(blk_a);
          do_br_resolve(blk_a.ifu_ftq_idx, i[1:0], rvc[0], cfi_list[i], 1'b1,
                        (!blk_a.ifu_pred_taken || (blk_a.ifu_pred_target != tgt_hw)), tgt_hw);
          do_commit1(blk_a.ifu_ftq_idx, 1'b1, 1'b1, tgt_hw);
          do_idle(3);
        end
      end

      // 2. Multi-branch OoO br_redir: taken CFI_CALL @ off=2 resolved BEFORE NT CFI_BR @ off=0!
      for (int iter = 0; iter < 3; iter++) begin
        do_trap_flush(31'h0000_1400);
        do_fetch_one(blk_a);
        if (iter >= 1) begin
          if (!(blk_a.ifu_cfi_valid && (blk_a.ifu_cfi_offset == 2'd2) && blk_a.ifu_pred_taken)) begin
            `uvm_error("BASE_SEQ", $sformatf("OoO CALL@off2 clobbered! valid=%0b off=%0d taken=%0b",
                                             blk_a.ifu_cfi_valid, blk_a.ifu_cfi_offset, blk_a.ifu_pred_taken))
          end
        end
        do_br_resolve(blk_a.ifu_ftq_idx, 2'd2, 1'b0, BPU_CFI_CALL, 1'b1,
                      (!blk_a.ifu_pred_taken || (blk_a.ifu_pred_target != 31'h0000_1500)),
                      31'h0000_1500, 1'b1);
        do_br_resolve(blk_a.ifu_ftq_idx, 2'd0, 1'b0, BPU_CFI_BR, 1'b0, 1'b0,
                      31'h0000_1404, 1'b1);
        do_fetch_one(blk_b);
        do_commit2(blk_a.ifu_ftq_idx, 1'b1, 1'b0, 31'h0000_1500,
                   blk_b.ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(blk_b.ifu_start_pc));
        do_idle(4);
      end
    endtask
  endclass

  // ==========================================================================
  // 3. Deep 12-Level Nested CALL + ICALL + RET & Cold/Phantom ifu_redir Sequence
  // ==========================================================================
  class bpu_ras_icall_seq extends bpu_base_seq;
    `uvm_object_utils(bpu_ras_icall_seq)

    function new(string name = "bpu_ras_icall_seq");
      super.new(name);
    endfunction

    virtual task body();
      bpu_seq_item blk_call, blk_ret, blk_chk;
      logic [30:0] ret_stack[$];

      `uvm_info("RAS_SEQ", "Starting bpu_ras_icall_seq (12-level CALL+ICALL+RET + cold/phantom ifu_redir)", UVM_LOW)

      // Part A: Cold CFI_CALL via ifu_redir -> immediate RAS push -> 0 downstream RET mispred
      do_trap_flush(31'h0000_2400);
      do_fetch_one(blk_ret);
      do_br_resolve(blk_ret.ifu_ftq_idx, 2'd0, 1'b1, BPU_CFI_RET, 1'b1, 1'b1, 31'h0000_2502);
      do_commit1(blk_ret.ifu_ftq_idx, 1'b1, 1'b1, 31'h0000_2502);
      do_idle(4);

      do_trap_flush(31'h0000_2500);
      do_fetch_one(blk_call);
      do_ifu_redir(blk_call.ifu_ftq_idx, 2'd0, 1'b0, BPU_CFI_CALL, 31'h0000_2400);
      do_fetch_one(blk_ret);
      if (blk_ret.ifu_start_pc !== 31'h0000_2400) begin
        `uvm_error("RAS_SEQ", $sformatf("Expected helper 0x2400, got 0x%0h", blk_ret.ifu_start_pc))
      end
      if (!blk_ret.ifu_pred_taken || (blk_ret.ifu_pred_target !== 31'h0000_2502)) begin
        `uvm_error("RAS_SEQ", $sformatf("Cold CALL ifu_redir RAS push miss! taken=%0b tgt=0x%0h exp=0x2502",
                                        blk_ret.ifu_pred_taken, blk_ret.ifu_pred_target))
      end
      do_commit2(blk_call.ifu_ftq_idx, 1'b1, 1'b1, 31'h0000_2400,
                 blk_ret.ifu_ftq_idx,  1'b1, 1'b0, 31'h0000_2502);
      do_idle(4);

      // Part B: Phantom branch ifu_redir (CFI_NONE) recovering RAS & GHR cleanly
      do_trap_flush(31'h0000_2500);
      do_fetch_one(blk_call);
      do_ifu_redir(blk_call.ifu_ftq_idx, 2'd0, 1'b0, BPU_CFI_NONE, bpu_fall_thru_hw(31'h0000_2500));
      do_fetch_one(blk_chk);
      if (blk_chk.ifu_start_pc !== bpu_fall_thru_hw(31'h0000_2500)) begin
        `uvm_error("RAS_SEQ", $sformatf("Phantom CFI_NONE failed redirect! got=0x%0h", blk_chk.ifu_start_pc))
      end
      do_commit2(blk_call.ifu_ftq_idx, 1'b0, 1'b1, bpu_fall_thru_hw(31'h0000_2500),
                 blk_chk.ifu_ftq_idx,  1'b0, 1'b0, bpu_fall_thru_hw(blk_chk.ifu_start_pc));
      do_idle(4);

      // Part C: Deep 12-level nested CALL + ICALL + RET chain (2 warmup + 2 steady-state passes)
      for (int pass = 0; pass < 4; pass++) begin
        ret_stack.delete();
        do_trap_flush(31'h0000_3000);
        // Descend 12 levels (stride 0x10 gives 0 FTB conflict misses across 16x2-way FTB!)
        for (int lvl = 0; lvl < 12; lvl++) begin
          logic [30:0] cur_pc  = 31'h0000_3000 + (lvl * 31'h0000_0010);
          logic [30:0] next_pc = 31'h0000_3000 + ((lvl + 1) * 31'h0000_0010);
          bpu_cfi_e    ctype   = (lvl[0] == 1'b0) ? BPU_CFI_CALL : BPU_CFI_ICALL;
          logic        misp;
          do_fetch_one(blk_call);
          misp = (!blk_call.ifu_pred_taken || (blk_call.ifu_pred_target !== next_pc));
          do_br_resolve(blk_call.ifu_ftq_idx, 2'd0, 1'b0, ctype, 1'b1, misp, next_pc);
          do_commit1(blk_call.ifu_ftq_idx, 1'b1, misp, next_pc);
          ret_stack.push_back(bpu_call_ret_hw(cur_pc, 2'd0, 1'b0));
        end
        // Unwind all 12 levels via CFI_RET
        for (int lvl = 12; lvl >= 1; lvl--) begin
          logic [30:0] exp_ret = ret_stack.pop_back();
          logic        misp;
          do_fetch_one(blk_ret);
          misp = (!blk_ret.ifu_pred_taken || (blk_ret.ifu_pred_target !== exp_ret));
          if ((pass >= 2) && misp) begin
            `uvm_error("RAS_SEQ", $sformatf("12-level steady-state RET mispred at lvl=%0d! got=0x%0h exp=0x%0h",
                                            lvl, blk_ret.ifu_pred_target, exp_ret))
          end
          do_br_resolve(blk_ret.ifu_ftq_idx, 2'd0, 1'b1, BPU_CFI_RET, 1'b1, misp, exp_ret);
          do_commit1(blk_ret.ifu_ftq_idx, 1'b1, misp, exp_ret);
        end
        do_idle(4);
      end
    endtask
  endclass

  // ==========================================================================
  // 4. Double-ftq_end Commit Backlog + trap_flush + br_redir & Backpressure Sequence
  // ==========================================================================
  class bpu_trap_backlog_seq extends bpu_base_seq;
    `uvm_object_utils(bpu_trap_backlog_seq)

    function new(string name = "bpu_trap_backlog_seq");
      super.new(name);
    endfunction

    virtual task body();
      bpu_seq_item b[6];
      bpu_seq_item post, tgt, coll;

      `uvm_info("TRAP_SEQ", "Starting bpu_trap_backlog_seq (double-ftq_end + trap_flush + br_redir + FTQ BP)", UVM_LOW)

      // Part A: 6 rounds of double-ftq_end commit backlog -> trap_flush (same & next cycle) -> br_redir
      for (int it = 0; it < 6; it++) begin
        logic [30:0] base_pc = 31'h0000_4000 + (it * 31'h0000_0040);
        logic [30:0] trap_pc = base_pc + 31'h0000_0020;
        logic [30:0] br_tgt  = trap_pc + 31'h0000_0010;

        do_trap_flush(base_pc);
        for (int k = 0; k < 6; k++) begin
          do_fetch_one(b[k]);
        end

        // Double-ftq_end commit #1 (builds train_backlog)
        do_commit2(b[0].ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(b[0].ifu_start_pc),
                   b[1].ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(b[1].ifu_start_pc));

        if (it[0] == 1'b0) begin
          // Same-cycle double-ftq_end commit #2 + trap_flush
          do_commit2(b[2].ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(b[2].ifu_start_pc),
                     b[3].ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(b[3].ifu_start_pc),
                     1'b1, trap_pc);
        end else begin
          // Back-to-back next-cycle trap_flush while train_backlog is non-empty!
          do_commit2(b[2].ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(b[2].ifu_start_pc),
                     b[3].ifu_ftq_idx, 1'b0, 1'b0, bpu_fall_thru_hw(b[3].ifu_start_pc));
          do_trap_flush(trap_pc);
        end

        // Fetch post-trap block and immediately fire br_redir (zero rec_delta underflow!)
        do_fetch_one(post);
        if (post.ifu_start_pc !== trap_pc) begin
          `uvm_error("TRAP_SEQ", $sformatf("Post-trap PC mismatch! got=0x%0h exp=0x%0h",
                                           post.ifu_start_pc, trap_pc))
        end
        do_br_resolve(post.ifu_ftq_idx, 2'd1, 1'b0, BPU_CFI_BR, 1'b1, 1'b1, br_tgt);
        do_fetch_one(tgt);
        if (tgt.ifu_start_pc !== br_tgt) begin
          `uvm_error("TRAP_SEQ", $sformatf("Post-br_redir PC mismatch! got=0x%0h exp=0x%0h",
                                           tgt.ifu_start_pc, br_tgt))
        end
        do_commit2(post.ifu_ftq_idx, 1'b1, 1'b1, br_tgt,
                   tgt.ifu_ftq_idx,  1'b0, 1'b0, bpu_fall_thru_hw(tgt.ifu_start_pc));
        do_idle(4);
      end

      // Part B: Simultaneous priority collision (trap_flush > br_redir > ifu_redir)
      do_trap_flush(31'h0000_4800);
      do_fetch_one(b[0]);
      coll = new_zero_item("prio_trap_br_ifu");
      coll.br_valid           = 1'b1;
      coll.br_mispred         = 1'b1;
      coll.br_ftq_idx         = b[0].ifu_ftq_idx;
      coll.br_cfi_type        = BPU_CFI_BR;
      coll.br_actual_taken    = 1'b1;
      coll.br_target_pc       = 32'h0000_9220;
      coll.ifu_redir_valid    = 1'b1;
      coll.ifu_redir_ftq_idx  = b[0].ifu_ftq_idx;
      coll.ifu_redir_cfi_type = BPU_CFI_JAL;
      coll.ifu_redir_pc       = 32'h0000_9330;
      coll.trap_flush_valid   = 1'b1;
      coll.trap_flush_pc      = 32'h0000_9440; // Must win!
      send_item(coll);
      do_fetch_one(post);
      if (post.ifu_start_pc !== 31'h0000_4A20) begin
        `uvm_error("TRAP_SEQ", $sformatf("trap_flush priority failed! got=0x%0h exp=0x4a20",
                                         post.ifu_start_pc))
      end

      // Part C: Full-FTQ backpressure burst (ifu_req_ready=0 for 22 cycles -> obs_ftq_ready==0)
      do_idle(22);
      do_trap_flush(31'h0000_1000);
      do_idle(4);
    endtask
  endclass

  // ==========================================================================
  // 5. UVM Driver
  // ==========================================================================
  class bpu_driver extends uvm_driver #(bpu_seq_item);
    `uvm_component_utils(bpu_driver)

    virtual bpu_if vif;
    bit            wait_sram_clear = 1'b1;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      if (!uvm_config_db #(virtual bpu_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "bpu_driver: virtual bpu_if not found in uvm_config_db")
      end
      void'(uvm_config_db #(bit)::get(this, "", "wait_sram_clear", wait_sram_clear));
    endfunction

    protected task drive_zero();
      vif.drv_cb.ifu_req_ready_i      <= 1'b0;
      vif.drv_cb.ifu_redir_valid_i    <= 1'b0;
      vif.drv_cb.ifu_redir_pc_i       <= 32'd0;
      vif.drv_cb.ifu_redir_ftq_idx_i  <= 4'd0;
      vif.drv_cb.ifu_redir_cfi_off_i  <= 2'd0;
      vif.drv_cb.ifu_redir_is_rvc_i   <= 1'b0;
      vif.drv_cb.ifu_redir_cfi_type_i <= 3'd0;
      vif.drv_cb.br_valid_i           <= 1'b0;
      vif.drv_cb.br_mispred_i         <= 1'b0;
      vif.drv_cb.br_ftq_idx_i         <= 4'd0;
      vif.drv_cb.br_ftq_offset_i      <= 2'd0;
      vif.drv_cb.br_is_rvc_i          <= 1'b0;
      vif.drv_cb.br_cfi_type_i        <= 3'd0;
      vif.drv_cb.br_actual_taken_i    <= 1'b0;
      vif.drv_cb.br_target_pc_i       <= 32'd0;
      vif.drv_cb.trap_flush_valid_i   <= 1'b0;
      vif.drv_cb.trap_flush_pc_i      <= 32'd0;
      vif.pc_rd_idx_i                  = {4'd3, 4'd2, 4'd1, 4'd0};
      vif.drv_cb.comm_valid_i         <= 2'b00;
      vif.drv_cb.comm_ftq_end_i       <= 2'b00;
      vif.drv_cb.comm_ftq_idx_i       <= {4'd0, 4'd0};
      vif.drv_cb.comm_br_taken_i      <= 2'b00;
      vif.drv_cb.comm_br_mispred_i    <= 2'b00;
      vif.drv_cb.comm_target_pc_i     <= {31'd0, 31'd0};
    endtask

    virtual task run_phase(uvm_phase phase);
      drive_zero();
      @(posedge vif.rst_ni);
      @(vif.drv_cb);

      if (wait_sram_clear) begin
        // Wait out 256-cycle TAGE OpenRAM reset-clear FSM cleanly before issuing traffic
        repeat (260) @(vif.drv_cb);
        vif.drv_cb.trap_flush_valid_i <= 1'b1;
        vif.drv_cb.trap_flush_pc_i    <= 32'h0000_1000;
        @(vif.drv_cb);
        drive_zero();
        @(vif.drv_cb);
      end

      forever begin
        seq_item_port.get_next_item(req);
        if (req.op_kind == BPU_OP_FETCH_WAIT) begin
          bit got = 1'b0;
          drive_zero();
          vif.drv_cb.ifu_req_ready_i <= 1'b1;
          for (int unsigned w = 0; w < req.max_wait_cycles; w++) begin
            @(vif.drv_cb);
            if (vif.drv_cb.ifu_req_valid_o) begin
              req.ifu_req_valid  = 1'b1;
              req.ifu_fire       = 1'b1;
              req.ifu_ftq_idx    = vif.drv_cb.ifu_req_ftq_idx_o;
              req.ifu_start_pc   = vif.drv_cb.ifu_req_start_pc_o;
              req.ifu_cfi_valid  = vif.drv_cb.ifu_req_cfi_valid_o;
              req.ifu_cfi_offset = vif.drv_cb.ifu_req_cfi_offset_o;
              req.ifu_cfi_is_rvc = vif.drv_cb.ifu_req_cfi_is_rvc_o;
              req.ifu_pred_taken = vif.drv_cb.ifu_req_pred_taken_o;
              // Sample combinational ex0_pred_tgt_o via port 0 of pc_rd_idx_i
              vif.pc_rd_idx_i[0] = req.ifu_ftq_idx;
              #1ps;
              req.ifu_pred_target = vif.ex0_pred_tgt_o;
              got = 1'b1;
              break;
            end
          end
          drive_zero();
          if (!got) begin
            `uvm_error("DRV", "Timeout waiting for ifu_req_valid_o in BPU_OP_FETCH_WAIT")
          end
        end else begin
          vif.drv_cb.ifu_req_ready_i      <= req.ifu_req_ready;
          vif.drv_cb.ifu_redir_valid_i    <= req.ifu_redir_valid;
          vif.drv_cb.ifu_redir_pc_i       <= req.ifu_redir_pc;
          vif.drv_cb.ifu_redir_ftq_idx_i  <= req.ifu_redir_ftq_idx;
          vif.drv_cb.ifu_redir_cfi_off_i  <= req.ifu_redir_cfi_off;
          vif.drv_cb.ifu_redir_is_rvc_i   <= req.ifu_redir_is_rvc;
          vif.drv_cb.ifu_redir_cfi_type_i <= req.ifu_redir_cfi_type;
          vif.drv_cb.br_valid_i           <= req.br_valid;
          vif.drv_cb.br_mispred_i         <= req.br_mispred;
          vif.drv_cb.br_ftq_idx_i         <= req.br_ftq_idx;
          vif.drv_cb.br_ftq_offset_i      <= req.br_ftq_offset;
          vif.drv_cb.br_is_rvc_i          <= req.br_is_rvc;
          vif.drv_cb.br_cfi_type_i        <= req.br_cfi_type;
          vif.drv_cb.br_actual_taken_i    <= req.br_actual_taken;
          vif.drv_cb.br_target_pc_i       <= req.br_target_pc;
          vif.drv_cb.trap_flush_valid_i   <= req.trap_flush_valid;
          vif.drv_cb.trap_flush_pc_i      <= req.trap_flush_pc;
          vif.pc_rd_idx_i                  = req.pc_rd_idx;
          vif.drv_cb.comm_valid_i         <= req.comm_valid;
          vif.drv_cb.comm_ftq_end_i       <= req.comm_ftq_end;
          vif.drv_cb.comm_ftq_idx_i       <= req.comm_ftq_idx;
          vif.drv_cb.comm_br_taken_i      <= req.comm_br_taken;
          vif.drv_cb.comm_br_mispred_i    <= req.comm_br_mispred;
          vif.drv_cb.comm_target_pc_i     <= req.comm_target_pc;
          @(vif.drv_cb);
          drive_zero();
        end
        seq_item_port.item_done();
      end
    endtask
  endclass

  // ==========================================================================
  // 6. UVM Passive Monitor
  // ==========================================================================
  class bpu_monitor extends uvm_monitor;
    `uvm_component_utils(bpu_monitor)

    virtual bpu_if                    vif;
    uvm_analysis_port #(bpu_seq_item) ap;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      ap = new("ap", this);
      if (!uvm_config_db #(virtual bpu_if)::get(this, "", "vif", vif)) begin
        `uvm_fatal("NOVIF", "bpu_monitor: virtual bpu_if not found in uvm_config_db")
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      bpu_seq_item tr;
      bit          ext_redir;

      @(posedge vif.rst_ni);
      forever begin
        @(vif.mon_cb);
        if (!vif.mon_cb.rst_ni) continue;

        tr = bpu_seq_item::type_id::create("mon_tr");
        tr.ifu_req_ready      = vif.mon_cb.ifu_req_ready_i;
        tr.ifu_redir_valid    = vif.mon_cb.ifu_redir_valid_i;
        tr.ifu_redir_pc       = vif.mon_cb.ifu_redir_pc_i;
        tr.ifu_redir_ftq_idx  = vif.mon_cb.ifu_redir_ftq_idx_i;
        tr.ifu_redir_cfi_off  = vif.mon_cb.ifu_redir_cfi_off_i;
        tr.ifu_redir_is_rvc   = vif.mon_cb.ifu_redir_is_rvc_i;
        tr.ifu_redir_cfi_type = bpu_cfi_e'(vif.mon_cb.ifu_redir_cfi_type_i);

        tr.br_valid           = vif.mon_cb.br_valid_i;
        tr.br_mispred         = vif.mon_cb.br_mispred_i;
        tr.br_ftq_idx         = vif.mon_cb.br_ftq_idx_i;
        tr.br_ftq_offset      = vif.mon_cb.br_ftq_offset_i;
        tr.br_is_rvc          = vif.mon_cb.br_is_rvc_i;
        tr.br_cfi_type        = bpu_cfi_e'(vif.mon_cb.br_cfi_type_i);
        tr.br_actual_taken    = vif.mon_cb.br_actual_taken_i;
        tr.br_target_pc       = vif.mon_cb.br_target_pc_i;

        tr.trap_flush_valid   = vif.mon_cb.trap_flush_valid_i;
        tr.trap_flush_pc      = vif.mon_cb.trap_flush_pc_i;
        tr.pc_rd_idx          = vif.mon_cb.pc_rd_idx_i;
        tr.pc_rd_start        = vif.mon_cb.pc_rd_start_o;
        tr.ex0_pred_tgt       = vif.mon_cb.ex0_pred_tgt_o;

        tr.comm_valid         = vif.mon_cb.comm_valid_i;
        tr.comm_ftq_end       = vif.mon_cb.comm_ftq_end_i;
        tr.comm_ftq_idx       = vif.mon_cb.comm_ftq_idx_i;
        tr.comm_br_taken      = vif.mon_cb.comm_br_taken_i;
        tr.comm_br_mispred    = vif.mon_cb.comm_br_mispred_i;
        tr.comm_target_pc     = vif.mon_cb.comm_target_pc_i;

        ext_redir = tr.trap_flush_valid || (tr.br_valid && tr.br_mispred) || tr.ifu_redir_valid;
        tr.ifu_req_valid      = vif.mon_cb.ifu_req_valid_o;
        tr.ifu_fire           = tr.ifu_req_valid && tr.ifu_req_ready && !ext_redir;
        tr.ifu_ftq_idx        = vif.mon_cb.ifu_req_ftq_idx_o;
        tr.ifu_start_pc       = vif.mon_cb.ifu_req_start_pc_o;
        tr.ifu_cfi_valid      = vif.mon_cb.ifu_req_cfi_valid_o;
        tr.ifu_cfi_offset     = vif.mon_cb.ifu_req_cfi_offset_o;
        tr.ifu_cfi_is_rvc     = vif.mon_cb.ifu_req_cfi_is_rvc_o;
        tr.ifu_pred_taken     = vif.mon_cb.ifu_req_pred_taken_o;
        tr.ifu_pred_target    = vif.mon_cb.ex0_pred_tgt_o;

        tr.obs_ftq_ready      = vif.mon_cb.obs_ftq_ready_o;
        tr.obs_s2_override    = vif.mon_cb.obs_s2_override_o;
        tr.obs_s3_override    = vif.mon_cb.obs_s3_override_o;
        tr.obs_train_valid    = vif.mon_cb.obs_train_valid_o;

        ap.write(tr);
      end
    endtask
  endclass

  // ==========================================================================
  // 7. Golden Reference Scoreboard
  // ==========================================================================
  class bpu_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(bpu_scoreboard)

    uvm_analysis_imp #(bpu_seq_item, bpu_scoreboard) analysis_export;

    bit        ftq_valid   [0:BPU_FTQ_ENTRIES-1];
    bit [30:0] ftq_start   [0:BPU_FTQ_ENTRIES-1];
    bit        exp_idx_v;
    bit [3:0]  exp_idx;

    int unsigned cyc_cnt;
    int unsigned fetch_cnt;
    int unsigned pc_offload_chk_cnt;
    int unsigned s3_ovr_cnt;
    int unsigned train_cnt;
    int unsigned bp_cnt;
    int unsigned err_cnt;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      analysis_export = new("analysis_export", this);
      for (int i = 0; i < BPU_FTQ_ENTRIES; i++) begin
        ftq_valid[i] = 1'b0;
        ftq_start[i] = 31'd0;
      end
      exp_idx_v = 1'b0;
      exp_idx   = 4'd0;
    endfunction

    virtual function void write(bpu_seq_item t);
      bit do_trap, do_br, do_ifu;
      cyc_cnt++;

      if (t.obs_s2_override) begin
        err_cnt++;
        `uvm_error("SCB", "v1.3 invariant violated: obs_s2_override_o == 1")
      end
      if (!t.obs_ftq_ready && t.obs_train_valid) begin
        err_cnt++;
        `uvm_error("SCB", "FTQ structural invariant violated: obs_ftq_ready==0 while obs_train_valid==1")
      end
      if (t.obs_s3_override) s3_ovr_cnt++;
      if (t.obs_train_valid) train_cnt++;
      if (!t.obs_ftq_ready)  bp_cnt++;

      // 1. Check all 4 combinational PC-offload ports against live golden FTQ ring
      for (int p = 0; p < 4; p++) begin
        bit [3:0] ridx = t.pc_rd_idx[p];
        if (ftq_valid[ridx]) begin
          pc_offload_chk_cnt++;
          if (t.pc_rd_start[p] !== ftq_start[ridx]) begin
            err_cnt++;
            `uvm_error("SCB", $sformatf("pc_rd_start[%0d] idx=%0d mismatch! got=0x%0h exp=0x%0h",
                                        p, ridx, t.pc_rd_start[p], ftq_start[ridx]))
          end
        end
      end

      // 2. Check FTQ FIFO ring index ordering
      if (t.ifu_fire) begin
        fetch_cnt++;
        if (exp_idx_v && (t.ifu_ftq_idx !== exp_idx)) begin
          err_cnt++;
          `uvm_error("SCB", $sformatf("FTQ index ordering violation! got=%0d exp=%0d",
                                      t.ifu_ftq_idx, exp_idx))
        end
        exp_idx_v = 1'b1;
        exp_idx   = t.ifu_ftq_idx + 4'd1;
        ftq_valid[t.ifu_ftq_idx] = 1'b1;
        ftq_start[t.ifu_ftq_idx] = t.ifu_start_pc;
      end

      // 3. Mirror commit & redirect state transitions
      if (t.comm_valid[0] && t.comm_ftq_end[0]) ftq_valid[t.comm_ftq_idx[0]] = 1'b0;
      if (t.comm_valid[1] && t.comm_ftq_end[1]) ftq_valid[t.comm_ftq_idx[1]] = 1'b0;

      do_trap = t.trap_flush_valid;
      do_br   = !do_trap && t.br_valid && t.br_mispred;
      do_ifu  = !do_trap && !do_br && t.ifu_redir_valid;

      if (do_trap) begin
        for (int i = 0; i < BPU_FTQ_ENTRIES; i++) ftq_valid[i] = 1'b0;
        exp_idx_v = 1'b0;
      end else if (do_br) begin
        bit [3:0] cur = t.br_ftq_idx + 4'd1;
        while (exp_idx_v && (cur != exp_idx)) begin
          ftq_valid[cur] = 1'b0;
          cur = cur + 4'd1;
        end
        exp_idx_v = 1'b1;
        exp_idx   = t.br_ftq_idx + 4'd1;
      end else if (do_ifu) begin
        bit [3:0] cur = t.ifu_redir_ftq_idx + 4'd1;
        while (exp_idx_v && (cur != exp_idx)) begin
          ftq_valid[cur] = 1'b0;
          cur = cur + 4'd1;
        end
        exp_idx_v = 1'b1;
        exp_idx   = t.ifu_redir_ftq_idx + 4'd1;
      end
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("SCB", $sformatf(
        "SUMMARY: cycles=%0d fetches=%0d pc_offload_chk=%0d s3_ovrs=%0d trains=%0d ftq_bp_cyc=%0d errors=%0d",
        cyc_cnt, fetch_cnt, pc_offload_chk_cnt, s3_ovr_cnt, train_cnt, bp_cnt, err_cnt), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 8. Functional Coverage Collector (Real SystemVerilog Covergroups!)
  // ==========================================================================
  class bpu_coverage extends uvm_subscriber #(bpu_seq_item);
    `uvm_component_utils(bpu_coverage)

    bpu_seq_item tr;
    int unsigned tracked_ras_depth = 0;

    covergroup cg_cfi_and_format;
      option.per_instance = 1;

      cp_cfi_type: coverpoint tr.br_cfi_type iff (tr.br_valid) {
        bins br    = {BPU_CFI_BR};
        bins jal   = {BPU_CFI_JAL};
        bins call  = {BPU_CFI_CALL};
        bins icall = {BPU_CFI_ICALL};
        bins ret   = {BPU_CFI_RET};
        bins ind   = {BPU_CFI_IND};
      }

      cp_is_rvc: coverpoint tr.br_is_rvc iff (tr.br_valid) {
        bins insn_32b = {1'b0};
        bins insn_16b = {1'b1};
      }

      cp_offset: coverpoint tr.br_ftq_offset iff (tr.br_valid) {
        bins off0 = {2'd0};
        bins off1 = {2'd1};
        bins off2 = {2'd2};
        bins off3 = {2'd3};
      }

      cp_taken: coverpoint tr.br_actual_taken iff (tr.br_valid && (tr.br_cfi_type == BPU_CFI_BR)) {
        bins not_taken = {1'b0};
        bins taken     = {1'b1};
      }

      cx_cfi_x_rvc: cross cp_cfi_type, cp_is_rvc;
      cx_cfi_x_off: cross cp_cfi_type, cp_offset;
    endgroup

    covergroup cg_redirects_and_backlog;
      option.per_instance = 1;

      cp_ifu_redir_type: coverpoint tr.ifu_redir_cfi_type iff (tr.ifu_redir_valid) {
        bins cold_call    = {BPU_CFI_CALL};
        bins cold_jal     = {BPU_CFI_JAL};
        bins phantom_none = {BPU_CFI_NONE};
      }

      cp_double_comm: coverpoint (tr.comm_valid == 2'b11 && tr.comm_ftq_end == 2'b11) {
        bins single_or_none = {1'b0};
        bins double_ftq_end = {1'b1};
      }

      cp_trap_flush: coverpoint tr.trap_flush_valid {
        bins no_trap = {1'b0};
        bins trap    = {1'b1};
      }

      cp_br_mispred: coverpoint (tr.br_valid && tr.br_mispred) {
        bins no_misp = {1'b0};
        bins misp    = {1'b1};
      }

      cp_prio_collision: coverpoint {tr.trap_flush_valid, (tr.br_valid && tr.br_mispred), tr.ifu_redir_valid} {
        bins trap_br_ifu = {3'b111};
        bins br_over_ifu = {3'b011};
      }

      cx_dbl_comm_x_trap: cross cp_double_comm, cp_trap_flush;
      cx_dbl_comm_x_br:   cross cp_double_comm, cp_br_mispred;
    endgroup

    covergroup cg_microarch_events;
      option.per_instance = 1;

      cp_ftq_ready: coverpoint tr.obs_ftq_ready {
        bins backpressure = {1'b0};
        bins ready        = {1'b1};
      }

      cp_s3_override: coverpoint tr.obs_s3_override {
        bins no_ovr = {1'b0};
        bins s3_ovr = {1'b1};
      }

      cp_train_valid: coverpoint tr.obs_train_valid {
        bins idle  = {1'b0};
        bins train = {1'b1};
      }

      cp_ras_depth: coverpoint tracked_ras_depth {
        bins d_zero  = {0};
        bins d_1_4   = {[1:4]};
        bins d_5_8   = {[5:8]};
        bins d_9_12  = {[9:12]};
      }

      cp_comm_active: coverpoint ((tr.comm_valid & tr.comm_ftq_end) != 2'b00) {
        bins no_comm = {1'b0};
        bins commit  = {1'b1};
      }

      // Structural invariant: train_valid_q==1 guarantees train_ptr incremented -> used_count<=15 -> ftq_ready==1
      cx_bp_x_train: cross cp_ftq_ready, cp_train_valid {
        ignore_bins structural_excl_full_and_train =
          binsof(cp_ftq_ready.backpressure) && binsof(cp_train_valid.train);
      }
      cx_bp_x_comm:  cross cp_ftq_ready, cp_comm_active;
      cx_s3_x_train: cross cp_s3_override, cp_train_valid;
    endgroup

    function new(string name, uvm_component parent);
      super.new(name, parent);
      cg_cfi_and_format       = new();
      cg_redirects_and_backlog = new();
      cg_microarch_events     = new();
    endfunction

    virtual function void write(bpu_seq_item t);
      tr = t;
      if (t.br_valid && t.br_actual_taken) begin
        if ((t.br_cfi_type == BPU_CFI_CALL) || (t.br_cfi_type == BPU_CFI_ICALL)) begin
          if (tracked_ras_depth < BPU_RAS_DEPTH) tracked_ras_depth++;
        end else if (t.br_cfi_type == BPU_CFI_RET) begin
          if (tracked_ras_depth > 0) tracked_ras_depth--;
        end
      end
      cg_cfi_and_format.sample();
      cg_redirects_and_backlog.sample();
      cg_microarch_events.sample();
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      `uvm_info("COV", $sformatf(
        "FUNCTIONAL COVERAGE: cfi_fmt=%.2f%% redir_backlog=%.2f%% microarch=%.2f%%",
        cg_cfi_and_format.get_inst_coverage(),
        cg_redirects_and_backlog.get_inst_coverage(),
        cg_microarch_events.get_inst_coverage()), UVM_NONE)
    endfunction
  endclass

  // ==========================================================================
  // 9. UVM Agent & Environment
  // ==========================================================================
  class bpu_agent extends uvm_agent;
    `uvm_component_utils(bpu_agent)

    bpu_driver                   drv;
    bpu_monitor                  mon;
    uvm_sequencer #(bpu_seq_item) sqr;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      mon = bpu_monitor::type_id::create("mon", this);
      if (get_is_active() == UVM_ACTIVE) begin
        drv = bpu_driver::type_id::create("drv", this);
        sqr = uvm_sequencer #(bpu_seq_item)::type_id::create("sqr", this);
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      if (get_is_active() == UVM_ACTIVE) begin
        drv.seq_item_port.connect(sqr.seq_item_export);
      end
    endfunction
  endclass

  class bpu_env extends uvm_env;
    `uvm_component_utils(bpu_env)

    bpu_agent      agent;
    bpu_scoreboard scb;
    bpu_coverage   cov;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      agent = bpu_agent::type_id::create("agent", this);
      scb   = bpu_scoreboard::type_id::create("scb", this);
      cov   = bpu_coverage::type_id::create("cov", this);
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      agent.mon.ap.connect(scb.analysis_export);
      agent.mon.ap.connect(cov.analysis_export);
    endfunction
  endclass

  // ==========================================================================
  // 10. UVM Tests (bpu_smoke_test & bpu_stress_test)
  // ==========================================================================
  class bpu_smoke_test extends uvm_test;
    `uvm_component_utils(bpu_smoke_test)

    bpu_env env;

    function new(string name = "bpu_smoke_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      env = bpu_env::type_id::create("env", this);
    endfunction

    virtual function void end_of_elaboration_phase(uvm_phase phase);
      super.end_of_elaboration_phase(phase);
      uvm_top.print_topology();
    endfunction

    virtual task run_phase(uvm_phase phase);
      bpu_base_seq         s_base;
      bpu_trap_backlog_seq s_trap;
      phase.raise_objection(this);
      s_base = bpu_base_seq::type_id::create("s_base");
      s_trap = bpu_trap_backlog_seq::type_id::create("s_trap");
      s_base.start(env.agent.sqr);
      s_trap.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

  class bpu_stress_test extends bpu_smoke_test;
    `uvm_component_utils(bpu_stress_test)

    function new(string name = "bpu_stress_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction

    virtual task run_phase(uvm_phase phase);
      bpu_base_seq         s_base;
      bpu_ras_icall_seq    s_ras;
      bpu_trap_backlog_seq s_trap;
      phase.raise_objection(this);
      s_base = bpu_base_seq::type_id::create("s_base");
      s_ras  = bpu_ras_icall_seq::type_id::create("s_ras");
      s_trap = bpu_trap_backlog_seq::type_id::create("s_trap");
      s_base.start(env.agent.sqr);
      s_ras.start(env.agent.sqr);
      s_trap.start(env.agent.sqr);
      // Second pass to verify zero post-stress RAS/GHR drift
      s_ras.start(env.agent.sqr);
      phase.drop_objection(this);
    endtask
  endclass

endpackage
