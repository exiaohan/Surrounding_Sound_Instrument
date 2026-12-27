// Standalone four-bank FM frame adapter for the scene graph.
// Banks 0/1 are logical channel A and use width[8:0]; banks 2/3 are
// logical channel B and use width[17:9], matching hybrid_audio_mixer.
// Q8 FM gains/master use arithmetic >>>8 at each legacy stage. The final
// Q16-to-S24 conversion uses the legacy ties-away bias (127 negative,128 >=0).
module fm_scene_snapshot #(
 parameter SMOOTH_SEND=1,
 // FM bank_valid normally follows 960 OPS cycles and the trailing writeback.
 // Keep the absolute tick-to-bank deadline past that documented schedule.
 parameter MAX_COLLECT_CYCLES=1024
)(
 input clk,input resetn,input run,input enabled,input frame_tick,
 input [31:0] frame_id,
 input [3:0] fm_valid,input [143:0] fm_left,fm_right,
 input [17:0] stereo_width,input [35:0] fm_gain,fm_send,
 input [8:0] fm_master,
 output reg out_valid,input out_ready,output reg [31:0] out_frame_id,
 output reg [127:0] dry_l,dry_r,send_l,send_r,
 output reg [31:0] fault_count
);
localparam IDLE=0,COLLECT=1,WSTART=2,WWAIT=3,SETUP=4,GMUL=5,GSHIFT=6,MMUL=7,MSHIFT=8;
reg [3:0] state;
reg [3:0] have_bank;
// Include the threshold itself (1024); a 10-bit counter would wrap at 1023.
localparam COLLECT_AGE_BITS=$clog2(MAX_COLLECT_CYCLES+2);
reg [COLLECT_AGE_BITS-1:0] collect_age;
reg signed [35:0] bank_l[0:3],bank_r[0:3];
reg [17:0] frame_width;
reg [35:0] frame_gain,frame_send;
reg [8:0] frame_master;
reg [8:0] smoothed_send[0:3];
reg [1:0] bank_index;
reg [2:0] channel_index; // dry L,R,send L,R for current bank; remaining slots unused
reg signed [45:0] mul_a;
reg [8:0] mul_b;
reg signed [55:0] product;
wire width_ready,width_valid;
wire signed [36:0] width_out_l,width_out_r;
wire signed [35:0] current_l=bank_l[bank_index];
wire signed [35:0] current_r=bank_r[bank_index];
wire [8:0] current_width=frame_width[bank_index[1]*9+:9];
wire signed [45:0] width_value=(channel_index[0] ? $signed(width_out_r) : $signed(width_out_l));
wire [8:0] current_gain=channel_index[1] ? frame_send[bank_index*9+:9] : frame_gain[bank_index*9+:9];

stereo_width_processor #(.WIDTH(36)) width_matrix(
 .clk(clk),.resetn(resetn),.clear(!run),.input_valid(state==WSTART),.input_ready(width_ready),
 .input_l(current_l),.input_r(current_r),.coefficient(current_width),
 .output_valid(width_valid),.output_ready(state==WWAIT),.output_l(width_out_l),.output_r(width_out_r));

function [8:0] step_send;
 input [8:0] current,target;
 begin
  if(current<target)step_send=current+1'b1;
  else if(current>target)step_send=current-1'b1;
  else step_send=current;
 end
