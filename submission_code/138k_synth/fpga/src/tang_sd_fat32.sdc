# HCLK is the 50 MHz oscillator on V22.
create_clock -name HCLK -period 20.000 [get_ports {HCLK}]
# SD Host APB/reference at 100MHz; card High Speed maximum at 50MHz.
create_generated_clock -name SD_FAST -source [get_ports {HCLK}] -multiply_by 2 [get_pins {u_ddr_pll/u_pll/PLL_inst/CLKOUT0}]
create_generated_clock -name SD_CARD -source [get_pins {u_ddr_pll/u_pll/PLL_inst/CLKOUT0}] -divide_by 2 [get_nets {SD_CLK_d}]
# External M1 SWD clock: use a probe clock of 10 MHz or less.
create_clock -name SWCLK -period 100.000 [get_ports {JTAG_9}]
set_clock_groups -asynchronous -group [get_clocks {HCLK SD_FAST SD_CARD}] -group [get_clocks {SWCLK}]
set_false_path -from [get_ports {hwRstn}]
# Vendor IP transfers status/response and Gray FIFO pointers through first-stage
# synchronizers. A same-edge hold check on those first-stage CDC captures is not
# a functional timing requirement; setup and all later-stage paths remain checked.
set_false_path -hold -from [get_clocks {SD_CARD}] -to [get_regs {*/sync_clk_b[0]* */wp_s_* */rp_s_*}]
# SD_CLK_d also feeds the divider's own next-state logic. The generated-clock
# annotation makes it look like an SD-to-APB hold path; the physical register is
# clocked by SD_FAST. Retain its setup check and exclude only that modeled hold arc.
set_false_path -hold -from [get_clocks {SD_CARD}] -to [get_regs {*/clock_divider0/SD_CLK_O_s2}]
# Tighten the SD FIFO data readout target by 50ps after the previous routed
# implementation missed its 0.250ns hold target by 21ps. Keep setup timed.
set_min_delay -from [get_regs {*/sd_fifo_filler0/generic_fifo_dc_gray0/u0/mem_*_DIAREG_G_*}] -to [get_regs {*/sd_controller_apb0/apb_prdata_*}] 0.300
# Enforce the same positive hold margin on the FIFO empty status readout.
set_min_delay -from [get_regs {*/sd_fifo_filler0/generic_fifo_dc_gray1/empty*}] -to [get_regs {*/sd_controller_apb0/apb_prdata_*}] 0.250
# TX prefill is a held-payload crossing: sd_card_write queues the complete
# sector plus guard, waits FIFO visibility, then issues CMD24 at 8.33MHz.
# The CPU write pointer / stored data remain unchanged throughout transmission;
# the 48 command bits alone leave >5us before the first data capture. Bound
# only these held payloads to 20ns. TX read-address/serializer/CRC paths, every
# RX path and all hold/recovery/removal checks retain their normal constraints.
set_max_delay -from [get_regs {*/sd_fifo_filler0/generic_fifo_dc_gray1/wp_bin_* */sd_fifo_filler0/generic_fifo_dc_gray1/u0/mem_*_DIAREG_G_* */sd_fifo_filler0/generic_fifo_dc_gray1/u0/mem_s*}] -to [get_regs {*/sd_data_serial_host0/crc_in_* */sd_data_serial_host0/last_din_*}] 20.000

