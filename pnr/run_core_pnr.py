#!/usr/bin/env python3
"""CoreKernel-O2 SKY130A 130 nm ASIC RTL-to-GDSII Flow (sv2v -> Yosys -> OpenROAD -> OpenRCX -> 3-Corner STA -> Magic DRC -> Netgen LVS).

Portable zero-hardcoded-path implementation adapted from sibling simple_serdes_fork1
proven SKY130A PnR flow, extended for multi-macro OpenRAM (2KB + 1KB) CPU floorplanning.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.patches import Patch, Rectangle

REPO = Path(__file__).resolve().parent.parent


def resolve_pdk() -> Path:
    env_pdk = os.environ.get("PDK_ROOT")
    if env_pdk:
        p = Path(env_pdk)
        if (p / "sky130A").is_dir():
            return p / "sky130A"
        if (p / "libs.ref").is_dir():
            return p
    for cand in (Path("/opt/eda_pdk/sky130A"), Path.home() / ".volare" / "sky130A"):
        if cand.is_dir():
            return cand
    raise FileNotFoundError("Cannot locate SKY130A PDK (set PDK_ROOT or install /opt/eda_pdk/sky130A or ~/.volare/sky130A)")


def resolve_bin(name: str, extra_dirs: list[Path] | None = None) -> Path:
    if extra_dirs:
        for d in extra_dirs:
            c = d / name
            if c.is_file() and os.access(c, os.X_OK):
                return c
    found = shutil.which(name)
    if found:
        return Path(found)
    raise FileNotFoundError(f"Required tool not found: {name}")


EDA_BIN = Path(os.environ.get("EDA_PNR_BIN", "/opt/eda_pnr/envs/pnr/bin"))
PDK = resolve_pdk()
SC_HD = PDK / "libs.ref/sky130_fd_sc_hd"
SRAM_REF = PDK / "libs.ref/sky130_sram_macros"
OL_HD = PDK / "libs.tech/openlane/sky130_fd_sc_hd"
OL_TECH = PDK / "libs.tech/openlane"
MAGIC_RC = PDK / "libs.tech/magic/sky130A.magicrc"
NETGEN_SETUP = PDK / "libs.tech/netgen/sky130A_setup.tcl"

TLEF_NOM = SC_HD / "techlef/sky130_fd_sc_hd__nom.tlef"
SC_LEF = SC_HD / "lef/sky130_fd_sc_hd.lef"
SC_GDS = SC_HD / "gds/sky130_fd_sc_hd.gds"
SC_SPICE = SC_HD / "spice/sky130_fd_sc_hd.spice"

SRAM2K_LEF = SRAM_REF / "lef/sky130_sram_2kbyte_1rw1r_32x512_8.lef"
SRAM1K_LEF = SRAM_REF / "lef/sky130_sram_1kbyte_1rw1r_32x256_8.lef"
SRAM2K_LIB = SRAM_REF / "lib/sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib"
SRAM1K_LIB = SRAM_REF / "lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib"
SRAM2K_GDS = SRAM_REF / "gds/sky130_sram_2kbyte_1rw1r_32x512_8.gds"
SRAM1K_GDS = SRAM_REF / "gds/sky130_sram_1kbyte_1rw1r_32x256_8.gds"
SRAM2K_SPICE = SRAM_REF / "spice/sky130_sram_2kbyte_1rw1r_32x512_8.spice"
SRAM1K_SPICE = SRAM_REF / "spice/sky130_sram_1kbyte_1rw1r_32x256_8.spice"

LIB_TT = SC_HD / "lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
LIB_SS = SC_HD / "lib/sky130_fd_sc_hd__ss_100C_1v60.lib"
LIB_FF = SC_HD / "lib/sky130_fd_sc_hd__ff_n40C_1v95.lib"
RCX_NOM = OL_TECH / "rules.openrcx.sky130A.nom.magic"
RCX_MAX = OL_TECH / "rules.openrcx.sky130A.max.magic"
RCX_MIN = OL_TECH / "rules.openrcx.sky130A.min.magic"
DRC_EXCLUDE_FILE = OL_HD / "drc_exclude.cells"

EDA_TOOLS = Path(os.environ.get("EDA_TOOLS_DIR", "/opt/eda_tools"))
YOSYS = resolve_bin("yosys", [EDA_BIN])
OPENROAD = resolve_bin("openroad", [EDA_BIN])
SV2V = resolve_bin("sv2v", [REPO / ".tools/sv2v", EDA_TOOLS / "bin", EDA_TOOLS / "sv2v"])
MAGIC = resolve_bin("magic", [EDA_BIN])
NETGEN = resolve_bin("netgen", [EDA_BIN])

RTL_CPU_ASIC = [
    "rtl/common/core_skid_buf.sv",
    "rtl/common/core_sync_fifo.sv",
    "rtl/common/core_age_select.sv",
    "rtl/common/core_prefix_adder.sv",
    "rtl/sram/core_sram_1rw1r_wrap.sv",
    "rtl/frontend/core_bpu_ubtb.sv",
    "rtl/frontend/core_bpu_ras.sv",
    "rtl/frontend/core_bpu_tage_scl.sv",
    "rtl/frontend/core_bpu_ittage.sv",
    "rtl/frontend/core_bpu.sv",
    "rtl/frontend/core_ftq.sv",
    "rtl/frontend/core_icache.sv",
    "rtl/frontend/core_ifu.sv",
    "rtl/frontend/core_ibuf.sv",
    "rtl/midend/core_rvc_decomp.sv",
    "rtl/midend/core_decode.sv",
    "rtl/midend/core_rename.sv",
    "rtl/backend/core_prf.sv",
    "rtl/backend/core_iq.sv",
    "rtl/backend/core_alu.sv",
    "rtl/backend/core_bru.sv",
    "rtl/backend/core_mdu.sv",
    "rtl/backend/core_csr.sv",
    "rtl/backend/core_rob.sv",
    "rtl/backend/core_midend_backend.sv",
    "rtl/memblock/core_tlb.sv",
    "rtl/memblock/core_ptw.sv",
    "rtl/memblock/core_dcache.sv",
    "rtl/memblock/core_memblock.sv",
    "rtl/top/core_cpu_top.sv",
    "rtl/top/core_cpu_asic_top.sv",
]

RTL_MIDEND_BACKEND = [
    "rtl/common/core_age_select.sv",
    "rtl/common/core_prefix_adder.sv",
    "rtl/midend/core_rvc_decomp.sv",
    "rtl/midend/core_decode.sv",
    "rtl/midend/core_rename.sv",
    "rtl/backend/core_prf.sv",
    "rtl/backend/core_iq.sv",
    "rtl/backend/core_alu.sv",
    "rtl/backend/core_bru.sv",
    "rtl/backend/core_mdu.sv",
    "rtl/backend/core_csr.sv",
    "rtl/backend/core_rob.sv",
    "rtl/backend/core_midend_backend.sv",
]

RTL_ICACHE = [
    "rtl/sram/core_sram_1rw1r_wrap.sv",
    "rtl/frontend/core_icache.sv",
]

RTL_EXEC_SLICE = [
    "rtl/common/core_prefix_adder.sv",
    "rtl/backend/core_alu.sv",
    "rtl/backend/core_bru.sv",
    "rtl/backend/core_mdu.sv",
]


def run_cmd(argv: list[str], cwd: Path, log_path: Path, timeout: int = 1800, check: bool = True) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["PDK_ROOT"] = str(PDK.parent)
    t0 = time.time()
    proc = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
    dt = time.time() - t0
    combined = proc.stdout + ("\n--- STDERR ---\n" + proc.stderr if proc.stderr else "")
    log_path.write_text(combined)
    print(f"  [{dt:6.1f}s] {' '.join(argv[:3])} -> rc={proc.returncode} ({log_path.name})", flush=True)
    if check and proc.returncode != 0:
        tail = "\n".join(combined.splitlines()[-40:])
        raise RuntimeError(f"Command failed rc={proc.returncode}:\n{tail}")
    return proc


def load_drc_exclude() -> set[str]:
    out: set[str] = set()
    if DRC_EXCLUDE_FILE.exists():
        for line in DRC_EXCLUDE_FILE.read_text().splitlines():
            s = line.strip()
            if s and not s.startswith("#"):
                out.add(s)
    return out


def build_filtered_lib(src_lib: Path, dst_lib: Path) -> Path:
    """Filter DRC-excluded, scan/latch/delay/decap/fill, and *_0 cells while keeping *_1 for ABC sizing."""
    dst_lib.parent.mkdir(parents=True, exist_ok=True)
    drc_excl = load_drc_exclude()
    lines = src_lib.read_text().splitlines(keepends=True)
    cell_re = re.compile(r'^\s*cell\s*\(\s*"([^"]+)"\s*\)\s*\{')
    bad_tokens = (
        "__lpflow_", "__sdf", "__sedf", "__sdlclkp", "__dly", "__clkdly",
        "__clkbuf_", "__clkinv", "__decap_", "__fill_", "__tap", "__diode_",
        "__probe", "__ebuf", "__macro_sparecell", "__dlx", "__dlr", "__dls", "__dlb", "__edf",
    )
    out: list[str] = []
    skipping = False
    depth = 0
    for line in lines:
        if not skipping:
            m = cell_re.match(line)
            if m:
                cn = m.group(1)
                if cn in drc_excl or cn.endswith("_0") or any(t in cn for t in bad_tokens):
                    skipping = True
                    depth = line.count("{") - line.count("}")
                    if depth <= 0:
                        skipping = False
                    continue
            out.append(line)
        else:
            depth += line.count("{") - line.count("}")
            if depth <= 0:
                skipping = False
    dst_lib.write_text("".join(out))
    return dst_lib


def run_sv2v_yosys(top: str, rtl_files: list[str], work: Path, period_ns: float, params: dict[str, int]) -> tuple[Path, dict[str, Any]]:
    synth_lib = build_filtered_lib(LIB_SS, work / "synth_ss_filtered.lib")
    sv2v_v = work / f"{top}_sv2v.v"
    synth_v = work / f"{top}_synth.v"
    ys_file = work / "01_synth.ys"
    abc_constr = work / "abc.constr"
    abc_constr.write_text("set_driving_cell sky130_fd_sc_hd__buf_4\nset_load 20.0\n")

    rtl_abs = [str((REPO / f).resolve()) for f in rtl_files]
    run_cmd([str(SV2V), "-DSYNTHESIS", "-DTARGET_SKY130", f"-I{(REPO / 'rtl/inc').resolve()}", *rtl_abs, "-w", str(sv2v_v)],
            work, work / "00_sv2v.log", timeout=120)

    abc_ps = int(max(1500, period_ns * 1000.0 * 0.78))
    abc_script = "+strash;&get,-n;&dch,-f;&nf,{D};&put;buffer,-N,16,-S,750;upsize,{D};dnsize,{D};stime,-p"
    cmds = [
        f"read_liberty -lib {synth_lib}",
        f"read_liberty -lib {SRAM2K_LIB}",
        f"read_liberty -lib {SRAM1K_LIB}",
        f"read_verilog {sv2v_v}",
    ]
    for k, v in params.items():
        cmds.append(f"chparam -set {k} {v} {top}")
    cmds += [
        f"hierarchy -check -top {top}",
        "proc; opt_expr; opt_clean",
        "fsm; opt -fast",
        "wreduce; peepopt; opt_clean",
        "booth",
        "alumacc; opt -fast",
        "memory -nomap -nordff; opt_clean",
        "memory_map; opt -fast",
        "muxpack",
        "flatten",
        "opt -fast",
        "techmap; opt -fast",
        f"dfflibmap -liberty {synth_lib}",
        f"abc -D {abc_ps} -liberty {synth_lib} -constr {abc_constr} -script {abc_script}",
        "splitnets",
        "opt_clean -purge",
        "hilomap -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO",
        "insbuf -buf sky130_fd_sc_hd__buf_2 A X",
        "rename -hide",
        "opt_clean -purge",
        f"stat -liberty {synth_lib}",
        f"write_verilog -noattr -noexpr -nohex -nodec {synth_v}",
    ]
    ys_file.write_text("\n".join(cmds) + "\n")
    proc = run_cmd([str(YOSYS), "-s", str(ys_file)], work, work / "01_yosys.log", timeout=2400)
    log = proc.stdout

    cells_m = re.findall(r"Number of cells:\s+(\d+)", log)
    area_m = re.findall(r"Chip area for module[^\n]*:\s+([0-9.]+)", log)
    sram2k_m = re.search(r"sky130_sram_2kbyte_1rw1r_32x512_8\s+(\d+)", log)
    sram1k_m = re.search(r"sky130_sram_1kbyte_1rw1r_32x256_8\s+(\d+)", log)
    dfxtp_cnt = sum(int(x) for x in re.findall(r"sky130_fd_sc_hd__dfxtp_\d+\s+(\d+)", log))
    dfrtp_cnt = sum(int(x) for x in re.findall(r"sky130_fd_sc_hd__dfrtp_\d+\s+(\d+)", log))

    return synth_v, {
        "synth_cells": int(cells_m[-1]) if cells_m else 0,
        "synth_stdcell_area_um2": round(float(area_m[-1]), 2) if area_m else 0.0,
        "sram_2kb_macros": int(sram2k_m.group(1)) if sram2k_m else 0,
        "sram_1kb_macros": int(sram1k_m.group(1)) if sram1k_m else 0,
        "sram_macro_area_um2": round((int(sram2k_m.group(1)) if sram2k_m else 0) * 683.10 * 416.54 +
                                     (int(sram1k_m.group(1)) if sram1k_m else 0) * 479.78 * 397.50, 2),
        "dfxtp_ff_count": dfxtp_cnt,
        "dfrtp_ff_count": dfrtp_cnt,
    }


def write_sdc(sdc_path: Path, period_ns: float, post_route: bool = False) -> None:
    half = period_ns / 2.0
    lines = [
        f"create_clock -name clk -period {period_ns:.4g} -waveform {{0 {half:.4g}}} [get_ports clk_i]",
        "set_clock_uncertainty -setup 0.15 [get_clocks clk]",
        "set_clock_uncertainty -hold  0.05 [get_clocks clk]",
        "set_propagated_clock [get_clocks clk]" if post_route else "set_clock_transition 0.10 [get_clocks clk]",
        "set_max_fanout 16 [current_design]",
        "set_max_transition 0.75 [current_design]",
        "set_input_transition 0.08 [get_ports clk_i]",
        "set_load 0.020 [all_outputs]",
        "set all_in {}",
        "foreach p [all_inputs] {",
        "  set pn [get_name $p]",
        "  if {$pn ne \"clk_i\" && $pn ne \"rst_ni\"} { lappend all_in $p }",
        "}",
        "if {[llength $all_in] > 0} {",
        "  set_driving_cell -lib_cell sky130_fd_sc_hd__buf_4 -pin X $all_in",
        "  set_input_delay -clock clk -max 1.20 $all_in",
        "  set_input_delay -clock clk -min 0.10 $all_in",
        "}",
        "set_output_delay -clock clk -max 1.20 [all_outputs]",
        "set_output_delay -clock clk -min 0.00 [all_outputs]",
        "set_false_path -from [get_ports rst_ni]",
    ]
    sdc_path.write_text("\n".join(lines) + "\n")


def run_synth_sta_3corner(top: str, work: Path, synth_v: Path, period_ns: float) -> dict[str, Any]:
    """Post-synthesis 3-corner OpenSTA with explicit OpenRAM macro derates (since OpenRAM ships TT .lib only)."""
    sdc = work / f"{top}_synth.sdc"
    write_sdc(sdc, period_ns, post_route=False)
    corners = [
        ("tt_025C_1v80", LIB_TT, 1.00, 1.00),
        ("ss_100C_1v60", LIB_SS, 1.85, 1.85),  # Conservative SS derate for TT-only OpenRAM .lib
        ("ff_n40C_1v95", LIB_FF, 0.65, 0.65),  # Conservative FF derate for TT-only OpenRAM .lib
    ]
    res: dict[str, Any] = {}
    for cname, lib_p, sram_late, sram_early in corners:
        tcl = work / f"sta_synth_{cname}.tcl"
        tcl.write_text(f"""
