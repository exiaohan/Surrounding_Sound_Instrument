// FMG2/FMD2: four16-voice DX7 banks, APB control from Cortex-M1, common frame tick.
// No CPU, firmware RAM, UART, bank mixer or DAC lives inside this peripheral.
module apb_fm6_core #(
 parameter FREQ_FILE="fpga/src/fm6/frequency_packed.mem",
 parameter MOD_FILE="fpga/src/fm6/modulation_packed.mem",
 parameter SIN_LOG_FILE="fpga/src/fm6/sin_log.mem",
 parameter SIN_EXP_FILE="fpga/src/fm6/sin_exp.mem",
 parameter STATIC_FILE="src/fm6/egs_static_packed.mem"
)(
 input pclk,input presetn,input psel,input penable,input pwrite,
 input [7:0] paddr,input [3:0] pstrb,input [31:0] pwdata,
 output reg [31:0] prdata,output pready,output pslverr,
 input frame_tick,output enabled,output [3:0] bank_valid,
 output [143:0] bank_left,bank_right,
 output [35:0] bank_gain,send_gain,output [8:0] master_gain,
 output reverb_enable,output [3:0] reverb_size,input [31:0] mixer_faults
);
reg run;reg [9:0] remaining;reg [31:0] deadlines;
reg [3:0] kill_pending,kill_pulse,warm;
reg [31:0] op_freq;reg op_fixed;reg [1:0] op_ams;reg [27:0] rates,levels;reg [12:0] ol;reg [5:0] rs;
reg op_we,vc_we,cfg_we,key_we,pan_we,voice_init;
reg [1:0] op_bank,vc_bank,cfg_bank,key_bank,pan_bank;
reg [3:0] op_voice,vc_voice,key_voice,pan_voice;
reg [2:0] op_op;reg [6:0] cfg_slot;
reg [4:0] algo,feedback;reg key_down;reg [3:0] pan;
reg [8:0] gain[0:3],send[0:3],master;
reg rev_on;reg [3:0] rev_size;
reg [1:0] mod_bank,peg_stage;reg signed [31:0] peg_target;
reg [3:0] osc_sync;reg [5:0] mod_counter;
wire signed [63:0] ratio_pitch,fixed_pitch;
wire [49:0] amp1,amp2,amp3;wire [1:0] mod_busy;
wire access=psel && penable;
wire bad_write=pwrite && pstrb!=4'hf;
wire valid_addr=paddr<=8'h1c && paddr[1:0]==0 || paddr==8'h2c || paddr==8'h30 ||
 paddr==8'h34 || paddr==8'h38 || paddr>=8'h40 && paddr<=8'h5c && paddr[1:0]==0 ||
 (paddr>=8'h94 && paddr<=8'hbc && paddr[1:0]==0) || paddr==8'h7c || paddr==8'h80 || paddr==8'h84 || paddr==8'h88 || paddr==8'h8c || paddr==8'h90;
