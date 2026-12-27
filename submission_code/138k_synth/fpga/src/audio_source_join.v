// Scene-candidate source join. Synth generation frame F is rendered at tick F+2.
// PCM's local epoch is mapped to the common tick epoch, including independent
// piano start/stop. Four FM snapshots buffer the original numbered generation
// frames. A complete frame contains 16 PCM channels and four FM banks; disabled
// sources contribute zero. Stopping PCM cancels an uncommitted source group
// because the PCM engine clears its snapshots on stop. Cancellation is explicit
// in canceled_pcm_frames; independently running FM is retained.
// PCM source words retain their real Q8 precision:
// converting to S24-scale integers is round_away(Q8_word / 2^master_shift).
// A fetched PCM group commits at its final source-read handshake. Stop before
// that edge cancels the complete group; stop after it preserves the group.
// Multiple source frames may be in flight; this is a per-frame read commit.
// Source buses are S32, NOT clipped individually to the DAC's S24 range.
module audio_source_join (
 input clk, input resetn, input run, input frame_tick,
 input pcm_enabled, input fm_enabled, input initializing,
 output [31:0] tick_frame_id,
 input pcm_frame_valid, input [31:0] pcm_frame_id, input [3:0] pcm_shift,output pcm_ready,
 output pcm_read_en, output [3:0] pcm_read_addr, input pcm_read_valid,
 input signed [39:0] pcm_dry_l,pcm_dry_r,pcm_send_l,pcm_send_r,
 input fm_valid, output fm_ready, input [31:0] fm_frame_id,
 input [127:0] fm_dry_l,fm_dry_r,fm_send_l,fm_send_r,
 output begin_valid, input begin_ready, output [15:0] begin_frame_id,
 output signed [23:0] send_l,send_r,
 output source_valid, input source_ready, output [7:0] source_id,
 output signed [31:0] dry_l,dry_r, output source_last,
 output reg [31:0] faults, output reg [31:0] saturations,
 output reg [31:0] joined_frames,output reg [31:0] canceled_pcm_frames
);
 localparam IDLE=0, SETTLE=1, CHECK=2, PCM_ADDR=3, PCM_WAIT=4,
            FM_COPY=5, BEGIN_FRAME=6, STREAM=7, PCM_BIAS=8, PCM_SCALE=9, PCM_ACCUM=10;
 reg [3:0] state;
 reg [31:0] counter,pcm_epoch,target_id,source_tag;
 reg pcm_seen;
 reg [1:0] warmup;
 reg [3:0] source_index,shift_q;
 reg [4:0] stream_index;
 reg need_pcm,need_fm;
 // Hold each accepted synchronous-RAM beat while scaling and 45-bit send
 // accumulation run in separate cycles. The final read handshake is still
 // the atomic PCM-group commit point.
 reg pcm_committed,pcm_cancel_seen;
 // The numeric pipeline drains independently of the functional frame FSM so
 // its per-read saturation event is retained if run aborts the frame.
 reg [2:0] pcm_pipe_valid;
 reg signed [39:0] pcm_raw_l,pcm_raw_r,pcm_raw_sl,pcm_raw_sr;
 reg [3:0] pcm_raw_shift,pcm_adjusted_shift;
 reg [3:0] pcm_pending_index;
 reg signed [40:0] pcm_adjusted_l,pcm_adjusted_r,pcm_adjusted_sl,pcm_adjusted_sr;
 reg signed [39:0] pcm_scaled_l,pcm_scaled_r,pcm_scaled_sl,pcm_scaled_sr;
 reg pcm_pending_saturated;
 reg [31:0] epoch_by_frame[0:3];
 reg [1:0] enabled_by_frame[0:3];
 reg [31:0] tick_tag[0:3];
 reg [3:0] tick_valid;
 (* syn_ramstyle="distributed_ram" *) reg [511:0] fm_frames[0:3];
 reg [31:0] fm_tags[0:3]; reg [3:0] fm_present;
 (* syn_ramstyle="block_ram" *) reg signed [31:0] left_sources[0:19],right_sources[0:19];
 reg signed [31:0] source_l_q,source_r_q;
 // 16 full-range S40 PCM sends plus four S32 FM sends require 45 signed
 // bits. Keep this headroom until the final S24 clip, including cancellation
 // between large opposite-polarity sources.
 reg signed [44:0] send_sum_l,send_sum_r;
 wire [31:0] requested=counter-2;
 wire [1:0] target_slot=target_id[1:0];
 wire [511:0] fm_payload=fm_frames[target_slot];
