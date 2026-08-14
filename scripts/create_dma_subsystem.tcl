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

proc domofon_env_int {name default} {
  if {[info exists ::env($name)] && [string compare $::env($name) ""] != 0} {
    if {![string is integer -strict $::env($name)]} {
      error "$name must be an integer, got '$::env($name)'"
    }
    return $::env($name)
  }
  return $default
}

set dma_burst_enable [domofon_env_int DOMOFON_DMA_BURST_ENABLE 1]
set dma_max_burst_count [domofon_env_int DOMOFON_DMA_MAX_BURST_COUNT 16]
set dma_programmable_burst_enable [domofon_env_int DOMOFON_DMA_PROGRAMMABLE_BURST_ENABLE 1]
# 256, not 32: matches the F2SDRAM/AXI4 bridge's native width
# (subsys_hps.f2sdram_adapter_axi4_sub, datawidth=256 per qsys_top's
# address map). At 32 bits, every dma_read beat only moved 4 bytes but
# still paid what measured out to a full, non-bursted round trip through
# the bridge (~30 cycles/beat @ the confirmed-100MHz clk_100, TimeQuest
# setup slack +1.4ns/0 failing endpoints -- so not a clocking problem
# either): a FullHD frame (8.3MB) took ~623-680ms regardless of the
# mSGDMA's own BURST_ENABLE/MAX_BURST_COUNT, consistent with the
# width-mismatched leg of the bridge not coalescing narrow beats into
# wide ones. Requires accel.pixels_in's ast_in_empty port (added
# alongside this) so Platform Designer's width adapter has a defined
# last-beat semantics to convert from.
set dma_read_data_width [domofon_env_int DOMOFON_DMA_READ_DATA_WIDTH 256]
# Widening dma_read alone (above) measured ZERO throughput change --
# because domofon_edge_stream_wrapper.sv's flow control couples input
# acceptance to output readiness:
#   assign in_ready = ((!edge_valid) || edge_ready) && core_ready;
# accel.edge_out never stalls (backpressure only comes from dma_write), so
# whatever the write side's per-beat cost is, it throttles the WHOLE
# pipeline including the read side. At the old DATA_WIDTH=8, a FullHD edge
# map (259200 bytes) needs 259200 write beats -- coincidentally the exact
# same beat count the widened 256-bit read side needs for the 8.3MB input
# (259200 too), so the write side was very plausibly the dominant or
# co-dominant bottleneck the whole time, unaffected by only widening read.
set dma_write_data_width [domofon_env_int DOMOFON_DMA_WRITE_DATA_WIDTH 256]

file mkdir $output_dir
cd $output_dir

create_system $system_name
set_project_property DEVICE_FAMILY {Agilex 5}
set_project_property HIDE_FROM_IP_CATALOG {false}
set_use_testbench_naming_pattern 0 {}

