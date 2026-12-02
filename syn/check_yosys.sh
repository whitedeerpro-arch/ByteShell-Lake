#!/usr/bin/env bash
# Portable Yosys 0.38+ synthesis gate (supports both LUT4 and SKY130A OpenRAM blackbox modes).
set -euo pipefail

MODE="${1:?usage: check_yosys.sh <lut4|sky130> <top_module> <yosys_bin> <inc_dir> <pdk_dir> <out_dir> <files...>}"
TOP="${2:?}"
YOSYS_BIN="${3:?}"
INC_DIR="${4:?}"
PDK_DIR="${5:?}"
OUT_DIR="${6:?}"
shift 6
RTL_FILES=("$@")

mkdir -p "${OUT_DIR}"
YS_FILE="${OUT_DIR}/${TOP}_${MODE}.ys"
LOG_FILE="${OUT_DIR}/${TOP}_${MODE}.log"
SV2V_OUT="${OUT_DIR}/${TOP}_${MODE}_sv2v.v"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EDA_TOOLS_DIR="${EDA_TOOLS_DIR:-/opt/eda_tools}"
SV2V_BIN="${SV2V_BIN:-}"
USE_SV2V=0
for _cand in \
  "${SV2V_BIN}" \
  "${SCRIPT_DIR}/../.tools/sv2v/sv2v" \
  "${EDA_TOOLS_DIR}/bin/sv2v" \
  "${EDA_TOOLS_DIR}/sv2v/sv2v"
do
  if [[ -n "${_cand}" && -x "${_cand}" ]]; then
    SV2V_BIN="${_cand}"
    USE_SV2V=1
    break
  fi
done
if [[ "${USE_SV2V}" == "0" ]] && command -v sv2v >/dev/null 2>&1; then
  SV2V_BIN="$(command -v sv2v)"
  USE_SV2V=1
fi

if [[ "${MODE}" == "lut4" ]]; then
  if [[ "${USE_SV2V}" == "1" ]]; then
    "${SV2V_BIN}" -DSYNTHESIS -I"${INC_DIR}" "${RTL_FILES[@]}" -w "${SV2V_OUT}"
    cat > "${YS_FILE}" <<EOF
read_verilog ${SV2V_OUT}
hierarchy -check -top ${TOP}
synth_ice40 -top ${TOP}
stat
EOF
  else
    {
      for f in "${RTL_FILES[@]}"; do
        echo "read_verilog -sv -DSYNTHESIS -I${INC_DIR} ${f}"
      done
      echo "hierarchy -check -top ${TOP}"
      echo "synth_ice40 -top ${TOP}"
      echo "stat"
    } > "${YS_FILE}"
  fi
elif [[ "${MODE}" == "sky130" ]]; then
  SC_LIB="${PDK_DIR}/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
  SRAM2K_LIB="${PDK_DIR}/libs.ref/sky130_sram_macros/lib/sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib"
  SRAM1K_LIB="${PDK_DIR}/libs.ref/sky130_sram_macros/lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib"
  if [[ "${USE_SV2V}" == "1" ]]; then
    "${SV2V_BIN}" -DSYNTHESIS -DTARGET_SKY130 -I"${INC_DIR}" "${RTL_FILES[@]}" -w "${SV2V_OUT}"
    cat > "${YS_FILE}" <<EOF
read_liberty -lib ${SC_LIB}
read_liberty -lib ${SRAM2K_LIB}
read_liberty -lib ${SRAM1K_LIB}
read_verilog ${SV2V_OUT}
hierarchy -check -top ${TOP}
proc; opt; fsm; opt; memory -nomap; opt; memory_map; opt
techmap; opt
dfflibmap -liberty ${SC_LIB}
abc -liberty ${SC_LIB}
clean -purge
stat -liberty ${SC_LIB}
EOF
  else
    {
      echo "read_liberty -lib ${SC_LIB}"
      echo "read_liberty -lib ${SRAM2K_LIB}"
      echo "read_liberty -lib ${SRAM1K_LIB}"
      for f in "${RTL_FILES[@]}"; do
        echo "read_verilog -sv -DSYNTHESIS -DTARGET_SKY130 -I${INC_DIR} ${f}"
      done
      echo "hierarchy -check -top ${TOP}"
      echo "proc; opt; fsm; opt; memory -nomap; opt; memory_map; opt"
      echo "techmap; opt"
      echo "dfflibmap -liberty ${SC_LIB}"
      echo "abc -liberty ${SC_LIB}"
      echo "clean -purge"
      echo "stat -liberty ${SC_LIB}"
    } > "${YS_FILE}"
  fi
else
  echo "Unknown mode: ${MODE}" >&2
  exit 2
fi

"${YOSYS_BIN}" -s "${YS_FILE}" > "${LOG_FILE}" 2>&1
echo "[yosys:${MODE}] PASS for ${TOP} (log: ${LOG_FILE})"
grep -E "Number of cells:|Chip area for module|SB_LUT4|SB_DFF|sky130_sram" "${LOG_FILE}" | tail -n 12 || true
