#!/usr/bin/env python3
"""Authentic XiangShan-Style Hardware Microarchitecture Schematic & Interactive HTML
Generator for CoreKernel-O2 (RV32IMAC_Zicsr_Zifencei + M/S/U + Sv32, SKY130A 130 nm).

Visual grammar modeled directly after OpenXiangShan (Nanhu / Kunminghu) academic
architecture schematics:
  - Crisp, minimal geometric hardware blocks (1-2 short lines ONLY; ZERO walls of text)
  - Real hardware symbols: Slotted Queues/FIFOs, Trapezoid MUXes, Vertical Pipeline
    Capture Register Bars, Multi-Bank OpenRAM Array Blocks, Parallel Execution Lanes
  - Dedicated whitespace Manhattan bus corridors with zero wire/label collisions
  - Subtle vertical dashed pipeline stage dividers across the core pipeline
  - All deep specs, RTL paths, verified SKY130A/Linux metrics, and frozen `.svh`
    structs live in the interactive HTML Right Inspector Panel (shown on click).

Generates:
  1. docs/figures/arch_l0_soc_top.svg
  2. docs/figures/arch_l1_cpu_pipeline.svg
  3. docs/figures/arch_l2_frontend_bpu.svg
  4. docs/figures/arch_l2_backend_memblock.svg
  5. docs/figures/corekernel_arch_interactive.html
"""

from __future__ import annotations

import html
import json
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple


REPO_ROOT = Path(__file__).resolve().parents[1]
OUT_DIR = REPO_ROOT / "docs" / "figures"

# ---------------------------------------------------------------------------
# XiangShan Domain Palette (aligned 1-to-1 with render_real_layout.py!)
#   (region_bg, border, unit_bg, title_fg, accent)
# ---------------------------------------------------------------------------
DOMAINS = {
    "frontend": ("#eff6ff", "#3b82f6", "#ffffff", "#1e3a8a", "#2563eb"),
    "bpu":      ("#eef2ff", "#6366f1", "#ffffff", "#312e81", "#4f46e5"),
    "midend":   ("#ecfdf5", "#10b981", "#ffffff", "#065f46", "#059669"),
    "backend":  ("#fffbeb", "#f59e0b", "#ffffff", "#78350f", "#d97706"),
    "memblock": ("#faf5ff", "#8b5cf6", "#ffffff", "#4c1d95", "#7c3aed"),
    "uncore":   ("#f8fafc", "#64748b", "#ffffff", "#1e293b", "#475569"),
    "sram":     ("#fff7ed", "#ea580c", "#fffaf5", "#9a3412", "#ea580c"),
    "verify":   ("#f0fdf4", "#16a34a", "#ffffff", "#14532d", "#16a34a"),
}

WIRES = {
    "dataflow": ("#1d4ed8", 1.9, "",    "arr-blue"),
    "fetch":    ("#0284c7", 1.9, "",    "arr-sky"),
    "bypass":   ("#059669", 1.8, "6,4", "arr-green"),
    "redirect": ("#dc2626", 2.0, "",    "arr-red"),
    "flush":    ("#e11d48", 1.7, "6,4", "arr-crimson"),
    "memory":   ("#7c3aed", 1.9, "",    "arr-purple"),
    "train":    ("#d97706", 1.7, "5,3", "arr-amber"),
    "bus":      ("#334155", 2.4, "",    "arr-slate"),
}


def esc(s: str) -> str:
    return html.escape(s, quote=True)


# ---------------------------------------------------------------------------
# Authentic Hardware Schematic SVG Builder
# ---------------------------------------------------------------------------
class SchematicSvg:
    def __init__(self, width: int, height: int, svg_id: str, title: str, subtitle: str) -> None:
        self.w = width
        self.h = height
        self.svg_id = svg_id
        self.title = title
        self.subtitle = subtitle
        self.layers: Dict[str, List[str]] = {
            "grid": [],
            "regions": [],
            "wires_under": [],
            "nodes": [],
            "wires": [],
            "top": [],
        }

    def stage_columns(self, cols: Sequence[Tuple[float, float, str, str]], y_top: float, y_bot: float) -> None:
        """Draw subtle XiangShan vertical dashed pipeline-stage dividers + clean stage headers."""
        parts = ['<g class="stage-grid">']
        for i, (x0, x1, code, accent) in enumerate(cols):
            cx = 0.5 * (x0 + x1)
            parts.append(
                f'<rect x="{x0+2:.1f}" y="{y_top}" width="{x1-x0-4:.1f}" height="22" rx="4" '
                f'fill="{accent}" fill-opacity="0.10" stroke="{accent}" stroke-opacity="0.30" stroke-width="0.9"/>'
                f'<text x="{cx:.1f}" y="{y_top+14.5}" text-anchor="middle" class="st-hdr" fill="{accent}">{esc(code)}</text>'
            )
            if i > 0:
                parts.append(
                    f'<line x1="{x0:.1f}" y1="{y_top+26}" x2="{x0:.1f}" y2="{y_bot}" '
                    f'stroke="#cbd5e1" stroke-width="1" stroke-dasharray="4,5" opacity="0.8"/>'
                )
        parts.append("</g>")
        self.layers["grid"].append("".join(parts))

    def region(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        domain: str,
        module_id: str = "",
        drill: str = "",
        drill_lbl: str = "",
        dashed: bool = False,
    ) -> None:
        rbg, brd, _, tfg, acc = DOMAINS[domain]
        dash = ' stroke-dasharray="6,4"' if dashed else ""
        attrs = []
        if module_id:
            attrs.append(f'data-module-id="{esc(module_id)}"')
        if drill:
            attrs.append(f'data-drill="{esc(drill)}"')
        cls = "arch-container clickable" if (module_id or drill) else "arch-container"
        attr_s = (" " + " ".join(attrs)) if attrs else ""

        parts = [f'<g class="{cls}"{attr_s}>']
        parts.append(
            f'<rect class="reg-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="11" '
            f'fill="{rbg}" fill-opacity="0.62" stroke="{brd}" stroke-width="1.5"{dash}/>'
        )
        # Clean floating corner title pill (accurate width for ASCII + wide symbols!)
        tw = sum(10.5 if ord(c) > 127 else 6.8 for c in title) + 22
        parts.append(
            f'<rect class="reg-tab" x="{x+10}" y="{y-10}" width="{tw:.1f}" height="20" rx="5" '
            f'fill="#ffffff" stroke="{brd}" stroke-width="1.2"/>'
            f'<text x="{x+20}" y="{y+3.5}" class="reg-title" fill="{tfg}">{esc(title)}</text>'
        )
        if drill:
            lbl = drill_lbl or f"Expand {drill.upper()}"
            pw = len(lbl) * 6.0 + 24
            px = x + w - pw - 10
            parts.append(
                f'<g class="drill-pill" data-drill="{esc(drill)}">'
                f'<rect x="{px:.1f}" y="{y-10}" width="{pw:.1f}" height="20" rx="10" fill="{acc}"/>'
                f'<text x="{px+pw/2:.1f}" y="{y+3.5}" text-anchor="middle" class="pill-txt" fill="#ffffff">&#8853; {esc(lbl)}</text>'
                f'</g>'
            )
        parts.append("</g>")
        self.layers["regions"].append("".join(parts))

    def tier_box(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        accent: str = "#4f46e5",
        fill: str = "#eef2ff",
        title_fg: str = "#312e81",
    ) -> None:
        """Subtle dashed sub-tier container for 2-tier BPU cognitive separation."""
        tw = sum(9.5 if ord(c) > 127 else 6.0 for c in title) + 18
        parts = ['<g class="tier-group">']
        parts.append(
            f'<rect class="tier-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="8" '
            f'fill="{fill}" fill-opacity="0.48" stroke="{accent}" stroke-opacity="0.65" '
            f'stroke-width="1.3" stroke-dasharray="5,4"/>'
        )
        parts.append(
            f'<rect class="reg-tab" x="{x+10}" y="{y-9}" width="{tw:.1f}" height="18" rx="4" '
            f'fill="#ffffff" stroke="{accent}" stroke-opacity="0.75" stroke-width="1.0"/>'
            f'<text x="{x+18}" y="{y+3.2}" class="tier-title" fill="{title_fg}">{esc(title)}</text>'
        )
        parts.append("</g>")
        self.layers["regions"].append("".join(parts))

    def unit(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        sub: str = "",
        domain: str = "backend",
        module_id: str = "",
        drill: str = "",
        tint: bool = False,
        title_fs: float = 11.5,
        hero: str = "",
        quiet: bool = False,
        sub2: str = "",
    ) -> None:
        """Crisp XiangShan hardware block supporting hero spotlight & quiet minimal modes."""
        rbg, brd, ubg, tfg, acc = DOMAINS[domain]
        if quiet:
            fill = "#f8fafc"
            stroke = "#cbd5e1"
            sw = 1.25
            tfg_use = "#334155"
        elif hero:
            fill = rbg
            stroke = acc
            sw = 2.3
            tfg_use = tfg
        else:
            fill = rbg if tint else ubg
            stroke = brd
            sw = 1.6
            tfg_use = tfg

        attrs = [f'data-module-id="{esc(module_id)}"'] if module_id else []
        if drill:
            attrs.append(f'data-drill="{esc(drill)}"')
        cls = "arch-node" + (" drillable" if drill else "") + (" hero-node" if hero else "") + (" quiet-node" if quiet else "")

        avail = w - 12
        tfs = title_fs if len(title) * (title_fs * 0.60) <= avail else max(8.4, avail / max(len(title) * 0.60, 1.0))
        sfs = 9.2 if len(sub) * (9.2 * 0.64) <= avail else max(7.2, avail / max(len(sub) * 0.64, 1.0))
        s2fs = 8.6 if len(sub2) * (8.6 * 0.64) <= avail else max(7.0, avail / max(len(sub2) * 0.64, 1.0))

        cx, cy = x + 0.5 * w, y + 0.5 * h
        parts = [f'<g class="{cls}" {" ".join(attrs)}>']
        if not quiet:
            shadow_op = "0.10" if hero else "0.06"
            parts.append(f'<rect x="{x+1.5}" y="{y+2.5 if hero else y+2}" width="{w}" height="{h}" rx="7" fill="#0f172a" fill-opacity="{shadow_op}"/>')
        parts.append(f'<rect class="node-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="7" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"/>')
        if not quiet:
            bar_h = 5 if hero else 4
            parts.append(f'<path d="M {x+6} {y} H {x+w-6} Q {x+w} {y} {x+w} {y+bar_h} H {x} Q {x} {y} {x+6} {y} Z" fill="{stroke}" fill-opacity="0.90"/>')
        if hero:
            # Crisp numbered spotlight badge (e.g. "1", "2", "3") in top-left corner
            parts.append(
                f'<circle cx="{x+14}" cy="{y+15}" r="9.5" fill="{acc}"/>'
                f'<text x="{x+14}" y="{y+18.5}" text-anchor="middle" class="hero-num" fill="#ffffff">{esc(hero)}</text>'
            )
        if sub and sub2:
            parts.append(f'<text x="{cx:.1f}" y="{cy-9.0:.1f}" text-anchor="middle" class="u-title" style="font-size:{tfs:.1f}px" fill="{tfg_use}">{esc(title)}</text>')
            parts.append(f'<text x="{cx:.1f}" y="{cy+5.5:.1f}" text-anchor="middle" class="u-sub" style="font-size:{sfs:.1f}px" fill="{acc if hero else "#475569"}">{esc(sub)}</text>')
            parts.append(f'<text x="{cx:.1f}" y="{cy+18.5:.1f}" text-anchor="middle" class="u-sub" style="font-size:{s2fs:.1f}px">{esc(sub2)}</text>')
        elif sub:
            parts.append(f'<text x="{cx:.1f}" y="{cy-2.5:.1f}" text-anchor="middle" class="u-title" style="font-size:{tfs:.1f}px" fill="{tfg_use}">{esc(title)}</text>')
            parts.append(f'<text x="{cx:.1f}" y="{cy+11.5:.1f}" text-anchor="middle" class="u-sub" style="font-size:{sfs:.1f}px" fill="{acc if hero else "#475569"}">{esc(sub)}</text>')
        else:
            parts.append(f'<text x="{cx:.1f}" y="{cy+4.5:.1f}" text-anchor="middle" class="u-title" style="font-size:{tfs:.1f}px" fill="{tfg_use}">{esc(title)}</text>')
        parts.append("</g>")
        self.layers["nodes"].append("".join(parts))

    def queue_box(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        cap: str,
        domain: str,
        module_id: str,
        orient: str = "h",
        slots: int = 5,
        drill: str = "",
        quiet: bool = False,
        hero: str = "",
    ) -> None:
        """Authentic slotted hardware Queue / FIFO / Buffer symbol."""
        rbg, brd, _, tfg, acc = DOMAINS[domain]
        stroke = "#cbd5e1" if quiet else (acc if hero else brd)
        sw = 1.25 if quiet else (2.2 if hero else 1.7)
        tfg_use = "#334155" if quiet else tfg
        fill = "#f8fafc" if quiet else "#ffffff"

        attrs = [f'data-module-id="{esc(module_id)}"']
        if drill:
            attrs.append(f'data-drill="{esc(drill)}"')
        cls = "arch-node" + (" drillable" if drill else "") + (" hero-node" if hero else "") + (" quiet-node" if quiet else "")

        parts = [f'<g class="{cls}" {" ".join(attrs)}>']
        if not quiet:
            parts.append(f'<rect x="{x+1.5}" y="{y+2}" width="{w}" height="{h}" rx="6" fill="#0f172a" fill-opacity="0.06"/>')
        parts.append(f'<rect class="node-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="6" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"/>')

        # Subtle internal queue slot dividers (real FIFO visual cue!)
        if orient == "v":
            step = h / slots
            for i in range(1, slots):
                sy = y + i * step
                parts.append(f'<line x1="{x+3}" y1="{sy:.1f}" x2="{x+w-3}" y2="{sy:.1f}" stroke="{stroke}" stroke-opacity="0.28" stroke-width="1"/>')
            parts.append(f'<rect x="{x+2}" y="{y+2}" width="{w-4}" height="{step-2:.1f}" rx="4" fill="{rbg}" fill-opacity="{0.35 if quiet else 0.75}"/>')
        else:
            step = w / slots
            for i in range(1, slots):
                sx = x + i * step
                parts.append(f'<line x1="{sx:.1f}" y1="{y+3}" x2="{sx:.1f}" y2="{y+h-3}" stroke="{stroke}" stroke-opacity="0.28" stroke-width="1"/>')
            parts.append(f'<rect x="{x+2}" y="{y+2}" width="{step-2:.1f}" height="{h-4}" rx="4" fill="{rbg}" fill-opacity="{0.35 if quiet else 0.75}"/>')

        if hero:
            parts.append(
                f'<circle cx="{x+13}" cy="{y+13}" r="8.5" fill="{acc}"/>'
                f'<text x="{x+13}" y="{y+16.2}" text-anchor="middle" class="hero-num" fill="#ffffff">{esc(hero)}</text>'
            )

        # Clean centered label pill so text never collides with slot dividers
        cx, cy = x + 0.5 * w, y + 0.5 * h
        pw = min(w - 8, max(len(title) * 6.8, len(cap) * 6.0) + 14)
        ph = min(h - 8, 32)
        parts.append(
            f'<rect class="q-pill" x="{cx-pw/2:.1f}" y="{cy-ph/2:.1f}" width="{pw:.1f}" height="{ph:.1f}" rx="4" '
            f'fill="#ffffff" fill-opacity="0.94" stroke="{stroke}" stroke-opacity="0.30" stroke-width="0.8"/>'
        )
        tfs = 11.2 if len(title) * 6.7 <= pw - 8 else max(8.4, (pw - 8) / max(len(title) * 0.60, 1.0))
        cfs = 9.2 if len(cap) * 5.9 <= pw - 8 else max(7.2, (pw - 8) / max(len(cap) * 0.64, 1.0))
        parts.append(f'<text x="{cx:.1f}" y="{cy-1.5:.1f}" text-anchor="middle" class="u-title" style="font-size:{tfs:.1f}px" fill="{tfg_use}">{esc(title)}</text>')
        parts.append(f'<text x="{cx:.1f}" y="{cy+10.5:.1f}" text-anchor="middle" class="u-sub" style="font-size:{cfs:.1f}px">{esc(cap)}</text>')
        parts.append("</g>")
        self.layers["nodes"].append("".join(parts))

    def sram_block(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        cap: str,
        module_id: str,
        banks: int = 2,
        accent: str = "#ea580c",
        drill: str = "",
    ) -> None:
        """Compact authentic OpenRAM / Hard-Macro array symbol with mini bitcell banks."""
        attrs = [f'data-module-id="{esc(module_id)}"', 'data-sram="1"', 'data-layer="sram"']
        if drill:
            attrs.append(f'data-drill="{esc(drill)}"')
        cls = "arch-node sram-node" + (" drillable" if drill else "")

        parts = [f'<g class="{cls}" {" ".join(attrs)}>']
        parts.append(f'<rect x="{x+1.5}" y="{y+2}" width="{w}" height="{h}" rx="6" fill="#0f172a" fill-opacity="0.07"/>')
        parts.append(f'<rect class="node-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="6" fill="#ffffff" stroke="{accent}" stroke-width="2.0"/>')
        # Mini bitcell bank bars along bottom strip
        bar_h = min(13.0, h * 0.25)
        bar_y = y + h - bar_h - 5
        gap = 4.0
        bw = (w - 12 - gap * (banks - 1)) / banks
        for i in range(banks):
            bx = x + 6 + i * (bw + gap)
            parts.append(
                f'<rect x="{bx:.1f}" y="{bar_y:.1f}" width="{bw:.1f}" height="{bar_h:.1f}" rx="2" '
                f'fill="{accent}" fill-opacity="0.18" stroke="{accent}" stroke-width="0.9"/>'
            )
            # Tiny internal wordline/bitline crosshair
            parts.append(
                f'<line x1="{bx+bw/2:.1f}" y1="{bar_y:.1f}" x2="{bx+bw/2:.1f}" y2="{bar_y+bar_h:.1f}" stroke="{accent}" stroke-opacity="0.45" stroke-width="0.7"/>'
                f'<line x1="{bx:.1f}" y1="{bar_y+bar_h/2:.1f}" x2="{bx+bw:.1f}" y2="{bar_y+bar_h/2:.1f}" stroke="{accent}" stroke-opacity="0.45" stroke-width="0.7"/>'
            )
        cx = x + 0.5 * w
        ty = y + (bar_y - y) * 0.44
        avail = w - 12
        tfs = 10.8 if len(title) * 6.5 <= avail else max(8.4, avail / max(len(title) * 0.60, 1.0))
        cfs = 9.2 if len(cap) * 5.9 <= avail else max(7.2, avail / max(len(cap) * 0.64, 1.0))
        parts.append(f'<text x="{cx:.1f}" y="{ty:.1f}" text-anchor="middle" class="u-title" style="font-size:{tfs:.1f}px" fill="{accent}">{esc(title)}</text>')
        parts.append(f'<text x="{cx:.1f}" y="{ty+12.5:.1f}" text-anchor="middle" class="u-sub" style="font-size:{cfs:.1f}px">{esc(cap)}</text>')
        parts.append("</g>")
        self.layers["nodes"].append("".join(parts))

    def mux(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        label: str = "MUX",
        orient: str = "right",
        domain: str = "backend",
        module_id: str = "",
    ) -> None:
        """Authentic trapezoid Hardware MUX symbol."""
        rbg, brd, _, tfg, _ = DOMAINS[domain]
        inset = min(h * 0.22, 12.0) if orient in ("right", "left") else min(w * 0.20, 12.0)
        if orient == "right":
            pts = f"{x},{y} {x+w},{y+inset} {x+w},{y+h-inset} {x},{y+h}"
        elif orient == "left":
            pts = f"{x},{y+inset} {x+w},{y} {x+w},{y+h} {x},{y+h-inset}"
        elif orient == "down":
            pts = f"{x},{y} {x+w},{y} {x+w-inset},{y+h} {x+inset},{y+h}"
        else:
            pts = f"{x+inset},{y} {x+w-inset},{y} {x+w},{y+h} {x},{y+h}"
        attr = f' data-module-id="{esc(module_id)}"' if module_id else ""
        cx, cy = x + 0.5 * w, y + 0.5 * h
        rot = f' transform="rotate(-90 {cx:.1f} {cy:.1f})"' if (orient in ("right", "left") and h >= 44 and w <= 34) else ""
        self.layers["nodes"].append(
            f'<g class="arch-node mux-node"{attr}>'
            f'<polygon class="node-bg" points="{pts}" fill="{rbg}" stroke="{brd}" stroke-width="1.6" stroke-linejoin="round"/>'
            f'<text x="{cx:.1f}" y="{cy+3.5:.1f}" text-anchor="middle" class="mux-txt" fill="{tfg}"{rot}>{esc(label)}</text>'
            f'</g>'
        )

    def reg_bar(self, x: float, y: float, w: float, h: float, label: str, domain: str = "frontend", module_id: str = "") -> None:
        """Authentic slim vertical Pipeline Register / Flip-Flop Stage Latch bar with clock triangle."""
        rbg, brd, _, tfg, _ = DOMAINS[domain]
        attr = f' data-module-id="{esc(module_id)}"' if module_id else ""
        cx, cy = x + 0.5 * w, y + 0.5 * h
        tri = f"{cx-4:.1f},{y+h} {cx:.1f},{y+h-7} {cx+4:.1f},{y+h}"
        self.layers["nodes"].append(
            f'<g class="arch-node"{attr}>'
            f'<rect class="node-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="3" fill="{rbg}" stroke="{brd}" stroke-width="1.5"/>'
            f'<polygon points="{tri}" fill="none" stroke="{brd}" stroke-width="1.2"/>'
            f'<text x="{cx:.1f}" y="{cy-2:.1f}" text-anchor="middle" class="regbar-txt" fill="{tfg}" transform="rotate(-90 {cx:.1f} {cy-2:.1f})">{esc(label)}</text>'
            f'</g>'
        )

    def bus_bar(self, x: float, y: float, w: float, h: float, title: str, sub: str, domain: str, module_id: str) -> None:
        """Clean Interconnect Crossbar / Bus Spine bar."""
        rbg, brd, _, tfg, _ = DOMAINS[domain]
        cx, cy = x + 0.5 * w, y + 0.5 * h
        self.layers["nodes"].append(
            f'<g class="arch-node" data-module-id="{esc(module_id)}">'
            f'<rect class="node-bg" x="{x}" y="{y}" width="{w}" height="{h}" rx="7" fill="{rbg}" stroke="{brd}" stroke-width="2.0"/>'
            f'<text x="{cx:.1f}" y="{cy-4:.1f}" text-anchor="middle" class="u-title" fill="{tfg}">{esc(title)}</text>'
            f'<text x="{cx:.1f}" y="{cy+11:.1f}" text-anchor="middle" class="u-sub">{esc(sub)}</text>'
            f'</g>'
        )

    def wire(
        self,
        pts: Sequence[Tuple[float, float]],
        style: str = "dataflow",
        label: str = "",
        label_pos: Optional[Tuple[float, float]] = None,
        wire_id: str = "",
        struct_hint: str = "",
        bidir: bool = False,
        layer: Optional[str] = None,
        under: bool = False,
        no_arrow: bool = False,
    ) -> None:
        col, sw, dash, mid = WIRES[style]
        lyr = layer or style
        d = "M " + " L ".join(f"{px:.1f} {py:.1f}" for px, py in pts)
        dash_a = f' stroke-dasharray="{dash}"' if dash else ""
        m_end = "" if no_arrow else f' marker-end="url(#{mid})"'
        m_start = f' marker-start="url(#{mid}-rev)"' if bidir else ""
        wid_a = f' data-wire-id="{esc(wire_id)}"' if wire_id else ""
        st_a = f' data-struct="{esc(struct_hint)}"' if struct_hint else ""
        lbl_a = f' data-label="{esc(label)}"' if label else ""

        parts = [f'<g class="arch-wire" data-layer="{esc(lyr)}"{wid_a}{st_a}{lbl_a}>']
        parts.append(f'<path class="wire-hit" d="{d}" fill="none" stroke="transparent" stroke-width="11"/>')
        parts.append(
            f'<path class="wire-path" d="{d}" fill="none" stroke="{col}" stroke-width="{sw}" '
            f'stroke-linejoin="round" stroke-linecap="round"{dash_a}{m_end}{m_start}/>'
        )
        if label:
            if label_pos is not None:
                lx, ly = label_pos
            else:
                k = len(pts) // 2
                lx = 0.5 * (pts[k - 1][0] + pts[k][0])
                ly = 0.5 * (pts[k - 1][1] + pts[k][1]) - 4
            pw = max(28.0, len(label) * 5.8 + 12.0)
            parts.append(
                f'<rect class="wlbl-bg" x="{lx-pw/2:.1f}" y="{ly-10.0:.1f}" width="{pw:.1f}" height="13.5" rx="3" '
                f'fill="#ffffff" fill-opacity="0.96" stroke="{col}" stroke-opacity="0.38" stroke-width="0.7"/>'
                f'<text x="{lx:.1f}" y="{ly:.1f}" text-anchor="middle" class="wire-lbl" fill="{col}">{esc(label)}</text>'
            )
        parts.append("</g>")
        self.layers["wires_under" if under else "wires"].append("".join(parts))

    def dot(self, x: float, y: float, style: str = "dataflow") -> None:
        col = WIRES[style][0]
        self.layers["wires"].append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="3.1" fill="{col}"/>')

    def legend_footer(self, y: float, items: Sequence[Tuple[str, str, bool]]) -> None:
        parts = ['<g class="legend-bar">']
        cx = 26.0
        for lbl, col, dashed in items:
            da = ' stroke-dasharray="5,3"' if dashed else ""
            parts.append(f'<line x1="{cx:.1f}" y1="{y}" x2="{cx+20:.1f}" y2="{y}" stroke="{col}" stroke-width="2.3"{da}/>')
            parts.append(f'<circle cx="{cx+20:.1f}" cy="{y}" r="2.3" fill="{col}"/>')
            parts.append(f'<text x="{cx+26:.1f}" y="{y+3.5}" class="leg-txt">{esc(lbl)}</text>')
            cx += 38.0 + len(lbl) * 5.9
        parts.append("</g>")
        self.layers["top"].append("".join(parts))

    def render(self, standalone: bool = True) -> str:
        markers = []
        for _, (col, _, _, mid) in WIRES.items():
            markers.append(
                f'<marker id="{mid}" viewBox="0 0 10 10" refX="8.2" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto">'
                f'<path d="M 0 1.4 L 8.8 5 L 0 8.6 z" fill="{col}"/></marker>'
            )
            markers.append(
                f'<marker id="{mid}-rev" viewBox="0 0 10 10" refX="1.8" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto">'
                f'<path d="M 10 1.4 L 1.2 5 L 10 8.6 z" fill="{col}"/></marker>'
            )

        css = """
    .canvas-bg  { fill: #ffffff; }
    .hdr-title  { font-family: 'Inter', 'Segoe UI', 'Noto Sans CJK SC', 'DejaVu Sans', system-ui, sans-serif; font-size: 18px; font-weight: 800; fill: #0f172a; }
    .hdr-sub    { font-family: 'Inter', 'Segoe UI', 'Noto Sans CJK SC', 'DejaVu Sans', system-ui, sans-serif; font-size: 11px; font-weight: 500; fill: #475569; }
    .st-hdr     { font-family: 'JetBrains Mono', 'DejaVu Sans Mono', monospace; font-size: 10.5px; font-weight: 700; }
    .reg-title  { font-family: 'Inter', 'Segoe UI', 'DejaVu Sans', system-ui, sans-serif; font-size: 11.2px; font-weight: 800; }
    .tier-title { font-family: 'Inter', 'Segoe UI', 'DejaVu Sans', system-ui, sans-serif; font-size: 9.8px; font-weight: 800; }
    .hero-num   { font-family: 'Inter', 'Segoe UI', 'DejaVu Sans', system-ui, sans-serif; font-size: 10.2px; font-weight: 800; }
    .pill-txt   { font-family: 'Inter', 'Segoe UI', 'DejaVu Sans', system-ui, sans-serif; font-size: 9.4px; font-weight: 700; }
    .u-title    { font-family: 'Inter', 'Segoe UI', 'DejaVu Sans', system-ui, sans-serif; font-size: 11.5px; font-weight: 700; }
    .u-sub      { font-family: 'JetBrains Mono', 'DejaVu Sans Mono', monospace; font-size: 9.2px; font-weight: 600; fill: #475569; }
    .mux-txt    { font-family: 'JetBrains Mono', 'DejaVu Sans Mono', monospace; font-size: 8.8px; font-weight: 800; }
    .regbar-txt { font-family: 'JetBrains Mono', 'DejaVu Sans Mono', monospace; font-size: 8.8px; font-weight: 700; }
    .wire-lbl   { font-family: 'JetBrains Mono', 'DejaVu Sans Mono', monospace; font-size: 8.9px; font-weight: 700; }
    .leg-txt    { font-family: 'Inter', 'Segoe UI', 'DejaVu Sans', system-ui, sans-serif; font-size: 10px; font-weight: 600; fill: #334155; }
        """.strip()

        header = (
            f'<rect class="canvas-bg" x="0" y="0" width="{self.w}" height="{self.h}"/>'
            f'<rect class="hdr-bar" x="0" y="0" width="{self.w}" height="54" fill="#f8fafc" stroke="#e2e8f0" stroke-width="1"/>'
            f'<rect x="0" y="0" width="6" height="54" fill="#2563eb"/>'
            f'<text x="22" y="25" class="hdr-title">{esc(self.title)}</text>'
            f'<text x="22" y="43" class="hdr-sub">{esc(self.subtitle)}</text>'
        )

        xml_hdr = '<?xml version="1.0" encoding="UTF-8"?>\n' if standalone else ""
        style_block = f"<style>{css}</style>" if standalone else ""
        body = "\n".join(
            f'<g class="layer-{k}">{"".join(self.layers[k])}</g>'
            for k in ("grid", "regions", "wires_under", "nodes", "wires", "top")
        )
        return (
            f'{xml_hdr}<svg id="{esc(self.svg_id)}" xmlns="http://www.w3.org/2000/svg" '
            f'viewBox="0 0 {self.w} {self.h}" width="{self.w}" height="{self.h}">\n'
            f'<defs>{"".join(markers)}{style_block}</defs>\n'
            f'{header}\n{body}\n</svg>\n'
        )


