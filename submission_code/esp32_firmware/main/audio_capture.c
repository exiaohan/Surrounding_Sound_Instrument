#include "audio_capture.h"
#include "app_config.h"

#include <stdio.h>
#include <inttypes.h>
#include <string.h>

#include "driver/gpio.h"
#include "driver/i2s_std.h"
#include "esp_crc.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_random.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#define CAPTURE_GPIO_BCLK APP_AUDIO_BCLK_PIN
#define CAPTURE_GPIO_WS   APP_AUDIO_WS_PIN
#define CAPTURE_GPIO_DIN  APP_AUDIO_DIN_PIN
#define CAPTURE_DMA_FRAMES 240
#define CAPTURE_DMA_DESCS  8
#define CAPTURE_READ_BYTES 4096
#define CAPTURE_RING_BYTES (2U * 1024U * 1024U)
#define CAPTURE_SLOT_COUNT (CAPTURE_RING_BYTES / AUDIO_PCM_BLOCK_BYTES)
#define CAPTURE_RECORD_COUNT 16

static const char *TAG = "AUDIO_CAPTURE";
_Static_assert(APP_AUDIO_SAMPLE_RATE_HZ == AUDIO_PCM_SAMPLE_RATE &&
               APP_AUDIO_SAMPLE_BITS == AUDIO_PCM_BITS &&
               APP_AUDIO_CHANNELS == AUDIO_PCM_CHANNELS &&
               APP_AUDIO_SLAVE_RX == 1,
               "Audio capture implementation must match app_config.h");
_Static_assert(AUDIO_PCM_BLOCK_BYTES % CAPTURE_READ_BYTES == 0 &&
               AUDIO_PCM_BLOCK_BYTES % 4U == 0,
               "Audio blocks must combine whole aligned reads and PCM frames");
static portMUX_TYPE s_overflow_mux = portMUX_INITIALIZER_UNLOCKED;
static volatile uint32_t s_dma_overflow_events;
static uint32_t s_seen_overflow_events;

typedef struct {
    bool used;
    uint8_t record_index;
    uint64_t sequence;
    uint64_t offset;
    uint32_t length;
    uint32_t crc32;
} pcm_slot_t;

typedef struct {
    bool used;
    char id[AUDIO_RECORDING_ID_MAX];
    audio_recording_state_t state;
    uint64_t total_bytes;
    uint64_t next_sequence;
    uint64_t first_sequence;
    uint32_t rolling_crc;
    uint32_t final_crc;
    bool finalized;
    bool complete;
    char error[32];
} recording_t;

static i2s_chan_handle_t s_rx_channel;
static SemaphoreHandle_t s_lock;
static uint8_t *s_ring_data;
static pcm_slot_t s_slots[CAPTURE_SLOT_COUNT];
static recording_t s_records[CAPTURE_RECORD_COUNT];
static int s_current_record = -1;
static uint32_t s_next_id = 1;
static uint64_t s_id_nonce;
static bool s_id_nonce_ready;
static bool s_backward_locked;
static bool s_capture_failed;
static uint8_t s_partial[AUDIO_PCM_BLOCK_BYTES];
static size_t s_partial_len;
static TaskHandle_t s_reader_task;
static uint8_t *s_read_buffer;
static uint8_t *s_pcm_buffer;
static uint32_t s_capture_epoch;

static void mark_incomplete_locked(int record_index, const char *reason);
static void detect_dma_overflow_locked(void);

static uint32_t overflow_count(void)
{
    portENTER_CRITICAL(&s_overflow_mux);
    uint32_t count = s_dma_overflow_events;
    portEXIT_CRITICAL(&s_overflow_mux);
    return count;
}

static esp_err_t delete_rx_channel(void)
{
    if (s_rx_channel == NULL) {
        return ESP_OK;
    }
    esp_err_t ret = i2s_del_channel(s_rx_channel);
    if (ret == ESP_OK) {
        s_rx_channel = NULL;
    } else {
        ESP_LOGE(TAG, "Failed to delete I2S RX channel: %s",
                 esp_err_to_name(ret));
    }
    return ret;
}

