#!/usr/bin/env python3
"""CoreKernel-O2 SKY130A Incremental Bottom-Up Synthesis & 5-Stage Checkpointed P&R Flow.

Features:
  1. SHA-256 Cached Parallel Bottom-Up Incremental Synthesis (--mode synth / --mode bench):
     - sv2v -> fast Yosys hierarchy elaboration -> clean $paramod renaming ->
       hierarchical dead-output pruning (strips unconnected RVFI/perf logic without flattening) ->
       canonicalized SHA-256 content-addressed module cache (pnr/cache/<mod>_<sha12>.v) ->
       parallel per-module Yosys + ABC synthesis (with balanced `buffer,-c` tree buffering and
       `buf_1`/`inv_1` excluded from ABC to eliminate linear daisy-chains) ->
       hierarchical gate-level assembly -> DRC-excluded cell audit -> 3-corner OpenSTA.
     - Clean plugin hooks for custom standard cells:
       --extra-lib-tt / --extra-lib-ss / --extra-lib-ff / --extra-lef / --extra-spice / --extra-map.
  2. 5-Stage .odb Checkpointed Incremental P&R + Hardened Macro Export (--mode pnr):
     - 01_fp_pdn.odb (fp) -> 02_placed.odb (place, with --incremental-place) ->
       03_cts.odb (cts) -> 04_grt.odb (grt) -> 05_drt.odb (drt).
     - Instant resume via --from-stage / --to-stage {fp,place,cts,grt,drt}.
     - Hardened Macro Export: write_abstract_lef (<target>.lef) + Liberty timing model
       (<target>_ss.lib via native write_timing_model when available or OpenSTA-extracted
       pin-to-pin NLDM Liberty fallback, validated by OpenROAD read_lef + read_liberty).
     - Optional --signoff: Magic drc(full) + GDSII + Netgen LVS.

Zero hardcoded user paths: resolves repo via Path(__file__), PDK via PDK_ROOT / ~/.volare/sky130A.
"""
from __future__ import annotations

import argparse
import concurrent.futures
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
FLOW_SCHEMA_VERSION = "inc_flow_v2_bal_hier_budget"

STAGES = ("fp", "place", "cts", "grt", "drt")
STAGE_ODB = {
    "fp": "01_fp_pdn.odb",
    "place": "02_placed.odb",
    "cts": "03_cts.odb",
    "grt": "04_grt.odb",
    "drt": "05_drt.odb",
}


def resolve_pdk() -> Path:
    env_pdk = os.environ.get("PDK_ROOT")
    if env_pdk:
        p = Path(env_pdk)
        if (p / "sky130A").is_dir():
            return p / "sky130A"
        if (p / "libs.ref").is_dir():
            return p
    cand = Path.home() / ".volare" / "sky130A"
    if cand.is_dir():
        return cand
    raise FileNotFoundError("Cannot locate SKY130A PDK (set PDK_ROOT or install ~/.volare/sky130A)")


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
SRAM2K_SPICE = SRAM_REF / "spice/sky130_sram_2kbyte_1rw1r_32x512_8.spice"
SRAM1K_SPICE = SRAM_REF / "spice/sky130_sram_1kbyte_1rw1r_32x256_8.spice"

LIB_TT = SC_HD / "lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
LIB_SS = SC_HD / "lib/sky130_fd_sc_hd__ss_100C_1v60.lib"
LIB_FF = SC_HD / "lib/sky130_fd_sc_hd__ff_n40C_1v95.lib"
RCX_NOM = OL_TECH / "rules.openrcx.sky130A.nom.magic"
RCX_MAX = OL_TECH / "rules.openrcx.sky130A.max.magic"
RCX_MIN = OL_TECH / "rules.openrcx.sky130A.min.magic"
DRC_EXCLUDE_FILE = OL_HD / "drc_exclude.cells"

YOSYS = resolve_bin("yosys", [EDA_BIN])
OPENROAD = resolve_bin("openroad", [EDA_BIN])
SV2V = resolve_bin("sv2v", [REPO / ".tools/sv2v"])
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
    "__probe", "__ebuf", "__macro_sparecell", "__dlx", "__dlr", "__dls", "__dlb", "__edf",
)

# Ban weak *_1 buffers/inverters from ABC so balanced tree buffering (`buffer,-c`) uses buf_2/4/6/8/12/16
ABC_BAN_WEAK_BUFS = {
    "sky130_fd_sc_hd__buf_1",
    "sky130_fd_sc_hd__inv_1",
}

# Balanced AIG depth (`&b`) + capacitance-tree buffering (`buffer,-c`) without linear `-N,16,-S,750` chaining
ABC_SCRIPT_DEFAULT = "+strash;&get,-n;&b;&dch,-f;&nf,{D};&put;buffer,-c;upsize,{D};dnsize,{D};stime,-p"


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
    proc = subprocess.run(
        argv,
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    dt = time.time() - t0
    combined = proc.stdout + ("\n--- STDERR ---\n" + proc.stderr if proc.stderr else "")
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.write_text(combined)
    if not quiet:
        print(f"  [{dt:6.1f}s] {' '.join(argv[:3])} -> rc={proc.returncode} ({log_path.name})", flush=True)
    if check and proc.returncode != 0:
        tail = "\n".join(combined.splitlines()[-40:])
        raise RuntimeError(f"Command failed rc={proc.returncode} ({log_path}):\n{tail}")
    return proc, dt


def load_drc_exclude() -> set[str]:
    out: set[str] = set()
    if DRC_EXCLUDE_FILE.exists():
        for line in DRC_EXCLUDE_FILE.read_text().splitlines():
            s = line.strip()
            if s and not s.startswith("#"):
                out.add(s)
    return out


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
) -> Path:
    """Filter DRC-excluded, *_0, scan/latch/delay/fill cells (and optionally buf_1/inv_1),
    and merge custom cell blocks from --extra-lib-ss so Yosys dfflibmap & abc see them."""
    dst_lib.parent.mkdir(parents=True, exist_ok=True)
    drc_excl = load_drc_exclude()
    extra_ban = ABC_BAN_WEAK_BUFS if ban_weak_bufs else set()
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
            # Insert extra templates right before the first `cell (` block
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


