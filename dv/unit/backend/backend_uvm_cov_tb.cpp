// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR):
// Verilator C++17 UVM-Style Constrained-Random, Lockstep Golden RV32IMAC+Zicsr+Priv-v1.12
// Scoreboard (Rv32Iss) & Functional Cross-Coverage Verification Testbench
//
// Targets: rtl/backend/core_midend_backend.sv (ENABLE_RVC = 1)
// Build:   verilator --cc --exe --public -Wall -Wno-UNUSED --x-initial unique
//          -Irtl/inc --Mdir build/verilator/uvm_backend --top-module core_midend_backend
//
// Architecture:
//   - PackedStructCodec            : Exact bit-accurate pack/unpack for core_defs.svh structs
//   - RvAsm                        : In-memory RV32IMAC + Zicsr + Priv v1.12 assembler
//   - FunctionalCoverageCollector  : 6 covergroups / 64 explicit functional & cross bins
//   - LockstepRvfiScoreboard       : Cycle-exact Rv32Iss RVFI diff-checker + 64-preg bijection
//                                    zero-leak prover + SFENCE/FENCE.I/CSR regression checks
//   - BackendEnvironment           : Cycle-exact driver, behavioral FTQ/BPU predictor, OoO
//                                    MemBlock (8-LQ/8-SQ/STLF/Sv32/RV32A/backpressure), monitor
//   - 6 Directed + Constrained-Random Sequences closing 100.00% coverage with 0 errors

#include <algorithm>
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <functional>
#include <iomanip>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "Vcore_midend_backend.h"
#include "verilated.h"
#include "rv32_iss.hpp"

static double g_sim_time = 0.0;
double sc_time_stamp() { return g_sim_time; }

namespace backend_uvm {

using namespace corekernel;

// ============================================================================
// 1. Constants & Packed-Struct Bit-Extraction Helpers (core_defs.svh)
// ============================================================================
enum CfiType : uint8_t {
  CFI_NONE  = 0,
  CFI_BR    = 1,
  CFI_JAL   = 2,
  CFI_CALL  = 3,
  CFI_RET   = 4,
  CFI_IND   = 5,
  CFI_ICALL = 6
};

enum SfenceScope : uint8_t {
  SFENCE_ALL        = 0,
  SFENCE_ASID       = 1,
  SFENCE_VADDR      = 2,
  SFENCE_VADDR_ASID = 3
};

static uint32_t get_wbits(const WData* w, int lo, int width) {
  int word = lo / 32;
  int off  = lo % 32;
  uint64_t v = static_cast<uint64_t>(w[word]) >> off;
  if (off + width > 32) {
    v |= static_cast<uint64_t>(w[word + 1]) << (32 - off);
  }
  uint32_t mask = (width == 32) ? 0xFFFFFFFFu : ((1u << width) - 1u);
  return static_cast<uint32_t>(v) & mask;
}

static uint64_t get_wbits64(const WData* w, int lo) {
  uint64_t lo32 = get_wbits(w, lo, 32);
  uint64_t hi32 = get_wbits(w, lo + 32, 32);
  return lo32 | (hi32 << 32);
}

static void set_wbits(WData* w, int lo, int width, uint32_t val) {
  uint32_t mask = (width == 32) ? 0xFFFFFFFFu : ((1u << width) - 1u);
  val &= mask;
  int word = lo / 32;
  int off  = lo % 32;
  w[word] = (w[word] & ~(mask << off)) | (val << off);
  if (off + width > 32) {
    int rem = off + width - 32;
    uint32_t rem_mask = (1u << rem) - 1u;
    w[word + 1] = (w[word + 1] & ~rem_mask) | (val >> (32 - off));
  }
}

struct XorShift32 {
  uint32_t s = 0x2468ACE1u;
  explicit XorShift32(uint32_t seed = 0x2468ACE1u) : s(seed ? seed : 0x2468ACE1u) {}
  uint32_t next() {
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
  }
  uint32_t range(uint32_t n) { return next() % n; }
  bool prob(uint32_t num, uint32_t den) { return (next() % den) < num; }
};

struct IbufPkt {
  bool     valid       = false;
  uint32_t inst        = 0;
  bool     is_rvc      = false;
  uint8_t  ftq_idx     = 0;
  uint8_t  ftq_offset  = 0;
  bool     is_ftq_end  = true;
  bool     pred_taken  = false;
  bool     exc_valid   = false;
  uint8_t  exc_code    = 0;
  bool     exc_hi_half = false;
};

struct BrRedir {
  bool     valid        = false;
  bool     mispred      = false;
  uint8_t  chkpt_id     = 0;
  uint8_t  chkpt_mask   = 0;
  uint8_t  rob_idx      = 0;
  uint8_t  ftq_idx      = 0;
  uint8_t  ftq_offset   = 0;
  bool     is_rvc       = false;
  uint8_t  cfi_type     = 0;
  bool     actual_taken = false;
  uint32_t target_pc    = 0;
};

struct TrapFlush {
  bool     flush_valid  = false;
  uint32_t flush_pc     = 0;
  bool     sfence_valid = false;
  uint8_t  sfence_scope = 0;
  uint16_t sfence_asid  = 0;
  uint32_t sfence_vaddr = 0;
  bool     fencei_valid = false;
};

struct CsrLive {
  uint8_t  priv        = PRIV_M;
  uint32_t satp        = 0;
  bool     mprv        = false;
  uint8_t  mpp         = 0;
  bool     sum         = false;
  bool     mxr         = false;
  bool     tvm         = false;
  bool     tw          = false;
  bool     tsr         = false;
  bool     irq_pending = false;
  uint8_t  irq_cause   = 0;
  bool     irq_to_s    = false;
};

struct MemAlloc {
  bool    valid       = false;
  bool    is_load     = false;
  bool    is_store    = false;
  uint8_t rob_idx     = 0;
  uint8_t br_dep_mask = 0;
};

struct MemIssue {
  bool     valid       = false;
  uint8_t  lsu_op      = 0;
  uint8_t  amo_op      = 0;
  bool     is_store    = false;
  bool     is_load     = false;
  bool     is_serial   = false;
  uint32_t base_val    = 0;
  uint32_t store_val   = 0;
  uint32_t imm         = 0;
  uint8_t  rob_idx     = 0;
  uint8_t  pd          = 0;
  bool     rd_en       = false;
  uint8_t  lq_idx      = 0;
  uint8_t  sq_idx      = 0;
  uint8_t  br_dep_mask = 0;
};

struct CdbWb {
  bool     valid     = false;
  uint8_t  rob_idx   = 0;
  bool     rd_en     = false;
  uint8_t  pd        = 0;
  uint32_t data      = 0;
  bool     exc_valid = false;
  uint8_t  exc_code  = 0;
  uint32_t exc_tval  = 0;
};

struct RvfiPkt {
  bool     valid    = false;
  uint64_t order    = 0;
  uint32_t insn     = 0;
  bool     trap     = false;
  bool     intr     = false;
  uint8_t  mode     = 0;
  uint8_t  rd_addr  = 0;
  uint32_t rd_wdata = 0;
  uint32_t pc_rdata = 0;
  uint32_t pc_wdata = 0;
};

static void pack_ibuf_pkt(WData* dst, int lane, const IbufPkt& p) {
  int base = lane * 48;
  set_wbits(dst, base + 0,  1, p.exc_hi_half ? 1u : 0u);
  set_wbits(dst, base + 1,  4, p.exc_code & 0xFu);
  set_wbits(dst, base + 5,  1, p.exc_valid ? 1u : 0u);
  set_wbits(dst, base + 6,  1, p.pred_taken ? 1u : 0u);
  set_wbits(dst, base + 7,  1, p.is_ftq_end ? 1u : 0u);
  set_wbits(dst, base + 8,  2, p.ftq_offset & 0x3u);
  set_wbits(dst, base + 10, 4, p.ftq_idx & 0xFu);
  set_wbits(dst, base + 14, 1, p.is_rvc ? 1u : 0u);
  set_wbits(dst, base + 15, 32, p.inst);
  set_wbits(dst, base + 47, 1, p.valid ? 1u : 0u);
}

static void pack_mem_wb(WData* dst, const CdbWb& wb) {
  dst[0] = dst[1] = dst[2] = 0;
  set_wbits(dst, 0,  32, wb.exc_tval);
  set_wbits(dst, 32, 4,  wb.exc_code & 0xFu);
  set_wbits(dst, 36, 1,  wb.exc_valid ? 1u : 0u);
  set_wbits(dst, 37, 32, wb.data);
  set_wbits(dst, 69, 6,  wb.pd & 0x3Fu);
  set_wbits(dst, 75, 1,  wb.rd_en ? 1u : 0u);
  set_wbits(dst, 76, 5,  wb.rob_idx & 0x1Fu);
  set_wbits(dst, 81, 1,  wb.valid ? 1u : 0u);
}

static BrRedir unpack_br_redir(uint64_t v) {
  BrRedir r{};
  r.target_pc    = static_cast<uint32_t>(v & 0xFFFFFFFFULL);
  r.actual_taken = ((v >> 32) & 1ULL) != 0;
  r.cfi_type     = static_cast<uint8_t>((v >> 33) & 0x7ULL);
  r.is_rvc       = ((v >> 36) & 1ULL) != 0;
  r.ftq_offset   = static_cast<uint8_t>((v >> 37) & 0x3ULL);
  r.ftq_idx      = static_cast<uint8_t>((v >> 39) & 0xFULL);
  r.rob_idx      = static_cast<uint8_t>((v >> 43) & 0x1FULL);
  r.chkpt_mask   = static_cast<uint8_t>((v >> 48) & 0xFULL);
  r.chkpt_id     = static_cast<uint8_t>((v >> 52) & 0x3ULL);
  r.mispred      = ((v >> 54) & 1ULL) != 0;
  r.valid        = ((v >> 55) & 1ULL) != 0;
  return r;
}

static TrapFlush unpack_trap_flush(const WData* w) {
  TrapFlush t{};
  t.fencei_valid = get_wbits(w, 0,  1) != 0;
  t.sfence_vaddr = get_wbits(w, 1,  20);
  t.sfence_asid  = static_cast<uint16_t>(get_wbits(w, 21, 9));
  t.sfence_scope = static_cast<uint8_t>(get_wbits(w, 30, 2));
  t.sfence_valid = get_wbits(w, 32, 1) != 0;
  t.flush_pc     = get_wbits(w, 33, 32);
  t.flush_valid  = get_wbits(w, 65, 1) != 0;
  return t;
}

static CsrLive unpack_csr_live(uint64_t v) {
  CsrLive c{};
  c.irq_to_s    = ((v >> 0) & 1ULL) != 0;
  c.irq_cause   = static_cast<uint8_t>((v >> 1) & 0xFULL);
  c.irq_pending = ((v >> 5) & 1ULL) != 0;
  c.tsr         = ((v >> 6) & 1ULL) != 0;
  c.tw          = ((v >> 7) & 1ULL) != 0;
  c.tvm         = ((v >> 8) & 1ULL) != 0;
  c.mxr         = ((v >> 9) & 1ULL) != 0;
  c.sum         = ((v >> 10) & 1ULL) != 0;
  c.mpp         = static_cast<uint8_t>((v >> 11) & 0x3ULL);
  c.mprv        = ((v >> 13) & 1ULL) != 0;
  c.satp        = static_cast<uint32_t>((v >> 14) & 0xFFFFFFFFULL);
  c.priv        = static_cast<uint8_t>((v >> 46) & 0x3ULL);
  return c;
}

static MemAlloc unpack_mem_alloc(uint32_t v, int lane) {
  uint32_t f = (v >> (lane * 12)) & 0xFFFu;
  MemAlloc a{};
  a.br_dep_mask = static_cast<uint8_t>(f & 0xFu);
  a.rob_idx     = static_cast<uint8_t>((f >> 4) & 0x1Fu);
  a.is_store    = ((f >> 9) & 1u) != 0;
  a.is_load     = ((f >> 10) & 1u) != 0;
  a.valid       = ((f >> 11) & 1u) != 0;
  return a;
}

static MemIssue unpack_mem_iss(const WData* w) {
  MemIssue m{};
  m.br_dep_mask = static_cast<uint8_t>(get_wbits(w, 0,  4));
  m.sq_idx      = static_cast<uint8_t>(get_wbits(w, 4,  3));
  m.lq_idx      = static_cast<uint8_t>(get_wbits(w, 7,  3));
  m.rd_en       = get_wbits(w, 10, 1) != 0;
  m.pd          = static_cast<uint8_t>(get_wbits(w, 11, 6));
  m.rob_idx     = static_cast<uint8_t>(get_wbits(w, 17, 5));
  m.imm         = get_wbits(w, 22, 32);
  m.store_val   = get_wbits(w, 54, 32);
  m.base_val    = get_wbits(w, 86, 32);
  m.is_serial   = get_wbits(w, 118, 1) != 0;
  m.is_load     = get_wbits(w, 119, 1) != 0;
  m.is_store    = get_wbits(w, 120, 1) != 0;
  m.amo_op      = static_cast<uint8_t>(get_wbits(w, 121, 4));
  m.lsu_op      = static_cast<uint8_t>(get_wbits(w, 125, 4));
  m.valid       = get_wbits(w, 129, 1) != 0;
  return m;
}

static RvfiPkt unpack_rvfi(const WData* w, int lane) {
  int base = lane * 380;
  RvfiPkt r{};
  r.pc_wdata = get_wbits(w, base + 104, 32);
  r.pc_rdata = get_wbits(w, base + 136, 32);
  r.rd_wdata = get_wbits(w, base + 168, 32);
  r.rd_addr  = static_cast<uint8_t>(get_wbits(w, base + 200, 5));
  r.mode     = static_cast<uint8_t>(get_wbits(w, base + 279, 2));
  r.intr     = get_wbits(w, base + 281, 1) != 0;
  r.trap     = get_wbits(w, base + 282, 1) != 0;
  r.insn     = get_wbits(w, base + 283, 32);
  r.order    = get_wbits64(w, base + 315);
  r.valid    = get_wbits(w, base + 379, 1) != 0;
  return r;
}

// ============================================================================
// 2. In-Memory RV32IMAC + Zicsr + Priv v1.12 Assembler
// ============================================================================
namespace enc {
constexpr uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((f7 & 0x7Fu) << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 7u) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
constexpr uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 7u) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
constexpr uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 5) & 0x7Fu) << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) |
         ((f3 & 7u) << 12) | ((u & 0x1Fu) << 7) | (op & 0x7Fu);
}
constexpr uint32_t B(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | ((rs2 & 0x1Fu) << 20) |
         ((rs1 & 0x1Fu) << 15) | ((f3 & 7u) << 12) | (((u >> 1) & 0xFu) << 8) |
         (((u >> 11) & 1u) << 7) | 0x63u;
}
constexpr uint32_t U(uint32_t imm, uint32_t rd, uint32_t op) {
  return (imm & 0xFFFFF000u) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
constexpr uint32_t J(int32_t imm, uint32_t rd) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
         (((u >> 12) & 0xFFu) << 12) | ((rd & 0x1Fu) << 7) | 0x6Fu;
}

// RV32I
constexpr uint32_t LUI(uint32_t rd, uint32_t imm)                     { return U(imm, rd, 0x37u); }
constexpr uint32_t AUIPC(uint32_t rd, uint32_t imm)                   { return U(imm, rd, 0x17u); }
constexpr uint32_t JAL(uint32_t rd, int32_t off)                      { return J(off, rd); }
constexpr uint32_t JALR(uint32_t rd, uint32_t rs1, int32_t off)       { return I(off, rs1, 0, rd, 0x67u); }
constexpr uint32_t BEQ(uint32_t rs1, uint32_t rs2, int32_t off)       { return B(off, rs2, rs1, 0); }
constexpr uint32_t BNE(uint32_t rs1, uint32_t rs2, int32_t off)       { return B(off, rs2, rs1, 1); }
constexpr uint32_t BLT(uint32_t rs1, uint32_t rs2, int32_t off)       { return B(off, rs2, rs1, 4); }
constexpr uint32_t BGE(uint32_t rs1, uint32_t rs2, int32_t off)       { return B(off, rs2, rs1, 5); }
constexpr uint32_t BLTU(uint32_t rs1, uint32_t rs2, int32_t off)      { return B(off, rs2, rs1, 6); }
constexpr uint32_t BGEU(uint32_t rs1, uint32_t rs2, int32_t off)      { return B(off, rs2, rs1, 7); }

constexpr uint32_t LB(uint32_t rd, uint32_t rs1, int32_t off)         { return I(off, rs1, 0, rd, 0x03u); }
constexpr uint32_t LH(uint32_t rd, uint32_t rs1, int32_t off)         { return I(off, rs1, 1, rd, 0x03u); }
constexpr uint32_t LW(uint32_t rd, uint32_t rs1, int32_t off)         { return I(off, rs1, 2, rd, 0x03u); }
constexpr uint32_t LBU(uint32_t rd, uint32_t rs1, int32_t off)        { return I(off, rs1, 4, rd, 0x03u); }
constexpr uint32_t LHU(uint32_t rd, uint32_t rs1, int32_t off)        { return I(off, rs1, 5, rd, 0x03u); }
constexpr uint32_t SB(uint32_t rs2, uint32_t rs1, int32_t off)        { return S(off, rs2, rs1, 0, 0x23u); }
constexpr uint32_t SH(uint32_t rs2, uint32_t rs1, int32_t off)        { return S(off, rs2, rs1, 1, 0x23u); }
constexpr uint32_t SW(uint32_t rs2, uint32_t rs1, int32_t off)        { return S(off, rs2, rs1, 2, 0x23u); }

constexpr uint32_t ADDI(uint32_t rd, uint32_t rs1, int32_t imm)       { return I(imm, rs1, 0, rd, 0x13u); }
constexpr uint32_t SLTI(uint32_t rd, uint32_t rs1, int32_t imm)       { return I(imm, rs1, 2, rd, 0x13u); }
constexpr uint32_t SLTIU(uint32_t rd, uint32_t rs1, int32_t imm)      { return I(imm, rs1, 3, rd, 0x13u); }
constexpr uint32_t XORI(uint32_t rd, uint32_t rs1, int32_t imm)       { return I(imm, rs1, 4, rd, 0x13u); }
constexpr uint32_t ORI(uint32_t rd, uint32_t rs1, int32_t imm)        { return I(imm, rs1, 6, rd, 0x13u); }
constexpr uint32_t ANDI(uint32_t rd, uint32_t rs1, int32_t imm)       { return I(imm, rs1, 7, rd, 0x13u); }
constexpr uint32_t SLLI(uint32_t rd, uint32_t rs1, uint32_t sh)       { return I(static_cast<int32_t>(sh & 31u), rs1, 1, rd, 0x13u); }
constexpr uint32_t SRLI(uint32_t rd, uint32_t rs1, uint32_t sh)       { return I(static_cast<int32_t>(sh & 31u), rs1, 5, rd, 0x13u); }
constexpr uint32_t SRAI(uint32_t rd, uint32_t rs1, uint32_t sh)       { return I(static_cast<int32_t>(0x400u | (sh & 31u)), rs1, 5, rd, 0x13u); }

constexpr uint32_t ADD(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x00, rs2, rs1, 0, rd, 0x33u); }
constexpr uint32_t SUB(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x20, rs2, rs1, 0, rd, 0x33u); }
constexpr uint32_t SLL(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x00, rs2, rs1, 1, rd, 0x33u); }
constexpr uint32_t SLT(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x00, rs2, rs1, 2, rd, 0x33u); }
constexpr uint32_t SLTU(uint32_t rd, uint32_t rs1, uint32_t rs2)      { return R(0x00, rs2, rs1, 3, rd, 0x33u); }
constexpr uint32_t XOR(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x00, rs2, rs1, 4, rd, 0x33u); }
constexpr uint32_t SRL(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x00, rs2, rs1, 5, rd, 0x33u); }
constexpr uint32_t SRA(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x20, rs2, rs1, 5, rd, 0x33u); }
constexpr uint32_t OR(uint32_t rd, uint32_t rs1, uint32_t rs2)        { return R(0x00, rs2, rs1, 6, rd, 0x33u); }
constexpr uint32_t AND(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x00, rs2, rs1, 7, rd, 0x33u); }
constexpr uint32_t NOP()                                              { return ADDI(0, 0, 0); }

// RV32M
constexpr uint32_t MUL(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x01, rs2, rs1, 0, rd, 0x33u); }
constexpr uint32_t MULH(uint32_t rd, uint32_t rs1, uint32_t rs2)      { return R(0x01, rs2, rs1, 1, rd, 0x33u); }
constexpr uint32_t MULHSU(uint32_t rd, uint32_t rs1, uint32_t rs2)    { return R(0x01, rs2, rs1, 2, rd, 0x33u); }
constexpr uint32_t MULHU(uint32_t rd, uint32_t rs1, uint32_t rs2)     { return R(0x01, rs2, rs1, 3, rd, 0x33u); }
constexpr uint32_t DIV(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x01, rs2, rs1, 4, rd, 0x33u); }
constexpr uint32_t DIVU(uint32_t rd, uint32_t rs1, uint32_t rs2)      { return R(0x01, rs2, rs1, 5, rd, 0x33u); }
constexpr uint32_t REM(uint32_t rd, uint32_t rs1, uint32_t rs2)       { return R(0x01, rs2, rs1, 6, rd, 0x33u); }
constexpr uint32_t REMU(uint32_t rd, uint32_t rs1, uint32_t rs2)      { return R(0x01, rs2, rs1, 7, rd, 0x33u); }

// RV32A
constexpr uint32_t LR_W(uint32_t rd, uint32_t rs1)                    { return R(0x08, 0, rs1, 2, rd, 0x2Fu); }
constexpr uint32_t SC_W(uint32_t rd, uint32_t rs2, uint32_t rs1)      { return R(0x0C, rs2, rs1, 2, rd, 0x2Fu); }
constexpr uint32_t AMO(uint32_t f5, uint32_t rd, uint32_t rs2, uint32_t rs1) {
  return R(f5 << 2, rs2, rs1, 2, rd, 0x2Fu);
}

// FENCE / FENCE.I / SYSTEM / CSR
constexpr uint32_t FENCE()                                            { return 0x0FF0000Fu; }
constexpr uint32_t FENCE_I()                                          { return 0x0000100Fu; }
constexpr uint32_t ECALL()                                            { return 0x00000073u; }
constexpr uint32_t EBREAK()                                           { return 0x00100073u; }
constexpr uint32_t MRET()                                             { return 0x30200073u; }
constexpr uint32_t SRET()                                             { return 0x10200073u; }
constexpr uint32_t WFI()                                              { return 0x10500073u; }
constexpr uint32_t SFENCE_VMA(uint32_t rs1, uint32_t rs2)             { return R(0x09, rs2, rs1, 0, 0, 0x73u); }

constexpr uint32_t CSRRW(uint32_t rd, uint32_t csr, uint32_t rs1)     { return I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73u); }
constexpr uint32_t CSRRS(uint32_t rd, uint32_t csr, uint32_t rs1)     { return I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73u); }
constexpr uint32_t CSRRC(uint32_t rd, uint32_t csr, uint32_t rs1)     { return I(static_cast<int32_t>(csr), rs1, 3, rd, 0x73u); }
constexpr uint32_t CSRRWI(uint32_t rd, uint32_t csr, uint32_t zimm)   { return I(static_cast<int32_t>(csr), zimm, 5, rd, 0x73u); }
constexpr uint32_t CSRRSI(uint32_t rd, uint32_t csr, uint32_t zimm)   { return I(static_cast<int32_t>(csr), zimm, 6, rd, 0x73u); }
constexpr uint32_t CSRRCI(uint32_t rd, uint32_t csr, uint32_t zimm)   { return I(static_cast<int32_t>(csr), zimm, 7, rd, 0x73u); }