static void mark_capture_error(const char *reason)
{
    if (s_lock == NULL) {
        return;
    }
    /* Error reporting must not be skipped merely because a metadata or
     * control request briefly owns the capture mutex. */
    if (xSemaphoreTake(s_lock, portMAX_DELAY) == pdTRUE) {
        detect_dma_overflow_locked();
        mark_incomplete_locked(s_current_record, reason);
        xSemaphoreGive(s_lock);
    }
}

static bool on_rx_queue_overflow(i2s_chan_handle_t channel,
                                 i2s_event_data_t *event, void *user_ctx)
{
    (void)channel;
    (void)event;
    (void)user_ctx;
    portENTER_CRITICAL_ISR(&s_overflow_mux);
    ++s_dma_overflow_events;
    portEXIT_CRITICAL_ISR(&s_overflow_mux);
    return false;
}

static void detect_dma_overflow_locked(void)
{
    uint32_t count = overflow_count();
    if (count != s_seen_overflow_events) {
        s_seen_overflow_events = count;
        ++s_capture_epoch;
        mark_incomplete_locked(s_current_record, "I2S_DMA_OVERFLOW");
    }
}

static int find_record_locked(const char *id)
{
    for (int i = 0; i < CAPTURE_RECORD_COUNT; ++i) {
        if (s_records[i].used && strcmp(s_records[i].id, id) == 0) {
            return i;
        }
    }
    return -1;
}

static int find_free_slot_locked(void)
{
    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        if (!s_slots[i].used) {
            return i;
        }
    }
    return -1;
}

static bool record_has_pending_locked(int record_index)
{
    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        if (s_slots[i].used && s_slots[i].record_index == record_index) {
            return true;
        }
    }
    return false;
}

static void refresh_record_state_locked(int record_index)
{
    recording_t *record = &s_records[record_index];
    uint64_t earliest = record->next_sequence;
    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        if (s_slots[i].used && s_slots[i].record_index == record_index &&
            s_slots[i].sequence < earliest) {
            earliest = s_slots[i].sequence;
        }
    }
    record->first_sequence = earliest;
    if (record->finalized && record->complete &&
        !record_has_pending_locked(record_index)) {
        record->state = AUDIO_RECORDING_COMPLETE;
    }
}

static void mark_incomplete_locked(int record_index, const char *reason)
{
    if (record_index < 0 || record_index >= CAPTURE_RECORD_COUNT ||
        !s_records[record_index].used) {
        return;
    }
    recording_t *record = &s_records[record_index];
    record->complete = false;
    s_capture_failed = true;
    record->finalized = true;
    record->state = AUDIO_RECORDING_INCOMPLETE;
    snprintf(record->error, sizeof(record->error), "%s", reason);
    record->final_crc = record->rolling_crc;
    if (s_current_record == record_index) {
        s_current_record = -1;
        s_backward_locked = false;
        s_partial_len = 0;
    }
    refresh_record_state_locked(record_index);
}

static bool flush_partial_locked(int record_index)
{
    if (s_partial_len == 0) {
        return true;
    }
    int slot_index = find_free_slot_locked();
    if (slot_index < 0) {
        mark_incomplete_locked(record_index, "BUFFER_OVERFLOW");
        return false;
    }

    recording_t *record = &s_records[record_index];
    pcm_slot_t *slot = &s_slots[slot_index];
    uint8_t *destination = s_ring_data +
                           (size_t)slot_index * AUDIO_PCM_BLOCK_BYTES;
    memcpy(destination, s_partial, s_partial_len);
    slot->used = true;
    slot->record_index = (uint8_t)record_index;
    slot->sequence = record->next_sequence;
    slot->offset = record->total_bytes;
    slot->length = (uint32_t)s_partial_len;
    slot->crc32 = esp_crc32_le(0, s_partial, (uint32_t)s_partial_len);
    record->rolling_crc = esp_crc32_le(record->rolling_crc, s_partial,
                                       (uint32_t)s_partial_len);
    record->total_bytes += s_partial_len;
    record->next_sequence++;
    s_partial_len = 0;
    refresh_record_state_locked(record_index);
    return true;
}

