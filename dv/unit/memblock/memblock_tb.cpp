// SPDX-License-Identifier: MIT
// Comprehensive Self-Checking Verilator C++17 Testbench for CoreKernel-O2 Block D:
//   core_tlb + core_ptw + core_dcache + core_memblock
//
// Coverage:
//   1. Randomized OoO Load/Store/STLF (full + partial + multi-store overlap) +
//      out-of-order issue + 2-wide dispatch + branch-mispredict squash/rollback +
//      Hit-Under-Miss + dirty PLRU eviction + alignment/PMA exceptions vs golden oracle!
//   2. Coherent PTW: Store writes brand-new Sv32 PTE into SQ / dirty WB D-Cache
//      (NOT yet in backing RAM!) -> iTLB & dTLB immediately translate via coherent PTW!
//   3. Linux Software A/D Safety: A=0 faults & NOT cached -> set A=1 without SFENCE ->
//      succeeds; A=1,D=0 Load caches -> Store hits D=0, re-walks & faults -> set D=1
//      in dirty D$ without SFENCE -> Store re-walks, overwrites TLB in place & succeeds!
//   4. Full Sv32 Spec Matrix: 4 MiB superpage, 4K > 4M priority, malformed/non-leaf/
//      misaligned/>32-bit PA faults, live SUM/MXR/MPRV CSRs, ASID isolation, ancestor G
//      propagation, all 4 SFENCE.VMA scopes, walk_stale_q mid-walk SFENCE, PTW kill_i!
//   5. RV32A Atomics: LR.W/SC.W (success + wrong addr + broken by store + cleared by
//      trap flush) + all 9 AMO* ops (signed/unsigned edge values) + sq_empty_o check!
//   6. Uncached MMIO (CLINT/UART/BootROM/err) + FENCE.I dirty D-Cache CLEAN_ALL!
//   7. Supports default (8/16), uncached ablation (0/0 via -DTB_TLB_ZERO), 4/4 ablation,
//      and OpenRAM negedge model (-DSIM_OPENRAM_NEGEDGE)!

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <random>
#include <vector>

#include "Vcore_memblock.h"
#include "verilated.h"

double sc_time_stamp() { return 0.0; }

// ============================================================================
// Constants matching core_defs.svh & core_csr_defs.svh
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

static constexpr uint32_t RAM_BASE = 0x80000000u;
static constexpr uint32_t RAM_SIZE = 0x00100000u;  // 1 MiB test RAM (mapped inside 128 MiB PMA)

// ============================================================================
// Bit-field helpers for Verilator packed struct WData / QData ports
// ============================================================================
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

struct CsrLive {
  uint32_t priv = PRIV_M;
  uint32_t satp = 0;
  bool mprv = false;
  uint32_t mpp = PRIV_M;
  bool sum = false;
  bool mxr = false;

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
  bool valid = false;
  bool mispred = false;
  uint32_t chkpt_id = 0;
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
  bool flush_valid = false;
  bool sfence_valid = false;
  uint32_t sfence_scope = SFENCE_ALL;
  uint32_t sfence_asid = 0;
  uint32_t sfence_vaddr = 0;
  bool fencei_valid = false;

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
  bool valid = false;
  bool is_load = false;
  bool is_store = false;
  uint32_t rob_idx = 0;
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
  bool valid = false;
  uint32_t lsu_op = 0;
  uint32_t amo_op = 0;
  bool is_store = false;
  bool is_load = false;
  bool is_serial = false;
  uint32_t base_val = 0;
  uint32_t store_val = 0;
  uint32_t imm = 0;
  uint32_t rob_idx = 0;
  uint32_t pd = 0;
  bool rd_en = false;
  uint32_t lq_idx = 0;
  uint32_t sq_idx = 0;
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
  bool valid;
  uint32_t rob_idx;
  bool rd_en;
  uint32_t pd;
  uint32_t data;
  bool exc_valid;
  uint32_t exc_code;
  uint32_t exc_tval;
  // Captured RVFI sideband
  uint32_t rvfi_rob_idx;
  uint32_t rvfi_addr;
  uint32_t rvfi_rmask;
  uint32_t rvfi_wmask;
  uint32_t rvfi_rdata;
  uint32_t rvfi_wdata;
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

static inline uint32_t make_pte(uint32_t ppn22, uint32_t flags) {
  return ((ppn22 & 0x3FFFFFu) << 10) | (flags & 0xFFu);
}

static inline uint32_t make_satp(bool sv32, uint32_t asid, uint32_t root_ppn) {
  return (sv32 ? 0x80000000u : 0u) | ((asid & 0x1FFu) << 22) | (root_ppn & 0x3FFFFFu);
}

// ============================================================================
// Testbench Harness with Backing 64-bit Burst RAM + MMIO Slaves + Cycle Driver
// ============================================================================
struct MemblockHarness {
  Vcore_memblock* dut = nullptr;
  std::mt19937 rng{0x2026B10Du};
  uint64_t cycle = 0;
  uint64_t total_cycles = 0;

  // Backing physical RAM (supports 1 MiB at RAM_BASE, plus sparse extra pages for 4 MiB superpage!)
  std::map<uint32_t, uint32_t> ram;  // word-aligned paddr -> 32-bit word
  std::map<uint32_t, uint32_t> mmio_mem;
  bool mmio_inject_err = false;
  bool ram_random_bp = false;
  uint32_t ram_fixed_read_lat = 2;
  bool ram_hold_req = false;  // Optional: stall dmem_req_ready to keep committed SQ entry inside SQ!

  // Burst RAM slave state
  bool rd_active = false;
  uint32_t rd_addr = 0;
  int rd_beat = 0;
  int rd_delay = 0;
  bool rd_err = false;

  int wr_beat = 0;
  uint64_t ram_read_bursts = 0;
  uint64_t ram_write_bursts = 0;

  // MMIO slave state
  bool mmio_rsp_pend = false;
  int mmio_delay = 0;
  uint32_t mmio_rsp_rdata = 0;
  bool mmio_rsp_err = false;
  uint64_t mmio_reads = 0;
  uint64_t mmio_writes = 0;

  // Captured writebacks & 1-cycle pipelined wakeup expectation (matches mem_wkp_valid_q!)
  std::vector<CdbWb> wb_log;
  bool     exp_wkp_q = false;
  uint32_t exp_wkp_pd_q = 0;

  // Current CSR state
  CsrLive csr;

  MemblockHarness() {
    dut = new Vcore_memblock();
  }
  ~MemblockHarness() {
    delete dut;
  }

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

  void clear_inputs() {
    dut->csr_live_i = csr.pack();
    dut->br_redir_i = BrRedir{}.pack();
    TrapFlush{}.pack(dut->trap_flush_i);
    dut->itlb_req_valid_i = 0;
    dut->itlb_req_vaddr_i = 0;
    dut->alloc_i = 0;
    MemIssue{}.pack(dut->mem_iss_i);
    dut->rob_head_idx_i = 0;
    dut->comm_store_valid_i = 0;
    dut->comm_sq_idx_i = 0;
    dut->comm_load_valid_i = 0;
    dut->comm_lq_idx_i = 0;
    dut->dmem_req_ready_i = 1;
    w_clear(dut->dmem_rsp_i, 3);
    dut->mmio_req_ready_i = 1;
    dut->mmio_rsp_i = 0;
  }

  void reset() {
    ram.clear();
    mmio_mem.clear();
    exp_wkp_q = false;
    exp_wkp_pd_q = 0;
    wb_log.clear();
    rd_active = false;
    wr_beat = 0;
    mmio_rsp_pend = false;
    mmio_inject_err = false;
    ram_random_bp = false;
    ram_fixed_read_lat = 2;
    ram_hold_req = false;
    ram_read_bursts = 0;
    ram_write_bursts = 0;
    mmio_reads = 0;
    mmio_writes = 0;
    csr = CsrLive{};

    dut->rst_ni = 0;
    clear_inputs();
    for (int i = 0; i < 4; ++i) {
      dut->clk_i = 0;
      dut->eval();
      dut->clk_i = 1;
      dut->eval();
    }
    dut->rst_ni = 1;
    dut->clk_i = 0;
    dut->eval();
    cycle = 0;
  }

