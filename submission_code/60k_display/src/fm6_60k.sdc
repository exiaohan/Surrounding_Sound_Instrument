// Tang Mega NEO SOM fixed 50 MHz oscillator enters on V22 (BANK7).
// PCM playout uses a44100/50000000 phase accumulator in this domain.
create_clock -name sys_clk -period 20.000 -waveform {0 10.000} [get_ports {sys_clk}]
// Sipeed 60K DDRPLL: 50 * 24 / 3 = 400 MHz memory, UI divides by 4.
create_generated_clock -name ddr_memory -source [get_ports {sys_clk}] -master_clock sys_clk -multiply_by 24 -divide_by 3 [get_pins {g_ddr.u_ddr_pll/PLLA_inst/CLKOUT2}]
create_generated_clock -name ddr_controller -source [get_pins {g_ddr.u_ddr_pll/PLLA_inst/CLKOUT2}] -master_clock ddr_memory -divide_by 4 [get_pins {g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/fclkdiv/CLKOUT}]
// GW5AT-60B PLLA: 50 *15 =750 MHz VCO, inside DS981's700..1400 MHz range.
// Physical outputs 0/1/3/4 retain pixel/serial/GTX/PHY; DSP75 MHz is on OUT5.
// OUT2 is reset-only 150 MHz, with its rising edge delayed by 100 ps.
// Video timing stays 2200x1125, so the refresh rate is 60.606060 Hz (demo rate).
// There is no separate intermediate reference clock any more (cascade removed).
create_clock -name video_pixel -period 6.666666667 -waveform {0 3.333333333} [get_pins {u_pll_video/PLL_inst/CLKOUT0}]
create_clock -name video_serial -period 1.333333333 -waveform {0 0.666666667} [get_pins {u_pll_video/PLL_inst/CLKOUT1}]
create_clock -name spectrum_dsp -period 13.333333333 -waveform {0 6.666666667} [get_pins {u_pll_video/PLL_inst/CLKOUT5}]
create_clock -name ethernet_gtx -period 8.000 -waveform {0 4.000} [get_pins {u_pll_video/PLL_inst/CLKOUT3}]
// The PHY advertises 100M full duplex only (physical RXC is 25 MHz).
// Retain a conservative 125 MHz DDR envelope for MAC/IO timing; the MAC's
// GTX/user TX clock remains 125 MHz even in its 100M rate-enabled mode.
create_clock -name ethernet_rx -period 8.000 -waveform {0 4.000} [get_ports {rgmii_rxc}]
create_clock -name phy_reference -period 40.000 -waveform {0 20.000} [get_pins {u_pll_video/PLL_inst/CLKOUT4}]
// Reset-only physical CLKOUT2: rising +100 ps; falling stays at 3.333333 ns.
// Static duty fine trim changes neither pixel CLKOUT0 nor serializer CLKOUT1.
create_clock -name hdmi_reset_phase -period 6.666666667 -waveform {0.100000 3.333333333} [get_pins {u_pll_video/PLL_inst/CLKOUT2}]
// Only local asynchronous assertion PRESET inputs are excluded. Chain D/CLK
// and final Q -> OSER10 RESET recovery/removal remain timed.
set_false_path -to [get_pins {u_dvi/gen_enc[0].dvi_tx_tmds_phy_inst/reset_stage1_s0/PRESET u_dvi/gen_enc[0].dvi_tx_tmds_phy_inst/reset_stage2_s0/PRESET u_dvi/gen_enc[0].dvi_tx_tmds_phy_inst/reset_reg_s0/PRESET u_dvi/gen_enc[1].dvi_tx_tmds_phy_inst/reset_stage1_s0/PRESET u_dvi/gen_enc[1].dvi_tx_tmds_phy_inst/reset_stage2_s0/PRESET u_dvi/gen_enc[1].dvi_tx_tmds_phy_inst/reset_reg_s0/PRESET u_dvi/gen_enc[2].dvi_tx_tmds_phy_inst/reset_stage1_s0/PRESET u_dvi/gen_enc[2].dvi_tx_tmds_phy_inst/reset_stage2_s0/PRESET u_dvi/gen_enc[2].dvi_tx_tmds_phy_inst/reset_reg_s0/PRESET}]
create_generated_clock -name rgmii_tx_slow -source [get_pins {u_pll_video/PLL_inst/CLKOUT3}] -master_clock ethernet_gtx -edges {1 2 3} -edge_shift {2 2 2} [get_ports {rgmii_txc}]
create_generated_clock -name rgmii_tx_fast -add -source [get_pins {u_pll_video/PLL_inst/CLKOUT3}] -master_clock ethernet_gtx -edges {1 2 3} -edge_shift {2 2 2} [get_ports {rgmii_txc}]
// Forwarded-clock cell arcs were recovered in the independent TXC SDF probe.
// Use matching PVT views: default setup=Slow, hold=Fast remains unchanged.
// Within each corner use the conservative TXC output-polarity bound:
// Conservative enclosure of routed TXC: Slow setup reference=4.650 ns,
// Fast hold reference=2.950 ns. Earlier setup and later hold references
// tighten both checks. Recheck enclosure against each routed build;
// PHY 2 ns is represented only by edge_shift, with unmeasured board skew.
set_clock_latency -source 4.650 [get_ports {rgmii_txc}] -clock [get_clocks {rgmii_tx_slow}]
set_clock_latency -source 2.950 [get_ports {rgmii_txc}] -clock [get_clocks {rgmii_tx_fast}]
// External data-transition reference,2ns between the delayed RXC edges.
// Data beat is referenced to the preceding delayed RXC edge.

