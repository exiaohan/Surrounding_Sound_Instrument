#ifndef MUSIC_FORMAT_H
#define MUSIC_FORMAT_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include "esp_err.h"

#define MUSIC_FORMAT_HEADER_SIZE 24U
#define MUSIC_FORMAT_EVENT_SIZE 12U
#define MUSIC_FORMAT_RAW_INDEX_SIZE 16U
#define MUSIC_FORMAT_VERSION 2U

typedef struct {
    uint64_t time_us;
    uint32_t length;
    const uint8_t *message;
} music_event_t;

typedef struct {
    const uint8_t *container;
    size_t size;
    uint32_t event_count;
    uint64_t duration_us;
    bool extended_midi;
} music_format_view_t;

/* Validates FPM2 channel events and indexed FPM3 raw MIDI events. */
esp_err_t music_format_validate(const uint8_t *data, size_t size,
                                music_format_view_t *view);

/* Safe accessors; caller must pass a validated view and in-range index. */
esp_err_t music_format_get_event(const music_format_view_t *view,
                                 uint32_t index, music_event_t *event);

#endif
