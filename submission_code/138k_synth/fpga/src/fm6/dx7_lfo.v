// DX7/MSFA six-waveform global LFO, delay ramp, PMD/PMS and AMD/AMS.
// See NOTICE.fm. One instance per MIDI timbre, shared by its32 voices.
// update occurs once per64 audio frames; result is ready in <=24 clocks.
module dx7_lfo #(parameter FILE="fpga/src/fm6/modulation_packed.mem")(
 input clk,input resetn,input update,input key_on,
 input cfg_we,input [7:0] cfg_addr,input [31:0] cfg_data,
 output reg signed [31:0] ratio_pitch,fixed_pitch,
 output reg [24:0] amp1,amp2,amp3,output busy
);
(* syn_romstyle="block_rom" *) reg [43:0] rom[0:511];
initial $readmemh(FILE,rom);
reg [31:0] delta,delayinc1,delayinc2,phase,delaystate;
reg [7:0] pmd,amd,random_state;
reg [2:0] pms,wave;reg sync_enable;
reg [6:0] ctrl_pitch,ctrl_amp,ctrl_eg;
reg signed [31:0] bend;
reg [5:0] state;
reg [31:0] phase_q,sine_base;
reg [43:0] lookup_q;
reg sine_endpoint,amp_endpoint;
reg [24:0] lfo,delay_gain;
reg [13:0] sine_fraction;
reg sine_negative;
reg [45:0] sine_product;
reg [31:0] depth_delay,amp_delay;
reg signed [31:0] sens_lfo;
reg signed [63:0] pitch_product,ctrl_product;
reg [56:0] amp_product;
reg [31:0] amp_controller,amod;
reg [1:0] sensitivity;
reg [48:0] sensitivity_product;
reg [15:0] amp_fraction;
reg [47:0] amp_interp_product;
reg [31:0] amp_base;
wire [31:0] phase_next=phase+delta;
wire [32:0] delay_next={1'b0,delaystate}+{1'b0,delaystate[31]?delayinc2:delayinc1};
wire [30:0] quarter=phase_q[30]?31'h40000000-{1'b0,phase_q[29:0]}:{1'b0,phase_q[29:0]};
wire [8:0] sine_index=quarter[30:22];
wire [31:0] sine_interpolated=sine_base+(sine_product>>14);
wire [24:0] inverse_lfo=25'd16777216-lfo;
wire signed [31:0] patch_pitch=pitch_product>>>39;
wire signed [31:0] controller_pitch=ctrl_product>>>14;
wire [31:0] patch_abs=patch_pitch[31]?-patch_pitch:patch_pitch;
wire [31:0] controller_abs=controller_pitch[31]?-controller_pitch:controller_pitch;
// Absolute values are registered in state 11 so the DSP output does not
// drive negate, compare, select and the final add in one cycle.
reg [31:0] patch_abs_q,controller_abs_q;
wire signed [31:0] max_pitch=patch_abs_q>controller_abs_q?patch_abs_q:controller_abs_q;
wire [31:0] patch_amp=amp_product>>24;
wire [31:0] max_amp=patch_amp>amp_controller?patch_amp:amp_controller;
wire [31:0] eg_floor=32'd16777216-(({25'd0,ctrl_eg}+32'd1)<<17);
wire [31:0] bounded_amp=(max_amp>eg_floor?max_amp:eg_floor)>16777216?32'd16777216:(max_amp>eg_floor?max_amp:eg_floor);
wire [24:0] sens_const=sensitivity==0?25'd4342338:sensitivity==1?25'd7171437:25'd16777216;
wire [24:0] sens_amp=sensitivity_product>>24;
wire [8:0] amp_index=sens_amp[24:16];
wire [31:0] amp_interpolated=amp_base+(amp_interp_product>>16);
// Both interpolation sections share one synchronous block-ROM read port.
// Endpoints256 are exact1<<24 constants, so only256 intervals are stored.
wire [8:0] lookup_addr=state==1?{1'b0,sine_index[7:0]}:{1'b1,amp_index[7:0]};
always @(posedge clk)lookup_q<=rom[lookup_addr];
assign busy=state!=0;
function [7:0] pms_value;input [2:0] s;begin case(s)
0:pms_value=0;1:pms_value=10;2:pms_value=20;3:pms_value=33;
4:pms_value=55;5:pms_value=92;6:pms_value=153;default:pms_value=255;endcase end endfunction
always @(posedge clk)begin
 if(!resetn)begin
  delta<=0;delayinc1<=32'hffffffff;delayinc2<=32'hffffffff;
  phase<=0;delaystate<=0;random_state<=0;
  pmd<=0;amd<=0;pms<=0;wave<=0;sync_enable<=0;
  ctrl_pitch<=0;ctrl_amp<=0;ctrl_eg<=127;bend<=0;
  state<=0;ratio_pitch<=0;fixed_pitch<=0;amp1<=0;amp2<=0;amp3<=0;
 end else begin
  if(cfg_we)case(cfg_addr)
   8'h9c:delta<=cfg_data;
   8'ha0:delayinc1<=cfg_data;
   8'ha4:delayinc2<=cfg_data;
   8'ha8:begin pmd<=cfg_data[7:0];amd<=cfg_data[15:8];pms<=cfg_data[18:16];wave<=cfg_data[21:19];sync_enable<=cfg_data[22];end
   8'hac:begin ctrl_pitch<=cfg_data[6:0];ctrl_amp<=cfg_data[14:8];ctrl_eg<=cfg_data[22:16];end
   8'hb0:bend<=cfg_data;
  endcase
  // Like MSFA, key-down always retriggers delay; phase only when sync is on.
  if(key_on)begin delaystate<=0;if(sync_enable)phase<=32'h7fffffff;end
  case(state)
   0:if(update)begin
    phase_q<=key_on&&sync_enable?32'h7fffffff+delta:phase_next;
    phase<=key_on&&sync_enable?32'h7fffffff+delta:phase_next;
    if(key_on)begin delaystate<=delayinc1;delay_gain<=delayinc1[31]?{1'b0,delayinc1[30:7]}:25'd0;end
    else if(delay_next[32])begin delay_gain<=25'd16777216;delaystate<=32'hffffffff;end
    else begin delaystate<=delay_next[31:0];delay_gain<=delay_next[31]?{1'b0,delay_next[30:7]}:25'd0;end
    state<=1;
   end
   1:begin
    sine_endpoint<=sine_index==256;
    sine_fraction<=quarter[21:8];sine_negative<=phase_q[31];
    state<=2;
   end
   2:begin sine_product<=(sine_endpoint?19'd0:lookup_q[43:25])*sine_fraction;sine_base<=sine_endpoint?32'd16777216:{7'd0,lookup_q[24:0]};state<=3;end
   3:begin
    case(wave)
     0:lfo<=(phase_q>>7)^{25{phase_q[31]}}; // low24 bits selected below
     1:lfo<=((~phase_q)^32'h80000000)>>8;
     2:lfo<=(phase_q^32'h80000000)>>8;
     3:lfo<=phase_q[31]?25'd0:25'd16777216;
     4:lfo<=sine_negative?25'd8388608-(sine_interpolated>>1):25'd8388608+(sine_interpolated>>1);
     5:begin
      if(phase_q<delta)begin random_state<=random_state*8'd179+8'd17;lfo<=({1'b0,((random_state*8'd179+8'd17)^8'h80)}+9'd1)<<16;end
      else lfo<=({1'b0,(random_state^8'h80)}+9'd1)<<16;
     end
     default:lfo<=25'd8388608;
    endcase
    if(wave==0)lfo<=((phase_q>>7)^{32{phase_q[31]}})&32'h00ffffff;
    state<=4;
   end
   4:begin
    depth_delay<=pmd*delay_gain; amp_delay<=amd*delay_gain;
    sens_lfo<=$signed({1'b0,pms_value(pms)})*($signed({1'b0,lfo})-32'sd8388608);
    state<=5;
   end
   5:begin
    pitch_product<=$signed({1'b0,depth_delay})*$signed(sens_lfo);
    ctrl_product<=$signed({1'b0,ctrl_pitch})*$signed(sens_lfo);
    amp_product<=amp_delay[31:8]*inverse_lfo;
    amp_controller<=(ctrl_amp*inverse_lfo)>>7;
    state<=11;
   end
   11:begin patch_abs_q<=patch_abs;controller_abs_q<=controller_abs;state<=6;end
   6:begin
    ratio_pitch<=bend+(sens_lfo[31]?-max_pitch:max_pitch);fixed_pitch<=bend;
    amod<=bounded_amp;sensitivity<=0;state<=7;
   end
   7:begin sensitivity_product<=amod*sens_const;state<=8;end
   8:begin
    amp_endpoint<=amp_index==256;
    amp_fraction<=sens_amp[15:0];state<=9;
   end
   9:begin amp_base<=amp_endpoint?32'd16777216:{7'd0,lookup_q[24:0]};amp_interp_product<=(amp_endpoint?19'd0:lookup_q[43:25])*amp_fraction;state<=10;end
   10:begin
    // A zero send is exact identity. Nonzero AMD follows MSFA's gain-loss
    // curve, with linear table interpolation and clamp before log conversion.
    case(sensitivity)
     0:amp1<=amod==0?25'd0:amp_interpolated[24:0];
     1:amp2<=amod==0?25'd0:amp_interpolated[24:0];
     2:amp3<=amod==0?25'd0:amp_interpolated[24:0];
    endcase
    if(sensitivity==2)state<=0;else begin sensitivity<=sensitivity+1'b1;state<=7;end
   end
  endcase
 end
end
endmodule
