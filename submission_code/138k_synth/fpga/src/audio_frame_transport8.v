// Standalone eight-channel transport candidate. This deliberately mirrors
// apb_audio_es9080's PCLK FIFO and held-payload/toggle mailbox CDC.
// Frame packing: channel n is frame[n*32 +: 32]. For S24, bits[23:0]
// contain sign-extended audio and bits[31:24] must equal the sign bit.
// Each 32-bit slot has the I2S delay bit, 24 sample bits, then seven pad bits.
// The resulting wire word is the sample left-aligned in its 32-bit slot.
// network_sd/ws is an independent S16-in-32 headphone tap: sat16(round(S24/64)).
// Its downstream Ethernet tap must use unity gain; the legacy x4 stage must bypass.
`timescale 1ns/1ps
module audio_frame_transport8 #(
    parameter FIFO_BITS=9,
    parameter CLK_HZ=50000000,
    parameter AUDIO_DIV=4,
    parameter CPU_HEADPHONE_COPY=0
)(
    input pclk, input presetn, input audio_clk, input [1:0] audio_locked,
    input psel, input penable, input pwrite,
    input [7:0] paddr, input [3:0] pstrb, input [31:0] pwdata,
    output reg [31:0] prdata, output pready, output pslverr,
    output reg es_bck, output reg es_ws, output reg [3:0] es_sd,
    input es_scl, input es_sda, output es_chip_en,
    input dma_valid, input [255:0] dma_data, output dma_ready,
    output reg network_sd, output reg network_ws
);
localparam DEPTH=(1<<FIFO_BITS);
reg run,amp_on,paused,dma_mode;
reg [3:0] gain_shift;
reg [25:0] edge_hz;
wire link_resetn=presetn && (&audio_locked);
(* async_reg="true" *) reg [1:0] bus_reset_sync,audio_reset_sync;
always @(posedge pclk or negedge link_resetn)
 if(!link_resetn)bus_reset_sync<=0; else bus_reset_sync<={bus_reset_sync[0],1'b1};
always @(posedge audio_clk or negedge link_resetn)
 if(!link_resetn)audio_reset_sync<=0; else audio_reset_sync<={audio_reset_sync[0],1'b1};
wire bus_resetn=bus_reset_sync[1],audio_resetn=audio_reset_sync[1];
wire access=psel && penable;
wire bad_write=pwrite && pstrb!=4'hf;
wire wr=access && pwrite && pready && !pslverr;
reg [3:0] dac_gpio;
(* async_reg="true" *) reg [1:0] sda_sync,scl_sync;
(* async_reg="true" *) reg [1:0] lock0_sync,lock1_sync,ready_sync;
assign es_chip_en=dac_gpio[2];
always @(posedge pclk) begin
 if(!presetn)begin dac_gpio<=4'b0011;sda_sync<=2'b11;scl_sync<=2'b11;end
 else begin
  sda_sync<={sda_sync[0],es_sda};scl_sync<={scl_sync[0],es_scl};
  if(wr && paddr==8'h34)dac_gpio<={pwdata[3:2],2'b11};
 end
end

reg [FIFO_BITS-1:0] wr_ptr,rd_ptr;
reg [FIFO_BITS:0] level;
reg [255:0] memory[0:DEPTH-1];
reg [255:0] head;
reg [31:0] underruns,frames;
wire full=(level==DEPTH),empty=(level==0);
// Capture a valid flush during APB SETUP so it reaches the FIFO and DMA
// backpressure logic from a local register, not through the APB strobe decode.
// APB requires the transfer payload to remain stable into ACCESS.
reg flush_pending;
always @(posedge pclk) begin
 if(!bus_resetn)flush_pending<=0;
 else if(access)flush_pending<=0;
 else flush_pending<=psel && !penable && pwrite && paddr==8'h04 &&
                     pstrb==4'hf && pwdata[2];
end
wire flush=access && flush_pending;
wire dma_push=dma_mode && dma_valid && dma_ready;
wire cpu_push=access && pwrite && paddr==8'h10 && !bad_write && !dma_mode && !full;
wire push=cpu_push || dma_push;
// Block producer handshakes from APB SETUP through ACCESS, and while the
// transport bus domain is held in reset. The flush action itself remains
// qualified by ACCESS above.
assign dma_ready=dma_mode && bus_resetn && !full && !flush_pending;
function [255:0] cpu_frame;
 input [31:0] pcm;
 reg signed [23:0] left24,right24;
 begin
  left24=$signed(pcm[15:0])<<<8;right24=$signed(pcm[31:16])<<<8;
  cpu_frame=0;cpu_frame[31:0]={{8{left24[23]}},left24};
  cpu_frame[63:32]={{8{right24[23]}},right24};
  if(CPU_HEADPHONE_COPY)cpu_frame[255:192]=cpu_frame[63:0];
 end
endfunction

reg request_toggle,commit_toggle,commit_active,commit_nonempty;
(* async_reg="true" *) reg [1:0] request_sync,commit_sync;
reg request_seen,commit_seen,response_ack,response_active,response_nonempty,response_amp;
reg [3:0] response_gain;
reg [255:0] response_data;
reg [255:0] pending_frame;
reg pending_valid,pending_active,pending_nonempty,pending_amp;
reg [3:0] pending_gain,active_gain;
(* async_reg="true" *) reg [1:0] ack_sync,play_sync,stream_sync;
reg ack_seen,stream_frame_on,active_amp;
reg [15:0] flush_epoch,flush_gray,response_epoch,pending_epoch,commit_epoch;
(* async_reg="true" *) reg [15:0] epoch_sync0,epoch_sync1;
wire [15:0] next_epoch=flush_epoch+1'b1;
reg [5:0] bit_index;
reg [2:0] div_count;
reg [255:0] active_frame;
reg [31:0] bclk_count,bclk_gray;
(* async_reg="true" *) reg [31:0] bclk_gray_sync0,bclk_gray_sync1;
reg [7:0] cdc_faults,cdc_fault_gray;
(* async_reg="true" *) reg [7:0] fault_gray_sync0,fault_gray_sync1;
function [31:0] ungray;
 input [31:0] value; integer i;
 begin ungray[31]=value[31];for(i=30;i>=0;i=i-1)ungray[i]=ungray[i+1]^value[i];end
endfunction
function [23:0] sat_shift;
 input [23:0] x; input [3:0] sh;
 reg [23:0] magnitude;
 begin
  magnitude=x[23]?(~x+1'b1):x;magnitude=magnitude>>sh;
  sat_shift=x[23]?(~magnitude+1'b1):magnitude;
 end
endfunction
// DAC output gain x4 (+12 dB), saturated: the top three bits must agree to fit.
function [23:0] dac_sample;
 input [23:0] x;input [3:0] sh;
 reg [23:0] scaled;
 begin
  scaled=sat_shift(x,sh);
  if(!scaled[23] && scaled[22:21]!=2'b00)dac_sample=24'h7fffff;
  else if(scaled[23] && scaled[22:21]!=2'b11)dac_sample=24'h800000;
  else dac_sample={scaled[21:0],2'b00};
 end
endfunction
function [15:0] network_sample;
 input [23:0] x;
 reg signed [24:0] rounded;
 begin
  // Arithmetic floor-shift after bias rounds ties away from zero for both signs.
  rounded=$signed({x[23],x})+(x[23]?25'sd31:25'sd32);
  rounded=rounded>>>6;
  if(rounded>32767)network_sample=16'h7fff;
  else if(rounded< -32768)network_sample=16'h8000;
  else network_sample=rounded[15:0];
 end
endfunction
function serial_bit;
 input [255:0] frame; input [3:0] channel; input [5:0] index; input [3:0] sh;
 reg [5:0] sample_bit;
 reg [3:0] sample_channel;
 reg [23:0] sample;
 begin
  if(index<=23)sample_bit=23-index;
  else if(index>=32 && index<=55)sample_bit=55-index;
  else sample_bit=0;
  sample_channel=channel+((index>=31 && index<=62)?1'b1:1'b0);
 sample=dac_sample(frame[sample_channel*32 +: 24],sh);
  if(index<=23 || (index>=32 && index<=55))serial_bit=sample[sample_bit];
  else serial_bit=1'b0;
 end
endfunction
function network_bit;
 input [255:0] frame;input [3:0] channel;input [5:0] index;
 reg [3:0] sample_channel,sample_bit;
 reg [15:0] sample;
 begin
  sample_channel=channel+((index>=31&&index<=62)?1'b1:1'b0);
  sample=network_sample(frame[sample_channel*32 +:24]);
  if(index<=15)begin sample_bit=15-index;network_bit=sample[sample_bit];end
  else if(index>=32&&index<=47)begin sample_bit=47-index;network_bit=sample[sample_bit];end
  else network_bit=1'b0;
 end
endfunction
wire frame_edge=(commit_sync[1]!=commit_seen) && commit_active && run && !paused && !flush && commit_epoch==flush_gray;
wire pop=frame_edge && commit_nonempty && !empty;
assign pready=!(access && pwrite && paddr==8'h10 && full && !bad_write);
assign pslverr=access && (paddr[1:0]!=0 || bad_write ||
 (pwrite && paddr!=8'h04 && paddr!=8'h08 && paddr!=8'h10 && paddr!=8'h24 && paddr!=8'h28 && paddr!=8'h34) ||
 (!pwrite && (paddr>8'h4c || paddr==8'h2c)) ||
 (pwrite && paddr==8'h10 && dma_mode) ||
 (pwrite && paddr==8'h28 && (run || pwdata>1)) ||
 (pwrite && paddr==8'h24 && pwdata>15) ||
 (pwrite && paddr==8'h08 && (run || pwdata!=2822400)));
always @* begin
 case(paddr)
 8'h00:prdata=32'h41554638; // AUF8: atomic 8 x S24-in-32 transport
 8'h04:prdata={28'b0,paused,1'b0,amp_on,run};
 8'h08:prdata={6'b0,edge_hz};8'h0c:prdata=level;
 8'h14:prdata=underruns;8'h18:prdata=frames;8'h1c:prdata=DEPTH;
 8'h20:prdata={28'b0,paused,run,full,empty};8'h24:prdata={28'b0,gain_shift};
 8'h28:prdata=dma_mode;8'h30:prdata=32'h45533930;
 8'h34:prdata={28'd0,dac_gpio};8'h38:prdata={30'd0,scl_sync[1],sda_sync[1]};
 8'h3c:prdata=32'h4d314938;8'h40:prdata={28'd0,1'b1,ready_sync[1],lock1_sync[1],lock0_sync[1]};
  8'h44:prdata=ungray(bclk_gray_sync1);8'h48:prdata=ungray({24'd0,fault_gray_sync1});
  8'h4c:prdata=24;default:prdata=0;
 endcase
end
always @(posedge pclk) begin
 if(push)memory[wr_ptr]<=dma_push ? dma_data : cpu_frame(pwdata);
 head<=memory[rd_ptr];
end
always @(posedge pclk) begin
 if(!bus_resetn)begin run<=0;amp_on<=0;paused<=0;gain_shift<=0;edge_hz<=2822400;dma_mode<=0;end
 else begin
  if(wr && paddr==8'h04)begin run<=pwdata[0];amp_on<=pwdata[1]&&pwdata[0];paused<=pwdata[3]&&pwdata[0];end
  if(wr && paddr==8'h08)edge_hz<=pwdata[25:0];
  if(wr && paddr==8'h24)gain_shift<=pwdata[3:0];
  if(wr && paddr==8'h28)dma_mode<=pwdata[0];
 end
end
always @(posedge pclk) begin
 if(!bus_resetn || flush)begin wr_ptr<=0;rd_ptr<=0;level<=0;underruns<=0;frames<=0;end
 else begin
  if(push)wr_ptr<=wr_ptr+1'b1;if(pop)rd_ptr<=rd_ptr+1'b1;
  case({push,pop})2'b10:level<=level+1'b1;2'b01:level<=level-1'b1;default:level<=level;endcase
  if(frame_edge)begin frames<=frames+1'b1;if(!commit_nonempty)underruns<=underruns+1'b1;end
 end
end
always @(posedge pclk) begin
 if(!bus_resetn)begin
  request_sync<=0;commit_sync<=0;request_seen<=0;commit_seen<=0;response_ack<=0;
  response_data<=0;response_active<=0;response_nonempty<=0;response_epoch<=0;
  response_amp<=0;response_gain<=0;
  fault_gray_sync0<=0;fault_gray_sync1<=0;bclk_gray_sync0<=0;bclk_gray_sync1<=0;
  lock0_sync<=0;lock1_sync<=0;ready_sync<=0;
 end else begin
  request_sync<={request_sync[0],request_toggle};commit_sync<={commit_sync[0],commit_toggle};
  fault_gray_sync0<=cdc_fault_gray;fault_gray_sync1<=fault_gray_sync0;
  bclk_gray_sync0<=bclk_gray;bclk_gray_sync1<=bclk_gray_sync0;
  lock0_sync<={lock0_sync[0],audio_locked[0]};lock1_sync<={lock1_sync[0],audio_locked[1]};
  ready_sync<={ready_sync[0],audio_resetn};
  if(request_sync[1]!=request_seen)begin
   request_seen<=request_sync[1];response_ack<=request_sync[1];response_epoch<=flush_gray;
   response_active<=run&&!paused&&!flush;response_nonempty<=!empty;
   response_amp<=amp_on;response_gain<=gain_shift;
   response_data<=(run&&!paused&&!flush&&!empty)?head:256'd0;
  end
  if(commit_sync[1]!=commit_seen)commit_seen<=commit_sync[1];
 end
end
always @(posedge pclk)begin
 if(!bus_resetn)begin flush_epoch<=0;flush_gray<=0;end
 else if(flush)begin flush_epoch<=next_epoch;flush_gray<=(next_epoch>>1)^next_epoch;end
end
// The 16-bit Gray flush tag is held stable across the audio domain. Its
// two-stage synchronizer mirrors the existing module's epoch transfer.
always @(posedge audio_clk or negedge audio_resetn)begin
 if(!audio_resetn)begin
  epoch_sync0<=0;epoch_sync1<=0;end
 else begin epoch_sync0<=flush_gray;epoch_sync1<=epoch_sync0;end
end
always @(posedge audio_clk or negedge audio_resetn)begin
 if(!audio_resetn)begin
  div_count<=0;es_bck<=1;es_ws<=0;es_sd<=0;network_sd<=0;network_ws<=1;bit_index<=63;
  request_toggle<=0;commit_toggle<=0;commit_active<=0;commit_nonempty<=0;
  ack_sync<=0;play_sync<=0;stream_sync<=0;ack_seen<=0;stream_frame_on<=0;active_amp<=0;
  pending_valid<=0;pending_frame<=0;pending_active<=0;pending_nonempty<=0;pending_amp<=0;
  pending_gain<=0;active_gain<=0;pending_epoch<=0;commit_epoch<=0;
  bclk_count<=0;bclk_gray<=0;cdc_faults<=0;cdc_fault_gray<=0;
  active_frame<=0;
 end else begin
  stream_sync<={stream_sync[0],dac_gpio[3]};
  ack_sync<={ack_sync[0],response_ack};play_sync<={play_sync[0],run&&!paused};
  if(ack_sync[1]!=ack_seen)begin
   ack_seen<=ack_sync[1];pending_frame<=response_data;pending_active<=response_active;
   pending_nonempty<=response_nonempty;pending_epoch<=response_epoch;pending_valid<=1;
   pending_amp<=response_amp;pending_gain<=response_gain;
  end
  if(div_count==AUDIO_DIV-1)begin
   div_count<=0;es_bck<=~es_bck;
   if(es_bck)begin
    bclk_count<=bclk_count+1'b1;bclk_gray<=((bclk_count+1'b1)>>1)^(bclk_count+1'b1);
    if(bit_index==63)stream_frame_on<=stream_sync[1];
    if(bit_index==63)es_ws<=1'b0;
    else if(bit_index==31)es_ws<=stream_frame_on;
    network_ws<=(bit_index==63)?1'b0:(bit_index==31)?1'b1:network_ws;
    es_sd[0]<=(stream_frame_on&&active_amp)?serial_bit(active_frame,0,bit_index,active_gain):1'b0;
    es_sd[1]<=(stream_frame_on&&active_amp)?serial_bit(active_frame,2,bit_index,active_gain):1'b0;
    es_sd[2]<=(stream_frame_on&&active_amp)?serial_bit(active_frame,4,bit_index,active_gain):1'b0;
    es_sd[3]<=(stream_frame_on&&active_amp)?serial_bit(active_frame,6,bit_index,active_gain):1'b0;
    network_sd<=network_bit(active_frame,6,bit_index);
    if(bit_index==59)request_toggle<=~request_toggle;
    if(bit_index==63)begin
     active_frame<=(pending_valid&&pending_active&&play_sync[1]&&pending_epoch==epoch_sync1)?pending_frame:256'd0;
     active_gain<=(pending_valid&&pending_active&&play_sync[1]&&pending_epoch==epoch_sync1)?pending_gain:4'd0;
     active_amp<=pending_valid&&pending_active&&pending_amp&&play_sync[1]&&pending_epoch==epoch_sync1;
     commit_toggle<=~commit_toggle;commit_active<=pending_valid&&pending_active&&play_sync[1]&&pending_epoch==epoch_sync1;
     commit_nonempty<=pending_nonempty;commit_epoch<=pending_epoch;pending_valid<=0;
     if(play_sync[1]&&!pending_valid)begin cdc_faults<=cdc_faults+1'b1;cdc_fault_gray<=((cdc_faults+1'b1)>>1)^(cdc_faults+1'b1);end
    end
    bit_index<=bit_index+1'b1;
   end
  end else div_count<=div_count+1'b1;
 end
end
endmodule
