#!/usr/bin/env bash
set -euo pipefail

hdl_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ghrd_dir="${DOMOFON_GHRD_DIR:-/home/togr/domofon/GHRD}"
quartus_root="${QUARTUS_ROOT:-/home/togr/altera_pro/26.1}"

qsys_script="${quartus_root}/qsys/bin/qsys-script"
project="${ghrd_dir}/golden_top.qpf"

search_path="${ghrd_dir}/custom_ip/f2sdram_adapter,${hdl_root}/ip/domofon_edge_accel_mm,${hdl_root}/ip/domofon_irq_vector_mapper,${hdl_root}/build/platform,$"

"${qsys_script}" \
  --quartus-project="${project}" \
  --rev=golden_top \
  --search-path="${search_path}" \
  --cmd="set ::domofon_ghrd_dir {${ghrd_dir}}" \
  --script="${hdl_root}/scripts/repair_ghrd_f2sdram_adapter.tcl"
