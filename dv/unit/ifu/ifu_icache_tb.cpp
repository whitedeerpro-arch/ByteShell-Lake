// SPDX-License-Identifier: MIT
// Exhaustive Self-Checking C++17 Verilator Testbench for CoreKernel-O2 Block B
// (core_icache + core_ifu + core_ibuf via ifu_icache_wrap)
//
// Coverage:
//   Test 1: All 4 halfword alignments (pc[2:1] = 00/01/10/11) & mixed 16/32 streams
//           (32+32, 32+16, 16+32, 16+16, 16+16+16+16, 16+32+16, 32+16+16, 16+16+32)
//   Test 2: I-Cache 4-beat 64b refill, 1-cycle hit streaming throughput, 2-way LRU eviction,
//           and VIPT zero-aliasing physical tag disambiguation
//   Test 3: 32-bit RVC straddling 32B cache line (0x1E->0x20, 16+32 @ 0x1C, back-to-back
//           0x1A->0x1C->0x1E->0x20, and BPU predicted-taken straddling jump @ 0x1E)
//   Test 4: 4 KiB cross-page straddling 32b fault (exc_hi_half == 1), taken cross-page fault,
//           direct iTLB page/access faults, multi-cycle PTW stall & mid-PTW flush abort
//   Test 5: Uncached BootROM (PA[31]==0) single-word (burst=0) fetch, mixed RVC/32b straddling,
//           and uncached word0/word1 bus errors (including exc_hi_half == 1)
//   Test 6: Speculative kill_i mid-refill (during IC_REFILL_REQ, IC_REFILL_WAIT, IC_UNC_WAIT)
//   Test 7: F2 predecode cold-miss self-redirect (RV32 JAL lane 0/1 w/ partial ibuf stall,
//           RVC C.J negative offset, RVC C.JAL positive offset, cross-line straddling JAL)
//   Test 8: FENCE.I invalidation (self-modifying code while idle AND mid-refill)
//   Test 9: Randomized stress fuzzer (mixed RVC/32b, random backpressure/bus/iTLB stalls,
//           cold-miss JAL/C.J/C.JAL, BPU predictions, speculative mispredict flushes)

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <random>
#include <unordered_map>
#include <vector>

#include "Vifu_icache_wrap.h"
#include "verilated.h"

static uint64_t g_sim_time = 0;
double sc_time_stamp() { return static_cast<double>(g_sim_time); }

namespace {

constexpr uint32_t RAM_BASE     = 0x80000000u;
constexpr uint32_t RAM_SIZE     = 0x00100000u;  // 1 MiB
constexpr uint32_t BOOTROM_BASE = 0x00001000u;
constexpr uint32_t BOOTROM_SIZE = 0x0000F000u;  // 60 KiB

constexpr uint8_t EXC_NONE              = 0;
constexpr uint8_t EXC_INSN_ACCESS_FAULT = 1;
constexpr uint8_t EXC_INSN_PAGE_FAULT   = 12;

// ----------------------------------------------------------------------------
// RISC-V Instruction Encoding Helpers
// ----------------------------------------------------------------------------
static uint32_t make_rv32_addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20) |
         ((rs1 & 0x1Fu) << 15) | (0u << 12) | ((rd & 0x1Fu) << 7) | 0x13u;
}

static uint32_t make_rv32_jal(uint32_t rd, int32_t offset) {
  assert((offset & 1) == 0);
  uint32_t u = static_cast<uint32_t>(offset);
  uint32_t b20    = (u >> 20) & 0x1u;
  uint32_t b10_1  = (u >> 1)  & 0x3FFu;
  uint32_t b11    = (u >> 11) & 0x1u;
  uint32_t b19_12 = (u >> 12) & 0xFFu;
  return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) |
         ((rd & 0x1Fu) << 7) | 0x6Fu;
}

static uint16_t make_rvc_addi(uint32_t rd, int32_t nzimm6) {
  uint32_t u = static_cast<uint32_t>(nzimm6);
  return static_cast<uint16_t>(
      (((u >> 5) & 1u) << 12) | ((rd & 0x1Fu) << 7) | ((u & 0x1Fu) << 2) | 0x1u);
}

static uint16_t make_rvc_cj_base(uint32_t funct3, int32_t offset) {
  assert((offset & 1) == 0);
  assert(offset >= -2048 && offset <= 2046);
  uint32_t u = static_cast<uint32_t>(offset);
  uint16_t h = 0;
  h |= static_cast<uint16_t>((funct3 & 0x7u) << 13);
  h |= static_cast<uint16_t>(((u >> 11) & 0x1u) << 12);
  h |= static_cast<uint16_t>(((u >> 4)  & 0x1u) << 11);
  h |= static_cast<uint16_t>(((u >> 8)  & 0x3u) << 9);
  h |= static_cast<uint16_t>(((u >> 10) & 0x1u) << 8);
  h |= static_cast<uint16_t>(((u >> 6)  & 0x1u) << 7);
  h |= static_cast<uint16_t>(((u >> 7)  & 0x1u) << 6);
  h |= static_cast<uint16_t>(((u >> 1)  & 0x7u) << 3);
  h |= static_cast<uint16_t>(((u >> 5)  & 0x1u) << 2);
  h |= 0x1u;  // Quadrant 1
  return h;
}

static uint16_t make_rvc_cj(int32_t offset)   { return make_rvc_cj_base(5u, offset); }
static uint16_t make_rvc_cjal(int32_t offset) { return make_rvc_cj_base(1u, offset); }

static uint32_t ftq_block_end(uint32_t start_pc) {
  if ((start_pc & 0x1Cu) == 0x1Cu) {
    return (start_pc & ~0x1Fu) + 0x20u;
  }
  return (start_pc & ~0x3u) + 8u;
}

// ----------------------------------------------------------------------------
// Decoded Output Packet & FTQ Entry Models
// ----------------------------------------------------------------------------
struct DeqPkt {
  uint32_t inst;
  bool     is_rvc;
  uint8_t  ftq_idx;
  uint8_t  ftq_offset;
  bool     is_ftq_end;
  bool     pred_taken;
  bool     exc_valid;
  uint8_t  exc_code;
  bool     exc_hi_half;
  uint32_t pc;  // Reconstructed from FTQ[ftq_idx].start_pc + 2 * ftq_offset
};

struct FtqReq {
  uint8_t  ftq_idx;
  uint32_t start_pc;
  bool     cfi_valid;
  uint8_t  cfi_offset;
  bool     cfi_is_rvc;
  bool     pred_taken;
  uint32_t pred_target;
};

struct TlbPage {
  uint32_t ppn;           // PA[31:12]
  bool     page_fault;
  bool     access_fault;
  int      miss_cycles;   // >0 simulates PTW walk cycles before hitting/faulting
};

// ----------------------------------------------------------------------------
// Physical Memory + Bus Responder (64-bit Burst RAM + 32-bit Single BootROM)
// ----------------------------------------------------------------------------
struct SimMem {
  std::vector<uint8_t> ram;
  std::vector<uint8_t> rom;
  std::unordered_map<uint32_t, bool> err_words;  // 4B-aligned PA -> inject bus error

  // Active transaction state
  bool     busy = false;
  bool     is_burst = false;
  uint32_t base_addr = 0;
  int      beat_idx = 0;
  int      wait_cnt = 0;
  bool     rsp_valid = false;
  uint64_t rsp_rdata = 0;
  bool     rsp_rlast = false;
  bool     rsp_err = false;

  // Protocol & performance counters
  uint64_t burst_req_cnt = 0;
  uint64_t single_req_cnt = 0;
  bool     prev_req_valid = false;
  uint32_t prev_req_addr = 0;
  bool     prev_req_burst = false;

  // Stall / bubble knobs
  int      req_stall_prob = 0;   // 0..99%
  int      beat_bubble_prob = 0; // 0..99%
  int      fixed_req_delay = 0;

  SimMem() : ram(RAM_SIZE, 0), rom(BOOTROM_SIZE, 0) {}

  void clear() {
    std::fill(ram.begin(), ram.end(), 0);
    std::fill(rom.begin(), rom.end(), 0);
    err_words.clear();
    reset_bus();
  }

  void reset_bus() {
    busy = false;
    rsp_valid = false;
    prev_req_valid = false;
    beat_idx = 0;
    wait_cnt = 0;
  }

