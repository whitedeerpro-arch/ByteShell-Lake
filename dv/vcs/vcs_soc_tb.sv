// SPDX-License-Identifier: MIT
// Synopsys VCS 4-State Full-Chip SoC Testbench for CoreKernel-O2 (core_soc_top)
// Catches X-propagation & verifies full RTL SoC execution through BootROM -> Main RAM -> SysCon.

`timescale 1ns/1ps
`include "core_defs.svh"
`include "core_csr_defs.svh"
`include "core_mem_defs.svh"

module vcs_soc_tb;

  localparam int RAM_WORDS64 = 131072; // 1 MiB 64-bit RAM (0x8000_0000 .. 0x800F_FFFF)

  logic            clk = 1'b0;
  logic            rst_n = 1'b0;
  always #5 clk = ~clk; // 100 MHz

  mem_burst_req_t  ram_req;
  logic            ram_req_ready;
  mem_burst_rsp_t  ram_rsp;
  logic            ram_rsp_ready;

  logic            uart_tx;
  logic            sim_tx_valid;
  logic [7:0]      sim_tx_byte;
  logic            sim_rx_ready;
  logic            sys_halt;
  logic [15:0]     sys_exit_code;
  rvfi_pkt_t [1:0] rvfi;
  logic [7:0]      perf_evt;

  core_soc_top #(
    .BPU_PROFILE  (1),
    .ITLB_ENTRIES (CORE_ITLB_DEF),
    .DTLB_ENTRIES (CORE_DTLB_DEF),
    .ENABLE_RVC   (1'b1),
    .RESET_PC     (32'h0000_1000),
    .MTIME_DIV    (1)
  ) u_dut (
    .clk_i           (clk),
    .rst_ni          (rst_n),
    .ram_req_o       (ram_req),
    .ram_req_ready_i (ram_req_ready),
    .ram_rsp_i       (ram_rsp),
    .ram_rsp_ready_o (ram_rsp_ready),
    .uart_rx_i       (1'b1),
    .uart_tx_o       (uart_tx),
    .sim_tx_valid_o  (sim_tx_valid),
    .sim_tx_byte_o   (sim_tx_byte),
    .sim_rx_valid_i  (1'b0),
    .sim_rx_byte_i   (8'd0),
    .sim_rx_ready_o  (sim_rx_ready),
    .sys_halt_o      (sys_halt),
    .sys_exit_code_o (sys_exit_code),
    .rvfi_o          (rvfi),
    .perf_evt_o      (perf_evt)
  );

  // 64-bit Burst RAM Behavioral Model
  logic [63:0] ram_mem [0:RAM_WORDS64-1];
  logic        rd_active_q;
  logic        rd_burst_q;
  logic [31:0] rd_addr_q;
  logic [1:0]  rd_beat_q;
  logic [1:0]  wr_beat_q;

  assign ram_req_ready = !rd_active_q;

  always_comb begin
    logic [31:0] beat_addr;
    logic [16:0] idx;
    beat_addr     = rd_burst_q ? ((rd_addr_q & 32'hFFFF_FFE0) + {27'd0, rd_beat_q, 3'b000})
                               : (rd_addr_q & 32'hFFFF_FFF8);
    idx           = beat_addr[19:3];
    ram_rsp       = '0;
    ram_rsp.valid = rd_active_q;
    ram_rsp.rdata = (beat_addr[31:20] == 12'h800) ? ram_mem[idx] : 64'd0;
    ram_rsp.rlast = (!rd_burst_q || (rd_beat_q == 2'd3));
    ram_rsp.err   = (beat_addr[31:20] != 12'h800);
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_active_q <= 1'b0;
      rd_burst_q  <= 1'b0;
      rd_addr_q   <= 32'd0;
      rd_beat_q   <= 2'd0;
      wr_beat_q   <= 2'd0;
    end else begin
      if (rd_active_q && ram_rsp_ready) begin
        if (!rd_burst_q || (rd_beat_q == 2'd3)) begin
          rd_active_q <= 1'b0;
          rd_beat_q   <= 2'd0;
        end else begin
          rd_beat_q <= rd_beat_q + 2'd1;
        end
      end
      if (ram_req.valid && ram_req_ready) begin
        if (ram_req.we) begin
          logic [31:0] waddr;
          waddr = ram_req.burst ? ((ram_req.addr & 32'hFFFF_FFE0) + {27'd0, wr_beat_q, 3'b000})
                                : (ram_req.addr & 32'hFFFF_FFF8);
          if (waddr[31:20] == 12'h800) begin
            logic [16:0] widx;
            widx = waddr[19:3];
            for (int b = 0; b < 8; b = b + 1) begin
              if (ram_req.wstrb[b]) begin
                ram_mem[widx][b*8 +: 8] <= ram_req.wdata[b*8 +: 8];
              end
            end
          end
          if (ram_req.burst && !ram_req.wlast) wr_beat_q <= wr_beat_q + 2'd1;
          else                                 wr_beat_q <= 2'd0;
        end else begin
          rd_active_q <= 1'b1;
          rd_burst_q  <= ram_req.burst;
          rd_addr_q   <= ram_req.addr;
          rd_beat_q   <= 2'd0;
        end
      end
    end
  end

  longint unsigned cyc_cnt;
  longint unsigned ret_cnt;
  longint unsigned x_err_cnt;

  always @(posedge clk) begin
    if (rst_n) begin
      cyc_cnt <= cyc_cnt + 1;
      ret_cnt <= ret_cnt + (rvfi[0].valid ? 1 : 0) + (rvfi[1].valid ? 1 : 0);
      if (rvfi[0].valid) begin
        if (^rvfi[0].pc_rdata === 1'bx || (rvfi[0].rd_addr != 5'd0 && ^rvfi[0].rd_wdata === 1'bx)) begin
          $display("[VCS X-PROP ERR] cyc=%0d slot0 pc=%h rd=x%0d wdata=%h",
                   cyc_cnt, rvfi[0].pc_rdata, rvfi[0].rd_addr, rvfi[0].rd_wdata);
          x_err_cnt <= x_err_cnt + 1;
        end
      end
      if (rvfi[1].valid) begin
        if (^rvfi[1].pc_rdata === 1'bx || (rvfi[1].rd_addr != 5'd0 && ^rvfi[1].rd_wdata === 1'bx)) begin
          $display("[VCS X-PROP ERR] cyc=%0d slot1 pc=%h rd=x%0d wdata=%h",
                   cyc_cnt, rvfi[1].pc_rdata, rvfi[1].rd_addr, rvfi[1].rd_wdata);
          x_err_cnt <= x_err_cnt + 1;
        end
      end
      if (sim_tx_valid) $write("%c", sim_tx_byte);
    end
  end

  initial begin
    string hex_path;
    int max_cycs;
    cyc_cnt   = 0;
    ret_cnt   = 0;
    x_err_cnt = 0;
    max_cycs  = 200000;

    for (int i = 0; i < RAM_WORDS64; i = i + 1) ram_mem[i] = 64'd0;
    if ($value$plusargs("HEX=%s", hex_path)) begin
      $readmemh(hex_path, ram_mem);
      $display("[VCS] Loaded 64-bit RAM image: %s", hex_path);
    end else begin
      $display("[VCS] ERROR: missing +HEX=<file.hex>");
      $finish(1);
    end
    void'($value$plusargs("MAX_CYC=%d", max_cycs));

    if ($test$plusargs("DUMP_VPD")) begin
      $vcdplusfile("build/vcs/soc_tb/soc_tb.vpd");
      $vcdpluson(0, vcs_soc_tb);
    end

    rst_n = 1'b0;
    repeat (8) @(posedge clk);
    rst_n = 1'b1;

    while (!sys_halt && cyc_cnt < max_cycs) begin
      @(posedge clk);
    end

    if (sys_halt && sys_exit_code == 16'd0 && x_err_cnt == 0) begin
      $display("[VCS PASS] cycles=%0d retired=%0d x_errs=%0d exit_code=0",
               cyc_cnt, ret_cnt, x_err_cnt);
      $finish(0);
    end else begin
      $display("[VCS FAIL] halt=%0d exit_code=%0d cycles=%0d retired=%0d x_errs=%0d",
               sys_halt, sys_exit_code, cyc_cnt, ret_cnt, x_err_cnt);
      $fatal(1, "VCS full-chip SoC test failed");
    end
  end

endmodule
