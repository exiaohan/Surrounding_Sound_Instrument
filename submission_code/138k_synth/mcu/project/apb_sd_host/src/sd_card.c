/* SDHC native mode, polled APB SD Host. FIFO is configured for 1024 words.
 * Host APB/reference clock is 100MHz; M1 and DMA remain 50MHz.
 * Identification: /250 = 400kHz. CMD6-confirmed HS permits divider0/50MHz.
 * CPU reads/probes use at most seven sectors in the native FIFO. DDR DMA
 * uses external 32KiB staging and up to 63 sectors; CMD12 stops each batch.
 */
#include "sd_card.h"
#include "board.h"
#include "apb_sd_host_dev.h"
#include "player_crc.h"
#include "ddr_audio.h"
#include <stdio.h>
#include <string.h>

#define H APB_SD1
/* Override only in the host test to model bus write side effects. */
#ifndef SD_HOST_WRITE
#define SD_HOST_WRITE(reg,value) ((reg)=(value))
#endif
#ifndef SD_HOST_READ
#define SD_HOST_READ(reg) (reg)
#endif
#ifndef SD_EVENT_READ
#define SD_EVENT_READ(reg) (reg)
#endif
#if defined(__GNUC__)
typedef uint32_t sd_word_t __attribute__((__may_alias__));
#else
typedef uint32_t sd_word_t;
#endif
#define R1_ERRORS 0xFDFFE008UL
static uint32_t rca, sectors, last_error;
static uint32_t fifo_big_endian;
static uint8_t boot_sector[512];
static uint8_t read_probe[SD_READ_BATCH_SECTORS*512];
static uint32_t dma_retry_sector[128];
static uint32_t transfer_div=5;
static int high_speed;
static int multi_read;
static SdReadStats read_stats;
void sd_card_read_stats_reset(void) { memset(&read_stats,0,sizeof(read_stats)); }
void sd_card_read_stats_get(SdReadStats *stats) { if(stats) *stats=read_stats; }
static int read_transfer(uint32_t sector,uint8_t *data,uint32_t count);
static int read_recover(void);
static int select_read_mode(void);
static int select_high_speed(void);
uint32_t sd_card_clock_hz(void) { return 100000000UL/(2*(transfer_div+1)); }
uint32_t sd_card_read_batch_size(void) { return multi_read ? SD_READ_BATCH_SECTORS : 1; }
uint32_t sd_card_sectors(void) { return sectors; }
uint32_t sd_card_last_error(void) { return last_error; }
static int fail(uint32_t code) { last_error=code; return -1; }
/* Allow CDC acknowledgement to propagate by polling, without a 1ms sleep.
   Keep both acknowledgement forms and bounded retries: the v2 board showed
   that one zero write did not always remove CMD0 completion. */
static int poll_clear(volatile unsigned int *reg,uint32_t mask) {
    uint32_t i;
    for(i=0;i<256;i++) if(!(SD_EVENT_READ(*reg)&mask)) {
        read_stats.clear_polls+=i+1;return 1;
    }
    read_stats.clear_polls+=256;return 0;
}
/* Returns 0=already clear, 1=flags write, 2=zero write, -1=not cleared.
   No command or data transaction may start on a stale completion flag. */