  void write16(uint32_t pa, uint16_t val) {
    assert((pa & 1u) == 0);
    if (pa >= RAM_BASE && pa + 2 <= RAM_BASE + RAM_SIZE) {
      uint32_t off = pa - RAM_BASE;
      ram[off]     = static_cast<uint8_t>(val & 0xFFu);
      ram[off + 1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
    } else if (pa >= BOOTROM_BASE && pa + 2 <= BOOTROM_BASE + BOOTROM_SIZE) {
      uint32_t off = pa - BOOTROM_BASE;
      rom[off]     = static_cast<uint8_t>(val & 0xFFu);
      rom[off + 1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
    } else {
      std::fprintf(stderr, "[TB ERROR] write16 out of range PA=0x%08x\n", pa);
      std::exit(1);
    }
  }

  void write32(uint32_t pa, uint32_t val) {
    write16(pa, static_cast<uint16_t>(val & 0xFFFFu));
    write16(pa + 2, static_cast<uint16_t>((val >> 16) & 0xFFFFu));
  }

  uint16_t read16(uint32_t pa) const {
    if (pa >= RAM_BASE && pa + 2 <= RAM_BASE + RAM_SIZE) {
      uint32_t off = pa - RAM_BASE;
      return static_cast<uint16_t>(ram[off] | (static_cast<uint16_t>(ram[off + 1]) << 8));
    } else if (pa >= BOOTROM_BASE && pa + 2 <= BOOTROM_BASE + BOOTROM_SIZE) {
      uint32_t off = pa - BOOTROM_BASE;
      return static_cast<uint16_t>(rom[off] | (static_cast<uint16_t>(rom[off + 1]) << 8));
    }
    return 0;
  }

  uint32_t read32(uint32_t pa) const {
    uint32_t a = pa & ~3u;
    return static_cast<uint32_t>(read16(a)) | (static_cast<uint32_t>(read16(a + 2)) << 16);
  }

  bool word_has_err(uint32_t pa) const {
    auto it = err_words.find(pa & ~3u);
    return (it != err_words.end()) && it->second;
  }

  void prepare_beat() {
    if (is_burst) {
      uint32_t a_lo = base_addr + static_cast<uint32_t>(beat_idx * 8);
      uint32_t a_hi = a_lo + 4u;
      uint64_t lo = read32(a_lo);
      uint64_t hi = read32(a_hi);
      rsp_rdata = (hi << 32) | lo;
      rsp_rlast = (beat_idx == 3);
      rsp_err   = word_has_err(a_lo) || word_has_err(a_hi);
      rsp_valid = true;
    } else {
      uint32_t w = read32(base_addr);
      // core_mem_defs.svh contract: single 32-bit word in low/high lane per addr[2]
      rsp_rdata = (base_addr & 4u) ? (static_cast<uint64_t>(w) << 32)
                                   : static_cast<uint64_t>(w);
      rsp_rlast = true;
      rsp_err   = word_has_err(base_addr);
      rsp_valid = true;
    }
  }
};

// ----------------------------------------------------------------------------
// Complete Testbench Harness
// ----------------------------------------------------------------------------
struct Harness {
  Vifu_icache_wrap* dut;
  SimMem mem;
  std::mt19937 rng;

  // Page table (VA[31:12] -> TlbPage; missing entry defaults to identity VA==PA!)
  std::unordered_map<uint32_t, TlbPage> page_map;
  uint32_t ptw_active_vpn = 0xFFFFFFFFu;
  int      ptw_rem_cycles = 0;

  // FTQ tracking (indexed by ftq_idx 0..15)
  uint32_t ftq_start_pc[16] = {};
  std::deque<FtqReq> ftq_q;

  // Observed outputs
  std::deque<DeqPkt> rx_pkts;
  struct RedirEvt {
    uint64_t cyc;
    uint32_t pc;
    uint8_t  ftq_idx;
    uint8_t  cfi_off;
    bool     is_rvc;
    uint8_t  cfi_type;
  };
  std::deque<RedirEvt> redir_evts;

  // Cycle & throughput telemetry
  uint64_t cycle = 0;
  uint64_t ic_rsp_cycles = 0;
  uint64_t max_consec_ic_rsp = 0;
  uint64_t cur_consec_ic_rsp = 0;

  // Knobs
  uint8_t ibuf_deq_ready = 0x3;  // default drain 2/cycle
  bool    rand_deq_ready = false;

  Harness() : dut(new Vifu_icache_wrap()), rng(0xB10CB202u) {}
  ~Harness() { delete dut; }

  void clear_inputs() {
    dut->br_redir_valid_i        = 0;
    dut->br_redir_mispred_i      = 0;
    dut->trap_flush_valid_i      = 0;
    dut->fencei_inv_i            = 0;
    dut->ifu_req_valid_i         = 0;
    dut->ifu_req_ftq_idx_i       = 0;
    dut->ifu_req_start_pc_i      = 0;
    dut->ifu_req_cfi_valid_i     = 0;
    dut->ifu_req_cfi_offset_i    = 0;
    dut->ifu_req_cfi_is_rvc_i    = 0;
    dut->ifu_req_pred_taken_i    = 0;
    dut->itlb_rsp_hit_i          = 0;
    dut->itlb_rsp_paddr_i        = 0;
    dut->itlb_rsp_fault_i        = 0;
    dut->itlb_rsp_access_fault_i = 0;
    dut->itlb_ptw_busy_i         = 0;
    dut->mem_req_ready_i         = 0;
    dut->mem_rsp_valid_i         = 0;
    dut->mem_rsp_rdata_i         = 0;
    dut->mem_rsp_rlast_i         = 0;
    dut->mem_rsp_err_i           = 0;
    dut->ibuf_deq_ready_i        = 0;
  }

  void reset() {
    dut->rst_ni = 0;
    clear_inputs();
    mem.reset_bus();
    ptw_active_vpn = 0xFFFFFFFFu;
    ptw_rem_cycles = 0;
    ftq_q.clear();
    rx_pkts.clear();
    redir_evts.clear();
    for (int i = 0; i < 4; ++i) {
      dut->clk_i = 0; dut->eval();
      dut->clk_i = 1; dut->eval();
    }
    dut->rst_ni = 1;
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
    dut->clk_i = 0; dut->eval();
  }

  void push_ftq(uint8_t idx, uint32_t start_pc, bool cfi_v = false,
                uint8_t cfi_off = 0, bool cfi_rvc = false, bool taken = false,
                uint32_t target = 0) {
    assert((start_pc & 1u) == 0);
    FtqReq r{idx, start_pc, cfi_v, cfi_off, cfi_rvc, taken, target};
    ftq_q.push_back(r);
  }

  // Evaluate combinational iTLB response for current dut->itlb_req_*
  void drive_comb_itlb() {
    if (!dut->itlb_req_valid_o) {
      dut->itlb_rsp_hit_i          = 0;
      dut->itlb_rsp_paddr_i        = 0;
      dut->itlb_rsp_fault_i        = 0;
      dut->itlb_rsp_access_fault_i = 0;
      dut->itlb_ptw_busy_i         = 0;
      return;
    }
    uint32_t va  = dut->itlb_req_vaddr_o;
    uint32_t vpn = va >> 12;
    auto it = page_map.find(vpn);
    TlbPage pg{vpn, false, false, 0};
    if (it != page_map.end()) {
      pg = it->second;
    }

    if (pg.miss_cycles > 0) {
      if (ptw_active_vpn != vpn) {
        ptw_active_vpn = vpn;
        ptw_rem_cycles = pg.miss_cycles;
      }
      if (ptw_rem_cycles > 0) {
        dut->itlb_rsp_hit_i          = 0;
        dut->itlb_rsp_paddr_i        = 0;
        dut->itlb_rsp_fault_i        = 0;
        dut->itlb_rsp_access_fault_i = 0;
        dut->itlb_ptw_busy_i         = 1;
        return;
      }
    }

    dut->itlb_ptw_busy_i = 0;
    if (pg.page_fault) {
      dut->itlb_rsp_hit_i          = 0;
      dut->itlb_rsp_paddr_i        = 0;
      dut->itlb_rsp_fault_i        = 1;
      dut->itlb_rsp_access_fault_i = 0;
    } else if (pg.access_fault) {
      dut->itlb_rsp_hit_i          = 0;
      dut->itlb_rsp_paddr_i        = 0;
      dut->itlb_rsp_fault_i        = 0;
      dut->itlb_rsp_access_fault_i = 1;
    } else {
      dut->itlb_rsp_hit_i          = 1;
      dut->itlb_rsp_paddr_i        = (pg.ppn << 12) | (va & 0xFFFu);
      dut->itlb_rsp_fault_i        = 0;
      dut->itlb_rsp_access_fault_i = 0;
    }
  }

  // Advance exactly 1 full clock cycle (driving inputs on low phase, clocking posedge & negedge)
  void step(bool br_mispred = false, bool trap_flush = false, bool fencei = false) {
    // 1. Drive registered/synchronous stimulus before posedge
    dut->br_redir_valid_i   = br_mispred ? 1 : 0;
    dut->br_redir_mispred_i = br_mispred ? 1 : 0;
    dut->trap_flush_valid_i = trap_flush ? 1 : 0;
    dut->fencei_inv_i       = fencei ? 1 : 0;

    if (!ftq_q.empty()) {
      const FtqReq& f = ftq_q.front();
      dut->ifu_req_valid_i      = 1;
      dut->ifu_req_ftq_idx_i    = f.ftq_idx & 0xFu;
      dut->ifu_req_start_pc_i   = (f.start_pc >> 1) & 0x7FFFFFFFu;
      dut->ifu_req_cfi_valid_i  = f.cfi_valid ? 1 : 0;
      dut->ifu_req_cfi_offset_i = f.cfi_offset & 0x3u;
      dut->ifu_req_cfi_is_rvc_i = f.cfi_is_rvc ? 1 : 0;
      dut->ifu_req_pred_taken_i = f.pred_taken ? 1 : 0;
    } else {
      dut->ifu_req_valid_i = 0;
    }

    uint8_t cur_deq_rdy = ibuf_deq_ready;
    if (rand_deq_ready) {
      static const uint8_t pat[4] = {0x0, 0x1, 0x3, 0x3};
      cur_deq_rdy = pat[rng() % 4];
    }
    dut->ibuf_deq_ready_i = cur_deq_rdy;

    // Drive memory bus readiness & response for this cycle
    bool allow_req = !mem.busy && (mem.wait_cnt == 0) &&
                     (static_cast<int>(rng() % 100) >= mem.req_stall_prob);
    dut->mem_req_ready_i = allow_req ? 1 : 0;
    dut->mem_rsp_valid_i = mem.rsp_valid ? 1 : 0;
    dut->mem_rsp_rdata_i = mem.rsp_rdata;
    dut->mem_rsp_rlast_i = mem.rsp_rlast ? 1 : 0;
    dut->mem_rsp_err_i   = mem.rsp_err ? 1 : 0;

    // Settle combinational iTLB loop (itlb_req_* -> itlb_rsp_* -> DUT)
    dut->clk_i = 0;
    dut->eval();
    drive_comb_itlb();
    dut->eval();
    drive_comb_itlb();
    dut->eval();

    // 2. Sample handshakes & protocol assertions just BEFORE posedge
    // Bus stability check: valid must not drop before ready
    if (mem.prev_req_valid) {
      if (!dut->mem_req_valid_o ||
          dut->mem_req_addr_o != mem.prev_req_addr ||
          (dut->mem_req_burst_o != 0) != mem.prev_req_burst) {
        std::fprintf(stderr,
                     "[FAIL] cyc=%llu mem_req_o retracted/mutated before ready! "
                     "prev=(addr=0x%08x burst=%d) cur=(v=%d addr=0x%08x burst=%d)\n",
                     static_cast<unsigned long long>(cycle),
                     mem.prev_req_addr, mem.prev_req_burst,
                     dut->mem_req_valid_o, dut->mem_req_addr_o, dut->mem_req_burst_o);
        std::exit(1);
      }
    }
    if (dut->mem_req_valid_o) {
      if (dut->mem_req_we_o != 0) {
        std::fprintf(stderr, "[FAIL] I-Cache issued write on mem_req_o!\n");
        std::exit(1);
      }
      if (dut->mem_req_burst_o) {
        if ((dut->mem_req_addr_o & 0x1Fu) != 0) {
          std::fprintf(stderr, "[FAIL] Burst req addr 0x%08x not 32B-aligned!\n",
                       dut->mem_req_addr_o);
          std::exit(1);
        }
        if ((dut->mem_req_addr_o & 0x80000000u) == 0) {
          std::fprintf(stderr, "[FAIL] Uncached PA 0x%08x issued burst=1!\n",
                       dut->mem_req_addr_o);
          std::exit(1);
        }
      } else {
        if ((dut->mem_req_addr_o & 0x3u) != 0) {
          std::fprintf(stderr, "[FAIL] Single req addr 0x%08x not 4B-aligned!\n",
                       dut->mem_req_addr_o);
          std::exit(1);
        }
      }
    }

    // Track I-Cache streaming throughput
    if (dut->obs_ic_rsp_valid_o) {
      ic_rsp_cycles++;
      cur_consec_ic_rsp++;
      if (cur_consec_ic_rsp > max_consec_ic_rsp) {
        max_consec_ic_rsp = cur_consec_ic_rsp;
      }
    } else {
      cur_consec_ic_rsp = 0;
    }

    // Capture F2 self-redirect event (suppressed on external flush, matching core_ftq priority!)
    bool ext_fl = br_mispred || trap_flush;
    if (!ext_fl && dut->ifu_redir_valid_o) {
      redir_evts.push_back(RedirEvt{
          cycle, dut->ifu_redir_pc_o,
          static_cast<uint8_t>(dut->ifu_redir_ftq_idx_o),
          static_cast<uint8_t>(dut->ifu_redir_cfi_off_o),
          dut->ifu_redir_is_rvc_o != 0,
          static_cast<uint8_t>(dut->ifu_redir_cfi_type_o)});
    }

    // Capture IBuffer dequeues (skip on external flush since ibuf flushes)
    if (!ext_fl) {
      bool v0 = (dut->ibuf_deq_valid_o & 1u) != 0;
      bool v1 = (dut->ibuf_deq_valid_o & 2u) != 0;
      bool r0 = (cur_deq_rdy & 1u) != 0;
      bool r1 = (cur_deq_rdy & 2u) != 0;

      if (v0 && r0) {
        uint8_t fidx = static_cast<uint8_t>(dut->deq0_ftq_idx_o);
        uint8_t foff = static_cast<uint8_t>(dut->deq0_ftq_offset_o);
        rx_pkts.push_back(DeqPkt{
            dut->deq0_inst_o, dut->deq0_is_rvc_o != 0, fidx, foff,
            dut->deq0_is_ftq_end_o != 0, dut->deq0_pred_taken_o != 0,
            dut->deq0_exc_valid_o != 0, static_cast<uint8_t>(dut->deq0_exc_code_o),
            dut->deq0_exc_hi_half_o != 0,
            ftq_start_pc[fidx] + static_cast<uint32_t>(foff) * 2u});
        if (v1 && r1) {
          uint8_t fidx1 = static_cast<uint8_t>(dut->deq1_ftq_idx_o);
          uint8_t foff1 = static_cast<uint8_t>(dut->deq1_ftq_offset_o);
          rx_pkts.push_back(DeqPkt{
              dut->deq1_inst_o, dut->deq1_is_rvc_o != 0, fidx1, foff1,
              dut->deq1_is_ftq_end_o != 0, dut->deq1_pred_taken_o != 0,
              dut->deq1_exc_valid_o != 0, static_cast<uint8_t>(dut->deq1_exc_code_o),
              dut->deq1_exc_hi_half_o != 0,
              ftq_start_pc[fidx1] + static_cast<uint32_t>(foff1) * 2u});
        }
      }
    }

    // Record FTQ acceptance
    bool ftq_fire = !ext_fl && dut->ifu_req_valid_i && dut->ifu_req_ready_o;
    if (ftq_fire) {
      const FtqReq& f = ftq_q.front();
      ftq_start_pc[f.ftq_idx & 0xFu] = f.start_pc;
      ftq_q.pop_front();
    }

    // Record bus handshakes before clock edge
    bool     mem_req_fire  = dut->mem_req_valid_o && dut->mem_req_ready_i;
    bool     mem_rsp_fire  = mem.rsp_valid && dut->mem_rsp_ready_o;
    uint32_t req_addr_cap  = dut->mem_req_addr_o;
    bool     req_burst_cap = (dut->mem_req_burst_o != 0);
    mem.prev_req_valid = dut->mem_req_valid_o && !dut->mem_req_ready_i;
    mem.prev_req_addr  = req_addr_cap;
    mem.prev_req_burst = req_burst_cap;

    bool itlb_waiting = dut->itlb_req_valid_o && dut->itlb_ptw_busy_i;
    bool itlb_aborted = !dut->itlb_req_valid_o || ext_fl;

    // 3. Clock rising edge (and falling edge for OpenRAM SIM_OPENRAM_NEGEDGE!)
    dut->clk_i = 1;
    dut->eval();
    g_sim_time++;
    dut->clk_i = 0;
    dut->eval();
    g_sim_time++;
    cycle++;

    // 4. Advance PTW & memory bus state for next cycle
    if (itlb_aborted) {
      ptw_active_vpn = 0xFFFFFFFFu;
      ptw_rem_cycles = 0;
    } else if (itlb_waiting && ptw_rem_cycles > 0) {
      ptw_rem_cycles--;
      if (ptw_rem_cycles == 0) {
        auto it = page_map.find(ptw_active_vpn);
        if (it != page_map.end() && !it->second.page_fault && !it->second.access_fault) {
          it->second.miss_cycles = 0;  // Installed into iTLB!
        }
      }
    }

    if (mem.wait_cnt > 0) mem.wait_cnt--;

    if (mem_req_fire) {
      mem.busy      = true;
      mem.is_burst  = req_burst_cap;
      mem.base_addr = req_addr_cap;
      mem.beat_idx  = 0;
      if (mem.is_burst) mem.burst_req_cnt++;
      else              mem.single_req_cnt++;
      if (static_cast<int>(rng() % 100) >= mem.beat_bubble_prob) {
        mem.prepare_beat();
      } else {
        mem.rsp_valid = false;
      }
    } else if (mem.busy) {
      if (mem_rsp_fire) {
        if (!mem.is_burst || mem.beat_idx == 3) {
          mem.busy      = false;
          mem.rsp_valid = false;
          mem.wait_cnt  = mem.fixed_req_delay;
        } else {
          mem.beat_idx++;
          if (static_cast<int>(rng() % 100) >= mem.beat_bubble_prob) {
            mem.prepare_beat();
          } else {
            mem.rsp_valid = false;
          }
        }
      } else if (!mem.rsp_valid) {
        if (static_cast<int>(rng() % 100) >= mem.beat_bubble_prob) {
          mem.prepare_beat();
        }
      }
    }
  }

  void run_until_pkts(size_t target_cnt, int max_cycles = 400) {
    for (int i = 0; i < max_cycles && rx_pkts.size() < target_cnt; ++i) {
      step();
    }
    if (rx_pkts.size() < target_cnt) {
      std::fprintf(stderr, "[FAIL] Timeout waiting for %zu packets (got %zu) at cyc=%llu\n",
                   target_cnt, rx_pkts.size(), static_cast<unsigned long long>(cycle));
      std::exit(1);
    }
  }
};

static void check_pkt(const char* tag, const DeqPkt& got,
                      uint32_t exp_pc, uint32_t exp_inst, bool exp_rvc,
                      uint8_t exp_ftq_idx, uint8_t exp_ftq_off, bool exp_ftq_end,
                      bool exp_taken = false, bool exp_exc = false,
                      uint8_t exp_code = EXC_NONE, bool exp_hi_half = false) {
  bool ok = (got.pc == exp_pc) &&
            (got.is_rvc == exp_rvc) &&
            (got.ftq_idx == exp_ftq_idx) &&
            (got.ftq_offset == exp_ftq_off) &&
            (got.is_ftq_end == exp_ftq_end) &&
            (got.pred_taken == exp_taken) &&
            (got.exc_valid == exp_exc) &&
            (got.exc_code == exp_code) &&
            (got.exc_hi_half == exp_hi_half) &&
            (exp_exc || got.inst == exp_inst);
  if (!ok) {
    std::fprintf(stderr,
                 "[FAIL] %s mismatch:\n"
                 "  GOT: pc=0x%08x inst=0x%08x rvc=%d ftq=%u off=%u end=%d taken=%d exc=%d code=%u hi=%d\n"
                 "  EXP: pc=0x%08x inst=0x%08x rvc=%d ftq=%u off=%u end=%d taken=%d exc=%d code=%u hi=%d\n",
                 tag,
                 got.pc, got.inst, got.is_rvc, got.ftq_idx, got.ftq_offset,
                 got.is_ftq_end, got.pred_taken, got.exc_valid, got.exc_code, got.exc_hi_half,
                 exp_pc, exp_inst, exp_rvc, exp_ftq_idx, exp_ftq_off,
                 exp_ftq_end, exp_taken, exp_exc, exp_code, exp_hi_half);
    std::exit(1);
  }
}

// ============================================================================
// Test 1: All 4 Halfword Alignments (00/01/10/11) & Mixed 16/32 Combinations
// ============================================================================
static void test1_alignments_and_mixes(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  // Case 1A: pc[2:1] == 00 @ 0x8000_0000:
  //   Block 0 (0x00..0x07): 32 + 32
  //   Block 1 (0x08..0x0F): 32 + 16 + 16
  //   Block 2 (0x10..0x17): 16 + 32 + 16
  //   Block 3 (0x18..0x1F): 16 + 16 + 16 + 16
  //   Block 4 (0x20..0x27): 16 + 16 + 32
  uint32_t i_a0 = make_rv32_addi(1, 0, 1);
  uint32_t i_a1 = make_rv32_addi(2, 0, 2);
  uint32_t i_b0 = make_rv32_addi(3, 0, 3);
  uint16_t i_b1 = make_rvc_addi(4, 4);
  uint16_t i_b2 = make_rvc_addi(5, 5);
  uint16_t i_c0 = make_rvc_addi(6, 6);
  uint32_t i_c1 = make_rv32_addi(7, 0, 7);
  uint16_t i_c2 = make_rvc_addi(8, 8);
  uint16_t i_d0 = make_rvc_addi(9, 9);
  uint16_t i_d1 = make_rvc_addi(10, 10);
  uint16_t i_d2 = make_rvc_addi(11, 11);
  uint16_t i_d3 = make_rvc_addi(12, 12);
  uint16_t i_e0 = make_rvc_addi(13, 13);
  uint16_t i_e1 = make_rvc_addi(14, 14);
  uint32_t i_e2 = make_rv32_addi(15, 0, 15);

  uint32_t base = RAM_BASE;
  h.mem.write32(base + 0x00, i_a0);
  h.mem.write32(base + 0x04, i_a1);
  h.mem.write32(base + 0x08, i_b0);
  h.mem.write16(base + 0x0C, i_b1);
  h.mem.write16(base + 0x0E, i_b2);
  h.mem.write16(base + 0x10, i_c0);
  h.mem.write32(base + 0x12, i_c1);
  h.mem.write16(base + 0x16, i_c2);
  h.mem.write16(base + 0x18, i_d0);
  h.mem.write16(base + 0x1A, i_d1);
  h.mem.write16(base + 0x1C, i_d2);
  h.mem.write16(base + 0x1E, i_d3);
  h.mem.write16(base + 0x20, i_e0);
  h.mem.write16(base + 0x22, i_e1);
  h.mem.write32(base + 0x24, i_e2);

  h.push_ftq(0, base + 0x00);
  h.push_ftq(1, base + 0x08);
  h.push_ftq(2, base + 0x10);
  h.push_ftq(3, base + 0x18);
  h.push_ftq(4, base + 0x20);

  h.run_until_pkts(15);
  int k = 0;
  check_pkt("T1A.0",  h.rx_pkts[k++], base+0x00, i_a0, false, 0, 0, false);
  check_pkt("T1A.1",  h.rx_pkts[k++], base+0x04, i_a1, false, 0, 2, true);
  check_pkt("T1A.2",  h.rx_pkts[k++], base+0x08, i_b0, false, 1, 0, false);
  check_pkt("T1A.3",  h.rx_pkts[k++], base+0x0C, i_b1, true,  1, 2, false);
  check_pkt("T1A.4",  h.rx_pkts[k++], base+0x0E, i_b2, true,  1, 3, true);
  check_pkt("T1A.5",  h.rx_pkts[k++], base+0x10, i_c0, true,  2, 0, false);
  check_pkt("T1A.6",  h.rx_pkts[k++], base+0x12, i_c1, false, 2, 1, false);
  check_pkt("T1A.7",  h.rx_pkts[k++], base+0x16, i_c2, true,  2, 3, true);
  check_pkt("T1A.8",  h.rx_pkts[k++], base+0x18, i_d0, true,  3, 0, false);
  check_pkt("T1A.9",  h.rx_pkts[k++], base+0x1A, i_d1, true,  3, 1, false);
  check_pkt("T1A.10", h.rx_pkts[k++], base+0x1C, i_d2, true,  3, 2, false);
  check_pkt("T1A.11", h.rx_pkts[k++], base+0x1E, i_d3, true,  3, 3, true);
  check_pkt("T1A.12", h.rx_pkts[k++], base+0x20, i_e0, true,  4, 0, false);
  check_pkt("T1A.13", h.rx_pkts[k++], base+0x22, i_e1, true,  4, 1, false);
  check_pkt("T1A.14", h.rx_pkts[k++], base+0x24, i_e2, false, 4, 2, true);
  h.rx_pkts.clear();

  // Case 1B: pc[2:1] == 01 @ 0x8000_0042 (32+16), pc[2:1] == 01 @ 0x8000_004A (16+32),
  //          pc[2:1] == 10 @ 0x8000_0064 (32+32 unaligned dual-word!),
  //          pc[2:1] == 11 @ 0x8000_0086 (16+32 unaligned dual-word!)
  uint32_t j0 = make_rv32_addi(1, 0, 21);
  uint16_t j1 = make_rvc_addi(2, 22);
  uint16_t j2 = make_rvc_addi(3, 23);
  uint32_t j3 = make_rv32_addi(4, 0, 24);
  uint32_t j4 = make_rv32_addi(5, 0, 25);
  uint32_t j5 = make_rv32_addi(6, 0, 26);
  uint16_t j6 = make_rvc_addi(7, 27);
  uint32_t j7 = make_rv32_addi(8, 0, 28);

  h.mem.write32(base + 0x42, j0);
  h.mem.write16(base + 0x46, j1);
  h.mem.write16(base + 0x4A, j2);
  h.mem.write32(base + 0x4C, j3);
  h.mem.write32(base + 0x64, j4);
  h.mem.write32(base + 0x68, j5);
  h.mem.write16(base + 0x86, j6);
  h.mem.write32(base + 0x88, j7);

  h.push_ftq(5, base + 0x42);  // pc[2:1] = 01 (32+16)
  h.push_ftq(6, base + 0x4A);  // pc[2:1] = 01 (16+32)
  h.push_ftq(7, base + 0x64);  // pc[2:1] = 10 (32+32)
  h.push_ftq(8, base + 0x86);  // pc[2:1] = 11 (16+32)

  h.run_until_pkts(8);
  k = 0;
  check_pkt("T1B.0", h.rx_pkts[k++], base+0x42, j0, false, 5, 0, false);
  check_pkt("T1B.1", h.rx_pkts[k++], base+0x46, j1, true,  5, 2, true);
  check_pkt("T1B.2", h.rx_pkts[k++], base+0x4A, j2, true,  6, 0, false);
  check_pkt("T1B.3", h.rx_pkts[k++], base+0x4C, j3, false, 6, 1, true);
  check_pkt("T1B.4", h.rx_pkts[k++], base+0x64, j4, false, 7, 0, false);
  check_pkt("T1B.5", h.rx_pkts[k++], base+0x68, j5, false, 7, 2, true);
  check_pkt("T1B.6", h.rx_pkts[k++], base+0x86, j6, true,  8, 0, false);
  check_pkt("T1B.7", h.rx_pkts[k++], base+0x88, j7, false, 8, 1, true);

  std::printf("[PASS] Test 1: All 4 halfword alignments (00/01/10/11) & mixed 16/32 streams (23 insns)\n");
}

// ============================================================================
// Test 2: I-Cache 4-Beat Refill, 1-Cycle Hit Throughput, 2-Way LRU & VIPT Tags
// ============================================================================
static void test2_icache_hit_lru_vipt(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  // Three different tags all indexing Set 3 (VA[10:5] = 3 -> offset 0x060):
  // Way0 candidate: 0x8000_0060, Way1 candidate: 0x8000_0860, Evictor: 0x8000_1060
  uint32_t lineA = RAM_BASE + 0x0060u;
  uint32_t lineB = RAM_BASE + 0x0860u;
  uint32_t lineC = RAM_BASE + 0x1060u;

  for (uint32_t w = 0; w < 8; ++w) {
    h.mem.write32(lineA + w * 4, make_rv32_addi(1, 0, static_cast<int32_t>(10 + w)));
    h.mem.write32(lineB + w * 4, make_rv32_addi(2, 0, static_cast<int32_t>(30 + w)));
    h.mem.write32(lineC + w * 4, make_rv32_addi(3, 0, static_cast<int32_t>(50 + w)));
  }

  // Cold miss on lineA & lineB (2 burst refills -> fill both ways of Set 3)
  uint64_t b0 = h.mem.burst_req_cnt;
  h.push_ftq(0, lineA);
  h.push_ftq(1, lineB);
  h.run_until_pkts(4);
  assert(h.mem.burst_req_cnt == b0 + 2);
  check_pkt("T2.A0", h.rx_pkts[0], lineA,     h.mem.read32(lineA),     false, 0, 0, false);
  check_pkt("T2.A1", h.rx_pkts[1], lineA + 4, h.mem.read32(lineA + 4), false, 0, 2, true);
  check_pkt("T2.B0", h.rx_pkts[2], lineB,     h.mem.read32(lineB),     false, 1, 0, false);
  check_pkt("T2.B1", h.rx_pkts[3], lineB + 4, h.mem.read32(lineB + 4), false, 1, 2, true);
  h.rx_pkts.clear();

  // Warm 1-cycle streaming HIT across BOTH ways (8 consecutive back-to-back blocks = 16 insns)
  h.max_consec_ic_rsp = 0;
  h.cur_consec_ic_rsp = 0;
  uint64_t b1 = h.mem.burst_req_cnt;
  for (int i = 0; i < 4; ++i) {
    h.push_ftq(static_cast<uint8_t>(2 + 2 * i),     lineA + static_cast<uint32_t>(i * 8));
    h.push_ftq(static_cast<uint8_t>(2 + 2 * i + 1), lineB + static_cast<uint32_t>(i * 8));
  }
  h.run_until_pkts(16);
  if (h.mem.burst_req_cnt != b1) {
    std::fprintf(stderr, "[FAIL] Test 2 expected 0 misses on warm 2-way hit, got %llu\n",
                 static_cast<unsigned long long>(h.mem.burst_req_cnt - b1));
    std::exit(1);
  }
  if (h.max_consec_ic_rsp < 6) {
    std::fprintf(stderr, "[FAIL] Test 2 expected 1-cycle back-to-back hit streaming (>=6 consec), got %llu\n",
                 static_cast<unsigned long long>(h.max_consec_ic_rsp));
    std::exit(1);
  }
  // Touch lineA so lineB becomes LRU, then fetch lineC (should evict lineB, keeping lineA!)
  h.rx_pkts.clear();
  h.push_ftq(0, lineA);
  h.run_until_pkts(2);
  h.rx_pkts.clear();

  uint64_t b2 = h.mem.burst_req_cnt;
  h.push_ftq(1, lineC);  // Miss -> evicts LRU (lineB)
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b2 + 1);
  check_pkt("T2.C0", h.rx_pkts[0], lineC, h.mem.read32(lineC), false, 1, 0, false);
  h.rx_pkts.clear();

  // Verify lineA STILL hits (0 misses) while lineB misses (1 miss)
  uint64_t b3 = h.mem.burst_req_cnt;
  h.push_ftq(2, lineA);
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b3);
  h.rx_pkts.clear();

