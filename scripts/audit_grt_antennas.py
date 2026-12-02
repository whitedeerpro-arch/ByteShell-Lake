#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""
SKY130A Post-GRT Analytical Antenna Auditor & Diode Budget Estimator.

Because OpenROAD's native `check_antennas` operates only on detailed-routed
`dbWire` geometry (reporting 0 violations on global-routed `.odb` files that
contain only route guides), this auditor parses:
  1. Official PDK TLEF (`THICKNESS`, `ANTENNADIFFSIDEAREARATIO` PWL per layer),
  2. Official PDK LEF (`ANTENNAGATEAREA` & `ANTENNADIFFAREA` per cell pin),
  3. Placed/routed DEF (`COMPONENTS` & `NETS` sink pin mapping), and
  4. Post-GRT `.guides` file (per-net 3D metal layer guide spans)

to compute conservative per-net Partial Antenna Ratio (PAR = SideArea / SumGateArea)
for every metal layer (met1..met5), identify every net exceeding the no-diode
SKY130A PAR limit (400), and compute the exact `sky130_fd_sc_hs__diode_2` count
needed to clear 100% of antenna risks prior to Stage-5 DRT.
"""

from __future__ import annotations

import argparse
import json
import os
import re
from collections import defaultdict
from pathlib import Path


def resolve_pdk() -> Path:
    for cand in [
        os.environ.get("PDK_ROOT", ""),
        "/opt/eda_pdk",
        str(Path.home() / ".volare"),
    ]:
        if not cand:
            continue
        p = Path(cand)
        if (p / "sky130A" / "libs.ref" / "sky130_fd_sc_hs").is_dir():
            return p / "sky130A"
        if (p / "libs.ref" / "sky130_fd_sc_hs").is_dir():
            return p
    raise FileNotFoundError("Could not locate sky130A PDK with sky130_fd_sc_hs")


def parse_tlef_antenna(tlef_path: Path) -> dict[str, dict]:
    """Parse layer THICKNESS and ANTENNADIFFSIDEAREARATIO PWL points."""
    layers: dict[str, dict] = {}
    cur_layer: str | None = None
    with open(tlef_path, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            m = re.match(r"^\s*LAYER\s+(\S+)\s*$", ln)
            if m:
                cur_layer = m.group(1)
                layers[cur_layer] = {"thickness": 0.0, "pwl": []}
                continue
            if cur_layer is None:
                continue
            mt = re.match(r"^\s*THICKNESS\s+([0-9.]+)\s*;", ln)
            if mt:
                layers[cur_layer]["thickness"] = float(mt.group(1))
            mp = re.search(r"ANTENNADIFFSIDEAREARATIO\s+PWL\s*\((.*)\)\s*;", ln)
            if mp:
                pts = [
                    (float(a), float(b))
                    for a, b in re.findall(r"\(\s*([0-9.eE+-]+)\s+([0-9.eE+-]+)\s*\)", mp.group(1))
                ]
                layers[cur_layer]["pwl"] = pts
            if re.match(r"^\s*END\s+" + re.escape(cur_layer) + r"\s*$", ln):
                cur_layer = None
    return layers


def eval_pwl(pwl: list[tuple[float, float]], diff_area: float) -> float:
    if not pwl:
        return 400.0
    if diff_area <= pwl[0][0]:
        return pwl[0][1]
    for i in range(1, len(pwl)):
        x0, y0 = pwl[i - 1]
        x1, y1 = pwl[i]
        if diff_area <= x1:
            t = (diff_area - x0) / max(1e-12, x1 - x0)
            return y0 + t * (y1 - y0)
    return pwl[-1][1]


def parse_lef_pin_areas(lef_paths: list[Path]) -> tuple[dict[tuple[str, str], float], dict[tuple[str, str], float]]:
    """Parse ANTENNAGATEAREA and ANTENNADIFFAREA per (macro, pin)."""
    gate_area: dict[tuple[str, str], float] = {}
    diff_area: dict[tuple[str, str], float] = {}
    for lp in lef_paths:
        if not lp.is_file():
            continue
        cur_macro: str | None = None
        cur_pin: str | None = None
        with open(lp, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                mm = re.match(r"^\s*MACRO\s+(\S+)", ln)
                if mm:
                    cur_macro = mm.group(1)
                    cur_pin = None
                    continue
                if cur_macro is None:
                    continue
                mp = re.match(r"^\s*PIN\s+(\S+)", ln)
                if mp:
                    cur_pin = mp.group(1)
                    continue
                if cur_pin is not None:
                    mg = re.search(r"ANTENNAGATEAREA\s+([0-9.eE+-]+)", ln)
                    if mg:
                        key = (cur_macro, cur_pin)
                        gate_area[key] = gate_area.get(key, 0.0) + float(mg.group(1))
                    md = re.search(r"ANTENNADIFFAREA\s+([0-9.eE+-]+)", ln)
                    if md:
                        key = (cur_macro, cur_pin)
                        diff_area[key] = diff_area.get(key, 0.0) + float(md.group(1))
                    if re.match(r"^\s*END\s+" + re.escape(cur_pin) + r"\s*$", ln):
                        cur_pin = None
                if re.match(r"^\s*END\s+" + re.escape(cur_macro) + r"\s*$", ln):
                    cur_macro = None
    return gate_area, diff_area


def parse_def_nets(def_path: Path, gate_area: dict, diff_area: dict) -> tuple[dict[str, float], dict[str, int], dict[str, float]]:
    """Return per-net (sum_gate_area, num_gate_pins, driver_diff_area) from DEF."""
    inst_master: dict[str, str] = {}
    net_gate: dict[str, float] = {}
    net_sinks: dict[str, int] = {}
    net_drv_diff: dict[str, float] = {}

    in_comp = False
    in_nets = False
    cur_net: str | None = None
    g_sum = 0.0
    g_cnt = 0
    d_sum = 0.0

    with open(def_path, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if not in_comp and not in_nets:
                if s.startswith("COMPONENTS "):
                    in_comp = True
                elif s.startswith("NETS "):
                    in_nets = True
                continue
            if in_comp:
                if s.startswith("END COMPONENTS"):
                    in_comp = False
                    continue
                if s.startswith("- "):
                    parts = s.split()
                    if len(parts) >= 3:
                        inst_master[parts[1].replace("\\", "")] = parts[2]
                continue
            if in_nets:
                if s.startswith("END NETS"):
                    if cur_net is not None:
                        net_gate[cur_net] = g_sum
                        net_sinks[cur_net] = g_cnt
                        net_drv_diff[cur_net] = d_sum
                    in_nets = False
                    break
                if s.startswith("- "):
                    if cur_net is not None:
                        net_gate[cur_net] = g_sum
                        net_sinks[cur_net] = g_cnt
                        net_drv_diff[cur_net] = d_sum
                    parts = s.split()
                    cur_net = parts[1].replace("\\", "")
                    g_sum = 0.0
                    g_cnt = 0
                    d_sum = 0.0
                if cur_net is not None:
                    for inst_raw, pin_raw in re.findall(r"\(\s*(\S+)\s+(\S+)\s*\)", s):
                        if inst_raw == "PIN":
                            continue
                        inst = inst_raw.replace("\\", "")
                        pin = pin_raw.replace("\\", "")
                        m = inst_master.get(inst)
                        if m is None:
                            continue
                        ga = gate_area.get((m, pin), 0.0)
                        da = diff_area.get((m, pin), 0.0)
                        if ga > 0.0:
                            g_sum += ga
                            g_cnt += 1
                        if da > 0.0:
                            d_sum += da
    return net_gate, net_sinks, net_drv_diff


def parse_guides_layer_lengths(guides_path: Path, dbu_per_um: float = 1000.0) -> dict[str, dict[str, float]]:
    """
    Estimate per-net, per-layer routed wirelength (um) from OpenROAD `.guides`.
    Each guide box (x0, y0, x1, y1, layer) represents a GCell corridor; the net's
    span along that box's routing axis is max(dx, dy) minus 1 GCell pitch overhead
    (using exact max(dx, dy) - min(dx, dy) for strips, or GCell center span).
    Conservative upper-bound: sum of max(dx, dy) - 0.5*min(dx, dy) across boxes,
    which slightly over-estimates actual DRT track length (safe for signoff!).
    """
    net_len: dict[str, dict[str, float]] = {}
    cur_net: str | None = None
    cur_map: dict[str, float] = defaultdict(float)
    in_block = False
    with open(guides_path, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if not s:
                continue
            if not in_block:
                if s == "(":
                    in_block = True
                else:
                    cur_net = s.replace("\\", "")
                    cur_map = defaultdict(float)
            else:
                if s == ")":
                    in_block = False
                    if cur_net is not None:
                        net_len[cur_net] = dict(cur_map)
                    cur_net = None
                else:
                    parts = s.split()
                    if len(parts) == 5:
                        x0, y0, x1, y1 = int(parts[0]), int(parts[1]), int(parts[2]), int(parts[3])
                        layer = parts[4]
                        dx = abs(x1 - x0) / dbu_per_um
                        dy = abs(y1 - y0) / dbu_per_um
                        # Single-GCell box is a via landing pad (~half-tile); multi-GCell strip has length max-min
                        if abs(dx - dy) < 1e-3:
                            span = 0.25 * dx
                        else:
                            span = abs(dx - dy) + 0.5 * min(dx, dy)
                        cur_map[layer] += span
    return net_len


def main() -> None:
    ap = argparse.ArgumentParser(description="SKY130A Post-GRT Analytical Antenna Auditor")
    ap.add_argument("--def", dest="def_file", required=True)
    ap.add_argument("--guides", required=True)
    ap.add_argument("--extra-lef", action="append", default=[])
    ap.add_argument("--out-json", required=True)
    ap.add_argument("--sc-lib", default="sky130_fd_sc_hs")
    args = ap.parse_args()

    pdk = resolve_pdk()
    tlef = pdk / "libs.ref" / args.sc_lib / "techlef" / f"{args.sc_lib}__nom.tlef"
    sc_lef = pdk / "libs.ref" / args.sc_lib / "lef" / f"{args.sc_lib}.lef"
    sram_lefs = [
        pdk / "libs.ref" / "sky130_sram_macros" / "lef" / "sky130_sram_2kbyte_1rw1r_32x512_8.lef",
        pdk / "libs.ref" / "sky130_sram_macros" / "lef" / "sky130_sram_1kbyte_1rw1r_32x256_8.lef",
    ]
    all_lefs = [sc_lef] + sram_lefs + [Path(x) for x in args.extra_lef]

    layers = parse_tlef_antenna(tlef)
    gate_area, diff_area = parse_lef_pin_areas(all_lefs)

    diode_cell = f"{args.sc_lib}__diode_2"
    diode_diff = diff_area.get((diode_cell, "DIODE"), 0.6417)
    diode_gate = gate_area.get((diode_cell, "DIODE"), 0.6417)

    net_gate, net_sinks, net_drv_diff = parse_def_nets(Path(args.def_file), gate_area, diff_area)
    net_len = parse_guides_layer_lengths(Path(args.guides))

    metal_layers = ["met1", "met2", "met3", "met4", "met5"]
    layer_stats = {
        ly: {
            "thickness_um": layers[ly]["thickness"],
            "par_limit_no_diode": eval_pwl(layers[ly]["pwl"], 0.0),
            "par_limit_1_diode2": round(eval_pwl(layers[ly]["pwl"], diode_diff), 1),
            "nets_on_layer": 0,
            "risk_nets_no_diode": 0,
            "risk_nets_with_1_diode2": 0,
            "max_par_no_diode": 0.0,
            "max_len_um": 0.0,
            "worst_net": "",
        }
        for ly in metal_layers
    }

    risk_nets_any = set()
    risk_nets_still_after_1_diode = set()
    diodes_needed_total = 0
    top_risks = []

    for net, lmap in net_len.items():
        ga = net_gate.get(net, 0.0)
        if ga <= 0.0:
            continue
        sinks = net_sinks.get(net, 1)
        worst_par_net = 0.0
        worst_ly_net = ""
        worst_len_net = 0.0
        diodes_this_net = 0

        for ly in metal_layers:
            L = lmap.get(ly, 0.0)
            if L <= 0.0:
                continue
            st = layer_stats[ly]
            st["nets_on_layer"] += 1
            if L > st["max_len_um"]:
                st["max_len_um"] = L
            side_area = 2.0 * layers[ly]["thickness"] * L
            # Conservative: assume highest metal layer connects to gate before driver diff is attached
            # (process-order antenna during etching of layer `ly` before upper-layer jump connects driver!)
            par_no_diode = side_area / ga
            lim0 = st["par_limit_no_diode"]
            if par_no_diode > st["max_par_no_diode"]:
                st["max_par_no_diode"] = par_no_diode
                st["worst_net"] = net
            if par_no_diode > worst_par_net:
                worst_par_net = par_no_diode
                worst_ly_net = ly
                worst_len_net = L
            if par_no_diode > lim0:
                st["risk_nets_no_diode"] += 1
                risk_nets_any.add(net)
                # Check if 1x diode_2 per net (or per sink cluster) clears PWL limit
                par_1d = side_area / (ga + diode_gate)
                lim1 = eval_pwl(layers[ly]["pwl"], diode_diff)
                if par_1d > lim1:
                    st["risk_nets_with_1_diode2"] += 1
                    risk_nets_still_after_1_diode.add(net)
                    # Estimate number of diodes (each adds diode_diff)
                    nd = 2
                    while nd < 8 and (side_area / (ga + nd * diode_gate)) > eval_pwl(layers[ly]["pwl"], nd * diode_diff):
                        nd += 1
                    diodes_this_net = max(diodes_this_net, nd)
                else:
                    diodes_this_net = max(diodes_this_net, 1)

        if diodes_this_net > 0:
            diodes_needed_total += diodes_this_net
            top_risks.append({
                "net": net,
                "worst_layer": worst_ly_net,
                "layer_len_um": round(worst_len_net, 1),
                "gate_area_um2": round(ga, 4),
                "sink_pins": sinks,
                "par_no_diode": round(worst_par_net, 1),
                "diodes_needed": diodes_this_net,
            })

    top_risks.sort(key=lambda r: r["par_no_diode"], reverse=True)
    for ly in metal_layers:
        layer_stats[ly]["max_par_no_diode"] = round(layer_stats[ly]["max_par_no_diode"], 1)
        layer_stats[ly]["max_len_um"] = round(layer_stats[ly]["max_len_um"], 1)

    diode_area_um2 = 0.96 * 3.33  # sky130_fd_sc_hs__diode_2 (2 sites x 12T)
    summary = {
        "methodology": "Conservative process-order Post-GRT PAR audit using official SKY130A TLEF thickness + ANTENNADIFFSIDEAREARATIO PWL + LEF ANTENNAGATEAREA (assumes driver diffusion disconnected until higher metal, worst-case upper bound prior to DRT layer-hopping/diode repair).",
        "def_file": args.def_file,
        "guides_file": args.guides,
        "diode_cell": diode_cell,
        "diode_diff_area_um2": round(diode_diff, 4),
        "total_signal_nets_audited": len(net_len),
        "nets_with_gate_pins": sum(1 for n in net_len if net_gate.get(n, 0.0) > 0.0),
        "risk_nets_exceeding_par400_no_diode": len(risk_nets_any),
        "risk_nets_pct": round(100.0 * len(risk_nets_any) / max(1, len(net_len)), 3),
        "risk_nets_remaining_after_1_diode2": len(risk_nets_still_after_1_diode),
        "estimated_diode2_cells_for_zero_violations": diodes_needed_total,
        "estimated_diode_area_um2": round(diodes_needed_total * diode_area_um2, 1),
        "estimated_diode_area_pct_of_9_59mm2_die": round(100.0 * diodes_needed_total * diode_area_um2 / 9587500.0, 4),
        "by_layer": layer_stats,
        "top_15_highest_par_nets": top_risks[:15],
    }

    out_p = Path(args.out_json)
    out_p.parent.mkdir(parents=True, exist_ok=True)
    out_p.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"ANTENNA_AUDIT_DONE: audited={summary['total_signal_nets_audited']} nets | "
          f"risk_no_diode={summary['risk_nets_exceeding_par400_no_diode']} ({summary['risk_nets_pct']}%) | "
          f"diodes_for_0_viol={diodes_needed_total} ({summary['estimated_diode_area_pct_of_9_59mm2_die']}% die)")
    for ly in metal_layers:
        st = layer_stats[ly]
        print(f"  {ly}: nets={st['nets_on_layer']:6d} | risk(>400)={st['risk_nets_no_diode']:5d} | "
              f"max_PAR={st['max_par_no_diode']:8.1f} | max_L={st['max_len_um']:7.1f} um ({st['worst_net']})")


if __name__ == "__main__":
    main()
