module net_display_top #(parameter integer PCM_GAIN=4)(
 input sys_clk,input resetn,input audio_clk,input [1:0] audio_locked,
 input es_bck,input es_ws,input es_sd,
 input pclk,input psel,input penable,input pwrite,input [7:0] paddr,
 input [31:0] pwdata,input [3:0] pstrb,
 output [31:0] prdata,output pready,output pslverr,
 input rgmii_rxc,input rgmii_rx_ctl,input [3:0] rgmii_rxd,
 output rgmii_txc,output rgmii_tx_ctl,output [3:0] rgmii_txd,
 output phy_rst_n,output phy_ref_clk,output phy_mdc,inout phy_mdio);
localparam [47:0] LOCAL_MAC=48'h020000000138;
localparam [31:0] LOCAL_IP=32'hc0a8018a;
localparam [31:0] PEER_IP=32'hc0a8013c;
wire clk_eth125,clock_lock;
net_clock u_clock(.ref_clk(sys_clk),.resetn(resetn),.clk125(clk_eth125),.clk25(phy_ref_clk),.locked(clock_lock));
wire clock_arst_n=resetn && clock_lock;
reg [16:0] lock_count=0;reg clock_ready=0;
always @(posedge sys_clk or negedge clock_arst_n)begin
 if(!clock_arst_n)begin lock_count<=0;clock_ready<=0;end
 else if(!clock_ready)begin
  if(lock_count==99999)clock_ready<=1;else lock_count<=lock_count+1'b1;
 end
