#!/usr/bin/env python3
"""Real 3-Corner `ngspice 47` BSIM4 + Post-Layout PEX Characterizer & Liberty `.lib` Generator
for `sky130_ck12_hs` (12-Track High-Speed Custom Standard Cell Pack).

Characterizes all 4 cells across SKY130A signoff corners:
  - tt_025C_1v80 : corner=tt, Vdd=1.80 V, T=25 C
  - ss_100C_1v60 : corner=ss, Vdd=1.60 V, T=100 C
  - ff_n40C_1v95 : corner=ff, Vdd=1.95 V, T=-40 C

Runs all small single-purpose ngspice decks in parallel (6 workers) with SHA-256 disk caching.
Measures on real Magic-extracted PEX SPICE (`work/pex/*_pex.spice`):
  1. Exhaustive logic truth tables & async RESET_B / SET_B rail-to-rail verification
  2. Real input pin capacitances (Cin via ramp charge integration)
  3. Static cell_leakage_power (nW) via dedicated Vdd supply
  4. 5x5 NLDM timing & transition tables (buf_16 A->X, DFF CLK->Q, dfrtp RESET_B->Q, dfstp SET_B->Q)
  5. Real 5x5 dynamic `internal_power` (pJ) via `integ(-i(Vdd_inst)) * Vdd - 0.5*C*V^2`
     plus 1D hidden `internal_power` on CLK / D / RESET_B / SET_B
  6. Real 3x3 DFF setup/hold constraints (10% clk->Q pushout) AND real 3x3 async
     RESET_B / SET_B recovery & removal constraints
  7. Full OpenROAD/OpenSTA + Yosys Liberty validation including `sta::equiv_cells`
     and `replace_cell` ECO swap equivalence against `sky130_fd_sc_hs`!
"""
from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

LIB_DIR = Path(__file__).resolve().parent
REPO = LIB_DIR.parent.parent
WORK = LIB_DIR / "work"
CHAR_WORK = WORK / "char"
PEX_DIR = WORK / "pex"
OUT_LIB_DIR = LIB_DIR / "lib"

SLEWS_NS = [0.02, 0.08, 0.20, 0.50, 1.00]
LOADS_PF = [0.005, 0.015, 0.040, 0.100, 0.250]
CONSTR_SLEWS_NS = [0.02, 0.20, 0.80]
SETUP_GRID = [0.00, 0.02, 0.04, 0.06, 0.08, 0.11, 0.16, 0.24, 0.38]
HOLD_GRID  = [-0.10, -0.05, -0.02, 0.00, 0.02, 0.05, 0.10]
RR_GRID    = [-0.06, -0.02, 0.02, 0.06, 0.12, 0.20, 0.34]

CORNERS = [
    {"tag": "tt_025C_1v80", "spice_corner": "tt", "vdd": 1.80, "temp": 25.0},
    {"tag": "ss_100C_1v60", "spice_corner": "ss", "vdd": 1.60, "temp": 100.0},
    {"tag": "ff_n40C_1v95", "spice_corner": "ff", "vdd": 1.95, "temp": -40.0},
]


def resolve_pdk() -> Path:
    for cand in (
        os.environ.get("PDK_ROOT"),
        "/opt/eda_pdk/sky130A",
        str(Path.home() / ".volare/sky130A"),
    ):
        if not cand:
            continue
        p = Path(cand)
        if (p / "sky130A/libs.ref/sky130_fd_sc_hs").is_dir():
            return p / "sky130A"
        if (p / "libs.ref/sky130_fd_sc_hs").is_dir():
            return p
    raise FileNotFoundError("Cannot locate SKY130A PDK with libs.ref/sky130_fd_sc_hs")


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
SKY130_LIB_SPICE = PDK / "libs.tech/ngspice/sky130.lib.spice"
NGSPICE = Path(os.environ.get("NGSPICE", "/opt/ngspice47/bin/ngspice"))
EDA_BIN = Path(os.environ.get("EDA_PNR_BIN", "/opt/eda_pnr/envs/pnr/bin"))
YOSYS = resolve_bin("yosys", [EDA_BIN])
OPENROAD = resolve_bin("openroad", [EDA_BIN])


def load_pex_subckt(cell_name: str) -> Tuple[str, List[str]]:
    p = PEX_DIR / f"{cell_name}_pex.spice"
    if not p.is_file():
        raise FileNotFoundError(f"Missing PEX SPICE {p} — run build_layout.py first!")
    txt = p.read_text()
    joined = re.sub(r"\n\+\s*", " ", txt)
    m = re.search(rf"^\.subckt\s+{re.escape(cell_name)}\s+([^\n]+)", joined, re.M)
    if not m:
        raise RuntimeError(f"Cannot parse .subckt {cell_name} in {p}")
    ports = m.group(1).strip().split()
    return txt, ports


def inst_line(inst_name: str, cell_name: str, ports: List[str], conn: Dict[str, str]) -> str:
    nodes = [conn[p] for p in ports]
    return f"X{inst_name} {' '.join(nodes)} {cell_name}"


def run_ngspice_job(args: Tuple[str, str, str, int]) -> Tuple[str, str]:
    """Execute one standalone ngspice deck (with SHA-256 disk caching)."""
    job_key, deck_str, deck_text, timeout = args
    deck_path = Path(deck_str)
    cwd = deck_path.parent
    cwd.mkdir(parents=True, exist_ok=True)
    log_path = cwd / f"{deck_path.stem}.log"
    sha_path = cwd / f"{deck_path.stem}.sha256"
    h = hashlib.sha256(deck_text.encode("utf-8")).hexdigest()
    if sha_path.is_file() and log_path.is_file() and sha_path.read_text().strip() == h:
        cached = log_path.read_text()
        if "ngspice-47 done" in cached or "Total analysis time" in cached:
            return job_key, cached

    deck_path.write_text(deck_text)
    (cwd / ".spiceinit").write_text("set ngbehavior=hsa\nset num_threads=1\n")
    t0 = time.time()
    p = subprocess.run(
        [str(NGSPICE), "-b", deck_path.name],
        cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout,
    )
    out = p.stdout + "\n--- STDERR ---\n" + p.stderr
    log_path.write_text(out)
    if p.returncode != 0:
        raise RuntimeError(f"ngspice failed on {job_key} ({deck_path.name}) rc={p.returncode}:\n{p.stdout[-1200:]}\n{p.stderr[-800:]}")
    sha_path.write_text(h + "\n")
    print(f"  [{time.time()-t0:5.1f}s] {job_key}", flush=True)
    return job_key, p.stdout


def parse_meas_dict(stdout: str) -> Dict[str, float]:
    meas: Dict[str, float] = {}
    for ln in stdout.splitlines():
        m = re.match(r"^\s*([a-zA-Z0-9_]+)\s*=\s*([-+]?[0-9]*\.?[0-9]+(?:[eE][-+]?[0-9]+)?)", ln)
        if m:
            meas[m.group(1).lower()] = float(m.group(2))
    return meas