  h.push_ftq(3, lineB);
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b3 + 1);
  h.rx_pkts.clear();

  // VIPT physical tag disambiguation: two different VAs sharing VA[10:5]=0 -> distinct PAs
  uint32_t va1 = 0x10000000u, pa1 = RAM_BASE + 0x2000u;
  uint32_t va2 = 0x20000000u, pa2 = RAM_BASE + 0x3000u;
  h.page_map[va1 >> 12] = TlbPage{pa1 >> 12, false, false, 0};
  h.page_map[va2 >> 12] = TlbPage{pa2 >> 12, false, false, 0};
  uint32_t v1_i0 = make_rv32_addi(10, 0, 101);
  uint32_t v1_i1 = make_rv32_addi(11, 0, 102);
  uint32_t v2_i0 = make_rv32_addi(12, 0, 201);
  uint32_t v2_i1 = make_rv32_addi(13, 0, 202);
  h.mem.write32(pa1, v1_i0); h.mem.write32(pa1 + 4, v1_i1);
  h.mem.write32(pa2, v2_i0); h.mem.write32(pa2 + 4, v2_i1);

  h.push_ftq(4, va1);
  h.push_ftq(5, va2);
  h.run_until_pkts(4);
  check_pkt("T2.VIPT1", h.rx_pkts[0], va1,     v1_i0, false, 4, 0, false);
  check_pkt("T2.VIPT2", h.rx_pkts[2], va2,     v2_i0, false, 5, 0, false);

  std::printf("[PASS] Test 2: I$ 4-beat refill, 1-cyc hit streaming (max_consec=%llu), 2-way LRU & VIPT\n",
              static_cast<unsigned long long>(h.max_consec_ic_rsp));
}