end
    wire [4:0] miim_phyad, miim_regad;
    wire [15:0] miim_wrdata, miim_rddata;
    wire miim_wren, miim_rden, miim_rdvalid, miim_busy;
    wire speed1000, speed10, duplex_status, link_up, phy_ready;
    // MAC management, GTX, and PHY control share 125 MHz and one local reset.
    // Timer durations are retained through the PHY controller CLK_HZ parameter.
    wire mac_cfg_reset;
    reset_sync u_mac_cfg_reset(.clk(clk_eth125),
        .async_reset(!clock_ready),.reset(mac_cfg_reset));
    rtl8211f_control #(.CLK_HZ(125000000)) u_phy_control(
        .sys_clk50(clk_eth125),.arst_n(!mac_cfg_reset),
        .phy_rst_n(phy_rst_n),.miim_phyad(miim_phyad),.miim_regad(miim_regad),
        .miim_wrdata(miim_wrdata),.miim_wren(miim_wren),.miim_rden(miim_rden),
        .miim_rddata(miim_rddata),.miim_rddata_valid(miim_rdvalid),.miim_busy(miim_busy),
        .speedis1000(speed1000),.speedis10(speed10),.duplex_status(duplex_status),
        .link_up(link_up),.ready(phy_ready));
    // Both MAC halves are fixed at100M. The PHY guard holds application state
    // and RX MAC reset until negotiation confirms exactly100M full duplex.
    wire net_arst_n;
    wire mac_rx_clk, mac_tx_clk, mac_rx_valid, mac_rx_last, mac_rx_error;
    wire [7:0] mac_rx_data, mac_tx_data;
    wire mac_tx_valid, mac_tx_last, mac_tx_ready;
    wire mdio_out, mdio_oen, mdio_out_tx, mdio_oen_tx;
    wire [15:0] miim_rddata_rx;
    wire miim_rdvalid_rx, miim_busy_rx, mdc_rx;
    wire mac_rx_cfg_reset;
    // The encrypted MAC has one reset input for both internal datapaths.
    // Separate RX and TX/MIIM instances let synthesis prune the unused half
    // of each, while each retained half receives reset in its own clock domain.
    reset_sync u_mac_rx_cfg_reset(.clk(rgmii_rxc),
        .async_reset(!net_arst_n),.reset(mac_rx_cfg_reset));
    assign phy_mdio = !mdio_oen_tx ? mdio_out_tx : 1'bz;

    // Receive-only MAC: RX release is synchronized to the physical RGMII RXC.
    Triple_Speed_Ethernet_MAC_Top u_mac(
        .rstn(!mac_rx_cfg_reset),.clk(clk_eth125),.gtx_clk(clk_eth125),
        .rgmii_rxc(rgmii_rxc),.rgmii_rx_ctl(rgmii_rx_ctl),.rgmii_rxd(rgmii_rxd),
        .rgmii_txc(),.rgmii_tx_ctl(),.rgmii_txd(),
        .speedis1000(1'b0),.speedis10(1'b0),.duplex_status(1'b0),
        .rx_mac_clk(mac_rx_clk),.rx_mac_valid(mac_rx_valid),.rx_mac_data(mac_rx_data),
        .rx_mac_last(mac_rx_last),.rx_mac_error(mac_rx_error),
        .rx_statistics_valid(),.rx_statistics_vector(),
        .tx_mac_clk(),.tx_mac_valid(1'b0),.tx_mac_data(8'd0),
        .tx_mac_last(1'b0),.tx_mac_error(1'b0),.tx_mac_ready(),
        .tx_collision(),.tx_retransmit(),.tx_statistics_valid(),.tx_statistics_vector(),
        .rx_fcs_fwd_ena(1'b0),.rx_jumbo_ena(1'b0),.rx_pause_req(),.rx_pause_val(),
        .tx_fcs_fwd_ena(1'b0),.tx_ifg_delay_ena(1'b0),.tx_ifg_delay(8'd0),
        .tx_pause_req(1'b0),.tx_pause_val(16'd0),.tx_pause_source_addr(LOCAL_MAC),
        .miim_phyad(5'd0),.miim_regad(5'd0),.miim_wrdata(16'd0),
        .miim_wren(1'b0),.miim_rden(1'b0),.miim_rddata(miim_rddata_rx),
        .miim_rddata_valid(miim_rdvalid_rx),.miim_busy(miim_busy_rx),
        .mdc(mdc_rx),.mdio_in(phy_mdio),.mdio_out(mdio_out),.mdio_oen(mdio_oen));

    // TX/MIIM-only MAC: management and transmit remain in the GTX domain.
    Triple_Speed_Ethernet_MAC_Top u_mac_tx(
        .rstn(!mac_cfg_reset),.clk(clk_eth125),.gtx_clk(clk_eth125),
        .rgmii_rxc(1'b0),.rgmii_rx_ctl(1'b0),.rgmii_rxd(4'd0),
        .rgmii_txc(rgmii_txc),.rgmii_tx_ctl(rgmii_tx_ctl),.rgmii_txd(rgmii_txd),
        .speedis1000(1'b0),.speedis10(1'b0),.duplex_status(1'b0),
        .rx_mac_clk(),.rx_mac_valid(),.rx_mac_data(),.rx_mac_last(),.rx_mac_error(),
        .rx_statistics_valid(),.rx_statistics_vector(),
        .tx_mac_clk(mac_tx_clk),.tx_mac_valid(mac_tx_valid),.tx_mac_data(mac_tx_data),
        .tx_mac_last(mac_tx_last),.tx_mac_error(1'b0),.tx_mac_ready(mac_tx_ready),
        .tx_collision(),.tx_retransmit(),.tx_statistics_valid(),.tx_statistics_vector(),
        .rx_fcs_fwd_ena(1'b0),.rx_jumbo_ena(1'b0),.rx_pause_req(),.rx_pause_val(),
        .tx_fcs_fwd_ena(1'b0),.tx_ifg_delay_ena(1'b0),.tx_ifg_delay(8'd0),
        .tx_pause_req(1'b0),.tx_pause_val(16'd0),.tx_pause_source_addr(LOCAL_MAC),
        .miim_phyad(miim_phyad),.miim_regad(miim_regad),.miim_wrdata(miim_wrdata),
        .miim_wren(miim_wren),.miim_rden(miim_rden),.miim_rddata(miim_rddata),
        .miim_rddata_valid(miim_rdvalid),.miim_busy(miim_busy),
        .mdc(phy_mdc),.mdio_in(phy_mdio),.mdio_out(mdio_out_tx),.mdio_oen(mdio_oen_tx));

    // The application accepts only the requested 100M full-duplex mode.
    // A stale/unexpected PHY mode keeps packet state and queued PCM in reset.
    wire phy_speed100_valid;
    phy_status_guard u_phy_guard(.clk(clk_eth125),.reset(mac_cfg_reset),.ready(phy_ready),
      .rdvalid(miim_rdvalid),.regad(miim_regad),.rddata(miim_rddata),.speed100_valid(phy_speed100_valid));
    assign net_arst_n = clock_ready & phy_ready & phy_speed100_valid & link_up & !duplex_status &
                      !speed1000 & !speed10;
    wire rx_reset;
    reset_sync u_eth_rx_reset(.clk(mac_rx_clk),.async_reset(!net_arst_n),.reset(rx_reset));
    wire [7:0] arp_data;
    wire arp_valid, arp_last, arp_ready;
    wire [8:0] arp_tx_word;
    wire arp_fifo_valid, arp_fifo_ready, tx_reset;
    wire [47:0] peer_mac_rx;
    wire peer_valid_rx,peer_commit_rx;
    wire [95:0] peer_snapshot;
    wire peer_valid_tx=peer_snapshot[48];
    net_key_mailbox u_peer(.sclk(mac_rx_clk),.dclk(mac_tx_clk),.resetn(net_arst_n),
      .staging({47'd0,peer_valid_rx,peer_mac_rx}),.commit(peer_commit_rx),.keys(peer_snapshot));
    arp_reply #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.RESOLVE(1),.PEER_IP(PEER_IP)) u_arp(
        .clk(mac_rx_clk),.rst_n(!rx_reset),.rx_data(mac_rx_data),
        .rx_valid(mac_rx_valid),.rx_last(mac_rx_last),.rx_error(mac_rx_error),
        .tx_data(arp_data),.tx_valid(arp_valid),.tx_last(arp_last),.tx_ready(arp_ready),
        .peer_mac(peer_mac_rx),.peer_valid(peer_valid_rx),.peer_commit(peer_commit_rx));
    stream_async_fifo #(.ADDR_BITS(7),.DATA_WIDTH(9)) u_arp_tx_fifo(
        .wr_clk(mac_rx_clk),.rd_clk(mac_tx_clk),.arst_n(net_arst_n),
        .s_data({arp_last,arp_data}),.s_valid(arp_valid),.s_ready(arp_ready),
        .m_data(arp_tx_word),.m_valid(arp_fifo_valid),.m_ready(arp_fifo_ready));
    reset_sync u_eth_tx_reset(.clk(mac_tx_clk),.async_reset(!net_arst_n),.reset(tx_reset));
    // TSE requires valid to stay asserted for an entire frame. Its TX clock
    // stays at125 MHz even when PHY RX runs at25/2.5 MHz, so stage a complete
    // reply before transmission to prevent FIFO underflow inside an ARP frame.
    wire [7:0] arp_frame_data, pcm_tx_data;
    wire arp_frame_valid, arp_frame_last, arp_frame_ready, pcm_tx_valid, pcm_tx_last, pcm_tx_ready;
    pcm_frame_buffer #(.MAX_FRAME_BYTES(64)) u_arp_tx_frame(.clk(mac_tx_clk),.rst_n(!tx_reset),.abort_frame(1'b0),
        .s_data(arp_tx_word),.s_valid(arp_fifo_valid),.s_ready(arp_fifo_ready),
        .tx_data(arp_frame_data),.tx_valid(arp_frame_valid),.tx_last(arp_frame_last),.tx_ready(arp_frame_ready));
    mac_tx_arbiter u_tx_arbiter(.clk(mac_tx_clk),.rst_n(!tx_reset),
        .arp_data(arp_frame_data),.arp_valid(arp_frame_valid),.arp_last(arp_frame_last),.arp_ready(arp_frame_ready),
        .mon_data(pcm_tx_data),.mon_valid(pcm_tx_valid),.mon_last(pcm_tx_last),.mon_ready(pcm_tx_ready),
        .tx_data(mac_tx_data),.tx_valid(mac_tx_valid),.tx_last(mac_tx_last),.tx_ready(mac_tx_ready));


wire enabled;wire [95:0] staging,keys;wire key_commit;
wire [127:0] apb_stats;
apb_net_display u_regs(.pclk(pclk),.resetn(resetn),.psel(psel),.penable(penable),.pwrite(pwrite),
 .paddr(paddr),.pwdata(pwdata),.pstrb(pstrb),.prdata(prdata),.pready(pready),.pslverr(pslverr),
 .enabled(enabled),.staging(staging),.commit(key_commit),
 .status(apb_stats[31:0]),.packets(apb_stats[63:32]),.drops(apb_stats[95:64]),.aborted(apb_stats[127:96]));
net_key_mailbox u_keys(.sclk(pclk),.dclk(mac_tx_clk),.resetn(resetn && clock_ready),
 .staging(staging),.commit(key_commit),.keys(keys));
(* async_reg="true" *) reg [1:0] enable_sync;
always @(posedge mac_tx_clk or posedge mac_cfg_reset)begin
 if(mac_cfg_reset)enable_sync<=0;else enable_sync<={enable_sync[0],enabled};
end
wire stream_resetn=net_arst_n && enable_sync[1] && (&audio_locked);
wire tap_reset,stream_audio_reset,stream_tx_reset;
reset_sync u_tap_reset(.clk(audio_clk),.async_reset(!resetn || !(&audio_locked)),.reset(tap_reset));
reset_sync u_stream_audio_reset(.clk(audio_clk),.async_reset(!stream_resetn),.reset(stream_audio_reset));
reset_sync u_stream_tx_reset(.clk(mac_tx_clk),.async_reset(!stream_resetn),.reset(stream_tx_reset));
wire [31:0] tapped_pcm;wire tapped_valid;
i2s_pcm_tap #(.GAIN(PCM_GAIN)) u_tap(.clk(audio_clk),.resetn(!tap_reset),
 .bck(es_bck),.ws(es_ws),.sd(es_sd),.pcm(tapped_pcm),.valid(tapped_valid));
wire pcm_fifo_space,pcm_fifo_valid,pcm_fifo_ready,packet_idle;wire [32:0] fifo_pcm;
wire [9:0] pcm_occupancy;
reg gap_pending;reg [31:0] dropped,dropped_gray;
wire [31:0] next_dropped=dropped+1'b1;
always @(posedge audio_clk or posedge stream_audio_reset)begin
 if(stream_audio_reset)begin gap_pending<=0;dropped<=0;dropped_gray<=0;end
 else if(tapped_valid)begin
  if(pcm_fifo_space)gap_pending<=0;
  else begin gap_pending<=1;dropped<=next_dropped;dropped_gray<=(next_dropped>>1)^next_dropped;end
 end
end
stream_async_fifo #(.ADDR_BITS(9),.DATA_WIDTH(33)) u_pcm_fifo(
 .wr_clk(audio_clk),.rd_clk(mac_tx_clk),.arst_n(stream_resetn),
 .s_data({gap_pending,tapped_pcm}),.s_valid(tapped_valid),.s_ready(pcm_fifo_space),
 // While ARP is unresolved, discard queued samples only between packets.
 // Do not reset packet/frame buffers on cache expiry: an in-flight Ethernet
 // frame must finish,otherwise the MAC arbiter could be stranded mid-frame.
 .m_data(fifo_pcm),.m_valid(pcm_fifo_valid),.m_ready(pcm_fifo_ready || (!peer_valid_tx && packet_idle)),.rd_occupancy(pcm_occupancy));
wire [7:0] packet_data;wire packet_valid,packet_last,packet_ready,packet_abort;
wire [31:0] packets,aborted;
pcm1_packet_tx #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.DEST_IP(PEER_IP),.DYNAMIC_DEST(1)) u_packet(.clk(mac_tx_clk),.resetn(!stream_tx_reset),.keys(keys),
 .peer_mac(peer_snapshot[47:0]),.peer_valid(peer_valid_tx),
 .pcm(fifo_pcm),.pcm_valid(pcm_fifo_valid),.pcm_ready(pcm_fifo_ready),.occupancy(pcm_occupancy),
 .data(packet_data),.valid(packet_valid),.last(packet_last),.ready(packet_ready),.abort_frame(packet_abort),
 .packets(packets),.aborted(aborted),.idle(packet_idle));
pcm_frame_buffer u_pcm_frame(.clk(mac_tx_clk),.rst_n(!stream_tx_reset),.abort_frame(packet_abort),
 .s_data({packet_last,packet_data}),.s_valid(packet_valid),.s_ready(packet_ready),
 .tx_data(pcm_tx_data),.tx_valid(pcm_tx_valid),.tx_last(pcm_tx_last),.tx_ready(pcm_tx_ready));
(* async_reg="true" *) reg [31:0] drop_sync0,drop_sync1;
always @(posedge mac_tx_clk or posedge mac_cfg_reset)begin
 if(mac_cfg_reset)begin drop_sync0<=0;drop_sync1<=0;end
 else begin drop_sync0<=dropped_gray;drop_sync1<=drop_sync0;end
end
wire [31:0] dropped_binary;
gray_count_decode u_drop_decode(.clk(mac_tx_clk),.reset(mac_cfg_reset),
 .gray(drop_sync1),.binary(dropped_binary));
wire [1:0] flags_local;
net_flags_sync u_flag_sync(.clk(mac_tx_clk),.reset(mac_cfg_reset),
 .source({(&audio_locked),clock_ready}),.bits(flags_local));
wire [31:0] flags={23'd0,peer_valid_tx,pcm_tx_valid,flags_local[1],enable_sync[1],
 (phy_speed100_valid && !speed1000 && !speed10),!duplex_status,
 (phy_speed100_valid && link_up),phy_ready,flags_local[0]};
net_status_cdc u_stats(.sclk(mac_tx_clk),.dclk(pclk),.resetn(resetn && clock_ready),
 .source({aborted,dropped_binary,packets,flags}),.dest(apb_stats));
endmodule