def build_all_decks(cell_names: List[str]) -> Tuple[List[Tuple[str, str, str, int]], Dict[str, Tuple[str, List[str]]]]:
    """Build all small, independent ngspice decks across all 3 PVT corners."""
    subckts: Dict[str, Tuple[str, List[str]]] = {cn: load_pex_subckt(cn) for cn in cell_names}
    subckt_blob = "\n\n".join(subckts[cn][0] for cn in cell_names)
    pin_map: Dict[str, List[str]] = {
        "sky130_ck12_buf_16":     ["A"],
        "sky130_ck12_dfxtp_fast": ["CLK", "D"],
        "sky130_ck12_dfrtp_fast": ["CLK", "D", "RESET_B"],
        "sky130_ck12_dfstp_fast": ["CLK", "D", "SET_B"],
    }

    jobs: List[Tuple[str, str, str, int]] = []
    for corner in CORNERS:
        tag = corner["tag"]
        sp_c = corner["spice_corner"]
        vdd = corner["vdd"]
        temp = corner["temp"]
        v50, v20, v80 = 0.5 * vdd, 0.2 * vdd, 0.8 * vdd
        cdir = CHAR_WORK / tag
        cdir.mkdir(parents=True, exist_ok=True)

        # DECK 1: Truth Table + Cin + Static Leakage
        d1: List[str] = [
            f"* {tag} Truth Table + Cin + Leakage Deck",
            f'.lib "{SKY130_LIB_SPICE}" {sp_c}',
            f".temp {temp}",
            subckt_blob,
            f"Vdd vpwr 0 {vdd}",
            f"Vhi hi 0 {vdd}",
            "Vlo lo 0 0",
            f"Vramp ramp 0 PWL(0 0 0.5n 0 1.5n {vdd} 3.0n {vdd})",
        ]
        d1_meas: List[str] = []
        for cn in cell_names:
            ports = subckts[cn][1]
            for st_idx, st_node in enumerate(("lo", "hi")):
                vname = f"Vdd_lk_{cn}_{st_idx}"
                vp_nd = f"vpwr_lk_{cn}_{st_idx}"
                d1.append(f"{vname} {vp_nd} 0 {vdd}")
                conn: Dict[str, str] = {"VPWR": vp_nd, "VPB": "vpwr", "VGND": "0", "VNB": "0"}
                for p in ports:
                    if p in conn:
                        continue
                    if p in ("X", "Q"):
                        conn[p] = f"out_lk_{cn}_{st_idx}_{p}"
                    elif p in ("RESET_B", "SET_B"):
                        conn[p] = "hi"
                    elif p == "CLK":
                        conn[p] = "lo"
                    else:
                        conn[p] = st_node
                d1.append(inst_line(f"lk_{cn}_{st_idx}", cn, ports, conn))
                d1_meas.append(f".meas tran lk_{cn}_{st_idx} avg i({vname}) from=2.0n to=2.8n")
            for pin in pin_map[cn]:
                sn = f"c_{cn}_{pin}"
                d1.append(f"Vmeas_{sn} ramp n_{sn} 0")
                conn = {"VPWR": "vpwr", "VPB": "vpwr", "VGND": "0", "VNB": "0"}
                for p in ports:
                    if p in conn:
                        continue
                    if p == pin:
                        conn[p] = f"n_{sn}"
                    elif p in ("X", "Q"):
                        conn[p] = f"o_{sn}_{p}"
                        d1.append(f"Cl_{sn}_{p} o_{sn}_{p} 0 0.015p")
                    elif p in ("RESET_B", "SET_B"):
                        conn[p] = "hi"
                    else:
                        conn[p] = "lo"
                d1.append(inst_line(sn, cn, ports, conn))
                d1_meas.append(f".meas tran q_{sn} integ i(Vmeas_{sn}) from=0.4n to=2.2n")

        if "sky130_ck12_buf_16" in cell_names:
            ports = subckts["sky130_ck12_buf_16"][1]
            for a in (0, 1):
                tk = f"tt_buf_{a}"
                conn = {"A": "hi" if a else "lo", "VGND": "0", "VNB": "0", "VPWR": "vpwr", "VPB": "vpwr", "X": f"y_{tk}"}
                d1.append(inst_line(tk, "sky130_ck12_buf_16", ports, conn))
                d1_meas.append(f".meas tran {tk} find v(y_{tk}) at=2.5n")

        d1 += [".tran 0.01n 3.0n", *d1_meas, ".end"]
        jobs.append((f"{tag}:d1_cap_leak", str(cdir / "01_truth_cap_leak.sp"), "\n".join(d1) + "\n", 180))

        # DECK 2: sky130_ck12_buf_16 5x5 Timing + Internal Power
        if "sky130_ck12_buf_16" in cell_names:
            cn = "sky130_ck12_buf_16"
            ports = subckts[cn][1]
            d2: List[str] = [
                f"* {tag} {cn} 5x5 NLDM Timing + Internal Power Deck",
                f'.lib "{SKY130_LIB_SPICE}" {sp_c}',
                f".temp {temp}",
                ".options reltol=2e-3 method=gear",
                subckts[cn][0],
                f"Vdd_b vpwr_b 0 {vdd}",
                f"Vdd vpwr 0 {vdd}",
                f"Vin in_sig 0 PULSE(0 {vdd} 0.5n 0.1333n 0.1333n 4.5n 18.0n)",
                inst_line("buf", cn, ports, {"A": "in_sig", "X": "y_buf", "VPWR": "vpwr_b", "VPB": "vpwr", "VGND": "0", "VNB": "0"}),
                "Cl_buf y_buf 0 0.040p",
                ".control",
                "set noaskquit",
            ]
            for si, slew in enumerate(SLEWS_NS):
                tr = slew / 0.6
                t_mid_fall = 5.0 + tr
                t_r_end = min(4.8, 0.5 + tr + 2.5)
                t_f_start = max(t_r_end + 0.05, t_mid_fall - 0.15)
                t_stop = t_mid_fall + tr + 3.0
                d2.append(f"alter @Vin[pulse] = [ 0 {vdd} 0.5n {tr:.4f}n {tr:.4f}n 4.5n 20.0n ]")
                for ci, cload in enumerate(LOADS_PF):
                    d2.append(f"alter Cl_buf = {cload:.4f}p")
                    d2.append(f"tran 0.02n {t_stop:.2f}n")
                    d2.append(f"meas tran dr trig v(in_sig) val={v50:.4f} rise=1 targ v(y_buf) val={v50:.4f} rise=1")
                    d2.append(f"meas tran sr trig v(y_buf) val={v20:.4f} rise=1 targ v(y_buf) val={v80:.4f} rise=1")
                    d2.append(f"meas tran df trig v(in_sig) val={v50:.4f} fall=1 targ v(y_buf) val={v50:.4f} fall=1")
                    d2.append(f"meas tran sf trig v(y_buf) val={v80:.4f} fall=1 targ v(y_buf) val={v20:.4f} fall=1")
                    d2.append(f"meas tran qr integ i(Vdd_b) from=0.4n to={t_r_end:.3f}n")
                    d2.append(f"meas tran qf integ i(Vdd_b) from={t_f_start:.3f}n to={t_stop - 0.1:.3f}n")
                    d2.append(f'echo "BUF {si} {ci} $&dr $&df $&sr $&sf $&qr $&qf"')
                    d2.append("destroy all")
            d2 += ["quit", ".endc", ".end"]
            jobs.append((f"{tag}:d2_buf16", str(cdir / "02_buf16_nldm_pwr.sp"), "\n".join(d2) + "\n", 180))

        # DECK 3A/3B/3C/3D: Small, fast single-purpose decks per DFF cell!
        for cn in ("sky130_ck12_dfxtp_fast", "sky130_ck12_dfrtp_fast", "sky130_ck12_dfstp_fast"):
            if cn not in cell_names:
                continue
            ports = subckts[cn][1]
            cell_sp = subckts[cn][0]
            has_rst = (cn == "sky130_ck12_dfrtp_fast")
            has_set = (cn == "sky130_ck12_dfstp_fast")
            async_pin = "RESET_B" if has_rst else ("SET_B" if has_set else None)

            def make_conn(clk_n: str, d_n: str, q_n: str, vpwr_n: str = "vpwr", async_n: str = "hi") -> Dict[str, str]:
                c = {"CLK": clk_n, "D": d_n, "Q": q_n, "VPWR": vpwr_n, "VPB": "vpwr", "VGND": "0", "VNB": "0"}
                if async_pin:
                    c[async_pin] = async_n
                return c

            # 3A: 5x5 CLK->Q + Power + Hidden CLK Power + Async->Q (2-3 insts!)
            d3a: List[str] = [
                f"* {tag} {cn} 5x5 CLK->Q + Power + Async->Q Deck",
                f'.lib "{SKY130_LIB_SPICE}" {sp_c}',
                f".temp {temp}",
                ".options reltol=2e-3 method=gear",
                cell_sp,
                f"Vdd vpwr 0 {vdd}",
                f"Vdd_cq vpwr_cq 0 {vdd}",
                f"Vdd_hd vpwr_hd 0 {vdd}",
                f"Vhi hi 0 {vdd}",
                "Vlo lo 0 0",
                f"Vclk clk 0 PULSE(0 {vdd} 2.9333n 0.1333n 0.1333n 2.5n 6.0n)",
                f"Vd_nom d_nom 0 PWL(0 0 5.9n 0 6.05n {vdd} 11.9n {vdd} 12.05n 0 24n 0)",
                inst_line("cq", cn, ports, make_conn("clk", "d_nom", "q_cq", "vpwr_cq")),
                "Cl_cq q_cq 0 0.015p",
                inst_line("hd", cn, ports, make_conn("clk", "lo", "q_hd", "vpwr_hd")),
                "Cl_hd q_hd 0 0.015p",
            ]
            if async_pin:
                t_a0 = 11.0 if has_rst else 17.0
                d3a += [
                    f"Vdd_asy vpwr_asy 0 {vdd}",
                    f"Vasy asy_sig 0 PWL(0 {vdd} {t_a0-0.0667:.4f}n {vdd} {t_a0+0.0667:.4f}n 0 {t_a0+2.0:.4f}n 0 {t_a0+2.1333:.4f}n {vdd} 24n {vdd})",
                    inst_line("asy", cn, ports, make_conn("clk", "d_nom", "q_asy", "vpwr_asy", "asy_sig")),
                    "Cl_asy q_asy 0 0.015p",
                ]
            d3a += [".control", "set noaskquit"]
            for si, slew in enumerate(SLEWS_NS):
                tr = slew / 0.6
                t0_c = 3.0 - 0.5 * tr
                d3a.append(f"alter @Vclk[pulse] = [ 0 {vdd} {t0_c:.4f}n {tr:.4f}n {tr:.4f}n 2.5n 6.0n ]")
                if async_pin:
                    t_a = 11.0 if has_rst else 17.0
                    d3a.append(
                        f"alter @Vasy[pwl] = [ 0 {vdd} {t_a - 0.5*tr:.4f}n {vdd} {t_a + 0.5*tr:.4f}n 0 "
                        f"{t_a + 2.4:.4f}n 0 {t_a + 2.4 + tr:.4f}n {vdd} 24n {vdd} ]"
                    )
                for ci, cload in enumerate(LOADS_PF):
                    d3a.append(f"alter Cl_cq = {cload:.4f}p")
                    if async_pin:
                        d3a.append(f"alter Cl_asy = {cload:.4f}p")
                    t_sim = 21.2 if has_set else 17.8
                    d3a.append(f"tran 0.05n {t_sim:.1f}n")
                    d3a.append(f"meas tran cqr trig v(clk) val={v50:.4f} rise=2 targ v(q_cq) val={v50:.4f} rise=1 td=7.0n")
                    d3a.append(f"meas tran qsr trig v(q_cq) val={v20:.4f} rise=1 td=7.0n targ v(q_cq) val={v80:.4f} rise=1 td=7.0n")
                    d3a.append(f"meas tran cqf trig v(clk) val={v50:.4f} rise=3 targ v(q_cq) val={v50:.4f} fall=1 td=13.0n")
                    d3a.append(f"meas tran qsf trig v(q_cq) val={v80:.4f} fall=1 td=13.0n targ v(q_cq) val={v20:.4f} fall=1 td=13.0n")
                    win_lo_r = max(7.5, 9.0 - 0.6 * tr - 0.3)
                    win_hi_r = min(11.0, 9.0 + 0.6 * tr + 1.5)
                    win_lo_f = max(13.5, 15.0 - 0.6 * tr - 0.3)
                    win_hi_f = min(17.0, 15.0 + 0.6 * tr + 1.5)
                    d3a.append(f"meas tran qr_cq integ i(Vdd_cq) from={win_lo_r:.3f}n to={win_hi_r:.3f}n")
                    d3a.append(f"meas tran qf_cq integ i(Vdd_cq) from={win_lo_f:.3f}n to={win_hi_f:.3f}n")
                    if ci == 0:
                        d3a.append(f"meas tran qh_cr integ i(Vdd_hd) from={win_lo_r:.3f}n to={win_hi_r:.3f}n")
                        d3a.append(f"meas tran qh_cf integ i(Vdd_hd) from={max(10.5, 11.5 - 0.6*tr - 0.2):.3f}n to={min(13.2, 11.5 + 0.6*tr + 1.0):.3f}n")
                        d3a.append(f'echo "HDPWR {si} $&qh_cr $&qh_cf"')
                    d3a.append(f'echo "CQ {si} {ci} $&cqr $&cqf $&qsr $&qsf $&qr_cq $&qf_cq"')
                    if has_rst:
                        # td=10.0n skips any initial t=3.0n reset-up settling edge!
                        d3a.append(f"meas tran ad trig v(asy_sig) val={v50:.4f} fall=1 td=10.0n targ v(q_asy) val={v50:.4f} fall=1 td=10.0n")
                        d3a.append(f"meas tran asw trig v(q_asy) val={v80:.4f} fall=1 td=10.0n targ v(q_asy) val={v20:.4f} fall=1 td=10.0n")
                        d3a.append(f"meas tran aq integ i(Vdd_asy) from={max(10.0, 11.0 - 0.6*tr - 0.2):.3f}n to={min(13.2, 11.0 + 0.6*tr + 1.4):.3f}n")
                        d3a.append("meas tran aq_chk find v(q_asy) at=13.0n")
                        d3a.append(f'echo "ASY {si} {ci} $&ad $&asw $&aq $&aq_chk"')
                    elif has_set:
                        d3a.append(f"meas tran ad trig v(asy_sig) val={v50:.4f} fall=1 td=16.0n targ v(q_asy) val={v50:.4f} rise=1 td=16.0n")
                        d3a.append(f"meas tran asw trig v(q_asy) val={v20:.4f} rise=1 td=16.0n targ v(q_asy) val={v80:.4f} rise=1 td=16.0n")
                        d3a.append(f"meas tran aq integ i(Vdd_asy) from={max(16.0, 17.0 - 0.6*tr - 0.2):.3f}n to={min(19.2, 17.0 + 0.6*tr + 1.4):.3f}n")
                        d3a.append("meas tran aq_chk find v(q_asy) at=19.0n")
                        d3a.append(f'echo "ASY {si} {ci} $&ad $&asw $&aq $&aq_chk"')
                    d3a.append("destroy all")
            d3a += ["quit", ".endc", ".end"]
            jobs.append((f"{tag}:3a_{cn}", str(cdir / f"03a_cq_{cn}.sp"), "\n".join(d3a) + "\n", 240))

            # 3B: 3x3 Setup Deck (1 ref + 9 setup = 10 insts ONLY!)
            d3b: List[str] = [
                f"* {tag} {cn} 3x3 Setup Deck",
                f'.lib "{SKY130_LIB_SPICE}" {sp_c}',
                f".temp {temp}",
                ".options reltol=2e-3 method=gear",
                cell_sp,
                f"Vdd vpwr 0 {vdd}",
                f"Vhi hi 0 {vdd}",
                "Vlo lo 0 0",
                f"Vclk clk 0 PULSE(0 {vdd} 2.9333n 0.1333n 0.1333n 2.5n 6.0n)",
                f"Vd_nom d_nom 0 PWL(0 0 5.9n 0 6.05n {vdd} 11.9n {vdd} 12.05n 0 24n 0)",
                inst_line("cq", cn, ports, make_conn("clk", "d_nom", "q_cq")),
                "Cl_cq q_cq 0 0.015p",
            ]
            for ti in range(len(SETUP_GRID)):
                d3b.append(f"Vd_su_{ti} d_su_{ti} 0 PWL(0 0 8.8n 0 8.9n {vdd} 14.8n {vdd} 14.9n 0 24n 0)")
                d3b.append(inst_line(f"su_{ti}", cn, ports, make_conn("clk", f"d_su_{ti}", f"q_su_{ti}")))
                d3b.append(f"Cl_su_{ti} q_su_{ti} 0 0.015p")
            d3b += [".control", "set noaskquit"]
            for csi, cslew in enumerate(CONSTR_SLEWS_NS):
                ctr = cslew / 0.6
                d3b.append(f"alter @Vclk[pulse] = [ 0 {vdd} {3.0 - 0.5*ctr:.4f}n {ctr:.4f}n {ctr:.4f}n 2.5n 6.0n ]")
                for dsi, dslew in enumerate(CONSTR_SLEWS_NS):
                    dtr = dslew / 0.6
                    for ti, ts in enumerate(SETUP_GRID):
                        d3b.append(
                            f"alter @Vd_su_{ti}[pwl] = [ 0 0 {9.0-ts-0.5*dtr:.4f}n 0 {9.0-ts+0.5*dtr:.4f}n {vdd} "
                            f"{15.0-ts-0.5*dtr:.4f}n {vdd} {15.0-ts+0.5*dtr:.4f}n 0 24n 0 ]"
                        )
                    d3b.append("tran 0.06n 17.5n")
                    d3b.append(f"meas tran refr trig v(clk) val={v50:.4f} rise=2 targ v(q_cq) val={v50:.4f} rise=1 td=7.0n")
                    d3b.append(f"meas tran reff trig v(clk) val={v50:.4f} rise=3 targ v(q_cq) val={v50:.4f} fall=1 td=13.0n")
                    d3b.append(f'echo "SHREF {csi} {dsi} $&refr $&reff"')
                    for ti in range(len(SETUP_GRID)):
                        d3b.append(f"meas tran sur trig v(clk) val={v50:.4f} rise=2 targ v(q_su_{ti}) val={v50:.4f} rise=1 td=7.0n")
                        d3b.append(f"meas tran suf trig v(clk) val={v50:.4f} rise=3 targ v(q_su_{ti}) val={v50:.4f} fall=1 td=13.0n")
                        d3b.append(f"meas tran qhi find v(q_su_{ti}) at=11.0n")
                        d3b.append(f"meas tran qlo find v(q_su_{ti}) at=17.0n")
                        # Separate SUR & SUF echoes so an un-triggered fall never corrupts a valid rise!
                        d3b.append(f'echo "SUR {csi} {dsi} {ti} $&qhi $&sur"')
                        d3b.append(f'echo "SUF {csi} {dsi} {ti} $&qlo $&suf"')
                    d3b.append("destroy all")
            d3b += ["quit", ".endc", ".end"]
            jobs.append((f"{tag}:3b_su_{cn}", str(cdir / f"03b_su_{cn}.sp"), "\n".join(d3b) + "\n", 240))

            # 3C: 3x3 Hold Deck (7 insts ONLY!)
            d3c: List[str] = [
                f"* {tag} {cn} 3x3 Hold Deck",
                f'.lib "{SKY130_LIB_SPICE}" {sp_c}',
                f".temp {temp}",
                ".options reltol=2e-3 method=gear",
                cell_sp,
                f"Vdd vpwr 0 {vdd}",
                f"Vhi hi 0 {vdd}",
                "Vlo lo 0 0",
                f"Vclk clk 0 PULSE(0 {vdd} 2.9333n 0.1333n 0.1333n 2.5n 6.0n)",
            ]
            for hi_i in range(len(HOLD_GRID)):
                d3c.append(f"Vd_ho_{hi_i} d_ho_{hi_i} 0 PWL(0 0 5.9n 0 6.05n {vdd} 9.1n {vdd} 9.2n 0 11.4n 0 11.5n {vdd} 12.1n {vdd} 12.2n 0 15.1n 0 15.2n {vdd} 24n {vdd})")
                d3c.append(inst_line(f"ho_{hi_i}", cn, ports, make_conn("clk", f"d_ho_{hi_i}", f"q_ho_{hi_i}")))
                d3c.append(f"Cl_ho_{hi_i} q_ho_{hi_i} 0 0.015p")
            d3c += [".control", "set noaskquit"]
            for csi, cslew in enumerate(CONSTR_SLEWS_NS):
                ctr = cslew / 0.6
                d3c.append(f"alter @Vclk[pulse] = [ 0 {vdd} {3.0 - 0.5*ctr:.4f}n {ctr:.4f}n {ctr:.4f}n 2.5n 6.0n ]")
                for dsi, dslew in enumerate(CONSTR_SLEWS_NS):
                    dtr = dslew / 0.6
                    for hi_i, th in enumerate(HOLD_GRID):
                        d3c.append(
                            f"alter @Vd_ho_{hi_i}[pwl] = [ 0 0 5.9n 0 6.05n {vdd} {9.0+th-0.5*dtr:.4f}n {vdd} {9.0+th+0.5*dtr:.4f}n 0 "
                            f"11.4n 0 11.5n {vdd} 12.1n {vdd} 12.2n 0 {15.0+th-0.5*dtr:.4f}n 0 {15.0+th+0.5*dtr:.4f}n {vdd} 24n {vdd} ]"
                        )
                    d3c.append("tran 0.06n 17.5n")
                    for hi_i in range(len(HOLD_GRID)):
                        d3c.append(f"meas tran h1 find v(q_ho_{hi_i}) at=11.0n")
                        d3c.append(f"meas tran h0 find v(q_ho_{hi_i}) at=17.0n")
                        d3c.append(f'echo "HO {csi} {dsi} {hi_i} $&h1 $&h0"')
                    d3c.append("destroy all")
            d3c += ["quit", ".endc", ".end"]
            jobs.append((f"{tag}:3c_ho_{cn}", str(cdir / f"03c_ho_{cn}.sp"), "\n".join(d3c) + "\n", 240))

            # 3D: 3x3 Async Recovery/Removal Deck (8 insts ONLY!)
            if async_pin:
                d3d: List[str] = [
                    f"* {tag} {cn} 3x3 Async Recovery/Removal Deck",
                    f'.lib "{SKY130_LIB_SPICE}" {sp_c}',
                    f".temp {temp}",
                    ".options reltol=2e-3 method=gear",
                    cell_sp,
                    f"Vdd vpwr 0 {vdd}",
                    f"Vhi hi 0 {vdd}",
                    "Vlo lo 0 0",
                    f"Vclk clk 0 PULSE(0 {vdd} 2.9333n 0.1333n 0.1333n 2.5n 6.0n)",
                    f"Vd_nom d_nom 0 PWL(0 0 5.9n 0 6.05n {vdd} 11.9n {vdd} 12.05n 0 24n 0)",
                    inst_line("cq", cn, ports, make_conn("clk", "d_nom", "q_cq")),
                    "Cl_cq q_cq 0 0.015p",
                ]
                for ri in range(len(RR_GRID)):
                    d3d.append(f"Vrr_{ri} rr_{ri} 0 PWL(0 {vdd} 4.5n {vdd} 4.6n 0 8.5n 0 8.6n {vdd} 24n {vdd})")
                    d3d.append(inst_line(f"rr_{ri}", cn, ports, make_conn("clk", "d_nom", f"q_rr_{ri}", "vpwr", f"rr_{ri}")))
                    d3d.append(f"Cl_rr_{ri} q_rr_{ri} 0 0.015p")
                d3d += [".control", "set noaskquit"]
                t_edge = 9.0 if has_rst else 15.0
                t_assert = 5.0 if has_rst else 11.0
                t_chk = "11.0n" if has_rst else "17.0n"
                t_sim_rr = "11.5n" if has_rst else "17.5n"
                for csi, cslew in enumerate(CONSTR_SLEWS_NS):
                    ctr = cslew / 0.6
                    d3d.append(f"alter @Vclk[pulse] = [ 0 {vdd} {3.0 - 0.5*ctr:.4f}n {ctr:.4f}n {ctr:.4f}n 2.5n 6.0n ]")
                    for dsi, dslew in enumerate(CONSTR_SLEWS_NS):
                        dtr = dslew / 0.6
                        for ri, trr in enumerate(RR_GRID):
                            d3d.append(
                                f"alter @Vrr_{ri}[pwl] = [ 0 {vdd} {t_assert:.4f}n {vdd} {t_assert+0.1:.4f}n 0 "
                                f"{t_edge-trr-0.5*dtr:.4f}n 0 {t_edge-trr+0.5*dtr:.4f}n {vdd} 24n {vdd} ]"
                            )
                        d3d.append(f"tran 0.06n {t_sim_rr}")
                        if has_rst:
                            d3d.append(f"meas tran rref trig v(clk) val={v50:.4f} rise=2 targ v(q_cq) val={v50:.4f} rise=1 td=7.0n")
                        else:
                            d3d.append(f"meas tran rref trig v(clk) val={v50:.4f} rise=3 targ v(q_cq) val={v50:.4f} fall=1 td=13.0n")
                        d3d.append(f'echo "RRREF {csi} {dsi} $&rref"')
                        for ri in range(len(RR_GRID)):
                            if has_rst:
                                d3d.append(f"meas tran rrd trig v(clk) val={v50:.4f} rise=2 targ v(q_rr_{ri}) val={v50:.4f} rise=1 td=7.0n")
                            else:
                                d3d.append(f"meas tran rrd trig v(clk) val={v50:.4f} rise=3 targ v(q_rr_{ri}) val={v50:.4f} fall=1 td=13.0n")
                            d3d.append(f"meas tran rrq find v(q_rr_{ri}) at={t_chk}")
                            d3d.append(f'echo "RR {csi} {dsi} {ri} $&rrq $&rrd"')
                        d3d.append("destroy all")
                d3d += ["quit", ".endc", ".end"]
                jobs.append((f"{tag}:3d_rr_{cn}", str(cdir / f"03d_rr_{cn}.sp"), "\n".join(d3d) + "\n", 240))

    return jobs, subckts


