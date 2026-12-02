#!/usr/bin/env python3
"""CoreKernel-O2 environment & EDA preflight doctor."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
WORKSPACE_ROOT = REPO_ROOT.parent
TOOLS_DIRS = [
    p
    for p in (
        Path(os.environ["EDA_TOOLS_DIR"]) if os.environ.get("EDA_TOOLS_DIR") else None,
        Path(os.environ["TOOLS_DIR"]) if os.environ.get("TOOLS_DIR") else None,
        REPO_ROOT / ".tools",
        Path("/opt/eda_tools"),
    )
    if p is not None
]


def _resolve_pdk_root() -> Path:
    if os.environ.get("PDK_ROOT"):
        return Path(os.environ["PDK_ROOT"])
    for cand in (Path("/opt/eda_pdk"), Path.home() / ".volare"):
        if (cand / "sky130A").is_dir():
            return cand
    return Path.home() / ".volare"


def run_first_line(
    cmd: list[str], env: dict[str, str] | None = None, stdin_text: str | None = None
) -> tuple[bool, str]:
    try:
        proc = subprocess.run(
            cmd,
            input=stdin_text,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=10,
            env=env,
            check=False,
        )
        lines = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
        msg = lines[0] if lines else f"exit={proc.returncode}"
        return proc.returncode == 0, msg
    except Exception as exc:
        return False, str(exc)


def resolve_bin(preferred: list[str]) -> str | None:
    for cand in preferred:
        p = Path(cand)
        if p.is_absolute():
            if p.is_file() and os.access(p, os.X_OK):
                return str(p)
        else:
            found = shutil.which(cand)
            if found:
                return found
    return None


def main() -> int:
    print("=== CoreKernel-O2 Environment Doctor ===")
    pdk_root = _resolve_pdk_root()
    pdk = pdk_root / "sky130A"

    checks: list[tuple[str, bool, str, bool]] = []  # (name, ok, detail, required)

    # 1. Core simulation & synthesis tools
    sv2v_cands = [str(d / "bin/sv2v") for d in TOOLS_DIRS] + [str(d / "sv2v/sv2v") for d in TOOLS_DIRS] + ["sv2v"]
    riscv_cands = (
        [str(d / "riscv-gcc/bin/riscv-none-elf-gcc") for d in TOOLS_DIRS]
        + ["riscv-none-elf-gcc", "riscv32-unknown-elf-gcc", "riscv64-unknown-elf-gcc", "riscv64-linux-gnu-gcc"]
    )
    dtc_cands = [str(d / "bin/dtc") for d in TOOLS_DIRS] + [str(d / "dtc/usr/bin/dtc") for d in TOOLS_DIRS] + ["dtc"]
    tool_specs = [
        ("verilator", ["verilator"], ["--version"], True),
        ("g++", ["g++"], ["--version"], True),
        ("yosys (>=0.38)", ["/opt/eda_pnr/envs/pnr/bin/yosys", "yosys"], ["-V"], True),
        ("sv2v", sv2v_cands, ["--version"], True),
        ("openroad", ["/opt/eda_pnr/envs/pnr/bin/openroad", "openroad"], ["-version"], True),
        ("opensta", ["/opt/eda_pnr/envs/pnr/bin/sta", "sta"], ["-version"], False),
        ("magic", ["magic"], ["-dnull", "-noconsole", "--version"], False),
        ("netgen", ["netgen"], ["-batch"], False),
        ("klayout", ["klayout"], ["-v"], False),
        ("vcs (optional)", ["vcs"], ["-ID"], False),
        ("riscv-gcc", riscv_cands, ["--version"], False),
        ("dtc", dtc_cands, ["--version"], False),
    ]

    for name, cands, args, req in tool_specs:
        exe = resolve_bin(cands)
        if not exe:
            checks.append((name, False, "NOT FOUND", req))
            continue
        env = os.environ.copy()
        if name == "dtc":
            for d in TOOLS_DIRS:
                dtc_lib = d / "dtc/usr/lib/x86_64-linux-gnu"
                if dtc_lib.is_dir():
                    env["LD_LIBRARY_PATH"] = f"{dtc_lib}:{env.get('LD_LIBRARY_PATH', '')}"
                    break
        stdin_txt = "puts Netgen_OK\nexit\n" if name == "netgen" else None
        ok, info = run_first_line([exe, *args], env=env, stdin_text=stdin_txt)
        if name.startswith("yosys") and "Yosys 0.9" in info:
            ok = False
            info += " (TOO OLD: need >=0.38)"
        checks.append((name, ok, f"{exe} -> {info}", req))

    # 2. SKY130A PDK & OpenRAM macros
    pdk_assets = [
        ("SKY130A stdcell lib (TT)", pdk / "libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib", True),
        ("SKY130A stdcell lib (SS)", pdk / "libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__ss_100C_1v60.lib", True),
        ("SKY130A HS lib (TT, opt)", pdk / "libs.ref/sky130_fd_sc_hs/lib/sky130_fd_sc_hs__tt_025C_1v80.lib", False),
        ("SKY130A OpenRAM 2KB 1RW1R", pdk / "libs.ref/sky130_sram_macros/lef/sky130_sram_2kbyte_1rw1r_32x512_8.lef", True),
        ("SKY130A OpenRAM 1KB 1RW1R", pdk / "libs.ref/sky130_sram_macros/lef/sky130_sram_1kbyte_1rw1r_32x256_8.lef", True),
        ("Sibling UART PHY (reuse)", WORKSPACE_ROOT / "ip/uart/rtls/uart_tx.v", False),
        ("Sibling APB Timer (opt)", WORKSPACE_ROOT / "ip/APB_TIMER/rtl/apb_timer.sv", False),
    ]
    for name, path, req in pdk_assets:
        checks.append((name, path.is_file(), str(path) if path.is_file() else f"MISSING ({path})", req))

    hard_fail = False
    for name, ok, detail, req in checks:
        tag = "PASS" if ok else ("FAIL" if req else "WARN")
        if not ok and req:
            hard_fail = True
        print(f"  [{tag:4s}] {name:26s} : {detail}")

    if hard_fail:
        print("\nDoctor FAILED: one or more required tools/PDK assets are missing.")
        return 1
    print("\nDoctor PASSED (required tools & SKY130A PDK ready).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
