// SPDX-License-Identifier: MIT
// CoreKernel-O2 Memory, Translation (Sv32), Cache & Bus Channel Contracts
// Yosys-0.38 + Verilator-4.028 + VCS-2018.09 triple-compatible flat packed structs.

`ifndef CORE_MEM_DEFS_SVH
`define CORE_MEM_DEFS_SVH

`include "core_defs.svh"

// ============================================================================
// 1. Sv32 Page Table Walker (PTW) Request / Response Contracts
// ============================================================================
typedef struct packed {
  logic        valid;
  logic        is_data;      // 0 = iTLB miss, 1 = dTLB miss
  logic [31:0] vaddr;
  logic [21:0] root_ppn;     // satp.PPN[21:0]
} ptw_req_t;

typedef struct packed {
  logic        valid;
  logic        is_data;
  logic [19:0] vpn;          // vaddr[31:12]
  logic [19:0] ppn;          // 32-bit PADDR PPN[19:0]
  logic        is_superpage; // 1 = 4 MiB level-1 leaf, 0 = 4 KiB level-0 leaf
  logic [7:0]  pte_flags;    // {D, A, G, U, X, W, R, V}
  logic        fault;        // 1 = page fault (invalid/malformed/misaligned)
  logic        access_fault; // 1 = physical access/range fault (>32-bit PA or bus error)
} ptw_rsp_t;

// ============================================================================
// 2. Physical Burst RAM Bus (64-bit, 4-beat 32B Cache Line Refill & Writeback)
// ============================================================================
// Simple pipelined burst contract between I$/D$ <-> Bus Xbar <-> RAM
//   - Refill:    req_we=0, req_burst=1 (4 beats of 64-bit = 32B line)
//   - Writeback: req_we=1, req_burst=1 (4 beats of 64-bit = 32B dirty line)
//   - Single:    req_burst=0 (1 beat of 32-bit in low/high lane per addr[2])
typedef struct packed {
  logic        valid;
  logic        we;           // 0 = read, 1 = write
  logic        burst;        // 1 = 4-beat 32B line burst, 0 = single 32-bit word
  logic [31:0] addr;         // Byte address (32B-aligned if burst=1, 4B-aligned if burst=0)
  logic [63:0] wdata;        // Write beat data
  logic [7:0]  wstrb;        // Byte write strobe
  logic        wlast;        // Final beat of write burst
} mem_burst_req_t;

typedef struct packed {
  logic        valid;
  logic [63:0] rdata;
  logic        rlast;        // Final beat of read burst
  logic        err;          // Physical access/bus error
} mem_burst_rsp_t;

// ============================================================================
// 3. 32-bit Uncached MMIO Channel (CPU MemBlock -> CLINT/PLIC/UART/Timer/SysCon)
// ============================================================================
typedef struct packed {
  logic        valid;
  logic        we;
  logic [31:0] addr;
  logic [31:0] wdata;
  logic [3:0]  wstrb;
} mmio_req_t;

typedef struct packed {
  logic        valid;
  logic [31:0] rdata;
  logic        err;
} mmio_rsp_t;

// ============================================================================
// 4. Backend Slot 2 (IQ_MEM / RF) -> MemBlock Issue & Commit Interfaces
// ============================================================================
typedef struct packed {
  logic                      valid;
  logic [3:0]                lsu_op;      // lsu_op_e
  logic [3:0]                amo_op;      // amo_op_e
  logic                      is_store;
  logic                      is_load;
  logic                      is_serial;   // AMO / LR / SC / MMIO
  logic [31:0]               base_val;    // rs1
  logic [31:0]               store_val;   // rs2
  logic [31:0]               imm;
  logic [CORE_ROB_W-1:0]     rob_idx;
  logic [CORE_PRF_W-1:0]     pd;
  logic                      rd_en;
  logic [CORE_LQ_W-1:0]      lq_idx;
  logic [CORE_SQ_W-1:0]      sq_idx;
  logic [CORE_BR_MASK_W-1:0] br_dep_mask;
} mem_issue_t;

// Rename/Dispatch allocation to MemBlock (up to 2-wide in-order LQ/SQ allocation)
typedef struct packed {
  logic                      valid;
  logic                      is_load;
  logic                      is_store;
  logic [CORE_ROB_W-1:0]     rob_idx;
  logic [CORE_BR_MASK_W-1:0] br_dep_mask;
} mem_alloc_t;

`endif // CORE_MEM_DEFS_SVH