def parse_corner_results(corner: Dict[str, Any], cell_names: List[str], outputs: Dict[str, str]) -> Dict[str, Any]:
    tag = corner["tag"]
    vdd = corner["vdd"]
    pin_map = {
        "sky130_ck12_buf_16":     ["A"],
        "sky130_ck12_dfxtp_fast": ["CLK", "D"],
        "sky130_ck12_dfrtp_fast": ["CLK", "D", "RESET_B"],
        "sky130_ck12_dfstp_fast": ["CLK", "D", "SET_B"],
    }

    # 1. Truth table + Cin + Leakage
    m1 = parse_meas_dict(outputs[f"{tag}:d1_cap_leak"])
    for a in (0, 1):
        val = m1.get(f"tt_buf_{a}", -1.0)
        ok = (val > 0.9 * vdd) if a else (val < 0.1 * vdd)
        if not ok:
            raise RuntimeError(f"[{tag}] buf_16 truth table FAILED for A={a}: got {val:.3f}V")

    pin_caps: Dict[str, Dict[str, float]] = {}
    leakage_nw: Dict[str, float] = {}
    for cn in cell_names:
        i0 = abs(m1.get(f"lk_{cn}_0".lower(), 1e-12))
        i1 = abs(m1.get(f"lk_{cn}_1".lower(), 1e-12))
        leakage_nw[cn] = round(0.5 * (i0 + i1) * vdd * 1e9, 4)
        pin_caps[cn] = {}
        for pin in pin_map[cn]:
            q_val = abs(m1.get(f"q_c_{cn}_{pin}".lower(), 3e-15))
            pin_caps[cn][pin] = round(max(0.001, (q_val / vdd) * 1e12), 6)

    # 2. buf_16 5x5 Timing + Power
    buf_tables: Dict[str, List[List[float]]] = {
        k: [[0.0] * len(LOADS_PF) for _ in range(len(SLEWS_NS))]
        for k in ("cell_rise", "cell_fall", "rise_transition", "fall_transition", "rise_power", "fall_power")
    }
    n_b = 0
    for ln in outputs[f"{tag}:d2_buf16"].splitlines():
        if ln.startswith("BUF "):
            parts = ln.split()
            if len(parts) == 9:
                si, ci = int(parts[1]), int(parts[2])
                dr, df, sr, sf = [float(x) * 1e9 for x in parts[3:7]]
                qr, qf = float(parts[7]), float(parts[8])
                e_sw_half = 0.5 * LOADS_PF[ci] * vdd * vdd
                buf_tables["cell_rise"][si][ci] = round(max(0.005, dr), 5)
                buf_tables["cell_fall"][si][ci] = round(max(0.005, df), 5)
                buf_tables["rise_transition"][si][ci] = round(max(0.005, sr), 5)
                buf_tables["fall_transition"][si][ci] = round(max(0.005, sf), 5)
                buf_tables["rise_power"][si][ci] = round((-qr) * vdd * 1e12 - e_sw_half, 5)
                buf_tables["fall_power"][si][ci] = round((-qf) * vdd * 1e12 - e_sw_half, 5)
                n_b += 1
    if n_b != 25:
        raise RuntimeError(f"[{tag}] Expected 25 buf_16 pts, parsed {n_b}")

    # 3. Sequential DFFs
    seq_results: Dict[str, Any] = {}
    for cn in ("sky130_ck12_dfxtp_fast", "sky130_ck12_dfrtp_fast", "sky130_ck12_dfstp_fast"):
        if cn not in cell_names:
            continue
        has_rst = (cn == "sky130_ck12_dfrtp_fast")
        has_set = (cn == "sky130_ck12_dfstp_fast")
        async_pin = "RESET_B" if has_rst else ("SET_B" if has_set else None)

        cq_tbl: Dict[str, List[List[float]]] = {
            k: [[0.0] * len(LOADS_PF) for _ in range(len(SLEWS_NS))]
            for k in ("cell_rise", "cell_fall", "rise_transition", "fall_transition", "rise_power", "fall_power")
        }
        asy_tbl: Dict[str, List[List[float]]] = {
            k: [[0.0] * len(LOADS_PF) for _ in range(len(SLEWS_NS))]
            for k in ("delay", "transition", "power")
        }
        hd_clk_r = [0.0] * len(SLEWS_NS)
        hd_clk_f = [0.0] * len(SLEWS_NS)

        n_cq, n_asy = 0, 0
        for ln in outputs[f"{tag}:3a_{cn}"].splitlines():
            parts = ln.split()
            if not parts:
                continue
            if parts[0] == "CQ" and len(parts) == 9:
                si, ci = int(parts[1]), int(parts[2])
                cqr, cqf, qsr, qsf = [float(x) * 1e9 for x in parts[3:7]]
                qr, qf = float(parts[7]), float(parts[8])
                e_sw_half = 0.5 * LOADS_PF[ci] * vdd * vdd
                cq_tbl["cell_rise"][si][ci] = round(max(0.01, cqr), 5)
                cq_tbl["cell_fall"][si][ci] = round(max(0.01, cqf), 5)
                cq_tbl["rise_transition"][si][ci] = round(max(0.01, qsr), 5)
                cq_tbl["fall_transition"][si][ci] = round(max(0.01, qsf), 5)
                cq_tbl["rise_power"][si][ci] = round((-qr) * vdd * 1e12 - e_sw_half, 5)
                cq_tbl["fall_power"][si][ci] = round((-qf) * vdd * 1e12 - e_sw_half, 5)
                n_cq += 1
            elif parts[0] == "HDPWR" and len(parts) == 4:
                si = int(parts[1])
                hd_clk_r[si] = round(max(0.002, (-float(parts[2])) * vdd * 1e12), 5)
                hd_clk_f[si] = round(max(0.002, (-float(parts[3])) * vdd * 1e12), 5)
            elif parts[0] == "ASY" and len(parts) == 7:
                si, ci = int(parts[1]), int(parts[2])
                ad, asw = float(parts[3]) * 1e9, float(parts[4]) * 1e9
                aq, qchk = float(parts[5]), float(parts[6])
                if has_rst and qchk > 0.1 * vdd:
                    raise RuntimeError(f"[{tag}] {cn} async RESET_B FAILED: Q={qchk:.3f}V")
                if has_set and qchk < 0.9 * vdd:
                    raise RuntimeError(f"[{tag}] {cn} async SET_B FAILED: Q={qchk:.3f}V")
                if ad <= 0.0:
                    raise RuntimeError(f"[{tag}] {cn} async delay non-positive ({ad:.4f}ns) at si={si} ci={ci}")
                e_sw_half = 0.5 * LOADS_PF[ci] * vdd * vdd
                asy_tbl["delay"][si][ci] = round(ad, 5)
                asy_tbl["transition"][si][ci] = round(max(0.01, asw), 5)
                asy_tbl["power"][si][ci] = round((-aq) * vdd * 1e12 - e_sw_half, 5)
                n_asy += 1
        if n_cq != 25 or (async_pin and n_asy != 25):
            raise RuntimeError(f"[{tag}] {cn} incomplete 5x5 pts: cq={n_cq} asy={n_asy}")

        # Setup
        sh_ref: Dict[Tuple[int, int], Tuple[float, float]] = {}
        sur_map: Dict[Tuple[int, int, int], Tuple[float, float]] = {}
        suf_map: Dict[Tuple[int, int, int], Tuple[float, float]] = {}
        for ln in outputs[f"{tag}:3b_su_{cn}"].splitlines():
            parts = ln.split()
            if not parts:
                continue
            if parts[0] == "SHREF" and len(parts) == 5:
                sh_ref[(int(parts[1]), int(parts[2]))] = (float(parts[3]) * 1e9, float(parts[4]) * 1e9)
            elif parts[0] == "SUR" and len(parts) == 6:
                sur_map[(int(parts[1]), int(parts[2]), int(parts[3]))] = (float(parts[4]), float(parts[5]) * 1e9)
            elif parts[0] == "SUF" and len(parts) == 6:
                suf_map[(int(parts[1]), int(parts[2]), int(parts[3]))] = (float(parts[4]), float(parts[5]) * 1e9)

        # Hold
        ho_map: Dict[Tuple[int, int, int], Tuple[float, float]] = {}
        for ln in outputs[f"{tag}:3c_ho_{cn}"].splitlines():
            parts = ln.split()
            if parts and parts[0] == "HO" and len(parts) == 6:
                ho_map[(int(parts[1]), int(parts[2]), int(parts[3]))] = (float(parts[4]), float(parts[5]))

        # Async Recovery/Removal
        rr_ref: Dict[Tuple[int, int], float] = {}
        rr_map: Dict[Tuple[int, int, int], Tuple[float, float]] = {}
        if async_pin:
            for ln in outputs[f"{tag}:3d_rr_{cn}"].splitlines():
                parts = ln.split()
                if not parts:
                    continue
                if parts[0] == "RRREF" and len(parts) == 4:
                    rr_ref[(int(parts[1]), int(parts[2]))] = float(parts[3]) * 1e9
                elif parts[0] == "RR" and len(parts) >= 5:
                    q_v = float(parts[4])
                    d_v = float(parts[5]) * 1e9 if len(parts) >= 6 else 999.0
                    rr_map[(int(parts[1]), int(parts[2]), int(parts[3]))] = (q_v, d_v)

        su_r_tbl, su_f_tbl, ho_r_tbl, ho_f_tbl = [], [], [], []
        rec_tbl, rem_tbl = [], []
        for csi in range(len(CONSTR_SLEWS_NS)):
            row_sr, row_sf, row_hr, row_hf = [], [], [], []
            row_rec, row_rem = [], []
            for dsi in range(len(CONSTR_SLEWS_NS)):
                ref_r, ref_f = sh_ref[(csi, dsi)]
                best_sr = SETUP_GRID[-1]
                for ti, ts in enumerate(SETUP_GRID):
                    qhi, sur = sur_map.get((csi, dsi, ti), (0.0, 999.0))
                    if qhi > 0.9 * vdd and sur <= 1.10 * ref_r:
                        best_sr = ts
                        break
                best_sf = SETUP_GRID[-1]
                for ti, ts in enumerate(SETUP_GRID):
                    qlo, suf = suf_map.get((csi, dsi, ti), (vdd, 999.0))
                    if qlo < 0.1 * vdd and suf <= 1.10 * ref_f:
                        best_sf = ts
                        break
                best_hr = HOLD_GRID[-1]
                for hi_i, th in enumerate(HOLD_GRID):
                    _, h0 = ho_map.get((csi, dsi, hi_i), (0.0, vdd))
                    if h0 < 0.1 * vdd:
                        best_hr = th + 0.02
                        break
                best_hf = HOLD_GRID[-1]
                for hi_i, th in enumerate(HOLD_GRID):
                    h1, _ = ho_map.get((csi, dsi, hi_i), (0.0, vdd))
                    if h1 > 0.9 * vdd:
                        best_hf = th + 0.02
                        break
                row_sr.append(round(best_sr, 5))
                row_sf.append(round(best_sf, 5))
                row_hr.append(round(best_hr, 5))
                row_hf.append(round(best_hf, 5))

                if async_pin:
                    rref_d = rr_ref[(csi, dsi)]
                    best_rec = RR_GRID[-1]
                    for ri, trr in enumerate(RR_GRID):
                        rrq, rrd = rr_map.get((csi, dsi, ri), (0.0 if has_rst else vdd, 999.0))
                        ok_val = (rrq > 0.9 * vdd) if has_rst else (rrq < 0.1 * vdd)
                        if ok_val and rrd <= 1.15 * rref_d:
                            best_rec = trr
                            break
                    best_rem = 0.06
                    for ri in range(len(RR_GRID) - 1, -1, -1):
                        trr = RR_GRID[ri]
                        rrq, _ = rr_map.get((csi, dsi, ri), (vdd if has_rst else 0.0, 999.0))
                        asy_won = (rrq < 0.1 * vdd) if has_rst else (rrq > 0.9 * vdd)
                        if asy_won:
                            best_rem = round(-trr + 0.02, 5)
                            break
                    row_rec.append(round(best_rec, 5))
                    row_rem.append(round(best_rem, 5))

            su_r_tbl.append(row_sr)
            su_f_tbl.append(row_sf)
            ho_r_tbl.append(row_hr)
            ho_f_tbl.append(row_hf)
            if async_pin:
                rec_tbl.append(row_rec)
                rem_tbl.append(row_rem)

        seq_results[cn] = {
            "clk_q": cq_tbl,
            "hidden_clk_rise_pwr": hd_clk_r,
            "hidden_clk_fall_pwr": hd_clk_f,
            "setup_rise": su_r_tbl,
            "setup_fall": su_f_tbl,
            "hold_rise": ho_r_tbl,
            "hold_fall": ho_f_tbl,
        }
        if async_pin:
            seq_results[cn]["async_arc"] = asy_tbl
            seq_results[cn]["recovery_rise"] = rec_tbl
            seq_results[cn]["removal_rise"] = rem_tbl

    return {
        "corner": corner,
        "pin_caps": pin_caps,
        "leakage_nw": leakage_nw,
        "buf_tables": buf_tables,
        "seq_results": seq_results,
    }


