#include "ddr_audio.h"
#include "player_crc.h"
#include "board.h"
#include "gowin_ahb_dma.h"
#include <stdio.h>
#include <stddef.h>
typedef struct {
    volatile const uint32_t id;
    volatile uint32_t control,address,data,read_command;
    volatile const uint32_t status,bursts,error,capacity;
    volatile uint32_t crc_config;
    volatile const uint32_t load_crc,load_words;
    volatile uint32_t verify_command;
    volatile const uint32_t verify_words,verify_crc,verify_status;
    volatile const uint32_t readback[8];
    volatile uint32_t sd_buffer_command;
    volatile const uint32_t sd_buffer_status,sd_buffer_received,sd_buffer_consumed,sd_buffer_capacity;
    volatile uint32_t verify_base; /* first byte the CRC engine reads; reset 4096 */
} DdrRegs;
#ifndef DDR_AUDIO_REGS
#define DDR_AUDIO_REGS ((DdrRegs *)0x60000200UL)
#endif
#ifndef DDR_AUDIO_DMAC
#define DDR_AUDIO_DMAC ((DMA_RegDef *)0x60001000UL)
#endif
#define D DDR_AUDIO_REGS
#define DMA DDR_AUDIO_DMAC
#ifdef DDR_AUDIO_TEST
extern uint32_t test_ddr_read(unsigned offset);
extern void test_ddr_write(unsigned offset,uint32_t value);
extern uint32_t test_dma_read(unsigned offset);
extern void test_dma_write(unsigned offset,uint32_t value);
#define DDR_READ(m) test_ddr_read((unsigned)offsetof(DdrRegs,m))
#define DDR_WRITE(m,v) test_ddr_write((unsigned)offsetof(DdrRegs,m),(v))
#define DMAC_READ(m) test_dma_read((unsigned)offsetof(DMA_RegDef,m))
#define DMAC_WRITE(m,v) test_dma_write((unsigned)offsetof(DMA_RegDef,m),(v))
#else
#define DDR_READ(m) (D->m)
#define DDR_WRITE(m,v) (D->m=(v))
#define DMAC_READ(m) (DMA->m)
#define DMAC_WRITE(m,v) (DMA->m=(v))
#endif
#ifndef DDR_DMA_BLOCK_FRAMES
#define DDR_DMA_BLOCK_FRAMES 0x3fffffUL /* IPUG1542: 22-bit transfer count */
#endif
#define DMA_CONTROL ((3UL<<24)|(2UL<<21)|(2UL<<18)|(2UL<<12)|1UL)
static uint32_t total,written,verified,expected_crc,last_error,verify_started,load_base;
static uint32_t first_descriptor[8];
static int valid,finished,verify_active;
static int fail(uint32_t error) { last_error=error;valid=0;return -1; }
static int wait_idle(void) {
    uint32_t start=board_millis();
    while(DDR_READ(status)&2) {
        if((uint32_t)(board_millis()-start)>500) return fail(0xdd000002);
    }
    if(!(DDR_READ(status)&1)) return fail(0xdd000003);
    return 0;
}
static int address(uint32_t offset) {
    if(offset&31 || DDR_READ(capacity)<32 || offset>DDR_READ(capacity)-32) return fail(0xdd000004);
    if(wait_idle()) return -1;
    DDR_WRITE(address,offset);
    return 0;
}
static int write_burst(const uint32_t *words) {
    unsigned i;
    if(wait_idle()) return -1;
    for(i=0;i<8;i++) DDR_WRITE(data,words[i]);
    return wait_idle();
}
static int read_burst(uint32_t *words) {
    unsigned i;
    if(wait_idle()) return -1;
    DDR_WRITE(read_command,1);
    if(wait_idle()) return -1;
    for(i=0;i<8;i++) words[i]=DDR_READ(readback[i]);
    return 0;
}
int ddr_audio_write_block(uint32_t offset,const uint32_t words[8]) {
    /* Metadata is written before PCM loading starts, outside its CRC stream. */
    if(!words || wait_idle() || DDR_READ(control)!=0 ||
       (DDR_READ(status)&0xf00) || (DDR_READ(crc_config)&1)) return fail(0xdd000016);
    if(address(offset) || write_burst(words)) return -1;
    return 0;
}
int ddr_audio_read_block(uint32_t offset,uint32_t words[8]) {
    uint32_t saved_mode,saved_address,sd_state;
    if(!words || (offset&31) || DDR_READ(capacity)<32 || offset>DDR_READ(capacity)-32 ||
       wait_idle()) return fail(0xdd000017);
    saved_mode=DDR_READ(control);saved_address=DDR_READ(address);
    sd_state=DDR_READ(sd_buffer_status);
    /* Never discard a partially packed PCM burst or an active receive.
       The loader calls this only between files, after 8-frame padding. */
    if(saved_mode==1 || (DDR_READ(status)&0xf00) || (sd_state&1) ||
       ((sd_state&8) && DDR_READ(sd_buffer_received)!=DDR_READ(sd_buffer_consumed)) ||
       (saved_mode && (DMAC_READ(CHEN)&1))) return fail(0xdd000017);
    if(saved_mode && ddr_audio_stop()) return -1;
    if(address(offset) || read_burst(words)) return -1;
    /* The bridge advances its idle cursor after each completed burst, so the
       final legal burst leaves it at DDR capacity. The bridge rejects that
       value as an address write (PSLVERR). While stopped nothing consumes the
       cursor: every burst and load first sets its own address, so keep the
       new position instead. Restore strictly when a DMA mode is resumed. */
    if(saved_mode || saved_address!=DDR_READ(capacity)) {
        if(address(saved_address)) return -1;
    }
    if(saved_mode) DDR_WRITE(control,saved_mode);
    return 0;
}
int ddr_audio_stop(void) {
    DDR_WRITE(control,0); /* reset official DMA; bridge drains outstanding DDR request */
    return wait_idle();
}
int ddr_audio_abort_load(void) {
    /* Reset DMA first, then discard any unread staged SD words. A normal
       STOP intentionally leaves the staging buffer and CRC state intact. */
    DDR_WRITE(control,0);
    DDR_WRITE(sd_buffer_command,0);
    if(wait_idle()) return -1;
    /* STOP drains packed data but the bridge deliberately retains CRC config.
       Disable accumulation before allowing descriptor writes on the next plan. */
    DDR_WRITE(crc_config,0);
    valid=finished=verify_active=0;
    return 0;
}
uint32_t ddr_audio_capacity(void) { return DDR_READ(capacity); }
uint32_t ddr_audio_error(void) { return last_error; }
int ddr_audio_init(void) {
    uint32_t start,capacity,quarter,offsets[13],words[8],got[8];
    unsigned b,i,count=0;
    last_error=0;valid=0;
    if(DDR_READ(id)!=0x44445234UL || DDR_READ(capacity)<=DDR_AUDIO_DATA_OFFSET+32 ||
       DDR_READ(sd_buffer_capacity)!=DDR_AUDIO_SD_BUFFER_WORDS) return fail(0xdd000001);
    start=board_millis();
    while(!(DDR_READ(status)&1))
        if((uint32_t)(board_millis()-start)>5000) {
            printf("DDR calibration timeout: status=%08lx\r\n",(unsigned long)DDR_READ(status));
            return fail(0xdd000005);
        }
    if(ddr_audio_stop()) return -1;
    capacity=DDR_READ(capacity);quarter=(capacity/4)&~31UL;
    if(quarter<=DDR_AUDIO_DATA_OFFSET+32) return fail(0xdd000001);
    /* Identical low bits in each quarter expose missing high address bits.
       Probe both sides of each boundary, plus the last legal native burst. */
    for(b=0;b<4;b++) offsets[count++]=b*quarter+DDR_AUDIO_DATA_OFFSET;
    for(b=1;b<4;b++) {
        offsets[count++]=b*quarter-32;offsets[count++]=b*quarter;
    }
    if(capacity>=0x00200000UL) offsets[count++]=0x001fffe0;
    if(capacity>=0x04000020UL) offsets[count++]=0x04000000;
    offsets[count++]=capacity-32;
    /* Write every address before reading: detects aliasing as well as bit errors. */
    for(b=0;b<count;b++) {
        for(i=0;i<8;i++) words[i]=0xa55a0000UL ^ offsets[b] ^ (0x1020304UL*i);
        if(address(offsets[b]) || write_burst(words)) return -1;
    }
    for(b=0;b<count;b++) {
        if(address(offsets[b]) || read_burst(got)) return -1;
        for(i=0;i<8;i++) if(got[i]!=(0xa55a0000UL ^ offsets[b] ^ (0x1020304UL*i))) {
            printf("DDR test mismatch at %08lx: got=%08lx\r\n",
                (unsigned long)(offsets[b]+i*4),(unsigned long)got[i]);
            return fail(0xdd000006);
        }
    }
    DDR_WRITE(control,1);
    board_delay(1);
    if(DMAC_READ(IDREV)!=0x0a002323UL || !(DMAC_READ(DMACFG)&0x80000000UL) ||
        (DMAC_READ(DMACFG)&15)!=1) { DDR_WRITE(control,0);return fail(0xdd000007); }
    puts("DDR calibrated.");
    return ddr_audio_stop();
}
int ddr_audio_load_begin(uint32_t frames) {
    return ddr_audio_load_begin_at(frames,DDR_AUDIO_DATA_OFFSET);
}
int ddr_audio_load_begin_at(uint32_t frames,uint32_t offset) {
    uint32_t max_frames;
    valid=finished=verify_active=0;last_error=0;written=verified=0;
    if((offset&31) || offset<DDR_AUDIO_DATA_OFFSET || DDR_READ(capacity)<=offset) return fail(0xdd000008);
    max_frames=(DDR_READ(capacity)-offset)/4;
    if(!frames || frames>max_frames) return fail(0xdd000008);
    if(ddr_audio_stop() || address(offset)) return -1;
    DDR_WRITE(crc_config,5); /* reset raw CRC/count, enable accumulation */
    total=frames;expected_crc=0;load_base=offset;
    return 0;
}
int ddr_audio_put(uint32_t frame) {
    return ddr_audio_put_frames(&frame,1);
}
int ddr_audio_put_frames(const uint32_t *frames,uint32_t count) {
    uint32_t slots,batch,i;
    if(!frames || count>total-written) return fail(0xdd000009);
    while(count) {
        if(wait_idle()) return -1;
        slots=8-((DDR_READ(status)>>8)&15);
        if(!slots || slots>8) return fail(0xdd000009);
        batch=count<slots ? count : slots;
        for(i=0;i<batch;i++) DDR_WRITE(data,frames[i]);
        frames+=batch;written+=batch;count-=batch;
    }
    return 0;
}
int ddr_audio_sd_fifo(uint32_t words,int big_endian) {
    uint32_t start;
    
    if(!words || words>DDR_AUDIO_SD_BATCH_WORDS || words>total-written || wait_idle() ||
       !(DDR_READ(sd_buffer_status)&2) || DDR_READ(sd_buffer_received)!=words ||
       DDR_READ(sd_buffer_consumed)!=0) {
        return fail(0xdd000010);
    }
    if(DDR_READ(control)!=2) DDR_WRITE(control,2);
    DDR_WRITE(crc_config,1|(big_endian ? 2UL : 0UL));
    DMAC_WRITE(DMACTRL,1);DMAC_WRITE(INTSTATUS,0xffffff);
    DMAC_WRITE(CHANNEL[0].TRANSIZE,words);
    DMAC_WRITE(CHANNEL[0].SRCADDRL,0x60000050UL);DMAC_WRITE(CHANNEL[0].SRCADDRH,0);
    DMAC_WRITE(CHANNEL[0].DSTADDRL,DDR_AUDIO_DMA_BASE+load_base+written*4);
    DMAC_WRITE(CHANNEL[0].DSTADDRH,0);DMAC_WRITE(CHANNEL[0].LLPL,0);DMAC_WRITE(CHANNEL[0].LLPH,0);
    DMAC_WRITE(CHANNEL[0].CTRL,(3UL<<24)|(2UL<<21)|(2UL<<18)|(2UL<<14)|1UL);
    
    start=board_millis();
    while(DMAC_READ(CHEN)&1) {
        if(DDR_READ(error) || (DMAC_READ(INTSTATUS)&0x101) ||
           (uint32_t)(board_millis()-start)>500) goto dma_failed;
    }
    if(DDR_READ(error) || (DMAC_READ(INTSTATUS)&0x101) || wait_idle()) goto dma_failed;
    written+=words;
    if(DDR_READ(load_words)!=written) {
        (void)ddr_audio_stop();return fail(0xdd000011);
    }
    
    return 0;
dma_failed:
    /* Reset/drain the DMA before the SD driver resets an unread RX FIFO. */
    (void)ddr_audio_stop();return fail(0xdd000010);
}
int ddr_audio_sd_buffer_begin(uint32_t words,int big_endian) {
    if(!words || words>DDR_AUDIO_SD_BATCH_WORDS || words>total-written || wait_idle()) return fail(0xdd000013);
    if(DDR_READ(control)!=2) DDR_WRITE(control,2);
    DDR_WRITE(crc_config,1|(big_endian ? 2UL : 0UL));
    DDR_WRITE(sd_buffer_command,words);
    return 0;
}
int ddr_audio_sd_buffer_wait(uint32_t words) {
    uint32_t start=board_millis(),state;
    do {
        state=DDR_READ(sd_buffer_status);
        if(state&4) return fail(0xdd000014);
        if(state&2) return DDR_READ(sd_buffer_received)==words ? 0 : fail(0xdd000014);
    } while((uint32_t)(board_millis()-start)<2000);
    return fail(0xdd000015);
}
int ddr_audio_sd_buffer_abort(void) {
    DDR_WRITE(sd_buffer_command,0);
    return wait_idle();
}
int ddr_audio_finish_load(void) {
    uint32_t packed,i;
    if(written!=total) return fail(0xdd00000a);
    if(wait_idle() || DDR_READ(load_words)!=total) return fail(0xdd000011);
    expected_crc=DDR_READ(load_crc);
    DDR_WRITE(crc_config,0); /* padding must not enter either CRC */
    packed=(DDR_READ(status)>>8)&15;
    if(packed) {
        for(i=packed;i<8;i++) DDR_WRITE(data,0);
        if(wait_idle()) return -1;
    }
    if(ddr_audio_stop()) return -1;
    finished=1;verify_active=0;verified=0;
    return 0;
}
int ddr_audio_verify_step(void) {
    uint32_t state,crc;
    if(!finished) return fail(0xdd00000a);
    if(!verify_active) {
        DDR_WRITE(verify_base,load_base);
        DDR_WRITE(verify_command,total);verify_started=board_millis();verify_active=1;
    }
    state=DDR_READ(verify_status);
    verified=DDR_READ(verify_words);
    if(!(state&2)) {
        if((uint32_t)(board_millis()-verify_started)>120000 || !(DDR_READ(status)&1))
            return fail(0xdd000012);
        return 0;
    }
    crc=DDR_READ(verify_crc);
    if(!(state&4) || verified!=total || crc!=expected_crc) {
        printf("DDR CRC mismatch expected=%08lx got=%08lx\r\n",
            (unsigned long)expected_crc,(unsigned long)crc);
        return fail(0xdd00000b);
    }
    valid=1;return 1;
}
int ddr_audio_accept_readback(uint32_t frames,uint32_t crc) {
    if(!finished || frames!=total || crc!=expected_crc) return fail(0xdd00000b);
    verified=frames;valid=1;return 0;
}
uint32_t ddr_audio_verified_frames(void) { return verified; }
uint32_t ddr_audio_crc(void) { return expected_crc; }
int ddr_audio_start(int loop) {
    uint32_t descriptor[8],count,left,block,source,next,control;
    unsigned n;
    if(!valid || !total) return fail(0xdd00000c);
    if(ddr_audio_stop() || address(0)) return -1;
    count=(total+DDR_DMA_BLOCK_FRAMES-1)/DDR_DMA_BLOCK_FRAMES;
    if(count*32>DDR_AUDIO_DATA_OFFSET) return fail(0xdd00000d);
    left=total;source=DDR_AUDIO_DMA_BASE+DDR_AUDIO_DATA_OFFSET;
    for(n=0;n<count;n++) {
        block=left>DDR_DMA_BLOCK_FRAMES ? DDR_DMA_BLOCK_FRAMES : left;
        next=n+1<count ? DDR_AUDIO_DMA_BASE+(n+1)*32 : loop ? DDR_AUDIO_DMA_BASE : 0;
        control=DMA_CONTROL|((loop || n+1<count) ? 2UL : 0UL);
        descriptor[0]=control;descriptor[1]=block;
        descriptor[2]=source;descriptor[3]=0;
        descriptor[4]=0x60000110UL;descriptor[5]=0;
        descriptor[6]=next;descriptor[7]=0;
        if(write_burst(descriptor)) return -1;
        if(!n) for(block=0;block<8;block++) first_descriptor[block]=descriptor[block];
        block=descriptor[1];left-=block;source+=block*4;
    }
    DDR_WRITE(control,1);board_delay(1);
    DMAC_WRITE(DMACTRL,1);DMAC_WRITE(INTSTATUS,0xffffff);
    DMAC_WRITE(CHANNEL[0].TRANSIZE,first_descriptor[1]);
    DMAC_WRITE(CHANNEL[0].SRCADDRL,first_descriptor[2]);DMAC_WRITE(CHANNEL[0].SRCADDRH,0);
    DMAC_WRITE(CHANNEL[0].DSTADDRL,first_descriptor[4]);DMAC_WRITE(CHANNEL[0].DSTADDRH,0);
    DMAC_WRITE(CHANNEL[0].LLPL,first_descriptor[6]);DMAC_WRITE(CHANNEL[0].LLPH,0);
    DMAC_WRITE(CHANNEL[0].CTRL,first_descriptor[0]); /* ENABLE must be written last */
    return 0;
}
int ddr_audio_done(void) { return !(DMAC_READ(CHEN)&1); }
int ddr_audio_fault(void) {
    if(!(DDR_READ(status)&1)) return fail(0xdd000003);
    if(DDR_READ(error) || (DMAC_READ(INTSTATUS)&0x101)) return fail(0xdd00000e);
    return 0;
}
