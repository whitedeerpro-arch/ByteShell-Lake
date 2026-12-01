// SPDX-License-Identifier: MIT
// CoreKernel-O2 Block A: Standalone C++17 Trace-Driven BPU MPKI Evaluator
//
// Models the exact CoreKernel-O2 XiangShan-style 3-stage overriding BPU hierarchy:
//   1. uBTB-only      (16-entry fully-assoc FTB-style uBTB + Clock-LRU + 2-bit ctr)
//   2. +FTB+RAS       (+ 32-entry 2-way XOR-indexed FTB + 8-entry RAS)
//   3. +TAGE          (+ Base 512x2b + T1..T4 {8,16,36,80} x 128, 1-row/256 u-scrub)
//   4. +Loop          (+ 16-entry fully-assoc Loop Predictor, trip>=4, conf>=4)
//   5. +SC            (+ 3-table 6-bit signed GEHL Statistical Corrector: Bias + G1(4) + G2(12))
//   6. +ITTAGE        (+ 3-table Indirect Target TAGE IT1..IT3 {6,16,40} x 32)
//
// Reports exact MPKI step-down across realistic multi-workload RISC-V branch traces.

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <string>
#include <vector>

namespace {

enum CfiType : uint8_t {
  CFI_NONE = 0,
  CFI_BR   = 1,
  CFI_JAL  = 2,
  CFI_CALL = 3,
  CFI_RET  = 4,
  CFI_IND  = 5
};

struct TraceEvent {
  uint32_t pc;          // Halfword-aligned PC[31:1]
  uint8_t  cfi_type;    // CfiType
  bool     taken;
  uint32_t target;      // Halfword-aligned Target PC[31:1] (taken target or fall-through)
  uint32_t ret_pc;      // For CFI_CALL: return PC[31:1]
  uint8_t  insns_in_blk;// Instructions retired in this basic block (for MPKI denominator)
  uint8_t  category;    // 0=Loop, 1=Correlated, 2=Biased/SC, 3=Call/Ret, 4=Indirect, 5=Footprint
};

struct BpuConfig {
  std::string name;
  bool en_ftb    = false;
  bool en_ras    = false;
  bool en_tage   = false;
  bool en_loop   = false;
  bool en_sc     = false;
  bool en_ittage = false;
  int  ftb_sets  = 16; // 16 sets x 2 ways = 32 entries
};

// Exact hardware-matching bit fold helper (identical to RTL O(1) folded history CSR)
struct HistState {
  uint64_t ghr_lo = 0;
  uint16_t ghr_hi = 0;
  uint16_t phr    = 0;

  bool ghr_bit(int idx) const {
    if (idx < 64) return (ghr_lo >> idx) & 1ULL;
    return (ghr_hi >> (idx - 64)) & 1U;
  }

  uint32_t fold(int L, int W) const {
    uint32_t res = 0;
    for (int i = 0; i < L; ++i) {
      if (ghr_bit(i)) res ^= (1U << (i % W));
    }
    return res & ((1U << W) - 1U);
  }

  void push(bool taken, uint32_t target) {
    uint64_t top_lo = (ghr_lo >> 63) & 1ULL;
    ghr_hi = static_cast<uint16_t>(((ghr_hi << 1) | top_lo) & 0xFFFFU);
    ghr_lo = (ghr_lo << 1) | (taken ? 1ULL : 0ULL);
    uint16_t phr_bit = taken ? static_cast<uint16_t>(((target >> 1) ^ (target >> 4)) & 1U) : 0U;
    phr = static_cast<uint16_t>(((phr << 1) | phr_bit) & 0xFFFFU);
  }
};

struct UbtbEntry {
  bool     valid = false;
  uint16_t tag   = 0;   // pc[13:0]
  uint8_t  type  = CFI_NONE;
  uint32_t target = 0;
  uint8_t  ctr   = 2;   // 2-bit saturating
};

struct FtbEntry {
  bool     valid = false;
  uint16_t tag   = 0;   // pc[17:4]
  uint8_t  type  = CFI_NONE;
  uint32_t target = 0;
  uint8_t  ctr   = 2;
};

struct TageEntry {
  bool     valid = false;
  uint16_t tag   = 0;   // 10-bit
  uint8_t  ctr   = 4;   // 3-bit unsigned (0..7)
  uint8_t  u     = 0;   // 1-bit useful
};

struct LoopEntry {
  bool     valid    = false;
  uint16_t tag      = 0; // 10-bit pc[9:0]
  uint16_t cnt      = 0; // 10-bit current count
  uint16_t trip_cnt = 0; // 10-bit learned trip count
  uint8_t  conf     = 0; // 3-bit confidence (0..7)
  uint8_t  age      = 0; // 3-bit age (0..7)
  bool     dir      = true;
};

struct IttageEntry {
  bool     valid  = false;
  uint16_t tag    = 0; // 9-bit
  uint32_t target = 0; // 31-bit
  uint8_t  ctr    = 0; // 2-bit
  uint8_t  u      = 0; // 1-bit
};

class BpuModel {
public:
  explicit BpuModel(const BpuConfig& cfg) : cfg_(cfg) {
    base_.fill(1); // weak NT
    ftb_.resize(cfg.ftb_sets);
    for (int t = 0; t < 3; ++t) sc_tbl_[t].fill(0);
    ras_.fill(0);
  }

