// MIX6: 128 shared voices, two 64-voice lanes at the existing 50MHz clock.
// Each lane reuses its DSP/accumulators. Join full signed sums before applying
// master gain and saturation; no per-lane clipping or premature rounding.
module apb_piano_poly128 #(
 parameter CLOCK_HZ=50000000,parameter SAMPLE_RATE=44100,
 parameter EXTERNAL_FRAME=0,parameter ORCH_LPF=0,parameter SAMPLE_FRAC=0,parameter PCM_SPATIAL=0,parameter SOURCE_SNAPSHOT=0,
 parameter LPF_COEFF_FILE="fpga/src/orchestra_lpf_coeff.mem",
 parameter CAPACITY_BYTES=32'h40000000
)(
 input pclk,input presetn,input frame_tick,input psel,input penable,input pwrite,input [143:0] stereo_width,
 input [143:0] pcm_pan_l,pcm_pan_r,pcm_send,
 input [7:0] paddr,input [3:0] pstrb,input [31:0] pwdata,
 output reg [31:0] prdata,output pready,output pslverr,
 output request0,output [28:0] request_addr0,input acknowledge0,input [255:0] response_data0,
 output request1,output [28:0] request_addr1,input acknowledge1,input [255:0] response_data1,
 output enabled,output audio_valid,output [31:0] audio_data,input audio_ready,
 output signed [31+SAMPLE_FRAC:0] raw_left,raw_right,raw_send_left,raw_send_right,output [3:0] raw_shift,
 input source_read_en,input [3:0] source_read_addr,output source_read_valid,
 output signed [31+SAMPLE_FRAC:0] source_dry_l,source_dry_r,source_send_l,source_send_r,
 output [31:0] output_frame_id,output_frame_valid
);
// Setup captures the external bus. A local setup cycle registers each lane's
// validation/read mux; the local access then commits once and registers the
// global reply. External APB holds its payload until this reply is ready.
reg [1:0] bus_stage;
reg [7:0] bus_addr;
reg [31:0] bus_data,read_result;
reg [3:0] bus_strb;
reg bus_write,response_error;
wire [31:0] raw_rdata0,raw_rdata1;
reg [31:0] rdata0,rdata1;
// APB holds PSEL through stages 1/2 and PENABLE through stage 2; decode only
// the registered stage so M1 bridge state does not reach register enables.
wire bus_select=bus_stage==1 || bus_stage==2;
wire bus_enable=bus_stage==2;
wire lane_ready,lane_error;
wire filter_access=ORCH_LPF && bus_addr[7];
wire filter_error;wire [31:0] filter_read,filter_faults;
assign pready=bus_stage==3;
assign pslverr=psel && penable && bus_stage==3 && response_error;
always @(posedge pclk or negedge presetn) begin
 if(!presetn) begin
  bus_stage<=0;bus_addr<=0;bus_data<=0;bus_strb<=0;bus_write<=0;
  response_error<=0;prdata<=0;rdata0<=0;rdata1<=0;
 end else begin
  // Read-mux registers have no command/validation clock-enable fanout.
  rdata0<=raw_rdata0;rdata1<=raw_rdata1;
  if(!psel) bus_stage<=0;
  else if(!penable) begin
   bus_addr<=paddr;bus_data<=pwdata;bus_strb<=pstrb;bus_write<=pwrite;
   bus_stage<=1;
  end else case(bus_stage)
   1: bus_stage<=2;
   2: if(lane_ready) begin
    prdata<=read_result;response_error<=lane_error;bus_stage<=3;
   end
  endcase
 end
