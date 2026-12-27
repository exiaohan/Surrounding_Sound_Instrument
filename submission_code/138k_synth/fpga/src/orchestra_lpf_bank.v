// Twelve stereo DF1 lowpasses; one registered32x24 multiplier, Q2.22/Q8.
// Capture all channel sums before releasing the two PCM lanes. Results are
// published exactly two frames later, allowing filtering and synthesis overlap.
// Optional SOURCE_SNAPSHOT exposes the 16 post-spatial channel atoms from the
// same cap_id/result bank through a one-cycle, non-backpressuring read port.
module orchestra_lpf_bank #(
 parameter SAMPLE_FRAC=0,parameter PCM_SPATIAL=0,parameter SOURCE_SNAPSHOT=0,
 parameter COEFF_FILE="fpga/src/orchestra_lpf_coeff.mem"
)(
 input clk,input resetn,input run,input frame_tick,input [143:0] stereo_width,
 input [143:0] pcm_pan_l,pcm_pan_r,pcm_send,
 input pair_valid,output pair_ready,output [3:0] read_channel,
 input signed [31:0] lane0_l,lane0_r,lane1_l,lane1_r,
 input reg_write,input [7:0] reg_addr,input [31:0] reg_data,
 output reg [31:0] reg_read,output reg_error,
 output reg output_valid,input output_ready,
 output reg signed [31+SAMPLE_FRAC:0] output_l,output_r,output_send_l,output_send_r,
 input source_read_en,input [3:0] source_read_addr,
 output reg source_read_valid,output reg signed [31+SAMPLE_FRAC:0] source_dry_l,source_dry_r,source_send_l,source_send_r,
 output reg [31:0] output_frame_id,output reg output_frame_valid,output reg [31:0] faults
);
localparam IDLE=0,CAPTURE=1,READ=2,WAIT_READ=3,LOAD=4,TERM=5,MULT=6,ACC=7,ROUND=8,STORE=9,DONE=10,
 WREAD=11,WWAIT=12,WSEND=13,WOUT=14,FXREAD=15,FXWAIT=16,FXSEND=17,FXOUT=18;
reg [4:0] state;reg [3:0] cap_channel,selected;
reg [4:0] stream;
reg [2:0] term;
reg [31:0] frame_id,cap_id;
reg [8:0] target[0:11],current[0:11];reg [11:0] enable_mask;
reg [8:0] frame_index[0:11];reg [11:0] frame_mask;
(* syn_ramstyle="block_ram" *) reg [119:0] coefficients[0:511];
initial $readmemh(COEFF_FILE,coefficients);
reg [8:0] coeff_addr;reg [119:0] coeff_read,coeff_q;
(* syn_ramstyle="distributed_ram" *) reg [65:0] samples[0:15];
reg [3:0] sample_addr,width_channel;reg [65:0] sample_read;
reg [143:0] frame_width,frame_pan_l,frame_pan_r,frame_send;
reg signed [31:0] filtered_left;wire signed [31:0] filtered_sample=integer_sample(y);
wire fx_ready,fx_valid;wire signed [32:0] fx_l,fx_r,fx_send_l,fx_send_r;
pcm_channel_spatial channel_fx(.clk(clk),.resetn(resetn),.clear(!run),
 .input_valid(PCM_SPATIAL && state==FXSEND),.input_ready(fx_ready),
 .input_l($signed(sample_read[32:0])),.input_r($signed(sample_read[65:33])),
 .gain_l(frame_pan_l[9*width_channel+:9]),.gain_r(frame_pan_r[9*width_channel+:9]),.send_gain(frame_send[9*width_channel+:9]),
 .output_valid(fx_valid),.output_ready(state==FXOUT),.output_l(fx_l),.output_r(fx_r),.send_l(fx_send_l),.send_r(fx_send_r));
