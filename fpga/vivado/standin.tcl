# standin.tcl - stand-ins for the Vivado commands of timing.tcl and fpga/rfsoc4x2/build.tcl, to run them without Vivado:
#
#   tclsh fpga/vivado/standin.tcl <script> [name=value ...]        (tests/unit/test_vivado_scripts.py does)
#
# Finds typing errors, wrong names of our own ports and files, forgotten connections, clashing addresses. It knows only the
# pins listed here (AMD's: from the documentation and PYNQ's base.tcl), so it can't tell whether AMD's blocks accept their settings.

set script [lindex $argv 0]; set argv [lrange $argv 1 end]
set windows [expr {[lindex $argv 0] eq "windows"}]                 ;# splits at "=" and ",", as vivado.bat does
if {$windows} { set argv [split [join [lrange $argv 1 end] =] "=,"] }
set part_missing [expr {[info exists env(NO_ZU48DR)]}]
set F [dict create]; set nets [dict create]; set cells [dict create]; set runs [dict create]
set segs {}; set validated 0; set routed 0
proc fail {text} { puts stderr "STAND-IN: $text"; exit 3 }
proc flag {args_ name} { set i [lsearch -exact $args_ $name]; if {$i < 0} { return "" }; lindex $args_ $i+1 }
proc must_exist {files} { foreach f $files { if {![file exists $f]} { fail "no file $f" } } }

# name -> {direction kind}: i/o wires, S/M buses. "!": must be connected
array set PINS {
    zynq_ultra_ps_e {M_AXI_HPM0_LPD !M M_AXI_HPM0_FPD !M maxihpm0_lpd_aclk !i maxihpm0_fpd_aclk !i pl_ps_irq0 !i pl_clk0 o pl_resetn0 o}
    clk_wiz         {clk_in1 !i clk_out1 !o locked !o}
    proc_sys_reset  {slowest_sync_clk !i ext_reset_in !i aux_reset_in i mb_debug_sys_rst i dcm_locked i mb_reset o bus_struct_reset o
                     peripheral_reset o interconnect_aresetn o peripheral_aresetn !o}
    ddr4            {C0_DDR4 !M C0_DDR4_S_AXI !S c0_sys_clk_i !i sys_rst !i c0_ddr4_aresetn !i c0_ddr4_ui_clk !o c0_ddr4_ui_clk_sync_rst !o
                     c0_init_calib_complete !o dbg_clk o dbg_bus o}
}
proc pins_of {ip config} {
    global PINS
    switch $ip {
        smartconnect { return [concat {S00_AXI !S M00_AXI !M aclk !i aresetn !i} [expr {[dict getdef $config CONFIG.NUM_CLKS 1] == 2 ? "aclk1 !i" : ""}]] }
        util_ds_buf  { return [expr {[dict getdef $config CONFIG.C_BUF_TYPE IBUFDS] eq "BUFG" ? {BUFG_I !i BUFG_O !o} : {CLK_IN_D !S IBUF_OUT !o}}] }
        rv64_board   { return [our_pins] }
    }
    return $PINS($ip)
}
proc our_pins {} {                                                  ;# from the real file
    global ours
    set f [open $ours]; set t [read $f]; close $f; set pins {}
    foreach {- dir name} [regexp -all -inline -line {^  (input|output) +wire +(?:\[[0-9:]+\] +)?(\w+)} $t] {
        if {[regexp {^(S_AXI_CTL|S_AXI_MEM|M_AXI)_} $name -> b]} { dict set pins $b [expr {[string index $b 0] eq "M" ? "!M" : "!S"}]
        } else { dict set pins $name [expr {$dir eq "input" ? "!i" : "!o"}] }
    }
    return $pins
}
proc pin {p} {
    global cells
    lassign [split $p /] c n
    if {![dict exists $cells $c]} { fail "no block $c (pin $p)" }
    set all [pins_of [dict get $cells $c ip] [dict get $cells $c config]]
    if {![dict exists $all $n]} { fail "[dict get $cells $c ip] has no pin $n" }
    return [string trimleft [dict get $all $n] !]
}

# ---------------------------------------------------------------- files, project
proc get_parts {args} { global part_missing; set p [lindex $args end]
    if {$part_missing && [string match xczu48dr* $p]} { return {} }
    if {$p ni {xczu48dr-ffvg1517-2-e xczu7ev-ffvc1156-2-e}} { return {} }; return $p }
proc read_verilog {args} { must_exist [lindex $args end]; set ::files [lindex $args end] }
proc read_xdc {args} { must_exist [lindex $args end] }
proc create_project {args} { set ::project [lindex $args 2]; if {[lindex $args 1] ne "rv64"} { fail "create_project $args" }; file mkdir $::project }
proc add_files {args} { must_exist [lindex $args end]
    foreach f [lindex $args end] { if {[string match */rv64_board.v $f]} { set ::ours $f }; if {[string match *.xdc $f]} { set ::xdc $f }; lappend ::files $f } }
