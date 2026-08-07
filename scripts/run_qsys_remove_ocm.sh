#!/usr/bin/env bash
# Remove the reference design's unused fabric OCM from the parent system.
# See scripts/remove_ocm_from_parent.tcl for why.
#
# Usage: run_qsys_remove_ocm.sh [PARENT_QSYS]
set -euo pipefail

cd "$(dirname "$0")/.."

parent_qsys="${1:-/home/togr/domofon/GHRD/qsys_top.qsys}"

if [[ ! -r "$parent_qsys" ]]; then
  echo "Parent Qsys file is not readable: $parent_qsys" >&2
  exit 1
fi

if ! command -v qsys-script >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source scripts/quartus_env.sh
fi

hdl_root="$(pwd -P)"
search_path="/home/togr/domofon/GHRD/custom_ip/f2sdram_adapter,$hdl_root/build/platform,$hdl_root/ip,$hdl_root/ip/domofon_edge_accel_mm,\$"

qsys-script \
  "--system-file=$parent_qsys" \
  "--search-path=$search_path" \
  "--script=scripts/remove_ocm_from_parent.tcl"
