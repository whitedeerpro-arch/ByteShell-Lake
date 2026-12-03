// SPDX-License-Identifier: MIT
// CoreKernel-O2 IEEE 1149.1 JTAG TAP Controller & Async CDC Bridge (core_jtag_tap)
//
// Features:
//   - Standard 5-pin IEEE 1149.1 interface (TCK, TMS, TDI, TDO, TRST_N)
//   - Full 16-state IEEE 1149.1 TAP FSM (async TRST_N + sync 5xTMS=1 -> Test-Logic-Reset)
//   - TDO launched on negedge jtag_tck_i per IEEE 1149.1
//   - 5-bit Instruction Register (IR):
//       5'h01 IDCODE       : 32-bit read-only 32'h0120_B511 (ByteShell Lake v1.2)
//       5'h10 MBIST_CTRL   : 4-bit DR ([0] run/start pulse, [1] hold-in-mbist,
//                                      [2] clear status pulse, [3] reserved)
//       5'h11 MBIST_STATUS : 32-bit read-only DR
//                            {done, pass, busy, 1'b0, fail_phase[3:0],
//                             5'd0, fail_addr[8:0], fail_mask[9:0]}
//       5'h1F BYPASS       : 1-bit bypass register (also default for unmapped IRs)
//   - Clean 2-FF / 3-FF CDC synchronizers between async jtag_tck_i and clk_i domains:
//       * Toggle-pulse CDC (TCK -> clk_i) for mbist_start & mbist_clear
//       * 2-FF level CDC (TCK -> clk_i) for mbist_hold_en
//       * 2-FF level CDC (clk_i -> TCK) for mbist_busy & mbist_done + stable snapshot on done
//
// Triple-tool compatible: Verilator 4.028 (-Wall), sv2v v0.0.11 + Yosys 0.38, VCS 2018.09.