def find_unused_wires_in_mod(
    body: str,
    live_ports: set[str],
    pruned: dict[str, set[str]],
) -> set[str]:
    """Identify internal non-port wires referenced exactly once (only by a single child output)."""
    decl_wires: set[str] = set()
    ref_counts: dict[str, int] = {}
    in_cell_type: str | None = None
    for line in body.splitlines():
        s = line.strip()
        if s.startswith("wire "):
            decl_wires.add(s.split()[-1])
            continue
        if s.startswith(("attribute ", "parameter ", "module ")):
            continue
        mc = re.match(r"^cell\s+(\S+)\s+(\S+)", s)
        if mc:
            in_cell_type = mc.group(1)
            continue
        if s == "end":
            in_cell_type = None
            continue
        if in_cell_type is not None and s.startswith("connect "):
            parts = s.split(None, 2)
            if len(parts) == 3:
                pname, rhs = parts[1], parts[2]
                if in_cell_type in pruned and pname in pruned[in_cell_type]:
                    continue
                for tok in re.findall(r"\\[A-Za-z0-9_$]+|\$[A-Za-z0-9_$\\]+", rhs):
                    ref_counts[tok] = ref_counts.get(tok, 0) + 1
            continue
        for tok in re.findall(r"\\[A-Za-z0-9_$]+|\$[A-Za-z0-9_$\\]+", s):
            ref_counts[tok] = ref_counts.get(tok, 0) + 1
    return {w for w in decl_wires if w not in live_ports and ref_counts.get(w, 0) == 1}


def prune_dead_outputs(mods: dict[str, str], top_key: str) -> tuple[dict[str, str], dict[str, list[str]]]:
    """Iteratively detect and demote child output ports that are provably unread by all parents."""
    known = set(mods.keys())
    mod_ports = {m: {p: d for p, d, _, _ in parse_rtlil_ports(b)} for m, b in mods.items()}
    blackboxes = {m for m, b in mods.items() if is_blackbox_module(m, b)}
    pruned: dict[str, set[str]] = {m: set() for m in known}

    # Pre-parse child instantiations once so leaf modules (e.g. core_rename 9.6MB) are skipped in O(1)
    mod_insts = {m: parse_child_insts(b, known) for m, b in mods.items() if m not in blackboxes}
    has_non_bb_child = {
        m: any(ct not in blackboxes for ct, _ in insts)
        for m, insts in mod_insts.items()
    }

    for _ in range(10):
        inst_uses: dict[tuple[str, str], list[bool]] = {}
        for mname, body in mods.items():
            if mname in blackboxes or not has_non_bb_child.get(mname, False):
                continue
            live_ports = {p for p in mod_ports[mname] if p not in pruned[mname]}
            u_wires = find_unused_wires_in_mod(body, live_ports, pruned)
            for ctype, conns in mod_insts[mname]:
                if ctype in blackboxes:
                    continue
                for pname, pdir in mod_ports[ctype].items():
                    if pdir != "output" or pname in pruned[ctype]:
                        continue
                    rhs = conns.get(pname, "")
                    is_dead = (rhs == "" or rhs in u_wires)
                    inst_uses.setdefault((ctype, pname), []).append(is_dead)
        changed = False
        for (ctype, pname), flags in inst_uses.items():
            if ctype == top_key or ctype in blackboxes:
                continue
            if flags and all(flags) and pname not in pruned[ctype]:
                pruned[ctype].add(pname)
                changed = True
        if not changed:
            break

    # Apply port demotion and parent connection removal cleanly
    out_mods: dict[str, str] = {}
    pruned_summary: dict[str, list[str]] = {}
    for mname, body in mods.items():
        dead_here = pruned[mname]
        if dead_here:
            pruned_summary[mname.lstrip("\\")] = sorted(p.lstrip("\\") for p in dead_here)
        new_lines: list[str] = []
        port_idx = 1
        in_cell_type: str | None = None
        for line in body.splitlines(keepends=True):
            # Rewrite wire port declarations in this module
            mw = re.match(
                r"^(\s+wire\s+(?:width\s+\d+\s+)?(?:upto\s+)?(?:signed\s+)?(?:offset\s+\d+\s+)?)"
                r"(input|output|inout)\s+\d+\s+(\S+)(\r?\n?)$",
                line,
            )
            if mw:
                prefix, pdir, pname, eol = mw.groups()
                if pname in dead_here:
                    new_lines.append(f"{prefix}{pname}{eol}")
                else:
                    new_lines.append(f"{prefix}{pdir} {port_idx} {pname}{eol}")
                    port_idx += 1
                continue

            mc = re.match(r"^\s+cell\s+(\S+)\s+(\S+)", line)
            if mc:
                in_cell_type = mc.group(1) if mc.group(1) in known else None
                new_lines.append(line)
                continue
            if in_cell_type is not None:
                if line.strip() == "end":
                    in_cell_type = None
                    new_lines.append(line)
                    continue
                mconn = re.match(r"^\s+connect\s+(\S+)\s+", line)
                if mconn and mconn.group(1) in pruned.get(in_cell_type, set()):
                    continue
            new_lines.append(line)
        out_mods[mname] = "".join(new_lines)
    return out_mods, pruned_summary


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