assign pready=kill_pending==0 && kill_pulse==0;
assign pslverr=access && (!valid_addr || bad_write || (pwrite && (paddr==8'h7c || paddr==8'h80 || paddr==8'h30 || paddr==8'h8c || paddr==8'h94)) ||
 (pwrite && (paddr==8'h04 || paddr==8'h18) && pwdata[2:0]>=6));
wire wr=access && pready && pwrite && !pslverr;
wire ops_ce=run && remaining>1 && remaining<=961;
wire egs_ce=run && remaining!=0 && remaining<=961;
assign enabled=run;assign master_gain=master;assign reverb_enable=rev_on;assign reverb_size=rev_size;
genvar l;
generate for(l=0;l<2;l=l+1)begin: lfo
 dx7_lfo #(.FILE(MOD_FILE)) modulator(.clk(pclk),.resetn(presetn),
  .update(frame_tick&&run&&mod_counter==0),.key_on(key_we&&key_down&&key_bank[1]==l),
  .cfg_we(wr&&mod_bank[1]==l&&paddr>=8'h9c&&paddr<=8'hb0),.cfg_addr(paddr),.cfg_data(pwdata),
  .ratio_pitch(ratio_pitch[l*32+:32]),.fixed_pitch(fixed_pitch[l*32+:32]),
  .amp1(amp1[l*25+:25]),.amp2(amp2[l*25+:25]),.amp3(amp3[l*25+:25]),.busy(mod_busy[l]));
end endgenerate
always @(posedge pclk)begin
 if(!presetn || !run)mod_counter<=0;
 else if(frame_tick)mod_counter<=mod_counter+1'b1;
end

genvar g;
generate for(g=0;g<4;g=g+1) begin: bank
 wire frame_start,env_we;wire [6:0] env_slot;wire [13:0] env_data;
 wire [35:0] raw_l,raw_r;wire bank_resetn=presetn && !kill_pulse[g];
 assign bank_left[36*g+:36]=warm[g] ? raw_l : 36'b0;
 assign bank_right[36*g+:36]=warm[g] ? raw_r : 36'b0;
 assign bank_gain[9*g+:9]=gain[g];assign send_gain[9*g+:9]=send[g];
 ops_engine #(.MODULATION(1),.FREQ_FILE(FREQ_FILE),.FRAME_GATED(1),.SUM_WIDTH(36),.PAN_HARD_RIGHT(1),
  .SIN_LOG_FILE(SIN_LOG_FILE),.SIN_EXP_FILE(SIN_EXP_FILE)) ops(
  .clk(pclk),.rst_n(bank_resetn),.ce(ops_ce),
  .op_logfreq($signed(op_freq)),.op_fixed(op_fixed),.op_ams(op_ams),
  .mod_ratio_pitch(ratio_pitch[(g/2)*32+:32]),.mod_fixed_pitch(fixed_pitch[(g/2)*32+:32]),
  .mod_amp1(amp1[(g/2)*25+:25]),.mod_amp2(amp2[(g/2)*25+:25]),.mod_amp3(amp3[(g/2)*25+:25]),
  .peg_cfg_we(wr&&paddr==8'hbc&&mod_bank==g),.peg_cfg_stage(peg_stage),.peg_cfg_target(peg_target),.peg_cfg_inc(pwdata),
  .mod_key_we(key_we&&key_bank==g),.mod_key_down(key_down),
  .op_we(op_we && op_bank==g),.op_voice(op_voice),.op_op(op_op),.op_freq(op_freq[23:0]),.op_env(14'd16383),.op_env_we(1'b0),
  .vc_we(vc_we && vc_bank==g),.vc_voice(vc_voice),.vc_algo(algo),.vc_fb_shift(feedback),
  .pan_we(pan_we && pan_bank==g),.pan_voice(pan_voice),.pan(pan),
  .voice_init(voice_init && key_bank==g),.init_voice(key_voice),
  .egs_we(env_we),.egs_slot(env_slot),.egs_env(env_data),.frame_start(frame_start),
  .sample_out_l(raw_l),.sample_out_r(raw_r),.sample_valid(bank_valid[g]));
 egs_engine #(.FRAME_GATED(1),.STATIC_FILE(STATIC_FILE)) egs(
  .clk(pclk),.rst_n(bank_resetn),.ce(egs_ce),.frame_start(frame_start),
  .cfg_we(cfg_we && cfg_bank==g),.cfg_slot(cfg_slot),.cfg_rates(rates),.cfg_levels(levels),.cfg_ol(ol),.cfg_rs(rs),
  .key_we(key_we && key_bank==g),.key_voice(key_voice),.key_down(key_down),
  .rd_slot(7'd0),.rd_level(),.rd_ix(),.rd_env14(),.slot_env14(),
  .env_we(env_we),.env_wslot(env_slot),.env_wdata(env_data),.dbg_slot_cnt(),.dbg_frame_cnt());
end endgenerate
integer i;
always @(posedge pclk) begin
 if(!presetn) begin
  run<=0;remaining<=0;deadlines<=0;kill_pending<=0;kill_pulse<=0;warm<=0;op_freq<=0;rates<=0;levels<=0;ol<=0;rs<=0;
  op_we<=0;vc_we<=0;cfg_we<=0;key_we<=0;pan_we<=0;voice_init<=0;
  op_bank<=0;vc_bank<=0;cfg_bank<=0;key_bank<=0;pan_bank<=0;
  op_voice<=0;op_op<=0;vc_voice<=0;key_voice<=0;pan_voice<=0;cfg_slot<=0;
  algo<=0;feedback<=16;key_down<=0;pan<=8;master<=128;rev_on<=0;rev_size<=8;mod_bank<=0;peg_stage<=0;peg_target<=0;osc_sync<=0;op_fixed<=0;op_ams<=0;
  for(i=0;i<4;i=i+1) begin gain[i]<=256;send[i]<=0;end
 end else begin
  op_we<=0;vc_we<=0;cfg_we<=0;key_we<=0;pan_we<=0;voice_init<=0;
  kill_pulse<=0;
  warm<=run ? ((warm|bank_valid)&~kill_pulse) : 4'b0;
  if(remaining==0 && !frame_tick && kill_pending!=0) begin kill_pulse<=kill_pending;kill_pending<=0;end
  if(!run) remaining<=0;
  else if(frame_tick) begin
   if(remaining!=0) deadlines<=deadlines+1;
   remaining<=993; //32 clocks for shared LFO, then OPS960 + EGS trailing cycle.
  end else if(remaining!=0) remaining<=remaining-1;
  if(wr) case(paddr)
   8'h00: op_freq<=pwdata;
   8'h04: begin op_bank<=pwdata[17:16];op_voice<=pwdata[6:3];op_op<=pwdata[2:0];op_fixed<=pwdata[18];op_ams<=pwdata[20:19];op_we<=1;end
   8'h08: begin vc_bank<=pwdata[17:16];vc_voice<=pwdata[3:0];algo<=pwdata[8:4];feedback<=pwdata[13:9];vc_we<=1;end
   8'h0c: rates<=pwdata[27:0];
   8'h10: levels<=pwdata[27:0];
   8'h14: begin ol<=pwdata[12:0];rs<=pwdata[18:13];end
   8'h18: begin cfg_bank<=pwdata[17:16];cfg_slot<={pwdata[6:3],2'b0}+{pwdata[6:3],1'b0}+pwdata[2:0];cfg_we<=1;end
   8'h1c: begin key_bank<=pwdata[17:16];key_voice<=pwdata[7:4];key_down<=pwdata[0];key_we<=1;voice_init<=pwdata[8]&&(pwdata[9]||osc_sync[pwdata[17:16]]);end
   8'h2c: begin pan_bank<=pwdata[17:16];pan_voice<=pwdata[7:4];pan<=pwdata[3:0];pan_we<=1;end
   8'h34: begin rev_on<=pwdata[0];rev_size<=pwdata[4:1];end
   8'h38: master<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h40: gain[0]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h44: gain[1]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h50: gain[2]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h54: gain[3]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h48: send[0]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h4c: send[1]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h58: send[2]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h5c: send[3]<=pwdata>256 ? 9'd256 : pwdata[8:0];
   8'h84: begin run<=pwdata[0];if(run && !pwdata[0]) kill_pending<=15;end
   8'h88: if(!run) deadlines<=0;
   8'h90: kill_pending<=pwdata[3:0];
   8'h98:mod_bank<=pwdata[1:0];
   8'ha8:osc_sync[mod_bank]<=pwdata[23];
   8'hb4:peg_stage<=pwdata[1:0];
   8'hb8:peg_target<=pwdata;

  endcase
 end
end
always @* begin
 prdata=0;
 case(paddr)
  8'h00: prdata=op_freq;
  8'h0c: prdata=rates;
  8'h10: prdata=levels;
  8'h14: prdata={13'b0,rs,ol};
  8'h30: prdata=deadlines|mixer_faults;
  8'h34: prdata={27'b0,rev_size,rev_on};
  8'h38: prdata=master;
  8'h40: prdata=gain[0];8'h44: prdata=gain[1];8'h50: prdata=gain[2];8'h54: prdata=gain[3];
  8'h48: prdata=send[0];8'h4c: prdata=send[1];8'h58: prdata=send[2];8'h5c: prdata=send[3];
  8'h7c: prdata=32'h464d4732;
  8'h80: prdata=64;
  8'h84: prdata=run;
  8'h88: prdata=remaining;
  8'h8c: prdata=mixer_faults;
  8'h94: prdata=32'h464d4432; // FMD2: hardware PEG/LFO/AMS and log-frequency
  8'h98: prdata=mod_bank;
  8'hb4: prdata=peg_stage;
  8'hb8: prdata=peg_target;
 endcase
end
endmodule
