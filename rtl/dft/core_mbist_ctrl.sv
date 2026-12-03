// SPDX-License-Identifier: MIT
// CoreKernel-O2 Parallel 10-Macro OpenRAM MBIST Controller (core_mbist_ctrl)
//
// Tests all 10 SKY130A OpenRAM macros in parallel under clk_i / rst_ni:
//   - Macros 0..1: I$ Way 0..1       (2 x 2KB: 512 x 32b, ADDR_W=9)
//   - Macros 2..3: D$ Way 0..1       (2 x 2KB: 512 x 32b, ADDR_W=9)
//   - Macros 4..7: TAGE T1..T4       (4 x 1KB: 256 x 32b, ADDR_W=8; skipped when BPU_PROFILE==0)
//   - Macros 8..9: SRAM-FTB HI/LO    (2 x 2KB: 512 x 32b, ADDR_W=9; skipped when BPU_PROFILE==0)
//
// Test Suites (respecting OpenRAM negedge launch + 1-cycle registered collar capture
// and strict Port-0-Write / Port-1-Read same-address mutual exclusion):
//   1. March C- (Port 0 RW, full depth 0..511 / 0..255):
//        w0^, (r0,w1)^, (r1,w0)^, (r0,w1)v, (r1,w0)v, r0v with 32'h5555_AAAA / 32'hAAAA_5555
//   2. Byte-Write Mask (wmask0[3:0]) Verification (full depth 0..511 / 0..255):
//        Writes each byte lane independently via 1-hot wmask0 with distinct unmasked data
//        and verifies both target write & neighbor lane preservation via Port 0 & Port 1.
//   3. Dual-Port Simultaneous P0-Write(a) + P1-Read(a^1) + Full Port-1 Verify:
//        Guaranteed non-colliding (a != a^1, and a[8] == (a^1)[8] for 1KB/2KB boundary safety).
//
// Timing Discipline:
//   - All MBIST command outputs driving SRAM wrappers are purely registered (0.0ns launch).
//   - Read comparison runs strictly on post-capture-flop mbist_rdata_i (full cycle budget).
//
// Triple-tool compatible: Verilator 4.028 (-Wall), sv2v v0.0.11 + Yosys 0.38, VCS 2018.09.