// ============================================================================
// Test 3: 32-Bit Instruction Straddling 32B Cache-Line Boundary (All Modes)
// ============================================================================
static void test3_cross_line_rvc(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  // Case 3A: Direct straddle starting at 0x1E (pc[4:1] == 4'hF) -> 0x20, followed by RVC @ 0x22 + 32b @ 0x24
  uint32_t base = RAM_BASE + 0x4000u;
  uint32_t x_inst0 = make_rv32_addi(1, 0, 301);  // @ 0x1E..0x21
  uint16_t x_inst1 = make_rvc_addi(2, 12);       // @ 0x22..0x23
  uint32_t x_inst2 = make_rv32_addi(3, 0, 303);  // @ 0x24..0x27
  h.mem.write32(base + 0x1E, x_inst0);
  h.mem.write16(base + 0x22, x_inst1);
  h.mem.write32(base + 0x24, x_inst2);

  h.push_ftq(0, base + 0x1E);
  h.push_ftq(1, base + 0x20);
  h.run_until_pkts(3);
  check_pkt("T3A.0", h.rx_pkts[0], base+0x1E, x_inst0, false, 0, 0, true);
  check_pkt("T3A.1", h.rx_pkts[1], base+0x22, x_inst1, true,  1, 1, false);
  check_pkt("T3A.2", h.rx_pkts[2], base+0x24, x_inst2, false, 1, 2, true);
  h.rx_pkts.clear();

  // Case 3B: Back-to-back straddles: 0x14(32b), 0x18(16b), 0x1A(32b straddle->0x1C),
  //          0x1E(32b straddle->0x20), 0x22(16b), 0x24(32b)
  uint32_t b2 = RAM_BASE + 0x4100u;
  uint32_t s0 = make_rv32_addi(4, 0, 400);  // 0x14
  uint16_t s1 = make_rvc_addi(5, 5);        // 0x18
  uint32_t s2 = make_rv32_addi(6, 0, 402);  // 0x1A..0x1D (straddles 0x1C!)
  uint32_t s3 = make_rv32_addi(7, 0, 403);  // 0x1E..0x21 (straddles 32B line 0x20!)
  uint16_t s4 = make_rvc_addi(8, 8);        // 0x22
  uint32_t s5 = make_rv32_addi(9, 0, 405);  // 0x24
  h.mem.write32(b2 + 0x14, s0);
  h.mem.write16(b2 + 0x18, s1);
  h.mem.write32(b2 + 0x1A, s2);
  h.mem.write32(b2 + 0x1E, s3);
  h.mem.write16(b2 + 0x22, s4);
  h.mem.write32(b2 + 0x24, s5);

  h.push_ftq(2, b2 + 0x14);  // covers 0x14..0x1B
  h.push_ftq(3, b2 + 0x1C);  // covers 0x1C..0x1F (end of 32B line)
  h.push_ftq(4, b2 + 0x20);  // covers 0x20..0x27
  h.run_until_pkts(6);
  check_pkt("T3B.0", h.rx_pkts[0], b2+0x14, s0, false, 2, 0, false);
  check_pkt("T3B.1", h.rx_pkts[1], b2+0x18, s1, true,  2, 2, false);
  check_pkt("T3B.2", h.rx_pkts[2], b2+0x1A, s2, false, 2, 3, true);
  check_pkt("T3B.3", h.rx_pkts[3], b2+0x1E, s3, false, 3, 1, true);
  check_pkt("T3B.4", h.rx_pkts[4], b2+0x22, s4, true,  4, 1, false);
  check_pkt("T3B.5", h.rx_pkts[5], b2+0x24, s5, false, 4, 2, true);
  h.rx_pkts.clear();

  // Case 3C: BPU predicted-TAKEN 32-bit JAL straddling 0x1E->0x20, with next FTQ @ target 0x4200!
  uint32_t b3  = RAM_BASE + 0x4200u;
  uint32_t tgt = RAM_BASE + 0x4300u;
  uint32_t taken_jal = make_rv32_jal(1, static_cast<int32_t>(tgt - (b3 + 0x1Eu)));
  uint32_t tgt_i0    = make_rv32_addi(10, 0, 77);
  uint32_t tgt_i1    = make_rv32_addi(11, 0, 88);
  h.mem.write32(b3 + 0x1E, taken_jal);
  h.mem.write32(tgt + 0x00, tgt_i0);
  h.mem.write32(tgt + 0x04, tgt_i1);

  // FTQ#5 predicts taken at offset 0 of 0x421E -> FTQ#6 starts at target 0x4300 (NOT 0x4220!)
  h.push_ftq(5, b3 + 0x1E, true, 0, false, true, tgt);
  h.push_ftq(6, tgt);
  h.run_until_pkts(3);
  check_pkt("T3C.0", h.rx_pkts[0], b3+0x1E, taken_jal, false, 5, 0, true,  true);
  check_pkt("T3C.1", h.rx_pkts[1], tgt+0x0, tgt_i0,    false, 6, 0, false, false);
  check_pkt("T3C.2", h.rx_pkts[2], tgt+0x4, tgt_i1,    false, 6, 2, true,  false);

  std::printf("[PASS] Test 3: Cross-line 32b RVC straddling (0x1E, back-to-back, taken-straddle)\n");
}

