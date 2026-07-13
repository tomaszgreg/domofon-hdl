package require -exact qsys 26.1

if {[info exists ::domofon_hdl_root]} {
  cd $::domofon_hdl_root
} elseif {[info exists ::env(DOMOFON_HDL_ROOT)]} {
  if {[string compare $::env(DOMOFON_HDL_ROOT) ""] != 0} {
    cd $::env(DOMOFON_HDL_ROOT)
  }
} else {
  set script_dir [file dirname [info script]]
  cd [file join $script_dir ..]
}
set repo_dir [pwd]
set system_name domofon_edge_subsystem
set output_dir [file join $repo_dir build platform]

file mkdir $output_dir
cd $output_dir

create_system $system_name
set_project_property DEVICE_FAMILY {Agilex 5}
set_project_property HIDE_FROM_IP_CATALOG {false}
set_use_testbench_naming_pattern 0 {}

proc add_domofon_edge_accel_component {} {
  global output_dir
  file mkdir ip/domofon_edge_subsystem
  set accel_ip_file [file join $output_dir ip domofon_edge_subsystem domofon_edge_accel_mm_0.ip]
  add_component accel $accel_ip_file domofon_edge_accel_mm domofon_edge_accel_mm_0
  load_component accel
  set_component_project_property HIDE_FROM_IP_CATALOG false
  save_component

  load_instantiation accel
  remove_instantiation_interfaces_and_ports

  add_instantiation_interface clk clock INPUT
  set_instantiation_interface_parameter_value clk clockRate 100000000
  set_instantiation_interface_parameter_value clk externallyDriven false
  add_instantiation_interface_port clk clk clk 1 STD_LOGIC Input

  add_instantiation_interface reset reset INPUT
  set_instantiation_interface_parameter_value reset associatedClock clk
  set_instantiation_interface_parameter_value reset synchronousEdges DEASSERT
  add_instantiation_interface_port reset rst_n reset_n 1 STD_LOGIC Input

  add_instantiation_interface csr avalon INPUT
  set_instantiation_interface_parameter_value csr addressAlignment NATIVE
  set_instantiation_interface_parameter_value csr addressUnits WORDS
  set_instantiation_interface_parameter_value csr addressSpan 256
  set_instantiation_interface_parameter_value csr associatedClock clk
  set_instantiation_interface_parameter_value csr associatedReset reset
  set_instantiation_interface_parameter_value csr bitsPerSymbol 8
  # explicitAddressSpan is the span value in bytes, not a boolean -- see the
  # matching comment in create_dma_subsystem.tcl (value 1 shrank the decoded
  # csr window to 4 bytes and broke every register past CONTROL).
  set_instantiation_interface_parameter_value csr explicitAddressSpan 256
  set_instantiation_interface_parameter_value csr readLatency 0
  set_instantiation_interface_parameter_value csr readWaitTime 0
  set_instantiation_interface_parameter_value csr writeWaitTime 0
  add_instantiation_interface_port csr avs_address address 6 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port csr avs_read read 1 STD_LOGIC Input
  add_instantiation_interface_port csr avs_write write 1 STD_LOGIC Input
  add_instantiation_interface_port csr avs_writedata writedata 32 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port csr avs_readdata readdata 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port csr avs_waitrequest waitrequest 1 STD_LOGIC Output
  # See create_dma_subsystem.tcl: adding ports re-derives interface
  # parameters and silently reverts any span set earlier. Set again after.
  set_instantiation_interface_parameter_value csr addressSpan 256
  set_instantiation_interface_parameter_value csr explicitAddressSpan 256

  add_instantiation_interface pixels_in avalon_streaming INPUT
  set_instantiation_interface_parameter_value pixels_in associatedClock clk
  set_instantiation_interface_parameter_value pixels_in associatedReset reset
  set_instantiation_interface_parameter_value pixels_in dataBitsPerSymbol 8
  set_instantiation_interface_parameter_value pixels_in readyLatency 0
  set_instantiation_interface_parameter_value pixels_in symbolsPerBeat 4
  add_instantiation_interface_port pixels_in ast_in_valid valid 1 STD_LOGIC Input
  add_instantiation_interface_port pixels_in ast_in_ready ready 1 STD_LOGIC Output
  add_instantiation_interface_port pixels_in ast_in_data data 32 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port pixels_in ast_in_startofpacket startofpacket 1 STD_LOGIC Input
  add_instantiation_interface_port pixels_in ast_in_endofpacket endofpacket 1 STD_LOGIC Input
  # See create_dma_subsystem.tcl: required now that the accel.pixels_in
  # catalog interface declares ast_in_empty (added for the dma_read width
  # adapter). Wired straight through to domofon_edge_accel_mm.sv's
  # ast_in_empty, which never reads it.
  add_instantiation_interface_port pixels_in ast_in_empty empty 2 STD_LOGIC_VECTOR Input

  add_instantiation_interface edge_out avalon_streaming OUTPUT
  set_instantiation_interface_parameter_value edge_out associatedClock clk
  set_instantiation_interface_parameter_value edge_out associatedReset reset
  set_instantiation_interface_parameter_value edge_out dataBitsPerSymbol 8
  set_instantiation_interface_parameter_value edge_out readyLatency 0
  set_instantiation_interface_parameter_value edge_out symbolsPerBeat 1
  add_instantiation_interface_port edge_out ast_edge_valid valid 1 STD_LOGIC Output
  add_instantiation_interface_port edge_out ast_edge_ready ready 1 STD_LOGIC Input
  add_instantiation_interface_port edge_out ast_edge_data data 8 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port edge_out ast_edge_startofpacket startofpacket 1 STD_LOGIC Output
  add_instantiation_interface_port edge_out ast_edge_endofpacket endofpacket 1 STD_LOGIC Output

  # See create_dma_subsystem.tcl: accel.irq is disabled at the component
  # level since it's unused in this subsystem.

  save_instantiation
}