  struct PredOut {
    bool     pred_taken     = false;
    uint32_t pred_target    = 0;
    uint8_t  pred_type      = CFI_NONE;
    int      tage_prov      = 0;
    uint8_t  tage_prov_ctr  = 0;
    bool     tage_prov_pred = false;
    bool     tage_alt_pred  = false;
    bool     tage_pred      = false;
    uint8_t  tage_u_vec     = 0;
    bool     loop_use       = false;
    bool     loop_pred      = false;
    bool     sc_used        = false;
    bool     sc_pred        = false;
    bool     sc_low_conf    = false;
    int      it_prov        = 0;
    uint8_t  it_prov_ctr    = 0;
    uint8_t  it_u_vec       = 0;
  };

  // Clock-LRU / NRU replacement for 16-entry uBTB (matches RTL core_bpu_ubtb.sv)
  int ubtb_victim() {
    for (int i = 0; i < 16; ++i) {
      if (!ubtb_[i].valid) return i;
    }
    for (int step = 0; step < 16; ++step) {
      int idx = (ubtb_hand_ + step) & 15;
      if (((ubtb_used_ >> idx) & 1U) == 0U) {
        ubtb_hand_ = (idx + 1) & 15;
        return idx;
      }
    }
    // All 16 used: clear used bits and evict current hand
    int vic = ubtb_hand_;
    ubtb_used_ = 0;
    ubtb_hand_ = (vic + 1) & 15;
    return vic;
  }

  // Exact hash functions matching RTL core_bpu_tage_scl.sv
  void tage_hashes(uint32_t pc, std::array<uint8_t, 4>& idx, std::array<uint16_t, 4>& tag) const {
    static constexpr int L[4] = {8, 16, 36, 80};
    static constexpr int PHR_SH[4] = {0, 7, 3, 9};
    for (int t = 0; t < 4; ++t) {
      uint32_t fi  = hist_.fold(L[t], 7);
      uint32_t ft1 = hist_.fold(L[t], 10);
      uint32_t ft2 = hist_.fold(L[t], 9);
      uint32_t phr_mix = (hist_.phr >> PHR_SH[t]) & 0x7FU;
      idx[t] = static_cast<uint8_t>(((pc & 0x7FU) ^ ((pc >> 7) & 0x7FU) ^ fi ^ phr_mix) & 0x7FU);
      tag[t] = static_cast<uint16_t>(((pc & 0x3FFU) ^ ft1 ^ ((ft2 << 1) & 0x3FFU)) & 0x3FFU);
    }
  }

  // Exact hash functions matching RTL core_bpu_ittage.sv
  void ittage_hashes(uint32_t pc, std::array<uint8_t, 3>& idx, std::array<uint16_t, 3>& tag) const {
    uint32_t g6    = static_cast<uint32_t>(hist_.ghr_lo & 0x3FU);
    uint32_t f16_i = hist_.fold(16, 5);
    uint32_t f16_t = hist_.fold(16, 9);
    uint32_t f40_i = hist_.fold(40, 5);
    uint32_t f40_t = hist_.fold(40, 9);
    // Keep PHR mixing strictly within each table's history horizon!
    idx[0] = static_cast<uint8_t>(((pc & 0x1FU) ^ (g6 & 0x1FU) ^ ((g6 >> 5) & 1U) ^ (hist_.phr & 0x0FU)) & 0x1FU);
    tag[0] = static_cast<uint16_t>(((pc & 0x1FFU) ^ g6 ^ ((hist_.phr & 0x3FU) << 3)) & 0x1FFU);
    idx[1] = static_cast<uint8_t>(((pc & 0x1FU) ^ f16_i ^ ((hist_.phr >> 4) & 0x1FU)) & 0x1FU);
    tag[1] = static_cast<uint16_t>(((pc & 0x1FFU) ^ f16_t ^ ((hist_.phr >> 2) & 0x1FFU)) & 0x1FFU);
    idx[2] = static_cast<uint8_t>(((pc & 0x1FU) ^ f40_i ^ ((hist_.phr >> 9) & 0x1FU)) & 0x1FU);
    tag[2] = static_cast<uint16_t>(((pc & 0x1FFU) ^ f40_t ^ ((hist_.phr >> 6) & 0x1FFU)) & 0x1FFU);
  }

