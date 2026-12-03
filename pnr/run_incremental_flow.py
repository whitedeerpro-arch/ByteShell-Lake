#!/usr/bin/env python3
"""CoreKernel-O2 SKY130A Incremental Bottom-Up Synthesis & 5-Stage Checkpointed P&R Flow.

Features:
  1. First-class `--sc-lib {hd,hs}` standard-cell library selection:
     - `hd`: 9-track compact `sky130_fd_sc_hd` (`unithd` 0.46 x 2.72 um)
     - `hs`: 12-track high-speed `sky130_fd_sc_hs` (`unit` 0.48 x 3.33 um, resolved from
       `.tools/sky130_fd_sc_hs/` first with fallback to `PDK/libs.ref/sky130_fd_sc_hs`)
  2. SHA-256 Cached Parallel Bottom-Up Incremental Synthesis (--mode synth / --mode bench):
     - sv2v -> fast Yosys hierarchy elaboration -> clean $paramod renaming ->
       provably sound bit-level dead-output pruning (port-preserving zero-tie of unread bits
       across the full hierarchy, stripping dead muxes & FFs without breaking port widths) ->
       canonicalized SHA-256 content-addressed module cache (pnr/cache/<mod>_<sha12>.v) ->
       parallel per-module Yosys + ABC synthesis (with `opt_clean -purge` post-dfflibmap,
       `buffer,-N,12,-S,450`, 30 fF hierarchical load, and `buf_1`/`inv_1` excluded) ->
       hierarchical gate-level assembly -> DRC-excluded cell audit -> 3-corner OpenSTA.
     - Clean plugin hooks for custom standard cells:
       --extra-lib-tt / --extra-lib-ss / --extra-lib-ff / --extra-lef / --extra-spice / --extra-map.
  3. 5-Stage .odb Checkpointed Incremental P&R + Hardened Macro Export (--mode pnr):
     - Signal-Flow Plan C 8-macro floorplan (`--floorplan {plan_c,auto}`, default `plan_c`):
       Face-to-Face vertical I$/D$ pairs + 2x2 NW TAGE + PDN-phase-safe snapping (0 PDN-0042) +
       domain-aware IO pin placement (imem on West near I$/FTQ, dmem SE bottom, mmio SE right,
       irq/mtime NE right, clk/rst top center) + dynamic default die sizing.
     - OpenRAM `max_transition` (0.04 -> 0.50 ns) work-copy patching & complete `dont_use`
       (including `*__dly*`, `*__buf_1`, `*__inv_1`, `*__einv*`, `*__clkinvlp*`, `drc_exclude.cells`).
     - Timing-driven placement (`global_placement -timing_driven` by default) + 3-corner logging.
     - Optional Stage 3/4 strictly 0-load dangling output purge (`purge_dangling_signal_outputs`,
       enabled by default, disable with `--no-purge-dangling-outputs`) that strips zero-fanout
       non-macro SIGNAL OUTPUT shells (e.g. dangling `rvfi_o` `buf_2`/`conb_1`) & empty dead nets
       while preserving all power/ground, tap/decap/filler, macro, and live logic cells.
     - 01_fp_pdn.odb (fp) -> 02_placed.odb (place) -> 03_cts.odb (cts) -> 04_grt.odb (grt) -> 05_drt.odb (drt).
     - Optional --signoff: Magic drc(full) + GDSII + Netgen LVS.

Zero hardcoded user paths: resolves repo via Path(__file__), PDK via PDK_ROOT / ~/.volare/sky130A.
"""
from __future__ import annotations

import argparse
import concurrent.futures
from dataclasses import dataclass
import hashlib
import json
import math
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
FLOW_SCHEMA_VERSION = "inc_flow_v3_clean_hs_planc"

STAGES = ("fp", "place", "cts", "grt", "drt")
STAGE_ODB = {
    "fp": "01_fp_pdn.odb",
    "place": "02_placed.odb",
    "cts": "03_cts.odb",
    "grt": "04_grt.odb",
    "drt": "05_drt.odb",
}


@dataclass(frozen=True)
class ScLibProfile:
    name: str
    lib_name: str
    prefix: str
    root: Path
    tlef: Path
    sc_lef: Path
    sc_gds: Path
    sc_spice: Path
    sc_mag_dir: Path | None
    lib_tt: Path
    lib_ss: Path
    lib_ff: Path
    drc_exclude_file: Path
    site: str
    site_w_um: float
    site_h_um: float
    macro_snap_x_pitch_um: float
    macro_snap_x_offset_um: float
    macro_snap_y_pitch_um: float
    macro_snap_y_offset_um: float
    tracks: tuple[tuple[str, float, float, float, float], ...]
    drv_cell: str
    insbuf_cell: str
    conb_cell: str
    tapcell_master: str
    endcap_master: str
    clk_root_buf: str
    clk_buf_list: tuple[str, ...]
    filler_cells: tuple[str, ...]
    pg_remove_cells: tuple[str, ...]
    weak_bufs: frozenset[str]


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
SRAM_REF = PDK / "libs.ref/sky130_sram_macros"
OL_TECH = PDK / "libs.tech/openlane"
MAGIC_RC = PDK / "libs.tech/magic/sky130A.magicrc"
NETGEN_SETUP = PDK / "libs.tech/netgen/sky130A_setup.tcl"

SRAM2K_LEF = SRAM_REF / "lef/sky130_sram_2kbyte_1rw1r_32x512_8.lef"
SRAM1K_LEF = SRAM_REF / "lef/sky130_sram_1kbyte_1rw1r_32x256_8.lef"
SRAM2K_LIB = SRAM_REF / "lib/sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib"
SRAM1K_LIB = SRAM_REF / "lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib"
SRAM2K_SPICE = SRAM_REF / "spice/sky130_sram_2kbyte_1rw1r_32x512_8.spice"
SRAM1K_SPICE = SRAM_REF / "spice/sky130_sram_1kbyte_1rw1r_32x256_8.spice"

RCX_NOM = OL_TECH / "rules.openrcx.sky130A.nom.magic"
RCX_MAX = OL_TECH / "rules.openrcx.sky130A.max.magic"
RCX_MIN = OL_TECH / "rules.openrcx.sky130A.min.magic"


def _build_sc_lib_profiles() -> dict[str, ScLibProfile]:
    # 1. sky130_fd_sc_hd (9-track, 0.46 x 2.72 um, site unithd)
    hd_root = PDK / "libs.ref/sky130_fd_sc_hd"
    hd_pfx = "sky130_fd_sc_hd__"
    hd_profile = ScLibProfile(
        name="hd",
        lib_name="sky130_fd_sc_hd",
        prefix=hd_pfx,
        root=hd_root,
        tlef=hd_root / "techlef/sky130_fd_sc_hd__nom.tlef",
        sc_lef=hd_root / "lef/sky130_fd_sc_hd.lef",
        sc_gds=hd_root / "gds/sky130_fd_sc_hd.gds",
        sc_spice=hd_root / "spice/sky130_fd_sc_hd.spice",
        sc_mag_dir=(hd_root / "mag") if (hd_root / "mag").is_dir() else None,
        lib_tt=hd_root / "lib/sky130_fd_sc_hd__tt_025C_1v80.lib",
        lib_ss=hd_root / "lib/sky130_fd_sc_hd__ss_100C_1v60.lib",
        lib_ff=hd_root / "lib/sky130_fd_sc_hd__ff_n40C_1v95.lib",
        drc_exclude_file=OL_TECH / "sky130_fd_sc_hd/drc_exclude.cells",
        site="unithd",
        site_w_um=0.46,
        site_h_um=2.72,
        macro_snap_x_pitch_um=0.46,
        macro_snap_x_offset_um=0.23,
        macro_snap_y_pitch_um=0.68,
        macro_snap_y_offset_um=0.15,
        tracks=(
            ("li1",  0.23, 0.46, 0.17, 0.34),
            ("met1", 0.17, 0.34, 0.17, 0.34),
            ("met2", 0.23, 0.46, 0.23, 0.46),
            ("met3", 0.34, 0.68, 0.34, 0.68),
            ("met4", 0.46, 0.92, 0.46, 0.92),
            ("met5", 1.70, 3.40, 1.70, 3.40),
        ),
        drv_cell=f"{hd_pfx}buf_4",
        insbuf_cell=f"{hd_pfx}buf_2",
        conb_cell=f"{hd_pfx}conb_1",
        tapcell_master=f"{hd_pfx}tapvpwrvgnd_1",
        endcap_master=f"{hd_pfx}decap_3",
        clk_root_buf=f"{hd_pfx}clkbuf_16",
        clk_buf_list=(f"{hd_pfx}clkbuf_4", f"{hd_pfx}clkbuf_8", f"{hd_pfx}clkbuf_16"),
        filler_cells=(
            f"{hd_pfx}decap_12", f"{hd_pfx}decap_8", f"{hd_pfx}decap_6",
            f"{hd_pfx}decap_4", f"{hd_pfx}decap_3",
            f"{hd_pfx}fill_8", f"{hd_pfx}fill_4", f"{hd_pfx}fill_2", f"{hd_pfx}fill_1",
        ),
        pg_remove_cells=(
            f"{hd_pfx}fill_1", f"{hd_pfx}fill_2", f"{hd_pfx}fill_4",
            f"{hd_pfx}fill_8", f"{hd_pfx}tapvpwrvgnd_1",
        ),
        weak_bufs=frozenset({f"{hd_pfx}buf_1", f"{hd_pfx}inv_1"}),
    )

    # 2. sky130_fd_sc_hs (12-track high-speed, 0.48 x 3.33 um, site unit)
    # Search REPO/.tools/sky130_fd_sc_hs FIRST, fallback to PDK/libs.ref/sky130_fd_sc_hs
    hs_tools = REPO / ".tools/sky130_fd_sc_hs"
    hs_pdk = PDK / "libs.ref/sky130_fd_sc_hs"
    hs_root = hs_tools if (hs_tools / "lib/sky130_fd_sc_hs__ss_100C_1v60.lib").is_file() else hs_pdk
    hs_drc_tools = hs_tools / "drc_exclude.cells"
    hs_drc_ol = OL_TECH / "sky130_fd_sc_hs/drc_exclude.cells"
    hs_drc_file = hs_drc_tools if hs_drc_tools.is_file() else hs_drc_ol
    hs_pfx = "sky130_fd_sc_hs__"
    hs_profile = ScLibProfile(
        name="hs",
        lib_name="sky130_fd_sc_hs",
        prefix=hs_pfx,
        root=hs_root,
        tlef=hs_root / "techlef/sky130_fd_sc_hs__nom.tlef",
        sc_lef=hs_root / "lef/sky130_fd_sc_hs.lef",
        sc_gds=hs_root / "gds/sky130_fd_sc_hs.gds",
        sc_spice=hs_root / "spice/sky130_fd_sc_hs.spice",
        sc_mag_dir=(hs_root / "mag") if (hs_root / "mag").is_dir() else None,
        lib_tt=hs_root / "lib/sky130_fd_sc_hs__tt_025C_1v80.lib",
        lib_ss=hs_root / "lib/sky130_fd_sc_hs__ss_100C_1v60.lib",
        lib_ff=hs_root / "lib/sky130_fd_sc_hs__ff_n40C_1v95.lib",
        drc_exclude_file=hs_drc_file,
        site="unit",
        site_w_um=0.48,
        site_h_um=3.33,
        macro_snap_x_pitch_um=0.48,
        macro_snap_x_offset_um=0.24,
        macro_snap_y_pitch_um=3.33,
        macro_snap_y_offset_um=0.0,
        tracks=(
            ("li1",  0.24, 0.48, 0.185, 0.37),
            ("met1", 0.185, 0.37, 0.185, 0.37),
            ("met2", 0.24, 0.48, 0.24, 0.48),
            ("met3", 0.37, 0.74, 0.37, 0.74),
            ("met4", 0.48, 0.96, 0.48, 0.96),
            ("met5", 1.85, 3.33, 1.85, 3.33),
        ),
        drv_cell=f"{hs_pfx}buf_4",
        insbuf_cell=f"{hs_pfx}buf_2",
        conb_cell=f"{hs_pfx}conb_1",
        tapcell_master=f"{hs_pfx}tapvpwrvgnd_1",
        endcap_master=f"{hs_pfx}decap_4",
        clk_root_buf=f"{hs_pfx}clkbuf_16",
        clk_buf_list=(f"{hs_pfx}clkbuf_4", f"{hs_pfx}clkbuf_8", f"{hs_pfx}clkbuf_16"),
        filler_cells=(
            f"{hs_pfx}decap_8", f"{hs_pfx}decap_4",
            f"{hs_pfx}fill_8", f"{hs_pfx}fill_4", f"{hs_pfx}fill_2", f"{hs_pfx}fill_1",
        ),
        pg_remove_cells=(
            f"{hs_pfx}fill_1", f"{hs_pfx}fill_2", f"{hs_pfx}fill_4",
            f"{hs_pfx}fill_8", f"{hs_pfx}tapvpwrvgnd_1",
        ),
        weak_bufs=frozenset({f"{hs_pfx}buf_1", f"{hs_pfx}inv_1"}),
    )
    return {"hd": hd_profile, "hs": hs_profile}


SC_LIB_PROFILES: dict[str, ScLibProfile] = _build_sc_lib_profiles()


def get_sc_profile(sc_lib: str | ScLibProfile | None = None) -> ScLibProfile:
    if isinstance(sc_lib, ScLibProfile):
        return sc_lib
    key = sc_lib or "hd"
    if key not in SC_LIB_PROFILES:
        raise ValueError(f"Unknown --sc-lib '{key}'. Choices: {', '.join(sorted(SC_LIB_PROFILES))}")
    prof = SC_LIB_PROFILES[key]
    for label, p in [
        ("tlef", prof.tlef),
        ("sc_lef", prof.sc_lef),
        ("lib_tt", prof.lib_tt),
        ("lib_ss", prof.lib_ss),
        ("lib_ff", prof.lib_ff),
    ]:
        if not p.is_file():
            raise FileNotFoundError(
                f"Standard-cell library '{key}' ({prof.lib_name}) missing {label}: {p}"
            )
    return prof


# Backward-compatible module-level aliases (defaulting to sky130_fd_sc_hd)
_HD_DEF = SC_LIB_PROFILES["hd"]
SC_HD = _HD_DEF.root
OL_HD = OL_TECH / "sky130_fd_sc_hd"
TLEF_NOM = _HD_DEF.tlef
SC_LEF = _HD_DEF.sc_lef
SC_GDS = _HD_DEF.sc_gds
SC_SPICE = _HD_DEF.sc_spice
LIB_TT = _HD_DEF.lib_tt
LIB_SS = _HD_DEF.lib_ss
LIB_FF = _HD_DEF.lib_ff
DRC_EXCLUDE_FILE = _HD_DEF.drc_exclude_file

EDA_TOOLS = Path(os.environ.get("EDA_TOOLS_DIR", "/opt/eda_tools"))
YOSYS = resolve_bin("yosys", [EDA_BIN])
OPENROAD = resolve_bin("openroad", [EDA_BIN])
SV2V = resolve_bin("sv2v", [REPO / ".tools/sv2v", EDA_TOOLS / "bin", EDA_TOOLS / "sv2v"])
MAGIC = resolve_bin("magic", [EDA_BIN, Path.home() / ".local/bin"])
NETGEN = resolve_bin("netgen", [EDA_BIN, Path.home() / ".local/bin"])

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
    "rtl/dft/core_mbist_ctrl.sv",
    "rtl/dft/core_jtag_tap.sv",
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

RTL_DCACHE = [
    "rtl/sram/core_sram_1rw1r_wrap.sv",
    "rtl/memblock/core_dcache.sv",
]

RTL_MEMBLOCK = [
    "rtl/common/core_prefix_adder.sv",
    "rtl/sram/core_sram_1rw1r_wrap.sv",
    "rtl/memblock/core_tlb.sv",
    "rtl/memblock/core_ptw.sv",
    "rtl/memblock/core_dcache.sv",
    "rtl/memblock/core_memblock.sv",
]

BAD_CELL_TOKENS = (
    "__lpflow_", "__sdf", "__sedf", "__sdlclkp", "__dly", "__clkdly",
    "__clkbuf_", "__clkinv", "__decap_", "__fill_", "__tap", "__diode_",
    "__probe", "__ebuf", "__einv", "__macro_sparecell",
    "__dlx", "__dlr", "__dls", "__dlb", "__edf",
)

# Backward-compatible default weak buffer ban set (per-library sets live on ScLibProfile.weak_bufs)
ABC_BAN_WEAK_BUFS = set(_HD_DEF.weak_bufs)

# Balanced AIG depth (`&b`) + realistic 130 nm buffering (`buffer,-N,12,-S,450`) replacing broken `buffer,-c`
ABC_SCRIPT_DEFAULT = "+strash;&get,-n;&b;&dch,-f;&nf,{D};&put;buffer,-N,12,-S,450;upsize,{D};dnsize,{D};stime,-p"


def resolve_target(target: str, bpu_profile: int) -> tuple[str, list[str], dict[str, int]]:
    table: dict[str, tuple[str, list[str], dict[str, int]]] = {
        "core_cpu_asic_top": ("core_cpu_asic_top", RTL_CPU_ASIC, {"BPU_PROFILE": bpu_profile}),
        "cpu_full": ("core_cpu_asic_top", RTL_CPU_ASIC, {"BPU_PROFILE": 1}),
        "cpu_lite": ("core_cpu_asic_top", RTL_CPU_ASIC, {"BPU_PROFILE": 0}),
        "core_cpu_lite": ("core_cpu_asic_top", RTL_CPU_ASIC, {"BPU_PROFILE": 0}),
        "core_midend_backend": ("core_midend_backend", RTL_MIDEND_BACKEND, {}),
        "backend": ("core_midend_backend", RTL_MIDEND_BACKEND, {}),
        "core_icache": ("core_icache", RTL_ICACHE, {}),
        "icache": ("core_icache", RTL_ICACHE, {}),
        "core_dcache": ("core_dcache", RTL_DCACHE, {}),
        "core_memblock": ("core_memblock", RTL_MEMBLOCK, {}),
        "core_mdu": ("core_mdu", ["rtl/common/core_prefix_adder.sv", "rtl/backend/core_mdu.sv"], {}),
        "exec_slice": ("core_mdu", ["rtl/common/core_prefix_adder.sv", "rtl/backend/core_mdu.sv"], {}),
        "core_alu": ("core_alu", ["rtl/common/core_prefix_adder.sv", "rtl/backend/core_alu.sv"], {}),
        "core_bru": ("core_bru", ["rtl/common/core_prefix_adder.sv", "rtl/backend/core_bru.sv"], {}),
        "core_rename": ("core_rename", ["rtl/midend/core_rename.sv"], {}),
        "core_rob": ("core_rob", ["rtl/backend/core_rob.sv"], {}),
        "core_prf": ("core_prf", ["rtl/backend/core_prf.sv"], {}),
    }
    if target not in table:
        raise ValueError(f"Unknown target '{target}'. Choices: {', '.join(sorted(table))}")
    return table[target]


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def sha256_files(paths: list[Path]) -> str:
    h = hashlib.sha256()
    for p in sorted(paths, key=lambda x: str(x)):
        h.update(p.name.encode("utf-8"))
        h.update(b"\x00")
        h.update(p.read_bytes())
        h.update(b"\x00")
    return h.hexdigest()


def run_cmd(
    argv: list[str],
    cwd: Path,
    log_path: Path,
    timeout: int = 1800,
    check: bool = True,
    quiet: bool = False,
) -> tuple[subprocess.CompletedProcess[str], float]:
    env = os.environ.copy()
    env["PDK_ROOT"] = str(PDK.parent)
    t0 = time.time()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("w") as lf:
        proc = subprocess.run(
            argv,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=lf,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
        )
    dt = time.time() - t0
    combined = log_path.read_text(errors="replace")
    proc = subprocess.CompletedProcess(argv, proc.returncode, stdout=combined, stderr="")
    if not quiet:
        print(f"  [{dt:6.1f}s] {' '.join(argv[:3])} -> rc={proc.returncode} ({log_path.name})", flush=True)
    if check and proc.returncode != 0:
        tail = "\n".join(combined.splitlines()[-40:])
        raise RuntimeError(f"Command failed rc={proc.returncode} ({log_path}):\n{tail}")
    return proc, dt


def load_drc_exclude(sc_lib: str | ScLibProfile | None = None) -> set[str]:
    prof = get_sc_profile(sc_lib)
    out: set[str] = set()
    if prof.drc_exclude_file.is_file():
        for line in prof.drc_exclude_file.read_text().splitlines():
            s = line.strip()
            if s and not s.startswith("#"):
                out.add(s)
    return out


def build_patched_sram_lib(src_lib: Path, dst_lib: Path) -> Path:
    """Copy an OpenRAM Liberty file into work/ and patch bogus `max_transition : 0.04;` -> `0.50;`
    (matching `default_max_transition : 0.5;`) so OpenROAD repair_design/STA never thrashes on SRAM pins."""
    dst_lib.parent.mkdir(parents=True, exist_ok=True)
    raw = src_lib.read_text()
    patched = re.sub(r"(max_transition\s*:\s*)0\.04(\s*;)", r"\g<1>0.50\g<2>", raw)
    dst_lib.write_text(patched)
    return dst_lib


def extract_liberty_blocks(lib_text: str, block_kind: str) -> list[tuple[str, str]]:
    """Extract top-level named Liberty blocks (e.g. `cell`, `lu_table_template`)."""
    pat = re.compile(rf'^\s*{block_kind}\s*\(\s*"?([^")\s]+)"?\s*\)\s*\{{')
    results: list[tuple[str, str]] = []
    lines = lib_text.splitlines(keepends=True)
    in_blk = False
    depth = 0
    cur_name = ""
    buf: list[str] = []
    for line in lines:
        if not in_blk:
            m = pat.match(line)
            if m:
                in_blk = True
                cur_name = m.group(1)
                buf = [line]
                depth = line.count("{") - line.count("}")
                if depth <= 0:
                    results.append((cur_name, "".join(buf)))
                    in_blk = False
        else:
            buf.append(line)
            depth += line.count("{") - line.count("}")
            if depth <= 0:
                results.append((cur_name, "".join(buf)))
                in_blk = False
    return results


def build_filtered_lib(
    src_lib: Path,
    dst_lib: Path,
    extra_libs: list[Path] | None = None,
    ban_weak_bufs: bool = True,
    sc_lib: str | ScLibProfile | None = None,
) -> Path:
    """Filter DRC-excluded, *_0, scan/latch/delay/fill/tristate cells (and optionally buf_1/inv_1),
    and merge custom cell blocks from --extra-lib-ss so Yosys dfflibmap & abc see them."""
    prof = get_sc_profile(sc_lib)
    dst_lib.parent.mkdir(parents=True, exist_ok=True)
    drc_excl = load_drc_exclude(prof)
    extra_ban = set(prof.weak_bufs) if ban_weak_bufs else set()
    lines = src_lib.read_text().splitlines(keepends=True)
    cell_re = re.compile(r'^\s*cell\s*\(\s*"([^"]+)"\s*\)\s*\{')

    out: list[str] = []
    skipping = False
    depth = 0
    for line in lines:
        if not skipping:
            m = cell_re.match(line)
            if m:
                cn = m.group(1)
                if (
                    cn in drc_excl
                    or cn in extra_ban
                    or cn.endswith("_0")
                    or any(t in cn for t in BAD_CELL_TOKENS)
                ):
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

    merged_text = "".join(out)

    # Merge custom standard-cell Liberty blocks (templates + cells) before final `}`
    if extra_libs:
        existing_templates = {
            name for name, _ in extract_liberty_blocks(merged_text, "lu_table_template")
        }
        existing_ptemplates = {
            name for name, _ in extract_liberty_blocks(merged_text, "power_lut_template")
        }
        inject_templates: list[str] = []
        inject_cells: list[str] = []
        for elib in extra_libs:
            etxt = elib.read_text()
            for tname, tblk in extract_liberty_blocks(etxt, "lu_table_template"):
                if tname not in existing_templates:
                    existing_templates.add(tname)
                    inject_templates.append(tblk)
            for tname, tblk in extract_liberty_blocks(etxt, "power_lut_template"):
                if tname not in existing_ptemplates:
                    existing_ptemplates.add(tname)
                    inject_templates.append(tblk)
            for cname, cblk in extract_liberty_blocks(etxt, "cell"):
                if cname not in drc_excl:
                    inject_cells.append(cblk)

        if inject_templates:
            m_first_cell = re.search(r'^\s*cell\s*\(', merged_text, re.M)
            if m_first_cell:
                pos = m_first_cell.start()
                merged_text = (
                    merged_text[:pos]
                    + "\n  /* --- Merged custom lu_table_templates --- */\n"
                    + "\n".join(inject_templates)
                    + "\n"
                    + merged_text[pos:]
                )
        if inject_cells:
            last_brace = merged_text.rfind("}")
            if last_brace != -1:
                merged_text = (
                    merged_text[:last_brace]
                    + "\n  /* --- Merged custom standard cells --- */\n"
                    + "\n".join(inject_cells)
                    + "\n"
                    + merged_text[last_brace:]
                )

    dst_lib.write_text(merged_text)
    return dst_lib


