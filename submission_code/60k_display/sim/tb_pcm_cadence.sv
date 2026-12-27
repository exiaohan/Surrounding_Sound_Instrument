`timescale 1ns/1ps
module tb_pcm_cadence;
 reg clk=0;
 always #10 clk=~clk;
 reg rst_n=0;
 wire ready,valid,active,underrun;
 wire [31:0] l,r;
 pcm_playout dut(.clk(clk),.rst_n(rst_n),.m_data(32'h7fff8000),
  .m_valid(1'b1),.m_ready(ready),.fifo_level(11'd1024),
  .pcm_l(l),.pcm_r(r),.pcm_valid(valid),.underrun(underrun),.stream_active(active));
 integer cycle,ticks=0,previous=0,delta;
 initial begin
  repeat(4) @(negedge clk);
  rst_n=1;
  for(cycle=1;cycle<=500000;cycle=cycle+1) begin
   @(posedge clk); #1;
   if(valid) begin
    ticks=ticks+1;
    delta=cycle-previous;
    if(delta!=1133 && delta!=1134) $fatal(1,"invalid cadence interval %0d",delta);
    if(l!==32'h80000000 || r!==32'h7fff0000) $fatal(1,"signed stereo positioning failed");
    previous=cycle;
   end
  end
  if(ticks!=441 || underrun || !active) $fatal(1,"expected441 samples in10ms, got%0d",ticks);
  $display("PASS tb_pcm_cadence real50MHz/44100Hz ratio:441 events in500000 cycles, intervals1133/1134, signed extrema");
  $finish;
 end
 initial begin #11000000; $fatal(1,"cadence test timeout"); end
endmodule