proc add_domofon_edge_accel_component {} {
  global output_dir
  file mkdir ip/domofon_dma_subsystem
  set accel_ip_file [file join $output_dir ip domofon_dma_subsystem domofon_edge_accel_mm_0.ip]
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
  # explicitAddressSpan holds the span VALUE in bytes (it is not a boolean
  # enable flag). Setting it to 1 collapsed the exported csr window to a
  # single word: qsys_top's map decoded only 0x20100-0x20104, so every accel
  # register past CONTROL (STATUS, FRAME_SIZE, ROIs, ...) landed in unmapped
  # bus space and returned bus errors to the HPS (SIGBUS in userspace).
  # 256 bytes = the full register file per hdl/docs/register_map.md, and
  # matches the 6-bit word address (64 words) declared above.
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
  # Adding ports re-derives the interface parameters, silently reverting any
  # span configured earlier (verified: the earlier sets ran cleanly yet the
  # persisted value stayed at the 1-word default). Set the span again AFTER
  # the ports so the explicit 256-byte window is what actually gets saved.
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
  # 2 bits = ceil(log2(symbolsPerBeat=4)). Needed so Platform Designer's
  # avalon_st_adapter can convert from a wider dma_read.st_source (which
  # gets an "empty" port once DATA_WIDTH > 32) down to this fixed 32-bit
  # interface -- without it, generation fails with "input interface uses
  # the empty signal, output interface does not" (hit and confirmed while
  # widening dma_read to 256 bits). Wired straight through to
  # domofon_edge_accel_mm.sv's ast_in_empty, which never reads it.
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

  add_instantiation_interface hough_out avalon_streaming OUTPUT
  set_instantiation_interface_parameter_value hough_out associatedClock clk
  set_instantiation_interface_parameter_value hough_out associatedReset reset
  set_instantiation_interface_parameter_value hough_out dataBitsPerSymbol 8
  set_instantiation_interface_parameter_value hough_out readyLatency 0
  set_instantiation_interface_parameter_value hough_out symbolsPerBeat 4
  add_instantiation_interface_port hough_out ast_hough_valid valid 1 STD_LOGIC Output
  add_instantiation_interface_port hough_out ast_hough_ready ready 1 STD_LOGIC Input
  add_instantiation_interface_port hough_out ast_hough_data data 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port hough_out ast_hough_startofpacket startofpacket 1 STD_LOGIC Output
  add_instantiation_interface_port hough_out ast_hough_endofpacket endofpacket 1 STD_LOGIC Output
  # Same reason as pixels_in's ast_in_empty above: the adapter that widens
  # this 32-bit hit-record stream up to dma_hough_write's 256-bit sink
  # requires an "empty" port on the narrow side. Always 0 in RTL.
  add_instantiation_interface_port hough_out ast_hough_empty empty 2 STD_LOGIC_VECTOR Output

  # CNN engine control conduit (see domofon_edge_accel_mm.sv port comment):
  # quasi-static levels + toggle-sequence handshakes, exported flat all the
  # way to golden_top where the CNN engine lives on the LPDDR4B axi4 clock.
  add_instantiation_interface cnn_ctrl conduit OUTPUT
  set_instantiation_interface_parameter_value cnn_ctrl associatedClock clk
  set_instantiation_interface_parameter_value cnn_ctrl associatedReset reset
  add_instantiation_interface_port cnn_ctrl cnn_mem_owner mem_owner 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl cnn_start_seq start_seq 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl cnn_blob_base blob_base 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_bufa bufa 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_bufb bufb 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_bufin bufin 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_bufout bufout 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_mem_addr mem_addr 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_mem_wdata mem_wdata 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl cnn_mem_wseq mem_wseq 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl cnn_mem_rseq mem_rseq 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl cnn_mem_flush_seq mem_flush_seq 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl cnn_soft_rst soft_rst 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl cnn_busy busy 1 STD_LOGIC Input
  add_instantiation_interface_port cnn_ctrl cnn_done done 1 STD_LOGIC Input
  add_instantiation_interface_port cnn_ctrl cnn_layer layer 6 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port cnn_ctrl cnn_mem_rdata mem_rdata 32 STD_LOGIC_VECTOR Input
  add_instantiation_interface_port cnn_ctrl cnn_mem_rack_seq mem_rack_seq 1 STD_LOGIC Input
  add_instantiation_interface_port cnn_ctrl cnn_words_count words_count 32 STD_LOGIC_VECTOR Input

  # Detector input pre-processor, riding the same conduit rather than a new
  # one: the export chain for cnn_ctrl already exists at both levels, and
  # adding an export name is the operation that silently steals a pre-existing
  # one (qsys-generation pitfall #6). Only what golden_top consumes is here --
  # the enable bit and the quantisation-table writes never leave the
  # accelerator. The stream is 32-bit pixels on clk_100; the gather, the CDC
  # and the memory-port client are all in domofon_cnn_preproc_writer up in
  # golden_top, which is where clk_axi exists.
  add_instantiation_interface_port cnn_ctrl preproc_base pre_base 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl preproc_m_data pre_m_data 32 STD_LOGIC_VECTOR Output
  add_instantiation_interface_port cnn_ctrl preproc_m_valid pre_m_valid 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl preproc_m_ready pre_m_ready 1 STD_LOGIC Input
  add_instantiation_interface_port cnn_ctrl preproc_m_sop pre_m_sop 1 STD_LOGIC Output
  add_instantiation_interface_port cnn_ctrl preproc_wr_drained pre_wr_drained 1 STD_LOGIC Input

  # accel.irq is disabled at the component level (domofon_edge_accel_mm_hw.tcl)
  # since it's not exported in this MVP subsystem, so no matching port needs
  # to be declared here.

  save_instantiation
}

