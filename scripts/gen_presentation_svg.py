#!/usr/bin/env python3
"""Generate crisp, airy presentation SVG architecture overview (1:1 color-matched to SKY130A Route B silicon).

Design principles:
  - Spot-highlight 3 Hero Architectural Pillars (1 BPU, 2 2-Wide OoO Engine, 3 Sv32 MemBlock)
  - Supporting blocks stay quiet & ultra-minimal with generous whitespace
  - Crisp, airy slate-navy palette (not heavy black) with explicit font-family/size/weight for
    universal rendering across browsers, Inkscape, and librsvg
  - Authoritative v1.2 SKY130A Route B (9-Macro Logo + Dead-Port-Purged) metrics

Outputs:
  - docs/figures/arch_presentation_dark.svg
"""
from __future__ import annotations

import xml.etree.ElementTree as ET
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
OUT_SVG = REPO / "docs/figures/arch_presentation_dark.svg"


def build_presentation_svg() -> str:
    return """<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1600 880" width="1600" height="880">
  <defs>
    <linearGradient id="bg-grad" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#131C2E"/>
      <stop offset="100%" stop-color="#1B2840"/>
    </linearGradient>
    <style>
      .title    { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 24px; font-weight: 700; fill: #F8FAFC; }
      .sub      { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 12.5px; font-weight: 500; fill: #CBD5E1; }
      .kpi-v    { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 14px; font-weight: 700; fill: #F8FAFC; }
      .kpi-k    { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 11px; font-weight: 500; fill: #94A3B8; }
      .sec      { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 14px; font-weight: 700; }
      .tier-lbl { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 10.5px; font-weight: 700; }
      .hero-num { font-family: 'DejaVu Sans', sans-serif; font-size: 12px; font-weight: 700; fill: #0F172A; }
      .hero-t   { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 15px; font-weight: 700; fill: #F8FAFC; }
      .hero-m   { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 12px; font-weight: 700; }
      .hero-s   { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 11.5px; font-weight: 500; fill: #CBD5E1; }
      .box-t    { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 13.5px; font-weight: 700; fill: #F1F5F9; }
      .box-s    { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 11px; font-weight: 500; fill: #CBD5E1; }
      .q-t      { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 13px; font-weight: 700; fill: #CBD5E1; }
      .q-s      { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 10.8px; font-weight: 500; fill: #94A3B8; }
      .pill-t   { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 11px; font-weight: 700; fill: #F8FAFC; }
      .stat-k   { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 11px; font-weight: 500; fill: #94A3B8; }
      .stat-v   { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 14px; font-weight: 700; fill: #F8FAFC; }
      .stat-s   { font-family: 'DejaVu Sans Mono', 'Noto Mono', monospace; font-size: 10.5px; font-weight: 500; fill: #CBD5E1; }
      .note     { font-family: 'Noto Sans CJK SC', 'DejaVu Sans', sans-serif; font-size: 11.5px; font-weight: 500; fill: #94A3B8; }
      .arrow      { fill: none; stroke-width: 2.3; stroke-linecap: round; stroke-linejoin: round; }
      .arrow-dash { fill: none; stroke-width: 1.9; stroke-dasharray: 6 5; stroke-linecap: round; stroke-linejoin: round; }
    </style>
    <marker id="arr-cyan" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
      <path d="M 0 1 L 9 5 L 0 9 z" fill="#38BDF8"/>
    </marker>
    <marker id="arr-green" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
      <path d="M 0 1 L 9 5 L 0 9 z" fill="#34D399"/>
    </marker>
    <marker id="arr-amber" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
      <path d="M 0 1 L 9 5 L 0 9 z" fill="#FBBF24"/>
    </marker>
    <marker id="arr-purple" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
      <path d="M 0 1 L 9 5 L 0 9 z" fill="#C084FC"/>
    </marker>
    <marker id="arr-slate" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
      <path d="M 0 1 L 9 5 L 0 9 z" fill="#94A3B8"/>
    </marker>
  </defs>

  <!-- Crisp Airy Midnight-Slate Canvas -->
  <rect width="1600" height="880" fill="url(#bg-grad)"/>

  <!-- Header -->
  <text x="44" y="48" class="title">CoreKernel-O2 · v1.2 微架构亮点全景（SKY130A 9-Macro 真硅 1:1 映射）</text>
  <text x="44" y="73" class="sub">RV32IMAC_Sv32 · 2-Wide Out-of-Order · SKY130A 12T HS · 3250 × 2950 µm (9.59 mm²) · 245,925 StdCells</text>

  <!-- Top 5-Pill Verified Signoff Strip (clean, instant scan!) -->
  <g transform="translate(44, 88)">
    <rect x="0"    y="0" width="290" height="40" rx="8" fill="#1E2D45" stroke="#38BDF8" stroke-opacity="0.55" stroke-width="1.2"/>
    <text x="14"   y="17" class="kpi-k">Post-GRT 签核频率 (TT / SS / FF)</text>
    <text x="14"   y="33" class="kpi-v" fill="#38BDF8">156.9 / 92.1 / 234.8 MHz</text>

    <rect x="305"  y="0" width="290" height="40" rx="8" fill="#1E2D45" stroke="#818CF8" stroke-opacity="0.55" stroke-width="1.2"/>
    <text x="319"  y="17" class="kpi-k">① 3-Stage Overriding BPU</text>
    <text x="319"  y="33" class="kpi-v" fill="#A5B4FC">94.3% Acc · -31.1% Mispred</text>

    <rect x="610"  y="0" width="290" height="40" rx="8" fill="#1E2D45" stroke="#FBBF24" stroke-opacity="0.55" stroke-width="1.2"/>
    <text x="624"  y="17" class="kpi-k">② 2-Wide OoO 核心峰值吞吐</text>
    <text x="624"  y="33" class="kpi-v" fill="#FDE68A">Peak 1.986 IPC · 32-ROB</text>

    <rect x="915"  y="0" width="290" height="40" rx="8" fill="#1E2D45" stroke="#C084FC" stroke-opacity="0.55" stroke-width="1.2"/>
    <text x="929"  y="17" class="kpi-k">③ Sv32 8I/16D-TLB 实测加速</text>
    <text x="929"  y="33" class="kpi-v" fill="#D8B4FE">2.79× Linux Speedup</text>

    <rect x="1220" y="0" width="292" height="40" rx="8" fill="#1E2D45" stroke="#34D399" stroke-opacity="0.55" stroke-width="1.2"/>
    <text x="1234" y="17" class="kpi-k">真硅启动 OpenSBI + Linux 5.0</text>
    <text x="1234" y="33" class="kpi-v" fill="#6EE7B7">0.95s Boot · 8M RVFI 0 Err</text>
  </g>

  <!-- ======================================================================= -->
  <!-- HERO PILLAR 1: NW · 2-Tier 3-Stage Overriding BPU (Sky / Indigo)        -->
  <!-- ======================================================================= -->
  <rect x="44" y="150" width="336" height="402" rx="14" fill="#182742" stroke="#38BDF8" stroke-width="2.2"/>
  <circle cx="70" cy="178" r="12" fill="#38BDF8"/>
  <text x="70" y="182.5" text-anchor="middle" class="hero-num">1</text>
  <text x="92" y="183" class="sec" fill="#7DD3FC">3-Stage Overriding BPU</text>

  <!-- Tier 1: Overriding Ladder -->
  <rect x="62" y="202" width="300" height="222" rx="10" fill="#1D2F52" fill-opacity="0.65" stroke="#818CF8" stroke-opacity="0.6" stroke-width="1.3" stroke-dasharray="5 4"/>
  <text x="76" y="220" class="tier-lbl" fill="#A5B4FC">TIER 1 · 3-STAGE OVERRIDING LADDER</text>

  <rect x="76" y="230" width="272" height="48" rx="8" fill="#23375E" stroke="#6366F1" stroke-width="1.6"/>
  <text x="92" y="252" class="box-t">S1 · uBTB + RAS Peek</text>
  <text x="92" y="269" class="box-s">16-ent · 0-cyc 零拍预判</text>

  <rect x="76" y="294" width="272" height="54" rx="8" fill="#283E6B" stroke="#818CF8" stroke-width="1.9"/>
  <text x="92" y="317" class="box-t">S2 · FTB + TAGE-SC-L + Loop</text>
  <text x="92" y="336" class="hero-m" fill="#93C5FD">94.3% Acc · -31.1% · 1c 覆写</text>

  <rect x="76" y="364" width="272" height="48" rx="8" fill="#23375E" stroke="#6366F1" stroke-width="1.6"/>
  <text x="92" y="386" class="box-t">S3 · SC (GEHL) + ITTAGE</text>
  <text x="92" y="403" class="box-s">间接跳转专精 · 2c 精准覆写</text>

  <!-- Tiny ladder cascade ticks -->
  <path d="M 212 278 L 212 292" class="arrow" stroke="#818CF8" marker-end="url(#arr-cyan)"/>
  <path d="M 212 348 L 212 362" class="arrow" stroke="#818CF8" marker-end="url(#arr-cyan)"/>

  <!-- Tier 2: SRAM + FTQ Train Loop (clean & concise) -->
  <rect x="62" y="438" width="300" height="98" rx="10" fill="#1C2C46" stroke="#38BDF8" stroke-opacity="0.7" stroke-width="1.5" stroke-dasharray="5 4"/>
  <text x="76" y="457" class="tier-lbl" fill="#7DD3FC">TIER 2 · SRAM TABLES &amp; TRAIN LOOP</text>
  <text x="76" y="482" class="box-t">4×1KB OpenRAM + 16-Entry FTQ</text>
  <text x="76" y="503" class="box-s">104b O(1) 折叠历史 · 提交期 Port-0 训练</text>
  <text x="76" y="522" class="box-s" fill="#93C5FD">解耦取指预测 · 零投机污染</text>

  <!-- QUIET SUPPORTING: SW · IFU & L1 I$ (Clean, Minimal, Uncluttered!) -->
  <rect x="44" y="574" width="336" height="248" rx="14" fill="#192338" stroke="#475569" stroke-width="1.5"/>
  <text x="64" y="604" class="sec" fill="#94A3B8">SW · Fetch &amp; L1 I-Cache</text>

  <rect x="64" y="622" width="296" height="82" rx="8" fill="#202D45" stroke="#475569" stroke-width="1.3"/>
  <text x="82" y="652" class="q-t">4 KB VIPT L1 I-Cache</text>
  <text x="82" y="675" class="q-s">2×2KB OpenRAM (negedge 0-Logic)</text>
  <text x="82" y="693" class="q-s">8-ent iTLB · 64b/cyc</text>

  <rect x="64" y="720" width="296" height="82" rx="8" fill="#202D45" stroke="#475569" stroke-width="1.3"/>
  <text x="82" y="750" class="q-t">RVC Aligner + 8-Entry IBuf</text>
  <text x="82" y="773" class="q-s">16b/32b → 2-Wide 双指令流</text>
  <text x="82" y="791" class="q-s">F2 幽灵分支自纠正</text>

  <!-- ======================================================================= -->
  <!-- HERO PILLAR 2: CENTER + NE · 2-Wide OoO Core Engine (Emerald / Amber)   -->
  <!-- ======================================================================= -->
  <!-- Mid-End & Commit Column -->
  <rect x="416" y="150" width="320" height="672" rx="14" fill="#172A2E" stroke="#34D399" stroke-width="2.0"/>
  <circle cx="442" cy="178" r="12" fill="#34D399"/>
  <text x="442" y="182.5" text-anchor="middle" class="hero-num">2</text>
  <text x="464" y="183" class="sec" fill="#6EE7B7">2-Wide Rename &amp; 32-ROB</text>

  <!-- Quiet Decode -->
  <rect x="436" y="204" width="280" height="72" rx="8" fill="#1E303B" stroke="#475569" stroke-width="1.3"/>
  <text x="454" y="233" class="q-t">2-Wide Decode &amp; RVC</text>
  <text x="454" y="256" class="q-s">RV32IMAC_Zicsr_Zifencei</text>

  <!-- Hero Rename + 4-Chkpt -->
  <rect x="436" y="298" width="280" height="156" rx="10" fill="#1B3B3A" stroke="#34D399" stroke-width="2.0"/>
  <text x="454" y="326" class="hero-t">2-Wide Register Rename</text>
  <text x="454" y="349" class="box-s">sRAT / aRAT · 32-FreeList</text>
  <text x="454" y="370" class="box-s">消除 WAW / WAR 假依赖</text>
  <rect x="454" y="388" width="244" height="48" rx="7" fill="#2A1F2D" stroke="#FB7185" stroke-width="1.5"/>
  <text x="468" y="409" class="pill-t" fill="#FDA4AF">4-Checkpoint 投机快照</text>
  <text x="468" y="426" class="box-s">分支误预测 1 拍闪电回滚</text>

  <!-- Hero 32-Entry ROB -->
  <rect x="436" y="482" width="280" height="316" rx="10" fill="#213537" stroke="#FBBF24" stroke-width="2.0"/>
  <text x="454" y="512" class="hero-t" fill="#FDE68A">32-Entry ROB（按序提交）</text>
  <text x="454" y="537" class="hero-m" fill="#FBBF24">Peak 1.986 IPC · 2W 成对退休</text>
  <text x="454" y="560" class="hero-s">精确异常 · 中断 · FENCE.I 定序</text>

  <!-- Crisp Centered 6-Slot ROB Ring Strip -->
  <g transform="translate(454, 586)">
    <rect x="0"   y="0" width="36" height="44" rx="6" fill="#78350F" stroke="#FBBF24" stroke-width="1.6"/>
    <rect x="42"  y="0" width="36" height="44" rx="6" fill="#78350F" stroke="#FBBF24" stroke-width="1.6"/>
    <rect x="84"  y="0" width="36" height="44" rx="6" fill="#065F46" stroke="#34D399" stroke-width="1.6"/>
    <rect x="126" y="0" width="36" height="44" rx="6" fill="#065F46" stroke="#34D399" stroke-width="1.6"/>
    <rect x="168" y="0" width="36" height="44" rx="6" fill="#1E293B" stroke="#64748B" stroke-width="1.2"/>
    <rect x="210" y="0" width="34" height="44" rx="6" fill="#1E293B" stroke="#64748B" stroke-width="1.2"/>
    <text x="18"  y="27" text-anchor="middle" class="pill-t">H0</text>
    <text x="60"  y="27" text-anchor="middle" class="pill-t">H1</text>
    <text x="102" y="27" text-anchor="middle" class="pill-t">✓</text>
    <text x="144" y="27" text-anchor="middle" class="pill-t">✓</text>
    <text x="186" y="27" text-anchor="middle" class="pill-t">…</text>
    <text x="227" y="27" text-anchor="middle" class="pill-t">T</text>
  </g>

  <text x="454" y="666" class="box-s">释放旧 PRF · 驱动 BPU 无污染训练</text>
  <rect x="454" y="688" width="244" height="88" rx="8" fill="#142C2A" stroke="#34D399" stroke-opacity="0.7" stroke-width="1.3"/>
  <text x="468" y="713" class="pill-t" fill="#6EE7B7">OpenSBI + Linux 5.0 + BusyBox</text>
  <text x="468" y="736" class="box-s">0.95s 真硅启动 · 55.93M 指令</text>
  <text x="468" y="758" class="box-s">8M 锁步 RVFI Diff-Test = 0 错</text>

  <!-- NE · OoO Issue & Execution Backend -->
  <rect x="772" y="150" width="548" height="402" rx="14" fill="#27211B" stroke="#F59E0B" stroke-width="2.2"/>
  <circle cx="798" cy="178" r="12" fill="#FBBF24"/>
  <text x="798" y="182.5" text-anchor="middle" class="hero-num">2</text>
  <text x="820" y="183" class="sec" fill="#FDE68A">乱序发射与 3-Pipe 执行（3×8 IQ + 64-PRF）</text>

  <!-- 3x8 Split IQs (Microarchitecturally exact: IQ_ALU0 -> ALU0/BRU, IQ_ALU1 -> ALU1/MDU/CSR) -->
  <rect x="792" y="206" width="146" height="82" rx="8" fill="#372B1C" stroke="#FBBF24" stroke-width="1.7"/>
  <text x="808" y="236" class="box-t">IQ_ALU0 (8)</text>
  <text x="808" y="258" class="box-s">ALU0 / BRU</text>
  <text x="808" y="275" class="box-s">8×8 年龄择老</text>

  <rect x="792" y="306" width="146" height="82" rx="8" fill="#372B1C" stroke="#FBBF24" stroke-width="1.7"/>
  <text x="808" y="336" class="box-t">IQ_ALU1 (8)</text>
  <text x="808" y="358" class="box-s">ALU1 / MDU / CSR</text>
  <text x="808" y="375" class="box-s">定序指令管控</text>

  <rect x="792" y="406" width="146" height="82" rx="8" fill="#2E2242" stroke="#C084FC" stroke-width="1.7"/>
  <text x="808" y="436" class="box-t">IQ_MEM (8)</text>
  <text x="808" y="458" class="box-s">Load / Store</text>
  <text x="808" y="475" class="box-s">AMO / FENCE</text>

  <!-- Unified 64-PRF (strictly centered!) -->
  <rect x="968" y="206" width="108" height="282" rx="9" fill="#3F2E1A" stroke="#FBBF24" stroke-width="1.9"/>
  <text x="1022" y="324" text-anchor="middle" class="hero-t" fill="#FDE68A">64-PRF</text>
  <text x="1022" y="348" text-anchor="middle" class="box-s">64 × 32b</text>
  <text x="1022" y="368" text-anchor="middle" class="box-s">6R3W</text>
  <text x="1022" y="390" text-anchor="middle" class="box-s" fill="#FDE68A">3-CDB 旁路</text>

  <!-- Quiet Execution Pipes -->
  <rect x="1106" y="206" width="194" height="82" rx="8" fill="#2B2724" stroke="#64748B" stroke-width="1.4"/>
  <text x="1122" y="238" class="q-t">EX0 · ALU0 + BRU</text>
  <text x="1122" y="262" class="q-s">1c 加法 · 分支 1c 冲刷</text>

  <rect x="1106" y="306" width="194" height="82" rx="8" fill="#2B2724" stroke="#64748B" stroke-width="1.4"/>
  <text x="1122" y="338" class="q-t">EX1 · ALU1 + MDU + CSR</text>
  <text x="1122" y="362" class="q-s">3c Booth 乘 · M/S/U 特权</text>

  <rect x="1106" y="406" width="194" height="82" rx="8" fill="#2A223A" stroke="#A855F7" stroke-opacity="0.7" stroke-width="1.4"/>
  <text x="1122" y="438" class="q-t" fill="#E9D5FF">EX2 · AGU 访存通道</text>
  <text x="1122" y="462" class="q-s">VA = rs1 + imm → MMU</text>

  <!-- 3-Wide CDB Strip -->
  <rect x="792" y="506" width="508" height="30" rx="6" fill="#422B10" stroke="#FBBF24" stroke-width="1.3"/>
  <text x="1046" y="525.5" text-anchor="middle" class="pill-t" fill="#FDE68A">3-Wide CDB 公共数据总线 · 单拍广播唤醒 IQ + 回写 64-PRF &amp; 32-ROB</text>

  <!-- ======================================================================= -->
  <!-- HERO PILLAR 3: SE · Sv32 MemBlock & L1 D$ (Violet / Purple)             -->
  <!-- ======================================================================= -->
  <rect x="772" y="574" width="548" height="248" rx="14" fill="#231938" stroke="#C084FC" stroke-width="2.2"/>
  <circle cx="798" cy="602" r="12" fill="#C084FC"/>
  <text x="798" y="606.5" text-anchor="middle" class="hero-num">3</text>
  <text x="820" y="607" class="sec" fill="#E9D5FF">Sv32 MMU &amp; Coherent MemBlock</text>

  <!-- Hero Sv32 TLB + Coherent PTW -->
  <rect x="792" y="624" width="248" height="88" rx="9" fill="#311E50" stroke="#C084FC" stroke-width="1.9"/>
  <text x="808" y="650" class="hero-t">Sv32 8I/16D-TLB + PTW</text>
  <text x="808" y="672" class="hero-m" fill="#E9D5FF">2.79× Linux 实测加速</text>
  <text x="808" y="693" class="box-s">SQ 侦听 + D$ P1 一致性漫游</text>

  <!-- Quiet 8-LQ / 8-SQ -->
  <rect x="792" y="724" width="248" height="78" rx="8" fill="#281F3D" stroke="#64748B" stroke-width="1.3"/>
  <text x="808" y="753" class="q-t">8-LQ / 8-SQ + STLF</text>
  <text x="808" y="776" class="q-s">字节级前递 · 违例检测</text>

  <!-- Hero 4 KB WB D-Cache -->
  <rect x="1058" y="624" width="242" height="178" rx="9" fill="#311E50" stroke="#D8B4FE" stroke-width="1.9"/>
  <text x="1076" y="654" class="hero-t">4 KB VIPT L1 D-Cache</text>
  <text x="1076" y="678" class="box-s">2×2KB OpenRAM (Write-Back)</text>
  <text x="1076" y="700" class="box-s">1-MSHR · RV32A AMO</text>
  <text x="1076" y="722" class="box-s">FENCE.I 脏行一致性冲刷</text>
  <line x1="1076" y1="742" x2="1282" y2="742" stroke="#64748B" stroke-opacity="0.5" stroke-width="1"/>
  <text x="1076" y="766" class="q-s">→ 64b Burst RAM · 32b MMIO</text>
  <text x="1076" y="786" class="q-s">  CLINT · PLIC · UART16550</text>

  <!-- ======================================================================= -->
  <!-- RIGHTMOST COLUMN: NE DRC=0 Logo Macro + v1.2 Route B Silicon Signoff    -->
  <!-- ======================================================================= -->
  <rect x="1348" y="150" width="208" height="236" rx="14" fill="#1C2436" stroke="#FBBF24" stroke-width="1.9"/>
  <text x="1452" y="178" text-anchor="middle" class="sec" fill="#FDE68A">NE 宏槽位 · met5 徽标</text>
  <rect x="1368" y="194" width="168" height="126" rx="9" fill="#131B2E" stroke="#FBBF24" stroke-width="1.5"/>
  <text x="1452" y="232" text-anchor="middle" class="hero-t" fill="#FBBF24">ANTIGRAVITY</text>
  <text x="1452" y="258" text-anchor="middle" class="box-t" fill="#38BDF8">A · 130 nm</text>
  <text x="1452" y="282" text-anchor="middle" class="box-s">312 × 300 µm</text>
  <text x="1452" y="303" text-anchor="middle" class="pill-t" fill="#6EE7B7">DRC = 0 met5 Logo</text>
  <text x="1452" y="344" text-anchor="middle" class="note">8× OpenRAM + 1× Logo</text>
  <text x="1452" y="365" text-anchor="middle" class="note">兼作 CK-013 PLL 宏槽位</text>

  <rect x="1348" y="406" width="208" height="416" rx="14" fill="#192338" stroke="#475569" stroke-width="1.6"/>
  <text x="1368" y="436" class="sec" fill="#F1F5F9">v1.2 Route B 真硅实测</text>
  <line x1="1368" y1="448" x2="1536" y2="448" stroke="#334155" stroke-width="1"/>

  <text x="1368" y="474" class="stat-k">工艺库</text>
  <text x="1368" y="494" class="stat-v">SKY130A 12T HS</text>

  <text x="1368" y="526" class="stat-k">面积与规模（9 宏）</text>
  <text x="1368" y="546" class="stat-v" fill="#7DD3FC">245,925 StdCells</text>
  <text x="1368" y="564" class="stat-s">3250×2950 µm (9.59 mm²)</text>

  <text x="1368" y="596" class="stat-k">Post-Synth / Post-CTS</text>
  <text x="1368" y="616" class="stat-v" fill="#6EE7B7">188.5 / 160.1 MHz</text>

  <text x="1368" y="648" class="stat-k">Post-GRT 频率（签核）</text>
  <text x="1368" y="668" class="stat-v" fill="#FDE68A">156.9 MHz TT</text>
  <text x="1368" y="686" class="stat-s">SS 92.1 · FF 234.8 MHz</text>

  <text x="1368" y="718" class="stat-k">GRT 绕线溢出 · Hold</text>
  <text x="1368" y="738" class="stat-v" fill="#6EE7B7">5 / 246,478 nets</text>
  <text x="1368" y="756" class="stat-s">3-Corner Hold 全角 MET</text>

  <text x="1368" y="788" class="stat-k">Linux 5.0 真硅实测</text>
  <text x="1368" y="808" class="stat-v" fill="#38BDF8">0.95s → BusyBox</text>

  <!-- ======================================================================= -->
  <!-- CLEAN ORTHOGONAL SIGNAL FLOW ARROWS (Zero disconnected or broken lines!)-->
  <!-- ======================================================================= -->
  <!-- BPU/FTQ -> L1 I$ -->
  <path d="M 212 536 L 212 620" class="arrow" stroke="#38BDF8" marker-end="url(#arr-cyan)"/>
  <!-- IBuf -> 2W Decode -->
  <path d="M 360 760 L 398 760 L 398 240 L 434 240" class="arrow" stroke="#38BDF8" marker-end="url(#arr-cyan)"/>
  <!-- Decode -> Rename -> ROB -->
  <path d="M 576 276 L 576 296" class="arrow" stroke="#34D399" marker-end="url(#arr-green)"/>
  <path d="M 576 454 L 576 480" class="arrow" stroke="#34D399" marker-end="url(#arr-green)"/>
  <!-- Rename -> 3x8 IQ Dispatch Spine (fully connected!) -->
  <path d="M 716 376 L 754 376 L 754 247 L 790 247" class="arrow" stroke="#34D399" marker-end="url(#arr-green)"/>
  <path d="M 754 347 L 790 347" class="arrow" stroke="#34D399" marker-end="url(#arr-green)"/>
  <path d="M 754 376 L 754 447 L 790 447" class="arrow" stroke="#C084FC" marker-end="url(#arr-purple)"/>
  <circle cx="754" cy="376" r="3.5" fill="#34D399"/>
  <circle cx="754" cy="347" r="3.5" fill="#34D399"/>

  <!-- IQ -> 64-PRF (all 3 lanes with arrows!) -->
  <path d="M 938 247 L 966 247" class="arrow" stroke="#FBBF24" marker-end="url(#arr-amber)"/>
  <path d="M 938 347 L 966 347" class="arrow" stroke="#FBBF24" marker-end="url(#arr-amber)"/>
  <path d="M 938 447 L 966 447" class="arrow" stroke="#C084FC" marker-end="url(#arr-purple)"/>

  <!-- 64-PRF -> EX0 / EX1 / EX2 (all 3 lanes with arrows!) -->
  <path d="M 1076 247 L 1104 247" class="arrow" stroke="#FBBF24" marker-end="url(#arr-amber)"/>
  <path d="M 1076 347 L 1104 347" class="arrow" stroke="#FBBF24" marker-end="url(#arr-amber)"/>
  <path d="M 1076 447 L 1104 447" class="arrow" stroke="#C084FC" marker-end="url(#arr-purple)"/>

  <!-- EX2 AGU -> MemBlock -->
  <path d="M 1203 488 L 1203 622" class="arrow" stroke="#C084FC" marker-end="url(#arr-purple)"/>

  <!-- 3-Wide CDB Writeback Return -> 32-ROB -->
  <path d="M 792 521 L 754 521 L 754 558 L 718 558" class="arrow-dash" stroke="#FBBF24" marker-end="url(#arr-amber)"/>

  <!-- Commit-time BPU Train Feedback (routed cleanly below SW box at y=836 — ZERO box/text crossing!) -->
  <path d="M 576 798 L 576 838 L 22 838 L 22 486 L 60 486" class="arrow-dash" stroke="#38BDF8" marker-end="url(#arr-cyan)"/>

  <!-- Clean Bottom Footnote -->
  <text x="44" y="864" class="note">虚线回环：32-ROB 提交期经 FTQ 无污染训练 BPU（Port-0），3-Wide CDB 广播唤醒并回写 ROB · 聚焦高亮 ①②③ 三大核心亮点，细粒度逐级时序见 L2A/L2B 工程图</text>
</svg>
"""


def main() -> None:
    OUT_SVG.parent.mkdir(parents=True, exist_ok=True)
    OUT_SVG.write_text(build_presentation_svg(), encoding="utf-8")
    ET.parse(OUT_SVG)
    print(f"[SVG] Wrote & XML-validated presentation overview: {OUT_SVG.relative_to(REPO)}")


if __name__ == "__main__":
    main()
