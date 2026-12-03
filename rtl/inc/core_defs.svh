// SPDX-License-Identifier: MIT
// CoreKernel-O2 Global Architectural Definitions & Inter-Domain Packed Structs
//
// Synthesis compatibility contract (STRICTLY ENFORCED):
//   - Yosys 0.38+92 (`read_verilog -sv -DSYNTHESIS`)
//   - Verilator 4.028 (`--lint-only -Wall`)
//   - Synopsys VCS 2018.09 (`-sverilog`)
// Rules:
//   - File-scope localparam / typedef enum / typedef struct packed ONLY (no SV package/import).
//   - No SV interface/modport, no unpacked array ports, no PARAM'(expr) casts, no '{...} patterns.
//   - Guard all $fatal/$error/assertions with `ifndef SYNTHESIS.

`ifndef CORE_DEFS_SVH
`define CORE_DEFS_SVH

// ============================================================================
// 1. Global Microarchitectural Capacity & Width Parameters
// ============================================================================
localparam int CORE_XLEN          = 32;
localparam int CORE_PADDR_W       = 32;
localparam int CORE_VADDR_W       = 32;
localparam int CORE_ASID_W        = 9;

// Superscalar widths
localparam int CORE_FETCH_W       = 2;   // Up to 2 insns/cycle into IBuffer
localparam int CORE_DECODE_W      = 2;
localparam int CORE_RENAME_W      = 2;
localparam int CORE_DISPATCH_W    = 2;
localparam int CORE_ISSUE_SLOTS   = 3;   // Slot0: ALU0+BRU, Slot1: ALU1+MDU+CSR, Slot2: MEM
localparam int CORE_COMMIT_W      = 2;

// Unified PRF & Rename
localparam int CORE_ARCH_REGS     = 32;
localparam int CORE_AREG_W        = 5;
localparam int CORE_PRF_ENTRIES   = 64;
localparam int CORE_PRF_W         = 6;
localparam int CORE_BR_CHKPT_NUM  = 4;
localparam int CORE_BR_MASK_W     = 4;
localparam int CORE_BR_ID_W       = 2;

// Queues & Buffers
localparam int CORE_FTQ_ENTRIES   = 16;
localparam int CORE_FTQ_W         = 4;
localparam int CORE_IBUF_ENTRIES  = 8;
localparam int CORE_ROB_ENTRIES   = 32;
localparam int CORE_ROB_W         = 5;
localparam int CORE_IQ_ENTRIES    = 8;
localparam int CORE_IQ_W          = 3;
localparam int CORE_LQ_ENTRIES    = 8;
localparam int CORE_LQ_W          = 3;
localparam int CORE_SQ_ENTRIES    = 8;
localparam int CORE_SQ_W          = 3;

// Cache & TLB Geometry (4 KB 2-way VIPT, 32B line -> 64 sets -> VA[10:5], zero aliasing)
localparam int CORE_LINE_BYTES    = 32;
localparam int CORE_LINE_OFF_W    = 5;
localparam int CORE_ICACHE_SETS   = 64;
localparam int CORE_ICACHE_IDX_W  = 6;
localparam int CORE_ICACHE_WAYS   = 2;
localparam int CORE_DCACHE_SETS   = 64;
localparam int CORE_DCACHE_IDX_W  = 6;
localparam int CORE_DCACHE_WAYS   = 2;
localparam int CORE_ITLB_DEF      = 8;
localparam int CORE_DTLB_DEF      = 16;

// BPU Folded History & Metadata Widths (compact XiangShan-style snapshot)
localparam int CORE_GHR_W         = 128;
localparam int CORE_PHR_W         = 16;
localparam int CORE_RAS_DEPTH     = 16;
localparam int CORE_RAS_W         = 4;
localparam int CORE_BPU_META_W    = 64;  // Compact packed TAGE-SC-L + ITTAGE + FTB train/recover meta

