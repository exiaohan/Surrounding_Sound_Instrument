#ifndef AUDIO_SCENE_H
#define AUDIO_SCENE_H

#include <stdint.h>

/* Independent SCN1 control block. The system APB base is supplied by caller. */
enum {
    AUDIO_SCENE_MASTER_MAX_Q15 = 32768U,
    AUDIO_SCENE_PRESET_COUNT = 3U,
    AUDIO_SCENE_DEFAULT_PRESET = 2U,
    AUDIO_SCENE_FRONT_MODE_COUNT = 4U
};

enum {
    AUDIO_SCENE_STATUS_FRAME_TICK = 1U << 0,
    AUDIO_SCENE_STATUS_BUSY       = 1U << 1,
    AUDIO_SCENE_STATUS_FAULT      = 1U << 2,
    AUDIO_SCENE_STATUS_APB_ERROR  = 1U << 3,
    AUDIO_SCENE_STATUS_CONFIG_ERROR = 1U << 4
};

int audio_scene_init(volatile uint32_t *base);
int audio_scene_set_master(volatile uint32_t *base, uint16_t target_q15);
int audio_scene_set_mute(volatile uint32_t *base, int mute);
/* Call only while audio is stopped; hardware also enforces this rule. */
int audio_scene_set_boot_preset(volatile uint32_t *base, unsigned preset);
int audio_scene_set_bass(volatile uint32_t *base, int bypass, uint16_t alpha_q15);
int audio_scene_set_front_mode(volatile uint32_t *base, unsigned mode);
uint32_t audio_scene_status(volatile uint32_t *base);
uint32_t audio_scene_frame_count(volatile uint32_t *base);
void audio_scene_clear_errors(volatile uint32_t *base, uint32_t mask);

#endif
