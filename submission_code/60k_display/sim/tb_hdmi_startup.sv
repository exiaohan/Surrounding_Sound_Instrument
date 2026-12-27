`timescale 1ns/1ps
module tb_hdmi_startup;
 reg sys_clk=0,sys_rst_n=0,gsr_i=0;
 GSR GSR(.GSRI(gsr_i));
 wire led0,led1,led2,led3,hpd_en;
 wire tmds_clk_p_0,tmds_clk_n_0;
 wire [2:0] tmds_d_p_0,tmds_d_n_0;
 wire rgmii_txc,rgmii_tx_ctl,phy_rst_n,phy_ref_clk,phy_mdc;
 wire [3:0] rgmii_txd;
 reg rgmii_rxc=0,rgmii_rx_ctl=0,rgmii_rx_clock_enable=0;
 reg [3:0] rgmii_rxd=0;
 tri1 phy_mdio;
 integer n;
 always #10 sys_clk=~sys_clk;
 // A separately gated 125 MHz RXC lets the test hold the MAC RX reset while
 // GTX/MIIM continues, then count exactly three local receive-clock edges.
 always #4 begin
  if(rgmii_rx_clock_enable) rgmii_rxc=~rgmii_rxc;
  else rgmii_rxc=0;
 end

 task run_rx_edges(input integer edge_count);
  integer edge_index;
  begin
   rgmii_rx_clock_enable=1;
   for(edge_index=0;edge_index<edge_count;edge_index=edge_index+1)
    @(posedge rgmii_rxc);
   @(negedge rgmii_rxc);
   rgmii_rx_clock_enable=0;
   #0.001;
  end
 endtask
 task check_bad_phy_mode(input reg bad_1000, input reg bad_10, input reg bad_duplex,
                         input [8*20-1:0] mode_name);
  begin
   force dut.speed1000=bad_1000;
   force dut.speed10=bad_10;
   force dut.duplex_status=bad_duplex;
   #0.001;
   if(dut.net_arst_n!==1'b0 || dut.rx_reset!==1'b1 || dut.u_pcm_ingress.rst_n!==1'b0 ||
      dut.u_pcm_fifo.arst_n!==1'b0)
    $fatal(1,"%0s PHY mode did not assert application receive/FIFO resets",mode_name);
   if(dut.playout_reset!==1'b0 || dut.u_playout.rst_n!==1'b1)
    $fatal(1,"PHY mode change incorrectly reset the HDMI-cadence playout block");
   $display("PHY_MODE_REJECT_PASS %0s asserts RX and queued-PCM reset; display playout reset remains clock_ready-controlled",mode_name);
   release dut.speed1000;
   release dut.speed10;
   release dut.duplex_status;
   #0.001;
   if(dut.net_arst_n!==1'b1 || dut.rx_reset!==1'b1)
    $fatal(1,"100M full-duplex recovery did not release async assertion / hold synchronized RX reset");
   run_rx_edges(1);
   if(dut.rx_reset!==1'b1) $fatal(1,"100M recovery released RX reset after edge 1");
   run_rx_edges(1);
   if(dut.rx_reset!==1'b1) $fatal(1,"100M recovery released RX reset after edge 2");
   run_rx_edges(1);
   if(dut.rx_reset!==1'b0 || dut.u_pcm_ingress.rst_n!==1'b1 || dut.u_pcm_fifo.arst_n!==1'b1)
    $fatal(1,"100M recovery did not release RX/FIFO path on edge 3");
   $display("PHY_MODE_RECOVERY_PASS %0s restores RX/FIFO after exactly three rgmii_rxc edges",mode_name);
  end
 endtask
 // This is a clock/display/PHY-startup test. Keep all DDR-backed engines
 // disabled so the test does not need the generated controller IP or claim
 // to validate DDR transport.
 ethernet_hdmi_top #(.USE_DDR_BITMAP(0)) dut(
  .sys_clk(sys_clk),.sys_rst_n(sys_rst_n),.LED0(led0),.LED1(led1),.LED2(led2),.LED3(led3),
  .hpd_en(hpd_en),.tmds_clk_p_0(tmds_clk_p_0),.tmds_clk_n_0(tmds_clk_n_0),
  .tmds_d_p_0(tmds_d_p_0),.tmds_d_n_0(tmds_d_n_0),.rgmii_rxc(rgmii_rxc),
  .rgmii_rx_ctl(rgmii_rx_ctl),.rgmii_rxd(rgmii_rxd),.rgmii_txc(rgmii_txc),
  .rgmii_tx_ctl(rgmii_tx_ctl),.rgmii_txd(rgmii_txd),.phy_rst_n(phy_rst_n),
  .phy_ref_clk(phy_ref_clk),.phy_mdc(phy_mdc),.phy_mdio(phy_mdio));
 initial begin
  #50 gsr_i=1;
  #50;
  if(hpd_en!==1'b1) $fatal(1,"HPD/HDMI enable must be high during external reset");
  if(dut.clock_ready!==1'b0) $fatal(1,"clock_ready must remain low during external reset");
  sys_rst_n=1;
  wait(dut.video_lock===1'b1);
  #0.001;
  if(hpd_en!==1'b1 || dut.clock_ready!==1'b0) $fatal(1,"HPD/clock_ready invalid at PLL lock assertion");
  // A short LOCK dropout halfway through the qualification window must clear progress immediately.
  wait(dut.lock_count==17'd50000);
  force dut.video_lock=1'b0;
  #0.001;
  if(dut.clock_ready!==1'b0 || dut.lock_count!==17'd0 || dut.video_reset!==1'b1)
    $fatal(1,"LOCK loss did not asynchronously clear startup state/reset video");
  if(hpd_en!==1'b1) $fatal(1,"HPD must stay enabled through LOCK loss");
  release dut.video_lock;
  if(dut.video_lock!==1'b1) $fatal(1,"PLL model did not restore LOCK after force release");
  wait(dut.lock_count==17'd1);
  for(n=1;n<99999;n=n+1) begin
   @(posedge sys_clk); #0.001;
   if(dut.clock_ready!==1'b0) $fatal(1,"clock_ready asserted before 100000 stable sys_clk edges at n=%0d",n);
   if(dut.lock_count!==n+1) $fatal(1,"lock_count discontinuity at n=%0d count=%0d",n,dut.lock_count);
  end
  if(dut.lock_count!==17'd99999 || dut.clock_ready!==1'b0) $fatal(1,"qualification counter did not reach 99999 with ready low");
  @(posedge sys_clk); #0.001;
  if(dut.clock_ready!==1'b1 || led1!==1'b0 || dut.video_reset!==1'b0)
   $fatal(1,"clock_ready did not assert after 100000 stable edges / release video");
  $display("STARTUP_PASS qualified LOCK for exactly 100000 sys_clk edges (2.000 ms at 50 MHz)");
  if(dut.mac_cfg_reset!==1'b1 || dut.u_mac_tx.rstn!==1'b0 ||
     dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"MAC TX/RX reset released before their local clocks started");
  repeat(2) begin
   @(posedge dut.clk_eth125); #0.001;
   if(dut.mac_cfg_reset!==1'b1 || dut.u_mac_tx.rstn!==1'b0 ||
      dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
    $fatal(1,"TX or stalled-RXC RX reset released before the third GTX edge");
  end
  @(posedge dut.clk_eth125); #0.001;
  if(dut.mac_cfg_reset!==1'b0 || dut.u_mac_tx.rstn!==1'b1 ||
     dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"GTX reset did not release independently while RXC was stopped");
  $display("MAC_TX_RESET_PASS TX/MIIM active-low reset releases after three GTX rising edges while RXC is stopped");
  run_rx_edges(1);
  if(dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"RX reset released on its first rgmii_rxc rising edge");
  run_rx_edges(1);
  if(dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"RX reset released on its second rgmii_rxc rising edge");
  run_rx_edges(1);
  if(dut.mac_rx_cfg_reset!==1'b0 || dut.u_mac.rstn!==1'b1)
   $fatal(1,"RX reset did not release on its third rgmii_rxc rising edge");
  $display("MAC_RX_RESET_PASS RX active-low reset releases after exactly three rgmii_rxc edges");
  // Link the application receive path only for full-duplex 100M. PHY status
  // outputs are held low by the deterministic startup stub, so force the
  // reported mode here while preserving the real top-level reset logic.
  force dut.phy_ready=1'b1;
  force dut.link_up=1'b1;
  force dut.speed1000=1'b0;
  force dut.speed10=1'b0;
  force dut.duplex_status=1'b0;
  #0.001;
  if(dut.net_arst_n!==1'b1 || dut.rx_reset!==1'b1)
   $fatal(1,"valid 100M full-duplex mode did not permit receive reset recovery");
  run_rx_edges(1);
  if(dut.rx_reset!==1'b1) $fatal(1,"initial 100M mode released RX reset after edge 1");
  run_rx_edges(1);
  if(dut.rx_reset!==1'b1) $fatal(1,"initial 100M mode released RX reset after edge 2");
  run_rx_edges(1);
  if(dut.rx_reset!==1'b0 || dut.u_pcm_ingress.rst_n!==1'b1 || dut.u_pcm_fifo.arst_n!==1'b1)
   $fatal(1,"valid 100M full-duplex mode did not release application RX/FIFO after edge 3");
  $display("PHY_100M_ENABLE_PASS full-duplex 100M releases application RX/FIFO after three RX edges");
  check_bad_phy_mode(1'b1,1'b0,1'b0,"1000M");
  check_bad_phy_mode(1'b0,1'b1,1'b0,"10M");
  check_bad_phy_mode(1'b0,1'b0,1'b1,"half-duplex");
  release dut.phy_ready;
  release dut.link_up;
  $display("PHY_100M_ONLY_PASS only linked full-duplex 100M mode enables application receive path");
  // Exercise the real status publisher and CDC with FIFO levels using bit 12.
  // Expanding the FIFO must not shift MON1 flags into the occupancy field.
  // The startup PHY stub normally keeps the link down; enable it for MON1.
  force dut.phy_ready=1'b1;
  force dut.link_up=1'b1;
  force dut.pcm_level=13'd4096;
  force dut.playout_underrun_count=32'h12345678;
  force dut.stream_active=1'b1;
  force dut.dbg_pcm_overflow=1'b1;
  force dut.dbg_fft_wdog_raw=1'b1;
  wait(dut.sys_stats_tx[31:0]===32'h12345678);
  #0.001;
  if(dut.sys_stats_tx[47:32]!==16'd4096 || dut.sys_stats_tx[55:48]!==8'h1d ||
     dut.u_monitor.status_flags!==8'h1f)
    $fatal(1,"13-bit full FIFO occupancy corrupted the coherent MON1 flags/counter");
  force dut.pcm_level=13'd4095;
  force dut.stream_active=1'b0;
  force dut.dbg_pcm_overflow=1'b0;
  force dut.dbg_fft_wdog_raw=1'b0;
  wait(dut.sys_stats_tx[47:32]===16'd4095);
  #0.001;
  if(dut.sys_stats_tx[55:48]!==8'h04 || dut.u_monitor.status_flags!==8'h06)
    $fatal(1,"FIFO occupancy or stale debug flags corrupted the next MON1 snapshot");
  release dut.pcm_level;
  release dut.playout_underrun_count;
  release dut.stream_active;
  release dut.dbg_pcm_overflow;
  release dut.dbg_fft_wdog_raw;
  release dut.phy_ready;
  release dut.link_up;
  $display("MON1_STATUS_PASS coherent counters, 4096/4095 FIFO levels and independent status flags");
  force dut.video_lock=1'b0;
  #0.001;
  if(dut.clock_ready!==1'b0 || dut.lock_count!==17'd0 || dut.video_reset!==1'b1)
   $fatal(1,"post-start LOCK loss did not asynchronously clear ready/video reset");
  if(dut.mac_cfg_reset!==1'b1 || dut.u_mac_tx.rstn!==1'b0 ||
     dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"LOCK loss did not asynchronously assert both MAC resets while RXC was stopped");
  if(hpd_en!==1'b1) $fatal(1,"HPD/enable dropped after post-start LOCK loss");
  $display("LOSS_ASSERT_PASS LOCK loss immediately asserts both GTX and stalled-RXC MAC resets; HPD remains enabled");
  release dut.video_lock;
  if(dut.video_lock!==1'b1) $fatal(1,"PLL model did not restore LOCK after post-start loss");
  wait(dut.clock_ready===1'b1);
  #0.001;
  if(dut.mac_cfg_reset!==1'b1 || dut.u_mac_tx.rstn!==1'b0 ||
     dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"resets did not remain asserted at the beginning of post-loss release");
  repeat(2) begin
   @(posedge dut.clk_eth125); #0.001;
   if(dut.mac_cfg_reset!==1'b1 || dut.u_mac_tx.rstn!==1'b0 ||
      dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
    $fatal(1,"post-loss GTX/RX reset released before its third local edge");
  end
  @(posedge dut.clk_eth125); #0.001;
  if(dut.mac_cfg_reset!==1'b0 || dut.u_mac_tx.rstn!==1'b1 ||
     dut.mac_rx_cfg_reset!==1'b1 || dut.u_mac.rstn!==1'b0)
   $fatal(1,"post-loss GTX reset did not release independently of stopped RXC");
  run_rx_edges(1);
  if(dut.u_mac.rstn!==1'b0) $fatal(1,"post-loss RX reset released on RX edge 1");
  run_rx_edges(1);
  if(dut.u_mac.rstn!==1'b0) $fatal(1,"post-loss RX reset released on RX edge 2");
  run_rx_edges(1);
  if(dut.mac_rx_cfg_reset!==1'b0 || dut.u_mac.rstn!==1'b1)
   $fatal(1,"post-loss RX reset did not release on RX edge 3");
  $display("LOCK_RECOVERY_PASS GTX releases after its three edges; RX waits independently for three rgmii_rxc edges");
  sys_rst_n=0;
  #0.001;
  if(hpd_en!==1'b1 || dut.clock_ready!==1'b0) $fatal(1,"external reset changed HPD or failed ready clear");
  $display("HPD_PASS enable remains high during reset, unstable LOCK, and LOCK loss");
  $display("TB_HDMI_STARTUP_PASS");
  $finish;
 end
 initial begin #10000000; $fatal(1,"startup simulation timeout"); end
endmodule
