// SPDX-License-Identifier: MIT
// CoreKernel-O2 Full-Chip Verilator C++17 Harness:
//   - 64 MiB 64-bit Burst Main RAM Model (0x8000_0000 .. 0x83FF_FFFF)
//   - Optional Lockstep RVFI Diff-Test against Golden Rv32Iss (--difftest)
//   - Full-Speed OpenSBI + Linux 5.0 + BusyBox Interactive Console (--linux)
//   - Structured JSON Metrics Export (--stats-json <path>) for BPU & TLB Ablations

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#include "verilated.h"
#include "Vsoc_sim_wrap.h"
#include "rv32_iss.hpp"

static uint64_t g_sim_time = 0;
double sc_time_stamp() { return static_cast<double>(g_sim_time); }

using namespace corekernel;

struct SimConfig {
  std::string elf_path;
  std::string dtb_path;
  std::string stats_json;
  std::string console_log;
  std::string auto_cmd = "uname -a; cat /proc/cpuinfo\n";
  bool        difftest = false;
  bool        linux_mode = false;
  bool        bootrom_reset = false;
  bool        verbose_uart = true;
  uint64_t    max_cycles = 2000000ULL;
  uint64_t    max_insns = 0ULL;       // 0 = unlimited
  uint32_t    ram_latency = 1u;       // First-beat read latency in cycles (>= 1)
  uint32_t    ram_size_mb = 64u;
};

struct RtlRvfi {
  bool     valid;
  uint64_t order;
  uint32_t insn;
  bool     trap;
  bool     intr;
  uint8_t  mode;
  uint8_t  rd_addr;
  uint32_t rd_wdata;
  uint32_t pc_rdata;
  uint32_t pc_wdata;
  uint32_t mem_addr;
  uint8_t  mem_rmask;
  uint8_t  mem_wmask;
  uint32_t mem_rdata;
  uint32_t mem_wdata;
};

// Minimal ELF32 loader into raw byte vector at SOC_RAM_BASE
static bool load_elf_to_ram(const std::string& path, std::vector<uint8_t>& ram, uint32_t& out_entry) {
  std::ifstream f(path, std::ios::binary | std::ios::ate);
  if (!f) return false;
  size_t sz = static_cast<size_t>(f.tellg());
  if (sz < 52) return false;
  std::vector<uint8_t> buf(sz);
  f.seekg(0);
  f.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(sz));
  if (buf[0] != 0x7F || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F') return false;
  auto rd16 = [&](size_t off) -> uint16_t { return uint16_t(buf[off]) | (uint16_t(buf[off + 1]) << 8); };
  auto rd32 = [&](size_t off) -> uint32_t {
    return uint32_t(buf[off]) | (uint32_t(buf[off + 1]) << 8) |
           (uint32_t(buf[off + 2]) << 16) | (uint32_t(buf[off + 3]) << 24);
  };
  out_entry = rd32(24);
  uint32_t phoff = rd32(28);
  uint16_t phentsize = rd16(42);
  uint16_t phnum = rd16(44);
  for (uint16_t i = 0; i < phnum; ++i) {
    size_t off = phoff + size_t(i) * phentsize;
    if (off + 32 > sz) return false;
    uint32_t p_type   = rd32(off + 0);
    uint32_t p_offset = rd32(off + 4);
    uint32_t p_paddr  = rd32(off + 12);
    uint32_t p_filesz = rd32(off + 16);
    uint32_t p_memsz  = rd32(off + 20);
    if (p_type != 1 || p_memsz == 0) continue;
    if (p_offset + p_filesz > sz) return false;
    if (p_paddr < SOC_RAM_BASE || (uint64_t(p_paddr - SOC_RAM_BASE) + p_memsz) > ram.size()) return false;
    uint8_t* dst = ram.data() + (p_paddr - SOC_RAM_BASE);
    std::memcpy(dst, buf.data() + p_offset, p_filesz);
    if (p_memsz > p_filesz) std::memset(dst + p_filesz, 0, p_memsz - p_filesz);
  }
  return true;
}

static uint64_t read_u64_le(const std::vector<uint8_t>& ram, uint32_t paddr) {
  if (paddr < SOC_RAM_BASE) return 0ULL;
  uint64_t off = (uint64_t(paddr) - SOC_RAM_BASE) & ~7ULL;
  if (off + 8ULL > ram.size()) return 0ULL;
  uint64_t v = 0;
  std::memcpy(&v, ram.data() + off, 8);
  return v;
}