// ============================================================================
// 2. Privilege Modes, Exceptions, Interrupts & SFENCE Scopes
// ============================================================================
typedef enum logic [1:0] {
  PRIV_U = 2'b00,
  PRIV_S = 2'b01,
  PRIV_M = 2'b11
} priv_mode_e;

typedef enum logic [3:0] {
  EXC_INSN_MISALIGNED   = 4'd0,
  EXC_INSN_ACCESS_FAULT = 4'd1,
  EXC_ILLEGAL_INSN      = 4'd2,
  EXC_BREAKPOINT        = 4'd3,
  EXC_LOAD_MISALIGNED   = 4'd4,
  EXC_LOAD_ACCESS_FAULT = 4'd5,
  EXC_STORE_MISALIGNED  = 4'd6,
  EXC_STORE_ACCESS_FAULT= 4'd7,
  EXC_ECALL_U           = 4'd8,
  EXC_ECALL_S           = 4'd9,
  EXC_ECALL_M           = 4'd11,
  EXC_INSN_PAGE_FAULT   = 4'd12,
  EXC_LOAD_PAGE_FAULT   = 4'd13,
  EXC_STORE_PAGE_FAULT  = 4'd15
} exc_code_e;

localparam logic [3:0] EXC_NONE = 4'd0; // Paired with exc_valid = 1'b0

typedef enum logic [1:0] {
  SFENCE_ALL        = 2'b00,
  SFENCE_ASID       = 2'b01,
  SFENCE_VADDR      = 2'b10,
  SFENCE_VADDR_ASID = 2'b11
} sfence_scope_e;

// ============================================================================
// 3. BPU / FTQ / Frontend Types (Block A <-> Block B Contract)
// ============================================================================
typedef enum logic [2:0] {
  CFI_NONE   = 3'd0,
  CFI_BR     = 3'd1,
  CFI_JAL    = 3'd2,
  CFI_CALL   = 3'd3,
  CFI_RET    = 3'd4,
  CFI_IND    = 3'd5,  // Non-return indirect JALR (ITTAGE target)
  CFI_ICALL  = 3'd6   // Indirect JALR call (RAS push + ITTAGE target)
} cfi_type_e;

// Prediction block emitted by BPU s1/s2/s3 into FTQ
typedef struct packed {
  logic                        valid;
  logic [30:0]                 start_pc;     // Halfword-aligned PC[31:1]
  logic                        cfi_valid;
  logic [1:0]                  cfi_offset;   // Halfword offset (0..3) in 64-bit fetch window
  logic                        cfi_is_rvc;
  logic [2:0]                  cfi_type;     // cfi_type_e
  logic                        pred_taken;
  logic [30:0]                 pred_target;  // Target PC[31:1]
  logic [CORE_RAS_W-1:0]       ras_tos;
  logic [30:0]                 ras_top_val;
  logic [CORE_BPU_META_W-1:0]  meta;         // TAGE provider/alt/SC/Loop/ITTAGE train info
} bpu_pred_t;

// Narrowed FTQ -> IFU fetch block request (67 bits: carries ras_top_val for F2 cold-RET redirect!)
typedef struct packed {
  logic [30:0]                 start_pc;     // Halfword-aligned PC[31:1]
  logic                        cfi_valid;
  logic [1:0]                  cfi_offset;   // Halfword offset (0..3) in 64-bit fetch window
  logic                        cfi_is_rvc;
  logic                        pred_taken;
  logic [30:0]                 ras_top_val;  // Pre-block RAS top for zero-EX0-flush cold RET!
} ftq_ifu_req_t;

// Commit-time training packet sent from FTQ -> BPU
typedef struct packed {
  logic                        valid;
  logic [30:0]                 start_pc;
  logic                        cfi_valid;
  logic [1:0]                  cfi_offset;
  logic                        cfi_is_rvc;
  logic [2:0]                  cfi_type;     // cfi_type_e
  logic                        actual_taken;
  logic                        mispredicted;
  logic [30:0]                 actual_target;
  logic [CORE_BPU_META_W-1:0]  meta;
} bpu_train_t;