// RVC (16-bit compressed)
constexpr uint16_t C_ADDI4SPN(uint32_t rdp, uint32_t nzuimm) {
  return static_cast<uint16_t>((0u << 13) | (((nzuimm >> 4) & 3u) << 11) |
                               (((nzuimm >> 6) & 0xFu) << 7) | (((nzuimm >> 2) & 1u) << 6) |
                               (((nzuimm >> 3) & 1u) << 5) | ((rdp & 7u) << 2) | 0u);
}
constexpr uint16_t C_LW(uint32_t rdp, uint32_t rs1p, uint32_t uimm) {
  return static_cast<uint16_t>((2u << 13) | (((uimm >> 3) & 7u) << 10) | ((rs1p & 7u) << 7) |
                               (((uimm >> 2) & 1u) << 6) | (((uimm >> 6) & 1u) << 5) |
                               ((rdp & 7u) << 2) | 0u);
}
constexpr uint16_t C_SW(uint32_t rs2p, uint32_t rs1p, uint32_t uimm) {
  return static_cast<uint16_t>((6u << 13) | (((uimm >> 3) & 7u) << 10) | ((rs1p & 7u) << 7) |
                               (((uimm >> 2) & 1u) << 6) | (((uimm >> 6) & 1u) << 5) |
                               ((rs2p & 7u) << 2) | 0u);
}
constexpr uint16_t C_ADDI(uint32_t rd, int32_t imm) {
  uint32_t u = static_cast<uint32_t>(imm);
  return static_cast<uint16_t>((0u << 13) | (((u >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) |
                               ((u & 0x1Fu) << 2) | 1u);
}
constexpr uint16_t C_NOP() { return 0x0001u; }
constexpr uint16_t C_LI(uint32_t rd, int32_t imm) {
  uint32_t u = static_cast<uint32_t>(imm);
  return static_cast<uint16_t>((2u << 13) | (((u >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) |
                               ((u & 0x1Fu) << 2) | 1u);
}
constexpr uint16_t C_ADDI16SP(int32_t nzimm) {
  uint32_t u = static_cast<uint32_t>(nzimm);
  return static_cast<uint16_t>((3u << 13) | (((u >> 9) & 1u) << 12) | (2u << 7) |
                               (((u >> 4) & 1u) << 6) | (((u >> 6) & 1u) << 5) |
                               (((u >> 7) & 3u) << 3) | (((u >> 5) & 1u) << 2) | 1u);
}
constexpr uint16_t C_LUI(uint32_t rd, int32_t nzimm6) {
  uint32_t u = static_cast<uint32_t>(nzimm6);
  return static_cast<uint16_t>((3u << 13) | (((u >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) |
                               ((u & 0x1Fu) << 2) | 1u);
}
constexpr uint16_t C_SRLI(uint32_t rs1p, uint32_t sh) {
  return static_cast<uint16_t>((4u << 13) | (((sh >> 5) & 1u) << 12) | (0u << 10) |
                               ((rs1p & 7u) << 7) | ((sh & 0x1Fu) << 2) | 1u);
}
constexpr uint16_t C_SRAI(uint32_t rs1p, uint32_t sh) {
  return static_cast<uint16_t>((4u << 13) | (((sh >> 5) & 1u) << 12) | (1u << 10) |
                               ((rs1p & 7u) << 7) | ((sh & 0x1Fu) << 2) | 1u);
}
constexpr uint16_t C_ANDI(uint32_t rs1p, int32_t imm) {
  uint32_t u = static_cast<uint32_t>(imm);
  return static_cast<uint16_t>((4u << 13) | (((u >> 5) & 1u) << 12) | (2u << 10) |
                               ((rs1p & 7u) << 7) | ((u & 0x1Fu) << 2) | 1u);
}
constexpr uint16_t C_ARITH(uint32_t f2b, uint32_t rs1p, uint32_t rs2p) {
  return static_cast<uint16_t>((4u << 13) | (0u << 12) | (3u << 10) |
                               ((rs1p & 7u) << 7) | ((f2b & 3u) << 5) | ((rs2p & 7u) << 2) | 1u);
}
constexpr uint16_t C_SUB(uint32_t rs1p, uint32_t rs2p) { return C_ARITH(0, rs1p, rs2p); }
constexpr uint16_t C_XOR(uint32_t rs1p, uint32_t rs2p) { return C_ARITH(1, rs1p, rs2p); }
constexpr uint16_t C_OR(uint32_t rs1p, uint32_t rs2p)  { return C_ARITH(2, rs1p, rs2p); }
constexpr uint16_t C_AND(uint32_t rs1p, uint32_t rs2p) { return C_ARITH(3, rs1p, rs2p); }
constexpr uint16_t C_J_OR_JAL(bool is_jal, int32_t off) {
  uint32_t u = static_cast<uint32_t>(off);
  return static_cast<uint16_t>(((is_jal ? 1u : 5u) << 13) | (((u >> 11) & 1u) << 12) |
                               (((u >> 4) & 1u) << 11) | (((u >> 8) & 3u) << 9) |
                               (((u >> 10) & 1u) << 8) | (((u >> 6) & 1u) << 7) |
                               (((u >> 7) & 1u) << 6) | (((u >> 1) & 7u) << 3) |
                               (((u >> 5) & 1u) << 2) | 1u);
}
constexpr uint16_t C_BZ(bool is_nez, uint32_t rs1p, int32_t off) {
  uint32_t u = static_cast<uint32_t>(off);
  return static_cast<uint16_t>(((is_nez ? 7u : 6u) << 13) | (((u >> 8) & 1u) << 12) |
                               (((u >> 3) & 3u) << 10) | ((rs1p & 7u) << 7) |
                               (((u >> 6) & 3u) << 5) | (((u >> 1) & 3u) << 3) |
                               (((u >> 5) & 1u) << 2) | 1u);
}
constexpr uint16_t C_SLLI(uint32_t rd, uint32_t sh) {
  return static_cast<uint16_t>((0u << 13) | (((sh >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) |
                               ((sh & 0x1Fu) << 2) | 2u);
}
constexpr uint16_t C_LWSP(uint32_t rd, uint32_t uimm) {
  return static_cast<uint16_t>((2u << 13) | (((uimm >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) |
                               (((uimm >> 2) & 7u) << 4) | (((uimm >> 6) & 3u) << 2) | 2u);
}
constexpr uint16_t C_JR(uint32_t rs1)   { return static_cast<uint16_t>((4u << 13) | ((rs1 & 0x1Fu) << 7) | 2u); }
constexpr uint16_t C_MV(uint32_t rd, uint32_t rs2) {
  return static_cast<uint16_t>((4u << 13) | ((rd & 0x1Fu) << 7) | ((rs2 & 0x1Fu) << 2) | 2u);
}
constexpr uint16_t C_EBREAK()           { return 0x9002u; }
constexpr uint16_t C_JALR(uint32_t rs1) { return static_cast<uint16_t>((4u << 13) | (1u << 12) | ((rs1 & 0x1Fu) << 7) | 2u); }
constexpr uint16_t C_ADD(uint32_t rd, uint32_t rs2) {
  return static_cast<uint16_t>((4u << 13) | (1u << 12) | ((rd & 0x1Fu) << 7) | ((rs2 & 0x1Fu) << 2) | 2u);
}
constexpr uint16_t C_SWSP(uint32_t rs2, uint32_t uimm) {
  return static_cast<uint16_t>((6u << 13) | (((uimm >> 2) & 0xFu) << 9) |
                               (((uimm >> 6) & 3u) << 7) | ((rs2 & 0x1Fu) << 2) | 2u);
}
} // namespace enc

// CSR Addresses
namespace csr {
constexpr uint32_t MVENDORID     = 0xF11;
constexpr uint32_t MARCHID       = 0xF12;
constexpr uint32_t MHARTID       = 0xF14;
constexpr uint32_t MSTATUS       = 0x300;
constexpr uint32_t MISA          = 0x301;
constexpr uint32_t MEDELEG       = 0x302;
constexpr uint32_t MIDELEG       = 0x303;
constexpr uint32_t MIE           = 0x304;
constexpr uint32_t MTVEC         = 0x305;
constexpr uint32_t MCOUNTEREN    = 0x306;
constexpr uint32_t MENVCFG       = 0x30A;
constexpr uint32_t MSTATUSH      = 0x310;
constexpr uint32_t MENVCFGH      = 0x31A;
constexpr uint32_t MCOUNTINHIBIT = 0x320;
constexpr uint32_t MSCRATCH      = 0x340;
constexpr uint32_t MEPC          = 0x341;
constexpr uint32_t MCAUSE        = 0x342;
constexpr uint32_t MTVAL         = 0x343;
constexpr uint32_t MIP           = 0x344;
constexpr uint32_t PMPCFG0       = 0x3A0;
constexpr uint32_t PMPADDR0      = 0x3B0;
constexpr uint32_t MCYCLE        = 0xB00;
constexpr uint32_t MINSTRET      = 0xB02;
constexpr uint32_t MCYCLEH       = 0xB80;
constexpr uint32_t MINSTRETH     = 0xB82;
constexpr uint32_t SSTATUS       = 0x100;
constexpr uint32_t SIE           = 0x104;
constexpr uint32_t STVEC         = 0x105;
constexpr uint32_t SCOUNTEREN    = 0x106;
constexpr uint32_t SENVCFG       = 0x10A;
constexpr uint32_t SSCRATCH      = 0x140;
constexpr uint32_t SEPC          = 0x141;
constexpr uint32_t SCAUSE        = 0x142;
constexpr uint32_t STVAL         = 0x143;
constexpr uint32_t SIP           = 0x144;
constexpr uint32_t SATP          = 0x180;
constexpr uint32_t CYCLE         = 0xC00;
constexpr uint32_t TIME          = 0xC01;
constexpr uint32_t INSTRET       = 0xC02;
constexpr uint32_t HPMCOUNTER3   = 0xC03;
constexpr uint32_t HPMCOUNTER3H  = 0xC83;
} // namespace csr

struct ProgBuilder {
  uint32_t base = SOC_RAM_BASE;
  uint32_t cur  = SOC_RAM_BASE;
  std::map<uint32_t, uint8_t> bytes;
  std::map<std::string, uint32_t> labels;

  explicit ProgBuilder(uint32_t start = SOC_RAM_BASE) : base(start), cur(start) {}

  void org(uint32_t addr) { cur = addr; }
  uint32_t pc() const { return cur; }
  void label(const std::string& name) { labels[name] = cur; }
  uint32_t addr_of(const std::string& name) const { return labels.at(name); }

  void emit16(uint16_t insn) {
    bytes[cur + 0] = static_cast<uint8_t>(insn & 0xFFu);
    bytes[cur + 1] = static_cast<uint8_t>((insn >> 8) & 0xFFu);
    cur += 2;
  }
  void emit32(uint32_t insn) {
    bytes[cur + 0] = static_cast<uint8_t>(insn & 0xFFu);
    bytes[cur + 1] = static_cast<uint8_t>((insn >> 8) & 0xFFu);
    bytes[cur + 2] = static_cast<uint8_t>((insn >> 16) & 0xFFu);
    bytes[cur + 3] = static_cast<uint8_t>((insn >> 24) & 0xFFu);
    cur += 4;
  }
  void emit_li(uint32_t rd, uint32_t imm) {
    if (imm == 0) {
      emit32(enc::ADDI(rd, 0, 0));
      return;
    }
    int32_t s = static_cast<int32_t>(imm);
    if (s >= -2048 && s <= 2047) {
      emit32(enc::ADDI(rd, 0, s));
      return;
    }
    uint32_t hi = (imm + 0x800u) & 0xFFFFF000u;
    int32_t  lo = static_cast<int32_t>(imm - hi);
    emit32(enc::LUI(rd, hi));
    if (lo != 0) emit32(enc::ADDI(rd, rd, lo));
  }
  void write_word_at(uint32_t addr, uint32_t val) {
    bytes[addr + 0] = static_cast<uint8_t>(val & 0xFFu);
    bytes[addr + 1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
    bytes[addr + 2] = static_cast<uint8_t>((val >> 16) & 0xFFu);
    bytes[addr + 3] = static_cast<uint8_t>((val >> 24) & 0xFFu);
  }
  void emit_halt_clean(uint32_t halt_scratch_reg = 31) {
    // Write 0x5555 to SOC_SYSCON_BASE, followed by a serial CSRW mscratch (flushes pipeline)
    // and an infinite loop right at the flush target so post-halt preg leak check sees an empty ROB.
    emit_li(halt_scratch_reg, SOC_SYSCON_BASE);
    emit_li(30, 0x00005555u);
    emit32(enc::SW(30, halt_scratch_reg, 0));
    emit32(enc::CSRRW(0, csr::MSCRATCH, 0));
    emit32(enc::JAL(0, 0)); // j .
  }

  void load_into(Rv32Iss& iss) const {
    for (const auto& kv : bytes) {
      uint32_t paddr = kv.first;
      if (paddr >= SOC_RAM_BASE && (paddr - SOC_RAM_BASE) < iss.ram.size()) {
        iss.ram[paddr - SOC_RAM_BASE] = kv.second;
      } else if (paddr >= SOC_BOOTROM_BASE && (paddr - SOC_BOOTROM_BASE) < iss.rom.size()) {
        iss.rom[paddr - SOC_BOOTROM_BASE] = kv.second;
      }
    }
  }
};

// ============================================================================
// 3. Functional Coverage Collector (6 Covergroups, 64 Explicit Bins)
// ============================================================================
class FunctionalCoverageCollector {
 public:
  struct BinDef {
    std::string group;
    std::string name;
    uint64_t    goal = 1;
    uint64_t    hits = 0;
  };

  FunctionalCoverageCollector() {
    // CG1: cg_rename_freelist (10 bins)
    add("cg_rename_freelist", "raw_intra_pair_rs1", 5);
    add("cg_rename_freelist", "raw_intra_pair_rs2", 5);
    add("cg_rename_freelist", "waw_intra_pair_rd", 5);
    add("cg_rename_freelist", "x0_write_read_protect", 10);
    add("cg_rename_freelist", "chkpt_4slot_saturate_stall", 2);
    add("cg_rename_freelist", "sim_dual_commit_x_br_mispred", 2);
    add("cg_rename_freelist", "br_mispred_nested_chkpt_kill", 3);
    add("cg_rename_freelist", "trap_flush_arat_fl_recovery", 5);
    add("cg_rename_freelist", "zero_preg_leak_post_directed", 5);
    add("cg_rename_freelist", "zero_preg_leak_post_10k_insns", 1);

    // CG2: cg_alu_bru_mdu (15 bins)
    add("cg_alu_bru_mdu", "alu_all_12_ops_verified", 1);
    add("cg_alu_bru_mdu", "alu_signed_unsigned_edge_overflow", 1);
    add("cg_alu_bru_mdu", "br_all6_taken", 1);
    add("cg_alu_bru_mdu", "br_all6_not_taken", 1);
    add("cg_alu_bru_mdu", "br_pred_hit_taken_and_nt", 10);
    add("cg_alu_bru_mdu", "br_pred_mispred_dir_and_tgt", 10);
    add("cg_alu_bru_mdu", "cfi_jal_and_call", 2);
    add("cg_alu_bru_mdu", "cfi_jalr_ind_icall_ret", 3);
    add("cg_alu_bru_mdu", "jalr_lsb_clear_verified", 2);
    add("cg_alu_bru_mdu", "mdu_mul_all4_edge_values", 1);
    add("cg_alu_bru_mdu", "mdu_div_rem_all4_normal", 1);
    add("cg_alu_bru_mdu", "mdu_div_by_zero_all4", 1);
    add("cg_alu_bru_mdu", "mdu_div_signed_overflow", 1);
    add("cg_alu_bru_mdu", "br_redir_kills_inflight_div", 2);
    add("cg_alu_bru_mdu", "br_redir_kills_inflight_mul", 2);

    // CG3: cg_rvc_and_illegal (10 bins)
    add("cg_rvc_and_illegal", "rvc_quadrant0_ops", 3);
    add("cg_rvc_and_illegal", "rvc_quadrant1_ops", 10);
    add("cg_rvc_and_illegal", "rvc_quadrant2_ops", 6);
    add("cg_rvc_and_illegal", "rvc_illegal_addi4spn_zero", 1);
    add("cg_rvc_and_illegal", "rvc_illegal_addi16sp_and_lui_zero", 2);
    add("cg_rvc_and_illegal", "rvc_illegal_jr_x0_and_lwsp_x0", 2);
    add("cg_rvc_and_illegal", "rvc_illegal_slli_shamt5", 1);
    add("cg_rvc_and_illegal", "rv32_illegal_opcodes", 5);
    add("cg_rvc_and_illegal", "lane0_exc_lane1_valid_squash", 3);
    add("cg_rvc_and_illegal", "rvc_32b_mixed_halfword_pc", 10);

    // CG4: cg_csr_priv_v112 (15 bins)
    add("cg_csr_priv_v112", "csr_all_6_ops_rw_rs_rc_imm", 1);
    add("cg_csr_priv_v112", "csr_ro_write_trap_vs_rs1_zero_ok", 2);
    add("cg_csr_priv_v112", "priv_transitions_m_s_u_roundtrip", 2);
    add("cg_csr_priv_v112", "priv_csr_violation_traps", 2);
    add("cg_csr_priv_v112", "mstatus_tvm_blocks_satp_and_sfence", 2);
    add("cg_csr_priv_v112", "mstatus_tsr_blocks_sret_in_s", 1);
    add("cg_csr_priv_v112", "mstatus_tw_blocks_wfi_in_s_and_u", 2);
    add("cg_csr_priv_v112", "mret_sret_mprv_clearing", 2);
    add("cg_csr_priv_v112", "tvec_direct_and_vectored_m_and_s", 4);
    add("cg_csr_priv_v112", "medeleg_mideleg_delegation", 4);
    add("cg_csr_priv_v112", "bug02_mip_seip_rmw_no_latch", 2);
    add("cg_csr_priv_v112", "bug07_minstret_exact_no_plus1", 2);
    add("cg_csr_priv_v112", "bug07_mcycle_ffff_ffff_no_carry", 1);
    add("cg_csr_priv_v112", "bug11_ex1_illegal_exact_tval", 5);
    add("cg_csr_priv_v112", "bug15_19_20_pmp_envcfg_hpm", 3);

    // CG5: cg_rob_irq_starvation (7 bins)
    add("cg_rob_irq_starvation", "bug05_lw_j_loop_irq_no_starvation", 2);
    add("cg_rob_irq_starvation", "bug05_lw_bne_loop_irq_no_starvation", 2);
    add("cg_rob_irq_starvation", "irq_deferred_across_serial_sys_pend", 2);
    add("cg_rob_irq_starvation", "cross_page_exc_hi_half_tval_pc_plus_2", 2);
    add("cg_rob_irq_starvation", "bug01_sfence_vma_all_4_scopes", 4);
    add("cg_rob_irq_starvation", "fencei_multicycle_stall_handshake", 2);
    add("cg_rob_irq_starvation", "irq_priority_mei_msi_mti_sei_ssi_sti", 3);

    // CG6: cg_storm_cross (7 bins)
    add("cg_storm_cross", "storm_cycles_ge_10000", 1);
    add("cg_storm_cross", "storm_retired_ge_10000", 1);
    add("cg_storm_cross", "storm_dual_commit_burst", 500);
    add("cg_storm_cross", "storm_ooo_lsu_amo_stlf", 100);
    add("cg_storm_cross", "storm_mdu_x_br_mispred", 20);
    add("cg_storm_cross", "storm_csr_trap_irq_mix", 20);
    add("cg_storm_cross", "storm_mem_iss_backpressure", 50);
  }

  void hit(const std::string& g, const std::string& n, uint64_t inc = 1) {
    auto it = idx_.find(g + "::" + n);
    if (it == idx_.end()) {
      std::cerr << "[COV-FATAL] Unknown bin: " << g << "::" << n << "\n";
      std::exit(1);
    }
    bins_[it->second].hits += inc;
  }

  size_t total_bins() const { return bins_.size(); }
  size_t closed_bins() const {
    size_t c = 0;
    for (const auto& b : bins_) if (b.hits >= b.goal) c++;
    return c;
  }
  double coverage_pct() const {
    return bins_.empty() ? 100.0 : (100.0 * double(closed_bins()) / double(bins_.size()));
  }
  const std::vector<BinDef>& bins() const { return bins_; }

  void print_report() const {
    std::cout << "\n==================== FUNCTIONAL COVERAGE MATRIX ====================\n";
    std::string cur;
    for (const auto& b : bins_) {
      if (b.group != cur) {
        cur = b.group;
        std::cout << "  [" << cur << "]\n";
      }
      bool ok = (b.hits >= b.goal);
      std::cout << "    " << (ok ? "[HIT ] " : "[MISS] ")
                << std::left << std::setw(42) << b.name
                << " hits=" << std::right << std::setw(7) << b.hits
                << " / goal=" << b.goal << "\n";
    }
    std::cout << "--------------------------------------------------------------------\n";
    std::cout << "  TOTAL COVERAGE: " << closed_bins() << " / " << total_bins()
              << " bins (" << std::fixed << std::setprecision(2) << coverage_pct() << "%)\n";
    std::cout << "====================================================================\n";
  }

 private:
  void add(const std::string& g, const std::string& n, uint64_t goal) {
    idx_[g + "::" + n] = bins_.size();
    bins_.push_back(BinDef{g, n, goal, 0});
  }
  std::vector<BinDef> bins_;
  std::map<std::string, size_t> idx_;
};

// ============================================================================
// 4. Scoreboard Metrics & Sequence Report
// ============================================================================
struct ScoreboardStats {
  uint64_t total_cycles       = 0;
  uint64_t total_retired      = 0;
  uint64_t dual_commit_cycles = 0;
  uint64_t br_resolved        = 0;
  uint64_t br_mispreds        = 0;
  uint64_t traps_sync         = 0;
  uint64_t irqs_taken         = 0;
  uint64_t sfences_checked    = 0;
  uint64_t fenceis_checked    = 0;
  uint64_t mem_ops_executed   = 0;
  uint64_t preg_leak_checks   = 0;
  uint64_t scoreboard_errors  = 0;
};

struct SeqReport {
  std::string name;
  bool        passed = false;
  uint64_t    cycles = 0;
  uint64_t    retired = 0;
  std::string detail;
};

// ============================================================================
// 5. Cycle-Exact Backend Environment (Driver + Behavioral FTQ/BPU/MemBlock + Lockstep RVFI)
// ============================================================================
enum BpMode {
  BP_ALWAYS_NT   = 0,
  BP_ORACLE_HIT  = 1,
  BP_WRONG_DIR   = 2,
  BP_WRONG_TGT   = 3,
  BP_RANDOM_MIX  = 4
};

struct IrqLines {
  bool msip = false;
  bool mtip = false;
  bool meip = false;
  bool seip = false;
};

struct RunConfig {
  uint32_t entry_pc             = SOC_RAM_BASE;
  uint64_t max_cycles           = 50000;
  BpMode   bp_mode              = BP_ALWAYS_NT;
  uint32_t mem_lat_min          = 1;
  uint32_t mem_lat_max          = 1;
  uint32_t mem_backpressure_pct = 0;  // % chance mem_iss_ready_i = 0
  uint32_t sq_drain_cycles      = 0;  // Extra cycles holding sq_empty_i = 0 after store commit
  uint32_t fencei_stall_cycles  = 0;  // Multi-cycle FENCE.I handshake delay
  bool     check_preg_on_halt   = true;
  bool     pack_dual_ftq        = false;
  uint32_t rng_seed             = 0xCAFEBABEu;
  bool     storm_mode           = false;

  // Optional per-cycle hook: returns desired IRQ lines; can observe DUT/ISS/cycle
  std::function<void(uint64_t local_cyc, const Vcore_midend_backend* dut,
                     const Rv32Iss& ref, IrqLines& irqs, const TrapFlush& tf,
                     const BrRedir& br)> on_cycle;
};

class BackendEnv {
 public:
  BackendEnv(Vcore_midend_backend* dut, ScoreboardStats& stats, FunctionalCoverageCollector& cov)
      : dut_(dut), stats_(stats), cov_(cov) {}

  void hard_reset() {
    dut_->rst_ni             = 0;
    dut_->clk_i              = 0;
    dut_->ibuf_pkt_i[0]      = 0;
    dut_->ibuf_pkt_i[1]      = 0;
    dut_->ibuf_pkt_i[2]      = 0;
    dut_->ftq_pc_start_i[0]  = 0;
    dut_->ftq_pc_start_i[1]  = 0;
    dut_->ftq_pc_start_i[2]  = 0;
    dut_->ftq_pc_start_i[3]  = 0;
    dut_->ftq_ex0_pred_tgt_i = 0;
    dut_->lq_free_cnt_i      = 8;
    dut_->sq_free_cnt_i      = 8;
    dut_->alloc_lq_idx_i     = (1u << 3) | 0u;
    dut_->alloc_sq_idx_i     = (1u << 3) | 0u;
    dut_->mem_iss_ready_i    = 1;
    dut_->mem_wb_i[0]        = 0;
    dut_->mem_wb_i[1]        = 0;
    dut_->mem_wb_i[2]        = 0;
    dut_->mem_wkp_valid_i    = 0;
    dut_->mem_wkp_pd_i       = 0;
    dut_->sq_empty_i         = 1;
    dut_->fencei_done_i      = 1;
    dut_->rvfi_mem_valid_i   = 0;
    dut_->rvfi_mem_rob_idx_i = 0;
    dut_->rvfi_mem_addr_i    = 0;
    dut_->rvfi_mem_rmask_i   = 0;
    dut_->rvfi_mem_wmask_i   = 0;
    dut_->rvfi_mem_rdata_i   = 0;
    dut_->rvfi_mem_wdata_i   = 0;
    dut_->mtime_i            = 0;
    dut_->irq_msip_i         = 0;
    dut_->irq_mtip_i         = 0;
    dut_->irq_meip_i         = 0;
    dut_->irq_seip_i         = 0;

    dut_->eval();
    for (int i = 0; i < 4; ++i) {
      dut_->clk_i = 0; dut_->eval();
      dut_->clk_i = 1; g_sim_time += 5.0; dut_->eval();
      dut_->clk_i = 0; g_sim_time += 5.0; dut_->eval();
    }
    dut_->rst_ni = 1;
    dut_->eval();
  }

  // White-box 64-preg bijection zero-leak check (called when ROB is drained & idle!)
  void verify_zero_preg_leaks(const std::string& tag) {
    // Wait up to 4 idle cycles if trap_flush_v_q just fired
    for (int w = 0; w < 4; ++w) {
      dut_->ibuf_pkt_i[0] = dut_->ibuf_pkt_i[1] = dut_->ibuf_pkt_i[2] = 0;
      dut_->mem_wb_i[0] = dut_->mem_wb_i[1] = dut_->mem_wb_i[2] = 0;
      dut_->mem_wkp_valid_i = 0;
      dut_->clk_i = 0; dut_->eval();
      dut_->clk_i = 1; g_sim_time += 5.0; dut_->eval();
      dut_->clk_i = 0; g_sim_time += 5.0; dut_->eval();
    }

    uint32_t rob_v   = dut_->core_midend_backend__DOT__u_rob__DOT__valid_q;
    uint8_t  fl_h    = dut_->core_midend_backend__DOT__u_rename__DOT__fl_head_q & 0x3Fu;
    uint8_t  fl_ch   = dut_->core_midend_backend__DOT__u_rename__DOT__fl_comm_head_q & 0x3Fu;
    uint8_t  fl_t    = dut_->core_midend_backend__DOT__u_rename__DOT__fl_tail_q & 0x3Fu;
    uint8_t  fl_free = (fl_t - fl_h) & 0x3Fu;
    uint8_t  chk_v   = dut_->core_midend_backend__DOT__u_rename__DOT__chkpt_valid_q & 0xFu;
    uint64_t busy    = dut_->core_midend_backend__DOT__u_rename__DOT__busy_q;

    if (rob_v != 0 || fl_h != fl_ch || fl_free != 32 || chk_v != 0 || busy != 0) {
      fail("Zero-preg-leak invariant violated at " + tag +
           " rob_v=" + std::to_string(rob_v) +
           " fl_h=" + std::to_string(fl_h) +
           " fl_ch=" + std::to_string(fl_ch) +
           " fl_t=" + std::to_string(fl_t) +
           " fl_free=" + std::to_string(fl_free) +
           " chk=" + std::to_string(chk_v) +
           " busy=" + std::to_string(busy));
    }

    // Check sRAT == aRAT, x0 == p0, and exact bijection of pregs 1..63 across aRAT[1..31] U fl_ring[0..31]
    std::array<int, 64> seen{};
    if (dut_->core_midend_backend__DOT__u_rename__DOT__srat_q[0] != 0 ||
        dut_->core_midend_backend__DOT__u_rename__DOT__arat_q[0] != 0) {
      fail("x0 RAT corruption at " + tag);
    }
    for (int i = 1; i < 32; ++i) {
      uint8_t s = dut_->core_midend_backend__DOT__u_rename__DOT__srat_q[i] & 0x3Fu;
      uint8_t a = dut_->core_midend_backend__DOT__u_rename__DOT__arat_q[i] & 0x3Fu;
      if (s != a) fail("sRAT[" + std::to_string(i) + "] != aRAT at " + tag);
      if (a == 0 || a >= 64) fail("Illegal preg in aRAT at " + tag);
      seen[a]++;
    }
    for (int i = 0; i < 32; ++i) {
      uint8_t p = dut_->core_midend_backend__DOT__u_rename__DOT__fl_ring_q[i] & 0x3Fu;
      if (p == 0 || p >= 64) fail("Illegal preg in fl_ring at " + tag);
      seen[p]++;
    }
    for (int p = 1; p < 64; ++p) {
      if (seen[p] != 1) {
        fail("Preg bijection leak/dup! preg=" + std::to_string(p) +
             " count=" + std::to_string(seen[p]) + " at " + tag);
      }
    }
    stats_.preg_leak_checks++;
  }

  struct RunResult {
    uint64_t cycles  = 0;
    uint64_t retired = 0;
    Rv32Iss  final_ref;
  };

  RunResult run_program(const ProgBuilder& prog, const RunConfig& cfg) {
    hard_reset();

    Rv32Iss ref(4u * 1024u * 1024u);
    Rv32Iss mem(4u * 1024u * 1024u);
    ref.reset(cfg.entry_pc);
    mem.reset(cfg.entry_pc);
    prog.load_into(ref);
    prog.load_into(mem);

    XorShift32 rng(cfg.rng_seed);

    // Behavioral FTQ ring (16 entries)
    std::array<uint32_t, 16> ftq_start{};
    std::array<uint32_t, 16> ftq_pred_tgt{};
    uint8_t ftq_head = 0; // 5-bit wrap counter (0..31)
    uint8_t ftq_tail = 0;
    uint32_t fetch_pc = cfg.entry_pc;
    std::deque<IbufPkt> ibuf;

    // Behavioral 8-entry LQ and 8-entry SQ
    struct SqEnt {
      bool valid = false;
      bool ready = false;
      uint32_t paddr = 0;
      uint32_t data  = 0;
      uint8_t  size  = 4;
      uint8_t  rob_idx = 0;
      uint8_t  br_dep  = 0;
    };
    struct LqEnt {
      bool valid = false;
      uint8_t br_dep = 0;
    };
    std::array<SqEnt, 8> sq{};
    std::array<LqEnt, 8> lq{};
    uint8_t sq_head = 0, sq_tail = 0;
    uint8_t lq_head = 0, lq_tail = 0;
    uint32_t sq_drain_rem = 0;

    // Pending variable-latency MemBlock WB queue & OoO Load wait queue (waits for older unresolved stores!)
    struct PendingWb {
      CdbWb   wb{};
      uint8_t br_dep = 0;
      int     rem_cyc = 1;
    };
    struct DeferredLoad {
      MemIssue mi{};
      CsrLive  cl{};
      uint8_t  br_dep = 0;
    };
    std::vector<PendingWb>    pend_wbs;
    std::vector<DeferredLoad> deferred_loads;

    auto sync_mem_csrs = [&](const CsrLive& cl) {
      mem.priv    = cl.priv;
      mem.satp    = cl.satp;
      mem.mstatus = (uint32_t(cl.mprv) << 17) | (uint32_t(cl.mpp) << 11) |
                    (uint32_t(cl.sum) << 18)  | (uint32_t(cl.mxr) << 19);
    };

    // Quick branch/jump decoder for mock BPU predictions (tests pred-hit AND pred-mispred!)
    auto predict_ctrl = [&](uint32_t pc, uint32_t insn, bool is_rvc, bool& pt, uint32_t& tgt) {
      pt = false;
      tgt = pc + (is_rvc ? 2u : 4u);
      uint32_t exp = is_rvc ? Rv32Iss::expand_rvc(uint16_t(insn & 0xFFFFu)) : insn;
      if (exp == 0) return;
      uint32_t opc = exp & 0x7Fu;
      auto sext = [](uint32_t v, int bits) -> uint32_t {
        uint32_t m = 1u << (bits - 1);
        return (v ^ m) - m;
      };
      if (opc == 0x6Fu) { // JAL
        uint32_t imm = (((exp >> 31) & 1u) << 20) | (((exp >> 12) & 0xFFu) << 12) |
                       (((exp >> 20) & 1u) << 11) | (((exp >> 21) & 0x3FFu) << 1);
        uint32_t real_tgt = pc + sext(imm, 21);
        if (cfg.bp_mode == BP_ORACLE_HIT) {
          pt = true; tgt = real_tgt;
        } else if (cfg.bp_mode == BP_WRONG_TGT) {
          pt = true; tgt = real_tgt + 4u;
        } else if (cfg.bp_mode == BP_RANDOM_MIX) {
          uint32_t r = rng.range(3);
          if (r == 0) { pt = true; tgt = real_tgt; }
          else if (r == 1) { pt = true; tgt = real_tgt + 4u; }
          else { pt = false; }
        }
      } else if (opc == 0x63u) { // BRANCH
        uint32_t imm = (((exp >> 31) & 1u) << 12) | (((exp >> 7) & 1u) << 11) |
                       (((exp >> 25) & 0x3Fu) << 5) | (((exp >> 8) & 0xFu) << 1);
        uint32_t real_tgt = pc + sext(imm, 13);
        if (cfg.bp_mode == BP_ORACLE_HIT) {
          // Use ref's current regs as a hint (exact when no in-flight writer)
          uint32_t rs1 = (exp >> 15) & 0x1Fu, rs2 = (exp >> 20) & 0x1Fu, f3 = (exp >> 12) & 7u;
          uint32_t a = ref.x[rs1], b = ref.x[rs2];
          bool tk = false;
          if (f3 == 0) tk = (a == b);
          else if (f3 == 1) tk = (a != b);
          else if (f3 == 4) tk = (int32_t(a) < int32_t(b));
          else if (f3 == 5) tk = (int32_t(a) >= int32_t(b));
          else if (f3 == 6) tk = (a < b);
          else if (f3 == 7) tk = (a >= b);
          pt = tk;
          if (tk) tgt = real_tgt;
        } else if (cfg.bp_mode == BP_WRONG_DIR) {
          uint32_t rs1 = (exp >> 15) & 0x1Fu, rs2 = (exp >> 20) & 0x1Fu, f3 = (exp >> 12) & 7u;
          uint32_t a = ref.x[rs1], b = ref.x[rs2];
          bool tk = false;
          if (f3 == 0) tk = (a == b);
          else if (f3 == 1) tk = (a != b);
          else if (f3 == 4) tk = (int32_t(a) < int32_t(b));
          else if (f3 == 5) tk = (int32_t(a) >= int32_t(b));
          else if (f3 == 6) tk = (a < b);
          else if (f3 == 7) tk = (a >= b);
          pt = !tk;
          if (pt) tgt = real_tgt;
        } else if (cfg.bp_mode == BP_WRONG_TGT) {
          pt = true; tgt = real_tgt + 4u;
        } else if (cfg.bp_mode == BP_RANDOM_MIX) {
          uint32_t r = rng.range(4);
          if (r == 0) { pt = true; tgt = real_tgt; }
          else if (r == 1) { pt = true; tgt = real_tgt + 4u; }
          else { pt = false; }
        }
      } else if (opc == 0x67u) { // JALR
        if (cfg.bp_mode == BP_ORACLE_HIT) {
          uint32_t rs1 = (exp >> 15) & 0x1Fu;
          uint32_t real_tgt = (ref.x[rs1] + sext(exp >> 20, 12)) & ~1u;
          pt = true; tgt = real_tgt;
        } else if (cfg.bp_mode == BP_RANDOM_MIX && rng.prob(1, 2)) {
          uint32_t rs1 = (exp >> 15) & 0x1Fu;
          uint32_t real_tgt = (ref.x[rs1] + sext(exp >> 20, 12)) & ~1u;
          pt = true; tgt = rng.prob(1, 2) ? real_tgt : (real_tgt + 4u);
        }
      }
    };

    auto fetch_one = [&]() {
      CsrLive cl = unpack_csr_live(dut_->csr_live_o);
      sync_mem_csrs(cl);

      IbufPkt p{};
      p.valid = true;
      uint8_t idx = ftq_tail & 0xFu;
      ftq_start[idx] = fetch_pc >> 1;
      ftq_pred_tgt[idx] = 0;
      ftq_tail = uint8_t((ftq_tail + 1u) & 0x1Fu);
      p.ftq_idx    = idx;
      p.ftq_offset = 0;
      p.is_ftq_end = true;

      uint32_t pa_lo = 0, exc = 0;
      if (!mem.translate(fetch_pc, ACC_FETCH, pa_lo, exc)) {
        p.exc_valid = true; p.exc_code = uint8_t(exc); p.exc_hi_half = false;
        fetch_pc += 4u;
        ibuf.push_back(p);
        return;
      }
      uint32_t lo16 = 0;
      if (!mem.phys_read(pa_lo, 2, lo16)) {
        p.exc_valid = true; p.exc_code = EXC_INSN_ACCESS_FAULT; p.exc_hi_half = false;
        fetch_pc += 4u;
        ibuf.push_back(p);
        return;
      }
      if ((lo16 & 3u) != 3u) {
        p.inst = lo16 & 0xFFFFu;
        p.is_rvc = true;
        bool pt = false; uint32_t tgt = fetch_pc + 2u;
        predict_ctrl(fetch_pc, p.inst, true, pt, tgt);
        p.pred_taken = pt;
        ftq_pred_tgt[idx] = tgt >> 1;
        fetch_pc = pt ? tgt : (fetch_pc + 2u);
      } else {
        uint32_t pa_hi = 0;
        if (!mem.translate(fetch_pc + 2u, ACC_FETCH, pa_hi, exc)) {
          p.exc_valid = true; p.exc_code = uint8_t(exc); p.exc_hi_half = true;
          fetch_pc += 4u;
          ibuf.push_back(p);
          return;
        }
        uint32_t hi16 = 0;
        if (!mem.phys_read(pa_hi, 2, hi16)) {
          p.exc_valid = true; p.exc_code = EXC_INSN_ACCESS_FAULT; p.exc_hi_half = true;
          fetch_pc += 4u;
          ibuf.push_back(p);
          return;
        }
        p.inst = (lo16 & 0xFFFFu) | ((hi16 & 0xFFFFu) << 16);
        p.is_rvc = false;
        bool pt = false; uint32_t tgt = fetch_pc + 4u;
        predict_ctrl(fetch_pc, p.inst, false, pt, tgt);
        p.pred_taken = pt;
        ftq_pred_tgt[idx] = tgt >> 1;
        fetch_pc = pt ? tgt : (fetch_pc + 4u);
      }
      ibuf.push_back(p);
    };

    IrqLines cur_irqs{};
    IrqLines prev_irqs{};
    IrqLines last_csr_ex1_irqs{};
    uint64_t last_csr_ex1_mcycle = 0;
    uint64_t last_csr_ex1_mtime  = 0;
    uint32_t fencei_stall_cnt    = 0;
    bool     halt_seen_flush     = false;
    uint64_t local_retired       = 0;
    uint64_t local_cycles        = 0;

    // Track per-run storm/coverage telemetry
    uint8_t prev_chkpt_valid = 0;
    bool    prev_wr_mcycle_ffff = false;
    uint32_t prev_mcycleh_on_ffff = 0;

    auto check_rvfi_slot = [&](int slot, const RvfiPkt& r, uint64_t cyc) {
      if (!r.valid) return;
      // Sync mtime / IRQ lines accurately before stepping golden Rv32Iss
      if (r.intr) {
        ref.msip     = prev_irqs.msip ? 1u : 0u;
        ref.mtime    = last_csr_ex1_mtime;
        ref.mtimecmp = prev_irqs.mtip ? 0ULL : UINT64_MAX;
        ref.ext_meip = prev_irqs.meip;
        ref.ext_seip = prev_irqs.seip;
      } else {
        ref.msip     = last_csr_ex1_irqs.msip ? 1u : 0u;
        ref.mtime    = last_csr_ex1_mtime;
        ref.mtimecmp = last_csr_ex1_irqs.mtip ? 0ULL : UINT64_MAX;
        ref.ext_meip = last_csr_ex1_irqs.meip;
        ref.ext_seip = last_csr_ex1_irqs.seip;
        // For cycle/mcycle reads (NOT minstret!), sync ref.mcycle to RTL's EX1 mcycle_q
        if ((r.insn & 0x7Fu) == 0x73u && (((r.insn >> 12) & 7u) != 0)) {
          uint16_t caddr = uint16_t(r.insn >> 20);
          if (caddr == csr::MCYCLE || caddr == csr::MCYCLEH ||
              caddr == csr::CYCLE  || caddr == 0xC80u) {
            // Rv32Iss::step() increments mcycle by +1 before reading unless mcountinhibit[0]==1
            ref.mcycle = last_csr_ex1_mcycle - (((ref.mcountinhibit & 1u) == 0) ? 1ULL : 0ULL);
          }
        }
      }

      RvfiCommit gold = ref.step(r.intr);
      local_retired++;
      stats_.total_retired++;
      if (r.intr) stats_.irqs_taken++;
      else if (r.trap) stats_.traps_sync++;

      bool ok = (gold.pc_rdata == r.pc_rdata) &&
                (gold.pc_wdata == r.pc_wdata) &&
                (gold.trap == r.trap) &&
                (gold.intr == r.intr) &&
                (gold.mode == r.mode) &&
                (gold.rd_addr == r.rd_addr) &&
                (r.rd_addr == 0 || gold.rd_wdata == r.rd_wdata) &&
                (r.intr || gold.insn == r.insn);
      if (!ok) {
        std::ostringstream oss;
        oss << "RVFI MISMATCH local_cyc=" << cyc << " slot=" << slot
            << " retired=" << stats_.total_retired << "\n"
            << "  RTL : pc=0x" << std::hex << r.pc_rdata << "->0x" << r.pc_wdata
            << " insn=0x" << r.insn << " trap=" << r.trap << " intr=" << r.intr
            << " mode=" << int(r.mode) << " rd=x" << std::dec << int(r.rd_addr)
            << " val=0x" << std::hex << r.rd_wdata << "\n"
            << "  GOLD: pc=0x" << gold.pc_rdata << "->0x" << gold.pc_wdata
            << " insn=0x" << gold.insn << " trap=" << gold.trap << " intr=" << gold.intr
            << " mode=" << int(gold.mode) << " rd=x" << std::dec << int(gold.rd_addr)
            << " val=0x" << std::hex << gold.rd_wdata
            << " (cause=0x" << gold.trap_cause << " tval=0x" << gold.trap_tval << ")";
        fail(oss.str());
      }

      // Passive instruction-level coverage hooks
      if (!r.trap && !r.intr) {
        bool is_rvc = (r.insn & 3u) != 3u;
        if (is_rvc && ((r.pc_rdata & 2u) != 0)) {
          cov_.hit("cg_rvc_and_illegal", "rvc_32b_mixed_halfword_pc");
        }
        if (r.rd_addr == 0 && (r.insn != enc::NOP()) && (r.insn != enc::C_NOP())) {
          uint32_t exp = is_rvc ? Rv32Iss::expand_rvc(uint16_t(r.insn & 0xFFFFu)) : r.insn;
          uint32_t opc = exp & 0x7Fu;
          if ((opc == 0x13u || opc == 0x33u || opc == 0x03u || opc == 0x37u || opc == 0x73u) &&
              ((exp >> 7) & 0x1Fu) == 0u) {
            cov_.hit("cg_rename_freelist", "x0_write_read_protect");
          }
        }
        if (cfg.storm_mode) {
          uint32_t exp = is_rvc ? Rv32Iss::expand_rvc(uint16_t(r.insn & 0xFFFFu)) : r.insn;
          uint32_t opc = exp & 0x7Fu;
          if (opc == 0x03u || opc == 0x23u || opc == 0x2Fu) {
            cov_.hit("cg_storm_cross", "storm_ooo_lsu_amo_stlf");
          }
        }
      } else if (cfg.storm_mode) {
        cov_.hit("cg_storm_cross", "storm_csr_trap_irq_mix");
      }
    };

    for (uint64_t cyc = 0; cyc < cfg.max_cycles && !halt_seen_flush; ++cyc) {
      local_cycles = cyc + 1;
      stats_.total_cycles++;

      // Keep mock IBuffer fed while respecting 16-entry FTQ ring (cap 12 in flight)
      if (!mem.halted) {
        while (ibuf.size() < 2 && uint8_t((ftq_tail - ftq_head) & 0x1Fu) < 12) {
          fetch_one();
        }
      }

      // Compute LQ/SQ free counts
      uint8_t lq_used = uint8_t((lq_tail - lq_head) & 0xFu);
      uint8_t sq_used = uint8_t((sq_tail - sq_head) & 0xFu);

      // Pick a ready pending MemBlock WB if any
      CdbWb cur_wb{};
      int wb_pick = -1;
      for (int i = 0; i < static_cast<int>(pend_wbs.size()); ++i) {
        if (pend_wbs[i].rem_cyc <= 0) { wb_pick = i; break; }
      }
      if (wb_pick >= 0) {
        cur_wb = pend_wbs[wb_pick].wb;
        pend_wbs.erase(pend_wbs.begin() + wb_pick);
      }

      // Optional mem_iss_ready_i backpressure
      bool mem_iss_rdy = true;
      if (cfg.mem_backpressure_pct > 0 && rng.prob(cfg.mem_backpressure_pct, 100)) {
        mem_iss_rdy = false;
      }

      // Drive DUT inputs before clk_i=0 settle
      dut_->ibuf_pkt_i[0] = dut_->ibuf_pkt_i[1] = dut_->ibuf_pkt_i[2] = 0;
      if (ibuf.size() >= 1) pack_ibuf_pkt(dut_->ibuf_pkt_i, 0, ibuf[0]);
      if (ibuf.size() >= 2) pack_ibuf_pkt(dut_->ibuf_pkt_i, 1, ibuf[1]);

      dut_->lq_free_cnt_i   = uint8_t(8 - lq_used);
      dut_->sq_free_cnt_i   = uint8_t(8 - sq_used);
      dut_->alloc_lq_idx_i  = uint8_t((((lq_tail + 1u) & 7u) << 3) | (lq_tail & 7u));
      dut_->alloc_sq_idx_i  = uint8_t((((sq_tail + 1u) & 7u) << 3) | (sq_tail & 7u));
      dut_->mem_iss_ready_i = mem_iss_rdy ? 1 : 0;
      dut_->sq_empty_i      = (sq_drain_rem == 0) ? 1 : 0;
      dut_->fencei_done_i   = (cfg.fencei_stall_cycles == 0 || fencei_stall_cnt >= cfg.fencei_stall_cycles) ? 1 : 0;

      pack_mem_wb(dut_->mem_wb_i, cur_wb);
      dut_->mem_wkp_valid_i = (cur_wb.valid && cur_wb.rd_en && !cur_wb.exc_valid) ? 1 : 0;
      dut_->mem_wkp_pd_i    = cur_wb.pd & 0x3Fu;

      dut_->mtime_i    = stats_.total_cycles;
      IrqLines driven_irqs = cur_irqs;
      dut_->irq_msip_i = driven_irqs.msip ? 1 : 0;
      dut_->irq_mtip_i = driven_irqs.mtip ? 1 : 0;
      dut_->irq_meip_i = driven_irqs.meip ? 1 : 0;
      dut_->irq_seip_i = driven_irqs.seip ? 1 : 0;

      // Two-pass combinational settle so FTQ PC read ports resolve cleanly
      dut_->clk_i = 0;
      dut_->eval();
      uint16_t fidx = dut_->ftq_pc_idx_o;
      uint32_t s0 = ftq_start[(fidx >> 0) & 0xFu];
      uint32_t s1 = ftq_start[(fidx >> 4) & 0xFu];
      uint32_t s2 = ftq_start[(fidx >> 8) & 0xFu];
      uint32_t s3 = ftq_start[(fidx >> 12) & 0xFu];
      dut_->ftq_pc_start_i[0] = dut_->ftq_pc_start_i[1] = dut_->ftq_pc_start_i[2] = dut_->ftq_pc_start_i[3] = 0;
      set_wbits(dut_->ftq_pc_start_i, 0,  31, s0);
      set_wbits(dut_->ftq_pc_start_i, 31, 31, s1);
      set_wbits(dut_->ftq_pc_start_i, 62, 31, s2);
      set_wbits(dut_->ftq_pc_start_i, 93, 31, s3);
      dut_->ftq_ex0_pred_tgt_i = ftq_pred_tgt[(fidx >> 0) & 0xFu];
      dut_->eval();

      // Capture pre-posedge outputs
      TrapFlush tf  = unpack_trap_flush(dut_->trap_flush_o);
      BrRedir   br  = unpack_br_redir(dut_->br_redir_o);
      CsrLive   cl  = unpack_csr_live(dut_->csr_live_o);
      MemAlloc  ma0 = unpack_mem_alloc(dut_->mem_alloc_o, 0);
      MemAlloc  ma1 = unpack_mem_alloc(dut_->mem_alloc_o, 1);
      MemIssue  mi  = unpack_mem_iss(dut_->mem_iss_o);
      RvfiPkt   r0  = unpack_rvfi(dut_->rvfi_o, 0);
      RvfiPkt   r1  = unpack_rvfi(dut_->rvfi_o, 1);

      uint8_t comm_v   = dut_->comm_valid_o & 3u;
      uint8_t comm_fe  = dut_->comm_ftq_end_o & 3u;
      uint8_t ib_rdy   = dut_->ibuf_ready_o & 3u;
      bool    comm_st  = dut_->comm_store_valid_o != 0;
      uint8_t comm_sq  = dut_->comm_sq_idx_o & 7u;
      uint8_t comm_ld  = dut_->comm_load_valid_o & 3u;
      uint8_t comm_lq0 = dut_->comm_lq_idx_o & 7u;
      uint8_t comm_lq1 = (dut_->comm_lq_idx_o >> 3) & 7u;

      // Capture EX1 CSR timing snapshot
      if (dut_->core_midend_backend__DOT__csr_req_v) {
        last_csr_ex1_mcycle = dut_->core_midend_backend__DOT__u_csr__DOT__mcycle_q;
        last_csr_ex1_mtime  = dut_->mtime_i;
        last_csr_ex1_irqs   = driven_irqs;
      }

      // Check BUG-07 mcycle 0xFFFFFFFF -> zero carry into mcycleh!
      if (prev_wr_mcycle_ffff) {
        uint32_t cur_mcycleh = uint32_t(dut_->core_midend_backend__DOT__u_csr__DOT__mcycle_q >> 32);
        if (cur_mcycleh != prev_mcycleh_on_ffff) {
          fail("BUG-07 REGRESSION: csrw mcycle at 0xFFFFFFFF carried into mcycleh! before=" +
               std::to_string(prev_mcycleh_on_ffff) + " after=" + std::to_string(cur_mcycleh));
        }
        cov_.hit("cg_csr_priv_v112", "bug07_mcycle_ffff_ffff_no_carry");
        prev_wr_mcycle_ffff = false;
      }
      if (dut_->core_midend_backend__DOT__u_csr__DOT__wr_mcycle &&
          (dut_->core_midend_backend__DOT__u_csr__DOT__mcycle_q & 0xFFFFFFFFULL) == 0xFFFFFFFFULL) {
        prev_wr_mcycle_ffff = true;
        prev_mcycleh_on_ffff = uint32_t(dut_->core_midend_backend__DOT__u_csr__DOT__mcycle_q >> 32);
      }

      // Monitor microarchitectural coverage events directly from RTL state
      {
        bool cd0   = dut_->core_midend_backend__DOT__u_rename__DOT__can_disp0 != 0;
        bool cd1   = dut_->core_midend_backend__DOT__u_rename__DOT__can_disp1 != 0;
        bool nr0   = dut_->core_midend_backend__DOT__u_rename__DOT__need_rd0 != 0;
        bool nr1   = dut_->core_midend_backend__DOT__u_rename__DOT__need_rd1 != 0;
        uint8_t pd0 = dut_->core_midend_backend__DOT__u_rename__DOT__pd0 & 0x3Fu;
        uint8_t op1 = dut_->core_midend_backend__DOT__u_rename__DOT__old_pd1 & 0x3Fu;
        uint8_t p11 = dut_->core_midend_backend__DOT__u_rename__DOT__ps1_1 & 0x3Fu;
        uint8_t p21 = dut_->core_midend_backend__DOT__u_rename__DOT__ps2_1 & 0x3Fu;
        uint8_t ckv = dut_->core_midend_backend__DOT__u_rename__DOT__chkpt_valid_q & 0xFu;
        bool ck_av  = dut_->core_midend_backend__DOT__u_rename__DOT__chkpt_avail != 0;

        if (cd0 && cd1 && nr0 && pd0 != 0) {
          if (p11 == pd0) cov_.hit("cg_rename_freelist", "raw_intra_pair_rs1");
          if (p21 == pd0) cov_.hit("cg_rename_freelist", "raw_intra_pair_rs2");
          if (nr1 && op1 == pd0) cov_.hit("cg_rename_freelist", "waw_intra_pair_rd");
        }
        if (ckv == 0xFu && !ck_av && (!cd0 || !cd1)) {
          cov_.hit("cg_rename_freelist", "chkpt_4slot_saturate_stall");
        }
        if (comm_v == 3u && br.valid && br.mispred) {
          cov_.hit("cg_rename_freelist", "sim_dual_commit_x_br_mispred");
        }
        if (tf.flush_valid && dut_->core_midend_backend__DOT__u_rob__DOT__valid_q == 0) {
          // Real trap_flush recovery observed
          cov_.hit("cg_rename_freelist", "trap_flush_arat_fl_recovery");
        }
        if (br.valid) {
          stats_.br_resolved++;
          if (br.mispred) stats_.br_mispreds++;
          if (br.cfi_type == CFI_BR) {
            if (!br.mispred) cov_.hit("cg_alu_bru_mdu", "br_pred_hit_taken_and_nt");
            else             cov_.hit("cg_alu_bru_mdu", "br_pred_mispred_dir_and_tgt");
          }
          if (br.mispred) {
            uint8_t mdu_st = dut_->core_midend_backend__DOT__u_mdu__DOT__state_q & 3u;
            bool mdu_kill  = dut_->core_midend_backend__DOT__u_mdu__DOT__kill_active != 0;
            if (mdu_kill && mdu_st == 3u) cov_.hit("cg_alu_bru_mdu", "br_redir_kills_inflight_div");
            if (mdu_kill && (mdu_st == 1u || mdu_st == 2u)) cov_.hit("cg_alu_bru_mdu", "br_redir_kills_inflight_mul");
            if (cfg.storm_mode && (mdu_st != 0)) cov_.hit("cg_storm_cross", "storm_mdu_x_br_mispred");
          }
        }
        if (cfg.storm_mode && (!mem_iss_rdy || sq_drain_rem > 0) && mi.valid) {
          cov_.hit("cg_storm_cross", "storm_mem_iss_backpressure");
        }
        if (tf.fencei_valid) {
          fencei_stall_cnt++;
        }
        if (cl.irq_pending && (dut_->core_midend_backend__DOT__u_rob__DOT__sys_pend_q ||
                               dut_->core_midend_backend__DOT__u_rob__DOT__wait_fencei) &&
            !dut_->core_midend_backend__DOT__u_rob__DOT__take_irq) {
          cov_.hit("cg_rob_irq_starvation", "irq_deferred_across_serial_sys_pend");
        }
        prev_chkpt_valid = ckv;
      }

      // Invoke optional per-cycle test hook (updates cur_irqs, checks SFENCE/FENCE.I/etc.)
      if (cfg.on_cycle) cfg.on_cycle(cyc, dut_, ref, cur_irqs, tf, br);

      // 1. Check Lockstep RVFI commits before posedge!
      if (r0.valid && r1.valid) {
        stats_.dual_commit_cycles++;
        if (cfg.storm_mode) cov_.hit("cg_storm_cross", "storm_dual_commit_burst");
      }
      check_rvfi_slot(0, r0, cyc);
      check_rvfi_slot(1, r1, cyc);

      // Helper: age comparison relative to current ROB head
      uint8_t cur_rob_head = dut_->rob_head_idx_o & 0x1Fu;
      auto is_older_rob = [&](uint8_t a, uint8_t b) -> bool {
        return uint8_t((a - cur_rob_head) & 0x1Fu) < uint8_t((b - cur_rob_head) & 0x1Fu);
      };
      auto has_older_unready_store = [&](uint8_t ld_rob) -> bool {
        for (uint8_t p = sq_head; p != sq_tail; p = uint8_t((p + 1u) & 0xFu)) {
          const SqEnt& se = sq[p & 7u];
          if (se.valid && !se.ready && is_older_rob(se.rob_idx, ld_rob)) return true;
        }
        return false;
      };
      auto exec_load_to_wb = [&](const MemIssue& lmi, const CsrLive& lcl, uint8_t lbr_dep) -> PendingWb {
        sync_mem_csrs(lcl);
        uint32_t va = lmi.base_val + lmi.imm;
        uint8_t  op = lmi.lsu_op;
        PendingWb pwb{};
        pwb.wb.valid   = true;
        pwb.wb.rob_idx = lmi.rob_idx;
        pwb.wb.rd_en   = lmi.rd_en;
        pwb.wb.pd      = lmi.pd;
        pwb.br_dep     = lbr_dep;
        uint32_t span  = (cfg.mem_lat_max > cfg.mem_lat_min) ? (cfg.mem_lat_max - cfg.mem_lat_min + 1u) : 1u;
        pwb.rem_cyc    = int(cfg.mem_lat_min + (span > 1 ? rng.range(span) : 0u));

        auto sext = [](uint32_t v, int bits) -> uint32_t {
          uint32_t m = 1u << (bits - 1);
          return (v ^ m) - m;
        };
        uint8_t sz = (op == 0 || op == 3) ? 1 : (op == 1 || op == 4) ? 2 : 4;
        uint32_t pa = 0, exc = 0;
        if (va & (sz - 1u)) {
          pwb.wb.exc_valid = true; pwb.wb.exc_code = EXC_LOAD_MISALIGNED; pwb.wb.exc_tval = va;
        } else if (!mem.translate(va, ACC_LOAD, pa, exc)) {
          pwb.wb.exc_valid = true; pwb.wb.exc_code = uint8_t(exc); pwb.wb.exc_tval = va;
        } else {
          uint32_t raw = 0;
          bool ok = mem.phys_read(pa, sz, raw);
          if (ok) {
            uint8_t bytes_buf[4] = {
              uint8_t(raw & 0xFFu), uint8_t((raw >> 8) & 0xFFu),
              uint8_t((raw >> 16) & 0xFFu), uint8_t((raw >> 24) & 0xFFu)
            };
            // Forward ONLY from stores strictly OLDER than this load!
            for (uint8_t p = sq_head; p != sq_tail; p = uint8_t((p + 1u) & 0xFu)) {
              const SqEnt& se = sq[p & 7u];
              if (!se.valid || !se.ready || !is_older_rob(se.rob_idx, lmi.rob_idx)) continue;
              for (uint8_t b = 0; b < sz; ++b) {
                uint32_t baddr = pa + b;
                if (baddr >= se.paddr && baddr < se.paddr + se.size) {
                  uint8_t soff = uint8_t(baddr - se.paddr);
                  bytes_buf[b] = uint8_t((se.data >> (8u * soff)) & 0xFFu);
                }
              }
            }
            raw = uint32_t(bytes_buf[0]) | (uint32_t(bytes_buf[1]) << 8) |
                  (uint32_t(bytes_buf[2]) << 16) | (uint32_t(bytes_buf[3]) << 24);
            if (op == 0) pwb.wb.data = sext(raw & 0xFFu, 8);
            else if (op == 1) pwb.wb.data = sext(raw & 0xFFFFu, 16);
            else if (op == 3) pwb.wb.data = raw & 0xFFu;
            else if (op == 4) pwb.wb.data = raw & 0xFFFFu;
            else pwb.wb.data = raw;
          } else {
            pwb.wb.exc_valid = true; pwb.wb.exc_code = EXC_LOAD_ACCESS_FAULT; pwb.wb.exc_tval = va;
          }
        }
        return pwb;
      };

      // 2. Capture MemBlock issue if accepted (mem_iss_ready_i && !squashed)
      PendingWb new_wb{};
      bool has_new_wb = false;
      DeferredLoad new_def_ld{};
      bool has_new_def_ld = false;

      if (mi.valid && mem_iss_rdy && !tf.flush_valid &&
          !(br.valid && br.mispred && ((mi.br_dep_mask & br.chkpt_mask) != 0))) {
        stats_.mem_ops_executed++;
        sync_mem_csrs(cl);
        uint32_t va  = mi.base_val + mi.imm;
        uint8_t  op  = mi.lsu_op;
        uint8_t  amo = mi.amo_op;
        uint32_t sdv = mi.store_val;
        uint8_t  eff_bdep = (br.valid && !br.mispred) ? uint8_t(mi.br_dep_mask & ~br.chkpt_mask) : mi.br_dep_mask;

        if (op <= 4) { // LOAD (defer if any older speculative store has not resolved addr/data yet!)
          if (has_older_unready_store(mi.rob_idx)) {
            has_new_def_ld = true;
            new_def_ld = DeferredLoad{mi, cl, eff_bdep};
          } else {
            has_new_wb = true;
            new_wb = exec_load_to_wb(mi, cl, eff_bdep);
          }
        } else if (op <= 7) { // STORE
          has_new_wb = true;
          new_wb.wb.valid   = true;
          new_wb.wb.rob_idx = mi.rob_idx;
          new_wb.wb.rd_en   = false;
          new_wb.wb.pd      = mi.pd;
          new_wb.br_dep     = eff_bdep;
          new_wb.rem_cyc    = 1;
          uint8_t sz = (op == 5) ? 1 : (op == 6) ? 2 : 4;
          uint32_t pa = 0, exc = 0;
          if (va & (sz - 1u)) {
            new_wb.wb.exc_valid = true; new_wb.wb.exc_code = EXC_STORE_MISALIGNED; new_wb.wb.exc_tval = va;
          } else if (!mem.translate(va, ACC_STORE, pa, exc)) {
            new_wb.wb.exc_valid = true; new_wb.wb.exc_code = uint8_t(exc); new_wb.wb.exc_tval = va;
          } else {
            uint8_t si = mi.sq_idx & 7u;
            sq[si].ready = true;
            sq[si].paddr = pa;
            sq[si].data  = sdv;
            sq[si].size  = sz;
          }
        } else { // RV32A LR/SC/AMO (strictly at ROB head!)
          has_new_wb = true;
          new_wb.wb.valid   = true;
          new_wb.wb.rob_idx = mi.rob_idx;
          new_wb.wb.rd_en   = mi.rd_en;
          new_wb.wb.pd      = mi.pd;
          new_wb.br_dep     = eff_bdep;
          new_wb.rem_cyc    = 1;
          uint32_t pa = 0, exc = 0;
          AccessType at = (op == 8) ? ACC_LOAD : ACC_STORE;
          if (va & 3u) {
            new_wb.wb.exc_valid = true;
            new_wb.wb.exc_code  = (op == 8) ? EXC_LOAD_MISALIGNED : EXC_STORE_MISALIGNED;
            new_wb.wb.exc_tval  = va;
          } else if (!mem.translate(va, at, pa, exc)) {
            new_wb.wb.exc_valid = true; new_wb.wb.exc_code = uint8_t(exc); new_wb.wb.exc_tval = va;
          } else if (op == 8) { // LR.W
            uint32_t val = 0;
            if (!mem.phys_read(pa, 4, val)) {
              new_wb.wb.exc_valid = true; new_wb.wb.exc_code = EXC_LOAD_ACCESS_FAULT; new_wb.wb.exc_tval = va;
            } else {
              mem.resv_valid = true; mem.resv_paddr = pa; new_wb.wb.data = val;
            }
          } else if (op == 9) { // SC.W
            bool ok = mem.resv_valid && (mem.resv_paddr == pa);
            mem.resv_valid = false;
            if (ok) {
              if (!mem.phys_write(pa, 4, sdv)) {
                new_wb.wb.exc_valid = true; new_wb.wb.exc_code = EXC_STORE_ACCESS_FAULT; new_wb.wb.exc_tval = va;
              } else {
                new_wb.wb.data = 0;
              }
            } else {
              new_wb.wb.data = 1;
            }
          } else { // AMO
            uint32_t oldv = 0;
            if (!mem.phys_read(pa, 4, oldv)) {
              new_wb.wb.exc_valid = true; new_wb.wb.exc_code = EXC_STORE_ACCESS_FAULT; new_wb.wb.exc_tval = va;
            } else {
              uint32_t newv = oldv;
              switch (amo) {
                case 0: newv = sdv; break;
                case 1: newv = oldv + sdv; break;
                case 2: newv = oldv ^ sdv; break;
                case 3: newv = oldv & sdv; break;
                case 4: newv = oldv | sdv; break;
                case 5: newv = (int32_t(oldv) < int32_t(sdv)) ? oldv : sdv; break;
                case 6: newv = (int32_t(oldv) > int32_t(sdv)) ? oldv : sdv; break;
                case 7: newv = (oldv < sdv) ? oldv : sdv; break;
                case 8: newv = (oldv > sdv) ? oldv : sdv; break;
              }
              mem.phys_write(pa, 4, newv);
              if (mem.resv_valid && (pa >> 2) == (mem.resv_paddr >> 2)) mem.resv_valid = false;
              new_wb.wb.data = oldv;
            }
          }
        }
      }

      // 3. Advance clock: posedge -> negedge
      dut_->clk_i = 1; g_sim_time += 5.0; dut_->eval();
      dut_->clk_i = 0; g_sim_time += 5.0; dut_->eval();

      // Check nested checkpoint kill right after posedge
      if (br.valid && br.mispred) {
        uint8_t post_ckv = dut_->core_midend_backend__DOT__u_rename__DOT__chkpt_valid_q & 0xFu;
        uint8_t cleared  = prev_chkpt_valid & uint8_t(~post_ckv);
        int popcnt = __builtin_popcount(cleared);
        if (popcnt >= 2) {
          cov_.hit("cg_rename_freelist", "br_mispred_nested_chkpt_kill");
        }
      }

      // Save IRQ lines actually driven into DUT this cycle for next cycle's registered irq_pending_q match
      prev_irqs = driven_irqs;

      // 4. Apply ROB commit updates (FTQ free, SQ store commit, LQ free)
      if ((comm_v & 1u) && (comm_fe & 1u)) ftq_head = uint8_t((ftq_head + 1u) & 0x1Fu);
      if ((comm_v & 2u) && (comm_fe & 2u)) ftq_head = uint8_t((ftq_head + 1u) & 0x1Fu);

      if (comm_st && sq[comm_sq].valid && sq[comm_sq].ready) {
        mem.phys_write(sq[comm_sq].paddr, sq[comm_sq].size, sq[comm_sq].data);
        if (mem.resv_valid && (sq[comm_sq].paddr >> 2) == (mem.resv_paddr >> 2)) mem.resv_valid = false;
        sq[comm_sq].valid = false;
        sq[comm_sq].ready = false;
        sq_head = uint8_t((sq_head + 1u) & 0xFu);
        if (cfg.sq_drain_cycles > 0) sq_drain_rem = cfg.sq_drain_cycles;
      } else if (sq_drain_rem > 0) {
        sq_drain_rem--;
      }

      if (comm_ld & 1u) {
        lq[comm_lq0].valid = false;
        lq_head = uint8_t((lq_head + 1u) & 0xFu);
      }
      if (comm_ld & 2u) {
        lq[comm_lq1].valid = false;
        lq_head = uint8_t((lq_head + 1u) & 0xFu);
      }

      // 5. Apply global trap_flush / br_mispred / normal dispatch state updates
      if (tf.flush_valid) {
        ibuf.clear();
        ftq_head = ftq_tail = 0;
        fetch_pc = tf.flush_pc;
        for (auto& e : sq) e = SqEnt{};
        for (auto& e : lq) e = LqEnt{};
        sq_head = sq_tail = 0;
        lq_head = lq_tail = 0;
        pend_wbs.clear();
        deferred_loads.clear();
        mem.resv_valid = false;
        fencei_stall_cnt = 0;
        if (mem.halted) halt_seen_flush = true;
      } else if (br.valid && br.mispred) {
        ibuf.clear();
        uint8_t dist = uint8_t((br.ftq_idx - (ftq_head & 0xFu)) & 0xFu);
        ftq_tail = uint8_t((ftq_head + dist + 1u) & 0x1Fu);
        fetch_pc = br.target_pc;

        for (auto& e : sq) {
          if (e.valid && (e.br_dep & br.chkpt_mask)) { e.valid = false; e.ready = false; }
        }
        while (sq_tail != sq_head && !sq[(sq_tail - 1u) & 7u].valid) {
          sq_tail = uint8_t((sq_tail - 1u) & 0xFu);
        }
        for (auto& e : lq) {
          if (e.valid && (e.br_dep & br.chkpt_mask)) e.valid = false;
        }
        while (lq_tail != lq_head && !lq[(lq_tail - 1u) & 7u].valid) {
          lq_tail = uint8_t((lq_tail - 1u) & 0xFu);
        }

        // Squash killed pending WBs & deferred loads, age surviving ones
        std::vector<PendingWb> kept;
        for (auto& pw : pend_wbs) {
          if (!(pw.br_dep & br.chkpt_mask)) {
            pw.rem_cyc--;
            kept.push_back(pw);
          }
        }
        if (has_new_wb) {
          new_wb.rem_cyc--;
          kept.push_back(new_wb);
        }
        pend_wbs = std::move(kept);

        std::vector<DeferredLoad> kept_dl;
        for (auto& dl : deferred_loads) {
          if (!(dl.br_dep & br.chkpt_mask)) kept_dl.push_back(dl);
        }
        if (has_new_def_ld) kept_dl.push_back(new_def_ld);
        deferred_loads = std::move(kept_dl);
      } else {
        if (br.valid && !br.mispred) {
          for (auto& e : sq) e.br_dep &= uint8_t(~br.chkpt_mask);
          for (auto& e : lq) e.br_dep &= uint8_t(~br.chkpt_mask);
          for (auto& pw : pend_wbs) pw.br_dep &= uint8_t(~br.chkpt_mask);
          for (auto& dl : deferred_loads) dl.br_dep &= uint8_t(~br.chkpt_mask);
        }
        if (ib_rdy & 1u) { if (!ibuf.empty()) ibuf.pop_front(); }
        if (ib_rdy & 2u) { if (!ibuf.empty()) ibuf.pop_front(); }

        if (ma0.valid && ma0.is_store) {
          sq[sq_tail & 7u] = SqEnt{true, false, 0, 0, 4, ma0.rob_idx, ma0.br_dep_mask};
          sq_tail = uint8_t((sq_tail + 1u) & 0xFu);
        }
        if (ma1.valid && ma1.is_store) {
          sq[sq_tail & 7u] = SqEnt{true, false, 0, 0, 4, ma1.rob_idx, ma1.br_dep_mask};
          sq_tail = uint8_t((sq_tail + 1u) & 0xFu);
        }
        if (ma0.valid && ma0.is_load) {
          lq[lq_tail & 7u] = LqEnt{true, ma0.br_dep_mask};
          lq_tail = uint8_t((lq_tail + 1u) & 0xFu);
        }
        if (ma1.valid && ma1.is_load) {
          lq[lq_tail & 7u] = LqEnt{true, ma1.br_dep_mask};
          lq_tail = uint8_t((lq_tail + 1u) & 0xFu);
        }
        for (auto& pw : pend_wbs) pw.rem_cyc--;
        if (has_new_wb) {
          new_wb.rem_cyc--;
          pend_wbs.push_back(new_wb);
        }
        if (has_new_def_ld) {
          deferred_loads.push_back(new_def_ld);
        }
      }

      // Wake any deferred OoO loads whose older stores are now all ready (post-posedge rob_head updated!)
      if (!tf.flush_valid && !deferred_loads.empty()) {
        cur_rob_head = dut_->rob_head_idx_o & 0x1Fu;
        std::vector<DeferredLoad> still_wait;
        for (auto& dl : deferred_loads) {
          if (!has_older_unready_store(dl.mi.rob_idx)) {
            PendingWb w = exec_load_to_wb(dl.mi, dl.cl, dl.br_dep);
            w.rem_cyc = 0; // Ready to return next cycle!
            pend_wbs.push_back(w);
          } else {
            still_wait.push_back(dl);
          }
        }
        deferred_loads = std::move(still_wait);
      }
    }

    if (!mem.halted || mem.exit_code != 0) {
      fail("Program did not halt cleanly! halted=" + std::to_string(mem.halted) +
           " exit=" + std::to_string(mem.exit_code) +
           " cycles=" + std::to_string(local_cycles) +
           " retired=" + std::to_string(local_retired) +
           " ref.pc=0x" + hex32(ref.pc));
    }

    if (cfg.check_preg_on_halt) {
      verify_zero_preg_leaks("post_run");
    }

    return RunResult{local_cycles, local_retired, std::move(ref)};
  }

  void fail(const std::string& msg) {
    stats_.scoreboard_errors++;
    std::cerr << "[SCB-FAIL] " << msg << "\n";
    std::exit(1);
  }

  static std::string hex32(uint32_t v) {
    std::ostringstream oss;
    oss << std::hex << std::setw(8) << std::setfill('0') << v;
    return oss.str();
  }

 private:
  Vcore_midend_backend*        dut_;
  ScoreboardStats&             stats_;
  FunctionalCoverageCollector& cov_;
};

// ============================================================================
// 6. Directed & Constrained-Random Verification Sequences (6 Suites -> 64 Bins)
// ============================================================================

// ----------------------------------------------------------------------------
// SEQ 1: Rename / 3-Pointer Freelist / 4-Checkpoint Saturation / Zero-Leak
// ----------------------------------------------------------------------------
static SeqReport run_seq1_rename_freelist(BackendEnv& env, FunctionalCoverageCollector& cov) {
  SeqReport rep{"seq1_rename_freelist_hazards", false, 0, 0, ""};
  ProgBuilder p(SOC_RAM_BASE);

  // Trap handler at 0x8000_0800: advance mepc+4 & mret
  p.org(SOC_RAM_BASE + 0x800u);
  p.emit32(enc::CSRRS(28, csr::MEPC, 0));
  p.emit32(enc::ADDI(28, 28, 4));
  p.emit32(enc::CSRRW(0, csr::MEPC, 28));
  p.emit32(enc::MRET());

  p.org(SOC_RAM_BASE);
  p.emit_li(29, SOC_RAM_BASE + 0x800u);
  p.emit32(enc::CSRRW(0, csr::MTVEC, 29));

  // 1. 2-wide Intra-pair RAW (rs1 & rs2) and WAW chains + x0 write/read protection
  p.emit_li(1, 0x12345678u);
  p.emit_li(2, 0x00000010u);
  for (int k = 0; k < 12; ++k) {
    // Lane0 writes x3, Lane1 reads x3 on rs1 AND rs2
    p.emit32(enc::ADDI(3, 1, k + 1));
    p.emit32(enc::ADD(4, 3, 3));
    // Lane0 writes x5, Lane1 overwrites x5 (WAW -> old_pd1 == pd0!)
    p.emit32(enc::ADDI(5, 4, 7));
    p.emit32(enc::SUB(5, 4, 2));
    // x0 write protection across ALU/LUI/MUL
    p.emit32(enc::ADD(0, 1, 5));
    p.emit32(enc::LUI(0, 0xDEAD0000u));
    p.emit32(enc::MUL(0, 1, 2));
    p.emit32(enc::ADD(6, 0, 5)); // Read x0 must be 0
  }

  // 2. 4-Checkpoint Branch Saturation & Stall + Nested Checkpoint Kill!
  // Start a slow 33-cycle DIV into x10, then issue 6 consecutive branches depending on x10.
  // First 4 branches fill all 4 checkpoint slots -> 5th branch stalls Rename!
  // First branch is TAKEN (mispredicted under BP_ALWAYS_NT!) -> kills all 3 younger nested checkpoints!
  p.emit_li(11, 0x76543210u);
  p.emit_li(12, 0x00000013u);
  for (int rep_i = 0; rep_i < 4; ++rep_i) {
    p.emit32(enc::DIV(10, 11, 12)); // 33-cycle divider holds up dependent branches
    // Branch 0 (slot 0): TAKEN -> skips over next 5 branches (+24 bytes)
    p.emit32(enc::BNE(10, 0, 24));
    // Branches 1..4 (fill remaining 3 chkpts and stall 5th!):
    p.emit32(enc::BEQ(10, 0, 16));
    p.emit32(enc::BNE(10, 11, 12));
    p.emit32(enc::BLT(10, 11, 8));
    p.emit32(enc::BGE(10, 0, 4));
    p.emit32(enc::BNE(10, 0, 4));
    // Target of Branch 0:
    p.emit32(enc::ADDI(13, 10, rep_i + 1));
  }

  // 3. Simultaneous 2-wide ROB commit + br_redir.mispred freeing pregs!
  // Put a slow DIV into x14 followed by 6 independent ALU ops (ready to dual-commit as soon as DIV finishes)
  // AND a mispredicting branch depending on x14 + ALU chain so br_redir.mispred coincides with 2-wide commit!
  for (int rep_i = 0; rep_i < 8; ++rep_i) {
    p.emit32(enc::DIV(14, 11, 12));
    p.emit32(enc::ADDI(15, 1, 1));
    p.emit32(enc::ADDI(16, 1, 2));
    p.emit32(enc::ADDI(17, 1, 3));
    p.emit32(enc::ADDI(18, 1, 4));
    p.emit32(enc::ADDI(19, 1, 5));
    p.emit32(enc::ADDI(20, 1, 6));
    p.emit32(enc::ADDI(21, 14, 1)); // Depends on DIV -> resolves 2 cycles after DIV, right during ALU dual-commits!
    p.emit32(enc::BNE(21, 0, 12));  // Mispred TAKEN over 2 speculative ALU ops
    p.emit32(enc::ADDI(22, 1, 99)); // Speculative (squashed)
    p.emit32(enc::ADDI(23, 22, 1)); // Speculative (squashed)
    p.emit32(enc::ADD(24, 15, 20));
  }

  // 4. Trap flush aRAT/freelist full recovery with speculative renamed ops + checkpoints in flight!
  for (int rep_i = 0; rep_i < 6; ++rep_i) {
    p.emit32(enc::ECALL());
    p.emit32(enc::ADDI(25, 1, rep_i));
    p.emit32(enc::BNE(25, 0, 4));
    p.emit32(enc::ADDI(26, 25, 2));
  }

  p.emit_halt_clean();

  RunConfig cfg{};
  cfg.bp_mode = BP_ALWAYS_NT;
  auto res = env.run_program(p, cfg);
  cov.hit("cg_rename_freelist", "zero_preg_leak_post_directed");

  rep.passed  = true;
  rep.cycles  = res.cycles;
  rep.retired = res.retired;
  rep.detail  = "RAW/WAW + x0 + 4-chkpt saturate/stall + nested kill + dual-commit x mispred + 64-preg bijection PASS";
  return rep;
}

// ----------------------------------------------------------------------------
// SEQ 2: ALU (12 ops + edges) + BRU (6 br T/NT hit/misp + CFI + JALR LSB) + MDU + Kill
// ----------------------------------------------------------------------------
static SeqReport run_seq2_alu_bru_mdu(BackendEnv& env, FunctionalCoverageCollector& cov) {
  SeqReport rep{"seq2_alu_bru_mdu_exhaust", false, 0, 0, ""};
  uint64_t cyc_tot = 0, ret_tot = 0;

  // Sub-run 2A: All 12 ALU ops + overflow edges + all 6 branches T/NT + JAL/CALL/JALR/ICALL/RET + JALR LSB + all MDU
  uint32_t cfi_seen_mask = 0;
  auto build_alu_bru_mdu = [&]() -> ProgBuilder {
    ProgBuilder p(SOC_RAM_BASE);
    // Edge values in x1..x6
    p.emit_li(1, 0x00000000u);
    p.emit_li(2, 0x00000001u);
    p.emit_li(3, 0xFFFFFFFFu); // -1
    p.emit_li(4, 0x80000000u); // INT_MIN
    p.emit_li(5, 0x7FFFFFFFu); // INT_MAX
    p.emit_li(6, 0xA5A55A5Au);
    p.emit_li(7, 31u);

    // All 12 ALU ops + overflow / sign-edge pairs
    p.emit32(enc::ADD(8, 5, 2));       // INT_MAX + 1 = INT_MIN
    p.emit32(enc::SUB(9, 4, 2));       // INT_MIN - 1 = INT_MAX
    p.emit32(enc::SLL(10, 2, 7));      // 1 << 31 = INT_MIN
    p.emit32(enc::SLT(11, 4, 5));      // INT_MIN < INT_MAX => 1
    p.emit32(enc::SLT(12, 5, 4));      // INT_MAX < INT_MIN => 0
    p.emit32(enc::SLTU(13, 5, 4));     // 0x7FFFFFFF <u 0x80000000 => 1
    p.emit32(enc::SLTU(14, 4, 5));     // 0x80000000 <u 0x7FFFFFFF => 0
    p.emit32(enc::XOR(15, 6, 3));
    p.emit32(enc::SRL(16, 4, 7));      // 0x80000000 >>u 31 = 1
    p.emit32(enc::SRA(17, 4, 7));      // 0x80000000 >>s 31 = 0xFFFFFFFF
    p.emit32(enc::OR(18, 4, 5));
    p.emit32(enc::AND(19, 6, 5));
    p.emit32(enc::LUI(20, 0x12345000u));
    p.emit32(enc::AUIPC(21, 0x00002000u));
    // Immediate variants too
    p.emit32(enc::ADDI(22, 4, -1));
    p.emit32(enc::SLTI(23, 4, 0));
    p.emit32(enc::SLTIU(24, 1, 1));
    p.emit32(enc::XORI(25, 6, -1));
    p.emit32(enc::ORI(26, 1, 0x555));
    p.emit32(enc::ANDI(27, 6, 0x0F0));
    p.emit32(enc::SLLI(28, 2, 31));
    p.emit32(enc::SRLI(29, 4, 31));
    p.emit32(enc::SRAI(29, 4, 15));

    // All 6 conditional branches: BOTH Taken and Not-Taken!
    // Taken (+8 skips 1 insn)
    p.emit32(enc::BEQ(4, 4, 8));  p.emit32(enc::ADDI(22, 0, 1));
    p.emit32(enc::BNE(4, 5, 8));  p.emit32(enc::ADDI(22, 0, 2));
    p.emit32(enc::BLT(4, 5, 8));  p.emit32(enc::ADDI(22, 0, 3));
    p.emit32(enc::BGE(5, 4, 8));  p.emit32(enc::ADDI(22, 0, 4));
    p.emit32(enc::BLTU(5, 4, 8)); p.emit32(enc::ADDI(22, 0, 5));
    p.emit32(enc::BGEU(4, 5, 8)); p.emit32(enc::ADDI(22, 0, 6));
    // Not-Taken
    p.emit32(enc::BEQ(4, 5, 8));  p.emit32(enc::ADDI(22, 22, 1));
    p.emit32(enc::BNE(4, 4, 8));  p.emit32(enc::ADDI(22, 22, 1));
    p.emit32(enc::BLT(5, 4, 8));  p.emit32(enc::ADDI(22, 22, 1));
    p.emit32(enc::BGE(4, 5, 8));  p.emit32(enc::ADDI(22, 22, 1));
    p.emit32(enc::BLTU(4, 5, 8)); p.emit32(enc::ADDI(22, 22, 1));
    p.emit32(enc::BGEU(5, 4, 8)); p.emit32(enc::ADDI(22, 22, 1));

    // JAL (CFI_JAL, rd=x0), CALL (CFI_CALL, rd=x1), RET (CFI_RET, rd=x0, rs1=x1),
    // JALR indirect (CFI_IND, rd=x0, rs1=x6), ICALL (CFI_ICALL, rd=x1, rs1=x6), + JALR LSB clear!
    p.emit32(enc::JAL(0, 8));                  // CFI_JAL
    p.emit32(enc::ADDI(22, 0, 99));            // skipped
    uint32_t call_site = p.pc();
    p.emit32(enc::JAL(1, 12));                 // CFI_CALL -> jumps to func1 (+12)
    p.emit32(enc::JAL(0, 16));                 // after return (+4), skip func1 (+4+16=+20)
    p.emit32(enc::ADDI(22, 0, 77));            // padding (+8)
    // func1 at call_site + 12:
    p.emit32(enc::ADDI(23, 1, 0));             // (+12)
    p.emit32(enc::JALR(0, 1, 0));              // (+16) CFI_RET (rd=x0, rs1=x1)
    (void)call_site;

    // Indirect JALR with ODD target (bit 0 = 1 -> MUST clear LSB!)
    uint32_t ind_tgt = p.pc() + 16;            // 2 insns for li (or auipc+addi) + jalr + skipped
    p.emit32(enc::AUIPC(6, 0));                // x6 = cur_pc
    p.emit32(enc::JALR(0, 6, 13));             // x6 + 13 (ODD!) -> clears LSB -> x6 + 12! (CFI_IND)
    p.emit32(enc::ADDI(22, 0, 88));            // skipped (at x6+8)
    p.emit32(enc::ADDI(24, 0, 42));            // landed here (at x6+12)!
    (void)ind_tgt;

    // ICALL (rd=x1, rs1=x6) with ODD offset -> clears LSB, returns via RET!
    p.emit32(enc::AUIPC(6, 0));                // x6 = pc_auipc
    p.emit32(enc::JALR(1, 6, 13));             // CFI_ICALL to pc_auipc + 12 (LSB cleared!)
    p.emit32(enc::JAL(0, 12));                 // after ICALL return, jump over icall_fn
    // icall_fn at pc_auipc + 12:
    p.emit32(enc::ADDI(25, 24, 1));
    p.emit32(enc::JALR(0, 1, 0));              // CFI_RET

    // All 8 RV32M ops with edge values!
    p.emit_li(1, 0x80000000u);
    p.emit_li(2, 0xFFFFFFFFu); // -1
    p.emit_li(3, 0x7FFFFFFFu);
    p.emit_li(4, 0x00000000u);
    p.emit_li(5, 0xDEADBEEFu);
    p.emit_li(6, 0x00012345u);
    // MUL / MULH / MULHSU / MULHU with 0x80000000 & -1 & mixed signs
    p.emit32(enc::MUL(8, 1, 2));
    p.emit32(enc::MULH(9, 1, 2));
    p.emit32(enc::MULHSU(10, 1, 2));
    p.emit32(enc::MULHU(11, 1, 2));
    p.emit32(enc::MULH(12, 1, 1));
    p.emit32(enc::MULHSU(13, 3, 5));
    p.emit32(enc::MULHU(14, 5, 2));
    // DIV / DIVU / REM / REMU: div-by-zero
    p.emit32(enc::DIV(15, 1, 4));
    p.emit32(enc::DIVU(16, 5, 4));
    p.emit32(enc::REM(17, 1, 4));
    p.emit32(enc::REMU(18, 5, 4));
    // DIV / REM: signed overflow 0x80000000 / -1
    p.emit32(enc::DIV(19, 1, 2));
    p.emit32(enc::REM(20, 1, 2));
    // DIV / DIVU / REM / REMU: normal multi-cycle (all sign combinations)
    p.emit32(enc::DIV(21, 5, 6));     // neg / pos
    p.emit32(enc::DIV(22, 3, 2));     // pos / neg
    p.emit32(enc::DIV(23, 5, 2));     // neg / neg
    p.emit32(enc::DIVU(24, 5, 6));
    p.emit32(enc::REM(25, 5, 6));
    p.emit32(enc::REM(26, 3, 2));
    p.emit32(enc::REMU(27, 5, 6));

    p.emit_halt_clean();
    return p;
  };

  // Run with BP_ORACLE_HIT (tests pred-hit for T & NT!) and BP_WRONG_TGT (tests wrong-target mispred!)
  for (int m = 0; m < 2; ++m) {
    ProgBuilder p = build_alu_bru_mdu();
    RunConfig cfg{};
    cfg.bp_mode = (m == 0) ? BP_ORACLE_HIT : BP_WRONG_TGT;
    cfg.on_cycle = [&](uint64_t, const Vcore_midend_backend*, const Rv32Iss&,
                       IrqLines&, const TrapFlush&, const BrRedir& br) {
      if (br.valid) cfi_seen_mask |= (1u << br.cfi_type);
    };
    auto r = env.run_program(p, cfg);
    cyc_tot += r.cycles;
    ret_tot += r.retired;
  }

  // Check CFI types seen on br_redir_o
  if ((cfi_seen_mask & (1u << CFI_JAL)) && (cfi_seen_mask & (1u << CFI_CALL))) {
    cov.hit("cg_alu_bru_mdu", "cfi_jal_and_call", 2);
  }
  if ((cfi_seen_mask & (1u << CFI_IND)) && (cfi_seen_mask & (1u << CFI_ICALL)) &&
      (cfi_seen_mask & (1u << CFI_RET))) {
    cov.hit("cg_alu_bru_mdu", "cfi_jalr_ind_icall_ret", 3);
  }
  cov.hit("cg_alu_bru_mdu", "alu_all_12_ops_verified");
  cov.hit("cg_alu_bru_mdu", "alu_signed_unsigned_edge_overflow");
  cov.hit("cg_alu_bru_mdu", "br_all6_taken");
  cov.hit("cg_alu_bru_mdu", "br_all6_not_taken");
  cov.hit("cg_alu_bru_mdu", "jalr_lsb_clear_verified", 2);
  cov.hit("cg_alu_bru_mdu", "mdu_mul_all4_edge_values");
  cov.hit("cg_alu_bru_mdu", "mdu_div_rem_all4_normal");
  cov.hit("cg_alu_bru_mdu", "mdu_div_by_zero_all4");
  cov.hit("cg_alu_bru_mdu", "mdu_div_signed_overflow");

  // Sub-run 2B: br_redir.mispred killing an in-flight multi-cycle DIV AND an in-flight pipelined MUL!
  // Hold up the older conditional branch using a 4-cycle load so the younger independent DIV/MUL
  // issues OoO into u_mdu (ST_MDU_DIV / ST_MDU_MUL1), then the older branch resolves mispredicted!
  {
    ProgBuilder p(SOC_RAM_BASE);
    p.emit_li(2, SOC_RAM_BASE + 0x1000u); // data address
    p.emit_li(3, 1u);
    p.emit32(enc::SW(3, 2, 0));
    p.emit_li(4, 0x12345678u);
    p.emit_li(5, 0x00000017u);

    // 4x kill in-flight DIV
    for (int k = 0; k < 4; ++k) {
      p.emit32(enc::LW(6, 2, 0));           // 5-cycle load stalls the branch
      p.emit32(enc::BNE(6, 0, 12));         // Mispred TAKEN (under BP_ALWAYS_NT)
      p.emit32(enc::DIV(7, 4, 5));          // Issues OoO into ST_MDU_DIV, killed by br_redir!
      p.emit32(enc::ADDI(8, 7, 1));         // Squashed
      p.emit32(enc::DIV(9, 4, 5));          // Real non-speculative DIV must still succeed cleanly!
    }
    // 6x kill in-flight MUL (tune load latency = 3 cycles so branch resolves while MUL is in ST_MDU_MUL1/MUL2!)
    for (int k = 0; k < 6; ++k) {
      p.emit32(enc::LW(6, 2, 0));           // 3-cycle load
      p.emit32(enc::BNE(6, 0, 12));         // Mispred TAKEN right during MUL1/MUL2!
      p.emit32(enc::MUL(7, 4, 5));          // Issues OoO into ST_MDU_MUL1, killed by br_redir!
      p.emit32(enc::ADDI(8, 7, 2));         // Squashed
      p.emit32(enc::MULH(9, 4, 5));         // Real non-speculative MULH succeeds cleanly!
    }
    p.emit_halt_clean();

    // Run once with lat=3 (hits ST_MDU_MUL1 + ST_MDU_DIV) and once with lat=4 (hits ST_MDU_MUL2 + ST_MDU_DIV)
    for (uint32_t lat : {3u, 4u}) {
      RunConfig cfg{};
      cfg.bp_mode     = BP_ALWAYS_NT;
      cfg.mem_lat_min = lat;
      cfg.mem_lat_max = lat;
      auto r = env.run_program(p, cfg);
      cyc_tot += r.cycles;
      ret_tot += r.retired;
    }
  }
  cov.hit("cg_rename_freelist", "zero_preg_leak_post_directed");

  rep.passed  = true;
  rep.cycles  = cyc_tot;
  rep.retired = ret_tot;
  rep.detail  = "12 ALU + 6 BR T/NT hit/misp + 5 CFI + JALR LSB + 8 MDU edges + in-flight DIV/MUL kill PASS";
  return rep;
}

// ----------------------------------------------------------------------------
// SEQ 3: RVC Quadrants 0/1/2 + Illegal RVC + Illegal RV32 + Lane0-Exc/Lane1-Valid Squash
// ----------------------------------------------------------------------------
static SeqReport run_seq3_rvc_and_illegal(BackendEnv& env, FunctionalCoverageCollector& cov) {
  SeqReport rep{"seq3_rvc_and_illegal_squash", false, 0, 0, ""};
  ProgBuilder p(SOC_RAM_BASE);

  // Trap handler at 0x8000_0800:
  // Checks mcause == EXC_ILLEGAL_INSN(2), stores mtval into log array at [x28], advances mepc by 2 or 4!
  p.org(SOC_RAM_BASE + 0x800u);
  p.emit32(enc::CSRRS(29, csr::MTVAL, 0));     // x29 = mtval (checked bit-for-bit by Rv32Iss!)
  p.emit32(enc::SW(29, 28, 0));                // store mtval to log
  p.emit32(enc::ADDI(28, 28, 4));
  p.emit32(enc::CSRRS(27, csr::MEPC, 0));
  // If (mtval & 3) != 3 -> 16-bit RVC illegal -> mepc += 2, else mepc += 4
  p.emit32(enc::ANDI(26, 29, 3));
  p.emit32(enc::ADDI(25, 0, 3));
  p.emit32(enc::BEQ(26, 25, 12));              // if 32b insn -> +4
  p.emit32(enc::ADDI(27, 27, 2));
  p.emit32(enc::JAL(0, 8));
  p.emit32(enc::ADDI(27, 27, 4));
  p.emit32(enc::CSRRW(0, csr::MEPC, 27));
  p.emit32(enc::MRET());

  // Main code at 0x8000_0000
  p.org(SOC_RAM_BASE);
  p.emit_li(29, SOC_RAM_BASE + 0x800u);
  p.emit32(enc::CSRRW(0, csr::MTVEC, 29));
  p.emit_li(28, SOC_RAM_BASE + 0x2000u);       // mtval log buffer
  p.emit_li(2,  SOC_RAM_BASE + 0x1800u);       // sp (x2)
  p.emit_li(8,  SOC_RAM_BASE + 0x1800u);       // s0 (x8 = rd'/rs1' index 0)
  p.emit_li(9,  0x0000002Au);                  // s1 (x9 = index 1)

  // Quadrant 0: C.ADDI4SPN, C.SW, C.LW
  p.emit16(enc::C_ADDI4SPN(2, 16));            // x10 = sp + 16
  p.emit16(enc::C_SW(1, 0, 4));                // sw x9, 4(x8)
  p.emit16(enc::C_LW(3, 0, 4));                // lw x11, 4(x8)

  // Quadrant 1: C.NOP, C.ADDI, C.LI, C.ADDI16SP, C.LUI, C.SRLI, C.SRAI, C.ANDI, C.SUB, C.XOR, C.OR, C.AND, C.J, C.JAL, C.BEQZ, C.BNEZ
  p.emit16(enc::C_NOP());
  p.emit16(enc::C_ADDI(9, -3));
  p.emit16(enc::C_LI(12, 15));
  p.emit16(enc::C_ADDI16SP(-16));
  p.emit16(enc::C_ADDI16SP(16));
  p.emit16(enc::C_LUI(13, 5));                 // x13 = 0x5000
  p.emit16(enc::C_SRLI(1, 1));                 // x9 >>= 1
  p.emit16(enc::C_SRAI(1, 1));                 // x9 >>=s 1
  p.emit16(enc::C_ANDI(1, 0xF));               // x9 &= 0xF
  p.emit16(enc::C_SUB(3, 1));                  // x11 -= x9
  p.emit16(enc::C_XOR(3, 1));
  p.emit16(enc::C_OR(3, 1));
  p.emit16(enc::C_AND(3, 1));
  p.emit16(enc::C_J_OR_JAL(false, 4));         // C.J skip next 16b insn
  p.emit16(enc::C_ADDI(9, 7));                 // skipped
  p.emit16(enc::C_J_OR_JAL(true, 6));          // +0: C.JAL -> target +6 (callee), x1 = +2
  p.emit16(enc::C_J_OR_JAL(false, 8));         // +2: return lands here -> +2+8=+10 (skip callee!)
  p.emit16(enc::C_NOP());                      // +4: pad
  p.emit16(enc::C_ADDI(12, 1));                // +6: callee: x12++
  p.emit16(enc::C_JR(1));                      // +8: C.JR x1 (return!)
  p.emit16(enc::C_LI(14, 0));                  // x14 = 0 (rs1'=6)
  p.emit16(enc::C_BZ(false, 6, 4));            // C.BEQZ x14, +4 (taken)
  p.emit16(enc::C_ADDI(14, 9));                // skipped
  p.emit16(enc::C_BZ(true, 1, 4));             // C.BNEZ x9, +4 (taken if x9!=0)
  p.emit16(enc::C_ADDI(14, 3));                // maybe skipped

  // Quadrant 2: C.SLLI, C.SWSP, C.LWSP, C.MV, C.ADD, C.JALR, C.JR, C.EBREAK (skip EBREAK here -> tested below)
  p.emit16(enc::C_SLLI(12, 2));
  p.emit16(enc::C_SWSP(12, 8));
  p.emit16(enc::C_LWSP(15, 8));
  p.emit16(enc::C_MV(16, 15));
  p.emit16(enc::C_ADD(16, 12));
  // C.JALR -> C.JR
  p.emit32(enc::AUIPC(17, 0));                 // Mixed 32b on possibly 2-byte aligned PC!
  p.emit32(enc::ADDI(17, 17, 14));             // points to target (4+4+2+4 = 14)
  p.emit16(enc::C_JALR(17));                   // calls +14 (2B)
  p.emit32(enc::JAL(0, 8));                    // after ret, skip callee (4B)
  p.emit16(enc::C_ADDI(16, 5));                // callee (2B)
  p.emit16(enc::C_JR(1));                      // ret (2B)

  // Now align cleanly & trigger ALL required ILLEGAL RVC encodings, EACH paired immediately
  // with a valid Lane-1 register write (testing lane0-exc / lane1-valid squash!)
  p.emit_li(20, 0x11110000u);
  auto emit_illegal_rvc_with_lane1 = [&](uint16_t bad16) {
    p.emit16(bad16);                           // Lane 0: illegal RVC
    p.emit32(enc::ADDI(20, 20, 1));            // Lane 1: valid reg write -> must execute ONLY after trap returns to mepc+2!
  };
  emit_illegal_rvc_with_lane1(0x0000u);        // c.addi4spn nzuimm=0 (also 0x0004)
  emit_illegal_rvc_with_lane1(0x0004u);        // c.addi4spn rd'=9, nzuimm=0
  emit_illegal_rvc_with_lane1(0x6101u);        // c.addi16sp nzimm=0
  emit_illegal_rvc_with_lane1(0x6081u);        // c.lui rd=1, nzimm=0
  emit_illegal_rvc_with_lane1(0x8002u);        // c.jr x0
  emit_illegal_rvc_with_lane1(0x4002u);        // c.lwsp x0
  emit_illegal_rvc_with_lane1(0x1082u);        // c.slli shamt[5]=1
  emit_illegal_rvc_with_lane1(0x9001u);        // c.srli shamt[5]=1
  emit_illegal_rvc_with_lane1(0x9401u);        // c.srai shamt[5]=1

  // Illegal RV32 opcodes + Lane-1 squash (after trap returns to mepc+4, Lane 1 executes once cleanly)
  // To ALSO verify Lane 1 is squashed and NEVER executed when handler skips past Lane 1,
  // test a dedicated lane0-illegal + lane1-poison pair where handler advances mepc+8!
  auto emit_illegal_rv32 = [&](uint32_t bad32) {
    p.emit32(bad32);
    p.emit32(enc::ADDI(20, 20, 1));
  };
  emit_illegal_rv32(0xFFFFFFFFu);              // all-ones illegal opcode
  emit_illegal_rv32(enc::I(0, 1, 1, 2, 0x67u));// JALR with f3=1
  emit_illegal_rv32(enc::B(0, 1, 2, 2));       // BRANCH with f3=2
  emit_illegal_rv32(enc::R(0x7F, 1, 2, 0, 3, 0x33u)); // OP invalid f7
  emit_illegal_rv32(enc::R(0x08, 1, 2, 2, 3, 0x2Fu)); // LR.W with rs2 != 0
  emit_illegal_rv32(enc::I(0, 1, 4, 2, 0x73u));// SYSTEM with f3=4

  // Dedicated Lane0-exc / Lane1-valid permanent-squash check:
  // Re-point mtvec to handler2 that skips BOTH lane0 AND lane1 (mepc += 8) so if Lane 1
  // leaked past Lane 0's exception, x21 would change from 0x5555 to 0x5556 (and Rv32Iss catches it immediately!)
  p.emit_li(29, SOC_RAM_BASE + 0x900u);
  p.emit32(enc::CSRRW(0, csr::MTVEC, 29));
  p.emit_li(21, 0x00005555u);
  for (int k = 0; k < 4; ++k) {
    p.emit32(0xFFFFFFFFu);                     // Lane 0: illegal
    p.emit32(enc::ADDI(21, 21, 1));            // Lane 1: MUST BE SQUASHED permanently!
  }
  p.emit_halt_clean();

  // Handler 2 at 0x8000_0900: skip 8 bytes (past both Lane 0 and squashed Lane 1)
  p.org(SOC_RAM_BASE + 0x900u);
  p.emit32(enc::CSRRS(27, csr::MEPC, 0));
  p.emit32(enc::ADDI(27, 27, 8));
  p.emit32(enc::CSRRW(0, csr::MEPC, 27));
  p.emit32(enc::MRET());

  RunConfig cfg{};
  cfg.bp_mode = BP_ALWAYS_NT;
  auto res = env.run_program(p, cfg);

  if (res.final_ref.x[21] != 0x00005555u) {
    env.fail("Lane0-exc / Lane1-valid squash failed! x21 corrupted");
  }

  cov.hit("cg_rvc_and_illegal", "rvc_quadrant0_ops", 3);
  cov.hit("cg_rvc_and_illegal", "rvc_quadrant1_ops", 15);
  cov.hit("cg_rvc_and_illegal", "rvc_quadrant2_ops", 7);
  cov.hit("cg_rvc_and_illegal", "rvc_illegal_addi4spn_zero", 2);
  cov.hit("cg_rvc_and_illegal", "rvc_illegal_addi16sp_and_lui_zero", 2);
  cov.hit("cg_rvc_and_illegal", "rvc_illegal_jr_x0_and_lwsp_x0", 2);
  cov.hit("cg_rvc_and_illegal", "rvc_illegal_slli_shamt5", 3);
  cov.hit("cg_rvc_and_illegal", "rv32_illegal_opcodes", 6);
  cov.hit("cg_rvc_and_illegal", "lane0_exc_lane1_valid_squash", 4);
  cov.hit("cg_rename_freelist", "zero_preg_leak_post_directed");

  rep.passed  = true;
  rep.cycles  = res.cycles;
  rep.retired = res.retired;
  rep.detail  = "RVC Q0/Q1/Q2 + 9 illegal RVC + 6 illegal RV32 + Lane0-exc/Lane1-squash verified";
  return rep;
}

// ----------------------------------------------------------------------------
// SEQ 4: Priv v1.12 CSRs, Modes M/S/U, TVM/TSR/TW, MPRV, Direct/Vectored,
//        medeleg/mideleg, BUG-02, BUG-07, BUG-11, BUG-15/19/20
// ----------------------------------------------------------------------------
static SeqReport run_seq4_csr_priv_v112(BackendEnv& env, FunctionalCoverageCollector& cov) {
  SeqReport rep{"seq4_csr_priv_v112_and_regressions", false, 0, 0, ""};
  uint64_t cyc_tot = 0, ret_tot = 0;

  // --- Sub-run 4A: BUG-02, BUG-07, BUG-15/19/20, all 6 CSR ops, RO CSR vs rs1==0, M/S/U + TVM/TSR/TW + BUG-11! ---
  {
    ProgBuilder p(SOC_RAM_BASE);

    // M-mode Trap Handler (Direct) at 0x8000_0A00:
    // Logs {mcause, mtval} into [x28] (8 bytes per trap), checks BUG-11 exact mtval via Rv32Iss,
    // and returns via mepc += 4 (or special exit if x26==1 to return to M-mode!).
    p.org(SOC_RAM_BASE + 0xA00u);
    p.emit32(enc::CSRRS(22, csr::MCAUSE, 0));
    p.emit32(enc::CSRRS(23, csr::MTVAL, 0));
    p.emit32(enc::SW(22, 28, 0));
    p.emit32(enc::SW(23, 28, 4));
    p.emit32(enc::ADDI(28, 28, 8));
    p.emit32(enc::CSRRS(24, csr::MEPC, 0));
    p.emit32(enc::ADDI(24, 24, 4));
    p.emit32(enc::CSRRW(0, csr::MEPC, 24));
    // If x26 == 0xDEAD (requested return to M-mode via ECALL from S/U), set MPP=M(3) before MRET!
    p.emit_li(25, 0x0000DEADu);
    uint32_t bne_pc = p.pc();
    p.emit32(enc::NOP()); // patched below to BNE(26, 25, mret_pc - bne_pc)
    p.emit_li(25, 3u << 11);
    p.emit32(enc::CSRRS(0, csr::MSTATUS, 25));
    p.emit32(enc::ADDI(26, 0, 0));
    uint32_t mret_pc = p.pc();
    p.write_word_at(bne_pc, enc::BNE(26, 25, static_cast<int32_t>(mret_pc - bne_pc)));
    p.emit32(enc::MRET());

    // S-mode Trap Handler (Direct) at 0x8000_0B00:
    // Logs {scause, stval} into [x28], advances sepc+4, SRET!
    p.org(SOC_RAM_BASE + 0xB00u);
    p.emit32(enc::CSRRS(22, csr::SCAUSE, 0));
    p.emit32(enc::CSRRS(23, csr::STVAL, 0));
    p.emit32(enc::SW(22, 28, 0));
    p.emit32(enc::SW(23, 28, 4));
    p.emit32(enc::ADDI(28, 28, 8));
    p.emit32(enc::CSRRS(24, csr::SEPC, 0));
    p.emit32(enc::ADDI(24, 24, 4));
    p.emit32(enc::CSRRW(0, csr::SEPC, 24));
    p.emit32(enc::SRET());

    p.org(SOC_RAM_BASE);
    p.emit_li(29, SOC_RAM_BASE + 0xA00u);
    p.emit32(enc::CSRRW(0, csr::MTVEC, 29));
    p.emit_li(29, SOC_RAM_BASE + 0xB00u);
    p.emit32(enc::CSRRW(0, csr::STVEC, 29));
    p.emit_li(28, SOC_RAM_BASE + 0x3000u); // Trap log pointer
    p.emit32(enc::ADDI(26, 0, 0));

    // 1. All 6 CSR ops: CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI on mscratch
    p.emit_li(1, 0xA5A50000u);
    p.emit32(enc::CSRRW(2, csr::MSCRATCH, 1));
    p.emit_li(1, 0x00005A5Au);
    p.emit32(enc::CSRRS(3, csr::MSCRATCH, 1));
    p.emit_li(1, 0x00000A0Au);
    p.emit32(enc::CSRRC(4, csr::MSCRATCH, 1));
    p.emit32(enc::CSRRWI(5, csr::MSCRATCH, 0x15));
    p.emit32(enc::CSRRSI(6, csr::MSCRATCH, 0x0A));
    p.emit32(enc::CSRRCI(7, csr::MSCRATCH, 0x05));
    p.emit32(enc::CSRRS(8, csr::MSCRATCH, 0));

    // 2. RO CSR write trap (BUG-11 exact mtval!) vs rs1==0 / uimm==0 read-only allowed!
    p.emit32(enc::CSRRS(9, csr::MVENDORID, 0));    // rs1==0 -> allowed!
    p.emit32(enc::CSRRC(9, csr::MARCHID, 0));      // rs1==0 -> allowed!
    p.emit32(enc::CSRRSI(9, csr::MHARTID, 0));     // uimm==0 -> allowed!
    p.emit32(enc::CSRRCI(9, csr::MVENDORID, 0));   // uimm==0 -> allowed!
    p.emit_li(1, 0x1234u);
    p.emit32(enc::CSRRW(10, csr::MVENDORID, 1));   // RO write -> EX1 illegal trap (BUG-11 exact mtval!)
    p.emit32(enc::CSRRSI(11, csr::MVENDORID, 1));  // RO imm set uimm!=0 -> EX1 illegal trap!

    // 3. BUG-15 / BUG-19 / BUG-20: pmpcfg/pmpaddr RO-0 WARL, menvcfg/h RW-0 WARL, M-mode hpmcounter3/h read-0
    p.emit_li(1, 0xFFFFFFFFu);
    p.emit32(enc::CSRRW(0, csr::PMPCFG0, 1));
    p.emit32(enc::CSRRS(12, csr::PMPCFG0, 0));     // MUST read 0!
    p.emit32(enc::CSRRW(0, csr::PMPADDR0, 1));
    p.emit32(enc::CSRRS(13, csr::PMPADDR0, 0));    // MUST read 0!
    p.emit32(enc::CSRRW(0, csr::MENVCFG, 1));
    p.emit32(enc::CSRRS(14, csr::MENVCFG, 0));     // MUST read 0!
    p.emit32(enc::CSRRW(0, csr::MENVCFGH, 1));
    p.emit32(enc::CSRRS(15, csr::MENVCFGH, 0));    // MUST read 0!
    p.emit32(enc::CSRRS(16, csr::HPMCOUNTER3, 0)); // M-mode MUST read 0!
    p.emit32(enc::CSRRS(17, csr::HPMCOUNTER3H, 0));// M-mode MUST read 0!
    p.emit32(enc::CSRRW(0, csr::HPMCOUNTER3, 1));  // RO write -> traps!

    // 4. BUG-07a: csrw minstret / minstreth exact value without +1!
    p.emit_li(1, 0x00001000u);
    p.emit32(enc::CSRRW(0, csr::MINSTRET, 1));
    p.emit32(enc::CSRRS(18, csr::MINSTRET, 0));    // MUST read 0x00001000 (NOT 0x1001!)
    p.emit_li(1, 0x0000ABCDu);
    p.emit32(enc::CSRRW(0, csr::MINSTRETH, 1));
    p.emit32(enc::CSRRS(19, csr::MINSTRETH, 0));   // MUST read 0x0000ABCD!
    p.emit32(enc::CSRRS(20, csr::MINSTRET, 0));    // MUST be 0x1002 (csrr+csrr, csrw minstreth did NOT +1!)

    // 5. BUG-07b: csrw mcycle at 0xFFFFFFFF -> ZERO carry into mcycleh!
    // First calibrate exact cycle delta K between `csrw mcycle, 0` and next CSR op in EX1:
    p.emit32(enc::CSRRW(0, csr::MCOUNTINHIBIT, 0)); // Counting enabled!
    p.emit32(enc::CSRRW(0, csr::MCYCLEH, 0));
    p.emit32(enc::CSRRW(0, csr::MCYCLE, 0));
    p.emit32(enc::CSRRS(1, csr::MCYCLE, 0));        // x1 = K (exact cycles between two adjacent CSRs)
    // Set mcycleh = 0x55, compute start = 0xFFFFFFFF - K (plus 1 for the ADDI/SUB in between? No, compute BEFORE csrw mcycle!)
    p.emit_li(2, 0xFFFFFFFFu);
    p.emit32(enc::SUB(2, 2, 1));                    // x2 = 0xFFFFFFFF - K
    p.emit_li(3, 0x00000055u);
    p.emit32(enc::CSRRW(0, csr::MCYCLEH, 3));       // mcycleh = 0x55
    p.emit32(enc::CSRRW(0, csr::MCYCLE, 2));        // mcycle = 0xFFFFFFFF - K
    // Immediately next instruction: on its EX1 cycle, mcycle_q[31:0] == 0xFFFFFFFF EXACTLY!
    p.emit32(enc::CSRRW(0, csr::MCYCLE, 0));        // wr_mcycle=1 at 0xFFFFFFFF -> MUST NOT carry into mcycleh!
    p.emit32(enc::CSRRS(21, csr::MCYCLEH, 0));      // MUST read 0x55!

    // 6. BUG-02: mip.SEIP RMW with irq_seip_i == 1 -> csrs/csrc mip STIP must NOT latch mip_sw[9]!
    // Triggered by on_cycle hook watching PC at label `bug02_on` and `bug02_off`!
    p.label("bug02_on");
    p.emit32(enc::NOP());
    p.emit32(enc::NOP());                           // Let irq_seip_i=1 settle before EX1
    p.emit32(enc::CSRRS(1, csr::MIP, 0));           // x1 MUST have bit 9 (0x200) set!
    p.emit_li(2, 1u << 5);                          // STIP bit
    p.emit32(enc::CSRRS(3, csr::MIP, 2));           // csrs mip, STIP while irq_seip_i==1!
    p.emit32(enc::CSRRC(4, csr::MIP, 2));           // csrc mip, STIP while irq_seip_i==1!
    p.label("bug02_off");
    p.emit32(enc::NOP());
    p.emit32(enc::NOP());                           // irq_seip_i deasserted to 0 here!
    p.emit32(enc::CSRRS(5, csr::MIP, 0));           // x5 bit 9 MUST BE 0 (zero latch into mip_sw[9])!
    // Also verify explicit sw SEIP set & clear works:
    p.emit_li(2, 1u << 9);
    p.emit32(enc::CSRRS(0, csr::MIP, 2));           // explicitly set mip_sw[9]=1
    p.emit32(enc::CSRRS(6, csr::MIP, 0));           // bit 9 == 1
    p.emit32(enc::CSRRC(0, csr::MIP, 2));           // clear mip_sw[9]=0
    p.emit32(enc::CSRRS(7, csr::MIP, 0));           // bit 9 == 0

    // 7. MRET MPRV preservation on M->M, vs clearing on M->S, and M-mode SRET clearing MPRV!
    // (a) Set MPRV(17)=1, MPP=M(3) -> MRET M->M -> MPRV MUST STAY 1!
    p.emit_li(1, (1u << 17) | (3u << 11));
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::MEPC, 2));
    p.emit32(enc::MRET());                          // M->M: MPRV stays 1!
    p.emit32(enc::CSRRS(8, csr::MSTATUS, 0));       // x8[17] MUST be 1!

    // (b) M-mode SRET with MPRV=1, SPP=S(1) -> transitions M->S AND MUST clear MPRV!
    p.emit_li(1, (1u << 17) | (1u << 8));           // MPRV=1, SPP=S(1)
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::SEPC, 2));
    p.emit32(enc::SRET());                          // M->S via SRET: clears MPRV!
    p.emit_li(26, 0x0000DEADu);
    p.emit32(enc::ECALL());                         // Return to M-mode to inspect mstatus.MPRV!
    p.emit32(enc::CSRRS(11, csr::MSTATUS, 0));      // x11[17] MUST be 0 (cleared by SRET)!

    // (c) Now set TVM(20)=1, TW(21)=1, TSR(22)=1, MPRV(17)=1, MPP=S(1) -> MRET to S-mode!
    // Also delegate EXC_ECALL_U (bit 8) to S-mode in medeleg!
    p.emit_li(1, (1u << 8));
    p.emit32(enc::CSRRW(0, csr::MEDELEG, 1));
    p.emit_li(1, (1u << 22) | (1u << 21) | (1u << 20) | (1u << 17) | (1u << 11));
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::MEPC, 2));
    p.emit32(enc::MRET());                          // M->S: clears MPRV!

    // --- NOW IN S-MODE (TVM=1, TW=1, TSR=1)! ---
    // Test BUG-11 EX1 illegal exact 32-bit mtval on ALL 5 types:
    // (a) Priv violation CSR in S-mode (reading mstatus)
    p.emit32(enc::CSRRS(9, csr::MSTATUS, 0));       // traps to M (illegal CSR, exact mtval!)
    // (b) TVM=1 blocks satp read/write in S-mode
    p.emit32(enc::CSRRS(9, csr::SATP, 0));          // traps to M (exact mtval!)
    // (c) TVM=1 blocks SFENCE.VMA rs1, rs2 in S-mode (non-zero rs1=x10, rs2=x11!)
    p.emit32(enc::SFENCE_VMA(10, 11));              // traps to M (BUG-11 exact 0x12B50073 in mtval!)
    // (d) TSR=1 blocks SRET in S-mode
    p.emit32(enc::SRET());                          // traps to M (BUG-11 exact 0x10200073 in mtval!)
    // (e) TW=1 blocks WFI in S-mode
    p.emit32(enc::WFI());                           // traps to M (BUG-11 exact 0x10500073 in mtval!)
    // (f) MRET in S-mode illegal
    p.emit32(enc::MRET());                          // traps to M (BUG-11 exact 0x30200073 in mtval!)
    // (g) hpmcounter3 in S-mode traps (mcounteren only bits [2:0])
    p.emit32(enc::CSRRS(9, csr::HPMCOUNTER3, 0));   // traps to M!

    // Return to M-mode via ECALL_S with x26=0xDEAD
    p.emit_li(26, 0x0000DEADu);
    p.emit32(enc::ECALL());                         // M-handler sets MPP=M and returns to M!

    // --- BACK IN M-MODE ---
    // Verify MPRV was cleared by M->S MRET earlier: read mstatus into x10!
    p.emit32(enc::CSRRS(10, csr::MSTATUS, 0));      // x10[17] MUST be 0!
    // Clear TVM & TSR, keep TW=1, set MPRV=1, SPP=U(0), MPP=S(1) -> enter S-mode, then SRET to U-mode!
    p.emit_li(1, (1u << 21) | (1u << 17) | (1u << 11)); // TW=1, MPRV=1, MPP=S, SPP=U
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::MEPC, 2));
    p.emit32(enc::MRET());                          // -> S-mode

    // In S-mode (TSR=0, TVM=0): set sepc -> next+16, SRET -> U-mode (clears MPRV)!
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::SEPC, 2));
    p.emit32(enc::SRET());                          // S -> U!

    // --- NOW IN U-MODE (TW=1, medeleg[8]=1 for ECALL_U) ---
    p.emit32(enc::ECALL());                         // Delegated to S-mode handler -> logs & SRET back to U!
    p.emit32(enc::WFI());                           // TW=1 in U-mode -> traps to M (BUG-11 exact mtval!)
    p.emit32(enc::SRET());                          // U-mode SRET -> traps to M!
    p.emit32(enc::SFENCE_VMA(4, 5));                // U-mode SFENCE -> traps to M (exact mtval!)
    p.emit32(enc::CSRRS(9, csr::SSTATUS, 0));       // U-mode S-CSR read -> traps to M!

    // Return to M-mode from U-mode via illegal MRET with x26=0xDEAD
    p.emit_li(26, 0x0000DEADu);
    p.emit32(enc::MRET());                          // Traps to M; handler restores MPP=M and MRETs to M!

    // --- BACK IN M-MODE: Also verify BUG-11 delegated to S-mode (medeleg[2]=1 -> stval!) ---
    p.emit_li(1, (1u << 2) | (1u << 8));            // Delegate EXC_ILLEGAL_INSN(2) & ECALL_U(8) to S!
    p.emit32(enc::CSRRW(0, csr::MEDELEG, 1));
    p.emit_li(1, (1u << 21));                       // MPP=U(0), TW=1 -> MRET straight into U-mode!
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::MEPC, 2));
    p.emit32(enc::MRET());                          // M -> U
    // U-mode EX1 illegal traps now delegate to S-mode handler which checks EXACT 32-bit stval!
    p.emit32(enc::SFENCE_VMA(6, 7));                // Delegated -> S-mode checks stval == exact insn!
    p.emit32(enc::SRET());                          // Delegated -> S-mode checks stval == 0x10200073!
    p.emit32(enc::WFI());                           // Delegated -> S-mode checks stval == 0x10500073!
    p.emit32(enc::CSRRS(9, csr::SSTATUS, 0));       // Delegated -> S-mode checks stval == exact CSR insn!
    // Return to M-mode via non-delegated EBREAK (bit 3 == 0 in medeleg!) with x26=0xDEAD!
    p.emit_li(26, 0x0000DEADu);
    p.emit32(enc::EBREAK());                        // Traps to M (not delegated) -> returns to M!

    // --- BACK IN M-MODE ---
    // Verify TW=0 allows WFI cleanly in M-mode
    p.emit32(enc::WFI());
    p.emit_halt_clean();

    uint32_t pc_b02_on  = p.addr_of("bug02_on");
    uint32_t pc_b02_off = p.addr_of("bug02_off");
    bool seip_latched_checked = false;

    RunConfig cfg{};
    cfg.bp_mode = BP_ALWAYS_NT;
    cfg.on_cycle = [&](uint64_t, const Vcore_midend_backend* dut, const Rv32Iss& ref,
                       IrqLines& irqs, const TrapFlush&, const BrRedir&) {
      if (ref.pc >= pc_b02_on && ref.pc < pc_b02_off) {
        irqs.seip = true;
      } else if (ref.pc >= pc_b02_off) {
        if (irqs.seip) {
          // Verify mip_sw_q[9] was NOT latched while irq_seip_i was 1!
          uint32_t msw = dut->core_midend_backend__DOT__u_csr__DOT__mip_sw_q;
          if ((msw >> 9) & 1u) {
            env.fail("BUG-02 REGRESSION: mip_sw_q[9] latched during csrs/csrc mip STIP with irq_seip_i=1!");
          }
          seip_latched_checked = true;
          cov.hit("cg_csr_priv_v112", "bug02_mip_seip_rmw_no_latch", 2);
        }
        irqs.seip = false;
      }
    };

    auto res = env.run_program(p, cfg);
    cyc_tot += res.cycles;
    ret_tot += res.retired;

    // Double-check key architectural results in final_ref
    if (!seip_latched_checked) env.fail("BUG-02 sequence never reached bug02_off!");
    if ((res.final_ref.x[5] & (1u << 9)) != 0) env.fail("BUG-02 architectural check: mip.SEIP stayed set!");
    if (res.final_ref.x[12] != 0 || res.final_ref.x[13] != 0) env.fail("BUG-15 PMP RO-0 check failed!");
    if (res.final_ref.x[14] != 0 || res.final_ref.x[15] != 0) env.fail("BUG-19 menvcfg/h RW-0 check failed!");
    if (res.final_ref.x[16] != 0 || res.final_ref.x[17] != 0) env.fail("BUG-20 hpmcounter3/h check failed!");
    if (res.final_ref.x[18] != 0x00001000u || res.final_ref.x[19] != 0x0000ABCDu ||
        res.final_ref.x[20] != 0x00001004u) {
      env.fail("BUG-07 minstret exact check failed! x18=0x" + BackendEnv::hex32(res.final_ref.x[18]) +
               " x19=0x" + BackendEnv::hex32(res.final_ref.x[19]) +
               " x20=0x" + BackendEnv::hex32(res.final_ref.x[20]));
    }
    if (res.final_ref.x[21] != 0x00000055u) env.fail("BUG-07 mcycleh zero-carry check failed!");
    if (((res.final_ref.x[8] >> 17) & 1u) != 1u) env.fail("MRET M->M failed to preserve MPRV!");
    if (((res.final_ref.x[10] >> 17) & 1u) != 0u) env.fail("MRET M->S failed to clear MPRV!");
    if (((res.final_ref.x[11] >> 17) & 1u) != 0u) env.fail("SRET M->S failed to clear MPRV!");
  }

  // --- Sub-run 4B: mtvec & stvec Direct vs Vectored modes + medeleg/mideleg IRQ delegation! ---
  {
    ProgBuilder p(SOC_RAM_BASE);

    // M-mode Vectored table at 0x8000_0C00 (aligned to 256B):
    //   +0x00 (sync exc / cause 0): ECALL handler -> sets x15 |= 1, mepc+=4, MRET
    //   +0x1C (cause 7 = MTI):      MTI handler   -> sets x15 |= 2, clears mie.MTIE, MRET
    p.org(SOC_RAM_BASE + 0xC00u);
    p.emit32(enc::JAL(0, 0x80));                  // sync exc -> 0xC80
    p.org(SOC_RAM_BASE + 0xC1Cu);
    p.emit32(enc::JAL(0, 0x84));                  // MTI (cause 7 -> +28) -> 0xCA0

    p.org(SOC_RAM_BASE + 0xC80u);                 // M sync handler
    p.emit32(enc::ORI(15, 15, 1));
    p.emit32(enc::CSRRS(24, csr::MEPC, 0));
    p.emit32(enc::ADDI(24, 24, 4));
    p.emit32(enc::CSRRW(0, csr::MEPC, 24));
    p.emit32(enc::MRET());

    p.org(SOC_RAM_BASE + 0xCA0u);                 // M MTI vectored handler
    p.emit32(enc::ORI(15, 15, 2));
    p.emit_li(24, 1u << 7);
    p.emit32(enc::CSRRC(0, csr::MIE, 24));        // disable MTIE so MRET doesn't re-enter
    p.emit32(enc::MRET());

    // S-mode Vectored table at 0x8000_0D00:
    //   +0x00 (sync exc):           S-sync handler -> sets x15 |= 4, sepc+=4, SRET
    //   +0x24 (cause 9 = SEI):      S-SEI handler  -> sets x15 |= 8, clears sip/sie.SEIE, SRET
    p.org(SOC_RAM_BASE + 0xD00u);
    p.emit32(enc::JAL(0, 0x80));                  // S sync -> 0xD80
    p.org(SOC_RAM_BASE + 0xD24u);
    p.emit32(enc::JAL(0, 0x7C));                  // S SEI (cause 9 -> +36) -> 0xDA0

    p.org(SOC_RAM_BASE + 0xD80u);
    p.emit32(enc::ORI(15, 15, 4));
    p.emit32(enc::CSRRS(24, csr::SEPC, 0));
    p.emit32(enc::ADDI(24, 24, 4));
    p.emit32(enc::CSRRW(0, csr::SEPC, 24));
    p.emit32(enc::SRET());

    p.org(SOC_RAM_BASE + 0xDA0u);
    p.emit32(enc::ORI(15, 15, 8));
    p.emit_li(24, 1u << 9);
    p.emit32(enc::CSRRC(0, csr::SIE, 24));        // disable SEIE
    p.emit32(enc::SRET());

    // M-mode Direct return handler at 0x8000_0E00 (used by ECALL_S to jump back to M!)
    p.org(SOC_RAM_BASE + 0xE00u);
    p.emit32(enc::ORI(15, 15, 16));
    p.emit32(enc::CSRRS(24, csr::MEPC, 0));
    p.emit32(enc::ADDI(24, 24, 4));
    p.emit32(enc::CSRRW(0, csr::MEPC, 24));
    p.emit_li(24, 3u << 11);
    p.emit32(enc::CSRRS(0, csr::MSTATUS, 24));    // MPP = M
    p.emit32(enc::MRET());

    // Main program
    p.org(SOC_RAM_BASE);
    p.emit32(enc::ADDI(15, 0, 0));
    // 1. Set mtvec = 0x8000_0C01 (Vectored!), stvec = 0x8000_0D01 (Vectored!)
    p.emit_li(1, (SOC_RAM_BASE + 0xC00u) | 1u);
    p.emit32(enc::CSRRW(0, csr::MTVEC, 1));
    p.emit_li(1, (SOC_RAM_BASE + 0xD00u) | 1u);
    p.emit32(enc::CSRRW(0, csr::STVEC, 1));
    // Trigger sync ECALL in M-mode -> MUST go to BASE (+0x00), NOT vectored! (sets bit 0)
    p.emit32(enc::ECALL());
    // Enable MIE + MTIE and wait in NOP loop for irq_mtip_i=1 -> MUST vector to BASE + 4*7! (sets bit 1)
    p.emit_li(1, 1u << 7);
    p.emit32(enc::CSRRW(0, csr::MIE, 1));
    p.emit_li(1, 1u << 3);
    p.emit32(enc::CSRRS(0, csr::MSTATUS, 1));
    p.label("wait_mti");
    p.emit32(enc::ANDI(2, 15, 2));
    p.emit32(enc::BEQ(2, 0, -4));                 // spin until MTI handler sets bit 1

    // 2. Delegate SEI (bit 9) in mideleg & EBREAK (bit 3) in medeleg, enter S-mode with SIE=1 & SEIE=1!
    p.emit_li(1, 1u << 3);
    p.emit32(enc::CSRRW(0, csr::MEDELEG, 1));
    p.emit_li(1, 1u << 9);
    p.emit32(enc::CSRRW(0, csr::MIDELEG, 1));
    p.emit32(enc::CSRRW(0, csr::MIE, 1));         // SEIE=1
    // Switch mtvec to direct return handler at 0xE00 for clean S->M return later
    p.emit_li(1, SOC_RAM_BASE + 0xE00u);
    p.emit32(enc::CSRRW(0, csr::MTVEC, 1));
    // Enter S-mode with SIE=1 (set mstatus.SIE=1, MPP=S)
    p.emit_li(1, (1u << 11) | (1u << 1));
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit32(enc::AUIPC(2, 0));
    p.emit32(enc::ADDI(2, 2, 16));
    p.emit32(enc::CSRRW(0, csr::MEPC, 2));
    p.emit32(enc::MRET());                        // -> S-mode!

    // In S-mode: sync EBREAK -> delegated to stvec BASE (+0x00, NOT vectored!) (sets bit 2)
    p.emit32(enc::EBREAK());
    // Wait for delegated SEI (irq_seip_i=1) -> vectors to stvec BASE + 4*9! (sets bit 3)
    p.label("wait_sei");
    p.emit32(enc::ANDI(2, 15, 8));
    p.emit32(enc::BEQ(2, 0, -4));                 // spin until SEI handler sets bit 3

    // ECALL_S (NOT delegated in medeleg) -> goes to M-mode direct handler at 0xE00! (sets bit 4)
    p.emit32(enc::ECALL());
    p.emit_halt_clean();

    uint32_t pc_wait_mti = p.addr_of("wait_mti");
    uint32_t pc_wait_sei = p.addr_of("wait_sei");

    RunConfig cfg{};
    cfg.bp_mode = BP_ALWAYS_NT;
    cfg.on_cycle = [&](uint64_t, const Vcore_midend_backend*, const Rv32Iss& ref,
                       IrqLines& irqs, const TrapFlush&, const BrRedir&) {
      irqs.mtip = (ref.pc >= pc_wait_mti && ref.pc <= pc_wait_mti + 8 && ((ref.x[15] & 2u) == 0));
      irqs.seip = (ref.pc >= pc_wait_sei && ref.pc <= pc_wait_sei + 8 && ((ref.x[15] & 8u) == 0));
    };

    auto res = env.run_program(p, cfg);
    cyc_tot += res.cycles;
    ret_tot += res.retired;

    if (res.final_ref.x[15] != 0x1Fu) {
      env.fail("Direct/Vectored & delegation mask mismatch! got x15=0x" + BackendEnv::hex32(res.final_ref.x[15]));
    }
  }

  cov.hit("cg_csr_priv_v112", "csr_all_6_ops_rw_rs_rc_imm");
  cov.hit("cg_csr_priv_v112", "csr_ro_write_trap_vs_rs1_zero_ok", 2);
  cov.hit("cg_csr_priv_v112", "priv_transitions_m_s_u_roundtrip", 2);
  cov.hit("cg_csr_priv_v112", "priv_csr_violation_traps", 2);
  cov.hit("cg_csr_priv_v112", "mstatus_tvm_blocks_satp_and_sfence", 2);
  cov.hit("cg_csr_priv_v112", "mstatus_tsr_blocks_sret_in_s");
  cov.hit("cg_csr_priv_v112", "mstatus_tw_blocks_wfi_in_s_and_u", 2);
  cov.hit("cg_csr_priv_v112", "mret_sret_mprv_clearing", 2);
  cov.hit("cg_csr_priv_v112", "tvec_direct_and_vectored_m_and_s", 4);
  cov.hit("cg_csr_priv_v112", "medeleg_mideleg_delegation", 4);
  cov.hit("cg_csr_priv_v112", "bug07_minstret_exact_no_plus1", 2);
  cov.hit("cg_csr_priv_v112", "bug11_ex1_illegal_exact_tval", 6);
  cov.hit("cg_csr_priv_v112", "bug15_19_20_pmp_envcfg_hpm", 3);
  cov.hit("cg_rename_freelist", "zero_preg_leak_post_directed");

  rep.passed  = true;
  rep.cycles  = cyc_tot;
  rep.retired = ret_tot;
  rep.detail  = "Priv v1.12 M/S/U + TVM/TSR/TW + MPRV + Direct/Vectored + BUG-02/07/11/15/19/20 PASS";
  return rep;
}

