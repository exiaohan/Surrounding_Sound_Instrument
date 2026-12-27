/* Host test for the candidate piano.c: boot-resident CH3/CH16 timbres, CH16
 * pads 42/43 in every bank, and catalog4 plan commit/reuse. The real piano.c
 * is included; only hardware, SD and WAV services are faked. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "ff.h"
#include "wav.h"
#include "ddr_audio.h"
#include "board.h"
#include "sd_card.h"

static uint32_t fake_mixer_read(uint32_t offset);
static void fake_mixer_write(uint32_t offset,uint32_t value);
#define PIANO_REG_READ(offset) fake_mixer_read(offset)
#define PIANO_REG_WRITE(offset,value) fake_mixer_write((offset),(value))
#define PLAYER_FM6 1
#include "../project/apb_sd_host/src/piano.c"

#define CHECK(x) do { if(!(x)) { printf("FAIL line %u: %s\n",(unsigned)__LINE__,#x);return 1; } } while(0)
#define MOCK_DDR_BYTES (2UL*1024UL*1024UL)
#define WAV_BYTES 32U
static uint32_t fake_ddr[MOCK_DDR_BYTES/4];
static uint32_t pcm_base,pcm_total,pcm_written,pcm_crc=0xffffffffUL,pcm_expected;
static unsigned pack_count,load_begin_count,verify_calls,readback_accepts;
static uint32_t fake_time,fake_voice,fake_voice_bank,fake_voice_mask[PIANO_VOICES/32];
static uint32_t started_base,started_velocity,started_channel,voice_starts;
static char active_path[64];
static uint8_t tx_bytes[4096];static unsigned tx_length;

static uint32_t fake_mixer_read(uint32_t offset) {
    return offset==8 && fake_voice_bank<PIANO_VOICES/32 ? fake_voice_mask[fake_voice_bank] : 0;
}
static void fake_mixer_write(uint32_t offset,uint32_t value) {
    if(offset==12) fake_voice=value;
    else if(offset==124) fake_voice_bank=value;
    else if(offset==16) started_base=value;
    else if(offset==24) started_velocity=value;
    else if(offset==84) started_channel=value;
    else if(offset==28 && value==1) { ++voice_starts; }
}
uint32_t board_millis(void) { return fake_time++; }
void board_delay(uint32_t ms) { fake_time+=ms; }
void audio_stop(void) {}
void audio_start(void) {}
int audio_init(uint32_t rate) { (void)rate;return 0; }
uint32_t audio_level(void) { return 4; }
uint32_t audio_underruns(void) { return 0; }
void audio_set_gain(unsigned shift) { (void)shift; }
void audio_set_dma(int enabled) { (void)enabled; }
int fm_control_init(void) { return 0; }
void fm_control_stop(void) {}
void fm_control_start(void) {}
void fm_control_poll(void) {}
uint32_t fm_control_fault(void) { return 0; }
void fm_control_byte(uint8_t byte) { (void)byte; }
void fm_control_event(uint8_t status,uint8_t a,uint8_t b) { (void)status;(void)a;(void)b; }
int board_pmod_try_putc(uint8_t byte) { if(tx_length<sizeof(tx_bytes)) tx_bytes[tx_length++]=byte;return 1; }
int board_pmod_getc(void) { return -1; }
int board_serial_getc(void) { return -1; }
int board_midi_getc(void) { return -1; }
void board_pmod_discard(void) {}
void midi_debug_event(uint8_t s,uint8_t a,uint8_t b) { (void)s;(void)a;(void)b; }
void midi_debug_pmod_event(uint8_t s,uint8_t a,uint8_t b) { (void)s;(void)a;(void)b; }
void midi_debug_start(int enabled) { (void)enabled; }
void midi_debug_poll(void) {}
void midi_inputs_reset(MidiInputs *inputs) { (void)inputs; }
void midi_inputs_feed(MidiInputs *i,unsigned s,uint8_t b,uint32_t n,MidiEvent e,void *c,MidiRaw r) {
    (void)i;(void)s;(void)b;(void)n;(void)e;(void)c;(void)r;
}
void midi_inputs_drop(MidiInputs *i,unsigned s,MidiRaw r) { (void)i;(void)s;(void)r; }
void midi_inputs_poll(MidiInputs *i,uint32_t n,MidiRaw r) { (void)i;(void)n;(void)r; }
void network_display_midi(uint8_t s,uint8_t a,uint8_t b) { (void)s;(void)a;(void)b; }
void network_display_reset(void) {}
void network_display_poll(void) {}
int stereo_width_midi(uint8_t s,uint8_t a,uint8_t b) { (void)s;(void)a;(void)b;return 0; }
FRESULT f_mount(FATFS *fs,const TCHAR *path,BYTE opt) { (void)fs;(void)path;(void)opt;return FR_OK; }

uint32_t ddr_audio_capacity(void) { return MOCK_DDR_BYTES; }
uint32_t ddr_audio_error(void) { return 0; }
int ddr_audio_init(void) { return 0; }
int ddr_audio_stop(void) { pack_count=0;return 0; }
int ddr_audio_abort_load(void) { pack_count=0;pcm_written=pcm_total=0;return 0; }
int ddr_audio_load_begin_at(uint32_t frames,uint32_t offset) {
    if(!frames || (offset&31U) || offset<DDR_AUDIO_DATA_OFFSET || offset+frames*4U>sample_index_base) return -1;
    ++load_begin_count;pcm_base=offset;pcm_total=frames;pcm_written=0;pack_count=0;pcm_crc=0xffffffffUL;return 0;
}
int ddr_audio_read_block(uint32_t offset,uint32_t words[8]) {
    if(pack_count || (offset&31U) || offset+32U>MOCK_DDR_BYTES) return -1;
    memcpy(words,&fake_ddr[offset/4],32);return 0;
}
int ddr_audio_write_block(uint32_t offset,const uint32_t words[8]) {
    if(pack_count || (offset&31U) || offset+32U>MOCK_DDR_BYTES) return -1;
    memcpy(&fake_ddr[offset/4],words,32);return 0;
}
int ddr_audio_put_frames(const uint32_t *frames,uint32_t count) {
    uint32_t i;
    if(count>pcm_total-pcm_written) return -1;
    for(i=0;i<count;i++) {
        fake_ddr[(pcm_base/4)+pcm_written]=frames[i];pcm_crc=player_crc_word(pcm_crc,frames[i]);
        ++pcm_written;pack_count=(pack_count+1U)&7U;
    }
    return 0;
}
int ddr_audio_finish_load(void) {
    if(pcm_written!=pcm_total || pack_count) return -1;
    pcm_expected=~pcm_crc;return 0;
}
int ddr_audio_verify_step(void) {
    /* The bridge engine reads from the programmed start of the load. */
    uint32_t crc=0xffffffffUL,i;++verify_calls;
    for(i=0;i<pcm_total;i++) crc=player_crc_word(crc,fake_ddr[pcm_base/4+i]);
    return ~crc==pcm_expected ? 1 : -1;
}
uint32_t ddr_audio_verified_frames(void) { return pcm_total; }
int ddr_audio_accept_readback(uint32_t frames,uint32_t crc) {
    ++readback_accepts;return frames==pcm_total && crc==pcm_expected ? 0 : -1;
}
int sd_card_read_to_ddr(uint32_t sector,uint32_t count) { (void)sector;(void)count;return -1; }
uint32_t sd_card_last_error(void) { return 0; }

