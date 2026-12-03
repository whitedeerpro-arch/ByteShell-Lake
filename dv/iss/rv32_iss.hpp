// SPDX-License-Identifier: MIT
// CoreKernel-O2 Lockstep Golden Reference ISS
// Complete RV32IMAC_Zicsr_Zifencei + Priv v1.12 (M/S/U) + Sv32 + ELF32 Loader
// Emits RVFI-compatible commit records for cycle-by-cycle Diff-Test against RTL.

#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <functional>
#include <string>
#include <vector>

namespace corekernel {

static constexpr uint32_t SOC_BOOTROM_BASE  = 0x00001000u;
static constexpr uint32_t SOC_BOOTROM_SIZE  = 0x0000F000u;
static constexpr uint32_t SOC_CLINT_BASE    = 0x02000000u;
static constexpr uint32_t SOC_CLINT_SIZE    = 0x00010000u;
static constexpr uint32_t SOC_PLIC_BASE     = 0x0C000000u;
static constexpr uint32_t SOC_PLIC_SIZE     = 0x04000000u;
static constexpr uint32_t SOC_UART0_BASE    = 0x10000000u;
static constexpr uint32_t SOC_UART0_SIZE    = 0x00000100u;
static constexpr uint32_t SOC_APBTIMER_BASE = 0x10001000u;
static constexpr uint32_t SOC_APBTIMER_SIZE = 0x00001000u;
static constexpr uint32_t SOC_SYSCON_BASE   = 0x10002000u;
static constexpr uint32_t SOC_SYSCON_SIZE   = 0x00001000u;
static constexpr uint32_t SOC_RAM_BASE      = 0x80000000u;

enum PrivMode : uint8_t { PRIV_U = 0, PRIV_S = 1, PRIV_M = 3 };

enum ExcCode : uint32_t {
  EXC_INSN_MISALIGNED    = 0,
  EXC_INSN_ACCESS_FAULT  = 1,
  EXC_ILLEGAL_INSN       = 2,
  EXC_BREAKPOINT         = 3,
  EXC_LOAD_MISALIGNED    = 4,
  EXC_LOAD_ACCESS_FAULT  = 5,
  EXC_STORE_MISALIGNED   = 6,
  EXC_STORE_ACCESS_FAULT = 7,
  EXC_ECALL_U            = 8,
  EXC_ECALL_S            = 9,
  EXC_ECALL_M            = 11,
  EXC_INSN_PAGE_FAULT    = 12,
  EXC_LOAD_PAGE_FAULT    = 13,
  EXC_STORE_PAGE_FAULT   = 15
};

enum AccessType : uint8_t { ACC_FETCH = 0, ACC_LOAD = 1, ACC_STORE = 2 };

struct RvfiCommit {
  bool     valid     = false;
  uint64_t order     = 0;
  uint32_t insn      = 0;
  bool     trap      = false;
  bool     intr      = false;
  uint8_t  mode      = PRIV_M;
  uint8_t  rs1_addr  = 0;
  uint8_t  rs2_addr  = 0;
  uint32_t rs1_rdata = 0;
  uint32_t rs2_rdata = 0;
  uint8_t  rd_addr   = 0;
  uint32_t rd_wdata  = 0;
  uint32_t pc_rdata  = 0;
  uint32_t pc_wdata  = 0;
  uint32_t mem_addr  = 0;
  uint8_t  mem_rmask = 0;
  uint8_t  mem_wmask = 0;
  uint32_t mem_rdata = 0;
  uint32_t mem_wdata = 0;
  uint32_t trap_cause = 0;
  uint32_t trap_tval  = 0;
};

struct MmIoCallbacks {
  std::function<bool(uint32_t addr, uint8_t size, uint32_t& rdata)> read;
  std::function<bool(uint32_t addr, uint8_t size, uint32_t wdata)>  write;
};

class Rv32Iss {
 public:
  // Architectural state
  std::array<uint32_t, 32> x{};
  uint32_t pc   = SOC_BOOTROM_BASE;
  uint8_t  priv = PRIV_M;

  // CSRs (Priv v1.12)
  uint32_t misa         = 0x40141105u;  // RV32IMAC + S + U
  uint32_t mstatus      = 0x00000000u;
  uint32_t mstatush     = 0x00000000u;
  uint32_t medeleg      = 0x00000000u;
  uint32_t mideleg      = 0x00000000u;
  uint32_t mie          = 0x00000000u;
  uint32_t mtvec        = 0x00000000u;
  uint32_t mcounteren   = 0x00000000u;
  uint32_t mcountinhibit= 0x00000000u;
  uint32_t mscratch     = 0x00000000u;
  uint32_t mepc         = 0x00000000u;
  uint32_t mcause       = 0x00000000u;
  uint32_t mtval        = 0x00000000u;
  uint32_t mip          = 0x00000000u;

  uint32_t stvec        = 0x00000000u;
  uint32_t scounteren   = 0x00000000u;
  uint32_t senvcfg      = 0x00000000u;
  uint32_t sscratch     = 0x00000000u;
  uint32_t sepc         = 0x00000000u;
  uint32_t scause       = 0x00000000u;
  uint32_t stval        = 0x00000000u;
  uint32_t satp         = 0x00000000u;

  std::array<uint32_t, 4>  pmpcfg{};
  std::array<uint32_t, 16> pmpaddr{};

  uint64_t mcycle   = 0;
  uint64_t minstret = 0;
  uint64_t mtime    = 0;
  uint64_t mtimecmp = UINT64_MAX;
  uint32_t msip     = 0;

  // External IRQ lines
  bool ext_meip = false;
  bool ext_seip = false;

  // LR/SC reservation
  bool     resv_valid = false;
  uint32_t resv_paddr = 0;

  // Memory
  std::vector<uint8_t> rom;
  std::vector<uint8_t> ram;
  uint32_t ram_size = 64u * 1024u * 1024u;  // 64 MiB default

  // Optional MMIO override & termination status
  MmIoCallbacks mmio{};
  bool     halted    = false;
  uint32_t exit_code = 0;
  bool     enable_rvc = true;

  explicit Rv32Iss(uint32_t ram_bytes = 64u * 1024u * 1024u)
      : rom(SOC_BOOTROM_SIZE, 0), ram(ram_bytes, 0), ram_size(ram_bytes) {}

