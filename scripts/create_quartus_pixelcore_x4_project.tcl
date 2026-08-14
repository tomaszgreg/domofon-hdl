# domofon_pixel_core alone, under exactly the conditions the clk_100 timing
# scaffold uses: same device, same 10ns constraint, VIRTUAL_PIN everywhere.
# It exists so the scaffold's number can be attributed -- 109 MHz for the core
# and the pre-processor together means nothing until it is known what the core
# does on its own.
#
# Deliberately NOT the older build/quartus project, which pulls an IP file from
# a platform directory that no longer exists and cannot complete a full flow.
set script_dir [file dirname [file normalize [info script]]]
set project_dir [file normalize [file join $script_dir .. build quartus_pixelcore_x4]]
set project_name domofon_pixel_core_x4_only
file mkdir $project_dir
cd $project_dir
if {[project_exists $project_name]} {
  project_open -revision $project_name $project_name
} else {
  project_new -revision $project_name $project_name
}
set_global_assignment -name FAMILY "Agilex 5"
set_global_assignment -name TOP_LEVEL_ENTITY domofon_pixel_core_x4
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/preproc_pkg.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_pixel_filter.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_pixel_core_x4.sv
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files
set_global_assignment -name DEVICE A5EB013BB23BE4SCS
set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2005
set_global_assignment -name SDC_FILE ../../constraints/domofon_pixel_core.sdc
set_instance_assignment -name VIRTUAL_PIN ON -to *
export_assignments
project_close
