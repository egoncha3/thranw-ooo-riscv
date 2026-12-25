# boom.tcl - timing.tcl's measurement for BOOM (docs/boom-comparison.md): same tool settings, same reports
#
#   vivado -mode batch -source fpga/vivado/boom.tcl -tclargs [name=value ...]
#
#   size=medium|large|mega   2, 3 or 4 instructions per cycle      (default medium)
#   mhz=<n>                  clock to aim for                      (default 80)
#   part=<name>              chip                                  (default: ZU7EV, as for our numbers)
#   effort=fast|high         as in timing.tcl                      (default fast)
#   retiming=1               let synthesis move registers through logic, as BOOM's guide asks for (its FPU and multiplier
#                            are written as logic followed by empty registers); ours is measured without
#   stop=synth               size only: ends after synthesis, for a core that doesn't fit the chip
#   stop=count               no synthesis: opens the synth.dcp of an earlier run with the same size, mhz, retiming, and only counts the registers
#
# Top: BoomTile, the core with its L1 caches, TLBs and FPU, without second-level cache. The Verilog is in
# fpga/vivado/boom/boom_<size>.tar.gz (made by bench/boom/generate.sh and pack_fpga.py, licences inside).
# Results: fpga/vivado/build/boom_<size>_<mhz>MHz_<chip>/, summary.txt first; size_synth.txt is there even
# if placement fails.

if {![info exists argv]} { set argv {} }
set opt [dict create size medium mhz 80 part xczu7ev-ffvc1156-2-e effort fast retiming 0 stop ""]
foreach {k v} [split [join $argv =] =] {
    if {![dict exists $opt $k] || $v eq ""} { error "unknown option or no value: $k=$v" }
    dict set opt $k $v
}
dict with opt {}
if {$size ni {medium large mega}} { error "size=medium, large or mega" }
if {$retiming ni {0 1}} { error "retiming=0 or 1" }
if {$stop ni {"" synth count}} { error "stop=synth, count or nothing" }

set root [file normalize [file join [file dirname [info script]] .. ..]]
set out  [file join $root fpga vivado build boom_${size}_${mhz}MHz[expr {$retiming ? "_retimed" : ""}]_[lindex [split $part -] 0]]
file mkdir $out
source [file join $root fpga vivado common.tcl]

# What did retiming do? registers.txt: for the core and for the units that BOOM's guide wants retimed, the registers, how many of them
# synthesis moved (as far as we know it names those *_fret*, forward, and *_bret*, backward; the totals of a run with and
# one without retiming show it without the names), and the worst slack from or to them. Slack above 0 left retiming nothing to repair.
proc count_registers {out} {
    set text "after synthesis: unit, registers, moved forward, moved backward, DSP blocks, worst slack (ns)"
    foreach unit {core dfma sfma imul} {
        set in   [expr {$unit eq "core" ? "" : "&& NAME =~ */$unit/*"}]
        set regs [get_cells -quiet -hierarchical -filter "REF_NAME =~ FD* $in"]
        if {![llength $regs]} { error "no registers in $unit: has its name changed?" }
        set slack {}
        foreach end {-to -from} {
            set p [get_timing_paths -quiet -max_paths 1 -setup $end $regs]
            if {[llength $p]} { lappend slack [get_property SLACK $p] }
        }
        append text "\nREGISTERS $unit: [llength $regs]"
        foreach way {fret bret} { append text ", [llength [get_cells -quiet -hierarchical -filter "REF_NAME =~ FD* && NAME =~ *_$way* $in"]]" }
        append text ", [llength [get_cells -quiet -hierarchical -filter "REF_NAME =~ DSP48E2* $in"]]"
        append text ", [expr {[llength $slack] ? [lindex [lsort -real $slack] 0] : "none"}]"
    }
    set f [open [file join $out registers.txt] w]; puts $f $text; close $f
    puts "\n$text\n"
}
if {$stop eq "count"} {
    open_checkpoint [file join $out synth.dcp]
    count_registers $out
    return
}

set src [file join $root fpga vivado build boom_src]
file delete -force [file join $src boom_$size]
file mkdir $src
set here [pwd]; cd $src                          ;# (tar on Windows takes "C:" for a host name: relative paths)
exec tar -xzf ../../boom/boom_$size.tar.gz
cd $here
set files [lsort [glob [file join $src boom_$size *.sv]]]

set period [format %.3f [expr {1000.0 / $mhz}]]
puts "== BOOM $size, [llength $files] files, $part, aiming for $mhz MHz ($period ns), effort $effort"
read_verilog -sv $files
set xdc [file join $out clock.xdc]
set f [open $xdc w]; puts $f "create_clock -name clk -period $period \[get_ports clock\]"; close $f
read_xdc -mode out_of_context $xdc

set high [expr {$effort eq "high"}]
set extra [expr {$retiming ? "-retiming" : ""}]
synth_design -top BoomTile -part $part -mode out_of_context -flatten_hierarchy rebuilt \
    -directive [expr {$high ? "PerformanceOptimized" : "Default"}] {*}$extra
write_checkpoint -force [file join $out synth.dcp]
report_utilization -file [file join $out size_synth.txt]
report_utilization -hierarchical -hierarchical_depth 6 -file [file join $out size_synth_by_module.txt]
report_timing_summary -file [file join $out timing_synth.txt]
report_ram_utilization -file [file join $out memories_synth.txt]
count_registers $out
if {$stop ne "synth"} {
    opt_design
    place_design    -directive [expr {$high ? "ExtraNetDelay_high" : "Default"}]
    phys_opt_design -directive [expr {$high ? "AggressiveExplore" : "Default"}]
    route_design    -directive [expr {$high ? "AggressiveExplore" : "Default"}]
    if {$high} { phys_opt_design -directive AggressiveExplore }
    write_checkpoint -force [file join $out routed.dcp]
    write_reports $out $period "BOOM $size $part effort=$effort retiming=$retiming" $mhz
}
