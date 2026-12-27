# Run with gw_sh scripts/build.tcl from the project directory.
# GOWIN_BUILD_STAGE=syn, pnr, or all (default). Source list follows the IDE project.
set project_dir [file normalize [file join [file dirname [info script]] ..]]
cd $project_dir
set output_dir $project_dir
if {[info exists ::env(GOWIN_BUILD_OUT)]} {
    set output_dir [file normalize $::env(GOWIN_BUILD_OUT)]
    # A shared path component, not a string prefix, must contain the output.
    set relative [file split $output_dir]
    set root_parts [file split $project_dir]
    if {[lrange $relative 0 [expr {[llength $root_parts]-1}]] ne $root_parts} {
        error "GOWIN_BUILD_OUT must be inside the project"
    }
}
file mkdir $output_dir
set_device -name GW5AT-60B -device_version B GW5AT-LV60PG484AC1/I0
set fh [open 60k_show.gprj r]
set xml [read $fh]
close $fh
foreach line [split $xml \n] {
    if {[regexp {<File path="([^"]+)" type="([^"]+)" enable="1"} $line -> path type]} {
        if {$type == "file.verilog" || $type == "file.netlist" || $type == "file.cst" || $type == "file.sdc"} {
            add_file [file join $project_dir $path]
        }
    }
}
set_option -bit_security 0
set_option -verilog_std sysv2017
set_option -top_module ethernet_hdmi_top
set_option -output_base_name 60k_show
set_option -use_sspi_as_gpio 1
set_option -ireg_in_iob 0
set_option -oreg_in_iob 0
set_option -ioreg_in_iob 0
set_option -cst_warn_to_error 1
set_option -place_option 3
set_option -route_option 2
set_option -correct_hold_violation 1
set_option -convert_sdp32_36_to_sdp16_18 0
set_option -timing_driven 1
# Preserve routed output-delay evidence for source-synchronous RGMII auditing.
set_option -gen_sdf 1
set_option -gen_verilog_sim_netlist 1
set stage all
if {[info exists ::env(GOWIN_BUILD_STAGE)]} {set stage $::env(GOWIN_BUILD_STAGE)}
if {$stage ni {syn pnr all}} {error "GOWIN_BUILD_STAGE must be syn, pnr or all"}
# RAM initialization paths are project-relative even in an isolated build.
if {$output_dir ne $project_dir} {
    foreach name {piano_map.mem piano_bar_map.mem src/hdmi_spectrum/fft/twiddle_pair.mem} {
        set target [file join $output_dir $name]
        file mkdir [file dirname $target]
        file copy -force [file join $project_dir $name] $target
    }
}
cd $output_dir
run $stage
