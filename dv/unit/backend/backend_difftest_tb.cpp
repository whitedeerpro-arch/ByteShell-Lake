// SPDX-License-Identifier: MIT
// Standalone Lockstep RVFI Diff-Test Harness for Block C (core_midend_backend)
// Drives 2-wide instructions + behavioral OoO MemBlock + compares EVERY commit against Rv32Iss!

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>

#include "Vbackend_difftest_wrap.h"
#include "verilated.h"
#include "rv32_iss.hpp"

using namespace corekernel;

double sc_time_stamp() { return 0.0; }

struct MockSqEntry {
  bool     valid     = false;
  bool     committed = false;
  bool     ready     = false;
  uint32_t paddr     = 0;
  uint32_t data      = 0;
  uint8_t  size      = 4;
  uint8_t  br_dep    = 0;
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 2) {
    std::fprintf(stderr, "Usage: %s <test.elf> [max_cycles]\n", argv[0]);
    return 2;
  }
  const int max_cycles = (argc >= 3) ? std::atoi(argv[2]) : 200000;

  // Two identical ISS instances:
  //   - ref: stepped strictly in lockstep on every RVFI commit!
  //   - mem_model: mirrors backing physical RAM for RTL execution (identical initial ELF!)
  Rv32Iss ref(4u * 1024u * 1024u);
  Rv32Iss mem(4u * 1024u * 1024u);
  uint32_t entry = 0;
  if (!ref.load_elf(argv[1], entry) || !mem.load_elf(argv[1], entry)) {
    std::fprintf(stderr, "Failed to load ELF %s\n", argv[1]);
    return 1;
  }
  ref.reset(entry);
  mem.reset(entry);

  auto* dut = new Vbackend_difftest_wrap();
  dut->rst_ni = 0;
  dut->clk_i  = 0;
  dut->eval();
  for (int i = 0; i < 4; ++i) {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  }
  dut->rst_ni = 1;

  // Behavioral FTQ ring (16 entries, backpressured when full just like real core_ftq!)
  std::array<uint32_t, 16> ftq_start{};
  uint8_t  ftq_head = 0;
  uint8_t  ftq_tail = 0;
  uint32_t fetch_pc = entry;

  struct FetchItem {
    uint32_t inst = 0;
    bool     is_rvc = false;
    uint8_t  ftq_idx = 0;
    uint8_t  ftq_off = 0;
    bool     exc_v = false;
    uint8_t  exc_code = 0;
    bool     exc_hi = false;
  };
  std::deque<FetchItem> ibuf;

  std::array<MockSqEntry, 8> sq{};
  uint8_t sq_tail = 0;

  auto sync_mem_csrs = [&]() {
    mem.priv    = dut->csr_priv_o;
    mem.satp    = dut->csr_satp_o;
    mem.mstatus = (uint32_t(dut->csr_mprv_o) << 17) |
                  (uint32_t(dut->csr_mpp_o) << 11) |
                  (uint32_t(dut->csr_sum_o) << 18) |
                  (uint32_t(dut->csr_mxr_o) << 19);
  };

  auto fetch_one = [&]() {
    sync_mem_csrs();
    FetchItem it{};
    uint8_t idx = ftq_tail & 0xFu;
    ftq_start[idx] = fetch_pc >> 1;
    ftq_tail++;
    it.ftq_idx = idx;
    it.ftq_off = 0;

    uint32_t pa_lo = 0, exc = 0;
    if (!mem.translate(fetch_pc, ACC_FETCH, pa_lo, exc)) {
      it.exc_v = true; it.exc_code = uint8_t(exc);
      fetch_pc += 4;
      ibuf.push_back(it);
      return;
    }
    uint32_t lo16 = 0;
    if (!mem.phys_read(pa_lo, 2, lo16)) {
      it.exc_v = true; it.exc_code = EXC_INSN_ACCESS_FAULT;
      fetch_pc += 4;
      ibuf.push_back(it);
      return;
    }
    if ((lo16 & 3u) != 3u) {
      it.inst = lo16 & 0xFFFFu;
      it.is_rvc = true;
      fetch_pc += 2;
    } else {
      uint32_t pa_hi = 0;
      if (!mem.translate(fetch_pc + 2u, ACC_FETCH, pa_hi, exc)) {
        it.exc_v = true; it.exc_code = uint8_t(exc); it.exc_hi = true;
        fetch_pc += 4;
        ibuf.push_back(it);
        return;
      }
      uint32_t hi16 = 0;
      if (!mem.phys_read(pa_hi, 2, hi16)) {
        it.exc_v = true; it.exc_code = EXC_INSN_ACCESS_FAULT; it.exc_hi = true;
        fetch_pc += 4;
        ibuf.push_back(it);
        return;
      }
      it.inst = (lo16 & 0xFFFFu) | ((hi16 & 0xFFFFu) << 16);
      it.is_rvc = false;
      fetch_pc += 4;
    }
    ibuf.push_back(it);
  };

  // Pending 1-cycle MemBlock WB latch
  struct MemWbLat {
    bool valid = false; uint8_t rob = 0; bool rd_en = false; uint8_t pd = 0;
    uint32_t data = 0; bool exc_v = false; uint8_t exc_c = 0; uint32_t exc_t = 0;
  } next_wb;

  uint64_t total_retired = 0;
  uint64_t dual_commit_cycles = 0;
  uint64_t mispreds = 0;

  auto check_rvfi = [&](int slot, bool valid, uint32_t insn, bool trap, bool intr,
                        uint8_t mode, uint8_t rd_addr, uint32_t rd_wdata,
                        uint32_t pc_r, uint32_t pc_w, int cyc) -> bool {
    if (!valid) return true;
    RvfiCommit gold = ref.step(false);
    total_retired++;
    bool ok = (gold.pc_rdata == pc_r) &&
              (gold.pc_wdata == pc_w) &&
              (gold.trap == trap) &&
              (gold.mode == mode) &&
              (gold.rd_addr == rd_addr) &&
              (rd_addr == 0 || gold.rd_wdata == rd_wdata);
    if (!ok) {
      std::fprintf(stderr,
                   "[DIFF MISMATCH] cyc=%d slot=%d retired=%llu\n"
                   "  RTL : pc=0x%08x->0x%08x insn=0x%08x trap=%d mode=%u rd=x%u val=0x%08x\n"
                   "  GOLD: pc=0x%08x->0x%08x insn=0x%08x trap=%d mode=%u rd=x%u val=0x%08x (cause=0x%x tval=0x%x)\n",
                   cyc, slot, static_cast<unsigned long long>(total_retired),
                   pc_r, pc_w, insn, trap, mode, rd_addr, rd_wdata,
                   gold.pc_rdata, gold.pc_wdata, gold.insn, gold.trap, gold.mode,
                   gold.rd_addr, gold.rd_wdata, gold.trap_cause, gold.trap_tval);
      return false;
    }
    return true;
  };

  for (int cyc = 0; cyc < max_cycles && !mem.halted; ++cyc) {
    // Keep mock IBuffer topped up without ever overwriting any live 4-bit FTQ slot (max 12 in flight)
    while (ibuf.size() < 2 && uint8_t((ftq_tail - ftq_head) & 0xFu) < 12) fetch_one();

    // Count free SQ entries
    int sq_used = 0;
    for (int i = 0; i < 8; ++i) if (sq[i].valid) sq_used++;

    // Drive inputs
    dut->ib0_valid_i      = ibuf.size() >= 1 ? 1 : 0;
    dut->ib0_inst_i       = ibuf.size() >= 1 ? ibuf[0].inst : 0;
    dut->ib0_is_rvc_i     = ibuf.size() >= 1 ? ibuf[0].is_rvc : 0;
    dut->ib0_ftq_idx_i    = ibuf.size() >= 1 ? ibuf[0].ftq_idx : 0;
    dut->ib0_ftq_off_i    = ibuf.size() >= 1 ? ibuf[0].ftq_off : 0;
    dut->ib0_pred_taken_i = 0;
    dut->ib0_exc_valid_i  = ibuf.size() >= 1 ? ibuf[0].exc_v : 0;
    dut->ib0_exc_code_i   = ibuf.size() >= 1 ? ibuf[0].exc_code : 0;
    dut->ib0_exc_hi_i     = ibuf.size() >= 1 ? ibuf[0].exc_hi : 0;

    dut->ib1_valid_i      = ibuf.size() >= 2 ? 1 : 0;
    dut->ib1_inst_i       = ibuf.size() >= 2 ? ibuf[1].inst : 0;
    dut->ib1_is_rvc_i     = ibuf.size() >= 2 ? ibuf[1].is_rvc : 0;
    dut->ib1_ftq_idx_i    = ibuf.size() >= 2 ? ibuf[1].ftq_idx : 0;
    dut->ib1_ftq_off_i    = ibuf.size() >= 2 ? ibuf[1].ftq_off : 0;
    dut->ib1_pred_taken_i = 0;
    dut->ib1_exc_valid_i  = ibuf.size() >= 2 ? ibuf[1].exc_v : 0;
    dut->ib1_exc_code_i   = ibuf.size() >= 2 ? ibuf[1].exc_code : 0;
    dut->ib1_exc_hi_i     = ibuf.size() >= 2 ? ibuf[1].exc_hi : 0;

    dut->lq_free_cnt_i    = 8;
    dut->sq_free_cnt_i    = uint8_t(8 - sq_used);
    dut->alloc_sq_idx0_i  = sq_tail & 7u;
    dut->alloc_sq_idx1_i  = uint8_t((sq_tail + 1) & 7u);
    dut->sq_empty_i       = 1;  // Mock SQ drains committed stores immediately on commit; younger speculative stores must NOT block ROB-head serial ops!

    dut->mem_wb_valid_i     = next_wb.valid ? 1 : 0;
    dut->mem_wb_rob_idx_i   = next_wb.rob;
    dut->mem_wb_rd_en_i     = next_wb.rd_en ? 1 : 0;
    dut->mem_wb_pd_i        = next_wb.pd;
    dut->mem_wb_data_i      = next_wb.data;
    dut->mem_wb_exc_valid_i = next_wb.exc_v ? 1 : 0;
    dut->mem_wb_exc_code_i  = next_wb.exc_c;
    dut->mem_wb_exc_tval_i  = next_wb.exc_t;

    dut->mtime_i    = uint64_t(cyc);
    dut->irq_mtip_i = 0;

    // Two eval passes so combinational FTQ PC reads resolve
    dut->clk_i = 0;
    dut->eval();
    dut->ftq_start0_i       = ftq_start[dut->ftq_idx0_o & 0xFu];
    dut->ftq_start1_i       = ftq_start[dut->ftq_idx1_o & 0xFu];
    dut->ftq_start2_i       = ftq_start[dut->ftq_idx2_o & 0xFu];
    dut->ftq_start3_i       = ftq_start[dut->ftq_idx3_o & 0xFu];
    dut->ftq_ex0_pred_tgt_i = 0;
    dut->eval();

    // 1. Check RVFI commits before clock edge!
    uint8_t ftq_head_pre = ftq_head;
    if (dut->rvfi0_valid_o && dut->rvfi1_valid_o) dual_commit_cycles++;
    if (dut->rvfi0_valid_o) ftq_head++;
    if (dut->rvfi1_valid_o) ftq_head++;
    if (!check_rvfi(0, dut->rvfi0_valid_o, dut->rvfi0_insn_o, dut->rvfi0_trap_o, dut->rvfi0_intr_o,
                    dut->rvfi0_mode_o, dut->rvfi0_rd_addr_o, dut->rvfi0_rd_wdata_o,
                    dut->rvfi0_pc_rdata_o, dut->rvfi0_pc_wdata_o, cyc)) return 1;
    if (!check_rvfi(1, dut->rvfi1_valid_o, dut->rvfi1_insn_o, dut->rvfi1_trap_o, false,
                    dut->rvfi1_mode_o, dut->rvfi1_rd_addr_o, dut->rvfi1_rd_wdata_o,
                    dut->rvfi1_pc_rdata_o, dut->rvfi1_pc_wdata_o, cyc)) return 1;

    // 2. Capture outputs before posedge
    bool do_trap_flush = dut->trap_flush_o != 0;
    uint32_t trap_pc   = dut->trap_flush_pc_o;
    bool do_br_valid   = dut->br_valid_o != 0;
    bool do_br_mispred = (dut->br_valid_o && dut->br_mispred_o);
    uint8_t br_mask    = dut->br_chkpt_mask_o;
    uint32_t br_pc     = dut->br_target_pc_o;
    uint8_t ib_rdy     = dut->ibuf_ready_o;
    uint8_t alloc_st   = dut->mem_alloc_store_o;
    uint8_t alloc_bd0  = dut->mem_alloc_br_dep0_o;
    uint8_t alloc_bd1  = dut->mem_alloc_br_dep1_o;
    bool comm_st       = dut->comm_store_valid_o != 0;
    uint8_t comm_sq    = dut->comm_sq_idx_o;

    // Capture MemBlock issue
    MemWbLat wb_cal{};
    if (dut->mem_iss_valid_o && !do_trap_flush &&
        !(do_br_mispred && (dut->mem_iss_br_dep_o & br_mask))) {
      sync_mem_csrs();
      uint32_t va  = dut->mem_iss_base_o + dut->mem_iss_imm_o;
      uint32_t op  = dut->mem_iss_op_o;
      uint32_t amo = dut->mem_iss_amo_o;
      uint32_t sdv = dut->mem_iss_sdata_o;
      wb_cal.valid = true;
      wb_cal.rob   = dut->mem_iss_rob_idx_o;
      wb_cal.rd_en = dut->mem_iss_rd_en_o != 0;
      wb_cal.pd    = dut->mem_iss_pd_o;

      auto sign_ext = [](uint32_t v, int bits) -> uint32_t {
        uint32_t m = 1u << (bits - 1);
        return (v ^ m) - m;
      };

      if (op <= 4) {  // LOAD: LB/LH/LW/LBU/LHU
        uint8_t sz = (op == 0 || op == 3) ? 1 : (op == 1 || op == 4) ? 2 : 4;
        uint32_t pa = 0, exc = 0;
        if (va & (sz - 1u)) {
          wb_cal.exc_v = true; wb_cal.exc_c = EXC_LOAD_MISALIGNED; wb_cal.exc_t = va;
        } else if (!mem.translate(va, ACC_LOAD, pa, exc)) {
          wb_cal.exc_v = true; wb_cal.exc_c = uint8_t(exc); wb_cal.exc_t = va;
        } else {
          // Simple STLF check over ready SQ entries (newest wins)
          uint32_t raw = 0;
          bool ok = mem.phys_read(pa, sz, raw);
          for (int k = 0; k < 8; ++k) {
            int idx = (sq_tail + k) & 7;
            if (sq[idx].valid && sq[idx].ready && sq[idx].paddr == pa && sq[idx].size == sz) {
              raw = sq[idx].data;
              ok  = true;
            }
          }
          if (!ok) {
            wb_cal.exc_v = true; wb_cal.exc_c = EXC_LOAD_ACCESS_FAULT; wb_cal.exc_t = va;
          } else {
            if (op == 0) wb_cal.data = sign_ext(raw & 0xFFu, 8);
            else if (op == 1) wb_cal.data = sign_ext(raw & 0xFFFFu, 16);
            else if (op == 3) wb_cal.data = raw & 0xFFu;
            else if (op == 4) wb_cal.data = raw & 0xFFFFu;
            else wb_cal.data = raw;
          }
        }
      } else if (op <= 7) {  // STORE: SB/SH/SW (buffered in SQ until ROB commit!)
        uint8_t sz = (op == 5) ? 1 : (op == 6) ? 2 : 4;
        uint32_t pa = 0, exc = 0;
        if (va & (sz - 1u)) {
          wb_cal.exc_v = true; wb_cal.exc_c = EXC_STORE_MISALIGNED; wb_cal.exc_t = va;
        } else if (!mem.translate(va, ACC_STORE, pa, exc)) {
          wb_cal.exc_v = true; wb_cal.exc_c = uint8_t(exc); wb_cal.exc_t = va;
        } else {
          uint8_t si = dut->mem_iss_sq_idx_o & 7u;
          sq[si].ready = true;
          sq[si].paddr = pa;
          sq[si].data  = sdv;
          sq[si].size  = sz;
        }
      } else {  // LR / SC / AMO (executed at ROB head!)
        uint32_t pa = 0, exc = 0;
        AccessType at = (op == 8) ? ACC_LOAD : ACC_STORE;
        if (va & 3u) {
          wb_cal.exc_v = true; wb_cal.exc_c = (op == 8) ? EXC_LOAD_MISALIGNED : EXC_STORE_MISALIGNED; wb_cal.exc_t = va;
        } else if (!mem.translate(va, at, pa, exc)) {
          wb_cal.exc_v = true; wb_cal.exc_c = uint8_t(exc); wb_cal.exc_t = va;
        } else if (op == 8) {  // LR.W
          uint32_t val = 0;
          if (!mem.phys_read(pa, 4, val)) { wb_cal.exc_v = true; wb_cal.exc_c = EXC_LOAD_ACCESS_FAULT; wb_cal.exc_t = va; }
          else { mem.resv_valid = true; mem.resv_paddr = pa; wb_cal.data = val; }
        } else if (op == 9) {  // SC.W
          bool ok = mem.resv_valid && (mem.resv_paddr == pa);
          mem.resv_valid = false;
          if (ok) { mem.phys_write(pa, 4, sdv); wb_cal.data = 0; }
          else    { wb_cal.data = 1; }
        } else {  // AMO
          uint32_t oldv = 0;
          mem.phys_read(pa, 4, oldv);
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
          wb_cal.data = oldv;
        }
      }
    }

    // Clock edge
    dut->clk_i = 1;
    dut->eval();

    // Update mock SQ & frontend after posedge
    if (comm_st && sq[comm_sq].valid && sq[comm_sq].ready) {
      mem.phys_write(sq[comm_sq].paddr, sq[comm_sq].size, sq[comm_sq].data);
      sq[comm_sq].valid = false;
      sq[comm_sq].ready = false;
    }

    if (do_trap_flush) {
      ibuf.clear();
      ftq_head = ftq_tail = 0;
      fetch_pc = trap_pc;
      for (auto& e : sq) { e.valid = false; e.ready = false; }
      sq_tail = 0;
      next_wb = {};
      mem.resv_valid = false;
    } else if (do_br_mispred) {
      mispreds++;
      ibuf.clear();
      // Roll back mock FTQ tail right past the mispredicting branch's 4-bit FTQ index!
      ftq_tail = uint8_t((dut->ftq_idx0_o + 1) & 0xFu);
      fetch_pc = br_pc;
      for (auto& e : sq) {
        if (e.valid && (e.br_dep & br_mask)) { e.valid = false; e.ready = false; }
      }
      // Roll back sq_tail past oldest squashed entries
      int live_st = 0;
      for (int i = 0; i < 8; ++i) if (sq[i].valid) live_st++;
      if (live_st == 0) sq_tail = 0;
      else {
        // Walk backwards from sq_tail while slot is invalid
        while (!sq[(sq_tail - 1) & 7u].valid) sq_tail = uint8_t((sq_tail - 1) & 7u);
      }
      next_wb = wb_cal;
    } else {
      if (do_br_valid && !do_br_mispred) {
        for (auto& e : sq) e.br_dep &= uint8_t(~br_mask);
      }
      if (ib_rdy & 1) { if (!ibuf.empty()) ibuf.pop_front(); }
      if (ib_rdy & 2) { if (!ibuf.empty()) ibuf.pop_front(); }
      if (alloc_st & 1) {
        sq[sq_tail & 7u] = {true, false, false, 0, 0, 4, alloc_bd0};
        sq_tail = uint8_t((sq_tail + 1) & 7u);
      }
      if (alloc_st & 2) {
        sq[sq_tail & 7u] = {true, false, false, 0, 0, 4, alloc_bd1};
        sq_tail = uint8_t((sq_tail + 1) & 7u);
      }
      next_wb = wb_cal;
    }
  }

  delete dut;

  if (!mem.halted) {
    std::fprintf(stderr, "  DEBUG: fetch_pc=0x%08x ref.pc=0x%08x ibuf=%zu ftq_h=%u ftq_t=%u rob_head=%u rvfi0_v=%d br_v=%d trap=%d\n",
                 fetch_pc, ref.pc, ibuf.size(), ftq_head, ftq_tail, dut->rob_head_idx_o, dut->rvfi0_valid_o, dut->br_valid_o, dut->trap_flush_o);
  }
  if (!mem.halted || mem.exit_code != 0) {
    std::fprintf(stderr, "[FAIL] Block C did not finish cleanly! halted=%d exit=%u retired=%llu\n",
                 mem.halted, mem.exit_code, static_cast<unsigned long long>(total_retired));
    return 1;
  }

  std::printf("[PASS] Block C Lockstep RVFI Diff-Test PASSED %s! retired=%llu dual_commit_cycs=%llu mispreds=%llu\n",
              argv[1], static_cast<unsigned long long>(total_retired),
              static_cast<unsigned long long>(dual_commit_cycles),
              static_cast<unsigned long long>(mispreds));
  return 0;
}
