// ---------------------------------------------------------------------------
// patch.c - DX7 128B packed voice -> engine registers.
//
// Integer port of the msfa golden model (Dexed):
//   dx7note.cc  osc_freq / ScaleVelocity / ScaleRate / ScaleCurve / ScaleLevel
//   env.cc      scaleoutlevel (levellut)
//   freqlut.cc  logfreq(Q24, 1.0 = octave) -> phase increment; the generated
//               frequency table uses the actual fs from clock_config.h.
//
// op mapping: DX7 packed block i -> MMIO op i directly (no reversal).
// Packed block 0 is DX7 op6, which is msfa op index 0, and the ops_engine
// MMIO op index follows msfa indexing (verified against Dexed fm_core).
//
// No hardware multiply on rv32i: all multiplies are libgcc soft calls,
// including two int64 multiplies (detune term, freqlut interpolation).
// Control plane only, a few dozen extra cycles per op do not matter.
// ---------------------------------------------------------------------------
#include "patch.h"
#include "mod_tables.h"
#if defined(__CC_ARM)
#define FM_WEAK __weak
#else
#define FM_WEAK __attribute__((weak))
#endif
#include "flash25.h"             // fw_bg_poll() weak hook (no-op in host tests)

// Optional boot trace hook: main.c overrides this on the FPGA; host tests
// keep the silent weak definition.
FM_WEAK void fw_trace(char c) { (void)c; }

// The shared 4KB bank buffer lives here (linked by every target that links
// patch.c): boot bank cache, SysEx edit buffer, CH32 upload region 3.
// (flash25.c is host-test-only since the 25Q chip was removed from the board.)
uint8_t g_bank_ram[FLASH25_BANK_SIZE];

// ---- unpacked per-voice storage --------------------------------------------
// Only the fields the engine needs are kept; one independent cache per voice.
typedef struct {
    uint8_t rates[4], levels[4];
    uint8_t bp, ld, rd, lc, rc;        // key level scaling
    uint8_t krs, detune, kvs, ol;
    uint8_t ams;                        // amp mod sensitivity 0..3 (tremolo gate)
    uint8_t mode, coarse, fine;
} op_params_t;

typedef struct {
    op_params_t op[6];
    uint8_t algo, fb;
    uint8_t lfs, lpmd, lamd;             // LFO speed / pitch / amp depth (0..99)
    uint8_t pms;                         // LFO pitch mod sensitivity 0..7
    uint8_t trns;                        // per-voice transpose, 24 = neutral
} voice_patch_t;

/* One patch per16-voice bank, not64 identical copies. Dynamic note/velocity
   state remains per voice. This also makes room for complete DX7 parameters. */
static voice_patch_t g_patch[FW_AUDIO_BANKS];

// ---- per-voice dynamic state (performance layer) ----------------------------
static uint8_t  v_note[FW_VOICE_COUNT] = {0};
static uint8_t  v_vel[FW_VOICE_COUNT]  = {0};
static int32_t  g_pitch_off[FW_VOICE_COUNT]; // Q24 logfreq (bend + vibrato)
static int16_t  g_ol_off[FW_VOICE_COUNT];    // optional manual OL offset, not MIDI CC7
static int16_t  g_amd_off[FW_VOICE_COUNT];   // OL units (LFO, AMS-gated)
static int8_t   g_tune_pc[12];           // microtuning, cents per pitch class

// pack4(v0,v1,v2,v3) = {v3,v2,v1,v0}, 7 bits each
#define PACK4(a, b, c, d) \
    (((uint32_t)(d) << 21) | ((uint32_t)(c) << 14) | \
     ((uint32_t)(b) << 7) | (uint32_t)(a))

// ---- constant tables from msfa (integer, exact) -----------------------------
static const int32_t coarsemul[32] = {
    -16777216, 0, 16777216, 26591258, 33554432, 38955489, 43368474, 47099600,
    50331648, 53182516, 55732705, 58039632, 60145690, 62083076, 63876816,
    65546747, 67108864, 68576247, 69959732, 71268397, 72509921, 73690858,
    74816848, 75892776, 76922906, 77910978, 78860292, 79773775, 80654032,
    81503396, 82323963, 83117622
};

