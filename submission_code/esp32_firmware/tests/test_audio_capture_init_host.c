#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "driver/i2s_std.h"
#include "esp_heap_caps.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

/* Compile the production implementation directly so the test covers its real
 * init cleanup path. Platform calls below are deterministic fault shims. */
#define static
#include "../main/audio_capture.c"
#undef static

static int allocations;
static int frees;
static int mutex_deletes;
static int new_channel_calls;
static int delete_calls;
static int enable_calls;
static BaseType_t task_create_result = pdPASS;
static esp_err_t disable_result = ESP_OK;
static esp_err_t delete_result = ESP_OK;
static int take_failures;
static int simulated_lock_waits;
static int take_calls;
static TickType_t last_take_wait;
static bool fail_first_enable = true;
static char channel_token;

static int expect(bool condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        return 0;
    }
    return 1;
}

static uint32_t expected_crc32(const uint8_t *data, size_t length)
{
    uint32_t crc = 0;
    for (size_t i = 0; i < length; ++i) {
        crc ^= data[i];
        for (int bit = 0; bit < 8; ++bit) {
            crc = (crc >> 1) ^ ((crc & 1U) ? 0xEDB88320U : 0U);
        }
    }
    return crc;
}

/* Model synchronous durable writes with a frame-based 400 ms cadence. This
 * is deterministic backpressure coverage, not a measurement of phone speed. */
static int run_backpressure_simulation(int record_index, uint8_t max_blocks,
                                      uint64_t duration_seconds,
                                      uint64_t *overflow_frame_out,
                                      uint64_t *received_bytes_out,
                                      uint32_t *received_crc_out)
{
    static uint8_t batch[AUDIO_PCM_MAX_BATCH_BLOCKS * AUDIO_PCM_BLOCK_BYTES];
    uint32_t words[CAPTURE_READ_BYTES / sizeof(uint32_t)];
    for (size_t i = 0; i < sizeof(words) / sizeof(words[0]); i += 2) {
        words[i] = (uint32_t)(0x2000U + i / 2U) << 16;
        words[i + 1] = (uint32_t)(0x5000U + i / 2U) << 16;
    }

    memset(s_slots, 0, sizeof(s_slots));
    memset(&s_records[record_index], 0, sizeof(s_records[record_index]));
    s_records[record_index].used = true;
    s_records[record_index].state = AUDIO_RECORDING_CAPTURING;
    snprintf(s_records[record_index].id, sizeof(s_records[record_index].id),
             "host-backpressure-%u", (unsigned)max_blocks);
    s_current_record = record_index;
    s_partial_len = 0;
    s_capture_failed = false;

    const uint64_t target_frames = duration_seconds * AUDIO_PCM_SAMPLE_RATE;
    const uint64_t service_interval = (uint64_t)AUDIO_PCM_SAMPLE_RATE * 400U / 1000U;
    uint64_t frames_done = 0;
    uint64_t next_service_frame = service_interval;
    uint64_t fetched_sequence = 0;
    uint64_t received_bytes = 0;
    uint32_t received_crc = 0;
    uint64_t overflow_frame = 0;
    audio_pcm_chunk_metadata_t metadata = {0};
    uint8_t block_count = 0;

    while (frames_done < target_frames) {
        size_t frames = (size_t)(target_frames - frames_done);
        if (frames > CAPTURE_READ_BYTES / 8U) frames = CAPTURE_READ_BYTES / 8U;
        capture_samples(words, frames, s_pcm_buffer, s_capture_epoch);
        frames_done += frames;
        if (s_records[record_index].state == AUDIO_RECORDING_INCOMPLETE &&
            overflow_frame == 0) overflow_frame = frames_done;

        if (frames_done >= next_service_frame) {
            if (fetched_sequence < s_records[record_index].next_sequence) {
                if (!expect(audio_capture_fetch_blocks(
                                s_records[record_index].id, fetched_sequence,
                                max_blocks, batch, sizeof(batch), &metadata,
                                &block_count) == AUDIO_CHUNK_OK &&
                            block_count > 0 && metadata.sequence == fetched_sequence &&
                            metadata.offset == received_bytes && metadata.length > 0 &&
                            metadata.crc32 == expected_crc32(batch, metadata.length),
                            "400 ms durable-write cadence returns ordered, CRC-valid PCM")) {
                    return 0;
                }
                received_crc = esp_crc32_le(received_crc, batch, metadata.length);
                received_bytes += metadata.length;
                fetched_sequence += block_count;
            }
            next_service_frame += service_interval;
        }
    }

    if (!expect(audio_capture_finish(NULL) == ESP_OK,
                "the backpressure scenario finalizes or retains its overflow state")) return 0;
    while (fetched_sequence < s_records[record_index].next_sequence) {
        if (!expect(audio_capture_fetch_blocks(
                        s_records[record_index].id, fetched_sequence, max_blocks,
                        batch, sizeof(batch), &metadata, &block_count) == AUDIO_CHUNK_OK &&
                    block_count > 0 && metadata.sequence == fetched_sequence &&
                    metadata.offset == received_bytes &&
                    metadata.crc32 == expected_crc32(batch, metadata.length),
                    "backpressure test drains retained tail with valid aggregate CRC")) {
            return 0;
        }
        received_crc = esp_crc32_le(received_crc, batch, metadata.length);
        received_bytes += metadata.length;
        fetched_sequence += block_count;
    }

    if (!expect(audio_capture_fetch_blocks(s_records[record_index].id,
                                           fetched_sequence, max_blocks, batch,
                                           sizeof(batch), &metadata, &block_count) ==
                    AUDIO_CHUNK_NOT_READY,
                "final durable checkpoint acknowledges the last written batch")) return 0;

    if (overflow_frame_out != NULL) *overflow_frame_out = overflow_frame;
    if (received_bytes_out != NULL) *received_bytes_out = received_bytes;
    if (received_crc_out != NULL) *received_crc_out = received_crc;
    return 1;
}

