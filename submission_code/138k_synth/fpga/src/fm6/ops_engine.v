// ---------------------------------------------------------------------------
// ops_engine.v - DX7 YM21280-equivalent operator engine.
//
// 96 time slots per sample frame (16 voices x 6 operators), processed in
// order voice0(op6..op1) ... voice15(op6..op1). One shared dx7_op_kernel
// pipeline computes one operator per slot; 10 clocks per slot, kernel
// latency is 4 clocks.
//
// Routing/feedback semantics are a bit-exact port of EngineMkI::render():
//   - per-sample bus model with has_contents tracking
//   - feedback: scaled_fb = (y0 + y) >>> (fb_shift + 1), 32-bit wrap add
//   - fb_shift + 2 quirk for algorithms 3, 5, 31 (0-indexed)
//   - silent op (env > 16284): no compute, phase still advances,
//     clears has_contents[outbus] when add == 0
//
// Verilog-2001.
// ---------------------------------------------------------------------------
module ops_engine #(
    parameter FRAME_GATED = 0,
    parameter MODULATION = 0,
    parameter FREQ_FILE = "fpga/src/fm6/frequency_packed.mem",
    parameter SIN_LOG_FILE = "sin_log.mem",
    parameter SIN_EXP_FILE = "sin_exp.mem",
    // Keep legacy single-bank benches bit-identical by default. Parallel
    // formal audio banks use 36 bits so polyphonic sums never wrap at 32.
    parameter SUM_WIDTH = 32,
    // Legacy pan15 leaves 1/8 signal on the left. Production MIDI endpoints
    // require actual hard right while all other pan points remain unchanged.
    parameter PAN_HARD_RIGHT = 0
) (
    input  wire        clk,
    input  wire        rst_n,
    input wire ce,
    input wire signed [31:0] op_logfreq,
    input wire op_fixed, input wire [1:0] op_ams,
    input wire signed [31:0] mod_ratio_pitch, mod_fixed_pitch,
    input wire [24:0] mod_amp1,mod_amp2,mod_amp3,
    input wire peg_cfg_we,input wire [1:0] peg_cfg_stage,
    input wire signed [31:0] peg_cfg_target,input wire [31:0] peg_cfg_inc,
    input wire mod_key_we,mod_key_down,

    // config: per-op parameters
    input  wire        op_we,       // write strobe
    input  wire [3:0]  op_voice,
    input  wire [2:0]  op_op,       // 0 = DX7 op6
    input  wire [23:0] op_freq,     // 24-bit phase increment
    input  wire [13:0] op_env,      // 14-bit log envelope
    input  wire        op_env_we,   // 1 = op_we also writes env_ram (bring-up
                                    // tops); 0 = env comes from egs only (SoC)

    // config: per-voice parameters
    input  wire        vc_we,       // write strobe
    input  wire [3:0]  vc_voice,
    input  wire [4:0]  vc_algo,     // 0..31
    input  wire [4:0]  vc_fb_shift, // 1..7, 16 = feedback off

    // config: per-voice stereo pan
    input  wire        pan_we,      // write strobe
    input  wire [3:0]  pan_voice,
    input  wire [3:0]  pan,         // 0 = hard left .. 8 = center .. 15 = hard right

    input  wire        voice_init,  // key-on: clear phase/fb state of ONE voice
    input  wire [3:0]  init_voice,  // voice cleared by voice_init (was: all 16)

    // EGS envelope write port (from egs_engine; takes priority over op_we's
    // env field when both target the same slot in the same clock)
    input  wire        egs_we,
    input  wire [6:0]  egs_slot,
    input  wire [13:0] egs_env,

    output wire        frame_start, // 1-clock pulse at slot 0 / sub 0
    output reg signed [SUM_WIDTH-1:0] sample_out_l,
    output reg signed [SUM_WIDTH-1:0] sample_out_r,
    output reg         sample_valid // 1-clock strobe at frame end
);

    localparam LEVEL_THRESH = 14'd16284;  // (1<<14) - 100

    wire step_en = !FRAME_GATED || ce;
    // ---- state --------------------------------------------------------------
    // Phase and envelope data use synchronous BSRAM reads prefetched at sub9.
    // Frequency parameters have their own packed BSRAM; legacy freq_ram is
    // optimized away when MODULATION is enabled. Lazy-zero tags preserve
    // immediate Note On without a reset on the memory data itself.
    (* syn_ramstyle = "block_ram" *) reg [23:0] phase_acc [0:95];
    // A pending bit represents the same immediate zero as the original six
    // register writes on Note On. Clear it only when this slot commits.
    // Like the original phase array, these bits are not reset by rst_n.
    reg [95:0] phase_zero_pending;
    (* syn_ramstyle = "distributed_ram" *) reg [23:0] freq_ram  [0:95];
    (* syn_ramstyle = "block_ram" *) reg [13:0] env_ram   [0:95];
    (* syn_ramstyle = "distributed_ram" *) reg [4:0]  algo_ram  [0:15];
    (* syn_ramstyle = "distributed_ram" *) reg [4:0]  fb_ram    [0:15];   // effective fb shift (incl. +2 quirk)

    // per-voice pan (4-bit, reset to 8 = center). Pan law: gains are
    // g_l/g_r in units of 1/16, full scale in both channels at center so
    // the default (all pans = 8) is bit-identical to the old mono sum:
    //   g_l = pan <= 8 ? 16 : (16-pan)*2     (pan 9..15 -> 14..2)
    //   g_r = pan >= 8 ? 16 : pan*2          (pan 0..7  -> 0..14)
    reg [3:0]  pan_ram   [0:15];

    (* syn_ramstyle = "distributed_ram" *) reg signed [31:0] fb_y0 [0:15];
    (* syn_ramstyle = "distributed_ram" *) reg signed [31:0] fb_y [0:15];
    reg [15:0] fb_zero_pending;
    // Routing buses are scratch state for the current voice only. Voices
    // finish consecutively, and op==0 clears their has flags and vout.
    // The first operator of every algorithm has no input bus, so stale
    // scratch values cannot enter the kernel before this clear takes effect.
    reg signed [31:0] bus1, bus2, vout;
    reg has0, has1, has2;

    // ---- counters: 10 clocks x 6 ops x 16 voices = 960/sample ----------------
    reg [3:0] sub_cnt;    // 0..9  clock within slot
    reg [2:0] op_cnt;     // 0..5  (0 = DX7 op6)
    reg [3:0] voice_cnt;  // 0..15
    // Keep the time-multiplexed RAM address registered. Multiplication by
    // six otherwise inserts a DSP and routing delay before every slot read.
    (* syn_preserve = 1 *) reg [6:0] idx;
    // Prefetch the next slot one clock before sub0; no extra audio latency.
    wire [6:0] state_read_addr=step_en&&sub_cnt==9?(idx==95?7'd0:idx+7'd1):idx;
    reg [23:0] phase_read;
    reg [13:0] env_read;
    wire [23:0] phase_value = phase_zero_pending[idx] ? 24'd0 : phase_read;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sub_cnt   <= 4'd0;
            op_cnt    <= 3'd0;
            voice_cnt <= 4'd0;
            idx       <= 7'd0;
        end else if (step_en && sub_cnt == 4'd9) begin
            sub_cnt <= 4'd0;
            idx <= (idx == 7'd95) ? 7'd0 : idx + 7'd1;
            if (op_cnt == 3'd5) begin
                op_cnt    <= 3'd0;
                voice_cnt <= voice_cnt + 4'd1;
            end else begin
                op_cnt <= op_cnt + 3'd1;
            end
        end else if (step_en) begin
            sub_cnt <= sub_cnt + 4'd1;
        end
    end

    // ---- config writes --------------------------------------------------------
    assign frame_start = step_en && (sub_cnt == 4'd0) && (op_cnt == 3'd0) &&
                         (voice_cnt == 4'd0);

    always @(posedge clk) begin
        if (vc_we) begin
            algo_ram[vc_voice] <= vc_algo;
            // fb_shift + 2 quirk for algorithms 3, 5, 31 (0-indexed)
            if (vc_fb_shift >= 5'd16)
                fb_ram[vc_voice] <= 5'd16;
            else if (vc_algo == 5'd3 || vc_algo == 5'd5 || vc_algo == 5'd31)
                fb_ram[vc_voice] <= (vc_fb_shift + 5'd2 > 5'd16) ?
                                    5'd16 : (vc_fb_shift + 5'd2);
            else
                fb_ram[vc_voice] <= vc_fb_shift;
        end
    end

    // freq_ram / env_ram: single write port each (RAM16SDP template).
    // env_ram is written on op_we ONLY when op_env_we is also set: the bring-up
    // tops (min/uart/egs) drive a static envelope via op_env and tie
    // op_env_we=op_we; the SoC ties op_env_we=0 because its envelope comes from
    // the egs_engine write-back stream — letting FREQ_COMMIT clobber env_ram
    // with the hardwired 16383 produced a full-volume one-frame glitch per
    // commit, which the v0.5 perf-layer pitch refresh turned into a 100 Hz
    // buzz on every sounding voice.
    // If a config write collides with an egs write-back, the config write wins
    // and the egs value is refreshed next frame (sub-audio glitch).
    wire [6:0] cfg_addr = op_voice * 6 + op_op;

    always @(posedge clk)
        if (op_we)
            freq_ram[cfg_addr] <= op_freq;

    always @(posedge clk)
        if (op_we && op_env_we)
            env_ram[cfg_addr] <= op_env;
        else if (egs_we)
            env_ram[egs_slot] <= egs_env;

    // ---- algorithm control ROM ------------------------------------------------
    wire [7:0] flags;
    dx7_algo_rom u_algo_rom (
        .algo  (algo_ram[voice_cnt]),
        .op    (op_cnt),
        .flags (flags)
    );

    // ---- slot control ---------------------------------------------------------
    // sub_cnt == 0: compute modulation, present kernel inputs, latch controls
    // sub_cnt == 1: predecode the stable mixing controls
    // sub_cnt == 5: kernel result becomes valid after the clock edge
    // sub_cnt == 6: write back and emit the frame's final sample (unchanged)
    reg        fb_active_r, add_r, silent_r;
    reg [1:0]  outbus_r;

    wire [1:0] inbus  = flags[5:4];
    wire [1:0] outbus = flags[1:0];
    wire       add    = flags[2];
    wire       fb_flag = (flags[7:6] == 2'b11);
    wire       fb_on   = (fb_ram[voice_cnt] < 5'd16);

    // shared async read ports of the RAM16SDP-mapped arrays
    wire [23:0] freq_rd = freq_ram[idx];
    wire [13:0] env_rd  = env_read;
    localparam integer WRITE_SUB = MODULATION ? 7 : 6;
    wire [23:0] effective_frequency;
    wire [1:0] current_ams;
    generate if(MODULATION)begin: modulation
        // One35-bit synchronous parameter RAM replaces the distributed log/mode
        // planes. Prefetch the next slot at sub9 so sub0 timing is unchanged.
        (* syn_ramstyle="block_ram" *) reg [34:0] parameter_ram[0:95];
        reg [34:0] parameter_q;
        wire [6:0] parameter_addr=state_read_addr;
        always @(posedge clk)begin
            if(op_we)parameter_ram[cfg_addr]<={op_ams,op_fixed,op_logfreq};
            parameter_q<=parameter_ram[parameter_addr];
            // Explicit WRITE_FIRST matches the138C memory primitive.
            if(op_we && cfg_addr==parameter_addr)parameter_q<={op_ams,op_fixed,op_logfreq};
        end
        wire signed [31:0] peg_level,peg_updated;
        wire signed [31:0] peg_value=peg_updated;
        dx7_pitch_envelope_pipeline peg(.clk(clk),.resetn(rst_n),
            .tick(step_en&&sub_cnt==0&&op_cnt==0),.voice(voice_cnt),
            .cfg_we(peg_cfg_we),.cfg_stage(peg_cfg_stage),.cfg_target(peg_cfg_target),.cfg_inc(peg_cfg_inc),
            .key_we(mod_key_we),.key_voice(init_voice),.key_down(mod_key_down),
            .level_value(peg_level),.updated_value(peg_updated),.update_valid(),.busy());
        (* syn_preserve=1 *)reg signed [31:0] base_frequency0,pitch0,peg0,pitch1,frequency_q;
        (* syn_preserve=1 *)reg fixed0,first_op0;
        always @(posedge clk)begin
            if(step_en&&sub_cnt==0)begin
                base_frequency0<=parameter_q[31:0];fixed0<=parameter_q[32];first_op0<=op_cnt==0;
                pitch0<=parameter_q[32]?mod_fixed_pitch:mod_ratio_pitch;peg0<=peg_level;
            end
            if(step_en&&sub_cnt==4)pitch1<=pitch0+(fixed0?32'sd0:(first_op0?peg_updated:peg0));
            if(step_en&&sub_cnt==5)frequency_q<=base_frequency0+pitch1;
        end
        dx7_frequency #(.COMPACT(1),.FILE(FREQ_FILE)) frequency(.clk(clk),
            .start(step_en&&sub_cnt==6),.logfreq(frequency_q),.increment(effective_frequency));
        assign current_ams=parameter_q[34:33];
    end else begin: no_modulation
        assign effective_frequency=freq_rd;
        assign current_ams=0;
    end endgenerate
    wire [24:0] amp_coefficient=current_ams==0?25'd0:current_ams==1?mod_amp1:current_ams==2?mod_amp2:mod_amp3;
    reg [38:0] amp_product_q;
    reg [13:0] env_q;
    reg [23:0] phase_q;
    wire [14:0] modulated_env={1'b0,env_q}+(amp_product_q>>24);


    wire        has_in  = (inbus == 2'd1) ? has1 :
                          (inbus == 2'd2) ? has2 : 1'b0;
    wire        bus_used = (inbus != 2'd0) && has_in;
    wire        fb_active = !bus_used && fb_flag && fb_on;

    wire signed [31:0] bus_val = (inbus == 2'd1) ? bus1 :
                                 bus2;
    wire signed [31:0] fb_y0_value = fb_zero_pending[voice_cnt] ? 32'sd0 : fb_y0[voice_cnt];
    wire signed [31:0] fb_y_value = fb_zero_pending[voice_cnt] ? 32'sd0 : fb_y[voice_cnt];
    wire signed [31:0] fb_sum = fb_y0_value + fb_y_value; // wraps
    wire signed [31:0] scaled_fb = fb_sum >>> (fb_ram[voice_cnt] + 5'd1);
    wire signed [31:0] mod_val = bus_used ? bus_val :
                                 fb_active ? scaled_fb : 32'd0;

    // kernel instance (shared across all 96 slots)
    reg  [23:0] k_phase;
    reg  [13:0] k_env;
    wire [31:0] k_out;

    dx7_op_kernel #(
        .SIN_LOG_FILE (SIN_LOG_FILE),
        .SIN_EXP_FILE (SIN_EXP_FILE)
    ) u_kernel (
        .clk   (clk),
        .phase (k_phase),
        .env   (k_env),
        .out   (k_out)
    );

    wire signed [31:0] y = k_out;

    reg signed [SUM_WIDTH-1:0] master_sum_l, master_sum_r;

    // per-voice pan of the finished voice output: (v * gain) >>> 4 computed
    // in 36 bits so the center gain (16) is an exact identity even for
    // full-range wrapped sums. Infer a DSP multiplier to save logic/ALUs.
    wire [3:0] pan_cur = pan_ram[voice_cnt];
    wire [4:0] gain_l  = (PAN_HARD_RIGHT && pan_cur == 4'd15) ? 5'd0 :
                         (pan_cur <= 4'd8) ? 5'd16 :
                         (({1'b0, 4'd15 - pan_cur} + 5'd1) << 1);
    wire [4:0] gain_r  = (pan_cur >= 4'd8) ? 5'd16 :
                         ({1'b0, pan_cur} << 1);

    function signed [SUM_WIDTH-1:0] panmul;
        input [31:0] v;
        input [4:0]  g;
        reg signed [35:0] acc;
        begin
            // Unsigned gain needs a leading zero before signed multiplication.
            // Keep the original 36-bit product wrap before the arithmetic shift.
            acc = $signed(v) * $signed({1'b0, g});
            panmul = acc >>> 4;
        end
    endfunction

    // Controls latch at sub==0; has0 is settled by sub==1 and cannot change
    // again until sub==6. Predecode now so silence/routing/has0 selection
    // does not sit in front of the pan and master-sum arithmetic. Capture
    // BOTH registers from the current combinational condition, not from
    // each other (nonblocking assignments would select the previous slot).
    wire mix_use_y_now = !silent_r && (outbus_r == 2'd0);
    (* syn_preserve = 1 *) reg mix_use_y_r;
    (* syn_preserve = 1 *) reg mix_keep_vout_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mix_use_y_r     <= 1'b0;
            mix_keep_vout_r <= 1'b1;
        end else if (step_en && sub_cnt == 4'd1) begin
            mix_use_y_r     <= mix_use_y_now;
            mix_keep_vout_r <= !mix_use_y_now || (add_r && has0);
        end
    end

    // vout of the current voice AFTER this slot's write-back (comb).
    // Preserve 32-bit wrap arithmetic and the original sub==6 commit;
    // no extra data-pipeline latency is introduced.
    wire signed [31:0] vfinal =
        (mix_keep_vout_r ? vout : 32'sd0) +
        (mix_use_y_r     ? y                : 32'sd0);

    always @(posedge clk) begin
        sample_valid <= 1'b0;

        if (!rst_n) begin
            sample_out_l <= {SUM_WIDTH{1'b0}};
            sample_out_r <= {SUM_WIDTH{1'b0}};
            master_sum_l <= {SUM_WIDTH{1'b0}};
            master_sum_r <= {SUM_WIDTH{1'b0}};
        end else begin

        // ---- slot start ----
        if (step_en && sub_cnt == 4'd0) begin
            if(MODULATION)begin
                phase_q<=phase_value+mod_val[23:0];env_q<=env_rd;
                amp_product_q<=(14'd16383-env_rd)*amp_coefficient;
            end else begin k_phase<=phase_value+mod_val[23:0];k_env<=env_rd;end
            fb_active_r <= fb_active;
            add_r       <= add;
            outbus_r    <= outbus;
            silent_r    <= (env_rd > LEVEL_THRESH);

            // per-sample reset at voice start
            if (op_cnt == 3'd0) begin
                has0 <= 1'b1;
                has1 <= 1'b0;
                has2 <= 1'b0;
                vout <= 32'd0;
                if (voice_cnt == 4'd0) begin
                    master_sum_l <= {SUM_WIDTH{1'b0}};
                    master_sum_r <= {SUM_WIDTH{1'b0}};
                end
            end
        end

        if(MODULATION && step_en && sub_cnt==1)begin
            k_phase<=phase_q;
            k_env<=modulated_env>16383?14'd16383:modulated_env[13:0];
        end

        // ---- write-back ----
        if (step_en && sub_cnt == WRITE_SUB) begin
            if (!silent_r) begin
                case (outbus_r)
                    2'd0: begin
                        vout <= (add_r && has0) ?
                                           vout + y : y;
                        has0 <= 1'b1;
                    end
                    2'd1: begin
                        bus1 <= (add_r && has1) ?
                                           bus1 + y : y;
                        has1 <= 1'b1;
                    end
                    2'd2: begin
                        bus2 <= (add_r && has2) ?
                                           bus2 + y : y;
                        has2 <= 1'b1;
                    end
                    default: ;
                endcase
            end else if (!add_r) begin
                case (outbus_r)
                    2'd0: has0 <= 1'b0;
                    2'd1: has1 <= 1'b0;
                    2'd2: has2 <= 1'b0;
                    default: ;
                endcase
            end

            // voice finished: fold the panned voice into the stereo sums
            if (op_cnt == 3'd5) begin
                if (voice_cnt == 4'd15) begin
                    sample_out_l <= master_sum_l + panmul(vfinal, gain_l);
                    sample_out_r <= master_sum_r + panmul(vfinal, gain_r);
                    sample_valid <= 1'b1;
                end else begin
                    master_sum_l <= master_sum_l + panmul(vfinal, gain_l);
                    master_sum_r <= master_sum_r + panmul(vfinal, gain_r);
                end
            end
        end
        end
    end

    // One asynchronous read and one synchronous write map the phase data to
    // distributed RAM. Only the 96 lazy-zero flags need parallel Note On clear.
    // Preserve logical sub7 phase-init ordering, write the pipelined frequency
    // result at sub9. A Note On after sub7 must remain pending for next frame.
    wire phase_tag_commit=step_en&&sub_cnt==WRITE_SUB;
    wire phase_commit=step_en&&sub_cnt==(MODULATION?9:WRITE_SUB);
    reg [23:0] phase_base7;reg phase_skip7;
    always @(posedge clk)if(MODULATION&&phase_tag_commit)begin
        phase_base7<=phase_value;phase_skip7<=voice_init&&init_voice==voice_cnt;
    end
    wire [23:0] phase_next=(MODULATION?phase_base7:phase_value)+effective_frequency;
    always @(posedge clk) begin
        if (phase_commit && !(MODULATION?phase_skip7:(voice_init && init_voice == voice_cnt)))
            phase_acc[idx] <= phase_next;
    end
    // Synchronous RAM reads with explicit WRITE_FIRST bypass. Lazy-zero tags
    // keep Note On immediate even when a RAM prefetch is already in flight.
    always @(posedge clk)begin
        phase_read<=phase_acc[state_read_addr];
        if(phase_commit && !(MODULATION?phase_skip7:(voice_init && init_voice==voice_cnt)) && idx==state_read_addr)
            phase_read<=phase_next;
        env_read<=env_ram[state_read_addr];
        if(op_we && op_env_we && cfg_addr==state_read_addr)env_read<=op_env;
        else if(!(op_we && op_env_we) && egs_we && egs_slot==state_read_addr)env_read<=egs_env;
    end
    genvar gp;
    generate
        for (gp = 0; gp < 96; gp = gp + 1) begin : g_phase
            always @(posedge clk) begin
                if (voice_init && init_voice == (gp / 6))
                    phase_zero_pending[gp] <= 1'b1;
                else if (phase_tag_commit && idx == gp[6:0])
                    phase_zero_pending[gp] <= 1'b0;
            end
        end
    endgenerate

    // The two feedback planes each have one write port. Note On invalidates
    // their logical contents immediately, without parallel RAM data writes.
    wire fb_commit = step_en && sub_cnt == WRITE_SUB && !silent_r && fb_active_r;
    always @(posedge clk) begin
        if (fb_commit && !(voice_init && init_voice == voice_cnt)) begin
            fb_y0[voice_cnt] <= fb_y_value;
            fb_y[voice_cnt] <= y;
        end
    end
    genvar gv;
    generate
        for (gv = 0; gv < 16; gv = gv + 1) begin : g_fb
            always @(posedge clk) begin
                if (voice_init && gv[3:0] == init_voice)
                    fb_zero_pending[gv] <= 1'b1;
                else if (fb_commit && voice_cnt == gv[3:0])
                    fb_zero_pending[gv] <= 1'b0;
            end
        end
    endgenerate

    // ---- pan RAM: per-voice, reset to 8 (center) ------------------------------
    genvar gn;
    generate
        for (gn = 0; gn < 16; gn = gn + 1) begin : g_pan
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    pan_ram[gn] <= 4'd8;
                else if (pan_we && pan_voice == gn[3:0])
                    pan_ram[gn] <= pan;
            end
        end
    endgenerate

endmodule