`timescale 1ns/1ps

module core_mbist_ctrl #(
  parameter int BPU_PROFILE = 1
) (
  input  logic             clk_i,
  input  logic             rst_ni,

  // Synchronized control inputs from JTAG TAP (clk_i domain)
  input  logic             start_pulse_i,
  input  logic             hold_en_i,
  input  logic             clear_pulse_i,

  // Status outputs (quasi-static once mbist_done_o==1)
  output logic             mbist_busy_o,
  output logic             mbist_done_o,
  output logic             mbist_pass_o,
  output logic [9:0]       mbist_fail_mask_o,
  output logic [8:0]       mbist_fail_addr_o,
  output logic [3:0]       mbist_fail_phase_o,

  // Registered broadcast SRAM MBIST command bus
  output logic             mbist_en_o,
  output logic             mbist_csb0_2k_o,
  output logic             mbist_csb0_1k_o,
  output logic             mbist_web0_o,
  output logic [3:0]       mbist_wmask0_o,
  output logic [8:0]       mbist_addr0_o,
  output logic [31:0]      mbist_din0_o,
  output logic             mbist_csb1_2k_o,
  output logic             mbist_csb1_1k_o,
  output logic [8:0]       mbist_addr1_o,
  output logic             mbist_rd_p1_o,

  // Post-capture-flop readback data from the 10 OpenRAM collars
  input  logic [9:0][31:0] mbist_rdata_i
);

  // --------------------------------------------------------------------------
  // Patterns & Compact 3-Bit Expected Pattern IDs
  // --------------------------------------------------------------------------
  localparam logic [31:0] PAT_CHK0   = 32'h5555_AAAA;
  localparam logic [31:0] PAT_CHK1   = 32'hAAAA_5555;
  localparam logic [31:0] PAT_WM_BG  = 32'h5A5A_5A5A;
  localparam logic [31:0] PAT_WM_D0  = 32'hFFEE_DD11;
  localparam logic [31:0] PAT_WM_D1  = 32'hEEDD_22CC;
  localparam logic [31:0] PAT_WM_D2  = 32'hDD33_CCBB;
  localparam logic [31:0] PAT_WM_D3  = 32'h44CC_BBAA;
  localparam logic [31:0] PAT_WM_E0  = 32'h5A5A_5A11;
  localparam logic [31:0] PAT_WM_E1  = 32'h5A5A_2211;
  localparam logic [31:0] PAT_WM_E2  = 32'h5A33_2211;
  localparam logic [31:0] PAT_WM_E3  = 32'h4433_2211; // Also DP_OLD
  localparam logic [31:0] PAT_DP_NEW = 32'hC33C_9669;

  localparam logic [2:0] PID_CHK0   = 3'd0;
  localparam logic [2:0] PID_CHK1   = 3'd1;
  localparam logic [2:0] PID_WM_E0  = 3'd2;
  localparam logic [2:0] PID_WM_E1  = 3'd3;
  localparam logic [2:0] PID_WM_E2  = 3'd4;
  localparam logic [2:0] PID_DP_OLD = 3'd5;
  localparam logic [2:0] PID_DP_NEW = 3'd6;

  // --------------------------------------------------------------------------
  // MBIST Phase FSM States (ST_MB_* prefix avoids core_defs.svh collisions)
  // --------------------------------------------------------------------------
  typedef enum logic [3:0] {
    ST_MB_IDLE      = 4'd0,
    ST_MB_M0_W0_UP  = 4'd1,
    ST_MB_M1_R0W1   = 4'd2,
    ST_MB_M2_R1W0   = 4'd3,
    ST_MB_M3_R0W1_D = 4'd4,
    ST_MB_M4_R1W0_D = 4'd5,
    ST_MB_M5_R0_DN  = 4'd6,
    ST_MB_WMASK     = 4'd7,
    ST_MB_DP_SIMUL  = 4'd8,
    ST_MB_DP_VERIFY = 4'd9,
    ST_MB_DRAIN     = 4'd10
  } mbist_state_e;

  // Control & counter registers (async reset)
  mbist_state_e state_q;
  logic [8:0]   addr_q;
  logic [3:0]   sub_q;

  // Registered SRAM command outputs (0.0ns launch delay to all 8 macros!)
  logic         mbist_en_q;
  logic         cmd_csb0_2k_q;
  logic         cmd_csb0_1k_q;
  logic         cmd_web0_q;
  logic [3:0]   cmd_wmask0_q;
  logic [8:0]   cmd_addr0_q;
  logic [31:0]  cmd_din0_q;
  logic         cmd_csb1_2k_q;
  logic         cmd_csb1_1k_q;
  logic [8:0]   cmd_addr1_q;

  // 2-stage read-check tracking pipeline aligned with:
  //   Cycle T  : cmd_*_q drives SRAM inputs -> SRAM latches at posedge T+1
  //   Cycle T+1: p1_chk_*_q tracks SRAM negedge read -> collar captures at posedge T+2
  //   Cycle T+2: p2_chk_*_q selects port (mbist_rd_p1_o) & compares mbist_rdata_i -> latches at posedge T+3
  logic         cmd_chk_v_q;
  logic         cmd_chk_p1_q;
  logic [2:0]   cmd_chk_pid_q;
  logic [8:0]   cmd_chk_addr_q;
  logic [3:0]   cmd_chk_phase_q;

  logic         p1_chk_v_q;
  logic         p1_chk_p1_q;
  logic [2:0]   p1_chk_pid_q;
  logic [8:0]   p1_chk_addr_q;
  logic [3:0]   p1_chk_phase_q;

  logic         p2_chk_v_q;
  logic         p2_chk_p1_q;
  logic [2:0]   p2_chk_pid_q;
  logic [8:0]   p2_chk_addr_q;
  logic [3:0]   p2_chk_phase_q;

  // Status registers
  logic         done_q;
  logic         pass_q;
  logic         any_fail_q;
  logic [9:0]   fail_mask_q;
  logic [8:0]   fail_addr_q;
  logic [3:0]   fail_phase_q;

  // --------------------------------------------------------------------------
  // Next-Cycle Command & FSM Combinational Decode
  // --------------------------------------------------------------------------
  mbist_state_e nxt_state;
  logic [8:0]   nxt_addr;
  logic [3:0]   nxt_sub;

  logic         nxt_csb0;
  logic         nxt_web0;
  logic [3:0]   nxt_wmask0;
  logic [8:0]   nxt_addr0;
  logic [31:0]  nxt_din0;
  logic         nxt_csb1;
  logic [8:0]   nxt_addr1;

  logic         nxt_chk_v;
  logic         nxt_chk_p1;
  logic [2:0]   nxt_chk_pid;
  logic [8:0]   nxt_chk_addr;
  logic [3:0]   nxt_chk_phase;

  always_comb begin
    nxt_state     = state_q;
    nxt_addr      = addr_q;
    nxt_sub       = sub_q;

    nxt_csb0      = 1'b1;
    nxt_web0      = 1'b1;
    nxt_wmask0    = 4'hF;
    nxt_addr0     = addr_q;
    nxt_din0      = 32'd0;
    nxt_csb1      = 1'b1;
    nxt_addr1     = addr_q;

    nxt_chk_v     = 1'b0;
    nxt_chk_p1    = 1'b0;
    nxt_chk_pid   = PID_CHK0;
    nxt_chk_addr  = addr_q;
    nxt_chk_phase = state_q;

    case (state_q)
      ST_MB_IDLE: begin
        if (start_pulse_i) begin
          nxt_state = ST_MB_M0_W0_UP;
          nxt_addr  = 9'd0;
          nxt_sub   = 4'd0;
        end
      end

      // Phase 1: March C- w0 ascending (0 -> 511)
      ST_MB_M0_W0_UP: begin
        nxt_csb0   = 1'b0;
        nxt_web0   = 1'b0;
        nxt_wmask0 = 4'hF;
        nxt_addr0  = addr_q;
        nxt_din0   = PAT_CHK0;
        if (addr_q == 9'd511) begin
          nxt_state = ST_MB_M1_R0W1;
          nxt_addr  = 9'd0;
          nxt_sub   = 4'd0;
        end else begin
          nxt_addr  = addr_q + 9'd1;
        end
      end

      // Phase 2: March C- (r0, w1) ascending (0 -> 511)
      ST_MB_M1_R0W1: begin
        nxt_csb0  = 1'b0;
        nxt_addr0 = addr_q;
        if (sub_q == 4'd0) begin
          nxt_web0     = 1'b1;
          nxt_chk_v    = 1'b1;
          nxt_chk_p1   = 1'b0;
          nxt_chk_pid  = PID_CHK0;
          nxt_chk_addr = addr_q;
          nxt_sub      = 4'd1;
        end else begin
          nxt_web0   = 1'b0;
          nxt_wmask0 = 4'hF;
          nxt_din0   = PAT_CHK1;
          nxt_sub    = 4'd0;
          if (addr_q == 9'd511) begin
            nxt_state = ST_MB_M2_R1W0;
            nxt_addr  = 9'd0;
          end else begin
            nxt_addr  = addr_q + 9'd1;
          end
        end
      end

      // Phase 3: March C- (r1, w0) ascending (0 -> 511)
      ST_MB_M2_R1W0: begin
        nxt_csb0  = 1'b0;
        nxt_addr0 = addr_q;
        if (sub_q == 4'd0) begin
          nxt_web0     = 1'b1;
          nxt_chk_v    = 1'b1;
          nxt_chk_p1   = 1'b0;
          nxt_chk_pid  = PID_CHK1;
          nxt_chk_addr = addr_q;
          nxt_sub      = 4'd1;
        end else begin
          nxt_web0   = 1'b0;
          nxt_wmask0 = 4'hF;
          nxt_din0   = PAT_CHK0;
          nxt_sub    = 4'd0;
          if (addr_q == 9'd511) begin
            nxt_state = ST_MB_M3_R0W1_D;
            nxt_addr  = 9'd511;
          end else begin
            nxt_addr  = addr_q + 9'd1;
          end
        end
      end

      // Phase 4: March C- (r0, w1) descending (511 -> 0)
      ST_MB_M3_R0W1_D: begin
        nxt_csb0  = 1'b0;
        nxt_addr0 = addr_q;
        if (sub_q == 4'd0) begin
          nxt_web0     = 1'b1;
          nxt_chk_v    = 1'b1;
          nxt_chk_p1   = 1'b0;
          nxt_chk_pid  = PID_CHK0;
          nxt_chk_addr = addr_q;
          nxt_sub      = 4'd1;
        end else begin
          nxt_web0   = 1'b0;
          nxt_wmask0 = 4'hF;
          nxt_din0   = PAT_CHK1;
          nxt_sub    = 4'd0;
          if (addr_q == 9'd0) begin
            nxt_state = ST_MB_M4_R1W0_D;
            nxt_addr  = 9'd511;
          end else begin
            nxt_addr  = addr_q - 9'd1;
          end
        end
      end

      // Phase 5: March C- (r1, w0) descending (511 -> 0)
      ST_MB_M4_R1W0_D: begin
        nxt_csb0  = 1'b0;
        nxt_addr0 = addr_q;
        if (sub_q == 4'd0) begin
          nxt_web0     = 1'b1;
          nxt_chk_v    = 1'b1;
          nxt_chk_p1   = 1'b0;
          nxt_chk_pid  = PID_CHK1;
          nxt_chk_addr = addr_q;
          nxt_sub      = 4'd1;
        end else begin
          nxt_web0   = 1'b0;
          nxt_wmask0 = 4'hF;
          nxt_din0   = PAT_CHK0;
          nxt_sub    = 4'd0;
          if (addr_q == 9'd0) begin
            nxt_state = ST_MB_M5_R0_DN;
            nxt_addr  = 9'd511;
          end else begin
            nxt_addr  = addr_q - 9'd1;
          end
        end
      end

      // Phase 6: March C- r0 descending (511 -> 0)
      ST_MB_M5_R0_DN: begin
        nxt_csb0     = 1'b0;
        nxt_web0     = 1'b1;
        nxt_addr0    = addr_q;
        nxt_chk_v    = 1'b1;
        nxt_chk_p1   = 1'b0;
        nxt_chk_pid  = PID_CHK0;
        nxt_chk_addr = addr_q;
        if (addr_q == 9'd0) begin
          nxt_state = ST_MB_WMASK;
          nxt_addr  = 9'd0;
          nxt_sub   = 4'd0;
        end else begin
          nxt_addr  = addr_q - 9'd1;
        end
      end

      // Phase 7: Byte-Write Mask (wmask0[3:0]) Verification via Port 0 & Port 1
      // Leaves every address holding PAT_WM_E3 (32'h4433_2211) = DP_OLD for Phase 8!
      ST_MB_WMASK: begin
        nxt_addr0    = addr_q;
        nxt_addr1    = addr_q;
        nxt_chk_addr = addr_q;
        case (sub_q)
          4'd0: begin
            nxt_csb0   = 1'b0;
            nxt_web0   = 1'b0;
            nxt_wmask0 = 4'b1111;
            nxt_din0   = PAT_WM_BG;
            nxt_sub    = 4'd1;
          end
          4'd1: begin
            nxt_csb0   = 1'b0;
            nxt_web0   = 1'b0;
            nxt_wmask0 = 4'b0001;
            nxt_din0   = PAT_WM_D0;
            nxt_sub    = 4'd2;
          end
          4'd2: begin
            nxt_csb0    = 1'b0;
            nxt_web0    = 1'b1;
            nxt_chk_v   = 1'b1;
            nxt_chk_p1  = 1'b0;
            nxt_chk_pid = PID_WM_E0;
            nxt_sub     = 4'd3;
          end
          4'd3: begin
            nxt_csb0   = 1'b0;
            nxt_web0   = 1'b0;
            nxt_wmask0 = 4'b0010;
            nxt_din0   = PAT_WM_D1;
            nxt_sub    = 4'd4;
          end
          4'd4: begin
            nxt_csb1    = 1'b0;
            nxt_chk_v   = 1'b1;
            nxt_chk_p1  = 1'b1;
            nxt_chk_pid = PID_WM_E1;
            nxt_sub     = 4'd5;
          end
          4'd5: begin
            nxt_csb0   = 1'b0;
            nxt_web0   = 1'b0;
            nxt_wmask0 = 4'b0100;
            nxt_din0   = PAT_WM_D2;
            nxt_sub    = 4'd6;
          end
          4'd6: begin
            nxt_csb0    = 1'b0;
            nxt_web0    = 1'b1;
            nxt_chk_v   = 1'b1;
            nxt_chk_p1  = 1'b0;
            nxt_chk_pid = PID_WM_E2;
            nxt_sub     = 4'd7;
          end
          4'd7: begin
            nxt_csb0   = 1'b0;
            nxt_web0   = 1'b0;
            nxt_wmask0 = 4'b1000;
            nxt_din0   = PAT_WM_D3;
            nxt_sub    = 4'd8;
          end
          default: begin
            // sub_q == 4'd8: verify final word via Port 1
            nxt_csb1    = 1'b0;
            nxt_chk_v   = 1'b1;
            nxt_chk_p1  = 1'b1;
            nxt_chk_pid = PID_DP_OLD;
            nxt_sub     = 4'd0;
            if (addr_q == 9'd511) begin
              nxt_state = ST_MB_DP_SIMUL;
              nxt_addr  = 9'd0;
            end else begin
              nxt_addr  = addr_q + 9'd1;
            end
          end
        endcase
      end

      // Phase 8: Dual-Port Simultaneous P0-Write(a) + P1-Read(a^1) (0 -> 511)
      // addr[0]==0: reads untouched odd a+1 (expects DP_OLD)
      // addr[0]==1: reads just-written even a-1 (expects DP_NEW)
      ST_MB_DP_SIMUL: begin
        nxt_csb0     = 1'b0;
        nxt_web0     = 1'b0;
        nxt_wmask0   = 4'hF;
        nxt_addr0    = addr_q;
        nxt_din0     = PAT_DP_NEW;
        nxt_csb1     = 1'b0;
        nxt_addr1    = addr_q ^ 9'd1;
        nxt_chk_v    = 1'b1;
        nxt_chk_p1   = 1'b1;
        nxt_chk_pid  = addr_q[0] ? PID_DP_NEW : PID_DP_OLD;
        nxt_chk_addr = addr_q ^ 9'd1;
        if (addr_q == 9'd511) begin
          nxt_state = ST_MB_DP_VERIFY;
          nxt_addr  = 9'd0;
        end else begin
          nxt_addr  = addr_q + 9'd1;
        end
      end

      // Phase 9: Full Port-1 Verification of DP_NEW across all words (0 -> 511)
      ST_MB_DP_VERIFY: begin
        nxt_csb1     = 1'b0;
        nxt_addr1    = addr_q;
        nxt_chk_v    = 1'b1;
        nxt_chk_p1   = 1'b1;
        nxt_chk_pid  = PID_DP_NEW;
        nxt_chk_addr = addr_q;
        if (addr_q == 9'd511) begin
          nxt_state = ST_MB_DRAIN;
          nxt_addr  = 9'd0;
          nxt_sub   = 4'd0;
        end else begin
          nxt_addr  = addr_q + 9'd1;
        end
      end

      // Phase 10: 4-cycle pipeline drain for final read compare & status latch
      ST_MB_DRAIN: begin
        if (sub_q == 4'd3) begin
          nxt_state = ST_MB_IDLE;
          nxt_sub   = 4'd0;
        end else begin
          nxt_sub   = sub_q + 4'd1;
        end
      end

      default: begin
        nxt_state = ST_MB_IDLE;
      end
    endcase
  end

  // --------------------------------------------------------------------------
  // Stage-2 Post-Capture-Flop Parallel 10-Macro Comparator
  // --------------------------------------------------------------------------
  logic [31:0] p2_exp_data;
  logic [9:0]  macro_active;
  logic [9:0]  mismatch_vec;

  always_comb begin
    case (p2_chk_pid_q)
      PID_CHK0:   p2_exp_data = PAT_CHK0;
      PID_CHK1:   p2_exp_data = PAT_CHK1;
      PID_WM_E0:  p2_exp_data = PAT_WM_E0;
      PID_WM_E1:  p2_exp_data = PAT_WM_E1;
      PID_WM_E2:  p2_exp_data = PAT_WM_E2;
      PID_DP_OLD: p2_exp_data = PAT_WM_E3;
      PID_DP_NEW: p2_exp_data = PAT_DP_NEW;
      default:    p2_exp_data = PAT_CHK0;
    endcase

    macro_active[3:0] = 4'b1111;
    macro_active[7:4] = (BPU_PROFILE != 0) ? {4{~p2_chk_addr_q[8]}} : 4'b0000;
    macro_active[9:8] = (BPU_PROFILE != 0) ? 2'b11 : 2'b00;

    for (int m = 0; m < 10; m = m + 1) begin
`ifndef SYNTHESIS
      // 4-state safe compare: any X/Z bit on SRAM readback MUST flag MBIST failure!
      mismatch_vec[m] = p2_chk_v_q && macro_active[m] && (mbist_rdata_i[m] !== p2_exp_data);
