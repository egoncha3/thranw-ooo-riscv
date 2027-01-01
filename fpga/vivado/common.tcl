# common.tcl - what timing.tcl and fpga/rfsoc4x2/build.tcl share: the list of RTL files, and the reports

# The files of fpga/synth.py, packages first
proc rtl_files {root board} {
    set f [open [file join $root fpga synth.py]]; set py [read $f]; close $f
    set names {}
    foreach list [concat SHARED IN_ORDER OUT_OF_ORDER [expr {$board ? "BOARD" : ""}]] {
        if {![regexp "\n$list = \\\[(\[^\\\]\]*)\\\]" $py -> body]} { error "no list $list in fpga/synth.py" }
        foreach {- n} [regexp -all -inline {"([a-z0-9_]+)"} $body] { lappend names $n }
    }
    set files {}
    foreach packages {1 0} {
        foreach n $names {
            if {[string match *_pkg $n] == $packages} { lappend files [file join $root rtl $n.sv] }
        }
    }
    return $files
}

# Of the open, routed design. title: for the summary; clock: whose speed the summary gives, if there are several
proc write_reports {out period title mhz {clock ""}} {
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

    set worst [expr {$clock eq "" ? [get_timing_paths -max_paths 1 -setup] : [get_timing_paths -max_paths 1 -setup -group $clock]}]
    set slack [get_property SLACK $worst]
    set fmax  [format %.1f [expr {1000.0 / ($period - $slack)}]]
    set text  "$title: $fmax MHz (target $mhz, slack $slack ns)
slowest path: [get_property LOGIC_LEVELS $worst] levels of logic, [get_property STARTPOINT_PIN $worst] -> [get_property ENDPOINT_PIN $worst]"
    set f [open [file join $out size.txt]]; set size [read $f]; close $f
    foreach what {"CLB LUTs" "CLB Registers" "Block RAM Tile" "URAM" "DSPs"} {
        if {[regexp -line "^\\| $what\\*? *\\| *(\[0-9.\]+)" $size -> n]} { append text "\n$what: $n" }
    }
    # What the chip has. (A property that a version of Vivado doesn't know must not cost the results of an hour)
    catch {
        set part [get_property PART [current_design]]
        append text "\nthe chip, $part:"
        foreach {p what} {LUT_ELEMENTS LUTs BLOCK_RAMS "block RAMs" ULTRA_RAMS UltraRAMs DSP DSPs} {
            if {![catch {get_property $p [get_parts $part]} n]} { append text " $n $what," }
        }
        set text [string trimright $text ,]
    }
    set f [open [file join $out summary.txt] w]; puts $f $text; close $f
    puts "\n$text\n(all reports: $out)"
}
