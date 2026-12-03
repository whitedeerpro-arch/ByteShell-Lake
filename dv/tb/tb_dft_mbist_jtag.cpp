// SPDX-License-Identifier: MIT
// Self-Checking Verilator C++17 Testbench for CoreKernel-O2 Lightweight DFT:
//   IEEE 1149.1 JTAG TAP (IDCODE / BYPASS / MBIST_CTRL / MBIST_STATUS) +
//   Parallel 8-SRAM Timing-Safe MBIST under -DSIM_OPENRAM_NEGEDGE with
//   asynchronous non-integer TCK / core clk_i ratio.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>

#include "verilated.h"
#include "Vtb_dft_mbist_jtag.h"

static uint64_t g_sim_time = 0;
double sc_time_stamp() { return static_cast<double>(g_sim_time); }

namespace {

constexpr uint8_t  IR_IDCODE       = 0x01;
constexpr uint8_t  IR_MBIST_CTRL   = 0x10;
constexpr uint8_t  IR_MBIST_STATUS = 0x11;
constexpr uint8_t  IR_BYPASS       = 0x1F;
constexpr uint32_t EXP_IDCODE      = 0x0120B511u;

// Asynchronous non-integer clock ratio:
//   core clk_i : half-period = 5 ticks  (period = 10 ticks -> 160.0 MHz reference)
//   jtag_tck_i : half-period = 53 ticks (period = 106 ticks -> ~15.09 MHz async)
constexpr uint64_t CLK_HALF_TICKS = 5;
constexpr uint64_t TCK_HALF_TICKS = 53;

struct MbistStatus {
  bool     done;
  bool     pass;
  bool     busy;
  uint8_t  fail_phase;
  uint16_t fail_addr;
  uint16_t fail_mask;
  uint32_t raw;
};

static MbistStatus decode_status(uint32_t w) {
  MbistStatus s{};
  s.raw        = w;
  s.done       = ((w >> 31) & 1u) != 0u;
  s.pass       = ((w >> 30) & 1u) != 0u;
  s.busy       = ((w >> 29) & 1u) != 0u;
  s.fail_phase = static_cast<uint8_t>((w >> 24) & 0xFu);
  s.fail_addr  = static_cast<uint16_t>((w >> 10) & 0x1FFu);
  s.fail_mask  = static_cast<uint16_t>(w & 0x3FFu);
  return s;
}

class JtagDftHarness {
 public:
  explicit JtagDftHarness(Vtb_dft_mbist_jtag* dut) : dut_(dut) {
    dut_->clk_i            = 0;
    dut_->rst_ni           = 0;
    dut_->jtag_tck_i       = 0;
    dut_->jtag_tms_i       = 1;
    dut_->jtag_tdi_i       = 0;
    dut_->jtag_trst_ni     = 0;
    dut_->inj_ic0_mode_i   = 0;
    dut_->inj_ic0_addr_i   = 0;
    dut_->inj_ic0_mask_i   = 0;
    dut_->inj_dc1_mode_i   = 0;
    dut_->inj_dc1_addr_i   = 0;
    dut_->inj_dc1_mask_i   = 0;
    dut_->inj_tage2_mode_i = 0;
    dut_->inj_tage2_addr_i = 0;
    dut_->inj_tage2_mask_i = 0;
    dut_->inj_ftb0_mode_i  = 0;
    dut_->inj_ftb0_addr_i  = 0;
    dut_->inj_ftb0_mask_i  = 0;
    dut_->eval();
  }

  void clear_faults() {
    dut_->inj_ic0_mode_i   = 0;
    dut_->inj_ic0_addr_i   = 0;
    dut_->inj_ic0_mask_i   = 0;
    dut_->inj_dc1_mode_i   = 0;
    dut_->inj_dc1_addr_i   = 0;
    dut_->inj_dc1_mask_i   = 0;
    dut_->inj_tage2_mode_i = 0;
    dut_->inj_tage2_addr_i = 0;
    dut_->inj_tage2_mask_i = 0;
    dut_->inj_ftb0_mode_i  = 0;
    dut_->inj_ftb0_addr_i  = 0;
    dut_->inj_ftb0_mask_i  = 0;
  }

