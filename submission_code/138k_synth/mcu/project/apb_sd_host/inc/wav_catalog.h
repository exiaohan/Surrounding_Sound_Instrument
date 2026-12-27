#ifndef WAV_CATALOG_H
#define WAV_CATALOG_H
#include "ff.h"
#include <stdint.h>
#define WAV_PATH_SIZE 1024U
#define WAV_DIRECTORY_DEPTH 64U
typedef struct {
    uint32_t count,preferred_index;
    char path[WAV_PATH_SIZE];
} WavCatalog;
/* wanted=0 enumerates all; wanted>0 stops after finding that 1-based ID.
   No fixed song-count limit. Paths are FatFs short-name aliases. */
FRESULT wav_catalog_scan(uint32_t wanted,const char *preferred,int list,WavCatalog *result);
#endif