// IFU -> IBuffer -> Decode packet (per lane, 2 lanes/cycle)
typedef struct packed {
  logic                        valid;
  logic [31:0]                 inst;         // Raw 32b or zero-extended 16b RVC
  logic                        is_rvc;
  logic [CORE_FTQ_W-1:0]       ftq_idx;
  logic [1:0]                  ftq_offset;   // Halfword offset from FTQ start_pc
  logic                        is_ftq_end;   // Last instruction in this FTQ fetch block
  logic                        pred_taken;
  logic                        exc_valid;
  logic [3:0]                  exc_code;
  logic                        exc_hi_half;  // 1 if fault occurred on upper half of cross-page 32b insn
} if_ibuf_pkt_t;

// ============================================================================
// 4. Execution Unit & Micro-Op Types (Mid-End <-> Backend <-> MemBlock)
// ============================================================================
typedef enum logic [1:0] {
  IQ_SEL_ALU0 = 2'd0,   // ALU0 + BRU
  IQ_SEL_ALU1 = 2'd1,   // ALU1 + MDU + CSR/Sys
  IQ_SEL_MEM  = 2'd2    // AGU + Load/Store/AMO
} iq_sel_e;

typedef enum logic [2:0] {
  FU_ALU = 3'd0,
  FU_BRU = 3'd1,
  FU_MDU = 3'd2,
  FU_LSU = 3'd3,
  FU_CSR = 3'd4,
  FU_SYS = 3'd5
} fu_cat_e;

typedef enum logic [3:0] {
  ALU_ADD   = 4'd0,
  ALU_SUB   = 4'd1,
  ALU_SLL   = 4'd2,
  ALU_SLT   = 4'd3,
  ALU_SLTU  = 4'd4,
  ALU_XOR   = 4'd5,
  ALU_SRL   = 4'd6,
  ALU_SRA   = 4'd7,
  ALU_OR    = 4'd8,
  ALU_AND   = 4'd9,
  ALU_LUI   = 4'd10,
  ALU_AUIPC = 4'd11
} alu_op_e;

typedef enum logic [3:0] {
  BRU_BEQ       = 4'd0,
  BRU_BNE       = 4'd1,
  BRU_BLT       = 4'd2,
  BRU_BGE       = 4'd3,
  BRU_BLTU      = 4'd4,
  BRU_BGEU      = 4'd5,
  BRU_JAL       = 4'd6,
  BRU_JALR      = 4'd7,
  BRU_CALL      = 4'd8,  // Direct JAL with link rd (x1/x5) -> CFI_CALL
  BRU_JALR_CALL = 4'd9,  // Indirect JALR with link rd -> CFI_ICALL (RAS push + ITTAGE)
  BRU_RET       = 4'd10  // Indirect JALR return (!link(rd) && link(rs1)) -> CFI_RET
} bru_op_e;

typedef enum logic [2:0] {
  MDU_MUL    = 3'd0,
  MDU_MULH   = 3'd1,
  MDU_MULHSU = 3'd2,
  MDU_MULHU  = 3'd3,
  MDU_DIV    = 3'd4,
  MDU_DIVU   = 3'd5,
  MDU_REM    = 3'd6,
  MDU_REMU   = 3'd7
} mdu_op_e;

typedef enum logic [3:0] {
  LSU_LB    = 4'd0,
  LSU_LH    = 4'd1,
  LSU_LW    = 4'd2,
  LSU_LBU   = 4'd3,
  LSU_LHU   = 4'd4,
  LSU_SB    = 4'd5,
  LSU_SH    = 4'd6,
  LSU_SW    = 4'd7,
  LSU_LR    = 4'd8,
  LSU_SC    = 4'd9,
  LSU_AMO   = 4'd10
} lsu_op_e;