  // Advance simulation by n ticks, toggling clk_i every CLK_HALF_TICKS.
  // Tracks exact clk_i cycles during which dbg_mbist_busy_o == 1.
  void advance_ticks(uint64_t n) {
    for (uint64_t i = 0; i < n; ++i) {
      ++g_sim_time;
      if ((g_sim_time % CLK_HALF_TICKS) == 0) {
        dut_->clk_i = !dut_->clk_i;
        dut_->eval();
        if (dut_->clk_i) {
          ++clk_cycles_;
          if (dut_->dbg_mbist_busy_o) {
            ++busy_cycles_;
          }
        }
      } else {
        dut_->eval();
      }
    }
  }

  // Execute one full JTAG TCK cycle:
  //   - Drive TMS/TDI before posedge TCK (TCK low)
  //   - Sample TDO right before posedge TCK (launched by TAP on previous negedge TCK)
  //   - Rising edge TCK -> high half-period -> falling edge TCK -> low half-period
  uint8_t jtag_tick(uint8_t tms, uint8_t tdi) {
    dut_->jtag_tms_i = tms & 1u;
    dut_->jtag_tdi_i = tdi & 1u;
    dut_->eval();
    // Half-cycle low setup before posedge TCK
    advance_ticks(TCK_HALF_TICKS / 2);
    // Sample TDO right before rising edge of TCK (IEEE 1149.1 standard)
    uint8_t tdo_sample = dut_->jtag_tdo_o & 1u;
    // Rising edge of TCK
    dut_->jtag_tck_i = 1;
    dut_->eval();
    advance_ticks(TCK_HALF_TICKS);
    // Falling edge of TCK (TAP launches next TDO bit here!)
    dut_->jtag_tck_i = 0;
    dut_->eval();
    advance_ticks(TCK_HALF_TICKS - (TCK_HALF_TICKS / 2));
    return tdo_sample;
  }

  void reset_all() {
    dut_->rst_ni       = 0;
    dut_->jtag_trst_ni = 0;
    dut_->jtag_tck_i   = 0;
    dut_->jtag_tms_i   = 1;
    dut_->jtag_tdi_i   = 0;
    dut_->eval();
    advance_ticks(CLK_HALF_TICKS * 20);
    dut_->rst_ni       = 1;
    dut_->jtag_trst_ni = 1;
    dut_->eval();
    advance_ticks(CLK_HALF_TICKS * 10);
    // Move from Test-Logic-Reset -> Run-Test-Idle
    jtag_tick(0, 0);
  }

  void trst_reset_to_rti() {
    dut_->jtag_trst_ni = 0;
    dut_->eval();
    advance_ticks(TCK_HALF_TICKS * 2);
    dut_->jtag_trst_ni = 1;
    dut_->eval();
    advance_ticks(TCK_HALF_TICKS);
    jtag_tick(0, 0); // TLR -> RTI
  }

  void tms_5x_reset_to_rti() {
    for (int i = 0; i < 5; ++i) {
      jtag_tick(1, 0);
    }
    jtag_tick(0, 0); // TLR -> RTI
  }

  // Shift 5-bit IR starting from RTI and returning to RTI; returns captured IR bits.
  uint8_t write_ir(uint8_t ir5) {
    jtag_tick(1, 0); // RTI -> Select-DR-Scan
    jtag_tick(1, 0); // Select-DR-Scan -> Select-IR-Scan
    jtag_tick(0, 0); // Select-IR-Scan -> Capture-IR
    jtag_tick(0, 0); // Capture-IR -> Shift-IR (TDO launches ir_shift[0] on negedge!)

    uint8_t cap = 0;
    for (int b = 0; b < 5; ++b) {
      uint8_t last = (b == 4) ? 1u : 0u;
      uint8_t tdo  = jtag_tick(last, (ir5 >> b) & 1u);
      cap |= static_cast<uint8_t>(tdo << b);
    }
    // Now in Exit1-IR
    jtag_tick(1, 0); // Exit1-IR -> Update-IR
    jtag_tick(0, 0); // Update-IR -> RTI (ir_q updates on this posedge!)
    return cap;
  }

