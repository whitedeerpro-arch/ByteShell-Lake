#!/usr/bin/env python3
"""Deterministic 1,040-cycle CoreKernel-O2 OoO Execution Trace + C1-Continuous Clock Timeline.

Explicitly models TWO distinct microarchitectural visualization modes requested by the user:
  - Mode A (`single_track`, Segment 2, 24.0 - 44.0s, ~0.8-1.0 Hz, Cycles 0..17):
      Single-wave step-by-step instruction tracking across an otherwise quiet pipeline so viewers
      clearly watch ONE tracked pair/wave march stage-by-stage on every `posedge clk`:
      BPU/IFU -> Decode/Rename -> IQ/EX & MemBlock -> 32-ROB Commit!
  - Mode B (`full_pipe`, Segment 3, 44.0 - 110.5s, Cycles 18..1000):
      Full-pipeline concurrent steady-state execution (`~14-45 cyc/s` mid-speed cruise with crisp
      readable CLK waveform) where ALL 6 stages hold concurrent in-flight generations simultaneously,
      smoothly decelerating (via C1 monotone PCHIP time-dilation) to spotlight ALL 5 hero events:
        1. Spotlight A (Cycles 116..126): BPU Prediction Launch (S1 uBTB -> S2 TAGE-SC-L Override vs Seq Fetch)
        2. Spotlight B (Cycles 306..316): 2-Wide Register Rename Breaking WAW (a1 -> P33 & P38!)
        3. Spotlight C (Cycles 512..534): L1 D$ Cache Miss (MSHR 12c) + OoO Overtake (3D met1-met5 Cutaway!)
        4. Spotlight D (Cycles 734..756): Branch Mispredict Flush (4-Chkpt + IPC Cliff 1.62->0.38 + 3D Cutaway) -> TAGE Train
        5. Spotlight E (Cycles 906..918): 32-ROB Strictly In-Order 2-Wide Pair Commit Burst (IPC -> 1.986!)

Driven by a single C1-smooth continuous clock phase Phi(t) = integral f_clk(tau) dtau (zero speed jumps!).
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Dict, List, Tuple

import numpy as np

DURATION_S = 132.0

LOOP_INSNS = [
    ("lw   a0, 0(sp)",  "a0→P32", "MEM"),
    ("add  a1, s0, s1", "a1→P33", "ALU0"),
    ("mul  a2, s2, s3", "a2→P34", "MDU"),
    ("xor  a3, a1, s4", "a3→P35", "ALU0"),
    ("addi a1, a3, 1",  "a1→P38", "ALU1"),
    ("bne  a1, t0, lp", "BR0",    "BRU"),
]

EVENT_SINGLE_TRACK = "single_track"
EVENT_NORMAL = "normal"
EVENT_BPU_LAUNCH = "bpu_launch"
EVENT_RENAME_WAW = "rename_waw"
EVENT_DCACHE_MISS = "dcache_miss"
EVENT_MISPRED_FLUSH = "mispred_flush"
EVENT_ROB_COMMIT = "rob_commit"

C_EMPTY = (42, 58, 86)
C_IDLE = (108, 128, 158)
C_BPU = (0, 240, 255)
C_IFU = (56, 170, 255)
C_REN = (0, 255, 163)
C_EX = (255, 184, 0)
C_MEM = (217, 70, 239)
C_DONE = (0, 255, 163)
C_RET = (255, 224, 66)
C_RED = (255, 46, 99)


@dataclass
class CycleRecord:
    cycle: int
    mode: str                         # "single_track" (Seg 2) or "full_pipe" (Seg 3)
    event: str
    retire_cnt: int                   # 0, 1, or 2 retired on this posedge clk
    ipc_rolling: float                # rolling 16-cycle IPC
    bpu_acc: float                    # % branch accuracy
    l1_miss_pulse: float              # 0..1 spike during L1 D$ miss
    flush_pulse: float                # 0..1 spike during mispredict flush
    somber_target: float              # 0..1 neon crimson alert intensity
    use_3d_target: float              # 0..1 3D 5-metal wire cutaway blend target
    dom_act: Dict[str, float]         # 6 Plan-C domain intensities
    bucket_act: Dict[str, Tuple[float, str]]
    macro_glow: Dict[str, float]
    pipe_stages: List[Tuple[str, str, Tuple[int, int, int]]]  # 6-stage occupancy: (stage, token, rgb)
    insn_window: List[Tuple[str, str, str, str, Tuple[int, int, int]]]
    rob_slots: List[Tuple[str, Tuple[int, int, int]]]
    tag: str
    title: str
    subtitle: str
    badge: str
    cache_str: str
    callouts: List[Tuple[str, str, Tuple[int, int, int]]] = field(default_factory=list)


def _single_track_cycle(c: int) -> Tuple[
    List[Tuple[str, str, Tuple[int, int, int]]],
    List[Tuple[str, str, str, str, Tuple[int, int, int]]],
    List[Tuple[str, Tuple[int, int, int]]],
    Dict[str, float],
    int,
    str,
]:
    """Mode A (Segment 2, Cycles 0..17): Single tracked instruction wave marching cleanly stage-by-stage!"""
    # 9-cycle clean single-wave journey repeated twice (Wave 1: c=0..8, Wave 2: c=9..17)
    ph = c % 9
    wave_base = (c // 9) * 6

    def _id(k: int) -> str:
        return f"I{wave_base + k:02d}"

    # Notice how ONLY the stages holding our tracked instructions light up! Downstream/upstream stay quiet/empty!
    stage_notes = [
        "第 1 拍 (↑CLK)：前端 BPU 预测 PC，取指单元准备抓取首对指令 I0/I1",
        "第 2 拍 (↑CLK)：L1 I$ 命中吐出 64-bit 双指令 I0(LW) + I1(ADD)，其余级静默",
        "第 3 拍 (↑CLK)：I0/I1 进入中端 2W 译码与重命名（映射物理寄存器 P32/P33）",
        "第 4 拍 (↑CLK)：I0 派发至 MemBlock 访存，I1 进 EX0 并率先 1 拍完工！同时 I2/I3 跟进",
        "第 5 拍 (↑CLK)：I0 在 D$ 读取第 2 拍；I1 已完工静候 ROB，I2/I3 进入重命名",
        "第 6 拍 (↑CLK)：I0 访存返回命中 ✓；I2 进 MDU，I3 在 EX0 接力执行，I4/I5 跟进取指",
        "第 7 拍 (↑CLK)：队头就绪！32-ROB 严格按程序序成对退休 (I0 + I1) ✓",
        "第 8 拍 (↑CLK)：紧接成对退休 (I2 + I3) ✓，释放物理寄存器回 Freelist",
        "第 9 拍 (↑CLK)：本波收尾退休 (I4 + I5) ✓ —— 完整看清一条指令从取指到退休的全旅程！",
    ]

    # (BPU, IFU, REN, EX, MEM, ROB) occupancy tokens
    i0, i1, i2, i3, i4, i5 = (_id(k) for k in range(6))
    pipe_tbl = [
        [("BPU", f"{i0},{i1}", C_BPU), ("IFU", "—", C_EMPTY), ("REN", "—", C_EMPTY), ("EX", "—", C_EMPTY), ("MEM", "—", C_EMPTY), ("ROB", "—", C_EMPTY)],
        [("BPU", "—", C_EMPTY), ("IFU", f"{i0},{i1}", C_IFU), ("REN", "—", C_EMPTY), ("EX", "—", C_EMPTY), ("MEM", "—", C_EMPTY), ("ROB", "—", C_EMPTY)],
        [("BPU", f"{i2},{i3}", C_BPU), ("IFU", "—", C_EMPTY), ("REN", f"{i0},{i1}", C_REN), ("EX", "—", C_EMPTY), ("MEM", "—", C_EMPTY), ("ROB", f"{i0}*", C_REN)],
        [("BPU", "—", C_EMPTY), ("IFU", f"{i2},{i3}", C_IFU), ("REN", "—", C_EMPTY), ("EX", f"{i1}✓", C_EX), ("MEM", f"{i0} 1/3", C_MEM), ("ROB", f"{i1}✓", C_DONE)],
        [("BPU", f"{i4},{i5}", C_BPU), ("IFU", "—", C_EMPTY), ("REN", f"{i2},{i3}", C_REN), ("EX", "—", C_EMPTY), ("MEM", f"{i0} 2/3", C_MEM), ("ROB", f"{i1}✓", C_DONE)],
        [("BPU", "—", C_EMPTY), ("IFU", f"{i4},{i5}", C_IFU), ("REN", "—", C_EMPTY), ("EX", f"{i2},{i3}", C_EX), ("MEM", f"{i0}✓", C_MEM), ("ROB", f"{i0}✓", C_DONE)],
        [("BPU", "—", C_EMPTY), ("IFU", "—", C_EMPTY), ("REN", f"{i4},{i5}", C_REN), ("EX", f"{i3}✓", C_EX), ("MEM", "—", C_EMPTY), ("ROB", f"RET {i0},{i1}", C_RET)],
        [("BPU", "—", C_EMPTY), ("IFU", "—", C_EMPTY), ("REN", "—", C_EMPTY), ("EX", f"{i4},{i5}✓", C_EX), ("MEM", "—", C_EMPTY), ("ROB", f"RET {i2},{i3}", C_RET)],
        [("BPU", "—", C_EMPTY), ("IFU", "—", C_EMPTY), ("REN", "—", C_EMPTY), ("EX", "—", C_EMPTY), ("MEM", "—", C_EMPTY), ("ROB", f"RET {i4},{i5}", C_RET)],
    ][ph]

    sched = [
        [("BPU 预测", C_BPU), ("BPU 预测", C_BPU), ("WAIT", C_IDLE), ("WAIT", C_IDLE), ("WAIT", C_IDLE), ("WAIT", C_IDLE)],
        [("IFU 64b", C_IFU), ("IFU 64b", C_IFU), ("WAIT", C_IDLE), ("WAIT", C_IDLE), ("WAIT", C_IDLE), ("WAIT", C_IDLE)],
        [("REN→P32", C_REN), ("REN→P33", C_REN), ("BPU 预测", C_BPU), ("BPU 预测", C_BPU), ("WAIT", C_IDLE), ("WAIT", C_IDLE)],
        [("D$ 1/3", C_MEM), ("EX0 1c✓", C_EX), ("IFU 64b", C_IFU), ("IFU 64b", C_IFU), ("WAIT", C_IDLE), ("WAIT", C_IDLE)],
        [("D$ 2/3", C_MEM), ("DONE✓等头", C_DONE), ("REN→P34", C_REN), ("REN→P35", C_REN), ("BPU 预测", C_BPU), ("BPU 预测", C_BPU)],
        [("D$ 3/3✓", C_MEM), ("DONE✓等头", C_DONE), ("MDU 2/3", C_EX), ("EX0 CDB✓", C_EX), ("IFU 64b", C_IFU), ("IFU 64b", C_IFU)],
        [("COMMIT✓", C_RET), ("COMMIT✓", C_RET), ("MDU 3/3✓", C_EX), ("DONE✓", C_DONE), ("REN→P38", C_REN), ("REN BR0", C_REN)],
        [("RETIRED", C_IDLE), ("RETIRED", C_IDLE), ("COMMIT✓", C_RET), ("COMMIT✓", C_RET), ("EX1 1c✓", C_EX), ("BRU Hit✓", C_BPU)],
        [("RETIRED", C_IDLE), ("RETIRED", C_IDLE), ("RETIRED", C_IDLE), ("RETIRED", C_IDLE), ("COMMIT✓", C_RET), ("COMMIT✓", C_RET)],
    ][ph]

    win = []
    rob = []
    for k in range(6):
        asm, preg, _ = LOOP_INSNS[k]
        slbl, scol = sched[k]
        iid = _id(k)
        win.append((iid, asm, preg, slbl, scol))
        if slbl == "COMMIT✓":
            rob.append(("RET✓", C_RET))
        elif slbl.startswith("DONE"):
            rob.append((f"{iid}✓", C_DONE))
        elif slbl in ("RETIRED", "WAIT", "IFU 64b", "BPU 预测"):
            rob.append(("—", C_EMPTY))
        else:
            rob.append((f"{iid}*", scol))

    # Crisp localized silicon illumination: ONLY the stages actually holding tracked instructions light up!
    dom = {
        "fe_bpu":   1.0 if pipe_tbl[0][1] != "—" else 0.24,
        "fe_ifu":   1.0 if pipe_tbl[1][1] != "—" else 0.24,
        "midend":   1.0 if (pipe_tbl[2][1] != "—" or pipe_tbl[5][1].startswith("RET")) else 0.28,
        "backend":  1.0 if pipe_tbl[3][1] != "—" else 0.24,
        "memblock": 1.0 if pipe_tbl[4][1] != "—" else 0.24,
        "clk_tree": 0.78,
    }
    ret = 2 if ph in (6, 7, 8) else 0
    return pipe_tbl, win, rob, dom, ret, stage_notes[ph]


def _full_pipe_normal_cycle(c: int) -> Tuple[
    List[Tuple[str, str, Tuple[int, int, int]]],
    List[Tuple[str, str, str, str, Tuple[int, int, int]]],
    List[Tuple[str, Tuple[int, int, int]]],
    Dict[str, float],
    int,
]:
    """Mode B (Segment 3, Full-Pipeline Steady-State): ALL 6 stages simultaneously busy with concurrent waves!"""
    ph = c % 6
    g = (c // 2) % 90

    def _g(off: int) -> str:
        return f"I{(g + off) % 100:02d}"

    # Every single pipeline stage holds a DIFFERENT generation simultaneously!
    pipe_tbl = [
        ("BPU", f"{_g(10)},{_g(11)}", C_BPU),
        ("IFU", f"{_g(8)},{_g(9)}", C_IFU),
        ("REN", f"{_g(6)},{_g(7)}", C_REN),
        ("EX",  f"{_g(4)},{_g(5)}", C_EX),
        ("MEM", f"{_g(2)} D$", C_MEM),
        ("ROB", f"RET {_g(0)},{_g(1)}", C_RET),
    ]

    # Steady-state realistic 2-wide throughput (~1.58 IPC average: retires 2 on 4/6 cycles, 1 on 1/6, 2 on 1/6)
    ret = [2, 2, 1, 2, 1, 2][ph]

    # Rolling active instruction window across all stages concurrently
    st_ring = [
        ("COMMIT✓", C_RET), ("COMMIT✓", C_RET),
        ("EX0 1c✓", C_EX), ("D$ Hit✓", C_MEM),
        ("REN→IQ", C_REN), ("IFU 64b", C_IFU),
    ]
    win = []
    rob = []
    for k in range(6):
        asm, preg, _ = LOOP_INSNS[k]
        slbl, scol = st_ring[(k + ph) % 6]
        iid = _g(k)
        win.append((iid, asm, preg, slbl, scol))
        if slbl == "COMMIT✓":
            rob.append(("RET✓", C_RET))
        elif slbl.endswith("✓"):
            rob.append((f"{iid}✓", C_DONE))
        else:
            rob.append((f"{iid}*", scol))

    # All 5 silicon domains actively breathing in staggered full-pipeline wave!
    dom = {
        "fe_bpu":   0.78 + 0.22 * (1 if ph in (0, 2, 4) else 0),
        "fe_ifu":   0.78 + 0.22 * (1 if ph in (1, 3, 5) else 0),
        "midend":   0.85 + 0.15 * (1 if ph in (0, 1, 3, 4) else 0),
        "backend":  0.85 + 0.15 * (1 if ph in (1, 2, 4, 5) else 0),
        "memblock": 0.78 + 0.22 * (1 if ph in (0, 3, 5) else 0),
        "clk_tree": 0.80,
    }
    return pipe_tbl, win, rob, dom, ret


def build_1000_cycle_trace(total_cycles: int = 1040) -> List[CycleRecord]:
    """Generate 1,040 deterministic cycles: Mode A (Cycles 0..17) + Mode B Full-Pipe (Cycles 18..1039) + 5 Spotlights."""
    records: List[CycleRecord] = []
    retire_hist: List[int] = [0] * 16  # starts cold at 0 for Mode A single-wave warmup!
    bpu_hits = 330
    bpu_tot = 350  # 94.29% exact real TAGE-SC-L baseline!

    for c in range(total_cycles):
        l1_miss = 0.0
        flush = 0.0
        somber = 0.0
        use_3d = 0.0
        callouts: List[Tuple[str, str, Tuple[int, int, int]]] = []

        if c < 18:
            # --- MODE A: Single-Instruction / Single-Wave Step Tracking (Segment 2 @ ~0.9 Hz) ---
            mode = "single_track"
            ev = EVENT_SINGLE_TRACK
            pipe_tbl, win, rob, dom, ret, note = _single_track_cycle(c)
            tag = "SEG 2 · 模式 A：单拍指令追踪（~1 Hz 基准）"
            title = "单波指令逐级推进：看清每一拍去向"
            sub = note
            badge = f"单指令追踪 · 拍 #{c:02d}"
            cache_str = "L1 I$/D$ Hit"
        else:
            # --- MODE B: Full-Pipeline Concurrent Steady-State (Segment 3, 1,000 Cycles!) ---
            mode = "full_pipe"
            ev = EVENT_NORMAL
            pipe_tbl, win, rob, dom, ret = _full_pipe_normal_cycle(c)
            tag = "SEG 3 · 模式 B：全流水并发推进（千拍巡航）"
            title = "全流水满载运行：六级并行 + 关键事件慢放"
            sub = "每拍所有流水级同时处理不同代指令；遇预测/重命名/缓存缺失/冲刷自动平滑降速特写"
            badge = f"全流水 · 拍 #{c:04d}"
            cache_str = "I$ 98% · D$ 96%"

            # Keep cumulative BPU accuracy realistically right around 94.3%
            if c % 5 == 0:
                bpu_tot += 1
                if c % 90 != 0:
                    bpu_hits += 1

            # --- Spotlight A: Branch Prediction Launch (Cycles 116..126) ---
            if 116 <= c <= 126:
                ev = EVENT_BPU_LAUNCH
                step = c - 116
                tag = "SEG 3 · 特写 1/5 · 分支预测主动发起"
                title = "预测发起：S1 uBTB 零拍 → S2 TAGE 覆写"
                badge = "BPU 94.3% 覆写"
                cache_str = "16-FTQ → L1 I$ 64b"
                dom = {"fe_bpu": 1.0, "fe_ifu": 0.95 if step >= 5 else 0.55, "midend": 0.42, "backend": 0.38, "memblock": 0.34, "clk_tree": 0.85}
                pipe_tbl = [
                    ("BPU", "S1→S2!" if step < 7 else "S2✓", C_BPU),
                    ("IFU", "SPEC 64b" if step >= 4 else "SEQ +4", C_IFU),
                    ("REN", "I16,17", C_REN),
                    ("EX",  "I14,15", C_EX),
                    ("MEM", "I12 D$", C_MEM),
                    ("ROB", "RET 2W", C_RET),
                ]
                if step < 4:
                    sub = "区别于普通顺序取指(PC+4)：S1 uBTB 零拍主动发起分支跳转预测，填满前端"
                    win = [
                        ("I18", "lw   a0, 0(sp)",  "a0→P32", "SEQ PC+4", (110, 148, 200)),
                        ("I19", "add  a1, s0, s1", "a1→P33", "SEQ PC+4", (110, 148, 200)),
                        ("I20", "bne  a1, t0, lp", "BR0",    "◆S1 uBTB!", C_BPU),
                        ("I21", "lw   a0, 0(sp)",  "a0→P36", "SPEC 预测", C_IFU),
                        ("I22", "add  a1, s0, s1", "a1→P37", "SPEC 预测", C_IFU),
                        ("I23", "mul  a2, s2, s3", "a2→P38", "FTQ 排队", C_IDLE),
                    ]
                elif step < 8:
                    sub = "1 拍后 4×1KB TAGE-SC-L 覆写修正 S1 目标，实测将全核误预测率压低 31.1%"
                    win = [
                        ("I18", "lw   a0, 0(sp)",  "a0→P32", "IFU 64b", C_IFU),
                        ("I19", "add  a1, s0, s1", "a1→P33", "IFU 64b", C_IFU),
                        ("I20", "bne  a1, t0, lp", "BR0",    "◆S2 TAGE✓", C_DONE),
                        ("I21", "lw   a0, 0(sp)",  "a0→P36", "FTQ 锁存", C_BPU),
                        ("I22", "add  a1, s0, s1", "a1→P37", "FTQ 锁存", C_BPU),
                        ("I23", "mul  a2, s2, s3", "a2→P38", "S1 uBTB", C_BPU),
                    ]
                else:
                    sub = "16-FTQ 连续向 4KB VIPT L1 I$ 推送预测块，全流水后端持续不断流！"
                    win = [
                        ("I18", "lw   a0, 0(sp)",  "a0→P32", "REN→IQ", C_REN),
                        ("I19", "add  a1, s0, s1", "a1→P33", "REN→IQ", C_REN),
                        ("I20", "bne  a1, t0, lp", "BR0",    "IFU 64b✓", C_IFU),
                        ("I21", "lw   a0, 0(sp)",  "a0→P36", "IFU 64b✓", C_IFU),
                        ("I22", "add  a1, s0, s1", "a1→P37", "FTQ→I$", C_BPU),
                        ("I23", "mul  a2, s2, s3", "a2→P38", "FTQ→I$", C_BPU),
                    ]
                rob = [("I14✓", C_DONE), ("I15✓", C_DONE), ("I18*", C_IFU), ("BR✓", C_DONE), ("FTQ", C_BPU), ("—", C_EMPTY)]
                ret = 2 if step % 3 != 0 else 1

            # --- Spotlight B: 2-Wide Register Rename Breaking WAW (Cycles 306..316) ---
            elif 306 <= c <= 316:
                ev = EVENT_RENAME_WAW
                step = c - 306
                tag = "SEG 3 · 特写 2/5 · 双发射重命名发生"
                title = "重命名解依赖：消除 a1 写后写（WAW）冲突"
                badge = "WAW → P33 / P38"
                cache_str = "64-PRF · 4-Chkpt"
                dom = {"fe_bpu": 0.42, "fe_ifu": 0.55, "midend": 1.0, "backend": 0.90 if step >= 6 else 0.48, "memblock": 0.38, "clk_tree": 0.85}
                pipe_tbl = [
                    ("BPU", "I48,49", C_BPU),
                    ("IFU", "I46,47", C_IFU),
                    ("REN", "a1→P33/38!" if step >= 5 else "WAW 冲突!", C_REN if step >= 5 else C_RED),
                    ("EX",  "I40,42", C_EX),
                    ("MEM", "I38 D$", C_MEM),
                    ("ROB", "RET 2W", C_RET),
                ]
                if step < 5:
                    sub = "I41 与 I44 均写同名架构寄存器 a1！若不重命名，后一条必须停顿等前一条写完"
                    win = [
                        ("I40", "lw   a0, 0(sp)",  "a0→P32", "IQ_MEM", C_MEM),
                        ("I41", "add  a1, s0, s1", "a1→?",   "写 a1 (旧)", C_EX),
                        ("I42", "mul  a2, s2, s3", "a2→P34", "IQ_MDU", C_EX),
                        ("I43", "xor  a3, a1, s4", "a3→P35", "读旧 a1", C_BPU),
                        ("I44", "addi a1, a3, 1",  "a1→?",   "× a1 WAW!", C_RED),
                        ("I45", "bne  a1, t0, lp", "BR0",    "DEC 2W", C_IFU),
                    ]
                else:
                    sub = "sRAT 当拍将两条 a1 拆映射为物理槽 P33 与 P38（64-PRF），并行冲进 3×8 IQ！"
                    win = [
                        ("I40", "lw   a0, 0(sp)",  "a0→P32", "IQ_MEM", C_MEM),
                        ("I41", "add  a1, s0, s1", "a1→P33", "◆REN→P33", C_REN),
                        ("I42", "mul  a2, s2, s3", "a2→P34", "IQ_MDU", C_EX),
                        ("I43", "xor  a3, a1, s4", "a3→P35", "IQ_ALU0", C_BPU),
                        ("I44", "addi a1, a3, 1",  "a1→P38", "◆REN→P38!", C_REN),
                        ("I45", "bne  a1, t0, lp", "BR0",    "IQ_BRU", C_BPU),
                    ]
                rob = [("I40", C_MEM), ("P33✓", C_REN), ("I42", C_EX), ("I43", C_BPU), ("P38✓", C_REN), ("I45", C_BPU)]
                ret = 2 if step % 3 != 0 else 1

            # --- Spotlight C: L1 D$ Cache Miss (MSHR 12c) + OoO Overtake + 3D Cutaway (Cycles 512..534) ---
            elif 512 <= c <= 534:
                ev = EVENT_DCACHE_MISS
                step = c - 512
                use_3d = 1.0
                tag = "SEG 3 · 特写 3/5 · L1 D$ Cache Miss + 乱序超车"
                title = "缓存未命中不躺平：年轻指令绕过慢速 LW 超车！"
                badge = "◆ D$ MISS + 3D金属"
                dom = {"fe_bpu": 0.42, "fe_ifu": 0.42, "midend": 0.62, "backend": 1.0, "memblock": 1.0, "clk_tree": 0.85}
                if step < 9:
                    l1_miss = 1.0
                    ret = 0 if step in (2, 3, 4, 5, 6, 7) else 1
                    sub = "队头 I70(LW) 触发 L1 D$ MISS！MSHR 发起 12 拍总线回填；年轻指令立即在 EX0 乱序超车"
                    cache_str = f"D$ MISS · MSHR {step+1}/12"
                    pipe_tbl = [
                        ("BPU", "I78,79", C_BPU),
                        ("IFU", "I76,77", C_IFU),
                        ("REN", "I74,75", C_REN),
                        ("EX",  "I71,73◆", C_EX),
                        ("MEM", f"MISS {step+1}/12", C_MEM),
                        ("ROB", "等 I70*", C_MEM),
                    ]
                    callouts = [("dcache_lsu", "dcache_miss_mshr!", C_MEM), ("prf_cdb", "cdb_wakeup(P33)", C_RET)]
                    win = [
                        ("I70", "lw   a0, 0(sp)",  "a0→P32", f"× D$ MISS {step+1}/12", C_MEM),
                        ("I71", "add  a1, s0, s1", "a1→P33", "◆EX0 超车!", C_RET),
                        ("I72", "mul  a2, s2, s3", "a2→P34", "MDU 2/3", C_EX),
                        ("I73", "xor  a3, a1, s4", "a3→P35", "◆CDB 唤醒", C_BPU),
                        ("I74", "addi a1, a3, 1",  "a1→P38", "IQ_ALU1", C_REN),
                        ("I75", "bne  a1, t0, lp", "BR0",    "IQ_BRU", C_BPU),
                    ]
                    rob = [("MISS*", C_MEM), ("I71✓", C_DONE), ("I72*", C_EX), ("I73◆", C_RET), ("I74", C_IDLE), ("I75", C_IDLE)]
                elif step < 16:
                    l1_miss = 0.6
                    ret = 0 if step % 2 == 0 else 1
                    sub = "MSHR 回填期间，I71–I74 全员抢先完工在 ROB 排队等队头——乱序把访存延迟藏起来！"
                    cache_str = f"MSHR Refill {min(11, step+1)}/12"
                    pipe_tbl = [
                        ("BPU", "I80,81", C_BPU),
                        ("IFU", "I78,79", C_IFU),
                        ("REN", "I76,77", C_REN),
                        ("EX",  "I74,75✓", C_DONE),
                        ("MEM", f"FILL {min(11, step+1)}/12", C_MEM),
                        ("ROB", "4条✓等头", C_DONE),
                    ]
                    callouts = [("iq_alu0", "I71-74_ooo_done", C_DONE), ("dcache_lsu", "mshr_refill_axi", C_MEM)]
                    win = [
                        ("I70", "lw   a0, 0(sp)",  "a0→P32", f"MSHR {min(11, step+1)}/12", C_MEM),
                        ("I71", "add  a1, s0, s1", "a1→P33", "DONE✓ 等头", C_DONE),
                        ("I72", "mul  a2, s2, s3", "a2→P34", "DONE✓ 等头", C_DONE),
                        ("I73", "xor  a3, a1, s4", "a3→P35", "DONE✓ 等头", C_DONE),
                        ("I74", "addi a1, a3, 1",  "a1→P38", "◆EX1 完工!", C_RET),
                        ("I75", "bne  a1, t0, lp", "BR0",    "EX0 BRU✓", C_BPU),
                    ]
                    rob = [("MISS*", C_MEM), ("I71✓", C_DONE), ("I72✓", C_DONE), ("I73✓", C_DONE), ("I74✓", C_DONE), ("I75✓", C_DONE)]
                else:
                    l1_miss = 0.0
                    ret = 2
                    sub = "MSHR 12/12 回填到达！队头 I70 解锁瞬间触发 2-Wide 连续泄洪双退休，IPC 迅速回拉！"
                    cache_str = "D$ Refill Done ✓"
                    pipe_tbl = [
                        ("BPU", "I82,83", C_BPU),
                        ("IFU", "I80,81", C_IFU),
                        ("REN", "I78,79", C_REN),
                        ("EX",  "I76,77", C_EX),
                        ("MEM", "D$ OK✓", C_DONE),
                        ("ROB", "泄洪 2W!", C_RET),
                    ]
                    callouts = [("dcache_lsu", "dcache_fill_ok✓", C_DONE), ("rob_commit", "rob_2w_drain!", C_RET)]
                    win = [
                        ("I70", "lw   a0, 0(sp)",  "a0→P32", "COMMIT ✓", C_RET),
                        ("I71", "add  a1, s0, s1", "a1→P33", "COMMIT ✓", C_RET),
                        ("I72", "mul  a2, s2, s3", "a2→P34", "DONE✓ 排队", C_DONE),
                        ("I73", "xor  a3, a1, s4", "a3→P35", "DONE✓ 排队", C_DONE),
                        ("I74", "addi a1, a3, 1",  "a1→P38", "DONE✓ 排队", C_DONE),
                        ("I75", "bne  a1, t0, lp", "BR0",    "DONE✓ 排队", C_DONE),
                    ]
                    rob = [("RET✓", C_RET), ("RET✓", C_RET), ("I72✓", C_DONE), ("I73✓", C_DONE), ("I74✓", C_DONE), ("I75✓", C_DONE)]

            # --- Spotlight D: Branch Mispredict Flush + IPC Cliff + TAGE Recovery (Cycles 734..756) ---
            elif 734 <= c <= 756:
                ev = EVENT_MISPRED_FLUSH
                step = c - 734
                if step < 13:
                    somber = 1.0
                    use_3d = 1.0
                    flush = 1.0 if step < 8 else 0.4
                    ret = 0
                    if step == 2:
                        bpu_tot += 24  # realistic visible accuracy dip (~94.3% -> ~88.5%)
                    tag = "SEG 3 · 特写 4/5 · 分支误预测冲刷（警戒红）"
                    title = "猜错代价：4-Checkpoint 回滚 + IPC 骤降"
                    sub = "BRU 检出分支猜错 → 前端与重命名中所有年轻投机指令瞬间 FLUSH，流水排空 IPC 断崖跌落！"
                    badge = "× MISPRED FLUSH"
                    cache_str = "4-Chkpt 1拍回滚"
                    dom = {"fe_bpu": 0.85, "fe_ifu": 0.35, "midend": 1.0, "backend": 1.0, "memblock": 0.30, "clk_tree": 0.78}
                    pipe_tbl = [
                        ("BPU", "REDIR!", C_RED),
                        ("IFU", "FLUSH×", C_RED),
                        ("REN", "CHKPT←", C_RED),
                        ("EX",  "BRU 错!", C_RED),
                        ("MEM", "HOLD", C_IDLE),
                        ("ROB", "保老清少", C_RED),
                    ]
                    callouts = [("iq_alu1_mdu", "br_mispred_flush!", C_RED), ("dec_rename", "chkpt_rollback_1c", C_RED)]
                    win = [
                        ("I90", "lw   a0, 0(sp)",  "a0→P32", "DONE✓ 保留", C_DONE),
                        ("I91", "add  a1, s0, s1", "a1→P33", "DONE✓ 保留", C_DONE),
                        ("I92", "mul  a2, s2, s3", "a2→P34", "DONE✓ 保留", C_DONE),
                        ("I93", "xor  a3, a1, s4", "a3→P35", "DONE✓ 保留", C_DONE),
                        ("I94", "bne  a1, t0, lp", "BR0",    "× BRU 错判!", C_RED),
                        ("S95", "spec_path_op",    "P39×",   "× FLUSH 清空", C_RED),
                    ]
                    rob = [("I90✓", C_DONE), ("I91✓", C_DONE), ("I92✓", C_DONE), ("I93✓", C_DONE), ("BR×", C_RED), ("S95×", C_RED)]
                else:
                    somber = 0.0
                    use_3d = 0.0
                    ret = 1 if step < 17 else 2
                    if step == 14:
                        bpu_hits += 23
                    tag = "SEG 3 · 特写 4/5 · TAGE-SC-L 自学习恢复"
                    title = "提交期回写训练：再遇同分支精准命中 ✓"
                    sub = "ftq_bpu_train 回写左上 4×1KB TAGE SRAM；正确路径填满全流水，IPC 强劲回弹！"
                    badge = "✓ TAGE 习得命中"
                    cache_str = "TAGE Port-0 Train"
                    dom = {"fe_bpu": 1.0, "fe_ifu": 0.92, "midend": 0.88, "backend": 0.75, "memblock": 0.50, "clk_tree": 0.85}
                    pipe_tbl = [
                        ("BPU", "TRAIN✓", C_DONE),
                        ("IFU", "I96,97", C_IFU),
                        ("REN", "I96,97", C_REN),
                        ("EX",  "恢复运行", C_EX),
                        ("MEM", "D$ Hit", C_MEM),
                        ("ROB", "RET 2W", C_RET),
                    ]
                    win = [
                        ("I90", "lw   a0, 0(sp)",  "a0→P32", "RETIRED", C_IDLE),
                        ("I91", "add  a1, s0, s1", "a1→P33", "RETIRED", C_IDLE),
                        ("I92", "mul  a2, s2, s3", "a2→P34", "COMMIT ✓", C_RET),
                        ("I93", "xor  a3, a1, s4", "a3→P35", "COMMIT ✓", C_RET),
                        ("I94", "bne  a1, t0, lp", "BR0",    "✓ TAGE 回写", C_DONE),
                        ("I96", "add  s2, s2, a0", "s2→P40", "✓ 正确路径", C_BPU),
                    ]
                    rob = [("—", C_EMPTY), ("—", C_EMPTY), ("RET✓", C_RET), ("RET✓", C_RET), ("TRN✓", C_DONE), ("I96✓", C_BPU)]

            # --- Spotlight E: 32-ROB Strictly In-Order 2-Wide Pair Commit Burst (Cycles 906..918) ---
            elif 906 <= c <= 918:
                ev = EVENT_ROB_COMMIT
                step = c - 906
                ret = 2
                tag = "SEG 3 · 特写 5/5 · 32-ROB 严格顺序双退休"
                title = "乱序完工，严格按程序序 2-Wide 成对退休"
                badge = "Peak IPC 1.986"
                cache_str = "ROB 2W · 0 精确错"
                dom = {"fe_bpu": 0.58, "fe_ifu": 0.54, "midend": 1.0, "backend": 0.78, "memblock": 0.50, "clk_tree": 0.88}
                pair = min(2, step // 4)
                pipe_tbl = [
                    ("BPU", "满载流", C_BPU),
                    ("IFU", "64b/拍", C_IFU),
                    ("REN", "2W/拍", C_REN),
                    ("EX",  "乱序✓", C_EX),
                    ("MEM", "D$ Hit", C_MEM),
                    ("ROB", f"2W RET#{pair+1}", C_RET),
                ]
                sub = [
                    "队头就绪瞬间解锁：ROB 严格按程序序成对退休 (I0 + I1)，释放旧物理寄存器",
                    "紧接成对退休 (I2 + I3)，确保任意中断/异常均具备严格精确状态语义",
                    "连续 2-Wide 满载退休 (I4 + I5)！滚动均值 IPC 攀升逼近理论双发射上限 2.00",
                ][pair]
                win = []
                rob = []
                for k in range(6):
                    asm, preg, _ = LOOP_INSNS[k]
                    iid = f"I{k}"
                    if k < pair * 2:
                        win.append((iid, asm, preg, "RETIRED", C_IDLE))
                        rob.append(("—", C_EMPTY))
                    elif k < (pair + 1) * 2:
                        win.append((iid, asm, preg, "COMMIT ✓", C_RET))
                        rob.append(("RET✓", C_RET))
                    else:
                        win.append((iid, asm, preg, "DONE✓ 就绪", C_DONE))
                        rob.append((f"{iid}✓", C_DONE))

        # Wire bucket map for 3D cutaway mode
        if somber > 0.5:
            buckets = {
                "iq_alu1_mdu": (1.0, "crimson"), "rob_commit": (0.95, "crimson"),
                "dec_rename": (0.95, "crimson"), "ftq": (0.90, "crimson"), "clk_tree": (0.55, "crimson"),
            }
        elif ev == EVENT_DCACHE_MISS:
            buckets = {
                "dcache_lsu": (1.0, "violet"), "iq_mem": (0.95, "violet"),
                "iq_alu0": (0.95, "gold"), "prf_cdb": (1.0, "gold"),
                "rob_commit": (0.85, "toggle"), "clk_tree": (0.65, "toggle"),
            }
        else:
            buckets = {
                "bpu_tage": (dom["fe_bpu"], "toggle"), "icache_ifu": (dom["fe_ifu"], "toggle"),
                "dec_rename": (dom["midend"], "toggle"), "iq_alu0": (dom["backend"], "gold"),
                "dcache_lsu": (dom["memblock"], "violet"), "rob_commit": (dom["midend"], "gold"),
                "clk_tree": (0.65, "toggle"),
            }

        retire_hist.append(ret)
        if len(retire_hist) > 16:
            retire_hist.pop(0)
        # In early Mode A cycles (c < 6), compute rolling average over actual elapsed cycles so IPC rises naturally!
        if c < 10:
            ipc_roll = sum(retire_hist[-(c + 1):]) / float(max(1, c + 1))
        else:
            ipc_roll = sum(retire_hist) / float(len(retire_hist))
        acc = 100.0 * bpu_hits / float(max(1, bpu_tot))

        records.append(
            CycleRecord(
                cycle=c,
                mode=mode,
                event=ev,
                retire_cnt=ret,
                ipc_rolling=ipc_roll,
                bpu_acc=acc,
                l1_miss_pulse=l1_miss,
                flush_pulse=flush,
                somber_target=somber,
                use_3d_target=use_3d,
                dom_act=dom,
                bucket_act=buckets,
                macro_glow={
                    "bpu": dom["fe_bpu"],
                    "icache": dom["fe_ifu"],
                    "dcache": dom["memblock"],
                    "logo": 0.92,
                },
                pipe_stages=pipe_tbl,
                insn_window=win,
                rob_slots=rob,
                tag=tag,
                title=title,
                subtitle=sub,
                badge=badge,
                cache_str=cache_str,
                callouts=callouts,
            )
        )
    return records


class ContinuousClockTimeline:
    """C1-smooth clock frequency profile f_clk(t) integrated via monotone PCHIP so every transition is silky smooth."""

    def __init__(self, duration_s: float = DURATION_S, dt: float = 0.002) -> None:
        self.duration_s = duration_s
        self.dt = dt
        self.ts = np.arange(0.0, duration_s + dt, dt, dtype=np.float64)

        # Exact C1-smooth monotone spline knots: (time_s, cycle_number)
        # Notice:
        #   - Seg 2 (24.0..44.0s): 18 cycles over 20.0s = calm ~0.9 Hz Mode A Single-Instruction Tracking!
        #   - Seg 3 (44.0..110.5s): 982 cycles over 66.5s = Mode B Full-Pipeline Cruise (~18-45 cyc/s)
        #     gliding smoothly down into ~1.0-1.8 Hz slow-mo across ALL 5 spotlights and smoothly back up!
        knots_t = np.array([
            0.0, 15.0, 24.0,
            26.0, 34.0, 44.0,     # Mode A steady ~0.9 Hz (Cycles 0 -> 18)
            49.0,                 # Smooth accel cruise -> enter Spotlight A (Cycle 116)
            56.5,                 # Spotlight A: BPU Launch (7.5s for 10 cycles ~1.3 Hz)
            61.5,                 # Smooth cruise -> enter Spotlight B (Cycle 306)
            69.0,                 # Spotlight B: Rename WAW (7.5s for 10 cycles ~1.3 Hz)
            74.0,                 # Smooth cruise -> enter Spotlight C (Cycle 512)
            84.5,                 # Spotlight C: L1 D$ Miss + OoO 3D (10.5s for 22 cycles ~2.0 Hz)
            89.5,                 # Smooth cruise -> enter Spotlight D (Cycle 734)
            100.0,                # Spotlight D: Mispredict Flush + TAGE (10.5s for 22 cycles ~2.0 Hz)
            103.5,                # Smooth cruise -> enter Spotlight E (Cycle 906)
            108.0,                # Spotlight E: ROB 2W Commit (4.5s for 12 cycles ~2.5 Hz)
            110.5,                # Smooth exit cruise -> Cycle 1,000!
            132.0,                # Seg 4: Smooth Exp Ramp + Linux 5.0 + Epilogue
        ], dtype=np.float64)

        knots_c = np.array([
            0.0, 0.0, 0.0,
            1.8, 9.0, 18.0,
            116.0,
            126.0,
            306.0,
            316.0,
            512.0,
            534.0,
            734.0,
            756.0,
            906.0,
            918.0,
            1000.0,
            1038.0,
        ], dtype=np.float64)

        self.phi = self._pchip_eval(knots_t, knots_c, self.ts)
        self.f_vis = np.maximum(0.0, np.gradient(self.phi, self.dt))

        # Smooth non-aliasing CLK oscilloscope frequency:
        # 1:1 locked to posedge clk at <= 3.5 Hz (every slow-mo & Mode A tick!), smoothly compressed via tanh
        # up to ~12 Hz during rapid cruises so the square wave NEVER aliases on 30 fps video!
        f_scope = np.where(
            self.ts < 15.0,
            0.0,
            np.where(
                self.ts < 24.0,
                14.0 * (0.9 / 14.0) ** np.clip((self.ts - 15.0) / 9.0, 0.0, 1.0),
                np.where(
                    self.ts <= 110.5,
                    np.where(self.f_vis <= 3.5, self.f_vis, 3.5 + 8.5 * np.tanh((self.f_vis - 3.5) / 18.0)),
                    10.0 + 4.0 * np.clip((self.ts - 110.5) / 6.0, 0.0, 1.0),
                ),
            ),
        )
        self.clk_scope_phase = np.cumsum(f_scope) * self.dt
        self.f_scope = f_scope

        # Displayed equivalent real-world silicon frequency (156.94 MHz macro <-> true slow-mo Hz)
        self.f_disp_hz = np.zeros_like(self.ts)
        for i, t in enumerate(self.ts):
            if t < 15.0:
                self.f_disp_hz[i] = 156.94e6
            elif t < 24.0:
                u = (t - 15.0) / 9.0
                s = u * u * (3.0 - 2.0 * u)
                self.f_disp_hz[i] = 156.94e6 * ((0.9 / 156.94e6) ** s)
            elif t <= 110.5:
                self.f_disp_hz[i] = max(0.5, float(self.f_vis[i]))
            elif t < 116.5:
                u = (t - 110.5) / 6.0
                s = u * u * (3.0 - 2.0 * u)
                f0 = max(14.0, float(self.f_vis[int(110.5 / self.dt)]))
                self.f_disp_hz[i] = f0 * ((156.94e6 / f0) ** s)
            else:
                self.f_disp_hz[i] = 156.94e6

    @staticmethod
    def _pchip_eval(x: np.ndarray, y: np.ndarray, xq: np.ndarray) -> np.ndarray:
        h = np.diff(x)
        delta = np.diff(y) / h
        n = len(x)
        m = np.zeros(n, dtype=np.float64)
        for k in range(1, n - 1):
            if delta[k - 1] * delta[k] > 0:
                w1 = 2.0 * h[k] + h[k - 1]
                w2 = h[k] + 2.0 * h[k - 1]
                m[k] = (w1 + w2) / (w1 / delta[k - 1] + w2 / delta[k])
            else:
                m[k] = 0.0
        m[0] = delta[0]
        m[-1] = delta[-1]
        if abs(m[0]) > 3.0 * abs(delta[0]):
            m[0] = 3.0 * delta[0]
        if abs(m[-1]) > 3.0 * abs(delta[-1]):
            m[-1] = 3.0 * delta[-1]

        idx = np.clip(np.searchsorted(x, xq, side="right") - 1, 0, n - 2)
        hi = h[idx]
        s = (xq - x[idx]) / hi
        h00 = (2.0 * s**3) - (3.0 * s**2) + 1.0
        h10 = (s**3) - (2.0 * s**2) + s
        h01 = (-2.0 * s**3) + (3.0 * s**2)
        h11 = (s**3) - (s**2)
        return h00 * y[idx] + h10 * hi * m[idx] + h01 * y[idx + 1] + h11 * hi * m[idx + 1]

    def query(self, t: float) -> Tuple[float, float, float, float, float]:
        i = int(round(max(0.0, min(self.duration_s, t)) / self.dt))
        i = min(i, len(self.ts) - 1)
        return (
            float(self.phi[i]),
            float(self.f_vis[i]),
            float(self.clk_scope_phase[i]),
            float(self.f_scope[i]),
            float(self.f_disp_hz[i]),
        )


def format_hz(hz: float) -> str:
    if hz >= 1e6:
        return f"{hz / 1e6:.1f} MHz"
    if hz >= 1e3:
        return f"{hz / 1e3:.1f} kHz"
    return f"{hz:.1f} Hz"


if __name__ == "__main__":
    trace = build_1000_cycle_trace()
    tl = ContinuousClockTimeline()
    print(f"Trace cycles: {len(trace)} | Duration: {DURATION_S:.1f}s")
    for t in (15.0, 20.0, 24.0, 30.0, 38.0, 44.0, 46.5, 49.0, 52.8, 56.5, 59.0, 61.5, 65.2, 69.0, 71.5, 74.0, 79.2, 84.5, 87.0, 89.5, 94.5, 98.5, 100.0, 103.5, 106.0, 110.5, 115.0, 125.0):
        phi, fv, cp, fs, fd = tl.query(t)
        rec = trace[min(len(trace) - 1, int(phi))]
        print(f"  t={t:5.1f}s | cyc={phi:7.1f} | rate={fv:5.1f} c/s | mode={rec.mode:<12s} | ev={rec.event:<14s} | IPC={rec.ipc_rolling:.2f} | acc={rec.bpu_acc:.1f}%")
