# timing.tcl - the real clock speed and size on the target chip, from Vivado. No board needed.
#
#   vivado -mode batch -source fpga/vivado/timing.tcl -tclargs [name=value ...]
#
# or in Vivado's Tcl console: set argv {core=ooo mhz=60}; source .../fpga/vivado/timing.tcl
#
#   core=inorder|ooo   which core                                  (default ooo)
#   fpu=0|1            with F and D                                (default 1)
#   l2=<KiB>           second-level cache                          (default 0: none)
#   uram=0|1           its data in UltraRAM, for l2=1024 or 2048   (default 0)
#   rob=32|64          instructions in flight, out of order (64: and 32 places in the store queue)   (default 32)
#   mhz=<n>            clock to aim for                            (default 125)
#   part=<name>        chip (default: the RFSoC 4x2's ZU48DR; without a licence for it the
#                      ZU7EV, which has the same kind of logic at the same speed grade and
#                      is free)
#   top=soc|board      soc: the core with 64 KiB of block RAM (rv64_fpga_top); board: everything of ours that goes
#                      onto the RFSoC 4x2 (rv64_board_top, docs/board.md), then with l2=512 if none given
#   effort=fast|high   high: more optimisation, 2 to 3 times as long (default fast)
#   place=<directive>  place_design's directive (Default, Explore, ExtraNetDelay_high, AltSpreadLogic_high ...) in place of
#                      effort's. The folder gets its name, too
#   place=<a>,<b>,...  several placements of one synthesis, one after the other. Runs of one and the same version are up to 15% apart,
#                      so compare versions by several runs each, all with the same mhz and the same directives. Each has its
#                      own folder; <...>_places/places.txt has a line for each as soon as it is done, and the lowest, median
#                      and highest clock. One that fails doesn't stop the others
#   copies=0  ex_wr=0  the out-of-order core without register copies, without write registers in EX (rv64_ooo_core: COPIES,
#                      EX_WR; default 1), to see what they cost. Each goes into the folder's name
#                      (only with an RTL that has these two parameters)
#
# Synthesises, places and routes rv64_fpga_top (core, caches, 64 KiB of block RAM, CLINT), without
# pins ("out of context"). Results go to fpga/vivado/build/<core>_...: summary.txt has the clock and
# the size, groups.txt which registers the slowest 5000 paths join, paths.txt 40 of them in full. Aim a little higher than what you expect: Vivado stops
# optimising once the target is met, and an absurd target makes the result worse.
#
# Run with Vivado 2025.1 on Windows (ZU7EV): results in fpga/README.md.

if {![info exists argv]} { set argv {} }
set opt [dict create core ooo fpu 1 l2 0 uram 0 rob 32 mhz 125 part "" effort fast top soc place "" copies 1 ex_wr 1]
# On Windows vivado.bat splits its arguments at "=" and ",": place=Explore,Quick arrives as three words
set k ""
foreach w [split [join $argv =] "=,"] {
    if {$k eq "place" && $w ne "" && ![dict exists $opt $w]} { dict lappend opt place $w; continue }
    if {$k ne "" && $k ne "place"} {                                ;# the value of the key before
        if {$w eq "" && $k ne "part"} { error "unknown option or no value: $k=$w" }
        dict set opt $k $w; set k ""; continue
    }
    if {$k eq "place" && $w eq ""} { continue }
    if {![dict exists $opt $w]} { error "unknown option or no value: $w" }
    set k $w
}
if {$k ni {"" part place}} { error "unknown option or no value: $k=" }
dict with opt {}
if {$core ni {inorder ooo}} { error "core=inorder or core=ooo" }

# (said at once: Vivado itself would notice only after the synthesis)
foreach p $place {
    if {$p ni {Default Explore WLDrivenBlockPlacement EarlyBlockPlacement ExtraNetDelay_high ExtraNetDelay_low AltSpreadLogic_high
               AltSpreadLogic_medium AltSpreadLogic_low ExtraPostPlacementOpt ExtraTimingOpt SSI_SpreadLogic_high SSI_SpreadLogic_low
               RuntimeOptimized Quick}} { error "place=$p: not a directive of place_design" }
}
if {[llength [lsort -unique $place]] != [llength $place]} { error "place=: one directive twice gives the same result twice" }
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
set several [expr {[llength $place] > 1}]
set base [file join $root fpga vivado build [expr {$top eq "board" ? "board_" : ""}]${core}_fpu${fpu}[expr {$l2 ? "_l2_$l2" : ""}][expr {$uram ? "_uram" : ""}][expr {$rob != 32 ? "_rob$rob" : ""}]_${mhz}MHz_[lindex [split $part -] 0]$without]
set out  $base[expr {$several ? "_places" : $place ne "" ? "_$place" : ""}]
file mkdir $out

