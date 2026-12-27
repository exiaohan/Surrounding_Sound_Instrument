#ifndef NETWORK_DISPLAY_H
#define NETWORK_DISPLAY_H
#include <stdint.h>
int network_display_init(void);
void network_display_reset(void);
void network_display_midi(uint8_t status,uint8_t a,uint8_t b);
void network_display_poll(void);
#endif