  void reset(uint32_t reset_pc = SOC_BOOTROM_BASE) {
    x.fill(0);
    pc = reset_pc;
    priv = PRIV_M;
    misa = enable_rvc ? 0x40141105u : 0x40141101u;
    mstatus = mstatush = medeleg = mideleg = mie = mtvec = 0;
    mcounteren = mcountinhibit = mscratch = mepc = mcause = mtval = mip = 0;
    stvec = scounteren = senvcfg = sscratch = sepc = scause = stval = satp = 0;
    pmpcfg.fill(0);
    pmpaddr.fill(0);
    mcycle = minstret = mtime = 0;
    mtimecmp = UINT64_MAX;
    msip = 0;
    resv_valid = false;
    halted = false;
    exit_code = 0;
  }

  bool load_bin(const std::string& path, uint32_t paddr) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return false;
    auto sz = static_cast<size_t>(f.tellg());
    f.seekg(0);
    if (paddr >= SOC_RAM_BASE && (paddr - SOC_RAM_BASE + sz) <= ram.size()) {
      f.read(reinterpret_cast<char*>(ram.data() + (paddr - SOC_RAM_BASE)), static_cast<std::streamsize>(sz));
      return true;
    }
    if (paddr >= SOC_BOOTROM_BASE && (paddr - SOC_BOOTROM_BASE + sz) <= rom.size()) {
      f.read(reinterpret_cast<char*>(rom.data() + (paddr - SOC_BOOTROM_BASE)), static_cast<std::streamsize>(sz));
      return true;
    }
    return false;
  }

