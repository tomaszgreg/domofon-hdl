# Timing scaffold project: domofon_pixel_core and domofon_cnn_preproc on one
# clock, to size the clk_100 question before a Qsys regeneration is paid for.
# Not a production build; sim/timing_wrap_clk100.sv is instantiated nowhere.
set script_dir [file dirname [file normalize [info script]]]
set project_dir [file normalize [file join $script_dir .. build quartus_clk100]]
set project_name timing_wrap_clk100
set revision_name timing_wrap_clk100
set default_device A5EB013BB23BE4SCS

file mkdir $project_dir
cd $project_dir
if {[project_exists $project_name]} {
  project_open -revision $revision_name $project_name
} else {
  project_new -revision $revision_name $project_name
}
set_global_assignment -name FAMILY "Agilex 5"
set_global_assignment -name TOP_LEVEL_ENTITY timing_wrap_clk100
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/preproc_pkg.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_pixel_core.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_preproc.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_preproc_writer.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_mem_cdc.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../sim/timing_wrap_clk100.sv
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files
set_global_assignment -name DEVICE $default_device
set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2005
set_global_assignment -name SDC_FILE ../../constraints/timing_wrap_clk100.sdc
set_instance_assignment -name VIRTUAL_PIN ON -to *
export_assignments
project_close
