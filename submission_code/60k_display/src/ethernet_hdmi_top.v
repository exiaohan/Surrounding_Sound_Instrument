// Tang Mega NEO Dock 31004, GW5AT-LV60PG484AC1/I0 (revision B).
// Validated PCM1 UDP frames drive the original HDMI spectrum/scope/keyboard.
// No CPU, sound synthesizer, DAC or reverb is included in this target.
module ethernet_hdmi_top #(
    parameter [47:0] LOCAL_MAC = 48'h020000000060,
    parameter [31:0] LOCAL_IP = 32'hc0a8013c,
    parameter [15:0] PCM_PORT = 16'd5004,
    parameter integer USE_DDR_BITMAP = 1,
    // Share the FFT arithmetic and store lookup tables in BSRAM.
    // Keep audio samples on chip so FFT capture never waits for DDR.
    // Fixed configuration: the vendor FFT and the DDR FFT sample store are
    // not instantiated; these two values are the only supported ones.
    parameter integer USE_COMPACT_FFT = 1,
    parameter integer USE_DDR_FFT_SAMPLES = 0,
    parameter integer USE_LOGIC_FFT_TABLES = 0
) (
    input wire sys_clk, input wire sys_rst_n,
    output wire LED0, LED1, LED2, LED3,
    output wire hpd_en,
    output wire tmds_clk_p_0, tmds_clk_n_0,
    output wire [2:0] tmds_d_p_0, tmds_d_n_0,
    input wire rgmii_rxc, rgmii_rx_ctl,
    input wire [3:0] rgmii_rxd,
    output wire rgmii_txc, rgmii_tx_ctl,
    output wire [3:0] rgmii_txd,
    output wire phy_rst_n, phy_ref_clk, phy_mdc,
    inout wire phy_mdio,
    output wire [14:0] ddr_addr,
    output wire [2:0] ddr_bank,
    output wire ddr_cs, ddr_ras, ddr_cas, ddr_we,
    output wire ddr_ck, ddr_ck_n, ddr_cke, ddr_odt, ddr_reset_n,
    output wire [1:0] ddr_dm,
    inout wire [15:0] ddr_dq,
    inout wire [1:0] ddr_dqs, ddr_dqs_n
);
    wire clk_pixel, clk_serial, clk_dsp, clk_eth125, clk_reset_phase;
    wire video_lock;
    Gowin_PLL u_pll_video(.clkin(sys_clk),.clkout0(clk_pixel),.clkout1(clk_serial),
        .clkout2(clk_dsp),.clkout3(clk_eth125),.clkout4(phy_ref_clk),
        .clkout5(clk_reset_phase),.lock(video_lock));

    wire ddr_req_valid, ddr_req_ready, ddr_req_write, ddr_rsp_valid;
    wire [27:0] ddr_req_addr;
    wire [127:0] ddr_req_wdata, ddr_rsp_data;
    wire [15:0] ddr_req_wmask;
    wire ddr_pixel_calibrated, ddr_bridge_fault, ddr_bitmap_ready, ddr_bitmap_error;
    wire fft_ddr_calibrated, fft_ddr_fault, fft_ddr_req_valid, fft_ddr_req_ready;
    wire fft_ddr_req_write, fft_ddr_rsp_valid;
    wire [27:0] fft_ddr_req_addr;
    wire [127:0] fft_ddr_req_wdata, fft_ddr_rsp_data;
    wire [15:0] fft_ddr_req_wmask;
    generate if (USE_DDR_BITMAP != 0) begin : g_ddr
        wire ddr_sys_reset;
        // IPUG281 4.4.3 requires rst_n to release synchronously to clk.
        // Restart the controller as well as its clients after video PLL loss:
        // the native read port has no tag with which to reject an old response.
        reset_sync u_ddr_sys_reset(.clk(sys_clk),.async_reset(!sys_rst_n || !video_lock),.reset(ddr_sys_reset));
        wire memory_clk, controller_clk, pll_locked, pll_stop, ddr_rst;
        wire calibrated, cmd_ready, wr_data_rdy, cmd_en, wr_data_en, wr_data_end;
        wire [2:0] cmd;
        wire [27:0] addr;
        wire [127:0] wr_data, rd_data;
        wire [15:0] wr_data_mask;
        wire rd_data_valid, rd_data_end;
        wire [1:0] client_cmd_en, client_cmd_ready, client_wr_en, client_wr_end;
        wire [1:0] client_wr_ready, client_rd_valid, client_rd_end;
        wire [5:0] client_cmd;
        wire [55:0] client_addr;
        wire [255:0] client_wr_data, client_rd_data;
        wire [31:0] client_wr_mask;
        wire arbiter_fault;
        wire [1:0] client_mem_fault;
        wire [1:0] mdr_op;
        wire mdr_inc;
        wire [7:0] mdr_di, mdr_do;
        (* async_reg="true" *) reg [1:0] pll_lock_sync;
        (* async_reg="true" *) reg [1:0] pll_stop_sync;
        reg pll_stop_previous;
        always @(posedge sys_clk or negedge sys_rst_n) begin
            if (!sys_rst_n) begin
                pll_lock_sync <= 0; pll_stop_sync <= 0; pll_stop_previous <= 0;
            end else begin
                pll_lock_sync <= {pll_lock_sync[0],pll_locked};
                pll_stop_sync <= {pll_stop_sync[0],pll_stop};
                pll_stop_previous <= pll_stop_sync[1];
            end
        end
        // Board-specific DDRPLL restart sequence from Sipeed's 60K example.
        Gowin_DDR_PLL_Show u_ddr_pll(.clkin(sys_clk),.reset(ddr_sys_reset),
            .clkout0(),.clkout1(),.clkout2(memory_clk),.lock(pll_locked),
            .mdclk(sys_clk),.mdopc(mdr_op),.mdainc(mdr_inc),.mdwdi(mdr_di),.mdrdo(mdr_do));
        pll_mDRP_intf u_ddr_pll_control(.clk(sys_clk),.rst_n(!ddr_sys_reset),
            .pll_lock(pll_lock_sync[1]),
            .wr(pll_lock_sync[1] && (pll_stop_sync[1] != pll_stop_previous)),
            .mdrp_inc(mdr_inc),.mdrp_op(mdr_op),.mdrp_wdata(mdr_di),.mdrp_rdata(mdr_do));
        Gowin_DDR3_Show u_ddr3(.clk(sys_clk),.memory_clk(memory_clk),
            .pll_lock(pll_locked),.pll_stop(pll_stop),.rst_n(!ddr_sys_reset),
            .clk_out(controller_clk),.ddr_rst(ddr_rst),.init_calib_complete(calibrated),
            .cmd_ready(cmd_ready),.cmd(cmd),.cmd_en(cmd_en),.addr({1'b0,addr}),
            .wr_data_rdy(wr_data_rdy),.wr_data(wr_data),.wr_data_en(wr_data_en),
            .wr_data_end(wr_data_end),.wr_data_mask(wr_data_mask),
            .rd_data(rd_data),.rd_data_valid(rd_data_valid),.rd_data_end(rd_data_end),
            .sr_req(1'b0),.ref_req(1'b0),.sr_ack(),.ref_ack(),.burst(1'b1),
            .O_ddr_addr(ddr_addr),.O_ddr_ba(ddr_bank),.O_ddr_cs_n(ddr_cs),
            .O_ddr_ras_n(ddr_ras),.O_ddr_cas_n(ddr_cas),.O_ddr_we_n(ddr_we),
            .O_ddr_clk(ddr_ck),.O_ddr_clk_n(ddr_ck_n),.O_ddr_cke(ddr_cke),
            .O_ddr_odt(ddr_odt),.O_ddr_reset_n(ddr_reset_n),.O_ddr_dqm(ddr_dm),
            .IO_ddr_dq(ddr_dq),.IO_ddr_dqs(ddr_dqs),.IO_ddr_dqs_n(ddr_dqs_n));
        ddr_request_bridge u_bridge(.pixel_clk(clk_pixel),.mem_clk(controller_clk),
            .arst_n(sys_rst_n && pll_locked && !ddr_rst && video_lock),
            .calibration_ready(calibrated && !arbiter_fault),.pixel_calibrated(ddr_pixel_calibrated),
            .req_valid(ddr_req_valid),.req_ready(ddr_req_ready),.req_write(ddr_req_write),
            .req_addr(ddr_req_addr),.req_wdata(ddr_req_wdata),.req_wmask(ddr_req_wmask),
            .rsp_valid(ddr_rsp_valid),.rsp_data(ddr_rsp_data),.fault(ddr_bridge_fault),
            .mem_fault_out(client_mem_fault[0]),
            .cmd_ready(client_cmd_ready[0]),.wr_data_rdy(client_wr_ready[0]),
            .cmd_en(client_cmd_en[0]),.cmd(client_cmd[2:0]),.addr(client_addr[27:0]),
            .wr_data_en(client_wr_en[0]),.wr_data_end(client_wr_end[0]),.wr_data(client_wr_data[127:0]),
            .wr_data_mask(client_wr_mask[15:0]),.rd_data(client_rd_data[127:0]),
            .rd_data_valid(client_rd_valid[0]),.rd_data_end(client_rd_end[0]));
            // HDMI uses the on-chip FFT ring. Remove the unused second CDC
            // bridge and native arbiter rather than clocking an idle client.
            assign fft_ddr_calibrated=0; assign fft_ddr_fault=0;
            assign fft_ddr_req_ready=0; assign fft_ddr_rsp_valid=0; assign fft_ddr_rsp_data=0;
            assign arbiter_fault=0;
            assign client_mem_fault[1]=0;
            assign client_cmd_en[1]=0; assign client_cmd[5:3]=0; assign client_addr[55:28]=0;
            assign client_wr_en[1]=0; assign client_wr_end[1]=0;
            assign client_wr_data[255:128]=0; assign client_wr_mask[31:16]=0;
            assign cmd_en=client_cmd_en[0]; assign cmd=client_cmd[2:0]; assign addr=client_addr[27:0];
            assign wr_data_en=client_wr_en[0]; assign wr_data_end=client_wr_end[0];
            assign wr_data=client_wr_data[127:0]; assign wr_data_mask=client_wr_mask[15:0];
            assign client_cmd_ready={1'b0,cmd_ready}; assign client_wr_ready={1'b0,wr_data_rdy};
            assign client_rd_valid={1'b0,rd_data_valid}; assign client_rd_end={1'b0,rd_data_end};
            assign client_rd_data={128'd0,rd_data};
    end else begin : g_no_ddr
        assign ddr_pixel_calibrated=0; assign ddr_bridge_fault=0;
        assign ddr_req_ready=0; assign ddr_rsp_valid=0; assign ddr_rsp_data=0;
        assign fft_ddr_calibrated=0; assign fft_ddr_fault=0;
        assign fft_ddr_req_ready=0; assign fft_ddr_rsp_valid=0; assign fft_ddr_rsp_data=0;
        assign ddr_addr=0; assign ddr_bank=0; assign ddr_cs=1; assign ddr_ras=1;
        assign ddr_cas=1; assign ddr_we=1; assign ddr_ck=0; assign ddr_ck_n=1;
        assign ddr_cke=0; assign ddr_odt=0; assign ddr_reset_n=0; assign ddr_dm=3;
        assign ddr_dq=16'bz; assign ddr_dqs=2'bz; assign ddr_dqs_n=2'bz;
    end endgenerate

    // Dock 60K HDMI transmitter power/HPD enable (official cam_dvi: K13=1).
    // It must stay enabled even while the video logic is in reset.
    assign hpd_en = 1'b1;

    // UG306 requires observing LOCK continuously for at least 2 ms.
    // Raw LOCK loss asserts reset immediately; only a stable lock releases it.
    wire clock_arst_n = sys_rst_n & video_lock;
    reg [16:0] lock_count = 0;
    reg clock_ready = 0;
    always @(posedge sys_clk or negedge clock_arst_n) begin
        if (!clock_arst_n) begin lock_count <= 0; clock_ready <= 0; end
        else if (!clock_ready) begin
            if (lock_count == 17'd99999) clock_ready <= 1'b1;
            else lock_count <= lock_count + 1'b1;
        end
    end

    // RTL8211F EXT_CLK is driven continuously at 25 MHz. Do not gate its
    // reference with PHY reset: the reference must run during reset release.
    // PLL output4 supplies25 MHz continuously while the PHY is held in reset.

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
    // Explicitly synchronize quasi-static PHY speed configuration into GTX.
    (* async_reg = "true" *) reg [1:0] speed1000_sync, speed10_sync;
    always @(posedge clk_eth125 or posedge mac_cfg_reset) begin
        if (mac_cfg_reset) begin speed1000_sync <= 0; speed10_sync <= 0; end
        else begin
            speed1000_sync <= {speed1000_sync[0],speed1000};
            speed10_sync <= {speed10_sync[0],speed10};
        end
    end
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
        .async_reset(mac_cfg_reset),.reset(mac_rx_cfg_reset));
    assign phy_mdio = !mdio_oen_tx ? mdio_out_tx : 1'bz;

    // Receive-only MAC: RX release is synchronized to the physical RGMII RXC.
    Triple_Speed_Ethernet_MAC_Top u_mac(
        .rstn(!mac_rx_cfg_reset),.clk(clk_eth125),.gtx_clk(clk_eth125),
        .rgmii_rxc(rgmii_rxc),.rgmii_rx_ctl(rgmii_rx_ctl),.rgmii_rxd(rgmii_rxd),
        .rgmii_txc(),.rgmii_tx_ctl(),.rgmii_txd(),
        .speedis1000(speed1000_sync[1]),.speedis10(speed10_sync[1]),.duplex_status(1'b0),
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
        .speedis1000(speed1000_sync[1]),.speedis10(speed10_sync[1]),.duplex_status(1'b0),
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
    wire net_arst_n = clock_ready & phy_ready & link_up & !duplex_status &
                      !speed1000 & !speed10;
    wire rx_reset;
    reset_sync u_eth_rx_reset(.clk(mac_rx_clk),.async_reset(!net_arst_n),.reset(rx_reset));
    wire [7:0] udp_data;
    wire udp_valid, udp_ready, udp_last, packet_drop;
    wire [15:0] udp_length;
    wire [7:0] queued_rx_data;
    wire queued_rx_valid, queued_rx_last, queued_rx_error, udp_rx_ready;
    wire [31:0] rx_queue_drops;
    rx_frame_queue u_rx_queue(.clk(mac_rx_clk),.rst_n(!rx_reset),
        .s_data(mac_rx_data),.s_valid(mac_rx_valid),.s_last(mac_rx_last),.s_error(mac_rx_error),
        .m_data(queued_rx_data),.m_valid(queued_rx_valid),.m_last(queued_rx_last),
        .m_error(queued_rx_error),.m_ready(udp_rx_ready),
        .dropped_frame_count(rx_queue_drops),.queued_frames());
    udp_payload_rx #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.UDP_PORT(PCM_PORT)) u_udp(
        .clk(mac_rx_clk),.rst_n(!rx_reset),.rx_data(queued_rx_data),
        .rx_valid(queued_rx_valid && udp_rx_ready),.rx_last(queued_rx_last),.rx_error(queued_rx_error),
        .rx_ready(udp_rx_ready),
        .payload_data(udp_data),.payload_valid(udp_valid),.payload_ready(udp_ready),
        .payload_length(udp_length),.payload_last(udp_last),.packet_drop(packet_drop));
    wire [31:0] ingress_pcm;
    wire [32:0] stage_pcm_word;
    wire [31:0] key_bits0, key_bits1, key_bits2;
    wire [32:0] fifo_pcm_word;
    wire [31:0] fifo_pcm = fifo_pcm_word[31:0];
    wire fifo_gap = fifo_pcm_word[32];
    wire ingress_valid, ingress_ready, ingress_last, ingress_gap, fifo_valid, fifo_ready, key_tgl, seq_gap;
    wire stage_valid, stage_ready;
    wire [31:0] seq_gap_count;
    wire [12:0] pcm_level;
    pcm_udp_ingress u_pcm_ingress(.clk(mac_rx_clk),.rst_n(!rx_reset),
        .payload_data(udp_data),.payload_valid(udp_valid),.payload_ready(udp_ready),
        .payload_length(udp_length),.payload_last(udp_last),
        .pcm_data(ingress_pcm),.pcm_valid(ingress_valid),.pcm_ready(ingress_ready),.pcm_last(ingress_last),
        .pcm_gap(ingress_gap),
        .key_bits0(key_bits0),.key_bits1(key_bits1),.key_bits2(key_bits2),.key_tgl(key_tgl),
        .seq_gap(seq_gap),.seq_gap_count(seq_gap_count));
    pcm_elastic_buffer2 #(.DATA_WIDTH(33)) u_pcm_stage(.clk(mac_rx_clk),.rst_n(!rx_reset),
        .s_data({ingress_gap,ingress_pcm}),.s_valid(ingress_valid),.s_ready(ingress_ready),
        .m_data(stage_pcm_word),.m_valid(stage_valid),.m_ready(stage_ready));
    stream_async_fifo #(.ADDR_BITS(12),.DATA_WIDTH(33)) u_pcm_fifo(
        .wr_clk(mac_rx_clk),.rd_clk(sys_clk),.arst_n(net_arst_n),
        .s_data(stage_pcm_word),.s_valid(stage_valid),.s_ready(stage_ready),
        .m_data(fifo_pcm_word),.m_valid(fifo_valid),.m_ready(fifo_ready),.rd_occupancy(pcm_level));
    wire playout_reset;
    reset_sync u_playout_reset(.clk(sys_clk),.async_reset(!clock_ready),.reset(playout_reset));
    wire [31:0] pcm_l, pcm_r;
    wire pcm_valid, pcm_gap, pcm_underrun, stream_active;
    wire [31:0] playout_underrun_count;
    // Low-latency guarded profile: 1280-frame (29.0 ms) prefill with rate
    // guards. The display is the only consumer of this audio, so FIFO latency
    // is visual lag behind the synth's own DAC output; keep it under the
    // ~45 ms sound-leads-picture detectability threshold (ITU-R BT.1359).
    // A large fixed prefill cannot: catch-up bursts after host stalls leave
    // the FIFO full and the +/-8 Hz trim needs minutes to drain it, so the
    // 1664/2304-frame profiles sat at ~90 ms. Instead: below 768 frames play
    // at 1/2 rate, below 384 at 1/4 (exit at 1152); above 1792 play at 2x
    // (exit at 1408). Sample order is preserved; the picture only moves
    // briefly slower or faster. RTL replay of four host captures (630 s): no
    // underrun, no dropped packet, p99 latency <= 40 ms, <= 0.06 % of
    // packets above 50 ms (max 58 ms, right after the worst stalls).
    pcm_playout #(.PREFILL_FRAMES(1280),.LEVEL_WIDTH(13),.ADAPTIVE_RATE(1),
                  .LOW_WATERMARK(1152),.HIGH_WATERMARK(1408),
                  .JITTER_GUARD(1),.LOW_GUARD(768),.LOW_GUARD2(384),
                  .LOW_GUARD_EXIT(1152),.HIGH_GUARD(1792),.HIGH_GUARD_EXIT(1408))
      u_playout(.clk(sys_clk),.rst_n(!playout_reset),.m_data(fifo_pcm),
        .m_gap(fifo_gap),.m_valid(fifo_valid),.m_ready(fifo_ready),.fifo_level(pcm_level),
        .pcm_l(pcm_l),.pcm_r(pcm_r),.pcm_valid(pcm_valid),.pcm_gap(pcm_gap),.underrun(pcm_underrun),
        .stream_active(stream_active),.underrun_count(playout_underrun_count));

    wire [7:0] arp_data;
    wire arp_valid, arp_last, arp_ready;
    wire [8:0] arp_tx_word;
    wire arp_fifo_valid, arp_fifo_ready, tx_reset;
    arp_reply #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP)) u_arp(
        .clk(mac_rx_clk),.rst_n(!rx_reset),.rx_data(mac_rx_data),
        .rx_valid(mac_rx_valid),.rx_last(mac_rx_last),.rx_error(mac_rx_error),
        .tx_data(arp_data),.tx_valid(arp_valid),.tx_last(arp_last),.tx_ready(arp_ready));
    stream_async_fifo #(.ADDR_BITS(7),.DATA_WIDTH(9)) u_arp_tx_fifo(
        .wr_clk(mac_rx_clk),.rd_clk(mac_tx_clk),.arst_n(net_arst_n),
        .s_data({arp_last,arp_data}),.s_valid(arp_valid),.s_ready(arp_ready),
        .m_data(arp_tx_word),.m_valid(arp_fifo_valid),.m_ready(arp_fifo_ready));
    reset_sync u_eth_tx_reset(.clk(mac_tx_clk),.async_reset(!net_arst_n),.reset(tx_reset));
    // TSE requires valid to stay asserted for an entire frame. Its TX clock
    // stays at125 MHz even when PHY RX runs at25/2.5 MHz, so stage a complete
    // reply before transmission to prevent FIFO underflow inside an ARP frame.
    wire [7:0] arp_frame_data, mon_data;
    wire arp_frame_valid, arp_frame_last, arp_frame_ready, mon_valid, mon_last, mon_ready;
    mac_tx_frame u_arp_tx_frame(.clk(mac_tx_clk),.rst_n(!tx_reset),
        .s_data(arp_tx_word),.s_valid(arp_fifo_valid),.s_ready(arp_fifo_ready),
        .tx_data(arp_frame_data),.tx_valid(arp_frame_valid),.tx_last(arp_frame_last),.tx_ready(arp_frame_ready));
    mac_tx_arbiter u_tx_arbiter(.clk(mac_tx_clk),.rst_n(!tx_reset),
        .arp_data(arp_frame_data),.arp_valid(arp_frame_valid),.arp_last(arp_frame_last),.arp_ready(arp_frame_ready),
        .mon_data(mon_data),.mon_valid(mon_valid),.mon_last(mon_last),.mon_ready(mon_ready),
        .tx_data(mac_tx_data),.tx_valid(mac_tx_valid),.tx_last(mac_tx_last),.tx_ready(mac_tx_ready));

    wire dbg_pcm_overflow, dbg_fft_wdog_raw;
    // Publish coherent counter bundles rather than independently sampling
    // asynchronous binary counters. Each bundle remains stable for >=0.4 ms;
    // the receiver waits two synchronizer and six settling cycles (64 ns).
    wire [31:0] rx_packet_count;
    reg [31:0] rx_pub_packets = 0, rx_pub_gaps = 0, rx_pub_queue_drops = 0;
    reg [15:0] rx_stats_timer = 0;
    reg rx_stats_tgl = 0;
    packet_counter u_rx_packet_counter(.clk(mac_rx_clk),.reset(rx_reset),
        .increment(ingress_valid && ingress_ready && ingress_last),.count(rx_packet_count));
    always @(posedge mac_rx_clk) begin
        if (rx_reset) begin
            rx_pub_packets <= 0; rx_pub_gaps <= 0; rx_pub_queue_drops <= 0;
            rx_stats_timer <= 0; rx_stats_tgl <= 0;
        end else begin
            rx_stats_timer <= rx_stats_timer + 1'b1;
            if (rx_stats_timer == 16'hffff) begin
                rx_pub_packets <= rx_packet_count;
                rx_pub_gaps <= seq_gap_count;
                rx_pub_queue_drops <= rx_queue_drops;
                rx_stats_tgl <= !rx_stats_tgl;
            end
        end
    end
    wire [127:0] rx_stats_tx, sys_stats_tx;
    key_state_cdc #(.PAYLOAD_BITS(96)) u_rx_stats_cdc(
        .src_toggle(rx_stats_tgl),.src_bits0(rx_pub_packets),.src_bits1(rx_pub_gaps),.src_bits2(rx_pub_queue_drops),
        .dst_clk(mac_tx_clk),.dst_reset_n(!tx_reset),.dst_bits(rx_stats_tx));
    (* async_reg = "true" *) reg [1:0] fft_wdog_sync;
    (* async_reg = "true" *) reg [1:0] ddr_ready_sync, ddr_error_sync;
    reg [31:0] sys_pub_underruns = 0, sys_pub_status = 0;
    reg [15:0] sys_pub_level_min = 16'hFFFF;
    // Lowest FIFO level seen while streaming, over contiguous 200 ms windows.
    // MON1 samples every 100 ms, so every window is reported at least once.
    reg [12:0] level_min_acc = 13'h1FFF;
    reg level_min_seen = 0;
    reg [7:0] level_min_ms = 0;
    reg [15:0] sys_stats_timer = 0;
    reg sys_stats_tgl = 0;
    always @(posedge sys_clk) begin
        if (playout_reset) begin
            fft_wdog_sync <= 0;
            ddr_ready_sync <= 0; ddr_error_sync <= 0;
            sys_pub_underruns <= 0; sys_pub_status <= 0;
            sys_stats_timer <= 0; sys_stats_tgl <= 0;
            sys_pub_level_min <= 16'hFFFF; level_min_acc <= 13'h1FFF;
            level_min_seen <= 0; level_min_ms <= 0;
        end else begin
            fft_wdog_sync <= {fft_wdog_sync[0],dbg_fft_wdog_raw};
            ddr_ready_sync <= {ddr_ready_sync[0],ddr_bitmap_ready};
            ddr_error_sync <= {ddr_error_sync[0],ddr_bitmap_error | ddr_bridge_fault};
            if (stream_active) begin
                level_min_seen <= 1'b1;
                if (pcm_level < level_min_acc) level_min_acc <= pcm_level;
            end
            if (sys_stats_timer == 16'd49999) begin
                sys_stats_timer <= 0;
                if (level_min_ms == 8'd199) begin
                    level_min_ms <= 0;
                    sys_pub_level_min <= level_min_seen ? {3'b000, level_min_acc} : 16'hFFFF;
                    level_min_acc <= 13'h1FFF;
                    level_min_seen <= 1'b0;
                end else level_min_ms <= level_min_ms + 1'b1;
                sys_pub_underruns <= playout_underrun_count;
                sys_pub_status <= {8'd0,1'b0,ddr_error_sync[1],ddr_ready_sync[1],fft_wdog_sync[1],dbg_pcm_overflow,clock_ready,1'b0,stream_active,3'd0,pcm_level};
                sys_stats_tgl <= !sys_stats_tgl;
            end else sys_stats_timer <= sys_stats_timer + 1'b1;
        end
    end
    key_state_cdc #(.PAYLOAD_BITS(96)) u_sys_stats_cdc(
        .src_toggle(sys_stats_tgl),.src_bits0(sys_pub_underruns),.src_bits1(sys_pub_status),
        .src_bits2({16'd0,sys_pub_level_min}),
        .dst_clk(mac_tx_clk),.dst_reset_n(!tx_reset),.dst_bits(sys_stats_tx));
    udp_status_tx #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.TELEMETRY_VERSION(3)) u_monitor(
        .clk(mac_tx_clk),.rst_n(!tx_reset),
        .rx_packet_count(rx_stats_tx[31:0]),.seq_gap_count(rx_stats_tx[63:32]),
        .playout_underrun_count(sys_stats_tx[31:0]),.fifo_level(sys_stats_tx[47:32]),
        .rx_queue_drop_count(rx_stats_tx[95:64]),
        .fifo_level_min(sys_stats_tx[79:64]),
        .status_flags(sys_stats_tx[55:48] | {(|rx_stats_tx[95:64]),5'd0,link_up,1'b0}),
        .tx_data(mon_data),.tx_valid(mon_valid),.tx_last(mon_last),.tx_ready(mon_ready));
    // Snapshot RX-domain metadata in the50 MHz domain, then republish its
    // complete level every millisecond. This also clears held keys on stream
    // loss when the PHY RX clock stops and its toggle cannot advance.
    wire [127:0] keys_sys;
    key_state_cdc u_net_keys(.src_toggle(key_tgl),.src_bits0(key_bits0),
        .src_bits1(key_bits1),.src_bits2(key_bits2),.dst_clk(sys_clk),
        .dst_reset_n(!playout_reset),.dst_bits(keys_sys));
    wire [127:0] keys_guarded;
    key_stream_guard u_key_guard(.clk(sys_clk),.reset(playout_reset),
        .stream_active(stream_active),.key_bits(keys_sys),.guarded_key_bits(keys_guarded));
    reg [15:0] key_timer = 0;
    reg [31:0] key_pub0 = 0, key_pub1 = 0, key_pub2 = 0;
    reg key_pub_tgl = 0;
    // Status byte for the HDMI panel, carried in key_pub2[31:24] through the
    // existing key snapshot CDC: {ddr_fault, ddr_ok, underrun_recent,
    // fifo_level/256}. underrun_recent is set for 2 s after an underrun but
    // only shown while playback is running again: the FIFO draining at the
    // end of a stream also counts as an underrun and must not warn.
    reg [31:0] urun_seen = 0;
    reg [10:0] urun_hold_ms = 0;
    wire [7:0] panel_status = {ddr_error_sync[1], ddr_ready_sync[1] && !ddr_error_sync[1],
                               (urun_hold_ms != 0) && stream_active, pcm_level[12:8]};
    always @(posedge sys_clk) begin
        if (playout_reset) begin
            key_timer <= 0;
            key_pub0 <= 0; key_pub1 <= 0; key_pub2 <= 0;
            key_pub_tgl <= 0;
            urun_seen <= 0; urun_hold_ms <= 0;
        end else if (key_timer == 16'd49999) begin
            key_timer <= 0;
            key_pub0 <= keys_guarded[31:0];
            key_pub1 <= keys_guarded[63:32];
            key_pub2 <= {panel_status,keys_guarded[87:64]};
            key_pub_tgl <= !key_pub_tgl;
            urun_seen <= playout_underrun_count;
            if (urun_seen != playout_underrun_count) urun_hold_ms <= 11'd2000;
            else if (urun_hold_ms != 0) urun_hold_ms <= urun_hold_ms - 1'b1;
        end else key_timer <= key_timer + 1'b1;
    end
    wire video_reset, video_den, video_hsync, video_vsync;
    wire [23:0] video_pixel;
    spectrum_top #(.USE_TEST_TONE(0),.USE_DDR_BITMAP(USE_DDR_BITMAP),
        .USE_COMPACT_FFT(USE_COMPACT_FFT),.USE_DDR_FFT_SAMPLES(USE_DDR_FFT_SAMPLES),
        .USE_LOGIC_FFT_TABLES(USE_LOGIC_FFT_TABLES)) u_spectrum(
        .pixel_clock(clk_pixel),.dsp_clock(clk_dsp),.reset(!clock_ready),
        .audio_clock(sys_clk),.audio_reset_n(!playout_reset),.aud_valid(pcm_valid),
        .aud_l(pcm_l),.aud_r(pcm_r),.aud_gap(pcm_gap),.video_reset(video_reset),.video_vsync(video_vsync),
        .video_hsync(video_hsync),.video_den(video_den),.video_pixel_even(video_pixel),
        .dbg_pcm_overflow(dbg_pcm_overflow),.dbg_fft_wdog(dbg_fft_wdog_raw),
        .key_bits0(key_pub0),.key_bits1(key_pub1),.key_bits2(key_pub2),.key_tgl(key_pub_tgl),
        .stream_active(stream_active),
        .ddr_calibration_ready(ddr_pixel_calibrated),.ddr_calibration_good(!ddr_bridge_fault),
        .ddr_bitmap_ready(ddr_bitmap_ready),.ddr_bitmap_error(ddr_bitmap_error),
        .ddr_req_valid(ddr_req_valid),.ddr_req_ready(ddr_req_ready),.ddr_req_write(ddr_req_write),
        .ddr_req_addr(ddr_req_addr),.ddr_req_wdata(ddr_req_wdata),.ddr_req_wmask(ddr_req_wmask),
        .ddr_rsp_valid(ddr_rsp_valid),.ddr_rsp_data(ddr_rsp_data),
        .fft_ddr_calibrated(fft_ddr_calibrated),.fft_ddr_fault(fft_ddr_fault),
        .fft_ddr_req_valid(fft_ddr_req_valid),.fft_ddr_req_ready(fft_ddr_req_ready),
        .fft_ddr_req_write(fft_ddr_req_write),.fft_ddr_req_addr(fft_ddr_req_addr),
        .fft_ddr_req_wdata(fft_ddr_req_wdata),.fft_ddr_req_wmask(fft_ddr_req_wmask),
        .fft_ddr_rsp_valid(fft_ddr_rsp_valid),.fft_ddr_rsp_data(fft_ddr_rsp_data));
    dvi_tx_top u_dvi(.pixel_clock(clk_pixel),.ddr_bit_clock(clk_serial),
        .reset_phase_clock(clk_reset_phase),.reset(video_reset),
        .den(video_den),.hsync(video_hsync),.vsync(video_vsync),.pixel_data(video_pixel),
        .tmds_clk({tmds_clk_p_0,tmds_clk_n_0}),
        .tmds_d0({tmds_d_p_0[0],tmds_d_n_0[0]}),
        .tmds_d1({tmds_d_p_0[1],tmds_d_n_0[1]}),
        .tmds_d2({tmds_d_p_0[2],tmds_d_n_0[2]}));
    assign LED0 = ~stream_active;
    // Optional PMOD_LED diagnostics: these are connector pins, not on-board
    // FPGA LEDs. Never add a fabric counter to the 750 MHz serializer clock.
    reg [25:0] pixel_heartbeat = 0;
    reg [24:0] sys_heartbeat = 0;
    always @(posedge clk_pixel or posedge video_reset) begin
        if (video_reset) pixel_heartbeat <= 0;
        else pixel_heartbeat <= pixel_heartbeat + 1'b1;
    end
    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) sys_heartbeat <= 0;
        else sys_heartbeat <= sys_heartbeat + 1'b1;
    end
    assign LED1 = ~clock_ready;
    assign LED2 = ~pixel_heartbeat[25];
    assign LED3 = ~sys_heartbeat[24];
endmodule
