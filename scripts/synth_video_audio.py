#!/usr/bin/env python3
"""Cinematic minimalist soundtrack synthesizer for CoreKernel-O2's 90.00s 3D showcase.

Synthesizes a 44.1 kHz, 16-bit PCM stereo WAV track (exact 90.000 s = 3,969,000 frames)
using pure Python + NumPy + standard library `wave` (zero external DAW/synth dependencies):
  - Physical-feeling felt piano (inharmonic partials, 8-18 ms wool-felt hammer attack,
    two-stage string decay, stereo trichord micro-detuning, subtle keybed thump)
  - Warm analog pad ensemble (smoothly crossfaded chorus-detuned harmonic voices)
  - Subtle crystalline clock pulse, harmonic shimmers & luminous sub-bass blooms
  - 8-channel Hadamard Feedback Delay Network (FDN) studio hall reverb via exact FFT convolution
  - DC-offset removal, stereo-linked soft-knee limiting near -1.5 dBFS, and 30+ ms fades

Aligned strictly to `docs/video/corekernel_o2_storyboard.md`.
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
DURATION_S = 90.0
N_SAMPLES = int(round(SR * DURATION_S))  # Exact 3,969,000 frames
CHANNELS = 2
SAMPLE_WIDTH = 2  # 16-bit PCM

# Deterministic RNG for organic felt-hammer micro-texture & gentle humanization
RNG = np.random.default_rng(20260202)


# ---------------------------------------------------------------------------
# Musical Pitch & Utility Helpers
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
    # Gentle realistic stretch (+0.8 cents/octave in extremes, 0 near A4)
    stretch_cents = 0.015 * ((midi - 69.0) ** 2) * (1.0 if midi >= 69.0 else -0.6)
    return 440.0 * (2.0 ** ((midi - 69.0 + stretch_cents / 100.0) / 12.0))


def equal_power_pan(pan: float) -> Tuple[float, float]:
    """Map pan in [-1, 1] to equal-power stereo (L, R) gains."""
    p = max(-1.0, min(1.0, pan))
    ang = (p + 1.0) * 0.25 * math.pi
    return math.cos(ang), math.sin(ang)


def mix_stereo(
    dry_buf: np.ndarray,
    wet_buf: np.ndarray,
    start_s: float,
    sig_l: np.ndarray,
    sig_r: np.ndarray,
    wet_send: float = 0.32,
) -> None:
    """Add stereo signal into dry and reverb-send buses with bounds clipping."""
    i0 = int(round(start_s * SR))
    n = len(sig_l)
    if i0 >= N_SAMPLES or i0 + n <= 0:
        return
    src_start = max(0, -i0)
    dst_start = max(0, i0)
    length = min(n - src_start, N_SAMPLES - dst_start)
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
    """Synthesize a warm, physical felt-piano note with stereo trichord detuning.

    Models:
      - Stiff-string inharmonicity: f_k = k * f0 * sqrt(1 + B * k^2)
      - Mellow wool-felt hammer attack (8-18 ms; slightly longer if muted)
      - Two-stage acoustic decay (prompt sound + warm aftersound)
      - Pitch- and harmonic-dependent damping (high partials roll off rapidly)
      - Stereo bichord/trichord micro-detuning for organic beating & stereo breadth
      - Subtle low-passed wool-felt hammer thump
    """
    vel = max(0.02, min(1.0, velocity))
    f0 = midi_to_hz(midi)

    # Natural pitch-dependent sustain duration (bass rings longer than treble)
    base_tau = 1.65 * (2.0 ** ((60.0 - midi) / 26.0))
    base_tau = max(0.42, min(4.2, base_tau))
    if muted:
        base_tau *= 0.85

    release_s = 0.55 if not muted else 0.90
    total_s = max(dur_s + release_s, 0.25)
    n = int(round(total_s * SR))
    t = np.arange(n, dtype=np.float64) / SR

    # Wool-felt hammer attack: 8-18 ms (softer notes & muted notes have gentler attack)
    if attack_ms is None:
        atk_ms = 16.5 - 7.5 * vel  # 9.0 ms at vel=1.0, 16.5 ms at vel=0.0
        if muted:
            atk_ms = 18.0
    else:
        atk_ms = attack_ms
    tau_atk = max(0.008, min(0.022, atk_ms * 1e-3))

    # Smooth S-curved / soft-exponential felt attack (zero click at t=0)
    atk_env = 1.0 - np.exp(-t / (tau_atk * 0.45))
    ramp_n = min(n, max(16, int(round(0.004 * SR))))
    atk_env[:ramp_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(ramp_n) / ramp_n))

    # Damper release envelope after dur_s (unless note rings naturally)
    rel_env = np.ones(n, dtype=np.float64)
    rel_idx = int(round(dur_s * SR))
    if 0 < rel_idx < n:
        t_rel = t[rel_idx:] - dur_s
        rel_env[rel_idx:] = np.exp(-t_rel / (release_s * 0.38))
    # Guarantee exact zero at very end of buffer
    tail_n = min(n, int(round(0.025 * SR)))
    rel_env[-tail_n:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))

    # Piano string stiffness inharmonicity B
    B = 0.00011 * (2.0 ** ((midi - 48.0) / 18.0))
    B = max(0.000035, min(0.00065, B))

    # Mellow felt harmonic weights (rich fundamental, warm 2nd/3rd, softly damped highs)
    br = max(0.18, min(1.55, brightness * (0.64 + 0.48 * vel)))
    if muted:
        base_weights = [1.00, 0.30, 0.09, 0.028, 0.009, 0.003]
        br *= 0.48
    else:
        base_weights = [1.00, 0.48, 0.25, 0.145, 0.082, 0.046, 0.025, 0.013, 0.0065]

    # Stereo trichord micro-detuning (left & right slightly detuned ±0.55..0.95 cents)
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
        # Wool felt naturally damps higher partials smoothly with frequency (warm clarity, never harsh)
        felt_rolloff = 1.0 / (1.0 + (fk / (2950.0 * br)) ** 1.65)
        amp_k = w0 * (br ** (0.36 * (k - 1))) * felt_rolloff
        if amp_k < 1e-4:
            continue

        # Two-stage physical decay: prompt sound + slower warm aftersound
        tau1 = base_tau / (k ** 0.80)
        tau2 = (2.55 * base_tau) / (k ** 0.68)
        env_k = (0.60 * np.exp(-t / tau1) + 0.40 * np.exp(-t / tau2)) * amp_k

        # Blend center string + stereo-detuned side strings for lush organic piano body
        s_c = np.sin(fk * two_pi_t)
        sig_l += env_k * (0.56 * s_c + 0.44 * np.sin((fk * detune_l) * two_pi_t))
        sig_r += env_k * (0.56 * s_c + 0.44 * np.sin((fk * detune_r) * two_pi_t))

    # Subtle wool-felt hammer / wooden keybed thump (low-frequency tactile realism)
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

    # Apply attack, damper release, and balanced register loudness (keeps bass clean & melody singing!)
    gain = 0.24 * (vel ** 1.32)
    # Tame sub-110Hz piano boom while letting C4-E6 felt melodies shine transparently
    reg_balance = 0.72 + 0.48 / (1.0 + math.exp(-(midi - 54.0) / 7.5))
    if muted and midi < 50:
        reg_balance *= 1.15
    full_env = atk_env * rel_env * gain * reg_balance
    sig_l *= full_env
    sig_r *= full_env

    # Keyboard-realistic stereo placement unless overridden
    if pan is None:
        pan = max(-0.36, min(0.36, (midi - 62.0) / 42.0 * 0.34))
    gl, gr = equal_power_pan(pan)
    # Preserve stereo width while centering smoothly via equal-power pan
    out_l = sig_l * gl * 1.32
    out_r = sig_r * gr * 1.32
    return out_l, out_r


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
    """Convenience helper to synthesize and place a named felt-piano note."""
    midi = note_to_midi(note)
    sl, sr = synth_felt_piano_note(
        midi=midi,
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
    # Prevent chord buildup from overpowering solo melodies
    chord_norm = 1.0 / (n_notes ** 0.28)
    for i, name in enumerate(notes):
        v_scale = voice_scales[i] if (voice_scales is not None and i < len(voice_scales)) else 1.0
        # Slight human velocity & micro-timing warmth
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

    # Smooth raised-cosine envelope (zero click on crossfades)
    env = np.ones(n, dtype=np.float64)
    fi = min(n // 2, max(16, int(round(fade_in_s * SR))))
    fo = min(n // 2, max(16, int(round(fade_out_s * SR))))
    env[:fi] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(fi) / fi))
    env[-fo:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(fo) / fo))

    # Subtle breathing LFO (slow organic analog warmth)
    breath = 1.0 + 0.055 * np.sin(2.0 * math.pi * 0.22 * t + float(RNG.uniform(0.0, 6.28)))
    env *= breath

    sig_l = np.zeros(n, dtype=np.float64)
    sig_r = np.zeros(n, dtype=np.float64)

    br = max(0.08, min(1.2, brightness))
    # Warm low-pass-filtered analog saw/triangle harmonic profile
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
        # Keep low bass pad roots restrained so the pad stays silky & mid-warm (never sub-muddy)
        reg_w = 0.56 if midi < 48 else (0.85 if midi < 55 else 1.05)
        # Ensemble stereo detune (±4.8 cents + slow drift)
        det_l = 2.0 ** ((-4.6 - 0.5 * (idx % 3)) / 1200.0)
        det_r = 2.0 ** ((+4.6 + 0.5 * ((idx + 1) % 3)) / 1200.0)
        ph0_l = float(RNG.uniform(0.0, 2.0 * math.pi))
        ph0_r = float(RNG.uniform(0.0, 2.0 * math.pi))
        lfo_rate = 0.14 + 0.03 * (idx % 4)
        lfo_depth = 0.0014  # gentle chorus vibrato

        vl = np.zeros(n, dtype=np.float64)
        vr = np.zeros(n, dtype=np.float64)
        vib = (lfo_depth / lfo_rate) * np.sin(lfo_rate * two_pi_t + ph0_l)

        for k, wk in harm_weights:
            fk = k * f0
            if fk >= nyq_limit or wk < 1e-4:
                continue
            # Analog low-pass filter rolloff around 950..2900 Hz
            lpf = 1.0 / (1.0 + (fk / (950.0 + 1950.0 * br)) ** 1.9)
            a = wk * lpf
            vl += a * np.sin((fk * det_l) * two_pi_t + k * vib + ph0_l)
            vr += a * np.sin((fk * det_r) * two_pi_t - k * vib + ph0_r)

        # Gentle stereo spread per chord tone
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

    # Clean 3.5 ms raised-cosine attack + crisp exponential decay
    atk_n = min(n, max(16, int(round(0.0035 * SR))))
    env = np.exp(-t / (decay_ms * 1e-3))
    env[:atk_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(atk_n) / atk_n))
    tail_n = min(n, int(round(0.010 * SR)))
    env[-tail_n:] *= 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))

    # Pure warm fundamental + soft crystalline 2x and 3x (no harsh inharmonic buzz)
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
    """Delicate celesta/bell-like harmonic sparkle for TAGE override, CDB cutaway & Linux boot."""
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

    # Warm bell partials (1.0, 2.0, 3.0) with gentle L/R shimmer detune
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
    level: float = 0.14,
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

    # Pure warm sine + subtle 2nd harmonic so bass translates cleanly on laptop speakers too
    sig = (np.sin(2.0 * math.pi * f0 * t) + 0.24 * np.sin(2.0 * math.pi * 2.0 * f0 * t)) * env * level
    # Strictly mono centered, very low reverb send to keep low-end clean and punchy
    mix_stereo(dry, wet, t_start, sig, sig, wet_send=0.06)


# ---------------------------------------------------------------------------
# Studio Space: 8-Channel Hadamard FDN Reverb (Fast Exact FFT Convolution)
# ---------------------------------------------------------------------------

def build_fdn_reverb_ir(ir_len_s: float = 3.2, rt60_s: float = 2.45) -> Tuple[np.ndarray, np.ndarray]:
    """Generate a silky stereo impulse response using an 8-channel Hadamard FDN + early reflections.

    Uses mutually prime delay lengths and per-wrap warm high-frequency absorption so the
    reverb tail sounds like an authentic wooden scoring stage (zero metallic ringing).
    """
    ir_n = int(round(ir_len_s * SR))
    # 8 mutually prime delay lengths (~21 ms to ~79 ms)
    delays = [941, 1153, 1409, 1723, 2089, 2503, 2971, 3499]
    n_ch = len(delays)
    block = 512  # Strictly smaller than min(delays) = 941 -> exact blockwise vectorization!

    # Normalized 8x8 Walsh-Hadamard orthogonal mixing matrix
    H = np.array([[1.0]], dtype=np.float64)
    for _ in range(3):
        H = np.block([[H, H], [H, -H]])
    H /= math.sqrt(n_ch)

    # Per-channel decay gains calibrated to target RT60
    gains = np.array([10.0 ** (-3.0 * (d / SR) / rt60_s) for d in delays], dtype=np.float64)

    # Ring/linear history buffers for the 8 FDN lines
    max_d = max(delays)
    buf = np.zeros((n_ch, ir_n + max_d + block), dtype=np.float64)

    # Seed the FDN with gently staggered, sign-alternating diffused early impulses
    seed_offsets = [0, 31, 67, 113, 163, 227, 293, 367]
    seed_signs = [1.0, -0.95, 0.92, -0.88, 0.85, -0.82, 0.78, -0.75]
    for c in range(n_ch):
        idx = max_d + seed_offsets[c]
        buf[c, idx] = seed_signs[c] / math.sqrt(n_ch)

    # Block-wise exact FDN propagation with warm 3-tap low-pass air/felt damping
    lp_prev = np.zeros(n_ch, dtype=np.float64)
    for pos in range(max_d, max_d + ir_n, block):
        end = min(pos + block, max_d + ir_n)
        blen = end - pos
        delayed = np.empty((n_ch, blen), dtype=np.float64)
        for c, d in enumerate(delays):
            raw = buf[c, pos - d : end - d]
            # Warm 3-tap lowpass damping (DC=1.0, smoothly rolls off >4 kHz per wrap)
            prev_val = lp_prev[c]
            shifted_l = np.empty(blen, dtype=np.float64)
            shifted_l[0] = prev_val
            shifted_l[1:] = raw[:-1]
            shifted_r = np.empty(blen, dtype=np.float64)
            shifted_r[:-1] = raw[1:]
            shifted_r[-1] = raw[-1]
            lp_prev[c] = raw[-1]
            delayed[c] = (0.18 * shifted_l + 0.64 * raw + 0.18 * shifted_r) * gains[c]

        mixed = H @ delayed
        buf[:, pos:end] += mixed

    lines = buf[:, max_d : max_d + ir_n]

    # Decorrelated stereo output tap projection (even/odd weighted combinations)
    w_l = np.array([+0.50, +0.35, -0.45, +0.25, +0.40, -0.35, +0.30, -0.25], dtype=np.float64)
    w_r = np.array([+0.30, -0.48, +0.32, +0.44, -0.28, +0.42, -0.38, +0.35], dtype=np.float64)
    ir_l = w_l @ lines
    ir_r = w_r @ lines

    # Add realistic warm early room reflections (12-46 ms) for natural studio depth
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

    # Gentle pre-delay fade-in (12 ms) & clean tail fade-out (250 ms)
    pre_n = int(round(0.012 * SR))
    ir_l[:pre_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(pre_n) / pre_n))
    ir_r[:pre_n] *= 0.5 * (1.0 - np.cos(math.pi * np.arange(pre_n) / pre_n))
    tail_n = int(round(0.25 * SR))
    fade = 0.5 * (1.0 + np.cos(math.pi * np.arange(tail_n) / tail_n))
    ir_l[-tail_n:] *= fade
    ir_r[-tail_n:] *= fade

    # Normalize wet IR energy so wet_send=0.35 gives an intuitive, balanced studio halo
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
    n_fft = 1 << (n_conv - 1).bit_length()  # 4,194,304 (2^22): exact linear convolution!

    out = np.empty((N_SAMPLES, 2), dtype=np.float64)

    # Subtle cross-feed (18%) between L and R wet channels enhances room cohesiveness
    in_l = wet_bus[:, 0] + 0.18 * wet_bus[:, 1]
    in_r = wet_bus[:, 1] + 0.18 * wet_bus[:, 0]

    conv_l = np.fft.irfft(np.fft.rfft(in_l, n=n_fft) * np.fft.rfft(ir_l, n=n_fft), n=n_fft)
    conv_r = np.fft.irfft(np.fft.rfft(in_r, n=n_fft) * np.fft.rfft(ir_r, n=n_fft), n=n_fft)

    out[:, 0] = conv_l[:N_SAMPLES]
    out[:, 1] = conv_r[:N_SAMPLES]
    return out


# ---------------------------------------------------------------------------
# Full 90.00-Second Storyboard Composition
# ---------------------------------------------------------------------------

def compose_score() -> Tuple[np.ndarray, np.ndarray]:
    """Compose the complete 90.000-second CoreKernel-O2 showcase soundtrack."""
    dry = np.zeros((N_SAMPLES, 2), dtype=np.float64)
    wet = np.zeros((N_SAMPLES, 2), dtype=np.float64)

    # =========================================================================
    # PROLOGUE (0.0 – 11.0s): Physical Silicon 3D Unfold
    # Warm E-minor felt-piano sustained chords (Em9 -> Cmaj7 -> D6) + airy pad swell (0-2s)
    # =========================================================================
    add_analog_pad_chord(dry, wet, 0.05, 4.40, ["E2", "B2", "F#3", "G3", "B3"], level=0.145, brightness=0.45, fade_in_s=2.0, fade_out_s=1.2)
    add_analog_pad_chord(dry, wet, 3.60, 7.90, ["C2", "G2", "B2", "E3", "G3"], level=0.155, brightness=0.50, fade_in_s=1.1, fade_out_s=1.2)
    add_analog_pad_chord(dry, wet, 7.10, 11.40, ["D2", "A2", "B2", "F#3", "A3"], level=0.155, brightness=0.54, fade_in_s=1.1, fade_out_s=0.9)

    add_sub_bloom(dry, wet, 0.40, 4.00, "E2", level=0.055, fade_in_s=1.6, fade_out_s=0.9)
    add_sub_bloom(dry, wet, 3.80, 7.50, "C2", level=0.055, fade_in_s=0.9, fade_out_s=0.9)
    add_sub_bloom(dry, wet, 7.30, 11.10, "D2", level=0.055, fade_in_s=0.8, fade_out_s=0.8)

    # Felt piano Prologue: Em9 -> Cmaj7 -> D6 with tender sparse melody
    add_piano_chord(dry, wet, 0.30, ["E2", "B2", "G3", "F#4", "B4"], vel=0.52, dur_s=3.4, strum_s=0.042, brightness=0.82, wet_send=0.44)
    add_piano_note(dry, wet, 2.05, "D5", vel=0.42, dur_s=1.5, brightness=0.85, wet_send=0.44)
    add_piano_note(dry, wet, 2.95, "B4", vel=0.38, dur_s=1.2, brightness=0.80, wet_send=0.44)

    add_piano_chord(dry, wet, 3.80, ["C2", "G2", "E3", "B3", "E4", "G4"], vel=0.55, dur_s=3.5, strum_s=0.038, brightness=0.85, wet_send=0.44)
    add_piano_note(dry, wet, 5.20, "F#4", vel=0.40, dur_s=1.2, brightness=0.82, wet_send=0.44)
    # 6.00s cue: Right-hand 180x180 um real 3D stdcell + 5-metal macro closeup appears!
    add_piano_note(dry, wet, 6.00, "G4", vel=0.46, dur_s=1.4, brightness=0.92, wet_send=0.44)
    add_crystalline_chime(dry, wet, 6.02, "E5", level=0.068, dur_s=2.0, pan=0.22, wet_send=0.55)
    add_crystalline_chime(dry, wet, 6.32, "B5", level=0.055, dur_s=1.9, pan=0.34, wet_send=0.58)

    add_piano_chord(dry, wet, 7.40, ["D2", "A2", "F#3", "B3", "D4", "A4"], vel=0.56, dur_s=3.4, strum_s=0.036, brightness=0.88, wet_send=0.44)
    add_piano_note(dry, wet, 8.90, "G4", vel=0.44, dur_s=1.2, brightness=0.86, wet_send=0.42)
    add_piano_note(dry, wet, 9.85, "F#4", vel=0.46, dur_s=1.2, brightness=0.88, wet_send=0.42)

    # =========================================================================
    # ACT I (11.0 – 22.0s): Abstract Architecture Drop-In & Bullet-Time Entry
    # =========================================================================
    # 11.0 - 15.0s: Clean crystalline arpeggio introducing the 5 architecture blocks
    add_analog_pad_chord(dry, wet, 10.90, 15.20, ["E2", "B2", "G3", "D4"], level=0.145, brightness=0.60, fade_in_s=0.6, fade_out_s=0.7)
    block_arps = [
        (11.00, ["E4", "B4", "F#5", "G5"], "E3", -0.25),  # Block 1: BPU
        (11.80, ["C4", "G4", "D5", "E5"], "C3", -0.12),   # Block 2: L1 I$
        (12.60, ["G4", "D5", "A5", "B5"], "G3",  0.00),   # Block 3: Midend
        (13.40, ["D4", "A4", "E5", "F#5"], "D3", 0.14),   # Block 4: Backend
        (14.20, ["E4", "B4", "G5", "B5"], "E3",  0.26),   # Block 5: MemBlock
    ]
    for t_blk, notes, bass_n, pan_b in block_arps:
        add_piano_note(dry, wet, t_blk, bass_n, vel=0.48, dur_s=0.85, brightness=0.82, pan=pan_b * 0.6, wet_send=0.34)
        add_clock_tick(dry, wet, t_blk, note="B5", level=0.048, decay_ms=60.0, pan=pan_b, wet_send=0.28)
        for j, n_name in enumerate(notes):
            add_piano_note(
                dry, wet,
                t_s=t_blk + j * 0.20,
                note=n_name,
                vel=0.52 + 0.04 * j,
                dur_s=0.62,
                brightness=1.08,
                pan=pan_b + (j - 1.5) * 0.06,
                wet_send=0.38,
                attack_ms=9.5,
            )

    # 15.0 - 18.0s: Soft luminous sub-bass bloom + ascending chime chords as blocks drop onto silicon
    add_sub_bloom(dry, wet, 14.75, 18.10, "E2", level=0.105, fade_in_s=0.65, fade_out_s=0.55)
    add_analog_pad_chord(dry, wet, 14.80, 18.20, ["E2", "B2", "G3", "B3", "F#4"], level=0.155, brightness=0.74, fade_in_s=0.6, fade_out_s=0.5)
    drop_chords = [
        (15.00, ["E3", "B3", "G4", "B4"], ["E5", "B5"]),
        (15.75, ["G3", "D4", "B4", "F#5"], ["G5", "D6"]),
        (16.50, ["A3", "E4", "C5", "G5"], ["A5", "E6"]),
        (17.25, ["C3", "G3", "D4", "B4", "E5"], ["B5", "F#6"]),
    ]
    for idx_c, (t_c, p_notes, c_notes) in enumerate(drop_chords):
        add_piano_chord(dry, wet, t_c, p_notes, vel=0.53 + 0.025 * idx_c, dur_s=0.95, strum_s=0.025, brightness=1.06, wet_send=0.40)
        for k, cn in enumerate(c_notes):
            add_crystalline_chime(dry, wet, t_c + 0.05 + k * 0.16, cn, level=0.068, dur_s=1.35, pan=-0.22 + 0.44 * k, wet_send=0.50)

    # 18.0 - 20.0s: Lively rhythmic pulse for full-chip 156.9 MHz warm-up
    add_analog_pad_chord(dry, wet, 17.90, 20.30, ["E2", "B2", "E3", "G3", "D4"], level=0.155, brightness=0.78, fade_in_s=0.35, fade_out_s=0.45)
    add_sub_bloom(dry, wet, 17.95, 20.10, "E2", level=0.075, fade_in_s=0.25, fade_out_s=0.35)
    fast_pattern = ["E4", "B4", "G4", "F#5", "B4", "E5", "G4", "D5", "E4", "B4", "A4", "F#5", "G4"]
    t_cur = 18.00
    for idx_f, n_name in enumerate(fast_pattern):
        if t_cur >= 19.98:
            break
        accent = 1.0 if (idx_f % 4 == 0) else 0.78
        add_piano_note(dry, wet, t_cur, n_name, vel=0.56 * accent, dur_s=0.34, brightness=1.10, wet_send=0.30, attack_ms=8.5)
        add_clock_tick(
            dry, wet, t_cur,
            note="E6" if (idx_f % 2 == 0) else "B5",
            level=0.062 * accent,
            decay_ms=42.0,
            pan=-0.20 if (idx_f % 2 == 0) else 0.20,
            wet_send=0.22,
        )
        if idx_f % 4 == 0:
            add_piano_note(dry, wet, t_cur, "E2" if idx_f < 8 else "C2", vel=0.52, dur_s=0.65, brightness=0.82, wet_send=0.28)
        t_cur += 0.155

    # 20.0 - 22.0s: Clear RITARDANDO landing on suspended dominant Bsus4 for bullet-time entry
    rit_times_notes = [
        (20.00, "E5", 0.56, 0.45),
        (20.17, "D5", 0.52, 0.50),
        (20.38, "B4", 0.49, 0.58),
        (20.66, "A4", 0.46, 0.70),
        (21.02, "F#4", 0.44, 0.95),
    ]
    for idx_r, (tr, nr, vr, dr) in enumerate(rit_times_notes):
        add_piano_note(dry, wet, tr, nr, vel=vr, dur_s=dr, brightness=0.94 - 0.04 * idx_r, wet_send=0.40)
        add_clock_tick(dry, wet, tr, note="B5", level=0.050 * (1.0 - 0.12 * idx_r), decay_ms=52.0 + 10.0 * idx_r, pan=0.0, wet_send=0.28)

    # Suspended dominant Bsus4 landing at 21.12s -> hangs serenely into Act II bullet-time
    add_analog_pad_chord(dry, wet, 20.95, 22.45, ["B1", "F#2", "B2", "E3", "F#3"], level=0.145, brightness=0.48, fade_in_s=0.40, fade_out_s=0.55)
    add_piano_chord(dry, wet, 21.12, ["B1", "F#2", "B2", "E3", "F#3", "E4", "F#4"], vel=0.56, dur_s=1.45, strum_s=0.032, brightness=0.84, wet_send=0.48)

    # =========================================================================
    # ACT II (22.0 – 66.0s): Elastic Slow-Motion Microscope
    # =========================================================================

    # --- Beat 1 (22.0 – 29.0s): 3-Stage Overriding BPU ---
    # Contemplative slow-motion felt-piano notes + subtle warm clock ticks;
    # gentle harmonic sparkle at 25.0s when S2 TAGE-SC-L overrides.
    add_analog_pad_chord(dry, wet, 22.00, 26.20, ["E2", "B2", "G3", "F#4"], level=0.125, brightness=0.42, fade_in_s=0.8, fade_out_s=0.9)
    add_analog_pad_chord(dry, wet, 25.40, 29.30, ["G2", "D3", "F#3", "B3"], level=0.130, brightness=0.50, fade_in_s=0.8, fade_out_s=0.8)

    # Subtle warm slow-motion microscope clock ticks (~0.85s spacing)
    t_tk = 22.20
    tick_i = 0
    while t_tk < 28.85:
        add_clock_tick(
            dry, wet, t_tk,
            note="E5" if tick_i % 2 == 0 else "B4",
            level=0.036,
            decay_ms=68.0,
            pan=-0.16 if tick_i % 2 == 0 else 0.16,
            wet_send=0.28,
        )
        t_tk += 0.85
        tick_i += 1

    # Contemplative slow-motion piano notes
    add_piano_chord(dry, wet, 22.20, ["E2", "B2", "G3", "B3"], vel=0.48, dur_s=2.4, strum_s=0.04, brightness=0.80, wet_send=0.42)
    add_piano_note(dry, wet, 23.15, "F#4", vel=0.42, dur_s=1.3, brightness=0.84, wet_send=0.42)
    add_piano_note(dry, wet, 24.10, "G4", vel=0.44, dur_s=1.2, brightness=0.86, wet_send=0.42)

    # Exact 25.0s cue: S2 TAGE-SC-L Override — gentle crystalline harmonic sparkle!
    add_piano_chord(dry, wet, 25.00, ["G2", "D3", "B3", "F#4"], vel=0.50, dur_s=2.2, strum_s=0.03, brightness=0.95, wet_send=0.44)
    add_crystalline_chime(dry, wet, 25.00, "F#5", level=0.088, dur_s=1.85, pan=-0.22, wet_send=0.56)
    add_crystalline_chime(dry, wet, 25.24, "B5", level=0.082, dur_s=1.90, pan=0.05, wet_send=0.58)
    add_crystalline_chime(dry, wet, 25.50, "E6", level=0.072, dur_s=2.10, pan=0.28, wet_send=0.60)
    add_piano_note(dry, wet, 26.20, "D5", vel=0.44, dur_s=1.4, brightness=0.90, wet_send=0.42)
    # 27.1s: 16-FTQ -> L1 I$ dual 64-bit fetch paired touch
    add_piano_note(dry, wet, 27.20, "E4", vel=0.44, dur_s=1.3, pan=-0.16, wet_send=0.40)
    add_piano_note(dry, wet, 27.23, "B4", vel=0.46, dur_s=1.3, pan=0.16, wet_send=0.40)
    add_piano_note(dry, wet, 28.15, "G4", vel=0.42, dur_s=1.1, pan=-0.14, wet_send=0.40)
    add_piano_note(dry, wet, 28.18, "D5", vel=0.44, dur_s=1.1, pan=0.14, wet_send=0.40)

    # --- Beat 2 (29.0 – 37.0s): 2-Wide Register Rename Breaking WAW (P33 / P38) ---
    # Paired two-voice piano intervals symbolizing 2-wide rename unlocking parallelism
    add_analog_pad_chord(dry, wet, 28.90, 33.20, ["C2", "G2", "E3", "B3"], level=0.140, brightness=0.54, fade_in_s=0.8, fade_out_s=0.9)
    add_analog_pad_chord(dry, wet, 32.60, 37.20, ["D2", "A2", "F#3", "B3"], level=0.148, brightness=0.60, fade_in_s=0.8, fade_out_s=0.8)

    # Subtle twin-pulse clock ticks (double beat)
    for t_pair in [29.10, 30.60, 32.10, 33.60, 35.10, 36.25]:
        add_clock_tick(dry, wet, t_pair, note="E5", level=0.040, decay_ms=55.0, pan=-0.20, wet_send=0.25)
        add_clock_tick(dry, wet, t_pair + 0.24, note="B5", level=0.032, decay_ms=50.0, pan=0.20, wet_send=0.25)

    # Paired two-voice piano intervals (slight 22 ms twin offset, separated L/R like P33 & P38!)
    rename_pairs = [
        (29.10, "C2", "E4", "G4", 0.52, 1.45),
        (30.05, None, "G4", "B4", 0.50, 1.15),
        (30.95, "G2", "B4", "E5", 0.54, 1.35),
        (31.95, None, "A4", "D5", 0.50, 1.15),
        (32.90, "D2", "F#4", "A4", 0.55, 1.50),
        (33.85, None, "A4", "D5", 0.53, 1.15),
        (34.75, "E2", "B4", "E5", 0.57, 1.35),
        (35.65, None, "D5", "F#5", 0.54, 1.15),
        (36.35, None, "E5", "G5", 0.55, 0.95),
    ]
    for t_p, bass_p, v1, v2, vel_p, dur_p in rename_pairs:
        if bass_p is not None:
            add_piano_note(dry, wet, t_p, bass_p, vel=vel_p * 0.92, dur_s=dur_p + 0.4, brightness=0.80, pan=-0.06, wet_send=0.38)
        # Voice 1 (P33) left-of-center, Voice 2 (P38) right-of-center
        add_piano_note(dry, wet, t_p, v1, vel=vel_p, dur_s=dur_p, brightness=0.96, pan=-0.24, wet_send=0.38)
        add_piano_note(dry, wet, t_p + 0.022, v2, vel=vel_p * 0.96, dur_s=dur_p, brightness=1.02, pan=0.24, wet_send=0.38)

    # --- Beat 3 (37.0 – 46.0s): OoO Overtake + 3D met1-met5 CDB Cutaway ---
    # Gently accelerating bright upper-register motif + airy shimmer at 40.0-43.5s
    add_analog_pad_chord(dry, wet, 36.90, 41.50, ["E2", "B2", "G3", "D4", "F#4"], level=0.165, brightness=0.68, fade_in_s=0.7, fade_out_s=0.9)
    add_analog_pad_chord(dry, wet, 40.70, 45.85, ["C2", "G2", "E3", "B3", "F#4"], level=0.165, brightness=0.80, fade_in_s=0.8, fade_out_s=0.22)
    add_sub_bloom(dry, wet, 37.10, 45.75, "E2", level=0.068, fade_in_s=0.7, fade_out_s=0.20)

    # Slow heavy lower bass anchors (representing slow old LW / MUL instructions)
    for t_b, bn in [(37.10, "E2"), (39.30, "C2"), (41.50, "D2"), (43.70, "G2")]:
        add_piano_chord(dry, wet, t_b, [bn, bn[0] + "3"], vel=0.56, dur_s=1.9, strum_s=0.02, brightness=0.80, wet_send=0.36)

    # Gently accelerating bright upper-register motif (young ADD/XOR overtaking!)
    overtake_motif = [
        (37.20, "E5", 0.56), (37.72, "G5", 0.55), (38.20, "F#5", 0.57), (38.66, "B5", 0.60),
        (39.10, "A5", 0.56), (39.52, "G5", 0.55), (39.92, "B5", 0.62),
        (40.30, "E5", 0.58), (40.66, "F#5", 0.60), (41.00, "G5", 0.62), (41.34, "B5", 0.64),
        (41.68, "D6", 0.65), (42.00, "B5", 0.60), (42.32, "A5", 0.58), (42.64, "G5", 0.60),
        (42.96, "B5", 0.63), (43.28, "E6", 0.62), (43.62, "D6", 0.60), (43.96, "B5", 0.62),
        (44.32, "A5", 0.60), (44.68, "G5", 0.58), (45.04, "F#5", 0.56), (45.40, "G5", 0.52),
    ]
    for idx_o, (to, no, vo) in enumerate(overtake_motif):
        add_piano_note(
            dry, wet, to, no, vel=vo, dur_s=min(0.75, 45.92 - to),
            brightness=1.12, pan=-0.22 + 0.44 * ((idx_o % 4) / 3.0), wet_send=0.38, attack_ms=9.0,
        )
        add_clock_tick(
            dry, wet, to,
            note="B5" if idx_o % 2 == 0 else "F#6",
            level=0.044,
            decay_ms=44.0,
            pan=0.22 if idx_o % 2 == 0 else -0.22,
            wet_send=0.24,
        )

    # 40.0 - 43.5s exact cue: Airy crystalline shimmer for 3D metal CDB wakeup cutaway!
    add_analog_pad_chord(dry, wet, 39.95, 43.60, ["B4", "E5", "F#5"], level=0.072, brightness=0.95, fade_in_s=0.65, fade_out_s=0.75, wet_send=0.62)
    cdb_sparkles = [
        (40.05, "B5", -0.32), (40.38, "E6", 0.28), (40.78, "F#6", -0.18),
        (41.48, "B5", 0.30),  (41.80, "D6", -0.25), (42.20, "F#6", 0.22),
        (42.75, "E6", -0.15), (43.15, "B5", 0.18),
    ]
    for ts, ns, ps in cdb_sparkles:
        add_crystalline_chime(dry, wet, ts, ns, level=0.078, dur_s=1.55, pan=ps, wet_send=0.58)

    # --- Beat 4a (46.0 – 52.0s): MISPREDICT FLUSH — SOMBER! ---
    # 46.0s: sudden low muted dissonant bass note (E2 + F2/B2 dark minor drop),
    # rhythmic pulse cuts out completely; 47.5 - 50.5s sparse cavernous quiet breath
    # (noticeably lower RMS & colder mood matching crimson flush & IPC cliff 1.62 -> 0.42!)
    add_piano_note(dry, wet, 46.00, "E2", vel=0.50, dur_s=1.95, brightness=0.40, muted=True, pan=-0.10, wet_send=0.58, attack_ms=17.0)
    add_piano_note(dry, wet, 46.01, "F2", vel=0.36, dur_s=1.75, brightness=0.34, muted=True, pan=0.14, wet_send=0.60, attack_ms=18.0)
    add_piano_note(dry, wet, 46.03, "B2", vel=0.40, dur_s=1.85, brightness=0.38, muted=True, pan=-0.04, wet_send=0.58, attack_ms=18.0)
    add_sub_bloom(dry, wet, 46.00, 47.65, "E1", level=0.062, fade_in_s=0.08, fade_out_s=1.20)

    # Cold, hollow, ultra-quiet dark minor whisper across 46.8 - 51.9s (cavernous quiet breath!)
    add_analog_pad_chord(dry, wet, 46.60, 51.90, ["E2", "B2", "F3"], level=0.034, brightness=0.14, fade_in_s=0.65, fade_out_s=0.90, wet_send=0.55)
    # Solitary quiet muffled sigh inside the empty pipeline void (keeps 47.5-50.5s haunting & hushed)
    add_piano_note(dry, wet, 48.55, "C4", vel=0.16, dur_s=1.45, brightness=0.42, muted=True, pan=-0.18, wet_send=0.62, attack_ms=18.0)
    add_piano_note(dry, wet, 50.05, "B3", vel=0.14, dur_s=1.40, brightness=0.38, muted=True, pan=0.15, wet_send=0.62, attack_ms=18.0)

    # --- Beat 4b (52.0 – 57.0s): TAGE Learn & Recovery ---
    # 52.5s: crisp uplifting high-register felt-piano chime (B4 -> E5 -> F#5), warmth returns!
    add_analog_pad_chord(dry, wet, 52.10, 57.20, ["E2", "B2", "G3", "D4", "F#4"], level=0.155, brightness=0.68, fade_in_s=1.1, fade_out_s=0.7)
    add_sub_bloom(dry, wet, 52.50, 56.90, "G2", level=0.068, fade_in_s=0.8, fade_out_s=0.6)

    # Iconic recovery chime: B4 -> E5 -> F#5 (+ radiant G5 bloom)
    add_piano_note(dry, wet, 52.50, "B4", vel=0.62, dur_s=1.45, brightness=1.18, pan=-0.14, wet_send=0.46, attack_ms=8.5)
    add_crystalline_chime(dry, wet, 52.50, "B5", level=0.075, dur_s=1.6, pan=-0.18, wet_send=0.52)
    add_piano_note(dry, wet, 52.84, "E5", vel=0.66, dur_s=1.55, brightness=1.22, pan=0.04, wet_send=0.46, attack_ms=8.5)
    add_crystalline_chime(dry, wet, 52.84, "E6", level=0.078, dur_s=1.7, pan=0.06, wet_send=0.54)
    add_piano_note(dry, wet, 53.18, "F#5", vel=0.70, dur_s=1.80, brightness=1.24, pan=0.20, wet_send=0.48, attack_ms=8.5)
    add_crystalline_chime(dry, wet, 53.18, "F#6", level=0.072, dur_s=1.8, pan=0.24, wet_send=0.56)

    # Warmth rushes back: Gmaj7 -> Am9 -> Bm7 with renewed heartbeat pulse
    add_piano_chord(dry, wet, 53.65, ["G2", "D3", "B3", "F#4", "G4"], vel=0.58, dur_s=1.85, strum_s=0.030, brightness=1.02, wet_send=0.40)
    add_piano_note(dry, wet, 54.40, "B4", vel=0.52, dur_s=1.0, brightness=1.04, wet_send=0.38)
    add_piano_chord(dry, wet, 55.15, ["A2", "E3", "C4", "G4", "B4"], vel=0.60, dur_s=1.65, strum_s=0.028, brightness=1.04, wet_send=0.38)
    add_piano_note(dry, wet, 56.05, "D5", vel=0.56, dur_s=0.95, brightness=1.06, wet_send=0.38)
    add_piano_note(dry, wet, 56.55, "E5", vel=0.58, dur_s=0.80, brightness=1.08, wet_send=0.38)
    for t_rec in [53.65, 54.40, 55.15, 55.90, 56.45]:
        add_clock_tick(dry, wet, t_rec, note="E5", level=0.044, decay_ms=52.0, pan=0.14, wet_send=0.26)

    # --- Beat 5 (57.0 – 66.0s): 32-ROB Strictly In-Order 2-Wide Pair Commit ---
    # Satisfying orderly resolving cadence (Cmaj7 -> D -> Em9 -> Gmaj7)
    # with paired rhythmic precision as ROB retires pairs (IPC -> 1.986!)
    rob_cadence = [
        (57.00, 59.25, ["C2", "G2", "E3", "B3"], ["C2", "G2", "E3", "B3", "E4", "G4"], [("E5", "G5"), ("D5", "F#5")]),
        (59.25, 61.50, ["D2", "A2", "F#3", "D4"], ["D2", "A2", "F#3", "A3", "D4", "F#4"], [("F#5", "A5"), ("E5", "G5")]),
        (61.50, 63.75, ["E2", "B2", "G3", "F#4"], ["E2", "B2", "G3", "B3", "F#4", "G4"], [("G5", "B5"), ("F#5", "A5")]),
        (63.75, 66.00, ["G2", "D3", "B3", "F#4"], ["G2", "D3", "B3", "D4", "F#4", "B4"], [("B5", "D6"), ("A5", "D6")]),
    ]
    for idx_cad, (t0, t1, pad_n, ch_n, pair_hits) in enumerate(rob_cadence):
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.25, pad_n, level=0.168 + 0.008 * idx_cad, brightness=0.70 + 0.04 * idx_cad, fade_in_s=0.45, fade_out_s=0.50)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.072, fade_in_s=0.35, fade_out_s=0.35)
        add_piano_chord(dry, wet, t0, ch_n, vel=0.62 + 0.02 * idx_cad, dur_s=2.15, strum_s=0.024, brightness=1.08, wet_send=0.38)

        # Paired 2-wide commit hits inside each measure (clean twin double-stops + twin ticks)
        for p_idx, (n_a, n_b) in enumerate(pair_hits):
            t_hit = t0 + 0.56 + p_idx * 1.12
            # Tight synchronized 2-wide pair commit!
            add_piano_note(dry, wet, t_hit, n_a, vel=0.58, dur_s=0.95, brightness=1.08, pan=-0.20, wet_send=0.36, attack_ms=9.0)
            add_piano_note(dry, wet, t_hit + 0.014, n_b, vel=0.60, dur_s=0.95, brightness=1.12, pan=0.20, wet_send=0.36, attack_ms=9.0)
            add_clock_tick(dry, wet, t_hit, note="B5", level=0.052, decay_ms=48.0, pan=-0.18, wet_send=0.24)
            add_clock_tick(dry, wet, t_hit + 0.14, note="E6", level=0.044, decay_ms=44.0, pan=0.18, wet_send=0.24)
        # Subtle mid-bar forward propulsion tick
        add_clock_tick(dry, wet, t0, note="E5", level=0.046, decay_ms=52.0, pan=0.0, wet_send=0.24)

    # Extra crisp golden chime cues right on the 3 ROB visual pair shifts (57.0, 60.06, 63.03s)
    add_crystalline_chime(dry, wet, 57.02, "G5", level=0.064, dur_s=1.35, pan=-0.15, wet_send=0.48)
    add_crystalline_chime(dry, wet, 60.06, "A5", level=0.068, dur_s=1.35, pan=0.15, wet_send=0.48)
    add_crystalline_chime(dry, wet, 63.03, "B5", level=0.075, dur_s=1.45, pan=0.00, wet_send=0.50)

    # =========================================================================
    # ACT III (66.0 – 83.0s): Exponential Acceleration & Multi-Time-Scale Linux 5.0
    # =========================================================================

    # --- 66.0 – 73.0s: Exponential rhythmic intensification (0.5 Hz -> 156.9 MHz feel) ---
    # Flowing piano arpeggio + rich warm pad + smoothly accelerating subtle crystalline tick
    act3a_chords = [
        (66.00, 67.75, ["E2", "B2", "G3", "D4", "F#4"], ["E4", "B4", "F#5", "G5", "B5", "E5"]),
        (67.75, 69.50, ["C2", "G2", "E3", "B3", "D4"],  ["C4", "G4", "D5", "E5", "G5", "B5"]),
        (69.50, 71.25, ["G2", "D3", "B3", "F#4", "A4"], ["G4", "D5", "A5", "B5", "D6", "A5"]),
        (71.25, 73.00, ["D2", "A2", "F#3", "E4", "A4"], ["D4", "A4", "E5", "F#5", "A5", "D6"]),
    ]
    for idx_a, (t0, t1, pad_n, arp_pool) in enumerate(act3a_chords):
        prog = idx_a / 3.0
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.30, pad_n, level=0.180 + 0.036 * prog, brightness=0.76 + 0.18 * prog, fade_in_s=0.40, fade_out_s=0.45)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.088 + 0.018 * prog, fade_in_s=0.25, fade_out_s=0.25)
        add_piano_chord(dry, wet, t0, pad_n[:4], vel=0.64 + 0.04 * prog, dur_s=1.75, strum_s=0.018, brightness=1.10 + 0.08 * prog, wet_send=0.34)

    # Analytically smooth exponential clock pulse & accelerating arpeggio from 66.0s to 73.0s
    # Rate f(u) = f0 * (f1 / f0)^u, u in [0, 1] -> smooth acceleration from 2.4 Hz -> 11.2 Hz
    f_start, f_end = 2.4, 11.2
    dur_acc = 7.0
    ln_ratio = math.log(f_end / f_start)
    # Total pulses over [0, dur_acc] is integral_0^dur f(t) dt = dur * (f_end - f_start) / ln(f_end / f_start)
    total_pulses = int(math.floor(dur_acc * (f_end - f_start) / ln_ratio))
    arp_scale = ["E4", "B4", "F#5", "G5", "B5", "D6", "E6", "B5"]
    for k_p in range(total_pulses):
        # Invert integral: k_p = (dur_acc / ln_ratio) * f_start * ((f_end/f_start)^u - 1)
        val = 1.0 + (k_p * ln_ratio) / (dur_acc * f_start)
        u = math.log(val) / ln_ratio
        t_tick = 66.00 + u * dur_acc
        if t_tick >= 72.98:
            break
        # Gently taper per-tick volume as rate rises so overall energy climbs cleanly without mud
        tick_lvl = (0.056 * (1.0 - 0.36 * u)) * (1.18 if k_p % 4 == 0 else 0.85)
        add_clock_tick(
            dry, wet, t_tick,
            note="B5" if k_p % 3 == 0 else ("E6" if k_p % 3 == 1 else "F#6"),
            level=tick_lvl,
            decay_ms=max(26.0, 52.0 - 22.0 * u),
            pan=-0.26 + 0.52 * ((k_p % 4) / 3.0),
            wet_send=0.22,
        )
        # Piano arpeggio rides every pulse early on, then every 2nd pulse once fast (>6 Hz) so it stays lyrical!
        if (u < 0.52) or (k_p % 2 == 0):
            # Pick chord-appropriate arpeggio tone
            seg_i = min(3, int((t_tick - 66.0) / 1.75))
            pool = act3a_chords[seg_i][3]
            n_arp = pool[k_p % len(pool)]
            add_piano_note(
                dry, wet, t_tick, n_arp,
                vel=0.52 + 0.10 * u,
                dur_s=max(0.28, 0.62 - 0.28 * u),
                brightness=1.10 + 0.12 * u,
                pan=-0.24 + 0.48 * ((k_p % 5) / 4.0),
                wet_send=0.34,
                attack_ms=8.5,
            )

    # --- 73.0 – 78.0s: Sv32 TLB 2.79x Boost — Brighter Lydian / G-Major Warmth! ---
    # Gmaj7 -> A/G (Lydian C# radiance!) -> Cmaj7#11 -> Dadd9
    lydian_chords = [
        (73.00, 74.25, ["G2", "D3", "B3", "F#4", "A4"], ["G2", "D3", "B3", "F#4", "B4", "D5"]),
        (74.25, 75.50, ["G2", "E3", "A3", "C#4", "A4"], ["G2", "E3", "A3", "C#4", "E4", "A4"]),  # Radiant G Lydian #4!
        (75.50, 76.75, ["C2", "G2", "E3", "B3", "F#4"], ["C2", "G2", "E3", "B3", "F#4", "G4"]),  # Cmaj7#11 shimmer
        (76.75, 78.00, ["D2", "A2", "F#3", "E4", "A4"], ["D2", "A2", "F#3", "A3", "E4", "F#4"]),
    ]
    for idx_l, (t0, t1, pad_n, ch_n) in enumerate(lydian_chords):
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.30, pad_n, level=0.225, brightness=0.98, fade_in_s=0.35, fade_out_s=0.45)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.105, fade_in_s=0.25, fade_out_s=0.25)
        add_piano_chord(dry, wet, t0, ch_n, vel=0.72, dur_s=1.35, strum_s=0.020, brightness=1.22, wet_send=0.38)

    # Soaring Lydian upper-register piano melody + shimmering rhythmic pulse
    lydian_melody = [
        (73.00, "B5", 0.70, 0.55), (73.42, "D6", 0.68, 0.50), (73.84, "F#6", 0.72, 0.55),
        (74.25, "E6", 0.74, 0.60), (74.66, "C#6", 0.72, 0.55), (75.08, "E6", 0.70, 0.55),
        (75.50, "F#6", 0.74, 0.60), (75.92, "E6", 0.68, 0.50), (76.34, "D6", 0.68, 0.50),
        (76.75, "E6", 0.72, 0.55), (77.16, "F#6", 0.72, 0.55), (77.58, "A6", 0.66, 0.55),
    ]
    for idx_m, (tm, nm, vm, dm) in enumerate(lydian_melody):
        add_piano_note(dry, wet, tm, nm, vel=vm, dur_s=dm, brightness=1.24, pan=-0.18 + 0.36 * ((idx_m % 3) / 2.0), wet_send=0.40, attack_ms=8.5)
        if idx_m % 3 == 0:
            add_crystalline_chime(dry, wet, tm + 0.02, nm, level=0.068, dur_s=1.45, pan=0.24 if idx_m % 2 == 0 else -0.24, wet_send=0.52)

    # Crisp buoyant pulse throughout 73.0 - 78.0s (~8 Hz -> 0.125s rhythmic sparkle)
    t_p = 73.00
    pi = 0
    while t_p < 77.98:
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

    # --- 78.0 – 83.0s: Linux 5.0 BusyBox '/ #' Boot (0.95s Real Silicon) ---
    # Subtle crisp bell/piano cadence celebrating real silicon boot -> poise into Epilogue
    boot_chords = [
        (78.00, 79.35, ["G2", "D3", "B3", "F#4"], ["G2", "D3", "B3", "D4", "G4", "B4"]),
        (79.35, 80.70, ["C2", "G2", "D3", "E3", "G3"], ["C2", "G2", "D3", "E4", "G4", "D5"]),
        (80.70, 82.95, ["D2", "A2", "E3", "F#3", "A3"], ["D2", "A2", "F#3", "A3", "E4", "F#4"]),
    ]
    for idx_b, (t0, t1, pad_n, ch_n) in enumerate(boot_chords):
        add_analog_pad_chord(dry, wet, t0 - 0.15, t1 + 0.35, pad_n, level=0.205 - 0.015 * idx_b, brightness=0.88 - 0.05 * idx_b, fade_in_s=0.35, fade_out_s=0.55)
        add_sub_bloom(dry, wet, t0, t1, pad_n[0], level=0.092 - 0.008 * idx_b, fade_in_s=0.25, fade_out_s=0.35)
        add_piano_chord(dry, wet, t0, ch_n, vel=0.67 - 0.02 * idx_b, dur_s=1.55, strum_s=0.024, brightness=1.16, wet_send=0.40)

    # Celebratory crisp bell & piano cadence for BusyBox `/ #` arrival
    boot_bells = [
        (78.30, "G5", "G6", 0.62, -0.20),
        (78.75, "B5", None, 0.58,  0.14),
        (79.35, "D6", "D6", 0.64, -0.10),
        (79.85, "E6", "E6", 0.66,  0.22),
        (80.40, "D6", None, 0.58, -0.14),
        (80.90, "B5", "B5", 0.62,  0.00),
        (81.35, "D6", "D6", 0.64,  0.18),
        (81.80, "F#6", "F#6", 0.64, -0.18),
        (82.22, "G6", "G6", 0.56,  0.00),
    ]
    for tb, p_n, bell_n, vb, pb in boot_bells:
        add_piano_note(dry, wet, tb, p_n, vel=vb, dur_s=0.95, brightness=1.16, pan=pb, wet_send=0.42, attack_ms=9.0)
        if bell_n is not None:
            add_crystalline_chime(dry, wet, tb + 0.01, bell_n, level=0.072, dur_s=1.65, pan=-pb, wet_send=0.54)

    # Pulse gracefully decelerates and fades out across 78.0 - 82.4s into calm Epilogue
    t_p = 78.00
    step = 0.14
    pi = 0
    while t_p < 82.35:
        fade_p = max(0.0, 1.0 - (t_p - 78.0) / 4.5)
        add_clock_tick(
            dry, wet, t_p,
            note="B5" if pi % 2 == 0 else "F#6",
            level=0.036 * fade_p,
            decay_ms=38.0 + 18.0 * (1.0 - fade_p),
            pan=-0.20 if pi % 2 == 0 else 0.20,
            wet_send=0.25,
        )
        t_p += step
        step *= 1.045
        pi += 1

    # =========================================================================
    # EPILOGUE (83.0 – 90.0s): Full-Chip & Golden met5 Logo Finale
    # Noble, calm resolving Cadd9 -> Eadd9 (warm Picardy E-major!) fading to complete silence by 89.8s
    # =========================================================================
    add_analog_pad_chord(dry, wet, 82.80, 85.40, ["C2", "G2", "D3", "E3", "G3"], level=0.155, brightness=0.64, fade_in_s=0.60, fade_out_s=1.10, wet_send=0.48)
    add_analog_pad_chord(dry, wet, 84.45, 89.45, ["E2", "B2", "G#3", "B3", "F#4"], level=0.165, brightness=0.66, fade_in_s=1.00, fade_out_s=2.60, wet_send=0.52)

    add_sub_bloom(dry, wet, 83.00, 84.90, "C2", level=0.068, fade_in_s=0.40, fade_out_s=0.65)
    add_sub_bloom(dry, wet, 84.65, 88.80, "E2", level=0.078, fade_in_s=0.65, fade_out_s=2.10)

    # 83.00s: Luminous Cadd9
    add_piano_chord(dry, wet, 83.00, ["C2", "G2", "D3", "E3", "G3", "D4", "G4"], vel=0.58, dur_s=2.20, strum_s=0.036, brightness=0.96, wet_send=0.46)
    add_piano_note(dry, wet, 83.95, "F#4", vel=0.46, dur_s=1.15, brightness=0.94, wet_send=0.46)

    # 84.70s: Radiant Picardy E-major resolution -> Eadd9 (glowing like golden met5 logo!)
    add_piano_chord(
        dry, wet, 84.70,
        ["E2", "B2", "E3", "G#3", "B3", "F#4", "G#4", "B4", "E5"],
        vel=0.60, dur_s=3.80, strum_s=0.042, brightness=0.98, wet_send=0.52,
    )
    add_crystalline_chime(dry, wet, 84.98, "G#5", level=0.060, dur_s=2.60, pan=-0.16, wet_send=0.58)
    add_crystalline_chime(dry, wet, 85.30, "E6", level=0.052, dur_s=2.70, pan=0.18, wet_send=0.60)

    # Final tender high felt-piano whisper floating into silence
    add_piano_note(dry, wet, 86.25, "F#5", vel=0.34, dur_s=2.10, brightness=0.88, pan=0.10, wet_send=0.54)
    add_piano_note(dry, wet, 86.95, "E5", vel=0.30, dur_s=2.15, brightness=0.84, pan=0.00, wet_send=0.56)

    return dry, wet


# ---------------------------------------------------------------------------
# Mastering Chain: DC-Offset Removal, Smooth Soft Limiting, Exact Fades
# ---------------------------------------------------------------------------

def remove_dc_and_subsonic(stereo: np.ndarray) -> np.ndarray:
    """Zero-phase FFT high-pass (gentle taper 16-26 Hz) + exact mean removal."""
    n = stereo.shape[0]
    n_fft = 1 << (n - 1).bit_length()
    freqs = np.fft.rfftfreq(n_fft, d=1.0 / SR)

    # Smooth raised-cosine high-pass from 16 Hz (0.0) to 26 Hz (1.0)
    hp = np.ones_like(freqs)
    hp[freqs <= 16.0] = 0.0
    trans = (freqs > 16.0) & (freqs < 26.0)
    hp[trans] = 0.5 * (1.0 - np.cos(math.pi * (freqs[trans] - 16.0) / 10.0))

    # Gentle ultrasonic air polish (smoothly rolls off 16.5-20 kHz to prevent any harshness)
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
    """Combine dry + FDN reverb, clean DC, apply stereo-linked soft limiting near -1.5 dBFS."""
    reverb = apply_fdn_reverb(wet)
    mix = dry + reverb

    # Remove DC offset & sub-audible rumble cleanly
    mix = remove_dc_and_subsonic(mix)

    # Smooth musical start/end fades (35 ms start fade + graceful epilogue fade to exact silence by 89.80s)
    fade_in_n = int(round(0.035 * SR))
    fi_curve = 0.5 * (1.0 - np.cos(math.pi * np.arange(fade_in_n) / fade_in_n))
    mix[:fade_in_n, 0] *= fi_curve
    mix[:fade_in_n, 1] *= fi_curve

    # Graceful final fade-out from 87.2s to 89.80s, and guaranteed exact silence 89.80s..90.00s
    fo_start = int(round(87.20 * SR))
    fo_end = int(round(89.80 * SR))
    fo_len = fo_end - fo_start
    # Squared raised-cosine curve sounds remarkably natural & organic to the ear
    u_fo = np.arange(fo_len, dtype=np.float64) / fo_len
    fo_curve = (0.5 * (1.0 + np.cos(math.pi * u_fo))) ** 1.35
    mix[fo_start:fo_end, 0] *= fo_curve
    mix[fo_start:fo_end, 1] *= fo_curve
    mix[fo_end:, :] = 0.0

    # Normalize cleanly and apply transparent stereo-linked soft-knee limiter targeting -1.50 dBFS peak
    target_peak = 10.0 ** (-1.50 / 20.0)  # 0.841395 (< 0.88 strictly!)
    raw_peak = float(np.max(np.abs(mix)))
    if raw_peak > 1e-9:
        # Drive very gently into soft knee (~1.06x) so peaks are silky without squashing dynamics
        mix *= (target_peak * 1.06) / raw_peak

    # Stereo-linked smooth soft knee limiter (threshold = 0.74, ceiling = target_peak)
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

    # Final exact peak calibration right at -1.50 dBFS (never exceeding 0.85, zero clipping!)
    final_peak = float(np.max(np.abs(mix)))
    if final_peak > 1e-9:
        mix *= target_peak / final_peak

    # Final DC verification & guaranteed silence at exact start/end edges
    mix[0, :] = 0.0
    mix[fo_end:, :] = 0.0
    return mix


def write_wav_16bit(path: Path, stereo: np.ndarray) -> None:
    """Write stereo float64 [-1, 1] buffer to 16-bit PCM WAV with triangular dither."""
    path.parent.mkdir(parents=True, exist_ok=True)
    # TPDF dither at +-1 LSB for clean 16-bit quantization in quiet fades (masked out during digital silence)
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
# Programmatic WAV Verification
# ---------------------------------------------------------------------------

SEGMENTS: List[Tuple[str, float, float]] = [
    ("Prologue (3D Silicon Unfold)",          0.0, 11.0),
    ("Act I-a (5-Block Crystalline Arp)",    11.0, 15.0),
    ("Act I-b (Silicon Drop-In Bloom)",      15.0, 18.0),
    ("Act I-c (156.9 MHz Pulse Warm-Up)",    18.0, 20.0),
    ("Act I-d (Ritardando -> Bsus4)",        20.0, 22.0),
    ("Act II-1 (BPU + 25s TAGE Sparkle)",    22.0, 29.0),
    ("Act II-2 (Rename WAW Twin Voices)",    29.0, 37.0),
    ("Act II-3 (OoO Overtake + 3D CDB)",     37.0, 46.0),
    ("Act II-4a (MISPRED FLUSH - SOMBER)",   46.0, 52.0),
    ("  └─ Quiet Breath Sub-Window",         47.5, 50.5),
    ("Act II-4b (TAGE Learn & Recovery)",    52.0, 57.0),
    ("Act II-5 (32-ROB 2-Wide Commit)",      57.0, 66.0),
    ("Act III-a (Exp Accel 0.5Hz->156.9M)",  66.0, 73.0),
    ("Act III-b (Sv32 TLB 2.79x Lydian)",    73.0, 78.0),
    ("Act III-c (Linux BusyBox Boot)",       78.0, 83.0),
    ("Epilogue (Cadd9 -> Eadd9 Finale)",     83.0, 90.0),
    ("  └─ Final Silence Check",             89.8, 90.0),
]


def verify_wav(path: Path) -> bool:
    """Read back WAV file and verify duration, format, peak, DC offset, and storyboard dynamics."""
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

    print(f"=== WAV Verification: {path.relative_to(ROOT)} ===")
    print(f"  Format   : {sr} Hz, {sw * 8}-bit PCM, {ch} ch")
    print(f"  Frames   : {nframes:,} (exact duration = {dur:.6f} s)")
    print(f"  Peak     : {peak_lin:.5f} ({peak_db:.2f} dBFS), clipped samples = {clipped}")
    print(f"  DC Offset: L={dc_l:+.2e}, R={dc_r:+.2e}")
    print("  Segment RMS / Peak Profile:")

    seg_rms: Dict[str, float] = {}
    for label, t0, t1 in SEGMENTS:
        i0 = int(round(t0 * sr))
        i1 = int(round(t1 * sr))
        sl = data[i0:i1]
        rms = math.sqrt(float(np.mean(sl ** 2)))
        pk = float(np.max(np.abs(sl)))
        rms_db = 20.0 * math.log10(max(rms, 1e-12))
        pk_db = 20.0 * math.log10(max(pk, 1e-12))
        seg_rms[label] = rms_db
        print(f"    [{t0:4.1f}s – {t1:4.1f}s] {label:<36s} RMS={rms_db:7.2f} dBFS  Peak={pk_db:7.2f} dBFS")

    # Sanity gates
    rms_ooo = seg_rms["Act II-3 (OoO Overtake + 3D CDB)"]
    rms_flush = seg_rms["Act II-4a (MISPRED FLUSH - SOMBER)"]
    rms_breath = seg_rms["  └─ Quiet Breath Sub-Window"]
    rms_rob = seg_rms["Act II-5 (32-ROB 2-Wide Commit)"]
    rms_end = seg_rms["  └─ Final Silence Check"]

    drop_vs_ooo = rms_ooo - rms_flush
    drop_vs_rob = rms_rob - rms_flush

    ok = True
    checks = [
        ("Exact frame count (3,969,000)", nframes == N_SAMPLES),
        ("Exact sample rate (44100 Hz)", sr == SR),
        ("Stereo 16-bit PCM", ch == 2 and sw == 2),
        ("Peak < 0.88 & zero clipping", peak_lin < 0.88 and clipped == 0),
        ("Peak near -1.5 dBFS (-2.0..-1.1)", -2.0 <= peak_db <= -1.1),
        ("Clean DC offset (< 1e-4)", abs(dc_l) < 1e-4 and abs(dc_r) < 1e-4),
        (f"Somber flush (46-52s) quieter than OoO (37-46s) by >= 5 dB (got {drop_vs_ooo:.2f} dB)", drop_vs_ooo >= 5.0),
        (f"Somber flush (46-52s) quieter than ROB (57-66s) by >= 5 dB (got {drop_vs_rob:.2f} dB)", drop_vs_rob >= 5.0),
        (f"Quiet breath (47.5-50.5s) hushed (< -25 dBFS, got {rms_breath:.2f} dBFS)", rms_breath < -25.0),
        (f"Final silence (89.8-90.0s) complete (< -90 dBFS, got {rms_end:.2f} dBFS)", rms_end < -90.0),
    ]
    print("  Gate Checks:")
    for desc, passed in checks:
        mark = "PASS" if passed else "FAIL"
        print(f"    [{mark}] {desc}")
        if not passed:
            ok = False
    return ok


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Synthesize CoreKernel-O2 90s showcase soundtrack.")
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