def openroad_dont_use_tcl(sc_lib: str | ScLibProfile | None = None) -> str:
    prof = get_sc_profile(sc_lib)
    pfx = prof.prefix
    drc_excl = sorted(load_drc_exclude(prof))
    raw_patterns = [
        "*_0",
        f"{pfx}dly*",
        f"{pfx}clkdlybuf*",
        f"{pfx}buf_1",
        f"{pfx}inv_1",
        f"{pfx}einv*",
        f"{pfx}clkinvlp*",
        f"{pfx}lpflow_*",
        f"{pfx}sdf*",
        f"{pfx}sedf*",
        f"{pfx}sdlclkp*",
        f"{pfx}probe*",
        f"{pfx}ebuf*",
        f"{pfx}clkbuf_1",
        f"{pfx}clkbuf_2",
        f"{pfx}clkinv_1",
        f"{pfx}clkinv_2",
    ] + drc_excl
    patterns = list(dict.fromkeys(raw_patterns))
    lines = ["set dont_use_list {"] + [f"  {p}" for p in patterns] + [
        "}",
        "foreach pat $dont_use_list {",
        "  catch { set_dont_use $pat }",
        "}",
    ]
    return "\n".join(lines)


# =============================================================================
# Part 1: RTLIL Splitting, Clean Renaming, Dead-Output Pruning, Parallel Synth
# =============================================================================

def split_rtlil_modules(text: str) -> dict[str, str]:
    """Split Yosys RTLIL file into raw_module_name -> full module block (including leading attributes)."""
    mods: dict[str, str] = {}
    cur_lines: list[str] = []
    cur_name: str | None = None
    for line in text.splitlines(keepends=True):
        if cur_name is None and (line.startswith("autoidx ") or line.startswith("# ")):
            continue
        if cur_name is None:
            m = re.match(r"^module\s+(\S+)", line)
            if m:
                cur_name = m.group(1)
            cur_lines.append(line)
        else:
            cur_lines.append(line)
            if line in ("end\n", "end\r\n", "end"):
                mods[cur_name] = "".join(cur_lines)
                cur_lines = []
                cur_name = None
    return mods


def extract_base_module_name(raw_name: str) -> str:
    """Return human-readable base RTL module name (e.g. 'core_iq' for $paramod...\\core_iq)."""
    if raw_name.startswith("\\"):
        return raw_name[1:]
    m = re.search(r"\\([A-Za-z_][A-Za-z0-9_]*)", raw_name)
    return m.group(1) if m else "mod"


def build_clean_name_map(raw_names: list[str]) -> tuple[dict[str, str], dict[str, str]]:
    """Map raw Yosys RTLIL module IDs -> clean alphanumeric RTLIL names (`\\<name>`) and base names."""
    rename_map: dict[str, str] = {}
    clean_to_base: dict[str, str] = {}
    used: set[str] = set()

    for raw in sorted(raw_names):
        if raw.startswith("\\"):
            clean = raw[1:]
            rename_map[raw] = f"\\{clean}"
            clean_to_base[clean] = clean
            used.add(clean)

    for raw in sorted(raw_names):
        if raw in rename_map:
            continue
        base = extract_base_module_name(raw)
        h = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:6]
        cand = f"{base}__p_{h}"
        while cand in used:
            h = hashlib.sha256((raw + cand).encode("utf-8")).hexdigest()[:6]
            cand = f"{base}__p_{h}"
        used.add(cand)
        rename_map[raw] = f"\\{cand}"
        clean_to_base[cand] = base

    return rename_map, clean_to_base


def apply_rtlil_renames(mods: dict[str, str], rename_map: dict[str, str]) -> dict[str, str]:
    """Rewrite module headers and cell type references using clean alphanumeric names."""
    renamed: dict[str, str] = {}
    for raw_name, body in mods.items():
        new_lines: list[str] = []
        for line in body.splitlines(keepends=True):
            if line.startswith("module "):
                m = re.match(r"^(module\s+)(\S+)(.*)$", line, re.S)
                if m and m.group(2) in rename_map:
                    line = m.group(1) + rename_map[m.group(2)] + m.group(3)
            elif line.lstrip().startswith("cell "):
                m = re.match(r"^(\s*cell\s+)(\S+)(\s+.*)$", line, re.S)
                if m and m.group(2) in rename_map:
                    line = m.group(1) + rename_map[m.group(2)] + m.group(3)
            new_lines.append(line)
        new_key = rename_map[raw_name]
        renamed[new_key] = "".join(new_lines)
    return renamed


def parse_rtlil_ports(body: str) -> list[tuple[str, str, int, str]]:
    """Return list of (port_wire, direction, width, full_wire_line) in declaration order."""
    ports: list[tuple[str, str, int, str]] = []
    for line in body.splitlines():
        m = re.match(
            r"^\s+wire\s+(?:width\s+(\d+)\s+)?(?:upto\s+)?(?:signed\s+)?(?:offset\s+\d+\s+)?"
            r"(input|output|inout)\s+\d+\s+(\S+)",
            line,
        )
        if m:
            w = int(m.group(1)) if m.group(1) else 1
            ports.append((m.group(3), m.group(2), w, line))
    return ports


def is_blackbox_module(mod_name: str, body: str) -> bool:
    clean = mod_name.lstrip("\\")
    if clean.startswith("sky130_sram_") or clean.startswith("sky130_fd_sc_"):
        return True
    if "attribute \\blackbox 1" in body[:400]:
        return True
    # Pure empty declaration with 0 cells, 0 processes, 0 connects (imported from liberty)
    has_logic = any(
        line.lstrip().startswith(("cell ", "process ", "connect "))
        for line in body.splitlines()
    )
    return not has_logic


def parse_child_insts(body: str, known_mods: set[str]) -> list[tuple[str, dict[str, str]]]:
    insts: list[tuple[str, dict[str, str]]] = []
    cur_type: str | None = None
    cur_conns: dict[str, str] = {}
    for line in body.splitlines():
        m = re.match(r"^\s+cell\s+(\S+)\s+(\S+)", line)
        if m:
            cur_type = m.group(1) if m.group(1) in known_mods else None
            cur_conns = {}
        elif cur_type is not None:
            mc = re.match(r"^\s+connect\s+(\S+)\s+(.+)$", line)
            if mc:
                cur_conns[mc.group(1)] = mc.group(2).strip()
            elif line.strip() == "end":
                insts.append((cur_type, cur_conns))
                cur_type = None
    return insts


_RTLIL_CONST_RE = re.compile(r"^(\d+)'([01xzXZ-]+)$")
_RTLIL_SLICE_RE = re.compile(r"^\[(\d+)(?::(\d+))?\]$")
_RTLIL_BITWISE_1IN = {"$not", "$pos"}
_RTLIL_BITWISE_2IN = {"$and", "$or", "$xor", "$xnor"}
_RTLIL_DFF_CELLS = {
    "$dff", "$adff", "$sdff", "$dffe", "$adffe", "$sdffe", "$sdffce", "$dffsr", "$aldff", "$aldffe",
}
_RTLIL_PRIM_OUT_PORTS = {"\\Y", "\\Q", "\\DATA", "\\RD_DATA"}


def _tokenize_rtlil_sigspecs(s: str) -> list[str]:
    """Split an RTLIL statement argument string into top-level sigspec strings."""
    toks = s.split()
    out: list[str] = []
    i = 0
    n = len(toks)
    while i < n:
        t = toks[i]
        if t == "{":
            depth = 1
            j = i + 1
            while j < n and depth > 0:
                if toks[j] == "{":
                    depth += 1
                elif toks[j] == "}":
                    depth -= 1
                j += 1
            out.append(" ".join(toks[i:j]))
            i = j
        else:
            if i + 1 < n and _RTLIL_SLICE_RE.match(toks[i + 1]):
                out.append(f"{t} {toks[i + 1]}")
                i += 2
            else:
                out.append(t)
                i += 1
    return out


def _parse_rtlil_sigspec(
    sig: str,
    wire_info: dict[str, tuple[int, int, bool]],
) -> list[tuple[str | None, int, int, bool]]:
    """Parse RTLIL sigspec into LSB-first chunks (wire_or_None, canon_lo, width, force_all)."""
    sig = sig.strip()
    if not sig:
        return []
    if sig.startswith("{") and sig.endswith("}"):
        parts = _tokenize_rtlil_sigspecs(sig[1:-1].strip())
        chunks_lsb: list[tuple[str | None, int, int, bool]] = []
        for p in reversed(parts):
            chunks_lsb.extend(_parse_rtlil_sigspec(p, wire_info))
        return chunks_lsb

    toks = sig.split()
    head = toks[0]
    mc = _RTLIL_CONST_RE.match(head)
    if mc:
        return [(None, 0, int(mc.group(1)), False)]

    w, off, upto = wire_info.get(head, (1, 0, False))
    if len(toks) == 2:
        ms = _RTLIL_SLICE_RE.match(toks[1])
        if ms:
            hi = int(ms.group(1))
            lo = int(ms.group(2)) if ms.group(2) is not None else hi
            if upto or lo > hi:
                return [(head, 0, abs(hi - lo) + 1, True)]
            clo = lo - off
            cw = hi - lo + 1
            if clo < 0 or clo + cw > w:
                return [(head, 0, cw, True)]
            return [(head, clo, cw, False)]
    return [(head, 0, w, upto)]


def _sig_width(chunks: list[tuple[str | None, int, int, bool]]) -> int:
    return sum(c[2] for c in chunks)


def _sig_get_mask(chunks: list[tuple[str | None, int, int, bool]], live_w: dict[str, int]) -> int:
    mask = 0
    pos = 0
    for wn, clo, cw, force_all in chunks:
        if wn is not None:
            lm = live_w.get(wn, 0)
            if lm:
                if force_all:
                    mask |= ((1 << cw) - 1) << pos
                else:
                    sub = (lm >> clo) & ((1 << cw) - 1)
                    if sub:
                        mask |= sub << pos
        pos += cw
    return mask


def _sig_mark_masked(
    chunks: list[tuple[str | None, int, int, bool]],
    mask: int,
    live_w: dict[str, int],
    wire_info: dict[str, tuple[int, int, bool]],
) -> bool:
    if mask == 0:
        return False
    changed = False
    pos = 0
    for wn, clo, cw, force_all in chunks:
        sub = (mask >> pos) & ((1 << cw) - 1)
        if sub and wn is not None:
            old = live_w.get(wn, 0)
            if force_all:
                w = wire_info.get(wn, (1, 0, False))[0]
                add = (1 << w) - 1
            else:
                add = sub << clo
            new = old | add
            if new != old:
                live_w[wn] = new
                changed = True
        pos += cw
    return changed


def _sig_mark_all(
    chunks: list[tuple[str | None, int, int, bool]],
    live_w: dict[str, int],
    wire_info: dict[str, tuple[int, int, bool]],
) -> bool:
    w = _sig_width(chunks)
    return _sig_mark_masked(chunks, (1 << w) - 1, live_w, wire_info) if w > 0 else False


def _parse_module_liveness_ir(
    body: str,
    known_mods: set[str],
    blackboxes: set[str],
) -> dict[str, Any]:
    """Parse one RTLIL module into compact IR for exact conservative backward bit-liveness."""
    wire_info: dict[str, tuple[int, int, bool]] = {}
    ports: dict[str, tuple[str, int, int, bool]] = {}
    mems: dict[str, int] = {}

    connects: list[tuple[list, list]] = []
    assigns: list[tuple[list, list, list[list]]] = []
    memwrs: list[tuple[str, list, list, list, list[list]]] = []
    prim_cells: list[tuple[str, dict[str, str], dict[str, list]]] = []
    child_cells: list[tuple[str, dict[str, list]]] = []
    bb_cells: list[tuple[str, dict[str, list]]] = []

    for line in body.splitlines():
        s = line.strip()
        if s.startswith("wire "):
            m = re.match(
                r"^wire\s+(?:width\s+(\d+)\s+)?(upto\s+)?(?:signed\s+)?(?:offset\s+(\d+)\s+)?"
                r"(?:(input|output|inout)\s+\d+\s+)?(\S+)$",
                s,
            )
            if m:
                w = int(m.group(1)) if m.group(1) else 1
                upto = bool(m.group(2))
                off = int(m.group(3)) if m.group(3) else 0
                pdir = m.group(4)
                wn = m.group(5)
                wire_info[wn] = (w, off, upto)
                if pdir:
                    ports[wn] = (pdir, w, off, upto)
        elif s.startswith("memory "):
            mm = re.match(r"^memory\s+(?:width\s+(\d+)\s+)?(?:size\s+\d+\s+)?(?:offset\s+\d+\s+)?(\S+)$", s)
            if mm:
                mems[mm.group(2)] = int(mm.group(1)) if mm.group(1) else 1

    in_cell: tuple[str, dict[str, str], dict[str, list]] | None = None
    in_proc = False
    switch_stack: list[list] = []
    case_conds: list[list] = []
    sync_conds: list[list] = []

    for line in body.splitlines():
        s = line.strip()
        if not s or s.startswith(("attribute ", "wire ", "memory ", "module ")):
            continue
        if in_cell is not None:
            ctype, cparams, cconns = in_cell
            if s == "end":
                if ctype in blackboxes:
                    bb_cells.append((ctype, cconns))
                elif ctype in known_mods:
                    child_cells.append((ctype, cconns))
                else:
                    prim_cells.append((ctype, cparams, cconns))
                in_cell = None
            elif s.startswith("parameter "):
                ps = s.split(None, 2)
                if len(ps) == 3:
                    cparams[ps[1]] = ps[2].strip()
            elif s.startswith("connect "):
                ps = s.split(None, 2)
                if len(ps) == 3:
                    cconns[ps[1]] = _parse_rtlil_sigspec(ps[2], wire_info)
            continue

        if in_proc:
            if s == "end":
                if switch_stack:
                    switch_stack.pop()
                    if case_conds:
                        case_conds.pop()
                else:
                    in_proc = False
                    sync_conds = []
            elif s.startswith("switch "):
                switch_stack.append(_parse_rtlil_sigspec(s[7:].strip(), wire_info))
                case_conds.append([])
            elif s.startswith("case "):
                rhs = s[5:].strip()
                extra = []
                if rhs:
                    for part in rhs.split(","):
                        p = part.strip()
                        if p and not _RTLIL_CONST_RE.match(p):
                            extra.append(_parse_rtlil_sigspec(p, wire_info))
                if case_conds:
                    case_conds[-1] = extra
            elif s.startswith("sync "):
                toks = s.split()
                sync_conds = []
                if len(toks) >= 3 and toks[1] in ("posedge", "negedge", "edge", "high", "low"):
                    sync_conds.append(_parse_rtlil_sigspec(" ".join(toks[2:]), wire_info))
            elif s.startswith(("assign ", "update ")):
                args = _tokenize_rtlil_sigspecs(s.split(None, 1)[1])
                if len(args) >= 2:
                    lhs_c = _parse_rtlil_sigspec(args[0], wire_info)
                    rhs_c = _parse_rtlil_sigspec(args[1], wire_info)
                    conds = list(switch_stack) + [c for lst in case_conds for c in lst] + list(sync_conds)
                    assigns.append((lhs_c, rhs_c, conds))
            elif s.startswith("memwr "):
                rest = s[6:].strip()
                memid, rest2 = rest.split(None, 1)
                args = _tokenize_rtlil_sigspecs(rest2)
                if len(args) >= 3:
                    addr_c = _parse_rtlil_sigspec(args[0], wire_info)
                    data_c = _parse_rtlil_sigspec(args[1], wire_info)
                    en_c = _parse_rtlil_sigspec(args[2], wire_info)
                    conds = list(switch_stack) + [c for lst in case_conds for c in lst] + list(sync_conds)
                    memwrs.append((memid, addr_c, data_c, en_c, conds))
            continue

        if s.startswith("cell "):
            parts = s.split()
            in_cell = (parts[1], {}, {})
        elif s.startswith("process "):
            in_proc = True
            switch_stack = []
            case_conds = []
            sync_conds = []
        elif s.startswith("connect "):
            args = _tokenize_rtlil_sigspecs(s[8:].strip())
            if len(args) >= 2:
                connects.append((
                    _parse_rtlil_sigspec(args[0], wire_info),
                    _parse_rtlil_sigspec(args[1], wire_info),
                ))

    return {
        "wire_info": wire_info,
        "ports": ports,
        "mems": mems,
        "connects": connects,
        "assigns": assigns,
        "memwrs": memwrs,
        "prim_cells": prim_cells,
        "child_cells": child_cells,
        "bb_cells": bb_cells,
    }


def prune_dead_outputs(mods: dict[str, str], top_key: str) -> tuple[dict[str, str], dict[str, Any]]:
    """Provably sound, 100% port-preserving bit-level dead-output pruning across full hierarchy.

    Computes the exact transitive union of output bits read across ALL instances of each
    elaborated module via conservative backward fixed-point propagation (rooted at top-level
    outputs/inouts and blackbox/SRAM inputs). Any output bit NEVER read by any parent instance
    is cleanly disconnected from internal logic and zero-tied (`1'0`) at the child module boundary
    while keeping all module port declarations & widths 100% intact for Verilog compatibility.
    Yosys `opt_clean -purge` then automatically strips all dead upstream muxes and dead FFs.
    """
    known = set(mods.keys())
    blackboxes = {m for m, b in mods.items() if is_blackbox_module(m, b)}
    rtl_mods = [m for m in known if m not in blackboxes]

    # Single-module target fast path: top_key outputs are all roots, nothing to prune
    if len(rtl_mods) <= 1:
        return dict(mods), {
            "whole_dead_ports": 0,
            "partial_dead_ports": 0,
            "total_dead_bits": 0,
            "per_module": {},
        }

    irs = {m: _parse_module_liveness_ir(mods[m], known, blackboxes) for m in rtl_mods}
    bb_ports = {m: {p: (d, w) for p, d, w, _ in parse_rtlil_ports(mods[m])} for m in blackboxes}

    live_w: dict[str, dict[str, int]] = {m: {} for m in irs}
    live_mem: dict[str, dict[str, int]] = {m: {} for m in irs}
    ext_live_out: dict[str, dict[str, int]] = {m: {} for m in irs}

    # Seed roots: top-level output/inout ports
    for p, (d, w, _, _) in irs[top_key]["ports"].items():
        if d in ("output", "inout"):
            full = (1 << w) - 1
            ext_live_out[top_key][p] = full
            live_w[top_key][p] = full

    # Seed roots: any inout port and all blackbox/SRAM input/inout pins
    for m, ir in irs.items():
        wi = ir["wire_info"]
        for p, (d, w, _, _) in ir["ports"].items():
            if d == "inout":
                full = (1 << w) - 1
                ext_live_out[m][p] = full
                live_w[m][p] = full
        for bb_type, cconns in ir["bb_cells"]:
            bp = bb_ports.get(bb_type, {})
            for pname, chunks in cconns.items():
                pdir = bp.get(pname, ("input", 1))[0]
                if pdir in ("input", "inout"):
                    _sig_mark_all(chunks, live_w[m], wi)

    parents_of: dict[str, set[str]] = {m: set() for m in irs}
    for m, ir in irs.items():
        for ctype, _ in ir["child_cells"]:
            parents_of[ctype].add(m)

    # Pre-reverse lists for rapid backward convergence
    rev_ir = {
        m: (
            list(reversed(ir["connects"])),
            list(reversed(ir["assigns"])),
            list(reversed(ir["memwrs"])),
            list(reversed(ir["prim_cells"])),
        )
        for m, ir in irs.items()
    }

    dirty: set[str] = set(irs.keys())
    outer_iters = 0
    while dirty:
        outer_iters += 1
        if outer_iters > 256:
            raise RuntimeError("Bit-level dead-output liveness pass failed to converge")
        batch = sorted(dirty)
        dirty = set()
        for m in batch:
            ir = irs[m]
            wi = ir["wire_info"]
            lw = live_w[m]
            lm = live_mem[m]
            rev_connects, rev_assigns, rev_memwrs, rev_prims = rev_ir[m]

            in_ports = [p for p, (d, _, _, _) in ir["ports"].items() if d == "input"]
            old_in = {p: lw.get(p, 0) for p in in_ports}

            for p, emask in ext_live_out[m].items():
                old = lw.get(p, 0)
                if (old | emask) != old:
                    lw[p] = old | emask

            while True:
                local_chg = False

                for lhs_c, rhs_c in rev_connects:
                    mk = _sig_get_mask(lhs_c, lw)
                    if mk and _sig_mark_masked(rhs_c, mk, lw, wi):
                        local_chg = True

                for lhs_c, rhs_c, conds in rev_assigns:
                    mk = _sig_get_mask(lhs_c, lw)
                    if mk:
                        if _sig_mark_masked(rhs_c, mk, lw, wi):
                            local_chg = True
                        for cc in conds:
                            if _sig_mark_all(cc, lw, wi):
                                local_chg = True

                for memid, addr_c, data_c, en_c, conds in rev_memwrs:
                    mmk = lm.get(memid, 0)
                    if mmk:
                        if _sig_mark_masked(data_c, mmk, lw, wi):
                            local_chg = True
                        if _sig_mark_masked(en_c, mmk, lw, wi):
                            local_chg = True
                        if _sig_mark_all(addr_c, lw, wi):
                            local_chg = True
                        for cc in conds:
                            if _sig_mark_all(cc, lw, wi):
                                local_chg = True

                for ctype, cparams, cconns in rev_prims:
                    if ctype in _RTLIL_BITWISE_1IN:
                        mk = _sig_get_mask(cconns.get("\\Y", []), lw)
                        if mk:
                            a_c = cconns.get("\\A", [])
                            if _sig_mark_masked(a_c, mk, lw, wi):
                                local_chg = True
                            aw = _sig_width(a_c)
                            if aw > 0 and (mk >> aw) and _sig_mark_masked(a_c, 1 << (aw - 1), lw, wi):
                                local_chg = True
                    elif ctype in _RTLIL_BITWISE_2IN:
                        mk = _sig_get_mask(cconns.get("\\Y", []), lw)
                        if mk:
                            for pn in ("\\A", "\\B"):
                                xc = cconns.get(pn, [])
                                if _sig_mark_masked(xc, mk, lw, wi):
                                    local_chg = True
                                xw = _sig_width(xc)
                                if xw > 0 and (mk >> xw) and _sig_mark_masked(xc, 1 << (xw - 1), lw, wi):
                                    local_chg = True
                    elif ctype == "$mux":
                        mk = _sig_get_mask(cconns.get("\\Y", []), lw)
                        if mk:
                            if _sig_mark_masked(cconns.get("\\A", []), mk, lw, wi):
                                local_chg = True
                            if _sig_mark_masked(cconns.get("\\B", []), mk, lw, wi):
                                local_chg = True
                            if _sig_mark_all(cconns.get("\\S", []), lw, wi):
                                local_chg = True
                    elif ctype == "$pmux":
                        y_c = cconns.get("\\Y", [])
                        mk = _sig_get_mask(y_c, lw)
                        if mk:
                            yw = _sig_width(y_c)
                            if _sig_mark_masked(cconns.get("\\A", []), mk, lw, wi):
                                local_chg = True
                            b_c = cconns.get("\\B", [])
                            bw = _sig_width(b_c)
                            if yw > 0 and bw > 0:
                                rep = 0
                                for k in range(0, bw, yw):
                                    rep |= mk << k
                                if _sig_mark_masked(b_c, rep, lw, wi):
                                    local_chg = True
                            if _sig_mark_all(cconns.get("\\S", []), lw, wi):
                                local_chg = True
                    elif ctype in _RTLIL_DFF_CELLS:
                        mk = _sig_get_mask(cconns.get("\\Q", []), lw)
                        if mk:
                            if _sig_mark_masked(cconns.get("\\D", []), mk, lw, wi):
                                local_chg = True
                            for pn, xc in cconns.items():
                                if pn not in ("\\Q", "\\D") and _sig_mark_all(xc, lw, wi):
                                    local_chg = True
                    elif ctype in ("$memrd", "$memrd_v2"):
                        mk = _sig_get_mask(cconns.get("\\DATA", []), lw)
                        if mk:
                            mid = cparams.get("\\MEMID", "").strip('"').replace("\\\\", "\\")
                            if mid:
                                old_m = lm.get(mid, 0)
                                if (old_m | mk) != old_m:
                                    lm[mid] = old_m | mk
                                    local_chg = True
                            for pn, xc in cconns.items():
                                if pn != "\\DATA" and _sig_mark_all(xc, lw, wi):
                                    local_chg = True
                    elif ctype in ("$memwr", "$memwr_v2"):
                        mid = cparams.get("\\MEMID", "").strip('"').replace("\\\\", "\\")
                        mmk = lm.get(mid, 0)
                        if mmk:
                            if _sig_mark_masked(cconns.get("\\DATA", []), mmk, lw, wi):
                                local_chg = True
                            if _sig_mark_masked(cconns.get("\\EN", []), mmk, lw, wi):
                                local_chg = True
                            for pn, xc in cconns.items():
                                if pn not in ("\\DATA", "\\EN") and _sig_mark_all(xc, lw, wi):
                                    local_chg = True
                    else:
                        any_live = False
                        for pn, xc in cconns.items():
                            if pn in _RTLIL_PRIM_OUT_PORTS and _sig_get_mask(xc, lw):
                                any_live = True
                                break
                        if any_live:
                            for pn, xc in cconns.items():
                                if pn not in _RTLIL_PRIM_OUT_PORTS and _sig_mark_all(xc, lw, wi):
                                    local_chg = True

                for ctype, cconns in ir["child_cells"]:
                    c_ports = irs[ctype]["ports"]
                    c_lw = live_w[ctype]
                    c_ext = ext_live_out[ctype]
                    for pname, (pdir, _, _, _) in c_ports.items():
                        chunks = cconns.get(pname)
                        if not chunks:
                            continue
                        if pdir == "output":
                            mk = _sig_get_mask(chunks, lw)
                            if mk:
                                old = c_ext.get(pname, 0)
                                if (old | mk) != old:
                                    c_ext[pname] = old | mk
                                    dirty.add(ctype)
                        elif pdir == "input":
                            in_mk = c_lw.get(pname, 0)
                            if in_mk and _sig_mark_masked(chunks, in_mk, lw, wi):
                                local_chg = True
                        elif pdir == "inout":
                            if _sig_mark_all(chunks, lw, wi):
                                local_chg = True

                if not local_chg:
                    break

            for p in in_ports:
                if lw.get(p, 0) != old_in[p]:
                    dirty.update(parents_of[m])
                    break

    # Collect dead output bitmasks per module (port-preserving for both whole & partial dead outputs)
    dead_map: dict[str, dict[str, tuple[int, int, int]]] = {}
    whole_ports = 0
    partial_ports = 0
    total_dead_bits = 0
    per_mod_summary: dict[str, dict[str, str]] = {}

    for m, ir in irs.items():
        if m == top_key:
            continue
        for pname, (pdir, w, off, upto) in ir["ports"].items():
            if pdir != "output" or upto:
                continue
            full = (1 << w) - 1
            lmask = ext_live_out[m].get(pname, 0) & full
            if lmask != full:
                dead_map.setdefault(m, {})[pname] = (lmask, w, off)
                dead_cnt = w - bin(lmask).count("1")
                total_dead_bits += dead_cnt
                if lmask == 0:
                    whole_ports += 1
                else:
                    partial_ports += 1
                per_mod_summary.setdefault(m.lstrip("\\"), {})[pname.lstrip("\\")] = f"{dead_cnt}/{w}b"

    # Rewrite modules cleanly: rename internal uses of pruned outputs -> \P$__dp_int,
    # keep output port declarations intact, and emit zero-tied slice connect before module `end`.
    out_mods: dict[str, str] = {}
    for mname, body in mods.items():
        if mname in blackboxes or mname not in dead_map:
            out_mods[mname] = body
            continue
        pd_here = dead_map[mname]
        rep_map = {p: f"{p}$__dp_int" for p in pd_here}

        def _rep_toks(text: str) -> str:
            return " ".join(rep_map.get(t, t) for t in text.split(" "))

        lines = body.splitlines(keepends=True)
        last_end_idx = max(i for i, l in enumerate(lines) if l.strip() == "end")
        new_lines: list[str] = []
        in_cell = False

        for idx, line in enumerate(lines):
            if idx == last_end_idx:
                for pname, (lmask, w, off) in sorted(pd_here.items()):
                    int_name = rep_map[pname]
                    chunks: list[str] = []
                    b = w - 1
                    while b >= 0:
                        is_live = bool((lmask >> b) & 1)
                        hi = b
                        while b >= 0 and bool((lmask >> b) & 1) == is_live:
                            b -= 1
                        lo = b + 1
                        run_w = hi - lo + 1
                        if is_live:
                            if run_w == 1:
                                chunks.append(f"{int_name} [{lo + off}]")
                            else:
                                chunks.append(f"{int_name} [{hi + off}:{lo + off}]")
                        else:
                            chunks.append(f"{run_w}'{'0' * run_w}")
                    if len(chunks) == 1:
                        new_lines.append(f"  connect {pname} {chunks[0]}\n")
                    else:
                        new_lines.append(f"  connect {pname} {{ {' '.join(chunks)} }}\n")
                new_lines.append(line)
                continue

            mw = re.match(
                r"^(\s+wire\s+(?:width\s+\d+\s+)?(?:upto\s+)?(?:signed\s+)?(?:offset\s+\d+\s+)?)"
                r"(input|output|inout)\s+\d+\s+(\S+)(\r?\n?)$",
                line,
            )
            if mw:
                prefix, _pdir, pname, eol = mw.groups()
                new_lines.append(line)
                if pname in pd_here:
                    new_lines.append(f"{prefix}{rep_map[pname]}{eol}")
                continue

            s = line.strip()
            if s.startswith(("wire ", "attribute ", "parameter ", "module ", "memory ")):
                new_lines.append(line)
                continue

            if s.startswith("cell "):
                in_cell = True
                new_lines.append(line)
                continue

            if in_cell:
                if s == "end":
                    in_cell = False
                    new_lines.append(line)
                    continue
                mconn = re.match(r"^(\s+connect\s+\S+\s+)(.*?)(\r?\n?)$", line)
                if mconn:
                    new_lines.append(mconn.group(1) + _rep_toks(mconn.group(2)) + mconn.group(3))
                    continue
                new_lines.append(line)
                continue

            m_eol = re.match(r"^(.*?)(\r?\n?)$", line)
            body_part, eol = m_eol.groups() if m_eol else (line, "")
            if s.startswith("memwr "):
                m_mw = re.match(r"^(\s+memwr\s+\S+\s+)(.*)$", body_part)
                if m_mw:
                    new_lines.append(m_mw.group(1) + _rep_toks(m_mw.group(2)) + eol)
                    continue
            new_lines.append(_rep_toks(body_part) + eol)

        out_mods[mname] = "".join(new_lines)

    summary: dict[str, Any] = {
        "whole_dead_ports": whole_ports,
        "partial_dead_ports": partial_ports,
        "total_dead_bits": total_dead_bits,
        "liveness_waves": outer_iters,
        "per_module": dict(sorted(per_mod_summary.items())),
    }
    return out_mods, summary


