// Combines the numbered PCM128/FM64 sources before the shared mixer/reverb.
// Both synthesizers keep their existing schedules.
// PCM atoms and FM bank snapshots describe the same generation frame F;
// output work begins at tick F+2 and commits eight samples atomically.
module hybrid_audio_scene (
 input clk,input resetn,input frame_tick,input pcm_enabled,input fm_enabled,
 input pcm_frame_valid,input [31:0] pcm_frame_id,input [3:0] pcm_shift,
 output pcm_ready,output pcm_read_en,output [3:0] pcm_read_addr,input pcm_read_valid,
 input signed [39:0] pcm_dry_l,pcm_dry_r,pcm_send_l,pcm_send_r,
 input [3:0] fm_valid,input [143:0] fm_left,fm_right,input [143:0] stereo_width,
 input [35:0] fm_gain,fm_send,input [8:0] fm_master,
 input [1:0] preset_id,input bass_bypass,input [15:0] bass_alpha_q15,
 input [15:0] master_target_q15,input mute,input [15:0] front_k_q15,front_b_q15,
 output audio_valid,input audio_ready,output [255:0] audio_data,
 output initializing,output [31:0] faults,output [31:0] saturations,
 output [15:0] output_frame_id,output [31:0] canceled_pcm_frames
);
 wire run=pcm_enabled||fm_enabled;
 wire [31:0] tick_id,fm_id;
 wire snapshot_valid,snapshot_ready;
 wire [127:0] bank_dry_l,bank_dry_r,bank_send_l,bank_send_r;
 wire [31:0] fm_faults,join_faults,join_saturations,joined_frames;
 fm_scene_snapshot snapshots(.clk(clk),.resetn(resetn),.run(run),.enabled(fm_enabled),
  .frame_tick(frame_tick),.frame_id(tick_id),.fm_valid(fm_valid),.fm_left(fm_left),.fm_right(fm_right),
  .stereo_width(stereo_width[17:0]),.fm_gain(fm_gain),.fm_send(fm_send),.fm_master(fm_master),
  .out_valid(snapshot_valid),.out_ready(snapshot_ready),.out_frame_id(fm_id),
  .dry_l(bank_dry_l),.dry_r(bank_dry_r),.send_l(bank_send_l),.send_r(bank_send_r),.fault_count(fm_faults));
 wire begin_valid,begin_ready,source_valid,source_ready,source_last,read_done;
 wire [15:0] frame_id;
 wire [7:0] source_id;
 wire signed [23:0] send_l,send_r;
 wire signed [31:0] dry_l,dry_r;
 audio_source_join joiner(.clk(clk),.resetn(resetn),.run(run),.frame_tick(frame_tick),
  .pcm_enabled(pcm_enabled),.fm_enabled(fm_enabled),.initializing(initializing),.tick_frame_id(tick_id),
  .pcm_frame_valid(pcm_frame_valid),.pcm_frame_id(pcm_frame_id),.pcm_shift(pcm_shift),.pcm_ready(read_done),
  .pcm_read_en(pcm_read_en),.pcm_read_addr(pcm_read_addr),.pcm_read_valid(pcm_read_valid),
  .pcm_dry_l(pcm_dry_l),.pcm_dry_r(pcm_dry_r),.pcm_send_l(pcm_send_l),.pcm_send_r(pcm_send_r),
  .fm_valid(snapshot_valid),.fm_ready(snapshot_ready),.fm_frame_id(fm_id),
  .fm_dry_l(bank_dry_l),.fm_dry_r(bank_dry_r),.fm_send_l(bank_send_l),.fm_send_r(bank_send_r),
  .begin_valid(begin_valid),.begin_ready(begin_ready),.begin_frame_id(frame_id),.send_l(send_l),.send_r(send_r),
  .source_valid(source_valid),.source_ready(source_ready),.source_id(source_id),.dry_l(dry_l),.dry_r(dry_r),
  .source_last(source_last),.faults(join_faults),.saturations(join_saturations),.joined_frames(joined_frames),
  .canceled_pcm_frames(canceled_pcm_frames));
 assign pcm_ready=!run || initializing || !pcm_frame_valid || read_done;
 reg [15:0] frame_front_k,frame_front_b;
 always @(posedge clk)begin
  if(!resetn)begin frame_front_k<=32768;frame_front_b<=0;end
  else if(begin_valid&&begin_ready)begin frame_front_k<=front_k_q15;frame_front_b<=front_b_q15;end
 end
 wire [31:0] fdn_saturations,scene_saturations,output_saturations,early_saturations;
 wire protocol_error,coefficient_error,config_error;
 audio_scene_pipeline #(.EARLY_PATH(1)) scene(.clk(clk),.resetn(resetn),.clear_frame(!run),
  .begin_valid(begin_valid),.begin_ready(begin_ready),.begin_frame_id(frame_id),.send_l(send_l),.send_r(send_r),
  .send_q15(16'd32768),.preset_id(preset_id),.bass_bypass(bass_bypass),.bass_alpha_q15(bass_alpha_q15),
  .master_target_q15(master_target_q15),.mute(mute),.source_valid(source_valid),.source_ready(source_ready),
  .source_id(source_id),.dry_l(dry_l),.dry_r(dry_r),.front_k_q15(frame_front_k),.front_b_q15(frame_front_b),
  .source_last(source_last),.out_valid(audio_valid),.out_ready(audio_ready||!run),.out_frame_id(output_frame_id),
  .out_frame(audio_data),.initializing(initializing),.fdn_saturations(fdn_saturations),
  .scene_saturations(scene_saturations),.output_saturations(output_saturations),.early_saturations(early_saturations),
  .protocol_error(protocol_error),.coefficient_error(coefficient_error),.config_error(config_error));
 // Counters remain distinct internally; OR preserves sticky visibility through
 // the existing diagnostic register without a wide multi-counter carry chain.
 assign faults=fm_faults|join_faults|{29'b0,protocol_error,coefficient_error,config_error};
 assign saturations=join_saturations|fdn_saturations|scene_saturations|output_saturations|early_saturations;
endmodule
