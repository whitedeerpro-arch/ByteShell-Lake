#!/usr/bin/env python3
"""Cinematic minimalist soundtrack synthesizer for CoreKernel-O2's 139.00s v2 showcase.

Synthesizes a 44.1 kHz, 16-bit PCM stereo WAV track (exact 139.000 s = 6,129,900 frames:
7.000 s Gemini Neon Four-Pointed Star Intro + 132.000 s continuous-clock showcase shifted +7.0 s)
using pure Python + NumPy + standard library `wave` (zero external DAW/synth dependencies):
  - Physical-feeling felt piano (inharmonic partials, 8.5-18 ms wool-felt hammer attack,
    two-stage string decay, stereo trichord micro-detuning, subtle keybed thump)
  - Warm analog pad ensemble (smoothly crossfaded chorus-detuned harmonic voices)
  - Subtle crystalline clock pulse driven by continuous C1 phase curves, harmonic shimmers,
    and sculpted luminous sub-bass blooms
  - 8-channel Walsh-Hadamard Feedback Delay Network (FDN) studio hall reverb via exact FFT
  - DC-offset removal, stereo-linked soft-knee limiting near -1.50 dBFS, and smooth fades

Aligned 1:1 to `docs/video/corekernel_o2_storyboard.md` (+7.000 s Gemini intro prepended).
"""
from __future__ import annotations

import argparse
import math
import sys
import wave
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_OUT = ROOT / "results" / "videos" / "corekernel_o2_score.wav"

SR = 44100
INTRO_S = 7.0
MAIN_DURATION_S = 132.0
DURATION_S = INTRO_S + MAIN_DURATION_S  # Exact 139.000 s
N_SAMPLES = int(round(SR * DURATION_S))  # Exact 6,129,900 frames
CHANNELS = 2
SAMPLE_WIDTH = 2  # 16-bit PCM

# Deterministic RNG for organic felt-hammer micro-texture & gentle humanization
RNG = np.random.default_rng(20260203)


# ---------------------------------------------------------------------------
# Musical Pitch & Continuous-Clock Rhythm Helpers
# ---------------------------------------------------------------------------

_NOTE_OFFSETS: Dict[str, int] = {
    "C": 0, "C#": 1, "Db": 1, "D": 2, "D#": 3, "Eb": 3,
    "E": 4, "F": 5, "F#": 6, "Gb": 6, "G": 7, "G#": 8,
    "Ab": 8, "A": 9, "A#": 10, "Bb": 10, "B": 11,
}


def note_to_midi(name: str) -> int:
    """Convert scientific pitch notation (e.g., 'E2', 'F#5', 'Bb3') to MIDI number."""
    name = name.strip()
    if len(name) >= 2 and name[1] in ("#", "b"):
        pitch, octave = name[:2], int(name[2:])
    else:
        pitch, octave = name[:1], int(name[1:])
    return 12 * (octave + 1) + _NOTE_OFFSETS[pitch]


def midi_to_hz(midi: float) -> float:
    """Equal-temperament A4=440 Hz with subtle acoustic piano stretch tuning."""
    stretch_cents = 0.015 * ((midi - 69.0) ** 2) * (1.0 if midi >= 69.0 else -0.6)
    return 440.0 * (2.0 ** ((midi - 69.0 + stretch_cents / 100.0) / 12.0))


def equal_power_pan(pan: float) -> Tuple[float, float]:
    """Map pan in [-1, 1] to equal-power stereo (L, R) gains."""
    p = max(-1.0, min(1.0, pan))
    ang = (p + 1.0) * 0.25 * math.pi
    return math.cos(ang), math.sin(ang)


def exp_glide_times(t0: float, t1: float, f0: float, f1: float) -> List[Tuple[float, float]]:
    """Generate C-infinity smooth exponential-rate pulse times (t_k, u_k in [0,1]).

    Works identically for both ritardando (f1 < f0) and accelerando (f1 > f0)
    by analytically inverting Phi(u) = integral_0^u dur * f0 * (f1/f0)^s ds.
    """
    dur = t1 - t0
    if dur <= 0.0 or f0 <= 0.0 or f1 <= 0.0:
        return []
    if abs(f1 - f0) < 1e-6:
        n_steps = int(math.floor(dur * f0))
        return [(t0 + k / f0, (k / f0) / dur) for k in range(n_steps)]

    ln_r = math.log(f1 / f0)
    total_pulses = int(math.floor(dur * (f1 - f0) / ln_r))
    out: List[Tuple[float, float]] = []
    for k in range(total_pulses):
        arg = 1.0 + (k * ln_r) / (dur * f0)
        if arg <= 1e-9:
            break
        u = math.log(arg) / ln_r
        if 0.0 <= u < 0.999:
            out.append((t0 + u * dur, u))
    return out


def mix_stereo(
    dry_buf: np.ndarray,
    wet_buf: np.ndarray,
    start_s: float,
    sig_l: np.ndarray,
    sig_r: np.ndarray,
    wet_send: float = 0.32,
) -> None:
    """Add stereo signal into dry and reverb-send buses with bounds clipping."""
    buf_len = dry_buf.shape[0]
    i0 = int(round(start_s * SR))
    n = len(sig_l)
    if i0 >= buf_len or i0 + n <= 0:
        return
    src_start = max(0, -i0)
    dst_start = max(0, i0)
    length = min(n - src_start, buf_len - dst_start)
    if length <= 0:
        return
    sl = sig_l[src_start : src_start + length]
    sr = sig_r[src_start : src_start + length]
    dry_buf[dst_start : dst_start + length, 0] += sl
    dry_buf[dst_start : dst_start + length, 1] += sr
    if wet_send > 0.0:
        wet_buf[dst_start : dst_start + length, 0] += sl * wet_send
        wet_buf[dst_start : dst_start + length, 1] += sr * wet_send


# ---------------------------------------------------------------------------
# Instrument 1: Physical-Feeling Felt Piano
# ---------------------------------------------------------------------------

def synth_felt_piano_note(
    midi: float,
    velocity: float,
    dur_s: float,
    brightness: float = 1.0,
    muted: bool = False,
    pan: Optional[float] = None,
    attack_ms: Optional[float] = None,
) -> Tuple[np.ndarray, np.ndarray]:
    """Synthesize a warm, physical felt-piano note with stereo trichord detuning."""
    vel = max(0.02, min(1.0, velocity))
    f0 = midi_to_hz(midi)

    base_tau = 1.65 * (2.0 ** ((60.0 - midi) / 26.0))
    base_tau = max(0.42, min(4.2, base_tau))
    if muted:
        base_tau *= 0.85

    release_s = 0.55 if not muted else 0.90
    total_s = max(dur_s + release_s, 0.25)
    n = int(round(total_s * SR))
    t = np.arange(n, dtype=np.float64) / SR

    if attack_ms is None:
        atk_ms = 16.5 - 7.5 * vel  # 9.0 ms (vel=1.0) to 16.5 ms (vel=0.0)
        if muted:
            atk_ms = 18.0
    else:
        atk_ms = attack_ms
    tau_atk = max(0.008, min(0.022, atk_ms * 1e-3))

    atk_env = 1.0 - np.exp(-t / (tau_atk * 0.45))
    ramp_n = min(n, max(16, int(round(0.004 * SR))))
    atk_env[:ramp_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(ramp_n) / ramp_n))

    rel_env = np.ones(n, dtype=np.float64)
    rel_idx = int(round(dur_s * SR))
    if 0 < rel_idx < n:
        t_rel = t[rel_idx:] - dur_s
        rel_env[rel_idx:] = np.exp(-t_rel / (release_s * 0.38))
    tail_n = min(n, int(round(0.025 * SR)))
    rel_env[-tail_n:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))

    B = 0.00011 * (2.0 ** ((midi - 48.0) / 18.0))
    B = max(0.000035, min(0.00065, B))

    br = max(0.18, min(1.55, brightness * (0.64 + 0.48 * vel)))
    if muted:
        base_weights = [1.00, 0.30, 0.09, 0.028, 0.009, 0.003]
        br *= 0.48
    else:
        base_weights = [1.00, 0.48, 0.25, 0.145, 0.082, 0.046, 0.025, 0.013, 0.0065]

    detune_cents = 0.72 + 0.18 * max(0.0, (68.0 - midi) / 24.0)
    detune_l = 2.0 ** (-detune_cents / 1200.0)
    detune_r = 2.0 ** (+detune_cents / 1200.0)

    sig_l = np.zeros(n, dtype=np.float64)
    sig_r = np.zeros(n, dtype=np.float64)

    nyq_limit = 0.42 * SR
    two_pi_t = (2.0 * math.pi) * t
    for idx, w0 in enumerate(base_weights):
        k = idx + 1
        fk = k * f0 * math.sqrt(1.0 + B * (k * k))
        if fk >= nyq_limit:
            break
        felt_rolloff = 1.0 / (1.0 + (fk / (2950.0 * br)) ** 1.65)
        amp_k = w0 * (br ** (0.36 * (k - 1))) * felt_rolloff
        if amp_k < 1e-4:
            continue

        tau1 = base_tau / (k ** 0.80)
        tau2 = (2.55 * base_tau) / (k ** 0.68)
        env_k = (0.60 * np.exp(-t / tau1) + 0.40 * np.exp(-t / tau2)) * amp_k

        s_c = np.sin(fk * two_pi_t)
        sig_l += env_k * (0.56 * s_c + 0.44 * np.sin((fk * detune_l) * two_pi_t))
        sig_r += env_k * (0.56 * s_c + 0.44 * np.sin((fk * detune_r) * two_pi_t))

    # Subtle wool-felt hammer / wooden keybed thump
    thump_n = min(n, int(round(0.055 * SR)))
    if thump_n > 16:
        tt = t[:thump_n]
        thump_env = np.sin(math.pi * np.minimum(1.0, tt / 0.008) * 0.5) * np.exp(-tt / 0.011)
        knock_f = max(75.0, min(220.0, 90.0 + (midi - 36.0) * 2.0))
        noise = RNG.standard_normal(thump_n)
        k_win = np.ones(35, dtype=np.float64) / 35.0
        felt_noise = np.convolve(np.convolve(noise, k_win, mode="same"), k_win, mode="same")
        thump = thump_env * (0.020 * np.sin(2.0 * math.pi * knock_f * tt) + 0.048 * felt_noise)
        if muted:
            thump *= 1.55
        sig_l[:thump_n] += thump
        sig_r[:thump_n] += thump * 0.96

    gain = 0.24 * (vel ** 1.32)
    reg_balance = 0.72 + 0.48 / (1.0 + math.exp(-(midi - 54.0) / 7.5))
    if muted and midi < 50:
        reg_balance *= 1.15
    full_env = atk_env * rel_env * gain * reg_balance
    sig_l *= full_env
    sig_r *= full_env

    if pan is None:
        pan = max(-0.36, min(0.36, (midi - 62.0) / 42.0 * 0.34))
    gl, gr = equal_power_pan(pan)
    return sig_l * gl * 1.32, sig_r * gr * 1.32


def add_piano_note(
    dry: np.ndarray,
    wet: np.ndarray,
    t_s: float,
    note: str,
    vel: float,
    dur_s: float,
    brightness: float = 1.0,
    muted: bool = False,
    pan: Optional[float] = None,
    wet_send: float = 0.36,
    attack_ms: Optional[float] = None,
) -> None:
    """Synthesize and place a named felt-piano note."""
    sl, sr = synth_felt_piano_note(
        midi=note_to_midi(note),
        velocity=vel,
        dur_s=dur_s,
        brightness=brightness,
        muted=muted,
        pan=pan,
        attack_ms=attack_ms,
    )
    mix_stereo(dry, wet, t_s, sl, sr, wet_send=wet_send)


def add_piano_chord(
    dry: np.ndarray,
    wet: np.ndarray,
    t_s: float,
    notes: Sequence[str],
    vel: float,
    dur_s: float,
    strum_s: float = 0.028,
    brightness: float = 1.0,
    muted: bool = False,
    wet_send: float = 0.38,
    voice_scales: Optional[Sequence[float]] = None,
) -> None:
    """Place a warmly rolled/voiced felt-piano chord."""
    n_notes = max(1, len(notes))
    chord_norm = 1.0 / (n_notes ** 0.28)
    for i, name in enumerate(notes):
        v_scale = voice_scales[i] if (voice_scales is not None and i < len(voice_scales)) else 1.0
        jitter_t = float(RNG.uniform(-0.003, 0.003)) if strum_s > 0.0 else 0.0
        v_i = vel * chord_norm * v_scale * (0.95 + 0.05 * (i / max(1, n_notes - 1)))
        add_piano_note(
            dry, wet,
            t_s=t_s + i * strum_s + jitter_t,
            note=name,
            vel=v_i,
            dur_s=max(0.25, dur_s - i * strum_s * 0.5),
            brightness=brightness,
            muted=muted,
            wet_send=wet_send,
        )


