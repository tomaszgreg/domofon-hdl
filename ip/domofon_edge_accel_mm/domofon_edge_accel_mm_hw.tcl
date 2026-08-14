package require -exact qsys 26.1

if {[info exists ::env(DOMOFON_HDL_ROOT)] && [string length $::env(DOMOFON_HDL_ROOT)] > 0} {
  set ::domofon_edge_accel_hdl_root $::env(DOMOFON_HDL_ROOT)
} else {
  set ::domofon_edge_accel_hdl_root "/home/togr/domofon/hdl"
}

set_module_property NAME domofon_edge_accel_mm
set_module_property DISPLAY_NAME "Domofon Edge Accelerator MM"
set_module_property DESCRIPTION "Avalon-MM/Avalon-ST wrapper for domofon image pre-processing"
set_module_property VERSION 0.2
set_module_property GROUP "Domofon"
set_module_property AUTHOR "domofon"
set_module_property INTERNAL false
set_module_property OPAQUE_ADDRESS_MAP false
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true
set_module_property EDITABLE true
set_module_property SUPPORTED_DEVICE_FAMILIES {"Agilex 5"}

add_parameter MAX_WIDTH INTEGER 2048
set_parameter_property MAX_WIDTH DISPLAY_NAME "Maximum frame width"
set_parameter_property MAX_WIDTH ALLOWED_RANGES 64:65535
set_parameter_property MAX_WIDTH HDL_PARAMETER true

add_fileset quartus_synth QUARTUS_SYNTH domofon_edge_accel_add_files
set_fileset_property quartus_synth TOP_LEVEL domofon_edge_accel_mm
set_fileset_property quartus_synth ENABLE_RELATIVE_INCLUDE_PATHS false

add_fileset sim_verilog SIM_VERILOG domofon_edge_accel_add_files
set_fileset_property sim_verilog TOP_LEVEL domofon_edge_accel_mm
set_fileset_property sim_verilog ENABLE_RELATIVE_INCLUDE_PATHS false

proc domofon_edge_accel_add_files {entity_name} {
  set rtl_dir [file join $::domofon_edge_accel_hdl_root rtl]
  add_fileset_file preproc_pkg.sv SYSTEM_VERILOG PATH [file join $rtl_dir preproc_pkg.sv]
  add_fileset_file domofon_pixel_core.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_pixel_core.sv]
  add_fileset_file domofon_edge_stream_wrapper.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_edge_stream_wrapper.sv]
  # The 4 px/clock pair. Both listed even though only the x4 wrapper is
  # instantiated today: the 1-pixel core is still the reference the
  # differential bench measures against, and dropping it from the fileset
  # would make that bench unbuildable from the component.
  # domofon_pixel_filter is a separate module only the x4 core instantiates
  # (four times, one per lane) -- the 1-pixel core has the filter inline, which
  # is why this file was never in the project before and why leaving it out
  # elaborates cleanly right up to "undefined entity domofon_pixel_filter".
  add_fileset_file domofon_pixel_filter.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_pixel_filter.sv]
  add_fileset_file domofon_pixel_core_x4.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_pixel_core_x4.sv]
  add_fileset_file domofon_edge_stream_wrapper_x4.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_edge_stream_wrapper_x4.sv]
  add_fileset_file domofon_cnn_preproc_x4.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_cnn_preproc_x4.sv]
  add_fileset_file domofon_edge_accel_mm.sv SYSTEM_VERILOG PATH [file join $rtl_dir domofon_edge_accel_mm.sv] TOP_LEVEL_FILE
}

add_interface clk clock sink
set_interface_property clk clockRate 100000000
add_interface_port clk clk clk Input 1

add_interface reset reset sink
set_interface_property reset associatedClock clk
set_interface_property reset synchronousEdges DEASSERT
add_interface_port reset rst_n reset_n Input 1

add_interface csr avalon slave
set_interface_property csr addressAlignment NATIVE
set_interface_property csr addressUnits WORDS
set_interface_property csr addressSpan 256
set_interface_property csr associatedClock clk
set_interface_property csr associatedReset reset
set_interface_property csr bitsPerSymbol 8
set_interface_property csr explicitAddressSpan 1
set_interface_property csr readLatency 0
set_interface_property csr readWaitTime 0
set_interface_property csr writeWaitTime 0
add_interface_port csr avs_address address Input 6
add_interface_port csr avs_read read Input 1
add_interface_port csr avs_write write Input 1
add_interface_port csr avs_writedata writedata Input 32
add_interface_port csr avs_readdata readdata Output 32
add_interface_port csr avs_waitrequest waitrequest Output 1

add_interface pixels_in avalon_streaming sink
set_interface_property pixels_in associatedClock clk
set_interface_property pixels_in associatedReset reset
set_interface_property pixels_in dataBitsPerSymbol 8
set_interface_property pixels_in symbolsPerBeat 4
set_interface_property pixels_in readyLatency 0
add_interface_port pixels_in ast_in_valid valid Input 1
add_interface_port pixels_in ast_in_ready ready Output 1
add_interface_port pixels_in ast_in_data data Input 32
add_interface_port pixels_in ast_in_startofpacket startofpacket Input 1
add_interface_port pixels_in ast_in_endofpacket endofpacket Input 1
add_interface_port pixels_in ast_in_empty empty Input 2

