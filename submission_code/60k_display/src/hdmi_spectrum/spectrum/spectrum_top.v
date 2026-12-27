`timescale 1ns/1ns
//=============================================================================
//  spectrum_top.v  ---  HDMI 1080p five-region audio display
//
//  Clocks:
//    pixel_clock = 150MHz : 1080p60 timing, renderer, scope/Lissajous stores
//    dsp_clock   = 75MHz: audio resample, Hann window, 8192-pt FFT,
//                             height tables
//    audio_clock : 50MHz PCM domain, source of the PCM samples
//
//  Regions (see spectrum_render.v):
//    (1) stereo spectrum 1280x360   (2) info panel 640x360
//    (3) piano roll 1280x720        (4) waveform 640x360
//                                   (5) Lissajous 640x360
//
//  The keyboard state arrives as an 88-bit bitmap (three MMIO words plus a
//  toggle, 0x2000_0068..0x74) that the firmware re-publishes after every
//  change.  It feeds key_roll's per-frame history, so the piano roll shows
//  exactly when each key was down and the key highlights can never drift.
//
//  USE_TEST_TONE = 1 : internal test tone L=440Hz(A4) R=659.26Hz(E5)
//  USE_TEST_TONE = 0 : real audio from aud_valid/aud_l/aud_r
//=============================================================================
module spectrum_top #(
    parameter integer USE_TEST_TONE = 0,
    parameter integer USE_DDR_BITMAP = 0,
    parameter integer USE_COMPACT_FFT = 0,
    parameter integer USE_DDR_FFT_SAMPLES = 0,
    parameter integer USE_LOGIC_FFT_TABLES = 1
)(
    input  wire        pixel_clock,      // 150MHz
    input  wire        dsp_clock,        // 75MHz
    input  wire        reset,            // common async reset, active high
    input  wire        audio_clock,      // PCM source clock domain
    input  wire        audio_reset_n,    // source-domain reset, active low
    input  wire        aud_valid,
    input  wire [31:0] aud_l,
    input  wire [31:0] aud_r,
    input  wire        aud_gap,
    input  wire        stream_active,   // network PCM receive state (50 MHz domain)

    // key-state bitmap from the network (audio clock domain): the source
    // publishes notes 21..108 as three words plus a toggle after every change
    input  wire [31:0] key_bits0,        // notes 21..52
    input  wire [31:0] key_bits1,        // notes 53..84
    input  wire [31:0] key_bits2,        // notes 85..108 (bits 23:0)
    input  wire        key_tgl,          // flips on every publish

    // Optional pixel-domain bitmap DDR bridge. Addresses use Gowin native
    // x16 units and are always aligned to an eight-word burst.
    input  wire        ddr_calibration_ready,
    input  wire        ddr_calibration_good,
    output wire        ddr_bitmap_ready,
    output wire        ddr_bitmap_error,
    output wire        ddr_req_valid,
    input  wire        ddr_req_ready,
    output wire        ddr_req_write,
    output wire [27:0] ddr_req_addr,
    output wire [127:0] ddr_req_wdata,
    output wire [15:0] ddr_req_wmask,
    input  wire        ddr_rsp_valid,
    input  wire [127:0] ddr_rsp_data,

    // Optional DSP-domain DDR client for the stereo FFT sample ring.
    input wire fft_ddr_calibrated,fft_ddr_fault,
    output wire fft_ddr_req_valid,fft_ddr_req_write,
    input wire fft_ddr_req_ready,
    output wire [27:0] fft_ddr_req_addr,
    output wire [127:0] fft_ddr_req_wdata,
    output wire [15:0] fft_ddr_req_wmask,
    input wire fft_ddr_rsp_valid,
    input wire [127:0] fft_ddr_rsp_data,

    output wire        video_vsync,
    output wire        video_hsync,
    output wire        video_den,
    output wire [23:0] video_pixel_even,
    output wire        dbg_pcm_overflow, // pcm_cdc src overflow (sticky)
    output wire        dbg_fft_wdog,     // FFT IP watchdog fired (sticky)
    output wire        dbg_bars_busy,    // piano-roll FSM overran the blank
    output wire        dbg_scope_busy,   // scope/Lissajous FSM overran the blank
    output wire        video_reset       // pixel-domain reset for the DVI pipeline
);

    //------------------------------------------------------------------
    //  reset synchronizers
    //------------------------------------------------------------------
    wire dsp_reset;
    reset_sync u_dsp_reset(.clk(dsp_clock),.async_reset(reset),.reset(dsp_reset));

    // Pixel-domain reset: one synchronizer per consumer block instead of one
    // net driving ~1.4k loads.  A single net was measured at 6.4 ns of wire
    // delay against a 6.667 ns pixel period (-1.9 ns slack on every load), so
    // each block re-synchronizes the same asynchronous reset locally and the
    // router only has to spread a few hundred loads per net.  Every copy
    // asserts asynchronously and releases 3 pixel edges later.
    wire pixel_reset_vtc /* synthesis syn_keep = 1 */;
    wire pixel_reset_ev /* synthesis syn_keep = 1 */;
    wire pixel_reset_bars /* synthesis syn_keep = 1 */;
    wire pixel_reset_scope /* synthesis syn_keep = 1 */;
    wire pixel_reset_ren /* synthesis syn_keep = 1 */;
    wire pixel_reset_dvi /* synthesis syn_keep = 1 */;

    reset_sync u_pixel_reset_vtc  (.clk(pixel_clock),.async_reset(reset),.reset(pixel_reset_vtc));
    reset_sync u_pixel_reset_ev   (.clk(pixel_clock),.async_reset(reset),.reset(pixel_reset_ev));
    reset_sync u_pixel_reset_bars (.clk(pixel_clock),.async_reset(reset),.reset(pixel_reset_bars));
    reset_sync u_pixel_reset_scope(.clk(pixel_clock),.async_reset(reset),.reset(pixel_reset_scope));
    reset_sync u_pixel_reset_ren  (.clk(pixel_clock),.async_reset(reset),.reset(pixel_reset_ren));
    reset_sync u_pixel_reset_dvi  (.clk(pixel_clock),.async_reset(reset),.reset(pixel_reset_dvi));

    assign video_reset = pixel_reset_dvi;

    //------------------------------------------------------------------
    //  video timing (same 1080p parameters as test_pattern_gen)
    //------------------------------------------------------------------
    wire [13:0] pixel_x, pixel_y;
    wire [13:0] v_pos_now;
    wire        tmg_vsync, tmg_hsync, tmg_den, tmg_line_start;

    video_timing_ctrl video_timing_ctrl_inst0(
        .pixel_clock        (pixel_clock),
        .reset              (pixel_reset_vtc),
        .ext_sync           (1'b0),
        .timing_h_pos       (),
        .timing_v_pos       (v_pos_now),
        .pixel_x            (pixel_x),
        .pixel_y            (pixel_y),
        .video_vsync        (tmg_vsync),
        .video_hsync        (tmg_hsync),
        .video_den          (tmg_den),
        .video_line_start   (tmg_line_start)
    );

    //------------------------------------------------------------------
    //  sync delay: 11 stages = one input register at u_ren + the 9-stage
    //  renderer + one output register feeding the DVI encoders (tb_stream.v
    //  measures the renderer alone: pixel_x -> video_pixel = 9 clocks).
    //------------------------------------------------------------------
    reg [10:0] den_d, hs_d, vs_d;

    always @(posedge pixel_clock or posedge pixel_reset_dvi) begin
        if (pixel_reset_dvi) begin
            den_d <= 11'd0;
            hs_d  <= 11'd0;
            vs_d  <= 11'd0;
        end else begin
            den_d <= {den_d[9:0], tmg_den};
            hs_d  <= {hs_d[9:0],  tmg_hsync};
            vs_d  <= {vs_d[9:0],  tmg_vsync};
        end
    end

    assign video_den   = den_d[10];
    assign video_hsync = hs_d[10];
    assign video_vsync = vs_d[10];

    //------------------------------------------------------------------
    //  renderer I/O registers: pixel_x/pixel_y now only ever drive flops at
    //  the u_ren boundary, and video_pixel_even is a flop on the way to the
    //  DVI TMDS encoders.  These were the last two pixel-clock families
    //  (video_timing_ctrl/v_pos -> u_ren/ys_1q -0.066 ns; u_ren/video_pixel
    //  -> u_dvi q_ones/balance -0.051 ns): a 14-bit counter bus and a 24-bit
    //  pixel bus crossing the chip now end in local flops, not logic.
    //------------------------------------------------------------------
    reg [13:0] px_s, py_s;
    reg line_start_s;

    always @(posedge pixel_clock or posedge pixel_reset_ren) begin
        if (pixel_reset_ren) begin
            px_s <= 14'd0;
            py_s <= 14'd0;
            line_start_s <= 1'b0;
        end else begin
            px_s <= pixel_x;
            py_s <= pixel_y;
            line_start_s <= tmg_line_start;
        end
    end

    wire [23:0] video_pixel_ren;
    reg  [23:0] video_pixel_q;

    always @(posedge pixel_clock or posedge pixel_reset_dvi) begin
        if (pixel_reset_dvi) video_pixel_q <= 24'd0;
        else                 video_pixel_q <= video_pixel_ren;
    end

    assign video_pixel_even = video_pixel_q;

    //------------------------------------------------------------------
    //  vertical blank window: v_pos 1121..1124 + 0..40 of the next frame
    //  (visible rows are 41..1120).  Both frame FSMs run only in here.
    //------------------------------------------------------------------
    wire blank_raw = (v_pos_now > 14'd1120) || (v_pos_now < 14'd41);
    reg  blank_d1, blank_d2;
    always @(posedge pixel_clock or posedge pixel_reset_vtc) begin
        if (pixel_reset_vtc) begin
            blank_d1 <= 1'b0;
            blank_d2 <= 1'b0;
        end else begin
            blank_d1 <= blank_raw;
            blank_d2 <= blank_d1;
        end
    end
    wire blank = blank_d1;                        // FSM hard stop
    wire frame_start = blank_d1 & ~blank_d2;      // 1-cycle pulse

    //==================================================================
    //  dsp clock domain: audio -> 16-bit samples
    //==================================================================
    wire [15:0] samp_l, samp_r;
    wire samp_we;
    wire samp_gap;
    wire [15:0] sine_l, sine_r;
    wire [9:0]  sin_addr_l, sin_addr_r;
    wire [4:0]  level_l_px, level_r_px;

    audio_level_meter u_audio_level_meter (
        .dsp_clk (dsp_clock), .dsp_reset (dsp_reset),
        .samp_we (samp_we), .samp_l (samp_l), .samp_r (samp_r),
        .pixel_clk (pixel_clock), .pixel_reset (pixel_reset_ren),
        .level_l_px (level_l_px), .level_r_px (level_r_px)
    );

    wire pcm_overflow;
    wire fft_wdog_dsp;

    // Only the external (network PCM) source remains; the internal test
    // tone generator was removed (USE_TEST_TONE must be 0). The named block
    // keeps the "g_ext.u_pcm_cdc" hierarchy that fm6_60k.sdc constrains.
    generate if (1) begin : g_ext
        pcm_cdc u_pcm_cdc(
            .src_clk(audio_clock),.src_reset_n(audio_reset_n),
            .src_valid(aud_valid),.src_l(aud_l),.src_r(aud_r),
            .src_gap(aud_gap),
            .dst_clk(dsp_clock),.dst_reset_n(!dsp_reset),
            .dst_valid(samp_we),.dst_l(samp_l),.dst_r(samp_r),.dst_gap(samp_gap),
            .src_overflow(pcm_overflow)
        );
    end endgenerate
    assign sin_addr_l = 10'd0;
    assign sin_addr_r = 10'd0;

    //--- FFT-domain tables -------------------------------------------------
    wire [11:0] hann_addr, bnote_addr;
    wire [15:0] hann_data;
    wire [6:0]  bnote_data;
    wire [5:0]  l2_addr, l2_data;

    spectrum_tables_dsp #(.USE_TEST_TONE (0),
                          .USE_LOGIC_BIN_NOTE(USE_LOGIC_FFT_TABLES)) u_tab_dsp(
        .clk            (dsp_clock),
        .hann_addr      (hann_addr),
        .hann_data      (hann_data),
        .bnote_addr     (bnote_addr),
        .bnote_data     (bnote_data),
        .l2_addr        (l2_addr),
        .l2_data        (l2_data),
        .sine_addr_l    (sin_addr_l),
        .sine_addr_r    (sin_addr_r),
        .sine_data_l    (sine_l),
        .sine_data_r    (sine_r)
    );

    //--- FFT engine + Gowin FFT IP -----------------------------------------
    wire        fft_start;
    wire [15:0] fft_xn_re, fft_xn_im;
    wire [12:0] f_idx;
    wire [15:0] f_re, f_im;
    wire        f_sod, f_ipd, f_eod, f_busy, f_soud, f_opd, f_eoud;
    wire [6:0]  dsp_addr;
    wire [7:0]  dsp_h_l, dsp_h_r;
    wire fft_input_valid,sample_write_valid,sample_read_valid,sample_read_ready,sample_read_rsp_valid;
    wire [12:0] sample_write_index,sample_read_index;
    wire [15:0] sample_write_l,sample_write_r;
    wire [31:0] sample_read_rsp_data;
    wire sample_store_fault;
    // FFT samples always stay in the on-chip ring (the DDR sample store
    // was removed; USE_DDR_FFT_SAMPLES must be 0).
    wire fft_engine_reset=dsp_reset;

    fft_engine #(.USE_DDR_SAMPLE_STORE(0),
                 .USE_REGISTER_TABLES(USE_LOGIC_FFT_TABLES)) u_eng(
        .clk        (dsp_clock),
        .clk_pix    (pixel_clock),
        .reset      (fft_engine_reset),
        .pixel_reset(pixel_reset_ren),
        .samp_l     (samp_l),
        .samp_r     (samp_r),
        .samp_we    (samp_we),
        .samp_gap   (samp_gap),
        .hann_addr  (hann_addr),
        .hann_data  (hann_data),
        .bnote_addr (bnote_addr),
        .bnote_data (bnote_data),
        .l2_addr    (l2_addr),
        .l2_data    (l2_data),
        .fft_start  (fft_start),
        .fft_xn_re  (fft_xn_re),
        .fft_xn_im  (fft_xn_im),
        .fft_idx    (f_idx),
        .fft_xk_re  (f_re),
        .fft_xk_im  (f_im),
        .fft_ipd    (f_ipd),
        .fft_opd    (f_opd),
        .fft_busy   (f_busy),
        .fft_eoud   (f_eoud),
        .dsp_addr   (dsp_addr),
        .dsp_h_l    (dsp_h_l),
        .dsp_h_r    (dsp_h_r),
        .wdog_hit   (fft_wdog_dsp),
        .sample_write_valid(sample_write_valid),.sample_write_index(sample_write_index),
        .sample_write_l(sample_write_l),.sample_write_r(sample_write_r),
        .sample_store_fault(sample_store_fault),
        .sample_read_valid(sample_read_valid),.sample_read_ready(sample_read_ready),
        .sample_read_index(sample_read_index),.sample_read_rsp_valid(sample_read_rsp_valid),
        .sample_read_rsp_data(sample_read_rsp_data),.fft_input_valid(fft_input_valid)
    );

    assign dbg_pcm_overflow = pcm_overflow;
    assign dbg_fft_wdog     = fft_wdog_dsp | sample_store_fault;

    reg fft_rst_local;
    always @(posedge dsp_clock) fft_rst_local <= fft_engine_reset;

    // Compact 8192-point FFT (the vendor FFT_8192 core was removed).
    FFT_8192_compact #(.INPUT_STALLABLE(0)) u_fft(
        .idx(f_idx),.xk_re(f_re),.xk_im(f_im),.sod(f_sod),.ipd(f_ipd),.eod(f_eod),
        .busy(f_busy),.soud(f_soud),.opd(f_opd),.eoud(f_eoud),
        .xn_re(fft_xn_re),.xn_im(fft_xn_im),.xn_valid(fft_input_valid),
        .start(fft_start),.clk(dsp_clock),.rst(fft_rst_local));

    assign sample_read_ready=0;assign sample_read_rsp_valid=0;assign sample_read_rsp_data=0;
    assign sample_store_fault=0;assign fft_ddr_req_valid=0;assign fft_ddr_req_write=0;
    assign fft_ddr_req_addr=0;assign fft_ddr_req_wdata=0;assign fft_ddr_req_wmask=0;

    //==================================================================
    //  pixel clock domain: note events, bar store, scope, renderer
    //==================================================================
    wire [127:0] key_state_px;           // key-down bitmap (pixel domain)
    wire [127:0] key_held_px;            // latched state of the drawn frame

    // Bits 95:88 of the snapshot carry the playout status byte published by
    // the top level with the key bitmap (see ethernet_hdmi_top key_pub2).
    key_state_cdc #(.PAYLOAD_BITS(96)) u_key_cdc(
        .src_toggle (key_tgl),
        .src_bits0  (key_bits0),
        .src_bits1  (key_bits1),
        .src_bits2  (key_bits2),
        .dst_clk      (pixel_clock),
        .dst_reset_n  (!pixel_reset_ev),
        .dst_bits     (key_state_px)
    );

    wire [7:0]  status_px = key_state_px[95:88];

    wire [10:0] map_addr;
    wire [31:0] map_data;

    piano_map_rom u_pmap(
        .clk  (pixel_clock),
        .addr (map_addr),
        .data (map_data)
    );

    wire [11:0] hist_addr_a, hist_addr_b;
    wire [7:0]  hist_data_a, hist_data_b;
    wire [7:0]  hist_now;

    key_roll u_bars(
        .clk        (pixel_clock),
        .reset      (pixel_reset_bars),
        .blank      (blank),
        .frame_start(frame_start),
        .key_state  (key_state_px),
        .key_held   (key_held_px),
        .raddr_a    (hist_addr_a),
        .rdata_a    (hist_data_a),
        .raddr_b    (hist_addr_b),
        .rdata_b    (hist_data_b),
        .frame_no   (hist_now),
        .dbg_busy   (dbg_bars_busy)
    );

    wire [9:0]  wav_addr;
    wire [15:0] wav_l, wav_r;
    wire [12:0] lis_addr;
    wire [15:0] lis_new, lis_old;
    reg lis_scan_valid_q, lis_scan_row_start_q;
    reg [8:0] lis_scan_row_q;
    reg [4:0] lis_scan_col_q;

    always @(posedge pixel_clock or posedge pixel_reset_scope) begin
        if (pixel_reset_scope) begin
            lis_scan_valid_q <= 1'b0;
            lis_scan_row_start_q <= 1'b0;
            lis_scan_row_q <= 9'd0;
            lis_scan_col_q <= 5'd0;
        end else begin
            // Match the renderer's registered coordinate input exactly.
            // lis_addr is generated from px_s/py_s and then registered inside
            // spectrum_render, so deriving cache hints from raw timing
            // coordinates would put the cache column one pixel ahead.
            lis_scan_valid_q <= (py_s >= 14'd720) && (py_s < 14'd1080) &&
                                (px_s >= 14'd1280) && (px_s < 14'd1920);
            // pixel_x is clamped to zero throughout horizontal blanking.
            // Repeated starts can reset scan_burst while a DDR response is
            // in flight and put that response into the wrong cache lanes.
            // Use the timing controller's single-cycle start, delayed with
            // the renderer coordinates, so each row is prefetched once.
            lis_scan_row_start_q <= line_start_s &&
                                    (py_s >= 14'd720) && (py_s < 14'd1080);
            lis_scan_row_q <= py_s - 14'd720;
            lis_scan_col_q <= (px_s - 14'd1280) >> 5;
        end
    end

    scope_buffers #(.USE_DDR(USE_DDR_BITMAP)) u_scope(
        .clk        (pixel_clock),
        .reset      (pixel_reset_scope),
        .blank      (blank),
        .frame_start(frame_start),
        .samp_we    (samp_we),
        .samp_l     (samp_l),
        .samp_r     (samp_r),
        .wav_addr   (wav_addr),
        .wav_l      (wav_l),
        .wav_r      (wav_r),
        .lis_addr   (lis_addr),
        .lis_new    (lis_new),
        .lis_old    (lis_old),
        .lis_scan_valid(lis_scan_valid_q),
        .lis_scan_row_start(lis_scan_row_start_q),
        .lis_scan_row(lis_scan_row_q),
        .lis_scan_col(lis_scan_col_q),
        .ddr_calibration_ready(ddr_calibration_ready),
        .ddr_calibration_good(ddr_calibration_good),
        .ddr_bitmap_ready(ddr_bitmap_ready),
        .ddr_bitmap_error(ddr_bitmap_error),
        .ddr_req_valid(ddr_req_valid),
        .ddr_req_ready(ddr_req_ready),
        .ddr_req_write(ddr_req_write),
        .ddr_req_addr(ddr_req_addr),
        .ddr_req_wdata(ddr_req_wdata),
        .ddr_req_wmask(ddr_req_wmask),
        .ddr_rsp_valid(ddr_rsp_valid),
        .ddr_rsp_data(ddr_rsp_data),
        .dbg_busy   (dbg_scope_busy)
    );

    // Peak-hold shadow of the display-height tables (pixel domain).
    wire [7:0] peak_h_l, peak_h_r;
    spectrum_peak_hold u_peak(
        .clk     (pixel_clock),
        .reset   (pixel_reset_ren),
        .rd_addr (dsp_addr),
        .pixel_x (px_s),
        .pixel_y (py_s),
        .h_l     (dsp_h_l),
        .h_r     (dsp_h_r),
        .peak_l  (peak_h_l),
        .peak_r  (peak_h_r)
    );

    spectrum_render u_ren(
        .clk         (pixel_clock),
        .reset       (pixel_reset_ren),
        .pixel_x     (px_s),
        .pixel_y     (py_s),
        .map_addr    (map_addr),
        .map_data    (map_data),
        .hist_addr_a (hist_addr_a),
        .hist_data_a (hist_data_a),
        .hist_addr_b (hist_addr_b),
        .hist_data_b (hist_data_b),
        .key_held    (key_held_px),
        .hist_now    (hist_now),
        .dsp_addr    (dsp_addr),
        .dsp_h_l     (dsp_h_l),
        .dsp_h_r     (dsp_h_r),
        .peak_h_l    (peak_h_l),
        .peak_h_r    (peak_h_r),
        .wav_addr    (wav_addr),
        .wav_l       (wav_l),
        .wav_r       (wav_r),
        .lis_addr    (lis_addr),
        .lis_new     (lis_new),
        .lis_old     (lis_old),
        .stream_active (stream_active),
        .audio_level_l (level_l_px),
        .audio_level_r (level_r_px),
        .buf_level     (status_px[4:0]),
        .underrun_recent (status_px[5]),
        .ddr_ok        (status_px[6]),
        .ddr_fault     (status_px[7]),
        .video_pixel (video_pixel_ren)
    );

endmodule
