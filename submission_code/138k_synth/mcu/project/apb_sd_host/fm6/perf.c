/* DX7 performance controls. PEG/LFO and operator modulation run in hardware.
 * No per-voice modulation refresh work is scheduled on the Cortex-M1.
 * The existing CC1->pitch and channel-pressure->pitch+amp routes are retained;
 * intrinsic patch depth and controller depth merge by maximum, in FMD2 RTL.
 */
#include "perf.h"
#include "patch.h"

typedef struct {
    uint16_t bend,active;
    uint8_t wheel,at,vol,pan,send;
    uint8_t rpn_msb,rpn_lsb,bend_semitones,bend_cents;
} group_t;
static group_t g[PERF_NGROUPS];
static const uint8_t gain_reg[PERF_NGROUPS]={0x40,0x44,0x50,0x54};
static const uint8_t send_reg[PERF_NGROUPS]={0x48,0x4c,0x58,0x5c};
static uint8_t cc_value(int v) { return (uint8_t)(v<0?0:v>127?127:v); }
static uint16_t cc_gain(uint8_t v) { return (uint16_t)(((uint32_t)v*256u+63u)/127u); }
static void group_send_update(int group) {
    dx7_reg_write(send_reg[group],((uint32_t)cc_gain(g[group].vol)*cc_gain(g[group].send)+128u)>>8);
}
static void modulation_update(int group) {
    uint32_t pitch=g[group].wheel>g[group].at?g[group].wheel:g[group].at;
    uint32_t span=(uint32_t)g[group].bend_semitones*100u+g[group].bend_cents;
    int32_t bend=(int32_t)(((int64_t)((int32_t)g[group].bend-8192)*span*16777216LL)/9830400LL);
    dx7_reg_write(DX_MOD_BANK,(unsigned)group);
    dx7_reg_write(DX_MOD_CTRL,pitch|((uint32_t)g[group].at<<8)|(127u<<16));
    dx7_reg_write(DX_MOD_BEND,(uint32_t)bend);
}
void perf_init(void) {
    int i,v;
    for(i=0;i<PERF_NGROUPS;i++) {
        g[i].bend=8192;g[i].active=0;g[i].wheel=g[i].at=0;
        g[i].vol=127;g[i].pan=64;g[i].send=0;
        g[i].rpn_msb=g[i].rpn_lsb=127;g[i].bend_semitones=2;g[i].bend_cents=0;
        dx7_reg_write(gain_reg[i],256);group_send_update(i);perf_pan(i,64);modulation_update(i);
    }
    dx7_reg_write(DX_REVERB,8u<<1);
    for(v=0;v<FW_VOICE_COUNT;v++) {
        patch_set_pitch_off(v,0);patch_set_ol_off(v,0);patch_set_amd_off(v,0);
    }
}
void perf_tick(void) { /* FMD2 hardware updates without a software timebase. */ }
int perf_poll(void) { return 0; }
void perf_bend(int group,int v) {
    if((unsigned)group>=PERF_NGROUPS)return;
    g[group].bend=(uint16_t)(v&0x3fff);modulation_update(group);
}
void perf_wheel(int group,int v) {
    if((unsigned)group>=PERF_NGROUPS)return;
    g[group].wheel=cc_value(v);modulation_update(group);
}
void perf_aftertouch(int group,int v) {
    if((unsigned)group>=PERF_NGROUPS)return;
    g[group].at=cc_value(v);modulation_update(group);
}
void perf_rpn(int group,int cc,int v) {
    if((unsigned)group>=PERF_NGROUPS)return;
    if(cc==101)g[group].rpn_msb=cc_value(v);
    else if(cc==100)g[group].rpn_lsb=cc_value(v);
    else if(cc==121) {
        g[group].bend=8192;g[group].wheel=g[group].at=0;
        g[group].rpn_msb=g[group].rpn_lsb=127;modulation_update(group);
    } else if(g[group].rpn_msb==0 && g[group].rpn_lsb==0) {
        if(cc==6)g[group].bend_semitones=(uint8_t)(v>24?24:cc_value(v));
        else if(cc==38)g[group].bend_cents=(uint8_t)(v>99?99:cc_value(v));
        modulation_update(group);
    }
}
void perf_volume(int group,int v) {
    if((unsigned)group>=PERF_NGROUPS)return;
    g[group].vol=cc_value(v);dx7_reg_write(gain_reg[group],cc_gain(g[group].vol));group_send_update(group);
}
void perf_pan(int group,int v) {
    int voice;
    if((unsigned)group>=PERF_NGROUPS)return;
    g[group].pan=cc_value(v);
    for(voice=group*FW_VOICES_PER_GROUP;voice<(group+1)*FW_VOICES_PER_GROUP;voice++)
        dx7_reg_write(DX_PAN,dx_voice_pan(voice,g[group].pan>>3));
}
void perf_reverb(int group,int v) {
    if((unsigned)group>=PERF_NGROUPS)return;
    g[group].send=cc_value(v);group_send_update(group);
    if(g[group].send)dx7_reg_write(DX_REVERB,dx7_reg_read(DX_REVERB)|1u);
}
void perf_voice_on(int voice,int group) {
    voice&=FW_VOICE_MASK;
    if((unsigned)group>=PERF_NGROUPS || voice/FW_VOICES_PER_GROUP!=group)return;
    g[group].active|=(uint16_t)(1u<<(voice%FW_VOICES_PER_GROUP));
    dx7_reg_write(DX_PAN,dx_voice_pan(voice,g[group].pan>>3));
}
void perf_voice_off(int voice) {
    voice&=FW_VOICE_MASK;g[voice/FW_VOICES_PER_GROUP].active&=(uint16_t)~(1u<<(voice%FW_VOICES_PER_GROUP));
}
void perf_group_reset(int group) { if((unsigned)group<PERF_NGROUPS)g[group].active=0; }
uint8_t perf_vel_curve(int curve,int vel) {
    if(vel<=0)return 0;
    if(vel>127)vel=127;
    if(curve==1)return (uint8_t)(vel*vel/127);
    if(curve==2){int d=127-vel;return (uint8_t)(127-d*d/127);}
    return (uint8_t)vel;
}