read_lef {TLEF_NOM}
read_lef {SC_LEF}
read_lef {SRAM2K_LEF}
read_lef {SRAM1K_LEF}
read_liberty {lib_p}
read_liberty {SRAM2K_LIB}
read_liberty {SRAM1K_LIB}
read_verilog {synth_v}
link_design {top}
read_sdc {sdc}
{openroad_dont_use_tcl()}
set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met3
foreach m [get_cells -quiet -hier * -filter "ref_name =~ sky130_sram_*"] {{
  set_timing_derate -cell_delay -late {sram_late} $m
  set_timing_derate -cell_delay -early {sram_early} $m
}}
puts "=== SETUP_WORST ==="
report_checks -path_delay max -sort_by_slack -format full_clock_expanded -digits 4 -group_count 3
puts "=== HOLD_WORST ==="
report_checks -path_delay min -sort_by_slack -format full_clock_expanded -digits 4
puts "SETUP_WNS: [sta::worst_slack -max]"
puts "SETUP_TNS: [sta::total_negative_slack -max]"
puts "HOLD_WNS: [sta::worst_slack -min]"
puts "HOLD_TNS: [sta::total_negative_slack -min]"
""")
        proc = run_cmd([str(OPENROAD), "-threads", "1", "-no_init", "-exit", str(tcl)],
                       work, work / f"02_sta_synth_{cname}.log", timeout=300)
        log = proc.stdout

        def pval(k: str) -> float | None:
            m = re.search(rf"^{k}:\s*([-+]?[0-9.eE+-]+)", log, re.M)
            if not m:
                return None
            v = float(m.group(1))
            if abs(v) < 1e-6 and v != 0.0:
                v *= 1e9
            return round(v, 4)

        wns = pval("SETUP_WNS")
        eff_period = (period_ns - wns) if wns is not None else None
        res[cname] = {
            "setup_wns_ns": wns,
            "setup_tns_ns": pval("SETUP_TNS"),
            "hold_wns_ns": pval("HOLD_WNS"),
            "hold_tns_ns": pval("HOLD_TNS"),
            "fmax_mhz": round(1000.0 / eff_period, 1) if (eff_period and eff_period > 0.1) else None,
            "sram_derate": sram_late,
        }
    return res


def openroad_dont_use_tcl() -> str:
    drc_excl = sorted(load_drc_exclude())
    patterns = [
        "*_0",
        "sky130_fd_sc_hd__lpflow_*",
        "sky130_fd_sc_hd__sdf*",
        "sky130_fd_sc_hd__sedf*",
        "sky130_fd_sc_hd__sdlclkp*",
        "sky130_fd_sc_hd__probe*",
        "sky130_fd_sc_hd__ebuf*",
        "sky130_fd_sc_hd__clkdlybuf*",
        "sky130_fd_sc_hd__clkbuf_1",
        "sky130_fd_sc_hd__clkbuf_2",
        "sky130_fd_sc_hd__clkinv_1",
        "sky130_fd_sc_hd__clkinv_2",
    ] + drc_excl
    lines = ["set dont_use_list {"] + [f"  {p}" for p in patterns] + [
        "}",
        "foreach pat $dont_use_list {",
        "  catch { set_dont_use $pat }",
        "}",
    ]
    return "\n".join(lines)


def run_openroad_pnr(top: str, work: Path, synth_v: Path, period_ns: float,
                     die_area: tuple[float, float, float, float] | None,
                     util: float, do_drt: bool, fast_place_only: bool = False,
                     threads: int = 1) -> dict[str, Any]:
    sdc = work / f"{top}_pnr.sdc"
    write_sdc(sdc, period_ns, post_route=False)
    routed_def = work / f"{top}.def"
    routed_v = work / f"{top}.v"
    routed_pg_v = work / f"{top}_pg.v"
    drc_rpt = work / "openroad_drt_drc.rpt"

    if die_area:
        x0, y0, x1, y1 = die_area
        fp_cmd = f"initialize_floorplan -die_area {{{x0} {y0} {x1} {y1}}} -core_area {{{x0+20} {y0+20} {x1-20} {y1-20}}} -site unithd"
    else:
        fp_cmd = f"initialize_floorplan -utilization {util:.1f} -aspect_ratio 1.0 -core_space 15.0 -site unithd"

    drt_block = f"""