FRESULT f_open(FIL *file,const TCHAR *path,BYTE mode) {
    (void)file;(void)mode;strncpy(active_path,path,sizeof(active_path)-1);return FR_OK;
}
FRESULT f_close(FIL *file) { (void)file;return FR_OK; }
/* Soft piano layer (resource 137) files are mono with an odd frame count: 15 frames. */
#define MONO_BYTES 30U
static int path_mono(void) { return strstr(active_path,"/I137/")!=0; }
static BYTE wav_byte(unsigned i) { return (BYTE)(i*7U+(unsigned char)active_path[9]+(unsigned char)active_path[14]); }
static unsigned read_pos;
FRESULT f_read(FIL *file,void *buffer,UINT bytes,UINT *read) {
    unsigned i;(void)file;
    for(i=0;i<bytes;i++) ((BYTE *)buffer)[i]=wav_byte(read_pos+i);
    read_pos+=bytes;*read=bytes;return FR_OK;
}
static int path_looped(void) {
    unsigned id=0;
    if(sscanf(active_path,"0:/OPT4/I%u",&id)!=1 && sscanf(active_path,"0:/ORCH/I%u",&id)!=1) return 0;
    if(id>=128U) { const ResourceV4Instrument *r=v4_instrument(id);return r && r->looped; }
    if(id>=21U) return resource_v3_instruments[id-21U].looped;
    if(id>=13U) return extra_sample_instruments[id-13U].looped;
    return id!=12U;
}
int wav_read_info(FIL *file,WavInfo *info) {
    (void)file;memset(info,0,sizeof(*info));
    info->rate=44100;info->channels=2;info->bits=16;info->block_align=4;info->data_offset=0;info->data_bytes=WAV_BYTES;
    read_pos=0;
    if(path_mono()) { info->channels=1;info->block_align=2;info->data_bytes=MONO_BYTES; }
    if(path_looped()) { info->loop_start=1;info->loop_end=8; }
    return WAV_OK;
}
FRESULT f_read_stream(FIL *file,FF_READ_SINK sink,UINT bytes,UINT *read,void *context) {
    BYTE data[WAV_BYTES];unsigned i;(void)file;
    if(bytes>sizeof(data) || (bytes&3U)) return FR_INT_ERR;
    for(i=0;i<bytes;i++) data[i]=wav_byte(read_pos+i);
    read_pos+=bytes;*read=bytes;return sink(context,0,0,data,bytes);
}

