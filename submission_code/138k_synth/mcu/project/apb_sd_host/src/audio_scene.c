#include "audio_scene.h"

enum {
    SCENE_ID = 0x00U,
    SCENE_CAP = 0x04U,
    SCENE_MASTER = 0x08U,
    SCENE_MUTE = 0x0cU,
    SCENE_PRESET = 0x10U,
    SCENE_BASS_ALPHA = 0x14U,
    SCENE_BASS_CTRL = 0x18U,
    SCENE_FRONT_MODE = 0x1cU,
    SCENE_STATUS = 0x20U,
    SCENE_CLEAR = 0x24U,
    SCENE_FRAME_COUNT = 0x28U
};

#define SCENE_REG(base, offset) ((base)[(offset) / sizeof(uint32_t)])
#define SCENE_ID_VALUE 0x53434e31UL
#define SCENE_CAP_VALUE 0x0000007fUL

int audio_scene_init(volatile uint32_t *base) {
    if (base == 0) return -1;
    return (SCENE_REG(base, SCENE_ID) == SCENE_ID_VALUE &&
            SCENE_REG(base, SCENE_CAP) == SCENE_CAP_VALUE) ? 0 : -1;
}

int audio_scene_set_master(volatile uint32_t *base, uint16_t target_q15) {
    if (base == 0 || target_q15 > AUDIO_SCENE_MASTER_MAX_Q15) return -1;
    SCENE_REG(base, SCENE_MASTER) = target_q15;
    return 0;
}

int audio_scene_set_mute(volatile uint32_t *base, int mute) {
    if (base == 0 || (mute != 0 && mute != 1)) return -1;
    SCENE_REG(base, SCENE_MUTE) = (uint32_t)mute;
    return 0;
}

int audio_scene_set_boot_preset(volatile uint32_t *base, unsigned preset) {
    if (base == 0 || preset >= AUDIO_SCENE_PRESET_COUNT) return -1;
    SCENE_REG(base, SCENE_PRESET) = preset;
    return 0;
}

int audio_scene_set_bass(volatile uint32_t *base, int bypass, uint16_t alpha_q15) {
    if (base == 0 || (bypass != 0 && bypass != 1) ||
        alpha_q15 > AUDIO_SCENE_MASTER_MAX_Q15) return -1;
    SCENE_REG(base, SCENE_BASS_ALPHA) = alpha_q15;
    SCENE_REG(base, SCENE_BASS_CTRL) = (uint32_t)bypass;
    return 0;
}

int audio_scene_set_front_mode(volatile uint32_t *base, unsigned mode) {
    if (base == 0 || mode >= AUDIO_SCENE_FRONT_MODE_COUNT) return -1;
    SCENE_REG(base, SCENE_FRONT_MODE) = mode;
    return 0;
}

uint32_t audio_scene_status(volatile uint32_t *base) {
    return base == 0 ? 0xffffffffUL : SCENE_REG(base, SCENE_STATUS);
}

uint32_t audio_scene_frame_count(volatile uint32_t *base) {
    return base == 0 ? 0xffffffffUL : SCENE_REG(base, SCENE_FRAME_COUNT);
}

void audio_scene_clear_errors(volatile uint32_t *base, uint32_t mask) {
    if (base == 0) return;
    SCENE_REG(base, SCENE_CLEAR) = mask & 3U;
}
