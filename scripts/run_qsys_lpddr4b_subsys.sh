#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v qsys-script >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source scripts/quartus_env.sh
fi

if ! command -v qsys-script >/dev/null 2>&1; then
  echo "qsys-script not found. Check ALTERA_PRO_ROOT or source scripts/quartus_env.sh first." >&2
  exit 1
fi

quartus_sh -t scripts/create_quartus_project.tcl

hdl_root="$(pwd -P)"

qsys-script \
  --quartus-project=build/quartus/domofon_pixel_core.qpf \
  --rev=domofon_pixel_core \
  --search-path="$(pwd)/ip,$(pwd)/ip/domofon_lpddr4b_subsys,$" \
  --cmd="set ::domofon_hdl_root {$hdl_root}" \
  --script=scripts/create_lpddr4b_subsys.tcl