static int clear_events(volatile unsigned int *reg,uint32_t mask) {
    uint32_t start=board_millis(),status;
    do {
        status=SD_EVENT_READ(*reg)&mask;
        if(!status) return 0;
        SD_HOST_WRITE(*reg,status);
        if(poll_clear(reg,mask)) {
            read_stats.clear_ms+=board_millis()-start;return 1;
        }
        ++read_stats.clear_retries;
        SD_HOST_WRITE(*reg,0);
        if(poll_clear(reg,mask)) {
            read_stats.clear_ms+=board_millis()-start;return 2;
        }
    } while((uint32_t)(board_millis()-start)<10);
    read_stats.clear_ms+=board_millis()-start;
    return -1;
}
static void cmd_log(uint32_t index,uint32_t arg,uint32_t status) {
    printf("SD CMD%lu arg=%08lx evt=%02lx cfg=%04lx div=%lu rst=%lu arg_rb=%08lx rsp0=%08lx\r\n",
        (unsigned long)index,(unsigned long)arg,(unsigned long)status,
        (unsigned long)H->command,(unsigned long)H->clock_divider,
        (unsigned long)H->reset,(unsigned long)H->argument,(unsigned long)H->response0);
}
static int cmd(uint32_t index,uint32_t arg,uint32_t rsp,uint32_t checks,uint32_t dir) {
    uint32_t start,status,previous=H->cmd_event_status&0x1f;
    int cleared=clear_events(&H->cmd_event_status,0x1f);
    if(cleared<0) {
        status=H->cmd_event_status;
        cmd_log(index,arg,status);
        return fail(0x70000000UL|(index<<16)|(status&0xffff));
    }
    H->cmd_timeout=0x7fffff;
    H->command=(index<<8)|rsp|checks|(dir<<5);
    SD_HOST_WRITE(H->argument,arg);
    start=board_millis();
    do {
        status=H->cmd_event_status;
        if(status&0x1e) {
            cmd_log(index,arg,status);
            return fail(0x10000000UL|(index<<16)|status);
        }
        if(status&1) {
            return 0;
        }
    } while((uint32_t)(board_millis()-start)<1000);
    cmd_log(index,arg,status);
    return fail(0x20000000UL|index);
}
static int r1(uint32_t index,uint32_t arg,uint32_t dir) {
    if(cmd(index,arg,1,0x18,dir)) return -1;
    if(H->response0&R1_ERRORS) return fail(H->response0);
    return 0;
}
int sd_card_sync(void) {
    uint32_t start=board_millis(), status;
    do {
        if(r1(13,rca,0)) return -1;
        status=H->response0;
        if((status&0x100) && ((status>>9)&15)==4) return 0;
        board_delay(1);
    } while((uint32_t)(board_millis()-start)<2000);
    return fail(0x30000000UL);
}
/* Decode only a structurally valid CSD v2. Long-response register order is
   not inferred from one version bit: WRITE_BL_LEN can imitate that bit.
   Accept MSW-first or LSW-first, with the last CRC/end byte present or
   removed. Normalize to the SD specification's bits 127:0 first. */
static int csd_sectors(const uint32_t raw[4],uint32_t *count) {
    uint32_t c[4],size=0,found_size=0;
    unsigned order,shift,i,matches=0,layout=0;
    *count=0;
    for(order=0;order<2;order++) for(shift=0;shift<2;shift++) {
        for(i=0;i<4;i++) c[i]=raw[order ? 3-i : i];
        if(shift) {
            for(i=0;i<3;i++) c[i]=(c[i]<<8)|(c[i+1]>>24);
            c[3]<<=8;
        }
        /* CSD_STRUCTURE, reserved bits, fixed 512-byte read/write lengths,
           erase fields and R2W_FACTOR from CSD v2 table 5-16. CRC/end bits
           are excluded because some controllers omit them. */
        if((c[0]&0xff000000UL)!=0x40000000UL ||
           ((c[1]>>16)&15)!=9 || (c[1]&0xefc0UL) ||
           (c[2]&0xffffUL)!=0x7f80UL ||
           ((c[3]>>22)&15)!=9 || ((c[3]>>26)&7)!=2 ||
           (c[3]&0xe03f8f00UL)) continue;
        size=((c[1]&0x3fUL)<<16)|(c[2]>>16);
        found_size=size; layout=order*2+shift; ++matches;
    }
    if(!matches) return fail(0x40000009UL);
    if(matches!=1) return fail(0x4000000aUL);
    (void)layout;
    /* Check before multiplication: 22-bit C_SIZE can exceed 32-bit sector
       count. This project deliberately limits media to at most 32 GiB. */
    if(found_size>65535UL) return fail(0x40000032UL);
    *count=(found_size+1)*1024UL;
    return 0;
}
/* Restart both host and card after an identification command timeout/error.
   Never resend an argument into a potentially active command engine. Only
   startup uses these bounded retries; fast read event polling stays unchanged. */
