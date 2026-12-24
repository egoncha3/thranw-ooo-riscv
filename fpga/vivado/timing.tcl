# timing.tcl - the real clock speed and size on the target chip, from Vivado. No board needed.
#
#   vivado -mode batch -source fpga/vivado/timing.tcl -tclargs [name=value ...]
#
# or in Vivado's Tcl console: set argv {core=ooo mhz=60}; source .../fpga/vivado/timing.tcl
#
#   core=inorder|ooo   which core                                  (default ooo)
#   fpu=0|1            with F and D                                (default 1)
#   l2=<KiB>           second-level cache                          (default 0: none)
#   mhz=<n>            clock to aim for                            (default 125)
#   part=<name>        chip (default: the RFSoC 4x2's ZU48DR; without a licence for it the
#                      ZU7EV, which has the same kind of logic at the same speed grade and
#                      is free)
#   effort=fast|high   high: more optimisation, 2 to 3 times as long (default fast)
#
# Synthesises, places and routes rv64_fpga_top (core, caches, 64 KiB of block RAM, CLINT), without
# pins ("out of context"). Results go to fpga/vivado/build/<core>_...: summary.txt has the clock and
# the size, groups.txt which registers the slowest 5000 paths join, paths.txt 40 of them in full. Aim a little higher than what you expect: Vivado stops
# optimising once the target is met, and an absurd target makes the result worse.
#
# Run with Vivado 2025.1 on Windows (ZU7EV): results in fpga/README.md.

if {![info exists argv]} { set argv {} }
set opt [dict create core ooo fpu 1 l2 0 mhz 125 part "" effort fast]
# On Windows vivado.bat splits its arguments at "=": core=ooo arrives as two words
foreach {k v} [split [join $argv =] =] {
    if {![dict exists $opt $k] || ($v eq "" && $k ne "part")} { error "unknown option or no value: $k=$v" }
    dict set opt $k $v
}
dict with opt {}
if {$core ni {inorder ooo}} { error "core=inorder or core=ooo" }

if {$part eq ""} {
    foreach p {xczu48dr-ffvg1517-2-e xczu7ev-ffvc1156-2-e} {
        if {[llength [get_parts -quiet $p]]} { set part $p; break }
    }
    if {$part eq ""} { error "neither a ZU48DR nor a ZU7EV installed: give part=..." }
}

set root [file normalize [file join [file dirname [info script]] .. ..]]
set out  [file join $root fpga vivado build ${core}_fpu${fpu}[expr {$l2 ? "_l2_$l2" : ""}]_${mhz}MHz_[lindex [split $part -] 0]]
file mkdir $out

# The files of fpga/synth.py, packages first
set f [open [file join $root fpga synth.py]]; set py [read $f]; close $f
set names {}
foreach list {SHARED IN_ORDER OUT_OF_ORDER} {
    if {![regexp "\n$list = \\\[(\[^\\\]\]*)\\\]" $py -> body]} { error "no list $list in fpga/synth.py" }
    foreach {- n} [regexp -all -inline {"([a-z0-9_]+)"} $body] { lappend names $n }
}
set files {}
foreach packages {1 0} {
    foreach n $names {
        if {[string match *_pkg $n] == $packages} { lappend files [file join $root rtl $n.sv] }
    }
}
lappend files [file join $root fpga rv64_axi_bram.sv] [file join $root fpga rv64_fpga_top.sv]

set period [format %.3f [expr {1000.0 / $mhz}]]
puts "== $core, fpu=$fpu, $part, aiming for $mhz MHz ($period ns), effort $effort"
read_verilog -sv $files
set xdc [file join $out clock.xdc]
set f [open $xdc w]; puts $f "create_clock -name clk -period $period \[get_ports clk\]"; close $f
read_xdc -mode out_of_context $xdc

set high [expr {$effort eq "high"}]
synth_design -top rv64_fpga_top -part $part -mode out_of_context -flatten_hierarchy rebuilt \
    -generic OOO=1'b[expr {$core eq "ooo"}] -generic FPU=1'b$fpu -generic L2_KB=$l2 \
    -directive [expr {$high ? "PerformanceOptimized" : "Default"}]
write_checkpoint -force [file join $out synth.dcp]
opt_design
place_design    -directive [expr {$high ? "ExtraNetDelay_high" : "Default"}]
phys_opt_design -directive [expr {$high ? "AggressiveExplore" : "Default"}]
route_design    -directive [expr {$high ? "AggressiveExplore" : "Default"}]
if {$high} { phys_opt_design -directive AggressiveExplore }
write_checkpoint -force [file join $out routed.dcp]

report_timing_summary -file [file join $out timing.txt]
report_timing -max_paths 40 -nworst 1 -unique_pins -sort_by slack -path_type full -file [file join $out paths.txt]
report_utilization -hierarchical -hierarchical_depth 6 -file [file join $out size_by_module.txt]
report_utilization -file [file join $out size.txt]
report_design_analysis -logic_level_distribution -file [file join $out logic_levels.txt]

# The 40 slowest are usually one path, bit by bit: put those between the same registers together
set groups [dict create]
foreach p [get_timing_paths -max_paths 5000 -nworst 1 -setup] {
    set key ""
    foreach end {STARTPOINT_PIN ENDPOINT_PIN} {
        append key [regsub -all {[0-9]+} [regsub -all {\[[0-9]+\]} [get_property $end $p] ""] "#"] "  "
    }
    if {[dict exists $groups $key]} {
        dict set groups $key [lreplace [dict get $groups $key] 0 0 [expr {[lindex [dict get $groups $key] 0] + 1}]]
    } else {
        dict set groups $key [list 1 [get_property SLACK $p] [get_property LOGIC_LEVELS $p] [get_property DATAPATH_DELAY $p]]
    }
}
set f [open [file join $out groups.txt] w]
puts $f "paths  worst slack  levels  delay (ns)  from  to"
dict for {key g} $groups { puts $f [format "%5d  %8.3f  %4d  %7.3f  %s" {*}$g $key] }
close $f

set worst [get_timing_paths -max_paths 1 -setup]
set slack [get_property SLACK $worst]
set fmax  [format %.1f [expr {1000.0 / ($period - $slack)}]]
set text  "$core fpu=$fpu $part effort=$effort: $fmax MHz (target $mhz, slack $slack ns)
slowest path: [get_property LOGIC_LEVELS $worst] levels of logic, [get_property STARTPOINT_PIN $worst] -> [get_property ENDPOINT_PIN $worst]"
set f [open [file join $out size.txt]]; set size [read $f]; close $f
foreach what {"CLB LUTs" "CLB Registers" "Block RAM Tile" "DSPs"} {
    if {[regexp -line "^\\| $what\\*? *\\| *(\[0-9.\]+)" $size -> n]} { append text "\n$what: $n" }
}
set f [open [file join $out summary.txt] w]; puts $f $text; close $f
puts "\n$text\n(all reports: $out)"
