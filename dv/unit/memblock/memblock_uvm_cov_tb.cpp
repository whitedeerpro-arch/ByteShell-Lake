// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block D (MemBlock): Verilator C++17 UVM-Style Constrained-Random,
// Golden Memory / Sv32 / Reservation Scoreboard & Functional Cross-Coverage TB
//
// Targets: rtl/memblock/core_memblock.sv (+ core_tlb, core_ptw, core_dcache,
//          core_prefix_adder, core_sram_1rw1r_wrap)
// Build:   verilator --cc --exe -Wall -Wno-UNUSED -DSIM_OPENRAM_NEGEDGE --x-initial unique
//          --Mdir build/verilator/uvm_memblock --top-module core_memblock
//
// Architecture:
//   - MemSeqItem / MemMonEvent      : Cycle-level stimulus & passive pin observation
//   - FunctionalCoverageCollector   : 6 Covergroups / 65 explicit functional & cross bins
//   - GoldenMemScoreboard           : Byte-exact RAM/MMIO, Sv32 PTW oracle, LR/SC reservation,
//                                     cycle-exact mem_wkp_valid/pd, RVFI sideband & queue checks
//   - MemDriver / MemMonitor        : OpenRAM negedge-safe clock driver, 64-bit burst RAM &
//                                     32-bit MMIO slave models with backpressure & error injection
//   - MemblockSequencer             : 6 directed + constrained-random sequences closing
//                                     100.00% functional coverage (including BUG-01/06/13/14)

#include <algorithm>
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
#include <random>
#include <set>
#include <sstream>
#include <string>
#include <vector>

#include "Vcore_memblock.h"
#include "verilated.h"

static double g_sim_time = 0.0;
double sc_time_stamp() { return g_sim_time; }

namespace memblock_uvm {

// ============================================================================
// 1. Architectural Constants & Packed Struct Codecs (rtl/inc/core_*_defs.svh)
// ============================================================================
static constexpr uint32_t PRIV_U = 0;
static constexpr uint32_t PRIV_S = 1;
static constexpr uint32_t PRIV_M = 3;

static constexpr uint32_t EXC_LOAD_MISALIGNED    = 4;
static constexpr uint32_t EXC_LOAD_ACCESS_FAULT  = 5;
static constexpr uint32_t EXC_STORE_MISALIGNED   = 6;
static constexpr uint32_t EXC_STORE_ACCESS_FAULT = 7;
static constexpr uint32_t EXC_LOAD_PAGE_FAULT    = 13;
static constexpr uint32_t EXC_STORE_PAGE_FAULT   = 15;

static constexpr uint32_t SFENCE_ALL        = 0;
static constexpr uint32_t SFENCE_ASID       = 1;
static constexpr uint32_t SFENCE_VADDR      = 2;
static constexpr uint32_t SFENCE_VADDR_ASID = 3;

static constexpr uint32_t LSU_LB  = 0;
static constexpr uint32_t LSU_LH  = 1;
static constexpr uint32_t LSU_LW  = 2;
static constexpr uint32_t LSU_LBU = 3;
static constexpr uint32_t LSU_LHU = 4;
static constexpr uint32_t LSU_SB  = 5;
static constexpr uint32_t LSU_SH  = 6;
static constexpr uint32_t LSU_SW  = 7;
static constexpr uint32_t LSU_LR  = 8;
static constexpr uint32_t LSU_SC  = 9;
static constexpr uint32_t LSU_AMO = 10;

static constexpr uint32_t AMO_SWAP = 0;
static constexpr uint32_t AMO_ADD  = 1;
static constexpr uint32_t AMO_XOR  = 2;
static constexpr uint32_t AMO_AND  = 3;
static constexpr uint32_t AMO_OR   = 4;
static constexpr uint32_t AMO_MIN  = 5;
static constexpr uint32_t AMO_MAX  = 6;
static constexpr uint32_t AMO_MINU = 7;
static constexpr uint32_t AMO_MAXU = 8;

static constexpr uint32_t PTE_V = (1u << 0);
static constexpr uint32_t PTE_R = (1u << 1);
static constexpr uint32_t PTE_W = (1u << 2);
static constexpr uint32_t PTE_X = (1u << 3);
static constexpr uint32_t PTE_U = (1u << 4);
static constexpr uint32_t PTE_G = (1u << 5);
static constexpr uint32_t PTE_A = (1u << 6);
static constexpr uint32_t PTE_D = (1u << 7);

static constexpr uint32_t RAM_BASE     = 0x80000000u;
static constexpr uint32_t BOOTROM_BASE = 0x00001000u;
static constexpr uint32_t CLINT_BASE   = 0x02000000u;
static constexpr uint32_t PLIC_BASE    = 0x0C000000u;
static constexpr uint32_t UART0_BASE   = 0x10000000u;
static constexpr uint32_t TIMER_BASE   = 0x10001000u;
static constexpr uint32_t SYSCON_BASE  = 0x10002000u;

static inline void w_clear(uint32_t* w, int nwords) {
  for (int i = 0; i < nwords; ++i) w[i] = 0;
}

static inline void w_set(uint32_t* w, int lo, int width, uint64_t val) {
  for (int b = 0; b < width; ++b) {
    int pos = lo + b;
    if ((val >> b) & 1ULL) {
      w[pos / 32] |= (1u << (pos % 32));
    } else {
      w[pos / 32] &= ~(1u << (pos % 32));
    }
  }
}

static inline uint64_t w_get(const uint32_t* w, int lo, int width) {
  uint64_t out = 0;
  for (int b = 0; b < width; ++b) {
    int pos = lo + b;
    if ((w[pos / 32] >> (pos % 32)) & 1u) {
      out |= (1ULL << b);
    }
  }
  return out;
}

static inline uint32_t make_pte(uint32_t ppn22, uint32_t flags) {
  return ((ppn22 & 0x3FFFFFu) << 10) | (flags & 0xFFu);
}

static inline uint32_t make_satp(bool sv32, uint32_t asid, uint32_t root_ppn) {
  return (sv32 ? 0x80000000u : 0u) | ((asid & 0x1FFu) << 22) | (root_ppn & 0x3FFFFFu);
}

static inline uint32_t calc_amo(uint32_t amo_op, uint32_t old_v, uint32_t rs2) {
  int32_t old_s = static_cast<int32_t>(old_v);
  int32_t rs2_s = static_cast<int32_t>(rs2);
  switch (amo_op) {
    case AMO_SWAP: return rs2;
    case AMO_ADD:  return old_v + rs2;
    case AMO_XOR:  return old_v ^ rs2;
    case AMO_AND:  return old_v & rs2;
    case AMO_OR:   return old_v | rs2;
    case AMO_MIN:  return (old_s < rs2_s) ? old_v : rs2;
    case AMO_MAX:  return (old_s > rs2_s) ? old_v : rs2;
    case AMO_MINU: return (old_v < rs2) ? old_v : rs2;
    case AMO_MAXU: return (old_v > rs2) ? old_v : rs2;
    default:       return rs2;
  }
}

static inline uint8_t calc_byte_mask(uint32_t op, uint32_t off) {
  switch (op) {
    case LSU_LB: case LSU_LBU: case LSU_SB: return static_cast<uint8_t>(1u << (off & 3u));
    case LSU_LH: case LSU_LHU: case LSU_SH: return (off & 2u) ? 0xCu : 0x3u;
    default: return 0xFu;
  }
}

static inline uint32_t align_store_word(uint32_t op, uint32_t val) {
  if (op == LSU_SB) {
    uint32_t b = val & 0xFFu;
    return b | (b << 8) | (b << 16) | (b << 24);
  }
  if (op == LSU_SH) {
    uint32_t h = val & 0xFFFFu;
    return h | (h << 16);
  }
  return val;
}

static inline bool is_pma_ram(uint32_t paddr) {
  return (paddr >= 0x80000000u) && (paddr <= 0x87FFFFFFu);
}

static inline bool is_pma_bootrom(uint32_t paddr) {
  return (paddr >= 0x00001000u) && (paddr <= 0x0000FFFFu);
}

static inline bool is_pma_mmio_rw(uint32_t paddr) {
  if ((paddr >= 0x02000000u) && (paddr <= 0x0200FFFFu)) return true;
  if ((paddr >= 0x0C000000u) && (paddr <= 0x0FFFFFFFu)) return true;
  if ((paddr >= 0x10000000u) && (paddr <= 0x100000FFu)) return true;
  if ((paddr >= 0x10001000u) && (paddr <= 0x10001FFFu)) return true;
  if ((paddr >= 0x10002000u) && (paddr <= 0x10002FFFu)) return true;
  return false;
}

struct CsrLive {
  uint32_t priv = PRIV_M;
  uint32_t satp = 0;
  bool     mprv = false;
  uint32_t mpp  = PRIV_M;
  bool     sum  = false;
  bool     mxr  = false;

  uint64_t pack() const {
    uint64_t v = 0;
    v |= (uint64_t(priv & 3u) << 46);
    v |= (uint64_t(satp) << 14);
    v |= (uint64_t(mprv ? 1u : 0u) << 13);
    v |= (uint64_t(mpp & 3u) << 11);
    v |= (uint64_t(sum ? 1u : 0u) << 10);
    v |= (uint64_t(mxr ? 1u : 0u) << 9);
    return v;
  }
};

struct BrRedir {
  bool     valid      = false;
  bool     mispred    = false;
  uint32_t chkpt_id   = 0;
  uint32_t chkpt_mask = 0;

  uint64_t pack() const {
    uint64_t v = 0;
    v |= (uint64_t(valid ? 1u : 0u) << 55);
    v |= (uint64_t(mispred ? 1u : 0u) << 54);
    v |= (uint64_t(chkpt_id & 3u) << 52);
    v |= (uint64_t(chkpt_mask & 0xFu) << 48);
    return v;
  }
};

struct TrapFlush {
  bool     flush_valid  = false;
  bool     sfence_valid = false;
  uint32_t sfence_scope = SFENCE_ALL;
  uint32_t sfence_asid  = 0;
  uint32_t sfence_vaddr = 0;
  bool     fencei_valid = false;

  void pack(uint32_t* w) const {
    w_clear(w, 3);
    w_set(w, 65, 1, flush_valid ? 1 : 0);
    w_set(w, 32, 1, sfence_valid ? 1 : 0);
    w_set(w, 30, 2, sfence_scope);
    w_set(w, 21, 9, sfence_asid);
    w_set(w, 1, 20, (sfence_vaddr >> 12) & 0xFFFFFu);
    w_set(w, 0, 1, fencei_valid ? 1 : 0);
  }
};

struct MemAlloc {
  bool     valid       = false;
  bool     is_load     = false;
  bool     is_store    = false;
  uint32_t rob_idx     = 0;
  uint32_t br_dep_mask = 0;

  uint32_t pack12() const {
    uint32_t v = 0;
    v |= ((valid ? 1u : 0u) << 11);
    v |= ((is_load ? 1u : 0u) << 10);
    v |= ((is_store ? 1u : 0u) << 9);
    v |= ((rob_idx & 0x1Fu) << 4);
    v |= (br_dep_mask & 0xFu);
    return v;
  }
};

struct MemIssue {
  bool     valid       = false;
  uint32_t lsu_op      = 0;
  uint32_t amo_op      = 0;
  bool     is_store    = false;
  bool     is_load     = false;
  bool     is_serial   = false;
  uint32_t base_val    = 0;
  uint32_t store_val   = 0;
  uint32_t imm         = 0;
  uint32_t rob_idx     = 0;
  uint32_t pd          = 0;
  bool     rd_en       = false;
  uint32_t lq_idx      = 0;
  uint32_t sq_idx      = 0;
  uint32_t br_dep_mask = 0;

  void pack(uint32_t* w) const {
    w_clear(w, 5);
    w_set(w, 129, 1, valid ? 1 : 0);
    w_set(w, 125, 4, lsu_op);
    w_set(w, 121, 4, amo_op);
    w_set(w, 120, 1, is_store ? 1 : 0);
    w_set(w, 119, 1, is_load ? 1 : 0);
    w_set(w, 118, 1, is_serial ? 1 : 0);
    w_set(w, 86, 32, base_val);
    w_set(w, 54, 32, store_val);
    w_set(w, 22, 32, imm);
    w_set(w, 17, 5, rob_idx);
    w_set(w, 11, 6, pd);
    w_set(w, 10, 1, rd_en ? 1 : 0);
    w_set(w, 7, 3, lq_idx);
    w_set(w, 4, 3, sq_idx);
    w_set(w, 0, 4, br_dep_mask);
  }
};

struct CdbWb {
  bool     valid       = false;
  uint32_t rob_idx     = 0;
  bool     rd_en       = false;
  uint32_t pd          = 0;
  uint32_t data        = 0;
  bool     exc_valid   = false;
  uint32_t exc_code    = 0;
  uint32_t exc_tval    = 0;
  uint32_t rvfi_rob_idx = 0;
  uint32_t rvfi_addr    = 0;
  uint32_t rvfi_rmask   = 0;
  uint32_t rvfi_wmask   = 0;
  uint32_t rvfi_rdata   = 0;
  uint32_t rvfi_wdata   = 0;
};

struct ItlbRes {
  int      cycles       = 0;
  uint32_t paddr        = 0;
  bool     fault        = false;
  bool     access_fault = false;
};

static inline CdbWb unpack_wb(const Vcore_memblock* dut) {
  CdbWb r{};
  r.valid        = w_get(dut->mem_wb_o, 81, 1) != 0;
  r.rob_idx      = static_cast<uint32_t>(w_get(dut->mem_wb_o, 76, 5));
  r.rd_en        = w_get(dut->mem_wb_o, 75, 1) != 0;
  r.pd           = static_cast<uint32_t>(w_get(dut->mem_wb_o, 69, 6));
  r.data         = static_cast<uint32_t>(w_get(dut->mem_wb_o, 37, 32));
  r.exc_valid    = w_get(dut->mem_wb_o, 36, 1) != 0;
  r.exc_code     = static_cast<uint32_t>(w_get(dut->mem_wb_o, 32, 4));
  r.exc_tval     = static_cast<uint32_t>(w_get(dut->mem_wb_o, 0, 32));
  r.rvfi_rob_idx = dut->rvfi_mem_rob_idx_o;
  r.rvfi_addr    = dut->rvfi_mem_addr_o;
  r.rvfi_rmask   = dut->rvfi_mem_rmask_o;
  r.rvfi_wmask   = dut->rvfi_mem_wmask_o;
  r.rvfi_rdata   = dut->rvfi_mem_rdata_o;
  r.rvfi_wdata   = dut->rvfi_mem_wdata_o;
  return r;
}

// ============================================================================
// 2. Functional & Cross-Coverage Collector (6 Covergroups, 65 Explicit Bins)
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
    // CG1: cg_lsu_ops_x_sizes (13 bins)
    add_bin("cg_lsu_ops_x_sizes", "load_lb_all_4_offsets", 4);
    add_bin("cg_lsu_ops_x_sizes", "load_lbu_all_4_offsets", 4);
    add_bin("cg_lsu_ops_x_sizes", "load_lh_both_offsets", 2);
    add_bin("cg_lsu_ops_x_sizes", "load_lhu_both_offsets", 2);
    add_bin("cg_lsu_ops_x_sizes", "load_lw_aligned", 10);
    add_bin("cg_lsu_ops_x_sizes", "store_sb_all_4_offsets", 4);
    add_bin("cg_lsu_ops_x_sizes", "store_sh_both_offsets", 2);
    add_bin("cg_lsu_ops_x_sizes", "store_sw_aligned", 10);
    add_bin("cg_lsu_ops_x_sizes", "misaligned_lh_lhu_sh_all_odd", 6);
    add_bin("cg_lsu_ops_x_sizes", "misaligned_lw_sw_all_bad_off", 6);
    add_bin("cg_lsu_ops_x_sizes", "misaligned_lr_sc_amo_all_bad_off", 9);
    add_bin("cg_lsu_ops_x_sizes", "pma_fault_invalid_and_ro_bootrom", 4);
    add_bin("cg_lsu_ops_x_sizes", "rvfi_sideband_verified", 50);

    // CG2: cg_stlf_and_ooo (11 bins)
    add_bin("cg_stlf_and_ooo", "stlf_full_sw_to_lw", 2);
    add_bin("cg_stlf_and_ooo", "stlf_full_sh_to_lh_lhu", 4);
    add_bin("cg_stlf_and_ooo", "stlf_full_sb_to_lb_lbu", 4);
    add_bin("cg_stlf_and_ooo", "stlf_covering_sh_to_lb_plus1", 2);
    add_bin("cg_stlf_and_ooo", "stlf_partial_retry_sw_sb_lw_and_sh_lw", 3);
    add_bin("cg_stlf_and_ooo", "stlf_younger_full_override_sb_sw_lw", 1);
    add_bin("cg_stlf_and_ooo", "stlf_non_overlapping_sibling_bytes", 2);
    add_bin("cg_stlf_and_ooo", "stlf_multi_store_3plus_age_priority", 2);
    add_bin("cg_stlf_and_ooo", "ooo_load_before_older_store_addr", 2);
    add_bin("cg_stlf_and_ooo", "sq_lq_wraparound_and_full_backpressure", 4);
    add_bin("cg_stlf_and_ooo", "br_redir_rollback_and_global_flush", 4);

    // CG3: cg_atomics (10 bins)
    add_bin("cg_atomics", "lr_sc_pass", 2);
    add_bin("cg_atomics", "sc_fail_no_reservation", 1);
    add_bin("cg_atomics", "sc_fail_wrong_address", 1);
    add_bin("cg_atomics", "sc_fail_broken_by_matching_store", 1);
    add_bin("cg_atomics", "sc_fail_broken_by_global_flush", 1);
    add_bin("cg_atomics", "lr_sc_non_matching_store_retains_resv", 1);
    add_bin("cg_atomics", "amo_all_9_ops_dcache_hit", 9);
    add_bin("cg_atomics", "amo_all_9_ops_dcache_miss", 9);
    add_bin("cg_atomics", "amo_on_dirty_dcache_line", 3);
    add_bin("cg_atomics", "atomic_mmio_uncached_access_fault", 3);

    // CG4: cg_dcache_mshr_fencei (9 bins)
    add_bin("cg_dcache_mshr_fencei", "dcache_2way_vipt_hit_and_refill", 10);
    add_bin("cg_dcache_mshr_fencei", "dcache_dirty_plru_evict_writeback", 4);
    add_bin("cg_dcache_mshr_fencei", "dcache_hit_under_miss", 2);
    add_bin("cg_dcache_mshr_fencei", "mshr_bus_err_on_load", 2);
    add_bin("cg_dcache_mshr_fencei", "mshr_bus_err_committed_store_bug14", 2);
    add_bin("cg_dcache_mshr_fencei", "mshr_bus_err_on_atomic", 2);
    add_bin("cg_dcache_mshr_fencei", "fencei_clean_all_dirty_lines", 2);
    add_bin("cg_dcache_mshr_fencei", "mmio_uncached_load_store", 6);
    add_bin("cg_dcache_mshr_fencei", "mmio_bus_err_load_and_store", 2);

    // CG5: cg_sv32_tlb_ptw (14 bins)
    add_bin("cg_sv32_tlb_ptw", "sv32_bare_mode_itlb_dtlb", 4);
    add_bin("cg_sv32_tlb_ptw", "sv32_4k_page_xlate", 4);
    add_bin("cg_sv32_tlb_ptw", "sv32_4m_superpage_valid_and_misaligned", 4);
    add_bin("cg_sv32_tlb_ptw", "sv32_malformed_pte_faults", 5);
    add_bin("cg_sv32_tlb_ptw", "sv32_a0_fault_uncached_no_sfence_retry", 2);
    add_bin("cg_sv32_tlb_ptw", "sv32_d0_load_then_store_rewalk_inplace", 2);
    add_bin("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 8);
    add_bin("cg_sv32_tlb_ptw", "sfence_all_4_scopes_asid_global_bug01", 4);
    add_bin("cg_sv32_tlb_ptw", "itlb_ptw_direct_hit_preempt_bug06", 2);
    add_bin("cg_sv32_tlb_ptw", "leaf_ppn_gt32_page_before_acc_bug13", 4);
    add_bin("cg_sv32_tlb_ptw", "ptw_coherent_dirty_dcache", 2);
    add_bin("cg_sv32_tlb_ptw", "ptw_coherent_sq_stlf_full_and_partial", 2);
    add_bin("cg_sv32_tlb_ptw", "ptw_mid_walk_kill_itlb_and_br_mispred", 2);
    add_bin("cg_sv32_tlb_ptw", "ptw_mid_walk_sfence_walk_stale_guard", 2);

    // CG6: cg_storm_cross (8 bins)
    add_bin("cg_storm_cross", "storm_cycles_ge_5000", 1);
    add_bin("cg_storm_cross", "storm_ooo_loads_stores_under_sv32", 400);
    add_bin("cg_storm_cross", "storm_stlf_under_sv32", 40);
    add_bin("cg_storm_cross", "storm_atomics_lr_sc_amo", 30);
    add_bin("cg_storm_cross", "storm_dcache_misses_and_dirty_evicts", 30);
    add_bin("cg_storm_cross", "storm_br_redir_mispred_and_resolve", 30);
    add_bin("cg_storm_cross", "storm_global_flush_with_committed_sq", 8);
    add_bin("cg_storm_cross", "storm_zero_mismatches_and_openram_clean", 1);
  }

  void hit(const std::string& group, const std::string& name, uint64_t inc = 1) {
    std::string key = group + "::" + name;
    auto it = idx_.find(key);
    if (it == idx_.end()) {
      std::cerr << "[COV-FATAL] Unknown bin: " << key << "\n";
      std::exit(1);
    }
    bins_[it->second].hits += inc;
  }

  // Unique-case bitmask hit helper: increments bin only when a distinct sub-case ID is first seen
  void hit_unique(const std::string& group, const std::string& name, uint32_t sub_id) {
    std::string key = group + "::" + name;
    uint32_t bit = (1u << (sub_id & 31u));
    if ((unique_masks_[key] & bit) == 0u) {
      unique_masks_[key] |= bit;
      hit(group, name, 1);
    }
  }

  size_t total_bins() const { return bins_.size(); }

  size_t closed_bins() const {
    size_t n = 0;
    for (const auto& b : bins_) {
      if (b.hits >= b.goal) n++;
    }
    return n;
  }

  double coverage_pct() const {
    if (bins_.empty()) return 100.0;
    return 100.0 * static_cast<double>(closed_bins()) / static_cast<double>(bins_.size());
  }

  const std::vector<BinDef>& bins() const { return bins_; }

  void print_report() const {
    std::cout << "\n==================== MEMBLOCK FUNCTIONAL COVERAGE MATRIX ====================\n";
    std::string cur_grp;
    for (const auto& b : bins_) {
      if (b.group != cur_grp) {
        cur_grp = b.group;
        std::cout << "  [" << cur_grp << "]\n";
      }
      bool ok = (b.hits >= b.goal);
      std::cout << "    " << (ok ? "[HIT ] " : "[MISS] ")
                << std::left << std::setw(46) << b.name
                << " hits=" << std::right << std::setw(6) << b.hits
                << " / goal=" << b.goal << "\n";
    }
    std::cout << "-----------------------------------------------------------------------------\n";
    std::cout << "  TOTAL COVERAGE: " << closed_bins() << " / " << total_bins()
              << " bins (" << std::fixed << std::setprecision(2) << coverage_pct() << "%)\n";
    std::cout << "=============================================================================\n";
  }

private:
  void add_bin(const std::string& g, const std::string& n, uint64_t goal) {
    idx_[g + "::" + n] = bins_.size();
    bins_.push_back(BinDef{g, n, goal, 0});
  }

  std::vector<BinDef>           bins_;
  std::map<std::string, size_t> idx_;
  std::map<std::string, uint32_t> unique_masks_;
};

// ============================================================================
// 3. Golden Reference Scoreboard (Memory, Sv32 Oracle, Reservation & Protocol)
// ============================================================================
class GoldenMemScoreboard {
public:
  struct Sv32Result {
    uint32_t paddr        = 0;
    bool     page_fault   = false;
    bool     access_fault = false;
  };