# ===========================================================================
# LEVEL 0: CoreKernel-O2 SoC Top & SKY130A 9-Macro Overview (1360 x 720)
#   Spotlights 3 Hero Pillars (1 BPU, 2 OoO Engine, 3 Sv32 MemBlock);
#   supporting units stay quiet & minimal with generous breathing room.
# ===========================================================================
def build_l0_soc(standalone: bool = True) -> str:
    s = SchematicSvg(
        1360, 720, "svg-l0",
        "CoreKernel-O2 · Level 0 — Architecture Overview & SKY130A 9-Macro SoC",
        "SKY130A 12T HS · 3250×2950 µm (9.59 mm²) · 245,925 StdCells · 156.9 MHz TT Post-GRT (Hold MET) · 0.95s Linux 5.0 Boot",
    )

    s.region(20, 74, 1320, 596, "core_soc_top  (QEMU riscv32 virt)", "uncore", module_id="soc_top")

    # CPU Core ASIC Boundary (v1.2 Route B 9-Macro Die)
    s.region(42, 108, 766, 444, "core_cpu_asic_top  (9.59 mm² · 9 Macros · 156.9 MHz TT)", "frontend", module_id="cpu_top", drill="l1", drill_lbl="Expand Core (L1)")

    # Decoupled Frontend — HERO 1 spotlighted; FTQ / I$ / IFU / IBuf stay quiet & minimal!
    s.region(60, 142, 730, 118, "Decoupled Frontend", "frontend", module_id="block_a", drill="l2a", drill_lbl="L2A")
    s.unit(74,  162, 212, 84, "3-Stage Overriding BPU", "94.3% Acc · -31.1% Mispred", "bpu", "bpu_top", drill="l2a", hero="1", sub2="S1 uBTB → S2 TAGE-SC-L → S3 ITTAGE")
    s.queue_box(314, 168, 84, 72, "FTQ", "16-ent", "frontend", "ftq", orient="h", slots=4, drill="l2a", quiet=True)
    s.unit(424, 168, 112, 72, "L1 I-Cache", "4KB VIPT", "frontend", "icache", drill="l2a", quiet=True)
    s.unit(562, 168, 92, 72, "RVC IFU", "64b→2W", "frontend", "ifu", drill="l2a", quiet=True)
    s.queue_box(680, 168, 92, 72, "IBuf", "8-ent", "frontend", "ibuf", orient="h", slots=4, drill="l2a", quiet=True)

    # OoO Core & MemBlock — HERO 2 (OoO Engine) & HERO 3 (Sv32 MemBlock) spotlighted!
    s.region(60, 286, 730, 132, "Out-of-Order Core & MemBlock", "backend", module_id="block_c", drill="l2b", drill_lbl="L2B")
    s.unit(74,  310, 294, 90, "2-Wide OoO Core Engine", "Rename · 3×8 IQ · 64-PRF · 32-ROB", "backend", "rename", drill="l2b", hero="2", sub2="4-Chkpt 1c Rollback · Peak 1.986 IPC")
    s.unit(396, 314, 96, 82, "3-Pipe EX", "ALU/BRU/MDU", "backend", "ex_alu0_bru", drill="l2b", quiet=True)
    s.unit(520, 310, 252, 90, "Sv32 MemBlock & L1 D$", "8I/16D-TLB (2.79×) · 8-LQ/8-SQ", "memblock", "block_d", drill="l2b", hero="3", sub2="Coherent PTW · 4KB WB D$ (1-MSHR)")

    # 9 Hard Macros Strip (clean & airy!)
    s.sram_block(60,  444, 184, 88, "TAGE T1–T4", "4× 1 KB OpenRAM", "sram_tage", banks=4, accent="#6366f1", drill="l2a")
    s.sram_block(258, 444, 166, 88, "L1 I$ SRAM", "2× 2 KB OpenRAM", "sram_icache", banks=2, accent="#0284c7", drill="l2a")
    s.sram_block(438, 444, 166, 88, "L1 D$ SRAM", "2× 2 KB OpenRAM", "sram_dcache", banks=2, accent="#7c3aed", drill="l2b")
    s.sram_block(618, 444, 172, 88, "NE met5 Logo", "312×300µm · DRC=0", "macro_logo", banks=1, accent="#d97706")

    # Bottom Verification & Interrupt Strip (crisp, zero wall of text)
    s.unit(42,  578, 412, 70, "Linux 5.0 & RVFI Verification", "0.95s Silicon Boot · 8M Lockstep 0 Err · VCS 0 X", "verify", "rvfi_obs", tint=True)
    s.unit(470, 578, 338, 70, "Interrupt Fabric", "CLINT + PLIC (M/S)", "uncore", "irq_fabric", quiet=True)

    # Quiet Slim Interconnect Crossbar
    s.bus_bar(874, 146, 120, 424, "core_bus_xbar", "64b + 32b", "uncore", "bus_xbar")

    # Right Column: Quiet, Minimal Peripherals (name + 1 short tag ONLY!)
    s.unit(1082, 108, 228, 74, "Main RAM", "128 MiB · 64b", "memblock", "ext_ram", quiet=True)
    s.unit(1082, 198, 228, 68, "BootROM", "Reset + DTB", "uncore", "bootrom", quiet=True)
    s.unit(1082, 282, 228, 68, "CLINT", "Timer / IPI", "uncore", "clint", quiet=True)
    s.unit(1082, 366, 228, 68, "SiFive PLIC", "16 IRQ (M/S)", "uncore", "plic", quiet=True)
    s.unit(1082, 450, 228, 72, "NS16550A UART0", "Console · IRQ #10", "uncore", "uart0", quiet=True)
    s.unit(1082, 538, 228, 64, "SysCon", "Halt / Exit", "uncore", "syscon", quiet=True)

    # Clean Orthogonal Wires (ZERO label/box crossings!)
    s.wire([(286, 204), (314, 204)], "fetch", "", wire_id="l0_bpu_ftq", struct_hint="bpu_pred_t")
    s.wire([(398, 204), (424, 204)], "fetch", "", wire_id="l0_ftq_ic")
    s.wire([(536, 204), (562, 204)], "fetch", "", wire_id="l0_ic_ifu")
    s.wire([(654, 204), (680, 204)], "fetch", "", wire_id="l0_ifu_ibuf")
    # IBuf -> OoO Core (drops cleanly at X=320 right of region tab X=70..282!)
    s.wire([(726, 240), (726, 272), (320, 272), (320, 310)], "dataflow", "2W if_ibuf_pkt_t", (600, 270), wire_id="l0_ibuf_dec", struct_hint="if_ibuf_pkt_t[1:0]")
    # Inside Backend
    s.wire([(368, 355), (396, 355)], "dataflow", "", wire_id="l0_ren_iq", struct_hint="rn_uop_t[1:0]")
    s.wire([(492, 355), (520, 355)], "memory", "", wire_id="l0_rob_mem", bidir=True)

    # SRAM Macro Taps (completely disjoint along y=430, zero text/box crossings!)
    s.wire([(152, 444), (152, 430), (50, 430), (50, 204), (74, 204)], "train", "", wire_id="l0_tage_sram", layer="sram")
    s.wire([(341, 444), (341, 430), (506, 430), (506, 252), (480, 252), (480, 240)], "fetch", "", wire_id="l0_ic_sram", layer="sram", under=True)
    s.wire([(521, 444), (521, 430), (646, 430), (646, 400)], "memory", "", wire_id="l0_dc_sram", bidir=True, layer="sram")

    # CPU <-> Xbar
    s.wire([(808, 204), (874, 204)], "fetch", "imem 64b", (841, 196), wire_id="l0_imem", struct_hint="mem_burst_req/rsp_t", bidir=True)
    s.wire([(808, 340), (874, 340)], "memory", "dmem 64b", (841, 332), wire_id="l0_dmem", struct_hint="mem_burst_req/rsp_t", bidir=True)
    s.wire([(808, 392), (874, 392)], "bus", "mmio 32b", (841, 384), wire_id="l0_mmio", struct_hint="mmio_req/rsp_t", bidir=True)

    # Xbar <-> RAM & Peripherals
    s.wire([(994, 152), (1038, 152), (1038, 145), (1082, 145)], "memory", "64b", (1038, 137), wire_id="l0_ram", struct_hint="mem_burst_req/rsp_t", bidir=True)
    s.wire([(994, 232), (1082, 232)], "fetch", "", wire_id="l0_rom", bidir=True)
    s.wire([(994, 316), (1082, 316)], "bus", "", wire_id="l0_clint", bidir=True)
    s.wire([(994, 400), (1082, 400)], "bus", "", wire_id="l0_plic", bidir=True)
    s.wire([(994, 486), (1082, 486)], "bus", "", wire_id="l0_uart", bidir=True)
    s.wire([(994, 558), (1038, 558), (1038, 570), (1082, 570)], "bus", "", wire_id="l0_syscon", bidir=True)

    # UART IRQ -> PLIC & Interrupt Fabric -> CPU
    s.wire([(1310, 486), (1326, 486), (1326, 400), (1310, 400)], "redirect", "", wire_id="l0_uart_irq", layer="redirect")
    s.wire([(1082, 336), (1054, 336), (1054, 616), (808, 616)], "redirect", "IRQ + mtime", (936, 608), wire_id="l0_irq_bus", layer="redirect")
    s.wire([(1082, 420), (1054, 420)], "redirect", "", wire_id="l0_plic_tap", no_arrow=True, layer="redirect")
    s.dot(1054, 420, "redirect")
    s.wire([(639, 578), (639, 552)], "redirect", "IRQ", (657, 568), wire_id="l0_irq_cpu", layer="redirect")
    s.wire([(248, 552), (248, 578)], "bypass", "rvfi_o[1:0]", (298, 568), wire_id="l0_rvfi", struct_hint="rvfi_pkt_t[1:0]")

    s.legend_footer(696, [
        ("Hero 1: 3-Stage BPU (94.3%)", "#4f46e5", False),
        ("Hero 2: 2W OoO Core (1.986 IPC)", "#d97706", False),
        ("Hero 3: Sv32 MemBlock (2.79× TLB)", "#7c3aed", False),
        ("64b Fetch / Data", "#0284c7", False),
        ("RVFI Commit", "#059669", True),
        ("9 Macros (8 OpenRAM + met5 Logo)", "#ea580c", False),
    ])
    return s.render(standalone)


