package require -exact qsys 26.1

proc domofon_required {name} {
  if {![info exists ::$name]} {
    error "Missing required variable ::$name"
  }
  set value [set ::$name]
  if {[string compare $value ""] == 0} {
    error "Missing required variable ::$name"
  }
  return $value
}

proc domofon_optional {name default_value} {
  if {![info exists ::$name]} {
    return $default_value
  }
  set value [set ::$name]
  if {[string compare $value ""] == 0} {
    return $default_value
  }
  return $value
}

proc domofon_add_connection {from_if to_if} {
  set conn "${from_if}/${to_if}"
  add_connection $from_if $to_if
  return $conn
}

proc domofon_add_mapped_connection {from_if to_if base_address} {
  set conn [domofon_add_connection $from_if $to_if]
  set_connection_parameter_value $conn baseAddress $base_address
  return $conn
}

set instance_name [domofon_optional domofon_attach_instance domofon_dma]

set clk_if [domofon_required domofon_attach_clk]
set reset_if [domofon_required domofon_attach_reset]
set csr_master [domofon_required domofon_attach_csr_master]
set mem_slave [domofon_required domofon_attach_mem_slave]

set read_mem_slave [domofon_optional domofon_attach_read_mem_slave $mem_slave]
set write_mem_slave [domofon_optional domofon_attach_write_mem_slave $mem_slave]

set irq_receiver [domofon_required domofon_attach_irq_receiver]
set read_irq_receiver [domofon_optional domofon_attach_read_irq_receiver $irq_receiver]
set write_irq_receiver [domofon_optional domofon_attach_write_irq_receiver $irq_receiver]
set hough_write_irq_receiver [domofon_optional domofon_attach_hough_write_irq_receiver $irq_receiver]
set accel_irq_receiver [domofon_optional domofon_attach_accel_irq_receiver ""]
if {[string compare $accel_irq_receiver ""] != 0} {
  error "domofon_dma.accel_irq is not exported in the MVP subsystem; leave DOMOFON_ATTACH_ACCEL_IRQ_RECEIVER unset"
}

set read_irq_number [domofon_optional domofon_attach_read_irq_number 2]
set write_irq_number [domofon_optional domofon_attach_write_irq_number 3]
set hough_write_irq_number [domofon_optional domofon_attach_hough_write_irq_number 4]
set accel_irq_number [domofon_optional domofon_attach_accel_irq_number 2]

set read_csr_base [domofon_optional domofon_attach_read_csr_base 0x20000]
set read_desc_base [domofon_optional domofon_attach_read_desc_base 0x20020]
set write_csr_base [domofon_optional domofon_attach_write_csr_base 0x20040]
set write_desc_base [domofon_optional domofon_attach_write_desc_base 0x20060]
set hough_write_csr_base [domofon_optional domofon_attach_hough_write_csr_base 0x20080]
set hough_write_desc_base [domofon_optional domofon_attach_hough_write_desc_base 0x200a0]
set accel_csr_base [domofon_optional domofon_attach_accel_csr_base 0x20400]
set read_mem_base [domofon_optional domofon_attach_read_mem_base 0x00000000]
set write_mem_base [domofon_optional domofon_attach_write_mem_base 0x00000000]
set hough_write_mem_slave [domofon_optional domofon_attach_hough_write_mem_slave $write_mem_slave]
set hough_write_mem_base [domofon_optional domofon_attach_hough_write_mem_base 0x00000000]

if {[lsearch -exact [get_instances] $instance_name] >= 0} {
  remove_instance $instance_name
  puts "domofon: removed pre-existing $instance_name instance before re-attaching"
}
add_instance $instance_name domofon_dma_subsystem

domofon_add_connection $clk_if ${instance_name}.clk
domofon_add_connection $reset_if ${instance_name}.reset

domofon_add_mapped_connection $csr_master ${instance_name}.dma_read_csr $read_csr_base
domofon_add_mapped_connection $csr_master ${instance_name}.dma_read_descriptor $read_desc_base
domofon_add_mapped_connection $csr_master ${instance_name}.dma_write_csr $write_csr_base
domofon_add_mapped_connection $csr_master ${instance_name}.dma_write_descriptor $write_desc_base
domofon_add_mapped_connection $csr_master ${instance_name}.dma_hough_write_csr $hough_write_csr_base
domofon_add_mapped_connection $csr_master ${instance_name}.dma_hough_write_descriptor $hough_write_desc_base
domofon_add_mapped_connection $csr_master ${instance_name}.accel_csr $accel_csr_base

domofon_add_mapped_connection ${instance_name}.dma_read_mm $read_mem_slave $read_mem_base
domofon_add_mapped_connection ${instance_name}.dma_write_mm $write_mem_slave $write_mem_base
domofon_add_mapped_connection ${instance_name}.dma_hough_write_mm $hough_write_mem_slave $hough_write_mem_base

set read_irq_conn [domofon_add_connection $read_irq_receiver ${instance_name}.dma_read_irq]
set write_irq_conn [domofon_add_connection $write_irq_receiver ${instance_name}.dma_write_irq]
set hough_write_irq_conn [domofon_add_connection $hough_write_irq_receiver ${instance_name}.dma_hough_write_irq]

set_connection_parameter_value $read_irq_conn irqNumber $read_irq_number
set_connection_parameter_value $write_irq_conn irqNumber $write_irq_number
set_connection_parameter_value $hough_write_irq_conn irqNumber $hough_write_irq_number

send_message info "domofon_dma.accel_irq is not exported in the MVP subsystem"

# CNN engine control conduit: exported flat to golden_top (unique name --
# see the reset-name-stealing trap documented in
# attach_lpddr4b_bringup_to_parent.tcl before renaming this).
set_interface_property cnn_ctrl EXPORT_OF ${instance_name}.cnn_ctrl

sync_sysinfo_parameters

set output_file [domofon_optional domofon_attach_output ""]
if {[string compare $output_file ""] == 0} {
  save_system
} else {
  save_system $output_file
}
