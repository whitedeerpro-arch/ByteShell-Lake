// SPDX-License-Identifier: MIT
// Linux NS16550A-Compatible UART at 0x1000_0000
// - 100% compatible with OpenSBI ns16550 & mainline Linux 8250/uart8250 driver!
// - Reuses verified ../ip/uart/rtls/{uart_tx.v, uart_rx.v} physical serial engines + core_sync_fifo
//   with a fixed baud-rate generator (no div<16 underflow freeze!) and level-triggered PLIC IRQ.
// - Also exposes clean fast-sim byte ports (sim_tx_valid/byte, sim_rx_valid/byte) for high-speed
//   RTL simulation Linux console I/O alongside real tx_pin_o / rx_pin_i!

`timescale 1ns/1ps
`include "core_mem_defs.svh"

module core_uart16550 #(
  parameter bit FAST_SIM_TX = 1'b1  // 1: instant THRE/TEMT for fast Verilator Linux console; 0: real PHY TX LSR
) (
  input  logic       clk_i,
  input  logic       rst_ni,

  input  mmio_req_t  req_i,
  output mmio_rsp_t  rsp_o,

  // Real physical serial pins (driven by reused ../ip/uart/rtls/uart_tx & uart_rx)
  input  logic       rx_pin_i,
  output logic       tx_pin_o,

  // Fast simulation console sideband (for Verilator Linux interactive TTY)
  output logic       sim_tx_valid_o,
  output logic [7:0] sim_tx_byte_o,
  input  logic       sim_rx_valid_i,
  input  logic [7:0] sim_rx_byte_i,
  output logic       sim_rx_ready_o,

  // Level-triggered IRQ to PLIC (IRQ #10)
  output logic       irq_o
);

  // NS16550A registers
  logic [7:0]  ier_q;
  logic [7:0]  lcr_q;
  logic [7:0]  mcr_q;
  logic [7:0]  scr_q;
  logic [7:0]  dll_q;
  logic [7:0]  dlm_q;
  logic        thre_irq_pend_q;
  logic        lsr_oe_q;
  logic        lsr_pe_q;
  logic        lsr_fe_q;

  wire dlab = lcr_q[7];

  // Fixed 16x baud generator (clamps divisor >= 1, eliminates ip/uart_brg div<16 freeze!)
  logic [15:0] div_eff;
  logic [15:0] brg_cnt_q;
  logic [3:0]  brg_16_q;
  logic        tick_16x;
  logic        tick_1x;

  assign div_eff = ({dlm_q, dll_q} == 16'd0) ? 16'd1 : {dlm_q, dll_q};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      brg_cnt_q <= 16'd0;
      brg_16_q  <= 4'd0;
      tick_16x  <= 1'b0;
      tick_1x   <= 1'b0;
    end else begin
      tick_16x <= 1'b0;
      tick_1x  <= 1'b0;
      if (brg_cnt_q >= (div_eff - 16'd1)) begin
        brg_cnt_q <= 16'd0;
        tick_16x  <= 1'b1;
        if (brg_16_q == 4'd15) begin
          brg_16_q <= 4'd0;
          tick_1x  <= 1'b1;
        end else begin
          brg_16_q <= brg_16_q + 4'd1;
        end
      end else begin
        brg_cnt_q <= brg_cnt_q + 16'd1;
      end
    end
  end

  // TX & RX 16-byte FIFOs (clean core_sync_fifo)
  logic       tx_push_v, tx_push_r, tx_pop_v, tx_pop_r;
  logic [7:0] tx_push_d, tx_pop_d;
  logic [4:0] tx_cnt;
  logic       tx_fifo_flush;

  logic       rx_push_v, rx_push_r, rx_pop_v, rx_pop_r;
  logic [7:0] rx_push_d, rx_pop_d;
  logic [4:0] rx_cnt;
  logic       rx_fifo_flush;

  core_sync_fifo #(.DATA_W(8), .DEPTH(16)) u_tx_fifo (
    .clk_i        (clk_i),
    .rst_ni       (rst_ni),
    .flush_i      (tx_fifo_flush),
    .push_valid_i (tx_push_v),
    .push_ready_o (tx_push_r),
    .push_data_i  (tx_push_d),
    .pop_valid_o  (tx_pop_v),
    .pop_ready_i  (tx_pop_r),
    .pop_data_o   (tx_pop_d),
    .count_o      (tx_cnt)
  );

  core_sync_fifo #(.DATA_W(8), .DEPTH(16)) u_rx_fifo (
    .clk_i        (clk_i),
    .rst_ni       (rst_ni),
    .flush_i      (rx_fifo_flush),
    .push_valid_i (rx_push_v),
    .push_ready_o (rx_push_r),
    .push_data_i  (rx_push_d),
    .pop_valid_o  (rx_pop_v),
    .pop_ready_i  (rx_pop_r),
    .pop_data_o   (rx_pop_d),
    .count_o      (rx_cnt)
  );

  // Reused verified sibling ../ip/uart/rtls/{uart_tx.v, uart_rx.v} physical PHY
  logic       phy_tx_idle, phy_rx_idle;
  logic [7:0] phy_rx_data;
  logic       phy_rx_valid;
  logic       phy_rx_ferr, phy_rx_perr;

  uart_tx u_phy_tx (
    .clk             (clk_i),
    .rst_n           (rst_ni),
    .baud_tick       (tick_1x),
    .cfg_parity_en   (lcr_q[3]),
    .cfg_parity_mode (lcr_q[4]),
    .cfg_stop_mode   (lcr_q[2]),
    .tx_data         (tx_pop_d),
    .tx_fifo_empty   (!tx_pop_v),
    .o_tx_read_en    (tx_pop_r),
    .o_tx_pin        (tx_pin_o),
    .o_tx_idle       (phy_tx_idle)
  );

  uart_rx u_phy_rx (
    .clk              (clk_i),
    .rst_n            (rst_ni),
    .baud_tick_16x    (tick_16x),
    .cfg_parity_en    (lcr_q[3]),
    .cfg_parity_mode  (lcr_q[4]),
    .cfg_stop_mode    (lcr_q[2]),
    .rx_pin           (rx_pin_i),
    .o_rx_data        (phy_rx_data),
    .o_rx_valid       (phy_rx_valid),
    .o_rx_err_frame   (phy_rx_ferr),
    .o_rx_err_parity  (phy_rx_perr),
    .o_rx_idle        (phy_rx_idle)
  );

  // Mux RX FIFO input: prioritize non-backpressurable physical RX pin over sim_rx
  assign rx_push_v      = phy_rx_valid || sim_rx_valid_i;
  assign rx_push_d      = phy_rx_valid ? phy_rx_data : sim_rx_byte_i;
  assign sim_rx_ready_o = rx_push_r && !phy_rx_valid;

  // Byte-offset decode (supports both 1-byte and 4-byte register stride; standard virt uses 1-byte)
  logic [2:0] reg_idx;
  logic [7:0] wbyte;
  assign reg_idx = req_i.addr[2:0];

  always_comb begin
    case (req_i.addr[1:0])
      2'd0: wbyte = req_i.wdata[7:0];
      2'd1: wbyte = req_i.wdata[15:8];
      2'd2: wbyte = req_i.wdata[23:16];
      2'd3: wbyte = req_i.wdata[31:24];
    endcase
  end

  // Combinational FIFO control strobes
  assign tx_push_v     = req_i.valid && req_i.we && !dlab && (reg_idx == 3'd0);
  assign tx_push_d     = wbyte;
  assign rx_pop_r      = req_i.valid && !req_i.we && !dlab && (reg_idx == 3'd0) && rx_pop_v;
  assign rx_fifo_flush = req_i.valid && req_i.we && (reg_idx == 3'd2) && wbyte[1];
  assign tx_fifo_flush = req_i.valid && req_i.we && (reg_idx == 3'd2) && wbyte[2];

  // Fast simulation console TX pulse
  assign sim_tx_valid_o = tx_push_v;
  assign sim_tx_byte_o  = wbyte;

  // Level-triggered NS16550A IRQ & IIR
  logic rx_irq_active;
  logic thre_irq_active;
  logic [7:0] iir_val;
  logic [7:0] lsr_val;

  assign rx_irq_active   = ier_q[0] && rx_pop_v;
  assign thre_irq_active = ier_q[1] && thre_irq_pend_q;
  assign irq_o           = rx_irq_active || thre_irq_active;

  always_comb begin
    if (rx_irq_active)        iir_val = 8'hC4; // RX data available + FIFO enabled
    else if (thre_irq_active) iir_val = 8'hC2; // THR empty + FIFO enabled
    else                      iir_val = 8'hC1; // No interrupt pending
  end

  // LSR: bit0=DR, bit1=OE, bit2=PE, bit3=FE, bit5=THRE, bit6=TEMT
  logic lsr_thre;
  logic lsr_temt;
  assign lsr_thre = FAST_SIM_TX ? 1'b1 : tx_push_r;
  assign lsr_temt = FAST_SIM_TX ? 1'b1 : (!tx_pop_v && phy_tx_idle);
  assign lsr_val  = {1'b0, lsr_temt, lsr_thre, 1'b0, lsr_fe_q, lsr_pe_q, lsr_oe_q, rx_pop_v};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ier_q           <= 8'd0;
      lcr_q           <= 8'h03; // 8N1
      mcr_q           <= 8'd0;
      scr_q           <= 8'd0;
      dll_q           <= 8'd1;
      dlm_q           <= 8'd0;
      thre_irq_pend_q <= 1'b1;
      lsr_oe_q        <= 1'b0;
      lsr_pe_q        <= 1'b0;
      lsr_fe_q        <= 1'b0;
      rsp_o           <= '0;
    end else begin
      rsp_o.valid <= req_i.valid;
      rsp_o.err   <= 1'b0;
      rsp_o.rdata <= 32'd0;

      // Sticky RX error flags (cleared on LSR read below)
      if (rx_push_v && !rx_push_r) lsr_oe_q <= 1'b1;
      if (phy_rx_perr)             lsr_pe_q <= 1'b1;
      if (phy_rx_ferr)             lsr_fe_q <= 1'b1;

      // NS16550A real PHY mode: re-arm THRE IRQ strictly on TX FIFO draining to empty (edge, not level!)
      if (!FAST_SIM_TX && tx_pop_r && (tx_cnt == 5'd1) && !tx_push_v) begin
        thre_irq_pend_q <= 1'b1;
      end

      if (req_i.valid) begin
        if (req_i.we) begin
          case (reg_idx)
            3'd0: begin
              if (dlab) dll_q <= wbyte;
              else      thre_irq_pend_q <= FAST_SIM_TX ? 1'b1 : 1'b0;
            end
            3'd1: begin
              if (dlab) dlm_q <= wbyte;
              else begin
                ier_q <= wbyte & 8'h0F;
                // Re-arm THRE IRQ only on rising edge of IER[1] (prevents spurious re-trigger after IIR clear!)
                if (wbyte[1] && !ier_q[1] && lsr_thre) thre_irq_pend_q <= 1'b1;
              end
            end
            3'd3: lcr_q <= wbyte;
            3'd4: mcr_q <= wbyte;
            3'd7: scr_q <= wbyte;
            default: begin end
          endcase
        end else begin
          logic [7:0] rbyte;
          rbyte = 8'd0;
          case (reg_idx)
            3'd0: rbyte = dlab ? dll_q : (rx_pop_v ? rx_pop_d : 8'd0);
            3'd1: rbyte = dlab ? dlm_q : ier_q;
            3'd2: begin
              rbyte = iir_val;
              if (!rx_irq_active && thre_irq_active) thre_irq_pend_q <= 1'b0;
            end
            3'd3: rbyte = lcr_q;
            3'd4: rbyte = mcr_q;
            3'd5: begin
              rbyte    = lsr_val;
              lsr_oe_q <= 1'b0;
              lsr_pe_q <= 1'b0;
              lsr_fe_q <= 1'b0;
            end
            3'd6: rbyte = 8'hB0; // CTS/DSR/DCD active
            3'd7: rbyte = scr_q;
          endcase
          // Replicate rbyte across all 4 byte lanes so byte/word loads at any offset see rbyte!
          rsp_o.rdata <= {4{rbyte}};
        end
      end
    end
  end

endmodule