global_route -congestion_iterations 60 -allow_congestion
set_propagated_clock [all_clocks]
detailed_route -output_drc {drc_rpt} -bottom_routing_layer met1 -top_routing_layer met5 -droute_end_iter 15 -verbose 1
estimate_parasitics -global_routing
""" if do_drt else """
global_route -congestion_iterations 60 -allow_congestion
set_propagated_clock [all_clocks]
estimate_parasitics -global_routing
"""

    post_place_block = """
detailed_placement
estimate_parasitics -placement
""" if fast_place_only else f"""
estimate_parasitics -placement
repair_design -max_wire_length 4000
repair_tie_fanout -separation 0 sky130_fd_sc_hd__conb_1/HI
repair_tie_fanout -separation 0 sky130_fd_sc_hd__conb_1/LO
detailed_placement
check_placement -verbose

clock_tree_synthesis -root_buf sky130_fd_sc_hd__clkbuf_16 \\
  -buf_list {{sky130_fd_sc_hd__clkbuf_4 sky130_fd_sc_hd__clkbuf_8 sky130_fd_sc_hd__clkbuf_16}} \\
  -sink_clustering_enable -sink_clustering_size 25 -sink_clustering_max_diameter 60
set_propagated_clock [all_clocks]
estimate_parasitics -placement
repair_clock_nets
detailed_placement