wire width_ready,width_valid;wire signed [33:0] width_l,width_r;
stereo_width_processor #(.WIDTH(33)) width_matrix(
 .clk(clk),.resetn(resetn),.clear(!run),.input_valid(state==WSEND),.input_ready(width_ready),
 .input_l($signed(sample_read[32:0])),.input_r($signed(sample_read[65:33])),
 .coefficient(frame_width[9*width_channel+:9]),.output_valid(width_valid),.output_ready(state==WOUT),
 .output_l(width_l),.output_r(width_r));
(* syn_ramstyle="distributed_ram" *) reg [127:0] history[0:23];
reg [127:0] history_read;reg [23:0] history_valid;
reg signed [31:0] x,x1,x2,y1,y2,y;
reg signed [31:0] mul_a;reg signed [23:0] mul_b;
reg signed [55:0] product;reg signed [63:0] accumulator,total_l,total_r;
reg bypass;
reg signed [31+SAMPLE_FRAC:0] result_l[0:1],result_r[0:1],result_send_l[0:1],result_send_r[0:1];
reg signed [63:0] total_send_l,total_send_r;
reg [31:0] result_id[0:1];reg [1:0] result_valid;
reg [1:0] source_snapshot_valid;reg published_slot;reg [1:0] startup_frames;
reg published_valid;
// Two parity banks match the existing aggregate result slots. A consumer can
// read all 16 addresses before the next same-parity snapshot reaches FXOUT.
reg signed [31+SAMPLE_FRAC:0] source_dry_l_mem[0:1][0:15],source_dry_r_mem[0:1][0:15];
reg signed [31+SAMPLE_FRAC:0] source_send_l_mem[0:1][0:15],source_send_r_mem[0:1][0:15];
wire signed [32:0] merged_l=$signed(lane0_l)+$signed(lane1_l);
wire signed [32:0] merged_r=$signed(lane0_r)+$signed(lane1_r);
assign read_channel=cap_channel;
assign pair_ready=state==CAPTURE && cap_channel==15;
assign reg_error=(reg_addr==128 && reg_data>11) || (reg_addr==132 && reg_data>511) ||
 (reg_addr==140 && reg_data>4095) || (reg_addr!=128 && reg_addr!=132 && reg_addr!=140);