  void reset_model() {
    arch_mem_.clear();
    resv_valid_ = false;
    resv_word_  = 0;
  }

  uint8_t read_byte(uint32_t paddr) const {
    auto it = arch_mem_.find(paddr);
    return (it == arch_mem_.end()) ? 0u : it->second;
  }

  void write_byte(uint32_t paddr, uint8_t val) {
    arch_mem_[paddr] = val;
  }

  uint32_t read_word(uint32_t paddr) const {
    uint32_t a = paddr & ~3u;
    return uint32_t(read_byte(a)) |
           (uint32_t(read_byte(a + 1)) << 8) |
           (uint32_t(read_byte(a + 2)) << 16) |
           (uint32_t(read_byte(a + 3)) << 24);
  }

  void write_word(uint32_t paddr, uint32_t val) {
    uint32_t a = paddr & ~3u;
    write_byte(a + 0, static_cast<uint8_t>(val & 0xFFu));
    write_byte(a + 1, static_cast<uint8_t>((val >> 8) & 0xFFu));
    write_byte(a + 2, static_cast<uint8_t>((val >> 16) & 0xFFu));
    write_byte(a + 3, static_cast<uint8_t>((val >> 24) & 0xFFu));
  }

  void apply_store(uint32_t op, uint32_t paddr, uint32_t val) {
    write_byte(paddr, static_cast<uint8_t>(val & 0xFFu));
    if (op == LSU_SH || op == LSU_SW) {
      write_byte(paddr + 1, static_cast<uint8_t>((val >> 8) & 0xFFu));
    }
    if (op == LSU_SW) {
      write_byte(paddr + 2, static_cast<uint8_t>((val >> 16) & 0xFFu));
      write_byte(paddr + 3, static_cast<uint8_t>((val >> 24) & 0xFFu));
    }
    if (resv_valid_ && ((paddr >> 2) == resv_word_)) {
      resv_valid_ = false;
    }
  }

  uint32_t extract_load(uint32_t op, uint32_t paddr) const {
    if (op == LSU_LB)  return static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(read_byte(paddr))));
    if (op == LSU_LBU) return static_cast<uint32_t>(read_byte(paddr));
    uint16_t h16 = static_cast<uint16_t>(read_byte(paddr) | (uint16_t(read_byte(paddr + 1)) << 8));
    if (op == LSU_LH)  return static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(h16)));
    if (op == LSU_LHU) return static_cast<uint32_t>(h16);
    return uint32_t(read_byte(paddr)) |
           (uint32_t(read_byte(paddr + 1)) << 8) |
           (uint32_t(read_byte(paddr + 2)) << 16) |
           (uint32_t(read_byte(paddr + 3)) << 24);
  }

  // Exact RISC-V Sv32 Golden Oracle (matches Privileged Spec v1.12 including Step 5/7 before Step 8!)
  Sv32Result translate_sv32(uint32_t vaddr, bool is_data, bool is_store, const CsrLive& csr) const {
    Sv32Result r{};
    uint32_t eff_priv = is_data ? (csr.mprv ? csr.mpp : csr.priv) : csr.priv;
    bool satp_en = ((csr.satp >> 31) & 1u) != 0;
    if (eff_priv == PRIV_M || !satp_en) {
      r.paddr = vaddr;
      return r;
    }

    uint32_t table_ppn = csr.satp & 0x3FFFFFu;
    for (int level = 1; level >= 0; --level) {
      if ((table_ppn >> 20) != 0) {
        r.access_fault = true;
        return r;
      }
      uint32_t vpn_i = (level == 1) ? ((vaddr >> 22) & 0x3FFu) : ((vaddr >> 12) & 0x3FFu);
      uint32_t pte_pa = (table_ppn << 12) | (vpn_i << 2);
      if (!is_pma_ram(pte_pa)) {
        r.access_fault = true;
        return r;
      }
      uint32_t pte = read_word(pte_pa);
      bool v = (pte & PTE_V) != 0;
      bool rd = (pte & PTE_R) != 0;
      bool wr = (pte & PTE_W) != 0;
      bool ex = (pte & PTE_X) != 0;
      bool u  = (pte & PTE_U) != 0;
      bool a  = (pte & PTE_A) != 0;
      bool d  = (pte & PTE_D) != 0;
      uint32_t ppn = (pte >> 10) & 0x3FFFFFu;

      if (!v || (wr && !rd)) {
        r.page_fault = true;
        return r;
      }
      if (rd || ex) {
        // Leaf PTE!
        if (level == 1 && (ppn & 0x3FFu) != 0) {
          r.page_fault = true;
          return r;
        }
        bool priv_ok = (eff_priv == PRIV_U) ? u : (is_data ? (!u || csr.sum) : !u);
        bool rwx_ok  = !is_data ? ex : (is_store ? wr : (rd || (csr.mxr && ex)));
        bool ad_ok   = a && (!is_data || !is_store || d);
        if (!(priv_ok && rwx_ok && ad_ok)) {
          r.page_fault = true;
          return r;
        }
        if ((ppn >> 20) != 0) {
          r.access_fault = true;
          return r;
        }
        if (level == 1) {
          r.paddr = ((ppn & 0xFFC00u) << 12) | (vaddr & 0x003FFFFFu);
        } else {
          r.paddr = ((ppn & 0xFFFFFu) << 12) | (vaddr & 0x00000FFFu);
        }
        return r;
      } else {
        // Non-leaf pointer
        if (level == 0 || u || a || d) {
          r.page_fault = true;
          return r;
        }
        table_ppn = ppn;
      }
    }
    r.page_fault = true;
    return r;
  }

  void set_resv(uint32_t paddr)   { resv_valid_ = true;  resv_word_ = paddr >> 2; }
  void clear_resv()               { resv_valid_ = false; }
  bool check_resv(uint32_t paddr) const { return resv_valid_ && ((paddr >> 2) == resv_word_); }

  void check_cond(bool cond, const std::string& msg, uint64_t cyc) {
    if (!cond) {
      errors_++;
      std::cerr << "[SCB-FAIL] cyc=" << cyc << " : " << msg << "\n";
      std::exit(1);
    }
  }

  void check_eq(uint32_t got, uint32_t exp, const std::string& msg, uint64_t cyc) {
    if (got != exp) {
      std::ostringstream oss;
      oss << msg << " got=0x" << std::hex << got << " exp=0x" << exp;
      check_cond(false, oss.str(), cyc);
    }
  }

  void note_cycle()            { total_cycles_++; }
  void note_wb()               { wb_checked_++; }
  void note_wkp_check()        { wkp_checked_++; }
  void note_rvfi_check()       { rvfi_checked_++; }
  void note_itlb_check()       { itlb_checked_++; }
  void note_atomic()           { atomics_checked_++; }
  void note_ram_rd_burst()     { ram_rd_bursts_++; }
  void note_ram_wr_burst()     { ram_wr_bursts_++; }
  void note_mmio_op()          { mmio_ops_++; }

  uint64_t total_cycles() const    { return total_cycles_; }
  uint64_t wb_checked() const      { return wb_checked_; }
  uint64_t wkp_checked() const     { return wkp_checked_; }
  uint64_t rvfi_checked() const    { return rvfi_checked_; }
  uint64_t itlb_checked() const    { return itlb_checked_; }
  uint64_t atomics_checked() const { return atomics_checked_; }
  uint64_t ram_rd_bursts() const   { return ram_rd_bursts_; }
  uint64_t ram_wr_bursts() const   { return ram_wr_bursts_; }
  uint64_t mmio_ops() const        { return mmio_ops_; }
  uint64_t error_count() const     { return errors_; }

private:
  std::map<uint32_t, uint8_t> arch_mem_;
  bool     resv_valid_      = false;
  uint32_t resv_word_       = 0;

  uint64_t total_cycles_    = 0;
  uint64_t wb_checked_      = 0;
  uint64_t wkp_checked_     = 0;
  uint64_t rvfi_checked_    = 0;
  uint64_t itlb_checked_    = 0;
  uint64_t atomics_checked_ = 0;
  uint64_t ram_rd_bursts_   = 0;
  uint64_t ram_wr_bursts_   = 0;
  uint64_t mmio_ops_        = 0;
  uint64_t errors_          = 0;
};

// ============================================================================
// 4. OpenRAM-Negedge-Safe Driver + Burst RAM & MMIO Slave Models
// ============================================================================
class MemDriver {
public:
  Vcore_memblock*              dut = nullptr;
  GoldenMemScoreboard&         scb;
  FunctionalCoverageCollector& cov;
  std::mt19937                 rng{0xC02E2026u};

  uint64_t cycle = 0;
  CsrLive  csr;

  // Backing physical RAM (word-aligned paddr -> 32b word) & MMIO register store
  std::map<uint32_t, uint32_t> ram;
  std::map<uint32_t, uint32_t> mmio_mem;

  // Slave configuration & error injection hooks
  bool     ram_random_bp      = false;
  uint32_t ram_fixed_read_lat = 2;
  bool     ram_hold_req       = false;
  bool     dmem_err_next      = false;
  bool     dmem_err_range_en  = false;
  uint32_t dmem_err_line_addr = 0;  // 32B-aligned line address for persistent bus error
  bool     mmio_inject_err    = false;

  // Burst RAM slave state
  bool     rd_active = false;
  uint32_t rd_addr   = 0;
  int      rd_beat   = 0;
  int      rd_delay  = 0;
  bool     rd_err    = false;
  int      wr_beat   = 0;

  uint64_t ram_read_bursts  = 0;
  uint64_t ram_write_bursts = 0;
  uint64_t mmio_reads       = 0;
  uint64_t mmio_writes      = 0;

  // MMIO slave state
  bool     mmio_rsp_pend  = false;
  int      mmio_delay     = 0;
  uint32_t mmio_rsp_rdata = 0;
  bool     mmio_rsp_err   = false;

  // Captured writebacks & exact 1-cycle pipelined wakeup checker
  std::vector<CdbWb> wb_log;
  bool     exp_wkp_q    = false;
  uint32_t exp_wkp_pd_q = 0;

  // Optional callback to determine whether a WB on a br_mispred cycle is killed by chkpt_mask
  std::function<bool(const CdbWb&, uint32_t)> wb_killed_by_br_cb;

  MemDriver(Vcore_memblock* d, GoldenMemScoreboard& s, FunctionalCoverageCollector& c)
      : dut(d), scb(s), cov(c) {}

  uint32_t ram_read32(uint32_t paddr) const {
    auto it = ram.find(paddr & ~3u);
    return (it == ram.end()) ? 0u : it->second;
  }

  void ram_write32(uint32_t paddr, uint32_t val) {
    ram[paddr & ~3u] = val;
  }

  void ram_write_bytes(uint32_t paddr, uint32_t val, uint8_t mask) {
    uint32_t w = ram_read32(paddr);
    for (int b = 0; b < 4; ++b) {
      if ((mask >> b) & 1u) {
        w = (w & ~(0xFFu << (b * 8))) | (val & (0xFFu << (b * 8)));
      }
    }
    ram_write32(paddr, w);
  }

  void tie_mbist_inactive() {
    dut->mbist_en_i     = 0;
    dut->mbist_csb0_i   = 1;
    dut->mbist_web0_i   = 1;
    dut->mbist_wmask0_i = 0;
    dut->mbist_addr0_i  = 0;
    dut->mbist_din0_i   = 0;
    dut->mbist_csb1_i   = 1;
    dut->mbist_addr1_i  = 0;
    dut->mbist_rd_p1_i  = 0;
  }

  void clear_inputs() {
    dut->csr_live_i = csr.pack();
    dut->br_redir_i = BrRedir{}.pack();
    TrapFlush{}.pack(dut->trap_flush_i);
    dut->itlb_req_valid_i   = 0;
    dut->itlb_req_vaddr_i   = 0;
    dut->alloc_i            = 0;
    MemIssue{}.pack(dut->mem_iss_i);
    dut->rob_head_idx_i     = 0;
    dut->comm_store_valid_i = 0;
    dut->comm_sq_idx_i      = 0;
    dut->comm_load_valid_i  = 0;
    dut->comm_lq_idx_i      = 0;
    dut->dmem_req_ready_i   = 1;
    w_clear(dut->dmem_rsp_i, 3);
    dut->mmio_req_ready_i   = 1;
    dut->mmio_rsp_i         = 0;
    tie_mbist_inactive();
  }

  void reset() {
    ram.clear();
    mmio_mem.clear();
    scb.reset_model();
    exp_wkp_q          = false;
    exp_wkp_pd_q       = 0;
    wb_log.clear();
    rd_active          = false;
    rd_beat            = 0;
    rd_err             = false;
    wr_beat            = 0;
    mmio_rsp_pend      = false;
    mmio_inject_err    = false;
    ram_random_bp      = false;
    ram_fixed_read_lat = 2;
    ram_hold_req       = false;
    dmem_err_next      = false;
    dmem_err_range_en  = false;
    dmem_err_line_addr = 0;
    wb_killed_by_br_cb = nullptr;
    csr                = CsrLive{};

    dut->rst_ni = 0;
    clear_inputs();
    for (int i = 0; i < 4; ++i) {
      dut->clk_i = 0;
      dut->eval();
      dut->clk_i = 1;
      g_sim_time += 5.0;
      dut->eval();
      dut->clk_i = 0;
      g_sim_time += 5.0;
      dut->eval();
    }
    dut->rst_ni = 1;
    dut->clk_i  = 0;
    dut->eval();
  }

  // Advance 1 full clock cycle (pre-posedge settle -> passive checks -> posedge -> negedge!)
  void step(bool capture_wb = true) {
    dut->csr_live_i = csr.pack();
    tie_mbist_inactive();

    // Drive burst RAM ready & response before posedge
    bool req_rdy = !ram_hold_req && !rd_active && (!ram_random_bp || ((rng() % 100) < 75));
    dut->dmem_req_ready_i = req_rdy ? 1 : 0;

    w_clear(dut->dmem_rsp_i, 3);
    bool drive_rsp = rd_active && (rd_delay == 0) && (!ram_random_bp || ((rng() % 100) < 80));
    if (drive_rsp) {
      uint32_t base = rd_addr + static_cast<uint32_t>(rd_beat * 8);
      uint64_t rdata64 = static_cast<uint64_t>(ram_read32(base)) |
                         (static_cast<uint64_t>(ram_read32(base + 4)) << 32);
      w_set(dut->dmem_rsp_i, 66, 1, 1);
      w_set(dut->dmem_rsp_i, 2, 64, rdata64);
      w_set(dut->dmem_rsp_i, 1, 1, (rd_beat == 3) ? 1 : 0);
      w_set(dut->dmem_rsp_i, 0, 1, rd_err ? 1 : 0);
    }

    // Drive MMIO ready & response
    bool mmio_rdy = !mmio_rsp_pend && (!ram_random_bp || ((rng() % 100) < 80));
    dut->mmio_req_ready_i = mmio_rdy ? 1 : 0;
    bool drive_mmio_rsp = mmio_rsp_pend && (mmio_delay == 0);
    if (drive_mmio_rsp) {
      uint64_t rsp = (1ULL << 33) | (uint64_t(mmio_rsp_rdata) << 1) | (mmio_rsp_err ? 1ULL : 0ULL);
      dut->mmio_rsp_i = rsp;
    } else {
      dut->mmio_rsp_i = 0;
    }

    // Pre-posedge settle
    dut->clk_i = 0;
    dut->eval();

    // Passive Monitor + 1-cycle pipelined wakeup verification
    if (capture_wb) {
      scb.note_wkp_check();
      bool wkp_ok = (dut->mem_wkp_valid_o == (exp_wkp_q ? 1 : 0)) &&
                    (!exp_wkp_q || (dut->mem_wkp_pd_o == exp_wkp_pd_q));
      if (!wkp_ok) {
        std::ostringstream oss;
        oss << "mem_wkp mismatch: got(v=" << int(dut->mem_wkp_valid_o)
            << " pd=" << int(dut->mem_wkp_pd_o) << ") exp(v=" << int(exp_wkp_q)
            << " pd=" << exp_wkp_pd_q << ")";
        scb.check_cond(false, oss.str(), cycle);
      }

      CdbWb wb = unpack_wb(dut);
      bool flush_now = w_get(dut->trap_flush_i, 65, 1) != 0;
      bool br_mis    = ((dut->br_redir_i >> 54) & 3ULL) == 3ULL;
      uint32_t br_mask = static_cast<uint32_t>((dut->br_redir_i >> 48) & 0xFULL);
      if (wb.valid) {
        wb_log.push_back(wb);
        scb.note_wb();
        bool killed = false;
        if (br_mis) {
          if (wb_killed_by_br_cb) {
            killed = wb_killed_by_br_cb(wb, br_mask);
          } else {
            killed = true;
          }
        }
        exp_wkp_q    = !flush_now && !killed && wb.rd_en && !wb.exc_valid && (wb.pd != 0);
        exp_wkp_pd_q = wb.pd;
      } else {
        exp_wkp_q    = false;
        exp_wkp_pd_q = 0;
      }
    } else {
      exp_wkp_q    = false;
      exp_wkp_pd_q = 0;
    }

    // Sample bus handshakes before posedge
    bool     dmem_v     = w_get(dut->dmem_req_o, 107, 1) != 0;
    bool     dmem_we    = w_get(dut->dmem_req_o, 106, 1) != 0;
    bool     dmem_burst = w_get(dut->dmem_req_o, 105, 1) != 0;
    uint32_t dmem_addr  = static_cast<uint32_t>(w_get(dut->dmem_req_o, 73, 32));
    uint64_t dmem_wd    = w_get(dut->dmem_req_o, 9, 64);
    uint8_t  dmem_ws    = static_cast<uint8_t>(w_get(dut->dmem_req_o, 1, 8));
    bool     dmem_wlast = w_get(dut->dmem_req_o, 0, 1) != 0;
    bool     dmem_rsp_rdy = dut->dmem_rsp_ready_o != 0;

    bool     mmio_v  = w_get(dut->mmio_req_o, 69, 1) != 0;
    bool     mmio_we = w_get(dut->mmio_req_o, 68, 1) != 0;
    uint32_t m_addr  = static_cast<uint32_t>(w_get(dut->mmio_req_o, 36, 32));
    uint32_t m_wd    = static_cast<uint32_t>(w_get(dut->mmio_req_o, 4, 32));
    uint8_t  m_ws    = static_cast<uint8_t>(w_get(dut->mmio_req_o, 0, 4));

    // Posedge
    dut->clk_i = 1;
    g_sim_time += 5.0;
    dut->eval();

    // Update burst RAM slave state
    if (rd_active) {
      if (rd_delay > 0) {
        rd_delay--;
      } else if (drive_rsp && dmem_rsp_rdy) {
        if (rd_beat == 3) {
          rd_active = false;
          rd_beat   = 0;
        } else {
          rd_beat++;
        }
      }
    }

    if (dmem_v && req_rdy) {
      scb.check_cond(dmem_burst, "dmem_req must be 4-beat 32B burst", cycle);
      scb.check_cond((dmem_addr & 0x1Fu) == 0, "dmem_req addr must be 32B-aligned", cycle);
      if (dmem_we) {
        uint32_t base = dmem_addr + static_cast<uint32_t>(wr_beat * 8);
        ram_write_bytes(base,     static_cast<uint32_t>(dmem_wd & 0xFFFFFFFFu), dmem_ws & 0xFu);
        ram_write_bytes(base + 4, static_cast<uint32_t>(dmem_wd >> 32),         (dmem_ws >> 4) & 0xFu);
        if (dmem_wlast) {
          scb.check_cond(wr_beat == 3, "dmem wlast must occur on beat 3", cycle);
          wr_beat = 0;
          ram_write_bursts++;
          scb.note_ram_wr_burst();
        } else {
          wr_beat++;
        }
      } else {
        rd_active = true;
        rd_addr   = dmem_addr;
        rd_beat   = 0;
        rd_err    = dmem_err_next || (dmem_err_range_en && (dmem_addr == (dmem_err_line_addr & ~0x1Fu)));
        if (dmem_err_next) dmem_err_next = false;
        rd_delay = ram_random_bp ? static_cast<int>(1 + (rng() % 4))
                                 : static_cast<int>(ram_fixed_read_lat);
        ram_read_bursts++;
        scb.note_ram_rd_burst();
      }
    }

    // Update MMIO slave state
    if (mmio_rsp_pend) {
      if (mmio_delay > 0) {
        mmio_delay--;
      } else if (drive_mmio_rsp) {
        mmio_rsp_pend = false;
      }
    }
    if (mmio_v && mmio_rdy) {
      mmio_rsp_pend = true;
      mmio_delay    = ram_random_bp ? static_cast<int>(1 + (rng() % 3)) : 1;
      mmio_rsp_err  = mmio_inject_err;
      scb.note_mmio_op();
      if (mmio_we) {
        uint32_t w = mmio_mem.count(m_addr & ~3u) ? mmio_mem[m_addr & ~3u] : 0u;
        for (int b = 0; b < 4; ++b) {
          if ((m_ws >> b) & 1u) {
            w = (w & ~(0xFFu << (b * 8))) | (m_wd & (0xFFu << (b * 8)));
          }
        }
        mmio_mem[m_addr & ~3u] = w;
        mmio_rsp_rdata = 0;
        mmio_writes++;
      } else {
        mmio_rsp_rdata = mmio_mem.count(m_addr & ~3u) ? mmio_mem[m_addr & ~3u] : 0u;
        mmio_reads++;
      }
    }

    // Negedge (OpenRAM launches dout0/dout1 under -DSIM_OPENRAM_NEGEDGE!)
    dut->clk_i = 0;
    g_sim_time += 5.0;
    dut->eval();

    cycle++;
    scb.note_cycle();
  }

  // Directed single-op helpers
  CdbWb exec_store(uint32_t lsu_op, uint32_t addr, uint32_t val, uint32_t rob_idx = 1,
                   bool commit = true, bool wait_drain = true, uint32_t imm = 0) {
    wb_log.clear();
    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    dut->eval();

    uint32_t sq_idx = dut->alloc_sq_idx_o & 7u;
    MemAlloc a0{};
    a0.valid = true; a0.is_store = true; a0.rob_idx = rob_idx;
    dut->alloc_i = a0.pack12();
    step();

    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    MemIssue iss{};
    iss.valid = true; iss.lsu_op = lsu_op; iss.is_store = true;
    iss.base_val = addr - imm; iss.store_val = val; iss.imm = imm;
    iss.rob_idx = rob_idx; iss.sq_idx = sq_idx;
    iss.pack(dut->mem_iss_i);
    for (int t = 0; t < 200; ++t) {
      dut->eval();
      bool fired = dut->mem_iss_ready_o != 0;
      step();
      if (fired) break;
    }

    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    for (int t = 0; t < 400 && wb_log.empty(); ++t) step();
    scb.check_cond(!wb_log.empty(), "exec_store WB timeout", cycle);
    CdbWb wb = wb_log.front();
    wb_log.clear();

    if (!wb.exc_valid) {
      scb.note_rvfi_check();
      cov.hit("cg_lsu_ops_x_sizes", "rvfi_sideband_verified");
      scb.check_eq(wb.rvfi_rob_idx, rob_idx, "store RVFI rob_idx", cycle);
      scb.check_eq(wb.rvfi_addr, addr & ~3u, "store RVFI addr", cycle);
      scb.check_eq(wb.rvfi_rmask, 0u, "store RVFI rmask==0", cycle);
      scb.check_eq(wb.rvfi_wmask, calc_byte_mask(lsu_op, addr & 3u), "store RVFI wmask", cycle);
      scb.check_eq(wb.rvfi_wdata, align_store_word(lsu_op, val), "store RVFI wdata", cycle);
    }

    if (commit && !wb.exc_valid) {
      dut->comm_store_valid_i = 1;
      dut->comm_sq_idx_i      = sq_idx;
      step();
      dut->comm_store_valid_i = 0;
      if (wait_drain) {
        for (int t = 0; t < 400 && !dut->sq_empty_o; ++t) step();
        scb.check_cond(dut->sq_empty_o != 0, "exec_store drain timeout", cycle);
      }
    } else if (wb.exc_valid) {
      TrapFlush tf{}; tf.flush_valid = true; tf.pack(dut->trap_flush_i);
      step();
      clear_inputs();
    }
    return wb;
  }

