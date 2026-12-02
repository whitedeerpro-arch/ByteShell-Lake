#!/usr/bin/env python3
"""Render CoreKernel-O2 90s 1920x1080 @ 30fps Dual-View 3D Silicon & OoO Execution Showcase.

Directly implements docs/video/corekernel_o2_storyboard.md:
  - Prologue ( 0-11s): Split-screen 3D 5-metal-layer exploded full chip + 180x180 um real 3D cell/metal cutaway
  - Act I    (11-22s): Clean 5-block Logic Architecture -> 3D luminous projection drop-in onto real 245,925-cell
                       Plan C silicon die -> Fast 156.9 MHz macro warm-up -> Bullet-time deceleration
  - Act II   (22-66s): Elastic Slow-Motion Dual-View Microscope (Synced Logic Block Diagram + Real Silicon Die /
                       2x Real 3D met1-met5 Cutaways + Persistent Compact Telemetry Dashboard):
                       Beat 1 (22-29s): 3-Stage BPU (2-tier folded zoomout, 94.3% accuracy)
                       Beat 2 (29-37s): 2-Wide Register Rename breaking WAW false dependency (a1 -> P33 & P38!)
                       Beat 3 (37-46s): Out-of-Order Overtake + REAL 3D met1-met5 CDB Wakeup Cutaway
                       Beat 4 (46-57s): Branch Mispredict Flush (somber crimson-slate mood + Dashboard IPC cliff
                                        1.62 -> 0.42 + BPU acc dip) -> TAGE Train & Recovery Hit!
                       Beat 5 (57-66s): 32-ROB Strictly In-Order 2-Wide Pair Commit -> IPC climbs to 1.986!
  - Act III  (66-83s): Exponential Acceleration + Multi-Time-Scale Dashboard (100ns -> 10us -> 10ms -> 1.0s):
                       156.9 MHz 5-metal neon river + Linux 5.0 Sv32 TLB (2.79x) + BusyBox ecall->UART (0.95s boot!)
  - Epilogue (83-90s): 3D 5-Metal-Layer Grand Finale + Golden DRC=0 Antigravity met5 Logo Spotlight & Scorecard

Zero hardcoded paths; works on Pillow 7.0+ (custom rounded rect helper).
Use `--preview-only` for fast 9-keyframe 3x3 visual QA grid before full 2,700-frame render.
"""
from __future__ import annotations

import argparse
import glob
import json
import math
import multiprocessing as mp
import os
import random
import re
import shutil
import subprocess
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

REPO = Path(__file__).resolve().parents[1]
WIDTH = 1920
HEIGHT = 1080
FPS = 30
DURATION_S = 90.0
TOTAL_FRAMES = int(DURATION_S * FPS)

DIE_W = 3250.0
DIE_H = 2950.0

LAYER_IDX = {"met1": 0, "met2": 1, "met3": 2, "met4": 3, "met5": 4}
LAYER_NAMES = ["met1", "met2", "met3", "met4", "met5"]
LAYER_BG_RGB = [
    (56, 178, 255),   # met1 neon sapphire
    (0, 240, 255),    # met2 electric cyan
    (176, 118, 255),  # met3 electric ultraviolet
    (0, 255, 180),    # met4 neon mint
    (255, 212, 48),   # met5 solar gold
]

# Real 9 physical macros (8 OpenRAM + 1 DRC=0 Antigravity met5 Logo)
MACROS = [
    ("ic_w0", "L1 I$ W0", "icache", 42.5, 69.9, 683.1, 416.5, (56, 178, 255)),
    ("ic_w1", "L1 I$ W1", "icache", 42.5, 569.4, 683.1, 416.5, (56, 178, 255)),
    ("dc_w0", "L1 D$ W0", "dcache", 2517.4, 69.9, 683.1, 416.5, (217, 70, 239)),
    ("dc_w1", "L1 D$ W1", "dcache", 2517.4, 569.4, 683.1, 416.5, (217, 70, 239)),
    ("tg_0",  "TAGE 0",   "bpu",    43.4, 1954.7, 479.8, 397.5, (0, 240, 255)),
    ("tg_1",  "TAGE 1",   "bpu",    593.5, 1954.7, 479.8, 397.5, (0, 240, 255)),
    ("tg_2",  "TAGE 2",   "bpu",    43.4, 2454.2, 479.8, 397.5, (0, 240, 255)),
    ("tg_3",  "TAGE 3",   "bpu",    593.5, 2454.2, 479.8, 397.5, (0, 240, 255)),
    ("logo",  "AGY LOGO", "logo",   2640.24, 2264.40, 312.0, 299.7, (255, 212, 48)),
]

# 6 real RV32IMAC micro-loop instructions: note I1 and I4 BOTH write `a1` (WAW false dep resolved by Rename!)
INSNS = [
    ("I0", "80001040", "lw   a0, 0(sp)",   "a0→P32", "MEM · 4c D$"),
    ("I1", "80001044", "add  a1, s0, s1",  "a1→P33", "ALU0 · 1c"),
    ("I2", "80001048", "mul  a2, s2, s3",  "a2→P34", "MDU · 3c"),
    ("I3", "8000104c", "xor  a3, a1, s4",  "a3→P35", "ALU0 · CDB"),
    ("I4", "80001050", "addi a1, a3, 1",   "a1→P38", "ALU1 · WAW解"),
    ("I5", "80001054", "bne  a1, t0, lp",  "BR0",    "BRU · TAGE"),
]

# Electric Neon Domain Colors (1:1 Plan C silicon <-> Logic Architecture)
DOM_COL = {
    "fe_bpu":   (0, 240, 255),    # Electric Neon Cyan
    "fe_ifu":   (56, 170, 255),   # Hyper Neon Azure
    "midend":   (0, 255, 163),    # Acid Neon Mint
    "backend":  (255, 184, 0),    # Solar Neon Amber
    "memblock": (217, 70, 239),   # Electric Neon Magenta
    "clk_tree": (255, 232, 66),   # Laser Gold
}


def resolve_ffmpeg() -> str:
    try:
        import imageio_ffmpeg  # type: ignore
        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        pass
    for cand in (
        shutil.which("ffmpeg"),
        *sorted(glob.glob(str(Path.home() / ".cache/uv/archive-v0/*/imageio_ffmpeg/binaries/ffmpeg-linux*"))),
        *sorted(glob.glob(str(Path.home() / ".cache/ms-playwright/ffmpeg-*/ffmpeg-linux"))),
    ):
        if cand and Path(cand).is_file() and os.access(cand, os.X_OK):
            return cand
    raise FileNotFoundError("Cannot locate ffmpeg binary with libx264 support")


def load_fonts() -> Dict[str, ImageFont.FreeTypeFont]:
    cjk_b = "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc"
    cjk_m = "/usr/share/fonts/opentype/noto/NotoSansCJK-Medium.ttc"
    mono_b = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"
    mono_r = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
    if not Path(cjk_b).is_file():
        cjk_b = "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf"
    if not Path(cjk_m).is_file():
        cjk_m = cjk_b
    if not Path(mono_b).is_file():
        mono_b = cjk_b
    if not Path(mono_r).is_file():
        mono_r = mono_b

    def _f(p: str, sz: int, idx: int = 2) -> ImageFont.FreeTypeFont:
        try:
            return ImageFont.truetype(p, sz, index=idx)
        except Exception:
            return ImageFont.truetype(p, sz)

    return {
        "hero": _f(cjk_b, 36),
        "h1": _f(cjk_b, 28),
        "h2": _f(cjk_b, 21),
        "h3": _f(cjk_b, 17),
        "body": _f(cjk_m, 16),
        "small": _f(cjk_m, 14),
        "tiny": _f(cjk_m, 12),
        "mono_lg": _f(mono_b, 19, 0),
        "mono": _f(mono_b, 14, 0),
        "mono_sm": _f(mono_r, 12, 0),
        "mono_xs": _f(mono_r, 11, 0),
    }


