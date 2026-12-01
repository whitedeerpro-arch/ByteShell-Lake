---
name: rv32-ooo-triple-tool-rtl
description: >-
  Use this skill when writing, debugging, verifying, or synthesizing
  CoreKernel-O2 SystemVerilog RTL across Verilator 4.028, sv2v + Yosys 0.38
  (SKY130A OpenRAM / LUT4), and Synopsys VCS 2018.09, or when running
  lockstep RVFI diff-tests and SKY130A OpenROAD PnR on this workstation.
---

# CoreKernel-O2 Triple-Tool RTL, RVFI Diff-Test & SKY130A Pitfall Playbook

## 1. Triple-Tool SystemVerilog Survival Rules (Verilator 4.028 + sv2v/Yosys 0.38 + VCS 2018.09)
- **Yosys 0.38 Packed Struct Corruption**: NEVER feed `$unit` `typedef struct packed` directly to `yosys read_verilog -sv` — Yosys 0.38 silently collapses struct ports/arrays to 1–2 bits. ALWAYS lower through `.tools/sv2v/sv2v` first (`syn/check_yosys.sh` handles this automatically).
- **Ubuntu 20.04 GLIBC 2.31**: Use **`sv2v v0.0.11`** (NOT `v0.0.13`, which requires `GLIBC 2.34`).
- **Synopsys VCS 2018.09 Gotchas**:
  - NEVER share a module-scope `integer i;` across `always_ff` and `always_comb` (`Error-[ICPD]`). ALWAYS declare loop-local `for (int i = 0; ...)` inside every procedural loop.
  - NEVER let a local `typedef enum` member shadow a global enum member in `core_defs.svh` (prefix local FSM states with `ST_*`).
  - ALWAYS pass `-LDFLAGS "-Wl,--no-as-needed"` on Ubuntu 20.04 so `libvcsnew.so` / `libvcsucli.so` link cleanly.
- **Verilator 4.028 Gotchas**:
  - Do NOT start a comment line with `// Verilator ...` (parsed as pragma); reword comments cleanly.
  - Keep `always_ff` free of blocking assignments (`BLKSEQ`) and guard SVA/assertions inside `` `ifndef SYNTHESIS ``.

## 2. SKY130A ASIC & OpenRAM Timing/Area Rules
- **OpenRAM Half-Cycle `negedge` Launch Rule**: `sky130_sram_{2kbyte,1kbyte}_1rw1r_*` launch `dout` on `negedge clk`. Register `dout0_o`/`dout1_o` immediately into `dfxtp` capture flops on `posedge clk` with **ZERO combinational logic** after SRAM outputs. Verify every SRAM-using block under `-DSIM_OPENRAM_NEGEDGE`.
- **Legacy SRAM Blacklist**: NEVER instantiate `sram_1rw1r_32_256_8_sky130` (broken LEF/LIB). Only use `sky130_sram_2kbyte_1rw1r_32x512_8` and `sky130_sram_1kbyte_1rw1r_32x256_8` via `rtl/sram/core_sram_1rw1r_wrap.sv`.
- **Unreset Payload Flops (`dfxtp` vs `dfrtp`)**: Only reset valid/state/pointer registers (`dfrtp`). Leave payload arrays (PRF, ROB payload, IQ/IBuf/FTQ/LQ/SQ data, cache tags/capture flops) unreset so Yosys maps them to `sky130_fd_sc_hd__dfxtp_*` (~19% smaller, ~14% faster).
- **OpenROAD PnR Signoff (adapted from `../simple_serdes_fork1/.agents/skills/sky130-openroad-mixed-signal-pnr`)**:
  - Filter `drc_exclude.cells` + problematic slow cells before Yosys `abc`; run `openroad -threads 1`.
  - Report multi-corner OpenSTA (`tt_025C_1v80`, `ss_100C_1v60`, `ff_n40C_1v95`) with explicit macro derates (since OpenRAM ships TT `.lib` only) and honest WNS/TNS/DRV/DRC/LVS numbers in `results/catalog/`.

## 3. OoO Microarchitecture Correctness Contracts (Proven via Lockstep RVFI Diff-Test)
- **`sq_empty_i` Deadlock Rule**: `sq_empty_i` for ROB-head serial ops MUST mean **zero committed (draining) stores pending**, NEVER "all speculative SQ entries empty" (younger speculative stores sit behind ROB head!).
- **2-Wide Allocator Slot Indexing**: When Slot 0 is non-load/store and Slot 1 IS load/store, Rename MUST assign Slot 1 `alloc_lq_idx_i[0]` / `alloc_sq_idx_i[0]` (tail), NOT `[1]` (tail+1).
- **Atomic / Serial Memory Ordering in `IQ_MEM`**: Enable `SERIAL_BARRIER=1` in `core_iq` (`core_age_select.barrier_mask_i`) plus a 1-cycle RF-stage barrier gate so younger OoO loads can NEVER bypass an older `SC.W`/`AMO*`/`FENCE*` before reservation/memory updates commit.
- **Sv32 Cross-Page & A/D Traps**: A 32-bit instruction split across `0x...FFE..0x...001` where the upper page faults MUST report `sepc/mepc = pc` and `stval/mtval = pc + 2` (`exc_hi_half=1`). S-mode executing a `U=1` page ALWAYS faults regardless of `sstatus.SUM`.