static int identify_card(void) {
    unsigned attempt;
    board_delay(100); /* allow card power/previous reconfiguration to settle */
    for(attempt=0;attempt<3;attempt++) {
    SD_HOST_WRITE(H->reset,1); board_delay(1); SD_HOST_WRITE(H->reset,0);
    H->cmd_event_enable=0; H->data_event_enable=0;
    H->clock_divider=124; H->control=0; /* 1-bit, 400kHz identification */
    if(H->clock_divider!=124 || H->control!=0 || H->reset!=0)
        return fail(0x70010000UL); /* APB register readback failed. */
    board_delay(10); /* more than 74 idle clock cycles */
    if(!cmd(0,0,0,0,0)) {
        board_delay(2);
        if(!cmd(8,0x1aa,1,0x18,0)) {
            if((H->response0&0xfff)!=0x1aa) return fail(0x40000008UL);
            last_error=0;return 0;
        }
    }
    if(attempt<2) {
        board_delay(20);
    }
    }
    return -1; /* Preserve the final command error; never mount a failed card. */
}
int sd_card_init(void) {
    uint32_t start, ocr=0, csd[4];
    sectors=0; rca=0; last_error=0; fifo_big_endian=0;
    transfer_div=5;multi_read=0;high_speed=0;
    if(identify_card()) return -1;
    start=board_millis();
    do {
        if(r1(55,0,0)) return -1;
        /* R3 has no valid CRC or command-index field. */
        if(cmd(41,0x40ff8000,1,0,0)) return -1;
        ocr=H->response0;
        if(ocr&0x80000000UL) break;
        board_delay(10);
    } while((uint32_t)(board_millis()-start)<3000);
    if((ocr&0xc0000000UL)!=0xc0000000UL) return fail(0x40000041UL);
    if(cmd(2,0,2,8,0) || cmd(3,0,1,0x18,0)) return -1;
    if(H->response0&0xe000) return fail(H->response0);
    rca=H->response0&0xffff0000UL;
    if(!rca) return fail(0x40000003UL);
    if(cmd(9,rca,2,8,0)) return -1;
    csd[0]=H->response0; csd[1]=H->response1;
    csd[2]=H->response2; csd[3]=H->response3;
    if(csd_sectors(csd,&sectors)) return -1;
    if(r1(7,rca,0) || sd_card_sync() || r1(55,rca,0) || r1(6,2,0)) {
        sectors=0; return -1;
    }
    H->control=1; /* only switch host to 4-bit after ACMD6 succeeds */
    H->clock_divider=5;
    if(sd_card_read(0,boot_sector)) { sectors=0; return -1; }
    /* Discover the FIFO byte order by the MBR/VBR signature before writes.
       Invalid media is left untouched. FatFs validates all BPB fields next. */
    if(boot_sector[510]==0x55 && boot_sector[511]==0xaa) fifo_big_endian=0;
    else if(boot_sector[509]==0x55 && boot_sector[508]==0xaa) fifo_big_endian=1;
    else { sectors=0; return fail(0x40000055UL); }
    if(select_high_speed() || select_read_mode()) { sectors=0;return -1; }
    return 0;
}
static int data_fail(uint32_t code,const char *op,uint32_t sector,uint32_t words) {
    printf("SD %s lba=%lu words=%lu evt=%02lx fifo=%02lx\r\n",op,
        (unsigned long)sector,(unsigned long)words,
        (unsigned long)H->data_event_status,(unsigned long)H->fifo_status);
    return fail(code);
}
static int data_done(const char *op,uint32_t sector,uint32_t words) {
    uint32_t status, start=board_millis();
    do {
        status=H->data_event_status;
        if(status&0x3e) return data_fail(0x50000000UL|status,op,sector,words);
        if(status&1) return 0;
    } while((uint32_t)(board_millis()-start)<2000);
    return data_fail(0x50000100UL,op,sector,words);
}
static int setup_data(void) {
    if(clear_events(&H->data_event_status,0x3f)<0)
        return fail(0x71000000UL|(H->data_event_status&0xffff));
    H->data_timeout=0xffffff;
    H->blkock_size=511; H->blkock_count=0; /* encoded count = actual - 1 */
    return 0;
}
/* SWITCH_FUNC returns a 64-byte data block, not an ACMD6 bus-width reply.
   Decode bytes in card order after the boot-sector FIFO endian check. */
