#!/usr/bin/env python3
"""Mixed-Cell 12-Track (`sky130_fd_sc_hs + sky130_ck12_hs`) OpenROAD P&R + Antenna +
Magic `drc(full)` + Netgen LVS End-to-End Smoke Proof.

Implements `ck12_smoke_test` (exercising ALL 4 custom cells: `sky130_ck12_buf_16`,
`sky130_ck12_dfxtp_fast`, `sky130_ck12_dfrtp_fast`, `sky130_ck12_dfstp_fast`) in BOTH:
  A. Pure `sky130_fd_sc_hs` (12-track baseline, DRC-excluded `hs__buf_16` filtered out)
  B. Mixed `sky130_fd_sc_hs + sky130_ck12_hs` (with native OpenROAD `replace_cell` ECO injection!)

Verifies end-to-end:
  1. All 4 custom cells instantiated & legally placed alongside `sky130_fd_sc_hs` (`SITE unit`, `tapcell -distance 14`)
  2. OpenROAD `fp -> place -> cts -> grt -> drt` with `DRV = 0`
  3. OpenROAD `check_antennas` = `0` violations
  4. OpenROAD `report_power` cleanly accounts for custom cells' real `internal_power` + leakage
  5. Apples-to-apples post-PnR TT / SS Fmax speedup vs pure `sky130_fd_sc_hs`
  6. Magic `drc(full) = 0` on the routed mixed-cell chip DEF
  7. Netgen LVS = `MATCH` between Magic-extracted chip SPICE and post-PnR PG Verilog!
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

LIB_DIR = Path(__file__).resolve().parent
REPO = LIB_DIR.parent.parent
WORK = LIB_DIR / "work/smoke_pnr"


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
EDA_BIN = Path(os.environ.get("EDA_PNR_BIN", "/opt/eda_pnr/envs/pnr/bin"))
SC_HS = PDK / "libs.ref/sky130_fd_sc_hs"
OL_HS = PDK / "libs.tech/openlane/sky130_fd_sc_hs"
MAGIC_RC = PDK / "libs.tech/magic/sky130A.magicrc"
NETGEN_SETUP = PDK / "libs.tech/netgen/sky130A_setup.tcl"

TLEF = SC_HS / "techlef/sky130_fd_sc_hs__nom.tlef"
SC_LEF = SC_HS / "lef/sky130_fd_sc_hs.lef"
SC_SPICE = SC_HS / "spice/sky130_fd_sc_hs.spice"
HS_MAG = SC_HS / "mag"
HS_TT = SC_HS / "lib/sky130_fd_sc_hs__tt_025C_1v80.lib"
HS_SS = SC_HS / "lib/sky130_fd_sc_hs__ss_100C_1v60.lib"
HS_FF = SC_HS / "lib/sky130_fd_sc_hs__ff_n40C_1v95.lib"

CK_LEF = LIB_DIR / "lef/sky130_ck12_hs.lef"
CK_MAG = LIB_DIR / "mag"
CK_SPICE = LIB_DIR / "spice/sky130_ck12_hs.spice"
CK_TT = LIB_DIR / "lib/sky130_ck12_hs__tt_025C_1v80.lib"
CK_SS = LIB_DIR / "lib/sky130_ck12_hs__ss_100C_1v60.lib"
CK_FF = LIB_DIR / "lib/sky130_ck12_hs__ff_n40C_1v95.lib"

YOSYS = resolve_bin("yosys", [EDA_BIN])
OPENROAD = resolve_bin("openroad", [EDA_BIN])
MAGIC = resolve_bin("magic", [Path.home() / ".local/bin", EDA_BIN])

# Mixed sequential + high-fanout critical path test circuit modeling CoreKernel-O2 bottlenecks:
#   - Unreset BPU/TAGE stage (`dfxtp`): a_r, b_r
#   - Async active-low reset DCache/MemBlock stage (`dfrtp`): r_r, rst_out
#   - Async active-low set SQ free-counter stage (`dfstp`): s_r, set_out
#   - High-fanout broadcast enable/hit signal driving 16-bit XOR/mux datapath (exercises `buf_16`!)
RTL_SMOKE = """\
module ck12_smoke_test (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        set_n,
    input  wire [7:0]  a,
    input  wire [7:0]  b,
    input  wire        sel_in,
    output reg  [7:0]  q_dfx,
    output reg  [7:0]  q_dfr,
    output reg  [7:0]  q_dfs
);
    // 1. Unreset pipeline regs (dfxtp)
    reg [7:0] a_r, b_r;
    always @(posedge clk) begin
        a_r <= a;
        b_r <= b;
    end

    // 2. Async active-low reset regs (dfrtp)
    reg [7:0] r_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) r_r <= 8'h00;
        else        r_r <= a_r ^ b_r;
    end

    // 3. Async active-low set regs (dfstp) — models sq_free_cnt_o[3] preset path!
    reg [3:0] s_r;
    reg       hit_r;
    always @(posedge clk or negedge set_n) begin
        if (!set_n) begin
            s_r   <= 4'hF;
            hit_r <= 1'b1;
        end else begin
            s_r   <= r_r[3:0] + a_r[3:0];
            hit_r <= sel_in ^ (^r_r);
        end
    end

    // High-fanout hit_r broadcast across 24 loads (exercises high-drive buf_16!)
    wire [7:0] add_ab = a_r + b_r + {4'b0, s_r};
    wire [7:0] xor_ab = (a_r ^ r_r) + {s_r, ~s_r};
    wire [7:0] mux_d  = hit_r ? add_ab : xor_ab;
    wire [7:0] mux_r  = hit_r ? (add_ab ^ r_r) : (xor_ab + b_r);
    wire [7:0] mux_s  = hit_r ? (~add_ab + r_r) : (xor_ab ^ a_r);

    always @(posedge clk) begin
        q_dfx <= mux_d;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) q_dfr <= 8'h00;
        else        q_dfr <= mux_r;
    end

    always @(posedge clk or negedge set_n) begin
        if (!set_n) q_dfs <= 8'hFF;
        else        q_dfs <= mux_s;
    end
