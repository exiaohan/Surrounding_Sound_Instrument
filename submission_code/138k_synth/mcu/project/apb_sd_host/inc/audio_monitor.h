#ifndef AUDIO_MONITOR_H
#define AUDIO_MONITOR_H
#include <stdint.h>
void audio_monitor_begin(void);
/* Call after servicing MIDI; does not wait for UART TX or change playback. */
void audio_monitor_poll(uint32_t rx_errors);
#endif
