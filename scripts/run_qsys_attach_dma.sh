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

: "${DOMOFON_ATTACH_CLK:?set DOMOFON_ATTACH_CLK, for example csr_clk.out_clk}"
: "${DOMOFON_ATTACH_RESET:?set DOMOFON_ATTACH_RESET, for example csr_rst.out_reset}"
: "${DOMOFON_ATTACH_CSR_MASTER:?set DOMOFON_ATTACH_CSR_MASTER, for example agx5_hps.lwhps2fpga}"
: "${DOMOFON_ATTACH_MEM_SLAVE:?set DOMOFON_ATTACH_MEM_SLAVE, for example f2sdram_adapter_256.axi4_sub}"
: "${DOMOFON_ATTACH_IRQ_RECEIVER:?set DOMOFON_ATTACH_IRQ_RECEIVER, for example agx5_hps.fpga2hps_interrupt_irq0}"

if ! command -v qsys-script >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  source scripts/quartus_env.sh
fi

if ! command -v qsys-script >/dev/null 2>&1; then
  echo "qsys-script not found. Check ALTERA_PRO_ROOT or source scripts/quartus_env.sh first." >&2
  exit 1
fi

hdl_root="$(pwd -P)"
search_path="/home/togr/domofon/GHRD/custom_ip/f2sdram_adapter,$hdl_root/build/platform,$hdl_root/ip,$hdl_root/ip/domofon_edge_accel_mm,$"

qsys_args=(
  "--system-file=$parent_qsys"
  "--search-path=$search_path"
  "--cmd=set ::domofon_attach_output {$output_qsys}; set ::domofon_attach_instance {${DOMOFON_ATTACH_INSTANCE:-domofon_dma}}; set ::domofon_attach_clk {$DOMOFON_ATTACH_CLK}; set ::domofon_attach_reset {$DOMOFON_ATTACH_RESET}; set ::domofon_attach_csr_master {$DOMOFON_ATTACH_CSR_MASTER}; set ::domofon_attach_mem_slave {$DOMOFON_ATTACH_MEM_SLAVE}; set ::domofon_attach_read_mem_slave {${DOMOFON_ATTACH_READ_MEM_SLAVE:-}}; set ::domofon_attach_write_mem_slave {${DOMOFON_ATTACH_WRITE_MEM_SLAVE:-}}; set ::domofon_attach_hough_write_mem_slave {${DOMOFON_ATTACH_HOUGH_WRITE_MEM_SLAVE:-}}; set ::domofon_attach_irq_receiver {$DOMOFON_ATTACH_IRQ_RECEIVER}; set ::domofon_attach_read_irq_receiver {${DOMOFON_ATTACH_READ_IRQ_RECEIVER:-}}; set ::domofon_attach_write_irq_receiver {${DOMOFON_ATTACH_WRITE_IRQ_RECEIVER:-}}; set ::domofon_attach_hough_write_irq_receiver {${DOMOFON_ATTACH_HOUGH_WRITE_IRQ_RECEIVER:-}}; set ::domofon_attach_accel_irq_receiver {${DOMOFON_ATTACH_ACCEL_IRQ_RECEIVER:-}}; set ::domofon_attach_read_irq_number {${DOMOFON_ATTACH_READ_IRQ_NUMBER:-2}}; set ::domofon_attach_write_irq_number {${DOMOFON_ATTACH_WRITE_IRQ_NUMBER:-3}}; set ::domofon_attach_hough_write_irq_number {${DOMOFON_ATTACH_HOUGH_WRITE_IRQ_NUMBER:-4}}; set ::domofon_attach_accel_irq_number {${DOMOFON_ATTACH_ACCEL_IRQ_NUMBER:-2}}; set ::domofon_attach_read_csr_base {${DOMOFON_ATTACH_READ_CSR_BASE:-0x20000}}; set ::domofon_attach_read_desc_base {${DOMOFON_ATTACH_READ_DESC_BASE:-0x20020}}; set ::domofon_attach_write_csr_base {${DOMOFON_ATTACH_WRITE_CSR_BASE:-0x20040}}; set ::domofon_attach_write_desc_base {${DOMOFON_ATTACH_WRITE_DESC_BASE:-0x20060}}; set ::domofon_attach_hough_write_csr_base {${DOMOFON_ATTACH_HOUGH_WRITE_CSR_BASE:-0x20080}}; set ::domofon_attach_hough_write_desc_base {${DOMOFON_ATTACH_HOUGH_WRITE_DESC_BASE:-0x200a0}}; set ::domofon_attach_accel_csr_base {${DOMOFON_ATTACH_ACCEL_CSR_BASE:-0x20400}}; set ::domofon_attach_read_mem_base {${DOMOFON_ATTACH_READ_MEM_BASE:-0x00000000}}; set ::domofon_attach_write_mem_base {${DOMOFON_ATTACH_WRITE_MEM_BASE:-0x00000000}}; set ::domofon_attach_hough_write_mem_base {${DOMOFON_ATTACH_HOUGH_WRITE_MEM_BASE:-0x00000000}}"
  "--script=scripts/attach_dma_to_parent.tcl"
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
fi

qsys-script "${qsys_args[@]}"
