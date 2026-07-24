package require -exact qsys 26.1

# Adds the cnn_ctrl conduit export to a parent system that ALREADY holds a
# domofon_dma instance (attach_dma_to_parent.tcl is add-only; this is the
# update path after the subsystem gained the cnn_ctrl boundary conduit).
#
# Loading the parent with the refreshed search path re-resolves the
# domofon_dma_subsystem component footprint, which is what makes the new
# interface visible on the existing instance. Verified with an explicit
# get_interface_property readback because set_interface_property on a
# missing target only LOGS an error (qsys-generation pitfall #5), and a
# clashing name would silently steal an existing export (pitfall #6).

# the system itself is loaded by qsys-script --system-file

set_interface_property cnn_ctrl EXPORT_OF domofon_dma.cnn_ctrl

set actual [get_interface_property cnn_ctrl EXPORT_OF]
if {[string compare $actual "domofon_dma.cnn_ctrl"] != 0} {
  error "cnn_ctrl export did not take: EXPORT_OF is '$actual'"
}

# pitfall #6 guard: make sure we did not steal any pre-existing export
foreach {name expected} {
  emif_lpddr4b_s0_axi4 lpddr4b_subsys.emif_lpddr4b_s0_axi4
  reset                rst_in.in_reset
} {
  set got [get_interface_property $name EXPORT_OF]
  if {[string compare $got $expected] != 0} {
    error "pre-existing export '$name' now points at '$got' (expected '$expected')"
  }
}

sync_sysinfo_parameters
save_system