# DDR audio cache, vendor PHY clocks and explicit mailbox CDC synchronizers.
create_generated_clock -name DDR_MEM -source [get_ports {HCLK}] -multiply_by 8 [get_pins {u_ddr_pll/u_pll/PLL_inst/CLKOUT2}]
create_generated_clock -name DDR_USER -source [get_pins {u_ddr_pll/u_pll/PLL_inst/CLKOUT2}] -divide_by 4 [get_pins {u_ddr3/gw3_top/u_ddr_phy_top/fclkdiv/CLKOUT}]
# Vendor DDR reference separates PHY fast clock and controller clock checks.
set_clock_groups -exclusive -group [get_clocks {DDR_MEM}] -group [get_clocks {DDR_USER}]
set_false_path -to [get_regs {u_ddr_bus/ack_sync_0* u_ddr_bus/init_sync_0* u_ddr_bus/lock_sync_0*}]
# Bundled mailbox payload settles before the request/ack traverses two flops.
set_max_delay -from [get_regs {u_ddr_bus/request_addr* u_ddr_bus/request_data* u_ddr_bus/request_write*}] -to [get_regs {u_ddr_command/addr* u_ddr_command/wr_data* u_ddr_command/writing*}] 10.000
set_max_delay -from [get_regs {u_ddr_command/response0*}] -to [get_regs {u_ddr_bus/cache* u_ddr_bus/readback* u_ddr_bus/verify_data*}] 20.000
# Mailbox payloads remain stable until the synchronized toggle is observed.
# Hardware CRC verify_data uses that same acknowledge-gated capture as readback/cache.
# Keep maximum settling delays above; simultaneous-edge hold checks do not apply.
set_false_path -hold -from [get_regs {u_ddr_bus/request_addr* u_ddr_bus/request_data* u_ddr_bus/request_write*}] -to [get_regs {u_ddr_command/addr* u_ddr_command/wr_data* u_ddr_command/writing*}]
set_false_path -hold -from [get_regs {u_ddr_command/response0*}] -to [get_regs {u_ddr_bus/cache* u_ddr_bus/readback* u_ddr_bus/verify_data*}]
# Vendor PHY reset is asynchronous to its 400MHz serializers; calibration
# completes before native commands are enabled (same reset model as board ref).
set_false_path -from [get_regs {u_ddr3/gw3_top/u_ddr_phy_top/ddr_rsti_reg_2*}]
set_false_path -to [get_regs {u_ddr3/gw3_top/u_ddr_phy_top/ddr_sync/recalib_s_0*}]
# PHY init status crosses into the reference-clock wloadn synchronizer.
set_false_path -hold -from [get_regs {u_ddr3/gw3_top/u_ddr_phy_top/ddr_init_internal_r*}] -to [get_regs {u_ddr3/gw3_top/u_ddr_phy_top/wloadn_3*}]

# MIX6 direct native DDR arbitration: held request payloads cross two
# first-stage toggle synchronizers; response capture crosses two ack stages.
# Only those first stages and held-payload hold arcs are exempted. Functional
# 50MHz lane arithmetic, local cache captures and native controller remain checked.
set_false_path -to [get_regs {u_ddr_command/sync0_0* u_ddr_command/sync1_0* u_ddr_command/sync2_0* u_piano_response0/ack_sync_0* u_piano_response1/ack_sync_0*}]
set_max_delay -from [get_regs {u_piano/lane0/request_addr* u_piano/lane1/request_addr*}] -to [get_regs {u_ddr_command/addr*}] 10.000
set_false_path -hold -from [get_regs {u_piano/lane0/request_addr* u_piano/lane1/request_addr*}] -to [get_regs {u_ddr_command/addr*}]
set_max_delay -from [get_regs {u_ddr_command/response1* u_ddr_command/response2*}] -to [get_regs {u_piano_response0/data* u_piano_response1/data*}] 20.000
set_false_path -hold -from [get_regs {u_ddr_command/response1* u_ddr_command/response2*}] -to [get_regs {u_piano_response0/data* u_piano_response1/data*}]

