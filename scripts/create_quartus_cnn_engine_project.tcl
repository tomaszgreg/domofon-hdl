set script_dir [file dirname [file normalize [info script]]]
set project_dir [file normalize [file join $script_dir .. build quartus_cnn_engine]]
set project_name domofon_cnn_engine
set revision_name domofon_cnn_engine
set default_device A5EB013BB23BE4SCS
set default_top_level domofon_cnn_engine

file mkdir $project_dir
cd $project_dir

if {[project_exists $project_name]} {
  project_open -revision $revision_name $project_name
} else {
  project_new -revision $revision_name $project_name
}

set_global_assignment -name FAMILY "Agilex 5"
set_global_assignment -name TOP_LEVEL_ENTITY $default_top_level
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_requant.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_dw_mac_lane.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_pw_mac_lane.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_dw_core.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_pw_core.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_engine.sv
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files

set_global_assignment -name DEVICE $default_device
set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2005
set_global_assignment -name SDC_FILE ../../constraints/domofon_cnn_engine.sdc

set_instance_assignment -name VIRTUAL_PIN ON -to *

export_assignments
project_close