void *heap_caps_calloc(size_t count, size_t size, unsigned caps)
{
    (void)caps;
    void *memory = calloc(count, size);
    if (memory != NULL) ++allocations;
    return memory;
}

void *heap_caps_malloc(size_t size, unsigned caps)
{
    (void)caps;
    void *memory = malloc(size);
    if (memory != NULL) ++allocations;
    return memory;
}

void heap_caps_free(void *memory)
{
    if (memory != NULL) ++frees;
    free(memory);
}

SemaphoreHandle_t xSemaphoreCreateMutex(void) { return malloc(1); }
SemaphoreHandle_t xSemaphoreCreateBinary(void) { return malloc(1); }
void vSemaphoreDelete(SemaphoreHandle_t semaphore)
{
    if (semaphore != NULL) ++mutex_deletes;
    free(semaphore);
}
BaseType_t xSemaphoreTake(SemaphoreHandle_t semaphore, TickType_t wait)
{
    ++take_calls;
    last_take_wait = wait;
    if (wait == portMAX_DELAY) {
        while (take_failures > 0) {
            --take_failures;
            ++simulated_lock_waits;
        }
    } else if (take_failures > 0) {
        --take_failures;
        return 0;
    }
    return semaphore != NULL ? pdTRUE : 0;
}
BaseType_t xSemaphoreGive(SemaphoreHandle_t semaphore)
{
    return semaphore != NULL ? pdTRUE : 0;
}
BaseType_t xTaskCreate(void (*task)(void *), const char *name,
                       unsigned stack_size, void *arg, unsigned priority,
                       TaskHandle_t *out_task)
{
    (void)task; (void)name; (void)stack_size; (void)arg; (void)priority;
    if (out_task != NULL) *out_task = (void *)1;
    return task_create_result;
}
void vTaskDelay(TickType_t ticks) { (void)ticks; }
uint32_t esp_random(void) { return 1; }
uint32_t esp_crc32_le(uint32_t crc, const uint8_t *data, uint32_t length)
{
    for (uint32_t i = 0; i < length; ++i) {
        crc ^= data[i];
        for (int bit = 0; bit < 8; ++bit) {
            crc = (crc >> 1) ^ ((crc & 1U) ? 0xEDB88320U : 0U);
        }
    }
    return crc;
}
int64_t esp_timer_get_time(void) { return 0; }
const char *esp_err_to_name(esp_err_t error) { (void)error; return "host"; }