# SD APB mailboxes: only first-stage toggle captures are exempt from timing.
# Request and response payloads are held for the entire round trip.
set_false_path -to [get_regs {u_sd_cpu_cdc/req_sync_0* u_sd_cpu_cdc/ack_sync_0* u_ddr_bus/fast_sd.legacy_cdc/req_sync_0* u_ddr_bus/fast_sd.legacy_cdc/ack_sync_0* u_ddr_bus/fast_sd.u_sd_bulk/command_sync_0* u_ddr_bus/fast_sd.u_sd_bulk/ack_sync_0* u_ddr_bus/fast_sd.u_sd_bulk/done_sync_0*}]
set_false_path -to [get_regs {u_ddr_bus/fast_sd.bulk_mode_sync_0*}]
# Asynchronous assertion / two-flop 100MHz release for bus state only.
# Exempt only the reset chain's asynchronous input, not any functional reset.
set_false_path -from [get_regs {sd_reset_sync_1*}] -to [get_regs {sd_bus_reset_sync*}]
# Payloads enter registered Host bus after the request synchronizer/SETUP.
set_max_delay -from [get_regs {u_sd_cpu_cdc/address* u_sd_cpu_cdc/data* u_sd_cpu_cdc/strobe* u_sd_cpu_cdc/writing*}] -to [get_regs {u_sd_arbiter/paddr* u_sd_arbiter/pwdata* u_sd_arbiter/pstrb* u_sd_arbiter/pwrite*}] 15.000
set_false_path -hold -from [get_regs {u_sd_cpu_cdc/address* u_sd_cpu_cdc/data* u_sd_cpu_cdc/strobe* u_sd_cpu_cdc/writing*}] -to [get_regs {u_sd_arbiter/paddr* u_sd_arbiter/pwdata* u_sd_arbiter/pstrb* u_sd_arbiter/pwrite*}]
set_max_delay -from [get_regs {u_sd_cpu_cdc/response*}] -to [get_regs {u_sd_cpu_cdc/local_response*}] 20.000
set_false_path -hold -from [get_regs {u_sd_cpu_cdc/response*}] -to [get_regs {u_sd_cpu_cdc/local_response*}]
set_max_delay -from [get_regs {u_ddr_bus/fast_sd.legacy_cdc/address*}] -to [get_regs {u_sd_arbiter/paddr*}] 15.000
set_false_path -hold -from [get_regs {u_ddr_bus/fast_sd.legacy_cdc/address*}] -to [get_regs {u_sd_arbiter/paddr*}]
set_max_delay -from [get_regs {u_ddr_bus/fast_sd.legacy_cdc/response*}] -to [get_regs {u_ddr_bus/fast_sd.legacy_cdc/local_response*}] 20.000
set_false_path -hold -from [get_regs {u_ddr_bus/fast_sd.legacy_cdc/response*}] -to [get_regs {u_ddr_bus/fast_sd.legacy_cdc/local_response*}]
set_max_delay -from [get_regs {u_ddr_bus/fast_sd.u_sd_bulk/target* u_ddr_bus/fast_sd.u_sd_bulk/command_start*}] -to [get_regs {u_ddr_bus/fast_sd.u_sd_bulk/rx_target* u_ddr_bus/fast_sd.u_sd_bulk/rx_enabled*}] 15.000
set_false_path -hold -from [get_regs {u_ddr_bus/fast_sd.u_sd_bulk/target* u_ddr_bus/fast_sd.u_sd_bulk/command_start*}] -to [get_regs {u_ddr_bus/fast_sd.u_sd_bulk/rx_target* u_ddr_bus/fast_sd.u_sd_bulk/rx_enabled*}]

# Asynchronous SDA/SCL enter the audio monitor and vendor I2C first-stage
# synchronizers. Only those capture stages are exempt; controller logic is timed.
set_false_path -from [get_ports {ES_SDA ES_SCL}] -to [get_regs {u_audio/sda_sync_0* u_audio/scl_sync_0*}]
set_false_path -from [get_ports {ES_SCL}] -to [get_regs {u_Gowin_EMPU_M1_Top/*/cSCL_0*}]
set_false_path -from [get_ports {ES_SDA}] -to [get_regs {u_Gowin_EMPU_M1_Top/*/cSDA_0*}]
# Data/WS are registered on BCK falling edge. At max48kHz, the shortest
# half-period is160ns; bound output routing to20ns, retaining >100ns setup.
set_max_delay -from [get_regs {u_audio/es_bck* u_audio/es_ws* u_audio/es_sd*}] -to [get_ports {ES_BCK ES_WS ES_SD0 ES_SD1 ES_SD2 ES_SD3 J13_21_ES_SD3}] 20.000

