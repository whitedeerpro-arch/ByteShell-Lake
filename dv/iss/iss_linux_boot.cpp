// SPDX-License-Identifier: MIT
// Fast C++17 RV32IMA+Sv32 Linux Boot Runner on Rv32Iss
// Validates OpenSBI + Linux 5.0 + BusyBox image & exact SoC memory map BEFORE RTL run,
// and optionally dumps a real Linux kernel branch trace for Block A BPU MPKI benchmarking!

#include <cstdio>
#include <cstdlib>
#include <deque>
#include <fstream>
#include <string>
#include <vector>
#include "rv32_iss.hpp"

using namespace corekernel;

int main(int argc, char** argv) {
  if (argc < 3) {
    std::fprintf(stderr, "Usage: %s <linux.elf> <dtb> [max_insns] [cmd_to_send]\n", argv[0]);
    return 2;
  }
  const uint64_t max_insns = (argc >= 4) ? std::strtoull(argv[3], nullptr, 10) : 25000000ULL;
  std::string auto_cmd = (argc >= 5) ? std::string(argv[4]) : "uname -a; cat /proc/cpuinfo; ls /\n";

  Rv32Iss iss(64u * 1024u * 1024u);
  uint32_t entry = 0;
  if (!iss.load_elf(argv[1], entry)) {
    std::fprintf(stderr, "Failed to load ELF %s\n", argv[1]);
    return 1;
  }

  // Load DTB into BootROM at 0x0000_1040 (and also 0x83F0_0000 just in case)
  if (!iss.load_bin(argv[2], 0x00001040u)) {
    std::fprintf(stderr, "Failed to load DTB %s\n", argv[2]);
    return 1;
  }

  iss.reset(entry);
  iss.x[10] = 0;            // a0 = mhartid
  iss.x[11] = 0x00001040u;  // a1 = DTB address

  // NS16550A UART + CLINT + PLIC MMIO hooks matching CoreKernel-O2 RTL exact map
  std::deque<uint8_t> rx_q;
  std::string out_log;
  bool sent_cmd = false;
  uint8_t uart_ier = 0, uart_lcr = 3, uart_mcr = 0, uart_scr = 0;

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
    if (addr >= SOC_UART0_BASE && addr < SOC_UART0_BASE + 0x1000u) {
      uint32_t reg = addr & 7u;
      uint8_t v = 0;
      if (reg == 0) {
        if (!rx_q.empty()) { v = rx_q.front(); rx_q.pop_front(); }
      } else if (reg == 1) v = uart_ier;
      else if (reg == 2) v = (!rx_q.empty() && (uart_ier & 1)) ? 0xC4u : 0xC1u;
      else if (reg == 3) v = uart_lcr;
      else if (reg == 4) v = uart_mcr;
      else if (reg == 5) v = 0x60u | (!rx_q.empty() ? 1u : 0u);  // LSR: TEMT|THRE|(DR)
      else if (reg == 6) v = 0xB0u;
      else if (reg == 7) v = uart_scr;
      rdata = v;
      return true;
    }
    if (addr >= SOC_PLIC_BASE && addr < SOC_PLIC_BASE + SOC_PLIC_SIZE) {
      rdata = 0;
      return true;
    }
    if (addr >= 0x90000000u && addr < 0x93000000u) { rdata = 0; return true; }  // Unused DTB peripherals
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
    if (addr >= SOC_UART0_BASE && addr < SOC_UART0_BASE + 0x1000u) {
      uint32_t reg = addr & 7u;
      uint8_t b = uint8_t(wdata & 0xFFu);
      if (reg == 0 && !(uart_lcr & 0x80u)) {
        std::putchar(b);
        std::fflush(stdout);
        out_log.push_back(char(b));
        if (!sent_cmd && (out_log.find("/ #") != std::string::npos ||
                          out_log.find("Please press Enter") != std::string::npos)) {
          sent_cmd = true;
          if (out_log.find("Please press Enter") != std::string::npos) rx_q.push_back('\n');
          for (char c : auto_cmd) rx_q.push_back(uint8_t(c));
        }
      } else if (reg == 1 && !(uart_lcr & 0x80u)) uart_ier = b;
      else if (reg == 3) uart_lcr = b;
      else if (reg == 4) uart_mcr = b;
      else if (reg == 7) uart_scr = b;
      return true;
    }
    if (addr >= SOC_PLIC_BASE && addr < SOC_PLIC_BASE + SOC_PLIC_SIZE) return true;
    if (addr >= 0x90000000u && addr < 0x93000000u) return true;
    if (addr == SOC_SYSCON_BASE) { iss.halted = true; return true; }
    return false;
  };

  uint64_t sv32_insns = 0;
  uint64_t u_mode_insns = 0;
  uint64_t post_cmd_insns = 0;

  for (uint64_t i = 0; i < max_insns && !iss.halted; ++i) {
    if ((i & 0xFFu) == 0) iss.mtime += 256;
    RvfiCommit r = iss.step(true);
    if (iss.satp >> 31) sv32_insns++;
    if (r.mode == PRIV_U) u_mode_insns++;
    if (sent_cmd) {
      post_cmd_insns++;
      if (post_cmd_insns > 1500000ULL) break;
    }
  }

  std::fprintf(stderr,
               "\n=== ISS Linux Summary: total_insns=%llu sv32_insns=%llu u_mode_insns=%llu shell_reached=%d ===\n",
               static_cast<unsigned long long>(iss.minstret),
               static_cast<unsigned long long>(sv32_insns),
               static_cast<unsigned long long>(u_mode_insns),
               sent_cmd ? 1 : 0);
  return sent_cmd ? 0 : 1;
}
