#!/usr/bin/env bash
# Run the CNN PW-core TB against the compiled blob + goldens.
# Usage: run_questa_cnn.sh <blob.bin> <golden_dir> <layer> [<layer>...]
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v vsim >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source scripts/quartus_env.sh
fi

BLOB="$(realpath "$1")"; GOLD="$(realpath "$2")"; shift 2

mkdir -p build/questa_cnn
cd build/questa_cnn

cat > compile.do <<'EOF'
transcript file transcript.log
if {[file exists work]} { vdel -lib work -all }
vlib work
vmap work work
vlog -sv -work work ../../rtl/domofon_cnn_requant.sv
vlog -sv -work work ../../rtl/domofon_cnn_pw_core.sv
vlog -sv -work work ../../rtl/domofon_cnn_dw_core.sv
vlog -sv -work work ../../sim/tb_domofon_cnn_pw.sv
vlog -sv -work work ../../sim/tb_domofon_cnn_dw.sv
quit -f
EOF
vsim -c -do compile.do

for L in "$@"; do
  echo "=== layer $L ==="
  vsim -c work.tb_domofon_cnn_pw +BLOB="$BLOB" +GOLD="$GOLD" +LAYER="$L" \
       -do "run -all; quit -f" | grep -E "LAYER|MISMATCH|Error|Fatal" || true
done
