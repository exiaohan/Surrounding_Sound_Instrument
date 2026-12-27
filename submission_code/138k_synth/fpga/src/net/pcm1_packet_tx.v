// One complete Ethernet/IPv4/UDP PCM1 frame, compatible with the 60K display.
// Frame buffering downstream keeps the MAC valid continuously through EOF.
module pcm1_packet_tx #(
 parameter [47:0] LOCAL_MAC=48'h020000000138,
 parameter [31:0] LOCAL_IP=32'hc0a8018a,
 parameter [47:0] DEST_MAC=48'h020000000060,
 parameter [31:0] DEST_IP=32'hc0a8013c,
 parameter DYNAMIC_DEST=0
)(input clk,input resetn,input [95:0] keys,
 input [47:0] peer_mac,input peer_valid,
 input [32:0] pcm,input pcm_valid,output pcm_ready,input [9:0] occupancy,
 output [7:0] data,output valid,output last,input ready,output abort_frame,
 output reg [31:0] packets,output reg [31:0] aborted,output idle);
localparam IDLE=0,HEADER=1,SAMPLES=2;
reg [1:0] state;
reg [6:0] header_pos,frame_pos;
// Registered one-hot selector cuts header position decoding before byte mux.
reg [73:0] header_select;
reg [1:0] byte_pos;
reg [31:0] seq_counter,snapshot_sequence;
reg [95:0] snapshot_keys;
reg armed;
// One sample skid register removes the BSRAM gap flag from the FIFO pointer
// feedback path. No new memory block is required.
reg [32:0] sample_word;reg sample_valid;
// Elastic byte register cuts the variable-MAC/header mux before frame BSRAM.
reg [7:0] output_byte;reg output_valid,output_last,output_abort;
wire emit_ready=!output_valid || ready;
reg [47:0] snapshot_mac;
wire destination_ready=!DYNAMIC_DEST || peer_valid;
assign idle=(state==IDLE);
function [15:0] checksum;
 input [31:0] src,dst;reg [31:0] sum;
 begin
  sum=32'h4500+32'd572+32'h4000+32'h4011+src[31:16]+src[15:0]+dst[31:16]+dst[15:0];
  sum=(sum&32'hffff)+(sum>>16);sum=(sum&32'hffff)+(sum>>16);
  checksum=~sum[15:0];
 end
endfunction
localparam [15:0] IP_CHECKSUM=checksum(LOCAL_IP,DEST_IP);
function [7:0] header_byte;
 input [6:0] pos;
 input [47:0] destination;
 begin
  case(pos)
   0:header_byte=destination[47:40];1:header_byte=destination[39:32];
   2:header_byte=destination[31:24];3:header_byte=destination[23:16];
   4:header_byte=destination[15:8];5:header_byte=destination[7:0];
   6:header_byte=LOCAL_MAC[47:40];7:header_byte=LOCAL_MAC[39:32];
   8:header_byte=LOCAL_MAC[31:24];9:header_byte=LOCAL_MAC[23:16];
   10:header_byte=LOCAL_MAC[15:8];11:header_byte=LOCAL_MAC[7:0];
   12:header_byte=8'h08;13:header_byte=0;
   14:header_byte=8'h45;15:header_byte=0;16:header_byte=8'h02;17:header_byte=8'h3c;
   18,19:header_byte=0;20:header_byte=8'h40;21:header_byte=0;
   22:header_byte=8'h40;23:header_byte=8'h11;
   24:header_byte=IP_CHECKSUM[15:8];25:header_byte=IP_CHECKSUM[7:0];
   26:header_byte=LOCAL_IP[31:24];27:header_byte=LOCAL_IP[23:16];
   28:header_byte=LOCAL_IP[15:8];29:header_byte=LOCAL_IP[7:0];
   30:header_byte=DEST_IP[31:24];31:header_byte=DEST_IP[23:16];
   32:header_byte=DEST_IP[15:8];33:header_byte=DEST_IP[7:0];
   34,36:header_byte=8'h13;35,37:header_byte=8'h8c;
   38:header_byte=8'h02;39:header_byte=8'h28;40,41:header_byte=0;
   42:header_byte="P";43:header_byte="C";44:header_byte="M";45:header_byte="1";
   46:header_byte=snapshot_sequence[7:0];47:header_byte=snapshot_sequence[15:8];
   48:header_byte=snapshot_sequence[23:16];49:header_byte=snapshot_sequence[31:24];
   50:header_byte=8'h44;51:header_byte=8'hac;52,53:header_byte=0;
   54:header_byte=8'h80;55:header_byte=0;56:header_byte=1;57:header_byte=0;
   58:header_byte=snapshot_keys[7:0];59:header_byte=snapshot_keys[15:8];
   60:header_byte=snapshot_keys[23:16];61:header_byte=snapshot_keys[31:24];
   62:header_byte=snapshot_keys[39:32];63:header_byte=snapshot_keys[47:40];
   64:header_byte=snapshot_keys[55:48];65:header_byte=snapshot_keys[63:56];
   66:header_byte=snapshot_keys[71:64];67:header_byte=snapshot_keys[79:72];
   68:header_byte=snapshot_keys[87:80];
   default:header_byte=0;
  endcase
 end