# ===========================================================================
# LEVEL 1: Authentic XiangShan-Style 2-Wide OoO Core Pipeline (1660 x 860)
#   Spotlights 3 Hero Pillars (1 2-Tier BPU, 2 OoO Engine, 3 Sv32 MemBlock);
#   supporting pipeline glue stays clean & quiet with generous whitespace.
# ===========================================================================
def build_l1_pipeline(standalone: bool = True) -> str:
    s = SchematicSvg(
        1660, 860, "svg-l1",
        "CoreKernel-O2 · Level 1 — 2-Wide Out-of-Order Core Pipeline",
        "SKY130A 12T HS · 156.9 MHz TT Post-GRT (245,925 StdCells · 9 Macros)  ·  ① 94.3% BPU  ·  ② Peak 1.986 IPC  ·  ③ 2.79× Sv32 TLB  ·  0.95s Linux Boot",
    )

    # Subtle vertical dashed pipeline stage columns across the entire core!
    s.stage_columns([
        (22,   296, "S1–S3 (2-Tier BPU)", "#4f46e5"),
        (296,  400, "FTQ",                "#64748b"),
        (400,  566, "F0 – F2 (IFU)",      "#64748b"),
        (566,  652, "IBuf",               "#64748b"),
        (652,  764, "Decode",             "#64748b"),
        (764,  882, "Rename",             "#059669"),
        (882,  1024,"IQ (3×8)",           "#d97706"),
        (1024, 1178,"RF / Bypass",        "#d97706"),
        (1178, 1454,"EX0 / EX1 / EX2",    "#ea580c"),
        (1454, 1638,"WB / Commit",        "#b45309"),
    ], y_top=64, y_bot=816)

    # ---- FRONTEND REGION (Y=128..474) ----
    s.region(28, 128, 616, 346, "Frontend · ① 2-Tier BPU", "frontend", module_id="frontend_grp", drill="l2a", drill_lbl="Deep-Dive L2A")

    # HERO 1: Clean 2-Tier BPU Separation (Tier 1 Overriding Ladder vs Tier 2 SRAM & Train Loop)
    s.tier_box(36, 152, 254, 200, "Tier 1 · Overriding Ladder", accent="#4f46e5", fill="#eef2ff", title_fg="#312e81")
    s.unit(44, 172, 174, 48, "S1 · uBTB", "0-cyc", "bpu", "bpu_s1", drill="l2a", hero="1")
    s.unit(44, 230, 174, 52, "S2 · TAGE-SC-L", "94.3% · 1-cyc ov", "bpu", "bpu_s2", drill="l2a", tint=True)
    s.unit(44, 292, 174, 50, "S3 · ITTAGE", "2-cyc ov", "bpu", "bpu_s3", drill="l2a")
    s.mux(248, 208, 30, 96, "OV MUX", orient="right", domain="bpu", module_id="bpu_top")

    s.tier_box(36, 370, 358, 94, "Tier 2 · SRAM & Train", accent="#d97706", fill="#fffbeb", title_fg="#78350f")
    s.sram_block(44, 386, 174, 70, "TAGE T1–T4 SRAM", "4× 1 KB 1RW1R", "sram_tage", banks=4, accent="#6366f1", drill="l2a")
    s.unit(236, 386, 150, 70, "RAS + Train Loop", "8-ent · Port-0", "bpu", "bpu_train_box", quiet=True, drill="l2a")

    # Quiet supporting Frontend blocks (minimal tags, generous breathing room!)
    s.queue_box(306, 154, 84, 198, "FTQ", "16-ent", "frontend", "ftq", orient="v", slots=6, drill="l2a", quiet=True)
    s.sram_block(414, 164, 138, 92, "L1 I-Cache", "4KB VIPT", "icache", banks=2, accent="#0284c7", drill="l2a")
    s.unit(414, 286, 138, 74, "RVC Aligner", "64b → 2W", "frontend", "ifu", drill="l2a", quiet=True)
    s.unit(414, 382, 138, 74, "CrossLine", "16b Buf", "frontend", "ifu", drill="l2a", quiet=True)
    s.queue_box(574, 164, 58, 196, "IBuf", "8-ent", "frontend", "ibuf", orient="v", slots=5, drill="l2a", quiet=True)

    # ---- MID-END REGION (Y=128..474) ----
    s.region(658, 128, 216, 346, "Mid-End (2W)", "midend", module_id="midend_grp", drill="l2b", drill_lbl="L2B")
    s.unit(672, 168, 84, 152, "Decode", "2W RVC", "midend", "decode", drill="l2b", quiet=True)
    s.unit(776, 168, 86, 106, "Rename", "sRAT/aRAT", "midend", "rename", drill="l2b", hero="2")
    s.unit(776, 288, 86, 66, "4-Chkpt", "1c Rollback", "midend", "rename", tint=True, drill="l2b")
    s.unit(776, 368, 86, 84, "FreeList", "32-ent", "midend", "rename", drill="l2b", quiet=True)

    # ---- EXECUTION BACKEND REGION (Y=128..474) ----
    s.region(890, 128, 742, 346, "② 2W OoO Backend (1.986 IPC)", "backend", module_id="backend_grp", drill="l2b", drill_lbl="Deep-Dive L2B")

    # 3 Parallel Horizontal Issue Lanes (HERO 2 spotlight on 3×8 IQ + 64-PRF + 32-ROB!)
    s.queue_box(906, 168, 106, 74, "IQ_ALU0", "8-ent", "backend", "iq_alu0", orient="h", slots=4, drill="l2b", hero="2")
    s.queue_box(906, 268, 106, 74, "IQ_ALU1", "8-ent", "backend", "iq_alu1", orient="h", slots=4, drill="l2b")
    s.queue_box(906, 368, 106, 74, "IQ_MEM", "8-ent", "backend", "iq_mem", orient="h", slots=4, drill="l2b")

    s.unit(1034, 168, 84, 274, "64-PRF", "64×32b 6R3W", "backend", "prf", tint=True, drill="l2b")

    s.mux(1138, 174, 28, 62, "BYP", orient="right", domain="backend", module_id="prf")
    s.mux(1138, 274, 28, 62, "BYP", orient="right", domain="backend", module_id="prf")
    s.mux(1138, 374, 28, 62, "BYP", orient="right", domain="memblock", module_id="prf")

    # Quiet Execution Pipes (keep focus on OoO structure, detailed specs live in L2B!)
    s.unit(1196, 168, 112, 74, "ALU0", "1-cyc", "backend", "ex_alu0_bru", drill="l2b", quiet=True)
    s.unit(1322, 168, 116, 74, "BRU", "1c Redir", "backend", "ex_alu0_bru", tint=True, drill="l2b")

    s.unit(1196, 268, 76, 74, "ALU1", "1-cyc", "backend", "ex_alu1_mdu", drill="l2b", quiet=True)
    s.unit(1280, 268, 82, 74, "MDU", "3c MUL", "backend", "ex_alu1_mdu", drill="l2b", quiet=True)
    s.unit(1370, 268, 68, 74, "CSR", "M/S/U", "backend", "csr_unit", drill="l2b", quiet=True)

    s.unit(1196, 368, 242, 74, "AGU", "Slot 2 Address Gen", "memblock", "ex_agu", drill="l2b", quiet=True)

    # Hero 32-ROB + Quiet RVFI
    s.queue_box(1474, 168, 142, 186, "32-ROB", "2W · 1.986 IPC", "backend", "rob", orient="v", slots=6, drill="l2b", hero="2")
    s.unit(1474, 376, 142, 66, "RVFI Commit", "8M Diff = 0", "verify", "rvfi_obs", quiet=True)

    # ---- COHERENT MEMBLOCK REGION (Y=542..768) — HERO 3 spotlight on Sv32 TLB + L1 D$! ----
    s.region(404, 542, 1228, 226, "③ Sv32 MemBlock (2.79× TLB)", "memblock", module_id="memblock_grp", drill="l2b", drill_lbl="Deep-Dive L2B")

    s.unit(420, 574, 116, 74, "L1 iTLB", "8-ent · 0c", "memblock", "tlb_unit", drill="l2b", hero="3")
    s.unit(552, 574, 116, 74, "L1 dTLB", "16-ent · 0c", "memblock", "tlb_unit", drill="l2b", tint=True)
    s.unit(420, 668, 248, 78, "Coherent Sv32 PTW", "2.79× Speedup · D$ P1", "memblock", "ptw_unit", tint=True, drill="l2b")

    s.queue_box(706, 574, 168, 74, "Load Queue", "8-ent", "memblock", "lq_unit", orient="h", slots=4, drill="l2b", quiet=True)
    s.queue_box(706, 668, 168, 78, "Store Queue", "8-ent · STLF", "memblock", "sq_unit", orient="h", slots=4, drill="l2b", quiet=True)

    s.sram_block(918, 574, 212, 92, "L1 D-Cache (WB)", "4KB VIPT · 2×2KB", "dcache", banks=2, accent="#7c3aed", drill="l2b")
    s.unit(918, 682, 212, 64, "1-MSHR", "Hit-Under-Miss", "memblock", "dcache", drill="l2b", quiet=True)

    s.mux(1168, 594, 30, 88, "M2 MUX", orient="right", domain="memblock", module_id="mem_wb_box")
    s.unit(1228, 600, 140, 76, "Load WB", "CDB2", "memblock", "mem_wb_box", quiet=True)

    s.unit(1414, 574, 198, 76, "64b Burst RAM", "4-Beat", "uncore", "bus_xbar", quiet=True)
    s.unit(1414, 670, 198, 76, "32b MMIO", "CLINT / PLIC / UART", "uncore", "bus_xbar", quiet=True)

    # =========================================================================
    # DEDICATED NON-OVERLAPPING MANHATTAN BUS ROUTING (ZERO TAB CROSSINGS!)
    # =========================================================================
    s.wire([(1380, 168), (1380, 104), (1545, 104), (1545, 168)], "redirect", "", wire_id="l1_br_rob")
    # Drops cleanly at X=232 (right of Frontend tab X=38..216 AND Tier 1 tab X=46..218!) into S1 uBTB right-top!
    s.wire([(1380, 104), (232, 104), (232, 180), (218, 180)], "redirect", "1-Cyc br_redir_t (BRU → BPU/FTQ/Chkpt/IQ/ROB/LSQ)", (560, 101), wire_id="l1_br_redir", struct_hint="br_redir_t")
    s.dot(1380, 104, "redirect")
    s.wire([(348, 104), (348, 154)], "redirect", "", wire_id="l1_br_ftq")
    s.dot(348, 104, "redirect")
    s.wire([(772, 104), (772, 146), (819, 146), (819, 168)], "redirect", "", wire_id="l1_br_ren")
    s.dot(772, 104, "redirect")
    s.wire([(1136, 104), (1136, 146), (959, 146), (959, 168)], "redirect", "", wire_id="l1_br_iq")
    s.dot(1136, 104, "redirect")

    # 2. Frontend Forward Flow (Tier 1 overriding ladder + Tier 2 P1 lookup cleanly clear of Tier 2 tab X=46..190!)
    s.wire([(218, 200), (234, 200), (234, 228), (248, 228)], "fetch", "s1", (234, 193), wire_id="l1_s1", struct_hint="bpu_pred_t")
    s.wire([(218, 256), (248, 256)], "fetch", "s2", (233, 248), wire_id="l1_s2", struct_hint="bpu_pred_t")
    s.wire([(218, 317), (234, 317), (234, 284), (248, 284)], "fetch", "s3", (232, 329), wire_id="l1_s3", struct_hint="bpu_pred_t")
    s.wire([(204, 386), (204, 342)], "train", "P1", (220, 364), wire_id="l1_sram_bpu", layer="sram")
    s.wire([(278, 256), (306, 256)], "fetch", "", wire_id="l1_mux_ftq")
    s.wire([(390, 210), (414, 210)], "fetch", "", wire_id="l1_ftq_ic")
    s.wire([(483, 256), (483, 286)], "fetch", "64b", (503, 275), wire_id="l1_ic_aln")
    s.wire([(552, 322), (564, 322), (564, 262), (574, 262)], "fetch", "", wire_id="l1_aln_ibuf")
    s.wire([(632, 244), (672, 244)], "dataflow", "2W", (652, 236), wire_id="l1_ibuf_dec", struct_hint="if_ibuf_pkt_t[1:0]")
    s.wire([(756, 220), (776, 220)], "dataflow", "", wire_id="l1_dec_ren", struct_hint="dec_uop_t[1:0]")

    # 3. Dispatch (Rename -> 3x8 Split IQ cleanly down X=878)
    s.wire([(862, 205), (878, 205), (878, 405), (906, 405)], "dataflow", "", wire_id="l1_ren_iqm", struct_hint="rn_uop_t[1:0]")
    s.wire([(878, 205), (906, 205)], "dataflow", "", wire_id="l1_ren_iq0")
    s.wire([(878, 305), (906, 305)], "dataflow", "", wire_id="l1_ren_iq1")
    s.dot(878, 205, "dataflow")
    s.dot(878, 305, "dataflow")

    # 4. 3 Parallel Lanes: IQ -> PRF -> Bypass MUX -> EX
    for ly, idx, sty in [(205, "0", "dataflow"), (305, "1", "dataflow"), (405, "2", "memory")]:
        s.wire([(1012, ly), (1034, ly)], sty, "", wire_id=f"l1_iq_prf_{idx}")
        s.wire([(1118, ly), (1138, ly)], sty, "", wire_id=f"l1_prf_mux_{idx}")
        s.wire([(1166, ly), (1196, ly)], sty, "", wire_id=f"l1_mux_ex_{idx}")

    # EX0/EX1 -> ROB
    s.wire([(1438, 205), (1474, 205)], "dataflow", "", wire_id="l1_ex0_rob", struct_hint="cdb_wb_t[0]")
    s.wire([(1438, 305), (1474, 305)], "dataflow", "", wire_id="l1_ex1_rob", struct_hint="cdb_wb_t[1]")
    s.wire([(1545, 354), (1545, 376)], "dataflow", "", wire_id="l1_rob_rvfi")

    # 5. Middle Emerald 3-CDB Wakeup & Bypass Corridor (Y=496 — strictly between X=1152 & X=1298!)
    s.wire([(1298, 600), (1298, 496), (959, 496), (959, 442)], "bypass", "3-CDB Wakeup/Bypass", (1225, 493), wire_id="l1_cdb_bus", struct_hint="cdb_wb_t[2:0]")
    s.wire([(1298, 496), (1454, 496), (1454, 336), (1474, 336)], "bypass", "", wire_id="l1_cdb_rob")
    s.dot(1298, 496, "bypass")
    for bx, by in [(1076, 442), (1152, 436)]:
        s.wire([(bx, 496), (bx, by)], "bypass", "", wire_id=f"l1_cdb_tap_{bx}")
        s.dot(bx, 496, "bypass")

    # 6. Backend -> MemBlock clean verticals
    s.wire([(819, 452), (819, 574)], "memory", "mem_alloc", (774, 514), wire_id="l1_ren_lsq", struct_hint="mem_alloc_t[1:0]")
    s.wire([(1350, 442), (1350, 522), (626, 522), (626, 574)], "memory", "mem_issue_t (AGU VA + Store)", (1000, 519), wire_id="l1_agu_mem", struct_hint="mem_issue_t")

    # iTLB -> I-Cache exits cleanly LEFT of MemBlock tab (X=396) up to F0!
    s.wire([(420, 611), (396, 611), (396, 232), (414, 232)], "memory", "iTLB→F0", (396, 506), wire_id="l1_itlb_ic")

    # MemBlock internal flows
    s.wire([(478, 648), (478, 668)], "memory", "", wire_id="l1_itlb_ptw", bidir=True)
    s.wire([(610, 648), (610, 668)], "memory", "", wire_id="l1_dtlb_ptw", bidir=True)
    s.wire([(668, 611), (706, 611)], "memory", "PA", (687, 603), wire_id="l1_tlb_lq")
    s.wire([(790, 668), (790, 648)], "bypass", "STLF", (812, 662), wire_id="l1_sq_lq")
    s.wire([(874, 611), (918, 611)], "memory", "P1", (896, 603), wire_id="l1_lq_dc")
    s.wire([(874, 708), (898, 708), (898, 644), (918, 644)], "memory", "P0", (896, 686), wire_id="l1_sq_dc")
    s.wire([(668, 730), (686, 730), (686, 756), (1024, 756), (1024, 746)], "memory", "Coherent PTE", (842, 754), wire_id="l1_ptw_dc", under=True)
    s.wire([(1130, 620), (1168, 620)], "memory", "", wire_id="l1_dc_mux")
    s.wire([(1198, 638), (1228, 638)], "memory", "", wire_id="l1_mux_wb")
    s.wire([(1130, 714), (1388, 714), (1388, 612), (1414, 612)], "bus", "64b", (1388, 658), wire_id="l1_mshr_bus", bidir=True)
    s.wire([(1388, 714), (1414, 714)], "bus", "", wire_id="l1_mmio_bus", bidir=True)

    # 7. Bottom Commit Training & Trap Flush Return Corridor
    s.wire([(1616, 410), (1644, 410), (1644, 796), (311, 796), (311, 456)], "train", "ROB Commit → Tier 2 BPU Train (bpu_train_t)  &  Global Flush", (1000, 793), wire_id="l1_comm_train", struct_hint="bpu_train_t / trap_flush_t")
    s.wire([(311, 796), (131, 796), (131, 456)], "train", "", wire_id="l1_comm_bpu")
    s.dot(311, 796, "train")

    s.legend_footer(838, [
        ("① 2-Tier BPU (94.3%)", "#4f46e5", False),
        ("② 2W OoO Engine (1.986 IPC)", "#d97706", False),
        ("③ Sv32 MemBlock (2.79× TLB)", "#7c3aed", False),
        ("3-CDB Wakeup / Bypass", "#059669", True),
        ("1-Cyc BRU Redirect", "#dc2626", False),
        ("Commit BPU Train", "#d97706", True),
    ])
    return s.render(standalone)


# ===========================================================================
# LEVEL 2A: Frontend, 2-Tier Overriding BPU, 16-FTQ & VIPT I$ (1600 x 820)
# ===========================================================================
def build_l2a_frontend(standalone: bool = True) -> str:
    s = SchematicSvg(
        1600, 820, "svg-l2a",
        "CoreKernel-O2 · Level 2A — 2-Tier Overriding BPU, 16-FTQ & VIPT 4 KB I-Cache Schematic",
        "Tier 1 Overriding Ladder (S1 0c → S2 1c → S3 2c · 94.3% Acc · -31.1% Mispred)  ·  Tier 2 OpenRAM + Train/Chkpt Loop  ·  SKY130A negedge→posedge 0-Logic I$",
    )

    s.stage_columns([
        (22,   188, "PC / Hist",      "#4f46e5"),
        (188,  358, "S1 · B0 (0c)",   "#4f46e5"),
        (358,  558, "S2 · B1 (1c ov)","#4f46e5"),
        (558,  774, "S3 · B2 (2c ov)","#4f46e5"),
        (774,  936, "FTQ (16)",       "#0284c7"),
        (936,  1140,"F0 (Lookup)",    "#0284c7"),
        (1140, 1280,"F1 (Capture)",   "#0284c7"),
        (1280, 1460,"F2 (Align)",     "#0284c7"),
        (1460, 1578,"IBuf",           "#0284c7"),
    ], y_top=64, y_bot=774)

    # ---- BLOCK A: 2-Tier Overriding BPU & 16-FTQ ----
    s.region(26, 126, 904, 630, "Block A · 2-Tier BPU (94.3% · -31.1%) & 16-FTQ", "bpu", module_id="bpu_top")

    # Tier 1: 3-Stage Overriding Prediction Ladder (strictly left-to-right into OV MUX -> 16-FTQ!)
    s.tier_box(38, 154, 732, 294, "Tier 1 · 3-Stage Ladder (S1 0c → S2 1c → S3 2c)", accent="#4f46e5", fill="#eef2ff", title_fg="#312e81")

    # PC Gen
    s.mux(48, 236, 28, 104, "PC MUX", orient="right", domain="bpu", module_id="bpu_fh")
    s.unit(94, 252, 78, 72, "PC Reg", "start_pc", "bpu", "bpu_fh")

    # S1 (B0 · 0-cyc)
    s.unit(200, 194, 144, 72, "S1 · uBTB", "16-ent Full-Assoc · 0c", "bpu", "bpu_s1")
    s.unit(200, 288, 144, 66, "RAS Peek", "8-ent Spec TOS", "bpu", "bpu_s1")

    # S2 (B1 · 1-cyc override)
    s.unit(374, 176, 168, 52, "FTB", "32-ent · 2-Way Target", "bpu", "bpu_s2")
    s.unit(374, 238, 168, 50, "Base Bimodal", "512 × 2-bit Counter", "bpu", "bpu_s2")
    s.unit(374, 298, 168, 58, "TAGE Match", "L={8,16,36,80}", "bpu", "bpu_s2", tint=True)
    s.unit(374, 366, 168, 52, "Loop (L)", "16-ent Full-Assoc", "bpu", "bpu_s2")

    # S3 (B2 · 2-cyc override) + Right-Aligned Override MUX
    s.unit(572, 196, 128, 68, "SC (GEHL)", "3×64×6b Signed", "bpu", "bpu_s3")
    s.unit(572, 284, 128, 68, "ITTAGE", "3×32 · {6,16,40}", "bpu", "bpu_s3", tint=True)
    s.mux(730, 224, 32, 156, "OV MUX", orient="right", domain="bpu", module_id="bpu_top")

    # Tier 2: SRAM Tables, Folded History & Commit-Time Training / Checkpoint Loop (compact tab clears ALL vertical bridges!)
    s.tier_box(38, 484, 732, 256, "Tier 2 · SRAM & Train", accent="#d97706", fill="#fffbeb", title_fg="#78350f")

    s.unit(50, 508, 128, 50, "GHR / PHR", "80b + 16b Hist", "bpu", "bpu_fh")
    s.unit(50, 568, 128, 52, "Folded Hist", "104b O(1) CSR", "bpu", "bpu_fh", tint=True)
    s.sram_block(204, 508, 182, 112, "TAGE T1–T4 SRAM", "4×1 KB 1RW1R OpenRAM", "sram_tage", banks=4, accent="#6366f1")
    s.unit(408, 508, 156, 112, "RAS Stack", "8-ent Spec + Chkpt", "bpu", "bpu_s2")
    s.unit(586, 508, 170, 112, "History Chkpt", "1c GHR/PHR/RAS Restore", "bpu", "bpu_fh", tint=True)

    s.unit(204, 648, 552, 74, "Commit-Time BPU Train Unit  (Port 0 Write · Zero Speculative Pollution)", "Updates uBTB · FTB · TAGE (P0) · Loop · SC · ITTAGE via 64b bpu_meta", "backend", "bpu_train_box")

    # 16-FTQ (Decoupling Bridge between BPU & I-Cache)
    s.queue_box(790, 184, 124, 276, "FTQ", "16-ent · 4-Ptr", "frontend", "ftq", orient="v", slots=7)
    s.unit(790, 492, 124, 86, "PC Offload", "4R: EX0/1 CM0/1", "frontend", "ftq_pc", tint=True)

    # ---- BLOCK B: VIPT 4 KB I-Cache, IFU & IBuffer ----
    s.region(950, 126, 624, 630, "Block B · VIPT 4 KB I-Cache (2×2KB OpenRAM), RVC Aligner & 8-IBuf", "frontend", module_id="block_b")

    # F0
    s.unit(968, 172, 154, 72, "L1 iTLB", "8-ent · 0-cyc Hit", "memblock", "tlb_unit")
    s.unit(968, 268, 154, 76, "I$ Tag Array", "2×64×21b FF", "frontend", "icache")
    s.sram_block(968, 372, 154, 124, "I$ Data SRAM", "2×2KB 1RW1R (64b)", "sram_icache", banks=2, accent="#0284c7")
    s.unit(968, 544, 154, 74, "Miss Refill FSM", "4×64b Burst → P0", "frontend", "icache")
    s.unit(968, 644, 154, 74, "imem Bus", "Plane 1A · FENCE.I", "uncore", "ic_bus")

    # F1 (Explicit 0-Logic OpenRAM Capture Reg Bar!)
    s.unit(1154, 268, 106, 76, "Tag Cmp", "PA == Tag[0/1]", "frontend", "icache", tint=True)
    s.reg_bar(1192, 372, 30, 124, "F1 CAP (0-Logic)", "frontend", "icache")

    # F2
    s.mux(1296, 384, 30, 100, "WAY MUX", orient="right", domain="frontend", module_id="ifu")
    s.unit(1350, 336, 94, 96, "RVC Slice", "64b → 2W", "frontend", "ifu")
    s.unit(1350, 452, 94, 74, "CrossLine", "16b Buf", "frontend", "ifu")
    s.unit(1296, 590, 148, 72, "F2 Predecode", "JAL / Phantom Br", "frontend", "ifu", tint=True)

    # IBuf
    s.queue_box(1476, 260, 74, 240, "IBuf", "8-ent 2W", "frontend", "ibuf", orient="v", slots=6)

    # =========================================================================
    # DEDICATED NON-OVERLAPPING MANHATTAN BUS ROUTING
    # =========================================================================
    # Top Redirect / Override Highway (Y=104) — F2 Predecode routes around RIGHT of IBuf at X=1562 (ZERO crossing of 2W label!)
    s.wire([(1444, 626), (1562, 626), (1562, 104), (32, 104), (32, 288), (48, 288)], "redirect", "Overrides & Redirects  (s2_ov · s3_ov · F2 ifu_redir · EX0 br_redir · trap_flush)", (1098, 101), wire_id="l2a_redir_bus", struct_hint="br_redir_t")
    s.wire([(32, 288), (32, 528), (50, 528)], "redirect", "", wire_id="l2a_redir_ghr")
    s.dot(32, 288, "redirect")
    for rx, ry in [(458, 176), (636, 196)]:
        s.wire([(rx, ry), (rx, 104)], "redirect", "", wire_id=f"l2a_ov_{rx}")
        s.dot(rx, 104, "redirect")

    # Tier 1 Overriding Ladder (Strictly Left-to-Right: PC -> S1 -> S2 -> S3 -> OV MUX -> 16-FTQ!)
    s.wire([(76, 288), (94, 288)], "fetch", "", wire_id="l2a_mux_pc")
    s.wire([(172, 288), (192, 288), (192, 230), (200, 230)], "fetch", "", wire_id="l2a_pc_b0")
    s.wire([(192, 288), (192, 542), (204, 542)], "fetch", "P1 Addr", (192, 412), wire_id="l2a_pc_sram", layer="sram")
    s.dot(192, 288, "fetch")

    # S1 -> S2 + S1 0-cyc fast-path lane at Y=434 -> OV MUX bottom
    s.wire([(344, 230), (354, 230), (354, 202), (374, 202)], "fetch", "s1", (358, 189), wire_id="l2a_b0_b1")
    s.wire([(354, 230), (354, 434), (718, 434), (718, 360), (730, 360)], "fetch", "s1 (0c)", (618, 431), wire_id="l2a_s1_ov")
    s.dot(354, 230, "fetch")

    # S2 -> S3 + S2 1-cyc override path -> OV MUX mid-low
    s.wire([(542, 326), (556, 326), (556, 230), (572, 230)], "fetch", "s2", (556, 274), wire_id="l2a_b1_sc")
    s.wire([(556, 318), (572, 318)], "fetch", "", wire_id="l2a_b1_itt")
    s.dot(556, 318, "fetch")
    s.wire([(542, 392), (710, 392), (710, 336), (730, 336)], "fetch", "s2 (1c)", (618, 389), wire_id="l2a_b1_ov")

    # S3 -> OV MUX top/mid -> 16-FTQ
    s.wire([(700, 230), (714, 230), (714, 254), (730, 254)], "fetch", "s3 (2c)", (714, 218), wire_id="l2a_sc_ov")
    s.wire([(700, 318), (714, 318), (714, 294), (730, 294)], "fetch", "", wire_id="l2a_itt_ov")
    s.wire([(762, 302), (790, 302)], "fetch", "pred", (776, 292), wire_id="l2a_ov_ftq", struct_hint="bpu_pred_t")

    # Tier 2 <-> Tier 1 Clean Bridges (cleanly through Y=448..484 open gap — ZERO tab crossings!)
    s.wire([(114, 558), (114, 568)], "fetch", "", wire_id="l2a_ghr_fh")
    s.wire([(178, 594), (204, 594)], "fetch", "", wire_id="l2a_fh_sram")
    s.wire([(366, 508), (366, 326), (374, 326)], "train", "P1 Rd", (366, 496), wire_id="l2a_sram_tage", layer="sram")
    s.wire([(486, 508), (486, 466), (272, 466), (272, 354)], "fetch", "RAS TOS", (272, 404), wire_id="l2a_ras_peek")

    # FTQ Commit Train -> Train Unit -> SRAM Port 0 & Folded Hist / Chkpt
    s.wire([(852, 578), (852, 685), (756, 685)], "train", "bpu_train_t", (804, 677), wire_id="l2a_ftq_train", struct_hint="bpu_train_t")
    s.wire([(295, 648), (295, 620)], "train", "P0 Wr", (322, 636), wire_id="l2a_train_sram", layer="sram")
    s.wire([(671, 648), (671, 620)], "train", "Chkpt", (700, 636), wire_id="l2a_train_chkpt")
    s.wire([(204, 685), (114, 685), (114, 620)], "train", "Train", (156, 677), wire_id="l2a_train_fh")

    # FTQ -> F0 (clean gap X=932)
    s.wire([(914, 240), (932, 240), (932, 208), (968, 208)], "fetch", "VA", (932, 198), wire_id="l2a_ftq_tlb")
    s.wire([(932, 240), (932, 434), (968, 434)], "fetch", "", wire_id="l2a_ftq_sram")
    s.wire([(932, 306), (968, 306)], "fetch", "", wire_id="l2a_ftq_tag")
    s.dot(932, 240, "fetch")
    s.dot(932, 306, "fetch")

    # F0 -> F1 -> F2 -> IBuf
    s.wire([(1122, 208), (1207, 208), (1207, 268)], "memory", "PA", (1168, 199), wire_id="l2a_tlb_cmp")
    s.wire([(1122, 306), (1154, 306)], "fetch", "", wire_id="l2a_tag_cmp")
    s.wire([(1122, 434), (1192, 434)], "train", "negedge", (1157, 426), wire_id="l2a_sram_cap", layer="sram")
    s.wire([(1222, 434), (1296, 434)], "fetch", "dout", (1259, 426), wire_id="l2a_cap_mux")
    s.wire([(1260, 306), (1311, 306), (1311, 394)], "fetch", "hit", (1290, 298), wire_id="l2a_cmp_mux")
    s.wire([(1326, 434), (1338, 434), (1338, 384), (1350, 384)], "fetch", "", wire_id="l2a_mux_rvc")
    s.wire([(1338, 434), (1338, 488), (1350, 488)], "fetch", "", wire_id="l2a_mux_clb")
    s.wire([(1444, 384), (1476, 384)], "fetch", "2W", (1460, 375), wire_id="l2a_rvc_ibuf", struct_hint="if_ibuf_pkt_t[1:0]")
    s.wire([(1045, 544), (1045, 496)], "memory", "Refill", (1072, 522), wire_id="l2a_fsm_sram")
    s.wire([(1045, 618), (1045, 644)], "bus", "", wire_id="l2a_fsm_bus", bidir=True)

    s.legend_footer(796, [
        ("Tier 1 Prediction / Fetch", "#0284c7", False),
        ("s2/s3 Override & F2 Redirect", "#dc2626", False),
        ("Tier 2 Commit Train / SRAM Port", "#d97706", True),
        ("iTLB / Refill Path", "#7c3aed", False),
        ("SKY130A OpenRAM Hard Macros", "#ea580c", False),
    ])
    return s.render(standalone)