repair_timing -setup -slack_margin 0.10 -max_buffer_percent 10
repair_timing -hold  -slack_margin 0.05 -allow_setup_violations -max_buffer_percent 60
detailed_placement
check_placement -verbose

filler_placement {{sky130_fd_sc_hd__decap_12 sky130_fd_sc_hd__decap_8 sky130_fd_sc_hd__decap_6 sky130_fd_sc_hd__decap_4 sky130_fd_sc_hd__decap_3 sky130_fd_sc_hd__fill_8 sky130_fd_sc_hd__fill_4 sky130_fd_sc_hd__fill_2 sky130_fd_sc_hd__fill_1}}
add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$|^vccd1$}} -power
add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$|^vssd1$}} -ground

{drt_block}
"""

    pnr_tcl = work / "03_pnr.tcl"
    pnr_tcl.write_text(f"""
read_lef {TLEF_NOM}
read_lef {SC_LEF}
read_lef {SRAM2K_LEF}
read_lef {SRAM1K_LEF}
define_corners ss ff
read_liberty -corner ss {LIB_SS}
read_liberty -corner ff {LIB_FF}
read_liberty -corner ss {SRAM2K_LIB}
read_liberty -corner ff {SRAM2K_LIB}
read_liberty -corner ss {SRAM1K_LIB}
read_liberty -corner ff {SRAM1K_LIB}
read_verilog {synth_v}
link_design {top}
read_sdc {sdc}
{openroad_dont_use_tcl()}

