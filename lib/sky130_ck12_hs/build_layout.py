#!/usr/bin/env python3
"""Deterministic SKY130A 12-Track (`SITE unit`, 0.48 x 3.33 um) Custom Standard Cell Layout,
SPICE, LEF, GDS & Magic DRC / Abutment / Netgen LVS Builder.

Generates the `sky130_ck12_hs` 12-track high-speed custom cell pack directly compatible with
`sky130_fd_sc_hs` (tapless 4-PG-pin VPWR/VGND/VPB/VNB architecture, pfet_01v8 + nfet_01v8_lvt,
L = 0.15 um, split-poly dual-gate columns, <= 28 unit sites wide to fit tapcell -distance 14):
  1. sky130_ck12_buf_16     : Skewed 2-stage 16x high-drive buffer (A -> X)
  2. sky130_ck12_dfxtp_fast : Fast TG master-slave DFF w/ decoupled 4x Q (CLK, D -> Q)
  3. sky130_ck12_dfrtp_fast : Fast async active-low reset TG DFF w/ 4x Q (CLK, D, RESET_B -> Q)
  4. sky130_ck12_dfstp_fast : Fast async active-low set TG DFF w/ 4x Q (CLK, D, SET_B -> Q)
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
import time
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
SITE_W = 96             # 0.480 um (SKY130A `SITE unit`)
CELL_H = 666            # 3.330 um (12-track sky130_fd_sc_hs height)
GATE_L = 30             # 0.150 um
COL_PITCH = 92          # 0.460 um (contacted same-gate pitch, matching sky130_fd_sc_hs)
DIFF_GATE_PITCH = 148   # 0.740 um (adjacent different-gate pitch opening clean vertical li1+m1 escape!)
BREAK_GAP = 100         # 0.500 um (opens clean vertical routing chute between blocks)

# 7 mathematically DRC-clean routing rows for split-poly 12-track cells:
#   Row 0: y=94   — Bottom m1 wire highway (m1 wire 80..108: 31u to VGND 49, 35u to Row 1 pad 143)
#   Row 1: y=166  — NMOS diff contact terminal + li1/m1/via row (pad 143..189)
#   Row 2: y=240  — LOWER polycont row (n_gate & shared gate! polycont 223..257, poly pad 213..267)
#   Row 3: y=338  — UPPER polycont row (split p_gate! polycont 321..355, poly pad 311..365 -> 44u > 42u poly.2!)
#   Row 4: y=412  — Upper-mid li1/m1/via highway (pad 389..435)
#   Row 5: y=486  — PMOS diff contact terminal + li1/m1/via row (pad 463..509)
#   Row 6: y=560  — Top li1/m1/via highway (pad 537..583 -> 34u > 28u m1.2 to VPWR 617!)
M1_TRACKS = [94, 166, 240, 338, 412, 486, 560]
VIA_VALID_YS = {166, 240, 338, 412, 486, 560}
M1_VALID_YS = set(M1_TRACKS)
LI_HORIZ_YS = {166, 240, 338, 412, 486, 560}
LI_VERT_YS = {166, 240, 338, 412, 486, 560}
VIA_Y_POLY_N = 240   # Lower polycont (shared gate or NMOS split gate)
VIA_Y_POLY_P = 338   # Upper polycont (PMOS split gate when p_gate != n_gate)

# Power rail & well exact coordinates (matching sky130_fd_sc_hs__inv_2.mag to 5 nm!)
VGND_M1_Y0, VGND_M1_Y1 = -49, 49
VPWR_M1_Y0, VPWR_M1_Y1 = 617, 715
VGND_LI_Y0, VGND_LI_Y1 = -17, 17
VPWR_LI_Y0, VPWR_LI_Y1 = 649, 683
NWELL_Y0, NWELL_Y1 = 332, 704
PWELL_Y0, PWELL_Y1 = 0, 248

# Active diffusion vertical anchors (100% DRC-safe against split polyconts at 240 & 338!):
#   PDIFF_TOP = 604: max pw=200 => pdiff bottom=404 (404 - 355 = 49u > 47u licon.9+psdm.5a!)
#   (For non-split-poly cells like buf_16, pw up to 224 => pdiff bottom=380, 123u above lower polycont 257!)
#   NDIFF_BOT = 54:  max nw=132 => ndiff top=186 (223 - 186 = 37u -> use nw=128 => top=182, 41u > 38u licon.14!)
PDIFF_TOP = 604
NDIFF_BOT = 54

# Exact SKY130A drc(full) clearance constants (5 nm units)
LI_W = 34       # 0.170 um (li.1)
LI_SPC = 34     # 0.170 um (li.3)
LI_AREA = 2300  # 0.0575 um^2 (> 0.0561 um^2 li.6)
M1_W = 28       # 0.140 um (m1.1)
M1_SPC = 28     # 0.140 um (m1.2)
M1_AREA = 3400  # 0.0850 um^2 (> 0.0830 um^2 m1.6)
VIA_SZ = 34     # 0.170 um (mcon.1)
VIA_SPC = 38    # 0.190 um (mcon.2)
M1_PAD_HX = 29  # 58u wide (12u X-ovl >= 60 nm met1.4)
M1_PAD_HY = 23  # 46u tall (6u Y-ovl >= 30 nm met1.4)

Rect = Tuple[int, int, int, int]  # (x0, y0, x1, y1)


def resolve_pdk() -> Path:
    candidates: List[Optional[str]] = [
        os.environ.get("PDK_ROOT"),
        "/opt/eda_pdk/sky130A",
        str(Path.home() / ".volare/sky130A"),
    ]
    for cand in candidates:
        if not cand:
            continue
        p = Path(cand)
        if (p / "sky130A/libs.ref/sky130_fd_sc_hs").is_dir():
            return p / "sky130A"
        if (p / "libs.ref/sky130_fd_sc_hs").is_dir():
            return p
    raise FileNotFoundError("Cannot locate SKY130A PDK containing libs.ref/sky130_fd_sc_hs")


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
SC_HS_MAG = PDK / "libs.ref/sky130_fd_sc_hs/mag"
MAGIC = resolve_bin("magic", [Path.home() / ".local/bin", Path(os.environ.get("EDA_PNR_BIN", "/opt/eda_pnr/envs/pnr/bin"))])


@dataclass
class ColSpec:
    p_gate: Optional[str]
    p_l: Optional[str]
    p_r: Optional[str]
    n_l: Optional[str]
    n_r: Optional[str]
    n_gate: Optional[str] = None  # If None, defaults to p_gate (shared vertical poly!)
    pw: int = 200
    nw: int = 128

    def __post_init__(self) -> None:
        if self.n_gate is None:
            self.n_gate = self.p_gate
        if self.p_l is None:
            self.p_gate = None
        if self.n_l is None:
            self.n_gate = None

    @property
    def is_split(self) -> bool:
        return (self.p_gate is not None and self.n_gate is not None and self.p_gate != self.n_gate)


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


def make_chain(
    gates: List[str],
    p_sd: List[Optional[str]],
    n_sd: List[Optional[str]],
    pw: int = 200,
    nw: int = 128,
) -> BlockSpec:
    assert len(p_sd) == len(gates) + 1 and len(n_sd) == len(gates) + 1
    cols = []
    for i, g in enumerate(gates):
        pl = p_sd[i] if (p_sd[i] is not None and p_sd[i + 1] is not None) else None
        pr = p_sd[i + 1] if pl is not None else None
        nl = n_sd[i] if (n_sd[i] is not None and n_sd[i + 1] is not None) else None
        nr = n_sd[i + 1] if nl is not None else None
        cols.append(ColSpec(p_gate=g, p_l=pl, p_r=pr, n_l=nl, n_r=nr, n_gate=g, pw=pw, nw=nw))
    return BlockSpec(cols=cols)


def define_cells() -> List[CellSpec]:
    cells: List[CellSpec] = []

    # 1. sky130_ck12_buf_16: Skewed 2-stage 16x high-drive buffer (A -> ab -> X)
    #    No split poly => full pw=224 (1.12 um) & nw=128 (0.68 um)!
    #    Stage 1: 6x PMOS (1.04 um) + 4x LVT NMOS (0.56 um) => Cin <= 11.2 fF!
    #    Stage 2: 14x PMOS (1.12 um) + 10x LVT NMOS (0.68 um) => TT delay ~0.095 ns @ 80ps/40fF!
    #    Width: 22 unit sites = 10.56 um (35.16 um^2 — IDENTICAL area to sky130_fd_sc_hs__buf_16!)
    s2_p_sd: List[Optional[str]] = ["VPWR" if i % 2 == 0 else "X" for i in range(15)]
    s2_n_sd: List[Optional[str]] = [None, None] + ["VGND" if i % 2 == 0 else "X" for i in range(11)] + [None, None]
    cells.append(CellSpec(
        name="sky130_ck12_buf_16",
        inputs=["A"],
        outputs=["X"],
        clocks=[],
        blocks=[
            make_chain(
                ["A"] * 6,
                ["VPWR", "ab", "VPWR", "ab", "VPWR", "ab", "VPWR"],
                [None, "VGND", "ab", "VGND", "ab", "VGND", None],
                pw=208, nw=112,
            ),
            make_chain(["ab"] * 14, s2_p_sd, s2_n_sd, pw=224, nw=128),
        ],
    ))

    # 2. sky130_ck12_dfxtp_fast: Compact split-poly fast TG Master-Slave DFF w/ decoupled 4x Q
    #    18 cols total, fits cleanly <= 26 unit sites (<= 12.48 um, inside tapcell -distance 14!)
    cells.append(CellSpec(
        name="sky130_ck12_dfxtp_fast",
        inputs=["CLK", "D"],
        outputs=["Q"],
        clocks=["CLK"],
        blocks=[
            # Master TG1 (1 split-poly col: P=clki, N=clkb, D -> m1)
            BlockSpec(cols=[
                ColSpec("clki", "D", "m1", "D", "m1", n_gate="clkb", pw=200, nw=128),
            ]),
            # Master forward inv (3x PMOS / 2x LVT NMOS: m1 -> m2)
            make_chain(
                ["m1", "m1", "m1"],
                ["m2", "VPWR", "m2", "VPWR"],
                ["VGND", "m2", "VGND", None],
                pw=200, nw=128,
            ),
            # Master keeper (2 cols w/ split-poly: m2 -> mkp/mkn -> m1)
            BlockSpec(cols=[
                ColSpec("m2",   "VPWR", "mkp", "VGND", "mkn", n_gate="m2",   pw=84, nw=84),
                ColSpec("clkb", "mkp",  "m1",  "mkn",  "m1",  n_gate="clki", pw=84, nw=84),
            ]),
            # Clock buffer (2x + 2x: CLK -> clkb -> clki)
            make_chain(
                ["CLK", "CLK", "clkb", "clkb"],
                ["VPWR", "clkb", "VPWR", "clki", "VPWR"],
                ["VGND", "clkb", "VGND", "clki", "VGND"],
                pw=200, nw=128,
            ),
            # Slave TG2 (2 split-poly cols = 2x TG: P=clkb, N=clki, m2 -> s1)
            BlockSpec(cols=[
                ColSpec("clkb", "m2", "s1", "m2", "s1", n_gate="clki", pw=200, nw=128),
                ColSpec("clkb", "s1", "m2", "s1", "m2", n_gate="clki", pw=200, nw=128),
            ]),
            # Slave feedback inv + Slave keeper (3 cols w/ split-poly!)
            BlockSpec(cols=[
                ColSpec("s1",   "s2",   "VPWR", "s2",   "VGND", n_gate="s1",   pw=84, nw=84),
                ColSpec("s2",   "VPWR", "skp",  "VGND", "skn",  n_gate="s2",   pw=84, nw=84),
                ColSpec("clki", "skp",  "s1",   "skn",  "s1",   n_gate="clkb", pw=84, nw=84),
            ]),
            # Output 4x inverter (s1 -> Q)
            make_chain(
                ["s1", "s1", "s1", "s1"],
                ["VPWR", "Q", "VPWR", "Q", "VPWR"],
                ["VGND", "Q", "VGND", "Q", "VGND"],
                pw=200, nw=128,
            ),
        ],
    ))

    # 3. sky130_ck12_dfrtp_fast: Compact split-poly async active-low reset TG DFF w/ 4x Q
    #    20 cols total, <= 28 unit sites (<= 13.44 um, <= sky130_fd_sc_hs__dfrtp_4 width!)
    cells.append(CellSpec(
        name="sky130_ck12_dfrtp_fast",
        inputs=["CLK", "D", "RESET_B"],
        outputs=["Q"],
        clocks=["CLK"],
        blocks=[
            # Master TG1 (1 split-poly col)
            BlockSpec(cols=[
                ColSpec("clki", "D", "m1", "D", "m1", n_gate="clkb", pw=200, nw=128),
            ]),
            # Master 2x NAND2 (m1, RESET_B -> m2): 100% contiguous pdiff & ndiff!
            BlockSpec(cols=[
                ColSpec("m1",      "VPWR", "m2",   "m2",    "mn_r0", n_gate="m1",      pw=200, nw=128),
                ColSpec("RESET_B", "m2",   "VPWR", "mn_r0", "VGND",  n_gate="RESET_B", pw=200, nw=128),
                ColSpec("RESET_B", "VPWR", "m2",   "VGND",  "mn_r1", n_gate="RESET_B", pw=200, nw=128),
                ColSpec("m1",      "m2",   "VPWR", "mn_r1", "m2",    n_gate="m1",      pw=200, nw=128),
            ]),
            # Master keeper (2 cols w/ split-poly)
            BlockSpec(cols=[
                ColSpec("m2",   "VPWR", "mkp", "VGND", "mkn", n_gate="m2",   pw=84, nw=84),
                ColSpec("clkb", "mkp",  "m1",  "mkn",  "m1",  n_gate="clki", pw=84, nw=84),
            ]),
            # Clock buffer (2x + 2x)
            make_chain(
                ["CLK", "CLK", "clkb", "clkb"],
                ["VPWR", "clkb", "VPWR", "clki", "VPWR"],
                ["VGND", "clkb", "VGND", "clki", "VGND"],
                pw=200, nw=128,
            ),
            # Slave TG2 (2x planar: m2 on outsides, s1 center w/ zero polycont on Col 1!)
            BlockSpec(cols=[
                ColSpec("clkb", "m2", "s1", "m2", "s1", n_gate="clki", pw=200, nw=128),
                ColSpec("clkb", "s1", "m2", "s1", "m2", n_gate="clki", pw=200, nw=128),
            ]),
            # Slave RESET_B strong PMOS pull-up on s1 (RESET_B=0 => s1=1 => Q=0)
            BlockSpec(cols=[
                ColSpec("RESET_B", "VPWR", "s1", None, None, n_gate=None, pw=200, nw=128),
            ]),
            # Slave feedback inv + Slave keeper w/ series RESET_B NMOS cutoff
            BlockSpec(cols=[
                ColSpec("s1",      "s2",   "VPWR",  "s2",    "VGND",  n_gate="s1",      pw=84, nw=84),
                ColSpec(None,      None,   None,    "VGND",  "skn_r", n_gate="RESET_B", pw=84, nw=84),
                ColSpec("s2",      "VPWR", "skp",   "skn_r", "skn",   n_gate="s2",      pw=84, nw=84),
                ColSpec("clki",    "skp",  "s1",    "skn",   "s1",    n_gate="clkb",    pw=84, nw=84),
            ]),
            # Output 4x inverter (s1 -> Q)
            make_chain(
                ["s1", "s1", "s1", "s1"],
                ["VPWR", "Q", "VPWR", "Q", "VPWR"],
                ["VGND", "Q", "VGND", "Q", "VGND"],
                pw=200, nw=128,
            ),
        ],
    ))

    # 4. sky130_ck12_dfstp_fast: Compact split-poly async active-low set TG DFF w/ 4x Q
    #    Merged SET_B inv w/ Clk buf (shared VPWR/VGND!) + merged sethi pulldown w/ Slave TG2 (shared s1!)
    #    23 cols total, <= 28 unit sites (<= 13.44 um, fits tapcell -distance 14!)
    cells.append(CellSpec(
        name="sky130_ck12_dfstp_fast",
        inputs=["CLK", "D", "SET_B"],
        outputs=["Q"],
        clocks=["CLK"],
        blocks=[
            # Master TG1 (1 split-poly col)
            BlockSpec(cols=[
                ColSpec("clki", "D", "m1", "D", "m1", n_gate="clkb", pw=200, nw=128),
            ]),
            # Master 3p/2n NOR2 (m1, sethi -> m2): 3 parallel series PMOS stacks (zero internal contacts!)
            BlockSpec(cols=[
                ColSpec("m1",    "m2",    "mp_s0", "VGND", "m2",   n_gate="m1",    pw=200, nw=128),
                ColSpec("sethi", "mp_s0", "VPWR",  "m2",   "VGND", n_gate="sethi", pw=200, nw=128),
                ColSpec("sethi", "VPWR",  "mp_s1", None,   None,   n_gate=None,    pw=200, nw=128),
                ColSpec("m1",    "mp_s1", "m2",    "VGND", "m2",   n_gate="m1",    pw=200, nw=128),
                ColSpec("m1",    "m2",    "mp_s2", None,   None,   n_gate=None,    pw=200, nw=128),
                ColSpec("sethi", "mp_s2", "VPWR",  None,   None,   n_gate=None,    pw=200, nw=128),
            ]),
            # Master keeper (2 cols w/ split-poly)
            BlockSpec(cols=[
                ColSpec("m2",   "VPWR", "mkp", "VGND", "mkn", n_gate="m2",   pw=84, nw=84),
                ColSpec("clkb", "mkp",  "m1",  "mkn",  "m1",  n_gate="clki", pw=84, nw=84),
            ]),
            # Clock buffer (2x + 2x) + merged 1x SET_B->sethi inv sharing VPWR/VGND (5 cols, zero break!)
            make_chain(
                ["CLK", "CLK", "clkb", "clkb", "SET_B"],
                ["VPWR", "clkb", "VPWR", "clki", "VPWR", "sethi"],
                ["VGND", "clkb", "VGND", "clki", "VGND", "sethi"],
                pw=200, nw=128,
            ),
            # Slave TG2 (2x planar: m2 on outsides, s1 center w/ zero polycont on Col 1!)
            BlockSpec(cols=[
                ColSpec("clkb", "m2", "s1", "m2", "s1", n_gate="clki", pw=200, nw=128),
                ColSpec("clkb", "s1", "m2", "s1", "m2", n_gate="clki", pw=200, nw=128),
            ]),
            # Slave sethi strong LVT NMOS pulldown on s1 (sethi=1 => s1=0 => Q=1)
            BlockSpec(cols=[
                ColSpec(None, None, None, "VGND", "s1", n_gate="sethi", pw=200, nw=128),
            ]),
            # Slave feedback inv + Slave keeper w/ series sethi PMOS cutoff
            BlockSpec(cols=[
                ColSpec("s1",    "s2",    "VPWR",  "s2",   "VGND", n_gate="s1",   pw=84, nw=84),
                ColSpec("sethi", "VPWR",  "skp_s", None,   None,   n_gate=None,   pw=84, nw=84),
                ColSpec("s2",    "skp_s", "skp",   "VGND", "skn",  n_gate="s2",   pw=84, nw=84),
                ColSpec("clki",  "skp",   "s1",    "skn",  "s1",   n_gate="clkb", pw=84, nw=84),
            ]),
            # Output 4x inverter (s1 -> Q)
            make_chain(
                ["s1", "s1", "s1", "s1"],
                ["VPWR", "Q", "VPWR", "Q", "VPWR"],
                ["VGND", "Q", "VGND", "Q", "VGND"],
                pw=200, nw=128,
            ),
        ],
    ))

    return cells


def emit_schematic_spice(cells: List[CellSpec], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    lines = [
        "* CoreKernel-O2 SKY130A 12-Track High-Speed Custom Standard Cell Library (sky130_ck12_hs)",
        "* Tapless 4-PG-pin (VPWR/VGND/VPB/VNB) architecture matching sky130_fd_sc_hs,",
        "* Real SKY130A BSIM4 transistors: pfet_01v8 + nfet_01v8_lvt (L=0.15 um).",
        "",
    ]
    for cell in cells:
        ports = sorted(cell.inputs + cell.outputs + ["VGND", "VNB", "VPB", "VPWR"])
        lines.append(f".subckt {cell.name} {' '.join(ports)}")
        idx = 0
        for blk in cell.blocks:
            for col in blk.cols:
                if col.p_l is not None and col.p_r is not None:
                    assert col.p_gate is not None
                    wf = col.pw * UNIT_UM
                    ad = 0.28 * wf
                    pd = 2 * 0.28 + 2 * wf
                    lines.append(
                        f"X{idx} {col.p_l} {col.p_gate} {col.p_r} VPB sky130_fd_pr__pfet_01v8 "
                        f"w={wf:.3f} l=0.15 ad={ad:.4f} pd={pd:.3f} as={ad:.4f} ps={pd:.3f}"
                    )
                    idx += 1
                if col.n_l is not None and col.n_r is not None:
                    assert col.n_gate is not None
                    wf = col.nw * UNIT_UM
                    ad = 0.28 * wf
                    pd = 2 * 0.28 + 2 * wf
                    lines.append(
                        f"X{idx} {col.n_l} {col.n_gate} {col.n_r} VNB sky130_fd_pr__nfet_01v8_lvt "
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
    if a[0] >= b[2] + spc or b[0] >= a[2] + spc or a[1] >= b[3] + spc or b[1] >= a[3] + spc:
        return False
    dx = max(0, max(a[0] - b[2], b[0] - a[2]))
    dy = max(0, max(a[1] - b[3], b[1] - a[3]))
    if dx == 0 and dy == 0:
        return False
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
        "nwell": [], "pwell": [],
        "ndiff": [], "pdiff": [], "poly": [], "nfetlvt": [],
        "polycont": [], "ndc": [], "pdc": [],
        "locali": [], "viali": [], "metal1": [],
    })
    pin_rects: Dict[str, Rect] = field(default_factory=dict)
    tx_count: int = 0
    routing_summary: Dict[str, Any] = field(default_factory=dict)


def build_cell_layout(cell: CellSpec) -> CellLayout:
    # Step 1: Compact column placement (first gate at x=124 => opens a free left vertical routing chute at x=46!)
    x_cursor = 124
    col_x: List[List[int]] = []

    for b_idx, blk in enumerate(cell.blocks):
        if b_idx > 0:
            prev_diff_r = col_x[-1][-1] + 86
            x_cursor = prev_diff_r + BREAK_GAP + 56
        bx: List[int] = []
        for c_idx, col in enumerate(blk.cols):
            if c_idx > 0:
                prev = blk.cols[c_idx - 1]
                p_break = (prev.p_r is not None and col.p_l is not None and prev.p_r != col.p_l)
                n_break = (prev.n_r is not None and col.n_l is not None and prev.n_r != col.n_l)
                same_pg = (prev.p_gate == col.p_gate)
                same_ng = (prev.n_gate == col.n_gate)
                shared_sig = (
                    (prev.p_r not in (None, "VPWR", "VGND") and prev.p_r == col.p_l)
                    or (prev.n_r not in (None, "VPWR", "VGND") and prev.n_r == col.n_l)
                )
                if p_break or n_break:
                    x_cursor += 208
                elif not (same_pg and same_ng):
                    x_cursor += DIFF_GATE_PITCH
                elif shared_sig and prev.is_split:
                    # Open clean vertical chute for shared signal between split-poly TG fingers!
                    x_cursor += 148
                else:
                    x_cursor += COL_PITCH
            bx.append(x_cursor)
        col_x.append(bx)

    last_diff_r = col_x[-1][-1] + 86
    min_w = last_diff_r + 36
    n_sites = math.ceil(min_w / SITE_W) + cell.extra_right_sites
    W = n_sites * SITE_W

    lay = CellLayout(
        name=cell.name, width=W, height=CELL_H,
        pins_in=list(cell.inputs), pins_out=list(cell.outputs), clocks=list(cell.clocks),
    )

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
        # Always register terminals on li1 so metal1 remains wide open above polyconts;
        # PathFinder drops viali + m1 pads only where needed!
        terminals.setdefault(net, []).append(Terminal(net=net, x=x, y=y, layer="li1"))

    # Step 2: Wells (VPB/VNB) and Power Rails (VPWR/VGND) matching sky130_fd_sc_hs exactly
    lay.shapes["nwell"].append((-38, NWELL_Y0, W + 38, NWELL_Y1))
    lay.shapes["pwell"].append((0, PWELL_Y0, W, PWELL_Y1))
    add_base_li("VGND", (0, VGND_LI_Y0, W, VGND_LI_Y1))
    add_base_li("VPWR", (0, VPWR_LI_Y0, W, VPWR_LI_Y1))
    add_base_m1("VGND", (0, VGND_M1_Y0, W, VGND_M1_Y1))
    add_base_m1("VPWR", (0, VPWR_M1_Y0, W, VPWR_M1_Y1))
    for s in range(n_sites):
        vx_c = 48 + s * SITE_W
        add_base_via("VGND", vx_c, 0, add_pad=False)
        add_base_via("VPWR", vx_c, CELL_H, add_pad=False)

    # Step 3: Diffusions, LVT NMOS / SVT PMOS Gates (incl. split-poly!), Poly Contacts & Dual S/D Contacts
    net_usage: Dict[str, int] = {}
    for blk in cell.blocks:
        for col in blk.cols:
            if col.p_gate is not None:
                net_usage[col.p_gate] = net_usage.get(col.p_gate, 0) + 1
            if col.n_gate is not None and col.n_gate != col.p_gate:
                net_usage[col.n_gate] = net_usage.get(col.n_gate, 0) + 1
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
                w_u = blk.cols[seg_start].pw if is_p else blk.cols[seg_start].nw
                if is_p:
                    lay.shapes["pdiff"].append((diff_x0, PDIFF_TOP - w_u, diff_x1, PDIFF_TOP))
                else:
                    lay.shapes["ndiff"].append((diff_x0, NDIFF_BOT, diff_x1, NDIFF_BOT + w_u))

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
                        if w_u >= 160:
                            # Dual parallel pdc contacts (y=556..590 and y=484..518 => li1 bot 468, 39u > 34u to Row 4 412!)
                            lay.shapes["pdc"].append((cx - 17, 556, cx + 17, 590))
                            lay.shapes["pdc"].append((cx - 17, 484, cx + 17, 518))
                            if net == "VPWR":
                                add_base_li("VPWR", (cx - 17, 468, cx + 17, VPWR_LI_Y0))
                            else:
                                add_base_li(net, (cx - 17, 468, cx + 17, 606))
                                add_term(net, cx, 486)
                        else:
                            # Single pdc for weak keeper PMOS (w_u=84 => pdiff 520..604)
                            lay.shapes["pdc"].append((cx - 17, 556, cx + 17, 590))
                            if net == "VPWR":
                                add_base_li("VPWR", (cx - 17, 540, cx + 17, VPWR_LI_Y0))
                            else:
                                add_base_li(net, (cx - 17, 469, cx + 17, 606))
                                add_term(net, cx, 486)
                    else:
                        if w_u >= 126:
                            # Dual parallel ndc contacts (y=68..102 and y=136..170 => li1 top 186, 37u > 34u to Row 2 240!)
                            lay.shapes["ndc"].append((cx - 17, 68, cx + 17, 102))
                            lay.shapes["ndc"].append((cx - 17, 136, cx + 17, 170))
                            if net == "VGND":
                                add_base_li("VGND", (cx - 17, VGND_LI_Y1, cx + 17, 186))
                            else:
                                add_base_li(net, (cx - 17, 52, cx + 17, 186))
                                add_term(net, cx, 166)
                        else:
                            lay.shapes["ndc"].append((cx - 17, 68, cx + 17, 102))
                            if net == "VGND":
                                add_base_li("VGND", (cx - 17, VGND_LI_Y1, cx + 17, 118))
                            else:
                                add_base_li(net, (cx - 17, 52, cx + 17, 183))
                                add_term(net, cx, 166)

                seg_start = seg_end + 1

        # Paint poly gates, nfetlvt channels, and poly contacts (supporting BOTH shared and split-poly runs!)
        # For every column:
        #   - If p_gate == n_gate (or only n_gate): poly runs to Row 2 (VIA_Y_POLY_N = 246)
        #   - If only p_gate (no n_gate): poly runs to Row 3 (VIA_Y_POLY_P = 344) unless merged with shared run
        #   - If p_gate != n_gate (split!): upper poly stops at Row 3 (344), lower poly stops at Row 2 (246)!
        # Group horizontal poly jumpers separately on lower row (246) and upper row (344).
        lower_gate: List[Optional[str]] = []
        upper_gate: List[Optional[str]] = []
        for col in blk.cols:
            if col.is_split:
                lower_gate.append(col.n_gate)
                upper_gate.append(col.p_gate)
            else:
                # Non-split column (shared gate, NMOS-only, or PMOS-only): ALWAYS place polycont on lower row (240)!
                # Keeps upper row (338) strictly for split p_gate, and guarantees 123u+ clearance to pdiff!
                g = col.p_gate if col.p_gate is not None else col.n_gate
                lower_gate.append(g)
                upper_gate.append(None)

        # Paint vertical transistor poly bars & nfetlvt channels
        for k, col in enumerate(blk.cols):
            xg = bx[k]
            has_p = col.p_l is not None
            has_n = col.n_l is not None
            if has_p:
                lay.tx_count += 1
            if has_n:
                lay.tx_count += 1
                lay.shapes["nfetlvt"].append((xg, NDIFF_BOT, xg + GATE_L, NDIFF_BOT + col.nw))

            if col.is_split:
                # Separate lower NMOS poly (up to Row 2 pad top 273) & upper PMOS poly (down to Row 3 pad bot 317)!
                lay.shapes["poly"].append((xg, NDIFF_BOT - 26, xg + GATE_L, VIA_Y_POLY_N + 27))
                lay.shapes["poly"].append((xg, VIA_Y_POLY_P - 27, xg + GATE_L, PDIFF_TOP + 26))
            elif lower_gate[k] is not None:
                y0 = (NDIFF_BOT - 26) if has_n else (VIA_Y_POLY_N - 27)
                y1 = (PDIFF_TOP + 26) if has_p else (VIA_Y_POLY_N + 27)
                lay.shapes["poly"].append((xg, y0, xg + GATE_L, y1))
            elif upper_gate[k] is not None:
                lay.shapes["poly"].append((xg, VIA_Y_POLY_P - 27, xg + GATE_L, PDIFF_TOP + 26))

        # Paint horizontal poly jumpers & polyconts for both lower (246) and upper (344) rows
        for row_gates, py in ((lower_gate, VIA_Y_POLY_N), (upper_gate, VIA_Y_POLY_P)):
            c_idx = 0
            while c_idx < len(blk.cols):
                g_net = row_gates[c_idx]
                if g_net is None:
                    c_idx += 1
                    continue
                run_end = c_idx
                while (
                    run_end + 1 < len(blk.cols)
                    and row_gates[run_end + 1] == g_net
                    and bx[run_end + 1] - bx[run_end] <= DIFF_GATE_PITCH
                ):
                    run_end += 1

                xg0, xg1 = bx[c_idx], bx[run_end]
                if run_end > c_idx:
                    lay.shapes["poly"].append((xg0, py - 17, xg1 + GATE_L, py + 17))

                # Place polycont every 4 fingers for ultra-low gate RC on wide buffers
                for pk in range(c_idx, run_end + 1, 4):
                    xgp = bx[pk]
                    pc_cx = xgp + 15
                    # X-overlapped poly pad (16u X-enc, 10u Y-enc -> satisfies poly.5 AND 44u vertical poly.2!)
                    lay.shapes["poly"].append((pc_cx - 33, py - 27, pc_cx + 33, py + 27))
                    lay.shapes["polycont"].append((pc_cx - 17, py - 17, pc_cx + 17, py + 17))
                    add_base_li(g_net, (pc_cx - 34, py - 17, pc_cx + 34, py + 17))
                    add_term(g_net, pc_cx, py)
                c_idx = run_end + 1

    # Step 4: PathFinder Negotiated-Congestion 2-Layer A* Router across 7 DRC-clean rows!
    all_term_xs = {t.x for tlist in terminals.values() for t in tlist}
    x_min_route = 46
    x_max_route = W - 46
    grid_xs_set = set(all_term_xs)
    for x in range(x_min_route, x_max_route + 1, 48):
        grid_xs_set.add(x)
    for bx in col_x:
        for i, xg in enumerate(bx):
            if i > 0:
                grid_xs_set.add(xg + 15)
    for b_idx in range(len(col_x) - 1):
        mid = (col_x[b_idx][-1] + 86 + col_x[b_idx + 1][0] - 56) // 2
        grid_xs_set.add(mid)
    grid_xs = sorted(x for x in grid_xs_set if x_min_route <= x <= x_max_route)
    grid_ys = list(M1_TRACKS)
    x_to_i = {x: i for i, x in enumerate(grid_xs)}
    y_to_j = {y: j for j, y in enumerate(grid_ys)}
    nx, ny = len(grid_xs), len(grid_ys)

    def seg_rect(layer: int, ix0: int, iy0: int, ix1: int, iy1: int) -> Rect:
        x0, x1 = min(grid_xs[ix0], grid_xs[ix1]), max(grid_xs[ix0], grid_xs[ix1])
        y0, y1 = min(grid_ys[iy0], grid_ys[iy1]), max(grid_ys[iy0], grid_ys[iy1])
        hw = (LI_W // 2) if layer == 0 else (M1_W // 2)
        return (x0 - hw, y0 - hw, x1 + hw, y1 + hw)

    def hits_fixed_m1(net: str, r: Rect) -> bool:
        if r[1] < VGND_M1_Y1 + M1_SPC or r[3] > VPWR_M1_Y0 - M1_SPC or r[0] < 28 or r[2] > W - 28:
            return True
        for onet, rlist in base_m1.items():
            if onet == net:
                continue
            for o in rlist:
                if rects_close(r, o, M1_SPC):
                    return True
        return False

    def hits_fixed_li(net: str, r: Rect) -> bool:
        if r[1] < VGND_LI_Y1 + LI_SPC or r[3] > VPWR_LI_Y0 - LI_SPC or r[0] < 28 or r[2] > W - 28:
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

        self_vias: List[Rect] = [vr for (vr, _) in pre_term_pads.get(net, [])]

        def hits_self_via(
            cx: int,
            cy: int,
            u_node: Optional[Tuple[int, int, int]] = None,
            par_map: Optional[Dict[Tuple[int, int, int], Optional[Tuple[int, int, int]]]] = None,
        ) -> bool:
            vr = (cx - 17, cy - 17, cx + 17, cy + 17)
            for v in self_vias:
                if v == vr:
                    return False
                if rects_close(vr, v, VIA_SPC):
                    return True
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

        comps: List[Set[Tuple[int, int, int]]] = []
        for t in tlist:
            ix = x_to_i[t.x]
            iy = y_to_j[t.y]
            comps.append({(0, ix, iy), (1, ix, iy)} if t.layer == "m1" else {(0, ix, iy)})

        order = sorted(range(len(comps)), key=lambda i: tlist[i].x)
        connected: Set[Tuple[int, int, int]] = set(comps[order[0]])
        remaining = [comps[i] for i in order[1:]]

        while remaining:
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
                                    g_cost[v] = ng
                                    parent[v] = u
                                    heapq.heappush(pq, (ng + h(nix, iy), ng, v))
                        elif grid_ys[iy] in LI_HORIZ_YS:
                            if not hits_fixed_li(net, r):
                                pen = other_li_hits(net, r) * present_pen + hist_cost.get((0, nix, iy), 0)
                                ng = gc + step + 25 + pen
                                v = (0, nix, iy)
                                if ng < g_cost.get(v, 10**12):
                                    g_cost[v] = ng
                                    parent[v] = u
                                    heapq.heappush(pq, (ng + h(nix, iy), ng, v))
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
                                    g_cost[v] = ng
                                    parent[v] = u
                                    heapq.heappush(pq, (ng + h(ix, niy), ng, v))
                        else:
                            if not hits_fixed_m1(net, r):
                                pen = other_m1_hits(net, r) * present_pen + hist_cost.get((1, ix, niy), 0)
                                ng = gc + step + 15 + pen
                                v = (1, ix, niy)
                                if ng < g_cost.get(v, 10**12):
                                    g_cost[v] = ng
                                    parent[v] = u
                                    heapq.heappush(pq, (ng + h(ix, niy), ng, v))
                cx, cy = grid_xs[ix], grid_ys[iy]
                if not hits_fixed_via(net, cx, cy) and not hits_self_via(cx, cy, u, parent):
                    nlay = 1 - lay_u
                    pen = other_via_hits(net, cx, cy) * present_pen + hist_cost.get((nlay, ix, iy), 0)
                    ng = gc + 75 + pen
                    v = (nlay, ix, iy)
                    if ng < g_cost.get(v, 10**12):
                        g_cost[v] = ng
                        parent[v] = u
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

        if net in pin_set and not routed_m1[net] and not base_m1.get(net):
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
        bad_nets: Set[str] = set()
        bad_nodes: List[Tuple[int, int, int]] = []
        nlist = list(nets_list)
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

    t_route0 = time.time()
    converged = False
    for it in range(90):
        present_pen = 4000 + it * 2000
        if it == 0:
            for net in nets_list:
                route_one_net(net, present_pen)
        else:
            bad_nets, bad_nodes = find_conflicts()
            if it <= 10 or it % 5 == 0 or not bad_nets:
                print(f"    [pf it={it:2d} {time.time()-t_route0:4.1f}s] conflicts={len(bad_nets)} {sorted(bad_nets)[:6]}", flush=True)
            if not bad_nets:
                converged = True
                break
            if time.time() - t_route0 > 95.0:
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
        raise RuntimeError(f"PathFinder did not converge for {cell.name} (conflicting={sorted(bad_nets)})")

    # Step 5: Prune unused pre-placed polycont m1 pads & enforce m1.6 min area (>= 3400 u^2)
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
        used = [False] * len(net_m1_all)
        comps_m1: List[List[Rect]] = []
        for i in range(len(net_m1_all)):
            if used[i]:
                continue
            q = [i]
            used[i] = True
            comp = []
            while q:
                k = q.pop()
                comp.append(net_m1_all[k])
                for j in range(len(net_m1_all)):
                    if not used[j] and rects_close(net_m1_all[k], net_m1_all[j], 1):
                        used[j] = True
                        q.append(j)
            comps_m1.append(comp)

        others = all_m1_except(net)
        kept_big = sum(1 for c in comps_m1 if rect_union_area(c) >= M1_AREA)
        for comp in comps_m1:
            if rect_union_area(comp) >= M1_AREA:
                continue
            if len(comp) == 1 and comp[0] in pre_map and ((net not in pin_set) or kept_big > 0):
                pruned_vias.append(pre_map[comp[0]])
                pruned_m1.append(comp[0])
                if comp[0] in base_m1.get(net, []):
                    base_m1[net].remove(comp[0])
                continue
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
                (cx - 29, cy - 42, cx + 29, cy + 23),
                (cx - 29, cy - 23, cx + 29, cy + 42),
            ]
            ok_stretch = False
            for cand in cands:
                if cand[1] < VGND_M1_Y1 + M1_SPC or cand[3] > VPWR_M1_Y0 - M1_SPC or cand[0] < 28 or cand[2] > W - 28:
                    continue
                if not any(rects_close(cand, o, M1_SPC) for o in others):
                    routed_m1[net].append(cand)
                    kept_big += 1
                    ok_stretch = True
                    break
            if not ok_stretch:
                raise RuntimeError(f"Cannot satisfy m1.6 min area on {cell.name} net={net} rect={r0}")

    for vr in pruned_vias:
        if vr in lay.shapes["viali"]:
            lay.shapes["viali"].remove(vr)
    for pr in pruned_m1:
        if pr in lay.shapes["metal1"]:
            lay.shapes["metal1"].remove(pr)

    # Bounded same-net notch auto-healer for li1 (<34u) and m1 (<28u)
    for _, spc, net_base, net_routed in (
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
                        br = (min(a[2], b[2]), oy0, max(a[0], b[0]), oy1)
                    elif ox1 > ox0:
                        br = (ox0, min(a[3], b[3]), ox1, max(a[1], b[1]))
                    else:
                        br = (min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3]))
                    if br[2] > br[0] and br[3] > br[1] and not any(rects_close(br, o, spc) for o in others):
                        added.append(br)
            if added:
                net_routed.setdefault(net, []).extend(added)

    # Pin-access guarantee on exact sky130_fd_sc_hs met2 X (48+96*k) / met1 Y (37+74*j) grid!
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
        others_m1 = all_m1_except(p) + [(0, VGND_M1_Y0, W, VGND_M1_Y1), (0, VPWR_M1_Y0, W, VPWR_M1_Y1)]
        has_access = False
        for r in mine_m1:
            rcx, rcy = (r[0] + r[2]) // 2, (r[1] + r[3]) // 2
            cand_xs = [48 + 96 * k for k in range(W // 96 + 1) if r[0] <= 48 + 96 * k <= r[2]]
            cand_xs.append(rcx)
            cand_ys = [37 + 74 * j for j in range(1, 8) if r[1] <= 37 + 74 * j <= r[3]]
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
            best_pad: Optional[Tuple[int, Rect]] = None
            for r in mine_m1:
                for k in range(1, W // 96):
                    vx = 48 + 96 * k
                    if not (r[0] - 20 <= vx <= r[2] + 20):
                        continue
                    for vy in range(max(78, r[1] - 20), min(588, r[3] + 20), 1):
                        vb = (vx - 32, vy - 26, vx + 32, vy + 26)
                        if not rects_close(vb, r, 1):
                            continue
                        if not _euclid_clear(vb, others_m1, M1_SPC + 1):
                            continue
                        if abs(vb[1] - r[1]) <= 2:
                            ny1 = vb[3] + (1 if (vb[3] - r[1]) % 2 == 1 else 0)
                            vb = (vb[0], r[1], vb[2], ny1)
                            if not _euclid_clear(vb, others_m1, M1_SPC):
                                continue
                        dist_trk = min(abs(vy - (37 + 74 * j)) for j in range(1, 8))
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


def emit_magic_tcl(
    lay: CellLayout,
    lef_out: Path,
    gds_out: Path,
    lvs_sp: Path,
    pex_sp: Path,
    tcl_out: Path,
) -> None:
    cmds = [
        "drc off",
        "snap internal",
        f"cellname rename (UNNAMED) {lay.name}",
    ]
    paint_order = [
        ("nwell", "nwell"),
        ("pwell", "pwell"),
        ("ndiff", "ndiff"),
        ("pdiff", "pdiff"),
        ("poly", "poly"),
        ("nfetlvt", "nfetlvt"),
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
        f"box 0 {VGND_M1_Y0} {lay.width} {VGND_M1_Y1}; label VGND FreeSans 200 0 0 0 c metal1; "
        f"port make {pnum}; port use ground; port class bidirectional; port shape abutment"
    )
    pnum += 1
    cmds.append(
        f"box 0 {VPWR_M1_Y0} {lay.width} {VPWR_M1_Y1}; label VPWR FreeSans 200 0 0 0 c metal1; "
        f"port make {pnum}; port use power; port class bidirectional; port shape abutment"
    )
    pnum += 1
    cmds.append(
        f"box 0 0 {lay.width} 49; label VNB FreeSans 180 0 0 0 c pwell; "
        f"port make {pnum}; port use ground; port class bidirectional"
    )
    pnum += 1
    cmds.append(
        f"box 0 617 {lay.width} {lay.height}; label VPB FreeSans 180 0 0 0 c nwell; "
        f"port make {pnum}; port use power; port class bidirectional"
    )

    cmds += [
        f'property FIXED_BBOX "0 0 {lay.width} {lay.height}"',
        "property LEFclass CORE",
        "property LEFsite unit",
        'property LEFsymmetry "X Y"',
        f"save {lay.name}",
        "drc style drc(fast)",
        "drc euclidean on",
        "drc on",
        "select top cell",
        "drc check",
        "drc catchup",
        'puts "=== FAST_DRC_WHY ==="',
        "drc why",
        'puts "=== FAST_DRC_COUNT ==="',
        "drc count total",
        "drc off",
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
        f"addpath {SC_HS_MAG}",
        f"cellname create {lay.name}_drcfull_tb",
        f"load {lay.name}_drcfull_tb",
        "box 0 0 0 0; getcell sky130_fd_sc_hs__tapvpwrvgnd_1 child 0 0",
        "box 96 0 96 0; getcell " + lay.name + " child 0 0",
        f"box {96 + lay.width} 0 {96 + lay.width} 0; getcell sky130_fd_sc_hs__tapvpwrvgnd_1 child 0 0",
        "drc style drc(full)",
        "drc euclidean on",
        "drc on",
        "select top cell",
        "drc check",
        "drc catchup",
        'puts "=== FULL_DRC_WHY ==="',
        "drc why",
        'puts "=== FULL_DRC_COUNT ==="',
        "drc count total",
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
        tcl.write_text(
            f"readnet spice {ext_spice} 1\nreadnet spice {sch_spice} 2\n"
            f"lvs {{1 {cell_name}}} {{2 {cell_name}}} {NETGEN_SETUP} {rpt}\nquit\n"
        )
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
            if cur_pin in ("VPB", "VNB"):
                out_lines.append(line)
                continue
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
        "cellname rename (UNNAMED) sky130_ck12_hs_lib",
    ]
    x_off = 0
    for cn in cell_names:
        cmds += [
            f"box {x_off} 0 {x_off} 0",
            f"getcell {cn} child 0 0",
        ]
        x_off += 7000
    cmds += [
        f"gds write {out_gds}",
        "quit -noprompt",
    ]
    tcl.write_text("\n".join(cmds) + "\n")
    out_gds.parent.mkdir(parents=True, exist_ok=True)
    p = subprocess.run(
        [str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl)],
        cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120,
    )
    if p.returncode != 0 or not out_gds.exists():
        raise RuntimeError(f"GDS merge failed:\n{p.stdout[-1000:]}\n{p.stderr[-500:]}")


def check_abutment_drc(mag_dir: Path, lays: List[CellLayout], work: Path) -> Tuple[int, str]:
    """Verify row abutment DRC (drc(full)) with sky130_fd_sc_hs__inv_2 on BOTH left & right edges."""
    tcl = work / "abutment_drc.tcl"
    cmds = [
        "drc off",
        "snap internal",
        f"addpath {mag_dir}",
        f"addpath {SC_HS_MAG}",
        "cellname rename (UNNAMED) abutment_check",
    ]
    y_off = 0
    for lay in lays:
        cmds += [
            f"box 0 {y_off} 0 {y_off}; getcell sky130_fd_sc_hs__tapvpwrvgnd_1 child 0 0",
            f"box 96 {y_off} 96 {y_off}; getcell sky130_fd_sc_hs__inv_2 child 0 0",
            f"box 384 {y_off} 384 {y_off}; getcell {lay.name} child 0 0",
            f"box {384 + lay.width} {y_off} {384 + lay.width} {y_off}; getcell sky130_fd_sc_hs__inv_2 child 0 0",
            f"box {672 + lay.width} {y_off} {672 + lay.width} {y_off}; getcell sky130_fd_sc_hs__tapvpwrvgnd_1 child 0 0",
        ]
        y_off += 2 * CELL_H
    cmds += [
        "drc style drc(full)",
        "drc euclidean on",
        "drc on",
        "select top cell",
        "drc check",
        "drc catchup",
        'puts "=== ABUT_DRC_WHY ==="',
        "drc why",
        'puts "=== ABUT_DRC_COUNT ==="',
        "drc count total",
        "quit -noprompt",
    ]
    tcl.write_text("\n".join(cmds) + "\n")
    p = subprocess.run(
        [str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl)],
        cwd=work, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=180,
    )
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
    sch_spice = SPICE_DIR / "sky130_ck12_hs.spice"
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
        gds_one = GDS_DIR / f"{cell.name}.gds"
        lvs_sp = cwork / f"{cell.name}_lvs.spice"
        pex_sp = PEX_DIR / f"{cell.name}_pex.spice"
        tcl_one = cwork / f"{cell.name}_build.tcl"

        emit_magic_tcl(lay, lef_one, gds_one, lvs_sp, pex_sp, tcl_one)
        p = subprocess.run(
            [str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl_one)],
            cwd=cwork, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=180,
        )
        (cwork / "magic.log").write_text(p.stdout + "\n--- STDERR ---\n" + p.stderr)
        if (cwork / f"{cell.name}.mag").exists():
            shutil.copy2(cwork / f"{cell.name}.mag", MAG_DIR / f"{cell.name}.mag")

        fast_m = re.search(r"=== FAST_DRC_COUNT ===\s*Total DRC errors found:\s*(\d+)", p.stdout, re.S)
        full_m = re.search(r"=== FULL_DRC_COUNT ===\s*Total DRC errors found:\s*(\d+)", p.stdout, re.S)
        fast_cnt = int(fast_m.group(1)) if fast_m else -1
        full_cnt = int(full_m.group(1)) if full_m else -1
        why_m = re.search(r"=== FULL_DRC_WHY ===\n(.*?)=== FULL_DRC_COUNT ===", p.stdout, re.S)
        why_txt = why_m.group(1).strip() if why_m else ""

        lvs_ok, lvs_txt = run_netgen_lvs(cell.name, lvs_sp, sch_spice, cwork)
        info = dict(lay.routing_summary)
        info["magic_drc_fast"] = fast_cnt
        info["magic_drc_full"] = full_cnt
        info["netgen_lvs"] = "MATCH" if lvs_ok else "MISMATCH"
        info["pex_spice"] = pex_sp.relative_to(REPO).as_posix()
        info["mag_file"] = (MAG_DIR / f"{cell.name}.mag").relative_to(REPO).as_posix()
        info["gds_file"] = gds_one.relative_to(REPO).as_posix()
        info["shapes"] = {k: v for k, v in lay.shapes.items() if v}
        info["pin_rects"] = lay.pin_rects
        info["width_u"] = lay.width
        info["height_u"] = lay.height
        geom_report[cell.name] = info

        print(
            f"  Size: {info['width_um']:.3f} x {info['height_um']:.3f} um "
            f"({info['sites']} unit sites, {info['area_um2']:.4f} um^2, {info['transistors']} FETs)",
            flush=True,
        )
        print(
            f"  Magic drc(fast): {fast_cnt}  |  Magic drc(full): {full_cnt}  |  Netgen LVS: {info['netgen_lvs']}",
            flush=True,
        )
        if fast_cnt != 0 or full_cnt != 0:
            print(f"  [DRC WHY]:\n{why_txt}", flush=True)
            all_ok = False
        if not lvs_ok:
            print("  [LVS FAIL tail]:\n" + "\n".join(lvs_txt.splitlines()[-30:]), flush=True)
            all_ok = False
        cell_lefs.append(lef_one)

    merged_lef = LEF_DIR / "sky130_ck12_hs.lef"
    merge_lefs(cell_lefs, merged_lef)
    merged_gds = GDS_DIR / "sky130_ck12_hs.gds"
    merge_gds(MAG_DIR, [c.name for c in cells], merged_gds, WORK)
    print(f"\n[build_layout] Merged LEF -> {merged_lef.relative_to(REPO)}", flush=True)
    print(f"[build_layout] Merged GDS -> {merged_gds.relative_to(REPO)}", flush=True)

    abut_cnt, abut_out = check_abutment_drc(MAG_DIR, lays, WORK)
    (WORK / "abutment_drc.log").write_text(abut_out)
    print(f"[build_layout] Row abutment drc(full) vs sky130_fd_sc_hs__inv_2 (L+R): {abut_cnt}", flush=True)
    if abut_cnt != 0:
        why_m = re.search(r"=== ABUT_DRC_WHY ===\n(.*?)=== ABUT_DRC_COUNT ===", abut_out, re.S)
        print("  [ABUT DRC WHY]:\n" + (why_m.group(1).strip() if why_m else abut_out[-800:]), flush=True)
        all_ok = False

    (WORK / "layout_geometry.json").write_text(json.dumps(geom_report, indent=2) + "\n")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
