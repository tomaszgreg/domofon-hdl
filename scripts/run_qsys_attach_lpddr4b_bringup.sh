#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: $0 PARENT_QSYS [OUTPUT_QSYS]" >&2
  exit 2
fi

parent_qsys="$1"
output_qsys="${2:-$1}"

if [[ ! -r "$parent_qsys" ]]; then
  echo "Parent Qsys file is not readable: $parent_qsys" >&2
  echo "Pass a real parent system, for example /home/togr/domofon/GHRD/qsys_top.qsys" >&2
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
search_path="$hdl_root/build/platform,$hdl_root/ip,$hdl_root/ip/domofon_lpddr4b_subsys,$hdl_root/ip/domofon_edge_accel_mm,$"

qsys_args=(
  "--system-file=$parent_qsys"
  "--search-path=$search_path"
  "--cmd=set ::domofon_lpddr4b_attach_output {$output_qsys}; set ::domofon_lpddr4b_attach_periph_instance {${DOMOFON_LPDDR4B_ATTACH_PERIPH_INSTANCE:-subsys_periph}}"
  "--script=scripts/attach_lpddr4b_bringup_to_parent.tcl"
)

if [[ -n "${DOMOFON_QUARTUS_PROJECT:-}" && -n "${DOMOFON_QUARTUS_REV:-}" ]]; then
  qsys_args=(
    "--quartus-project=$DOMOFON_QUARTUS_PROJECT"
    "--rev=$DOMOFON_QUARTUS_REV"
    "${qsys_args[@]}"
  )
elif [[ -n "${DOMOFON_QUARTUS_PROJECT:-}" ]]; then
  qsys_args=("--quartus-project=$DOMOFON_QUARTUS_PROJECT" "${qsys_args[@]}")
elif [[ -n "${DOMOFON_QUARTUS_REV:-}" ]]; then
  qsys_args=("--rev=$DOMOFON_QUARTUS_REV" "${qsys_args[@]}")
else
  # Without an explicit project, qsys-script creates one named after this
  # script (attach_lpddr4b_bringup_to_parent.qpf) in the CURRENT
  # directory (hdl root, per the cd above) and refuses to overwrite it on
  # a second run -- route it into a scratch dir instead so repeated runs
  # don't require manual cleanup of stray .qpf/.qsf/dni/qdb files.
  scratch_proj_dir="$(mktemp -d)"
  qsys_args=("--new-quartus-project=$scratch_proj_dir/attach.qpf" "${qsys_args[@]}")
fi

qsys-script "${qsys_args[@]}"
