#ifndef MIDI_DIN_RX_H
#define MIDI_DIN_RX_H
#include <stdint.h>
#define MIDI_DIN_RX_SIZE 512U
void midi_din_rx_reset(void);
void midi_din_rx_push(uint8_t byte);
void midi_din_rx_overflow(void);
/* Caller masks the producer IRQ. -1 empty, -2 discarded after overflow. */
int midi_din_rx_pop(void);
uint32_t midi_din_rx_drops(void);
#endif