add_instance clk altera_clock_bridge
set_instance_parameter_value clk EXPLICIT_CLOCK_RATE 100000000
set_instance_parameter_value clk NUM_CLOCK_OUTPUTS 1

add_instance reset altera_reset_bridge
set_instance_parameter_value reset ACTIVE_LOW_RESET 1
set_instance_parameter_value reset SYNCHRONOUS_EDGES deassert
set_instance_parameter_value reset NUM_RESET_OUTPUTS 1
set_instance_parameter_value reset USE_RESET_REQUEST 0

add_domofon_edge_accel_component

add_connection clk.out_clk reset.clk
add_connection clk.out_clk accel.clk
add_connection reset.out_reset accel.reset

set_interface_property clk EXPORT_OF clk.in_clk
set_interface_property reset EXPORT_OF reset.in_reset
set_interface_property csr EXPORT_OF accel.csr
set_interface_property pixels_in EXPORT_OF accel.pixels_in
set_interface_property edge_out EXPORT_OF accel.edge_out

proc domofon_absolutize_component_path {qsys_path relative_ref absolute_ref} {
  set fh [open $qsys_path r]
  set data [read $fh]
  close $fh

  set updated [string map [list $relative_ref $absolute_ref] $data]
  if {[string compare $data $updated] != 0} {
    set fh [open $qsys_path w]
    puts -nonewline $fh $updated
    close $fh
  }
}

sync_sysinfo_parameters
set qsys_path [file join $output_dir ${system_name}.qsys]
save_system $qsys_path

# See create_dma_subsystem.tcl: rewrite the accel component reference to an
# absolute path so it still resolves when this subsystem is nested inside a
# different parent project's .qsys.
domofon_absolutize_component_path $qsys_path \
  "build/platform/ip/domofon_edge_subsystem/domofon_edge_accel_mm_0.ip" \
  [file join $output_dir ip domofon_edge_subsystem domofon_edge_accel_mm_0.ip]

# See create_dma_subsystem.tcl: same csr-span-collapses-to-1-byte issue and
# the same XML-patch workaround, applied to this subsystem's own saved
# files (golden_top.qsf references THIS subsystem's accel .qip directly).
proc domofon_force_accel_csr_span {path} {
  set fh [open $path r]
  set data [read $fh]
  close $fh
  set original $data

  regsub -all \
    {(<ipxact:displayName>Address span</ipxact:displayName>\s*<ipxact:value>)1(</ipxact:value>)} \
    $data {\g{1}256\g{2}} data
  regsub -all \
    {(<ipxact:displayName>Explicit address span</ipxact:displayName>\s*<ipxact:value>)1(</ipxact:value>)} \
    $data {\g{1}256\g{2}} data
  regsub -all \
    {(&lt;key&gt;addressSpan&lt;/key&gt;\s*&lt;value&gt;)1(&lt;/value&gt;)} \
    $data {\g{1}256\g{2}} data
  regsub -all \
    {(&lt;key&gt;explicitAddressSpan&lt;/key&gt;\s*&lt;value&gt;)1(&lt;/value&gt;)} \
    $data {\g{1}256\g{2}} data
  set data [string map \
    [list "slave name='accel.csr' start='0x0' end='0x4'" \
          "slave name='accel.csr' start='0x0' end='0x100'"] $data]
  set data [string map \
    [list "slave name='csr' start='0x0' end='0x4'" \
          "slave name='csr' start='0x0' end='0x100'"] $data]

  if {[string compare $original $data] != 0} {
    set fh [open $path w]
    puts -nonewline $fh $data
    close $fh
    puts "domofon: forced accel csr span to 256 bytes in $path"
  } else {
    puts "domofon: WARNING no span patterns found to patch in $path"
  }
}

domofon_force_accel_csr_span $qsys_path
domofon_force_accel_csr_span \
  [file join $output_dir ip domofon_edge_subsystem domofon_edge_accel_mm_0.ip]