# ===========================================================================
# LEVEL 2B: OoO Backend & Coherent Sv32 MemBlock Schematic (1640 x 860)
# ===========================================================================
def build_l2b_backend(standalone: bool = True) -> str:
    s = SchematicSvg(
        1640, 860, "svg-l2b",
        "CoreKernel-O2 · Level 2B — OoO Backend (Rename/IQ/PRF/ROB) & Coherent Sv32 MemBlock Schematic",
        "Peak 1.986 IPC (2W Rename · 4-Chkpt · 3×8 IQ · 64-PRF · 32-ROB)  ·  Sv32 8I/16D-TLB (2.79× Linux Speedup)  ·  4 KB WB D$ (2×2KB OpenRAM)  ·  156.9 MHz TT Post-GRT",
    )

    # ---- TOP HALF: Block C (Mid-End + OoO Backend, Y=116..482) ----
    s.region(24, 116, 1592, 366, "Block C · Mid-End & OoO Backend (Peak 1.986 IPC)", "backend", module_id="backend_grp")

    # Decode -> D/RN Reg -> Rename Complex (widened for crisp margins)
    s.unit(36,  156, 112, 138, "RVC + Dec", "2-Wide · is_serial", "midend", "decode")
    s.reg_bar(162, 156, 22, 138, "D / RN", "midend", "decode")
    s.unit(200, 156, 116, 80, "sRAT / aRAT", "32×6b · 4R2W", "midend", "rename")
    s.unit(200, 250, 116, 64, "4-Slot Chkpt", "1c Restore", "midend", "rename", tint=True)
    s.unit(200, 328, 116, 64, "FreeList", "32-ent · 2W", "midend", "rename")
    s.unit(200, 404, 116, 60, "Busy Table", "64-bit Ready", "midend", "rename")
    s.unit(334, 226, 70, 146, "Disp", "2-Wide", "midend", "rename", tint=True)

    # 3 Parallel Execution Lanes (IQ -> PRF -> Bypass MUX -> EX!)
    s.queue_box(436, 154, 128, 84, "IQ_ALU0", "8-ent · 8×8 Age", "backend", "iq_alu0", orient="h", slots=4)
    s.queue_box(436, 260, 128, 84, "IQ_ALU1", "8-ent · Serial", "backend", "iq_alu1", orient="h", slots=4)
    s.queue_box(436, 366, 128, 84, "IQ_MEM", "8-ent · Age", "backend", "iq_mem", orient="h", slots=4)

    # Widened 64-PRF (88px) for zero text clipping!
    s.unit(592, 154, 88, 296, "64-PRF", "64×32b · 6R3W", "backend", "prf", tint=True)

    s.mux(706, 162, 28, 68, "BYP", orient="right", domain="backend", module_id="prf")
    s.mux(706, 268, 28, 68, "BYP", orient="right", domain="backend", module_id="prf")
    s.mux(706, 374, 28, 68, "BYP", orient="right", domain="memblock", module_id="prf")

    s.reg_bar(752, 154, 22, 296, "RF / EX REG", "backend", "prf")

    # Execution Units
    s.unit(796, 154, 128, 84, "ALU0", "32b · 1-cyc", "backend", "ex_alu0_bru")
    s.unit(938, 154, 134, 84, "BRU", "1c br_redir_t", "backend", "ex_alu0_bru", tint=True)

    s.unit(796, 260, 82, 84, "ALU1", "1-cyc", "backend", "ex_alu1_mdu")
    s.unit(888, 260, 92, 84, "MDU", "3c MUL / DIV", "backend", "ex_alu1_mdu")
    s.unit(990, 260, 82, 84, "CSR", "Priv v1.12", "backend", "csr_unit")

    s.unit(796, 366, 276, 84, "AGU  (Slot 2 Address Gen)", "VA = rs1 + imm → mem_issue_t", "memblock", "ex_agu")

    # ROB + Trap/CSR + RVFI + Commit (widened Commit Ctrl to 134px so subtitle never overflows!)
    s.queue_box(1122, 154, 146, 212, "ROB", "32-ent · 2W", "backend", "rob", orient="v", slots=6)
    s.unit(1302, 154, 136, 94, "CSR / Trap", "M/S/U · satp", "backend", "csr_unit")
    s.unit(1302, 268, 136, 98, "RVFI Trace", "2-Slot · 8M 0err", "verify", "rvfi_obs")
    s.unit(1466, 154, 134, 212, "Commit Ctrl", "aRAT·FL·SQ·FTQ", "backend", "comm_bcast", tint=True)
    s.unit(1122, 386, 478, 76, "Ordered FENCE.I & SFENCE.VMA Sequencer", "SQ Drain → D$ CLEAN_ALL → I$ Invalidate → Frontend Refetch", "backend", "comm_bcast")

    # ---- BOTTOM HALF: Block D (Coherent MemBlock, Y=554..796) ----
    s.region(24, 554, 1592, 242, "Block D · Sv32 MemBlock", "memblock", module_id="memblock_grp")

    # LSQ + STLF + Atomics
    s.queue_box(42,  588, 198, 84, "Load Queue (LQ)", "8-ent · Replay", "memblock", "lq_unit", orient="h", slots=4)
    s.queue_box(42,  690, 198, 86, "Store Queue + STLF", "8-ent · Byte CAM", "memblock", "sq_unit", orient="h", slots=4)
    s.unit(266, 690, 114, 86, "RV32A Engine", "LR · SC · AMO", "memblock", "sq_unit", tint=True)

    # Sv32 MMU (iTLB + dTLB + Coherent PTW)
    s.unit(410, 588, 112, 84, "L1 iTLB", "8-ent · 0-cyc", "memblock", "tlb_unit")
    s.unit(538, 588, 112, 84, "L1 dTLB", "16-ent · 0-cyc", "memblock", "tlb_unit")
    s.unit(410, 690, 240, 86, "Coherent Sv32 PTW", "SQ-Snoop → D$ P1 · 2.79×", "memblock", "ptw_unit", tint=True)

    # 4 KB VIPT WB D-Cache + Capture Bar + M2 Way/STLF MUX + CDB2 WB
    s.unit(688, 588, 116, 84, "D$ Tag/Dirty", "2×64×21b FF", "memblock", "dcache")
    s.sram_block(822, 588, 178, 96, "D$ Data SRAM", "2×2KB 1RW1R (P0/P1)", "sram_dcache", banks=2, accent="#7c3aed")
    s.unit(688, 700, 312, 76, "1-Entry Non-Blocking MSHR", "Hit-Under-Miss · 4×64b Evict / Refill", "memblock", "dcache")

    s.reg_bar(1024, 588, 24, 96, "S1 CAP", "memblock", "dcache")
    s.mux(1072, 596, 30, 86, "M2 MUX", orient="right", domain="memblock", module_id="mem_wb_box")
    s.unit(1132, 600, 152, 78, "M2 Load WB", "Ext → CDB2 Wakeup", "memblock", "mem_wb_box", tint=True)

    # External Lower Bus Channels
    s.unit(1344, 588, 248, 84, "dmem 64-bit Burst", "4-Beat 32B WB / Refill", "uncore", "bus_xbar")
    s.unit(1344, 692, 248, 84, "mmio 32-bit Uncached", "ROB-Head CLINT / PLIC / UART", "uncore", "bus_xbar")

    # =========================================================================
    # DEDICATED NON-OVERLAPPING MANHATTAN BUS ROUTING
    # =========================================================================
    # 1. Top Crimson 1-Cyc Branch Redirect Corridor (Y=82 — cleanly connects BRU -> 4-Chkpt, IQ & ROB!)
    s.wire([(1005, 154), (1005, 82), (1195, 82), (1195, 154)], "redirect", "", wire_id="l2b_br_rob")
    s.wire([(1005, 82), (258, 82), (258, 156)], "redirect", "1-Cycle br_redir_t  (BRU → 4-Chkpt Restore · IQ / ROB / LSQ Selective Squash)", (752, 79), wire_id="l2b_br_redir", struct_hint="br_redir_t")
    s.dot(1005, 82, "redirect")
    s.wire([(500, 82), (500, 154)], "redirect", "", wire_id="l2b_br_502")
    s.dot(500, 82, "redirect")

    # 2. Mid-End & Dispatch
    s.wire([(148, 224), (162, 224)], "dataflow", "", wire_id="l2b_dec_reg")
    s.wire([(184, 224), (200, 224)], "dataflow", "", wire_id="l2b_reg_ren")
    s.wire([(316, 298), (334, 298)], "dataflow", "", wire_id="l2b_ren_disp")
    s.wire([(404, 298), (420, 298), (420, 196), (436, 196)], "dataflow", "", wire_id="l2b_d_iq0", struct_hint="rn_uop_t[1:0]")
    s.wire([(404, 298), (436, 298)], "dataflow", "", wire_id="l2b_d_iq1")
    s.wire([(420, 298), (420, 408), (436, 408)], "dataflow", "", wire_id="l2b_d_iqm")
    s.dot(420, 298, "dataflow")

    # 3. 3 Parallel Lanes: IQ -> PRF -> BYP MUX -> RF/EX -> EX
    for ly, idx, sty in [(196, "0", "dataflow"), (302, "1", "dataflow"), (408, "2", "memory")]:
        s.wire([(564, ly), (592, ly)], sty, "", wire_id=f"l2b_iq_prf_{idx}")
        s.wire([(680, ly), (706, ly)], sty, "", wire_id=f"l2b_prf_mux_{idx}")
        s.wire([(734, ly), (752, ly)], sty, "", wire_id=f"l2b_mux_reg_{idx}")
        s.wire([(774, ly), (796, ly)], sty, "", wire_id=f"l2b_reg_ex_{idx}")

    # EX0/EX1 -> ROB -> CSR / RVFI / Commit
    s.wire([(1072, 196), (1122, 196)], "dataflow", "WB0", (1097, 188), wire_id="l2b_ex0_rob", struct_hint="cdb_wb_t[0]")
    s.wire([(1072, 302), (1122, 302)], "dataflow", "WB1", (1097, 294), wire_id="l2b_ex1_rob", struct_hint="cdb_wb_t[1]")
    s.wire([(1268, 200), (1302, 200)], "flush", "", wire_id="l2b_rob_csr", bidir=True)
    s.wire([(1268, 316), (1302, 316)], "bypass", "", wire_id="l2b_rob_rvfi")
    s.wire([(1438, 260), (1466, 260)], "dataflow", "", wire_id="l2b_cm_ctrl")

    # 4. Wide Clean Middle Corridor between Block C (Y=482) & Block D (Y=554):
    #    - Y=502: Emerald dashed 3-CDB Wakeup + Bypass Bus (label strictly between X=720 & X=934 -> ZERO crossing!)
    #    - Y=528: Purple AGU mem_issue_t bus!
    s.wire([(1208, 600), (1208, 502), (500, 502), (500, 450)], "bypass", "3-CDB Wakeup / Bypass", (827, 499), wire_id="l2b_cdb_bus", struct_hint="cdb_wb_t[2:0]")
    for cx, cy in [(636, 450), (720, 442)]:
        s.wire([(cx, 502), (cx, cy)], "bypass", "", wire_id=f"l2b_cdb_tap_{cx}")
        s.dot(cx, 502, "bypass")
    s.wire([(1208, 502), (1102, 502), (1102, 344), (1122, 344)], "bypass", "", wire_id="l2b_cdb_rob")
    s.dot(1102, 502, "bypass")

    # Rename -> LQ/SQ Alloc (exits cleanly to right of Block D tab at X=226, drops into LQ at X=226!)
    s.wire([(258, 464), (258, 528), (226, 528), (226, 588)], "memory", "mem_alloc_t", (298, 525), wire_id="l2b_ren_alloc", struct_hint="mem_alloc_t[1:0]")
    # AGU -> dTLB / MemBlock (Y=528)
    s.wire([(934, 450), (934, 528), (594, 528), (594, 588)], "memory", "mem_issue_t (AGU VA + Store)", (764, 525), wire_id="l2b_agu_mem", struct_hint="mem_issue_t")

    # MemBlock Internal Flows
    s.wire([(140, 690), (140, 672)], "bypass", "STLF", (164, 684), wire_id="l2b_sq_lq")
    s.wire([(240, 733), (266, 733)], "memory", "", wire_id="l2b_sq_amo", bidir=True)
    s.wire([(240, 630), (410, 630)], "memory", "VA/PA", (325, 622), wire_id="l2b_lq_tlb", bidir=True)
    s.wire([(466, 672), (466, 690)], "memory", "", wire_id="l2b_itlb_ptw", bidir=True)
    s.wire([(594, 672), (594, 690)], "memory", "", wire_id="l2b_dtlb_ptw", bidir=True)
    s.wire([(650, 630), (688, 630)], "memory", "PA", (669, 622), wire_id="l2b_tlb_dc")
    s.wire([(804, 630), (822, 630)], "memory", "", wire_id="l2b_tag_sram")
    s.wire([(650, 733), (672, 733), (672, 688), (854, 688), (854, 684)], "memory", "Coherent PTE", (748, 686), wire_id="l2b_ptw_dc")
    s.wire([(1000, 636), (1024, 636)], "train", "", wire_id="l2b_sram_cap", layer="sram")
    s.wire([(1048, 636), (1072, 636)], "memory", "", wire_id="l2b_cap_mux")
    s.wire([(1102, 639), (1132, 639)], "memory", "", wire_id="l2b_mux_wb")
    s.wire([(1000, 738), (1314, 738), (1314, 630), (1344, 630)], "bus", "MSHR", (1314, 682), wire_id="l2b_mshr_bus", bidir=True)
    s.wire([(1314, 738), (1344, 738)], "bus", "", wire_id="l2b_mmio_bus", bidir=True)

    s.legend_footer(834, [
        ("Uop / Register Dataflow", "#1d4ed8", False),
        ("3-CDB Wakeup & Bypass", "#059669", True),
        ("1-Cyc Branch Redirect", "#dc2626", False),
        ("CSR / Trap Flush", "#e11d48", True),
        ("Mem / TLB / Coherent PTW", "#7c3aed", False),
        ("OpenRAM D$ Macro", "#ea580c", False),
    ])
    return s.render(standalone)


