#include <string.h>
#include "app_config.h"
#include "music_format.h"

static uint16_t read_le16(const uint8_t *p)
{
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t read_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t read_le64(const uint8_t *p)
{
    return (uint64_t)read_le32(p) | ((uint64_t)read_le32(p + 4) << 32);
}

esp_err_t music_format_validate(const uint8_t *data, size_t size,
                                music_format_view_t *view)
{
    if (data == NULL || view == NULL || size < MUSIC_FORMAT_HEADER_SIZE ||
        size > APP_MAX_FILE_SIZE) {
        return ESP_ERR_INVALID_ARG;
    }
    bool extended = memcmp(data, "FPM3", 4) == 0;
    if ((!extended && memcmp(data, "FPM2", 4) != 0) ||
        read_le16(data + 4) != (extended ? 3U : MUSIC_FORMAT_VERSION) ||
        read_le16(data + 6) != MUSIC_FORMAT_HEADER_SIZE ||
        read_le32(data + 20) != 0) {
        return ESP_ERR_INVALID_RESPONSE;
    }

    uint32_t count = read_le32(data + 8);
    uint64_t duration = read_le64(data + 12);
    size_t event_size = extended ? MUSIC_FORMAT_RAW_INDEX_SIZE :
                                   MUSIC_FORMAT_EVENT_SIZE;
    if (duration > APP_MUSIC_MAX_DURATION_US ||
        count > (size - MUSIC_FORMAT_HEADER_SIZE) / event_size) {
        return ESP_ERR_INVALID_SIZE;
    }

    size_t data_offset = MUSIC_FORMAT_HEADER_SIZE + (size_t)count * event_size;
    if (!extended && ((size - MUSIC_FORMAT_HEADER_SIZE) % event_size != 0 ||
                      count != (size - MUSIC_FORMAT_HEADER_SIZE) / event_size)) {
        return ESP_ERR_INVALID_SIZE;
    }

    uint64_t previous_time = 0;
    const uint8_t *record = data + MUSIC_FORMAT_HEADER_SIZE;
    size_t expected_data_offset = data_offset;
    for (uint32_t i = 0; i < count; ++i, record += event_size) {
        uint64_t time = read_le64(record);
        uint32_t length;
        if (extended) {
            uint32_t offset = read_le32(record + 8);
            length = read_le32(record + 12);
            if (length == 0 || offset != expected_data_offset ||
                length > size - expected_data_offset) {
                return ESP_ERR_INVALID_RESPONSE;
            }
            expected_data_offset += length;
        } else {
            uint8_t status = record[9];
            if ((status & 0x80U) == 0 || status >= 0xF0U) {
                return ESP_ERR_INVALID_RESPONSE;
            }
            uint8_t expected_length = ((status & 0xE0U) == 0xC0U) ? 2U : 3U;
            length = record[8];
            if (length != expected_length) return ESP_ERR_INVALID_RESPONSE;
            if ((expected_length == 2U && (record[10] >= 0x80U || record[11] != 0)) ||
                (expected_length == 3U && (record[10] >= 0x80U || record[11] >= 0x80U))) {
                return ESP_ERR_INVALID_RESPONSE;
            }
        }
        if (time < previous_time || time > duration) return ESP_ERR_INVALID_RESPONSE;
        previous_time = time;
    }

    if (extended && expected_data_offset != size) return ESP_ERR_INVALID_SIZE;

    if (count != 0 && duration < previous_time) {
        return ESP_ERR_INVALID_RESPONSE;
    }
    view->container = data;
    view->size = size;
    view->event_count = count;
    view->duration_us = duration;
    view->extended_midi = extended;
    return ESP_OK;
}

esp_err_t music_format_get_event(const music_format_view_t *view,
                                 uint32_t index, music_event_t *event)
{
    if (view == NULL || view->container == NULL || event == NULL ||
        index >= view->event_count) {
        return ESP_ERR_INVALID_ARG;
    }
    const uint8_t *p = view->container + MUSIC_FORMAT_HEADER_SIZE;
    if (view->extended_midi) {
        p += (size_t)index * MUSIC_FORMAT_RAW_INDEX_SIZE;
        event->time_us = read_le64(p);
        event->length = read_le32(p + 12);
        event->message = view->container + read_le32(p + 8);
    } else {
        p += (size_t)index * MUSIC_FORMAT_EVENT_SIZE;
        event->time_us = read_le64(p);
        event->length = p[8];
        event->message = p + 9;
    }
    return ESP_OK;
}
