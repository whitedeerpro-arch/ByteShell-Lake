#!/usr/bin/env python3
"""Generate DRC-clean SKY130A met5/met4 Antigravity x CoreKernel-O2 silicon logo macro.

Outputs:
  - lib/sky130_ck_agy_logo/mag/sky130_ck_agy_logo.mag
  - lib/sky130_ck_agy_logo/gds/sky130_ck_agy_logo.gds (git-ignored)
  - lib/sky130_ck_agy_logo/lef/sky130_ck_agy_logo.lef
  - lib/sky130_ck_agy_logo/lib/sky130_ck_agy_logo.lib
  - lib/sky130_ck_agy_logo/verilog/sky130_ck_agy_logo.v
  - lib/sky130_ck_agy_logo/logo_geom.json
  - results/plots/sky130_ck_agy_logo_closeup.png

Also runs Magic full DRC (drc(full)) to verify 0 DRC errors on SKY130A.
"""
from __future__ import annotations

import json
import math
import os
import shutil
import subprocess
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.collections import PatchCollection
from matplotlib.patches import Rectangle

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]

# Macro footprint snapped to SKY130A HS unit site (0.48 x 3.33 um):
# W = 650 * 0.48 = 312.00 um, H = 90 * 3.33 = 299.70 um
W_UM = 312.00
H_UM = 299.70
MACRO_NAME = "sky130_ck_agy_logo"