static const uint8_t velocity_data[64] = {
    0, 70, 86, 97, 106, 114, 121, 126, 132, 138, 142, 148, 152, 156, 160, 163,
    166, 170, 173, 174, 178, 181, 184, 186, 189, 190, 194, 196, 198, 200, 202,
    205, 206, 209, 211, 214, 216, 218, 220, 222, 224, 225, 227, 229, 230, 232,
    233, 235, 237, 238, 240, 241, 242, 243, 244, 246, 246, 248, 249, 250, 251,
    252, 253, 254
};

static const uint8_t exp_scale_data[33] = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 14, 16, 19, 23, 27, 33, 39, 47, 56, 66,
    80, 94, 110, 126, 142, 158, 174, 190, 206, 222, 238, 250
};

static const uint8_t levellut[20] = {
    0, 5, 9, 13, 17, 20, 23, 25, 27, 29, 31, 33, 35, 37, 39, 41, 42, 43, 45, 46
};

// ---- envelope scaling (dx7note.cc / env.cc) ----------------------------------
static int scaleoutlevel(int ol) { return ol >= 20 ? 28 + ol : levellut[ol]; }

static int scale_curve(int group, int depth, int curve) {
    int scale;
    if (curve == 0 || curve == 3) {                  // linear
        scale = (group * depth * 329) >> 12;
    } else {                                         // exponential
        int raw = exp_scale_data[group > 32 ? 32 : group];
        scale = (raw * depth * 329) >> 15;
    }
    return curve < 2 ? -scale : scale;
}

static int scale_level(int note, int bp, int ld, int rd, int lc, int rc) {
    int offset = note - bp - 17;
    if (offset >= 0)
        return scale_curve((offset + 1) / 3, rd, rc);
    return scale_curve(-(offset - 1) / 3, ld, lc);
}

static int scale_velocity(int vel, int sens) {
    if (vel < 0) vel = 0;
    if (vel > 127) vel = 127;
    int vel_value = velocity_data[vel >> 1] - 239;
    // This value can be negative; multiplication is defined where a signed
    // left shift is not. All MIDI sens/velocity values keep it within int32.
    return ((sens * vel_value + 7) >> 3) * 16;
}

static int scale_rate(int note, int sens) {
    int x = note / 3 - 7;
    if (x < 0) x = 0;
    if (x > 31) x = 31;
    return (sens * x) >> 3;
}

// Per-voice transpose (packed byte 117, 24 = neutral, +-semitones) shifts
// the effective note for ratio-mode freq, key level scaling and rate
// scaling - the real DX7 applies it at key-on (msfa/Dexed ignore it).
static int eff_note(int voice, int note) {
    return note + (int)g_patch[(voice & FW_VOICE_MASK) / FW_VOICES_PER_BANK].trns - 24;
}

// 13-bit outlevel + 6-bit rate scaling for one op
static void op_ol_rs(const op_params_t *o, int note, int vel,
                     int *ol_out, int *rs_out) {
    int out = scaleoutlevel(o->ol);
    out += scale_level(note, o->bp, o->ld, o->rd, o->lc, o->rc);
    if (out > 127) out = 127;
    out *= 32; // key scaling may make out negative before the final clamp
    out += scale_velocity(vel, o->kvs);
    if (out < 0) out = 0;
    *ol_out = out;
    *rs_out = scale_rate(note, o->krs);
}

// cents (1/100 semitone) -> Q24 logfreq: 1398101/100 = 13981.01
static int32_t tuning_off(int note) {
    return (int32_t)g_tune_pc[note % 12] * 13981;
}