  // Shift nbits (<= 64) through currently selected DR, from RTI back to RTI.
  uint64_t rw_dr(uint64_t tdi_val, int nbits) {
    jtag_tick(1, 0); // RTI -> Select-DR-Scan
    jtag_tick(0, 0); // Select-DR-Scan -> Capture-DR
    jtag_tick(0, 0); // Capture-DR -> Shift-DR (TDO launches dr_shift[0] on negedge!)

    uint64_t out = 0;
    for (int b = 0; b < nbits; ++b) {
      uint8_t last = (b == (nbits - 1)) ? 1u : 0u;
      uint8_t tdo  = jtag_tick(last, static_cast<uint8_t>((tdi_val >> b) & 1u));
      out |= (static_cast<uint64_t>(tdo) << b);
    }
    // Now in Exit1-DR
    jtag_tick(1, 0); // Exit1-DR -> Update-DR
    jtag_tick(0, 0); // Update-DR -> RTI (DR update executes on this posedge!)
    return out;
  }

  void write_mbist_ctrl(uint8_t val4) {
    write_ir(IR_MBIST_CTRL);
    (void)rw_dr(val4 & 0xFu, 4);
  }

  MbistStatus read_mbist_status() {
    write_ir(IR_MBIST_STATUS);
    uint32_t w = static_cast<uint32_t>(rw_dr(0, 32));
    return decode_status(w);
  }

  // Poll MBIST_STATUS after already selecting IR_MBIST_STATUS
  MbistStatus run_mbist_and_poll(uint64_t& out_busy_cycles, bool& saw_busy) {
    busy_cycles_ = 0;
    saw_busy     = false;
    write_mbist_ctrl(0x1); // start pulse, hold=0, clear=0
    write_ir(IR_MBIST_STATUS);

    MbistStatus st{};
    for (int poll = 0; poll < 5000; ++poll) {
      uint32_t w = static_cast<uint32_t>(rw_dr(0, 32));
      st = decode_status(w);
      if (st.busy) saw_busy = true;
      if (st.done) break;
    }
    out_busy_cycles = busy_cycles_;
    return st;
  }

  uint64_t clk_cycles() const { return clk_cycles_; }

