`timescale 1ns/1ps
module tb_fft_engine_quality;
  reg clk=0, reset=1, pixel_reset=1, samp_we=0;
  reg [15:0] samp_l=0,samp_r=0;
  wire [11:0] hann_addr,bnote_addr;
  wire [15:0] hann_data;
  wire [6:0] bnote_data;
  wire [5:0] l2_addr,l2_data;
  wire fft_start;
  wire [15:0] fft_xn_re,fft_xn_im;
  wire [12:0] fft_idx;
  wire [15:0] fft_xk_re,fft_xk_im;
  wire fft_ipd,fft_opd,fft_busy,fft_eoud,fft_sod,fft_eod,fft_soud;
  wire [7:0] dsp_h_l,dsp_h_r;
  wire [6:0] dsp_addr=0;
  wire wdog;
  reg fft_rst_local=1;
  integer n=0, c, k, case_id=0;
  real left_hz,right_hz,left_hz2,amp1,amp2,amp_right;
  reg signed [15:0] sl,sr;

  always #6.666667 clk=~clk;
  always @(posedge clk) fft_rst_local<=reset;

  spectrum_tables_dsp #(.USE_TEST_TONE(0)) tables(
    .clk(clk),.hann_addr(hann_addr),.hann_data(hann_data),
    .bnote_addr(bnote_addr),.bnote_data(bnote_data),.l2_addr(l2_addr),.l2_data(l2_data),
    .sine_addr_l(10'd0),.sine_addr_r(10'd0),.sine_data_l(),.sine_data_r());
  fft_engine eng(
    .clk(clk),.clk_pix(clk),.reset(reset),.pixel_reset(pixel_reset),
    .samp_l(samp_l),.samp_r(samp_r),.samp_we(samp_we),.samp_gap(1'b0),
    .hann_addr(hann_addr),.hann_data(hann_data),.bnote_addr(bnote_addr),.bnote_data(bnote_data),
    .l2_addr(l2_addr),.l2_data(l2_data),.fft_start(fft_start),.fft_xn_re(fft_xn_re),.fft_xn_im(fft_xn_im),
    .fft_idx(fft_idx),.fft_xk_re(fft_xk_re),.fft_xk_im(fft_xk_im),.fft_ipd(fft_ipd),.fft_opd(fft_opd),
    .fft_busy(fft_busy),.fft_eoud(fft_eoud),.dsp_addr(dsp_addr),.dsp_h_l(dsp_h_l),.dsp_h_r(dsp_h_r),.wdog_hit(wdog));
  FFT_8192 fft(
    .idx(fft_idx),.xk_re(fft_xk_re),.xk_im(fft_xk_im),.sod(fft_sod),.ipd(fft_ipd),.eod(fft_eod),
    .busy(fft_busy),.soud(fft_soud),.opd(fft_opd),.eoud(fft_eoud),.xn_re(fft_xn_re),.xn_im(fft_xn_im),
    .start(fft_start),.clk(clk),.rst(fft_rst_local));

  task set_case(input integer id);
    begin
      case_id=id;
      case(id)
        1: begin left_hz=440.0; right_hz=659.255; left_hz2=0; amp1=12000; amp2=0; amp_right=12000; end
        2: begin left_hz=27.5; right_hz=55.0; left_hz2=0; amp1=12000; amp2=0; amp_right=12000; end
        3: begin left_hz=440.0; right_hz=55.0; left_hz2=55.0; amp1=12000; amp2=256; amp_right=256; end
        default: begin left_hz=55.0; right_hz=55.0; left_hz2=0; amp1=256; amp2=0; amp_right=256; end
      endcase
      n=0; samp_we=1;
    end
  endtask

  always @(negedge clk) if(samp_we) begin
    sl=$rtoi(amp1*$sin(6.283185307179586*left_hz*n/44100.0)+amp2*$sin(6.283185307179586*left_hz2*n/44100.0));
    sr=$rtoi(amp_right*$sin(6.283185307179586*right_hz*n/44100.0));
    samp_l=sl; samp_r=sr; n=n+1; if(n==16384) samp_we=0;
  end

  task run_measure(input integer id);
    integer nz_l,nz_r,max_l,max_r,peak_l,peak_r,grass_l,grass_r,lowgrass_l,lowgrass_r;
    begin
      set_case(id);
      wait(!samp_we);
      repeat(160000) @(posedge clk);
      samp_l=0; samp_r=0;
      if(eng.state!=0 || eng.frame_pend || fft_busy) $fatal(1,"case %0d did not drain state=%0d pend=%b busy=%b",id,eng.state,eng.frame_pend,fft_busy);
      nz_l=0;nz_r=0;max_l=0;max_r=0;peak_l=0;peak_r=0;grass_l=0;grass_r=0;lowgrass_l=0;lowgrass_r=0;
      for(k=0;k<120;k=k+1) begin
        if(eng.dtbl_l[k]>0) begin nz_l=nz_l+1; if(eng.dtbl_l[k]>max_l) begin max_l=eng.dtbl_l[k]; peak_l=k; end end
        if(eng.dtbl_r[k]>0) begin nz_r=nz_r+1; if(eng.dtbl_r[k]>max_r) begin max_r=eng.dtbl_r[k]; peak_r=k; end end
        if(eng.dtbl_l[k]>0 && eng.dtbl_l[k]<=14) grass_l=grass_l+1;
        if(eng.dtbl_r[k]>0 && eng.dtbl_r[k]<=14) grass_r=grass_r+1;
        if(k<50 && eng.dtbl_l[k]>0 && eng.dtbl_l[k]<=14) lowgrass_l=lowgrass_l+1;
        if(k<50 && eng.dtbl_r[k]>0 && eng.dtbl_r[k]<=14) lowgrass_r=lowgrass_r+1;
      end
      $display("CASE %0d L=%0.3fHz nz=%0d grass_1_14=%0d max=%0d@%0d R=%0.3fHz nz=%0d grass_1_14=%0d max=%0d@%0d lowgrass<300Hz=%0d/%0d",id,left_hz,nz_l,grass_l,max_l,peak_l,right_hz,nz_r,grass_r,max_r,peak_r,lowgrass_l,lowgrass_r);
      $display("CHECK55 case=%0d Lcol21=%0d Lraw21=%0d Rcol21=%0d Rraw21=%0d peakL=%0d peakR=%0d",id,eng.dtbl_l[21],eng.ftbl[21],eng.dtbl_r[21],eng.ftbl[21],eng.peak_l,eng.peak_r);
      case(id)
        1: if(peak_l!=57 || peak_r!=64 || max_l<350 || max_r<350 || lowgrass_l!=0 || lowgrass_r!=0) $fatal(1,"440/659 peak or sub-300 Hz floor regression");
        2: if(peak_l!=9 || peak_r!=21 || max_l<300 || max_r<300) $fatal(1,"27.5/55 Hz bass retention regression");
        3: if(peak_l!=57 || eng.dtbl_l[21]<20 || peak_r!=21) $fatal(1,"weak 55 Hz under 440 Hz lost");
        4: if(peak_l!=21 || peak_r!=21 || max_l<50 || max_r<50) $fatal(1,"quiet isolated 55 Hz lost");
      endcase
      for(k=0;k<120;k=k+1) if((eng.dtbl_l[k]>0 && eng.dtbl_l[k]<=14)||(eng.dtbl_r[k]>0 && eng.dtbl_r[k]<=14)) $display("LOWBAR col=%0d midi=%0d raw=%0d L=%0d R=%0d",k,k+12,eng.ftbl[k],eng.dtbl_l[k],eng.dtbl_r[k]);

    end
  endtask

  initial begin
    repeat(20) @(posedge clk); @(negedge clk) reset=0; pixel_reset=0;
    repeat(20) @(posedge clk);
    if(!$value$plusargs("CASE=%d",case_id)) case_id=1;
    run_measure(case_id);

    $display("PASS: full fft_engine + spectrum_tables + Gowin FFT_8192 model"); $finish;
  end
  initial begin #100000000; $fatal(1,"overall simulation timeout"); end
endmodule
