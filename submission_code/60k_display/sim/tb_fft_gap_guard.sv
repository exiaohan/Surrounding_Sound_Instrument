`timescale 1ns/1ps
module tb_fft_gap_guard;
  localparam integer N = 8192;
  reg clk=0, reset=1, pixel_reset=1;
  reg [15:0] samp_l=0, samp_r=0;
  reg samp_we=0, samp_gap=0;
  wire [11:0] hann_addr, bnote_addr;
  wire [15:0] hann_data;
  wire [6:0] bnote_data;
  wire [5:0] l2_addr, l2_data;
  wire fft_start;
  wire [15:0] fft_xn_re, fft_xn_im;
  reg [12:0] fft_idx=0;
  reg [15:0] fft_xk_re=0, fft_xk_im=0;
  wire fft_ipd, fft_opd, fft_busy, fft_eoud;
  wire [7:0] dsp_h_l,dsp_h_r;
  wire wdog;
  integer starts=0, post_commits=0, col, visible=0, raw_visible=0;
  reg [9:0] held_height=0;

  always #6.666667 clk=~clk;

  spectrum_tables_dsp #(.USE_TEST_TONE(0)) tables(
    .clk(clk),.hann_addr(hann_addr),.hann_data(hann_data),
    .bnote_addr(bnote_addr),.bnote_data(bnote_data),.l2_addr(l2_addr),.l2_data(l2_data),
    .sine_addr_l(10'd0),.sine_addr_r(10'd0),.sine_data_l(),.sine_data_r());

  fft_engine eng(
    .clk(clk),.clk_pix(clk),.reset(reset),.pixel_reset(pixel_reset),
    .samp_l(samp_l),.samp_r(samp_r),.samp_we(samp_we),.samp_gap(samp_gap),
    .hann_addr(hann_addr),.hann_data(hann_data),.bnote_addr(bnote_addr),.bnote_data(bnote_data),
    .l2_addr(l2_addr),.l2_data(l2_data),.fft_start(fft_start),.fft_xn_re(fft_xn_re),.fft_xn_im(fft_xn_im),
    .fft_idx(fft_idx),.fft_xk_re(fft_xk_re),.fft_xk_im(fft_xk_im),.fft_ipd(fft_ipd),.fft_opd(fft_opd),
    .fft_busy(fft_busy),.fft_eoud(fft_eoud),.dsp_addr(7'd0),.dsp_h_l(dsp_h_l),.dsp_h_r(dsp_h_r),.wdog_hit(wdog));

  // Contract model: accepts exactly 8192 xn words and then emits exactly
  // 8192 ordered bins. Frames 1/4 are a clean 440 Hz spectrum; frames 2/3 are
  // broadband. Frame 2 gets a gap only after all input is accepted and must
  // commit; frame 3 gets a gap while loading and must be discarded. Frame 5
  // is broadband without a gap, representing a real transient.
  reg model_active=0, model_output=0;
  reg [13:0] accepted=0;
  reg [12:0] out_idx=0;
  integer mode=0;
  assign fft_ipd = model_active && !model_output;
  assign fft_opd = model_active && model_output;
  assign fft_busy = model_active;
  assign fft_eoud = fft_opd && (out_idx==13'd8191);
  always @* begin
    fft_idx=out_idx;
    fft_xk_im=16'd0;
    fft_xk_re=16'd0;
    if(model_output && (out_idx<13'd4096)) begin
      if((mode==2)||(mode==3)||(mode>=5)) begin
        if(out_idx!=0) fft_xk_re=16'sd12000;
      end else begin
        if(out_idx==13'd82) fft_xk_re=16'sd12000;
        if(out_idx==13'd10) fft_xk_re=16'sd256;
      end
    end
  end
  always @(posedge clk) begin
    if(reset) begin
      model_active<=0;model_output<=0;accepted<=0;out_idx<=0;starts<=0;mode<=0;
    end else begin
      if(fft_start) begin
        model_active<=1;model_output<=0;accepted<=0;out_idx<=0;
        starts<=starts+1;mode<=starts+1;
      end else if(model_active && !model_output) begin
        if(accepted==N-1) begin model_output<=1;out_idx<=0;end
        else accepted<=accepted+1'b1;
      end else if(model_active && model_output) begin
        if(out_idx==13'd8191) begin model_active<=0;model_output<=0;end
        else out_idx<=out_idx+1'b1;
      end
      if(eng.state==3'd5 && eng.pc==8'd124) post_commits<=post_commits+1;
    end
  end

  task send_samples(input integer count, input integer gap_first);
    integer i;
    begin
      for(i=0;i<count;i=i+1) begin
        @(negedge clk);samp_we=1;samp_gap=(gap_first && i==0);
        samp_l=16'sd12000;samp_r=16'sd12000;
      end
      @(negedge clk);samp_we=0;samp_gap=0;
    end
  endtask

  task pulse_gap;
    begin
      @(negedge clk);samp_we=1;samp_gap=1;samp_l=16'sd12000;samp_r=16'sd12000;
      @(negedge clk);samp_we=0;samp_gap=0;
    end
  endtask

  initial begin
    repeat(20) @(posedge clk); @(negedge clk) reset=0;pixel_reset=0;
    repeat(140) @(posedge clk);

    // Establish and commit a clean baseline spectrum.
    send_samples(N+128,0);
    wait(post_commits==1);repeat(8) @(posedge clk);
    if(eng.dtbl_l[57]==0) $fatal(1,"clean 440 Hz baseline did not commit");
    $display("BASELINE committed col57=%0d starts=%0d",eng.dtbl_l[57],starts);

    // A gap after all samples have entered the FFT cannot corrupt that saved
    // window. Its late broadband result must still commit.
    wait(starts>=2 && eng.state==3'd2 && eng.rd_cnt==N);
    pulse_gap();
    send_samples(N-2,0); // gap sample + N-2 = N-1 continuous post-gap samples
    wait(post_commits==2);
    wait(starts==2 && eng.state==3'd0 && !fft_busy);
    repeat(16) @(posedge clk);
    if(eng.fill_done!==1'b0) $fatal(1,"window re-enabled before N clean post-gap samples");
    held_height=eng.dtbl_l[57];
    $display("LATE_GAP completed snapshot committed; col57=%0d clean_count=%0d",held_height,eng.fill_cnt);

    // Re-enable after N continuous samples, then place another gap before
    // frame 3 has finished loading. This broadband result must be discarded.
    send_samples(1,0);
    wait(starts>=3 && eng.state==3'd2 && eng.rd_cnt>=100 && eng.rd_cnt<N);
    pulse_gap();
    send_samples(N-2,0);
    wait(starts==3 && eng.state==3'd0 && !fft_busy);
    repeat(16) @(posedge clk);
    if(post_commits!=2) $fatal(1,"incomplete gap-tainted snapshot committed (%0d commits)",post_commits);
    if(eng.fill_done!==1'b0) $fatal(1,"window re-enabled before N clean samples after second gap");
    if(eng.dtbl_l[57]!==held_height) $fatal(1,"display changed while contaminated frame was discarded");
    $display("GAP_DROP no commit, held col57=%0d, clean_count=%0d",eng.dtbl_l[57],eng.fill_cnt);

    // The Nth continuous sample re-enables analysis. A clean frame commits;
    // later an untagged broadband frame must also commit as a true transient.
    send_samples(1,0);
    wait(starts>=4);send_samples(128,0);
    wait(post_commits==3);repeat(8) @(posedge clk);
    if(eng.dtbl_l[57]==0) $fatal(1,"clean post-gap 440 Hz frame did not restore display");
    wait(post_commits==4);repeat(8) @(posedge clk);
    for(col=0;col<120;col=col+1) begin
      if(eng.dtbl_l[col]!=0) visible=visible+1;
      if(eng.ftbl[col]!=0) raw_visible=raw_visible+1;
    end
    if(raw_visible<100) $fatal(1,"untagged broadband transient was suppressed: raw_columns=%0d",raw_visible);
    $display("RECOVERY+TRANSIENT clean commits=%0d visible_columns=%0d raw_columns=%0d col57=%0d",post_commits,visible,raw_visible,eng.dtbl_l[57]);
    $display("PASS: late gap keeps completed snapshot, incomplete gap frame discarded, old heights held, N-sample recovery, untagged transient accepted");
    $finish;
  end
  initial begin #5000000; $fatal(1,"timeout"); end
endmodule