# ===========================================================================
# Complete Technical Inspector Database (ALL detailed prose/specs/structs live HERE!)
# ===========================================================================
MODULE_DB: Dict[str, dict] = {
    "soc_top": {
        "name": "core_soc_top",
        "domain": "SoC Top",
        "view": "l0",
        "drill": "l1",
        "rtl": ["rtl/top/core_soc_top.sv", "rtl/top/core_cpu_asic_top.sv"],
        "summary": "Linux 5.0-capable RV32IMAC_Zicsr_Zifencei SoC integrating the 2-wide OoO CoreKernel-O2 CPU, dual-plane crossbar, dual-port BootROM, CLINT, SiFive PLIC v1.0, NS16550A UART0, and SysCon finisher using a QEMU riscv32 virt-aligned memory map.",
        "specs": [
            ("ISA", "RV32IMAC_Zicsr_Zifencei + M/S/U Priv v1.12 + Sv32"),
            ("Memory Map", "BootROM 0x1000 · CLINT 0x0200_0000 · PLIC 0x0C00_0000 · UART 0x1000_0000 · RAM 0x8000_0000"),
            ("Bus Fabric", "Plane 1A/1B 64-bit Burst RAM + Plane 2 32-bit Uncached MMIO"),
            ("Linux 5.0 Boot", "55.93M retired insns · 148.76M cycles · 0.95s silicon boot @ 156.9 MHz TT · BusyBox / #"),
        ],
        "structs": ["mem_burst_req_t", "mem_burst_rsp_t", "mmio_req_t", "rvfi_pkt_t"],
        "metrics": ["8.00M Linux 5.0 Lockstep RVFI Diff-Test: diff_err = 0", "0.95s real silicon boot (OpenSBI + Linux 5.0 + interactive BusyBox / #)"],
    },
    "cpu_top": {
        "name": "core_cpu_asic_top / core_cpu_top",
        "domain": "Processor Core",
        "view": "l1",
        "drill": "l1",
        "rtl": ["rtl/top/core_cpu_top.sv", "rtl/top/core_cpu_asic_top.sv"],
        "summary": "v1.2 Route B SKY130A 130 nm ASIC signoff boundary containing all 4 microarchitectural domains (Blocks A–D) and 9 hard macros (8× OpenRAM 12 KB SRAM + 1× DRC=0 met5 Silicon Logo in NE bay).",
        "specs": [
            ("PDK / Library", "SKY130A 130 nm · sky130_fd_sc_hs (12-Track)"),
            ("Die / Macros", "3250 × 2950 µm (9.59 mm²) · 245,925 StdCells · 8× OpenRAM + 1× met5 Logo"),
            ("Post-GRT STA", "156.9 MHz TT · 92.1 MHz SS · 234.8 MHz FF · Hold 全角 MET"),
            ("Synth / CTS / GRT", "Post-Synth 188.5 MHz TT · Post-CTS 160.1 MHz TT · 5 GRT ovf / 246,478 nets"),
        ],
        "structs": ["br_redir_t", "trap_flush_t", "csr_live_t", "rvfi_pkt_t"],
        "metrics": ["Peak 2-Wide ILP: 1.986 IPC · 94.3% BPU (-31.1% mispred) · 2.79× Sv32 TLB", "0.95s real silicon Linux 5.0 boot · 8M RVFI lockstep 0 err · VCS x_errs=0"],
    },
    "block_a": {
        "name": "Block A · 3-Stage Overriding BPU & 16-FTQ",
        "domain": "Frontend",
        "view": "l2a",
        "drill": "l2a",
        "rtl": ["rtl/frontend/core_bpu.sv", "rtl/frontend/core_bpu_ubtb.sv", "rtl/frontend/core_bpu_tage_scl.sv", "rtl/frontend/core_bpu_ittage.sv", "rtl/frontend/core_bpu_ras.sv", "rtl/frontend/core_ftq.sv"],
        "summary": "XiangShan-inspired decoupled 2-tier, 3-stage overriding branch predictor (Tier 1: S1 uBTB 0-cyc → S2 TAGE-SC-L 1-cyc → S3 ITTAGE 2-cyc; Tier 2: 4×1 KB OpenRAM + folded history + commit training/checkpoint loop) feeding a 16-entry 4-pointer FTQ.",
        "specs": [
            ("Tier 1 Ladder", "S1/B0 (0-cyc uBTB) · S2/B1 (1c FTB+TAGE+Loop) · S3/B2 (2c SC+ITTAGE)"),
            ("Tier 2 State", "80b GHR + 16b PHR + 104b O(1) Folded Hist + 4×1 KB OpenRAM (P1/P0)"),
            ("Accuracy", "94.3% branch accuracy · -31.1% mispredictions vs Lite BPU"),
            ("Training", "Zero speculative pollution via ROB-commit Port 0 writeback"),
        ],
        "structs": ["bpu_pred_t", "bpu_train_t", "br_redir_t"],
        "metrics": ["94.3% BPU acc (-31.1% mispred) · s2_ov=26,013, s3_ov=8,536 (3M Linux)", "Synthetic benchmark MPKI reduction: -61.9%"],
    },
    "bpu_top": {
        "name": "core_bpu (3-Stage Overriding BPU)",
        "domain": "Frontend BPU",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_bpu.sv", "rtl/frontend/core_bpu_tage_scl.sv", "rtl/frontend/core_bpu_ittage.sv"],
        "summary": "Parametric BPU_PROFILE=0 (Lite: uBTB+Bimodal+RAS) or BPU_PROFILE=1 (Full: uBTB+FTB+TAGE-SC-L+ITTAGE+RAS) with exact 1-cycle recovery of GHR/PHR/RAS across all override and mispredict events.",
        "specs": [
            ("B0 (s1)", "16-entry full-assoc uBTB + RAS peek + OpenRAM Port 1 launch"),
            ("B1 (s2)", "32-entry 2-way FTB + TAGE (512×2b + 4×128 {8,16,36,80}) + 16-Loop + 8-RAS"),
            ("B2 (s3)", "SC (3×64×6b GEHL Bias/G1/G2) + ITTAGE (3×32 {6,16,40})"),
            ("Recovery", "Exact 1-cycle rollback on s2_ov, s3_ov, ifu_redir, EX0 br_redir, trap_flush"),
        ],
        "structs": ["bpu_pred_t", "bpu_train_t"],
        "metrics": ["Linux 1M Window: br_acc=94.49%, MPKI=10.33", "Commit-only Port 0 training eliminates speculative corruption"],
    },
    "bpu_fh": {
        "name": "PC Gen & O(1) Folded History Engine",
        "domain": "Frontend BPU",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_bpu.sv"],
        "summary": "Maintains 13 incremental folded history registers (104 bits in fh_bundle_t) alongside 80-bit GHR and 16-bit PHR. Each prediction step takes only 1 rotate + 2 XOR2 gates.",
        "specs": [
            ("GHR / PHR", "80-bit Global History + 16-bit Path History"),
            ("Folded Bundle", "104b fh_bundle_t (i8/i16/i36/i80, t16a/b, t36a/b, t80a/b, it16i, it40i/t)"),
            ("Priority MUX", "trap_flush > EX0 br_redir > F2 ifu_redir > s3_ov > s2_ov > s1_pred"),
        ],
        "structs": ["bpu_pred_t", "br_redir_t"],
        "metrics": ["64-bit compact bpu_meta stored in FTQ for 1-cycle recovery & training"],
    },
    "bpu_s1": {
        "name": "B0 (s1) · 16-Entry uBTB & RAS Peek",
        "domain": "Frontend BPU",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_bpu_ubtb.sv"],
        "summary": "Zero-bubble first-stage predictor delivering next-cycle fetch targets immediately while launching OpenRAM Port 1 reads for B1 TAGE tables on negedge clk.",
        "specs": [
            ("Capacity", "16-entry fully associative flip-flop uBTB (PC[15:1] partial tag)"),
            ("Latency", "0 bubbles on hit"),
            ("SRAM Launch", "Drives TAGE T1–T4 Port 1 address for B1 capture"),
        ],
        "structs": ["bpu_pred_t"],
        "metrics": ["Active in both BPU_PROFILE=0 (Lite) and BPU_PROFILE=1 (Full)"],
    },
    "bpu_s2": {
        "name": "B1 (s2) · FTB + TAGE + Loop + RAS",
        "domain": "Frontend BPU",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_bpu_tage_scl.sv", "rtl/frontend/core_bpu_ras.sv"],
        "summary": "Second-stage high-accuracy predictor combining 32-entry 2-way FTB, 4-table OpenRAM TAGE ({8,16,36,80}), 16-entry Loop Predictor, and 8-entry speculative RAS with 1-cycle s2_override.",
        "specs": [
            ("FTB", "32-entry 2-way set-associative Fetch Target Buffer"),
            ("TAGE", "512×2b Bimodal + 4×128 Tagged Tables (4×1 KB OpenRAM)"),
            ("Loop (L)", "16-entry full-assoc {tag, spec_cnt, trip_cnt, conf, age}"),
            ("RAS", "8-entry speculative return stack with checkpoint TOS"),
        ],
        "structs": ["bpu_pred_t", "bpu_train_t"],
        "metrics": ["26,013 s2 overrides in 3M Linux 5.0 window", "Background 1-row useful decay eliminates 6K-FF clear tree"],
    },
    "bpu_s3": {
        "name": "B2 (s3) · Statistical Corrector (SC) + ITTAGE",
        "domain": "Frontend BPU",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_bpu_tage_scl.sv", "rtl/frontend/core_bpu_ittage.sv"],
        "summary": "Third-stage overriding predictor adding a 3-table GEHL Statistical Corrector (Bias + G1(4) + G2(12)) and a 3×32 Indirect Target TAGE for non-return JALR (Linux VFS/switch/trap vectors).",
        "specs": [
            ("SC (GEHL)", "3 × 64 × 6-bit signed tables + adaptive UpdateThreshold"),
            ("ITTAGE", "3 × 32-entry tagged indirect target tables (L = {6, 16, 40})"),
            ("Override Penalty", "2 frontend cycles (saves 7-cycle backend mispredict flush)"),
        ],
        "structs": ["bpu_pred_t", "bpu_train_t"],
        "metrics": ["8,536 s3 overrides in 3M Linux 5.0 window"],
    },
    "bpu_train_box": {
        "name": "Commit-Time BPU Training Engine",
        "domain": "Frontend BPU",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_bpu.sv", "rtl/frontend/core_ftq.sv"],
        "summary": "Consumes bpu_train_t emitted by FTQ commPtr when a fetch block retires from ROB, updating uBTB, FTB, TAGE (via OpenRAM Port 0), Loop, SC, and ITTAGE cleanly without speculative pollution.",
        "specs": [
            ("Trigger", "ROB commit with comm_ftq_end=1"),
            ("SRAM Port", "OpenRAM Port 0 (1RW) — zero conflict with Port 1 predictions"),
        ],
        "structs": ["bpu_train_t"],
        "metrics": ["100% consistent PHR/GHR training across s1/s2/s3 and br_redir"],
    },
    "ftq": {
        "name": "core_ftq (16-Entry Fetch Target Queue)",
        "domain": "Frontend",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_ftq.sv"],
        "summary": "Decouples BPU prediction from IFU instruction fetch and offloads 32-bit PCs out of the 32-entry ROB via 4 dedicated read ports (EX0, EX1, CM0, CM1).",
        "specs": [
            ("Depth", "16 entries circular ring"),
            ("Pointers", "bpuPtr · ifuPtr · decPtr · commPtr"),
            ("PC Offload Ports", "4 read ports (EX0 BRU, EX1 AUIPC/CSR, CM0/CM1 RVFI)"),
            ("Storage Saved", "Eliminates 32×32 = 1,024 PC flip-flops from ROB"),
        ],
        "structs": ["bpu_pred_t", "bpu_train_t", "br_redir_t"],
        "metrics": ["Supports in-place s2/s3 override and 1-cycle EX0 redirect rewind"],
    },
    "ftq_pc": {"alias": "ftq"},
    "block_b": {
        "name": "Block B · VIPT 4 KB I-Cache, IFU & 8-IBuf",
        "domain": "Frontend",
        "view": "l2a",
        "drill": "l2a",
        "rtl": ["rtl/frontend/core_icache.sv", "rtl/frontend/core_ifu.sv", "rtl/frontend/core_ibuf.sv"],
        "summary": "3-stage instruction fetch pipeline (F0/F1/F2) delivering 64 bits/cycle from 2×2 KB OpenRAM macros, slicing mixed 16b RVC / 32b RV32 instructions into up to 2 packets/cycle into an 8-entry IBuffer.",
        "specs": [
            ("Geometry", "4 KB 2-way VIPT (64 sets × 32 B, VA[10:5] zero aliasing)"),
            ("OpenRAM Timing", "Strict negedge→posedge 0-logic capture flops in F1"),
            ("Post-Synth / GRT", "108.6 MHz SS Synth · 52.5 MHz SS Post-GRT · FF Hold +0.104 ns MET"),
        ],
        "structs": ["if_ibuf_pkt_t", "mem_burst_req_t", "mem_burst_rsp_t"],
        "metrics": ["9/9 directed tests + 20k random fuzzer + OPENRAM_NEGEDGE PASS"],
    },
    "icache": {
        "name": "core_icache (4 KB 2-Way VIPT L1 I$)",
        "domain": "Frontend",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_icache.sv", "rtl/sram/core_sram_1rw1r_wrap.sv"],
        "summary": "Read-only 4 KB 2-way VIPT I-Cache backed by 2×2 KB OpenRAM 1RW1R macros. Port 0 reads word VA[10:2] and Port 1 reads VA[10:2]+1 to supply a 64-bit fetch window every cycle with unconditional F1 posedge capture.",
        "specs": [
            ("Arrays", "2× 2 KB OpenRAM (data) + 2×64×21b unreset dfxtp_2 FF (tags)"),
            ("VIPT Aliasing", "2 KB/Way ≤ 4 KB Page → 100% Zero Aliasing"),
            ("SKY130A PnR", "1650×950 µm · 13,636 active cells · 2×2 KB macros · 52.5 MHz Post-GRT"),
            ("FENCE.I", "Single-cycle clear of all 128 valid bits"),
        ],
        "structs": ["mem_burst_req_t", "mem_burst_rsp_t"],
        "metrics": ["Post-Synth 3-Corner STA: 186.3 TT / 108.6 SS / 192.1 FF MHz (All MET)"],
    },
    "ifu": {
        "name": "core_ifu (F2 RVC Aligner & Predecoder)",
        "domain": "Frontend",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_ifu.sv"],
        "summary": "Performs 2:1 way selection, mixed 16-bit RVC / 32-bit RV32 instruction boundary slicing (up to 2 insns/cycle), cross-line/cross-page 32-bit stitching via 16-bit cross_line_buf, and F2 fast JAL/phantom-branch redirect.",
        "specs": [
            ("Bandwidth", "Up to 2 full instructions/cycle (32+32, 32+16, 16+32, 16+16)"),
            ("Cross-Page Fault", "Preserves exact RISC-V stval/mtval = pc + 2 via exc_hi_half"),
            ("F2 Self-Redir", "2-cycle frontend redirect on cold-miss JAL or phantom branch"),
        ],
        "structs": ["if_ibuf_pkt_t"],
        "metrics": ["priv_sv32 cross-page 32b instruction page fault verified (diff_err=0)"],
    },
    "ibuf": {
        "name": "core_ibuf (8-Entry 2-Wide IBuffer)",
        "domain": "Frontend",
        "view": "l2a",
        "rtl": ["rtl/frontend/core_ibuf.sv"],
        "summary": "8-entry circular instruction buffer decoupling IFU fetch bursts from backend decode/rename backpressure, supporting 0/1/2 enqueue and 0/1/2 dequeue per cycle.",
        "specs": [
            ("Depth / Width", "8 entries · 2-Wide enqueue & 2-Wide dequeue"),
            ("Flush", "Single-cycle flush on br_redir.mispred or trap_flush"),
        ],
        "structs": ["if_ibuf_pkt_t"],
        "metrics": ["Feeds core_decode[0..1] in Block C"],
    },
    "ic_bus": {"alias": "bus_xbar"},
    "frontend_grp": {"alias": "block_a"},
    "midend_grp": {"alias": "rename"},
    "backend_grp": {"alias": "block_c"},
    "block_c": {
        "name": "Block C · 2-Wide Mid-End & 3-Slot OoO Backend",
        "domain": "Backend",
        "view": "l2b",
        "drill": "l2b",
        "rtl": ["rtl/backend/core_midend_backend.sv", "rtl/midend/core_decode.sv", "rtl/midend/core_rename.sv", "rtl/backend/core_iq.sv", "rtl/backend/core_prf.sv", "rtl/backend/core_rob.sv"],
        "summary": "Full 2-wide out-of-order execution engine featuring 4-slot 1-cycle branch checkpointing, 3×8 split issue queues with 8×8 age-matrix select, 64×32b 6R3W PRF, 3 execution pipes, 32-entry ROB, and Priv v1.12 CSR/RVFI.",
        "specs": [
            ("Widths", "2-Wide Decode/Rename/Dispatch/Commit · 3-Slot Issue · 3-CDB WB"),
            ("Structures", "3×8 Split IQ · 64×32b 6R3W PRF · 32-ROB · 4-Slot Branch Chkpt"),
            ("Peak IPC", "1.9860 IPC on 32b ILP loop (99.3% of 2.00 limit)"),
        ],
        "structs": ["dec_uop_t", "rn_uop_t", "cdb_wb_t", "br_redir_t", "trap_flush_t", "rvfi_pkt_t"],
        "metrics": ["ooo_stress: 75.6% dual-retire cycles · diff_err=0 · VCS x_errs=0"],
    },
    "decode": {
        "name": "core_decode & core_rvc_decomp (2-Wide)",
        "domain": "Mid-End",
        "view": "l2b",
        "rtl": ["rtl/midend/core_decode.sv", "rtl/midend/core_rvc_decomp.sv"],
        "summary": "Dual combinational RV32C 16→32 decompressors and RV32IMAC decoders emitting unified dec_uop_t packets with static privilege checks, serialization tagging, and dynamic ALU0/ALU1 balancing eligibility.",
        "specs": [
            ("Width", "2 instructions/cycle"),
            ("ISA Decode", "RV32I + M + A + C + Zicsr + Zifencei + Priv v1.12"),
            ("Serialization", "Marks CSR/MRET/SRET/FENCE.I/SFENCE.VMA/WFI/LR/SC/AMO as is_serial"),
        ],
        "structs": ["if_ibuf_pkt_t", "dec_uop_t"],
        "metrics": ["Zero illegal-instruction escape in RVFI diff-test"],
    },
    "rename": {
        "name": "core_rename (2-Wide Rename + 4-Chkpt + Dispatch)",
        "domain": "Mid-End",
        "view": "l2b",
        "rtl": ["rtl/midend/core_rename.sv"],
        "summary": "Maps architectural registers to 64 physical registers via 4R2W sRAT with intra-pair RAW/WAW bypass, 3-pointer 32-entry Freelist, 64-bit busy_table, and 4-slot single-cycle branch checkpointing.",
        "specs": [
            ("RAT", "sRAT (32×6b, 4R2W) + aRAT (commit snapshot) · p0=x0 hardwired"),
            ("Branch Checkpoint", "4 slots capturing {sRAT, FL_head, ROB/LQ/SQ_tail} for 1-cyc recovery"),
            ("Dispatch", "Atomic 2W/1W routing to IQ_ALU0, IQ_ALU1, IQ_MEM, ROB, LQ/SQ"),
        ],
        "structs": ["dec_uop_t", "rn_uop_t", "mem_alloc_t", "br_redir_t"],
        "metrics": ["Zero physical register leaks across 55.93M Linux 5.0 instructions"],
    },
    "iq_alu0": {
        "name": "IQ_ALU0 (8-Entry Issue Queue · Slot 0)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_iq.sv", "rtl/common/core_age_select.sv"],
        "summary": "8-entry out-of-order issue queue feeding Slot 0 (ALU0 + BRU). Performs 3-CDB 6-bit tag wakeup and oldest-first selection via a compact 28-FF 8×8 upper-triangular age matrix.",
        "specs": [
            ("Entries", "8 entries · 6-bit 3-CDB wakeup CAM"),
            ("Arbitration", "Oldest-first 8×8 age matrix (core_age_select.sv)"),
            ("Kill", "Single-cycle selective squash via (br_dep_mask & br_redir.chkpt_mask)"),
        ],
        "structs": ["rn_uop_t", "cdb_wb_t", "br_redir_t"],
        "metrics": ["Early 1-cycle speculative ALU wakeup enables back-to-back 1c ALU chains"],
    },
    "iq_alu1": {
        "name": "IQ_ALU1 (8-Entry Issue Queue · Slot 1)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_iq.sv", "rtl/common/core_age_select.sv"],
        "summary": "8-entry issue queue feeding Slot 1 (ALU1 + Booth MDU + CSR/Sys). Enforces ROB-head serialization (serial_allow) for CSR and privileged system instructions.",
        "specs": [
            ("Entries", "8 entries · oldest-first 8×8 age matrix"),
            ("Bound FUs", "ALU1 (1c), Booth MUL (3c), Iterative DIV/REM, CSR/Sys"),
            ("Ordering", "is_serial uops issue strictly when rob_idx == rob_head_idx"),
        ],
        "structs": ["rn_uop_t", "cdb_wb_t"],
        "metrics": ["Dynamic load balancing distributes pure ALU ops across IQ_ALU0 & IQ_ALU1"],
    },
    "iq_mem": {
        "name": "IQ_MEM (8-Entry Issue Queue · Slot 2)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_iq.sv", "rtl/common/core_age_select.sv"],
        "summary": "8-entry issue queue feeding Slot 2 (AGU → MemBlock). Issues loads and stores out-of-order once base/data operands wake up; serializes atomics and MMIO at ROB head.",
        "specs": [
            ("Entries", "8 entries · oldest-first 8×8 age matrix"),
            ("Target", "Slot 2 AGU → mem_issue_t into core_memblock"),
        ],
        "structs": ["rn_uop_t", "mem_issue_t"],
        "metrics": ["Decouples memory latency from integer execution pipes"],
    },
    "prf": {
        "name": "core_prf (64×32-bit 6R3W Physical Register File)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_prf.sv"],
        "summary": "Unified 64-entry × 32-bit physical register file (32 architectural + 32 speculative, p0=0) occupying a dedicated 1-cycle RF read stage with 3-way EX/CDB→RF bypass muxes.",
        "specs": [
            ("Organization", "64 × 32-bit · 6 Read Ports / 3 Write Ports (6R3W)"),
            ("Storage Cells", "Unreset sky130_fd_sc_hs__dfxtp_2 flip-flops (p0 hardwired 0)"),
            ("Bypass", "3-way CDB0/CDB1/CDB2 forwarding into EX0/EX1/EX2"),
        ],
        "structs": ["cdb_wb_t"],
        "metrics": ["Dedicated RF stage keeps PRF mux tree off the EX ALU critical path"],
    },
    "ex_alu0_bru": {
        "name": "EX0 · ALU0 + Branch Resolution Unit (BRU)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_alu.sv", "rtl/backend/core_bru.sv"],
        "summary": "Single-cycle 32-bit ALU and sole Branch Resolution Unit. Compares resolved branch direction and target against FTQ pred_target and broadcasts 1-cycle br_redir_t across the core.",
        "specs": [
            ("Latency", "1 cycle (back-to-back wakeup via CDB0)"),
            ("Operations", "RV32I ALU + BEQ/BNE/BLT/BGE/BLTU/BGEU/JAL/JALR"),
            ("Mispredict", "1-cycle br_redir_t restores Checkpoint sRAT/FL/ROB/LQ/SQ & redirects BPU"),
        ],
        "structs": ["br_redir_t", "cdb_wb_t"],
        "metrics": ["Shortest mispredict penalty: 7 cycles (F0 → EX0)"],
    },
    "ex_alu1_mdu": {
        "name": "EX1 · ALU1 + Booth MDU + CSR/Sys",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_alu.sv", "rtl/backend/core_mdu.sv", "rtl/backend/core_csr.sv"],
        "summary": "Second integer pipe hosting ALU1, Radix-4 Booth 3-cycle pipelined multiplier / iterative divider (core_mdu — full SKY130A RTL-to-GDSII signoff), and Privileged v1.12 CSR execution.",
        "specs": [
            ("Latencies", "ALU1: 1c · MUL/MULH*: 3c pipelined · DIV/REM: iterative"),
            ("MDU Signoff", "458×458 µm · 7,031 cells · DRV=0 · Magic DRC=0 · Netgen LVS=MATCH"),
            ("MDU Post-Synth", "110.7 MHz TT / 59.7 MHz SS / 164.5 MHz FF (Hold MET)"),
        ],
        "structs": ["cdb_wb_t", "csr_live_t", "trap_flush_t"],
        "metrics": ["Full GDSII taped-out execution slice (sky130_exec_slice_layout.png)"],
    },
    "ex_agu": {
        "name": "EX2 · Address Generation Unit (AGU)",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/backend/core_midend_backend.sv", "rtl/memblock/core_memblock.sv"],
        "summary": "Computes 32-bit effective virtual address (rs1 + imm) for Slot 2 loads, stores, and atomics, emitting mem_issue_t into MemBlock M1.",
        "specs": [
            ("Operation", "VA = base_val + imm · checks alignment for LH/LW/SH/SW"),
            ("Interface", "mem_issue_t (valid/ready handshake into core_memblock)"),
        ],
        "structs": ["mem_issue_t"],
        "metrics": ["Supports full RV32I + RV32A load/store/LR/SC/AMO ops"],
    },
    "rob": {
        "name": "core_rob (32-Entry Circular Reorder Buffer)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_rob.sv"],
        "summary": "32-entry in-order retirement buffer (~44b/entry; PC offloaded to FTQ; single shared oldest_exc_tval register) supporting 2-wide commit, precise traps/interrupts, and 2-slot RVFI output.",
        "specs": [
            ("Depth / Width", "32 entries · 2-Wide alloc & 2-Wide retire"),
            ("Compression", "No 32b PC in ROB (uses ftq_idx+off) · 1× oldest_exc_tval"),
            ("Commit Rules", "Exceptions/serial ops commit solo at Slot 0; max 1 store/cyc"),
        ],
        "structs": ["cdb_wb_t", "trap_flush_t", "rvfi_pkt_t"],
        "metrics": ["16,007 dual-commit cycles in 32b ILP benchmark (1.9860 IPC)"],
    },
    "csr_unit": {
        "name": "core_csr (RISC-V Priv v1.12 CSR & Trap Unit)",
        "domain": "Backend",
        "view": "l2b",
        "rtl": ["rtl/backend/core_csr.sv", "rtl/inc/core_csr_defs.svh"],
        "summary": "Implements full M/S/U-mode CSRs (mstatus/sstatus, medeleg/mideleg, mie/mip, satp, mtvec/stvec, mepc/sepc, mcause/scause, mtval/stval, PMP probes, mcycle/minstret) and broadcasts live csr_live_t.",
        "specs": [
            ("Modes", "Machine (M), Supervisor (S), User (U) · MISA = 0x4014_1105"),
            ("Delegation", "Full medeleg / mideleg trap & interrupt delegation for OpenSBI + Linux"),
            ("Broadcast", "Zero-cycle live csr_live_t (priv, satp, SUM, MXR, MPRV, IRQ)"),
        ],
        "structs": ["csr_live_t", "trap_flush_t"],
        "metrics": ["Boots OpenSBI v0.9 + Linux 5.0.0 RV32 kernel cleanly"],
    },
    "comm_bcast": {"alias": "rob"},
    "block_d": {
        "name": "Block D · Out-of-Order Coherent MemBlock",
        "domain": "MemBlock",
        "view": "l2b",
        "drill": "l2b",
        "rtl": ["rtl/memblock/core_memblock.sv", "rtl/memblock/core_dcache.sv", "rtl/memblock/core_tlb.sv", "rtl/memblock/core_ptw.sv"],
        "summary": "Out-of-order memory subsystem uniting 8-LQ, 8-SQ with full-coverage byte-mask STLF, parametric iTLB/dTLB, coherent D$-backed Sv32 PTW, 4 KB VIPT WB D$ (2×2 KB OpenRAM, 1-MSHR), and RV32A atomics.",
        "specs": [
            ("Queues", "8-Entry LQ + 8-Entry SQ (STLF + 1-cyc checkpoint rollback)"),
            ("MMU", "8-iTLB + 16-dTLB + Shared Coherent Abortable Sv32 PTW"),
            ("L1 D-Cache", "4 KB 2-way VIPT Write-Back (2×2 KB OpenRAM) + 1-MSHR Hit-Under-Miss"),
        ],
        "structs": ["mem_alloc_t", "mem_issue_t", "ptw_req_t", "ptw_rsp_t", "cdb_wb_t", "mem_burst_req_t", "mmio_req_t"],
        "metrics": ["TLB (8,16) vs (0,0) ablation: 2.79× Linux Sv32 speedup (IPC 0.2364 → 0.6597)"],
    },
    "memblock_grp": {"alias": "block_d"},
    "lq_unit": {
        "name": "8-Entry Circular Load Queue (LQ)",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/memblock/core_memblock.sv"],
        "summary": "Tracks up to 8 in-flight loads with sq_tail_snap ordering tags. Enforces conservative memory disambiguation (waits if an older store lacks address) and replays on partial STLF or MSHR fill.",
        "specs": [
            ("Depth", "8 entries · 2-Wide allocation from Rename"),
            ("Disambiguation", "Checks older SQ entries; zero false-speculation replay bugs"),
            ("Recovery", "1-cycle tail rollback on br_redir_t.mispred"),
        ],
        "structs": ["mem_alloc_t", "mem_issue_t"],
        "metrics": ["Verified with randomized STLF/MSHR/branch-kill fuzzer"],
    },
    "sq_unit": {
        "name": "8-Entry Store Queue (SQ), STLF & RV32A Engine",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/memblock/core_memblock.sv"],
        "summary": "Buffers speculative stores until ROB commit, performs single-cycle byte-mask Store-to-Load Forwarding (STLF), drains committed stores to D$ Port 0 or MMIO, and executes ROB-head LR.W/SC.W/AMO*.",
        "specs": [
            ("Depth", "8 entries · full-associative address CAM"),
            ("STLF", "Full-coverage forwarding from youngest older matching store"),
            ("Atomics", "ROB-head LR.W reservation register + SC.W + 9 AMO ops on D$"),
        ],
        "structs": ["mem_alloc_t", "mem_issue_t", "mmio_req_t"],
        "metrics": ["Snooped by Sv32 PTW so newly written Linux PTEs are visible immediately"],
    },
    "tlb_unit": {
        "name": "core_tlb (Parametric L1 iTLB & L1 dTLB)",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/memblock/core_tlb.sv"],
        "summary": "Fully associative flip-flop TLBs (default 8-iTLB / 16-dTLB; parameterized 0/2/4/8/16 for ablation) with 0-cycle hit, 4 KiB & 4 MiB superpages, ASID/Global tags, 4-mode SFENCE.VMA, and Linux-safe A/D handling.",
        "specs": [
            ("Capacity", "iTLB=8, dTLB=16 (supports 0/2/4/8/16 ablation sweep)"),
            ("Latency / II", "0-cycle combinational hit · 1.0 lookup/cycle"),
            ("A/D Safety", "A=0 faults without TLB fill; Store hit on D=0 forces coherent PTW re-walk"),
        ],
        "structs": ["ptw_req_t", "ptw_rsp_t", "csr_live_t", "trap_flush_t"],
        "metrics": ["3M Linux Sv32: (0,0) IPC 0.2364 → (2,2) 0.6415 → (4,4)/(8,16) 0.6597 (2.79×)"],
    },
    "ptw_unit": {
        "name": "core_ptw (Coherent Abortable Sv32 PTW)",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/memblock/core_ptw.sv"],
        "summary": "Shared 3-state Sv32 2-level hardware page table walker (4 MiB superpage + 4 KiB leaf) that reads PTEs coherently through SQ-snoop → L1 D-Cache Port 1 instead of bypassing to DRAM.",
        "specs": [
            ("FSM", "Compact 3-state fused FSM (IDLE → PTE_REQ → PTE_WAIT)"),
            ("Coherence", "SQ-Snoop → D$ Port 1 (reads dirty kernel page tables with zero flush)"),
            ("Abortable", "Cancels speculative walk immediately on br_redir or SFENCE.VMA"),
        ],
        "structs": ["ptw_req_t", "ptw_rsp_t"],
        "metrics": ["Zero dirty-PTE coherence bugs across 55.93M Linux 5.0 instructions"],
    },
    "dcache": {
        "name": "core_dcache (4 KB 2-Way VIPT Write-Back L1 D$)",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/memblock/core_dcache.sv", "rtl/sram/core_sram_1rw1r_wrap.sv"],
        "summary": "Write-back 4 KB 2-way VIPT D-Cache on 2×2 KB OpenRAM macros with strict negedge→posedge 0-logic dout capture, 1-entry non-blocking MSHR (Hit-Under-Miss), CLEAN_ALL (FENCE.I), and direct AMO RMW.",
        "specs": [
            ("Geometry", "4 KB = 2 Ways × 64 Sets × 32 B (2 KB/Way → zero VIPT aliasing)"),
            ("Dual Ports", "Port 0 (1RW): Commit/Refill/Evict/AMO · Port 1 (1R): Load/PTW"),
            ("Non-Blocking", "1-MSHR allows independent Port 1 Load/PTW hits during miss refill"),
        ],
        "structs": ["mem_burst_req_t", "mem_burst_rsp_t"],
        "metrics": ["Silicon-safe same-address Port 0/1 forwarding & partial-byte stall"],
    },
    "mem_wb_box": {
        "name": "M2 Load Completion & CDB Slot 2",
        "domain": "MemBlock",
        "view": "l2b",
        "rtl": ["rtl/memblock/core_memblock.sv"],
        "summary": "Merges D-Cache way-mux output with STLF forwarded bytes, performs sub-word sign/zero extension, broadcasts non-speculative CDB2 wakeup, and writes back to PRF Port 2 & ROB.",
        "specs": [
            ("Load-to-Use", "3 cycles (non-speculative wakeup eliminates replay complexity)"),
            ("Outputs", "mem_wb_o (cdb_wb_t), mem_wkp_valid/pd, RVFI mem sideband"),
        ],
        "structs": ["cdb_wb_t", "rvfi_pkt_t"],
        "metrics": ["Exact byte-mask RVFI memory verification (rmask/wmask/rdata/wdata)"],
    },
    "sram_tage": {
        "name": "4× 1 KB OpenRAM Hard Macros (TAGE T1–T4)",
        "domain": "OpenRAM Macro",
        "view": "l2a",
        "rtl": ["rtl/sram/core_sram_1rw1r_wrap.sv", "rtl/frontend/core_bpu_tage_scl.sv"],
        "summary": "Four SKY130A 1 KB 1RW1R OpenRAM hard macros (sky130_sram_1kbyte_1rw1r_32x256_8, 479.8×397.5 µm each) backing TAGE tagged tables T1..T4 with conflict-free Port 1 predict / Port 0 train.",
        "specs": [
            ("Macro Cell", "sky130_sram_1kbyte_1rw1r_32x256_8 (4 instances)"),
            ("Footprint", "479.8 × 397.5 µm each · Total 0.763 mm²"),
            ("Timing Rule", "negedge clk launch → unconditional posedge capture"),
        ],
        "structs": ["bpu_pred_t", "bpu_train_t"],
        "metrics": ["Placed symmetrically on lower left/right walls of core_cpu_asic_top"],
    },
    "sram_icache": {
        "name": "2× 2 KB OpenRAM Hard Macros (L1 I$ Way 0 / 1)",
        "domain": "OpenRAM Macro",
        "view": "l2a",
        "rtl": ["rtl/sram/core_sram_1rw1r_wrap.sv", "rtl/frontend/core_icache.sv"],
        "summary": "Two SKY130A 2 KB 1RW1R OpenRAM hard macros (sky130_sram_2kbyte_1rw1r_32x512_8, 683.1×416.5 µm each) providing dual-port 64-bit/cycle instruction fetch with zero VIPT aliasing.",
        "specs": [
            ("Macro Cell", "sky130_sram_2kbyte_1rw1r_32x512_8 (2 instances)"),
            ("Footprint", "683.1 × 416.5 µm each · Total 0.569 mm²"),
            ("Port Mapping", "Port 0 = word k · Port 1 = word k+1 (64b/cyc window)"),
        ],
        "structs": ["if_ibuf_pkt_t"],
        "metrics": ["Verified in standalone core_icache place-grt (52.5 MHz SS, Hold MET)"],
    },
    "sram_dcache": {
        "name": "2× 2 KB OpenRAM Hard Macros (L1 D$ Way 0 / 1)",
        "domain": "OpenRAM Macro",
        "view": "l2b",
        "rtl": ["rtl/sram/core_sram_1rw1r_wrap.sv", "rtl/memblock/core_dcache.sv"],
        "summary": "Two SKY130A 2 KB 1RW1R OpenRAM hard macros (sky130_sram_2kbyte_1rw1r_32x512_8, 683.1×416.5 µm each) with 4-bit byte write mask on Port 0 and pipelined load/PTW reads on Port 1.",
        "specs": [
            ("Macro Cell", "sky130_sram_2kbyte_1rw1r_32x512_8 (2 instances)"),
            ("Footprint", "683.1 × 416.5 µm each · Total 0.569 mm²"),
            ("Port Mapping", "Port 0 = Store/MSHR/AMO (wmask0[3:0]) · Port 1 = Load/PTW"),
        ],
        "structs": ["mem_burst_req_t", "mem_burst_rsp_t"],
        "metrics": ["Placed on upper left/right walls of core_cpu_asic_top"],
    },
    "macro_logo": {
        "name": "NE Silicon Logo Hard Macro (met5 · DRC = 0)",
        "domain": "Hard Macro (9th)",
        "view": "l0",
        "rtl": ["rtl/top/core_cpu_asic_top.sv"],
        "summary": "9th hard macro placed in the NE bay of the 3250 × 2950 µm SKY130A 12T HS die, fabricated cleanly on met5 with zero Magic DRC errors and dual-purposed as the future CK-013 PLL/DVFS clock-macro slot.",
        "specs": [
            ("Dimensions", "312 × 300 µm · NE Bay of core_cpu_asic_top"),
            ("Metal / Signoff", "SKY130A met5 · Magic DRC = 0 · Route B 9-Macro Signoff"),
            ("Post-GRT Impact", "156.9 MHz TT · 92.1 MHz SS · 234.8 MHz FF · 5 ovf / 246,478 nets"),
        ],
        "structs": [],
        "metrics": ["Magic DRC = 0 · Hold 全角 MET across TT/SS/FF"],
    },
    "bus_xbar": {
        "name": "core_bus_xbar (Dual-Plane Interconnect)",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/uncore/core_bus_xbar.sv"],
        "summary": "Lightweight dual-plane crossbar physically separating high-bandwidth 64-bit cache line bursts (I$ + D$ → Main RAM / BootROM) from 32-bit uncached MMIO peripheral traffic.",
        "specs": [
            ("Plane 1 (64-bit)", "Arbitrates I$ & D$ 4-beat 32B bursts → External Main RAM"),
            ("Plane 2 (32-bit)", "Decodes MMIO → BootROM, CLINT, PLIC, UART0, SysCon"),
        ],
        "structs": ["mem_burst_req_t", "mem_burst_rsp_t", "mmio_req_t", "mmio_rsp_t"],
        "metrics": ["Full Uncore synthesis footprint: ~36.3 kµm² on SKY130A"],
    },
    "ext_ram": {
        "name": "External 64-bit Burst Main RAM",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/top/core_soc_top.sv"],
        "summary": "Backing physical DRAM region (0x8000_0000–0x87FF_FFFF, 128 MiB default / 64 MiB Linux 5.0 image) serving 4-beat 64-bit cache line refills and dirty writebacks.",
        "specs": [
            ("Base / Size", "0x8000_0000 · 128 MiB addressable (64 MiB Linux)"),
            ("Protocol", "4-beat × 64-bit (32 B line) mem_burst_req_t / mem_burst_rsp_t"),
        ],
        "structs": ["mem_burst_req_t", "mem_burst_rsp_t"],
        "metrics": ["Holds OpenSBI fw_payload + Linux 5.0 kernel + BusyBox initramfs"],
    },
    "bootrom": {
        "name": "core_bootrom (Dual-Port Reset ROM + DTB)",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/uncore/core_bootrom.sv"],
        "summary": "Dual-port BootROM mapped at 0x0000_1000 containing the reset trampoline and flattened device tree (DTB) passed in a1 to OpenSBI/Linux.",
        "specs": [
            ("Address", "0x0000_1000 – 0x0000_FFFF (RESET_PC = 0x0000_1000)"),
            ("Ports", "Dedicated I$ fetch port + 32-bit MMIO read port"),
        ],
        "structs": ["mmio_req_t", "mmio_rsp_t"],
        "metrics": ["QEMU riscv32 virt compatible boot handoff (hartid in a0, DTB in a1)"],
    },
    "clint": {
        "name": "core_clint (Core-Local Interruptor)",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/uncore/core_clint.sv"],
        "summary": "Provides 64-bit real-time mtime counter, mtimecmp (>= comparison) generating MTIP, and msip generating MSIP for OpenSBI/Linux scheduling ticks.",
        "specs": [
            ("Address", "0x0200_0000 – 0x0200_FFFF"),
            ("Interrupts", "irq_msip_o (M-SW) · irq_mtip_o (M-Timer) · mtime_o[63:0]"),
        ],
        "structs": ["mmio_req_t", "mmio_rsp_t"],
        "metrics": ["Verified in priv_sv32_test and Linux 5.0 timer-interrupt boot"],
    },
    "plic": {
        "name": "core_plic (SiFive PLIC v1.0)",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/uncore/core_plic.sv"],
        "summary": "Platform-Level Interrupt Controller supporting 16 interrupt sources and dual M/S-mode claim/complete contexts (UART0 mapped to IRQ #10 matching QEMU virt).",
        "specs": [
            ("Address", "0x0C00_0000 – 0x0FFF_FFFF"),
            ("Contexts", "Context 0 (M-Mode MEIP) + Context 1 (S-Mode SEIP)"),
            ("IRQ #10", "UART0 NS16550A receive/transmit interrupt"),
        ],
        "structs": ["mmio_req_t", "mmio_rsp_t"],
        "metrics": ["Drives interactive Linux 5.0 BusyBox serial console interrupts"],
    },
    "uart0": {
        "name": "core_uart16550 (NS16550A Console UART)",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/uncore/core_uart16550.sv"],
        "summary": "NS16550A-compatible UART wrapping read-only ../ip/uart/rtls/{uart_tx.v, uart_rx.v} plus a fast simulation TTY sideband for high-speed Verilator Linux console I/O.",
        "specs": [
            ("Address", "0x1000_0000 – 0x1000_00FF · PLIC IRQ #10"),
            ("IP Reuse", "Read-only reuse of ../ip/uart/rtls/{uart_tx.v, uart_rx.v}"),
        ],
        "structs": ["mmio_req_t", "mmio_rsp_t"],
        "metrics": ["Outputs full OpenSBI + Linux 5.0.0 boot log and interactive / # shell"],
    },
    "syscon": {
        "name": "core_syscon (TestFinisher / Power Control)",
        "domain": "Uncore",
        "view": "l0",
        "rtl": ["rtl/uncore/core_syscon.sv"],
        "summary": "Memory-mapped test finisher & clean simulation shutdown register at 0x1000_2000 outputting sys_halt_o and 16-bit sys_exit_code_o.",
        "specs": [("Address", "0x1000_2000 – 0x1000_2FFF")],
        "structs": ["mmio_req_t", "mmio_rsp_t"],
        "metrics": ["Clean exit=0 on iss_smoke, priv_sv32, ooo_stress"],
    },
    "rvfi_obs": {
        "name": "2-Slot RVFI Commit & Perf Strobe Interface",
        "domain": "Verification",
        "view": "l0",
        "rtl": ["rtl/top/core_cpu_top.sv", "rtl/backend/core_rob.sv"],
        "summary": "Exports 2-wide RISC-V Formal Interface retirement packets (rvfi_o[1:0]) every commit cycle for zero-slip lockstep comparison against the C++ Golden ISS, plus 8 zero-cost perf_evt_o strobes.",
        "specs": [
            ("Observation", "2-Slot rvfi_pkt_t: order, insn, mode, pc_rdata/wdata, rs1/2, rd, mem"),
            ("Perf Strobes", "perf_evt_o[7:0]: BR, Mispred, S2/S3 Ov, IFU Redir, PTW, I$/D$ Miss"),
        ],
        "structs": ["rvfi_pkt_t"],
        "metrics": ["8,000,000 continuous Linux 5.0 instructions verified at diff_err = 0"],
    },
    "irq_fabric": {"alias": "plic"},
}

