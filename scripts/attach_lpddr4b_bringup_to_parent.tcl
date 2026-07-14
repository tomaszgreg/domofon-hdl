package require -exact qsys 26.1

# Attaches domofon_lpddr4b_subsys (the LPDDR4B EMIF wrapper) to a parent
# Qsys system (qsys_top.qsys), and re-exports the three CSR PIOs
# (trigger/status/mismatch_count) that attach_lpddr4b_pios_to_peripheral_subsys.tcl
# already added to peripheral_subsys.qsys (must be run first, on
# GHRD/peripheral_subsys/peripheral_subsys.qsys, before this script) up
# through qsys_top's own boundary.
#
# The EMIF subsystem itself carries no Avalon-MM CSR of its own -- its
# AXI4/clock/reset/physical-pin interfaces are pure conduit exports, kept
# as flat wires all the way out to golden_top.v, where they connect
# directly (in plain Verilog, no Qsys interconnect involved) to
# domofon_lpddr4b_bringup_master.sv. The PIOs exist solely to give
# software a way to trigger that master's built-in test and read back its
# status -- see hdl/rtl/domofon_lpddr4b_bringup_master.sv.
#
# The PIOs live in peripheral_subsys (reusing its existing pb_cpu_0
# AXI4-to-Avalon-MM bridge instance), not attached directly to
# subsys_hps.lwhps2fpga here: a direct add_connection from that AXI4
# manager straight to a fresh altera_avalon_pio's Avalon-MM slave was
# tried and failed ("Cannot connect ... to ...", logged rather than
# raised as a Tcl error). pb_cpu_0 already performs that exact
# bridging with a working, non-default configuration that isn't
# practical to reproduce standalone.

proc domofon_optional {name default_value} {
  if {![info exists ::$name]} {
    return $default_value
  }
  set value [set ::$name]
  if {[string compare $value ""] == 0} {
    return $default_value
  }
  return $value
}

set periph_instance [domofon_optional domofon_lpddr4b_attach_periph_instance subsys_periph]

# --- LPDDR4B EMIF subsystem ---
add_instance lpddr4b_subsys domofon_lpddr4b_subsys

# NOTE: every export name below must be unique at qsys_top's OWN top
# level. A first attempt exported the subsystem's "reset" interface
# under the plain name "reset" -- qsys_top already has ITS OWN top-level
# interface named exactly "reset" (feeding rst_in.in_reset, the reset
# source for the entire system: domofon_dma, subsys_hps, subsys_periph,
# everything). set_interface_property on a name that already exists
# REDIRECTS it rather than erroring or refusing -- it silently stole
# qsys_top's real reset export and pointed it at lpddr4b_subsys instead,
# leaving rst_in.in_reset unconnected ("must be connected to a reset
# source" at qsys-generate time, caught before it reached hardware).
# All lpddr4b_* exports are prefixed accordingly to rule this out for
# every name, not just the one that collided this time.
foreach {subsys_if export_name} {
  emif_lpddr4b_s0_axi4_ctrl_ready emif_lpddr4b_s0_axi4_ctrl_ready
  emif_lpddr4b_s0_axi4            emif_lpddr4b_s0_axi4
  emif_lpddr4b_mem                emif_lpddr4b_mem
  emif_lpddr4b_mem_ck             emif_lpddr4b_mem_ck
  emif_lpddr4b_mem_reset_n        emif_lpddr4b_mem_reset_n
  emif_lpddr4b_oct                emif_lpddr4b_oct
  emif_lpddr4b_ref_clk            emif_lpddr4b_ref_clk
  iopll_refclk                    lpddr4b_iopll_refclk
  iopll_locked                    lpddr4b_iopll_locked
  iopll_reset                     lpddr4b_iopll_reset
  reset                           lpddr4b_reset
  axi4_clock                      axi4_clock
} {
  set_interface_property $export_name EXPORT_OF lpddr4b_subsys.$subsys_if
}

# --- re-export the peripheral_subsys PIOs already wired to pb_cpu_0 ---
set_interface_property lpddr4b_ctrl_pio_external_connection \
  EXPORT_OF ${periph_instance}.lpddr4b_ctrl_pio_external_connection
set_interface_property lpddr4b_status_pio_external_connection \
  EXPORT_OF ${periph_instance}.lpddr4b_status_pio_external_connection
set_interface_property lpddr4b_mismatch_pio_external_connection \
  EXPORT_OF ${periph_instance}.lpddr4b_mismatch_pio_external_connection

sync_sysinfo_parameters

set output_file [domofon_optional domofon_lpddr4b_attach_output ""]
if {[string compare $output_file ""] == 0} {
  save_system
} else {
  save_system $output_file
}

puts "domofon: verifying lpddr4b_subsys + PIO re-exports landed..."
set expected_ifaces {
  emif_lpddr4b_s0_axi4_ctrl_ready emif_lpddr4b_s0_axi4 emif_lpddr4b_mem
  emif_lpddr4b_mem_ck emif_lpddr4b_mem_reset_n emif_lpddr4b_oct
  emif_lpddr4b_ref_clk lpddr4b_iopll_refclk lpddr4b_iopll_locked
  lpddr4b_iopll_reset lpddr4b_reset axi4_clock
  lpddr4b_ctrl_pio_external_connection lpddr4b_status_pio_external_connection
  lpddr4b_mismatch_pio_external_connection
}
set actual_ifaces [get_interfaces]
foreach e $expected_ifaces {
  if {[lsearch -exact $actual_ifaces $e] < 0} {
    error "domofon: expected exported interface missing after save: $e"
  }
}

# The bug this guards against: naming a new export the same as an
# EXISTING top-level interface silently REDIRECTS the existing one
# instead of erroring. qsys_top's pre-existing "reset" interface must
# still point at rst_in.in_reset, not at anything of ours.
set reset_target [get_interface_property reset EXPORT_OF]
if {[string compare $reset_target "rst_in.in_reset"] != 0} {
  error "domofon: qsys_top's pre-existing 'reset' interface now points at\
    '$reset_target' instead of 'rst_in.in_reset' -- a new export name\
    collided with it and stole the connection. Fix the colliding name in\
    this script before saving again."
}

puts "domofon: all expected interfaces present, reset interface untouched"