source [file join $root fpga vivado common.tcl]
set files [rtl_files $root [expr {$top eq "board"}]]
set module rv64_board_top
set generics [list OOO=1'b[expr {$core eq "ooo"}] FPU=1'b$fpu L2_KB=$l2 L2_URAM=1'b$uram ROB=$rob {*}$more]
if {$top eq "board"} {
    lappend generics CLK_HZ=[expr {round($mhz * 1000000)}]
} else {
    lappend files [file join $root fpga rv64_axi_bram.sv] [file join $root fpga rv64_fpga_top.sv]
    set module rv64_fpga_top
}

set period [format %.3f [expr {1000.0 / $mhz}]]
puts "== $core, fpu=$fpu, $part, aiming for $mhz MHz ($period ns), effort $effort[expr {$place ne "" ? ", place_design -directive [join $place {, }]" : ""}]"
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

# Places and routes the open design
proc implement {out directive title} {
    global high period mhz
    place_design    -directive $directive
    phys_opt_design -directive [expr {$high ? "AggressiveExplore" : "Default"}]
    route_design    -directive [expr {$high ? "AggressiveExplore" : "Default"}]
    if {$high} { phys_opt_design -directive AggressiveExplore }
    write_checkpoint -force [file join $out routed.dcp]
    write_reports $out $period $title $mhz
}
set title "$top $core fpu=$fpu l2=$l2 uram=$uram rob=$rob $part effort=$effort$without"
if {!$several} {
    implement $out [expr {$place ne "" ? $place : $high ? "ExtraNetDelay_high" : "Default"}] "$title[expr {$place ne "" ? " place=$place" : ""}]"
    return
}

# ---- several: each from the same checkpoint
set start [file join $out opt.dcp]
write_checkpoint -force $start
set lines {}; set clocks {}
foreach p $place {
    set dir ${base}_$p
    file delete -force $dir; file mkdir $dir                        ;# (nothing of an earlier run is taken for this one's)
    puts "\n== $p ([expr {[llength $lines] + 1}] of [llength $place])"
    if {[catch {
        catch { close_design }; catch { close_project }
        open_checkpoint $start
        if {![llength [get_clocks -quiet clk]]} { read_xdc -mode out_of_context $xdc }
        implement $dir $p "$title place=$p"
        set f [open [file join $dir summary.txt]]; set text [read $f]; close $f
        if {![regexp {: ([0-9.]+) MHz \(target [0-9.]+, slack (-?[0-9.]+) ns\)\n.*?: ([0-9]+) levels} $text -> mhz_ slack levels]} { error "no clock in summary.txt" }
        regexp -line {^CLB LUTs: ([0-9]+)} $text -> luts
    } why]} {
        lappend lines [format "%-24s failed: %s" $p [lindex [split $why "\n"] 0]]
    } else {
        lappend clocks $mhz_
        lappend lines [format "%-24s %6.1f MHz  slack %7.3f ns  %2d levels  %s LUTs" $p $mhz_ $slack $levels $luts]
    }
    # Written anew after each: whatever happens later, what is done is there
    set s [lsort -real $clocks]; set n [llength $s]; set text "$title, target $mhz MHz, [llength $lines] of [llength $place] placements\n[join $lines "\n"]"
    if {$n} {
        append text [format "\nlowest %.1f  median %.1f  highest %.1f MHz (%d runs)" [lindex $s 0] \
            [expr {([lindex $s [expr {($n - 1) / 2}]] + [lindex $s [expr {$n / 2}]]) / 2.0}] [lindex $s end] $n]
    }
    set f [open [file join $out places.txt] w]; puts $f $text; close $f
    puts "\n$text"
}
if {![llength $clocks]} { error "none of the placements got through: [file join $out places.txt]" }