esp_err_t i2s_new_channel(const i2s_chan_config_t *config,
                          i2s_chan_handle_t *tx, i2s_chan_handle_t *rx)
{
    (void)config; (void)tx;
    ++new_channel_calls;
    *rx = &channel_token;
    return ESP_OK;
}
esp_err_t i2s_del_channel(i2s_chan_handle_t channel)
{
    if (channel != &channel_token) return ESP_ERR_INVALID_ARG;
    ++delete_calls;
    return delete_result;
}
esp_err_t i2s_channel_init_std_mode(i2s_chan_handle_t channel,
                                    const i2s_std_config_t *config)
{ (void)channel; (void)config; return ESP_OK; }
esp_err_t i2s_channel_register_event_callback(
    i2s_chan_handle_t channel, const i2s_event_callbacks_t *callbacks,
    void *context)
{ (void)channel; (void)callbacks; (void)context; return ESP_OK; }
esp_err_t i2s_channel_enable(i2s_chan_handle_t channel)
{
    (void)channel;
    ++enable_calls;
    if (fail_first_enable) {
        fail_first_enable = false;
        return ESP_FAIL;
    }
    return ESP_OK;
}
esp_err_t i2s_channel_disable(i2s_chan_handle_t channel)
{ (void)channel; return disable_result; }
esp_err_t i2s_channel_read(i2s_chan_handle_t channel, void *data, size_t size,
                           size_t *read, uint32_t timeout)
{ (void)channel; (void)data; (void)size; (void)timeout; *read = 0; return ESP_OK; }