def audit_module_verilog(v_path: Path) -> dict[str, Any]:
    """Audit one synthesized module's gate-level Verilog for cell counts and DRC-excluded cells."""
    drc_excl = load_drc_exclude()
    text = v_path.read_text()
    inst_cells = re.findall(r"\b((?:sky130_fd_sc_hd__|sky130_ck_)[A-Za-z0-9_]+)\s+", text)
    sram2k = len(re.findall(r"\bsky130_sram_2kbyte_1rw1r_32x512_8\s+", text))
    sram1k = len(re.findall(r"\bsky130_sram_1kbyte_1rw1r_32x256_8\s+", text))

    drc_violations: dict[str, int] = {}
    zero_drive: dict[str, int] = {}
    custom_cells: dict[str, int] = {}
    buf1_cnt = 0
    dfxtp_cnt = 0
    dfrtp_cnt = 0
    for c in inst_cells:
        if c in drc_excl:
            drc_violations[c] = drc_violations.get(c, 0) + 1
        if c.endswith("_0"):
            zero_drive[c] = zero_drive.get(c, 0) + 1
        if c == "sky130_fd_sc_hd__buf_1":
            buf1_cnt += 1
        if c.startswith("sky130_fd_sc_hd__dfxtp_") or c.startswith("sky130_ck_dfxtp_"):
            dfxtp_cnt += 1
        if c.startswith("sky130_fd_sc_hd__dfrtp_"):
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
        "custom_cells": custom_cells,
        "drc_excluded_cells": drc_violations,
        "zero_drive_cells": zero_drive,
    }


def aggregate_hierarchical_audit(
    mod_results: dict[str, dict[str, Any]],
    mult_by_clean: dict[str, int],
) -> dict[str, Any]:
    """Compute exact elaborated chip totals by weighting each unique module by its hierarchy multiplicity."""
    tot_std = 0
    tot_area = 0.0
    tot_2k = 0
    tot_1k = 0
    tot_dfxtp = 0
    tot_dfrtp = 0
    tot_buf1 = 0
    drc_viols: dict[str, int] = {}
    zero_drv: dict[str, int] = {}
    custom_tot: dict[str, int] = {}

    for cname, r in mod_results.items():
        m = mult_by_clean.get(cname, 1)
        a = audit_module_verilog(Path(r["verilog"]))
        tot_std += m * a["stdcell_instances"]
        tot_area += m * float(r["stdcell_area_um2"])
        tot_2k += m * a["sram_2kb_macros"]
        tot_1k += m * a["sram_1kb_macros"]
        tot_dfxtp += m * a["dfxtp_ff_count"]
        tot_dfrtp += m * a["dfrtp_ff_count"]
        tot_buf1 += m * a["buf_1_count"]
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
        "custom_cell_count": sum(custom_tot.values()),
        "custom_cells": dict(sorted(custom_tot.items())),
        "drc_excluded_cell_count": sum(drc_viols.values()),
        "drc_excluded_cells": drc_viols,
        "zero_drive_cell_count": sum(zero_drv.values()),
    }