{fp_cmd}

make_tracks li1  -x_offset 0.23 -x_pitch 0.46 -y_offset 0.17 -y_pitch 0.34
make_tracks met1 -x_offset 0.17 -x_pitch 0.34 -y_offset 0.17 -y_pitch 0.34
make_tracks met2 -x_offset 0.23 -x_pitch 0.46 -y_offset 0.23 -y_pitch 0.46
make_tracks met3 -x_offset 0.34 -x_pitch 0.68 -y_offset 0.34 -y_pitch 0.68
make_tracks met4 -x_offset 0.46 -x_pitch 0.92 -y_offset 0.46 -y_pitch 0.92
make_tracks met5 -x_offset 1.70 -x_pitch 3.40 -y_offset 1.70 -y_pitch 3.40

# Place any OpenRAM hard macros cleanly along West/East perimeter facing central stdcell sea
set db [ord::get_db]
set blk [[$db getChip] getBlock]
set dbu [expr {{double([$blk getDbUnitsPerMicron])}}]
set core [$blk getCoreArea]
set cx0 [expr {{[$core xMin] / $dbu}}]
set cy0 [expr {{[$core yMin] / $dbu}}]
set cx1 [expr {{[$core xMax] / $dbu}}]
set cy1 [expr {{[$core yMax] / $dbu}}]

set macros {{}}
foreach inst [$blk getInsts] {{
  if {{[[$inst getMaster] getType] eq "BLOCK"}} {{
    lappend macros $inst
  }}
}}
set n_mac [llength $macros]
puts "HARD_MACROS_FOUND: $n_mac"
if {{$n_mac > 0}} {{
  set left_y [expr {{$cy0 + 25.0}}]
  set right_y [expr {{$cy0 + 25.0}}]
  set idx 0
  foreach m $macros {{
    set master [$m getMaster]
    set mw [expr {{[$master getWidth] / $dbu}}]
    set mh [expr {{[$master getHeight] / $dbu}}]
    if {{$idx % 2 == 0}} {{
      set px [expr {{int(round(($cx0 + 25.0 - 0.23) / 0.46)) * 460 + 230}}]
      set py [expr {{int(round(($left_y - 0.15) / 0.68)) * 680 + 150}}]
      $m setOrient R0
      $m setLocation $px $py
      $m setPlacementStatus FIRM
      set left_y [expr {{$left_y + $mh + 40.0}}]
    }} else {{
      set px [expr {{int(round(($cx1 - 25.0 - $mw - 0.23) / 0.46)) * 460 + 230}}]
      set py [expr {{int(round(($right_y - 0.15) / 0.68)) * 680 + 150}}]
      $m setOrient MY
      $m setLocation $px $py
      $m setPlacementStatus FIRM
      set right_y [expr {{$right_y + $mh + 40.0}}]
    }}
    puts [format "PLACED_MACRO: %s (%s) at (%.1f, %.1f) size (%.1f x %.1f)" [$m getName] [$master getName] [expr {{$px/$dbu}}] [expr {{$py/$dbu}}] $mw $mh]
    incr idx
  }}
}}

place_pins -hor_layers met3 -ver_layers met2 -random

tapcell -distance 14 -halo_width_x 12.0 -halo_width_y 12.0 \\
  -tapcell_master sky130_fd_sc_hd__tapvpwrvgnd_1 \\
  -endcap_master sky130_fd_sc_hd__decap_3

add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$|^vccd1$}} -power
add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$|^vssd1$}} -ground
set_voltage_domain -name CORE -power VPWR -ground VGND
define_pdn_grid -name stdcell_grid -voltage_domains CORE -pins {{met5}}
add_pdn_stripe -grid stdcell_grid -layer met1 -width 0.48 -followpins
add_pdn_stripe -grid stdcell_grid -layer met4 -width 1.60 -pitch 50.0 -offset 12.0
add_pdn_stripe -grid stdcell_grid -layer met5 -width 1.60 -pitch 50.0 -offset 12.0
add_pdn_connect -grid stdcell_grid -layers {{met1 met4}}
add_pdn_connect -grid stdcell_grid -layers {{met4 met5}}
if {{$n_mac > 0}} {{
  define_pdn_grid -macro -name macro_grid -voltage_domains CORE -cells {{sky130_sram_2kbyte_1rw1r_32x512_8 sky130_sram_1kbyte_1rw1r_32x256_8}} -halo {{12.0 12.0}}
  add_pdn_connect -grid macro_grid -layers {{met4 met5}}
}}
pdngen

set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met3
set_routing_layers -signal met1-met5 -clock met1-met5

set gp_dens [expr {{$n_mac > 0 ? 0.58 : 0.65}}]
global_placement -density $gp_dens -pad_left 1 -pad_right 1
{post_place_block}

write_def {routed_def}
write_verilog {routed_v}
write_verilog -include_pwr_gnd -remove_cells {{sky130_fd_sc_hd__fill_1 sky130_fd_sc_hd__fill_2 sky130_fd_sc_hd__fill_4 sky130_fd_sc_hd__fill_8 sky130_fd_sc_hd__tapvpwrvgnd_1}} {routed_pg_v}

