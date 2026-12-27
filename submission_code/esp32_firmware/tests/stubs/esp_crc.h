#ifndef HOST_ESP_CRC_H
#define HOST_ESP_CRC_H
#include <stdint.h>
uint32_t esp_crc32_le(uint32_t crc, const uint8_t *data, uint32_t length);
#endif