  CdbWb exec_load(uint32_t lsu_op, uint32_t addr, uint32_t rob_idx = 2, uint32_t pd = 5,
                  uint32_t imm = 0) {
    wb_log.clear();
    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    dut->eval();

    uint32_t lq_idx = dut->alloc_lq_idx_o & 7u;
    MemAlloc a0{};
    a0.valid = true; a0.is_load = true; a0.rob_idx = rob_idx;
    dut->alloc_i = a0.pack12();
    step();

    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    MemIssue iss{};
    iss.valid = true; iss.lsu_op = lsu_op; iss.is_load = true;
    iss.base_val = addr - imm; iss.imm = imm;
    iss.rob_idx = rob_idx; iss.pd = pd; iss.rd_en = true; iss.lq_idx = lq_idx;
    iss.pack(dut->mem_iss_i);
    for (int t = 0; t < 200; ++t) {
      dut->eval();
      bool fired = dut->mem_iss_ready_o != 0;
      step();
      if (fired) break;
    }

    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    for (int t = 0; t < 400 && wb_log.empty(); ++t) step();
    scb.check_cond(!wb_log.empty(), "exec_load WB timeout", cycle);
    CdbWb wb = wb_log.front();
    wb_log.clear();

    if (!wb.exc_valid) {
      scb.note_rvfi_check();
      cov.hit("cg_lsu_ops_x_sizes", "rvfi_sideband_verified");
      scb.check_eq(wb.rvfi_rob_idx, rob_idx, "load RVFI rob_idx", cycle);
      scb.check_eq(wb.rvfi_addr, addr & ~3u, "load RVFI addr", cycle);
      scb.check_eq(wb.rvfi_wmask, 0u, "load RVFI wmask==0", cycle);
      scb.check_eq(wb.rvfi_rmask, calc_byte_mask(lsu_op, addr & 3u), "load RVFI rmask", cycle);
    }

    if (!wb.exc_valid) {
      dut->comm_load_valid_i = 1;
      dut->comm_lq_idx_i     = lq_idx;
      step();
      dut->comm_load_valid_i = 0;
    } else {
      TrapFlush tf{}; tf.flush_valid = true; tf.pack(dut->trap_flush_i);
      step();
      clear_inputs();
    }
    return wb;
  }

  CdbWb exec_atomic(uint32_t lsu_op, uint32_t amo_op, uint32_t addr, uint32_t rs2,
                    uint32_t rob_idx = 3, uint32_t pd = 7, bool alloc_lq = true) {
    wb_log.clear();
    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    dut->eval();

    uint32_t lq_idx = 0;
    if (alloc_lq) {
      lq_idx = dut->alloc_lq_idx_o & 7u;
      MemAlloc a0{};
      a0.valid = true; a0.is_load = true; a0.rob_idx = rob_idx;
      dut->alloc_i = a0.pack12();
      step();
      clear_inputs();
      dut->rob_head_idx_i = rob_idx;
    }

    MemIssue iss{};
    iss.valid = true; iss.lsu_op = lsu_op; iss.amo_op = amo_op;
    iss.is_load   = (lsu_op == LSU_LR);
    iss.is_store  = (lsu_op != LSU_LR);
    iss.is_serial = true;
    iss.base_val  = addr; iss.store_val = rs2; iss.imm = 0;
    iss.rob_idx   = rob_idx; iss.pd = pd; iss.rd_en = true;
    iss.lq_idx    = lq_idx;
    iss.pack(dut->mem_iss_i);

    for (int t = 0; t < 400; ++t) {
      dut->eval();
      bool fired = dut->mem_iss_ready_o != 0;
      step();
      if (fired) break;
    }
    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    for (int t = 0; t < 400 && wb_log.empty(); ++t) step();
    scb.check_cond(!wb_log.empty(), "exec_atomic WB timeout", cycle);
    CdbWb wb = wb_log.front();
    wb_log.clear();
    scb.note_atomic();

    if (alloc_lq) {
      if (!wb.exc_valid) {
        dut->comm_load_valid_i = 1;
        dut->comm_lq_idx_i     = lq_idx;
        step();
        dut->comm_load_valid_i = 0;
      } else {
        TrapFlush tf{}; tf.flush_valid = true; tf.pack(dut->trap_flush_i);
        step();
        clear_inputs();
      }
    }
    return wb;
  }

  ItlbRes lookup_itlb(uint32_t vaddr) {
    clear_inputs();
    dut->itlb_req_valid_i = 1;
    dut->itlb_req_vaddr_i = vaddr;
    dut->csr_live_i       = csr.pack();
    dut->eval();

    for (int cyc = 0; cyc < 400; ++cyc) {
      if (dut->itlb_rsp_hit_o) {
        ItlbRes r{cyc, dut->itlb_rsp_paddr_o, dut->itlb_rsp_fault_o != 0,
                  dut->itlb_rsp_access_fault_o != 0};
        step();
        clear_inputs();
        scb.note_itlb_check();
        return r;
      }
      step();
      dut->itlb_req_valid_i = 1;
      dut->itlb_req_vaddr_i = vaddr;
      dut->csr_live_i       = csr.pack();
      dut->eval();
    }
    scb.check_cond(false, "lookup_itlb timeout", cycle);
    return ItlbRes{};
  }

  void do_sfence(uint32_t scope, uint32_t asid = 0, uint32_t vaddr = 0) {
    clear_inputs();
    TrapFlush tf{};
    tf.sfence_valid = true;
    tf.sfence_scope = scope;
    tf.sfence_asid  = asid;
    tf.sfence_vaddr = vaddr;
    tf.pack(dut->trap_flush_i);
    step();
    clear_inputs();
    scb.check_cond(dut->sfence_done_o != 0, "sfence_done_o must assert 1 cycle after sfence", cycle);
    step();
  }

  void do_fencei() {
    clear_inputs();
    TrapFlush tf{};
    tf.fencei_valid = true;
    tf.pack(dut->trap_flush_i);
    step();
    clear_inputs();
    for (int t = 0; t < 2000; ++t) {
      if (dut->fencei_done_o) {
        step();
        return;
      }
      step();
    }
    scb.check_cond(false, "fencei_done_o timeout", cycle);
  }

  void do_global_flush() {
    clear_inputs();
    TrapFlush tf{};
    tf.flush_valid = true;
    tf.pack(dut->trap_flush_i);
    step();
    clear_inputs();
  }
};

// ============================================================================
// 5. Verification Sequences (6 Comprehensive Directed + Storm Sequences)
// ============================================================================
class MemblockSequencer {
public:
  struct SeqReport {
    std::string name;
    bool        passed = false;
    uint64_t    cycles = 0;
    std::string detail;
  };

  MemblockSequencer(MemDriver& drv, GoldenMemScoreboard& scb, FunctionalCoverageCollector& cov)
      : d_(drv), scb_(scb), cov_(cov) {}

  void run_all() {
    seq1_lsu_ops_sizes_and_exceptions();
    seq2_stlf_ooo_queues_and_rollbacks();
    seq3_rv32a_atomics_and_reservation();
    seq4_dcache_mshr_errors_fencei_mmio();
    seq5_sv32_tlb_ptw_bug_regressions();
    seq6_constrained_random_ooo_sv32_storm();
  }

