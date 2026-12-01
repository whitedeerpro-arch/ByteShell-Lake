# CoreKernel-O2 Quantitative Microarchitecture Ablation Report

> Authoritative machine-readable data: [ablation_bpu_tlb.json](../../results/catalog/ablation_bpu_tlb.json) | Visualization: [ablation_bpu_tlb.png](../../results/plots/ablation_bpu_tlb.png).
> All full-chip measurements were collected on **cycle-accurate post-`CK-011` RTL** (`soc_sim_wrap` / Verilator `-O3`, 64-bit Burst RAM, OpenSBI v0.5 + Linux 5.0.0 Sv32 kernel).

---

## 1. Sv32 MMU / TLB Ablation (Direct Benchmark vs. Astra `BV18Y1RzMEUG`)

Astra's Bilibili video (`BV18Y1RzMEUG`) highlighted that adding a tiny **16-byte MMU cache** dramatically accelerates Linux Sv32 execution by eliminating redundant 2-level page-table walks. To quantify this rigorously on a **2-Wide Out-of-Order** processor with hardware coherent Sv32 PTW (SQ-snoop + D$-backed walks), we parameterized `ITLB_ENTRIES` and `DTLB_ENTRIES` in `core_tlb.sv` and ran the exact same **3,000,000-instruction real OpenSBI + Linux 5.0.0 Sv32 boot window** (`~2.82M` instructions under active `satp.MODE=1` virtual memory):

| Config (`iTLB / dTLB`) | Total Cycles | Retired Insns | Effective IPC | Speedup vs. `(0, 0)` | Hardware PTW Busy Cycles | PTW Overhead (%) | I$ Misses | D$ Misses |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **`(0, 0)` Uncached Bypass** | `12,689,665` | `3,000,000` | `0.2364` | **`1.00×`** | `12,135,212` | **`95.63%`** | `32,338` | `77,277` |
| **`(2, 2)` Minimal 2-Entry** | `4,676,453` | `3,000,000` | `0.6415` | **`2.71×`** | `87` *(D-side)* | `< 0.01%` | `37,528` | `77,388` |
| **`(4, 4)` 16B-Class Sweet Spot** | `4,547,638` | `3,000,000` | `0.6597` | **`2.79×`** | `87` | `< 0.01%` | `37,458` | `77,285` |
| **`(8, 16)` CoreKernel-O2 Default** | **`4,547,610`** | `3,000,000` | **`0.6597`** | **`2.79×`** | `87` | `< 0.01%` | `37,461` | `77,283` |

### Architectural Takeaways
1. **Without a TLB (`0/0`), PTW completely dominates execution (`95.63%` of cycles)**: even on a 2-Wide OoO core, uncached Sv32 translation throttles IPC down to `0.2364`.
2. **Confirming Astra's sweet spot**: Moving from `(0,0)` to just `(4,4)` (fully-associative 4-entry iTLB + 4-entry dTLB with 4 MiB superpage / megapage support) yields **`2.79×` speedup** and captures **99.999%** of `(8,16)` early-kernel boot performance (because Linux maps the linear kernel region with 4 MiB Sv32 megapages).
3. **Why `CoreKernel-O2` still keeps `(8, 16)` by default**: Once Linux finishes boot and enters multi-process user space (`init` / BusyBox `sh` / `uname` / `cat /proc/cpuinfo` with 4 KiB user pages + kernel syscalls + ASID switching), `(8,16)` prevents thrashing across user text/stack/heap + kernel trampoline pages at a tiny SKY130A area cost (`~28 kµm²`).

---

## 2. Branch Predictor (BPU) Ablation — Standalone Trace + Full-Chip RTL

### A. Standalone Block A Predictor Hierarchy Ablation (Cycle-Accurate Verilator BPU Bench)

Evaluated via `dv/unit/bpu/bpu_trace_bench.cpp` on both a **6-workload synthetic stress trace** (`84,820` CFIs: alternating branches, periodic loops, correlated history, nested call/ret, indirect jump tables) and a **real Linux 5.0.0 boot trace** (`250,000` CFIs extracted from `Rv32Iss` -> `build/iss/linux_cfi_trace.txt`):