static int allocate_record_locked(void)
{
    for (int i = 0; i < CAPTURE_RECORD_COUNT; ++i) {
        if (!s_records[i].used) {
            return i;
        }
    }
    /* Reuse only a finalized record whose data has all been acknowledged. */
    for (int i = 0; i < CAPTURE_RECORD_COUNT; ++i) {
        if (s_records[i].used && s_records[i].finalized &&
            !record_has_pending_locked(i)) {
            memset(&s_records[i], 0, sizeof(s_records[i]));
            return i;
        }
    }
    return -1;
}

static void finish_current_locked(void)
{
    if (s_current_record < 0) {
        return;
    }
    int record_index = s_current_record;
    if (!flush_partial_locked(record_index)) {
        return;
    }
    recording_t *record = &s_records[record_index];
    if (record->total_bytes == 0) {
        mark_incomplete_locked(record_index, "NO_AUDIO");
        return;
    }
    record->finalized = true;
    record->complete = true;
    record->final_crc = record->rolling_crc;
    record->state = AUDIO_RECORDING_DRAINING;
    s_current_record = -1;
    refresh_record_state_locked(record_index);
}

static void capture_samples(const uint32_t *words, size_t frame_count,
                            uint8_t *pcm_buffer, uint32_t read_epoch)
{
    if (s_lock == NULL || s_ring_data == NULL) {
        return;
    }
    size_t pcm_bytes = frame_count * 4U;
    for (size_t frame = 0; frame < frame_count; ++frame) {
        /* IDF stores one 32-bit RX word per slot. The FPGA places PCM in the
         * high half-word; emit standard signed PCM16 little-endian stereo. */
        int16_t left = (int16_t)(words[frame * 2U] >> 16);
        int16_t right = (int16_t)(words[frame * 2U + 1U] >> 16);
        uint16_t l = (uint16_t)left;
        uint16_t r = (uint16_t)right;
        size_t out = frame * 4U;
        pcm_buffer[out] = (uint8_t)(l & 0xffU);
        pcm_buffer[out + 1] = (uint8_t)(l >> 8);
        pcm_buffer[out + 2] = (uint8_t)(r & 0xffU);
        pcm_buffer[out + 3] = (uint8_t)(r >> 8);
    }

    if (xSemaphoreTake(s_lock, portMAX_DELAY) != pdTRUE) {
        return;
    }
    int record_index = s_current_record;
    detect_dma_overflow_locked();
    if (read_epoch == s_capture_epoch && record_index >= 0 &&
        s_records[record_index].state == AUDIO_RECORDING_CAPTURING) {
        size_t cursor = 0;
        while (cursor < pcm_bytes && s_current_record == record_index) {
            size_t amount = AUDIO_PCM_BLOCK_BYTES - s_partial_len;
            if (amount > pcm_bytes - cursor) {
                amount = pcm_bytes - cursor;
            }
            memcpy(s_partial + s_partial_len, pcm_buffer + cursor, amount);
            s_partial_len += amount;
            cursor += amount;
            if (s_partial_len == AUDIO_PCM_BLOCK_BYTES) {
                if (!flush_partial_locked(record_index)) {
                    break;
                }
            }
        }
    }
    xSemaphoreGive(s_lock);
}

static void i2s_reader_task(void *arg)
{
    (void)arg;
    while (true) {
        uint32_t read_epoch = 0;
        if (s_lock == NULL || xSemaphoreTake(s_lock, portMAX_DELAY) != pdTRUE) {
            /* Consume DMA data only with a matching capture epoch. */
            vTaskDelay(pdMS_TO_TICKS(1));
            continue;
        }
        detect_dma_overflow_locked();
        read_epoch = s_capture_epoch;
        xSemaphoreGive(s_lock);
        size_t bytes_read = 0;
        esp_err_t ret = i2s_channel_read(s_rx_channel, s_read_buffer,
                                         CAPTURE_READ_BYTES, &bytes_read, 100);
        if (ret == ESP_ERR_TIMEOUT && bytes_read == 0) {
            continue; /* External FPGA BCLK may stop while idle. */
        }
        if (ret != ESP_OK && ret != ESP_ERR_TIMEOUT) {
            ESP_LOGE(TAG, "I2S read failed: %s", esp_err_to_name(ret));
            mark_capture_error("I2S_READ_ERROR");
            vTaskDelay(pdMS_TO_TICKS(20));
        }

        if (bytes_read > 0) {
            size_t aligned_bytes = bytes_read - (bytes_read % 8U);
            if (aligned_bytes > 0) {
                size_t frames = aligned_bytes / 8U;
                capture_samples((const uint32_t *)s_read_buffer, frames,
                                s_pcm_buffer, read_epoch);
            }
            if (aligned_bytes != bytes_read) {
                ESP_LOGW(TAG, "Discarding incomplete stereo frame (%u bytes)",
                         (unsigned)bytes_read);
                mark_capture_error("I2S_FRAME_ALIGNMENT");
            }
        }
    }
}

