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
#   top=soc|board      soc: the core with 64 KiB of block RAM (rv64_fpga_top); board: everything of ours that goes
#                      onto the RFSoC 4x2 (rv64_board_top, docs/board.md), then with l2=512 if none given
#   effort=fast|high   high: more optimisation, 2 to 3 times as long (default fast)
#   place=<directive>  place_design's directive (Default, Explore, ExtraNetDelay_high, AltSpreadLogic_high ...) in place of
#                      effort's. For several runs of one version: how far apart are they? The folder gets its name, too
#
#   copies=0  ex_wr=0  the out-of-order core without register copies, without write registers in EX (rv64_ooo_core: COPIES,
#                      EX_WR; default 1), to see what they cost. Each goes into the folder's name
#
# Synthesises, places and routes rv64_fpga_top (core, caches, 64 KiB of block RAM, CLINT), without
# pins ("out of context"). Results go to fpga/vivado/build/<core>_...: summary.txt has the clock and
# the size, groups.txt which registers the slowest 5000 paths join, paths.txt 40 of them in full. Aim a little higher than what you expect: Vivado stops
# optimising once the target is met, and an absurd target makes the result worse.
#
# Run with Vivado 2025.1 on Windows (ZU7EV): results in fpga/README.md.

if {![info exists argv]} { set argv {} }
set opt [dict create core ooo fpu 1 l2 0 mhz 125 part "" effort fast top soc place "" copies 1 ex_wr 1]
# On Windows vivado.bat splits its arguments at "=": core=ooo arrives as two words
foreach {k v} [split [join $argv =] =] {
    if {![dict exists $opt $k] || ($v eq "" && $k ni {part place})} { error "unknown option or no value: $k=$v" }
    dict set opt $k $v
}
dict with opt {}
if {$core ni {inorder ooo}} { error "core=inorder or core=ooo" }

# (said at once: Vivado itself would notice only after the synthesis)
if {$place ni {"" Default Explore WLDrivenBlockPlacement EarlyBlockPlacement ExtraNetDelay_high ExtraNetDelay_low AltSpreadLogic_high
               AltSpreadLogic_medium AltSpreadLogic_low ExtraPostPlacementOpt ExtraTimingOpt SSI_SpreadLogic_high SSI_SpreadLogic_low
               RuntimeOptimized Quick}} { error "place=$place: not a directive of place_design" }
if {$top ni {soc board}} { error "top=soc or top=board" }
if {$top eq "board" && !$l2} { set l2 512 }

if {$part eq ""} {
    foreach p {xczu48dr-ffvg1517-2-e xczu7ev-ffvc1156-2-e} {
        if {[llength [get_parts -quiet $p]]} { set part $p; break }
    }
    if {$part eq ""} { error "neither a ZU48DR nor a ZU7EV installed: give part=..." }
}

set root [file normalize [file join [file dirname [info script]] .. ..]]
# (only if asked for: older versions of the core don't have these parameters)
set without ""
set more {}
foreach {k p} {copies COPIES ex_wr EX_WR} {
    if {[set $k] ni {0 1}} { error "$k=0 or $k=1" }
    if {![set $k]} { append without _no_$k; lappend more $p=1'b0 }
}
set out  [file join $root fpga vivado build [expr {$top eq "board" ? "board_" : ""}]${core}_fpu${fpu}[expr {$l2 ? "_l2_$l2" : ""}]_${mhz}MHz_[lindex [split $part -] 0]$without[expr {$place ne "" ? "_$place" : ""}]]
file mkdir $out

source [file join $root fpga vivado common.tcl]
set files [rtl_files $root [expr {$top eq "board"}]]
set module rv64_board_top
set generics [list OOO=1'b[expr {$core eq "ooo"}] FPU=1'b$fpu L2_KB=$l2 {*}$more]
if {$top eq "board"} {
    lappend generics CLK_HZ=[expr {round($mhz * 1000000)}]
} else {
    lappend files [file join $root fpga rv64_axi_bram.sv] [file join $root fpga rv64_fpga_top.sv]
    set module rv64_fpga_top
}

set period [format %.3f [expr {1000.0 / $mhz}]]
puts "== $core, fpu=$fpu, $part, aiming for $mhz MHz ($period ns), effort $effort[expr {$place ne "" ? ", place_design -directive $place" : ""}]"
read_verilog -sv $files
set xdc [file join $out clock.xdc]
set f [open $xdc w]; puts $f "create_clock -name clk -period $period \[get_ports clk\]"; close $f
read_xdc -mode out_of_context $xdc

set high [expr {$effort eq "high"}]
synth_design -top $module -part $part -mode out_of_context -flatten_hierarchy rebuilt \
    -generic $generics \
    -directive [expr {$high ? "PerformanceOptimized" : "Default"}]
write_checkpoint -force [file join $out synth.dcp]
opt_design
place_design    -directive [expr {$place ne "" ? $place : $high ? "ExtraNetDelay_high" : "Default"}]
phys_opt_design -directive [expr {$high ? "AggressiveExplore" : "Default"}]
route_design    -directive [expr {$high ? "AggressiveExplore" : "Default"}]
if {$high} { phys_opt_design -directive AggressiveExplore }
write_checkpoint -force [file join $out routed.dcp]

write_reports $out $period "$core fpu=$fpu $part effort=$effort$without[expr {$place ne "" ? " place=$place" : ""}]" $mhz
