// Apache-2.0 MSFA PitchEnv semantics; ramps refined from64-sample blocks to
// individual frames with a six-bit remainder.16 independent key/release states.
module dx7_pitch_envelope(
 input clk,input resetn,input tick,input [3:0] voice,
 input cfg_we,input [1:0] cfg_stage,input signed [31:0] cfg_target,input [31:0] cfg_inc,
 input key_we,input [3:0] key_voice,input key_down,
 output wire signed [31:0] value
);
reg signed [31:0] target[0:3];reg [31:0] increment[0:3];
(* syn_ramstyle="distributed_ram" *) reg [47:0] state[0:15];
reg [15:0] valid;
wire [47:0] read_state=valid[voice]?state[voice]:48'd0;
wire signed [31:0] level=read_state[31:0];
wire [2:0] stage=read_state[34:32];wire down=read_state[35];
wire [5:0] frac=read_state[41:36];
wire advancing=valid[voice] && (stage<3 || (stage==3&&!down));
wire [32:0] fractional_inc={1'b0,increment[stage[1:0]]}+frac;
wire signed [31:0] step=$signed({5'd0,fractional_inc[32:6]});
wire signed [31:0] desired=target[stage[1:0]];
wire rising=desired>level;
wire signed [32:0] moved=rising ? $signed(level)+$signed(step) : $signed(level)-$signed(step);
wire reached=rising ? moved >= $signed(desired) : moved <= $signed(desired);
wire signed [31:0] next_level=advancing ? (reached?desired:moved[31:0]):level;
wire [2:0] next_stage=advancing&&reached?stage+1'b1:stage;
assign value=tick?next_level:level;
wire [47:0] key_old=valid[key_voice]?state[key_voice]:48'd0;
// One memory write port: a coincident key transaction wins. The skipped
// frame is at most one audio frame; never allow two writers to infer FF RAM.
always @(posedge clk)begin
 if(key_we)begin
  if(key_down)state[key_voice]<={6'd0,6'd0,1'b1,3'd0,target[3]};
  else if(!valid[key_voice])state[key_voice]<={6'd0,6'd0,1'b0,3'd4,32'd0};
  else if(key_old[35])state[key_voice]<={6'd0,key_old[41:36],1'b0,3'd3,key_old[31:0]};
  else state[key_voice]<=key_old;
 end else if(tick && valid[voice])
  state[voice]<={6'd0,advancing?fractional_inc[5:0]:frac,down,next_stage,next_level};
end
always @(posedge clk)begin
 if(!resetn)begin
  valid<=0; // Patch configuration persists across CC120 bank-state reset.
 end else begin
  if(cfg_we)begin target[cfg_stage]<=cfg_target;increment[cfg_stage]<=cfg_inc;end
  if(key_we)valid[key_voice]<=1;
 end
end
endmodule
