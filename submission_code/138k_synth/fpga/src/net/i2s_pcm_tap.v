// Decode the pre-DAC-gain I2S32 copy, then apply independent Ethernet x4 gain.
// Network load has no ready/backpressure connection to the DAC or synthesizer.
module i2s_pcm_tap #(parameter integer GAIN=4)(input clk,input resetn,input bck,input ws,input sd,
 output reg [31:0] pcm,output reg valid);
reg previous_bck,previous_ws,left_seen;
reg [5:0] bit_count;
reg [15:0] shift,left;
function [15:0] network_gain;
 input [15:0] sample;
 reg signed [31:0] scaled;
 begin
  if(GAIN==4) begin
   if(sample[15:13]==3'b000 || sample[15:13]==3'b111)
    network_gain={sample[13:0],2'b00};
   else network_gain=sample[15] ? 16'h8000 : 16'h7fff;
  end else if(GAIN==1) network_gain=sample;
  else begin
   scaled=$signed(sample)*GAIN;
   if(scaled>32767)network_gain=16'h7fff;
   else if(scaled< -32768)network_gain=16'h8000;
   else network_gain=scaled[15:0];
  end
 end
endfunction
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  previous_bck<=1;previous_ws<=1;left_seen<=0;bit_count<=63;
  shift<=0;left<=0;pcm<=0;valid<=0;
 end else begin
  previous_bck<=bck;valid<=0;
  if(bck && !previous_bck) begin
   previous_ws<=ws;
   // WS changes one BCLK before the new channel MSB. Discard that delay bit.
   if(ws!=previous_ws) begin bit_count<=0;shift<=0;end
   else if(bit_count<32) begin
    bit_count<=bit_count+1'b1;
    if(bit_count<16) begin
     shift<={shift[14:0],sd};
     if(bit_count==15) begin
      if(!ws) begin left<={shift[14:0],sd};left_seen<=1;end
      else if(left_seen) begin
       pcm<={network_gain({shift[14:0],sd}),network_gain(left)};
       valid<=1;left_seen<=0;
      end
     end
    end
   end
  end
 end
end
endmodule