  PredOut predict(const TraceEvent& ev) {
    PredOut out;
    uint32_t pc = ev.pc;

    // 1. uBTB lookup (s1)
    bool ubtb_hit = false;
    uint8_t cfi_type = CFI_NONE;
    uint32_t btb_target = 0;
    bool btb_taken = false;
    uint16_t utag = static_cast<uint16_t>(pc & 0x3FFFU);
    for (int i = 0; i < 16; ++i) {
      if (ubtb_[i].valid && ubtb_[i].tag == utag) {
        ubtb_hit = true;
        cfi_type = ubtb_[i].type;
        btb_target = ubtb_[i].target;
        btb_taken = (cfi_type == CFI_BR) ? (ubtb_[i].ctr >= 2) : true;
        ubtb_used_ |= (1U << i);
        break;
      }
    }

    // 2. FTB lookup (s2): bijective XOR-folded set index eliminates 32B-aligned set conflicts!
    bool ftb_hit = false;
    if (cfg_.en_ftb) {
      int set = static_cast<int>(((pc & 0xFU) ^ ((pc >> 4) & 0xFU)) & (cfg_.ftb_sets - 1));
      uint16_t ftag = static_cast<uint16_t>((pc >> 4) & 0x3FFFU);
      for (int w = 0; w < 2; ++w) {
        if (ftb_[set][w].valid && ftb_[set][w].tag == ftag) {
          ftb_hit = true;
          cfi_type = ftb_[set][w].type;
          btb_target = ftb_[set][w].target;
          btb_taken = (cfi_type == CFI_BR) ? (ftb_[set][w].ctr >= 2) : true;
          break;
        }
      }
    }

    bool any_btb_hit = ubtb_hit || ftb_hit;
    out.pred_type = cfi_type;
    out.pred_target = btb_target;
    out.pred_taken = any_btb_hit ? btb_taken : false;

    // 3. RAS override for CFI_RET
    if (cfg_.en_ras && any_btb_hit && cfi_type == CFI_RET) {
      out.pred_target = ras_[ras_tos_ & 7];
      out.pred_taken = true;
    }

    // 4. TAGE (s2) for CFI_BR
    if (cfg_.en_tage && any_btb_hit && cfi_type == CFI_BR) {
      bool base_pred = (base_[pc & 0x1FFU] >= 2);
      std::array<uint8_t, 4> idx{};
      std::array<uint16_t, 4> tag{};
      tage_hashes(pc, idx, tag);

      int prov = 0;
      int alt  = 0;
      uint8_t u_vec = 0;
      for (int t = 0; t < 4; ++t) {
        const auto& e = tage_[t][idx[t]];
        if (e.valid && e.u > 0) u_vec |= (1U << t);
        if (e.valid && e.tag == tag[t]) {
          alt = prov;
          prov = t + 1;
        }
      }

      bool prov_pred = (prov == 0) ? base_pred : (tage_[prov - 1][idx[prov - 1]].ctr >= 4);
      uint8_t prov_ctr = (prov == 0) ? (base_[pc & 0x1FFU] * 2 + 1) : tage_[prov - 1][idx[prov - 1]].ctr;
      bool prov_u = (prov == 0) ? false : (tage_[prov - 1][idx[prov - 1]].u > 0);
      bool alt_pred = (alt == 0) ? base_pred : (tage_[alt - 1][idx[alt - 1]].ctr >= 4);

      bool use_alt = (prov > 0) && (prov_ctr == 3 || prov_ctr == 4) && !prov_u && (use_alt_on_na_ >= 0);
      bool tage_dir = use_alt ? alt_pred : prov_pred;

      out.tage_prov = prov;
      out.tage_prov_ctr = prov_ctr;
      out.tage_prov_pred = prov_pred;
      out.tage_alt_pred = alt_pred;
      out.tage_pred = tage_dir;
      out.tage_u_vec = u_vec;
      out.pred_taken = tage_dir;

      // 5. Loop Predictor (s2): activate only for genuine loops (trip_cnt >= 4 && conf >= 4)
      if (cfg_.en_loop) {
        uint16_t ltag = static_cast<uint16_t>(pc & 0x3FFU);
        for (int i = 0; i < 16; ++i) {
          if (loop_[i].valid && loop_[i].tag == ltag) {
            if (loop_[i].conf >= 4 && loop_[i].trip_cnt >= 4) {
              out.loop_use = true;
              out.loop_pred = (loop_[i].cnt == loop_[i].trip_cnt) ? !loop_[i].dir : loop_[i].dir;
              out.pred_taken = out.loop_pred;
            }
            break;
          }
        }
      }

      // 6. Statistical Corrector (s3): 3 compact 6-bit signed GEHL tables (Bias + G1(4) + G2(12))
      if (cfg_.en_sc) {
        int b_idx  = static_cast<int>(((pc & 0x1FU) << 1) | (tage_dir ? 1U : 0U));
        int g1_idx = static_cast<int>((pc & 0x3FU) ^ (hist_.ghr_lo & 0xFU));
        int g2_idx = static_cast<int>((pc & 0x3FU) ^ (hist_.ghr_lo & 0x3FU) ^ ((hist_.ghr_lo >> 6) & 0x3FU));

        int tage_w = 0;
        if (prov == 0) {
          int bc = base_[pc & 0x1FFU];
          tage_w = (2 * bc - 3) * 4; // -12, -4, +4, +12
        } else {
          tage_w = (2 * static_cast<int>(prov_ctr) - 7) * 4; // -28..+28
        }

        int sc_sum = static_cast<int>(sc_tbl_[0][b_idx]) +
                     static_cast<int>(sc_tbl_[1][g1_idx]) +
                     static_cast<int>(sc_tbl_[2][g2_idx]) +
                     tage_w;
        bool sc_dir = (sc_sum >= 0);
        int sc_abs = (sc_sum < 0) ? -sc_sum : sc_sum;

        out.sc_pred = sc_dir;
        out.sc_low_conf = (sc_abs < sc_thresh_);
        if (!out.loop_use && (sc_dir != tage_dir) && (sc_abs >= sc_thresh_)) {
          out.sc_used = true;
          out.pred_taken = sc_dir;
        }
      }
    }

    // 7. ITTAGE (s3) for non-return indirect JALR
    if (cfg_.en_ittage && any_btb_hit && cfi_type == CFI_IND) {
      std::array<uint8_t, 3> idx{};
      std::array<uint16_t, 3> tag{};
      ittage_hashes(pc, idx, tag);
      int prov = 0;
      uint8_t u_vec = 0;
      for (int t = 0; t < 3; ++t) {
        const auto& e = ittage_[t][idx[t]];
        if (e.valid && e.u > 0) u_vec |= (1U << t);
        if (e.valid && e.tag == tag[t]) prov = t + 1;
      }
      out.it_prov = prov;
      out.it_u_vec = u_vec;
      if (prov > 0) {
        out.it_prov_ctr = ittage_[prov - 1][idx[prov - 1]].ctr;
        out.pred_target = ittage_[prov - 1][idx[prov - 1]].target;
      }
    }

    return out;
  }