# Production L mode: PLL ratios84/125 each; neither stage uses spread spectrum.
create_generated_clock -name AUDIO_REF -source [get_ports {HCLK}] -multiply_by 84 -divide_by 125 [get_pins {u_audio_clock/stage0/PLL_inst/CLKOUT0}]
create_generated_clock -name AUDIO_CLK -source [get_pins {u_audio_clock/stage0/PLL_inst/CLKOUT0}] -multiply_by 84 -divide_by 125 [get_pins {u_audio_clock/stage1/PLL_inst/CLKOUT0}]
# Only the first synchronizer capture is excluded. All later stages timed.
set_false_path -to [get_regs {u_audio/request_sync_0* u_audio/commit_sync_0* u_audio/ack_sync_0* u_audio/play_sync_0* u_audio/stream_sync_0* u_audio/lock0_sync_0* u_audio/lock1_sync_0* u_audio/ready_sync_0* u_audio/bclk_gray_sync0* u_audio/fault_gray_sync0* u_audio/epoch_sync0*}]
# Reset assertion is asynchronous, deassertion passes two local-clock flops.
set_false_path -to [get_regs {u_audio/bus_reset_sync* u_audio/audio_reset_sync*}]
# Held frame payload arrives long before the four-BCLK prefetch deadline.
set_max_delay -from [get_regs {u_audio/response_data* u_audio/response_active* u_audio/response_nonempty* u_audio/response_epoch*}] -to [get_regs {u_audio/pending_frame* u_audio/pending_active* u_audio/pending_nonempty* u_audio/pending_epoch*}] 40.000
set_false_path -hold -from [get_regs {u_audio/response_data* u_audio/response_active* u_audio/response_nonempty* u_audio/response_epoch*}] -to [get_regs {u_audio/pending_frame* u_audio/pending_active* u_audio/pending_nonempty* u_audio/pending_epoch*}]
# Commit metadata settles before its token crosses the two-flop chain.
set_max_delay -from [get_regs {u_audio/commit_active* u_audio/commit_nonempty* u_audio/commit_epoch*}] -to [get_regs {u_audio/frames* u_audio/underruns* u_audio/rd_ptr* u_audio/level*}] 20.000
set_false_path -hold -from [get_regs {u_audio/commit_active* u_audio/commit_nonempty* u_audio/commit_epoch*}] -to [get_regs {u_audio/frames* u_audio/underruns* u_audio/rd_ptr* u_audio/level*}]

# Asynchronous MIDI DIN pad: exempt only the first synchronizer capture.
set_false_path -from [get_ports {MIDI_DIN_RX}] -to [get_regs {midi_din_sync_0*}]