// ---- frequency (dx7note.cc osc_freq) ------------------------------------------
// midinote_to_logfreq: standard tuning (tuning.cc), base = 50857777,
// step = (1<<24)/12 = 1398101 (integer, exact port).
static int32_t osc_logfreq(int note, const op_params_t *o) {
    int32_t logfreq;
    if (o->mode == 0) {                              // ratio
        logfreq = 50857777 + 1398101 * note;
        if (o->detune != 7) {
            // 0.0209*exp(-0.396*x)/7 * logfreq * (detune-7), x = logfreq/2^24;
            // coefficient from detune_lut (Q24, x step 1/16) + interpolation
            int ix = (int)((uint32_t)logfreq >> 20);
            if (ix > 255) ix = 255;
            int32_t g0 = detune_lut[ix], g1 = detune_lut[ix + 1];
            int32_t g = g0 + (int32_t)(((int64_t)(g1 - g0) *
                                        (logfreq & 0xFFFFF)) >> 20);
            logfreq += (int32_t)(((int64_t)g * logfreq * (o->detune - 7)) >> 24);
        }
        logfreq += coarsemul[o->coarse & 31];
        if (o->fine)
            logfreq += fine_lut[o->fine > 99 ? 99 : o->fine];
    } else {                                         // fixed
        logfreq = (4458616 * ((o->coarse & 3) * 100 + o->fine)) >> 3;
        if (o->detune > 7)
            logfreq += 13457 * (o->detune - 7);
    }
    return logfreq;
}

// ---- unpack + register programming ---------------------------------------------
// Packed 17B op block (Yamaha spec, patch_file.c:194-217):
// R1..R4 L1..L4 BP LD RD (LC|RC<<2) (KRS|DETUNE<<3) (AMS|KVS<<2) OL
// (MODE|COARSE<<1) FINE
static void unpack_op(op_params_t *o, const uint8_t *p) {
    for (int i = 0; i < 4; i++) {
        o->rates[i] = p[i] & 0x7F;
        o->levels[i] = p[4 + i] & 0x7F;
    }
    o->bp = p[8]; o->ld = p[9]; o->rd = p[10];
    o->lc = p[11] & 3; o->rc = p[11] >> 2;
    o->krs = p[12] & 7; o->detune = p[12] >> 3;
    o->ams = p[13] & 3; o->kvs = p[13] >> 2;
    o->ol = p[14] & 0x7F;
    o->mode = p[15] & 1; o->coarse = p[15] >> 1;
    o->fine = p[16];
}

// EGS_COMMIT latches rates/levels/ol/rs together (dx7_soc_top.v), so all
// four stores precede every commit. The per-voice OL offset (performance
// layer: tremolo, optional manual offset) is folded in here; ol is clamped to the
// 13-bit register range.
// Per-op AMS sensitivity (msfa dx7note.cc ampmodsenstab, 8-bit fraction):
// the LFO tremolo (AMD) reaches only ops whose AMS field is nonzero -
// applying it to every op muted e.g. ROM1A SYN-LEAD 1 (lamd=99, AMS=0 on all
// six ops) to near-silence at negative LFO phases, and pushed EG targets past
// the 2^28 env14 wrap point at positive phases.
static const uint8_t ams_sens[4] = { 0, 66, 109, 255 };

static void write_eg(int voice, int op, const op_params_t *o, int note, int vel) {
    int ol, rs;
    note = eff_note(voice, note);                // per-voice transpose
    op_ol_rs(o, note, vel, &ol, &rs);
    ol += g_ol_off[voice & FW_VOICE_MASK];
    if (o->ams)
        ol += (g_amd_off[voice & FW_VOICE_MASK] * ams_sens[o->ams]) >> 8;
    if (ol < 0) ol = 0;
    if (ol > 8191) ol = 8191;
    dx7_reg_write(DX_RATES,  PACK4(o->rates[0], o->rates[1],
                                   o->rates[2], o->rates[3]));
    dx7_reg_write(DX_LEVELS, PACK4(o->levels[0], o->levels[1],
                                   o->levels[2], o->levels[3]));
    dx7_reg_write(DX_OLRS, ((uint32_t)rs << 13) | (uint32_t)ol);
    dx7_reg_write(DX_EGS_COMMIT, dx_voice_op(voice, op));
}

// logfreq for (voice, op) at the voice's cached note + live offsets:
// per-voice transpose + microtuning (per note) + pitch offset (bend +
// vibrato, per voice). Fixed-frequency ops ignore note and transpose.
static int32_t live_logfreq(int voice, int op) {
    voice &= FW_VOICE_MASK;
    voice_patch_t *vp = &g_patch[voice / FW_VOICES_PER_BANK];
    int n = eff_note(voice, v_note[voice]);
    return osc_logfreq(n, &vp->op[op]) + (vp->op[op].mode ? 0 : tuning_off(n)) + g_pitch_off[voice];
}

