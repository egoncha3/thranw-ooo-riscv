# build.tcl - bitstream for the RealDigital RFSoC 4x2: the processor, the ARM's ports, the DDR4 controller
#
#   vivado -mode batch -source fpga/rfsoc4x2/build.tcl [-tclargs name=value ...]
#
# or in Vivado's Tcl console: set argv {core=ooo mhz=100}; source .../fpga/rfsoc4x2/build.tcl
#
#   core=ooo|inorder   which core                                                (default ooo)
#   fpu=1|0            with F and D                                              (default 1)
#   l2=<KiB>           second-level cache; this design needs one                 (default 512)
#   uram=0|1           its data in UltraRAM, for l2=1024 or 2048                 (default 0)
#   rob=32|64          instructions in flight, out of order                      (default 32)
#   mhz=<n>            core clock                                                (default 100)
#   effort=fast|high   high: more optimisation, 2 to 3 times as long             (default fast)
#   jobs=<n>           CPUs                                                      (default 4)
#   stop=bd|synth|bit  how far: only the block design (minutes: is everything there, does it fit together?),
#                      synthesis, everything                                     (default bit)
#   out=<folder>       default: fpga/rfsoc4x2/build/<core>_<mhz>. Windows allows paths of 260 characters and Vivado
#                      uses up most of that: keep the repository near the root of the drive (C:/rv64)
#
# Result: rv64.bit and rv64.hwh (the board needs both), summary.txt and the reports of fpga/vivado/timing.tcl.
# Needs Vivado 2025.1 with the ZU48DR and a licence for it. **Not yet run with Vivado**: only the flow is tested, with
# stand-ins for Vivado's commands (fpga/vivado/standin.tcl).
#
# Where the settings come from: the DDR4 controller, its clocking and the input buffers are those of the design on the board's SD
# card, boards/RFSoC4x2/base/base.tcl in github.com/Xilinx/RFSoC-PYNQ (BSD-3-Clause). The pins: rfsoc4x2.xdc.
# The PS: only its ports to the logic are set here. Everything else (its DDR4, MIO, clocks) is done when the board
# boots from the SD card, before this bitstream is loaded, so those settings have no effect.

if {![info exists argv]} { set argv {} }
set opt [dict create core ooo fpu 1 l2 512 uram 0 rob 32 mhz 100 effort fast jobs 4 stop bit out ""]
# On Windows vivado.bat splits its arguments at "=": core=ooo arrives as two words
foreach {k v} [split [join $argv =] =] {
    if {![dict exists $opt $k] || ($v eq "" && $k ne "out")} { error "unknown option or no value: $k=$v" }
    dict set opt $k $v
}
dict with opt {}
if {$core ni {inorder ooo}}   { error "core=inorder or core=ooo" }
if {$stop ni {bd synth bit}}  { error "stop=bd, synth or bit" }
if {$l2 < 4}                  { error "this design needs the L2: l2=512" }

set part xczu48dr-ffvg1517-2-e
if {![llength [get_parts -quiet $part]]} { error "the chip $part isn't installed: Vivado's installer, Add Design Tools or Devices, Zynq UltraScale+ RFSoCs" }

set here [file normalize [file dirname [info script]]]
set root [file normalize [file join $here .. ..]]
source [file join $root fpga vivado common.tcl]
if {$out eq ""} { set out [file join $here build ${core}_$mhz] }
set out [file normalize $out]
file mkdir $out
if {[string length $out] > 90 && $::tcl_platform(platform) eq "windows"} { puts "WARNING: $out is long, Vivado may fail with paths over 260 characters. See out=" }
puts "== $core, fpu=$fpu, l2=$l2 KiB, uram=$uram, rob=$rob, $mhz MHz, effort $effort, into $out"

# --------------------------------------------------------------------------- project
create_project -force rv64 [file join $out p] -part $part
set files [rtl_files $root 1]
add_files -norecurse [concat $files [list [file join $here rv64_board.v]]]
set_property file_type SystemVerilog [get_files *.sv]
add_files -fileset constrs_1 -norecurse [file join $here rfsoc4x2.xdc]
update_compile_order -fileset sources_1

# --------------------------------------------------------------------------- block design
create_bd_design rv64sys