# ---------------------------------------------------------------------------
# Instrument 2: Warm Analog Pad Ensemble
# ---------------------------------------------------------------------------

def add_analog_pad_chord(
    dry: np.ndarray,
    wet: np.ndarray,
    t_start: float,
    t_end: float,
    notes: Sequence[str],
    level: float,
    brightness: float = 0.55,
    fade_in_s: float = 1.2,
    fade_out_s: float = 1.4,
    wet_send: float = 0.45,
) -> None:
    """Synthesize a silky, chorus-detuned warm analog pad chord with cosine crossfades."""
    dur = t_end - t_start
    if dur <= 0.05:
        return
    n = int(round(dur * SR))
    t = np.arange(n, dtype=np.float64) / SR

    env = np.ones(n, dtype=np.float64)
    fi = min(n // 2, max(16, int(round(fade_in_s * SR))))
    fo = min(n // 2, max(16, int(round(fade_out_s * SR))))
    env[:fi] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(fi) / fi))
    env[-fo:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(fo) / fo))

    breath = 1.0 + 0.055 * np.sin(2.0 * math.pi * 0.22 * t + float(RNG.uniform(0.0, 6.28)))
    env *= breath

    sig_l = np.zeros(n, dtype=np.float64)
    sig_r = np.zeros(n, dtype=np.float64)

    br = max(0.08, min(1.2, brightness))
    harm_weights = [
        (1, 1.00),
        (2, 0.36 * br),
        (3, 0.17 * (br ** 1.35)),
        (4, 0.08 * (br ** 1.75)),
        (5, 0.035 * (br ** 2.10)),
        (6, 0.015 * (br ** 2.40)),
    ]

    voice_norm = level / (max(1, len(notes)) ** 0.55)
    nyq_limit = 0.40 * SR
    two_pi_t = (2.0 * math.pi) * t

    for idx, name in enumerate(notes):
        midi = note_to_midi(name)
        f0 = midi_to_hz(midi)
        reg_w = 0.56 if midi < 48 else (0.85 if midi < 55 else 1.05)
        det_l = 2.0 ** ((-4.6 - 0.5 * (idx % 3)) / 1200.0)
        det_r = 2.0 ** ((+4.6 + 0.5 * ((idx + 1) % 3)) / 1200.0)
        ph0_l = float(RNG.uniform(0.0, 2.0 * math.pi))
        ph0_r = float(RNG.uniform(0.0, 2.0 * math.pi))
        lfo_rate = 0.14 + 0.03 * (idx % 4)
        lfo_depth = 0.0014

        vl = np.zeros(n, dtype=np.float64)
        vr = np.zeros(n, dtype=np.float64)
        vib = (lfo_depth / lfo_rate) * np.sin(lfo_rate * two_pi_t + ph0_l)
        base_l = (f0 * det_l) * two_pi_t + vib
        base_r = (f0 * det_r) * two_pi_t - vib

        for k, wk in harm_weights:
            fk = k * f0
            if fk >= nyq_limit or wk < 1e-4:
                continue
            lpf = 1.0 / (1.0 + (fk / (950.0 + 1950.0 * br)) ** 1.9)
            a = wk * lpf
            vl += a * np.sin(k * base_l + ph0_l)
            vr += a * np.sin(k * base_r + ph0_r)

        pan_i = -0.35 + 0.70 * (idx / max(1, len(notes) - 1)) if len(notes) > 1 else 0.0
        gl, gr = equal_power_pan(pan_i * 0.65)
        w_v = voice_norm * reg_w
        sig_l += (vl * gl + vr * 0.25) * w_v
        sig_r += (vr * gr + vl * 0.25) * w_v

    sig_l *= env
    sig_r *= env
    mix_stereo(dry, wet, t_start, sig_l, sig_r, wet_send=wet_send)


# ---------------------------------------------------------------------------
# Instrument 3: Subtle Crystalline Clock Pulse, Shimmer Chimes & Sub-Bass Bloom
# ---------------------------------------------------------------------------

def add_clock_tick(
    dry: np.ndarray,
    wet: np.ndarray,
    t_s: float,
    note: str = "E5",
    level: float = 0.06,
    decay_ms: float = 55.0,
    pan: float = 0.0,
    wet_send: float = 0.24,
) -> None:
    """Synthesize a refined, warm crystalline/glassy clock pulse (zero harsh digital click)."""
    dur_s = max(0.08, decay_ms * 1e-3 * 5.2)
    n = int(round(dur_s * SR))
    t = np.arange(n, dtype=np.float64) / SR
    f0 = midi_to_hz(note_to_midi(note))

    atk_n = min(n, max(16, int(round(0.0035 * SR))))
    env = np.exp(-t / (decay_ms * 1e-3))
    env[:atk_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(atk_n) / atk_n))
    tail_n = min(n, int(round(0.010 * SR)))
    env[-tail_n:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))

    sig = np.sin(2.0 * math.pi * f0 * t)
    if 2.0 * f0 < 0.40 * SR:
        sig += 0.34 * np.exp(-t / (decay_ms * 0.48e-3)) * np.sin(2.0 * math.pi * 2.0 * f0 * t)
    if 3.0 * f0 < 0.40 * SR:
        sig += 0.12 * np.exp(-t / (decay_ms * 0.28e-3)) * np.sin(2.0 * math.pi * 3.0 * f0 * t)

    sig *= env * (level * 1.25)
    gl, gr = equal_power_pan(pan)
    mix_stereo(dry, wet, t_s, sig * gl, sig * gr, wet_send=wet_send)


def add_crystalline_chime(
    dry: np.ndarray,
    wet: np.ndarray,
    t_s: float,
    note: str,
    level: float = 0.11,
    dur_s: float = 1.6,
    pan: float = 0.0,
    wet_send: float = 0.52,
) -> None:
    """Delicate celesta/bell-like harmonic sparkle for spotlights, refills & Linux boot."""
    n = int(round(dur_s * SR))
    t = np.arange(n, dtype=np.float64) / SR
    f0 = midi_to_hz(note_to_midi(note))

    atk_n = min(n, max(24, int(round(0.011 * SR))))
    env1 = np.exp(-t / (dur_s * 0.34))
    env2 = np.exp(-t / (dur_s * 0.15))
    env3 = np.exp(-t / (dur_s * 0.08))
    atk = np.ones(n, dtype=np.float64)
    atk[:atk_n] = 0.5 * (1.0 - np.cos(math.pi * np.arange(atk_n) / atk_n))
    tail_n = min(n, int(round(0.030 * SR)))
    atk[-tail_n:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))

    det = 2.0 ** (1.4 / 1200.0)
    sig_l = env1 * np.sin(2.0 * math.pi * f0 * t)
    sig_r = env1 * np.sin(2.0 * math.pi * f0 * det * t)
    if 2.0 * f0 < 0.42 * SR:
        sig_l += 0.36 * env2 * np.sin(2.0 * math.pi * 2.0 * f0 * t)
        sig_r += 0.36 * env2 * np.sin(2.0 * math.pi * 2.0 * f0 / det * t)
    if 3.0 * f0 < 0.42 * SR:
        sig_l += 0.14 * env3 * np.sin(2.0 * math.pi * 3.0 * f0 * t)
        sig_r += 0.14 * env3 * np.sin(2.0 * math.pi * 3.0 * f0 * det * t)

    gl, gr = equal_power_pan(pan)
    sig_l *= atk * (level * 1.28) * gl * 1.25
    sig_r *= atk * (level * 1.28) * gr * 1.25
    mix_stereo(dry, wet, t_s, sig_l, sig_r, wet_send=wet_send)


def add_sub_bloom(
    dry: np.ndarray,
    wet: np.ndarray,
    t_start: float,
    t_end: float,
    note: str,
    level: float = 0.08,
    fade_in_s: float = 0.75,
    fade_out_s: float = 0.90,
) -> None:
    """Warm, centered luminous sub-bass bloom (pure fundamental + faint 2nd harmonic)."""
    dur = t_end - t_start
    if dur <= 0.05:
        return
    n = int(round(dur * SR))
    t = np.arange(n, dtype=np.float64) / SR
    f0 = midi_to_hz(note_to_midi(note))

    env = np.ones(n, dtype=np.float64)
    fi = min(n // 2, max(16, int(round(fade_in_s * SR))))
    fo = min(n // 2, max(16, int(round(fade_out_s * SR))))
    env[:fi] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(fi) / fi))
    env[-fo:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(fo) / fo))

    sig = (np.sin(2.0 * math.pi * f0 * t) + 0.24 * np.sin(2.0 * math.pi * 2.0 * f0 * t)) * env * level
    mix_stereo(dry, wet, t_start, sig, sig, wet_send=0.06)


def add_cruise_bridge(
    dry: np.ndarray,
    wet: np.ndarray,
    t0: float,
    t1: float,
    chords: Sequence[Tuple[float, float, Sequence[str], Sequence[str]]],
    rate_hz: float = 5.2,
    vel_base: float = 0.54,
    pad_level: float = 0.145,
    brightness: float = 0.72,
    sub_level: float = 0.062,
    tick_level: float = 0.040,
) -> None:
    """Render a smooth mid-speed full-pipeline cruise section with flowing arpeggio & clock pulse."""
    for c_t0, c_t1, pad_n, _ in chords:
        add_analog_pad_chord(dry, wet, c_t0 - 0.25, c_t1 + 0.30, pad_n, level=pad_level, brightness=brightness, fade_in_s=0.45, fade_out_s=0.50)
        add_sub_bloom(dry, wet, c_t0, c_t1, pad_n[0], level=sub_level, fade_in_s=0.30, fade_out_s=0.35)
        add_piano_chord(dry, wet, c_t0, pad_n[:4], vel=vel_base * 0.96, dur_s=(c_t1 - c_t0) * 0.92, strum_s=0.020, brightness=1.02, wet_send=0.34)

    pulses = exp_glide_times(t0, t1, rate_hz, rate_hz)
    for k, (tp, u) in enumerate(pulses):
        # Smooth edge fade on bridge ticks so handoffs into spotlights are seamless
        edge = min(1.0, (tp - t0) / 0.35, (t1 - tp) / 0.35)
        edge = max(0.0, edge)
        accent = 1.15 if (k % 4 == 0) else 0.85
        add_clock_tick(
            dry, wet, tp,
            note="B5" if (k % 2 == 0) else "E6",
            level=tick_level * accent * (0.45 + 0.55 * edge),
            decay_ms=42.0,
            pan=-0.20 + 0.40 * ((k % 4) / 3.0),
            wet_send=0.24,
        )
        # Pick active chord pool for flowing felt-piano arpeggio
        pool = chords[-1][3]
        for c_t0, c_t1, _, c_pool in chords:
            if c_t0 <= tp < c_t1:
                pool = c_pool
                break
        if k % 2 == 0 or (tp - t0) > 0.2:
            n_arp = pool[k % len(pool)]
            add_piano_note(
                dry, wet, tp, n_arp,
                vel=vel_base * (0.82 + 0.18 * (1.0 if k % 4 == 0 else 0.6)) * (0.65 + 0.35 * edge),
                dur_s=min(0.45, max(0.24, t1 - tp)),
                brightness=1.06,
                pan=-0.22 + 0.44 * ((k % 5) / 4.0),
                wet_send=0.34,
                attack_ms=9.0,
            )


# ---------------------------------------------------------------------------
# Studio Space: 8-Channel Hadamard FDN Reverb (Fast Exact FFT Convolution)
# ---------------------------------------------------------------------------

