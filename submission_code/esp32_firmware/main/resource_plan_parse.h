#ifndef RESOURCE_PLAN_PARSE_H
#define RESOURCE_PLAN_PARSE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool resource_plan_parse_sample_csv(const char *text, size_t length,
                                    uint16_t **sample_ids, size_t *count);
bool resource_plan_parse_crc32(const char *text, uint32_t *crc32);

#endif