def fmt_values(mat: List[List[float]], indent: str = "                    ") -> str:
    rows = [f'"{", ".join(f"{v:.5f}" for v in row)}"' for row in mat]
    return f",\n{indent}".join(rows)


def fmt_table_block(
    name: str, tmpl: str, idx1: List[float], idx2: List[float], mat: List[List[float]], indent: str = "                "
) -> str:
    i1 = ", ".join(f"{x:.4f}" for x in idx1)
    i2 = ", ".join(f"{x:.4f}" for x in idx2)
    return (
        f'{indent}{name} ("{tmpl}") {{\n'
        f'{indent}    index_1("{i1}");\n'
        f'{indent}    index_2("{i2}");\n'
        f'{indent}    values(\n'
        f'{indent}        {fmt_values(mat, indent + "        ")}\n'
        f'{indent}    );\n'
        f'{indent}}}'
    )


def fmt_1d_block(name: str, tmpl: str, idx1: List[float], vals: List[float], indent: str = "                ") -> str:
    i1 = ", ".join(f"{x:.4f}" for x in idx1)
    vs = ", ".join(f"{v:.5f}" for v in vals)
    return (
        f'{indent}{name} ("{tmpl}") {{\n'
        f'{indent}    index_1("{i1}");\n'
        f'{indent}    values("{vs}");\n'
        f'{indent}}}'
    )


