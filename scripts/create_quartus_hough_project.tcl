# Standalone project for domofon_hough_voter.
#
# Exists for one question the arithmetic cannot answer: how deep a RAM
# Quartus actually builds for the per-lane accumulator banks. In golden_top
# each of the five banks is declared 9918 words of 16 bit and comes out as
# 16384 x 16 -- 16 M20K a bank, 80 in total, against 158688 useful bits per
# bank out of 327680 physical. Iterating that on the real build costs ~27
# minutes a try; here it is a couple of minutes.
#
# Confirm anything found here on golden_top before believing it: the
# VIRTUAL_PIN-everywhere setup can show placement artifacts that do not
# reproduce on the real chip.
set script_dir [file dirname [file normalize [info script]]]
set project_dir [file normalize [file join $script_dir .. build quartus_hough]]
set project_name domofon_hough_voter
set revision_name domofon_hough_voter
set default_device A5EB013BB23BE4SCS
set default_top_level domofon_hough_voter

file mkdir $project_dir
cd $project_dir

if {[project_exists $project_name]} {
  project_open -revision $revision_name $project_name
} else {
  project_new -revision $revision_name $project_name
}

set_global_assignment -name FAMILY "Agilex 5"
set_global_assignment -name TOP_LEVEL_ENTITY $default_top_level
set_global_assignment -name SYSTEMVERILOG_FILE ../../rtl/domofon_hough_voter.sv
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files

set_global_assignment -name DEVICE $default_device
set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2005
set_global_assignment -name SDC_FILE ../../constraints/domofon_hough_voter.sdc

set_instance_assignment -name VIRTUAL_PIN ON -to *

export_assignments
project_close
