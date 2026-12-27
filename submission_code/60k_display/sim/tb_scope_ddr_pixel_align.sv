`timescale 1ns/1ps
// End-to-end renderer/cache scan test. The coordinate and hint registers below
// mirror spectrum_top: DDR cache hints must follow px_s/py_s, just like the
// renderer input. The scoreboard checks every visible Lissajous pixel.
module tb_scope_ddr_pixel_align #(
  parameter integer HINT_FROM_RAW=0,
  parameter integer LEGACY_ROW_START=0
);
  reg clk=0; always #3.333 clk=~clk;
  reg reset=1;
  reg [13:0] pixel_x=0,pixel_y=0;
  reg [13:0] px_s=0,py_s=0;
  reg raw_line_start=0,line_start_s=0;
  wire [13:0] hint_x=HINT_FROM_RAW ? pixel_x : px_s;
  wire [13:0] hint_y=HINT_FROM_RAW ? pixel_y : py_s;
  reg scan_valid_q=0,scan_row_start_q=0;
  reg [8:0] scan_row_q=0; reg [4:0] scan_col_q=0;

  always @(posedge clk) begin
    if(reset) begin
      px_s<=0; py_s<=0;
      line_start_s<=0;
      scan_valid_q<=0; scan_row_start_q<=0;
      scan_row_q<=0; scan_col_q<=0;
    end else begin
      px_s<=pixel_x; py_s<=pixel_y;
      line_start_s<=raw_line_start;
      scan_valid_q<=(hint_y>=14'd720)&&(hint_y<14'd1080)&&
                    (hint_x>=14'd1280)&&(hint_x<14'd1920);
      scan_row_start_q<=(LEGACY_ROW_START ? (hint_x==14'd0) : line_start_s)&&
                        (hint_y>=14'd720)&&(hint_y<14'd1080);
      scan_row_q<=hint_y-14'd720;
      scan_col_q<=(hint_x-14'd1280)>>5;
    end
  end

  wire [10:0] map_addr; wire [31:0] map_data=0;
  wire [11:0] hist_addr_a,hist_addr_b;
  reg [7:0] hist_data_a=0,hist_data_b=0;
  reg [127:0] key_held=0; reg [7:0] hist_now=0;
  wire [6:0] dsp_addr; reg [7:0] dsp_h_l=0,dsp_h_r=0;
  wire [9:0] wav_addr; reg [15:0] wav_l=0,wav_r=0;
  wire [12:0] lis_addr; wire [15:0] lis_new,lis_old;
  reg stream_active=0; reg [4:0] audio_level_l=0,audio_level_r=0;
  wire [23:0] video_pixel;

  spectrum_render u_render(
    .clk(clk),.reset(reset),.pixel_x(px_s),.pixel_y(py_s),
    .map_addr(map_addr),.map_data(map_data),
    .hist_addr_a(hist_addr_a),.hist_data_a(hist_data_a),
    .hist_addr_b(hist_addr_b),.hist_data_b(hist_data_b),
    .key_held(key_held),.hist_now(hist_now),.dsp_addr(dsp_addr),
    .dsp_h_l(dsp_h_l),.dsp_h_r(dsp_h_r),.wav_addr(wav_addr),
    .wav_l(wav_l),.wav_r(wav_r),.lis_addr(lis_addr),
    .lis_new(lis_new),.lis_old(lis_old),.stream_active(stream_active),
    .audio_level_l(audio_level_l),.audio_level_r(audio_level_r),
    .peak_h_l(8'd0),.peak_h_r(8'd0),.buf_level(5'd0),.underrun_recent(1'b0),.ddr_ok(1'b0),.ddr_fault(1'b0),
    .video_pixel(video_pixel)
  );

  wire begin_ready,plot_ready,plot_done,clear_done;
  wire [15:0] scan_new,scan_old; wire scan_ready,scan_miss;
  assign lis_new=scan_new; assign lis_old=scan_old;
  wire frame_published,access_error; wire [27:0] plane_new_base,plane_old_base;
  wire req_valid,req_write; reg req_ready=0;
  wire [27:0] req_addr; wire [127:0] req_wdata; wire [15:0] req_wmask;
  reg rsp_valid=0; reg [127:0] rsp_data=0;
  lissajous_ddr_access u_cache(
    .clk(clk),.reset(reset),.calibration_ready(1'b1),.calibration_good(1'b1),
    .begin_frame(1'b0),.begin_ready(begin_ready),.frame_complete(1'b0),
    .plot_valid(1'b0),.plot_ready(plot_ready),.plot_done(plot_done),
    .clear_done(clear_done),.plot_addr(13'd0),.plot_bit(4'd0),
    .scan_valid(scan_valid_q),.scan_addr(lis_addr),
    .scan_row_start(scan_row_start_q),.scan_row(scan_row_q),.scan_col(scan_col_q),
    .scan_new(scan_new),.scan_old(scan_old),.scan_ready(scan_ready),.scan_miss(scan_miss),
    .frame_published(frame_published),.error(access_error),
    .plane_new_base(plane_new_base),.plane_old_base(plane_old_base),
    .req_valid(req_valid),.req_ready(req_ready),.req_write(req_write),
    .req_addr(req_addr),.req_wdata(req_wdata),.req_wmask(req_wmask),
    .rsp_valid(rsp_valid),.rsp_data(rsp_data)
  );

  reg [127:0] mem[0:2699];
  reg busy=0; integer wait_count=0,burst_index=0,accepted=0;
  reg [127:0] held_data=0;
  integer lane,burst,row,col,scan_y,scan_x,addr_word,bitnum,checked,errors;
  integer xp[0:9],yp[0:9]; reg vp[0:9]; integer p;
  reg exp_new,exp_old;
  function [15:0] pattern(input integer idx);
    begin pattern=(idx*37) ^ (idx>>2) ^ (idx>>6) ^ 16'hA5A5; end
  endfunction

  always @(posedge clk) begin
    req_ready<=!busy;
    rsp_valid<=0;
    if(req_valid&&req_ready) begin
      if(req_addr[2:0]!=0) $fatal(1,"unaligned burst %0d",req_addr);
      busy<=1; burst_index<=req_addr>>3;
      wait_count<=5+(accepted%7); accepted<=accepted+1;
    end else if(busy) begin
      if(wait_count!=0) wait_count<=wait_count-1;
      else begin
        rsp_data<=mem[burst_index]; rsp_valid<=1; busy<=0;
      end
    end
  end

  always @(posedge clk) begin
    xp[0]<=pixel_x; yp[0]<=pixel_y; vp[0]<=!reset;
    for(p=1;p<=9;p=p+1) begin xp[p]<=xp[p-1]; yp[p]<=yp[p-1]; vp[p]<=vp[p-1]; end
    #1;
    if(vp[9] && xp[9]>=14'd1280 && xp[9]<14'd1920 &&
       yp[9]>=14'd720 && yp[9]<14'd1080) begin
      row=yp[9]-720;
      addr_word=row*20+(((xp[9]-1280)>>1)>>4);
      bitnum=(xp[9]-1280)>>1 & 15;
      exp_new=mem[(addr_word>>3)][((addr_word&7)*16)+bitnum];
      exp_old=mem[900+(addr_word>>3)][((addr_word&7)*16)+bitnum];
      if(xp[9]==1280 || xp[9]==1919 || yp[9]==720 || yp[9]==1079) begin
        if(video_pixel!==24'h26364B) begin
          if(errors<30) $display("PIXEL_MISMATCH x=%0d y=%0d border got=%h",xp[9],yp[9],video_pixel);
          errors=errors+1;
        end
      end else if(exp_new) begin
        if(video_pixel!==24'h4AFFD2) begin
          if(errors<30) $display("PIXEL_MISMATCH x=%0d y=%0d addr=%0d bit=%0d got=%h exp=new",xp[9],yp[9],addr_word,bitnum,video_pixel);
          errors=errors+1;
        end
      end else if(exp_old) begin
        if(video_pixel!==24'h24765E) begin
          if(errors<30) $display("PIXEL_MISMATCH x=%0d y=%0d addr=%0d bit=%0d got=%h exp=old",xp[9],yp[9],addr_word,bitnum,video_pixel);
          errors=errors+1;
        end
      end else if(video_pixel!==24'h070B12 && video_pixel!==24'h1B2B3A)
        begin
          if(errors<30) $display("PIXEL_MISMATCH x=%0d y=%0d addr=%0d bit=%0d got=%h exp=bg",xp[9],yp[9],addr_word,bitnum,video_pixel);
          errors=errors+1;
        end
      if(errors<20 && ((xp[9]&31)==0 || xp[9]==1919))
        if((exp_new||exp_old) && video_pixel!==24'h4AFFD2 && video_pixel!==24'h24765E &&
           xp[9]!=1280 && xp[9]!=1919 && yp[9]!=720 && yp[9]!=1079)
          $display("PIXEL_MISMATCH x=%0d y=%0d addr=%0d bit=%0d got=%h expNew=%b expOld=%b",xp[9],yp[9],addr_word,bitnum,video_pixel,exp_new,exp_old);
      checked=checked+1;
    end
  end

  initial begin
    checked=0; errors=0;
    for(burst=0;burst<2700;burst=burst+1) mem[burst]=0;
    for(burst=0;burst<900;burst=burst+1) begin
      for(lane=0;lane<8;lane=lane+1) begin
        addr_word=burst*8+lane;
        mem[burst][lane*16 +:16]=pattern(addr_word);
        mem[900+burst][lane*16 +:16]=~pattern(addr_word);
      end
    end
    repeat(6) @(negedge clk); reset=0;
    // Publish known complete planes into the cache's scan mapping.
    @(negedge clk);
    u_cache.display_valid=1; u_cache.old_valid=1;
    u_cache.display_plane=0; u_cache.old_plane=1; u_cache.work_plane=2;
    repeat(4) @(negedge clk);
    for(scan_y=720;scan_y<1080;scan_y=scan_y+1) begin
      // Match video_timing_ctrl: 192 clocks before active, 88 after active.
      // Its pixel_x stays ZERO for all 280 blank clocks, while pixel_y
      // retains the current visible row. A synthetic 0..1919-only scan
      // misses the repeated-start bug in the production hint generator.
      for(scan_x=-192;scan_x<2008;scan_x=scan_x+1) begin
        @(negedge clk);
        pixel_x=(scan_x>=0 && scan_x<1920) ? scan_x : 0;
        pixel_y=scan_y;
        raw_line_start=(scan_x==-192);
      end
    end
    @(negedge clk); pixel_x=1920; pixel_y=1080; raw_line_start=0;
    repeat(20) @(negedge clk);
    if(checked!=640*360) $fatal(1,"pixel count got %0d expected 230400",checked);
    if(errors!=0) $fatal(1,"DDR scan/render pixel misalignment count=%0d",errors);
    if(scan_miss || access_error) $fatal(1,"cache status miss=%b error=%b",scan_miss,access_error);
    if(accepted!=2160) $fatal(1,"expected 6 bursts x 360 rows, requests=%0d",accepted);
    $display("PASS DDR renderer/cache full scan pixels=%0d row-bursts=%0d",checked,accepted);
    $finish;
  end
  initial begin #100000000; $fatal(1,"timeout"); end
endmodule
