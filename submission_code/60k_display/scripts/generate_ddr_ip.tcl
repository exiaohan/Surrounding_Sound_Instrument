# Reproducibly generate the DDR3 controller and its PLL for Tang Mega 60K.
# Run with Gowin gw_sh.exe scripts/generate_ddr_ip.tcl from any directory.
set root [file normalize [file join [file dirname [info script]] ..]]
set ipdir [file join $root src ddr ip]
set workdir [file join $root build ddr_ip_generation]
file mkdir $ipdir
file mkdir $workdir

create_project -name ddr_ip_generation -dir [file join $workdir project] \
    -pn GW5AT-LV60PG484AC1/I0 -device_version B -force

# The physical memory is x16 DDR3-800. Controller UI is 128 bits at 100 MHz.
create_ipc -name ddr3 -module_name Gowin_DDR3_Show -dir $ipdir -force
set_property -dict {
    CONFIG.User_Interface {Controller}
    CONFIG.Memory_Type {Components}
    CONFIG.Memory_Clock {400}
    CONFIG.CLK_Ratio {1:4}
    CONFIG.Dq_Width {16}
    CONFIG.Dram_Width {16}
    CONFIG.Rank_Address {1}
    CONFIG.Bank_Address {3}
    CONFIG.Row_Address {15}
    CONFIG.Column_Address {10}
    CONFIG.Burst_Type {SEQ}
    CONFIG.CAS_Latency {5}
    CONFIG.CW_Latency {5}
    CONFIG.Additive_Latency {0}
    CONFIG.Rtt_Nom {60}
    CONFIG.Rtt_Wr {OFF}
    CONFIG.Addr_Cmd_Mode {1T}
    CONFIG.OUTPUT_DRV {LOW}
    CONFIG.User_Refresh {false}
    CONFIG.tRTP_Period {7500}
    CONFIG.tRP_Period {15000}
    CONFIG.tWTR_Period {7500}
    CONFIG.tRC_Period {55000}
    CONFIG.tRAS_Period {37500}
    CONFIG.tRCD_Period {15000}
    CONFIG.tFAW_Period {40000}
    CONFIG.tRRD_Period {10000}
    CONFIG.tCKE_Period {10000}
    CONFIG.tREFI_Period {7800000}
    CONFIG.tRFC_Period {260000}
    CONFIG.tDLLK {512}
    CONFIG.MC_BSRAM {true}
    CONFIG.MC_SSRAM {false}
    CONFIG.MC_REG {false}
    CONFIG.AXI4_Interface {false}
} [get_ips Gowin_DDR3_Show]
report_property [get_ips Gowin_DDR3_Show]
generate_target [get_ips Gowin_DDR3_Show]

# PLL configuration comes from Sipeed's board-specific DDR_PLL_60K IP output.
# Copying its generated PLLA wrapper preserves the mDRP interface and PLL
# parameters; only the Verilog module identifier is renamed for this project.
# Put the Sipeed reference files under build/sipeed_cam_dvi_ddr/ before running.
set official [file join $root build sipeed_cam_dvi_ddr]
set pll_dir [file join $ipdir Gowin_DDR_PLL_Show]
file mkdir $pll_dir
file copy -force [file join $official DDR_PLL_60K.v] [file join $pll_dir Gowin_DDR_PLL_Show.v]
file copy -force [file join $official DDR_PLL_60K.ipc] [file join $pll_dir Gowin_DDR_PLL_Show.ipc]
file copy -force [file join $official DDR_PLL_60K_tmp.v] [file join $pll_dir Gowin_DDR_PLL_Show_tmp.v]
foreach name {Gowin_DDR_PLL_Show.v Gowin_DDR_PLL_Show.ipc Gowin_DDR_PLL_Show_tmp.v} {
    set path [file join $pll_dir $name]
    set fp [open $path r]
    set data [read $fp]
    close $fp
    set data [string map {DDR_PLL_60K Gowin_DDR_PLL_Show DDR_PLL Gowin_DDR_PLL_Show} $data]
    set fp [open $path w]
    puts -nonewline $fp $data
    close $fp
}

# Copy the board's dynamic-PLL controller. Keep its original module name;
# the main top may instantiate it unchanged.
file copy -force [file join $official pll_mDRP_intf.v] [file join $ipdir pll_mDRP_intf.v]

puts "DDR_IP_OUTPUT=$ipdir"
puts "DDR_UI_WIDTH_EXPECTED=128"
puts "DDR_UI_CLOCK_MHZ_EXPECTED=100"

# Keep the checked-in deliverables reproducible without leaving a transient
# standalone project tree in build/.
file delete -force [file join $workdir project]
