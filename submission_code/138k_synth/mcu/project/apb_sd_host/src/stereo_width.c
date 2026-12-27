#include "stereo_width.h"
#include <stdio.h>
#ifdef STEREO_WIDTH_TEST
extern uint32_t width_test_read(unsigned offset);
extern void width_test_write(unsigned offset,uint32_t value);
#define RD width_test_read
#define WR width_test_write
#else
static uint32_t RD(unsigned offset){return *(volatile const uint32_t *)(0x60000700UL+offset);}
static void WR(unsigned offset,uint32_t value){*(volatile uint32_t *)(0x60000700UL+offset)=value;}
#endif
static int stereo_width_pfx2;
unsigned stereo_width_coefficient(unsigned value) {
    if(value>127)value=127;
    return value<=64 ? value*2U : 128U+((value-64U)*128U+31U)/63U;
}
static void set_width(unsigned channel,unsigned coefficient) {
    WR(4,channel);WR(8,coefficient);
}
static void reset_all(void) {
    unsigned channel;for(channel=0;channel<15;channel++) {
        set_width(channel,128);
        if(channel>=2){WR(16,256);WR(20,256);WR(24,0);}
    }
    /* PFX2 gates the percussion-only CC91 extension. */
    if(stereo_width_pfx2){WR(4,15);WR(24,0);}
}
int stereo_width_init(void) {
    int pfx2;
    uint32_t capability;
    stereo_width_pfx2=0;
    if(RD(0)!=0x53545731UL){puts("STW1 missing; matching FPGA required.");return -1;}
    capability=RD(40);
    if(capability!=0x50465831UL && capability!=0x50465832UL){puts("PFX missing; matching FPGA required.");return -1;}
    /* Offset40 exists on legacy PFX1. Never probe an unmapped extension
       register on old hardware: its APB PSLVERR would cause a bus fault. */
    pfx2=capability==0x50465832UL;
    stereo_width_pfx2=pfx2;
    reset_all();
    return 0;
}
int stereo_width_midi(uint8_t status,uint8_t a,uint8_t b) {
    unsigned channel=status&15U;
    if(status==0xff){reset_all();return 0;}
    if((status&0xf0U)!=0xb0U)return 0;
    if(channel==15){
        if(!stereo_width_pfx2)return 0;
        if(a==91){WR(4,15);WR(24,((unsigned)b*256U+63U)/127U);return 1;}
        if(a==121){WR(4,15);WR(24,0);}
        return 0;
    }
    if(a==20){set_width(channel,stereo_width_coefficient(b));return 1;}
    if(channel>=2 && a==10){
        unsigned left=b<=64 ? 256U:((127U-b)*256U+31U)/63U;
        unsigned right=b>=64 ? 256U:((unsigned)b*256U+32U)/64U;
        WR(4,channel);WR(16,left);WR(20,right);return 1;
    }
    if(channel>=2 && a==91){WR(4,channel);WR(24,((unsigned)b*256U+63U)/127U);return 1;}
    if(a==121){set_width(channel,128);if(channel>=2){WR(16,256);WR(20,256);WR(24,0);}}
    return 0;
}
