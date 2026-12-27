# Synthesize the vendor-distributed Gowin TSE MAC source for Tang Mega 60K.
# Invoke from a scratch working directory; output is placed in ./impl.
set_device -name GW5AT-60B -device_version B GW5AT-LV60PG484AC1/I0
set project_dir [file normalize [file join [file dirname [info script]] ..]]
set mac_dir [file join $project_dir src ethernet mac tse_mac]
foreach source {triple_speed_mac_define.v triple_speed_mac_param.v triple_speed_mac_name.v eth_mac.v eth_mac_top.v} {
    add_file [file join $mac_dir $source]
}
set_option -top_module Triple_Speed_Ethernet_MAC_Top
set_option -output_base_name tse_mac_rgmii
run syn
