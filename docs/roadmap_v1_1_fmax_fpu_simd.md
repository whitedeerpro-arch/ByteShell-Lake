# CoreKernel-O2 v1.1 Roadmap: SKY130A Fmax Uplift, Custom Stdcells & Optional FPU/SIMD Survey

> **Scope Discipline**: `CoreKernel-O2 v1.0` (`RV32IMAC_Zicsr_Zifencei` + `M/S/U` + `Sv32`) remains **100% frozen** (passing 8M-insn lockstep RVFI Diff-Test, full 55.9M-insn Linux 5.0 + BusyBox interactive shell boot, and 4-state Synopsys VCS `x_errs=0`). This document records the completed read-only survey and concrete engineering plan for **v1.1**.

---

## 1. SKY130A PDK Baseline & Root Cause of Full-Chip Fmax

### 1.1 Installed Local PDK Inventory
- Installed in `${PDK_ROOT}/sky130A/libs.ref/`: **`sky130_fd_sc_hd`** (`unithd` 8-track, `2.72 µm` row height), `sky130_fd_sc_hvl`, `sky130_sram_macros` (`2 KB` & `1 KB` 1RW1R OpenRAM).
- **Not installed locally**: `sky130_fd_sc_hs` (11-track `3.33 µm`), `hdll`, `ms`, `ls`, `lp`.
- **Measured `sky130_fd_sc_hd` Delays** (extracted directly from installed TT `25°C/1.80V` & SS `100°C/1.60V` `.lib`):

| Cell | Area (µm²) | Load | TT Delay (ps) | SS Delay (ps) | Engineering Implication |
|---|---:|---|---:|---:|---|
| `inv_1` (FO4) | `3.75` | `4× Cin` | `77.3` | `155.4` | ~2.01× SS/TT slowdown |
| `inv_2` (FO4) | `3.75` | `4× Cin` | `76.7` | `159.7` | Same area as `inv_1`, 2× drive |
| `buf_1 / buf_2 / buf_4 / buf_8` | `3.75–15.01` | `17.8 fF` | `183 / 153 / 144 / 116` | `351 / 312 / 287 / 234` | `buf_1` degrades to `0.85–1.27 ns` SS at fanout 16 |
| `maj3_2` | `11.26` | `17.8 fF` | `298` | **`635`** | Yosys `$alu` ripple-carry cell (`718 ps/bit` in `core_mdu`) |
| `dfxtp_1` / `dfxtp_2` (`clk→Q + tsu`) | `20.02 / 21.27` | `17.8 fF` | `517 / 481` | **`1100 / 1052`** | `dfxtp_2` saves `48 ps` SS for +6% area |
| `dfrtp_1` (`clk→Q + tsu`) | `25.02` | `17.8 fF` | `547` | **`1192`** | `+140 ps` SS slower & `+25%` larger than `dfxtp_2` |

### 1.2 Exact Gate-Level Attribution of Full-Chip Critical Paths (`core_cpu_asic_top`, `257,870` cells + 8 OpenRAMs)
Current post-synthesis 3-corner OpenSTA baseline (`T=10.0 ns`, `0` DRC-excluded cells): **SS = `31.4 MHz` (`31.87 ns`, WNS `-21.87 ns`)**, **TT = `60.1 MHz` (`16.64 ns`)**, **FF = `95.4 MHz` (`10.49 ns`)**, Hold MET across all corners.

1. **Path #1 (`31.43 ns` SS / `-6.64 ns` TT)**: `ex0_uop_q.ftq_idx` → `core_ftq` 16:1 PC/pred-target mux → `ex0_pc` + `core_bru` → `br_redir_o.mispred` (465 sinks) → **11-deep linear `buf_1/buf_2` ABC daisy-chain (`+7.71 ns` SS!)** → `core_ftq` recover + `core_bpu` 80-bit barrel shift & `fh_from_ghr` → BPU state FF.
2. **Paths #2 & #3 (`31.48 ns` / `31.27 ns` SS)**: `ex0_rs1_q / ex0_rs2_q` → `core_bru` compare → `br_redir_o.mispred` (704 sinks) → **12-deep linear `buf_1` ABC daisy-chain (`+12.94 ns` = 41% of entire path!)** → `fh_from_ghr` → TAGE `tbl_valid_q[128:1]` (`3× mux4_2 = +3.0 ns`) → `p1_valid_q`.
3. **Arithmetic Path (`core_mdu` = `47.6 MHz` post-GRT SS / `59.7 MHz` post-synth SS)**: **20 consecutive `sky130_fd_sc_hd__maj3_2` ripple-carry cells** (`14.4 ns` SS) inside `mul_final` / restoring divider / `core_bru` target adder.