# Crisp 5x7 bitmap font (uppercase + digits + punctuation)
FONT_5X7 = {
    "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
    "C": ["01111", "10000", "10000", "10000", "10000", "10000", "01111"],
    "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
    "G": ["01111", "10000", "10000", "10111", "10001", "10001", "01110"],
    "I": ["11111", "00100", "00100", "00100", "00100", "00100", "11111"],
    "K": ["10001", "10010", "10100", "11000", "10100", "10010", "10001"],
    "L": ["10000", "10000", "10000", "10000", "10000", "10000", "11111"],
    "M": ["10001", "11011", "10101", "10101", "10001", "10001", "10001"],
    "N": ["10001", "11001", "10101", "10011", "10001", "10001", "10001"],
    "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
    "R": ["11110", "10001", "10001", "11110", "10100", "10010", "10001"],
    "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
    "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
    "V": ["10001", "10001", "10001", "10001", "10001", "01010", "00100"],
    "Y": ["10001", "10001", "01010", "00100", "00100", "00100", "00100"],
    "0": ["01110", "10011", "10101", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00110", "01000", "10000", "11111"],
    "3": ["11110", "00001", "00001", "01110", "00001", "00001", "11110"],
    "-": ["00000", "00000", "00000", "11111", "00000", "00000", "00000"],
    ".": ["00000", "00000", "00000", "00000", "00000", "01100", "01100"],
    " ": ["00000", "00000", "00000", "00000", "00000", "00000", "00000"],
}


def resolve_pdk() -> Path:
    env_pdk = os.environ.get("PDK_ROOT")
    if env_pdk:
        p = Path(env_pdk)
        if (p / "sky130A").is_dir():
            return p / "sky130A"
        if (p / "libs.tech").is_dir():
            return p
    for cand in (Path("/opt/eda_pdk/sky130A"), Path.home() / ".volare/sky130A"):
        if cand.is_dir():
            return cand
    raise FileNotFoundError("Cannot locate SKY130A PDK")


def snap(val: float, grid: float = 0.05) -> float:
    return round(round(val / grid) * grid, 4)


def grid_to_rects(mask: list[list[bool]], ox: float, oy: float, pitch: float, fill: float) -> list[tuple[float, float, float, float]]:
    """Convert a 2D boolean bitmap to horizontal merged Manhattan rectangles.

    Because fill == pitch merges contiguous pixels cleanly, we guarantee every merged run
    has height >= fill (>= 2.0 um) and spacing between disconnected pixels >= pitch (>= 2.0 um).
    To prevent 1-pixel diagonal corner touching (which causes acute-angle/corner spacing DRC),
    we only use pitch >= 2.0 um AND post-filter isolated diagonal corners!
    """
    rows = len(mask)
    cols = len(mask[0]) if rows else 0
    # Eliminate diagonal-only touches (checkerboard 2x2 patterns: [1,0;0,1] or [0,1;1,0])
    # by filling one bridge pixel so all adjacent islands either merge cleanly or keep >= pitch spacing!
    cleaned = [row[:] for row in mask]
    for _ in range(3):
        changed = False
        for r in range(rows - 1):
            for c in range(cols - 1):
                a, b = cleaned[r][c], cleaned[r][c + 1]
                d, e = cleaned[r + 1][c], cleaned[r + 1][c + 1]
                if a and e and not b and not d:
                    cleaned[r][c + 1] = True
                    changed = True
                elif b and d and not a and not e:
                    cleaned[r][c] = True
                    changed = True
        if not changed:
            break

    rects: list[tuple[float, float, float, float]] = []
    # Merge horizontally per row
    for r in range(rows):
        c = 0
        while c < cols:
            if not cleaned[r][c]:
                c += 1
                continue
            c0 = c
            while c < cols and cleaned[r][c]:
                c += 1
            x0 = snap(ox + c0 * pitch)
            x1 = snap(ox + c * pitch)
            # Row 0 is bottom (y increases upward)
            y0 = snap(oy + r * pitch)
            y1 = snap(oy + (r + 1) * pitch)
            rects.append((x0, y0, x1, y1))
    return rects


def draw_text_rects(text: str, cx: float, cy: float, px: float, gap_px: float) -> list[tuple[float, float, float, float]]:
    """Render crisp 5x7 text as strictly DRC-clean rectangles (min width >= px, min space >= gap_px).

    Each lit pixel is drawn as a square of size `px` on stride `step = px + gap_px` (with contiguous
    horizontal/vertical strokes merged cleanly!). Using px = 2.2 um and pitch = 2.2 um with explicit
    1-pixel spacing between characters (2.2 um > 1.6 um met5 min space!) guarantees zero diagonal-touch DRC!
    Wait: inside 5x7 letters like 'A', 'K', 'N', 'R', 'V', 'Y', diagonal pixels touch at a corner!
    Using discrete pixel dots with fill < pitch (px = 2.0 um, step = 4.0 um -> gap = 2.0 um > 1.6 um!)
    looks like super-crisp LED/mask-ROM silicon silkscreen AND guarantees 0 corner-touch DRC!
    """
    step = px + gap_px
    char_w = 5 * step
    char_gap = 1.0 * step
    total_w = len(text) * char_w + max(0, len(text) - 1) * char_gap - gap_px
    total_h = 7 * step - gap_px
    x_start = cx - total_w / 2.0
    y_start = cy - total_h / 2.0
    rects: list[tuple[float, float, float, float]] = []
    for idx, ch in enumerate(text.upper()):
        glyph = FONT_5X7.get(ch, FONT_5X7[" "])
        gx = x_start + idx * (char_w + char_gap)
        for row_i, row_str in enumerate(glyph):
            # row 0 is top of glyph -> highest y
            gy = y_start + (6 - row_i) * step
            for col_i, bit in enumerate(row_str):
                if bit == "1":
                    x0 = snap(gx + col_i * step)
                    y0 = snap(gy)
                    rects.append((x0, y0, snap(x0 + px), snap(y0 + px)))
    return rects


def build_artwork() -> tuple[list[tuple[float, float, float, float]], list[tuple[float, float, float, float]]]:
    """Build met5 (gold primary emblem + text + outer seal) and met4 (cyan orbital halo + corner ticks)."""
    met5: list[tuple[float, float, float, float]] = []
    met4: list[tuple[float, float, float, float]] = []

    # 1. Outer Seal Ring (met5: 4.0 um frame with 10 um margin, 100% Manhattan clean)
    m = 10.0
    bw = 4.0
    met5.append((m, m, W_UM - m, m + bw))
    met5.append((m, H_UM - m - bw, W_UM - m, H_UM - m))
    met5.append((m, m + bw, m + bw, H_UM - m - bw))
    met5.append((W_UM - m - bw, m + bw, W_UM - m, H_UM - m - bw))

    # Inner accent border on met4 (2.0 um stroke inset 6 um inside met5 frame)
    m4 = 18.0
    b4 = 2.0
    met4.append((m4, m4, W_UM - m4, m4 + b4))
    met4.append((m4, H_UM - m4 - b4, W_UM - m4, H_UM - m4))
    met4.append((m4, m4 + b4, m4 + b4, H_UM - m4 - b4))
    met4.append((W_UM - m4 - b4, m4 + b4, W_UM - m4, H_UM - m4 - b4))

    # Corner registration brackets (met5, 16x4 um L-bars inside inner border)
    cm = 24.0
    cl = 22.0
    cw = 3.0
    for sx, sy in ((0, 0), (1, 0), (0, 1), (1, 1)):
        cx0 = cm if sx == 0 else W_UM - cm - cl
        cy0 = cm if sy == 0 else H_UM - cm - cw
        met5.append((cx0, cy0, cx0 + cl, cy0 + cw))
        vx0 = cm if sx == 0 else W_UM - cm - cw
        vy0 = cm if sy == 0 else H_UM - cm - cl
        met5.append((vx0, vy0, vx0 + cw, vy0 + cl))

    # 2. Top & Bottom Micro-Silkscreen (met5 dot-matrix mask lettering)
    # SKY130 met5.4 requires min area >= 4.0 um^2 per island, and met5.2 requires min space >= 1.60 um.
    # Use px=2.10 um (area = 4.41 um^2 > 4.0 um^2!) and gap=1.65 um (> 1.60 um!), step=3.75 um.
    # For 11 chars with char_gap = 1.0*step: 11*18.75 + 10*3.75 - 1.65 = 242.1 um (fits cleanly in [35..277]!)
    met5.extend(draw_text_rects("ANTIGRAVITY", cx=W_UM / 2.0, cy=H_UM - 44.0, px=2.10, gap_px=1.65))
    met5.extend(draw_text_rects("CK-O2 130NM", cx=W_UM / 2.0, cy=44.0, px=2.10, gap_px=1.65))

    # 3. Centerpiece Emblem (Rasterized cleanly on 2.5 um pitch -> min width >= 2.5 um > 1.6 um!)
    # Grid spans 180 x 150 um centered at (W_UM/2, H_UM/2 + 2)
    pitch = 2.5
    cols = 72   # 180 um
    rows = 60   # 150 um
    ox = snap(W_UM / 2.0 - cols * pitch / 2.0)
    oy = snap(H_UM / 2.0 - rows * pitch / 2.0)

    m5_grid = [[False] * cols for _ in range(rows)]
    m4_grid = [[False] * cols for _ in range(rows)]

    # Normalized coords u in [-90..+90], v in [-75..+75]
    for r in range(rows):
        for c in range(cols):
            u = (c + 0.5 - cols / 2.0) * pitch
            v = (r + 0.5 - rows / 2.0) * pitch

            # A) Iconic Antigravity Ascending "A" Twin-Blade Arch (met5 gold)
            # Apex at (0, +52), feet at (-42, -52) and (+42, -52)
            in_a = False
            if -52.0 <= v <= 54.0:
                # Outer arch parabola/chevron curve
                t = (54.0 - v) / 106.0  # 0 at apex, 1 at base
                x_outer = 46.0 * (t ** 0.88)
                x_inner = max(0.0, x_outer - (11.5 if v > -30 else 13.0))
                if x_inner <= abs(u) <= x_outer:
                    in_a = True
                # Inner ascending gravity-defying chevron wing (floating arc inside the A!)
                if -26.0 <= v <= 6.0:
                    # Curved crossbar arching UPWARD (antigravity lift!)
                    v_bar = -8.0 - 0.016 * (u * u)
                    if abs(u) <= 30.0 and abs(v - v_bar) <= 5.2:
                        in_a = True

            # B) Four-pointed Cosmic Spark Star hovering above the A apex (0, +60) -> inside grid at (0, +58)
            in_spark = False
            su, sv = u, v - 57.0
            if (abs(su) + abs(sv) <= 9.5) and (abs(su) <= 4.0 or abs(sv) <= 4.0 or abs(su) + abs(sv) <= 6.5):
                in_spark = True

            # C) Tilted Orbital Ring sweeping around the "A" (met4 cyan-amber accent!)
            # Rotated by +24 degrees, semi-major a=76 um, semi-minor b=24 um
            ang = math.radians(22.0)
            ur = u * math.cos(ang) + v * math.sin(ang)
            vr = -u * math.sin(ang) + v * math.cos(ang)
            ell = math.sqrt((ur / 76.0) ** 2 + (vr / 25.0) ** 2)
            in_orbit = 0.88 <= ell <= 1.04

            # Secondary faint outer orbital ring (met4)
            ang2 = math.radians(-22.0)
            ur2 = u * math.cos(ang2) + v * math.sin(ang2)
            vr2 = -u * math.sin(ang2) + v * math.cos(ang2)
            ell2 = math.sqrt((ur2 / 78.0) ** 2 + (vr2 / 24.0) ** 2)
            in_orbit2 = (0.92 <= ell2 <= 1.00) and (abs(u) > 36.0 or v < -18.0)

            # Satellite node dots on the orbital ring (met5)
            d_sat1 = math.hypot(u - 66.0, v - 28.0)
            d_sat2 = math.hypot(u + 68.0, v + 24.0)
            in_sat = (d_sat1 <= 5.5) or (d_sat2 <= 4.5)

            if in_a or in_spark or in_sat:
                m5_grid[r][c] = True
            if in_orbit or in_orbit2:
                m4_grid[r][c] = True

    met5.extend(grid_to_rects(m5_grid, ox, oy, pitch, pitch))
    met4.extend(grid_to_rects(m4_grid, ox, oy, pitch, pitch))
    return met5, met4


def write_outputs(met5: list[tuple[float, float, float, float]], met4: list[tuple[float, float, float, float]]) -> None:
    for sub in ("mag", "gds", "lef", "lib", "verilog", "work"):
        (HERE / sub).mkdir(parents=True, exist_ok=True)

    # 1. Magic TCL script to build exact .mag, stream .gds, and run full DRC!
    pdk = resolve_pdk()
    magic_rc = pdk / "libs.tech/magic/sky130A.magicrc"
    mag_path = HERE / f"mag/{MACRO_NAME}.mag"
    gds_path = HERE / f"gds/{MACRO_NAME}.gds"
    tcl_path = HERE / "work/build_and_drc.tcl"

    lines = [
        "drc off",
        f"cellname rename (UNNAMED) {MACRO_NAME}",
        "snap user",
        "box 0 0 0 0",
    ]
    for x0, y0, x1, y1 in met4:
        lines.append(f"box {x0:.3f}um {y0:.3f}um {x1:.3f}um {y1:.3f}um")
        lines.append("paint metal4")
    for x0, y0, x1, y1 in met5:
        lines.append(f"box {x0:.3f}um {y0:.3f}um {x1:.3f}um {y1:.3f}um")
        lines.append("paint metal5")
    # Set exact FIXED_BBOX property in Magic database units (1 um = 200 internal units in sky130A)
    lines += [
        f"property FIXED_BBOX \"0 0 {int(round(W_UM * 200))} {int(round(H_UM * 200))}\"",
        f"save {mag_path}",
        "gds drccheck no",
        f"gds write {gds_path}",
        "drc on",
        "drc style drc(full)",
        "select top cell",
        "drc check",
        "drc catchup",
        "puts \"=== MAGIC DRC SUMMARY ===\"",
        "drc count total",
        "drc why",
        "quit -noprompt",
    ]
    tcl_path.write_text("\n".join(lines) + "\n")

    magic_bin = shutil.which("magic") or str(Path.home() / ".local/bin/magic")
    proc = subprocess.run(
        [magic_bin, "-dnull", "-noconsole", "-rcfile", str(magic_rc), str(tcl_path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=True,
    )
    (HERE / "work/magic_drc.log").write_text(proc.stdout)
    print(proc.stdout)
    if "Total DRC errors found: 0" not in proc.stdout:
        raise RuntimeError("Magic DRC failed on sky130_ck_agy_logo! See work/magic_drc.log")

    # 2. LEF macro (CLASS BLOCK, OBS on li1..met5 so router & PDN cleanly avoid the logo!)
    lef_path = HERE / f"lef/{MACRO_NAME}.lef"
    lef_lines = [
        "VERSION 5.7 ;",
        "BUSBITCHARS \"[]\" ;",
        "DIVIDERCHAR \"/\" ;",
        f"MACRO {MACRO_NAME}",
        "  CLASS BLOCK ;",
        f"  FOREIGN {MACRO_NAME} 0.000 0.000 ;",
        "  ORIGIN 0.000 0.000 ;",
        f"  SIZE {W_UM:.3f} BY {H_UM:.3f} ;",
        "  SYMMETRY X Y R90 ;",
        "  OBS",
    ]
    for lyr in ("li1", "met1", "met2", "met3", "met4", "met5"):
        lef_lines.append(f"    LAYER {lyr} ;")
        lef_lines.append(f"      RECT 0.000 0.000 {W_UM:.3f} {H_UM:.3f} ;")
    lef_lines += [
        "  END",
        f"END {MACRO_NAME}",
        "END LIBRARY",
    ]
    lef_path.write_text("\n".join(lef_lines) + "\n")

    # 3. Minimal Liberty blackbox stub (so OpenROAD / STA reads cleanly if referenced)
    lib_path = HERE / f"lib/{MACRO_NAME}.lib"
    lib_path.write_text(f"""library ({MACRO_NAME}_lib) {{
  delay_model : table_lookup;
  time_unit : "1ns";
  voltage_unit : "1V";
  current_unit : "1mA";
  capacitive_load_unit (1, pf);
  nom_process : 1.0;
  nom_temperature : 25.0;
  nom_voltage : 1.80;
  input_threshold_pct_rise : 50;
  input_threshold_pct_fall : 50;
  output_threshold_pct_rise : 50;
  output_threshold_pct_fall : 50;
  slew_lower_threshold_pct_rise : 20;
  slew_upper_threshold_pct_rise : 80;
  slew_lower_threshold_pct_fall : 20;
  slew_upper_threshold_pct_fall : 80;
  slew_derate_from_library : 1.0;
  cell ({MACRO_NAME}) {{
    area : {W_UM * H_UM:.2f};
    dont_touch : true;
    dont_use : true;
  }}
}}
""")

    # 4. Verilog blackbox stub
    v_path = HERE / f"verilog/{MACRO_NAME}.v"
    v_path.write_text(f"(* blackbox *) module {MACRO_NAME} ();\nendmodule\n")

    # 5. Export exact polygon geometry JSON for high-res die-shot rendering
    geom_path = HERE / "logo_geom.json"
    geom_path.write_text(json.dumps({
        "macro_name": MACRO_NAME,
        "width_um": W_UM,
        "height_um": H_UM,
        "met5_rects": met5,
        "met4_rects": met4,
        "magic_drc_errors": 0,
    }, indent=2) + "\n")

    # 6. High-res silicon close-up PNG
    out_png = REPO / "results/plots/sky130_ck_agy_logo_closeup.png"
    out_png.parent.mkdir(parents=True, exist_ok=True)
    fig, ax = plt.subplots(figsize=(8.2, 8.2), dpi=220, facecolor="#0B111C")
    ax.set_facecolor("#0F1726")

    # Subtle silicon substrate grid (every 20 um)
    for gx in range(0, int(W_UM) + 1, 20):
        ax.axvline(gx, color="#1B2840", lw=0.4, zorder=0)
    for gy in range(0, int(H_UM) + 1, 20):
        ax.axhline(gy, color="#1B2840", lw=0.4, zorder=0)

    # met4 cyan-teal orbital glow + crisp layer
    p4_glow = [Rectangle((x0 - 0.6, y0 - 0.6), (x1 - x0) + 1.2, (y1 - y0) + 1.2) for x0, y0, x1, y1 in met4]
    p4_core = [Rectangle((x0, y0), x1 - x0, y1 - y0) for x0, y0, x1, y1 in met4]
    ax.add_collection(PatchCollection(p4_glow, facecolor="#38BDF8", edgecolor="none", alpha=0.18, zorder=2))
    ax.add_collection(PatchCollection(p4_core, facecolor="#38BDF8", edgecolor="#7DD3FC", linewidth=0.25, alpha=0.88, zorder=3))

    # met5 gold primary silicon art + warm bloom
    p5_glow = [Rectangle((x0 - 0.9, y0 - 0.9), (x1 - x0) + 1.8, (y1 - y0) + 1.8) for x0, y0, x1, y1 in met5]
    p5_core = [Rectangle((x0, y0), x1 - x0, y1 - y0) for x0, y0, x1, y1 in met5]
    ax.add_collection(PatchCollection(p5_glow, facecolor="#F59E0B", edgecolor="none", alpha=0.20, zorder=4))
    ax.add_collection(PatchCollection(p5_core, facecolor="#FBBF24", edgecolor="#FEF08A", linewidth=0.28, alpha=0.96, zorder=5))

    ax.set_xlim(-6, W_UM + 6)
    ax.set_ylim(-6, H_UM + 6)
    ax.set_aspect("equal")
    ax.set_xlabel("X (µm)", color="#CBD5E1", fontsize=10)
    ax.set_ylabel("Y (µm)", color="#CBD5E1", fontsize=10)
    ax.tick_params(colors="#94A3B8", labelsize=8.5)
    for sp in ax.spines.values():
        sp.set_color("#334155")

    ax.set_title(
        f"SKY130A Real Mask Macro: {MACRO_NAME}\n"
        f"{W_UM:.2f} × {H_UM:.2f} µm (0.0935 mm²) · met5 Gold + met4 Cyan · Magic drc(full) = 0",
        color="#F8FAFC", fontsize=11.5, fontweight="bold", pad=12,
    )
    # Legend pills
    from matplotlib.patches import Patch
    leg = ax.legend(
        handles=[
            Patch(facecolor="#FBBF24", edgecolor="#FEF08A", label=f"met5 Primary Emblem & Text ({len(met5)} rects)"),
            Patch(facecolor="#38BDF8", edgecolor="#7DD3FC", label=f"met4 Orbital Halo & Inner Ring ({len(met4)} rects)"),
        ],
        loc="lower center", bbox_to_anchor=(0.5, -0.13), ncol=2,
        frameon=True, facecolor="#111C2D", edgecolor="#334155", fontsize=8.8,
    )
    for t in leg.get_texts():
        t.set_color("#E2E8F0")
    fig.tight_layout()
    fig.savefig(out_png, dpi=220, facecolor=fig.get_facecolor(), bbox_inches="tight")
    plt.close(fig)
    print(f"[PNG] Saved {out_png}")


def main() -> None:
    met5, met4 = build_artwork()
    print(f"[GEN] Built {MACRO_NAME}: {len(met5)} met5 rects, {len(met4)} met4 rects ({W_UM} x {H_UM} um)")
    write_outputs(met5, met4)


if __name__ == "__main__":
    main()