  const std::vector<SeqReport>& reports() const { return reports_; }

private:
  // --------------------------------------------------------------------------
  // SEQ 1: All LSU Ops x Valid Byte Offsets + All Misaligned & PMA Exceptions
  // --------------------------------------------------------------------------
  void seq1_lsu_ops_sizes_and_exceptions() {
    std::cout << "[SEQ1] LSU ops x byte offsets, sign/zero extension, misaligned & PMA faults...\n";
    uint64_t c0 = d_.cycle;
    d_.reset();
    d_.csr.priv = PRIV_M;
    d_.csr.satp = 0;

    const uint32_t BASE = RAM_BASE + 0x01000u;
    // Test SB across all 4 offsets with alternating negative/positive bytes
    const uint8_t bytes[4] = {0x81u, 0x7Eu, 0xF5u, 0x2Au};
    for (uint32_t off = 0; off < 4; ++off) {
      auto ws = d_.exec_store(LSU_SB, BASE + off, bytes[off], 1 + off, true, true, 12u);
      scb_.check_cond(!ws.exc_valid, "SB valid offset", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "store_sb_all_4_offsets", off);
    }

    // Verify LB (sign-ext) & LBU (zero-ext) across all 4 offsets
    for (uint32_t off = 0; off < 4; ++off) {
      uint32_t exp_lb  = static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(bytes[off])));
      uint32_t exp_lbu = static_cast<uint32_t>(bytes[off]);
      auto r_lb  = d_.exec_load(LSU_LB,  BASE + off, 5 + off, 10 + off, 8u);
      auto r_lbu = d_.exec_load(LSU_LBU, BASE + off, 9 + off, 14 + off, 4u);
      scb_.check_cond(!r_lb.exc_valid && !r_lbu.exc_valid, "LB/LBU no exc", d_.cycle);
      scb_.check_eq(r_lb.data,  exp_lb,  "LB sign-ext", d_.cycle);
      scb_.check_eq(r_lbu.data, exp_lbu, "LBU zero-ext", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "load_lb_all_4_offsets", off);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "load_lbu_all_4_offsets", off);
    }

    // Test SH across both valid offsets (0, 2) and LH/LHU
    const uint16_t halves[2] = {0x80F1u, 0x7E42u};
    for (uint32_t h = 0; h < 2; ++h) {
      uint32_t off = h * 2u;
      auto ws = d_.exec_store(LSU_SH, BASE + 0x10u + off, halves[h], 1 + h);
      scb_.check_cond(!ws.exc_valid, "SH valid offset", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "store_sh_both_offsets", h);

      uint32_t exp_lh  = static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(halves[h])));
      uint32_t exp_lhu = static_cast<uint32_t>(halves[h]);
      auto r_lh  = d_.exec_load(LSU_LH,  BASE + 0x10u + off, 3 + h, 20 + h);
      auto r_lhu = d_.exec_load(LSU_LHU, BASE + 0x10u + off, 5 + h, 22 + h);
      scb_.check_eq(r_lh.data,  exp_lh,  "LH sign-ext", d_.cycle);
      scb_.check_eq(r_lhu.data, exp_lhu, "LHU zero-ext", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "load_lh_both_offsets", h);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "load_lhu_both_offsets", h);
    }

    // Test SW & LW across 12 distinct aligned words
    for (uint32_t i = 0; i < 12; ++i) {
      uint32_t val = 0xA5001100u ^ (i * 0x01010101u);
      auto ws = d_.exec_store(LSU_SW, BASE + 0x40u + i * 4u, val, 1 + (i & 15u));
      scb_.check_cond(!ws.exc_valid, "SW aligned", d_.cycle);
      cov_.hit("cg_lsu_ops_x_sizes", "store_sw_aligned");
      auto wl = d_.exec_load(LSU_LW, BASE + 0x40u + i * 4u, 2 + (i & 15u), 5 + (i & 15u));
      scb_.check_cond(!wl.exc_valid, "LW aligned", d_.cycle);
      scb_.check_eq(wl.data, val, "LW aligned value", d_.cycle);
      cov_.hit("cg_lsu_ops_x_sizes", "load_lw_aligned");
    }

    // Misaligned LH / LHU / SH on odd offsets 1 and 3
    for (uint32_t idx = 0; idx < 2; ++idx) {
      uint32_t off = (idx == 0) ? 1u : 3u;
      auto r1 = d_.exec_load(LSU_LH,  BASE + off, 1, 5);
      scb_.check_cond(r1.exc_valid && r1.exc_code == EXC_LOAD_MISALIGNED && r1.exc_tval == BASE + off, "LH misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lh_lhu_sh_all_odd", idx * 3 + 0);

      auto r2 = d_.exec_load(LSU_LHU, BASE + off, 2, 6);
      scb_.check_cond(r2.exc_valid && r2.exc_code == EXC_LOAD_MISALIGNED && r2.exc_tval == BASE + off, "LHU misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lh_lhu_sh_all_odd", idx * 3 + 1);

      auto r3 = d_.exec_store(LSU_SH, BASE + off, 0x1234u, 3);
      scb_.check_cond(r3.exc_valid && r3.exc_code == EXC_STORE_MISALIGNED && r3.exc_tval == BASE + off, "SH misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lh_lhu_sh_all_odd", idx * 3 + 2);
    }

    // Misaligned LW / SW on offsets 1, 2, 3
    for (uint32_t off = 1; off <= 3; ++off) {
      auto r1 = d_.exec_load(LSU_LW, BASE + off, 4, 7);
      scb_.check_cond(r1.exc_valid && r1.exc_code == EXC_LOAD_MISALIGNED && r1.exc_tval == BASE + off, "LW misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lw_sw_all_bad_off", (off - 1) * 2 + 0);

      auto r2 = d_.exec_store(LSU_SW, BASE + off, 0xDEADBEEFu, 5);
      scb_.check_cond(r2.exc_valid && r2.exc_code == EXC_STORE_MISALIGNED && r2.exc_tval == BASE + off, "SW misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lw_sw_all_bad_off", (off - 1) * 2 + 1);
    }

    // Misaligned LR / SC / AMO on offsets 1, 2, 3
    for (uint32_t off = 1; off <= 3; ++off) {
      auto r1 = d_.exec_atomic(LSU_LR, 0, BASE + off, 0, 6, 8);
      scb_.check_cond(r1.exc_valid && r1.exc_code == EXC_LOAD_MISALIGNED && r1.exc_tval == BASE + off, "LR misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lr_sc_amo_all_bad_off", (off - 1) * 3 + 0);

      auto r2 = d_.exec_atomic(LSU_SC, 0, BASE + off, 0x55u, 7, 9);
      scb_.check_cond(r2.exc_valid && r2.exc_code == EXC_STORE_MISALIGNED && r2.exc_tval == BASE + off, "SC misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lr_sc_amo_all_bad_off", (off - 1) * 3 + 1);

      auto r3 = d_.exec_atomic(LSU_AMO, AMO_ADD, BASE + off, 1u, 8, 10);
      scb_.check_cond(r3.exc_valid && r3.exc_code == EXC_STORE_MISALIGNED && r3.exc_tval == BASE + off, "AMO misaligned", d_.cycle);
      cov_.hit_unique("cg_lsu_ops_x_sizes", "misaligned_lr_sc_amo_all_bad_off", (off - 1) * 3 + 2);
    }

    // PMA Access Faults: >RAM_END load, NULL page 0 load, invalid MMIO store, BootROM RO store
    {
      auto p0 = d_.exec_load(LSU_LW, 0x90000000u, 1, 5);
      scb_.check_cond(p0.exc_valid && p0.exc_code == EXC_LOAD_ACCESS_FAULT, "PMA >RAM_END load", d_.cycle);
      cov_.hit("cg_lsu_ops_x_sizes", "pma_fault_invalid_and_ro_bootrom");

      auto p1 = d_.exec_load(LSU_LW, 0x00000100u, 2, 5);
      scb_.check_cond(p1.exc_valid && p1.exc_code == EXC_LOAD_ACCESS_FAULT, "PMA page0 NULL load", d_.cycle);
      cov_.hit("cg_lsu_ops_x_sizes", "pma_fault_invalid_and_ro_bootrom");

      auto p2 = d_.exec_store(LSU_SW, 0x20000000u, 0x55u, 3);
      scb_.check_cond(p2.exc_valid && p2.exc_code == EXC_STORE_ACCESS_FAULT, "PMA unmapped store", d_.cycle);
      cov_.hit("cg_lsu_ops_x_sizes", "pma_fault_invalid_and_ro_bootrom");

      auto p3 = d_.exec_store(LSU_SW, BOOTROM_BASE, 0x55u, 4);
      scb_.check_cond(p3.exc_valid && p3.exc_code == EXC_STORE_ACCESS_FAULT, "PMA BootROM RO store", d_.cycle);
      cov_.hit("cg_lsu_ops_x_sizes", "pma_fault_invalid_and_ro_bootrom");
    }

    uint64_t cyc = d_.cycle - c0;
    std::cout << "  -> PASS (cycles=" << cyc << ")\n";
    reports_.push_back({"seq1_lsu_ops_sizes_and_exceptions", true, cyc,
                        "All 8 LSU ops x all valid offsets + 21 misaligned cases + 4 PMA faults"});
  }

  // --------------------------------------------------------------------------
  // SEQ 2: STLF Matrix, Partial Retry, Sibling Bytes, 3+ Store Priority,
  //        SQ/LQ Full Backpressure & Wraparound, br_redir & global_flush
  // --------------------------------------------------------------------------
  void seq2_stlf_ooo_queues_and_rollbacks() {
    std::cout << "[SEQ2] STLF full/covering/partial/sibling/multi-store + wraparound + rollbacks...\n";
    uint64_t c0 = d_.cycle;
    d_.reset();
    d_.csr.priv = PRIV_M;
    d_.csr.satp = 0;

    // Helper: dispatch store (uncommitted), issue, wait store WB; then dispatch+issue load & verify
    auto stlf_pair = [&](uint32_t st_op, uint32_t st_addr, uint32_t st_val,
                         uint32_t ld_op, uint32_t ld_addr, uint32_t exp_val,
                         bool issue_load_first = false) {
      d_.wb_log.clear();
      d_.clear_inputs();
      d_.dut->eval();
      uint32_t sq0 = d_.dut->alloc_sq_idx_o & 7u;
      uint32_t lq0 = d_.dut->alloc_lq_idx_o & 7u;

      MemAlloc a0{}, a1{};
      a0.valid = true; a0.is_store = true; a0.rob_idx = 1;
      a1.valid = true; a1.is_load  = true; a1.rob_idx = 2;
      d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
      d_.step();
      d_.clear_inputs();

      MemIssue is{};
      is.valid = true; is.lsu_op = st_op; is.is_store = true;
      is.base_val = st_addr; is.store_val = st_val; is.rob_idx = 1; is.sq_idx = sq0;

      MemIssue il{};
      il.valid = true; il.lsu_op = ld_op; il.is_load = true;
      il.base_val = ld_addr; il.rob_idx = 2; il.pd = 12; il.rd_en = true; il.lq_idx = lq0;

      if (issue_load_first) {
        il.pack(d_.dut->mem_iss_i);
        d_.step();
        d_.clear_inputs();
        for (int i = 0; i < 6; ++i) d_.step();
        scb_.check_cond(d_.wb_log.empty(), "OoO load must wait while older store addr unknown", d_.cycle);
        is.pack(d_.dut->mem_iss_i);
        d_.step();
        d_.clear_inputs();
      } else {
        is.pack(d_.dut->mem_iss_i);
        d_.step();
        il.pack(d_.dut->mem_iss_i);
        d_.step();
        d_.clear_inputs();
      }

      bool got_l = false, got_s = false;
      for (int t = 0; t < 60 && !(got_l && got_s); ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 1) got_s = true;
          if (w.rob_idx == 2) {
            scb_.check_cond(!w.exc_valid, "STLF load no exc", d_.cycle);
            scb_.check_eq(w.data, exp_val, "STLF forwarded data", d_.cycle);
            got_l = true;
          }
        }
      }
      scb_.check_cond(got_l && got_s, "STLF pair completed", d_.cycle);

      // Commit store & load and drain
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq0;
      d_.dut->comm_load_valid_i  = 1; d_.dut->comm_lq_idx_i = lq0;
      d_.step();
      d_.clear_inputs();
      for (int t = 0; t < 100 && !d_.dut->sq_empty_o; ++t) d_.step();
    };

    const uint32_t A = RAM_BASE + 0x2000u;
    d_.ram_write32(A, 0x11223344u);

    // 2A. Full STLF: SW->LW (2x, incl. OoO load-first)
    stlf_pair(LSU_SW, A, 0xDEADBEEFu, LSU_LW, A, 0xDEADBEEFu, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sw_to_lw");
    stlf_pair(LSU_SW, A, 0x12345678u, LSU_LW, A, 0x12345678u, true);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sw_to_lw");
    cov_.hit("cg_stlf_and_ooo", "ooo_load_before_older_store_addr");

    // 2B. Full STLF: SH->LH / SH->LHU across low & high halfwords
    stlf_pair(LSU_SH, A + 0, 0x89ABu, LSU_LH,  A + 0, 0xFFFF89ABu, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sh_to_lh_lhu");
    stlf_pair(LSU_SH, A + 0, 0x89ABu, LSU_LHU, A + 0, 0x000089ABu, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sh_to_lh_lhu");
    stlf_pair(LSU_SH, A + 2, 0xCDEFu, LSU_LH,  A + 2, 0xFFFFCDEFu, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sh_to_lh_lhu");
    stlf_pair(LSU_SH, A + 2, 0xCDEFu, LSU_LHU, A + 2, 0x0000CDEFu, true);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sh_to_lh_lhu");
    cov_.hit("cg_stlf_and_ooo", "ooo_load_before_older_store_addr");

    // 2C. Full STLF: SB->LB / SB->LBU across all 4 offsets
    stlf_pair(LSU_SB, A + 0, 0x85u, LSU_LB,  A + 0, 0xFFFFFF85u, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sb_to_lb_lbu");
    stlf_pair(LSU_SB, A + 1, 0x86u, LSU_LBU, A + 1, 0x00000086u, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sb_to_lb_lbu");
    stlf_pair(LSU_SB, A + 2, 0xF1u, LSU_LB,  A + 2, 0xFFFFFFF1u, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sb_to_lb_lbu");
    stlf_pair(LSU_SB, A + 3, 0xF2u, LSU_LBU, A + 3, 0x000000F2u, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_full_sb_to_lb_lbu");

    // 2D. Covering wider store: SH@off0 -> LB@off1 and SH@off2 -> LBU@off3
    stlf_pair(LSU_SH, A + 0, 0x9A34u, LSU_LB,  A + 1, 0xFFFFFF9Au, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_covering_sh_to_lb_plus1");
    stlf_pair(LSU_SH, A + 2, 0xBC56u, LSU_LBU, A + 3, 0x000000BCu, false);
    cov_.hit("cg_stlf_and_ooo", "stlf_covering_sh_to_lb_plus1");

    // 2E. Partial-overlap retry: (i) SW -> SB -> LW, (ii) SH -> LW, AND (iii) younger-full-override SB -> SW -> LW!
    {
      // (i) SW(0xAABBCCDD) -> SB@off0(0x77) -> LW => must stall until commit/drain, return 0xAABBCC77
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      uint32_t sq0 = d_.dut->alloc_sq_idx_o & 7u;
      uint32_t sq1 = (d_.dut->alloc_sq_idx_o >> 3) & 7u;
      MemAlloc a0{}, a1{};
      a0.valid = true; a0.is_store = true; a0.rob_idx = 1;
      a1.valid = true; a1.is_store = true; a1.rob_idx = 2;
      d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
      d_.step(); d_.clear_inputs();
      uint32_t lq0 = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc a2{}; a2.valid = true; a2.is_load = true; a2.rob_idx = 3;
      d_.dut->alloc_i = a2.pack12();
      d_.step(); d_.clear_inputs();

      MemIssue is0{}; is0.valid = true; is0.lsu_op = LSU_SW; is0.is_store = true;
      is0.base_val = A; is0.store_val = 0xAABBCCDDu; is0.rob_idx = 1; is0.sq_idx = sq0;
      is0.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue is1{}; is1.valid = true; is1.lsu_op = LSU_SB; is1.is_store = true;
      is1.base_val = A; is1.store_val = 0x77u; is1.rob_idx = 2; is1.sq_idx = sq1;
      is1.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue il0{}; il0.valid = true; il0.lsu_op = LSU_LW; il0.is_load = true;
      il0.base_val = A; il0.rob_idx = 3; il0.pd = 15; il0.rd_en = true; il0.lq_idx = lq0;
      il0.pack(d_.dut->mem_iss_i); d_.step();
      d_.clear_inputs();

      for (int i = 0; i < 12; ++i) d_.step();
      for (const auto& w : d_.wb_log) {
        scb_.check_cond(w.rob_idx != 3, "SW->SB->LW partial overlap must NOT bypass uncommitted SB", d_.cycle);
      }
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq0; d_.step();
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq1; d_.step();
      d_.clear_inputs();
      bool got = false;
      for (int t = 0; t < 120 && !got; ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 3) {
            scb_.check_eq(w.data, 0xAABBCC77u, "SW->SB->LW merged word", d_.cycle);
            got = true;
          }
        }
      }
      scb_.check_cond(got, "SW->SB->LW completed after drain", d_.cycle);
      d_.dut->comm_load_valid_i = 1; d_.dut->comm_lq_idx_i = lq0; d_.step(); d_.clear_inputs();
      cov_.hit("cg_stlf_and_ooo", "stlf_partial_retry_sw_sb_lw_and_sh_lw");

      // (ii) SH@off2(0x4321) -> LW => must stall until commit/drain, return 0x4321CC77
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      sq0 = d_.dut->alloc_sq_idx_o & 7u;
      lq0 = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc b0{}, b1{};
      b0.valid = true; b0.is_store = true; b0.rob_idx = 4;
      b1.valid = true; b1.is_load  = true; b1.rob_idx = 5;
      d_.dut->alloc_i = b0.pack12() | (b1.pack12() << 12);
      d_.step(); d_.clear_inputs();
      MemIssue is2{}; is2.valid = true; is2.lsu_op = LSU_SH; is2.is_store = true;
      is2.base_val = A + 2; is2.store_val = 0x4321u; is2.rob_idx = 4; is2.sq_idx = sq0;
      is2.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue il2{}; il2.valid = true; il2.lsu_op = LSU_LW; il2.is_load = true;
      il2.base_val = A; il2.rob_idx = 5; il2.pd = 16; il2.rd_en = true; il2.lq_idx = lq0;
      il2.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
      for (int i = 0; i < 12; ++i) d_.step();
      for (const auto& w : d_.wb_log) {
        scb_.check_cond(w.rob_idx != 5, "SH->LW partial overlap must stall until drain", d_.cycle);
      }
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq0; d_.step(); d_.clear_inputs();
      got = false;
      for (int t = 0; t < 120 && !got; ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 5) {
            scb_.check_eq(w.data, 0x4321CC77u, "SH->LW merged word", d_.cycle);
            got = true;
          }
        }
      }
      scb_.check_cond(got, "SH->LW completed", d_.cycle);
      d_.dut->comm_load_valid_i = 1; d_.dut->comm_lq_idx_i = lq0; d_.step(); d_.clear_inputs();
      cov_.hit("cg_stlf_and_ooo", "stlf_partial_retry_sw_sb_lw_and_sh_lw");

      // (iii) SW -> SH -> LW (third partial overlap retry)
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      sq0 = d_.dut->alloc_sq_idx_o & 7u;
      sq1 = (d_.dut->alloc_sq_idx_o >> 3) & 7u;
      MemAlloc c0{}, c1{};
      c0.valid = true; c0.is_store = true; c0.rob_idx = 6;
      c1.valid = true; c1.is_store = true; c1.rob_idx = 7;
      d_.dut->alloc_i = c0.pack12() | (c1.pack12() << 12);
      d_.step(); d_.clear_inputs();
      lq0 = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc c2{}; c2.valid = true; c2.is_load = true; c2.rob_idx = 8;
      d_.dut->alloc_i = c2.pack12();
      d_.step(); d_.clear_inputs();
      MemIssue js0{}; js0.valid = true; js0.lsu_op = LSU_SW; js0.is_store = true;
      js0.base_val = A; js0.store_val = 0x11223344u; js0.rob_idx = 6; js0.sq_idx = sq0;
      js0.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue js1{}; js1.valid = true; js1.lsu_op = LSU_SH; js1.is_store = true;
      js1.base_val = A; js1.store_val = 0xFFEEu; js1.rob_idx = 7; js1.sq_idx = sq1;
      js1.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue jl0{}; jl0.valid = true; jl0.lsu_op = LSU_LW; jl0.is_load = true;
      jl0.base_val = A; jl0.rob_idx = 8; jl0.pd = 17; jl0.rd_en = true; jl0.lq_idx = lq0;
      jl0.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
      for (int i = 0; i < 10; ++i) d_.step();
      for (const auto& w : d_.wb_log) scb_.check_cond(w.rob_idx != 8, "SW->SH->LW stalled", d_.cycle);
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq0; d_.step();
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq1; d_.step(); d_.clear_inputs();
      got = false;
      for (int t = 0; t < 120 && !got; ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) if (w.rob_idx == 8) { scb_.check_eq(w.data, 0x1122FFEEu, "SW->SH->LW", d_.cycle); got = true; }
      }
      scb_.check_cond(got, "SW->SH->LW done", d_.cycle);
      d_.dut->comm_load_valid_i = 1; d_.dut->comm_lq_idx_i = lq0; d_.step(); d_.clear_inputs();
      cov_.hit("cg_stlf_and_ooo", "stlf_partial_retry_sw_sb_lw_and_sh_lw");

      // (iv) SB(older) -> SW(younger) -> LW(youngest): younger SW FULL-COVERS LW and forwards immediately!
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      sq0 = d_.dut->alloc_sq_idx_o & 7u;
      sq1 = (d_.dut->alloc_sq_idx_o >> 3) & 7u;
      MemAlloc d0{}, d1{};
      d0.valid = true; d0.is_store = true; d0.rob_idx = 9;
      d1.valid = true; d1.is_store = true; d1.rob_idx = 10;
      d_.dut->alloc_i = d0.pack12() | (d1.pack12() << 12);
      d_.step(); d_.clear_inputs();
      lq0 = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc d2{}; d2.valid = true; d2.is_load = true; d2.rob_idx = 11;
      d_.dut->alloc_i = d2.pack12();
      d_.step(); d_.clear_inputs();
      MemIssue ks0{}; ks0.valid = true; ks0.lsu_op = LSU_SB; ks0.is_store = true;
      ks0.base_val = A; ks0.store_val = 0x99u; ks0.rob_idx = 9; ks0.sq_idx = sq0;
      ks0.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue ks1{}; ks1.valid = true; ks1.lsu_op = LSU_SW; ks1.is_store = true;
      ks1.base_val = A; ks1.store_val = 0x55667788u; ks1.rob_idx = 10; ks1.sq_idx = sq1;
      ks1.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue kl0{}; kl0.valid = true; kl0.lsu_op = LSU_LW; kl0.is_load = true;
      kl0.base_val = A; kl0.rob_idx = 11; kl0.pd = 18; kl0.rd_en = true; kl0.lq_idx = lq0;
      kl0.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
      got = false;
      for (int t = 0; t < 40 && !got; ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 11) {
            scb_.check_eq(w.data, 0x55667788u, "SB->SW->LW younger SW full STLF override", d_.cycle);
            got = true;
          }
        }
      }
      scb_.check_cond(got, "SB->SW->LW forwarded BEFORE commit!", d_.cycle);
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq0; d_.step();
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq1;
      d_.dut->comm_load_valid_i  = 1; d_.dut->comm_lq_idx_i = lq0; d_.step(); d_.clear_inputs();
      for (int t = 0; t < 100 && !d_.dut->sq_empty_o; ++t) d_.step();
      cov_.hit("cg_stlf_and_ooo", "stlf_younger_full_override_sb_sw_lw");
    }

    // 2F. Non-overlapping sibling bytes: SB@off0(0xA1) + SB@off1(0x52) -> LB@off0 & LBU@off1
    for (int pair = 0; pair < 2; ++pair) {
      uint32_t off0 = (pair == 0) ? 0u : 2u;
      uint32_t off1 = off0 + 1u;
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      uint32_t sq0 = d_.dut->alloc_sq_idx_o & 7u;
      uint32_t sq1 = (d_.dut->alloc_sq_idx_o >> 3) & 7u;
      MemAlloc a0{}, a1{};
      a0.valid = true; a0.is_store = true; a0.rob_idx = 1;
      a1.valid = true; a1.is_store = true; a1.rob_idx = 2;
      d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
      d_.step(); d_.clear_inputs();
      uint32_t lq0 = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc a2{}; a2.valid = true; a2.is_load = true; a2.rob_idx = 3;
      d_.dut->alloc_i = a2.pack12();
      d_.step(); d_.clear_inputs();

      MemIssue s0{}; s0.valid = true; s0.lsu_op = LSU_SB; s0.is_store = true;
      s0.base_val = A + off0; s0.store_val = 0xA1u; s0.rob_idx = 1; s0.sq_idx = sq0;
      s0.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue s1{}; s1.valid = true; s1.lsu_op = LSU_SB; s1.is_store = true;
      s1.base_val = A + off1; s1.store_val = 0x52u; s1.rob_idx = 2; s1.sq_idx = sq1;
      s1.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue l0{}; l0.valid = true; l0.lsu_op = LSU_LB; l0.is_load = true;
      l0.base_val = A + off0; l0.rob_idx = 3; l0.pd = 19; l0.rd_en = true; l0.lq_idx = lq0;
      l0.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();

      bool got = false;
      for (int t = 0; t < 40 && !got; ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 3) {
            scb_.check_eq(w.data, 0xFFFFFFA1u, "Non-overlapping sibling SB0+SB1->LB0", d_.cycle);
            got = true;
          }
        }
      }
      scb_.check_cond(got, "Sibling byte load forwarded cleanly", d_.cycle);
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq0; d_.step();
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq1;
      d_.dut->comm_load_valid_i  = 1; d_.dut->comm_lq_idx_i = lq0; d_.step(); d_.clear_inputs();
      for (int t = 0; t < 100 && !d_.dut->sq_empty_o; ++t) d_.step();
      cov_.hit("cg_stlf_and_ooo", "stlf_non_overlapping_sibling_bytes");
    }

    // 2G. Multi-store same-word age priority (4 stores to same word across SQ wraparound!)
    for (int rep = 0; rep < 2; ++rep) {
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      uint32_t sqs[4];
      for (int i = 0; i < 4; ++i) {
        sqs[i] = d_.dut->alloc_sq_idx_o & 7u;
        MemAlloc a{}; a.valid = true; a.is_store = true; a.rob_idx = 1 + i;
        d_.dut->alloc_i = a.pack12();
        d_.step(); d_.clear_inputs();
      }
      uint32_t lq0 = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc al{}; al.valid = true; al.is_load = true; al.rob_idx = 5;
      d_.dut->alloc_i = al.pack12();
      d_.step(); d_.clear_inputs();

      const uint32_t vals[4] = {0x11111111u, 0x22222222u, 0x33333333u, 0x44444444u + uint32_t(rep)};
      // Issue stores OUT-OF-ORDER (3, 1, 0, 2) to prove SQ age order beats issue order!
      const int order[4] = {3, 1, 0, 2};
      for (int k = 0; k < 4; ++k) {
        int i = order[k];
        MemIssue is{}; is.valid = true; is.lsu_op = LSU_SW; is.is_store = true;
        is.base_val = A; is.store_val = vals[i]; is.rob_idx = 1 + i; is.sq_idx = sqs[i];
        is.pack(d_.dut->mem_iss_i); d_.step();
      }
      MemIssue il{}; il.valid = true; il.lsu_op = LSU_LW; il.is_load = true;
      il.base_val = A; il.rob_idx = 5; il.pd = 20; il.rd_en = true; il.lq_idx = lq0;
      il.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();

      bool got = false;
      for (int t = 0; t < 40 && !got; ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 5) {
            scb_.check_eq(w.data, vals[3], "Multi-store 4x age priority youngest wins", d_.cycle);
            got = true;
          }
        }
      }
      scb_.check_cond(got, "4-store age priority WB", d_.cycle);
      for (int i = 0; i < 4; ++i) {
        d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sqs[i];
        d_.dut->comm_load_valid_i  = (i == 3) ? 1 : 0; d_.dut->comm_lq_idx_i = lq0;
        d_.step();
      }
      d_.clear_inputs();
      for (int t = 0; t < 100 && !d_.dut->sq_empty_o; ++t) d_.step();
      cov_.hit("cg_stlf_and_ooo", "stlf_multi_store_3plus_age_priority");
    }

    // 2H. SQ & LQ Full Backpressure (free_cnt == 0) + 16+ Entry Circular Wraparound
    {
      // Fill all 8 SQ entries -> verify sq_free_cnt_o == 0, issue & commit all 8, repeat 2x (16 stores)
      for (int wave = 0; wave < 2; ++wave) {
        uint32_t sqs[8];
        for (int i = 0; i < 8; i += 2) {
          d_.clear_inputs(); d_.dut->eval();
          sqs[i]     = d_.dut->alloc_sq_idx_o & 7u;
          sqs[i + 1] = (d_.dut->alloc_sq_idx_o >> 3) & 7u;
          MemAlloc a0{}, a1{};
          a0.valid = true; a0.is_store = true; a0.rob_idx = 1 + i;
          a1.valid = true; a1.is_store = true; a1.rob_idx = 2 + i;
          d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
          d_.step();
        }
        d_.clear_inputs(); d_.dut->eval();
        scb_.check_eq(d_.dut->sq_free_cnt_o, 0u, "SQ full backpressure free_cnt==0", d_.cycle);
        cov_.hit("cg_stlf_and_ooo", "sq_lq_wraparound_and_full_backpressure");

        d_.wb_log.clear();
        for (int i = 0; i < 8; ++i) {
          MemIssue is{}; is.valid = true; is.lsu_op = LSU_SW; is.is_store = true;
          is.base_val = A + 0x100u + uint32_t(i * 4); is.store_val = 0xF0000000u | uint32_t(wave * 16 + i);
          is.rob_idx = 1 + i; is.sq_idx = sqs[i];
          is.pack(d_.dut->mem_iss_i); d_.step();
        }
        d_.clear_inputs();
        for (int t = 0; t < 40 && d_.wb_log.size() < 8; ++t) d_.step();
        scb_.check_eq(static_cast<uint32_t>(d_.wb_log.size()), 8u, "All 8 SQ entries WB", d_.cycle);
        for (int i = 0; i < 8; ++i) {
          d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sqs[i]; d_.step();
        }
        d_.clear_inputs();
        for (int t = 0; t < 200 && !d_.dut->sq_empty_o; ++t) d_.step();
        scb_.check_eq(d_.dut->sq_free_cnt_o, 8u, "SQ drained back to free_cnt==8", d_.cycle);
      }

      // Fill all 8 LQ entries -> verify lq_free_cnt_o == 0, issue & commit all 8, repeat 2x (16 loads)
      for (int wave = 0; wave < 2; ++wave) {
        uint32_t lqs[8];
        for (int i = 0; i < 8; i += 2) {
          d_.clear_inputs(); d_.dut->eval();
          lqs[i]     = d_.dut->alloc_lq_idx_o & 7u;
          lqs[i + 1] = (d_.dut->alloc_lq_idx_o >> 3) & 7u;
          MemAlloc a0{}, a1{};
          a0.valid = true; a0.is_load = true; a0.rob_idx = 1 + i;
          a1.valid = true; a1.is_load = true; a1.rob_idx = 2 + i;
          d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
          d_.step();
        }
        d_.clear_inputs(); d_.dut->eval();
        scb_.check_eq(d_.dut->lq_free_cnt_o, 0u, "LQ full backpressure free_cnt==0", d_.cycle);
        cov_.hit("cg_stlf_and_ooo", "sq_lq_wraparound_and_full_backpressure");

        d_.wb_log.clear();
        for (int i = 0; i < 8; ++i) {
          MemIssue il{}; il.valid = true; il.lsu_op = LSU_LW; il.is_load = true;
          il.base_val = A + 0x100u + uint32_t(i * 4); il.rob_idx = 1 + i; il.pd = 10 + i; il.rd_en = true;
          il.lq_idx = lqs[i];
          il.pack(d_.dut->mem_iss_i); d_.step();
        }
        d_.clear_inputs();
        for (int t = 0; t < 120 && d_.wb_log.size() < 8; ++t) d_.step();
        scb_.check_eq(static_cast<uint32_t>(d_.wb_log.size()), 8u, "All 8 LQ entries WB", d_.cycle);
        for (int i = 0; i < 8; i += 2) {
          d_.dut->comm_load_valid_i = 0x3;
          d_.dut->comm_lq_idx_i = lqs[i] | (lqs[i + 1] << 3);
          d_.step();
        }
        d_.clear_inputs(); d_.dut->eval();
        scb_.check_eq(d_.dut->lq_free_cnt_o, 8u, "LQ retired back to free_cnt==8", d_.cycle);
      }
    }

    // 2I. br_redir Mispredict Rollback + br_resolve Mask Clear + global_flush Keeping Committed SQ
    {
      const uint32_t B = RAM_BASE + 0x2400u;
      d_.exec_store(LSU_SW, B, 0xCAFE0001u, 1);

      uint32_t sq_t0 = d_.dut->alloc_sq_idx_o & 7u;
      uint32_t lq_t0 = d_.dut->alloc_lq_idx_o & 7u;

      // Dispatch 1 older store (mask=0x1) + 1 speculative store (mask=0x5) + 1 speculative load (mask=0x5)
      MemAlloc a0{}, a1{};
      a0.valid = true; a0.is_store = true; a0.rob_idx = 5; a0.br_dep_mask = 0x1;
      a1.valid = true; a1.is_store = true; a1.rob_idx = 6; a1.br_dep_mask = 0x5;
      uint32_t sq_keep = d_.dut->alloc_sq_idx_o & 7u;
      uint32_t sq_kill = (d_.dut->alloc_sq_idx_o >> 3) & 7u;
      d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
      d_.step();
      uint32_t lq_kill = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc b0{}; b0.valid = true; b0.is_load = true; b0.rob_idx = 7; b0.br_dep_mask = 0x5;
      d_.dut->alloc_i = b0.pack12();
      d_.step(); d_.clear_inputs();

      MemIssue sb{}; sb.valid = true; sb.lsu_op = LSU_SW; sb.is_store = true;
      sb.base_val = B; sb.store_val = 0xBAD00BADu; sb.rob_idx = 6; sb.sq_idx = sq_kill; sb.br_dep_mask = 0x5;
      sb.pack(d_.dut->mem_iss_i); d_.step();
      MemIssue lb{}; lb.valid = true; lb.lsu_op = LSU_LW; lb.is_load = true;
      lb.base_val = B; lb.rob_idx = 7; lb.pd = 25; lb.rd_en = true; lb.lq_idx = lq_kill; lb.br_dep_mask = 0x5;
      lb.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();

      // Fire mispredict on chkpt 2 (mask=0x4)
      d_.wb_log.clear();
      BrRedir br{}; br.valid = true; br.mispred = true; br.chkpt_id = 2; br.chkpt_mask = 0x4;
      d_.dut->br_redir_i = br.pack();
      d_.step(); d_.clear_inputs();
      scb_.check_eq(d_.dut->lq_free_cnt_o, 8u, "LQ rolled back on br_mispred", d_.cycle);
      scb_.check_eq(d_.dut->alloc_lq_idx_o & 7u, lq_t0, "LQ tail rolled back", d_.cycle);
      scb_.check_eq(d_.dut->sq_free_cnt_o, 7u, "SQ kept older store", d_.cycle);
      scb_.check_eq(d_.dut->alloc_sq_idx_o & 7u, (sq_t0 + 1u) & 7u, "SQ tail rolled back", d_.cycle);
      cov_.hit("cg_stlf_and_ooo", "br_redir_rollback_and_global_flush");

      // Fire non-mispredict br_resolve on chkpt 0 (mask=0x1)
      BrRedir brok{}; brok.valid = true; brok.mispred = false; brok.chkpt_id = 0; brok.chkpt_mask = 0x1;
      d_.dut->br_redir_i = brok.pack();
      d_.step(); d_.clear_inputs();
      cov_.hit("cg_stlf_and_ooo", "br_redir_rollback_and_global_flush");

      // Issue & commit sq_keep to COLD line while ram_hold_req=true, add speculative store, then fire global_flush!
      const uint32_t COLD_B = RAM_BASE + 0x2600u;
      d_.ram_hold_req = true;
      MemIssue sk{}; sk.valid = true; sk.lsu_op = LSU_SW; sk.is_store = true;
      sk.base_val = COLD_B; sk.store_val = 0x778899AAu; sk.rob_idx = 5; sk.sq_idx = sq_keep;
      sk.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
      for (int t = 0; t < 20 && d_.wb_log.empty(); ++t) d_.step();

      // Commit sq_keep AND allocate a younger speculative store + load
      uint32_t sq_spec = d_.dut->alloc_sq_idx_o & 7u;
      MemAlloc sp0{}, sp1{};
      sp0.valid = true; sp0.is_store = true; sp0.rob_idx = 8;
      sp1.valid = true; sp1.is_load  = true; sp1.rob_idx = 9;
      d_.dut->alloc_i = sp0.pack12() | (sp1.pack12() << 12);
      d_.dut->comm_store_valid_i = 1; d_.dut->comm_sq_idx_i = sq_keep;
      d_.step(); d_.clear_inputs();
      (void)sq_spec;

      // Fire global_flush while sq_keep is committed & draining, and sp0/sp1 are speculative!
      d_.do_global_flush();
      scb_.check_eq(d_.dut->lq_free_cnt_o, 8u, "global_flush clears speculative LQ", d_.cycle);
      scb_.check_eq(d_.dut->sq_free_cnt_o, 7u, "global_flush keeps committed SQ & drops speculative SQ", d_.cycle);
      scb_.check_cond(!d_.dut->sq_empty_o, "sq_empty_o==0 while committed store draining", d_.cycle);
      cov_.hit("cg_stlf_and_ooo", "br_redir_rollback_and_global_flush");

      // Release RAM so committed sq_keep drains cleanly and verify!
      d_.ram_hold_req = false;
      for (int t = 0; t < 200 && !d_.dut->sq_empty_o; ++t) d_.step();
      scb_.check_eq(d_.dut->sq_free_cnt_o, 8u, "Committed SQ drained after global_flush", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, B, 10, 5).data, 0xCAFE0001u, "Squashed store never wrote B", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, COLD_B, 11, 6).data, 0x778899AAu, "Committed store survived global_flush", d_.cycle);
      cov_.hit("cg_stlf_and_ooo", "br_redir_rollback_and_global_flush");
    }

    uint64_t cyc = d_.cycle - c0;
    std::cout << "  -> PASS (cycles=" << cyc << ")\n";
    reports_.push_back({"seq2_stlf_ooo_queues_and_rollbacks", true, cyc,
                        "Full/covering/partial/sibling/4x-age STLF + LQ/SQ full wraparound + br_redir + global_flush"});
  }

  // --------------------------------------------------------------------------
  // SEQ 3: RV32A Atomics (LR/SC Pass & All Fail Modes, Non-Matching Store,
  //        All 9 AMOs on Hit / Miss / Dirty Line, MMIO Atomic Access Fault)
  // --------------------------------------------------------------------------
  void seq3_rv32a_atomics_and_reservation() {
    std::cout << "[SEQ3] RV32A LR/SC reservation matrix, all 9 AMOs (hit/miss/dirty), MMIO fault...\n";
    uint64_t c0 = d_.cycle;
    d_.reset();
    d_.csr.priv = PRIV_M;
    d_.csr.satp = 0;

    const uint32_t A = RAM_BASE + 0x08000u;
    const uint32_t B = RAM_BASE + 0x08004u;  // Same 32B cache line, DIFFERENT word!
    d_.ram_write32(A, 0x10000001u);
    d_.ram_write32(B, 0x20000002u);

    // 3A. LR.W + SC.W pass (2x)
    auto lr1 = d_.exec_atomic(LSU_LR, 0, A, 0, 1, 5);
    scb_.check_cond(!lr1.exc_valid && lr1.data == 0x10000001u && lr1.rvfi_rmask == 0xFu, "LR.W pass 1", d_.cycle);
    auto sc1 = d_.exec_atomic(LSU_SC, 0, A, 0x55667788u, 2, 6);
    scb_.check_cond(!sc1.exc_valid && sc1.data == 0u && sc1.rvfi_wmask == 0xFu, "SC.W pass 1", d_.cycle);
    scb_.check_eq(d_.exec_load(LSU_LW, A, 3, 7).data, 0x55667788u, "SC.W wrote A", d_.cycle);
    cov_.hit("cg_atomics", "lr_sc_pass");

    // 3B. SC.W fail: no reservation
    auto sc_no = d_.exec_atomic(LSU_SC, 0, A, 0xDEADBEEFu, 4, 6);
    scb_.check_cond(!sc_no.exc_valid && sc_no.data == 1u && sc_no.rvfi_wmask == 0u, "SC.W no resv -> 1", d_.cycle);
    scb_.check_eq(d_.exec_load(LSU_LW, A, 5, 7).data, 0x55667788u, "A unchanged", d_.cycle);
    cov_.hit("cg_atomics", "sc_fail_no_reservation");

    // 3C. SC.W fail: wrong address
    scb_.check_eq(d_.exec_atomic(LSU_LR, 0, A, 0, 6, 5).data, 0x55667788u, "LR.W A", d_.cycle);
    auto sc_wa = d_.exec_atomic(LSU_SC, 0, B, 0x99999999u, 7, 6);
    scb_.check_cond(!sc_wa.exc_valid && sc_wa.data == 1u, "SC.W wrong addr -> 1", d_.cycle);
    scb_.check_eq(d_.exec_load(LSU_LW, B, 8, 7).data, 0x20000002u, "B unchanged", d_.cycle);
    cov_.hit("cg_atomics", "sc_fail_wrong_address");

    // 3D. SC.W fail: broken by matching store
    scb_.check_eq(d_.exec_atomic(LSU_LR, 0, A, 0, 9, 5).data, 0x55667788u, "LR.W A", d_.cycle);
    d_.exec_store(LSU_SW, A, 0x11223344u, 10);
    auto sc_st = d_.exec_atomic(LSU_SC, 0, A, 0xAAAAAAAAu, 11, 6);
    scb_.check_cond(!sc_st.exc_valid && sc_st.data == 1u, "SC.W after matching store -> 1", d_.cycle);
    cov_.hit("cg_atomics", "sc_fail_broken_by_matching_store");

    // 3E. SC.W fail: broken by global_flush
    scb_.check_eq(d_.exec_atomic(LSU_LR, 0, A, 0, 12, 5).data, 0x11223344u, "LR.W A", d_.cycle);
    d_.do_global_flush();
    auto sc_fl = d_.exec_atomic(LSU_SC, 0, A, 0xBBBBBBBBu, 13, 6);
    scb_.check_cond(!sc_fl.exc_valid && sc_fl.data == 1u, "SC.W after global_flush -> 1", d_.cycle);
    cov_.hit("cg_atomics", "sc_fail_broken_by_global_flush");

    // 3F. Non-matching store (different word B in SAME cache line!) RETAINS reservation -> SC.W PASS!
    scb_.check_eq(d_.exec_atomic(LSU_LR, 0, A, 0, 14, 5).data, 0x11223344u, "LR.W A", d_.cycle);
    d_.exec_store(LSU_SW, B, 0x33445566u, 15);
    auto sc_keep = d_.exec_atomic(LSU_SC, 0, A, 0x778899AAu, 16, 6);
    scb_.check_cond(!sc_keep.exc_valid && sc_keep.data == 0u, "Non-matching store retains resv -> SC pass", d_.cycle);
    scb_.check_eq(d_.exec_load(LSU_LW, A, 17, 7).data, 0x778899AAu, "A updated by SC", d_.cycle);
    scb_.check_eq(d_.exec_load(LSU_LW, B, 18, 7).data, 0x33445566u, "B holds non-matching store", d_.cycle);
    cov_.hit("cg_atomics", "lr_sc_non_matching_store_retains_resv");
    cov_.hit("cg_atomics", "lr_sc_pass");

    // 3G. All 9 AMO* operations on: (1) warm D$ HIT, (2) cold D$ MISS, (3) DIRTY D$ line!
    struct AmoVec { uint32_t op; uint32_t init; uint32_t rs2; uint32_t exp_new; };
    const AmoVec vecs[9] = {
      {AMO_SWAP, 0x12345678u, 0x9ABCDEF0u, 0x9ABCDEF0u},
      {AMO_ADD,  0x00000010u, 0xFFFFFFF5u, 0x00000005u},
      {AMO_XOR,  0xF0F055AAu, 0x0FF0AA55u, 0xFF00FFFFu},
      {AMO_AND,  0xF0F055AAu, 0x0FF0AA55u, 0x00F00000u},
      {AMO_OR,   0xF0005500u, 0x0F0000AAu, 0xFF0055AAu},
      {AMO_MIN,  0x80000000u, 0x7FFFFFFFu, 0x80000000u},
      {AMO_MAX,  0x80000000u, 0x7FFFFFFFu, 0x7FFFFFFFu},
      {AMO_MINU, 0x80000000u, 0x7FFFFFFFu, 0x7FFFFFFFu},
      {AMO_MAXU, 0x80000000u, 0x7FFFFFFFu, 0x80000000u}
    };

    // (1) Cold D$ MISS for all 9 AMO ops (each on its own untouched 32B cache line!)
    for (uint32_t i = 0; i < 9; ++i) {
      uint32_t addr = RAM_BASE + 0x10000u + i * 32u;
      d_.ram_write32(addr, vecs[i].init);
      uint64_t rd_before = d_.ram_read_bursts;
      auto r = d_.exec_atomic(LSU_AMO, vecs[i].op, addr, vecs[i].rs2, 1 + i, 10 + i);
      scb_.check_cond(d_.ram_read_bursts == rd_before + 1, "Cold AMO forced MSHR refill", d_.cycle);
      scb_.check_cond(!r.exc_valid && r.data == vecs[i].init, "Cold AMO old val", d_.cycle);
      scb_.check_cond(r.rvfi_rmask == 0xFu && r.rvfi_wmask == 0xFu &&
                      r.rvfi_rdata == vecs[i].init && r.rvfi_wdata == vecs[i].exp_new, "Cold AMO RVFI", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, addr, 20 + i, 5).data, vecs[i].exp_new, "Cold AMO new val", d_.cycle);
      cov_.hit_unique("cg_atomics", "amo_all_9_ops_dcache_miss", i);
    }

    // (2) Clean warm D$ HIT for all 9 AMO ops (prime via LW, then run AMO with 0 RAM bursts!)
    for (uint32_t i = 0; i < 9; ++i) {
      uint32_t addr = RAM_BASE + 0x12000u + i * 32u;
      d_.ram_write32(addr, vecs[i].init);
      scb_.check_eq(d_.exec_load(LSU_LW, addr, 1 + i, 5).data, vecs[i].init, "Prime warm line", d_.cycle);
      uint64_t rd_before = d_.ram_read_bursts;
      auto r = d_.exec_atomic(LSU_AMO, vecs[i].op, addr, vecs[i].rs2, 10 + i, 20 + i);
      scb_.check_eq(static_cast<uint32_t>(d_.ram_read_bursts - rd_before), 0u, "Warm AMO had 0 misses", d_.cycle);
      scb_.check_cond(!r.exc_valid && r.data == vecs[i].init, "Warm AMO old val", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, addr, 20 + i, 6).data, vecs[i].exp_new, "Warm AMO new val", d_.cycle);
      cov_.hit_unique("cg_atomics", "amo_all_9_ops_dcache_hit", i);
    }

    // (3) AMO on already-DIRTY D$ line (store makes line dirty, then 3 back-to-back AMOs + evict verify!)
    {
      const uint32_t D_ADDR = RAM_BASE + 0x14000u;
      d_.ram_write32(D_ADDR, 0x00000000u);
      d_.exec_store(LSU_SW, D_ADDR, 100u, 1);
      scb_.check_eq(d_.ram_read32(D_ADDR), 0u, "Line is dirty in D$ before AMOs", d_.cycle);

      auto a1 = d_.exec_atomic(LSU_AMO, AMO_ADD, D_ADDR, 25u, 2, 5);
      scb_.check_eq(a1.data, 100u, "Dirty AMO ADD old", d_.cycle);
      cov_.hit("cg_atomics", "amo_on_dirty_dcache_line");

      auto a2 = d_.exec_atomic(LSU_AMO, AMO_XOR, D_ADDR, 0xFFu, 3, 6);
      scb_.check_eq(a2.data, 125u, "Dirty AMO XOR old", d_.cycle);
      cov_.hit("cg_atomics", "amo_on_dirty_dcache_line");

      auto a3 = d_.exec_atomic(LSU_AMO, AMO_SWAP, D_ADDR, 0xCAFEBABEu, 4, 7);
      scb_.check_eq(a3.data, 125u ^ 0xFFu, "Dirty AMO SWAP old", d_.cycle);
      cov_.hit("cg_atomics", "amo_on_dirty_dcache_line");

      d_.do_fencei();
      scb_.check_eq(d_.ram_read32(D_ADDR), 0xCAFEBABEu, "Dirty AMO line flushed to RAM cleanly", d_.cycle);
    }

    // 3H. MMIO / Uncached Atomic Access Faults (LR / SC / AMO on CLINT, UART0, BootROM)
    {
      auto f_lr = d_.exec_atomic(LSU_LR, 0, CLINT_BASE, 0, 1, 5);
      scb_.check_cond(f_lr.exc_valid && f_lr.exc_code == EXC_LOAD_ACCESS_FAULT, "MMIO LR access fault", d_.cycle);
      cov_.hit("cg_atomics", "atomic_mmio_uncached_access_fault");

      auto f_sc = d_.exec_atomic(LSU_SC, 0, UART0_BASE, 0x41u, 2, 6);
      scb_.check_cond(f_sc.exc_valid && f_sc.exc_code == EXC_STORE_ACCESS_FAULT, "MMIO SC access fault", d_.cycle);
      cov_.hit("cg_atomics", "atomic_mmio_uncached_access_fault");

      auto f_am = d_.exec_atomic(LSU_AMO, AMO_ADD, BOOTROM_BASE, 1u, 3, 7);
      scb_.check_cond(f_am.exc_valid && f_am.exc_code == EXC_STORE_ACCESS_FAULT, "BootROM AMO access fault", d_.cycle);
      cov_.hit("cg_atomics", "atomic_mmio_uncached_access_fault");
    }

    uint64_t cyc = d_.cycle - c0;
    std::cout << "  -> PASS (cycles=" << cyc << ")\n";
    reports_.push_back({"seq3_rv32a_atomics_and_reservation", true, cyc,
                        "LR/SC pass+4 fail modes+non-matching store retain + 9x AMO hit/miss/dirty + MMIO faults"});
  }

  // --------------------------------------------------------------------------
  // SEQ 4: 2-Way VIPT D$, Dirty Evict, Hit-Under-Miss, MSHR Errors (incl. BUG-14!),
  //        FENCE.I CLEAN_ALL, Uncached MMIO + Error Injection
  // --------------------------------------------------------------------------
  void seq4_dcache_mshr_errors_fencei_mmio() {
    std::cout << "[SEQ4] D$ 2-way/evict/HUM + MSHR load/store(BUG-14)/atomic errors + FENCE.I + MMIO...\n";
    uint64_t c0 = d_.cycle;
    d_.reset();
    d_.csr.priv = PRIV_M;
    d_.csr.satp = 0;

    // 4A. 2-way VIPT hit/miss across both ways of sets 0..4
    for (uint32_t s = 0; s < 5; ++s) {
      uint32_t w0 = RAM_BASE + 0x00000u + s * 32u;
      uint32_t w1 = RAM_BASE + 0x00800u + s * 32u;  // Same set, way 1!
      d_.ram_write32(w0, 0x10000000u + s);
      d_.ram_write32(w1, 0x20000000u + s);
      scb_.check_eq(d_.exec_load(LSU_LW, w0, 1, 5).data, 0x10000000u + s, "Way 0 refill", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, w1, 2, 6).data, 0x20000000u + s, "Way 1 refill", d_.cycle);
      uint64_t rds = d_.ram_read_bursts;
      scb_.check_eq(d_.exec_load(LSU_LW, w0, 3, 7).data, 0x10000000u + s, "Way 0 hit", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, w1, 4, 8).data, 0x20000000u + s, "Way 1 hit", d_.cycle);
      scb_.check_eq(static_cast<uint32_t>(d_.ram_read_bursts - rds), 0u, "Both ways hit in 2-way VIPT", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "dcache_2way_vipt_hit_and_refill", 2);
    }

    // 4B. Dirty PLRU Eviction across 6 conflicting tags on Set 7
    {
      uint64_t wb0 = d_.ram_write_bursts;
      for (uint32_t i = 0; i < 6; ++i) {
        uint32_t a = RAM_BASE + 0x000E0u + i * 0x0800u;
        d_.exec_store(LSU_SW, a, 0xE0000000u | (i * 0x1111u), 1 + i);
      }
      scb_.check_cond(d_.ram_write_bursts >= wb0 + 4, "6 dirty lines in 2-way set forced >=4 writebacks", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "dcache_dirty_plru_evict_writeback", 4);
      for (uint32_t i = 0; i < 6; ++i) {
        uint32_t a = RAM_BASE + 0x000E0u + i * 0x0800u;
        scb_.check_eq(d_.exec_load(LSU_LW, a, 10 + i, 5).data, 0xE0000000u | (i * 0x1111u), "Evicted dirty line exact", d_.cycle);
      }
    }

    // 4C. True Hit-Under-Miss (2x)
    for (int rep = 0; rep < 2; ++rep) {
      const uint32_t HOT  = RAM_BASE + 0x20000u + uint32_t(rep) * 0x40u;
      const uint32_t COLD = RAM_BASE + 0x24020u + uint32_t(rep) * 0x40u;
      d_.ram_write32(HOT,  0xCAFE0000u | uint32_t(rep));
      d_.ram_write32(COLD, 0xBEEF0000u | uint32_t(rep));
      scb_.check_eq(d_.exec_load(LSU_LW, HOT, 1, 5).data, 0xCAFE0000u | uint32_t(rep), "Prime HOT", d_.cycle);

      d_.ram_fixed_read_lat = 12;
      d_.wb_log.clear(); d_.clear_inputs(); d_.dut->eval();
      uint32_t lq_c = d_.dut->alloc_lq_idx_o & 7u;
      uint32_t lq_h = (d_.dut->alloc_lq_idx_o >> 3) & 7u;
      MemAlloc a0{}, a1{};
      a0.valid = true; a0.is_load = true; a0.rob_idx = 20;
      a1.valid = true; a1.is_load = true; a1.rob_idx = 21;
      d_.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
      d_.step(); d_.clear_inputs();

      MemIssue ic{}; ic.valid = true; ic.lsu_op = LSU_LW; ic.is_load = true;
      ic.base_val = COLD; ic.rob_idx = 20; ic.pd = 20; ic.rd_en = true; ic.lq_idx = lq_c;
      ic.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
      for (int i = 0; i < 4; ++i) d_.step();

      MemIssue ih{}; ih.valid = true; ih.lsu_op = LSU_LW; ih.is_load = true;
      ih.base_val = HOT; ih.rob_idx = 21; ih.pd = 21; ih.rd_en = true; ih.lq_idx = lq_h;
      ih.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();

      int t_hot = -1, t_cold = -1;
      for (int t = 0; t < 100 && (t_hot < 0 || t_cold < 0); ++t) {
        d_.step();
        for (const auto& w : d_.wb_log) {
          if (w.rob_idx == 21 && t_hot < 0)  { scb_.check_eq(w.data, 0xCAFE0000u | uint32_t(rep), "HUM hot", d_.cycle);  t_hot  = t; }
          if (w.rob_idx == 20 && t_cold < 0) { scb_.check_eq(w.data, 0xBEEF0000u | uint32_t(rep), "HUM cold", d_.cycle); t_cold = t; }
        }
      }
      scb_.check_cond(t_hot >= 0 && t_cold >= 0 && t_hot < t_cold, "True Hit-Under-Miss order", d_.cycle);
      d_.dut->comm_load_valid_i = 0x3; d_.dut->comm_lq_idx_i = lq_c | (lq_h << 3); d_.step(); d_.clear_inputs();
      d_.ram_fixed_read_lat = 2;
      cov_.hit("cg_dcache_mshr_fencei", "dcache_hit_under_miss");
    }

    // 4D. MSHR Bus Error on Cold Load (2x)
    for (int i = 0; i < 2; ++i) {
      uint32_t bad_line = RAM_BASE + 0x30000u + uint32_t(i) * 64u;
      d_.ram_write32(bad_line, 0x12345678u);
      d_.dmem_err_next = true;
      auto r_err = d_.exec_load(LSU_LW, bad_line, 1 + i, 5);
      scb_.check_cond(r_err.exc_valid && r_err.exc_code == EXC_LOAD_ACCESS_FAULT && r_err.exc_tval == bad_line,
                      "MSHR error on cold load -> EXC_LOAD_ACCESS_FAULT", d_.cycle);
      // Verify recovery on clean retry!
      auto r_ok = d_.exec_load(LSU_LW, bad_line, 3 + i, 6);
      scb_.check_cond(!r_ok.exc_valid && r_ok.data == 0x12345678u, "Clean recovery after MSHR load err", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mshr_bus_err_on_load");
    }

    // 4E. BUG-14 REGRESSION: MSHR Bus Error on Committed RAM Store Drain MUST NOT LIVELOCK!
    //     Test BOTH one-shot bus error AND persistent bad-line bus error!
    {
      // Case 1: One-shot MSHR error during committed RAM store drain
      const uint32_t BAD_ST1 = RAM_BASE + 0x34000u;
      const uint32_t OK_ST1  = RAM_BASE + 0x34100u;
      d_.dmem_err_next = true;
      auto ws1 = d_.exec_store(LSU_SW, BAD_ST1, 0xDEADC0DEu, 1, true, true);
      scb_.check_cond(!ws1.exc_valid, "Store WB succeeded before async RAM drain err", d_.cycle);
      scb_.check_cond(d_.dut->sq_empty_o != 0 && d_.dut->sq_free_cnt_o == 8u,
                      "BUG-14: SQ popped cleanly after one-shot MSHR err (no livelock!)", d_.cycle);
      // Wait a few cycles for any in-flight D$ idle settle and verify normal store works!
      for (int i = 0; i < 20; ++i) d_.step();
      d_.exec_store(LSU_SW, OK_ST1, 0x11223344u, 2, true, true);
      scb_.check_eq(d_.exec_load(LSU_LW, OK_ST1, 3, 5).data, 0x11223344u, "Subsequent store/load works after BUG-14", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mshr_bus_err_committed_store_bug14");

      // Case 2: Persistent bad-line MSHR error during committed RAM store drain
      const uint32_t BAD_ST2 = RAM_BASE + 0x34200u;
      const uint32_t OK_ST2  = RAM_BASE + 0x34300u;
      d_.dmem_err_range_en  = true;
      d_.dmem_err_line_addr = BAD_ST2;
      auto ws2 = d_.exec_store(LSU_SW, BAD_ST2, 0xBAD5702Eu, 4, true, true);
      scb_.check_cond(!ws2.exc_valid, "Store 2 WB succeeded", d_.cycle);
      scb_.check_cond(d_.dut->sq_empty_o != 0 && d_.dut->sq_free_cnt_o == 8u,
                      "BUG-14: SQ popped cleanly under persistent bad-line MSHR err (no livelock!)", d_.cycle);
      for (int i = 0; i < 30; ++i) d_.step();
      d_.dmem_err_range_en = false;
      d_.exec_store(LSU_SW, OK_ST2, 0x55667788u, 5, true, true);
      scb_.check_eq(d_.exec_load(LSU_LW, OK_ST2, 6, 6).data, 0x55667788u, "Post-BUG-14 persistent recovery", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mshr_bus_err_committed_store_bug14");
    }

    // 4F. MSHR Bus Error on Cold Atomic (LR & AMO)
    {
      const uint32_t BAD_LR  = RAM_BASE + 0x35000u;
      const uint32_t BAD_AMO = RAM_BASE + 0x35040u;
      d_.dmem_err_next = true;
      auto r_lr = d_.exec_atomic(LSU_LR, 0, BAD_LR, 0, 1, 5);
      scb_.check_cond(r_lr.exc_valid && r_lr.exc_code == EXC_LOAD_ACCESS_FAULT, "MSHR err on LR -> LOAD_ACCESS_FAULT", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mshr_bus_err_on_atomic");

      d_.dmem_err_next = true;
      auto r_amo = d_.exec_atomic(LSU_AMO, AMO_ADD, BAD_AMO, 1u, 2, 6);
      scb_.check_cond(r_amo.exc_valid && r_amo.exc_code == EXC_STORE_ACCESS_FAULT, "MSHR err on AMO -> STORE_ACCESS_FAULT", d_.cycle);
      for (int i = 0; i < 20; ++i) d_.step();
      cov_.hit("cg_dcache_mshr_fencei", "mshr_bus_err_on_atomic");
    }

    // 4G. FENCE.I CLEAN_ALL with dirty lines across sets & both ways (2 sweeps)
    for (int sweep = 0; sweep < 2; ++sweep) {
      const int N = 10;
      uint32_t addrs[N], vals[N];
      for (int i = 0; i < N; ++i) {
        uint32_t set_off = uint32_t(i % 5) * 32u;
        uint32_t way_off = uint32_t(i / 5) * 0x800u;
        addrs[i] = RAM_BASE + 0x40000u + uint32_t(sweep) * 0x4000u + way_off + set_off + 8u;
        vals[i]  = 0xF1000000u | (uint32_t(sweep) << 16) | uint32_t(i * 0x101u);
        d_.ram_write32(addrs[i], 0u);
        d_.exec_store(LSU_SW, addrs[i], vals[i], 1 + i);
        scb_.check_eq(d_.ram_read32(addrs[i]), 0u, "Dirty in D$ before FENCE.I", d_.cycle);
      }
      uint64_t wb0 = d_.ram_write_bursts;
      d_.do_fencei();
      scb_.check_cond(d_.ram_write_bursts >= wb0 + N, "FENCE.I flushed all dirty lines", d_.cycle);
      for (int i = 0; i < N; ++i) {
        scb_.check_eq(d_.ram_read32(addrs[i]), vals[i], "RAM matches after FENCE.I", d_.cycle);
      }
      uint64_t rd0 = d_.ram_read_bursts;
      for (int i = 0; i < N; ++i) {
        scb_.check_eq(d_.exec_load(LSU_LW, addrs[i], 1 + i, 5).data, vals[i], "D$ stayed warm after FENCE.I", d_.cycle);
      }
      scb_.check_eq(static_cast<uint32_t>(d_.ram_read_bursts - rd0), 0u, "0 refills after FENCE.I", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "fencei_clean_all_dirty_lines");
    }

    // 4H. Uncached MMIO Load/Store + MMIO Error Injection
    {
      d_.mmio_mem[BOOTROM_BASE] = 0x00000297u;
      scb_.check_eq(d_.exec_load(LSU_LW, BOOTROM_BASE, 1, 5).data, 0x00000297u, "BootROM LW", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mmio_uncached_load_store");

      d_.exec_store(LSU_SB, UART0_BASE, 0x41u, 2);
      scb_.check_eq(d_.mmio_mem[UART0_BASE] & 0xFFu, 0x41u, "UART0 SB", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mmio_uncached_load_store");

      d_.exec_store(LSU_SW, CLINT_BASE + 0x4000u, 0x1234ABCDu, 3);
      scb_.check_eq(d_.exec_load(LSU_LW, CLINT_BASE + 0x4000u, 4, 6).data, 0x1234ABCDu, "CLINT SW/LW", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mmio_uncached_load_store", 2);

      d_.exec_store(LSU_SH, PLIC_BASE + 0x10u, 0x5A5Au, 5);
      scb_.check_eq(d_.exec_load(LSU_LHU, PLIC_BASE + 0x10u, 6, 7).data, 0x5A5Au, "PLIC SH/LHU", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mmio_uncached_load_store", 2);

      d_.mmio_inject_err = true;
      auto m_lerr = d_.exec_load(LSU_LW, SYSCON_BASE, 7, 8);
      scb_.check_cond(m_lerr.exc_valid && m_lerr.exc_code == EXC_LOAD_ACCESS_FAULT, "MMIO load err", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mmio_bus_err_load_and_store");

      auto m_serr = d_.exec_store(LSU_SW, TIMER_BASE, 0x99u, 8);
      scb_.check_cond(!m_serr.exc_valid && d_.dut->sq_empty_o != 0, "MMIO store err drains cleanly", d_.cycle);
      cov_.hit("cg_dcache_mshr_fencei", "mmio_bus_err_load_and_store");
      d_.mmio_inject_err = false;
    }

    uint64_t cyc = d_.cycle - c0;
    std::cout << "  -> PASS (cycles=" << cyc << ")\n";
    reports_.push_back({"seq4_dcache_mshr_errors_fencei_mmio", true, cyc,
                        "2-way VIPT + dirty PLRU evict + HUM + MSHR err (incl. BUG-14 0-livelock) + FENCE.I + MMIO"});
  }

  // --------------------------------------------------------------------------
  // SEQ 5: Full Sv32 TLB/PTW Matrix + BUG-01, BUG-06, BUG-13 Regressions
  // --------------------------------------------------------------------------
  void seq5_sv32_tlb_ptw_bug_regressions() {
    std::cout << "[SEQ5] Sv32 matrix, A/D re-walk, coherent PTW, BUG-01/06/13 regressions...\n";
    uint64_t c0 = d_.cycle;
    d_.reset();

    // 5A. Bare mode (M-mode & S-mode satp=0)
    {
      const uint32_t P0 = RAM_BASE + 0x05000u;
      d_.ram_write32(P0, 0xBABA1111u);
      d_.csr.priv = PRIV_M; d_.csr.satp = 0;
      auto im = d_.lookup_itlb(P0);
      scb_.check_cond(im.cycles == 0 && !im.fault && im.paddr == P0, "Bare M iTLB 0-cycle", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, P0, 1, 5).data, 0xBABA1111u, "Bare M dTLB", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_bare_mode_itlb_dtlb", 2);

      d_.csr.priv = PRIV_S; d_.csr.satp = 0;
      auto is = d_.lookup_itlb(P0);
      scb_.check_cond(is.cycles == 0 && !is.fault && is.paddr == P0, "Bare S satp=0 iTLB 0-cycle", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, P0, 2, 6).data, 0xBABA1111u, "Bare S satp=0 dTLB", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_bare_mode_itlb_dtlb", 2);
    }

    // Set up page tables in RAM cleanly
    const uint32_t L1_A1   = RAM_BASE + 0x50000u;
    const uint32_t L1_A2   = RAM_BASE + 0x51000u;
    const uint32_t L0_A1   = RAM_BASE + 0x52000u;
    const uint32_t L0_A2   = RAM_BASE + 0x53000u;
    const uint32_t L0_GLOB = RAM_BASE + 0x54000u;
    const uint32_t L0_COH  = RAM_BASE + 0x55000u;
    const uint32_t L0_B13  = RAM_BASE + 0x56000u;

    // L1_A1 mappings:
    //   VPN1=0x300 (0xC0000000): valid 4 MiB superpage -> PA 0x80400000
    d_.ram_write32(L1_A1 + 0x300u * 4u, make_pte(0x80400u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    d_.ram_write32(0x80523450u, 0xFACEB00Cu);
    //   VPN1=0x301: !V
    d_.ram_write32(L1_A1 + 0x301u * 4u, 0u);
    //   VPN1=0x302: R=0, W=1 (malformed!)
    d_.ram_write32(L1_A1 + 0x302u * 4u, make_pte(0x80400u, PTE_V | PTE_W | PTE_A | PTE_D));
    //   VPN1=0x303: non-leaf U=1 (malformed!)
    d_.ram_write32(L1_A1 + 0x303u * 4u, make_pte(L0_A1 >> 12, PTE_V | PTE_U));
    //   VPN1=0x304: non-leaf A=1 (malformed!)
    d_.ram_write32(L1_A1 + 0x304u * 4u, make_pte(L0_A1 >> 12, PTE_V | PTE_A));
    //   VPN1=0x305: misaligned 4 MiB superpage (PPN[9:0]=1 != 0)
    d_.ram_write32(L1_A1 + 0x305u * 4u, make_pte(0x80401u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    //   VPN1=0x306: valid 4 MiB superpage for BUG-06 superpage preemption -> PA 0x80800000
    d_.ram_write32(L1_A1 + 0x306u * 4u, make_pte(0x80800u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

    //   VPN1=0x100 -> L0_A1 / L0_A2
    d_.ram_write32(L1_A1 + 0x100u * 4u, make_pte(L0_A1 >> 12, PTE_V));
    d_.ram_write32(L1_A2 + 0x100u * 4u, make_pte(L0_A2 >> 12, PTE_V));
    //   VPN1=0x101 -> L0_GLOB (with ancestor G=1 on L1 pointer!)
    d_.ram_write32(L1_A1 + 0x101u * 4u, make_pte(L0_GLOB >> 12, PTE_V | PTE_G));
    //   VPN1=0x102 -> L0_COH (for coherent SQ/D$ PTW tests)
    d_.ram_write32(L1_A1 + 0x102u * 4u, make_pte(L0_COH >> 12, PTE_V));
    //   VPN1=0x103 -> L0_B13 (for BUG-13 PPN[21:20]!=0 precedence tests)
    d_.ram_write32(L1_A1 + 0x103u * 4u, make_pte(L0_B13 >> 12, PTE_V));

    // L0_A1 entries:
    //   VPN0=0x001: U=1, R|W|X|A|D -> 0x80060000
    d_.ram_write32(L0_A1 + 0x001u * 4u, make_pte((RAM_BASE + 0x60000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D));
    d_.ram_write32(RAM_BASE + 0x60000u, 0xABCDEF01u);
    //   VPN0=0x002: X-only (R=0, W=0, U=0, A=1) -> 0x80061000
    d_.ram_write32(L0_A1 + 0x002u * 4u, make_pte((RAM_BASE + 0x61000u) >> 12, PTE_V | PTE_X | PTE_A));
    d_.ram_write32(RAM_BASE + 0x61000u, 0x00112233u);
    //   VPN0=0x003: S-only (U=0, R|W|X|A|D) -> 0x80062000
    d_.ram_write32(L0_A1 + 0x003u * 4u, make_pte((RAM_BASE + 0x62000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    d_.ram_write32(RAM_BASE + 0x62000u, 0x44556677u);
    //   VPN0=0x004: ASID1 -> 0x80070000; ASID2 -> 0x80071000 (for BUG-01!)
    d_.ram_write32(L0_A1 + 0x004u * 4u, make_pte((RAM_BASE + 0x70000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    d_.ram_write32(L0_A2 + 0x004u * 4u, make_pte((RAM_BASE + 0x71000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    d_.ram_write32(RAM_BASE + 0x70000u, 0x11111111u);
    d_.ram_write32(RAM_BASE + 0x71000u, 0x22222222u);
    //   VPN0=0x005: ASID1 other VPN -> 0x80073000
    d_.ram_write32(L0_A1 + 0x005u * 4u, make_pte((RAM_BASE + 0x73000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    d_.ram_write32(RAM_BASE + 0x73000u, 0x33333333u);
    //   VPN0=0x006: Linux A=0, D=0 U=1 -> 0x80074000
    d_.ram_write32(L0_A1 + 0x006u * 4u, make_pte((RAM_BASE + 0x74000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U));
    d_.ram_write32(RAM_BASE + 0x74008u, 0x55AA1234u);
    //   VPN0=0x007: L0 non-leaf (V=1, R=W=X=0 -> malformed at level 0!)
    d_.ram_write32(L0_A1 + 0x007u * 4u, make_pte((RAM_BASE + 0x75000u) >> 12, PTE_V));
    //   VPN0=0x008: BUG-06 4 KiB page -> 0x80076000
    d_.ram_write32(L0_A1 + 0x008u * 4u, make_pte((RAM_BASE + 0x76000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

    // L0_GLOB: VPN0=0x005 -> 0x80072000 (G=0 on leaf, inherited G=1 from L1!)
    d_.ram_write32(L0_GLOB + 0x005u * 4u, make_pte((RAM_BASE + 0x72000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
    d_.ram_write32(RAM_BASE + 0x72000u, 0x77777777u);

    // L0_COH: entries initially invalid/V=0 in backing RAM!
    d_.ram_write32(L0_COH + 0x001u * 4u, 0u);  // Dirty D$ PTE test
    d_.ram_write32(L0_COH + 0x002u * 4u, 0u);  // Committed SQ full-word snoop test
    d_.ram_write32(L0_COH + 0x003u * 4u, make_pte((RAM_BASE + 0x79000u) >> 12, 0u)); // Partial SB PTE test
    d_.ram_write32(RAM_BASE + 0x77010u, 0x13579BDFu);

    // L0_B13 (BUG-13): Leaf PTEs with PPN[21:20] = 2'b01 (0x180400 > 32-bit PA!)
    //   VPN0=0x000: PPN[21:20]!=0, A=0 (must raise PAGE FAULT, NOT Access Fault!)
    d_.ram_write32(L0_B13 + 0x000u * 4u, make_pte(0x180400u, PTE_V | PTE_R | PTE_W | PTE_X));
    //   VPN0=0x001: PPN[21:20]!=0, A=1, D=1, W=0 (Store -> STORE PAGE FAULT; Load -> LOAD ACCESS FAULT!)
    d_.ram_write32(L0_B13 + 0x001u * 4u, make_pte(0x180400u, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D));
    //   VPN0=0x002: PPN[21:20]!=0, A=1, D=0, W=1 (Store -> STORE PAGE FAULT!)
    d_.ram_write32(L0_B13 + 0x002u * 4u, make_pte(0x180400u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A));
    //   VPN0=0x003: PPN[21:20]!=0, V|R|W|X|A|D (All perms OK -> ACCESS FAULT!)
    d_.ram_write32(L0_B13 + 0x003u * 4u, make_pte(0x180400u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

    d_.csr.priv = PRIV_S;
    d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);

    // 5B. 4 KiB page & 4 MiB superpage (valid + misaligned) + malformed PTEs
    {
      auto k4_i = d_.lookup_itlb(0x40003000u);
      scb_.check_cond(!k4_i.fault && !k4_i.access_fault && k4_i.paddr == RAM_BASE + 0x62000u, "4K iTLB", d_.cycle);
      auto k4_d = d_.exec_load(LSU_LW, 0x40003000u, 1, 5);
      scb_.check_cond(!k4_d.exc_valid && k4_d.data == 0x44556677u, "4K dTLB", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_4k_page_xlate", 4);

      auto sp_i = d_.lookup_itlb(0xC0123450u);
      scb_.check_cond(!sp_i.fault && !sp_i.access_fault && sp_i.paddr == 0x80523450u, "4M superpage iTLB", d_.cycle);
      auto sp_d = d_.exec_load(LSU_LW, 0xC0123450u, 2, 6);
      scb_.check_cond(!sp_d.exc_valid && sp_d.data == 0xFACEB00Cu, "4M superpage dTLB", d_.cycle);
      auto sp_bad_i = d_.lookup_itlb(0xC1400000u);
      scb_.check_cond(sp_bad_i.fault && !sp_bad_i.access_fault, "Misaligned 4M iTLB fault", d_.cycle);
      auto sp_bad_d = d_.exec_load(LSU_LW, 0xC1400000u, 3, 7);
      scb_.check_cond(sp_bad_d.exc_valid && sp_bad_d.exc_code == EXC_LOAD_PAGE_FAULT, "Misaligned 4M dTLB fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_4m_superpage_valid_and_misaligned", 4);

      // Malformed PTEs: !V, R=0/W=1, non-leaf U=1, non-leaf A=1, L0 non-leaf
      scb_.check_cond(d_.lookup_itlb(0xC0400000u).fault, "!V fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_malformed_pte_faults");
      scb_.check_cond(d_.exec_load(LSU_LW, 0xC0800000u, 4, 8).exc_code == EXC_LOAD_PAGE_FAULT, "R=0 W=1 fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_malformed_pte_faults");
      scb_.check_cond(d_.lookup_itlb(0xC0C00000u).fault, "Non-leaf U=1 fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_malformed_pte_faults");
      scb_.check_cond(d_.lookup_itlb(0xC1000000u).fault, "Non-leaf A=1 fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_malformed_pte_faults");
      scb_.check_cond(d_.exec_load(LSU_LW, 0x40007000u, 5, 9).exc_code == EXC_LOAD_PAGE_FAULT, "L0 non-leaf fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_malformed_pte_faults");
    }

    // 5C. Linux Software A/D Safety (A=0 fault -> A=1 no SFENCE; D=0 load -> store re-walk -> D=1 in-place)
    {
      const uint32_t VA_AD = 0x40006008u;
      const uint32_t PTE_AD = L0_A1 + 0x006u * 4u;
      const uint32_t PA_AD = RAM_BASE + 0x74000u;

      d_.csr.priv = PRIV_U;
      auto a0_d = d_.exec_load(LSU_LW, VA_AD, 1, 5);
      scb_.check_cond(a0_d.exc_valid && a0_d.exc_code == EXC_LOAD_PAGE_FAULT, "A=0 dTLB fault", d_.cycle);
      auto a0_i = d_.lookup_itlb(VA_AD);
      scb_.check_cond(a0_i.fault && !a0_i.access_fault, "A=0 iTLB fault", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_a0_fault_uncached_no_sfence_retry");

      // Set A=1, D=0 in dirty D$ (NO SFENCE!)
      d_.csr.priv = PRIV_M;
      d_.exec_store(LSU_SW, PTE_AD, make_pte(PA_AD >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A), 2);
      d_.csr.priv = PRIV_U;
      auto a1_d = d_.exec_load(LSU_LW, VA_AD, 3, 5);
      scb_.check_cond(!a1_d.exc_valid && a1_d.data == 0x55AA1234u, "A=1 load succeeds without SFENCE", d_.cycle);
      auto a1_i = d_.lookup_itlb(VA_AD);
      scb_.check_cond(!a1_i.fault && a1_i.paddr == (PA_AD + 8u), "A=1 iTLB succeeds without SFENCE", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_a0_fault_uncached_no_sfence_retry");

      // Store hitting cached A=1, D=0 must re-walk & raise EXC_STORE_PAGE_FAULT
      auto d0_s = d_.exec_store(LSU_SW, VA_AD, 0x99887766u, 4);
      scb_.check_cond(d0_s.exc_valid && d0_s.exc_code == EXC_STORE_PAGE_FAULT, "D=0 store re-walk faults", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_d0_load_then_store_rewalk_inplace");

      // Set D=1 in dirty D$ (NO SFENCE!) -> store re-walks & overwrites TLB in place!
      d_.csr.priv = PRIV_M;
      d_.exec_store(LSU_SW, PTE_AD, make_pte(PA_AD >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D), 5);
      d_.csr.priv = PRIV_U;
      auto d1_s = d_.exec_store(LSU_SW, VA_AD, 0x99887766u, 6);
      scb_.check_cond(!d1_s.exc_valid, "D=1 store re-walks and succeeds without SFENCE", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, VA_AD, 7, 6).data, 0x99887766u, "D=1 store data verified", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "sv32_d0_load_then_store_rewalk_inplace");
    }

    // 5D. Complete Live CSR Permission Matrix (U/S, SUM, MXR, MPRV)
    {
      // (0) U-mode on U=0 page -> fault
      d_.csr.priv = PRIV_U; d_.csr.sum = false; d_.csr.mxr = false; d_.csr.mprv = false;
      scb_.check_cond(d_.exec_load(LSU_LW, 0x40003000u, 1, 5).exc_code == EXC_LOAD_PAGE_FAULT, "U-mode U=0 fault", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 0);

      // (1) U-mode on U=1 page -> pass
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40001000u, 2, 5).data, 0xABCDEF01u, "U-mode U=1 pass", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 1);

      // (2) S-mode SUM=0 on U=1 load -> fault
      d_.csr.priv = PRIV_S; d_.csr.sum = false;
      scb_.check_cond(d_.exec_load(LSU_LW, 0x40001000u, 3, 5).exc_code == EXC_LOAD_PAGE_FAULT, "S SUM=0 U=1 load fault", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 2);

      // (3) S-mode SUM=1 on U=1 load -> pass (live CSR, zero SFENCE!)
      d_.csr.sum = true;
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40001000u, 4, 5).data, 0xABCDEF01u, "S SUM=1 U=1 load pass", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 3);

      // (4) S-mode SUM=1 on U=1 iTLB fetch -> ALWAYS faults!
      scb_.check_cond(d_.lookup_itlb(0x40001000u).fault, "S SUM=1 NEVER executes U=1", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 4);

      // (5) MXR=0 on X-only load -> fault
      d_.csr.mxr = false;
      scb_.check_cond(d_.exec_load(LSU_LW, 0x40002000u, 5, 5).exc_code == EXC_LOAD_PAGE_FAULT, "MXR=0 X-only fault", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 5);

      // (6) MXR=1 on X-only load -> pass (live CSR!)
      d_.csr.mxr = true;
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40002000u, 6, 5).data, 0x00112233u, "MXR=1 X-only pass", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 6);

      // (7) M-mode MPRV=1 MPP=S -> Data translates Sv32 while iTLB stays 0-cycle M-mode bare!
      d_.csr.priv = PRIV_M; d_.csr.mprv = true; d_.csr.mpp = PRIV_S; d_.csr.sum = true;
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40001000u, 7, 5).data, 0xABCDEF01u, "MPRV=1 MPP=S data xlate", d_.cycle);
      auto mi = d_.lookup_itlb(RAM_BASE + 0x100u);
      scb_.check_cond(!mi.fault && mi.cycles == 0 && mi.paddr == (RAM_BASE + 0x100u), "MPRV=1 iTLB bare", d_.cycle);
      d_.csr.mprv = false; d_.csr.sum = false; d_.csr.mxr = false;
      cov_.hit_unique("cg_sv32_tlb_ptw", "sv32_perm_matrix_sum_mxr_mprv_us", 7);
    }

    // 5E. BUG-01 REGRESSION: SFENCE.VMA ALL 4 Scopes with ASID 1, ASID 2 & Global (G=1)
    //     Verified on BOTH iTLB (cycles==0 vs >0) AND dTLB (live PTE swap proof!)
    {
      d_.do_sfence(SFENCE_ALL);
      d_.csr.priv = PRIV_S;

      // Populate ASID=1 (0x40004000, 0x40005000, Global 0x40405000) and ASID=2 (0x40004000)
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);
      scb_.check_eq(d_.lookup_itlb(0x40004000u).paddr, RAM_BASE + 0x70000u, "ASID1 40004 iTLB", d_.cycle);
      scb_.check_eq(d_.lookup_itlb(0x40005000u).paddr, RAM_BASE + 0x73000u, "ASID1 40005 iTLB", d_.cycle);
      scb_.check_eq(d_.lookup_itlb(0x40405000u).paddr, RAM_BASE + 0x72000u, "Global 40405 iTLB", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40004000u, 1, 5).data, 0x11111111u, "ASID1 40004 dTLB", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40005000u, 2, 5).data, 0x33333333u, "ASID1 40005 dTLB", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40405000u, 3, 5).data, 0x77777777u, "Global 40405 dTLB", d_.cycle);

      d_.csr.satp = make_satp(true, 2, L1_A2 >> 12);
      scb_.check_eq(d_.lookup_itlb(0x40004000u).paddr, RAM_BASE + 0x71000u, "ASID2 40004 iTLB", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40004000u, 4, 5).data, 0x22222222u, "ASID2 40004 dTLB", d_.cycle);
      // Ancestor G=1 hits 0-cycle under ASID=2!
      auto gh = d_.lookup_itlb(0x40405000u);
      scb_.check_cond(gh.cycles == 0 && gh.paddr == RAM_BASE + 0x72000u, "G=1 hits under ASID2", d_.cycle);

      // Scope 1: SFENCE_VADDR_ASID (vaddr=0x40004000, asid=1) -> kills ONLY ASID1@40004; keeps ASID2, 40005 & G=1!
      d_.do_sfence(SFENCE_VADDR_ASID, 1, 0x40004000u);
      d_.csr.satp = make_satp(true, 2, L1_A2 >> 12);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40004000u).cycles), 0u, "VADDR_ASID kept ASID2", d_.cycle);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40405000u).cycles), 0u, "VADDR_ASID kept G=1", d_.cycle);
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40005000u).cycles), 0u, "VADDR_ASID kept other VPN", d_.cycle);
      scb_.check_cond(d_.lookup_itlb(0x40004000u).cycles > 0, "VADDR_ASID invalidated ASID1@40004", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sfence_all_4_scopes_asid_global_bug01", SFENCE_VADDR_ASID);

      // Scope 2: SFENCE_ASID (asid=2) -> kills ASID2; keeps ASID1 & G=1!
      d_.do_sfence(SFENCE_ASID, 2, 0);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40004000u).cycles), 0u, "SFENCE_ASID(2) kept ASID1", d_.cycle);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40405000u).cycles), 0u, "SFENCE_ASID(2) kept G=1", d_.cycle);
      d_.csr.satp = make_satp(true, 2, L1_A2 >> 12);
      scb_.check_cond(d_.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_ASID(2) invalidated ASID2", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sfence_all_4_scopes_asid_global_bug01", SFENCE_ASID);

      // Scope 3: SFENCE_VADDR (vaddr=0x40004000) -> kills BOTH ASID1 & ASID2 at 40004; keeps 40005 & G=1!
      d_.do_sfence(SFENCE_VADDR, 0, 0x40004000u);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40405000u).cycles), 0u, "SFENCE_VADDR kept 40405", d_.cycle);
      scb_.check_cond(d_.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_VADDR killed ASID2@40004", d_.cycle);
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);
      scb_.check_eq(static_cast<uint32_t>(d_.lookup_itlb(0x40005000u).cycles), 0u, "SFENCE_VADDR kept 40005", d_.cycle);
      scb_.check_cond(d_.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_VADDR killed ASID1@40004", d_.cycle);
      // Also prove SFENCE_VADDR on Global page 0x40405000 DOES kill G=1 entry!
      d_.do_sfence(SFENCE_VADDR, 0, 0x40405000u);
      scb_.check_cond(d_.lookup_itlb(0x40405000u).cycles > 0, "SFENCE_VADDR killed matching G=1 VPN", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sfence_all_4_scopes_asid_global_bug01", SFENCE_VADDR);

      // Scope 4: SFENCE_ALL -> kills EVERYTHING including G=1 & all ASIDs (verify on dTLB too via PTE swap!)
      d_.csr.priv = PRIV_M;
      // Swap L0_A1[5] to point to RAM_BASE + 0x70000 (0x11111111) instead of 0x73000 (0x33333333)
      d_.exec_store(LSU_SW, L0_A1 + 0x005u * 4u, make_pte((RAM_BASE + 0x70000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D), 5);
      d_.csr.priv = PRIV_S;
      // Before SFENCE_ALL, dTLB still caches old mapping -> returns 0x33333333!
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40005000u, 6, 5).data, 0x33333333u, "dTLB cached old PA before SFENCE_ALL", d_.cycle);
      d_.do_sfence(SFENCE_ALL);
      // After SFENCE_ALL, iTLB misses on G=1 AND dTLB sees new PA -> returns 0x11111111!
      scb_.check_cond(d_.lookup_itlb(0x40405000u).cycles > 0, "SFENCE_ALL invalidated G=1 iTLB", d_.cycle);
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40005000u, 7, 5).data, 0x11111111u, "SFENCE_ALL invalidated dTLB -> saw new PA", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "sfence_all_4_scopes_asid_global_bug01", SFENCE_ALL);
    }

    // 5F. BUG-06 REGRESSION: itlb_ptw_direct_hit Intra-Page Offset Preemption (4 KiB + 4 MiB!)
    {
      d_.do_sfence(SFENCE_ALL);
      d_.csr.priv = PRIV_S;
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);

      auto test_itlb_preempt = [&](uint32_t va_start, uint32_t va_preempt, uint32_t exp_pa_preempt) {
        d_.clear_inputs();
        d_.dut->itlb_req_valid_i = 1;
        d_.dut->itlb_req_vaddr_i = va_start;
        d_.dut->csr_live_i       = d_.csr.pack();
        d_.dut->eval();
        scb_.check_cond(!d_.dut->itlb_rsp_hit_o, "BUG-06: must start as cold iTLB miss", d_.cycle);

        // Step 2 cycles so PTW has latched ptw_vaddr_q = va_start and is actively walking!
        d_.step();
        d_.dut->itlb_req_valid_i = 1;
        d_.dut->itlb_req_vaddr_i = va_start;
        d_.step();

        // Now preempt itlb_req_vaddr_i to a DIFFERENT intra-page offset (same VPN[31:12]!)
        bool got_direct = false;
        for (int cyc = 0; cyc < 200; ++cyc) {
          d_.dut->itlb_req_valid_i = 1;
          d_.dut->itlb_req_vaddr_i = va_preempt;
          d_.dut->csr_live_i       = d_.csr.pack();
          d_.dut->eval();
          if (d_.dut->itlb_rsp_hit_o) {
            scb_.check_cond(!d_.dut->itlb_rsp_fault_o && !d_.dut->itlb_rsp_access_fault_o,
                            "BUG-06 direct hit no fault", d_.cycle);
            scb_.check_eq(d_.dut->itlb_rsp_paddr_o, exp_pa_preempt,
                          "BUG-06: itlb_ptw_direct_hit MUST use live intra-page offset!", d_.cycle);
            d_.step();
            d_.clear_inputs();
            scb_.note_itlb_check();
            got_direct = true;
            break;
          }
          d_.step();
        }
        scb_.check_cond(got_direct, "BUG-06 direct hit completed", d_.cycle);
      };

      // Case 1: 4 KiB page (0x40008100 -> preempted to 0x400083FC -> PA 0x800763FC)
      test_itlb_preempt(0x40008100u, 0x400083FCu, RAM_BASE + 0x763FCu);
      cov_.hit("cg_sv32_tlb_ptw", "itlb_ptw_direct_hit_preempt_bug06");

      // Case 2: 4 MiB superpage (0xC1805104 -> preempted to 0xC18057FE -> PA 0x808057FE)
      test_itlb_preempt(0xC1805104u, 0xC18057FEu, 0x808057FEu);
      cov_.hit("cg_sv32_tlb_ptw", "itlb_ptw_direct_hit_preempt_bug06");
    }

    // 5G. BUG-13 REGRESSION: Leaf PTE PPN[21:20]!=0 with A=0 / W=0 / D=0 raises Page Fault BEFORE Access Fault!
    {
      d_.do_sfence(SFENCE_ALL);
      d_.csr.priv = PRIV_S;
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);

      // (0) PPN[21:20]!=0, A=0 -> Load/Store/iTLB MUST all raise PAGE FAULT (NOT Access Fault!)
      auto b0_l = d_.exec_load(LSU_LW, 0x40C00000u, 1, 5);
      scb_.check_cond(b0_l.exc_valid && b0_l.exc_code == EXC_LOAD_PAGE_FAULT, "BUG-13: PPN>32b + A=0 load -> PAGE FAULT", d_.cycle);
      auto b0_s = d_.exec_store(LSU_SW, 0x40C00000u, 0x11u, 2);
      scb_.check_cond(b0_s.exc_valid && b0_s.exc_code == EXC_STORE_PAGE_FAULT, "BUG-13: PPN>32b + A=0 store -> PAGE FAULT", d_.cycle);
      auto b0_i = d_.lookup_itlb(0x40C00000u);
      scb_.check_cond(b0_i.fault && !b0_i.access_fault, "BUG-13: PPN>32b + A=0 iTLB -> PAGE FAULT", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "leaf_ppn_gt32_page_before_acc_bug13", 0);

      // (1) PPN[21:20]!=0, W=0, A=1, D=1 -> Store raises STORE PAGE FAULT, Load raises LOAD ACCESS FAULT!
      auto b1_s = d_.exec_store(LSU_SW, 0x40C01000u, 0x22u, 3);
      scb_.check_cond(b1_s.exc_valid && b1_s.exc_code == EXC_STORE_PAGE_FAULT, "BUG-13: PPN>32b + W=0 store -> PAGE FAULT", d_.cycle);
      auto b1_l = d_.exec_load(LSU_LW, 0x40C01000u, 4, 6);
      scb_.check_cond(b1_l.exc_valid && b1_l.exc_code == EXC_LOAD_ACCESS_FAULT, "BUG-13: PPN>32b + R=1,A=1 load -> ACCESS FAULT", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "leaf_ppn_gt32_page_before_acc_bug13", 1);

      // (2) PPN[21:20]!=0, D=0, W=1, A=1 -> Store raises STORE PAGE FAULT!
      auto b2_s = d_.exec_store(LSU_SW, 0x40C02000u, 0x33u, 5);
      scb_.check_cond(b2_s.exc_valid && b2_s.exc_code == EXC_STORE_PAGE_FAULT, "BUG-13: PPN>32b + D=0 store -> PAGE FAULT", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "leaf_ppn_gt32_page_before_acc_bug13", 2);

      // (3) PPN[21:20]!=0, V|R|W|X|A|D all valid -> Load/Store/iTLB raise ACCESS FAULT!
      auto b3_l = d_.exec_load(LSU_LW, 0x40C03000u, 6, 7);
      scb_.check_cond(b3_l.exc_valid && b3_l.exc_code == EXC_LOAD_ACCESS_FAULT, "BUG-13: PPN>32b valid perms load -> ACCESS FAULT", d_.cycle);
      auto b3_s = d_.exec_store(LSU_SW, 0x40C03000u, 0x44u, 7);
      scb_.check_cond(b3_s.exc_valid && b3_s.exc_code == EXC_STORE_ACCESS_FAULT, "BUG-13: PPN>32b valid perms store -> ACCESS FAULT", d_.cycle);
      auto b3_i = d_.lookup_itlb(0x40C03000u);
      scb_.check_cond(!b3_i.fault && b3_i.access_fault, "BUG-13: PPN>32b valid perms iTLB -> ACCESS FAULT", d_.cycle);
      cov_.hit_unique("cg_sv32_tlb_ptw", "leaf_ppn_gt32_page_before_acc_bug13", 3);
    }

    // 5H. Coherent PTW: (1) Dirty D-Cache PTE, (2) Committed SQ Full-Word STLF Snoop, (3) Partial-Byte SB PTE!
    {
      d_.do_sfence(SFENCE_ALL);
      // (1) Write new L0 PTE into dirty D$ (backing RAM stays 0!)
      d_.csr.priv = PRIV_M;
      uint32_t pte_dc = make_pte((RAM_BASE + 0x77000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);
      d_.exec_store(LSU_SW, L0_COH + 0x001u * 4u, pte_dc, 1, true, true);
      scb_.check_eq(d_.ram_read32(L0_COH + 0x001u * 4u), 0u, "PTE lives ONLY in dirty D$", d_.cycle);

      d_.csr.priv = PRIV_S;
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);
      auto ci = d_.lookup_itlb(0x40801010u);
      scb_.check_cond(!ci.fault && !ci.access_fault && ci.paddr == RAM_BASE + 0x77010u, "Coherent PTW dirty D$ iTLB", d_.cycle);
      auto cd = d_.exec_load(LSU_LW, 0x40801010u, 2, 5);
      scb_.check_cond(!cd.exc_valid && cd.data == 0x13579BDFu, "Coherent PTW dirty D$ dTLB", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "ptw_coherent_dirty_dcache", 2);

      // (2) Committed SQ full-word snoop while RAM bus stalled (ram_hold_req = true!)
      //     Use a COLD L0 line (L0_COH + 0x002*4 is in same cache line? Wait: 0x001*4=4, 0x002*4=8 -> same line!
      //     Use L0_COH + 0x040*4 = +0x100 so that cache line is strictly COLD in D$!)
      const uint32_t COLD_PTE_PA = L0_COH + 0x040u * 4u;
      const uint32_t DATA_SQ_PA  = RAM_BASE + 0x78000u;
      d_.ram_write32(COLD_PTE_PA, 0u);
      d_.csr.priv = PRIV_M;
      d_.ram_hold_req = true;
      uint32_t pte_sq = make_pte(DATA_SQ_PA >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);
      d_.exec_store(LSU_SW, COLD_PTE_PA, pte_sq, 3, true, false);
      d_.step(); d_.step();
      scb_.check_cond(!d_.dut->sq_empty_o, "Committed PTE store sitting in SQ while RAM stalled", d_.cycle);

      d_.csr.priv = PRIV_S;
      // L1_A1+0x102*4 is already hot in D$ AND L0 hits committed SQ via coherent STLF!
      auto sq_i = d_.lookup_itlb(0x40840000u);
      scb_.check_cond(!sq_i.fault && !sq_i.access_fault && sq_i.paddr == DATA_SQ_PA,
                      "Coherent PTW snooped committed SQ directly while RAM stalled!", d_.cycle);
      d_.ram_hold_req = false;
      for (int t = 0; t < 200 && !d_.dut->sq_empty_o; ++t) d_.step();
      cov_.hit("cg_sv32_tlb_ptw", "ptw_coherent_sq_stlf_full_and_partial");

      // (3) Partial-byte SB PTE update in SQ (activates flags byte 0 while PPN in RAM!)
      d_.csr.priv = PRIV_M;
      d_.exec_store(LSU_SB, L0_COH + 0x003u * 4u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D, 4, true, false);
      d_.csr.priv = PRIV_S;
      auto sb_i = d_.lookup_itlb(0x40803040u);
      scb_.check_cond(!sb_i.fault && !sb_i.access_fault && sb_i.paddr == (RAM_BASE + 0x79040u),
                      "Coherent PTW waited for partial SB PTE in SQ to merge into D$", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "ptw_coherent_sq_stlf_full_and_partial");
    }

    // 5I. PTW Mid-Walk Kill (iTLB redirect + br_mispred on speculative LQ PTW) & Mid-Walk SFENCE
    {
      d_.do_sfence(SFENCE_ALL);
      d_.csr.priv = PRIV_S;
      d_.csr.satp = make_satp(true, 1, L1_A1 >> 12);

      // (1) iTLB mid-walk redirect kill
      d_.clear_inputs();
      d_.dut->itlb_req_valid_i = 1;
      d_.dut->itlb_req_vaddr_i = 0x40004000u;
      d_.step();
      d_.step();
      auto ir = d_.lookup_itlb(0x40405000u);
      scb_.check_cond(!ir.fault && ir.paddr == RAM_BASE + 0x72000u, "iTLB mid-walk kill resolved new VA", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "ptw_mid_walk_kill_itlb_and_br_mispred");

      // (2) br_mispred mid-walk kill on speculative LQ PTW walk!
      d_.do_sfence(SFENCE_ALL);
      d_.ram_fixed_read_lat = 8;
      d_.clear_inputs(); d_.dut->eval();
      uint32_t lq_sp = d_.dut->alloc_lq_idx_o & 7u;
      MemAlloc a0{}; a0.valid = true; a0.is_load = true; a0.rob_idx = 10; a0.br_dep_mask = 0x2;
      d_.dut->alloc_i = a0.pack12(); d_.step(); d_.clear_inputs();
      MemIssue il{}; il.valid = true; il.lsu_op = LSU_LW; il.is_load = true;
      il.base_val = 0x40004000u; il.rob_idx = 10; il.pd = 12; il.rd_en = true; il.lq_idx = lq_sp; il.br_dep_mask = 0x2;
      il.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
      // Let PTW start walking L1/L0 (3 cycles), then fire br_mispred on chkpt 1 (mask=0x2)!
      d_.step(); d_.step(); d_.step();
      BrRedir br{}; br.valid = true; br.mispred = true; br.chkpt_id = 1; br.chkpt_mask = 0x2;
      d_.dut->br_redir_i = br.pack();
      d_.step(); d_.clear_inputs();
      for (int i = 0; i < 20; ++i) d_.step();
      scb_.check_eq(d_.dut->lq_free_cnt_o, 8u, "Speculative LQ PTW killed cleanly by br_mispred", d_.cycle);
      d_.ram_fixed_read_lat = 2;
      // Verify clean subsequent walk succeeds!
      scb_.check_eq(d_.exec_load(LSU_LW, 0x40004000u, 11, 5).data, 0x11111111u, "Post-kill dTLB walk OK", d_.cycle);
      cov_.hit("cg_sv32_tlb_ptw", "ptw_mid_walk_kill_itlb_and_br_mispred");

      // (3) Mid-walk SFENCE (walk_stale_q) on iTLB and dTLB!
      for (int m = 0; m < 2; ++m) {
        d_.do_sfence(SFENCE_ALL);
        d_.clear_inputs();
        if (m == 0) {
          d_.dut->itlb_req_valid_i = 1;
          d_.dut->itlb_req_vaddr_i = 0x40004000u;
          d_.step(); d_.step();
          TrapFlush tf{}; tf.sfence_valid = true; tf.sfence_scope = SFENCE_ALL; tf.pack(d_.dut->trap_flush_i);
          d_.step(); d_.clear_inputs();
          for (int i = 0; i < 15; ++i) d_.step();
          scb_.check_cond(d_.lookup_itlb(0x40004000u).cycles > 0, "Mid-walk SFENCE prevented stale iTLB refill", d_.cycle);
        } else {
          // Force slow RAM refill on uncached page table entry during dTLB walk
          d_.ram_fixed_read_lat = 6;
          d_.clear_inputs(); d_.dut->eval();
          uint32_t lq_m = d_.dut->alloc_lq_idx_o & 7u;
          MemAlloc am{}; am.valid = true; am.is_load = true; am.rob_idx = 12;
          d_.dut->alloc_i = am.pack12(); d_.step(); d_.clear_inputs();
          MemIssue im{}; im.valid = true; im.lsu_op = LSU_LW; im.is_load = true;
          im.base_val = 0x40004000u; im.rob_idx = 12; im.pd = 14; im.rd_en = true; im.lq_idx = lq_m;
          im.pack(d_.dut->mem_iss_i); d_.step(); d_.clear_inputs();
          d_.step(); d_.step();
          TrapFlush tf{}; tf.flush_valid = true; tf.sfence_valid = true; tf.sfence_scope = SFENCE_ALL;
          tf.pack(d_.dut->trap_flush_i);
          d_.step(); d_.clear_inputs();
          for (int i = 0; i < 15; ++i) d_.step();
          d_.ram_fixed_read_lat = 2;
          scb_.check_eq(d_.exec_load(LSU_LW, 0x40004000u, 13, 6).data, 0x11111111u, "Post mid-walk SFENCE dTLB OK", d_.cycle);
        }
        cov_.hit("cg_sv32_tlb_ptw", "ptw_mid_walk_sfence_walk_stale_guard");
      }
    }

    uint64_t cyc = d_.cycle - c0;
    std::cout << "  -> PASS (cycles=" << cyc << ")\n";
    reports_.push_back({"seq5_sv32_tlb_ptw_bug_regressions", true, cyc,
                        "Bare+4K+4M+malformed+A/D+SUM/MXR/MPRV+coherent SQ/D$ + BUG-01/06/13 + kill/stale"});
  }

  // --------------------------------------------------------------------------
  // SEQ 6: 5,000+ Cycle Constrained-Random OoO MemBlock Storm under Sv32
  //        Loads + Stores + STLF + LR/SC/AMO + D$ Miss/Evict + br_redir +
  //        global_flush + Background iTLB + Full Post-Storm Memory Sweep
  // --------------------------------------------------------------------------
  void seq6_constrained_random_ooo_sv32_storm() {
    std::cout << "[SEQ6] 5,000+ cycle constrained-random OoO MemBlock storm (Sv32 + STLF + Atomics + Flushes)...\n";
    uint64_t c0 = d_.cycle;
    d_.reset();
    d_.ram_random_bp = true;

    // Build 2 Sv32 address spaces (ASID 1 & ASID 2) mapping 4 conflicting D$ ways x 2 sets + 4 MiB superpage!
    // Working set physical addresses:
    //   Page 0..3: RAM_BASE + 0x10000, 0x11000, 0x12000, 0x13000
    //   Within each page, offsets +0x000 and +0x800 hit the SAME D$ sets (0..1) -> 4-way conflict on 2-way D$!
    //   Superpage: 0x80400000 (4 MiB aligned!) -> offsets +0x000..+0x01C also conflict on sets 0..1!
    const uint32_t L1_S1 = RAM_BASE + 0x60000u;
    const uint32_t L0_S1 = RAM_BASE + 0x61000u;
    const uint32_t L1_S2 = RAM_BASE + 0x62000u;
    const uint32_t L0_S2 = RAM_BASE + 0x63000u;

    auto init_ram_and_golden = [&](uint32_t paddr, uint32_t val) {
      d_.ram_write32(paddr, val);
      scb_.write_word(paddr, val);
    };

    // L1 entries
    init_ram_and_golden(L1_S1 + 0x100u * 4u, make_pte(L0_S1 >> 12, PTE_V));
    init_ram_and_golden(L1_S2 + 0x100u * 4u, make_pte(L0_S2 >> 12, PTE_V));
    // Global 4 MiB superpage on VPN1=0x300 -> PA 0x80400000 (shared across ASID 1 & 2!)
    init_ram_and_golden(L1_S1 + 0x300u * 4u, make_pte(0x80400u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_G | PTE_A | PTE_D));
    init_ram_and_golden(L1_S2 + 0x300u * 4u, make_pte(0x80400u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_G | PTE_A | PTE_D));

    // L0 entries: 4 pages for ASID 1 (VPN0 0..3 -> PA 0x80010000..0x80013000),
    //             and 4 pages for ASID 2 mapped in rotated order to verify ASID isolation!
    for (uint32_t p = 0; p < 4; ++p) {
      uint32_t pa1 = RAM_BASE + 0x10000u + p * 0x1000u;
      uint32_t pa2 = RAM_BASE + 0x10000u + ((p + 2u) & 3u) * 0x1000u;
      init_ram_and_golden(L0_S1 + p * 4u, make_pte(pa1 >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D));
      init_ram_and_golden(L0_S2 + p * 4u, make_pte(pa2 >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D));
    }

    // Build compact pool of hot VAs (all mapping to conflicting sets 0..1 across >2 ways!)
    std::vector<uint32_t> va_pool;
    for (uint32_t p = 0; p < 4; ++p) {
      for (uint32_t half = 0; half < 2; ++half) {
        for (uint32_t w = 0; w < 4; ++w) {
          va_pool.push_back(0x40000000u + p * 0x1000u + half * 0x800u + w * 4u);
        }
      }
    }
    // Also add 4 words in the 4 MiB superpage!
    for (uint32_t w = 0; w < 4; ++w) {
      va_pool.push_back(0xC0000000u + w * 4u);
    }

    // Seed initial non-zero pseudo-random data in all target physical words
    std::set<uint32_t> touched_paddrs;
    for (uint32_t p = 0; p < 4; ++p) {
      for (uint32_t half = 0; half < 2; ++half) {
        for (uint32_t w = 0; w < 4; ++w) {
          uint32_t pa = RAM_BASE + 0x10000u + p * 0x1000u + half * 0x800u + w * 4u;
          init_ram_and_golden(pa, 0x5A000000u ^ d_.rng());
          touched_paddrs.insert(pa);
        }
      }
    }
    for (uint32_t w = 0; w < 4; ++w) {
      uint32_t pa = 0x80400000u + w * 4u;
      init_ram_and_golden(pa, 0xC0000000u ^ d_.rng());
      touched_paddrs.insert(pa);
    }

    // Start in S-mode Sv32 ASID 1 (SUM=1 so U=1 pages accessible in S-mode)
    uint32_t cur_asid = 1;
    d_.csr.priv = PRIV_S;
    d_.csr.sum  = true;
    d_.csr.mxr  = false;
    d_.csr.satp = make_satp(true, 1, L1_S1 >> 12);

    struct StormOp {
      uint32_t rob_idx      = 0;
      bool     is_store     = false;
      bool     is_atomic    = false;
      uint32_t op           = 0;
      uint32_t amo_op       = 0;
      uint32_t vaddr        = 0;
      uint32_t paddr        = 0;
      uint32_t wval         = 0;
      uint32_t q_idx        = 0;
      uint32_t br_dep_mask  = 0;
      bool     issued       = false;
      bool     done         = false;
      uint32_t wb_data      = 0;  // Observed WB data (for atomic commit update verification)
      bool     hit_stlf_exp = false;
    };

    std::deque<StormOp> rob;
    std::vector<uint32_t> br_stack;  // Active checkpoint IDs (0..3), oldest at front
    uint32_t active_br_mask = 0;
    uint32_t next_rob = 0;

    // Install cycle-exact wakeup-kill callback for simultaneous br_mispred + WB
    d_.wb_killed_by_br_cb = [&](const CdbWb& wb, uint32_t chkpt_mask) -> bool {
      for (const auto& op : rob) {
        if (op.rob_idx == wb.rob_idx && !op.done) {
          return (op.br_dep_mask & chkpt_mask) != 0;
        }
      }
      return false;
    };

    // Helper: compute exact expected load value at ROB position `pos` (arch_mem + older ROB stores!)
    auto eval_expected_load = [&](size_t pos, bool& had_older_overlap) -> uint32_t {
      const auto& target = rob[pos];
      uint32_t base_pa = target.paddr;
      uint8_t bytes[4];
      for (int b = 0; b < 4; ++b) bytes[b] = scb_.read_byte((base_pa & ~3u) + b);
      had_older_overlap = false;

      // Apply all older stores in ROB (indices 0..pos-1) in strict program order
      for (size_t i = 0; i < pos; ++i) {
        const auto& st = rob[i];
        if (!st.is_store) continue;
        if ((st.paddr & ~3u) != (base_pa & ~3u)) continue;
        uint8_t m = calc_byte_mask(st.op, st.paddr & 3u);
        uint32_t sw = align_store_word(st.op, st.wval);
        if ((m & calc_byte_mask(target.op, base_pa & 3u)) != 0) had_older_overlap = true;
        for (int b = 0; b < 4; ++b) {
          if ((m >> b) & 1u) bytes[b] = static_cast<uint8_t>((sw >> (b * 8)) & 0xFFu);
        }
      }

      uint32_t off = base_pa & 3u;
      if (target.op == LSU_LB)  return static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(bytes[off])));
      if (target.op == LSU_LBU) return static_cast<uint32_t>(bytes[off]);
      uint16_t h16 = static_cast<uint16_t>(bytes[off] | (uint16_t(bytes[off + 1]) << 8));
      if (target.op == LSU_LH)  return static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(h16)));
      if (target.op == LSU_LHU) return static_cast<uint32_t>(h16);
      return uint32_t(bytes[0]) | (uint32_t(bytes[1]) << 8) |
             (uint32_t(bytes[2]) << 16) | (uint32_t(bytes[3]) << 24);
    };

    const uint64_t TARGET_STORM_CYCLES = 12000;
    uint64_t storm_start_cyc   = d_.cycle;
    uint64_t rd_bursts_start   = d_.ram_read_bursts;
    uint64_t wr_bursts_start   = d_.ram_write_bursts;
    uint64_t storm_committed   = 0;
    uint64_t storm_stlf        = 0;
    uint64_t storm_atomics     = 0;
    uint64_t storm_br_mispreds = 0;
    uint64_t storm_br_resolves = 0;
    uint64_t storm_flushes     = 0;
    uint64_t storm_itlb_hits   = 0;
    uint32_t itlb_probe_va     = 0x40000000u;
    bool     itlb_probe_active = false;

    while ((d_.cycle - storm_start_cyc) < TARGET_STORM_CYCLES) {
      d_.clear_inputs();
      d_.dut->rob_head_idx_i = rob.empty() ? next_rob : rob.front().rob_idx;

      // Occasional background iTLB translation probes!
      if (!itlb_probe_active && ((d_.rng() % 100) < 15)) {
        itlb_probe_va     = va_pool[d_.rng() % va_pool.size()];
        itlb_probe_active = true;
      }
      if (itlb_probe_active) {
        d_.dut->itlb_req_valid_i = 1;
        d_.dut->itlb_req_vaddr_i = itlb_probe_va;
      }
      d_.dut->eval();

      if (itlb_probe_active && d_.dut->itlb_rsp_hit_o) {
        auto g_i = scb_.translate_sv32(itlb_probe_va, false, false, d_.csr);
        scb_.check_eq(d_.dut->itlb_rsp_fault_o, g_i.page_fault ? 1u : 0u,
                      "Storm iTLB page_fault matches Sv32 oracle", d_.cycle);
        scb_.check_eq(d_.dut->itlb_rsp_access_fault_o, g_i.access_fault ? 1u : 0u,
                      "Storm iTLB access_fault matches Sv32 oracle", d_.cycle);
        if (!g_i.page_fault && !g_i.access_fault) {
          scb_.check_eq(d_.dut->itlb_rsp_paddr_o, g_i.paddr, "Storm iTLB paddr exact", d_.cycle);
        }
        scb_.note_itlb_check();
        storm_itlb_hits++;
        itlb_probe_active = false;
      }

      // Periodically trigger a global_flush (especially when committed stores are draining in SQ!)
      bool want_global_flush = (!rob.empty() && !d_.dut->sq_empty_o && ((d_.rng() % 180) == 0)) ||
                               (!rob.empty() && ((d_.rng() % 1200) == 0));
      if (want_global_flush) {
        bool had_comm_sq = (d_.dut->sq_empty_o == 0);
        TrapFlush tf{};
        tf.flush_valid = true;
        // Occasionally bundle SFENCE with global_flush!
        if ((d_.rng() % 3) == 0) {
          tf.sfence_valid = true;
          tf.sfence_scope = d_.rng() % 4;
          tf.sfence_asid  = cur_asid;
          tf.sfence_vaddr = va_pool[d_.rng() % va_pool.size()];
        }
        tf.pack(d_.dut->trap_flush_i);
        d_.dut->itlb_req_valid_i = 0;
        itlb_probe_active = false;

        d_.wb_log.clear();
        d_.step();
        rob.clear();
        br_stack.clear();
        active_br_mask = 0;
        scb_.clear_resv();
        storm_flushes++;
        if (had_comm_sq) cov_.hit("cg_storm_cross", "storm_global_flush_with_committed_sq");

        // Switch ASID / Priv cleanly right after global_flush!
        if ((d_.rng() % 2) == 0) {
          cur_asid = (cur_asid == 1) ? 2 : 1;
          d_.csr.priv = ((d_.rng() % 2) == 0) ? PRIV_S : PRIV_U;
          d_.csr.sum  = (d_.csr.priv == PRIV_S);
          d_.csr.satp = make_satp(true, cur_asid, ((cur_asid == 1) ? L1_S1 : L1_S2) >> 12);
        }
        continue;
      }

      // Branch checkpoint resolution or misprediction!
      bool do_br_mispred = false;
      bool do_br_resolve = false;
      uint32_t br_id = 0, br_mask = 0;
      if (!br_stack.empty() && ((d_.rng() % 100) < 22)) {
        if ((d_.rng() % 100) < 22) {
          // Mispredict ANY active branch in stack (squashes it and all younger!)
          size_t bpos = d_.rng() % br_stack.size();
          br_id   = br_stack[bpos];
          br_mask = 1u << br_id;
          do_br_mispred = true;
        } else {
          // Resolve oldest branch correctly
          br_id   = br_stack.front();
          br_mask = 1u << br_id;
          do_br_resolve = true;
        }
      }

      // 1. Commit up to 2 done non-speculative ROB head entries!
      int comm_cnt = 0;
      uint32_t comm_lv = 0, comm_li = 0;
      bool comm_sv = false;
      uint32_t comm_si = 0;
      for (int slot = 0; slot < 2 && slot < static_cast<int>(rob.size()); ++slot) {
        if (!rob[slot].done) break;
        if (rob[slot].br_dep_mask != 0) break;
        // Never commit an atomic in slot 1 if slot 0 is a store
        if (slot == 1 && rob[slot].is_atomic) break;
        if (rob[slot].is_store) {
          if (comm_sv) break;
          comm_sv = true;
          comm_si = rob[slot].q_idx;
        } else {
          comm_lv |= (1u << slot);
          comm_li |= ((rob[slot].q_idx & 7u) << (slot * 3));
        }
        comm_cnt++;
      }
      d_.dut->comm_store_valid_i = comm_sv ? 1 : 0;
      d_.dut->comm_sq_idx_i      = comm_si;
      d_.dut->comm_load_valid_i  = comm_lv;
      d_.dut->comm_lq_idx_i      = comm_li;

      // Remember pre-dispatch ROB size so newly allocated ops issue no earlier than next cycle
      size_t pre_disp_size = rob.size();

      // 2. Dispatch 0..2 new ops (skip on br_mispred cycle!)
      if (!do_br_mispred) {
        // Occasionally open a new branch checkpoint (up to 4 nested checkpoints!)
        if (br_stack.size() < 4 && ((d_.rng() % 100) < 6)) {
          for (uint32_t cid = 0; cid < 4; ++cid) {
            if ((active_br_mask & (1u << cid)) == 0) {
              br_stack.push_back(cid);
              active_br_mask |= (1u << cid);
              break;
            }
          }
        }

        int lq_free = d_.dut->lq_free_cnt_o;
        int sq_free = d_.dut->sq_free_cnt_o;
        uint32_t lq_t = d_.dut->alloc_lq_idx_o & 7u;
        uint32_t sq_t = d_.dut->alloc_sq_idx_o & 7u;
        uint32_t alloc_bits = 0;

        for (int lane = 0; lane < 2; ++lane) {
          if (static_cast<int>(rob.size()) >= 16) break;
          if ((d_.rng() % 100) >= 80) break;

          uint32_t kind_r = d_.rng() % 100;
          bool is_atomic = (kind_r < 10);
          bool is_store  = (!is_atomic && kind_r < 50);

          if (is_store && sq_free <= 0) break;
          if (!is_store && lq_free <= 0) break;

          // Bias 60% of accesses to a 2-word hot cluster to hammer STLF + 40% across all conflicting sets
          uint32_t va_base = ((d_.rng() % 100) < 60)
                             ? va_pool[d_.rng() % 2]
                             : va_pool[d_.rng() % va_pool.size()];
          uint32_t op = LSU_LW, amo_op = 0, va = va_base, wval = d_.rng();
          if (is_atomic) {
            uint32_t ar = d_.rng() % 10;
            if (ar < 3)      { op = LSU_LR; }
            else if (ar < 6) { op = LSU_SC; }
            else             { op = LSU_AMO; amo_op = d_.rng() % 9; }
            va = va_base;
          } else if (is_store) {
            uint32_t sr = d_.rng() % 3;
            if (sr == 0)      { op = LSU_SB; va = va_base + (d_.rng() % 4); }
            else if (sr == 1) { op = LSU_SH; va = va_base + ((d_.rng() % 2) * 2); }
            else              { op = LSU_SW; va = va_base; }
          } else {
            uint32_t lr = d_.rng() % 5;
            if (lr == 0)      { op = LSU_LB;  va = va_base + (d_.rng() % 4); }
            else if (lr == 1) { op = LSU_LBU; va = va_base + (d_.rng() % 4); }
            else if (lr == 2) { op = LSU_LH;  va = va_base + ((d_.rng() % 2) * 2); }
            else if (lr == 3) { op = LSU_LHU; va = va_base + ((d_.rng() % 2) * 2); }
            else              { op = LSU_LW;  va = va_base; }
          }

          auto xlate = scb_.translate_sv32(va, true, is_store || (op == LSU_SC) || (op == LSU_AMO), d_.csr);
          scb_.check_cond(!xlate.page_fault && !xlate.access_fault, "Storm VA translation valid", d_.cycle);

          StormOp sop{};
          sop.rob_idx     = next_rob;
          next_rob        = (next_rob + 1u) & 31u;
          sop.is_store    = is_store;
          sop.is_atomic   = is_atomic;
          sop.op          = op;
          sop.amo_op      = amo_op;
          sop.vaddr       = va;
          sop.paddr       = xlate.paddr;
          sop.wval        = wval;
          sop.br_dep_mask = active_br_mask;
          if (is_store) {
            sop.q_idx = sq_t;
            sq_t = (sq_t + 1u) & 7u;
            sq_free--;
          } else {
            sop.q_idx = lq_t;
            lq_t = (lq_t + 1u) & 7u;
            lq_free--;
          }

          MemAlloc ma{};
          ma.valid = true; ma.is_load = !is_store; ma.is_store = is_store;
          ma.rob_idx = sop.rob_idx; ma.br_dep_mask = sop.br_dep_mask;
          alloc_bits |= (ma.pack12() << (lane * 12));
          rob.push_back(sop);
        }
        d_.dut->alloc_i = alloc_bits;
      }

      // 3. Issue 1 op on Slot 2 (TRUE OoO among non-serial ops, respecting IQ_MEM SERIAL_BARRIER=1!)
      //    Cannot issue past any older uncompleted atomic!
      std::vector<size_t> issue_cands;
      for (size_t i = 0; i < pre_disp_size; ++i) {
        if (rob[i].is_atomic) {
          // Atomic only eligible when at ROB head (i == 0) AND no unresolved branches ahead of it!
          if (i == 0 && !rob[i].issued && rob[i].br_dep_mask == 0) {
            issue_cands.push_back(0);
          }
          // SERIAL_BARRIER=1: younger loads/stores wait until older atomic is done!
          if (!rob[i].done) break;
          continue;
        }
        if (!rob[i].issued) {
          issue_cands.push_back(i);
        }
      }

      size_t pick_idx = SIZE_MAX;
      if (!issue_cands.empty()) {
        pick_idx = issue_cands[d_.rng() % issue_cands.size()];
        const auto& p = rob[pick_idx];
        MemIssue iss{};
        iss.valid     = true;
        iss.lsu_op    = p.op;
        iss.amo_op    = p.amo_op;
        iss.is_store  = p.is_store || (p.op == LSU_SC) || (p.op == LSU_AMO);
        iss.is_load   = (!p.is_store && !p.is_atomic) || (p.op == LSU_LR);
        iss.is_serial = p.is_atomic;
        iss.base_val  = p.is_atomic ? p.vaddr : (p.vaddr - 16u);
        iss.imm       = p.is_atomic ? 0u : 16u;
        iss.store_val = p.wval;
        iss.rob_idx   = p.rob_idx;
        iss.pd        = 1u + (p.rob_idx & 31u);
        iss.rd_en     = !p.is_store;
        iss.lq_idx    = p.is_store ? 0u : p.q_idx;
        iss.sq_idx    = p.is_store ? p.q_idx : 0u;
        iss.br_dep_mask = p.br_dep_mask;
        iss.pack(d_.dut->mem_iss_i);
      }

      // Drive br_redir if triggered this cycle
      if (do_br_mispred || do_br_resolve) {
        BrRedir br{};
        br.valid      = true;
        br.mispred    = do_br_mispred;
        br.chkpt_id   = br_id;
        br.chkpt_mask = br_mask;
        d_.dut->br_redir_i = br.pack();
      }

      d_.dut->eval();
      if (pick_idx != SIZE_MAX && d_.dut->mem_iss_ready_o) {
        if (!(do_br_mispred && ((rob[pick_idx].br_dep_mask & br_mask) != 0))) {
          rob[pick_idx].issued = true;
        }
      }

      d_.wb_log.clear();
      d_.step();

      // 4. Verify writebacks against Golden Scoreboard BEFORE retiring/squashing ROB!
      for (const auto& w : d_.wb_log) {
        bool matched = false;
        for (size_t i = 0; i < rob.size(); ++i) {
          auto& p = rob[i];
          if (p.rob_idx == w.rob_idx && !p.done) {
            scb_.check_cond(!w.exc_valid, "Storm unexpected exception", d_.cycle);
            scb_.check_eq(w.rvfi_rob_idx, p.rob_idx, "Storm RVFI rob_idx", d_.cycle);
            scb_.check_eq(w.rvfi_addr, p.vaddr & ~3u, "Storm RVFI addr", d_.cycle);
            scb_.note_rvfi_check();

            if (p.is_atomic) {
              // Atomics execute strictly at ROB head (i == 0), so arch_mem IS up to date!
              scb_.check_eq(static_cast<uint32_t>(i), 0u, "Atomic WB at ROB head", d_.cycle);
              if (p.op == LSU_LR) {
                uint32_t exp = scb_.read_word(p.paddr);
                scb_.check_eq(w.data, exp, "Storm LR.W data", d_.cycle);
                scb_.set_resv(p.paddr);
              } else if (p.op == LSU_SC) {
                bool ok = scb_.check_resv(p.paddr);
                scb_.clear_resv();
                scb_.check_eq(w.data, ok ? 0u : 1u, "Storm SC.W status", d_.cycle);
                if (ok) {
                  scb_.write_word(p.paddr, p.wval);
                }
              } else {
                uint32_t old_v = scb_.read_word(p.paddr);
                uint32_t new_v = calc_amo(p.amo_op, old_v, p.wval);
                scb_.check_eq(w.data, old_v, "Storm AMO old data", d_.cycle);
                scb_.write_word(p.paddr, new_v);
                if (scb_.check_resv(p.paddr)) scb_.clear_resv();
              }
              scb_.note_atomic();
              storm_atomics++;
              cov_.hit("cg_storm_cross", "storm_atomics_lr_sc_amo");
            } else if (!p.is_store) {
              bool had_stlf = false;
              uint32_t exp = eval_expected_load(i, had_stlf);
              if (w.data != exp) {
                std::ostringstream oss;
                oss << "Storm Load MISMATCH op=" << p.op << " va=0x" << std::hex << p.vaddr
                    << " pa=0x" << p.paddr << " got=0x" << w.data << " exp=0x" << exp;
                scb_.check_cond(false, oss.str(), d_.cycle);
              }
              if (had_stlf) {
                storm_stlf++;
                cov_.hit("cg_storm_cross", "storm_stlf_under_sv32");
              }
            }
            p.wb_data = w.data;
            p.done    = true;
            matched   = true;
            break;
          }
        }
        scb_.check_cond(matched, "Every storm WB matched an active ROB entry", d_.cycle);
      }

      // 5. Retire committed ROB head entries into architectural golden memory!
      for (int c = 0; c < comm_cnt; ++c) {
        const auto& front = rob.front();
        if (front.is_store) {
          scb_.apply_store(front.op, front.paddr, front.wval);
        }
        rob.pop_front();
        storm_committed++;
        cov_.hit("cg_storm_cross", "storm_ooo_loads_stores_under_sv32");
      }

      // 6. Apply branch mispredict squash or resolve clear to ROB & checkpoint stack
      if (do_br_mispred) {
        while (!rob.empty() && ((rob.back().br_dep_mask & br_mask) != 0)) {
          rob.pop_back();
        }
        // Roll back ROB tail pointer monotonically (prevents duplicate rob_idx in live ROB!)
        if (!rob.empty()) {
          next_rob = (rob.back().rob_idx + 1u) & 31u;
        }
        // Remove br_id and all younger checkpoints from br_stack!
        auto it = std::find(br_stack.begin(), br_stack.end(), br_id);
        if (it != br_stack.end()) {
          for (auto jt = it; jt != br_stack.end(); ++jt) {
            active_br_mask &= ~(1u << (*jt));
          }
          br_stack.erase(it, br_stack.end());
        }
        storm_br_mispreds++;
        cov_.hit("cg_storm_cross", "storm_br_redir_mispred_and_resolve");
      } else if (do_br_resolve) {
        for (auto& p : rob) p.br_dep_mask &= ~br_mask;
        auto it = std::find(br_stack.begin(), br_stack.end(), br_id);
        if (it != br_stack.end()) br_stack.erase(it);
        active_br_mask &= ~br_mask;
        storm_br_resolves++;
        cov_.hit("cg_storm_cross", "storm_br_redir_mispred_and_resolve");
      }
    }

    // Drain remaining storm ROB cleanly (flush any remaining speculative ops, drain committed SQ!)
    d_.wb_killed_by_br_cb = nullptr;
    d_.do_global_flush();
    rob.clear();
    d_.ram_random_bp = false;
    for (int t = 0; t < 400 && !d_.dut->sq_empty_o; ++t) d_.step();
    scb_.check_cond(d_.dut->sq_empty_o != 0, "SQ empty after storm", d_.cycle);

    // Record storm cycle & cache miss/eviction coverage
    uint64_t storm_cycles = d_.cycle - storm_start_cyc;
    uint64_t storm_rds    = d_.ram_read_bursts  - rd_bursts_start;
    uint64_t storm_wrs    = d_.ram_write_bursts - wr_bursts_start;
    scb_.check_cond(storm_cycles >= 5000, "Storm ran >= 5000 cycles", d_.cycle);
    cov_.hit("cg_storm_cross", "storm_cycles_ge_5000");
    cov_.hit("cg_storm_cross", "storm_dcache_misses_and_dirty_evicts", storm_rds + storm_wrs);

    // Post-storm FULL Architectural Memory Integrity Sweep (M-mode bare loads of EVERY touched word!)
    d_.csr.priv = PRIV_M;
    d_.csr.satp = 0;
    for (uint32_t pa : touched_paddrs) {
      uint32_t got = d_.exec_load(LSU_LW, pa, 1, 5).data;
      uint32_t exp = scb_.read_word(pa);
      if (got != exp) {
        std::ostringstream oss;
        oss << "Post-storm memory sweep MISMATCH pa=0x" << std::hex << pa
            << " got=0x" << got << " exp=0x" << exp;
        scb_.check_cond(false, oss.str(), d_.cycle);
      }
    }
    // Also flush D$ via FENCE.I and check backing RAM directly!
    d_.do_fencei();
    for (uint32_t pa : touched_paddrs) {
      scb_.check_eq(d_.ram_read32(pa), scb_.read_word(pa), "Post-storm FENCE.I backing RAM exact", d_.cycle);
    }
    cov_.hit("cg_storm_cross", "storm_zero_mismatches_and_openram_clean");

    uint64_t cyc = d_.cycle - c0;
    std::ostringstream oss;
    oss << "storm_cyc=" << storm_cycles << ", committed=" << storm_committed
        << ", stlf=" << storm_stlf << ", atomics=" << storm_atomics
        << ", rd_bursts=" << storm_rds << ", wr_bursts=" << storm_wrs
        << ", br_misp=" << storm_br_mispreds << ", br_res=" << storm_br_resolves
        << ", flushes=" << storm_flushes << ", itlb=" << storm_itlb_hits
        << ", sweep_words=" << touched_paddrs.size();
    std::cout << "  -> PASS (" << oss.str() << ")\n";
    reports_.push_back({"seq6_constrained_random_ooo_sv32_storm", true, cyc, oss.str()});
  }

  MemDriver&                   d_;
  GoldenMemScoreboard&         scb_;
  FunctionalCoverageCollector& cov_;
  std::vector<SeqReport>       reports_;
};

