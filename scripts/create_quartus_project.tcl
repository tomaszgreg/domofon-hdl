set script_dir [file dirname [file normalize [info script]]]
set project_dir [file normalize [file join $script_dir .. build quartus]]
set project_name domofon_pixel_core
set revision_name domofon_pixel_core
set default_device A5EB013BB23BE4SCS
set default_top_level domofon_pixel_core

file mkdir $project_dir
cd $project_dir

if {[project_exists $project_name]} {
  project_open -revision $revision_name $project_name
} else {
  project_new -revision $revision_name $project_name
}

set_global_assignment -name FAMILY "Agilex 5"
if {[info exists ::env(QUARTUS_TOP_LEVEL_ENTITY)] && $::env(QUARTUS_TOP_LEVEL_ENTITY) ne ""} {
  set top_level_entity $::env(QUARTUS_TOP_LEVEL_ENTITY)
} else {
  set top_level_entity $default_top_level
}
set_global_assignment -name TOP_LEVEL_ENTITY $top_level_entity
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/preproc_pkg.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_pixel_core.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_edge_stream_wrapper.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_edge_accel_mm.sv
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files

if {[info exists ::env(QUARTUS_DEVICE)] && $::env(QUARTUS_DEVICE) ne ""} {
  set device_name $::env(QUARTUS_DEVICE)
} else {
  set device_name $default_device
  post_message -type info "QUARTUS_DEVICE is not set; using default device from GHRD: $device_name"
}
set_global_assignment -name DEVICE $device_name

set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2005
set_global_assignment -name SDC_FILE ../../constraints/domofon_pixel_core.sdc

# Block-level compile: the core is intended to become Platform Designer IP, so
# all top-level ports are treated as virtual pins in this standalone project.
set_instance_assignment -name VIRTUAL_PIN ON -to *

export_assignments
project_close