def strip_src_attributes(rtlil_text: str) -> str:
    """Remove `attribute \\src ...` lines so unrelated line-number shifts never bust SHA-256 cache."""
    return "".join(
        line
        for line in rtlil_text.splitlines(keepends=True)
        if not line.lstrip().startswith("attribute \\src ")
    )


def make_blackbox_stub(mod_name: str, body: str) -> str:
    """Create a minimal RTLIL blackbox stub declaring exact port widths and directions."""
    lines = [
        "attribute \\blackbox 1\n",
        f"module {mod_name}\n",
    ]
    for idx, (pname, pdir, width, _) in enumerate(parse_rtlil_ports(body), 1):
        wspec = f"width {width} " if width > 1 else ""
        lines.append(f"  wire {wspec}{pdir} {idx} {pname}\n")
    lines.append("end\n")
    return "".join(lines)


def has_synthesizable_logic(body: str, known_mods: set[str]) -> bool:
    """Return True if module contains behavioral processes or Yosys internal `$...` cells."""
    for line in body.splitlines():
        s = line.strip()
        if s.startswith("process "):
            return True
        if s.startswith("cell "):
            ctype = s.split()[1]
            if ctype not in known_mods:
                return True
    return False


def topo_sort_modules(rtl_mods: list[str], deps: dict[str, set[str]]) -> list[str]:
    """Return bottom-up topological order (leaves first, top module last)."""
    visited: set[str] = set()
    order: list[str] = []

    def dfs(m: str) -> None:
        if m in visited:
            return
        visited.add(m)
        for c in sorted(deps.get(m, set())):
            if c in deps:
                dfs(c)
        order.append(m)

    for m in sorted(rtl_mods):
        dfs(m)
    return order


def compute_instance_multiplicities(
    top_key: str,
    mods: dict[str, str],
    known_all: set[str],
) -> dict[str, int]:
    """Compute exact elaborated instance count of every module (including blackboxes) top-down."""
    inst_edges: dict[str, list[str]] = {}
    for m, b in mods.items():
        inst_edges[m] = [ct for ct, _ in parse_child_insts(b, known_all)]

    mult: dict[str, int] = {top_key: 1}

    def dfs(cur: str, count: int) -> None:
        for ch in inst_edges.get(cur, []):
            mult[ch] = mult.get(ch, 0) + count
            dfs(ch, count)

    dfs(top_key, 1)
    return mult


def audit_module_verilog(
    v_path: Path,
    sc_lib: str | ScLibProfile | None = None,
) -> dict[str, Any]:
    """Audit one synthesized module's gate-level Verilog for cell counts and DRC-excluded cells."""
    prof = get_sc_profile(sc_lib)
    pfx = prof.prefix
    drc_excl = load_drc_exclude(prof)
    text = v_path.read_text()
    inst_cells = re.findall(r"\b((?:sky130_fd_sc_(?:hd|hs)__|sky130_ck_)[A-Za-z0-9_]+)\s+", text)
    sram2k = len(re.findall(r"\bsky130_sram_2kbyte_1rw1r_32x512_8\s+", text))
    sram1k = len(re.findall(r"\bsky130_sram_1kbyte_1rw1r_32x256_8\s+", text))

    drc_violations: dict[str, int] = {}
    zero_drive: dict[str, int] = {}
    custom_cells: dict[str, int] = {}
    buf1_cnt = 0
    buf_tot = 0
    dfxtp_cnt = 0
    dfrtp_cnt = 0
    for c in inst_cells:
        if c in drc_excl:
            drc_violations[c] = drc_violations.get(c, 0) + 1
        if c.endswith("_0"):
            zero_drive[c] = zero_drive.get(c, 0) + 1
        if c == f"{pfx}buf_1":
            buf1_cnt += 1
        if c.startswith(f"{pfx}buf_") or c.startswith(f"{pfx}bufbuf_"):
            buf_tot += 1
        if c.startswith(f"{pfx}dfxtp_") or c.startswith("sky130_ck_dfxtp_"):
            dfxtp_cnt += 1
        if c.startswith(f"{pfx}dfrtp_"):
            dfrtp_cnt += 1
        if c.startswith("sky130_ck_"):
            custom_cells[c] = custom_cells.get(c, 0) + 1

    return {
        "stdcell_instances": len(inst_cells),
        "sram_2kb_macros": sram2k,
        "sram_1kb_macros": sram1k,
        "dfxtp_ff_count": dfxtp_cnt,
        "dfrtp_ff_count": dfrtp_cnt,
        "buf_1_count": buf1_cnt,
        "buf_total_count": buf_tot,
        "custom_cells": custom_cells,
        "drc_excluded_cells": drc_violations,
        "zero_drive_cells": zero_drive,
    }


def aggregate_hierarchical_audit(
    mod_results: dict[str, dict[str, Any]],
    mult_by_clean: dict[str, int],
    sc_lib: str | ScLibProfile | None = None,
) -> dict[str, Any]:
    """Compute exact elaborated chip totals by weighting each unique module by its hierarchy multiplicity."""
    prof = get_sc_profile(sc_lib)
    tot_std = 0
    tot_area = 0.0
    tot_2k = 0
    tot_1k = 0
    tot_dfxtp = 0
    tot_dfrtp = 0
    tot_buf1 = 0
    tot_buf = 0
    drc_viols: dict[str, int] = {}
    zero_drv: dict[str, int] = {}
    custom_tot: dict[str, int] = {}

    for cname, r in mod_results.items():
        m = mult_by_clean.get(cname, 1)
        a = audit_module_verilog(Path(r["verilog"]), sc_lib=prof)
        tot_std += m * a["stdcell_instances"]
        tot_area += m * float(r["stdcell_area_um2"])
        tot_2k += m * a["sram_2kb_macros"]
        tot_1k += m * a["sram_1kb_macros"]
        tot_dfxtp += m * a["dfxtp_ff_count"]
        tot_dfrtp += m * a["dfrtp_ff_count"]
        tot_buf1 += m * a["buf_1_count"]
        tot_buf += m * a["buf_total_count"]
        for k, v in a["custom_cells"].items():
            custom_tot[k] = custom_tot.get(k, 0) + m * v
        for k, v in a["drc_excluded_cells"].items():
            drc_viols[k] = drc_viols.get(k, 0) + m * v
        for k, v in a["zero_drive_cells"].items():
            zero_drv[k] = zero_drv.get(k, 0) + m * v

    return {
        "stdcell_instances": tot_std,
        "stdcell_area_um2": round(tot_area, 2),
        "sram_2kb_macros": tot_2k,
        "sram_1kb_macros": tot_1k,
        "sram_macro_area_um2": round(tot_2k * 683.10 * 416.54 + tot_1k * 479.78 * 397.50, 2),
        "dfxtp_ff_count": tot_dfxtp,
        "dfrtp_ff_count": tot_dfrtp,
        "buf_1_count": tot_buf1,
        "buf_total_count": tot_buf,
        "custom_cell_count": sum(custom_tot.values()),
        "custom_cells": dict(sorted(custom_tot.items())),
        "drc_excluded_cell_count": sum(drc_viols.values()),
        "drc_excluded_cells": drc_viols,
        "zero_drive_cell_count": sum(zero_drv.values()),
    }


def build_fastdff_lib(
    merged_lib: Path,
    dst_lib: Path,
    sc_lib: str | ScLibProfile | None = None,
) -> Path:
    """Create a dfflibmap Liberty that drops `<prefix>dfxtp_*` so unreset FFs map
    to custom DFFs while async-reset FFs still map cleanly to `<prefix>dfrtp_*`."""
    prof = get_sc_profile(sc_lib)
    dfxtp_pfx = f"{prof.prefix}dfxtp_"
    cell_re = re.compile(r'^\s*cell\s*\(\s*"([^"]+)"\s*\)\s*\{')
    out: list[str] = []
    skipping = False
    depth = 0
    for line in merged_lib.read_text().splitlines(keepends=True):
        if not skipping:
            m = cell_re.match(line)
            if m and m.group(1).startswith(dfxtp_pfx):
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


def synthesize_single_module(
    mod_key: str,
    clean_name: str,
    base_name: str,
    canonical_rtlil: str,
    child_stub_rtlil: str,
    is_logic: bool,
    abc_ps: int,
    abc_load_ff: float,
    cache_key: str,
    cache_dir: Path,
    mod_work: Path,
    synth_lib: Path,
    extra_lib_ss: list[Path],
    extra_maps: list[Path],
    period_ns: float,
    abc_script: str,
    force_miss: bool,
    use_extra_dff: bool = False,
    fastdff_lib: Path | None = None,
    sc_lib: str | ScLibProfile | None = None,
) -> dict[str, Any]:
    """Synthesize one module with Yosys + ABC, or return immediately on SHA-256 cache hit."""
    prof = get_sc_profile(sc_lib)
    sha12 = cache_key[:12]
    cache_v = cache_dir / f"{clean_name}_{sha12}.v"
    cache_meta = cache_dir / f"{clean_name}_{sha12}.meta.json"

    if not force_miss and cache_v.is_file() and cache_meta.is_file():
        meta = json.loads(cache_meta.read_text())
        return {
            "module": clean_name,
            "base_module": base_name,
            "sha12": sha12,
            "cache_hit": True,
            "wall_s": 0.0,
            "verilog": str(cache_v),
            "cells": meta.get("cells", 0),
            "stdcell_area_um2": meta.get("stdcell_area_um2", 0.0),
        }

    mod_work.mkdir(parents=True, exist_ok=True)
    in_il = mod_work / f"{clean_name}.il"
    in_il.write_text("autoidx 1\n" + child_stub_rtlil + canonical_rtlil)

    abc_constr = mod_work / "abc.constr"
    abc_constr.write_text(f"set_driving_cell {prof.drv_cell}\nset_load {abc_load_ff:.1f}\n")

    tmp_v = mod_work / f"{clean_name}_synth.v"
    ys_file = mod_work / f"{clean_name}_synth.ys"

    cmds = [
        f"read_liberty -lib {synth_lib}",
        f"read_liberty -lib {SRAM2K_LIB}",
        f"read_liberty -lib {SRAM1K_LIB}",
    ]
    for elib in extra_lib_ss:
        cmds.append(f"read_liberty -lib {elib}")
    cmds += [
        f"read_rtlil {in_il}",
        f"hierarchy -check -top {clean_name}",
    ]

    if is_logic:
        cmds += [
            "proc; opt_expr; opt_clean",
            "fsm; wreduce; peepopt; opt_clean",
            "booth",
            "alumacc",
            "memory -nomap -nordff",
            "memory_map; opt -fast",
            "muxpack",
        ]
        if extra_maps:
            for emap in extra_maps:
                cmds.append(f"techmap -map {emap}")
            cmds += [
                "techmap; opt -fast",
                "extract_fa -fa",
                "muxcover -mux4",
            ]
            for emap in extra_maps:
                cmds.append(f"techmap -map {emap}")
            cmds.append("opt -fast")
        else:
            cmds += [
                "techmap",
                "opt -fast",
            ]
        dff_lib_use = fastdff_lib if (use_extra_dff and fastdff_lib is not None) else synth_lib
        cmds += [
            f"dfflibmap -liberty {dff_lib_use}",
            "opt_clean -purge",
            f"abc -D {abc_ps} -liberty {synth_lib} -constr {abc_constr} -script {abc_script}",
            "splitnets",
            "opt_clean -purge",
            f"hilomap -hicell {prof.conb_cell} HI -locell {prof.conb_cell} LO",
            f"insbuf -buf {prof.insbuf_cell} A X",
            f"rename -hide w:* t:{prof.prefix}* t:sky130_ck_*",
            "opt_clean -purge",
        ]
    else:
        cmds += [
            "opt_clean -purge",
            f"hilomap -hicell {prof.conb_cell} HI -locell {prof.conb_cell} LO",
            f"insbuf -buf {prof.insbuf_cell} A X",
            "opt_clean -purge",
        ]

    cmds += [
        f"select {clean_name}",
        f"stat -liberty {synth_lib}",
        f"write_verilog -noattr -noexpr -nohex -nodec -selected {tmp_v}",
    ]
    ys_file.write_text("\n".join(cmds) + "\n")

    proc, dt = run_cmd(
        [str(YOSYS), "-s", str(ys_file)],
        mod_work,
        mod_work / f"{clean_name}_yosys.log",
        timeout=1200,
        quiet=True,
    )
    log = proc.stdout
    cells_m = re.findall(r"Number of cells:\s+(\d+)", log)
    area_m = re.findall(r"Chip area for module[^\n]*:\s+([0-9.]+)", log)
    cell_cnt = int(cells_m[-1]) if cells_m else 0
    area_val = round(float(area_m[-1]), 2) if area_m else 0.0

    # Atomic cache commit
    cache_dir.mkdir(parents=True, exist_ok=True)
    tmp_cache_v = cache_dir / f".{clean_name}_{sha12}.{os.getpid()}.v.tmp"
    shutil.copyfile(tmp_v, tmp_cache_v)
    os.replace(tmp_cache_v, cache_v)

    meta = {
        "module": clean_name,
        "base_module": base_name,
        "sc_lib": prof.name,
        "sha256": cache_key,
        "cells": cell_cnt,
        "stdcell_area_um2": area_val,
        "wall_s": round(dt, 2),
        "period_ns": period_ns,
    }
    tmp_meta = cache_dir / f".{clean_name}_{sha12}.{os.getpid()}.meta.tmp"
    tmp_meta.write_text(json.dumps(meta, indent=2) + "\n")
    os.replace(tmp_meta, cache_meta)

    return {
        "module": clean_name,
        "base_module": base_name,
        "sha12": sha12,
        "cache_hit": False,
        "wall_s": round(dt, 2),
        "verilog": str(cache_v),
        "cells": cell_cnt,
        "stdcell_area_um2": area_val,
    }


