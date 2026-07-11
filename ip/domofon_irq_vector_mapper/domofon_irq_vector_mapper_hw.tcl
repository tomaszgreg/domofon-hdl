package require qsys

set ::domofon_irq_vector_mapper_ip_dir [file dirname [info script]]

set_module_property NAME domofon_irq_vector_mapper
set_module_property DISPLAY_NAME "Domofon IRQ Vector Mapper"
set_module_property DESCRIPTION "Maps Domofon single-bit interrupt sources onto HPS fpga2hps interrupt vector bits"
set_module_property VERSION 0.5
set_module_property GROUP "Domofon"
set_module_property AUTHOR "domofon"
set_module_property INTERNAL false
set_module_property OPAQUE_ADDRESS_MAP false
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true
set_module_property EDITABLE true
set_module_property ANALYZE_HDL false
set_module_property SUPPORTED_DEVICE_FAMILIES {"Agilex 5"}
set_module_property REPORT_TO_TALKBACK false
set_module_property ALLOW_GREYBOX_GENERATION false
set_module_property REPORT_HIERARCHY false
set_module_property LOAD_ELABORATION_LIMIT 0
set_module_property PRE_COMP_MODULE_ENABLED false
set_module_property ELABORATION_CALLBACK domofon_irq_vector_mapper_elaborate

add_fileset quartus_synth QUARTUS_SYNTH domofon_irq_vector_mapper_add_files
set_fileset_property quartus_synth TOP_LEVEL domofon_irq_vector_mapper
set_fileset_property quartus_synth ENABLE_RELATIVE_INCLUDE_PATHS false

add_fileset sim_verilog SIM_VERILOG domofon_irq_vector_mapper_add_files
set_fileset_property sim_verilog TOP_LEVEL domofon_irq_vector_mapper
set_fileset_property sim_verilog ENABLE_RELATIVE_INCLUDE_PATHS false

proc domofon_irq_vector_mapper_add_files {entity_name} {
  set rtl_dir [file join $::domofon_irq_vector_mapper_ip_dir .. .. rtl]
  add_fileset_file domofon_irq_vector_mapper.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_irq_vector_mapper.sv] TOP_LEVEL_FILE
}

proc domofon_irq_vector_mapper_elaborate {} {
  add_interface clk clock end
  set_interface_property clk clockRate 100000000
  set_interface_property clk ENABLED true
  add_interface_port clk clk clk Input 1

  add_interface reset reset end
  set_interface_property reset associatedClock clk
  set_interface_property reset synchronousEdges DEASSERT
  set_interface_property reset ENABLED true
  add_interface_port reset reset reset Input 1

  for {set i 0} {$i < 4} {incr i} {
    add_interface receiver${i} interrupt receiver clk
    set_interface_property receiver${i} associatedClock clk
    set_interface_property receiver${i} associatedReset reset
    set_interface_property receiver${i} irqScheme NONE
    set_interface_property receiver${i} ENABLED true
    add_interface_port receiver${i} receiver${i}_irq irq Input 1
  }

  add_interface sender interrupt sender clk
  set_interface_property sender associatedClock clk
  set_interface_property sender associatedReset reset
  set_interface_property sender irqScheme INDIVIDUAL_REQUESTS
  set_interface_property sender ENABLED true
  add_interface_port sender sender_irq irq Output 32
  set_port_property sender_irq VHDL_TYPE STD_LOGIC_VECTOR
}
