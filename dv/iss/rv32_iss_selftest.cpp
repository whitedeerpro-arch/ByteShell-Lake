// SPDX-License-Identifier: MIT
// Self-test for CoreKernel-O2 Lockstep Golden ISS (RV32IMAC + M/S/U + Sv32 + Traps)

#include <cassert>
#include <cstdio>
#include "rv32_iss.hpp"

using namespace corekernel;

int main(int argc, char** argv) {
  if (argc < 2) {
    std::fprintf(stderr, "Usage: %s <test.elf>\n", argv[0]);
    return 2;
  }
  Rv32Iss iss(4u * 1024u * 1024u);
  uint32_t entry = 0;
  if (!iss.load_elf(argv[1], entry)) {
    std::fprintf(stderr, "Failed to load ELF: %s\n", argv[1]);
    return 1;
  }
  iss.reset(entry);

  iss.mmio.read = [&](uint32_t addr, uint8_t size, uint32_t& rdata) -> bool {
    (void)size;
    if (addr >= SOC_CLINT_BASE && addr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
      uint32_t off = addr - SOC_CLINT_BASE;
      if (off == 0x0000) rdata = iss.msip & 1u;
      else if (off == 0x4000) rdata = uint32_t(iss.mtimecmp);
      else if (off == 0x4004) rdata = uint32_t(iss.mtimecmp >> 32);
      else if (off == 0xBFF8) rdata = uint32_t(iss.mtime);
      else if (off == 0xBFFC) rdata = uint32_t(iss.mtime >> 32);
      else rdata = 0;
      return true;
    }
    if (addr >= SOC_SYSCON_BASE && addr < SOC_SYSCON_BASE + SOC_SYSCON_SIZE) { rdata = 0; return true; }
    return false;
  };
  iss.mmio.write = [&](uint32_t addr, uint8_t size, uint32_t wdata) -> bool {
    (void)size;
    if (addr >= SOC_CLINT_BASE && addr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
      uint32_t off = addr - SOC_CLINT_BASE;
      if (off == 0x0000) iss.msip = wdata & 1u;
      else if (off == 0x4000) iss.mtimecmp = (iss.mtimecmp & 0xFFFFFFFF00000000ULL) | wdata;
      else if (off == 0x4004) iss.mtimecmp = (iss.mtimecmp & 0x00000000FFFFFFFFULL) | (uint64_t(wdata) << 32);
      return true;
    }
    if (addr == SOC_SYSCON_BASE) {
      iss.halted = true;
      iss.exit_code = (wdata == 0x5555u) ? 0u : (wdata == 0x3333u ? 1u : wdata);
      return true;
    }
    return false;
  };

  for (int i = 0; i < 100000 && !iss.halted; ++i) {
    iss.mtime++;
    iss.step(true);
  }
  if (!iss.halted || iss.exit_code != 0) {
    std::fprintf(stderr, "[FAIL] ISS halted=%d exit_code=%u pc=0x%08x a0=0x%08x\n",
                 iss.halted, iss.exit_code, iss.pc, iss.x[10]);
    return 1;
  }
  std::printf("[PASS] Golden ISS passed %s (retired=%llu, a0=%u)\n",
              argv[1], static_cast<unsigned long long>(iss.minstret), iss.x[10]);
  return 0;
}