// Dock31004 straps RXDLY/TXDLY high (PDF p11). RX data arrives before RXC.
// Initial board timing model: nominal2 ns delay with a1 ns setup/hold window.
// TX capture model includes nominal2 ns PHY TXDLY exactly once via the
// generated clock edge offset (external sampling model, not FPGA phase).
// Receiver setup/hold budget is1.0 ns (RTL8211F Table60 TsetupR/TholdR).
// PCB skew and PHY delay corners are not specified by the supplied schematic;
// these bounds must be checked against board timing measurements for signoff.
set_input_delay -clock ethernet_rx -max 3.0 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock ethernet_rx -min 1.0 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock ethernet_rx -clock_fall -add_delay -max 3.0 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock ethernet_rx -clock_fall -add_delay -min 1.0 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_output_delay -clock rgmii_tx_slow -add_delay -max 1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_slow -add_delay -min -1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_slow -clock_fall -add_delay -max 1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_slow -clock_fall -add_delay -min -1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_fast -add_delay -max 1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_fast -add_delay -min -1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_fast -clock_fall -add_delay -max 1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_fast -clock_fall -add_delay -min -1.0 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
// Only alternate corner views of these five output PADs are excluded.
// Every physical output keeps Slow setup and Fast hold checks on both DDR edges.
set_false_path -setup -from [get_clocks {ethernet_gtx}] -to [get_clocks {rgmii_tx_fast}] -through [get_pins {rgmii_txd_0_obuf/O rgmii_txd_1_obuf/O rgmii_txd_2_obuf/O rgmii_txd_3_obuf/O rgmii_tx_ctl_obuf/O}]
set_false_path -hold -from [get_clocks {ethernet_gtx}] -to [get_clocks {rgmii_tx_slow}] -through [get_pins {rgmii_txd_0_obuf/O rgmii_txd_1_obuf/O rgmii_txd_2_obuf/O rgmii_txd_3_obuf/O rgmii_tx_ctl_obuf/O}]