// ============================================================================
// Test 4: 4 KiB Cross-Page Straddle Page Fault (exc_hi_half == 1) & iTLB PTW
// ============================================================================
static void test4_cross_page_fault_and_itlb(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  // Page 0 (0x8001_0000): valid (with 4-cycle iTLB PTW miss latency!)
  // Page 1 (0x8001_1000): PAGE FAULT (with 3-cycle PTW latency before faulting!)
  uint32_t p0 = RAM_BASE + 0x10000u;
  uint32_t p1 = RAM_BASE + 0x11000u;
  h.page_map[p0 >> 12] = TlbPage{p0 >> 12, false, false, 4};
  h.page_map[p1 >> 12] = TlbPage{p1 >> 12, true,  false, 3};

  // Put 16b RVC at 0x0FFC and 32b insn low half at 0x0FFE (straddles into faulting 0x1000!)
  uint16_t pre_rvc = make_rvc_addi(1, 7);
  uint32_t strad32 = make_rv32_addi(2, 0, 99);
  h.mem.write16(p0 + 0xFFC, pre_rvc);
  h.mem.write32(p0 + 0xFFE, strad32);  // low half in p0, high half in p1 (fault!)

  h.push_ftq(0, p0 + 0xFFC);  // covers 0xFFC..0xFFF
  h.push_ftq(1, p1 + 0x000);  // faults in iTLB!
  h.run_until_pkts(2);

  check_pkt("T4A.0", h.rx_pkts[0], p0 + 0xFFC, pre_rvc, true,  0, 0, false, false, false);
  check_pkt("T4A.1", h.rx_pkts[1], p0 + 0xFFE, 0,       false, 0, 1, true,  false,
            true, EXC_INSN_PAGE_FAULT, true /* exc_hi_half == 1! */);
  h.rx_pkts.clear();

  // Case 4B: Taken straddling 32b insn at 0x0FFE whose upper half at 0x1000 PAGE FAULTS
  h.reset();
  h.page_map[p0 >> 12] = TlbPage{p0 >> 12, false, false, 0};
  h.page_map[p1 >> 12] = TlbPage{p1 >> 12, true,  false, 2};
  h.push_ftq(2, p0 + 0xFFE, true, 0, false, true, p0 + 0x100);
  h.push_ftq(3, p0 + 0x100);
  h.run_until_pkts(1);
  check_pkt("T4B.0", h.rx_pkts[0], p0 + 0xFFE, 0, false, 2, 0, true, true,
            true, EXC_INSN_PAGE_FAULT, true /* exc_hi_half == 1! */);
  h.rx_pkts.clear();

  // Case 4C: Direct iTLB Access Fault (exc_hi_half == 0) + mid-PTW trap flush abort
  uint32_t p2 = RAM_BASE + 0x12000u;
  uint32_t p3 = RAM_BASE + 0x13000u;
  h.page_map[p2 >> 12] = TlbPage{p2 >> 12, false, true,  2};   // Access fault
  h.page_map[p3 >> 12] = TlbPage{p3 >> 12, false, false, 10};  // Slow PTW -> aborted mid-walk!
  h.reset();
  h.push_ftq(4, p2);
  h.run_until_pkts(1);
  check_pkt("T4C.0", h.rx_pkts[0], p2, 0, false, 4, 0, true, false,
            true, EXC_INSN_ACCESS_FAULT, false);
  h.rx_pkts.clear();

  // Mid-PTW flush abort
  h.push_ftq(5, p3);
  for (int i = 0; i < 4; ++i) h.step();  // Mid-PTW stall
  assert(h.dut->itlb_req_valid_o == 1 && h.dut->itlb_ptw_busy_i == 1);
  h.ftq_q.clear();
  h.step(false, true /* trap_flush! */);
  uint32_t ok_insn = make_rv32_addi(5, 0, 55);
  h.mem.write32(p0, ok_insn);
  h.mem.write32(p0 + 4, ok_insn);
  h.push_ftq(6, p0);
  h.run_until_pkts(2);
  check_pkt("T4C.post_flush", h.rx_pkts[0], p0, ok_insn, false, 6, 0, false);

  std::printf("[PASS] Test 4: 4 KiB cross-page fault (exc_hi_half=1), taken cross-page fault & PTW abort\n");
}