`else
      mismatch_vec[m] = p2_chk_v_q && macro_active[m] && (mbist_rdata_i[m] != p2_exp_data);
`endif
    end
  end

  // --------------------------------------------------------------------------
  // Sequential State, Registered Command Outputs, Pipeline & Status
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q         <= ST_MB_IDLE;
      addr_q          <= 9'd0;
      sub_q           <= 4'd0;

      mbist_en_q      <= 1'b0;
      cmd_csb0_2k_q   <= 1'b1;
      cmd_csb0_1k_q   <= 1'b1;
      cmd_web0_q      <= 1'b1;
      cmd_wmask0_q    <= 4'h0;
      cmd_addr0_q     <= 9'd0;
      cmd_din0_q      <= 32'd0;
      cmd_csb1_2k_q   <= 1'b1;
      cmd_csb1_1k_q   <= 1'b1;
      cmd_addr1_q     <= 9'd0;

      cmd_chk_v_q     <= 1'b0;
      cmd_chk_p1_q    <= 1'b0;
      cmd_chk_pid_q   <= 3'd0;
      cmd_chk_addr_q  <= 9'd0;
      cmd_chk_phase_q <= 4'd0;

      p1_chk_v_q      <= 1'b0;
      p1_chk_p1_q     <= 1'b0;
      p1_chk_pid_q    <= 3'd0;
      p1_chk_addr_q   <= 9'd0;
      p1_chk_phase_q  <= 4'd0;

      p2_chk_v_q      <= 1'b0;
      p2_chk_p1_q     <= 1'b0;
      p2_chk_pid_q    <= 3'd0;
      p2_chk_addr_q   <= 9'd0;
      p2_chk_phase_q  <= 4'd0;

      done_q          <= 1'b0;
      pass_q          <= 1'b0;
      any_fail_q      <= 1'b0;
      fail_mask_q     <= 10'd0;
      fail_addr_q     <= 9'd0;
      fail_phase_q    <= 4'd0;
    end else begin
      state_q <= nxt_state;
      addr_q  <= nxt_addr;
      sub_q   <= nxt_sub;

      // Registered SRAM commands (1KB macros gated off whenever addr[8]==1 or BPU_PROFILE==0)
      cmd_csb0_2k_q <= nxt_csb0;
      cmd_csb0_1k_q <= nxt_csb0 || (BPU_PROFILE == 0) || nxt_addr0[8];
      cmd_web0_q    <= nxt_web0;
      cmd_wmask0_q  <= nxt_wmask0;
      cmd_addr0_q   <= nxt_addr0;
      cmd_din0_q    <= nxt_din0;
      cmd_csb1_2k_q <= nxt_csb1;
      cmd_csb1_1k_q <= nxt_csb1 || (BPU_PROFILE == 0) || nxt_addr1[8];
      cmd_addr1_q   <= nxt_addr1;

      // Read-check tracking shift pipeline
      cmd_chk_v_q     <= nxt_chk_v;
      cmd_chk_p1_q    <= nxt_chk_p1;
      cmd_chk_pid_q   <= nxt_chk_pid;
      cmd_chk_addr_q  <= nxt_chk_addr;
      cmd_chk_phase_q <= nxt_chk_phase;

      p1_chk_v_q      <= cmd_chk_v_q;
      p1_chk_p1_q     <= cmd_chk_p1_q;
      p1_chk_pid_q    <= cmd_chk_pid_q;
      p1_chk_addr_q   <= cmd_chk_addr_q;
      p1_chk_phase_q  <= cmd_chk_phase_q;

      p2_chk_v_q      <= p1_chk_v_q;
      p2_chk_p1_q     <= p1_chk_p1_q;
      p2_chk_pid_q    <= p1_chk_pid_q;
      p2_chk_addr_q   <= p1_chk_addr_q;
      p2_chk_phase_q  <= p1_chk_phase_q;

      // mbist_en_q control & status lifecycle
      if (state_q == ST_MB_IDLE) begin
        if (start_pulse_i) begin
          mbist_en_q   <= 1'b1;
          done_q       <= 1'b0;
          pass_q       <= 1'b0;
          any_fail_q   <= 1'b0;
          fail_mask_q  <= 10'd0;
          fail_addr_q  <= 9'd0;
          fail_phase_q <= 4'd0;
        end else begin
          mbist_en_q <= hold_en_i;
          if (clear_pulse_i) begin
            done_q       <= 1'b0;
            pass_q       <= 1'b0;
            any_fail_q   <= 1'b0;
            fail_mask_q  <= 10'd0;
            fail_addr_q  <= 9'd0;
            fail_phase_q <= 4'd0;
          end
        end
      end else begin
        // Active MBIST run: accumulate mismatches & capture first failing address/phase
        if (|mismatch_vec) begin
          fail_mask_q <= fail_mask_q | mismatch_vec;
          if (!any_fail_q) begin
            any_fail_q   <= 1'b1;
            fail_addr_q  <= p2_chk_addr_q;
            fail_phase_q <= p2_chk_phase_q;
          end
        end

        if ((state_q == ST_MB_DRAIN) && (sub_q == 4'd3)) begin
          done_q     <= 1'b1;
          pass_q     <= !any_fail_q;
          mbist_en_q <= hold_en_i;
        end else begin
          mbist_en_q <= 1'b1;
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // Outputs
  // --------------------------------------------------------------------------
  assign mbist_busy_o       = (state_q != ST_MB_IDLE);
  assign mbist_done_o       = done_q;
  assign mbist_pass_o       = pass_q;
  assign mbist_fail_mask_o  = fail_mask_q;
  assign mbist_fail_addr_o  = fail_addr_q;
  assign mbist_fail_phase_o = fail_phase_q;

  assign mbist_en_o         = mbist_en_q;
  assign mbist_csb0_2k_o    = cmd_csb0_2k_q;
  assign mbist_csb0_1k_o    = cmd_csb0_1k_q;
  assign mbist_web0_o       = cmd_web0_q;
  assign mbist_wmask0_o     = cmd_wmask0_q;
  assign mbist_addr0_o      = cmd_addr0_q;
  assign mbist_din0_o       = cmd_din0_q;
  assign mbist_csb1_2k_o    = cmd_csb1_2k_q;
  assign mbist_csb1_1k_o    = cmd_csb1_1k_q;
  assign mbist_addr1_o      = cmd_addr1_q;
  assign mbist_rd_p1_o      = p2_chk_p1_q;

endmodule
