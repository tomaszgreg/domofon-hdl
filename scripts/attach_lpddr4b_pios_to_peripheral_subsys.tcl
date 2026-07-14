package require -exact qsys 26.1

# Adds three altera_avalon_pio instances (trigger/status/mismatch_count
# for the LPDDR4B bring-up test) to peripheral_subsys.qsys, reusing its
# EXISTING pb_cpu_0 bridge (an AXI4-to-Avalon-MM adapter already proven to
# work -- it's what led_pio/dipsw_pio/button_pio/sysid all hang off of).
#
# A direct add_connection from qsys_top's subsys_hps.lwhps2fpga (a native
# AXI4 manager) straight to a fresh altera_avalon_pio's Avalon-MM slave
# was tried first and failed ("Cannot connect ... to ...", logged but not
# raised as a Tcl error -- qsys-script logs connection failures rather
# than throwing, so success must be verified via get_connections
# afterward, not by wrapping the call in catch). pb_cpu_0 already performs
# that exact AXI4->Avalon-MM bridging with a working, non-default
# configuration (131072-byte SYMBOLS-addressed span) that isn't practical
# to reproduce standalone -- reusing the existing instance sidesteps the
# problem entirely.

proc domofon_add_connection {from_if to_if} {
  add_connection $from_if $to_if
  return "${from_if}/${to_if}"
}

proc domofon_add_mapped_connection {from_if to_if base_address} {
  set conn [domofon_add_connection $from_if $to_if]
  set_connection_parameter_value $conn baseAddress $base_address
  return $conn
}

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

set parent_qsys [domofon_optional domofon_lpddr4b_pios_target "/home/togr/domofon/GHRD/peripheral_subsys/peripheral_subsys.qsys"]

load_system $parent_qsys

add_instance lpddr4b_ctrl_pio altera_avalon_pio
set_instance_parameter_value lpddr4b_ctrl_pio direction Output
set_instance_parameter_value lpddr4b_ctrl_pio width 1
set_instance_parameter_value lpddr4b_ctrl_pio resetValue 0

add_instance lpddr4b_status_pio altera_avalon_pio
set_instance_parameter_value lpddr4b_status_pio direction Input
set_instance_parameter_value lpddr4b_status_pio width 4

add_instance lpddr4b_mismatch_pio altera_avalon_pio
set_instance_parameter_value lpddr4b_mismatch_pio direction Input
set_instance_parameter_value lpddr4b_mismatch_pio width 32

foreach pio {lpddr4b_ctrl_pio lpddr4b_status_pio lpddr4b_mismatch_pio} {
  add_connection periph_clk.out_clk ${pio}.clk
  add_connection periph_rst_in.out_reset ${pio}.reset
}

domofon_add_mapped_connection pb_cpu_0.m0 lpddr4b_ctrl_pio.s1 0x00010090
domofon_add_mapped_connection pb_cpu_0.m0 lpddr4b_status_pio.s1 0x000100a0
domofon_add_mapped_connection pb_cpu_0.m0 lpddr4b_mismatch_pio.s1 0x000100b0

set_interface_property lpddr4b_ctrl_pio_external_connection EXPORT_OF lpddr4b_ctrl_pio.external_connection
set_interface_property lpddr4b_status_pio_external_connection EXPORT_OF lpddr4b_status_pio.external_connection
set_interface_property lpddr4b_mismatch_pio_external_connection EXPORT_OF lpddr4b_mismatch_pio.external_connection

sync_sysinfo_parameters
save_system $parent_qsys

puts "domofon: verifying new connections landed..."
set expected {
  pb_cpu_0.m0/lpddr4b_ctrl_pio.s1
  pb_cpu_0.m0/lpddr4b_status_pio.s1
  pb_cpu_0.m0/lpddr4b_mismatch_pio.s1
}
set actual [get_connections]
foreach e $expected {
  if {[lsearch -exact $actual $e] < 0} {
    error "domofon: expected connection missing after save: $e"
  }
  set base [get_connection_parameter_value $e baseAddress]
  puts "domofon: $e baseAddress=$base"
  if {[string compare $base ""] == 0} {
    error "domofon: $e has no baseAddress set"
  }
}
puts "domofon: all expected pb_cpu_0.m0 connections present with base addresses"
