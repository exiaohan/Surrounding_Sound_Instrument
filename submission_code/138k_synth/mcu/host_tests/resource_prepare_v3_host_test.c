#include <stdio.h>
#include <string.h>
#include "resource_prepare.h"
#include "resource_catalog_v3_candidate.h"
#include "resource_catalog_v3_generated.h"

static void put7(unsigned value,unsigned char *frame,unsigned *index) {
    frame[(*index)++]=(unsigned char)(value&127U);
    frame[(*index)++]=(unsigned char)((value>>7)&127U);
}

static unsigned make_request(unsigned catalog,const unsigned *ids,unsigned count,
                             unsigned char *frame) {
    unsigned i,n=0,sum=0;
    frame[n++]=0xf0;frame[n++]=0x7d;frame[n++]=0x46;frame[n++]=0x50;
    frame[n++]=1;frame[n++]=1;frame[n++]=1;frame[n++]=2;frame[n++]=3;frame[n++]=4;
    put7(catalog,frame,&n);frame[n++]=(unsigned char)count;
    for(i=0;i<count;i++) put7(ids[i],frame,&n);
    for(i=1;i<n;i++) sum=(sum+frame[i])&127U;
    frame[n++]=(unsigned char)((128U-sum)&127U);frame[n++]=0xf7;
    return n;
}

static int check(unsigned catalog,const unsigned *ids,unsigned count,int expected) {
    unsigned char frame[RESOURCE_PREPARE_FRAME_MAX];ResourcePrepareRequest request;
    unsigned n=make_request(catalog,ids,count,frame);
    { int state=resource_prepare_decode(frame,n,&request);
      if((state==0)!=expected) printf("decode catalog=%u first=%u state=%d len=%u\\n",catalog,count?ids[0]:999U,state,n);
      return (state==0)==expected; }
}

int main(void) {
    const unsigned legacy1[]={0,12},legacy2[]={13,20};
    const unsigned v3[]={0,20,21,63,64,127},outside[]={127,128},unsorted[]={22,21};
    ResourcePrepareRequest request;unsigned char frame[RESOURCE_PREPARE_FRAME_MAX],reply[RESOURCE_PREPARE_FRAME_MAX];
    unsigned n=make_request(3,v3,6,frame),i,previous=0,total=0;unsigned ids32[32],reply_n;
    if(!check(1,legacy1,2,1)) { puts("legacy catalog 1 failed");return 1; }
    if(!check(2,legacy2,2,1)) { puts("legacy catalog 2 failed");return 1; }
    if(!check(2,(const unsigned[]){21},1,0)) { puts("catalog 2 range guard failed");return 1; }
    if(!check(3,v3,6,1)) { puts("catalog 3 upper IDs failed");return 1; }
    if(!check(3,outside,2,0)) { puts("catalog 3 range guard failed");return 1; }
    if(!check(3,unsorted,2,0)) { puts("catalog 3 ordering guard failed");return 1; }
    for(i=0;i<32;i++) ids32[i]=i;
    n=make_request(3,ids32,32,frame);
    if(n!=79U || resource_prepare_decode(frame,n,&request)) return 2;
    reply_n=resource_prepare_encode(&request,0,reply);
    if(reply_n!=80U || reply[0]!=0xf0 || reply[79]!=0xf7) return 2;
    n=make_request(3,v3,6,frame);
    if(resource_prepare_decode(frame,n,&request) || !resource_mask128_has(&request.mask,127) ||
       request.mask.word[0] !=
       (((uint64_t)1ULL<<0)|((uint64_t)1ULL<<20)|((uint64_t)1ULL<<21)|((uint64_t)1ULL<<63)) ||
       request.mask.word[1] != (((uint64_t)1ULL<<0)|((uint64_t)1ULL<<63))) return 2;
    for(i=0;i<107;i++) {
        unsigned program=resource_v3_instruments[i].gm_program;
        const ResourceV3Instrument *resource=&resource_v3_instruments[i];
        if(program<=previous || program==0U || program==9U || program==11U || program==13U ||
           program==14U || program==40U || program==41U || program==42U || program==43U ||
           program==45U || program==46U || program==56U || program==57U || program==58U ||
           program==60U || program==68U || program==69U || program==70U || program==71U ||
           program==72U || program==73U) return 3;
        if(resource->low<21U || resource->high>108U || resource->high<resource->low ||
           !resource->stride || (resource->looped && resource->stride!=1U) ||
           (!resource->looped && resource->stride!=3U)) return 3;
        total+=((unsigned)resource->high-resource->low)/resource->stride+1U;
        previous=program;
    }
    if(RESOURCE_V3_NEW_SAMPLE_COUNT!=total ||
       RESOURCE_CATALOG_V3_BASE_SAMPLES+RESOURCE_V3_NEW_SAMPLE_COUNT>
       RESOURCE_CATALOG_V3_MAX_SAMPLES) return 4;
    puts("catalog-v3 host protocol/capacity checks passed");return 0;
}
