package require -exact qsys 26.1

# Move domofon_dma.accel_csr from 0x20100 to 0x20400 inside GHRD's qsys_top.
#
# Once the csr interface reports its real 256-byte span (see
# create_dma_subsystem.tcl), Platform Designer rejects the old base:
#   "domofon_dma.accel_csr cannot be at 0x20100 (0x20000 or 0x20400 are
#    acceptable)"
# 0x20000 is taken by dma_read_csr, so 0x20400 it is. Keep this in sync with
# baseAccelCSR in domofon/prototyp/internal/fpgaaccel/regs.go and the map in
# hdl/docs/bringup.md.

if {[info exists ::domofon_ghrd_dir]} {
  set ghrd_dir $::domofon_ghrd_dir
} else {
  set ghrd_dir /home/togr/domofon/GHRD
}

load_system [file join $ghrd_dir qsys_top.qsys]

set_connection_parameter_value subsys_hps.lwhps2fpga/domofon_dma.accel_csr \
  baseAddress 0x00020400

sync_sysinfo_parameters
save_system [file join $ghrd_dir qsys_top.qsys]

puts "domofon: accel_csr moved to 0x20400"