def run_incremental_synth(
    top: str,
    rtl_files: list[str],
    params: dict[str, int],
    work: Path,
    cache_dir: Path,
    period_ns: float,
    jobs: int,
    invalidate: set[str],
    no_cache: bool,
    extra_lib_ss: list[Path],
    extra_maps: list[Path],
    abc_script: str = ABC_SCRIPT_DEFAULT,
    extra_dff_modules: set[str] | None = None,
    sc_lib: str | ScLibProfile = "hd",
) -> tuple[Path, dict[str, Any]]:
    """Run SHA-256 cached parallel bottom-up hierarchical synthesis."""
    prof = get_sc_profile(sc_lib)
    t_total0 = time.time()
    work.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)

    # 1. Filtered synthesis liberty (with buf_1/inv_1 excluded & custom cells merged)
    synth_lib = build_filtered_lib(
        prof.lib_ss,
        work / f"synth_{prof.name}_ss_filtered.lib",
        extra_libs=extra_lib_ss,
        ban_weak_bufs=True,
        sc_lib=prof,
    )
    fastdff_lib = (
        build_fastdff_lib(synth_lib, work / f"synth_{prof.name}_ss_fastdff.lib", sc_lib=prof)
        if (extra_lib_ss and extra_dff_modules)
        else None
    )
    synth_lib_sha = sha256_file(synth_lib)
    extra_maps_sha = sha256_files(extra_maps) if extra_maps else "none"

    # 2. sv2v SystemVerilog -> Verilog lowering
    sv2v_v = work / f"{top}_sv2v.v"
    rtl_abs = [str((REPO / f).resolve()) for f in rtl_files]
    _, dt_sv2v = run_cmd(
        [str(SV2V), "-DSYNTHESIS", "-DTARGET_SKY130", f"-I{(REPO / 'rtl/inc').resolve()}", *rtl_abs, "-w", str(sv2v_v)],
        work,
        work / "00_sv2v.log",
        timeout=180,
    )

    # 3. Fast Yosys hierarchy-only elaboration (resolves all parameters & generates RTLIL)
    hier_il = work / f"{top}_hier.il"
    elab_ys = work / "01_elab_hier.ys"
    elab_cmds = [
        f"read_liberty -lib {SRAM2K_LIB}",
        f"read_liberty -lib {SRAM1K_LIB}",
    ]
    for elib in extra_lib_ss:
        elab_cmds.append(f"read_liberty -lib {elib}")
    elab_cmds.append(f"read_verilog {sv2v_v}")
    for k, v in params.items():
        elab_cmds.append(f"chparam -set {k} {v} {top}")
    elab_cmds += [
        f"hierarchy -check -top {top}",
        f"write_rtlil {hier_il}",
    ]
    elab_ys.write_text("\n".join(elab_cmds) + "\n")
    _, dt_elab = run_cmd([str(YOSYS), "-q", "-s", str(elab_ys)], work, work / "01_elab_hier.log", timeout=300)

    # 4. Split, cleanly rename $paramod modules, bit-level dead-output prune, build stubs & SHA-256 keys
    t_part0 = time.time()
    raw_mods = split_rtlil_modules(hier_il.read_text())
    rename_map, clean_to_base = build_clean_name_map(list(raw_mods.keys()))
    mods = apply_rtlil_renames(raw_mods, rename_map)
    top_key = f"\\{top}"
    if top_key not in mods:
        cands = [k for k in mods if clean_to_base.get(k.lstrip("\\")) == top]
        if not cands:
            raise RuntimeError(f"Top module {top_key} missing after hierarchy elaboration")
        top_key = cands[0]

    mods, pruned_outputs = prune_dead_outputs(mods, top_key)

    known_all = set(mods.keys())
    blackboxes = {m for m, b in mods.items() if is_blackbox_module(m, b)}
    rtl_mod_keys = sorted(m for m in known_all if m not in blackboxes)

    # Compute child dependencies, stubs & hierarchical multiplicities
    stubs = {m: make_blackbox_stub(m, mods[m]) for m in known_all}
    deps: dict[str, set[str]] = {}
    for m in rtl_mod_keys:
        cset = {ctype for ctype, _ in parse_child_insts(mods[m], known_all) if ctype != m}
        deps[m] = cset
    mult_raw = compute_instance_multiplicities(top_key, mods, known_all)
    mult_by_clean = {k.lstrip("\\"): v for k, v in mult_raw.items()}
    is_multi_mod = len(rtl_mod_keys) > 1

    # Build worker tasks sorted largest-RTLIL-first (LPT scheduling for optimal parallel makespan)
    tasks: list[dict[str, Any]] = []
    for m in rtl_mod_keys:
        clean_name = m.lstrip("\\")
        base_name = clean_to_base.get(clean_name, clean_name)
        canonical = strip_src_attributes(mods[m])
        child_stub_text = "".join(stubs[c] for c in sorted(deps[m]) if c not in blackboxes)
        is_logic = has_synthesizable_logic(canonical, known_all)
        mod_ports_here = {p.lstrip("\\") for p, _, _, _ in parse_rtlil_ports(mods[m])}
        is_seq = "clk_i" in mod_ports_here

        # Timing-aware per-module ABC budget & realistic 30 fF hierarchical boundary load
        if not is_multi_mod:
            abc_ps = int(max(1000, period_ns * 1000.0 * 0.78))
            abc_load_ff = 20.0
        elif not is_seq:
            abc_ps = int(max(900, period_ns * 1000.0 * 0.25))
            abc_load_ff = 30.0
        else:
            abc_ps = int(max(1200, period_ns * 1000.0 * 0.42))
            abc_load_ff = 30.0

        dff_set = extra_dff_modules or set()
        use_extra_dff = bool(
            extra_lib_ss
            and (
                ("*" in dff_set)
                or ("all" in dff_set)
                or (clean_name in dff_set)
                or (base_name in dff_set)
            )
        )
        hash_payload = "\n".join([
            FLOW_SCHEMA_VERSION,
            f"sc_lib={prof.name}",
            f"period_ns={period_ns:.6f}",
            f"abc_ps={abc_ps}",
            f"abc_load_ff={abc_load_ff:.1f}",
            f"abc_script={abc_script}",
            f"synth_lib_sha={synth_lib_sha}",
            f"extra_maps_sha={extra_maps_sha}",
            f"ck_map_order={'v2' if extra_maps else 'v1'}",
            f"use_extra_dff={int(use_extra_dff)}",
            f"is_logic={int(is_logic)}",
            "post_dff_opt_clean=1",
            "---CHILD_STUBS---",
            child_stub_text,
            "---MODULE_RTLIL---",
            canonical,
        ]).encode("utf-8")
        cache_key = sha256_bytes(hash_payload)

        force_miss = (
            no_cache
            or (clean_name in invalidate)
            or (base_name in invalidate)
            or ("*" in invalidate)
            or ("all" in invalidate)
        )
        tasks.append({
            "mod_key": m,
            "clean_name": clean_name,
            "base_name": base_name,
            "canonical": canonical,
            "child_stubs": child_stub_text,
            "is_logic": is_logic,
            "abc_ps": abc_ps,
            "abc_load_ff": abc_load_ff,
            "cache_key": cache_key,
            "force_miss": force_miss,
            "use_extra_dff": use_extra_dff,
            "rtlil_bytes": len(canonical),
        })

    tasks_lpt = sorted(tasks, key=lambda t: (-t["rtlil_bytes"], t["clean_name"]))
    dt_part = time.time() - t_part0

    # 5. Execute parallel synthesis / cache lookups
    t_par0 = time.time()
    mod_results: dict[str, dict[str, Any]] = {}
    print(
        f"  [partition] sc_lib={prof.name} ({prof.lib_name}) | {len(rtl_mod_keys)} RTL modules ({len(blackboxes)} macros), "
        f"pruned dead outputs={pruned_outputs['whole_dead_ports']} whole + {pruned_outputs['partial_dead_ports']} partial "
        f"({pruned_outputs['total_dead_bits']} dead bits in {dt_part:.1f}s), jobs={jobs}",
        flush=True,
    )

    def _run_task(t: dict[str, Any]) -> dict[str, Any]:
        return synthesize_single_module(
            mod_key=t["mod_key"],
            clean_name=t["clean_name"],
            base_name=t["base_name"],
            canonical_rtlil=t["canonical"],
            child_stub_rtlil=t["child_stubs"],
            is_logic=t["is_logic"],
            abc_ps=t["abc_ps"],
            abc_load_ff=t["abc_load_ff"],
            cache_key=t["cache_key"],
            cache_dir=cache_dir,
            mod_work=work / "mods" / t["clean_name"],
            synth_lib=synth_lib,
            extra_lib_ss=extra_lib_ss,
            extra_maps=extra_maps,
            period_ns=period_ns,
            abc_script=abc_script,
            force_miss=t["force_miss"],
            use_extra_dff=t["use_extra_dff"],
            fastdff_lib=fastdff_lib,
            sc_lib=prof,
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as ex:
        fut_map = {ex.submit(_run_task, t): t["clean_name"] for t in tasks_lpt}
        for fut in concurrent.futures.as_completed(fut_map):
            r = fut.result()
            mod_results[r["module"]] = r
            tag = "HIT " if r["cache_hit"] else f"MISS ({r['wall_s']:5.1f}s)"
            print(f"    [{tag:13s}] {r['module']:36s} sha={r['sha12']} cells={r['cells']:6d} area={r['stdcell_area_um2']:9.1f}", flush=True)

    dt_par = time.time() - t_par0

    # 6. Assemble hierarchical gate-level Verilog in topological bottom-up order
    t_asm0 = time.time()
    topo_keys = topo_sort_modules(rtl_mod_keys, deps)
    hier_v = work / f"{top}_hier_synth.v"
    chunks = [
        f"// CoreKernel-O2 Bottom-Up Hierarchical Gate-Level Netlist ({top}, {prof.lib_name})\n",
        f"// Generated by pnr/run_incremental_flow.py ({len(topo_keys)} modules)\n\n",
    ]
    for mk in topo_keys:
        cname = mk.lstrip("\\")
        vpath = Path(mod_results[cname]["verilog"])
        chunks.append(f"// --- module {cname} (sha={mod_results[cname]['sha12']}) ---\n")
        chunks.append(vpath.read_text())
        chunks.append("\n")
    hier_v.write_text("".join(chunks))
    dt_asm = time.time() - t_asm0

    # 7. Elaborated hierarchical audit (multiplicity-weighted cell/area/FF/macro totals & 0 DRC-excluded check)
    audit = aggregate_hierarchical_audit(mod_results, mult_by_clean, sc_lib=prof)
    if audit["drc_excluded_cell_count"] != 0:
        raise RuntimeError(f"DRC-excluded cells detected in netlist: {audit['drc_excluded_cells']}")

    hits = sum(1 for r in mod_results.values() if r["cache_hit"])
    misses = len(mod_results) - hits
    dt_total = time.time() - t_total0

    slowest = sorted(
        [{"module": r["module"], "wall_s": r["wall_s"], "cells": r["cells"], "area_um2": r["stdcell_area_um2"]}
         for r in mod_results.values() if not r["cache_hit"]],
        key=lambda x: -x["wall_s"],
    )[:8]

    info = {
        "top_module": top,
        "sc_lib": prof.name,
        "sc_lib_name": prof.lib_name,
        "hier_netlist": hier_v.relative_to(REPO).as_posix(),
        "module_count": len(rtl_mod_keys),
        "elaborated_rtl_module_instances": sum(mult_by_clean.get(m.lstrip("\\"), 1) for m in rtl_mod_keys),
        "cache_hits": hits,
        "cache_misses": misses,
        "cache_hit_ratio": round(hits / max(1, len(rtl_mod_keys)), 4),
        "pruned_dead_outputs": pruned_outputs,
        "abc_script": abc_script,
        "abc_banned_weak_bufs": sorted(prof.weak_bufs),
        "synth_stdcell_instances": audit["stdcell_instances"],
        "synth_stdcell_area_um2": audit["stdcell_area_um2"],
        "synth_stdcell_area_mm2": round(audit["stdcell_area_um2"] / 1e6, 4),
        "sram_2kb_macros": audit["sram_2kb_macros"],
        "sram_1kb_macros": audit["sram_1kb_macros"],
        "sram_macro_area_um2": audit["sram_macro_area_um2"],
        "dfxtp_ff_count": audit["dfxtp_ff_count"],
        "dfrtp_ff_count": audit["dfrtp_ff_count"],
        "buf_1_count": audit["buf_1_count"],
        "buf_total_count": audit["buf_total_count"],
        "custom_cell_count": audit["custom_cell_count"],
        "custom_cells": audit["custom_cells"],
        "drc_excluded_cell_count": audit["drc_excluded_cell_count"],
        "drc_excluded_cells": audit["drc_excluded_cells"],
        "zero_drive_cell_count": audit["zero_drive_cell_count"],
        "timing_breakdown_s": {
            "sv2v_s": round(dt_sv2v, 2),
            "yosys_hier_elab_s": round(dt_elab, 2),
            "partition_hash_s": round(dt_part, 2),
            "parallel_mod_synth_s": round(dt_par, 2),
            "assemble_netlist_s": round(dt_asm, 2),
            "total_synth_wall_s": round(dt_total, 2),
        },
        "slowest_modules": slowest,
    }
    return hier_v, info


# =============================================================================
# SDC & 3-Corner OpenSTA (handles both sequential clk_i and combinational blocks)
# =============================================================================

def detect_top_ports(netlist_path: Path, top: str) -> tuple[bool, bool]:
    """Detect whether top module in gate-level Verilog has `clk_i` and `rst_ni` ports."""
    text = netlist_path.read_text()
    m = re.search(rf"\bmodule\s+{re.escape(top)}\s*\(([^)]*)\)\s*;", text, re.S)
    if not m:
        return True, True
    port_hdr = m.group(1)
    has_clk = bool(re.search(r"\bclk_i\b", port_hdr))
    has_rst = bool(re.search(r"\brst_ni\b", port_hdr))
    return has_clk, has_rst


def detect_jtag_ports(netlist_path: Path, top: str) -> tuple[bool, bool]:
    """Detect whether top module in gate-level Verilog has `jtag_tck_i` and `jtag_trst_ni` ports."""
    text = netlist_path.read_text()
    m = re.search(rf"\bmodule\s+{re.escape(top)}\s*\(([^)]*)\)\s*;", text, re.S)
    if not m:
        return False, False
    port_hdr = m.group(1)
    has_tck = bool(re.search(r"\bjtag_tck_i\b", port_hdr))
    has_trst = bool(re.search(r"\bjtag_trst_ni\b", port_hdr))
    return has_tck, has_trst


def write_sdc(
    sdc_path: Path,
    period_ns: float,
    has_clk: bool,
    has_rst: bool,
    post_route: bool = False,
    sc_lib: str | ScLibProfile | None = None,
    has_jtag_tck: bool = False,
    has_jtag_trst: bool = False,
) -> None:
    prof = get_sc_profile(sc_lib)
    half = period_ns / 2.0
    if has_clk:
        io_clk = "vclk" if post_route else "clk"
        lines = [
            f"create_clock -name clk -period {period_ns:.4g} -waveform {{0 {half:.4g}}} [get_ports clk_i]",
        ]
        if post_route:
            lines += [
                f"create_clock -name vclk -period {period_ns:.4g} -waveform {{0 {half:.4g}}}",
                "set_clock_latency -source 0.0 [get_clocks vclk]",
                "set_clock_latency 2.00 [get_clocks vclk]",
            ]
        lines += [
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
            '  if {$pn ne "clk_i" && $pn ne "rst_ni" && ![string match "jtag_*" $pn]} { lappend all_in $p }',
            "}",
            "if {[llength $all_in] > 0} {",
            f"  set_driving_cell -lib_cell {prof.drv_cell} -pin X $all_in",
            f"  set_input_delay -clock {io_clk} -max 1.20 $all_in",
            f"  set_input_delay -clock {io_clk} -min 0.10 $all_in",
            "}",
            "set all_out {}",
            "foreach p [all_outputs] {",
            "  set pn [get_name $p]",
            '  if {![string match "jtag_*" $pn]} { lappend all_out $p }',
            "}",
            "if {[llength $all_out] > 0} {",
            f"  set_output_delay -clock {io_clk} -max 1.20 $all_out",
            f"  set_output_delay -clock {io_clk} -min 0.00 $all_out",
            "}",
        ]
        if has_rst:
            lines.append("set_false_path -from [get_ports rst_ni]")
            # Functional-mode quasi-static DFT core reset isolation (cpu_rst_ni = rst_ni & ~mbist_en):
            # Use set_false_path -through (NOT set_case_analysis 1) so repair_design builds a proper
            # balanced multi-level Reset Tree instead of leaving ~4,000 RESET_B pins unbuffered!
            lines += [
                "set cpu_rst_pins [get_pins -quiet u_cpu/*/RESET_B]",
                "if {[llength $cpu_rst_pins] > 0} {",
                "  set cpu_rst_net [get_nets -of_objects [lindex $cpu_rst_pins 0]]",
                "  set cpu_rst_drv [get_pins -quiet -of_objects $cpu_rst_net -filter {direction==output}]",
                "  if {[llength $cpu_rst_drv] > 0} { set_false_path -through $cpu_rst_drv }",
                "}",
            ]
        # Factory-DFT MBIST runs at half-rate (2-cycle multicycle) during test mode (mbist_en=1),
        # preventing cross-die 4-corner 10-macro MBIST distribution from gating functional CPU Fmax.
        lines += [
            "set mbist_clk_pins [get_pins -quiet u_mbist_ctrl/*/CLK]",
            "if {[llength $mbist_clk_pins] > 0} {",
            "  set mbist_regs [get_cells -quiet -of_objects $mbist_clk_pins]",
            "  if {[llength $mbist_regs] > 0} {",
            "    set_multicycle_path 2 -setup -from $mbist_regs",
            "    set_multicycle_path 1 -hold  -from $mbist_regs",
            "    set_multicycle_path 2 -setup -to   $mbist_regs",
            "    set_multicycle_path 1 -hold  -to   $mbist_regs",
            "  }",
            "}",
        ]
        if has_jtag_tck:
            main_grp = "{clk vclk}" if post_route else "{clk}"
            lines += [
                "create_clock -name jtag_tck -period 100.0 -waveform {0 50.0} [get_ports jtag_tck_i]",
                "set_input_transition 0.10 [get_ports jtag_tck_i]",
                f"set_clock_groups -asynchronous -group [get_clocks {main_grp}] -group [get_clocks jtag_tck]",
                "set jtag_in [get_ports -quiet {jtag_tms_i jtag_tdi_i}]",
                "if {[llength $jtag_in] > 0} {",
                f"  set_driving_cell -lib_cell {prof.drv_cell} -pin X $jtag_in",
                "  set_input_delay -clock jtag_tck -max 5.0 $jtag_in",
                "  set_input_delay -clock jtag_tck -min 0.5 $jtag_in",
                "}",
                "set jtag_out [get_ports -quiet {jtag_tdo_o}]",
                "if {[llength $jtag_out] > 0} {",
                "  set_output_delay -clock jtag_tck -max 5.0 $jtag_out",
                "  set_output_delay -clock jtag_tck -min 0.0 $jtag_out",
                "}",
            ]
        if has_jtag_trst:
            lines.append("set_false_path -from [get_ports jtag_trst_ni]")
    else:
        # Purely combinational module (e.g. core_alu, core_bru): virtual clock + I/O budgets
        io_delay = min(0.50, period_ns * 0.10)
        lines = [
            f"create_clock -name vclk -period {period_ns:.4g} -waveform {{0 {half:.4g}}}",
            "set_max_fanout 16 [current_design]",
            "set_max_transition 0.75 [current_design]",
            "set_load 0.020 [all_outputs]",
            f"set_driving_cell -lib_cell {prof.drv_cell} -pin X [all_inputs]",
            f"set_input_delay -clock vclk -max {io_delay:.4g} [all_inputs]",
            "set_input_delay -clock vclk -min 0.00 [all_inputs]",
            f"set_output_delay -clock vclk -max {io_delay:.4g} [all_outputs]",
            "set_output_delay -clock vclk -min 0.00 [all_outputs]",
        ]
    sdc_path.write_text("\n".join(lines) + "\n")


def _norm_ns(val_str: str | None) -> float | None:
    if not val_str:
        return None
    v = float(val_str)
    if abs(v) > 1e15:
        return None
    if abs(v) < 1e-6 and v != 0.0:
        v *= 1e9
    return round(v, 4)


def run_synth_sta_3corner(
    top: str,
    work: Path,
    synth_v: Path,
    period_ns: float,
    extra_lefs: list[Path],
    extra_lib_tt: list[Path],
    extra_lib_ss: list[Path],
    extra_lib_ff: list[Path],
    sc_lib: str | ScLibProfile = "hd",
) -> dict[str, Any]:
    """Post-synthesis 3-corner OpenSTA with TT 1.0x / SS 1.85x / FF 0.65x OpenRAM derates."""
    prof = get_sc_profile(sc_lib)
    has_clk, has_rst = detect_top_ports(synth_v, top)
    has_jtag_tck, has_jtag_trst = detect_jtag_ports(synth_v, top)
    sdc = work / f"{top}_synth.sdc"
    write_sdc(
        sdc, period_ns, has_clk=has_clk, has_rst=has_rst, post_route=False, sc_lib=prof,
        has_jtag_tck=has_jtag_tck, has_jtag_trst=has_jtag_trst,
    )

    sram2k_patched = build_patched_sram_lib(SRAM2K_LIB, work / "sram2k_patched.lib")
    sram1k_patched = build_patched_sram_lib(SRAM1K_LIB, work / "sram1k_patched.lib")

    corners = [
        ("tt_025C_1v80", prof.lib_tt, extra_lib_tt, 1.00, 1.00),
        ("ss_100C_1v60", prof.lib_ss, extra_lib_ss, 1.85, 1.85),
        ("ff_n40C_1v95", prof.lib_ff, extra_lib_ff, 0.65, 0.65),
    ]
    res: dict[str, Any] = {}
    for cname, lib_p, elibs, sram_late, sram_early in corners:
        tcl = work / f"sta_synth_{cname}.tcl"
        lef_lines = [
            f"read_lef {prof.tlef}",
            f"read_lef {prof.sc_lef}",
            f"read_lef {SRAM2K_LEF}",
            f"read_lef {SRAM1K_LEF}",
        ] + [f"read_lef {p}" for p in extra_lefs]
        lib_lines = [
            f"read_liberty {lib_p}",
            f"read_liberty {sram2k_patched}",
            f"read_liberty {sram1k_patched}",
        ] + [f"read_liberty {p}" for p in elibs]

        tcl.write_text(
            "\n".join(lef_lines + lib_lines)
            + f"""
read_verilog {synth_v}
link_design {top}
read_sdc {sdc}
{openroad_dont_use_tcl(prof)}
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
"""
        )
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", "1", "-no_init", "-exit", str(tcl)],
            work,
            work / f"02_sta_synth_{cname}.log",
            timeout=300,
        )
        log = proc.stdout

        def pval(k: str) -> float | None:
            m = re.search(rf"^{k}:\s*([-+]?[0-9.eE+-]+)", log, re.M)
            return _norm_ns(m.group(1)) if m else None

        wns = pval("SETUP_WNS")
        eff_period = (period_ns - wns) if wns is not None else None
        res[cname] = {
            "setup_wns_ns": wns,
            "setup_tns_ns": pval("SETUP_TNS"),
            "hold_wns_ns": pval("HOLD_WNS"),
            "hold_tns_ns": pval("HOLD_TNS"),
            "fmax_mhz": round(1000.0 / eff_period, 1) if (eff_period and eff_period > 0.1) else None,
            "sram_derate": sram_late,
            "sta_wall_s": round(dt, 2),
        }
    return res


# =============================================================================
# Part 2: 5-Stage .odb Checkpointed P&R + Hardened Macro Export + Signoff
# =============================================================================

def _tcl_load_libs(
    extra_lib_tt: list[Path],
    extra_lib_ss: list[Path],
    extra_lib_ff: list[Path],
    sc_lib: str | ScLibProfile | None = None,
    sram2k_lib: Path | None = None,
    sram1k_lib: Path | None = None,
) -> str:
    prof = get_sc_profile(sc_lib)
    s2k = sram2k_lib or SRAM2K_LIB
    s1k = sram1k_lib or SRAM1K_LIB
    lines = [
        "define_corners ss tt ff",
        f"read_liberty -corner ss {prof.lib_ss}",
        f"read_liberty -corner tt {prof.lib_tt}",
        f"read_liberty -corner ff {prof.lib_ff}",
        f"read_liberty -corner ss {s2k}",
        f"read_liberty -corner tt {s2k}",
        f"read_liberty -corner ff {s2k}",
        f"read_liberty -corner ss {s1k}",
        f"read_liberty -corner tt {s1k}",
        f"read_liberty -corner ff {s1k}",
    ]
    for p in extra_lib_ss:
        lines.append(f"read_liberty -corner ss {p}")
    for p in extra_lib_tt:
        lines.append(f"read_liberty -corner tt {p}")
    for p in extra_lib_ff:
        lines.append(f"read_liberty -corner ff {p}")
    return "\n".join(lines)


def _tcl_load_lefs(
    extra_lefs: list[Path],
    sc_lib: str | ScLibProfile | None = None,
) -> str:
    prof = get_sc_profile(sc_lib)
    lines = [
        f"read_lef {prof.tlef}",
        f"read_lef {prof.sc_lef}",
        f"read_lef {SRAM2K_LEF}",
        f"read_lef {SRAM1K_LEF}",
    ]
    for p in extra_lefs:
        lines.append(f"read_lef {p}")
    return "\n".join(lines)


def _tcl_make_tracks(sc_lib: str | ScLibProfile | None = None) -> str:
    prof = get_sc_profile(sc_lib)
    return "\n".join(
        f"make_tracks {lyr:<4s} -x_offset {xo} -x_pitch {xp} -y_offset {yo} -y_pitch {yp}"
        for lyr, xo, xp, yo, yp in prof.tracks
    )


def _tcl_common_post_db(
    sdc: Path,
    has_clk: bool,
    propagated_clk: bool,
    include_routing_layers: bool = True,
    sc_lib: str | ScLibProfile | None = None,
) -> str:
    prof = get_sc_profile(sc_lib)
    lines = [
        f"read_sdc {sdc}",
        openroad_dont_use_tcl(prof),
        "set_wire_rc -signal -layer met2",
        "set_wire_rc -clock -layer met4",
    ]
    if include_routing_layers:
        lines.append("set_routing_layers -signal met1-met5 -clock met3-met5")
    lines += [
        'foreach m [get_cells -quiet -hier * -filter "ref_name =~ sky130_sram_*"] {',
        "  catch { set_timing_derate -cell_delay -late 1.85 $m }",
        "  catch { set_timing_derate -cell_delay -early 0.65 $m }",
        "}",
    ]
    if has_clk and propagated_clk:
        lines.append("set_propagated_clock [all_clocks]")
    return "\n".join(lines)


def _compute_plan_c_die(
    stdcell_area_um2: float,
    sram_2kb: int = 4,
    sram_1kb: int = 4,
    sc_lib: str | ScLibProfile = "hd",
) -> tuple[float, float, float, float]:
    """Compute clean Plan C die dimensions (x0, y0, w, h) targeting ~52-58% effective stdcell util
    (raw stdcell utilization ~42% + 2-site padding/tapcells/buffers -> ~52-56% effective),
    respecting Plan C 8-macro geometric clearances and 50 um PDN grid alignment."""
    prof = get_sc_profile(sc_lib)
    halo = 12.0
    macro_halo_area = (
        sram_2kb * (683.10 + 2 * halo) * (416.54 + 2 * halo)
        + sram_1kb * (479.78 + 2 * halo) * (397.50 + 2 * halo)
    )
    if stdcell_area_um2 <= 0.0:
        # Sensible fallback if synth_info wasn't passed (e.g. resuming from pre-existing netlist)
        stdcell_area_um2 = 3.05e6 if prof.name == "hs" else 2.20e6
    raw_std_util_target = 0.36 if (sram_2kb + sram_1kb) >= 10 else 0.42
    core_area_needed = macro_halo_area + (stdcell_area_um2 / raw_std_util_target)
    ar = 1.11 if (sram_2kb + sram_1kb) >= 10 else 1.09
    min_h = 2750.0
    min_w = 3000.0
    h_raw = max(min_h, math.sqrt(core_area_needed / ar) + 30.0)
    h = math.ceil(h_raw / 50.0) * 50.0
    w_raw = max(min_w, h * ar)
    w = math.ceil(w_raw / 50.0) * 50.0
    return (0.0, 0.0, float(w), float(h))


def _tcl_report_3corner_block(tag: str, period_ns: float) -> str:
    """Emit Tcl that reports honest SS (1.85x SRAM), FF hold (0.65x SRAM), and TT (1.00x SRAM)."""
    return f"""
puts "=== {tag} ==="
set _ss_wns [sta::worst_slack -corner ss -max]
set _ss_tns [sta::total_negative_slack -corner ss -max]
set _ff_hld [sta::worst_slack -corner ff -min]
foreach _m [get_cells -quiet -hier * -filter "ref_name =~ sky130_sram_*"] {{
  catch {{ set_timing_derate -cell_delay -late 1.00 $_m }}
  catch {{ set_timing_derate -cell_delay -early 1.00 $_m }}
}}
set _tt_wns [sta::worst_slack -corner tt -max]
set _tt_tns [sta::total_negative_slack -corner tt -max]
foreach _m [get_cells -quiet -hier * -filter "ref_name =~ sky130_sram_*"] {{
  catch {{ set_timing_derate -cell_delay -late 1.85 $_m }}
  catch {{ set_timing_derate -cell_delay -early 0.65 $_m }}
}}
set _ss_ns [expr {{abs($_ss_wns) < 1e-6 && $_ss_wns != 0.0 ? $_ss_wns * 1e9 : $_ss_wns}}]
set _tt_ns [expr {{abs($_tt_wns) < 1e-6 && $_tt_wns != 0.0 ? $_tt_wns * 1e9 : $_tt_wns}}]
set _ss_eff [expr {{{period_ns:.6f} - $_ss_ns}}]
set _tt_eff [expr {{{period_ns:.6f} - $_tt_ns}}]
set _ss_fmax [expr {{$_ss_eff > 0.05 ? 1000.0 / $_ss_eff : 0.0}}]
set _tt_fmax [expr {{$_tt_eff > 0.05 ? 1000.0 / $_tt_eff : 0.0}}]
puts "{tag}_SS_WNS: $_ss_wns"
puts "{tag}_SS_TNS: $_ss_tns"
puts [format "{tag}_SS_FMAX_MHZ: %.2f" $_ss_fmax]
puts "{tag}_TT_WNS: $_tt_wns"
puts "{tag}_TT_TNS: $_tt_tns"
puts [format "{tag}_TT_FMAX_MHZ: %.2f" $_tt_fmax]
puts "{tag}_FF_HOLD_WNS: $_ff_hld"
"""