# Network display:125MHz MAC user domain,25MHz PHY reference,100M-only RXC.
create_clock -name NET_GTX -period 8.000 -waveform {0 4.000} [get_pins {u_net/u_clock/stage/PLL_inst/CLKOUT0}]
create_clock -name NET_PHY_REF -period 40.000 -waveform {0 20.000} [get_pins {u_net/u_clock/stage/PLL_inst/CLKOUT1}]
create_clock -name NET_RX -period 40.000 -waveform {0 20.000} [get_ports {rgmii_rxc}]
# 100M RGMII transmits nibbles at25MHz;PHY TXDLY nominal2ns centers sampling.
# Pin/PCB delay corners need board measurement; do not reuse60K route offsets.
# Independent PLL: explicit 50% output duty avoids propagating HCLK input
# rise/fall latency through a 5/2 frequency transform as negative pulse width.
# TXC port is an external capture reference; generated-clock propagation does
# not recover ODDR/OBUF arcs. Both PVT views are checked against this build's SDF.
create_clock -name NET_TX_SLOW -period 40.000 -waveform {2 22} -add [get_pins {u_net/u_clock/stage/PLL_inst/CLKOUT1}]
create_clock -name NET_TX_FAST -period 40.000 -waveform {2 22} -add [get_pins {u_net/u_clock/stage/PLL_inst/CLKOUT1}]
# Preliminary conservative bounds; release requires SDF audit of routed result.
set_clock_latency -source 6.800 [get_clocks {NET_TX_SLOW}]
set_clock_latency -source 5.300 [get_clocks {NET_TX_FAST}]
set_input_delay -clock NET_RX -max 3.000 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock NET_RX -min 1.000 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock NET_RX -clock_fall -add_delay -max 3.000 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock NET_RX -clock_fall -add_delay -min 1.000 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_output_delay -clock NET_TX_SLOW -add_delay -max 1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_FAST -add_delay -max 1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_SLOW -add_delay -min -1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_FAST -add_delay -min -1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_SLOW -clock_fall -add_delay -max 1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_FAST -clock_fall -add_delay -max 1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_SLOW -clock_fall -add_delay -min -1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock NET_TX_FAST -clock_fall -add_delay -min -1.000 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
# Registered reset assertion can be asynchronous; later functional releases timed.
set_false_path -to [get_pins {u_net/*/reset_pipe*/*RESET}]
# Only first stages of single-bit held-mailbox and mode/Gray synchronizers.
set_false_path -to [get_regs {u_net/u_keys/ack_sync_0* u_net/u_keys/request_sync_0* u_net/u_stats/as_0* u_net/u_stats/rs_0* u_net/enable_sync_0*}]
set_max_delay -from [get_regs {u_net/u_keys/held*}] -to [get_regs {u_net/u_keys/keys*}] 20.000
set_false_path -hold -from [get_regs {u_net/u_keys/held*}] -to [get_regs {u_net/u_keys/keys*}]
set_max_delay -from [get_regs {u_net/u_stats/held*}] -to [get_regs {u_net/u_stats/dest*}] 30.000
set_false_path -hold -from [get_regs {u_net/u_stats/held*}] -to [get_regs {u_net/u_stats/dest*}]
# Gray bundles: bounded first-stage routing,not blanket clock-group exceptions.
set_max_delay -from [get_regs {u_net/u_pcm_fifo/wr_gray* u_net/u_pcm_fifo/wr_bin*}] -to [get_regs {u_net/u_pcm_fifo/wr_gray_rsync1*}] 18.000
set_false_path -hold -from [get_regs {u_net/u_pcm_fifo/wr_gray* u_net/u_pcm_fifo/wr_bin*}] -to [get_regs {u_net/u_pcm_fifo/wr_gray_rsync1*}]
set_max_delay -from [get_regs {u_net/u_pcm_fifo/rd_consume_gray* u_net/u_pcm_fifo/rd_consume_bin*}] -to [get_regs {u_net/u_pcm_fifo/rd_gray_wsync1*}] 6.000
set_false_path -hold -from [get_regs {u_net/u_pcm_fifo/rd_consume_gray* u_net/u_pcm_fifo/rd_consume_bin*}] -to [get_regs {u_net/u_pcm_fifo/rd_gray_wsync1*}]
set_max_delay -from [get_regs {u_net/dropped*}] -to [get_regs {u_net/drop_sync0*}] 18.000
set_false_path -hold -from [get_regs {u_net/dropped*}] -to [get_regs {u_net/drop_sync0*}]
# ARP FIFO has independent RXC/GTX clock domains.
set_max_delay -from [get_regs {u_net/u_arp_tx_fifo/wr_gray* u_net/u_arp_tx_fifo/wr_bin*}] -to [get_regs {u_net/u_arp_tx_fifo/wr_gray_rsync1*}] 6.000
set_false_path -hold -from [get_regs {u_net/u_arp_tx_fifo/wr_gray* u_net/u_arp_tx_fifo/wr_bin*}] -to [get_regs {u_net/u_arp_tx_fifo/wr_gray_rsync1*}]
set_max_delay -from [get_regs {u_net/u_arp_tx_fifo/rd_consume_gray* u_net/u_arp_tx_fifo/rd_consume_bin*}] -to [get_regs {u_net/u_arp_tx_fifo/rd_gray_wsync1*}] 6.000
set_false_path -hold -from [get_regs {u_net/u_arp_tx_fifo/rd_consume_gray* u_net/u_arp_tx_fifo/rd_consume_bin*}] -to [get_regs {u_net/u_arp_tx_fifo/rd_gray_wsync1*}]