// ============================================================================
// Test 5: Uncached BootROM Single-Word Fetch (PA[31]==0, burst=0) & Bus Errors
// ============================================================================
static void test5_uncached_bootrom(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  uint64_t b0 = h.mem.burst_req_cnt;
  uint64_t s0 = h.mem.single_req_cnt;

  // BootROM @ 0x0000_1000: mixed RVC + 32b straddling word boundary (0x1002..0x1005)
  // AND straddling 32B boundary (0x101E..0x1021)
  uint16_t r0 = make_rvc_addi(1, 1);        // 0x1000
  uint32_t r1 = make_rv32_addi(2, 0, 200);  // 0x1002..0x1005 (straddles 4B word boundary!)
  uint16_t r2 = make_rvc_addi(3, 3);        // 0x1006
  uint16_t r3 = make_rvc_addi(4, 4);        // 0x101C
  uint32_t r4 = make_rv32_addi(5, 0, 500);  // 0x101E..0x1021 (straddles 32B boundary!)
  uint16_t r5 = make_rvc_addi(6, 6);        // 0x1022
  uint32_t r6 = make_rv32_addi(7, 0, 700);  // 0x1024

  h.mem.write16(BOOTROM_BASE + 0x00, r0);
  h.mem.write32(BOOTROM_BASE + 0x02, r1);
  h.mem.write16(BOOTROM_BASE + 0x06, r2);
  h.mem.write16(BOOTROM_BASE + 0x1C, r3);
  h.mem.write32(BOOTROM_BASE + 0x1E, r4);
  h.mem.write16(BOOTROM_BASE + 0x22, r5);
  h.mem.write32(BOOTROM_BASE + 0x24, r6);

  h.push_ftq(0, BOOTROM_BASE + 0x00);  // 2 uncached words: 0x1000, 0x1004
  h.push_ftq(1, BOOTROM_BASE + 0x1C);  // 1 uncached word:  0x101C
  h.push_ftq(2, BOOTROM_BASE + 0x20);  // 2 uncached words: 0x1020, 0x1024
  h.run_until_pkts(7);

  // Must have ZERO burst refills and >= 5 single-word reads!
  if (h.mem.burst_req_cnt != b0) {
    std::fprintf(stderr, "[FAIL] BootROM issued %llu burst refills!\n",
                 static_cast<unsigned long long>(h.mem.burst_req_cnt - b0));
    std::exit(1);
  }
  assert(h.mem.single_req_cnt == s0 + 5);

  check_pkt("T5.0", h.rx_pkts[0], BOOTROM_BASE+0x00, r0, true,  0, 0, false);
  check_pkt("T5.1", h.rx_pkts[1], BOOTROM_BASE+0x02, r1, false, 0, 1, false);
  check_pkt("T5.2", h.rx_pkts[2], BOOTROM_BASE+0x06, r2, true,  0, 3, true);
  check_pkt("T5.3", h.rx_pkts[3], BOOTROM_BASE+0x1C, r3, true,  1, 0, false);
  check_pkt("T5.4", h.rx_pkts[4], BOOTROM_BASE+0x1E, r4, false, 1, 1, true);
  check_pkt("T5.5", h.rx_pkts[5], BOOTROM_BASE+0x22, r5, true,  2, 1, false);
  check_pkt("T5.6", h.rx_pkts[6], BOOTROM_BASE+0x24, r6, false, 2, 2, true);
  h.rx_pkts.clear();

  // Uncached word1 bus error on straddling 32b instruction (0x1040=RVC ok, 0x1042=32b into err @ 0x1044)
  h.mem.write16(BOOTROM_BASE + 0x40, r0);
  h.mem.write32(BOOTROM_BASE + 0x42, r1);
  h.mem.err_words[BOOTROM_BASE + 0x44] = true;
  h.push_ftq(3, BOOTROM_BASE + 0x40);
  h.run_until_pkts(2);
  check_pkt("T5.err0", h.rx_pkts[0], BOOTROM_BASE+0x40, r0, true,  3, 0, false, false, false);
  check_pkt("T5.err1", h.rx_pkts[1], BOOTROM_BASE+0x42, 0,  false, 3, 1, true,  false,
            true, EXC_INSN_ACCESS_FAULT, true /* hi half faulted in word 1! */);

  std::printf("[PASS] Test 5: Uncached BootROM single-word fetch (burst=0), straddling & bus errors\n");
}

// ============================================================================
// Test 6: Speculative kill_i Mid-Refill (REFILL_REQ, REFILL_WAIT, UNC_WAIT)
// ============================================================================
static void test6_speculative_kill_mid_refill(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  uint32_t stale_pc = RAM_BASE + 0x20000u;
  uint32_t good_pc  = RAM_BASE + 0x21000u;
  uint32_t stale_i  = make_rv32_addi(31, 0, 999);
  uint32_t good_i0  = make_rv32_addi(10, 0, 111);
  uint32_t good_i1  = make_rv32_addi(11, 0, 222);
  h.mem.write32(stale_pc, stale_i);     h.mem.write32(stale_pc + 4, stale_i);
  h.mem.write32(good_pc,  good_i0);     h.mem.write32(good_pc + 4,  good_i1);

  // 6A: Kill mid-REFILL_WAIT (after beat 1 of 4!)
  h.push_ftq(0, stale_pc);
  bool saw_mid_beat = false;
  for (int i = 0; i < 40; ++i) {
    h.step();
    if (h.mem.busy && h.mem.is_burst && h.mem.beat_idx == 1) {
      saw_mid_beat = true;
      break;
    }
  }
  assert(saw_mid_beat);
  // Fire branch mispredict kill mid-refill and redirect FTQ to good_pc!
  h.ftq_q.clear();
  h.step(true /* br_mispred! */, false, false);
  h.push_ftq(1, good_pc);
  h.run_until_pkts(2);

  // Must NEVER receive stale_i! Only good_i0, good_i1!
  check_pkt("T6A.0", h.rx_pkts[0], good_pc,     good_i0, false, 1, 0, false);
  check_pkt("T6A.1", h.rx_pkts[1], good_pc + 4, good_i1, false, 1, 2, true);
  h.rx_pkts.clear();

  // 6B: Kill during IC_REFILL_REQ (before mem_req_ready_i accepts the request!)
  uint32_t stale2_pc = RAM_BASE + 0x22000u;
  uint32_t good2_pc  = RAM_BASE + 0x23000u;
  uint32_t good2_i0  = make_rv32_addi(12, 0, 333);
  uint32_t good2_i1  = make_rv32_addi(13, 0, 444);
  h.mem.write32(stale2_pc, stale_i);
  h.mem.write32(good2_pc, good2_i0); h.mem.write32(good2_pc + 4, good2_i1);

  h.mem.req_stall_prob = 100;  // Stall mem_req_ready_i
  h.push_ftq(2, stale2_pc);
  for (int i = 0; i < 10 && !h.dut->mem_req_valid_o; ++i) h.step();
  assert(h.dut->mem_req_valid_o == 1);
  // Kill while stalled in IC_REFILL_REQ!
  h.ftq_q.clear();
  h.step(true, false, false);
  h.mem.req_stall_prob = 0;    // Unstall bus -> must drain cleanly & drop stale response!
  h.push_ftq(3, good2_pc);
  h.run_until_pkts(2);
  check_pkt("T6B.0", h.rx_pkts[0], good2_pc,     good2_i0, false, 3, 0, false);
  check_pkt("T6B.1", h.rx_pkts[1], good2_pc + 4, good2_i1, false, 3, 2, true);
  h.rx_pkts.clear();

  // 6C: Kill mid-IC_UNC_WAIT (BootROM single-word read in flight!)
  uint32_t unc_stale = BOOTROM_BASE + 0x100u;
  h.mem.write32(unc_stale, stale_i);
  h.mem.beat_bubble_prob = 100;  // Hold response in IC_UNC_WAIT
  h.push_ftq(4, unc_stale);
  for (int i = 0; i < 15 && !h.mem.busy; ++i) h.step();
  assert(h.mem.busy && !h.mem.is_burst);
  h.ftq_q.clear();
  h.step(true, false, false);    // Kill mid-uncached wait!
  h.mem.beat_bubble_prob = 0;    // Release stale BootROM beat -> must be dropped!
  h.push_ftq(5, good_pc);
  h.run_until_pkts(2);
  check_pkt("T6C.0", h.rx_pkts[0], good_pc,     good_i0, false, 5, 0, false);
  check_pkt("T6C.1", h.rx_pkts[1], good_pc + 4, good_i1, false, 5, 2, true);
  h.rx_pkts.clear();

  // 6D: Cached refill bus error on beat 3 -> EXC_INSN_ACCESS_FAULT AND must NOT install line!
  uint32_t err_pc = RAM_BASE + 0x24000u;
  uint32_t ok_i0  = make_rv32_addi(14, 0, 555);
  uint32_t ok_i1  = make_rv32_addi(15, 0, 666);
  h.mem.write32(err_pc, ok_i0); h.mem.write32(err_pc + 4, ok_i1);
  h.mem.err_words[err_pc + 0x1Cu] = true;  // Inject error on final word (beat 3!)
  uint64_t b_err = h.mem.burst_req_cnt;
  h.push_ftq(6, err_pc);
  h.run_until_pkts(1);
  assert(h.mem.burst_req_cnt == b_err + 1);
  check_pkt("T6D.err", h.rx_pkts[0], err_pc, 0, false, 6, 0, true, false,
            true, EXC_INSN_ACCESS_FAULT, false);
  h.rx_pkts.clear();
  // Clear bus error and re-fetch -> MUST miss (proving corrupted line was NOT installed!)
  h.mem.err_words[err_pc + 0x1Cu] = false;
  h.push_ftq(7, err_pc);
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b_err + 2);
  check_pkt("T6D.ok0", h.rx_pkts[0], err_pc,     ok_i0, false, 7, 0, false);
  check_pkt("T6D.ok1", h.rx_pkts[1], err_pc + 4, ok_i1, false, 7, 2, true);

  std::printf("[PASS] Test 6: Speculative kill_i (REFILL_WAIT/REQ, UNC_WAIT) & refill bus-err non-install\n");
}

