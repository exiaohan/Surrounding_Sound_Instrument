// Cortex-M1 FM control. Hardware retains all six-operator DSP and envelopes.
#include <stdint.h>
#include <string.h>
#include <stdio.h>
#include "board.h"
#include "fm_control.h"
#include "patch.h"
#include "perf.h"
#include "sysex.h"
#include "flash25.h"
#include "preset_bank_rom1a.h"
#include "preset_bank_rom1b.h"
#include "preset_bank_rom2a.h"
#include "preset_bank_rom2b.h"
#define FM_BASE 0x60000500UL
#ifndef FM_CONTROL_HOST
void dx7_reg_write(uint32_t address,uint32_t value) { *(volatile uint32_t *)(FM_BASE+address)=value; }
uint32_t dx7_reg_read(uint32_t address) { return *(volatile uint32_t *)(FM_BASE+address); }
#endif
// MIDI ch1: banks0/1; ch2: banks2/3. Two independent32-voice timbres. PCM ch3..15.
typedef struct { int8_t note;uint8_t held,sustained;uint32_t age; } FmVoice;
static FmVoice voices[64];
static uint8_t preset[4],pedal[4];
/* CC0 is pending Bank Select: only Program Change applies a new patch.
   Both16-voice halves of each MIDI channel receive the same selection. */