STRUCT_SNIPPETS: Dict[str, str] = {
    "bpu_pred_t": """// rtl/inc/core_defs.svh (BPU s1/s2/s3 -> 16-FTQ)
typedef struct packed {
  logic        valid;
  logic [30:0] start_pc;    // PC[31:1]
  logic        cfi_valid;
  logic [1:0]  cfi_offset;  // 0..3 halfword
  logic        cfi_is_rvc;
  logic [2:0]  cfi_type;    // cfi_type_e
  logic        pred_taken;
  logic [30:0] pred_target;
  logic [2:0]  ras_tos;
  logic [30:0] ras_top_val;
  logic [63:0] meta;        // TAGE-SC-L / ITTAGE
} bpu_pred_t;""",
    "bpu_train_t": """// rtl/inc/core_defs.svh (FTQ Commit -> BPU Port 0)
typedef struct packed {
  logic        valid;
  logic [30:0] start_pc;
  logic        cfi_valid;
  logic [1:0]  cfi_offset;
  logic        cfi_is_rvc;
  logic [2:0]  cfi_type;
  logic        actual_taken, mispredicted;
  logic [30:0] actual_target;
  logic [63:0] meta;
} bpu_train_t;""",
    "if_ibuf_pkt_t": """// rtl/inc/core_defs.svh (IFU -> 8-IBuf -> 2W Decode)
typedef struct packed {
  logic        valid;
  logic [31:0] inst;
  logic        is_rvc;
  logic [3:0]  ftq_idx;
  logic [1:0]  ftq_offset;
  logic        is_ftq_end, pred_taken;
  logic        exc_valid, exc_hi_half;
  logic [3:0]  exc_code;
} if_ibuf_pkt_t;""",
    "dec_uop_t": """// rtl/inc/core_defs.svh (2W Decode -> 2W Rename)
typedef struct packed {
  logic        valid, any_alu;
  logic [1:0]  iq_sel;      // ALU0 / ALU1 / MEM
  logic [2:0]  fu_cat;
  logic [3:0]  sub_op, amo_op;
  logic        rs1_en, rs2_en, rd_en, use_imm;
  logic [4:0]  rs1, rs2, rd;
  logic [31:0] imm, raw_inst;
  logic        is_store, is_load, is_branch, is_rvc, is_serial;
  logic [3:0]  ftq_idx; logic [1:0] ftq_offset;
  logic        pred_taken, is_ftq_end, exc_valid, exc_hi_half;
  logic [3:0]  exc_code;
} dec_uop_t;""",
    "rn_uop_t": """// rtl/inc/core_defs.svh (2W Rename -> 3x8 IQ / 32-ROB)
typedef struct packed {
  logic        valid;
  logic [1:0]  iq_sel;
  logic [2:0]  fu_cat;  logic [3:0] sub_op, amo_op;
  logic        rs1_en, rs1_rdy, rs2_en, rs2_rdy, rd_en;
  logic [5:0]  ps1, ps2, pd, old_pd;
  logic [4:0]  arch_rd, rob_idx;
  logic [2:0]  lq_idx, sq_idx;
  logic [3:0]  br_dep_mask; // 4-Slot Branch Chkpt
  logic        alloc_chkpt; logic [1:0] chkpt_id;
  logic [31:0] imm;
  logic        is_store, is_load, is_branch, is_serial;
} rn_uop_t;""",
    "cdb_wb_t": """// rtl/inc/core_defs.svh (3-CDB: ALU0/BRU, ALU1/MDU/CSR, MEM)
typedef struct packed {
  logic        valid;
  logic [4:0]  rob_idx;
  logic        rd_en;
  logic [5:0]  pd;
  logic [31:0] data;
  logic        exc_valid;
  logic [3:0]  exc_code;
  logic [31:0] exc_tval;
} cdb_wb_t;""",
    "br_redir_t": """// rtl/inc/core_defs.svh (1-Cycle EX0 BRU Broadcast)
typedef struct packed {
  logic        valid, mispred;
  logic [1:0]  chkpt_id;
  logic [3:0]  chkpt_mask;  // One-hot kill mask
  logic [4:0]  rob_idx;
  logic [3:0]  ftq_idx;     logic [1:0] ftq_offset;
  logic        is_rvc, actual_taken;
  logic [2:0]  cfi_type;
  logic [31:0] target_pc;
} br_redir_t;""",
    "trap_flush_t": """// rtl/inc/core_defs.svh (ROB-Head Global Flush / Sync)
typedef struct packed {
  logic        flush_valid;
  logic [31:0] flush_pc;
  logic        sfence_valid;
  logic [1:0]  sfence_scope; // ALL/ASID/VA/VA+ASID
  logic [8:0]  sfence_asid;
  logic [31:0] sfence_vaddr;
  logic        fencei_valid;
} trap_flush_t;""",
    "csr_live_t": """// rtl/inc/core_defs.svh (Live Priv v1.12 CSR Broadcast)
typedef struct packed {
  logic [1:0]  priv, mpp;
  logic [31:0] satp;         // MODE[31]|ASID[30:22]|PPN[21:0]
  logic        mprv, sum, mxr, tvm, tw, tsr;
  logic        irq_pending, irq_to_s;
  logic [3:0]  irq_cause;
} csr_live_t;""",
    "mem_issue_t": """// rtl/inc/core_mem_defs.svh (Slot 2 AGU -> MemBlock M1)
typedef struct packed {
  logic        valid, is_store, is_load, is_serial;
  logic [3:0]  lsu_op, amo_op;
  logic [31:0] base_val, store_val, imm;
  logic [4:0]  rob_idx;
  logic [5:0]  pd; logic rd_en;
  logic [2:0]  lq_idx, sq_idx;
  logic [3:0]  br_dep_mask;
} mem_issue_t;""",
    "mem_alloc_t": """// rtl/inc/core_mem_defs.svh (2W Rename -> 8-LQ/8-SQ Alloc)
typedef struct packed {
  logic       valid, is_load, is_store;
  logic [4:0] rob_idx;
  logic [3:0] br_dep_mask;
} mem_alloc_t;""",
    "ptw_req_t": """// rtl/inc/core_mem_defs.svh (iTLB/dTLB -> Shared Sv32 PTW)
typedef struct packed {
  logic        valid, is_data;
  logic [31:0] vaddr;
  logic [21:0] root_ppn;
} ptw_req_t;""",
    "ptw_rsp_t": """// rtl/inc/core_mem_defs.svh (Coherent Sv32 PTW -> TLB)
typedef struct packed {
  logic        valid, is_data, is_superpage;
  logic [19:0] vpn, ppn;
  logic [7:0]  pte_flags;   // {D,A,G,U,X,W,R,V}
  logic        fault, access_fault;
} ptw_rsp_t;""",
    "mem_burst_req_t": """// rtl/inc/core_mem_defs.svh (64b 4-Beat Cache Burst Bus)
typedef struct packed {
  logic        valid, we, burst;
  logic [31:0] addr;
  logic [63:0] wdata;
  logic [7:0]  wstrb;
  logic        wlast;
} mem_burst_req_t;""",
    "mem_burst_rsp_t": """// rtl/inc/core_mem_defs.svh (64b Burst Response)
typedef struct packed {
  logic        valid, rlast, err;
  logic [63:0] rdata;
} mem_burst_rsp_t;""",
    "mmio_req_t": """// rtl/inc/core_mem_defs.svh (32b Uncached Peripheral MMIO)
typedef struct packed {
  logic        valid, we;
  logic [31:0] addr, wdata;
  logic [3:0]  wstrb;
} mmio_req_t;""",
    "mmio_rsp_t": """// rtl/inc/core_mem_defs.svh (32b MMIO Response)
typedef struct packed {
  logic        valid, err;
  logic [31:0] rdata;
} mmio_rsp_t;""",
    "rvfi_pkt_t": """// rtl/inc/core_defs.svh (2-Slot RVFI Retire Observation)
typedef struct packed {
  logic        valid, trap, intr;
  logic [63:0] order;
  logic [31:0] insn, pc_rdata, pc_wdata;
  logic [1:0]  mode;
  logic [4:0]  rs1_addr, rs2_addr, rd_addr;
  logic [31:0] rs1_rdata, rs2_rdata, rd_wdata;
  logic [31:0] mem_addr, mem_rdata, mem_wdata;
  logic [3:0]  mem_rmask, mem_wmask;
} rvfi_pkt_t;""",
}


