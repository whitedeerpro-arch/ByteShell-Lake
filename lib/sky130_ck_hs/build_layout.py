#!/usr/bin/env python3
"""Deterministic SKY130A `unithd` Custom Standard Cell Layout, SPICE, LEF, GDS & DRC/LVS Builder.

Generates the `sky130_ck_hs` high-speed custom CPU standard cell micro-library:
  1. sky130_ck_mux4_4        : 2-stage TG 4:1 MUX + 2x/4x output buffer
  2. sky130_ck_xor2_4        : 2x TG-XNOR + 4x output inverter
  3. sky130_ck_fa_fast       : 28T fast mirror Full Adder (2x carry + 3x COUT + 2x SUM)
  4. sky130_ck_dfxtp_fast    : High-speed TG master-slave DFF (2x clk/fwd + 4x Q)
  5. sky130_ck_mbff2_dfxtp_2 : Shared-clock 2-bit multi-bit DFF (2x Q0/Q1)

All geometry uses SKY130A `unithd` grid (H = 2.72 um = 544 magic units @ 5 nm/unit,
site pitch = 0.46 um = 92 units), real BSIM4 `sky130_fd_pr__nfet_01v8` & `pfet_01v8`
(L = 0.15 um), integrated 1-site well taps (`VPWR`/`VGND` substrate ties), and
zero-Metal2 (`poly` + `locali` + `metal1`) PathFinder negotiated-congestion routing.
"""
from __future__ import annotations

import heapq
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

LIB_DIR = Path(__file__).resolve().parent
REPO = LIB_DIR.parent.parent
WORK = LIB_DIR / "work"
MAG_DIR = LIB_DIR / "mag"
LEF_DIR = LIB_DIR / "lef"
GDS_DIR = LIB_DIR / "gds"
SPICE_DIR = LIB_DIR / "spice"
PEX_DIR = WORK / "pex"

# Magic internal units: magscale 1 2 => 1 unit = 0.005 um = 5 nm
UNIT_UM = 0.005
SITE_W = 92        # 0.460 um
CELL_H = 544       # 2.720 um
GATE_L = 30        # 0.150 um
COL_PITCH = 112    # 0.560 um (half-pitch 56u allows side-by-side m1 vertical wires!)
DIFF_GATE_PITCH = 172  # 0.860 um (different-gate pitch: opens BOTH vertical li1 & m1 chute between polyconts!)

# 6 mathematically pad-safe dual-layer routing rows (exact SKY130A li.3=34u, m1.2=28u, mcon.2=38u):
#   Row 0 (y=90)  : Highway 0 (m1 wire 76..104, >=28u to VGND and >=31u to Row 1 pad!)
#   Row 1 (y=158) : Highway 1 (li1 141..175 + m1 pad 135..181 + viali 141..175)
#   Row 2 (y=232) : polycont row (polycont li1 215..249 + m1 pad 209..255 + viali 215..249)
#   Row 3 (y=306) : Highway 3 (li1 289..323 + m1 pad 283..329 + viali 289..323)
#   Row 4 (y=380) : Highway 4 (li1 363..397 + m1 pad 357..403 + viali 363..397)
#   Row 5 (y=454) : Highway 5 (m1 wire 440..468, >=37u to Row 4 pad and >=28u to VPWR!)
# Notice: ALL 4 via rows (158, 232, 306, 380) are 74u apart -> pad-to-pad=28u, via-to-via=40u, li-to-li=40u!
M1_TRACKS = [90, 158, 232, 306, 380, 454]
VIA_VALID_YS = {158, 232, 306, 380}
M1_VALID_YS = {90, 158, 232, 306, 380, 454}
LI_HORIZ_YS = {158, 232, 306, 380}
LI_VERT_YS = {158, 232, 306, 380}
VIA_Y_POLY = 232

# Exact SKY130A drc(full) clearance constants (5 nm units)
LI_W = 34       # 0.170 um (li.1)
LI_SPC = 34     # 0.170 um (li.3)
LI_AREA = 2300  # 0.0575 um^2 (rule 0.0561 um^2 = 2244 u^2)
M1_W = 28       # 0.140 um (m1.1)
M1_SPC = 28     # 0.140 um (m1.2)
M1_AREA = 3400  # 0.0850 um^2 (rule 0.0830 um^2 = 3320 u^2)
VIA_SZ = 34     # 0.170 um (mcon.1)
VIA_SPC = 38    # 0.190 um (mcon.2)
M1_PAD_HX = 29  # 58u wide (12u X-ovl >= 60nm met1.4)
M1_PAD_HY = 23  # 46u tall (6u Y-ovl >= 30nm met1.4)

Rect = Tuple[int, int, int, int]  # (x0, y0, x1, y1)


def resolve_pdk() -> Path:
    env_pdk = os.environ.get("PDK_ROOT")
    if env_pdk:
        p = Path(env_pdk)
        if (p / "sky130A").is_dir():
            return p / "sky130A"
        if (p / "libs.ref").is_dir():
            return p
    cand = Path.home() / ".volare" / "sky130A"
    if cand.is_dir():
        return cand
    raise FileNotFoundError("Cannot locate SKY130A PDK (set PDK_ROOT or install ~/.volare/sky130A)")


def resolve_bin(name: str, extra: Optional[List[Path]] = None) -> Path:
    for d in (extra or []):
        c = d / name
        if c.is_file() and os.access(c, os.X_OK):
            return c
    found = shutil.which(name)
    if found:
        return Path(found)
    raise FileNotFoundError(f"Tool not found: {name}")


PDK = resolve_pdk()
MAGIC_RC = PDK / "libs.tech/magic/sky130A.magicrc"
NETGEN_SETUP = PDK / "libs.tech/netgen/sky130A_setup.tcl"
SC_HD_MAG = PDK / "libs.ref/sky130_fd_sc_hd/mag"
MAGIC = resolve_bin("magic", [Path.home() / ".local/bin", Path(os.environ.get("EDA_PNR_BIN", "/opt/eda_pnr/envs/pnr/bin"))])


@dataclass
class ColSpec:
    gate: str
    p_l: Optional[str]
    p_r: Optional[str]
    n_l: Optional[str]
    n_r: Optional[str]
    pw: int = 200
    nw: int = 130


@dataclass
class BlockSpec:
    cols: List[ColSpec]


@dataclass
class CellSpec:
    name: str
    inputs: List[str]
    outputs: List[str]
    clocks: List[str]
    blocks: List[BlockSpec]
    extra_right_sites: int = 0


def make_chain(gates: List[str], p_sd: List[Optional[str]], n_sd: List[Optional[str]],
               pw: int = 200, nw: int = 130) -> BlockSpec:
    assert len(p_sd) == len(gates) + 1 and len(n_sd) == len(gates) + 1
    cols = []
    for i, g in enumerate(gates):
        pl = p_sd[i] if (p_sd[i] is not None and p_sd[i + 1] is not None) else None
        pr = p_sd[i + 1] if pl is not None else None
        nl = n_sd[i] if (n_sd[i] is not None and n_sd[i + 1] is not None) else None
        nr = n_sd[i + 1] if nl is not None else None
        cols.append(ColSpec(gate=g, p_l=pl, p_r=pr, n_l=nl, n_r=nr, pw=pw, nw=nw))
    return BlockSpec(cols=cols)


