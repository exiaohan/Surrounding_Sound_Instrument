#ifndef DDR_AUDIO_H
#define DDR_AUDIO_H
#include <stdint.h>
#define DDR_AUDIO_DATA_OFFSET 4096UL
#define DDR_AUDIO_DMA_BASE 0x80000000UL
#define DDR_AUDIO_SD_BUFFER_WORDS 8192UL
#define DDR_AUDIO_SD_BATCH_WORDS 8064UL
/* Aligned manual bursts; reads may pause an idle, burst-aligned SD loader.
 * They never change PCM length, CRC or verification accounting. */
int ddr_audio_read_block(uint32_t offset,uint32_t words[8]);
int ddr_audio_write_block(uint32_t offset,const uint32_t words[8]);
int ddr_audio_sd_buffer_begin(uint32_t words,int big_endian);
int ddr_audio_sd_buffer_wait(uint32_t words);
int ddr_audio_sd_buffer_abort(void);
int ddr_audio_init(void);
uint32_t ddr_audio_capacity(void);
uint32_t ddr_audio_error(void);
int ddr_audio_stop(void);
/* Abort an unfinished load before metadata writes; ordinary stop preserves CRC. */
int ddr_audio_abort_load(void);
int ddr_audio_load_begin(uint32_t frames);
int ddr_audio_load_begin_at(uint32_t frames,uint32_t offset);
int ddr_audio_put(uint32_t frame);
int ddr_audio_put_frames(const uint32_t *frames,uint32_t count);
int ddr_audio_sd_fifo(uint32_t words,int big_endian); /* official DMA, fixed SD RX source */
int ddr_audio_finish_load(void);
int ddr_audio_accept_readback(uint32_t frames,uint32_t crc);
int ddr_audio_verify_step(void); /* 0=busy, 1=CRC match, -1=error */
uint32_t ddr_audio_verified_frames(void);
uint32_t ddr_audio_crc(void);
int ddr_audio_start(int loop);
int ddr_audio_done(void);
int ddr_audio_fault(void);
#endif