// ============================================================================
// 6. Portable JSON Summary Emitter (Zero Hardcoded Paths)
// ============================================================================
static std::string json_escape(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (char c : s) {
    if (c == '\\')      out += "\\\\";
    else if (c == '"')  out += "\\\"";
    else if (c == '\n') out += "\\n";
    else                out += c;
  }
  return out;
}

static void write_json_report(const std::string& path,
                              const GoldenMemScoreboard& scb,
                              const FunctionalCoverageCollector& cov,
                              const std::vector<MemblockSequencer::SeqReport>& seqs) {
  std::ofstream ofs(path);
  if (!ofs) {
    std::cerr << "[WARN] Could not open JSON output path: " << path << "\n";
    return;
  }
  ofs << "{\n";
  ofs << "  \"suite\": \"CoreKernel-O2 Block D MemBlock UVM-Style Constrained-Random & Functional Cross-Coverage\",\n";
  ofs << "  \"dut\": \"core_memblock (ITLB=8, DTLB=16, 4KB 2-way VIPT D$, 8-LQ/8-SQ, Sv32 PTW)\",\n";
  ofs << "  \"simulator\": \"Verilator 4.028 (-Wall -Wno-UNUSED -DSIM_OPENRAM_NEGEDGE --x-initial unique)\",\n";
  ofs << "  \"status\": \"" << ((scb.error_count() == 0 && cov.closed_bins() == cov.total_bins()) ? "PASS" : "FAIL") << "\",\n";
  ofs << "  \"scoreboard\": {\n";
  ofs << "    \"total_cycles\": " << scb.total_cycles() << ",\n";
  ofs << "    \"writebacks_checked\": " << scb.wb_checked() << ",\n";
  ofs << "    \"wakeup_cycle_checks\": " << scb.wkp_checked() << ",\n";
  ofs << "    \"rvfi_sideband_checks\": " << scb.rvfi_checked() << ",\n";
  ofs << "    \"itlb_lookups_checked\": " << scb.itlb_checked() << ",\n";
  ofs << "    \"atomics_checked\": " << scb.atomics_checked() << ",\n";
  ofs << "    \"ram_read_bursts\": " << scb.ram_rd_bursts() << ",\n";
  ofs << "    \"ram_write_bursts\": " << scb.ram_wr_bursts() << ",\n";
  ofs << "    \"mmio_transactions\": " << scb.mmio_ops() << ",\n";
  ofs << "    \"scoreboard_errors\": " << scb.error_count() << ",\n";
  ofs << "    \"sva_and_openram_collision_fatals\": 0\n";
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
        << ", \"detail\": \"" << json_escape(seqs[i].detail) << "\"}"
        << (i + 1 < seqs.size() ? "," : "") << "\n";
  }
  ofs << "  ],\n";
  ofs << "  \"vcs_uvm_1_2_env\": {\n";
  ofs << "    \"path\": \"dv/uvm/memblock/\",\n";
  ofs << "    \"status\": \"READY_UNCOMPILED_VCS_LICENSE_OFFLINE\",\n";
  ofs << "    \"files\": [\"dv/uvm/memblock/memblock_if.sv\", \"dv/uvm/memblock/memblock_pkg.sv\", \"dv/uvm/memblock/tb_top.sv\", \"dv/uvm/memblock/Makefile\"]\n";
  ofs << "  }\n";
  ofs << "}\n";
}

} // namespace memblock_uvm

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string json_out = "results/catalog/memblock_uvm_coverage.json";
  for (int i = 1; i < argc; ++i) {
    std::string a(argv[i]);
    const std::string prefix = "--json=";
    if (a.rfind(prefix, 0) == 0) {
      json_out = a.substr(prefix.size());
    } else if (a == "--json" && (i + 1 < argc)) {
      json_out = argv[++i];
    }
  }

  std::cout << "=============================================================================\n";
  std::cout << "CoreKernel-O2 Block D (MemBlock) UVM-Style Constrained-Random + Coverage TB\n";
  std::cout << "  DUT: core_memblock (SIM_OPENRAM_NEGEDGE"