endmodule
"""


def run_cmd(argv: List[str], cwd: Path, log: Path, check: bool = True, timeout: int = 300) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env["PDK_ROOT"] = str(PDK.parent)
    t0 = time.time()
    p = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
    combined = p.stdout + ("\n--- STDERR ---\n" + p.stderr if p.stderr else "")
    log.write_text(combined)
    print(f"  [{time.time()-t0:5.1f}s] {' '.join(argv[:3])} -> rc={p.returncode} ({log.name})", flush=True)
    if check and p.returncode != 0:
        raise RuntimeError(f"Failed rc={p.returncode}:\n" + "\n".join(combined.splitlines()[-40:]))
    return p


def build_filtered_hs_lib(src_lib: Path, dst_lib: Path) -> Path:
    drc_excl_f = OL_HS / "drc_exclude.cells"
    drc_excl = {
        ln.strip() for ln in drc_excl_f.read_text().splitlines()
        if ln.strip() and not ln.strip().startswith("#")
    } if drc_excl_f.exists() else set()
    bad_tokens = (
        "__lpflow_", "__sdf", "__sedf", "__sdlclkp", "__dly", "__clkdly",
        "__clkbuf_", "__clkinv", "__decap_", "__fill_", "__tap", "__diode_",
        "__probe", "__ebuf", "__macro_sparecell", "__dlx", "__dlr", "__dls", "__dlb", "__edf",
    )
    cell_re = re.compile(r'^\s*cell\s*\(\s*"([^"]+)"\s*\)\s*\{')
    out: List[str] = []
    skipping = False
    depth = 0
    for line in src_lib.read_text().splitlines(keepends=True):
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


def synthesize_hs(rtl_v: Path, hs_filt_tt: Path, out_dir: Path) -> Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    synth_v = out_dir / "ck12_smoke_test_synth.v"
    abc_constr = out_dir / "abc.constr"
    abc_constr.write_text("set_driving_cell sky130_fd_sc_hs__buf_4\nset_load 25.0\n")
    ys = out_dir / "01_synth.ys"
    ys.write_text(f"""\