// FM_COPY maintains source_index in 0..3. Restrict the variable part-select
// to its actual bank index width instead of synthesizing a wider crossbar.
wire signed [31:0] fdl=fm_payload[32*source_index[1:0]+:32];
wire signed [31:0] fdr=fm_payload[128+32*source_index[1:0]+:32];
wire signed [31:0] fsl=fm_payload[256+32*source_index[1:0]+:32];
wire signed [31:0] fsr=fm_payload[384+32*source_index[1:0]+:32];
 assign tick_frame_id=counter;
 assign fm_ready=1'b1;
 assign pcm_read_en=run && (state==PCM_ADDR) && need_pcm && pcm_enabled;
 assign pcm_read_addr=source_index;
 assign pcm_ready=(run && state==PCM_WAIT && need_pcm && pcm_enabled && pcm_read_valid && source_index==15);
 assign begin_valid=state==BEGIN_FRAME;
 assign begin_frame_id=target_id[15:0];
 assign send_l=clip24(send_sum_l);assign send_r=clip24(send_sum_r);
 assign source_valid=state==STREAM;
 assign source_id={3'b0,stream_index};
// Enabled groups are fully written before STREAM, while disabled groups must
// contribute zero. The source memories use a synchronous read port; prefetch
// the next index only when the current item will be accepted.
wire source_group_enabled=(stream_index<16) ? need_pcm : need_fm;
wire [4:0] source_read_index=(state==STREAM && source_ready && stream_index!=19) ? stream_index+1'b1 : stream_index;
assign dry_l=source_group_enabled ? source_l_q : 32'sd0;
assign dry_r=source_group_enabled ? source_r_q : 32'sd0;
 assign source_last=stream_index==19;
 function signed [40:0] pcm_round_bias;
  input signed [39:0] value; input [3:0] bits;
  reg signed [40:0] adjusted,half;
  begin
   if(bits==0)pcm_round_bias={{1{value[39]}},value};
   else begin
    adjusted={{1{value[39]}},value};
    half=41'sd1 << (bits-1);
    adjusted=adjusted+half-((value<0)?41'sd1:41'sd0);
    pcm_round_bias=adjusted;
   end
  end
 endfunction
 function signed [39:0] pcm_shift_value;
  input signed [40:0] adjusted; input [3:0] bits;
  reg signed [40:0] shifted;
  begin
   shifted=adjusted>>>bits;
   pcm_shift_value=shifted[39:0];
  end
 endfunction
 function signed [31:0] clip32;
  input signed [39:0] value;
  begin
   if(value>40'sd2147483647)clip32=32'sh7fffffff;
   else if(value< -40'sd2147483648)clip32=32'sh80000000;
   else clip32=value[31:0];
  end
 endfunction
 function signed [23:0] clip24;
  input signed [44:0] value;
  begin
   if(value>45'sd8388607)clip24=24'sh7fffff;
   else if(value< -45'sd8388608)clip24=24'sh800000;
   else clip24=value[23:0];
  end
 endfunction
 wire signed [39:0] pipe_scaled_l=pcm_shift_value(pcm_adjusted_l,pcm_adjusted_shift);
 wire signed [39:0] pipe_scaled_r=pcm_shift_value(pcm_adjusted_r,pcm_adjusted_shift);
 wire signed [39:0] pipe_scaled_sl=pcm_shift_value(pcm_adjusted_sl,pcm_adjusted_shift);
 wire signed [39:0] pipe_scaled_sr=pcm_shift_value(pcm_adjusted_sr,pcm_adjusted_shift);
 wire pcm_read_accept=run && state==PCM_WAIT && need_pcm && pcm_enabled && pcm_read_valid;
 wire pcm_clip_event=pcm_pipe_valid[2] && pcm_pending_saturated;
wire frame_clip_event=run && (state==BEGIN_FRAME) && begin_ready &&
  (send_sum_l>45'sd8388607||send_sum_l< -45'sd8388608||send_sum_r>45'sd8388607||send_sum_r< -45'sd8388608);
 wire signed [40:0] pipe_adjusted_l=pcm_round_bias(pcm_raw_l,pcm_raw_shift);
 wire signed [40:0] pipe_adjusted_r=pcm_round_bias(pcm_raw_r,pcm_raw_shift);
 wire signed [40:0] pipe_adjusted_sl=pcm_round_bias(pcm_raw_sl,pcm_raw_shift);
 wire signed [40:0] pipe_adjusted_sr=pcm_round_bias(pcm_raw_sr,pcm_raw_shift);
 integer j;
 always @(posedge clk or negedge resetn)begin
  if(!resetn)begin
   pcm_pipe_valid<=0;pcm_raw_l<=0;pcm_raw_r<=0;pcm_raw_sl<=0;pcm_raw_sr<=0;
   pcm_raw_shift<=0;pcm_adjusted_shift<=0;
   pcm_adjusted_l<=0;pcm_adjusted_r<=0;pcm_adjusted_sl<=0;pcm_adjusted_sr<=0;
   pcm_scaled_l<=0;pcm_scaled_r<=0;pcm_scaled_sl<=0;pcm_scaled_sr<=0;pcm_pending_saturated<=0;
  end else begin
   pcm_pipe_valid<={pcm_pipe_valid[1:0],pcm_read_accept};
   if(pcm_read_accept)begin
    pcm_raw_l<=pcm_dry_l;pcm_raw_r<=pcm_dry_r;pcm_raw_sl<=pcm_send_l;pcm_raw_sr<=pcm_send_r;
    pcm_raw_shift<=shift_q;
   end
   if(pcm_pipe_valid[0])begin
    pcm_adjusted_l<=pipe_adjusted_l;pcm_adjusted_r<=pipe_adjusted_r;
    pcm_adjusted_sl<=pipe_adjusted_sl;pcm_adjusted_sr<=pipe_adjusted_sr;
    pcm_adjusted_shift<=pcm_raw_shift;
   end
   if(pcm_pipe_valid[1])begin
    pcm_scaled_l<=pipe_scaled_l;pcm_scaled_r<=pipe_scaled_r;
    pcm_scaled_sl<=pipe_scaled_sl;pcm_scaled_sr<=pipe_scaled_sr;
    pcm_pending_saturated<=pipe_scaled_l>40'sd2147483647||pipe_scaled_l< -40'sd2147483648||pipe_scaled_r>40'sd2147483647||pipe_scaled_r< -40'sd2147483648;
   end
  end
 end
 always @(posedge clk)begin
  source_l_q<=left_sources[source_read_index];
  source_r_q<=right_sources[source_read_index];
  if(fm_valid && fm_ready && run)fm_frames[fm_frame_id[1:0]]<={fm_send_r,fm_send_l,fm_dry_r,fm_dry_l};
  if(run && state==PCM_ACCUM && need_pcm && (pcm_enabled || pcm_committed) && (!pcm_cancel_seen || pcm_committed))begin
   left_sources[pcm_pending_index]<=clip32(pcm_scaled_l);right_sources[pcm_pending_index]<=clip32(pcm_scaled_r);
  end
  if(run && state==FM_COPY && need_fm)begin
   left_sources[16+source_index]<=fdl;right_sources[16+source_index]<=fdr;
  end
 end
 always @(posedge clk or negedge resetn)begin
  if(!resetn)begin
   state<=IDLE;counter<=0;pcm_epoch<=0;pcm_seen<=0;warmup<=0;
   tick_valid<=0;fm_present<=0;target_id<=0;source_tag<=0;
   source_index<=0;shift_q<=0;stream_index<=0;need_pcm<=0;need_fm<=0;pcm_committed<=0;pcm_cancel_seen<=0;
   pcm_pending_index<=0;
   send_sum_l<=0;send_sum_r<=0;faults<=0;saturations<=0;joined_frames<=0;canceled_pcm_frames<=0;
   for(integer k=0;k<4;k=k+1)begin epoch_by_frame[k]<=0;enabled_by_frame[k]<=0;tick_tag[k]<=0;fm_tags[k]<=0;end
  end else begin
   if(pcm_clip_event || frame_clip_event)
    saturations<=saturations+((pcm_clip_event && frame_clip_event)?32'd2:32'd1);
   if(!run)begin
    state<=IDLE;counter<=0;pcm_epoch<=0;pcm_seen<=0;warmup<=0;tick_valid<=0;fm_present<=0;pcm_cancel_seen<=0;
   end else begin
   if(!pcm_enabled)pcm_seen<=0;
   if(fm_valid && fm_ready)begin fm_tags[fm_frame_id[1:0]]<=fm_frame_id;fm_present[fm_frame_id[1:0]]<=1;end
   if(frame_tick)begin
    counter<=counter+1'b1;
    if(warmup<2)warmup<=warmup+1'b1;
    if(pcm_enabled && !pcm_seen)begin pcm_epoch<=counter;pcm_seen<=1;end
    epoch_by_frame[counter[1:0]]<=(pcm_enabled&&!pcm_seen)?counter:pcm_epoch;
    enabled_by_frame[counter[1:0]]<={fm_enabled,pcm_enabled};tick_tag[counter[1:0]]<=counter;tick_valid[counter[1:0]]<=1;
    if(warmup==2 && !initializing)begin
     if(state!=IDLE)faults<=faults+1'b1;
     else begin target_id<=requested;state<=SETTLE;end
    end
   end
   case(state)
    SETTLE:state<=CHECK; // allow PCM's nonblocking frame publication to settle
    CHECK:begin
     if(enabled_by_frame[target_slot][0]&&!pcm_enabled)canceled_pcm_frames<=canceled_pcm_frames+1'b1;
     send_sum_l<=0;send_sum_r<=0;source_index<=0;stream_index<=0;shift_q<=pcm_shift;pcm_committed<=0;pcm_cancel_seen<=0;
     need_pcm<=enabled_by_frame[target_slot][0] && pcm_enabled;
     need_fm<=enabled_by_frame[target_slot][1];
     source_tag<=target_id-epoch_by_frame[target_slot];
     if(!tick_valid[target_slot] || tick_tag[target_slot]!=target_id ||
        (enabled_by_frame[target_slot][1] && (!fm_present[target_slot]||fm_tags[target_slot]!=target_id)) ||
        (enabled_by_frame[target_slot][0] && pcm_enabled &&
         (!pcm_frame_valid || pcm_frame_id!=target_id-epoch_by_frame[target_slot])))begin
      faults<=faults+1'b1;state<=IDLE;
     end else state<=(enabled_by_frame[target_slot][0]&&pcm_enabled)?PCM_ADDR:FM_COPY;
    end
    PCM_ADDR:if(!pcm_enabled)begin
     // PCM is committed only by the final source read handshake. If stop
     // arrives earlier, discard the complete PCM group; any partial RAM words
     // are hidden by need_pcm and overwritten on a later enabled frame.
     need_pcm<=0;send_sum_l<=0;send_sum_r<=0;source_index<=0;
     canceled_pcm_frames<=canceled_pcm_frames+1'b1;state<=FM_COPY;
    end else state<=PCM_WAIT;
    PCM_WAIT:if(!pcm_enabled)begin
     need_pcm<=0;send_sum_l<=0;send_sum_r<=0;source_index<=0;
     canceled_pcm_frames<=canceled_pcm_frames+1'b1;state<=FM_COPY;
    end else if(pcm_read_valid)begin
     pcm_pending_index<=source_index;
     if(source_index==15)pcm_committed<=1'b1;
     state<=PCM_BIAS;
    end
    PCM_BIAS:begin
     if(!pcm_enabled && !pcm_committed)pcm_cancel_seen<=1'b1;
     state<=PCM_SCALE;
    end
    PCM_SCALE:begin
     if(!pcm_enabled && !pcm_committed)pcm_cancel_seen<=1'b1;
     state<=PCM_ACCUM;
    end
    PCM_ACCUM:if(!pcm_committed && (!pcm_enabled || pcm_cancel_seen))begin
     need_pcm<=0;send_sum_l<=0;send_sum_r<=0;source_index<=0;
     pcm_cancel_seen<=0;canceled_pcm_frames<=canceled_pcm_frames+1'b1;state<=FM_COPY;
    end else begin
     send_sum_l<=send_sum_l+pcm_scaled_sl;send_sum_r<=send_sum_r+pcm_scaled_sr;
     if(pcm_pending_index==15)begin source_index<=0;state<=FM_COPY;end
     else begin source_index<=pcm_pending_index+1'b1;state<=PCM_ADDR;end
    end
    FM_COPY:begin
     if(need_fm)begin send_sum_l<=send_sum_l+fsl;send_sum_r<=send_sum_r+fsr;end
     if(source_index==3)begin source_index<=0;state<=BEGIN_FRAME;end
     else source_index<=source_index+1'b1;
    end
    BEGIN_FRAME:if(begin_ready)begin
     state<=STREAM;
    end
    STREAM:if(source_ready)begin
     if(stream_index==19)begin state<=IDLE;joined_frames<=joined_frames+1'b1;end
     else stream_index<=stream_index+1'b1;
    end
   endcase
   end
  end
 end
endmodule