add_interface edge_out avalon_streaming source
set_interface_property edge_out associatedClock clk
set_interface_property edge_out associatedReset reset
set_interface_property edge_out dataBitsPerSymbol 8
set_interface_property edge_out symbolsPerBeat 1
set_interface_property edge_out readyLatency 0
add_interface_port edge_out ast_edge_valid valid Output 1
add_interface_port edge_out ast_edge_ready ready Input 1
add_interface_port edge_out ast_edge_data data Output 8
add_interface_port edge_out ast_edge_startofpacket startofpacket Output 1
add_interface_port edge_out ast_edge_endofpacket endofpacket Output 1

add_interface hough_out avalon_streaming source
set_interface_property hough_out associatedClock clk
set_interface_property hough_out associatedReset reset
set_interface_property hough_out dataBitsPerSymbol 8
set_interface_property hough_out symbolsPerBeat 4
set_interface_property hough_out readyLatency 0
add_interface_port hough_out ast_hough_valid valid Output 1
add_interface_port hough_out ast_hough_ready ready Input 1
add_interface_port hough_out ast_hough_data data Output 32
add_interface_port hough_out ast_hough_startofpacket startofpacket Output 1
add_interface_port hough_out ast_hough_endofpacket endofpacket Output 1
# Required for the same reason ast_in_empty was added to pixels_in
# (create_dma_subsystem.tcl): Platform Designer's avalon_st_adapter, when
# it width-converts a narrow (32-bit/4-symbol) source into the wide
# (256-bit) mSGDMA write sink, requires an "empty" port on the narrow
# side or generation fails ("input interface uses the empty signal,
# output interface does not"). Always driven 0 in RTL -- hit words are
# always full 32-bit, never partial.
add_interface_port hough_out ast_hough_empty empty Output 2

# CNN engine control conduit: exported flat to golden_top, where the CNN
# engine + AXI adapter live on the LPDDR4B axi4 clock. All signals are
# quasi-static levels or toggle-sequence handshakes (2FF-synchronized on
# the consumer side) -- see the port-list comment in
# domofon_edge_accel_mm.sv. Declared as one conduit so qsys exports it as
# plain wires without inferring any protocol.
#
# This has to match create_dma_subsystem.tcl's instantiation-level copy port
# for port. The instantiation is what the subsystem wires up, but generation
# cross-checks it against the component footprint declared here and fails with
# "accel declares port X which is missing in file domofon_edge_accel_mm_0.ip"
# for every port present in only one of the two.
add_interface cnn_ctrl conduit end
set_interface_property cnn_ctrl associatedClock clk
set_interface_property cnn_ctrl associatedReset reset
add_interface_port cnn_ctrl cnn_mem_owner mem_owner Output 1
add_interface_port cnn_ctrl cnn_start_seq start_seq Output 1
add_interface_port cnn_ctrl cnn_blob_base blob_base Output 32
add_interface_port cnn_ctrl cnn_bufa bufa Output 32
add_interface_port cnn_ctrl cnn_bufb bufb Output 32
add_interface_port cnn_ctrl cnn_bufin bufin Output 32
add_interface_port cnn_ctrl cnn_bufout bufout Output 32
add_interface_port cnn_ctrl cnn_mem_addr mem_addr Output 32
add_interface_port cnn_ctrl cnn_mem_wdata mem_wdata Output 32
add_interface_port cnn_ctrl cnn_mem_wseq mem_wseq Output 1
add_interface_port cnn_ctrl cnn_mem_rseq mem_rseq Output 1
add_interface_port cnn_ctrl cnn_mem_flush_seq mem_flush_seq Output 1
add_interface_port cnn_ctrl cnn_soft_rst soft_rst Output 1
add_interface_port cnn_ctrl cnn_busy busy Input 1
add_interface_port cnn_ctrl cnn_done done Input 1
add_interface_port cnn_ctrl cnn_layer layer Input 6
add_interface_port cnn_ctrl cnn_mem_rdata mem_rdata Input 32
add_interface_port cnn_ctrl cnn_mem_rack_seq mem_rack_seq Input 1
add_interface_port cnn_ctrl cnn_words_count words_count Input 32
# Detector input pre-processor, on the same conduit.
add_interface_port cnn_ctrl preproc_base pre_base Output 32
add_interface_port cnn_ctrl preproc_m_data pre_m_data Output 32
add_interface_port cnn_ctrl preproc_m_valid pre_m_valid Output 1
add_interface_port cnn_ctrl preproc_m_ready pre_m_ready Input 1
add_interface_port cnn_ctrl preproc_m_sop pre_m_sop Output 1
add_interface_port cnn_ctrl preproc_wr_drained pre_wr_drained Input 1

add_interface irq interrupt sender
set_interface_property irq ENABLED false
set_interface_property irq associatedAddressablePoint csr
set_interface_property irq associatedClock clk
set_interface_property irq associatedReset reset
set_interface_property irq irqScheme NONE
add_interface_port irq irq irq Output 1