puts "=== METRICS_REPORT ==="
report_design_area
set die [$blk getDieArea]
set die_w [expr {{([$die xMax] - [$die xMin]) / $dbu}}]
set die_h [expr {{([$die yMax] - [$die yMin]) / $dbu}}]
puts [format "DIE_UM: %.3f %.3f %.3f" $die_w $die_h [expr {{$die_w * $die_h}}]]
puts "SS_WNS: [sta::worst_slack -corner ss -max]"
puts "FF_HOLD_WNS: [sta::worst_slack -corner ff -min]"
""")
    proc = run_cmd([str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(pnr_tcl)],
                   work, work / "03_openroad_pnr.log", timeout=3600)
    log = proc.stdout
    die_m = re.search(r"DIE_UM:\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)", log)
    util_m = re.search(r"Design area\s+([0-9.]+)\s+u\^2\s+([0-9.]+)%\s+utilization", log)
    ss_wns_m = re.search(r"^SS_WNS:\s*([-+]?[0-9.eE+-]+)", log, re.M)
    ff_hld_m = re.search(r"^FF_HOLD_WNS:\s*([-+]?[0-9.eE+-]+)", log, re.M)
    drt_viols = len(re.findall(r"^\s*violation type:", drc_rpt.read_text(), re.M)) if drc_rpt.exists() else None
    macros_placed = re.findall(r"PLACED_MACRO:\s+(\S+)\s+\((\S+)\)\s+at\s+\(([0-9.]+),\s+([0-9.]+)\)\s+size\s+\(([0-9.]+)\s+x\s+([0-9.]+)\)", log)

    def _norm_ns(m: re.Match[str] | None) -> float | None:
        if not m:
            return None
        v = float(m.group(1))
        if abs(v) < 1e-6 and v != 0.0:
            v *= 1e9
        return round(v, 4)

    ss_wns = _norm_ns(ss_wns_m)
    ff_hold = _norm_ns(ff_hld_m)
    ss_eff = (period_ns - ss_wns) if ss_wns is not None else None

    return {
        "die_w_um": float(die_m.group(1)) if die_m else None,
        "die_h_um": float(die_m.group(2)) if die_m else None,
        "die_area_mm2": round(float(die_m.group(3)) / 1e6, 4) if die_m else None,
        "design_area_um2": float(util_m.group(1)) if util_m else None,
        "utilization_pct": float(util_m.group(2)) if util_m else None,
        "post_grt_ss_wns_ns": ss_wns,
        "post_grt_ss_fmax_mhz": round(1000.0 / ss_eff, 1) if (ss_eff and ss_eff > 0.1) else None,
        "post_grt_ff_hold_wns_ns": ff_hold,
        "openroad_drt_drvs": drt_viols,
        "routed_def": str(routed_def),
        "routed_pg_v": str(routed_pg_v),
        "macros_placed": [
            {"name": n, "master": m, "x": float(x), "y": float(y), "w": float(w), "h": float(h)}
            for n, m, x, y, w, h in macros_placed
        ],
    }


def render_layout_png(top: str, pnr_info: dict[str, Any], def_path: Path, png_out: Path) -> None:
    """Render clean floorplan / routed macro + cell density PNG from OpenROAD DEF."""
    die_w = pnr_info.get("die_w_um") or 1000.0
    die_h = pnr_info.get("die_h_um") or 1000.0
    fig, ax = plt.subplots(figsize=(9, 8), dpi=180)
    ax.set_facecolor("#0f172a")
    ax.add_patch(Rectangle((0, 0), die_w, die_h, facecolor="#1e293b", edgecolor="#38bdf8", linewidth=2.0))

    # Plot stdcell placement density scatter (subsampled from DEF COMPONENTS for crisp fast visual)
    xs, ys = [], []
    if def_path.exists():
        comp_re = re.compile(r"^\s*-\s+\S+\s+sky130_fd_sc_hd__(?!fill_|decap_|tap)(\S+)\s+\+\s+(?:PLACED|FIXED)\s+\(\s*(\d+)\s+(\d+)\s*\)")
        with def_path.open() as f:
            for idx, line in enumerate(f):
                if (idx & 3) != 0:
                    continue
                m = comp_re.match(line)
                if m:
                    xs.append(int(m.group(2)) / 1000.0)
                    ys.append(int(m.group(3)) / 1000.0)
    if xs:
        ax.scatter(xs, ys, s=0.35, c="#34d399", alpha=0.45, linewidths=0, label="sky130_fd_sc_hd StdCells")

    for mac in pnr_info.get("macros_placed", []):
        is_2k = "2kbyte" in mac["master"]
        fc = "#f59e0b" if is_2k else "#a855f7"
        ax.add_patch(Rectangle((mac["x"], mac["y"]), mac["w"], mac["h"],
                               facecolor=fc, edgecolor="#ffffff", alpha=0.85, linewidth=1.4))
        short = "2KB 1RW1R\nOpenRAM" if is_2k else "1KB 1RW1R\nOpenRAM"
        ax.text(mac["x"] + mac["w"] / 2, mac["y"] + mac["h"] / 2, short,
                color="#0f172a", fontsize=8, fontweight="bold", ha="center", va="center")

    ax.set_xlim(-die_w * 0.04, die_w * 1.04)
    ax.set_ylim(-die_h * 0.04, die_h * 1.04)
    ax.set_aspect("equal")
    ax.set_xlabel("X (µm)", color="#e2e8f0")
    ax.set_ylabel("Y (µm)", color="#e2e8f0")
    ax.tick_params(colors="#cbd5e1")
    title = f"CoreKernel-O2 SKY130A ASIC Layout: {top} ({die_w:.0f} × {die_h:.0f} µm = {die_w*die_h/1e6:.2f} mm²)"
    ax.set_title(title, color="#f8fafc", fontsize=11, fontweight="bold", pad=12)
    legend_items = [
        Patch(facecolor="#34d399", label="sky130_fd_sc_hd Standard Cells"),
        Patch(facecolor="#f59e0b", edgecolor="#ffffff", label="OpenRAM 2 KB 1RW1R (I$/D$)"),
        Patch(facecolor="#a855f7", edgecolor="#ffffff", label="OpenRAM 1 KB 1RW1R (TAGE)"),
    ]
    leg = ax.legend(handles=legend_items, loc="upper right", facecolor="#0f172a", edgecolor="#475569", fontsize=8)
    for txt in leg.get_texts():
        txt.set_color("#f1f5f9")
    png_out.parent.mkdir(parents=True, exist_ok=True)
    fig.patch.set_facecolor("#0f172a")
    fig.savefig(png_out, bbox_inches="tight")
    plt.close(fig)


def run_magic_drc_lvs(top: str, work: Path, routed_def: Path, routed_pg_v: Path) -> dict[str, Any]:
    gds_out = work / f"{top}.gds"
    lvs_spice = work / f"{top}_lvs.spice"
    for old_ext in work.glob("*.ext"):
        old_ext.unlink()
    mag_file = work / f"{top}.mag"
    if mag_file.exists():
        mag_file.unlink()

    tcl = work / "04_magic_drc.tcl"
    tcl.write_text(f"""