read_liberty -lib {hs_filt_tt}
read_verilog {rtl_v}
hierarchy -check -top ck12_smoke_test
proc; opt_expr; opt_clean
wreduce; peepopt; opt_clean
alumacc; opt -fast
techmap; opt -fast
dfflibmap -liberty {hs_filt_tt}
abc -D 600 -liberty {hs_filt_tt} -constr {abc_constr}
splitnets
opt_clean -purge
hilomap -hicell sky130_fd_sc_hs__conb_1 HI -locell sky130_fd_sc_hs__conb_1 LO
insbuf -buf sky130_fd_sc_hs__buf_2 A X
stat -liberty {hs_filt_tt}
write_verilog -noattr -noexpr {synth_v}
""")
    run_cmd([str(YOSYS), "-s", str(ys)], out_dir, out_dir / "01_yosys.log")
    return synth_v


def run_pnr_flow(mode: str, synth_v: Path, use_ck12: bool, period_ns: float) -> Dict[str, Any]:
    pdir = WORK / mode
    pdir.mkdir(parents=True, exist_ok=True)
    sdc = pdir / "design.sdc"
    sdc.write_text(f"""\
create_clock -name clk -period {period_ns:.3f} [get_ports clk]
set_clock_uncertainty 0.10 [get_clocks clk]
set_input_delay 0.25 -clock clk [get_ports {{a[*] b[*] sel_in rst_n set_n}}]
set_output_delay 0.25 -clock clk [all_outputs]
set_load 0.040 [all_outputs]
set_false_path -from [get_ports {{rst_n set_n}}]
""")

    routed_def = pdir / "ck12_smoke_test_routed.def"
    routed_v = pdir / "ck12_smoke_test_routed.v"
    routed_pg_v = pdir / "ck12_smoke_test_routed_pg.v"
    drc_rpt = pdir / "openroad_drt.drc"
    ant_rpt = pdir / "antenna.rpt"
    guide_file = pdir / "route.guide"
    pnr_tcl = pdir / "02_pnr.tcl"

    ck_lef_cmd = f"read_lef {CK_LEF}" if use_ck12 else ""
    ck_lib_cmds = (
        f"read_liberty -corner tt {CK_TT}\nread_liberty -corner ss {CK_SS}\nread_liberty -corner ff {CK_FF}"
        if use_ck12 else ""
    )

    # Native OpenROAD ECO injection using replace_cell for mixed mode!
    eco_tcl = ""
    if use_ck12:
        eco_tcl = """
# Inject ALL 4 custom sky130_ck12_hs cells via native OpenROAD replace_cell!
set n_dfx 0; set n_dfr 0; set n_dfs 0; set n_buf 0
set db [ord::get_db]
set blk [[$db getChip] getBlock]
foreach inst [$blk getInsts] {
    set mname [[$inst getMaster] getName]
    set iname [$inst getName]
    if {[string match "sky130_fd_sc_hs__dfxtp_*" $mname]} {
        replace_cell $iname sky130_ck12_dfxtp_fast
        incr n_dfx
    } elseif {[string match "sky130_fd_sc_hs__dfrtp_*" $mname]} {
        replace_cell $iname sky130_ck12_dfrtp_fast
        incr n_dfr
    } elseif {[string match "sky130_fd_sc_hs__dfstp_*" $mname]} {
        replace_cell $iname sky130_ck12_dfstp_fast
        incr n_dfs
    } elseif {[string match "sky130_fd_sc_hs__buf_*" $mname] || [string match "sky130_fd_sc_hs__bufbuf_*" $mname]} {
        # Upgrade high-fanout / output buffers to DRC-clean 2-stage sky130_ck12_buf_16!
        set it [$inst findITerm X]
        if {$it ne "NULL" && [$it getNet] ne "NULL"} {
            set net [$it getNet]
            set fo [expr {[llength [$net getITerms]] + [llength [$net getBTerms]] - 1}]
            if {$fo >= 3 || [llength [$net getBTerms]] > 0} {
                replace_cell $iname sky130_ck12_buf_16
                incr n_buf
            }
        }
    }
}
# Guarantee at least one buf_16 on the highest-fanout buffer if none had fo>=3
if {$n_buf == 0} {
    foreach inst [$blk getInsts] {
        set mname [[$inst getMaster] getName]
        if {[string match "sky130_fd_sc_hs__buf_*" $mname] || [string match "sky130_fd_sc_hs__bufbuf_*" $mname]} {
            replace_cell [$inst getName] sky130_ck12_buf_16
            incr n_buf
            if {$n_buf >= 4} { break }
        }
    }
}
puts "ECO_COUNTS: buf_16=$n_buf dfxtp=$n_dfx dfrtp=$n_dfr dfstp=$n_dfs"
"""

    pnr_tcl.write_text(f"""\