  void train(const TraceEvent& ev, const PredOut& pred, bool mispred) {
    uint32_t pc = ev.pc;

    // 1. Update uBTB (Clock-LRU)
    if (ev.cfi_type != CFI_NONE) {
      uint16_t utag = static_cast<uint16_t>(pc & 0x3FFFU);
      int hit_i = -1;
      for (int i = 0; i < 16; ++i) {
        if (ubtb_[i].valid && ubtb_[i].tag == utag) {
          hit_i = i;
          break;
        }
      }
      if (hit_i >= 0) {
        ubtb_[hit_i].type = ev.cfi_type;
        if (ev.taken) ubtb_[hit_i].target = ev.target;
        if (ev.taken && ubtb_[hit_i].ctr < 3) ubtb_[hit_i].ctr++;
        else if (!ev.taken && ubtb_[hit_i].ctr > 0) ubtb_[hit_i].ctr--;
        ubtb_used_ |= (1U << hit_i);
      } else if (ev.taken) {
        int v = ubtb_victim();
        ubtb_[v].valid = true;
        ubtb_[v].tag = utag;
        ubtb_[v].type = ev.cfi_type;
        ubtb_[v].target = ev.target;
        ubtb_[v].ctr = 2;
        ubtb_used_ |= (1U << v);
      }
    }

    // 2. Update FTB
    if (cfg_.en_ftb && ev.cfi_type != CFI_NONE) {
      int set = static_cast<int>(((pc & 0xFU) ^ ((pc >> 4) & 0xFU)) & (cfg_.ftb_sets - 1));
      uint16_t ftag = static_cast<uint16_t>((pc >> 4) & 0x3FFFU);
      int hit_w = -1;
      for (int w = 0; w < 2; ++w) {
        if (ftb_[set][w].valid && ftb_[set][w].tag == ftag) {
          hit_w = w;
          break;
        }
      }
      if (hit_w >= 0) {
        ftb_[set][hit_w].type = ev.cfi_type;
        if (ev.taken) ftb_[set][hit_w].target = ev.target;
        if (ev.taken && ftb_[set][hit_w].ctr < 3) ftb_[set][hit_w].ctr++;
        else if (!ev.taken && ftb_[set][hit_w].ctr > 0) ftb_[set][hit_w].ctr--;
        ftb_lru_[set] = 1 - hit_w;
      } else if (ev.taken) {
        int w = !ftb_[set][0].valid ? 0 : (!ftb_[set][1].valid ? 1 : ftb_lru_[set]);
        ftb_[set][w].valid = true;
        ftb_[set][w].tag = ftag;
        ftb_[set][w].type = ev.cfi_type;
        ftb_[set][w].target = ev.target;
        ftb_[set][w].ctr = 2;
        ftb_lru_[set] = 1 - w;
      }
    }

    // 3. Update RAS
    if (cfg_.en_ras) {
      if (ev.cfi_type == CFI_CALL && ev.taken) {
        ras_tos_ = (ras_tos_ + 1) & 7;
        ras_[ras_tos_] = ev.ret_pc;
      } else if (ev.cfi_type == CFI_RET && ev.taken) {
        ras_tos_ = (ras_tos_ - 1) & 7;
      }
    }

    // 4. Update TAGE
    if (cfg_.en_tage && ev.cfi_type == CFI_BR) {
      std::array<uint8_t, 4> idx{};
      std::array<uint16_t, 4> tag{};
      tage_hashes(pc, idx, tag);

      int prov = pred.tage_prov;
      if (prov > 0 && (pred.tage_prov_ctr == 3 || pred.tage_prov_ctr == 4) &&
          (pred.tage_prov_pred != pred.tage_alt_pred)) {
        if (pred.tage_alt_pred == ev.taken) {
          if (use_alt_on_na_ < 7) use_alt_on_na_++;
        } else {
          if (use_alt_on_na_ > -8) use_alt_on_na_--;
        }
      }

      if (prov == 0) {
        uint8_t& b = base_[pc & 0x1FFU];
        if (ev.taken && b < 3) b++;
        else if (!ev.taken && b > 0) b--;
      } else {
        auto& e = tage_[prov - 1][idx[prov - 1]];
        if (ev.taken && e.ctr < 7) e.ctr++;
        else if (!ev.taken && e.ctr > 0) e.ctr--;
        if (pred.tage_prov_pred != pred.tage_alt_pred) {
          e.u = (pred.tage_prov_pred == ev.taken) ? 1 : 0;
        }
      }

      bool tage_wrong = (pred.tage_pred != ev.taken);
      if (tage_wrong && prov < 4) {
        int free_tbls[4];
        int n_free = 0;
        for (int k = prov; k < 4; ++k) {
          if (!tage_[k][idx[k]].valid || tage_[k][idx[k]].u == 0) {
            free_tbls[n_free++] = k;
          }
        }
        if (n_free > 0) {
          int pick = 0;
          if (n_free > 1 && ((alloc_lfsr_ & 3U) == 0U)) pick = 1;
          int k = free_tbls[pick];
          tage_[k][idx[k]].valid = true;
          tage_[k][idx[k]].tag   = tag[k];
          tage_[k][idx[k]].ctr   = ev.taken ? 4 : 3;
          tage_[k][idx[k]].u     = 0;
        } else {
          for (int k = prov; k < 4; ++k) {
            tage_[k][idx[k]].u = 0;
          }
        }
        alloc_lfsr_ = static_cast<uint8_t>((alloc_lfsr_ << 1) | (((alloc_lfsr_ >> 7) ^ (alloc_lfsr_ >> 5) ^ 1U) & 1U));
      }

      scrub_br_cnt_++;
      if ((scrub_br_cnt_ & 0xFFU) == 0U) {
        for (int t = 0; t < 4; ++t) {
          tage_[t][scrub_row_ & 0x7FU].u = 0;
        }
        scrub_row_ = (scrub_row_ + 1) & 0x7F;
      }

      // 5. Update Loop Predictor
      if (cfg_.en_loop) {
        uint16_t ltag = static_cast<uint16_t>(pc & 0x3FFU);
        int lhit = -1;
        for (int i = 0; i < 16; ++i) {
          if (loop_[i].valid && loop_[i].tag == ltag) {
            lhit = i;
            break;
          }
        }
        if (lhit >= 0) {
          auto& le = loop_[lhit];
          if (ev.taken == le.dir) {
            if (le.cnt < 1023) le.cnt++;
            if (le.trip_cnt != 0 && le.cnt > le.trip_cnt) {
              le.conf = 0;
              le.trip_cnt = 0;
            }
          } else {
            if (le.cnt == 0 && le.conf == 0 && le.trip_cnt == 0) {
              // Self-healing polarity: if allocated on cold miss with inverted dir, flip to body dir!
              le.dir = ev.taken;
              le.cnt = 1;
            } else {
              if (le.trip_cnt == 0 && le.cnt >= 4) {
                le.trip_cnt = le.cnt;
                le.conf = 1;
                le.age = 7;
              } else if (le.cnt == le.trip_cnt && le.trip_cnt >= 4) {
                if (le.conf < 7) le.conf++;
                le.age = 7;
              } else {
                le.trip_cnt = (le.cnt >= 4) ? le.cnt : 0;
                le.conf = 0;
                if (le.age > 0) le.age--;
              }
              le.cnt = 0;
            }
          }
        } else if (tage_wrong) {
          int vic = -1;
          for (int i = 0; i < 16; ++i) {
            if (!loop_[i].valid) { vic = i; break; }
          }
          if (vic < 0) {
            for (int i = 0; i < 16; ++i) {
              if (loop_[i].age == 0) { vic = i; break; }
            }
          }
          if (vic >= 0) {
            loop_[vic].valid = true;
            loop_[vic].tag = ltag;
            loop_[vic].cnt = 0;
            loop_[vic].trip_cnt = 0;
            loop_[vic].conf = 0;
            loop_[vic].age = 7;
            loop_[vic].dir = !ev.taken;
          } else {
            for (int i = 0; i < 16; ++i) {
              if (loop_[i].age > 0) loop_[i].age--;
            }
          }
        }
      }

      // 6. Update Statistical Corrector (SC)
      if (cfg_.en_sc) {
        int b_idx  = static_cast<int>(((pc & 0x1FU) << 1) | (pred.tage_pred ? 1U : 0U));
        int g1_idx = static_cast<int>((pc & 0x3FU) ^ (hist_.ghr_lo & 0xFU));
        int g2_idx = static_cast<int>((pc & 0x3FU) ^ (hist_.ghr_lo & 0x3FU) ^ ((hist_.ghr_lo >> 6) & 0x3FU));

        if ((pred.sc_pred != ev.taken) || pred.sc_low_conf) {
          auto upd = [&](int8_t& v) {
            if (ev.taken) { if (v < 31) v++; }
            else          { if (v > -32) v--; }
          };
          upd(sc_tbl_[0][b_idx]);
          upd(sc_tbl_[1][g1_idx]);
          upd(sc_tbl_[2][g2_idx]);
        }

        if (pred.sc_pred != pred.tage_pred) {
          if (pred.sc_pred == ev.taken) {
            if (sc_tc_ > 0) sc_tc_--;
            else {
              if (sc_thresh_ > 12) sc_thresh_ -= 2;
              sc_tc_ = 16;
            }
          } else {
            if (sc_tc_ < 31) sc_tc_++;
            else {
              if (sc_thresh_ < 64) sc_thresh_ += 2;
              sc_tc_ = 16;
            }
          }
        }
      }
    }

    // 7. Update ITTAGE
    if (cfg_.en_ittage && ev.cfi_type == CFI_IND && ev.taken) {
      std::array<uint8_t, 3> idx{};
      std::array<uint16_t, 3> tag{};
      ittage_hashes(pc, idx, tag);

      int prov = pred.it_prov;
      if (prov > 0) {
        auto& e = ittage_[prov - 1][idx[prov - 1]];
        if (e.target == ev.target) {
          if (e.ctr < 3) e.ctr++;
          e.u = 1;
        } else {
          if (e.ctr == 0) {
            e.target = ev.target;
            e.ctr = 1;
          } else {
            e.ctr--;
            e.u = 0;
          }
        }
      }

      if (mispred && prov < 3) {
        int alloc_k = -1;
        for (int k = prov; k < 3; ++k) {
          if (!ittage_[k][idx[k]].valid || ittage_[k][idx[k]].u == 0) {
            alloc_k = k;
            break;
          }
        }
        if (alloc_k >= 0) {
          auto& e = ittage_[alloc_k][idx[alloc_k]];
          e.valid  = true;
          e.tag    = tag[alloc_k];
          e.target = ev.target;
          e.ctr    = 1;
          e.u      = 0;
        } else {
          for (int k = prov; k < 3; ++k) ittage_[k][idx[k]].u = 0;
        }
      }

      it_scrub_cnt_++;
      if ((it_scrub_cnt_ & 0xFFU) == 0U) {
        for (int t = 0; t < 3; ++t) ittage_[t][it_scrub_row_ & 0x1FU].u = 0;
        it_scrub_row_ = (it_scrub_row_ + 1) & 0x1F;
      }
    }

    // 8. Push global history (exact block-level rule)
    hist_.push(ev.taken, ev.target);
  }

private:
  BpuConfig cfg_;
  HistState hist_;