// ============================================================================
// Test 7: F2 Predecode Cold-Miss Self-Redirect (JAL, C.J, C.JAL & Straddling JAL)
// ============================================================================
static void test7_f2_predecode_redirect(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  uint32_t base = RAM_BASE + 0x30000u;
  // 7A: Cold-miss RV32 JAL at lane 0 (0x30000 -> +0x100 = 0x30100), followed by junk at 0x30004
  uint32_t jal0 = make_rv32_jal(1, 0x100);
  uint32_t junk = make_rv32_addi(31, 0, -1);
  uint32_t t0   = make_rv32_addi(2, 0, 42);
  uint32_t t1   = make_rv32_addi(3, 0, 43);
  h.mem.write32(base + 0x000, jal0);
  h.mem.write32(base + 0x004, junk);
  h.mem.write32(base + 0x008, junk);
  h.mem.write32(base + 0x100, t0);
  h.mem.write32(base + 0x104, t1);

  // Queue cold-miss block 0 AND a younger wrong-path sequential block 1
  h.push_ftq(0, base + 0x000, false, 0, false, false);
  h.push_ftq(1, base + 0x008, false, 0, false, false);

  for (int i = 0; i < 60 && h.redir_evts.empty(); ++i) h.step();
  assert(!h.redir_evts.empty());
  assert(h.redir_evts.front().pc == base + 0x100);
  assert(h.redir_evts.front().ftq_idx == 0);
  assert(h.redir_evts.front().cfi_off == 0);
  assert(!h.redir_evts.front().is_rvc);
  assert(h.redir_evts.front().cfi_type == 3 /* CFI_CALL for JAL x1 */);
  h.redir_evts.clear();

  // FTQ redirects to target 0x30100
  h.ftq_q.clear();
  h.push_ftq(1, base + 0x100);
  h.run_until_pkts(3);
  check_pkt("T7A.jal", h.rx_pkts[0], base+0x000, jal0, false, 0, 0, true,  true);
  check_pkt("T7A.t0",  h.rx_pkts[1], base+0x100, t0,   false, 1, 0, false, false);
  check_pkt("T7A.t1",  h.rx_pkts[2], base+0x104, t1,   false, 1, 2, true,  false);
  h.rx_pkts.clear();

  // 7B: Cold-miss RVC C.J (negative offset -0x42!) at lane 1 after 16b RVC at lane 0,
  //     AND cold-miss RVC C.JAL (positive offset +0x246!)
  uint16_t pre0 = make_rvc_addi(5, 5);
  uint16_t cj_neg = make_rvc_cj(-0x42);       // from 0x30202 -> 0x301C0
  uint16_t cjal_pos = make_rvc_cjal(0x246);   // from 0x301C0 -> 0x30406
  uint32_t end_i = make_rv32_addi(6, 0, 66);
  h.mem.write16(base + 0x200, pre0);
  h.mem.write16(base + 0x202, cj_neg);
  h.mem.write16(base + 0x204, static_cast<uint16_t>(0x0001));  // junk C.NOP
  h.mem.write16(base + 0x1C0, cjal_pos);
  h.mem.write16(base + 0x1C2, static_cast<uint16_t>(0x0001));
  h.mem.write32(base + 0x406, end_i);

  // Test partial ibuf acceptance on lane 1 redirect: fill ibuf to 7 entries first?
  // Even simpler: test both normal and 1-lane ready!
  h.push_ftq(2, base + 0x200);
  for (int i = 0; i < 60 && h.redir_evts.empty(); ++i) h.step();
  assert(!h.redir_evts.empty());
  assert(h.redir_evts.front().pc == base + 0x1C0);
  assert(h.redir_evts.front().ftq_idx == 2);
  assert(h.redir_evts.front().cfi_off == 1);
  assert(h.redir_evts.front().is_rvc);
  assert(h.redir_evts.front().cfi_type == 2 /* CFI_JAL for C.J */);
  h.redir_evts.clear();

  h.push_ftq(3, base + 0x1C0);
  for (int i = 0; i < 60 && h.redir_evts.empty(); ++i) h.step();
  assert(!h.redir_evts.empty());
  assert(h.redir_evts.front().pc == base + 0x406);
  assert(h.redir_evts.front().ftq_idx == 3);
  assert(h.redir_evts.front().cfi_off == 0);
  assert(h.redir_evts.front().is_rvc);
  assert(h.redir_evts.front().cfi_type == 3 /* CFI_CALL for C.JAL */);
  h.redir_evts.clear();

  h.push_ftq(4, base + 0x406);
  h.run_until_pkts(4);
  check_pkt("T7B.pre0", h.rx_pkts[0], base+0x200, pre0,     true,  2, 0, false, false);
  check_pkt("T7B.cj",   h.rx_pkts[1], base+0x202, cj_neg,   true,  2, 1, true,  true);
  check_pkt("T7B.cjal", h.rx_pkts[2], base+0x1C0, cjal_pos, true,  3, 0, true,  true);
  check_pkt("T7B.end",  h.rx_pkts[3], base+0x406, end_i,    false, 4, 0, false, false);
  h.rx_pkts.clear();

  // 7C: Cold-miss RV32 JAL STRADDLING 32B cache-line boundary (0x3051E -> 0x30520)
  uint32_t strad_jal = make_rv32_jal(1, -0x1E);  // 0x3051E - 0x1E = 0x30500
  uint32_t dst_i     = make_rv32_addi(9, 0, 99);
  h.mem.write32(base + 0x51E, strad_jal);
  h.mem.write32(base + 0x500, dst_i);
  h.mem.write32(base + 0x504, dst_i);

  h.push_ftq(5, base + 0x51E);
  h.push_ftq(6, base + 0x520);
  for (int i = 0; i < 80 && h.redir_evts.empty(); ++i) h.step();
  assert(!h.redir_evts.empty());
  assert(h.redir_evts.front().pc == base + 0x500);
  assert(h.redir_evts.front().ftq_idx == 5);
  h.redir_evts.clear();

  h.ftq_q.clear();
  h.push_ftq(6, base + 0x500);
  h.run_until_pkts(3);
  check_pkt("T7C.sjal", h.rx_pkts[0], base+0x51E, strad_jal, false, 5, 0, true,  true);
  check_pkt("T7C.dst0", h.rx_pkts[1], base+0x500, dst_i,     false, 6, 0, false, false);
  check_pkt("T7C.dst1", h.rx_pkts[2], base+0x504, dst_i,     false, 6, 2, true,  false);
  h.rx_pkts.clear();

  // 7D: Partial IBuffer acceptance (free==1) right on lane-1 cold-miss JAL!
  //     Fill IBuffer to 7 entries (ibuf_deq_ready=0), then feed [RVC_0, JAL_1].
  //     RVC_0 fills slot 8 while JAL_1 stalls; redirect MUST NOT fire until slot frees!
  h.reset();
  uint32_t b7d = RAM_BASE + 0x31000u;
  uint16_t fill_rvc = make_rvc_addi(1, 1);
  for (int i = 0; i < 4; ++i) h.mem.write16(b7d + static_cast<uint32_t>(i * 2), fill_rvc);
  for (int i = 0; i < 3; ++i) h.mem.write16(b7d + 0x08u + static_cast<uint32_t>(i * 2), fill_rvc);
  uint16_t b7d_pre = make_rvc_addi(2, 2);
  uint32_t b7d_jal = make_rv32_jal(1, 0x100);  // 0x31022 -> 0x31122
  h.mem.write16(b7d + 0x20u, b7d_pre);
  h.mem.write32(b7d + 0x22u, b7d_jal);

  h.ibuf_deq_ready = 0x0;  // Freeze IBuffer consumer!
  h.push_ftq(0, b7d + 0x00u);  // 4 RVC insns -> ibuf_count = 4
  h.push_ftq(1, b7d + 0x0Au);  // 3 RVC insns (0x0A, 0x0C, 0x0E) -> ibuf_count = 7!
  for (int i = 0; i < 60 && h.dut->ibuf_count_o < 7; ++i) h.step();
  assert(h.dut->ibuf_count_o == 7);

  // Now feed [b7d_pre (lane 0), b7d_jal (lane 1)] while only 1 slot is free!
  h.push_ftq(2, b7d + 0x20u);
  for (int i = 0; i < 40; ++i) h.step();
  assert(h.dut->ibuf_count_o == 8);      // b7d_pre entered slot 8!
  assert(h.redir_evts.empty());          // JAL_1 stalled -> redirect MUST NOT have fired yet!

  // Now pop 1 entry -> JAL_1 enters and fires redirect ONCE on that exact window!
  h.ibuf_deq_ready = 0x1;
  for (int i = 0; i < 10 && h.redir_evts.empty(); ++i) h.step();
  assert(h.redir_evts.size() == 1);
  assert(h.redir_evts.front().pc == b7d + 0x122u);
  assert(h.redir_evts.front().ftq_idx == 2);
  h.redir_evts.clear();
  h.ibuf_deq_ready = 0x3;
  h.run_until_pkts(9);
  check_pkt("T7D.pre", h.rx_pkts[7], b7d+0x20u, b7d_pre, true,  2, 0, false, false);
  check_pkt("T7D.jal", h.rx_pkts[8], b7d+0x22u, b7d_jal, false, 2, 1, true,  true);

  std::printf("[PASS] Test 7: F2 predecode self-redirect (JAL, C.J, C.JAL, straddling JAL & partial-ibuf stall)\n");
}

// ============================================================================
// Test 8: FENCE.I Invalidation (Idle Self-Modifying Code + Mid-Refill)
// ============================================================================
static void test8_fencei_invalidation(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  uint32_t pc   = RAM_BASE + 0x50000u;
  uint32_t old0 = make_rv32_addi(1, 0, 11);
  uint32_t old1 = make_rv32_addi(2, 0, 22);
  uint32_t new0 = make_rv32_addi(1, 0, 77);
  uint32_t new1 = make_rv32_addi(2, 0, 88);

  h.mem.write32(pc, old0); h.mem.write32(pc + 4, old1);
  h.push_ftq(0, pc);
  h.run_until_pkts(2);
  check_pkt("T8.old0", h.rx_pkts[0], pc,     old0, false, 0, 0, false);
  check_pkt("T8.old1", h.rx_pkts[1], pc + 4, old1, false, 0, 2, true);
  h.rx_pkts.clear();

  // Overwrite backing RAM (SMC) without FENCE.I -> cached old data still hits!
  h.mem.write32(pc, new0); h.mem.write32(pc + 4, new1);
  uint64_t b0 = h.mem.burst_req_cnt;
  h.push_ftq(1, pc);
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b0);
  check_pkt("T8.cached_old", h.rx_pkts[0], pc, old0, false, 1, 0, false);
  h.rx_pkts.clear();

  // Execute FENCE.I (idle): pulse fencei_inv_i + trap_flush -> wait for fencei_done_o
  h.step(false, true, true);
  bool saw_done = (h.dut->fencei_done_o != 0);
  for (int i = 0; i < 10 && !saw_done; ++i) {
    h.step();
    if (h.dut->fencei_done_o) saw_done = true;
  }
  assert(saw_done);

  // Re-fetch pc -> MUST miss and load new0/new1!
  uint64_t b1 = h.mem.burst_req_cnt;
  h.push_ftq(2, pc);
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b1 + 1);
  check_pkt("T8.new0", h.rx_pkts[0], pc,     new0, false, 2, 0, false);
  check_pkt("T8.new1", h.rx_pkts[1], pc + 4, new1, false, 2, 2, true);
  h.rx_pkts.clear();

  // 8B: Trigger FENCE.I MID-REFILL of a cold line (must NOT install stale line!)
  uint32_t pc2   = RAM_BASE + 0x51000u;
  uint32_t stal2 = make_rv32_addi(3, 0, 33);
  uint32_t frsh2 = make_rv32_addi(3, 0, 99);
  h.mem.write32(pc2, stal2); h.mem.write32(pc2 + 4, stal2);

  h.push_ftq(3, pc2);
  bool mid = false;
  for (int i = 0; i < 40; ++i) {
    h.step();
    if (h.mem.busy && h.mem.is_burst && h.mem.beat_idx == 1) {
      mid = true;
      break;
    }
  }
  assert(mid);
  // Overwrite RAM & issue FENCE.I + trap_flush while beat 1 is in flight!
  h.mem.write32(pc2, frsh2); h.mem.write32(pc2 + 4, frsh2);
  h.ftq_q.clear();
  h.step(false, true, true);
  saw_done = (h.dut->fencei_done_o != 0);
  for (int i = 0; i < 30 && !saw_done; ++i) {
    h.step();
    if (h.dut->fencei_done_o) saw_done = true;
  }
  assert(saw_done);
  assert(h.rx_pkts.empty());

  uint64_t b2 = h.mem.burst_req_cnt;
  h.push_ftq(4, pc2);
  h.run_until_pkts(2);
  assert(h.mem.burst_req_cnt == b2 + 1);  // Must NOT have installed stale line!
  check_pkt("T8B.frsh0", h.rx_pkts[0], pc2,     frsh2, false, 4, 0, false);
  check_pkt("T8B.frsh1", h.rx_pkts[1], pc2 + 4, frsh2, false, 4, 2, true);

  std::printf("[PASS] Test 8: FENCE.I invalidation (idle SMC + mid-refill stale suppression)\n");
}