`timescale 1ns/1ps

module core_jtag_tap #(
  parameter logic [31:0] IDCODE_VAL = 32'h0120_B511
) (
  // IEEE 1149.1 5-Pin JTAG Interface (async jtag_tck_i domain)
  input  logic       jtag_tck_i,
  input  logic       jtag_tms_i,
  input  logic       jtag_tdi_i,
  output logic       jtag_tdo_o,
  input  logic       jtag_trst_ni,

  // Core Clock / Reset Domain (clk_i)
  input  logic       clk_i,
  input  logic       rst_ni,

  // Synchronized MBIST Control Outputs (clk_i domain)
  output logic       mbist_start_pulse_o,
  output logic       mbist_hold_en_o,
  output logic       mbist_clear_pulse_o,

  // MBIST Status Inputs (clk_i domain; quasi-static once mbist_done_i==1)
  input  logic       mbist_busy_i,
  input  logic       mbist_done_i,
  input  logic       mbist_pass_i,
  input  logic [9:0] mbist_fail_mask_i,
  input  logic [8:0] mbist_fail_addr_i,
  input  logic [3:0] mbist_fail_phase_i
);

  // --------------------------------------------------------------------------
  // 1. IEEE 1149.1 TAP FSM States & Instruction Opcodes
  // --------------------------------------------------------------------------
  typedef enum logic [3:0] {
    TAP_TEST_LOGIC_RESET = 4'h0,
    TAP_RUN_TEST_IDLE    = 4'h1,
    TAP_SELECT_DR_SCAN   = 4'h2,
    TAP_CAPTURE_DR       = 4'h3,
    TAP_SHIFT_DR         = 4'h4,
    TAP_EXIT1_DR         = 4'h5,
    TAP_PAUSE_DR         = 4'h6,
    TAP_EXIT2_DR         = 4'h7,
    TAP_UPDATE_DR        = 4'h8,
    TAP_SELECT_IR_SCAN   = 4'h9,
    TAP_CAPTURE_IR       = 4'hA,
    TAP_SHIFT_IR         = 4'hB,
    TAP_EXIT1_IR         = 4'hC,
    TAP_PAUSE_IR         = 4'hD,
    TAP_EXIT2_IR         = 4'hE,
    TAP_UPDATE_IR        = 4'hF
  } tap_state_e;

  localparam logic [4:0] IR_IDCODE       = 5'h01;
  localparam logic [4:0] IR_MBIST_CTRL   = 5'h10;
  localparam logic [4:0] IR_MBIST_STATUS = 5'h11;
  localparam logic [4:0] IR_BYPASS       = 5'h1F;

  // --------------------------------------------------------------------------
  // 2. JTAG TCK Domain State, IR, DRs & Status CDC Receive
  // --------------------------------------------------------------------------
  tap_state_e  tap_state_q;
  tap_state_e  tap_state_next;

  logic [4:0]  ir_q;
  logic [4:0]  ir_shift_q;

  logic        bypass_q;
  logic [3:0]  dr4_shift_q;
  logic [3:0]  mbist_ctrl_reg_q;
  logic [31:0] dr32_shift_q;

  // TCK-domain CDC launch registers (start/clear toggles intentionally survive sync TLR!)
  logic        start_tog_tck_q;
  logic        clear_tog_tck_q;
  logic        hold_tck_q;

  // clk_i -> TCK CDC synchronizers & done-qualified snapshot
  logic [1:0]  busy_sync_tck_q;
  logic [2:0]  done_sync_tck_q;
  logic [23:0] status_snap_tck_q; // {pass[0], fail_phase[3:0], fail_addr[8:0], fail_mask[9:0]}

  logic [31:0] mbist_status_word;
  logic        tdo_d;
  logic        tdo_q;

  // 16-state IEEE 1149.1 next-state transition table
  always_comb begin
    case (tap_state_q)
      TAP_TEST_LOGIC_RESET: tap_state_next = jtag_tms_i ? TAP_TEST_LOGIC_RESET : TAP_RUN_TEST_IDLE;
      TAP_RUN_TEST_IDLE:    tap_state_next = jtag_tms_i ? TAP_SELECT_DR_SCAN   : TAP_RUN_TEST_IDLE;
      TAP_SELECT_DR_SCAN:   tap_state_next = jtag_tms_i ? TAP_SELECT_IR_SCAN   : TAP_CAPTURE_DR;
      TAP_CAPTURE_DR:       tap_state_next = jtag_tms_i ? TAP_EXIT1_DR         : TAP_SHIFT_DR;
      TAP_SHIFT_DR:         tap_state_next = jtag_tms_i ? TAP_EXIT1_DR         : TAP_SHIFT_DR;
      TAP_EXIT1_DR:         tap_state_next = jtag_tms_i ? TAP_UPDATE_DR        : TAP_PAUSE_DR;
      TAP_PAUSE_DR:         tap_state_next = jtag_tms_i ? TAP_EXIT2_DR         : TAP_PAUSE_DR;
      TAP_EXIT2_DR:         tap_state_next = jtag_tms_i ? TAP_UPDATE_DR        : TAP_SHIFT_DR;
      TAP_UPDATE_DR:        tap_state_next = jtag_tms_i ? TAP_SELECT_DR_SCAN   : TAP_RUN_TEST_IDLE;
      TAP_SELECT_IR_SCAN:   tap_state_next = jtag_tms_i ? TAP_TEST_LOGIC_RESET : TAP_CAPTURE_IR;
      TAP_CAPTURE_IR:       tap_state_next = jtag_tms_i ? TAP_EXIT1_IR         : TAP_SHIFT_IR;
      TAP_SHIFT_IR:         tap_state_next = jtag_tms_i ? TAP_EXIT1_IR         : TAP_SHIFT_IR;
      TAP_EXIT1_IR:         tap_state_next = jtag_tms_i ? TAP_UPDATE_IR        : TAP_PAUSE_IR;
      TAP_PAUSE_IR:         tap_state_next = jtag_tms_i ? TAP_EXIT2_IR         : TAP_PAUSE_IR;
      TAP_EXIT2_IR:         tap_state_next = jtag_tms_i ? TAP_UPDATE_IR        : TAP_SHIFT_IR;
      TAP_UPDATE_IR:        tap_state_next = jtag_tms_i ? TAP_SELECT_DR_SCAN   : TAP_RUN_TEST_IDLE;
      default:              tap_state_next = TAP_TEST_LOGIC_RESET;
    endcase
  end

  // Assemble quasi-static MBIST_STATUS word in TCK domain
  always_comb begin
    if (done_sync_tck_q[2]) begin
      mbist_status_word = {
        1'b1,                      // [31]    mbist_done
        status_snap_tck_q[23],     // [30]    mbist_pass
        busy_sync_tck_q[1],        // [29]    mbist_busy
        1'b0,                      // [28]    reserved
        status_snap_tck_q[22:19],  // [27:24] mbist_fail_phase[3:0]
        5'd0,                      // [23:19] reserved
        status_snap_tck_q[18:10],  // [18:10] mbist_fail_addr[8:0]
        status_snap_tck_q[9:0]     // [9:0]   mbist_fail_mask[9:0]
      };
    end else begin
      mbist_status_word = {
        1'b0,                      // [31]    mbist_done
        1'b0,                      // [30]    mbist_pass
        busy_sync_tck_q[1],        // [29]    mbist_busy
        1'b0,                      // [28]    reserved
        4'd0,                      // [27:24] mbist_fail_phase
        5'd0,                      // [23:19] reserved
        9'd0,                      // [18:10] mbist_fail_addr
        10'd0                      // [9:0]   mbist_fail_mask
      };
    end
  end

  // TCK posedge sequential TAP state, IR/DR shift/capture/update & status CDC
  always_ff @(posedge jtag_tck_i or negedge jtag_trst_ni) begin
    if (!jtag_trst_ni) begin
      tap_state_q       <= TAP_TEST_LOGIC_RESET;
      ir_q              <= IR_IDCODE;
      ir_shift_q        <= 5'b00001;
      bypass_q          <= 1'b0;
      dr4_shift_q       <= 4'd0;
      mbist_ctrl_reg_q  <= 4'd0;
      dr32_shift_q      <= IDCODE_VAL;
      start_tog_tck_q   <= 1'b0;
      clear_tog_tck_q   <= 1'b0;
      hold_tck_q        <= 1'b0;
      busy_sync_tck_q   <= 2'b00;
      done_sync_tck_q   <= 3'b000;
      status_snap_tck_q <= 24'd0;
    end else begin
      tap_state_q <= tap_state_next;

      // 2-FF CDC from clk_i -> jtag_tck_i + stable snapshot once done_sync_tck_q[1]==1
      busy_sync_tck_q <= {busy_sync_tck_q[0], mbist_busy_i};
      done_sync_tck_q <= {done_sync_tck_q[1:0], mbist_done_i};
      if (done_sync_tck_q[1]) begin
        status_snap_tck_q <= {mbist_pass_i, mbist_fail_phase_i, mbist_fail_addr_i, mbist_fail_mask_i};
      end

      // Synchronous Test-Logic-Reset (5x TMS=1) restores IR=IDCODE and clears hold
      if (tap_state_q == TAP_TEST_LOGIC_RESET) begin
        ir_q             <= IR_IDCODE;
        bypass_q         <= 1'b0;
        mbist_ctrl_reg_q <= 4'd0;
        hold_tck_q       <= 1'b0;
      end

      // Instruction Register Capture / Shift / Update
      if (tap_state_q == TAP_CAPTURE_IR) begin
        ir_shift_q <= 5'b00001; // IEEE 1149.1 mandatory LSBs = 2'b01
      end else if (tap_state_q == TAP_SHIFT_IR) begin
        ir_shift_q <= {jtag_tdi_i, ir_shift_q[4:1]};
      end else if (tap_state_q == TAP_UPDATE_IR) begin
        ir_q <= ir_shift_q;
      end

      // Data Register Capture / Shift / Update
      if (tap_state_q == TAP_CAPTURE_DR) begin
        case (ir_q)
          IR_IDCODE:       dr32_shift_q <= IDCODE_VAL;
          IR_MBIST_STATUS: dr32_shift_q <= mbist_status_word;
          IR_MBIST_CTRL:   dr4_shift_q  <= mbist_ctrl_reg_q;
          default:         bypass_q     <= 1'b0; // IEEE 1149.1 BYPASS captures 0
        endcase
      end else if (tap_state_q == TAP_SHIFT_DR) begin
        case (ir_q)
          IR_IDCODE,
          IR_MBIST_STATUS: dr32_shift_q <= {jtag_tdi_i, dr32_shift_q[31:1]};
          IR_MBIST_CTRL:   dr4_shift_q  <= {jtag_tdi_i, dr4_shift_q[3:1]};
          default:         bypass_q     <= jtag_tdi_i;
        endcase
      end else if (tap_state_q == TAP_UPDATE_DR) begin
        if (ir_q == IR_MBIST_CTRL) begin
          mbist_ctrl_reg_q <= dr4_shift_q;
          hold_tck_q       <= dr4_shift_q[1];
          if (dr4_shift_q[0]) begin
            start_tog_tck_q <= ~start_tog_tck_q;
          end
          if (dr4_shift_q[2]) begin
            clear_tog_tck_q <= ~clear_tog_tck_q;
          end
        end
      end
    end
  end

  // TDO output mux & IEEE 1149.1 mandatory negedge jtag_tck_i launch flop
  always_comb begin
    tdo_d = 1'b0;
    if (tap_state_q == TAP_SHIFT_IR) begin
      tdo_d = ir_shift_q[0];
    end else if (tap_state_q == TAP_SHIFT_DR) begin
      case (ir_q)
        IR_IDCODE,
        IR_MBIST_STATUS: tdo_d = dr32_shift_q[0];
        IR_MBIST_CTRL:   tdo_d = dr4_shift_q[0];
        default:         tdo_d = bypass_q;
      endcase
    end
  end

  always_ff @(negedge jtag_tck_i or negedge jtag_trst_ni) begin
    if (!jtag_trst_ni) begin
      tdo_q <= 1'b0;
    end else begin
      tdo_q <= tdo_d;
    end
  end

  assign jtag_tdo_o = tdo_q;

  // --------------------------------------------------------------------------
  // 3. Core Clock Domain (clk_i): 2-FF / 3-FF CDC Synchronizers from TCK
  // --------------------------------------------------------------------------
  logic [2:0] start_sync_clk_q;
  logic [2:0] clear_sync_clk_q;
  logic [1:0] hold_sync_clk_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      start_sync_clk_q <= 3'b000;
      clear_sync_clk_q <= 3'b000;
      hold_sync_clk_q  <= 2'b00;
    end else begin
      start_sync_clk_q <= {start_sync_clk_q[1:0], start_tog_tck_q};
      clear_sync_clk_q <= {clear_sync_clk_q[1:0], clear_tog_tck_q};
      hold_sync_clk_q  <= {hold_sync_clk_q[0],    hold_tck_q};
    end
  end

  assign mbist_start_pulse_o = start_sync_clk_q[2] ^ start_sync_clk_q[1];
  assign mbist_clear_pulse_o = clear_sync_clk_q[2] ^ clear_sync_clk_q[1];
  assign mbist_hold_en_o     = hold_sync_clk_q[1];

  // Cleanly sink IR_BYPASS localparam reference if needed (used implicitly via default)
  logic unused_ok;
  assign unused_ok = &{1'b0, (ir_q == IR_BYPASS)};

endmodule
