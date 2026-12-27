#include "network_display.h"
#include "board.h"
#include <stdio.h>
#ifdef NETWORK_DISPLAY_TEST
extern uint32_t network_test_read(unsigned offset);
extern void network_test_write(unsigned offset,uint32_t value);
#define rd network_test_read
#define wr network_test_write
#else
#define NET_BASE 0x60000600UL
static uint32_t rd(unsigned offset){return *(volatile uint32_t *)(NET_BASE+offset);}
static void wr(unsigned offset,uint32_t value){*(volatile uint32_t *)(NET_BASE+offset)=value;}
#endif
/* A per-channel mask preserves a note held simultaneously on two channels.
 * These are physical key states: note-off clears the key even under CC64.
 * CC/pedal/timbre changes are already represented in the final mixed PCM. */
static uint32_t held[16][3],poll_ms,previous_flags,previous_drops;
static void publish(void){
    unsigned channel,word;uint32_t bits;
    for(word=0;word<3;word++){
        bits=0;
        for(channel=0;channel<15;channel++)bits|=held[channel][word];
        wr(4+4*word,bits);
    }
    wr(16,1); /* Commit all three words as one held-payload snapshot. */
}
void network_display_reset(void){
    unsigned channel,word;
    for(channel=0;channel<16;channel++)for(word=0;word<3;word++)held[channel][word]=0;
    publish();
}
int network_display_init(void){
    if(rd(36)!=0x4e455431UL){puts("NET1 missing; matching FPGA required.");return -1;}
    network_display_reset();wr(0,1);
    poll_ms=board_millis();previous_flags=0xffffffffUL;previous_drops=0;
    return 0;
}
void network_display_midi(uint8_t status,uint8_t a,uint8_t b){
    unsigned channel=status&15U,note,word;uint32_t mask;
    if(status==0xff){network_display_reset();return;}
    /* Only channels1..15 produce sound in this instrument. */
    if(status>=0xf0 || channel>=15)return;
    if((status&0xf0)==0xb0 && (a==120 || a==123)){
        held[channel][0]=held[channel][1]=held[channel][2]=0;publish();return;
    }
    if((status&0xf0)!=0x80 && (status&0xf0)!=0x90)return;
    if(a<21 || a>108)return;
    note=(unsigned)a-21U;word=note>>5;mask=1UL<<(note&31U);
    if((status&0xf0)==0x90 && b)held[channel][word]|=mask;
    else held[channel][word]&=~mask;
    publish();
}
void network_display_poll(void){
    uint32_t now=board_millis(),flags,drops;
    if((uint32_t)(now-poll_ms)<1000U)return;
    poll_ms=now;flags=rd(20)&0x7fU;drops=rd(28);
    if(flags!=previous_flags || drops!=previous_drops){
        printf("NET=%02lx drop=%lu abort=%lu\r\n",(unsigned long)(flags&0x7fU),
            (unsigned long)drops,(unsigned long)rd(32));
        previous_flags=flags;previous_drops=drops;
    }
}