end
reg [6:0] selected;
reg [1:0] mask_bank;
reg [3:0] master_shift,joined_shift;
reg joined_valid;
reg join_pending;
reg signed [31+SAMPLE_FRAC:0] joined_left,joined_right;
reg [31:0] joined_data;
reg [31:0] frames,clips;
wire ready0,ready1,err0,err1,run0,run1,valid0,valid1;
wire req0,req1,ack0,ack1;
wire [28:0] addr0,addr1;
wire [255:0] response0,response1;
wire signed [31:0] left0,left1,right0,right1;
wire command=bus_addr==28;
wire invalid=bus_write && ((bus_addr==12 && bus_data>=128) || (bus_addr==124 && bus_data>=4));
wire select0=bus_select && !filter_access && !invalid && (!command || !selected[6]);
wire select1=bus_select && !filter_access && !invalid && (!command || selected[6]);
wire [31:0] lane_wdata=bus_addr==12 ? {26'b0,bus_data[5:0]} :
 bus_addr==124 ? {31'b0,bus_data[0]} : bus_data;
assign lane_ready=filter_access ? 1'b1 : command ? (selected[6] ? ready1 : ready0) : ready0 && ready1;
assign lane_error=filter_access ? (bus_write && (bus_strb!=15 || filter_error)) : bus_select && bus_enable && (invalid || (command ? (selected[6] ? err1 : err0) : err0 || err1));
wire wr=bus_select && bus_enable && bus_write && lane_ready && !lane_error;
wire filter_pair_ready,filtered_valid;wire signed [31+SAMPLE_FRAC:0] filtered_l,filtered_r,filtered_send_l,filtered_send_r;
wire filtered_source_read_valid;wire signed [31+SAMPLE_FRAC:0] filtered_source_dry_l,filtered_source_dry_r,filtered_source_send_l,filtered_source_send_r;
wire [31:0] filtered_output_frame_id;wire filtered_output_frame_valid;
wire [3:0] bucket_channel;wire signed [31:0] bucket0_l,bucket0_r,bucket1_l,bucket1_r;
wire join_pair=ORCH_LPF ? filter_pair_ready : valid0 && valid1 && !joined_valid && !join_pending;
wire signed [31:0] full_left=left0+left1,full_right=right0+right1;
wire signed [31:0] scaled_left=joined_left>>>(joined_shift+SAMPLE_FRAC),scaled_right=joined_right>>>(joined_shift+SAMPLE_FRAC);
assign raw_left=ORCH_LPF ? filtered_l : joined_left;
assign raw_right=ORCH_LPF ? filtered_r : joined_right;
assign raw_send_left=ORCH_LPF && PCM_SPATIAL ? filtered_send_l:0;
assign raw_send_right=ORCH_LPF && PCM_SPATIAL ? filtered_send_r:0;
assign raw_shift=ORCH_LPF ? master_shift : joined_shift;
assign source_read_valid=ORCH_LPF ? filtered_source_read_valid : 1'b0;
assign source_dry_l=ORCH_LPF ? filtered_source_dry_l : 0;
assign source_dry_r=ORCH_LPF ? filtered_source_dry_r : 0;
assign source_send_l=ORCH_LPF ? filtered_source_send_l : 0;
assign source_send_r=ORCH_LPF ? filtered_source_send_r : 0;
assign output_frame_id=ORCH_LPF ? filtered_output_frame_id : 0;
assign output_frame_valid=ORCH_LPF ? filtered_output_frame_valid : 0;
wire clipped=scaled_left>32767 || scaled_left< -32768 || scaled_right>32767 || scaled_right< -32768;
function [15:0] saturate;
 input signed [31:0] value;
 begin
  if(value>32767) saturate=16'h7fff;
  else if(value< -32768) saturate=16'h8000;
  else saturate=value[15:0];
 end
endfunction
assign enabled=run0 && run1;
assign audio_valid=(ORCH_LPF ? filtered_valid : joined_valid) && enabled;
assign audio_data=ORCH_LPF ? {saturate(filtered_r>>>(master_shift+SAMPLE_FRAC)),saturate(filtered_l>>>(master_shift+SAMPLE_FRAC))} : joined_data;
generate if(ORCH_LPF)begin: filtered
 orchestra_lpf_bank #(.SAMPLE_FRAC(SAMPLE_FRAC),.PCM_SPATIAL(PCM_SPATIAL),.SOURCE_SNAPSHOT(SOURCE_SNAPSHOT),.COEFF_FILE(LPF_COEFF_FILE)) lpf(.clk(pclk),.resetn(presetn),.run(enabled),.frame_tick(frame_tick),.stereo_width(stereo_width),.pcm_pan_l(pcm_pan_l),.pcm_pan_r(pcm_pan_r),.pcm_send(pcm_send),
  .pair_valid(valid0 && valid1),.pair_ready(filter_pair_ready),.read_channel(bucket_channel),
  .lane0_l(bucket0_l),.lane0_r(bucket0_r),.lane1_l(bucket1_l),.lane1_r(bucket1_r),
  .reg_write(wr && filter_access),.reg_addr(bus_addr),.reg_data(bus_data),.reg_read(filter_read),.reg_error(filter_error),
  .output_valid(filtered_valid),.output_ready(audio_ready),.output_l(filtered_l),.output_r(filtered_r),.output_send_l(filtered_send_l),.output_send_r(filtered_send_r),
  .source_read_en(source_read_en),.source_read_addr(source_read_addr),.source_read_valid(filtered_source_read_valid),
  .source_dry_l(filtered_source_dry_l),.source_dry_r(filtered_source_dry_r),.source_send_l(filtered_source_send_l),.source_send_r(filtered_source_send_r),
  .output_frame_id(filtered_output_frame_id),.output_frame_valid(filtered_output_frame_valid),.faults(filter_faults));
end else begin: unfiltered
 assign filter_pair_ready=0;assign bucket_channel=0;assign filtered_valid=0;
 assign filtered_l=0;assign filtered_r=0;assign filtered_send_l=0;assign filtered_send_r=0;assign filtered_source_read_valid=0;
 assign filtered_source_dry_l=0;assign filtered_source_dry_r=0;assign filtered_source_send_l=0;assign filtered_source_send_r=0;assign filtered_output_frame_id=0;
 assign filtered_output_frame_valid=0;
 assign filter_read=0;assign filter_error=0;assign filter_faults=0;
end endgenerate
always @(posedge pclk or negedge presetn) begin
 if(!presetn) begin
  selected<=0;mask_bank<=0;master_shift<=5;joined_shift<=5;joined_valid<=0;join_pending<=0;joined_left<=0;joined_right<=0;joined_data<=0;frames<=0;clips<=0;
 end else begin
  if(wr && bus_addr==12) selected<=bus_data[6:0];
  if(wr && bus_addr==124) mask_bank<=bus_data[1:0];
  if(wr && bus_addr==76) master_shift<=bus_data[3:0];
  if(!enabled) begin joined_valid<=0;join_pending<=0;end
  else if(ORCH_LPF)begin
   joined_valid<=0;join_pending<=0;
   if(filtered_valid && audio_ready)begin
    frames<=frames+1;
    if(($signed(filtered_l)>>>(master_shift+SAMPLE_FRAC))>32767 || ($signed(filtered_l)>>>(master_shift+SAMPLE_FRAC))< -32768 ||
       ($signed(filtered_r)>>>(master_shift+SAMPLE_FRAC))>32767 || ($signed(filtered_r)>>>(master_shift+SAMPLE_FRAC))< -32768)clips<=clips+1;
   end
  end else if(join_pair) begin
   joined_left<=full_left;joined_right<=full_right;joined_shift<=master_shift;join_pending<=1;
  end else if(join_pending) begin
   joined_data<={saturate(scaled_right),saturate(scaled_left)};joined_valid<=1;
   join_pending<=0;
   if(clipped) clips<=clips+1;
  end else if(joined_valid && audio_ready) begin joined_valid<=0;frames<=frames+1;end
 end
end
always @* begin
 read_result=selected[6] ? rdata1 : rdata0;
 case(bus_addr)
  0: read_result=32'h4d495836;
  8,68: read_result=mask_bank[1] ? rdata1 : rdata0;
  12: read_result=selected;
  40,52: read_result=rdata0+rdata1+filter_faults;
  44: read_result=clips;
  48: read_result=frames;
  72: read_result=rdata0|rdata1;
  76: read_result=master_shift;
  80: read_result=128;
  124: read_result=mask_bank;
 endcase
 if(filter_access)read_result=filter_read;
end
apb_piano_mixer #(.CLOCK_HZ(CLOCK_HZ),.SAMPLE_RATE(SAMPLE_RATE),.CAPACITY_BYTES(CAPACITY_BYTES),.VOICES(64),.RAW_OUTPUT(1),.EXTERNAL_FRAME(EXTERNAL_FRAME),.CHANNEL_BUCKETS(ORCH_LPF),.SAMPLE_FRAC(SAMPLE_FRAC)) lane0(
 .pclk(pclk),.presetn(presetn),.frame_tick(frame_tick),.psel(select0),.penable(bus_enable),.pwrite(bus_write),
 .paddr(bus_addr),.pstrb(bus_strb),.pwdata(lane_wdata),.prdata(raw_rdata0),.pready(ready0),.pslverr(err0),
 .request(req0),.request_addr(addr0),.acknowledge(ack0),.response_data(response0),
 .enabled(run0),.audio_valid(valid0),.audio_data(),.audio_ready(join_pair),
 .audio_sum_left(left0),.audio_sum_right(right0),.bucket_read_channel(bucket_channel),.bucket_left(bucket0_l),.bucket_right(bucket0_r));
