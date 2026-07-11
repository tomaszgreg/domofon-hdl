package require ::quartus::project

proc domofon_file_contains {path needle} {
  if {![file exists $path]} {
    return 0
  }
  set fh [open $path r]
  set data [read $fh]
  close $fh
  return [expr {[string first $needle $data] >= 0}]
}

proc domofon_remove_assignment {name value} {
  catch {set_global_assignment -name $name -remove $value}
}

proc domofon_set_assignment_once {name value} {
  domofon_remove_assignment $name $value
  set_global_assignment -name $name $value
}

proc domofon_replace_in_file {path from to} {
  if {![file exists $path]} {
    return 0
  }
  set fh [open $path r]
  set data [read $fh]
  close $fh

  set updated [string map [list $from $to] $data]
  if {[string compare $data $updated] == 0} {
    return 0
  }

  set fh [open $path w]
  puts -nonewline $fh $updated
  close $fh
  return 1
}

set ghrd_dir "/home/togr/domofon/GHRD"
if {[llength $quartus(args)] >= 1} {
  set ghrd_dir [lindex $quartus(args) 0]
}

set hdl_dir "/home/togr/domofon/hdl"
if {[llength $quartus(args)] >= 2} {
  set hdl_dir [lindex $quartus(args) 1]
}

set ghrd_dir [file normalize $ghrd_dir]
set hdl_dir [file normalize $hdl_dir]

set source_qsys [file join $ghrd_dir qsys_top_domofon.qsys]
set target_qsys [file join $ghrd_dir qsys_top.qsys]
set backup_qsys [file join $ghrd_dir qsys_top.before-domofon.qsys]
set f2sdram_hw [file join $ghrd_dir custom_ip f2sdram_adapter f2sdram_adapter_hw.tcl]

if {[domofon_replace_in_file $f2sdram_hw "package require -exact qsys 24.3" "package require qsys"]} {
  post_message -type info "Relaxed f2sdram_adapter qsys package version requirement"
}

if {[file exists $source_qsys]} {
  if {![domofon_file_contains $target_qsys "domofon_dma"]} {
    if {![file exists $backup_qsys]} {
      file copy $target_qsys $backup_qsys
      post_message -type info "Backed up qsys_top.qsys to qsys_top.before-domofon.qsys"
    }
    file copy -force $source_qsys $target_qsys
    post_message -type info "Installed qsys_top_domofon.qsys as qsys_top.qsys"
  } else {
    post_message -type info "Keeping existing qsys_top.qsys because it already contains domofon_dma"
  }
} elseif {![domofon_file_contains $target_qsys "domofon_dma"]} {
  post_message -type warning "qsys_top_domofon.qsys not found and qsys_top.qsys does not contain domofon_dma"
}

cd $ghrd_dir
project_open golden_top -revision golden_top

set ip_paths "custom_ip/f2sdram_adapter;custom_ip/**/*;$hdl_dir/ip/domofon_edge_accel_mm;$hdl_dir/ip/domofon_irq_vector_mapper;$hdl_dir/ip/**/*;$hdl_dir/build/platform;$hdl_dir/build/platform/**/*"
domofon_set_assignment_once PROJECT_IP_SEARCH_PATHS $ip_paths
domofon_set_assignment_once IP_SEARCH_PATHS $ip_paths

domofon_remove_assignment QSYS_FILE qsys_top_domofon.qsys
domofon_remove_assignment IP_FILE hps_subsys/ip/hps_subsys/f2sdram_adapter.ip
if {[file exists [file join $ghrd_dir hps_subsys ip hps_subsys hps_subsys_f2sdram_adapter.ip]]} {
  domofon_set_assignment_once IP_FILE hps_subsys/ip/hps_subsys/hps_subsys_f2sdram_adapter.ip
}

foreach rtl_file {
  rtl/preproc_pkg.sv
  rtl/domofon_pixel_core.sv
  rtl/domofon_edge_stream_wrapper.sv
  rtl/domofon_edge_accel_mm.sv
  rtl/domofon_irq_vector_mapper.sv
} {
  domofon_set_assignment_once SYSTEMVERILOG_FILE [file join $hdl_dir $rtl_file]
}

export_assignments
project_close