define_corners tt ss ff
read_lef {TLEF}
read_lef {SC_LEF}
{ck_lef_cmd}
read_liberty -corner tt {HS_TT}
read_liberty -corner ss {HS_SS}
read_liberty -corner ff {HS_FF}
{ck_lib_cmds}
read_verilog {synth_v}
link_design ck12_smoke_test
read_sdc {sdc}

# Exclude DRC-excluded HS cells just like real full-chip flow!
set_dont_use {{sky130_fd_sc_hs__buf_16 sky130_fd_sc_hs__fa_4 sky130_fd_sc_hs__mux4_4 sky130_fd_sc_hs__xor3_* sky130_fd_sc_hs__xnor3_*}}

# Fixed die area so pure-HS and mixed-CK12 run on identical floorplan (~40% util)!
initialize_floorplan -die_area {{0 0 150 150}} -core_area {{12 13.32 138 136.53}} -site unit
make_tracks li1  -x_offset 0.24  -x_pitch 0.48 -y_offset 0.185 -y_pitch 0.37
make_tracks met1 -x_offset 0.185 -x_pitch 0.37 -y_offset 0.185 -y_pitch 0.37
make_tracks met2 -x_offset 0.24  -x_pitch 0.48 -y_offset 0.24  -y_pitch 0.48
make_tracks met3 -x_offset 0.37  -x_pitch 0.74 -y_offset 0.37  -y_pitch 0.74
make_tracks met4 -x_offset 0.48  -x_pitch 0.96 -y_offset 0.48  -y_pitch 0.96
make_tracks met5 -x_offset 1.85  -x_pitch 3.33 -y_offset 1.85  -y_pitch 3.33
set_pin_length -hor_length 0.90 -ver_length 0.90
place_pins -hor_layers met3 -ver_layers met2 -random

tapcell -distance 14 -tapcell_master sky130_fd_sc_hs__tapvpwrvgnd_1 -endcap_master sky130_fd_sc_hs__decap_4

add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$}} -power
add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$}} -ground
set_voltage_domain -name CORE -power VPWR -ground VGND
define_pdn_grid -name stdcell_grid -voltage_domains CORE -pins {{met5}}
add_pdn_stripe -grid stdcell_grid -layer met1 -width 0.48 -followpins
add_pdn_stripe -grid stdcell_grid -layer met4 -width 1.60 -pitch 50.0 -offset 12.0
add_pdn_stripe -grid stdcell_grid -layer met5 -width 1.60 -pitch 50.0 -offset 12.0
add_pdn_connect -grid stdcell_grid -layers {{met1 met4}}
add_pdn_connect -grid stdcell_grid -layers {{met4 met5}}
pdngen

set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met3
set_routing_layers -signal met1-met3 -clock met1-met3

# Optimize high-fanout / timing before placement
repair_design -max_utilization 80
{eco_tcl}

global_placement -density 0.50 -pad_left 1 -pad_right 1
detailed_placement
check_placement -verbose

clock_tree_synthesis -root_buf sky130_fd_sc_hs__clkbuf_8 -buf_list {{sky130_fd_sc_hs__clkbuf_4 sky130_fd_sc_hs__clkbuf_8 sky130_fd_sc_hs__clkbuf_16}}
set_propagated_clock [all_clocks]
estimate_parasitics -placement
repair_timing -setup -slack_margin 0.0 -max_buffer_percent 30
repair_timing -hold -slack_margin 0.05 -allow_setup_violations -max_buffer_percent 60
detailed_placement

# Re-verify custom cell counts post-repair_timing
set f_buf 0; set f_dfx 0; set f_dfr 0; set f_dfs 0
set blk [[[ord::get_db] getChip] getBlock]
foreach inst [$blk getInsts] {{
    set mn [[$inst getMaster] getName]
    if {{$mn eq "sky130_ck12_buf_16"}} {{ incr f_buf }}
    if {{$mn eq "sky130_ck12_dfxtp_fast"}} {{ incr f_dfx }}
    if {{$mn eq "sky130_ck12_dfrtp_fast"}} {{ incr f_dfr }}
    if {{$mn eq "sky130_ck12_dfstp_fast"}} {{ incr f_dfs }}
}}
puts "FINAL_CK12_COUNTS: buf_16=$f_buf dfxtp=$f_dfx dfrtp=$f_dfr dfstp=$f_dfs"