proc update_compile_order {args} {}
proc current_design {} { return design_1 }
proc current_fileset {} { return sources_1 }
proc get_files {p} { return $p }
proc get_property {p o} {
    switch -glob $p {
        CONFIG.FREQ_HZ { return 100000000 }  PROGRESS { return [expr {[dict get $::runs $o] ? "100%" : "0%"}] }  STATUS { return "failed" }
        SLACK { return [expr {[info exists ::placed] && $::placed ne "Default" ? 0.1 - [string length $::placed] / 20.0 : 0.250}] } LOGIC_LEVELS { return 12 } DATAPATH_DELAY { return 9.5 }
        PART { return xczu7ev-ffvc1156-2-e } LUT_ELEMENTS { return 1001 } BLOCK_RAMS { return 1002 } ULTRA_RAMS { return 1003 } DSP { return 1004 }
        STARTPOINT_PIN { return u_core/a_reg\[3\]/C } ENDPOINT_PIN { return u_core/b_reg\[4\]/D }
    }
    fail "get_property $p $o"
}
proc set_property {args} {
    if {[lindex $args 0] eq "-dict"} { set d [lindex $args 1] } else { set d [lrange $args 0 1] }
    if {[llength $d] % 2} { fail "odd list of properties: $d" }
    set o [lindex $args end]
    if {[dict exists $::cells $o]} { dict set ::cells $o config [dict merge [dict get $::cells $o config] $d]
        if {[dict get $::cells $o ip] eq "rv64_board"} {
            set f [open $::ours]; set t [read $f]; close $f
            foreach k [dict keys $d] { if {![regexp "parameter [string range $k 7 end] " $t]} { fail "rv64_board has no parameter $k" } } } }
}
# ---------------------------------------------------------------- block design
proc create_bd_design {n} {}
proc get_ipdefs {args} {
    set ip [lindex [split [lindex $args end] :] 2]
    if {![info exists ::PINS($ip)] && $ip ni {smartconnect util_ds_buf}} { return {} }
    return [list xilinx.com:ip:$ip:9.0 xilinx.com:ip:$ip:10.1]
}
proc create_bd_cell {args} {
    set name [lindex $args end]
    if {[dict exists $::cells $name]} { fail "two blocks named $name" }
    set ip [expr {[flag $args -type] eq "module" ? [flag $args -reference] : [lindex [split [flag $args -vlnv] :] 2]}]
    dict set ::cells $name [dict create ip $ip config {}]
    return $name
}
proc get_bd_cells {n} { if {![dict exists $::cells $n]} { fail "no block $n" }; return $n }
proc create_bd_port {args} { dict set ::F port_[lindex $args end] [flag $args -dir]; return port/[lindex $args end] }
proc create_bd_intf_port {args} { dict set ::F port_[lindex $args end] [flag $args -mode]; return port/[lindex $args end] }
proc get_bd_ports {n} { if {![dict exists $::F port_$n]} { fail "no port $n" }; return port/$n }
proc get_bd_pins {n} { if {[pin $n] ni {i o}} { fail "$n is a bus" }; return $n }
proc get_bd_intf_pins {n} { if {[pin $n] ni {M S}} { fail "$n is not a bus" }; return $n }
proc connect_bd_net {a b} {
    if {[pin $a] ne "o"} { fail "$a doesn't drive anything" }
    if {![string match port/* $b]} { if {[pin $b] ne "i"} { fail "$b is an output" }; if {[dict exists $::nets $b]} { fail "$b has two drivers" } }
    dict set ::nets $b $a; dict set ::nets $a $b
}
proc connect_bd_intf_net {a b} {
    foreach {x y} [list $a $b $b $a] { if {[dict exists $::nets $x]} { fail "$x is connected twice" }; dict set ::nets $x $y }
    if {![string match port/* $a] && ![string match port/* $b] && "[pin $a][pin $b]" ne "MS"} { fail "$a -> $b: not a master and a slave" }
}
proc get_bd_addr_spaces {{n ""}} { return [expr {$n in {ps/Data cpu/M_AXI} ? $n : ""}] }
proc get_bd_addr_segs {{n ""}} { return [expr {$n in {cpu/S_AXI_CTL/* cpu/S_AXI_MEM/* ddr4/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK} ? $n : ""}] }
proc assign_bd_address {args} {
    set o [expr {[flag $args -offset]}]; set r [string map {K *1024 G *1024*1024*1024} [flag $args -range]]; set r [expr $r]; set m [flag $args -target_address_space]
    if {$o % $r} { fail "address $o isn't a multiple of $r" }
    foreach s $::segs { lassign $s sm so sr; if {$sm eq $m && $o < $so + $sr && $so < $o + $r} { fail "addresses overlap" } }
    lappend ::segs [list $m $o $r]
}
proc validate_bd_design {} {
    dict for {c d} $::cells { dict for {p k} [pins_of [dict get $d ip] [dict get $d config]] {
        if {[string match !* $k] && ![dict exists $::nets $c/$p]} { fail "$c/$p isn't connected" } } }
    # The two sides of every AXI bus and its clock and reset belong together
    set want {ps/maxihpm0_lpd_aclk clk/clk_out1 cpu/clk clk/clk_out1 sc_ddr/aclk clk/clk_out1 sc_ddr/aclk1 ddr4/c0_ddr4_ui_clk ddr4/c0_ddr4_aresetn rst_ddr4/peripheral_aresetn}
    foreach {p d} $want { if {[dict get $::nets $p] ne $d} { fail "$p comes from [dict get $::nets $p]" } }
    if {[llength $::segs] != 3} { fail "[llength $::segs] address ranges" }
    set ::validated 1
}
proc save_bd_design {} {}
proc generate_target {args} { if {!$::validated} { fail "not validated" } }
proc make_wrapper {args} { set f [file join $::project rv64sys_wrapper.v]; close [open $f w]; return $f }
# ---------------------------------------------------------------- runs, reports
proc launch_runs {n args} {
    dict set ::runs $n [expr {![info exists ::env(FAIL_RUN)] || $::env(FAIL_RUN) ne $n}]
    if {$n eq "impl_1"} {
        if {![dict exists $::runs synth_1] || [flag $args -to_step] ne "write_bitstream"} { fail "launch_runs $n $args" }
        foreach f {rv64.runs/impl_1/rv64sys_wrapper.bit rv64.gen/sources_1/bd/rv64sys/hw_handoff/rv64sys.hwh} {
            file mkdir [file dirname [file join $::project $f]]; close [open [file join $::project $f] w] }
    }
}
proc wait_on_run {n} {}
proc get_runs {n} { return $n }
proc open_run {n} { set ::routed 1 }
proc synth_design {args} {
    set top [flag $args -top]; set g [flag $args -generic]
    set f [lsearch -inline $::files */$top.sv]; if {$f eq ""} { fail "no file for the module $top" }
    set h [open $f]; set t [read $h]; close $h
    foreach x $g { if {![regexp "parameter +(int +|bit +)?[lindex [split $x =] 0] " $t]} { fail "$top has no parameter $x" } }
    puts "synth_design"; set ::design 1
}
set design 0                                                        ;# 0: none open, 1: synthesised, 2: placed
proc need {n} { if {$::design < $n} { fail "no [lindex {{} synthesised placed} $n] design open" } }
proc place_design {args} { need 1
    if {$::design == 2} { fail "placed already" }
    if {[info exists ::env(FAIL_PLACE)] && $::env(FAIL_PLACE) eq [flag $args -directive]} { error "ERROR: placement failed" }
    set ::design 2; set ::placed [flag $args -directive]; puts "place_design [flag $args -directive]" }
proc opt_design {args} { need 1; puts "opt_design" }
proc phys_opt_design {args} { need 2 }
proc write_checkpoint {args} { need 1; close [open [lindex $args end] w] }
proc open_checkpoint {file} { must_exist [list $file]; if {$::design} { fail "a design is open" }; set ::design 1; set ::routed 0 }
proc close_design {args} { need 1; set ::design 0; set ::routed 0 }
proc close_project {args} {}
proc route_design {args} { need 2; set ::routed 1 }
proc get_clocks {args} { return clk_out1_rv64sys_clk_0 }
proc get_timing_paths {args} { if {!$::routed} { fail "no routed design" }; return [expr {[flag $args -max_paths] > 1 ? {p1 p2 p3} : "p1"}] }
foreach c {report_timing_summary report_timing report_utilization report_design_analysis report_drc report_clock_interaction report_cdc} {
    proc $c {args} { if {!$::routed} { fail "no routed design" }
        set f [open [flag $args -file] w]; puts $f "| CLB LUTs                   | 71234 |     0 |\n| Block RAM Tile | 88.5 |"; close $f }
}
if {[info commands "::tcl::dict::getdef"] eq ""} {                  ;# Tcl 8.6
    proc ::tcl::dict::getdef {d k v} { expr {[dict exists $d $k] ? [dict get $d $k] : $v} }
    namespace ensemble configure dict -map [dict merge [namespace ensemble configure dict -map] {getdef ::tcl::dict::getdef}]
}
# info script must name the script itself, for its relative paths
source $script