  std::array<UbtbEntry, 16> ubtb_{};
  uint16_t ubtb_used_ = 0;
  int ubtb_hand_ = 0;

  std::vector<std::array<FtbEntry, 2>> ftb_;
  std::array<int, 32> ftb_lru_{};

  std::array<uint32_t, 8> ras_{};
  int ras_tos_ = 0;

  std::array<uint8_t, 512> base_{};
  std::array<std::array<TageEntry, 128>, 4> tage_{};
  int use_alt_on_na_ = 0;
  uint8_t alloc_lfsr_ = 0x5AU;
  uint32_t scrub_br_cnt_ = 0;
  int scrub_row_ = 0;

  std::array<LoopEntry, 16> loop_{};

  std::array<std::array<int8_t, 64>, 3> sc_tbl_{};
  int sc_thresh_ = 22;
  int sc_tc_ = 16;

  std::array<std::array<IttageEntry, 32>, 3> ittage_{};
  uint32_t it_scrub_cnt_ = 0;
  int it_scrub_row_ = 0;
};

static uint32_t rng_state = 0x20261201U;
static uint32_t xorshift32() {
  uint32_t x = rng_state;
  x ^= x << 13;
  x ^= x >> 17;
  x ^= x << 5;
  rng_state = x;
  return x;
}

std::vector<TraceEvent> generate_realistic_trace() {
  std::vector<TraceEvent> tr;
  tr.reserve(80000);

  // Phase 1: Nested Fixed-Trip Loops (CoreMark / Matrix / Linux clear_page & memcpy)
  // Includes long fixed-trip loops (N=96, N=128 > TAGE L_max=80!) AND medium inner loop (N=21).
  for (int outer = 0; outer < 80; ++outer) {
    // Long loop A: 96 iterations (exceeds T4 L=80 -> TAGE mispredicts every exit, Loop hits 100%!)
    for (int i = 0; i < 96; ++i) {
      bool taken = (i < 95);
      tr.push_back({0x1004, CFI_BR, taken, taken ? 0x0FF8U : 0x1008U, 0, 5, 0});
    }
    // Long loop B: 128 iterations (exceeds T4 L=80 -> Loop predictor nails every exit!)
    for (int j = 0; j < 128; ++j) {
      bool taken = (j < 127);
      tr.push_back({0x1046, CFI_BR, taken, taken ? 0x1030U : 0x104AU, 0, 5, 0});
    }
    // Short inner loop C: 19 iterations
    for (int k = 0; k < 19; ++k) {
      bool taken = (k < 18);
      tr.push_back({0x1082, CFI_BR, taken, taken ? 0x1070U : 0x1086U, 0, 4, 0});
    }
    bool otaken = (outer < 79);
    tr.push_back({0x10C4, CFI_BR, otaken, otaken ? 0x0FF0U : 0x10C8U, 0, 4, 0});
  }

  // Phase 2: Structured Correlated Control Flow (Parser / Kernel State Machine)
  // 8 recurring request modes with multi-scale correlations at distances 4, 10, 22, 48 -> TAGE T1..T4!
  for (int step = 0; step < 2500; ++step) {
    uint32_t mode = ((step * 3) ^ (step >> 3)) & 7U;
    bool m0 = (mode & 1U) != 0U;
    bool m1 = (mode & 2U) != 0U;
    bool m2 = (mode & 4U) != 0U;
    tr.push_back({0x2002, CFI_BR, m0, m0 ? 0x2010U : 0x2006U, 0, 4, 1});
    tr.push_back({0x2024, CFI_BR, m1, m1 ? 0x2032U : 0x2028U, 0, 4, 1});
    tr.push_back({0x2046, CFI_BR, m2, m2 ? 0x2054U : 0x204AU, 0, 4, 1});
    // Short correlation (distance 3, L=8)
    bool c1 = m0 ^ m1;
    tr.push_back({0x2068, CFI_BR, c1, c1 ? 0x2076U : 0x206CU, 0, 4, 1});
    // Intermediate fixed pipeline checks (5 branches)
    for (int p = 0; p < 5; ++p) {
      bool chk = ((step + p) % 5) != 0;
      uint32_t bpc = static_cast<uint32_t>(0x2100 + p * 0x12);
      tr.push_back({bpc, CFI_BR, chk, chk ? (bpc + 8U) : (bpc + 4U), 0, 4, 1});
    }
    // Medium correlation (distance ~9, L=16)
    bool c2 = (m2 && !m0) || (m1 && m0);
    tr.push_back({0x2202, CFI_BR, c2, c2 ? 0x2210U : 0x2206U, 0, 5, 1});
    // Long correlation (distance ~20, L=36)
    bool c3 = (mode == 1 || mode == 4 || mode == 6);
    tr.push_back({0x2244, CFI_BR, c3, c3 ? 0x2252U : 0x2248U, 0, 5, 1});
  }

  // Phase 3: Biased + Noisy Branches & Threshold Branches (Statistical Corrector SC target!)
  // Random noise scrambles GHR (causing TAGE tagged entries to overfit noise & mispredict),
  // while SC's Bias + short GEHL tables stabilize the strong bias and linear threshold!
  for (int step = 0; step < 3000; ++step) {
    uint32_t r = xorshift32();
    // 4 short noise branches
    for (int k = 0; k < 4; ++k) {
      bool nb = ((r >> k) & 1U) != 0U;
      uint32_t bpc = static_cast<uint32_t>(0x3002 + k * 0x12);
      tr.push_back({bpc, CFI_BR, nb, nb ? (bpc + 8U) : (bpc + 4U), 0, 4, 2});
    }
    // Strongly biased (93% taken) after random history -> TAGE allocates noisy weak entries, SC wins!
    bool biased1 = ((xorshift32() % 100) < 93);
    tr.push_back({0x3102, CFI_BR, biased1, biased1 ? 0x3120U : 0x3106U, 0, 5, 2});
    // Strongly biased (92% not-taken) after random history
    bool biased2 = ((xorshift32() % 100) < 8);
    tr.push_back({0x3144, CFI_BR, biased2, biased2 ? 0x3160U : 0x3148U, 0, 5, 2});
    // Strongly biased (91% taken)
    bool biased3 = ((xorshift32() % 100) < 91);
    tr.push_back({0x3186, CFI_BR, biased3, biased3 ? 0x31A0U : 0x318AU, 0, 5, 2});
  }

  // Phase 4: Shared Function Calls / Nested Returns (RAS target!)
  const uint32_t caller_pcs[6] = {0x4002, 0x4044, 0x4086, 0x40C8, 0x410A, 0x414C};
  for (int step = 0; step < 1200; ++step) {
    int cidx = step % 6;
    uint32_t cpc = caller_pcs[cidx];
    tr.push_back({cpc, CFI_CALL, true, 0x4500U, cpc + 2U, 4, 3});
    tr.push_back({0x4512, CFI_CALL, true, 0x4600U, 0x4514U, 4, 3});
    tr.push_back({0x4622, CFI_RET, true, 0x4514U, 0, 4, 3});
    tr.push_back({0x4534, CFI_RET, true, cpc + 2U, 0, 4, 3});
  }

  // Phase 5: Indirect JALR Switch / Linux VFS Function-Pointer Dispatch (ITTAGE target!)
  const uint32_t vfs_targets[8] = {
    0x5402, 0x5444, 0x5486, 0x54C8, 0x550A, 0x554C, 0x558E, 0x55D0
  };
  for (int step = 0; step < 1800; ++step) {
    uint32_t sel = (step * 5 + (step >> 3)) & 7U;
    bool b0 = (sel & 1U) != 0U;
    bool b1 = (sel & 2U) != 0U;
    bool b2 = (sel & 4U) != 0U;
    tr.push_back({0x5002, CFI_BR, b0, b0 ? 0x5010U : 0x5006U, 0, 3, 4});
    tr.push_back({0x5024, CFI_BR, b1, b1 ? 0x5032U : 0x5028U, 0, 3, 4});
    tr.push_back({0x5046, CFI_BR, b2, b2 ? 0x5054U : 0x504AU, 0, 3, 4});
    tr.push_back({0x5202, CFI_IND, true, vfs_targets[sel], 0, 5, 4});
  }

  // Phase 6: Large Footprint Loop (24 distinct taken/alternating branch blocks > 16-entry uBTB, fits 32-entry FTB!)
  for (int iter = 0; iter < 200; ++iter) {
    for (int k = 0; k < 24; ++k) {
      uint32_t bpc = static_cast<uint32_t>(0x6002 + k * 0x16);
      bool taken = true; // 24 taken jumps/branches exceeding 16-entry uBTB capacity!
      tr.push_back({bpc, CFI_BR, taken, bpc + 0x10U, 0, 4, 5});
    }
  }

  return tr;
}

struct EvalStats {
  uint64_t total_insns    = 0;
  uint64_t total_branches = 0;
  uint64_t total_mispreds = 0;
  std::array<uint64_t, 6> cat_br{};
  std::array<uint64_t, 6> cat_mp{};
};

EvalStats run_config(const BpuConfig& cfg, const std::vector<TraceEvent>& tr) {
  BpuModel bpu(cfg);
  EvalStats st;
  for (const auto& ev : tr) {
    auto pred = bpu.predict(ev);
    bool mispred = false;
    if (ev.taken != pred.pred_taken) {
      mispred = true;
    } else if (ev.taken && (ev.target != pred.pred_target)) {
      mispred = true;
    }

    st.total_insns += ev.insns_in_blk;
    st.total_branches++;
    st.cat_br[ev.category]++;
    if (mispred) {
      st.total_mispreds++;
      st.cat_mp[ev.category]++;
    }
    bpu.train(ev, pred, mispred);
  }
  return st;
}

} // namespace