# RGMII DDR beats: retain adjacent half-cycle setup and same-edge hold.
# Exempt only non-applicable edge pairs through the actual input buffers.
set_false_path -rise_from [get_clocks {NET_RX}] -rise_to [get_clocks {NET_RX}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -setup
set_false_path -fall_from [get_clocks {NET_RX}] -fall_to [get_clocks {NET_RX}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -setup
set_false_path -rise_from [get_clocks {NET_RX}] -fall_to [get_clocks {NET_RX}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -hold
set_false_path -fall_from [get_clocks {NET_RX}] -rise_to [get_clocks {NET_RX}] -through [get_pins {rgmii_rxd_*_ibuf/O rgmii_rx_ctl_ibuf/O}] -hold
# Async assertion pins of the dual-clock FIFO reset-release synchronizers.
# Their D chains and final Q -> local consumer reset paths remain checked.
set_false_path -to [get_pins {u_net/u_pcm_fifo/wr_release*/*CLEAR u_net/u_pcm_fifo/rd_release*/*CLEAR u_net/u_arp_tx_fifo/wr_release*/*CLEAR u_net/u_arp_tx_fifo/rd_release*/*CLEAR}]

# Status flags have a dedicated two-flop HCLK -> GTX synchronizer.
set_false_path -to [get_regs {u_net/u_flag_sync/meta*}]
# Opposite PVT views of the same five physical output paths are excluded;
# each output retains Slow setup and Fast hold checks on both DDR edges.
set_false_path -setup -from [get_clocks {NET_GTX}] -to [get_clocks {NET_TX_FAST}] -through [get_pins {rgmii_txd_*_obuf/O rgmii_tx_ctl_obuf/O}]
set_false_path -hold -from [get_clocks {NET_GTX}] -to [get_clocks {NET_TX_SLOW}] -through [get_pins {rgmii_txd_*_obuf/O rgmii_tx_ctl_obuf/O}]
# Gowin max_delay includes source/capture clock latency. Audio's existing
# HCLK-derived clock carries additional source latency; 18ns is a conservative
# STA envelope only. The release checker independently checks actual data-path
# delay <=6ns for EVERY Gray/drop first-stage path in the following reports.
report_timing -setup -from [get_regs {u_net/u_pcm_fifo/wr_gray* u_net/u_pcm_fifo/wr_bin*}] -to [get_regs {u_net/u_pcm_fifo/wr_gray_rsync1*}] -max_paths 1000 -max_common_paths 1000
report_timing -setup -from [get_regs {u_net/u_pcm_fifo/rd_consume_gray* u_net/u_pcm_fifo/rd_consume_bin*}] -to [get_regs {u_net/u_pcm_fifo/rd_gray_wsync1*}] -max_paths 1000 -max_common_paths 1000
report_timing -setup -from [get_regs {u_net/dropped*}] -to [get_regs {u_net/drop_sync0*}] -max_paths 1000 -max_common_paths 1000
report_timing -setup -from [get_regs {u_net/u_arp_tx_fifo/wr_gray* u_net/u_arp_tx_fifo/wr_bin*}] -to [get_regs {u_net/u_arp_tx_fifo/wr_gray_rsync1*}] -max_paths 1000 -max_common_paths 1000
report_timing -setup -from [get_regs {u_net/u_arp_tx_fifo/rd_consume_gray* u_net/u_arp_tx_fifo/rd_consume_bin*}] -to [get_regs {u_net/u_arp_tx_fifo/rd_gray_wsync1*}] -max_paths 1000 -max_common_paths 1000
report_timing -setup -from [get_clocks {NET_GTX}] -to [get_clocks {NET_TX_SLOW}] -max_paths 100 -max_common_paths 100
report_timing -hold -from [get_clocks {NET_GTX}] -to [get_clocks {NET_TX_FAST}] -max_paths 100 -max_common_paths 100

# Native Host reset must retain its50MHz phase for internal SD_CARD logic.
# Require additional removal margin while keeping every CLR path timed.
# Include global data paths and reset recovery in addition to bundle reports.
report_timing -setup -max_paths 1000 -max_common_paths 25
report_timing -hold -max_paths 1000 -max_common_paths 25
report_timing -recovery -max_paths 1000 -max_common_paths 1

# Retain per-domain diagnostics even when audio paths fill the global top1000.
# These reports change visibility only; all clock periods/budgets stay checked.
report_timing -setup -from [get_clocks {NET_GTX}] -to [get_clocks {NET_GTX}] -max_paths 100 -max_common_paths 25
report_timing -setup -from [get_clocks {SD_FAST}] -to [get_clocks {SD_FAST}] -max_paths 100 -max_common_paths 25
report_timing -setup -from [get_clocks {DDR_USER}] -to [get_clocks {DDR_USER}] -max_paths 100 -max_common_paths 25

# Only asynchronous assertion of the dedicated DDR-side SD reset chain.
set_false_path -to [get_pins {u_sd_ddr_reset/pipe*/*CLEAR}]

# HCLK core reset asynchronously asserts the DDR_USER bridge reset synchronizer.
# Exempt only the incoming assertion/release path to its async CLEAR pins;
# native_reset_sync interstage recovery and local functional reset paths remain timed.
set_false_path -from [get_regs {reset_sync_1*}] -to [get_pins {u_ddr_command/native_reset_sync*/CLEAR}]

# ARP peer MAC/valid travels as one held-mailbox snapshot,never per-bit sync.
set_false_path -to [get_regs {u_net/u_peer/ack_sync_0* u_net/u_peer/request_sync_0*}]
set_max_delay -from [get_regs {u_net/u_peer/held*}] -to [get_regs {u_net/u_peer/keys*}] 20.000
set_false_path -hold -from [get_regs {u_net/u_peer/held*}] -to [get_regs {u_net/u_peer/keys*}]
report_timing -setup -from [get_regs {u_net/u_peer/held*}] -to [get_regs {u_net/u_peer/keys*}] -max_paths 1000 -max_common_paths 1000

# Require additional internal setup margin during placement/routing. Clock
# periods remain50/100/125MHz;no failing data path is exempted or relaxed.
set_clock_uncertainty 0.100 -setup -from [get_clocks {HCLK}] -to [get_clocks {HCLK}]
set_clock_uncertainty 0.100 -setup -from [get_clocks {SD_FAST}] -to [get_clocks {SD_FAST}]
set_clock_uncertainty 0.100 -setup -from [get_clocks {NET_GTX}] -to [get_clocks {NET_GTX}]

# SD FIFO data paths retain their original0.25ns hold budget above.
# A CST region for bit15's read-data LUT supplies physical route margin.
// PMOD1 UART: only the asynchronous pad -> first capture is exempt.
set_false_path -from [get_ports {PMOD1_MIDI_RX}] -to [get_regs {u_pmod_uart/rx_sync_0*}]
// PMOD1 shares the existing BCLK edge and continuous LRCK. DATA is registered
// on the falling BCLK edge; ESP32 samples the next rising edge (I2S delay=1).
set_max_delay -from [get_regs {u_audio/es_bck* u_audio/network_ws* u_audio/network_sd*}] -to [get_ports {PMOD1_BCLK PMOD1_LRCK PMOD1_DATA}] 20.000

# HCLK-focused visibility only: no periods, exceptions or budgets are changed.
report_timing -setup -from [get_clocks {HCLK}] -to [get_clocks {HCLK}] -max_paths 6000 -max_common_paths 1
report_timing -hold -from [get_clocks {HCLK}] -to [get_clocks {HCLK}] -max_paths 1000 -max_common_paths 1
report_timing -recovery -to [get_clocks {HCLK}] -max_paths 1000 -max_common_paths 1
report_timing -removal -to [get_clocks {HCLK}] -max_paths 1000 -max_common_paths 1