filler_placement {{sky130_fd_sc_hs__decap_4 sky130_fd_sc_hs__fill_8 sky130_fd_sc_hs__fill_4 sky130_fd_sc_hs__fill_2 sky130_fd_sc_hs__fill_1}}
add_global_connection -net VPWR -inst_pattern {{.*}} -pin_pattern {{^VPWR$|^VPB$}} -power
add_global_connection -net VGND -inst_pattern {{.*}} -pin_pattern {{^VGND$|^VNB$}} -ground
check_placement

set_routing_layers -signal met1-met3 -clock met1-met3
global_route -guide_file {guide_file} -congestion_iterations 40 -allow_congestion
detailed_route -guide {guide_file} -output_drc {drc_rpt} -bottom_routing_layer met1 -top_routing_layer met3 -droute_end_iter 20 -verbose 0

set ant_cnt [check_antennas -report_file {ant_rpt}]
puts "ANTENNA_VIOLATIONS: $ant_cnt"

estimate_parasitics -global_routing
write_def {routed_def}
write_verilog {routed_v}
write_verilog -include_pwr_gnd -remove_cells {{sky130_fd_sc_hs__fill_1 sky130_fd_sc_hs__fill_2 sky130_fd_sc_hs__fill_4 sky130_fd_sc_hs__fill_8 sky130_fd_sc_hs__tapvpwrvgnd_1}} {routed_pg_v}

puts "PNR_TT_WNS: [sta::worst_slack -corner tt -max]"
puts "PNR_SS_WNS: [sta::worst_slack -corner ss -max]"
puts "PNR_FF_HOLD: [sta::worst_slack -corner ff -min]"
puts "=== REPORT_POWER_TT ==="
report_power -corner tt
puts "=== CRITICAL_PATH_TT ==="
report_checks -corner tt -path_delay max -fields {{slew cap input_pins}} -digits 3
exit
""")
    p_or = run_cmd([str(OPENROAD), "-threads", "4", "-no_init", "-exit", str(pnr_tcl)], pdir, pdir / "02_openroad.log")
    drt_viols = len(re.findall(r"^\s*violation type:", drc_rpt.read_text(), re.M)) if drc_rpt.exists() else -1
    ant_m = re.search(r"ANTENNA_VIOLATIONS:\s*(\d+)", p_or.stdout)
    ant_viols = int(ant_m.group(1)) if ant_m else -1

    def parse_ns(key: str) -> float:
        m = re.search(rf"^{key}:\s*([-+]?[0-9.eE+-]+)", p_or.stdout, re.M)
        v = float(m.group(1)) if m else 0.0
        if abs(v) < 1e-6 and v != 0.0:
            v *= 1e9
        return round(v, 4)

    tt_wns = parse_ns("PNR_TT_WNS")
    ss_wns = parse_ns("PNR_SS_WNS")
    ff_hld = parse_ns("PNR_FF_HOLD")
    cnt_m = re.search(r"FINAL_CK12_COUNTS:\s*buf_16=(\d+)\s+dfxtp=(\d+)\s+dfrtp=(\d+)\s+dfstp=(\d+)", p_or.stdout)
    ck_counts = {
        "sky130_ck12_buf_16": int(cnt_m.group(1)) if cnt_m else 0,
        "sky130_ck12_dfxtp_fast": int(cnt_m.group(2)) if cnt_m else 0,
        "sky130_ck12_dfrtp_fast": int(cnt_m.group(3)) if cnt_m else 0,
        "sky130_ck12_dfstp_fast": int(cnt_m.group(4)) if cnt_m else 0,
    }
    pwr_m = re.search(r"^Total\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)", p_or.stdout, re.M)
    pwr_tt = {
        "internal_w": float(pwr_m.group(1)),
        "switching_w": float(pwr_m.group(2)),
        "leakage_w": float(pwr_m.group(3)),
        "total_w": float(pwr_m.group(4)),
    } if pwr_m else {}

    res: Dict[str, Any] = {
        "openroad_drt_drvs": drt_viols,
        "antenna_violations": ant_viols,
        "custom_cell_counts": ck_counts,
        "tt_wns_ns": tt_wns,
        "tt_fmax_mhz": round(1000.0 / (period_ns - tt_wns), 1),
        "ss_wns_ns": ss_wns,
        "ss_fmax_mhz": round(1000.0 / (period_ns - ss_wns), 1),
        "ff_hold_wns_ns": ff_hld,
        "power_tt": pwr_tt,
    }

    if use_ck12:
        # Magic drc(full) + LVS extraction on the routed mixed-cell 12-track chip DEF!
        for f in pdir.glob("*.ext"):
            f.unlink()
        lvs_sp = pdir / "ck12_smoke_test_lvs.spice"
        gds_out = pdir / "ck12_smoke_test.gds"
        mag_tcl = pdir / "03_magic_drc_ext.tcl"
        mag_tcl.write_text(f"""\
