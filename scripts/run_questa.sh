#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v vsim >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source scripts/quartus_env.sh
fi

if ! command -v vsim >/dev/null 2>&1; then
  echo "vsim not found. Check ALTERA_PRO_ROOT or source scripts/quartus_env.sh first." >&2
  exit 1
fi

mkdir -p build/questa
cd build/questa

cat > run.do <<'EOF'
transcript file transcript.log
if {[file exists work]} {
  vdel -lib work -all
}
vlib work
vmap work work
vlog -sv -work work ../../rtl/preproc_pkg.sv
vlog -sv -work work ../../rtl/domofon_pixel_core.sv
vlog -sv -work work ../../sim/tb_domofon_pixel_core.sv
vsim -c work.tb_domofon_pixel_core
run -all
quit -f
EOF

vsim -c -do run.do