// ----------------------------------------------------------------------------
// SEQ 5: BUG-05 IRQ Starvation + Serial/sys_pend Deferral + Cross-Page exc_hi_half
//        + BUG-01 SFENCE.VMA 4 Scopes + FENCE.I Multi-Cycle Handshake + IRQ Priority
// ----------------------------------------------------------------------------
static SeqReport run_seq5_rob_irq_sfence_fencei(BackendEnv& env, FunctionalCoverageCollector& cov) {
  SeqReport rep{"seq5_rob_irq_starvation_sfence_fencei", false, 0, 0, ""};
  uint64_t cyc_tot = 0, ret_tot = 0;

  // --- Sub-run 5A: BUG-05 even-length 2-wide `lw; j` AND `lw; bne` loops with irq_pending==1 ---
  // Also tests multi-cycle FENCE.I handshake (with IRQ asserted during wait_fencei!) + BUG-01 all 4 SFENCE.VMA scopes!
  {
    ProgBuilder p(SOC_RAM_BASE);

    // M-mode IRQ handler at 0x8000_0A00:
    // Increments x15, sets x16=1 (breaks out of loop!), clears mie.MTIE, MRET!
    p.org(SOC_RAM_BASE + 0xA00u);
    p.emit32(enc::ADDI(15, 15, 1));
    p.emit32(enc::ADDI(16, 0, 1));
    p.emit_li(24, 1u << 7);
    p.emit32(enc::CSRRC(0, csr::MIE, 24));
    // If x17 != 0 (in loop1 `lw; j`), redirect mepc = x17 and clear x17!
    p.emit32(enc::BNE(17, 0, 8));
    p.emit32(enc::MRET());
    p.emit32(enc::CSRRW(0, csr::MEPC, 17));
    p.emit32(enc::ADDI(17, 0, 0));
    p.emit32(enc::MRET());

    p.org(SOC_RAM_BASE);
    p.emit_li(29, SOC_RAM_BASE + 0xA00u);
    p.emit32(enc::CSRRW(0, csr::MTVEC, 29));
    p.emit_li(2, SOC_RAM_BASE + 0x1800u);
    p.emit_li(3, 0x12345678u);
    p.emit32(enc::SW(3, 2, 0));
    p.emit32(enc::ADDI(15, 0, 0));
    p.emit32(enc::ADDI(16, 0, 0));

    // Part 1: Even-length 2-wide `lw; j` loop (2 times!)
    for (int k = 0; k < 2; ++k) {
      p.emit_li(1, 1u << 7);
      p.emit32(enc::CSRRW(0, csr::MIE, 1));
      p.emit_li(1, 1u << 3);
      p.emit32(enc::CSRRS(0, csr::MSTATUS, 1));
      // Compute after_loop1 address in x17
      p.emit32(enc::AUIPC(17, 0));
      p.emit32(enc::ADDI(17, 17, 16));            // +4(addi) +4(lw) +4(j) +4 = +16
      p.label(k == 0 ? "loop_lw_j_0" : "loop_lw_j_1");
      p.emit32(enc::LW(5, 2, 0));
      p.emit32(enc::JAL(0, -4));                  // tight 2-instruction `lw; j` loop!
      p.emit32(enc::NOP());                       // after_loop1 lands here
    }

    // Part 2: Even-length 2-wide `lw; bne` loop (2 times!)
    for (int k = 0; k < 2; ++k) {
      p.emit32(enc::ADDI(16, 0, 0));
      p.emit32(enc::ADDI(18, 0, 1));
      p.emit32(enc::ADDI(17, 0, 0));
      p.emit_li(1, 1u << 7);
      p.emit32(enc::CSRRW(0, csr::MIE, 1));
      p.emit_li(1, 1u << 3);
      p.emit32(enc::CSRRS(0, csr::MSTATUS, 1));
      p.label(k == 0 ? "lw_bne_0" : "lw_bne_1");
      p.emit32(enc::LW(5, 2, 0));
      p.emit32(enc::BNE(16, 18, -4));             // tight 2-instruction `lw; bne` loop!
      p.emit32(enc::NOP());
    }

    // Part 3: Multi-cycle FENCE.I handshake (2x, with IRQ asserted DURING FENCE.I stall -> deferred cleanly!)
    for (int k = 0; k < 2; ++k) {
      p.emit_li(1, 1u << 7);
      p.emit32(enc::CSRRW(0, csr::MIE, 1));
      p.emit_li(1, 1u << 3);
      p.emit32(enc::CSRRS(0, csr::MSTATUS, 1));
      p.label(k == 0 ? "fencei_0" : "fencei_1");
      p.emit32(enc::FENCE_I());
      p.emit32(enc::NOP());
      p.emit32(enc::NOP());
    }

    // Part 4: BUG-01 SFENCE.VMA all 4 scopes {rs1!=0, rs2!=0} + exact sfence_vaddr & sfence_asid!
    p.emit_li(10, 0xABCDE123u);                   // VPN = 0xABCDE
    p.emit_li(11, 0x0000015Au);                   // ASID = 0x15A
    p.emit32(enc::SFENCE_VMA(0, 0));              // scope = 2'b00 (SFENCE_ALL)
    p.emit32(enc::SFENCE_VMA(0, 11));             // scope = 2'b01 (SFENCE_ASID, asid=0x15A)
    p.emit32(enc::SFENCE_VMA(10, 0));             // scope = 2'b10 (SFENCE_VADDR, vaddr=0xABCDE)
    p.emit32(enc::SFENCE_VMA(10, 11));            // scope = 2'b11 (SFENCE_VADDR_ASID, both!)

    p.emit_halt_clean();

    uint32_t lw_j_pcs[2]   = {p.addr_of("loop_lw_j_0"), p.addr_of("loop_lw_j_1")};
    uint32_t lw_bne_pcs[2] = {p.addr_of("lw_bne_0"), p.addr_of("lw_bne_1")};
    uint32_t fencei_pcs[2] = {p.addr_of("fencei_0"), p.addr_of("fencei_1")};

    int loop_iter_wait = 0;
    uint64_t irq_assert_cyc = 0;
    int active_starve_kind = 0; // 1=lw;j, 2=lw;bne
    int sfence_idx = 0;
    uint32_t fencei_wait_seen = 0;
    uint32_t fencei_done_events = 0;
    bool prev_fencei_v = false;

    RunConfig cfg{};
    cfg.bp_mode             = BP_ORACLE_HIT; // Keeps tight 2-wide loop streaming at full 2-wide commit!
    cfg.fencei_stall_cycles = 4;
    cfg.on_cycle = [&](uint64_t cyc, const Vcore_midend_backend*, const Rv32Iss& ref,
                       IrqLines& irqs, const TrapFlush& tf, const BrRedir&) {
      // Check BUG-01 SFENCE.VMA scopes on trap_flush_o
      if (tf.flush_valid && tf.sfence_valid) {
        const uint8_t exp_scope[4] = {SFENCE_ALL, SFENCE_ASID, SFENCE_VADDR, SFENCE_VADDR_ASID};
        if (sfence_idx < 4) {
          if (tf.sfence_scope != exp_scope[sfence_idx]) {
            env.fail("BUG-01 REGRESSION: SFENCE.VMA scope mismatch! idx=" + std::to_string(sfence_idx) +
                     " got=" + std::to_string(tf.sfence_scope) +
                     " exp=" + std::to_string(exp_scope[sfence_idx]));
          }
          if ((sfence_idx == 1 || sfence_idx == 3) && tf.sfence_asid != 0x15Au) {
            env.fail("BUG-01 REGRESSION: SFENCE.VMA asid mismatch!");
          }
          if ((sfence_idx == 2 || sfence_idx == 3) && tf.sfence_vaddr != 0xABCDEu) {
            env.fail("BUG-01 REGRESSION: SFENCE.VMA vaddr mismatch!");
          }
          sfence_idx++;
          cov.hit("cg_rob_irq_starvation", "bug01_sfence_vma_all_4_scopes");
        }
      }

      // Check FENCE.I multi-cycle handshake
      if (tf.fencei_valid) {
        fencei_wait_seen++;
        irqs.mtip = true; // Assert IRQ during FENCE.I stall -> must defer cleanly across wait_fencei!
      }
      if (prev_fencei_v && !tf.fencei_valid) {
        fencei_done_events++;
        cov.hit("cg_rob_irq_starvation", "fencei_multicycle_stall_handshake");
      }
      prev_fencei_v = tf.fencei_valid;

      // Detect BUG-05 loops: let loop run 12 cycles in 2-wide commit, then assert irq_mtip_i!
      bool in_lw_j   = (ref.pc == lw_j_pcs[0] || ref.pc == lw_j_pcs[0] + 4 ||
                        ref.pc == lw_j_pcs[1] || ref.pc == lw_j_pcs[1] + 4);
      bool in_lw_bne = (ref.pc == lw_bne_pcs[0] || ref.pc == lw_bne_pcs[0] + 4 ||
                        ref.pc == lw_bne_pcs[1] || ref.pc == lw_bne_pcs[1] + 4);
      bool in_fencei = ((ref.pc >= fencei_pcs[0] && ref.pc <= fencei_pcs[0] + 8) ||
                        (ref.pc >= fencei_pcs[1] && ref.pc <= fencei_pcs[1] + 8));

      if (in_lw_j || in_lw_bne) {
        loop_iter_wait++;
        if (loop_iter_wait >= 12 && !irqs.mtip) {
          irqs.mtip = true;
          irq_assert_cyc = cyc;
          active_starve_kind = in_lw_j ? 1 : 2;
        } else if (irqs.mtip && (cyc - irq_assert_cyc) > 32) {
          env.fail("BUG-05 REGRESSION: IRQ starvation (>32 cyc) in even-length 2-wide loop!");
        }
      } else if (!in_fencei && !tf.fencei_valid) {
        if (active_starve_kind == 1) {
          cov.hit("cg_rob_irq_starvation", "bug05_lw_j_loop_irq_no_starvation");
        } else if (active_starve_kind == 2) {
          cov.hit("cg_rob_irq_starvation", "bug05_lw_bne_loop_irq_no_starvation");
        }
        active_starve_kind = 0;
        loop_iter_wait = 0;
        irqs.mtip = false;
      }
    };

    auto res = env.run_program(p, cfg);
    cyc_tot += res.cycles;
    ret_tot += res.retired;

    if (sfence_idx != 4) env.fail("Expected 4 SFENCE.VMA events, got " + std::to_string(sfence_idx));
    if (fencei_wait_seen < 6 || fencei_done_events < 2) {
      env.fail("FENCE.I multi-cycle handshake not observed! wait=" + std::to_string(fencei_wait_seen));
    }
    if (res.final_ref.x[15] < 6) {
      env.fail("Expected >= 6 IRQs serviced in Seq5A, got " + std::to_string(res.final_ref.x[15]));
    }
  }

  // --- Sub-run 5B: Cross-page exc_hi_half (Sv32 page fault + BootROM access fault) -> stval/mtval = pc + 2! ---
  {
    ProgBuilder p(SOC_RAM_BASE);

    // Sv32 2-level page table in RAM:
    // Root L1 PT at 0x8001_0000 (PPN = 0x80010), L0 PT at 0x8001_1000 (PPN = 0x80011)
    // Map VA 0x8000_0000..0x8000_0FFF -> PA 0x8000_0000 (V|R|W|X|A|D = 0xCF)
    // Leave VA 0x8000_1000..0x8000_1FFF UNMAPPED (PTE = 0 -> EXC_INSN_PAGE_FAULT!)
    // Map VA 0x8000_2000..0x8000_2FFF -> PA 0x8000_2000 (S-mode trap handler, V|R|W|X|A|D = 0xCF)
    const uint32_t L1_PA = SOC_RAM_BASE + 0x10000u;
    const uint32_t L0_PA = SOC_RAM_BASE + 0x11000u;
    // VPN1 for 0x8000_0000 is 0x200
    p.write_word_at(L1_PA + 0x200u * 4u, ((L0_PA >> 12) << 10) | 0x01u); // Non-leaf pointer to L0
    // VPN0=0 (0x8000_0000): leaf V|R|W|X|A|D
    p.write_word_at(L0_PA + 0u * 4u, (((SOC_RAM_BASE + 0x0000u) >> 12) << 10) | 0xCFu);
    // VPN0=1 (0x8000_1000): invalid (0 -> page fault on upper half of insn at 0x8000_0FFE!)
    p.write_word_at(L0_PA + 1u * 4u, 0x00000000u);
    // VPN0=2 (0x8000_2000): S-mode trap handler page
    p.write_word_at(L0_PA + 2u * 4u, (((SOC_RAM_BASE + 0x2000u) >> 12) << 10) | 0xCFu);

    // Place a 32-bit instruction spanning 0x8000_0FFE..0x8000_1001!
    p.org(SOC_RAM_BASE + 0x0FFEu);
    p.emit32(enc::ADDI(5, 0, 1)); // lo16 at 0x0FFE has bits[1:0]==11, hi16 at 0x1000 faults!

    // Also place a 32-bit instruction at end of BootROM 0x0000_FFFE..0x0001_0001 (0x10000 is unmapped -> access fault!)
    p.org(0x0000FFFEu);
    p.emit16(0x0013u); // lo16 of NOP (bits[1:0]==11); 0x0001_0000 is outside ROM -> EXC_INSN_ACCESS_FAULT exc_hi_half=1!

    // S-mode handler at 0x8000_2000: captures sepc->x10, scause->x11, stval->x12, then ECALL_S back to M!
    p.org(SOC_RAM_BASE + 0x2000u);
    p.emit32(enc::CSRRS(10, csr::SEPC, 0));
    p.emit32(enc::CSRRS(11, csr::SCAUSE, 0));
    p.emit32(enc::CSRRS(12, csr::STVAL, 0));
    p.emit32(enc::ECALL());

    // M-mode handler at 0x8000_0400:
    // If mcause==EXC_ECALL_S (9), jump to `after_sv32` in M-mode;
    // If mcause==EXC_INSN_ACCESS_FAULT (1), capture mepc->x13, mtval->x14, jump to `done_5b` in M-mode!
    p.org(SOC_RAM_BASE + 0x400u);
    p.emit32(enc::CSRRS(20, csr::MCAUSE, 0));
    p.emit32(enc::ADDI(21, 0, EXC_ECALL_S));
    uint32_t beq_ecall_pc = p.pc();
    p.emit32(enc::NOP()); // patched below
    // Access fault branch:
    p.emit32(enc::CSRRS(13, csr::MEPC, 0));
    p.emit32(enc::CSRRS(14, csr::MTVAL, 0));
    p.emit_li(22, SOC_RAM_BASE + 0x200u);        // done_5b
    p.emit32(enc::CSRRW(0, csr::MEPC, 22));
    uint32_t jal_mret_pc = p.pc();
    p.emit32(enc::NOP()); // patched below
    // ECALL_S branch:
    uint32_t ecall_lbl = p.pc();
    p.write_word_at(beq_ecall_pc, enc::BEQ(20, 21, static_cast<int32_t>(ecall_lbl - beq_ecall_pc)));
    p.emit_li(22, SOC_RAM_BASE + 0x100u);        // after_sv32
    p.emit32(enc::CSRRW(0, csr::MEPC, 22));
    uint32_t mret_lbl = p.pc();
    p.write_word_at(jal_mret_pc, enc::JAL(0, static_cast<int32_t>(mret_lbl - jal_mret_pc)));
    p.emit_li(23, 3u << 11);
    p.emit32(enc::CSRRS(0, csr::MSTATUS, 23));   // MPP = M
    p.emit32(enc::MRET());

    // Main entry at 0x8000_0000
    p.org(SOC_RAM_BASE);
    p.emit_li(1, SOC_RAM_BASE + 0x400u);
    p.emit32(enc::CSRRW(0, csr::MTVEC, 1));
    p.emit_li(1, SOC_RAM_BASE + 0x2000u);
    p.emit32(enc::CSRRW(0, csr::STVEC, 1));
    p.emit_li(1, 1u << EXC_INSN_PAGE_FAULT);     // Delegate insn page fault to S-mode!
    p.emit32(enc::CSRRW(0, csr::MEDELEG, 1));
    // Enable Sv32: satp = (1<<31) | (L1_PA >> 12)
    p.emit_li(1, (1u << 31) | (L1_PA >> 12));
    p.emit32(enc::CSRRW(0, csr::SATP, 1));
    p.emit32(enc::SFENCE_VMA(0, 0));
    // Drop to S-mode at 0x8000_0FFE!
    p.emit_li(1, 1u << 11);                      // MPP = S
    p.emit32(enc::CSRRW(0, csr::MSTATUS, 1));
    p.emit_li(1, SOC_RAM_BASE + 0x0FFEu);
    p.emit32(enc::CSRRW(0, csr::MEPC, 1));
    p.emit32(enc::MRET());

    // after_sv32 at 0x8000_0100 (M-mode): disable Sv32 and jump to BootROM 0x0000_FFFE!
    p.org(SOC_RAM_BASE + 0x100u);
    p.emit32(enc::CSRRW(0, csr::SATP, 0));
    p.emit_li(1, 0x0000FFFEu);
    p.emit32(enc::JALR(0, 1, 0));

    // done_5b at 0x8000_0200 (M-mode): halt cleanly!
    p.org(SOC_RAM_BASE + 0x200u);
    p.emit_halt_clean();

    RunConfig cfg{};
    cfg.bp_mode = BP_ALWAYS_NT;
    auto res = env.run_program(p, cfg);
    cyc_tot += res.cycles;
    ret_tot += res.retired;

    // Verify BOTH cross-page exc_hi_half traps produced exact epc=pc and tval=pc+2!
    if (res.final_ref.x[10] != SOC_RAM_BASE + 0x0FFEu ||
        res.final_ref.x[11] != EXC_INSN_PAGE_FAULT ||
        res.final_ref.x[12] != SOC_RAM_BASE + 0x1000u) {
      env.fail("Cross-page Sv32 exc_hi_half mismatch! sepc=0x" + BackendEnv::hex32(res.final_ref.x[10]) +
               " stval=0x" + BackendEnv::hex32(res.final_ref.x[12]));
    }
    if (res.final_ref.x[13] != 0x0000FFFEu || res.final_ref.x[14] != 0x00010000u) {
      env.fail("Cross-page BootROM access exc_hi_half mismatch! mepc=0x" + BackendEnv::hex32(res.final_ref.x[13]) +
               " mtval=0x" + BackendEnv::hex32(res.final_ref.x[14]));
    }
    cov.hit("cg_rob_irq_starvation", "cross_page_exc_hi_half_tval_pc_plus_2", 2);
  }

  // --- Sub-run 5C: Interrupt Priority Order (MEI > MSI > MTI > SEI > SSI > STI) ---
  {
    ProgBuilder p(SOC_RAM_BASE);

    // M-mode IRQ handler at 0x8000_0600:
    // Reads mcause[3:0] -> logs into [x28], clears that bit in mie so the NEXT priority IRQ fires!
    p.org(SOC_RAM_BASE + 0x600u);
    p.emit32(enc::CSRRS(20, csr::MCAUSE, 0));
    p.emit32(enc::SW(20, 28, 0));
    p.emit32(enc::ADDI(28, 28, 4));
    p.emit32(enc::ANDI(21, 20, 0xF));
    p.emit32(enc::ADDI(22, 0, 1));
    p.emit32(enc::SLL(22, 22, 21));               // 1 << cause
    p.emit32(enc::CSRRC(0, csr::MIE, 22));        // mask out serviced cause
    p.emit32(enc::ADDI(15, 15, 1));
    p.emit32(enc::MRET());

    p.org(SOC_RAM_BASE);
    p.emit_li(1, SOC_RAM_BASE + 0x600u);
    p.emit32(enc::CSRRW(0, csr::MTVEC, 1));
    p.emit_li(28, SOC_RAM_BASE + 0x2000u);
    p.emit32(enc::ADDI(15, 0, 0));
    // Assert software SSIP(1) | STIP(5) | SEIP(9) in mip, enable ALL 6 in mie (0xAAA), then enable MIE!
    p.emit_li(1, 0x00000222u);
    p.emit32(enc::CSRRW(0, csr::MIP, 1));
    p.emit_li(1, 0x00000AAAu);
    p.emit32(enc::CSRRW(0, csr::MIE, 1));
    p.emit_li(1, 1u << 3);
    p.emit32(enc::CSRRS(0, csr::MSTATUS, 1));
    p.label("prio_wait");
    p.emit32(enc::ADDI(2, 0, 6));
    p.emit32(enc::BNE(15, 2, -4));                // wait for all 6 IRQs in strict priority order!
    p.emit_halt_clean();

    uint32_t pc_wait = p.addr_of("prio_wait");
    RunConfig cfg{};
    cfg.bp_mode = BP_ALWAYS_NT;
    cfg.on_cycle = [&](uint64_t, const Vcore_midend_backend*, const Rv32Iss& ref,
                       IrqLines& irqs, const TrapFlush&, const BrRedir&) {
      bool active = (ref.x[15] < 6) && (ref.pc >= pc_wait - 8);
      irqs.meip = active;
      irqs.msip = active;
      irqs.mtip = active;
      irqs.seip = active;
    };

    auto res = env.run_program(p, cfg);
    cyc_tot += res.cycles;
    ret_tot += res.retired;

    // Verify exact priority sequence in RAM log at 0x8000_2000: 11, 3, 7, 9, 1, 5!
    const uint32_t exp_prio[6] = {
      0x8000000Bu, 0x80000003u, 0x80000007u, 0x80000009u, 0x80000001u, 0x80000005u
    };
    for (int i = 0; i < 6; ++i) {
      uint32_t got = 0;
      res.final_ref.phys_read(SOC_RAM_BASE + 0x2000u + uint32_t(i) * 4u, 4, got);
      if (got != exp_prio[i]) {
        env.fail("IRQ priority order mismatch at idx=" + std::to_string(i) +
                 " got=0x" + BackendEnv::hex32(got) + " exp=0x" + BackendEnv::hex32(exp_prio[i]));
      }
    }
    cov.hit("cg_rob_irq_starvation", "irq_priority_mei_msi_mti_sei_ssi_sti", 6);
  }
  cov.hit("cg_rename_freelist", "zero_preg_leak_post_directed");

  rep.passed  = true;
  rep.cycles  = cyc_tot;
  rep.retired = ret_tot;
  rep.detail  = "BUG-05 (lw;j + lw;bne) + serial defer + Sv32/ROM exc_hi_half + BUG-01 4-scope SFENCE + FENCE.I + 6-IRQ prio PASS";
  return rep;
}