def build_fdn_reverb_ir(ir_len_s: float = 3.2, rt60_s: float = 2.45) -> Tuple[np.ndarray, np.ndarray]:
    """Generate a silky stereo impulse response using an 8-channel Hadamard FDN + early reflections."""
    ir_n = int(round(ir_len_s * SR))
    delays = [941, 1153, 1409, 1723, 2089, 2503, 2971, 3499]
    n_ch = len(delays)
    block = 512

    H = np.array([[1.0]], dtype=np.float64)
    for _ in range(3):
        H = np.block([[H, H], [H, -H]])
    H /= math.sqrt(n_ch)

    gains = np.array([10.0 ** (-3.0 * (d / SR) / rt60_s) for d in delays], dtype=np.float64)

    max_d = max(delays)
    buf = np.zeros((n_ch, ir_n + max_d + block), dtype=np.float64)

    seed_offsets = [0, 31, 67, 113, 163, 227, 293, 367]
    seed_signs = [1.0, -0.95, 0.92, -0.88, 0.85, -0.82, 0.78, -0.75]
    for c in range(n_ch):
        buf[c, max_d + seed_offsets[c]] = seed_signs[c] / math.sqrt(n_ch)

    lp_prev = np.zeros(n_ch, dtype=np.float64)
    for pos in range(max_d, max_d + ir_n, block):
        end = min(pos + block, max_d + ir_n)
        blen = end - pos
        delayed = np.empty((n_ch, blen), dtype=np.float64)
        for c, d in enumerate(delays):
            raw = buf[c, pos - d : end - d]
            shifted_l = np.empty(blen, dtype=np.float64)
            shifted_l[0] = lp_prev[c]
            shifted_l[1:] = raw[:-1]
            shifted_r = np.empty(blen, dtype=np.float64)
            shifted_r[:-1] = raw[1:]
            shifted_r[-1] = raw[-1]
            lp_prev[c] = raw[-1]
            delayed[c] = (0.18 * shifted_l + 0.64 * raw + 0.18 * shifted_r) * gains[c]
        buf[:, pos:end] += H @ delayed

    lines = buf[:, max_d : max_d + ir_n]

    w_l = np.array([+0.50, +0.35, -0.45, +0.25, +0.40, -0.35, +0.30, -0.25], dtype=np.float64)
    w_r = np.array([+0.30, -0.48, +0.32, +0.44, -0.28, +0.42, -0.38, +0.35], dtype=np.float64)
    ir_l = w_l @ lines
    ir_r = w_r @ lines

    early_taps = [
        (0.013, +0.16, +0.06),
        (0.019, +0.05, +0.14),
        (0.027, -0.11, +0.09),
        (0.035, +0.08, -0.10),
        (0.044, -0.07, -0.06),
    ]
    for delay_s, gl, gr in early_taps:
        k = int(round(delay_s * SR))
        if k < ir_n:
            ir_l[k] += gl
            ir_r[k] += gr

    pre_n = int(round(0.012 * SR))
    ir_l[:pre_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(pre_n) / pre_n))
    ir_r[:pre_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(pre_n) / pre_n))
    tail_n = int(round(0.25 * SR))
    fade = 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))
    ir_l[-tail_n:] *= fade
    ir_r[-tail_n:] *= fade

    rms_energy = math.sqrt(0.5 * (float(np.sum(ir_l ** 2)) + float(np.sum(ir_r ** 2))))
    if rms_energy > 1e-9:
        scale = 0.68 / rms_energy
        ir_l *= scale
        ir_r *= scale

    return ir_l, ir_r


def apply_fdn_reverb(wet_bus: np.ndarray) -> np.ndarray:
    """Convolve stereo reverb-send bus with the 8-channel FDN IR via exact zero-padded FFT."""
    ir_l, ir_r = build_fdn_reverb_ir(ir_len_s=3.2, rt60_s=2.45)
    n_conv = N_SAMPLES + len(ir_l) - 1
    n_fft = 1 << (n_conv - 1).bit_length()  # 8,388,608 (2^23): exact linear convolution!

    out = np.empty((N_SAMPLES, 2), dtype=np.float64)
    in_l = wet_bus[:, 0] + 0.18 * wet_bus[:, 1]
    in_r = wet_bus[:, 1] + 0.18 * wet_bus[:, 0]

    conv_l = np.fft.irfft(np.fft.rfft(in_l, n=n_fft) * np.fft.rfft(ir_l, n=n_fft), n=n_fft)
    conv_r = np.fft.irfft(np.fft.rfft(in_r, n=n_fft) * np.fft.rfft(ir_r, n=n_fft), n=n_fft)

    out[:, 0] = conv_l[:N_SAMPLES]
    out[:, 1] = conv_r[:N_SAMPLES]
    return out


# ---------------------------------------------------------------------------
# 7.000-Second Gemini Neon Four-Pointed Star Intro (0.0 – 7.0s)
# ---------------------------------------------------------------------------

def compose_intro_gemini(dry: np.ndarray, wet: np.ndarray) -> None:
    """Compose the 7.000-second Gemini Neon Four-Pointed Star Intro flowing seamlessly into 7.0s Prologue.

    - 0.0 – 2.2s (Spark Ignition): Delicate ethereal crystalline shimmer + airy E-Lydian/E-major neon pad
    - 2.2 – 4.6s (GEMINI x COREKERNEL-O2 Lockup): Sleek felt-piano + crystalline bell chord bloom (E4-B4-F#5-G#5/B5)
    - 4.6 – 7.0s (Comet Arc Projection -> NE Die Corner): Ascending stereo-sweeping glass arpeggio glint,
      landing with a warm resonant open-fifth lock-in chime at 6.40s that dissolves seamlessly into 7.0s Em9 Prologue!
    """
    # --- 0.0 – 2.2s: Spark Ignition in Cyber Space ---
    # Airy E-major / E-Lydian neon pad rising gracefully from silence (35ms master fade-in smooths start)
    add_analog_pad_chord(
        dry, wet, 0.04, 2.65,
        ["E3", "B3", "F#4", "G#4"],
        level=0.118, brightness=0.76, fade_in_s=1.80, fade_out_s=0.70, wet_send=0.58,
    )
    add_sub_bloom(dry, wet, 0.55, 2.45, "E2", level=0.045, fade_in_s=1.15, fade_out_s=0.60)

    # Ethereal crystalline harmonic shimmer as the prismatic four-pointed star ignites center-screen
    add_crystalline_chime(dry, wet, 0.22, "B5",  level=0.040, dur_s=1.95, pan=-0.20, wet_send=0.60)
    add_crystalline_chime(dry, wet, 0.70, "F#6", level=0.046, dur_s=1.95, pan=+0.22, wet_send=0.62)
    add_crystalline_chime(dry, wet, 1.22, "G#6", level=0.042, dur_s=1.90, pan=-0.12, wet_send=0.62)
    add_crystalline_chime(dry, wet, 1.72, "A#5", level=0.036, dur_s=1.20, pan=+0.14, wet_send=0.58)  # subtle E-Lydian glint
    add_piano_note(dry, wet, 1.55, "B4", vel=0.32, dur_s=1.05, brightness=0.96, pan=-0.06, wet_send=0.50, attack_ms=14.0)

    # --- 2.2 – 4.6s: GEMINI x COREKERNEL-O2 Lockup ---
    # Warm wide Eadd9 neon pad swell + sculptural sub-bass anchor
    add_analog_pad_chord(
        dry, wet, 1.95, 5.10,
        ["E2", "B2", "G#3", "F#4", "B4"],
        level=0.148, brightness=0.78, fade_in_s=0.65, fade_out_s=0.95, wet_send=0.54,
    )
    add_sub_bloom(dry, wet, 2.15, 4.75, "E2", level=0.068, fade_in_s=0.45, fade_out_s=0.70)

    # Iconic, sleek, modern felt-piano + crystalline bell chord bloom (E4 - B4 - F#5 - G#5 / B5)
    add_piano_chord(
        dry, wet, 2.20,
        ["E2", "B2", "E3", "E4", "B4", "F#5", "G#5"],
        vel=0.58, dur_s=2.45, strum_s=0.034, brightness=1.10, wet_send=0.48,
    )
    add_crystalline_chime(dry, wet, 2.22, "E5",  level=0.056, dur_s=2.20, pan=-0.22, wet_send=0.56)
    add_crystalline_chime(dry, wet, 2.36, "B5",  level=0.066, dur_s=2.30, pan=+0.08, wet_send=0.58)
    add_crystalline_chime(dry, wet, 2.52, "F#6", level=0.058, dur_s=2.35, pan=-0.10, wet_send=0.60)
    add_crystalline_chime(dry, wet, 2.70, "G#6", level=0.054, dur_s=2.40, pan=+0.24, wet_send=0.60)

    # Clean poised crest in the middle of the lockup hold (spacious, never cluttered)
    add_piano_note(dry, wet, 3.05, "B5",  vel=0.46, dur_s=1.65, brightness=1.12, pan=+0.06, wet_send=0.48, attack_ms=10.0)
    add_piano_note(dry, wet, 3.78, "F#5", vel=0.38, dur_s=1.25, brightness=1.02, pan=-0.08, wet_send=0.48, attack_ms=11.0)

    # --- 4.6 – 7.0s: Comet Arc Projection -> NE Corner of Real 3D Silicon Die ---
    # Open neutral E5/Esus2 pad bridges seamlessly from E major -> 7.0s E minor Prologue (zero clash, zero gap!)
    add_analog_pad_chord(
        dry, wet, 4.45, 7.80,
        ["E2", "B2", "E3", "F#4", "B4"],
        level=0.136, brightness=0.68, fade_in_s=0.65, fade_out_s=1.20, wet_send=0.55,
    )

    # Graceful sweeping ascending glass-arpeggio glint following the star curving into NE corner (pan L -> R!)
    comet_glint = [
        (4.60, "E5",  0.46, 0.052, -0.30),
        (4.86, "F#5", 0.48, 0.056, -0.16),
        (5.12, "B5",  0.50, 0.060, -0.02),
        (5.38, "E6",  0.52, 0.064, +0.12),
        (5.64, "F#6", 0.50, 0.062, +0.26),
        (5.92, "B6",  None, 0.048, +0.36),
    ]
    for tc, nc, p_vel, c_lvl, pan_c in comet_glint:
        add_crystalline_chime(dry, wet, tc, nc, level=c_lvl, dur_s=1.45, pan=pan_c, wet_send=0.58)
        if p_vel is not None:
            add_piano_note(dry, wet, tc, nc, vel=p_vel, dur_s=0.85, brightness=1.16, pan=pan_c * 0.85, wet_send=0.44, attack_ms=8.8)

    # EXACT CUE AT 6.40s: Warm resonant crystalline lock-in chime in the NE corner -> flows into 7.0s Prologue!
    add_sub_bloom(dry, wet, 6.32, 7.65, "E2", level=0.060, fade_in_s=0.14, fade_out_s=0.90)
    add_piano_chord(
        dry, wet, 6.40,
        ["E2", "B2", "E3", "B3", "F#4", "B4", "E5"],
        vel=0.56, dur_s=1.85, strum_s=0.022, brightness=1.06, wet_send=0.52,
    )
    add_crystalline_chime(dry, wet, 6.40, "E5",  level=0.068, dur_s=2.15, pan=+0.20, wet_send=0.58)
    add_crystalline_chime(dry, wet, 6.44, "B5",  level=0.072, dur_s=2.25, pan=+0.26, wet_send=0.60)
    add_crystalline_chime(dry, wet, 6.50, "F#6", level=0.056, dur_s=2.30, pan=+0.30, wet_send=0.62)


# ---------------------------------------------------------------------------
# Full 139.000-Second Continuous-Clock v2 Composition (7.0s Intro + 132.0s Main)
# ---------------------------------------------------------------------------