---

## 2. Three-Stage v1.1 Fmax Optimization & Custom Cell Plan

| Stage | Concrete Actions | Target Bottleneck Eliminated | Expected SS Fmax | Expected TT Fmax |
|---|---|---|---:|---:|
| **Baseline (v1.0)** | Current RTL + upgraded Yosys/ABC (`257.8k` cells, `2.08 mm²` + 8 OpenRAMs) | — | `31.4 MHz` *(post-synth)* | `60.1 MHz` |
| **Stage 1: Synth + 1-Cycle RTL Retime** | ① Replace ABC linear `buffer,-N,16` daisy-chain with OpenROAD balanced `buf_4/8/16` fanout trees (ban `buf_1` on high-fanout nets); ② Latch `ex0_pc_q`/`ex0_pred_tgt_q` in RF stage; ③ Pipeline `br_redir → core_bpu` recovery (`fh_from_ghr`/TAGE valid) by 1 cycle (`<1%` IPC cost); ④ Replicate `br_redir`/`trap_flush` drivers per block | Removes **`-14 to -18 ns` SS** (linear buffer chains + 67-level EX0→BPU super-path) | **`~65–75 MHz`** | **`~125–145 MHz`** |
| **Stage 2: Structural Prefix Adders & Flop Diet** | ① Reusable 32b/64b Brent-Kung / Kogge-Stone `core_prefix_adder` (5–6 levels vs 20-deep `maj3_2` ripple) in `core_alu`/`core_bru`/`core_mdu`/AGU; ② Shared 1-adder ALU + `core_ftq` single read-port mux + `dlclkp_2` row-banked ICG (`-160 kµm²`); ③ Bottom-up hashed incremental Yosys + 4-macro hierarchical OpenROAD (`-threads 4`) | Removes **`-8 to -13 ns` SS** on arithmetic + shrinks stdcells `~20%` | **`~95–115 MHz`** | **`~180–215 MHz`** |
| **Stage 3: Custom `unithd` Stdcells & RegFile Macro** | ① **Hardened `64×32b 6R3W/7R3W` RegFile Macro** (`core_prf`, cuts `184.6 kµm²` by ~3× and 64:1 read `3.0 → <1.2 ns` SS); ② **`sky130_ck_mbff4_dfxtp_2`** (4-bit shared-clock MBFF targeting 29,889 `dfxtp_1` → 4× fewer CTS sinks, `-160 kµm²`, `1100 → ~880 ps` SS); ③ **`sky130_ck_mux4_4`** (TG-MUX4, `0.75–1.28 ns → ~0.40 ns` SS across 4,670 instances); ④ **`sky130_ck_fa_fast` + `sky130_ck_comp42`** (mirror FA / 4:2 compressor for MDU & v1.1 FP32 FMA) | Breaks `sky130_fd_sc_hd` cell & CTS ceilings without leaving `unithd` row grid | **`~115–140+ MHz`** | **`~210–250+ MHz`** |

---

## 3. Parent Workspace FPU & SIMD IP Reuse Survey (Strictly Read-Only)

