#ifndef RESOURCE_PREPARE_H
#define RESOURCE_PREPARE_H
#include <stdint.h>
#include "extra_sample_catalog.h"

#define RESOURCE_PREPARE_MAX_IDS 32U
#define RESOURCE_PREPARE_FRAME_MAX 80U
#define RESOURCE_PREPARE_CATALOG_LEGACY 1U
#define RESOURCE_PREPARE_CATALOG_EXTENDED 2U
#define RESOURCE_PREPARE_CATALOG_V3 3U
#define RESOURCE_PREPARE_CATALOG RESOURCE_PREPARE_CATALOG_V3
#define RESOURCE_PREPARE_BAD_CATALOG 2
#define RESOURCE_PREPARE_BAD_RESOURCE 3
#define RESOURCE_PREPARE_BAD_FRAME 5

typedef struct { uint64_t word[2]; } ResourceMask128;
typedef struct {
    uint8_t command,token[4],catalog[2],count,ids[RESOURCE_PREPARE_MAX_IDS][2];
    ResourceMask128 mask;
} ResourcePrepareRequest;
typedef struct { uint8_t state; } ResourcePrepareDemux;
typedef int (*ResourcePrepareTryPutc)(void *context,uint8_t byte);
typedef uint32_t (*ResourcePrepareMillis)(void *context);

static int resource_mask128_has(const ResourceMask128 *m,unsigned id) {
    return m && id<128U && !!(m->word[id>>6]&((uint64_t)1ULL<<(id&63U)));
}
static int resource_mask128_add(ResourceMask128 *m,unsigned id) {
    if(!m || id>=128U) return -1;
    m->word[id>>6]|=(uint64_t)1ULL<<(id&63U);return 0;
}
static int resource_mask128_equal(const ResourceMask128 *a,const ResourceMask128 *b) {
    return a && b && a->word[0]==b->word[0] && a->word[1]==b->word[1];
}
static int resource_mask128_contains(const ResourceMask128 *a,const ResourceMask128 *b) {
    return a && b && (a->word[0]&b->word[0])==b->word[0] &&
           (a->word[1]&b->word[1])==b->word[1];
}
static int resource_prepare_send(const uint8_t *frame,unsigned length,
                                ResourcePrepareTryPutc putc,ResourcePrepareMillis millis,
                                void *context,uint32_t timeout_ms) {
    uint32_t start=millis(context);unsigned i;
    for(i=0;i<length;i++) while(!putc(context,frame[i]))
        if((uint32_t)(millis(context)-start)>timeout_ms) return -1;
    return 0;
}
static unsigned resource_prepare_fm_filter(ResourcePrepareDemux *demux,unsigned source,
                                           uint8_t byte,uint8_t out[2]) {
    if(source!=2) { out[0]=byte;return 1; }
    if(byte==0xf0) { demux->state=1;return 0; }
    if(demux->state==1) {
        if(byte==0x7d) { demux->state=2;return 0; }
        out[0]=0xf0;out[1]=byte;demux->state=(byte==0xf7 || byte==0xf6) ? 0 : 3;return 2;
    }
    if(demux->state==2) {
        if(byte==0xf7 || byte==0xf6) demux->state=0;
        return 0;
    }
    out[0]=byte;
    if(demux->state==3 && (byte==0xf7 || byte==0xf6)) demux->state=0;
    return 1;
}
static int resource_prepare_decode(const uint8_t *frame,unsigned length,
                                   ResourcePrepareRequest *request) {
    unsigned i,sum=0,id,last=0;uint32_t catalog;
    if(!frame || !request) return RESOURCE_PREPARE_BAD_FRAME;
    request->command=0;request->count=0;request->mask.word[0]=request->mask.word[1]=0;
    for(i=0;i<4;i++) request->token[i]=length>6+i ? frame[6+i] : 0;
    for(i=0;i<2;i++) request->catalog[i]=length>10+i ? frame[10+i] : 0;
    if(length>12) request->count=frame[12];
    if(request->count<=RESOURCE_PREPARE_MAX_IDS && length>=15 &&
       length==15U+2U*request->count)
        for(i=0;i<request->count;i++) {
            request->ids[i][0]=frame[13+2*i];request->ids[i][1]=frame[14+2*i];
        }
    else request->count=0;
    if(length<15 || frame[0]!=0xf0 || frame[1]!=0x7d || frame[2]!=0x46 ||
       frame[3]!=0x50 || frame[4]!=1 || frame[length-1]!=0xf7 ||
       length!=15U+2U*(length>12 ? frame[12] : 0U) ||
       (length>12 && frame[12]>RESOURCE_PREPARE_MAX_IDS)) return RESOURCE_PREPARE_BAD_FRAME;
    for(i=1;i<length-1;i++) if(frame[i]&0x80U) return RESOURCE_PREPARE_BAD_FRAME;
    for(i=1;i<length-1;i++) sum=(sum+frame[i])&127U;
    if(sum) return RESOURCE_PREPARE_BAD_FRAME;
    request->command=frame[5];catalog=request->catalog[0]|((uint32_t)request->catalog[1]<<7);
    if(catalog!=RESOURCE_PREPARE_CATALOG_LEGACY && catalog!=RESOURCE_PREPARE_CATALOG_EXTENDED &&
       catalog!=RESOURCE_PREPARE_CATALOG_V3) return RESOURCE_PREPARE_BAD_CATALOG;
    if(request->command!=1 && request->command!=2) return RESOURCE_PREPARE_BAD_FRAME;
    for(i=0;i<request->count;i++) {
        id=request->ids[i][0]|((unsigned)request->ids[i][1]<<7);
        if((catalog==RESOURCE_PREPARE_CATALOG_LEGACY && id>=13U) ||
           (catalog==RESOURCE_PREPARE_CATALOG_EXTENDED && id>=13U+EXTRA_RESOURCE_COUNT) ||
           (catalog==RESOURCE_PREPARE_CATALOG_V3 && id>=128U) || (i && id<=last) ||
           resource_mask128_add(&request->mask,id)) return RESOURCE_PREPARE_BAD_RESOURCE;
        last=id;
    }
    return 0;
}
static unsigned resource_prepare_encode(const ResourcePrepareRequest *request,
                                        unsigned state,uint8_t out[RESOURCE_PREPARE_FRAME_MAX]) {
    unsigned i,n=0,sum=0;
    out[n++]=0xf0;out[n++]=0x7d;out[n++]=0x46;out[n++]=0x50;out[n++]=1;out[n++]=0x41;
    for(i=0;i<4;i++) out[n++]=request->token[i];
    for(i=0;i<2;i++) out[n++]=request->catalog[i];
    out[n++]=(uint8_t)state;out[n++]=request->count;
    for(i=0;i<request->count;i++) { out[n++]=request->ids[i][0];out[n++]=request->ids[i][1]; }
    for(i=1;i<n;i++) sum=(sum+out[i])&127U;
    out[n++]=(uint8_t)((128U-sum)&127U);out[n++]=0xf7;return n;
}
static int resource_prepare_is_loaded(int drums_ready,const ResourceMask128 *loaded,
                                      const ResourceMask128 *requested) {
    return drums_ready && resource_mask128_contains(loaded,requested);
}
static int resource_prepare_is_cached(const ResourceMask128 *loaded,const ResourceMask128 *requested) {
    return resource_mask128_equal(loaded,requested);
}
static void resource_prepare_commit(ResourceMask128 *loaded,const ResourceMask128 *requested,int success) {
    if(success && loaded && requested) *loaded=*requested;
    else if(loaded) loaded->word[0]=loaded->word[1]=0;
}
#endif
