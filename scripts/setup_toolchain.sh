#!/usr/bin/env bash
# Zero-sudo local RISC-V RV32 toolchain + dtc installer for CoreKernel-O2.
# Installs into <repo>/.tools/ (git-ignored) without touching system directories.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TOOLS_DIR="${TOOLS_DIR:-${REPO_ROOT}/.tools}"
mkdir -p "${TOOLS_DIR}/downloads"

XPACK_VER="${XPACK_VER:-15.2.0-1}"
XPACK_TAR="xpack-riscv-none-elf-gcc-${XPACK_VER}-linux-x64.tar.gz"
XPACK_URL="https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v${XPACK_VER}/${XPACK_TAR}"
XPACK_DEST="${TOOLS_DIR}/riscv-gcc"

install_dtc() {
  if [[ -x "${TOOLS_DIR}/dtc/usr/bin/dtc" ]] || command -v dtc >/dev/null 2>&1; then
    echo "[setup] dtc already available."
    return 0
  fi
  echo "[setup] Downloading Ubuntu device-tree-compiler (dtc) without sudo..."
  local tmpd="${TOOLS_DIR}/downloads/dtc_deb"
  rm -rf "${tmpd}" && mkdir -p "${tmpd}" "${TOOLS_DIR}/dtc"
  (cd "${tmpd}" && apt-get download device-tree-compiler)
  local deb
  deb="$(ls "${tmpd}"/device-tree-compiler_*.deb | head -n 1)"
  dpkg-deb -x "${deb}" "${TOOLS_DIR}/dtc"
  # Also fetch libfdt1 if needed by dtc
  if ! "${TOOLS_DIR}/dtc/usr/bin/dtc" --version >/dev/null 2>&1; then
    (cd "${tmpd}" && apt-get download libfdt1)
    local fdt_deb
    fdt_deb="$(ls "${tmpd}"/libfdt1_*.deb | head -n 1)"
    dpkg-deb -x "${fdt_deb}" "${TOOLS_DIR}/dtc"
  fi
  echo "[setup] dtc installed at ${TOOLS_DIR}/dtc/usr/bin/dtc"
}

install_riscv_gcc() {
  if [[ -x "${XPACK_DEST}/bin/riscv-none-elf-gcc" ]]; then
    echo "[setup] xPack riscv-none-elf-gcc already installed at ${XPACK_DEST}."
    return 0
  fi
  echo "[setup] Downloading ${XPACK_TAR}..."
  local tar_path="${TOOLS_DIR}/downloads/${XPACK_TAR}"
  curl -fL --retry 3 --retry-delay 2 -C - -o "${tar_path}" "${XPACK_URL}"
  echo "[setup] Extracting ${XPACK_TAR}..."
  local stage="${TOOLS_DIR}/downloads/xpack_stage"
  rm -rf "${stage}" "${XPACK_DEST}" && mkdir -p "${stage}"
  tar -xzf "${tar_path}" -C "${stage}"
  local topdir
  topdir="$(find "${stage}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  mv "${topdir}" "${XPACK_DEST}"
  rm -rf "${stage}" "${tar_path}"
  echo "[setup] Verifying riscv-none-elf-gcc..."
  "${XPACK_DEST}/bin/riscv-none-elf-gcc" --version | head -n 2
}

install_sv2v() {
  if [[ -x "${TOOLS_DIR}/sv2v/sv2v" ]] || command -v sv2v >/dev/null 2>&1; then
    echo "[setup] sv2v already available."
    return 0
  fi
  echo "[setup] Installing sv2v v0.0.11 (Ubuntu 20.04 GLIBC compatible)..."
  local zip_path="${TOOLS_DIR}/downloads/sv2v-Linux.zip"
  curl -fL --retry 3 -o "${zip_path}" \
    "https://github.com/zachjs/sv2v/releases/download/v0.0.11/sv2v-Linux.zip"
  mkdir -p "${TOOLS_DIR}/sv2v"
  python3 - "${zip_path}" "${TOOLS_DIR}/sv2v/sv2v" <<'PY'
import sys, zipfile, os
with zipfile.ZipFile(sys.argv[1]) as z:
    for m in z.namelist():
        if m.endswith("/sv2v") or m == "sv2v":
            with open(sys.argv[2], "wb") as f:
                f.write(z.read(m))
            os.chmod(sys.argv[2], 0o755)
            break
PY
  rm -f "${zip_path}"
  "${TOOLS_DIR}/sv2v/sv2v" --version
}

install_sv2v
install_dtc
install_riscv_gcc
echo "[setup] Done. Run 'make doctor' to inspect full environment."
