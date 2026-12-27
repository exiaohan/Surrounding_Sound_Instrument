`timescale 1ns/1ns
//=============================================================================
//  spectrum_render.v  ---  1920x1080 five-region renderer
//
//  Five-region layout:
//    (1) x    0..1279, y   0..359  stereo spectrum, L up / R down, shared
//                                  centre line, no piano, no note names
//    (2) x 1280..1919, y   0..359  information panel (dark, reserved)
//    (3) x    0..1279, y 360..1079 piano roll: track y360..929 (note bars
//                                  scroll up and leave at the top), real
//                                  88-key keyboard y930..1079
//    (4) x 1280..1919, y 360..719  waveform scope
//    (5) x 1280..1919, y 720..1079 Lissajous figure
//
//  Pipeline: one pixel per clock, 9 clocks of latency (spectrum_top delays
//  den/hsync/vsync by 9).  Stage k holds the data of the pixel that entered
//  k cycles earlier:
//    cyc1 px_r/py_r    : addresses for the map ROM / FFT tables / history
//    cyc2 _2 registers : ROM/table/scope data out; history byte addresses
//                        and the row's bit index driven
//    cyc3 leaf logic   : history bit + key-held highlight, in-range flags,
//                        spectrum/waveform/keyboard pre-decode
//    cyc4 _4 registers : history bits, notes, envelope compares
//    cyc5 _5 registers : selects + layer colours (evaluated in cyc4)
//    cyc6 _6 registers : note group (winner select runs in cyc5)
//    cyc7 _7 registers : bar palette + bar flag
//    cyc8 _8 registers : bar colour
//    cyc9              : region mux + panel borders -> video_pixel
//  The history leaf is a single byte read plus an 8:1 bit pick and the
//  key-held mux, so the BSRAM DO cone is ~3 levels and every later stage is
//  a plain flop-to-flop mux.  (The old slot store needed a DO -> compare ->
//  priority -> winner -> multiply chain across cyc3..cyc7.)
//  Rationale: the original single-cycle evaluation of six 36-bit bar words
//  was 18 ns of logic at the slow corner (video_pixel could not meet
//  150 MHz).  Every register-to-register cone here is a few LUT levels.
//=============================================================================
module spectrum_render (
    input  wire        clk,
    input  wire        reset,

    input  wire [13:0] pixel_x,
    input  wire [13:0] pixel_y,

    // piano key-lane map ROM (sync read, 1 clock, 32-bit lane map)
    output wire [10:0] map_addr,
    input  wire [31:0] map_data,

    // piano-roll history store: {lane[6:0], frame[7:3]} -> one byte holding
    // eight consecutive frames of that key's down state; one read port per
    // lane role (the primary key and the white key underneath it)
    output wire [11:0] hist_addr_a,
    input  wire [7:0]  hist_data_a,
    output wire [11:0] hist_addr_b,
    input  wire [7:0]  hist_data_b,
    input  wire [127:0] key_held,     // keys down, as of the drawn frame
    input  wire [7:0]  hist_now,      // key_roll frame counter

    // FFT display-height tables (sync read, 1 clock).  The engine already
    // stores 49*h>>7 per channel, so the renderer has NO arithmetic between
    // the BSRAM output registers and hcl_r - only the /R select below.
    output wire [6:0]  dsp_addr,
    input  wire [7:0]  dsp_h_l,
    input  wire [7:0]  dsp_h_r,
    // Frame-locked peak-hold heights, same address/latency as dsp_h_*.
    input  wire [7:0]  peak_h_l,
    input  wire [7:0]  peak_h_r,

    // waveform envelope: 640 columns x {signed max8,min8}, in screen pixels
    output wire [9:0]  wav_addr,
    input  wire [15:0] wav_l,
    input  wire [15:0] wav_r,

    // Lissajous bitmap (320x360, 16 logical px per word, 2x horizontal only)
    output wire [12:0] lis_addr,
    input  wire [15:0] lis_new,
    input  wire [15:0] lis_old,

    // Audio/network status for the existing upper-right information panel.
    input  wire        stream_active,
    input  wire [4:0]  audio_level_l,
    input  wire [4:0]  audio_level_r,
    input  wire [4:0]  buf_level,
    input  wire        underrun_recent,
    input  wire        ddr_ok,
    input  wire        ddr_fault,

    output reg  [23:0] video_pixel
);

    //==================================================================
    //  constants
    //==================================================================
    localparam [10:0] KEY_TOP = 11'd570;     // key-top line, region-3 local y
    localparam [10:0] BLK_END = 11'd663;     // black key end   (570+93)
    localparam [10:0] KBD_END = 11'd719;

    //==================================================================
    //  T1 : input register, region decode, memory addresses
    //==================================================================
    reg [13:0] px_r, py_r;
    reg [13:0] px_d1, py_d1, px_d2, py_d2, px_d3, py_d3;
    reg [13:0] px_d4, py_d4, px_d5, py_d5, px_d6, py_d6;

    //--- region-local y: raw input pixel, registered into T1 -----------------
    //  The spectrum decode needs the region-local y of the pixel one clock
    //  earlier than _2, and the old single-edge form (py_r -> ys -> rel -> four
    //  9-bit compares) could not meet 150 MHz (py_r_3 -> grid_3r/band_3r,
    //  -1.46 ns).  ys is registered here from the input pixel, so the _2 edge
    //  below only subtracts rel and runs the (row-only) compares from flops.
    //  Declared here because the T1 block below latches ys_1c/isr.
    wire        hx_1 = (pixel_x >= 14'd1280);
    wire        hy_1 = (pixel_y >= 14'd360);
    wire        dn_1 = (pixel_y >= 14'd720);
    wire [10:0] ys_1c = hx_1 ? (dn_1 ? (pixel_y[10:0] - 11'd720)
                                     : (pixel_y[10:0] - 11'd360))
                              : (hy_1 ? (pixel_y[10:0] - 11'd360) : pixel_y[10:0]);
    reg  [10:0] ys_1q;
    reg         isr_1q;
    //  Region-local y and "distance above the key top" of the T2 pixel,
    //  registered one stage earlier (see the T2 wire section below).
    reg  [10:0] ys_2q;
    reg  [10:0] d_2q;

    wire [23:0] status_panel_color;
    status_panel u_status_panel (
        .pixel_clk (clk), .reset (reset),
        .pixel_x (pixel_x), .pixel_y (pixel_y),
        .stream_active_async (stream_active),
        .level_l (audio_level_l), .level_r (audio_level_r),
        .buf_level (buf_level), .underrun_recent (underrun_recent),
        .ddr_ok (ddr_ok), .ddr_fault (ddr_fault),
        .panel_color (status_panel_color)
    );

    always @(posedge clk) begin
        if (reset) begin
            px_r <= 14'd0;  py_r <= 14'd0;
            ys_1q <= 11'd0; isr_1q <= 1'b0;
            ys_2q <= 11'd0; d_2q <= 11'd0;
            px_d1 <= 14'd0; py_d1 <= 14'd0;
            px_d2 <= 14'd0; py_d2 <= 14'd0;
            px_d3 <= 14'd0; py_d3 <= 14'd0;
            px_d4 <= 14'd0; py_d4 <= 14'd0;
            px_d5 <= 14'd0; py_d5 <= 14'd0;
            px_d6 <= 14'd0; py_d6 <= 14'd0;
        end else begin
            px_r <= pixel_x; py_r <= pixel_y;
            ys_1q <= ys_1c;  isr_1q <= (pixel_y >= 14'd181) && (pixel_y < 14'd360);
            ys_2q <= ys_1q;  d_2q <= 11'd570 - ys_1q;
            px_d1 <= px_r;   py_d1 <= py_r;
            px_d2 <= px_d1;  py_d2 <= py_d1;
            px_d3 <= px_d2;  py_d3 <= py_d2;
            px_d4 <= px_d3;  py_d4 <= py_d3;
            px_d5 <= px_d4;  py_d5 <= py_d4;
            px_d6 <= px_d5;  py_d6 <= py_d5;
        end
    end

    wire hi_x = (px_r >= 14'd1280);
    wire hi_y = (py_r >= 14'd360);
    wire dn_y = (py_r >= 14'd720);

    wire        is_r1 = (py_r >= 14'd181) && (py_r < 14'd360);   // spectrum R half
    wire [10:0] xs1 = hi_x ? (px_r[10:0] - 11'd1280) : px_r[10:0];
    wire [10:0] ys1 = hi_x ? (dn_y ? (py_r[10:0] - 11'd720)
                                   : (py_r[10:0] - 11'd360))
                           : (hi_y ? (py_r[10:0] - 11'd360) : py_r[10:0]);

    //--- region 1: 120 spectrum columns over 1280 px, col = floor(x*3/32)
    wire [12:0] x3    = {px_r[10:0], 1'b0} + {2'b0, px_r[10:0]};   // x*3
    wire [6:0]  col   = x3[12:5];
    // 120 columns span 1280 px; every 12 columns is exactly 128 px.
    // Testing x[6:0] avoids the old multiply-by-43 reciprocal expression,
    // whose context-sized product triggered EX3041 and could truncate.
    wire        cedge = 1'b1;
    wire        isc   = (px_r[6:0] == 7'd0) && (px_r < 14'd1280);

    assign dsp_addr = col;
    assign map_addr = xs1;
    wire [15:0] bar_map_data;
    reg [15:0] bar_map2;
    piano_bar_rom u_bar_map (.clk(clk), .addr(xs1), .data(bar_map_data));
    assign wav_addr = xs1[9:0];

    wire [8:0]  lbx = xs1[9:1];
    wire [3:0]  lbit = lbx[3:0];

    //--- Lissajous plane address (registered in T0) -------------------------
    //  20 words per row (32 px per word): word address = row*20 + column
    //  with row = y - 720 and column = x/32 - 40 for the region-5 window.
    //  The final word address is captured in T0 so the BSRAM ADB pin is driven
    //  directly by a register. This preserves the synchronous-read alignment
    //  with lbit2 and avoids a carry chain after the last register.
    //  After the synchronous RAM read, lbit2 is taken from
    //  px_d1 so its bit lane matches lisn2/liso2 at the capture edge. The address path
    //  is then flop -> BSRAM ADB with no logic at all, which is what fixed the
    //  150 MHz violation (u_ren/py_r_3 -> u_scope/lis_p*, -2.7 ns).  Do NOT
    //  add another address register here: the word would become one pixel
    //  older than lbit and speckle every 32nd column (368 px regression on
    //  2026-10-04, guarded by sim/tb_lis_addr.v).
    wire [9:0] lrow_c = pixel_y[10:0] - 11'd720;   // one bitmap row per screen row
    wire [5:0] lcol_c = pixel_x[10:5] - 6'd40;     // (x - 1280)/32
    wire [12:0] lrow16_c = {lrow_c[8:0], 4'b0000};
    wire [12:0] lrow4_c = {2'b00, lrow_c[8:0], 2'b00};
    wire [12:0] lrow20_c = lrow16_c + lrow4_c;
    wire [12:0] laddr_c = lrow20_c + {7'b0, lcol_c};
    wire lvalid_c = (pixel_y >= 14'd720) && (pixel_y < 14'd1080) &&
                    (pixel_x >= 14'd1280) && (pixel_x < 14'd1920);

    reg [12:0] laddr_q;

    always @(posedge clk) begin
        if (reset) begin
            laddr_q <= 13'd0;
        end else begin
            laddr_q <= lvalid_c ? laddr_c : 13'd0;
        end
    end

    //  Region 5 addresses rows 0..359 and columns 0..19 (maximum 7199).
    //  Other regions are clamped to word zero before reaching the RAM.
    assign lis_addr = laddr_q;

    //==================================================================
    //  T2 : memory outputs
    //==================================================================
    reg [2:0]  reg2, reg3;
    reg [31:0] map2;
    reg [7:0]  hcl_r;                    // 49*h>>7 height, flop for the leaf
    reg [7:0]  pkh_r;                    // peak-hold height, same stage
    reg [15:0] wavl2, wavr2, lisn2, liso2;
    reg [3:0]  lbit2;
    reg [2:0]  hbit3;                    // history bit index for the _3 row
    reg [6:0]  col2;
    reg        cedge2, isc2, isr2;
    reg        cedge3, isc3;
    reg [10:0] d_3q;
    reg [10:0] rel_3r;
    reg        zone_3r, base_3r;

    //--- one-stage-ahead coordinate / envelope pre-decode -------------------
    //  During _2, px_d1/py_d1 and reg2 describe pixel X, so the region-local
    //  y, the distance above the key top and the 5/4 waveform envelope gain
    //  are derived here and re-registered into _3/_4.  That keeps the _3
    //  in-range compares and the _4 waveform compares off the subtractor and
    //  multiplier chains (150 MHz budget).
    wire [10:0] px_2c = px_d1[10:0];
    //  ys_2q/d_2q hold exactly what the old combinational form
    //  (py_d1 + reg2 -> two subtracts) produced in this same cycle, but they
    //  are flops now: the history address/bit path below no longer starts with
    //  a subtract chain (reg2_2 -> hbit3 was -0.753 ns at 150 MHz).
    wire [10:0] ys_2c = ys_2q;
    wire [10:0] d_2c  = d_2q;
    wire signed [10:0] dy_2c = {1'b0, ys_2c} - 11'd180;

    //--- piano-roll history address (VSTEP = 4 px/frame) ---------------------
    //  A track pixel d px above the key top shows the key state d/4 frames
    //  ago: age = d>>2 (no divider), frame index ff = now - age and byte
    //  {lane, ff[7:3]}.  The byte of the block still being written is the
    //  sliding window ending at "now" so its bit sits at 7-age; completed
    //  blocks hold absolute frames 8k..8k+7 and use the plain ff[2:0].
    //  Addresses are driven straight off the map ROM output exactly like the
    //  old bar banks, so the read lands in the stage with d_3/ys_3.
    wire [7:0]  age_2c  = d_2c[9:2];
    wire [7:0]  ff_2c   = hist_now - age_2c;
    wire [4:0]  blk_2c  = ff_2c[7:3];
    wire [2:0]  hbit_2c = (blk_2c == hist_now[7:3]) ?
                          (3'd7 - age_2c[2:0]) : ff_2c[2:0];

    assign hist_addr_a = {bar_map_data[6:0], blk_2c};
    assign hist_addr_b = {7'd127, blk_2c};

    //--- spectrum height -----------------------------------------------
    //  hcl_r is the bar height in pixels, 49*h>>7 of the engine's 0..439 px
    //  column level.  The scale is done in fft_engine (75 MHz domain) and
    //  stored in the banked htable, so this flop loads the table output
    //  register directly - no mux, no carry chain, one net (build 15's worst
    //  path was dtbl DO -> mux -> 11-bit adder -> this flop at -0.311 ns).


    //  Register row decode at T3, alongside the RAM data. Keeping region and
    //  row metadata one stage ahead produced cross-panel colors at line ends.
    wire [10:0] rel_3c  = isr2 ? (ys_2q - 11'd181) : (11'd178 - ys_2q);
    wire        zone_3c = (ys_2q <= 11'd178) ||
                          ((ys_2q >= 11'd181) && (ys_2q <= 11'd359));
    wire        base_3c = (ys_2q == 11'd179) || (ys_2q == 11'd180);

    // Envelope bytes now hold PCM16/256 directly in screen pixels. Scaling
    // a PCM16/1024 byte by five produced five-pixel terraces near sine peaks.
    // Direct signed values give one-pixel amplitude steps and retain headroom
    // for every PCM16 value inside the 360-pixel waveform panel.
    wire signed [10:0] wb_lmax = {{3{wavl2[15]}}, wavl2[15:8]};
    wire signed [10:0] wb_lmin = {{3{wavl2[7]}},  wavl2[7:0]};
    wire signed [10:0] wb_rmax = {{3{wavr2[15]}}, wavr2[15:8]};
    wire signed [10:0] wb_rmin = {{3{wavr2[7]}},  wavr2[7:0]};
    wire signed [10:0] lmax_3c = wb_lmax;
    wire signed [10:0] lmin_3c = wb_lmin;
    wire signed [10:0] rmax_3c = wb_rmax;
    wire signed [10:0] rmin_3c = wb_rmin;

    reg [10:0] ys_3;
    reg signed [10:0] dy_3;

    always @(posedge clk) begin
        if (reset) begin
            reg2 <= 3'd0; reg3 <= 3'd0; map2 <= 32'd0;
            bar_map2 <= 16'd127;
            wavl2 <= 16'd0; wavr2 <= 16'd0; lisn2 <= 16'd0; liso2 <= 16'd0;
            lbit2 <= 4'd0;
            col2 <= 7'd0; cedge2 <= 1'b0; isc2 <= 1'b0; isr2 <= 1'b0;
            cedge3 <= 1'b0; isc3 <= 1'b0; d_3q <= 11'd0;

            hbit3 <= 3'd0;
            rel_3r <= 11'd0; zone_3r <= 1'b0; base_3r <= 1'b0;
            ys_3 <= 11'd0; dy_3 <= 11'sd0;
        end else begin
            reg2   <= {hi_x, hi_y, dn_y};
            reg3   <= reg2;
            map2   <= map_data;
            bar_map2 <= bar_map_data;
            hcl_r  <= isr2 ? dsp_h_r : dsp_h_l;
            pkh_r  <= isr2 ? peak_h_r : peak_h_l;
            wavl2  <= wav_l;
            wavr2  <= wav_r;
            lisn2  <= lis_new;
            liso2  <= lis_old;
            // Match the two-stage address/read word pipeline. Local x/2
            // modulo 16 is x[4:1], since the panel begins at x=1280.
            lbit2  <= px_d1[4:1];
            col2   <= col;
            cedge2 <= cedge;
            isc2   <= isc;  isr2 <= is_r1;
            cedge3 <= cedge2; isc3 <= isc2; d_3q <= d_2q;

            hbit3  <= hbit_2c;
            rel_3r <= rel_3c; zone_3r <= zone_3c; base_3r <= base_3c;
            ys_3   <= ys_2c;
            dy_3   <= dy_2c;
        end
    end

    //--- key-lane decode ----------------------------------------------------
    //  piano_map.mem already carries the bar-store lane (note-21) of both the
    //  primary note and the white key underneath it, so the bank addresses are
    //  the plain concatenation {lane, slot}: no subtract/multiply on this path.
    //  These notes come from map2 (the pixel of the current leaf stage), but the
    //  bank addresses are taken straight off the ROM output register map_data:
    //  the BSRAM read then lands in the same stage as d_3/ys_3, which keeps the
    //  bar lane aligned with the row under test (a map2-sourced address would
    //  draw every bar one pixel to the right, with the hue taken from the
    //  neighbouring key).  Margins carry lane 127, so the banks read the unused
    //  tail of the arrays and return an empty word: no bar outside the keys.
    wire [6:0] m_note   = map2[6:0];
    wire       m_black  = map2[7];
    wire       m_border = map2[8];
    wire [6:0] m_under  = map2[15:9];
    wire       m_margin = (m_note == 7'd0);

    //  (the history byte addresses are driven from map_data in the T2 block
    //   above, so the BSRAM read lands in the same stage as d_3/ys_3)

    //==================================================================
    //  cyc3 : leaf evaluation (hist_data valid, coordinates px_d2/py_d2)
    //==================================================================
    wire hx_c = reg3[2], hy_c = reg3[1], dy_c = reg3[0];
    wire r1_c = !hx_c && !hy_c;

    wire [10:0] px_c = px_d2[10:0];
    wire [10:0] py_c = py_d2[10:0];
    wire [10:0] xs_c = hx_c ? (px_c - 11'd1280) : px_c;
    wire [10:0] ys_c = hx_c ? (dy_c ? (py_c - 11'd720) : (py_c - 11'd360))
                            : (hy_c ? (py_c - 11'd360) : py_c);

    //--- piano-roll history leaf --------------------------------------------
    //  hist_data_a/b are the 8-frame bytes of the primary lane and of the
    //  white key underneath, hbit3 is the row's frame inside the byte.  A lit
    //  bit means "this key was down d/4 frames ago", so a bar is born at the
    //  key, scrolls up at 4 px/frame and only vanishes at the top of the
    //  track; a second press of the same key is a second, separate bar.
    wire la_c = bar_map2[11] && hist_data_a[hbit3];
    wire lb_c = 1'b0;

    //  Key highlight: the key-down bitmap of the frame being displayed.
    wire hl_a_c = key_held[map2[22:16]];
    wire hl_b_c = key_held[map2[30:24]];

    //--- spectrum leaf -------------------------------------------------------
    //  Only compares here: hcl_r (the clamped 49*h>>7 height) and the *_3r
    //  region decode were registered one clock earlier, so nothing of the
    //  height scale or the region-y subtractor is left in this edge.
    wire [8:0] rel9_3 = rel_3r[8:0];
    wire [8:0] hcl9_2 = {1'b0, hcl_r};
    wire [8:0] rel2_3 = rel_3r[8:0] + 9'd2;
    wire       barz_c = zone_3r && (hcl_r != 8'd0) && (rel9_3 < hcl9_2) &&
                        (rel_3r <= 11'd168);
    wire       capz_c = barz_c && (rel2_3 >= hcl9_2);
    //  Peak-hold marker: a 2 px line just below the held height.
    wire [8:0] pkh9_2 = {1'b0, pkh_r};
    wire       peakz_c = zone_3r && (pkh_r != 8'd0) && (rel9_3 < pkh9_2) &&
                         (rel2_3 >= pkh9_2) && (rel_3r <= 11'd168);
    //  Continuous height gradient: 8 px steps, 0..21 over the 168 px bar.
    wire [4:0] grad_c = rel_3r[7:3];

    wire       base_c = base_3r;
    //  grid/band are decoded here, from the REGISTERED rel_3r, instead of one
    //  stage earlier from the combinational rel_3c: same value (rel_3r is
    //  exactly rel_3c delayed one clock) but the 11-bit compares no longer
    //  sit between ys and a CE/RESET cone together with the subtractor.
    wire       grid_c = (rel_3r == 11'd42) || (rel_3r == 11'd84) ||
                        (rel_3r == 11'd126) || (rel_3r == 11'd168);
    wire       edge_c = isc3 && cedge3;

    //--- Lissajous leaf ------------------------------------------------------
    wire [1:0] lxy_c = {(xs_c == 11'd320), (ys_c == 11'd180)};

    //--- spectrum / waveform / keyboard pre-decode (_3 -> _4 edge) ----------
    //  Band index, bar/cap flags, envelope comparisons and the keyboard zone
    //  index are all derived from _3-side values and registered here, so the
    //  _4 -> _5 cone is a mux tree instead of a 9-level compare chain.
    wire signed [11:0] dyp_c = {dy_3[10], dy_3} + {lmax_3c[10], lmax_3c};
    wire signed [11:0] dyn_c = {dy_3[10], dy_3} + {lmin_3c[10], lmin_3c};
    wire signed [11:0] ryp_c = {dy_3[10], dy_3} + {rmax_3c[10], rmax_3c};
    wire signed [11:0] ryn_c = {dy_3[10], dy_3} + {rmin_3c[10], rmin_3c};
    wire wl_on_c = (dyp_c >= 0) && (dyn_c <= 0);
    wire wr_on_c = (ryp_c >= 0) && (ryn_c <= 0);

    wire blkz_c = (ys_3 >= KEY_TOP) && (ys_3 <= BLK_END);
    wire khl_c  = m_black ? (blkz_c ? hl_a_c : hl_b_c) : hl_b_c;
    //  A black key straddles a white-key boundary, so its map word carries
    //  both the black-key flag and the 0x100 gap bit (kept by gen_piano_map.py).
    //  Inside the black key's height the key colour must win; below BLK_END the
    //  black key no longer exists, so the gap line shows and separates the two
    //  white keys over their full height (the old order painted a bright line
    //  through the black keys and lost the line below them).
    //  Octave grouping: C keys carry a small stripe near the bottom of the
    //  key (middle C in amber), and the roll track alternates its background
    //  shade per octave of the white key under each pixel.
    //  m_under is the white key under the pixel, so the stripe also spans the
    //  part of a C key that sits below C# (rows 708..711 are under BLK_END).
    wire m_is_c = (m_under == 7'd24) || (m_under == 7'd36) || (m_under == 7'd48) ||
                  (m_under == 7'd60) || (m_under == 7'd72) || (m_under == 7'd84) ||
                  (m_under == 7'd96) || (m_under == 7'd108);
    wire oct_odd_c = ((m_under >= 7'd24) && (m_under < 7'd36)) ||
                     ((m_under >= 7'd48) && (m_under < 7'd60)) ||
                     ((m_under >= 7'd72) && (m_under < 7'd84)) ||
                     ((m_under >= 7'd96) && (m_under < 7'd108));
    wire cstripe_c = m_is_c && !m_margin && !m_border &&
                     (ys_3 >= 11'd708) && (ys_3 < 11'd712);
    wire [2:0] kzone_c =
        m_margin ? 3'd0 : (m_black && blkz_c) ? 3'd2 : m_border ? 3'd1 :
        (ys_3 == KBD_END) ? 3'd3 : cstripe_c ? 3'd7 : (ys_3 >= 11'd702) ? 3'd4 :
        (ys_3 == KEY_TOP) ? 3'd5 : 3'd6;

    //==================================================================
    //  cyc4 : register the leaves
    //==================================================================
    reg        la_4, lb_4;               // history bits for this row
    reg        fresh_4;                  // bar sits within 16 px of the key
    reg [6:0]  mn_4, mu_4;
    reg        mbrd_4;
    reg [10:0] kys_4;
    reg [2:0]  reg_4;
    reg [10:0] ys_4;
    reg [15:0] lisn_4, liso_4;
    reg [3:0]  lbit_4;
    reg [1:0]  lxy_4;
    reg        edge_4, grid_4, base_4;
    reg        barz_4, capz_4, wl_on_4, wr_on_4, khl_4;
    reg [2:0]  kzone_4;
    reg        peakz_4, oct_4, midc_4;
    reg [4:0]  grad_4;
    reg [1:0]  glass_4, glass_5, glass_6;
    reg [1:0]  bar_group4, bar_group5;
    reg [6:0]  bar_note4;
    reg [17:0] bar_hue5, bar_hue6;

    always @(posedge clk) begin
        if (reset) begin
            la_4 <= 1'b0; lb_4 <= 1'b0;
            mn_4 <= 7'd0; mu_4 <= 7'd0;
            mbrd_4 <= 1'b0;
            fresh_4 <= 1'b0; kys_4 <= 11'd0;
            reg_4 <= 3'd0;
            ys_4 <= 11'd0;
            lisn_4 <= 16'd0; liso_4 <= 16'd0; lbit_4 <= 4'd0; lxy_4 <= 2'd0;
            edge_4 <= 1'b0; grid_4 <= 1'b0; base_4 <= 1'b0;
            barz_4 <= 1'b0; capz_4 <= 1'b0;
            wl_on_4 <= 1'b0; wr_on_4 <= 1'b0; khl_4 <= 1'b0; kzone_4 <= 3'd0;
            peakz_4 <= 1'b0; oct_4 <= 1'b0; midc_4 <= 1'b0; grad_4 <= 5'd0;
            glass_4 <= 2'd0;
            bar_group4 <= 2'd0;
            bar_note4 <= 7'd0;
        end else begin
            la_4 <= la_c; lb_4 <= lb_c;
            mn_4  <= m_note;      mu_4 <= m_under;
            mbrd_4 <= m_border;
            fresh_4 <= (d_3q < 11'd16); kys_4 <= ys_3;
            reg_4 <= reg3;
            ys_4  <= ys_3;
            lisn_4 <= lisn2; liso_4 <= liso2; lbit_4 <= lbit2; lxy_4 <= lxy_c;
            edge_4 <= edge_c; grid_4 <= grid_c; base_4 <= base_c;
            barz_4 <= barz_c; capz_4 <= capz_c;
            wl_on_4 <= wl_on_c; wr_on_4 <= wr_on_c;
            khl_4 <= khl_c; kzone_4 <= kzone_c;
            peakz_4 <= peakz_c; grad_4 <= grad_c;
            oct_4 <= oct_odd_c && !m_margin; midc_4 <= (m_under == 7'd60);
            glass_4 <= bar_map2[10:9];
            bar_group4 <= bar_map2[8:7];
            bar_note4 <= bar_map2[6:0];
        end
    end

    //==================================================================
    //  cyc4 -> cyc5 : pairwise compares, selects, layer colours
    //==================================================================
    //  The renderer is one stage deeper than the first 8-stage version (9
    //  clocks; spectrum_top delays den/hsync/vsync by 9, the frame dump uses
    //  repeat(10)).  Reason: the compares plus the 24-load select tree sat in
    //  front of the DSP input register of the intensity multiply
    //  (pb2_4/pb1_4 -> gprod_0_s, -1.290 ns).  The selects are registered
    //  here, the raw bar fields ride along one more stage, and the winner mux
    //  then runs from flops into the multiplier.
    //--- spectrum colour (region 1) -----------------------------------------
    wire r1_4     = !reg_4[2] && !reg_4[1];
    wire spec_bar = r1_4 && barz_4;
    wire spec_cap = r1_4 && capz_4;
    wire spec_peak = r1_4 && peakz_4;

    //  Teal -> lime -> gold -> coral, keyed to the same 0..21 bar height
    //  steps for both halves. Replaces the three hard colour bands.
    function [23:0] spec_grad;
        input [4:0] g;
        begin
            case (g)
            5'd0:  spec_grad = 24'h1AA88C; 5'd1:  spec_grad = 24'h1CB091;
            5'd2:  spec_grad = 24'h1EB996; 5'd3:  spec_grad = 24'h20C29C;
            5'd4:  spec_grad = 24'h21CBA1; 5'd5:  spec_grad = 24'h22D4A7;
            5'd6:  spec_grad = 24'h24DDB0; 5'd7:  spec_grad = 24'h3EDEA4;
            5'd8:  spec_grad = 24'h58E098; 5'd9:  spec_grad = 24'h75E18A;
            5'd10: spec_grad = 24'h92E27C; 5'd11: spec_grad = 24'hB0DC6E;
            5'd12: spec_grad = 24'hCDD563; 5'd13: spec_grad = 24'hE8CE5B;
            5'd14: spec_grad = 24'hFFC857; 5'd15: spec_grad = 24'hFFB459;
            5'd16: spec_grad = 24'hFFA05C; 5'd17: spec_grad = 24'hFF8E63;
            5'd18: spec_grad = 24'hFF7E6B; 5'd19: spec_grad = 24'hFF7072;
            5'd20: spec_grad = 24'hFF6878; default: spec_grad = 24'hFF647C;
            endcase
        end
    endfunction

    wire [23:0] spec_col_c =
        spec_peak  ? 24'hF4F8FF :
        spec_cap   ? 24'hFFF0B8 :
        spec_bar   ? spec_grad(grad_4) :
        base_4     ? 24'h334B63 :
        edge_4     ? 24'h152131 :
        grid_4     ? 24'h142030 : 24'h080C14;

    //--- waveform colour (region 4) -----------------------------------------
    // envelope comparisons were pre-registered into _4 (pre-decode above)
    // One cool palette: coincident channels merge into a single brighter
    // cyan trace, while right-only differences remain a subdued blue.
    //  L/R use the status panel's legend colours (L teal, R amber); where
    //  both traces cover the same pixel the trace turns near-white.
    wire [23:0] scope_col_c = (wl_on_4 && wr_on_4) ? 24'hE6F2F0 :
                              wl_on_4              ? 24'h35D6A4 :
                              wr_on_4              ? 24'hFFB45E :
                              (ys_4 == 11'd180) ? 24'h30445A :
                              ((ys_4 == 11'd20) || (ys_4 == 11'd100) ||
                               (ys_4 == 11'd260) || (ys_4 == 11'd340)) ? 24'h141F2C
                                                                       : 24'h070B12;

    //--- Lissajous colour (region 5) ----------------------------------------
    wire lis_a4 = lisn_4[lbit_4];
    wire lis_b4 = liso_4[lbit_4];
    wire [23:0] lis_col_c = lis_a4 ? 24'h4AFFD2 :
                            lis_b4 ? 24'h24765E :
                            (lxy_4 != 2'd0) ? 24'h1B2B3A : 24'h070B12;

    //--- keyboard / track colours (region 3) --------------------------------
    wire [23:0] kb_col_c =
        (kzone_4 == 3'd0) ? 24'h0B1019 :
        (kzone_4 == 3'd1) ? 24'h394C64 :
        (kzone_4 == 3'd2) ? (khl_4 ? 24'h44CFFF : 24'h111A25) :
        (kzone_4 == 3'd3) ? 24'hA5B0C2 :
        (kzone_4 == 3'd4) ? (khl_4 ? 24'h91E8FF : 24'hC5D0DF) :
        (kzone_4 == 3'd5) ? 24'hF2F5FC :
        (kzone_4 == 3'd6) ? (khl_4 ? 24'h91E8FF : 24'hD6DEEB) :
                            (khl_4 ? 24'h91E8FF : (midc_4 ? 24'hFFB45E : 24'h7F9CC0));

    wire [23:0] trk_col_c = mbrd_4 ? 24'h111A25 :
                            (ys_4 == 11'd569) ? 24'h30445A :
                            oct_4 ? 24'h0E1520 : 24'h0B1019;

    reg        la_5, lb_5;
    reg [6:0]  mn_5, mu_5;
    reg        mbrd_5;
    reg [10:0] kys_5, ys_5;
    reg        fresh_5;
    reg [2:0]  reg_5;
    reg [23:0] spec_5, scope_5, lis_5, kb_5, trk_5, panel_5;

    always @(posedge clk) begin
        if (reset) begin
            la_5 <= 1'b0; lb_5 <= 1'b0;
            mn_5 <= 7'd0; mu_5 <= 7'd0; mbrd_5 <= 1'b0;
            fresh_5 <= 1'b0; kys_5 <= 11'd0; ys_5 <= 11'd0; reg_5 <= 3'd0;
            spec_5 <= 24'h0; scope_5 <= 24'h0; lis_5 <= 24'h0;
            kb_5 <= 24'h0; trk_5 <= 24'h0;
            panel_5 <= 24'h0A111C;
            glass_5 <= 2'd0;
            bar_group5 <= 2'd0;
            bar_hue5 <= 18'd0;
        end else begin
            la_5 <= la_4; lb_5 <= lb_4;
            mn_5 <= mn_4; mu_5 <= mu_4; mbrd_5 <= mbrd_4;
            fresh_5 <= fresh_4; kys_5 <= kys_4; ys_5 <= ys_4; reg_5 <= reg_4;
            spec_5 <= spec_col_c; scope_5 <= scope_col_c; lis_5 <= lis_col_c;
            kb_5 <= kb_col_c; trk_5 <= trk_col_c;
            panel_5 <= status_panel_color;
            glass_5 <= glass_4;
            bar_group5 <= bar_group4;
            bar_hue5 <= note_hue(bar_note4);
        end
    end

    //==================================================================
    //  cyc5 -> cyc6 : note select + colour group
    //==================================================================
    //  The primary lane (a black key, or a white key outside the black key
    //  area) wins over the white key underneath, exactly like the old
    //  alpha-priority order; a lit bit alone is now the whole bar test.
    wire [1:0]  grp_5 = bar_group5;

    reg [1:0]  grp_6;
    reg        any_6;
    reg [10:0] kys_6, ys_6;
    reg        fresh_6;
    reg [2:0]  reg_6;
    reg [23:0] spec_6, scope_6, lis_6, kb_6, trk_6, panel_6;

    always @(posedge clk) begin
        if (reset) begin
            grp_6 <= 2'd0;
            bar_hue6 <= 18'd0;
            any_6 <= 1'b0;
            fresh_6 <= 1'b0; kys_6 <= 11'd0; ys_6 <= 11'd0; reg_6 <= 3'd0;
            spec_6 <= 24'h0; scope_6 <= 24'h0; lis_6 <= 24'h0;
            kb_6 <= 24'h0; trk_6 <= 24'h0;
            panel_6 <= 24'h0A111C;
            glass_6 <= 2'd0;
        end else begin
            grp_6 <= grp_5;
            bar_hue6 <= bar_hue5;
            any_6 <= la_5 | lb_5;
            fresh_6 <= fresh_5; kys_6 <= kys_5; ys_6 <= ys_5; reg_6 <= reg_5;
            spec_6 <= spec_5; scope_6 <= scope_5; lis_6 <= lis_5;
            kb_6 <= kb_5; trk_6 <= trk_5;
            panel_6 <= panel_5;
            glass_6 <= glass_5;
        end
    end

    //==================================================================
    //  cyc6 -> cyc7 : bar colour + bar flag
    //==================================================================
    //  The history bitmap carries no velocity and no alpha, so a bar is a
    //  plain rectangle in its note group's palette: the intensity multiply,
    //  the bright head cap and their per-cycle staging are gone.
    //  Two-tone bar (2026-10-05): the 16 px nearest the key -- the newest four
    //  frames of that key's history -- use a lighter shade of the group colour,
    //  like the bar is being pulled out of the key.  The body keeps the plain
    //  colour all the way to the top of the track: nothing fades early.
    // The 88-key RGB666 hue table is a continuous cyan/blue/green/gold/coral/
    // pink ramp.  Its 1584 constant bits map to distributed LUT ROM rather
    // than consuming another BSRAM.  A row-derived additive light term gives
    // every bar a smooth bottom-to-top ramp with only three saturating adds;
    // the x-derived ROM tag independently selects the dark edge/facet/glint.
    function [17:0] note_hue;
        input [6:0] note;
        begin
            case (note)
                7'd0: note_hue = 18'h057E5;
                7'd1: note_hue = 18'h067A5;
                7'd2: note_hue = 18'h06765;
                7'd3: note_hue = 18'h06725;
                7'd4: note_hue = 18'h066E5;
                7'd5: note_hue = 18'h066A5;
                7'd6: note_hue = 18'h066A5;
                7'd7: note_hue = 18'h07665;
                7'd8: note_hue = 18'h07625;
                7'd9: note_hue = 18'h075E5;
                7'd10: note_hue = 18'h075A5;
                7'd11: note_hue = 18'h07565;
                7'd12: note_hue = 18'h07525;
                7'd13: note_hue = 18'h074E5;
                7'd14: note_hue = 18'h084A5;
                7'd15: note_hue = 18'h074E5;
                7'd16: note_hue = 18'h07525;
                7'd17: note_hue = 18'h07525;
                7'd18: note_hue = 18'h07565;
                7'd19: note_hue = 18'h075A5;
                7'd20: note_hue = 18'h075A5;
                7'd21: note_hue = 18'h075E5;
                7'd22: note_hue = 18'h07625;
                7'd23: note_hue = 18'h07625;
                7'd24: note_hue = 18'h06665;
                7'd25: note_hue = 18'h066A5;
                7'd26: note_hue = 18'h066E5;
                7'd27: note_hue = 18'h066E5;
                7'd28: note_hue = 18'h06725;
                7'd29: note_hue = 18'h06724;
                7'd30: note_hue = 18'h06763;
                7'd31: note_hue = 18'h06762;
                7'd32: note_hue = 18'h06761;
                7'd33: note_hue = 18'h067A0;
                7'd34: note_hue = 18'h067A0;
                7'd35: note_hue = 18'h067DF;
                7'd36: note_hue = 18'h067DE;
                7'd37: note_hue = 18'h067DD;
                7'd38: note_hue = 18'h0681C;
                7'd39: note_hue = 18'h0681B;
                7'd40: note_hue = 18'h0685B;
                7'd41: note_hue = 18'h0685A;
                7'd42: note_hue = 18'h06859;
                7'd43: note_hue = 18'h07858;
                7'd44: note_hue = 18'h08857;
                7'd45: note_hue = 18'h08856;
                7'd46: note_hue = 18'h09896;
                7'd47: note_hue = 18'h0A895;
                7'd48: note_hue = 18'h0A894;
                7'd49: note_hue = 18'h0B893;
                7'd50: note_hue = 18'h0C892;
                7'd51: note_hue = 18'h0C892;
                7'd52: note_hue = 18'h0D891;
                7'd53: note_hue = 18'h0E890;
                7'd54: note_hue = 18'h0F88F;
                7'd55: note_hue = 18'h0F88E;
                7'd56: note_hue = 18'h1088D;
                7'd57: note_hue = 18'h1288D;
                7'd58: note_hue = 18'h1388D;
                7'd59: note_hue = 18'h1584C;
                7'd60: note_hue = 18'h1684C;
                7'd61: note_hue = 18'h1784C;
                7'd62: note_hue = 18'h1980C;
                7'd63: note_hue = 18'h1A80B;
                7'd64: note_hue = 18'h1C80B;
                7'd65: note_hue = 18'h1D7CB;
                7'd66: note_hue = 18'h1F7CB;
                7'd67: note_hue = 18'h207CA;
                7'd68: note_hue = 18'h227CA;
                7'd69: note_hue = 18'h2378A;
                7'd70: note_hue = 18'h2578A;
                7'd71: note_hue = 18'h2574A;
                7'd72: note_hue = 18'h2570A;
                7'd73: note_hue = 18'h256CA;
                7'd74: note_hue = 18'h2564A;
                7'd75: note_hue = 18'h2560A;
                7'd76: note_hue = 18'h255CB;
                7'd77: note_hue = 18'h2558B;
                7'd78: note_hue = 18'h2554B;
                7'd79: note_hue = 18'h2550B;
                7'd80: note_hue = 18'h254CB;
                7'd81: note_hue = 18'h2548C;
                7'd82: note_hue = 18'h2544C;
                7'd83: note_hue = 18'h2540F;
                7'd84: note_hue = 18'h253D2;
                7'd85: note_hue = 18'h25395;
                7'd86: note_hue = 18'h25317;
                7'd87: note_hue = 18'h252DA;
                default: note_hue = 18'h000;
            endcase
        end
    endfunction

    function [7:0] lift_channel;
        input [5:0] channel;
        input [5:0] lift;
        input [1:0] facet;
        reg [7:0] sum;
        begin
            if (facet == 2'd1) begin
                lift_channel = {1'b0, channel[5:1], 2'b00}; // shaded side face
            end else if (facet == 2'd2) begin
                lift_channel = 8'd255;               // one-pixel reflection
            end else begin
                sum = {2'b00, channel} + {2'b00, lift} +
                      ((facet == 2'd3) ? 8'd8 : 8'd0);
                lift_channel = sum[7:6] ? 8'd255 : {2'b00, sum[5:0], 2'b00};
            end
        end
    endfunction

    wire [17:0] hue_6 = bar_hue6;
    wire [5:0] row_light_6 = ys_6[9:4]; // 0..35; 16-pixel smooth steps
    wire [23:0] gcolf_6c = (ys_6 >= 11'd568) ? 24'hF8FCFF :
        {lift_channel(hue_6[17:12], row_light_6, glass_6),
         lift_channel(hue_6[11:6],  row_light_6, glass_6),
         lift_channel(hue_6[5:0],   row_light_6, glass_6)};

    reg [23:0] gcol_7;

    wire r3_6  = !reg_6[2] && reg_6[1];
    wire bar_c = r3_6 && (ys_6 < KEY_TOP) && any_6;

    reg [23:0] spec_7, scope_7, lis_7, kb_7, trk_7, panel_7;
    reg        bar_7;
    reg [10:0] kys_7;
    reg [2:0]  reg_7;

    always @(posedge clk) begin
        if (reset) begin
            gcol_7 <= 24'h0;
            spec_7 <= 24'h0; scope_7 <= 24'h0; lis_7 <= 24'h0;
            kb_7 <= 24'h0; trk_7 <= 24'h0;
            panel_7 <= 24'h0A111C;
            bar_7 <= 1'b0; kys_7 <= 11'd0; reg_7 <= 3'd0;
        end else begin
            gcol_7 <= gcolf_6c;
            spec_7 <= spec_6; scope_7 <= scope_6; lis_7 <= lis_6;
            kb_7 <= kb_6; trk_7 <= trk_6;
            panel_7 <= panel_6;
            bar_7 <= bar_c; kys_7 <= kys_6; reg_7 <= reg_6;
        end
    end

    //==================================================================
    //  cyc7 -> cyc8 : shaded bar colour, border + keyboard flags
    //==================================================================
    wire [23:0] bcol_c = gcol_7;

    //  Keyboard-zone flag: registered here so the 11-bit compare no longer
    //  sits in the final clock-to-out cone (kys_7 -> video_pixel, -1.036 ns).
    wire kbd_c = (kys_7 >= KEY_TOP);

    // panel-border flag: the 12 x 11-bit equality compares would otherwise
    // sit in the final clock-to-out cone.
    wire [10:0] bxp = px_d6[10:0], byp = py_d6[10:0];
    wire lside_p = !reg_7[2];
    wire border_c =
        lside_p ? ((bxp == 11'd0) || (bxp == 11'd1279) ||
                   (byp == 11'd0) || (byp == 11'd359) ||
                   (byp == 11'd360) || (byp == 11'd1079))
                : ((bxp == 11'd1280) || (bxp == 11'd1919) ||
                   (byp == 11'd0) || (byp == 11'd359) ||
                   (byp == 11'd360) || (byp == 11'd719) ||
                   (byp == 11'd720) || (byp == 11'd1079));

    reg [23:0] bcol_8, spec_8, scope_8, lis_8, kb_8, trk_8, panel_8;
    reg        bar_8, border_8, kbd_8;
    reg [10:0] kys_8;
    reg [2:0]  reg_8;

    always @(posedge clk) begin
        if (reset) begin
            bcol_8 <= 24'h0; spec_8 <= 24'h0; scope_8 <= 24'h0; lis_8 <= 24'h0;
            kb_8 <= 24'h0; trk_8 <= 24'h0;
            panel_8 <= 24'h0A111C;
            bar_8 <= 1'b0; border_8 <= 1'b0; kbd_8 <= 1'b0;
            kys_8 <= 11'd0; reg_8 <= 3'd0;
        end else begin
            bcol_8 <= bcol_c; border_8 <= border_c; kbd_8 <= kbd_c;
            spec_8 <= spec_7; scope_8 <= scope_7; lis_8 <= lis_7;
            kb_8 <= kb_7; trk_8 <= trk_7;
            panel_8 <= panel_7;
            bar_8 <= bar_7; kys_8 <= kys_7; reg_8 <= reg_7;
        end
    end

    //==================================================================
    //  cyc8 -> output : region mux + panel borders
    //==================================================================
    wire r3_8 = !reg_8[2] && reg_8[1];

    wire [23:0] col_8 = reg_8[2] ? (reg_8[1] ? (reg_8[0] ? lis_8 : scope_8)
                                             : panel_8)
                                 : spec_8;

    wire [23:0] piano_col = kbd_8 ? kb_8 : (bar_8 ? bcol_8 : trk_8);

    wire [23:0] fin = border_8 ? 24'h26364B : (r3_8 ? piano_col : col_8);

    always @(posedge clk) begin
        if (reset) video_pixel <= 24'h000000;
        else       video_pixel <= fin;
    end

endmodule
