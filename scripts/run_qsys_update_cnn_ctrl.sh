#!/usr/bin/env bash
# Refresh a parent system's snapshot of domofon_dma after the subsystem's
# cnn_ctrl conduit gained ports.
#
# The parent .qsys embeds a flattened copy of the instance's port list, so a
# port added in create_dma_subsystem.tcl does NOT appear at the parent's
# boundary until the parent is re-loaded with a search path that re-resolves
# the component footprint and then saved. That is all this does -- the export
# itself already exists; scripts/update_cnn_ctrl_export.tcl re-asserts it and
# checks it did not steal a neighbouring one (qsys pitfalls #5 and #6).
#
# Usage: run_qsys_update_cnn_ctrl.sh [PARENT_QSYS]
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

if ! command -v qsys-script >/dev/null 2>&1; then
  echo "qsys-script not found. Check ALTERA_PRO_ROOT or source scripts/quartus_env.sh first." >&2
  exit 1
fi

hdl_root="$(pwd -P)"
search_path="/home/togr/domofon/GHRD/custom_ip/f2sdram_adapter,$hdl_root/build/platform,$hdl_root/ip,$hdl_root/ip/domofon_edge_accel_mm,\$"

qsys-script \
  "--system-file=$parent_qsys" \
  "--search-path=$search_path" \
  "--script=scripts/update_cnn_ctrl_export.tcl"