def define_cells() -> List[CellSpec]:
    cells: List[CellSpec] = []

    # 1. sky130_ck_xor2_4 (12 cols: 2x A/B inv + 2x TG-XNOR + 4x output inv)
    cells.append(CellSpec(
        name="sky130_ck_xor2_4",
        inputs=["A", "B"],
        outputs=["X"],
        clocks=[],
        blocks=[
            make_chain(["A", "A", "B", "B"],
                       ["VPWR", "ab", "VPWR", "bb", "VPWR"],
                       ["VGND", "ab", "VGND", "bb", "VGND"], pw=200, nw=130),
            make_chain(["B", "B", "bb", "bb"],
                       ["xb", "ab", "xb", "A", "xb"],
                       ["xb", "A", "xb", "ab", "xb"], pw=200, nw=130),
            make_chain(["xb", "xb", "xb", "xb"],
                       ["VPWR", "X", "VPWR", "X", "VPWR"],
                       ["VGND", "X", "VGND", "X", "VGND"], pw=200, nw=130),
        ],
    ))

    # 2. sky130_ck_mux4_4 (Planar zero-X-crossing 3-col TG blocks + 2x/4x output buffer!)
    #   Each TG pair [S, Sb, S] has A0/A2 on Left, mid on Center, A1/A3 on Right -> 100% planar!
    cells.append(CellSpec(
        name="sky130_ck_mux4_4",
        inputs=["A0", "A1", "A2", "A3", "S0", "S1"],
        outputs=["X"],
        clocks=[],
        blocks=[
            make_chain(["S0"], ["VPWR", "s0b"], ["VGND", "s0b"], pw=200, nw=130),
            BlockSpec(cols=[
                ColSpec("S0",  "A0", "n0", None, None, pw=200, nw=130),
                ColSpec("s0b", "n0", "A1", "A0", "n0", pw=200, nw=130),
                ColSpec("S0",  None, None, "n0", "A1", pw=200, nw=130),
            ]),
            BlockSpec(cols=[
                ColSpec("S0",  "A2", "n1", None, None, pw=200, nw=130),
                ColSpec("s0b", "n1", "A3", "A2", "n1", pw=200, nw=130),
                ColSpec("S0",  None, None, "n1", "A3", pw=200, nw=130),
            ]),
            make_chain(["S1"], ["VPWR", "s1b"], ["VGND", "s1b"], pw=200, nw=130),
            BlockSpec(cols=[
                ColSpec("S1",  "n0", "m",  None, None, pw=200, nw=130),
                ColSpec("s1b", "m",  "n1", "n0", "m",  pw=200, nw=130),
                ColSpec("S1",  None, None, "m",  "n1", pw=200, nw=130),
            ]),
            make_chain(["m", "m", "mb", "mb", "mb", "mb"],
                       ["VPWR", "mb", "VPWR", "X", "VPWR", "X", "VPWR"],
                       ["VGND", "mb", "VGND", "X", "VGND", "X", "VGND"], pw=200, nw=130),
        ],
    ))

    # 3. sky130_ck_fa_fast (22 cols, max channel density <= 4! COUT_3x on left, COUT_B, SUM_B, SUM_2x on right!)
    cells.append(CellSpec(
        name="sky130_ck_fa_fast",
        inputs=["A", "B", "CIN"],
        outputs=["COUT", "SUM"],
        clocks=[],
        blocks=[
            # Far left: COUT 3x inverter (zero input signals cross it!)
            make_chain(["coutb", "coutb", "coutb"],
                       ["COUT", "VPWR", "COUT", "VPWR"],
                       ["COUT", "VGND", "COUT", "VGND"], pw=200, nw=130),
            # COUT_B branch 1: 2x B (coutb-cp_ab) + 2x A (VPWR-cp_ab)
            make_chain(["B", "B"], ["coutb", "cp_ab", "coutb"], ["coutb", "cn_ab", "coutb"], pw=200, nw=130),
            make_chain(["A", "A"], ["VPWR", "cp_ab", "VPWR"], ["VGND", "cn_ab", "VGND"], pw=200, nw=130),
            # COUT_B branch 2: 2x A + 2x B (VPWR-cp_or) + 2x CIN (cp_or-coutb)
            make_chain(["A", "A", "B", "B"],
                       ["VPWR", "cp_or", "VPWR", "cp_or", "VPWR"],
                       ["VGND", "cn_or", "VGND", "cn_or", "VGND"], pw=200, nw=130),
            make_chain(["CIN", "CIN"],
                       ["coutb", "cp_or", "coutb"],
                       ["coutb", "cn_or", "coutb"], pw=200, nw=130),
            # SUM_B mirror: sumb sits in the CENTER! coutb terminates at col 3 (never crosses right half!)
            make_chain(["A", "B", "CIN", "coutb", "CIN", "B", "A"],
                       ["VPWR", "sp_or", "VPWR", "sp_or", "sumb", "sp_s2", "sp_s1", "VPWR"],
                       ["VGND", "sn_or", "VGND", "sn_or", "sumb", "sn_s2", "sn_s1", "VGND"], pw=170, nw=120),
            # Far right: SUM 2x inverter (zero input signals cross it!)
            make_chain(["sumb", "sumb"],
                       ["VPWR", "SUM", "VPWR"],
                       ["VGND", "SUM", "VGND"], pw=200, nw=130),
        ],
    ))

    # 4. sky130_ck_dfxtp_fast (Planar zero-X-crossing Master-Slave DFF: TG1 -> Master -> ClkBuf -> TG2 -> Slave -> 4x Q)
    cells.append(CellSpec(
        name="sky130_ck_dfxtp_fast",
        inputs=["CLK", "D"],
        outputs=["Q"],
        clocks=["CLK"],
        blocks=[
            # Planar Master TG1 (D -> m1, P=clki, N=clkb)
            BlockSpec(cols=[
                ColSpec("clki", "D", "m1", None, None, pw=200, nw=130),
                ColSpec("clkb", None, None, "D", "m1", pw=200, nw=130),
            ]),
            # Master forward inv (2x: m1 -> m2)
            make_chain(["m1", "m1"],
                       ["VPWR", "m2", "VPWR"],
                       ["VGND", "m2", "VGND"], pw=200, nw=130),
            # Master keeper (m2 -> m1, active when CLK=1: clki=1, clkb=0)
            BlockSpec(cols=[
                ColSpec("m2", "VPWR", "mkp", "VGND", "mkn", pw=90, nw=84),
                ColSpec("clkb", "mkp", "m1", None, None, pw=90, nw=84),
                ColSpec("clki", None, None, "mkn", "m1", pw=90, nw=84),
            ]),
            # Clock buffer (2x + 2x) right in the center!
            make_chain(["CLK", "CLK", "clkb", "clkb"],
                       ["VPWR", "clkb", "VPWR", "clki", "VPWR"],
                       ["VGND", "clkb", "VGND", "clki", "VGND"], pw=200, nw=130),
            # Planar Slave TG2 (2x: m2 -> s1, P=clkb, N=clki)
            BlockSpec(cols=[
                ColSpec("clkb", "m2", "s1", None, None, pw=200, nw=130),
                ColSpec("clkb", "s1", "m2", None, None, pw=200, nw=130),
                ColSpec("clki", None, None, "m2", "s1", pw=200, nw=130),
                ColSpec("clki", None, None, "s1", "m2", pw=200, nw=130),
            ]),
            # Slave feedback inv + Slave keeper (s2 -> s1, active when CLK=0: clkb=1, clki=0)
            BlockSpec(cols=[
                ColSpec("s1", "VPWR", "s2", "VGND", "s2", pw=90, nw=84),
                ColSpec("s2", "VPWR", "skp", "VGND", "skn", pw=90, nw=84),
                ColSpec("clki", "skp", "s1", None, None, pw=90, nw=84),
                ColSpec("clkb", None, None, "skn", "s1", pw=90, nw=84),
            ]),
            # Output 4x inverter (s1 -> Q)
            make_chain(["s1", "s1", "s1", "s1"],
                       ["VPWR", "Q", "VPWR", "Q", "VPWR"],
                       ["VGND", "Q", "VGND", "Q", "VGND"], pw=200, nw=130),
        ],
    ))
    return cells


