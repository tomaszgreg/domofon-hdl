package require -exact qsys 26.1

# Remove the reference design's fabric on-chip memory from a parent system.
#
# qsys_top inherited a 256KB intel_onchip_memory from the Agilex 5 GHRD. It is
# a sample scratchpad: reachable from subsys_hps and subsys_debug, referenced
# by nothing in the software, in no DMA path, and in no boot path -- the HPS
# boots from its OWN OCRAM, which is inside the HPS and is not this.
#
# The fitter gives it 128 M20K. That is 37% of this design's memory on a
# device sitting at 346/358, and it is why the last three builds have been
# fighting placement congestion for tens of picoseconds at a time.
#
# It was measured once before and dismissed as "HPS on-chip memory". It is
# not. That single mis-identification is the whole reason it survived: the
# number was correct and visible, and the label made it untouchable.

# the system itself is loaded by qsys-script --system-file

set before [get_instances]
if {[lsearch -exact $before ocm] < 0} {
  error "no instance named 'ocm' in this system -- nothing to remove"
}

remove_instance ocm

# get_instances, not a bare catch: add/remove_instance print "Error: ..." to
# the log and return normally to Tcl (qsys-generation pitfall #5).
set after [get_instances]
if {[lsearch -exact $after ocm] >= 0} {
  error "remove_instance did not take: 'ocm' is still present"
}
puts "domofon: usunieto ocm ([llength $before] -> [llength $after] instancji)"

# pitfall #6 guard: removing an instance must not disturb an unrelated export.
foreach {name expected} {
  cnn_ctrl             domofon_dma.cnn_ctrl
  emif_lpddr4b_s0_axi4 lpddr4b_subsys.emif_lpddr4b_s0_axi4
  reset                rst_in.in_reset
} {
  set got [get_interface_property $name EXPORT_OF]
  if {[string compare $got $expected] != 0} {
    error "export '$name' now points at '$got' (expected '$expected')"
  }
}

sync_sysinfo_parameters
save_system