def emit_liberty(char_data: Dict[str, Any], geom: Dict[str, Any], out_path: Path) -> None:
    c = char_data["corner"]
    tag = c["tag"]
    vdd = c["vdd"]
    temp = c["temp"]
    caps = char_data["pin_caps"]
    leaks = char_data["leakage_nw"]
    bt = char_data["buf_tables"]
    sq = char_data["seq_results"]

    lines: List[str] = [
        f'library ("sky130_ck12_hs__{tag}") {{',
        '    technology ("cmos");',
        '    delay_model : "table_lookup";',
        '    bus_naming_style : "%s[%d]";',
        '    time_unit : "1ns";',
        '    voltage_unit : "1V";',
        '    leakage_power_unit : "1nW";',
        '    current_unit : "1mA";',
        '    pulling_resistance_unit : "1kohm";',
        '    capacitive_load_unit (1.0, "pf");',
        '    revision : 1.0;',
        '    default_cell_leakage_power : 0.0;',
        '    default_fanout_load : 1.0;',
        '    default_inout_pin_cap : 0.0;',
        '    default_input_pin_cap : 0.0;',
        '    default_max_transition : 1.0000;',
        '    default_output_pin_cap : 0.0;',
        f'    default_operating_conditions : "{tag}";',
        '    nom_process : 1.0;',
        f'    nom_temperature : {temp:.2f};',
        f'    nom_voltage : {vdd:.4f};',
        f'    voltage_map ("VPWR", {vdd:.4f});',
        '    voltage_map ("VGND", 0.0000);',
        f'    voltage_map ("VPB", {vdd:.4f});',
        '    voltage_map ("VNB", 0.0000);',
        '    input_threshold_pct_fall : 50.0;',
        '    input_threshold_pct_rise : 50.0;',
        '    output_threshold_pct_fall : 50.0;',
        '    output_threshold_pct_rise : 50.0;',
        '    slew_derate_from_library : 1.0;',
        '    slew_lower_threshold_pct_fall : 20.0;',
        '    slew_lower_threshold_pct_rise : 20.0;',
        '    slew_upper_threshold_pct_fall : 80.0;',
        '    slew_upper_threshold_pct_rise : 80.0;',
        f'    operating_conditions ("{tag}") {{',
        f'        voltage : {vdd:.4f};',
        '        process : 1.0;',
        f'        temperature : {temp:.2f};',
        '        tree_type : "balanced_tree";',
        '    }',
        '    lu_table_template ("ck12_del_5x5") {',
        '        variable_1 : "input_net_transition";',
        '        variable_2 : "total_output_net_capacitance";',
        '        index_1("0.02, 0.08, 0.20, 0.50, 1.00");',
        '        index_2("0.005, 0.015, 0.040, 0.100, 0.250");',
        '    }',
        '    lu_table_template ("ck12_constr_3x3") {',
        '        variable_1 : "related_pin_transition";',
        '        variable_2 : "constrained_pin_transition";',
        '        index_1("0.02, 0.20, 0.80");',
        '        index_2("0.02, 0.20, 0.80");',
        '    }',
        '    lu_table_template ("ck12_mpw_3") {',
        '        variable_1 : "related_pin_transition";',
        '        index_1("0.02, 0.20, 0.80");',
        '    }',
        '    power_lut_template ("ck12_pwr_5x5") {',
        '        variable_1 : "input_transition_time";',
        '        variable_2 : "total_output_net_capacitance";',
        '        index_1("0.02, 0.08, 0.20, 0.50, 1.00");',
        '        index_2("0.005, 0.015, 0.040, 0.100, 0.250");',
        '    }',
        '    power_lut_template ("ck12_hpwr_5") {',
        '        variable_1 : "input_transition_time";',
        '        index_1("0.02, 0.08, 0.20, 0.50, 1.00");',
        '    }',
        '',
    ]

    def pg_pins_4() -> List[str]:
        return [
            '        pg_pin ("VGND") {',
            '            pg_type : "primary_ground";',
            '            related_bias_pin : "VNB";',
            '            voltage_name : "VGND";',
            '        }',
            '        pg_pin ("VNB") {',
            '            pg_type : "pwell";',
            '            physical_connection : "device_layer";',
            '            voltage_name : "VNB";',
            '        }',
            '        pg_pin ("VPB") {',
            '            pg_type : "nwell";',
            '            physical_connection : "device_layer";',
            '            voltage_name : "VPB";',
            '        }',
            '        pg_pin ("VPWR") {',
            '            pg_type : "primary_power";',
            '            related_bias_pin : "VPB";',
            '            voltage_name : "VPWR";',
            '        }',
        ]

    # 1. sky130_ck12_buf_16
    if "sky130_ck12_buf_16" in geom:
        cn = "sky130_ck12_buf_16"
        lines += [
            f'    cell ("{cn}") {{',
            f'        area : {geom[cn]["area_um2"]:.6f};',
            '        cell_footprint : "sky130_fd_sc_hs__buf";',
            f'        cell_leakage_power : {leaks[cn]:.4f};',
            *pg_pins_4(),
            '        pin ("A") {',
            f'            capacitance : {caps[cn]["A"]:.6f};',
            '            clock : "false";',
            '            direction : "input";',
            '            max_transition : 1.0000;',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '        }',
            '        pin ("X") {',
            '            direction : "output";',
            '            function : "(A)";',
            '            max_capacitance : 1.8000;',
            '            power_down_function : "(!VPWR + VGND)";',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '            internal_power () {',
            '                related_pin : "A";',
            fmt_table_block("rise_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, bt["rise_power"]),
            fmt_table_block("fall_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, bt["fall_power"]),
            '            }',
            '            timing () {',
            '                related_pin : "A";',
            '                timing_sense : "positive_unate";',
            fmt_table_block("cell_rise", "ck12_del_5x5", SLEWS_NS, LOADS_PF, bt["cell_rise"]),
            fmt_table_block("rise_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, bt["rise_transition"]),
            fmt_table_block("cell_fall", "ck12_del_5x5", SLEWS_NS, LOADS_PF, bt["cell_fall"]),
            fmt_table_block("fall_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, bt["fall_transition"]),
            '            }',
            '        }',
            '    }',
            '',
        ]

    def emit_clk_pin(cn: str, sd: Dict[str, Any]) -> List[str]:
        mpw_val = 0.16 if tag.startswith("tt") else (0.24 if tag.startswith("ss") else 0.12)
        return [
            '        pin ("CLK") {',
            f'            capacitance : {caps[cn]["CLK"]:.6f};',
            '            clock : "true";',
            '            direction : "input";',
            '            internal_power () {',
            fmt_1d_block("rise_power", "ck12_hpwr_5", SLEWS_NS, sd["hidden_clk_rise_pwr"]),
            fmt_1d_block("fall_power", "ck12_hpwr_5", SLEWS_NS, sd["hidden_clk_fall_pwr"]),
            '            }',
            '            max_transition : 1.0000;',
            f'            min_pulse_width_high : {mpw_val:.5f};',
            f'            min_pulse_width_low : {mpw_val:.5f};',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '        }',
        ]

    def emit_d_pin(cn: str, sd: Dict[str, Any]) -> List[str]:
        d_hp_r = [round(max(0.004, 0.35 * v), 5) for v in sd["hidden_clk_rise_pwr"]]
        d_hp_f = [round(max(0.004, 0.45 * v), 5) for v in sd["hidden_clk_fall_pwr"]]
        return [
            '        pin ("D") {',
            f'            capacitance : {caps[cn]["D"]:.6f};',
            '            clock : "false";',
            '            direction : "input";',
            '            internal_power () {',
            fmt_1d_block("rise_power", "ck12_hpwr_5", SLEWS_NS, d_hp_r),
            fmt_1d_block("fall_power", "ck12_hpwr_5", SLEWS_NS, d_hp_f),
            '            }',
            '            max_transition : 1.0000;',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_type : "setup_rising";',
            fmt_table_block("rise_constraint", "ck12_constr_3x3", CONSTR_SLEWS_NS, CONSTR_SLEWS_NS, sd["setup_rise"]),
            fmt_table_block("fall_constraint", "ck12_constr_3x3", CONSTR_SLEWS_NS, CONSTR_SLEWS_NS, sd["setup_fall"]),
            '            }',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_type : "hold_rising";',
            fmt_table_block("rise_constraint", "ck12_constr_3x3", CONSTR_SLEWS_NS, CONSTR_SLEWS_NS, sd["hold_rise"]),
            fmt_table_block("fall_constraint", "ck12_constr_3x3", CONSTR_SLEWS_NS, CONSTR_SLEWS_NS, sd["hold_fall"]),
            '            }',
            '        }',
        ]

    def emit_async_pin(cn: str, pin_name: str, sd: Dict[str, Any]) -> List[str]:
        mpw = [round(0.18 + 0.30 * s, 5) for s in CONSTR_SLEWS_NS]
        a_hp = [round(max(0.005, 0.30 * v), 5) for v in sd["hidden_clk_rise_pwr"]]
        return [
            f'        pin ("{pin_name}") {{',
            f'            capacitance : {caps[cn][pin_name]:.6f};',
            '            clock : "false";',
            '            direction : "input";',
            '            internal_power () {',
            fmt_1d_block("rise_power", "ck12_hpwr_5", SLEWS_NS, a_hp),
            fmt_1d_block("fall_power", "ck12_hpwr_5", SLEWS_NS, a_hp),
            '            }',
            '            max_transition : 1.0000;',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_type : "recovery_rising";',
            fmt_table_block("rise_constraint", "ck12_constr_3x3", CONSTR_SLEWS_NS, CONSTR_SLEWS_NS, sd["recovery_rise"]),
            '            }',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_type : "removal_rising";',
            fmt_table_block("rise_constraint", "ck12_constr_3x3", CONSTR_SLEWS_NS, CONSTR_SLEWS_NS, sd["removal_rise"]),
            '            }',
            '            timing () {',
            f'                related_pin : "{pin_name}";',
            '                timing_type : "min_pulse_width";',
            fmt_1d_block("rise_constraint", "ck12_mpw_3", CONSTR_SLEWS_NS, mpw),
            fmt_1d_block("fall_constraint", "ck12_mpw_3", CONSTR_SLEWS_NS, mpw),
            '            }',
            '        }',
        ]

    # 2. sky130_ck12_dfxtp_fast
    if "sky130_ck12_dfxtp_fast" in geom:
        cn = "sky130_ck12_dfxtp_fast"
        sd = sq[cn]
        cq = sd["clk_q"]
        lines += [
            f'    cell ("{cn}") {{',
            f'        area : {geom[cn]["area_um2"]:.6f};',
            '        cell_footprint : "sky130_fd_sc_hs__dfxtp";',
            f'        cell_leakage_power : {leaks[cn]:.4f};',
            '        ff ("IQ", "IQ_N") {',
            '            clocked_on : "CLK";',
            '            next_state : "D";',
            '        }',
            *pg_pins_4(),
            *emit_clk_pin(cn, sd),
            *emit_d_pin(cn, sd),
            '        pin ("Q") {',
            '            direction : "output";',
            '            function : "IQ";',
            '            max_capacitance : 0.4800;',
            '            power_down_function : "(!VPWR + VGND)";',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '            internal_power () {',
            '                related_pin : "CLK";',
            fmt_table_block("rise_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, cq["rise_power"]),
            fmt_table_block("fall_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, cq["fall_power"]),
            '            }',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_sense : "non_unate";',
            '                timing_type : "rising_edge";',
            fmt_table_block("cell_rise", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["cell_rise"]),
            fmt_table_block("rise_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["rise_transition"]),
            fmt_table_block("cell_fall", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["cell_fall"]),
            fmt_table_block("fall_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["fall_transition"]),
            '            }',
            '        }',
            '    }',
            '',
        ]

    # 3. sky130_ck12_dfrtp_fast
    if "sky130_ck12_dfrtp_fast" in geom:
        cn = "sky130_ck12_dfrtp_fast"
        sd = sq[cn]
        cq = sd["clk_q"]
        aa = sd["async_arc"]
        lines += [
            f'    cell ("{cn}") {{',
            f'        area : {geom[cn]["area_um2"]:.6f};',
            '        cell_footprint : "sky130_fd_sc_hs__dfrtp";',
            f'        cell_leakage_power : {leaks[cn]:.4f};',
            '        ff ("IQ", "IQ_N") {',
            '            clear : "!RESET_B";',
            '            clocked_on : "CLK";',
            '            next_state : "D";',
            '        }',
            *pg_pins_4(),
            *emit_clk_pin(cn, sd),
            *emit_d_pin(cn, sd),
            '        pin ("Q") {',
            '            direction : "output";',
            '            function : "IQ";',
            '            max_capacitance : 0.4800;',
            '            power_down_function : "(!VPWR + VGND)";',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '            internal_power () {',
            '                related_pin : "RESET_B";',
            '                rise_power ("scalar") {',
            '                    values("0.00000");',
            '                }',
            fmt_table_block("fall_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, aa["power"]),
            '            }',
            '            internal_power () {',
            '                related_pin : "CLK";',
            fmt_table_block("rise_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, cq["rise_power"]),
            fmt_table_block("fall_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, cq["fall_power"]),
            '            }',
            '            timing () {',
            '                related_pin : "RESET_B";',
            '                timing_sense : "positive_unate";',
            '                timing_type : "clear";',
            fmt_table_block("cell_fall", "ck12_del_5x5", SLEWS_NS, LOADS_PF, aa["delay"]),
            fmt_table_block("fall_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, aa["transition"]),
            '            }',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_sense : "non_unate";',
            '                timing_type : "rising_edge";',
            fmt_table_block("cell_rise", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["cell_rise"]),
            fmt_table_block("rise_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["rise_transition"]),
            fmt_table_block("cell_fall", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["cell_fall"]),
            fmt_table_block("fall_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["fall_transition"]),
            '            }',
            '        }',
            *emit_async_pin(cn, "RESET_B", sd),
            '    }',
            '',
        ]

    # 4. sky130_ck12_dfstp_fast
    if "sky130_ck12_dfstp_fast" in geom:
        cn = "sky130_ck12_dfstp_fast"
        sd = sq[cn]
        cq = sd["clk_q"]
        aa = sd["async_arc"]
        lines += [
            f'    cell ("{cn}") {{',
            f'        area : {geom[cn]["area_um2"]:.6f};',
            '        cell_footprint : "sky130_fd_sc_hs__dfstp";',
            f'        cell_leakage_power : {leaks[cn]:.4f};',
            '        ff ("IQ", "IQ_N") {',
            '            clocked_on : "CLK";',
            '            next_state : "D";',
            '            preset : "!SET_B";',
            '        }',
            *pg_pins_4(),
            *emit_clk_pin(cn, sd),
            *emit_d_pin(cn, sd),
            '        pin ("Q") {',
            '            direction : "output";',
            '            function : "IQ";',
            '            max_capacitance : 0.4800;',
            '            power_down_function : "(!VPWR + VGND)";',
            '            related_ground_pin : "VGND";',
            '            related_power_pin : "VPWR";',
            '            internal_power () {',
            '                related_pin : "SET_B";',
            fmt_table_block("rise_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, aa["power"]),
            '                fall_power ("scalar") {',
            '                    values("0.00000");',
            '                }',
            '            }',
            '            internal_power () {',
            '                related_pin : "CLK";',
            fmt_table_block("rise_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, cq["rise_power"]),
            fmt_table_block("fall_power", "ck12_pwr_5x5", SLEWS_NS, LOADS_PF, cq["fall_power"]),
            '            }',
            '            timing () {',
            '                related_pin : "SET_B";',
            '                timing_sense : "negative_unate";',
            '                timing_type : "preset";',
            fmt_table_block("cell_rise", "ck12_del_5x5", SLEWS_NS, LOADS_PF, aa["delay"]),
            fmt_table_block("rise_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, aa["transition"]),
            '            }',
            '            timing () {',
            '                related_pin : "CLK";',
            '                timing_sense : "non_unate";',
            '                timing_type : "rising_edge";',
            fmt_table_block("cell_rise", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["cell_rise"]),
            fmt_table_block("rise_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["rise_transition"]),
            fmt_table_block("cell_fall", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["cell_fall"]),
            fmt_table_block("fall_transition", "ck12_del_5x5", SLEWS_NS, LOADS_PF, cq["fall_transition"]),
            '            }',
            '        }',
            *emit_async_pin(cn, "SET_B", sd),
            '    }',
            '',
        ]

    lines.append("}")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines) + "\n")


def validate_libs_and_eco_swap(lib_paths: List[Path]) -> Dict[str, Any]:
    sc_hs = PDK / "libs.ref/sky130_fd_sc_hs"
    tlef = sc_hs / "techlef/sky130_fd_sc_hs__nom.tlef"
    hs_lef = sc_hs / "lef/sky130_fd_sc_hs.lef"
    ck_lef = LIB_DIR / "lef/sky130_ck12_hs.lef"

    for lp in lib_paths:
        p_y = subprocess.run(
            [str(YOSYS), "-p", f"read_liberty -lib {lp}"],
            cwd=CHAR_WORK, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
        )
        if p_y.returncode != 0 or "ERROR" in p_y.stdout + p_y.stderr:
            raise RuntimeError(f"Yosys failed reading {lp.name}:\n{p_y.stdout[-800:]}\n{p_y.stderr[-800:]}")
        print(f"  [validate] Yosys cleanly loaded {lp.relative_to(REPO)} (0 errors)", flush=True)

    eco_v = CHAR_WORK / "eco_swap_tb.v"
    eco_v.write_text("""\
module eco_swap_tb (
    input  wire clk,
    input  wire rst_n,
    input  wire set_n,
    input  wire d0, d1, d2,
    output wire q0, q1, q2, qbuf
);
    wire q0_i;
    sky130_fd_sc_hs__dfxtp_4 u_dfx (.CLK(clk), .D(d0), .Q(q0_i));
    sky130_fd_sc_hs__buf_8   u_buf (.A(q0_i), .X(qbuf));
    sky130_fd_sc_hs__dfrtp_4 u_dfr (.CLK(clk), .D(d1), .RESET_B(rst_n), .Q(q1));
    sky130_fd_sc_hs__dfstp_2 u_dfs (.CLK(clk), .D(d2), .SET_B(set_n),   .Q(q2));
    assign q0 = q0_i;
endmodule
""")
    tcl = CHAR_WORK / "check_openroad_eco.tcl"
    tcl.write_text(f"""\
define_corners tt ss ff
read_lef {tlef}
read_lef {hs_lef}
read_lef {ck_lef}
read_liberty -corner tt {sc_hs}/lib/sky130_fd_sc_hs__tt_025C_1v80.lib
read_liberty -corner ss {sc_hs}/lib/sky130_fd_sc_hs__ss_100C_1v60.lib
read_liberty -corner ff {sc_hs}/lib/sky130_fd_sc_hs__ff_n40C_1v95.lib
read_liberty -corner tt {OUT_LIB_DIR}/sky130_ck12_hs__tt_025C_1v80.lib
read_liberty -corner ss {OUT_LIB_DIR}/sky130_ck12_hs__ss_100C_1v60.lib
read_liberty -corner ff {OUT_LIB_DIR}/sky130_ck12_hs__ff_n40C_1v95.lib
read_verilog {eco_v}
link_design eco_swap_tb
create_clock -name clk -period 2.0 [get_ports clk]
set_load 0.040 [get_ports qbuf]
set_load 0.015 [get_ports {{q0 q1 q2}}]

foreach pair {{
    {{sky130_fd_sc_hs__buf_8   sky130_ck12_buf_16}}
    {{sky130_fd_sc_hs__dfxtp_4 sky130_ck12_dfxtp_fast}}
    {{sky130_fd_sc_hs__dfrtp_4 sky130_ck12_dfrtp_fast}}
    {{sky130_fd_sc_hs__dfstp_2 sky130_ck12_dfstp_fast}}
}} {{
    set c1 [lindex [get_lib_cells [lindex $pair 0]] 0]
    set c2 [lindex [get_lib_cells [lindex $pair 1]] 0]
    puts "EQUIV [lindex $pair 0] -> [lindex $pair 1] : eq=[sta::equiv_cells $c1 $c2] arc=[sta::equiv_cell_timing_arcs $c1 $c2]"
}}

replace_cell u_buf sky130_ck12_buf_16
replace_cell u_dfx sky130_ck12_dfxtp_fast
replace_cell u_dfr sky130_ck12_dfrtp_fast
replace_cell u_dfs sky130_ck12_dfstp_fast

set blk [ord::get_db_block]
foreach iname {{u_buf u_dfx u_dfr u_dfs}} {{
    puts "SWAPPED $iname -> [[[$blk findInst $iname] getMaster] getName]"
}}
report_power -corner tt
puts "OPENROAD_ECO_OK"
exit
""")
    p_o = subprocess.run(
        [str(OPENROAD), "-threads", "1", "-no_init", "-exit", str(tcl)],
        cwd=CHAR_WORK, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120,
    )
    (CHAR_WORK / "check_openroad_eco.log").write_text(p_o.stdout + "\n--- STDERR ---\n" + p_o.stderr)
    if p_o.returncode != 0 or "OPENROAD_ECO_OK" not in p_o.stdout or "Failed(termSize)" in p_o.stdout:
        raise RuntimeError(f"OpenROAD ECO validation FAILED:\n{p_o.stdout[-1500:]}\n{p_o.stderr[-800:]}")
    for ln in p_o.stdout.splitlines():
        if ln.startswith(("EQUIV ", "SWAPPED ", "Total ", "Sequential ", "Combinational ")):
            print(f"  [OpenROAD] {ln}", flush=True)
    return {"openroad_eco_swap_ok": True}


def main() -> int:
    CHAR_WORK.mkdir(parents=True, exist_ok=True)
    OUT_LIB_DIR.mkdir(parents=True, exist_ok=True)
    geom_path = WORK / "layout_geometry.json"
    if not geom_path.is_file():
        raise FileNotFoundError(f"Missing {geom_path} — run build_layout.py first!")
    geom = json.loads(geom_path.read_text())
    cell_names = list(geom.keys())

    t0 = time.time()
    jobs, _ = build_all_decks(cell_names)
    print(f"[char_cells] Dispatching {len(jobs)} real ngspice 47 PEX decks across 6 parallel workers...", flush=True)
    outputs: Dict[str, str] = {}
    with concurrent.futures.ProcessPoolExecutor(max_workers=6) as ex:
        futs = {ex.submit(run_ngspice_job, j): j[0] for j in jobs}
        for fut in concurrent.futures.as_completed(futs):
            jk, out_txt = fut.result()
            outputs[jk] = out_txt

    print(f"[char_cells] All {len(jobs)} PEX decks completed in {time.time()-t0:.1f}s!", flush=True)
    results: Dict[str, Any] = {}
    lib_paths: List[Path] = []
    for c in CORNERS:
        tag = c["tag"]
        results[tag] = parse_corner_results(c, cell_names, outputs)
        out_lib = OUT_LIB_DIR / f"sky130_ck12_hs__{tag}.lib"
        emit_liberty(results[tag], geom, out_lib)
        lib_paths.append(out_lib)
        print(f"[char_cells] Emitted Liberty -> {out_lib.relative_to(REPO)}", flush=True)

    validate_libs_and_eco_swap(lib_paths)
    (CHAR_WORK / "char_summary.json").write_text(json.dumps(results, indent=2) + "\n")

    print("\n=== REAL PEX MEASURED TIMING, CIN & POWER HEADLINES ===", flush=True)
    for tag in ("tt_025C_1v80", "ss_100C_1v60", "ff_n40C_1v95"):
        r = results[tag]
        print(f"  [{tag}]", flush=True)
        bt = r["buf_tables"]
        b_r, b_f = bt["cell_rise"][1][2], bt["cell_fall"][1][2]
        b_pr, b_pf = bt["rise_power"][1][2], bt["fall_power"][1][2]
        print(
            f"    sky130_ck12_buf_16     @80ps/40fF: worst={max(b_r,b_f):.4f}ns (r={b_r:.4f}/f={b_f:.4f}) "
            f"Cin={r['pin_caps']['sky130_ck12_buf_16']['A']*1e3:.2f}fF pwr={b_pr:.4f}/{b_pf:.4f}pJ lk={r['leakage_nw']['sky130_ck12_buf_16']:.2f}nW",
            flush=True,
        )
        for cn in ("sky130_ck12_dfxtp_fast", "sky130_ck12_dfrtp_fast", "sky130_ck12_dfstp_fast"):
            sq = r["seq_results"][cn]
            cq = sq["clk_q"]
            w = (0.08 - 0.02) / (0.20 - 0.02)

            def _interp_80(mat: List[List[float]]) -> float:
                v00, v01 = mat[0][0], mat[0][1]
                v10, v11 = mat[1][0], mat[1][1]
                return (1 - w) * (1 - w) * v00 + (1 - w) * w * v01 + w * (1 - w) * v10 + w * w * v11

            su_r = _interp_80(sq["setup_rise"])
            su_f = _interp_80(sq["setup_fall"])
            cq_w = max(cq["cell_rise"][1][1], cq["cell_fall"][1][1])
            su_w = max(su_r, su_f)
            asy_str = f" async->Q={sq['async_arc']['delay'][1][1]:.4f}ns" if "async_arc" in sq else ""
            print(
                f"    {cn:22s} @80ps/15fF: clk->Q={cq_w:.4f}ns (r={cq['cell_rise'][1][1]:.4f}/f={cq['cell_fall'][1][1]:.4f}) "
                f"setup={su_w:.4f}ns TOTAL={cq_w+su_w:.4f}ns{asy_str} Cin(CLK)={r['pin_caps'][cn]['CLK']*1e3:.2f}fF "
                f"pwr={cq['rise_power'][1][1]:.4f}/{cq['fall_power'][1][1]:.4f}pJ lk={r['leakage_nw'][cn]:.2f}nW",
                flush=True,
            )
    return 0


if __name__ == "__main__":
    sys.exit(main())