def emit_schematic_spice(cells: List[CellSpec], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    lines = [
        "* CoreKernel-O2 SKY130A High-Speed Custom Standard Cell Library (sky130_ck_hs)",
        "* Real SKY130A BSIM4 transistors (L=0.15 um), integrated VPWR/VGND well taps.",
        "",
    ]
    for cell in cells:
        ports = sorted(cell.inputs + cell.outputs + ["VGND", "VPWR"])
        lines.append(f".subckt {cell.name} {' '.join(ports)}")
        idx = 0
        for blk in cell.blocks:
            for col in blk.cols:
                if col.p_l is not None and col.p_r is not None:
                    wf = col.pw * UNIT_UM
                    ad = 0.28 * wf
                    pd = 2 * 0.28 + 2 * wf
                    lines.append(
                        f"X{idx} {col.p_l} {col.gate} {col.p_r} VPWR sky130_fd_pr__pfet_01v8 "
                        f"w={wf:.3f} l=0.15 ad={ad:.4f} pd={pd:.3f} as={ad:.4f} ps={pd:.3f}"
                    )
                    idx += 1
                if col.n_l is not None and col.n_r is not None:
                    wf = col.nw * UNIT_UM
                    ad = 0.28 * wf
                    pd = 2 * 0.28 + 2 * wf
                    lines.append(
                        f"X{idx} {col.n_l} {col.gate} {col.n_r} VGND sky130_fd_pr__nfet_01v8 "
                        f"w={wf:.3f} l=0.15 ad={ad:.4f} pd={pd:.3f} as={ad:.4f} ps={pd:.3f}"
                    )
                    idx += 1
        lines.append(".ends")
        lines.append("")
    out_path.write_text("\n".join(lines))


# ---------------------------------------------------------------------------
# Geometry & PathFinder Negotiated-Congestion 2-Layer Router (locali + metal1)
# ---------------------------------------------------------------------------

def rects_close(a: Rect, b: Rect, spc: int) -> bool:
    if a[0] >= b[2] + spc or b[0] >= a[2] + spc or a[1] >= b[3] + spc or b[1] >= a[3] + spc:
        return False
    dx = max(0, max(a[0] - b[2], b[0] - a[2]))
    dy = max(0, max(a[1] - b[3], b[1] - a[3]))
    return (dx * dx + dy * dy) < (spc * spc)


def rects_notch(a: Rect, b: Rect, spc: int) -> bool:
    """Return True if two same-net rects do NOT touch/overlap yet are closer than spc (illegal notch!)."""
    if a[0] >= b[2] + spc or b[0] >= a[2] + spc or a[1] >= b[3] + spc or b[1] >= a[3] + spc:
        return False
    dx = max(0, max(a[0] - b[2], b[0] - a[2]))
    dy = max(0, max(a[1] - b[3], b[1] - a[3]))
    if dx == 0 and dy == 0:
        return False  # touching or overlapping -> merged polygon, not a notch!
    return (dx * dx + dy * dy) < (spc * spc)


def rect_union_area(rects: List[Rect]) -> int:
    if not rects:
        return 0
    xs = sorted({r[0] for r in rects} | {r[2] for r in rects})
    area = 0
    for i in range(len(xs) - 1):
        x0, x1 = xs[i], xs[i + 1]
        if x0 == x1:
            continue
        ys = sorted((r[1], r[3]) for r in rects if r[0] <= x0 and r[2] >= x1)
        if not ys:
            continue
        cur_y0, cur_y1 = ys[0]
        cov = 0
        for y0, y1 in ys[1:]:
            if y0 <= cur_y1:
                cur_y1 = max(cur_y1, y1)
            else:
                cov += cur_y1 - cur_y0
                cur_y0, cur_y1 = y0, y1
        cov += cur_y1 - cur_y0
        area += (x1 - x0) * cov
    return area


@dataclass
class Terminal:
    net: str
    x: int
    y: int
    layer: str  # "li1" or "m1"


@dataclass
class CellLayout:
    name: str
    width: int
    height: int
    pins_in: List[str]
    pins_out: List[str]
    clocks: List[str]
    shapes: Dict[str, List[Rect]] = field(default_factory=lambda: {
        "nwell": [], "psubdiff": [], "psubdiffcont": [], "nsubdiff": [], "nsubdiffcont": [],
        "ndiff": [], "pdiff": [], "poly": [], "polycont": [], "ndc": [], "pdc": [],
        "locali": [], "viali": [], "metal1": [],
    })
    pin_rects: Dict[str, Rect] = field(default_factory=dict)
    tx_count: int = 0
    routing_summary: Dict[str, Any] = field(default_factory=dict)


def build_cell_layout(cell: CellSpec) -> CellLayout:
    # Step 1: Place columns & insert inline well taps whenever span > 11 um (2200u)
    x_cursor = 186
    col_x: List[List[int]] = []
    tap_xs: List[int] = [29]
    last_tap_x = 46

    for b_idx, blk in enumerate(cell.blocks):
        if b_idx > 0:
            prev_diff_r = col_x[-1][-1] + 86
            if prev_diff_r - last_tap_x > 2100:
                # Insert an inline 1-site well tap with >=64u diff gap on both sides!
                tx = prev_diff_r + 64
                tap_xs.append(tx)
                last_tap_x = tx + 17
                x_cursor = tx + 34 + 80 + 56
            else:
                # 140u inter-block gap provides 2 clean parallel vertical routing chutes between blocks!
                x_cursor = prev_diff_r + 140 + 56
        bx: List[int] = []
        for c_idx, col in enumerate(blk.cols):
            if c_idx > 0:
                prev = blk.cols[c_idx - 1]
                p_break = (prev.p_r is not None and col.p_l is not None and prev.p_r != col.p_l)
                n_break = (prev.n_r is not None and col.n_l is not None and prev.n_r != col.n_l)
                # Also widen pitch to 156u when a non-rail shared S/D node sits directly next to a polycont!
                shared_sig = ((prev.p_r not in (None, "VPWR", "VGND")) or (prev.n_r not in (None, "VPWR", "VGND")))
                if p_break or n_break:
                    x_cursor += 208
                elif prev.gate != col.gate:
                    x_cursor += DIFF_GATE_PITCH
                elif shared_sig and (c_idx == 1 or blk.cols[c_idx - 2].gate != prev.gate):
                    # Opening 156u right after a polycont lets the shared signal cross y=232 cleanly!
                    x_cursor += 156
                else:
                    x_cursor += COL_PITCH
            bx.append(x_cursor)
        col_x.append(bx)

    last_diff_r = col_x[-1][-1] + 86
    need_right_tap = (last_diff_r - last_tap_x > 1100)
    min_w = (last_diff_r + 64 + 63) if need_right_tap else (last_diff_r + 44)
    n_sites = math.ceil(min_w / SITE_W) + cell.extra_right_sites
    W = n_sites * SITE_W
    if need_right_tap:
        tap_xs.append(W - 63)

    lay = CellLayout(
        name=cell.name, width=W, height=CELL_H,
        pins_in=list(cell.inputs), pins_out=list(cell.outputs), clocks=list(cell.clocks),
    )

    # Fixed (base) obstacles per net vs routed shapes per net
    base_li: Dict[str, List[Rect]] = {"VPWR": [], "VGND": []}
    base_m1: Dict[str, List[Rect]] = {"VPWR": [], "VGND": []}
    base_vias: List[Rect] = []
    terminals: Dict[str, List[Terminal]] = {}
    pre_term_pads: Dict[str, List[Tuple[Rect, Rect]]] = {}

    def add_base_li(net: str, r: Rect) -> None:
        lay.shapes["locali"].append(r)
        base_li.setdefault(net, []).append(r)

    def add_base_m1(net: str, r: Rect) -> None:
        lay.shapes["metal1"].append(r)
        base_m1.setdefault(net, []).append(r)

    def add_base_via(net: str, cx: int, cy: int, add_pad: bool = True) -> None:
        vr = (cx - 17, cy - 17, cx + 17, cy + 17)
        lay.shapes["viali"].append(vr)
        base_vias.append(vr)
        if add_pad:
            pr = (cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + M1_PAD_HY)
            add_base_m1(net, pr)
            pre_term_pads.setdefault(net, []).append((vr, pr))

    def add_term(net: str, x: int, y: int) -> None:
        if net in ("VPWR", "VGND"):
            return
        if y == VIA_Y_POLY:
            add_base_via(net, x, y, add_pad=True)
            terminals.setdefault(net, []).append(Terminal(net=net, x=x, y=y, layer="m1"))
        else:
            terminals.setdefault(net, []).append(Terminal(net=net, x=x, y=y, layer="li1"))

    # Step 2: Nwell, Power Rails, and Integrated Well Taps
    lay.shapes["nwell"].append((-38, 261, W + 38, 582))
    add_base_li("VGND", (0, -17, W, 17))
    add_base_li("VPWR", (0, 527, W, 561))
    add_base_m1("VGND", (0, -48, W, 48))
    add_base_m1("VPWR", (0, 496, W, 592))
    for s in range(n_sites):
        vx = 29 + s * SITE_W
        add_base_via("VGND", vx + 17, 0, add_pad=False)
        add_base_via("VPWR", vx + 17, 544, add_pad=False)

    for tx in tap_xs:
        lay.shapes["psubdiff"].append((tx, 64, tx + 34, 169))
        lay.shapes["psubdiffcont"].append((tx, 111, tx + 34, 145))
        lay.shapes["nsubdiff"].append((tx, 305, tx + 34, 480))
        lay.shapes["nsubdiffcont"].append((tx, 329, tx + 34, 363))
        lay.shapes["nsubdiffcont"].append((tx, 422, tx + 34, 456))
        add_base_li("VGND", (tx, 17, tx + 34, 162))
        add_base_li("VPWR", (tx, 294, tx + 34, 527))

    # Step 3: Diffusions, Gates, Poly Contacts, and Diffusion Contacts
    net_usage: Dict[str, int] = {}
    for blk in cell.blocks:
        for col in blk.cols:
            net_usage[col.gate] = net_usage.get(col.gate, 0) + 1
            for sn in (col.p_l, col.p_r, col.n_l, col.n_r):
                if sn is not None:
                    net_usage[sn] = net_usage.get(sn, 0) + 1
    ext_pins = set(cell.inputs + cell.outputs + ["VPWR", "VGND"])

    for b_idx, blk in enumerate(cell.blocks):
        bx = col_x[b_idx]
        for is_p in (True, False):
            seg_start = 0
            while seg_start < len(blk.cols):
                col0 = blk.cols[seg_start]
                has0 = (col0.p_l is not None) if is_p else (col0.n_l is not None)
                if not has0:
                    seg_start += 1
                    continue
                seg_end = seg_start
                while seg_end + 1 < len(blk.cols):
                    c_cur = blk.cols[seg_end]
                    c_nxt = blk.cols[seg_end + 1]
                    has_n = (c_nxt.p_l is not None) if is_p else (c_nxt.n_l is not None)
                    same_w = (c_cur.pw == c_nxt.pw) if is_p else (c_cur.nw == c_nxt.nw)
                    same_sd = ((c_cur.p_r == c_nxt.p_l) if is_p else (c_cur.n_r == c_nxt.n_l))
                    contig_x = (bx[seg_end + 1] - bx[seg_end] <= DIFF_GATE_PITCH)
                    if has_n and same_w and same_sd and contig_x:
                        seg_end += 1
                    else:
                        break

                xg_l, xg_r = bx[seg_start], bx[seg_end]
                diff_x0, diff_x1 = xg_l - 56, xg_r + 86
                if is_p:
                    w_u = blk.cols[seg_start].pw
                    lay.shapes["pdiff"].append((diff_x0, 497 - w_u, diff_x1, 497))
                else:
                    w_u = blk.cols[seg_start].nw
                    lay.shapes["ndiff"].append((diff_x0, 47, diff_x1, 47 + w_u))

                n_cols_seg = seg_end - seg_start + 1
                for k in range(n_cols_seg + 1):
                    if k == 0:
                        net = blk.cols[seg_start].p_l if is_p else blk.cols[seg_start].n_l
                        cx = xg_l - 31
                        is_shared_internal = False
                    elif k == n_cols_seg:
                        net = blk.cols[seg_end].p_r if is_p else blk.cols[seg_end].n_r
                        cx = xg_r + 61
                        is_shared_internal = False
                    else:
                        net = blk.cols[seg_start + k].p_l if is_p else blk.cols[seg_start + k].n_l
                        cx = (bx[seg_start + k - 1] + GATE_L + bx[seg_start + k]) // 2
                        is_shared_internal = (net not in ext_pins and net_usage.get(net, 0) == 2)

                    assert net is not None
                    if is_shared_internal:
                        continue

                    if is_p:
                        if net == "VPWR":
                            lay.shapes["pdc"].append((cx - 17, 443, cx + 17, 477))
                            add_base_li("VPWR", (cx - 17, 427, cx + 17, 527))
                        else:
                            # 34u-wide vertical-overlapped pdc li1 stem [363..493]:
                            # 493-477=16u (li.5), 527-493=34u (li.3 to VPWR), 443-363=80u (li.5),
                            # 34u width gives 58u >> 34u spacing even across a 1-column transistor (dx=92u)!
                            lay.shapes["pdc"].append((cx - 17, 443, cx + 17, 477))
                            add_base_li(net, (cx - 17, 363, cx + 17, 493))
                            add_term(net, cx, 380)
                    else:
                        if net == "VGND":
                            lay.shapes["ndc"].append((cx - 17, 67, cx + 17, 101))
                            add_base_li("VGND", (cx - 17, 17, cx + 17, 117))
                        else:
                            # 34u-wide vertical-overlapped ndc li1 stem [51..175]:
                            # 67-51=16u (li.5), 51-17=34u (li.3 to VGND), 175-101=74u (li.5),
                            # 34u width gives 58u >> 34u spacing even across a 1-column transistor (dx=92u)!
                            lay.shapes["ndc"].append((cx - 17, 67, cx + 17, 101))
                            add_base_li(net, (cx - 17, 51, cx + 17, 175))
                            add_term(net, cx, 158)

                seg_start = seg_end + 1

        # Paint vertical poly gates & place one polycont per contiguous identical gate run
        c_idx = 0
        while c_idx < len(blk.cols):
            g_net = blk.cols[c_idx].gate
            run_end = c_idx
            while (run_end + 1 < len(blk.cols)
                   and blk.cols[run_end + 1].gate == g_net
                   and bx[run_end + 1] - bx[run_end] <= DIFF_GATE_PITCH):
                run_end += 1

            for k in range(c_idx, run_end + 1):
                col = blk.cols[k]
                xg = bx[k]
                has_p = col.p_l is not None
                has_n = col.n_l is not None
                if has_p:
                    lay.tx_count += 1
                if has_n:
                    lay.tx_count += 1
                lay.shapes["poly"].append((xg, 21 if has_n else 199, xg + GATE_L, 523 if has_p else 265))

            xg0, xg1 = bx[c_idx], bx[run_end]
            pc_cx = xg0 + 15
            lay.shapes["poly"].append((xg0 - 12, 199, xg0 + 42, 265))
            if run_end > c_idx:
                lay.shapes["poly"].append((xg0, 215, xg1 + GATE_L, 249))
            lay.shapes["polycont"].append((pc_cx - 17, 215, pc_cx + 17, 249))
            # X-overlapped polycont li1 pad (68x34 = 2312 > 2244 li.6, 17u >= 16u li.5)
            # Keeps y = 215..249 ONLY -> 40u clearance to Row 1 (158) AND Row 3 (306)!
            add_base_li(g_net, (pc_cx - 34, 215, pc_cx + 34, 249))
            add_term(g_net, pc_cx, VIA_Y_POLY)
            c_idx = run_end + 1

    # Step 4: PathFinder Negotiated-Congestion 2-Layer A* Router on clean coarse DRC-safe X grid!
    all_term_xs = {t.x for tlist in terminals.values() for t in tlist}
    x_min_route = 96
    x_max_route = (W - 96) if need_right_tap else (W - 44)
    grid_xs_set = set(all_term_xs)
    # Add clean inter-block vertical crossing chutes & regular 44u escape columns
    for x in range(x_min_route, x_max_route + 1, 44):
        grid_xs_set.add(x)
    for bx in col_x:
        for i, xg in enumerate(bx):
            if i > 0:
                grid_xs_set.add(xg + 15)  # gate center
    for b_idx in range(len(col_x) - 1):
        mid = (col_x[b_idx][-1] + 86 + col_x[b_idx + 1][0] - 56) // 2
        grid_xs_set.add(mid)
    grid_xs = sorted(x for x in grid_xs_set if x_min_route <= x <= x_max_route)
    grid_ys = [90, 158, 232, 306, 380, 454]  # All 6 pad-safe routing rows!
    x_to_i = {x: i for i, x in enumerate(grid_xs)}
    y_to_j = {y: j for j, y in enumerate(grid_ys)}
    nx, ny = len(grid_xs), len(grid_ys)

    def seg_rect(layer: int, ix0: int, iy0: int, ix1: int, iy1: int) -> Rect:
        x0, x1 = min(grid_xs[ix0], grid_xs[ix1]), max(grid_xs[ix0], grid_xs[ix1])
        y0, y1 = min(grid_ys[iy0], grid_ys[iy1]), max(grid_ys[iy0], grid_ys[iy1])
        hw = (LI_W // 2) if layer == 0 else (M1_W // 2)
        return (x0 - hw, y0 - hw, x1 + hw, y1 + hw)

    def hits_fixed_m1(net: str, r: Rect) -> bool:
        if r[1] < 48 + M1_SPC or r[3] > 496 - M1_SPC or r[0] < 24 or r[2] > W - 24:
            return True
        for onet, rlist in base_m1.items():
            if onet == net:
                continue
            for o in rlist:
                if rects_close(r, o, M1_SPC):
                    return True
        return False

    def hits_fixed_li(net: str, r: Rect) -> bool:
        if r[1] < 17 + LI_SPC or r[3] > 527 - LI_SPC or r[0] < 24 or r[2] > W - 24:
            return True
        for onet, rlist in base_li.items():
            if onet == net:
                continue
            for o in rlist:
                if rects_close(r, o, LI_SPC):
                    return True
        return False

    def hits_fixed_via(net: str, cx: int, cy: int) -> bool:
        if cy not in VIA_VALID_YS:
            return True
        vr = (cx - 17, cy - 17, cx + 17, cy + 17)
        for v in base_vias:
            if v == vr:
                if any(r == (cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + M1_PAD_HY)
                       for r in base_m1.get(net, [])):
                    return False
                return True
            if rects_close(vr, v, VIA_SPC):
                return True
        m1_pad = (cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + M1_PAD_HY)
        li_pad = (cx - 17, cy - 17, cx + 17, cy + 17)
        return hits_fixed_m1(net, m1_pad) or hits_fixed_li(net, li_pad)

    # Routed state per net: net -> (li_rects, m1_rects, via_pts, grid_nodes)
    routed_li: Dict[str, List[Rect]] = {}
    routed_m1: Dict[str, List[Rect]] = {}
    routed_vias: Dict[str, List[Tuple[int, int]]] = {}
    routed_nodes: Dict[str, Set[Tuple[int, int, int]]] = {}
    hist_cost: Dict[Tuple[int, int, int], int] = {}

    nets_list = sorted(
        terminals.keys(),
        key=lambda n: (max(t.x for t in terminals[n]) - min(t.x for t in terminals[n]), len(terminals[n]), n),
    )
    pin_set = set(cell.inputs + cell.outputs)

    def other_m1_hits(net: str, r: Rect) -> int:
        cnt = 0
        for onet, rlist in routed_m1.items():
            if onet == net:
                continue
            for o in rlist:
                if rects_close(r, o, M1_SPC):
                    cnt += 1
                    break
        return cnt

    def other_li_hits(net: str, r: Rect) -> int:
        cnt = 0
        for onet, rlist in routed_li.items():
            if onet == net:
                continue
            for o in rlist:
                if rects_close(r, o, LI_SPC):
                    cnt += 1
                    break
        return cnt

    def other_via_hits(net: str, cx: int, cy: int) -> int:
        vr = (cx - 17, cy - 17, cx + 17, cy + 17)
        m1_pad = (cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + M1_PAD_HY)
        li_pad = (cx - 17, cy - 17, cx + 17, cy + 17)
        cnt = other_m1_hits(net, m1_pad) + other_li_hits(net, li_pad)
        for onet, vlist in routed_vias.items():
            if onet == net:
                continue
            for vx, vy in vlist:
                if rects_close(vr, (vx - 17, vy - 17, vx + 17, vy + 17), VIA_SPC):
                    cnt += 1
                    break
        return cnt

    def route_one_net(net: str, present_pen: int) -> None:
        tlist = terminals[net]
        routed_li[net] = []
        routed_m1[net] = []
        routed_vias[net] = []
        routed_nodes[net] = set()

        # Self via list (to respect same-net mcon.2 >= 38u too!)
        self_vias: List[Rect] = [vr for (vr, _) in pre_term_pads.get(net, [])]

        def hits_self_via(cx: int, cy: int, u_node: Optional[Tuple[int, int, int]] = None,
                          par_map: Optional[Dict[Tuple[int, int, int], Optional[Tuple[int, int, int]]]] = None) -> bool:
            vr = (cx - 17, cy - 17, cx + 17, cy + 17)
            for v in self_vias:
                if v == vr:
                    return False
                if rects_close(vr, v, VIA_SPC):
                    return True
            # Also check any via placed earlier along the current A* path!
            if u_node is not None and par_map is not None:
                cur_n = u_node
                while cur_n is not None:
                    prev_n = par_map.get(cur_n)
                    if prev_n is not None and prev_n[0] != cur_n[0]:
                        px, py = grid_xs[cur_n[1]], grid_ys[cur_n[2]]
                        pvr = (px - 17, py - 17, px + 17, py + 17)
                        if pvr != vr and rects_close(vr, pvr, VIA_SPC):
                            return True
                    cur_n = prev_n
            return False

        def self_notch_m1(r: Rect) -> bool:
            for s in base_m1.get(net, []):
                if rects_notch(r, s, M1_SPC):
                    return True
            for s in routed_m1.get(net, []):
                if rects_notch(r, s, M1_SPC):
                    return True
            return False

        def self_notch_li(r: Rect) -> bool:
            for s in base_li.get(net, []):
                if rects_notch(r, s, LI_SPC):
                    return True
            for s in routed_li.get(net, []):
                if rects_notch(r, s, LI_SPC):
                    return True
            return False

        comps: List[Set[Tuple[int, int, int]]] = []
        for t in tlist:
            ix = x_to_i[t.x]
            iy = y_to_j[t.y]
            comps.append({(0, ix, iy), (1, ix, iy)} if t.layer == "m1" else {(0, ix, iy)})

        order = sorted(range(len(comps)), key=lambda i: tlist[i].x)
        connected: Set[Tuple[int, int, int]] = set(comps[order[0]])
        remaining = [comps[i] for i in order[1:]]

        while remaining:
            # Pick nearest remaining terminal
            best_ci, best_d = 0, 10**9
            for ci, cset in enumerate(remaining):
                for (_, ix1, iy1) in cset:
                    for (_, ix0, iy0) in connected:
                        d = abs(grid_xs[ix1] - grid_xs[ix0]) + abs(grid_ys[iy1] - grid_ys[iy0])
                        if d < best_d:
                            best_d = d
                            best_ci = ci
            target = remaining.pop(best_ci)
            txs = [grid_xs[ix] for (_, ix, _) in target]
            tys = [grid_ys[iy] for (_, _, iy) in target]
            tx0, tx1, ty0, ty1 = min(txs), max(txs), min(tys), max(tys)

            def h(ix: int, iy: int) -> int:
                x, y = grid_xs[ix], grid_ys[iy]
                return max(0, tx0 - x, x - tx1) + max(0, ty0 - y, y - ty1)

            pq: List[Tuple[int, int, Tuple[int, int, int]]] = []
            g_cost: Dict[Tuple[int, int, int], int] = {}
            parent: Dict[Tuple[int, int, int], Optional[Tuple[int, int, int]]] = {}
            for s in connected:
                g_cost[s] = 0
                parent[s] = None
                heapq.heappush(pq, (h(s[1], s[2]), 0, s))

            found: Optional[Tuple[int, int, int]] = None
            while pq:
                _, gc, u = heapq.heappop(pq)
                if gc > g_cost.get(u, 10**12):
                    continue
                if u in target:
                    found = u
                    break
                lay_u, ix, iy = u
                # Horizontal
                for dix in (-1, 1):
                    nix = ix + dix
                    if 0 <= nix < nx:
                        r = seg_rect(lay_u, ix, iy, nix, iy)
                        step = abs(grid_xs[nix] - grid_xs[ix])
                        if lay_u == 1:
                            if not hits_fixed_m1(net, r):
                                pen = other_m1_hits(net, r) * present_pen + hist_cost.get((1, nix, iy), 0)
                                ng = gc + step + pen
                                v = (1, nix, iy)
                                if ng < g_cost.get(v, 10**12):
                                    g_cost[v] = ng; parent[v] = u
                                    heapq.heappush(pq, (ng + h(nix, iy), ng, v))
                        elif grid_ys[iy] in LI_HORIZ_YS:
                            if not hits_fixed_li(net, r):
                                pen = other_li_hits(net, r) * present_pen + hist_cost.get((0, nix, iy), 0)
                                ng = gc + step + 25 + pen
                                v = (0, nix, iy)
                                if ng < g_cost.get(v, 10**12):
                                    g_cost[v] = ng; parent[v] = u
                                    heapq.heappush(pq, (ng + h(nix, iy), ng, v))
                # Vertical
                for diy in (-1, 1):
                    niy = iy + diy
                    if 0 <= niy < ny:
                        r = seg_rect(lay_u, ix, iy, ix, niy)
                        step = abs(grid_ys[niy] - grid_ys[iy])
                        if lay_u == 0:
                            if grid_ys[iy] in LI_VERT_YS and grid_ys[niy] in LI_VERT_YS and not hits_fixed_li(net, r):
                                pen = other_li_hits(net, r) * present_pen + hist_cost.get((0, ix, niy), 0)
                                ng = gc + step + pen
                                v = (0, ix, niy)
                                if ng < g_cost.get(v, 10**12):
                                    g_cost[v] = ng; parent[v] = u
                                    heapq.heappush(pq, (ng + h(ix, niy), ng, v))
                        else:
                            if not hits_fixed_m1(net, r):
                                pen = other_m1_hits(net, r) * present_pen + hist_cost.get((1, ix, niy), 0)
                                ng = gc + step + 15 + pen
                                v = (1, ix, niy)
                                if ng < g_cost.get(v, 10**12):
                                    g_cost[v] = ng; parent[v] = u
                                    heapq.heappush(pq, (ng + h(ix, niy), ng, v))
                # Via (li1 <-> m1)
                cx, cy = grid_xs[ix], grid_ys[iy]
                if not hits_fixed_via(net, cx, cy) and not hits_self_via(cx, cy, u, parent):
                    nlay = 1 - lay_u
                    pen = other_via_hits(net, cx, cy) * present_pen + hist_cost.get((nlay, ix, iy), 0)
                    ng = gc + 75 + pen
                    v = (nlay, ix, iy)
                    if ng < g_cost.get(v, 10**12):
                        g_cost[v] = ng; parent[v] = u
                        heapq.heappush(pq, (ng + h(ix, iy), ng, v))

            if found is None:
                raise RuntimeError(f"Unroutable fixed geometry in {cell.name} for net {net}")

            path: List[Tuple[int, int, int]] = []
            cur: Optional[Tuple[int, int, int]] = found
            while cur is not None:
                path.append(cur)
                cur = parent[cur]
            path.reverse()

            for a, b in zip(path, path[1:]):
                la, ixa, iya = a
                lb, ixb, iyb = b
                if la != lb:
                    cx, cy = grid_xs[ixa], grid_ys[iya]
                    vr = (cx - 17, cy - 17, cx + 17, cy + 17)
                    if vr not in self_vias:
                        self_vias.append(vr)
                        routed_vias[net].append((cx, cy))
                        routed_m1[net].append((cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + M1_PAD_HY))
                        routed_li[net].append((cx - 17, cy - 17, cx + 17, cy + 17))
                elif la == 0:
                    routed_li[net].append(seg_rect(0, ixa, iya, ixb, iyb))
                else:
                    routed_m1[net].append(seg_rect(1, ixa, iya, ixb, iyb))
            connected.update(path)
            connected.update(target)

        # Ensure every external signal pin has at least one metal1 bar!
        if net in pin_set and not routed_m1[net] and not base_m1.get(net):
            # Pick best valid via node on `connected` with minimal congestion!
            best_cand = None
            best_score = 10**9
            for (_, ix, iy) in connected:
                cx, cy = grid_xs[ix], grid_ys[iy]
                if hits_fixed_via(net, cx, cy) or hits_self_via(cx, cy):
                    continue
                sc = other_via_hits(net, cx, cy) * present_pen + hist_cost.get((1, ix, iy), 0)
                if sc < best_score:
                    best_score = sc
                    best_cand = (cx, cy)
            if best_cand is not None:
                cx, cy = best_cand
                vr = (cx - 17, cy - 17, cx + 17, cy + 17)
                if vr not in self_vias:
                    self_vias.append(vr)
                    routed_vias[net].append((cx, cy))
                    routed_li[net].append((cx - 17, cy - 17, cx + 17, cy + 17))
                routed_m1[net].append((cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + M1_PAD_HY))

        routed_nodes[net] = connected

    def find_conflicts() -> Tuple[Set[str], List[Tuple[int, int, int]]]:
        """Exact rectangle-level DRC conflict check across ALL routed nets (including same-net notches/vias!)."""
        bad_nets: Set[str] = set()
        bad_nodes: List[Tuple[int, int, int]] = []
        nlist = list(nets_list)
        # First check same-net via spacing and same-net m1/li1 notches!
        for na in nlist:
            va = [vr for (vr, _) in pre_term_pads.get(na, [])] + [
                (vx - 17, vy - 17, vx + 17, vy + 17) for (vx, vy) in routed_vias.get(na, [])
            ]
            for a_i in range(len(va)):
                for b_i in range(a_i + 1, len(va)):
                    if va[a_i] != va[b_i] and rects_close(va[a_i], va[b_i], VIA_SPC):
                        bad_nets.add(na)
                        for r_v in (va[a_i], va[b_i]):
                            for ix, x in enumerate(grid_xs):
                                if r_v[0] - 20 <= x <= r_v[2] + 20:
                                    for iy, y in enumerate(grid_ys):
                                        if r_v[1] - 20 <= y <= r_v[3] + 20:
                                            bad_nodes.append((1, ix, iy))
                                            bad_nodes.append((0, ix, iy))
        for i in range(len(nlist)):
            na = nlist[i]
            m1a = base_m1.get(na, []) + routed_m1.get(na, [])
            lia = base_li.get(na, []) + routed_li.get(na, [])
            va = [vr for (vr, _) in pre_term_pads.get(na, [])] + [
                (vx - 17, vy - 17, vx + 17, vy + 17) for (vx, vy) in routed_vias.get(na, [])
            ]
            for j in range(i + 1, len(nlist)):
                nb = nlist[j]
                m1b = base_m1.get(nb, []) + routed_m1.get(nb, [])
                lib = base_li.get(nb, []) + routed_li.get(nb, [])
                vb = [vr for (vr, _) in pre_term_pads.get(nb, [])] + [
                    (vx - 17, vy - 17, vx + 17, vy + 17) for (vx, vy) in routed_vias.get(nb, [])
                ]
                m1_hit = any(rects_close(a, b, M1_SPC) for a in m1a for b in m1b)
                li_hit = any(rects_close(a, b, LI_SPC) for a in lia for b in lib)
                via_hit = any(rects_close(a, b, VIA_SPC) for a in va for b in vb)
                if m1_hit or li_hit or via_hit:
                    bad_nets.add(na)
                    bad_nets.add(nb)
                    for r_a in routed_m1.get(na, []):
                        if any(rects_close(r_a, r_b, M1_SPC) for r_b in m1b):
                            for ix, x in enumerate(grid_xs):
                                if r_a[0] - 28 <= x <= r_a[2] + 28:
                                    for iy, y in enumerate(grid_ys):
                                        if r_a[1] - 28 <= y <= r_a[3] + 28:
                                            bad_nodes.append((1, ix, iy))
                    for r_b in routed_m1.get(nb, []):
                        if any(rects_close(r_b, r_a, M1_SPC) for r_a in m1a):
                            for ix, x in enumerate(grid_xs):
                                if r_b[0] - 28 <= x <= r_b[2] + 28:
                                    for iy, y in enumerate(grid_ys):
                                        if r_b[1] - 28 <= y <= r_b[3] + 28:
                                            bad_nodes.append((1, ix, iy))
                    for r_a in routed_li.get(na, []):
                        if any(rects_close(r_a, r_b, LI_SPC) for r_b in lib):
                            for ix, x in enumerate(grid_xs):
                                if r_a[0] - 34 <= x <= r_a[2] + 34:
                                    for iy, y in enumerate(grid_ys):
                                        if r_a[1] - 34 <= y <= r_a[3] + 34:
                                            bad_nodes.append((0, ix, iy))
                    for r_b in routed_li.get(nb, []):
                        if any(rects_close(r_b, r_a, LI_SPC) for r_a in lia):
                            for ix, x in enumerate(grid_xs):
                                if r_b[0] - 34 <= x <= r_b[2] + 34:
                                    for iy, y in enumerate(grid_ys):
                                        if r_b[1] - 34 <= y <= r_b[3] + 34:
                                            bad_nodes.append((0, ix, iy))
        return bad_nets, bad_nodes

    # Run PathFinder negotiated congestion iterations (rip up & re-route ONE net at a time!)
    # Every 10th iter, re-route ALL nets with accumulated history so neighbor nets yield tracks cleanly!
    import time as _time
    t_route0 = _time.time()
    converged = False
    for it in range(85):
        present_pen = 4000 + it * 2000
        if it == 0:
            for net in nets_list:
                route_one_net(net, present_pen)
        else:
            bad_nets, bad_nodes = find_conflicts()
            if it <= 12 or it % 5 == 0 or not bad_nets:
                print(f"    [pf it={it:2d} {_time.time()-t_route0:4.1f}s] conflicts={len(bad_nets)} {sorted(bad_nets)[:6]}", flush=True)
            if not bad_nets:
                converged = True
                break
            if _time.time() - t_route0 > 95.0:
                break
            for node in bad_nodes:
                hist_cost[node] = hist_cost.get(node, 0) + 600 + it * 300
            rip = list(nets_list) if (it % 10 == 0) else sorted(bad_nets)
            random.Random(42 + it * 17).shuffle(rip)
            for net in rip:
                route_one_net(net, present_pen)
    else:
        bad_nets, _ = find_conflicts()
        converged = (len(bad_nets) == 0)

    if not converged:
        bad_nets, _ = find_conflicts()
        raise RuntimeError(f"PathFinder did not converge for {cell.name} after 45 iters (conflicting={sorted(bad_nets)})")

    # Step 5: Prune unused pre-placed polycont m1 pads & enforce m1.6 min area (>= 3400 u^2)!
    def all_m1_except(net: str) -> List[Rect]:
        out: List[Rect] = []
        for onet, rl in base_m1.items():
            if onet != net:
                out.extend(rl)
        for onet, rl in routed_m1.items():
            if onet != net:
                out.extend(rl)
        return out

    pruned_vias: List[Rect] = []
    pruned_m1: List[Rect] = []
    for net in nets_list:
        pre_map = {pr: vr for (vr, pr) in pre_term_pads.get(net, [])}
        net_m1_all = list(base_m1.get(net, [])) + list(routed_m1.get(net, []))
        if not net_m1_all:
            continue
        # Connected components of net_m1_all
        used = [False] * len(net_m1_all)
        comps_m1: List[List[Rect]] = []
        for i in range(len(net_m1_all)):
            if used[i]:
                continue
            q = [i]; used[i] = True; comp = []
            while q:
                k = q.pop(); comp.append(net_m1_all[k])
                for j in range(len(net_m1_all)):
                    if not used[j] and rects_close(net_m1_all[k], net_m1_all[j], 1):
                        used[j] = True; q.append(j)
            comps_m1.append(comp)

        others = all_m1_except(net)
        kept_big = sum(1 for c in comps_m1 if rect_union_area(c) >= M1_AREA)
        for comp in comps_m1:
            if rect_union_area(comp) >= M1_AREA:
                continue
            # Unused isolated pre-placed polycont pad? Prune it if not needed as pin!
            if len(comp) == 1 and comp[0] in pre_map and ((net not in pin_set) or kept_big > 0):
                pruned_vias.append(pre_map[comp[0]])
                pruned_m1.append(comp[0])
                if comp[0] in base_m1.get(net, []):
                    base_m1[net].remove(comp[0])
                continue
            # Otherwise stretch cleanly to >= 3400 u^2 without hitting others or rails!
            r0 = comp[0]
            cx = (r0[0] + r0[2]) // 2
            cy = (r0[1] + r0[3]) // 2
            cands = [
                (cx - 54, cy - M1_PAD_HY, cx + 54, cy + M1_PAD_HY),
                (cx - 29, cy - M1_PAD_HY, cx + 80, cy + M1_PAD_HY),
                (cx - 80, cy - M1_PAD_HY, cx + 29, cy + M1_PAD_HY),
                (cx - 42, cy - M1_PAD_HY, cx + 66, cy + M1_PAD_HY),
                (cx - 66, cy - M1_PAD_HY, cx + 42, cy + M1_PAD_HY),
                (cx - M1_PAD_HX, cy - 31, cx + M1_PAD_HX, cy + 31),
                (cx - M1_PAD_HX, cy - 38, cx + M1_PAD_HX, cy + M1_PAD_HY),
                (cx - M1_PAD_HX, cy - M1_PAD_HY, cx + M1_PAD_HX, cy + 38),
                # Narrower vertical bar if tight horizontally
                (cx - 29, cy - 42, cx + 29, cy + 23),
                (cx - 29, cy - 23, cx + 29, cy + 42),
            ]
            ok_stretch = False
            for cand in cands:
                if cand[1] < 48 + M1_SPC or cand[3] > 496 - M1_SPC or cand[0] < 24 or cand[2] > W - 24:
                    continue
                if not any(rects_close(cand, o, M1_SPC) for o in others):
                    routed_m1[net].append(cand)
                    kept_big += 1
                    ok_stretch = True
                    break
            if not ok_stretch:
                raise RuntimeError(f"Cannot satisfy m1.6 min area on {cell.name} net={net} rect={r0}")

    # Commit all routed shapes & remove pruned pads
    for vr in pruned_vias:
        if vr in lay.shapes["viali"]:
            lay.shapes["viali"].remove(vr)
    for pr in pruned_m1:
        if pr in lay.shapes["metal1"]:
            lay.shapes["metal1"].remove(pr)

    # Single-pass bounded auto-healer for tiny same-net li1 (<34u) or m1 (<28u) notches
    for layer_key, spc, net_base, net_routed in (
        ("locali", LI_SPC, base_li, routed_li),
        ("metal1", M1_SPC, base_m1, routed_m1),
    ):
        for net in nets_list:
            others = [r for on, rl in net_base.items() if on != net for r in rl] + [
                r for on, rl in net_routed.items() if on != net for r in rl
            ]
            mine = list(net_base.get(net, [])) + list(net_routed.get(net, []))
            added: List[Rect] = []
            for i in range(len(mine)):
                for j in range(i + 1, len(mine)):
                    a, b = mine[i], mine[j]
                    if not rects_notch(a, b, spc):
                        continue
                    ox0, ox1 = max(a[0], b[0]), min(a[2], b[2])
                    oy0, oy1 = max(a[1], b[1]), min(a[3], b[3])
                    if oy1 > oy0:
                        bx0, bx1 = min(a[2], b[2]), max(a[0], b[0])
                        br = (bx0, oy0, bx1, oy1)
                    elif ox1 > ox0:
                        by0, by1 = min(a[3], b[3]), max(a[1], b[1])
                        br = (ox0, by0, ox1, by1)
                    else:
                        br = (min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3]))
                    if br[2] > br[0] and br[3] > br[1] and not any(rects_close(br, o, spc) for o in others):
                        added.append(br)
            if added:
                net_routed.setdefault(net, []).extend(added)

    # Ensure every signal pin has at least one clean M1M2_PR (32x26u) pin-access landing pad
    # with >= 28u (0.140um) Euclidean clearance to all other met1 shapes (prevents DRT pin-access DRVs!)
    def _euclid_clear(r: Rect, others_list: List[Rect], spc: int) -> bool:
        s2 = spc * spc
        for o in others_list:
            dx = max(0, max(r[0] - o[2], o[0] - r[2]))
            dy = max(0, max(r[1] - o[3], o[1] - r[3]))
            if dx * dx + dy * dy < s2:
                return False
        return True

    for p in cell.inputs + cell.outputs:
        mine_m1 = base_m1.get(p, []) + routed_m1.get(p, [])
        others_m1 = all_m1_except(p) + [(0, -48, W, 48), (0, 496, W, 592)]
        has_access = False
        # Check if an on-grid met2 track OR pin centerline already supports a clean M1M2_PR via
        for r in mine_m1:
            rcx, rcy = (r[0] + r[2]) // 2, (r[1] + r[3]) // 2
            cand_xs = [46 + 92 * k for k in range(W // 92 + 1) if r[0] <= 46 + 92 * k <= r[2]]
            cand_xs.append(rcx)
            cand_ys = [34 + 68 * j for j in range(1, 8) if r[1] <= 34 + 68 * j <= r[3]]
            cand_ys.append(rcy)
            for vx in cand_xs:
                for vy in cand_ys:
                    for hx, hy in ((32, 26), (26, 32)):
                        vb = (vx - hx, vy - hy, vx + hx, vy + hy)
                        if _euclid_clear(vb, others_m1, M1_SPC):
                            has_access = True
                            break
                    if has_access:
                        break
                if has_access:
                    break
            if has_access:
                break
        if not has_access:
            # Find the cleanest nearby on-grid met2 track landing pad overlapping mine_m1!
            best_pad: Optional[Tuple[int, Rect]] = None
            for r in mine_m1:
                for k in range(1, W // 92):
                    vx = 46 + 92 * k
                    if not (r[0] - 20 <= vx <= r[2] + 20):
                        continue
                    for vy in range(max(78, r[1] - 20), min(466, r[3] + 20), 1):
                        vb = (vx - 32, vy - 26, vx + 32, vy + 26)
                        if not rects_close(vb, r, 1):
                            continue
                        if not _euclid_clear(vb, others_m1, M1_SPC + 1):
                            continue
                        # Avoid tiny < 28u same-net step with r if bottom/top nearly align, keeping even height
                        if abs(vb[1] - r[1]) <= 2:
                            ny1 = vb[3] + (1 if (vb[3] - r[1]) % 2 == 1 else 0)
                            vb = (vb[0], r[1], vb[2], ny1)
                            if not _euclid_clear(vb, others_m1, M1_SPC):
                                continue
                        # Prefer closest vy to met1 track (34 + 68*j)
                        dist_trk = min(abs(vy - (34 + 68 * j)) for j in range(1, 8))
                        if best_pad is None or dist_trk < best_pad[0]:
                            best_pad = (dist_trk, vb)
            if best_pad is not None:
                routed_m1.setdefault(p, []).append(best_pad[1])
                print(f"    [pin_access] Extended {cell.name}/{p} with clean M1M2 pad {best_pad[1]}", flush=True)

    total_vias = 0
    for net in nets_list:
        for r in routed_li.get(net, []):
            lay.shapes["locali"].append(r)
        for r in routed_m1.get(net, []):
            lay.shapes["metal1"].append(r)
        for vx, vy in routed_vias.get(net, []):
            lay.shapes["viali"].append((vx - 17, vy - 17, vx + 17, vy + 17))
            total_vias += 1

    for p in cell.inputs + cell.outputs:
        m1s = base_m1.get(p, []) + routed_m1.get(p, [])
        assert m1s, f"Signal pin {p} of {cell.name} has no metal1 geometry!"
        lay.pin_rects[p] = max(m1s, key=lambda r: (r[2] - r[0]) * (r[3] - r[1]))

    lay.routing_summary = {
        "nets": len(nets_list),
        "vias": total_vias,
        "width_um": round(W * UNIT_UM, 3),
        "height_um": round(CELL_H * UNIT_UM, 3),
        "area_um2": round(W * CELL_H * UNIT_UM * UNIT_UM, 4),
        "sites": n_sites,
        "transistors": lay.tx_count,
    }
    return lay


def emit_magic_tcl(lay: CellLayout, mag_dir: Path, lef_out: Path, gds_out: Path,
                   lvs_sp: Path, pex_sp: Path, tcl_out: Path) -> None:
    cmds = [
        "drc off",
        "snap internal",
        f"cellname rename (UNNAMED) {lay.name}",
    ]
    paint_order = [
        ("nwell", "nwell"),
        ("psubdiff", "psubdiff"),
        ("nsubdiff", "nsubdiff"),
        ("ndiff", "ndiff"),
        ("pdiff", "pdiff"),
        ("poly", "poly"),
        ("psubdiffcont", "psubdiffcont"),
        ("nsubdiffcont", "nsubdiffcont"),
        ("polycont", "polycont"),
        ("ndc", "ndc"),
        ("pdc", "pdc"),
        ("locali", "locali"),
        ("viali", "viali"),
        ("metal1", "metal1"),
    ]
    for key, magic_layer in paint_order:
        for (x0, y0, x1, y1) in lay.shapes[key]:
            cmds.append(f"box {x0} {y0} {x1} {y1}; paint {magic_layer}")

    pnum = 1
    for p in lay.pins_in:
        x0, y0, x1, y1 = lay.pin_rects[p]
        use = "clock" if p in lay.clocks else "signal"
        cmds.append(
            f"box {x0} {y0} {x1} {y1}; label {p} FreeSans 180 0 0 0 c metal1; "
            f"port make {pnum}; port use {use}; port class input"
        )
        pnum += 1
    for p in lay.pins_out:
        x0, y0, x1, y1 = lay.pin_rects[p]
        cmds.append(
            f"box {x0} {y0} {x1} {y1}; label {p} FreeSans 180 0 0 0 c metal1; "
            f"port make {pnum}; port use signal; port class output"
        )
        pnum += 1
    cmds.append(
        f"box 0 -48 {lay.width} 48; label VGND FreeSans 200 0 0 0 c metal1; "
        f"port make {pnum}; port use ground; port class bidirectional; port shape abutment"
    )
    pnum += 1
    cmds.append(
        f"box 0 496 {lay.width} 592; label VPWR FreeSans 200 0 0 0 c metal1; "
        f"port make {pnum}; port use power; port class bidirectional; port shape abutment"
    )

    cmds += [
        f'property FIXED_BBOX "0 0 {lay.width} {lay.height}"',
        "property LEFclass CORE",
        "property LEFsite unithd",
        'property LEFsymmetry "X Y"',
        # Save by bare cell name in cwd so Magic preserves exact cell name (and zero absolute paths in .ext/.spice!)
        f"save {lay.name}",
        "drc style drc(full)",
        "drc euclidean on",
        "drc on",
        "drc check",
        "drc catchup",
        "select top cell",
        'puts "=== DRC_WHY ==="',
        "drc why",
        'puts "=== DRC_COUNT ==="',
        "drc count total",
        "cif *hier write disable",
        f"gds write {gds_out}",
        f"lef write {lef_out}",
        "extract no all",
        "extract do local",
        "extract unique",
        "extract all",
        "ext2spice lvs",
        f"ext2spice -o {lvs_sp}",
        "ext2spice cthresh 0.01",
        f"ext2spice -o {pex_sp}",
        "quit -noprompt",
    ]
    tcl_out.write_text("\n".join(cmds) + "\n")


def run_netgen_lvs(cell_name: str, ext_spice: Path, sch_spice: Path, work: Path) -> Tuple[bool, str]:
    rpt = work / f"{cell_name}_lvs.rpt"
    ng_base = Path.home() / ".local/eda/netgen/usr/lib/netgen"
    ng_exec = ng_base / "tcl/netgenexec"
    ng_tcl = ng_base / "tcl/netgen.tcl"
    tcl = work / f"{cell_name}_netgen.tcl"
    if ng_exec.is_file() and ng_tcl.is_file():
        shim = work / "_netgen_local.tcl"
        shim.write_text(ng_tcl.read_text().replace(
            "load /usr/lib/netgen/tcl/tclnetgen.so",
            f"load {ng_base}/tcl/tclnetgen.so",
        ))
        tcl.write_text(f"""
set argv {{}}
set argc 0
source {shim}
set c1 [readnet spice {ext_spice}]
set c2 [readnet spice {sch_spice}]
lvs [list $c1 {cell_name}] [list $c2 {cell_name}] {NETGEN_SETUP} {rpt}
quit
""")
        cmd = [str(ng_exec), str(tcl)]
    else:
        ng_bin = resolve_bin("netgen")
        tcl.write_text(f"readnet spice {ext_spice} 1\nreadnet spice {sch_spice} 2\nlvs {{1 {cell_name}}} {{2 {cell_name}}} {NETGEN_SETUP} {rpt}\nquit\n")
        cmd = [str(ng_bin), "-batch", "source", str(tcl)]

    subprocess.run(cmd, cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    txt = rpt.read_text() if rpt.exists() else ""
    ok = (
        ("Circuits match uniquely." in txt)
        and ("Netlists do not match" not in txt)
        and ("Pin matching failed" not in txt)
        and ("(no matching pin)" not in txt)
    )
    return ok, txt


def _clean_lef_macro(blk: str) -> str:
    """Ensure clean OpenROAD-compatible LEF macro:
    - SYMMETRY X Y ;
    - Expose ONLY `met1` inside every PIN PORT (never `li1` or `mcon`, so DRT never drops
      unauthorized `mcon` vias onto internal `li1`!), while moving any stripped `li1`/`mcon`
      pin rectangles into `OBS` so DRT has 100% exact obstructions down to 5 nm.
    - Keep exact Magic OBS rectangles (no `-hide` pin bloat holes!) so DRT respects exact `met1.2`.
    """
    blk = blk.replace("SYMMETRY X Y R90 ;", "SYMMETRY X Y ;")
    out_lines: List[str] = []
    extra_obs: Dict[str, List[str]] = {"li1": [], "mcon": []}
    cur_pin: Optional[str] = None
    in_port = False
    cur_port_layer: Optional[str] = None
    for line in blk.splitlines():
        s = line.strip()
        m_pin = re.match(r"^PIN\s+(\S+)$", s)
        if m_pin:
            cur_pin = m_pin.group(1)
            in_port = False
            cur_port_layer = None
            out_lines.append(line)
            continue
        if cur_pin is not None and s == "PORT":
            in_port = True
            cur_port_layer = None
            out_lines.append(line)
            continue
        if in_port and s == "END":
            in_port = False
            cur_port_layer = None
            out_lines.append(line)
            continue
        if cur_pin is not None and s == f"END {cur_pin}":
            cur_pin = None
            in_port = False
            cur_port_layer = None
            out_lines.append(line)
            continue
        if in_port:
            m_lay = re.match(r"^LAYER\s+(\S+)\s*;$", s)
            if m_lay:
                cur_port_layer = m_lay.group(1)
                if cur_port_layer == "met1":
                    out_lines.append(line)
                continue
            if cur_port_layer == "met1":
                out_lines.append(line)
            elif cur_port_layer in extra_obs and s.startswith("RECT "):
                extra_obs[cur_port_layer].append("        " + s)
            continue
        if s == "OBS":
            out_lines.append(line)
            for lyr in ("li1", "mcon"):
                if extra_obs[lyr]:
                    out_lines.append(f"      LAYER {lyr} ;")
                    out_lines.extend(extra_obs[lyr])
                    extra_obs[lyr] = []
            continue
        out_lines.append(line)
    return "\n".join(out_lines)


def merge_lefs(cell_lefs: List[Path], out_lef: Path) -> None:
    header = [
        "VERSION 5.7 ;",
        "  NOWIREEXTENSIONATPIN ON ;",
        '  DIVIDERCHAR "/" ;',
        '  BUSBITCHARS "[]" ;',
        "",
    ]
    macros: List[str] = []
    for lf in cell_lefs:
        txt = lf.read_text()
        m = re.search(r"^(MACRO\s+(\S+).*?^END\s+\2\b)", txt, re.S | re.M)
        if not m:
            raise RuntimeError(f"No complete MACRO block found in {lf}")
        macros.append(_clean_lef_macro(m.group(1)))
    out_lef.parent.mkdir(parents=True, exist_ok=True)
    out_lef.write_text("\n".join(header) + "\n\n".join(macros) + "\n\nEND LIBRARY\n")


def merge_gds(mag_dir: Path, cell_names: List[str], out_gds: Path, work: Path) -> None:
    tcl = work / "merge_gds.tcl"
    cmds = [
        "drc off",
        "snap internal",
        f"addpath {mag_dir}",
        "cellname rename (UNNAMED) sky130_ck_hs_lib",
    ]
    x_off = 0
    for cn in cell_names:
        cmds += [
            f"box {x_off} 0 {x_off} 0",
            f"getcell {cn} child 0 0",
        ]
        x_off += 6000
    cmds += [
        f"gds write {out_gds}",
        "quit -noprompt",
    ]
    tcl.write_text("\n".join(cmds) + "\n")
    out_gds.parent.mkdir(parents=True, exist_ok=True)
    p = subprocess.run([str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl)],
                       cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    if p.returncode != 0 or not out_gds.exists():
        raise RuntimeError(f"GDS merge failed:\n{p.stdout[-1000:]}\n{p.stderr[-500:]}")


def check_abutment_drc(mag_dir: Path, lays: List[CellLayout], work: Path) -> Tuple[int, str]:
    tcl = work / "abutment_drc.tcl"
    cmds = [
        "drc off",
        "snap internal",
        f"addpath {mag_dir}",
        f"addpath {SC_HD_MAG}",
        "cellname rename (UNNAMED) abutment_check",
    ]
    y_off = 0
    for lay in lays:
        cmds += [
            f"box 0 {y_off} 0 {y_off}",
            "getcell sky130_fd_sc_hd__inv_2 child 0 0",
            f"box 276 {y_off} 276 {y_off}",
            f"getcell {lay.name} child 0 0",
            f"box {276 + lay.width} {y_off} {276 + lay.width} {y_off}",
            "getcell sky130_fd_sc_hd__inv_2 child 0 0",
        ]
        y_off += 1088
    cmds += [
        "drc style drc(full)",
        "drc euclidean on",
        "drc on",
        "drc check",
        "drc catchup",
        "select top cell",
        'puts "=== ABUT_DRC_WHY ==="',
        "drc why",
        'puts "=== ABUT_DRC_COUNT ==="',
        "drc count total",
        "quit -noprompt",
    ]
    tcl.write_text("\n".join(cmds) + "\n")
    p = subprocess.run([str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl)],
                       cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=180)
    out = p.stdout + "\n" + p.stderr
    m = re.search(r"Total DRC errors found:\s*(\d+)", out)
    cnt = int(m.group(1)) if m else -1
    return cnt, out


def main() -> int:
    for d in (WORK, MAG_DIR, LEF_DIR, GDS_DIR, SPICE_DIR, PEX_DIR):
        d.mkdir(parents=True, exist_ok=True)
    for f in WORK.glob("*.ext"):
        f.unlink()

    cells = define_cells()
    sch_spice = SPICE_DIR / "sky130_ck_hs.spice"
    emit_schematic_spice(cells, sch_spice)
    print(f"[build_layout] Emitted schematic SPICE -> {sch_spice.relative_to(REPO)}", flush=True)

    lays: List[CellLayout] = []
    cell_lefs: List[Path] = []
    geom_report: Dict[str, Any] = {}
    all_ok = True

    for cell in cells:
        print(f"\n=== Building {cell.name} ===", flush=True)
        lay = build_cell_layout(cell)
        lays.append(lay)
        cwork = WORK / f"cell_{cell.name}"
        cwork.mkdir(parents=True, exist_ok=True)
        for old_ext in cwork.glob("*.ext"):
            old_ext.unlink()

        lef_one = cwork / f"{cell.name}.lef"
        gds_one = cwork / f"{cell.name}.gds"
        lvs_sp = cwork / f"{cell.name}_lvs.spice"
        pex_sp = PEX_DIR / f"{cell.name}_pex.spice"
        tcl_one = cwork / f"{cell.name}_build.tcl"

        emit_magic_tcl(lay, MAG_DIR, lef_one, gds_one, lvs_sp, pex_sp, tcl_one)
        p = subprocess.run([str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl_one)],
                           cwd=cwork, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=180)
        (cwork / "magic.log").write_text(p.stdout + "\n--- STDERR ---\n" + p.stderr)
        if (cwork / f"{cell.name}.mag").exists():
            shutil.copy2(cwork / f"{cell.name}.mag", MAG_DIR / f"{cell.name}.mag")
        m = re.search(r"Total DRC errors found:\s*(\d+)", p.stdout + p.stderr)
        drc_cnt = int(m.group(1)) if m else -1
        why_m = re.search(r"=== DRC_WHY ===\n(.*?)=== DRC_COUNT ===", p.stdout, re.S)
        why_txt = why_m.group(1).strip() if why_m else ""

        lvs_ok, lvs_txt = run_netgen_lvs(cell.name, lvs_sp, sch_spice, cwork)
        info = dict(lay.routing_summary)
        info["magic_drc_total"] = drc_cnt
        info["netgen_lvs"] = "MATCH" if lvs_ok else "MISMATCH"
        info["pex_spice"] = pex_sp.relative_to(REPO).as_posix()
        info["mag_file"] = (MAG_DIR / f"{cell.name}.mag").relative_to(REPO).as_posix()
        info["shapes"] = {k: v for k, v in lay.shapes.items() if v}
        info["pin_rects"] = lay.pin_rects
        info["width_u"] = lay.width
        info["height_u"] = lay.height
        geom_report[cell.name] = info

        print(f"  Size: {info['width_um']:.3f} x {info['height_um']:.3f} um ({info['sites']} sites, {info['area_um2']:.4f} um^2, {info['transistors']} FETs)", flush=True)
        print(f"  Magic drc(full): {drc_cnt}  |  Netgen LVS: {info['netgen_lvs']}", flush=True)
        if drc_cnt != 0:
            print(f"  [DRC WHY]:\n{why_txt}", flush=True)
            all_ok = False
        if not lvs_ok:
            print("  [LVS FAIL tail]:\n" + "\n".join(lvs_txt.splitlines()[-30:]), flush=True)
            all_ok = False
        cell_lefs.append(lef_one)

    merged_lef = LEF_DIR / "sky130_ck_hs.lef"
    merge_lefs(cell_lefs, merged_lef)
    merged_gds = GDS_DIR / "sky130_ck_hs.gds"
    merge_gds(MAG_DIR, [c.name for c in cells], merged_gds, WORK)
    print(f"\n[build_layout] Merged LEF -> {merged_lef.relative_to(REPO)}", flush=True)
    print(f"[build_layout] Merged GDS -> {merged_gds.relative_to(REPO)}", flush=True)

    abut_cnt, abut_out = check_abutment_drc(MAG_DIR, lays, WORK)
    (WORK / "abutment_drc.log").write_text(abut_out)
    print(f"[build_layout] Row abutment DRC next to sky130_fd_sc_hd__inv_2: {abut_cnt}", flush=True)
    if abut_cnt != 0:
        why_m = re.search(r"=== ABUT_DRC_WHY ===\n(.*?)=== ABUT_DRC_COUNT ===", abut_out, re.S)
        print("  [ABUT DRC WHY]:\n" + (why_m.group(1).strip() if why_m else abut_out[-800:]), flush=True)
        all_ok = False

    (WORK / "layout_geometry.json").write_text(json.dumps(geom_report, indent=2) + "\n")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
