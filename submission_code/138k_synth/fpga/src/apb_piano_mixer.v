// Shared piano/orchestra stereo voice lane, Q16 pitch and Lagrange4.
// Unity-rate forward sustain loops and per-note attack/release overrides.
// Two native DDR cache lines per voice retain neighbors across burst boundaries.
// Hardware attack, key-release, end-of-sample fade and retrigger/steal fade.
// Saturation after signed 32-bit summation and 1/2^n mixer master gain.
module apb_piano_mixer #(
 parameter CLOCK_HZ=50000000,parameter SAMPLE_RATE=44100,
 parameter CAPACITY_BYTES=32'h40000000,
 parameter VOICES=32,parameter RAW_OUTPUT=0,parameter EXTERNAL_FRAME=0,
 parameter CHANNEL_BUCKETS=0,parameter SAMPLE_FRAC=0,
 parameter PREFETCH_GUARD_CYCLES=0
)(
 input pclk,input presetn,input frame_tick,input psel,input penable,input pwrite,
 input [7:0] paddr,input [3:0] pstrb,input [31:0] pwdata,
 output reg [31:0] prdata,output pready,output pslverr,
 output reg request,output reg [28:0] request_addr,
 input acknowledge,input [255:0] response_data,
 output enabled,output audio_valid,output [31:0] audio_data,input audio_ready,
 output signed [31:0] audio_sum_left,output signed [31:0] audio_sum_right,
 input [3:0] bucket_read_channel,output signed [31:0] bucket_left,bucket_right
);
localparam IDLE=0,SCAN=1,WAIT_READ=2,GET=3,ENV=4,MUL=5,SCALE=6,SUM=7,FINAL=8,OUT=9,SMOOTH=10,LAG1=11,LAG2=12,LAG3=13,PREFETCH_ENTRY=14,PREFETCH=15,PREFETCH_DECIDE=16,SLOT_READ=17,SLOT_CAPTURE=18,SCAN_DECIDE=19,PREFETCH_CAPTURE=20,LAG_DIV=21,SCAN_TAG=22,PREFETCH_TAG=23,LAG_QUOT=24,LAG_C_MUL=25;
// Capacity-derived widths retain the complete legal APB address range.
localparam ADDRESS_BITS=$clog2(CAPACITY_BYTES),FRAME_BITS=ADDRESS_BITS-2;
localparam VOICE_BITS=$clog2(VOICES);
reg run;
reg [4:0] state;
reg [3:0] master_shift;
reg [VOICE_BITS-1:0] index,selected;
reg [VOICES-1:0] active,released,pending,fast_release,pedal_release;
wire [VOICE_BITS-1:0] info_read_index;
wire tick;
wire [15:0] fade_step;
wire [6:0] voice_velocity;
wire [3:0] voice_channel;
wire [15:0] voice_attack;
reg mask_bank;
reg prefetch_mode,prefetch_due;
localparam FRAME_MIN_CYCLES=CLOCK_HZ/SAMPLE_RATE;
localparam FRAME_COUNT_BITS=(FRAME_MIN_CYCLES>1) ? $clog2(FRAME_MIN_CYCLES+1) : 1;
reg [FRAME_COUNT_BITS-1:0] cycles_since_frame_tick;
reg seen_frame_tick;
localparam PREFETCH_START_LIMIT=(FRAME_MIN_CYCLES>PREFETCH_GUARD_CYCLES) ?
 FRAME_MIN_CYCLES-PREFETCH_GUARD_CYCLES : 0;