static unsigned v2_frame(uint8_t *out,unsigned command,uint32_t nonce,unsigned sequence,unsigned flags,
                         unsigned total,uint32_t crc,const uint16_t *ids,unsigned count) {
    unsigned n=0,i,sum=0;
    out[n++]=0xf0;out[n++]=0x7d;out[n++]=0x46;out[n++]=0x50;out[n++]=2;out[n++]=(uint8_t)command;
    for(i=0;i<4;i++) out[n++]=(uint8_t)((nonce>>(7U*i))&127U);
    out[n++]=4;out[n++]=0;out[n++]=(uint8_t)(sequence&127U);out[n++]=(uint8_t)(sequence>>7);out[n++]=(uint8_t)flags;
    out[n++]=(uint8_t)(total&127U);out[n++]=(uint8_t)(total>>7);
    for(i=0;i<5;i++) out[n++]=(uint8_t)((crc>>(7U*i))&127U);
    out[n++]=(uint8_t)count;
    for(i=0;i<count;i++) { out[n++]=(uint8_t)(ids[i]&127U);out[n++]=(uint8_t)(ids[i]>>7); }
    for(i=1;i<n;i++) sum=(sum+out[i])&127U;
    out[n++]=(uint8_t)((128U-sum)&127U);out[n++]=0xf7;return n;
}
/* Returns the state byte of the last reply. */
static int send_v2(unsigned command,uint32_t nonce,unsigned sequence,unsigned flags,unsigned total,uint32_t crc,
                   const uint16_t *ids,unsigned count) {
    uint8_t frame[RP2_FRAME_MAX];unsigned n=v2_frame(frame,command,nonce,sequence,flags,total,crc,ids,count);
    memcpy(pmod_pending,frame,n);pmod_ready=(uint16_t)n;tx_length=0;pmod_handle_pending();
    if(tx_length<26U) return -1;
    return tx_bytes[tx_length-3U];
}
static int prepare(uint32_t nonce,const uint16_t *resources,unsigned rcount,const uint16_t *samples,unsigned scount) {
    uint32_t crc=0xffffffffUL;unsigned i;int state;
    for(i=0;i<scount;i++) crc=rp2_crc_add_id(crc,samples[i]);
    crc=~crc;
    if((state=send_v2(1,nonce,0,0,scount,crc,resources,rcount))!=RP2_READY) return 100+state;
    if(scount && (state=send_v2(2,nonce,1,0,scount,crc,samples,scount))!=RP2_READY) return 200+state;
    return send_v2(3,nonce,scount ? 2U : 1U,0,scount,crc,resources,rcount);
}
static const Sample *descriptor(unsigned index) {
    static uint32_t words[8];
    if(ddr_audio_read_block(sample_index_base+(index/2U)*32U,words)) return 0;
    return (const Sample *)(const void *)&words[(index%2U)*4U];
}
static void note(unsigned status,unsigned key,unsigned velocity) {
    started_base=0;started_velocity=0;voice_starts=0;midi_event(0,(uint8_t)status,(uint8_t)key,(uint8_t)velocity);
}

