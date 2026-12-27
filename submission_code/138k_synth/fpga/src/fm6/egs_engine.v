// ---------------------------------------------------------------------------
// egs_engine.v - DX7 YM21290-equivalent envelope generator (EGS).
//
// 96 time-multiplexed envelope state machines (16 voices x 6 operators),
// derived from Dexed msfa/env.cc WITH ACCURATE_ENVELOPE (accurate mode).
// The envelope state updates
// EVERY sample frame: Dexed's N = 64
// block tick is a software blocking artifact, not hardware; updating per
// frame with inc >> 6 keeps segment timing identical but removes the 882 Hz
// amplitude staircase that caused audible attack pops (E.PIANO 1).
// Each frame each op's state machine is
// visited once at its slot, through a 5-stage pipeline (capture sub==2,
// advance params sub==4, inc/jump/factor sub==6, product tree sub==8,
// update/write-back sub==9). Each hop is ~one carry chain.
// The inter-stage registers carry syn_preserve: GowinSynthesis otherwise
// proves them equivalent to the async RAM read and removes them (slot is
// stable within a slot window), recreating a single-cycle 36 ns chain.
//
// FMD2 envelope timebase: MSFA/DX7 reference rates at 44100 frames/s.
// egs_inc_rom supplies unsigned Q20.16 per-frame increments. The maximum
// The qrate63 increment is 917504 and needs 36 bits including the fraction.
// Generated 44.1-kHz increments have zero fractional parts, so the per-slot
// fractional RAM plane is omitted (checked by the build guard).
// Other arithmetic notes:
//   - qrate = min(((rate*41)>>6) + rate_scaling, 63); rate*41 is shift-add.
//   - rising product ((17<<24)-level)>>24 * inc: inferred DSP multiplier.
//     The low 32 bits preserve the original shift-add wrap arithmetic.
//   - targetlevel/inc/rising are recomputed combinationally from (ix, config)
//     at each visit instead of being cached in registers (same values,
//     saves ~6k flip-flops).
//   - env14 = 16384 - (level>>14), saturated to 16383 for level == 0
//     (EngineMkI passes 16384 as uint16; the OP env input is 14-bit and
//     16383 is equally silent: above the 16284 silence threshold).
//
// ACCURATE_ENVELOPE (statics[] / staticcount_, env.cc): a segment whose
// target equals the current level - or the attack segment when its level
// parameter is 0 - holds in place for a measured, rate-dependent time
// instead of advancing immediately. State: scount[96] per-slot frame
// countdown (distributed RAM, max 1764000 frames < 2^22). Hold counts come
// from egs_static_rom.v (MSFA measured44100-Hz table; no run-time mul/div).
// Semantics notes (golden model = tools/gen_egs_vectors.py, bit-matched):
//   - counts load at TRANSITIONS only (key events and segment advances);
//     the combinational advance() recompute every visit must not reload.
//   - next-segment static info (target/count for the segment a transition
//     would enter) is precomputed at sub==8 from the carried config copy.
//   - a key-event visit merges Dexed's init()/keydown() + first getsample(),
//     so a static entry there loads count-1 (the first decrement).
//   - a hold expiring advances ix without an update step that frame
//     (Dexed updates in the same getsample call; <= 1 frame, inaudible).
//   - staticcount decrements are NOT gated by the update region, like
//     Dexed: a static sustain (L3 == level on entry) expires to ix == 4
//     even while the key is still held.
//   - count == 0 (rate 99) is not static at all: normal update path.
//
// Frame timing: frame_start must pulse once per sample frame (960 clocks),
// first pulse after reset marks frame 0. frame_cnt still counts frames
// (debug port) but no longer gates the update. Key events are applied
// per op at that op's next slot
// visit, chained before the update (like Dexed's init/keydown call
// happening between getsample() calls). Key-on implements env.cc init()
// semantics: level=0 + advance(0), i.e. the attack starts immediately;
// key-off implements keydown(false): advance(3) if currently down.
//
// Verilog-2001.
// ---------------------------------------------------------------------------
module egs_engine #(parameter FRAME_GATED=0,
    parameter STATIC_FILE="src/fm6/egs_static_packed.mem") (
    input  wire        clk,
    input  wire        rst_n,
    input wire ce,
    input  wire        frame_start,   // 1-clock pulse at frame boundary

    // config write (per op)
    input  wire        cfg_we,
    input  wire [6:0]  cfg_slot,
    input  wire [27:0] cfg_rates,     // r0[6:0] r1[13:7] r2[20:14] r3[27:21]
    input  wire [27:0] cfg_levels,    // same packing
    input  wire [12:0] cfg_ol,        // outlevel (pre-scaled, see dx7note.cc)
    input  wire [5:0]  cfg_rs,        // rate scaling

    // key event (per voice, applies to all 6 ops)
    input  wire        key_we,
    input  wire [3:0]  key_voice,
    input  wire        key_down,      // 1 = key on, 0 = key off

    // probe read port (combinational)
    input  wire [6:0]  rd_slot,
    output wire signed [31:0] rd_level,
    output wire [2:0]  rd_ix,
    output wire [13:0] rd_env14,

    // env14 of the slot currently being visited (ops_engine integration)
    output wire [13:0] slot_env14,
    // continuous env write-back stream for ops_engine's env_ram:
    // one strobe per slot at sub_cnt == 6, aligned with ops_engine's slots
    // (egs counters follow ops_engine's frame_start with a 1-clock lag,
    // so this lands mid-slot, well before the next frame's env read)
    output wire        env_we,
    output wire [6:0]  env_wslot,
    output wire [13:0] env_wdata,
    output wire [6:0]  dbg_slot_cnt,
    output wire [5:0]  dbg_frame_cnt
);

    // ---- counters -------------------------------------------------------------
    wire step_en = !FRAME_GATED || ce;
    reg [3:0] sub_cnt;    // 0..9
    reg [2:0] op_cnt;     // 0..5  (0 = DX7 op6)
    reg [3:0] voice_cnt;  // 0..15
    reg [5:0] frame_cnt;  // 0..63, tick frame when 0
    // Keep a linear address in a register instead of multiplying the voice
    // counter by six on every state-read path. The counters advance together.
    (* syn_preserve = 1 *) reg [6:0] slot;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sub_cnt   <= 4'd0;
            op_cnt    <= 3'd0;
            voice_cnt <= 4'd0;
            frame_cnt <= 6'd63;  // first frame after reset completes 63->0,
                                 // so every tick frame is uniformly detectable
            slot      <= 7'd0;
        end else if (step_en && frame_start) begin
            sub_cnt   <= 4'd0;
            op_cnt    <= 3'd0;
            voice_cnt <= 4'd0;
            slot      <= 7'd0;
            // do not steal the frame_cnt increment if frame_start lands
            // exactly on the natural frame end
            if (step_en && sub_cnt == 4'd9 && op_cnt == 3'd5 && voice_cnt == 4'd15)
                frame_cnt <= frame_cnt + 6'd1;
        end else if (step_en && sub_cnt == 4'd9) begin
            sub_cnt <= 4'd0;
            slot <= (slot == 7'd95) ? 7'd0 : slot + 7'd1;
            if (op_cnt == 3'd5) begin
                op_cnt <= 3'd0;
                if (voice_cnt == 4'd15) begin
                    voice_cnt <= 4'd0;
                    frame_cnt <= frame_cnt + 6'd1;
                end else begin
                    voice_cnt <= voice_cnt + 4'd1;
                end
            end else begin
                op_cnt <= op_cnt + 3'd1;
            end
        end else if (step_en) begin
            sub_cnt <= sub_cnt + 4'd1;
        end
    end

    assign dbg_slot_cnt  = slot;
    assign dbg_frame_cnt = frame_cnt;
    // Per-frame update: the 64-frame tick gate is gone (header note), every
    // slot visit updates the envelope.
    wire tick_frame = 1'b1;
    reg signed [31:0] lv_c, sum_c;
    reg [2:0]  ix_c;
    reg        active_c;
    reg [21:0] sc_c;
    reg [15:0] frac_c;

    // ---- config RAM ------------------------------------------------------------
    (* syn_ramstyle = "block_ram" *) reg [27:0] rates_q  [0:95];
    (* syn_ramstyle = "block_ram" *) reg [27:0] levels_q [0:95];
    (* syn_ramstyle = "block_ram" *) reg [12:0] ol_q     [0:95];
    (* syn_ramstyle = "block_ram" *) reg [5:0]  rs_q     [0:95];
    reg [27:0] rates_read, levels_read;
    reg [12:0] ol_read;
    reg [5:0] rs_read;

    // Slot advances at sub==9; sub==0/1 provide two clocks of prefetch
    // before the unchanged sub==2 capture. Forward a simultaneous config
    // write so that capture still sees the most recent preceding-clock value.
    always @(posedge clk) begin
        rates_read <= rates_q[slot];
        levels_read <= levels_q[slot];
        ol_read <= ol_q[slot];
        rs_read <= rs_q[slot];
        if (cfg_we && cfg_slot == slot) begin
            rates_read <= cfg_rates;
            levels_read <= cfg_levels;
            ol_read <= cfg_ol;
            rs_read <= cfg_rs;
        end
    end

    always @(posedge clk) begin
        if (cfg_we) begin
            rates_q[cfg_slot]  <= cfg_rates;
            levels_q[cfg_slot] <= cfg_levels;
            ol_q[cfg_slot]     <= cfg_ol;
            rs_q[cfg_slot]     <= cfg_rs;
        end
    end

    // ---- key event pending flags -------------------------------------------------
    reg [95:0] pend_bits;
    reg [15:0] kd_val;     // latched key_down per voice

    wire [95:0] pend_set = key_we ? (96'h3F << (key_voice * 6)) : 96'd0;

    // ---- per-slot state ----------------------------------------------------------
    // RAM has no asynchronous clear: reset only a one-bit valid tag per slot.
    // Production envelope reads are prefetched before sub==2; the unused
    // diagnostic probe has one clock of read latency as well.
    (* syn_ramstyle = "block_ram" *) reg [34:0] state_ram [0:95];
    reg [34:0] state_read, probe_read;
    reg [6:0] probe_slot;
    always @(posedge clk) begin
        state_read <= state_ram[slot];
        probe_read <= state_ram[rd_slot];
        probe_slot <= rd_slot;
        //138C supports WRITE_FIRST, not the inferred READ_FIRST SP mode.
        // No pipeline stage consumes these outputs at sub==9; next-slot
        // prefetch at sub==0/1 still supplies the unchanged sub==2 capture.
        if (rst_n && step_en && sub_cnt == 4'd9) begin
            state_read <= {ix_c, lv_c};
            if (rd_slot == slot) probe_read <= {ix_c, lv_c};
        end
    end
    reg [95:0] state_valid;
    wire [34:0] state_slot = state_valid[slot] ? state_read : 35'd0;
    wire [34:0] state_probe = state_valid[probe_slot] ? probe_read : 35'd0;
    wire signed [31:0] level_slot = state_slot[31:0];
    wire [2:0] ix_slot = state_slot[34:32];
    reg [95:0]        down_bits;
    reg [95:0]        active_bits;

    // Prefetch static-hold counts; 44.1-kHz increments need no fraction plane.
    // Valid tags mask the first visit, without resetting the BSRAM arrays.
    (* syn_ramstyle = "block_ram" *) reg [21:0] scount [0:95];
    
    reg [21:0] scount_read;
    wire [15:0] frac_read=16'd0;
    always @(posedge clk) begin
        scount_read <= scount[slot];
        if (step_en && sub_cnt == 4'd9) begin
            scount_read <= sc_c;
        end
    end

    // ---- scaleoutlevel LUT (msfa env.cc) -----------------------------------------
    function [6:0] scaleout;
        input [6:0] x;
        begin
            if (x >= 7'd20) scaleout = 7'd28 + x;
            else case (x)
                7'd0:  scaleout = 7'd0;  7'd1:  scaleout = 7'd5;
                7'd2:  scaleout = 7'd9;  7'd3:  scaleout = 7'd13;
                7'd4:  scaleout = 7'd17; 7'd5:  scaleout = 7'd20;
                7'd6:  scaleout = 7'd23; 7'd7:  scaleout = 7'd25;
                7'd8:  scaleout = 7'd27; 7'd9:  scaleout = 7'd29;
                7'd10: scaleout = 7'd31; 7'd11: scaleout = 7'd33;
                7'd12: scaleout = 7'd35; 7'd13: scaleout = 7'd37;
                7'd14: scaleout = 7'd39; 7'd15: scaleout = 7'd41;
                7'd16: scaleout = 7'd42; 7'd17: scaleout = 7'd43;
                7'd18: scaleout = 7'd45; 7'd19: scaleout = 7'd46;
                default: scaleout = 7'd0;
            endcase
        end
    endfunction

    // ---- pipelined slot visit (timing: 1 clk stage 1 + 2 clk stage 2) -----------
    // Stage 1 (captured at sub_cnt == 2): slot state after a pending key event.
    //   key-on  = env.cc init(): level=0, advance(0), attack starts
    //   key-off = env.cc keydown(false): advance(3) if currently down
    // Stage 2 (combinational, settles by sub_cnt == 4): tick update with
    //   advance() recomputed from the stage-1 ix + registered config.
    reg signed [31:0] k_lv;
    reg [2:0]  k_ix;
    reg        k_down, k_active, k_pend_clr, k_ev;

    always @* begin
        k_lv       = level_slot;
        k_ix       = ix_slot;
        k_down     = down_bits[slot];
        k_active   = active_bits[slot];
        k_pend_clr = 1'b0;
        k_ev       = 1'b0;
        if (pend_bits[slot]) begin
            k_pend_clr = 1'b1;
            // k_ev: the event actually changes state (key-on always does;
            // a key-off on an already-up voice is a no-op)
            k_ev = kd_val[voice_cnt] || down_bits[slot];
            if (kd_val[voice_cnt]) begin
                k_lv     = 32'sd0;
                k_ix     = 3'd0;
                k_down   = 1'b1;
                k_active = 1'b1;
            end else if (down_bits[slot]) begin
                k_ix   = 3'd3;
                k_down = 1'b0;
            end
        end
    end

    (* syn_preserve = 1 *) reg signed [31:0] s1_lv;
    (* syn_preserve = 1 *) reg [2:0]  s1_ix;
    (* syn_preserve = 1 *) reg        s1_down, s1_active, s1_pend_clr, s1_ev;
    (* syn_preserve = 1 *) reg [27:0] s1_rword, s1_lword;
    (* syn_preserve = 1 *) reg [12:0] s1_ol;
    (* syn_preserve = 1 *) reg [5:0]  s1_rs;
    (* syn_preserve = 1 *) reg [15:0] s1_frac;

    // Data/flags are overwritten before sub9 writeback; reset the validity
    // tags and scheduler instead of routing bank reset to every pipeline bit.
    always @(posedge clk) begin
        if (step_en && sub_cnt == 4'd2) begin
            s1_lv       <= k_lv;
            s1_ix       <= k_ix;
            s1_down     <= k_down;
            s1_active   <= k_active;
            s1_pend_clr <= k_pend_clr;
            s1_ev       <= k_ev;
            s1_rword    <= rates_read;
            s1_lword    <= levels_read;
            s1_ol       <= ol_read;
            s1_rs       <= rs_read;
            s1_frac     <= (k_ev || !k_active) ? 16'd0 : frac_read;
        end
    end

    // ---- hop 1 (register at sub_cnt == 4): advance() params ---------------------
    // part-select mux + scaleout + al32/target + qrate_w  (~one carry chain)
    reg [6:0]  rate_ix, lvl_ix, so;
    reg signed [31:0] al32, target_w;
    reg        rising_w;
    reg [13:0] qrate_w;

    always @* begin
        rate_ix  = s1_rword[s1_ix * 7 +: 7];
        lvl_ix   = s1_lword[s1_ix * 7 +: 7];
        so       = scaleout(lvl_ix);
        // actuallevel = ((scaleout(L)>>1)<<6) + ol - 4256, clamp min 16
        al32     = $signed({1'b0, so[6:1], 6'b0}) + $signed({19'b0, s1_ol})
                   - 32'sd4256;
        if (al32 < 32'sd16) al32 = 32'sd16;
        // qrate = min(((rate*41)>>6) + rs, 63); rate*41 = (r<<5)+(r<<3)+r
        qrate_w  = ((({7'b0, rate_ix} << 5) + ({7'b0, rate_ix} << 3)
                     + {7'b0, rate_ix}) >> 6) + {8'b0, s1_rs};
    end

    // s1 holds from sub 2 to sub 4: register the target and qrate at sub 3 so the
    // part-select/scaleout/adder chain and the level compare are separate hops.
    (* syn_preserve = 1 *) reg signed [31:0] h1_target;
    (* syn_preserve = 1 *) reg [13:0] h1_qrate;
    always @(posedge clk) begin
        if (step_en && sub_cnt == 4'd3) begin
            h1_target <= al32 <<< 16;
            h1_qrate  <= qrate_w;
        end
    end
    always @* begin
        target_w = h1_target;
        rising_w = (h1_target > s1_lv);
    end

    (* syn_preserve = 1 *) reg signed [31:0] s2_target, s2_lv;
    (* syn_preserve = 1 *) reg [13:0] s2_qrate_w;
    (* syn_preserve = 1 *) reg        s2_rising, s2_active, s2_down, s2_pend_clr;
    (* syn_preserve = 1 *) reg        s2_ev;
    (* syn_preserve = 1 *) reg [2:0]  s2_ix;
    // config copy carried forward for the next-segment static eval at hop 3
    (* syn_preserve = 1 *) reg [27:0] s2_rword, s2_lword;
    (* syn_preserve = 1 *) reg [12:0] s2_ol;
    (* syn_preserve = 1 *) reg [5:0]  s2_rs;
    (* syn_preserve = 1 *) reg [15:0] s2_frac;

    // Data/flags are overwritten before sub9 writeback; reset the validity
    // tags and scheduler instead of routing bank reset to every pipeline bit.
    always @(posedge clk) begin
        if (step_en && sub_cnt == 4'd4) begin
            s2_target   <= target_w;
            s2_lv       <= s1_lv;
            s2_qrate_w  <= h1_qrate;
            s2_rising   <= rising_w;
            s2_active   <= s1_active;
            s2_down     <= s1_down;
            s2_pend_clr <= s1_pend_clr;
            s2_ev       <= s1_ev;
            s2_ix       <= s1_ix;
            s2_rword    <= s1_rword;
            s2_lword    <= s1_lword;
            s2_ol       <= s1_ol;
            s2_rs       <= s1_rs;
            s2_frac     <= s1_frac;
        end
    end

    // ---- hop 2 (register at sub_cnt == 6): inc + jump level + factor -------------
    // inc: clamp + 64-entry Q16 ROM + fractional carry; lvj: jump clamp;
    // factor: ((17<<24) - lvj) >> 24. Three short parallel branches.
    reg [5:0]  qrate;
    wire [35:0] inc_q16;
    reg [16:0] frac_sum;
    reg signed [31:0] inc_w, lvj_w;
    reg [4:0]  factor_w;
    egs_inc_rom u_inc_rom (.qrate(qrate), .inc_q16(inc_q16));

    always @* begin
        qrate = (s2_qrate_w > 14'd63) ? 6'd63 : s2_qrate_w[5:0];
        frac_sum = {1'b0, s2_frac} + {1'b0, inc_q16[15:0]};
        inc_w = $signed({12'd0, inc_q16[35:16]})
                + $signed({31'd0, frac_sum[16]});
        // jump target clamp (env.cc order: jump first, factor uses post-jump)
        lvj_w    = (s2_lv < 32'sd112459776) ? 32'sd112459776 : s2_lv;
        factor_w = (32'sd285212672 - lvj_w) >>> 24;   // 17<<24 = 285212672
    end

    (* syn_preserve = 1 *) reg signed [31:0] s3_target, s3_lv, s3_lvj, s3_inc;
    (* syn_preserve = 1 *) reg [4:0]  s3_factor;
    (* syn_preserve = 1 *) reg        s3_rising, s3_active, s3_down, s3_pend_clr;
    (* syn_preserve = 1 *) reg        s3_ev;
    (* syn_preserve = 1 *) reg [2:0]  s3_ix;
    (* syn_preserve = 1 *) reg [27:0] s3_rword, s3_lword;
    (* syn_preserve = 1 *) reg [12:0] s3_ol;
    (* syn_preserve = 1 *) reg [5:0]  s3_rs;
    (* syn_preserve = 1 *) reg [15:0] s3_frac, s3_frac_next;

    // Data/flags are overwritten before sub9 writeback; reset the validity
    // tags and scheduler instead of routing bank reset to every pipeline bit.
    always @(posedge clk) begin
        if (step_en && sub_cnt == 4'd6) begin
            s3_target   <= s2_target;
            s3_lv       <= s2_lv;
            s3_lvj      <= lvj_w;
            s3_inc      <= inc_w;
            s3_factor   <= factor_w;
            s3_rising   <= s2_rising;
            s3_active   <= s2_active;
            s3_down     <= s2_down;
            s3_pend_clr <= s2_pend_clr;
            s3_ev       <= s2_ev;
            s3_ix       <= s2_ix;
            s3_rword    <= s2_rword;
            s3_lword    <= s2_lword;
            s3_ol       <= s2_ol;
            s3_rs       <= s2_rs;
            s3_frac     <= s2_frac;
            s3_frac_next <= frac_sum[15:0];
        end
    end

    // ---- hop 3 (register at sub_cnt == 8): rising product ---------------------
    // Infer a DSP rather than four 32-bit fabric adders. Explicitly make
    // the 5-bit factor positive, then retain the original low-32-bit wrap.
    wire signed [31:0] prod_w = s3_inc * $signed({1'b0, s3_factor});

    // ---- next-segment static-hold eval (ACCURATE_ENVELOPE, for sub==9) -----
    // j = the segment a transition at this visit would ENTER: the key-event
    // target (0 for key-on, 3 for key-off) or simply ix+1. Target level and
    // hold count are computed here so the write-back at sub==9 only muxes.
    wire [2:0] j_w    = s3_pend_clr ? (s3_down ? 3'd0 : 3'd3)
                                    : (s3_ix + 3'd1);
    wire       j_ok   = (j_w < 3'd4);
    wire [1:0] j_idx  = j_ok ? j_w[1:0] : 2'd0;   // keep part-selects in range
    wire [6:0] j_rate = s3_rword[j_idx * 7 +: 7];
    wire [6:0] j_lvl  = s3_lword[j_idx * 7 +: 7];
    wire [6:0] j_so   = scaleout(j_lvl);

    reg signed [31:0] j_al;
    reg        [31:0] j_target_w;
    always @* begin
        j_al = $signed({1'b0, j_so[6:1], 6'b0}) + $signed({19'b0, s3_ol})
               - 32'sd4256;
        if (j_al < 32'sd16) j_al = 32'sd16;
        j_target_w = j_al <<< 16;
    end

    // staticrate = min(rate + rate_scaling, 99)  (raw rate, NOT qrate)
    wire [7:0] j_srate_raw = {1'b0, j_rate} + {2'b00, s3_rs};
    wire [6:0] j_srate = (j_srate_raw > 8'd99) ? 7'd99 : j_srate_raw[6:0];

    // attack-to-zero special case (env.cc: ix==0 && newlevel==0, /20 faster);
    // j_w == 0 only happens on a key-on visit
    wire        j_hold0  = j_ok && (j_w == 3'd0) && (j_lvl == 7'd0);
    wire [21:0] j_count_q;
    egs_static_rom_sync #(.FILE(STATIC_FILE)) u_static_rom (
        .clk(clk),.addr({j_hold0 && (j_srate < 7'd77),j_srate}),.count(j_count_q)
    );
    // s3 is captured at sub6. Its table result is available after sub7,
    // before s4 captures at sub8, including after a stalled clock enable.
    wire [21:0] j_count = j_ok ? j_count_q : 22'd0;

    // s3 is stable from sub6 to sub8, so register the multiplier at sub7.
    // s4 then captures the finished add and its target compare at sub8,
    // leaving only selection and slot write-back in the sub9 cycle.
    (* syn_preserve = 1 *) reg signed [31:0] s3_prod;
    always @(posedge clk)
        if (step_en && sub_cnt == 4'd7)
            s3_prod <= prod_w;
    wire signed [31:0] sum_w = s3_rising ? (s3_lvj + s3_prod) : (s3_lv - s3_inc);
    (* syn_preserve = 1 *) reg signed [31:0] s4_target, s4_lv, s4_sum;
    (* syn_preserve = 1 *) reg        s4_hit;
    (* syn_preserve = 1 *) reg        s4_rising, s4_active, s4_down, s4_pend_clr;
    (* syn_preserve = 1 *) reg        s4_ev, s4_jhold0;
    (* syn_preserve = 1 *) reg [2:0]  s4_ix;
    (* syn_preserve = 1 *) reg [31:0] s4_jtarget;
    (* syn_preserve = 1 *) reg [21:0] s4_jcount;
    (* syn_preserve = 1 *) reg [15:0] s4_frac, s4_frac_next;
    // Decode whether incrementing ix will finish before the final add/compare.
    // This removes the ix increment/comparison from the active-bit data path.
    (* syn_preserve = 1 *) reg s4_next_done;

    // Data/flags are overwritten before sub9 writeback; reset the validity
    // tags and scheduler instead of routing bank reset to every pipeline bit.
    always @(posedge clk) begin
        if (step_en && sub_cnt == 4'd8) begin
            s4_target   <= s3_target;
            s4_lv       <= s3_lv;
            s4_sum      <= sum_w;
            s4_hit      <= s3_rising ? (sum_w >= s3_target) : (sum_w <= s3_target);
            s4_rising   <= s3_rising;
            s4_active   <= s3_active;
            s4_down     <= s3_down;
            s4_pend_clr <= s3_pend_clr;
            s4_ev       <= s3_ev;
            s4_jhold0   <= j_hold0;
            s4_ix       <= s3_ix;
            s4_jtarget  <= j_target_w;
            s4_jcount   <= j_count;
            s4_frac     <= s3_frac;
            s4_frac_next <= s3_frac_next;
            s4_next_done <= s3_ix >= 3'd3 && s3_ix != 3'd7;
        end
    end

    // ---- hop 4 (write back at sub_cnt == 9): final add/sub + compare --------------
    // The current slot's count is not written until sub==9. Snapshot the
    // prefetched word at the unchanged sub==2 pipeline boundary.
    (* syn_preserve = 1 *) reg [21:0] sc_cur;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            sc_cur <= 22'd0;
        else if (step_en && sub_cnt == 4'd2)
            sc_cur <= state_valid[slot] ? scount_read : 22'd0;
    end

    always @* begin
        lv_c     = s4_lv;
        ix_c     = s4_ix;
        active_c = s4_active;
        sc_c     = 22'd0;
        frac_c   = s4_frac;
        sum_c    = s4_sum;

        if (s4_ev) begin
            // key-event visit (post-event state already in s4_*): a static
            // entered segment holds; count-1 because this frame merges
            // Dexed's init()/keydown() with the first getsample() decrement.
            if ((s4_jhold0 || (s4_jtarget == s4_lv)) && (s4_jcount != 22'd0)) begin
                sc_c = s4_jcount - 22'd1;
            end else if (s4_active &&
                         (s4_ix < 3'd3 || (s4_ix < 3'd4 && !s4_down))) begin
                // non-static event visit: same-frame update as before. An
                // advance here does not load the next segment's static count
                // (s4_j* describes the ENTERED segment, not ix+2) - a one
                // frame deferral, matching the golden model.
                lv_c = sum_c;
                frac_c = s4_frac_next;
                if (s4_rising) begin
                    if (s4_hit) begin
                        lv_c = s4_target;
                        ix_c = s4_ix + 3'd1;
                        if (s4_next_done) active_c = 1'b0;
                    end
                end else begin
                    if (s4_hit) begin
                        lv_c = s4_target;
                        ix_c = s4_ix + 3'd1;
                        if (s4_next_done) active_c = 1'b0;
                    end
                end
            end
        end else if (sc_cur != 22'd0) begin
            // static hold frame: level frozen, just count down. NOT gated by
            // s4_active (Dexed decrements staticcount_ unconditionally): a
            // key-off that re-enters segment 3 after the envelope already
            // finished (ix==4, active==0) can legitimately start a hold.
            // Power-on garbage is still inert: 0 (Verilator/Gowin LUT-RAM)
            // fails the !=0 test, x (Icarus) fails the if, and any key-on
            // visit overwrites scount explicitly.
            if (sc_cur == 22'd1) begin
                // hold expires: advance WITHOUT an update step (Dexed updates
                // in the same getsample call; it is deferred one frame)
                ix_c = s4_ix + 3'd1;
                if ((s4_ix < 3'd3) && (s4_jtarget == s4_lv) &&
                    (s4_jcount != 22'd0))
                    sc_c = s4_jcount;    // the next segment is static too
                if (s4_next_done)
                    active_c = 1'b0;
            end else begin
                sc_c = sc_cur - 22'd1;
            end
        end else if (tick_frame && s4_active &&
                     (s4_ix < 3'd3 || (s4_ix < 3'd4 && !s4_down))) begin
            // normal per-frame update; an advance into a static segment
            // loads its hold count (new level == old target)
            lv_c = sum_c;
            frac_c = s4_frac_next;
            if (s4_rising) begin
                if (s4_hit) begin
                    lv_c = s4_target;
                    ix_c = s4_ix + 3'd1;
                    if (s4_next_done) active_c = 1'b0;
                    if ((s4_jtarget == s4_target) && (s4_jcount != 22'd0))
                        sc_c = s4_jcount;
                end
            end else begin
                if (s4_hit) begin
                    lv_c = s4_target;
                    ix_c = s4_ix + 3'd1;
                    if (s4_next_done) active_c = 1'b0;
                    if ((s4_jtarget == s4_target) && (s4_jcount != 22'd0))
                        sc_c = s4_jcount;
                end
            end
        end
    end

    // ---- write-back (one slot visit per frame, at sub_cnt == 9) -----------------
    wire [95:0] pend_clr_mask = ((step_en && sub_cnt == 4'd9) && s4_pend_clr) ?
                                (96'd1 << slot) : 96'd0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pend_bits   <= 96'd0;
            kd_val      <= 16'd0;
            down_bits   <= 96'd0;
            active_bits <= 96'd0;
        end else begin
            pend_bits <= (pend_bits | pend_set) & ~pend_clr_mask;
            if (key_we)
                kd_val[key_voice] <= key_down;
            if (step_en && sub_cnt == 4'd9) begin
                down_bits[slot]   <= s4_down;
                active_bits[slot] <= active_c;
            end
        end
    end

    // Single BSRAM write port, no bulk reset. Every key-on resets its count.
    always @(posedge clk)
        if (step_en && sub_cnt == 4'd9) begin
            scount[slot] <= sc_c;
        end

    always @(posedge clk)
        if (rst_n && step_en && sub_cnt == 4'd9)
            state_ram[slot] <= {ix_c, lv_c};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            state_valid <= 96'd0;
        else if (step_en && sub_cnt == 4'd9)
            state_valid[slot] <= 1'b1;
    end

    // ---- env14 conversion ---------------------------------------------------------
    // env14 = 16384 - (level>>14); level==0 would give 16384 (15 bits) which
    // wraps to 0 in 14 bits -> clamp to 16383 (equally silent, > 16284).
    // level >= 2^28 is beyond the kernel's max gain (msfa keeps going with
    // gain > 1); without this clamp lv[27:14] wraps to 0 and reads as
    // SILENCE (16383) one LSB past full volume. Reachable only via positive
    // AMD offsets on AMS-enabled ops, but that is normal play (e.g. ROM1A
    // TRAIN, lamd=99) -> clamp to full volume instead of wrapping.
    function [13:0] env14_of;
        input signed [31:0] lv;
        begin
            if (lv[31:28] != 4'd0)
                env14_of = 14'd0;
            else if (lv[27:14] == 14'd0)
                env14_of = 14'd16383;
            else
                env14_of = 15'd16384 - {1'b0, lv[27:14]};
        end
    endfunction

    assign rd_level   = state_probe[31:0];
    assign rd_ix      = state_probe[34:32];
    assign rd_env14   = env14_of(state_probe[31:0]);
    assign slot_env14 = env14_of(level_slot);

    // Send the RAW pre-update level, as the original sub==6 output did.
    // s1_lv cannot be reused here: key events can already modify that value.
    // level_slot is stable from sub==2 until its write at sub==9; sampling
    // at sub==2 and converting at sub==4 preserves the value at env_we.
    (* syn_preserve = 1 *) reg signed [31:0] env_level_q;
    (* syn_preserve = 1 *) reg [13:0] env_data_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            env_level_q <= 32'sd0;
            env_data_q  <= 14'd16383;
        end else begin
            if (step_en && sub_cnt == 4'd2)
                env_level_q <= level_slot;
            if (step_en && sub_cnt == 4'd4)
                env_data_q <= env14_of(env_level_q);
        end
    end

    assign env_we     = step_en && (sub_cnt == 4'd6);
    assign env_wslot  = slot;
    assign env_wdata  = env_data_q;

endmodule