int main(void)
{
    if (!expect(audio_capture_init() == ESP_FAIL,
                "enable failure is returned to caller")) return 1;
    if (!expect(new_channel_calls == 1 && delete_calls == 1 &&
                s_rx_channel == NULL,
                "failed enable deletes and clears the allocated RX channel")) return 1;
    if (!expect(allocations == 3 && frees == 3 && mutex_deletes == 1 &&
                s_lock == NULL,
                "failed enable releases all buffers and mutex after channel cleanup")) return 1;

    task_create_result = 0;
    disable_result = ESP_FAIL;
    if (!expect(audio_capture_init() == ESP_ERR_NO_MEM,
                "reader task creation failure is returned after channel cleanup")) return 1;
    if (!expect(new_channel_calls == 2 && enable_calls == 2 && delete_calls == 2 &&
                s_rx_channel == NULL && allocations == 6 && frees == 6 &&
                mutex_deletes == 2,
                "delete success releases buffers even when disable reports failure")) return 1;

    delete_result = ESP_FAIL;
    if (!expect(audio_capture_init() == ESP_FAIL,
                "reader task failure returns channel deletion error")) return 1;
    uint8_t *retained_ring = s_ring_data;
    uint8_t *retained_read = s_read_buffer;
    uint8_t *retained_pcm = s_pcm_buffer;
    SemaphoreHandle_t retained_lock = s_lock;
    if (!expect(new_channel_calls == 3 && enable_calls == 3 && delete_calls == 3 &&
                s_rx_channel == &channel_token && retained_lock != NULL &&
                retained_ring != NULL && retained_read != NULL && retained_pcm != NULL &&
                allocations == 9 && frees == 6 && mutex_deletes == 2,
                "failed delete preserves live channel and all backing state")) return 1;
    if (!expect(audio_capture_init() == ESP_ERR_INVALID_STATE && new_channel_calls == 3 &&
                s_rx_channel == &channel_token && s_lock == retained_lock &&
                s_ring_data == retained_ring && s_read_buffer == retained_read &&
                s_pcm_buffer == retained_pcm,
                "retry is blocked while failed deletion leaves channel allocated")) return 1;

    s_records[0].used = true;
    s_records[0].state = AUDIO_RECORDING_CAPTURING;
    s_current_record = 0;
    take_failures = 3;
    int before = take_calls;
    mark_capture_error("I2S_READ_ERROR");
    if (!expect(take_calls - before == 1 && simulated_lock_waits == 3 &&
                last_take_wait == portMAX_DELAY,
                "capture error waits for the lock through simulated contention")) return 1;
    if (!expect(s_records[0].state == AUDIO_RECORDING_INCOMPLETE &&
                strcmp(s_records[0].error, "I2S_READ_ERROR") == 0 &&
                s_current_record == -1,
                "capture error is persisted instead of silently lost")) return 1;
    bool capture_failed = false;
    audio_capture_status(NULL, NULL, NULL, &capture_failed, NULL);
    if (!expect(capture_failed,
                "incomplete capture failure is exposed to the player status")) return 1;

    /* Exercise real receive, block flush, ring overflow, and chunk fetch paths.
     * Eight 4096-byte DMA reads produce one 16 KiB PCM network block. */
    uint32_t words[CAPTURE_READ_BYTES / sizeof(uint32_t)];
    for (size_t i = 0; i < sizeof(words) / sizeof(words[0]); i += 2) {
        words[i] = (uint32_t)(0x1000U + i / 2U) << 16;
        words[i + 1] = (uint32_t)(0x7000U + i / 2U) << 16;
    }
    s_records[1].used = true;
    s_records[1].state = AUDIO_RECORDING_CAPTURING;
    snprintf(s_records[1].id, sizeof(s_records[1].id), "host-capture-test");
    s_records[1].rolling_crc = 0;
    s_records[1].total_bytes = 0;
    s_records[1].next_sequence = 0;
    s_records[1].finalized = false;
    s_records[1].complete = false;
    s_current_record = 1;
    s_partial_len = 0;
    s_capture_failed = false;
    for (int block = 0; block < CAPTURE_SLOT_COUNT + 1; ++block) {
        for (int read = 0; read < AUDIO_PCM_BLOCK_BYTES / (CAPTURE_READ_BYTES / 2); ++read) {
            capture_samples(words, CAPTURE_READ_BYTES / 8U, s_pcm_buffer,
                            s_capture_epoch);
        }
        if (block < CAPTURE_SLOT_COUNT) {
            if (!expect(s_current_record == 1 &&
                        s_records[1].next_sequence == (uint64_t)block + 1,
                        "each 16 KiB block advances one durable network sequence")) return 1;
        }
    }
    if (!expect(s_current_record == -1 && s_records[1].finalized &&
                !s_records[1].complete && s_records[1].next_sequence == CAPTURE_SLOT_COUNT &&
                s_records[1].total_bytes == CAPTURE_RING_BYTES && s_partial_len == 0,
                "16 KiB blocks preserve the complete 2 MiB ring and mark only overflow data incomplete")) return 1;

    uint8_t first_block[AUDIO_PCM_BLOCK_BYTES];
    audio_pcm_chunk_metadata_t first_metadata = {0};
    if (!expect(audio_capture_fetch_chunk(s_records[1].id, 0, first_block,
                                          &first_metadata) == AUDIO_CHUNK_OK &&
                first_metadata.sequence == 0 && first_metadata.offset == 0 &&
                first_metadata.length == AUDIO_PCM_BLOCK_BYTES &&
                first_metadata.crc32 == expected_crc32(first_block, sizeof(first_block)),
                "sequence zero retains aligned PCM, offset, and matching CRC after overflow")) return 1;
    /* Batch reads confirm only blocks before the requested sequence. The
     * returned batch must remain available for retry until the next request
     * advances the durable checkpoint. */
    static uint8_t batch_buffer[AUDIO_PCM_MAX_BATCH_BLOCKS * AUDIO_PCM_BLOCK_BYTES];
    audio_pcm_chunk_metadata_t batch_metadata = {0};
    uint8_t batch_count = 0;
    if (!expect(audio_capture_fetch_blocks(s_records[1].id, 0,
                                           AUDIO_PCM_MAX_BATCH_BLOCKS,
                                           batch_buffer, sizeof(batch_buffer),
                                           &batch_metadata, &batch_count) == AUDIO_CHUNK_OK &&
                batch_count == AUDIO_PCM_MAX_BATCH_BLOCKS &&
                batch_metadata.sequence == 0 && batch_metadata.offset == 0 &&
                batch_metadata.length == sizeof(batch_buffer) &&
                batch_metadata.crc32 == expected_crc32(batch_buffer, sizeof(batch_buffer)) &&
                s_slots[0].used && s_slots[AUDIO_PCM_MAX_BATCH_BLOCKS - 1].used,
                "batch fetch returns aligned aggregate metadata without acknowledging its payload")) return 1;
    uint32_t first_batch_crc = batch_metadata.crc32;
    if (!expect(audio_capture_fetch_blocks(s_records[1].id, 0,
                                           AUDIO_PCM_MAX_BATCH_BLOCKS,
                                           batch_buffer, sizeof(batch_buffer),
                                           &batch_metadata, &batch_count) == AUDIO_CHUNK_OK &&
                batch_count == AUDIO_PCM_MAX_BATCH_BLOCKS &&
                batch_metadata.crc32 == first_batch_crc,
                "retrying the same unacknowledged batch returns identical payload integrity")) return 1;
    if (!expect(audio_capture_fetch_blocks(s_records[1].id, 2,
                                           AUDIO_PCM_MAX_BATCH_BLOCKS,
                                           batch_buffer, sizeof(batch_buffer),
                                           &batch_metadata, &batch_count) == AUDIO_CHUNK_OK &&
                batch_count == AUDIO_PCM_MAX_BATCH_BLOCKS &&
                batch_metadata.sequence == 2 &&
                batch_metadata.offset == 2U * AUDIO_PCM_BLOCK_BYTES &&
                !s_slots[0].used && !s_slots[1].used && s_slots[2].used &&
                batch_metadata.crc32 == expected_crc32(batch_buffer,
                                                        batch_metadata.length),
                "advancing the checkpoint frees only earlier blocks and preserves the current batch")) return 1;
    if (!expect(audio_capture_fetch_blocks(s_records[1].id, 0, 1,
                                           first_block, sizeof(first_block),
                                           &first_metadata, &batch_count) == AUDIO_CHUNK_EXPIRED,
                "a sequence older than the confirmed checkpoint is expired")) return 1;
    if (!expect(audio_capture_fetch_blocks(s_records[1].id,
                                           s_records[1].next_sequence + 1, 1,
                                           first_block, sizeof(first_block),
                                           &first_metadata, &batch_count) == AUDIO_CHUNK_INVALID,
                "a sequence beyond the durable capture boundary is rejected")) return 1;
    if (!expect(audio_capture_fetch_blocks(s_records[1].id, 2, 2,
                                           first_block, sizeof(first_block),
                                           &first_metadata, &batch_count) == AUDIO_CHUNK_INVALID,
                "batch fetch requires capacity for the requested maximum")) return 1;
    uint8_t last_block[AUDIO_PCM_BLOCK_BYTES];
    audio_pcm_chunk_metadata_t last_metadata = {0};
    if (!expect(audio_capture_fetch_chunk(s_records[1].id,
                                          CAPTURE_SLOT_COUNT - 1,
                                          last_block, &last_metadata) == AUDIO_CHUNK_OK &&
                last_metadata.sequence == CAPTURE_SLOT_COUNT - 1 &&
                last_metadata.offset == CAPTURE_RING_BYTES - AUDIO_PCM_BLOCK_BYTES &&
                last_metadata.length == AUDIO_PCM_BLOCK_BYTES &&
                last_metadata.crc32 == expected_crc32(last_block, sizeof(last_block)),
                "last pre-overflow block remains available with the expected offset and CRC")) return 1;

    /* A short pause block must stand alone; following full blocks cannot be
     * concatenated because the client advances sequence by block count. */
    memset(s_slots, 0, sizeof(s_slots));
    s_records[3].used = true;
    s_records[3].state = AUDIO_RECORDING_CAPTURING;
    snprintf(s_records[3].id, sizeof(s_records[3].id), "host-short-batch");
    s_records[3].total_bytes = 0;
    s_records[3].next_sequence = 0;
    s_records[3].rolling_crc = 0;
    s_records[3].first_sequence = 0;
    s_records[3].finalized = false;
    s_records[3].complete = false;
    s_records[3].error[0] = '\0';
    s_current_record = 3;
    s_partial_len = 0;
    s_capture_failed = false;
    capture_samples(words, CAPTURE_READ_BYTES / 8U, s_pcm_buffer, s_capture_epoch);
    capture_samples(words, CAPTURE_READ_BYTES / 8U, s_pcm_buffer, s_capture_epoch);
    if (!expect(audio_capture_pause(NULL) == ESP_OK &&
                s_records[3].next_sequence == 1,
                "pause flushes a short aligned PCM block")) return 1;
    if (!expect(audio_capture_resume(NULL) == ESP_OK,
                "capture can resume after the short pause block")) return 1;
    for (int read = 0; read < AUDIO_PCM_BLOCK_BYTES / (CAPTURE_READ_BYTES / 2); ++read) {
        capture_samples(words, CAPTURE_READ_BYTES / 8U, s_pcm_buffer, s_capture_epoch);
    }
    if (!expect(audio_capture_fetch_blocks(s_records[3].id, 0,
                                           AUDIO_PCM_MAX_BATCH_BLOCKS,
                                           batch_buffer, sizeof(batch_buffer),
                                           &batch_metadata, &batch_count) == AUDIO_CHUNK_OK &&
                batch_count == 1 && batch_metadata.length == 2U *
                    (CAPTURE_READ_BYTES / 2U) && batch_metadata.sequence == 0 &&
                s_slots[1].used,
                "short blocks are returned alone without consuming the following full block")) return 1;
    if (!expect(audio_capture_fetch_blocks(s_records[3].id, 1,
                                           AUDIO_PCM_MAX_BATCH_BLOCKS,
                                           batch_buffer, sizeof(batch_buffer),
                                           &batch_metadata, &batch_count) == AUDIO_CHUNK_OK &&
                batch_count == 1 && batch_metadata.length == AUDIO_PCM_BLOCK_BYTES &&
                batch_metadata.offset == 2U * (CAPTURE_READ_BYTES / 2U),
                "the full block after a pause retains its sequence and byte offset")) return 1;

    /* Run sixty seconds of production PCM ingest and ACK complete chunks as a
     * phone client does. This verifies ring reuse and exact final integrity;
     * it does not model or claim over-the-air throughput. */
    memset(s_slots, 0, sizeof(s_slots));
    s_records[2].used = true;
    s_records[2].state = AUDIO_RECORDING_CAPTURING;
    snprintf(s_records[2].id, sizeof(s_records[2].id), "host-long-recording");
    s_records[2].total_bytes = 0;
    s_records[2].next_sequence = 0;
    s_records[2].rolling_crc = 0;
    s_records[2].finalized = false;
    s_records[2].complete = false;
    s_records[2].error[0] = '\0';
    s_current_record = 2;
    s_partial_len = 0;
    s_capture_failed = false;
    uint64_t pcm_bytes_remaining = 60ULL * AUDIO_PCM_SAMPLE_RATE * 4ULL;
    uint64_t fetched_sequence = 0;
    uint32_t received_crc = 0;
    uint64_t received_bytes = 0;
    uint8_t chunk_buffer[AUDIO_PCM_BLOCK_BYTES];
    audio_pcm_chunk_metadata_t chunk_metadata = {0};
    while (pcm_bytes_remaining > 0) {
        size_t frames = (size_t)(pcm_bytes_remaining / 4U);
        if (frames > CAPTURE_READ_BYTES / 8U) frames = CAPTURE_READ_BYTES / 8U;
        capture_samples(words, frames, s_pcm_buffer, s_capture_epoch);
        uint64_t input_bytes = (uint64_t)frames * 4U;
        pcm_bytes_remaining -= input_bytes;
        while (fetched_sequence < s_records[2].next_sequence) {
            if (!expect(audio_capture_fetch_blocks(s_records[2].id, fetched_sequence,
                                                  AUDIO_PCM_MAX_BATCH_BLOCKS,
                                                  batch_buffer, sizeof(batch_buffer),
                                                  &batch_metadata, &batch_count) ==
                        AUDIO_CHUNK_OK &&
                        batch_count > 0 && batch_metadata.sequence == fetched_sequence &&
                        batch_metadata.offset == received_bytes &&
                        batch_metadata.length > 0 &&
                        batch_metadata.crc32 == expected_crc32(batch_buffer,
                                                               batch_metadata.length),
                        "long capture returns durable batched PCM in order")) return 1;
            received_crc = esp_crc32_le(received_crc, batch_buffer,
                                        batch_metadata.length);
            received_bytes += batch_metadata.length;
            fetched_sequence += batch_count;
        }
    }
    if (!expect(audio_capture_finish(NULL) == ESP_OK,
                "long production capture finalizes without overflow when chunks are ACKed")) return 1;
    while (fetched_sequence < s_records[2].next_sequence) {
        if (!expect(audio_capture_fetch_blocks(s_records[2].id, fetched_sequence,
                                               AUDIO_PCM_MAX_BATCH_BLOCKS,
                                               batch_buffer, sizeof(batch_buffer),
                                               &batch_metadata, &batch_count) ==
                    AUDIO_CHUNK_OK && batch_count > 0 &&
                    batch_metadata.offset == received_bytes &&
                    batch_metadata.crc32 == expected_crc32(batch_buffer,
                                                           batch_metadata.length),
                    "final partial block remains aligned and fetchable in its batch")) return 1;
        received_crc = esp_crc32_le(received_crc, batch_buffer, batch_metadata.length);
        received_bytes += batch_metadata.length;
        fetched_sequence += batch_count;
    }
    if (!expect(audio_capture_fetch_chunk(s_records[2].id, fetched_sequence,
                                          chunk_buffer, &chunk_metadata) ==
                AUDIO_CHUNK_NOT_READY &&
                s_records[2].state == AUDIO_RECORDING_COMPLETE &&
                s_records[2].complete &&
                s_records[2].total_bytes == 60ULL * AUDIO_PCM_SAMPLE_RATE * 4ULL &&
                received_bytes == s_records[2].total_bytes &&
                received_crc == s_records[2].final_crc,
                "sixty-second capture reuses the ring and preserves final byte count and CRC")) return 1;

    uint64_t single_block_overflow_frame = 0;
    uint64_t single_received_bytes = 0;
    uint32_t single_received_crc = 0;
    if (!expect(run_backpressure_simulation(0, 1, 60,
                                            &single_block_overflow_frame,
                                            &single_received_bytes,
                                            &single_received_crc),
                "single-block 400 ms backpressure simulation completes")) return 1;
    if (!expect(single_block_overflow_frame >= 15ULL * AUDIO_PCM_SAMPLE_RATE &&
                single_block_overflow_frame <= 17ULL * AUDIO_PCM_SAMPLE_RATE &&
                s_records[0].state == AUDIO_RECORDING_INCOMPLETE &&
                !s_records[0].complete && s_records[0].total_bytes > 0 &&
                s_records[0].total_bytes == single_received_bytes &&
                s_records[0].final_crc == single_received_crc,
                "single-block sync writes overflow the 2 MiB ring at about 16 seconds with intact retained CRC")) return 1;

    uint64_t batch_received_bytes = 0;
    uint32_t batch_received_crc = 0;
    if (!expect(run_backpressure_simulation(3, AUDIO_PCM_MAX_BATCH_BLOCKS, 60, NULL,
                                           &batch_received_bytes, &batch_received_crc),
                "16-block 400 ms backpressure simulation completes")) return 1;
    if (!expect(s_records[3].state == AUDIO_RECORDING_COMPLETE &&
                s_records[3].complete &&
                s_records[3].total_bytes == 60ULL * AUDIO_PCM_SAMPLE_RATE * 4ULL &&
                s_records[3].total_bytes == batch_received_bytes &&
                s_records[3].final_crc == batch_received_crc,
                "16-block requests survive 60 seconds of the same sync delay with exact final bytes and CRC")) return 1;
    puts("PASS: production audio_capture.c batching, 400 ms backpressure, 60-second integrity, and overflow retention");
    return 0;
}