// Numeric index patterns accept synthesized register suffixes (_s0/_s1/_s3).
// They exclude candidate-Gray/control names; binary aliases cover the Gray MSB.
// Verify actual source-to-first-stage coverage after every synthesis.
// Gray-pointer crossings: preserve a bounded first-stage path rather than
// blanket-cutting asynchronous clocks and hiding the FIFO pointer buses.
set_max_delay -from [get_pins {u_pcm_fifo/wr_gray_?_s?/Q u_pcm_fifo/wr_gray_??_s?/Q u_pcm_fifo/wr_bin_?_s?/Q u_pcm_fifo/wr_bin_??_s?/Q u_arp_tx_fifo/wr_gray_?_s?/Q u_arp_tx_fifo/wr_gray_??_s?/Q u_arp_tx_fifo/wr_bin_?_s?/Q u_arp_tx_fifo/wr_bin_??_s?/Q}] -to [get_pins {u_pcm_fifo/wr_gray_rsync1_*_s0/D u_arp_tx_fifo/wr_gray_rsync1_*_s0/D}] 8.0
set_max_delay -from [get_pins {u_pcm_fifo/rd_consume_gray_?_s?/Q u_pcm_fifo/rd_consume_gray_??_s?/Q u_pcm_fifo/rd_consume_bin_?_s?/Q u_pcm_fifo/rd_consume_bin_??_s?/Q u_arp_tx_fifo/rd_consume_gray_?_s?/Q u_arp_tx_fifo/rd_consume_gray_??_s?/Q u_arp_tx_fifo/rd_consume_bin_?_s?/Q u_arp_tx_fifo/rd_consume_bin_??_s?/Q}] -to [get_pins {u_pcm_fifo/rd_gray_wsync1_*_s0/D u_arp_tx_fifo/rd_gray_wsync1_*_s0/D}] 8.0
// These first sampling stages are asynchronous: no source-phase hold check.
// Keep only the 8 ns max-delay bound; a redundant min=0 would be overridden
// by this narrowly scoped hold exception and is not a signed-off check.
set_false_path -hold -to [get_pins {u_pcm_fifo/wr_gray_rsync1_*_s0/D u_arp_tx_fifo/wr_gray_rsync1_*_s0/D u_pcm_fifo/rd_gray_wsync1_*_s0/D u_arp_tx_fifo/rd_gray_wsync1_*_s0/D}]

// Keyboard snapshots use2 sync stages plus6 wait cycles before bus capture.
// RX ->50 MHz has160 ns of protocol margin;50 ->150 MHz has53 ns.
set_false_path -to [get_pins {u_net_keys/tgl_sync_0_s0/D u_spectrum/u_key_cdc/tgl_sync_0_s0/D}]
set_max_delay -from [get_pins {u_pcm_ingress/key_bits*_s0/Q}] -to [get_pins {u_net_keys/dst_bits*_s0/D}] 100.0
set_min_delay -from [get_pins {u_pcm_ingress/key_bits*_s0/Q}] -to [get_pins {u_net_keys/dst_bits*_s0/D}] 0
set_max_delay -from [get_pins {key_pub*_s0/Q}] -to [get_pins {u_spectrum/u_key_cdc/dst_bits*_s0/D}] 40.0
set_min_delay -from [get_pins {key_pub*_s0/Q}] -to [get_pins {u_spectrum/u_key_cdc/dst_bits*_s0/D}] 0
// Peak bundle is stable for128 samples. Pixel capture follows2 sync stages.
set_false_path -to [get_pins {u_spectrum/u_audio_level_meter/toggle_sync_0_s0/D u_spectrum/u_ren/u_status_panel/stream_meta_s0/D}]
set_max_delay -from [get_pins {u_spectrum/u_audio_level_meter/hold_peak_*_s0/Q}] -to [get_pins {u_spectrum/u_audio_level_meter/level_*_px_*_s0/D}] 13.0
set_min_delay -from [get_pins {u_spectrum/u_audio_level_meter/hold_peak_*_s0/Q}] -to [get_pins {u_spectrum/u_audio_level_meter/level_*_px_*_s0/D}] 0

// Only the asynchronous FIRST-stage control entrances are excluded.
// Second stages remain subject to normal in-domain setup/hold analysis.
// Generate hierarchy is flattened as the literal "g_ext.u_pcm_cdc".
set_false_path -to [get_pins {u_spectrum/g_ext.u_pcm_cdc/req_sync_0_s0/D u_spectrum/g_ext.u_pcm_cdc/ack_sync_0_s0/D u_spectrum/g_ext.u_pcm_cdc/dst_ready_sync_0_s0/D}]