proc cell {name ip args} {                         ;# the newest version of the IP that this Vivado has
    set found [lsort -dictionary [get_ipdefs -all xilinx.com:ip:$ip:*]]
    if {![llength $found]} { error "Vivado has no IP named $ip" }
    set c [create_bd_cell -type ip -vlnv [lindex $found end] $name]
    if {[llength $args]} { set_property -dict $args $c }
}
proc net {from args} {                             ;# one output to any number of inputs
    set p [get_bd_pins $from]
    foreach to $args { connect_bd_net $p [get_bd_pins $to] }
}
proc bus {from to} { connect_bd_intf_net [get_bd_intf_pins $from] [get_bd_intf_pins $to] }

# The ARM: HPM0_LPD (registers), HPM0_FPD (memory window), one interrupt
cell ps zynq_ultra_ps_e \
    CONFIG.PSU__USE__M_AXI_GP0 1  CONFIG.PSU__MAXIGP0__DATA_WIDTH 128 \
    CONFIG.PSU__USE__M_AXI_GP1 0 \
    CONFIG.PSU__USE__M_AXI_GP2 1  CONFIG.PSU__MAXIGP2__DATA_WIDTH 32 \
    CONFIG.PSU__USE__IRQ0 1

# 200 MHz -> input buffer -> global buffer -> DDR4 controller and clock wizard
set clk200 [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sys_clk_ddr4]
set_property CONFIG.FREQ_HZ 200000000 $clk200
cell ibuf util_ds_buf CONFIG.C_BUF_TYPE IBUFDS
cell bufg util_ds_buf CONFIG.C_BUF_TYPE BUFG
connect_bd_intf_net $clk200 [get_bd_intf_pins ibuf/CLK_IN_D]
net ibuf/IBUF_OUT bufg/BUFG_I
cell clk clk_wiz \
    CONFIG.PRIM_SOURCE No_buffer  CONFIG.PRIM_IN_FREQ 200.000 \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $mhz  CONFIG.USE_RESET false  CONFIG.USE_LOCKED true
cell rst proc_sys_reset CONFIG.C_EXT_RESET_HIGH 0
net clk/clk_out1 rst/slowest_sync_clk
net clk/locked rst/dcm_locked rst/ext_reset_in

# DDR4: BANK_GROUP_WIDTH to System_Clock as in PYNQ's base.tcl
cell ddr4 ddr4 \
    CONFIG.C0.BANK_GROUP_WIDTH 1        CONFIG.C0.DDR4_AxiAddressWidth 33 \
    CONFIG.C0.DDR4_AxiDataWidth 512     CONFIG.C0.DDR4_CasLatency 17 \
    CONFIG.C0.DDR4_CasWriteLatency 12   CONFIG.C0.DDR4_DataWidth 64 \
    CONFIG.C0.DDR4_InputClockPeriod 4998 CONFIG.C0.DDR4_MemoryPart MT40A1G16RC-062E \
    CONFIG.C0.DDR4_MemoryType Components CONFIG.C0.DDR4_TimePeriod 833 \
    CONFIG.System_Clock No_Buffer
connect_bd_intf_net [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddr4_rtl:1.0 ddr4_pl] [get_bd_intf_pins ddr4/C0_DDR4]
net bufg/BUFG_O ddr4/c0_sys_clk_i clk/clk_in1
net rst/peripheral_reset ddr4/sys_rst
cell rst_ddr4 proc_sys_reset
net ddr4/c0_ddr4_ui_clk rst_ddr4/slowest_sync_clk
net ddr4/c0_ddr4_ui_clk_sync_rst rst_ddr4/ext_reset_in
net rst_ddr4/peripheral_aresetn ddr4/c0_ddr4_aresetn

# The processor, as a module reference. CLK_HZ: what the clock wizard really makes
set hz [get_property CONFIG.FREQ_HZ [get_bd_pins clk/clk_out1]]
if {![string is integer -strict $hz]} { set hz [expr {round($mhz * 1000000)}] }
puts "== core clock: $hz Hz"
create_bd_cell -type module -reference rv64_board cpu
set_property -dict [list CONFIG.OOO [expr {$core eq "ooo"}] CONFIG.FPU $fpu CONFIG.L2_KB $l2 CONFIG.L2_URAM $uram CONFIG.ROB $rob CONFIG.CLK_HZ $hz] [get_bd_cells cpu]
net ddr4/c0_init_calib_complete cpu/mem_ok
net cpu/irq_host ps/pl_ps_irq0
create_bd_port -dir O -from 3 -to 0 led
connect_bd_net [get_bd_pins cpu/led] [get_bd_ports led]