def compose_score() -> Tuple[np.ndarray, np.ndarray]:
    """Compose the complete 139.000-second CoreKernel-O2 showcase soundtrack."""
    full_dry = np.zeros((N_SAMPLES, 2), dtype=np.float64)
    full_wet = np.zeros((N_SAMPLES, 2), dtype=np.float64)

    # 1. Prepend 7.000s Gemini Neon Four-Pointed Star Intro (0.0 – 7.0s; reverb tail carries across 7.0s!)
    compose_intro_gemini(full_dry, full_wet)

    # 2. Shift the entire verified 132.000s v2 showcase by EXACTLY +7.000 s (+308,700 samples) via slice views!
    intro_off = int(round(INTRO_S * SR))
    dry = full_dry[intro_off:]
    wet = full_wet[intro_off:]

    # =========================================================================
    # PROLOGUE (0.0 – 10.0s): Electric Neon 3D Split + 180x180 um Macro
    # Warm E-minor felt-piano sustained chords (Em9 -> Cmaj7 -> D6) + airy pad fade-in
    # =========================================================================
    add_analog_pad_chord(dry, wet, 0.05, 4.10, ["E2", "B2", "F#3", "G3", "B3"], level=0.140, brightness=0.46, fade_in_s=2.0, fade_out_s=1.1)
    add_analog_pad_chord(dry, wet, 3.20, 7.20, ["C2", "G2", "B2", "E3", "G3"], level=0.148, brightness=0.50, fade_in_s=1.1, fade_out_s=1.1)
    add_analog_pad_chord(dry, wet, 6.40, 10.35, ["D2", "A2", "B2", "F#3", "A3"], level=0.148, brightness=0.54, fade_in_s=1.0, fade_out_s=0.9)

    add_sub_bloom(dry, wet, 0.35, 3.70, "E2", level=0.055, fade_in_s=1.5, fade_out_s=0.8)
    add_sub_bloom(dry, wet, 3.45, 6.80, "C2", level=0.055, fade_in_s=0.8, fade_out_s=0.8)
    add_sub_bloom(dry, wet, 6.65, 10.10, "D2", level=0.055, fade_in_s=0.8, fade_out_s=0.7)

    add_piano_chord(dry, wet, 0.30, ["E2", "B2", "G3", "F#4", "B4"], vel=0.52, dur_s=3.1, strum_s=0.040, brightness=0.84, wet_send=0.44)
    add_piano_note(dry, wet, 1.90, "D5", vel=0.42, dur_s=1.4, brightness=0.86, wet_send=0.44)
    add_piano_note(dry, wet, 2.75, "B4", vel=0.38, dur_s=1.1, brightness=0.82, wet_send=0.44)

    add_piano_chord(dry, wet, 3.45, ["C2", "G2", "E3", "B3", "E4", "G4"], vel=0.54, dur_s=3.2, strum_s=0.036, brightness=0.86, wet_send=0.44)
    add_piano_note(dry, wet, 4.65, "F#4", vel=0.40, dur_s=1.1, brightness=0.84, wet_send=0.44)
    # 5.3s cue: Right-hand 180x180 um real 3D stdcell + PDN/metal macro blooms
    add_piano_note(dry, wet, 5.30, "G4", vel=0.46, dur_s=1.4, brightness=0.92, wet_send=0.44)
    add_crystalline_chime(dry, wet, 5.32, "E5", level=0.066, dur_s=1.9, pan=0.22, wet_send=0.54)
    add_crystalline_chime(dry, wet, 5.65, "B5", level=0.054, dur_s=1.8, pan=0.32, wet_send=0.56)

    add_piano_chord(dry, wet, 6.70, ["D2", "A2", "F#3", "B3", "D4", "A4"], vel=0.55, dur_s=3.0, strum_s=0.035, brightness=0.88, wet_send=0.44)
    add_piano_note(dry, wet, 8.05, "G4", vel=0.44, dur_s=1.1, brightness=0.86, wet_send=0.42)
    add_piano_note(dry, wet, 8.95, "F#4", vel=0.46, dur_s=1.1, brightness=0.88, wet_send=0.42)

    # =========================================================================
    # SEG 1a (10.0 – 15.0s): Focused 3-Hero Architecture + Silicon Drop-In
    # Clean crystalline arpeggio (10.0-12.6s) + soft luminous sub-bass bloom & chime chords (12.6-15.0s)
    # =========================================================================
    add_analog_pad_chord(dry, wet, 9.90, 12.90, ["E2", "B2", "G3", "D4"], level=0.145, brightness=0.64, fade_in_s=0.55, fade_out_s=0.60)
    hero_arps = [
        (10.00, ["E4", "B4", "F#5", "G5"], "E3", -0.24),  # Hero 1: 3-Stage BPU
        (10.85, ["C4", "G4", "D5", "E5"],  "C3",  0.00),  # Hero 2: 2W Rename + 32-ROB
        (11.70, ["G4", "D5", "A5", "B5"],  "G3",  0.24),  # Hero 3: Sv32 + L1 D$
    ]
    for t_h, notes, bass_n, pan_h in hero_arps:
        add_piano_note(dry, wet, t_h, bass_n, vel=0.48, dur_s=0.85, brightness=0.84, pan=pan_h * 0.6, wet_send=0.34)
        add_clock_tick(dry, wet, t_h, note="B5", level=0.048, decay_ms=58.0, pan=pan_h, wet_send=0.28)
        for j, n_name in enumerate(notes):
            add_piano_note(
                dry, wet, t_h + j * 0.21, n_name,
                vel=0.51 + 0.04 * j, dur_s=0.62, brightness=1.08,
                pan=pan_h + (j - 1.5) * 0.06, wet_send=0.38, attack_ms=9.5,
            )

    # 12.6 - 15.0s: Luminous laser projection drop-in onto 245k Plan C silicon
    add_sub_bloom(dry, wet, 12.45, 15.20, "E2", level=0.105, fade_in_s=0.55, fade_out_s=0.45)
    add_analog_pad_chord(dry, wet, 12.50, 15.30, ["E2", "B2", "G3", "B3", "F#4"], level=0.158, brightness=0.76, fade_in_s=0.50, fade_out_s=0.45)
    drop_chords = [
        (12.60, ["E3", "B3", "G4", "B4"], ["E5", "B5"]),
        (13.40, ["G3", "D4", "B4", "F#5"], ["G5", "D6"]),
        (14.20, ["A3", "E4", "C5", "G5", "B5"], ["A5", "E6"]),
    ]
    for idx_c, (t_c, p_notes, c_notes) in enumerate(drop_chords):
        add_piano_chord(dry, wet, t_c, p_notes, vel=0.54 + 0.03 * idx_c, dur_s=0.92, strum_s=0.024, brightness=1.08, wet_send=0.40)
        for k, cn in enumerate(c_notes):
            add_crystalline_chime(dry, wet, t_c + 0.04 + k * 0.16, cn, level=0.068, dur_s=1.35, pan=-0.22 + 0.44 * k, wet_send=0.50)

    # =========================================================================
    # SEG 1b (15.0 – 24.0s): 156.9 MHz -> 0.9 Hz Smooth Continuous Ritardando
    # Analytically smooth exponential deceleration (6.8 Hz -> 0.90 Hz) landing seamlessly at 24.0s
    # =========================================================================
    add_analog_pad_chord(dry, wet, 14.90, 18.20, ["E2", "B2", "E3", "G3", "D4"], level=0.155, brightness=0.78, fade_in_s=0.35, fade_out_s=0.75)
    add_analog_pad_chord(dry, wet, 17.50, 21.40, ["C2", "G2", "E3", "B3", "D4"], level=0.145, brightness=0.64, fade_in_s=0.75, fade_out_s=0.80)
    add_analog_pad_chord(dry, wet, 20.80, 24.40, ["B1", "F#2", "B2", "E3", "F#3"], level=0.132, brightness=0.48, fade_in_s=0.75, fade_out_s=0.75)

    add_sub_bloom(dry, wet, 15.00, 18.10, "E2", level=0.075, fade_in_s=0.30, fade_out_s=0.65)
    add_sub_bloom(dry, wet, 18.00, 21.20, "C2", level=0.062, fade_in_s=0.50, fade_out_s=0.70)

    # Smooth continuous ritardando pulses (6.8 Hz at 15.0s -> 0.90 Hz at 24.0s, zero speed jumps!)
    rit_pulses = exp_glide_times(15.00, 23.95, f0=6.8, f1=0.90)
    rit_notes = [
        "E4", "B4", "G4", "F#5", "B4", "E5", "G4", "D5",
        "E5", "B4", "A4", "F#5", "G5", "D5", "B4", "E5",
        "D5", "B4", "A4", "G4", "B4", "A4", "F#4", "E4",
        "F#4", "E4", "F#4",
    ]
    for idx_r, (tr, u) in enumerate(rit_pulses):
        accent = 1.08 if (idx_r % 4 == 0) else 0.84
        n_r = rit_notes[idx_r % len(rit_notes)]
        # Gradually soften velocity & lengthen sustain as time stretches into bullet-time!
        vel_r = (0.58 - 0.14 * u) * accent
        dur_r = 0.30 + 0.85 * (u ** 1.3)
        add_piano_note(
            dry, wet, tr, n_r,
            vel=vel_r, dur_s=dur_r, brightness=1.10 - 0.24 * u,
            pan=-0.20 + 0.40 * ((idx_r % 4) / 3.0) * (1.0 - 0.5 * u),
            wet_send=0.30 + 0.14 * u, attack_ms=8.5 + 5.0 * u,
        )
        add_clock_tick(
            dry, wet, tr,
            note="E6" if (u < 0.45 and idx_r % 2 == 0) else ("B5" if u < 0.72 else "E5"),
            level=(0.056 - 0.020 * u) * accent,
            decay_ms=38.0 + 30.0 * u,
            pan=-0.18 if (idx_r % 2 == 0) else 0.18,
            wet_send=0.22 + 0.08 * u,
        )
        if idx_r in (0, 6, 12, 18):
            bass_m = ["E2", "C2", "G2", "A2"][idx_r // 6]
            add_piano_note(dry, wet, tr, bass_m, vel=0.52 - 0.06 * u, dur_s=1.1 + 0.5 * u, brightness=0.80, wet_send=0.34)

    # Poised suspended Bsus4 chord right before 24.0s Mode A entry
    add_piano_chord(dry, wet, 22.35, ["B1", "F#2", "B2", "E3", "F#3", "E4", "F#4"], vel=0.50, dur_s=1.95, strum_s=0.036, brightness=0.82, wet_send=0.46)

    # =========================================================================
    # SEG 2 (24.0 – 44.0s): Mode A Single-Instruction Step Tracking (~0.9 Hz, Cyc 0 -> 18)
    # Calm, minimalist ~0.90 Hz (1.111s) step-by-step piano & gentle crystalline clock ticks
    # =========================================================================
    seg2_pads = [
        (23.85, 29.40, ["E2", "B2", "G3", "F#4"], 0.120, 0.44),
        (28.80, 34.40, ["C2", "G2", "E3", "B3"],  0.124, 0.48),
        (33.80, 39.40, ["G2", "D3", "B3", "F#4"], 0.126, 0.52),
        (38.80, 44.30, ["D2", "A2", "F#3", "B3"], 0.124, 0.50),
    ]
    for p0, p1, p_notes, p_lvl, p_br in seg2_pads:
        add_analog_pad_chord(dry, wet, p0, p1, p_notes, level=p_lvl, brightness=p_br, fade_in_s=0.95, fade_out_s=0.95)

    # Steady 0.90 Hz clock ticks (exact 1.111s period -> 18 clean instruction steps across 24.0..44.0s!)
    step_dt = 1.0 / 0.90  # 1.1111 s
    mode_a_steps = [
        # (melody_note, optional_bass_or_chord, vel, sparkle)
        ("E4",  ["E2", "B2", "G3"],  0.46, False),   # 24.00s Cyc 0: IF/BPU
        ("F#4", None,                0.42, False),   # 25.11s Cyc 1
        ("G4",  None,                0.44, False),   # 26.22s Cyc 2
        ("B4",  ["E3"],              0.46, False),   # 27.33s Cyc 3
        ("A4",  None,                0.42, False),   # 28.44s Cyc 4
        ("G4",  ["C2", "G2", "E3"],  0.48, False),   # 29.56s Cyc 5: Decode/Rename
        ("E4",  None,                0.42, False),   # 30.67s Cyc 6
        ("B4",  None,                0.46, False),   # 31.78s Cyc 7
        ("D5",  ["C3"],              0.48, True),    # 32.89s Cyc 8: gentle chime touch
        ("B4",  None,                0.43, False),   # 34.00s Cyc 9
        ("B4",  ["G2", "D3", "B3"],  0.48, False),   # 35.11s Cyc 10: Issue/EX
        ("D5",  None,                0.46, False),   # 36.22s Cyc 11
        ("F#5", None,                0.48, True),    # 37.33s Cyc 12: EX completion gleam
        ("E5",  ["G3"],              0.45, False),   # 38.44s Cyc 13
        ("D5",  ["D2", "A2", "F#3"], 0.47, False),   # 39.56s Cyc 14: MEM/Commit
        ("B4",  None,                0.44, False),   # 40.67s Cyc 15
        ("A4",  None,                0.43, False),   # 41.78s Cyc 16
        ("F#4", ["D3"],              0.45, False),   # 42.89s Cyc 17
    ]
    for s_idx, (m_note, chord_opt, s_vel, do_spark) in enumerate(mode_a_steps):
        ts = 24.00 + s_idx * step_dt
        add_clock_tick(
            dry, wet, ts,
            note="E5" if (s_idx % 2 == 0) else "B4",
            level=0.036,
            decay_ms=66.0,
            pan=-0.14 if (s_idx % 2 == 0) else 0.14,
            wet_send=0.28,
        )
        if chord_opt is not None:
            add_piano_chord(dry, wet, ts, chord_opt, vel=s_vel * 0.90, dur_s=2.4, strum_s=0.032, brightness=0.84, wet_send=0.42)
        add_piano_note(
            dry, wet, ts + (0.04 if chord_opt else 0.0), m_note,
            vel=s_vel, dur_s=1.35, brightness=0.90,
            pan=-0.12 + 0.24 * ((s_idx % 3) / 2.0), wet_send=0.42,
        )
        if do_spark:
            add_crystalline_chime(dry, wet, ts + 0.03, m_note[0] + "5" if m_note.endswith("4") else m_note, level=0.052, dur_s=1.6, pan=0.20, wet_send=0.52)

    # =========================================================================
    # SEG 3 ENTRY RAMP (44.0 – 49.0s): Smooth Acceleration into Full-Pipeline Cruise
    # Smooth exponential glide 0.90 Hz -> 5.4 Hz
    # =========================================================================
    add_analog_pad_chord(dry, wet, 43.80, 46.80, ["E2", "B2", "G3", "D4"], level=0.142, brightness=0.58, fade_in_s=0.65, fade_out_s=0.65)
    add_analog_pad_chord(dry, wet, 46.20, 49.30, ["C2", "G2", "E3", "B3", "D4"], level=0.155, brightness=0.72, fade_in_s=0.65, fade_out_s=0.65)
    add_sub_bloom(dry, wet, 44.20, 49.10, "E2", level=0.065, fade_in_s=0.75, fade_out_s=0.50)

    ramp3_pulses = exp_glide_times(44.00, 48.98, f0=0.90, f1=5.4)
    ramp3_pool = ["E4", "B4", "F#5", "G5", "B5", "D5", "A4", "E5"]
    for idx_a, (ta, u) in enumerate(ramp3_pulses):
        accent = 1.12 if (idx_a % 4 == 0) else 0.85
        add_clock_tick(
            dry, wet, ta,
            note="B5" if (idx_a % 2 == 0) else "E6",
            level=(0.036 + 0.014 * u) * accent,
            decay_ms=56.0 - 16.0 * u,
            pan=-0.20 if (idx_a % 2 == 0) else 0.20,
            wet_send=0.25,
        )
        add_piano_note(
            dry, wet, ta, ramp3_pool[idx_a % len(ramp3_pool)],
            vel=(0.46 + 0.12 * u) * accent,
            dur_s=0.95 - 0.55 * u,
            brightness=0.92 + 0.16 * u,
            pan=-0.20 + 0.40 * ((idx_a % 4) / 3.0),
            wet_send=0.38 - 0.05 * u,
            attack_ms=11.0 - 2.0 * u,
        )
        if idx_a in (0, 4, 9):
            add_piano_note(dry, wet, ta, ["E2", "C2", "G2"][[0, 4, 9].index(idx_a)], vel=0.50, dur_s=1.4, brightness=0.82, wet_send=0.36)

    # =========================================================================
    # SPOTLIGHT 1 (49.0 – 56.5s): BPU Launch (S1 uBTB -> S2 TAGE Override)
    # Gentle slow-down + sparkling crystalline chime right at 52.5s!
    # =========================================================================
    add_analog_pad_chord(dry, wet, 48.85, 53.00, ["E2", "B2", "G3", "F#4"], level=0.132, brightness=0.50, fade_in_s=0.65, fade_out_s=0.75)
    add_analog_pad_chord(dry, wet, 52.20, 56.75, ["G2", "D3", "B3", "F#4"], level=0.145, brightness=0.62, fade_in_s=0.65, fade_out_s=0.65)

    # Smooth slowdown into spotlight (49.0-50.5s), calm slow ticks (50.5-55.0s), smooth pick-up (55.0-56.5s)
    sp1_ticks = (
        exp_glide_times(49.00, 50.50, 5.2, 1.25)
        + [(50.55 + k * 0.85, 0.5) for k in range(5)]  # 50.55 .. 53.95s
        + exp_glide_times(54.85, 56.48, 1.35, 5.0)
    )
    for k_t, (tt, _) in enumerate(sp1_ticks):
        add_clock_tick(dry, wet, tt, note="E5" if k_t % 2 == 0 else "B5", level=0.036, decay_ms=58.0, pan=-0.16 if k_t % 2 == 0 else 0.16, wet_send=0.28)

    add_piano_chord(dry, wet, 49.40, ["E2", "B2", "G3", "B3"], vel=0.50, dur_s=2.6, strum_s=0.036, brightness=0.86, wet_send=0.42)
    add_piano_note(dry, wet, 50.45, "F#4", vel=0.44, dur_s=1.2, brightness=0.88, wet_send=0.42)
    add_piano_note(dry, wet, 51.45, "G4", vel=0.46, dur_s=1.2, brightness=0.90, wet_send=0.42)

    # EXACT CUE AT 52.50s: S2 TAGE-SC-L Override crystalline chime sparkle!
    add_piano_chord(dry, wet, 52.50, ["G2", "D3", "B3", "F#4"], vel=0.54, dur_s=2.4, strum_s=0.028, brightness=1.02, wet_send=0.44)
    add_crystalline_chime(dry, wet, 52.50, "F#5", level=0.088, dur_s=1.85, pan=-0.22, wet_send=0.56)
    add_crystalline_chime(dry, wet, 52.74, "B5",  level=0.084, dur_s=1.90, pan=0.05,  wet_send=0.58)
    add_crystalline_chime(dry, wet, 53.00, "E6",  level=0.076, dur_s=2.05, pan=0.28,  wet_send=0.60)
    add_piano_note(dry, wet, 53.75, "D5", vel=0.46, dur_s=1.3, brightness=0.96, wet_send=0.42)
    add_piano_note(dry, wet, 54.70, "E5", vel=0.48, dur_s=1.1, brightness=0.98, wet_send=0.40)
    add_piano_note(dry, wet, 55.60, "F#5", vel=0.50, dur_s=0.9, brightness=1.02, wet_send=0.38)

    # =========================================================================
    # CRUISE BRIDGE 1 (56.5 – 61.5s): Mid-Speed Full-Pipeline Cruise
    # =========================================================================
    add_cruise_bridge(
        dry, wet, 56.50, 61.50,
        chords=[
            (56.50, 59.00, ["C2", "G2", "E3", "B3"], ["C4", "G4", "D5", "E5", "G5", "B4"]),
            (59.00, 61.50, ["D2", "A2", "F#3", "D4"], ["D4", "A4", "E5", "F#5", "A5", "D5"]),
        ],
        rate_hz=5.2, vel_base=0.53, pad_level=0.145, brightness=0.72, sub_level=0.062, tick_level=0.038,
    )

    # =========================================================================
    # SPOTLIGHT 2 (61.5 – 69.0s): 2-Wide Rename Breaking WAW (P33 / P38)
    # Paired two-voice felt-piano harmony unlocking parallel execution
    # =========================================================================
    add_analog_pad_chord(dry, wet, 61.30, 65.40, ["C2", "G2", "E3", "B3"], level=0.142, brightness=0.56, fade_in_s=0.65, fade_out_s=0.75)
    add_analog_pad_chord(dry, wet, 64.70, 69.25, ["D2", "A2", "F#3", "B3"], level=0.148, brightness=0.64, fade_in_s=0.70, fade_out_s=0.65)

    for t_pair in [61.75, 63.15, 64.55, 65.95, 67.35, 68.30]:
        add_clock_tick(dry, wet, t_pair, note="E5", level=0.040, decay_ms=54.0, pan=-0.20, wet_send=0.26)
        add_clock_tick(dry, wet, t_pair + 0.22, note="B5", level=0.032, decay_ms=48.0, pan=0.20, wet_send=0.26)

    rename_pairs = [
        (61.75, "C2", "E4",  "G4",  0.52, 1.40),
        (62.65, None, "G4",  "B4",  0.50, 1.10),
        (63.55, "G2", "B4",  "E5",  0.54, 1.30),
        (64.50, None, "A4",  "D5",  0.52, 1.15),
        (65.40, "D2", "F#4", "A4",  0.55, 1.40),
        (66.35, None, "B4",  "E5",  0.55, 1.15),
        (67.30, "E2", "D5",  "F#5", 0.56, 1.25),
        (68.25, None, "E5",  "G5",  0.54, 0.90),
    ]
    for t_p, bass_p, v1, v2, vel_p, dur_p in rename_pairs:
        if bass_p is not None:
            add_piano_note(dry, wet, t_p, bass_p, vel=vel_p * 0.90, dur_s=dur_p + 0.35, brightness=0.82, pan=-0.05, wet_send=0.38)
        # Voice 1 (P33) left, Voice 2 (P38) right — 22 ms twin stereo pairing!
        add_piano_note(dry, wet, t_p, v1, vel=vel_p, dur_s=dur_p, brightness=0.98, pan=-0.24, wet_send=0.38)
        add_piano_note(dry, wet, t_p + 0.022, v2, vel=vel_p * 0.96, dur_s=dur_p, brightness=1.04, pan=0.24, wet_send=0.38)

    # =========================================================================
    # CRUISE BRIDGE 2 (69.0 – 74.0s): Mid-Speed Cruise Bridge
    # =========================================================================
    add_cruise_bridge(
        dry, wet, 69.00, 74.00,
        chords=[
            (69.00, 71.50, ["G2", "D3", "B3", "F#4"], ["G4", "D5", "A5", "B5", "F#5", "D5"]),
            (71.50, 74.00, ["A2", "E3", "C4", "G4"],  ["A4", "E5", "B5", "C5", "G5", "E5"]),
        ],
        rate_hz=5.5, vel_base=0.55, pad_level=0.152, brightness=0.75, sub_level=0.065, tick_level=0.040,
    )

    # =========================================================================
    # SPOTLIGHT 3 (74.0 – 84.5s): L1 D$ Cache Miss (MSHR 12c) + OoO Overtake (3D Cutaway)
    # 74-80s: Suspended waiting chord (Esus4/Em11) overlaid with nimble bright overtake motif
    # 82.0s:  Bright radiant harmonic resolution when MSHR cache refill completes!
    # =========================================================================
    # Suspended waiting pad (74.0 - 81.8s) -> resolves radiantly into Gmaj7 / Dadd9 at 82.0s!
    add_analog_pad_chord(dry, wet, 73.85, 78.20, ["E2", "B2", "A3", "D4", "G4"], level=0.158, brightness=0.64, fade_in_s=0.65, fade_out_s=0.80)
    add_analog_pad_chord(dry, wet, 77.40, 82.10, ["E2", "C3", "G3", "D4", "F#4"], level=0.165, brightness=0.72, fade_in_s=0.75, fade_out_s=0.45)
    add_analog_pad_chord(dry, wet, 81.85, 84.75, ["G2", "D3", "B3", "F#4", "A4"], level=0.180, brightness=0.88, fade_in_s=0.35, fade_out_s=0.55)

    add_sub_bloom(dry, wet, 74.10, 81.80, "E2", level=0.072, fade_in_s=0.70, fade_out_s=0.40)
    add_sub_bloom(dry, wet, 81.95, 84.60, "G2", level=0.082, fade_in_s=0.25, fade_out_s=0.40)

    # Slow suspended waiting bass pedal chords (representing stalled LW in MSHR!)
    add_piano_chord(dry, wet, 74.15, ["E2", "B2", "A3", "D4"], vel=0.54, dur_s=2.8, strum_s=0.032, brightness=0.80, wet_send=0.42)
    add_piano_chord(dry, wet, 77.15, ["E2", "C3", "A3", "D4"], vel=0.54, dur_s=2.8, strum_s=0.030, brightness=0.82, wet_send=0.42)
    add_piano_chord(dry, wet, 80.00, ["E2", "B2", "A3", "E4"], vel=0.56, dur_s=2.0, strum_s=0.026, brightness=0.88, wet_send=0.42)

    # Nimble, bright upper-register OoO overtake motif dancing ahead of the stalled load!
    overtake_v2 = [
        (74.40, "E5", 0.54), (74.88, "G5", 0.55), (75.34, "F#5", 0.57), (75.78, "B5", 0.60),
        (76.20, "A5", 0.58), (76.60, "G5", 0.56), (76.98, "B5", 0.62), (77.36, "D6", 0.64),
        (77.72, "B5", 0.60), (78.08, "A5", 0.58), (78.44, "G5", 0.60), (78.80, "B5", 0.63),
        (79.16, "E6", 0.64), (79.52, "D6", 0.62), (79.88, "B5", 0.62), (80.24, "A5", 0.60),
        (80.60, "B5", 0.62), (80.96, "D6", 0.64), (81.32, "E6", 0.65), (81.66, "F#6", 0.64),
    ]
    for idx_o, (to, no, vo) in enumerate(overtake_v2):
        add_piano_note(
            dry, wet, to, no, vel=vo, dur_s=0.68, brightness=1.14,
            pan=-0.24 + 0.48 * ((idx_o % 4) / 3.0), wet_send=0.38, attack_ms=8.8,
        )
        add_clock_tick(
            dry, wet, to,
            note="B5" if idx_o % 2 == 0 else "F#6",
            level=0.042, decay_ms=44.0,
            pan=0.22 if idx_o % 2 == 0 else -0.22, wet_send=0.24,
        )

    # Airy 3D metal CDB wakeup cutaway shimmer (76.4 - 80.4s)
    add_analog_pad_chord(dry, wet, 76.40, 80.50, ["B4", "E5", "F#5"], level=0.068, brightness=0.95, fade_in_s=0.65, fade_out_s=0.70, wet_send=0.60)
    for ts, ns, ps in [(76.60, "B5", -0.30), (77.05, "E6", 0.28), (77.65, "F#6", -0.18), (78.55, "D6", 0.26), (79.25, "E6", -0.22), (79.90, "B5", 0.18)]:
        add_crystalline_chime(dry, wet, ts, ns, level=0.072, dur_s=1.55, pan=ps, wet_send=0.56)

    # EXACT CUE AT 82.00s: MSHR Cache Refill Complete — bright radiant harmonic resolution!
    add_piano_chord(dry, wet, 82.00, ["G2", "D3", "B3", "F#4", "B4", "D5"], vel=0.66, dur_s=2.3, strum_s=0.022, brightness=1.18, wet_send=0.44)
    add_crystalline_chime(dry, wet, 82.00, "D6",  level=0.086, dur_s=1.80, pan=-0.20, wet_send=0.56)
    add_crystalline_chime(dry, wet, 82.22, "F#6", level=0.084, dur_s=1.85, pan=0.06,  wet_send=0.58)
    add_crystalline_chime(dry, wet, 82.46, "G6",  level=0.078, dur_s=1.95, pan=0.26,  wet_send=0.60)
    add_piano_note(dry, wet, 82.85, "B5", vel=0.60, dur_s=0.95, brightness=1.16, pan=-0.10, wet_send=0.40)
    add_piano_note(dry, wet, 83.40, "D6", vel=0.62, dur_s=0.95, brightness=1.18, pan=0.14, wet_send=0.40)
    add_piano_note(dry, wet, 83.95, "E6", vel=0.60, dur_s=0.75, brightness=1.16, pan=0.00, wet_send=0.38)

    # =========================================================================
    # ENERGETIC CRUISE BUILD (84.5 – 89.5s): Tight kinetic build right up to flush cliff
    # =========================================================================
    add_analog_pad_chord(dry, wet, 84.40, 87.20, ["E2", "B2", "G3", "D4", "F#4"], level=0.168, brightness=0.80, fade_in_s=0.35, fade_out_s=0.50)
    add_analog_pad_chord(dry, wet, 86.80, 89.42, ["C2", "G2", "E3", "B3", "F#4"], level=0.175, brightness=0.84, fade_in_s=0.45, fade_out_s=0.12)
    add_sub_bloom(dry, wet, 84.55, 89.38, "E2", level=0.078, fade_in_s=0.30, fade_out_s=0.14)

    build_pulses = exp_glide_times(84.50, 89.35, f0=5.6, f1=6.8)
    build_pool = ["E4", "B4", "G5", "F#5", "B5", "D6", "G5", "E5"]
    for idx_b, (tb, u) in enumerate(build_pulses):
        accent = 1.16 if (idx_b % 4 == 0) else 0.86
        add_clock_tick(
            dry, wet, tb,
            note="B5" if idx_b % 2 == 0 else "F#6",
            level=0.044 * accent,
            decay_ms=38.0,
            pan=-0.22 + 0.44 * ((idx_b % 4) / 3.0),
            wet_send=0.22,
        )
        add_piano_note(
            dry, wet, tb, build_pool[idx_b % len(build_pool)],
            vel=(0.56 + 0.08 * u) * accent,
            dur_s=min(0.42, max(0.10, 89.44 - tb)),
            brightness=1.12 + 0.06 * u,
            pan=-0.22 + 0.44 * ((idx_b % 5) / 4.0),
            wet_send=0.32,
            attack_ms=8.5,
        )
        if idx_b in (0, 8, 16, 24):
            bn = ["E2", "C2", "D2", "G2"][idx_b // 8]
            add_piano_note(dry, wet, tb, bn, vel=0.58, dur_s=min(1.1, max(0.18, 89.44 - tb)), brightness=0.84, wet_send=0.30)

    # =========================================================================
    # SPOTLIGHT 4a (89.5 – 96.5s): MISPREDICT FLUSH — SOMBER CRIMSON ALERT!
    # 89.5s: Sudden muted low dissonant minor bass drop (E2 + F2 + B2), rhythm cuts out!
    # 91.0 - 95.5s: Sparse cavernous quiet breath (>= 10 dB RMS drop & dark cold centroid!)
    # =========================================================================
    add_piano_note(dry, wet, 89.50, "E2", vel=0.48, dur_s=1.85, brightness=0.38, muted=True, pan=-0.10, wet_send=0.58, attack_ms=17.0)
    add_piano_note(dry, wet, 89.51, "F2", vel=0.35, dur_s=1.65, brightness=0.32, muted=True, pan=0.14,  wet_send=0.60, attack_ms=18.0)
    add_piano_note(dry, wet, 89.53, "B2", vel=0.38, dur_s=1.75, brightness=0.36, muted=True, pan=-0.04, wet_send=0.58, attack_ms=18.0)
    add_sub_bloom(dry, wet, 89.50, 91.05, "E1", level=0.058, fade_in_s=0.08, fade_out_s=1.15)

    # Cold, hollow, ultra-quiet dark minor whisper across 90.2 - 96.3s (cavernous empty void!)
    add_analog_pad_chord(dry, wet, 90.20, 96.35, ["E2", "B2", "F3"], level=0.030, brightness=0.12, fade_in_s=0.65, fade_out_s=0.80, wet_send=0.56)
    # Solitary quiet distant muted sighs inside 91.0 - 95.5s
    add_piano_note(dry, wet, 92.15, "C4", vel=0.15, dur_s=1.45, brightness=0.40, muted=True, pan=-0.18, wet_send=0.62, attack_ms=18.0)
    add_piano_note(dry, wet, 93.90, "B3", vel=0.13, dur_s=1.40, brightness=0.36, muted=True, pan=0.16,  wet_send=0.62, attack_ms=18.0)

    # =========================================================================
    # SPOTLIGHT 4b (96.5 – 100.0s): TAGE-SC-L Train Recovery!
    # 96.5s: Crisp uplifting high-register felt-piano chime (B4 -> E5 -> F#5) restoring warmth!
    # =========================================================================
    add_analog_pad_chord(dry, wet, 96.30, 100.25, ["E2", "B2", "G3", "D4", "F#4"], level=0.160, brightness=0.72, fade_in_s=0.75, fade_out_s=0.55)
    add_sub_bloom(dry, wet, 96.50, 100.05, "G2", level=0.072, fade_in_s=0.55, fade_out_s=0.45)

    # Iconic ice-breaking high chime: B4 -> E5 -> F#5
    add_piano_note(dry, wet, 96.50, "B4",  vel=0.64, dur_s=1.35, brightness=1.20, pan=-0.16, wet_send=0.46, attack_ms=8.5)
    add_crystalline_chime(dry, wet, 96.50, "B5",  level=0.078, dur_s=1.55, pan=-0.20, wet_send=0.52)
    add_piano_note(dry, wet, 96.80, "E5",  vel=0.68, dur_s=1.45, brightness=1.22, pan=0.04,  wet_send=0.46, attack_ms=8.5)
    add_crystalline_chime(dry, wet, 96.80, "E6",  level=0.080, dur_s=1.65, pan=0.06,  wet_send=0.54)
    add_piano_note(dry, wet, 97.10, "F#5", vel=0.72, dur_s=1.65, brightness=1.24, pan=0.22,  wet_send=0.48, attack_ms=8.5)
    add_crystalline_chime(dry, wet, 97.10, "F#6", level=0.074, dur_s=1.75, pan=0.24,  wet_send=0.56)

    # Warmth rushes back with Gmaj7 -> Am9 & returning heartbeat ticks
    add_piano_chord(dry, wet, 97.50, ["G2", "D3", "B3", "F#4", "G4"], vel=0.60, dur_s=1.45, strum_s=0.026, brightness=1.06, wet_send=0.40)
    add_piano_note(dry, wet, 98.15, "B4", vel=0.54, dur_s=0.90, brightness=1.08, wet_send=0.38)
    add_piano_chord(dry, wet, 98.75, ["A2", "E3", "C4", "G4", "B4"], vel=0.62, dur_s=1.35, strum_s=0.024, brightness=1.08, wet_send=0.38)
    add_piano_note(dry, wet, 99.45, "D5", vel=0.58, dur_s=0.75, brightness=1.10, wet_send=0.38)
    for t_rec in [97.50, 98.12, 98.70, 99.20, 99.62]:
        add_clock_tick(dry, wet, t_rec, note="E5", level=0.045, decay_ms=48.0, pan=0.14, wet_send=0.26)

    # =========================================================================
    # CRUISE SURGE (100.0 – 103.5s): Mid-Speed Cruise Surge into ROB Burst
    # =========================================================================
    add_cruise_bridge(
        dry, wet, 100.00, 103.50,
        chords=[
            (100.00, 101.75, ["E2", "B2", "G3", "F#4"], ["E4", "B4", "F#5", "G5", "B5", "E5"]),
            (101.75, 103.50, ["B1", "F#2", "D3", "A3"], ["D4", "A4", "F#5", "A5", "B5", "F#5"]),
        ],
        rate_hz=5.8, vel_base=0.58, pad_level=0.162, brightness=0.80, sub_level=0.072, tick_level=0.044,
    )

    # =========================================================================
    # SPOTLIGHT 5 (103.5 – 108.0s): 32-ROB 2-Wide Pair Commit Burst (IPC -> 1.986)
    # Crisp orderly paired resolving cadence: Cmaj7 -> D -> Gmaj7
    # =========================================================================
    rob_cadence = [
        (103.50, 105.00, ["C2", "G2", "E3", "B3"], ["C2", "G2", "E3", "B3", "E4", "G4"], [("E5", "G5"), ("F#5", "A5")]),
        (105.00, 106.50, ["D2", "A2", "F#3", "D4"], ["D2", "A2", "F#3", "A3", "D4", "F#4"], [("G5", "B5"), ("A5", "D6")]),
        (106.50, 108.00, ["G2", "D3", "B3", "F#4"], ["G2", "D3", "B3", "D4", "F#4", "B4"], [("B5", "D6"), ("D6", "F#6")]),
    ]
    for idx_cad, (t0, t1, pad_n, ch_n, pair_hits) in enumerate(rob_cadence):
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.25, pad_n, level=0.172 + 0.010 * idx_cad, brightness=0.76 + 0.05 * idx_cad, fade_in_s=0.35, fade_out_s=0.40)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.078, fade_in_s=0.25, fade_out_s=0.25)
        add_piano_chord(dry, wet, t0, ch_n, vel=0.64 + 0.025 * idx_cad, dur_s=1.50, strum_s=0.022, brightness=1.10, wet_send=0.38)
        add_crystalline_chime(dry, wet, t0 + 0.02, ["G5", "A5", "B5"][idx_cad], level=0.068, dur_s=1.35, pan=-0.15 + 0.15 * idx_cad, wet_send=0.48)

        for p_idx, (n_a, n_b) in enumerate(pair_hits):
            t_hit = t0 + 0.38 + p_idx * 0.72
            add_piano_note(dry, wet, t_hit, n_a, vel=0.60, dur_s=0.72, brightness=1.12, pan=-0.20, wet_send=0.36, attack_ms=8.8)
            add_piano_note(dry, wet, t_hit + 0.014, n_b, vel=0.62, dur_s=0.72, brightness=1.14, pan=0.20, wet_send=0.36, attack_ms=8.8)
            add_clock_tick(dry, wet, t_hit, note="B5", level=0.052, decay_ms=44.0, pan=-0.18, wet_send=0.24)
            add_clock_tick(dry, wet, t_hit + 0.12, note="E6", level=0.044, decay_ms=40.0, pan=0.18, wet_send=0.24)

    # =========================================================================
    # SEG 4 (108.0 – 125.0s): Exponential Ramp + Sv32 TLB (2.79x) + BusyBox Boot
    # =========================================================================

    # --- Seg 4a (108.0 – 115.5s): Smooth Exponential Acceleration (100ns -> 10us) ---
    seg4a_chords = [
        (108.00, 109.88, ["E2", "B2", "G3", "D4", "F#4"], ["E4", "B4", "F#5", "G5", "B5", "E5"]),
        (109.88, 111.75, ["C2", "G2", "E3", "B3", "D4"],  ["C4", "G4", "D5", "E5", "G5", "B5"]),
        (111.75, 113.63, ["G2", "D3", "B3", "F#4", "A4"], ["G4", "D5", "A5", "B5", "D6", "A5"]),
        (113.63, 115.50, ["D2", "A2", "F#3", "E4", "A4"], ["D4", "A4", "E5", "F#5", "A5", "D6"]),
    ]
    for idx_a, (t0, t1, pad_n, _) in enumerate(seg4a_chords):
        prog = idx_a / 3.0
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.30, pad_n, level=0.180 + 0.036 * prog, brightness=0.78 + 0.16 * prog, fade_in_s=0.40, fade_out_s=0.45)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.088 + 0.018 * prog, fade_in_s=0.25, fade_out_s=0.25)
        add_piano_chord(dry, wet, t0, pad_n[:4], vel=0.64 + 0.04 * prog, dur_s=1.80, strum_s=0.018, brightness=1.10 + 0.08 * prog, wet_send=0.34)

    exp_pulses = exp_glide_times(108.00, 115.48, f0=2.8, f1=11.4)
    for k_p, (t_tick, u) in enumerate(exp_pulses):
        tick_lvl = (0.056 * (1.0 - 0.36 * u)) * (1.18 if k_p % 4 == 0 else 0.85)
        add_clock_tick(
            dry, wet, t_tick,
            note="B5" if k_p % 3 == 0 else ("E6" if k_p % 3 == 1 else "F#6"),
            level=tick_lvl,
            decay_ms=max(26.0, 50.0 - 22.0 * u),
            pan=-0.26 + 0.52 * ((k_p % 4) / 3.0),
            wet_send=0.22,
        )
        if (u < 0.52) or (k_p % 2 == 0):
            seg_i = min(3, int((t_tick - 108.0) / 1.875))
            pool = seg4a_chords[seg_i][3]
            add_piano_note(
                dry, wet, t_tick, pool[k_p % len(pool)],
                vel=0.53 + 0.10 * u,
                dur_s=max(0.28, 0.60 - 0.28 * u),
                brightness=1.10 + 0.12 * u,
                pan=-0.24 + 0.48 * ((k_p % 5) / 4.0),
                wet_send=0.34,
                attack_ms=8.5,
            )

    # --- Seg 4b (115.5 – 120.5s): Sv32 TLB 2.79x Boost — Brightest Lydian Peak! ---
    lydian_chords = [
        (115.50, 116.75, ["G2", "D3", "B3", "F#4", "A4"], ["G2", "D3", "B3", "F#4", "B4", "D5"]),
        (116.75, 118.00, ["G2", "E3", "A3", "C#4", "A4"], ["G2", "E3", "A3", "C#4", "E4", "A4"]),  # Radiant G Lydian #4!
        (118.00, 119.25, ["C2", "G2", "E3", "B3", "F#4"], ["C2", "G2", "E3", "B3", "F#4", "G4"]),  # Cmaj7#11 shimmer
        (119.25, 120.50, ["D2", "A2", "F#3", "E4", "A4"], ["D2", "A2", "F#3", "A3", "E4", "F#4"]),
    ]
    for t0, t1, pad_n, ch_n in lydian_chords:
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.30, pad_n, level=0.228, brightness=0.98, fade_in_s=0.35, fade_out_s=0.45)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.106, fade_in_s=0.25, fade_out_s=0.25)
        add_piano_chord(dry, wet, t0, ch_n, vel=0.73, dur_s=1.35, strum_s=0.020, brightness=1.22, wet_send=0.38)

    lydian_melody = [
        (115.50, "B5", 0.70, 0.55), (115.92, "D6", 0.68, 0.50), (116.34, "F#6", 0.72, 0.55),
        (116.75, "E6", 0.74, 0.60), (117.16, "C#6", 0.72, 0.55), (117.58, "E6", 0.70, 0.55),
        (118.00, "F#6", 0.74, 0.60), (118.42, "E6", 0.68, 0.50), (118.84, "D6", 0.68, 0.50),
        (119.25, "E6", 0.72, 0.55), (119.66, "F#6", 0.72, 0.55), (120.08, "A6", 0.66, 0.55),
    ]
    for idx_m, (tm, nm, vm, dm) in enumerate(lydian_melody):
        add_piano_note(dry, wet, tm, nm, vel=vm, dur_s=dm, brightness=1.24, pan=-0.18 + 0.36 * ((idx_m % 3) / 2.0), wet_send=0.40, attack_ms=8.5)
        if idx_m % 3 == 0:
            add_crystalline_chime(dry, wet, tm + 0.02, nm, level=0.070, dur_s=1.45, pan=0.24 if idx_m % 2 == 0 else -0.24, wet_send=0.52)

    t_p = 115.50
    pi = 0
    while t_p < 120.48:
        add_clock_tick(
            dry, wet, t_p,
            note="D6" if pi % 4 == 0 else ("A5" if pi % 2 == 0 else "F#6"),
            level=0.044 if pi % 4 == 0 else 0.028,
            decay_ms=34.0,
            pan=-0.24 + 0.48 * ((pi % 4) / 3.0),
            wet_send=0.22,
        )
        t_p += 0.125
        pi += 1

    # --- Seg 4c (120.5 – 125.0s): Linux 5.0 BusyBox '/ #' (0.95s Boot Chimes) ---
    boot_chords = [
        (120.50, 121.85, ["G2", "D3", "B3", "F#4"], ["G2", "D3", "B3", "D4", "G4", "B4"]),
        (121.85, 123.20, ["C2", "G2", "D3", "E3", "G3"], ["C2", "G2", "D3", "E4", "G4", "D5"]),
        (123.20, 124.95, ["D2", "A2", "E3", "F#3", "A3"], ["D2", "A2", "F#3", "A3", "E4", "F#4"]),
    ]
    for idx_b, (t0, t1, pad_n, ch_n) in enumerate(boot_chords):
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.35, pad_n, level=0.205 - 0.015 * idx_b, brightness=0.88 - 0.05 * idx_b, fade_in_s=0.35, fade_out_s=0.55)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.092 - 0.008 * idx_b, fade_in_s=0.25, fade_out_s=0.35)
        add_piano_chord(dry, wet, t0, ch_n, vel=0.67 - 0.02 * idx_b, dur_s=1.50, strum_s=0.024, brightness=1.16, wet_send=0.40)

    boot_bells = [
        (120.75, "G5",  "G6",  0.62, -0.20),
        (121.20, "B5",  None,  0.58,  0.14),
        (121.75, "D6",  "D6",  0.64, -0.10),
        (122.25, "E6",  "E6",  0.66,  0.22),
        (122.75, "D6",  None,  0.58, -0.14),
        (123.20, "B5",  "B5",  0.62,  0.00),
        (123.62, "D6",  "D6",  0.64,  0.18),
        (124.04, "F#6", "F#6", 0.64, -0.18),
        (124.42, "G6",  "G6",  0.56,  0.00),
    ]
    for tb, p_n, bell_n, vb, pb in boot_bells:
        add_piano_note(dry, wet, tb, p_n, vel=vb, dur_s=0.92, brightness=1.16, pan=pb, wet_send=0.42, attack_ms=9.0)
        if bell_n is not None:
            add_crystalline_chime(dry, wet, tb + 0.01, bell_n, level=0.072, dur_s=1.60, pan=-pb, wet_send=0.54)

    # Pulse smoothly decelerates and dissolves before Epilogue
    t_p = 120.50
    step = 0.14
    pi = 0
    while t_p < 124.45:
        fade_p = max(0.0, 1.0 - (t_p - 120.5) / 4.1)
        add_clock_tick(
            dry, wet, t_p,
            note="B5" if pi % 2 == 0 else "F#6",
            level=0.036 * fade_p,
            decay_ms=38.0 + 18.0 * (1.0 - fade_p),
            pan=-0.20 if pi % 2 == 0 else 0.20,
            wet_send=0.25,
        )
        t_p += step
        step *= 1.05
        pi += 1

    # =========================================================================
    # EPILOGUE (125.0 – 132.0s): Golden met5 ANTIGRAVITY Logo Finale
    # Noble Picardy Cadd9 -> Eadd9 sustained felt-piano finale fading to exact silence at 131.7-132.0s
    # =========================================================================
    add_analog_pad_chord(dry, wet, 124.80, 127.40, ["C2", "G2", "D3", "E3", "G3"], level=0.155, brightness=0.64, fade_in_s=0.60, fade_out_s=1.10, wet_send=0.48)
    add_analog_pad_chord(dry, wet, 126.45, 131.35, ["E2", "B2", "G#3", "B3", "F#4"], level=0.165, brightness=0.66, fade_in_s=1.00, fade_out_s=2.55, wet_send=0.52)

    add_sub_bloom(dry, wet, 125.00, 126.90, "C2", level=0.068, fade_in_s=0.40, fade_out_s=0.65)
    add_sub_bloom(dry, wet, 126.65, 130.75, "E2", level=0.078, fade_in_s=0.65, fade_out_s=2.05)

    # 125.00s: Luminous Cadd9
    add_piano_chord(dry, wet, 125.00, ["C2", "G2", "D3", "E3", "G3", "D4", "G4"], vel=0.58, dur_s=2.20, strum_s=0.036, brightness=0.96, wet_send=0.46)
    add_piano_note(dry, wet, 125.95, "F#4", vel=0.46, dur_s=1.15, brightness=0.94, wet_send=0.46)

    # 126.70s: Radiant Picardy E-major resolution -> Eadd9 (glowing like golden met5 logo!)
    add_piano_chord(
        dry, wet, 126.70,
        ["E2", "B2", "E3", "G#3", "B3", "F#4", "G#4", "B4", "E5"],
        vel=0.60, dur_s=3.70, strum_s=0.042, brightness=0.98, wet_send=0.52,
    )
    add_crystalline_chime(dry, wet, 126.98, "G#5", level=0.060, dur_s=2.55, pan=-0.16, wet_send=0.58)
    add_crystalline_chime(dry, wet, 127.30, "E6",  level=0.052, dur_s=2.60, pan=0.18,  wet_send=0.60)

    # Final tender high felt-piano echo floating cleanly into silence
    add_piano_note(dry, wet, 128.20, "F#5", vel=0.34, dur_s=2.05, brightness=0.88, pan=0.10, wet_send=0.54)
    add_piano_note(dry, wet, 128.90, "E5",  vel=0.30, dur_s=2.05, brightness=0.84, pan=0.00, wet_send=0.56)

    return full_dry, full_wet