typedef enum logic [3:0] {
  AMO_SWAP  = 4'd0,
  AMO_ADD   = 4'd1,
  AMO_XOR   = 4'd2,
  AMO_AND   = 4'd3,
  AMO_OR    = 4'd4,
  AMO_MIN   = 4'd5,
  AMO_MAX   = 4'd6,
  AMO_MINU  = 4'd7,
  AMO_MAXU  = 4'd8
} amo_op_e;

typedef enum logic [2:0] {
  SYS_NONE       = 3'd0,
  SYS_CSR        = 3'd1,
  SYS_ECALL      = 3'd2,
  SYS_EBREAK     = 3'd3,
  SYS_MRET       = 3'd4,
  SYS_SRET       = 3'd5,
  SYS_WFI        = 3'd6,
  SYS_FENCE_SYNC = 3'd7   // Distinguishes FENCE / FENCE.I / SFENCE.VMA via sub_op
} sys_op_e;

// Decoded micro-op (Decode -> Rename)
typedef struct packed {
  logic                        valid;
  logic [1:0]                  iq_sel;       // iq_sel_e (ALU0/ALU1/MEM; pure ALU may load-balance)
  logic                        any_alu;      // 1 if eligible for dynamic ALU0/ALU1 balancing
  logic [2:0]                  fu_cat;       // fu_cat_e
  logic [3:0]                  sub_op;       // alu_op_e / bru_op_e / mdu_op_e / lsu_op_e / sys sub-op
  logic [3:0]                  amo_op;       // amo_op_e (valid when sub_op == LSU_AMO)
  logic                        rs1_en;
  logic [CORE_AREG_W-1:0]      rs1;
  logic                        rs2_en;
  logic [CORE_AREG_W-1:0]      rs2;
  logic                        rd_en;
  logic [CORE_AREG_W-1:0]      rd;
  logic                        use_imm;
  logic [31:0]                 imm;          // Also carries CSR addr in [11:0] for CSR ops
  logic                        is_store;
  logic                        is_load;
  logic                        is_branch;    // Conditional branch or JALR allocating checkpoint
  logic                        is_rvc;
  logic                        is_serial;    // Must execute/commit strictly at ROB head
  logic                        pred_taken;
  logic [CORE_FTQ_W-1:0]       ftq_idx;
  logic [1:0]                  ftq_offset;
  logic                        is_ftq_end;
  logic                        exc_valid;
  logic [3:0]                  exc_code;
  logic                        exc_hi_half;
  logic [31:0]                 raw_inst;     // Retained for illegal-insn mtval & RVFI
} dec_uop_t;

// Renamed micro-op (Rename/Dispatch -> ROB / IQ / LQ / SQ)
typedef struct packed {
  logic                        valid;
  logic [1:0]                  iq_sel;
  logic [2:0]                  fu_cat;
  logic [3:0]                  sub_op;
  logic [3:0]                  amo_op;
  logic                        rs1_en;
  logic [CORE_PRF_W-1:0]       ps1;
  logic                        rs1_rdy;
  logic                        rs2_en;
  logic [CORE_PRF_W-1:0]       ps2;
  logic                        rs2_rdy;
  logic                        rd_en;
  logic [CORE_AREG_W-1:0]      arch_rd;
  logic [CORE_PRF_W-1:0]       pd;
  logic [CORE_PRF_W-1:0]       old_pd;
  logic                        use_imm;
  logic [31:0]                 imm;
  logic [CORE_ROB_W-1:0]       rob_idx;
  logic [CORE_LQ_W-1:0]        lq_idx;
  logic [CORE_SQ_W-1:0]        sq_idx;
  logic [CORE_BR_MASK_W-1:0]   br_dep_mask;  // Branches this uop speculatively depends on
  logic                        alloc_chkpt;  // 1 if this uop owns a checkpoint slot
  logic [CORE_BR_ID_W-1:0]     chkpt_id;
  logic                        is_store;
  logic                        is_load;
  logic                        is_branch;
  logic                        is_rvc;
  logic                        is_serial;
  logic                        pred_taken;
  logic [CORE_FTQ_W-1:0]       ftq_idx;
  logic [1:0]                  ftq_offset;
  logic                        is_ftq_end;
  logic                        exc_valid;
  logic [3:0]                  exc_code;
} rn_uop_t;