static void write_freq(int voice, int op) {
    const op_params_t *o = &g_patch[(voice & FW_VOICE_MASK) / FW_VOICES_PER_BANK].op[op];
    dx7_reg_write(DX_FREQ_VAL, (uint32_t)live_logfreq(voice, op));
    dx7_reg_write(DX_FREQ_COMMIT, dx_voice_op(voice, op) |
                  ((uint32_t)o->mode << 18) | ((uint32_t)o->ams << 19));
}

// Programming one voice takes ~0.5 ms of soft-multiply math on the picorv32,
// far longer than the 87 us byte time at 115200 baud. The UART RX buffer is
// 16 bytes deep and the main loop is the only RX pump, so every per-op loop
// below calls fw_bg_poll() (main.c: drain both UARTs into the RX ring) to
// keep burst bytes from being dropped while a note-on/program-change is
// being programmed. In host tests the hook is flash25.c's weak no-op.
// Force a voice to a clean, silent slate before (re)programming it:
// zero the per-op EG registers (rates/levels/OLRS, committed per op), then
// bounce the key. The key-on init clears the ops phase/feedback state and
// restarts the envelope at level 0 onto the zeroed (silent) targets, so the
// bounce itself is inaudible; the key-off parks the EG in release.
// Reprogramming a live voice straight onto a new algo/feedback left the
// engine free-running on stale phase/fb/envelope state - on the board,
// switching to rom1a presets 13..20 made voices self-oscillate (spontaneous
// noise) and answer later notes with garbage.
static void voice_clear(int voice) {
    voice &= FW_VOICE_MASK;
    for (int op = 0; op < 6; op++) {
        dx7_reg_write(DX_RATES, 0);
        dx7_reg_write(DX_LEVELS, 0);
        dx7_reg_write(DX_OLRS, 0);
        dx7_reg_write(DX_EGS_COMMIT, dx_voice_op(voice, op));
        fw_trace('w');                 // MMIO writes completed
        fw_bg_poll();
        fw_trace('p');                 // UART background poll completed
    }
    dx7_reg_write(DX_KEY, dx_voice_key(voice, 1, 1) | (1u << 9));
    dx7_reg_write(DX_KEY, dx_voice_key(voice, 0, 0));
    fw_trace('k');                     // key reset completed
}

static unsigned parameter99(unsigned value) { return value > 99 ? 99 : value; }
static void load_modulation(int voice, const uint8_t *p) {
    unsigned a, delay, d1, d2, flags, i;
    dx7_reg_write(DX_MOD_BANK, (unsigned)voice / FW_VOICES_PER_BANK);
    for(i=0;i<4;i++) {
        dx7_reg_write(DX_PEG_STAGE, i);
        dx7_reg_write(DX_PEG_TARGET, (uint32_t)((int32_t)fm_peg_level[parameter99(p[106+i])] * 524288));
        dx7_reg_write(DX_PEG_INC, fm_peg_rate[parameter99(p[102+i])] * FM_PEG_UNIT);
    }
    dx7_reg_write(DX_LFO_DELTA, fm_lfo_delta[parameter99(p[112])]);
    delay=parameter99(p[113]);a=99-delay;
    if(a==99) d1=d2=0xffffffffu;
    else {
        a=(16+(a&15)) << (1+(a>>4));d1=FM_LFO_DELAY_UNIT*a;
        a&=0xff80;if(a<128)a=128;d2=FM_LFO_DELAY_UNIT*a;
    }
    dx7_reg_write(DX_LFO_DELAY1,d1);dx7_reg_write(DX_LFO_DELAY2,d2);
    flags=((parameter99(p[114])*165u)>>6) | (((parameter99(p[115])*165u)>>6)<<8) |
          ((uint32_t)((p[116]>>4)&7)<<16) | ((uint32_t)((p[116]>>1)&7)<<19) |
          ((uint32_t)(p[116]&1)<<22) | ((uint32_t)((p[111]>>3)&1)<<23);
    dx7_reg_write(DX_LFO_FLAGS,flags);
}