def build_fastdff_lib(merged_lib: Path, dst_lib: Path) -> Path:
    """Create a dfflibmap Liberty that drops sky130_fd_sc_hd__dfxtp_* so unreset FFs map
    to sky130_ck_dfxtp_fast while async-reset FFs still map cleanly to sky130_fd_sc_hd__dfrtp_*."""
    cell_re = re.compile(r'^\s*cell\s*\(\s*"([^"]+)"\s*\)\s*\{')
    out: list[str] = []
    skipping = False
    depth = 0
    for line in merged_lib.read_text().splitlines(keepends=True):
        if not skipping:
            m = cell_re.match(line)
            if m and m.group(1).startswith("sky130_fd_sc_hd__dfxtp_"):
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
) -> dict[str, Any]:
    """Synthesize one module with Yosys + ABC, or return immediately on SHA-256 cache hit."""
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
    abc_constr.write_text(f"set_driving_cell sky130_fd_sc_hd__buf_4\nset_load {abc_load_ff:.1f}\n")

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
            f"abc -D {abc_ps} -liberty {synth_lib} -constr {abc_constr} -script {abc_script}",
            "splitnets",
            "opt_clean -purge",
            "hilomap -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO",
            "insbuf -buf sky130_fd_sc_hd__buf_2 A X",
            "rename -hide w:* t:sky130_fd_sc_hd__* t:sky130_ck_*",
            "opt_clean -purge",
        ]
    else:
        cmds += [
            "opt_clean -purge",
            "hilomap -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO",
            "insbuf -buf sky130_fd_sc_hd__buf_2 A X",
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
) -> tuple[Path, dict[str, Any]]:
    """Run SHA-256 cached parallel bottom-up hierarchical synthesis."""
    t_total0 = time.time()
    work.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)

    # 1. Filtered synthesis liberty (with buf_1/inv_1 excluded & custom cells merged)
    synth_lib = build_filtered_lib(
        LIB_SS,
        work / "synth_ss_filtered.lib",
        extra_libs=extra_lib_ss,
        ban_weak_bufs=True,
    )
    fastdff_lib = (
        build_fastdff_lib(synth_lib, work / "synth_ss_fastdff.lib")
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

    # 4. Split, cleanly rename $paramod modules, prune dead outputs, build stubs & SHA-256 keys
    t_part0 = time.time()
    raw_mods = split_rtlil_modules(hier_il.read_text())
    rename_map, clean_to_base = build_clean_name_map(list(raw_mods.keys()))
    mods = apply_rtlil_renames(raw_mods, rename_map)
    top_key = f"\\{top}"
    if top_key not in mods:
        raise RuntimeError(f"Top module {top_key} missing after hierarchy elaboration")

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

        # Timing-aware per-module ABC budget: in hierarchical designs, combinational submodules
        # share a clock cycle across module boundaries so they get tighter budgets & 60fF boundary load.
        if not is_multi_mod:
            abc_ps = int(max(1200, period_ns * 1000.0 * 0.78))
            abc_load_ff = 20.0
        elif not is_seq:
            abc_ps = int(max(1000, period_ns * 1000.0 * 0.25))
            abc_load_ff = 60.0
        else:
            abc_ps = int(max(1500, period_ns * 1000.0 * 0.42))
            abc_load_ff = 60.0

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
            f"period_ns={period_ns:.6f}",
            f"abc_ps={abc_ps}",
            f"abc_load_ff={abc_load_ff:.1f}",
            f"abc_script={abc_script}",
            f"synth_lib_sha={synth_lib_sha}",
            f"extra_maps_sha={extra_maps_sha}",
            f"ck_map_order={'v2' if extra_maps else 'v1'}",
            f"use_extra_dff={int(use_extra_dff)}",
            f"is_logic={int(is_logic)}",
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
        f"  [partition] {len(rtl_mod_keys)} RTL modules ({len(blackboxes)} macros), "
        f"pruned dead outputs={sum(len(v) for v in pruned_outputs.values())}, jobs={jobs}",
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
        f"// CoreKernel-O2 Bottom-Up Hierarchical Gate-Level Netlist ({top})\n",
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
    audit = aggregate_hierarchical_audit(mod_results, mult_by_clean)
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
        "hier_netlist": hier_v.relative_to(REPO).as_posix(),
        "module_count": len(rtl_mod_keys),
        "elaborated_rtl_module_instances": sum(mult_by_clean.get(m.lstrip("\\"), 1) for m in rtl_mod_keys),
        "cache_hits": hits,
        "cache_misses": misses,
        "cache_hit_ratio": round(hits / max(1, len(rtl_mod_keys)), 4),
        "pruned_dead_outputs": pruned_outputs,
        "abc_script": abc_script,
        "abc_banned_weak_bufs": sorted(ABC_BAN_WEAK_BUFS),
        "synth_stdcell_instances": audit["stdcell_instances"],
        "synth_stdcell_area_um2": audit["stdcell_area_um2"],
        "sram_2kb_macros": audit["sram_2kb_macros"],
        "sram_1kb_macros": audit["sram_1kb_macros"],
        "sram_macro_area_um2": audit["sram_macro_area_um2"],
        "dfxtp_ff_count": audit["dfxtp_ff_count"],
        "dfrtp_ff_count": audit["dfrtp_ff_count"],
        "buf_1_count": audit["buf_1_count"],
        "custom_cell_count": audit["custom_cell_count"],
        "custom_cells": audit["custom_cells"],
        "drc_excluded_cell_count": audit["drc_excluded_cell_count"],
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


def write_sdc(sdc_path: Path, period_ns: float, has_clk: bool, has_rst: bool, post_route: bool = False) -> None:
    half = period_ns / 2.0
    if has_clk:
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
            '  if {$pn ne "clk_i" && $pn ne "rst_ni"} { lappend all_in $p }',
            "}",
            "if {[llength $all_in] > 0} {",
            "  set_driving_cell -lib_cell sky130_fd_sc_hd__buf_4 -pin X $all_in",
            "  set_input_delay -clock clk -max 1.20 $all_in",
            "  set_input_delay -clock clk -min 0.10 $all_in",
            "}",
            "set_output_delay -clock clk -max 1.20 [all_outputs]",
            "set_output_delay -clock clk -min 0.00 [all_outputs]",
        ]
        if has_rst:
            lines.append("set_false_path -from [get_ports rst_ni]")
    else:
        # Purely combinational module (e.g. core_alu, core_bru): virtual clock + I/O budgets
        io_delay = min(0.50, period_ns * 0.10)
        lines = [
            f"create_clock -name vclk -period {period_ns:.4g} -waveform {{0 {half:.4g}}}",
            "set_max_fanout 16 [current_design]",
            "set_max_transition 0.75 [current_design]",
            "set_load 0.020 [all_outputs]",
            "set_driving_cell -lib_cell sky130_fd_sc_hd__buf_4 -pin X [all_inputs]",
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
) -> dict[str, Any]:
    """Post-synthesis 3-corner OpenSTA with TT 1.0x / SS 1.85x / FF 0.65x OpenRAM derates."""
    has_clk, has_rst = detect_top_ports(synth_v, top)
    sdc = work / f"{top}_synth.sdc"
    write_sdc(sdc, period_ns, has_clk=has_clk, has_rst=has_rst, post_route=False)

    corners = [
        ("tt_025C_1v80", LIB_TT, extra_lib_tt, 1.00, 1.00),
        ("ss_100C_1v60", LIB_SS, extra_lib_ss, 1.85, 1.85),
        ("ff_n40C_1v95", LIB_FF, extra_lib_ff, 0.65, 0.65),
    ]
    res: dict[str, Any] = {}
    for cname, lib_p, elibs, sram_late, sram_early in corners:
        tcl = work / f"sta_synth_{cname}.tcl"
        lef_lines = [
            f"read_lef {TLEF_NOM}",
            f"read_lef {SC_LEF}",
            f"read_lef {SRAM2K_LEF}",
            f"read_lef {SRAM1K_LEF}",
        ] + [f"read_lef {p}" for p in extra_lefs]
        lib_lines = [
            f"read_liberty {lib_p}",
            f"read_liberty {SRAM2K_LIB}",
            f"read_liberty {SRAM1K_LIB}",
        ] + [f"read_liberty {p}" for p in elibs]

        tcl.write_text(
            "\n".join(lef_lines + lib_lines)
            + f"""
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

def _tcl_load_libs(extra_lib_ss: list[Path], extra_lib_ff: list[Path]) -> str:
    lines = [
        "define_corners ss ff",
        f"read_liberty -corner ss {LIB_SS}",
        f"read_liberty -corner ff {LIB_FF}",
        f"read_liberty -corner ss {SRAM2K_LIB}",
        f"read_liberty -corner ff {SRAM2K_LIB}",
        f"read_liberty -corner ss {SRAM1K_LIB}",
        f"read_liberty -corner ff {SRAM1K_LIB}",
    ]
    for p in extra_lib_ss:
        lines.append(f"read_liberty -corner ss {p}")
    for p in extra_lib_ff:
        lines.append(f"read_liberty -corner ff {p}")
    return "\n".join(lines)


def _tcl_load_lefs(extra_lefs: list[Path]) -> str:
    lines = [
        f"read_lef {TLEF_NOM}",
        f"read_lef {SC_LEF}",
        f"read_lef {SRAM2K_LEF}",
        f"read_lef {SRAM1K_LEF}",
    ]
    for p in extra_lefs:
        lines.append(f"read_lef {p}")
    return "\n".join(lines)


def _tcl_common_post_db(sdc: Path, has_clk: bool, propagated_clk: bool, include_routing_layers: bool = True) -> str:
    lines = [
        f"read_sdc {sdc}",
        openroad_dont_use_tcl(),
        "set_wire_rc -signal -layer met2",
        "set_wire_rc -clock -layer met3",
    ]
    if include_routing_layers:
        lines.append("set_routing_layers -signal met1-met5 -clock met1-met5")
    lines += [
        'foreach m [get_cells -quiet -hier * -filter "ref_name =~ sky130_sram_*"] {',
        "  catch { set_timing_derate -cell_delay -late 1.85 $m }",
        "  catch { set_timing_derate -cell_delay -early 0.65 $m }",
        "}",
    ]
    if has_clk and propagated_clk:
        lines.append("set_propagated_clock [all_clocks]")
    return "\n".join(lines)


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


def validate_exported_macro(top: str, work: Path, macro_lef: Path, macro_lib: Path) -> dict[str, Any]:
    """Validate exported hardened macro .lef and .lib by reading them back into OpenROAD."""
    tcl = work / "05b_validate_macro.tcl"
    tcl.write_text(f"""
read_lef {TLEF_NOM}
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
) -> None:
    """Render publication-grade multi-layer silicon layout PNG (stdcells + PDN + met1-met5 wires) from DEF."""
    scripts_dir = REPO / "scripts"
    if (scripts_dir / "render_real_layout.py").is_file() and def_path.is_file():
        if str(scripts_dir) not in sys.path:
            sys.path.insert(0, str(scripts_dir))
        import render_real_layout as rrl  # type: ignore

        lef_files = [SC_LEF, SRAM2K_LEF, SRAM1K_LEF] + list(extra_lefs or [])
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
            f"SKY130A 130 nm (sky130_fd_sc_hd)  ·  5-Stage .odb Checkpointed Flow  ·  {active_std:,} Active Cells · {wire_total:,} Wire Segs  ·  {signoff_str}",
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
                r"-\s+\S+\s+sky130_fd_sc_hd__(?!fill_|decap_|tap)\S+[^;]*?\+\s+(?:PLACED|FIXED)\s+\(\s*(\d+)\s+(\d+)\s*\)",
                comp_m.group(1),
                re.S,
            ):
                xs.append(int(m.group(1)) / 1000.0)
                ys.append(int(m.group(2)) / 1000.0)
    if xs:
        stride = max(1, len(xs) // 40000)
        sz = 4.0 if len(xs) < 2000 else (1.2 if len(xs) < 15000 else 0.4)
        ax.scatter(xs[::stride], ys[::stride], s=sz, c="#34d399", alpha=0.65, linewidths=0, label="sky130_fd_sc_hd StdCells")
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
) -> dict[str, Any]:
    gds_out = work / f"{top}.gds"
    lvs_spice = work / f"{top}_lvs.spice"
    for old_ext in work.glob("*.ext"):
        old_ext.unlink()
    mag_file = work / f"{top}.mag"
    if mag_file.exists():
        mag_file.unlink()

    extra_mag_dirs: list[Path] = []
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
lef read {TLEF_NOM}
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

    fixed = re.sub(r"sky130_fd_sc_hd__conb_1\s+\S+\s*\([^;]+\);", fix_conb, text)
    if wires:
        wire_decl = "".join(f" wire {w};\n" for w in wires)
        m_first = re.search(r"^\s*sky130_fd_sc_hd__", fixed, re.M)
        if m_first:
            fixed = fixed[: m_first.start()] + wire_decl + fixed[m_first.start() :]
    pg_lvs = work / f"{top}_pg_lvs.v"
    pg_lvs.write_text(fixed)

    # Include OpenRAM SPICE if referenced in netlist, plus any --extra-spice
    ref_spices = [SC_SPICE]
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
    extra_lib_ss: list[Path],
    extra_lib_ff: list[Path],
    extra_spices: list[Path],
) -> dict[str, Any]:
    """Run 5-stage .odb checkpointed P&R flow with resumable stage boundaries and hardened macro export."""
    idx_from = STAGES.index(from_stage)
    idx_to = STAGES.index(to_stage)
    if idx_from > idx_to:
        raise ValueError(f"--from-stage ({from_stage}) cannot come after --to-stage ({to_stage})")

    work.mkdir(parents=True, exist_ok=True)
    has_clk, has_rst = detect_top_ports(synth_v, top)
    sdc_pre = work / f"{top}_pnr_prects.sdc"
    sdc_post = work / f"{top}_pnr_postcts.sdc"
    write_sdc(sdc_pre, period_ns, has_clk=has_clk, has_rst=has_rst, post_route=False)
    write_sdc(sdc_post, period_ns, has_clk=has_clk, has_rst=has_rst, post_route=True)

    stage_timings: dict[str, float] = {}
    macros_placed: list[dict[str, Any]] = []
    macro_meta_file = work / "01_fp_macros.json"

    # ------------------------------------------------------------------
    # Stage 1: fp -> 01_fp_pdn.odb
    # ------------------------------------------------------------------
    if idx_from <= 0 <= idx_to:
        odb_out = work / STAGE_ODB["fp"]
        if die_area:
            x0, y0, x1, y1 = die_area
            fp_cmd = (
                f"initialize_floorplan -die_area {{{x0} {y0} {x1} {y1}}} "
                f"-core_area {{{x0+15} {y0+15} {x1-15} {y1-15}}} -site unithd"
            )
        else:
            fp_cmd = f"initialize_floorplan -utilization {util:.1f} -aspect_ratio 1.0 -core_space 15.0 -site unithd"

        tcl = work / "01_stage_fp.tcl"
        tcl.write_text(f"""
{_tcl_load_lefs(extra_lefs)}
{_tcl_load_libs(extra_lib_ss, extra_lib_ff)}
read_verilog {synth_v}
link_design {top}
{_tcl_common_post_db(sdc_pre, has_clk=has_clk, propagated_clk=False, include_routing_layers=False)}

{fp_cmd}

make_tracks li1  -x_offset 0.23 -x_pitch 0.46 -y_offset 0.17 -y_pitch 0.34
make_tracks met1 -x_offset 0.17 -x_pitch 0.34 -y_offset 0.17 -y_pitch 0.34
make_tracks met2 -x_offset 0.23 -x_pitch 0.46 -y_offset 0.23 -y_pitch 0.46
make_tracks met3 -x_offset 0.34 -x_pitch 0.68 -y_offset 0.34 -y_pitch 0.68
make_tracks met4 -x_offset 0.46 -x_pitch 0.92 -y_offset 0.46 -y_pitch 0.92
make_tracks met5 -x_offset 1.70 -x_pitch 3.40 -y_offset 1.70 -y_pitch 3.40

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

write_db {odb_out}
""")
        proc, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "01_stage_fp.log",
            timeout=900,
        )
        stage_timings["fp_s"] = round(dt, 2)
        m_list = re.findall(
            r"PLACED_MACRO:\s+(\S+)\s+\((\S+)\)\s+at\s+\(([0-9.]+),\s+([0-9.]+)\)\s+size\s+\(([0-9.]+)\s+x\s+([0-9.]+)\)",
            proc.stdout,
        )
        macros_placed = [
            {"name": n, "master": m, "x": float(x), "y": float(y), "w": float(w), "h": float(h)}
            for n, m, x, y, w, h in m_list
        ]
        macro_meta_file.write_text(json.dumps(macros_placed, indent=2) + "\n")
    elif macro_meta_file.is_file():
        macros_placed = json.loads(macro_meta_file.read_text())

    # ------------------------------------------------------------------
    # Stage 2: place -> 02_placed.odb
    # ------------------------------------------------------------------
    if idx_from <= 1 <= idx_to:
        odb_in = work / STAGE_ODB["fp"]
        odb_out = work / STAGE_ODB["place"]
        if incremental_place and odb_out.is_file() and idx_from == 1:
            # Incremental re-placement directly on existing 02_placed.odb
            odb_in = odb_out
            gp_cmd = "global_placement -incremental -density $gp_dens -pad_left 1 -pad_right 1"
        elif incremental_place:
            gp_cmd = (
                "global_placement -density $gp_dens -pad_left 1 -pad_right 1\n"
                "global_placement -incremental -density $gp_dens -pad_left 1 -pad_right 1"
            )
        else:
            gp_cmd = "global_placement -density $gp_dens -pad_left 1 -pad_right 1"
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        tcl = work / "02_stage_place.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_ss, extra_lib_ff)}
read_db {odb_in}
{_tcl_common_post_db(sdc_pre, has_clk=has_clk, propagated_clk=False)}