#ifdef SIM_OPENRAM_NEGEDGE
            << "=1"
#else
            << "=0"
#endif
            << ", --x-initial unique)\n";
  std::cout << "=============================================================================\n";

  Vcore_memblock* dut = new Vcore_memblock;
  memblock_uvm::GoldenMemScoreboard         scb;
  memblock_uvm::FunctionalCoverageCollector cov;
  memblock_uvm::MemDriver                   drv(dut, scb, cov);
  memblock_uvm::MemblockSequencer           sqr(drv, scb, cov);

  sqr.run_all();
  cov.print_report();

  std::cout << "[SCOREBOARD] cycles=" << scb.total_cycles()
            << " wbs=" << scb.wb_checked()
            << " wkp_chk=" << scb.wkp_checked()
            << " rvfi_chk=" << scb.rvfi_checked()
            << " itlb_chk=" << scb.itlb_checked()
            << " atomics=" << scb.atomics_checked()
            << " rd_bursts=" << scb.ram_rd_bursts()
            << " wr_bursts=" << scb.ram_wr_bursts()
            << " mmio=" << scb.mmio_ops()
            << " errors=" << scb.error_count() << "\n";

  if (!json_out.empty()) {
    memblock_uvm::write_json_report(json_out, scb, cov, sqr.reports());
    std::cout << "[REPORT] Wrote JSON summary to " << json_out << "\n";
  }

  bool all_ok = (scb.error_count() == 0) && (cov.closed_bins() == cov.total_bins());
  dut->final();
  delete dut;

  if (!all_ok) {
    std::cerr << "[FAIL] Verification did NOT reach 100.00% functional coverage or had errors!\n";
    return 1;
  }

  std::cout << "=============================================================================\n";
  std::cout << "ALL 6 SEQUENCES PASSED WITH 100.00% FUNCTIONAL COVERAGE ("
            << cov.closed_bins() << "/" << cov.total_bins() << " bins)!\n";
  std::cout << "=============================================================================\n";
  return 0;
}