static void write_u64_strobed(std::vector<uint8_t>& ram, uint32_t paddr, uint64_t wdata, uint8_t wstrb) {
  if (paddr < SOC_RAM_BASE) return;
  uint64_t off = (uint64_t(paddr) - SOC_RAM_BASE) & ~7ULL;
  if (off + 8ULL > ram.size()) return;
  for (int b = 0; b < 8; ++b) {
    if (wstrb & (1u << b)) {
      ram[off + b] = uint8_t((wdata >> (8 * b)) & 0xFFu);
    }
  }
}

static bool parse_args(int argc, char** argv, SimConfig& cfg) {
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    if (a == "--elf" && i + 1 < argc) cfg.elf_path = argv[++i];
    else if (a == "--dtb" && i + 1 < argc) cfg.dtb_path = argv[++i];
    else if (a == "--stats-json" && i + 1 < argc) cfg.stats_json = argv[++i];
    else if (a == "--console-log" && i + 1 < argc) cfg.console_log = argv[++i];
    else if (a == "--cmd" && i + 1 < argc) cfg.auto_cmd = argv[++i];
    else if (a == "--difftest") cfg.difftest = true;
    else if (a == "--linux") cfg.linux_mode = true;
    else if (a == "--bootrom-reset") cfg.bootrom_reset = true;
    else if (a == "--quiet") cfg.verbose_uart = false;
    else if (a == "--max-cycles" && i + 1 < argc) cfg.max_cycles = std::strtoull(argv[++i], nullptr, 10);
    else if (a == "--max-insns" && i + 1 < argc) cfg.max_insns = std::strtoull(argv[++i], nullptr, 10);
    else if (a == "--ram-lat" && i + 1 < argc) cfg.ram_latency = std::max(1u, uint32_t(std::strtoul(argv[++i], nullptr, 10)));
    else if (a[0] != '-' && cfg.elf_path.empty()) cfg.elf_path = a;
    else {
      std::fprintf(stderr, "Unknown arg: %s\n", a.c_str());
      return false;
    }
  }
  return !cfg.elf_path.empty();
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  SimConfig cfg;
  if (!parse_args(argc, argv, cfg)) {
    std::fprintf(stderr,
        "Usage: %s --elf <prog.elf> [--dtb <fdt.dtb>] [--difftest] [--linux] [--bootrom-reset]\n"
        "          [--max-cycles N] [--max-insns N] [--ram-lat N] [--stats-json out.json]\n"
        "          [--console-log out.log] [--cmd 'uname -a\\n'] [--quiet]\n",
        argv[0]);
    return 2;
  }

  std::vector<uint8_t> ram(size_t(cfg.ram_size_mb) * 1024u * 1024u, 0);
  uint32_t entry = 0;
  if (!load_elf_to_ram(cfg.elf_path, ram, entry)) {
    std::fprintf(stderr, "[ERROR] Failed to load ELF: %s\n", cfg.elf_path.c_str());
    return 1;
  }

  // Optional Lockstep Golden Reference ISS
  std::unique_ptr<Rv32Iss> iss;
  uint8_t iss_uart_ier = 0, iss_uart_lcr = 3, iss_uart_mcr = 0, iss_uart_scr = 0;
  if (cfg.difftest) {
    iss = std::make_unique<Rv32Iss>(ram.size());
    uint32_t iss_entry = 0;
    if (!iss->load_elf(cfg.elf_path, iss_entry)) {
      std::fprintf(stderr, "[ERROR] ISS failed to load ELF: %s\n", cfg.elf_path.c_str());
      return 1;
    }
    if (!cfg.dtb_path.empty()) {
      iss->load_bin(cfg.dtb_path, 0x00001040u);
    }
    // Mirror BootROM stub at 0x1000..0x1013 into ISS ROM if booting from 0x1000
    const uint32_t stub[5] = {0xF1402573u, 0x00000597u, 0x03C58593u, 0x800002B7u, 0x00028067u};
    for (int i = 0; i < 5; ++i) {
      std::memcpy(iss->rom.data() + i * 4, &stub[i], 4);
    }
    iss->reset(cfg.bootrom_reset ? 0x00001000u : entry);

    iss->mmio.read = [&](uint32_t addr, uint8_t size, uint32_t& rdata) -> bool {
      (void)size;
      if (addr >= SOC_CLINT_BASE && addr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
        uint32_t off = addr - SOC_CLINT_BASE;
        if (off == 0x0000) rdata = iss->msip & 1u;
        else if (off == 0x4000) rdata = uint32_t(iss->mtimecmp);
        else if (off == 0x4004) rdata = uint32_t(iss->mtimecmp >> 32);
        else if (off == 0xBFF8) rdata = uint32_t(iss->mtime);
        else if (off == 0xBFFC) rdata = uint32_t(iss->mtime >> 32);
        else rdata = 0;
        return true;
      }
      if (addr >= SOC_UART0_BASE && addr < SOC_UART0_BASE + 0x1000u) {
        uint32_t reg = addr & 7u;
        uint8_t v = 0;
        if (reg == 1) v = iss_uart_ier;
        else if (reg == 2) v = 0xC1u;
        else if (reg == 3) v = iss_uart_lcr;
        else if (reg == 4) v = iss_uart_mcr;
        else if (reg == 5) v = 0x60u;
        else if (reg == 6) v = 0xB0u;
        else if (reg == 7) v = iss_uart_scr;
        rdata = v;
        return true;
      }
      if (addr >= SOC_PLIC_BASE && addr < SOC_PLIC_BASE + SOC_PLIC_SIZE) { rdata = 0; return true; }
      if (addr >= SOC_SYSCON_BASE && addr < SOC_SYSCON_BASE + SOC_SYSCON_SIZE) { rdata = 0; return true; }
      return false;
    };
    iss->mmio.write = [&](uint32_t addr, uint8_t size, uint32_t wdata) -> bool {
      (void)size;
      if (addr >= SOC_CLINT_BASE && addr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
        uint32_t off = addr - SOC_CLINT_BASE;
        if (off == 0x0000) iss->msip = wdata & 1u;
        else if (off == 0x4000) iss->mtimecmp = (iss->mtimecmp & 0xFFFFFFFF00000000ULL) | wdata;
        else if (off == 0x4004) iss->mtimecmp = (iss->mtimecmp & 0x00000000FFFFFFFFULL) | (uint64_t(wdata) << 32);
        return true;
      }
      if (addr >= SOC_UART0_BASE && addr < SOC_UART0_BASE + 0x1000u) {
        uint32_t reg = addr & 7u;
        uint8_t b = uint8_t(wdata & 0xFFu);
        if (reg == 1 && !(iss_uart_lcr & 0x80u)) iss_uart_ier = b;
        else if (reg == 3) iss_uart_lcr = b;
        else if (reg == 4) iss_uart_mcr = b;
        else if (reg == 7) iss_uart_scr = b;
        return true;
      }
      if (addr >= SOC_PLIC_BASE && addr < SOC_PLIC_BASE + SOC_PLIC_SIZE) return true;
      if (addr == SOC_SYSCON_BASE) {
        iss->halted = true;
        iss->exit_code = (wdata == 0x5555u) ? 0u : 1u;
        return true;
      }
      return false;
    };
  }

  auto dut = std::make_unique<Vsoc_sim_wrap>();
  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->ram_req_ready_i = 1;
  dut->ram_rsp_valid_i = 0;
  dut->ram_rsp_rdata_i = 0;
  dut->ram_rsp_rlast_i = 0;
  dut->ram_rsp_err_i   = 0;
  dut->sim_rx_valid_i  = 0;
  dut->sim_rx_byte_i   = 0;

  auto tick = [&]() {
    dut->clk_i = 0;
    dut->eval();
    dut->clk_i = 1;
    dut->eval();
  };

  for (int i = 0; i < 6; ++i) tick();
  dut->rst_ni = 1;
  dut->eval();

  // Burst RAM slave state
  bool     rd_active = false;
  bool     rd_burst  = false;
  uint32_t rd_addr   = 0;
  uint32_t rd_beat   = 0;
  uint32_t rd_delay  = 0;
  uint32_t wr_beat   = 0;

  // UART console capture & interactive shell auto-injector
  std::deque<uint8_t> rx_q;
  std::string uart_buf;
  std::ofstream console_ofs;
  if (!cfg.console_log.empty()) console_ofs.open(cfg.console_log, std::ios::out | std::ios::trunc);
  bool shell_reached = false;
  bool cmd_sent = false;
  uint64_t post_shell_insns = 0;

  // Performance counters
  uint64_t cycles = 0;
  uint64_t retired = 0;
  uint64_t dual_commit_cycs = 0;
  uint64_t branches = 0;
  uint64_t mispreds = 0;
  uint64_t s2_overrides = 0;
  uint64_t s3_overrides = 0;
  uint64_t ifu_redirs = 0;
  uint64_t ptw_busy_cycs = 0;
  uint64_t ic_misses = 0;
  uint64_t dc_misses = 0;
  // Per-CFI-type telemetry: 0=NONE, 1=BR, 2=JAL, 3=CALL, 4=RET, 5=IND, 6=ICALL
  uint64_t ex0_cfi_cnt[8] = {};
  uint64_t ex0_cfi_mis[8] = {};
  uint64_t tr_cfi_cnt[8]  = {};
  uint64_t tr_cfi_mis[8]  = {};
  uint64_t ras_tr_calls = 0;
  uint64_t ras_tr_rets  = 0;
  uint64_t last_progress_cyc = 0;
  uint32_t last_pc = 0;
  uint64_t diff_mismatches = 0;
  uint64_t intr_cnt = 0;
  uint64_t exc_cnt = 0;

  auto check_difftest_slot = [&](const RtlRvfi& r) -> bool {
    if (!cfg.difftest || !r.valid) return true;
    // Sync CLINT mtime BEFORE ISS step if reading mtime or taking timer IRQ
    iss->mtime = dut->clint_mtime_o;
    // If RTL took an async interrupt on this exact commit, force ISS to take the same interrupt
    if (r.intr) {
      iss->mtime = std::max(iss->mtime, iss->mtimecmp);
      RvfiCommit exp = iss->step(true);
      if (!exp.trap || exp.pc_rdata != r.pc_rdata || exp.pc_wdata != r.pc_wdata) {
        std::fprintf(stderr,
            "[DIFF-FAIL INTR] cyc=%llu order=%llu RTL(pc=%08x->%08x intr=1) vs ISS(pc=%08x->%08x trap=%d)\n",
            static_cast<unsigned long long>(cycles), static_cast<unsigned long long>(r.order),
            r.pc_rdata, r.pc_wdata, exp.pc_rdata, exp.pc_wdata, exp.trap ? 1 : 0);
        diff_mismatches++;
        return false;
      }
      return true;
    }

    // Normal instruction (or synchronous exception): suppress async IRQ in ISS if RTL didn't take one
    RvfiCommit exp = iss->step(false);
    // For non-deterministic CSR/CLINT time reads (csrr time/mcycle/minstret/CLINT mtime), sync rd_wdata to ISS
    uint32_t op7 = r.insn & 0x7Fu;
    uint32_t funct3 = (r.insn >> 12) & 7u;
    uint32_t csr_addr = (r.insn >> 20) & 0xFFFu;
    bool is_volatile_read = false;
    if (op7 == 0x73u && (funct3 == 1 || funct3 == 2 || funct3 == 3 || funct3 == 5 || funct3 == 6 || funct3 == 7)) {
      if (csr_addr == 0xC00 || csr_addr == 0xC01 || csr_addr == 0xC02 ||
          csr_addr == 0xC80 || csr_addr == 0xC81 || csr_addr == 0xC82 ||
          csr_addr == 0xB00 || csr_addr == 0xB02 || csr_addr == 0xB80 || csr_addr == 0xB82 ||
          csr_addr == 0x344 || csr_addr == 0x144) {
        is_volatile_read = true;
      }
    }
    if (r.mem_rmask != 0 && r.mem_addr >= SOC_CLINT_BASE && r.mem_addr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
      is_volatile_read = true;
    }
    if (is_volatile_read && r.rd_addr != 0 && !r.trap && !exp.trap) {
      iss->x[r.rd_addr] = r.rd_wdata;
      exp.rd_wdata = r.rd_wdata;
    }

    bool ok = (exp.pc_rdata == r.pc_rdata) &&
              (exp.trap == r.trap) &&
              (exp.pc_wdata == r.pc_wdata) &&
              (exp.rd_addr == r.rd_addr) &&
              (exp.rd_addr == 0 || exp.rd_wdata == r.rd_wdata);
    if (!ok) {
      std::fprintf(stderr,
          "[DIFF-FAIL] cyc=%llu order=%llu\n"
          "  RTL: pc=0x%08x insn=0x%08x next_pc=0x%08x trap=%d rd=x%u val=0x%08x mem_a=0x%08x rm=%x wm=%x r=0x%08x w=0x%08x\n"
          "  ISS: pc=0x%08x insn=0x%08x next_pc=0x%08x trap=%d rd=x%u val=0x%08x priv=%u mcause=0x%08x scause=0x%08x\n",
          static_cast<unsigned long long>(cycles), static_cast<unsigned long long>(r.order),
          r.pc_rdata, r.insn, r.pc_wdata, r.trap ? 1 : 0, r.rd_addr, r.rd_wdata,
          r.mem_addr, r.mem_rmask, r.mem_wmask, r.mem_rdata, r.mem_wdata,
          exp.pc_rdata, exp.insn, exp.pc_wdata, exp.trap ? 1 : 0, exp.rd_addr, exp.rd_wdata,
          iss->priv, iss->mcause, iss->scause);
      diff_mismatches++;
      return false;
    }
    return true;
  };

  int exit_rc = 0;
  for (cycles = 0; cycles < cfg.max_cycles; ++cycles) {
    // 1. Drive Burst RAM response & request ready BEFORE posedge
    bool drive_rsp = rd_active && (rd_delay == 0);
    dut->ram_req_ready_i = rd_active ? 0 : 1;
    dut->ram_rsp_valid_i = drive_rsp ? 1 : 0;
    if (drive_rsp) {
      uint32_t beat_addr = rd_burst ? ((rd_addr & ~31u) + rd_beat * 8u) : (rd_addr & ~7u);
      dut->ram_rsp_rdata_i = read_u64_le(ram, beat_addr);
      dut->ram_rsp_rlast_i = (!rd_burst || rd_beat == 3u) ? 1 : 0;
      dut->ram_rsp_err_i   = (beat_addr < SOC_RAM_BASE || (beat_addr - SOC_RAM_BASE) >= ram.size()) ? 1 : 0;
    } else {
      dut->ram_rsp_rdata_i = 0;
      dut->ram_rsp_rlast_i = 0;
      dut->ram_rsp_err_i   = 0;
    }

    // 2. Drive UART RX injection if queued
    if (!rx_q.empty() && dut->sim_rx_ready_o) {
      dut->sim_rx_valid_i = 1;
      dut->sim_rx_byte_i  = rx_q.front();
    } else {
      dut->sim_rx_valid_i = 0;
      dut->sim_rx_byte_i  = 0;
    }

    dut->eval();

    // Sample combinational handshake signals BEFORE posedge!
    bool req_fire = dut->ram_req_valid_o && dut->ram_req_ready_i;
    bool req_we   = dut->ram_req_we_o;
    bool req_bst  = dut->ram_req_burst_o;
    bool req_wlast = dut->ram_req_wlast_o;
    uint32_t req_addr = dut->ram_req_addr_o;
    uint64_t req_wdata = dut->ram_req_wdata_o;
    uint8_t  req_wstrb = dut->ram_req_wstrb_o;
    bool rsp_fire = drive_rsp && dut->ram_rsp_ready_o;
    bool rx_fire  = dut->sim_rx_valid_i && dut->sim_rx_ready_o;
    bool tx_fire  = dut->sim_tx_valid_o;
    uint8_t tx_byte = dut->sim_tx_byte_o;

    // Sample RVFI & Perf events BEFORE posedge (combinational at ROB commit / EX0)
    uint8_t pevt = dut->perf_evt_o;
    if (pevt & 0x01) branches++;
    if (pevt & 0x02) mispreds++;
    if (pevt & 0x04) s2_overrides++;
    if (pevt & 0x08) s3_overrides++;
    if (pevt & 0x10) ifu_redirs++;
    if (pevt & 0x20) ptw_busy_cycs++;
    if (pevt & 0x40) ic_misses++;
    if (pevt & 0x80) dc_misses++;
    if (dut->obs_br_valid_o) {
      uint8_t ct = dut->obs_br_cfi_type_o & 7u;
      ex0_cfi_cnt[ct]++;
      if (dut->obs_br_mispred_o) ex0_cfi_mis[ct]++;
    }
    if (dut->obs_tr_valid_o && dut->obs_tr_cfi_valid_o) {
      uint8_t ct = dut->obs_tr_cfi_type_o & 7u;
      tr_cfi_cnt[ct]++;
      if (dut->obs_tr_mispred_o) tr_cfi_mis[ct]++;
    }
    if (dut->obs_ras_tr_call_o) ras_tr_calls++;
    if (dut->obs_ras_tr_ret_o)  ras_tr_rets++;

    RtlRvfi r0{
      bool(dut->rvfi0_valid_o), dut->rvfi0_order_o, dut->rvfi0_insn_o,
      bool(dut->rvfi0_trap_o), bool(dut->rvfi0_intr_o), uint8_t(dut->rvfi0_mode_o),
      uint8_t(dut->rvfi0_rd_addr_o), dut->rvfi0_rd_wdata_o,
      dut->rvfi0_pc_rdata_o, dut->rvfi0_pc_wdata_o,
      dut->rvfi0_mem_addr_o, uint8_t(dut->rvfi0_mem_rmask_o), uint8_t(dut->rvfi0_mem_wmask_o),
      dut->rvfi0_mem_rdata_o, dut->rvfi0_mem_wdata_o
    };
    RtlRvfi r1{
      bool(dut->rvfi1_valid_o), dut->rvfi1_order_o, dut->rvfi1_insn_o,
      bool(dut->rvfi1_trap_o), bool(dut->rvfi1_intr_o), uint8_t(dut->rvfi1_mode_o),
      uint8_t(dut->rvfi1_rd_addr_o), dut->rvfi1_rd_wdata_o,
      dut->rvfi1_pc_rdata_o, dut->rvfi1_pc_wdata_o,
      dut->rvfi1_mem_addr_o, uint8_t(dut->rvfi1_mem_rmask_o), uint8_t(dut->rvfi1_mem_wmask_o),
      dut->rvfi1_mem_rdata_o, dut->rvfi1_mem_wdata_o
    };

    if (r0.valid) {
      retired++;
      if (r0.intr) intr_cnt++;
      else if (r0.trap) exc_cnt++;
      last_progress_cyc = cycles;
      last_pc = r0.pc_rdata;
      if (shell_reached) post_shell_insns++;
      if (!check_difftest_slot(r0)) { exit_rc = 1; break; }
    }
    if (r1.valid) {
      retired++;
      dual_commit_cycs++;
      if (r1.intr) intr_cnt++;
      else if (r1.trap) exc_cnt++;
      last_progress_cyc = cycles;
      last_pc = r1.pc_rdata;
      if (shell_reached) post_shell_insns++;
      if (!check_difftest_slot(r1)) { exit_rc = 1; break; }
    }
    if (cycles > 0 && (cycles % 2000000ULL) == 0ULL) {
      std::fprintf(stderr, "\n[HB] cyc=%llu ret=%llu pc=0x%08x intr=%llu exc=%llu mtime=%llu icm=%llu\n",
                   static_cast<unsigned long long>(cycles), static_cast<unsigned long long>(retired),
                   last_pc, static_cast<unsigned long long>(intr_cnt), static_cast<unsigned long long>(exc_cnt),
                   static_cast<unsigned long long>(dut->clint_mtime_o), static_cast<unsigned long long>(ic_misses));
    }

    // 3. Advance clock posedge!
    tick();

    // 4. Update Burst RAM & UART state after posedge
    if (rx_fire) rx_q.pop_front();
    if (tx_fire) {
      if (cfg.verbose_uart) { std::putchar(tx_byte); std::fflush(stdout); }
      if (console_ofs.is_open()) { console_ofs.put(char(tx_byte)); console_ofs.flush(); }
      uart_buf.push_back(char(tx_byte));
      if (cfg.linux_mode && !cmd_sent &&
          (uart_buf.find("/ #") != std::string::npos ||
           uart_buf.find("Please press Enter") != std::string::npos)) {
        shell_reached = true;
        cmd_sent = true;
        if (uart_buf.find("Please press Enter") != std::string::npos) rx_q.push_back('\n');
        for (char c : cfg.auto_cmd) rx_q.push_back(uint8_t(c));
      }
    }

    if (rd_active) {
      if (rd_delay > 0) {
        rd_delay--;
      } else if (rsp_fire) {
        if (!rd_burst || rd_beat == 3u) {
          rd_active = false;
          rd_beat = 0;
        } else {
          rd_beat++;
        }
      }
    }
    if (req_fire) {
      if (req_we) {
        uint32_t waddr = req_bst ? ((req_addr & ~31u) + wr_beat * 8u) : (req_addr & ~7u);
        write_u64_strobed(ram, waddr, req_wdata, req_wstrb);
        if (req_bst && !req_wlast) wr_beat = (wr_beat + 1u) & 3u;
        else                       wr_beat = 0u;
      } else {
        rd_active = true;
        rd_burst  = req_bst;
        rd_addr   = req_addr;
        rd_beat   = 0;
        rd_delay  = (cfg.ram_latency > 0) ? (cfg.ram_latency - 1u) : 0u;
      }
    }

    // 5. Termination checks
    if (dut->sys_halt_o) {
      exit_rc = (dut->sys_exit_code_o == 0) ? 0 : int(dut->sys_exit_code_o);
      break;
    }
    if (cfg.max_insns > 0 && retired >= cfg.max_insns) {
      break;
    }
    if (cfg.linux_mode && shell_reached && post_shell_insns >= 2500000ULL) {
      break;
    }
    if ((cycles - last_progress_cyc) > 200000ULL) {
      std::fprintf(stderr,
          "[DEADLOCK] No commit for 200k cycles! cyc=%llu retired=%llu last_pc=0x%08x\n"
          "  ROB: head=%u tail=%u valid=0x%08x done=0x%08x wait_fi=%u\n"
          "  FTQ: ifu=%u comm=%u s2v=%u s2p=%u s3v=%u s3p=%u | IC_st=%u xbuf=%u(need=%u hi_iss=%u hi_rdy=%u)\n"
          "  SQ:  head=%u tail=%u v=0x%02x comm=0x%02x av=0x%02x wbp=0x%02x nt=0x%02x | LQ: h=%u t=%u v=0x%02x\n"
          "  MEM: m1v=%u DC_st=%u mshr=%u PTW_st=%u XBAR: arb=%u mmio_busy=%u | ram_rd=%u\n",
          static_cast<unsigned long long>(cycles),
          static_cast<unsigned long long>(retired), last_pc,
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_backend__DOT__u_rob__DOT__head_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_backend__DOT__u_rob__DOT__tail_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_backend__DOT__u_rob__DOT__valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_backend__DOT__u_rob__DOT__done_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_backend__DOT__u_rob__DOT__wait_fencei),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ftq__DOT__ifu_ptr_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ftq__DOT__comm_ptr_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ftq__DOT__s2_ftq_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ftq__DOT__s2_ftq_ptr_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ftq__DOT__s3_ftq_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ftq__DOT__s3_ftq_ptr_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_icache__DOT__state_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ifu__DOT__xbuf_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ifu__DOT__xbuf_need_fetch_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ifu__DOT__xbuf_hi_issued_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_ifu__DOT__xbuf_hi_ready_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_head_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_tail_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_committed_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_addr_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_wb_pend_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__sq_need_tlb_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__lq_head_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__lq_tail_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__lq_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__m1_valid_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__u_dcache__DOT__state_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__u_dcache__DOT__mshr_is_active),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_cpu__DOT__u_memblock__DOT__u_ptw__DOT__state_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_xbar__DOT__arb_q),
          unsigned(dut->soc_sim_wrap__DOT__u_soc__DOT__u_xbar__DOT__mmio_busy_q),
          rd_active ? 1u : 0u);
      exit_rc = 3;
      break;
    }
  }

  double ipc = (cycles > 0) ? (double(retired) / double(cycles)) : 0.0;
  double mpki = (retired > 0) ? (1000.0 * double(mispreds) / double(retired)) : 0.0;
  double br_acc = (branches > 0) ? (100.0 * double(branches - mispreds) / double(branches)) : 100.0;

  std::fprintf(stderr,
      "\n[SOC %s] elf=%s cycles=%llu retired=%llu IPC=%.4f dual_cycs=%llu\n"
      "         branches=%llu mispreds=%llu br_acc=%.2f%% MPKI=%.2f s2_ov=%llu s3_ov=%llu ifu_r=%llu\n"
      "         ptw_cycs=%llu ic_miss=%llu dc_miss=%llu shell=%d halt=%d exit=%u diff_err=%llu\n",
      (exit_rc == 0 && diff_mismatches == 0) ? "PASS" : "FAIL",
      cfg.elf_path.c_str(),
      static_cast<unsigned long long>(cycles),
      static_cast<unsigned long long>(retired),
      ipc,
      static_cast<unsigned long long>(dual_commit_cycs),
      static_cast<unsigned long long>(branches),
      static_cast<unsigned long long>(mispreds),
      br_acc, mpki,
      static_cast<unsigned long long>(s2_overrides),
      static_cast<unsigned long long>(s3_overrides),
      static_cast<unsigned long long>(ifu_redirs),
      static_cast<unsigned long long>(ptw_busy_cycs),
      static_cast<unsigned long long>(ic_misses),
      static_cast<unsigned long long>(dc_misses),
      shell_reached ? 1 : 0,
      dut->sys_halt_o ? 1 : 0,
      unsigned(dut->sys_exit_code_o),
      static_cast<unsigned long long>(diff_mismatches));

  auto cfi_acc = [](uint64_t n, uint64_t m) -> double {
    return (n > 0) ? (100.0 * double(n - m) / double(n)) : 100.0;
  };
  auto cfi_mpki = [&](uint64_t m) -> double {
    return (retired > 0) ? (1000.0 * double(m) / double(retired)) : 0.0;
  };
  std::fprintf(stderr,
      "         [CFI EX0] BR=%llu(mis=%llu, %.2f%%, MPKI=%.2f) JAL=%llu(mis=%llu) "
      "CALL=%llu(mis=%llu) ICALL=%llu(mis=%llu, %.2f%%) RET=%llu(mis=%llu, %.2f%%) IND=%llu(mis=%llu, %.2f%%)\n"
      "         [RAS TRN] arch_calls=%llu arch_rets=%llu | [COMMIT] BR=%llu(mis=%llu, MPKI=%.2f) RET=%llu(mis=%llu, %.2f%%)\n",
      static_cast<unsigned long long>(ex0_cfi_cnt[1]), static_cast<unsigned long long>(ex0_cfi_mis[1]),
      cfi_acc(ex0_cfi_cnt[1], ex0_cfi_mis[1]), cfi_mpki(ex0_cfi_mis[1]),
      static_cast<unsigned long long>(ex0_cfi_cnt[2]), static_cast<unsigned long long>(ex0_cfi_mis[2]),
      static_cast<unsigned long long>(ex0_cfi_cnt[3]), static_cast<unsigned long long>(ex0_cfi_mis[3]),
      static_cast<unsigned long long>(ex0_cfi_cnt[6]), static_cast<unsigned long long>(ex0_cfi_mis[6]),
      cfi_acc(ex0_cfi_cnt[6], ex0_cfi_mis[6]),
      static_cast<unsigned long long>(ex0_cfi_cnt[4]), static_cast<unsigned long long>(ex0_cfi_mis[4]),
      cfi_acc(ex0_cfi_cnt[4], ex0_cfi_mis[4]),
      static_cast<unsigned long long>(ex0_cfi_cnt[5]), static_cast<unsigned long long>(ex0_cfi_mis[5]),
      cfi_acc(ex0_cfi_cnt[5], ex0_cfi_mis[5]),
      static_cast<unsigned long long>(ras_tr_calls), static_cast<unsigned long long>(ras_tr_rets),
      static_cast<unsigned long long>(tr_cfi_cnt[1]), static_cast<unsigned long long>(tr_cfi_mis[1]),
      cfi_mpki(tr_cfi_mis[1]),
      static_cast<unsigned long long>(tr_cfi_cnt[4]), static_cast<unsigned long long>(tr_cfi_mis[4]),
      cfi_acc(tr_cfi_cnt[4], tr_cfi_mis[4]));

  if (!cfg.stats_json.empty()) {
    std::ofstream jf(cfg.stats_json);
    jf << "{\n"
       << "  \"elf\": \"" << cfg.elf_path << "\",\n"
       << "  \"pass\": " << ((exit_rc == 0 && diff_mismatches == 0) ? "true" : "false") << ",\n"
       << "  \"cycles\": " << cycles << ",\n"
       << "  \"retired\": " << retired << ",\n"
       << "  \"ipc\": " << ipc << ",\n"
       << "  \"dual_commit_cycs\": " << dual_commit_cycs << ",\n"
       << "  \"branches\": " << branches << ",\n"
       << "  \"mispreds\": " << mispreds << ",\n"
       << "  \"br_accuracy_pct\": " << br_acc << ",\n"
       << "  \"mpki\": " << mpki << ",\n"
       << "  \"s2_overrides\": " << s2_overrides << ",\n"
       << "  \"s3_overrides\": " << s3_overrides << ",\n"
       << "  \"ifu_redirs\": " << ifu_redirs << ",\n"
       << "  \"ptw_busy_cycs\": " << ptw_busy_cycs << ",\n"
       << "  \"ic_misses\": " << ic_misses << ",\n"
       << "  \"dc_misses\": " << dc_misses << ",\n"
       << "  \"ras_train_calls\": " << ras_tr_calls << ",\n"
       << "  \"ras_train_rets\": " << ras_tr_rets << ",\n"
       << "  \"cfi_ex0\": {\n"
       << "    \"br\": {\"cnt\": " << ex0_cfi_cnt[1] << ", \"mis\": " << ex0_cfi_mis[1] << ", \"mpki\": " << cfi_mpki(ex0_cfi_mis[1]) << "},\n"
       << "    \"jal\": {\"cnt\": " << ex0_cfi_cnt[2] << ", \"mis\": " << ex0_cfi_mis[2] << "},\n"
       << "    \"call\": {\"cnt\": " << ex0_cfi_cnt[3] << ", \"mis\": " << ex0_cfi_mis[3] << "},\n"
       << "    \"icall\": {\"cnt\": " << ex0_cfi_cnt[6] << ", \"mis\": " << ex0_cfi_mis[6] << ", \"acc_pct\": " << cfi_acc(ex0_cfi_cnt[6], ex0_cfi_mis[6]) << "},\n"
       << "    \"ret\": {\"cnt\": " << ex0_cfi_cnt[4] << ", \"mis\": " << ex0_cfi_mis[4] << ", \"acc_pct\": " << cfi_acc(ex0_cfi_cnt[4], ex0_cfi_mis[4]) << "},\n"
       << "    \"ind\": {\"cnt\": " << ex0_cfi_cnt[5] << ", \"mis\": " << ex0_cfi_mis[5] << ", \"acc_pct\": " << cfi_acc(ex0_cfi_cnt[5], ex0_cfi_mis[5]) << "}\n"
       << "  },\n"
       << "  \"shell_reached\": " << (shell_reached ? "true" : "false") << ",\n"
       << "  \"diff_mismatches\": " << diff_mismatches << "\n"
       << "}\n";
  }

  return (exit_rc == 0 && diff_mismatches == 0) ? 0 : 1;
}