# ---------------------------------------------------------------------------
# Mastering Chain: DC-Offset Removal, Smooth Soft Limiting, Exact Fades
# ---------------------------------------------------------------------------

def remove_dc_and_subsonic(stereo: np.ndarray) -> np.ndarray:
    """Zero-phase FFT high-pass (gentle taper 16-26 Hz) + exact mean removal."""
    n = stereo.shape[0]
    n_fft = 1 << (n - 1).bit_length()
    freqs = np.fft.rfftfreq(n_fft, d=1.0 / SR)

    hp = np.ones_like(freqs)
    hp[freqs <= 16.0] = 0.0
    trans = (freqs > 16.0) & (freqs < 26.0)
    hp[trans] = 0.5 * (1.0 - np.cos(math.pi * (freqs[trans] - 16.0) / 10.0))

    lp = np.ones_like(freqs)
    lp[freqs >= 20000.0] = 0.0
    trans_hi = (freqs > 16500.0) & (freqs < 20000.0)
    lp[trans_hi] = 0.5 * (1.0 + np.cos(math.pi * (freqs[trans_hi] - 16500.0) / 3500.0))

    filt = hp * lp
    out = np.empty_like(stereo)
    for ch in range(2):
        spec = np.fft.rfft(stereo[:, ch], n=n_fft) * filt
        sig = np.fft.irfft(spec, n=n_fft)[:n]
        sig -= float(np.mean(sig))
        out[:, ch] = sig
    return out


