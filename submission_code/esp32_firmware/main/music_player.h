#ifndef MUSIC_PLAYER_H
#define MUSIC_PLAYER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"

static inline bool music_player_fm_voice_valid(uint64_t channel,
                                               uint64_t bank,
                                               uint64_t program)
{
    return channel >= 1 && channel <= 2 && bank <= 3 && program <= 31;
}

#define MUSIC_PLAYER_ID_MAX       40
#define MUSIC_PLAYER_RECORDING_ID_MAX 40
#define MUSIC_PLAYER_ERROR_MAX    64
#define MUSIC_PLAYER_RESOURCE_IDS_MAX 32U
#define MUSIC_PLAYER_RESOURCE_ID_LIMIT 160U
#define MUSIC_PLAYER_RESOURCE_CSV_MAX 160U
#define MUSIC_PLAYER_SAMPLE_ID_MAX 16383U
#define MUSIC_PLAYER_SAMPLE_COUNT_MAX 16383U
#define MUSIC_PLAYER_SAMPLE_CSV_MAX 100000U
#define MUSIC_PLAYER_CATALOG_LEGACY 1U
#define MUSIC_PLAYER_CATALOG_PCM_EXTENDED 2U
#define MUSIC_PLAYER_CATALOG_FULL_GM 3U
#define MUSIC_PLAYER_CATALOG_SPARSE 4U
#define MUSIC_PLAYER_PCM_RESOURCE_MAX 20U
#define MUSIC_PLAYER_PCM_RESOURCE_V3_MAX 127U

typedef enum {
    MUSIC_PLAYER_EMPTY = 0,
    MUSIC_PLAYER_READY,
    MUSIC_PLAYER_PLAYING,
    MUSIC_PLAYER_PAUSED,
    MUSIC_PLAYER_COMPLETED,
    MUSIC_PLAYER_ERROR,
} music_player_state_t;

typedef enum {
    MUSIC_RECORDING_CAPTURING = 0,
    MUSIC_RECORDING_PAUSED,
    MUSIC_RECORDING_DRAINING,
    MUSIC_RECORDING_COMPLETE,
    MUSIC_RECORDING_INCOMPLETE,
} music_recording_state_t;

typedef struct {
    esp_err_t (*start)(char *recording_id, size_t id_capacity, void *context);
    esp_err_t (*pause)(void *context);
    esp_err_t (*resume)(void *context);
    esp_err_t (*finish)(void *context);
    void (*status)(bool *capture_active, uint32_t *pending_audio_bytes,
                   bool *seek_backward_allowed, bool *capture_failed,
                   void *context);
} music_player_audio_ops_t;

typedef struct {
    char music_id[MUSIC_PLAYER_ID_MAX];
    music_player_state_t state;
    uint64_t position_us;
    uint64_t duration_us;
    uint8_t volume;
    uint8_t reverb;
    uint8_t fm_bank[2];
    uint8_t fm_program[2];
    bool muted;
    bool record_enabled;
    bool capture_active;
    char recording_id[MUSIC_PLAYER_RECORDING_ID_MAX];
    uint32_t pending_audio_bytes;
    bool seek_backward_allowed;
    bool seek_supported;
    char error[MUSIC_PLAYER_ERROR_MAX];
    char resources_state[16];
    char resources_music_id[MUSIC_PLAYER_ID_MAX];
    uint16_t resources_catalog_id;
    char resource_ids[MUSIC_PLAYER_RESOURCE_CSV_MAX];
    uint32_t sample_count;
    uint32_t sample_crc32;
    uint8_t plan_flags;
    char resources_error[MUSIC_PLAYER_ERROR_MAX];
} music_player_status_t;

/* Start the single command/UART owner. Safe to call once during startup. */
esp_err_t music_player_init(const music_player_audio_ops_t *audio_ops,
                            void *audio_context);

/* The player takes ownership of the caller's PSRAM buffer (no copy). The buffer
 * is consumed on every return except ESP_ERR_INVALID_ARG (missing queue, buffer,
 * id or a size out of range), where the caller still owns it. The accepted file
 * becomes READY without starting playback. */
esp_err_t music_player_load_owned(uint8_t *container, size_t size,
                                 const char *music_id);

esp_err_t music_player_start(const char *music_id);
esp_err_t music_player_pause(const char *music_id);
esp_err_t music_player_resume(const char *music_id);
esp_err_t music_player_reset(const char *music_id);
esp_err_t music_player_seek(const char *music_id, uint64_t target_us);
esp_err_t music_player_set_volume(const char *music_id, uint8_t volume,
                                  bool muted);
esp_err_t music_player_set_reverb(uint8_t reverb_percent);
/* FM channels are exposed as MIDI channels 1 and 2; bank is CC0 0..3,
 * program is 0..31. */
esp_err_t music_player_set_fm_voice(uint8_t channel, uint8_t bank,
                                    uint8_t program);
esp_err_t music_player_set_recording(const char *music_id, bool enabled);
esp_err_t music_player_prepare_resources(const char *music_id, uint16_t catalog_id,
                                         const uint16_t *resource_ids,
                                         size_t resource_count);
/* Live CH15 (no song playing): load one catalog4 timbre's keys into the 138K DDR and
 * select it on CH15 so a MIDI keyboard plays it at once. sample_ids are the timbre's
 * non-resident keys; bank/program select it. The selection stays on CH15 until a song
 * or another live timbre replaces it. */
esp_err_t music_player_set_live_ch15(const uint16_t *resource_ids, size_t resource_count,
                                     uint16_t *sample_ids, size_t sample_count, uint32_t sample_crc32,
                                     uint8_t plan_flags, uint8_t bank_msb, uint8_t bank_lsb, uint8_t program);

esp_err_t music_player_prepare_sparse_resources(const char *music_id,
                                                const uint16_t *resource_ids,
                                                size_t resource_count,
                                                uint16_t *sample_ids,
                                                size_t sample_count,
                                                uint32_t sample_crc32,
                                                uint8_t plan_flags);

/* Status retrieval is synchronized and bounded; it never waits for UART TX. */
esp_err_t music_player_get_status(music_player_status_t *status);
const char *music_player_state_name(music_player_state_t state);

#endif