_TCL_PURGE_DANGLING_PROC = r"""
proc purge_dangling_signal_outputs {{max_passes 6}} {
  # Iteratively destroy strictly 0-load dangling standard-cell output shells
  # (e.g., unused rvfi_o buf_2 / conb_1 tie shells left after hierarchical synthesis).
  # Safety invariants:
  #   1. Inspects ONLY non-special nets with 0 top-level BTerms and 1 ITerm.
  #   2. Checks STRICTLY [$mt getSigType] eq "SIGNAL" && [$mt getIoType] eq "OUTPUT",
  #      preserving all power/ground pins (VPWR/VGND/VPB/VNB), tapcells, decaps, fillers,
  #      and all BLOCK macros / FIXED instances.
  #   3. Destroys an instance ONLY when it has >=1 SIGNAL OUTPUT pin and ALL of its
  #      SIGNAL OUTPUT pins have 0 fanout loads (0 BTerms and <=1 ITerm).
  #   4. Destroys only now-empty non-special signal nets (0 BTerms and 0 ITerms).
  set db [ord::get_db]
  set blk [[$db getChip] getBlock]
  set total_removed 0
  for {set pass 1} {$pass <= $max_passes} {incr pass} {
    array unset cand_insts
    foreach net [$blk getNets] {
      if {[$net isSpecial]} { continue }
      if {[llength [$net getBTerms]] > 0} { continue }
      set iterms [$net getITerms]
      if {[llength $iterms] == 1} {
        set it [lindex $iterms 0]
        set mt [$it getMTerm]
        if {[$mt getSigType] eq "SIGNAL" && [$mt getIoType] eq "OUTPUT"} {
          set inst [$it getInst]
          set m [$inst getMaster]
          if {[$m getType] ne "BLOCK" && ![$inst isFixed]} {
            set cand_insts([$inst getName]) $inst
          }
        }
      }
    }
    set to_del {}
    foreach iname [array names cand_insts] {
      set inst $cand_insts($iname)
      set has_sig_out 0
      set all_dead 1
      foreach it [$inst getITerms] {
        set mt [$it getMTerm]
        if {[$mt getSigType] eq "SIGNAL" && [$mt getIoType] eq "OUTPUT"} {
          set has_sig_out 1
          set net [$it getNet]
          if {$net ne "NULL"} {
            if {[llength [$net getBTerms]] > 0 || [llength [$net getITerms]] > 1} {
              set all_dead 0
              break
            }
          }
        }
      }
      if {$has_sig_out && $all_dead} {
        lappend to_del $inst
      }
    }
    puts "PURGE_DANGLING pass=$pass removed=[llength $to_del]"
    if {[llength $to_del] == 0} { break }
    foreach inst $to_del {
      odb::dbInst_destroy $inst
    }
    incr total_removed [llength $to_del]
  }
  set nets_destroyed 0
  foreach net [$blk getNets] {
    if {[$net isSpecial]} { continue }
    if {[llength [$net getBTerms]] == 0 && [llength [$net getITerms]] == 0} {
      odb::dbNet_destroy $net
      incr nets_destroyed
    }
  }
  puts "PURGE_DANGLING_SUMMARY: cells=$total_removed empty_nets=$nets_destroyed"
  return [list $total_removed $nets_destroyed]
}
"""


def _tcl_purge_dangling_signal_outputs(
    max_passes: int = 6,
    legalize_if_changed: bool = False,
) -> str:
    """Emit OpenROAD Tcl proc + call to purge strictly 0-load dangling SIGNAL OUTPUT cells."""
    passes = max(1, int(max_passes))
    lines = [
        _TCL_PURGE_DANGLING_PROC.strip(),
        f"set _purge_res [purge_dangling_signal_outputs {passes}]",
    ]
    if legalize_if_changed:
        lines += [
            "if {[lindex $_purge_res 0] > 0} {",
            "  if {[catch {detailed_placement -max_displacement [list 800 500]} _dpl_err]} {",
            "    puts \"INFO_DPL_RETRY: widening displacement ($_dpl_err)\"",
            "    detailed_placement -max_displacement [list 2000 1500]",
            "  }",
            "  check_placement -verbose",
            "}",
        ]
    return "\n".join(lines) + "\n"


def generate_liberty_from_extracted(
    top: str,
    extracted_path: Path,
    lib_out: Path,
    die_area_um2: float,
    has_clk: bool,
) -> dict[str, Any]:
    """Generate a standards-compliant SKY130A SS Liberty timing model (.lib) from OpenSTA-extracted arcs."""
    raw = extracted_path.read_text()
    ports: list[tuple[str, str, float]] = []
    arcs: list[tuple[str, str, str, float, float]] = []  # (kind, src, dst, delay_ns, slew_ns)

    for line in raw.splitlines():
        parts = line.split("\t")
        if not parts:
            continue
        if parts[0] == "PORT" and len(parts) >= 4:
            ports.append((parts[1], parts[2], float(parts[3])))
        elif parts[0] == "ARC" and len(parts) >= 6:
            arcs.append((parts[1], parts[2], parts[3], float(parts[4]), float(parts[5])))

    # Group pins by base bus name vs scalar name
    # Emit clean scalar pin definitions (100% compatible with OpenSTA/OpenROAD LEF pin names)
    by_dst: dict[str, list[tuple[str, str, float, float]]] = {}
    for kind, src, dst, dly, slew in arcs:
        by_dst.setdefault(dst, []).append((kind, src, max(0.01, dly), max(0.02, slew)))

    lines = [
        f'library ("{top}_ss_100C_1v60") {{',
        '  technology (cmos);',
        '  delay_model : table_lookup;',
        '  time_unit : "1ns";',
        '  voltage_unit : "1V";',
        '  current_unit : "1mA";',
        '  pulling_resistance_unit : "1kohm";',
        '  leakage_power_unit : "1nW";',
        '  capacitive_load_unit (1, pf);',
        '  nom_process : 1.0;',
        '  nom_temperature : 100.0;',
        '  nom_voltage : 1.60;',
        '  slew_lower_threshold_pct_rise : 20.0;',
        '  slew_upper_threshold_pct_rise : 80.0;',
        '  slew_lower_threshold_pct_fall : 20.0;',
        '  slew_upper_threshold_pct_fall : 80.0;',
        '  input_threshold_pct_rise : 50.0;',
        '  input_threshold_pct_fall : 50.0;',
        '  output_threshold_pct_rise : 50.0;',
        '  output_threshold_pct_fall : 50.0;',
        '  default_fanout_load : 1.0;',
        '  default_max_transition : 1.5;',
        '  operating_conditions ("ss_100C_1v60") {',
        '    process : 1.0;',
        '    temperature : 100.0;',
        '    voltage : 1.60;',
        '  }',
        '  default_operating_conditions : ss_100C_1v60;',
        '  lu_table_template ("delay_2x2") {',
        '    variable_1 : input_net_transition;',
        '    variable_2 : total_output_net_capacitance;',
        '    index_1 ("0.02, 0.50");',
        '    index_2 ("0.005, 0.050");',
        '  }',
        '  lu_table_template ("constr_2x2") {',
        '    variable_1 : constrained_pin_transition;',
        '    variable_2 : related_pin_transition;',
        '    index_1 ("0.02, 0.50");',
        '    index_2 ("0.02, 0.50");',
        '  }',
        f'  cell ("{top}") {{',
        f'    area : {die_area_um2:.2f};',
        '    dont_use : true;',
        '    dont_touch : true;',
    ]

    arc_count = 0
    for pname, pdir, cap_pf in ports:
        cap_val = max(0.002, cap_pf)
        lines.append(f'    pin ("{pname}") {{')
        lines.append(f'      direction : {pdir};')
        if pdir == "input":
            lines.append(f'      capacitance : {cap_val:.6f};')
            if has_clk and pname == "clk_i":
                lines.append('      clock : true;')
            for kind, src, dly, _slew in by_dst.get(pname, []):
                if kind in ("setup", "hold"):
                    ttype = "setup_rising" if kind == "setup" else "hold_rising"
                    v0 = f"{dly:.4f}"
                    v1 = f"{(dly + 0.02):.4f}"
                    lines += [
                        '      timing () {',
                        f'        related_pin : "{src}";',
                        f'        timing_type : {ttype};',
                        '        rise_constraint ("constr_2x2") {',
                        f'          values ("{v0}, {v0}", "{v1}, {v1}");',
                        '        }',
                        '        fall_constraint ("constr_2x2") {',
                        f'          values ("{v0}, {v0}", "{v1}, {v1}");',
                        '        }',
                        '      }',
                    ]
                    arc_count += 1
        else:
            lines.append('      max_capacitance : 0.25;')
            for kind, src, dly, slew in by_dst.get(pname, []):
                d00 = f"{dly:.4f}"
                d01 = f"{(dly + 0.04):.4f}"
                d10 = f"{(dly + 0.06):.4f}"
                d11 = f"{(dly + 0.10):.4f}"
                s00 = f"{slew:.4f}"
                s01 = f"{(slew + 0.05):.4f}"
                s10 = f"{(slew + 0.04):.4f}"
                s11 = f"{(slew + 0.09):.4f}"
                lines.append('      timing () {')
                lines.append(f'        related_pin : "{src}";')
                if kind == "clk2q":
                    lines.append('        timing_type : rising_edge;')
                else:
                    lines.append('        timing_sense : non_unate;')
                lines += [
                    '        cell_rise ("delay_2x2") {',
                    f'          values ("{d00}, {d01}", "{d10}, {d11}");',
                    '        }',
                    '        cell_fall ("delay_2x2") {',
                    f'          values ("{d00}, {d01}", "{d10}, {d11}");',
                    '        }',
                    '        rise_transition ("delay_2x2") {',
                    f'          values ("{s00}, {s01}", "{s10}, {s11}");',
                    '        }',
                    '        fall_transition ("delay_2x2") {',
                    f'          values ("{s00}, {s01}", "{s10}, {s11}");',
                    '        }',
                    '      }',
                ]
                arc_count += 1
        lines.append('    }')

    lines.append('  }')
    lines.append('}')
    lib_out.write_text("\n".join(lines) + "\n")
    return {
        "pins": len(ports),
        "timing_arcs": arc_count,
    }


def validate_exported_macro(
    top: str,
    work: Path,
    macro_lef: Path,
    macro_lib: Path,
    sc_lib: str | ScLibProfile | None = None,
) -> dict[str, Any]:
    """Validate exported hardened macro .lef and .lib by reading them back into OpenROAD."""
    prof = get_sc_profile(sc_lib)
    tcl = work / "05b_validate_macro.tcl"
    tcl.write_text(f"""
read_lef {prof.tlef}
read_lef {macro_lef}
read_liberty {macro_lib}
report_lib_cell {top}
puts "MACRO_VALIDATION: PASS"
""")
    proc, dt = run_cmd(
        [str(OPENROAD), "-threads", "1", "-no_init", "-exit", str(tcl)],
        work,
        work / "05b_validate_macro.log",
        timeout=120,
    )
    ok = "MACRO_VALIDATION: PASS" in proc.stdout
    return {
        "openroad_readback_ok": ok,
        "lef_exists": macro_lef.is_file() and macro_lef.stat().st_size > 0,
        "lef_bytes": macro_lef.stat().st_size if macro_lef.is_file() else 0,
        "lib_exists": macro_lib.is_file() and macro_lib.stat().st_size > 0,
        "lib_bytes": macro_lib.stat().st_size if macro_lib.is_file() else 0,
        "validation_wall_s": round(dt, 2),
    }


