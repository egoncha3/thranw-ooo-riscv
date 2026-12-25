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
if {$stop ni {"" synth}} { error "stop=synth or nothing" }

set root [file normalize [file join [file dirname [info script]] .. ..]]
set out  [file join $root fpga vivado build boom_${size}_${mhz}MHz[expr {$retiming ? "_retimed" : ""}]_[lindex [split $part -] 0]]
file mkdir $out
source [file join $root fpga vivado common.tcl]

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
if {$stop ne "synth"} {
    opt_design
    place_design    -directive [expr {$high ? "ExtraNetDelay_high" : "Default"}]
    phys_opt_design -directive [expr {$high ? "AggressiveExplore" : "Default"}]
    route_design    -directive [expr {$high ? "AggressiveExplore" : "Default"}]
    if {$high} { phys_opt_design -directive AggressiveExplore }
    write_checkpoint -force [file join $out routed.dcp]
    write_reports $out $period "BOOM $size $part effort=$effort retiming=$retiming" $mhz
}
