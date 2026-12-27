`timescale 1ns/1ps
module tb_lis_pixel_align;
  reg clk = 0;
  always #3.333 clk = ~clk;
  reg reset = 1;
  reg [13:0] pixel_x = 0, pixel_y = 0;
  wire [10:0] map_addr;
  wire [31:0] map_data = 32'd0;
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
  reg [13:0] x_pipe [0:9], y_pipe [0:9];
  reg valid_pipe [0:9];
  integer i, k, checked, errors;

  // Match the renderer's synchronous scope-memory read interface.
  always @(posedge clk) begin
    lis_new <= new_plane[lis_addr];
    lis_old <= old_plane[lis_addr];
  end

  // Pixel-coordinate delay scoreboard for the RTL's registered output path.
  always @(posedge clk) begin
    x_pipe[0] <= pixel_x;
    y_pipe[0] <= pixel_y;
    valid_pipe[0] <= !reset;
    for (k = 1; k < 10; k = k + 1) begin
      x_pipe[k] <= x_pipe[k-1];
      y_pipe[k] <= y_pipe[k-1];
      valid_pipe[k] <= valid_pipe[k-1];
    end
    #1;
    if (valid_pipe[8] && y_pipe[8] == 14'd722 &&
        x_pipe[8] >= 14'd1284 && x_pipe[8] <= 14'd1915) begin
      // Logical bitmap x = floor((screen_x - 1280) / 2). Adjacent 16-bit
      // words use opposite patterns so both the word address and bit lane
      // are checked through the real synchronous-read renderer path.
      if (((((x_pipe[8] - 14'd1280) >> 1) >> 4) & 1) !=
          ((((x_pipe[8] - 14'd1280) >> 1) & 1))) begin
        if (video_pixel !== 24'h4AFFD2) begin
          $display("LIS_ALIGN_FAIL x=%0d expected=new actual=%h", x_pipe[8], video_pixel);
          errors = errors + 1;
        end
      end else if (video_pixel !== 24'h24765E) begin
        $display("LIS_ALIGN_FAIL x=%0d expected=old actual=%h", x_pipe[8], video_pixel);
        errors = errors + 1;
      end
      checked = checked + 1;
    end
  end

  initial begin
    checked = 0;
    errors = 0;
    for (i = 0; i < 8192; i = i + 1) begin
      new_plane[i] = ((i & 1) == 0) ? 16'hAAAA : 16'h5555;
      old_plane[i] = ((i & 1) == 0) ? 16'h5555 : 16'hAAAA;
    end
    repeat (12) @(negedge clk);
    reset = 0;
    repeat (12) @(negedge clk);
    for (i = 0; i < 1920; i = i + 1) begin
      @(negedge clk);
      pixel_x = i;
      pixel_y = 14'd722;
    end
    repeat (20) @(negedge clk);
    if (checked != 632) $fatal(1, "expected 632 interior Lissajous pixels, got %0d", checked);
    if (errors != 0) $fatal(1, "Lissajous address/bit alignment errors=%0d", errors);
    $display("TB_LIS_PIXEL_ALIGN_PASS checked=%0d (word address, bit lane, plane color)", checked);
    $finish;
  end
endmodule
