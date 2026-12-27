#ifndef WAV_H
#define WAV_H
#include <stdint.h>
#include "ff.h"
typedef struct {
    uint32_t rate,data_offset,data_bytes;
    /* Frame units, end exclusive; end==0 means no sustain loop. */
    uint32_t loop_start,loop_end;
    uint16_t channels,bits,block_align;
} WavInfo;
enum { WAV_OK, WAV_IO, WAV_CONTAINER, WAV_FORMAT, WAV_TRUNCATED };
int wav_read_info(FIL *file,WavInfo *info);
uint32_t wav_frame(const uint8_t *data,const WavInfo *info,unsigned gain_shift);
void wav_convert_frames(const uint8_t *data,const WavInfo *info,uint32_t *out,uint32_t count);
const char *wav_error_string(int error);
int wav_player_run(const char *path,int loop);
#endif