// Bundled payload is held until the request/acknowledgement round trip.
// The request crosses THREE DSP-domain synchronizer stages before it is
// consumed, so the payload has three DSP periods to arrive. Do not use an
// all-clock-group false path that would mask this.
set_max_delay -from [get_pins {u_spectrum/g_ext.u_pcm_cdc/hold_l_*_s0/Q u_spectrum/g_ext.u_pcm_cdc/hold_r_*_s0/Q u_spectrum/g_ext.u_pcm_cdc/hold_gap_s0/Q}] -to [get_pins {u_spectrum/g_ext.u_pcm_cdc/dst_l_*_s0/D u_spectrum/g_ext.u_pcm_cdc/dst_r_*_s0/D u_spectrum/g_ext.u_pcm_cdc/dst_gap_s0/D}] 40.0
set_min_delay -from [get_pins {u_spectrum/g_ext.u_pcm_cdc/hold_l_*_s0/Q u_spectrum/g_ext.u_pcm_cdc/hold_r_*_s0/Q u_spectrum/g_ext.u_pcm_cdc/hold_gap_s0/Q}] -to [get_pins {u_spectrum/g_ext.u_pcm_cdc/dst_l_*_s0/D u_spectrum/g_ext.u_pcm_cdc/dst_r_*_s0/D u_spectrum/g_ext.u_pcm_cdc/dst_gap_s0/D}] 0

// These pins are the async assertion inputs of reset synchronizers. Their D
// chains and final Q -> local consumer reset paths are NOT cut.
// The pixel domain has one synchronizer per consumer block (spectrum_top) so
// that no single reset net has to span the whole die inside one 150 MHz cycle.
set_false_path -to [get_pins {u_spectrum/u_pixel_reset_vtc/reset_pipe_?_s?/PRESET u_spectrum/u_pixel_reset_ev/reset_pipe_?_s?/PRESET u_spectrum/u_pixel_reset_bars/reset_pipe_?_s?/PRESET u_spectrum/u_pixel_reset_scope/reset_pipe_?_s?/PRESET u_spectrum/u_pixel_reset_ren/reset_pipe_?_s?/PRESET u_spectrum/u_pixel_reset_dvi/reset_pipe_?_s?/PRESET u_spectrum/u_dsp_reset/reset_pipe_?_s?/PRESET u_spectrum/g_ext.u_pcm_cdc/u_src_reset/reset_pipe_?_s?/PRESET u_spectrum/g_ext.u_pcm_cdc/u_dst_reset/reset_pipe_?_s?/PRESET}]