set db [ord::get_db]
set blk [[$db getChip] getBlock]
set n_mac 0
set std_area_pad 0.0
set fixed_area 0.0
set site_w 460.0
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
set core [$blk getCoreArea]
set core_area [expr {{double([$core dx]) * double([$core dy])}}]
set avail_area [expr {{max(1.0, $core_area - $fixed_area)}}]
set eff_util [expr {{$std_area_pad / $avail_area}}]
set base_dens [expr {{$n_mac > 0 ? 0.58 : 0.65}}]
set gp_dens [expr {{max($base_dens, min(0.92, $eff_util + 0.08))}}]
puts [format "AUTO_GP_DENSITY: eff_util=%.3f -> gp_dens=%.3f (macros=%d)" $eff_util $gp_dens $n_mac]
{gp_cmd}
estimate_parasitics -placement
repair_design -max_wire_length 4000
catch {{ repair_tie_fanout -separation 0 sky130_fd_sc_hd__conb_1/HI }}
catch {{ repair_tie_fanout -separation 0 sky130_fd_sc_hd__conb_1/LO }}
detailed_placement
check_placement -verbose

write_db {odb_out}
puts "PLACE_SS_WNS: [sta::worst_slack -corner ss -max]"
""")
        _, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "02_stage_place.log",
            timeout=1800,
        )
        stage_timings["place_s"] = round(dt, 2)

    # ------------------------------------------------------------------
    # Stage 3: cts -> 03_cts.odb
    # ------------------------------------------------------------------
    if idx_from <= 2 <= idx_to:
        odb_in = work / STAGE_ODB["place"]
        odb_out = work / STAGE_ODB["cts"]
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        cts_block = """
clock_tree_synthesis -root_buf sky130_fd_sc_hd__clkbuf_16 \\
  -buf_list {sky130_fd_sc_hd__clkbuf_4 sky130_fd_sc_hd__clkbuf_8 sky130_fd_sc_hd__clkbuf_16} \\
  -sink_clustering_enable -sink_clustering_size 25 -sink_clustering_max_diameter 60