 private:
  Vtb_dft_mbist_jtag* dut_;
  uint64_t clk_cycles_  = 0;
  uint64_t busy_cycles_ = 0;
};

static void check(bool cond, const char* msg) {
  if (!cond) {
    std::fprintf(stderr, "[FAIL] %s\n", msg);
    std::exit(1);
  }
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vtb_dft_mbist_jtag();
  JtagDftHarness h(dut);

  std::printf("=== CoreKernel-O2 Lightweight DFT (IEEE 1149.1 JTAG TAP + 10-SRAM MBIST) Testbench ===\n");
  h.reset_all();

  // --------------------------------------------------------------------------
  // Test 1: JTAG TRST_N & 5xTMS=1 Reset -> IDCODE == 32'h0120_B511
  // --------------------------------------------------------------------------
  {
    // After TRST_N reset, IR defaults to IDCODE (5'h01) per IEEE 1149.1
    uint32_t id_trst = static_cast<uint32_t>(h.rw_dr(0, 32));
    std::printf("[Test 1A] Post-TRST_N default IDCODE = 0x%08X (exp 0x%08X)\n", id_trst, EXP_IDCODE);
    check(id_trst == EXP_IDCODE, "Post-TRST_N default IDCODE mismatch");

    // Load BYPASS IR, verify Capture-IR LSBs == 2'b01, then force 5xTMS=1 reset
    uint8_t cap_ir = h.write_ir(IR_BYPASS);
    check((cap_ir & 0x3u) == 0x1u, "IEEE 1149.1 Capture-IR LSBs must be 2'b01");

    h.tms_5x_reset_to_rti();
    uint32_t id_tms5 = static_cast<uint32_t>(h.rw_dr(0, 32));
    std::printf("[Test 1B] Post-5xTMS=1 default IDCODE = 0x%08X (exp 0x%08X)\n", id_tms5, EXP_IDCODE);
    check(id_tms5 == EXP_IDCODE, "Post-5xTMS=1 default IDCODE mismatch");

    // Explicitly select IR_IDCODE and verify
    h.write_ir(IR_IDCODE);
    uint32_t id_exp = static_cast<uint32_t>(h.rw_dr(0, 32));
    check(id_exp == EXP_IDCODE, "Explicit IR_IDCODE readback mismatch");
    std::printf("[PASS] Test 1: JTAG TRST_N + 5xTMS=1 reset & IDCODE verified\n");
  }

  // --------------------------------------------------------------------------
  // Test 2: JTAG BYPASS 1-Bit Shift Integrity
  // --------------------------------------------------------------------------
  {
    h.write_ir(IR_BYPASS);
    const uint64_t pat = 0x00000000A5C35A96ULL;
    // Shift 33 bits: bit 0 out must be 0 (captured 0), bits 32:1 must equal pat[31:0]
    uint64_t out = h.rw_dr(pat, 33);
    uint64_t exp = (pat << 1) & ((1ULL << 33) - 1ULL);
    std::printf("[Test 2 ] BYPASS 33b shift: in=0x%08llX out=0x%09llX (exp=0x%09llX)\n",
                static_cast<unsigned long long>(pat),
                static_cast<unsigned long long>(out),
                static_cast<unsigned long long>(exp));
    check(out == exp, "JTAG BYPASS 1-bit shift integrity failed");
    std::printf("[PASS] Test 2: JTAG BYPASS 1-bit shift integrity verified\n");
  }

  // --------------------------------------------------------------------------
  // Test 3: Clean 8-SRAM Parallel MBIST Trigger & Status Poll via JTAG
  // --------------------------------------------------------------------------
  {
    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    double dur_us_160 = static_cast<double>(busy_cyc) / 160.0;
    std::printf("[Test 3 ] Clean 10-SRAM MBIST: raw=0x%08X done=%d pass=%d busy=%d fail_mask=0x%03X "
                "fail_addr=0x%03X fail_phase=%u | exact_busy_cycles=%llu (%.2f us @ 160 MHz)\n",
                st.raw, st.done, st.pass, st.busy, st.fail_mask, st.fail_addr, st.fail_phase,
                static_cast<unsigned long long>(busy_cyc), dur_us_160);
    check(saw_busy, "MBIST busy was never observed during poll");
    check(st.done && st.pass && !st.busy, "Clean MBIST did not complete with done=1, pass=1, busy=0");
    check(st.fail_mask == 0x00, "Clean MBIST had nonzero fail_mask");
    check(st.fail_addr == 0x000, "Clean MBIST had nonzero fail_addr");
    check(st.fail_phase == 0, "Clean MBIST had nonzero fail_phase");

    // Verify MBIST_CTRL hold-in-mbist ([1]) and clear status ([2])
    h.write_mbist_ctrl(0x6); // clear=1, hold=1
    h.advance_ticks(CLK_HALF_TICKS * 30);
    check(dut->dbg_mbist_en_o == 1, "MBIST_CTRL[1] hold-in-mbist did not assert mbist_en");
    MbistStatus st_clr = h.read_mbist_status();
    check(!st_clr.done && !st_clr.pass && !st_clr.busy, "MBIST_CTRL[2] clear did not clear status");
    h.write_mbist_ctrl(0x0); // release hold
    h.advance_ticks(CLK_HALF_TICKS * 30);
    check(dut->dbg_mbist_en_o == 0, "Releasing MBIST_CTRL[1] did not deassert mbist_en");
    std::printf("[PASS] Test 3: Clean 10-SRAM MBIST PASS + hold/clear controls verified\n");
  }

  // --------------------------------------------------------------------------
  // Test 4A: Deliberate Fault Injection on 2KB Macro (D$ Way 1 = Macro 3)
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    dut->inj_dc1_mode_i = 1;        // P0+P1 bitcell XOR fault
    dut->inj_dc1_addr_i = 0x15A;    // Upper half of 2KB macro (addr >= 256!)
    dut->inj_dc1_mask_i = 0x00010000u;

    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    std::printf("[Test 4A] D$ Way 1 (2KB, bit 3) fault @ 0x15A: raw=0x%08X done=%d pass=%d "
                "fail_mask=0x%02X fail_addr=0x%03X fail_phase=%u\n",
                st.raw, st.done, st.pass, st.fail_mask, st.fail_addr, st.fail_phase);
    check(st.done && !st.pass && !st.busy, "Test 4A expected done=1, pass=0");
    check(st.fail_mask == 0x08, "Test 4A expected fail_mask == 0x08 (Macro 3: D$ Way 1)");
    check(st.fail_addr == 0x15A, "Test 4A expected fail_addr == 0x15A");
    check(st.fail_phase == 2, "Test 4A expected fail_phase == 2 (March C- R0W1_UP)");
    std::printf("[PASS] Test 4A: 2KB D$ Way 1 fault injection accurately localized\n");
  }

