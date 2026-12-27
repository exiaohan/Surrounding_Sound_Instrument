#include <string.h>
#include "unity.h"
#include "music_format.h"

static uint8_t file_bytes[MUSIC_FORMAT_HEADER_SIZE + 3 * MUSIC_FORMAT_EVENT_SIZE];

static void put_le16(uint8_t *p, uint16_t value)
{
    p[0] = (uint8_t)value;
    p[1] = (uint8_t)(value >> 8);
}

static void put_le32(uint8_t *p, uint32_t value)
{
    for (unsigned i = 0; i < 4; ++i) p[i] = (uint8_t)(value >> (8U * i));
}

static void put_le64(uint8_t *p, uint64_t value)
{
    for (unsigned i = 0; i < 8; ++i) p[i] = (uint8_t)(value >> (8U * i));
}

static void set_event(unsigned index, uint64_t time_us, uint8_t length,
                      uint8_t a, uint8_t b, uint8_t c)
{
    uint8_t *p = file_bytes + MUSIC_FORMAT_HEADER_SIZE + index * MUSIC_FORMAT_EVENT_SIZE;
    memset(p, 0, MUSIC_FORMAT_EVENT_SIZE);
    put_le64(p, time_us);
    p[8] = length;
    p[9] = a;
    p[10] = b;
    p[11] = c;
}

static size_t make_valid(void)
{
    memset(file_bytes, 0, sizeof(file_bytes));
    memcpy(file_bytes, "FPM2", 4);
    put_le16(file_bytes + 4, MUSIC_FORMAT_VERSION);
    put_le16(file_bytes + 6, MUSIC_FORMAT_HEADER_SIZE);
    put_le32(file_bytes + 8, 3);
    put_le64(file_bytes + 12, 2000000);
    set_event(0, 0, 2, 0xC0, 5, 0);       /* program change */
    set_event(1, 1000000, 3, 0x90, 60, 100); /* note on */
    set_event(2, 2000000, 3, 0x80, 60, 0); /* note off at duration */
    return MUSIC_FORMAT_HEADER_SIZE + 3 * MUSIC_FORMAT_EVENT_SIZE;
}

TEST_CASE("FPM2 validates and exposes fixed-size MIDI events", "[music_format]")
{
    music_format_view_t view;
    music_event_t event;
    size_t size = make_valid();
    TEST_ASSERT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    TEST_ASSERT_EQUAL_UINT32(3, view.event_count);
    TEST_ASSERT_EQUAL_UINT64(2000000, view.duration_us);
    TEST_ASSERT_EQUAL(ESP_OK, music_format_get_event(&view, 0, &event));
    TEST_ASSERT_EQUAL_UINT8(2, event.length);
    TEST_ASSERT_EQUAL_UINT8(0xC0, event.message[0]);
    TEST_ASSERT_EQUAL_UINT8(5, event.message[1]);
    TEST_ASSERT_EQUAL_UINT8(0, event.message[2]);
}

TEST_CASE("FPM2 rejects header, size, reserved and duration violations", "[music_format]")
{
    music_format_view_t view;
    size_t size = make_valid();
    file_bytes[0] = 'X';
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    put_le32(file_bytes + 20, 1);
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    put_le32(file_bytes + 8, 2);
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    put_le64(file_bytes + 12, 999999);
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size - 1, &view));
}

TEST_CASE("FPM2 rejects unsupported and malformed MIDI messages", "[music_format]")
{
    music_format_view_t view;
    size_t size = make_valid();
    uint8_t *second = file_bytes + MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_EVENT_SIZE;
    second[8] = 2; /* note-on cannot be a two-byte message */
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    second = file_bytes + MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_EVENT_SIZE;
    second[9] = 0xF0; /* SysEx/system status */
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    second = file_bytes + MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_EVENT_SIZE;
    second[10] = 0x80; /* MIDI data bytes must be seven-bit */
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
    make_valid();
    second = file_bytes + MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_EVENT_SIZE;
    put_le64(second, 1);
    uint8_t *third = second + MUSIC_FORMAT_EVENT_SIZE;
    put_le64(third, 0); /* timestamps are nondecreasing */
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(file_bytes, size, &view));
}

TEST_CASE("FPM3 indexes an arbitrary length SysEx event without truncation", "[music_format]")
{
    uint8_t raw[257];
    raw[0] = 0xF0;
    for (size_t i = 1; i < sizeof(raw) - 1; ++i) raw[i] = (uint8_t)(i & 0x7FU);
    raw[sizeof(raw) - 1] = 0xF7;
    uint8_t container[MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_RAW_INDEX_SIZE + sizeof(raw)] = {0};
    memcpy(container, "FPM3", 4);
    put_le16(container + 4, 3);
    put_le16(container + 6, MUSIC_FORMAT_HEADER_SIZE);
    put_le32(container + 8, 1);
    put_le64(container + 12, 900);
    put_le64(container + MUSIC_FORMAT_HEADER_SIZE, 900);
    put_le32(container + MUSIC_FORMAT_HEADER_SIZE + 8,
             MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_RAW_INDEX_SIZE);
    put_le32(container + MUSIC_FORMAT_HEADER_SIZE + 12, sizeof(raw));
    memcpy(container + MUSIC_FORMAT_HEADER_SIZE + MUSIC_FORMAT_RAW_INDEX_SIZE, raw, sizeof(raw));

    music_format_view_t view;
    music_event_t event;
    TEST_ASSERT_EQUAL(ESP_OK, music_format_validate(container, sizeof(container), &view));
    TEST_ASSERT_TRUE(view.extended_midi);
    TEST_ASSERT_EQUAL(ESP_OK, music_format_get_event(&view, 0, &event));
    TEST_ASSERT_EQUAL_UINT32(sizeof(raw), event.length);
    TEST_ASSERT_EQUAL_UINT8(0xF0, event.message[0]);
    TEST_ASSERT_EQUAL_UINT8(0xF7, event.message[event.length - 1]);
    TEST_ASSERT_EQUAL_MEMORY(raw, event.message, sizeof(raw));

    put_le32(container + MUSIC_FORMAT_HEADER_SIZE + 8, MUSIC_FORMAT_HEADER_SIZE);
    TEST_ASSERT_NOT_EQUAL(ESP_OK, music_format_validate(container, sizeof(container), &view));
}