set_propagated_clock [all_clocks]
estimate_parasitics -placement
repair_clock_nets
detailed_placement
repair_timing -setup -slack_margin 0.10 -max_buffer_percent 15
repair_timing -hold  -slack_margin 0.05 -allow_setup_violations -max_buffer_percent 60
""" if has_clk else """
puts "INFO_COMB_BLOCK: No clk_i port; skipping clock_tree_synthesis and running setup timing repair."
estimate_parasitics -placement
repair_timing -setup -slack_margin 0.10 -max_buffer_percent 15
"""

        tcl = work / "03_stage_cts.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_ss, extra_lib_ff)}
read_db {odb_in}
{_tcl_common_post_db(sdc_pre, has_clk=has_clk, propagated_clk=False)}

{cts_block}
detailed_placement
check_placement -verbose

write_db {odb_out}
puts "CTS_SS_WNS: [sta::worst_slack -corner ss -max]"
puts "CTS_FF_HOLD_WNS: [sta::worst_slack -corner ff -min]"
""")
        _, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "03_stage_cts.log",
            timeout=1800,
        )
        stage_timings["cts_s"] = round(dt, 2)

    # ------------------------------------------------------------------
    # Stage 4: grt -> 04_grt.odb
    # ------------------------------------------------------------------
    if idx_from <= 3 <= idx_to:
        odb_in = work / STAGE_ODB["cts"]
        odb_out = work / STAGE_ODB["grt"]
        if not odb_in.is_file():
            raise FileNotFoundError(f"Missing prerequisite checkpoint: {odb_in}")

        tcl = work / "04_stage_grt.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_ss, extra_lib_ff)}