def rrect(draw: ImageDraw.ImageDraw, box: Tuple[float, float, float, float], r: int = 8, fill=None, outline=None, width: int = 1) -> None:
    """Pillow 7.0+ compatible rounded rectangle helper."""
    x0, y0, x1, y1 = [int(round(v)) for v in box]
    if x1 <= x0 or y1 <= y0:
        return
    r = max(0, min(r, (x1 - x0) // 2, (y1 - y0) // 2))
    if r <= 1:
        draw.rectangle((x0, y0, x1, y1), fill=fill, outline=outline, width=width)
        return
    if fill is not None:
        draw.rectangle((x0 + r, y0, x1 - r, y1), fill=fill)
        draw.rectangle((x0, y0 + r, x1, y1 - r), fill=fill)
        draw.pieslice((x0, y0, x0 + 2 * r, y0 + 2 * r), 180, 270, fill=fill)
        draw.pieslice((x1 - 2 * r, y0, x1, y0 + 2 * r), 270, 360, fill=fill)
        draw.pieslice((x0, y1 - 2 * r, x0 + 2 * r, y1), 90, 180, fill=fill)
        draw.pieslice((x1 - 2 * r, y1 - 2 * r, x1, y1), 0, 90, fill=fill)
    if outline is not None and width > 0:
        draw.line([(x0 + r, y0), (x1 - r, y0)], fill=outline, width=width)
        draw.line([(x0 + r, y1), (x1 - r, y1)], fill=outline, width=width)
        draw.line([(x0, y0 + r), (x0, y1 - r)], fill=outline, width=width)
        draw.line([(x1, y0 + r), (x1, y1 - r)], fill=outline, width=width)
        draw.arc((x0, y0, x0 + 2 * r, y0 + 2 * r), 180, 270, fill=outline, width=width)
        draw.arc((x1 - 2 * r, y0, x1, y0 + 2 * r), 270, 360, fill=outline, width=width)
        draw.arc((x0, y1 - 2 * r, x0 + 2 * r, y1), 90, 180, fill=outline, width=width)
        draw.arc((x1 - 2 * r, y1 - 2 * r, x1, y1), 0, 90, fill=outline, width=width)


_NEON_BG_CACHE: Dict[str, np.ndarray] = {}


def get_neon_canvas(somber: float = 0.0) -> Image.Image:
    """Return a luminous cyber-neon ambient gradient + micro-grid canvas (cached in RAM, <1ms per frame)."""
    if "normal" not in _NEON_BG_CACHE:
        yy, xx = np.mgrid[0:HEIGHT, 0:WIDTH].astype(np.float32)
        nx = xx / float(WIDTH)
        ny = yy / float(HEIGHT)

        # Normal electric cyber-neon ambience (radiant cyan-teal left stage + ultraviolet-magenta top-right HUD)
        g_cyan = np.exp(-(((nx - 0.32) / 0.42) ** 2 + ((ny - 0.52) / 0.50) ** 2))
        g_mag = np.exp(-(((nx - 0.84) / 0.36) ** 2 + ((ny - 0.22) / 0.42) ** 2))
        g_gold = np.exp(-(((nx - 0.52) / 0.28) ** 2 + ((ny - 0.90) / 0.28) ** 2))
        r = 14.0 + 18.0 * g_cyan + 56.0 * g_mag + 22.0 * g_gold
        g = 24.0 + 58.0 * g_cyan + 18.0 * g_mag + 20.0 * g_gold
        b = 48.0 + 82.0 * g_cyan + 82.0 * g_mag + 26.0 * g_gold
        # Subtle glowing cyber-grid lines every 64 px
        grid = ((np.arange(HEIGHT)[:, None] % 64 == 0) | (np.arange(WIDTH)[None, :] % 64 == 0)).astype(np.float32)
        r += grid * 10.0
        g += grid * 22.0
        b += grid * 34.0
        _NEON_BG_CACHE["normal"] = np.clip(np.stack([r, g, b], axis=2), 0, 255).astype(np.float32)

        # Crimson neon alert backdrop (for Beat 4a Mispredict Flush!)
        g_red = np.exp(-(((nx - 0.50) / 0.52) ** 2 + ((ny - 0.50) / 0.52) ** 2))
        rc = 24.0 + 78.0 * g_red + grid * 24.0
        gc = 10.0 + 12.0 * g_red + grid * 6.0
        bc = 24.0 + 30.0 * g_red + grid * 14.0
        _NEON_BG_CACHE["crimson"] = np.clip(np.stack([rc, gc, bc], axis=2), 0, 255).astype(np.float32)

    if somber <= 0.01:
        arr = _NEON_BG_CACHE["normal"].astype(np.uint8)
    elif somber >= 0.99:
        arr = _NEON_BG_CACHE["crimson"].astype(np.uint8)
    else:
        arr = np.clip(
            _NEON_BG_CACHE["normal"] * (1.0 - somber) + _NEON_BG_CACHE["crimson"] * somber,
            0, 255,
        ).astype(np.uint8)
    return Image.fromarray(arr, mode="RGB")


def neon_rrect(
    draw: ImageDraw.ImageDraw,
    box: Tuple[float, float, float, float],
    r: int,
    fill,
    glow_rgb: Tuple[int, int, int],
    intensity: float = 1.0,
) -> None:
    """Double-halo glowing electric neon rounded panel."""
    x0, y0, x1, y1 = box
    cr, cg, cb = glow_rgb
    rrect(draw, (x0 - 2, y0 - 2, x1 + 2, y1 + 2), r=r + 2, fill=None, outline=(cr, cg, cb, int(75 * intensity)), width=4)
    rrect(draw, (x0, y0, x1, y1), r=r, fill=fill, outline=(cr, cg, cb, int(190 * intensity)), width=2)
    rrect(draw, (x0 + 1, y0 + 1, x1 - 1, y1 - 1), r=max(1, r - 1), fill=None,
          outline=(min(255, cr + 90), min(255, cg + 90), min(255, cb + 90), int(230 * intensity)), width=1)


def wrap_text_cjk(text: str, font: ImageFont.FreeTypeFont, max_w: int) -> List[str]:
    """Wrap mixed CJK/ASCII text cleanly by pixel width without ever splitting ASCII words/numbers."""
    tokens = re.findall(r"[A-Za-z0-9_.\-+%/×→✓✗·]+|\s+|.", text)
    lines: List[str] = []
    cur = ""
    for tok in tokens:
        cand = cur + tok
        if cur and font.getsize(cand)[0] > max_w:
            lines.append(cur.rstrip())
            cur = tok.lstrip()
        else:
            cur = cand
    if cur:
        lines.append(cur.rstrip())
    return lines


def smoothstep(x: float) -> float:
    t = max(0.0, min(1.0, x))
    return t * t * (3.0 - 2.0 * t)


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def classify_net_bucket(net_name: str) -> str:
    n = net_name.lower()
    if n.startswith("clk") or "clknet" in n:
        return "clk_tree"
    if "u_ubtb" in n or "u_ras" in n:
        return "bpu_ubtb"
    if "u_tage" in n or "u_ittage" in n or "u_bpu" in n:
        return "bpu_tage"
    if "u_ftq" in n:
        return "ftq"
    if "u_icache" in n or "u_ifu" in n or "u_ibuf" in n:
        return "icache_ifu"
    if "u_dec" in n or "u_rename" in n or "u_rvc" in n:
        return "dec_rename"
    if "u_iq_alu0" in n or "u_alu0" in n:
        return "iq_alu0"
    if "u_iq_alu1" in n or "u_alu1" in n or "u_mdu" in n or "u_bru" in n:
        return "iq_alu1_mdu"
    if "u_iq_mem" in n or "u_agu" in n:
        return "iq_mem"
    if "u_dcache" in n or "u_dtlb" in n or "u_ptw" in n or "u_memblock" in n:
        return "dcache_lsu"
    if "u_prf" in n or "u_csr" in n:
        return "prf_cdb"
    if "u_rob" in n:
        return "rob_commit"
    return "top_bus"


def parse_guides_and_patch(
    guides_path: Path,
    patch_box: Tuple[float, float, float, float] = (1760.0, 1420.0, 1940.0, 1600.0),
    max_per_bucket: int = 900,
    max_bg_per_layer: int = 3800,
) -> Tuple[Dict[str, np.ndarray], List[np.ndarray], Dict[str, Tuple[float, float, int]], List[np.ndarray]]:
    """Parse real met1..met5 wires + extract a real 180x180 um micro-patch for Prologue 3D cutaway."""
    t0 = time.time()
    rng = random.Random(20261203)
    buckets: Dict[str, List[Tuple[float, float, float, float, int, int]]] = {}
    bg_layers: List[List[Tuple[float, float, float, float]]] = [[] for _ in range(5)]
    patch_layers: List[List[Tuple[float, float, float, float]]] = [[] for _ in range(5)]
    seen_bg = [0] * 5
    seen_bk: Dict[str, int] = {}
    px0, py0, px1, py1 = patch_box

    cur_net = ""
    in_net = False
    cur_bucket = "top_bus"
    cur_pol = 0

    with guides_path.open("r") as f:
        for line in f:
            s = line.strip()
            if not s:
                continue
            if s == "(":
                in_net = True
                continue
            if s == ")":
                in_net = False
                continue
            if not in_net:
                cur_net = s
                cur_bucket = classify_net_bucket(cur_net)
                cur_pol = hash(cur_net) & 1
                continue
            parts = s.split()
            if len(parts) != 5:
                continue
            lyr = LAYER_IDX.get(parts[4])
            if lyr is None:
                continue
            x0, y0 = int(parts[0]) * 0.001, int(parts[1]) * 0.001
            x1, y1 = int(parts[2]) * 0.001, int(parts[3]) * 0.001
            w, h = x1 - x0, y1 - y0
            if w >= h:
                ym = 0.5 * (y0 + y1)
                seg = (x0, ym, x1, ym)
            else:
                xm = 0.5 * (x0 + x1)
                seg = (xm, y0, xm, y1)

            # Capture real zoomed 180x180 um micro-patch wires!
            if len(patch_layers[lyr]) < 750 and (x1 > px0 and x0 < px1 and y1 > py0 and y0 < py1):
                cx0 = max(px0, min(px1, seg[0])) - px0
                cy0 = max(py0, min(py1, seg[1])) - py0
                cx1 = max(px0, min(px1, seg[2])) - px0
                cy1 = max(py0, min(py1, seg[3])) - py0
                if abs(cx1 - cx0) + abs(cy1 - cy0) >= 3.0:
                    patch_layers[lyr].append((cx0, cy0, cx1, cy1))

            seg_len = max(w, h)
            if seg_len < 14.0:
                continue
            if seg_len >= 28.0 or lyr >= 2:
                seen_bg[lyr] += 1
                bl = bg_layers[lyr]
                if len(bl) < max_bg_per_layer:
                    bl.append(seg)
                else:
                    j = rng.randrange(seen_bg[lyr])
                    if j < max_bg_per_layer:
                        bl[j] = seg

            seen_bk[cur_bucket] = seen_bk.get(cur_bucket, 0) + 1
            bk = buckets.setdefault(cur_bucket, [])
            item = (seg[0], seg[1], seg[2], seg[3], lyr, cur_pol)
            if len(bk) < max_per_bucket:
                bk.append(item)
            else:
                j = rng.randrange(seen_bk[cur_bucket])
                if j < max_per_bucket:
                    bk[j] = item

    bk_np = {k: np.asarray(v, dtype=np.float32) for k, v in buckets.items()}
    centroids: Dict[str, Tuple[float, float, int]] = {}
    for k, arr in bk_np.items():
        if len(arr) > 0:
            centroids[k] = (
                float(np.median(0.5 * (arr[:, 0] + arr[:, 2]))),
                float(np.median(0.5 * (arr[:, 1] + arr[:, 3]))),
                max(1, min(3, int(np.median(arr[:, 4])))),
            )
    bg_np = [np.asarray(bl, dtype=np.float32) if bl else np.zeros((0, 4), dtype=np.float32) for bl in bg_layers]
    patch_np = [np.asarray(pl, dtype=np.float32) if pl else np.zeros((0, 4), dtype=np.float32) for pl in patch_layers]
    print(f"[GUIDES] Parsed {guides_path.name} in {time.time()-t0:.2f}s | patch={[len(a) for a in patch_np]}", flush=True)
    return bk_np, bg_np, centroids, patch_np


def prerender_2d_silicon_layers(
    def_path: Path,
    logo_geom: dict,
    patch_box: Tuple[float, float, float, float] = (1760.0, 1420.0, 1940.0, 1600.0),
    canvas_w: int = 1040,
    canvas_h: int = 944,
) -> Tuple[Dict[str, np.ndarray], List[Tuple[float, float, float, float, str]]]:
    """Pre-rasterize ALL 245,925 real placed stdcells from 04_grt_logo.def into per-subsystem 2D NumPy layers!

    Also extracts real stdcell rectangles inside `patch_box` for the Prologue 3D micro-cutaway!
    Returns:
      - dom_masks: dict[domain -> float32 (H, W) density map 0..1] for ultra-fast ~4ms per-frame dynamic highlighting!
      - patch_cells: list of (x0, y0, x1, y1, domain) in local [0..180] um coords
    """
    t0 = time.time()
    dom_grids = {k: np.zeros((canvas_h, canvas_w), dtype=np.float32) for k in DOM_COL}
    sx = (canvas_w - 1) / DIE_W
    sy = (canvas_h - 1) / DIE_H
    px0, py0, px1, py1 = patch_box
    patch_cells: List[Tuple[float, float, float, float, str]] = []

    re_comp = re.compile(r"-\s+(\S+)\s+(\S+).*\(\s*(\d+)\s+(\d+)\s*\)")
    with def_path.open("r") as f:
        in_c = False
        for line in f:
            if line.startswith("COMPONENTS "):
                in_c = True
                continue
            if line.startswith("END COMPONENTS"):
                break
            if not in_c:
                continue
            m = re_comp.search(line)
            if not m:
                continue
            inst, mas = m.group(1), m.group(2)
            ml = mas.lower()
            if any(k in ml for k in ("fill", "tapvpwr", "decap", "sram", "agy_logo")):
                continue
            x = int(m.group(3)) * 0.001
            y = int(m.group(4)) * 0.001
            il = inst.lower()
            if any(k in il for k in ("u_memblock", "u_dcache", "u_dtlb", "u_ptw", "u_itlb")):
                dom = "memblock"
            elif any(k in il for k in ("u_bpu", "u_tage", "u_ubtb", "u_ittage", "u_ftq", "u_ras")):
                dom = "fe_bpu"
            elif any(k in il for k in ("u_icache", "u_ifu", "u_ibuf")):
                dom = "fe_ifu"
            elif any(k in il for k in ("u_dec", "u_rename", "u_rob", "u_rvc")):
                dom = "midend"
            elif any(k in il for k in ("u_iq", "u_prf", "u_alu", "u_bru", "u_mdu", "u_csr", "u_backend")):
                dom = "backend"
            elif "clk" in ml or il.startswith(("clk", "hold")):
                dom = "clk_tree"
            else:
                dom = "backend"

            # Fast 2x2 pixel splat (y inverted so y=0 is bottom)
            ix = int(x * sx)
            iy = canvas_h - 1 - int(y * sy)
            if 0 <= ix < canvas_w - 1 and 0 <= iy < canvas_h - 1:
                dom_grids[dom][iy:iy + 2, ix:ix + 2] = 1.0

            if len(patch_cells) < 520 and px0 <= x <= px1 - 4.0 and py0 <= y <= py1 - 3.33:
                cw = 4.8 if "df" in ml else (3.36 if "buf" in ml else 2.4)
                patch_cells.append((x - px0, y - py0, x - px0 + cw, y - py0 + 3.33, dom))

    print(f"[DEF2D] Rasterized 245k real cells into 6 domain maps in {time.time()-t0:.2f}s | patch_cells={len(patch_cells)}", flush=True)
    return dom_grids, patch_cells


class IsoCamera:
    def __init__(self, az_deg: float = -38.0, el_deg: float = 27.0, scale: float = 0.25, cx: float = 610.0, cy: float = 630.0, w_um: float = DIE_W, h_um: float = DIE_H):
        az = math.radians(az_deg)
        el = math.radians(el_deg)
        self.ca, self.sa = math.cos(az), math.sin(az)
        self.ce, self.se = math.cos(el), math.sin(el)
        self.scale = scale
        self.cx = cx
        self.cy = cy
        self.hw = w_um * 0.5
        self.hh = h_um * 0.5

    def proj_pt(self, x_um: float, y_um: float, z_px: float) -> Tuple[float, float]:
        u = x_um - self.hw
        v = y_um - self.hh
        xr = u * self.ca - v * self.sa
        yr = u * self.sa + v * self.ca
        return self.cx + xr * self.scale, self.cy - yr * self.scale * self.se - z_px

    def proj_segs(self, segs: np.ndarray, z_px: float) -> np.ndarray:
        if len(segs) == 0:
            return np.zeros((0, 4), dtype=np.float32)
        u0 = segs[:, 0] - self.hw
        v0 = segs[:, 1] - self.hh
        u1 = segs[:, 2] - self.hw
        v1 = segs[:, 3] - self.hh
        sx0 = self.cx + (u0 * self.ca - v0 * self.sa) * self.scale
        sy0 = self.cy - (u0 * self.sa + v0 * self.ca) * self.scale * self.se - z_px
        sx1 = self.cx + (u1 * self.ca - v1 * self.sa) * self.scale
        sy1 = self.cy - (u1 * self.sa + v1 * self.ca) * self.scale * self.se - z_px
        return np.stack([sx0, sy0, sx1, sy1], axis=1)


def draw_iso_box(draw: ImageDraw.ImageDraw, cam: IsoCamera, x0: float, y0: float, x1: float, y1: float, z0: float, z1: float, top_col, side_l, side_r, edge_col) -> None:
    p00_b, p10_b, p11_b, p01_b = cam.proj_pt(x0, y0, z0), cam.proj_pt(x1, y0, z0), cam.proj_pt(x1, y1, z0), cam.proj_pt(x0, y1, z0)
    p00_t, p10_t, p11_t, p01_t = cam.proj_pt(x0, y0, z1), cam.proj_pt(x1, y0, z1), cam.proj_pt(x1, y1, z1), cam.proj_pt(x0, y1, z1)
    draw.polygon([p00_b, p10_b, p10_t, p00_t], fill=side_l, outline=edge_col)
    draw.polygon([p10_b, p11_b, p11_t, p10_t], fill=side_r, outline=edge_col)
    draw.polygon([p00_t, p10_t, p11_t, p01_t], fill=top_col, outline=edge_col)


def draw_die_plane(draw: ImageDraw.ImageDraw, cam: IsoCamera, w_um: float, h_um: float, z_px: float, fill_rgba, edge_rgba) -> None:
    pts = [cam.proj_pt(0, 0, z_px), cam.proj_pt(w_um, 0, z_px), cam.proj_pt(w_um, h_um, z_px), cam.proj_pt(0, h_um, z_px)]
    draw.polygon(pts, fill=fill_rgba, outline=edge_rgba)


def draw_logo_3d(draw: ImageDraw.ImageDraw, gdraw: Optional[ImageDraw.ImageDraw], cam: IsoCamera, logo_geom: dict, z_m4: float, z_m5: float, spot: float) -> None:
    lx0, ly0 = 2640.24, 2264.40
    for rx0, ry0, rx1, ry1 in logo_geom.get("met4_rects", []):
        pts = [cam.proj_pt(lx0 + rx0, ly0 + ry0, z_m4), cam.proj_pt(lx0 + rx1, ly0 + ry0, z_m4),
               cam.proj_pt(lx0 + rx1, ly0 + ry1, z_m4), cam.proj_pt(lx0 + rx0, ly0 + ry1, z_m4)]
        draw.polygon(pts, fill=(56, 189, 248, int(145 + 105 * spot)))
    bpts = [cam.proj_pt(lx0, ly0, z_m5), cam.proj_pt(lx0 + 312.0, ly0, z_m5),
            cam.proj_pt(lx0 + 312.0, ly0 + 299.7, z_m5), cam.proj_pt(lx0, ly0 + 299.7, z_m5)]
    draw.polygon(bpts, fill=(10, 15, 28, 190), outline=(251, 191, 36, int(160 + 95 * spot)))
    for rx0, ry0, rx1, ry1 in logo_geom.get("met5_rects", []):
        pts = [cam.proj_pt(lx0 + rx0, ly0 + ry0, z_m5), cam.proj_pt(lx0 + rx1, ly0 + ry0, z_m5),
               cam.proj_pt(lx0 + rx1, ly0 + ry1, z_m5), cam.proj_pt(lx0 + rx0, ly0 + ry1, z_m5)]
        draw.polygon(pts, fill=(251, 191, 36, int(175 + 80 * spot)))
        if gdraw is not None and spot > 0.55:
            gdraw.polygon(pts, fill=(251, 191, 36, int(105 * spot)))


def composite_2d_silicon(
    dom_grids: Dict[str, np.ndarray],
    dom_boost: Dict[str, float],
    macro_glow: Dict[str, float],
    logo_geom: dict,
    somber: float = 0.0,
) -> Image.Image:
    """Fast composition of all 245,925 real placed stdcells + 8 OpenRAM + golden met5 Logo with vivid Neon Glow!"""
    h, w = next(iter(dom_grids.values())).shape
    rgb = np.zeros((h, w, 3), dtype=np.float32)
    rgb[:, :, 0] = 14.0 if somber < 0.35 else 24.0
    rgb[:, :, 1] = 24.0 if somber < 0.35 else 11.0
    rgb[:, :, 2] = 48.0 if somber < 0.35 else 26.0

    glow_rgb = np.zeros((h, w, 3), dtype=np.float32)
    for dom, grid in dom_grids.items():
        b = max(0.46, dom_boost.get(dom, 0.46)) if somber < 0.35 else max(0.28, dom_boost.get(dom, 0.28))
        cr, cg, cb = DOM_COL[dom]
        # Shift toward hot neon crimson-magenta during mispredict flush alert!
        if somber > 0.01 and dom != "clk_tree":
            cr = lerp(cr, 255.0 if b > 0.5 else 92.0, somber * 0.72)
            cg = lerp(cg, 46.0 if b > 0.5 else 54.0, somber * 0.78)
            cb = lerp(cb, 99.0 if b > 0.5 else 88.0, somber * 0.78)
        gain = 1.28 if b > 0.72 else 1.05
        rgb[:, :, 0] += grid * cr * b * gain
        rgb[:, :, 1] += grid * cg * b * gain
        rgb[:, :, 2] += grid * cb * b * gain
        if b > 0.72:
            glow_rgb[:, :, 0] += grid * cr * 0.45
            glow_rgb[:, :, 1] += grid * cg * 0.45
            glow_rgb[:, :, 2] += grid * cb * 0.45

    # Fast 1/4-res neon bloom over blazing active silicon domains!
    if np.max(glow_rgb) > 5.0:
        g_small = Image.fromarray(np.clip(glow_rgb, 0, 255).astype(np.uint8), mode="RGB").resize((w // 4, h // 4), Image.BILINEAR)
        g_blur = g_small.filter(ImageFilter.GaussianBlur(radius=4.0)).resize((w, h), Image.BILINEAR)
        rgb += np.asarray(g_blur, dtype=np.float32) * 0.65

    img = Image.fromarray(np.clip(rgb, 0, 255).astype(np.uint8), mode="RGB")
    draw = ImageDraw.Draw(img, "RGBA")
    sx = (w - 1) / DIE_W
    sy = (h - 1) / DIE_H

    # Neon die border
    b_col = (255, 46, 99) if somber > 0.35 else (0, 240, 255)
    draw.rectangle((0, 0, w - 1, h - 1), outline=(*b_col, 140), width=4)
    draw.rectangle((2, 2, w - 3, h - 3), outline=(min(255, b_col[0] + 80), min(255, b_col[1] + 80), min(255, b_col[2] + 80), 245), width=2)

    # 8 OpenRAM macros + real Antigravity met5 logo
    for mid, mlbl, dom, mx0, my0, mw, mh, (mr, mg, mb) in MACROS:
        x0, x1 = int(mx0 * sx), int((mx0 + mw) * sx)
        y1, y0 = h - 1 - int(my0 * sy), h - 1 - int((my0 + mh) * sy)
        if dom == "logo":
            spot = macro_glow.get("logo", 0.90)
            draw.rectangle((x0 - 2, y0 - 2, x1 + 2, y1 + 2), outline=(255, 212, 48, 120), width=3)
            draw.rectangle((x0, y0, x1, y1), fill=(18, 24, 46, 248), outline=(255, 224, 92, int(205 + 50 * spot)), width=2)
            for rx0, ry0, rx1, ry1 in logo_geom.get("met4_rects", []):
                draw.rectangle((int((mx0 + rx0) * sx), h - 1 - int((my0 + ry1) * sy),
                                int((mx0 + rx1) * sx), h - 1 - int((my0 + ry0) * sy)), fill=(0, 240, 255, 248))
            for rx0, ry0, rx1, ry1 in logo_geom.get("met5_rects", []):
                draw.rectangle((int((mx0 + rx0) * sx), h - 1 - int((my0 + ry1) * sy),
                                int((mx0 + rx1) * sx), h - 1 - int((my0 + ry0) * sy)), fill=(255, 218, 56, 255))
        else:
            gl = macro_glow.get(dom, 0.48)
            draw.rectangle((x0, y0, x1, y1), fill=(int(24 + mr * (0.22 + 0.48 * gl)), int(34 + mg * (0.22 + 0.48 * gl)), int(62 + mb * (0.22 + 0.48 * gl)), 246),
                           outline=(min(255, mr + 40), min(255, mg + 40), min(255, mb + 40), int(180 + 75 * gl)), width=2)
    return img


def draw_3d_metal_stack(
    img: Image.Image,
    cam: IsoCamera,
    z_layers: List[float],
    bg_np: List[np.ndarray],
    bk_np: Dict[str, np.ndarray],
    active_buckets: Dict[str, Tuple[float, str]],
    macro_glow: Dict[str, float],
    logo_geom: dict,
    logo_spot: float,
    frame_idx: int,
    fonts: Dict[str, ImageFont.FreeTypeFont],
    somber: float = 0.0,
) -> Image.Image:
    draw = ImageDraw.Draw(img, "RGBA")
    # Silicon substrate slab (luminous deep cobalt slate)
    draw_iso_box(
        draw, cam, 0, 0, DIE_W, DIE_H, 0.0, 14.0,
        top_col=(28, 42, 68, 248), side_l=(18, 28, 48, 255), side_r=(13, 21, 38, 255),
        edge_col=(96, 152, 224, 200),
    )
    # 8 Extruded 3D OpenRAM SRAM blocks
    for mid, mlbl, dom, mx0, my0, mw, mh, (mr, mg, mb) in MACROS:
        if dom == "logo":
            continue
        gl = macro_glow.get(dom, 0.40)
        draw_iso_box(
            draw, cam, mx0, my0, mx0 + mw, my0 + mh, 14.0, 32.0,
            top_col=(int(28 + mr * (0.28 + 0.54 * gl)), int(40 + mg * (0.28 + 0.54 * gl)), int(66 + mb * (0.28 + 0.54 * gl)), 242),
            side_l=(int(18 + mr * 0.24), int(26 + mg * 0.24), int(46 + mb * 0.24), 248),
            side_r=(int(14 + mr * 0.16), int(20 + mg * 0.16), int(34 + mb * 0.16), 248),
            edge_col=(min(255, mr + 35), min(255, mg + 35), min(255, mb + 35), int(165 + 90 * gl)),
        )

    glow_img = Image.new("RGBA", (WIDTH, HEIGHT), (0, 0, 0, 0))
    gdraw = ImageDraw.Draw(glow_img, "RGBA")

    active_by_layer: List[List[Tuple[np.ndarray, Tuple[int, int, int], float]]] = [[] for _ in range(5)]
    for bname, (inten, mode) in active_buckets.items():
        if inten <= 0.05 or bname not in bk_np:
            continue
        arr = bk_np[bname]
        if len(arr) == 0:
            continue
        n_pick = min(len(arr), max(40, int(185 * inten)))
        stride = max(1, len(arr) // n_pick)
        off = (frame_idx * 19 + hash(bname)) % stride
        sub = arr[off::stride][:n_pick]
        for lyr in range(5):
            mask = sub[:, 4] == lyr
            if not np.any(mask):
                continue
            s_lyr = sub[mask]
            if mode == "crimson":
                active_by_layer[lyr].append((s_lyr[:, :4], (251, 82, 112), inten))
            elif mode == "gold":
                active_by_layer[lyr].append((s_lyr[:, :4], (253, 214, 72), inten))
            elif mode == "violet":
                active_by_layer[lyr].append((s_lyr[:, :4], (212, 152, 255), inten))
            else:
                m0 = s_lyr[:, 5] == 0
                if np.any(m0):
                    active_by_layer[lyr].append((s_lyr[m0, :4], (56, 226, 250), inten))
                if np.any(~m0):
                    active_by_layer[lyr].append((s_lyr[~m0, :4], (74, 232, 174), inten))

    for lyr in range(5):
        z = z_layers[lyr]
        br, bg, bb = LAYER_BG_RGB[lyr]
        if somber > 0.1:
            br, bg, bb = int(lerp(br, 128, somber * 0.5)), int(lerp(bg, 76, somber * 0.6)), int(lerp(bb, 90, somber * 0.6))
        draw_die_plane(draw, cam, DIE_W, DIE_H, z, fill_rgba=(br // 3, bg // 3, bb // 3, 36), edge_rgba=(br, bg, bb, 165))
        lx, ly = cam.proj_pt(0, DIE_H, z)
        draw.text((lx - 44, ly - 7), LAYER_NAMES[lyr], font=fonts["mono_xs"], fill=(min(255, br + 65), min(255, bg + 65), min(255, bb + 65), 248))

        bg_segs = bg_np[lyr]
        if len(bg_segs) > 0:
            step = max(1, len(bg_segs) // 1250)
            proj_bg = cam.proj_segs(bg_segs[::step], z)
            lc = (min(255, br + 35), min(255, bg + 35), min(255, bb + 35), 135 if lyr < 4 else 195)
            for row in proj_bg:
                draw.line([(float(row[0]), float(row[1])), (float(row[2]), float(row[3]))], fill=lc, width=1)

        if lyr == 4:
            draw_logo_3d(draw, gdraw, cam, logo_geom, z_layers[3], z_layers[4], logo_spot)
            if logo_spot > 0.92:
                hx, hy = cam.proj_pt(2796.0, 2414.0, z_layers[4])
                pulse = 0.75 + 0.25 * math.sin(frame_idx * 0.12)
                gdraw.ellipse((hx - 58, hy - 36, hx + 58, hy + 36), fill=(253, 214, 72, int(88 * pulse)))

        for seg_arr, (cr, cg, cb), inten in active_by_layer[lyr]:
            proj_a = cam.proj_segs(seg_arr, z)
            ac = int(min(255, 215 + 40 * inten))
            ag = int(min(240, 120 + 115 * inten))
            for row in proj_a:
                p0, p1 = (float(row[0]), float(row[1])), (float(row[2]), float(row[3]))
                gdraw.line([p0, p1], fill=(cr, cg, cb, ag), width=3)
                draw.line([p0, p1], fill=(min(255, cr + 55), min(255, cg + 55), min(255, cb + 55), ac), width=1)

    bloom = glow_img.filter(ImageFilter.GaussianBlur(radius=4.0))
    base_rgb = np.asarray(img, dtype=np.int16)
    bl = np.asarray(bloom, dtype=np.float32)
    comp = np.clip(base_rgb + bl[:, :, :3] * (bl[:, :, 3:4] / 255.0) * 1.28, 0, 255).astype(np.uint8)
    return Image.fromarray(comp, mode="RGB")


def draw_prologue_split(
    t: float,
    frame_idx: int,
    bg_np: List[np.ndarray],
    bk_np: Dict[str, np.ndarray],
    patch_np: List[np.ndarray],
    patch_cells: List[Tuple[float, float, float, float, str]],
    logo_geom: dict,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """0.0 - 11.0s: Split-screen 3D 5-metal-layer exploded full chip (Left) + real 180x180 um 3D cell/metal patch (Right)."""
    img = get_neon_canvas(0.0)
    draw = ImageDraw.Draw(img, "RGBA")
    p_exp = smoothstep((t - 0.5) / 5.2)
    p_right = smoothstep((t - 2.0) / 3.0)

    # Panel frames (luminous electric-neon double-halo frames!)
    neon_rrect(draw, (38, 128, 944, 932), r=10, fill=(18, 30, 56, 205), glow_rgb=(0, 240, 255), intensity=0.85)
    neon_rrect(draw, (976, 128, 1882, 932), r=10, fill=(18, 30, 56, 205), glow_rgb=(217, 70, 239), intensity=0.85)

    # Top Title Header
    draw.text((42, 30), "CoreKernel-O2 · SKY130A 130nm 三维真硅片版图", font=fonts["hero"], fill=(252, 254, 255, 255))
    draw.text((42, 78), "core_cpu_asic_top  /  3250 × 2950 µm (9.59 mm²)  /  245,925 StdCells + 8× OpenRAM + DRC=0 met5 Logo", font=fonts["mono_sm"], fill=(165, 232, 255, 248))
    neon_rrect(draw, (1554, 34, 1880, 76), r=6, fill=(38, 30, 18, 210), glow_rgb=(255, 212, 48), intensity=0.9)
    draw.text((1574, 44), "SKY130 HS 12T · v1.2", font=fonts["mono_lg"], fill=(255, 224, 92, 255))

    # Left panel: full-chip 5-metal-layer vertical explosion
    draw.text((62, 146), "全芯片五层金属 · 3D 分解视图（246,478 真实绕线）", font=fonts["h3"], fill=(226, 234, 245, 250))
    cam_l = IsoCamera(az_deg=-38.0 + 3.0 * math.sin(t * 0.22), el_deg=27.0, scale=0.200, cx=494.0, cy=680.0)
    z_step = 8.0 + 52.0 * p_exp
    z_layers = [22.0 + i * z_step for i in range(5)]
    img = draw_3d_metal_stack(
        img, cam_l, z_layers, bg_np, bk_np,
        active_buckets={"clk_tree": (0.34 * p_exp, "toggle")},
        macro_glow={"bpu": 0.58 * p_exp, "icache": 0.58 * p_exp, "dcache": 0.58 * p_exp, "logo": 0.95 * p_exp},
        logo_geom=logo_geom, logo_spot=0.6 + 0.4 * p_exp, frame_idx=frame_idx, fonts=fonts,
    )
    draw = ImageDraw.Draw(img, "RGBA")

    # Right panel: real 180 x 180 um 3D extruded stdcells + met1..met5 cutaway!
    draw.text((1000, 146), "中后端局部微距 · 180 × 180 µm 真实单元与金属叠层", font=fonts["h3"], fill=(226, 234, 245, 250))
    cam_r = IsoCamera(az_deg=-42.0 + 4.0 * math.sin(t * 0.25 + 1.0), el_deg=29.0, scale=3.08, cx=1432.0, cy=682.0, w_um=180.0, h_um=180.0)
    draw_iso_box(
        draw, cam_r, 0, 0, 180.0, 180.0, 0.0, 16.0,
        top_col=(28, 42, 68, 248), side_l=(18, 28, 48, 255), side_r=(13, 21, 38, 255), edge_col=(96, 152, 224, 200),
    )
    # Draw real extruded standard cells on substrate (z=16..26)
    for cx0, cy0, cx1, cy1, dom in patch_cells[:320]:
        cr, cg, cb = DOM_COL.get(dom, (56, 189, 248))
        draw_iso_box(
            draw, cam_r, cx0, cy0, cx1, cy1, 16.0, 26.0,
            top_col=(min(255, int(cr * 0.92)), min(255, int(cg * 0.92)), min(255, int(cb * 0.92)), 245),
            side_l=(int(cr * 0.62), int(cg * 0.62), int(cb * 0.62), 248),
            side_r=(int(cr * 0.42), int(cg * 0.42), int(cb * 0.42), 248),
            edge_col=(min(255, cr + 45), min(255, cg + 45), min(255, cb + 45), 175),
        )
    # Draw 5 real floating metal wire layers directly from 04_grt_logo.guides + SKY130A Plan C met4/met5 PDN grid!
    zr_step = 10.0 + 44.0 * p_right
    for lyr in range(5):
        z = 36.0 + lyr * zr_step
        br, bg, bb = LAYER_BG_RGB[lyr]
        draw_die_plane(draw, cam_r, 180.0, 180.0, z, fill_rgba=(br // 3, bg // 3, bb // 3, 30), edge_rgba=(br, bg, bb, 155))
        lx, ly = cam_r.proj_pt(0.0, 180.0, z)
        draw.text((lx - 42, ly - 7), LAYER_NAMES[lyr], font=fonts["mono_xs"], fill=(min(255, br + 65), min(255, bg + 65), min(255, bb + 65), 248))
        psegs = patch_np[lyr]
        if len(psegs) > 0:
            proj = cam_r.proj_segs(psegs[:420], z)
            w_px = 1 if lyr < 2 else (2 if lyr < 4 else 4)
            col = (min(255, br + 55), min(255, bg + 55), min(255, bb + 55), 210 if lyr < 4 else 245)
            for row in proj:
                draw.line([(float(row[0]), float(row[1])), (float(row[2]), float(row[3]))], fill=col, width=w_px)
        # Overlay SKY130A Plan C met4 vertical & met5 horizontal PDN power/ground straps (VDD/VSS pitch ~45 um)
        if lyr == 3:
            for xp in (26.0, 74.0, 122.0, 162.0):
                p0, p1 = cam_r.proj_pt(xp, 2.0, z), cam_r.proj_pt(xp, 178.0, z)
                draw.line([p0, p1], fill=(104, 232, 224, 210), width=3)
        elif lyr == 4:
            for yp, is_vdd in ((20.0, True), (56.0, False), (92.0, True), (128.0, False), (160.0, True)):
                p0, p1 = cam_r.proj_pt(2.0, yp, z), cam_r.proj_pt(178.0, yp, z)
                col_p = (253, 212, 72, 245) if is_vdd else (235, 172, 62, 220)
                draw.line([p0, p1], fill=col_p, width=5)
                if is_vdd:
                    draw.line([p0, p1], fill=(254, 249, 195, 195), width=1)

    # Bottom metal legend bar
    lx = 52
    for i, nm in enumerate(LAYER_NAMES):
        br, bg, bb = LAYER_BG_RGB[i]
        draw.rectangle((lx, 962, lx + 16, 976), fill=(min(255, br + 45), min(255, bg + 45), min(255, bb + 45), 255))
        draw.text((lx + 24, 960), nm, font=fonts["mono"], fill=(226, 234, 245, 248))
        lx += 96
    draw.text((980, 960), "真实 SKY130A 5 层金属绕线 + 245,925 合法化标准单元 · 零修饰真实几何", font=fonts["body"], fill=(196, 210, 230, 245))
    return np.asarray(img, dtype=np.uint8)


def draw_dashboard_widget(
    draw: ImageDraw.ImageDraw,
    x0: int, y0: int, x1: int, y1: int,
    ipc_bars: List[int],          # instantaneous IPC bars (0, 1, 2)
    ipc_mean: List[float],        # rolling mean IPC curve (0..2.0)
    time_scale_lbl: str,
    clk_str: str,
    br_acc: float,
    cache_miss_str: str,
    flush_marker_idx: Optional[int],
    somber: float,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> None:
    """Compact persistent real-time telemetry dashboard (multi-time-scale: 100ns -> 10us -> 10ms -> 1.0s)."""
    bd_col = (251, 82, 112, 235) if somber > 0.35 else (72, 102, 146, 230)
    rrect(draw, (x0, y0, x1, y1), r=8, fill=(19, 29, 48, 244), outline=bd_col, width=1)

    # Header row: Title + 4-Tier Multi-Time-Scale Selector ([100ns] [10us] [10ms] [1.0s])
    draw.text((x0 + 16, y0 + 10), "实时性能仪表盘（瞬时 + 滚动均值 IPC）", font=fonts["small"], fill=(210, 222, 238, 250))
    tiers = [("100ns", "100 ns"), ("10µs", "10 µs"), ("10ms", "10 ms"), ("1.0s", "1.0 s")]
    tw = 56
    tx_start = x1 - 14 - len(tiers) * (tw + 4)
    for ti, (tlbl, tkey) in enumerate(tiers):
        tx0 = tx_start + ti * (tw + 4)
        active = tkey in time_scale_lbl
        if active:
            ac = (251, 82, 112) if somber > 0.35 else (56, 204, 252)
            rrect(draw, (tx0, y0 + 7, tx0 + tw, y0 + 29), r=4, fill=(*ac, 90), outline=(*ac, 245), width=1)
            draw.text((tx0 + 8, y0 + 11), tlbl, font=fonts["mono_xs"], fill=(252, 254, 255, 255))
        else:
            rrect(draw, (tx0, y0 + 7, tx0 + tw, y0 + 29), r=4, fill=(26, 39, 62, 220), outline=(58, 82, 116, 185), width=1)
            draw.text((tx0 + 8, y0 + 11), tlbl, font=fonts["mono_xs"], fill=(168, 186, 210, 225))

    # Plot area (IPC 0.0 .. 2.0)
    gx0, gy0, gx1, gy1 = x0 + 44, y0 + 38, x1 - 16, y1 - 66
    draw.rectangle((gx0, gy0, gx1, gy1), fill=(14, 22, 38, 248), outline=(52, 74, 108, 215), width=1)
    # Horizontal reference grid lines (0.0, 1.0, 2.0)
    for val, lbl in ((2.0, "2.0"), (1.0, "1.0"), (0.0, "0.0")):
        gy = int(gy1 - (val / 2.15) * (gy1 - gy0))
        draw.line([(gx0, gy), (gx1, gy)], fill=(48, 68, 98, 205), width=1)
        draw.text((x0 + 14, gy - 7), lbl, font=fonts["mono_xs"], fill=(168, 186, 210, 245))

    n = len(ipc_mean)
    if n >= 2:
        bw = (gx1 - gx0 - 8) / float(max(1, n))
        # Instantaneous IPC bars (0, 1, 2)
        for i, bv in enumerate(ipc_bars[:n]):
            if bv <= 0:
                continue
            bx = gx0 + 4 + i * bw
            bh = (min(2.0, bv) / 2.15) * (gy1 - gy0)
            bcol = (251, 82, 112, 145) if (flush_marker_idx is not None and abs(i - flush_marker_idx) <= 2) else (56, 218, 248, 125)
            draw.rectangle((int(bx), int(gy1 - bh), int(bx + max(2, bw - 2)), gy1 - 1), fill=bcol)

        # Rolling Mean IPC smooth polyline + luminous neon under-curve glow!
        pts = []
        for i, mv in enumerate(ipc_mean):
            px = gx0 + 4 + (i + 0.5) * bw
            py = gy1 - (min(2.05, max(0.0, mv)) / 2.15) * (gy1 - gy0)
            pts.append((px, py))
        # Soft luminous area fill under the rolling IPC curve
        area_poly = [(pts[0][0], gy1 - 1)] + pts + [(pts[-1][0], gy1 - 1)]
        draw.polygon(area_poly, fill=(255, 46, 99, 44) if somber > 0.35 else (0, 240, 255, 34))
        # Extra crimson highlight over flush cliff zone!
        if flush_marker_idx is not None and somber > 0.25:
            s0 = max(0, flush_marker_idx - 5)
            s1 = min(len(pts) - 1, flush_marker_idx + 4)
            poly = [(pts[s0][0], gy1 - 1)] + pts[s0:s1 + 1] + [(pts[s1][0], gy1 - 1)]
            draw.polygon(poly, fill=(255, 46, 99, 82))
        lcol = (255, 46, 99, 255) if somber > 0.35 else (255, 224, 72, 255)
        draw.line(pts, fill=(lcol[0], lcol[1], lcol[2], 95), width=7)
        draw.line(pts, fill=lcol, width=3)
        # Highlight latest dot
        lx, ly = pts[-1]
        draw.ellipse((lx - 4, ly - 4, lx + 4, ly + 4), fill=(255, 255, 255, 255), outline=lcol, width=2)
        # Annotate mispredict flush cliff explicitly!
        if flush_marker_idx is not None and 0 <= flush_marker_idx < len(pts):
            fx, fy = pts[flush_marker_idx]
            draw.ellipse((fx - 6, fy - 6, fx + 6, fy + 6), fill=(251, 82, 112, 255), outline=(255, 255, 255, 235), width=1)
            tag_x = max(gx0 + 6, min(gx1 - 108, fx - 44))
            tag_y = max(gy0 + 4, fy - 28)
            rrect(draw, (tag_x - 4, tag_y - 2, tag_x + 98, tag_y + 18), r=3, fill=(110, 22, 42, 235), outline=(251, 82, 112, 245), width=1)
            draw.text((tag_x + 2, tag_y), "FLUSH 骤降!", font=fonts["tiny"], fill=(255, 224, 230, 255))

    # Bottom 3 compact telemetry gauges (Clock / Branch Accuracy / Cache Miss)
    my = y1 - 56
    cur_ipc = ipc_mean[-1] if ipc_mean else 0.0
    cols = [
        ("等效时钟", clk_str, (72, 226, 252, 255) if somber < 0.3 else (253, 180, 192, 255)),
        ("均值 IPC / 分支率", f"{cur_ipc:.2f}  ·  {br_acc:.1f}%", (253, 224, 71, 255) if somber < 0.3 else (251, 82, 112, 255)),
        ("L1 Cache / TLB", cache_miss_str, (212, 152, 255, 255)),
    ]
    cw = (x1 - x0 - 32) // 3
    for ci, (k, v, vc) in enumerate(cols):
        cx = x0 + 16 + ci * cw
        draw.text((cx, my), k, font=fonts["tiny"], fill=(186, 202, 224, 245))
        draw.text((cx, my + 18), v, font=fonts["mono"], fill=vc)


def draw_synced_logic_mini(
    draw: ImageDraw.ImageDraw,
    x0: int, y0: int, x1: int, y1: int,
    active_doms: Dict[str, float],
    bpu_expand: float,
    somber: float,
    status_badge: str,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> None:
    """Compact synchronized 5-domain logic block diagram (1:1 color-synced with left physical silicon!)."""
    rrect(draw, (x0, y0, x1, y1), r=8, fill=(19, 29, 48, 244), outline=(66, 94, 136, 225), width=1)
    draw.text((x0 + 14, y0 + 8), "同步逻辑微架构框图（与左屏真硅片 1:1 联动）", font=fonts["small"], fill=(210, 222, 238, 248))
    if status_badge:
        bc = (251, 82, 112) if somber > 0.3 else (52, 224, 168)
        rrect(draw, (x1 - 156, y0 + 6, x1 - 12, y0 + 28), r=4, fill=(*bc, 68), outline=(*bc, 240), width=1)
        draw.text((x1 - 148, y0 + 9), status_badge, font=fonts["tiny"], fill=(252, 254, 255, 255))

    w = x1 - x0 - 28
    h = y1 - y0 - 44
    cw = (w - 24) // 3
    ch = (h - 12) // 2
    bx = [x0 + 14, x0 + 14 + cw + 12, x0 + 14 + 2 * (cw + 12)]
    by = [y0 + 34, y0 + 34 + ch + 12]

    blocks = [
        (bx[0], by[0], cw, ch, "fe_bpu",   "BPU · 3级覆写",  "S1 uBTB · S2 TAGE · S3 ITTAGE" if bpu_expand > 0.3 else "TAGE-SC-L · 16-FTQ"),
        (bx[0], by[1], cw, ch, "fe_ifu",   "L1 I$ · IFU",   "4KB VIPT · 64b→2W"),
        (bx[1], by[0], cw, ch, "midend",   "2W Decode/Ren", "sRAT · 4-Chkpt 回滚"),
        (bx[1], by[1], cw, ch, "midend",   "32-ROB 提交",   "乱序完工 · 严格双退休"),
        (bx[2], by[0], cw, ch, "backend",  "3×8 IQ · EX",   "64-PRF · CDB 唤醒"),
        (bx[2], by[1], cw, ch, "memblock", "MemBlock D$",   "8-LQ/SQ · Sv32 TLB"),
    ]
    for rx, ry, rw, rh, dom, t1, t2 in blocks:
        act = active_doms.get(dom, 0.25)
        is_hot = act > 0.60
        cr, cg, cb = DOM_COL[dom]
        if somber > 0.3 and is_hot:
            cr, cg, cb = (255, 46, 99)
        if is_hot:
            neon_rrect(draw, (rx, ry, rx + rw, ry + rh), r=6, fill=(cr, cg, cb, 78), glow_rgb=(cr, cg, cb), intensity=0.95)
            draw.text((rx + 8, ry + 8), t1, font=fonts["small"], fill=(255, 255, 255, 255))
            draw.text((rx + 8, ry + 30), t2, font=fonts["tiny"], fill=(225, 245, 255, 250))
        else:
            # Quiet, decluttered inactive block: clean minimal title only so focus pops!
            rrect(draw, (rx, ry, rx + rw, ry + rh), r=6, fill=(cr, cg, cb, 28), outline=(cr, cg, cb, 125), width=1)
            draw.text((rx + 8, ry + 18), t1, font=fonts["small"], fill=(186, 206, 232, 225))

    # Clean connecting arrows
    ac = (138, 174, 220, 220)
    draw.line([(bx[0] + cw // 2, by[0] + ch), (bx[0] + cw // 2, by[1])], fill=ac, width=2)
    draw.line([(bx[0] + cw, by[1] + ch // 2), (bx[1], by[0] + ch // 2)], fill=ac, width=2)
    draw.line([(bx[1] + cw, by[0] + ch // 2), (bx[2], by[0] + ch // 2)], fill=ac, width=2)
    draw.line([(bx[2] + cw // 2, by[0] + ch), (bx[2] + cw // 2, by[1])], fill=ac, width=2)
    draw.line([(bx[2], by[1] + ch // 2), (bx[1] + cw, by[1] + ch // 2)], fill=ac, width=2)


def draw_act1_dropin(
    t: float,
    dom_grids: Dict[str, np.ndarray],
    logo_geom: dict,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """11.0 - 22.0s: Focused Hero-Block Architecture -> Luminous Neon Drop-In onto Plan C silicon -> Fast -> Bullet-Time."""
    img = get_neon_canvas(0.0)
    draw = ImageDraw.Draw(img, "RGBA")

    # Top header
    draw.text((42, 28), "COREKERNEL-O2 · 从逻辑架构到真实硅片", font=fonts["h1"], fill=(252, 254, 255, 255))
    draw.text((42, 66), "SKY130A 130nm · 聚焦核心模块 → 1:1 投影落位真实物理版图", font=fonts["mono_sm"], fill=(165, 232, 255, 248))

    # Silicon target bounding box on left-center (x: 80..1120, y: 102..1046) -> 1040x944
    sil_x0, sil_y0, sil_w, sil_h = 80, 102, 1040, 944

    # Phase 1a (11.0 - 14.5s): Focused sequential spotlight on 3 hero blocks (minimal text on non-focused blocks!)
    # Phase 1b (14.5 - 18.0s): Luminous neon drop-in beams lock all 5 blocks onto their Plan C silicon zones!
    # Phase 1c (18.0 - 22.0s): Fast macro run (156.9 MHz) decelerating into Bullet-Time (0.4 Hz)!
    p_drop = smoothstep((t - 14.5) / 3.2)

    # Which hero block is spotlighted during 11.0..14.5s?
    if t < 12.2:
        hero_dom = "fe_bpu"
    elif t < 13.4:
        hero_dom = "midend"
    elif t < 14.5:
        hero_dom = "memblock"
    else:
        hero_dom = "all"

    if t < 18.0:
        sil_alpha = 0.28 + 0.72 * p_drop
        dom_boost = {
            k: (1.05 if (hero_dom == k or hero_dom == "all") else 0.34) * (0.55 + 0.45 * sil_alpha)
            for k in DOM_COL
        }
        macro_gl = {"bpu": 0.9 if hero_dom in ("fe_bpu", "all") else 0.35,
                    "icache": 0.45 + 0.4 * p_drop,
                    "dcache": 0.9 if hero_dom in ("memblock", "all") else 0.35,
                    "logo": 0.92}
    else:
        v = (t - 18.0) / 4.0
        wave_f = lerp(9.0, 0.8, smoothstep(v))
        ph = t * wave_f * 2.0 * math.pi
        dom_boost = {
            "fe_bpu":   0.45 + 0.65 * (0.5 + 0.5 * math.sin(ph)),
            "fe_ifu":   0.45 + 0.65 * (0.5 + 0.5 * math.sin(ph - 1.0)),
            "midend":   0.45 + 0.65 * (0.5 + 0.5 * math.sin(ph - 2.0)),
            "backend":  0.45 + 0.65 * (0.5 + 0.5 * math.sin(ph - 3.0)),
            "memblock": 0.45 + 0.65 * (0.5 + 0.5 * math.sin(ph - 4.0)),
            "clk_tree": 0.55,
        }
        macro_gl = {"bpu": dom_boost["fe_bpu"], "icache": dom_boost["fe_ifu"], "dcache": dom_boost["memblock"], "logo": 0.95}

    sil_img = composite_2d_silicon(dom_grids, dom_boost, macro_gl, logo_geom)
    img.paste(sil_img, (sil_x0, sil_y0))
    draw = ImageDraw.Draw(img, "RGBA")

    # 5 Decluttered Architecture Cards: ONLY the spotlighted hero shows detail text; others stay clean minimal labels!
    drop_blocks = [
        ((130, 180, 470, 440),  (sil_x0 + 18,  sil_y0 + 18,  sil_x0 + 420, sil_y0 + 540), "fe_bpu",   "BPU · 三级覆写预测",   "94.3% 命中 · 4×1KB TAGE"),
        ((130, 480, 470, 720),  (sil_x0 + 18,  sil_y0 + 560, sil_x0 + 430, sil_y0 + 920), "fe_ifu",   "L1 I$ 取指",          ""),
        ((505, 220, 765, 680),  (sil_x0 + 430, sil_y0 + 280, sil_x0 + 650, sil_y0 + 780), "midend",   "2W 重命名 + 32-ROB",  "64-PRF 解假依赖 · 顺序提交"),
        ((800, 180, 1110, 440), (sil_x0 + 658, sil_y0 + 120, sil_x0 + 840, sil_y0 + 500), "backend",  "3×8 IQ 乱序执行",     ""),
        ((800, 480, 1110, 720), (sil_x0 + 610, sil_y0 + 520, sil_x0 + 1020, sil_y0 + 920),"memblock", "MemBlock · Sv32",     "8/16-TLB 2.79× · 4KB D$"),
    ]
    if p_drop < 0.99:
        card_alpha = 1.0 - smoothstep((p_drop - 0.65) / 0.35)
        for sb, eb, dom, bt, bs in drop_blocks:
            cr, cg, cb = DOM_COL[dom]
            focused = (hero_dom == dom) or (hero_dom == "all")
            cx0 = lerp(sb[0], eb[0], p_drop)
            cy0 = lerp(sb[1], eb[1], p_drop)
            cx1 = lerp(sb[2], eb[2], p_drop)
            cy1 = lerp(sb[3], eb[3], p_drop)
            if 0.05 < p_drop < 0.92:
                beam_a = int(85 * math.sin(p_drop * math.pi))
                draw.polygon([(cx0, cy1), (cx1, cy1), (eb[2], eb[3]), (eb[0], eb[3])], fill=(cr, cg, cb, beam_a))
            if focused:
                neon_rrect(draw, (cx0, cy0, cx1, cy1), r=10, fill=(cr, cg, cb, int(72 * card_alpha)), glow_rgb=(cr, cg, cb), intensity=card_alpha)
            else:
                rrect(draw, (cx0, cy0, cx1, cy1), r=10, fill=(cr, cg, cb, int(24 * card_alpha)), outline=(cr, cg, cb, int(135 * card_alpha)), width=1)
            if card_alpha > 0.25:
                show_sub = bool(bs) and (hero_dom == dom)
                pill_h = 66 if show_sub else 38
                rrect(draw, (cx0 + 10, cy0 + 10, min(cx1 - 10, cx0 + 236), cy0 + 10 + pill_h), r=6, fill=(14, 22, 42, int(195 * card_alpha)))
                draw.text((cx0 + 18, cy0 + 18), bt, font=fonts["h3"] if focused else fonts["small"],
                          fill=(255, 255, 255, int(255 * card_alpha)) if focused else (196, 214, 238, int(210 * card_alpha)))
                if show_sub:
                    draw.text((cx0 + 18, cy0 + 46), bs, font=fonts["mono_sm"], fill=(min(255, cr + 90), min(255, cg + 90), min(255, cb + 90), int(250 * card_alpha)))

    # Right minimalist panel (x: 1180..1878)
    px0, py0, px1, py1 = 1180, 102, 1878, 968
    neon_rrect(draw, (px0, py0, px1, py1), r=12, fill=(18, 30, 56, 212), glow_rgb=(0, 240, 255), intensity=0.80)
    if t < 12.2:
        tt, ss = "① 前端亮点 · 三级覆写预测", "uBTB → 4×1KB TAGE-SC-L → ITTAGE，命中率 94.3%"
        clk_s, ts_l = "重点聚焦", "100 ns"
        ipc_m, ipc_b = [0.0] * 24, [0] * 24
    elif t < 13.4:
        tt, ss = "② 中核亮点 · 2W 乱序重命名", "64-PRF 解假依赖，32-ROB 保精确顺序提交"
        clk_s, ts_l = "重点聚焦", "100 ns"
        ipc_m, ipc_b = [0.0] * 24, [0] * 24
    elif t < 14.5:
        tt, ss = "③ 访存亮点 · Sv32 虚拟内存", "8I/16D-TLB 为 Linux 5.0 提速 2.79×"
        clk_s, ts_l = "重点聚焦", "10 ms"
        ipc_m, ipc_b = [0.0] * 24, [0] * 24
    elif t < 18.0:
        tt, ss = "逻辑架构 → 真硅片 1:1 映射", "五大模块精准落位 Plan C 245,925 真实单元"
        clk_s, ts_l = "空间映射", "100 ns"
        ipc_m = [0.4 + 0.8 * p_drop * (i / 24.0) for i in range(24)]
        ipc_b = [1 if i % 2 == 0 else 2 for i in range(24)]
    else:
        v = (t - 18.0) / 4.0
        cur_hz = 156.94e6 * ((0.4 / 156.94e6) ** smoothstep(v))
        clk_s = f"{cur_hz/1e6:.1f} MHz" if cur_hz >= 1e6 else (f"{cur_hz/1e3:.1f} kHz" if cur_hz >= 1e3 else f"{cur_hz:.1f} Hz")
        tt = "全核奔跑 → 子弹时间减速"
        ss = "1.57 亿次/秒心跳拉慢一亿倍，潜入单拍乱序"
        ts_l = "10 µs" if v < 0.5 else "100 ns"
        ipc_m = [1.15 + 0.35 * math.sin(i * 0.45 + t * 2.0) for i in range(24)]
        ipc_b = [2 if (i + int(t * 6)) % 3 != 0 else 1 for i in range(24)]

    draw.text((px0 + 26, py0 + 24), "ACT I · 宏与微的桥梁", font=fonts["small"], fill=(0, 240, 255, 255))
    draw.text((px0 + 26, py0 + 54), tt, font=fonts["h1"], fill=(252, 254, 255, 255))
    draw.text((px0 + 26, py0 + 98), ss, font=fonts["body"], fill=(214, 228, 246, 250))

    draw_synced_logic_mini(draw, px0 + 24, py0 + 152, px1 - 24, py0 + 382, dom_boost, bpu_expand=0.0, somber=0.0, status_badge="Plan C 1:1", fonts=fonts)
    draw_dashboard_widget(
        draw, px0 + 24, py0 + 406, px1 - 24, py1 - 24,
        ipc_bars=ipc_b, ipc_mean=ipc_m, time_scale_lbl=ts_l, clk_str=clk_s,
        br_acc=94.3, cache_miss_str="I$ 98% · D$ 97%", flush_marker_idx=None, somber=0.0, fonts=fonts,
    )
    return np.asarray(img, dtype=np.uint8)


def get_act2_3_state(t: float) -> dict:
    """Return complete synchronized state for Act II (22-66s), Act III (66-83s), and Epilogue (83-90s)."""
    st: dict = {
        "act_idx": 2,
        "tag": "",
        "title": "",
        "subtitle": "",
        "use_3d": False,
        "somber": 0.0,
        "bpu_expand": 0.0,
        "badge": "",
        "dom_boost": {k: 0.20 for k in DOM_COL},
        "active_buckets": {},
        "macro_glow": {"logo": 0.70},
        "callouts": [],
        "insn_states": [("IDLE", (71, 85, 105))] * 6,
        "rob_slots": [("—", (28, 38, 56))] * 6,
        "rob_head": 0,
        "ipc_bars": [0] * 24,
        "ipc_mean": [0.5] * 24,
        "flush_idx": None,
        "time_scale": "100 ns (6.4ns/拍)",
        "clk_str": "0.4 Hz 慢放",
        "br_acc": 94.3,
        "cache_str": "L1 Hit",
        "linux_console": None,
        "logo_spot": 0.65,
        "scorecard": False,
    }

    # Pre-built rolling IPC history across Act II (24 bars visible at any time)
    # Shows realistic cycle-by-cycle progression: startup -> overtake -> MISPRED FLUSH CLIFF -> TAGE recovery -> 2-wide pair commit!
    if t < 29.0:
        # Beat 1: 3-Stage Overriding BPU (uBTB -> TAGE-SC-L -> FTQ -> I$)
        u = (t - 22.0) / 7.0
        st["tag"] = "ACT II · BEAT 1/5 · 三级覆写分支预测"
        st["title"] = "预测先行：S1 uBTB → S2 TAGE-SC-L"
        st["bpu_expand"] = 1.0
        st["badge"] = "TAGE 94.3% 命中"
        st["dom_boost"].update({"fe_bpu": 1.0, "fe_ifu": 0.35 + 0.65 * smoothstep((u - 0.5) / 0.35)})
        st["macro_glow"].update({"bpu": 1.0, "icache": 0.35 + 0.65 * smoothstep((u - 0.5) / 0.35)})
        if u < 0.55:
            st["subtitle"] = "uBTB 零拍预判后，4×1KB TAGE-SC-L 统计校正覆写（-31% 误预测）"
            st["insn_states"] = [("BPU S2✓", (56, 189, 248)), ("BPU S2✓", (56, 189, 248)), ("BPU S1", (99, 102, 241)), ("BPU S1", (99, 102, 241)), ("WAIT", (51, 65, 85)), ("WAIT", (51, 65, 85))]
        else:
            st["subtitle"] = "16-FTQ 推送目标至 4KB VIPT L1 I$，每拍吐出 64-bit 双指令流"
            st["insn_states"] = [("IFU 64b", (59, 130, 246)), ("IFU 64b", (59, 130, 246)), ("FTQ", (56, 189, 248)), ("FTQ", (56, 189, 248)), ("BPU S2✓", (56, 189, 248)), ("BPU S2✓", (56, 189, 248))]
        st["ipc_bars"] = [1, 1, 2, 1, 1, 2, 1, 2, 1, 1, 2, 1, 2, 1, 1, 2, 1, 1, 1, 0, 0, 1, 1, 1]
        st["ipc_mean"] = [1.2, 1.22, 1.28, 1.25, 1.23, 1.30, 1.28, 1.35, 1.32, 1.30, 1.35, 1.32, 1.38, 1.35, 1.30, 1.36, 1.32, 1.28, 1.20, 1.05, 0.92, 0.94, 0.96, 0.98]
        st["clk_str"] = "0.4 Hz (关键停顿)"
        st["cache_str"] = "I$ Hit · 64b/c"
        return st

    if t < 37.0:
        # Beat 2: 2-Wide Register Rename Breaking WAW Dependency (a1 -> P33 & P38!)
        u = (t - 29.0) / 8.0
        st["tag"] = "ACT II · BEAT 2/5 · 双发射重命名解依赖"
        st["title"] = "重命名破局：消除 a1 写后写（WAW）阻塞"
        st["subtitle"] = "I1 与 I4 同写架构寄存器 a1 → sRAT 映射为 P33 与 P38（64-PRF），并行入队 3×8 IQ！"
        st["badge"] = "WAW 假依赖已消除"
        st["dom_boost"].update({"fe_ifu": 0.45, "midend": 1.0, "backend": 0.4 + 0.5 * smoothstep((u - 0.5) / 0.4)})
        st["macro_glow"].update({"icache": 0.45})
        st["insn_states"] = [("IQ_MEM", (168, 85, 247)), ("REN→P33", (16, 185, 129)), ("IQ_MDU", (245, 158, 11)), ("IQ_ALU0", (34, 211, 238)), ("REN→P38!", (52, 211, 153)), ("IQ_BRU", (99, 102, 241))]
        st["rob_slots"] = [("I0", (168, 85, 247)), ("I1", (16, 185, 129)), ("I2", (245, 158, 11)), ("I3", (34, 211, 238)), ("I4", (52, 211, 153)), ("I5", (99, 102, 241))]
        st["ipc_bars"] = [1, 2, 1, 2, 1, 1, 2, 1, 1, 1, 0, 0, 1, 1, 1, 1, 2, 1, 2, 1, 2, 1, 1, 2]
        st["ipc_mean"] = [1.30, 1.35, 1.32, 1.38, 1.35, 1.30, 1.36, 1.32, 1.28, 1.20, 1.05, 0.92, 0.94, 0.96, 0.98, 1.04, 1.15, 1.18, 1.26, 1.28, 1.36, 1.38, 1.40, 1.46]
        st["clk_str"] = "0.35 Hz (重命名特写)"
        st["cache_str"] = "PRF 64×32 · 3×8 IQ"
        return st

    if t < 46.0:
        # Beat 3: Out-of-Order Overtake + REAL 3D met1-met5 CDB Wakeup Cutaway!
        u = (t - 37.0) / 9.0
        st["tag"] = "ACT II · BEAT 3/5 · 3D 金属切面 · 乱序超车"
        st["title"] = "乱序超车：年轻指令绕过慢速 LW / MUL！"
        st["use_3d"] = True
        st["badge"] = "⚡ 真实 met1–met5"
        st["dom_boost"].update({"backend": 1.0, "memblock": 1.0, "midend": 0.45})
        st["macro_glow"].update({"dcache": 1.0})
        if u < 0.5:
            st["subtitle"] = "老 I0(LW) 进 2×2KB L1 D$ 跑 4 拍；年轻 I1(ADD) 在 EX0 抢先完成并经 CDB 广播唤醒 I3"
            st["active_buckets"] = {"dcache_lsu": (1.0, "violet"), "iq_mem": (0.85, "violet"), "iq_alu0": (1.0, "gold"), "prf_cdb": (1.0, "gold"), "iq_alu1_mdu": (0.75, "toggle")}
            st["callouts"] = [("dcache_lsu", "dcache_lw_4cyc", (192, 132, 252)), ("prf_cdb", "cdb_wakeup(P33)", (251, 191, 36))]
            st["insn_states"] = [("D$ 2/4", (168, 85, 247)), ("⚡EX0 完工", (251, 191, 36)), ("MDU 2/3", (245, 158, 11)), ("⚡CDB 唤醒", (34, 211, 238)), ("WAIT a3", (71, 85, 105)), ("WAIT a1", (71, 85, 105))]
            st["rob_slots"] = [("I0*", (168, 85, 247)), ("I1✓", (52, 211, 153)), ("I2*", (245, 158, 11)), ("I3⚡", (251, 191, 36)), ("I4", (51, 65, 85)), ("I5", (51, 65, 85))]
            st["cache_str"] = "D$ 4c Latency"
        else:
            st["subtitle"] = "I3(XOR) 与 I4(ADDI→P38) 接力乱序超车完毕！全在 ROB 里等待老指令 I0 返回"
            st["active_buckets"] = {"dcache_lsu": (0.95, "violet"), "iq_alu0": (0.9, "gold"), "iq_alu1_mdu": (1.0, "toggle"), "prf_cdb": (1.0, "gold"), "rob_commit": (0.7, "toggle")}
            st["callouts"] = [("iq_alu0", "I3/I4_ooo_done", (52, 211, 153)), ("dcache_lsu", "dcache_hit_way0", (192, 132, 252))]
            st["insn_states"] = [("D$ 3/4", (168, 85, 247)), ("DONE✓ 等I0", (52, 211, 153)), ("MDU 3/3✓", (52, 211, 153)), ("DONE✓ 等I0", (52, 211, 153)), ("⚡EX1 完工", (251, 191, 36)), ("EX0 BRU", (99, 102, 241))]
            st["rob_slots"] = [("I0*", (168, 85, 247)), ("I1✓", (52, 211, 153)), ("I2✓", (52, 211, 153)), ("I3✓", (52, 211, 153)), ("I4✓", (52, 211, 153)), ("I5*", (99, 102, 241))]
            st["cache_str"] = "D$ Hit · CDB 3W"
        st["ipc_bars"] = [1, 1, 2, 1, 1, 2, 2, 1, 2, 1, 2, 2, 1, 2, 2, 1, 2, 2, 2, 1, 2, 2, 1, 2]
        st["ipc_mean"] = [1.20, 1.24, 1.30, 1.28, 1.26, 1.34, 1.40, 1.38, 1.44, 1.42, 1.48, 1.52, 1.50, 1.55, 1.60, 1.58, 1.62, 1.66, 1.70, 1.66, 1.68, 1.70, 1.65, 1.64]
        st["clk_str"] = "0.35 Hz (3D 金属切面)"
        return st

    if t < 57.0:
        # Beat 4: Branch Mispredict Flush (Somber Crimson-Slate + IPC Cliff!) -> TAGE Learn & Hit!
        u = (t - 46.0) / 11.0
        if u < 0.56:
            st["somber"] = smoothstep(min(1.0, u / 0.15))
            st["use_3d"] = True
            st["tag"] = "ACT II · BEAT 4/5 · 分支误预测冲刷（失速切面）"
            st["title"] = "猜错代价：4-Checkpoint 闪电回滚 + IPC 骤降"
            st["subtitle"] = "BRU 检出首次冷分支猜错 → 投机年轻指令瞬间 FLUSH 清空，流水线排空，IPC 断崖下跌！"
            st["badge"] = "✗ MISPRED FLUSH"
            st["dom_boost"].update({"backend": 1.0, "midend": 1.0, "fe_bpu": 0.75})
            st["active_buckets"] = {"iq_alu1_mdu": (1.0, "crimson"), "rob_commit": (0.95, "crimson"), "dec_rename": (0.95, "crimson"), "ftq": (0.85, "crimson")}
            st["callouts"] = [("iq_alu1_mdu", "br_mispred_flush!", (244, 63, 94)), ("dec_rename", "chkpt_rollback_1c", (244, 63, 94))]
            st["insn_states"] = [("D$ 4/4✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("✗ BRU错判!", (244, 63, 94))]
            st["rob_slots"] = [("I0✓", (52, 211, 153)), ("I1✓", (52, 211, 153)), ("I2✓", (52, 211, 153)), ("I3✓", (52, 211, 153)), ("I5✗", (244, 63, 94)), ("S6/7×", (244, 63, 94))]
            # IPC cliff plunge right on the dashboard!
            st["ipc_bars"] = [2, 1, 2, 2, 1, 2, 2, 2, 1, 2, 2, 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]
            st["ipc_mean"] = [1.55, 1.52, 1.58, 1.62, 1.60, 1.64, 1.68, 1.70, 1.66, 1.68, 1.65, 1.62, 1.58, 1.40, 1.18, 0.96, 0.78, 0.62, 0.50, 0.44, 0.42, 0.45, 0.43, 0.42]
            st["flush_idx"] = 18
            st["br_acc"] = 81.8
            st["clk_str"] = "0.3 Hz (冲刷失速)"
            st["cache_str"] = "流水排空 · -74% IPC"
        else:
            st["somber"] = max(0.0, 1.0 - (u - 0.56) / 0.18)
            st["use_3d"] = False
            st["tag"] = "ACT II · BEAT 4/5 · TAGE-SC-L 自学习恢复"
            st["title"] = "提交期回写训练：下一次循环精准命中 ✓"
            st["subtitle"] = "FTQ 将分支结果回写左上 4×1KB TAGE SRAM；再遇同分支预测命中，IPC 迅速回弹！"
            st["badge"] = "✓ TAGE 习得命中"
            st["dom_boost"].update({"fe_bpu": 1.0, "fe_ifu": 0.75, "midend": 0.65})
            st["macro_glow"].update({"bpu": 1.0, "icache": 0.7})
            st["insn_states"] = [("D$ 4/4✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("DONE✓", (52, 211, 153)), ("✓ TAGE命中", (52, 211, 153))]
            st["rob_slots"] = [("I0✓", (52, 211, 153)), ("I1✓", (52, 211, 153)), ("I2✓", (52, 211, 153)), ("I3✓", (52, 211, 153)), ("I4✓", (52, 211, 153)), ("I5✓", (52, 211, 153))]
            st["ipc_bars"] = [2, 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 2, 1, 2, 2, 1, 2, 2, 2]
            st["ipc_mean"] = [1.62, 1.58, 1.40, 1.18, 0.96, 0.78, 0.62, 0.50, 0.44, 0.42, 0.45, 0.43, 0.42, 0.52, 0.68, 0.85, 1.02, 1.16, 1.30, 1.42, 1.50, 1.58, 1.65, 1.72]
            st["flush_idx"] = 9
            st["br_acc"] = 92.6
            st["clk_str"] = "0.5 Hz (恢复加速)"
            st["cache_str"] = "TAGE Port-0 Train"
        return st

    if t < 66.0:
        # Beat 5: 32-ROB Strictly In-Order 2-Wide Pair Commit!
        u = (t - 57.0) / 9.0
        st["tag"] = "ACT II · BEAT 5/5 · 32-ROB 严格顺序双退休"
        st["title"] = "乱序执行，严格按序成对提交（2-Wide）"
        st["badge"] = "Peak IPC 1.986"
        st["dom_boost"].update({"midend": 1.0, "fe_bpu": 0.55})
        st["macro_glow"].update({"bpu": 0.55})
        if u < 0.34:
            st["subtitle"] = "队头 I0(LW) 就绪瞬间解锁：ROB 严格按程序序成对退休 (I0 + I1)！"
            st["rob_head"] = 0
            st["insn_states"] = [("COMMIT ✓", (251, 191, 36)), ("COMMIT ✓", (251, 191, 36)), ("DONE✓ 就绪", (52, 211, 153)), ("DONE✓ 就绪", (52, 211, 153)), ("DONE✓ 就绪", (52, 211, 153)), ("DONE✓ 就绪", (52, 211, 153))]
            st["rob_slots"] = [("RET", (251, 191, 36)), ("RET", (251, 191, 36)), ("I2✓", (52, 211, 153)), ("I3✓", (52, 211, 153)), ("I4✓", (52, 211, 153)), ("I5✓", (52, 211, 153))]
        elif u < 0.67:
            st["subtitle"] = "紧接成对退休 (I2 + I3)，释放旧物理寄存器回 Freelist，保证精确异常语义"
            st["rob_head"] = 2
            st["insn_states"] = [("RETIRED", (71, 85, 105)), ("RETIRED", (71, 85, 105)), ("COMMIT ✓", (251, 191, 36)), ("COMMIT ✓", (251, 191, 36)), ("DONE✓ 就绪", (52, 211, 153)), ("DONE✓ 就绪", (52, 211, 153))]
            st["rob_slots"] = [("—", (24, 34, 48)), ("—", (24, 34, 48)), ("RET", (251, 191, 36)), ("RET", (251, 191, 36)), ("I4✓", (52, 211, 153)), ("I5✓", (52, 211, 153))]
        else:
            st["subtitle"] = "退休 (I4 + I5)！成对 2-Wide 吞吐持续爆发，滚动均值 IPC 逼近理论上限 2.00"
            st["rob_head"] = 4
            st["insn_states"] = [("RETIRED", (71, 85, 105)), ("RETIRED", (71, 85, 105)), ("RETIRED", (71, 85, 105)), ("RETIRED", (71, 85, 105)), ("COMMIT ✓", (251, 191, 36)), ("COMMIT ✓", (251, 191, 36))]
            st["rob_slots"] = [("—", (24, 34, 48)), ("—", (24, 34, 48)), ("—", (24, 34, 48)), ("—", (24, 34, 48)), ("RET", (251, 191, 36)), ("RET", (251, 191, 36))]
        st["ipc_bars"] = [0, 0, 1, 1, 2, 1, 2, 2, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2]
        st["ipc_mean"] = [0.44, 0.52, 0.68, 0.85, 1.02, 1.16, 1.30, 1.42, 1.50, 1.58, 1.65, 1.72, 1.78, 1.82, 1.86, 1.89, 1.92, 1.94, 1.95, 1.96, 1.97, 1.98, 1.98, 1.99]
        st["br_acc"] = 94.3
        st["clk_str"] = "0.8 Hz (双退休峰值)"
        st["cache_str"] = "ROB 2W · 0 精确错"
        return st

    if t < 83.0:
        # Act III: Exponential Acceleration + Multi-Time-Scale Dashboard (10us -> 10ms -> 1.0s) + Linux 5.0!
        u = (t - 66.0) / 17.0
        st["act_idx"] = 3
        st["use_3d"] = True
        wave_f = 2.0 + 18.0 * (u ** 1.6)
        ph = t * wave_f * 2.0 * math.pi
        wv = lambda off: 0.42 + 0.58 * (0.5 + 0.5 * math.sin(ph - off))
        st["active_buckets"] = {
            "bpu_ubtb": (wv(0.0), "toggle"), "bpu_tage": (wv(0.5), "toggle"), "ftq": (wv(0.9), "toggle"),
            "icache_ifu": (wv(1.3), "toggle"), "dec_rename": (wv(1.9), "toggle"), "iq_alu0": (wv(2.4), "gold"),
            "iq_alu1_mdu": (wv(2.9), "toggle"), "iq_mem": (wv(3.3), "violet"), "dcache_lsu": (wv(3.7), "violet"),
            "prf_cdb": (wv(4.1), "gold"), "rob_commit": (wv(4.6), "gold"), "clk_tree": (0.45, "toggle"),
        }
        st["dom_boost"] = {k: 0.55 + 0.45 * wv(i * 0.9) for i, k in enumerate(DOM_COL)}
        st["macro_glow"] = {"bpu": wv(0.4), "icache": wv(1.3), "dcache": wv(3.7), "logo": 0.78 + 0.22 * u}

        if u < 0.34:
            # 10 us window (~1.6k cycles): micro-loop acceleration!
            v = u / 0.34
            f_hz = 1.0 * (156.94e6 ** smoothstep(v))
            st["tag"] = "ACT III · 尺度拉远：10 µs 微秒窗（~1,600 拍）"
            st["title"] = "指数级加速 · 流水线融为五层霓虹数据流"
            st["subtitle"] = "微秒尺度看 TAGE 迅速收敛至 94.3%、偶发 L1 缺失脉冲被乱序后端平滑吸收"
            st["time_scale"] = "10 µs (~1.6k 拍)"
            st["clk_str"] = f"{f_hz/1e6:.1f} MHz" if f_hz >= 1e6 else (f"{f_hz/1e3:.1f} kHz" if f_hz >= 1e3 else f"{f_hz:.1f} Hz")
            st["br_acc"] = lerp(83.2, 94.3, smoothstep(v))
            st["cache_str"] = "I$ 40 · D$ 25 miss"
            st["ipc_bars"] = [2, 2, 1, 2, 1, 0, 1, 2, 2, 2, 1, 2, 2, 1, 2, 2, 2, 1, 2, 2, 1, 2, 2, 2]
            st["ipc_mean"] = [1.45, 1.52, 1.48, 1.55, 1.42, 1.18, 1.25, 1.42, 1.56, 1.64, 1.58, 1.68, 1.72, 1.65, 1.70, 1.78, 1.82, 1.76, 1.80, 1.84, 1.78, 1.85, 1.88, 1.92]
        elif u < 0.68:
            # 10 ms window (~1.6M cycles): Linux 5.0 Sv32 Virtual Memory + TLB 2.79x step!
            st["tag"] = "ACT III · 尺度拉远：10 ms 毫秒窗（Linux 5.0 内核）"
            st["title"] = "软硬件交汇：Sv32 虚拟内存 · TLB 2.79× 提速"
            st["subtitle"] = "300 万条真实内核指令实测：无 TLB 仅 0.24 IPC → 开启 8/16-TLB 瞬间跃升至 0.66！"
            st["time_scale"] = "10 ms (~1.6M 拍)"
            st["clk_str"] = "156.9 MHz (TT)"
            st["br_acc"] = 94.1
            st["cache_str"] = "PTW 95.6% → 0.002%"
            st["callouts"] = [("dcache_lsu", "Sv32 TLB: 2.79x!", (192, 132, 252))]
            # Exact real Sv32 TLB ablation step (0.24 -> 0.66)!
            st["ipc_bars"] = [0, 1, 0, 0, 1, 0, 0, 1, 1, 1, 1, 2, 1, 1, 2, 1, 1, 2, 1, 1, 2, 1, 1, 1]
            st["ipc_mean"] = [0.24, 0.24, 0.23, 0.24, 0.25, 0.24, 0.24, 0.42, 0.56, 0.64, 0.65, 0.66, 0.66, 0.67, 0.66, 0.66, 0.65, 0.66, 0.67, 0.66, 0.66, 0.66, 0.65, 0.66]
            st["linux_console"] = [
                "OpenSBI v0.5 (RISC-V RV32IMAC)",
                "[  0.000] Linux version 5.0.0 (gcc 9.2)",
                "[  0.012] Sv32 MMU enabled · 8/16-TLB",
                "[  0.045] 8M Lockstep RVFI Diff: 0 err",
            ]
        else:
            # 1.0 s window (148.8M cycles = 0.95 s real silicon time at 156.9 MHz!): BusyBox / #!
            st["tag"] = "ACT III · 尺度拉远：1.0 s 秒级窗（0.95 秒真实开机）"
            st["title"] = "0.95 秒真硅片开机：BusyBox / # ecall → UART"
            st["subtitle"] = "1.488 亿拍 ÷ 156.9 MHz = 0.95 s！系统调用穿透内核至 MMIO 串口吐出完整 Shell"
            st["time_scale"] = "1.0 s (148.8M 拍)"
            st["clk_str"] = "156.9 MHz · 0.95s"
            st["br_acc"] = 94.3
            st["cache_str"] = "initramfs → Shell ✓"
            st["callouts"] = [("rob_commit", "ecall → MMIO UART", (251, 191, 36))]
            st["ipc_bars"] = [1, 1, 1, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 1, 2, 1, 1, 2, 1, 2, 1, 2, 1, 2]
            st["ipc_mean"] = [0.66, 0.64, 0.60, 0.55, 0.48, 0.42, 0.39, 0.38, 0.38, 0.37, 0.38, 0.42, 0.48, 0.54, 0.60, 0.65, 0.68, 0.72, 0.74, 0.78, 0.80, 0.82, 0.85, 0.88]
            st["linux_console"] = [
                "Unpacking initramfs... OK",
                "/ # uname -a",
                "Linux busybear 5.0.0 riscv32 GNU/Linux",
                "/ # _   [55,926,860 insns · 0.95 s]",
            ]
        return st

    # Epilogue (83.0 - 90.0s): 3D 5-Metal Finale + Golden Antigravity met5 Logo Spotlight
    u = (t - 83.0) / 7.0
    st["act_idx"] = 4
    st["use_3d"] = True
    st["scorecard"] = True
    st["tag"] = "COREKERNEL-O2 · v1.2 SKY130A ROUTE B"
    st["title"] = "全芯片 3D 物理签核与徽标定格"
    st["subtitle"] = "从微观乱序超车到 0.95 秒启动 Linux 5.0 —— 真实可综合、可绕通的 130 nm 乱序核"
    st["active_buckets"] = {
        "bpu_tage": (0.45, "toggle"), "icache_ifu": (0.45, "toggle"), "dec_rename": (0.45, "toggle"),
        "iq_alu0": (0.55, "gold"), "dcache_lsu": (0.45, "violet"), "rob_commit": (0.55, "gold"),
    }
    st["macro_glow"] = {"bpu": 0.55, "icache": 0.55, "dcache": 0.55, "logo": 1.0}
    st["logo_spot"] = 1.0
    st["callouts"] = [("iq_alu0", "ANTIGRAVITY · DRC=0", (251, 191, 36))]
    return st


def draw_main_frame(
    t: float,
    frame_idx: int,
    bk_np: Dict[str, np.ndarray],
    bg_np: List[np.ndarray],
    centroids: Dict[str, Tuple[float, float, int]],
    dom_grids: Dict[str, np.ndarray],
    patch_np: List[np.ndarray],
    patch_cells: List[Tuple[float, float, float, float, str]],
    logo_geom: dict,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    if t < 11.0:
        return draw_prologue_split(t, frame_idx, bg_np, bk_np, patch_np, patch_cells, logo_geom, fonts)
    if t < 22.0:
        return draw_act1_dropin(t, dom_grids, logo_geom, fonts)

    st = get_act2_3_state(t)
    somber = st["somber"]
    img = get_neon_canvas(somber)
    draw = ImageDraw.Draw(img, "RGBA")

    # Left 60% visual (x: 40..1150)
    if st["use_3d"]:
        cam = IsoCamera(az_deg=-38.0 + 3.0 * math.sin(t * 0.16), el_deg=26.5, scale=0.242, cx=585.0, cy=655.0)
        z_layers = [26.0 + i * 68.0 for i in range(5)]
        img = draw_3d_metal_stack(
            img, cam, z_layers, bg_np, bk_np,
            active_buckets=st["active_buckets"], macro_glow=st["macro_glow"],
            logo_geom=logo_geom, logo_spot=st["logo_spot"], frame_idx=frame_idx, fonts=fonts, somber=somber,
        )
        draw = ImageDraw.Draw(img, "RGBA")
        # 3D Callout Pins
        for ci, (cbk, clbl, (cr, cg, cb)) in enumerate(st["callouts"]):
            if cbk == "iq_alu0" and "ANTIGRAVITY" in clbl:
                px, py = cam.proj_pt(2796.0, 2414.0, z_layers[4])
            elif cbk in centroids:
                cx_u, cy_u, clyr = centroids[cbk]
                px, py = cam.proj_pt(cx_u, cy_u, z_layers[clyr])
            else:
                continue
            dx = -145 if (ci % 2 == 0) else 105
            dy = -68 - 26 * ci
            tx, ty = max(60, min(970, px + dx)), max(110, min(880, py + dy))
            draw.ellipse((px - 7, py - 7, px + 7, py + 7), outline=(cr, cg, cb, 240), width=2)
            draw.ellipse((px - 3, py - 3, px + 3, py + 3), fill=(255, 255, 255, 255))
            draw.line([(px, py), (tx, ty + 14), (tx + (155 if dx > 0 else -12), ty + 14)], fill=(226, 232, 240, 215), width=1)
            bx0 = tx if dx > 0 else tx - 182
            rrect(draw, (bx0, ty - 14, bx0 + 188, ty + 14), r=4, fill=(13, 21, 36, 235), outline=(cr, cg, cb, 230), width=1)
            draw.text((bx0 + 8, ty - 8), clbl, font=fonts["mono"], fill=(248, 250, 252, 255))
    else:
        sil_img = composite_2d_silicon(dom_grids, st["dom_boost"], st["macro_glow"], logo_geom, somber=somber)
        sil_resized = sil_img.resize((980, 890), Image.BILINEAR)
        img.paste(sil_resized, (66, 98))
        draw = ImageDraw.Draw(img, "RGBA")
        # Clean domain labels over active silicon regions (low noise!)
        dom_lbls = [
            ("fe_bpu",   110, 140, "NW · TAGE-SC-L + FTQ"),
            ("fe_ifu",   110, 880, "SW · 4KB L1 I$ + IFU"),
            ("midend",   440, 520, "CENTER · Rename + 32-ROB"),
            ("backend",  660, 230, "NE · 3×8 IQ + EX0/1"),
            ("memblock", 660, 880, "SE · 4KB L1 D$ + Sv32"),
        ]
        for dk, lx, ly, ltxt in dom_lbls:
            if st["dom_boost"].get(dk, 0) > 0.65:
                cr, cg, cb = DOM_COL[dk]
                rrect(draw, (lx, ly, lx + 215, ly + 28), r=5, fill=(10, 15, 28, 225), outline=(cr, cg, cb, 220), width=1)
                draw.text((lx + 10, ly + 6), ltxt, font=fonts["mono_sm"], fill=(248, 250, 252, 255))

    # Top-Left Minimal Header
    draw.text((42, 24), "COREKERNEL-O2", font=fonts["h2"], fill=(250, 252, 255, 255))
    draw.text((42, 54), "SKY130A 130nm · 2-Wide OoO RV32IMAC_Sv32 · 3250 × 2950 µm", font=fonts["mono_xs"], fill=(196, 210, 230, 245))

    # Right 40% Panel (x: 1136..1880, y: 24..986) with glowing neon double-halo border!
    px0, py0, px1, py1 = 1136, 24, 1880, 986
    p_glow = (255, 46, 99) if somber > 0.35 else ((255, 212, 48) if st["scorecard"] else (0, 240, 255))
    p_fill = (32, 14, 28, 218) if somber > 0.35 else (18, 30, 56, 212)
    neon_rrect(draw, (px0, py0, px1, py1), r=12, fill=p_fill, glow_rgb=p_glow, intensity=0.88)

    tag_col = (254, 184, 198, 255) if somber > 0.35 else (72, 216, 255, 255)
    draw.text((px0 + 22, py0 + 18), st["tag"], font=fonts["small"], fill=tag_col)
    draw.text((px0 + 22, py0 + 42), st["title"], font=fonts["h1"], fill=(252, 254, 255, 255))
    sub_lines = wrap_text_cjk(st["subtitle"], fonts["small"], px1 - px0 - 44)[:2]
    if len(sub_lines) == 1:
        draw.text((px0 + 22, py0 + 88), sub_lines[0], font=fonts["small"], fill=(212, 224, 240, 248))
    else:
        draw.text((px0 + 22, py0 + 82), sub_lines[0], font=fonts["small"], fill=(212, 224, 240, 248))
        draw.text((px0 + 22, py0 + 103), sub_lines[1], font=fonts["small"], fill=(212, 224, 240, 248))

    if st["scorecard"]:
        # Epilogue Final Verified Scorecard
        draw.line([(px0 + 22, py0 + 144), (px1 - 22, py0 + 144)], fill=(66, 94, 136, 220), width=1)
        rows = [
            ("工艺与面积", "SKY130A 130nm · 12T HS · 3250×2950 µm (9.59 mm²)"),
            ("硬件规模",   "245,925 StdCells + 8× OpenRAM + 1× DRC=0 met5 Logo"),
            ("Post-Synth", "TT 188.5 MHz · SS 107.1 MHz · FF 288.6 MHz"),
            ("Post-CTS",   "TT 160.1 MHz · SS 93.4 MHz · FF 240.3 MHz (Hold MET)"),
            ("Post-GRT",   "TT 156.9 MHz · SS 92.1 MHz · FF 234.8 MHz (5 溢出)"),
            ("微架构实测", "TAGE-SC-L 94.3% · Sv32 TLB 2.79× · Peak 1.986 IPC"),
            ("操作系统",   "OpenSBI + Linux 5.0 + BusyBox (0.95s 实机开机 · 0 错)"),
        ]
        for i, (rk, rv) in enumerate(rows):
            ry = py0 + 168 + i * 74
            rrect(draw, (px0 + 22, ry, px1 - 22, ry + 60), r=7, fill=(19, 29, 48, 242), outline=(64, 92, 134, 210), width=1)
            draw.text((px0 + 36, ry + 8), rk, font=fonts["tiny"], fill=(186, 202, 224, 245))
            draw.text((px0 + 36, ry + 28), rv, font=fonts["body"], fill=(253, 224, 71, 255) if i in (4, 6) else (248, 250, 252, 255))
        rrect(draw, (px0 + 22, py1 - 110, px1 - 22, py1 - 24), r=8, fill=(38, 32, 18, 245), outline=(253, 214, 72, 245), width=2)
        draw.text((px0 + 40, py1 - 92), "ANTIGRAVITY × COREKERNEL-O2", font=fonts["h2"], fill=(253, 224, 71, 255))
        draw.text((px0 + 40, py1 - 56), "右上角 312×300 µm 金色 met5 硬宏已通过 Magic drc(full)=0，兼作 CK-013 时钟宏预留槽", font=fonts["small"], fill=(236, 242, 250, 250))
    else:
        # Top half: Synchronized Logic Mini Diagram (y: 132..326)
        draw_synced_logic_mini(
            draw, px0 + 20, py0 + 130, px1 - 20, py0 + 318,
            active_doms=st["dom_boost"], bpu_expand=st["bpu_expand"],
            somber=somber, status_badge=st["badge"], fonts=fonts,
        )

        # Middle slot (y: 328..668): Either 6-Instruction + 32-ROB Card (Act II) OR Linux Console / Telemetry (Act III)
        if st["linux_console"] is not None:
            rrect(draw, (px0 + 20, py0 + 332, px1 - 20, py0 + 626), r=8, fill=(14, 22, 38, 248), outline=(72, 212, 252, 230), width=1)
            draw.text((px0 + 36, py0 + 346), "UART16550 · 真实 Linux 5.0 串口控制台输出", font=fonts["small"], fill=(72, 216, 255, 250))
            draw.line([(px0 + 34, py0 + 372), (px1 - 34, py0 + 372)], fill=(52, 74, 108, 220), width=1)
            for li, ltxt in enumerate(st["linux_console"]):
                lcol = (74, 232, 174, 255) if "busybear" in ltxt or "0 err" in ltxt else (240, 246, 255, 255)
                draw.text((px0 + 36, py0 + 392 + li * 48), ltxt, font=fonts["mono_lg"], fill=lcol)
            dash_y0 = py0 + 642
        elif st["act_idx"] == 3:
            rrect(draw, (px0 + 20, py0 + 332, px1 - 20, py0 + 505), r=8, fill=(19, 29, 48, 244), outline=(66, 94, 136, 220), width=1)
            draw.text((px0 + 36, py0 + 348), "多尺度时间视角（微秒 → 毫秒 → 秒）", font=fonts["h3"], fill=(253, 224, 71, 255))
            draw.text((px0 + 36, py0 + 382), "• 100 ns 纳秒窗：看见单次误预测骤降与乱序超车", font=fonts["body"], fill=(226, 234, 245, 250))
            draw.text((px0 + 36, py0 + 414), "• 10 µs 微秒窗：看见 TAGE 热身爬坡与 L1 缓存波动", font=fonts["body"], fill=(226, 234, 245, 250))
            draw.text((px0 + 36, py0 + 446), "• 10 ms / 1 s 窗：看见 Sv32 TLB 加速与 0.95s 开机 Linux", font=fonts["body"], fill=(226, 234, 245, 250))
            dash_y0 = py0 + 520
        else:
            # Act II: Compact 6-Instruction Window + 32-ROB Strip (y: 328..642)
            cy = py0 + 328
            for idx, (iid, pc_h, asm, preg, ut) in enumerate(INSNS):
                slbl, (sr, sg, sb) = st["insn_states"][idx]
                ry = cy + idx * 42
                hot = slbl not in ("IDLE", "WAIT", "RETIRED")
                rrect(draw, (px0 + 20, ry, px1 - 20, ry + 36), r=5,
                      fill=(30, 46, 72, 242) if hot else (20, 30, 50, 215),
                      outline=(sr, sg, sb, 210) if hot else (52, 72, 102, 185), width=1)
                draw.text((px0 + 28, ry + 10), f"{iid}  {asm:<16s}  {preg:<6s}", font=fonts["mono"], fill=(248, 250, 255, 255) if hot else (156, 174, 198, 235))
                bw = 136
                rrect(draw, (px1 - 26 - bw, ry + 5, px1 - 26, ry + 31), r=4, fill=(sr, sg, sb, 78), outline=(sr, sg, sb, 245), width=1)
                draw.text((px1 - 18 - bw, ry + 8), slbl, font=fonts["small"], fill=(252, 254, 255, 255))

            # Compact 32-ROB strip (y: 586..636)
            ry_rob = cy + 6 * 42 + 6
            draw.text((px0 + 22, ry_rob), "32-ROB 队头:", font=fonts["tiny"], fill=(253, 224, 71, 250))
            for i in range(6):
                rl, (rr, rg, rb) = st["rob_slots"][i]
                rx = px0 + 110 + i * 102
                rrect(draw, (rx, ry_rob - 2, rx + 92, ry_rob + 28), r=4, fill=(rr, rg, rb, 72), outline=(rr, rg, rb, 230), width=1)
                draw.text((rx + 8, ry_rob + 5), f"[{i}] {rl}", font=fonts["mono_sm"], fill=(252, 254, 255, 255))
            dash_y0 = ry_rob + 38

        # Persistent Live Telemetry Dashboard (always visible in Act II & Act III!)
        draw_dashboard_widget(
            draw, px0 + 20, dash_y0, px1 - 20, py1 - 18,
            ipc_bars=st["ipc_bars"], ipc_mean=st["ipc_mean"],
            time_scale_lbl=st["time_scale"], clk_str=st["clk_str"],
            br_acc=st["br_acc"], cache_miss_str=st["cache_str"],
            flush_marker_idx=st["flush_idx"], somber=somber, fonts=fonts,
        )

    # Bottom Full-Width Chapter Timeline Bar (y: 1014..1064)
    chapters = [
        (0.0,  "序幕·3D展开"),
        (11.0, "1·架构掉落与快跑"),
        (22.0, "2a·分支预测"),
        (29.0, "2b·重命名WAW"),
        (37.0, "2c·乱序超车"),
        (46.0, "2d·误预测骤降"),
        (57.0, "2e·ROB双退休"),
        (66.0, "3·加速与Linux"),
        (83.0, "尾声"),
    ]
    bx0, bx1, by = 42, 1878, 1018
    bw = bx1 - bx0
    draw.rectangle((bx0, by, bx1, by + 4), fill=(48, 66, 94, 245))
    px_p = bx0 + int(bw * min(1.0, t / DURATION_S))
    bar_col = (251, 82, 112, 255) if somber > 0.35 else (56, 224, 252, 255)
    draw.rectangle((bx0, by, px_p, by + 4), fill=bar_col)
    draw.ellipse((px_p - 5, by - 3, px_p + 5, by + 7), fill=(255, 255, 255, 255))
    for ci, (tc, cl) in enumerate(chapters):
        cx = bx0 + int(bw * (tc / DURATION_S))
        nxt = chapters[ci + 1][0] if ci + 1 < len(chapters) else DURATION_S
        is_c = tc <= t < nxt
        draw.rectangle((cx, by - 3, cx + 2, by + 7), fill=(156, 178, 206, 235))
        draw.text((cx + 5, by + 12), cl, font=fonts["tiny"], fill=(252, 254, 255, 255) if is_c else (168, 186, 210, 235))

    return np.asarray(img, dtype=np.uint8)


_G_DATA: dict = {}
_G_FONTS: Dict[str, ImageFont.FreeTypeFont] = {}


def _init_worker() -> None:
    global _G_FONTS
    _G_FONTS = load_fonts()


def _render_frame_worker(fi: int) -> Tuple[int, bytes]:
    t = fi / float(FPS)
    rgb = draw_main_frame(
        t, fi,
        _G_DATA["bk_np"], _G_DATA["bg_np"], _G_DATA["centroids"],
        _G_DATA["dom_grids"], _G_DATA["patch_np"], _G_DATA["patch_cells"],
        _G_DATA["logo_geom"], _G_FONTS,
    )
    return fi, rgb.tobytes()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--preview-only", action="store_true", help="Render only the 3x3 keyframe QA sheet (takes ~9s).")
    ap.add_argument("--workers", type=int, default=6, help="Parallel render workers (default: 6).")
    args = ap.parse_args()

    guides_path = REPO / "pnr/work_v12/hs_route_b/core_cpu_asic_top/04_grt_logo.guides"
    def_path = REPO / "pnr/work_v12/hs_route_b/core_cpu_asic_top/04_grt_logo.def"
    logo_geom = json.loads((REPO / "lib/sky130_ck_agy_logo/logo_geom.json").read_text())
    out_mp4 = REPO / "results/videos/corekernel_o2_showcase_silent.mp4"
    out_grid = REPO / "results/plots/video_ooo_3d_preview_grid.png"
    out_mp4.parent.mkdir(parents=True, exist_ok=True)
    out_grid.parent.mkdir(parents=True, exist_ok=True)

    fonts = load_fonts()
    bk_np, bg_np, centroids, patch_np = parse_guides_and_patch(guides_path)
    dom_grids, patch_cells = prerender_2d_silicon_layers(def_path, logo_geom)

    # 9 keyframe timestamps spanning ALL acts & beats (3x3 visual QA contact sheet!)
    key_times = [5.5, 16.0, 25.5, 33.0, 41.5, 50.0, 61.5, 75.0, 86.5]
    if args.preview_only:
        grid = Image.new("RGB", (640 * 3, 360 * 3), (18, 26, 42))
        for idx, ts in enumerate(key_times):
            fi = int(ts * FPS)
            rgb = draw_main_frame(ts, fi, bk_np, bg_np, centroids, dom_grids, patch_np, patch_cells, logo_geom, fonts)
            thumb = Image.fromarray(rgb).resize((640, 360), Image.LANCZOS)
            grid.paste(thumb, ((idx % 3) * 640, (idx // 3) * 360))
        grid.save(out_grid)
        print(f"[PREVIEW] Saved 3x3 keyframe QA sheet: {out_grid}", flush=True)
        return 0

    ffmpeg_bin = resolve_ffmpeg()
    n_workers = max(1, min(args.workers, os.cpu_count() or 1))
    print(f"[VIDEO] Encoding {TOTAL_FRAMES} frames ({DURATION_S:.0f}s @ {FPS}fps, {n_workers} workers) via {ffmpeg_bin}", flush=True)
    cmd = [
        ffmpeg_bin, "-y", "-loglevel", "error",
        "-f", "rawvideo", "-vcodec", "rawvideo", "-pix_fmt", "rgb24",
        "-s", f"{WIDTH}x{HEIGHT}", "-r", str(FPS), "-i", "-",
        "-c:v", "libx264", "-preset", "medium", "-crf", "18",
        "-pix_fmt", "yuv420p", "-movflags", "+faststart",
        str(out_mp4),
    ]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    assert proc.stdin is not None

    snap_map = {int(ts * FPS): idx for idx, ts in enumerate(key_times)}
    grid = Image.new("RGB", (640 * 3, 360 * 3), (18, 26, 42))
    t0 = time.time()

    _G_DATA.clear()
    _G_DATA.update({
        "bk_np": bk_np, "bg_np": bg_np, "centroids": centroids,
        "dom_grids": dom_grids, "patch_np": patch_np, "patch_cells": patch_cells,
        "logo_geom": logo_geom,
    })

    if n_workers > 1:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=n_workers, initializer=_init_worker) as pool:
            for fi, raw_bytes in pool.imap(_render_frame_worker, range(TOTAL_FRAMES), chunksize=6):
                proc.stdin.write(raw_bytes)
                if fi in snap_map:
                    idx = snap_map[fi]
                    im = Image.frombytes("RGB", (WIDTH, HEIGHT), raw_bytes)
                    grid.paste(im.resize((640, 360), Image.LANCZOS), ((idx % 3) * 640, (idx // 3) * 360))
                if (fi + 1) % 300 == 0 or fi == TOTAL_FRAMES - 1:
                    dt = time.time() - t0
                    print(f"  [FRAME {fi+1:4d}/{TOTAL_FRAMES}] {100*(fi+1)/TOTAL_FRAMES:5.1f}% | {dt:5.1f}s ({(fi+1)/max(dt,0.1):.1f} fps)", flush=True)
    else:
        for fi in range(TOTAL_FRAMES):
            t = fi / float(FPS)
            rgb = draw_main_frame(t, fi, bk_np, bg_np, centroids, dom_grids, patch_np, patch_cells, logo_geom, fonts)
            proc.stdin.write(rgb.tobytes())
            if fi in snap_map:
                idx = snap_map[fi]
                grid.paste(Image.fromarray(rgb).resize((640, 360), Image.LANCZOS), ((idx % 3) * 640, (idx // 3) * 360))
            if (fi + 1) % 300 == 0 or fi == TOTAL_FRAMES - 1:
                dt = time.time() - t0
                print(f"  [FRAME {fi+1:4d}/{TOTAL_FRAMES}] {100*(fi+1)/TOTAL_FRAMES:5.1f}% | {dt:5.1f}s ({(fi+1)/max(dt,0.1):.1f} fps)", flush=True)

    proc.stdin.close()
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"ffmpeg failed rc={rc}")
    grid.save(out_grid)
    print(f"[DONE] Saved {out_mp4} ({out_mp4.stat().st_size/1e6:.2f} MB) + {out_grid}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
