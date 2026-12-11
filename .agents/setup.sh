#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS_ROOT="$HOME/fpga-tools"
ENV_FILE="$HOME/.gamebub-fpga-env.sh"

# Pinned open-source FPGA & HDL toolchain versions (Linux x86_64)
OPENXC7_VERSION="2026-11-19"
OPENXC7_URL="https://github.com/cavearr/toolchain-openxc7-releases/releases/download/${OPENXC7_VERSION}/openxc7-toolchain-linux-x86-64-20261119.tgz"
OPENXC7_SHA256="ef11527014cec4b2ebef4014461080c2d7f820f13595b280a0142c9d58e8f5dc"

OSSC_VERSION="2026-12-11"
OSSC_URL="https://github.com/YosysHQ/oss-cad-suite-build/releases/download/${OSSC_VERSION}/oss-cad-suite-linux-x64-20261211.tgz"
OSSC_SHA256="3785d19e74ea2fece2366f6778c313aef08910e5097d9f685ace2b5ab90dcfa9"

MILL_VERSION="1.4.1"
MILL_URL="https://maven-central.storage-download.googleapis.com/maven2/com/lihaoyi/mill-dist/${MILL_VERSION}/mill-dist-${MILL_VERSION}.exe"
MILL_SHA256="8f35933b3734c5591504bbb239feec5830904fc1f5a397cdeac972fe377a0855"
MILL_CACHE_BIN="$HOME/.cache/mill/download/${MILL_VERSION}"

# 1. Ensure Git submodules (gamebub/framework and MegaDrive_MiSTer) are initialized
if [ -d "$REPO_ROOT/.git" ] || [ -f "$REPO_ROOT/.git" ]; then
  git -C "$REPO_ROOT" submodule update --init --recursive
fi

# 2. Install missing Ubuntu packages needed for simulation, C++/SDL2, and Python venvs
missing_pkgs=()
for pkg in curl tar xz-utils patch make gcc g++ ccache ninja-build pkg-config libsdl2-dev zlib1g-dev libbz2-dev python3-dev python3-venv; do
  dpkg -s "$pkg" >/dev/null 2>&1 || missing_pkgs+=("$pkg")
done
if ! command -v java >/dev/null 2>&1; then
  missing_pkgs+=(openjdk-21-jdk-headless)
fi
if [ "${#missing_pkgs[@]}" -gt 0 ]; then
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing_pkgs[@]}"
fi

mkdir -p "$TOOLS_ROOT/downloads" "$TOOLS_ROOT/bin"

# 3. Install pinned openXC7 (nextpnr-xilinx, prjxray-db for xc7a100tcsg324-1, fasm2frames, xc7frames2bit)
OPENXC7_DIR="$TOOLS_ROOT/openxc7"
if [ ! -x "$OPENXC7_DIR/bin/nextpnr-xilinx" ] || [ "$(cat "$OPENXC7_DIR/.installed-version" 2>/dev/null || true)" != "$OPENXC7_VERSION" ]; then
  tmp_tgz="$TOOLS_ROOT/downloads/openxc7-${OPENXC7_VERSION}.tgz"
  curl -fsSL --retry 3 -o "$tmp_tgz" "$OPENXC7_URL"
  echo "${OPENXC7_SHA256}  ${tmp_tgz}" | sha256sum --check --status
  rm -rf "$OPENXC7_DIR"
  mkdir -p "$OPENXC7_DIR"
  tar -xzf "$tmp_tgz" -C "$OPENXC7_DIR"
  printf '%s\n' "$OPENXC7_VERSION" > "$OPENXC7_DIR/.installed-version"
  rm -f "$tmp_tgz"
fi

# 4. Install pinned OSS CAD Suite (Yosys + slang + ghdl plugins, Verilator, Icarus Verilog, GHDL)
OSSC_DIR="$TOOLS_ROOT/oss-cad-suite"
if [ ! -x "$OSSC_DIR/bin/yosys" ] || [ "$(cat "$OSSC_DIR/.installed-version" 2>/dev/null || true)" != "$OSSC_VERSION" ]; then
  tmp_tgz="$TOOLS_ROOT/downloads/oss-cad-suite-${OSSC_VERSION}.tgz"
  curl -fsSL --retry 3 -o "$tmp_tgz" "$OSSC_URL"
  echo "${OSSC_SHA256}  ${tmp_tgz}" | sha256sum --check --status
  rm -rf "$OSSC_DIR"
  tar -xzf "$tmp_tgz" -C "$TOOLS_ROOT"
  printf '%s\n' "$OSSC_VERSION" > "$OSSC_DIR/.installed-version"
  rm -f "$tmp_tgz"