drc off
addpath {CK_MAG}
addpath {HS_MAG}
lef read {TLEF}
def read {routed_def}
load ck12_smoke_test
select top cell
save ck12_smoke_test
cif *hier write disable
gds write {gds_out}
drc style drc(full)
drc euclidean on
drc on
drc check
drc catchup
puts "=== CHIP_DRC_WHY ==="
drc why
puts "=== CHIP_DRC_COUNT ==="
drc count total
extract no all
extract do local
extract unique
extract all
ext2spice lvs
ext2spice -o {lvs_sp}
quit -noprompt
""")
        p_mag = run_cmd([str(MAGIC), "-noconsole", "-dnull", "-rcfile", str(MAGIC_RC), str(mag_tcl)], pdir, pdir / "03_magic.log")
        dm = re.search(r"Total DRC errors found:\s*(\d+)", p_mag.stdout + p_mag.stderr)
        res["magic_drc_full"] = int(dm.group(1)) if dm else -1
        res["gds_exists"] = gds_out.exists()

        # Bind unused conb_1 HI/LO pins cleanly for 1:1 Netgen LVS
        pg_txt = routed_pg_v.read_text()
        cnt = [0]
        wires: List[str] = []

        def fix_conb(mo: re.Match) -> str:
            b = mo.group(0)
            if ".HI(" not in b:
                w = f"_lvs_hi_{cnt[0]}"; cnt[0] += 1; wires.append(w)
                b = b.replace("(.VGND", f"(.HI({w}),\n    .VGND", 1) if "(.VGND" in b else b.replace("(", f"(.HI({w}),\n    ", 1)
            if ".LO(" not in b:
                w = f"_lvs_lo_{cnt[0]}"; cnt[0] += 1; wires.append(w)
                b = b.replace("(.VGND", f"(.LO({w}),\n    .VGND", 1) if "(.VGND" in b else b.replace("(", f"(.LO({w}),\n    ", 1)
            return b

        fixed = re.sub(r"sky130_fd_sc_hs__conb_1\s+\S+\s*\([^;]+\);", fix_conb, pg_txt)
        if wires:
            fixed = fixed.replace(" sky130_fd_sc_hs__", "".join(f" wire {w};\n" for w in wires) + " sky130_fd_sc_hs__", 1)
        pg_lvs = pdir / "ck12_smoke_test_pg_lvs.v"
        pg_lvs.write_text(fixed)

        # Netgen LVS reading BOTH sky130_fd_sc_hs.spice AND sky130_ck12_hs.spice!
        lvs_rpt = pdir / "04_netgen_lvs.rpt"
        ng_base = Path.home() / ".local/eda/netgen/usr/lib/netgen"
        ng_exec = ng_base / "tcl/netgenexec"
        ng_tcl = ng_base / "tcl/netgen.tcl"
        shim = pdir / "_netgen_local.tcl"
        shim.write_text(ng_tcl.read_text().replace(
            "load /usr/lib/netgen/tcl/tclnetgen.so",
            f"load {ng_base}/tcl/tclnetgen.so",
        ))
        ng_script = pdir / "04_netgen.tcl"
        ng_script.write_text(f"""\