static int switch_status(uint32_t argument,uint8_t status[64]) {
    uint32_t i,w,start;
    if(setup_data()) return -1;
    H->blkock_size=63;
    if(r1(6,argument,1)) return -1;
    start=board_millis();
    for(i=0;i<16;i++) {
        while(H->fifo_status&2) {
            if((H->data_event_status&0x3e) || (uint32_t)(board_millis()-start)>=1000)
                return fail(0x60060001UL);
        }
        w=SD_HOST_READ(H->rx_data);
        if(fifo_big_endian) w=__REV(w);
        status[4*i]=(uint8_t)w;status[4*i+1]=(uint8_t)(w>>8);
        status[4*i+2]=(uint8_t)(w>>16);status[4*i+3]=(uint8_t)(w>>24);
    }
    return data_done("CMD6 status",0,16);
}
static int select_high_speed(void) {
    uint8_t status[64];unsigned attempt;
    for(attempt=0;attempt<3;attempt++) {
        if(switch_status(0x00fffff1UL,status)) break;
        if(!(status[13]&2)) {
            puts("SD 25MHz.");last_error=0;return 0;
        }
        /* Busy bits are defined in status version1 and later. */
        if(status[17] && (status[29]&2)) { board_delay(1);continue; }
        if(switch_status(0x80fffff1UL,status)) break;
        if((status[16]&15)==1 && (!status[17] || !(status[29]&2))) {
            high_speed=1;last_error=0;
            puts("SD 50MHz.");return 0;
        }
        puts("SD switch; 25MHz.");last_error=0;return 0;
    }
    printf("SD6 fallback %08lx; 25MHz.\r\n",(unsigned long)last_error);
    /* Only reset the idle/failed host. Card selection and bus width survive. */
    transfer_div=5;
    if(read_recover()) return -1;
    last_error=0;return 0;
}
static int read_transfer(uint32_t sector,uint8_t *data,uint32_t count) {
    uint32_t i,w,start,words=count*128,error=0;
    int aligned=((uintptr_t)data&3)==0;
    ++read_stats.transfers;
    if(setup_data()) return -1;
    H->blkock_count=count-1;
    if(r1(count==1 ? 17 : 18,sector,1)) error=last_error;
    start=board_millis();
    for(i=0;!error && i<words;i++) {
        if(H->fifo_status&2) {
            ++read_stats.fifo_waits;
            do {
                if((H->data_event_status&0x3e) || (uint32_t)(board_millis()-start)>=2000) {
                    data_fail(0x60000001UL,"read",sector,i);error=last_error;break;
                }
            } while(H->fifo_status&2);
        }
        if(error) break;
        w=SD_HOST_READ(H->rx_data);
        if(fifo_big_endian) w=__REV(w);
        if(aligned) ((sd_word_t *)(void *)data)[i]=w;
        else {
            data[4*i]=(uint8_t)w; data[4*i+1]=(uint8_t)(w>>8);
            data[4*i+2]=(uint8_t)(w>>16); data[4*i+3]=(uint8_t)(w>>24);
        }
    }
    if(!error && data_done("read",sector,words)) error=last_error;
    /* CMD18 has no implicit card-side stop. R1b checks CRC/index AND busy. */
    if(count>1) {
        int stop=cmd(12,0,1,0x1c,0);
        if(!stop && (H->response0&R1_ERRORS)) stop=fail(H->response0);
        if(stop && !error) error=last_error;
    }
    if(!error) read_stats.sectors+=count;
    return error ? fail(error) : 0;
}
static int read_recover(void) {
    /* Reads are retryable. Stop the card at a known low clock, then discard
       partial/stale host FIFO contents without resetting the selected card. */
    H->clock_divider=5;
    (void)cmd(12,0,1,0x1c,0);
    SD_HOST_WRITE(H->reset,1);board_delay(1);SD_HOST_WRITE(H->reset,0);
    H->control=1;H->clock_divider=transfer_div;
    H->cmd_event_enable=0;H->data_event_enable=0;
    board_delay(1);
    if(H->reset || H->control!=1 || H->clock_divider!=transfer_div || !(H->fifo_status&2))
        return fail(0x60000008UL);
    return sd_card_sync();
}
int sd_card_read_blocks(uint32_t sector,uint8_t *data,uint32_t count) {
    uint32_t batch,error,i;
    if(!sectors || !count || sector>=sectors || count>sectors-sector || !data)
        return fail(0x60000000UL);
    while(count) {
        batch=multi_read && count>1 ? (count>SD_READ_BATCH_SECTORS ? SD_READ_BATCH_SECTORS : count) : 1;
        if(read_transfer(sector,data,batch)) {
            error=last_error;
            if(!multi_read && transfer_div==5) return -1;
            printf("SD read fallback: error=%08lx; 8.33MHz CMD17 retry.\r\n",(unsigned long)error);
            multi_read=0;transfer_div=5;
            ++read_stats.fallbacks;
            if(read_recover()) return fail(error);
            for(i=0;i<batch;i++) if(read_transfer(sector+i,data+i*512,1)) return -1;
        }
        sector+=batch;data+=batch*512;count-=batch;
    }
    last_error=0;return 0;
}
int sd_card_read(uint32_t sector,uint8_t *data) { return sd_card_read_blocks(sector,data,1); }
/* The external 32KiB BSRAM stage drains the official 4KiB RX FIFO while the
   card receives up to 63 sectors. CRC + CMD12 still precede every DDR commit;
   a failed receive discards only staging and retries through the CPU. */