  // --------------------------------------------------------------------------
  // Test 4B: Deliberate Fault Injection on 1KB Macro (TAGE Table 2 = Macro 6)
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    dut->inj_tage2_mode_i = 1;      // P0+P1 bitcell XOR fault
    dut->inj_tage2_addr_i = 0x7C;   // 1KB macro address (0..255)
    dut->inj_tage2_mask_i = 0x80000000u;

    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    std::printf("[Test 4B] TAGE T3 (1KB, bit 6) fault @ 0x07C: raw=0x%08X done=%d pass=%d "
                "fail_mask=0x%02X fail_addr=0x%03X fail_phase=%u\n",
                st.raw, st.done, st.pass, st.fail_mask, st.fail_addr, st.fail_phase);
    check(st.done && !st.pass && !st.busy, "Test 4B expected done=1, pass=0");
    check(st.fail_mask == 0x40, "Test 4B expected fail_mask == 0x40 (Macro 6: TAGE Table 2)");
    check(st.fail_addr == 0x07C, "Test 4B expected fail_addr == 0x07C");
    check(st.fail_phase == 2, "Test 4B expected fail_phase == 2 (March C- R0W1_UP)");
    std::printf("[PASS] Test 4B: 1KB TAGE Table 2 fault injection accurately localized\n");
  }

  // --------------------------------------------------------------------------
  // Test 4C: Simultaneous Dual-Macro Fault (2KB D$ Way 1 + 1KB TAGE Table 2)
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    dut->inj_dc1_mode_i   = 1;
    dut->inj_dc1_addr_i   = 0x1AB;
    dut->inj_dc1_mask_i   = 0x00000004u;
    dut->inj_tage2_mode_i = 1;
    dut->inj_tage2_addr_i = 0x33;
    dut->inj_tage2_mask_i = 0x00000080u;

    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    std::printf("[Test 4C] Simultaneous D$1@0x1AB + TAGE2@0x033: raw=0x%08X done=%d pass=%d "
                "fail_mask=0x%02X fail_addr=0x%03X fail_phase=%u\n",
                st.raw, st.done, st.pass, st.fail_mask, st.fail_addr, st.fail_phase);
    check(st.done && !st.pass, "Test 4C expected done=1, pass=0");
    check(st.fail_mask == 0x48, "Test 4C expected fail_mask == 0x48 (Macros 3 and 6)");
    check(st.fail_addr == 0x033, "Test 4C expected first failing addr == 0x033");
    std::printf("[PASS] Test 4C: Multi-macro simultaneous fault mask & first-addr verified\n");
  }

  // --------------------------------------------------------------------------
  // Test 4D: Deliberate Fault Injection on NEW 2KB SRAM-FTB HI (Macro 8 = bit 8)
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    dut->inj_ftb0_mode_i = 1;       // P0+P1 bitcell XOR fault
    dut->inj_ftb0_addr_i = 0x1D5;   // Upper half of 2KB SRAM-FTB macro (addr >= 256!)
    dut->inj_ftb0_mask_i = 0x04000000u;

    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    std::printf("[Test 4D] SRAM-FTB HI (2KB, bit 8) fault @ 0x1D5: raw=0x%08X done=%d pass=%d "
                "fail_mask=0x%03X fail_addr=0x%03X fail_phase=%u\n",
                st.raw, st.done, st.pass, st.fail_mask, st.fail_addr, st.fail_phase);
    check(st.done && !st.pass && !st.busy, "Test 4D expected done=1, pass=0");
    check(st.fail_mask == 0x100, "Test 4D expected fail_mask == 0x100 (Macro 8: SRAM-FTB HI)");
    check(st.fail_addr == 0x1D5, "Test 4D expected fail_addr == 0x1D5");
    check(st.fail_phase == 2, "Test 4D expected fail_phase == 2 (March C- R0W1_UP)");
    std::printf("[PASS] Test 4D: 2KB SRAM-FTB HI fault injection accurately localized\n");
  }

  // --------------------------------------------------------------------------
  // Test 5A: Byte-Write Mask (wmask0) Leak Fault on I$ Way 0 (Macro 0)
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    dut->inj_ic0_mode_i = 3;      // wmask[1] stuck-1 leak during wmask==4'b0001
    dut->inj_ic0_addr_i = 0x105;
    dut->inj_ic0_mask_i = 0;

    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    std::printf("[Test 5A] I$ Way 0 wmask0 leak @ 0x105: raw=0x%08X done=%d pass=%d "
                "fail_mask=0x%02X fail_addr=0x%03X fail_phase=%u\n",
                st.raw, st.done, st.pass, st.fail_mask, st.fail_addr, st.fail_phase);
    check(st.done && !st.pass, "Test 5A expected done=1, pass=0");
    check(st.fail_mask == 0x01, "Test 5A expected fail_mask == 0x01 (Macro 0: I$ Way 0)");
    check(st.fail_addr == 0x105, "Test 5A expected fail_addr == 0x105");
    check(st.fail_phase == 7, "Test 5A expected fail_phase == 7 (Byte-Write Mask phase)");
    std::printf("[PASS] Test 5A: Byte-write mask (wmask0) fault detection verified\n");
  }

  // --------------------------------------------------------------------------
  // Test 5B: Port-1-Only Read Disturb on D$ Way 1 (Macro 3)
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    dut->inj_dc1_mode_i = 2;      // Port-1-only read disturb
    dut->inj_dc1_addr_i = 0x1F2;
    dut->inj_dc1_mask_i = 0x00000100u;

    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    std::printf("[Test 5B] D$ Way 1 Port-1-only disturb @ 0x1F2: raw=0x%08X done=%d pass=%d "
                "fail_mask=0x%02X fail_addr=0x%03X fail_phase=%u\n",
                st.raw, st.done, st.pass, st.fail_mask, st.fail_addr, st.fail_phase);
    check(st.done && !st.pass, "Test 5B expected done=1, pass=0");
    check(st.fail_mask == 0x08, "Test 5B expected fail_mask == 0x08 (Macro 3: D$ Way 1)");
    check(st.fail_addr == 0x1F2, "Test 5B expected fail_addr == 0x1F2");
    check(st.fail_phase == 7, "Test 5B expected fail_phase == 7 (first Port-1 readback)");
    std::printf("[PASS] Test 5B: Port-1 read disturb detection verified\n");
  }

  // --------------------------------------------------------------------------
  // Test 6: Fault Removal & Clean Re-Run Recovery Proof
  // --------------------------------------------------------------------------
  {
    h.clear_faults();
    uint64_t busy_cyc = 0;
    bool saw_busy = false;
    MbistStatus st = h.run_mbist_and_poll(busy_cyc, saw_busy);
    check(st.done && st.pass && !st.busy && st.fail_mask == 0x00 && st.fail_addr == 0x000,
          "Test 6 recovery run failed");
    std::printf("[PASS] Test 6: Clean re-run recovery verified (total sim clk cycles=%llu)\n",
                static_cast<unsigned long long>(h.clk_cycles()));
  }

  std::printf("=== ALL DFT (JTAG TAP + 10-SRAM TIMING-SAFE MBIST) TESTS PASSED ===\n");
  delete dut;
  return 0;
}
