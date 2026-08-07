# Standalone project for domofon_cnn_preproc.
#
# Exists to size the pre-processor: M20K for the chroma buffers, the column
# Quartus actually builds for the per-lane accumulator banks. In golden_top
# accumulators and the tables, and whether the LUT-only datapath really costs
# no DSP. Confirm on golden_top before believing any timing it reports.
# bank out of 327680 physical. Iterating that on the real build costs ~27
# minutes a try; here it is a couple of minutes.
#
# Confirm anything found here on golden_top before believing it: the
# VIRTUAL_PIN-everywhere setup can show placement artifacts that do not
# reproduce on the real chip.
set script_dir [file dirname [file normalize [info script]]]
set project_dir [file normalize [file join $script_dir .. build quartus_preproc_writer]]
set project_name domofon_cnn_preproc_writer
set revision_name domofon_cnn_preproc_writer
set default_device A5EB013BB23BE4SCS
set default_top_level domofon_cnn_preproc_writer

file mkdir $project_dir
cd $project_dir

if {[project_exists $project_name]} {
  project_open -revision $revision_name $project_name
} else {
  project_new -revision $revision_name $project_name
}

set_global_assignment -name FAMILY "Agilex 5"
set_global_assignment -name TOP_LEVEL_ENTITY $default_top_level
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_preproc_writer.sv
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_cnn_mem_cdc.sv
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files

set_global_assignment -name DEVICE $default_device
set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2005
set_global_assignment -name SDC_FILE ../../constraints/domofon_cnn_preproc_writer.sdc

set_instance_assignment -name VIRTUAL_PIN ON -to *

export_assignments
project_close