apb_piano_mixer #(.CLOCK_HZ(CLOCK_HZ),.SAMPLE_RATE(SAMPLE_RATE),.CAPACITY_BYTES(CAPACITY_BYTES),.VOICES(64),.RAW_OUTPUT(1),.EXTERNAL_FRAME(EXTERNAL_FRAME),.CHANNEL_BUCKETS(ORCH_LPF),.SAMPLE_FRAC(SAMPLE_FRAC)) lane1(
 .pclk(pclk),.presetn(presetn),.frame_tick(frame_tick),.psel(select1),.penable(bus_enable),.pwrite(bus_write),
 .paddr(bus_addr),.pstrb(bus_strb),.pwdata(lane_wdata),.prdata(raw_rdata1),.pready(ready1),.pslverr(err1),
 .request(req1),.request_addr(addr1),.acknowledge(ack1),.response_data(response1),
 .enabled(run1),.audio_valid(valid1),.audio_data(),.audio_ready(join_pair),
 .audio_sum_left(left1),.audio_sum_right(right1),.bucket_read_channel(bucket_channel),.bucket_left(bucket1_l),.bucket_right(bucket1_r));
assign request0=req0;assign request_addr0=addr0;
assign request1=req1;assign request_addr1=addr1;
assign ack0=acknowledge0;assign response0=response_data0;
assign ack1=acknowledge1;assign response1=response_data1;
endmodule