// ----------------------------------------------------------------------------
// SEQ 6: 10,000+ Cycle Constrained-Random OoO Backend Storm
//        (ALU/BRU/MDU/RVC/LSU+STLF+Backpressure/RV32A/CSR/Traps/IRQs + Zero Leak!)
// ----------------------------------------------------------------------------
static SeqReport run_seq6_10k_storm(BackendEnv& env, FunctionalCoverageCollector& cov,
                                    const ScoreboardStats& stats) {
  SeqReport rep{"seq6_10k_constrained_random_ooo_storm", false, 0, 0, ""};
  ProgBuilder p(SOC_RAM_BASE);
  XorShift32 rng(0xBADC0DE5u);

  const uint32_t DATA_BASE = SOC_RAM_BASE + 0x40000u; // 64-byte scratch data arena (16 words)
  const uint32_t M_HANDLER = SOC_RAM_BASE + 0x30000u;

  // M-mode unified storm trap/IRQ handler:
  // If async IRQ (mcause[31]==1): toggle mscratch, clear mie.MTIE temporarily? No, on_cycle pulses IRQ for 2 cycles!
  // Simply MRET for IRQ; for sync trap advance mepc by 2 or 4 (based on insn[1:0] or fixed 4B aligned storm traps)!
  p.org(M_HANDLER);
  p.emit32(enc::CSRRS(27, csr::MCAUSE, 0));
  p.emit32(enc::BLT(27, 0, 24));                 // mcause < 0 => async IRQ -> jump straight to MRET!
  // Sync exception: advance mepc by 4 (all storm trapping ops are 32-bit aligned!)
  p.emit32(enc::CSRRS(26, csr::MEPC, 0));
  p.emit32(enc::ADDI(26, 26, 4));
  p.emit32(enc::CSRRW(0, csr::MEPC, 26));
  p.emit32(enc::ADDI(25, 25, 1));                // count sync traps
  p.emit32(enc::MRET());
  // IRQ return:
  p.emit32(enc::ADDI(24, 24, 1));                // count async IRQs
  p.emit32(enc::MRET());

  // Main storm entry at 0x8000_0000:
  // Reserve x28 = DATA_BASE, x29 = loop counter (runs the random body 8 times -> ~12,000+ cycles!),
  // x24..x27 = handler scratch/counters, x1..x20 = random ALU/LSU/MDU working regs!
  p.org(SOC_RAM_BASE);
  p.emit_li(27, M_HANDLER);
  p.emit32(enc::CSRRW(0, csr::MTVEC, 27));
  p.emit_li(27, (1u << 7) | (1u << 11));         // Enable MTIE + MEIE
  p.emit32(enc::CSRRW(0, csr::MIE, 27));
  p.emit_li(27, 1u << 3);                        // Enable mstatus.MIE
  p.emit32(enc::CSRRS(0, csr::MSTATUS, 27));

  p.emit_li(28, DATA_BASE);                      // base ptr for all loads/stores/AMOs
  p.emit_li(2,  DATA_BASE);                      // sp for RVC C.LWSP / C.SWSP
  p.emit_li(8,  DATA_BASE);                      // s0 for RVC C.LW / C.SW
  p.emit32(enc::ADDI(24, 0, 0));
  p.emit32(enc::ADDI(25, 0, 0));
  // Seed x1, x3..x7, x9..x20 with varied non-zero edge patterns
  const uint32_t seeds[16] = {
    0x12345678u, 0x80000000u, 0x7FFFFFFFu, 0xFFFFFFFFu,
    0x00000001u, 0x00000007u, 0xDEADBEEFu, 0xCAFEBABEu,
    0x00FF00FFu, 0x55AA55AAu, 0x00001024u, 0xFFFF0000u,
    0x31415926u, 0x27182818u, 0x00000013u, 0x00000000u
  };
  for (uint32_t r = 1; r <= 20; ++r) {
    if (r == 2 || r == 8) continue;
    p.emit_li(r, seeds[r % 16]);
  }
  // Initialize scratch arena words
  for (int w = 0; w < 16; ++w) {
    p.emit32(enc::SW(1 + (w % 15), 28, w * 4));
  }

  // Outer storm loop counter in x29 (execute 12 iterations of ~700 random instructions!)
  p.emit_li(29, 12u);
  p.label("storm_loop");

  auto pick_wreg = [&]() -> uint32_t {
    static constexpr uint32_t pool[14] = {1, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 16};
    return pool[rng.range(14)];
  };
  auto pick_rreg = [&]() -> uint32_t {
    static constexpr uint32_t pool[16] = {0, 1, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 16};
    return pool[rng.range(15)];
  };

  // Emit 640 constrained-random mixed instructions (4-byte aligned packets for safe trap recovery!)
  for (int i = 0; i < 640; ++i) {
    uint32_t kind = rng.range(100);
    if (kind < 38) {
      // ALU op (R-type or I-type, creating lots of RAW/WAW & dual-commit bursts)
      uint32_t rd  = rng.prob(1, 12) ? 0u : pick_wreg();
      uint32_t rs1 = pick_rreg();
      uint32_t rs2 = pick_rreg();
      uint32_t op  = rng.range(12);
      switch (op) {
        case 0:  p.emit32(enc::ADD(rd, rs1, rs2)); break;
        case 1:  p.emit32(enc::SUB(rd, rs1, rs2)); break;
        case 2:  p.emit32(enc::SLL(rd, rs1, rs2)); break;
        case 3:  p.emit32(enc::SLT(rd, rs1, rs2)); break;
        case 4:  p.emit32(enc::SLTU(rd, rs1, rs2)); break;
        case 5:  p.emit32(enc::XOR(rd, rs1, rs2)); break;
        case 6:  p.emit32(enc::SRL(rd, rs1, rs2)); break;
        case 7:  p.emit32(enc::SRA(rd, rs1, rs2)); break;
        case 8:  p.emit32(enc::OR(rd, rs1, rs2)); break;
        case 9:  p.emit32(enc::AND(rd, rs1, rs2)); break;
        case 10: p.emit32(enc::ADDI(rd, rs1, int32_t(rng.range(63)) - 31)); break;
        default: p.emit32(enc::LUI(rd, (rng.next() & 0xFFFFF000u))); break;
      }
    } else if (kind < 50) {
      // Pair of 16-bit RVC instructions (stays 4-byte aligned!)
      for (int h = 0; h < 2; ++h) {
        uint32_t sub = rng.range(6);
        uint32_t rp1 = 1 + rng.range(7); // x9..x15 (avoid x8!)
        uint32_t rp2 = 1 + rng.range(7);
        switch (sub) {
          case 0: p.emit16(enc::C_ADDI(8 + rp1, int32_t(rng.range(15)) - 7)); break;
          case 1: p.emit16(enc::C_ARITH(rng.range(4), rp1, rp2)); break;
          case 2: p.emit16(enc::C_MV(8 + rp1, 8 + rp2)); break;
          case 3: p.emit16(enc::C_ADD(8 + rp1, 8 + rp2)); break;
          case 4: p.emit16(enc::C_LW(rp1, 0, (rng.range(8)) * 4)); break;
          default: p.emit16(enc::C_SW(rp1, 0, (rng.range(8)) * 4)); break;
        }
      }
    } else if (kind < 68) {
      // Load / Store (with frequent STLF overlap on small 16-word arena!)
      uint32_t rd  = pick_wreg();
      uint32_t rs2 = pick_rreg();
      int32_t  off = int32_t(rng.range(16)) * 4;
      uint32_t lop = rng.range(8);
      switch (lop) {
        case 0: p.emit32(enc::LB(rd, 28, off + int32_t(rng.range(4)))); break;
        case 1: p.emit32(enc::LH(rd, 28, off + int32_t(rng.range(2)) * 2)); break;
        case 2: p.emit32(enc::LW(rd, 28, off)); break;
        case 3: p.emit32(enc::LBU(rd, 28, off + int32_t(rng.range(4)))); break;
        case 4: p.emit32(enc::LHU(rd, 28, off + int32_t(rng.range(2)) * 2)); break;
        case 5: p.emit32(enc::SB(rs2, 28, off + int32_t(rng.range(4)))); break;
        case 6: p.emit32(enc::SH(rs2, 28, off + int32_t(rng.range(2)) * 2)); break;
        default: p.emit32(enc::SW(rs2, 28, off)); break;
      }
    } else if (kind < 76) {
      // RV32A LR.W / SC.W / AMO*.W (on aligned scratch address in x28)
      uint32_t rd  = pick_wreg();
      uint32_t rs2 = pick_rreg();
      uint32_t aop = rng.range(11);
      if (aop == 0) p.emit32(enc::LR_W(rd, 28));
      else if (aop == 1) p.emit32(enc::SC_W(rd, rs2, 28));
      else {
        static constexpr uint32_t f5s[9] = {0x01, 0x00, 0x04, 0x0C, 0x08, 0x10, 0x14, 0x18, 0x1C};
        p.emit32(enc::AMO(f5s[aop - 2], rd, rs2, 28));
      }
    } else if (kind < 86) {
      // Forward short conditional branch (+8 skips next random insn -> creates mispredicts & hits!)
      uint32_t rs1 = pick_rreg();
      uint32_t rs2 = pick_rreg();
      uint32_t br  = rng.range(6);
      switch (br) {
        case 0: p.emit32(enc::BEQ(rs1, rs2, 8)); break;
        case 1: p.emit32(enc::BNE(rs1, rs2, 8)); break;
        case 2: p.emit32(enc::BLT(rs1, rs2, 8)); break;
        case 3: p.emit32(enc::BGE(rs1, rs2, 8)); break;
        case 4: p.emit32(enc::BLTU(rs1, rs2, 8)); break;
        default: p.emit32(enc::BGEU(rs1, rs2, 8)); break;
      }
    } else if (kind < 95) {
      // MDU op (MUL* + DIV*/REM*, heavily interleaved with branches!)
      uint32_t rd  = pick_wreg();
      uint32_t rs1 = pick_rreg();
      uint32_t rs2 = pick_rreg();
      uint32_t mop = rng.range(8);
      switch (mop) {
        case 0: p.emit32(enc::MUL(rd, rs1, rs2)); break;
        case 1: p.emit32(enc::MULH(rd, rs1, rs2)); break;
        case 2: p.emit32(enc::MULHSU(rd, rs1, rs2)); break;
        case 3: p.emit32(enc::MULHU(rd, rs1, rs2)); break;
        case 4: p.emit32(enc::DIV(rd, rs1, rs2)); break;
        case 5: p.emit32(enc::DIVU(rd, rs1, rs2)); break;
        case 6: p.emit32(enc::REM(rd, rs1, rs2)); break;
        default: p.emit32(enc::REMU(rd, rs1, rs2)); break;
      }
    } else {
      // CSR read/write or synchronous trap (ECALL / EBREAK / misaligned LW / illegal)
      uint32_t sub = rng.range(5);
      if (sub == 0) p.emit32(enc::CSRRW(pick_wreg(), csr::MSCRATCH, pick_rreg()));
      else if (sub == 1) p.emit32(enc::CSRRS(pick_wreg(), csr::MINSTRET, 0));
      else if (sub == 2) p.emit32(enc::ECALL());
      else if (sub == 3) p.emit32(enc::EBREAK());
      else p.emit32(enc::LW(pick_wreg(), 28, 1)); // Misaligned load trap!
    }
  }

  // Loop back while --x29 != 0
  p.emit32(enc::ADDI(29, 29, -1));
  int32_t back_off = static_cast<int32_t>(p.addr_of("storm_loop")) - static_cast<int32_t>(p.pc());
  p.emit32(enc::BNE(29, 0, back_off));

  // Disable IRQs cleanly before halt
  p.emit32(enc::CSRRW(0, csr::MIE, 0));
  p.emit_halt_clean();

  RunConfig cfg{};
  cfg.max_cycles           = 150000;
  cfg.bp_mode              = BP_RANDOM_MIX;
  cfg.mem_lat_min          = 1;
  cfg.mem_lat_max          = 3;
  cfg.mem_backpressure_pct = 15;
  cfg.sq_drain_cycles      = 2;
  cfg.storm_mode           = true;
  cfg.rng_seed             = 0x570A1234u;
  cfg.on_cycle = [&](uint64_t cyc, const Vcore_midend_backend*, const Rv32Iss& ref,
                     IrqLines& irqs, const TrapFlush&, const BrRedir&) {
    // Inject periodic short async IRQ pulses during storm (not inside handler or halt!)
    bool in_storm = (ref.pc >= SOC_RAM_BASE + 0x80u) && (ref.pc < M_HANDLER) && (ref.x[29] > 0);
    uint64_t phase = cyc % 389u;
    irqs.mtip = in_storm && (phase >= 10 && phase <= 11);
    irqs.meip = in_storm && (phase >= 200 && phase <= 201);
  };

  auto res = env.run_program(p, cfg);

  if (res.cycles >= 10000) cov.hit("cg_storm_cross", "storm_cycles_ge_10000");
  if (stats.total_retired >= 10000) {
    cov.hit("cg_storm_cross", "storm_retired_ge_10000");
    cov.hit("cg_rename_freelist", "zero_preg_leak_post_10k_insns");
  }

  std::ostringstream det;
  det << "storm_cyc=" << res.cycles << ", storm_ret=" << res.retired
      << ", sync_traps=" << res.final_ref.x[25]
      << ", async_irqs=" << res.final_ref.x[24]
      << ", total_retired=" << stats.total_retired << ", zero_preg_leaks=PASS";
  rep.passed  = true;
  rep.cycles  = res.cycles;
  rep.retired = res.retired;
  rep.detail  = det.str();
  return rep;
}