def render_layout_png(
    top: str,
    pnr_info: dict[str, Any],
    def_path: Path,
    png_out: Path,
    extra_lefs: list[Path] | None = None,
    sc_lib: str | ScLibProfile | None = None,
) -> None:
    """Render publication-grade multi-layer silicon layout PNG (stdcells + PDN + met1-met5 wires) from DEF."""
    prof = get_sc_profile(sc_lib)
    scripts_dir = REPO / "scripts"
    if (scripts_dir / "render_real_layout.py").is_file() and def_path.is_file():
        if str(scripts_dir) not in sys.path:
            sys.path.insert(0, str(scripts_dir))
        import render_real_layout as rrl  # type: ignore

        lef_files = [prof.sc_lef, SRAM2K_LEF, SRAM1K_LEF] + list(extra_lefs or [])
        lef_macros = rrl.parse_lef_files(lef_files)
        def_data = rrl.parse_def(def_path, lef_macros, parse_nets=True)

        canvas = rrl.RasterCanvas(def_data.die_x0, def_data.die_y0, def_data.die_x1, def_data.die_y1, width_px=2000)
        canvas.draw_rects(def_data.cells_by_class["filler"], rrl.CELL_COLORS["filler"], alpha=0.55, min_px=1)
        for cls, alpha in [
            ("comb_simple", 0.58),
            ("comb_complex", 0.65),
            ("arith_mux", 0.76),
            ("seq", 0.86),
            ("clk", 0.90),
        ]:
            canvas.draw_rects(def_data.cells_by_class[cls], rrl.CELL_COLORS[cls], alpha=alpha, min_px=1)

        for net in ("VPWR", "VGND"):
            r_m1 = def_data.pdn_rects.get((net, "met1"))
            if r_m1 is not None:
                canvas.draw_rects(r_m1, rrl.PDN_COLORS[(net, "met1")], alpha=0.22, min_px=1)

        for lyr, alpha, mpx in [
            ("li1",  0.34, 1),
            ("met1", 0.56, 1),
            ("met2", 0.68, 1),
            ("met3", 0.78, 2),
            ("met4", 0.84, 2),
            ("met5", 0.82, 2),
        ]:
            wr = def_data.wire_rects.get(lyr)
            if wr is not None and wr.shape[0] > 0:
                canvas.draw_rects(wr, rrl.METAL_COLORS[lyr], alpha=alpha, min_px=mpx)

        for lyr, alpha, mpx in [("met4", 0.42, 3), ("met5", 0.48, 3)]:
            for net in ("VPWR", "VGND"):
                pr = def_data.pdn_rects.get((net, lyr))
                if pr is not None:
                    canvas.draw_rects(pr, rrl.PDN_COLORS[(net, lyr)], alpha=alpha, min_px=mpx)

        fig = plt.figure(figsize=(13.2, 10.6), dpi=200, facecolor=rrl.BG_FIG)
        gs = fig.add_gridspec(1, 2, width_ratios=[4.2, 1.4], wspace=0.06, left=0.065, right=0.98, top=0.90, bottom=0.065)
        ax = fig.add_subplot(gs[0])
        ax_side = fig.add_subplot(gs[1])
        ax_side.set_facecolor(rrl.BG_FIG)
        ax_side.axis("off")

        ax.imshow(
            canvas.to_uint8(),
            origin="lower",
            extent=[def_data.die_x0, def_data.die_x1, def_data.die_y0, def_data.die_y1],
            interpolation="nearest",
            zorder=5,
        )
        rrl.style_axes(ax, def_data.die_x0, def_data.die_y0, def_data.die_x1, def_data.die_y1)
        if def_data.macros:
            rrl.draw_sram_overlays(ax, def_data.macros, lef_macros, show_size=True)
        if def_data.pins:
            ax.scatter(
                [p[2] for p in def_data.pins],
                [p[3] for p in def_data.pins],
                s=8,
                c="#38bdf8",
                edgecolors="#0b1120",
                linewidths=0.25,
                marker="s",
                zorder=32,
            )

        w_um = def_data.die_x1 - def_data.die_x0
        h_um = def_data.die_y1 - def_data.die_y0
        sb_len = 500.0 if w_um >= 2000 else (200.0 if w_um >= 800 else (100.0 if w_um >= 300 else 50.0))
        rrl.add_scale_bar(ax, def_data.die_x0, def_data.die_y0, def_data.die_x1, def_data.die_y1, sb_len)

        active_std = sum(def_data.stats.get(f"comp_{c}", 0) for c in ("seq", "clk", "arith_mux", "comb_complex", "comb_simple"))
        wire_total = sum(def_data.stats.get(f"wire_{l}", 0) for l in ("li1", "met1", "met2", "met3", "met4", "met5"))
        drvs = pnr_info.get("openroad_drt_drvs")
        signoff = pnr_info.get("signoff") or {}
        mdrc = signoff.get("magic_drc_total")
        lvs = signoff.get("lvs_status")
        signoff_str = (
            f"DRV={drvs} · Magic DRC={mdrc} · LVS={lvs}"
            if (mdrc is not None and lvs is not None)
            else f"OpenROAD DRT DRV={drvs}"
        )

        fig.suptitle(
            f"CoreKernel-O2 SKY130A Hardened Macro Layout — {top} ({w_um:.1f} × {h_um:.1f} µm)",
            color=rrl.TEXT_MAIN,
            fontsize=14.0,
            fontweight="bold",
            y=0.965,
        )
        fig.text(
            0.5,
            0.926,
            f"SKY130A 130 nm ({prof.lib_name})  ·  5-Stage .odb Checkpointed Flow  ·  {active_std:,} Active Cells · {wire_total:,} Wire Segs  ·  {signoff_str}",
            color=rrl.TEXT_SUB,
            fontsize=9.3,
            ha="center",
        )

        seq_cnt = def_data.stats.get("comp_seq", 0)
        clk_cnt = def_data.stats.get("comp_clk", 0)
        legend_items = [
            ("Standard Cells", None),
            (f"Mux / XOR / Arith ({def_data.stats.get('comp_arith_mux', 0):,})", rrl.CELL_COLORS["arith_mux"]),
            (f"Complex AOI/OAI ({def_data.stats.get('comp_comb_complex', 0):,})", rrl.CELL_COLORS["comb_complex"]),
            (f"Simple Gates ({def_data.stats.get('comp_comb_simple', 0):,})", rrl.CELL_COLORS["comb_simple"]),
        ]
        if seq_cnt > 0:
            legend_items.append((f"Sequential FFs ({seq_cnt:,})", rrl.CELL_COLORS["seq"]))
        if clk_cnt > 0:
            legend_items.append((f"Clk / Delay Bufs ({clk_cnt:,})", rrl.CELL_COLORS["clk"]))
        legend_items += [
            (f"Tap / Decap / Fill ({def_data.stats.get('comp_filler', 0):,})", rrl.CELL_COLORS["filler"]),
            ("Routed Metal & PDN", None),
            (f"met1 Signal ({def_data.stats.get('wire_met1', 0):,})", rrl.METAL_COLORS["met1"]),
            (f"met2 Signal ({def_data.stats.get('wire_met2', 0):,})", rrl.METAL_COLORS["met2"]),
            (f"met3 Signal ({def_data.stats.get('wire_met3', 0):,})", rrl.METAL_COLORS["met3"]),
            (f"met4 Signal + PDN ({def_data.stats.get('wire_met4', 0):,})", rrl.METAL_COLORS["met4"]),
            (f"met5 Signal + PDN ({def_data.stats.get('wire_met5', 0):,})", rrl.METAL_COLORS["met5"]),
            (f"Macro I/O Pins ({len(def_data.pins)})", (0.22, 0.74, 0.97)),
        ]
        fmax = pnr_info.get("post_drt_ss_fmax_mhz")
        util = pnr_info.get("utilization_pct")
        hme = pnr_info.get("hardened_macro_export") or {}
        stats_rows = [
            ("Die Size", f"{w_um:.1f} × {h_um:.1f} µm"),
            ("Die Area", f"{w_um * h_um / 1e6:.4f} mm²"),
            ("Active Cells", f"{active_std:,}"),
            ("Utilization", f"{util:.1f}%" if util is not None else "N/A"),
            ("Routed Segs", f"{wire_total:,}"),
            ("Post-DRT SS", f"{fmax:.1f} MHz" if fmax else "N/A"),
            ("OpenROAD DRT", "0 DRV CLEAN" if drvs == 0 else str(drvs)),
            ("Magic drc(full)", "0 DRC CLEAN" if mdrc == 0 else (str(mdrc) if mdrc is not None else "Skipped")),
            ("Netgen LVS", str(lvs) if lvs else "Skipped"),
            ("Macro LEF/LIB", "VERIFIED PASS" if hme.get("openroad_readback_ok") else "Exported"),
        ]
        rrl._draw_side_panel(ax_side, legend_items, stats_title="HARDENED MACRO SIGNOFF", stats_rows=stats_rows)

        png_out.parent.mkdir(parents=True, exist_ok=True)
        fig.savefig(png_out, facecolor=rrl.BG_FIG, dpi=200)
        plt.close(fig)
        return

    # Minimal multi-line DEF fallback if scripts/render_real_layout.py is unavailable
    die_w = pnr_info.get("die_w_um") or 200.0
    die_h = pnr_info.get("die_h_um") or 200.0
    fig, ax = plt.subplots(figsize=(8.5, 7.5), dpi=180)
    ax.set_facecolor("#0f172a")
    ax.add_patch(Rectangle((0, 0), die_w, die_h, facecolor="#1e293b", edgecolor="#38bdf8", linewidth=2.0))

    xs, ys = [], []
    if def_path.exists():
        text = def_path.read_text(errors="replace")
        comp_m = re.search(r"COMPONENTS\s+\d+\s*;(.*?)END COMPONENTS", text, re.S)
        if comp_m:
            for m in re.finditer(
                rf"-\s+\S+\s+{re.escape(prof.prefix)}(?!fill_|decap_|tap)\S+[^;]*?\+\s+(?:PLACED|FIXED)\s+\(\s*(\d+)\s+(\d+)\s*\)",
                comp_m.group(1),
                re.S,
            ):
                xs.append(int(m.group(1)) / 1000.0)
                ys.append(int(m.group(2)) / 1000.0)
    if xs:
        stride = max(1, len(xs) // 40000)
        sz = 4.0 if len(xs) < 2000 else (1.2 if len(xs) < 15000 else 0.4)
        ax.scatter(xs[::stride], ys[::stride], s=sz, c="#34d399", alpha=0.65, linewidths=0, label=f"{prof.lib_name} StdCells")
    ax.set_xlim(-die_w * 0.05, die_w * 1.05)
    ax.set_ylim(-die_h * 0.05, die_h * 1.05)
    ax.set_aspect("equal")
    png_out.parent.mkdir(parents=True, exist_ok=True)
    fig.patch.set_facecolor("#0f172a")
    fig.savefig(png_out, bbox_inches="tight")
    plt.close(fig)


def run_magic_drc_lvs(
    top: str,
    work: Path,
    routed_def: Path,
    routed_pg_v: Path,
    extra_lefs: list[Path],
    extra_spices: list[Path],
    sc_lib: str | ScLibProfile | None = None,
) -> dict[str, Any]:
    prof = get_sc_profile(sc_lib)
    gds_out = work / f"{top}.gds"
    lvs_spice = work / f"{top}_lvs.spice"
    for old_ext in work.glob("*.ext"):
        old_ext.unlink()
    mag_file = work / f"{top}.mag"
    if mag_file.exists():
        mag_file.unlink()

    extra_mag_dirs: list[Path] = []
    if prof.sc_mag_dir is not None and prof.sc_mag_dir.is_dir():
        extra_mag_dirs.append(prof.sc_mag_dir)
    extra_lef_only: list[Path] = []
    for p in extra_lefs:
        cand_mag = p.parent.parent / "mag"
        if cand_mag.is_dir():
            extra_mag_dirs.append(cand_mag)
        else:
            extra_lef_only.append(p)
    extra_addpath_cmds = "\n".join(f"addpath {d}" for d in extra_mag_dirs)
    extra_lef_cmds = "\n".join(f"lef read {p}" for p in extra_lef_only)
    tcl = work / "06_magic_drc.tcl"
    tcl.write_text(f"""
drc off
addpath {SRAM_REF}/maglef
{extra_addpath_cmds}
lef read {prof.tlef}
{extra_lef_cmds}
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
    p_drc, dt_drc = run_cmd(
        [str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl)],
        work,
        work / "06_magic_drc.log",
        timeout=600,
    )
    m = re.search(r"Total DRC errors found:\s*(\d+)", p_drc.stdout + p_drc.stderr)
    drc_cnt = int(m.group(1)) if m else -1

    tcl_ext = work / "06b_magic_ext.tcl"
    tcl_ext.write_text(f"""
drc off
addpath {SRAM_REF}/maglef
{extra_addpath_cmds}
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
    _, dt_ext = run_cmd(
        [str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(tcl_ext)],
        work,
        work / "06b_magic_ext.log",
        timeout=600,
    )

    # Bind unused conb_1 HI/LO pins for 1:1 Netgen LVS match
    text = routed_pg_v.read_text()
    cnt = [0]
    wires: list[str] = []

    def fix_conb(mo: re.Match[str]) -> str:
        b = mo.group(0)
        if ".HI(" not in b:
            w = f"_lvs_hi_{cnt[0]}"
            cnt[0] += 1
            wires.append(w)
            b = b.replace("(.VGND", f"(.HI({w}),\n    .VGND", 1) if "(.VGND" in b else b.replace("(", f"(.HI({w}),\n    ", 1)
        if ".LO(" not in b:
            w = f"_lvs_lo_{cnt[0]}"
            cnt[0] += 1
            wires.append(w)
            b = b.replace("(.VGND", f"(.LO({w}),\n    .VGND", 1) if "(.VGND" in b else b.replace("(", f"(.LO({w}),\n    ", 1)
        return b

    fixed = re.sub(rf"{re.escape(prof.conb_cell)}\s+\S+\s*\([^;]+\);", fix_conb, text)
    if wires:
        wire_decl = "".join(f" wire {w};\n" for w in wires)
        m_first = re.search(rf"^\s*{re.escape(prof.prefix)}", fixed, re.M)
        if m_first:
            fixed = fixed[: m_first.start()] + wire_decl + fixed[m_first.start() :]
    pg_lvs = work / f"{top}_pg_lvs.v"
    pg_lvs.write_text(fixed)

    # Include OpenRAM SPICE if referenced in netlist, plus any --extra-spice
    ref_spices = [prof.sc_spice]
    if "sky130_sram_2kbyte_1rw1r_32x512_8" in fixed and SRAM2K_SPICE.is_file():
        ref_spices.append(SRAM2K_SPICE)
    if "sky130_sram_1kbyte_1rw1r_32x256_8" in fixed and SRAM1K_SPICE.is_file():
        ref_spices.append(SRAM1K_SPICE)
    ref_spices.extend(extra_spices)

    lvs_rpt = work / "07_netgen_lvs.rpt"
    ng_base = Path.home() / ".local/eda/netgen/usr/lib/netgen"
    ng_exec = ng_base / "tcl/netgenexec"
    ng_tcl = ng_base / "tcl/netgen.tcl"
    if ng_exec.is_file() and ng_tcl.is_file():
        shim = work / "_netgen_local.tcl"
        shim.write_text(
            ng_tcl.read_text().replace(
                "load /usr/lib/netgen/tcl/tclnetgen.so",
                f"load {ng_base}/tcl/tclnetgen.so",
            )
        )
        spice_reads = [f"set c2 [readnet spice {ref_spices[0]}]"] + [
            f"readnet spice {sp} $c2" for sp in ref_spices[1:]
        ]
        lvs_tcl = work / "07_netgen.tcl"
        lvs_tcl.write_text(
            f"""
set argv {{}}
set argc 0
source {shim}
set c1 [readnet spice {lvs_spice}]
"""
            + "\n".join(spice_reads)
            + f"""
readnet verilog {pg_lvs} $c2
lvs [list $c1 {top}] [list $c2 {top}] {NETGEN_SETUP} {lvs_rpt}
quit
"""
        )
        _, dt_lvs = run_cmd([str(ng_exec), str(lvs_tcl)], work, work / "07_netgen_stdout.log", timeout=600, check=False)
    else:
        spice_reads = [f"readnet spice {sp} 2" for sp in ref_spices]
        lvs_tcl = work / "07_netgen.tcl"
        lvs_tcl.write_text(
            f"readnet spice {lvs_spice} 1\n"
            + "\n".join(spice_reads)
            + f"\nreadnet verilog {pg_lvs} 2\nlvs {{1 {top}}} {{2 {top}}} {NETGEN_SETUP} {lvs_rpt}\nquit\n"
        )
        _, dt_lvs = run_cmd([str(NETGEN), "-batch", "source", str(lvs_tcl)], work, work / "07_netgen_stdout.log", timeout=600, check=False)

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
        "gds_exists": gds_out.is_file() and gds_out.stat().st_size > 0,
        "gds_bytes": gds_out.stat().st_size if gds_out.is_file() else 0,
        "magic_drc_wall_s": round(dt_drc, 2),
        "magic_ext_wall_s": round(dt_ext, 2),
        "netgen_lvs_wall_s": round(dt_lvs, 2),
    }


def _parse_3corner_tag(log: str, tag: str) -> dict[str, Any]:
    def pval(k: str) -> float | None:
        m = re.search(rf"^{re.escape(tag)}_{k}:\s*([-+]?[0-9.eE+-]+)", log, re.M)
        return _norm_ns(m.group(1)) if m else None

    def pflt(k: str) -> float | None:
        m = re.search(rf"^{re.escape(tag)}_{k}:\s*([-+]?[0-9.eE+-]+)", log, re.M)
        return round(float(m.group(1)), 2) if m else None

    return {
        "ss_wns_ns": pval("SS_WNS"),
        "ss_tns_ns": pval("SS_TNS"),
        "ss_fmax_mhz": pflt("SS_FMAX_MHZ"),
        "tt_wns_ns": pval("TT_WNS"),
        "tt_tns_ns": pval("TT_TNS"),
        "tt_fmax_mhz": pflt("TT_FMAX_MHZ"),
        "ff_hold_wns_ns": pval("FF_HOLD_WNS"),
    }


def _parse_purge_summary(log: str) -> dict[str, int] | None:
    m = re.search(r"^PURGE_DANGLING_SUMMARY:\s*cells=(\d+)\s+empty_nets=(\d+)", log, re.M)
    if not m:
        return None
    return {
        "dangling_cells_removed": int(m.group(1)),
        "empty_nets_removed": int(m.group(2)),
    }


def run_checkpointed_pnr(
    top: str,
    work: Path,
    synth_v: Path,
    period_ns: float,
    from_stage: str,
    to_stage: str,
    die_area: tuple[float, float, float, float] | None,
    util: float,
    incremental_place: bool,
    threads: int,
    signoff: bool,
    extra_lefs: list[Path],
    extra_lib_tt: list[Path],
    extra_lib_ss: list[Path],
    extra_lib_ff: list[Path],
    extra_spices: list[Path],
    sc_lib: str | ScLibProfile = "hd",
    floorplan: str = "plan_c",
    timing_driven: bool = True,
    synth_info: dict[str, Any] | None = None,
    purge_dangling_outputs: bool = True,
    purge_dangling_max_passes: int = 6,
) -> dict[str, Any]:
    """Run 5-stage .odb checkpointed P&R flow with resumable stage boundaries and hardened macro export."""
    prof = get_sc_profile(sc_lib)
    idx_from = STAGES.index(from_stage)
    idx_to = STAGES.index(to_stage)
    if idx_from > idx_to:
        raise ValueError(f"--from-stage ({from_stage}) cannot come after --to-stage ({to_stage})")

    work.mkdir(parents=True, exist_ok=True)
    has_clk, has_rst = detect_top_ports(synth_v, top)
    has_jtag_tck, has_jtag_trst = detect_jtag_ports(synth_v, top)
    sdc_pre = work / f"{top}_pnr_prects.sdc"
    sdc_post = work / f"{top}_pnr_postcts.sdc"
    write_sdc(
        sdc_pre, period_ns, has_clk=has_clk, has_rst=has_rst, post_route=False, sc_lib=prof,
        has_jtag_tck=has_jtag_tck, has_jtag_trst=has_jtag_trst,
    )
    write_sdc(
        sdc_post, period_ns, has_clk=has_clk, has_rst=has_rst, post_route=True, sc_lib=prof,
        has_jtag_tck=has_jtag_tck, has_jtag_trst=has_jtag_trst,
    )

    # Patch OpenRAM max_transition (0.04 -> 0.50 ns) into work/ copies for OpenROAD PnR/STA
    sram2k_patched = build_patched_sram_lib(SRAM2K_LIB, work / "sram2k_patched.lib")
    sram1k_patched = build_patched_sram_lib(SRAM1K_LIB, work / "sram1k_patched.lib")

    stage_timings: dict[str, float] = {}
    macros_placed: list[dict[str, Any]] = []
    macro_meta_file = work / "01_fp_macros.json"
    fp_meta: dict[str, Any] = {}
    place_meta: dict[str, Any] = {}
    cts_meta: dict[str, Any] = {}
    grt_meta: dict[str, Any] = {}

    # Detect 8-macro CPU for dynamic Plan C default die sizing when --die is not specified
    if die_area is None and floorplan == "plan_c":
        n2k = synth_info.get("sram_2kb_macros", 0) if synth_info else 0
        n1k = synth_info.get("sram_1kb_macros", 0) if synth_info else 0
        if synth_info is None and synth_v.is_file():
            vtxt = synth_v.read_text()
            n2k = len(re.findall(r"\bsky130_sram_2kbyte_1rw1r_32x512_8\s+", vtxt))
            n1k = len(re.findall(r"\bsky130_sram_1kbyte_1rw1r_32x256_8\s+", vtxt))
        if (n2k == 4 and n1k == 4) or (n2k == 6 and n1k == 4):
            std_area = float(synth_info.get("synth_stdcell_area_um2", 0.0)) if synth_info else 0.0
            die_area = _compute_plan_c_die(std_area, sram_2kb=n2k, sram_1kb=n1k, sc_lib=prof)
            print(
                f"  [plan_c] Dynamic default die for {prof.name} ({n2k}x2KB+{n1k}x1KB, std_area={std_area/1e6:.3f} mm2): "
                f"{die_area[2]:.0f} x {die_area[3]:.0f} um ({die_area[2]*die_area[3]/1e6:.3f} mm2)",
                flush=True,
            )

    # ------------------------------------------------------------------
    # Stage 1: fp -> 01_fp_pdn.odb
    # ------------------------------------------------------------------
    if idx_from <= 0 <= idx_to:
        odb_out = work / STAGE_ODB["fp"]
        if die_area:
            x0, y0, x1, y1 = die_area
            fp_cmd = (
                f"initialize_floorplan -die_area {{{x0} {y0} {x1} {y1}}} "
                f"-core_area {{{x0+15} {y0+15} {x1-15} {y1-15}}} -site {prof.site}"
            )
        else:
            fp_cmd = f"initialize_floorplan -utilization {util:.1f} -aspect_ratio 1.0 -core_space 15.0 -site {prof.site}"

        sx_p = prof.macro_snap_x_pitch_um
        sx_o = prof.macro_snap_x_offset_um
        sy_p = prof.macro_snap_y_pitch_um
        sy_o = prof.macro_snap_y_offset_um
        use_plan_c_flag = 1 if floorplan == "plan_c" else 0

        tcl = work / "01_stage_fp.tcl"
        tcl.write_text(f"""
{_tcl_load_lefs(extra_lefs, sc_lib=prof)}
{_tcl_load_libs(extra_lib_tt, extra_lib_ss, extra_lib_ff, sc_lib=prof, sram2k_lib=sram2k_patched, sram1k_lib=sram1k_patched)}
read_verilog {synth_v}
link_design {top}
{_tcl_common_post_db(sdc_pre, has_clk=has_clk, propagated_clk=False, include_routing_layers=False, sc_lib=prof)}

{fp_cmd}

{_tcl_make_tracks(prof)}

set db [ord::get_db]
set blk [[$db getChip] getBlock]
set dbu [expr {{double([$blk getDbUnitsPerMicron])}}]
set die [$blk getDieArea]
set die_w [expr {{([$die xMax] - [$die xMin]) / $dbu}}]
set die_h [expr {{([$die yMax] - [$die yMin]) / $dbu}}]
set core [$blk getCoreArea]
set cx0 [expr {{[$core xMin] / $dbu}}]
set cy0 [expr {{[$core yMin] / $dbu}}]
set cx1 [expr {{[$core xMax] / $dbu}}]
set cy1 [expr {{[$core yMax] / $dbu}}]
puts [format "DIE_UM: %.3f %.3f %.3f" $die_w $die_h [expr {{$die_w * $die_h}}]]
puts [format "CORE_UM: %.3f %.3f %.3f %.3f" $cx0 $cy0 $cx1 $cy1]

proc pdn_min_dist {{coord_um size_um core_origin_um site_h_um is_y}} {{
  # PDN stripes (met4/met5): pitch=50.0 (alternating every 25.0um), width=1.60,
  # measured from core_origin - 0.24 (met1 rail bottom) for Y or core_origin for X.
  set base [expr {{$is_y ? ($core_origin_um + 11.76) : ($core_origin_um + 12.00)}}]
  set halo 12.0
  set edges [list [expr {{$coord_um - $halo}}] [expr {{$coord_um + 1.36}}] [expr {{$coord_um + 4.76}}] [expr {{$coord_um + $size_um - 4.76}}] [expr {{$coord_um + $size_um - 1.36}}] [expr {{$coord_um + $size_um + $halo}}]]
  if {{$is_y && $site_h_um > 0.0}} {{
    # Also keep the first/last stdcell met1 power rails flanking the macro halo clear of met5 stripes
    set r_bot [expr {{ceil(($coord_um - $halo - $core_origin_um) / $site_h_um) * $site_h_um + $core_origin_um}}]
    set r_top [expr {{floor(($coord_um + $size_um + $halo - $core_origin_um) / $site_h_um) * $site_h_um + $core_origin_um}}]
    lappend edges [expr {{$r_bot - 0.24}}] [expr {{$r_bot + $site_h_um - 0.24}}] [expr {{$r_top + 0.24}}] [expr {{$r_top - $site_h_um + 0.24}}]
  }}
  set best 99.0
  foreach e $edges {{
    set rem [expr {{fmod($e - $base, 25.0)}}]
    if {{$rem < 0.0}} {{ set rem [expr {{$rem + 25.0}}] }}
    set d [expr {{$rem < (25.0 - $rem) ? $rem : (25.0 - $rem)}}]
    if {{$d < $best}} {{ set best $d }}
  }}
  return $best
}}
proc find_pdn_safe_coord {{target_um size_um core_origin_um pitch_um off_um min_um max_um site_h_um is_y}} {{
  set k0 [expr {{int(round(($target_um - $off_um) / $pitch_um))}}]
  set max_steps [expr {{int(ceil(18.0 / $pitch_um))}}]
  set best_c [expr {{$k0 * $pitch_um + $off_um}}]
  set best_score -1e9
  for {{set dk [expr {{-$max_steps}}]}} {{$dk <= $max_steps}} {{incr dk}} {{
    set cand [expr {{($k0 + $dk) * $pitch_um + $off_um}}]
    if {{$cand < $min_um || ($cand + $size_um) > $max_um}} continue
    set md [pdn_min_dist $cand $size_um $core_origin_um $site_h_um $is_y]
    set delta [expr {{abs($cand - $target_um)}}]
    if {{$md >= 1.8}} {{
      set score [expr {{1000.0 + $md * 5.0 - $delta * 2.0}}]
    }} else {{
      set score [expr {{$md * 100.0 - $delta}}]
    }}
    if {{$score > $best_score}} {{
      set best_score $score
      set best_c $cand
    }}
  }}
  return $best_c
}}
proc cmp_inst {{a b}} {{ return [string compare [$a getName] [$b getName]] }}
proc place_macro_exact {{m x_um y_um orient dbu}} {{
  set master [$m getMaster]
  set mw [expr {{[$master getWidth] / $dbu}}]
  set mh [expr {{[$master getHeight] / $dbu}}]
  set px [expr {{int(round($x_um * $dbu))}}]
  set py [expr {{int(round($y_um * $dbu))}}]
  $m setOrient $orient
  $m setLocation $px $py
  $m setPlacementStatus FIRM
  puts [format "PLACED_MACRO: %s (%s) at (%.1f, %.1f) orient=%s size (%.1f x %.1f)" [$m getName] [$master getName] [expr {{$px/$dbu}}] [expr {{$py/$dbu}}] $orient $mw $mh]
}}

set macros {{}}
set ic_macros {{}}
set dc_macros {{}}
set ftb_macros {{}}
set tage_macros {{}}
foreach inst [$blk getInsts] {{
  if {{[[$inst getMaster] getType] eq "BLOCK"}} {{
    lappend macros $inst
    set nm [$inst getName]
    if {{[string match -nocase "*icache*" $nm]}} {{
      lappend ic_macros $inst
    }} elseif {{[string match -nocase "*dcache*" $nm]}} {{
      lappend dc_macros $inst
    }} elseif {{[string match -nocase "*ftb*" $nm]}} {{
      lappend ftb_macros $inst
    }} else {{
      lappend tage_macros $inst
    }}
  }}
}}
set n_mac [llength $macros]
puts "HARD_MACROS_FOUND: $n_mac"

set use_plan_c [expr {{{use_plan_c_flag} && (($n_mac == 8 && [llength $ftb_macros] == 0) || ($n_mac == 10 && [llength $ftb_macros] == 2)) && [llength $ic_macros] == 2 && [llength $dc_macros] == 2 && [llength $tage_macros] == 4}}]
puts "FLOORPLAN_MODE: [expr {{$use_plan_c ? "plan_c" : "auto"}}]"

if {{$use_plan_c}} {{
  set ic_sorted   [lsort -command cmp_inst $ic_macros]
  set dc_sorted   [lsort -command cmp_inst $dc_macros]
  set ftb_sorted  [lsort -command cmp_inst $ftb_macros]
  set tage_sorted [lsort -command cmp_inst $tage_macros]

  set mw_2k [expr {{[[[lindex $ic_sorted 0] getMaster] getWidth] / $dbu}}]
  set mh_2k [expr {{[[[lindex $ic_sorted 0] getMaster] getHeight] / $dbu}}]
  set mw_1k [expr {{[[[lindex $tage_sorted 0] getMaster] getWidth] / $dbu}}]
  set mh_1k [expr {{[[[lindex $tage_sorted 0] getMaster] getHeight] / $dbu}}]

  # 1. SW Face-to-Face Vertical I$ Way 0 (MX) & Way 1 (R0)
  set x_sw  [find_pdn_safe_coord [expr {{$cx0 + 30.0}}] $mw_2k $cx0 {sx_p} {sx_o} [expr {{$cx0 + 18.0}}] [expr {{$cx1 - 18.0}}] 0.0 0]
  set y_c0  [find_pdn_safe_coord [expr {{$cy0 + 46.0}}] $mh_2k $cy0 {sy_p} {sy_o} [expr {{$cy0 + 24.0}}] [expr {{$cy1 - 24.0}}] {prof.site_h_um} 1]
  set y_c1  [find_pdn_safe_coord [expr {{$y_c0 + 500.0}}] $mh_2k $cy0 {sy_p} {sy_o} [expr {{$y_c0 + $mh_2k + 65.0}}] [expr {{$cy1 - 24.0}}] {prof.site_h_um} 1]
  place_macro_exact [lindex $ic_sorted 0] $x_sw $y_c0 MX $dbu
  place_macro_exact [lindex $ic_sorted 1] $x_sw $y_c1 R0 $dbu

  # 2. SE Face-to-Face Vertical D$ Way 0 (R180) & Way 1 (MY) scaled cleanly to die_w
  set x_se  [find_pdn_safe_coord [expr {{$cx1 - 30.0 - $mw_2k}}] $mw_2k $cx0 {sx_p} {sx_o} [expr {{$x_sw + $mw_2k + 400.0}}] [expr {{$cx1 - 18.0}}] 0.0 0]
  place_macro_exact [lindex $dc_sorted 0] $x_se $y_c0 R180 $dbu
  place_macro_exact [lindex $dc_sorted 1] $x_se $y_c1 MY   $dbu

  # 3. NW Compact 2x2 Mirrored TAGE T1..T4 (MY/R0) scaled cleanly to die_h
  set x_t0  [find_pdn_safe_coord [expr {{$cx0 + 30.0}}] $mw_1k $cx0 {sx_p} {sx_o} [expr {{$cx0 + 18.0}}] [expr {{$cx1 - 18.0}}] 0.0 0]
  set x_t1  [find_pdn_safe_coord [expr {{$x_t0 + $mw_1k + 65.0}}] $mw_1k $cx0 {sx_p} {sx_o} [expr {{$x_t0 + $mw_1k + 48.0}}] [expr {{$x_se - 400.0}}] 0.0 0]
  set y_t_top [find_pdn_safe_coord [expr {{$cy1 - 85.0 - $mh_1k}}] $mh_1k $cy0 {sy_p} {sy_o} [expr {{$y_c1 + $mh_2k + 550.0}}] [expr {{$cy1 - 24.0}}] {prof.site_h_um} 1]
  set y_t_bot [find_pdn_safe_coord [expr {{$y_t_top - 500.0}}] $mh_1k $cy0 {sy_p} {sy_o} [expr {{$y_c1 + $mh_2k + 300.0}}] [expr {{$y_t_top - $mh_1k - 60.0}}] {prof.site_h_um} 1]
  place_macro_exact [lindex $tage_sorted 0] $x_t0 $y_t_bot MY $dbu
  place_macro_exact [lindex $tage_sorted 1] $x_t1 $y_t_bot R0 $dbu
  place_macro_exact [lindex $tage_sorted 2] $x_t0 $y_t_top MY $dbu
  place_macro_exact [lindex $tage_sorted 3] $x_t1 $y_t_top R0 $dbu

  # 3B. Optional v1.4 North-Center Face-to-Face 2x2KB SRAM-FTB HI/LO right beside NW TAGE!
  #     OpenRAM 2KB pins sit on TOP(met4) + RIGHT(met3); R180 flips pins to BOTTOM + LEFT so
  #     ALL FTB pins face directly into NW TAGE (x_t1 R0 RIGHT edge) & the BPU/FTQ stdcell zone below!
  if {{[llength $ftb_sorted] == 2}} {{
    set x_ftb [find_pdn_safe_coord [expr {{$x_t1 + $mw_1k + 125.0}}] $mw_2k $cx0 {sx_p} {sx_o} [expr {{$x_t1 + $mw_1k + 80.0}}] [expr {{$cx1 - $mw_2k - 30.0}}] 0.0 0]
    set y_ftb_top [find_pdn_safe_coord [expr {{$cy1 - 85.0 - $mh_2k}}] $mh_2k $cy0 {sy_p} {sy_o} [expr {{$y_c1 + $mh_2k + 550.0}}] [expr {{$cy1 - 24.0}}] {prof.site_h_um} 1]
    set y_ftb_bot [find_pdn_safe_coord [expr {{$y_ftb_top - 510.0}}] $mh_2k $cy0 {sy_p} {sy_o} [expr {{$y_c1 + $mh_2k + 250.0}}] [expr {{$y_ftb_top - $mh_2k - 75.0}}] {prof.site_h_um} 1]
    place_macro_exact [lindex $ftb_sorted 0] $x_ftb $y_ftb_bot R180 $dbu
    place_macro_exact [lindex $ftb_sorted 1] $x_ftb $y_ftb_top R180 $dbu
  }}

  # 4. Domain-Aware IO Pin Placement (v1.2: imem on West edge near I$/FTQ; jtag/dft on NE top!)
  set imem_pins {{}}; set dmem_pins {{}}; set mmio_pins {{}}; set csr_pins {{}}; set clk_pins {{}}; set dft_pins {{}}
  foreach bt [$blk getBTerms] {{
    set bn [$bt getName]
    if {{[string match "imem_*" $bn]}} {{
      lappend imem_pins $bn
    }} elseif {{[string match "dmem_*" $bn]}} {{
      lappend dmem_pins $bn
    }} elseif {{[string match "mmio_*" $bn]}} {{
      lappend mmio_pins $bn
    }} elseif {{[string match "irq_*" $bn] || [string match "mtime_*" $bn]}} {{
      lappend csr_pins $bn
    }} elseif {{[string match "jtag_*" $bn] || [string match "mbist_*" $bn]}} {{
      lappend dft_pins $bn
    }} elseif {{$bn eq "clk_i" || $bn eq "rst_ni"}} {{
      lappend clk_pins $bn
    }}
  }}
  set dc_top  [expr {{$y_c1 + $mh_2k}}]
  if {{[llength $ftb_sorted] == 2}} {{
    # v1.4 10-Macro Plan C-10: place imem/dmem/clk/rst in 100% macro-free perimeter windows
    # so zero top-level bus/clock/reset wires detour over 683 um OpenRAM macros!
    set imem_lo [expr {{int($dc_top + 30.0)}}]
    set imem_hi [expr {{int($y_t_bot - 30.0)}}]
    set dmem_lo [expr {{int(max($x_sw + $mw_2k + 850.0, $x_se - 1150.0))}}]
    set dmem_hi [expr {{int($x_se - 25.0)}}]
    set mmio_lo [expr {{int($dc_top + 20.0)}}]
    set mmio_hi [expr {{int(min($die_h * 0.58, $dc_top + 750.0))}}]
    set csr_lo  [expr {{int($die_h * 0.62)}}]
    set csr_hi  [expr {{int($die_h - 100.0)}}]
    set clk_lo  [expr {{int($x_ftb + $mw_2k + 50.0)}}]
    set clk_hi  [expr {{int($x_ftb + $mw_2k + 350.0)}}]
    set dft_lo  [expr {{int($x_ftb + $mw_2k + 400.0)}}]
    set dft_hi  [expr {{int($die_w - 100.0)}}]
    if {{[llength $imem_pins] > 0}} {{ set_io_pin_constraint -pin_names $imem_pins -region "left:$imem_lo-$imem_hi" }}
  }} else {{
    set imem_hi [expr {{int(min(1050.0, $die_h - 40.0))}}]
    set dmem_lo [expr {{int(max(1200.0, $die_w - 1150.0))}}]
    set dmem_hi [expr {{int($die_w - 40.0)}}]
    set mmio_lo [expr {{int($dc_top + 10.0)}}]
    set mmio_hi [expr {{int(min($die_h * 0.58, $dc_top + 700.0))}}]
    set csr_lo  [expr {{int($die_h * 0.62)}}]
    set csr_hi  [expr {{int($die_h - 100.0)}}]
    set clk_lo  [expr {{int($die_w * 0.50 - 150.0)}}]
    set clk_hi  [expr {{int($die_w * 0.50 + 150.0)}}]
    set dft_lo  [expr {{int($die_w * 0.50 + 200.0)}}]
    set dft_hi  [expr {{int($die_w - 100.0)}}]
    if {{[llength $imem_pins] > 0}} {{ set_io_pin_constraint -pin_names $imem_pins -region "left:40-$imem_hi" }}
  }}
  if {{[llength $dmem_pins] > 0}} {{ set_io_pin_constraint -pin_names $dmem_pins -region "bottom:$dmem_lo-$dmem_hi" }}
  if {{[llength $mmio_pins] > 0}} {{ set_io_pin_constraint -pin_names $mmio_pins -region "right:$mmio_lo-$mmio_hi" }}
  if {{[llength $csr_pins]  > 0}} {{ set_io_pin_constraint -pin_names $csr_pins  -region "right:$csr_lo-$csr_hi" }}
  if {{[llength $clk_pins]  > 0}} {{ set_io_pin_constraint -pin_names $clk_pins  -region "top:$clk_lo-$clk_hi" }}
  if {{[llength $dft_pins]  > 0}} {{ set_io_pin_constraint -pin_names $dft_pins  -region "top:$dft_lo-$dft_hi" }}
}} elseif {{$n_mac > 0}} {{
  set left_y [expr {{$cy0 + 25.0}}]
  set right_y [expr {{$cy0 + 25.0}}]
  set idx 0
  foreach m [lsort -command cmp_inst $macros] {{
    set master [$m getMaster]
    set mw [expr {{[$master getWidth] / $dbu}}]
    set mh [expr {{[$master getHeight] / $dbu}}]
    if {{$idx % 2 == 0}} {{
      set px_u [find_pdn_safe_coord [expr {{$cx0 + 25.0}}] $mw $cx0 {sx_p} {sx_o} [expr {{$cx0 + 15.0}}] [expr {{$cx1 - 15.0}}] 0.0 0]
      set py_u [find_pdn_safe_coord $left_y $mh $cy0 {sy_p} {sy_o} [expr {{$cy0 + 15.0}}] [expr {{$cy1 - 15.0}}] {prof.site_h_um} 1]
      place_macro_exact $m $px_u $py_u R0 $dbu
      set left_y [expr {{$py_u + $mh + 40.0}}]
    }} else {{
      set px_u [find_pdn_safe_coord [expr {{$cx1 - 25.0 - $mw}}] $mw $cx0 {sx_p} {sx_o} [expr {{$cx0 + 15.0}}] [expr {{$cx1 - 15.0}}] 0.0 0]
      set py_u [find_pdn_safe_coord $right_y $mh $cy0 {sy_p} {sy_o} [expr {{$cy0 + 15.0}}] [expr {{$cy1 - 15.0}}] {prof.site_h_um} 1]
      place_macro_exact $m $px_u $py_u MY $dbu
      set right_y [expr {{$py_u + $mh + 40.0}}]
    }}
    incr idx
  }}
}}

place_pins -hor_layers met3 -ver_layers met2 -random

tapcell -distance 14 -halo_width_x 12.0 -halo_width_y 12.0 \\
  -tapcell_master {prof.tapcell_master} \\
  -endcap_master {prof.endcap_master}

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

if {{$use_plan_c && [llength $ftb_sorted] == 2}} {{
  # Hard placement blockages in narrow back-edge slivers behind peripheral SRAMs
  # to prevent stdcells from getting trapped behind 683 um macros and causing 8-9 mm routing detours.
  proc add_sliver_blockage {{blk x0_um y0_um x1_um y1_um dbu}} {{
    if {{$x1_um <= $x0_um + 1.0 || $y1_um <= $y0_um + 1.0}} return
    odb::dbBlockage_create $blk [expr {{int(round($x0_um * $dbu))}}] [expr {{int(round($y0_um * $dbu))}}] [expr {{int(round($x1_um * $dbu))}}] [expr {{int(round($y1_um * $dbu))}}]
    puts [format "SLIVER_BLOCKAGE: (%.1f, %.1f) - (%.1f, %.1f) um" $x0_um $y0_um $x1_um $y1_um]
  }}
  add_sliver_blockage $blk $cx0 [expr {{$y_c0 - 12.0}}] $x_sw [expr {{$y_c1 + $mh_2k + 12.0}}] $dbu
  add_sliver_blockage $blk $cx0 $cy0 [expr {{$x_sw + $mw_2k + 12.0}}] $y_c0 $dbu
  add_sliver_blockage $blk [expr {{$x_se + $mw_2k}}] [expr {{$y_c0 - 12.0}}] $cx1 [expr {{$y_c1 + $mh_2k + 12.0}}] $dbu
  add_sliver_blockage $blk [expr {{$x_se - 12.0}}] $cy0 $cx1 $y_c0 $dbu
  add_sliver_blockage $blk $cx0 [expr {{$y_t_bot - 12.0}}] $x_t0 $cy1 $dbu
  add_sliver_blockage $blk $cx0 [expr {{min($y_t_top + $mh_1k, $y_ftb_top + $mh_2k)}}] [expr {{$x_ftb + $mw_2k + 12.0}}] $cy1 $dbu
}}

write_db {odb_out}
""")
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "01_stage_fp.log",
            timeout=900,
        )
        stage_timings["fp_s"] = round(dt, 2)
        fp_log = proc.stdout + "\n" + proc.stderr
        m_list = re.findall(
            r"PLACED_MACRO:\s+(\S+)\s+\((\S+)\)\s+at\s+\(([0-9.]+),\s+([0-9.]+)\)\s+orient=(\S+)\s+size\s+\(([0-9.]+)\s+x\s+([0-9.]+)\)",
            proc.stdout,
        )
        macros_placed = [
            {"name": n, "master": m, "x": float(x), "y": float(y), "orient": o, "w": float(w), "h": float(h)}
            for n, m, x, y, o, w, h in m_list
        ]
        macro_meta_file.write_text(json.dumps(macros_placed, indent=2) + "\n")
        die_m = re.search(r"DIE_UM:\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)", fp_log)
        fpm_m = re.search(r"FLOORPLAN_MODE:\s+(\S+)", fp_log)
        pdn_0042 = len(re.findall(r"PDN-0042", fp_log))
        pdn_0040 = len(re.findall(r"PDN-0040", fp_log))
        fp_meta = {
            "floorplan_mode": fpm_m.group(1) if fpm_m else floorplan,
            "die_w_um": float(die_m.group(1)) if die_m else None,
            "die_h_um": float(die_m.group(2)) if die_m else None,
            "die_area_mm2": round(float(die_m.group(3)) / 1e6, 4) if die_m else None,
            "pdn_0042_warnings": pdn_0042,
            "pdn_0040_warnings": pdn_0040,
        }
        print(
            f"  [fp] mode={fp_meta['floorplan_mode']} die={fp_meta['die_w_um']}x{fp_meta['die_h_um']} um "
            f"({fp_meta['die_area_mm2']} mm2) macros={len(macros_placed)} PDN-0042={pdn_0042} PDN-0040={pdn_0040}",
            flush=True,
        )
    elif macro_meta_file.is_file():
        macros_placed = json.loads(macro_meta_file.read_text())

    # ------------------------------------------------------------------
    # Stage 2: place -> 02_placed.odb
    # ------------------------------------------------------------------
    if idx_from <= 1 <= idx_to:
        odb_in = work / STAGE_ODB["fp"]
        odb_out = work / STAGE_ODB["place"]
        td_flag = " -timing_driven" if timing_driven else ""
        if incremental_place and odb_out.is_file() and idx_from == 1:
            odb_in = odb_out
            gp_cmd = f"global_placement -incremental{td_flag} -density $gp_dens -pad_left 1 -pad_right 1"
        elif incremental_place:
            gp_cmd = (
                f"global_placement{td_flag} -density $gp_dens -pad_left 1 -pad_right 1\n"
                f"global_placement -incremental{td_flag} -density $gp_dens -pad_left 1 -pad_right 1"
            )
        else:
            gp_cmd = f"global_placement{td_flag} -density $gp_dens -pad_left 1 -pad_right 1"
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        site_w_dbu = prof.site_w_um * 1000.0
        place_purge_block = (
            _tcl_purge_dangling_signal_outputs(
                max_passes=purge_dangling_max_passes,
                legalize_if_changed=False,
            )
            if purge_dangling_outputs
            else ""
        )
        tcl = work / "02_stage_place.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_tt, extra_lib_ss, extra_lib_ff, sc_lib=prof, sram2k_lib=sram2k_patched, sram1k_lib=sram1k_patched)}