static esp_err_t configure_i2s(void)
{
    i2s_chan_config_t channel_cfg =
        I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_AUTO, I2S_ROLE_SLAVE);
    channel_cfg.dma_desc_num = CAPTURE_DMA_DESCS;
    channel_cfg.dma_frame_num = CAPTURE_DMA_FRAMES;
    esp_err_t ret = i2s_new_channel(&channel_cfg, NULL, &s_rx_channel);
    if (ret != ESP_OK) {
        return ret;
    }

    i2s_std_config_t std_cfg = {
        .clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(APP_AUDIO_SAMPLE_RATE_HZ),
        .slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(
            (i2s_data_bit_width_t)APP_AUDIO_RX_WORD_BITS,
            I2S_SLOT_MODE_STEREO),
        .gpio_cfg = {
            .mclk = I2S_GPIO_UNUSED,
            .bclk = CAPTURE_GPIO_BCLK,
            .ws = CAPTURE_GPIO_WS,
            .dout = I2S_GPIO_UNUSED,
            .din = CAPTURE_GPIO_DIN,
            .invert_flags = {
                .mclk_inv = false,
                .bclk_inv = APP_AUDIO_BCLK_INVERT != 0,
                .ws_inv = APP_AUDIO_WS_INVERT != 0,
            },
        },
    };
    std_cfg.slot_cfg.data_bit_width =
        (i2s_data_bit_width_t)APP_AUDIO_RX_WORD_BITS;
    std_cfg.slot_cfg.slot_bit_width =
        (i2s_slot_bit_width_t)APP_AUDIO_SLOT_BITS;
    std_cfg.slot_cfg.slot_mode = I2S_SLOT_MODE_STEREO;
    std_cfg.slot_cfg.slot_mask = I2S_STD_SLOT_BOTH;
    std_cfg.slot_cfg.ws_width = APP_AUDIO_WS_WIDTH;
    std_cfg.slot_cfg.ws_pol = false;
    std_cfg.slot_cfg.bit_shift = APP_AUDIO_BIT_SHIFT != 0;
    std_cfg.slot_cfg.left_align = true;
    std_cfg.slot_cfg.big_endian = false;
    std_cfg.slot_cfg.bit_order_lsb = false;

    ret = i2s_channel_init_std_mode(s_rx_channel, &std_cfg);
    if (ret != ESP_OK) {
        (void)delete_rx_channel();
        return ret;
    }
    i2s_event_callbacks_t callbacks = {
        .on_recv = NULL,
        .on_recv_q_ovf = on_rx_queue_overflow,
        .on_sent = NULL,
        .on_send_q_ovf = NULL,
    };
    ret = i2s_channel_register_event_callback(s_rx_channel, &callbacks, NULL);
    if (ret != ESP_OK) {
        (void)delete_rx_channel();
        return ret;
    }
    s_seen_overflow_events = overflow_count();
    ret = i2s_channel_enable(s_rx_channel);
    if (ret != ESP_OK) {
        /* Channel creation and callback registration have already succeeded;
         * an enable error must release the owned driver channel as well. */
        (void)delete_rx_channel();
    }
    return ret;
}

