#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v quartus_sh >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source scripts/quartus_env.sh
fi

if ! command -v quartus_sh >/dev/null 2>&1; then
  echo "quartus_sh not found. Check ALTERA_PRO_ROOT or source scripts/quartus_env.sh first." >&2
  exit 1
fi

quartus_sh -t scripts/create_quartus_project.tcl

project=build/quartus/domofon_pixel_core
revision=domofon_pixel_core

quartus_syn "$project" --rev="$revision"
quartus_fit "$project" --rev="$revision"
quartus_asm "$project" --rev="$revision"
quartus_sta "$project" --rev="$revision"
