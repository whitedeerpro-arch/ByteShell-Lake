// SPDX-License-Identifier: MIT
// Self-checking Verilator C++17 unit testbench for M0 foundation primitives:
//   1. core_skid_buf (10k random cycles + backpressure + flush + full-rate streaming)
//   2. core_sync_fifo (10k random cycles + true FWFT + flush + full/empty boundaries)
//   3. core_age_select (5k random cycles + 1-wide/2-wide alloc vs golden timestamp oracle)
//   4. core_sram_1rw1r_wrap (2KB & 1KB byte-mask writes + simultaneous Port0/Port1 reads)

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <random>
#include <vector>

#include "Vcore_m0_smoke_top.h"
#include "verilated.h"

double sc_time_stamp() { return 0.0; }

static void tick(Vcore_m0_smoke_top* dut) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
}

static void reset_dut(Vcore_m0_smoke_top* dut) {
  dut->rst_ni             = 0;
  dut->flush_i            = 0;
  dut->skid_in_valid_i    = 0;
  dut->skid_in_data_i     = 0;
  dut->skid_out_ready_i   = 0;
  dut->fifo_push_valid_i  = 0;
  dut->fifo_push_data_i   = 0;
  dut->fifo_pop_ready_i   = 0;
  dut->age_alloc0_valid_i = 0;
  dut->age_alloc0_idx_i   = 0;
  dut->age_alloc1_valid_i = 0;
  dut->age_alloc1_idx_i   = 0;
  dut->age_req_mask_i     = 0;
  dut->sram2k_csb0_i      = 1;
  dut->sram2k_web0_i      = 1;
  dut->sram2k_wmask0_i    = 0;
  dut->sram2k_addr0_i     = 0;
  dut->sram2k_din0_i      = 0;
  dut->sram2k_csb1_i      = 1;
  dut->sram2k_addr1_i     = 0;
  dut->sram1k_csb0_i      = 1;
  dut->sram1k_web0_i      = 1;
  dut->sram1k_wmask0_i    = 0;
  dut->sram1k_addr0_i     = 0;
  dut->sram1k_din0_i      = 0;
  dut->sram1k_csb1_i      = 1;
  dut->sram1k_addr1_i     = 0;
  for (int i = 0; i < 4; ++i) tick(dut);
  dut->rst_ni = 1;
  tick(dut);
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vcore_m0_smoke_top();
  std::mt19937 rng(0xC0DE2026u);

  reset_dut(dut);

  // --------------------------------------------------------------------------
  // Test 1: core_skid_buf random backpressure + flush + full-rate streaming
  // --------------------------------------------------------------------------
  {
    std::deque<uint32_t> model;
    uint32_t next_val = 1;
    bool holding_in = false;
    uint32_t held_data = 0;
    uint64_t popped = 0;

    for (int cyc = 0; cyc < 10000; ++cyc) {
      bool do_flush = (rng() % 500) == 0;
      bool out_rdy  = (cyc < 500) ? true : ((rng() % 100) < 60);  // First 500 cyc: full rate

      if (!holding_in && ((cyc < 500) || ((rng() % 100) < 65))) {
        holding_in = true;
        held_data  = next_val++;
      }

      dut->flush_i          = do_flush ? 1 : 0;
      dut->skid_in_valid_i  = holding_in ? 1 : 0;
      dut->skid_in_data_i   = held_data;
      dut->skid_out_ready_i = out_rdy ? 1 : 0;
      dut->eval();

      // Check output before posedge
      if (dut->skid_out_valid_o != (!model.empty())) {
        std::fprintf(stderr, "[FAIL] skid_buf cyc=%d out_valid=%d model_empty=%d\n",
                     cyc, dut->skid_out_valid_o, model.empty());
        return 1;
      }
      if (!model.empty() && dut->skid_out_data_o != model.front()) {
        std::fprintf(stderr, "[FAIL] skid_buf cyc=%d data=0x%08x exp=0x%08x\n",
                     cyc, dut->skid_out_data_o, model.front());
        return 1;
      }

      bool in_fire  = !do_flush && holding_in && dut->skid_in_ready_o;
      bool out_fire = !do_flush && !model.empty() && out_rdy;

      tick(dut);

      if (do_flush) {
        model.clear();
        holding_in = false;
      } else {
        if (out_fire) {
          model.pop_front();
          popped++;
        }
        if (in_fire) {
          model.push_back(held_data);
          holding_in = false;
        }
      }
    }
    dut->flush_i = 0;
    dut->skid_in_valid_i = 0;
    dut->skid_out_ready_i = 0;
    std::printf("[PASS] core_skid_buf (10000 cyc, %llu transfers verified)\n",
                static_cast<unsigned long long>(popped));
  }

  // --------------------------------------------------------------------------
  // Test 2: core_sync_fifo true FWFT + back-to-back + flush
  // --------------------------------------------------------------------------
  {
    std::deque<uint32_t> model;
    uint32_t next_val = 0x10000;
    uint64_t popped = 0;

    for (int cyc = 0; cyc < 10000; ++cyc) {
      bool do_flush = (rng() % 400) == 0;
      bool want_push = (rng() % 100) < 55;
      bool want_pop  = (rng() % 100) < 55;
      uint32_t push_d = next_val;

      dut->flush_i           = do_flush ? 1 : 0;
      dut->fifo_push_valid_i = want_push ? 1 : 0;
      dut->fifo_push_data_i  = push_d;
      dut->fifo_pop_ready_i  = want_pop ? 1 : 0;
      dut->eval();

      if (dut->fifo_count_o != model.size()) {
        std::fprintf(stderr, "[FAIL] sync_fifo cyc=%d count=%d exp=%zu\n",
                     cyc, dut->fifo_count_o, model.size());
        return 1;
      }
      if (dut->fifo_pop_valid_o != (!model.empty())) {
        std::fprintf(stderr, "[FAIL] sync_fifo cyc=%d pop_valid mismatch\n", cyc);
        return 1;
      }
      if (!model.empty() && dut->fifo_pop_data_o != model.front()) {
        std::fprintf(stderr, "[FAIL] sync_fifo cyc=%d FWFT data=0x%08x exp=0x%08x\n",
                     cyc, dut->fifo_pop_data_o, model.front());
        return 1;
      }

      bool do_push = !do_flush && want_push && dut->fifo_push_ready_o;
      bool do_pop  = !do_flush && want_pop && dut->fifo_pop_valid_o;

      tick(dut);

      if (do_flush) {
        model.clear();
      } else {
        if (do_pop) {
          model.pop_front();
          popped++;
        }
        if (do_push) {
          model.push_back(push_d);
          next_val++;
        }
      }
    }
    dut->flush_i = 0;
    dut->fifo_push_valid_i = 0;
    dut->fifo_pop_ready_i = 0;
    std::printf("[PASS] core_sync_fifo (10000 cyc, %llu FWFT transfers verified)\n",
                static_cast<unsigned long long>(popped));
  }

  // --------------------------------------------------------------------------
  // Test 3: core_age_select (N=8) 1-wide & 2-wide alloc vs timestamp oracle
  // --------------------------------------------------------------------------
  {
    reset_dut(dut);
    uint64_t ts[8];
    for (int i = 0; i < 8; ++i) ts[i] = static_cast<uint64_t>(i);
    uint64_t next_ts = 8;

    for (int cyc = 0; cyc < 5000; ++cyc) {
      bool do_flush = (rng() % 500) == 0;
      uint8_t req = static_cast<uint8_t>(rng() & 0xFF);
      int n_alloc = static_cast<int>(rng() % 3);  // 0, 1, or 2 allocs
      int a0 = static_cast<int>(rng() % 8);
      int a1 = static_cast<int>(rng() % 8);
      if (n_alloc == 2 && a0 == a1) a1 = (a0 + 1) % 8;

      dut->flush_i            = do_flush ? 1 : 0;
      dut->age_req_mask_i     = req;
      dut->age_alloc0_valid_i = (!do_flush && n_alloc >= 1) ? 1 : 0;
      dut->age_alloc0_idx_i   = a0;
      dut->age_alloc1_valid_i = (!do_flush && n_alloc == 2) ? 1 : 0;
      dut->age_alloc1_idx_i   = a1;
      dut->eval();

      // Verify combinational oldest-first grant against golden timestamp array
      bool exp_v = (req != 0);
      int exp_idx = 0;
      uint64_t best_ts = UINT64_MAX;
      for (int i = 0; i < 8; ++i) {
        if ((req & (1u << i)) && ts[i] < best_ts) {
          best_ts = ts[i];
          exp_idx = i;
        }
      }
      uint8_t exp_oh = exp_v ? static_cast<uint8_t>(1u << exp_idx) : 0;

      if (dut->age_grant_valid_o != exp_v || dut->age_grant_oh_o != exp_oh ||
          (exp_v && dut->age_grant_idx_o != exp_idx)) {
        std::fprintf(stderr,
                     "[FAIL] age_select cyc=%d req=0x%02x got(v=%d oh=0x%02x idx=%d) exp(v=%d oh=0x%02x idx=%d)\n",
                     cyc, req, dut->age_grant_valid_o, dut->age_grant_oh_o, dut->age_grant_idx_o,
                     exp_v, exp_oh, exp_idx);
        return 1;
      }

      tick(dut);

      if (do_flush) {
        for (int i = 0; i < 8; ++i) ts[i] = static_cast<uint64_t>(i);
        next_ts = 8;
      } else {
        if (n_alloc >= 1) ts[a0] = next_ts++;
        if (n_alloc == 2) ts[a1] = next_ts++;
      }
    }
    dut->flush_i = 0;
    dut->age_alloc0_valid_i = 0;
    dut->age_alloc1_valid_i = 0;
    std::printf("[PASS] core_age_select (5000 cyc 1-wide/2-wide age-matrix verified)\n");
  }

  // --------------------------------------------------------------------------
  // Test 4: core_sram_1rw1r_wrap (2KB & 1KB byte-mask writes + dual reads)
  // --------------------------------------------------------------------------
  {
    std::vector<uint32_t> m2k(512, 0), m1k(256, 0);

    // Initialize full words then apply byte-masked updates
    for (int a = 0; a < 64; ++a) {
      uint32_t d2 = 0xA5000000u ^ (static_cast<uint32_t>(a) * 0x01010101u);
      uint32_t d1 = 0x5A000000u ^ (static_cast<uint32_t>(a) * 0x02030405u);
      m2k[a] = d2;
      m1k[a] = d1;

      dut->sram2k_csb0_i = 0; dut->sram2k_web0_i = 0; dut->sram2k_wmask0_i = 0xF;
      dut->sram2k_addr0_i = a; dut->sram2k_din0_i = d2;
      dut->sram1k_csb0_i = 0; dut->sram1k_web0_i = 0; dut->sram1k_wmask0_i = 0xF;
      dut->sram1k_addr0_i = a; dut->sram1k_din0_i = d1;
      tick(dut);
    }

    // Partial byte-mask write to addr 7
    uint32_t patch = 0x11223344u;
    m2k[7] = (m2k[7] & 0xFF00FF00u) | (patch & 0x00FF00FFu);  // wmask = 0b0101
    m1k[7] = (m1k[7] & 0x00FF00FFu) | (patch & 0xFF00FF00u);  // wmask = 0b1010
    dut->sram2k_csb0_i = 0; dut->sram2k_web0_i = 0; dut->sram2k_wmask0_i = 0x5;
    dut->sram2k_addr0_i = 7; dut->sram2k_din0_i = patch;
    dut->sram1k_csb0_i = 0; dut->sram1k_web0_i = 0; dut->sram1k_wmask0_i = 0xA;
    dut->sram1k_addr0_i = 7; dut->sram1k_din0_i = patch;
    tick(dut);

    // Simultaneous Port 0 Read + Port 1 Read (2-cycle pipeline: SRAM + capture flop)
    dut->sram2k_csb0_i = 0; dut->sram2k_web0_i = 1; dut->sram2k_addr0_i = 7;
    dut->sram2k_csb1_i = 0;                         dut->sram2k_addr1_i = 8;
    dut->sram1k_csb0_i = 0; dut->sram1k_web0_i = 1; dut->sram1k_addr0_i = 7;
    dut->sram1k_csb1_i = 0;                         dut->sram1k_addr1_i = 9;
    tick(dut);  // SRAM outputs raw dout
    dut->sram2k_csb0_i = 1; dut->sram2k_csb1_i = 1;
    dut->sram1k_csb0_i = 1; dut->sram1k_csb1_i = 1;
    tick(dut);  // Capture flop latches dout

    if (dut->sram2k_dout0_o != m2k[7] || dut->sram2k_dout1_o != m2k[8] ||
        dut->sram1k_dout0_o != m1k[7] || dut->sram1k_dout1_o != m1k[9]) {
      std::fprintf(stderr,
                   "[FAIL] sram_1rw1r mismatch: 2k=(%08x/%08x exp %08x/%08x) 1k=(%08x/%08x exp %08x/%08x)\n",
                   dut->sram2k_dout0_o, dut->sram2k_dout1_o, m2k[7], m2k[8],
                   dut->sram1k_dout0_o, dut->sram1k_dout1_o, m1k[7], m1k[9]);
      return 1;
    }
    std::printf("[PASS] core_sram_1rw1r_wrap (2KB & 1KB byte-mask + dual-port reads verified)\n");
  }

  delete dut;
  std::printf("=== ALL M0 PRIMITIVE UNIT TESTS PASSED ===\n");
  return 0;
}
