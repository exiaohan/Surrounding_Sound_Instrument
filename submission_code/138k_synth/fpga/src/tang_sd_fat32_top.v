
// apb_sd_host_demo
module tang_sd_fat32_top
(
  JTAG_7,           // SWDIO
  JTAG_9,           // SWDCLK
  UART0RXD,         // UART0
  UART0TXD,
  MIDI_DIN_RX,      // J13 pin2, ES9080-board MIDI IN, 3.3V
  PMOD1_BCLK, PMOD1_LRCK, PMOD1_DATA, PMOD1_MIDI_RX, PMOD1_MIDI_TX,
  SD_CLK,           // APB SD Host
  SD_CMD,
  SD_DATA,
  ES_MCLK, ES_BCK, ES_WS, ES_SD0, ES_SD1, ES_SD2, ES_SD3, ES_SCL, ES_SDA, ES_CHIP_EN, PA_EN,
  J13_21_ES_SD3,    // J13 pin21 (SDRAM0_A9, ball C17): copy of DAC I2S data ES_SD3
  ddr_addr,ddr_bank,ddr_cs,ddr_ras,ddr_cas,ddr_we,
  ddr_ck,ddr_ck_n,ddr_cke,ddr_odt,ddr_reset_n,ddr_dm,ddr_dq,ddr_dqs,ddr_dqs_n,
  rgmii_rxc,rgmii_rx_ctl,rgmii_rxd,rgmii_txc,rgmii_tx_ctl,rgmii_txd,
  phy_rst_n,phy_ref_clk,phy_mdc,phy_mdio,
  HCLK,
  hwRstn
);

// JTAG
inout JTAG_7;   // SWDIO
inout JTAG_9;   // SWDCLK

// UART0
input UART0RXD;
output UART0TXD;
input MIDI_DIN_RX;
// J8/H2 numbers match: 5=BCLK, 7=LRCK, 9=DATA, 8=ESP TX, 6=ESP RX.
input PMOD1_MIDI_RX;
output PMOD1_MIDI_TX,PMOD1_BCLK,PMOD1_LRCK,PMOD1_DATA;