# ARM -> registers, ARM -> memory window, processor -> DDR4 (two clocks)
cell sc_ctl smartconnect CONFIG.NUM_SI 1 CONFIG.NUM_MI 1
cell sc_mem smartconnect CONFIG.NUM_SI 1 CONFIG.NUM_MI 1
cell sc_ddr smartconnect CONFIG.NUM_SI 1 CONFIG.NUM_MI 1 CONFIG.NUM_CLKS 2
bus ps/M_AXI_HPM0_LPD sc_ctl/S00_AXI
bus sc_ctl/M00_AXI    cpu/S_AXI_CTL
bus ps/M_AXI_HPM0_FPD sc_mem/S00_AXI
bus sc_mem/M00_AXI    cpu/S_AXI_MEM
bus cpu/M_AXI         sc_ddr/S00_AXI
bus sc_ddr/M00_AXI    ddr4/C0_DDR4_S_AXI
net clk/clk_out1 cpu/clk ps/maxihpm0_lpd_aclk ps/maxihpm0_fpd_aclk sc_ctl/aclk sc_mem/aclk sc_ddr/aclk
net ddr4/c0_ddr4_ui_clk sc_ddr/aclk1
net rst/peripheral_aresetn cpu/rst_n sc_ctl/aresetn sc_mem/aresetn sc_ddr/aresetn

# Addresses (docs/board.md; platform_arm.c has the first two)
proc map {master slave offset range} {
    set space [get_bd_addr_spaces $master]
    set seg   [get_bd_addr_segs $slave]
    if {[llength $space] != 1 || [llength $seg] != 1} {
        error "addresses of $master -> $slave: found '$space' and '$seg' among\n[get_bd_addr_spaces]\n[get_bd_addr_segs]"
    }
    assign_bd_address -offset $offset -range $range -target_address_space $space $seg -force
}
map ps/Data   cpu/S_AXI_CTL/*                                0x0080000000 64K
map ps/Data   cpu/S_AXI_MEM/*                                0x0480000000 2G
map cpu/M_AXI ddr4/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK  0x0000000000 4G

validate_bd_design
save_bd_design
if {$stop eq "bd"} { puts "\nThe block design is complete and valid."; return }

set bd [get_files rv64sys.bd]
generate_target all $bd
add_files -norecurse [make_wrapper -files $bd -top]
set_property top rv64sys_wrapper [current_fileset]
update_compile_order -fileset sources_1

# --------------------------------------------------------------------------- synthesis, implementation
proc run {name args} {
    global jobs out
    launch_runs $name -jobs $jobs {*}$args
    wait_on_run $name
    if {[get_property PROGRESS [get_runs $name]] ne "100%"} {
        error "$name failed: [get_property STATUS [get_runs $name]]. See runme.log in [file join $out p rv64.runs] (first the run of the block that failed)"
    }
}
if {$effort eq "high"} {
    set_property strategy Flow_PerfOptimized_high [get_runs synth_1]
    set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
}
run synth_1
if {$stop eq "synth"} { puts "\nSynthesis is through."; return }
run impl_1 -to_step write_bitstream

# --------------------------------------------------------------------------- results
open_run impl_1
write_reports $out [format %.3f [expr {1e9 / $hz}]] "board $core fpu=$fpu l2=$l2 uram=$uram rob=$rob effort=$effort" $mhz [get_clocks -quiet clk_out1_*]
report_drc         -file [file join $out drc.txt]
report_clock_interaction -file [file join $out clocks.txt]
report_cdc         -file [file join $out cdc.txt]

proc find {dir pattern} {
    set found [glob -nocomplain -directory $dir $pattern]
    foreach d [glob -nocomplain -directory $dir -type d *] { lappend found {*}[find $d $pattern] }
    return $found
}
set bit [lindex [find [file join $out p rv64.runs impl_1] *.bit] 0]
set hwh [lindex [find [file join $out p] rv64sys.hwh] 0]
if {$bit eq "" || $hwh eq ""} { error "no bitstream or .hwh below [file join $out p]" }
file copy -force $bit [file join $out rv64.bit]
file copy -force $hwh [file join $out rv64.hwh]
puts "\nCopy these two to the board: [file join $out rv64.bit], [file join $out rv64.hwh]"
set s [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set h [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
if {$s < 0 || $h < 0} { puts "WARNING: timing is NOT met (setup $s ns, hold $h ns): don't trust this bitstream. Take a lower mhz= or effort=high." }