def master_audio(dry: np.ndarray, wet: np.ndarray) -> np.ndarray:
    """Combine dry + FDN reverb, clean DC, apply stereo-linked soft limiting near -1.50 dBFS."""
    reverb = apply_fdn_reverb(wet)
    mix = dry + reverb

    mix = remove_dc_and_subsonic(mix)

    # Smooth 35 ms start fade
    fade_in_n = int(round(0.035 * SR))
    fi_curve = 0.5 * (1.0 - np.cos(math.pi * np.arange(fade_in_n) / fade_in_n))
    mix[:fade_in_n, 0] *= fi_curve
    mix[:fade_in_n, 1] *= fi_curve

    # Graceful final fade-out from 136.00s to 138.70s, and exact digital silence 138.70s..139.00s
    fo_start = int(round((129.00 + INTRO_S) * SR))
    fo_end = int(round((131.70 + INTRO_S) * SR))
    fo_len = fo_end - fo_start
    u_fo = np.arange(fo_len, dtype=np.float64) / fo_len
    fo_curve = (0.5 * (1.0 + np.cos(math.pi * u_fo))) ** 1.35
    mix[fo_start:fo_end, 0] *= fo_curve
    mix[fo_start:fo_end, 1] *= fo_curve
    mix[fo_end:, :] = 0.0

    # Stereo-linked smooth soft-knee limiting calibrated strictly to -1.50 dBFS peak
    target_peak = 10.0 ** (-1.50 / 20.0)  # 0.841395 (< 0.88 strictly!)
    raw_peak = float(np.max(np.abs(mix)))
    if raw_peak > 1e-9:
        mix *= (target_peak * 1.06) / raw_peak

    thresh = 0.74
    ceiling = target_peak
    headroom = ceiling - thresh
    mag = np.maximum(np.abs(mix[:, 0]), np.abs(mix[:, 1]))
    over = mag > thresh
    gain = np.ones_like(mag)
    if np.any(over):
        excess = mag[over] - thresh
        limited = thresh + headroom * np.tanh(excess / headroom)
        gain[over] = limited / mag[over]
    mix[:, 0] *= gain
    mix[:, 1] *= gain

    final_peak = float(np.max(np.abs(mix)))
    if final_peak > 1e-9:
        mix *= target_peak / final_peak

    mix[0, :] = 0.0
    mix[fo_end:, :] = 0.0
    return mix