static uint8_t rom_bank[4],user_bank[4];
static const uint8_t *const factory_banks[4]={
 preset_bank_rom1a,preset_bank_rom1b,preset_bank_rom2a,preset_bank_rom2b
};
static uint32_t sequence,sysex_time;
static uint8_t initialized,bank_valid;
void fw_bg_poll(void) { /* UART IRQ continues receiving during patch writes. */ }
static void key(unsigned voice,unsigned init,unsigned down) { dx7_reg_write(DX_KEY,dx_voice_key(voice,init,down)); }
static unsigned group_mask(uint8_t channel) { return channel==0 ? 3U : channel==1 ? 12U : 0U; }
static void release_voice(unsigned v) {
 key(v,0,0);perf_voice_off(v);voices[v].held=voices[v].sustained=0;
}
static const uint8_t *packed(unsigned group,unsigned p) {
 return (bank_valid && user_bank[group] ? g_bank_ram : factory_banks[rom_bank[group]])+(p&31U)*128U;
}
static void load_group(unsigned group,unsigned program) {
 unsigned v;const uint8_t *p=packed(group,program);preset[group]=(uint8_t)(program&31U);
 perf_group_reset((int)group);pedal[group]=0;
 for(v=group*16;v<group*16+16;v++) {
  release_voice(v);voices[v].note=-1;patch_load_voice((int)v,p);
 }
}
static void all_off(unsigned mask,int hard) {
 unsigned v,g;
 for(g=0;g<4;g++) if(mask&(1U<<g)) { pedal[g]=0;perf_group_reset((int)g); }
 for(v=0;v<64;v++) if(mask&(1U<<(v/16))) { release_voice(v);voices[v].note=-1; }
 if(hard) dx7_reg_write(0x90,mask);
}
int fm_control_init(void) {
 unsigned v,g;
 if(dx7_reg_read(0x7c)!=0x464d4732UL || dx7_reg_read(0x80)!=64) return -1;
 if(dx7_reg_read(DX_MOD_CAP)!=0x464d4432UL)return -1;
 dx7_reg_write(0x84,0);initialized=0;
 memset(voices,0,sizeof(voices));for(v=0;v<64;v++) voices[v].note=-1;
 memcpy(g_bank_ram,preset_bank_rom1a,sizeof(g_bank_ram));bank_valid=1;
 sequence=0;sysex_reset();perf_init();
 for(g=0;g<4;g++) { pedal[g]=0;rom_bank[g]=0;user_bank[g]=0;load_group(g,g<2 ? 10 : 16); }
 initialized=1;return 0;
}
void fm_control_start(void) { dx7_reg_write(0x84,1); }
void fm_control_stop(void) { dx7_reg_write(0x84,0); }
uint32_t fm_control_fault(void) {
 uint32_t fault=dx7_reg_read(0x30);
 if(fault) printf("FM/hybrid fault detail: combined=%08lx hybrid=%lu FM_remaining=%lu.\r\n",
  (unsigned long)fault,(unsigned long)dx7_reg_read(0x8c),(unsigned long)dx7_reg_read(0x88));
 return fault;
}
void fm_control_byte(uint8_t byte) {
 sysex_state_t state;unsigned g;
 if(!initialized || byte>=0xf8) return; // MIDI real-time cannot abort a dump.
 if(byte==0xf0) bank_valid=0;
 state=sysex_feed(byte);sysex_time=board_millis();
 if(state==SYSEX_DONE) { bank_valid=1;for(g=0;g<4;g++){user_bank[g]=1;load_group(g,preset[g]);}sysex_reset(); }
 else if(state==SYSEX_ERR) sysex_reset();
}
void fm_control_event(uint8_t status,uint8_t a,uint8_t b) {
 unsigned mask,g,v,slot=64;uint32_t oldest=0xffffffffUL;
 if(!initialized) return;
 if(status==0xff) { all_off(15,1);perf_init();sysex_reset();return; }
 mask=group_mask(status&15);if(!mask) return;
 if((status&0xf0)==0x90 && b) {
  // Retrigger steals its prior ownership; choose free, released, then oldest.
  for(v=0;v<64;v++) if((mask&(1U<<(v/16))) && voices[v].note==(int)a && (voices[v].held||voices[v].sustained)) release_voice(v);
  for(v=0;v<64;v++) if((mask&(1U<<(v/16))) && voices[v].note<0) { slot=v;break; }
  if(slot==64) for(v=0;v<64;v++) if((mask&(1U<<(v/16))) && !voices[v].held && !voices[v].sustained && voices[v].age<oldest) { oldest=voices[v].age;slot=v; }
  if(slot==64) for(v=0;v<64;v++) if((mask&(1U<<(v/16))) && voices[v].age<oldest) { oldest=voices[v].age;slot=v; }
  if(slot==64) return;
  release_voice(slot);perf_voice_on((int)slot,(int)(slot/16));
  /* External MIDI velocity is already1..127; preserve it exactly. */
  patch_note_on((int)slot,a,b);key(slot,1,1);
  voices[slot].note=(int8_t)a;voices[slot].held=1;voices[slot].sustained=0;voices[slot].age=++sequence;return;
 }
 if((status&0xf0)==0x80 || ((status&0xf0)==0x90 && !b)) {
  for(v=0;v<64;v++) if((mask&(1U<<(v/16))) && voices[v].note==(int)a && voices[v].held) {
   voices[v].held=0;if(pedal[v/16]) voices[v].sustained=1;else release_voice(v);
  }
  return;
 }
 if((status&0xf0)==0xb0 && (a==120 || a==123)) { all_off(mask,a==120);return; }
 for(g=0;g<4;g++) if(mask&(1U<<g)) {
  switch(status&0xf0) {
   case 0xc0: load_group(g,a);break;
   case 0xd0: perf_aftertouch((int)g,a);break;
   case 0xe0: perf_bend((int)g,a|((int)b<<7));break;
   case 0xb0:
    switch(a) {
     case 0:
      if(b<4) { rom_bank[g]=b;user_bank[g]=0; }
      break;
     case 1: perf_wheel((int)g,b);break;
     case 7: perf_volume((int)g,b);break;
     case 10: perf_pan((int)g,b);break;
     case 91: perf_reverb((int)g,b);break;
     case 100: case 101: case 6: case 38:perf_rpn((int)g,a,b);break;
     case 121:
      perf_rpn((int)g,a,b);pedal[g]=0;
      for(v=g*16;v<g*16+16;v++)if(voices[v].sustained)release_voice(v);
      break;
     case 64:
      pedal[g]=b>=64;
      if(!pedal[g]) for(v=g*16;v<g*16+16;v++) if(voices[v].sustained) release_voice(v);
      break;
    }
    break;
  }
 }
}
void fm_control_poll(void) {
 uint32_t now;
 if(!initialized) return;
 now=board_millis();
 if(sysex_active() && (uint32_t)(now-sysex_time)>500) sysex_reset();
 /* PEG/LFO/AMS are autonomous; no per-voice background rewrites. */
}