proc configure_msgdma_common {inst mode data_width max_byte burst_enable max_burst_count programmable_burst_enable} {
  set_instance_parameter_value $inst MODE $mode
  set_instance_parameter_value $inst DATA_WIDTH $data_width
  set_instance_parameter_value $inst USE_FIX_ADDRESS_WIDTH 1
  # 32, not 38. All three masters have exactly one memory-mapped connection,
  # to subsys_hps.f2sdram_adapter_axi4_sub, and Qsys decodes that slave with
  # addressWidthSysInfo=32 over a 0x0..0x100000000 span. The top six bits of
  # a 38-bit address therefore go nowhere: they are dropped in the
  # interconnect, and the driver already writes zero into the extended
  # descriptor's high-address words (msgdma.go packs readAddr>>32 and
  # writeAddr>>32) because the board's highest physical address is
  # 0xbeefffff -- 873MB of DRAM, top of /proc/iomem at ~3.0GiB.
  #
  # So this costs an address datapath and a 38->32 adaptation in each of the
  # three masters, and buys nothing. It also makes the design's address
  # width disagree with its slave's, which is the sort of disagreement the
  # interconnect resolves differently depending on what else is attached --
  # suspected in the FPGA-to-memory failure after the JTAG debug chain (and
  # with it the 40-bit address span extender) was removed.
  #
  # Nothing here reaches LPDDR4B: that memory is wired outside Qsys straight
  # to the CNN engine's own AXI master, and its address bus in golden_top.v
  # is 30 bits wide, narrower than this either way.
  set_instance_parameter_value $inst FIX_ADDRESS_WIDTH [domofon_env_int DOMOFON_DMA_ADDRESS_WIDTH 32]
  set_instance_parameter_value $inst MAX_BYTE $max_byte
  set_instance_parameter_value $inst TRANSFER_TYPE {Unaligned Accesses}
  set_instance_parameter_value $inst BURST_ENABLE $burst_enable
  set_instance_parameter_value $inst MAX_BURST_COUNT $max_burst_count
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
  set_instance_parameter_value $inst PROGRAMMABLE_BURST_ENABLE $programmable_burst_enable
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
configure_msgdma_common dma_read 1 $dma_read_data_width 16777216 $dma_burst_enable $dma_max_burst_count $dma_programmable_burst_enable

add_instance dma_write altera_msgdma
configure_msgdma_common dma_write 2 $dma_write_data_width 4194304 $dma_burst_enable $dma_max_burst_count $dma_programmable_burst_enable

# Hough hit-stream write engine: same 256-bit F2SDRAM-native width as
# dma_write (the whole point of today's DMA fix was avoiding the narrow
# 32-bit path's ~30-cycle-per-beat cost -- see dma_write_data_width
# comment above; a hit-record stream at ~12.6MB/frame would take the same
# ~20x hit if left narrow). accel.hough_out is a 32-bit/4-symbol Avalon-ST
# source (see add_domofon_edge_accel_component's hough_out declaration);
# Platform Designer auto-inserts a width-up adapter packing 8 hit-records
# per 256-bit beat, using accel's ast_hough_empty for the (always-zero,
# since hit words are always full 32-bit) last-beat symbol count.
set dma_hough_write_data_width [domofon_env_int DOMOFON_DMA_HOUGH_WRITE_DATA_WIDTH 256]
add_instance dma_hough_write altera_msgdma
configure_msgdma_common dma_hough_write 2 $dma_hough_write_data_width 16777216 $dma_burst_enable $dma_max_burst_count $dma_programmable_burst_enable

add_connection clk.out_clk reset.clk
add_connection clk.out_clk accel.clk
add_connection clk.out_clk dma_read.clock
add_connection clk.out_clk dma_write.clock
add_connection clk.out_clk dma_hough_write.clock
add_connection reset.out_reset accel.reset
add_connection reset.out_reset dma_read.reset_n
add_connection reset.out_reset dma_write.reset_n
add_connection reset.out_reset dma_hough_write.reset_n
add_connection accel.hough_out dma_hough_write.st_sink

# DOMOFON_DMA_BYPASS_ACCEL=1: wire dma_read.st_source directly to
# dma_write.st_sink, skipping accel entirely, to isolate whether the
# ~623ms/FullHD-frame cost is the DMA/F2SDRAM path itself or something in
# domofon_edge_accel_mm. Both sides are the same 256-bit width (see
# dma_read_data_width/dma_write_data_width above), so this is a direct
# connection with no width adapter in between -- as close to "raw DMA
# round trip through this exact fabric path" as this topology allows
# without physically removing accel from the system. TEMPORARY/diagnostic
# only: accel's pixels_in/edge_out ports are left unconnected in this mode
# (Platform Designer tolerates an unused exported interface), so accel's
# own CSR/status registers stay readable but frozen at whatever RESET left
# them -- expected and fine for this test.
if {[domofon_env_int DOMOFON_DMA_BYPASS_ACCEL 0]} {
  add_connection dma_read.st_source dma_write.st_sink
} else {
  add_connection dma_read.st_source accel.pixels_in
  add_connection accel.edge_out dma_write.st_sink
}

set_interface_property clk EXPORT_OF clk.in_clk
set_interface_property reset EXPORT_OF reset.in_reset

set_interface_property accel_csr EXPORT_OF accel.csr
set_interface_property cnn_ctrl EXPORT_OF accel.cnn_ctrl

set_interface_property dma_read_csr EXPORT_OF dma_read.csr
set_interface_property dma_read_descriptor EXPORT_OF dma_read.descriptor_slave
set_interface_property dma_read_mm EXPORT_OF dma_read.mm_read
set_interface_property dma_read_irq EXPORT_OF dma_read.csr_irq

set_interface_property dma_write_csr EXPORT_OF dma_write.csr
set_interface_property dma_write_descriptor EXPORT_OF dma_write.descriptor_slave
set_interface_property dma_write_mm EXPORT_OF dma_write.mm_write
set_interface_property dma_write_irq EXPORT_OF dma_write.csr_irq

set_interface_property dma_hough_write_csr EXPORT_OF dma_hough_write.csr
set_interface_property dma_hough_write_descriptor EXPORT_OF dma_hough_write.descriptor_slave
set_interface_property dma_hough_write_mm EXPORT_OF dma_hough_write.mm_write
set_interface_property dma_hough_write_irq EXPORT_OF dma_hough_write.csr_irq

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

# save_system stores the accel component reference relative to the
# standalone domofon_pixel_core project directory (hdl root). When this
# system is later nested inside a parent .qsys (e.g. GHRD/qsys_top.qsys)
# found via --search-path, that relative reference resolves against the
# PARENT project's directory instead, causing "File not found". Rewrite it
# to an absolute path so it resolves the same way regardless of who embeds
# this subsystem.
domofon_absolutize_component_path $qsys_path \
  "build/platform/ip/domofon_dma_subsystem/domofon_edge_accel_mm_0.ip" \
  [file join $output_dir ip domofon_dma_subsystem domofon_edge_accel_mm_0.ip]

# Qsys refuses to persist the explicit 256-byte span set above through
# set_instantiation_interface_parameter_value (the sets execute cleanly but
# the saved files keep the 1-word default, collapsing the exported csr
# window to 4 bytes -- 0x20100..0x20104 in qsys_top's map). Patch the saved
# XML directly, the same approach domofon_absolutize_component_path already
# uses. Covers both the plain ipxact parameters (.ip) and the escaped
# generic-component snapshots (.ip and .qsys), plus the cached address-map
# strings.
proc domofon_force_accel_csr_span {path} {
  set fh [open $path r]
  set data [read $fh]
  close $fh
  set original $data

  # ipxact:parameter blocks (addressSpan / explicitAddressSpan)
  regsub -all \
    {(<ipxact:displayName>Address span</ipxact:displayName>\s*<ipxact:value>)1(</ipxact:value>)} \
    $data {\g{1}256\g{2}} data
  regsub -all \
    {(<ipxact:displayName>Explicit address span</ipxact:displayName>\s*<ipxact:value>)1(</ipxact:value>)} \
    $data {\g{1}256\g{2}} data

  # Escaped generic-component parameter snapshots
  regsub -all \
    {(&lt;key&gt;addressSpan&lt;/key&gt;\s*&lt;value&gt;)1(&lt;/value&gt;)} \
    $data {\g{1}256\g{2}} data
  regsub -all \
    {(&lt;key&gt;explicitAddressSpan&lt;/key&gt;\s*&lt;value&gt;)1(&lt;/value&gt;)} \
    $data {\g{1}256\g{2}} data

  # Cached address-map strings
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
  [file join $output_dir ip domofon_dma_subsystem domofon_edge_accel_mm_0.ip]