// DDR input beat boundaries: only adjacent half-cycle setup and same-edge
// hold checks apply. Limit exceptions to the actual input data-buffer paths.
set_false_path -rise_from [get_clocks {ethernet_rx}] -rise_to [get_clocks {ethernet_rx}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -setup
set_false_path -fall_from [get_clocks {ethernet_rx}] -fall_to [get_clocks {ethernet_rx}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -setup
set_false_path -rise_from [get_clocks {ethernet_rx}] -fall_to [get_clocks {ethernet_rx}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -hold
set_false_path -fall_from [get_clocks {ethernet_rx}] -rise_to [get_clocks {ethernet_rx}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -hold

// Bundled snapshots are sampled only after their synchronized toggle settles.
set_false_path -hold -to [get_pins {u_net_keys/dst_bits*_s0/D u_spectrum/u_key_cdc/dst_bits*_s0/D u_spectrum/u_audio_level_meter/level_*_px_*_s0/D}]


// Known first stages of PHY mode configuration; second stages stay timed.
set_false_path -to [get_pins {speed1000_sync_0_s0/D speed10_sync_0_s0/D u_mac_cfg_reset/reset_pipe_?_s?/PRESET u_mac_rx_cfg_reset/reset_pipe_?_s?/PRESET}]

// The routed IP fanout report confirms speed reg1 drives ONLY RX reg2.
// Cut only the asynchronous first sampling stage; keep reg1 ->reg2 timed.
set_false_path -to [get_pins {u_mac/u_triple_speed_mac/u_mac_rx_if_block/u_rgmii_rx_if/speedis1000_reg1_s0/D}]
// Only async reset assertion inputs of the FIFO release synchronizers.
set_false_path -to [get_pins {u_pcm_fifo/wr_release_?_s?/CLEAR u_pcm_fifo/rd_release_?_s?/CLEAR u_arp_tx_fifo/wr_release_?_s?/CLEAR u_arp_tx_fifo/rd_release_?_s?/CLEAR}]
// Retain global reports before adding targeted IP synchronizer fanout checks.
report_timing -setup -max_paths 1000
report_timing -hold -max_paths 50
report_timing -setup -from [get_pins {u_mac/u_triple_speed_mac/u_mac_rx_if_block/u_rgmii_rx_if/speedis1000_reg1_s0/Q}] -max_paths 10
report_timing -hold -from [get_pins {u_mac/u_triple_speed_mac/u_mac_rx_if_block/u_rgmii_rx_if/speedis1000_reg1_s0/Q}] -max_paths 10

// Async assertion on application reset release chains only.
set_false_path -to [get_pins {u_eth_rx_reset/reset_pipe_?_s?/PRESET u_eth_tx_reset/reset_pipe_?_s?/PRESET u_playout_reset/reset_pipe_?_s?/PRESET}]

// Monitor counter bundles: stable for at least 0.4 ms, with eight TX clock
// cycles before capture. Only toggle synchronizer first stages are excluded.
set_false_path -to [get_pins {u_rx_stats_cdc/tgl_sync_0_s0/D u_sys_stats_cdc/tgl_sync_0_s0/D fft_wdog_sync_0_s0/D}]
set_max_delay -from [get_pins {rx_pub*_s0/Q}] -to [get_pins {u_rx_stats_cdc/dst_bits*_s0/D}] 40.0
set_min_delay -from [get_pins {rx_pub*_s0/Q}] -to [get_pins {u_rx_stats_cdc/dst_bits*_s0/D}] 0
set_max_delay -from [get_pins {sys_pub*_s0/Q}] -to [get_pins {u_sys_stats_cdc/dst_bits*_s0/D}] 40.0
set_min_delay -from [get_pins {sys_pub*_s0/Q}] -to [get_pins {u_sys_stats_cdc/dst_bits*_s0/D}] 0
set_false_path -hold -to [get_pins {u_rx_stats_cdc/dst_bits*_s0/D u_sys_stats_cdc/dst_bits*_s0/D}]

// Keep domain-specific reports so global TX/pixel paths cannot hide RX
// regressions introduced by packet accounting or application logic.
report_timing -setup -from [get_clocks {ethernet_rx}] -to [get_clocks {ethernet_rx}] -max_paths 10
report_timing -setup -from [get_clocks {video_pixel}] -to [get_clocks {video_pixel}] -max_paths 10
report_timing -setup -from [get_clocks {ethernet_gtx}] -to [get_clocks {ethernet_gtx}] -max_paths 10

// Gowin's run-summary endpoint families appear to include recovery/removal,
// although TNS contains setup/hold only. Export enough reset paths to map the
// MAC RX reset fanout instead of inferring ordinary hold failures from a count.
report_timing -recovery -max_paths 1000
report_timing -removal -max_paths 1000

// RX-only MAC reset release is local to PHY RXC. Keep outgoing reset paths
// fully timed, with complete reports instead of cutting the IP reset fanout.
report_timing -recovery -from [get_pins {u_mac_rx_cfg_reset/reset_pipe_2_s?/Q}] -max_paths 1000
report_timing -removal -from [get_pins {u_mac_rx_cfg_reset/reset_pipe_2_s?/Q}] -max_paths 1000

// per_bit_gray_coverage: export every real pointer-to-first-stage path.
// Counts must include Gray-MSB binary aliases, not just representative paths.
report_timing -setup -from [get_pins {u_pcm_fifo/wr_gray_?_s?/Q u_pcm_fifo/wr_gray_??_s?/Q u_pcm_fifo/wr_bin_?_s?/Q u_pcm_fifo/wr_bin_??_s?/Q}] -to [get_pins {u_pcm_fifo/wr_gray_rsync1_*_s0/D}] -max_paths 1000
report_timing -setup -from [get_pins {u_pcm_fifo/rd_consume_gray_?_s?/Q u_pcm_fifo/rd_consume_gray_??_s?/Q u_pcm_fifo/rd_consume_bin_?_s?/Q u_pcm_fifo/rd_consume_bin_??_s?/Q}] -to [get_pins {u_pcm_fifo/rd_gray_wsync1_*_s0/D}] -max_paths 1000
report_timing -setup -from [get_pins {u_arp_tx_fifo/wr_gray_?_s?/Q u_arp_tx_fifo/wr_gray_??_s?/Q u_arp_tx_fifo/wr_bin_?_s?/Q u_arp_tx_fifo/wr_bin_??_s?/Q}] -to [get_pins {u_arp_tx_fifo/wr_gray_rsync1_*_s0/D}] -max_paths 1000
report_timing -setup -from [get_pins {u_arp_tx_fifo/rd_consume_gray_?_s?/Q u_arp_tx_fifo/rd_consume_gray_??_s?/Q u_arp_tx_fifo/rd_consume_bin_?_s?/Q u_arp_tx_fifo/rd_consume_bin_??_s?/Q}] -to [get_pins {u_arp_tx_fifo/rd_gray_wsync1_*_s0/D}] -max_paths 1000

// Complete external DDR clock-edge coverage under the selected corner views.
report_timing -setup -from_clock [get_clocks {ethernet_gtx}] -to_clock [get_clocks {rgmii_tx_slow}] -max_paths 1000
report_timing -setup -rise_from_clock ethernet_gtx -rise_to_clock rgmii_tx_slow -max_paths 1000
report_timing -setup -rise_from_clock ethernet_gtx -fall_to_clock rgmii_tx_slow -max_paths 1000
report_timing -setup -fall_from_clock ethernet_gtx -rise_to_clock rgmii_tx_slow -max_paths 1000
report_timing -setup -fall_from_clock ethernet_gtx -fall_to_clock rgmii_tx_slow -max_paths 1000
report_timing -hold -from_clock [get_clocks {ethernet_gtx}] -to_clock [get_clocks {rgmii_tx_fast}] -max_paths 1000
report_timing -hold -rise_from_clock ethernet_gtx -rise_to_clock rgmii_tx_fast -max_paths 1000
report_timing -hold -rise_from_clock ethernet_gtx -fall_to_clock rgmii_tx_fast -max_paths 1000
report_timing -hold -fall_from_clock ethernet_gtx -rise_to_clock rgmii_tx_fast -max_paths 1000
report_timing -hold -fall_from_clock ethernet_gtx -fall_to_clock rgmii_tx_fast -max_paths 1000

// Only asynchronous control first stages are cut. Bundled request/response
// payloads stay held until the return toggle; allow less than their minimum
// five receiving-clock settling periods (50 ns request / 33.3 ns response).
set_false_path -to [get_pins {g_ddr.u_bridge/request_sync_0*/D g_ddr.u_bridge/response_sync_0*/D g_ddr.u_bridge/calibrated_sync_0*/D g_ddr.u_bridge/fault_sync_0*/D g_ddr.pll_lock_sync_0*/D g_ddr.pll_stop_sync_0*/D ddr_ready_sync_0*/D ddr_error_sync_0*/D}]
set_max_delay -from [get_pins {g_ddr.u_bridge/request_hold*/Q}] -to [get_pins {g_ddr.u_bridge/transaction_*/D}] 40.0
set_false_path -hold -to [get_pins {g_ddr.u_bridge/transaction_*/D}]
set_max_delay -from [get_pins {g_ddr.u_bridge/response_hold*/Q}] -to [get_pins {g_ddr.u_bridge/rsp_data*/D}] 30.0
set_false_path -hold -to [get_pins {g_ddr.u_bridge/rsp_data*/D}]
set_false_path -to [get_pins {g_ddr.u_bridge/u_pixel_reset/reset_pipe_?*/PRESET g_ddr.u_bridge/u_mem_reset/reset_pipe_?*/PRESET}]
set_false_path -to [get_pins {g_ddr.u_ddr_sys_reset/reset_pipe_?*/PRESET}]
report_timing -setup -from [get_clocks {ddr_controller}] -to [get_clocks {ddr_controller}] -max_paths 50
report_timing -setup -from [get_pins {g_ddr.u_bridge/request_hold*/Q}] -to [get_pins {g_ddr.u_bridge/transaction_*/D}] -max_paths 1000
report_timing -setup -from [get_pins {g_ddr.u_bridge/response_hold*/Q}] -to [get_pins {g_ddr.u_bridge/rsp_data*/D}] -max_paths 1000

// DDR bounded reference model (Sipeed cam_dvi integration).
// The reference groups memory/UI/system clocks asynchronously. Here only
// four exact generated-core source groups are exempt through internal role
// pins. A fifth rule bounds the DLL clock-to-STEP arc to eight exact D sinks
// and both clocks, since -from CLKIN does not cut that special timing arc.
// Every affected source is internal and single-clock in the strict audit.
// Application DDR bridges and native
// arbiter release paths stay timed; no application clocks are grouped.
// Explicit hierarchy depths avoid ambiguous wildcard matching. Re-audit these
// pin names after any IP/device/clock change; regenerate the strict inventory
// with the same filters rather than reusing an earlier list.
set_false_path -from [get_pins {g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_ddr_init/hold_gen[0].hold_i_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_ddr_init/hold_gen[1].hold_i_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_ddr_init/read_rclksel_conf_0_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_ddr_init/read_rclksel_conf_1_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_ddr_phy_wds/data_lane_gen[0].u_ddr_phy_data_lane/u_ddr_phy_data_io/ides_calib_d_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_ddr_phy_wds/data_lane_gen[1].u_ddr_phy_data_lane/u_ddr_phy_data_io/ides_calib_d_s0/Q}] -to [get_clocks {ddr_memory}] -through [get_pins {g_ddr.u_ddr3/*/D g_ddr.u_ddr3/*/RESET g_ddr.u_ddr3/*/CLEAR g_ddr.u_ddr3/*/PRESET g_ddr.u_ddr3/*/HOLD g_ddr.u_ddr3/*/CALIB g_ddr.u_ddr3/*/*/D g_ddr.u_ddr3/*/*/RESET g_ddr.u_ddr3/*/*/CLEAR g_ddr.u_ddr3/*/*/PRESET g_ddr.u_ddr3/*/*/HOLD g_ddr.u_ddr3/*/*/CALIB g_ddr.u_ddr3/*/*/*/D g_ddr.u_ddr3/*/*/*/RESET g_ddr.u_ddr3/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CALIB}]
set_false_path -from [get_pins {g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/ddr_init_internal_r_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_init_rmove_mod/sys_reset_ch_0_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/u_init_rmove_mod/sys_reset_ch_1_s0/Q}] -to [get_clocks {sys_clk}] -through [get_pins {g_ddr.u_ddr3/*/D g_ddr.u_ddr3/*/RESET g_ddr.u_ddr3/*/CLEAR g_ddr.u_ddr3/*/PRESET g_ddr.u_ddr3/*/HOLD g_ddr.u_ddr3/*/CALIB g_ddr.u_ddr3/*/*/D g_ddr.u_ddr3/*/*/RESET g_ddr.u_ddr3/*/*/CLEAR g_ddr.u_ddr3/*/*/PRESET g_ddr.u_ddr3/*/*/HOLD g_ddr.u_ddr3/*/*/CALIB g_ddr.u_ddr3/*/*/*/D g_ddr.u_ddr3/*/*/*/RESET g_ddr.u_ddr3/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CALIB}]
set_false_path -from [get_clocks {ddr_memory}] -to [get_clocks {ddr_controller}] -through [get_pins {g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_0_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_1_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_2_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_3_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_4_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_5_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_6_s0/D g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/dll_step_base_7_s0/D}]
set_false_path -from [get_pins {g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/ddr_rsti_reg_2_s0/Q g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/ddr_sync/ddr_init_st_s0/Q}] -to [get_clocks {ddr_controller}] -through [get_pins {g_ddr.u_ddr3/*/D g_ddr.u_ddr3/*/RESET g_ddr.u_ddr3/*/CLEAR g_ddr.u_ddr3/*/PRESET g_ddr.u_ddr3/*/HOLD g_ddr.u_ddr3/*/CALIB g_ddr.u_ddr3/*/*/D g_ddr.u_ddr3/*/*/RESET g_ddr.u_ddr3/*/*/CLEAR g_ddr.u_ddr3/*/*/PRESET g_ddr.u_ddr3/*/*/HOLD g_ddr.u_ddr3/*/*/CALIB g_ddr.u_ddr3/*/*/*/D g_ddr.u_ddr3/*/*/*/RESET g_ddr.u_ddr3/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CALIB}]
set_false_path -from [get_pins {g_ddr.u_ddr3/gw3_top/u_ddr_phy_top/ddr_rsti_reg_2_s0/Q}] -to [get_clocks {ddr_memory}] -through [get_pins {g_ddr.u_ddr3/*/D g_ddr.u_ddr3/*/RESET g_ddr.u_ddr3/*/CLEAR g_ddr.u_ddr3/*/PRESET g_ddr.u_ddr3/*/HOLD g_ddr.u_ddr3/*/CALIB g_ddr.u_ddr3/*/*/D g_ddr.u_ddr3/*/*/RESET g_ddr.u_ddr3/*/*/CLEAR g_ddr.u_ddr3/*/*/PRESET g_ddr.u_ddr3/*/*/HOLD g_ddr.u_ddr3/*/*/CALIB g_ddr.u_ddr3/*/*/*/D g_ddr.u_ddr3/*/*/*/RESET g_ddr.u_ddr3/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/CALIB g_ddr.u_ddr3/*/*/*/*/*/*/*/*/D g_ddr.u_ddr3/*/*/*/*/*/*/*/*/RESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CLEAR g_ddr.u_ddr3/*/*/*/*/*/*/*/*/PRESET g_ddr.u_ddr3/*/*/*/*/*/*/*/*/HOLD g_ddr.u_ddr3/*/*/*/*/*/*/*/*/CALIB}]

// Export complete application payloads, including shared capture registers.
report_timing -setup -from [get_pins {g_ddr.u_bridge/request_hold*/Q}] -to [get_pins {g_ddr.u_bridge/transaction_*/D}] -max_paths 10000 -max_common_paths 10000
report_timing -setup -from [get_pins {g_ddr.u_bridge/response_hold*/Q}] -to [get_pins {g_ddr.u_bridge/rsp_data*/D}] -max_paths 10000 -max_common_paths 10000


// External reset and PLL-lock sources remain outside the exemptions.
report_timing -setup -from [get_pins {u_pll_video/u_pll_init/rLockOut_s0/Q}] -to [get_clocks {ddr_controller}] -max_paths 10000 -max_common_paths 10000
report_timing -recovery -from [get_pins {g_ddr.u_ddr_sys_reset/reset_pipe_2_s0/Q}] -to [get_clocks {ddr_controller}] -max_paths 10000 -max_common_paths 10000
report_timing -removal -from [get_pins {g_ddr.u_ddr_sys_reset/reset_pipe_2_s0/Q}] -to [get_clocks {ddr_controller}] -max_paths 10000 -max_common_paths 10000