endfunction
function signed [31:0] final_s24;
 input signed [55:0] q16;
 reg signed [56:0] rounded;
 reg signed [56:0] integer_value;
 begin
  rounded=$signed({q16[55],q16})+(q16<0 ? 57'sd127:57'sd128);
  integer_value=rounded>>>8;
  if(integer_value>57'sd2147483647)final_s24=32'sh7fffffff;
  else if(integer_value< -57'sd2147483648)final_s24=32'sh80000000;
  else final_s24=integer_value[31:0];
 end
endfunction

integer i;
reg signed [55:0] q16_value;
reg signed [56:0] rounded_value;
reg signed [56:0] final_integer;
always @(posedge clk) begin
 if(!resetn)begin
  state<=IDLE;have_bank<=0;collect_age<=0;frame_width<=0;frame_gain<=0;frame_send<=0;frame_master<=0;
  bank_index<=0;channel_index<=0;mul_a<=0;mul_b<=0;product<=0;out_valid<=0;out_frame_id<=0;
  dry_l<=0;dry_r<=0;send_l<=0;send_r<=0;fault_count<=0;
  for(i=0;i<4;i=i+1)begin bank_l[i]<=0;bank_r[i]<=0;smoothed_send[i]<=0;end
 end else if(!run)begin
  // A disabled scene is an intentional cancellation boundary. PCM resource
  // preparation stops both producers while SD data is replaced; any partial
  // FM frame is discarded and the next run starts with a fresh frame tick.
  // Keep genuine collection deadline, duplicate-bank and arithmetic faults
  // visible in the running path below.
  state<=IDLE;have_bank<=0;collect_age<=0;out_valid<=0;
 end else begin
  if(out_valid && out_ready)out_valid<=0;
  if(frame_tick)begin
   if(state!=IDLE || (out_valid && !out_ready))fault_count<=fault_count+1'b1;
   if(!out_valid || out_ready)begin
    out_frame_id<=frame_id;frame_width<=stereo_width;frame_gain<=fm_gain;frame_master<=fm_master;
    have_bank<=0;collect_age<=0;dry_l<=0;dry_r<=0;send_l<=0;send_r<=0;bank_index<=0;channel_index<=0;
    for(i=0;i<4;i=i+1)begin
     if(SMOOTH_SEND)begin frame_send[9*i+:9]<=step_send(smoothed_send[i],fm_send[9*i+:9]);smoothed_send[i]<=step_send(smoothed_send[i],fm_send[9*i+:9]);end
     else frame_send[9*i+:9]<=fm_send[9*i+:9];
    end
    if(!enabled)begin out_valid<=1;state<=IDLE;end
    else begin state<=COLLECT;end
   end
  end else begin
   case(state)
    IDLE:begin end
    COLLECT:begin
     collect_age<=collect_age+1'b1;
     for(i=0;i<4;i=i+1)if(fm_valid[i])begin
      if(have_bank[i])fault_count<=fault_count+1'b1;
      else begin bank_l[i]<=fm_left[i*36+:36];bank_r[i]<=fm_right[i*36+:36];have_bank[i]<=1'b1;end
     end
     if(&(have_bank|fm_valid))begin state<=WSTART;bank_index<=0;end
     else if(collect_age>=MAX_COLLECT_CYCLES)begin state<=IDLE;have_bank<=0;fault_count<=fault_count+1'b1;end
    end
    WSTART:if(width_ready)state<=WWAIT;
    WWAIT:if(width_valid)begin
     channel_index<=0;state<=SETUP;
    end
    SETUP:begin
     mul_a<=width_value;mul_b<=current_gain;state<=GMUL;
    end
    GMUL:begin product<=mul_a*$signed({1'b0,mul_b});state<=GSHIFT;end
    GSHIFT:begin mul_a<=product>>>8;mul_b<=frame_master;state<=MMUL;end
    MMUL:begin product<=mul_a*$signed({1'b0,mul_b});state<=MSHIFT;end
    MSHIFT:begin
     q16_value=product>>>8;
     rounded_value=$signed({q16_value[55],q16_value})+(q16_value<0 ? 57'sd127:57'sd128);
     final_integer=rounded_value>>>8;
     case(channel_index)
      0:dry_l[bank_index*32+:32]<=final_s24(q16_value);
      1:dry_r[bank_index*32+:32]<=final_s24(q16_value);
      2:send_l[bank_index*32+:32]<=final_s24(q16_value);
      3:send_r[bank_index*32+:32]<=final_s24(q16_value);
     endcase
     if(final_integer>57'sd2147483647 || final_integer< -57'sd2147483648)fault_count<=fault_count+1'b1;
     if(channel_index==3)begin
      channel_index<=0;
      if(bank_index==3)begin state<=IDLE;out_valid<=1;end
      else begin bank_index<=bank_index+1'b1;state<=WSTART;end
     end else begin channel_index<=channel_index+1'b1;state<=SETUP;end
    end
    default:state<=IDLE;
   endcase
  end
 end
end
endmodule