read_db {odb_in}
{_tcl_common_post_db(sdc_pre, has_clk=has_clk, propagated_clk=False, sc_lib=prof)}
{place_purge_block}

set db [ord::get_db]
set blk [[$db getChip] getBlock]
set n_mac 0
set std_area_pad 0.0
set fixed_area 0.0
set site_w {site_w_dbu:.1f}
foreach inst [$blk getInsts] {{
  set m [$inst getMaster]
  set iw [expr {{double([$m getWidth])}}]
  set ih [expr {{double([$m getHeight])}}]
  if {{[$m getType] eq "BLOCK"}} {{
    incr n_mac
    set fixed_area [expr {{$fixed_area + $iw * $ih}}]
  }} elseif {{[$inst isFixed]}} {{
    set fixed_area [expr {{$fixed_area + $iw * $ih}}]
  }} else {{
    set std_area_pad [expr {{$std_area_pad + ($iw + 2.0 * $site_w) * $ih}}]
  }}
}}
foreach blk_obj [$blk getBlockages] {{
  set bb [$blk_obj getBBox]
  set fixed_area [expr {{$fixed_area + double([$bb getDX]) * double([$bb getDY])}}]
}}
set core [$blk getCoreArea]
set core_area [expr {{double([$core dx]) * double([$core dy])}}]
set avail_area [expr {{max(1.0, $core_area - $fixed_area)}}]
set eff_util [expr {{$std_area_pad / $avail_area}}]
set base_dens [expr {{$n_mac >= 10 ? 0.52 : ($n_mac > 0 ? 0.58 : 0.65)}}]
set gp_dens [expr {{max($base_dens, min(0.92, $eff_util + 0.08))}}]
puts [format "AUTO_GP_DENSITY: eff_util=%.3f -> gp_dens=%.3f (macros=%d, site_w=%.0f)" $eff_util $gp_dens $n_mac $site_w]
if {{$n_mac >= 10}} {{
  global_placement{td_flag} -routability_driven -routability_max_inflation_iter 2 -routability_max_bloat_iter 1 -density $gp_dens -pad_left 1 -pad_right 1
}} else {{
  {gp_cmd}
}}
if {{[catch {{detailed_placement -max_displacement [list 400 250]}} _dpl_p1]}} {{
  detailed_placement -max_displacement [list 1500 1000]
}}
estimate_parasitics -placement
{_tcl_report_3corner_block("POST_PLACE", period_ns)}
repair_design -max_wire_length 4000
catch {{ repair_tie_fanout -separation 0 {prof.conb_cell}/HI }}
catch {{ repair_tie_fanout -separation 0 {prof.conb_cell}/LO }}
if {{[catch {{detailed_placement -max_displacement [list 800 500]}} _dpl_p2]}} {{
  detailed_placement -max_displacement [list 2000 1500]
}}
check_placement -verbose
estimate_parasitics -placement
{_tcl_report_3corner_block("POST_REPAIR", period_ns)}

write_db {odb_out}
puts "PLACE_SS_WNS: [sta::worst_slack -corner ss -max]"
""")
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "02_stage_place.log",
            timeout=5400,
        )
        stage_timings["place_s"] = round(dt, 2)
        place_meta = {
            "timing_driven": timing_driven,
            "post_place": _parse_3corner_tag(proc.stdout, "POST_PLACE"),
            "post_repair": _parse_3corner_tag(proc.stdout, "POST_REPAIR"),
        }

    # ------------------------------------------------------------------
    # Stage 3: cts -> 03_cts.odb
    # ------------------------------------------------------------------
    if idx_from <= 2 <= idx_to:
        odb_in = work / STAGE_ODB["place"]
        odb_out = work / STAGE_ODB["cts"]
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        clk_bufs_tcl = " ".join(prof.clk_buf_list)
        cts_block = f"""
# Ensure high-fanout internal reset tree (e.g. cpu_rst_n) is fully buffered before CTS
estimate_parasitics -placement
repair_design -max_wire_length 4000
if {{[catch {{detailed_placement -max_displacement [list 400 250]}} _dpl_rst]}} {{
  detailed_placement -max_displacement [list 1200 600]
}}
clock_tree_synthesis -root_buf {prof.clk_root_buf} \\
  -buf_list {{{clk_bufs_tcl}}} \\
  -wire_unit 40 -distance_between_buffers 300 -balance_levels \\
  -sink_clustering_enable -sink_clustering_size 30 -sink_clustering_max_diameter 60
read_sdc {sdc_post}
set_propagated_clock [get_clocks -quiet {{clk jtag_tck}}]
estimate_parasitics -placement
repair_clock_nets
detailed_placement
repair_timing -setup -slack_margin 0.15 -max_buffer_percent 20
repair_timing -hold  -slack_margin 0.05 -max_buffer_percent 60
""" if has_clk else """
puts "INFO_COMB_BLOCK: No clk_i port; skipping clock_tree_synthesis and running setup timing repair."
estimate_parasitics -placement
repair_timing -setup -slack_margin 0.10 -max_buffer_percent 15
"""

        cts_purge_block = (
            _tcl_purge_dangling_signal_outputs(
                max_passes=purge_dangling_max_passes,
                legalize_if_changed=False,
            )
            if purge_dangling_outputs
            else ""
        )

        tcl = work / "03_stage_cts.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_tt, extra_lib_ss, extra_lib_ff, sc_lib=prof, sram2k_lib=sram2k_patched, sram1k_lib=sram1k_patched)}
read_db {odb_in}
{_tcl_common_post_db(sdc_pre, has_clk=has_clk, propagated_clk=False, sc_lib=prof)}

{cts_block}
{cts_purge_block}
if {{[catch {{detailed_placement -max_displacement [list 800 500]}} _dpl_err]}} {{
  puts "INFO_DPL_RETRY: widening displacement after hold repair ($_dpl_err)"
  if {{[catch {{detailed_placement -max_displacement [list 2000 1500]}} _dpl_err2]}} {{
    puts "INFO_DPL_INCR_GP: running incremental global_placement ($_dpl_err2)"
    global_placement -incremental -density 0.65 -pad_left 1 -pad_right 1
    detailed_placement -max_displacement [list 2000 1500]
  }}
}}
check_placement -verbose
estimate_parasitics -placement
{_tcl_report_3corner_block("POST_CTS", period_ns)}

write_db {odb_out}
puts "CTS_SS_WNS: [sta::worst_slack -corner ss -max]"
puts "CTS_FF_HOLD_WNS: [sta::worst_slack -corner ff -min]"
""")
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "03_stage_cts.log",
            timeout=5400,
        )
        stage_timings["cts_s"] = round(dt, 2)
        cts_meta = _parse_3corner_tag(proc.stdout, "POST_CTS")
        cts_purge = _parse_purge_summary(proc.stdout)
        if cts_purge is not None:
            cts_meta["dangling_output_purge"] = cts_purge

    # ------------------------------------------------------------------
    # Stage 4: grt -> 04_grt.odb
    # ------------------------------------------------------------------
    if idx_from <= 3 <= idx_to:
        odb_in = work / STAGE_ODB["cts"]
        odb_out = work / STAGE_ODB["grt"]
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        fillers_tcl = " ".join(prof.filler_cells)
        grt_purge_block = (
            _tcl_purge_dangling_signal_outputs(
                max_passes=purge_dangling_max_passes,
                legalize_if_changed=True,
            )
            if purge_dangling_outputs
            else ""
        )
        grt_guides = work / "04_grt.guides"
        tcl = work / "04_stage_grt.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_tt, extra_lib_ss, extra_lib_ff, sc_lib=prof, sram2k_lib=sram2k_patched, sram1k_lib=sram1k_patched)}
read_db {odb_in}
{_tcl_common_post_db(sdc_post, has_clk=has_clk, propagated_clk=True, sc_lib=prof)}
{grt_purge_block}
# Run global_route BEFORE filler_placement to avoid 370k+ filler bloat in FastRoute (~8.5x lower RAM)
# Pass 1: Initial 3D GRT + real 3D RC timing repair (setup + hold)
global_route -guide_file {grt_guides} -congestion_iterations 40 -allow_congestion -verbose
estimate_parasitics -global_routing
{_tcl_report_3corner_block("POST_GRT_PASS1", period_ns)}
puts "=== POST_GRT_PASS1_TOP5_TT ==="
report_checks -corner tt -path_delay max -group_count 5 -format summary
repair_timing -setup -slack_margin 0.15 -max_buffer_percent 15
repair_timing -hold  -slack_margin 0.05 -max_buffer_percent 15
if {{[catch {{detailed_placement -max_displacement [list 400 250]}} _dpl_grt]}} {{
  detailed_placement -max_displacement [list 1200 600]
}}
check_placement -verbose
# Pass 2: Final 3D GRT after post-GRT timing repair (explicit -verbose for congestion/wirelength metrics)
global_route -guide_file {grt_guides} -congestion_iterations 40 -allow_congestion -verbose
estimate_parasitics -global_routing
{_tcl_report_3corner_block("POST_GRT", period_ns)}
puts "=== POST_GRT_TOP5_TT_SETUP ==="
report_checks -corner tt -path_delay max -group_count 5 -format summary
puts "=== POST_GRT_TOP3_FF_HOLD ==="
report_checks -corner ff -path_delay min -group_count 3 -format summary
set_power_activity -global -activity 0.12 -duty 0.5
puts "=== POST_GRT_POWER_TT_ACT_0.12 ==="
report_power -corner tt
puts "=== POST_GRT_PDN_CHECK ==="
catch {{ check_power_grid -net VPWR }}
catch {{ check_power_grid -net VGND }}

write_db {work / "04_grt_prefill.odb"}
filler_placement {{{fillers_tcl}}}
add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$|^vccd1$}} -power
add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$|^vssd1$}} -ground

write_db {odb_out}
puts "GRT_SS_WNS: [sta::worst_slack -corner ss -max]"
puts "GRT_FF_HOLD_WNS: [sta::worst_slack -corner ff -min]"
""")
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "04_stage_grt.log",
            timeout=5400,
        )
        stage_timings["grt_s"] = round(dt, 2)
        grt_meta = _parse_3corner_tag(proc.stdout, "POST_GRT")
        grt_purge = _parse_purge_summary(proc.stdout)
        if grt_purge is not None:
            grt_meta["dangling_output_purge"] = grt_purge

    # ------------------------------------------------------------------
    # Stage 5: drt -> 05_drt.odb + Hardened Macro Export + optional signoff
    # ------------------------------------------------------------------
    metrics: dict[str, Any] = {
        "target": top,
        "sc_lib": prof.name,
        "sc_lib_name": prof.lib_name,
        "floorplan": floorplan,
        "from_stage": from_stage,
        "to_stage": to_stage,
        "incremental_place": incremental_place,
        "timing_driven": timing_driven,
        "purge_dangling_outputs": purge_dangling_outputs,
        "threads": threads,
        "has_clock": has_clk,
        "stage_timings_s": stage_timings,
        "macros_placed": macros_placed,
        "checkpoints": {st: str((work / STAGE_ODB[st]).relative_to(REPO)) for st in STAGES if (work / STAGE_ODB[st]).is_file()},
        "checkpoints_exist": {st: (work / STAGE_ODB[st]).is_file() for st in STAGES},
    }
    if fp_meta:
        metrics["fp"] = fp_meta
    if place_meta:
        metrics["place"] = place_meta
    if cts_meta:
        metrics["cts"] = cts_meta
    if grt_meta:
        metrics["grt"] = grt_meta

    if idx_from <= 4 <= idx_to:
        odb_in = work / STAGE_ODB["grt"]
        odb_out = work / STAGE_ODB["drt"]
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        routed_def = work / f"{top}.def"
        routed_v = work / f"{top}.v"
        routed_pg_v = work / f"{top}_pg.v"
        routed_spef = work / f"{top}.spef"
        drc_rpt = work / "openroad_drt_drc.rpt"
        macro_lef = work / f"{top}.lef"
        macro_lib = work / f"{top}_ss.lib"
        extracted_arcs = work / f"{top}_timing_arcs.tsv"
        pg_rm_tcl = " ".join(prof.pg_remove_cells)

        rcx_rule = RCX_MAX if RCX_MAX.is_file() else RCX_NOM
        rcx_block = f"""