drc off
addpath {SRAM_REF}/maglef
lef read {TLEF_NOM}
def read {routed_def}
load {top}
select top cell
save {top}
cif *hier write disable
gds write {gds_out}
drc style drc(full)
drc euclidean on
drc on
drc check
drc catchup
drc count total
quit -noprompt
""")
    p_drc = run_cmd([str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl)],
                    work, work / "04_magic_drc.log", timeout=600)
    m = re.search(r"Total DRC errors found:\s*(\d+)", p_drc.stdout + p_drc.stderr)
    drc_cnt = int(m.group(1)) if m else -1

    tcl_ext = work / "04b_magic_ext.tcl"
    tcl_ext.write_text(f"""
drc off
addpath {SRAM_REF}/maglef
load {top}
select top cell
extract no all
extract do local
extract unique
extract all
ext2spice lvs
ext2spice -o {lvs_spice}
quit -noprompt
""")
    run_cmd([str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl_ext)],
            work, work / "04b_magic_ext.log", timeout=600)

    # Bind unused conb_1 HI/LO pins for 1:1 Netgen LVS match
    text = routed_pg_v.read_text()
    cnt = [0]
    wires: list[str] = []

    def fix_conb(mo: re.Match[str]) -> str:
        b = mo.group(0)
        if ".HI(" not in b:
            w = f"_lvs_hi_{cnt[0]}"; cnt[0] += 1; wires.append(w)
            b = b.replace("(.VGND", f"(.HI({w}),\n    .VGND", 1) if "(.VGND" in b else b.replace("(", f"(.HI({w}),\n    ", 1)
        if ".LO(" not in b:
            w = f"_lvs_lo_{cnt[0]}"; cnt[0] += 1; wires.append(w)
            b = b.replace("(.VGND", f"(.LO({w}),\n    .VGND", 1) if "(.VGND" in b else b.replace("(", f"(.LO({w}),\n    ", 1)
        return b

    fixed = re.sub(r"sky130_fd_sc_hd__conb_1\s+\S+\s*\([^;]+\);", fix_conb, text)
    if wires:
        fixed = fixed.replace(" sky130_fd_sc_hd__", "".join(f" wire {w};\n" for w in wires) + " sky130_fd_sc_hd__", 1)
    pg_lvs = work / f"{top}_pg_lvs.v"
    pg_lvs.write_text(fixed)

    lvs_rpt = work / "05_netgen_lvs.rpt"
    ng_base = Path.home() / ".local/eda/netgen/usr/lib/netgen"
    ng_exec = ng_base / "tcl/netgenexec"
    ng_tcl = ng_base / "tcl/netgen.tcl"
    if ng_exec.is_file() and ng_tcl.is_file():
        shim = work / "_netgen_local.tcl"
        shim.write_text(ng_tcl.read_text().replace(
            "load /usr/lib/netgen/tcl/tclnetgen.so",
            f"load {ng_base}/tcl/tclnetgen.so",
        ))
        lvs_tcl = work / "05_netgen.tcl"
        lvs_tcl.write_text(f"""
