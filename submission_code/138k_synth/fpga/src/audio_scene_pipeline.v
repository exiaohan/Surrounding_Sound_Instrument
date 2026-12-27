// Standalone integration candidate. Not part of the production GPRJ.
// One begin transaction snapshots send/master/bass controls; source transactions
// then describe that frame's already gain/pan/width-processed S24 dry programme.
// The final source waits for the shared FDN result of the SAME frame. This
// wrapper does not adapt the existing PCM two-frame/FM source interfaces or
// make live preset switching safe. EARLY_PATH enables the independently tested
// reflection/predelay/diffusion candidate. Select preset while
// stopped and wait for initializing=0 before starting the frame schedule.
// clear_frame cancels the dry/output transaction, not accepted wet excitation.
// In-flight wet updates drain through the tank and retain a natural tail.
module audio_scene_pipeline #(parameter EARLY_PATH=0) (
 input clk, input resetn, input clear_frame,
 input begin_valid, output begin_ready, input [15:0] begin_frame_id,
 input signed [23:0] send_l, send_r, input [15:0] send_q15,
 input [1:0] preset_id,
 input bass_bypass, input [15:0] bass_alpha_q15,
 input [15:0] master_target_q15, input mute,
 input source_valid, output source_ready, input [7:0] source_id,
 input signed [31:0] dry_l, dry_r,
 input [15:0] front_k_q15, front_b_q15, input source_last,
 output out_valid, input out_ready, output [15:0] out_frame_id,
 output [255:0] out_frame, output initializing,
 output [31:0] fdn_saturations, scene_saturations, output_saturations,early_saturations,
 output protocol_error, coefficient_error, config_error
);
reg active, wet_ready, source_closed, frame_bypass, frame_mute, identity_error;
reg [15:0] frame_id, frame_alpha, frame_master;
wire fdn_ready, fdn_valid;
wire [15:0] wet_frame_id;
wire signed [23:0] wet_fl, wet_c, wet_fr, wet_sl, wet_sr, wet_hp_l, wet_hp_r;
wire [31:0] tank_frames;
wire [7:0] tank_cycles;
wire tank_preset_error, tank_send_error;
wire early_ready,early_valid,early_busy,tank_busy;
wire [15:0] early_frame_id;
wire signed [23:0] late_l,late_r;
wire signed [31:0] early_fl,early_c,early_fr,early_sl,early_sr,early_hp_l,early_hp_r;
wire [15:0] bounded_send=send_q15>32768?16'd32768:send_q15;
wire signed [40:0] send_product_l=$signed(send_l)*$signed({1'b0,bounded_send});
wire signed [40:0] send_product_r=$signed(send_r)*$signed({1'b0,bounded_send});
wire signed [23:0] early_input_l=(send_product_l+(send_product_l<0?41'sd16383:41'sd16384))>>>15;
wire signed [23:0] early_input_r=(send_product_r+(send_product_r<0?41'sd16383:41'sd16384))>>>15;
generate if(EARLY_PATH)begin: with_early
 audio_early_reflections reflections(.clk(clk),.resetn(resetn),.run_enable(!tank_busy),
  .preset_id(preset_id),.in_valid(begin_valid&&!active&&!out_valid&&fdn_ready&&!clear_frame),.in_ready(early_ready),
  .in_frame_id(begin_frame_id),.in_send_l(early_input_l),.in_send_r(early_input_r),
  .out_valid(early_valid),.out_ready(fdn_ready),.out_frame_id(early_frame_id),
  .late_l(late_l),.late_r(late_r),.early_fl(early_fl),.early_c(early_c),.early_fr(early_fr),
  .early_sl(early_sl),.early_sr(early_sr),.early_hp_l(early_hp_l),.early_hp_r(early_hp_r),
  .preset_busy(early_busy),.saturation_count(early_saturations));
end else begin: without_early
 assign early_ready=1'b1;assign early_valid=1'b0;assign early_busy=1'b0;
 assign early_frame_id=0;assign late_l=0;assign late_r=0;
 assign early_fl=0;assign early_c=0;assign early_fr=0;assign early_sl=0;assign early_sr=0;
 assign early_hp_l=0;assign early_hp_r=0;assign early_saturations=0;
end endgenerate
assign initializing=tank_busy||early_busy;
assign begin_ready = !active && fdn_ready && early_ready && !out_valid && !initializing && !clear_frame;
fdn_reverb tank (
 .clk(clk), .resetn(resetn), .in_valid(EARLY_PATH?early_valid:(begin_valid && !active && !out_valid && !clear_frame)),
 .in_ready(fdn_ready), .in_frame_id(EARLY_PATH?early_frame_id:begin_frame_id),
 .in_l(EARLY_PATH?late_l:send_l), .in_r(EARLY_PATH?late_r:send_r),
 .send_q15(EARLY_PATH?16'd32768:send_q15), .preset_id(preset_id), .out_valid(fdn_valid),
 .out_ready(!active || !wet_ready), .out_frame_id(wet_frame_id),
 .wet_fl(wet_fl), .wet_c(wet_c), .wet_fr(wet_fr), .wet_sl(wet_sl),
 .wet_sr(wet_sr), .wet_hp_l(wet_hp_l), .wet_hp_r(wet_hp_r),
 .preset_busy(tank_busy), .saturation_count(fdn_saturations),
 .frame_count(tank_frames), .last_frame_cycles(tank_cycles),
 .preset_error(tank_preset_error), .send_error(tank_send_error)
);
wire render_ready, render_valid, bass_ready, render_protocol;
wire [15:0] render_frame_id;
wire signed [31:0] fl, c, fr, sl, sr, hp_l, hp_r;
wire signed [31:0] combined_fl=$signed(wet_fl)+early_fl;
wire signed [31:0] combined_c=$signed(wet_c)+early_c;
wire signed [31:0] combined_fr=$signed(wet_fr)+early_fr;
wire signed [31:0] combined_sl=$signed(wet_sl)+early_sl;
wire signed [31:0] combined_sr=$signed(wet_sr)+early_sr;
wire signed [31:0] combined_hp_l=$signed(wet_hp_l)+early_hp_l;
wire signed [31:0] combined_hp_r=$signed(wet_hp_r)+early_hp_r;
assign source_ready = active && !clear_frame && !source_closed && render_ready && (!source_last || wet_ready);
audio_scene_renderer #(.SOURCE_BITS(32),.WET_BITS(32)) renderer (
 .clk(clk), .resetn(resetn&&!clear_frame), .in_valid(source_valid && active && !clear_frame && !source_closed && (!source_last || wet_ready)),
 .in_ready(render_ready), .in_frame_id(frame_id), .in_source_id(source_id),
 .dry_l(dry_l), .dry_r(dry_r), .k_q15(front_k_q15), .b_q15(front_b_q15),
 .frame_end(source_last), .wet_fl(combined_fl), .wet_c(combined_c), .wet_fr(combined_fr),
 .wet_sl(combined_sl), .wet_sr(combined_sr), .wet_hp_l(combined_hp_l), .wet_hp_r(combined_hp_r),
 .out_valid(render_valid), .out_ready(bass_ready), .out_frame_id(render_frame_id),
 .out_fl(fl), .out_c(c), .out_fr(fr), .out_sl(sl), .out_sr(sr),
 .out_hp_l(hp_l), .out_hp_r(hp_r), .saturation_count(scene_saturations),
 .protocol_error(render_protocol), .coefficient_error(coefficient_error)
);
wire [31:0] output_frames;
wire bass_config_error;
bass_management bass (
 .clk(clk), .resetn(resetn&&!clear_frame), .in_valid(render_valid), .in_ready(bass_ready),
 .in_frame_id(render_frame_id), .in_fl(fl), .in_c(c), .in_fr(fr), .in_sl(sl),
 .in_sr(sr), .in_hp_l(hp_l), .in_hp_r(hp_r), .bass_bypass(frame_bypass),
 .alpha_q15(frame_alpha), .master_target_q15(frame_master), .mute(frame_mute),
 .out_valid(out_valid), .out_ready(out_ready), .out_frame_id(out_frame_id),
 .out_fl(), .out_fr(), .out_c(), .out_lfe(), .out_sl(), .out_sr(),
 .out_hp_l(), .out_hp_r(),
 .out_frame(out_frame), .saturation_count(output_saturations),
 .frame_count(output_frames), .config_error(bass_config_error)
);
assign protocol_error = identity_error || render_protocol;
reg early_send_error;
assign config_error = bass_config_error || tank_preset_error || tank_send_error || early_send_error;
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  active<=0; wet_ready<=0; source_closed<=0; frame_id<=0; frame_alpha<=0; frame_master<=0;
  frame_bypass<=1; frame_mute<=0; identity_error<=0;early_send_error<=0;
 end else if(clear_frame)begin
  active<=0;wet_ready<=0;source_closed<=0;
 end else begin
  if(begin_valid && begin_ready) begin
   if(EARLY_PATH && send_q15>32768)early_send_error<=1;
   active<=1; wet_ready<=0; source_closed<=0; frame_id<=begin_frame_id;
   frame_alpha<=bass_alpha_q15; frame_master<=master_target_q15;
   frame_bypass<=bass_bypass; frame_mute<=mute;
  end
  if(fdn_valid && active && !wet_ready) begin
   wet_ready<=1;
   if(wet_frame_id!=frame_id) identity_error<=1;
  end
  if(source_valid && source_ready && source_last) source_closed<=1;
  if(out_valid && out_ready) begin active<=0; wet_ready<=0; end
 end
end
endmodule