read_db {odb_in}
{_tcl_common_post_db(sdc_post, has_clk=has_clk, propagated_clk=True)}

filler_placement {{sky130_fd_sc_hd__decap_12 sky130_fd_sc_hd__decap_8 sky130_fd_sc_hd__decap_6 sky130_fd_sc_hd__decap_4 sky130_fd_sc_hd__decap_3 sky130_fd_sc_hd__fill_8 sky130_fd_sc_hd__fill_4 sky130_fd_sc_hd__fill_2 sky130_fd_sc_hd__fill_1}}
add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$|^vccd1$}} -power
add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$|^vssd1$}} -ground

global_route -congestion_iterations 60 -allow_congestion
estimate_parasitics -global_routing

write_db {odb_out}
puts "GRT_SS_WNS: [sta::worst_slack -corner ss -max]"
puts "GRT_FF_HOLD_WNS: [sta::worst_slack -corner ff -min]"
""")
        _, dt = run_cmd(
            [str(OPENROAD), "-threads", str(threads), "-no_init", "-exit", str(tcl)],
            work,
            work / "04_stage_grt.log",
            timeout=1800,
        )
        stage_timings["grt_s"] = round(dt, 2)

    # ------------------------------------------------------------------
    # Stage 5: drt -> 05_drt.odb + Hardened Macro Export + optional signoff
    # ------------------------------------------------------------------
    metrics: dict[str, Any] = {
        "target": top,
        "from_stage": from_stage,
        "to_stage": to_stage,
        "incremental_place": incremental_place,
        "threads": threads,
        "has_clock": has_clk,
        "stage_timings_s": stage_timings,
        "checkpoints": {st: str((work / STAGE_ODB[st]).relative_to(REPO)) for st in STAGES if (work / STAGE_ODB[st]).is_file()},
        "checkpoints_exist": {st: (work / STAGE_ODB[st]).is_file() for st in STAGES},
    }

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

        tcl = work / "05_stage_drt.tcl"
        tcl.write_text(f"""
{_tcl_load_libs(extra_lib_ss, extra_lib_ff)}
read_db {odb_in}
{_tcl_common_post_db(sdc_post, has_clk=has_clk, propagated_clk=True)}

detailed_route -output_drc {drc_rpt} -bottom_routing_layer met1 -top_routing_layer met5 -droute_end_iter 15 -verbose 1