esp_err_t audio_capture_init(void)
{
    if (s_lock != NULL) {
        return ESP_ERR_INVALID_STATE;
    }
    s_lock = xSemaphoreCreateMutex();
    if (s_lock == NULL) {
        return ESP_ERR_NO_MEM;
    }
    s_ring_data = heap_caps_malloc(CAPTURE_RING_BYTES,
                                   MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    s_read_buffer = heap_caps_malloc(CAPTURE_READ_BYTES,
                                     MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    s_pcm_buffer = heap_caps_malloc(CAPTURE_READ_BYTES,
                                    MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    if (s_ring_data == NULL || s_read_buffer == NULL || s_pcm_buffer == NULL) {
        heap_caps_free(s_ring_data);
        heap_caps_free(s_read_buffer);
        heap_caps_free(s_pcm_buffer);
        s_ring_data = NULL;
        s_read_buffer = NULL;
        s_pcm_buffer = NULL;
        vSemaphoreDelete(s_lock);
        s_lock = NULL;
        return ESP_ERR_NO_MEM;
    }
    memset(s_slots, 0, sizeof(s_slots));
    memset(s_records, 0, sizeof(s_records));
    esp_err_t ret = configure_i2s();
    if (ret != ESP_OK) {
        /* If the driver refused deletion, retain its backing state and handle
         * so a retry cannot overwrite a live channel or free referenced data. */
        if (s_rx_channel != NULL) {
            return ret;
        }
        heap_caps_free(s_ring_data);
        heap_caps_free(s_read_buffer);
        heap_caps_free(s_pcm_buffer);
        s_ring_data = NULL;
        s_read_buffer = NULL;
        s_pcm_buffer = NULL;
        vSemaphoreDelete(s_lock);
        s_lock = NULL;
        return ret;
    }
    if (xTaskCreate(i2s_reader_task, "i2s_audio_rx", 6144, NULL, 6,
                    &s_reader_task) != pdPASS) {
        esp_err_t disable_ret = i2s_channel_disable(s_rx_channel);
        if (disable_ret != ESP_OK) {
            ESP_LOGE(TAG, "Failed to disable I2S RX after reader task failure: %s",
                     esp_err_to_name(disable_ret));
        }
        esp_err_t delete_ret = delete_rx_channel();
        if (delete_ret != ESP_OK) {
            /* Keep the mutex and backing buffers alive. The driver may still
             * reference them, and a retry must not replace this channel. */
            return delete_ret;
        }
        heap_caps_free(s_ring_data);
        heap_caps_free(s_read_buffer);
        heap_caps_free(s_pcm_buffer);
        s_ring_data = NULL;
        s_read_buffer = NULL;
        s_pcm_buffer = NULL;
        vSemaphoreDelete(s_lock);
        s_lock = NULL;
        return ESP_ERR_NO_MEM;
    }
    ESP_LOGI(TAG, "I2S slave RX enabled: 44.1kHz Philips, 32-bit slots, GPIO %d/%d/%d, %u-byte cache",
             CAPTURE_GPIO_BCLK, CAPTURE_GPIO_WS, CAPTURE_GPIO_DIN,
             (unsigned)CAPTURE_RING_BYTES);
    return ESP_OK;
}

esp_err_t audio_capture_start(char *recording_id, size_t id_capacity,
                              void *context)
{
    (void)context;
    if (recording_id == NULL || id_capacity < AUDIO_RECORDING_ID_MAX ||
        s_lock == NULL) {
        return ESP_ERR_INVALID_ARG;
    }
    if (xSemaphoreTake(s_lock, pdMS_TO_TICKS(500)) != pdTRUE) {
        return ESP_ERR_TIMEOUT;
    }
    detect_dma_overflow_locked();
    if (!s_id_nonce_ready) {
        /* audio_capture_init runs before Wi-Fi. Generate the boot nonce lazily
         * on the first user recording, after the AP has enabled hardware RNG
         * entropy on ESP-IDF. */
        uint32_t nonce_high = esp_random();
        uint32_t nonce_low = esp_random();
        s_id_nonce = ((uint64_t)nonce_high << 32) | nonce_low;
        if (s_id_nonce == 0) s_id_nonce = 1;
        s_id_nonce_ready = true;
    }
    if (s_current_record >= 0) {
        finish_current_locked();
    }
    int index = allocate_record_locked();
    if (index < 0) {
        xSemaphoreGive(s_lock);
        return ESP_ERR_NO_MEM;
    }
    recording_t *record = &s_records[index];
    memset(record, 0, sizeof(*record));
    record->used = true;
    record->state = AUDIO_RECORDING_CAPTURING;
    record->rolling_crc = 0;
    snprintf(record->id, sizeof(record->id), "r%016" PRIx64 "%08" PRIx32,
             s_id_nonce, s_next_id++);
    snprintf(recording_id, id_capacity, "%s", record->id);
    s_current_record = index;
    s_capture_failed = false;
    ++s_capture_epoch;
    s_backward_locked = true;
    s_partial_len = 0;
    xSemaphoreGive(s_lock);
    ESP_LOGI(TAG, "Started recording %s", recording_id);
    return ESP_OK;
}

esp_err_t audio_capture_pause(void *context)
{
    (void)context;
    if (s_lock == NULL || xSemaphoreTake(s_lock, pdMS_TO_TICKS(500)) != pdTRUE) {
        return ESP_ERR_TIMEOUT;
    }
    detect_dma_overflow_locked();
    if (s_current_record < 0) {
        /* Playback pause remains successful if recording already overflowed or
         * was disabled; the capture callback is a no-op without a live segment. */
        xSemaphoreGive(s_lock);
        return ESP_OK;
    }
    if (s_records[s_current_record].state != AUDIO_RECORDING_CAPTURING) {
        bool already_paused =
            s_records[s_current_record].state == AUDIO_RECORDING_PAUSED;
        xSemaphoreGive(s_lock);
        return already_paused ? ESP_OK : ESP_ERR_INVALID_STATE;
    }
    int index = s_current_record;
    ++s_capture_epoch;
    if (flush_partial_locked(index)) {
        s_records[index].state = AUDIO_RECORDING_PAUSED;
    }
    bool ok = s_records[index].state == AUDIO_RECORDING_PAUSED;
    bool capture_ended = s_current_record < 0;
    xSemaphoreGive(s_lock);
    /* A full cache finalizes the clip as incomplete but must not veto playback
     * pause itself. */
    return ok || capture_ended ? ESP_OK : ESP_FAIL;
}

esp_err_t audio_capture_resume(void *context)
{
    (void)context;
    if (s_lock == NULL || xSemaphoreTake(s_lock, pdMS_TO_TICKS(500)) != pdTRUE) {
        return ESP_ERR_TIMEOUT;
    }
    detect_dma_overflow_locked();
    if (s_current_record < 0) {
        xSemaphoreGive(s_lock);
        return ESP_OK;
    }
    if (s_records[s_current_record].state != AUDIO_RECORDING_PAUSED) {
        bool already_capturing =
            s_records[s_current_record].state == AUDIO_RECORDING_CAPTURING;
        xSemaphoreGive(s_lock);
        return already_capturing ? ESP_OK : ESP_ERR_INVALID_STATE;
    }
    ++s_capture_epoch;
    s_records[s_current_record].state = AUDIO_RECORDING_CAPTURING;
    xSemaphoreGive(s_lock);
    return ESP_OK;
}

esp_err_t audio_capture_finish(void *context)
{
    (void)context;
    if (s_lock == NULL || xSemaphoreTake(s_lock, pdMS_TO_TICKS(500)) != pdTRUE) {
        return ESP_ERR_TIMEOUT;
    }
    detect_dma_overflow_locked();
    ++s_capture_epoch;
    if (s_current_record < 0) {
        s_backward_locked = false;
        xSemaphoreGive(s_lock);
        return ESP_OK;
    }
    finish_current_locked();
    bool finalized = s_current_record < 0;
    if (finalized) s_backward_locked = false;
    xSemaphoreGive(s_lock);
    return finalized ? ESP_OK : ESP_FAIL;
}

void audio_capture_status(bool *capture_active, uint32_t *pending_audio_bytes,
                          bool *seek_backward_allowed, bool *capture_failed,
                          void *context)
{
    (void)context;
    if (s_lock == NULL || xSemaphoreTake(s_lock, pdMS_TO_TICKS(100)) != pdTRUE) {
        if (capture_active) *capture_active = false;
        if (pending_audio_bytes) *pending_audio_bytes = 0;
        /* Fail closed: a momentary lock timeout must not unlock seek during a
         * recording session. */
        if (seek_backward_allowed) *seek_backward_allowed = false;
        if (capture_failed) *capture_failed = false;
        return;
    }
    detect_dma_overflow_locked();
    uint64_t pending = 0;
    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        if (s_slots[i].used) pending += s_slots[i].length;
    }
    if (s_current_record >= 0) pending += s_partial_len;
    if (capture_active) {
        *capture_active = s_current_record >= 0 &&
            s_records[s_current_record].state == AUDIO_RECORDING_CAPTURING;
    }
    if (pending_audio_bytes) {
        *pending_audio_bytes = pending > UINT32_MAX ? UINT32_MAX : (uint32_t)pending;
    }
    if (seek_backward_allowed) *seek_backward_allowed = !s_backward_locked;
    if (capture_failed) *capture_failed = s_capture_failed;
    xSemaphoreGive(s_lock);
}

esp_err_t audio_capture_get_metadata(const char *id,
                                     audio_recording_metadata_t *metadata)
{
    if (id == NULL || metadata == NULL || s_lock == NULL) return ESP_ERR_INVALID_ARG;
    if (xSemaphoreTake(s_lock, pdMS_TO_TICKS(250)) != pdTRUE) return ESP_ERR_TIMEOUT;
    detect_dma_overflow_locked();
    int index = find_record_locked(id);
    if (index < 0) {
        xSemaphoreGive(s_lock);
        return ESP_ERR_NOT_FOUND;
    }
    refresh_record_state_locked(index);
    recording_t *record = &s_records[index];
    memset(metadata, 0, sizeof(*metadata));
    snprintf(metadata->id, sizeof(metadata->id), "%s", record->id);
    metadata->state = record->state;
    metadata->total_bytes = record->total_bytes;
    metadata->next_sequence = record->next_sequence;
    metadata->first_sequence = record->first_sequence;
    metadata->crc32 = record->finalized ? record->final_crc : record->rolling_crc;
    metadata->complete = record->complete;
    metadata->finalized = record->finalized;
    metadata->sample_rate = AUDIO_PCM_SAMPLE_RATE;
    metadata->sample_bits = AUDIO_PCM_BITS;
    metadata->channels = AUDIO_PCM_CHANNELS;
    snprintf(metadata->error, sizeof(metadata->error), "%s", record->error);
    xSemaphoreGive(s_lock);
    return ESP_OK;
}

audio_chunk_result_t audio_capture_fetch_chunk(
    const char *id, uint64_t sequence, uint8_t output[AUDIO_PCM_BLOCK_BYTES],
    audio_pcm_chunk_metadata_t *metadata)
{
    if (id == NULL || output == NULL || metadata == NULL || s_lock == NULL) {
        return AUDIO_CHUNK_INVALID;
    }
    if (xSemaphoreTake(s_lock, pdMS_TO_TICKS(500)) != pdTRUE) {
        return AUDIO_CHUNK_NOT_READY;
    }
    detect_dma_overflow_locked();
    int record_index = find_record_locked(id);
    if (record_index < 0) {
        xSemaphoreGive(s_lock);
        return AUDIO_CHUNK_NOT_FOUND;
    }
    recording_t *record = &s_records[record_index];
    if (sequence < record->first_sequence) {
        xSemaphoreGive(s_lock);
        return AUDIO_CHUNK_EXPIRED;
    }
    if (sequence > record->next_sequence) {
        xSemaphoreGive(s_lock);
        return AUDIO_CHUNK_INVALID;
    }

    /* Requesting N asserts that the client has durably stored all < N. */
    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        if (s_slots[i].used && s_slots[i].record_index == record_index &&
            s_slots[i].sequence < sequence) {
            s_slots[i].used = false;
        }
    }
    refresh_record_state_locked(record_index);

    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        pcm_slot_t *slot = &s_slots[i];
        if (slot->used && slot->record_index == record_index &&
            slot->sequence == sequence) {
            memcpy(output, s_ring_data + (size_t)i * AUDIO_PCM_BLOCK_BYTES,
                   slot->length);
            metadata->sequence = slot->sequence;
            metadata->offset = slot->offset;
            metadata->length = slot->length;
            metadata->crc32 = slot->crc32;
            xSemaphoreGive(s_lock);
            return AUDIO_CHUNK_OK;
        }
    }
    audio_chunk_result_t result = sequence == record->next_sequence
                                      ? AUDIO_CHUNK_NOT_READY
                                      : AUDIO_CHUNK_EXPIRED;
    xSemaphoreGive(s_lock);
    return result;
}