set argv {{}}
set argc 0
source {shim}
set c1 [readnet spice {lvs_spice}]
set c2 [readnet spice {SC_SPICE}]
readnet verilog {pg_lvs} $c2
lvs [list $c1 {top}] [list $c2 {top}] {NETGEN_SETUP} {lvs_rpt}
quit
""")
        run_cmd([str(ng_exec), str(lvs_tcl)], work, work / "05_netgen_stdout.log", timeout=600, check=False)
    else:
        lvs_tcl = work / "05_netgen.tcl"
        lvs_tcl.write_text(f"readnet spice {lvs_spice} 1\nreadnet spice {SC_SPICE} 2\nreadnet verilog {pg_lvs} 2\nlvs {{1 {top}}} {{2 {top}}} {NETGEN_SETUP} {lvs_rpt}\nquit\n")
        run_cmd([str(NETGEN), "-batch", "source", str(lvs_tcl)], work, work / "05_netgen_stdout.log", timeout=600, check=False)

    rpt = lvs_rpt.read_text() if lvs_rpt.exists() else ""
    lvs_ok = (
        ("Circuits match uniquely." in rpt)
        and ("Netlists do not match" not in rpt)
        and ("Pin matching failed" not in rpt)
        and ("(no matching pin)" not in rpt)
    )

    return {
        "magic_drc_total": drc_cnt,
        "lvs_status": "MATCH" if lvs_ok else "MISMATCH",
        "gds_exists": gds_out.exists(),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="CoreKernel-O2 SKY130A ASIC P&R & PPA Signoff")
    ap.add_argument("--target", choices=["cpu_full", "cpu_lite", "icache", "backend", "exec_slice"], default="cpu_full")
    ap.add_argument("--mode", choices=["synth-sta", "floorplan-place", "place-grt", "full-pnr"], default="synth-sta")
    ap.add_argument("--period-ns", type=float, default=10.0)
    ap.add_argument("--util", type=float, default=45.0)
    ap.add_argument("--die", type=str, default="", help="Optional explicit die WxH in um, e.g. 2800x2200")
    ap.add_argument("--threads", type=int, default=1, help="OpenROAD worker threads")
    ap.add_argument("--signoff", action="store_true", help="Run Magic DRC + GDS + Netgen LVS after full-pnr")
    ap.add_argument("--reuse-synth", action="store_true", help="Reuse existing 01_synth.v in work dir if present")
    args = ap.parse_args()

    target_map = {
        "cpu_full":   ("core_cpu_asic_top", RTL_CPU_ASIC,       {"BPU_PROFILE": 1}),
        "cpu_lite":   ("core_cpu_asic_top", RTL_CPU_ASIC,       {"BPU_PROFILE": 0}),
        "icache":     ("core_icache",       RTL_ICACHE,         {}),
        "backend":    ("core_midend_backend", RTL_MIDEND_BACKEND, {}),
        "exec_slice": ("core_mdu",          ["rtl/backend/core_mdu.sv"], {}),
    }
    top, rtl_files, params = target_map[args.target]
    work = REPO / "pnr/work" / f"{args.target}_{args.mode}"
    work.mkdir(parents=True, exist_ok=True)
    print(f"=== CoreKernel-O2 SKY130A ASIC Flow: target={args.target} top={top} mode={args.mode} T={args.period_ns}ns ===", flush=True)

    synth_v_cand = work / f"{top}_synth.v"
    yosys_log_cand = work / "01_yosys.log"
    if args.reuse_synth and synth_v_cand.is_file() and yosys_log_cand.is_file():
        print(f"  [reuse] Reusing {synth_v_cand.relative_to(REPO)}", flush=True)
        log = yosys_log_cand.read_text()
        cells_m = re.findall(r"Number of cells:\s+(\d+)", log)
        area_m = re.findall(r"Chip area for module[^\n]*:\s+([0-9.]+)", log)
        sram2k_m = re.search(r"sky130_sram_2kbyte_1rw1r_32x512_8\s+(\d+)", log)
        sram1k_m = re.search(r"sky130_sram_1kbyte_1rw1r_32x256_8\s+(\d+)", log)
        dfxtp_cnt = sum(int(x) for x in re.findall(r"sky130_fd_sc_hd__dfxtp_\d+\s+(\d+)", log))
        dfrtp_cnt = sum(int(x) for x in re.findall(r"sky130_fd_sc_hd__dfrtp_\d+\s+(\d+)", log))
        synth_v = synth_v_cand
        synth_info = {
            "synth_cells": int(cells_m[-1]) if cells_m else 0,
            "synth_stdcell_area_um2": round(float(area_m[-1]), 2) if area_m else 0.0,
            "sram_2kb_macros": int(sram2k_m.group(1)) if sram2k_m else 0,
            "sram_1kb_macros": int(sram1k_m.group(1)) if sram1k_m else 0,
            "sram_macro_area_um2": round((int(sram2k_m.group(1)) if sram2k_m else 0) * 683.10 * 416.54 +
                                         (int(sram1k_m.group(1)) if sram1k_m else 0) * 479.78 * 397.50, 2),
            "dfxtp_ff_count": dfxtp_cnt,
            "dfrtp_ff_count": dfrtp_cnt,
        }
    else:
        synth_v, synth_info = run_sv2v_yosys(top, rtl_files, work, args.period_ns, params)
    sta_synth = run_synth_sta_3corner(top, work, synth_v, args.period_ns)

    summary: dict[str, Any] = {
        "target": args.target,
        "top_module": top,
        "mode": args.mode,
        "target_period_ns": args.period_ns,
        "pdk": "sky130A (sky130_fd_sc_hd + sky130_sram_macros)",
        "synthesis": synth_info,
        "sta_post_synth_3corner": sta_synth,
    }

    if args.mode in ("floorplan-place", "place-grt", "full-pnr"):
        die_area = None
        if args.die:
            w, h = [float(v) for v in args.die.lower().split("x")]
            die_area = (0.0, 0.0, w, h)
        pnr_info = run_openroad_pnr(top, work, synth_v, args.period_ns, die_area, args.util,
                                    do_drt=(args.mode == "full-pnr"),
                                    fast_place_only=(args.mode == "floorplan-place"),
                                    threads=args.threads)
        summary["pnr"] = {k: v for k, v in pnr_info.items() if not k.endswith(("_def", "_pg_v"))}
        png_out = REPO / "results/plots" / f"sky130_{args.target}_layout.png"
        render_layout_png(top, pnr_info, Path(pnr_info["routed_def"]), png_out)
        summary["layout_png"] = png_out.relative_to(REPO).as_posix()

        if args.signoff and args.mode == "full-pnr":
            summary["signoff"] = run_magic_drc_lvs(top, work, Path(pnr_info["routed_def"]), Path(pnr_info["routed_pg_v"]))

    cat_out = REPO / "results/catalog" / f"sky130_{args.target}_{args.mode}.json"
    cat_out.parent.mkdir(parents=True, exist_ok=True)
    cat_out.write_text(json.dumps(summary, indent=2) + "\n")
    print(f"\n=== SUMMARY WRITTEN TO {cat_out.relative_to(REPO)} ===", flush=True)
    print(json.dumps(summary, indent=2), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