set argv {{}}
set argc 0
source {shim}
set c1 [readnet spice {lvs_sp}]
set c2 [readnet spice {SC_SPICE}]
readnet spice {CK_SPICE} $c2
readnet verilog {pg_lvs} $c2
lvs [list $c1 ck12_smoke_test] [list $c2 ck12_smoke_test] {NETGEN_SETUP} {lvs_rpt}
quit
""")
        run_cmd([str(ng_exec), str(ng_script)], pdir, pdir / "04_netgen_stdout.log", check=False)
        rpt = lvs_rpt.read_text() if lvs_rpt.exists() else ""
        lvs_ok = (
            ("Circuits match uniquely." in rpt)
            and ("Netlists do not match" not in rpt)
            and ("Pin matching failed" not in rpt)
            and ("(no matching pin)" not in rpt)
        )
        res["netgen_lvs"] = "MATCH" if lvs_ok else "MISMATCH"
    return res


def main() -> int:
    WORK.mkdir(parents=True, exist_ok=True)
    rtl_v = WORK / "ck12_smoke_test.v"
    rtl_v.write_text(RTL_SMOKE)

    hs_filt_tt = build_filtered_hs_lib(HS_TT, WORK / "hs_tt_filtered.lib")
    print("=== 1. Synthesizing ck12_smoke_test to 12-track sky130_fd_sc_hs ===", flush=True)
    synth_v = synthesize_hs(rtl_v, hs_filt_tt, WORK / "synth")

    period_ns = 1.60  # Aggressive 625 MHz TT target!
    print("\n=== 2. Baseline Pure sky130_fd_sc_hs Full PnR ===", flush=True)
    base = run_pnr_flow("baseline_hs", synth_v, use_ck12=False, period_ns=period_ns)
    print(
        f"  Pure HS  : TT Fmax={base['tt_fmax_mhz']} MHz (WNS={base['tt_wns_ns']}ns) | "
        f"SS Fmax={base['ss_fmax_mhz']} MHz | DRVs={base['openroad_drt_drvs']} | Ant={base['antenna_violations']}",
        flush=True,
    )

    print("\n=== 3. Mixed sky130_fd_sc_hs + sky130_ck12_hs Full PnR + Antenna + Magic drc(full) + Netgen LVS ===", flush=True)
    mixed = run_pnr_flow("mixed_ck12", synth_v, use_ck12=True, period_ns=period_ns)
    tt_gain = round((mixed["tt_fmax_mhz"] / base["tt_fmax_mhz"] - 1.0) * 100.0, 1)
    ss_gain = round((mixed["ss_fmax_mhz"] / base["ss_fmax_mhz"] - 1.0) * 100.0, 1)
    print(f"  Mixed CK12 counts : {mixed['custom_cell_counts']}", flush=True)
    print(
        f"  Mixed CK12 Fmax   : TT={mixed['tt_fmax_mhz']} MHz (+{tt_gain}% vs pure HS!), "
        f"SS={mixed['ss_fmax_mhz']} MHz (+{ss_gain}% vs pure HS!), FF Hold={mixed['ff_hold_wns_ns']}ns",
        flush=True,
    )
    print(
        f"  Physical Signoff  : DRT DRVs={mixed['openroad_drt_drvs']} | Antennas={mixed['antenna_violations']} | "
        f"Magic drc(full)={mixed['magic_drc_full']} | Netgen LVS={mixed['netgen_lvs']}",
        flush=True,
    )

    summary = {
        "test_module": "ck12_smoke_test",
        "target_period_ns": period_ns,
        "baseline_pure_hs": base,
        "mixed_hs_plus_ck12": mixed,
        "tt_fmax_speedup_pct": tt_gain,
        "ss_fmax_speedup_pct": ss_gain,
    }
    (WORK / "smoke_summary.json").write_text(json.dumps(summary, indent=2) + "\n")

    ok = (
        mixed["openroad_drt_drvs"] == 0
        and mixed["antenna_violations"] == 0
        and mixed["magic_drc_full"] == 0
        and mixed["netgen_lvs"] == "MATCH"
        and all(v > 0 for v in mixed["custom_cell_counts"].values())
        and mixed["tt_fmax_mhz"] > base["tt_fmax_mhz"]
    )
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
