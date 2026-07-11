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
set system_name domofon_dma_subsystem
set output_dir [file join $repo_dir build platform]

file mkdir $output_dir
cd $output_dir

create_system $system_name
set_project_property DEVICE_FAMILY {Agilex 5}
set_project_property HIDE_FROM_IP_CATALOG {false}
set_use_testbench_naming_pattern 0 {}

proc add_domofon_edge_accel_component {} {
  file mkdir ip/domofon_dma_subsystem
  add_component accel ip/domofon_dma_subsystem/domofon_edge_accel_mm_0.ip domofon_edge_accel_mm domofon_edge_accel_mm_0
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
  set_instantiation_interface_parameter_value csr explicitAddressSpan 1
  set_instantiation_interface_parameter_value csr readLatency 0
  set_instantiation_interface_parameter_value csr readWaitTime 0
  set_instantiation_interface_parameter_value csr writeWaitTime 0
  add_instantiation_interface_port csr avs_address address 6 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port csr avs_read read 1 STD_LOGIC Input
  add_instantiation_interface_port csr avs_write write 1 STD_LOGIC Input
  add_instantiation_interface_port csr avs_writedata writedata 32 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port csr avs_readdata readdata 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port csr avs_waitrequest waitrequest 1 STD_LOGIC Output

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

  save_instantiation
}

proc configure_msgdma_common {inst mode data_width max_byte} {
  set_instance_parameter_value $inst MODE $mode
  set_instance_parameter_value $inst DATA_WIDTH $data_width
  set_instance_parameter_value $inst USE_FIX_ADDRESS_WIDTH 1
  set_instance_parameter_value $inst FIX_ADDRESS_WIDTH 38
  set_instance_parameter_value $inst MAX_BYTE $max_byte
  set_instance_parameter_value $inst TRANSFER_TYPE {Unaligned Accesses}
  set_instance_parameter_value $inst BURST_ENABLE 0
  set_instance_parameter_value $inst MAX_BURST_COUNT 16
  set_instance_parameter_value $inst BURST_WRAPPING_SUPPORT 0
  set_instance_parameter_value $inst DATA_FIFO_DEPTH 128
  set_instance_parameter_value $inst DESCRIPTOR_FIFO_DEPTH 128
  set_instance_parameter_value $inst ENHANCED_FEATURES 1
  set_instance_parameter_value $inst ERROR_ENABLE 0
  set_instance_parameter_value $inst ERROR_WIDTH 8
  set_instance_parameter_value $inst CHANNEL_ENABLE 0
  set_instance_parameter_value $inst CHANNEL_WIDTH 8
  set_instance_parameter_value $inst PACKET_ENABLE 1
  set_instance_parameter_value $inst PREFETCHER_ENABLE 0
  set_instance_parameter_value $inst PREFETCHER_DATA_WIDTH 32
  set_instance_parameter_value $inst RESPONSE_PORT 2
  set_instance_parameter_value $inst STRIDE_ENABLE 0
  set_instance_parameter_value $inst MAX_STRIDE 1
  set_instance_parameter_value $inst NO_BYTEENABLES 0
  set_instance_parameter_value $inst WRITE_RESPONSE_ENABLE 1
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

add_instance dma_read altera_msgdma
configure_msgdma_common dma_read 1 32 16777216

add_instance dma_write altera_msgdma
configure_msgdma_common dma_write 2 8 4194304

add_connection clk.out_clk reset.clk
add_connection clk.out_clk accel.clk
add_connection clk.out_clk dma_read.clock
add_connection clk.out_clk dma_write.clock
add_connection reset.out_reset accel.reset
add_connection reset.out_reset dma_read.reset_n
add_connection reset.out_reset dma_write.reset_n

add_connection dma_read.st_source accel.pixels_in
add_connection accel.edge_out dma_write.st_sink

set_interface_property clk EXPORT_OF clk.in_clk
set_interface_property reset EXPORT_OF reset.in_reset

set_interface_property accel_csr EXPORT_OF accel.csr

set_interface_property dma_read_csr EXPORT_OF dma_read.csr
set_interface_property dma_read_descriptor EXPORT_OF dma_read.descriptor_slave
set_interface_property dma_read_mm EXPORT_OF dma_read.mm_read
set_interface_property dma_read_irq EXPORT_OF dma_read.csr_irq

set_interface_property dma_write_csr EXPORT_OF dma_write.csr
set_interface_property dma_write_descriptor EXPORT_OF dma_write.descriptor_slave
set_interface_property dma_write_mm EXPORT_OF dma_write.mm_write
set_interface_property dma_write_irq EXPORT_OF dma_write.csr_irq

sync_sysinfo_parameters
save_system [file join $output_dir ${system_name}.qsys]
