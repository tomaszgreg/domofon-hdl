#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

verilator --binary --timing --top-module tb_domofon_pixel_core \
  -Irtl \
  rtl/preproc_pkg.sv \
  rtl/domofon_pixel_core.sv \
  sim/tb_domofon_pixel_core.sv

./obj_dir/Vtb_domofon_pixel_core