| Predictor Stage Enabled | Synthetic Stress MPKI | Synthetic Δ MPKI | Real Linux 5.0 250k-CFI MPKI | Linux Accuracy (%) | Linux Δ MPKI |
|---|---:|---:|---:|---:|---:|
| `s1` uBTB only (16-entry FA) | `85.10` | baseline | `11.27` | `93.24%` | baseline |
| `+ s2` FTB (32-2w) + RAS (8-entry) | `68.57` | `-19.4%` | `7.75` | `95.35%` | `-31.2%` |
| `+ s2/s3` TAGE (`512B + 4×128 {8,16,36,80}` on 4×1KB OpenRAM) | `43.82` | `-48.5%` | `7.44` | `95.54%` | `-34.0%` |
| `+ s3` Loop (16-entry) + GEHL SC (3 tables) | `37.25` | `-56.2%` | `7.44` | `95.54%` | `-34.0%` |
| **`+ s3` ITTAGE (3×32 indirect)** *(Full `BPU_PROFILE=1`)* | **`32.40`** | **`-61.9%`** | **`7.46`** *(ind. mispreds `409 → 328`, **`-20%`**)* | **`95.53%`** | **`-33.8%`** |

### B. Full-Chip RTL End-to-End BPU Ablation (`BPU_PROFILE=0` Lite vs. `BPU_PROFILE=1` Full)

| Workload | Profile | Cycles | Retired | IPC | Branch Acc (%) | Mispreds | MPKI | `s2` Overrides | `s3` Overrides |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **`ooo_stress.elf`** (19.2k insns) | `BPU_PROFILE=0` (Lite) | `19,788` | `19,226` | `0.9716` | `83.60%` | `538` | `27.98` | `0` | `0` |
| **`ooo_stress.elf`** (19.2k insns) | `BPU_PROFILE=1` (Full) | `20,883` | `19,226` | `0.9207` | `83.19%` | `551` | `28.66` | `470` | `87` |
| **Linux 5.0 Sv32 (3.0M insns)** | `BPU_PROFILE=0` (Lite) | `4,583,645` | `3,000,000` | `0.6545` | `91.40%` | `53,231` | `17.74` | `0` | `0` |
| **Linux 5.0 Sv32 (3.0M insns)** | **`BPU_PROFILE=1` (Full)** | **`4,547,610`** | `3,000,000` | **`0.6597`** | **`94.05%`** | **`36,683`** | **`12.23`** | `26,013` | `8,536` |

### Architectural Takeaways & Honest Trade-Off Analysis
1. **On real Linux 5.0 kernel code (3M insns)**, `BPU_PROFILE=1` (`uBTB + FTB + TAGE-SC-L + ITTAGE + RAS`) cuts total branch mispredictions by **`-31.1%`** (`53,231 → 36,683`), improves accuracy by **`+2.65%`** (`91.40% → 94.05%`), and lowers MPKI by **`-5.51`** (`17.74 → 12.23`), driven by `26,013` s2 overrides and `8,536` s3 TAGE-SC-L/ITTAGE overrides.
2. **Why `BPU_PROFILE=1`'s net cycle speedup on 3M Linux (`-36k` cycles) is smaller than the raw mispredict reduction (~130k cycles saved), and why `BPU_PROFILE=0` is slightly faster on tiny 19k-insn `ooo_stress`**:
   - To guarantee zero stale-fetch hazards when `s2`/`s3` overrides a mid-flight FTQ entry (`CK-007`), `core_ftq.sv` conservatively holds `ifu_req_valid_o` on `BPU_PROFILE=1` until `s2`/`s3` finishes verifying that block (adding 1–2 front-end bubbles on cold taken redirects, whereas `BPU_PROFILE=0` releases immediately at `s1` with 0 bubbles).
   - **Next-generation improvement**: Adding a tag-indexed speculative-squash ID between FTQ and IFU/IBuf would let `BPU_PROFILE=1` release at `s1` with 0 bubbles (matching `BPU_PROFILE=0` latency) while retaining the full **`-31.1%` mispredict reduction**, unlocking the entire `+3–5%` IPC upside of TAGE-SC-L + ITTAGE!

![CoreKernel-O2 BPU & TLB Ablations](../../results/plots/ablation_bpu_tlb.png)
