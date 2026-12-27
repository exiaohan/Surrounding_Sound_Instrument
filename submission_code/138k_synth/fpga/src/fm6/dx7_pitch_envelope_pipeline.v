// Four-clock PEG update. API tick occurs at sub0; output/state commit at sub3.
// Keys accepted during the update are replayed in order before the next op0.
// Production ticks are60 clocks apart; APB key writes are at most every2 clocks.
module dx7_pitch_envelope_pipeline(
 input clk,resetn,tick,input [3:0] voice,
 input cfg_we,input [1:0] cfg_stage,input signed [31:0] cfg_target,input [31:0] cfg_inc,
 input key_we,input [3:0] key_voice,input key_down,
 output wire signed [31:0] level_value,
 output reg signed [31:0] updated_value,output reg update_valid,output wire busy
);
reg signed [31:0] target[0:3];reg [31:0] increment[0:3];
(* syn_ramstyle="distributed_ram" *)reg [47:0] state[0:15];
reg [15:0] valid;
wire [47:0] current=valid[voice]?state[voice]:48'd0;
assign level_value=current[31:0];
(* syn_preserve=1 *)reg [1:0] phase;
assign busy=phase!=0;
//37-bit queued key includes the L4 value at the actual key-arrival clock.
(* syn_ramstyle="distributed_ram" *)reg [36:0] key_queue[0:3];
reg [1:0] key_rd,key_wr;reg [2:0] key_count;
wire pop=phase==0&&key_count!=0;
wire push=key_we&&(phase!=0||key_count!=0);
wire apply_key=pop||(key_we&&phase==0&&key_count==0);
wire [36:0] key_data=pop?key_queue[key_rd]:{target[3],key_voice,key_down};
wire [3:0] applied_voice=key_data[4:1];wire applied_down=key_data[0];
wire [47:0] key_old=valid[applied_voice]?state[applied_voice]:48'd0;
(* syn_preserve=1 *)reg signed [31:0] level0,target0;
(* syn_preserve=1 *)reg [31:0] inc0;
(* syn_preserve=1 *)reg [5:0] frac0;
(* syn_preserve=1 *)reg [2:0] stage0;
(* syn_preserve=1 *)reg down0,advance0,commit0;
(* syn_preserve=1 *)reg [3:0] voice0;
(* syn_preserve=1 *)reg signed [31:0] level1,target1,step1;
(* syn_preserve=1 *)reg [5:0] frac1;
(* syn_preserve=1 *)reg [2:0] stage1;
(* syn_preserve=1 *)reg down1,advance1,rising1,commit1;
(* syn_preserve=1 *)reg [3:0] voice1;
(* syn_preserve=1 *)reg signed [32:0] moved2;
(* syn_preserve=1 *)reg signed [31:0] level2,target2;
(* syn_preserve=1 *)reg [5:0] frac2;
(* syn_preserve=1 *)reg [2:0] stage2;
(* syn_preserve=1 *)reg down2,advance2,rising2,commit2;
(* syn_preserve=1 *)reg [3:0] voice2;
wire [32:0] frac_sum={1'b0,inc0}+frac0;
wire reached=rising2?moved2>=$signed(target2):moved2<=$signed(target2);
wire signed [31:0] result_level=advance2?(reached?target2:moved2[31:0]):level2;
wire [2:0] result_stage=advance2&&reached?stage2+1'b1:stage2;
// One state-memory write per clock. A key at tick suppresses the tick write,
// like the former single-port implementation. Later keys follow its commit.
always @(posedge clk)begin
 if(apply_key)begin
  if(applied_down)state[applied_voice]<={6'd0,6'd0,1'b1,3'd0,key_data[36:5]};
  else if(!valid[applied_voice])state[applied_voice]<={6'd0,6'd0,1'b0,3'd4,32'd0};
  else if(key_old[35])state[applied_voice]<={6'd0,key_old[41:36],1'b0,3'd3,key_old[31:0]};
  else state[applied_voice]<=key_old;
 end else if(phase==3&&commit2)
  state[voice2]<={6'd0,frac2,down2,result_stage,result_level};
 if(push)key_queue[key_wr]<={target[3],key_voice,key_down};
end
always @(posedge clk)begin
 update_valid<=0;
 if(!resetn)begin valid<=0;phase<=0;key_rd<=0;key_wr<=0;key_count<=0;updated_value<=0;end
 else begin
  if(cfg_we)begin target[cfg_stage]<=cfg_target;increment[cfg_stage]<=cfg_inc;end
  if(apply_key)valid[applied_voice]<=1;
  if(push)key_wr<=key_wr+1'b1;
  if(pop)key_rd<=key_rd+1'b1;
  case({push,pop})2'b10:key_count<=key_count+1'b1;2'b01:key_count<=key_count-1'b1;default:;endcase
  case(phase)
   0:if(tick)begin
    level0<=current[31:0];target0<=target[current[33:32]];inc0<=increment[current[33:32]];
    frac0<=current[41:36];stage0<=current[34:32];down0<=current[35];voice0<=voice;
    advance0<=valid[voice]&&(current[34:32]<3||(current[34:32]==3&&!current[35]));
    commit0<=valid[voice]&&!apply_key;phase<=1;
   end
   1:begin
    level1<=level0;target1<=target0;step1<=$signed({5'd0,frac_sum[32:6]});
    frac1<=advance0?frac_sum[5:0]:frac0;stage1<=stage0;down1<=down0;voice1<=voice0;
    advance1<=advance0;rising1<=target0>level0;commit1<=commit0;phase<=2;
   end
   2:begin
    moved2<=rising1?$signed(level1)+$signed(step1):$signed(level1)-$signed(step1);
    level2<=level1;target2<=target1;frac2<=frac1;stage2<=stage1;down2<=down1;voice2<=voice1;
    advance2<=advance1;rising2<=rising1;commit2<=commit1;phase<=3;
   end
   3:begin updated_value<=result_level;update_valid<=1;phase<=0;end
  endcase
 end
end
endmodule
