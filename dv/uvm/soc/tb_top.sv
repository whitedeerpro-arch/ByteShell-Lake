// SPDX-License-Identifier: MIT
// CoreKernel-O2 Full-Chip SoC: Standard IEEE 1800.2 / UVM 1.2 Top-Level Testbench
// Instantiates soc_sim_wrap (core_soc_top) under +define+SIM_OPENRAM_NEGEDGE
// with a 4-state 64-bit Burst RAM behavioral model loaded via +HEX=<file.hex>.

`timescale 1ns/1ps

module tb_top;
  import uvm_pkg::*;
  import soc_pkg::*;
  `include "uvm_macros.svh"

  localparam int RAM_WORDS64 = 131072; // 1 MiB 64-bit RAM (0x8000_0000 .. 0x800F_FFFF)

  // 100 MHz clock (5 ns half-period for OpenRAM negedge launch) & async active-low reset
  logic clk;
  logic rst_n;

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  initial begin
    rst_n = 1'b0;
    #60;
    rst_n = 1'b1;
    `uvm_info("TB_TOP", "Reset released (CoreKernel-O2 Full SoC, BPU_PROFILE=1, SIM_OPENRAM_NEGEDGE)", UVM_LOW)
  end

  // Virtual Interface
  soc_if vif (.clk_i(clk));
  assign vif.rst_ni = rst_n;

  // DUT: CoreKernel-O2 Full-Chip SoC Flat Wrapper
  soc_sim_wrap #(
    .BPU_PROFILE  (1),
    .ENABLE_RVC   (1'b1),
    .RESET_PC     (32'h0000_1000),
    .MTIME_DIV    (1)
  ) u_dut (
    .clk_i             (clk),
    .rst_ni            (vif.rst_ni),

    .ram_req_valid_o   (vif.ram_req_valid_o),
    .ram_req_we_o      (vif.ram_req_we_o),
    .ram_req_burst_o   (vif.ram_req_burst_o),
    .ram_req_addr_o    (vif.ram_req_addr_o),
    .ram_req_wdata_o   (vif.ram_req_wdata_o),
    .ram_req_wstrb_o   (vif.ram_req_wstrb_o),
    .ram_req_wlast_o   (vif.ram_req_wlast_o),
    .ram_req_ready_i   (vif.ram_req_ready_i),

    .ram_rsp_valid_i   (vif.ram_rsp_valid_i),
    .ram_rsp_rdata_i   (vif.ram_rsp_rdata_i),
    .ram_rsp_rlast_i   (vif.ram_rsp_rlast_i),
    .ram_rsp_err_i     (vif.ram_rsp_err_i),
    .ram_rsp_ready_o   (vif.ram_rsp_ready_o),

    .sim_tx_valid_o    (vif.sim_tx_valid_o),
    .sim_tx_byte_o     (vif.sim_tx_byte_o),
    .sim_rx_valid_i    (vif.sim_rx_valid_i),
    .sim_rx_byte_i     (vif.sim_rx_byte_i),
    .sim_rx_ready_o    (vif.sim_rx_ready_o),

    .sys_halt_o        (vif.sys_halt_o),
    .sys_exit_code_o   (vif.sys_exit_code_o),
    .perf_evt_o        (vif.perf_evt_o),
    .clint_mtime_o     (vif.clint_mtime_o),

    .obs_br_valid_o    (vif.obs_br_valid_o),
    .obs_br_mispred_o  (vif.obs_br_mispred_o),
    .obs_br_cfi_type_o (vif.obs_br_cfi_type_o),
    .obs_tr_valid_o    (vif.obs_tr_valid_o),
    .obs_tr_cfi_valid_o(vif.obs_tr_cfi_valid_o),
    .obs_tr_cfi_type_o (vif.obs_tr_cfi_type_o),
    .obs_tr_mispred_o  (vif.obs_tr_mispred_o),
    .obs_tr_taken_o    (vif.obs_tr_taken_o),
    .obs_ras_tr_call_o (vif.obs_ras_tr_call_o),
    .obs_ras_tr_ret_o  (vif.obs_ras_tr_ret_o),

    .rvfi0_valid_o     (vif.rvfi0_valid_o),
    .rvfi0_order_o     (vif.rvfi0_order_o),
    .rvfi0_insn_o      (vif.rvfi0_insn_o),
    .rvfi0_trap_o      (vif.rvfi0_trap_o),
    .rvfi0_intr_o      (vif.rvfi0_intr_o),
    .rvfi0_mode_o      (vif.rvfi0_mode_o),
    .rvfi0_rd_addr_o   (vif.rvfi0_rd_addr_o),
    .rvfi0_rd_wdata_o  (vif.rvfi0_rd_wdata_o),
    .rvfi0_pc_rdata_o  (vif.rvfi0_pc_rdata_o),
    .rvfi0_pc_wdata_o  (vif.rvfi0_pc_wdata_o),
    .rvfi0_mem_addr_o  (vif.rvfi0_mem_addr_o),
    .rvfi0_mem_rmask_o (vif.rvfi0_mem_rmask_o),
    .rvfi0_mem_wmask_o (vif.rvfi0_mem_wmask_o),
    .rvfi0_mem_rdata_o (vif.rvfi0_mem_rdata_o),
    .rvfi0_mem_wdata_o (vif.rvfi0_mem_wdata_o),

    .rvfi1_valid_o     (vif.rvfi1_valid_o),
    .rvfi1_order_o     (vif.rvfi1_order_o),
    .rvfi1_insn_o      (vif.rvfi1_insn_o),
    .rvfi1_trap_o      (vif.rvfi1_trap_o),
    .rvfi1_intr_o      (vif.rvfi1_intr_o),
    .rvfi1_mode_o      (vif.rvfi1_mode_o),
    .rvfi1_rd_addr_o   (vif.rvfi1_rd_addr_o),
    .rvfi1_rd_wdata_o  (vif.rvfi1_rd_wdata_o),
    .rvfi1_pc_rdata_o  (vif.rvfi1_pc_rdata_o),
    .rvfi1_pc_wdata_o  (vif.rvfi1_pc_wdata_o),
    .rvfi1_mem_addr_o  (vif.rvfi1_mem_addr_o),
    .rvfi1_mem_rmask_o (vif.rvfi1_mem_rmask_o),
    .rvfi1_mem_wmask_o (vif.rvfi1_mem_wmask_o),
    .rvfi1_mem_rdata_o (vif.rvfi1_mem_rdata_o),
    .rvfi1_mem_wdata_o (vif.rvfi1_mem_wdata_o)
  );

  // Passive Uncore PLIC, IRQ & MMU Observation Taps
  assign vif.obs_plic_req_valid = u_dut.u_soc.plic_req.valid;
  assign vif.obs_plic_req_we    = u_dut.u_soc.plic_req.we;
  assign vif.obs_plic_req_addr  = u_dut.u_soc.plic_req.addr;
  assign vif.obs_plic_req_wdata = u_dut.u_soc.plic_req.wdata;
  assign vif.obs_plic_req_wstrb = u_dut.u_soc.plic_req.wstrb;
  assign vif.obs_plic_rsp_valid = u_dut.u_soc.plic_rsp.valid;
  assign vif.obs_plic_rsp_rdata = u_dut.u_soc.plic_rsp.rdata;
  assign vif.obs_irq_msip       = u_dut.u_soc.irq_msip;
  assign vif.obs_irq_mtip       = u_dut.u_soc.irq_mtip;
  assign vif.obs_irq_meip       = u_dut.u_soc.irq_meip;
  assign vif.obs_irq_seip       = u_dut.u_soc.irq_seip;
  assign vif.obs_satp_mode      = u_dut.u_soc.u_cpu.u_backend.u_csr.satp_q[31];

  // ==========================================================================
  // 4-State 64-bit Burst Main RAM Behavioral Model (with optional UVM stall)
  // ==========================================================================
  logic [63:0] ram_mem [0:RAM_WORDS64-1];
  logic        rd_active_q;
  logic        rd_burst_q;
  logic [31:0] rd_addr_q;
  logic [1:0]  rd_beat_q;
  logic [1:0]  wr_beat_q;

  assign vif.ram_req_ready_i = !rd_active_q && (vif.ram_bp_stall !== 1'b1);

  always_comb begin
    logic [31:0] beat_addr;
    logic [16:0] idx;
    beat_addr           = rd_burst_q ? ((rd_addr_q & 32'hFFFF_FFE0) + {27'd0, rd_beat_q, 3'b000})
                                     : (rd_addr_q & 32'hFFFF_FFF8);
    idx                 = beat_addr[19:3];
    vif.ram_rsp_valid_i = rd_active_q;
    vif.ram_rsp_rdata_i = (beat_addr[31:20] == 12'h800) ? ram_mem[idx] : 64'd0;
    vif.ram_rsp_rlast_i = (!rd_burst_q || (rd_beat_q == 2'd3));
    vif.ram_rsp_err_i   = (beat_addr[31:20] != 12'h800);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_active_q <= 1'b0;
      rd_burst_q  <= 1'b0;
      rd_addr_q   <= 32'd0;
      rd_beat_q   <= 2'd0;
      wr_beat_q   <= 2'd0;
    end else begin
      if (rd_active_q && vif.ram_rsp_ready_o) begin
        if (!rd_burst_q || (rd_beat_q == 2'd3)) begin
          rd_active_q <= 1'b0;
          rd_beat_q   <= 2'd0;
        end else begin
          rd_beat_q <= rd_beat_q + 2'd1;
        end
      end
      if (vif.ram_req_valid_o && vif.ram_req_ready_i) begin
        if (vif.ram_req_we_o) begin
          logic [31:0] waddr;
          waddr = vif.ram_req_burst_o ? ((vif.ram_req_addr_o & 32'hFFFF_FFE0) + {27'd0, wr_beat_q, 3'b000})
                                      : (vif.ram_req_addr_o & 32'hFFFF_FFF8);
          if (waddr[31:20] == 12'h800) begin
            logic [16:0] widx;
            widx = waddr[19:3];
            for (int b = 0; b < 8; b = b + 1) begin
              if (vif.ram_req_wstrb_o[b]) begin
                ram_mem[widx][b*8 +: 8] <= vif.ram_req_wdata_o[b*8 +: 8];
              end
            end
          end
          if (vif.ram_req_burst_o && !vif.ram_req_wlast_o) wr_beat_q <= wr_beat_q + 2'd1;
          else                                             wr_beat_q <= 2'd0;
        end else begin
          rd_active_q <= 1'b1;
          rd_burst_q  <= vif.ram_req_burst_o;
          rd_addr_q   <= vif.ram_req_addr_o;
          rd_beat_q   <= 2'd0;
        end
      end
    end
  end

  // Load 64-bit Main RAM hex image (+HEX=<path>) & launch UVM test
  initial begin
    string hex_path;
    for (int i = 0; i < RAM_WORDS64; i = i + 1) begin
      ram_mem[i] = 64'd0;
    end
    if ($value$plusargs("HEX=%s", hex_path)) begin
      $readmemh(hex_path, ram_mem);
      `uvm_info("TB_TOP", $sformatf("Loaded 64-bit Main RAM hex image: %s", hex_path), UVM_LOW)
    end else begin
      `uvm_fatal("TB_TOP", "Missing required plusarg +HEX=<file.hex>")
    end
    uvm_config_db #(virtual soc_if)::set(null, "*", "vif", vif);
    run_test("soc_compliance_test");
  end

`ifdef DUMP_FSDB
  initial begin
    $fsdbDumpfile("dump.fsdb");
    $fsdbDumpvars(0, tb_top);
  end
`endif

  // Watchdog timeout (25 ms = 2.5M cycles at 100 MHz)
  initial begin
    #25000000;
    `uvm_fatal("TB_TOP", "Simulation watchdog timeout (25,000,000 ns)")
  end

endmodule
