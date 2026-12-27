`timescale 1ns/1ps
// Startup-only PLL substitute: deterministic 150/750/75/125/25 MHz clocks.
// It exercises top-level qualification and reset edge sequencing, not PLLA or PLL_INIT behavior.
module Gowin_PLL(input clkin, output reg lock,
 output reg clkout0, output reg clkout1, output reg clkout2, output reg clkout3,
 output reg clkout4, output reg clkout5);
 initial begin lock=0; clkout0=0; clkout1=0; clkout2=0; clkout3=0; clkout4=0; clkout5=0; #100 lock=1; end
 always #3.333333 clkout0=~clkout0;
 // Physical CLKOUT2 reset clock model: rising edge +100 ps; falling edge
 // remains aligned with the pixel clock, matching duty fine adjustment.
 always @(posedge clkout0) begin #0.100 clkout5=1'b1; end
 always @(negedge clkout0) clkout5=1'b0;
 always #0.666667 clkout1=~clkout1;
 always #6.666667 clkout2=~clkout2;
 always #4.000000 clkout3=~clkout3;
 always #20.000000 clkout4=~clkout4;
endmodule

module rtl8211f_control #(parameter integer CLK_HZ=125000000)(
 input sys_clk50, input arst_n, output reg phy_rst_n,
 output [4:0] miim_phyad, output [4:0] miim_regad, output [15:0] miim_wrdata,
 output miim_wren, output miim_rden, input [15:0] miim_rddata, input miim_rddata_valid,
 input miim_busy, output speedis1000, output speedis10, output duplex_status,
 output link_up, output ready);
 assign miim_phyad=0; assign miim_regad=0; assign miim_wrdata=0;
 assign miim_wren=0; assign miim_rden=0; assign speedis1000=0; assign speedis10=0;
 assign duplex_status=0; assign link_up=0; assign ready=0;
 wire control_clk = sys_clk50;
 always @(posedge control_clk or negedge arst_n) if(!arst_n) phy_rst_n<=0; else phy_rst_n<=1;
endmodule

module Triple_Speed_Ethernet_MAC_Top(
 input rstn,input clk,input gtx_clk,input rgmii_rxc,input rgmii_rx_ctl,input [3:0] rgmii_rxd,
 output rgmii_txc,output rgmii_tx_ctl,output [3:0] rgmii_txd,input speedis1000,input speedis10,input duplex_status,
 output rx_mac_clk,output rx_mac_valid,output [7:0] rx_mac_data,output rx_mac_last,output rx_mac_error,
 output rx_statistics_valid,output [27:0] rx_statistics_vector,output tx_mac_clk,input tx_mac_valid,
 input [7:0] tx_mac_data,input tx_mac_last,input tx_mac_error,output tx_mac_ready,
 output tx_collision,output tx_retransmit,output tx_statistics_valid,output [27:0] tx_statistics_vector,
 input rx_fcs_fwd_ena,input rx_jumbo_ena,output rx_pause_req,output [15:0] rx_pause_val,
 input tx_fcs_fwd_ena,input tx_ifg_delay_ena,input [7:0] tx_ifg_delay,input tx_pause_req,
 input [15:0] tx_pause_val,input [47:0] tx_pause_source_addr,
 input [4:0] miim_phyad,input [4:0] miim_regad,input [15:0] miim_wrdata,input miim_wren,input miim_rden,
 output [15:0] miim_rddata,output miim_rddata_valid,output miim_busy,output mdc,input mdio_in,
 output mdio_out,output mdio_oen);
 assign rgmii_txc=gtx_clk; assign rgmii_tx_ctl=0; assign rgmii_txd=0;
 // The MAC receive-side user clock follows PHY RGMII RXC; keep it independent
 // of GTX so startup tests can stop RXC and verify the RX-domain reset release.
 assign rx_mac_clk=rgmii_rxc; assign rx_mac_valid=0; assign rx_mac_data=0; assign rx_mac_last=0; assign rx_mac_error=0;
 assign rx_statistics_valid=0; assign rx_statistics_vector=0; assign tx_mac_clk=gtx_clk; assign tx_mac_ready=1;
 assign tx_collision=0; assign tx_retransmit=0; assign tx_statistics_valid=0; assign tx_statistics_vector=0;
 assign rx_pause_req=0; assign rx_pause_val=0; assign miim_rddata=0; assign miim_rddata_valid=0;
 assign miim_busy=0; assign mdc=0; assign mdio_out=1; assign mdio_oen=1;
endmodule

module udp_payload_rx #(parameter [47:0] LOCAL_MAC=0,parameter [31:0] LOCAL_IP=0,parameter [15:0] UDP_PORT=0)(
 input clk,input rst_n,input [7:0] rx_data,input rx_valid,input rx_last,input rx_error,output rx_ready,
 output [7:0] payload_data,output payload_valid,input payload_ready,output [15:0] payload_length,
 output payload_last,output packet_drop);
 assign rx_ready=1;assign payload_data=0;assign payload_valid=0;assign payload_length=0;assign payload_last=0;assign packet_drop=0;
endmodule
module pcm_udp_ingress(input clk,input rst_n,input [7:0] payload_data,input payload_valid,output payload_ready,
 input [15:0] payload_length,input payload_last,output [31:0] pcm_data,output pcm_valid,input pcm_ready,
 output pcm_last,output pcm_gap,output [31:0] key_bits0,output [31:0] key_bits1,output [31:0] key_bits2,output key_tgl,
 output seq_gap,output [31:0] seq_gap_count);
 assign payload_ready=1;assign pcm_data=0;assign pcm_valid=0;assign pcm_last=0;assign pcm_gap=0;
 assign key_bits0=0;assign key_bits1=0;assign key_bits2=0;assign key_tgl=0;assign seq_gap=0;assign seq_gap_count=0;
endmodule
module pcm_playout #(parameter integer PREFILL_FRAMES=256,parameter integer LEVEL_WIDTH=11,
 parameter integer ADAPTIVE_RATE=0, parameter integer LOW_WATERMARK=512,
 parameter integer HIGH_WATERMARK=1024, parameter integer JITTER_GUARD=0,
 parameter integer LOW_GUARD=896, parameter integer HIGH_GUARD=2944,
 parameter integer LOW_GUARD_EXIT=1344, parameter integer HIGH_GUARD_EXIT=2304,
 parameter integer LOW_GUARD2=0)(input clk,input rst_n,input [31:0] m_data,input m_gap,input m_valid,output m_ready,
 input [LEVEL_WIDTH-1:0] fifo_level,output [31:0] pcm_l,output [31:0] pcm_r,output pcm_valid,
 output pcm_gap,output underrun,output stream_active,output [31:0] underrun_count);
 assign m_ready=1;assign pcm_l=0;assign pcm_r=0;assign pcm_valid=0;assign pcm_gap=0;assign underrun=0;assign stream_active=0;
 assign underrun_count=0;
endmodule
module arp_reply #(parameter [47:0] LOCAL_MAC=0,parameter [31:0] LOCAL_IP=0)(input clk,input rst_n,
 input [7:0] rx_data,input rx_valid,input rx_last,input rx_error,output [7:0] tx_data,
 output tx_valid,output tx_last,input tx_ready);
 assign tx_data=0;assign tx_valid=0;assign tx_last=0;
endmodule
module mac_tx_frame(input clk,input rst_n,input [8:0] s_data,input s_valid,output s_ready,
 output [7:0] tx_data,output tx_valid,output tx_last,input tx_ready);
 assign s_ready=1;assign tx_data=0;assign tx_valid=0;assign tx_last=0;
endmodule
module spectrum_top #(parameter USE_TEST_TONE=0, parameter USE_DDR_BITMAP=0,
 parameter USE_COMPACT_FFT=0, parameter USE_DDR_FFT_SAMPLES=0,
 parameter USE_LOGIC_FFT_TABLES=1)(input pixel_clock,input dsp_clock,input reset,input audio_clock,
 input audio_reset_n,input aud_valid,input [31:0] aud_l,input [31:0] aud_r,input aud_gap,output video_reset,
 output video_vsync,output video_hsync,output video_den,output [23:0] video_pixel_even,
 output dbg_pcm_overflow,output dbg_fft_wdog,input [31:0] key_bits0,input [31:0] key_bits1,
 input [31:0] key_bits2,input key_tgl,input stream_active,
 input ddr_calibration_ready,input ddr_calibration_good,
 output ddr_bitmap_ready,output ddr_bitmap_error,output ddr_req_valid,input ddr_req_ready,
 output ddr_req_write,output [27:0] ddr_req_addr,output [127:0] ddr_req_wdata,output [15:0] ddr_req_wmask,
 input ddr_rsp_valid,input [127:0] ddr_rsp_data,
 input fft_ddr_calibrated,input fft_ddr_fault,output fft_ddr_req_valid,output fft_ddr_req_write,
 input fft_ddr_req_ready,output [27:0] fft_ddr_req_addr,output [127:0] fft_ddr_req_wdata,
 output [15:0] fft_ddr_req_wmask,input fft_ddr_rsp_valid,input [127:0] fft_ddr_rsp_data,
 output dbg_bars_busy,output dbg_scope_busy);
 assign video_reset=reset;assign video_vsync=0;assign video_hsync=0;assign video_den=0;
 assign video_pixel_even=0;assign dbg_pcm_overflow=0;assign dbg_fft_wdog=0;
 assign ddr_bitmap_ready=0;assign ddr_bitmap_error=0;assign ddr_req_valid=0;assign ddr_req_write=0;
 assign ddr_req_addr=0;assign ddr_req_wdata=0;assign ddr_req_wmask=0;
 assign fft_ddr_req_valid=0;assign fft_ddr_req_write=0;assign fft_ddr_req_addr=0;
 assign fft_ddr_req_wdata=0;assign fft_ddr_req_wmask=0;
 assign dbg_bars_busy=0;assign dbg_scope_busy=0;
endmodule
