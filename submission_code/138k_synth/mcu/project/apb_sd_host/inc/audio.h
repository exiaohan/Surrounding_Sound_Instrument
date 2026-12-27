#ifndef AUDIO_H
#define AUDIO_H
#include <stdint.h>
int audio_init(uint32_t rate);
uint32_t audio_level(void);
uint32_t audio_capacity(void);
uint32_t audio_underruns(void);
uint32_t audio_frames(void);
uint32_t audio_clock_status(void);
uint32_t audio_bclk_count(void);
uint32_t audio_cdc_faults(void);
/* On AUF8 the APB CPU word adapter supplies FL/FR only. Production may enable
 * CPU_HEADPHONE_COPY in the transport to mirror those samples to HL/HR for
 * legacy fallback playback. Its DMA stream requires a full packed 256-bit
 * 8xS24 frame from the FPGA scene path. */
void audio_put(uint32_t frame);
void audio_start(void);
void audio_stop(void);
void audio_pause(void);
void audio_resume(void);
void audio_set_gain(unsigned shift);
void audio_set_dma(int enabled);
#endif
