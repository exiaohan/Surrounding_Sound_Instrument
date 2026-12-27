#ifndef AUDIO_CAPTURE_H
#define AUDIO_CAPTURE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"

#define AUDIO_RECORDING_ID_MAX 40
#define AUDIO_PCM_SAMPLE_RATE 44100
#define AUDIO_PCM_BITS 16
#define AUDIO_PCM_CHANNELS 2
#define AUDIO_PCM_BLOCK_BYTES 16384
#define AUDIO_PCM_MAX_BATCH_BLOCKS 16

typedef enum {
    AUDIO_RECORDING_CAPTURING = 0,
    AUDIO_RECORDING_PAUSED,
    AUDIO_RECORDING_DRAINING,
    AUDIO_RECORDING_COMPLETE,
    AUDIO_RECORDING_INCOMPLETE,
} audio_recording_state_t;

typedef struct {
    char id[AUDIO_RECORDING_ID_MAX];
    audio_recording_state_t state;
    uint64_t total_bytes;
    uint64_t next_sequence;
    uint64_t first_sequence;
    uint32_t crc32;
    bool complete;
    bool finalized;
    uint32_t sample_rate;
    uint16_t sample_bits;
    uint16_t channels;
    char error[32];
} audio_recording_metadata_t;

typedef struct {
    uint64_t sequence;
    uint64_t offset;
    uint32_t length;
    uint32_t crc32;
} audio_pcm_chunk_metadata_t;

typedef enum {
    AUDIO_CHUNK_OK = 0,
    AUDIO_CHUNK_NOT_READY,
    AUDIO_CHUNK_EXPIRED,
    AUDIO_CHUNK_NOT_FOUND,
    AUDIO_CHUNK_INVALID,
} audio_chunk_result_t;

/* Initializes a continuous I2S RX drain task and the bounded PSRAM ring. */
esp_err_t audio_capture_init(void);

/* Start/pause/resume/finish callbacks for music_player_audio_ops_t. */
esp_err_t audio_capture_start(char *recording_id, size_t id_capacity,
                              void *context);
esp_err_t audio_capture_pause(void *context);
esp_err_t audio_capture_resume(void *context);
esp_err_t audio_capture_finish(void *context);
void audio_capture_status(bool *capture_active, uint32_t *pending_audio_bytes,
                          bool *seek_backward_allowed, bool *capture_failed,
                          void *context);

esp_err_t audio_capture_get_metadata(const char *id,
                                     audio_recording_metadata_t *metadata);
/* Fetching N first confirms and frees N and earlier blocks for this recording.
 * The selected N block is copied and remains available for retry until a later
 * request confirms it. */
audio_chunk_result_t audio_capture_fetch_chunk(
    const char *id, uint64_t sequence, uint8_t output[AUDIO_PCM_BLOCK_BYTES],
    audio_pcm_chunk_metadata_t *metadata);
/* Atomically confirms sequences before sequence and returns consecutive blocks.
 * A short block ends the batch; all preceding blocks have the full block size. */
audio_chunk_result_t audio_capture_fetch_blocks(
    const char *id, uint64_t sequence, uint8_t max_blocks, uint8_t *output,
    size_t capacity, audio_pcm_chunk_metadata_t *metadata,
    uint8_t *block_count);

const char *audio_recording_state_name(audio_recording_state_t state);

#endif