static int fill_read_fifo(uint32_t sector,uint32_t count) {
    uint32_t error=0;
    ++read_stats.transfers;
    
    if(setup_data()) { return -1; }
    H->blkock_count=count-1;
    
    if(r1(count==1 ? 17 : 18,sector,1)) error=last_error;
    
    if(!error && ddr_audio_sd_buffer_begin(count*128,(int)fifo_big_endian)) error=0x6000000cUL;
    if(!error && data_done("DMA receive",sector,count*128)) error=last_error;
    
    if(count>1) {
        int stop=cmd(12,0,1,0x1c,0);
        if(!stop && (H->response0&R1_ERRORS)) stop=fail(H->response0);
        if(stop && !error) error=last_error;
    }
    
    if(!error && ddr_audio_sd_buffer_wait(count*128)) error=0x6000000dUL;
    if(error && ddr_audio_sd_buffer_abort()) error=0x6000000eUL;
    
    return error ? fail(error) : 0;
}
int sd_card_read_to_ddr(uint32_t sector,uint32_t count) {
    uint32_t batch,i,error;
    if(!sectors || !count || sector>=sectors || count>sectors-sector)
        return fail(0x60000000UL);
    while(count) {
        batch=multi_read && count>1 ? (count>SD_DMA_READ_BATCH_SECTORS ? SD_DMA_READ_BATCH_SECTORS : count) : 1;
        if(fill_read_fifo(sector,batch)) {
            error=last_error;
            if(!multi_read && transfer_div==5) return -1;
            printf("SD DMA receive fallback: error=%08lx; low-speed CPU retry.\r\n",(unsigned long)error);
            multi_read=0;transfer_div=5;++read_stats.fallbacks;
            if(read_recover()) return fail(error);
            for(i=0;i<batch;i++) {
                if(read_transfer(sector+i,(uint8_t *)(void *)dma_retry_sector,1)) return -1;
                if(ddr_audio_put_frames(dma_retry_sector,128)) return fail(0x6000000bUL);
            }
        } else {
            if(ddr_audio_sd_fifo(batch*128,(int)fifo_big_endian)) {
                /* DMA has already stopped/drained. Discard any remaining RX
                   words before future metadata reads or another track. */
                if(read_recover()) sectors=0;
                return fail(0x6000000bUL);
            }
            read_stats.sectors+=batch;++read_stats.dma_transfers;read_stats.dma_sectors+=batch;
        }
        sector+=batch;count-=batch;
    }
    last_error=0;return 0;
}
static uint32_t probe_crc(void) {
    uint32_t crc=0xffffffffUL,i,w;
    for(i=0;i<sizeof(read_probe);i+=4) {
        w=(uint32_t)read_probe[i]|((uint32_t)read_probe[i+1]<<8)|
            ((uint32_t)read_probe[i+2]<<16)|((uint32_t)read_probe[i+3]<<24);
        crc=player_crc_word(crc,w);
    }
    return crc;
}
static int select_read_mode(void) {
    static const uint8_t dividers[]={0,1,3,5};
    uint32_t reference,i,div,error,choice;int mode,result;
    /* Compare the same seven sectors at each clock/mode against conservative
       CMD17 reads. No FAT32 metadata or card contents are written. */
    for(i=0;i<SD_READ_BATCH_SECTORS;i++) if(read_transfer(i,read_probe+i*512,1)) return -1;
    reference=probe_crc();
    for(mode=1;mode>=0;mode--) for(choice=high_speed ? 0U : 1U;choice<4;choice++) {
        div=dividers[choice];
        transfer_div=div;H->clock_divider=div;
        if(mode) result=read_transfer(0,read_probe,SD_READ_BATCH_SECTORS);
        else {
            result=0;
            for(i=0;i<SD_READ_BATCH_SECTORS && !result;i++) result=read_transfer(i,read_probe+i*512,1);
        }
        if(!result && probe_crc()==reference) {
            multi_read=mode;last_error=0;
            return 0;
        }
        error=result ? last_error : 0x60000009UL;
        printf("SD read probe reject: div=%lu CMD%u error=%08lx\r\n",
            (unsigned long)div,mode ? 18 : 17,(unsigned long)error);
        transfer_div=5;
        if(read_recover()) return fail(error);
    }
    return fail(0x60000009UL);
}
static int write_sector_slow(uint32_t sector,const uint8_t *data) {
    uint32_t i,w,start;
    if(!sectors || sector>=sectors || !data) return fail(0x60000002UL);
    if(sd_card_sync()) return -1;
    if(setup_data()) return -1;
    /* FIFO_Depth=10 provides 1024 words. Queue the entire sector plus one
       prefetch guard word. The on-card block length stays exactly 512 bytes.
       The v5 board still underflowed with 128 queued words; this tests the
       boundary-prefetch hypothesis and verifies every written sector. */
    if(!(H->fifo_status&8)) return data_fail(0x60000004UL,"write-stale",sector,0);
    start=board_millis();
    for(i=0;i<129;i++) {
        while(H->fifo_status&4) {
            if((uint32_t)(board_millis()-start)>=2000)
                return data_fail(0x60000003UL,"write-fill",sector,i);
        }
        w=0;
        if(i<128) {
            w=(uint32_t)data[4*i]|((uint32_t)data[4*i+1]<<8)|
              ((uint32_t)data[4*i+2]<<16)|((uint32_t)data[4*i+3]<<24);
            if(fifo_big_endian) w=__REV(w);
        }
        SD_HOST_WRITE(H->tx_data,w);
    }
    /* Wait for the asynchronous FIFO status to reflect the queued data. */
    start=board_millis();
    while(H->fifo_status&8) {
        if((uint32_t)(board_millis()-start)>=10)
            return data_fail(0x60000005UL,"write-empty",sector,129);
    }
    if(r1(24,sector,2)) return -1;
    if(data_done("write",sector,128)) return -1;
    if(sd_card_sync()) return -1; /* card has finished programming */
    /* A guard word may remain. Reset only the idle host to empty its FIFOs;
       no CMD0/card reset is sent. Restore the selected card's bus mode and
       clock, then confirm the card is still ready before read-back. */
    SD_HOST_WRITE(H->reset,1); board_delay(1); SD_HOST_WRITE(H->reset,0);
    H->control=1; H->clock_divider=5;
    H->cmd_event_enable=0; H->data_event_enable=0;
    board_delay(1);
    if(H->reset || H->control!=1 || H->clock_divider!=5 || !(H->fifo_status&8))
        return data_fail(0x60000007UL,"write-host-reset",sector,129);
    if(sd_card_sync() || sd_card_read(sector,boot_sector)) return -1;
    if(memcmp(data,boot_sector,512)) {
        for(i=0;i<512;i++) if(data[i]!=boot_sector[i]) {
            printf("SD verify offset=%lu expected=%02x got=%02x\r\n",
                (unsigned long)i,(unsigned)data[i],(unsigned)boot_sector[i]);
            break;
        }
        return data_fail(0x60000006UL,"write-verify",sector,128);
    }
    return 0;
}
int sd_card_write(uint32_t sector,const uint8_t *data) {
    int result;
    /* Fast-clock probes validate reads only. Preserve the previous write-test
       rate, including its readback, then restore the selected read clock. */
    H->clock_divider=5;result=write_sector_slow(sector,data);
    H->clock_divider=transfer_div;return result;
}