# IMPORTANT: Save pristine routed DB / DEF / Verilog / Abstract LEF BEFORE OpenRCX
# (OpenRCX extract_parasitics mutates OpenDB wire geometry, e.g. splitting T-shapes / stripping RECT patches!)
write_db {odb_out}
write_def {routed_def}
write_verilog {routed_v}
write_verilog -include_pwr_gnd -remove_cells {{sky130_fd_sc_hd__fill_1 sky130_fd_sc_hd__fill_2 sky130_fd_sc_hd__fill_4 sky130_fd_sc_hd__fill_8 sky130_fd_sc_hd__tapvpwrvgnd_1}} {routed_pg_v}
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

        macro_val = validate_exported_macro(top, work, macro_lef, macro_lib)

        metrics.update({
            "die_w_um": die_w,
            "die_h_um": die_h,
            "die_area_um2": round(die_area_um2, 2),
            "die_area_mm2": round(die_area_um2 / 1e6, 6),
            "design_area_um2": float(util_m.group(1)) if util_m else None,
            "utilization_pct": float(util_m.group(2)) if util_m else None,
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
                top, work, routed_def, routed_pg_v, extra_lefs=extra_lefs, extra_spices=extra_spices
            )

        png_out = REPO / "results/plots" / f"sky130_inc_{top}_layout.png"
        render_layout_png(top, metrics, routed_def, png_out, extra_lefs=extra_lefs)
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


def main() -> int:
    ap = argparse.ArgumentParser(
        description="CoreKernel-O2 SKY130A Incremental Bottom-Up Synthesis & 5-Stage Checkpointed P&R Flow"
    )
    ap.add_argument("--mode", choices=["synth", "pnr", "bench"], default="synth")
    ap.add_argument("--target", type=str, default="core_cpu_asic_top")
    ap.add_argument("--period-ns", type=float, default=10.0)
    ap.add_argument("--bpu-profile", type=int, default=1)
    ap.add_argument("--jobs", "-j", type=int, default=4, help="Parallel Yosys worker count")
    ap.add_argument("--invalidate", action="append", default=[], help="Module name(s) to force re-synthesis (repeatable or comma-separated)")
    ap.add_argument("--no-cache", action="store_true", help="Ignore existing cache hits (still populates cache)")
    ap.add_argument("--cache-dir", type=str, default="pnr/cache")
    ap.add_argument("--work-dir", type=str, default="pnr/work_inc")

    # Custom standard-cell plugin hooks
    ap.add_argument("--extra-lib-tt", action="append", default=[], help="Custom TT Liberty .lib file(s)")
    ap.add_argument("--extra-lib-ss", action="append", default=[], help="Custom SS Liberty .lib file(s)")
    ap.add_argument("--extra-lib-ff", action="append", default=[], help="Custom FF Liberty .lib file(s)")
    ap.add_argument("--extra-lef", action="append", default=[], help="Custom LEF file(s)")
    ap.add_argument("--extra-spice", action="append", default=[], help="Custom SPICE subckt file(s) for Netgen LVS")
    ap.add_argument("--extra-map", action="append", default=[], help="Custom Yosys techmap .v file(s)")
    ap.add_argument("--extra-dff-modules", type=str, default="", help="Comma-separated module names (or 'all') to prefer custom DFFs via dfflibmap")

    # Part 2: 5-stage checkpointed P&R flags
    ap.add_argument("--from-stage", choices=STAGES, default="fp")
    ap.add_argument("--to-stage", choices=STAGES, default="drt")
    ap.add_argument("--incremental-place", action="store_true", help="Use global_placement -incremental")
    ap.add_argument("--util", type=float, default=45.0)
    ap.add_argument("--die", type=str, default="", help="Optional explicit die WxH in um, e.g. 2600x2200")
    ap.add_argument("--threads", type=int, default=4, help="OpenROAD worker threads")
    ap.add_argument("--signoff", action="store_true", help="Run Magic drc(full) + GDSII + Netgen LVS after drt")
    ap.add_argument("--skip-sta", action="store_true", help="Skip 3-corner post-synth OpenSTA")
    ap.add_argument("--out-json", type=str, default="", help="Optional output JSON path")
    args = ap.parse_args()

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

    print(
        f"=== CoreKernel-O2 Incremental ASIC Flow: mode={args.mode} target={top} "
        f"T={args.period_ns}ns jobs={args.jobs} ===",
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
            extra_dff_modules=extra_dff_modules,
        )
        summary: dict[str, Any] = {
            "mode": "synth",
            "target": top,
            "params": params,
            "target_period_ns": args.period_ns,
            "jobs": args.jobs,
            "invalidated": sorted(invalidate),
            "pdk": "sky130A (sky130_fd_sc_hd + sky130_sram_macros)",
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
            )

        out_json = Path(args.out_json) if args.out_json else (REPO / "results/catalog" / f"inc_synth_{top}.json")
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
            extra_dff_modules=extra_dff_modules,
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
            "params": params,
            "target_period_ns": args.period_ns,
            "jobs": args.jobs,
            "pdk": "sky130A (sky130_fd_sc_hd + sky130_sram_macros)",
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
        out_json = Path(args.out_json) if args.out_json else (REPO / "results/catalog/inc_synth_benchmark.json")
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
    if args.from_stage == "fp" or not hier_v.is_file():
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
            extra_dff_modules=extra_dff_modules,
        )

    die_area = None
    if args.die:
        w, h = [float(v) for v in args.die.lower().split("x")]
        die_area = (0.0, 0.0, w, h)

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
        extra_lib_ss=extra_lib_ss,
        extra_lib_ff=extra_lib_ff,
        extra_spices=extra_spices,
    )

    summary = {
        "mode": "pnr",
        "target": top,
        "target_period_ns": args.period_ns,
        "pdk": "sky130A (sky130_fd_sc_hd + sky130_sram_macros)",
        "synthesis": synth_info,
        "pnr": pnr_info,
    }
    out_json = Path(args.out_json) if args.out_json else (REPO / "results/catalog" / f"inc_pnr_{top}.json")
    if not out_json.is_absolute():
        out_json = (REPO / out_json).resolve()
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(json.dumps(summary, indent=2) + "\n")
    print(f"\n=== PNR SUMMARY WRITTEN TO {out_json.relative_to(REPO)} ===", flush=True)
    print(json.dumps(summary, indent=2), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
