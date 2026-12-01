#!/usr/bin/env python3
"""CoreKernel-O2 Quantitative BPU & MMU/TLB Ablation Harness + Plotter.

Benchmarks real RTL configurations on:
  1. BPU Profile Ablation: BPU_PROFILE=0 (Lite: uBTB+Bimodal+RAS) vs
     BPU_PROFILE=1 (Full: uBTB+FTB+TAGE-SC-L+ITTAGE+RAS) on ooo_stress.elf
     and a 5M-insn real OpenSBI + Linux 5.0 Sv32 kernel boot window.
  2. MMU/TLB Ablation (directly mirroring Astra BV18Y1RzMEUG's 16B MMU cache study):
     (ITLB, DTLB) in {(0,0) uncached, (2,2), (4,4) [16B-class], (8,16) [default]}
     on a 5M-insn real Linux 5.0 Sv32 kernel boot window.

Exports:
  - results/catalog/ablation_bpu_tlb.json
  - results/plots/ablation_bpu_tlb.png
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

REPO = Path(__file__).resolve().parent.parent
BUILD_VER = REPO / "build/verilator"
CAT_DIR = REPO / "results/catalog"
PLOT_DIR = REPO / "results/plots"

LINUX_ELF = REPO / "sw/linux/images/rv32ima_linux_busybox.elf"
LINUX_DTB = REPO / "sw/linux/images/qemu_virt_rv32.dtb"
OOO_ELF = REPO / "build/tests/ooo_stress.elf"


def ensure_sim(name: str, gflags: str) -> Path:
    obj_dir = BUILD_VER / name
    sim_bin = obj_dir / "Vsoc_sim_wrap"
    if sim_bin.is_file():
        print(f"[ablation] Reusing existing {sim_bin.relative_to(REPO)}", flush=True)
        return sim_bin
    cmd = ["make", "build-soc", f"SOC_OBJ_DIR={obj_dir}", f"SOC_GFLAGS={gflags}"]
    print(f"[ablation] Building {name} ({gflags or 'default'})...", flush=True)
    subprocess.run(cmd, cwd=REPO, check=True)
    return sim_bin


def run_sim(sim_bin: Path, elf: Path, stats_out: Path,
            dtb: Path | None = None, bootrom_reset: bool = False,
            max_insns: int = 0, max_cycles: int = 20000000) -> dict[str, Any]:
    cmd = [
        str(sim_bin),
        "--elf", str(elf.relative_to(REPO)),
        "--quiet",
        "--max-cycles", str(max_cycles),
        "--stats-json", str(stats_out.relative_to(REPO)),
    ]
    if dtb is not None:
        cmd += ["--dtb", str(dtb.relative_to(REPO))]
    if bootrom_reset:
        cmd += ["--bootrom-reset"]
    if max_insns > 0:
        cmd += ["--max-insns", str(max_insns)]
    print(f"[ablation] Running {' '.join(cmd)}", flush=True)
    subprocess.run(cmd, cwd=REPO, check=True)
    return json.loads(stats_out.read_text())


def plot_ablations(summary: dict[str, Any], out_png: Path) -> None:
    fig, axes = plt.subplots(1, 3, figsize=(15.5, 4.8), dpi=180)
    fig.patch.set_facecolor("#0f172a")
    for ax in axes:
        ax.set_facecolor("#1e293b")
        ax.tick_params(colors="#cbd5e1")
        ax.xaxis.label.set_color("#e2e8f0")
        ax.yaxis.label.set_color("#e2e8f0")
        ax.title.set_color("#f8fafc")
        for s in ax.spines.values():
            s.set_color("#475569")

    # Panel 1: BPU Ablation (Branch Accuracy % & MPKI on ooo_stress + Linux 5.0)
    bpu = summary["bpu_ablation"]
    labels = ["ooo_stress\n(Full vs Lite)", f"Linux 5.0 Sv32\n({summary['linux_window_insns']//1000000}M insns)"]
    x = np.arange(len(labels))
    w = 0.34
    mpki_lite = [bpu["ooo_stress_bpu0"]["mpki"], bpu["linux_bpu0"]["mpki"]]
    mpki_full = [bpu["ooo_stress_bpu1"]["mpki"], bpu["linux_bpu1"]["mpki"]]
    b1 = axes[0].bar(x - w/2, mpki_lite, w, label="BPU_PROFILE=0 (Lite)", color="#f97316")
    b2 = axes[0].bar(x + w/2, mpki_full, w, label="BPU_PROFILE=1 (TAGE-SC-L+ITTAGE)", color="#38bdf8")
    axes[0].set_xticks(x)
    axes[0].set_xticklabels(labels, fontsize=9)
    axes[0].set_ylabel("Branch MPKI (Lower is Better)")
    axes[0].set_title("A. BPU Predictor Ablation (RTL)")
    leg = axes[0].legend(facecolor="#0f172a", edgecolor="#475569", fontsize=8)
    for txt in leg.get_texts():
        txt.set_color("#f1f5f9")
    for bars in (b1, b2):
        for bar in bars:
            h = bar.get_height()
            axes[0].text(bar.get_x() + bar.get_width()/2, h + 0.3, f"{h:.2f}", ha="center", va="bottom", color="#f8fafc", fontsize=8)

    # Panel 2: TLB Ablation — IPC & Speedup vs Uncached (0/0)
    tlb_order = [("tlb_0_0", "0 / 0\n(Uncached)"), ("tlb_2_2", "2 / 2"), ("tlb_4_4", "4 / 4\n(16B-class)"), ("tlb_8_16", "8 / 16\n(Default)")]
    tlb = summary["tlb_ablation"]
    t_labels = [lbl for _, lbl in tlb_order]
    base_cyc = tlb["tlb_0_0"]["cycles"]
    speedups = [base_cyc / tlb[k]["cycles"] for k, _ in tlb_order]
    ipcs = [tlb[k]["ipc"] for k, _ in tlb_order]
    xt = np.arange(len(tlb_order))
    colors = ["#ef4444", "#f59e0b", "#10b981", "#38bdf8"]
    bars = axes[1].bar(xt, ipcs, 0.56, color=colors)
    axes[1].set_xticks(xt)
    axes[1].set_xticklabels(t_labels, fontsize=8.5)
    axes[1].set_ylabel("Effective IPC (Higher is Better)")
    axes[1].set_title(f"B. Sv32 iTLB/dTLB Ablation (Linux {summary['linux_window_insns']//1000000}M)")
    for i, bar in enumerate(bars):
        h = bar.get_height()
        axes[1].text(bar.get_x() + bar.get_width()/2, h + 0.015, f"{h:.3f}\n({speedups[i]:.2f}x)",
                     ha="center", va="bottom", color="#f8fafc", fontsize=8)
    axes[1].set_ylim(0, max(ipcs) * 1.24)

    # Panel 3: PTW Busy Cycles % across TLB sizes
    ptw_pcts = [100.0 * tlb[k]["ptw_busy_cycs"] / tlb[k]["cycles"] for k, _ in tlb_order]
    bars3 = axes[2].bar(xt, ptw_pcts, 0.56, color=colors)
    axes[2].set_xticks(xt)
    axes[2].set_xticklabels(t_labels, fontsize=8.5)
    axes[2].set_ylabel("PTW Active Cycles (% of Total)")
    axes[2].set_title("C. Hardware Sv32 Page-Table Walk Overhead")
    for bar in bars3:
        h = bar.get_height()
        axes[2].text(bar.get_x() + bar.get_width()/2, h + 0.4, f"{h:.2f}%", ha="center", va="bottom", color="#f8fafc", fontsize=8.5)
    axes[2].set_ylim(0, max(max(ptw_pcts) * 1.25, 1.0))

    fig.suptitle("CoreKernel-O2 Full-Chip RTL Microarchitecture Ablations (Real Linux 5.0 Sv32 & OoO Stress)",
                 color="#f8fafc", fontsize=12, fontweight="bold", y=1.01)
    out_png.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_png, bbox_inches="tight")
    plt.close(fig)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--linux-insns", type=int, default=5000000)
    args = ap.parse_args()

    CAT_DIR.mkdir(parents=True, exist_ok=True)

    sim_def  = ensure_sim("soc_default", "")
    sim_bpu0 = ensure_sim("soc_bpu0",    "-GBPU_PROFILE=0")
    sim_tlb0 = ensure_sim("soc_tlb0",    "-GITLB_ENTRIES=0 -GDTLB_ENTRIES=0")
    sim_tlb2 = ensure_sim("soc_tlb2",    "-GITLB_ENTRIES=2 -GDTLB_ENTRIES=2")
    sim_tlb4 = ensure_sim("soc_tlb4",    "-GITLB_ENTRIES=4 -GDTLB_ENTRIES=4")

    bpu_res = {
        "ooo_stress_bpu1": run_sim(sim_def,  OOO_ELF, CAT_DIR / "ablation_ooo_bpu1.json", max_cycles=500000),
        "ooo_stress_bpu0": run_sim(sim_bpu0, OOO_ELF, CAT_DIR / "ablation_ooo_bpu0.json", max_cycles=500000),
        "linux_bpu1":      run_sim(sim_def,  LINUX_ELF, CAT_DIR / "ablation_linux_bpu1.json",
                                   dtb=LINUX_DTB, bootrom_reset=True, max_insns=args.linux_insns, max_cycles=25000000),
        "linux_bpu0":      run_sim(sim_bpu0, LINUX_ELF, CAT_DIR / "ablation_linux_bpu0.json",
                                   dtb=LINUX_DTB, bootrom_reset=True, max_insns=args.linux_insns, max_cycles=25000000),
    }

    tlb_res = {
        "tlb_0_0":  run_sim(sim_tlb0, LINUX_ELF, CAT_DIR / "ablation_linux_tlb0.json",
                            dtb=LINUX_DTB, bootrom_reset=True, max_insns=args.linux_insns, max_cycles=50000000),
        "tlb_2_2":  run_sim(sim_tlb2, LINUX_ELF, CAT_DIR / "ablation_linux_tlb2.json",
                            dtb=LINUX_DTB, bootrom_reset=True, max_insns=args.linux_insns, max_cycles=30000000),
        "tlb_4_4":  run_sim(sim_tlb4, LINUX_ELF, CAT_DIR / "ablation_linux_tlb4.json",
                            dtb=LINUX_DTB, bootrom_reset=True, max_insns=args.linux_insns, max_cycles=25000000),
        "tlb_8_16": bpu_res["linux_bpu1"],
    }

    summary = {
        "linux_window_insns": args.linux_insns,
        "bpu_ablation": bpu_res,
        "tlb_ablation": tlb_res,
    }
    out_json = CAT_DIR / "ablation_bpu_tlb.json"
    out_json.write_text(json.dumps(summary, indent=2) + "\n")
    out_png = PLOT_DIR / "ablation_bpu_tlb.png"
    plot_ablations(summary, out_png)
    print(f"[ablation] DONE! Wrote {out_json.relative_to(REPO)} and {out_png.relative_to(REPO)}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