endfunction
reg [7:0] header_mux;
integer hi;
always @*begin
 header_mux=0;
 for(hi=0;hi<74;hi=hi+1)
  header_mux=header_mux | ({8{header_select[hi]}} & header_byte(hi,snapshot_mac));
end
wire gap=(state==SAMPLES && byte_pos==0 && sample_valid && sample_word[32]);
wire emit_valid=(state==HEADER) || (state==SAMPLES && sample_valid && !gap);
wire emit_abort=gap && emit_ready;
wire [7:0] emit_byte=(state==HEADER)?header_mux:sample_word[8*byte_pos+:8];
wire emit_last=(state==SAMPLES && frame_pos==127 && byte_pos==3);
wire release_sample=(state==SAMPLES && sample_valid && emit_ready && (gap || byte_pos==3));
assign abort_frame=output_valid && output_abort && ready;
assign valid=output_valid && !output_abort;
assign data=output_byte;
assign last=output_last;
assign pcm_ready=(state==SAMPLES && (!sample_valid || (release_sample && !gap && !emit_last)));
always @(posedge clk or negedge resetn)begin
 if(!resetn)begin sample_word<=0;sample_valid<=0;output_byte<=0;output_valid<=0;output_last<=0;output_abort<=0;end
 else begin
  if(release_sample)sample_valid<=0;
  if(pcm_ready && pcm_valid)begin sample_word<=pcm;sample_valid<=1;end
  if(emit_ready)begin
   output_valid<=emit_valid || emit_abort;
   output_byte<=emit_byte;output_last<=emit_last;output_abort<=emit_abort;
  end
 end
end
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  state<=IDLE;header_pos<=0;header_select<=0;frame_pos<=0;byte_pos<=0;
  seq_counter<=0;snapshot_sequence<=0;snapshot_keys<=0;packets<=0;aborted<=0;armed<=0;snapshot_mac<=0;
 end else begin
  // Occupancy/Gray decode drives one register, rather than 96 snapshot CEs.
  // No FIFO reads occur in IDLE, so a qualified count cannot decrease here.
  armed<=(state==IDLE && occupancy>=128 && pcm_valid && destination_ready);
  case(state)
  IDLE:if(armed && pcm_valid && destination_ready) begin
   snapshot_mac<=DYNAMIC_DEST ? peer_mac:DEST_MAC;
   snapshot_sequence<=seq_counter;seq_counter<=seq_counter+1'b1;
   snapshot_keys<={8'd0,keys[87:0]};header_pos<=0;header_select<=74'd1;state<=HEADER;
  end
  HEADER:if(emit_ready) begin
   header_select<={header_select[72:0],1'b0};
   if(header_pos==73) begin frame_pos<=0;byte_pos<=0;state<=SAMPLES;end
   else header_pos<=header_pos+1'b1;
  end
  SAMPLES:if(emit_abort) begin state<=IDLE;aborted<=aborted+1'b1;end
   else if(emit_valid && emit_ready) begin
    byte_pos<=byte_pos+1'b1;
    if(byte_pos==3) begin
     frame_pos<=frame_pos+1'b1;
     if(frame_pos==127) begin state<=IDLE;packets<=packets+1'b1;end
    end
   end
  default:state<=IDLE;
  endcase
 end
end
endmodule
