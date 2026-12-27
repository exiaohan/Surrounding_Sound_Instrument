#ifndef RESOURCE_PREPARE_V2_H
#define RESOURCE_PREPARE_V2_H
/* Catalog-4 sparse staging primitives. Header-only to keep the old v1
 * decoder/linkage and its on-wire format untouched. */
#include <stdint.h>
#include <string.h>
#define RP2_FRAME_MAX 240U
#define RP2_MAX_RESOURCES 32U
#define RP2_ID_COUNT 16384U
#define RP2_MAX_CHUNK 96U
#define RP2_BITMAP_BYTES 2048U
enum { RP2_READY=0,RP2_BUSY=1,RP2_BAD_CATALOG=2,RP2_BAD_RESOURCE=3,
       RP2_LOAD_FAILED=4,RP2_BAD_FRAME=5,RP2_NOT_PREPARED=6,RP2_BAD_PLAN=7 };
typedef struct {
 uint8_t command,nonce[4],catalog[2],sequence[2],flags,total[2],crc[5],count;
 uint16_t ids[RP2_MAX_CHUNK];
} ResourcePrepareV2Request;
typedef struct {
 uint8_t bitmap[RP2_BITMAP_BYTES]; uint16_t resources[RP2_MAX_RESOURCES];
 uint8_t resource_count,flags,nonce[4]; uint16_t next_sequence,last_sequence,last_count,last_sample_id;
 uint16_t last_ids[RP2_MAX_CHUNK]; uint32_t expected_crc,actual_crc;
 uint16_t total,seen; uint8_t begun,committed;
} ResourcePrepareV2Stage;
static uint16_t rp2_u14(const uint8_t *p) { return (uint16_t)(p[0]|((uint16_t)p[1]<<7)); }
static uint32_t rp2_u35(const uint8_t *p) { return (uint32_t)p[0]|((uint32_t)p[1]<<7)|((uint32_t)p[2]<<14)|((uint32_t)p[3]<<21)|((uint32_t)p[4]<<28); }
static int rp2_decode(const uint8_t *f,unsigned n,ResourcePrepareV2Request *r) {
 unsigned i,sum=0,pos=23; uint8_t count;
 if(!r) return RP2_BAD_FRAME;memset(r,0,sizeof(*r));
 if(!f||n<25||n>RP2_FRAME_MAX||f[0]!=0xf0||f[1]!=0x7d||f[2]!=0x46||f[3]!=0x50||f[4]!=2||f[n-1]!=0xf7) return RP2_BAD_FRAME;
 for(i=1;i<n-1;i++) if(f[i]&0x80) return RP2_BAD_FRAME;
 count=f[22]; if(count>RP2_MAX_CHUNK||n!=25U+2U*count) return RP2_BAD_FRAME;
 r->command=f[5];memcpy(r->nonce,f+6,4);memcpy(r->catalog,f+10,2);memcpy(r->sequence,f+12,2);r->flags=f[14];memcpy(r->total,f+15,2);memcpy(r->crc,f+17,5);r->count=count;
 for(i=0;i<count;i++,pos+=2) { r->ids[i]=rp2_u14(f+pos); }
 for(i=1;i<n-1;i++) sum=(sum+f[i])&127U;
 if(sum||r->crc[4]>15U) return RP2_BAD_FRAME;
 if(rp2_u14(r->catalog)!=4U) return RP2_BAD_CATALOG;
 if(r->command<1||r->command>4) return RP2_BAD_FRAME;
 return RP2_READY;
}
static int rp2_has(const ResourcePrepareV2Stage *s,unsigned id) { return id<RP2_ID_COUNT && !!(s->bitmap[id>>3]&(1U<<(id&7))); }
static void rp2_set(ResourcePrepareV2Stage *s,unsigned id) { s->bitmap[id>>3]|=(uint8_t)(1U<<(id&7)); }
static uint32_t rp2_crc_byte(uint32_t c,uint8_t b) { unsigned k;c^=b;for(k=0;k<8;k++) c=(c>>1)^(0xedb88320UL&-(c&1U));return c; }
static uint32_t rp2_crc_add_id(uint32_t crc,uint16_t id) { crc=rp2_crc_byte(crc,(uint8_t)id);return rp2_crc_byte(crc,(uint8_t)(id>>8)); }
static int rp2_begin(ResourcePrepareV2Stage *s,const ResourcePrepareV2Request *r) {
 unsigned i,last=0;if(!s||!r||r->command!=1||rp2_u14(r->sequence)!=0||r->count>32) return RP2_BAD_FRAME;
 if(rp2_u14(r->total)>16383U || (r->flags&~3U)) return RP2_BAD_PLAN;
 for(i=0;i<r->count;i++) { if(r->ids[i]>159U||(i&&r->ids[i]<=last)) return RP2_BAD_RESOURCE;last=r->ids[i]; }
 if(s->begun && !s->committed && !memcmp(s->nonce,r->nonce,4) && s->flags==r->flags && s->total==rp2_u14(r->total) && s->expected_crc==rp2_u35(r->crc) && s->resource_count==r->count) {
  for(i=0;i<r->count;i++) if(s->resources[i]!=r->ids[i]) break;
  if(i==r->count) return RP2_READY;
 }
 memset(s,0,sizeof(*s));memcpy(s->nonce,r->nonce,4);s->resource_count=r->count;s->flags=r->flags;s->total=rp2_u14(r->total);s->expected_crc=rp2_u35(r->crc);s->actual_crc=0xffffffffUL;s->next_sequence=1;s->begun=1;
 for(i=0;i<r->count;i++)s->resources[i]=r->ids[i];return RP2_READY;
}
static int rp2_keys(ResourcePrepareV2Stage *s,const ResourcePrepareV2Request *r,
                    int (*member)(void *context,unsigned resource,unsigned sample),void *context) {
 unsigned i;uint16_t seq,last;
 if(!s||!r) return RP2_BAD_PLAN;last=s->last_sample_id;seq=rp2_u14(r->sequence);
 if(!s||!r||!s->begun||r->command!=2||memcmp(s->nonce,r->nonce,4)||r->flags!=s->flags||rp2_u14(r->total)!=s->total||rp2_u35(r->crc)!=s->expected_crc||!r->count||r->count>96) return RP2_BAD_PLAN;
 if(seq==s->last_sequence && s->last_count==r->count && seq!=0 && !memcmp(s->last_ids,r->ids,r->count*sizeof(uint16_t))) return RP2_READY;
 if(seq!=s->next_sequence||s->seen+r->count>s->total) return RP2_BAD_PLAN;
 for(i=0;i<r->count;i++) { unsigned id=r->ids[i],j,ok=0;if(id>=RP2_ID_COUNT||rp2_has(s,id)||(s->seen&&id<=last)||(i&&id<=r->ids[i-1])) return RP2_BAD_RESOURCE;
  for(j=0;j<s->resource_count;j++) if(member&&member(context,s->resources[j],id)) ok=1;
  if(!ok) return RP2_BAD_RESOURCE;last=(uint16_t)id;
 }
 last=s->last_sample_id;
 for(i=0;i<r->count;i++) { unsigned id=r->ids[i];rp2_set(s,id);s->actual_crc=rp2_crc_add_id(s->actual_crc,(uint16_t)id);last=(uint16_t)id; }
 memcpy(s->last_ids,r->ids,r->count*sizeof(uint16_t));s->last_count=r->count;s->last_sequence=seq;s->last_sample_id=last;s->next_sequence=(uint16_t)(seq+1);s->seen=(uint16_t)(s->seen+r->count);return RP2_READY;
}
static int rp2_validate_commit(const ResourcePrepareV2Stage *s,const ResourcePrepareV2Request *r) {
 unsigned i;if(!s||!r||!s->begun||r->command!=3||memcmp(s->nonce,r->nonce,4)||r->flags!=s->flags||r->count!=s->resource_count||rp2_u14(r->sequence)!=s->next_sequence||rp2_u14(r->total)!=s->total||rp2_u35(r->crc)!=s->expected_crc||s->seen!=s->total||~s->actual_crc!=s->expected_crc) return RP2_BAD_PLAN;
 for(i=0;i<r->count;i++) if(r->ids[i]!=s->resources[i]) return RP2_BAD_RESOURCE;
 return RP2_READY;
}
static unsigned rp2_encode(const ResourcePrepareV2Request *r,unsigned state,uint8_t *f,unsigned capacity) {
 unsigned i,n=0,sum=0;if(!r||!f||state>127||capacity<26U+2U*r->count||r->count>RP2_MAX_CHUNK)return 0;
 f[n++]=0xf0;f[n++]=0x7d;f[n++]=0x46;f[n++]=0x50;f[n++]=2;f[n++]=(uint8_t)(r->command|0x40U);
 memcpy(f+n,r->nonce,4);n+=4;memcpy(f+n,r->catalog,2);n+=2;memcpy(f+n,r->sequence,2);n+=2;f[n++]=r->flags;memcpy(f+n,r->total,2);n+=2;memcpy(f+n,r->crc,5);n+=5;f[n++]=r->count;
 for(i=0;i<r->count;i++){f[n++]=(uint8_t)(r->ids[i]&127U);f[n++]=(uint8_t)(r->ids[i]>>7);}
 f[n++]=(uint8_t)state;for(i=1;i<n;i++)sum=(sum+f[i])&127U;f[n++]=(uint8_t)((128U-sum)&127U);f[n++]=0xf7;return n;
}
#endif