reg prefetch_skip,prefetch_first_hit,prefetch_need_last,prefetch_slot_skip;
reg [5:0] window_offset;reg [3:0] window_valid;
// Neighbour offsets and mono tag are captured with window_offset so the
// descriptor tag and offset arithmetic stay out of the sample-word mux.
reg [5:0] window_offset_m,window_offset_p1,window_offset_p2;reg window_mono;
reg [15:0] slot_fade_step,slot_attack_step,slot_end_limit;
reg signed [23+SAMPLE_FRAC:0] lag_div_l,lag_div_r;
// Signed n/6 = high32(n*0x2aaaaaab) - sign(n), exact for all int32.
// Register the constant DSP product before sign correction. The widened Q8
// generic divider otherwise becomes a 35-level,24.7ns combinational path.
reg signed [62:0] lag_div_product_l,lag_div_product_r;
reg note_started;
reg slot_active,slot_released,slot_pending,slot_fast_release,slot_pedal_release;
wire current_active=RAW_OUTPUT ? slot_active : active[index];
wire current_released=RAW_OUTPUT ? slot_released : released[index];
wire current_pending=RAW_OUTPUT ? slot_pending : pending[index];
wire current_fast_release=RAW_OUTPUT ? slot_fast_release : fast_release[index];
wire current_pedal_release=RAW_OUTPUT ? slot_pedal_release : pedal_release[index];
reg [28:0] prefetch_addr,prefetch_last_addr;
reg [31:0] cfg_base,cfg_length;
reg [FRAME_BITS-1:0] cfg_loop_start,cfg_loop_end,cmd_loop_start,cmd_loop_end;
reg [15:0] cfg_attack,cfg_release,cmd_attack,cmd_release;
reg [FRAME_BITS-1:0] loop_next_position;
reg [17:0] cfg_step,cmd_step;
reg [6:0] cfg_velocity;
reg [3:0] cfg_channel,volume_channel;
reg [15:0] channel_target[0:15],channel_level[0:15];
reg smooth_active;reg [3:0] smooth_index;
wire signed [16:0] volume_delta=$signed({1'b0,channel_target[smooth_index]})-$signed({1'b0,channel_level[smooth_index]});
wire [3:0] smooth_second={1'b1,smooth_index[2:0]};
wire signed [16:0] volume_delta_second=$signed({1'b0,channel_target[smooth_second]})-$signed({1'b0,channel_level[smooth_second]});
reg [15:0] attack_step,release_step,steal_step;
reg [2*VOICES-1:0] cache_valid;
// One synchronous read + one full native-burst write. Valid bits gate all
// uninitialized words; bulk RAM contents do not need reset or reset routing.
(* syn_ramstyle="block_ram" *) reg [255:0] cache_even[0:VOICES-1],cache_odd[0:VOICES-1];
reg [255:0] cache_read_even,cache_read_odd;
wire cache_write=state==WAIT_READ && acknowledge==request;
always @(posedge pclk) begin
 // No-change mode is supported by GW5AST. Refill data is explicitly bypassed.
 if(presetn && cache_write && !request_addr[3]) cache_even[index]<=response_data;
 else cache_read_even<=cache_even[info_read_index];
 if(presetn && cache_write && request_addr[3]) cache_odd[index]<=response_data;
 else cache_read_odd<=cache_odd[info_read_index];
end
wire [255:0] data_even=(cache_write && !request_addr[3]) ? response_data : cache_read_even;
wire [255:0] data_odd=(cache_write && request_addr[3]) ? response_data : cache_read_odd;
reg cmd_valid;reg [VOICE_BITS-1:0] cmd_voice;reg [2:0] cmd_kind;
reg [31:0] cmd_base,cmd_length;reg [6:0] cmd_velocity;reg [3:0] cmd_channel;
reg [31:0] phase,deadlines,clips,frames,wait_cycles,timeouts;
reg signed [31:0] sum_left,sum_right;
(* syn_ramstyle="distributed_ram" *) reg signed [31:0] buckets_l[0:15],buckets_r[0:15];
reg [15:0] bucket_valid;
reg signed [31:0] bucket_previous_l,bucket_previous_r;
wire [3:0] bucket_addr=state==OUT ? bucket_read_channel : voice_channel;
wire signed [31:0] bucket_data_l=buckets_l[bucket_addr],bucket_data_r=buckets_r[bucket_addr];
assign bucket_left=CHANNEL_BUCKETS && bucket_valid[bucket_addr] ? bucket_data_l : 32'sd0;
assign bucket_right=CHANNEL_BUCKETS && bucket_valid[bucket_addr] ? bucket_data_r : 32'sd0;
always @(posedge pclk)begin
 if(CHANNEL_BUCKETS && state==MUL)begin
  bucket_previous_l<=bucket_valid[voice_channel] ? bucket_data_l : 32'sd0;
  bucket_previous_r<=bucket_valid[voice_channel] ? bucket_data_r : 32'sd0;
 end
 if(CHANNEL_BUCKETS && state==SUM)begin
  buckets_l[voice_channel]<=bucket_previous_l+voice_term(velocity_left);
  buckets_r[voice_channel]<=bucket_previous_r+voice_term(velocity_right);
 end
end
always @(posedge pclk or negedge presetn)begin
 if(!presetn)bucket_valid<=0;
 else if(tick)bucket_valid<=0;
 else if(CHANNEL_BUCKETS && state==SUM)bucket_valid[voice_channel]<=1;
end
reg [2*(17+SAMPLE_FRAC)-1:0] pcm;reg [31:0] out_data;
// Cubic in Horner form, nodes -1,0,1,2:
// y=x0+t*(A+t*(B+t*C))/6; A=-2*xm-3*x0+6*x1-x2,
// B=3*xm-6*x0+3*x1, C=-xm+3*x0-3*x1+x2.
// Retain signed overshoot until the final mixer saturation.
reg signed [20:0] lag_a_l,lag_a_r,lag_b_l,lag_b_r;
reg signed [20:0] lag_c_l,lag_c_r;
reg signed [39+SAMPLE_FRAC:0] lag_h_l,lag_h_r;
reg signed [15:0] lag_x0_l,lag_x0_r;
// Separate the RAM/tag/address/window mux from coefficient DSP arithmetic.
reg [31:0] lag_xm,lag_x0,lag_x1,lag_x2;
reg [15:0] lag_fraction;
wire signed [16:0] lag_t=$signed({1'b0,lag_fraction});
wire signed [21+SAMPLE_FRAC:0] lag_bq_l={lag_b_l[20],lag_b_l,{SAMPLE_FRAC{1'b0}}},lag_bq_r={lag_b_r[20],lag_b_r,{SAMPLE_FRAC{1'b0}}};
wire signed [21+SAMPLE_FRAC:0] lag_aq_l={lag_a_l[20],lag_a_l,{SAMPLE_FRAC{1'b0}}},lag_aq_r={lag_a_r[20],lag_a_r,{SAMPLE_FRAC{1'b0}}};
wire signed [21+SAMPLE_FRAC:0] lag_mid_l=$signed(lag_h_l>>>16)+lag_bq_l;
wire signed [21+SAMPLE_FRAC:0] lag_mid_r=$signed(lag_h_r>>>16)+lag_bq_r;
wire signed [21+SAMPLE_FRAC:0] lag_last_l=$signed(lag_h_l>>>16)+lag_aq_l;
wire signed [21+SAMPLE_FRAC:0] lag_last_r=$signed(lag_h_r>>>16)+lag_aq_r;
wire signed [23+SAMPLE_FRAC:0] lag_integer_l=lag_h_l[39+SAMPLE_FRAC:16],lag_integer_r=lag_h_r[39+SAMPLE_FRAC:16];
wire signed [23+SAMPLE_FRAC:0] lag_x0q_l=$signed(lag_x0_l)<<<SAMPLE_FRAC,lag_x0q_r=$signed(lag_x0_r)<<<SAMPLE_FRAC;
wire signed [23+SAMPLE_FRAC:0] lag_result_l=lag_x0q_l+(RAW_OUTPUT ? lag_div_l : lag_integer_l/32'sd6);
wire signed [23+SAMPLE_FRAC:0] lag_result_r=lag_x0q_r+(RAW_OUTPUT ? lag_div_r : lag_integer_r/32'sd6);
reg [15:0] level;
reg [22:0] voice_gain;
// Preserve the existing 34x24 scaling DSP. Piano carries a Q15 velocity
// curve in its unused attack field; other channels are bit-identical v/128.
wire [15:0] velocity_factor=voice_channel==2 ? voice_attack : {1'b0,voice_velocity,8'b0};
wire [31:0] channel_velocity_product=velocity_factor*channel_level[voice_channel];
reg restarted;
reg output_clipped;
reg signed [33:0] product_left,product_right;
reg signed [57:0] velocity_left,velocity_right;
wire signed [33+SAMPLE_FRAC:0] envelope_mul_l=$signed(pcm[16+SAMPLE_FRAC:0])*$signed({1'b0,level});
wire signed [33+SAMPLE_FRAC:0] envelope_mul_r=$signed(pcm[2*(17+SAMPLE_FRAC)-1:17+SAMPLE_FRAC])*$signed({1'b0,level});
// Keep Q16 after envelope multiplication, including eight guard fractional bits
// beyond the Q8 channel format. Existing34x24 gain DSP then remains unchanged.
function signed [33:0] envelope_normalize;
 input signed [33+SAMPLE_FRAC:0] value;
 reg signed [34+SAMPLE_FRAC:0] wide;
 begin
  wide=value;
  if(SAMPLE_FRAC==0)envelope_normalize=wide;
  // Equivalent nearest/ties-away rounding, without a wide carry into the
  // DSP output. Gowin1.9.12.04 crashes while fusing that wide rounded sum.
  else envelope_normalize=(wide>>>8)+((wide[7:0]>8'd128 || (wide[7:0]==8'd128 && !wide[34+SAMPLE_FRAC])) ? 34'sd1:34'sd0);
 end
endfunction
function signed [31:0] voice_term;
 input signed [57:0] value;
 reg signed [58:0] wide;
 begin
  wide=value;
  if(SAMPLE_FRAC==0)voice_term=wide>>>38;
  else voice_term=(wide+(wide<0 ? 59'sd536870911:59'sd536870912))>>>30;
 end
endfunction
// Current/pending descriptors share the unused depth of one synchronous RAM.
// A per-voice page bit selects the live descriptor. Note On writes the other
// page when stealing; installation flips the page instead of copying a word.
// A descriptor is published only when its corresponding active/pending flag
// is set; no power-up contents are observed by the playback datapath.
// Bias the neighbor bases once when a note is published. This replaces the
// cascaded position +/- neighbor and base adders in the live cache-hit path.
localparam LOOP_OFFSET=3*ADDRESS_BITS+FRAME_BITS+11;
localparam BASE_INFO_BITS=LOOP_OFFSET+2*FRAME_BITS+32+18;
// Above the original fields: the first frame position whose next cache line is
// beyond the sample (or loop) end or the DDR capacity, precomputed per note.
localparam LOOKAHEAD_BITS=FRAME_BITS+1;
localparam INFO_BITS=BASE_INFO_BITS+LOOKAHEAD_BITS;
reg [LOOKAHEAD_BITS-1:0] cfg_lookahead_limit,cmd_lookahead_limit;
reg [INFO_BITS-1:0] slot_info;
reg [INFO_BITS-1:0] voice_info_read;
wire [INFO_BITS-1:0] current_info=RAW_OUTPUT ? slot_info : voice_info_read;
wire [17:0] voice_step=current_info[BASE_INFO_BITS-1-:18];
(* syn_ramstyle="block_ram" *) reg [INFO_BITS-1:0] descriptor_info[0:2*VOICES-1];
reg [VOICES-1:0] descriptor_page;
wire [ADDRESS_BITS-1:0] voice_base=current_info[11+FRAME_BITS+:ADDRESS_BITS];
// Catalog4 stores the mono flag in base bit0. All physical byte addresses
// clear that tag before arithmetic; stereo descriptors (tag=0) retain the
// original address expressions and cache behavior.
wire voice_mono=voice_base[0];
wire [ADDRESS_BITS-1:0] voice_base_phys={voice_base[ADDRESS_BITS-1:1],1'b0};
wire [ADDRESS_BITS-1:0] voice_first_base=current_info[11+FRAME_BITS+ADDRESS_BITS+:ADDRESS_BITS];
wire [ADDRESS_BITS-1:0] voice_last_base=current_info[11+FRAME_BITS+2*ADDRESS_BITS+:ADDRESS_BITS];
wire [ADDRESS_BITS-1:0] voice_first_base_phys={voice_first_base[ADDRESS_BITS-1:1],1'b0};
wire [ADDRESS_BITS-1:0] voice_last_base_phys={voice_last_base[ADDRESS_BITS-1:1],1'b0};
wire [FRAME_BITS-1:0] voice_length=current_info[11+:FRAME_BITS];
wire [FRAME_BITS-1:0] voice_loop_start=current_info[LOOP_OFFSET+:FRAME_BITS];
wire [FRAME_BITS-1:0] voice_loop_end=current_info[LOOP_OFFSET+FRAME_BITS+:FRAME_BITS];
wire [15:0] voice_release=current_info[LOOP_OFFSET+2*FRAME_BITS+:16];
wire looping=voice_loop_end!=0;
wire [15:0] descriptor_attack=voice_attack!=0 ? voice_attack : attack_step;
wire [15:0] current_attack=RAW_OUTPUT ? slot_attack_step : descriptor_attack;
wire [15:0] current_release=voice_release!=0 ? voice_release : release_step;
// Q16 fractional release accumulator: round-off stays below one Q16 LSB.
// Lower monitor/cursor/cache fields retain their existing offsets.
localparam STATUS_PAYLOAD_BITS=3*FRAME_BITS+32;
localparam STATUS_BITS=STATUS_PAYLOAD_BITS+16;
localparam PIANO_KEY_FRAMES=(SAMPLE_RATE*220+500)/1000;
localparam PIANO_PEDAL_FRAMES=(SAMPLE_RATE*420+500)/1000;
// Ceiling ensures zero is reached on frame N, never N+1. Accumulated
// quantization error is less than N/65536 of one visible envelope LSB.
localparam [31:0] PIANO_KEY_STEP=(64'd4294901760+PIANO_KEY_FRAMES-1)/PIANO_KEY_FRAMES;
localparam [31:0] PIANO_PEDAL_STEP=(64'd4294901760+PIANO_PEDAL_FRAMES-1)/PIANO_PEDAL_FRAMES;
// Monitor fields are contiguous at the low end: envelope, position, fraction.
// Only those fields need a second read port; cache tags remain scanner-only.
localparam FRACTION_OFFSET=16+FRAME_BITS,CACHE_A_OFFSET=32+FRAME_BITS,CACHE_B_OFFSET=32+2*FRAME_BITS;
localparam MONITOR_BITS=FRAME_BITS+32;
(* syn_ramstyle="block_ram" *) reg [STATUS_BITS-1:0] voice_status[0:VOICES-1];
reg [STATUS_BITS-1:0] voice_status_read,status_forward_data,slot_status;
reg [MONITOR_BITS-1:0] selected_status;
reg status_forward,selected_forward;
// Explicit read-after-write forwarding removes dependence on vendor RAM
// collision mode, including refill->ENV and envelope->SUM transitions.
wire [STATUS_BITS-1:0] ram_status=status_forward ? status_forward_data : voice_status_read;
wire [STATUS_BITS-1:0] current_status=RAW_OUTPUT ? slot_status : ram_status;
wire [MONITOR_BITS-1:0] monitor_status=selected_forward ? status_forward_data[MONITOR_BITS-1:0] : selected_status;
reg [VOICES-1:0] status_valid;
wire [15:0] voice_envelope=current_status[15:0];
wire [31:0] piano_envelope={voice_envelope,current_status[STATUS_PAYLOAD_BITS+:16]};
wire piano_normal_release=voice_channel==2 && current_released && !current_pending && !current_fast_release;
wire [31:0] piano_fade_step=current_pedal_release ? PIANO_PEDAL_STEP : PIANO_KEY_STEP;
wire release_done=piano_normal_release ? piano_envelope<=piano_fade_step : voice_envelope<=fade_step;
wire [31:0] piano_envelope_next=piano_envelope<=piano_fade_step ? 32'b0 : piano_envelope-piano_fade_step;
wire [FRAME_BITS-1:0] voice_position=current_status[16+:FRAME_BITS];
wire [FRAME_BITS-1:0] voice_cache_addr=current_status[CACHE_A_OFFSET+:FRAME_BITS];
wire [FRAME_BITS-1:0] voice_cache_odd=current_status[CACHE_B_OFFSET+:FRAME_BITS];
wire [15:0] voice_fraction=current_status[FRACTION_OFFSET+:16];
wire advance_voice=state==SUM || (state==SCAN && (!current_active || voice_position>=voice_length)) ||
 (state==PREFETCH_DECIDE && !tick && !cmd_valid && prefetch_skip);
assign info_read_index=(advance_voice && index!=VOICES-1) ? index+1'b1 : index;
wire [ADDRESS_BITS-1:0] command_base_phys={cmd_base[ADDRESS_BITS-1:1],1'b0};
wire [ADDRESS_BITS-1:0] command_first_base=command_base_phys-(cmd_base[0] ? 2 : 4);
wire [ADDRESS_BITS-1:0] command_last_base=command_base_phys+(cmd_base[0] ? 4 : 8);
wire [INFO_BITS-1:0] command_info={cmd_lookahead_limit,cmd_step,cmd_attack,cmd_release,cmd_loop_end,cmd_loop_start,command_last_base,command_first_base,
 cmd_base[ADDRESS_BITS-1:0],cmd_length[FRAME_BITS-1:0],cmd_velocity,cmd_channel};
wire install_pending=(state==SCAN && run && current_active && voice_position>=voice_length && current_pending) ||
 ((state==ENV || state==LAG3) && current_released && release_done && current_pending);
wire note_command=state==IDLE && run && cmd_valid && cmd_kind==1;
wire [VOICE_BITS:0] descriptor_write_index={cmd_voice,descriptor_page[cmd_voice]^active[cmd_voice]};
// Look up both candidate page bits from the registered index, then let the
// late advance decision select between them (same result as indexing with
// info_read_index, without the decision in front of the 64:1 page mux).
wire [VOICE_BITS-1:0] index_after=index+1'b1;
wire take_next_info=advance_voice && index!=VOICES-1;
wire page_here=descriptor_page[index],page_after=descriptor_page[index_after];
wire [VOICE_BITS:0] descriptor_read_index=take_next_info ? {index_after,page_after} : {index,page_here};
always @(posedge pclk) begin
 if(!presetn) descriptor_page<=0;
 else if(install_pending) descriptor_page[index]<=!descriptor_page[index];
 // All descriptor writes occur at IDLE. Hold the read output during writes
 // for native no-change RAM behavior; the following scanner capture refills it.
 if(presetn && note_command) descriptor_info[descriptor_write_index]<=command_info;
 else voice_info_read<=descriptor_info[descriptor_read_index];
 // Prefetch the next slot on the exact edge that advances the scanner.
end
wire fresh_voice=note_command && !active[cmd_voice];
wire clear_status=fresh_voice || (state==SCAN && install_pending);
wire status_write=clear_status || cache_write || state==ENV || state==LAG3 || state==SUM;
wire [VOICE_BITS-1:0] status_write_index=fresh_voice ? cmd_voice : index;
wire [15:0] updated_envelope=piano_normal_release ? piano_envelope_next[31:16] :
 (!current_released && voice_channel==2 ? 16'hffff : current_released ?
 (voice_envelope<=fade_step ? 16'b0 : voice_envelope-fade_step) :
 (voice_envelope>65535-current_attack ? 16'hffff : voice_envelope+current_attack));
wire [15:0] updated_envelope_fraction=piano_normal_release ? piano_envelope_next[15:0] : 16'b0;
wire [FRAME_BITS+16:0] next_position={1'b0,voice_position,voice_fraction}+voice_step;
wire at_end=next_position>={1'b0,voice_length,16'b0};
wire [FRAME_BITS-1:0] updated_position=(state==ENV || state==LAG3) && install_pending ? {FRAME_BITS{1'b0}} :
 (state==SUM && !restarted ? (looping ? loop_next_position : (at_end ? voice_length : next_position[16+:FRAME_BITS])) : voice_position);
wire [15:0] updated_fraction=(state==ENV || state==LAG3) && install_pending ? 16'b0 :
 (state==SUM && !restarted ? (looping || at_end ? 16'b0 : next_position[15:0]) : voice_fraction);
wire [STATUS_BITS-1:0] status_write_data=clear_status ? {STATUS_BITS{1'b0}} :
 {(state==ENV || state==LAG3) ? updated_envelope_fraction : current_status[STATUS_PAYLOAD_BITS+:16],
 cache_write && request_addr[3] ? request_addr[FRAME_BITS-1:0] : voice_cache_odd,
 cache_write && !request_addr[3] ? request_addr[FRAME_BITS-1:0] : voice_cache_addr,
 updated_fraction,updated_position,(state==ENV || state==LAG3) ? updated_envelope : voice_envelope};
always @(posedge pclk) begin
 if(presetn && status_write) voice_status[status_write_index]<=status_write_data;
 status_forward<=presetn && status_write && status_write_index==info_read_index;
 selected_forward<=presetn && status_write && status_write_index==selected;
 // Snapshot every cycle. Forward-valid bits select it only after an actual
 // write; avoid routing the RAM envelope comparison into 224 register CEs.
 status_forward_data<=status_write_data;
 voice_status_read<=voice_status[info_read_index];
 selected_status<=voice_status[selected];
end
// Use the first synchronous RAM outputs on the existing snapshot edge.
// Address arithmetic ends here; the following SCAN/PREFETCH only compares tags.
wire [ADDRESS_BITS-1:0] capture_base=voice_info_read[11+FRAME_BITS+:ADDRESS_BITS];
wire [ADDRESS_BITS-1:0] capture_first_base=voice_info_read[11+FRAME_BITS+ADDRESS_BITS+:ADDRESS_BITS];
wire [ADDRESS_BITS-1:0] capture_last_base=voice_info_read[11+FRAME_BITS+2*ADDRESS_BITS+:ADDRESS_BITS];
wire [FRAME_BITS-1:0] capture_length=voice_info_read[11+:FRAME_BITS];
wire [FRAME_BITS-1:0] capture_position=ram_status[16+:FRAME_BITS];
wire [15:0] capture_fraction=ram_status[FRACTION_OFFSET+:16];
wire capture_mono=capture_base[0];
wire [ADDRESS_BITS-1:0] capture_base_phys={capture_base[ADDRESS_BITS-1:1],1'b0};
wire [ADDRESS_BITS-1:0] capture_first_base_phys={capture_first_base[ADDRESS_BITS-1:1],1'b0};
wire [ADDRESS_BITS-1:0] capture_last_base_phys={capture_last_base[ADDRESS_BITS-1:1],1'b0};
wire [ADDRESS_BITS-1:0] capture_byte=capture_base_phys+(capture_mono ? (capture_position<<1) : (capture_position<<2));
wire [ADDRESS_BITS-1:0] capture_first_byte=capture_first_base_phys+(capture_mono ? (capture_position<<1) : (capture_position<<2));
wire [ADDRESS_BITS-1:0] capture_last_byte=capture_last_base_phys+(capture_mono ? (capture_position<<1) : (capture_position<<2));
wire [FRAME_BITS:0] capture_after_one={1'b0,capture_position}+1'b1;
wire [FRAME_BITS:0] capture_after_two={1'b0,capture_position}+2'd2;
wire [ADDRESS_BITS-4:0] capture_next_line_index_ext={1'b0,capture_byte[ADDRESS_BITS-1:5]}+1'b1;
wire [ADDRESS_BITS:0] capture_next_row_byte_ext={capture_next_line_index_ext,5'b0};
wire [ADDRESS_BITS-1:0] capture_next_row_byte=capture_next_row_byte_ext[ADDRESS_BITS-1:0];
wire [28:0] capture_current_row_addr={{(31-ADDRESS_BITS){1'b0}},capture_byte[ADDRESS_BITS-1:5],3'b0};
wire [28:0] capture_next_row_addr={{(31-ADDRESS_BITS){1'b0}},capture_next_row_byte[ADDRESS_BITS-1:5],3'b0};
wire [32:0] capture_sample_end_abs={{(33-ADDRESS_BITS){1'b0}},capture_base_phys}+
 (capture_mono ? {{(31-FRAME_BITS){1'b0}},capture_length,1'b0} : {{(31-FRAME_BITS){1'b0}},capture_length,2'b00});
wire [FRAME_BITS-1:0] capture_loop_end=voice_info_read[LOOP_OFFSET+FRAME_BITS+:FRAME_BITS];
wire [32:0] capture_loop_end_abs={{(33-ADDRESS_BITS){1'b0}},capture_base_phys}+
 (capture_mono ? {{(31-FRAME_BITS){1'b0}},capture_loop_end,1'b0} : {{(31-FRAME_BITS){1'b0}},capture_loop_end,2'b00});
wire [32:0] capture_prefetch_limit_abs=capture_loop_end!=0 ? capture_loop_end_abs : capture_sample_end_abs;
wire [32:0] capture_capacity_abs={1'b0,CAPACITY_BYTES};
wire [FRAME_BITS-1:0] capture_current_row_tag=capture_current_row_addr[3] ?
 ram_status[CACHE_B_OFFSET+:FRAME_BITS] : ram_status[CACHE_A_OFFSET+:FRAME_BITS];
wire capture_current_row_cached=cache_valid[{index,capture_current_row_addr[3]}] &&
 capture_current_row_tag==capture_current_row_addr[FRAME_BITS-1:0];
// next row < sample/loop end and < capacity  <=>  position < precomputed limit
// (exact for every playable position; see timing_fix_20261101/lookahead_math_check.py).
wire [LOOKAHEAD_BITS-1:0] capture_lookahead_limit=voice_info_read[BASE_INFO_BITS+:LOOKAHEAD_BITS];
wire capture_next_row_lookahead=state==PREFETCH_CAPTURE && capture_fraction==0 &&
 (capture_mono ? capture_byte[4:1]!=0 : capture_byte[4:2]!=0) && capture_current_row_cached &&
 {1'b0,capture_position}<capture_lookahead_limit;
// Isolate RAM read/index fanout from address, envelope and status-write logic.
// A slot snapshot is refreshed after its synchronous read. Writes update the
// current status snapshot explicitly, preserving ENV->SUM/refill forwarding.
// The note descriptor stays frozen through a voice calculation. A pending
// replacement is used after the next slot capture, never in its old tail.
always @(posedge pclk) begin
 if(RAW_OUTPUT) begin
  if(state==SLOT_CAPTURE || state==PREFETCH_CAPTURE) begin
   slot_info<=voice_info_read;slot_status<=ram_status;
   slot_active<=active[index];slot_released<=released[index];
   slot_pending<=pending[index];slot_fast_release<=fast_release[index];
   slot_pedal_release<=pedal_release[index];
   prefetch_addr<=capture_next_row_lookahead ? capture_next_row_addr :
    (capture_fraction==0 || capture_position==0 ? capture_current_row_addr :
     {{(31-ADDRESS_BITS){1'b0}},capture_first_byte[ADDRESS_BITS-1:5],3'b0});
   prefetch_last_addr<={{(31-ADDRESS_BITS){1'b0}},capture_last_byte[ADDRESS_BITS-1:5],3'b0};
   prefetch_need_last<=capture_fraction!=0 && (capture_after_two<capture_length ||
    (capture_after_one<capture_length && (capture_mono ? capture_byte[4:1]==15 : capture_byte[4:2]==7)));
   window_offset<=capture_byte[5:0];
   window_mono<=capture_mono;
   window_offset_m<=capture_byte[5:0]-(capture_mono ? 6'd2 : 6'd4);
   window_offset_p1<=capture_byte[5:0]+(capture_mono ? 6'd2 : 6'd4);
   window_offset_p2<=capture_byte[5:0]+(capture_mono ? 6'd4 : 6'd8);
   window_valid<={capture_after_two<capture_length,capture_after_one<capture_length,capture_position<capture_length,capture_position!=0};
  end else begin
   // When no status write is selected this candidate equals the current
   // snapshot. Sampling it unconditionally avoids a long pending/envelope
   // decision on116 clock enables. IDLE commands are followed by slot capture.
   slot_status<=status_write_data;
  end
 end
end
wire access=psel && penable;
wire writable=paddr==4 || paddr==12 || paddr==16 || paddr==20 || paddr==24 || paddr==28 || paddr==56 || paddr==60 || paddr==64 || paddr==76 || paddr==84 || paddr==88 || paddr==92 || paddr==100 || paddr==108 || paddr==112 || paddr==116 || paddr==120 || paddr==124;
wire config_ok=(paddr!=84 || pwdata<16) && (paddr!=88 || pwdata<16) && (paddr!=92 || pwdata<=32768) &&
 ((paddr!=108 && paddr!=112) || pwdata<CAPACITY_BYTES/4) &&
 ((paddr!=116 && paddr!=120) || pwdata<=65535) &&
 (paddr!=100 || (pwdata>=32768 && pwdata<=131072)) && (paddr!=12 || pwdata<VOICES) && (paddr!=124 || pwdata<VOICES/32) &&
 (paddr!=24 || (pwdata>0 && pwdata<=127)) &&
 ((paddr!=56 && paddr!=60 && paddr!=64) || (pwdata>0 && pwdata<=65535)) &&
 (paddr!=4 || pwdata<=3) && (paddr!=76 || pwdata<=15) && (paddr!=28 || (pwdata>=1 && pwdata<=4 &&
 (pwdata!=1 || (cfg_base>=4096 &&
 (cfg_base[0] ? cfg_base[4:1]==0 : cfg_base[1:0]==0) && cfg_base<CAPACITY_BYTES &&
 cfg_length>0 && cfg_length[31:FRAME_BITS]==0 &&
 cfg_length<=((CAPACITY_BYTES-{{(32-ADDRESS_BITS){1'b0}},cfg_base[ADDRESS_BITS-1:1],1'b0})>>(cfg_base[0] ? 1 : 2)) &&
 (cfg_loop_end==0 || (cfg_step==65536 && cfg_loop_start+1'b1<cfg_loop_end && cfg_loop_end<=cfg_length))))));
// Accept at most one new note per lane per sample frame. Control releases are
// not throttled. This bounds cold refills even when buffered MIDI is drained
// faster than wire rate; the maximum added note latency is one44.1kHz frame.
// Per-note lookahead limit, computed from cfg_* over three registered stages so the
// adders stay off the command path. A command write waits until the pipeline has
// settled after the last base/length/loop-end write.
localparam [32:0] LOOKAHEAD_CAP_LINE=CAPACITY_BYTES/32-1;
reg [32:0] la_limit_abs,la_line;
reg [ADDRESS_BITS-1:0] la_base_a,la_base_b;
reg la_mono_a,la_mono_b;
reg [2:0] la_settle;
wire [ADDRESS_BITS-1:0] la_base_phys={cfg_base[ADDRESS_BITS-1:1],1'b0};
wire [FRAME_BITS-1:0] la_end_frames=cfg_loop_end!=0 ? cfg_loop_end : cfg_length[FRAME_BITS-1:0];
wire [32:0] la_ceil_line=((la_limit_abs+33'd31)>>5)-33'd1;
wire signed [34:0] la_bytes_left=$signed({2'b0,la_line[27:0],5'b0})-$signed({5'b0,la_base_b});
wire la_cfg_write=access && pwrite && (paddr==16 || paddr==20 || paddr==112);
always @(posedge pclk or negedge presetn) begin
 if(!presetn) begin
  la_limit_abs<=0;la_line<=0;la_base_a<=0;la_base_b<=0;la_mono_a<=0;la_mono_b<=0;
  cfg_lookahead_limit<=0;la_settle<=3'b111;
 end else begin
  la_settle<={la_settle[1:0],la_cfg_write};
  la_base_a<=la_base_phys;la_mono_a<=cfg_base[0];
  la_limit_abs<={{(33-ADDRESS_BITS){1'b0}},la_base_phys}+
   (cfg_base[0] ? {{(32-FRAME_BITS){1'b0}},la_end_frames,1'b0} : {{(31-FRAME_BITS){1'b0}},la_end_frames,2'b00});
  la_base_b<=la_base_a;la_mono_b<=la_mono_a;
  la_line<=la_ceil_line<LOOKAHEAD_CAP_LINE ? la_ceil_line : LOOKAHEAD_CAP_LINE;
  cfg_lookahead_limit<=la_bytes_left<=0 ? {LOOKAHEAD_BITS{1'b0}} :
   la_mono_b ? (la_bytes_left[LOOKAHEAD_BITS:0]+1'b1)>>1 : (la_bytes_left[LOOKAHEAD_BITS+1:0]+2'd3)>>2;
 end
end
wire la_pending=la_cfg_write || la_settle!=0;
assign pready=!(access && pwrite && paddr==28 && (cmd_valid || la_pending || (RAW_OUTPUT && note_started && pwdata==1)));
wire bus_error=paddr[1:0]!=0 || (pwrite && (pstrb!=15 || !writable || !config_ok));
reg setup_error;
always @(posedge pclk or negedge presetn) begin
 if(!presetn) setup_error<=0;
 else if(psel && !penable) setup_error<=bus_error;
end
assign pslverr=access && (RAW_OUTPUT ? setup_error : bus_error);
wire wr=access && pwrite && pready && !pslverr;
wire [32:0] next_phase={1'b0,phase}+SAMPLE_RATE;
assign tick=run && (EXTERNAL_FRAME ? frame_tick : next_phase>=CLOCK_HZ);
wire [31:0] voice_stride_offset=voice_mono ? (voice_position<<1) : (voice_position<<2);
wire [31:0] voice_address=voice_base_phys+voice_stride_offset;
// Calculate candidate addresses in parallel; clamp validity separately.
// A length-dependent mux before the byte-address adder was a long RAM path.
wire [FRAME_BITS:0] after_one={1'b0,voice_position}+1'b1;
wire [FRAME_BITS:0] after_two={1'b0,voice_position}+2'd2;
wire [31:0] first_byte=voice_first_base_phys+voice_stride_offset;
wire [31:0] last_byte=voice_last_base_phys+voice_stride_offset;
wire [31:0] voice_byte=voice_base_phys+voice_stride_offset;
wire [28:0] block_address=voice_fraction==0 || voice_position==0 ?
 {{(31-ADDRESS_BITS){1'b0}},voice_address[ADDRESS_BITS-1:5],3'b0} :
 {{(31-ADDRESS_BITS){1'b0}},first_byte[ADDRESS_BITS-1:5],3'b0};
// An out-of-range speculative neighbor is discarded by need_last / padding.
wire [28:0] last_block={{(31-ADDRESS_BITS){1'b0}},last_byte[ADDRESS_BITS-1:5],3'b0};
// x1 at offset7 can cross even when x2 is beyond this finite sample.
wire computed_need_last=voice_fraction!=0 && (after_two<voice_length ||
 (after_one<voice_length && (voice_mono ? voice_address[4:1]==15 : voice_address[4:2]==7)));
wire need_last=RAW_OUTPUT ? prefetch_need_last : computed_need_last;
wire [28:0] hit_block=RAW_OUTPUT ? prefetch_addr : block_address;
wire [28:0] hit_last_block=RAW_OUTPUT ? prefetch_last_addr : last_block;
wire first_hit=cache_valid[{index,hit_block[3]}] &&
 (hit_block[3] ? voice_cache_odd : voice_cache_addr)==hit_block;
wire last_hit=!need_last || (cache_valid[{index,hit_last_block[3]}] &&
 (hit_last_block[3] ? voice_cache_odd : voice_cache_addr)==hit_last_block);
wire have_first=first_hit || (cache_write && request_addr==block_address);
wire have_last=last_hit || (cache_write && request_addr==last_block);
function [31:0] window_word;
 input [31:0] frame,base,length;input mono;input [255:0] even_data,odd_data;
 reg [31:0] byte_address;reg [255:0] line_data;reg signed [15:0] mono_sample;
 begin
  byte_address={base[31:1],1'b0}+(mono ? (frame<<1) : (frame<<2));
  if(frame>=length) window_word=0;
  else begin
   line_data=byte_address[5] ? odd_data : even_data;
   if(mono) begin
    mono_sample=$signed(line_data>>(byte_address[4:1]*16));
    window_word={mono_sample,mono_sample};
   end else window_word=line_data>>(byte_address[4:2]*32);
  end
 end
endfunction
// Registered byte offset/range bits remove wide position/base arithmetic
// from the sample-word mux feeding the coefficient DSP input registers.
function [31:0] cached_word;
 input [5:0] offset;input mono;input [255:0] even_data,odd_data;
 reg [255:0] line_data;reg signed [15:0] mono_sample;
 begin
  line_data=offset[5] ? odd_data : even_data;
  if(mono) begin
   mono_sample=$signed(line_data>>(offset[4:1]*16));cached_word={mono_sample,mono_sample};
  end else cached_word=line_data>>(offset[4:2]*32);
 end
endfunction
wire [31:0] xm=RAW_OUTPUT ? (window_valid[0] ? cached_word(window_offset_m,window_mono,data_even,data_odd) : 32'b0) :
 (voice_position==0 ? 32'b0 : window_word(voice_position-1,voice_base,voice_length,voice_mono,data_even,data_odd));
wire [31:0] x0=RAW_OUTPUT ? (window_valid[1] ? cached_word(window_offset,window_mono,data_even,data_odd) : 32'b0) :
 window_word(voice_position,voice_base,voice_length,voice_mono,data_even,data_odd);
wire [31:0] x1=RAW_OUTPUT ? (window_valid[2] ? cached_word(window_offset_p1,window_mono,data_even,data_odd) : 32'b0) :
 window_word(voice_position+1,voice_base,voice_length,voice_mono,data_even,data_odd);
wire [31:0] x2=RAW_OUTPUT ? (window_valid[3] ? cached_word(window_offset_p2,window_mono,data_even,data_odd) : 32'b0) :
 window_word(voice_position+2,voice_base,voice_length,voice_mono,data_even,data_odd);
wire signed [20:0] ml=$signed(lag_xm[15:0]),zl=$signed(lag_x0[15:0]),pl=$signed(lag_x1[15:0]),ql=$signed(lag_x2[15:0]);
wire signed [20:0] mr=$signed(lag_xm[31:16]),zr=$signed(lag_x0[31:16]),pr=$signed(lag_x1[31:16]),qr=$signed(lag_x2[31:16]);
wire signed [20:0] a_l=-2*ml-3*zl+6*pl-ql,a_r=-2*mr-3*zr+6*pr-qr;
wire signed [20:0] b_l=3*ml-6*zl+3*pl,b_r=3*mr-6*zr+3*pr;
wire signed [20:0] c_l=-ml+3*zl-3*pl+ql,c_r=-mr+3*zr-3*pr+qr;
wire [31:0] left_frames=voice_length-voice_position;
wire [31:0] fade_remaining=left_frames-1;
wire [15:0] computed_end_limit=looping || left_frames>128 ? 16'hffff : {fade_remaining[6:0],9'b0};
wire [15:0] end_limit=RAW_OUTPUT ? slot_end_limit : computed_end_limit;
// Python has no added Attack. The recorded WAV owns the piano transient.
wire [15:0] audible_envelope=voice_channel==2 && !current_released ? 16'hffff : voice_envelope;
wire [15:0] env_limit=audible_envelope<end_limit ? audible_envelope : end_limit;
wire [15:0] descriptor_fade_step=(current_pending || current_fast_release) ? steal_step : current_release;
assign fade_step=RAW_OUTPUT ? slot_fade_step : descriptor_fade_step;
assign voice_velocity=current_info[4+:7];
assign voice_channel=current_info[3:0];
assign voice_attack=current_info[LOOP_OFFSET+2*FRAME_BITS+16+:16];
// Candidates settle before ENV/LAG3; no wide envelope decision on their CEs.
always @(posedge pclk) begin
 slot_fade_step<=descriptor_fade_step;slot_attack_step<=descriptor_attack;slot_end_limit<=computed_end_limit;
end
wire signed [31:0] output_left=sum_left>>>(master_shift+SAMPLE_FRAC);
wire signed [31:0] output_right=sum_right>>>(master_shift+SAMPLE_FRAC);
assign enabled=run;
assign audio_valid=state==OUT && run;
assign audio_data=out_data;
assign audio_sum_left=sum_left;
assign audio_sum_right=sum_right;
function [15:0] saturate;
 input signed [31:0] sample;
 begin
  if(sample>32767) saturate=16'h7fff;
  else if(sample< -32768) saturate=16'h8000;
  else saturate=sample[15:0];
 end
endfunction
integer n;
always @* begin
 prdata=0;
 case(paddr)
  0: prdata=32'h4d495835; // MIX5: sustain loops + per-note envelopes
  4: prdata=run;
  8: prdata=(active|pending)>>(mask_bank*32);
  12: prdata=selected;
  16: prdata=cfg_base;
  20: prdata=cfg_length;
  24: prdata=cfg_velocity;
  28: prdata=32'h50594131; // PYA1: Python piano gain + Q16 220/420ms release
  32: prdata=status_valid[selected] ? monitor_status[15:0] : 0;
  36: prdata=status_valid[selected] ? monitor_status[16+:FRAME_BITS] : 0;
  40: prdata=deadlines;
  44: prdata=clips;
  48: prdata=frames;
  52: prdata=timeouts;
  56: prdata=attack_step;
  60: prdata=release_step;
  64: prdata=steal_step;
  68: prdata=released>>(mask_bank*32);
  72: prdata={25'b0,state,cmd_valid,run};
  76: prdata=master_shift;
  80: prdata=VOICES;
  84: prdata=cfg_channel;
  88: prdata=volume_channel;
  92: prdata=channel_target[volume_channel];
  96: prdata=channel_level[volume_channel];
  100: prdata=cfg_step;
  104: prdata=status_valid[selected] ? monitor_status[FRACTION_OFFSET+:16] : 0;
  108: prdata=cfg_loop_start;
  112: prdata=cfg_loop_end;
  116: prdata=cfg_attack;
  120: prdata=cfg_release;
  124: prdata=mask_bank;
 endcase
end
always @(posedge pclk or negedge presetn) begin
 if(!presetn) begin
  run<=0;state<=IDLE;index<=0;selected<=0;mask_bank<=0;prefetch_mode<=0;prefetch_due<=0;cycles_since_frame_tick<=0;seen_frame_tick<=0;prefetch_skip<=0;prefetch_first_hit<=0;prefetch_slot_skip<=0;lag_div_l<=0;lag_div_r<=0;note_started<=0;master_shift<=5;cfg_base<=4096;cfg_length<=0;cfg_velocity<=127;
  cfg_step<=65536;cmd_step<=65536;lag_fraction<=0;lag_a_l<=0;lag_a_r<=0;lag_b_l<=0;lag_b_r<=0;lag_c_l<=0;lag_c_r<=0;
  cfg_loop_start<=0;cfg_loop_end<=0;cmd_loop_start<=0;cmd_loop_end<=0;
  cfg_attack<=0;cfg_release<=0;cmd_attack<=0;cmd_release<=0;loop_next_position<=0;
  lag_h_l<=0;lag_h_r<=0;lag_x0_l<=0;lag_x0_r<=0;
  lag_xm<=0;lag_x0<=0;lag_x1<=0;lag_x2<=0;
  cfg_channel<=0;volume_channel<=0;cmd_channel<=0;smooth_active<=0;smooth_index<=0;
  for(n=0;n<16;n=n+1) begin channel_target[n]<=25802;channel_level[n]<=25802;end
  attack_step<=512;release_step<=3;steal_step<=1024;
  active<=0;released<=0;pending<=0;cache_valid<=0;fast_release<=0;pedal_release<=0;status_valid<=0;
  cmd_valid<=0;cmd_voice<=0;cmd_kind<=0;cmd_base<=0;cmd_length<=0;cmd_velocity<=0;cmd_lookahead_limit<=0;
  phase<=0;deadlines<=0;clips<=0;frames<=0;wait_cycles<=0;timeouts<=0;
  request<=0;request_addr<=0;sum_left<=0;sum_right<=0;pcm<=0;out_data<=0;output_clipped<=0;
  level<=0;voice_gain<=0;restarted<=0;product_left<=0;product_right<=0;velocity_left<=0;velocity_right<=0;
 end else begin
  if(run) begin
   phase<=tick ? next_phase-CLOCK_HZ : next_phase;
   if(RAW_OUTPUT && PREFETCH_GUARD_CYCLES>0) begin
    if(tick) begin cycles_since_frame_tick<=0;seen_frame_tick<=1;end
    else if(cycles_since_frame_tick<FRAME_MIN_CYCLES) cycles_since_frame_tick<=cycles_since_frame_tick+1'b1;
   end
   // One boundary may wait for an in-flight background read. A second tick
   // before that read returns means a real missed frame and must stay sticky.
   if(tick && state!=IDLE && state!=PREFETCH && state!=PREFETCH_ENTRY && state!=PREFETCH_DECIDE && state!=PREFETCH_CAPTURE && state!=PREFETCH_TAG && !(state==WAIT_READ && prefetch_mode && !prefetch_due)) deadlines<=deadlines+1;
   if(tick && state==WAIT_READ && prefetch_mode) prefetch_due<=1;
   if(tick) begin smooth_active<=1;smooth_index<=0;end
   if(tick) note_started<=0;
  end else begin phase<=0;smooth_active<=0;note_started<=0;end
  // Two small smoothing lanes publish all sixteen channels in eight cycles.
  if(run && smooth_active) begin
   if(volume_delta>128) channel_level[smooth_index]<=channel_level[smooth_index]+128;
   else if(volume_delta< -128) channel_level[smooth_index]<=channel_level[smooth_index]-128;
   else channel_level[smooth_index]<=channel_target[smooth_index];
   if(volume_delta_second>128) channel_level[smooth_second]<=channel_level[smooth_second]+128;
   else if(volume_delta_second< -128) channel_level[smooth_second]<=channel_level[smooth_second]-128;
   else channel_level[smooth_second]<=channel_target[smooth_second];
   if(smooth_index==7) smooth_active<=0;else smooth_index<=smooth_index+1;
  end
  if(wr) case(paddr)
   4: begin
    run<=pwdata[0];
    if(pwdata[1]) begin released<={VOICES{1'b1}};pending<=0;end
   end
   12: selected<=pwdata[VOICE_BITS-1:0];
   16: cfg_base<=pwdata;
   20: cfg_length<=pwdata;
   24: cfg_velocity<=pwdata[6:0];
   28: begin
    cmd_valid<=1;cmd_voice<=selected;cmd_kind<=pwdata[2:0];
    if(pwdata==1) note_started<=1;
    cmd_step<=cfg_step;cmd_channel<=cfg_channel;cmd_base<=cfg_base;cmd_length<=cfg_length;cmd_velocity<=cfg_velocity;
    cmd_loop_start<=cfg_loop_start;cmd_loop_end<=cfg_loop_end;cmd_attack<=cfg_attack;cmd_release<=cfg_release;
    cmd_lookahead_limit<=cfg_lookahead_limit;
   end
   56: attack_step<=pwdata[15:0];
   60: release_step<=pwdata[15:0];
   64: steal_step<=pwdata[15:0];
   76: master_shift<=pwdata[3:0];
   84: cfg_channel<=pwdata[3:0];
   88: volume_channel<=pwdata[3:0];
   92: channel_target[volume_channel]<=pwdata[15:0];
   100: cfg_step<=pwdata[17:0];
   108: cfg_loop_start<=pwdata[FRAME_BITS-1:0];
   112: cfg_loop_end<=pwdata[FRAME_BITS-1:0];
   116: cfg_attack<=pwdata[15:0];
   120: cfg_release<=pwdata[15:0];
   124: mask_bank<=pwdata[0];
  endcase
  // Capture on every scan/refill cycle. GET/ENV are entered only when the
  // window is valid; speculative values are never consumed. Keep RAM tags
  // out of the DSP input-register clock-enable path.
  if(run && (RAW_OUTPUT ? state==SCAN : (state==SCAN || state==WAIT_READ))) begin
   pcm<={x0[31],x0[31:16],{SAMPLE_FRAC{1'b0}},x0[15],x0[15:0],{SAMPLE_FRAC{1'b0}}};
   lag_xm<=xm;lag_x0<=x0;lag_x1<=x1;lag_x2<=x2;lag_fraction<=voice_fraction;
  end
  // The timer belongs only to an outstanding mailbox transaction. Reset on
  // every other state or ack, without putting the cache-hit/address path on
  // its register enable. A second refill starts at zero on the same ack edge.
  if(state!=WAIT_READ || acknowledge==request) wait_cycles<=0;
  else begin
   wait_cycles<=wait_cycles+1;
   if(wait_cycles==CLOCK_HZ/10) begin timeouts<=timeouts+1;run<=0;end
  end
  if(state==ENV || state==LAG3) begin
   // Compute wrap outside the live cache-hit path. Looped orchestra is
   // unity-rate; keep looping during release until its envelope reaches zero.
   loop_next_position<=voice_position==voice_loop_end-1'b1 ? voice_loop_start : voice_position+1'b1;
   level<=env_limit;voice_gain<=channel_velocity_product[30:8];restarted<=0;
   if(current_released && release_done) begin
    if(current_pending) begin
     restarted<=1;pending[index]<=0;released[index]<=0;
     cache_valid[{index,1'b0}+:2]<=0;fast_release[index]<=0;
    end else active[index]<=0;
   end
  end
  case(state)
   IDLE: begin
    if(!run) begin active<=0;pending<=0;released<=0;cache_valid<=0;fast_release<=0;pedal_release<=0;cmd_valid<=0;end
    else if(cmd_valid) begin
     cmd_valid<=0;
     if(RAW_OUTPUT) begin index<=0;state<=PREFETCH_ENTRY;end
     if(cmd_kind==1) begin
      pedal_release[cmd_voice]<=0;
      if(active[cmd_voice]) begin
       pending[cmd_voice]<=1;released[cmd_voice]<=1;
      end else begin
       active[cmd_voice]<=1;released[cmd_voice]<=0;pending[cmd_voice]<=0;cache_valid[{cmd_voice,1'b0}+:2]<=0;fast_release[cmd_voice]<=0;
       status_valid[cmd_voice]<=1;
      end
     end else begin
      released[cmd_voice]<=1;pending[cmd_voice]<=0;
      pedal_release[cmd_voice]<=cmd_kind==4;
      // Sound-off ramps from the current envelope; never jump its amplitude.
      fast_release[cmd_voice]<=cmd_kind==3;
     end
    end
    // Commands are applied at a frame boundary, without dropping a sample tick.
    if(tick) begin index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;end
   end
   SMOOTH: begin
    // Publish all channel levels before mixing this frame, so voices on the
    // same MIDI channel always receive the same instantaneous CC7 gain.
    if(!run) state<=IDLE;
    else if(!smooth_active || smooth_index==7) state<=RAW_OUTPUT ? SLOT_CAPTURE : SCAN;
   end
   SCAN: begin
    if(!run) begin state<=IDLE;end
    else if(!current_active) begin
     if(index==VOICES-1) state<=FINAL;else begin index<=index+1; if(RAW_OUTPUT) state<=SLOT_CAPTURE;end
    end else if(voice_position>=voice_length) begin
     active[index]<=0;cache_valid[{index,1'b0}+:2]<=0;
     if(current_pending) begin
      active[index]<=1;released[index]<=0;pending[index]<=0;fast_release[index]<=0;
     end
     if(index==VOICES-1) state<=FINAL;else begin index<=index+1;if(RAW_OUTPUT) state<=SLOT_CAPTURE;end
    end else if(RAW_OUTPUT) begin
     if(first_hit && last_hit) state<=voice_fraction==0 ? ENV : GET;
     else begin prefetch_skip<=0;prefetch_first_hit<=first_hit;state<=SCAN_DECIDE;end
    end else if(first_hit && last_hit) state<=voice_fraction==0 ? ENV : GET;
    else begin prefetch_mode<=0;request_addr<=!first_hit ? block_address : last_block;request<=!request;state<=WAIT_READ;end
   end
   WAIT_READ: begin
    if(acknowledge==request) begin
     cache_valid[{index,request_addr[3]}]<=1;
     if(!run) state<=IDLE;
     else if(prefetch_mode) begin
      if(prefetch_due || tick) begin
       index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;
      end else state<=PREFETCH_CAPTURE;
     end
     else if(RAW_OUTPUT) state<=SLOT_READ;
     else if(have_first && have_last) state<=voice_fraction==0 ? ENV : GET;
     else begin
      request_addr<=!have_first ? block_address : last_block;
      request<=!request;
     end
    end
   end
   GET: begin
    lag_a_l<=a_l;lag_a_r<=a_r;lag_b_l<=b_l;lag_b_r<=b_r;
    lag_x0_l<=lag_x0[15:0];lag_x0_r<=lag_x0[31:16];
    lag_c_l<=c_l;lag_c_r<=c_r;state<=LAG_C_MUL;
   end
   LAG_C_MUL: begin
    lag_h_l<=$signed({lag_c_l,{SAMPLE_FRAC{1'b0}}})*lag_t;
    lag_h_r<=$signed({lag_c_r,{SAMPLE_FRAC{1'b0}}})*lag_t;state<=LAG1;
   end
   LAG1: begin lag_h_l<=lag_mid_l*lag_t;lag_h_r<=lag_mid_r*lag_t;state<=LAG2;end
   LAG2: begin lag_h_l<=lag_last_l*lag_t;lag_h_r<=lag_last_r*lag_t;state<=RAW_OUTPUT ? LAG_DIV : LAG3;end
   LAG_DIV: begin
    if(SAMPLE_FRAC==8)begin
     lag_div_product_l<=lag_integer_l*31'sd715827883;
     lag_div_product_r<=lag_integer_r*31'sd715827883;state<=LAG_QUOT;
    end else begin lag_div_l<=lag_integer_l/32'sd6;lag_div_r<=lag_integer_r/32'sd6;state<=LAG3;end
   end
   LAG_QUOT: begin
    lag_div_l<=($signed(lag_div_product_l)>>>32)+(lag_div_product_l[62] ? 32'sd1:32'sd0);
    lag_div_r<=($signed(lag_div_product_r)>>>32)+(lag_div_product_r[62] ? 32'sd1:32'sd0);state<=LAG3;
   end
   LAG3: begin pcm<={lag_result_r[16+SAMPLE_FRAC:0],lag_result_l[16+SAMPLE_FRAC:0]};state<=MUL;end
   ENV: begin
    state<=MUL;
   end
   MUL: begin
    product_left<=envelope_normalize(envelope_mul_l);
    product_right<=envelope_normalize(envelope_mul_r);
    state<=SCALE;
   end
   SCALE: begin
    velocity_left<=product_left*$signed({1'b0,voice_gain});
    velocity_right<=product_right*$signed({1'b0,voice_gain});state<=SUM;
   end
   SUM: begin
    // Divide velocity by128, envelope by65536 and channel gain by32768.
    sum_left<=sum_left+voice_term(velocity_left);sum_right<=sum_right+voice_term(velocity_right);
    // Steal restart was already assigned position0; do not advance that new voice.
    if(index==VOICES-1) state<=FINAL;else begin index<=index+1;state<=RAW_OUTPUT ? SLOT_CAPTURE : SCAN;end
   end
   FINAL: begin
    out_data<={saturate(output_right),saturate(output_left)};
    output_clipped<=output_left>32767 || output_left< -32768 || output_right>32767 || output_right< -32768;
    state<=OUT;
   end
   OUT: begin
    // FINAL latched the complete frame, including gain, before asserting valid.
    // APB gain changes cannot mutate a frame held under FIFO backpressure.
    if(!run || audio_ready) begin
     if(run) begin
      frames<=frames+1;
      if(output_clipped && !RAW_OUTPUT) clips<=clips+1;
     end
     if(RAW_OUTPUT && run) begin index<=0;state<=PREFETCH_ENTRY;end
     else state<=IDLE;
    end
   end
   PREFETCH_ENTRY: begin
    if(!run) state<=IDLE;
    else if(tick) begin index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;end
    else if(cmd_valid) state<=IDLE;
    else state<=PREFETCH_CAPTURE;
   end
   PREFETCH: begin
    if(!run) state<=IDLE;
    else if(tick) begin index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;end
    else if(cmd_valid) state<=IDLE;
    else begin
     prefetch_skip<=!current_active || voice_position>=voice_length || (first_hit && last_hit);
     prefetch_first_hit<=first_hit;state<=PREFETCH_DECIDE;
    end
   end
   PREFETCH_TAG: begin
    if(!run) state<=IDLE;
    else if(tick) begin index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;end
    else if(cmd_valid) state<=IDLE;
    else begin prefetch_skip<=prefetch_slot_skip || (first_hit && last_hit);prefetch_first_hit<=first_hit;state<=PREFETCH_DECIDE;end
   end
   PREFETCH_DECIDE: begin
    if(!run) state<=IDLE;
    else if(tick) begin index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;end
    else if(cmd_valid) state<=IDLE;
    else if(prefetch_skip) begin
     if(index==VOICES-1) state<=IDLE;
     else begin index<=index+1'b1;state<=PREFETCH_CAPTURE;end
    end else if(PREFETCH_GUARD_CYCLES>0 && RAW_OUTPUT && seen_frame_tick &&
                cycles_since_frame_tick>=PREFETCH_START_LIMIT) begin
     // Keep a completed foreground frame available to the common tick. A
     // background refill that cannot finish inside the remaining budget is
     // deferred; any mailbox request already in flight is still drained.
     state<=IDLE;
    end else begin
     prefetch_mode<=1;prefetch_due<=0;request_addr<=prefetch_first_hit ? prefetch_last_addr : prefetch_addr;
     request<=!request;state<=WAIT_READ;
    end
   end
   SLOT_READ: if(!run) state<=IDLE;else state<=SLOT_CAPTURE;
   SLOT_CAPTURE: if(!run) state<=IDLE;else state<=SCAN;
   SCAN_TAG: begin
    if(!run) state<=IDLE;
    else begin prefetch_skip<=first_hit && last_hit;prefetch_first_hit<=first_hit;state<=SCAN_DECIDE;end
   end
   SCAN_DECIDE: begin
    if(!run) state<=IDLE;
    else if(prefetch_skip) state<=voice_fraction==0 ? ENV : GET;
    else begin
     prefetch_mode<=0;request_addr<=prefetch_first_hit ? prefetch_last_addr : prefetch_addr;
     request<=!request;state<=WAIT_READ;
    end
   end
   PREFETCH_CAPTURE: begin
    if(!run) state<=IDLE;
    else if(tick) begin index<=0;sum_left<=0;sum_right<=0;prefetch_mode<=0;prefetch_due<=0;state<=SMOOTH;end
    else if(cmd_valid) state<=IDLE;
    else state<=PREFETCH;
   end
   default: state<=IDLE;
  endcase
 end
end
endmodule
