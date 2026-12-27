#ifndef MIDI_DEBUG_H
#define MIDI_DEBUG_H
#include <stdint.h>
void midi_debug_init(void);
void midi_debug_event(uint8_t status,uint8_t a,uint8_t b);
void midi_debug_pmod_event(uint8_t status,uint8_t a,uint8_t b);
void midi_debug_start(int playing);
/* Nonblocking: sends at most one UART0 byte per call. */
void midi_debug_poll(void);
#endif
