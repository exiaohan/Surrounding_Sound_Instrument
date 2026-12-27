// Four independent 16-voice audio engines (banks), sharing one firmware
// control plane: 64-voice polyphony, MIDI channel c -> group (c-1) & 3.
#ifndef VOICE_CONFIG_H
#define VOICE_CONFIG_H

#include <stdint.h>

#define FW_AUDIO_BANKS 4
#define FW_VOICES_PER_BANK 16
#define FW_VOICES_PER_GROUP 16
#define FW_VOICE_COUNT (FW_AUDIO_BANKS * FW_VOICES_PER_BANK)
#define FW_OPERATOR_COUNT (FW_VOICE_COUNT * 6)
#define FW_VOICE_MASK (FW_VOICE_COUNT - 1)
#define FW_MASTER_GAIN_DEFAULT 128u  // Q0.8, 0.5 (-6.02 dB) post-mix gain
#define FW_POLYPHONY_BUILD_TAG "64V-4B"

// The low register fields remain compatible with a 16-voice engine.
// Bits [17:16] select the engine; in particular they must NOT overlap
// KEY.init[8] or VOICE_CFG.algo[8:4] when the global voice index reaches 16.
static inline uint32_t dx_voice_bank(int voice) {
    return ((uint32_t)voice >> 4 & (FW_AUDIO_BANKS - 1u)) << 16;
}
static inline uint32_t dx_voice_op(int voice, int op) {
    return dx_voice_bank(voice) | (((uint32_t)voice & 15u) << 3) |
           ((uint32_t)op & 7u);
}
static inline uint32_t dx_voice_config(int voice, int algo, int fb_shift) {
    return dx_voice_bank(voice) | ((uint32_t)voice & 15u) |
           (((uint32_t)algo & 31u) << 4) |
           (((uint32_t)fb_shift & 31u) << 9);
}
static inline uint32_t dx_voice_key(int voice, int init, int down) {
    return dx_voice_bank(voice) | (((uint32_t)voice & 15u) << 4) |
           ((uint32_t)(init != 0) << 8) | (uint32_t)(down != 0);
}
static inline uint32_t dx_voice_pan(int voice, int pan) {
    return dx_voice_bank(voice) | (((uint32_t)voice & 15u) << 4) |
           ((uint32_t)pan & 15u);
}

#endif