# ===========================================================================
# Spacious Zero-CDN Interactive HTML Hardware Schematic Explorer
# (Full-height schematic viewport — NO bulky bottom card strip!)
# ===========================================================================
def build_interactive_html(svg_l0: str, svg_l1: str, svg_l2a: str, svg_l2b: str) -> str:
    mod_json = json.dumps(MODULE_DB, ensure_ascii=False)
    struct_json = json.dumps(STRUCT_SNIPPETS, ensure_ascii=False)

    return f"""<!DOCTYPE html>
<html lang="en" data-theme="light">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>CoreKernel-O2 · Interactive Hardware Microarchitecture Explorer</title>
<style>
  :root {{
    --bg-app: #f1f5f9;
    --bg-panel: #ffffff;
    --bg-sub: #f8fafc;
    --bg-canvas: #ffffff;
    --border: #e2e8f0;
    --border-strong: #cbd5e1;
    --text: #0f172a;
    --text-sub: #475569;
    --text-muted: #64748b;
    --accent: #2563eb;
    --accent-soft: #eff6ff;
    --code-bg: #0f172a;
    --code-fg: #e2e8f0;
    --shadow: 0 4px 18px rgba(15, 23, 42, 0.08);
    --dot-color: #e2e8f0;
  }}
  html[data-theme="dark"] {{
    --bg-app: #070c17;
    --bg-panel: #0f172a;
    --bg-sub: #162033;
    --bg-canvas: #0b1120;
    --border: #1e293b;
    --border-strong: #334155;
    --text: #f8fafc;
    --text-sub: #cbd5e1;
    --text-muted: #94a3b8;
    --accent: #38bdf8;
    --accent-soft: #0c233a;
    --code-bg: #050a14;
    --code-fg: #e2e8f0;
    --shadow: 0 6px 24px rgba(0, 0, 0, 0.45);
    --dot-color: #1e293b;
  }}

  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
  body {{
    font-family: 'Inter', 'Segoe UI', 'Noto Sans SC', system-ui, -apple-system, sans-serif;
    background: var(--bg-app);
    color: var(--text);
    height: 100vh;
    overflow: hidden;
    display: flex;
    flex-direction: column;
  }}

  /* ---- Top Toolbar ---- */
  .topbar {{
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 7px 14px;
    background: var(--bg-panel);
    border-bottom: 1px solid var(--border);
    z-index: 30;
    flex-wrap: wrap;
  }}
  .brand {{
    display: flex;
    align-items: center;
    gap: 9px;
    padding-right: 12px;
    border-right: 1px solid var(--border);
  }}
  .brand-logo {{
    width: 28px;
    height: 28px;
    border-radius: 7px;
    background: linear-gradient(135deg, #2563eb, #7c3aed);
    color: #fff;
    font-weight: 800;
    font-size: 12.5px;
    display: grid;
    place-items: center;
  }}
  .brand-title {{ font-size: 13.5px; font-weight: 800; letter-spacing: -0.2px; }}
  .brand-sub {{ font-size: 10px; color: var(--text-muted); font-family: 'JetBrains Mono', monospace; }}

  .level-tabs {{
    display: flex;
    align-items: center;
    gap: 3px;
    background: var(--bg-sub);
    padding: 3px;
    border-radius: 8px;
    border: 1px solid var(--border);
  }}
  .lvl-btn {{
    border: none;
    background: transparent;
    color: var(--text-sub);
    font-size: 11.2px;
    font-weight: 700;
    padding: 5px 10px;
    border-radius: 6px;
    cursor: pointer;
    transition: all 0.14s ease;
    white-space: nowrap;
  }}
  .lvl-btn:hover {{ background: var(--accent-soft); color: var(--accent); }}
  .lvl-btn.active {{ background: var(--accent); color: #fff; }}
  html[data-theme="dark"] .lvl-btn.active {{ color: #0b1120; }}

  .filter-bar {{
    display: flex;
    align-items: center;
    gap: 5px;
    margin-left: auto;
    flex-wrap: wrap;
  }}
  .chip {{
    border: 1px solid var(--border-strong);
    background: var(--bg-panel);
    color: var(--text-sub);
    font-size: 10.8px;
    font-weight: 600;
    padding: 4px 8.5px;
    border-radius: 99px;
    cursor: pointer;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    transition: all 0.14s;
  }}
  .chip .dot {{ width: 7px; height: 7px; border-radius: 50%; }}
  .chip:hover {{ border-color: var(--accent); color: var(--text); }}
  .chip.active {{ background: var(--accent-soft); border-color: var(--accent); color: var(--accent); font-weight: 700; }}

  .tool-btns {{
    display: flex;
    align-items: center;
    gap: 4px;
    padding-left: 8px;
    border-left: 1px solid var(--border);
  }}
  .tbtn {{
    border: 1px solid var(--border-strong);
    background: var(--bg-panel);
    color: var(--text);
    font-size: 11px;
    font-weight: 600;
    padding: 4.5px 8.5px;
    border-radius: 6px;
    cursor: pointer;
    transition: all 0.14s;
  }}
  .tbtn:hover {{ border-color: var(--accent); color: var(--accent); }}

  /* ---- Spacious 3-Pane Schematic Workspace (Full Height!) ---- */
  .workspace {{
    flex: 1;
    display: flex;
    min-height: 0;
    position: relative;
  }}

  .sidebar {{
    width: 236px;
    background: var(--bg-panel);
    border-right: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    transition: width 0.2s ease;
    overflow: hidden;
    flex-shrink: 0;
  }}
  .sidebar.collapsed {{ width: 0; border-right: none; }}
  .side-hdr {{
    padding: 9px 10px 8px;
    border-bottom: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    gap: 6px;
  }}
  .side-title-row {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    font-size: 10.5px;
    font-weight: 800;
    letter-spacing: 0.5px;
    text-transform: uppercase;
    color: var(--text-muted);
  }}
  .search-box {{
    width: 100%;
    padding: 5.5px 8px;
    border-radius: 6px;
    border: 1px solid var(--border-strong);
    background: var(--bg-sub);
    color: var(--text);
    font-size: 11.2px;
    outline: none;
  }}
  .search-box:focus {{ border-color: var(--accent); }}
  .tree-scroll {{ flex: 1; overflow-y: auto; padding: 6px 5px 16px; }}
  .tree-group {{ margin-bottom: 2px; }}
  .tree-item {{
    display: flex;
    align-items: center;
    gap: 5px;
    padding: 4.5px 7px;
    border-radius: 5px;
    cursor: pointer;
    font-size: 11.5px;
    color: var(--text-sub);
    user-select: none;
  }}
  .tree-item:hover {{ background: var(--bg-sub); color: var(--text); }}
  .tree-item.selected {{ background: var(--accent-soft); color: var(--accent); font-weight: 700; }}
  .tree-label {{ flex: 1; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }}
  .tree-caret {{ width: 12px; text-align: center; font-size: 9.5px; color: var(--text-muted); transition: transform 0.15s; flex-shrink: 0; }}
  .tree-group.closed > .tree-children {{ display: none; }}
  .tree-group.closed > .tree-item .tree-caret {{ transform: rotate(-90deg); }}
  .tree-children {{ padding-left: 11px; border-left: 1px dashed var(--border-strong); margin-left: 11px; }}
  .tree-badge {{
    margin-left: auto;
    font-size: 9px;
    font-family: 'JetBrains Mono', monospace;
    font-weight: 700;
    padding: 1px 5px;
    border-radius: 4px;
    background: var(--bg-sub);
    color: var(--text-muted);
    border: 1px solid var(--border);
    white-space: nowrap;
    flex-shrink: 0;
  }}

  /* Center Interactive Schematic Stage */
  .center-col {{
    flex: 1;
    display: flex;
    flex-direction: column;
    min-width: 0;
    position: relative;
  }}
  .breadcrumb-bar {{
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 6px 14px;
    background: var(--bg-sub);
    border-bottom: 1px solid var(--border);
    font-size: 11.4px;
    color: var(--text-sub);
  }}
  .crumb {{ cursor: pointer; font-weight: 600; color: var(--accent); }}
  .crumb:hover {{ text-decoration: underline; }}
  .crumb-cur {{ font-weight: 700; color: var(--text); }}
  .hint-pill {{ margin-left: auto; font-size: 10.6px; color: var(--text-muted); }}

  .viewport {{
    flex: 1;
    position: relative;
    overflow: hidden;
    background-color: var(--bg-canvas);
    background-image: radial-gradient(var(--dot-color) 1px, transparent 1px);
    background-size: 22px 22px;
    cursor: grab;
  }}
  .viewport.dragging {{ cursor: grabbing; }}
  .svg-stage {{
    position: absolute;
    top: 0;
    left: 0;
    transform-origin: 0 0;
    will-change: transform;
  }}
  .view-pane {{ display: none; }}
  .view-pane.active {{ display: block; }}

  .zoom-hud {{
    position: absolute;
    bottom: 14px;
    right: 14px;
    display: flex;
    align-items: center;
    gap: 3px;
    background: var(--bg-panel);
    border: 1px solid var(--border-strong);
    border-radius: 8px;
    padding: 4px;
    box-shadow: var(--shadow);
    z-index: 20;
  }}
  .zbtn {{
    border: none;
    background: transparent;
    color: var(--text);
    font-size: 12px;
    font-weight: 700;
    padding: 4px 8.5px;
    border-radius: 5px;
    cursor: pointer;
  }}
  .zbtn:hover {{ background: var(--accent-soft); color: var(--accent); }}
  .zoom-pct {{ font-family: 'JetBrains Mono', monospace; font-size: 11px; color: var(--text-muted); min-width: 42px; text-align: center; }}

  .wire-tooltip {{
    position: absolute;
    pointer-events: none;
    background: #0f172a;
    color: #f8fafc;
    border: 1px solid #38bdf8;
    border-radius: 7px;
    padding: 6px 10px;
    font-size: 11px;
    box-shadow: 0 6px 20px rgba(0,0,0,0.35);
    z-index: 40;
    display: none;
    max-width: 320px;
  }}
  .wire-tooltip .wt-struct {{
    font-family: 'JetBrains Mono', monospace;
    color: #38bdf8;
    font-weight: 700;
    font-size: 10.5px;
    margin-top: 2px;
  }}

  /* Right Inspector Panel (Holds ALL deep prose, specs, metrics & .svh structs) */
  .inspector {{
    width: 332px;
    background: var(--bg-panel);
    border-left: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    overflow: hidden;
    flex-shrink: 0;
    transition: width 0.2s ease;
  }}
  .inspector.collapsed {{ width: 0; border-left: none; }}
  .insp-hdr {{
    padding: 11px 14px;
    border-bottom: 1px solid var(--border);
  }}
  .insp-domain {{
    display: inline-block;
    font-size: 9.8px;
    font-weight: 800;
    text-transform: uppercase;
    letter-spacing: 0.5px;
    padding: 2px 7px;
    border-radius: 4px;
    background: var(--accent-soft);
    color: var(--accent);
    margin-bottom: 4px;
  }}
  .insp-name {{ font-size: 14.8px; font-weight: 800; line-height: 1.25; }}
  .insp-body {{
    flex: 1;
    overflow-y: auto;
    padding: 12px 14px 20px;
    display: flex;
    flex-direction: column;
    gap: 13px;
  }}
  .insp-summary {{ font-size: 12px; line-height: 1.5; color: var(--text-sub); }}
  .insp-drill-btn {{
    border: none;
    background: linear-gradient(135deg, #2563eb, #4f46e5);
    color: #fff;
    font-size: 12px;
    font-weight: 700;
    padding: 8px 12px;
    border-radius: 7px;
    cursor: pointer;
    text-align: center;
  }}
  .insp-drill-btn:hover {{ opacity: 0.92; }}
  .insp-sec-title {{
    font-size: 10.2px;
    font-weight: 800;
    text-transform: uppercase;
    letter-spacing: 0.5px;
    color: var(--text-muted);
    margin-bottom: 5px;
  }}
  .rtl-list {{ display: flex; flex-wrap: wrap; gap: 4.5px; }}
  .rtl-pill {{
    font-family: 'JetBrains Mono', monospace;
    font-size: 10.2px;
    padding: 2.5px 6.5px;
    border-radius: 5px;
    background: var(--bg-sub);
    border: 1px solid var(--border-strong);
    color: var(--text);
  }}
  .spec-tbl {{ width: 100%; border-collapse: collapse; font-size: 11.2px; }}
  .spec-tbl td {{ padding: 4.5px 4px; border-bottom: 1px solid var(--border); vertical-align: top; }}
  .spec-tbl td:first-child {{ width: 96px; font-weight: 700; color: var(--text-muted); font-size: 10.5px; }}
  .metric-list {{ list-style: none; display: flex; flex-direction: column; gap: 4.5px; }}
  .metric-list li {{
    font-size: 11px;
    padding: 5.5px 8px;
    border-radius: 6px;
    background: rgba(16, 185, 129, 0.10);
    border-left: 3px solid #10b981;
    color: var(--text);
  }}
  .struct-tabs {{ display: flex; flex-wrap: wrap; gap: 4px; margin-bottom: 6px; }}
  .st-tab {{
    border: 1px solid var(--border-strong);
    background: var(--bg-sub);
    color: var(--text-sub);
    font-family: 'JetBrains Mono', monospace;
    font-size: 9.8px;
    font-weight: 700;
    padding: 2.5px 6.5px;
    border-radius: 5px;
    cursor: pointer;
  }}
  .st-tab.active {{ background: var(--accent); color: #fff; border-color: var(--accent); }}
  html[data-theme="dark"] .st-tab.active {{ color: #0b1120; }}
  pre.sv-code {{
    background: var(--code-bg);
    color: var(--code-fg);
    font-family: 'JetBrains Mono', 'Fira Code', monospace;
    font-size: 9.9px;
    line-height: 1.44;
    padding: 9px 10px;
    border-radius: 7px;
    overflow-x: auto;
    border: 1px solid #1e293b;
  }}

  /* ---- SVG Typography & Interactive Highlighting ---- */
  svg .canvas-bg  {{ fill: var(--bg-canvas); }}
  svg .hdr-title  {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 18px; font-weight: 800; fill: #0f172a; }}
  svg .hdr-sub    {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 11px; font-weight: 500; fill: #475569; }}
  svg .st-hdr     {{ font-family: 'JetBrains Mono', monospace; font-size: 10.5px; font-weight: 700; }}
  svg .reg-title  {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 11.2px; font-weight: 800; }}
  svg .tier-title {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 9.8px; font-weight: 800; }}
  svg .hero-num   {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 10.2px; font-weight: 800; }}
  svg .pill-txt   {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 9.4px; font-weight: 700; }}
  svg .u-title    {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 11.5px; font-weight: 700; }}
  svg .u-sub      {{ font-family: 'JetBrains Mono', monospace; font-size: 9.2px; font-weight: 600; fill: #475569; }}
  svg .mux-txt    {{ font-family: 'JetBrains Mono', monospace; font-size: 8.8px; font-weight: 800; }}
  svg .regbar-txt {{ font-family: 'JetBrains Mono', monospace; font-size: 8.8px; font-weight: 700; }}
  svg .wire-lbl   {{ font-family: 'JetBrains Mono', monospace; font-size: 8.9px; font-weight: 700; }}
  svg .leg-txt    {{ font-family: 'Inter', 'Segoe UI', system-ui, sans-serif; font-size: 10px; font-weight: 600; fill: #334155; }}

  /* Dark mode SVG tokens */
  html[data-theme="dark"] svg .hdr-bar   {{ fill: #0f172a; stroke: #1e293b; }}
  html[data-theme="dark"] svg .hdr-title {{ fill: #f8fafc; }}
  html[data-theme="dark"] svg .hdr-sub   {{ fill: #94a3b8; }}
  html[data-theme="dark"] svg .reg-bg    {{ fill-opacity: 0.14; }}
  html[data-theme="dark"] svg .tier-bg   {{ fill-opacity: 0.12; }}
  html[data-theme="dark"] svg .reg-tab   {{ fill: #0f172a; }}
  html[data-theme="dark"] svg .reg-title {{ fill: #e2e8f0; }}
  html[data-theme="dark"] svg .tier-title {{ fill: #e2e8f0; }}
  html[data-theme="dark"] svg .node-bg   {{ fill: #131f34; }}
  html[data-theme="dark"] svg .quiet-node .node-bg {{ fill: #0f172a; stroke: #334155; }}
  html[data-theme="dark"] svg .q-pill    {{ fill: #0f172a; }}
  html[data-theme="dark"] svg .u-title   {{ fill: #f1f5f9; }}
  html[data-theme="dark"] svg .u-sub     {{ fill: #94a3b8; }}
  html[data-theme="dark"] svg .mux-txt   {{ fill: #f8fafc; }}
  html[data-theme="dark"] svg .regbar-txt{{ fill: #f8fafc; }}
  html[data-theme="dark"] svg .wlbl-bg   {{ fill: #0f172a; }}
  html[data-theme="dark"] svg .leg-txt   {{ fill: #cbd5e1; }}

  .arch-node, .drill-pill, .arch-container.clickable {{ cursor: pointer; }}
  .arch-node {{ transition: filter 0.14s ease, opacity 0.16s ease; }}
  .arch-node:hover .node-bg {{ stroke-width: 2.5; filter: drop-shadow(0 0 6px rgba(37, 99, 235, 0.35)); }}
  .arch-node.selected .node-bg {{ stroke: #2563eb !important; stroke-width: 3.0 !important; filter: drop-shadow(0 0 9px rgba(37, 99, 235, 0.50)); }}
  html[data-theme="dark"] .arch-node.selected .node-bg {{ stroke: #38bdf8 !important; }}
  .drill-pill:hover {{ filter: brightness(1.12); }}

  .arch-wire {{ cursor: pointer; transition: opacity 0.16s ease; }}
  .arch-wire:hover .wire-path, .arch-wire.highlighted .wire-path {{
    stroke-width: 3.6 !important;
    filter: drop-shadow(0 0 4px rgba(37, 99, 235, 0.55));
    stroke-dasharray: 8, 4;
    animation: flowDash 0.75s linear infinite;
  }}
  @keyframes flowDash {{
    from {{ stroke-dashoffset: 24; }}
    to   {{ stroke-dashoffset: 0; }}
  }}
  .dimmed {{ opacity: 0.14 !important; }}
  .sram-pulse .node-bg {{
    stroke: #ea580c !important;
    stroke-width: 3.4 !important;
    filter: drop-shadow(0 0 11px rgba(234, 88, 12, 0.72));
  }}
</style>
</head>
<body>

<header class="topbar">
  <div class="brand">
    <div class="brand-logo">O2</div>
    <div>
      <div class="brand-title">CoreKernel-O2 Microarchitecture</div>
      <div class="brand-sub">RV32IMAC_Sv32 · SKY130A 12T HS · 156.9 MHz TT Post-GRT</div>
    </div>
  </div>

  <div class="level-tabs" role="tablist">
    <button class="lvl-btn" data-view="l0">L0 · SoC Top</button>
    <button class="lvl-btn active" data-view="l1">L1 · 2W OoO Core</button>
    <button class="lvl-btn" data-view="l2a">L2A · Frontend &amp; BPU</button>
    <button class="lvl-btn" data-view="l2b">L2B · Backend &amp; MemBlock</button>
  </div>

  <div class="filter-bar">
    <button class="chip active" data-filter="all">All Layers</button>
    <button class="chip" data-filter="fetch"><span class="dot" style="background:#0284c7"></span>Fetch</button>
    <button class="chip" data-filter="bypass"><span class="dot" style="background:#059669"></span>CDB / Bypass</button>
    <button class="chip" data-filter="redirect"><span class="dot" style="background:#dc2626"></span>Redirect</button>
    <button class="chip" data-filter="memory"><span class="dot" style="background:#7c3aed"></span>Mem / PTW</button>
    <button class="chip" data-filter="sram"><span class="dot" style="background:#ea580c"></span>Macros (8+1)</button>
  </div>

  <div class="tool-btns">
    <button class="tbtn" id="btn-toggle-tree">&#9776; Tree</button>
    <button class="tbtn" id="btn-export-svg">&#8681; SVG</button>
    <button class="tbtn" id="btn-theme">&#9681; Dark</button>
    <button class="tbtn" id="btn-toggle-insp">Inspector</button>
  </div>
</header>

<div class="workspace">
  <aside class="sidebar" id="sidebar">
    <div class="side-hdr">
      <div class="side-title-row">
        <span>Hierarchy Navigator</span>
        <span style="font-family:monospace;font-size:10px">RTL Tree</span>
      </div>
      <input class="search-box" id="tree-search" type="text" placeholder="Filter modules, structs, RTL..." />
    </div>
    <div class="tree-scroll" id="tree-container"></div>
  </aside>

  <main class="center-col">
    <div class="breadcrumb-bar">
      <span id="breadcrumbs"></span>
      <span class="hint-pill">Click unit to inspect · Double-click / &#8853; to expand · Scroll zoom · Drag pan · Keys 1–4 / F</span>
    </div>

    <div class="viewport" id="viewport">
      <div class="svg-stage" id="svg-stage">
        <div class="view-pane" id="pane-l0">{svg_l0}</div>
        <div class="view-pane active" id="pane-l1">{svg_l1}</div>
        <div class="view-pane" id="pane-l2a">{svg_l2a}</div>
        <div class="view-pane" id="pane-l2b">{svg_l2b}</div>
      </div>

      <div class="wire-tooltip" id="wire-tooltip"></div>

      <div class="zoom-hud">
        <button class="zbtn" id="z-out">&minus;</button>
        <span class="zoom-pct" id="z-pct">100%</span>
        <button class="zbtn" id="z-in">+</button>
        <button class="zbtn" id="z-fit">Fit</button>
      </div>
    </div>
  </main>

  <aside class="inspector" id="inspector">
    <div class="insp-hdr">
      <div class="insp-domain" id="insp-domain">Processor Core</div>
      <div class="insp-name" id="insp-name">core_cpu_asic_top</div>
    </div>
    <div class="insp-body" id="insp-body"></div>
  </aside>
</div>

<script>
(function() {{
  const MODULES = {mod_json};
  const STRUCTS = {struct_json};

  const TREE_DEF = [
    {{
      id: "soc_top", label: "core_soc_top", badge: "L0", view: "l0",
      children: [
        {{
          id: "cpu_top", label: "core_cpu_asic_top", badge: "L1", view: "l1",
          children: [
            {{
              id: "block_a", label: "Block A · BPU & FTQ", badge: "L2A", view: "l2a",
              children: [
                {{ id: "bpu_s1", label: "B0 (s1) · 16-uBTB", badge: "0c", view: "l2a" }},
                {{ id: "bpu_s2", label: "B1 (s2) · FTB+TAGE-L", badge: "1c", view: "l2a" }},
                {{ id: "bpu_s3", label: "B2 (s3) · SC+ITTAGE", badge: "2c", view: "l2a" }},
                {{ id: "bpu_fh", label: "Folded Hist (104b)", badge: "O(1)", view: "l2a" }},
                {{ id: "sram_tage", label: "4×1KB SRAM (TAGE)", badge: "SRAM", view: "l2a" }},
                {{ id: "ftq", label: "16-Entry FTQ", badge: "16", view: "l2a" }},
              ]
            }},
            {{
              id: "block_b", label: "Block B · IFU & I$", badge: "L2A", view: "l2a",
              children: [
                {{ id: "icache", label: "4KB 2-Way VIPT I$", badge: "2×2K", view: "l2a" }},
                {{ id: "sram_icache", label: "2×2KB SRAM (I$)", badge: "SRAM", view: "l2a" }},
                {{ id: "ifu", label: "F2 RVC Aligner/IFU", badge: "2W", view: "l2a" }},
                {{ id: "ibuf", label: "8-Entry IBuffer", badge: "8", view: "l2a" }},
              ]
            }},
            {{
              id: "block_c", label: "Block C · Backend", badge: "L2B", view: "l2b",
              children: [
                {{ id: "decode", label: "2W RVC/RV32 Decode", badge: "D", view: "l2b" }},
                {{ id: "rename", label: "2W Rename + 4-Chkpt", badge: "RN", view: "l2b" }},
                {{ id: "iq_alu0", label: "IQ_ALU0 (Slot 0)", badge: "8", view: "l2b" }},
                {{ id: "iq_alu1", label: "IQ_ALU1 (Slot 1)", badge: "8", view: "l2b" }},
                {{ id: "iq_mem", label: "IQ_MEM (Slot 2)", badge: "8", view: "l2b" }},
                {{ id: "prf", label: "64×32b 6R3W PRF", badge: "RF", view: "l2b" }},
                {{ id: "ex_alu0_bru", label: "EX0 · ALU0 + BRU", badge: "CDB0", view: "l2b" }},
                {{ id: "ex_alu1_mdu", label: "EX1 · ALU1+MDU+CSR", badge: "CDB1", view: "l2b" }},
                {{ id: "rob", label: "32-Entry ROB", badge: "2W", view: "l2b" }},
                {{ id: "csr_unit", label: "Priv v1.12 CSR/Trap", badge: "M/S/U", view: "l2b" }},
              ]
            }},
            {{
              id: "block_d", label: "Block D · MemBlock", badge: "L2B", view: "l2b",
              children: [
                {{ id: "lq_unit", label: "8-Entry Load Queue", badge: "LQ", view: "l2b" }},
                {{ id: "sq_unit", label: "8-Entry SQ + STLF", badge: "SQ", view: "l2b" }},
                {{ id: "tlb_unit", label: "8-iTLB & 16-dTLB", badge: "0c", view: "l2b" }},
                {{ id: "ptw_unit", label: "Coherent Sv32 PTW", badge: "PTW", view: "l2b" }},
                {{ id: "dcache", label: "4KB VIPT WB D$", badge: "MSHR", view: "l2b" }},
                {{ id: "sram_dcache", label: "2×2KB SRAM (D$)", badge: "SRAM", view: "l2b" }},
              ]
            }},
            {{ id: "macro_logo", label: "NE met5 Logo (DRC=0)", badge: "LOGO", view: "l0" }},
          ]
        }},
        {{
          id: "bus_xbar", label: "Block E · Uncore", badge: "L0", view: "l0",
          children: [
            {{ id: "ext_ram", label: "Main RAM (64b)", badge: "128M", view: "l0" }},
            {{ id: "bootrom", label: "Dual-Port BootROM", badge: "ROM", view: "l0" }},
            {{ id: "clint", label: "CLINT (mtime/IPI)", badge: "TMR", view: "l0" }},
            {{ id: "plic", label: "SiFive PLIC (16)", badge: "IRQ", view: "l0" }},
            {{ id: "uart0", label: "NS16550A UART0", badge: "TTY", view: "l0" }},
            {{ id: "syscon", label: "SysCon Finisher", badge: "EXIT", view: "l0" }},
            {{ id: "rvfi_obs", label: "2-Slot RVFI & Perf", badge: "DIFF", view: "l0" }},
          ]
        }}
      ]
    }}
  ];

  const VIEW_META = {{
    l0:  {{ title: "Level 0 · SoC Top", crumbs: [["l0", "SoC Top (L0)"]], defaultMod: "soc_top" }},
    l1:  {{ title: "Level 1 · 2-Wide OoO Core", crumbs: [["l0", "SoC Top (L0)"], ["l1", "2-Wide OoO Core (L1)"]], defaultMod: "cpu_top" }},
    l2a: {{ title: "Level 2A · Frontend & BPU", crumbs: [["l0", "SoC Top (L0)"], ["l1", "2-Wide OoO Core (L1)"], ["l2a", "Frontend & BPU (L2A)"]], defaultMod: "block_a" }},
    l2b: {{ title: "Level 2B · Backend & MemBlock", crumbs: [["l0", "SoC Top (L0)"], ["l1", "2-Wide OoO Core (L1)"], ["l2b", "Backend & MemBlock (L2B)"]], defaultMod: "block_c" }},
  }};

  let activeView = "l1";
  let activeFilter = "all";
  let selectedMod = "cpu_top";
  let scale = 1.0, tx = 0, ty = 0;
  let dragging = false, startX = 0, startY = 0;

  const viewport = document.getElementById("viewport");
  const stage = document.getElementById("svg-stage");
  const zoomPct = document.getElementById("z-pct");
  const wireTip = document.getElementById("wire-tooltip");

  function resolveModule(id) {{
    let m = MODULES[id];
    if (m && m.alias) m = MODULES[m.alias];
    return m || MODULES["cpu_top"];
  }}

  function applyTransform() {{
    stage.style.transform = `translate(${{tx.toFixed(1)}}px, ${{ty.toFixed(1)}}px) scale(${{scale.toFixed(4)}})`;
    zoomPct.textContent = `${{Math.round(scale * 100)}}%`;
  }}

  function fitView() {{
    const svg = document.querySelector(`#pane-${{activeView}} svg`);
    if (!svg) return;
    const vb = svg.viewBox.baseVal;
    const vw = viewport.clientWidth || 1000;
    const vh = viewport.clientHeight || 720;
    const pad = 18;
    scale = Math.min((vw - pad * 2) / vb.width, (vh - pad * 2) / vb.height, 1.35);
    scale = Math.max(scale, 0.25);
    tx = (vw - vb.width * scale) / 2;
    ty = (vh - vb.height * scale) / 2;
    applyTransform();
  }}

  function switchView(viewId, focusModId) {{
    if (!VIEW_META[viewId]) return;
    activeView = viewId;
    document.querySelectorAll(".view-pane").forEach(p => p.classList.toggle("active", p.id === `pane-${{viewId}}`));
    document.querySelectorAll(".lvl-btn").forEach(b => b.classList.toggle("active", b.dataset.view === viewId));
    renderBreadcrumbs();
    applyLayerFilter(activeFilter);
    selectModule(focusModId || VIEW_META[viewId].defaultMod, false);
    requestAnimationFrame(fitView);
  }}

  function renderBreadcrumbs() {{
    const bc = document.getElementById("breadcrumbs");
    const crumbs = VIEW_META[activeView].crumbs;
    bc.innerHTML = crumbs.map(([vid, lbl], i) => {{
      if (i === crumbs.length - 1) return `<span class="crumb-cur">${{lbl}}</span>`;
      return `<span class="crumb" data-jump="${{vid}}">${{lbl}}</span> <span style="opacity:.5">&#9656;</span> `;
    }}).join("");
    bc.querySelectorAll(".crumb").forEach(el => {{
      el.addEventListener("click", () => switchView(el.dataset.jump));
    }});
  }}

  function selectModule(modId, scrollTree = true) {{
    selectedMod = modId;
    const mod = resolveModule(modId);

    document.querySelectorAll(".arch-node.selected").forEach(n => n.classList.remove("selected"));
    const pane = document.getElementById(`pane-${{activeView}}`);
    if (pane) {{
      pane.querySelectorAll(`[data-module-id="${{modId}}"]`).forEach(el => {{
        if (el.classList.contains("arch-node")) el.classList.add("selected");
      }});
    }}

    document.querySelectorAll(".tree-item.selected").forEach(el => el.classList.remove("selected"));
    const treeEl = document.querySelector(`.tree-item[data-tree-id="${{modId}}"]`);
    if (treeEl) {{
      treeEl.classList.add("selected");
      if (scrollTree) treeEl.scrollIntoView({{ block: "nearest" }});
    }}

    document.getElementById("insp-domain").textContent = mod.domain || "Module";
    document.getElementById("insp-name").textContent = mod.name || modId;

    let htmlStr = `<p class="insp-summary">${{mod.summary || ""}}</p>`;
    if (mod.drill && mod.drill !== activeView) {{
      htmlStr += `<button class="insp-drill-btn" id="insp-drill-go">&#8853; Expand into ${{VIEW_META[mod.drill].title}} &rarr;</button>`;
    }}
    if (mod.rtl && mod.rtl.length) {{
      htmlStr += `<div><div class="insp-sec-title">RTL Source Files</div><div class="rtl-list">${{
        mod.rtl.map(f => `<span class="rtl-pill">${{f}}</span>`).join("")
      }}</div></div>`;
    }}
    if (mod.specs && mod.specs.length) {{
      htmlStr += `<div><div class="insp-sec-title">Microarchitecture Specs</div><table class="spec-tbl">${{
        mod.specs.map(([k, v]) => `<tr><td>${{k}}</td><td>${{v}}</td></tr>`).join("")
      }}</table></div>`;
    }}
    if (mod.metrics && mod.metrics.length) {{
      htmlStr += `<div><div class="insp-sec-title">Verified Silicon &amp; Linux 5.0 Metrics</div><ul class="metric-list">${{
        mod.metrics.map(m => `<li>${{m}}</li>`).join("")
      }}</ul></div>`;
    }}
    if (mod.structs && mod.structs.length) {{
      htmlStr += `<div><div class="insp-sec-title">Frozen SystemVerilog Structs (.svh)</div>
        <div class="struct-tabs">${{
          mod.structs.map((st, idx) => `<button class="st-tab${{idx===0?' active':''}}" data-st="${{st}}">${{st}}</button>`).join("")
        }}</div>
        <pre class="sv-code" id="insp-sv-code"></pre>
      </div>`;
    }}

    const body = document.getElementById("insp-body");
    body.innerHTML = htmlStr;

    const drillBtn = document.getElementById("insp-drill-go");
    if (drillBtn && mod.drill) {{
      drillBtn.addEventListener("click", () => switchView(mod.drill, modId));
    }}

    const codeEl = document.getElementById("insp-sv-code");
    if (codeEl && mod.structs && mod.structs.length) {{
      codeEl.textContent = STRUCTS[mod.structs[0]] || "";
      body.querySelectorAll(".st-tab").forEach(tab => {{
        tab.addEventListener("click", () => {{
          body.querySelectorAll(".st-tab").forEach(t => t.classList.remove("active"));
          tab.classList.add("active");
          codeEl.textContent = STRUCTS[tab.dataset.st] || "";
        }});
      }});
    }}
  }}

  function applyLayerFilter(filter) {{
    activeFilter = filter;
    document.querySelectorAll(".chip").forEach(c => c.classList.toggle("active", c.dataset.filter === filter));
    const pane = document.getElementById(`pane-${{activeView}}`);
    if (!pane) return;

    const wires = pane.querySelectorAll(".arch-wire");
    const nodes = pane.querySelectorAll(".arch-node");
    wires.forEach(w => w.classList.remove("dimmed", "highlighted"));
    nodes.forEach(n => n.classList.remove("dimmed", "sram-pulse"));

    if (filter === "all") return;
    if (filter === "sram") {{
      nodes.forEach(n => {{
        if (n.dataset.sram === "1") n.classList.add("sram-pulse");
        else n.classList.add("dimmed");
      }});
      wires.forEach(w => {{
        if (w.dataset.layer === "sram") w.classList.add("highlighted");
        else w.classList.add("dimmed");
      }});
      return;
    }}
    const matchMap = {{
      fetch:    ["fetch", "dataflow"],
      bypass:   ["bypass"],
      redirect: ["redirect", "flush", "train"],
      memory:   ["memory", "bus"],
    }};
    const allowed = matchMap[filter] || [filter];
    wires.forEach(w => {{
      if (allowed.includes(w.dataset.layer)) w.classList.add("highlighted");
      else w.classList.add("dimmed");
    }});
  }}

  function renderTree(filterText = "") {{
    const q = filterText.trim().toLowerCase();
    const container = document.getElementById("tree-container");
    function matches(node) {{
      if (!q) return true;
      const mod = resolveModule(node.id);
      const hay = `${{node.label}} ${{node.id}} ${{(mod.rtl||[]).join(" ")}} ${{(mod.structs||[]).join(" ")}}`.toLowerCase();
      if (hay.includes(q)) return true;
      return (node.children || []).some(matches);
    }}
    function buildNode(node) {{
      if (!matches(node)) return "";
      const hasKids = node.children && node.children.length > 0;
      const kidsHtml = hasKids ? `<div class="tree-children">${{node.children.map(buildNode).join("")}}</div>` : "";
      const caret = hasKids ? `<span class="tree-caret" data-caret="1">&#9662;</span>` : `<span class="tree-caret">&bull;</span>`;
      const sel = node.id === selectedMod ? " selected" : "";
      return `<div class="tree-group">
        <div class="tree-item${{sel}}" data-tree-id="${{node.id}}" data-tree-view="${{node.view}}">
          ${{caret}}
          <span class="tree-label" title="${{node.label}}">${{node.label}}</span>
          <span class="tree-badge">${{node.badge}}</span>
        </div>
        ${{kidsHtml}}
      </div>`;
    }}
    container.innerHTML = TREE_DEF.map(buildNode).join("");
    container.querySelectorAll(".tree-item").forEach(el => {{
      el.addEventListener("click", ev => {{
        if (ev.target && ev.target.dataset.caret === "1") {{
          el.parentElement.classList.toggle("closed");
          return;
        }}
        const targetView = el.dataset.treeView;
        const modId = el.dataset.treeId;
        if (targetView && targetView !== activeView) switchView(targetView, modId);
        else selectModule(modId, false);
      }});
    }});
  }}

  function bindSvgEvents() {{
    document.querySelectorAll(".drill-pill").forEach(pill => {{
      pill.addEventListener("click", ev => {{
        ev.stopPropagation();
        if (pill.dataset.drill) switchView(pill.dataset.drill);
      }});
    }});
    document.querySelectorAll(".arch-node").forEach(node => {{
      node.addEventListener("click", ev => {{
        ev.stopPropagation();
        if (node.dataset.moduleId) selectModule(node.dataset.moduleId);
      }});
      node.addEventListener("dblclick", ev => {{
        ev.stopPropagation();
        if (node.dataset.drill) switchView(node.dataset.drill, node.dataset.moduleId);
      }});
    }});
    document.querySelectorAll(".arch-container.clickable").forEach(cont => {{
      cont.addEventListener("click", ev => {{
        if (ev.target.closest(".arch-node") || ev.target.closest(".drill-pill")) return;
        if (cont.dataset.moduleId) selectModule(cont.dataset.moduleId);
      }});
      cont.addEventListener("dblclick", ev => {{
        if (ev.target.closest(".arch-node")) return;
        if (cont.dataset.drill) switchView(cont.dataset.drill, cont.dataset.moduleId);
      }});
    }});
    document.querySelectorAll(".arch-wire").forEach(wire => {{
      wire.addEventListener("mouseenter", () => {{
        const lbl = wire.dataset.label || wire.dataset.wireId || "Signal Path";
        const st = wire.dataset.struct || "";
        const lyr = wire.dataset.layer || "signal";
        wireTip.innerHTML = `<div><b>${{lbl}}</b> <span style="opacity:.65">[${{lyr}}]</span></div>` +
          (st ? `<div class="wt-struct">struct: ${{st}}</div>` : "");
        wireTip.style.display = "block";
      }});
      wire.addEventListener("mousemove", ev => {{
        const rect = viewport.getBoundingClientRect();
        wireTip.style.left = `${{Math.min(ev.clientX - rect.left + 14, rect.width - 240)}}px`;
        wireTip.style.top = `${{Math.max(ev.clientY - rect.top - 42, 8)}}px`;
      }});
      wire.addEventListener("mouseleave", () => {{ wireTip.style.display = "none"; }});
      wire.addEventListener("click", ev => {{
        ev.stopPropagation();
        const st = (wire.dataset.struct || "").split("/")[0].split("[")[0].trim();
        if (st && STRUCTS[st]) {{
          const codeEl = document.getElementById("insp-sv-code");
          if (codeEl) codeEl.textContent = STRUCTS[st];
        }}
      }});
    }});
  }}

  viewport.addEventListener("wheel", ev => {{
    ev.preventDefault();
    const rect = viewport.getBoundingClientRect();
    const mx = ev.clientX - rect.left;
    const my = ev.clientY - rect.top;
    const factor = ev.deltaY < 0 ? 1.12 : 1 / 1.12;
    const newScale = Math.min(Math.max(scale * factor, 0.22), 3.2);
    tx = mx - (mx - tx) * (newScale / scale);
    ty = my - (my - ty) * (newScale / scale);
    scale = newScale;
    applyTransform();
  }}, {{ passive: false }});

  viewport.addEventListener("mousedown", ev => {{
    if (ev.button !== 0 || ev.target.closest(".zoom-hud")) return;
    dragging = true;
    startX = ev.clientX - tx;
    startY = ev.clientY - ty;
    viewport.classList.add("dragging");
  }});
  window.addEventListener("mousemove", ev => {{
    if (!dragging) return;
    tx = ev.clientX - startX;
    ty = ev.clientY - startY;
    applyTransform();
  }});
  window.addEventListener("mouseup", () => {{ dragging = false; viewport.classList.remove("dragging"); }});

  document.querySelectorAll(".lvl-btn").forEach(b => b.addEventListener("click", () => switchView(b.dataset.view)));
  document.querySelectorAll(".chip").forEach(c => c.addEventListener("click", () => applyLayerFilter(c.dataset.filter)));
  document.getElementById("z-in").addEventListener("click", () => {{ scale = Math.min(scale * 1.2, 3.2); applyTransform(); }});
  document.getElementById("z-out").addEventListener("click", () => {{ scale = Math.max(scale / 1.2, 0.22); applyTransform(); }});
  document.getElementById("z-fit").addEventListener("click", fitView);

  document.getElementById("btn-toggle-tree").addEventListener("click", () => {{
    document.getElementById("sidebar").classList.toggle("collapsed");
    setTimeout(fitView, 220);
  }});
  document.getElementById("btn-toggle-insp").addEventListener("click", () => {{
    document.getElementById("inspector").classList.toggle("collapsed");
    setTimeout(fitView, 220);
  }});
  document.getElementById("btn-theme").addEventListener("click", ev => {{
    const htmlEl = document.documentElement;
    const isDark = htmlEl.getAttribute("data-theme") === "dark";
    htmlEl.setAttribute("data-theme", isDark ? "light" : "dark");
    ev.currentTarget.innerHTML = isDark ? "&#9681; Dark" : "&#9728; Light";
  }});
  document.getElementById("btn-export-svg").addEventListener("click", () => {{
    const svg = document.querySelector(`#pane-${{activeView}} svg`);
    if (!svg) return;
    const clone = svg.cloneNode(true);
    const style = document.createElementNS("http://www.w3.org/2000/svg", "style");
    style.textContent = `.canvas-bg{{fill:#fff;}}.hdr-title{{font-family:sans-serif;font-size:18px;font-weight:800;fill:#0f172a;}}.hdr-sub{{font-family:sans-serif;font-size:11px;fill:#475569;}}.st-hdr{{font-family:monospace;font-size:10.5px;font-weight:700;}}.reg-title{{font-family:sans-serif;font-size:11.2px;font-weight:800;}}.tier-title{{font-family:sans-serif;font-size:9.8px;font-weight:800;}}.hero-num{{font-family:sans-serif;font-size:10.2px;font-weight:800;}}.u-title{{font-family:sans-serif;font-size:11.5px;font-weight:700;}}.u-sub{{font-family:monospace;font-size:9.2px;font-weight:600;fill:#475569;}}.mux-txt,.regbar-txt,.wire-lbl{{font-family:monospace;font-size:8.8px;font-weight:700;}}.leg-txt{{font-family:sans-serif;font-size:10px;font-weight:600;fill:#334155;}}`;
    clone.querySelector("defs").appendChild(style);
    const blob = new Blob(['<?xml version="1.0" encoding="UTF-8"?>\\n' + new XMLSerializer().serializeToString(clone)], {{ type: "image/svg+xml" }});
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = `corekernel_o2_${{activeView}}.svg`;
    a.click();
    URL.revokeObjectURL(a.href);
  }});

  document.getElementById("tree-search").addEventListener("input", ev => renderTree(ev.target.value));
  window.addEventListener("resize", fitView);

  window.addEventListener("keydown", ev => {{
    if (document.activeElement && document.activeElement.tagName === "INPUT") return;
    if (ev.key === "1") switchView("l0");
    else if (ev.key === "2") switchView("l1");
    else if (ev.key === "3") switchView("l2a");
    else if (ev.key === "4") switchView("l2b");
    else if (ev.key === "f" || ev.key === "F") fitView();
  }});

  renderTree();
  bindSvgEvents();
  const hashView = (window.location.hash || "").replace("#", "");
  switchView(VIEW_META[hashView] ? hashView : "l1");
}})();
</script>
</body>
</html>
"""


def main() -> int:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    outputs = [
        ("arch_l0_soc_top.svg", build_l0_soc(standalone=True)),
        ("arch_l1_cpu_pipeline.svg", build_l1_pipeline(standalone=True)),
        ("arch_l2_frontend_bpu.svg", build_l2a_frontend(standalone=True)),
        ("arch_l2_backend_memblock.svg", build_l2b_backend(standalone=True)),
    ]
    for fname, content in outputs:
        p = OUT_DIR / fname
        p.write_text(content, encoding="utf-8")
        ET.parse(p)
        print(f"[SVG] Generated & XML-validated {p.relative_to(REPO_ROOT)} ({p.stat().st_size/1e3:.1f} KB)")

    html_content = build_interactive_html(
        build_l0_soc(standalone=False),
        build_l1_pipeline(standalone=False),
        build_l2a_frontend(standalone=False),
        build_l2b_backend(standalone=False),
    )
    html_path = OUT_DIR / "corekernel_arch_interactive.html"
    html_path.write_text(html_content, encoding="utf-8")
    print(f"[HTML] Generated {html_path.relative_to(REPO_ROOT)} ({html_path.stat().st_size/1e3:.1f} KB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