// ============================================================================
// 5. Writeback, Redirect, Flush & RVFI Observation Contracts
// ============================================================================
// Common Data Bus writeback packet (3 channels: ALU0/BRU, ALU1/MDU/CSR, MEM)
typedef struct packed {
  logic                        valid;
  logic [CORE_ROB_W-1:0]       rob_idx;
  logic                        rd_en;
  logic [CORE_PRF_W-1:0]       pd;
  logic [31:0]                 data;
  logic                        exc_valid;
  logic [3:0]                  exc_code;
  logic [31:0]                 exc_tval;
} cdb_wb_t;

// 1-cycle Branch Resolution & Misprediction Broadcast (EX0 BRU -> Entire Core)
typedef struct packed {
  logic                        valid;        // A checkpointed branch resolved
  logic                        mispred;      // 1 = squash younger uops & restore checkpoint
  logic [CORE_BR_ID_W-1:0]     chkpt_id;
  logic [CORE_BR_MASK_W-1:0]   chkpt_mask;   // One-hot (1 << chkpt_id)
  logic [CORE_ROB_W-1:0]       rob_idx;
  logic [CORE_FTQ_W-1:0]       ftq_idx;
  logic [1:0]                  ftq_offset;
  logic                        is_rvc;
  logic [2:0]                  cfi_type;     // cfi_type_e
  logic                        actual_taken;
  logic [31:0]                 target_pc;    // Corrected next PC (taken target or fall-through)
} br_redir_t;

// Global ROB-head Commit Flush / Trap / Fence Broadcast
typedef struct packed {
  logic                        flush_valid;
  logic [31:0]                 flush_pc;
  logic                        sfence_valid;
  logic [1:0]                  sfence_scope; // sfence_scope_e
  logic [CORE_ASID_W-1:0]      sfence_asid;
  logic [19:0]                 sfence_vaddr; // VPN[31:12] only (low 12b unused by Sv32 SFENCE.VMA)
  logic                        fencei_valid;
} trap_flush_t;

// Live Architectural CSR state broadcast to MMU / IFU / LSU / Decode
typedef struct packed {
  logic [1:0]                  priv;         // priv_mode_e
  logic [31:0]                 satp;         // MODE[31], ASID[30:22], PPN[21:0]
  logic                        mprv;
  logic [1:0]                  mpp;
  logic                        sum;
  logic                        mxr;
  logic                        tvm;
  logic                        tw;
  logic                        tsr;
  logic                        irq_pending;
  logic [3:0]                  irq_cause;
  logic                        irq_to_s;
} csr_live_t;

// RVFI (RISC-V Formal Interface) per-commit-slot observation packet
typedef struct packed {
  logic                        valid;
  logic [63:0]                 order;
  logic [31:0]                 insn;
  logic                        trap;
  logic                        intr;
  logic [1:0]                  mode;
  logic [4:0]                  rs1_addr;
  logic [4:0]                  rs2_addr;
  logic [31:0]                 rs1_rdata;
  logic [31:0]                 rs2_rdata;
  logic [4:0]                  rd_addr;
  logic [31:0]                 rd_wdata;
  logic [31:0]                 pc_rdata;
  logic [31:0]                 pc_wdata;
  logic [31:0]                 mem_addr;
  logic [3:0]                  mem_rmask;
  logic [3:0]                  mem_wmask;
  logic [31:0]                 mem_rdata;
  logic [31:0]                 mem_wdata;
} rvfi_pkt_t;

`endif // CORE_DEFS_SVH