def write_wav_16bit(path: Path, stereo: np.ndarray) -> None:
    """Write stereo float64 [-1, 1] buffer to 16-bit PCM WAV with TPDF dither."""
    path.parent.mkdir(parents=True, exist_ok=True)
    dither = (RNG.uniform(-1.0, 1.0, size=stereo.shape) + RNG.uniform(-1.0, 1.0, size=stereo.shape)) * (0.5 / 32767.0)
    nonzero_mask = (np.abs(stereo[:, 0]) + np.abs(stereo[:, 1])) > 1e-8
    quant_in = stereo.copy()
    quant_in[nonzero_mask] += dither[nonzero_mask]

    pcm = np.clip(np.round(quant_in * 32767.0), -32767, 32767).astype("<i2")
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(CHANNELS)
        wf.setsampwidth(SAMPLE_WIDTH)
        wf.setframerate(SR)
        wf.writeframes(pcm.tobytes())


# ---------------------------------------------------------------------------
# Programmatic WAV Verification (139.000 s: 7.0s Gemini Intro + 132.0s v2 Main)
# ---------------------------------------------------------------------------

_MAIN_SEGMENTS_132: List[Tuple[str, float, float]] = [
    ("Prologue (3D Neon Split)",               0.0,  10.0),
    ("Seg 1a (3-Hero Arch + Silicon Drop)",   10.0,  15.0),
    ("Seg 1b (156.9M->0.9Hz Ritardando)",     15.0,  24.0),
    ("Seg 2 (Mode A ~0.9Hz Step Track)",      24.0,  44.0),
    ("Seg 3 Entry (Accel to Cruise)",         44.0,  49.0),
    ("Spot 1 (BPU Launch + 59.5s Chime)",     49.0,  56.5),
    ("Cruise Bridge 1",                       56.5,  61.5),
    ("Spot 2 (2W Rename WAW Twin Voices)",    61.5,  69.0),
    ("Cruise Bridge 2",                       69.0,  74.0),
    ("Spot 3 (D$ Miss + OoO + 89s Refill)",   74.0,  84.5),
    ("Energetic Cruise Build",                84.5,  89.5),
    ("Spot 4a (MISPRED FLUSH - SOMBER)",      89.5,  96.5),
    ("  └─ Cavernous Quiet Breath",           91.0,  95.5),
    ("Spot 4b (103.5s TAGE Recovery)",        96.5, 100.0),
    ("Cruise Surge",                         100.0, 103.5),
    ("Spot 5 (32-ROB 2W Pair Commit)",       103.5, 108.0),
    ("Seg 4a (Exp Accel 100ns->10us)",       108.0, 115.5),
    ("Seg 4b (Sv32 TLB 2.79x Lydian Peak)",  115.5, 120.5),
    ("Seg 4c (BusyBox / # 0.95s Chimes)",    120.5, 125.0),
    ("Epilogue (Cadd9 -> Eadd9 Finale)",     125.0, 132.0),
    ("  └─ Final Complete Silence",          131.7, 132.0),
]

