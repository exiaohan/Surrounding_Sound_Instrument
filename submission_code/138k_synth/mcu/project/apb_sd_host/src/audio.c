#include "audio.h"
#include "audio_scene.h"
#include "es9081.h"
#include <stdio.h>
typedef struct {
    volatile const uint32_t id;
    volatile uint32_t control,edge_hz;
    volatile const uint32_t level;
    volatile uint32_t data;
    volatile const uint32_t underruns,frames,depth,status;
    volatile uint32_t gain_shift;
    volatile uint32_t dma_mode;
} AudioRegs;
#ifdef AUDIO_TEST
extern void *audio_test_regs(void);
extern uint32_t audio_test_net_read(unsigned offset);
#define A ((AudioRegs *)audio_test_regs())
#define NET_READ(offset) audio_test_net_read(offset)
#else
#define A ((AudioRegs *)0x60000100UL)
#define NET_READ(offset) (*(volatile const uint32_t *)(0x60000600UL+(offset)))
#endif
#define AUDIO_GPIO (*(volatile uint32_t *)((volatile uint8_t *)A+0x34))
int audio_init(uint32_t rate) {
    uint32_t id=A->id;
    uint32_t backend=*(volatile const uint32_t *)((volatile uint8_t *)A+0x3c);
    int old_capability=(id==0x41554434UL && backend==0x4d314933UL);
    int frame8_capability=(id==0x41554638UL && backend==0x4d314938UL);
    if((!old_capability && !frame8_capability) || A->depth!=512 ||
       *(volatile const uint32_t *)((volatile uint8_t *)A+0x4c)!=24 ||
       rate<8000 || rate>48000 || (frame8_capability && rate!=44100UL)) return -1;
    A->control=4; /* mute, stop and empty FIFO */
    A->dma_mode=0;
    A->edge_hz=rate*64UL;
    A->gain_shift=0; /* legacy fixed player converts gain in software */
    if(A->edge_hz!=rate*64UL) return -1;
    /* A digital-engine/clock fault is still fatal. DAC availability is optional
       only when the matching, enabled Ethernet output exists. */
    if((audio_clock_status()&7U)!=7U) return -1;
    if(!es9081_init(rate)) {
        return 0;
    }
    if(NET_READ(0x24)!=0x4e455431UL || !(NET_READ(0)&1U)) {
        puts("AUDIO OUTPUT failed: DAC unavailable and NET1 output not enabled.");
        return -1;
    }
    /* Bit2=CHIP_EN remains LOW; bit3 starts WS/SD and enables PCM.
       Start the Ethernet tap even when DAC setup failed with WS/SD gated.
       No further DAC I2C traffic occurs once the digital stream is running. */
    AUDIO_GPIO=0x0b;
    if((AUDIO_GPIO&0x0cU)!=0x08U) return -1;
    puts("AUDIO OUTPUT: Ethernet only; ES9081 disabled (CHIP_EN=0), digital PCM enabled.");
    return 0;
}
uint32_t audio_level(void) { return A->level; }
uint32_t audio_capacity(void) { return A->depth; }
uint32_t audio_underruns(void) { return A->underruns; }
uint32_t audio_frames(void) { return A->frames; }
uint32_t audio_clock_status(void) { return *(volatile const uint32_t *)((volatile uint8_t *)A+0x40); }
uint32_t audio_bclk_count(void) { return *(volatile const uint32_t *)((volatile uint8_t *)A+0x44); }
uint32_t audio_cdc_faults(void) { return *(volatile const uint32_t *)((volatile uint8_t *)A+0x48); }
void audio_put(uint32_t frame) { A->data=frame; }
void audio_start(void) { A->control=3; }
void audio_stop(void) { A->control=4; }
void audio_pause(void) { A->control=11; } /* retain FIFO; ES9081 I2S clocks continue with silence after this frame */
void audio_resume(void) { A->control=3; }
void audio_set_gain(unsigned shift) { if(shift<=15) A->gain_shift=shift; }
void audio_set_dma(int enabled) { A->dma_mode=enabled!=0; }