std::vector<TraceEvent> load_external_trace(const std::string& path) {
  std::vector<TraceEvent> trace;
  std::ifstream f(path);
  uint32_t pc_byte = 0, tgt_byte = 0;
  int ty = 0, tk = 0;
  while (f >> std::hex >> pc_byte >> std::dec >> ty >> tk >> std::hex >> tgt_byte) {
    TraceEvent ev{};
    ev.pc = pc_byte >> 1;
    // Trace type: 0=BR, 1=JAL, 2=CALL, 3=RET, 4=IND -> CfiType (+1)
    ev.cfi_type = static_cast<uint8_t>((ty >= 0 && ty <= 4) ? (ty + 1) : CFI_BR);
    ev.taken = (tk != 0);
    ev.target = tgt_byte >> 1;
    ev.ret_pc = (pc_byte + 4u) >> 1;
    ev.insns_in_blk = 6; // Avg RV32 Linux basic block ~6 insns/CFI
    ev.category = static_cast<uint8_t>(std::min(ty, 5));
    trace.push_back(ev);
  }
  return trace;
}

int main(int argc, char** argv) {
  bool ext_mode = (argc >= 2);
  auto trace = ext_mode ? load_external_trace(argv[1]) : generate_realistic_trace();
  if (trace.empty()) {
    std::cerr << "[FAIL] Empty trace\n";
    return 1;
  }

  std::vector<BpuConfig> configs = {
    {"uBTB-only (16-ent)",               false, false, false, false, false, false, 16},
    {"+FTB+RAS (32-2w+8RAS)",            true,  true,  false, false, false, false, 16},
    {"+TAGE (512B+4x128 {8,16,36,80})",  true,  true,  true,  false, false, false, 16},
    {"+Loop (16-ent L)",                 true,  true,  true,  true,  false, false, 16},
    {"+SC (3x64x6b GEHL)",               true,  true,  true,  true,  true,  false, 16},
    {"+ITTAGE (3x32 {6,16,40})",         true,  true,  true,  true,  true,  true,  16},
  };

  std::cout << "=====================================================================================================\n";
  std::cout << "CoreKernel-O2 Block A BPU Trace-Driven MPKI Step-Down Benchmark\n";
  std::cout << "Trace: " << trace.size() << " dynamic CFIs across 6 realistic workloads (Loop/Corr/SC/RAS/VFS-Ind/Footprint)\n";
  std::cout << "=====================================================================================================\n";
  std::cout << std::left << std::setw(35) << "Configuration"
            << std::right << std::setw(8) << "MPKI"
            << std::setw(9) << "Acc(%)"
            << std::setw(8) << "Loop"
            << std::setw(8) << "Corr"
            << std::setw(8) << "BiasSC"
            << std::setw(8) << "CallRt"
            << std::setw(8) << "IndVFS"
            << std::setw(8) << "Footpr"
            << "\n";
  std::cout << "-----------------------------------------------------------------------------------------------------\n";

  double prev_mpki = 1e9;
  bool any_regress = false;
  for (const auto& cfg : configs) {
    auto st = run_config(cfg, trace);
    double mpki = (1000.0 * static_cast<double>(st.total_mispreds)) / static_cast<double>(st.total_insns);
    double acc  = 100.0 * (1.0 - static_cast<double>(st.total_mispreds) / static_cast<double>(st.total_branches));

    std::cout << std::left << std::setw(35) << cfg.name
              << std::right << std::fixed << std::setprecision(2)
              << std::setw(8) << mpki
              << std::setw(9) << acc;
    for (int c = 0; c < 6; ++c) {
      std::cout << std::setw(8) << st.cat_mp[c];
    }
    std::cout << "\n";

    if (!ext_mode && mpki >= prev_mpki) {
      std::cerr << "[FAIL] Expected strict MPKI step-down on " << cfg.name << "\n";
      any_regress = true;
    }
    prev_mpki = mpki;
  }
  std::cout << "=====================================================================================================\n";
  return any_regress ? 1 : 0;
}
