#!/usr/bin/env bash
# Installs what the tests need on an empty Ubuntu machine (24.04 or later, as root), about 10
# minutes on 4 CPUs: the RISC-V compiler, Verilator from source (Ubuntu's is too old), a
# Python environment with cocotb, and the compliance suites.
#
#   scripts/setup_ubuntu.sh && source build/tools/env.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS="$ROOT/build/tools"
VERILATOR=v5.040
mkdir -p "$TOOLS"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq || true                       # (an unreachable extra repository doesn't matter)
apt-get install -y -qq gcc-riscv64-unknown-elf git help2man perl python3-venv python3-dev flex \
    bison libfl-dev zlib1g-dev autoconf g++ make ccache tcl > "$TOOLS/apt.log" 2>&1

if [ ! -x "$TOOLS/verilator/bin/verilator" ]; then
  rm -rf "$TOOLS/verilator-src"
  git clone -q --depth 1 -b "$VERILATOR" https://github.com/verilator/verilator "$TOOLS/verilator-src"
  (cd "$TOOLS/verilator-src" && autoconf && ./configure --prefix="$TOOLS/verilator" &&
   make -j"$(nproc)" && make install) > "$TOOLS/verilator.log" 2>&1
  rm -rf "$TOOLS/verilator-src"
fi

[ -d "$TOOLS/venv" ] || python3 -m venv "$TOOLS/venv"
"$TOOLS/venv/bin/pip" install -q -r "$ROOT/requirements.txt"
echo "export PATH=\"$TOOLS/venv/bin:$TOOLS/verilator/bin:\$PATH\"" > "$TOOLS/env.sh"

"$ROOT/scripts/fetch_suites.sh" > "$TOOLS/suites.log" 2>&1

source "$TOOLS/env.sh"
verilator --version
riscv64-unknown-elf-gcc --version | head -1
python3 -c "import cocotb, pytest; print('cocotb', cocotb.__version__, 'pytest', pytest.__version__)"
echo "Ready. In every new shell: source build/tools/env.sh"
