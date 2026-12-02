#!/usr/bin/env python3
"""Render CoreKernel-O2 132s 1920x1080 @ 30fps Continuous-Clock Neon 3D Silicon & OoO Showcase (v2).

Major v2 cinematographic & physical upgrades directly from director review:
  1. Real live scrolling `CLK` square-wave oscilloscope + rising-edge LED + `CYC #XXXX / 1000` counter
     driven by a single C1-smooth continuous clock phase Phi(t) = integral f_clk(tau) dtau (zero speed jumps!).
  2. ZERO 3D wire flicker/noise: deterministic fixed physical wire bundles per subsystem with smooth
     CLK-synced traveling fiber-optic neon wave pulses (zero per-frame random offset!).
  3. True optical cross-dissolves everywhere:
     - 1.0s optical scene-to-scene dissolves (Prologue <-> Seg 1 <-> Seg 2 <-> Seg 4 <-> Epilogue)
     - 1.1s smooth 2D silicon <-> 3D 5-metal cutaway cross-dissolves (temporal Gaussian envelope)
     - Smooth sub-cycle pipeline stage & ROB pill dissolves on `posedge clk` (zero sudden snapping!)
  4. Clear visual separation between:
     - Mode A (`单拍指令追踪`, Seg 2, ~0.9 Hz, Cycles 0..17): single tracked wave marching stage-by-stage
     - Mode B (`全流水并发推进`, Seg 3, Cycles 18..1000): all 6 stages concurrently active at 14-50 cyc/s
       with 5 silky elastic slow-mo spotlights (BPU Launch, Rename WAW, L1 D$ Cache Miss + OoO Overtake,
       Branch Mispredict Flush + IPC Cliff, 32-ROB 2-Wide Commit Burst)!

Zero hardcoded paths; Pillow 7.0+ compatible; 6-core parallel rendering.
Use `--preview-only` for fast 12-keyframe 4x3 visual QA contact sheet (~11s).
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
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

try:
    import gi
    gi.require_version("Rsvg", "2.0")
    from gi.repository import Rsvg  # type: ignore
    import cairo  # type: ignore
    HAS_RSVG = True
except Exception:
    HAS_RSVG = False

REPO = Path(__file__).resolve().parents[1]
if str(REPO / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO / "scripts"))

from ooo_trace_sim import (  # noqa: E402
    DURATION_S,
    EVENT_BPU_LAUNCH,
    EVENT_DCACHE_MISS,
    EVENT_MISPRED_FLUSH,
    ContinuousClockTimeline,
    CycleRecord,
    build_1000_cycle_trace,
    format_hz,
)

WIDTH = 1920
HEIGHT = 1080
FPS = 30
INTRO_S = 7.0
VIDEO_DURATION_S = DURATION_S + INTRO_S  # 139.0 s (7.0s Gemini Neon Star Intro + 132.0s Showcase)
BODY_FRAMES = int(round(DURATION_S * FPS))
INTRO_FRAMES = int(round(INTRO_S * FPS))
TOTAL_FRAMES = BODY_FRAMES + INTRO_FRAMES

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
        "hero_xl": _f(cjk_b, 48),
        "hero": _f(cjk_b, 36),
        "h1": _f(cjk_b, 26),
        "h2": _f(cjk_b, 20),
        "h3": _f(cjk_b, 17),
        "body": _f(cjk_m, 15),
        "small": _f(cjk_m, 14),
        "tiny": _f(cjk_m, 12),
        "cjk_18": _f(cjk_b, 18),
        "cjk_14": _f(cjk_b, 14),
        "cjk_12": _f(cjk_m, 12),
        "cjk_11": _f(cjk_m, 11),
        "mono_lg": _f(mono_b, 18, 0),
        "mono": _f(mono_b, 14, 0),
        "mono_sm": _f(mono_r, 12, 0),
        "mono_xs": _f(mono_r, 11, 0),
    }


_MONO_TO_CJK = {
    "mono_lg": "cjk_18",
    "mono": "cjk_14",
    "mono_sm": "cjk_12",
    "mono_xs": "cjk_11",
}


def pick_font(text: str, key: str, fonts: Dict[str, ImageFont.FreeTypeFont]) -> ImageFont.FreeTypeFont:
    """Guarantee ZERO tofu boxes: route any string with non-ASCII chars away from DejaVuSansMono to matching NotoSansCJK."""
    if key in _MONO_TO_CJK and any(ord(c) > 127 for c in text):
        return fonts[_MONO_TO_CJK[key]]
    return fonts[key]


def gemini_star_polygon(cx: float, cy: float, rx: float, ry: float, n: int = 64, power: float = 2.65, rot: float = 0.0) -> List[Tuple[float, float]]:
    """Exact sleek concave four-pointed Gemini star (superellipse astroid)."""
    cr, sr = math.cos(rot), math.sin(rot)
    pts: List[Tuple[float, float]] = []
    for i in range(n):
        th = 2.0 * math.pi * i / float(n)
        ct, st = math.cos(th), math.sin(th)
        lx = rx * math.copysign(abs(ct) ** power, ct)
        ly = ry * math.copysign(abs(st) ** power, st)
        pts.append((cx + lx * cr - ly * sr, cy + lx * sr + ly * cr))
    return pts


def draw_gemini_star_neon(
    img: Image.Image,
    cx: float,
    cy: float,
    radius: float,
    shimmer: float = 0.0,
    alpha: float = 1.0,
    show_orbit: bool = True,
) -> Image.Image:
    """Draw a sleek, luminous prismatic electric-neon Gemini four-pointed star with soft outer bloom."""
    if radius < 2.0 or alpha <= 0.01:
        return img
    # Render glow bloom cleanly onto a local bounding patch for fast high-quality Gaussian blur!
    pad = int(radius * 1.9 + 24)
    bx0, by0 = max(0, int(cx - pad)), max(0, int(cy - pad))
    bx1, by1 = min(WIDTH, int(cx + pad)), min(HEIGHT, int(cy + pad))
    if bx1 <= bx0 + 4 or by1 <= by0 + 4:
        return img
    pw, ph = bx1 - bx0, by1 - by0
    lcx, lcy = cx - bx0, cy - by0

    glow = Image.new("RGBA", (pw, ph), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow, "RGBA")
    # Prismatic outer neon aura (cyan top-left, cobalt right, violet-magenta bottom-left)
    r_aura = radius * 1.32
    gd.ellipse((lcx - r_aura * 1.05, lcy - r_aura * 1.05, lcx + r_aura * 0.72, lcy + r_aura * 0.72), fill=(0, 240, 255, int(68 * alpha)))
    gd.ellipse((lcx - r_aura * 0.72, lcy - r_aura * 0.72, lcx + r_aura * 1.05, lcy + r_aura * 1.05), fill=(168, 85, 247, int(68 * alpha)))
    gd.ellipse((lcx - r_aura * 0.85, lcy - r_aura * 0.55, lcx + r_aura * 0.95, lcy + r_aura * 0.95), fill=(56, 150, 255, int(52 * alpha)))
    aura_pts = gemini_star_polygon(lcx, lcy, radius * 1.14, radius * 1.14, n=48, power=2.65)
    gd.polygon(aura_pts, fill=(0, 240, 255, int(155 * alpha)))
    blur_r = max(2.5, min(18.0, radius * 0.14))
    bloom = glow.filter(ImageFilter.GaussianBlur(radius=blur_r))

    patch_rgb = np.asarray(img.crop((bx0, by0, bx1, by1)), dtype=np.int16)
    bl = np.asarray(bloom, dtype=np.float32)
    comp = np.clip(patch_rgb + bl[:, :, :3] * (bl[:, :, 3:4] / 255.0) * 1.25, 0, 255).astype(np.uint8)
    img.paste(Image.fromarray(comp, mode="RGB"), (bx0, by0))

    draw = ImageDraw.Draw(img, "RGBA")
    # Crisp precision orbital hairline ring + 4 cardinal micro-ticks (sleek minimalist neon touch!)
    if show_orbit and radius > 26.0:
        ro = radius * 1.34
        draw.ellipse((cx - ro, cy - ro, cx + ro, cy + ro), outline=(120, 224, 255, int(92 * alpha)), width=1)
        for ang in (0.0, math.pi * 0.5, math.pi, math.pi * 1.5):
            ax = ang + shimmer * 0.18
            draw.line([(cx + math.cos(ax) * (ro - 6), cy + math.sin(ax) * (ro - 6)),
                       (cx + math.cos(ax) * (ro + 6), cy + math.sin(ax) * (ro + 6))],
                      fill=(0, 240, 255, int(185 * alpha)), width=2)

    # 4 Prismatic crystal-faceted quadrants of the Gemini four-pointed star!
    pts_full = gemini_star_polygon(cx, cy, radius, radius, n=64, power=2.65)
    q_cols = [
        (0, 240, 255),     # Q0 (BR -> electric cyan)
        (178, 92, 255),    # Q1 (BL -> electric violet)
        (56, 178, 255),    # Q2 (TL -> luminous azure)
        (96, 224, 255),    # Q3 (TR -> bright ice-cyan)
    ]
    shift = 0.5 + 0.5 * math.sin(shimmer * 2.2)
    for qi in range(4):
        i0 = qi * 16
        i1 = (qi + 1) * 16
        seg = [(cx, cy)] + pts_full[i0:i1 + 1] if i1 < len(pts_full) else [(cx, cy)] + pts_full[i0:] + [pts_full[0]]
        c_base = q_cols[qi]
        c_next = q_cols[(qi + 1) % 4]
        qc = lerp_rgb(c_base, c_next, shift * 0.35)
        draw.polygon(seg, fill=(*qc, int(238 * alpha)))
    # Crisp luminous neon outline + incandescent white-cyan inner core star
    draw.line(pts_full + [pts_full[0]], fill=(235, 252, 255, int(245 * alpha)), width=max(1, int(radius * 0.02)))
    pts_core = gemini_star_polygon(cx, cy, radius * 0.48, radius * 0.48, n=48, power=2.55)
    draw.polygon(pts_core, fill=(248, 253, 255, int(245 * alpha)))
    return img


def smoothstep(x: float) -> float:
    t = max(0.0, min(1.0, x))
    return t * t * (3.0 - 2.0 * t)


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def lerp_rgb(c0: Tuple[int, int, int], c1: Tuple[int, int, int], t: float) -> Tuple[int, int, int]:
    return (int(lerp(c0[0], c1[0], t)), int(lerp(c0[1], c1[1], t)), int(lerp(c0[2], c1[2], t)))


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


def neon_rrect(draw: ImageDraw.ImageDraw, box: Tuple[float, float, float, float], r: int, fill, glow_rgb: Tuple[int, int, int], intensity: float = 1.0) -> None:
    """Double-halo glowing electric neon rounded panel."""
    x0, y0, x1, y1 = box
    cr, cg, cb = glow_rgb
    rrect(draw, (x0 - 2, y0 - 2, x1 + 2, y1 + 2), r=r + 2, fill=None, outline=(cr, cg, cb, int(72 * intensity)), width=4)
    rrect(draw, (x0, y0, x1, y1), r=r, fill=fill, outline=(cr, cg, cb, int(190 * intensity)), width=2)
    rrect(draw, (x0 + 1, y0 + 1, x1 - 1, y1 - 1), r=max(1, r - 1), fill=None,
          outline=(min(255, cr + 90), min(255, cg + 90), min(255, cb + 90), int(230 * intensity)), width=1)


def wrap_text_cjk(text: str, font: ImageFont.FreeTypeFont, max_w: int) -> List[str]:
    """Wrap mixed CJK/ASCII text cleanly by pixel width without splitting ASCII words/numbers."""
    tokens = re.findall(r"[A-Za-z0-9_.\-+%/×→←✓·◆$]+|\s+|.", text)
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


_NEON_BG_CACHE: Dict[str, np.ndarray] = {}


def get_neon_canvas(somber: float = 0.0) -> Image.Image:
    """Luminous cyber-neon ambient gradient + blueprint micro-grid (cached in RAM, <1ms per frame)."""
    if "normal" not in _NEON_BG_CACHE:
        yy, xx = np.mgrid[0:HEIGHT, 0:WIDTH].astype(np.float32)
        nx = xx / float(WIDTH)
        ny = yy / float(HEIGHT)

        g_cyan = np.exp(-(((nx - 0.32) / 0.42) ** 2 + ((ny - 0.52) / 0.50) ** 2))
        g_mag = np.exp(-(((nx - 0.84) / 0.36) ** 2 + ((ny - 0.22) / 0.42) ** 2))
        g_gold = np.exp(-(((nx - 0.52) / 0.28) ** 2 + ((ny - 0.90) / 0.28) ** 2))
        r = 14.0 + 18.0 * g_cyan + 56.0 * g_mag + 22.0 * g_gold
        g = 24.0 + 58.0 * g_cyan + 18.0 * g_mag + 20.0 * g_gold
        b = 48.0 + 82.0 * g_cyan + 82.0 * g_mag + 26.0 * g_gold
        grid = ((np.arange(HEIGHT)[:, None] % 64 == 0) | (np.arange(WIDTH)[None, :] % 64 == 0)).astype(np.float32)
        r += grid * 10.0
        g += grid * 22.0
        b += grid * 34.0
        _NEON_BG_CACHE["normal"] = np.clip(np.stack([r, g, b], axis=2), 0, 255).astype(np.float32)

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
        arr = np.clip(_NEON_BG_CACHE["normal"] * (1.0 - somber) + _NEON_BG_CACHE["crimson"] * somber, 0, 255).astype(np.uint8)
    return Image.fromarray(arr, mode="RGB")


def rasterize_svg_bright(svg_path: Path, out_w: int, out_h: int) -> Image.Image:
    """Rasterize a clean bright unrouted engineering SVG into a crisp luminous pearl-white PIL Image."""
    if not HAS_RSVG or not svg_path.is_file():
        return Image.new("RGB", (out_w, out_h), (244, 248, 255))
    h = Rsvg.Handle.new_from_file(str(svg_path))
    dim = h.get_dimensions()
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, out_w, out_h)
    ctx = cairo.Context(surf)
    ctx.set_source_rgb(0.965, 0.980, 1.0)
    ctx.paint()
    sc = min(out_w / float(dim.width), out_h / float(dim.height))
    ctx.translate((out_w - dim.width * sc) * 0.5, (out_h - dim.height * sc) * 0.5)
    ctx.scale(sc, sc)
    h.render_cairo(ctx)
    buf = np.frombuffer(surf.get_data(), dtype=np.uint8).reshape((out_h, out_w, 4))
    return Image.fromarray(buf[:, :, [2, 1, 0]].copy(), mode="RGB")


def prerender_bright_svgs() -> Dict[str, Image.Image]:
    """Pre-rasterize all 4 bright unrouted engineering SVGs once at startup (<0.4s)."""
    t0 = time.time()
    fig = REPO / "docs/figures"
    svgs = {
        "l0_thumb": rasterize_svg_bright(fig / "arch_l0_soc_top.svg", 316, 168),
        "l1_full":  rasterize_svg_bright(fig / "arch_l1_cpu_pipeline.svg", 990, 514),
        "l2a_thumb": rasterize_svg_bright(fig / "arch_l2_frontend_bpu.svg", 316, 168),
        "l2b_thumb": rasterize_svg_bright(fig / "arch_l2_backend_memblock.svg", 316, 168),
        "l2a_full": rasterize_svg_bright(fig / "arch_l2_frontend_bpu.svg", 990, 508),
        "l2b_full": rasterize_svg_bright(fig / "arch_l2_backend_memblock.svg", 990, 508),
    }
    print(f"[SVGS] Rasterized 4 bright engineering schematics in {time.time()-t0:.2f}s (HAS_RSVG={HAS_RSVG})", flush=True)
    return svgs


def draw_glow_token(draw: ImageDraw.ImageDraw, x: float, y: float, col: Tuple[int, int, int], label: str = "", font=None, rad: int = 8) -> None:
    """Draw a blazing animated data/instruction packet token with outer neon halo."""
    cr, cg, cb = col
    draw.ellipse((x - rad - 5, y - rad - 5, x + rad + 5, y + rad + 5), fill=(cr, cg, cb, 75))
    draw.ellipse((x - rad, y - rad, x + rad, y + rad), fill=(cr, cg, cb, 235), outline=(255, 255, 255, 250), width=2)
    if label and font is not None:
        tw, th = font.getsize(label)
        bx0 = int(x - tw * 0.5 - 6)
        by0 = int(y - rad - th - 10)
        rrect(draw, (bx0, by0, bx0 + tw + 12, by0 + th + 6), r=4, fill=(12, 20, 38, 238), outline=(cr, cg, cb, 245), width=1)
        draw.text((bx0 + 6, by0 + 2), label, font=font, fill=(255, 255, 255, 255))


def draw_polyline_token(
    draw: ImageDraw.ImageDraw,
    pts: List[Tuple[float, float]],
    prog: float,
    col: Tuple[int, int, int],
    label: str,
    font,
) -> None:
    """Animate a glowing data packet moving smoothly along a multi-segment wire polyline (prog in 0..1)."""
    if len(pts) < 2:
        return
    segs = [math.hypot(pts[i + 1][0] - pts[i][0], pts[i + 1][1] - pts[i][1]) for i in range(len(pts) - 1)]
    tot = sum(segs)
    if tot < 1e-3:
        return
    # Draw glowing active wire trace
    draw.line(pts, fill=(*col, 95), width=6)
    draw.line(pts, fill=(*col, 235), width=2)
    dist = max(0.0, min(1.0, prog)) * tot
    acc = 0.0
    tx, ty = pts[-1]
    for i, sl in enumerate(segs):
        if acc + sl >= dist or i == len(segs) - 1:
            u = (dist - acc) / max(1e-3, sl)
            tx = lerp(pts[i][0], pts[i + 1][0], u)
            ty = lerp(pts[i][1], pts[i + 1][1], u)
            break
        acc += sl
    draw_glow_token(draw, tx, ty, col, label=label, font=font, rad=7)


def draw_l2a_bpu_fetch_stage(
    img: Image.Image,
    svgs: Dict[str, Image.Image],
    step_f: float,
    alpha: float,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> Image.Image:
    """Spotlight 1 (49.0-56.5s): Clean ZERO-OVERLAP full-stage dissolve to Bright L2A BPU + L1 I$ Fetch Animation!"""
    if alpha <= 0.02 or "l2a_full" not in svgs:
        return img
    # Clean dedicated left stage box (x: 54..1074, y: 88..994) completely replacing 2D silicon via smooth optical dissolve!
    sx0, sy0, sx1, sy1 = 54, 88, 1074, 994
    ix0, iy0, iw, ih = 68, 224, 990, 508
    ov = img.copy()
    od = ImageDraw.Draw(ov, "RGBA")
    # Clean solid studio-neon backdrop over left stage so ZERO silicon bleeds behind the bright schematic!
    rrect(od, (sx0, sy0, sx1, sy1), r=12, fill=(14, 24, 46, 255), outline=(0, 240, 255, 220), width=2)
    od.text((ix0, sy0 + 22), "LEVEL 2A · 明色原理图微距视角（零叠图纯净动画）", font=fonts["small"], fill=(0, 240, 255, 255))
    od.text((ix0, sy0 + 48), "三级覆写分支预测 → 16-FTQ → 从 4KB VIPT L1 I$ 提取 64-bit 指令包", font=fonts["h2"], fill=(252, 254, 255, 255))
    od.text((ix0, sy0 + 82), "与左侧 NW BPU / SW L1 I$ 真实物理硅片 1:1 对应 · 随 ↑CLK 分步演示取指细节", font=fonts["body"], fill=(186, 212, 238, 245))

    card = svgs["l2a_full"].copy()
    cd = ImageDraw.Draw(card, "RGBA")

    def _pt(nx: float, ny: float) -> Tuple[float, float]:
        return nx * iw, ny * ih

    if step_f < 3.5:
        phase_txt = "步骤 1/3 · S1 uBTB 零拍发起分支预测（避免顺序 PC+4 前端空泡）"
        p_col = (0, 210, 255)
        rrect(cd, (0.12 * iw, 0.22 * ih, 0.22 * iw, 0.34 * ih), r=6, fill=(0, 220, 255, 48), outline=(0, 175, 235, 255), width=3)
        u = min(1.0, step_f / 3.5)
        draw_polyline_token(cd, [_pt(0.08, 0.30), _pt(0.17, 0.28), _pt(0.45, 0.34)], u, (0, 195, 245), "PC→S1 uBTB", pick_font("PC→S1 uBTB", "mono_xs", fonts))
    elif step_f < 6.8:
        phase_txt = "步骤 2/3 · S2 4×1KB TAGE-SC-L 1 拍覆写修正目标 → 锁存入 16-FTQ"
        p_col = (0, 230, 155)
        rrect(cd, (0.12 * iw, 0.72 * ih, 0.24 * iw, 0.85 * ih), r=6, fill=(0, 220, 145, 42), outline=(0, 175, 115, 255), width=3)
        rrect(cd, (0.23 * iw, 0.42 * ih, 0.34 * iw, 0.51 * ih), r=6, fill=(0, 220, 145, 48), outline=(0, 175, 115, 255), width=3)
        rrect(cd, (0.49 * iw, 0.31 * ih, 0.57 * iw, 0.48 * ih), r=6, fill=(0, 210, 255, 48), outline=(0, 165, 235, 255), width=3)
        u = min(1.0, (step_f - 3.5) / 3.3)
        draw_polyline_token(cd, [_pt(0.18, 0.78), _pt(0.28, 0.46), _pt(0.46, 0.38), _pt(0.53, 0.38)], u, (0, 195, 125), "S2 TAGE 覆写→FTQ", fonts["cjk_12"])
    else:
        phase_txt = "步骤 3/3 · FTQ 查 4KB VIPT L1 I$ → Tag HIT ✓ → 从 SRAM 提出 64b [I20|I21] 至 IBuf！"
        p_col = (56, 170, 255)
        rrect(cd, (0.60 * iw, 0.45 * ih, 0.71 * iw, 0.68 * ih), r=6, fill=(56, 170, 255, 52), outline=(28, 120, 245, 255), width=3)
        rrect(cd, (0.72 * iw, 0.32 * ih, 0.79 * iw, 0.43 * ih), r=6, fill=(0, 220, 145, 58), outline=(0, 175, 115, 255), width=3)
        rrect(cd, (0.83 * iw, 0.44 * ih, 0.91 * iw, 0.54 * ih), r=6, fill=(255, 184, 0, 48), outline=(225, 140, 0, 255), width=3)
        rrect(cd, (0.915 * iw, 0.44 * ih, 0.98 * iw, 0.54 * ih), r=6, fill=(0, 210, 255, 55), outline=(0, 165, 235, 255), width=3)
        u = min(1.0, (step_f - 6.8) / 3.2)
        if u < 0.45:
            draw_polyline_token(cd, [_pt(0.54, 0.38), _pt(0.65, 0.38), _pt(0.65, 0.56)], u / 0.45, (0, 175, 245), "VA→L1 I$ 查表", fonts["cjk_12"])
        else:
            u2 = (u - 0.45) / 0.55
            draw_polyline_token(cd, [_pt(0.66, 0.56), _pt(0.76, 0.56), _pt(0.81, 0.49), _pt(0.87, 0.49), _pt(0.95, 0.49)], u2, (245, 130, 0), "提取 64b [I20|I21]!", fonts["cjk_12"])
            rrect(cd, (0.72 * iw, 0.25 * ih, 0.79 * iw, 0.31 * ih), r=4, fill=(0, 170, 105, 240))
            cd.text((0.728 * iw, 0.262 * ih), "HIT ✓", font=fonts["cjk_11"], fill=(255, 255, 255, 255))

    ov.paste(card, (ix0, iy0))
    od = ImageDraw.Draw(ov, "RGBA")
    neon_rrect(od, (ix0, iy0, ix0 + iw, iy0 + ih), r=8, fill=None, glow_rgb=(0, 240, 255), intensity=0.95)

    # Clean dedicated bottom progress & explanation card (completely outside the diagram!)
    by0 = iy0 + ih + 26
    rrect(od, (ix0, by0, ix0 + iw, sy1 - 24), r=8, fill=(20, 32, 58, 245), outline=(*p_col, 225), width=1)
    od.text((ix0 + 20, by0 + 18), phase_txt, font=fonts["h3"], fill=(252, 254, 255, 255))
    steps_meta = [
        ("① S1 uBTB (0c)", step_f < 3.5, (0, 240, 255)),
        ("② S2 TAGE 覆写 (1c)", 3.5 <= step_f < 6.8, (0, 255, 163)),
        ("③ L1 I$ 查表命中 → 64b 提取至 IBuf", step_f >= 6.8, (255, 184, 0)),
    ]
    px_s = ix0 + 20
    for st_l, st_a, st_c in steps_meta:
        pw = fonts["small"].getsize(st_l)[0] + 28
        rrect(od, (px_s, by0 + 60, px_s + pw, by0 + 92), r=5,
              fill=(*st_c, 72 if st_a else 18), outline=(*st_c, 245 if st_a else 110), width=2 if st_a else 1)
        od.text((px_s + 14, by0 + 67), st_l, font=fonts["small"], fill=(255, 255, 255, 255) if st_a else (162, 184, 212, 220))
        px_s += pw + 16
    od.text((ix0 + 20, by0 + 114), "注：OpenRAM 采用 negedge 采样 → posedge 输出，1 拍内完成 Tag 比对 + Way Mux + 64b→2W RVC 对齐", font=fonts["body"], fill=(186, 210, 236, 240))
    return Image.blend(img, ov, alpha) if alpha < 0.99 else ov


def draw_l2b_rename_stage(
    img: Image.Image,
    svgs: Dict[str, Image.Image],
    step_f: float,
    alpha: float,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> Image.Image:
    """Spotlight 2 (61.5-69.0s): Clean ZERO-OVERLAP full-stage dissolve to Bright L2B Rename WAW Split Animation!"""
    if alpha <= 0.02 or "l2b_full" not in svgs:
        return img
    sx0, sy0, sx1, sy1 = 54, 88, 1074, 994
    ix0, iy0, iw, ih = 68, 224, 990, 508
    ov = img.copy()
    od = ImageDraw.Draw(ov, "RGBA")
    rrect(od, (sx0, sy0, sx1, sy1), r=12, fill=(14, 24, 46, 255), outline=(0, 255, 163, 220), width=2)
    od.text((ix0, sy0 + 22), "LEVEL 2B · 明色原理图微距视角（零叠图纯净动画）", font=fonts["small"], fill=(0, 255, 163, 255))
    od.text((ix0, sy0 + 48), "2-Wide 寄存器重命名：sRAT + FreeList 瞬间消除 a1 写后写（WAW）假依赖", font=fonts["h2"], fill=(252, 254, 255, 255))
    od.text((ix0, sy0 + 82), "与中心区 Mid-End / 3×8 IQ 真实物理硅片 1:1 对应 · 随 ↑CLK 演示重命名分裂派发", font=fonts["body"], fill=(186, 212, 238, 245))

    card = svgs["l2b_full"].copy()
    cd = ImageDraw.Draw(card, "RGBA")

    def _pt(nx: float, ny: float) -> Tuple[float, float]:
        return nx * iw, ny * ih

    rrect(cd, (0.12 * iw, 0.21 * ih, 0.19 * iw, 0.32 * ih), r=6, fill=(0, 220, 145, 52), outline=(0, 175, 115, 255), width=3)
    rrect(cd, (0.26 * iw, 0.22 * ih, 0.35 * iw, 0.45 * ih), r=6, fill=(255, 184, 0, 44), outline=(225, 140, 0, 255), width=3)
    rrect(cd, (0.36 * iw, 0.22 * ih, 0.42 * iw, 0.56 * ih), r=6, fill=(255, 184, 0, 44), outline=(225, 140, 0, 255), width=3)

    if step_f < 4.5:
        u = min(1.0, step_f / 4.5)
        draw_polyline_token(cd, [_pt(0.06, 0.34), _pt(0.15, 0.26)], u, (235, 50, 95), "两条同写 a1 (WAW!)", fonts["cjk_12"])
        phase_txt = "步骤 1/2 · I41 与 I44 同写架构寄存器 a1 → 触发 sRAT 同名写冲突检测"
        p_col = (255, 64, 110)
    else:
        u = min(1.0, (step_f - 4.5) / 5.5)
        draw_polyline_token(cd, [_pt(0.16, 0.26), _pt(0.22, 0.34), _pt(0.30, 0.26), _pt(0.39, 0.32)], u, (0, 195, 125), "a1 → P33 (IQ_ALU0)", fonts["cjk_12"])
        draw_polyline_token(cd, [_pt(0.16, 0.48), _pt(0.22, 0.38), _pt(0.30, 0.39), _pt(0.39, 0.42)], u, (0, 165, 235), "a1 → P38 (IQ_ALU1)", fonts["cjk_12"])
        phase_txt = "步骤 2/2 · FreeList 分配独立物理槽 P33 & P38 → 双轨零阻塞并行冲入 3×8 IQ + 64-PRF！"
        p_col = (0, 255, 163)

    ov.paste(card, (ix0, iy0))
    od = ImageDraw.Draw(ov, "RGBA")
    neon_rrect(od, (ix0, iy0, ix0 + iw, iy0 + ih), r=8, fill=None, glow_rgb=(0, 255, 163), intensity=0.95)

    by0 = iy0 + ih + 26
    rrect(od, (ix0, by0, ix0 + iw, sy1 - 24), r=8, fill=(20, 32, 58, 245), outline=(*p_col, 225), width=1)
    od.text((ix0 + 20, by0 + 18), phase_txt, font=fonts["h3"], fill=(252, 254, 255, 255))
    steps_meta = [
        ("① 同名写 a1 假依赖冲突检测", step_f < 4.5, (255, 64, 110)),
        ("② sRAT 重命名拆分 (a1 → P33 & P38) → 2-Wide 并行派发", step_f >= 4.5, (0, 255, 163)),
    ]
    px_s = ix0 + 20
    for st_l, st_a, st_c in steps_meta:
        pw = fonts["small"].getsize(st_l)[0] + 28
        rrect(od, (px_s, by0 + 60, px_s + pw, by0 + 92), r=5,
              fill=(*st_c, 72 if st_a else 18), outline=(*st_c, 245 if st_a else 110), width=2 if st_a else 1)
        od.text((px_s + 14, by0 + 67), st_l, font=fonts["small"], fill=(255, 255, 255, 255) if st_a else (162, 184, 212, 220))
        px_s += pw + 16
    od.text((ix0 + 20, by0 + 114), "注：同时在 4-Slot Checkpoint 保存分支快照，若后续分支猜错可 1 拍无损回滚 sRAT & FreeList", font=fonts["body"], fill=(186, 210, 236, 240))
    return Image.blend(img, ov, alpha) if alpha < 0.99 else ov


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
    max_per_bucket: int = 240,
    max_bg_per_layer: int = 1600,
) -> Tuple[Dict[str, np.ndarray], List[np.ndarray], Dict[str, Tuple[float, float, int]], List[np.ndarray]]:
    """Parse real met1..met5 wires into DETERMINISTIC fixed per-bucket subsets (zero per-frame flicker!)."""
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
                cur_pol = sum(ord(ch) for ch in cur_net) & 1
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

            if len(patch_layers[lyr]) < 750 and (x1 > px0 and x0 < px1 and y1 > py0 and y0 < py1):
                cx0 = max(px0, min(px1, seg[0])) - px0
                cy0 = max(py0, min(py1, seg[1])) - py0
                cx1 = max(px0, min(px1, seg[2])) - px0
                cy1 = max(py0, min(py1, seg[3])) - py0
                if abs(cx1 - cx0) + abs(cy1 - cy0) >= 3.0:
                    patch_layers[lyr].append((cx0, cy0, cx1, cy1))

            seg_len = max(w, h)
            if seg_len < 16.0:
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
    print(f"[GUIDES] Parsed {guides_path.name} in {time.time()-t0:.2f}s | fixed_bk_max={max_per_bucket}", flush=True)
    return bk_np, bg_np, centroids, patch_np


def prerender_2d_silicon_layers(
    def_path: Path,
    patch_box: Tuple[float, float, float, float] = (1760.0, 1420.0, 1940.0, 1600.0),
    canvas_w: int = 1040,
    canvas_h: int = 944,
) -> Tuple[Dict[str, np.ndarray], List[Tuple[float, float, float, float, str]]]:
    """Pre-rasterize ALL 245,925 real placed stdcells from 04_grt_logo.def into per-subsystem 2D NumPy layers."""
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

            ix = int(x * sx)
            iy = canvas_h - 1 - int(y * sy)
            if 0 <= ix < canvas_w - 1 and 0 <= iy < canvas_h - 1:
                dom_grids[dom][iy:iy + 2, ix:ix + 2] = 1.0

            if len(patch_cells) < 520 and px0 <= x <= px1 - 4.0 and py0 <= y <= py1 - 3.33:
                cw = 4.8 if "df" in ml else (3.36 if "buf" in ml else 2.4)
                patch_cells.append((x - px0, y - py0, x - px0 + cw, y - py0 + 3.33, dom))

    print(f"[DEF2D] Rasterized 245k real cells in {time.time()-t0:.2f}s | patch_cells={len(patch_cells)}", flush=True)
    return dom_grids, patch_cells


def _gaussian_smooth_1d(arr: np.ndarray, sigma_frames: float) -> np.ndarray:
    """Pure-NumPy zero-phase Gaussian temporal smoother so all transitions glide seamlessly."""
    if sigma_frames < 0.5:
        return arr.copy()
    rad = int(math.ceil(3.0 * sigma_frames))
    k = np.arange(-rad, rad + 1, dtype=np.float64)
    w = np.exp(-0.5 * (k / sigma_frames) ** 2)
    w /= np.sum(w)
    pad = np.pad(arr, (rad, rad), mode="edge")
    return np.convolve(pad, w, mode="valid")


class PrecomputedEnvelopes:
    """Pre-compute smooth temporal envelopes on the 132s core body 30 fps frame grid (<10 ms) for silky dissolves."""

    def __init__(self, trace: List[CycleRecord], tl: ContinuousClockTimeline) -> None:
        n = BODY_FRAMES
        self.somber = np.zeros(n, dtype=np.float32)
        self.use_3d = np.zeros(n, dtype=np.float32)
        self.dom = {k: np.zeros(n, dtype=np.float32) for k in DOM_COL}
        self.macro = {k: np.zeros(n, dtype=np.float32) for k in ("bpu", "icache", "dcache", "logo")}

        raw_somber = np.zeros(n, dtype=np.float64)
        raw_3d = np.zeros(n, dtype=np.float64)
        raw_dom = {k: np.zeros(n, dtype=np.float64) for k in DOM_COL}
        raw_mac = {k: np.zeros(n, dtype=np.float64) for k in ("bpu", "icache", "dcache", "logo")}

        for fi in range(n):
            t = fi / float(FPS)
            if t < 110.5:
                phi, _, _, _, _ = tl.query(t)
                rec = trace[min(len(trace) - 1, int(phi))]
                raw_somber[fi] = rec.somber_target
                raw_3d[fi] = rec.use_3d_target
                for k in DOM_COL:
                    raw_dom[k][fi] = rec.dom_act.get(k, 0.35)
                for k in raw_mac:
                    raw_mac[k][fi] = rec.macro_glow.get(k, 0.45)
            else:
                raw_somber[fi] = 0.0
                raw_3d[fi] = 1.0
                for k in DOM_COL:
                    raw_dom[k][fi] = 0.85
                for k in raw_mac:
                    raw_mac[k][fi] = 0.90 if k != "logo" else 1.0

        # Apply smooth zero-phase Gaussian temporal smoothing (zero snapping!)
        self.somber = _gaussian_smooth_1d(raw_somber, sigma_frames=8.5).astype(np.float32)   # ~0.6s roll
        self.use_3d = _gaussian_smooth_1d(raw_3d, sigma_frames=10.5).astype(np.float32)      # ~1.0s optical dissolve
        for k in DOM_COL:
            self.dom[k] = _gaussian_smooth_1d(raw_dom[k], sigma_frames=4.5).astype(np.float32)
        for k in raw_mac:
            self.macro[k] = _gaussian_smooth_1d(raw_mac[k], sigma_frames=5.0).astype(np.float32)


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
    """Render our radiant Neon Gemini Four-Pointed Star emblem right inside the NE met4/met5 silicon bay!"""
    lx0, ly0, lw, lh = 2640.24, 2264.40, 312.0, 299.7
    lcx, lcy = lx0 + lw * 0.5, ly0 + lh * 0.5
    # met4 cyan neon base halo polygon
    star_m4_um = gemini_star_polygon(lcx, lcy, lw * 0.40, lh * 0.40, n=40, power=2.65)
    pts_m4 = [cam.proj_pt(ux, uy, z_m4) for ux, uy in star_m4_um]
    draw.polygon(pts_m4, fill=(0, 240, 255, int(135 + 100 * spot)))

    # met5 NE bay sleek dark glass base + cyan-violet neon bezel
    bpts = [cam.proj_pt(lx0, ly0, z_m5), cam.proj_pt(lx0 + lw, ly0, z_m5),
            cam.proj_pt(lx0 + lw, ly0 + lh, z_m5), cam.proj_pt(lx0, ly0 + lh, z_m5)]
    draw.polygon(bpts, fill=(14, 22, 44, 228), outline=(0, 240, 255, int(170 + 85 * spot)))

    # met5 prismatic Neon Gemini Four-Pointed Star (4 crystal quadrants + bright white-cyan core)
    star_m5_um = gemini_star_polygon(lcx, lcy, lw * 0.44, lh * 0.44, n=48, power=2.65)
    pts_m5 = [cam.proj_pt(ux, uy, z_m5) for ux, uy in star_m5_um]
    c_pt = cam.proj_pt(lcx, lcy, z_m5)
    q_cols = [(0, 240, 255), (178, 92, 255), (56, 178, 255), (120, 232, 255)]
    for qi in range(4):
        i0, i1 = qi * 12, (qi + 1) * 12
        seg = [c_pt] + pts_m5[i0:i1 + 1] if i1 < len(pts_m5) else [c_pt] + pts_m5[i0:] + [pts_m5[0]]
        draw.polygon(seg, fill=(*q_cols[qi], int(195 + 60 * spot)))
    draw.line(pts_m5 + [pts_m5[0]], fill=(242, 252, 255, int(210 + 45 * spot)), width=1)
    core_um = gemini_star_polygon(lcx, lcy, lw * 0.21, lh * 0.21, n=32, power=2.55)
    draw.polygon([cam.proj_pt(ux, uy, z_m5) for ux, uy in core_um], fill=(252, 254, 255, int(225 + 30 * spot)))
    if gdraw is not None and spot > 0.35:
        gdraw.polygon(pts_m5, fill=(0, 240, 255, int(115 * spot)))
        gdraw.polygon(pts_m4, fill=(178, 92, 255, int(85 * spot)))


def composite_2d_silicon(
    dom_grids: Dict[str, np.ndarray],
    dom_boost: Dict[str, float],
    macro_glow: Dict[str, float],
    logo_geom: dict,
    clk_pulse: float = 0.0,
    somber: float = 0.0,
) -> Image.Image:
    """Fast vivid Neon 2D silicon composition with rising-edge clk_tree pulse & domain bloom."""
    h, w = next(iter(dom_grids.values())).shape
    rgb = np.zeros((h, w, 3), dtype=np.float32)
    rgb[:, :, 0] = lerp(14.0, 26.0, somber)
    rgb[:, :, 1] = lerp(24.0, 11.0, somber)
    rgb[:, :, 2] = lerp(48.0, 26.0, somber)

    glow_rgb = np.zeros((h, w, 3), dtype=np.float32)
    for dom, grid in dom_grids.items():
        b = dom_boost.get(dom, 0.32)
        if dom == "clk_tree":
            b = 0.35 + 0.65 * clk_pulse
        cr, cg, cb = DOM_COL[dom]
        if somber > 0.01 and dom != "clk_tree":
            cr = lerp(cr, 255.0 if b > 0.55 else 92.0, somber * 0.72)
            cg = lerp(cg, 46.0 if b > 0.55 else 54.0, somber * 0.78)
            cb = lerp(cb, 99.0 if b > 0.55 else 88.0, somber * 0.78)
        gain = 1.28 if b > 0.72 else 1.02
        rgb[:, :, 0] += grid * cr * b * gain
        rgb[:, :, 1] += grid * cg * b * gain
        rgb[:, :, 2] += grid * cb * b * gain
        if b > 0.72:
            glow_rgb[:, :, 0] += grid * cr * 0.42
            glow_rgb[:, :, 1] += grid * cg * 0.42
            glow_rgb[:, :, 2] += grid * cb * 0.42

    if np.max(glow_rgb) > 5.0:
        g_small = Image.fromarray(np.clip(glow_rgb, 0, 255).astype(np.uint8), mode="RGB").resize((w // 4, h // 4), Image.BILINEAR)
        g_blur = g_small.filter(ImageFilter.GaussianBlur(radius=4.0)).resize((w, h), Image.BILINEAR)
        rgb += np.asarray(g_blur, dtype=np.float32) * 0.62

    img = Image.fromarray(np.clip(rgb, 0, 255).astype(np.uint8), mode="RGB")
    draw = ImageDraw.Draw(img, "RGBA")
    sx = (w - 1) / DIE_W
    sy = (h - 1) / DIE_H

    b_col = lerp_rgb((0, 240, 255), (255, 46, 99), somber)
    draw.rectangle((0, 0, w - 1, h - 1), outline=(*b_col, 145), width=4)
    draw.rectangle((2, 2, w - 3, h - 3), outline=(min(255, b_col[0] + 80), min(255, b_col[1] + 80), min(255, b_col[2] + 80), 245), width=2)

    for mid, mlbl, dom, mx0, my0, mw, mh, (mr, mg, mb) in MACROS:
        x0, x1 = int(mx0 * sx), int((mx0 + mw) * sx)
        y1, y0 = h - 1 - int(my0 * sy), h - 1 - int((my0 + mh) * sy)
        if dom == "logo":
            spot = macro_glow.get("logo", 0.90)
            draw.rectangle((x0 - 2, y0 - 2, x1 + 2, y1 + 2), outline=(0, 240, 255, 130), width=3)
            draw.rectangle((x0, y0, x1, y1), fill=(14, 22, 44, 248), outline=(120, 232, 255, int(205 + 50 * spot)), width=2)
            # Prismatic Neon Gemini Four-Pointed Star inside the NE silicon bay!
            scx, scy = 0.5 * (x0 + x1), 0.5 * (y0 + y1)
            srx, sry = (x1 - x0) * 0.42, (y1 - y0) * 0.42
            s_pts = gemini_star_polygon(scx, scy, srx, sry, n=48, power=2.65)
            q_cols = [(0, 240, 255), (178, 92, 255), (56, 178, 255), (120, 232, 255)]
            for qi in range(4):
                i0, i1 = qi * 12, (qi + 1) * 12
                seg = [(scx, scy)] + s_pts[i0:i1 + 1] if i1 < len(s_pts) else [(scx, scy)] + s_pts[i0:] + [s_pts[0]]
                draw.polygon(seg, fill=(*q_cols[qi], 245))
            draw.line(s_pts + [s_pts[0]], fill=(242, 252, 255, 250), width=1)
            c_pts = gemini_star_polygon(scx, scy, srx * 0.46, sry * 0.46, n=32, power=2.55)
            draw.polygon(c_pts, fill=(252, 254, 255, 252))
        else:
            gl = macro_glow.get(dom, 0.45)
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
    clk_phase: float,
    fonts: Dict[str, ImageFont.FreeTypeFont],
    somber: float = 0.0,
) -> Image.Image:
    """Zero-flicker 3D 5-metal exploded stack with FIXED wire sets + smooth CLK-locked traveling neon waves!"""
    draw = ImageDraw.Draw(img, "RGBA")
    draw_iso_box(
        draw, cam, 0, 0, DIE_W, DIE_H, 0.0, 14.0,
        top_col=(28, 42, 68, 248), side_l=(18, 28, 48, 255), side_r=(13, 21, 38, 255),
        edge_col=(96, 152, 224, 200),
    )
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

    # Deterministic fixed wire bundles — ZERO per-frame random offset (completely eliminates noise/flicker!)
    active_by_layer: List[List[Tuple[np.ndarray, Tuple[int, int, int], float]]] = [[] for _ in range(5)]
    for bname, (inten, mode) in active_buckets.items():
        if inten <= 0.08 or bname not in bk_np:
            continue
        arr = bk_np[bname]
        if len(arr) == 0:
            continue
        # Always pick the SAME stable physical wires for this bucket!
        sub = arr[:160]
        for lyr in range(5):
            mask = sub[:, 4] == lyr
            if not np.any(mask):
                continue
            s_lyr = sub[mask]
            if mode == "crimson":
                col = (255, 46, 99)
            elif mode == "gold":
                col = (255, 212, 48)
            elif mode == "violet":
                col = (217, 70, 239)
            else:
                col = (0, 240, 255) if (lyr % 2 == 0) else (0, 255, 163)
            active_by_layer[lyr].append((s_lyr[:, :4], col, inten))

    for lyr in range(5):
        z = z_layers[lyr]
        br, bg, bb = LAYER_BG_RGB[lyr]
        if somber > 0.05:
            br, bg, bb = int(lerp(br, 160, somber * 0.55)), int(lerp(bg, 58, somber * 0.65)), int(lerp(bb, 88, somber * 0.60))
        draw_die_plane(draw, cam, DIE_W, DIE_H, z, fill_rgba=(br // 3, bg // 3, bb // 3, 36), edge_rgba=(br, bg, bb, 165))
        lx, ly = cam.proj_pt(0, DIE_H, z)
        draw.text((lx - 44, ly - 7), LAYER_NAMES[lyr], font=fonts["mono_xs"], fill=(min(255, br + 65), min(255, bg + 65), min(255, bb + 65), 248))

        bg_segs = bg_np[lyr]
        if len(bg_segs) > 0:
            step = max(1, len(bg_segs) // 1100)
            proj_bg = cam.proj_segs(bg_segs[::step], z)
            lc = (min(255, br + 35), min(255, bg + 35), min(255, bb + 35), 125 if lyr < 4 else 185)
            for row in proj_bg:
                draw.line([(float(row[0]), float(row[1])), (float(row[2]), float(row[3]))], fill=lc, width=1)

        if lyr == 4:
            draw_logo_3d(draw, gdraw, cam, logo_geom, z_layers[3], z_layers[4], logo_spot)
            if logo_spot > 0.92:
                hx, hy = cam.proj_pt(2796.0, 2414.0, z_layers[4])
                pulse = 0.78 + 0.22 * math.sin(clk_phase * 2.2)
                gdraw.ellipse((hx - 62, hy - 38, hx + 62, hy + 38), fill=(0, 240, 255, int(86 * pulse)))
                gdraw.ellipse((hx - 36, hy - 22, hx + 36, hy + 22), fill=(178, 92, 255, int(72 * pulse)))

        # Smooth liquid traveling signal pulse along fixed physical wires (synced to CLK phase!)
        for seg_arr, (cr, cg, cb), inten in active_by_layer[lyr]:
            proj_a = cam.proj_segs(seg_arr, z)
            # Continuous smooth wave position along chip X (0..1)
            x_norm = 0.5 * (seg_arr[:, 0] + seg_arr[:, 2]) / DIE_W
            waves = 0.50 + 0.50 * np.sin(2.0 * math.pi * (x_norm * 1.8 - clk_phase * 0.65))
            for idx_r, row in enumerate(proj_a):
                w_val = float(waves[idx_r])
                eff = inten * (0.42 + 0.58 * w_val)
                ac = int(min(255, 110 + 145 * eff))
                ag = int(min(230, 55 + 150 * eff))
                p0, p1 = (float(row[0]), float(row[1])), (float(row[2]), float(row[3]))
                gdraw.line([p0, p1], fill=(cr, cg, cb, ag), width=3)
                draw.line([p0, p1], fill=(min(255, cr + 55), min(255, cg + 55), min(255, cb + 55), ac), width=1)

    bloom = glow_img.filter(ImageFilter.GaussianBlur(radius=4.0))
    base_rgb = np.asarray(img, dtype=np.int16)
    bl = np.asarray(bloom, dtype=np.float32)
    comp = np.clip(base_rgb + bl[:, :, :3] * (bl[:, :, 3:4] / 255.0) * 1.25, 0, 255).astype(np.uint8)
    return Image.fromarray(comp, mode="RGB")


def draw_clk_scope_widget(
    draw: ImageDraw.ImageDraw,
    x0: int, y0: int, x1: int, y1: int,
    t: float,
    tl: ContinuousClockTimeline,
    cycle_num: int,
    f_disp_hz: float,
    somber: float,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> float:
    """Live scrolling CLK square-wave oscilloscope + rising-edge LED + Cycle Counter. Returns clk_pulse in [0,1]."""
    _, _, cp_now, _, _ = tl.query(t)
    phi_frac = cp_now - math.floor(cp_now)
    clk_pulse = math.exp(-phi_frac * 6.5) if t >= 15.0 else 0.0
    is_high = (phi_frac < 0.50) and (t >= 15.0)

    glow = lerp_rgb((0, 240, 255), (255, 46, 99), somber)
    rrect(draw, (x0, y0, x1, y1), r=8, fill=(14, 24, 46, 225), outline=(*glow, 185), width=1)

    # Left badge: CLK + Rising Edge LED
    led_a = int(75 + 180 * clk_pulse)
    draw.ellipse((x0 + 12, y0 + 16, x0 + 26, y0 + 30), fill=(*glow, led_a), outline=(255, 255, 255, int(110 + 145 * clk_pulse)), width=1)
    draw.text((x0 + 34, y0 + 10), "CLK", font=fonts["mono"], fill=(250, 252, 255, 255))
    draw.text((x0 + 34, y0 + 28), "↑POS" if clk_pulse > 0.35 else ("HIGH" if is_high else "LOW "), font=fonts["mono_xs"],
              fill=(*glow, 255) if clk_pulse > 0.35 else (165, 190, 220, 230))

    # Scrolling square-wave plot window (shows past 2.2 seconds of true continuous clock phase!)
    wx0, wy0, wx1, wy1 = x0 + 82, y0 + 9, x1 - 246, y1 - 9
    draw.rectangle((wx0, wy0, wx1, wy1), fill=(9, 16, 32, 245), outline=(42, 64, 98, 200), width=1)
    y_hi, y_lo = wy0 + 6, wy1 - 6
    n_samp = max(60, (wx1 - wx0) // 2)
    win_s = 2.2
    prev_pt = None
    prev_hi = None
    for i in range(n_samp):
        frac = i / float(n_samp - 1)
        ts = max(0.0, t - (1.0 - frac) * win_s)
        _, _, cp_s, _, _ = tl.query(ts)
        hi = ((cp_s - math.floor(cp_s)) < 0.50) and (ts >= 15.0)
        px = wx0 + 2 + frac * (wx1 - wx0 - 4)
        py = y_hi if hi else y_lo
        if prev_pt is not None:
            if hi != prev_hi:
                draw.line([(px, prev_pt[1]), (px, py)], fill=(*glow, 245), width=2)
                if hi:
                    # Crisp bright rising-edge vertical highlight!
                    draw.line([(px, y_lo), (px, y_hi)], fill=(255, 255, 255, 210), width=1)
            draw.line([prev_pt, (px, prev_pt[1])], fill=(*glow, 215), width=2)
        prev_pt = (px, py)
        prev_hi = hi
    # Right live playhead dot on the waveform
    if prev_pt is not None:
        draw.ellipse((prev_pt[0] - 3, prev_pt[1] - 3, prev_pt[0] + 3, prev_pt[1] + 3), fill=(255, 255, 255, 255), outline=(*glow, 255), width=1)

    # Right readout: Cycle Counter + Smooth Frequency
    rx = wx1 + 12
    cyc_str = f"CYC #{min(1000, cycle_num):04d}/1000" if t < 110.5 else "CYC 148.8M (Linux)"
    draw.text((rx, y0 + 8), cyc_str, font=fonts["mono"], fill=(255, 224, 72, 255) if somber < 0.35 else (255, 160, 180, 255))
    draw.text((rx, y0 + 27), f"f_clk: {format_hz(f_disp_hz)}", font=fonts["mono_xs"], fill=(196, 224, 248, 245))
    return clk_pulse


def draw_gemini_intro(
    t: float,
    bg_np: List[np.ndarray],
    bk_np: Dict[str, np.ndarray],
    patch_np: List[np.ndarray],
    patch_cells: List[Tuple[float, float, float, float, str]],
    logo_geom: dict,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """0.0 - 7.0s: Sleek Prismatic Neon Gemini Four-Pointed Star Opening -> Arcs & Projects Directly into NE Silicon Bay!"""
    # Compute exact landing point on the NE corner of the Prologue 3D chip at t_prologue = 0.0!
    cam_l0 = IsoCamera(az_deg=-38.0, el_deg=27.0, scale=0.200, cx=494.0, cy=680.0)
    z_m5_0 = 22.0 + 4.0 * 8.0
    dst_x, dst_y = cam_l0.proj_pt(2796.24, 2414.25, z_m5_0)

    # Background: starts in deep prismatic neon space, smoothly cross-dissolves into Prologue 3D stage over 4.6..6.4s!
    p_bg = smoothstep((t - 4.6) / 1.8)
    if p_bg <= 0.01:
        img = get_neon_canvas(0.0)
    elif p_bg >= 0.99:
        img = Image.fromarray(draw_prologue_split(0.0, bg_np, bk_np, patch_np, patch_cells, logo_geom, fonts), mode="RGB")
    else:
        im_sp = get_neon_canvas(0.0)
        im_pr = Image.fromarray(draw_prologue_split(0.0, bg_np, bk_np, patch_np, patch_cells, logo_geom, fonts), mode="RGB")
        img = Image.blend(im_sp, im_pr, p_bg)

    draw = ImageDraw.Draw(img, "RGBA")

    # Starlight ignition (0.0..2.2s) -> Hero Hold (2.2..4.5s) -> Comet Arc Projection into NE Corner (4.5..6.5s) -> Lock-in Ripple (6.4..7.0s)
    src_x, src_y = WIDTH * 0.5, HEIGHT * 0.42
    ctrl_x, ctrl_y = WIDTH * 0.42, HEIGHT * 0.16  # graceful high arc over to left-panel NE corner!

    if t < 4.5:
        p_ign = smoothstep(t / 1.7)
        rad = 10.0 + 138.0 * p_ign
        sx, sy = src_x, src_y
        star_al = min(1.0, t / 0.45)
        # Expanding ignition shockwave ring (0.4..2.8s)
        if 0.35 < t < 3.0:
            u_r = (t - 0.35) / 2.65
            rr = 60.0 + 460.0 * smoothstep(u_r)
            ra = int(155 * (1.0 - u_r) ** 1.6)
            draw.ellipse((src_x - rr, src_y - rr, src_x + rr, src_y + rr), outline=(0, 240, 255, ra), width=2)
            rr2 = 30.0 + 340.0 * smoothstep(u_r)
            draw.ellipse((src_x - rr2, src_y - rr2, src_x + rr2, src_y + rr2), outline=(178, 92, 255, int(ra * 0.75)), width=1)
        img = draw_gemini_star_neon(img, sx, sy, rad, shimmer=t, alpha=star_al, show_orbit=True)
        draw = ImageDraw.Draw(img, "RGBA")
    else:
        p_arc = smoothstep((t - 4.5) / 1.95)
        # Quadratic Bezier curve from screen center -> exact 3D NE bay coordinate!
        om = 1.0 - p_arc
        sx = om * om * src_x + 2.0 * om * p_arc * ctrl_x + p_arc * p_arc * dst_x
        sy = om * om * src_y + 2.0 * om * p_arc * ctrl_y + p_arc * p_arc * dst_y
        rad = lerp(148.0, 24.0, p_arc)
        # Luminous prismatic comet trail behind the flying star!
        if p_arc < 0.98:
            trail_pts = []
            for k in range(18):
                uk = max(0.0, p_arc - (17 - k) * 0.022)
                ok = 1.0 - uk
                tx = ok * ok * src_x + 2.0 * ok * uk * ctrl_x + uk * uk * dst_x
                ty = ok * ok * src_y + 2.0 * ok * uk * ctrl_y + uk * uk * dst_y
                trail_pts.append((tx, ty))
            for k in range(len(trail_pts) - 1):
                f_k = (k + 1) / float(len(trail_pts))
                tc = lerp_rgb((178, 92, 255), (0, 240, 255), f_k)
                draw.line([trail_pts[k], trail_pts[k + 1]], fill=(*tc, int(210 * (f_k ** 2) * (1.0 - 0.7 * p_arc))), width=max(1, int(8 * f_k)))
        # Fade flying star smoothly into the permanent embedded NE 3D star right as it touches down!
        fly_al = 1.0 - smoothstep((t - 6.35) / 0.55)
        if fly_al > 0.02:
            img = draw_gemini_star_neon(img, sx, sy, rad, shimmer=t * 1.4, alpha=fly_al, show_orbit=(p_arc < 0.45))
            draw = ImageDraw.Draw(img, "RGBA")
        # Touchdown NE lock-in ripple (6.30..7.00s)!
        if t >= 6.30:
            u_l = min(1.0, (t - 6.30) / 0.70)
            rl = 14.0 + 108.0 * smoothstep(u_l)
            al_l = int(220 * (1.0 - u_l) ** 1.4)
            draw.ellipse((dst_x - rl, dst_y - rl * 0.65, dst_x + rl, dst_y + rl * 0.65), outline=(0, 240, 255, al_l), width=3)
            draw.ellipse((dst_x - rl * 0.65, dst_y - rl * 0.42, dst_x + rl * 0.65, dst_y + rl * 0.42), outline=(255, 224, 72, int(al_l * 0.85)), width=2)

    # Sleek minimalist title lockup (fades in 1.5..2.4s, fades cleanly out 4.2..5.0s)
    t_al = smoothstep((t - 1.5) / 0.85) * (1.0 - smoothstep((t - 4.2) / 0.75))
    if t_al > 0.02:
        t1 = "GEMINI  ×  COREKERNEL-O2"
        t2 = "SKY130A 130 nm  ·  2-Wide Out-of-Order RISC-V Linux Processor"
        t3 = "从四芒星霓虹启幕 · 深入 245,925 真实标准单元与五层金属硅片"
        w1 = fonts["hero_xl"].getsize(t1)[0]
        w2 = fonts["mono_lg"].getsize(t2)[0]
        w3 = fonts["h3"].getsize(t3)[0]
        # Subtle glow shadow behind main title
        draw.text((WIDTH * 0.5 - w1 * 0.5, 650), t1, font=fonts["hero_xl"], fill=(0, 240, 255, int(90 * t_al)))
        draw.text((WIDTH * 0.5 - w1 * 0.5, 648), t1, font=fonts["hero_xl"], fill=(252, 254, 255, int(255 * t_al)))
        draw.line([(WIDTH * 0.5 - 220, 718), (WIDTH * 0.5 + 220, 718)], fill=(0, 240, 255, int(175 * t_al)), width=2)
        draw.text((WIDTH * 0.5 - w2 * 0.5, 736), t2, font=fonts["mono_lg"], fill=(165, 232, 255, int(245 * t_al)))
        draw.text((WIDTH * 0.5 - w3 * 0.5, 778), t3, font=fonts["h3"], fill=(208, 224, 245, int(225 * t_al)))

    return np.asarray(img, dtype=np.uint8)


def draw_prologue_split(
    t: float,
    bg_np: List[np.ndarray],
    bk_np: Dict[str, np.ndarray],
    patch_np: List[np.ndarray],
    patch_cells: List[Tuple[float, float, float, float, str]],
    logo_geom: dict,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """0.0 - 10.0s (body time): Split-screen 3D 5-metal-layer exploded full chip + 180x180 um real 3D cell/metal patch."""
    img = get_neon_canvas(0.0)
    draw = ImageDraw.Draw(img, "RGBA")
    p_exp = smoothstep((t - 0.4) / 4.8)
    p_right = smoothstep((t - 1.6) / 3.0)

    neon_rrect(draw, (38, 128, 944, 932), r=10, fill=(18, 30, 56, 205), glow_rgb=(0, 240, 255), intensity=0.85)
    neon_rrect(draw, (976, 128, 1882, 932), r=10, fill=(18, 30, 56, 205), glow_rgb=(217, 70, 239), intensity=0.85)

    draw.text((42, 30), "CoreKernel-O2 · SKY130A 130nm 三维真硅片版图", font=fonts["hero"], fill=(252, 254, 255, 255))
    draw.text((42, 78), "core_cpu_asic_top  /  3250 × 2950 µm (9.59 mm²)  /  245,925 StdCells · 8× OpenRAM · 5-Layer Metal", font=fonts["mono_sm"], fill=(165, 232, 255, 248))
    neon_rrect(draw, (1554, 34, 1880, 76), r=6, fill=(38, 30, 18, 210), glow_rgb=(255, 212, 48), intensity=0.9)
    draw.text((1574, 44), "SKY130 HS 12T · v1.2", font=fonts["mono_lg"], fill=(255, 224, 92, 255))

    draw.text((62, 146), "全芯片五层金属 · 3D 分解视图（246,478 真实绕线）", font=fonts["h3"], fill=(226, 234, 245, 250))
    cam_l = IsoCamera(az_deg=-38.0 + 3.0 * math.sin(t * 0.22), el_deg=27.0, scale=0.200, cx=494.0, cy=680.0)
    z_step = 8.0 + 52.0 * p_exp
    z_layers = [22.0 + i * z_step for i in range(5)]
    img = draw_3d_metal_stack(
        img, cam_l, z_layers, bg_np, bk_np,
        active_buckets={"clk_tree": (0.38 * p_exp, "toggle")},
        macro_glow={"bpu": 0.60 * p_exp, "icache": 0.60 * p_exp, "dcache": 0.60 * p_exp, "logo": 0.95 * p_exp},
        logo_geom=logo_geom, logo_spot=0.6 + 0.4 * p_exp, clk_phase=t * 0.6, fonts=fonts,
    )
    draw = ImageDraw.Draw(img, "RGBA")

    draw.text((1000, 146), "中后端局部微距 · 180 × 180 µm 真实单元与金属叠层", font=fonts["h3"], fill=(226, 234, 245, 250))
    cam_r = IsoCamera(az_deg=-42.0 + 4.0 * math.sin(t * 0.25 + 1.0), el_deg=29.0, scale=3.08, cx=1432.0, cy=682.0, w_um=180.0, h_um=180.0)
    draw_iso_box(
        draw, cam_r, 0, 0, 180.0, 180.0, 0.0, 16.0,
        top_col=(28, 42, 68, 248), side_l=(18, 28, 48, 255), side_r=(13, 21, 38, 255), edge_col=(96, 152, 224, 200),
    )
    for cx0, cy0, cx1, cy1, dom in patch_cells[:320]:
        cr, cg, cb = DOM_COL.get(dom, (0, 240, 255))
        draw_iso_box(
            draw, cam_r, cx0, cy0, cx1, cy1, 16.0, 26.0,
            top_col=(min(255, int(cr * 0.92)), min(255, int(cg * 0.92)), min(255, int(cb * 0.92)), 245),
            side_l=(int(cr * 0.62), int(cg * 0.62), int(cb * 0.62), 248),
            side_r=(int(cr * 0.42), int(cg * 0.42), int(cb * 0.42), 248),
            edge_col=(min(255, cr + 45), min(255, cg + 45), min(255, cb + 45), 175),
        )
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
        if lyr == 3:
            for xp in (26.0, 74.0, 122.0, 162.0):
                p0, p1 = cam_r.proj_pt(xp, 2.0, z), cam_r.proj_pt(xp, 178.0, z)
                draw.line([p0, p1], fill=(104, 232, 224, 210), width=3)
        elif lyr == 4:
            for yp, is_vdd in ((20.0, True), (56.0, False), (92.0, True), (128.0, False), (160.0, True)):
                p0, p1 = cam_r.proj_pt(2.0, yp, z), cam_r.proj_pt(178.0, yp, z)
                col_p = (255, 212, 48, 245) if is_vdd else (235, 172, 62, 220)
                draw.line([p0, p1], fill=col_p, width=5)
                if is_vdd:
                    draw.line([p0, p1], fill=(254, 249, 195, 195), width=1)

    lx = 52
    for i, nm in enumerate(LAYER_NAMES):
        br, bg, bb = LAYER_BG_RGB[i]
        draw.rectangle((lx, 962, lx + 16, 976), fill=(min(255, br + 45), min(255, bg + 45), min(255, bb + 45), 255))
        draw.text((lx + 24, 960), nm, font=fonts["mono"], fill=(226, 234, 245, 248))
        lx += 96
    draw.text((980, 960), "真实 SKY130A 5 层金属绕线 + 245,925 合法化标准单元 · 零噪点物理几何", font=fonts["body"], fill=(196, 210, 230, 245))
    return np.asarray(img, dtype=np.uint8)


def draw_dashboard_widget(
    draw: ImageDraw.ImageDraw,
    x0: int, y0: int, x1: int, y1: int,
    ipc_bars: List[int],
    ipc_mean: List[float],
    miss_flags: List[float],
    flush_flags: List[float],
    scroll_frac: float,
    time_scale_lbl: str,
    clk_str: str,
    br_acc: float,
    cache_miss_str: str,
    somber: float,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> None:
    """Continuously scrolling live telemetry dashboard with 4-tier time scale + Cache Miss & Flush annotations."""
    bd_col = lerp_rgb((72, 102, 146), (255, 46, 99), somber)
    rrect(draw, (x0, y0, x1, y1), r=8, fill=(17, 27, 48, 242), outline=(*bd_col, 230), width=1)

    draw.text((x0 + 16, y0 + 9), "实时性能仪表盘（随 CLK 滚动 · 瞬时/均值 IPC）", font=fonts["small"], fill=(210, 222, 238, 250))
    tiers = [("100ns", "100 ns"), ("10µs", "10 µs"), ("10ms", "10 ms"), ("1.0s", "1.0 s")]
    tw = 54
    tx_start = x1 - 12 - len(tiers) * (tw + 4)
    for ti, (tlbl, tkey) in enumerate(tiers):
        tx0 = tx_start + ti * (tw + 4)
        active = tkey in time_scale_lbl
        if active:
            ac = lerp_rgb((0, 240, 255), (255, 46, 99), somber)
            rrect(draw, (tx0, y0 + 6, tx0 + tw, y0 + 27), r=4, fill=(*ac, 88), outline=(*ac, 245), width=1)
            draw.text((tx0 + 7, y0 + 10), tlbl, font=fonts["mono_xs"], fill=(252, 254, 255, 255))
        else:
            rrect(draw, (tx0, y0 + 6, tx0 + tw, y0 + 27), r=4, fill=(24, 38, 62, 215), outline=(56, 80, 114, 180), width=1)
            draw.text((tx0 + 7, y0 + 10), tlbl, font=fonts["mono_xs"], fill=(162, 182, 208, 220))

    gx0, gy0, gx1, gy1 = x0 + 42, y0 + 35, x1 - 14, y1 - 60
    draw.rectangle((gx0, gy0, gx1, gy1), fill=(11, 18, 34, 248), outline=(50, 72, 108, 215), width=1)
    for val, lbl in ((2.0, "2.0"), (1.0, "1.0"), (0.0, "0.0")):
        gy = int(gy1 - (val / 2.15) * (gy1 - gy0))
        draw.line([(gx0, gy), (gx1, gy)], fill=(46, 66, 96, 200), width=1)
        draw.text((x0 + 12, gy - 7), lbl, font=fonts["mono_xs"], fill=(168, 186, 210, 240))

    n = len(ipc_mean)
    if n >= 2:
        bw = (gx1 - gx0 - 8) / float(max(1, n))
        # Smooth horizontal sub-cycle glide!
        x_shift = -scroll_frac * bw * 0.65
        flush_idx: Optional[int] = None
        miss_idx: Optional[int] = None
        for i in range(n):
            bv = ipc_bars[i]
            mf = miss_flags[i] if i < len(miss_flags) else 0.0
            ff = flush_flags[i] if i < len(flush_flags) else 0.0
            if ff > 0.5:
                flush_idx = i
            if mf > 0.5:
                miss_idx = i
            bx = max(gx0 + 2, gx0 + 4 + i * bw + x_shift)
            bx_r = min(gx1 - 2, bx + max(2, bw - 2))
            if bx_r <= bx:
                continue
            if ff > 0.4:
                # Tall crimson flush marker curtain
                draw.rectangle((int(bx), gy0 + 2, int(bx_r), gy1 - 1), fill=(255, 46, 99, 55))
            elif mf > 0.4:
                # Neon violet cache-miss pulse column
                draw.rectangle((int(bx), gy0 + 2, int(bx_r), gy1 - 1), fill=(217, 70, 239, 52))
            if bv > 0:
                bh = (min(2.0, bv) / 2.15) * (gy1 - gy0)
                bcol = (255, 46, 99, 145) if ff > 0.4 else ((217, 70, 239, 140) if mf > 0.4 else (0, 224, 255, 118))
                draw.rectangle((int(bx), int(gy1 - bh), int(bx_r), gy1 - 1), fill=bcol)

        pts = []
        for i, mv in enumerate(ipc_mean):
            px = max(gx0 + 3, min(gx1 - 3, gx0 + 4 + (i + 0.5) * bw + x_shift))
            py = gy1 - (min(2.05, max(0.0, mv)) / 2.15) * (gy1 - gy0)
            pts.append((px, py))
        area_poly = [(pts[0][0], gy1 - 1)] + pts + [(pts[-1][0], gy1 - 1)]
        draw.polygon(area_poly, fill=(255, 46, 99, 46) if somber > 0.35 else (0, 240, 255, 34))
        lcol = lerp_rgb((255, 224, 72), (255, 46, 99), somber)
        draw.line(pts, fill=(*lcol, 95), width=7)
        draw.line(pts, fill=(*lcol, 255), width=3)
        lx, ly = pts[-1]
        draw.ellipse((lx - 4, ly - 4, lx + 4, ly + 4), fill=(255, 255, 255, 255), outline=(*lcol, 255), width=2)

        if flush_idx is not None:
            fx, fy = pts[flush_idx]
            draw.ellipse((fx - 5, fy - 5, fx + 5, fy + 5), fill=(255, 46, 99, 255), outline=(255, 255, 255, 235), width=1)
            tx = max(gx0 + 6, min(gx1 - 102, fx - 42))
            ty = max(gy0 + 4, fy - 26)
            rrect(draw, (tx - 3, ty - 2, tx + 94, ty + 17), r=3, fill=(110, 20, 42, 235), outline=(255, 46, 99, 245), width=1)
            draw.text((tx + 3, ty), "FLUSH 骤降!", font=fonts["tiny"], fill=(255, 224, 230, 255))
        elif miss_idx is not None:
            mx, my = pts[miss_idx]
            draw.ellipse((mx - 5, my - 5, mx + 5, my + 5), fill=(217, 70, 239, 255), outline=(255, 255, 255, 235), width=1)
            tx = max(gx0 + 6, min(gx1 - 96, mx - 38))
            ty = max(gy0 + 4, my - 26)
            rrect(draw, (tx - 3, ty - 2, tx + 88, ty + 17), r=3, fill=(78, 22, 102, 235), outline=(217, 70, 239, 245), width=1)
            draw.text((tx + 4, ty), "D$ MISS!", font=fonts["tiny"], fill=(248, 212, 255, 255))

    my = y1 - 52
    cur_ipc = ipc_mean[-1] if ipc_mean else 0.0
    cols = [
        ("等效频率", clk_str, (72, 226, 252, 255) if somber < 0.35 else (255, 180, 196, 255)),
        ("均值 IPC / 分支率", f"{cur_ipc:.2f}  ·  {br_acc:.1f}%", (255, 224, 72, 255) if somber < 0.35 else (255, 82, 118, 255)),
        ("L1 Cache / 状态", cache_miss_str, (222, 152, 255, 255)),
    ]
    cw = (x1 - x0 - 32) // 3
    for ci, (k, v, vc) in enumerate(cols):
        cx = x0 + 16 + ci * cw
        draw.text((cx, my), k, font=fonts["tiny"], fill=(186, 202, 224, 245))
        draw.text((cx, my + 17), v, font=pick_font(v, "mono", fonts), fill=vc)


def draw_synced_logic_mini(
    draw: ImageDraw.ImageDraw,
    x0: int, y0: int, x1: int, y1: int,
    active_doms: Dict[str, float],
    bpu_expand: bool,
    somber: float,
    status_badge: str,
    fonts: Dict[str, ImageFont.FreeTypeFont],
    pkt_phase: float = -1.0,
) -> None:
    """Compact synchronized 6-block logic architecture with LIVE animated glowing data packets along inter-stage buses!"""
    rrect(draw, (x0, y0, x1, y1), r=8, fill=(17, 27, 48, 240), outline=(66, 94, 136, 225), width=1)
    draw.text((x0 + 14, y0 + 7), "同步微架构框图（指令令牌随 ↑CLK 流动）", font=fonts["small"], fill=(210, 222, 238, 248))
    if status_badge:
        bc = lerp_rgb((0, 255, 163), (255, 46, 99), somber)
        rrect(draw, (x1 - 172, y0 + 5, x1 - 12, y0 + 26), r=4, fill=(*bc, 68), outline=(*bc, 240), width=1)
        draw.text((x1 - 164, y0 + 8), status_badge, font=fonts["tiny"], fill=(252, 254, 255, 255))

    w = x1 - x0 - 28
    h = y1 - y0 - 40
    cw = (w - 24) // 3
    ch = (h - 10) // 2
    bx = [x0 + 14, x0 + 14 + cw + 12, x0 + 14 + 2 * (cw + 12)]
    by = [y0 + 31, y0 + 31 + ch + 10]

    blocks = [
        (bx[0], by[0], cw, ch, "fe_bpu",   "BPU · 3级覆写",  "S1 uBTB→S2 TAGE" if bpu_expand else "TAGE-SC-L · FTQ"),
        (bx[0], by[1], cw, ch, "fe_ifu",   "L1 I$ · IFU",   "4KB VIPT · 64b"),
        (bx[1], by[0], cw, ch, "midend",   "2W Decode/Ren", "sRAT · 4-Chkpt"),
        (bx[1], by[1], cw, ch, "midend",   "32-ROB 提交",   "顺序 2-Wide 退休"),
        (bx[2], by[0], cw, ch, "backend",  "3×8 IQ · EX",   "64-PRF · CDB"),
        (bx[2], by[1], cw, ch, "memblock", "MemBlock D$",   "MSHR · Sv32 TLB"),
    ]
    for rx, ry, rw, rh, dom, t1, t2 in blocks:
        act = active_doms.get(dom, 0.25)
        is_hot = act > 0.62
        cr, cg, cb = DOM_COL[dom]
        if somber > 0.35 and is_hot:
            cr, cg, cb = lerp_rgb((cr, cg, cb), (255, 46, 99), somber)
        if is_hot:
            neon_rrect(draw, (rx, ry, rx + rw, ry + rh), r=6, fill=(cr, cg, cb, int(42 + 48 * act)), glow_rgb=(cr, cg, cb), intensity=min(1.0, act))
            draw.text((rx + 8, ry + 7), t1, font=fonts["small"], fill=(255, 255, 255, 255))
            draw.text((rx + 8, ry + 27), t2, font=fonts["tiny"], fill=(225, 245, 255, 248))
        else:
            rrect(draw, (rx, ry, rx + rw, ry + rh), r=6, fill=(cr, cg, cb, 24), outline=(cr, cg, cb, 120), width=1)
            draw.text((rx + 8, ry + 16), t1, font=fonts["small"], fill=(182, 202, 228, 220))

    # Inter-stage arrows + live animated glowing instruction packets sliding on posedge clk!
    edges = [
        ((bx[0] + cw // 2, by[0] + ch), (bx[0] + cw // 2, by[1]), "fe_bpu", (0, 240, 255)),
        ((bx[0] + cw, by[1] + ch // 2), (bx[1], by[0] + ch // 2), "fe_ifu", (56, 170, 255)),
        ((bx[1] + cw, by[0] + ch // 2), (bx[2], by[0] + ch // 2), "midend", (0, 255, 163)),
        ((bx[2] + cw // 2, by[0] + ch), (bx[2] + cw // 2, by[1]), "backend", (255, 184, 0)),
        ((bx[2], by[1] + ch // 2), (bx[1] + cw, by[1] + ch // 2), "memblock", (217, 70, 239)),
    ]
    for p0, p1, dkey, ecol in edges:
        hot_e = active_doms.get(dkey, 0.0) > 0.62
        ec = (255, 46, 99) if (somber > 0.35 and hot_e) else ecol
        draw.line([p0, p1], fill=(*ec, 210) if hot_e else (120, 152, 198, 165), width=2)
        if hot_e and pkt_phase >= 0.0:
            u = pkt_phase % 1.0
            px, py = lerp(p0[0], p1[0], u), lerp(p0[1], p1[1], u)
            draw.ellipse((px - 6, py - 6, px + 6, py + 6), fill=(*ec, 95))
            draw.ellipse((px - 3, py - 3, px + 3, py + 3), fill=(255, 255, 255, 255), outline=(*ec, 255), width=1)


def draw_act1_dropin(
    t: float,
    dom_grids: Dict[str, np.ndarray],
    logo_geom: dict,
    svgs: Dict[str, Image.Image],
    tl: ContinuousClockTimeline,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """10.0 - 24.0s: REAL Bright Unrouted 4-SVG Schematics -> 1:1 Cropped Block Laser Morph onto Plan C Silicon -> Smooth Decel!"""
    img = get_neon_canvas(0.0)
    draw = ImageDraw.Draw(img, "RGBA")

    draw.text((42, 24), "COREKERNEL-O2", font=fonts["h2"], fill=(252, 254, 255, 255))
    draw.text((42, 52), "SKY130A 130nm · 明色无布线架构图 → 真硅片版图 1:1 映射", font=fonts["cjk_12"], fill=(165, 232, 255, 245))

    _, _, cp_now, _, f_disp = tl.query(t)
    clk_pulse = draw_clk_scope_widget(draw, 370, 18, 1110, 74, t, tl, 0, f_disp, 0.0, fonts)

    sil_x0, sil_y0, sil_w, sil_h = 64, 96, 990, 898
    svg_x0, svg_y0, svg_w, svg_h = 64, 102, 990, 514
    p_drop = smoothstep((t - 13.8) / 3.2)

    if t < 11.4:
        hero_dom = "fe_bpu"
    elif t < 12.6:
        hero_dom = "midend"
    elif t < 13.8:
        hero_dom = "memblock"
    else:
        hero_dom = "all"

    if t < 17.0:
        dom_boost = {k: (1.0 if (hero_dom == k or hero_dom == "all") else 0.42) for k in DOM_COL}
        macro_gl = {"bpu": 0.85, "icache": 0.70, "dcache": 0.85, "logo": 0.95}
    else:
        ph = cp_now * 2.0 * math.pi
        dom_boost = {
            "fe_bpu":   0.45 + 0.60 * (0.5 + 0.5 * math.sin(ph)),
            "fe_ifu":   0.45 + 0.60 * (0.5 + 0.5 * math.sin(ph - 1.0)),
            "midend":   0.45 + 0.60 * (0.5 + 0.5 * math.sin(ph - 2.0)),
            "backend":  0.45 + 0.60 * (0.5 + 0.5 * math.sin(ph - 3.0)),
            "memblock": 0.45 + 0.60 * (0.5 + 0.5 * math.sin(ph - 4.0)),
            "clk_tree": 0.65,
        }
        macro_gl = {"bpu": dom_boost["fe_bpu"], "icache": dom_boost["fe_ifu"], "dcache": dom_boost["memblock"], "logo": 0.95}

    # --- Phase A (10.0..13.8s): Pure Bright 4-SVG Gallery (ZERO silicon behind!) ---
    # --- Phase B (13.8..17.0s): Clean handoff: Bright L1 fades out quickly (13.8..14.6s) BEFORE 5 tiles glide cleanly onto silicon (ZERO messy double-overlap!) ---
    sil_img = composite_2d_silicon(dom_grids, dom_boost, macro_gl, logo_geom, clk_pulse=clk_pulse).resize((sil_w, sil_h), Image.BILINEAR)
    l1_im = svgs["l1_full"]

    # Silicon emerges cleanly only AFTER the bright L1 sheet has cleared (t >= 14.5s)!
    sil_vis = smoothstep((t - 14.5) / 1.6)
    if sil_vis > 0.02:
        bg_crop = img.crop((sil_x0, sil_y0, sil_x0 + sil_w, sil_y0 + sil_h))
        img.paste(Image.blend(bg_crop, sil_img, sil_vis), (sil_x0, sil_y0))

    draw = ImageDraw.Draw(img, "RGBA")
    sch_alpha = 1.0 - smoothstep((t - 13.7) / 0.85)
    if sch_alpha > 0.02:
        sub_bg = img.crop((svg_x0, svg_y0, svg_x0 + svg_w, svg_y0 + svg_h))
        img.paste(Image.blend(sub_bg, l1_im, sch_alpha), (svg_x0, svg_y0))
        draw = ImageDraw.Draw(img, "RGBA")
        neon_rrect(draw, (svg_x0, svg_y0, svg_x0 + svg_w, svg_y0 + svg_h), r=8, fill=None, glow_rgb=(0, 240, 255), intensity=0.9 * sch_alpha)

        if t < 13.8:
            hero_boxes = {
                "fe_bpu":   (0.015, 0.135, 0.240, 0.545, (0, 210, 255), "① 三级覆写 BPU · 94.3%"),
                "midend":   (0.390, 0.135, 0.982, 0.545, (0, 215, 145), "② 2W 重命名 + 乱序后端 + 32-ROB"),
                "memblock": (0.240, 0.560, 0.982, 0.855, (192, 68, 240), "③ Sv32 虚拟内存 · TLB 2.79×"),
            }
            hx0, hy0, hx1, hy1, hcol, hlbl = hero_boxes[hero_dom]
            bx0, by0 = svg_x0 + int(hx0 * svg_w), svg_y0 + int(hy0 * svg_h)
            bx1, by1 = svg_x0 + int(hx1 * svg_w), svg_y0 + int(hy1 * svg_h)
            neon_rrect(draw, (bx0, by0, bx1, by1), r=8, fill=(*hcol, 32), glow_rgb=hcol, intensity=1.0 * sch_alpha)
            rrect(draw, (bx0 + 6, by0 - 26, bx0 + 286, by0 - 2), r=5, fill=(14, 24, 46, int(238 * sch_alpha)), outline=(*hcol, int(245 * sch_alpha)), width=1)
            draw.text((bx0 + 14, by0 - 22), hlbl, font=fonts["small"], fill=(255, 255, 255, int(255 * sch_alpha)))

        strip_y = svg_y0 + svg_h + 24
        cards = [
            ("l0_thumb",  "图 1 · Level 0 SoC 顶层架构", (0, 240, 255)),
            ("l2a_thumb", "图 3 · Level 2A BPU & L1 I$", (56, 170, 255)),
            ("l2b_thumb", "图 4 · Level 2B 乱序后端 & Sv32", (217, 70, 239)),
        ]
        for ci, (ck, clbl, ccol) in enumerate(cards):
            cx = svg_x0 + ci * 337
            thumb = svgs[ck]
            t_bg = img.crop((cx, strip_y, cx + 316, strip_y + 168))
            img.paste(Image.blend(t_bg, thumb, sch_alpha), (cx, strip_y))
            draw = ImageDraw.Draw(img, "RGBA")
            rrect(draw, (cx, strip_y, cx + 316, strip_y + 168), r=6, fill=None, outline=(*ccol, int(225 * sch_alpha)), width=2)
            rrect(draw, (cx, strip_y + 172, cx + 316, strip_y + 198), r=4, fill=(16, 28, 52, int(225 * sch_alpha)), outline=(*ccol, int(185 * sch_alpha)), width=1)
            draw.text((cx + 10, strip_y + 177), clbl, font=fonts["tiny"], fill=(242, 248, 255, int(255 * sch_alpha)))
        draw.text((svg_x0, strip_y + 216), "↑ 4 张明色无布线工程架构图（L0 / L1 / L2A / L2B）→ 即将 1:1 映射落位至真实 SKY130A 硅片版图",
                  font=fonts["body"], fill=(196, 224, 248, int(245 * sch_alpha)))

    # --- Clean 1:1 Flying Neon Functional Tiles -> Exact Plan C Silicon Coordinates (14.0..17.0s, ZERO background overlap!) ---
    if 13.95 < t < 17.05:
        p_fly = smoothstep((t - 14.0) / 2.6)
        card_al = smoothstep((t - 13.95) / 0.35) * (1.0 - smoothstep((t - 16.2) / 0.85))
        morph_specs = [
            ((0.02, 0.14, 0.24, 0.54), (sil_x0 + 16,  sil_y0 + 16,  sil_x0 + 395, sil_y0 + 510), "fe_bpu",   "BPU → NW"),
            ((0.24, 0.14, 0.39, 0.54), (sil_x0 + 16,  sil_y0 + 530, sil_x0 + 405, sil_y0 + 880), "fe_ifu",   "L1 I$ → SW"),
            ((0.39, 0.14, 0.54, 0.54), (sil_x0 + 408, sil_y0 + 260, sil_x0 + 620, sil_y0 + 745), "midend",   "Rename/ROB → 中核"),
            ((0.54, 0.14, 0.98, 0.54), (sil_x0 + 632, sil_y0 + 120, sil_x0 + 805, sil_y0 + 475), "backend",  "3×8 IQ/EX → NE"),
            ((0.24, 0.56, 0.98, 0.85), (sil_x0 + 580, sil_y0 + 495, sil_x0 + 972, sil_y0 + 880), "memblock", "Sv32/D$ → SE"),
        ]
        for (snx0, sny0, snx1, sny1), eb, dom, mlbl in morph_specs:
            cr, cg, cb = DOM_COL[dom]
            sx0, sy0 = svg_x0 + int(snx0 * svg_w), svg_y0 + int(sny0 * svg_h)
            sx1, sy1 = svg_x0 + int(snx1 * svg_w), svg_y0 + int(sny1 * svg_h)
            cx0, cy0 = int(lerp(sx0, eb[0], p_fly)), int(lerp(sy0, eb[1], p_fly))
            cx1, cy1 = int(lerp(sx1, eb[2], p_fly)), int(lerp(sy1, eb[3], p_fly))
            cw_c, ch_c = max(24, cx1 - cx0), max(24, cy1 - cy0)
            if 0.05 < p_fly < 0.88:
                draw.line([(cx0 + cw_c // 2, cy0 + ch_c // 2), ((eb[0] + eb[2]) // 2, (eb[1] + eb[3]) // 2)], fill=(cr, cg, cb, int(135 * card_al)), width=2)
            # Crisp glowing translucent glass landing frame (never obscures silicon!)
            neon_rrect(draw, (cx0, cy0, cx0 + cw_c, cy0 + ch_c), r=8, fill=(cr, cg, cb, int(38 * card_al)), glow_rgb=(cr, cg, cb), intensity=card_al)
            rrect(draw, (cx0 + 8, cy0 + 8, min(cx0 + cw_c - 8, cx0 + 174), cy0 + 34), r=4, fill=(12, 20, 38, int(225 * card_al)), outline=(cr, cg, cb, int(245 * card_al)), width=1)
            draw.text((cx0 + 14, cy0 + 12), mlbl, font=fonts["tiny"], fill=(255, 255, 255, int(255 * card_al)))

    px0, py0, px1, py1 = 1136, 24, 1880, 986
    neon_rrect(draw, (px0, py0, px1, py1), r=12, fill=(18, 30, 56, 212), glow_rgb=(0, 240, 255), intensity=0.80)
    if t < 11.4:
        tt, ss, ts_l = "① 明色工程图 · 三级覆写 BPU", "先看无布线清爽架构图：S1 uBTB → S2 TAGE → S3 ITTAGE（94.3%）", "100 ns"
        ipc_m, ipc_b = [0.0] * 24, [0] * 24
    elif t < 12.6:
        tt, ss, ts_l = "② 明色工程图 · 2W 乱序核心", "双发射重命名 + 3×8 IQ + 64-PRF + 32-ROB（峰值 1.986 IPC）", "100 ns"
        ipc_m, ipc_b = [0.0] * 24, [0] * 24
    elif t < 13.8:
        tt, ss, ts_l = "③ 明色工程图 · Sv32 访存域", "8I/16D-TLB + 一致性 PTW + 4KB WB D$（Linux 提速 2.79×）", "10 ms"
        ipc_m, ipc_b = [0.0] * 24, [0] * 24
    elif t < 17.0:
        tt, ss, ts_l = "明色原理图 → 真实硅片 1:1 映射", "五大抽象模块从 L1 工程图直接投射落位至 Plan C 245,925 真实单元", "100 ns"
        ipc_m = [0.4 + 0.8 * p_drop * (i / 24.0) for i in range(24)]
        ipc_b = [1 if i % 2 == 0 else 2 for i in range(24)]
    else:
        tt = "全核高速运行 → 连续减速潜入单拍"
        ss = "观察左上 CLK 方波平滑拉宽：由 156.9 MHz 丝滑降至 0.9 Hz 单拍追踪"
        ts_l = "10 µs" if t < 20.5 else "100 ns"
        ipc_m = [1.42 + 0.26 * math.sin(i * 0.45 + cp_now * 0.5) for i in range(24)]
        ipc_b = [2 if (i + int(cp_now)) % 3 != 0 else 1 for i in range(24)]

    draw.text((px0 + 22, py0 + 18), "SEG 1 · 明色原理图 → 真硅片映射", font=fonts["small"], fill=(0, 240, 255, 255))
    draw.text((px0 + 22, py0 + 44), tt, font=fonts["h1"], fill=(252, 254, 255, 255))
    for li, ln in enumerate(wrap_text_cjk(ss, fonts["small"], px1 - px0 - 44)[:2]):
        draw.text((px0 + 22, py0 + 84 + li * 21), ln, font=fonts["small"], fill=(214, 228, 246, 250))

    draw_synced_logic_mini(draw, px0 + 20, py0 + 132, px1 - 20, py0 + 340, dom_boost, bpu_expand=False, somber=0.0, status_badge="Plan C 1:1", fonts=fonts, pkt_phase=(cp_now if t >= 17.0 else -1.0))
    draw_dashboard_widget(
        draw, px0 + 20, py0 + 362, px1 - 20, py1 - 20,
        ipc_bars=ipc_b, ipc_mean=ipc_m, miss_flags=[0.0] * 24, flush_flags=[0.0] * 24,
        scroll_frac=(cp_now - math.floor(cp_now)) if t >= 17.0 else 0.0,
        time_scale_lbl=ts_l, clk_str=format_hz(f_disp), br_acc=94.3, cache_miss_str="I$ 98% · D$ 97%",
        somber=0.0, fonts=fonts,
    )
    draw_timeline_bar(draw, t, 0.0, fonts)
    return np.asarray(img, dtype=np.uint8)


def draw_timeline_bar(draw: ImageDraw.ImageDraw, t: float, somber: float, fonts: Dict[str, ImageFont.FreeTypeFont]) -> None:
    chapters = [
        (0.0,   "序幕·3D"),
        (10.0,  "1·掉落减速"),
        (24.0,  "2·单指令1Hz"),
        (44.0,  "3·全流水"),
        (49.0,  "①BPU"),
        (61.5,  "②WAW"),
        (74.0,  "③D$Miss"),
        (89.5,  "④冲刷"),
        (103.5, "⑤ROB"),
        (110.5, "4·Linux5.0"),
        (125.0, "尾声"),
    ]
    bx0, bx1, by = 42, 1878, 1018
    bw = bx1 - bx0
    draw.rectangle((bx0, by, bx1, by + 4), fill=(48, 66, 94, 245))
    px_p = bx0 + int(bw * min(1.0, t / DURATION_S))
    bar_col = lerp_rgb((0, 240, 255), (255, 46, 99), somber)
    draw.rectangle((bx0, by, px_p, by + 4), fill=(*bar_col, 255))
    draw.ellipse((px_p - 5, by - 3, px_p + 5, by + 7), fill=(255, 255, 255, 255))
    for ci, (tc, cl) in enumerate(chapters):
        cx = bx0 + int(bw * (tc / DURATION_S))
        nxt = chapters[ci + 1][0] if ci + 1 < len(chapters) else DURATION_S
        is_c = tc <= t < nxt
        draw.rectangle((cx, by - 3, cx + 2, by + 7), fill=(156, 178, 206, 235))
        draw.text((cx + 4, by + 12), cl, font=fonts["tiny"], fill=(252, 254, 255, 255) if is_c else (162, 182, 208, 230))


def _render_seg234_core(
    t: float,
    fi: int,
    bk_np: Dict[str, np.ndarray],
    bg_np: List[np.ndarray],
    centroids: Dict[str, Tuple[float, float, int]],
    dom_grids: Dict[str, np.ndarray],
    logo_geom: dict,
    svgs: Dict[str, Image.Image],
    trace: List[CycleRecord],
    tl: ContinuousClockTimeline,
    env: PrecomputedEnvelopes,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """Core renderer for Segment 2 (Mode A), Segment 3 (Mode B + 5 Spotlights), Segment 4 (Linux 5.0), and Epilogue."""
    phi, f_vis, cp_now, _, f_disp = tl.query(t)
    cyc = min(len(trace) - 1, max(0, int(phi)))
    cyc_prev = max(0, cyc - 1)
    phi_frac = phi - math.floor(phi)
    rec = trace[cyc]
    rec_prev = trace[cyc_prev]

    # Smooth sub-cycle pill dissolve (active in slow-mo & Mode A where f_vis < 7 Hz!)
    dissolve_t = smoothstep(min(1.0, phi_frac / 0.36)) if (f_vis < 7.0 and cyc > 0) else 1.0

    fi_c = min(BODY_FRAMES - 1, max(0, fi))
    somber = float(env.somber[fi_c])
    use_3d_alpha = float(env.use_3d[fi_c])
    dom_smooth = {k: float(env.dom[k][fi_c]) for k in DOM_COL}
    macro_smooth = {k: float(env.macro[k][fi_c]) for k in ("bpu", "icache", "dcache", "logo")}

    is_seg4 = t >= 110.5
    is_epilogue = t >= 125.0

    img = get_neon_canvas(somber)
    draw = ImageDraw.Draw(img, "RGBA")

    # Top-left header + Live CLK Oscilloscope
    draw.text((42, 22), "COREKERNEL-O2", font=fonts["h2"], fill=(252, 254, 255, 255))
    draw.text((42, 50), "SKY130A 130nm · 2-Wide OoO · 3250×2950 µm", font=fonts["mono_xs"], fill=(165, 232, 255, 240))
    clk_pulse = draw_clk_scope_widget(draw, 370, 18, 1110, 74, t, tl, cyc, f_disp, somber, fonts)

    # Determine active 3D wire buckets & callouts
    if is_seg4:
        use_3d_alpha = 1.0
        somber = 0.0
        logo_spot = 1.0 if is_epilogue else 0.85
        active_buckets = {
            "bpu_tage": (0.75, "toggle"), "icache_ifu": (0.75, "toggle"), "dec_rename": (0.75, "toggle"),
            "iq_alu0": (0.85, "gold"), "dcache_lsu": (0.85, "violet"), "rob_commit": (0.85, "gold"), "clk_tree": (0.55, "toggle"),
        }
        if is_epilogue:
            callouts = [("iq_alu0", "GEMINI · NEON", (0, 240, 255))]
        elif t < 115.5:
            callouts = []
        elif t < 120.5:
            callouts = [("dcache_lsu", "Sv32 TLB: 2.79x!", (217, 70, 239))]
        else:
            callouts = [("rob_commit", "ecall → MMIO UART", (255, 212, 48))]
    else:
        logo_spot = 0.72
        active_buckets = rec.bucket_act
        callouts = rec.callouts

    # Left 60% Stage: Smooth optical cross-dissolve between 2D Silicon (use_3d_alpha=0) and 3D 5-Metal Stack (use_3d_alpha=1)!
    def _render_left_2d(base_img: Image.Image) -> Image.Image:
        out = base_img.copy()
        sil_img = composite_2d_silicon(dom_grids, dom_smooth, macro_smooth, logo_geom, clk_pulse=clk_pulse, somber=somber)
        out.paste(sil_img.resize((990, 898), Image.BILINEAR), (64, 92))
        d2 = ImageDraw.Draw(out, "RGBA")
        dom_lbls = [
            ("fe_bpu",   106, 134, "NW · TAGE-SC-L + FTQ"),
            ("fe_ifu",   106, 892, "SW · 4KB L1 I$ + IFU"),
            ("midend",   442, 520, "CENTER · Rename + 32-ROB"),
            ("backend",  662, 224, "NE · 3×8 IQ + EX0/1"),
            ("memblock", 662, 892, "SE · 4KB L1 D$ + Sv32"),
        ]
        for dk, lx, ly, ltxt in dom_lbls:
            val = dom_smooth.get(dk, 0.0)
            if val > 0.65:
                al = smoothstep((val - 0.65) / 0.25)
                cr, cg, cb = DOM_COL[dk]
                rrect(d2, (lx, ly, lx + 218, ly + 28), r=5, fill=(10, 16, 32, int(225 * al)), outline=(cr, cg, cb, int(235 * al)), width=1)
                d2.text((lx + 10, ly + 6), ltxt, font=fonts["mono_sm"], fill=(248, 250, 252, int(255 * al)))
        return out

    def _render_left_3d(base_img: Image.Image) -> Image.Image:
        out = base_img.copy()
        cam = IsoCamera(az_deg=-38.0 + 3.0 * math.sin(t * 0.14), el_deg=26.5, scale=0.242, cx=580.0, cy=660.0)
        z_layers = [26.0 + i * 68.0 for i in range(5)]
        out = draw_3d_metal_stack(
            out, cam, z_layers, bg_np, bk_np,
            active_buckets=active_buckets, macro_glow=macro_smooth,
            logo_geom=logo_geom, logo_spot=logo_spot, clk_phase=cp_now, fonts=fonts, somber=somber,
        )
        d3 = ImageDraw.Draw(out, "RGBA")
        for ci, (cbk, clbl, (cr, cg, cb)) in enumerate(callouts):
            if cbk == "iq_alu0" and "GEMINI" in clbl:
                px, py = cam.proj_pt(2796.0, 2414.0, z_layers[4])
            elif cbk in centroids:
                cx_u, cy_u, clyr = centroids[cbk]
                px, py = cam.proj_pt(cx_u, cy_u, z_layers[clyr])
            else:
                continue
            dx = -148 if (ci % 2 == 0) else 105
            dy = -68 - 26 * ci
            tx, ty = max(60, min(970, px + dx)), max(110, min(880, py + dy))
            d3.ellipse((px - 7, py - 7, px + 7, py + 7), outline=(cr, cg, cb, 240), width=2)
            d3.ellipse((px - 3, py - 3, px + 3, py + 3), fill=(255, 255, 255, 255))
            d3.line([(px, py), (tx, ty + 14), (tx + (155 if dx > 0 else -12), ty + 14)], fill=(226, 232, 240, 220), width=1)
            bx0 = tx if dx > 0 else tx - 186
            rrect(d3, (bx0, ty - 14, bx0 + 192, ty + 14), r=4, fill=(13, 21, 38, 240), outline=(cr, cg, cb, 240), width=1)
            d3.text((bx0 + 8, ty - 8), clbl, font=pick_font(clbl, "mono", fonts), fill=(252, 254, 255, 255))
        return out

    if use_3d_alpha <= 0.02:
        img = _render_left_2d(img)
    elif use_3d_alpha >= 0.98:
        img = _render_left_3d(img)
    else:
        im2 = _render_left_2d(img)
        im3 = _render_left_3d(img)
        img = Image.blend(im2, im3, use_3d_alpha)

    # Smooth ZERO-OVERLAP full-stage optical cross-dissolve into Bright L2A (BPU + L1 I$ Fetch) & L2B (Rename WAW)!
    if 48.6 <= t <= 56.9:
        al_l2a = smoothstep((t - 48.6) / 0.7) * (1.0 - smoothstep((t - 56.2) / 0.7))
        img = draw_l2a_bpu_fetch_stage(img, svgs, max(0.0, phi - 116.0), al_l2a, fonts)
    elif 61.1 <= t <= 69.4:
        al_l2b = smoothstep((t - 61.1) / 0.7) * (1.0 - smoothstep((t - 68.7) / 0.7))
        img = draw_l2b_rename_stage(img, svgs, max(0.0, phi - 306.0), al_l2b, fonts)

    draw = ImageDraw.Draw(img, "RGBA")

    # Right 40% Panel (x: 1136..1880, y: 24..986)
    px0, py0, px1, py1 = 1136, 24, 1880, 986
    p_glow = (255, 212, 48) if is_epilogue else lerp_rgb((0, 240, 255), (255, 46, 99), somber)
    p_fill = (int(lerp(18, 32, somber)), int(lerp(30, 14, somber)), int(lerp(56, 28, somber)), 214)
    neon_rrect(draw, (px0, py0, px1, py1), r=12, fill=p_fill, glow_rgb=p_glow, intensity=0.88)

    # Header titles per section
    if is_epilogue:
        tag_s, title_s = "COREKERNEL-O2 · v1.2 SKY130A ROUTE B", "全芯片 3D 物理签核与徽标定格"
        sub_s = "从单拍追踪、千拍全流水到 0.95 秒开机 Linux 5.0 —— 真实可绕通 130 nm 乱序核"
    elif is_seg4:
        if t < 115.5:
            tag_s, title_s = "SEG 4 · 指数拉升：10 µs 微秒窗（~1,600 拍）", "指数加速 · 千拍流水融为五层霓虹河"
            sub_s = "频率由 14 Hz 连续拉升至 156.9 MHz，微秒尺度看 TAGE 收敛与 L1 缺失平滑吸收"
        elif t < 120.5:
            tag_s, title_s = "SEG 4 · 尺度拉远：10 ms 毫秒窗（Linux 5.0 内核）", "软硬件交汇：Sv32 虚拟内存 · TLB 2.79× 提速"
            sub_s = "300 万条真实内核指令实测：无 TLB 仅 0.24 IPC → 开启 8/16-TLB 瞬间跃升至 0.66！"
        else:
            tag_s, title_s = "SEG 4 · 尺度拉远：1.0 s 秒级窗（0.95s 实机开机）", "0.95 秒真硅片开机：BusyBox / # ecall → UART"
            sub_s = "1.488 亿拍 ÷ 156.9 MHz = 0.95 s！系统调用穿透内核至 MMIO 串口吐出完整 Shell"
    else:
        tag_s, title_s, sub_s = rec.tag, rec.title, rec.subtitle

    tag_col = lerp_rgb((0, 240, 255), (255, 180, 196), somber)
    draw.text((px0 + 22, py0 + 16), tag_s, font=fonts["small"], fill=(*tag_col, 255))
    draw.text((px0 + 22, py0 + 40), title_s, font=fonts["h1"], fill=(252, 254, 255, 255))
    for li, ln in enumerate(wrap_text_cjk(sub_s, fonts["small"], px1 - px0 - 44)[:2]):
        draw.text((px0 + 22, py0 + 78 + li * 20), ln, font=fonts["small"], fill=(212, 224, 242, 248))

    if is_epilogue:
        draw.line([(px0 + 22, py0 + 132), (px1 - 22, py0 + 132)], fill=(66, 94, 136, 220), width=1)
        rows = [
            ("工艺与面积", "SKY130A 130nm · 12T HS · 3250×2950 µm (9.59 mm²)"),
            ("硬件规模",   "245,925 StdCells · 8× OpenRAM 硬宏 · 246,478 绕线"),
            ("Post-Synth", "TT 188.5 MHz · SS 107.1 MHz · FF 288.6 MHz"),
            ("Post-CTS",   "TT 160.1 MHz · SS 93.4 MHz · FF 240.3 MHz (Hold MET)"),
            ("Post-GRT",   "TT 156.9 MHz · SS 92.1 MHz · FF 234.8 MHz (5 溢出)"),
            ("微架构实测", "TAGE-SC-L 94.3% · Sv32 TLB 2.79× · Peak 1.986 IPC"),
            ("操作系统",   "OpenSBI + Linux 5.0 + BusyBox (0.95s 实机开机 · 0 错)"),
        ]
        for i, (rk, rv) in enumerate(rows):
            ry = py0 + 154 + i * 75
            rrect(draw, (px0 + 22, ry, px1 - 22, ry + 62), r=7, fill=(17, 27, 48, 242), outline=(64, 92, 134, 210), width=1)
            draw.text((px0 + 36, ry + 8), rk, font=fonts["tiny"], fill=(186, 202, 224, 245))
            draw.text((px0 + 36, ry + 28), rv, font=fonts["body"], fill=(255, 224, 72, 255) if i in (4, 6) else (248, 250, 252, 255))
        neon_rrect(draw, (px0 + 22, py1 - 110, px1 - 22, py1 - 22), r=8, fill=(16, 28, 52, 240), glow_rgb=(0, 240, 255), intensity=0.95)
        draw.text((px0 + 40, py1 - 92), "GEMINI × COREKERNEL-O2", font=fonts["h2"], fill=(0, 240, 255, 255))
        draw.text((px0 + 40, py1 - 54), "130 nm 自主乱序微架构全流程探索 · 硅片右上角嵌刻四芒星霓虹徽记", font=fonts["small"], fill=(236, 242, 250, 250))
    else:
        # Top synced mini logic diagram (y: 122..300) with live CLK-driven instruction tokens!
        draw_synced_logic_mini(
            draw, px0 + 20, py0 + 122, px1 - 20, py0 + 300,
            active_doms=dom_smooth,
            bpu_expand=(not is_seg4 and rec.event == EVENT_BPU_LAUNCH),
            somber=somber,
            status_badge=("Linux 5.0 实机" if is_seg4 else rec.badge),
            fonts=fonts,
            pkt_phase=cp_now if is_seg4 else phi_frac,
        )

        if is_seg4:
            if t < 115.5:
                rrect(draw, (px0 + 20, py0 + 314, px1 - 20, py0 + 492), r=8, fill=(17, 27, 48, 242), outline=(66, 94, 136, 220), width=1)
                draw.text((px0 + 36, py0 + 330), "多尺度时间视角（纳秒 → 微秒 → 毫秒 → 秒）", font=fonts["h3"], fill=(255, 224, 72, 255))
                draw.text((px0 + 36, py0 + 366), "• 100 ns 纳秒窗：单拍指令追踪 & 5 大乱序事件慢放", font=fonts["body"], fill=(226, 234, 245, 250))
                draw.text((px0 + 36, py0 + 398), "• 10 µs 微秒窗：TAGE 94.3% 收敛与偶发缓存波动", font=fonts["body"], fill=(226, 234, 245, 250))
                draw.text((px0 + 36, py0 + 430), "• 10 ms / 1.0 s 窗：Sv32 TLB 2.79× 与 0.95s 开机 Linux", font=fonts["body"], fill=(226, 234, 245, 250))
                dash_y0 = py0 + 506
                ts_l = "10 µs"
                ipc_b = [2, 2, 1, 2, 1, 0, 1, 2, 2, 2, 1, 2, 2, 1, 2, 2, 2, 1, 2, 2, 1, 2, 2, 2]
                ipc_m = [1.45, 1.52, 1.48, 1.55, 1.42, 1.18, 1.25, 1.42, 1.56, 1.64, 1.58, 1.68, 1.72, 1.65, 1.70, 1.78, 1.82, 1.76, 1.80, 1.84, 1.78, 1.85, 1.88, 1.92]
                mf_l, ff_l, c_str, br_a = [0.0] * 24, [0.0] * 24, "I$ 98% · D$ 96%", 94.3
            elif t < 120.5:
                rrect(draw, (px0 + 20, py0 + 314, px1 - 20, py0 + 604), r=8, fill=(12, 20, 36, 248), outline=(0, 240, 255, 230), width=1)
                draw.text((px0 + 36, py0 + 328), "UART16550 · 真实 Linux 5.0 串口控制台输出", font=fonts["small"], fill=(0, 240, 255, 250))
                draw.line([(px0 + 34, py0 + 354), (px1 - 34, py0 + 354)], fill=(52, 74, 108, 220), width=1)
                for li, ltxt in enumerate([
                    "OpenSBI v0.5 (RISC-V RV32IMAC)",
                    "[  0.000] Linux version 5.0.0 (gcc 9.2)",
                    "[  0.012] Sv32 MMU enabled · 8/16-TLB",
                    "[  0.045] 8M Lockstep RVFI Diff: 0 err",
                ]):
                    lcol = (0, 255, 163, 255) if "0 err" in ltxt else (240, 246, 255, 255)
                    draw.text((px0 + 36, py0 + 374 + li * 48), ltxt, font=fonts["mono_lg"], fill=lcol)
                dash_y0 = py0 + 618
                ts_l = "10 ms"
                ipc_b = [0, 1, 0, 0, 1, 0, 0, 1, 1, 1, 1, 2, 1, 1, 2, 1, 1, 2, 1, 1, 2, 1, 1, 1]
                ipc_m = [0.24, 0.24, 0.23, 0.24, 0.25, 0.24, 0.24, 0.42, 0.56, 0.64, 0.65, 0.66, 0.66, 0.67, 0.66, 0.66, 0.65, 0.66, 0.67, 0.66, 0.66, 0.66, 0.65, 0.66]
                mf_l, ff_l, c_str, br_a = [0.0] * 24, [0.0] * 24, "PTW 95.6% → 0.002%", 94.1
            else:
                rrect(draw, (px0 + 20, py0 + 314, px1 - 20, py0 + 604), r=8, fill=(12, 20, 36, 248), outline=(255, 212, 48, 230), width=1)
                draw.text((px0 + 36, py0 + 328), "UART16550 · BusyBox 完整交互 Shell", font=fonts["small"], fill=(255, 224, 72, 250))
                draw.line([(px0 + 34, py0 + 354), (px1 - 34, py0 + 354)], fill=(52, 74, 108, 220), width=1)
                for li, ltxt in enumerate([
                    "Unpacking initramfs... OK",
                    "/ # uname -a",
                    "Linux busybear 5.0.0 riscv32 GNU/Linux",
                    "/ # _   [55.9M insns · 0.95 s 实机]",
                ]):
                    lcol = (0, 255, 163, 255) if "busybear" in ltxt else (240, 246, 255, 255)
                    draw.text((px0 + 36, py0 + 374 + li * 48), ltxt, font=pick_font(ltxt, "mono_lg", fonts), fill=lcol)
                dash_y0 = py0 + 618
                ts_l = "1.0 s"
                ipc_b = [1, 1, 1, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 1, 2, 1, 1, 2, 1, 2, 1, 2, 1, 2]
                ipc_m = [0.66, 0.64, 0.60, 0.55, 0.48, 0.42, 0.39, 0.38, 0.38, 0.37, 0.38, 0.42, 0.48, 0.54, 0.60, 0.65, 0.68, 0.72, 0.74, 0.78, 0.80, 0.82, 0.85, 0.88]
                mf_l, ff_l, c_str, br_a = [0.0] * 24, [0.0] * 24, "initramfs → Shell ✓", 94.3

            draw_dashboard_widget(
                draw, px0 + 20, dash_y0, px1 - 20, py1 - 18,
                ipc_bars=ipc_b, ipc_mean=ipc_m, miss_flags=mf_l, flush_flags=ff_l,
                scroll_frac=(cp_now - math.floor(cp_now)), time_scale_lbl=ts_l,
                clk_str=format_hz(f_disp), br_acc=br_a, cache_miss_str=c_str,
                somber=0.0, fonts=fonts,
            )
        else:
            # --- 6-Stage Live Pipeline Occupancy Strip (Visually contrasts Mode A vs Mode B!) ---
            sy0 = py0 + 308
            is_mode_a = rec.mode == "single_track"
            m_col = (0, 240, 255) if is_mode_a else ((255, 46, 99) if somber > 0.35 else (255, 184, 0))
            m_txt = "模式 A · 单拍指令追踪" if is_mode_a else "模式 B · 全流水并发推进"
            rrect(draw, (px0 + 20, sy0, px0 + 186, sy0 + 22), r=4, fill=(*m_col, 55), outline=(*m_col, 230), width=1)
            draw.text((px0 + 28, sy0 + 4), m_txt, font=fonts["tiny"], fill=(252, 254, 255, 255))
            draw.text((px0 + 198, sy0 + 4), "6 级流水实时占位（随 ↑CLK 消融切换）", font=fonts["tiny"], fill=(176, 198, 224, 235))

            py_s = sy0 + 26
            sw = (px1 - px0 - 40 - 5 * 8) // 6
            for si in range(6):
                st_nm, tok_c, col_c = rec.pipe_stages[si]
                _, tok_p, col_p = rec_prev.pipe_stages[si]
                changed = (tok_c != tok_p)
                col_eff = lerp_rgb(col_p, col_c, dissolve_t) if changed else col_c
                tok_show = tok_p if (changed and dissolve_t < 0.45) else tok_c
                txt_al = int(255 * (1.0 - dissolve_t / 0.45)) if (changed and dissolve_t < 0.45) else (int(255 * (dissolve_t - 0.45) / 0.55) if changed else 255)
                sx = px0 + 20 + si * (sw + 8)
                busy = tok_show != "—"
                rrect(draw, (sx, py_s, sx + sw, py_s + 40), r=5,
                      fill=(*col_eff, 68 if busy else 22), outline=(*col_eff, 235 if busy else 100), width=2 if (changed and dissolve_t < 0.6) else 1)
                draw.text((sx + 6, py_s + 4), st_nm, font=pick_font(st_nm, "mono_xs", fonts), fill=(196, 214, 236, 235))
                draw.text((sx + 6, py_s + 20), tok_show, font=pick_font(tok_show, "mono_xs", fonts), fill=(252, 254, 255, max(40, txt_al)) if busy else (110, 130, 158, 190))

            # --- 6-Instruction Window with Smooth Sub-Cycle Cross-Dissolve ---
            cy = py_s + 48
            for idx in range(6):
                iid, asm, preg, slbl_c, scol_c = rec.insn_window[idx]
                _, _, _, slbl_p, scol_p = rec_prev.insn_window[idx]
                changed = (slbl_c != slbl_p)
                scol_eff = lerp_rgb(scol_p, scol_c, dissolve_t) if changed else scol_c
                slbl_show = slbl_p if (changed and dissolve_t < 0.45) else slbl_c
                txt_al = int(255 * (1.0 - dissolve_t / 0.45)) if (changed and dissolve_t < 0.45) else (int(255 * (dissolve_t - 0.45) / 0.55) if changed else 255)
                ry = cy + idx * 38
                hot = slbl_show not in ("IDLE", "WAIT", "RETIRED")
                rrect(draw, (px0 + 20, ry, px1 - 20, ry + 33), r=5,
                      fill=(26, 40, 66, 240) if hot else (18, 28, 48, 210),
                      outline=(*scol_eff, 215 if hot else 140), width=1)
                draw.text((px0 + 28, ry + 9), f"{iid}  {asm:<15s} {preg:<6s}", font=fonts["mono"], fill=(248, 250, 255, 255) if hot else (150, 170, 196, 230))
                bw = 148
                rrect(draw, (px1 - 26 - bw, ry + 4, px1 - 26, ry + 29), r=4, fill=(*scol_eff, 82), outline=(*scol_eff, 245), width=1)
                draw.text((px1 - 18 - bw, ry + 7), slbl_show, font=fonts["small"], fill=(252, 254, 255, max(50, txt_al)))

            # --- Compact 32-ROB Strip with Smooth Dissolve ---
            ry_rob = cy + 6 * 38 + 6
            draw.text((px0 + 22, ry_rob + 4), "32-ROB 队头:", font=fonts["tiny"], fill=(255, 224, 72, 250))
            for i in range(6):
                rl_c, rc_c = rec.rob_slots[i]
                rl_p, rc_p = rec_prev.rob_slots[i]
                chg = (rl_c != rl_p)
                rc_eff = lerp_rgb(rc_p, rc_c, dissolve_t) if chg else rc_c
                rl_show = rl_p if (chg and dissolve_t < 0.45) else rl_c
                rx = px0 + 108 + i * 102
                rrect(draw, (rx, ry_rob, rx + 94, ry_rob + 27), r=4, fill=(*rc_eff, 72), outline=(*rc_eff, 230), width=1)
                draw.text((rx + 7, ry_rob + 6), f"[{i}] {rl_show}", font=pick_font(rl_show, "mono_sm", fonts), fill=(252, 254, 255, 255))

            # --- Continuously Scrolling Real-Trace Telemetry Dashboard ---
            dash_y0 = ry_rob + 34
            win_n = 24
            i0 = max(0, cyc - win_n + 1)
            sl = trace[i0:cyc + 1]
            pad_n = win_n - len(sl)
            ipc_b = [0] * pad_n + [r.retire_cnt for r in sl]
            ipc_m = [0.0] * pad_n + [r.ipc_rolling for r in sl]
            mf_l = [0.0] * pad_n + [r.l1_miss_pulse for r in sl]
            ff_l = [0.0] * pad_n + [r.flush_pulse for r in sl]
            ts_l = "100 ns" if f_vis < 8.0 else "10 µs"

            draw_dashboard_widget(
                draw, px0 + 20, dash_y0, px1 - 20, py1 - 16,
                ipc_bars=ipc_b, ipc_mean=ipc_m, miss_flags=mf_l, flush_flags=ff_l,
                scroll_frac=phi_frac, time_scale_lbl=ts_l, clk_str=format_hz(f_disp),
                br_acc=rec.bpu_acc, cache_miss_str=rec.cache_str, somber=somber, fonts=fonts,
            )

    draw_timeline_bar(draw, t, somber, fonts)
    return np.asarray(img, dtype=np.uint8)


def draw_main_frame(
    t: float,
    fi: int,
    bk_np: Dict[str, np.ndarray],
    bg_np: List[np.ndarray],
    centroids: Dict[str, Tuple[float, float, int]],
    dom_grids: Dict[str, np.ndarray],
    patch_np: List[np.ndarray],
    patch_cells: List[Tuple[float, float, float, float, str]],
    logo_geom: dict,
    svgs: Dict[str, Image.Image],
    trace: List[CycleRecord],
    tl: ContinuousClockTimeline,
    env: PrecomputedEnvelopes,
    fonts: Dict[str, ImageFont.FreeTypeFont],
) -> np.ndarray:
    """Master frame renderer: 0-7s Gemini Neon Four-Pointed Star Intro + 7-139s 4-Segment Showcase (zero hard cuts!)."""
    if t < INTRO_S:
        return draw_gemini_intro(t, bg_np, bk_np, patch_np, patch_cells, logo_geom, fonts)

    tb = t - INTRO_S
    fib = max(0, fi - INTRO_FRAMES)

    if tb <= 9.5:
        return draw_prologue_split(tb, bg_np, bk_np, patch_np, patch_cells, logo_geom, fonts)
    if tb < 10.5:
        a = smoothstep((tb - 9.5) / 1.0)
        f0 = draw_prologue_split(tb, bg_np, bk_np, patch_np, patch_cells, logo_geom, fonts).astype(np.float32)
        f1 = draw_act1_dropin(tb, dom_grids, logo_geom, svgs, tl, fonts).astype(np.float32)
        return np.clip(f0 * (1.0 - a) + f1 * a, 0, 255).astype(np.uint8)

    if tb <= 23.5:
        return draw_act1_dropin(tb, dom_grids, logo_geom, svgs, tl, fonts)
    if tb < 24.5:
        a = smoothstep((tb - 23.5) / 1.0)
        f0 = draw_act1_dropin(tb, dom_grids, logo_geom, svgs, tl, fonts).astype(np.float32)
        f1 = _render_seg234_core(tb, fib, bk_np, bg_np, centroids, dom_grids, logo_geom, svgs, trace, tl, env, fonts).astype(np.float32)
        return np.clip(f0 * (1.0 - a) + f1 * a, 0, 255).astype(np.uint8)

    if 110.05 < tb < 110.95:
        a = smoothstep((tb - 110.05) / 0.90)
        f0 = _render_seg234_core(110.0, fib, bk_np, bg_np, centroids, dom_grids, logo_geom, svgs, trace, tl, env, fonts).astype(np.float32)
        f1 = _render_seg234_core(111.0, fib, bk_np, bg_np, centroids, dom_grids, logo_geom, svgs, trace, tl, env, fonts).astype(np.float32)
        return np.clip(f0 * (1.0 - a) + f1 * a, 0, 255).astype(np.uint8)
    if 124.55 < tb < 125.45:
        a = smoothstep((tb - 124.55) / 0.90)
        f0 = _render_seg234_core(124.5, fib, bk_np, bg_np, centroids, dom_grids, logo_geom, svgs, trace, tl, env, fonts).astype(np.float32)
        f1 = _render_seg234_core(125.5, fib, bk_np, bg_np, centroids, dom_grids, logo_geom, svgs, trace, tl, env, fonts).astype(np.float32)
        return np.clip(f0 * (1.0 - a) + f1 * a, 0, 255).astype(np.uint8)

    return _render_seg234_core(tb, fib, bk_np, bg_np, centroids, dom_grids, logo_geom, svgs, trace, tl, env, fonts)


_G_DATA: dict = {}
_G_FONTS: Dict[str, ImageFont.FreeTypeFont] = {}


def _init_worker() -> None:
    global _G_FONTS
    _G_FONTS = load_fonts()
    get_neon_canvas(0.0)


def _render_frame_worker(fi: int) -> Tuple[int, bytes]:
    t = fi / float(FPS)
    rgb = draw_main_frame(
        t, fi,
        _G_DATA["bk_np"], _G_DATA["bg_np"], _G_DATA["centroids"],
        _G_DATA["dom_grids"], _G_DATA["patch_np"], _G_DATA["patch_cells"],
        _G_DATA["logo_geom"], _G_DATA["svgs"], _G_DATA["trace"], _G_DATA["tl"], _G_DATA["env"],
        _G_FONTS,
    )
    return fi, rgb.tobytes()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--preview-only", action="store_true", help="Render 12-keyframe 4x3 QA contact sheet (~11s).")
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
    dom_grids, patch_cells = prerender_2d_silicon_layers(def_path)
    svgs = prerender_bright_svgs()
    trace = build_1000_cycle_trace()
    tl = ContinuousClockTimeline(duration_s=DURATION_S)
    env = PrecomputedEnvelopes(trace, tl)

    # 12 keyframe timestamps including Gemini Intro (3.0s) & NE Projection Arc (5.6s) + all 4 segments & 5 spotlights!
    key_times = [3.0, 5.6, 12.0, 19.0, 22.2, 37.0, 62.2, 73.8, 86.2, 101.5, 125.0, 136.0]
    if args.preview_only:
        grid = Image.new("RGB", (640 * 4, 360 * 3), (14, 24, 48))
        for idx, ts in enumerate(key_times):
            fi = int(round(ts * FPS))
            rgb = draw_main_frame(ts, fi, bk_np, bg_np, centroids, dom_grids, patch_np, patch_cells, logo_geom, svgs, trace, tl, env, fonts)
            thumb = Image.fromarray(rgb).resize((640, 360), Image.LANCZOS)
            grid.paste(thumb, ((idx % 4) * 640, (idx // 4) * 360))
        grid.save(out_grid)
        print(f"[PREVIEW] Saved 4x3 (12-keyframe) QA sheet: {out_grid}", flush=True)
        return 0

    ffmpeg_bin = resolve_ffmpeg()
    n_workers = max(1, min(args.workers, os.cpu_count() or 1))
    print(f"[VIDEO] Encoding {TOTAL_FRAMES} frames ({VIDEO_DURATION_S:.1f}s @ {FPS}fps, {n_workers} workers) via {ffmpeg_bin}", flush=True)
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

    snap_map = {int(round(ts * FPS)): idx for idx, ts in enumerate(key_times)}
    grid = Image.new("RGB", (640 * 4, 360 * 3), (14, 24, 48))
    t0 = time.time()

    _G_DATA.clear()
    _G_DATA.update({
        "bk_np": bk_np, "bg_np": bg_np, "centroids": centroids,
        "dom_grids": dom_grids, "patch_np": patch_np, "patch_cells": patch_cells,
        "logo_geom": logo_geom, "svgs": svgs, "trace": trace, "tl": tl, "env": env,
    })

    if n_workers > 1:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=n_workers, initializer=_init_worker) as pool:
            for fi, raw_bytes in pool.imap(_render_frame_worker, range(TOTAL_FRAMES), chunksize=8):
                proc.stdin.write(raw_bytes)
                if fi in snap_map:
                    idx = snap_map[fi]
                    im = Image.frombytes("RGB", (WIDTH, HEIGHT), raw_bytes)
                    grid.paste(im.resize((640, 360), Image.LANCZOS), ((idx % 4) * 640, (idx // 4) * 360))
                if (fi + 1) % 360 == 0 or fi == TOTAL_FRAMES - 1:
                    dt = time.time() - t0
                    print(f"  [FRAME {fi+1:4d}/{TOTAL_FRAMES}] {100*(fi+1)/TOTAL_FRAMES:5.1f}% | {dt:5.1f}s ({(fi+1)/max(dt,0.1):.1f} fps)", flush=True)
    else:
        for fi in range(TOTAL_FRAMES):
            t = fi / float(FPS)
            rgb = draw_main_frame(t, fi, bk_np, bg_np, centroids, dom_grids, patch_np, patch_cells, logo_geom, svgs, trace, tl, env, fonts)
            proc.stdin.write(rgb.tobytes())
            if fi in snap_map:
                idx = snap_map[fi]
                grid.paste(Image.fromarray(rgb).resize((640, 360), Image.LANCZOS), ((idx % 4) * 640, (idx // 4) * 360))
            if (fi + 1) % 360 == 0 or fi == TOTAL_FRAMES - 1:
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