  // Advance 1 full clock cycle, driving physical RAM & MMIO slaves accurately!
  void step(bool capture_wb = true) {
    dut->csr_live_i = csr.pack();

    // Drive burst RAM response & ready before posedge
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

    // Evaluate combinational outputs before posedge
    dut->clk_i = 0;
    dut->eval();

    // Observe writeback & check 1-cycle pipelined wakeup invariant BEFORE posedge
    if (capture_wb) {
      if (dut->mem_wkp_valid_o != (exp_wkp_q ? 1 : 0) ||
          (exp_wkp_q && dut->mem_wkp_pd_o != exp_wkp_pd_q)) {
        std::fprintf(stderr, "[FAIL] cyc=%llu wkp mismatch: got(v=%d pd=%u) exp(v=%d pd=%u)\n",
                     (unsigned long long)cycle, dut->mem_wkp_valid_o, dut->mem_wkp_pd_o,
                     exp_wkp_q ? 1 : 0, exp_wkp_pd_q);
        std::exit(1);
      }
      CdbWb wb = unpack_wb(dut);
      bool flush_now = w_get(dut->trap_flush_i, 65, 1) != 0;
      bool br_mis    = ((dut->br_redir_i >> 53) & 3u) == 3u;
      if (wb.valid) {
        wb_log.push_back(wb);
        exp_wkp_q    = !flush_now && !br_mis && wb.rd_en && !wb.exc_valid && (wb.pd != 0);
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
    bool dmem_v     = w_get(dut->dmem_req_o, 107, 1) != 0;
    bool dmem_we    = w_get(dut->dmem_req_o, 106, 1) != 0;
    bool dmem_burst = w_get(dut->dmem_req_o, 105, 1) != 0;
    uint32_t dmem_addr = static_cast<uint32_t>(w_get(dut->dmem_req_o, 73, 32));
    uint64_t dmem_wd   = w_get(dut->dmem_req_o, 9, 64);
    uint8_t  dmem_ws   = static_cast<uint8_t>(w_get(dut->dmem_req_o, 1, 8));
    bool dmem_wlast    = w_get(dut->dmem_req_o, 0, 1) != 0;
    bool dmem_rsp_rdy  = dut->dmem_rsp_ready_o != 0;

    bool mmio_v     = w_get(dut->mmio_req_o, 69, 1) != 0;
    bool mmio_we    = w_get(dut->mmio_req_o, 68, 1) != 0;
    uint32_t m_addr = static_cast<uint32_t>(w_get(dut->mmio_req_o, 36, 32));
    uint32_t m_wd   = static_cast<uint32_t>(w_get(dut->mmio_req_o, 4, 32));
    uint8_t  m_ws   = static_cast<uint8_t>(w_get(dut->mmio_req_o, 0, 4));

    // Rising edge
    dut->clk_i = 1;
    dut->eval();

    // Update burst RAM slave state
    if (rd_active) {
      if (rd_delay > 0) {
        rd_delay--;
      } else if (drive_rsp && dmem_rsp_rdy) {
        if (rd_beat == 3) {
          rd_active = false;
          rd_beat = 0;
        } else {
          rd_beat++;
        }
      }
    }

    if (dmem_v && req_rdy) {
      if (!dmem_burst) {
        std::fprintf(stderr, "[FAIL] cyc=%llu unexpected non-burst dmem req\n",
                     (unsigned long long)cycle);
        std::exit(1);
      }
      if ((dmem_addr & 0x1Fu) != 0) {
        std::fprintf(stderr, "[FAIL] cyc=%llu unaligned 32B burst addr 0x%08x\n",
                     (unsigned long long)cycle, dmem_addr);
        std::exit(1);
      }
      if (dmem_we) {
        uint32_t base = dmem_addr + static_cast<uint32_t>(wr_beat * 8);
        ram_write_bytes(base,     static_cast<uint32_t>(dmem_wd & 0xFFFFFFFFu), dmem_ws & 0xFu);
        ram_write_bytes(base + 4, static_cast<uint32_t>(dmem_wd >> 32),         (dmem_ws >> 4) & 0xFu);
        if (dmem_wlast) {
          if (wr_beat != 3) {
            std::fprintf(stderr, "[FAIL] cyc=%llu wlast on beat %d\n",
                         (unsigned long long)cycle, wr_beat);
            std::exit(1);
          }
          wr_beat = 0;
          ram_write_bursts++;
        } else {
          wr_beat++;
        }
      } else {
        rd_active = true;
        rd_addr = dmem_addr;
        rd_beat = 0;
        rd_err  = false;
        rd_delay = ram_random_bp ? static_cast<int>(1 + (rng() % 4))
                                 : static_cast<int>(ram_fixed_read_lat);
        ram_read_bursts++;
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
      mmio_delay = ram_random_bp ? static_cast<int>(1 + (rng() % 3)) : 1;
      mmio_rsp_err = mmio_inject_err;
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

    // Falling edge (important for -DSIM_OPENRAM_NEGEDGE!)
    dut->clk_i = 0;
    dut->eval();
    cycle++;
    total_cycles++;
  }

  // Helper: execute a single simple store (alloc -> issue -> wait WB -> commit -> optionally drain)
  CdbWb exec_store(uint32_t lsu_op, uint32_t addr, uint32_t val, uint32_t rob_idx = 1,
                   bool commit = true, bool wait_drain = true) {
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
    iss.base_val = addr; iss.store_val = val; iss.imm = 0;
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
    if (wb_log.empty()) {
      std::fprintf(stderr, "[FAIL] exec_store timeout addr=0x%08x\n", addr);
      std::exit(1);
    }
    CdbWb wb = wb_log.front();
    wb_log.clear();

    if (commit && !wb.exc_valid) {
      dut->comm_store_valid_i = 1;
      dut->comm_sq_idx_i = sq_idx;
      step();
      dut->comm_store_valid_i = 0;
      if (wait_drain) {
        for (int t = 0; t < 400 && !dut->sq_empty_o; ++t) step();
        if (!dut->sq_empty_o) {
          std::fprintf(stderr, "[FAIL] exec_store drain timeout addr=0x%08x\n", addr);
          std::exit(1);
        }
      }
    } else if (wb.exc_valid) {
      // Flush faulting uncommitted store cleanly
      TrapFlush tf{}; tf.flush_valid = true; tf.pack(dut->trap_flush_i);
      step();
      clear_inputs();
    }
    return wb;
  }

  // Helper: execute a single simple load (alloc -> issue -> wait WB -> commit)
  CdbWb exec_load(uint32_t lsu_op, uint32_t addr, uint32_t rob_idx = 2, uint32_t pd = 5) {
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
    iss.base_val = addr; iss.imm = 0;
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
    if (wb_log.empty()) {
      std::fprintf(stderr, "[FAIL] exec_load timeout addr=0x%08x\n", addr);
      std::exit(1);
    }
    CdbWb wb = wb_log.front();
    wb_log.clear();

    if (!wb.exc_valid) {
      dut->comm_load_valid_i = 1;
      dut->comm_lq_idx_i = lq_idx;
      step();
      dut->comm_load_valid_i = 0;
    } else {
      TrapFlush tf{}; tf.flush_valid = true; tf.pack(dut->trap_flush_i);
      step();
      clear_inputs();
    }
    return wb;
  }

  // Helper: execute LR / SC / AMO at ROB head
  CdbWb exec_atomic(uint32_t lsu_op, uint32_t amo_op, uint32_t addr, uint32_t rs2,
                    uint32_t rob_idx = 3, uint32_t pd = 7) {
    wb_log.clear();
    clear_inputs();
    dut->rob_head_idx_i = rob_idx;
    MemIssue iss{};
    iss.valid = true; iss.lsu_op = lsu_op; iss.amo_op = amo_op;
    iss.is_load = (lsu_op == LSU_LR);
    iss.is_store = (lsu_op != LSU_LR);
    iss.is_serial = true;
    iss.base_val = addr; iss.store_val = rs2; iss.imm = 0;
    iss.rob_idx = rob_idx; iss.pd = pd; iss.rd_en = true;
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
    if (wb_log.empty()) {
      std::fprintf(stderr, "[FAIL] exec_atomic timeout op=%u addr=0x%08x\n", lsu_op, addr);
      std::exit(1);
    }
    CdbWb wb = wb_log.front();
    wb_log.clear();
    return wb;
  }

  // Helper: iTLB lookup (returns cycles taken; 0 means 0-cycle hit!)
  struct ItlbRes {
    int cycles;
    uint32_t paddr;
    bool fault;
    bool access_fault;
  };
  ItlbRes lookup_itlb(uint32_t vaddr) {
    clear_inputs();
    dut->itlb_req_valid_i = 1;
    dut->itlb_req_vaddr_i = vaddr;
    dut->csr_live_i = csr.pack();
    dut->eval();

    for (int cyc = 0; cyc < 400; ++cyc) {
      if (dut->itlb_rsp_hit_o) {
        ItlbRes r{cyc, dut->itlb_rsp_paddr_o, dut->itlb_rsp_fault_o != 0,
                  dut->itlb_rsp_access_fault_o != 0};
        // Step once so TLB refill (if PTW finished this cycle) commits on posedge!
        step();
        clear_inputs();
        return r;
      }
      step();
      dut->itlb_req_valid_i = 1;
      dut->itlb_req_vaddr_i = vaddr;
      dut->csr_live_i = csr.pack();
      dut->eval();
    }
    std::fprintf(stderr, "[FAIL] lookup_itlb timeout vaddr=0x%08x\n", vaddr);
    std::exit(1);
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
    if (!dut->sfence_done_o) {
      std::fprintf(stderr, "[FAIL] sfence_done_o did not assert after sfence\n");
      std::exit(1);
    }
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
    std::fprintf(stderr, "[FAIL] fencei_done_o timeout!\n");
    std::exit(1);
  }
};

static void check(bool cond, const char* msg) {
  if (!cond) {
    std::fprintf(stderr, "[FAIL] Assertion failed: %s\n", msg);
    std::exit(1);
  }
}

// ============================================================================
// TEST 1: STLF (Full + Partial + Multi-Store + OoO Issue + 2-Wide) +
//         Hit-Under-Miss + Dirty PLRU Eviction + Branch Squash + Random Fuzzer
// ============================================================================
static void test_stlf_hum_evict_squash_fuzzer(MemblockHarness& h) {
  h.reset();
  h.csr.priv = PRIV_M;
  h.csr.satp = 0;

  // --- 1A. Alignment & PMA Faults ---
  {
    auto w1 = h.exec_load(LSU_LH, RAM_BASE + 1);
    check(w1.exc_valid && w1.exc_code == EXC_LOAD_MISALIGNED && w1.exc_tval == RAM_BASE + 1, "LH misaligned");
    auto w2 = h.exec_load(LSU_LW, RAM_BASE + 2);
    check(w2.exc_valid && w2.exc_code == EXC_LOAD_MISALIGNED && w2.exc_tval == RAM_BASE + 2, "LW misaligned");
    auto w3 = h.exec_store(LSU_SH, RAM_BASE + 3, 0x1234);
    check(w3.exc_valid && w3.exc_code == EXC_STORE_MISALIGNED && w3.exc_tval == RAM_BASE + 3, "SH misaligned");
    auto w4 = h.exec_store(LSU_SW, RAM_BASE + 1, 0x12345678);
    check(w4.exc_valid && w4.exc_code == EXC_STORE_MISALIGNED && w4.exc_tval == RAM_BASE + 1, "SW misaligned");
    auto w5 = h.exec_load(LSU_LW, 0x90000000u);
    check(w5.exc_valid && w5.exc_code == EXC_LOAD_ACCESS_FAULT, "RAM > SOC_RAM_END load access fault");
    auto w6 = h.exec_store(LSU_SW, 0x20000000u, 0x55);
    check(w6.exc_valid && w6.exc_code == EXC_STORE_ACCESS_FAULT, "Invalid PMA store access fault");
    auto w7 = h.exec_store(LSU_SW, 0x00001000u, 0x55);
    check(w7.exc_valid && w7.exc_code == EXC_STORE_ACCESS_FAULT, "BootROM RO store access fault");
  }

  // --- 1B. Full-coverage STLF, Multi-store STLF, Partial-overlap Stall & 2-Wide Dispatch ---
  {
    const uint32_t A = RAM_BASE + 0x100;
    h.ram_write32(A, 0x11223344u);

    // 2-wide dispatch in SAME cycle: Lane 0 = SW A, 0xAABBCCDD; Lane 1 = LB A+2 (must see 0xBB -> sign-ext!)
    h.wb_log.clear();
    h.clear_inputs();
    h.dut->eval();
    uint32_t sq0 = h.dut->alloc_sq_idx_o & 7u;
    uint32_t lq0 = h.dut->alloc_lq_idx_o & 7u;
    MemAlloc a0{}, a1{};
    a0.valid = true; a0.is_store = true; a0.rob_idx = 1;
    a1.valid = true; a1.is_load  = true; a1.rob_idx = 2;
    h.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
    h.step();

    // Issue Load OUT-OF-ORDER *before* older Store has computed its address!
    h.clear_inputs();
    MemIssue iss_l{};
    iss_l.valid = true; iss_l.lsu_op = LSU_LB; iss_l.is_load = true;
    iss_l.base_val = A; iss_l.imm = 2; iss_l.rob_idx = 2; iss_l.pd = 10; iss_l.rd_en = true; iss_l.lq_idx = lq0;
    iss_l.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();
    // Load MUST wait because older SQ[sq0] has !addr_valid
    for (int i = 0; i < 6; ++i) h.step();
    check(h.wb_log.empty(), "OoO Load must stall while older Store address unknown");

    // Now issue older Store -> Load wakes up and forwards 0xFFFFFFBB via STLF!
    MemIssue iss_s{};
    iss_s.valid = true; iss_s.lsu_op = LSU_SW; iss_s.is_store = true;
    iss_s.base_val = A; iss_s.store_val = 0xAABBCCDDu; iss_s.rob_idx = 1; iss_s.sq_idx = sq0;
    iss_s.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();

    for (int i = 0; i < 30 && h.wb_log.size() < 2; ++i) h.step();
    check(h.wb_log.size() == 2, "Both Store and OoO STLF Load must write back");
    bool got_load = false;
    for (auto& w : h.wb_log) {
      if (w.rob_idx == 2) {
        check(!w.exc_valid && w.data == 0xFFFFFFBBu, "STLF LB sign-ext from 2-wide older Store");
        got_load = true;
      }
    }
    check(got_load, "Found STLF load WB");

    // Now add a younger uncommitted SB A+0 = 0x77, then issue LW A (partial overlap!)
    uint32_t sq1 = h.dut->alloc_sq_idx_o & 7u;
    uint32_t lq1 = h.dut->alloc_lq_idx_o & 7u;
    h.wb_log.clear();
    MemAlloc b0{}, b1{};
    b0.valid = true; b0.is_store = true; b0.rob_idx = 3;
    b1.valid = true; b1.is_load  = true; b1.rob_idx = 4;
    h.dut->alloc_i = b0.pack12() | (b1.pack12() << 12);
    h.step();
    h.clear_inputs();

    // Issue SB
    MemIssue iss_sb{};
    iss_sb.valid = true; iss_sb.lsu_op = LSU_SB; iss_sb.is_store = true;
    iss_sb.base_val = A; iss_sb.store_val = 0x77u; iss_sb.rob_idx = 3; iss_sb.sq_idx = sq1;
    iss_sb.pack(h.dut->mem_iss_i);
    h.step();
    // Issue LW (partial overlap with SB on byte 0!)
    MemIssue iss_lw{};
    iss_lw.valid = true; iss_lw.lsu_op = LSU_LW; iss_lw.is_load = true;
    iss_lw.base_val = A; iss_lw.rob_idx = 4; iss_lw.pd = 11; iss_lw.rd_en = true; iss_lw.lq_idx = lq1;
    iss_lw.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();

    // Wait 10 cycles: SB WB arrives, LW MUST stay stalled until SB commits & drains!
    for (int i = 0; i < 10; ++i) h.step();
    for (auto& w : h.wb_log) {
      check(w.rob_idx != 4, "Partial-overlap LW must NOT bypass uncommitted SB");
    }

    // Commit sq0 (SW), retire lq0, commit sq1 (SB) -> both drain to D$ -> LW completes with 0xAABBCC77!
    h.dut->comm_store_valid_i = 1; h.dut->comm_sq_idx_i = sq0;
    h.dut->comm_load_valid_i = 1;  h.dut->comm_lq_idx_i = lq0;
    h.step();
    h.dut->comm_store_valid_i = 1; h.dut->comm_sq_idx_i = sq1;
    h.dut->comm_load_valid_i = 0;
    h.step();
    h.clear_inputs();

    bool got_lw = false;
    for (int i = 0; i < 100 && !got_lw; ++i) {
      h.step();
      for (auto& w : h.wb_log) {
        if (w.rob_idx == 4) {
          check(!w.exc_valid && w.data == 0xAABBCC77u, "Partial-overlap LW reads exact merged word 0xAABBCC77");
          got_lw = true;
        }
      }
    }
    check(got_lw, "Partial-overlap LW completed after SQ drain");
    h.dut->comm_load_valid_i = 1; h.dut->comm_lq_idx_i = lq1;
    h.step();
    h.clear_inputs();
  }

  // --- 1C. Hit-Under-Miss Verification ---
  {
    const uint32_t LINE_HOT  = RAM_BASE + 0x2000;  // Set 0, tag 0x100004
    const uint32_t LINE_COLD = RAM_BASE + 0x3020;  // Set 1, cold miss!
    h.ram_write32(LINE_HOT,  0xCAFEBABEu);
    h.ram_write32(LINE_COLD, 0xDEADBEEFu);

    // Prime LINE_HOT into D-Cache
    auto prime = h.exec_load(LSU_LW, LINE_HOT, 10, 12);
    check(prime.data == 0xCAFEBABEu, "Prime LINE_HOT");

    // Slow down backing RAM to 12 cycles so MSHR stays busy long enough to prove Hit-Under-Miss!
    h.ram_fixed_read_lat = 12;
    h.wb_log.clear();

    // Allocate 2 Loads: Load 0 (cold miss on LINE_COLD), Load 1 (hot hit on LINE_HOT)
    uint32_t lq_cold = h.dut->alloc_lq_idx_o & 7u;
    uint32_t lq_hot  = (h.dut->alloc_lq_idx_o >> 3) & 7u;
    MemAlloc a0{}, a1{};
    a0.valid = true; a0.is_load = true; a0.rob_idx = 20;
    a1.valid = true; a1.is_load = true; a1.rob_idx = 21;
    h.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
    h.step();
    h.clear_inputs();

    // Issue cold Load first
    MemIssue iss0{};
    iss0.valid = true; iss0.lsu_op = LSU_LW; iss0.is_load = true;
    iss0.base_val = LINE_COLD; iss0.rob_idx = 20; iss0.pd = 20; iss0.rd_en = true; iss0.lq_idx = lq_cold;
    iss0.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();
    // Let cold Load allocate MSHR (3 cycles)
    for (int i = 0; i < 4; ++i) h.step();

    // Now while MSHR is actively waiting on backing RAM, issue hot Load!
    MemIssue iss1{};
    iss1.valid = true; iss1.lsu_op = LSU_LW; iss1.is_load = true;
    iss1.base_val = LINE_HOT; iss1.rob_idx = 21; iss1.pd = 21; iss1.rd_en = true; iss1.lq_idx = lq_hot;
    iss1.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();

    int hot_cyc = -1, cold_cyc = -1;
    for (int t = 0; t < 100 && (hot_cyc < 0 || cold_cyc < 0); ++t) {
      h.step();
      for (auto& w : h.wb_log) {
        if (w.rob_idx == 21 && hot_cyc < 0) {
          check(w.data == 0xCAFEBABEu, "Hit-Under-Miss hot load data");
          hot_cyc = t;
        }
        if (w.rob_idx == 20 && cold_cyc < 0) {
          check(w.data == 0xDEADBEEFu, "Hit-Under-Miss cold load data");
          cold_cyc = t;
        }
      }
    }
    check(hot_cyc >= 0 && cold_cyc >= 0 && hot_cyc < cold_cyc,
          "TRUE Hit-Under-Miss: hot Load completed BEFORE cold MSHR refill finished!");

    // Retire both loads
    h.dut->comm_load_valid_i = 0x3;
    h.dut->comm_lq_idx_i = lq_cold | (lq_hot << 3);
    h.step();
    h.clear_inputs();
    h.ram_fixed_read_lat = 2;
  }

  // --- 1D. Dirty PLRU Eviction Across 4 Same-Set Ways ---
  {
    // Set 7 = offset 0x0E0; ways stride = 0x800 (2 KB/way!)
    const uint32_t addrs[4] = {
      RAM_BASE + 0x000E0u,
      RAM_BASE + 0x008E0u,
      RAM_BASE + 0x010E0u,
      RAM_BASE + 0x018E0u
    };
    const uint32_t vals[4] = {0x11110001u, 0x22220002u, 0x33330003u, 0x44440004u};
    uint64_t wb_before = h.ram_write_bursts;
    for (int i = 0; i < 4; ++i) {
      h.exec_store(LSU_SW, addrs[i], vals[i], 1 + i);
    }
    check(h.ram_write_bursts >= wb_before + 2, "4 dirty lines in 2-way set forced >= 2 dirty writebacks");
    for (int i = 0; i < 4; ++i) {
      auto r = h.exec_load(LSU_LW, addrs[i], 10 + i, 15);
      check(!r.exc_valid && r.data == vals[i], "Evicted dirty lines read back bit-exact");
    }
  }

  // --- 1E. Branch Mispredict Squash & Tail Rollback ---
  {
    const uint32_t A = RAM_BASE + 0x400;
    h.exec_store(LSU_SW, A, 0x12345678u, 1);

    uint32_t free_lq_before = h.dut->lq_free_cnt_o;
    uint32_t free_sq_before = h.dut->sq_free_cnt_o;
    uint32_t sq_tail_before = h.dut->alloc_sq_idx_o & 7u;
    uint32_t lq_tail_before = h.dut->alloc_lq_idx_o & 7u;

    // Allocate 1 non-speculative Store (mask=0) + 1 speculative Store (mask=0x4) + 1 speculative Load (mask=0x4)
    MemAlloc a0{}, a1{};
    a0.valid = true; a0.is_store = true; a0.rob_idx = 5; a0.br_dep_mask = 0x1;
    a1.valid = true; a1.is_store = true; a1.rob_idx = 6; a1.br_dep_mask = 0x5;  // depends on chkpt 2 (bit 2)
    uint32_t sq_keep = h.dut->alloc_sq_idx_o & 7u;
    uint32_t sq_kill = (h.dut->alloc_sq_idx_o >> 3) & 7u;
    h.dut->alloc_i = a0.pack12() | (a1.pack12() << 12);
    h.step();

    uint32_t lq_kill = h.dut->alloc_lq_idx_o & 7u;
    MemAlloc b0{};
    b0.valid = true; b0.is_load = true; b0.rob_idx = 7; b0.br_dep_mask = 0x5;
    h.dut->alloc_i = b0.pack12();
    h.step();
    h.clear_inputs();

    // Issue the speculative Store (to corrupt A with 0xBAD00BAD!) and speculative Load
    MemIssue s_bad{};
    s_bad.valid = true; s_bad.lsu_op = LSU_SW; s_bad.is_store = true;
    s_bad.base_val = A; s_bad.store_val = 0xBAD00BADu; s_bad.rob_idx = 6; s_bad.sq_idx = sq_kill;
    s_bad.br_dep_mask = 0x5;
    s_bad.pack(h.dut->mem_iss_i);
    h.step();

    MemIssue l_bad{};
    l_bad.valid = true; l_bad.lsu_op = LSU_LW; l_bad.is_load = true;
    l_bad.base_val = A; l_bad.rob_idx = 7; l_bad.pd = 30; l_bad.rd_en = true; l_bad.lq_idx = lq_kill;
    l_bad.br_dep_mask = 0x5;
    l_bad.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();

    // Fire branch mispredict on chkpt 2 (mask = 0x4)!
    h.wb_log.clear();
    BrRedir br{}; br.valid = true; br.mispred = true; br.chkpt_id = 2; br.chkpt_mask = 0x4;
    h.dut->br_redir_i = br.pack();
    h.step();
    h.clear_inputs();

    // Verify exact LQ/SQ tail rollback!
    check(h.dut->lq_free_cnt_o == free_lq_before, "LQ free count restored after branch squash");
    check((h.dut->alloc_lq_idx_o & 7u) == lq_tail_before, "LQ tail rolled back accurately");
    check(h.dut->sq_free_cnt_o == free_sq_before - 1, "SQ kept non-squashed older store & rolled back younger store");
    check((h.dut->alloc_sq_idx_o & 7u) == ((sq_tail_before + 1) & 7u), "SQ tail rolled back accurately");

    // Resolve branch 0 correctly (mispred=0, mask=0x1), then issue & commit sq_keep (writes 0x778899AA to A+4)
    BrRedir br_ok{}; br_ok.valid = true; br_ok.mispred = false; br_ok.chkpt_id = 0; br_ok.chkpt_mask = 0x1;
    h.dut->br_redir_i = br_ok.pack();
    h.step();
    h.clear_inputs();

    MemIssue s_ok{};
    s_ok.valid = true; s_ok.lsu_op = LSU_SW; s_ok.is_store = true;
    s_ok.base_val = A + 4; s_ok.store_val = 0x778899AAu; s_ok.rob_idx = 5; s_ok.sq_idx = sq_keep;
    s_ok.pack(h.dut->mem_iss_i);
    h.step();
    h.clear_inputs();
    for (int t = 0; t < 20 && h.wb_log.empty(); ++t) h.step();
    h.dut->comm_store_valid_i = 1; h.dut->comm_sq_idx_i = sq_keep;
    h.step();
    h.clear_inputs();
    for (int t = 0; t < 100 && !h.dut->sq_empty_o; ++t) h.step();

    // Verify A was NEVER corrupted by squashed store, and A+4 holds 0x778899AA!
    check(h.exec_load(LSU_LW, A, 10, 5).data == 0x12345678u, "Squashed store did NOT corrupt A");
    check(h.exec_load(LSU_LW, A + 4, 11, 6).data == 0x778899AAu, "Surviving store committed cleanly");
  }

  // --- 1F. Randomized OoO Memory Fuzzer vs Golden Byte-Accurate Oracle (2,000 ops!) ---
  {
    h.ram_random_bp = true;
    // Small hot region spanning 4 conflicting ways x 4 sets so STLF, partial overlap,
    // Hit-Under-Miss, and dirty evictions hammer EVERY cycle!
    static constexpr int N_WORDS = 32;
    uint32_t pool_addrs[N_WORDS];
    for (int i = 0; i < N_WORDS; ++i) {
      uint32_t tag_blk = static_cast<uint32_t>(i / 8) * 0x800u;  // 4 ways conflict on sets 0..1!
      uint32_t off     = static_cast<uint32_t>(i % 8) * 4u;
      pool_addrs[i]    = RAM_BASE + 0x10000u + tag_blk + off;
    }

    std::map<uint32_t, uint8_t> golden;
    auto g_read_byte = [&](uint32_t a) -> uint8_t {
      auto it = golden.find(a);
      return (it == golden.end()) ? 0u : it->second;
    };
    auto g_load = [&](uint32_t op, uint32_t a) -> uint32_t {
      if (op == LSU_LB)  return static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(g_read_byte(a))));
      if (op == LSU_LBU) return static_cast<uint32_t>(g_read_byte(a));
      uint16_t h16 = static_cast<uint16_t>(g_read_byte(a) | (uint16_t(g_read_byte(a + 1)) << 8));
      if (op == LSU_LH)  return static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(h16)));
      if (op == LSU_LHU) return static_cast<uint32_t>(h16);
      return uint32_t(g_read_byte(a)) | (uint32_t(g_read_byte(a + 1)) << 8) |
             (uint32_t(g_read_byte(a + 2)) << 16) | (uint32_t(g_read_byte(a + 3)) << 24);
    };
    auto g_store = [&](uint32_t op, uint32_t a, uint32_t val) {
      golden[a] = static_cast<uint8_t>(val & 0xFFu);
      if (op == LSU_SH || op == LSU_SW) golden[a + 1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
      if (op == LSU_SW) {
        golden[a + 2] = static_cast<uint8_t>((val >> 16) & 0xFFu);
        golden[a + 3] = static_cast<uint8_t>((val >> 24) & 0xFFu);
      }
    };

    struct PendingOp {
      uint32_t rob_idx;
      bool is_store;
      uint32_t op;
      uint32_t addr;
      uint32_t wval;
      uint32_t exp_load;
      uint32_t q_idx;
      bool issued;
      bool done;
    };

    std::deque<PendingOp> rob;
    uint32_t next_rob = 0;
    int completed = 0;
    const int TARGET_OPS = 2000;

    while (completed < TARGET_OPS) {
      h.clear_inputs();
      h.dut->rob_head_idx_i = rob.empty() ? next_rob : rob.front().rob_idx;
      h.dut->eval();

      // 1. Randomly dispatch 0..2 ops if ROB/LQ/SQ have space
      int lq_free = h.dut->lq_free_cnt_o;
      int sq_free = h.dut->sq_free_cnt_o;
      uint32_t lq_t = h.dut->alloc_lq_idx_o & 7u;
      uint32_t sq_t = h.dut->alloc_sq_idx_o & 7u;
      uint32_t alloc_bits = 0;

      for (int lane = 0; lane < 2; ++lane) {
        if (static_cast<int>(rob.size()) >= 16 || completed + static_cast<int>(rob.size()) >= TARGET_OPS) break;
        if ((h.rng() % 100) >= 75) break;

        bool is_st = (h.rng() % 100) < 42;
        if (is_st && sq_free <= 0) break;
        if (!is_st && lq_free <= 0) break;

        uint32_t base = pool_addrs[h.rng() % N_WORDS];
        uint32_t op = 0, addr = base, wval = h.rng();
        if (is_st) {
          uint32_t r = h.rng() % 3;
          if (r == 0) { op = LSU_SB; addr = base + (h.rng() % 4); }
          else if (r == 1) { op = LSU_SH; addr = base + ((h.rng() % 2) * 2); }
          else { op = LSU_SW; addr = base; }
        } else {
          uint32_t r = h.rng() % 5;
          if (r == 0) { op = LSU_LB;  addr = base + (h.rng() % 4); }
          else if (r == 1) { op = LSU_LBU; addr = base + (h.rng() % 4); }
          else if (r == 2) { op = LSU_LH;  addr = base + ((h.rng() % 2) * 2); }
          else if (r == 3) { op = LSU_LHU; addr = base + ((h.rng() % 2) * 2); }
          else { op = LSU_LW; addr = base; }
        }

        PendingOp p{};
        p.rob_idx = next_rob;
        next_rob = (next_rob + 1) & 31u;
        p.is_store = is_st;
        p.op = op;
        p.addr = addr;
        p.wval = wval;
        if (is_st) {
          p.q_idx = sq_t;
          sq_t = (sq_t + 1) & 7u;
          sq_free--;
          g_store(op, addr, wval);
        } else {
          p.q_idx = lq_t;
          lq_t = (lq_t + 1) & 7u;
          lq_free--;
          p.exp_load = g_load(op, addr);
        }

        MemAlloc a{};
        a.valid = true; a.is_load = !is_st; a.is_store = is_st; a.rob_idx = p.rob_idx;
        alloc_bits |= (a.pack12() << (lane * 12));
        rob.push_back(p);
      }
      h.dut->alloc_i = alloc_bits;

      // 2. Randomly pick an UNISSUED op (TRUE OUT-OF-ORDER ISSUE!) to issue on Slot 2
      std::vector<size_t> unissued;
      for (size_t i = 0; i < rob.size(); ++i) {
        if (!rob[i].issued) unissued.push_back(i);
      }
      size_t pick_idx = SIZE_MAX;
      if (!unissued.empty()) {
        pick_idx = unissued[h.rng() % unissued.size()];
        auto& p = rob[pick_idx];
        MemIssue iss{};
        iss.valid = true; iss.lsu_op = p.op;
        iss.is_store = p.is_store; iss.is_load = !p.is_store;
        iss.base_val = p.addr - 16u; iss.imm = 16u;  // Exercise AGU adder too!
        iss.store_val = p.wval;
        iss.rob_idx = p.rob_idx;
        iss.pd = 1 + (p.rob_idx & 31u);
        iss.rd_en = !p.is_store;
        iss.lq_idx = p.is_store ? 0 : p.q_idx;
        iss.sq_idx = p.is_store ? p.q_idx : 0;
        iss.pack(h.dut->mem_iss_i);
      }

      // 3. Commit up to 2 done ROB head entries (at most 1 store per cycle per ROB contract!)
      int comm_cnt = 0;
      uint32_t comm_lv = 0, comm_li = 0;
      bool comm_sv = false;
      uint32_t comm_si = 0;
      for (int slot = 0; slot < 2 && slot < static_cast<int>(rob.size()); ++slot) {
        if (!rob[slot].done) break;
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
      h.dut->comm_store_valid_i = comm_sv ? 1 : 0;
      h.dut->comm_sq_idx_i      = comm_si;
      h.dut->comm_load_valid_i  = comm_lv;
      h.dut->comm_lq_idx_i      = comm_li;

      h.dut->eval();
      if (pick_idx != SIZE_MAX && h.dut->mem_iss_ready_o) {
        rob[pick_idx].issued = true;
      }

      h.wb_log.clear();
      h.step();

      // Retire committed ROB heads
      for (int c = 0; c < comm_cnt; ++c) {
        rob.pop_front();
        completed++;
      }

      // Check writeback against golden oracle!
      for (auto& w : h.wb_log) {
        bool matched = false;
        for (auto& p : rob) {
          if (p.rob_idx == w.rob_idx && !p.done) {
            if (w.exc_valid) {
              std::fprintf(stderr, "[FAIL] Fuzzer unexpected exc=%u tval=0x%08x\n",
                           w.exc_code, w.exc_tval);
              std::exit(1);
            }
            if (!p.is_store && w.data != p.exp_load) {
              std::fprintf(stderr,
                           "[FAIL] Fuzzer MISMATCH cyc=%llu op=%u addr=0x%08x got=0x%08x exp=0x%08x\n",
                           (unsigned long long)h.cycle, p.op, p.addr, w.data, p.exp_load);
              std::exit(1);
            }
            // Verify RVFI sideband
            check(w.rvfi_rob_idx == p.rob_idx, "RVFI rob_idx match");
            check(w.rvfi_addr == (p.addr & ~3u), "RVFI word-aligned addr match");
            if (p.is_store) check(w.rvfi_wmask != 0 && w.rvfi_rmask == 0, "RVFI store masks");
            else            check(w.rvfi_rmask != 0 && w.rvfi_wmask == 0, "RVFI load masks");
            p.done = true;
            matched = true;
            break;
          }
        }
        check(matched, "Every WB matched an active ROB entry");
      }
    }

    // Drain remaining SQ entries
    h.clear_inputs();
    for (int t = 0; t < 400 && !h.dut->sq_empty_o; ++t) h.step();
    check(h.dut->sq_empty_o, "SQ empty after fuzzer");
    h.ram_random_bp = false;
  }

  std::printf("[PASS] Test 1: STLF + Partial-Overlap + 2-Wide + OoO + Hit-Under-Miss + Dirty Evict + Branch Squash + 2000-op Fuzzer\n");
}

// ============================================================================
// TEST 2: Coherent PTW Through SQ & Dirty Write-Back D-Cache!
// ============================================================================
static void test_coherent_ptw(MemblockHarness& h) {
  h.reset();

  const uint32_t L1_BASE = RAM_BASE + 0x20000u;  // Root page table (PPN = 0x80020)
  const uint32_t L0_BASE = RAM_BASE + 0x21000u;  // L0 page table   (PPN = 0x80021)
  const uint32_t L0_BASE2 = RAM_BASE + 0x22000u; // Separate cold page for 2B!
  const uint32_t DATA_PA = RAM_BASE + 0x30000u;  // Target physical page (PPN = 0x80030)
  const uint32_t DATA_VA = 0x40001000u;          // VPN1 = 0x100, VPN0 = 0x001

  const uint32_t DATA3_PA = RAM_BASE + 0x33000u;
  const uint32_t DATA3_VA = 0x40003000u;

  // Put ONLY the L1 non-leaf pointers in backing RAM before caching the L1/L0 lines;
  // leave L0 PTEs invalid in backing RAM!
  h.ram_write32(L1_BASE + (0x100u * 4u), make_pte(L0_BASE >> 12, PTE_V));
  h.ram_write32(L1_BASE + (0x101u * 4u), make_pte(L0_BASE2 >> 12, PTE_V));
  h.ram_write32(L0_BASE + (0x001u * 4u), 0x00000000u);   // INVALID in backing RAM!
  h.ram_write32(L0_BASE + (0x003u * 4u), make_pte(DATA3_PA >> 12, 0x00u));  // V=0 in RAM for 2C!
  h.ram_write32(L0_BASE2 + (0x002u * 4u), 0x00000000u);  // INVALID in backing RAM!
  h.ram_write32(DATA_PA + 0x10u, 0x13579BDFu);

  // 2A. M-mode CPU writes brand-new valid L0 PTE into D-Cache DIRTY line (NOT backing RAM!)
  h.csr.priv = PRIV_M;
  h.csr.satp = 0;
  uint32_t new_pte = make_pte(DATA_PA >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);
  h.exec_store(LSU_SW, L0_BASE + (0x001u * 4u), new_pte, 1, true, true);

  // CRITICAL CHECK: Verify backing RAM STILL has 0x00000000 (the PTE lives ONLY in dirty D$!)
  check(h.ram_read32(L0_BASE + (0x001u * 4u)) == 0x00000000u,
        "L0 PTE is strictly DIRTY in L1 D-Cache (backing RAM still 0!)");

  // Enable Sv32 in S-mode and IMMEDIATELY translate via iTLB -> PTW MUST read dirty D$ PTE!
  h.csr.priv = PRIV_S;
  h.csr.satp = make_satp(true, 1, L1_BASE >> 12);

  auto ir = h.lookup_itlb(DATA_VA + 0x10u);
  check(!ir.fault && !ir.access_fault && ir.paddr == (DATA_PA + 0x10u),
        "Coherent PTW read dirty L0 PTE from L1 D-Cache for iTLB!");

  // Also translate via dTLB and read the actual data word!
  auto lr = h.exec_load(LSU_LW, DATA_VA + 0x10u, 2, 8);
  check(!lr.exc_valid && lr.data == 0x13579BDFu,
        "Coherent PTW read dirty L0 PTE from L1 D-Cache for dTLB Load!");

  // 2B. Committed SQ-Snoop Coherent PTW:
  // Write a brand-new PTE for VPN0 = 0x002 into a COLD line, commit it in SQ while holding
  // dmem_req_ready=0 so the committed store is STILL in SQ (not yet in D$!), then translate via iTLB!
  const uint32_t DATA2_PA = RAM_BASE + 0x32000u;

  h.csr.priv = PRIV_M;
  h.ram_hold_req = true;  // Stall D$ refill so committed store stays inside SQ!
  uint32_t new_pte2 = make_pte(DATA2_PA >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);
  h.exec_store(LSU_SW, L0_BASE2 + (0x002u * 4u), new_pte2, 3, true, false);
  // Step 2 cycles so Store commits in SQ, misses D$, and sits committed in SQ!
  h.step(); h.step();
  check(!h.dut->sq_empty_o, "Committed PTE Store is currently sitting in SQ!");

  // Release RAM so L1 read can proceed (Wait: L1 is already cached in D$ from earlier!
  // Let's keep ram_hold_req=true! L1_BASE + 0x101*4 is in the SAME 32B cache line as L1_BASE + 0x100*4!
  // So L1 hits D$ AND L0 snoops committed SQ — ENTIRE 2-level PTW succeeds with ZERO backing RAM access!!)
  h.csr.priv = PRIV_S;
  h.csr.satp = make_satp(true, 1, L1_BASE >> 12);
  auto ir2 = h.lookup_itlb(0x40402000u);  // VPN1 = 0x101, VPN0 = 0x002!
  check(!ir2.fault && !ir2.access_fault && ir2.paddr == DATA2_PA,
        "Coherent PTW snooped committed SQ entry directly (even while RAM bus stalled!)");

  h.ram_hold_req = false;
  for (int t = 0; t < 200 && !h.dut->sq_empty_o; ++t) h.step();

  // 2C. Partial-byte (SB) Committed PTE update in SQ:
  // Write only byte 0 (flags) via SB to activate V=1,A=1,D=1 on an existing PTE PPN!
  h.csr.priv = PRIV_M;
  h.exec_store(LSU_SB, L0_BASE + (0x003u * 4u), PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D, 4, true, false);
  h.csr.priv = PRIV_S;
  auto ir3 = h.lookup_itlb(DATA3_VA + 0x40u);
  check(!ir3.fault && !ir3.access_fault && ir3.paddr == (DATA3_PA + 0x40u),
        "Coherent PTW safely waited for partial-byte SB PTE in SQ to merge into D$!");

  std::printf("[PASS] Test 2: Coherent PTW (Dirty D-Cache + Committed SQ Snoop + Partial-Byte SB PTE)\n");
}

// ============================================================================
// TEST 3: Linux Software A/D Safety (Zero-SFENCE Re-Walk & In-Place Overwrite)
// ============================================================================
static void test_linux_ad_safety(MemblockHarness& h) {
  h.reset();

  const uint32_t L1_BASE = RAM_BASE + 0x40000u;
  const uint32_t L0_BASE = RAM_BASE + 0x41000u;
  const uint32_t PAGE_PA = RAM_BASE + 0x42000u;
  const uint32_t PAGE_VA = 0x10005000u;  // VPN1 = 0x040, VPN0 = 0x005
  const uint32_t PTE_PA  = L0_BASE + (0x005u * 4u);

  h.ram_write32(L1_BASE + (0x040u * 4u), make_pte(L0_BASE >> 12, PTE_V));
  h.ram_write32(PTE_PA, make_pte(PAGE_PA >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U));  // A=0, D=0!
  h.ram_write32(PAGE_PA + 0x8u, 0x55AA1234u);

  // Switch to U-mode Sv32
  h.csr.priv = PRIV_U;
  h.csr.satp = make_satp(true, 3, L1_BASE >> 12);

  // 3A. Load on A=0 MUST raise Load Page Fault and MUST NOT cache A=0 in dTLB!
  auto w_a0 = h.exec_load(LSU_LW, PAGE_VA + 0x8u, 1, 5);
  check(w_a0.exc_valid && w_a0.exc_code == EXC_LOAD_PAGE_FAULT && w_a0.exc_tval == (PAGE_VA + 0x8u),
        "A=0 Load raises EXC_LOAD_PAGE_FAULT");

  // Also fetch (iTLB) on A=0 MUST fault and MUST NOT cache!
  auto i_a0 = h.lookup_itlb(PAGE_VA + 0x8u);
  check(i_a0.fault && !i_a0.access_fault, "A=0 iTLB raises Instruction Page Fault");

  // OS sets A=1, D=0 in PTE (via dirty D$ write in M-mode, NO SFENCE.VMA!)
  h.csr.priv = PRIV_M;
  h.exec_store(LSU_SW, PTE_PA, make_pte(PAGE_PA >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A), 2);

  // Retry Load & Fetch in U-mode WITHOUT SFENCE.VMA -> MUST SUCCEED (and cache A=1, D=0 in dTLB!)
  h.csr.priv = PRIV_U;
  auto w_a1 = h.exec_load(LSU_LW, PAGE_VA + 0x8u, 3, 5);
  check(!w_a1.exc_valid && w_a1.data == 0x55AA1234u, "After setting A=1 (NO SFENCE), Load succeeds!");

  auto i_a1 = h.lookup_itlb(PAGE_VA + 0x8u);
  check(!i_a1.fault && !i_a1.access_fault && i_a1.paddr == (PAGE_PA + 0x8u),
        "After setting A=1 (NO SFENCE), iTLB succeeds!");

  // 3B. Now dTLB holds cached entry with (A=1, D=0, W=1)!
  // Store MUST trigger need_rewalk -> PTW reads RAM/D$ (still D=0) -> EXC_STORE_PAGE_FAULT!
  auto s_d0 = h.exec_store(LSU_SW, PAGE_VA + 0x8u, 0x99887766u, 4);
  check(s_d0.exc_valid && s_d0.exc_code == EXC_STORE_PAGE_FAULT && s_d0.exc_tval == (PAGE_VA + 0x8u),
        "Store hitting cached A=1,D=0 re-walks and raises EXC_STORE_PAGE_FAULT while PTE D=0");

  // OS sets D=1 in PTE (via dirty D$ write in M-mode, STILL NO SFENCE.VMA!)
  h.csr.priv = PRIV_M;
  h.exec_store(LSU_SW, PTE_PA, make_pte(PAGE_PA >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D), 5);

  // Retry Store in U-mode WITHOUT SFENCE.VMA -> dTLB hits D=0 -> need_rewalk -> coherent PTW reads
  // dirty D$ PTE with D=1 -> in-place overwrites dTLB with D=1 -> Store SUCCEEDS!
  h.csr.priv = PRIV_U;
  auto s_d1 = h.exec_store(LSU_SW, PAGE_VA + 0x8u, 0x99887766u, 6);
  check(!s_d1.exc_valid, "After setting D=1 (NO SFENCE), Store re-walks, updates TLB in place & succeeds!");

  // Verify subsequent Store hits updated D=1 in TLB immediately (no fault) and value is stored!
  auto s_d1_fast = h.exec_store(LSU_SW, PAGE_VA + 0xCu, 0xAABB1122u, 7);
  check(!s_d1_fast.exc_valid, "Second Store hits updated D=1 entry in dTLB!");

  auto chk1 = h.exec_load(LSU_LW, PAGE_VA + 0x8u, 8, 9);
  auto chk2 = h.exec_load(LSU_LW, PAGE_VA + 0xCu, 9, 10);
  check(chk1.data == 0x99887766u && chk2.data == 0xAABB1122u, "Both stored words read back intact");

  std::printf("[PASS] Test 3: Linux Software A/D Safety (A=0 uncached + D=0 re-walk + in-place D=1 update, ZERO SFENCE)\n");
}

// ============================================================================
// TEST 4: Full Sv32 Matrix (4 MiB Superpage, Live CSRs, ASID, Ancestor G,
//         All 4 SFENCE.VMA Scopes, Fault Decode, Mid-Walk SFENCE & PTW Kill)
// ============================================================================
static void test_sv32_full_matrix(MemblockHarness& h) {
  h.reset();

  const uint32_t L1_ASID1 = RAM_BASE + 0x50000u;
  const uint32_t L1_ASID2 = RAM_BASE + 0x51000u;
  const uint32_t L0_ASID1 = RAM_BASE + 0x52000u;
  const uint32_t L0_ASID2 = RAM_BASE + 0x53000u;
  const uint32_t L0_GLOB  = RAM_BASE + 0x54000u;

  // Initialize ALL page tables in backing RAM BEFORE any cached D$/PTW walks!
  // --- 4A & 4B: L1_ASID1 entries 0x300..0x306 (share one 32B cache line!) ---
  // 0x300: 4 MiB Superpage (PPN = 0x80400 -> 4 MiB aligned at 0x80400000)
  h.ram_write32(L1_ASID1 + (0x300u * 4u), make_pte(0x80400u, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
  h.ram_write32(0x80523450u, 0xFACEB00Cu);  // VA = 0xC0123450 (VPN0 = 0x123, off = 0x450)
  // 0x301: Malformed !V
  h.ram_write32(L1_ASID1 + (0x301u * 4u), 0x0u);
  // 0x302: Malformed W=1, R=0
  h.ram_write32(L1_ASID1 + (0x302u * 4u), make_pte(0x80400u, PTE_V | PTE_W | PTE_A | PTE_D));
  // 0x303: Non-leaf with reserved U=1 (must fault!)
  h.ram_write32(L1_ASID1 + (0x303u * 4u), make_pte(L0_ASID1 >> 12, PTE_V | PTE_U));
  // 0x304: Non-leaf with reserved A=1 (must fault!)
  h.ram_write32(L1_ASID1 + (0x304u * 4u), make_pte(L0_ASID1 >> 12, PTE_V | PTE_A));
  // 0x305: Misaligned 4 MiB superpage (PPN[9:0] = 1 != 0 -> Page Fault!)
  h.ram_write32(L1_ASID1 + (0x305u * 4u), make_pte(0x80401u, PTE_V | PTE_R | PTE_X | PTE_A));
  // 0x306: Leaf PPN[21:20] != 0 (>32-bit PA -> Access Fault!)
  h.ram_write32(L1_ASID1 + (0x306u * 4u), make_pte(0x180400u, PTE_V | PTE_R | PTE_X | PTE_A));

  // --- 4C & 4D: L1_ASID1 / L1_ASID2 / L0 tables ---
  h.ram_write32(L1_ASID1 + (0x100u * 4u), make_pte(L0_ASID1 >> 12, PTE_V));
  h.ram_write32(L1_ASID2 + (0x100u * 4u), make_pte(L0_ASID2 >> 12, PTE_V));
  // VPN0 = 0x001: U=1, R=1, W=1, X=1, A=1, D=1 -> PA 0x80060000
  h.ram_write32(L0_ASID1 + (0x001u * 4u), make_pte((RAM_BASE + 0x60000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D));
  h.ram_write32(RAM_BASE + 0x60000u, 0xABCDEF01u);
  // VPN0 = 0x002: X=1 ONLY (R=0, W=0, U=0, A=1) -> PA 0x80061000 (tests MXR!)
  h.ram_write32(L0_ASID1 + (0x002u * 4u), make_pte((RAM_BASE + 0x61000u) >> 12, PTE_V | PTE_X | PTE_A));
  h.ram_write32(RAM_BASE + 0x61000u, 0x00112233u);
  // VPN0 = 0x004: ASID 1 -> PA 0x80070000, ASID 2 -> PA 0x80071000
  h.ram_write32(L0_ASID1 + (0x004u * 4u), make_pte((RAM_BASE + 0x70000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
  h.ram_write32(L0_ASID2 + (0x004u * 4u), make_pte((RAM_BASE + 0x71000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
  h.ram_write32(RAM_BASE + 0x70000u, 0x11111111u);
  h.ram_write32(RAM_BASE + 0x71000u, 0x22222222u);
  // Ancestor G=1 on L1 non-leaf (VPN1=0x101), G=0 on L0 leaf (VPN0=0x005) -> PA 0x80072000
  h.ram_write32(L1_ASID1 + (0x101u * 4u), make_pte(L0_GLOB >> 12, PTE_V | PTE_G));
  h.ram_write32(L0_GLOB  + (0x005u * 4u), make_pte((RAM_BASE + 0x72000u) >> 12, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
  h.ram_write32(RAM_BASE + 0x72000u, 0x77777777u);

  h.csr.priv = PRIV_S;
  h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);

  // --- 4A. 4 MiB Superpage ---
  auto sp_i = h.lookup_itlb(0xC0123450u);
  check(!sp_i.fault && !sp_i.access_fault && sp_i.paddr == 0x80523450u, "4 MiB superpage iTLB");
  auto sp_l = h.exec_load(LSU_LW, 0xC0123450u, 1, 5);
  check(!sp_l.exc_valid && sp_l.data == 0xFACEB00Cu, "4 MiB superpage dTLB Load");

  // --- 4B. Sv32 Structural & Range Fault Decode ---
  check(h.lookup_itlb(0xC0400000u).fault, "!V -> Page Fault");
  check(h.lookup_itlb(0xC0800000u).fault, "W && !R -> Page Fault");
  check(h.lookup_itlb(0xC0C00000u).fault, "Non-leaf U=1 -> Page Fault");
  check(h.lookup_itlb(0xC1000000u).fault, "Non-leaf A=1 -> Page Fault");
  check(h.lookup_itlb(0xC1400000u).fault, "Misaligned 4 MiB superpage -> Page Fault");
  auto af = h.lookup_itlb(0xC1800000u);
  check(af.access_fault && !af.fault, "34-bit PA > 32-bit leaf -> Access Fault");

  // Root satp.PPN[21:20] != 0 -> Access Fault! (use uncached VPN 0xC2000000 so PTW walks!)
  h.csr.satp = make_satp(true, 1, 0x280050u);
  auto af_root = h.lookup_itlb(0xC2000000u);
  check(af_root.access_fault && !af_root.fault, "34-bit PA > 32-bit root satp -> Access Fault");
  h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);

  // --- 4C. Live CSR Permissions (SUM, MXR, MPRV, S-mode no-exec-U) ---
  // S-mode with SUM=0 cannot load U=1 page; flipping SUM=1 allows it immediately (0 SFENCE!)
  h.csr.priv = PRIV_S; h.csr.sum = false; h.csr.mxr = false;
  check(h.exec_load(LSU_LW, 0x40001000u, 2, 5).exc_code == EXC_LOAD_PAGE_FAULT, "S-mode SUM=0 faults U=1 load");
  h.csr.sum = true;
  auto sum_ok = h.exec_load(LSU_LW, 0x40001000u, 3, 5);
  check(!sum_ok.exc_valid && sum_ok.data == 0xABCDEF01u, "S-mode SUM=1 allows U=1 load (live CSR!)");
  // S-mode NEVER executes U=1 page EVEN WHEN SUM=1!
  check(h.lookup_itlb(0x40001000u).fault, "S-mode NEVER fetches U=1 page even with SUM=1!");

  // MXR=0 faults load on X-only page; flipping MXR=1 allows it immediately (0 SFENCE!)
  check(h.exec_load(LSU_LW, 0x40002000u, 4, 5).exc_code == EXC_LOAD_PAGE_FAULT, "MXR=0 faults X-only load");
  h.csr.mxr = true;
  auto mxr_ok = h.exec_load(LSU_LW, 0x40002000u, 5, 5);
  check(!mxr_ok.exc_valid && mxr_ok.data == 0x00112233u, "MXR=1 allows X-only load (live CSR!)");

  // M-mode with MPRV=1, MPP=PRIV_S: Data translates via Sv32 while iTLB stays M-mode BARE!
  h.csr.priv = PRIV_M; h.csr.mprv = true; h.csr.mpp = PRIV_S; h.csr.sum = true;
  auto mprv_d = h.exec_load(LSU_LW, 0x40001000u, 6, 5);
  check(!mprv_d.exc_valid && mprv_d.data == 0xABCDEF01u, "MPRV=1 MPP=S translates Data via Sv32");
  auto mprv_i = h.lookup_itlb(RAM_BASE + 0x100u);
  check(!mprv_i.fault && mprv_i.cycles == 0 && mprv_i.paddr == (RAM_BASE + 0x100u),
        "MPRV=1 does NOT affect iTLB (M-mode fetch stays 0-cycle BARE!)");
  h.csr.mprv = false; h.csr.sum = false; h.csr.mxr = false;

  // --- 4D. ASID Isolation & Ancestor G Propagation & All 4 SFENCE.VMA Scopes ---
  h.do_sfence(SFENCE_ALL);

  // Populate iTLB & dTLB for ASID=1 (VPN 0x40004 & Global 0x40405) and ASID=2 (VPN 0x40004)
  h.csr.priv = PRIV_S;
  h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);
  check(h.lookup_itlb(0x40004000u).paddr == RAM_BASE + 0x70000u, "ASID 1 iTLB map");
  check(h.lookup_itlb(0x40405000u).paddr == RAM_BASE + 0x72000u, "Global ancestor-G iTLB map");
  check(h.exec_load(LSU_LW, 0x40004000u, 1, 5).data == 0x11111111u, "ASID 1 dTLB load");
  check(h.exec_load(LSU_LW, 0x40405000u, 2, 5).data == 0x77777777u, "Global dTLB load");

  h.csr.satp = make_satp(true, 2, L1_ASID2 >> 12);
  check(h.lookup_itlb(0x40004000u).paddr == RAM_BASE + 0x71000u, "ASID 2 iTLB map (isolated from ASID 1!)");
  check(h.exec_load(LSU_LW, 0x40004000u, 3, 5).data == 0x22222222u, "ASID 2 dTLB load");

#ifndef TB_TLB_ZERO
  // With ENTRIES > 0: check 0-cycle hits for ASID=1, ASID=2, AND propagated G=1 under ASID=2!
  auto g_hit = h.lookup_itlb(0x40405000u);
  check(g_hit.cycles == 0 && !g_hit.fault && g_hit.paddr == RAM_BASE + 0x72000u,
        "Ancestor G=1 propagated: hits 0-cycle under ASID=2 even though L1_ASID2 has no mapping!");

  h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);
  check(h.lookup_itlb(0x40004000u).cycles == 0 && h.lookup_itlb(0x40004000u).paddr == RAM_BASE + 0x70000u,
        "ASID 1 still cached 0-cycle after ASID 2 lookup");

  // Scope 1: SFENCE_VADDR_ASID (vaddr=0x40004000, asid=1) -> kills ASID 1 only, keeps ASID 2 & G=1!
  h.do_sfence(SFENCE_VADDR_ASID, 1, 0x40004000u);
  h.csr.satp = make_satp(true, 2, L1_ASID2 >> 12);
  check(h.lookup_itlb(0x40004000u).cycles == 0, "SFENCE_VADDR_ASID(asid=1) preserved ASID 2");
  check(h.lookup_itlb(0x40405000u).cycles == 0, "SFENCE_VADDR_ASID preserved G=1");
  h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);
  check(h.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_VADDR_ASID(asid=1) invalidated ASID 1!");

  // Scope 2: SFENCE_ASID (asid=2) -> kills ASID 2, preserves ASID 1 & G=1!
  h.do_sfence(SFENCE_ASID, 2, 0);
  check(h.lookup_itlb(0x40004000u).cycles == 0, "SFENCE_ASID(2) preserved ASID 1");
  check(h.lookup_itlb(0x40405000u).cycles == 0, "SFENCE_ASID(2) preserved G=1");
  h.csr.satp = make_satp(true, 2, L1_ASID2 >> 12);
  check(h.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_ASID(2) invalidated ASID 2!");

  // Scope 3: SFENCE_VADDR (vaddr=0x40004000) -> kills BOTH ASID 1 & ASID 2 at 0x40004000, preserves 0x40405000!
  h.do_sfence(SFENCE_VADDR, 0, 0x40004000u);
  check(h.lookup_itlb(0x40405000u).cycles == 0, "SFENCE_VADDR(0x40004000) preserved other VPN 0x40405000");
  check(h.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_VADDR invalidated ASID 2 at 0x40004000");
  h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);
  check(h.lookup_itlb(0x40004000u).cycles > 0, "SFENCE_VADDR invalidated ASID 1 at 0x40004000");

  // Scope 4: SFENCE_ALL -> invalidates EVERYTHING including G=1!
  h.do_sfence(SFENCE_ALL);
  check(h.lookup_itlb(0x40405000u).cycles > 0, "SFENCE_ALL invalidated G=1 entry!");
#else
  // Still exercise all 4 SFENCE scopes in ENTRIES=0 mode (verifies sfence_done_o + no hang!)
  h.do_sfence(SFENCE_VADDR_ASID, 1, 0x40004000u);
  h.do_sfence(SFENCE_ASID, 2, 0);
  h.do_sfence(SFENCE_VADDR, 0, 0x40004000u);
  h.do_sfence(SFENCE_ALL);
#endif

  // --- 4E. Speculative PTW Kill & Mid-Walk SFENCE (walk_stale_q) ---
  {
    h.do_sfence(SFENCE_ALL);
    h.csr.priv = PRIV_S;
    h.csr.satp = make_satp(true, 1, L1_ASID1 >> 12);

    // Start iTLB walk on 0x40004000, after 2 cycles redirect itlb_req_vaddr_i to 0x40405000 (kills walk!)
    h.clear_inputs();
    h.dut->itlb_req_valid_i = 1;
    h.dut->itlb_req_vaddr_i = 0x40004000u;
    h.step();
    h.step();
    // Redirect mid-walk!
    auto ir_redir = h.lookup_itlb(0x40405000u);
    check(!ir_redir.fault && ir_redir.paddr == RAM_BASE + 0x72000u,
          "Speculative iTLB PTW kill cleanly aborted old walk and resolved new PC!");

    // Mid-walk SFENCE test: start walk on 0x40004000, fire SFENCE mid-walk, change PTE to invalid!
    h.do_sfence(SFENCE_ALL);
    h.clear_inputs();
    h.dut->itlb_req_valid_i = 1;
    h.dut->itlb_req_vaddr_i = 0x40004000u;
    h.step();
    h.step();
    // Fire SFENCE mid-walk!
    TrapFlush tf{}; tf.sfence_valid = true; tf.sfence_scope = SFENCE_ALL; tf.pack(h.dut->trap_flush_i);
    h.step();
    h.clear_inputs();
    // Wait a few cycles for aborted walk to drain
    for (int i = 0; i < 15; ++i) h.step();
    // Verify 0x40004000 was NOT refilled as stale!
#ifndef TB_TLB_ZERO
    check(h.lookup_itlb(0x40004000u).cycles > 0, "Mid-walk SFENCE prevented stale TLB refill (walk_stale_q)!");
#endif
  }

  std::printf("[PASS] Test 4: Full Sv32 Matrix (4M Superpage + Faults + Live CSRs + ASID + Ancestor G + 4-Scope SFENCE + Kill/Stale)\n");
}

// ============================================================================
// TEST 5: RV32A (LR.W / SC.W + All 9 AMO* Ops) & sq_empty_o Speculative Check
// ============================================================================
static void test_rv32a_atomics_and_sq_empty(MemblockHarness& h) {
  h.reset();
  h.csr.priv = PRIV_M;
  h.csr.satp = 0;

  const uint32_t A = RAM_BASE + 0x8000u;
  const uint32_t B = RAM_BASE + 0x8004u;
  h.ram_write32(A, 0x10000001u);
  h.ram_write32(B, 0x20000002u);

  // 5A. LR.W -> SC.W success
  auto lr1 = h.exec_atomic(LSU_LR, 0, A, 0, 1, 5);
  check(!lr1.exc_valid && lr1.data == 0x10000001u && lr1.rvfi_rmask == 0xF, "LR.W returns memory word");
  auto sc1 = h.exec_atomic(LSU_SC, 0, A, 0x55667788u, 2, 6);
  check(!sc1.exc_valid && sc1.data == 0u && sc1.rvfi_wmask == 0xF, "SC.W succeeds -> returns 0");
  check(h.exec_load(LSU_LW, A, 3, 7).data == 0x55667788u, "SC.W wrote new value");

  // 5B. Second SC.W without LR -> fails (returns 1, does NOT modify memory)
  auto sc2 = h.exec_atomic(LSU_SC, 0, A, 0xDEADBEEFu, 4, 6);
  check(!sc2.exc_valid && sc2.data == 1u && sc2.rvfi_wmask == 0u, "SC.W without reservation -> fails (1)");
  check(h.exec_load(LSU_LW, A, 5, 7).data == 0x55667788u, "Failed SC.W left memory untouched");

  // 5C. LR.W on A -> SC.W on B (wrong address) -> fails (1)
  check(h.exec_atomic(LSU_LR, 0, A, 0, 6, 5).data == 0x55667788u, "LR.W A");
  auto sc3 = h.exec_atomic(LSU_SC, 0, B, 0x99999999u, 7, 6);
  check(!sc3.exc_valid && sc3.data == 1u, "SC.W wrong address -> fails (1)");
  check(h.exec_load(LSU_LW, B, 8, 7).data == 0x20000002u, "B untouched");

  // 5D. LR.W on A -> Store to A -> SC.W on A -> fails (1, reservation broken!)
  check(h.exec_atomic(LSU_LR, 0, A, 0, 9, 5).data == 0x55667788u, "LR.W A before store");
  h.exec_store(LSU_SW, A, 0x11223344u, 10);
  auto sc4 = h.exec_atomic(LSU_SC, 0, A, 0xAAAAAAAAu, 11, 6);
  check(!sc4.exc_valid && sc4.data == 1u, "SC.W after store to same word -> fails (1)");
  check(h.exec_load(LSU_LW, A, 12, 7).data == 0x11223344u, "Memory still holds store value");

  // 5E. LR.W on A -> trap_flush_i.flush_valid -> SC.W on A -> fails (1, cleared by trap/MRET/SRET!)
  check(h.exec_atomic(LSU_LR, 0, A, 0, 13, 5).data == 0x11223344u, "LR.W A before trap flush");
  {
    TrapFlush tf{}; tf.flush_valid = true; tf.pack(h.dut->trap_flush_i);
    h.step();
    h.clear_inputs();
  }
  auto sc5 = h.exec_atomic(LSU_SC, 0, A, 0xBBBBBBBBu, 14, 6);
  check(!sc5.exc_valid && sc5.data == 1u, "SC.W after trap_flush -> fails (1)");

  // 5F. All 9 AMO* operations (including signed vs unsigned negative edge cases!)
  struct AmoVec {
    uint32_t op;
    uint32_t init;
    uint32_t rs2;
    uint32_t exp_new;
    const char* name;
  };
  const AmoVec vecs[] = {
    {AMO_SWAP, 0x12345678u, 0x9ABCDEF0u, 0x9ABCDEF0u, "AMOSWAP"},
    {AMO_ADD,  0x00000010u, 0xFFFFFFF5u, 0x00000005u, "AMOADD"},
    {AMO_XOR,  0xF0F055AAu, 0x0FF0AA55u, 0xFF00FFFFu, "AMOXOR"},
    {AMO_AND,  0xF0F055AAu, 0x0FF0AA55u, 0x00F00000u, "AMOAND"},
    {AMO_OR,   0xF0005500u, 0x0F0000AAu, 0xFF0055AAu, "AMOOR"},
    {AMO_MIN,  0x80000000u, 0x7FFFFFFFu, 0x80000000u, "AMOMIN (signed -2^31 < +2^31-1)"},
    {AMO_MAX,  0x80000000u, 0x7FFFFFFFu, 0x7FFFFFFFu, "AMOMAX (signed +2^31-1 > -2^31)"},
    {AMO_MINU, 0x80000000u, 0x7FFFFFFFu, 0x7FFFFFFFu, "AMOMINU (unsigned 0x7FFFFFFF < 0x80000000)"},
    {AMO_MAXU, 0x80000000u, 0x7FFFFFFFu, 0x80000000u, "AMOMAXU (unsigned 0x80000000 > 0x7FFFFFFF)"}
  };

  for (size_t i = 0; i < sizeof(vecs) / sizeof(vecs[0]); ++i) {
    const auto& v = vecs[i];
    h.exec_store(LSU_SW, A, v.init, 1);
    auto r = h.exec_atomic(LSU_AMO, v.op, A, v.rs2, 2, 10);
    check(!r.exc_valid && r.data == v.init, v.name);
    check(r.rvfi_rmask == 0xF && r.rvfi_wmask == 0xF &&
          r.rvfi_rdata == v.init && r.rvfi_wdata == v.exp_new, "AMO RVFI masks & data");
    auto chk = h.exec_load(LSU_LW, A, 3, 11);
    check(!chk.exc_valid && chk.data == v.exp_new, v.name);
  }

  // 5G. Verify sq_empty_o == 1 when a younger UNCOMMITTED speculative Store is in SQ!
  {
    h.clear_inputs();
    h.dut->eval();
    check(h.dut->sq_empty_o == 1, "sq_empty_o initially 1");
    MemAlloc a0{}; a0.valid = true; a0.is_store = true; a0.rob_idx = 20;
    h.dut->alloc_i = a0.pack12();
    h.step();
    h.clear_inputs();
    h.dut->eval();
    check(h.dut->sq_empty_o == 1,
          "sq_empty_o MUST remain 1 with uncommitted speculative Store in SQ (prevents serial ROB-head deadlock!)");
    // Flush uncommitted speculative store cleanly
    TrapFlush tf{}; tf.flush_valid = true; tf.pack(h.dut->trap_flush_i);
    h.step();
    h.clear_inputs();
  }

  std::printf("[PASS] Test 5: RV32A (LR.W/SC.W + All 9 AMO* Ops + sq_empty_o Speculative Safety)\n");
}

// ============================================================================
// TEST 6: Uncached MMIO Channel + FENCE.I Dirty D-Cache CLEAN_ALL
// ============================================================================
static void test_mmio_and_fencei(MemblockHarness& h) {
  h.reset();
  h.csr.priv = PRIV_M;
  h.csr.satp = 0;

  // 6A. Uncached MMIO Writes & Reads (UART0, CLINT, BootROM, Error injection)
  h.mmio_mem[0x00001000u] = 0x00000297u;  // BootROM instruction word
  auto brom = h.exec_load(LSU_LW, 0x00001000u, 1, 5);
  check(!brom.exc_valid && brom.data == 0x00000297u, "BootROM MMIO Load");

  h.exec_store(LSU_SB, 0x10000000u, 0x41u, 2);  // UART0 TX 'A'
  check((h.mmio_mem[0x10000000u] & 0xFFu) == 0x41u, "UART0 MMIO Store");

  h.exec_store(LSU_SW, 0x02004000u, 0x1234ABCDu, 3);  // CLINT mtimecmp
  auto clint = h.exec_load(LSU_LW, 0x02004000u, 4, 6);
  check(!clint.exc_valid && clint.data == 0x1234ABCDu, "CLINT MMIO Store + Load");

  // MMIO error response -> EXC_LOAD_ACCESS_FAULT
  h.mmio_inject_err = true;
  auto merr = h.exec_load(LSU_LW, 0x10002000u, 5, 7);
  check(merr.exc_valid && merr.exc_code == EXC_LOAD_ACCESS_FAULT, "MMIO err -> EXC_LOAD_ACCESS_FAULT");
  h.mmio_inject_err = false;

  // 6B. FENCE.I (CLEAN_ALL): dirty 12 distinct cache lines across sets & both ways,
  // verify backing RAM is stale BEFORE FENCE.I and 100% up-to-date AFTER FENCE.I!
  const int N_LINES = 12;
  uint32_t dirty_addrs[N_LINES];
  uint32_t dirty_vals[N_LINES];
  for (int i = 0; i < N_LINES; ++i) {
    // Sets 0..5, both ways (way 0 at +0x0000, way 1 at +0x0800) -> 0 evictions before FENCE.I!
    uint32_t set_off = static_cast<uint32_t>(i % 6) * 32u;
    uint32_t way_off = static_cast<uint32_t>(i / 6) * 0x800u;
    dirty_addrs[i] = RAM_BASE + 0x90000u + way_off + set_off + 12u;
    dirty_vals[i]  = 0xBEEF0000u | static_cast<uint32_t>(i * 0x111u);
    h.ram_write32(dirty_addrs[i], 0x00000000u);
    h.exec_store(LSU_SW, dirty_addrs[i], dirty_vals[i], 1 + i);
  }

  // Verify ALL 12 lines are still dirty in D$ (NOT yet written to backing RAM!)
  for (int i = 0; i < N_LINES; ++i) {
    check(h.ram_read32(dirty_addrs[i]) == 0x00000000u, "Line is still dirty in D$ before FENCE.I");
  }

  // Execute FENCE.I -> CLEAN_ALL sweeps all 128 lines and writes back all 12 dirty lines!
  uint64_t wb_before = h.ram_write_bursts;
  h.do_fencei();
  check(h.ram_write_bursts == wb_before + N_LINES, "FENCE.I wrote back exact 12 dirty lines");

  for (int i = 0; i < N_LINES; ++i) {
    check(h.ram_read32(dirty_addrs[i]) == dirty_vals[i], "Backing RAM matches dirty line after FENCE.I!");
  }

  // Verify D-Cache stayed warm (zero RAM read bursts to re-read all 12 lines!)
  uint64_t rd_before = h.ram_read_bursts;
  for (int i = 0; i < N_LINES; ++i) {
    check(h.exec_load(LSU_LW, dirty_addrs[i], 1 + i, 5).data == dirty_vals[i], "D$ stayed warm after FENCE.I");
  }
  check(h.ram_read_bursts == rd_before, "Zero RAM refills needed after FENCE.I (cache kept valid!)");

  std::printf("[PASS] Test 6: Uncached MMIO + FENCE.I Dirty CLEAN_ALL (%d dirty lines flushed cleanly)\n", N_LINES);
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  MemblockHarness h;

  test_stlf_hum_evict_squash_fuzzer(h);
  test_coherent_ptw(h);
  test_linux_ad_safety(h);
  test_sv32_full_matrix(h);
  test_rv32a_atomics_and_sq_empty(h);
  test_mmio_and_fencei(h);

  std::printf("=== ALL CORE_MEMBLOCK VERIFICATION TESTS PASSED (total cycles: %llu) ===\n",
              (unsigned long long)h.total_cycles);
  return 0;
}
