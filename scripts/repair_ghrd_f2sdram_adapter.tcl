package require qsys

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

proc domofon_connection_exists {from_if to_if} {
  if {[catch {get_connections $from_if} existing]} {
    return 0
  }
  return [expr {[lsearch -exact $existing "${from_if}/${to_if}"] >= 0}]
}

proc domofon_try_add_connection {from_if to_if} {
  set conn "${from_if}/${to_if}"
  if {[domofon_connection_exists $from_if $to_if]} {
    send_message info "connection already present $conn"
    return $conn
  }
  if {[catch {add_connection $from_if $to_if} err]} {
    send_message info "skip connection ${conn}: $err"
    return ""
  }
  return $conn
}

proc domofon_try_remove_connection {from_if to_if} {
  set conn "${from_if}/${to_if}"
  if {![domofon_connection_exists $from_if $to_if]} {
    send_message info "skip removing missing connection $conn"
    return
  }
  if {[catch {remove_connection $conn}]} {
    send_message info "skip removing missing connection $conn"
    return
  }
  send_message info "removed connection $conn"
}

proc domofon_wire_direct_irqs {} {
  # A previous design combined these four sources into one pre-packed
  # 32-bit vector via a custom domofon_irq_mapper IP and connected that
  # single "sender" into subsys_hps.f2h_irq0_in. Quartus always inserts its
  # own altera_irq_mapper for any connection into this native HPS interrupt
  # receiver, and that auto-inserted mapper only accepts a single request
  # bit per sender, positioned via the irqNumber connection parameter -- it
  # does not pass a pre-packed wide sender through unchanged. In the
  # generated netlist the auto mapper's receiver0 port ended up 1 bit wide,
  # silently dropping 3 of the 4 interrupts (only bit 0 of the custom
  # vector ever reached the HPS). Connecting each source directly with its
  # own irqNumber lets Quartus's native fabric build the combined vector
  # correctly instead, matching the bit positions the custom RTL used
  # (button=1, dipsw=0, dma_read=2, dma_write=3).
  if {[lsearch -exact [get_instances] domofon_irq_mapper] >= 0} {
    foreach {receiver sender} {
      domofon_irq_mapper.receiver0 subsys_periph.button_pio_irq
      domofon_irq_mapper.receiver1 subsys_periph.dipsw_pio_irq
      domofon_irq_mapper.receiver2 domofon_dma.dma_read_irq
      domofon_irq_mapper.receiver3 domofon_dma.dma_write_irq
      subsys_hps.f2h_irq0_in domofon_irq_mapper.sender
    } {
      domofon_try_remove_connection $receiver $sender
    }
    domofon_try_remove_connection clk_100.out_clk domofon_irq_mapper.clk
    domofon_try_remove_connection rst_in.out_reset domofon_irq_mapper.clk_reset
    domofon_try_remove_connection rst_in.out_reset domofon_irq_mapper.reset
    remove_instance domofon_irq_mapper
  }

  foreach {sender number} {
    subsys_periph.button_pio_irq 1
    subsys_periph.dipsw_pio_irq  0
    domofon_dma.dma_read_irq     2
    domofon_dma.dma_write_irq    3
  } {
    set conn [domofon_try_add_connection subsys_hps.f2h_irq0_in $sender]
    if {[string compare $conn ""] != 0} {
      set_connection_parameter_value $conn irqNumber $number
    }
  }
}

proc domofon_set_xml_entry_value {block key value} {
  set key_token "&lt;key&gt;${key}&lt;/key&gt;"
  set key_pos [string first $key_token $block]
  if {$key_pos < 0} {
    return $block
  }

  set entry_end [string first "&lt;/entry&gt;" $block $key_pos]
  if {$entry_end < 0} {
    return $block
  }

  set value_open "&lt;value&gt;"
  set value_close "&lt;/value&gt;"
  set value_start [string first $value_open $block $key_pos]
  if {$value_start >= 0 && $value_start < $entry_end} {
    set content_start [expr {$value_start + [string length $value_open]}]
    set close_start [string first $value_close $block $content_start]
    if {$close_start >= $content_start && $close_start < $entry_end} {
      set value_end [expr {$close_start + [string length $value_close] - 1}]
      return [string replace $block $value_start $value_end "${value_open}${value}${value_close}"]
    }
  }

  set line_start [string last "\n" $block $key_pos]
  if {$line_start < 0} {
    set line_start -1
  }
  set indent [string range $block [expr {$line_start + 1}] [expr {$key_pos - 1}]]
  set line_end [string first "\n" $block $key_pos]
  if {$line_end < 0 || $line_end > $entry_end} {
    return $block
  }

  set inserted "\n${indent}&lt;value&gt;${value}&lt;/value&gt;\n"
  return [string replace $block $line_end $line_end $inserted]
}