audio_chunk_result_t audio_capture_fetch_blocks(
    const char *id, uint64_t sequence, uint8_t max_blocks, uint8_t *output,
    size_t capacity, audio_pcm_chunk_metadata_t *metadata,
    uint8_t *block_count)
{
    const size_t max_bytes = (size_t)max_blocks * AUDIO_PCM_BLOCK_BYTES;
    if (id == NULL || output == NULL || metadata == NULL || block_count == NULL ||
        max_blocks == 0 || max_blocks > AUDIO_PCM_MAX_BATCH_BLOCKS ||
        capacity < max_bytes || s_lock == NULL) return AUDIO_CHUNK_INVALID;
    *block_count = 0;
    if (xSemaphoreTake(s_lock, pdMS_TO_TICKS(500)) != pdTRUE) {
        return AUDIO_CHUNK_NOT_READY;
    }
    detect_dma_overflow_locked();
    int record_index = find_record_locked(id);
    if (record_index < 0) {
        xSemaphoreGive(s_lock);
        return AUDIO_CHUNK_NOT_FOUND;
    }
    recording_t *record = &s_records[record_index];
    if (sequence < record->first_sequence) {
        xSemaphoreGive(s_lock);
        return AUDIO_CHUNK_EXPIRED;
    }
    if (sequence > record->next_sequence) {
        xSemaphoreGive(s_lock);
        return AUDIO_CHUNK_INVALID;
    }

    /* Only release blocks whose durability the caller confirmed before this batch. */
    for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
        if (s_slots[i].used && s_slots[i].record_index == record_index &&
            s_slots[i].sequence < sequence) s_slots[i].used = false;
    }
    refresh_record_state_locked(record_index);

    size_t length = 0;
    uint64_t offset = 0;
    uint8_t count = 0;
    while (count < max_blocks) {
        pcm_slot_t *found = NULL;
        for (int i = 0; i < CAPTURE_SLOT_COUNT; ++i) {
            if (s_slots[i].used && s_slots[i].record_index == record_index &&
                s_slots[i].sequence == sequence + count) {
                found = &s_slots[i];
                break;
            }
        }
        if (found == NULL) break;
        if (length + found->length > capacity || length + found->length > max_bytes ||
            (count > 0 && found->offset != offset + length)) {
            xSemaphoreGive(s_lock);
            return AUDIO_CHUNK_INVALID;
        }
        if (count == 0) offset = found->offset;
        memcpy(output + length,
               s_ring_data + (size_t)(found - s_slots) * AUDIO_PCM_BLOCK_BYTES,
               found->length);
        length += found->length;
        ++count;
        /* A pause can produce a short block followed by more data after resume. */
        if (found->length < AUDIO_PCM_BLOCK_BYTES) break;
    }
    if (count == 0) {
        audio_chunk_result_t result = sequence == record->next_sequence
            ? AUDIO_CHUNK_NOT_READY : AUDIO_CHUNK_EXPIRED;
        xSemaphoreGive(s_lock);
        return result;
    }
    metadata->sequence = sequence;
    metadata->offset = offset;
    metadata->length = (uint32_t)length;
    *block_count = count;
    xSemaphoreGive(s_lock);
    /* The copied snapshot belongs to this request. CRC work must not hold the
     * capture mutex while the I2S reader is trying to drain its DMA queue. */
    metadata->crc32 = esp_crc32_le(0, output, length);
    return AUDIO_CHUNK_OK;
}

const char *audio_recording_state_name(audio_recording_state_t state)
{
    switch (state) {
        case AUDIO_RECORDING_CAPTURING: return "capturing";
        case AUDIO_RECORDING_PAUSED: return "paused";
        case AUDIO_RECORDING_DRAINING: return "draining";
        case AUDIO_RECORDING_COMPLETE: return "complete";
        case AUDIO_RECORDING_INCOMPLETE: return "incomplete";
        default: return "incomplete";
    }
}