function signed [31:0] sat32;
 input signed [63:0] value;
 begin
  if(value>64'sd2147483647)sat32=32'sh7fffffff;
  else if(value< -64'sd2147483648)sat32=32'sh80000000;
  else sat32=value[31:0];
 end
endfunction
function signed [31:0] q8;
 input signed [31:0] value;
 reg signed [63:0] wide;
 begin wide=value;q8=SAMPLE_FRAC==0 ? sat32(wide<<<8) : value;end
endfunction
function signed [31:0] round_q22;
 input signed [63:0] value;
 reg signed [63:0] rounded;
 begin
  rounded=value<0 ? -(((-value)+64'sd2097152)>>>22) : ((value+64'sd2097152)>>>22);
  round_q22=sat32(rounded);
 end
endfunction
function signed [31:0] integer_sample;
 input signed [31:0] value;
 reg signed [32:0] wide;
 begin
  wide=value;
  integer_sample=SAMPLE_FRAC==0 ? (wide<0 ? -(((-wide)+33'sd128)>>>8) : ((wide+33'sd128)>>>8)) : value;
 end
endfunction
always @(posedge clk) begin
 coeff_read<=coefficients[coeff_addr];
 sample_read<=samples[sample_addr];
 history_read<=history[stream];
 if(state==STORE)history_read<={y1,y,x1,x};
 product<=mul_a*mul_b;
 if(state==CAPTURE) samples[cap_channel]<={merged_r,merged_l};
 if(state==WOUT&&width_valid)samples[width_channel]<={ {width_r[33]!=width_r[32] ? {width_r[33],{32{!width_r[33]}}} : width_r[32:0]},
  {width_l[33]!=width_l[32] ? {width_l[33],{32{!width_l[33]}}} : width_l[32:0]} };
 if(state==STORE)begin
  history[stream]<={y1,y,x1,x};
  // The same compact sample RAM holds per-channel filtered stereo pairs.
  // Complete both sides before spatial processing; no extra sample memory.
  if(PCM_SPATIAL && stream[0])samples[stream[4:1]+4'd3]<={{filtered_sample[31],filtered_sample},{filtered_left[31],filtered_left}};
 end
 if(SOURCE_SNAPSHOT && PCM_SPATIAL && state==FXOUT && fx_valid)begin
  source_dry_l_mem[cap_id[0]][width_channel]<=fx_l;
  source_dry_r_mem[cap_id[0]][width_channel]<=fx_r;
  source_send_l_mem[cap_id[0]][width_channel]<=fx_send_l;
  source_send_r_mem[cap_id[0]][width_channel]<=fx_send_r;
 end
end
integer k,j;
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  selected<=0;enable_mask<=12'hfff;
  for(k=0;k<12;k=k+1)begin target[k]<=511;current[k]<=511;end
 end else begin
  if(!run)for(k=0;k<12;k=k+1)current[k]<=target[k];
  else if(frame_tick && !frame_id[0])for(k=0;k<12;k=k+1)begin
   if(current[k]<target[k])current[k]<=current[k]+1'b1;
   else if(current[k]>target[k])current[k]<=current[k]-1'b1;
  end
  if(reg_write && !reg_error)case(reg_addr)
   128:selected<=reg_data[3:0];
   132:target[selected]<=reg_data[8:0];
   140:enable_mask<=reg_data[11:0];
  endcase
 end
end
// Addressed source reads are synchronous and never stall the LPF/frame path.
always @(posedge clk or negedge resetn) begin
 if(!resetn)begin source_read_valid<=0;source_dry_l<=0;source_dry_r<=0;source_send_l<=0;source_send_r<=0;end
 else begin
  source_read_valid<=source_read_en && SOURCE_SNAPSHOT && PCM_SPATIAL && published_valid;
  if(source_read_en && SOURCE_SNAPSHOT && PCM_SPATIAL && published_valid)begin
   source_dry_l<=source_dry_l_mem[published_slot][source_read_addr];
   source_dry_r<=source_dry_r_mem[published_slot][source_read_addr];
   source_send_l<=source_send_l_mem[published_slot][source_read_addr];
   source_send_r<=source_send_r_mem[published_slot][source_read_addr];
  end else begin source_dry_l<=0;source_dry_r<=0;source_send_l<=0;source_send_r<=0;end
 end
end
always @* begin
 reg_read=0;
 case(reg_addr)
  128:reg_read=selected;
  132:reg_read=target[selected];
  136:reg_read=current[selected];
  140:reg_read=enable_mask;
  144:reg_read=faults;
  160:reg_read=32'h4c504631;
  164:reg_read=2;
  168:reg_read=44100;
 endcase
end
always @(posedge clk or negedge resetn) begin
 if(!resetn)begin
  state<=IDLE;cap_channel<=0;stream<=0;term<=0;frame_id<=0;cap_id<=0;width_channel<=0;frame_width<=0;frame_pan_l<=0;frame_pan_r<=0;frame_send<=0;filtered_left<=0;
  frame_mask<=0;for(j=0;j<12;j=j+1)frame_index[j]<=0;
  coeff_addr<=0;sample_addr<=0;coeff_q<=0;history_valid<=0;
  x<=0;x1<=0;x2<=0;y1<=0;y2<=0;y<=0;mul_a<=0;mul_b<=0;
  accumulator<=0;total_l<=0;total_r<=0;total_send_l<=0;total_send_r<=0;bypass<=0;
  result_valid<=0;result_l[0]<=0;result_l[1]<=0;result_r[0]<=0;result_r[1]<=0;
  result_send_l[0]<=0;result_send_l[1]<=0;result_send_r[0]<=0;result_send_r[1]<=0;
  result_id[0]<=0;result_id[1]<=0;output_valid<=0;output_l<=0;output_r<=0;output_send_l<=0;output_send_r<=0;faults<=0;
  source_snapshot_valid<=0;published_slot<=0;published_valid<=0;startup_frames<=0;output_frame_id<=0;output_frame_valid<=0;
 end else if(!run)begin
  state<=IDLE;frame_id<=0;output_valid<=0;history_valid<=0;result_valid<=0;source_snapshot_valid<=0;published_slot<=0;published_valid<=0;startup_frames<=0;output_frame_id<=0;output_frame_valid<=0;
  output_l<=0;output_r<=0;output_send_l<=0;output_send_r<=0;faults<=0;
 end else begin
  if(output_valid && output_ready)begin output_valid<=0;output_frame_valid<=0;end
  if(frame_tick)begin
   frame_id<=frame_id+1'b1;output_valid<=1;output_frame_valid<=0;published_valid<=0;
   if(startup_frames<2)startup_frames<=startup_frames+1'b1;
   if(startup_frames<2)begin output_l<=0;output_r<=0;output_send_l<=0;output_send_r<=0;output_frame_id<=0;end
   else if(result_valid[frame_id[0]] && result_id[frame_id[0]]==frame_id-2 &&
      (!SOURCE_SNAPSHOT || !PCM_SPATIAL || source_snapshot_valid[frame_id[0]]))begin
    output_l<=result_l[frame_id[0]];output_r<=result_r[frame_id[0]];output_send_l<=result_send_l[frame_id[0]];output_send_r<=result_send_r[frame_id[0]];
    output_frame_id<=result_id[frame_id[0]];output_frame_valid<=1;published_slot<=frame_id[0];published_valid<=1;
   end else begin output_l<=0;output_r<=0;output_send_l<=0;output_send_r<=0;output_frame_id<=0;faults<=faults+1'b1;end
   if(output_valid && !output_ready)faults<=faults+1'b1;
  end
  case(state)
   IDLE:if(pair_valid)begin
    frame_width<=stereo_width;frame_pan_l<=pcm_pan_l;frame_pan_r<=pcm_pan_r;frame_send<=pcm_send;
    for(j=0;j<12;j=j+1)frame_index[j]<=current[j];frame_mask<=enable_mask;
    state<=CAPTURE;cap_channel<=0;cap_id<=frame_id-1'b1;total_l<=0;total_r<=0;total_send_l<=0;total_send_r<=0;
   end
   CAPTURE:begin
    if(cap_channel==15)begin width_channel<=0;state<=WREAD;end
    else cap_channel<=cap_channel+1'b1;
   end
   WREAD:begin sample_addr<=width_channel;state<=WWAIT;end
   WWAIT:state<=WSEND;
   WSEND:if(width_ready)state<=WOUT;
   WOUT:if(width_valid)begin
    if(!PCM_SPATIAL && (width_channel<3||width_channel==15))begin total_l<=total_l+width_l;total_r<=total_r+width_r;end
    if(width_channel==15)begin stream<=0;state<=READ;end
    else begin width_channel<=width_channel+1'b1;state<=WREAD;end
   end
   READ:begin
    coeff_addr<=frame_index[stream[4:1]];sample_addr<=stream[4:1]+4'd3;state<=WAIT_READ;
   end
   WAIT_READ:state<=LOAD;
   LOAD:begin
    x<=q8(sat32(stream[0] ? $signed(sample_read[65:33]) : $signed(sample_read[32:0])));
    x1<=history_valid[stream] ? history_read[31:0] : 32'b0;
    x2<=history_valid[stream] ? history_read[63:32] : 32'b0;
    y1<=history_valid[stream] ? history_read[95:64] : 32'b0;
    y2<=history_valid[stream] ? history_read[127:96] : 32'b0;
    coeff_q<=coeff_read;bypass<=!frame_mask[stream[4:1]];
    accumulator<=0;term<=0;state<=TERM;
   end
   TERM:begin
    case(term)
     0:mul_a<=x;1:mul_a<=x1;2:mul_a<=x2;3:mul_a<=y1;4:mul_a<=y2;
    endcase
    mul_b<=coeff_q[24*term+:24];state<=MULT;
   end
   MULT:state<=ACC;
   ACC:begin
    accumulator<=accumulator+product;
    if(term==4)state<=ROUND;else begin term<=term+1'b1;state<=TERM;end
   end
   ROUND:begin y<=bypass ? x : round_q22(accumulator);state<=STORE;end
   STORE:begin
    history_valid[stream]<=1;
    if(PCM_SPATIAL)begin if(!stream[0])filtered_left<=filtered_sample;end
    else if(stream[0])total_r<=total_r+integer_sample(y);
    else total_l<=total_l+integer_sample(y);
    if(stream==23)begin state<=PCM_SPATIAL ? FXREAD:DONE;width_channel<=0;end else begin stream<=stream+1'b1;state<=READ;end
   end
   FXREAD:begin sample_addr<=width_channel;state<=FXWAIT;end
   FXWAIT:state<=FXSEND;
   FXSEND:if(fx_ready)state<=FXOUT;
   FXOUT:if(fx_valid)begin
    total_l<=total_l+fx_l;total_r<=total_r+fx_r;
    total_send_l<=total_send_l+fx_send_l;total_send_r<=total_send_r+fx_send_r;
    if(width_channel==15)state<=DONE;else begin width_channel<=width_channel+1'b1;state<=FXREAD;end
   end
   DONE:begin
    result_l[cap_id[0]]<=SAMPLE_FRAC==0 ? sat32(total_l) : total_l;result_r[cap_id[0]]<=SAMPLE_FRAC==0 ? sat32(total_r) : total_r;
    result_send_l[cap_id[0]]<=PCM_SPATIAL ? (SAMPLE_FRAC==0 ? sat32(total_send_l):total_send_l):0;
    result_send_r[cap_id[0]]<=PCM_SPATIAL ? (SAMPLE_FRAC==0 ? sat32(total_send_r):total_send_r):0;
    result_id[cap_id[0]]<=cap_id;result_valid[cap_id[0]]<=1;
    if(SOURCE_SNAPSHOT && PCM_SPATIAL)source_snapshot_valid[cap_id[0]]<=1;
    state<=IDLE;
   end
  endcase
 end
end
endmodule

// One time-shared33x10 DSP for stereo balance and post-pan reverb excitation.
// Q0.8 gains,center256/256 is exact; no clipping before the wide channel sum.
module pcm_channel_spatial(
 input clk,input resetn,input clear,input input_valid,output input_ready,
 input signed [32:0] input_l,input_r,input [8:0] gain_l,gain_r,send_gain,
 output output_valid,input output_ready,output reg signed [32:0] output_l,output_r,send_l,send_r
);
reg [3:0] state;reg signed [32:0] saved_r,mul_a;reg [8:0] right_gain,send_q,mul_b;
reg signed [42:0] product;
assign input_ready=state==0;assign output_valid=state==9;
function signed [32:0] round8;
 input signed [42:0] value;
 begin round8=($signed(value)>>>8)+((value[7:0]>8'd128 || (value[7:0]==8'd128 && !value[42])) ? 33'sd1:33'sd0);end
endfunction
always @(posedge clk)product<=mul_a*$signed({1'b0,mul_b});
always @(posedge clk)begin
 if(!resetn)begin state<=0;saved_r<=0;mul_a<=0;mul_b<=0;right_gain<=0;send_q<=0;output_l<=0;output_r<=0;send_l<=0;send_r<=0;end
 else if(clear)state<=0;
 else case(state)
  0:if(input_valid)begin saved_r<=input_r;right_gain<=gain_r;send_q<=send_gain;mul_a<=input_l;mul_b<=gain_l;state<=1;end
  1:state<=2;
  2:begin output_l<=round8(product);mul_a<=saved_r;mul_b<=right_gain;state<=3;end
  3:state<=4;
  4:begin output_r<=round8(product);mul_a<=output_l;mul_b<=send_q;state<=5;end
  5:state<=6;
  6:begin send_l<=round8(product);mul_a<=output_r;mul_b<=send_q;state<=7;end
  7:state<=8;
  8:begin send_r<=round8(product);state<=9;end
  9:if(output_ready)state<=0;
 endcase
end
endmodule