  // Minimal ELF32 little-endian loader (returns entry PC via out_entry)
  bool load_elf(const std::string& path, uint32_t& out_entry) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return false;
    auto sz = static_cast<size_t>(f.tellg());
    if (sz < 52) return false;
    std::vector<uint8_t> buf(sz);
    f.seekg(0);
    f.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(sz));
    if (buf[0] != 0x7F || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F') return false;
    if (buf[4] != 1 || buf[5] != 1) return false;  // ELF32 little-endian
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
      if (p_type != 1 || p_memsz == 0) continue;  // PT_LOAD
      if (p_offset + p_filesz > sz) return false;
      if (p_paddr >= SOC_RAM_BASE && (p_paddr - SOC_RAM_BASE + p_memsz) <= ram.size()) {
        uint8_t* dst = ram.data() + (p_paddr - SOC_RAM_BASE);
        std::memcpy(dst, buf.data() + p_offset, p_filesz);
        if (p_memsz > p_filesz) std::memset(dst + p_filesz, 0, p_memsz - p_filesz);
      } else if (p_paddr >= SOC_BOOTROM_BASE && (p_paddr - SOC_BOOTROM_BASE + p_memsz) <= rom.size()) {
        uint8_t* dst = rom.data() + (p_paddr - SOC_BOOTROM_BASE);
        std::memcpy(dst, buf.data() + p_offset, p_filesz);
      } else {
        return false;
      }
    }
    return true;
  }

  // Raw physical memory access
  bool phys_read(uint32_t paddr, uint8_t size, uint32_t& rdata) {
    if (paddr >= SOC_RAM_BASE && uint64_t(paddr - SOC_RAM_BASE) + size <= ram.size()) {
      uint32_t off = paddr - SOC_RAM_BASE;
      rdata = 0;
      for (uint8_t b = 0; b < size; ++b) rdata |= uint32_t(ram[off + b]) << (8u * b);
      return true;
    }
    if (paddr >= SOC_BOOTROM_BASE && uint64_t(paddr - SOC_BOOTROM_BASE) + size <= rom.size()) {
      uint32_t off = paddr - SOC_BOOTROM_BASE;
      rdata = 0;
      for (uint8_t b = 0; b < size; ++b) rdata |= uint32_t(rom[off + b]) << (8u * b);
      return true;
    }
    if (mmio.read) return mmio.read(paddr, size, rdata);
    // Built-in minimal CLINT / SysCon fallback
    if (paddr >= SOC_CLINT_BASE && paddr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
      uint32_t off = paddr - SOC_CLINT_BASE;
      if (off == 0x0000) { rdata = msip & 1u; return true; }
      if (off == 0x4000) { rdata = uint32_t(mtimecmp & 0xFFFFFFFFu); return true; }
      if (off == 0x4004) { rdata = uint32_t(mtimecmp >> 32); return true; }
      if (off == 0xBFF8) { rdata = uint32_t(mtime & 0xFFFFFFFFu); return true; }
      if (off == 0xBFFC) { rdata = uint32_t(mtime >> 32); return true; }
      rdata = 0;
      return true;
    }
    if (paddr >= SOC_SYSCON_BASE && paddr < SOC_SYSCON_BASE + SOC_SYSCON_SIZE) {
      rdata = 0;
      return true;
    }
    return false;
  }

  bool phys_write(uint32_t paddr, uint8_t size, uint32_t wdata) {
    if (paddr >= SOC_RAM_BASE && uint64_t(paddr - SOC_RAM_BASE) + size <= ram.size()) {
      uint32_t off = paddr - SOC_RAM_BASE;
      for (uint8_t b = 0; b < size; ++b) ram[off + b] = uint8_t((wdata >> (8u * b)) & 0xFFu);
      return true;
    }
    if (mmio.write) return mmio.write(paddr, size, wdata);
    if (paddr >= SOC_CLINT_BASE && paddr < SOC_CLINT_BASE + SOC_CLINT_SIZE) {
      uint32_t off = paddr - SOC_CLINT_BASE;
      if (off == 0x0000) { msip = wdata & 1u; return true; }
      if (off == 0x4000) { mtimecmp = (mtimecmp & 0xFFFFFFFF00000000ULL) | wdata; return true; }
      if (off == 0x4004) { mtimecmp = (mtimecmp & 0x00000000FFFFFFFFULL) | (uint64_t(wdata) << 32); return true; }
      return true;
    }
    if (paddr == SOC_SYSCON_BASE) {
      if ((wdata & 0xFFFFu) == 0x5555u || (wdata & 0xFFFFu) == 0x3333u) {
        halted = true;
        exit_code = (wdata >> 16);
      }
      return true;
    }
    return false;
  }

  // Sv32 address translation (Privileged Spec v1.12, software A/D policy)
  bool translate(uint32_t vaddr, AccessType acc, uint32_t& out_paddr, uint32_t& out_exc) {
    uint8_t eff_priv = priv;
    if (acc != ACC_FETCH && ((mstatus >> 17) & 1u)) {
      eff_priv = uint8_t((mstatus >> 11) & 3u);  // MPRV -> MPP
    }
    bool sv32_en = (eff_priv != PRIV_M) && ((satp >> 31) & 1u);
    if (!sv32_en) {
      out_paddr = vaddr;
      return true;
    }

    auto page_fault = [&]() {
      out_exc = (acc == ACC_FETCH) ? EXC_INSN_PAGE_FAULT :
                (acc == ACC_LOAD)  ? EXC_LOAD_PAGE_FAULT : EXC_STORE_PAGE_FAULT;
      return false;
    };
    auto access_fault = [&]() {
      out_exc = (acc == ACC_FETCH) ? EXC_INSN_ACCESS_FAULT :
                (acc == ACC_LOAD)  ? EXC_LOAD_ACCESS_FAULT : EXC_STORE_ACCESS_FAULT;
      return false;
    };

    uint64_t a = uint64_t(satp & 0x3FFFFFu) << 12;
    for (int level = 1; level >= 0; --level) {
      uint32_t vpn_i = (level == 1) ? ((vaddr >> 22) & 0x3FFu) : ((vaddr >> 12) & 0x3FFu);
      uint64_t pte_addr = a + uint64_t(vpn_i) * 4u;
      if (pte_addr > 0xFFFFFFFFULL) return access_fault();
      uint32_t pte = 0;
      if (!phys_read(uint32_t(pte_addr), 4, pte)) return access_fault();

      bool V = (pte >> 0) & 1u;
      bool R = (pte >> 1) & 1u;
      bool W = (pte >> 2) & 1u;
      bool X = (pte >> 3) & 1u;
      bool U = (pte >> 4) & 1u;
      bool A = (pte >> 6) & 1u;
      bool D = (pte >> 7) & 1u;

      if (!V || (!R && W)) return page_fault();

      if (R || X) {
        // Leaf PTE
        uint32_t ppn = (pte >> 10) & 0x3FFFFFu;
        if (level == 1 && (ppn & 0x3FFu) != 0) return page_fault();  // Misaligned superpage

        // Privilege & permission checks
        bool mxr = (mstatus >> 19) & 1u;
        bool sum = (mstatus >> 18) & 1u;
        if (eff_priv == PRIV_U && !U) return page_fault();
        if (eff_priv == PRIV_S && U) {
          if (acc == ACC_FETCH || !sum) return page_fault();
        }
        if (acc == ACC_FETCH && !X) return page_fault();
        if (acc == ACC_LOAD && !(R || (mxr && X))) return page_fault();
        if (acc == ACC_STORE && !W) return page_fault();

        // Software A/D check (Priv 1.12 compliant)
        if (!A || (acc == ACC_STORE && !D)) return page_fault();

        uint64_t pa = 0;
        if (level == 1) {
          pa = (uint64_t(ppn >> 10) << 22) | (vaddr & 0x3FFFFFu);
        } else {
          pa = (uint64_t(ppn) << 12) | (vaddr & 0xFFFu);
        }
        if (pa > 0xFFFFFFFFULL) return access_fault();
        out_paddr = uint32_t(pa);
        return true;
      } else {
        // Non-leaf pointer: Priv 1.12 requires U/A/D == 0
        if (level == 0 || U || A || D) return page_fault();
        a = uint64_t((pte >> 10) & 0x3FFFFFu) << 12;
      }
    }
    return page_fault();
  }

  // RVC 16-bit -> RV32 32-bit decompressor (returns 0 on illegal)
  static uint32_t expand_rvc(uint16_t c) {
    uint32_t op = c & 0x3u;
    uint32_t f3 = (c >> 13) & 0x7u;
    uint32_t rd_p = 8u + ((c >> 2) & 0x7u);
    uint32_t rs1_p = 8u + ((c >> 7) & 0x7u);
    uint32_t rs2_p = rd_p;

    auto sign_ext = [](uint32_t v, int bits) -> uint32_t {
      uint32_t m = 1u << (bits - 1);
      return (v ^ m) - m;
    };
    auto enc_i = [](uint32_t imm, uint32_t rs1, uint32_t f3_, uint32_t rd, uint32_t opc) -> uint32_t {
      return ((imm & 0xFFFu) << 20) | (rs1 << 15) | (f3_ << 12) | (rd << 7) | opc;
    };
    auto enc_s = [](uint32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3_, uint32_t opc) -> uint32_t {
      return (((imm >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3_ << 12) | ((imm & 0x1Fu) << 7) | opc;
    };
    auto enc_r = [](uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3_, uint32_t rd, uint32_t opc) -> uint32_t {
      return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3_ << 12) | (rd << 7) | opc;
    };
    auto enc_b = [](uint32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3_) -> uint32_t {
      return (((imm >> 12) & 1u) << 31) | (((imm >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
             (rs1 << 15) | (f3_ << 12) | (((imm >> 1) & 0xFu) << 8) | (((imm >> 11) & 1u) << 7) | 0x63u;
    };
    auto enc_j = [](uint32_t imm, uint32_t rd) -> uint32_t {
      return (((imm >> 20) & 1u) << 31) | (((imm >> 1) & 0x3FFu) << 21) | (((imm >> 11) & 1u) << 20) |
             (((imm >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
    };

    if (op == 0) {
      if (f3 == 0) {  // C.ADDI4SPN
        uint32_t nzuimm = (((c >> 6) & 1u) << 2) | (((c >> 5) & 1u) << 3) |
                          (((c >> 11) & 3u) << 4) | (((c >> 7) & 0xFu) << 6);
        if (nzuimm == 0) return 0;
        return enc_i(nzuimm, 2, 0, rd_p, 0x13u);
      } else if (f3 == 2) {  // C.LW
        uint32_t uimm = (((c >> 6) & 1u) << 2) | (((c >> 10) & 7u) << 3) | (((c >> 5) & 1u) << 6);
        return enc_i(uimm, rs1_p, 2, rd_p, 0x03u);
      } else if (f3 == 6) {  // C.SW
        uint32_t uimm = (((c >> 6) & 1u) << 2) | (((c >> 10) & 7u) << 3) | (((c >> 5) & 1u) << 6);
        return enc_s(uimm, rs2_p, rs1_p, 2, 0x23u);
      }
      return 0;
    } else if (op == 1) {
      uint32_t rd = (c >> 7) & 0x1Fu;
      uint32_t nzimm6 = sign_ext((((c >> 12) & 1u) << 5) | ((c >> 2) & 0x1Fu), 6);
      if (f3 == 0) {  // C.NOP / C.ADDI
        return enc_i(nzimm6, rd, 0, rd, 0x13u);
      } else if (f3 == 1 || f3 == 5) {  // C.JAL (rd=1) / C.J (rd=0)
        uint32_t imm = (((c >> 3) & 7u) << 1) | (((c >> 11) & 1u) << 4) | (((c >> 2) & 1u) << 5) |
                       (((c >> 7) & 1u) << 6) | (((c >> 6) & 1u) << 7) | (((c >> 9) & 3u) << 8) |
                       (((c >> 8) & 1u) << 10) | (((c >> 12) & 1u) << 11);
        return enc_j(sign_ext(imm, 12), (f3 == 1) ? 1u : 0u);
      } else if (f3 == 2) {  // C.LI
        return enc_i(nzimm6, 0, 0, rd, 0x13u);
      } else if (f3 == 3) {
        if (rd == 2) {  // C.ADDI16SP
          uint32_t imm = (((c >> 6) & 1u) << 4) | (((c >> 2) & 1u) << 5) | (((c >> 5) & 1u) << 6) |
                         (((c >> 3) & 3u) << 7) | (((c >> 12) & 1u) << 9);
          if (imm == 0) return 0;
          return enc_i(sign_ext(imm, 10), 2, 0, 2, 0x13u);
        } else {  // C.LUI
          if (nzimm6 == 0) return 0;
          return ((nzimm6 & 0xFFFFFu) << 12) | (rd << 7) | 0x37u;
        }
      } else if (f3 == 4) {
        uint32_t f2 = (c >> 10) & 3u;
        uint32_t shamt = (((c >> 12) & 1u) << 5) | ((c >> 2) & 0x1Fu);
        if (f2 == 0) { if (shamt >= 32) return 0; return enc_i(shamt, rs1_p, 5, rs1_p, 0x13u); }        // C.SRLI
        if (f2 == 1) { if (shamt >= 32) return 0; return enc_i(0x400u | shamt, rs1_p, 5, rs1_p, 0x13u); } // C.SRAI
        if (f2 == 2) { return enc_i(nzimm6, rs1_p, 7, rs1_p, 0x13u); }                                  // C.ANDI
        if ((c >> 12) & 1u) return 0;  // Reserved on RV32
        uint32_t f2b = (c >> 5) & 3u;
        if (f2b == 0) return enc_r(0x20u, rs2_p, rs1_p, 0, rs1_p, 0x33u);  // C.SUB
        if (f2b == 1) return enc_r(0x00u, rs2_p, rs1_p, 4, rs1_p, 0x33u);  // C.XOR
        if (f2b == 2) return enc_r(0x00u, rs2_p, rs1_p, 6, rs1_p, 0x33u);  // C.OR
        return enc_r(0x00u, rs2_p, rs1_p, 7, rs1_p, 0x33u);                // C.AND
      } else if (f3 == 6 || f3 == 7) {  // C.BEQZ / C.BNEZ
        uint32_t imm = (((c >> 3) & 3u) << 1) | (((c >> 10) & 3u) << 3) | (((c >> 2) & 1u) << 5) |
                       (((c >> 5) & 3u) << 6) | (((c >> 12) & 1u) << 8);
        return enc_b(sign_ext(imm, 9), 0, rs1_p, (f3 == 6) ? 0u : 1u);
      }
      return 0;
    } else if (op == 2) {
      uint32_t rd  = (c >> 7) & 0x1Fu;
      uint32_t rs2 = (c >> 2) & 0x1Fu;
      if (f3 == 0) {  // C.SLLI
        uint32_t shamt = (((c >> 12) & 1u) << 5) | rs2;
        if (shamt >= 32) return 0;
        return enc_i(shamt, rd, 1, rd, 0x13u);
      } else if (f3 == 2) {  // C.LWSP
        if (rd == 0) return 0;
        uint32_t uimm = (((c >> 4) & 7u) << 2) | (((c >> 12) & 1u) << 5) | (((c >> 2) & 3u) << 6);
        return enc_i(uimm, 2, 2, rd, 0x03u);
      } else if (f3 == 4) {
        bool bit12 = ((c >> 12) & 1u) != 0;
        if (!bit12) {
          if (rs2 == 0) {
            if (rd == 0) return 0;
            return enc_i(0, rd, 0, 0, 0x67u);  // C.JR
          }
          return enc_r(0, rs2, 0, 0, rd, 0x33u);  // C.MV
        } else {
          if (rd == 0 && rs2 == 0) return 0x00100073u;  // C.EBREAK
          if (rs2 == 0) return enc_i(0, rd, 0, 1, 0x67u);  // C.JALR
          return enc_r(0, rs2, rd, 0, rd, 0x33u);  // C.ADD
        }
      } else if (f3 == 6) {  // C.SWSP
        uint32_t uimm = (((c >> 9) & 0xFu) << 2) | (((c >> 7) & 3u) << 6);
        return enc_s(uimm, rs2, 2, 2, 0x23u);
      }
      return 0;
    }
    return 0;
  }

  // Compute live mip combining software bits and hardware lines
  uint32_t live_mip() const {
    uint32_t v = mip & 0x222u;  // SSIP | STIP | SEIP (sw writable)
    if (msip & 1u) v |= (1u << 3);
    if (mtime >= mtimecmp) v |= (1u << 7);
    if (ext_meip) v |= (1u << 11);
    if (ext_seip) v |= (1u << 9);
    return v;
  }

  bool check_pending_irq(uint32_t& out_cause, bool& out_to_s) const {
    uint32_t pending = live_mip() & mie;
    if (!pending) return false;
    uint32_t m_pend = pending & ~mideleg;
    uint32_t s_pend = pending & mideleg;
    bool m_en = (priv < PRIV_M) || ((mstatus >> 3) & 1u);
    bool s_en = (priv < PRIV_S) || (priv == PRIV_S && ((mstatus >> 1) & 1u));
    // Priority per Priv 1.12: MEI(11), MSI(3), MTI(7), SEI(9), SSI(1), STI(5)
    static constexpr uint32_t prio[6] = {11, 3, 7, 9, 1, 5};
    if (m_en && m_pend) {
      for (uint32_t c : prio) {
        if ((m_pend >> c) & 1u) { out_cause = c; out_to_s = false; return true; }
      }
    }
    if (s_en && s_pend) {
      for (uint32_t c : prio) {
        if ((s_pend >> c) & 1u) { out_cause = c; out_to_s = true; return true; }
      }
    }
    return false;
  }

  void take_trap(uint32_t cause, uint32_t tval, bool is_irq, RvfiCommit& rec) {
    resv_valid = false;
    bool to_s = false;
    if (priv <= PRIV_S) {
      to_s = is_irq ? (((mideleg >> cause) & 1u) != 0) : (((medeleg >> cause) & 1u) != 0);
    }
    uint32_t full_cause = (is_irq ? 0x80000000u : 0u) | cause;
    uint32_t tvec = to_s ? stvec : mtvec;
    uint32_t next_pc = (tvec & ~3u) + ((is_irq && (tvec & 3u) == 1u) ? (cause * 4u) : 0u);

    if (to_s) {
      sepc   = pc;
      scause = full_cause;
      stval  = tval;
      uint32_t sie = (mstatus >> 1) & 1u;
      mstatus = (mstatus & ~((1u << 8) | (1u << 5) | (1u << 1))) |
                (uint32_t(priv & 1u) << 8) | (sie << 5);
      priv = PRIV_S;
    } else {
      mepc   = pc;
      mcause = full_cause;
      mtval  = tval;
      uint32_t mie_b = (mstatus >> 3) & 1u;
      mstatus = (mstatus & ~((3u << 11) | (1u << 7) | (1u << 3))) |
                (uint32_t(priv & 3u) << 11) | (mie_b << 7);
      priv = PRIV_M;
    }
    rec.trap       = true;
    rec.intr       = is_irq;
    rec.trap_cause = full_cause;
    rec.trap_tval  = tval;
    rec.pc_wdata   = next_pc;
    pc = next_pc;
  }

  bool csr_read(uint16_t addr, uint32_t& val) const {
    uint8_t min_priv = uint8_t((addr >> 8) & 3u);
    if (priv < min_priv) return false;
    if (addr == 0x180 && priv == PRIV_S && ((mstatus >> 20) & 1u)) return false;  // TVM
    switch (addr) {
      case 0xF11: case 0xF12: case 0xF13: case 0xF14: case 0xF15: val = 0; return true;
      case 0x300: val = mstatus; return true;
      case 0x301: val = misa; return true;
      case 0x302: val = medeleg; return true;
      case 0x303: val = mideleg; return true;
      case 0x304: val = mie; return true;
      case 0x305: val = mtvec; return true;
      case 0x306: val = mcounteren; return true;
      case 0x30A: val = 0; return true;  // menvcfg (Priv v1.12 RW-0 WARL)
      case 0x310: val = mstatush; return true;
      case 0x31A: val = 0; return true;  // menvcfgh (Priv v1.12 RW-0 WARL)
      case 0x320: val = mcountinhibit; return true;
      case 0x340: val = mscratch; return true;
      case 0x341: val = mepc; return true;
      case 0x342: val = mcause; return true;
      case 0x343: val = mtval; return true;
      case 0x344: val = live_mip(); return true;
      case 0xB00: val = uint32_t(mcycle & 0xFFFFFFFFu); return true;
      case 0xB80: val = uint32_t(mcycle >> 32); return true;
      case 0xB02: val = uint32_t(minstret & 0xFFFFFFFFu); return true;
      case 0xB82: val = uint32_t(minstret >> 32); return true;
      case 0x100: val = mstatus & 0x000C0122u; return true;  // sstatus
      case 0x104: val = mie & mideleg; return true;          // sie
      case 0x105: val = stvec; return true;
      case 0x106: val = scounteren; return true;
      case 0x10A: val = senvcfg; return true;
      case 0x140: val = sscratch; return true;
      case 0x141: val = sepc; return true;
      case 0x142: val = scause; return true;
      case 0x143: val = stval; return true;
      case 0x144: val = live_mip() & mideleg; return true;   // sip
      case 0x180: val = satp; return true;
      case 0xC00: case 0xC80:
        if (priv < PRIV_M && !((mcounteren >> 0) & 1u)) return false;
        if (priv == PRIV_U && !((scounteren >> 0) & 1u)) return false;
        val = (addr == 0xC00) ? uint32_t(mcycle) : uint32_t(mcycle >> 32); return true;
      case 0xC01: case 0xC81:
        if (priv < PRIV_M && !((mcounteren >> 1) & 1u)) return false;
        if (priv == PRIV_U && !((scounteren >> 1) & 1u)) return false;
        val = (addr == 0xC01) ? uint32_t(mtime) : uint32_t(mtime >> 32); return true;
      case 0xC02: case 0xC82:
        if (priv < PRIV_M && !((mcounteren >> 2) & 1u)) return false;
        if (priv == PRIV_U && !((scounteren >> 2) & 1u)) return false;
        val = (addr == 0xC02) ? uint32_t(minstret) : uint32_t(minstret >> 32); return true;
      default:
        // 0 implemented PMP entries (Priv v1.12 §3.7.1 read-only-zero WARL)
        if (addr >= 0x3A0 && addr <= 0x3A3) { val = 0; return true; }
        if (addr >= 0x3B0 && addr <= 0x3BF) { val = 0; return true; }
        if (addr >= 0x323 && addr <= 0x33F) { val = 0; return true; }  // mhpmevent
        if (addr >= 0xB03 && addr <= 0xB1F) { val = 0; return true; }  // mhpmcounter
        if (addr >= 0xB83 && addr <= 0xB9F) { val = 0; return true; }  // mhpmcounterh
        if (priv == PRIV_M && ((addr >= 0xC03 && addr <= 0xC1F) || (addr >= 0xC83 && addr <= 0xC9F))) {
          val = 0; return true;  // hpmcounter/h in M-mode
        }
        return false;
    }
  }

  bool csr_write(uint16_t addr, uint32_t val) {
    if (((addr >> 10) & 3u) == 3u) return false;  // Read-only CSR
    uint8_t min_priv = uint8_t((addr >> 8) & 3u);
    if (priv < min_priv) return false;
    if (addr == 0x180 && priv == PRIV_S && ((mstatus >> 20) & 1u)) return false;  // TVM
    switch (addr) {
      case 0x300: {
        uint32_t next = (mstatus & ~0x007E19AAu) | (val & 0x007E19AAu);
        if (((next >> 11) & 3u) == 2u) next = (next & ~(3u << 11));  // Illegal MPP=2 -> U
        mstatus = next;
        return true;
      }
      case 0x301: return true;  // misa WARL
      case 0x302: medeleg = val & 0x0000B3FFu; return true;
      case 0x303: mideleg = val & 0x00000222u; return true;
      case 0x304: mie = val & 0x00000AAAu; return true;
      case 0x305: mtvec = val & ~2u; return true;
      case 0x306: mcounteren = val & 7u; return true;
      case 0x30A: return true;  // menvcfg WARL
      case 0x310: mstatush = 0; return true;
      case 0x31A: return true;  // menvcfgh WARL
      case 0x320: mcountinhibit = val & 5u; return true;
      case 0x340: mscratch = val; return true;
      case 0x341: mepc = val & ~(enable_rvc ? 1u : 3u); return true;
      case 0x342: mcause = val; return true;
      case 0x343: mtval = val; return true;
      case 0x344: mip = (mip & ~0x222u) | (val & 0x222u); return true;
      case 0xB00: mcycle = (mcycle & 0xFFFFFFFF00000000ULL) | val; return true;
      case 0xB80: mcycle = (mcycle & 0x00000000FFFFFFFFULL) | (uint64_t(val) << 32); return true;
      case 0xB02: minstret = (minstret & 0xFFFFFFFF00000000ULL) | val; return true;
      case 0xB82: minstret = (minstret & 0x00000000FFFFFFFFULL) | (uint64_t(val) << 32); return true;
      case 0x100: mstatus = (mstatus & ~0x000C0122u) | (val & 0x000C0122u); return true;
      case 0x104: mie = (mie & ~mideleg) | (val & mideleg); return true;
      case 0x105: stvec = val & ~2u; return true;
      case 0x106: scounteren = val & 7u; return true;
      case 0x10A: senvcfg = 0; return true;
      case 0x140: sscratch = val; return true;
      case 0x141: sepc = val & ~(enable_rvc ? 1u : 3u); return true;
      case 0x142: scause = val; return true;
      case 0x143: stval = val; return true;
      case 0x144: mip = (mip & ~(0x2u & mideleg)) | (val & 0x2u & mideleg); return true;  // Only SSIP writable via sip
      case 0x180: satp = val; return true;
      default:
        if (addr >= 0x3A0 && addr <= 0x3A3) return true;  // 0-PMP WARL
        if (addr >= 0x3B0 && addr <= 0x3BF) return true;  // 0-PMP WARL
        if (addr >= 0x323 && addr <= 0x33F) return true;
        if (addr >= 0xB03 && addr <= 0xB1F) return true;
        if (addr >= 0xB83 && addr <= 0xB9F) return true;
        return false;
    }
  }

  // Execute exactly one architectural instruction (or take one pending interrupt)
  RvfiCommit step(bool allow_irq = true) {
    RvfiCommit rec{};
    rec.valid    = true;
    rec.order    = minstret;
    rec.mode     = priv;
    rec.pc_rdata = pc;

    if (!((mcountinhibit >> 0) & 1u)) mcycle++;

    // 1. Check pending interrupts
    if (allow_irq) {
      uint32_t irq_cause = 0;
      bool irq_to_s = false;
      if (check_pending_irq(irq_cause, irq_to_s)) {
        take_trap(irq_cause, 0, true, rec);
        return rec;
      }
    }

    // 2. Instruction fetch (supports 16-bit RVC and cross-page 32-bit fetch!)
    if ((pc & 1u) != 0 || (!enable_rvc && (pc & 3u) != 0)) {
      take_trap(EXC_INSN_MISALIGNED, pc, false, rec);
      return rec;
    }

    uint32_t pa_lo = 0, fexc = 0;
    if (!translate(pc, ACC_FETCH, pa_lo, fexc)) {
      take_trap(fexc, pc, false, rec);
      return rec;
    }
    uint32_t lo16 = 0;
    if (!phys_read(pa_lo, 2, lo16)) {
      take_trap(EXC_INSN_ACCESS_FAULT, pc, false, rec);
      return rec;
    }

    uint32_t raw_insn = lo16 & 0xFFFFu;
    uint32_t insn = 0;
    uint32_t ilen = 4;

    if ((raw_insn & 3u) != 3u) {
      if (!enable_rvc) {
        rec.insn = raw_insn;
        take_trap(EXC_ILLEGAL_INSN, raw_insn, false, rec);
        return rec;
      }
      ilen = 2;
      insn = expand_rvc(uint16_t(raw_insn));
      rec.insn = raw_insn;
      if (insn == 0) {
        take_trap(EXC_ILLEGAL_INSN, raw_insn, false, rec);
        return rec;
      }
    } else {
      uint32_t pa_hi = 0;
      if (!translate(pc + 2u, ACC_FETCH, pa_hi, fexc)) {
        take_trap(fexc, pc + 2u, false, rec);  // Exact cross-page mtval = pc + 2!
        return rec;
      }
      uint32_t hi16 = 0;
      if (!phys_read(pa_hi, 2, hi16)) {
        take_trap(EXC_INSN_ACCESS_FAULT, pc + 2u, false, rec);
        return rec;
      }
      insn = (lo16 & 0xFFFFu) | ((hi16 & 0xFFFFu) << 16);
      rec.insn = insn;
    }

    // 3. Decode & Execute
    uint32_t opc = insn & 0x7Fu;
    uint32_t rd  = (insn >> 7) & 0x1Fu;
    uint32_t f3  = (insn >> 12) & 0x7u;
    uint32_t rs1 = (insn >> 15) & 0x1Fu;
    uint32_t rs2 = (insn >> 20) & 0x1Fu;
    uint32_t f7  = (insn >> 25) & 0x7Fu;
    uint32_t next_pc = pc + ilen;

    auto sign_ext = [](uint32_t v, int bits) -> uint32_t {
      uint32_t m = 1u << (bits - 1);
      return (v ^ m) - m;
    };
    auto imm_i = [&]() { return sign_ext(insn >> 20, 12); };
    auto imm_s = [&]() { return sign_ext(((insn >> 25) << 5) | ((insn >> 7) & 0x1Fu), 12); };
    auto imm_b = [&]() {
      uint32_t v = (((insn >> 31) & 1u) << 12) | (((insn >> 7) & 1u) << 11) |
                   (((insn >> 25) & 0x3Fu) << 5) | (((insn >> 8) & 0xFu) << 1);
      return sign_ext(v, 13);
    };
    auto imm_j = [&]() {
      uint32_t v = (((insn >> 31) & 1u) << 20) | (((insn >> 12) & 0xFFu) << 12) |
                   (((insn >> 20) & 1u) << 11) | (((insn >> 21) & 0x3FFu) << 1);
      return sign_ext(v, 21);
    };
    auto write_rd = [&](uint32_t val) {
      rec.rd_addr = uint8_t(rd);
      if (rd != 0) { x[rd] = val; rec.rd_wdata = val; }
    };
    auto read_rs1 = [&]() -> uint32_t { rec.rs1_addr = uint8_t(rs1); rec.rs1_rdata = x[rs1]; return x[rs1]; };
    auto read_rs2 = [&]() -> uint32_t { rec.rs2_addr = uint8_t(rs2); rec.rs2_rdata = x[rs2]; return x[rs2]; };
    auto illegal  = [&]() { take_trap(EXC_ILLEGAL_INSN, rec.insn, false, rec); return rec; };

    switch (opc) {
      case 0x37:  // LUI
        write_rd(insn & 0xFFFFF000u);
        break;
      case 0x17:  // AUIPC
        write_rd(pc + (insn & 0xFFFFF000u));
        break;
      case 0x6F: {  // JAL
        uint32_t tgt = pc + imm_j();
        if (!enable_rvc && (tgt & 3u) != 0) { take_trap(EXC_INSN_MISALIGNED, tgt, false, rec); return rec; }
        write_rd(next_pc);
        next_pc = tgt;
        break;
      }
      case 0x67: {  // JALR
        if (f3 != 0) return illegal();
        uint32_t tgt = (read_rs1() + imm_i()) & ~1u;
        if (!enable_rvc && (tgt & 3u) != 0) { take_trap(EXC_INSN_MISALIGNED, tgt, false, rec); return rec; }
        write_rd(next_pc);
        next_pc = tgt;
        break;
      }
      case 0x63: {  // BRANCH
        uint32_t a = read_rs1(), b = read_rs2();
        bool taken = false;
        switch (f3) {
          case 0: taken = (a == b); break;
          case 1: taken = (a != b); break;
          case 4: taken = (int32_t(a) <  int32_t(b)); break;
          case 5: taken = (int32_t(a) >= int32_t(b)); break;
          case 6: taken = (a <  b); break;
          case 7: taken = (a >= b); break;
          default: return illegal();
        }
        if (taken) {
          uint32_t tgt = pc + imm_b();
          if (!enable_rvc && (tgt & 3u) != 0) { take_trap(EXC_INSN_MISALIGNED, tgt, false, rec); return rec; }
          next_pc = tgt;
        }
        break;
      }
      case 0x03: {  // LOAD
        uint32_t va = read_rs1() + imm_i();
        uint8_t sz = (f3 == 0 || f3 == 4) ? 1 : (f3 == 1 || f3 == 5) ? 2 : (f3 == 2) ? 4 : 0;
        if (sz == 0) return illegal();
        if ((va & (sz - 1u)) != 0) { take_trap(EXC_LOAD_MISALIGNED, va, false, rec); return rec; }
        uint32_t pa = 0, lexc = 0;
        if (!translate(va, ACC_LOAD, pa, lexc)) { take_trap(lexc, va, false, rec); return rec; }
        uint32_t raw = 0;
        if (!phys_read(pa, sz, raw)) { take_trap(EXC_LOAD_ACCESS_FAULT, va, false, rec); return rec; }
        uint32_t res = raw;
        if (f3 == 0) res = sign_ext(raw & 0xFFu, 8);
        else if (f3 == 1) res = sign_ext(raw & 0xFFFFu, 16);
        else if (f3 == 4) res = raw & 0xFFu;
        else if (f3 == 5) res = raw & 0xFFFFu;
        rec.mem_addr  = va;
        rec.mem_rmask = uint8_t((1u << sz) - 1u);
        rec.mem_rdata = raw;
        write_rd(res);
        break;
      }
      case 0x23: {  // STORE
        uint32_t va = read_rs1() + imm_s();
        uint32_t val = read_rs2();
        uint8_t sz = (f3 == 0) ? 1 : (f3 == 1) ? 2 : (f3 == 2) ? 4 : 0;
        if (sz == 0) return illegal();
        if ((va & (sz - 1u)) != 0) { take_trap(EXC_STORE_MISALIGNED, va, false, rec); return rec; }
        uint32_t pa = 0, sexc = 0;
        if (!translate(va, ACC_STORE, pa, sexc)) { take_trap(sexc, va, false, rec); return rec; }
        if (!phys_write(pa, sz, val)) { take_trap(EXC_STORE_ACCESS_FAULT, va, false, rec); return rec; }
        if (resv_valid && (pa >> 2) == (resv_paddr >> 2)) resv_valid = false;
        rec.mem_addr  = va;
        rec.mem_wmask = uint8_t((1u << sz) - 1u);
        rec.mem_wdata = val;
        break;
      }
      case 0x13: {  // OP-IMM
        uint32_t a = read_rs1(), im = imm_i();
        uint32_t sh = im & 0x1Fu;
        uint32_t res = 0;
        switch (f3) {
          case 0: res = a + im; break;
          case 2: res = (int32_t(a) < int32_t(im)) ? 1u : 0u; break;
          case 3: res = (a < im) ? 1u : 0u; break;
          case 4: res = a ^ im; break;
          case 6: res = a | im; break;
          case 7: res = a & im; break;
          case 1: if (f7 != 0x00) return illegal(); res = a << sh; break;
          case 5:
            if (f7 == 0x00) res = a >> sh;
            else if (f7 == 0x20) res = uint32_t(int32_t(a) >> sh);
            else return illegal();
            break;
        }
        write_rd(res);
        break;
      }
      case 0x33: {  // OP + M-EXT
        uint32_t a = read_rs1(), b = read_rs2();
        uint32_t res = 0;
        if (f7 == 0x01) {
          switch (f3) {
            case 0: res = a * b; break;
            case 1: res = uint32_t((int64_t(int32_t(a)) * int64_t(int32_t(b))) >> 32); break;
            case 2: res = uint32_t((int64_t(int32_t(a)) * int64_t(uint64_t(b))) >> 32); break;
            case 3: res = uint32_t((uint64_t(a) * uint64_t(b)) >> 32); break;
            case 4:
              if (b == 0) res = 0xFFFFFFFFu;
              else if (a == 0x80000000u && b == 0xFFFFFFFFu) res = 0x80000000u;
              else res = uint32_t(int32_t(a) / int32_t(b));
              break;
            case 5: res = (b == 0) ? 0xFFFFFFFFu : (a / b); break;
            case 6:
              if (b == 0) res = a;
              else if (a == 0x80000000u && b == 0xFFFFFFFFu) res = 0;
              else res = uint32_t(int32_t(a) % int32_t(b));
              break;
            case 7: res = (b == 0) ? a : (a % b); break;
          }
        } else {
          uint32_t sh = b & 0x1Fu;
          if (f7 == 0x00) {
            switch (f3) {
              case 0: res = a + b; break;
              case 1: res = a << sh; break;
              case 2: res = (int32_t(a) < int32_t(b)) ? 1u : 0u; break;
              case 3: res = (a < b) ? 1u : 0u; break;
              case 4: res = a ^ b; break;
              case 5: res = a >> sh; break;
              case 6: res = a | b; break;
              case 7: res = a & b; break;
            }
          } else if (f7 == 0x20 && f3 == 0) {
            res = a - b;
          } else if (f7 == 0x20 && f3 == 5) {
            res = uint32_t(int32_t(a) >> sh);
          } else {
            return illegal();
          }
        }
        write_rd(res);
        break;
      }
      case 0x0F:  // FENCE / FENCE.I
        if (f3 != 0 && f3 != 1) return illegal();
        break;
      case 0x2F: {  // RV32A (LR.W / SC.W / AMO*.W)
        if (f3 != 2) return illegal();
        uint32_t f5 = f7 >> 2;
        uint32_t va = read_rs1();
        uint32_t val2 = read_rs2();
        if ((va & 3u) != 0) {
          take_trap((f5 == 0x02) ? EXC_LOAD_MISALIGNED : EXC_STORE_MISALIGNED, va, false, rec);
          return rec;
        }
        uint32_t pa = 0, aexc = 0;
        AccessType atype = (f5 == 0x02) ? ACC_LOAD : ACC_STORE;
        if (!translate(va, atype, pa, aexc)) { take_trap(aexc, va, false, rec); return rec; }
        if (f5 == 0x02) {  // LR.W
          if (rs2 != 0) return illegal();
          uint32_t loaded = 0;
          if (!phys_read(pa, 4, loaded)) { take_trap(EXC_LOAD_ACCESS_FAULT, va, false, rec); return rec; }
          resv_valid = true;
          resv_paddr = pa;
          rec.mem_addr = va; rec.mem_rmask = 0xF; rec.mem_rdata = loaded;
          write_rd(loaded);
        } else if (f5 == 0x03) {  // SC.W
          bool ok = resv_valid && (resv_paddr == pa);
          resv_valid = false;
          if (ok) {
            if (!phys_write(pa, 4, val2)) { take_trap(EXC_STORE_ACCESS_FAULT, va, false, rec); return rec; }
            rec.mem_addr = va; rec.mem_wmask = 0xF; rec.mem_wdata = val2;
            write_rd(0);
          } else {
            write_rd(1);
          }
        } else {
          uint32_t oldv = 0;
          if (!phys_read(pa, 4, oldv)) { take_trap(EXC_STORE_ACCESS_FAULT, va, false, rec); return rec; }
          uint32_t newv = 0;
          switch (f5) {
            case 0x01: newv = val2; break;                                           // AMOSWAP
            case 0x00: newv = oldv + val2; break;                                    // AMOADD
            case 0x04: newv = oldv ^ val2; break;                                    // AMOXOR
            case 0x0C: newv = oldv & val2; break;                                    // AMOAND
            case 0x08: newv = oldv | val2; break;                                    // AMOOR
            case 0x10: newv = (int32_t(oldv) < int32_t(val2)) ? oldv : val2; break;  // AMOMIN
            case 0x14: newv = (int32_t(oldv) > int32_t(val2)) ? oldv : val2; break;  // AMOMAX
            case 0x18: newv = (oldv < val2) ? oldv : val2; break;                    // AMOMINU
            case 0x1C: newv = (oldv > val2) ? oldv : val2; break;                    // AMOMAXU
            default: return illegal();
          }
          if (!phys_write(pa, 4, newv)) { take_trap(EXC_STORE_ACCESS_FAULT, va, false, rec); return rec; }
          if (resv_valid && (pa >> 2) == (resv_paddr >> 2)) resv_valid = false;
          rec.mem_addr = va; rec.mem_rmask = 0xF; rec.mem_wmask = 0xF;
          rec.mem_rdata = oldv; rec.mem_wdata = newv;
          write_rd(oldv);
        }
        break;
      }
      case 0x73: {  // SYSTEM & CSR
        if (f3 == 0) {
          if (insn == 0x00000073u) {  // ECALL
            uint32_t ec = (priv == PRIV_U) ? EXC_ECALL_U : (priv == PRIV_S) ? EXC_ECALL_S : EXC_ECALL_M;
            take_trap(ec, 0, false, rec);
            return rec;
          } else if (insn == 0x00100073u) {  // EBREAK
            take_trap(EXC_BREAKPOINT, pc, false, rec);
            return rec;
          } else if (insn == 0x30200073u) {  // MRET
            if (priv != PRIV_M) return illegal();
            resv_valid = false;
            uint8_t mpp = uint8_t((mstatus >> 11) & 3u);
            uint32_t mpie = (mstatus >> 7) & 1u;
            mstatus = (mstatus & ~((3u << 11) | (1u << 7) | (1u << 3))) | (1u << 7) | (mpie << 3);
            if (mpp != PRIV_M) mstatus &= ~(1u << 17);  // Clear MPRV per Priv 1.12!
            priv = mpp;
            next_pc = mepc;
          } else if (insn == 0x10200073u) {  // SRET
            if (priv < PRIV_S || (priv == PRIV_S && ((mstatus >> 22) & 1u))) return illegal();  // TSR
            resv_valid = false;
            uint8_t spp = uint8_t((mstatus >> 8) & 1u);
            uint32_t spie = (mstatus >> 5) & 1u;
            mstatus = (mstatus & ~((1u << 8) | (1u << 5) | (1u << 1) | (1u << 17))) | (1u << 5) | (spie << 1);
            priv = spp;
            next_pc = sepc;
          } else if (insn == 0x10500073u) {  // WFI
            if (priv < PRIV_M && ((mstatus >> 21) & 1u)) return illegal();  // TW
          } else if (f7 == 0x09 && rd == 0) {  // SFENCE.VMA
            if (priv < PRIV_S || (priv == PRIV_S && ((mstatus >> 20) & 1u))) return illegal();  // TVM
          } else {
            return illegal();
          }
        } else if (f3 != 4) {
          uint16_t csr_addr = uint16_t(insn >> 20);
          bool is_imm = (f3 & 4u) != 0;
          uint32_t src = is_imm ? rs1 : read_rs1();
          uint32_t oldv = 0;
          if (!csr_read(csr_addr, oldv)) return illegal();
          bool do_write = ((f3 & 3u) == 1u) || (rs1 != 0);
          bool wrote_minstret = false;
          if (do_write) {
            // Priv v1.12 §3.1.9: RMW on mip uses software-writable mip only (excludes irq_seip pin)
            uint32_t rmw_base = (csr_addr == 0x344u) ? (mip & 0x222u) : oldv;
            uint32_t newv = ((f3 & 3u) == 1u) ? src : ((f3 & 3u) == 2u) ? (rmw_base | src) : (rmw_base & ~src);
            if (!csr_write(csr_addr, newv)) return illegal();
            if (csr_addr == 0xB02u || csr_addr == 0xB82u) wrote_minstret = true;
          }
          write_rd(oldv);
          if (wrote_minstret) {
            rec.pc_wdata = next_pc;
            pc = next_pc;
            return rec;
          }
        } else {
          return illegal();
        }
        break;
      }
      default:
        return illegal();
    }

    if (!((mcountinhibit >> 2) & 1u)) minstret++;
    rec.pc_wdata = next_pc;
    pc = next_pc;
    return rec;
  }
};

}  // namespace corekernel