void patch_load_voice(int voice, const uint8_t packed[128]) {
    voice_patch_t *vp = &g_patch[(voice & FW_VOICE_MASK) / FW_VOICES_PER_BANK];
    fw_trace('c');                     // voice_clear starts
    if((voice & 15)==0)load_modulation(voice,packed);
    voice_clear(voice);                              // silence + state reset
    for (int i = 0; i < 6; i++)
        unpack_op(&vp->op[i], packed + i * 17);      // block i -> op i
    fw_trace('u');                     // unpack completed
    vp->algo = packed[110] & 31;
    vp->fb = packed[111] & 7;
    vp->lfs  = packed[112] > 99 ? 99 : packed[112];
    vp->lpmd = packed[114] > 99 ? 99 : packed[114];
    vp->lamd = packed[115] > 99 ? 99 : packed[115];
    vp->pms  = (packed[116] >> 4) & 7;
    vp->trns = packed[117];
    int fb_shift = vp->fb ? 8 - vp->fb : 16;
    dx7_reg_write(DX_VC, dx_voice_config(voice, vp->algo, fb_shift));
    fw_trace('v');                     // voice config write completed
    // The voice was just silenced/reset by voice_clear(); the rewrite below
    // still uses the cached note/vel so the registers hold the real OL/RS of
    // the note the voice was playing (a held note stays muted until its next
    // key-on; resetting the cache to 69/100 historically made the next perf
    // refresh jump it to A4 and corrupt its level).
    int n = v_note[voice & FW_VOICE_MASK], v = v_vel[voice & FW_VOICE_MASK];
    for (int op = 0; op < 6; op++) {
        write_eg(voice, op, &vp->op[op], n, v);
        write_freq(voice, op); /* Initialize phase increments before RUN, including idle voices. */
        fw_trace('e');                 // envelope write completed
        fw_bg_poll();
        fw_trace('p');                 // UART background poll completed
    }
}

void patch_note_on(int voice, int note, int vel) {
    voice_patch_t *vp = &g_patch[(voice & FW_VOICE_MASK) / FW_VOICES_PER_BANK];
    voice &= FW_VOICE_MASK;
    v_note[voice] = (uint8_t)note;
    v_vel[voice]  = (uint8_t)vel;
    for (int op = 0; op < 6; op++) {
        write_eg(voice, op, &vp->op[op], note, vel);
        write_freq(voice, op);
        fw_bg_poll();
    }
}

// ---- performance layer --------------------------------------------------------
void patch_set_pitch_off(int voice, int32_t off) { g_pitch_off[voice & FW_VOICE_MASK] = off; }
void patch_set_ol_off(int voice, int16_t off)    { g_ol_off[voice & FW_VOICE_MASK] = off; }
void patch_set_amd_off(int voice, int16_t off)   { g_amd_off[voice & FW_VOICE_MASK] = off; }

void patch_refresh_pitch(int voice) {
    voice &= FW_VOICE_MASK;
    for (int op = 0; op < 6; op++) {
        write_freq(voice, op);
        fw_bg_poll();
    }
}

void patch_refresh_amp(int voice) {
    voice &= FW_VOICE_MASK;
    voice_patch_t *vp = &g_patch[voice / FW_VOICES_PER_BANK];
    for (int op = 0; op < 6; op++) {
        write_eg(voice, op, &vp->op[op], v_note[voice], v_vel[voice]);
        fw_bg_poll();
    }
}

void patch_lfo_params(int voice, uint8_t *speed, uint8_t *pmd, uint8_t *amd,
                      uint8_t *pms) {
    voice_patch_t *vp = &g_patch[(voice & FW_VOICE_MASK) / FW_VOICES_PER_BANK];
    *speed = vp->lfs; *pmd = vp->lpmd; *amd = vp->lamd; *pms = vp->pms;
}

void patch_set_tuning(const int8_t cents_pc[12]) {
    for (int i = 0; i < 12; i++) g_tune_pc[i] = cents_pc[i];
}