| Sibling Repo | Reusable Modules | Capabilities | Tool Audit | v1.1 Adaptation Strategy |
|---|---|---|---|---|
| **`../VSP/rtl/`** (`2,517 LOC`) | `simd_dynamic_alu`, `simd_partitioned_{addsub,compare,shifter}`, `simd_lane`, `simd_reduce` | Dynamic 32-bit **`4×8 / 2×16 / 1×32`** add/sub/shift/cmp/min/max, 8b saturating add/sub/avg/absdiff, `8×8→16/32` mul/MAC, `3:2 WADD`, `NCLIP`, tree reduce | `sv2v v0.0.11`: **PASS**; Verilator `-Wall`: **0 warnings!** | **Near drop-in** for v1.1 `ENABLE_SIMD` (`Zpn`-style Packed-SIMD): guard `initial $error`, inline `simd_pkg`, add `2×16→32` dot/MAC (`~35–50 kµm²` SKY130A). |
| **`../ip/FPU_PROJECT/`** (`13,119 LOC`) | `fpu_{add,mult,fma,div,sqrt,convert,compare}_unit_pipe`, `fpu_booth_radix4_compressor`, `fpu_lop`, `fpu_grs`, `fpu_round_inc`, `fpu_{recip,rsqrt}_seed_lut` | IEEE-754 **FP32 + FP64** (23 RVF/D ops, 5 rounding modes, full subnormals, exact residual FDIV/FSQRT; **no FP16**) | `sv2v v0.0.11`: **PASS**; Verilator `-Wall`: 232 warnings (5 `UNOPTFLAT`, 63 `WIDTH`, `$fatal` unguarded) | **Trim & refactor for `Zfinx` (FP32) + `Zhinx` (FP16)**: strip FP64 & **4× 53×53 multiplier bloat** down to **ONE shared 24×24 Booth FMA pipe** (shared by ADD/MUL/FMA + 1-context blocking FDIV/FSQRT + FP16 11×11), add 5e10m FP16 unpack/pack (`Zhinx` sign-extension), wire `fcsr.frm` for `RM_DYN`, clean `UNOPTFLAT`/lint, replace 256b `tag_mask` with 4-bit `br_dep_mask` (`~120–160 kµm²` SKY130A). |
| **`../FPGA_wave/rtl/`** | `fp32_pack_pred.v`, `pred_shift.v` | Pre-shift FP32 packer (`141 MHz` SKY130 STA) | Yosys + VCS verified | Algorithmic reference for fast FP32 normalization/packing. |

---

## 4. Zero-Breakage v1.1 Contract Plan (`ENABLE_ZFINX` / `ENABLE_ZHINX` / `ENABLE_SIMD`)

Because `Zfinx` (FP32), `Zhinx` (FP16), and Packed-SIMD all reuse architectural **`x0..x31`** and ordinary integer `LW/SW/LH/SH`:
- **Zero changes** required to **Block A (BPU/FTQ)**, **Block B (I$/IFU/IBuf)**, **Block D (TLB/PTW/D$/MemBlock)**, **Block E (Uncore)**, or **`rvfi_pkt_t`**!
- **Minimal parameter-gated additions** (compile out to 0 gates when disabled = `1'b0`):
  1. `rtl/inc/core_defs.svh`: Use the 2 free encodings in `fu_cat_e` (`3'd6 = FU_FPU`, `3'd7 = FU_SIMD`); route to existing `IQ_SEL_ALU1`; pack `{fmt[1:0], rm[2:0], fpu_sub[4:0]}` / SIMD mode into unused `imm[15:0]` (0 bit growth); add parameterized 3rd source `rs3/ps3` (only on `u_iq_alu1` + optional `7R3W` PRF port 6, or 2-cycle RF fetch for 0 PRF port growth) for FMA & accumulating SIMD MAC; add `logic [2:0] frm` to `csr_live_t` and `logic [4:0] fflags` to `cdb_wb_t`.
  2. `rtl/inc/core_csr_defs.svh` & `core_csr.sv`: Add `CSR_FFLAGS (0x001)`, `CSR_FRM (0x002)`, `CSR_FCSR (0x003)` (U-mode RW under `ENABLE_ZFINX`, keeping `misa.F = 0` and `mstatus.FS = 0` per RISC-V `Zfinx` v1.0 spec), plus in-order ROB-commit `comm_fflags_i[4:0]` accumulation.
  3. `core_midend_backend.sv` & `core_rob.sv`: Instantiate `core_fpu` and `core_simd` on Slot 1 (`EX1`), sharing `cdb_wb[1]` / `wkp_valid[1]` with the exact `busy_o` / `almost_done_o` arbitration already proven for `core_mdu`; store `fflags_q[0:31]` in `core_rob` under `ENABLE_ZFINX`.
  4. `dv/iss/rv32_iss.hpp`: Mirror `Zfinx`/`Zhinx`/Packed-SIMD instructions and `fcsr` for full lockstep RVFI diff-testing.