fi

# 5. Create isolated FPGA Python virtual environment (independent of ESP-IDF)
VENV_DIR="$TOOLS_ROOT/venv"
if [ ! -x "$VENV_DIR/bin/python3" ]; then
  /usr/bin/python3 -m venv "$VENV_DIR"
fi
if ! "$VENV_DIR/bin/python3" -c "import edalize, heatshrink2, pytest, PIL, numpy" >/dev/null 2>&1; then
  "$VENV_DIR/bin/pip" install --quiet --upgrade pip
  "$VENV_DIR/bin/pip" install --quiet edalize==0.6.7 heatshrink2 pytest pillow numpy
fi

cat > "$TOOLS_ROOT/bin/fpga-python" <<'EOF'
#!/usr/bin/env bash
exec "$HOME/fpga-tools/venv/bin/python3" "$@"
EOF
cat > "$TOOLS_ROOT/bin/fpga-pytest" <<'EOF'
#!/usr/bin/env bash
exec "$HOME/fpga-tools/venv/bin/pytest" "$@"
EOF
chmod +x "$TOOLS_ROOT/bin/fpga-python" "$TOOLS_ROOT/bin/fpga-pytest"

# 6. Pre-cache Mill binary and route Coursier through Google's Maven Central mirror (avoids 429s)
mkdir -p "$(dirname "$MILL_CACHE_BIN")" "$HOME/.config/coursier"
if [ ! -s "$MILL_CACHE_BIN" ] || ! echo "${MILL_SHA256}  ${MILL_CACHE_BIN}" | sha256sum --check --status 2>/dev/null; then
  curl -fsSL --retry 3 -o "$MILL_CACHE_BIN" "$MILL_URL"
  echo "${MILL_SHA256}  ${MILL_CACHE_BIN}" | sha256sum --check --status
  chmod +x "$MILL_CACHE_BIN"
fi

cat > "$HOME/.config/coursier/mirror.properties" <<'EOF'
central.from=https://repo1.maven.org/maven2
central.to=https://maven-central.storage-download.googleapis.com/maven2
EOF

# 7. Persist environment exports for both interactive and non-interactive shells
sed -i '/case \$- in/,/esac/d' "$HOME/.bashrc" 2>/dev/null || true

cat > "$ENV_FILE" <<'EOF'
export OPENXC7_ROOT="$HOME/fpga-tools/openxc7"
export OSS_CAD_SUITE_ROOT="$HOME/fpga-tools/oss-cad-suite"
export FPGA_VENV="$HOME/fpga-tools/venv"
export FPGA_PYTHON="$FPGA_VENV/bin/python3"
export PRJXRAY_DB_DIR="$OPENXC7_ROOT/share/nextpnr/external/prjxray-db"
export VERILATOR_ROOT="$OSS_CAD_SUITE_ROOT/share/verilator"
export GHDL_PREFIX="$OSS_CAD_SUITE_ROOT/lib/ghdl"
export COURSIER_MIRRORS="$HOME/.config/coursier/mirror.properties"

if [[ ":$PATH:" != *":$OPENXC7_ROOT/bin:"* ]]; then
  export PATH="$HOME/fpga-tools/bin:$OPENXC7_ROOT/bin:$OSS_CAD_SUITE_ROOT/bin:$PATH"
fi
if [ -z "${IDF_PYTHON_ENV_PATH:-}" ] && [[ ":$PATH:" != *":$FPGA_VENV/bin:"* ]]; then
  export PATH="$FPGA_VENV/bin:$PATH"
fi
EOF

bashrc_line='[ -f "$HOME/.gamebub-fpga-env.sh" ] && source "$HOME/.gamebub-fpga-env.sh"'
grep -qxF "$bashrc_line" "$HOME/.bashrc" || echo "$bashrc_line" >> "$HOME/.bashrc"

# 8. Quick verification
# shellcheck disable=SC1090
source "$ENV_FILE"
for cmd in yosys verilator iverilog ghdl slang nextpnr-xilinx fasm2frames xc7frames2bit fpga-python java; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required tool on PATH: $cmd" >&2; exit 1; }
done
fpga-python -c "import edalize, heatshrink2, pytest, PIL, numpy"
echo "Gamebub-MegaDrive-Core environment setup complete."