if {{[catch {{
  define_process_corner -ext_model_index 0 X
  extract_parasitics -ext_model_file {rcx_rule} -max_res 50 -coupling_threshold 0.1
  write_spef {routed_spef}
  read_spef {routed_spef}
  puts "POST_DRT_PARASITICS: openrcx_spef"
}} rcx_err]}} {{
  puts "POST_DRT_PARASITICS_FALLBACK: $rcx_err"
  estimate_parasitics -placement
}}
""" if rcx_rule.is_file() else """
estimate_parasitics -placement
puts "POST_DRT_PARASITICS: placement_wire_rc"
"""

        grt_guides = work / "04_grt.guides"
        guide_opt = f"-guide {grt_guides} " if grt_guides.is_file() else ""
        ant_pre_rpt = work / "antenna_post_drt_pre.rpt"
        ant_post_rpt = work / "antenna_post_drt.rpt"
        diode_cell = f"{prof.prefix}diode_2"
        top_drt_layer = "met4" if prof.name == "hs" else "met5"

        tcl = work / "05_stage_drt.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_tt, extra_lib_ss, extra_lib_ff, sc_lib=prof, sram2k_lib=sram2k_patched, sram1k_lib=sram1k_patched)}
read_db {odb_in}
{_tcl_common_post_db(sdc_post, has_clk=has_clk, propagated_clk=True, sc_lib=prof)}

detailed_route {guide_opt}-output_drc {drc_rpt} -bottom_routing_layer met1 -top_routing_layer {top_drt_layer} -droute_end_iter 20 -verbose 1

# Native Post-DRT antenna verification + crash-proof OpenDB diode ECO closure (avoids OpenROAD f12e2f47 grt::repair_antennas segfault)
set _ant_pre [check_antennas -report_file {ant_pre_rpt}]
puts "POST_DRT_ANTENNA_PRE: $_ant_pre"
if {{$_ant_pre > 0}} {{
  set _db [ord::get_db]
  set _blk [[$_db getChip] getBlock]
  set _dm [$_db findMaster {diode_cell}]
  if {{$_dm ne "NULL"}} {{
    foreach _inst [$_blk getInsts] {{
      set _mn [[$_inst getMaster] getName]
      if {{([string match "*__fill_*" $_mn] || [string match "*__decap_*" $_mn]) && ![$_inst isFixed]}} {{
        odb::dbInst_destroy $_inst
      }}
    }}
    set _fh [open "{ant_pre_rpt}" r]
    set _cn ""; set _ci ""; array set _seen {{}}; set _nins 0
    while {{[gets $_fh _ln] >= 0}} {{
      if {{[regexp {{^Net\\s*-\\s*(\\S+)}} $_ln -> _nn]}} {{ set _cn $_nn; set _ci "" }} \\
      elseif {{[regexp {{^\\s+(\\S+)\\s+\\((\\S+)\\)\\s+(\\S+)}} $_ln -> _in _mn _pn]}} {{ set _ci $_in }} \\
      elseif {{[string first "*" $_ln] >= 0 && [string first "PAR:" $_ln] >= 0}} {{
        set _k "${{_cn}}|${{_ci}}"
        if {{$_cn ne "" && $_ci ne "" && ![info exists _seen($_k)]}} {{
          set _seen($_k) 1
          set _net [$_blk findNet $_cn]; set _tgt [$_blk findInst $_ci]
          if {{$_net ne "NULL" && $_tgt ne "NULL"}} {{
            set _di [odb::dbInst_create $_blk $_dm "ANTENNA_DIODE_${{_nins}}"]
            set _loc [$_tgt getLocation]
            $_di setOrient [$_tgt getOrient]
            $_di setLocation [lindex $_loc 0] [lindex $_loc 1]
            $_di setPlacementStatus PLACED
            [$_di findITerm DIODE] connect $_net
            incr _nins
          }}
        }}
      }}
    }}
    close $_fh
    puts "POST_DRT_DIODES_INSERTED: $_nins"
    if {{$_nins > 0}} {{
      detailed_placement
      check_placement -verbose
      set _g2 "{work / '05_drt_ant.guides'}"
      global_route -guide_file $_g2 -congestion_iterations 40 -allow_congestion
      filler_placement {{{" ".join(prof.filler_cells)}}}
      add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$|^vccd1$}} -power
      add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$|^vssd1$}} -ground
      detailed_route -guide $_g2 -output_drc {drc_rpt} -bottom_routing_layer met1 -top_routing_layer {top_drt_layer} -droute_end_iter 20 -verbose 1
    }}
  }}
}}
set _ant_post [check_antennas -report_file {ant_post_rpt}]
puts "POST_DRT_ANTENNA_VIOLATIONS: $_ant_post"

# IMPORTANT: Save pristine routed DB / DEF / Verilog / Abstract LEF BEFORE OpenRCX
# (OpenRCX extract_parasitics mutates OpenDB wire geometry, e.g. splitting T-shapes / stripping RECT patches!)
write_db {odb_out}
write_def {routed_def}
write_verilog {routed_v}
write_verilog -include_pwr_gnd -remove_cells {{{pg_rm_tcl}}} {routed_pg_v}
write_abstract_lef {macro_lef}

# Now run post-route OpenRCX parasitic extraction + STA + Liberty timing model export
{rcx_block}

set has_native_wtm [expr {{[llength [info commands write_timing_model]] > 0}}]
puts "NATIVE_WRITE_TIMING_MODEL: $has_native_wtm"
if {{$has_native_wtm}} {{
  write_timing_model -corner ss {macro_lib}
}} else {{
  # Extract exact OpenSTA SS pin-to-pin timing arcs & pin capacitances for Liberty generation
  set fh [open "{extracted_arcs}" w]
  foreach p [all_inputs] {{
    set pn [get_name $p]
    set cap 0.005
    catch {{ set cap [expr {{[sta::port_capacitance $p ss max] * 1e12}}] }}
    if {{$cap <= 0.0 || $cap > 10.0}} {{ set cap 0.005 }}
    puts $fh "PORT\\t$pn\\tinput\\t[format %.6f $cap]"
  }}
  foreach p [all_outputs] {{
    set pn [get_name $p]
    puts $fh "PORT\\t$pn\\toutput\\t0.000000"
  }}
  set io_dly {0.0 if has_clk else min(0.50, period_ns * 0.10):.4g}
  set has_clk_port [expr {{[llength [get_ports -quiet clk_i]] > 0}}]
  if {{!$has_clk_port}} {{
    # Combinational macro: extract worst pin-to-pin arrival & slew for every output
    foreach op [all_outputs] {{
      set opn [get_name $op]
      set paths [find_timing_paths -to $op -corner ss -path_delay max -endpoint_count 1 -group_count 1]
      if {{[llength $paths] > 0}} {{
        set pe [lindex $paths 0]
        set arr_raw [$pe data_arrival_time]
        set arr_ns [expr {{abs($arr_raw) < 1e-6 ? $arr_raw * 1e9 : $arr_raw}}]
        set arr [expr {{$arr_ns - $io_dly}}]
        set slw 0.15
        catch {{
          set v [$pe vertex]
          set slw_raw [$v slew rise max]
          set slw [expr {{abs($slw_raw) < 1e-6 ? $slw_raw * 1e9 : $slw_raw}}]
        }}
        if {{$arr < 0.02}} {{ set arr 0.05 }}
        if {{$slw < 0.02}} {{ set slw 0.05 }}
        set sp_name ""
        catch {{
          set p_obj [$pe path]
          set plist [$p_obj pins]
          set sp_name [get_name [lindex $plist end]]
        }}
        if {{$sp_name eq ""}} {{
          set sp_name [get_name [lindex [all_inputs] 0]]
        }}
        puts $fh "ARC\\tcomb\\t$sp_name\\t$opn\\t[format %.4f $arr]\\t[format %.4f $slw]"
      }}
    }}
  }} else {{
    # Sequential macro: extract worst setup/hold on inputs & clk->Q on outputs
    foreach ip [all_inputs] {{
      set ipn [get_name $ip]
      if {{$ipn eq "clk_i" || $ipn eq "rst_ni"}} continue
      set paths [find_timing_paths -from $ip -corner ss -path_delay max -endpoint_count 1 -group_count 1]
      if {{[llength $paths] > 0}} {{
        set pe [lindex $paths 0]
        set arr_raw [$pe data_arrival_time]
        set arr_ns [expr {{abs($arr_raw) < 1e-6 ? $arr_raw * 1e9 : $arr_raw}}]
        set arr [expr {{$arr_ns - 1.20}}]
        if {{$arr < 0.05}} {{ set arr 0.15 }}
        puts $fh "ARC\\tsetup\\tclk_i\\t$ipn\\t[format %.4f $arr]\\t0.0500"
        puts $fh "ARC\\thold\\tclk_i\\t$ipn\\t0.0500\\t0.0500"
      }}
    }}
    foreach op [all_outputs] {{
      set opn [get_name $op]
      set paths [find_timing_paths -to $op -corner ss -path_delay max -endpoint_count 1 -group_count 1]
      if {{[llength $paths] > 0}} {{
        set pe [lindex $paths 0]
        set arr_raw [$pe data_arrival_time]
        set arr [expr {{abs($arr_raw) < 1e-6 ? $arr_raw * 1e9 : $arr_raw}}]
        set slw 0.15
        catch {{
          set v [$pe vertex]
          set slw_raw [$v slew rise max]
          set slw [expr {{abs($slw_raw) < 1e-6 ? $slw_raw * 1e9 : $slw_raw}}]
        }}
        if {{$arr < 0.05}} {{ set arr 0.20 }}
        if {{$slw < 0.02}} {{ set slw 0.05 }}
        puts $fh "ARC\\tclk2q\\tclk_i\\t$opn\\t[format %.4f $arr]\\t[format %.4f $slw]"
      }}
    }}
  }}
  close $fh
}}

puts "=== METRICS_REPORT ==="
report_design_area
set db [ord::get_db]
set blk [[$db getChip] getBlock]
set dbu [expr {{double([$blk getDbUnitsPerMicron])}}]
set die [$blk getDieArea]
set die_w [expr {{([$die xMax] - [$die xMin]) / $dbu}}]
set die_h [expr {{([$die yMax] - [$die yMin]) / $dbu}}]
puts [format "DIE_UM: %.3f %.3f %.3f" $die_w $die_h [expr {{$die_w * $die_h}}]]
{_tcl_report_3corner_block("POST_DRT", period_ns)}
puts "SS_WNS: [sta::worst_slack -corner ss -max]"
puts "SS_TNS: [sta::total_negative_slack -corner ss -max]"
puts "FF_HOLD_WNS: [sta::worst_slack -corner ff -min]"
puts "=== WORST_SS_PATH ==="
report_checks -corner ss -path_delay max -digits 4
""")
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "05_stage_drt.log",
            timeout=3600,
        )
        stage_timings["drt_s"] = round(dt, 2)
        log = proc.stdout

        die_m = re.search(r"DIE_UM:\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)", log)
        util_m = re.search(r"Design area\s+([0-9.]+)\s+u\^2\s+([0-9.]+)%\s+utilization", log)
        ss_wns_m = re.search(r"^SS_WNS:\s*([-+]?[0-9.eE+-]+)", log, re.M)
        ss_tns_m = re.search(r"^SS_TNS:\s*([-+]?[0-9.eE+-]+)", log, re.M)
        ff_hld_m = re.search(r"^FF_HOLD_WNS:\s*([-+]?[0-9.eE+-]+)", log, re.M)
        native_wtm = "NATIVE_WRITE_TIMING_MODEL: 1" in log
        drt_viols = len(re.findall(r"^\s*violation type:", drc_rpt.read_text(), re.M)) if drc_rpt.exists() else None

        die_w = float(die_m.group(1)) if die_m else None
        die_h = float(die_m.group(2)) if die_m else None
        die_area_um2 = float(die_m.group(3)) if die_m else 0.0
        ss_wns = _norm_ns(ss_wns_m.group(1)) if ss_wns_m else None
        ss_tns = _norm_ns(ss_tns_m.group(1)) if ss_tns_m else None
        ff_hold = _norm_ns(ff_hld_m.group(1)) if ff_hld_m else None
        ss_eff = (period_ns - ss_wns) if ss_wns is not None else None

        lib_gen_info: dict[str, Any] = {"method": "native_write_timing_model"}
        if not native_wtm:
            lib_gen_info = generate_liberty_from_extracted(top, extracted_arcs, macro_lib, die_area_um2, has_clk)
            lib_gen_info["method"] = "opensta_extracted_nldm_liberty_fallback"

        macro_val = validate_exported_macro(top, work, macro_lef, macro_lib, sc_lib=prof)

        metrics.update({
            "die_w_um": die_w,
            "die_h_um": die_h,
            "die_area_um2": round(die_area_um2, 2),
            "die_area_mm2": round(die_area_um2 / 1e6, 6),
            "design_area_um2": float(util_m.group(1)) if util_m else None,
            "utilization_pct": float(util_m.group(2)) if util_m else None,
            "post_drt": _parse_3corner_tag(log, "POST_DRT"),
            "post_drt_ss_wns_ns": ss_wns,
            "post_drt_ss_tns_ns": ss_tns,
            "post_drt_ss_fmax_mhz": round(1000.0 / ss_eff, 1) if (ss_eff and ss_eff > 0.1) else None,
            "post_drt_ff_hold_wns_ns": ff_hold,
            "openroad_drt_drvs": drt_viols,
            "macros_placed": macros_placed,
            "checkpoints": {st: str((work / STAGE_ODB[st]).relative_to(REPO)) for st in STAGES if (work / STAGE_ODB[st]).is_file()},
            "checkpoints_exist": {st: (work / STAGE_ODB[st]).is_file() for st in STAGES},
            "hardened_macro_export": {
                "lef_path": str(macro_lef.relative_to(REPO)),
                "lib_path": str(macro_lib.relative_to(REPO)),
                **lib_gen_info,
                **macro_val,
            },
        })

        if signoff:
            metrics["signoff"] = run_magic_drc_lvs(
                top, work, routed_def, routed_pg_v, extra_lefs=extra_lefs, extra_spices=extra_spices, sc_lib=prof
            )

        png_out = REPO / "results/plots" / f"sky130_inc_{top}_{prof.name}_layout.png"
        render_layout_png(top, metrics, routed_def, png_out, extra_lefs=extra_lefs, sc_lib=prof)
        metrics["layout_png"] = png_out.relative_to(REPO).as_posix()

    metrics["total_pnr_wall_s"] = round(sum(stage_timings.values()), 2)
    return metrics


def _resolve_extra_paths(vals: list[str] | None) -> list[Path]:
    out: list[Path] = []
    for v in vals or []:
        for part in v.split(","):
            s = part.strip()
            if not s:
                continue
            p = Path(s)
            if not p.is_absolute():
                p = (REPO / p).resolve()
            if not p.exists():
                raise FileNotFoundError(f"Plugin file not found: {p}")
            out.append(p)
    return out


def _parse_die_arg(die_str: str) -> tuple[float, float, float, float] | None:
    s = die_str.strip()
    if not s:
        return None
    if "x" in s.lower():
        w, h = [float(v) for v in s.lower().split("x")]
        return (0.0, 0.0, w, h)
    parts = [float(v) for v in re.split(r"[\s,]+", s) if v]
    if len(parts) == 2:
        return (0.0, 0.0, parts[0], parts[1])
    if len(parts) == 4:
        return (parts[0], parts[1], parts[2], parts[3])
    raise ValueError(f"Invalid --die/--die-area value '{die_str}'; expected WxH or 'x0 y0 x1 y1'")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="CoreKernel-O2 SKY130A Incremental Bottom-Up Synthesis & 5-Stage Checkpointed P&R Flow"
    )
    ap.add_argument("--mode", choices=["synth", "pnr", "bench"], default="synth")
    ap.add_argument("--target", type=str, default="core_cpu_asic_top")
    ap.add_argument("--sc-lib", choices=["hd", "hs"], default="hd", help="Standard-cell library: hd (9-track) or hs (12-track high-speed)")
    ap.add_argument("--period-ns", type=float, default=10.0)
    ap.add_argument("--bpu-profile", type=int, default=1)
    ap.add_argument("--jobs", "-j", type=int, default=4, help="Parallel Yosys worker count")
    ap.add_argument("--abc-script", type=str, default=ABC_SCRIPT_DEFAULT, help="Override ABC synthesis script")
    ap.add_argument("--invalidate", action="append", default=[], help="Module name(s) to force re-synthesis (repeatable or comma-separated)")
    ap.add_argument("--no-cache", action="store_true", help="Ignore existing cache hits (still populates cache)")
    ap.add_argument("--cache-dir", type=str, default="pnr/cache")
    ap.add_argument("--work-dir", "--work", dest="work_dir", type=str, default="pnr/work_inc")

    # Custom standard-cell plugin hooks
    ap.add_argument("--extra-lib-tt", action="append", default=[], help="Custom TT Liberty .lib file(s)")
    ap.add_argument("--extra-lib-ss", action="append", default=[], help="Custom SS Liberty .lib file(s)")
    ap.add_argument("--extra-lib-ff", action="append", default=[], help="Custom FF Liberty .lib file(s)")
    ap.add_argument("--extra-lef", action="append", default=[], help="Custom LEF file(s)")
    ap.add_argument("--extra-spice", action="append", default=[], help="Custom SPICE subckt file(s) for Netgen LVS")
    ap.add_argument("--extra-map", action="append", default=[], help="Custom Yosys techmap .v file(s)")
    ap.add_argument("--extra-dff-modules", type=str, default="", help="Comma-separated module names (or 'all') to prefer custom DFFs via dfflibmap")

    # Part 2: 5-stage checkpointed P&R flags
    ap.add_argument("--floorplan", choices=["plan_c", "auto"], default="plan_c", help="8-macro floorplan strategy (default: plan_c)")
    ap.add_argument("--from-stage", choices=STAGES, default="fp")
    ap.add_argument("--to-stage", choices=STAGES, default="drt")
    ap.add_argument("--incremental-place", action="store_true", help="Use global_placement -incremental")
    ap.add_argument("--no-timing-driven", action="store_true", help="Disable -timing_driven in global_placement")
    purge_grp = ap.add_mutually_exclusive_group()
    purge_grp.add_argument(
        "--purge-dangling-outputs",
        dest="purge_dangling_outputs",
        action="store_true",
        default=True,
        help="Purge strictly 0-load dangling SIGNAL OUTPUT shells & empty nets in Stage 3/4 (default: enabled)",
    )
    purge_grp.add_argument(
        "--no-purge-dangling-outputs",
        dest="purge_dangling_outputs",
        action="store_false",
        help="Disable Stage 3/4 dangling 0-load output cell purge pass",
    )
    ap.add_argument(
        "--purge-dangling-max-passes",
        type=int,
        default=6,
        help="Max iterative passes for purge_dangling_signal_outputs (default: 6)",
    )
    ap.add_argument("--util", type=float, default=45.0)
    ap.add_argument("--die", "--die-area", dest="die", type=str, default="", help="Optional explicit die WxH or 'x0 y0 x1 y1' in um")
    ap.add_argument("--threads", type=int, default=4, help="OpenROAD worker threads")
    ap.add_argument("--signoff", action="store_true", help="Run Magic drc(full) + GDSII + Netgen LVS after drt")
    ap.add_argument("--skip-sta", action="store_true", help="Skip 3-corner post-synth OpenSTA")
    ap.add_argument("--out-json", type=str, default="", help="Optional output JSON path")
    args = ap.parse_args()

    sc_prof = get_sc_profile(args.sc_lib)
    top, rtl_files, params = resolve_target(args.target, args.bpu_profile)
    cache_dir = (REPO / args.cache_dir).resolve()
    work_root = (REPO / args.work_dir).resolve()
    work = work_root / top

    extra_lib_tt = _resolve_extra_paths(args.extra_lib_tt)
    extra_lib_ss = _resolve_extra_paths(args.extra_lib_ss)
    extra_lib_ff = _resolve_extra_paths(args.extra_lib_ff)
    extra_lefs = _resolve_extra_paths(args.extra_lef)
    extra_spices = _resolve_extra_paths(args.extra_spice)
    extra_maps = _resolve_extra_paths(args.extra_map)
    extra_dff_modules = {t.strip() for t in args.extra_dff_modules.split(",") if t.strip()}

    invalidate: set[str] = set()
    for item in args.invalidate:
        for tok in item.split(","):
            t = tok.strip()
            if t:
                invalidate.add(t)

    pdk_desc = f"sky130A ({sc_prof.lib_name} + sky130_sram_macros)"
    print(
        f"=== CoreKernel-O2 Incremental ASIC Flow: mode={args.mode} target={top} "
        f"sc_lib={sc_prof.name} ({sc_prof.lib_name}) T={args.period_ns}ns jobs={args.jobs} ===",
        flush=True,
    )

    if args.mode == "synth":
        hier_v, synth_info = run_incremental_synth(
            top=top,
            rtl_files=rtl_files,
            params=params,
            work=work,
            cache_dir=cache_dir,
            period_ns=args.period_ns,
            jobs=args.jobs,
            invalidate=invalidate,
            no_cache=args.no_cache,
            extra_lib_ss=extra_lib_ss,
            extra_maps=extra_maps,
            abc_script=args.abc_script,
            extra_dff_modules=extra_dff_modules,
            sc_lib=sc_prof,
        )
        summary: dict[str, Any] = {
            "mode": "synth",
            "target": top,
            "sc_lib": sc_prof.name,
            "sc_lib_name": sc_prof.lib_name,
            "params": params,
            "target_period_ns": args.period_ns,
            "jobs": args.jobs,
            "invalidated": sorted(invalidate),
            "pdk": pdk_desc,
            "synthesis": synth_info,
        }
        if not args.skip_sta:
            summary["sta_post_synth_3corner"] = run_synth_sta_3corner(
                top=top,
                work=work,
                synth_v=hier_v,
                period_ns=args.period_ns,
                extra_lefs=extra_lefs,
                extra_lib_tt=extra_lib_tt,
                extra_lib_ss=extra_lib_ss,
                extra_lib_ff=extra_lib_ff,
                sc_lib=sc_prof,
            )

        out_json = Path(args.out_json) if args.out_json else (work / f"inc_synth_{top}_{sc_prof.name}.json")
        if not out_json.is_absolute():
            out_json = (REPO / out_json).resolve()
        out_json.parent.mkdir(parents=True, exist_ok=True)
        out_json.write_text(json.dumps(summary, indent=2) + "\n")
        print(f"\n=== SYNTH SUMMARY WRITTEN TO {out_json.relative_to(REPO)} ===", flush=True)
        print(json.dumps(summary, indent=2), flush=True)
        return 0

    if args.mode == "bench":
        # Cold parallel synthesis + 3-corner STA + warm 1-module invalidation benchmarks
        print("\n--- [BENCH 1/3] Cold Parallel Bottom-Up Synthesis ---", flush=True)
        hier_v, cold_info = run_incremental_synth(
            top=top,
            rtl_files=rtl_files,
            params=params,
            work=work,
            cache_dir=cache_dir,
            period_ns=args.period_ns,
            jobs=args.jobs,
            invalidate=set(),
            no_cache=True,
            extra_lib_ss=extra_lib_ss,
            extra_maps=extra_maps,
            abc_script=args.abc_script,
            extra_dff_modules=extra_dff_modules,
            sc_lib=sc_prof,
        )
        sta_3corner = run_synth_sta_3corner(
            top=top,
            work=work,
            synth_v=hier_v,
            period_ns=args.period_ns,
            extra_lefs=extra_lefs,
            extra_lib_tt=extra_lib_tt,
            extra_lib_ss=extra_lib_ss,
            extra_lib_ff=extra_lib_ff,
            sc_lib=sc_prof,
        )

        warm_mods = sorted(invalidate) if invalidate else ["core_alu", "core_mdu"]
        warm_runs: dict[str, Any] = {}
        for idx, wm in enumerate(warm_mods, 2):
            print(f"\n--- [BENCH {idx}/{len(warm_mods)+1}] Warm Incremental Rebuild (--invalidate {wm}) ---", flush=True)
            _, winfo = run_incremental_synth(
                top=top,
                rtl_files=rtl_files,
                params=params,
                work=work,
                cache_dir=cache_dir,
                period_ns=args.period_ns,
                jobs=args.jobs,
                invalidate={wm},
                no_cache=False,
                extra_lib_ss=extra_lib_ss,
                extra_maps=extra_maps,
                abc_script=args.abc_script,
                extra_dff_modules=extra_dff_modules,
                sc_lib=sc_prof,
            )
            warm_runs[wm] = {
                "cache_hits": winfo["cache_hits"],
                "cache_misses": winfo["cache_misses"],
                "cache_hit_ratio": winfo["cache_hit_ratio"],
                "timing_breakdown_s": winfo["timing_breakdown_s"],
                "drc_excluded_cell_count": winfo["drc_excluded_cell_count"],
            }

        flat_baseline_s = 1621.0
        cold_s = cold_info["timing_breakdown_s"]["total_synth_wall_s"]
        bench_summary = {
            "mode": "bench",
            "target": top,
            "sc_lib": sc_prof.name,
            "sc_lib_name": sc_prof.lib_name,
            "params": params,
            "target_period_ns": args.period_ns,
            "jobs": args.jobs,
            "pdk": pdk_desc,
            "flat_baseline_reference": {
                "flat_synth_wall_s": flat_baseline_s,
                "flat_ss_wns_ns": -21.8738,
                "flat_ss_fmax_mhz": 31.4,
                "flat_tt_wns_ns": -6.6437,
                "flat_tt_fmax_mhz": 60.1,
                "flat_ff_wns_ns": -0.4866,
                "flat_ff_fmax_mhz": 95.4,
            },
            "cold_parallel_synth": cold_info,
            "sta_post_synth_3corner": sta_3corner,
            "warm_incremental_rebuilds": warm_runs,
            "speedups": {
                "cold_vs_flat_x": round(flat_baseline_s / max(0.1, cold_s), 2),
                **{
                    f"warm_{wm}_vs_flat_x": round(
                        flat_baseline_s / max(0.1, warm_runs[wm]["timing_breakdown_s"]["total_synth_wall_s"]), 2
                    )
                    for wm in warm_mods
                },
                **{
                    f"warm_{wm}_vs_cold_x": round(
                        cold_s / max(0.1, warm_runs[wm]["timing_breakdown_s"]["total_synth_wall_s"]), 2
                    )
                    for wm in warm_mods
                },
            },
        }
        out_json = Path(args.out_json) if args.out_json else (work / f"inc_synth_benchmark_{sc_prof.name}.json")
        if not out_json.is_absolute():
            out_json = (REPO / out_json).resolve()
        out_json.parent.mkdir(parents=True, exist_ok=True)
        out_json.write_text(json.dumps(bench_summary, indent=2) + "\n")
        print(f"\n=== BENCH SUMMARY WRITTEN TO {out_json.relative_to(REPO)} ===", flush=True)
        print(json.dumps(bench_summary, indent=2), flush=True)
        return 0

    # mode == "pnr"
    hier_v = work / f"{top}_hier_synth.v"
    synth_info: dict[str, Any] | None = None
    synth_json_path = work / f"inc_synth_{top}_{sc_prof.name}.json"
    if not hier_v.is_file() or (args.from_stage == "fp" and not synth_json_path.is_file()):
        hier_v, synth_info = run_incremental_synth(
            top=top,
            rtl_files=rtl_files,
            params=params,
            work=work,
            cache_dir=cache_dir,
            period_ns=args.period_ns,
            jobs=args.jobs,
            invalidate=invalidate,
            no_cache=args.no_cache,
            extra_lib_ss=extra_lib_ss,
            extra_maps=extra_maps,
            abc_script=args.abc_script,
            extra_dff_modules=extra_dff_modules,
            sc_lib=sc_prof,
        )
    elif synth_json_path.is_file():
        prev_sum = json.loads(synth_json_path.read_text())
        synth_info = prev_sum.get("synthesis")

    die_area = _parse_die_arg(args.die)

    pnr_info = run_checkpointed_pnr(
        top=top,
        work=work,
        synth_v=hier_v,
        period_ns=args.period_ns,
        from_stage=args.from_stage,
        to_stage=args.to_stage,
        die_area=die_area,
        util=args.util,
        incremental_place=args.incremental_place,
        threads=args.threads,
        signoff=args.signoff,
        extra_lefs=extra_lefs,
        extra_lib_tt=extra_lib_tt,
        extra_lib_ss=extra_lib_ss,
        extra_lib_ff=extra_lib_ff,
        extra_spices=extra_spices,
        sc_lib=sc_prof,
        floorplan=args.floorplan,
        timing_driven=not args.no_timing_driven,
        synth_info=synth_info,
        purge_dangling_outputs=args.purge_dangling_outputs,
        purge_dangling_max_passes=args.purge_dangling_max_passes,
    )

    summary = {
        "mode": "pnr",
        "target": top,
        "sc_lib": sc_prof.name,
        "sc_lib_name": sc_prof.lib_name,
        "floorplan": args.floorplan,
        "target_period_ns": args.period_ns,
        "pdk": pdk_desc,
        "synthesis": synth_info,
        "pnr": pnr_info,
    }
    out_json = Path(args.out_json) if args.out_json else (work / f"inc_pnr_{top}_{sc_prof.name}.json")
    if not out_json.is_absolute():
        out_json = (REPO / out_json).resolve()
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(json.dumps(summary, indent=2) + "\n")
    print(f"\n=== PNR SUMMARY WRITTEN TO {out_json.relative_to(REPO)} ===", flush=True)
    print(json.dumps(summary, indent=2), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