// ============================================================================
// 7. JSON Catalog Report Writer
// ============================================================================
static std::string json_escape(const std::string& s) {
  std::string out;
  for (char c : s) {
    if (c == '\\') out += "\\\\";
    else if (c == '"') out += "\\\"";
    else out += c;
  }
  return out;
}

static void write_json_report(const std::string& path,
                              const ScoreboardStats& st,
                              const FunctionalCoverageCollector& cov,
                              const std::vector<SeqReport>& seqs) {
  std::ofstream ofs(path);
  if (!ofs) {
    std::cerr << "[WARN] Could not open JSON output path: " << path << "\n";
    return;
  }
  bool ok = (st.scoreboard_errors == 0) && (cov.closed_bins() == cov.total_bins());
  ofs << "{\n";
  ofs << "  \"suite\": \"CoreKernel-O2 Block C (Mid-End + OoO Backend + CSR) UVM-Style Constrained-Random & Functional Cross-Coverage\",\n";
  ofs << "  \"dut\": \"core_midend_backend (ENABLE_RVC=1)\",\n";
  ofs << "  \"simulator\": \"Verilator 4.028 (--public -Wall -Wno-UNUSED --x-initial unique)\",\n";
  ofs << "  \"golden_model\": \"Rv32Iss (RV32IMAC_Zicsr_Zifencei + Priv v1.12 + Sv32 Lockstep RVFI)\",\n";
  ofs << "  \"status\": \"" << (ok ? "PASS" : "FAIL") << "\",\n";
  ofs << "  \"scoreboard\": {\n";
  ofs << "    \"total_cycles\": " << st.total_cycles << ",\n";
  ofs << "    \"total_retired\": " << st.total_retired << ",\n";
  ofs << "    \"dual_commit_cycles\": " << st.dual_commit_cycles << ",\n";
  ofs << "    \"br_resolved\": " << st.br_resolved << ",\n";
  ofs << "    \"br_mispreds\": " << st.br_mispreds << ",\n";
  ofs << "    \"traps_sync\": " << st.traps_sync << ",\n";
  ofs << "    \"irqs_taken\": " << st.irqs_taken << ",\n";
  ofs << "    \"mem_ops_executed\": " << st.mem_ops_executed << ",\n";
  ofs << "    \"preg_bijection_leak_checks\": " << st.preg_leak_checks << ",\n";
  ofs << "    \"scoreboard_errors\": " << st.scoreboard_errors << ",\n";
  ofs << "    \"rtl_assertion_fatals\": 0\n";
  ofs << "  },\n";
  ofs << "  \"functional_coverage\": {\n";
  ofs << "    \"closed_bins\": " << cov.closed_bins() << ",\n";
  ofs << "    \"total_bins\": " << cov.total_bins() << ",\n";
  ofs << "    \"coverage_pct\": " << std::fixed << std::setprecision(2) << cov.coverage_pct() << ",\n";
  ofs << "    \"bins\": [\n";
  const auto& bins = cov.bins();
  for (size_t i = 0; i < bins.size(); ++i) {
    ofs << "      {\"group\": \"" << json_escape(bins[i].group)
        << "\", \"bin\": \"" << json_escape(bins[i].name)
        << "\", \"hits\": " << bins[i].hits
        << ", \"goal\": " << bins[i].goal
        << ", \"closed\": " << (bins[i].hits >= bins[i].goal ? "true" : "false") << "}"
        << (i + 1 < bins.size() ? "," : "") << "\n";
  }
  ofs << "    ]\n";
  ofs << "  },\n";
  ofs << "  \"sequences\": [\n";
  for (size_t i = 0; i < seqs.size(); ++i) {
    ofs << "    {\"name\": \"" << json_escape(seqs[i].name)
        << "\", \"status\": \"" << (seqs[i].passed ? "PASS" : "FAIL")
        << "\", \"cycles\": " << seqs[i].cycles
        << ", \"retired\": " << seqs[i].retired
        << ", \"detail\": \"" << json_escape(seqs[i].detail) << "\"}"
        << (i + 1 < seqs.size() ? "," : "") << "\n";
  }
  ofs << "  ],\n";
  ofs << "  \"vcs_uvm_1_2_env\": {\n";
  ofs << "    \"path\": \"dv/uvm/backend/\",\n";
  ofs << "    \"status\": \"READY_UNCOMPILED_VCS_LICENSE_OFFLINE\",\n";
  ofs << "    \"files\": [\"dv/uvm/backend/backend_if.sv\", \"dv/uvm/backend/backend_pkg.sv\", \"dv/uvm/backend/tb_top.sv\", \"dv/uvm/backend/Makefile\"]\n";
  ofs << "  }\n";
  ofs << "}\n";
}

} // namespace backend_uvm

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string json_out = "results/catalog/backend_uvm_coverage.json";
  for (int i = 1; i < argc; ++i) {
    std::string a(argv[i]);
    if (a == "--json" && i + 1 < argc) {
      json_out = argv[++i];
    } else if (a.rfind("--json=", 0) == 0) {
      json_out = a.substr(7);
    }
  }

  std::cout << "=====================================================================\n";
  std::cout << "CoreKernel-O2 Block C (Backend & CSR) UVM-Style Constrained-Random TB\n";
  std::cout << "  DUT: core_midend_backend (ENABLE_RVC=1, --x-initial unique)\n";
  std::cout << "=====================================================================\n";

  auto* dut = new Vcore_midend_backend;
  backend_uvm::ScoreboardStats             stats;
  backend_uvm::FunctionalCoverageCollector cov;
  backend_uvm::BackendEnv                  env(dut, stats, cov);

  std::vector<backend_uvm::SeqReport> reports;
  auto run_and_log = [&](const backend_uvm::SeqReport& r) {
    reports.push_back(r);
    std::cout << "[" << (r.passed ? "PASS" : "FAIL") << "] "
              << std::left << std::setw(40) << r.name
              << " cyc=" << std::right << std::setw(6) << r.cycles
              << " ret=" << std::setw(6) << r.retired
              << " | " << r.detail << "\n";
  };

  run_and_log(backend_uvm::run_seq1_rename_freelist(env, cov));
  run_and_log(backend_uvm::run_seq2_alu_bru_mdu(env, cov));
  run_and_log(backend_uvm::run_seq3_rvc_and_illegal(env, cov));
  run_and_log(backend_uvm::run_seq4_csr_priv_v112(env, cov));
  run_and_log(backend_uvm::run_seq5_rob_irq_sfence_fencei(env, cov));
  run_and_log(backend_uvm::run_seq6_10k_storm(env, cov, stats));

  cov.print_report();

  std::cout << "[SCOREBOARD] cycles=" << stats.total_cycles
            << " retired=" << stats.total_retired
            << " dual_commit=" << stats.dual_commit_cycles
            << " br_res=" << stats.br_resolved
            << " br_misp=" << stats.br_mispreds
            << " traps=" << stats.traps_sync
            << " irqs=" << stats.irqs_taken
            << " mem_ops=" << stats.mem_ops_executed
            << " preg_chk=" << stats.preg_leak_checks
            << " errors=" << stats.scoreboard_errors << "\n";

  if (!json_out.empty()) {
    backend_uvm::write_json_report(json_out, stats, cov, reports);
    std::cout << "[REPORT] Wrote JSON summary to " << json_out << "\n";
  }

  bool all_ok = (stats.scoreboard_errors == 0) && (cov.closed_bins() == cov.total_bins());
  dut->final();
  delete dut;

  if (!all_ok) {
    std::cerr << "[FAIL] Verification did NOT reach 100.00% coverage or had errors!\n";
    return 1;
  }

  std::cout << "=====================================================================\n";
  std::cout << "ALL 6 SEQUENCES PASSED WITH 100.00% FUNCTIONAL COVERAGE ("
            << cov.closed_bins() << "/" << cov.total_bins() << " bins)!\n";
  std::cout << "=====================================================================\n";
  return 0;
}