SEGMENTS: List[Tuple[str, float, float]] = [
    ("Intro-a (0.0-2.2s Spark Ignition)",      0.0,   2.2),
    ("Intro-b (2.2-4.6s GEMINI Lockup)",       2.2,   4.6),
    ("Intro-c (4.6-7.0s Comet + 6.4s Lock)",   4.6,   7.0),
] + [(lbl, t0 + INTRO_S, t1 + INTRO_S) for (lbl, t0, t1) in _MAIN_SEGMENTS_132]


def verify_wav(path: Path) -> bool:
    """Read back WAV file and verify duration, format, peak, DC, clicks, and 139s dynamics."""
    with wave.open(str(path), "rb") as wf:
        ch = wf.getnchannels()
        sw = wf.getsampwidth()
        sr = wf.getframerate()
        nframes = wf.getnframes()
        raw = wf.readframes(nframes)

    data = np.frombuffer(raw, dtype="<i2").reshape(-1, ch).astype(np.float64) / 32768.0
    dur = nframes / sr
    peak_lin = float(np.max(np.abs(data)))
    peak_db = 20.0 * math.log10(max(peak_lin, 1e-12))
    dc_l = float(np.mean(data[:, 0]))
    dc_r = float(np.mean(data[:, 1]))
    clipped = int(np.sum(np.abs(data) >= 0.9999))
    max_dx = float(np.max(np.abs(np.diff(data, axis=0))))

    print(f"=== WAV Verification (v2 139s = 7s Gemini Intro + 132s Main): {path.relative_to(ROOT)} ===")
    print(f"  Format   : {sr} Hz, {sw * 8}-bit PCM, {ch} ch")
    print(f"  Frames   : {nframes:,} (exact duration = {dur:.6f} s)")
    print(f"  Peak     : {peak_lin:.5f} ({peak_db:.2f} dBFS), clipped samples = {clipped}")
    print(f"  DC Offset: L={dc_l:+.2e}, R={dc_r:+.2e} | Max |dx|={max_dx:.4f}")
    print("  Segment RMS / Peak / Spectral Centroid / Stereo Corr Profile:")

    seg_rms: Dict[str, float] = {}
    seg_cent: Dict[str, float] = {}
    for label, t0, t1 in SEGMENTS:
        i0 = int(round(t0 * sr))
        i1 = int(round(t1 * sr))
        sl = data[i0:i1]
        rms = math.sqrt(float(np.mean(sl ** 2)))
        pk = float(np.max(np.abs(sl)))
        rms_db = 20.0 * math.log10(max(rms, 1e-12))
        pk_db = 20.0 * math.log10(max(pk, 1e-12))
        l_ch, r_ch = sl[:, 0], sl[:, 1]
        corr = float(np.dot(l_ch, r_ch) / (np.linalg.norm(l_ch) * np.linalg.norm(r_ch) + 1e-12))
        mono = 0.5 * (l_ch + r_ch)
        spec = np.abs(np.fft.rfft(mono)) ** 2
        freqs = np.fft.rfftfreq(len(mono), 1.0 / sr)
        cent = float(np.sum(freqs * spec) / (np.sum(spec) + 1e-18)) if rms > 1e-8 else 0.0
        seg_rms[label] = rms_db
        seg_cent[label] = cent
        print(
            f"    [{t0:5.1f}s – {t1:5.1f}s] {label:<36s} "
            f"RMS={rms_db:7.2f} dBFS  Peak={pk_db:7.2f} dBFS  Cent={cent:5.1f}Hz  Corr={corr:+.2f}"
        )

    # Seamless 6.4s lock-in -> 7.0s Prologue handoff check (zero silence gap across 6.7-7.3s)
    bridge_sl = data[int(round(6.7 * sr)) : int(round(7.3 * sr))]
    bridge_rms_db = 20.0 * math.log10(max(math.sqrt(float(np.mean(bridge_sl ** 2))), 1e-12))

    rms_intro_b = seg_rms["Intro-b (2.2-4.6s GEMINI Lockup)"]
    rms_sp3 = seg_rms["Spot 3 (D$ Miss + OoO + 89s Refill)"]
    rms_bld = seg_rms["Energetic Cruise Build"]
    rms_flush = seg_rms["Spot 4a (MISPRED FLUSH - SOMBER)"]
    rms_breath = seg_rms["  └─ Cavernous Quiet Breath"]
    rms_rec = seg_rms["Spot 4b (103.5s TAGE Recovery)"]
    rms_rob = seg_rms["Spot 5 (32-ROB 2W Pair Commit)"]
    rms_end = seg_rms["  └─ Final Complete Silence"]

    cent_flush = seg_cent["Spot 4a (MISPRED FLUSH - SOMBER)"]
    cent_rec = seg_cent["Spot 4b (103.5s TAGE Recovery)"]

    drop_vs_sp3 = rms_sp3 - rms_flush
    drop_vs_bld = rms_bld - rms_flush
    drop_vs_rob = rms_rob - rms_flush

    ok = True
    checks = [
        ("Exact frame count (6,129,900 = 139.000 s)", nframes == N_SAMPLES),
        ("Exact sample rate (44100 Hz)", sr == SR),
        ("Stereo 16-bit PCM", ch == 2 and sw == 2),
        ("Peak < 0.88 & zero clipping", peak_lin < 0.88 and clipped == 0),
        ("Peak near -1.50 dBFS (-2.0..-1.1)", -2.0 <= peak_db <= -1.1),
        ("Clean DC offset (< 1e-4)", abs(dc_l) < 1e-4 and abs(dc_r) < 1e-4),
        (f"Zero-click smoothness (max |dx| < 0.18, got {max_dx:.4f})", max_dx < 0.18),
        (f"Gemini Lockup (2.2-4.6s) luminous & balanced (-22..-14 dBFS, got {rms_intro_b:.2f} dBFS)", -22.0 <= rms_intro_b <= -14.0),
        (f"Seamless 6.7-7.3s Intro->Prologue bridge (no gap, > -25 dBFS, got {bridge_rms_db:.2f} dBFS)", bridge_rms_db > -25.0),
        (f"Somber flush (96.5-103.5s) quieter than Spot 3 (81-91.5s) by >= 9.5 dB (got {drop_vs_sp3:.2f} dB)", drop_vs_sp3 >= 9.5),
        (f"Somber flush (96.5-103.5s) quieter than Build (91.5-96.5s) by >= 10 dB (got {drop_vs_bld:.2f} dB)", drop_vs_bld >= 10.0),
        (f"Somber flush (96.5-103.5s) quieter than ROB (110.5-115s) by >= 10 dB (got {drop_vs_rob:.2f} dB)", drop_vs_rob >= 10.0),
        (f"Cavernous breath (98-102.5s) hushed (< -28 dBFS, got {rms_breath:.2f} dBFS)", rms_breath < -28.0),
        (f"Somber flush dark centroid (< 140 Hz, got {cent_flush:.1f} Hz) vs bright recovery (> 320 Hz, got {cent_rec:.1f} Hz)", cent_flush < 140.0 and cent_rec > 320.0),
        (f"Final silence (138.7-139.0s) complete (< -90 dBFS, got {rms_end:.2f} dBFS)", rms_end < -90.0),
    ]
    print("  Gate Checks:")
    for desc, passed in checks:
        mark = "PASS" if passed else "FAIL"
        print(f"    [{mark}] {desc}")
        if not passed:
            ok = False
    return ok


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Synthesize CoreKernel-O2 139s v2 showcase soundtrack.")
    parser.add_argument("-o", "--output", type=Path, default=DEFAULT_OUT, help="Output stereo WAV path.")
    parser.add_argument("--no-verify", action="store_true", help="Skip readback verification.")
    args = parser.parse_args(argv)

    out_path = args.output.resolve() if args.output.is_absolute() else (ROOT / args.output).resolve()
    dry, wet = compose_score()
    mastered = master_audio(dry, wet)
    write_wav_16bit(out_path, mastered)
    print(f"Wrote {out_path.relative_to(ROOT)} ({out_path.stat().st_size:,} bytes)")

    if not args.no_verify:
        if not verify_wav(out_path):
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