proc domofon_patch_irq_interface_block {data iface clock reset} {
  set marker "&lt;name&gt;${iface}&lt;/name&gt;"
  set pos 0
  while {1} {
    set start [string first $marker $data $pos]
    if {$start < 0} {
      break
    }
    set end [string first "&lt;/interface&gt;" $data $start]
    if {$end < 0} {
      break
    }
    set end [expr {$end + [string length "&lt;/interface&gt;"] - 1}]
    set block [string range $data $start $end]
    set updated $block

    set updated [domofon_set_xml_entry_value $updated associatedClock $clock]
    set updated [domofon_set_xml_entry_value $updated associatedReset $reset]

    if {[string compare $block $updated] != 0} {
      set data [string replace $data $start $end $updated]
      set pos [expr {$start + [string length $updated]}]
    } else {
      set pos [expr {$end + 1}]
    }
  }
  return $data
}

proc domofon_patch_irq_metadata {path patch_specs label} {
  set fh [open $path r]
  set data [read $fh]
  close $fh

  set updated $data
  foreach spec $patch_specs {
    set updated [domofon_patch_irq_interface_block $updated [lindex $spec 0] [lindex $spec 1] [lindex $spec 2]]
  }

  if {[string compare $data $updated] != 0} {
    set fh [open $path w]
    puts -nonewline $fh $updated
    close $fh
    send_message info "Patched $label interrupt associated clock/reset metadata"
  } else {
    send_message warning "$label interrupt associated clock/reset metadata was not patched"
  }
}

proc domofon_patch_interface_entry {path iface key value label} {
  set fh [open $path r]
  set data [read $fh]
  close $fh

  set marker "&lt;name&gt;${iface}&lt;/name&gt;"
  set updated $data
  set pos 0
  set patched 0
  while {1} {
    set start [string first $marker $updated $pos]
    if {$start < 0} {
      break
    }
    set end [string first "&lt;/interface&gt;" $updated $start]
    if {$end < 0} {
      break
    }
    set end [expr {$end + [string length "&lt;/interface&gt;"] - 1}]
    set block [string range $updated $start $end]
    set new_block [domofon_set_xml_entry_value $block $key $value]
    if {[string compare $block $new_block] != 0} {
      set updated [string replace $updated $start $end $new_block]
      set pos [expr {$start + [string length $new_block]}]
      incr patched
    } else {
      set pos [expr {$end + 1}]
    }
  }

  if {$patched > 0} {
    set fh [open $path w]
    puts -nonewline $fh $updated
    close $fh
    send_message info "Patched $label $iface $key metadata"
  } else {
    send_message warning "$label $iface $key metadata was not patched"
  }
}

set ghrd_dir [domofon_optional domofon_ghrd_dir "/home/togr/domofon/GHRD"]

set hps_qsys [file join $ghrd_dir hps_subsys hps_subsys.qsys]
set top_qsys [file join $ghrd_dir qsys_top.qsys]

load_system $hps_qsys

if {[lsearch -exact [get_instances] f2sdram_adapter] >= 0} {
  remove_instance f2sdram_adapter
}

add_instance f2sdram_adapter f2sdram_adapter
set_instance_parameter_value f2sdram_adapter DATA_WIDTH 256

set adapter_interfaces [lsort [get_instance_interfaces f2sdram_adapter]]
foreach required_if {axi4_man axi4_sub clock reset} {
  if {[lsearch -exact $adapter_interfaces $required_if] < 0} {
    error "f2sdram_adapter missing interface $required_if; check qsys --search-path"
  }
}

set conn [domofon_try_add_connection f2sdram_adapter.axi4_man agilex_hps.f2sdram]
if {[string compare $conn ""] != 0} {
  set_connection_parameter_value $conn baseAddress 0x0000
}

set_interface_property f2sdram_adapter_axi4_sub EXPORT_OF f2sdram_adapter.axi4_sub
set_interface_property f2sdram_adapter_clk EXPORT_OF f2sdram_adapter.clock
set_interface_property f2sdram_adapter_rst EXPORT_OF f2sdram_adapter.reset

sync_sysinfo_parameters
save_system
domofon_patch_irq_metadata $hps_qsys {
  {fpga2hps_interrupt_irq0 fpga2hps_clock fpga2hps_reset}
  {fpga2hps_interrupt_irq1 fpga2hps_clock fpga2hps_reset}
} "HPS fpga2hps"

load_system $top_qsys

domofon_try_add_connection clk_100.out_clk subsys_hps.f2sdram_adapter_clk
domofon_try_add_connection rst_in.out_reset subsys_hps.f2sdram_adapter_rst

# ext_hps_f2sdram_master (address-span-extender feeding domofon_dma's mSGDMA
# masters) was wired up to its windowed_slave side but its own expanded_master
# output was never connected further -- it needs to reach the f2sdram_adapter
# so the DMA engines can actually read/write HPS DDR memory, instead of just
# dead-ending inside the fabric.
domofon_try_add_connection ext_hps_f2sdram_master.expanded_master subsys_hps.f2sdram_adapter_axi4_sub

domofon_wire_direct_irqs

sync_sysinfo_parameters
save_system
domofon_patch_irq_metadata $top_qsys {
  {f2h_irq0_in fpga2hps_clk fpga2hps_rst}
  {f2h_irq1_in fpga2hps_clk fpga2hps_rst}
} "qsys_top subsys_hps f2h"