int main(void) {
    static const unsigned resident[]={0,59,6849,6879,7719,7778,PERCUSSION_FIRST_SAMPLE,7472};
    static const unsigned omitted[]={60,6848,6850,6878,7400,7718,7779};
    unsigned i;uint32_t woodblock_base,taiko_base,piano_base,soft_base;
    const uint16_t res_a[]={21},keys_a[]={862},res_b[]={21},keys_b[]={865},res_piano[]={0},keys_piano[]={10};

    /* Boot: fixed timbres load at DATA_OFFSET and use the bridge CRC engine. */
    CHECK(load_bank()==0);
    CHECK(load_begin_count==1 && verify_calls==1 && readback_accepts==0);
    for(i=0;i<sizeof(resident)/sizeof(resident[0]);i++) CHECK(sample_boot_resident(resident[i]) &&
        descriptor(resident[i])->frames==(resident[i]>=7719U && resident[i]<=7778U ? 15U : 8U));
    for(i=0;i<sizeof(omitted)/sizeof(omitted[0]);i++) CHECK(!sample_boot_resident(omitted[i]) && descriptor(omitted[i])->frames==0U);
    /* Mono soft-piano keys: raw words by DMA, odd last sample, then zero pad to 8 words. */
    { const Sample *m=descriptor(7719);uint32_t base=m->base&~1UL;unsigned w;
      CHECK((m->base&1U) && m->frames==15U);
      for(w=0;w<8;w++) { uint32_t want=0;unsigned b;
        for(b=0;b<4;b++) { unsigned i=w*4U+b;if(i<MONO_BYTES) want|=(uint32_t)((BYTE)(i*7U+'1'+'U'))<<(8*b); }
        CHECK(fake_ddr[base/4+w]==want); } }
    woodblock_base=descriptor(6849)->base;taiko_base=descriptor(6879)->base;
    piano_base=descriptor(9)->base;soft_base=descriptor(7719U+9U)->base;
    CHECK(woodblock_base && taiko_base && woodblock_base!=taiko_base);

    /* CH16 pads 42/43 before any song plan, in bank 0 and bank 127, carry velocity. */
    note(0x9f,42,30);CHECK(voice_starts==1 && started_base==woodblock_base && started_velocity==30 && started_channel==15);
    note(0x9f,43,120);CHECK(voice_starts==1 && started_base==taiko_base && started_velocity==120);
    midi_event(0,0xbf,0,127);
    note(0x9f,42,64);CHECK(voice_starts==1 && started_base==woodblock_base && started_velocity==64);
    midi_event(0,0xbf,0,0);

    /* CH3 piano: soft layer for velocity <= 80, main samples above, no plan needed. */
    note(0x92,48,50);CHECK(voice_starts==1 && started_base==soft_base);
    note(0x92,48,100);CHECK(voice_starts==1 && started_base==piano_base);

    /* Plans: a second, different song must load; an identical one is reused. */
    CHECK(prepare(0x111,res_a,1,keys_a,1)==RP2_READY && load_begin_count==2 && verify_calls==2);
    CHECK(descriptor(862)->frames==8U && descriptor(865)->frames==0U);
    CHECK(prepare(0x222,res_b,1,keys_b,1)==RP2_READY && load_begin_count==3);
    CHECK(descriptor(865)->frames==8U && descriptor(862)->frames==0U);
    /* The ESP queries with a fresh nonce before every play/resume; the manifest decides. */
    { uint32_t crc=~rp2_crc_add_id(0xffffffffUL,865);
      CHECK(send_v2(4,0x222,0,0,1,crc,res_b,1)==RP2_READY);
      CHECK(send_v2(4,0x7654321,0,0,1,crc,res_b,1)==RP2_READY);
      CHECK(send_v2(4,0x7654321,0,2,1,crc,res_b,1)==RP2_NOT_PREPARED);      /* other flags */
      CHECK(send_v2(4,0x7654321,0,0,1,crc^1U,res_b,1)==RP2_NOT_PREPARED);   /* other keys */
      CHECK(send_v2(4,0x7654321,0,0,1,crc,res_a,0)==RP2_NOT_PREPARED); }    /* other resources */
    CHECK(prepare(0x333,res_b,1,keys_b,1)==RP2_READY && load_begin_count==3);
    { uint32_t crc=~rp2_crc_add_id(0xffffffffUL,865);CHECK(send_v2(4,0x444,0,0,1,crc,res_b,1)==RP2_READY); }
    { uint32_t crc=~rp2_crc_add_id(0xffffffffUL,862);CHECK(send_v2(4,0x444,0,0,1,crc,res_a,1)==RP2_NOT_PREPARED); }

    /* A live keyboard key the plan did not load is silent, not a fault. */
    { uint32_t before=errors;note(0x93,40,90);CHECK(voice_starts==0 && errors==before); }
    /* Resident timbres survive plans and stay out of plan key lists. */
    CHECK(descriptor(6849)->base==woodblock_base && descriptor(9)->base==piano_base && descriptor(7728)->base==soft_base);
    CHECK(prepare(0x444,res_piano,1,keys_piano,1)==200+RP2_BAD_RESOURCE);
    note(0x9f,43,90);CHECK(voice_starts==1 && started_base==taiko_base && started_velocity==90);
    note(0x92,60,100);CHECK(voice_starts==1 && started_base==descriptor(13)->base);

    /* A plan with no non-resident keys (piano-only song) commits without loading. */
    { unsigned before=load_begin_count;CHECK(prepare(0x555,res_piano,1,0,0)==RP2_READY && load_begin_count==before); }
    CHECK(descriptor(9)->base==piano_base);
    /* During a GM-drum song CH16 is the full GM kit (42 = closed hi-hat); idle CH16 and
     * a song's bank 127 keep the 8 fixed pads (42 = Woodblock). */
    {
        const ResourceV4Instrument *kit=v4_instrument(131U);unsigned k,hat=0;const uint16_t res_kit[]={131};
        for(k=0;k<kit->count;k++) if(resource_v4_root_at(kit,k).key==42U) hat=kit->sample_first+k;
        CHECK(hat && descriptor(hat)->frames==8U);
        { uint32_t crc=~0xffffffffUL;int st=send_v2(1,0x666,0,1,0,crc,res_kit,1);
          CHECK(st==RP2_READY && send_v2(3,0x666,1,1,0,crc,res_kit,1)==RP2_READY); }
        midi_event(0,0xbf,120,0);  /* earlier checks sent CC0; CC120 returns CH16 to idle */
        note(0x9f,42,70);CHECK(voice_starts==1 && started_base==woodblock_base);        /* idle */
        midi_event(0,0xbf,120,0);midi_event(0,0xbf,0,0);midi_event(0,0xbf,32,0);          /* ESP play */
        note(0x9f,42,70);CHECK(voice_starts==1 && started_base==descriptor(hat)->base && started_velocity==70);
        note(0x9f,36,70);CHECK(voice_starts==1 && started_base!=descriptor(PERCUSSION_FIRST_SAMPLE)->base);
        midi_event(0,0xbf,0,127);
        note(0x9f,42,70);CHECK(voice_starts==1 && started_base==woodblock_base);         /* bank 127 */
        midi_event(0,0xbf,0,0);note(0x9f,43,70);CHECK(voice_starts==1 && started_base!=taiko_base);
        midi_event(0,0xbf,120,0);                                                         /* ESP stop */
        note(0x9f,42,70);CHECK(voice_starts==1 && started_base==woodblock_base);
        note(0x9f,43,110);CHECK(voice_starts==1 && started_base==taiko_base && started_velocity==110);
        note(0x9f,36,30);CHECK(voice_starts==1 && started_base==descriptor(PERCUSSION_FIRST_SAMPLE)->base);
    }
    /* Live CH15 keyboard (no song): every flute key (resource 11), then CC0/CC32/PC on CH15. */
    {
        const OrchestraInstrument *fl=&orchestra_instruments[10];uint16_t res[]={11},keys[64];unsigned k,n=0,key,played=0;
        for(k=0;k<fl->count;k++) keys[n++]=(uint16_t)(60U+fl->first+k);
        CHECK(prepare(0x777,res,1,keys,n)==RP2_READY);
        midi_event(0,0xbe,0,0);midi_event(0,0xbe,32,0);midi_event(0,0xce,73,0);
        for(key=fl->low;key<=fl->high;key++) { note(0x9e,key,90);if(voice_starts==1) ++played; }
        CHECK(played==(unsigned)(fl->high-fl->low+1U));
        note(0x9e,fl->low-1U,90);CHECK(voice_starts==0);   /* below range: silent, no fault */
    }
    puts("piano_boot_ch16_host_test PASS");
    return 0;
}