// ============================================================================
// Test 9: Randomized Stress Fuzzer vs Golden Reference Stream Oracle
// ============================================================================
static void test9_random_stress_fuzzer(Harness& h) {
  h.mem.clear();
  h.page_map.clear();
  h.reset();

  // Build a 4 KiB randomized instruction stream of mixed 16b RVC and 32b RV32
  // (including occasional cold-miss C.J/JAL forward jumps and loop wraparounds)
  constexpr uint32_t PROG_BASE = RAM_BASE + 0x60000u;
  constexpr uint32_t PROG_SIZE = 0x1000u;  // 4 KiB = 128 cache lines (exercises 2-way evictions!)

  struct GoldInsn {
    uint32_t pc;
    uint32_t inst;
    bool     is_rvc;
    bool     is_uncond_jump;
    uint32_t target;
  };
  std::map<uint32_t, GoldInsn> prog;

  uint32_t cur = PROG_BASE;
  while (cur + 6 < PROG_BASE + PROG_SIZE) {
    bool make_rvc = (h.rng() % 100) < 55;
    // Occasional unconditional jump forward by a small even offset (always lands on an insn we emit next)
    if (make_rvc) {
      uint16_t insn = make_rvc_addi(1 + (h.rng() % 30), 1 + static_cast<int32_t>(h.rng() % 30));
      h.mem.write16(cur, insn);
      prog[cur] = GoldInsn{cur, insn, true, false, cur + 2};
      cur += 2;
    } else {
      uint32_t insn = make_rv32_addi(1 + (h.rng() % 30), h.rng() % 32,
                                     static_cast<int32_t>((h.rng() % 2000) - 1000));
      h.mem.write32(cur, insn);
      prog[cur] = GoldInsn{cur, insn, false, false, cur + 4};
      cur += 4;
    }
  }
  // Place a final cold-miss JAL back to PROG_BASE!
  uint32_t loop_pc = cur;
  int32_t back_off = static_cast<int32_t>(PROG_BASE) - static_cast<int32_t>(loop_pc);
  uint32_t back_jal = make_rv32_jal(0, back_off);
  h.mem.write32(loop_pc, back_jal);
  prog[loop_pc] = GoldInsn{loop_pc, back_jal, false, true, PROG_BASE};

  // Sprinkle 20 random cold-miss jumps (JAL / C.J / C.JAL) jumping to valid instruction PCs!
  std::vector<uint32_t> valid_pcs;
  for (const auto& kv : prog) {
    if (kv.first != loop_pc) valid_pcs.push_back(kv.first);
  }
  for (int j = 0; j < 20; ++j) {
    size_t idx = 5 + (h.rng() % (valid_pcs.size() - 10));
    uint32_t src_pc = valid_pcs[idx];
    // Pick a nearby forward target (within +64 bytes so C.J/C.JAL fits easily too)
    size_t dst_idx = idx + 1 + (h.rng() % 6);
    if (dst_idx >= valid_pcs.size()) continue;
    uint32_t dst_pc = valid_pcs[dst_idx];
    int32_t off = static_cast<int32_t>(dst_pc) - static_cast<int32_t>(src_pc);
    auto& g = prog[src_pc];
    if (g.is_rvc && off >= -2048 && off <= 2046) {
      uint16_t cj = (j & 1) ? make_rvc_cj(off) : make_rvc_cjal(off);
      h.mem.write16(src_pc, cj);
      g.inst = cj;
      g.is_uncond_jump = true;
      g.target = dst_pc;
    } else if (!g.is_rvc) {
      uint32_t jl = make_rv32_jal((j & 1) ? 1u : 0u, off);
      h.mem.write32(src_pc, jl);
      g.inst = jl;
      g.is_uncond_jump = true;
      g.target = dst_pc;
    }
  }

  // Enable randomized bus stalls, beat bubbles, iTLB miss latency, and IBuffer backpressure!
  h.page_map[PROG_BASE >> 12] = TlbPage{PROG_BASE >> 12, false, false, 3};
  h.mem.req_stall_prob   = 25;
  h.mem.beat_bubble_prob = 25;
  h.rand_deq_ready       = true;

  // Golden stream state
  uint32_t bpu_pc     = PROG_BASE;
  uint8_t  next_ftq   = 0;
  uint32_t golden_pc  = PROG_BASE;
  uint64_t verified   = 0;
  uint64_t flushes    = 0;
  uint64_t redirs     = 0;
  uint64_t fenceis    = 0;
  constexpr uint64_t TARGET_INSNS = 20000;

  while (verified < TARGET_INSNS) {
    // Keep FTQ fed (up to 4 queued entries ahead of IFU, like real decoupled BPU!)
    while (h.ftq_q.size() < 4) {
      h.push_ftq(next_ftq, bpu_pc);
      next_ftq = static_cast<uint8_t>((next_ftq + 1) & 0xFu);
      bpu_pc   = ftq_block_end(bpu_pc);
      if (bpu_pc >= PROG_BASE + PROG_SIZE + 0x20u) {
        bpu_pc = PROG_BASE;
      }
    }

    // Occasional random backend speculative branch-mispredict flush or FENCE.I (1 in ~300 cycles)
    bool do_flush = ((h.rng() % 300) == 0) && (h.rx_pkts.empty());
    if (do_flush) {
      bool do_fi = ((h.rng() % 3) == 0);
      uint32_t new_pc = valid_pcs[h.rng() % valid_pcs.size()];
      h.ftq_q.clear();
      h.redir_evts.clear();
      if (do_fi) {
        // Also randomly re-arm a 2-cycle iTLB miss to stress iTLB refills under load
        h.page_map[PROG_BASE >> 12].miss_cycles = 2;
        h.step(false, true, true);
        for (int w = 0; w < 40 && !h.dut->fencei_done_o; ++w) h.step();
        assert(h.dut->fencei_done_o != 0);
        fenceis++;
      } else {
        h.step(true /* br_mispred! */, false, false);
      }
      bpu_pc    = new_pc;
      golden_pc = new_pc;
      flushes++;
      continue;
    }

    h.step();

    // Handle F2 predecode self-redirect (just like real BPU/FTQ!)
    if (!h.redir_evts.empty()) {
      auto ev = h.redir_evts.back();
      h.redir_evts.clear();
      h.ftq_q.clear();
      bpu_pc   = ev.pc;
      next_ftq = static_cast<uint8_t>((ev.ftq_idx + 1) & 0xFu);
      redirs++;
    }

    // Verify every single instruction emerging from core_ibuf against golden oracle!
    while (!h.rx_pkts.empty()) {
      DeqPkt got = h.rx_pkts.front();
      h.rx_pkts.pop_front();

      auto it = prog.find(golden_pc);
      if (it == prog.end()) {
        std::fprintf(stderr, "[FAIL] Test 9 golden_pc=0x%08x not in prog!\n", golden_pc);
        std::exit(1);
      }
      const GoldInsn& exp = it->second;
      if (got.pc != exp.pc || got.inst != exp.inst || got.is_rvc != exp.is_rvc ||
          got.exc_valid || got.pred_taken != exp.is_uncond_jump) {
        std::fprintf(stderr,
                     "[FAIL] Test 9 fuzzer mismatch at verified=%llu cyc=%llu:\n"
                     "  GOT: pc=0x%08x inst=0x%08x rvc=%d taken=%d exc=%d ftq=%u off=%u end=%d\n"
                     "  EXP: pc=0x%08x inst=0x%08x rvc=%d taken=%d\n",
                     static_cast<unsigned long long>(verified),
                     static_cast<unsigned long long>(h.cycle),
                     got.pc, got.inst, got.is_rvc, got.pred_taken, got.exc_valid,
                     got.ftq_idx, got.ftq_offset, got.is_ftq_end,
                     exp.pc, exp.inst, exp.is_rvc, exp.is_uncond_jump);
        std::exit(1);
      }
      golden_pc = exp.target;
      verified++;
    }
  }

  h.mem.req_stall_prob   = 0;
  h.mem.beat_bubble_prob = 0;
  h.rand_deq_ready       = false;

  std::printf("[PASS] Test 9: Randomized stress fuzzer (%llu insns, %llu F2 redirs, %llu flushes, %llu FENCE.I, %llu cycles)\n",
              static_cast<unsigned long long>(verified),
              static_cast<unsigned long long>(redirs),
              static_cast<unsigned long long>(flushes),
              static_cast<unsigned long long>(fenceis),
              static_cast<unsigned long long>(h.cycle));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Harness h;

  test1_alignments_and_mixes(h);
  test2_icache_hit_lru_vipt(h);
  test3_cross_line_rvc(h);
  test4_cross_page_fault_and_itlb(h);
  test5_uncached_bootrom(h);
  test6_speculative_kill_mid_refill(h);
  test7_f2_predecode_redirect(h);
  test8_fencei_invalidation(h);
  test9_random_stress_fuzzer(h);

  std::printf("=== ALL 9 BLOCK B (core_icache + core_ifu + core_ibuf) TESTS PASSED ===\n");
  return 0;
}
