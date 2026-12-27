#include "wav.h"
#include <string.h>
static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0]|((uint16_t)p[1]<<8)); }
static uint32_t le32(const uint8_t *p) {
    return (uint32_t)p[0]|((uint32_t)p[1]<<8)|((uint32_t)p[2]<<16)|((uint32_t)p[3]<<24);
}
static int exact(FIL *f,uint8_t *p,UINT size) {
    UINT got=0;
    if(f_read(f,p,size,&got)!=FR_OK) return WAV_IO;
    return got==size ? WAV_OK : WAV_TRUNCATED;
}
int wav_read_info(FIL *file,WavInfo *info) {
    static const uint8_t pcm_guid[16]={1,0,0,0,0,0,0x10,0,0x80,0,0,0xaa,0,0x38,0x9b,0x71};
    uint8_t h[40];
    uint32_t end,pos,length,payload,padded;
    uint16_t format;
    int err,have_fmt=0,have_data=0,have_smpl=0;
    memset(info,0,sizeof(*info));
    if(f_lseek(file,0)!=FR_OK) return WAV_IO;
    if((err=exact(file,h,12))!=WAV_OK) return err;
    if(memcmp(h,"RIFF",4) || memcmp(h+8,"WAVE",4)) return WAV_CONTAINER;
    length=le32(h+4);
    if(length<4 || f_size(file)<8 || length>f_size(file)-8) return WAV_TRUNCATED;
    end=length+8; pos=12;
    while(end-pos>=8) {
        if(f_lseek(file,pos)!=FR_OK) return WAV_IO;
        if((err=exact(file,h,8))!=WAV_OK) return err;
        length=le32(h+4); payload=pos+8;
        if(length>end-payload) return WAV_TRUNCATED;
        padded=length;
        if(length&1) {
            if(length==end-payload) return WAV_TRUNCATED;
            ++padded;
        }
        if(!memcmp(h,"fmt ",4)) {
            if(have_fmt || length<16) return WAV_FORMAT;
            if((err=exact(file,h,length<40 ? (UINT)length : 40))!=WAV_OK) return err;
            format=le16(h); info->channels=le16(h+2); info->rate=le32(h+4);
            info->block_align=le16(h+12); info->bits=le16(h+14);
            if(info->channels<1 || info->channels>2 || info->rate<8000 || info->rate>48000 ||
               (info->bits!=8 && info->bits!=16 && info->bits!=24 && info->bits!=32) ||
               info->block_align!=info->channels*(info->bits/8) ||
               le32(h+8)!=info->rate*info->block_align) return WAV_FORMAT;
            if(format==0xfffe) {
                if(length<40 || le16(h+16)<22 || le16(h+18)!=info->bits ||
                   memcmp(h+24,pcm_guid,16) ||
                   (le32(h+20)!=0 && le32(h+20)!=(info->channels==1 ? 4UL : 3UL)))
                    return WAV_FORMAT;
            } else if(format!=1) return WAV_FORMAT;
            have_fmt=1;
        } else if(!memcmp(h,"data",4)) {
            if(have_data || !length) return WAV_FORMAT;
            info->data_offset=payload; info->data_bytes=length; have_data=1;
        } else if(!memcmp(h,"smpl",4)) {
            uint32_t count,sampler_bytes;
            if(have_smpl || length<36) return WAV_FORMAT;
            have_smpl=1;
            if((err=exact(file,h,36))!=WAV_OK) return err;
            count=le32(h+28);sampler_bytes=le32(h+32);
            if(count>1 || sampler_bytes>length-36 || count>(length-36-sampler_bytes)/24)
                return WAV_FORMAT;
            if(count) {
                if((err=exact(file,h,24))!=WAV_OK) return err;
                /* Only forward, infinite, integer-frame sustain is supported.
                   RIFF smpl dwEnd is inclusive; convert exactly once here. */
                if(le32(h+4) || le32(h+16) || le32(h+20) ||
                   le32(h+12)==0xffffffffUL || le32(h+8)>=le32(h+12)) return WAV_FORMAT;
                info->loop_start=le32(h+8);info->loop_end=le32(h+12)+1;
            }
        }
        /* smpl commonly follows data: inspect all RIFF chunks, then seek PCM. */
        pos=payload+padded;
    }
    if(pos!=end) return WAV_TRUNCATED;
    if(!have_fmt || !have_data || info->data_bytes%info->block_align) return WAV_FORMAT;
    if(info->loop_end>info->data_bytes/info->block_align) return WAV_FORMAT;
    return f_lseek(file,info->data_offset)==FR_OK ? WAV_OK : WAV_IO;
}
static int32_t sample(const uint8_t *p,unsigned bits) {
    uint32_t value;
    if(bits==8) return ((int32_t)p[0]-128)*256;
    if(bits==16) { value=le16(p); return value&0x8000 ? (int32_t)value-65536 : (int32_t)value; }
    if(bits==24) {
        value=(uint32_t)p[0]|((uint32_t)p[1]<<8)|((uint32_t)p[2]<<16);
        value>>=8;
        return value&0x8000 ? (int32_t)value-65536 : (int32_t)value;
    }
    value=le32(p);
    /* Signed 32-bit PCM converted by retaining its high 16 bits, without
       implementation-defined unsigned-to-signed overflow or signed shifts. */
    value>>=16;
    return value&0x8000 ? (int32_t)value-65536 : (int32_t)value;
}
uint32_t wav_frame(const uint8_t *data,const WavInfo *info,unsigned gain_shift) {
    int32_t left=sample(data,info->bits),right=left;
    if(info->channels==2) right=sample(data+info->bits/8,info->bits);
    if(gain_shift>15) gain_shift=15;
    /* Shift unsigned magnitudes: division truncates toward zero, and the M1
       has no hardware divider. Converted samples are bounded to 16 bits. */
    left=left<0 ? -(int32_t)((uint32_t)(-left)>>gain_shift) :
                   (int32_t)((uint32_t)left>>gain_shift);
    right=right<0 ? -(int32_t)((uint32_t)(-right)>>gain_shift) :
                     (int32_t)((uint32_t)right>>gain_shift);
    return ((uint32_t)(uint16_t)right<<16)|(uint16_t)left;
}
void wav_convert_frames(const uint8_t *data,const WavInfo *info,uint32_t *out,uint32_t count) {
    uint32_t word;unsigned bits=info->bits,channels=info->channels;
    /* Dispatch once per block. Preserve the two's-complement sample bits;
       gain is applied later by the hardware DAC pipeline. */
    if(bits==16 && channels==2) {
        while(count--) { *out++=le32(data);data+=4; }
    } else if(bits==16) {
        while(count--) { word=le16(data);*out++=word|(word<<16);data+=2; }
    } else if(bits==8 && channels==2) {
        while(count--) {
            *out++=((uint32_t)(data[0]^128)<<8)|((uint32_t)(data[1]^128)<<24);data+=2;
        }
    } else if(bits==8) {
        while(count--) { word=(uint32_t)(*data++^128)<<8;*out++=word|(word<<16); }
    } else if(bits==24 && channels==2) {
        while(count--) { *out++=(uint32_t)le16(data+1)|((uint32_t)le16(data+4)<<16);data+=6; }
    } else if(bits==24) {
        while(count--) { word=le16(data+1);*out++=word|(word<<16);data+=3; }
    } else if(channels==2) {
        while(count--) { *out++=(uint32_t)le16(data+2)|((uint32_t)le16(data+6)<<16);data+=8; }
    } else {
        while(count--) { word=le16(data+2);*out++=word|(word<<16);data+=4; }
    }
}
const char *wav_error_string(int error) {
    switch(error) {
    case WAV_IO: return "file read/seek error";
    case WAV_CONTAINER: return "RIFF/WAVE required (no RIFX/RF64)";
    case WAV_FORMAT: return "PCM 8/16/24/32-bit mono/stereo, 8-48kHz required";
    case WAV_TRUNCATED: return "truncated RIFF/chunk";
    default: return "OK";
    }
}
