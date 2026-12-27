#ifndef PERFORMANCE_CONTROL_V1_H
#define PERFORMANCE_CONTROL_V1_H
#include <stdint.h>
#define PC1_MAX_PAYLOAD 24U
#define PC1_MAX_FRAME (13U+PC1_MAX_PAYLOAD)
#define PC1_SET_MASTER 1U
#define PC1_GET_MASTER 2U
#define PC1_SET_KEYBOARD 3U
#define PC1_GET_KEYBOARD 4U
#define PC1_OK 0U
#define PC1_INVALID 1U
#define PC1_NOT_READY 2U
#define PC1_BUSY 3U
#define PC1_UNSUPPORTED 4U
typedef struct { uint32_t nonce; uint8_t command,count,payload[PC1_MAX_PAYLOAD]; } PerformanceControlFrame;
static unsigned performance_control_encode(uint8_t *out,unsigned capacity,
    unsigned command,uint32_t nonce,const uint8_t *payload,unsigned count) {
    unsigned i,sum=0,length=13U+count;
    if(!out || count>PC1_MAX_PAYLOAD || capacity<length || command>127U ||
       nonce>=0x10000000UL || (count && !payload))return 0;
    out[0]=0xf0;out[1]=0x7d;out[2]=0x46;out[3]=0x43;out[4]=1;out[5]=(uint8_t)command;
    for(i=0;i<4;i++)out[6+i]=(uint8_t)((nonce>>(7U*i))&127U);
    out[10]=(uint8_t)count;
    for(i=0;i<count;i++){if(payload[i]>127U)return 0;out[11+i]=payload[i];}
    for(i=1;i<11U+count;i++)sum+=out[i];
    out[11+count]=(uint8_t)((0U-sum)&127U);out[12+count]=0xf7;
    return length;
}
static int performance_control_decode(const uint8_t *data,unsigned length,PerformanceControlFrame *out) {
    unsigned i,sum=0,count;uint32_t nonce=0;
    if(!data || !out || length<13U || length>PC1_MAX_FRAME || data[0]!=0xf0 ||
       data[1]!=0x7d || data[2]!=0x46 || data[3]!=0x43 || data[4]!=1 || data[length-1]!=0xf7)return 0;
    count=data[10];if(count>PC1_MAX_PAYLOAD || length!=13U+count)return 0;
    for(i=1;i<length-1;i++){if(data[i]>127U)return 0;sum+=data[i];}
    if(sum&127U)return 0;
    for(i=0;i<4;i++)nonce|=(uint32_t)data[6+i]<<(7U*i);
    out->nonce=nonce;out->command=data[5];out->count=(uint8_t)count;
    for(i=0;i<count;i++)out->payload[i]=data[11+i];
    return 1;
}
#endif
