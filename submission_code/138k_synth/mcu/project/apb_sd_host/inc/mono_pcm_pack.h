#ifndef MONO_PCM_PACK_H
#define MONO_PCM_PACK_H
#include <stdint.h>
typedef struct { uint32_t frames,words; uint16_t low,held; uint8_t have_low,have_held; } MonoPcmPack;
static void mono_pcm_pack_init(MonoPcmPack *p) { p->frames=0;p->words=0;p->low=0;p->held=0;p->have_low=0;p->have_held=0; }
/* Pack little-endian PCM16 mono as two consecutive source frames per DDR word.
 * Capacity is expressed in uint32 words; callers may feed arbitrarily sized
 * fragments, including an odd trailing byte between FAT callbacks. */
static int mono_pcm_pack_bytes(MonoPcmPack *p,const uint8_t *src,unsigned bytes,uint32_t *dst,unsigned capacity,unsigned *written) {
 unsigned i=0,n=0;if(!p||(!src&&bytes)||!dst||!written)return -1;
 while(i<bytes) {
  uint16_t sample;
  if(!p->have_low) { p->low=src[i++];p->have_low=1;if(i==bytes)break; }
  sample=(uint16_t)(p->low|((uint16_t)src[i++]<<8));p->have_low=0;
  if(!p->have_held) { p->held=sample;p->have_held=1; }
  else { if(n>=capacity)return -1;dst[n++]=(uint32_t)p->held|((uint32_t)sample<<16);p->have_held=0;p->words++; }
  p->frames++;
 }
 *written=n;return 0;
}
/* Each sample occupies a 32-byte burst multiple (16 mono frames). */
static int mono_pcm_pack_finish(MonoPcmPack *p,uint32_t *dst,unsigned capacity,unsigned *written) {
 unsigned n=0,target_frames,target_words;if(!p||!dst||!written||p->have_low)return -1;
 target_frames=(p->frames+15U)&~15U;target_words=target_frames/2U;
 if(p->have_held) { if(n>=capacity)return -1;dst[n++]=(uint32_t)p->held;p->have_held=0;p->words++; }
 while(p->words<target_words) { if(n>=capacity)return -1;dst[n++]=0;p->words++; }
 p->frames=target_frames;
 *written=n;return 0;
}
#endif