output ES_MCLK, ES_BCK, ES_WS, ES_SD0, ES_SD1, ES_SD2, ES_SD3, ES_CHIP_EN, PA_EN;
output J13_21_ES_SD3;
assign J13_21_ES_SD3=ES_SD3; // monitor copy; ES_SD3 itself is unchanged
inout ES_SCL, ES_SDA;
// Use the vendor controller's active-high release enables. Grounded data
// makes both pads strictly open drain; monitor only the IOBUF input outputs.
wire m1_scl_in,m1_sda_in,m1_scl_release,m1_sda_release;
IOBUF u_es_scl_pad(.I(1'b0),.OEN(m1_scl_release),.IO(ES_SCL),.O(m1_scl_in));
IOBUF u_es_sda_pad(.I(1'b0),.OEN(m1_sda_release),.IO(ES_SDA),.O(m1_sda_in));
output [14:0] ddr_addr;
output [2:0] ddr_bank;
output ddr_cs,ddr_ras,ddr_cas,ddr_we,ddr_ck,ddr_ck_n,ddr_cke,ddr_odt,ddr_reset_n;
output [3:0] ddr_dm;
inout [31:0] ddr_dq;
inout [3:0] ddr_dqs,ddr_dqs_n;

// APB SD Host
output          SD_CLK;
inout           SD_CMD;
inout [3:0]     SD_DATA;



input rgmii_rxc,rgmii_rx_ctl;input [3:0] rgmii_rxd;
output rgmii_txc,rgmii_tx_ctl;output [3:0] rgmii_txd;
output phy_rst_n,phy_ref_clk,phy_mdc;inout phy_mdio;

input HCLK;     // Clock
input hwRstn;   // Reset, active-low

// SPI Flash Memory






// ES9080 uses continuous I2S BCK as its internal APLL reference.
// Keep unused GPIO1/MCLK input low rather than floating on the ribbon cable.
assign ES_MCLK=1'b0;
assign PA_EN=1'b1; // Disable the unused onboard speaker amplifier.

// SD Host and RX stage use the spare 100MHz DDR PLL output. M1 stays 50MHz.
reg [15:0] power_on = 0;
reg [1:0] reset_sync = 0;
always @(posedge HCLK) begin
    if (!(&power_on)) power_on <= power_on + 1'b1;
    reset_sync <= {reset_sync[0], hwRstn & (&power_on)};
end
wire core_reset_n = reset_sync[1];
// Isolate the asynchronous MIDI pad at a two-flop 50MHz input synchronizer.
(* async_reg="true" *) reg [1:0] midi_din_sync;
always @(posedge HCLK or negedge core_reset_n) begin
 if(!core_reset_n)midi_din_sync<=2'b11;
 else midi_din_sync<={midi_din_sync[0],MIDI_DIN_RX};
end
// APB Master [1]
wire            APB1PCLK;
wire            APB1PRESET;
wire            APB1PENABLE;
wire [31:0]     APB1PADDR;
wire            APB1PWRITE;
wire [31:0]     APB1PWDATA;
wire [3:0]      APB1PSTRB;
wire [2:0]      APB1PPROT;
wire            APB1PSEL;
wire [31:0]     APB1PRDATA;
wire            APB1PREADY;
wire            APB1PSLVERR;

// Ethernet display sender: independent of DAC readiness/backpressure.
wire net_select=APB1PSEL && APB1PADDR[15:8]==8'h06;
wire network_audio_sd,network_audio_ws;
// Dedicated third MIDI input; UART0 and DIN/UART1 remain independent.
wire pmod_uart_select=APB1PSEL && APB1PADDR[15:8]==8'h09;
wire [31:0] pmod_uart_prdata;
wire pmod_uart_pready,pmod_uart_pslverr;
apb_midi_uart u_pmod_uart(.pclk(APB1PCLK),.presetn(APB1PRESET),
 .rx(PMOD1_MIDI_RX),.tx(PMOD1_MIDI_TX),
 .psel(pmod_uart_select),.penable(APB1PENABLE),.pwrite(APB1PWRITE),
 .paddr(APB1PADDR[7:0]),.pstrb(APB1PSTRB),.pwdata(APB1PWDATA),
 .prdata(pmod_uart_prdata),.pready(pmod_uart_pready),.pslverr(pmod_uart_pslverr));
// Reuse the audio clock and headphone mix, independent of DAC CHIP_EN/mute.
assign PMOD1_BCLK=ES_BCK;
assign PMOD1_LRCK=network_audio_ws;
assign PMOD1_DATA=network_audio_sd; // S16-in-32, same mix/level as Ethernet
wire [31:0] net_prdata;wire net_pready,net_pslverr;
net_display_top #(.PCM_GAIN(1)) u_net(.sys_clk(HCLK),.resetn(core_reset_n),
 .audio_clk(audio_pll_clk),.audio_locked(audio_pll_locked),.es_bck(ES_BCK),.es_ws(network_audio_ws),.es_sd(network_audio_sd),
 .pclk(APB1PCLK),.psel(net_select),.penable(APB1PENABLE),.pwrite(APB1PWRITE),
 .paddr(APB1PADDR[7:0]),.pwdata(APB1PWDATA),.pstrb(APB1PSTRB),
 .prdata(net_prdata),.pready(net_pready),.pslverr(net_pslverr),
 .rgmii_rxc(rgmii_rxc),.rgmii_rx_ctl(rgmii_rx_ctl),.rgmii_rxd(rgmii_rxd),
 .rgmii_txc(rgmii_txc),.rgmii_tx_ctl(rgmii_tx_ctl),.rgmii_txd(rgmii_txd),
 .phy_rst_n(phy_rst_n),.phy_ref_clk(phy_ref_clk),.phy_mdc(phy_mdc),.phy_mdio(phy_mdio));

// APB: SD 60000000, audio 60000100, DDR loader 60000200,
// official Gowin DMA registers 60001000 (4KiB window).
wire sd_select=APB1PSEL && APB1PADDR[15:8]==8'h00;
wire fm_select=APB1PSEL && APB1PADDR[15:8]==8'h05;
wire [31:0] fm_prdata;wire fm_pready,fm_pslverr;
wire piano_select=APB1PSEL && APB1PADDR[15:8]==8'h04;
wire [31:0] piano_prdata;
wire piano_pready,piano_pslverr;
wire audio_select=APB1PSEL && APB1PADDR[15:8]==8'h01;
wire ddr_select=APB1PSEL && APB1PADDR[15:8]==8'h02;
wire dma_select=APB1PSEL && APB1PADDR[15:12]==4'h1;
wire [31:0] sd_prdata,audio_prdata,ddr_prdata,dma_prdata;
wire sd_dma_psel,sd_dma_penable,sd_dma_pready,sd_dma_pslverr;
wire [7:0] sd_dma_paddr;
wire [31:0] sd_dma_prdata,sd_host_prdata,sd_host_pwdata;
wire sd_host_psel,sd_host_penable,sd_host_pwrite,sd_host_pready,sd_host_pslverr;
wire [7:0] sd_host_paddr;
wire [3:0] sd_host_pstrb;
wire sd_pready,sd_pslverr,audio_pready,audio_pslverr,ddr_pready,ddr_pslverr,dma_pready,dma_pslverr;
wire audio_reg_sel,audio_reg_en,audio_reg_write,audio_reg_ready,audio_reg_error;
wire [11:0] audio_reg_addr;wire [3:0] audio_reg_strb;wire [31:0] audio_reg_wdata,audio_reg_rdata;
apb_register_slice u_audio_regs(
 .clk(APB1PCLK),.resetn(APB1PRESET),.ssel(audio_select),.sen(APB1PENABLE),
 .swrite(APB1PWRITE),.saddr({4'b0,APB1PADDR[7:0]}),.swdata(APB1PWDATA),.sstrb(APB1PSTRB),
 .srdata(audio_prdata),.sready(audio_pready),.serr(audio_pslverr),
 .dsel(audio_reg_sel),.den(audio_reg_en),.dwrite(audio_reg_write),.daddr(audio_reg_addr),.dwdata(audio_reg_wdata),.dstrb(audio_reg_strb),
 .drdata(audio_reg_rdata),.dready(audio_reg_ready),.derr(audio_reg_error));
wire ddr_reg_sel,ddr_reg_en,ddr_reg_write,ddr_reg_ready,ddr_reg_error;
wire [11:0] ddr_reg_addr;wire [3:0] ddr_reg_strb;wire [31:0] ddr_reg_wdata,ddr_reg_rdata;
apb_register_slice u_ddr_regs(
 .clk(APB1PCLK),.resetn(APB1PRESET),.ssel(ddr_select),.sen(APB1PENABLE),
 .swrite(APB1PWRITE),.saddr({4'b0,APB1PADDR[7:0]}),.swdata(APB1PWDATA),.sstrb(APB1PSTRB),
 .srdata(ddr_prdata),.sready(ddr_pready),.serr(ddr_pslverr),
 .dsel(ddr_reg_sel),.den(ddr_reg_en),.dwrite(ddr_reg_write),.daddr(ddr_reg_addr),.dwdata(ddr_reg_wdata),.dstrb(ddr_reg_strb),
 .drdata(ddr_reg_rdata),.dready(ddr_reg_ready),.derr(ddr_reg_error));
wire width_select=APB1PSEL&&APB1PADDR[15:8]==8'h07;
wire [31:0] width_prdata;wire width_pready,width_pslverr;
wire [143:0] channel_stereo_width,channel_pan_l,channel_pan_r,channel_send;
wire common_frame_tick;
// SCN1 lives in the verified free 0x60000800 APB window.
wire scene_select=APB1PSEL && APB1PADDR[15:8]==8'h08;
wire [31:0] scene_prdata;wire scene_pready,scene_pslverr;
wire [15:0] scene_master,scene_alpha,scene_k,scene_b;
wire [1:0] scene_preset,scene_front_mode;
wire scene_mute,scene_bypass,scene_initializing;
wire [31:0] scene_frame_count,hybrid_saturations,canceled_pcm_frames;
wire scene_config_error;wire [3:0] scene_last_error;

// Width register enables are decoded from a local slice, not M1 bridge state.
wire width_reg_sel,width_reg_en,width_reg_write,width_reg_ready,width_reg_error;
wire [11:0] width_reg_addr;wire [3:0] width_reg_strb;wire [31:0] width_reg_wdata,width_reg_rdata;
apb_register_slice u_width_regs(
 .clk(APB1PCLK),.resetn(APB1PRESET),.ssel(width_select),.sen(APB1PENABLE),
 .swrite(APB1PWRITE),.saddr({4'b0,APB1PADDR[7:0]}),.swdata(APB1PWDATA),.sstrb(APB1PSTRB),
 .srdata(width_prdata),.sready(width_pready),.serr(width_pslverr),
 .dsel(width_reg_sel),.den(width_reg_en),.dwrite(width_reg_write),.daddr(width_reg_addr),.dwdata(width_reg_wdata),.dstrb(width_reg_strb),
 .drdata(width_reg_rdata),.dready(width_reg_ready),.derr(width_reg_error));
apb_stereo_width u_width(.pclk(APB1PCLK),.presetn(APB1PRESET),.frame_tick(common_frame_tick),
 .psel(width_reg_sel),.penable(width_reg_en),.pwrite(width_reg_write),.paddr(width_reg_addr[7:0]),
 .pstrb(width_reg_strb),.pwdata(width_reg_wdata),.prdata(width_reg_rdata),.pready(width_reg_ready),.pslverr(width_reg_error),
 .coefficients(channel_stereo_width),.pcm_pan_l(channel_pan_l),.pcm_pan_r(channel_pan_r),.pcm_send(channel_send));
assign APB1PRDATA=pmod_uart_select ? pmod_uart_prdata : scene_select ? scene_prdata : width_select ? width_prdata : net_select ? net_prdata : fm_select ? fm_prdata : piano_select ? piano_prdata : audio_select ? audio_prdata : ddr_select ? ddr_prdata :
    dma_select ? dma_prdata : sd_select ? sd_prdata : 32'b0;
assign APB1PREADY=pmod_uart_select ? pmod_uart_pready : scene_select ? scene_pready : width_select ? width_pready : net_select ? net_pready : fm_select ? fm_pready : piano_select ? piano_pready : audio_select ? audio_pready : ddr_select ? ddr_pready :
    dma_select ? dma_pready : sd_select ? sd_pready : 1'b1;
assign APB1PSLVERR=pmod_uart_select ? pmod_uart_pslverr : scene_select ? scene_pslverr : width_select ? width_pslverr : net_select ? net_pslverr : fm_select ? fm_pslverr : piano_select ? piano_pslverr : audio_select ? audio_pslverr : ddr_select ? ddr_pslverr :
    dma_select ? dma_pslverr : sd_select ? sd_pslverr : APB1PSEL;
wire audio_dma_valid,audio_dma_ready;wire [255:0] audio_dma_data;
wire legacy_audio_valid,legacy_audio_ready,piano_audio_valid,piano_audio_ready,piano_enabled;
wire [31:0] legacy_audio_data,piano_audio_data;
wire fm_enabled;wire hybrid_enabled=piano_enabled||fm_enabled;
wire hybrid_valid;wire [255:0] hybrid_data;
assign audio_dma_valid=hybrid_enabled ? hybrid_valid : legacy_audio_valid;
wire [63:0] legacy_stereo={{8{legacy_audio_data[31]}},legacy_audio_data[31:16],8'b0,{8{legacy_audio_data[15]}},legacy_audio_data[15:0],8'b0};
assign audio_dma_data=hybrid_enabled ? hybrid_data : {legacy_stereo,128'd0,legacy_stereo};
assign legacy_audio_ready=audio_dma_ready && !hybrid_enabled;
audio_frame_tick u_frame_tick(.clk(APB1PCLK),.resetn(APB1PRESET),
 .enable(hybrid_enabled),.tick(common_frame_tick));
wire signed [39:0] pcm_raw_left,pcm_raw_right,pcm_raw_send_left,pcm_raw_send_right;wire [3:0] pcm_raw_shift;
wire pcm_source_en,pcm_source_valid,pcm_frame_valid;wire [3:0] pcm_source_addr;
wire [31:0] pcm_frame_id;
wire signed [39:0] pcm_source_l,pcm_source_r,pcm_source_send_l,pcm_source_send_r;
wire [3:0] fm_bank_valid;wire [143:0] fm_bank_left,fm_bank_right;
wire [35:0] fm_bank_gain,fm_send_gain;wire [8:0] fm_master;
wire fm_reverb;wire [3:0] fm_room;wire [31:0] hybrid_faults;
 apb_fm6_core #(.FREQ_FILE("src/fm6/frequency_packed.mem"),.MOD_FILE("src/fm6/modulation_packed.mem"),.SIN_LOG_FILE("src/fm6/sin_log.mem"),.SIN_EXP_FILE("src/fm6/sin_exp.mem"),.STATIC_FILE("src/fm6/egs_static_packed.mem")) u_fm6(
 .pclk(APB1PCLK),.presetn(APB1PRESET),.psel(fm_select),.penable(APB1PENABLE),.pwrite(APB1PWRITE),
 .paddr(APB1PADDR[7:0]),.pstrb(APB1PSTRB),.pwdata(APB1PWDATA),.prdata(fm_prdata),.pready(fm_pready),.pslverr(fm_pslverr),
 .frame_tick(common_frame_tick),.enabled(fm_enabled),.bank_valid(fm_bank_valid),.bank_left(fm_bank_left),.bank_right(fm_bank_right),
 .bank_gain(fm_bank_gain),.send_gain(fm_send_gain),.master_gain(fm_master),.reverb_enable(fm_reverb),.reverb_size(fm_room),.mixer_faults(hybrid_faults));
audio_scene_control u_scene_control(.clk(APB1PCLK),.resetn(APB1PRESET),
 .psel(scene_select),.penable(APB1PENABLE),.pwrite(APB1PWRITE),.paddr(APB1PADDR[7:0]),
 .pstrb(APB1PSTRB),.pwdata(APB1PWDATA),.prdata(scene_prdata),.pready(scene_pready),.pslverr(scene_pslverr),
 .frame_tick(common_frame_tick),.running(hybrid_enabled),.scene_busy(scene_initializing),
 .scene_fault((|hybrid_faults)||(|hybrid_saturations)),.active_master_target_q15(scene_master),
 .active_mute(scene_mute),.active_boot_preset(scene_preset),.active_bass_bypass(scene_bypass),
 .active_bass_alpha_q15(scene_alpha),.active_front_mode(scene_front_mode),
 .active_front_k_q15(scene_k),.active_front_b_q15(scene_b),.frame_count(scene_frame_count),
 .config_error(scene_config_error),.last_error(scene_last_error));
hybrid_audio_scene u_hybrid(.clk(APB1PCLK),.resetn(APB1PRESET),.frame_tick(common_frame_tick),
 .pcm_enabled(piano_enabled),.fm_enabled(fm_enabled),.pcm_frame_valid(pcm_frame_valid),
 .pcm_frame_id(pcm_frame_id),.pcm_shift(pcm_raw_shift),.pcm_ready(piano_audio_ready),
 .pcm_read_en(pcm_source_en),.pcm_read_addr(pcm_source_addr),.pcm_read_valid(pcm_source_valid),
 .pcm_dry_l(pcm_source_l),.pcm_dry_r(pcm_source_r),.pcm_send_l(pcm_source_send_l),.pcm_send_r(pcm_source_send_r),
 .fm_valid(fm_bank_valid),.fm_left(fm_bank_left),.fm_right(fm_bank_right),.stereo_width(channel_stereo_width),
 .fm_gain(fm_bank_gain),.fm_send(fm_send_gain),.fm_master(fm_master),.preset_id(scene_preset),
 .bass_bypass(scene_bypass),.bass_alpha_q15(scene_alpha),.master_target_q15(scene_master),.mute(scene_mute),
 .front_k_q15(scene_k),.front_b_q15(scene_b),.audio_valid(hybrid_valid),
 .audio_ready(audio_dma_ready&&hybrid_enabled),.audio_data(hybrid_data),.initializing(scene_initializing),
 .faults(hybrid_faults),.saturations(hybrid_saturations),.output_frame_id(),.canceled_pcm_frames(canceled_pcm_frames));
// 512 atomic eight-channel S24-in32 frames (16 KiB,11.6ms); DDR remains PCM16.
wire audio_pll_clk;
wire [1:0] audio_pll_locked;
audio_pll_clock u_audio_clock(.ref_clk(HCLK),.resetn(core_reset_n),
 .audio_clk(audio_pll_clk),.locked(audio_pll_locked));
audio_frame_transport8 #(.FIFO_BITS(9),.CPU_HEADPHONE_COPY(1)) u_audio(
    .pclk(APB1PCLK), .presetn(APB1PRESET),
    .audio_clk(audio_pll_clk),.audio_locked(audio_pll_locked),
    .psel(audio_reg_sel), .penable(audio_reg_en), .pwrite(audio_reg_write),
    .paddr(audio_reg_addr[7:0]), .pstrb(audio_reg_strb), .pwdata(audio_reg_wdata),
    .prdata(audio_reg_rdata), .pready(audio_reg_ready), .pslverr(audio_reg_error),
    .es_bck(ES_BCK), .es_ws(ES_WS), .es_sd({ES_SD3,ES_SD2,ES_SD1,ES_SD0}),.network_sd(network_audio_sd),.network_ws(network_audio_ws),
    .es_scl(m1_scl_in),.es_sda(m1_sda_in),.es_chip_en(ES_CHIP_EN),
    .dma_valid(audio_dma_valid),.dma_data(audio_dma_data),.dma_ready(audio_dma_ready)
);

wire memory_clk,ddr_user_clk,ddr_pll_lock,ddr_pll_stop,ddr_init,sd_fast_clk;
reg [1:0] sd_reset_sync;
wire sd_reset_async=core_reset_n && ddr_pll_lock;
always @(posedge HCLK or negedge sd_reset_async) begin
 if(!sd_reset_async) sd_reset_sync<=0;
 else sd_reset_sync<={sd_reset_sync[0],1'b1};
end
wire sd_resetn=sd_reset_sync[1];
// Release mailbox/arbiter/RX state on their own 100MHz clock, after the Host
// reset has released. Host registers also release on their local SD_FAST clock.
reg [1:0] sd_bus_reset_sync;
always @(posedge sd_fast_clk or negedge sd_resetn) begin
 if(!sd_resetn) sd_bus_reset_sync<=0;
 else sd_bus_reset_sync<={sd_bus_reset_sync[0],1'b1};
end
wire sd_bus_resetn=sd_bus_reset_sync[1];
wire sd_host_resetn;
reset_delay_cells u_sd_host_reset_delay(.resetn_in(sd_bus_resetn),.resetn_out(sd_host_resetn));
wire sd_ddr_resetn;
sd_local_reset u_sd_ddr_reset(.clk(sd_fast_clk),.async_resetn(sd_resetn),.resetn(sd_ddr_resetn));
wire request,request_write,acknowledge,dma_enable;
wire [28:0] request_addr,ddr_cmd_addr;
wire [255:0] request_data,response_data,ddr_wr_data,ddr_rd_data;
wire ddr_cmd_ready,ddr_cmd_en,ddr_wr_ready,ddr_wr_en,ddr_wr_end,ddr_rd_valid;
wire [2:0] ddr_cmd;
wire [31:0] dma_haddr,dma_hwdata,dma_hrdata;
wire [1:0] dma_htrans,dma_hresp;
wire [2:0] dma_hsize;
wire dma_hwrite,dma_hready;


wire [28:0] piano_request_addr;
wire [255:0] piano_response;
wire piano_request,piano_ack;
wire piano_request1,piano_ack1,piano_native_ack0,piano_native_ack1;
wire [28:0] piano_request_addr1;
wire [255:0] piano_response1,piano_native_response0,piano_native_response1;
ddr_voice_response u_piano_response0(.clk(APB1PCLK),.resetn(APB1PRESET),
 .acknowledge(piano_native_ack0),.response_data(piano_native_response0),.ack(piano_ack),.data(piano_response));
ddr_voice_response u_piano_response1(.clk(APB1PCLK),.resetn(APB1PRESET),
 .acknowledge(piano_native_ack1),.response_data(piano_native_response1),.ack(piano_ack1),.data(piano_response1));
apb_piano_poly128 #(.EXTERNAL_FRAME(1),.ORCH_LPF(1),.SAMPLE_FRAC(8),.PCM_SPATIAL(1),.SOURCE_SNAPSHOT(1),.LPF_COEFF_FILE("src/orchestra_lpf_coeff.mem")) u_piano(
    .pclk(APB1PCLK),.presetn(APB1PRESET),.frame_tick(common_frame_tick),.psel(piano_select),.penable(APB1PENABLE),.stereo_width(channel_stereo_width),
    .pcm_pan_l(channel_pan_l),.pcm_pan_r(channel_pan_r),.pcm_send(channel_send),
    .pwrite(APB1PWRITE),.paddr(APB1PADDR[7:0]),.pstrb(APB1PSTRB),.pwdata(APB1PWDATA),
    .prdata(piano_prdata),.pready(piano_pready),.pslverr(piano_pslverr),
    .request0(piano_request),.request_addr0(piano_request_addr),.acknowledge0(piano_ack),.response_data0(piano_response),
    .request1(piano_request1),.request_addr1(piano_request_addr1),.acknowledge1(piano_ack1),.response_data1(piano_response1),
    .enabled(piano_enabled),.audio_valid(piano_audio_valid),.audio_data(piano_audio_data),.audio_ready(piano_audio_ready),
    .raw_left(pcm_raw_left),.raw_right(pcm_raw_right),.raw_send_left(pcm_raw_send_left),.raw_send_right(pcm_raw_send_right),.raw_shift(pcm_raw_shift),
    .source_read_en(pcm_source_en),.source_read_addr(pcm_source_addr),.source_read_valid(pcm_source_valid),
    .source_dry_l(pcm_source_l),.source_dry_r(pcm_source_r),.source_send_l(pcm_source_send_l),.source_send_r(pcm_source_send_r),
    .output_frame_id(pcm_frame_id),.output_frame_valid(pcm_frame_valid)
);
Gowin_PLL u_ddr_pll(
    .clkin(HCLK),.init_clk(HCLK),.enclk0(1'b1),.enclk1(1'b1),.enclk2(ddr_pll_stop),
    .clkout0(sd_fast_clk),.clkout1(),.clkout2(memory_clk),.lock(ddr_pll_lock),.reset(!core_reset_n)
);
DDR3_Memory_Interface_Top u_ddr3(
    .clk(HCLK),.pll_stop(ddr_pll_stop),.memory_clk(memory_clk),.pll_lock(ddr_pll_lock),
    .rst_n(core_reset_n),.clk_out(ddr_user_clk),.ddr_rst(),.init_calib_complete(ddr_init),
    .cmd_ready(ddr_cmd_ready),.cmd(ddr_cmd),.cmd_en(ddr_cmd_en),.addr(ddr_cmd_addr),
    .wr_data_rdy(ddr_wr_ready),.wr_data(ddr_wr_data),.wr_data_en(ddr_wr_en),
    .wr_data_end(ddr_wr_end),.wr_data_mask(32'b0),
    .rd_data(ddr_rd_data),.rd_data_valid(ddr_rd_valid),.rd_data_end(),
    .sr_req(1'b0),.ref_req(1'b0),.sr_ack(),.ref_ack(),.burst(1'b0),
    .O_ddr_addr(ddr_addr),.O_ddr_ba(ddr_bank),.O_ddr_cs_n(ddr_cs),
    .O_ddr_ras_n(ddr_ras),.O_ddr_cas_n(ddr_cas),.O_ddr_we_n(ddr_we),
    .O_ddr_clk(ddr_ck),.O_ddr_clk_n(ddr_ck_n),.O_ddr_cke(ddr_cke),
    .O_ddr_odt(ddr_odt),.O_ddr_reset_n(ddr_reset_n),.O_ddr_dqm(ddr_dm),
    .IO_ddr_dq(ddr_dq),.IO_ddr_dqs(ddr_dqs),.IO_ddr_dqs_n(ddr_dqs_n)
);
ddr_poly128_bridge u_ddr_command(
    .clk(ddr_user_clk),.resetn(core_reset_n),.init_done(ddr_init),
    .request0(request),.write0(request_write),.addr0(request_addr),
    .data0(request_data),.ack0(acknowledge),.response0(response_data),
    .request1(piano_request),.addr1(piano_request_addr),.ack1(piano_native_ack0),.response1(piano_native_response0),
    .request2(piano_request1),.addr2(piano_request_addr1),.ack2(piano_native_ack1),.response2(piano_native_response1),
    .cmd_ready(ddr_cmd_ready),.cmd(ddr_cmd),.cmd_en(ddr_cmd_en),.addr(ddr_cmd_addr),
    .wr_ready(ddr_wr_ready),.wr_data(ddr_wr_data),.wr_en(ddr_wr_en),.wr_end(ddr_wr_end),
    .rd_data(ddr_rd_data),.rd_valid(ddr_rd_valid)
);
apb_ddr_audio_bridge #(.ASYNC_SD(1)) u_ddr_bus(
    .pclk(APB1PCLK),.presetn(APB1PRESET),.psel(ddr_reg_sel),.penable(ddr_reg_en),
    .pwrite(ddr_reg_write),.paddr(ddr_reg_addr[7:0]),.pstrb(ddr_reg_strb),.pwdata(ddr_reg_wdata),
    .prdata(ddr_reg_rdata),.pready(ddr_reg_ready),.pslverr(ddr_reg_error),
    .sd_clk(sd_fast_clk),.sd_resetn(sd_ddr_resetn),
    .init_done(ddr_init),.pll_lock(ddr_pll_lock),.dma_enable(dma_enable),
    .haddr(dma_haddr),.htrans(dma_htrans),.hwrite(dma_hwrite),.hsize(dma_hsize),
    .hwdata(dma_hwdata),.hrdata(dma_hrdata),.hready(dma_hready),.hresp(dma_hresp),
    .audio_valid(legacy_audio_valid),.audio_data(legacy_audio_data),.audio_ready(legacy_audio_ready),
    .sd_psel(sd_dma_psel),.sd_penable(sd_dma_penable),.sd_paddr(sd_dma_paddr),
    .sd_prdata(sd_dma_prdata),.sd_pready(sd_dma_pready),.sd_pslverr(sd_dma_pslverr),
    .request(request),.request_write(request_write),.request_addr(request_addr),
    .request_data(request_data),.acknowledge(acknowledge),.response_data(response_data)
);
wire dma_reg_sel,dma_reg_en,dma_reg_write,dma_reg_ready,dma_reg_error;
wire [11:0] dma_reg_addr;wire [31:0] dma_reg_wdata,dma_reg_rdata;
apb_register_slice u_dma_regs(
 .clk(APB1PCLK),.resetn(APB1PRESET),.ssel(dma_select),.sen(APB1PENABLE),
 .swrite(APB1PWRITE),.saddr(APB1PADDR[11:0]),.swdata(APB1PWDATA),.sstrb(4'hf),
 .srdata(dma_prdata),.sready(dma_pready),.serr(dma_pslverr),
 .dsel(dma_reg_sel),.den(dma_reg_en),.dwrite(dma_reg_write),.daddr(dma_reg_addr),.dwdata(dma_reg_wdata),
 .drdata(dma_reg_rdata),.dready(dma_reg_ready),.derr(dma_reg_error));
Gowin_AHB_DMA u_gowin_dma(
    .haddr_mst(dma_haddr),.hburst_mst(),.hbusreq_mst(),.hgrant_mst(1'b1),
    .hlock_mst(),.hprot_mst(),.hrdata_mst(dma_hrdata),.hready_mst(dma_hready),
    .hresp_mst(dma_hresp),.hsize_mst(dma_hsize),.htrans_mst(dma_htrans),
    .hwdata_mst(dma_hwdata),.hwrite_mst(dma_hwrite),
    .hclk(APB1PCLK),.hresetn(APB1PRESET && dma_enable),
    .paddr({20'b0,dma_reg_addr}),.penable(dma_reg_en),.prdata(dma_reg_rdata),
    .pready(dma_reg_ready),.psel(dma_reg_sel),.pslverr(dma_reg_error),
    .pwdata(dma_reg_wdata),.pwrite(dma_reg_write),.pclk(APB1PCLK),
    .presetn(APB1PRESET && dma_enable),.dma_ack(),.dma_req(1'b0),.dma_int()
);

// APB SD Host
wire        sd_clk_o_pad;
wire        sd_cmd_dat_i;
wire        sd_cmd_out_o;
wire        sd_cmd_oe_o;
wire [3:0]  sd_dat_dat_i;
wire [3:0]  sd_dat_out_o;
wire        sd_dat_oe_o;
wire        int_cmd;
wire        int_data;


assign SD_CLK = sd_clk_o_pad;



// APB SD Host inout port
gw_inout_pad sd_cmd (.O(sd_cmd_dat_i),      .I(sd_cmd_out_o),      .IO(SD_CMD),       .E(sd_cmd_oe_o),   .PU(1'b0), .PD(1'b0));
gw_inout_pad sd_d0	(.O(sd_dat_dat_i[0]),   .I(sd_dat_out_o[0]),   .IO(SD_DATA[0]),   .E(sd_dat_oe_o),   .PU(1'b0), .PD(1'b0));
gw_inout_pad sd_d1	(.O(sd_dat_dat_i[1]),   .I(sd_dat_out_o[1]),   .IO(SD_DATA[1]),   .E(sd_dat_oe_o),   .PU(1'b0), .PD(1'b0));
gw_inout_pad sd_d2	(.O(sd_dat_dat_i[2]),   .I(sd_dat_out_o[2]),   .IO(SD_DATA[2]),   .E(sd_dat_oe_o),   .PU(1'b0), .PD(1'b0));
gw_inout_pad sd_d3	(.O(sd_dat_dat_i[3]),   .I(sd_dat_out_o[3]),   .IO(SD_DATA[3]),   .E(sd_dat_oe_o),   .PU(1'b0), .PD(1'b0));


wire cpu_sd_sel,cpu_sd_en,cpu_sd_write,cpu_sd_ready,cpu_sd_error;
wire [7:0] cpu_sd_addr;wire [31:0] cpu_sd_wdata,cpu_sd_rdata;wire [3:0] cpu_sd_strb;
apb_clock_bridge u_sd_cpu_cdc(
 .sclk(APB1PCLK),.sresetn(APB1PRESET),.ssel(sd_select),.sen(APB1PENABLE),
 .swrite(APB1PWRITE),.saddr(APB1PADDR[7:0]),.swdata(APB1PWDATA),.sstrb(APB1PSTRB),
 .srdata(sd_prdata),.sready(sd_pready),.serr(sd_pslverr),
 .dclk(sd_fast_clk),.dresetn(sd_bus_resetn),.dsel(cpu_sd_sel),.den(cpu_sd_en),.dwrite(cpu_sd_write),
 .daddr(cpu_sd_addr),.dwdata(cpu_sd_wdata),.dstrb(cpu_sd_strb),
 .drdata(cpu_sd_rdata),.dready(cpu_sd_ready),.derr(cpu_sd_error)
);
apb_sd_fast_arbiter u_sd_arbiter(
    .clk(sd_fast_clk),.resetn(sd_bus_resetn),.bypass(1'b0),
    .csel(cpu_sd_sel),.cen(cpu_sd_en),.cwrite(cpu_sd_write),.caddr(cpu_sd_addr),
    .cwdata(cpu_sd_wdata),.cstrb(cpu_sd_strb),.crdata(cpu_sd_rdata),.cready(cpu_sd_ready),.cerr(cpu_sd_error),
    .dsel(sd_dma_psel),.den(sd_dma_penable),.daddr(sd_dma_paddr),
    .drdata(sd_dma_prdata),.dready(sd_dma_pready),.derr(sd_dma_pslverr),
    .psel(sd_host_psel),.penable(sd_host_penable),.pwrite(sd_host_pwrite),.paddr(sd_host_paddr),
    .pwdata(sd_host_pwdata),.pstrb(sd_host_pstrb),.prdata(sd_host_prdata),
    .pready(sd_host_pready),.pslverr(sd_host_pslverr)
);


// APB_SD_Host_Top instantiation
APB_SD_Host_Top u_APB_SD_Host_Top
(
    .pclk(sd_fast_clk),
    .presetn(sd_host_resetn),
    .psel(sd_host_psel),
    .penable(sd_host_penable),
    .pwrite(sd_host_pwrite),
    .paddr(sd_host_paddr),
    .pstrb(sd_host_pstrb),
    .pwdata(sd_host_pwdata),
    .prdata(sd_host_prdata),
    .pready(sd_host_pready),
    .pslverr(sd_host_pslverr),
    .sd_cmd_dat_i(sd_cmd_dat_i), 
    .sd_cmd_out_o(sd_cmd_out_o), 
    .sd_cmd_oe_o(sd_cmd_oe_o), 
    .sd_dat_dat_i(sd_dat_dat_i), 
    .sd_dat_out_o(sd_dat_out_o), 
    .sd_dat_oe_o(sd_dat_oe_o), 
    .sd_clk_o_pad(sd_clk_o_pad),
    .sd_clk_i_pad(sd_fast_clk),
    .int_cmd(int_cmd), 
    .int_data(int_data)
);


//Gowin_EMPU_M1 instantiation
Gowin_EMPU_M1_Top u_Gowin_EMPU_M1_Top
(
    .LOCKUP(),
    .HALTED(),
    .EXTINT(4'b0),
    .JTAG_7(JTAG_7),
    .JTAG_9(JTAG_9),
    .UART0RXD(UART0RXD),
    .UART0TXD(UART0TXD),
    .UART1RXD(midi_din_sync[1]),.UART1TXD(),
    .SCLIN(m1_scl_in),.SCLOUT(),.SCLOUTEN(m1_scl_release),
    .SDAIN(m1_sda_in),.SDAOUT(),.SDAOUTEN(m1_sda_release),






    .APB1PADDR(APB1PADDR),
    .APB1PENABLE(APB1PENABLE),
    .APB1PWRITE(APB1PWRITE),
    .APB1PSTRB(APB1PSTRB),
    .APB1PPROT(APB1PPROT),
    .APB1PWDATA(APB1PWDATA),
    .APB1PSEL(APB1PSEL),
    .APB1PRDATA(APB1PRDATA),
    .APB1PREADY(APB1PREADY),
    .APB1PSLVERR(APB1PSLVERR),
    .APB1PCLK(APB1PCLK),
    .APB1PRESET(APB1PRESET),
    .HCLK(HCLK),
    .hwRstn(core_reset_n)
);

endmodule




// gw_inout_pad
module gw_inout_pad
(
    O,
    I,
    IO,
    E,
    PU,
    PD
);

output  O;
input   I;
inout   IO;
input   E;
input   PU;
input   PD;

assign  IO	= E ? I : 1'bz;
assign  O	= IO;
assign  (pull0, pull1) IO = PU ? 1'b1 :
                            PD ? 1'b0 : 1'bz;

endmodule
