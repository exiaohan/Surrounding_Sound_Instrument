`timescale 1ns/1ps
// Full Lissajous-window address/bit-lane regression for spectrum_render.
// Row-specific word patterns expose vertical phase and dense20 row-stride errors.
// Unused addresses7200..8191 are poison; every screenY is a distinct bitmap row.
module tb_lis_fullframe_align;
  reg clk = 0;
  always #3.333 clk = ~clk;
  reg reset = 1;
  reg [13:0] pixel_x = 0, pixel_y = 0;
  wire [10:0] map_addr;
  wire [31:0] map_data = 0;
  wire [11:0] hist_addr_a, hist_addr_b;
  reg [7:0] hist_data_a = 0, hist_data_b = 0;
  reg [127:0] key_held = 0;
  reg [7:0] hist_now = 0;
  wire [6:0] dsp_addr;
  reg [7:0] dsp_h_l = 0, dsp_h_r = 0;
  wire [9:0] wav_addr;
  reg [15:0] wav_l = 0, wav_r = 0;
  wire [12:0] lis_addr;
  reg [15:0] lis_new = 0, lis_old = 0;
  reg stream_active = 0;
  reg [4:0] audio_level_l = 0, audio_level_r = 0; reg [7:0] peak_h_l=0, peak_h_r=0; reg [4:0] buf_level=0; reg underrun_recent=0, ddr_ok=0, ddr_fault=0;
  wire [23:0] video_pixel;

  spectrum_render dut(.*);

  reg [15:0] new_plane [0:8191];
  reg [15:0] old_plane [0:8191];
  reg [13:0] x_pipe [0:8], y_pipe [0:8];
  reg valid_pipe [0:8];
  integer i, k, kk, checked, errors, lx, ly, word_index, bit_index;
  integer checked_addr, expected_addr;
  reg exp_new;
  reg exp_old;

  // Match the dual synchronous-read scope RAM timing.
  always @(posedge clk) begin
    lis_new <= new_plane[lis_addr];
    lis_old <= old_plane[lis_addr];
  end

  // RTL contract: input at edge E0 appears as video_pixel at E8.
  always @(posedge clk) begin
    x_pipe[0] <= pixel_x;
    y_pipe[0] <= pixel_y;
    valid_pipe[0] <= !reset;
    for (kk = 1; kk <= 8; kk = kk + 1) begin
      x_pipe[kk] <= x_pipe[kk-1];
      y_pipe[kk] <= y_pipe[kk-1];
      valid_pipe[kk] <= valid_pipe[kk-1];
    end
    #1;
    if (valid_pipe[0] && x_pipe[0] >= 14'd1280 && x_pipe[0] <= 14'd1919 &&
        y_pipe[0] >= 14'd720 && y_pipe[0] <= 14'd1079) begin
      expected_addr = (y_pipe[0]-720)*20 + ((x_pipe[0]-1280)>>5);
      if (lis_addr !== expected_addr[12:0]) begin
        if (errors < 30) $display("LIS_ADDR_FAIL x=%0d y=%0d addr=%0d expected=%0d",x_pipe[0],y_pipe[0],lis_addr,expected_addr);
        errors=errors+1;
      end
      checked_addr=checked_addr+1;
    end
    if (valid_pipe[8] && x_pipe[8] >= 14'd1280 && x_pipe[8] <= 14'd1919 &&
        y_pipe[8] >= 14'd720 && y_pipe[8] <= 14'd1079) begin
      lx = (x_pipe[8] - 14'd1280) >> 1;
      ly = y_pipe[8] - 14'd720;
      word_index = ly * 20 + (lx >> 4);
      bit_index = lx & 15;
      exp_new = new_plane[word_index][bit_index];
      exp_old = old_plane[word_index][bit_index];
      if (x_pipe[8] == 14'd1280 || x_pipe[8] == 14'd1919 ||
          y_pipe[8] == 14'd720 || y_pipe[8] == 14'd1079) begin
        if (video_pixel !== 24'h26364B) begin
          if (errors < 30) $display("LIS_FULL_FAIL border x=%0d y=%0d actual=%h", x_pipe[8], y_pipe[8], video_pixel);
          errors = errors + 1;
        end
      end else if (exp_new) begin
        if (video_pixel !== 24'h4AFFD2) begin
          if (errors < 30) $display("LIS_FULL_FAIL x=%0d y=%0d word=%0d bit=%0d exp=new actual=%h", x_pipe[8], y_pipe[8], word_index, bit_index, video_pixel);
          errors = errors + 1;
        end
      end else if (exp_old) begin
        if (video_pixel !== 24'h24765E) begin
          if (errors < 30) $display("LIS_FULL_FAIL x=%0d y=%0d word=%0d bit=%0d exp=old actual=%h", x_pipe[8], y_pipe[8], word_index, bit_index, video_pixel);
          errors = errors + 1;
        end
      end else if (video_pixel !== 24'h070B12 && video_pixel !== 24'h1B2B3A) begin
        if (errors < 30) $display("LIS_FULL_FAIL x=%0d y=%0d word=%0d bit=%0d exp=background actual=%h", x_pipe[8], y_pipe[8], word_index, bit_index, video_pixel);
        errors = errors + 1;
      end
      checked = checked + 1;
    end
  end

  initial begin
    checked = 0;
    checked_addr = 0;
    errors = 0;
    for (i = 0; i < 8192; i = i + 1) begin
      if (i >= 7200) begin
        new_plane[i] = 16'hFFFF;
        old_plane[i] = 16'hFFFF;
      end else begin
        // Each used word has a unique new/old class and alternating lanes.
        new_plane[i] = (i * 37) ^ (i >> 2) ^ (i >> 6) ^ 16'hA5A5;
        old_plane[i] = ~new_plane[i];
      end
    end
    repeat (12) @(negedge clk);
    reset = 0;
    repeat (12) @(negedge clk);
    // Include complete horizontal active lines through the entire Lissajous
    // window and one line beyond, covering cols 0..19, bit 15, row transitions,
    // and the x=1280 region edge. One-pixel vertical rows cover all360 dense rows and the4095/4096 bank boundary.
    for (i = 720; i <= 1079; i = i + 1) begin
      for (k = 1280; k < 1920; k = k + 1) begin
        @(negedge clk);
        pixel_x = k;
        pixel_y = i;
      end
    end
    @(negedge clk);
    pixel_x = 14'd1920;
    pixel_y = 14'd1080;
    repeat (20) @(negedge clk);
    if (checked != 640 * 360) $fatal(1, "expected 230400 active-window pixels, got %0d", checked);
    if (checked_addr != 640*360) $fatal(1,"expected full230400 dense address checks,got %0d",checked_addr);
    if (errors != 0) $fatal(1, "full Lissajous address/bit/row alignment errors=%0d", errors);
    $display("TB_LIS_FULLFRAME_ALIGN_PASS checked=%0d (all cols, rows, word19 bit15, dense20 stride, bank boundary, unused-word poison)", checked);
    $finish;
  end
endmodule
