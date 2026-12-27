#ifndef STEREO_WIDTH_H
#define STEREO_WIDTH_H
#include <stdint.h>
int stereo_width_init(void);
int stereo_width_midi(uint8_t status,uint8_t a,uint8_t b);
unsigned stereo_width_coefficient(unsigned value);
#endif
