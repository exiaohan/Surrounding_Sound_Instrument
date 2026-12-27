#include "piano.h"
#if PLAYER_FM6
#include "fm_control.h"
#endif
#include "midi_inputs.h"
#include "wav.h"
#include "ddr_audio.h"
#include "audio.h"
#include "midi_debug.h"
#include "network_display.h"
#include "stereo_width.h"
#include "board.h"
#include "sd_card.h"
#include "player_crc.h"
#include "extra_sample_catalog.h"
#include "resource_catalog_v3_candidate.h"
#include "resource_catalog_v3_generated.h"
#include "resource_catalog_v4_generated.h"
#include "resource_prepare_v2.h"
#include "mono_pcm_pack.h"
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
#include "resource_prepare.h"
#endif
#if PLAYER_ORCHESTRA
#include "orchestra_bank.h"
#include "orchestra_lpf_map.h"
#define SAMPLE_COUNT (60U+ORCHESTRA_SAMPLES)
#else
#define SAMPLE_COUNT 60U
#endif
#if PLAYER_PERCUSSION
#include "percussion_bank.h"
#define PERCUSSION_FIRST_SAMPLE (60U+ORCHESTRA_SAMPLES)
#define PERCUSSION_WOODBLOCK_NOTE (PERCUSSION_NOTE_FIRST+PERCUSSION_INSTRUMENTS)
#define PERCUSSION_TAIKO_NOTE (PERCUSSION_WOODBLOCK_NOTE+1U)
/* Boot-fixed timbres for the dedicated channels (CH1/CH2 are FM and use no DDR):
 * CH3 piano (resource 0, IDs 0..59) plus its soft layer (resource 137), and the
 * CH16 pads 42/43, which play the C4 roots of Woodblock (115) and Taiko (116).
 * Stable catalog IDs; keep in sync with the App and ESP resident lists. */
#define PIANO_SOFT_RESOURCE 137U
#define WOODBLOCK_C4_SAMPLE 6849U
#define TAIKO_C4_SAMPLE 6879U
#undef SAMPLE_COUNT
#define SAMPLE_DRUM_END (PERCUSSION_FIRST_SAMPLE+PERCUSSION_SAMPLES)
#define EXTRA_FIRST_SAMPLE SAMPLE_DRUM_END
#define V3_FIRST_SAMPLE (EXTRA_FIRST_SAMPLE+EXTRA_SAMPLE_COUNT)
#define V3_SAMPLE_COUNT RESOURCE_V3_NEW_SAMPLE_COUNT
#define V4_FIRST_SAMPLE (V3_FIRST_SAMPLE+V3_SAMPLE_COUNT)
#define V4_SAMPLE_COUNT RESOURCE_V4_ADDON_SAMPLE_COUNT
#define SAMPLE_COUNT (V4_FIRST_SAMPLE+V4_SAMPLE_COUNT)
#if V3_FIRST_SAMPLE != RESOURCE_CATALOG_V3_BASE_SAMPLES
#error Catalog v3 was staged against a different legacy sample count
#endif
#if V4_FIRST_SAMPLE != RESOURCE_V4_BASE_SAMPLE_COUNT
#error Catalog v4 add-ons must append after stable sample ID 7399
#endif
#endif
#include <stdio.h>
#include <string.h>
#define MIX_BASE 0x60000400UL
#ifndef PIANO_REG_READ
#define PIANO_REG_READ(offset) (*(volatile const uint32_t *)(MIX_BASE+(offset)))
#define PIANO_REG_WRITE(offset,value) (*(volatile uint32_t *)(MIX_BASE+(offset))=(value))
#endif
typedef struct { uint32_t base,frames,loop_start,loop_end; } Sample;
typedef struct { uint32_t age;uint8_t note,channel,held,sustained,one_shot; } Voice;
/* DDR tail owns the catalog. Four native burst lines cache eight entries;
 * the full sample table stays in DDR rather than Cortex-M1 DTCM. */
#define SAMPLE_INDEX_RESERVE RESOURCE_CATALOG_V3_INDEX_RESERVE_BYTES
#define SAMPLE_INDEX_LINES 4U
typedef struct { Sample item[2];uint32_t tag; } SampleIndexLine;
static SampleIndexLine sample_cache[SAMPLE_INDEX_LINES];
static uint32_t sample_index_base,sample_pcm_end,sample_index_crc;
static unsigned sample_cache_valid,sample_index_ready;
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
#define PREPARE_DEADLINE_MS 600000UL
static uint32_t percussion_end;
static ResourceMask128 loaded_resources,loading_resources;
static uint16_t active_catalog=RESOURCE_PREPARE_CATALOG_LEGACY;
static uint16_t loading_catalog=RESOURCE_PREPARE_CATALOG_LEGACY;
static uint8_t pmod_frame[RP2_FRAME_MAX],pmod_pending[RP2_FRAME_MAX];
static uint16_t pmod_used,pmod_ready;
static ResourcePrepareDemux pmod_fm_demux;
static ResourcePrepareV2Stage pmod_v2_stage,pmod_v2_active;
static uint8_t pmod_v2_active_valid;
#endif
static Voice voices[PIANO_VOICES];
static uint8_t pedal[16];
#if PLAYER_ORCHESTRA
/* Independent orchestral timbre (CC1) and expression gain (CC11).
 * CC1=0 must never silence a General MIDI part. */
static uint8_t orchestra_volume[12],orchestra_expression[12],orchestra_dynamics[12];
#endif
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
/* Preserve the original piano/orchestra choices until a supported GM Program
 * Change selects a different installed PCM resource. */
static uint8_t channel_sample_resource[16]={0,0,0,1,2,3,4,5,6,7,8,9,10,11,12,0};
static uint8_t channel_bank_msb[16],channel_bank_lsb[16];
/* CH16 follows the song while one plays: the ESP sends CC0 on every channel at
 * play/seek/resume and CC120 at pause/stop/end. Idle CH16 is the 8 fixed pads
 * 36..43 (42/43 = Woodblock/Taiko); a song's bank 0 is the GM kit on all keys. */
static uint8_t ch16_song_bank;
#endif
static uint32_t sequence,errors;
static uint32_t audio_underrun_baseline;
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
static int load_pcm_plan(const ResourceMask128 *mask,int boot);
static const ResourceV4Instrument *v4_instrument(unsigned id);
static const ResourceV4Instrument *v4_instrument_for_sample(unsigned sample,unsigned *root_index);
static int sample_boot_resident(unsigned index);
static int resource_available(unsigned resource) {
    unsigned i;
    if(!resource || resource==PIANO_SOFT_RESOURCE) return 1;
    if(resource>=128U) {
        const ResourceV4Instrument *r=v4_instrument(resource);
        if(r && r->boot_resident) return 1;
        for(i=0;i<pmod_v2_stage.resource_count;i++) if(pmod_v2_stage.resources[i]==resource) return 1;
        if(pmod_v2_active_valid) for(i=0;i<pmod_v2_active.resource_count;i++) if(pmod_v2_active.resources[i]==resource) return 1;
        return 0;
    }
    return resource_mask128_has(&loaded_resources,resource) ||
           resource_mask128_has(&loading_resources,resource);
}
static int resource_for_index(unsigned index);
static unsigned v3_sample_count(unsigned ordinal) {
    const ResourceV3Instrument *inst;
    if(ordinal>=107U) return 0;
    inst=&resource_v3_instruments[ordinal];
    return inst->stride ? ((unsigned)inst->high-inst->low)/inst->stride+1U : 0U;
}
static unsigned v3_sample_first(unsigned ordinal) {
    unsigned i,first=V3_FIRST_SAMPLE;
    for(i=0;i<ordinal && i<107U;i++) first+=v3_sample_count(i);
    return first;
}
static const ResourceV4Instrument *v4_instrument(unsigned id) {
    unsigned i;for(i=0;i<RESOURCE_V4_ADDON_COUNT;i++)
        if(resource_v4_instruments[i].count && resource_v4_instruments[i].id==id) return &resource_v4_instruments[i];
    return 0;
}
static const ResourceV4Instrument *v4_instrument_for_sample(unsigned sample,unsigned *root_index) {
    unsigned i;for(i=0;i<RESOURCE_V4_ADDON_COUNT;i++) {
        const ResourceV4Instrument *r=&resource_v4_instruments[i];
        if(r->count && sample>=r->sample_first && sample<(unsigned)r->sample_first+r->count) {
            if(root_index)*root_index=sample-r->sample_first;return r;
        }
    }
    return 0;
}
#endif
/* Python Piano: round((velocity/127)^1.5 * 32768). The piano lane reuses
 * its otherwise-unused attack descriptor for this Q1.15 gain. */
static const uint16_t piano_velocity_q15[128]={
    /* Generated and independently checked by tools/test_piano_python.py. */
    0,23,65,119,183,256,336,424,518,618,724,835,952,1073,1199,1330,
    1465,1605,1748,1896,2048,2203,2363,2525,2692,2862,3035,3212,3392,3576,3762,3952,
    4144,4340,4539,4741,4945,5153,5363,5576,5792,6011,6232,6456,6682,6911,7143,7377,
    7614,7853,8095,8339,8585,8834,9085,9339,9595,9853,10113,10376,10641,10908,11177,11449,
    11722,11998,12276,12556,12838,13123,13409,13697,13988,14280,14574,14871,15169,15470,15772,16076,
    16382,16691,17001,17313,17626,17942,18260,18579,18900,19223,19548,19875,20203,20534,20866,21200,
    21535,21873,22212,22553,22895,23239,23585,23933,24283,24634,24986,25341,25697,26055,26414,26775,
    27138,27502,27868,28235,28604,28975,29347,29721,30097,30474,30852,31232,31614,31997,32382,32768
};
static int index_verify(void) {
    uint32_t words[8],crc=0xffffffffUL;unsigned i,j;
    for(i=0;i<(SAMPLE_COUNT+1)/2;i++) {
        if(ddr_audio_read_block(sample_index_base+i*32,words)) return -1;
        for(j=0;j<8;j++) crc=player_crc_word(crc,words[j]);
    }
    if(crc!=sample_index_crc) { puts("DDR CRC.");return -1; }
    sample_cache_valid=0;return 0;
}
static const Sample *sample_at(unsigned index) {
    unsigned line=(index/2)%SAMPLE_INDEX_LINES;
    SampleIndexLine *cached=&sample_cache[line];const Sample *sample;
    uint32_t words[8],base,stored_words;int mono;
    if(!sample_index_ready || index>=SAMPLE_COUNT) return 0;
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
    if(index<PERCUSSION_FIRST_SAMPLE) {
        int resource=resource_for_index(index);
        if(resource<0 || !resource_available((unsigned)resource)) return 0;
    }
#endif
    if(!(sample_cache_valid&(1U<<line)) || cached->tag!=index/2) {
        if(ddr_audio_read_block(sample_index_base+(index/2)*32,words)) goto failed;
        memcpy(cached->item,words,sizeof(cached->item));cached->tag=index/2;
        sample_cache_valid|=1U<<line;
    }
    sample=&cached->item[index%2];
    /* Live keyboards may play keys the song plan did not load: stay silent. */
    if(!sample->base && !sample->frames) return 0;
    mono=(int)(sample->base&1U);base=sample->base&~1UL;
    stored_words=mono ? ((sample->frames+15U)&~15UL)/2U : ((sample->frames+7U)&~7UL);
    if(base<4096 || (base&31) || base>=sample_pcm_end ||
       !sample->frames || stored_words>(sample_pcm_end-base)/4 ||
       (sample->loop_end && (sample->loop_start>=sample->loop_end || sample->loop_end>sample->frames)) ||
       (!sample->loop_end && sample->loop_start)) goto failed;
    return sample;
failed:
    ++errors;PIANO_REG_WRITE(4,0);return 0;
}
static MidiInputs midi;
static FATFS volume;
static FIL sample_file;
static uint32_t tail_words[128];
static int mix_wait(void) {
    uint32_t start=board_millis();
    while(PIANO_REG_READ(72)&2) if((uint32_t)(board_millis()-start)>50) return -1;
    return 0;
}
static void voice_command(unsigned index,unsigned command) {
    PIANO_REG_WRITE(12,index);PIANO_REG_WRITE(28,command);
}
static void release_voice(unsigned index,int pedal_up) {
    voice_command(index,voices[index].channel==2 && pedal_up ? 4 : 2);
}
static void all_off(unsigned channel,int fast) {
    unsigned i;
    for(i=0;i<PIANO_VOICES;i++) if(channel==16 || voices[i].channel==channel) {
        voices[i].held=voices[i].sustained=0;voice_command(i,fast ? 3 : 2);
    }
    if(channel==16) memset(pedal,0,sizeof(pedal));
}
static void channel_volume(unsigned channel,unsigned value) {
    uint32_t gain=(value*32768UL+63)/127;
#if PLAYER_ORCHESTRA
    if(channel>=3 && channel<=14) {
        unsigned instrument=channel-3;
        orchestra_volume[instrument]=(uint8_t)value;
        /* CC7 * expression -> Q1.15; round once, preserving zero/unity. */
        gain=(value*orchestra_expression[instrument]*32768UL+8064UL)/16129UL;
    }
#endif
    /* Reuse the existing per-channel hardware smoothing and voice gain. */
    PIANO_REG_WRITE(88,channel);PIANO_REG_WRITE(92,gain);
#if PLAYER_ORCHESTRA
    if(channel>=3 && channel<=14) {
        unsigned instrument=channel-3;
        PIANO_REG_WRITE(128,instrument);
        PIANO_REG_WRITE(132,orchestra_lpf_index[instrument][orchestra_dynamics[instrument]]);
    }
#endif
}
#if PLAYER_ORCHESTRA
static void channel_expression(unsigned channel,unsigned value,unsigned controller) {
    unsigned instrument=channel-3;
    if(controller==1) orchestra_dynamics[instrument]=(uint8_t)value;
    else orchestra_expression[instrument]=(uint8_t)value;
    channel_volume(channel,orchestra_volume[instrument]);
}
#endif
static void reset_volume(void) {
    unsigned i;
#if PLAYER_ORCHESTRA
    memset(orchestra_expression,127,sizeof(orchestra_expression));
    memset(orchestra_dynamics,127,sizeof(orchestra_dynamics));
#endif
    for(i=0;i<16;i++) channel_volume(i,100);
}
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
static void reset_sample_programs(void) {
    static const uint8_t defaults[16]={0,0,0,1,2,3,4,5,6,7,8,9,10,11,12,0};
    memcpy(channel_sample_resource,defaults,sizeof(defaults));
}
#endif
static const Sample *select_sample(unsigned channel,unsigned note,unsigned velocity,uint32_t *step,
                                  unsigned *attack,unsigned *release) {
    static const uint32_t steps[3]={61858,65536,69433};
    static const uint32_t v4_steps[5]={58386,61858,65536,69433,73562};
    *attack=*release=0;
#if PLAYER_ORCHESTRA
    if(channel>=3 && channel<=14) {
        unsigned resource=channel_sample_resource[channel],entry,local;int delta;
        if(note>127) return 0;
        if(active_catalog==4U && (pmod_v2_active.flags&2U) && pmod_v2_active_valid) {
            const ResourceV4AutoLayer *layer=resource_v4_find_auto_layer(resource_v4_auto_layers,
                RESOURCE_V4_AUTO_LAYER_COUNT,resource,velocity);
            if(layer) resource=layer->variant;
        }
        if(resource>=128U) {
            const ResourceV4Instrument *inst=v4_instrument(resource);int best_delta=0;
            if(!inst || !resource_v4_select_root(inst,note,&entry,&best_delta)) return 0;
            *step=inst->looped || !best_delta ? 65536U : v4_steps[best_delta+2];
            *attack=inst->attack;*release=inst->release;
            return sample_at(inst->sample_first+entry);
        }
        if(resource>=21) {
            const ResourceV3Instrument *inst;unsigned ordinal=resource-21U,local,root_index,count,first;int delta;
            if(ordinal>=107U) return 0;
            inst=&resource_v3_instruments[ordinal];count=v3_sample_count(ordinal);first=v3_sample_first(ordinal);
            if(!inst || note<inst->low || note>inst->high || !inst->stride) return 0;
            local=((unsigned)note-inst->low+inst->stride/2U)/inst->stride;
            if(local>=count) local=count-1U;
            root_index=(first-V3_FIRST_SAMPLE)+local;
            if(root_index>=V3_SAMPLE_COUNT) return 0;
            delta=(int)note-(int)(inst->low+local*inst->stride);
            if(inst->stride==1U && delta!=0) return 0;
            if(inst->stride==3U && (delta < -1 || delta > 1)) return 0;
            entry=first+local;*step=inst->looped ? 65536U : steps[delta+1];
            *attack=inst->attack;*release=inst->release;
            return sample_at(entry);
        }
        if(resource>=13) {
            const ExtraSampleInstrument *inst;
            unsigned ordinal=resource-13;
            if(ordinal>=EXTRA_RESOURCE_COUNT) return 0;
            inst=&extra_sample_instruments[ordinal];
            if(note<inst->low || note>inst->high) return 0;
            local=(unsigned)note-inst->low;
            entry=EXTRA_FIRST_SAMPLE+inst->first+local;
            *step=65536;*attack=inst->attack;*release=inst->release;
            return sample_at(entry);
        }
        if(resource) {
            const OrchestraInstrument *inst;
            unsigned orchestra=resource-1,root,found=255;
            if(orchestra>=12) return 0;
            inst=&orchestra_instruments[orchestra];
            if(note<inst->low || note>inst->high) return 0;
            for(local=0;local<inst->count;local++) {
                root=orchestra_roots[inst->first+local];
                if(root>=note) { found=local;break; }
            }
            if(found==255) return 0;
            if(orchestra==11 && found && found<inst->count &&
               orchestra_roots[inst->first+found]-note>=
               note-orchestra_roots[inst->first+found-1]) --found;
            entry=inst->first+found;delta=(int)note-(int)orchestra_roots[entry];
            /* Eleven instruments use the exact sampled pitch, no tuning.
               Harp fills missing black keys from the nearest white key. */
            if(delta && (orchestra!=11 || delta < -1 || delta > 1)) return 0;
            *step=steps[delta+1];*attack=inst->attack;*release=inst->release;
            return sample_at(60U+entry);
        }
        if(channel!=2) return 0;
    }
#endif
    if(channel==2U) {
        const ResourceV4AutoLayer *layer=resource_v4_find_auto_layer(resource_v4_auto_layers,
            RESOURCE_V4_AUTO_LAYER_COUNT,0U,velocity);
        if(layer) {
            const ResourceV4Instrument *inst=v4_instrument(layer->variant);
            unsigned sample_index;int delta;
            if(!resource_v4_piano_sample(inst,note,pedal[channel],&sample_index,&delta)) return 0;
            *step=steps[delta+1];*attack=inst->attack;*release=inst->release;
            return sample_at(sample_index);
        }
    }
    if(note<21 || note>108) return 0;
    {
        unsigned anchor=(note-21+1)/3;int delta=(int)note-(21+3*(int)anchor);
        *step=steps[delta+1];return sample_at((pedal[channel] ? 30U : 0U)+anchor);
    }
}

#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
static uint8_t resource_for_gm_program(unsigned program,unsigned bank_msb,unsigned bank_lsb) {
    unsigned i;
    if(program>=128) return 0xff;
    if(active_catalog==4U) {
        const ResourceV4Instrument *r=resource_v4_find_program(resource_v4_instruments,
            RESOURCE_V4_ADDON_COUNT,bank_msb,bank_lsb,program);
        if(r) return (uint8_t)r->id;
        if(bank_msb || bank_lsb) return 0xff;
    }
    switch(program) {
    case 0: return 0; case 40: return 1; case 41: return 2; case 42: return 3;
    case 43: return 4; case 46: return 12; case 56: return 7; case 57: return 8;
    case 58: return 10; case 60: return 9; case 68: return 6; case 71: return 5; case 73: return 11;
    default: break;
    }
    for(i=0;i<EXTRA_RESOURCE_COUNT;i++)
        if(extra_sample_instruments[i].program==program) return (uint8_t)(i+13);
    if(active_catalog==RESOURCE_PREPARE_CATALOG_V3 || active_catalog==4U)
        for(i=0;i<107U;i++) if(resource_v3_instruments[i].gm_program==program)
            return (uint8_t)(i+21U);
    return 0xff;
}
#endif
#if PLAYER_PERCUSSION
static const Sample *select_percussion(unsigned note,unsigned velocity) {
    const PercussionInstrument *instrument;unsigned layer;
    /* Pads 42/43 play the boot-resident Woodblock (115) and Taiko (116) C4
     * samples (idle CH16 or a song's bank 127); the mixer scales them by velocity. */
    if(note==PERCUSSION_WOODBLOCK_NOTE || note==PERCUSSION_TAIKO_NOTE) {
        if(!velocity || velocity>127) return 0;
        return sample_at(note==PERCUSSION_WOODBLOCK_NOTE ? WOODBLOCK_C4_SAMPLE : TAIKO_C4_SAMPLE);
    }
    if(note<PERCUSSION_NOTE_FIRST || note>=PERCUSSION_NOTE_FIRST+PERCUSSION_INSTRUMENTS ||
       !velocity || velocity>127) return 0;
    instrument=&percussion_instruments[note-PERCUSSION_NOTE_FIRST];
    for(layer=instrument->first;layer<instrument->first+instrument->count;layer++)
        if(velocity<=percussion_velocity_max[layer])
            return sample_at(PERCUSSION_FIRST_SAMPLE+layer);
    return 0;
}
static const Sample *select_gm_kit(unsigned note) {
    const ResourceV4Instrument *kit=v4_instrument(131U);unsigned i;
    if(!kit || !kit->boot_resident) return 0;
    for(i=0;i<kit->count;i++) { ResourceV4Root root=resource_v4_root_at(kit,i);if(root.key==note)
        return sample_at(kit->sample_first+i); }
    return 0;
}
#endif
static void midi_event(void *context,uint8_t status,uint8_t a,uint8_t b) {
        unsigned i,slot=PIANO_VOICES,channel=status&15;
    uint32_t mask[PIANO_VOICES/32],oldest=0xffffffffUL;
    (void)context;
    network_display_midi(status,a,b);
    if(stereo_width_midi(status,a,b)) return;
#if PLAYER_FM6
    fm_control_event(status,a,b);
#endif
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
    if(active_catalog==4U && status<0xf0 && (status&0xf0)==0xb0 && channel<16) {
        if(a==0) channel_bank_msb[channel]=b;
        else if(a==32) channel_bank_lsb[channel]=b;
    }
    if(status==0xff || (status==(0xb0|PERCUSSION_CHANNEL) && a==120)) ch16_song_bank=0;
    else if(status==(0xb0|PERCUSSION_CHANNEL) && a==0) ch16_song_bank=1;
    if((active_catalog==RESOURCE_PREPARE_CATALOG_EXTENDED || active_catalog==RESOURCE_PREPARE_CATALOG_V3 || active_catalog==4U) && status<0xf0 &&
       (status&0xf0)==0xc0 && channel>=2 && channel<=14) {
        uint8_t resource=resource_for_gm_program(a,channel_bank_msb[channel],channel_bank_lsb[channel]);
        if(resource!=0xff && ((resource==0 && channel==2) || (resource!=0 && channel!=2)))
            channel_sample_resource[channel]=resource;
        return;
    }
#endif
#if PLAYER_PERCUSSION
    if(status<0xf0 && channel==PERCUSSION_CHANNEL) {
        int gm=(ch16_song_bank && active_catalog==4U && channel_bank_msb[channel]==0 && (pmod_v2_active.flags&1U) &&
                channel_bank_lsb[channel]==0 && RESOURCE_V4_GM_KIT_READY && a>=35U && a<=81U);
        if((status&0xf0)==0x90 && b && (gm || (a>=PERCUSSION_NOTE_FIRST && a<=PERCUSSION_TAIKO_NOTE))) {
            /* A one-shot retains its tail after either form of Note Off. */
        } else if((status&0xf0)!=0xb0 || (a!=7 && a!=120 && a!=121 && a!=123)) return;
    }
#endif
#if PLAYER_ORCHESTRA
    if(status<0xf0 && (channel<2 || (channel>14
#if PLAYER_PERCUSSION
        && channel!=PERCUSSION_CHANNEL
#endif
        ))) return;
#elif PIANO_MIDI_CHANNEL != 0
    /* Consume all serial MIDI in the parser, but dispatch this channel only.
       System Reset (FF) has no channel and remains a global safety action. */
    if(status<0xf0 && channel!=PIANO_MIDI_CHANNEL-1U) return;
#endif
    if(mix_wait()) { ++errors;PIANO_REG_WRITE(4,0);return; }
    if(status==0xff) {
        all_off(16,1);reset_volume();
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
        reset_sample_programs();
#endif
        return;
    }
    /* MIX6 exposes four 32-bit banks. Never shift a Cortex-M1 word by >=32. */
    for(i=0;i<PIANO_VOICES/32;i++) { PIANO_REG_WRITE(124,i);mask[i]=PIANO_REG_READ(8); }
    for(i=0;i<PIANO_VOICES;i++) if(!(mask[i/32]&(1UL<<(i%32)))) voices[i].held=voices[i].sustained=0;
    if((status&0xf0)==0x90 && b) {
        uint32_t step;unsigned attack,release;
        const Sample *sample;
#if PLAYER_PERCUSSION
        if(channel==PERCUSSION_CHANNEL) {
            if(ch16_song_bank && active_catalog==4U &&
               channel_bank_msb[channel]==0 && channel_bank_lsb[channel]==0 && (pmod_v2_active.flags&1U))
                sample=select_gm_kit(a);
            else sample=select_percussion(a,b);
            step=65536;attack=8192;release=256;
        } else
#endif
        sample=select_sample(channel,a,b,&step,&attack,&release);
        if(!sample) return;
        /* Free voice, then quietest released voice, then oldest held voice. */
        for(i=0;i<PIANO_VOICES;i++) if(!(mask[i/32]&(1UL<<(i%32)))) { slot=i;break; }
        if(slot==PIANO_VOICES) {
            uint32_t quietest=0xffffffffUL;
            for(i=0;i<PIANO_VOICES;i++) if(!voices[i].held && !voices[i].sustained) {
                uint32_t env;PIANO_REG_WRITE(12,i);env=PIANO_REG_READ(32);
                if(env<quietest) { quietest=env;slot=i; }
            }
        }
        if(slot==PIANO_VOICES) for(i=0;i<PIANO_VOICES;i++) if(voices[i].age<=oldest) { oldest=voices[i].age;slot=i; }
        voices[slot].note=a;voices[slot].channel=(uint8_t)channel;
        voices[slot].held=1;voices[slot].sustained=0;voices[slot].age=++sequence;
        voices[slot].one_shot=(uint8_t)(channel==PERCUSSION_CHANNEL ||
            (channel>=2 && channel<=14 && channel_sample_resource[channel]>=13 &&
             channel_sample_resource[channel]<13U+EXTRA_RESOURCE_COUNT &&
             !extra_sample_instruments[channel_sample_resource[channel]-13].looped) ||
            (channel>=2 && channel<=14 && channel_sample_resource[channel]>=21 &&
             channel_sample_resource[channel]<128 &&
             resource_v3_instruments[channel_sample_resource[channel]-21].one_shot) ||
            (channel>=2 && channel<=14 && channel_sample_resource[channel]>=128 &&
             v4_instrument(channel_sample_resource[channel]) &&
             v4_instrument(channel_sample_resource[channel])->one_shot));
        {
            /* Pedal chooses the layer only at Note On; existing voices retain it. */
            PIANO_REG_WRITE(12,slot);PIANO_REG_WRITE(16,sample->base);
            PIANO_REG_WRITE(84,channel);PIANO_REG_WRITE(20,sample->frames);
            PIANO_REG_WRITE(100,step);PIANO_REG_WRITE(108,sample->loop_start);
            PIANO_REG_WRITE(112,sample->loop_end);
            PIANO_REG_WRITE(116,channel==2 ? piano_velocity_q15[b] : attack);
            PIANO_REG_WRITE(120,release);PIANO_REG_WRITE(24,b);PIANO_REG_WRITE(28,1);
        }
    } else if((status&0xf0)==0x80 || ((status&0xf0)==0x90 && !b)) {
        /* One note-off releases the oldest matching held instance. */
        for(i=0;i<PIANO_VOICES;i++) if(voices[i].held && voices[i].channel==channel && voices[i].note==a && voices[i].age<=oldest) {
            oldest=voices[i].age;slot=i;
        }
        if(slot<PIANO_VOICES) {
            /* Struck extra instruments play their natural sample tail after
             * MIDI Note Off, like the resident percussion samples. */
            if(voices[slot].one_shot) {
                voices[slot].held=voices[slot].sustained=0;
                return;
            }
            voices[slot].held=0;voices[slot].sustained=pedal[channel];
            if(!pedal[channel]) release_voice(slot,0);
        }
    } else if((status&0xf0)==0xb0) {
        if(a==7) channel_volume(channel,b);
#if PLAYER_ORCHESTRA
        else if((a==1 || a==11) && channel>=3 && channel<=14) channel_expression(channel,b,a);
#endif
        else if(a==64) {
            pedal[channel]=(uint8_t)(b>=64);
            if(!pedal[channel]) for(i=0;i<PIANO_VOICES;i++) if(voices[i].channel==channel && voices[i].sustained) {
                voices[i].sustained=0;release_voice(i,1);
            }
        } else if(a==120) { pedal[channel]=0;all_off(channel,1); }
        else if(a==123) {
            for(i=0;i<PIANO_VOICES;i++) if(voices[i].channel==channel && voices[i].held) {
                voices[i].held=0;voices[i].sustained=pedal[channel];
                if(!pedal[channel] && !voices[i].one_shot) release_voice(i,0);
            }
        } else if(a==121) {
#if PLAYER_ORCHESTRA
            if(channel>=3 && channel<=14) {
                orchestra_dynamics[channel-3]=127;
                channel_expression(channel,127,11);
            }
#endif
            pedal[channel]=0;
            for(i=0;i<PIANO_VOICES;i++) if(voices[i].channel==channel && voices[i].sustained) {
                voices[i].sustained=0;release_voice(i,1);
            }
        }
    }
}
static void din_midi_event(void *context,uint8_t status,uint8_t a,uint8_t b) {
    midi_debug_event(status,a,b);
    midi_event(context,status,a,b);
}
static void pmod_midi_event(void *context,uint8_t status,uint8_t a,uint8_t b) {
    midi_debug_pmod_event(status,a,b);
    midi_event(context,status,a,b);
}
static void raw_midi(unsigned source,uint8_t byte) {
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
    if(source==2) {
        if(byte==0xf0) { pmod_frame[0]=byte;pmod_used=1; }
        else if(pmod_used && pmod_used==1 && byte!=0x7d) pmod_used=0;
        else if(pmod_used) {
            if(pmod_used>=sizeof(pmod_frame)) pmod_used=0;
            else {
                pmod_frame[pmod_used++]=byte;
                if(byte==0xf7) {
                    if(!pmod_ready) { memcpy(pmod_pending,pmod_frame,pmod_used);pmod_ready=pmod_used; }
                    pmod_used=0;
                }
                if(byte&0x80 && byte!=0xf7) pmod_used=0;
            }
        }
    }
#endif
#if PLAYER_FM6
    {
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
        uint8_t out[2];unsigned i,n=resource_prepare_fm_filter(&pmod_fm_demux,source,byte,out);
        for(i=0;i<n;i++) fm_control_byte(out[i]);
#else
        fm_control_byte(byte);
#endif
    }
#else
    (void)source;(void)byte;
#endif
}
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
static int pmod_try_putc(void *context,uint8_t byte) {
    (void)context;return board_pmod_try_putc(byte);
}
static uint32_t pmod_millis(void *context) {
    (void)context;return board_millis();
}
static int pmod_v2_member(void *context,unsigned resource,unsigned sample) {
    int owner;(void)context;
    if(sample>=SAMPLE_COUNT || sample_boot_resident(sample)) return 0;
    owner=resource_for_index(sample);return owner>=0 && (unsigned)owner==resource;
}
/* Same manifest (flags, key count, key CRC, resources). The nonce is only a
 * request token: the ESP sends a fresh one with every QUERY before play/resume. */
static int pmod_v2_same_manifest(const ResourcePrepareV2Stage *a,const ResourcePrepareV2Request *b) {
    unsigned i;
    if(!a||!b||!pmod_v2_active_valid||active_catalog!=4U||
       a->flags!=b->flags||a->total!=rp2_u14(b->total)||a->expected_crc!=rp2_u35(b->crc)||
       a->resource_count!=b->count) return 0;
    for(i=0;i<b->count;i++) if(a->resources[i]!=b->ids[i]) return 0;
    return 1;
}
static int pmod_v2_has_resource(const ResourcePrepareV2Stage *s,unsigned id) {
    unsigned i;if(!s)return 0;for(i=0;i<s->resource_count;i++)if(s->resources[i]==id)return 1;return 0;
}
static void pmod_reply_v2(const ResourcePrepareV2Request *request,unsigned state) {
    uint8_t out[RP2_FRAME_MAX];unsigned n=rp2_encode(request,state,out,sizeof(out));
    if(n)(void)resource_prepare_send(out,n,pmod_try_putc,pmod_millis,0,100U);
}
static void pmod_v2_handle(const uint8_t *frame,unsigned length) {
    unsigned i;int state;ResourcePrepareV2Request request;ResourceMask128 mask;
    state=rp2_decode(frame,length,&request);
    if(state) {
        if((state==RP2_BAD_CATALOG || state==RP2_BAD_FRAME) && request.command>=1U && request.command<=4U)
            pmod_reply_v2(&request,(unsigned)state);
        return;
    }
    if(request.command==1) {
        for(i=0;i<request.count;i++) if(request.ids[i]>=128U &&
            !(request.ids[i]==131U && RESOURCE_V4_GM_KIT_READY) && !v4_instrument(request.ids[i])) {
            pmod_reply_v2(&request,RP2_BAD_RESOURCE);return;
        }
        if((request.flags&1U) && !RESOURCE_V4_GM_KIT_READY) { pmod_reply_v2(&request,RP2_BAD_RESOURCE);return; }
        state=rp2_begin(&pmod_v2_stage,&request);
        if(!state && (request.flags&1U) && !pmod_v2_has_resource(&pmod_v2_stage,131U)) state=RP2_BAD_PLAN;
        pmod_reply_v2(&request,(unsigned)state);return;
    }
    if(request.command==2) {
        state=rp2_keys(&pmod_v2_stage,&request,pmod_v2_member,0);
        pmod_reply_v2(&request,(unsigned)state);return;
    }
    if(request.command==4) {
        state=(rp2_u14(request.sequence)==0 && pmod_v2_same_manifest(&pmod_v2_active,&request) &&
               sample_index_ready && percussion_end>DDR_AUDIO_DATA_OFFSET) ? RP2_READY:RP2_NOT_PREPARED;
        pmod_reply_v2(&request,(unsigned)state);return;
    }
    state=rp2_validate_commit(&pmod_v2_stage,&request);
    if(state) { pmod_reply_v2(&request,(unsigned)state);return; }
    /* Same keys as the active plan (re-prepare after reconnect): adopt the new
     * nonce without reloading. Otherwise always load; never compare the stage
     * with itself, which acknowledged new songs without loading them. */
    if(pmod_v2_active_valid && active_catalog==4U && pmod_v2_active.flags==pmod_v2_stage.flags &&
       pmod_v2_active.total==pmod_v2_stage.total && pmod_v2_active.expected_crc==pmod_v2_stage.expected_crc &&
       pmod_v2_active.resource_count==pmod_v2_stage.resource_count &&
       !memcmp(pmod_v2_active.resources,pmod_v2_stage.resources,sizeof(pmod_v2_stage.resources)) &&
       !memcmp(pmod_v2_active.bitmap,pmod_v2_stage.bitmap,sizeof(pmod_v2_stage.bitmap))) {
        pmod_v2_stage.committed=1;pmod_v2_active=pmod_v2_stage;
        puts("PLAN same keys; reused.");pmod_reply_v2(&request,RP2_READY);return;
    }
    if(percussion_end<=DDR_AUDIO_DATA_OFFSET) { pmod_reply_v2(&request,RP2_NOT_PREPARED);return; }
    mask.word[0]=mask.word[1]=0;
    for(i=0;i<pmod_v2_stage.resource_count;i++) if(pmod_v2_stage.resources[i]<128U &&
        resource_mask128_add(&mask,pmod_v2_stage.resources[i])) { pmod_reply_v2(&request,RP2_BAD_RESOURCE);return; }
    pmod_reply_v2(&request,RP2_BUSY);loading_catalog=4U;
    if(load_pcm_plan(&mask,0)) {
        pmod_v2_active_valid=0;memset(&pmod_v2_stage,0,sizeof(pmod_v2_stage));
        pmod_reply_v2(&request,RP2_LOAD_FAILED);return;
    }
    pmod_v2_stage.committed=1;pmod_v2_active=pmod_v2_stage;pmod_v2_active_valid=1;
    pmod_reply_v2(&request,RP2_READY);
}
static void pmod_reply(const ResourcePrepareRequest *request,unsigned state) {
    uint8_t out[RESOURCE_PREPARE_FRAME_MAX];unsigned n;
    n=resource_prepare_encode(request,state,out);
    (void)resource_prepare_send(out,n,pmod_try_putc,pmod_millis,0,20U);
}
static void pmod_handle_pending(void) {
    uint8_t frame[RP2_FRAME_MAX];unsigned length;int state;ResourcePrepareRequest request;
    if(!pmod_ready) return;
    length=pmod_ready;memcpy(frame,pmod_pending,length);pmod_ready=0;
    if(length>4 && frame[4]==2) { pmod_v2_handle(frame,length);return; }
    state=resource_prepare_decode(frame,length,&request);
    if(state) {
        if(state!=RESOURCE_PREPARE_BAD_FRAME ||
           (request.count<=RESOURCE_PREPARE_MAX_IDS && length==15U+2U*request.count))
            pmod_reply(&request,(unsigned)state);
        return;
    }
    if(request.command==2) {
        state=(active_catalog==(request.catalog[0]|((uint16_t)request.catalog[1]<<7)) &&
               resource_prepare_is_loaded(percussion_end>DDR_AUDIO_DATA_OFFSET && sample_index_ready,
                                         &loaded_resources,&request.mask)) ? 0 : 6;
        pmod_reply(&request,(unsigned)state);return;
    }
    if(percussion_end<=DDR_AUDIO_DATA_OFFSET) {
        pmod_reply(&request,6);return;
    }
    if(sample_index_ready && active_catalog==(request.catalog[0]|((uint16_t)request.catalog[1]<<7)) &&
       resource_prepare_is_cached(&loaded_resources,&request.mask)) { pmod_reply(&request,0);return; }
    pmod_reply(&request,1);
    loading_catalog=(uint16_t)(request.catalog[0]|((uint16_t)request.catalog[1]<<7));
    if(load_pcm_plan(&request.mask,0)) pmod_reply(&request,4);
    else pmod_reply(&request,0);
}
#endif
static void discard_rx(void) {
    while(board_serial_getc()!=-1) {}
    while(board_midi_getc()!=-1) {}
    board_pmod_discard();
}
static FRESULT sample_sink(void *context,DWORD sector,UINT count,const BYTE *bytes,UINT size) {
    unsigned i;
    (void)context;
    if(!bytes) return sd_card_read_to_ddr(sector,count) ? FR_DISK_ERR : FR_OK;
    if((size&3) || size>512) return FR_INT_ERR;
    for(i=0;i<size/4;i++) tail_words[i]=(uint32_t)bytes[4*i]|((uint32_t)bytes[4*i+1]<<8)|
        ((uint32_t)bytes[4*i+2]<<16)|((uint32_t)bytes[4*i+3]<<24);
    return ddr_audio_put_frames(tail_words,size/4) ? FR_DISK_ERR : FR_OK;
}
static int open_sample(unsigned index,WavInfo *info) {
    char path[32],opt_path[32];FRESULT result;
#if PLAYER_PERCUSSION
    if(index>=PERCUSSION_FIRST_SAMPLE && index<EXTRA_FIRST_SAMPLE) {
        if(index>=SAMPLE_COUNT) return -1;
        sprintf(path,"0:/DRUM/S%03u.WAV",index-PERCUSSION_FIRST_SAMPLE+1U);
    } else
#endif
#if PLAYER_ORCHESTRA
    if(index>=V4_FIRST_SAMPLE) {
        unsigned root;const ResourceV4Instrument *resource=v4_instrument_for_sample(index,&root);
        const ResourceV4Root *entry;
        if(!resource) return -1;
        { ResourceV4Root generated=resource_v4_root_at(resource,root);entry=&generated;
          if(entry->pedal) sprintf(path,"0:/ORCH/I%02u/%s/N%03u.WAV",resource->id,
                                   entry->pedal==1 ? "PU" : "PD",entry->key);
          else sprintf(path,"0:/ORCH/I%02u/N%03u.WAV",resource->id,entry->key); }
    } else if(index>=V3_FIRST_SAMPLE) {
        unsigned offset=index-V3_FIRST_SAMPLE,inst,local=0,cursor=0;const ResourceV3Instrument *resource=0;
        for(inst=0;inst<107U;inst++) {
            unsigned count=v3_sample_count(inst);
            if(offset>=cursor && offset<cursor+count) {
                resource=&resource_v3_instruments[inst];local=offset-cursor;break;
            }
            cursor+=count;
        }
        if(!resource || offset>=V3_SAMPLE_COUNT) return -1;
        sprintf(path,"0:/ORCH/I%02u/N%03u.WAV",21U+inst,
                (unsigned)(resource->low+local*resource->stride));
    } else if(index>=EXTRA_FIRST_SAMPLE) {
        unsigned entry=index-EXTRA_FIRST_SAMPLE,inst;
        for(inst=0;inst<EXTRA_RESOURCE_COUNT && entry>=extra_sample_instruments[inst].first+
            extra_sample_instruments[inst].count;inst++) {}
        if(inst>=EXTRA_RESOURCE_COUNT) return -1;
        sprintf(path,"0:/ORCH/I%02u/N%03u.WAV",inst+13,
                (unsigned)extra_sample_instruments[inst].low+entry-extra_sample_instruments[inst].first);
    } else if(index>=60) {
        unsigned entry=index-60,inst;
        for(inst=0;inst<12 && entry>=orchestra_instruments[inst].first+orchestra_instruments[inst].count;inst++) {}
        if(inst==12) return -1;
        sprintf(path,"0:/ORCH/I%02u/N%03u.WAV",inst+1,(unsigned)orchestra_roots[entry]);
    } else
#endif
    sprintf(path,"0:/PIANO3/%s/N%03u.WAV",index<30 ? "PU" : "PD",21+3*(index%30));
    if(loading_catalog==4U && index>=60U && !(index>=PERCUSSION_FIRST_SAMPLE && index<EXTRA_FIRST_SAMPLE)) {
        if(index>=V4_FIRST_SAMPLE) {
            unsigned root;const ResourceV4Instrument *r=v4_instrument_for_sample(index,&root);
            if(!r) return -1;
            { ResourceV4Root generated=resource_v4_root_at(r,root);
              if(generated.pedal) sprintf(opt_path,"0:/OPT4/I%02u/%s/N%03u.WAV",r->id,
                                          generated.pedal==1 ? "PU" : "PD",generated.key);
              else sprintf(opt_path,"0:/OPT4/I%02u/N%03u.WAV",r->id,generated.key); }
        } else if(!strncmp(path,"0:/ORCH/",8)) sprintf(opt_path,"0:/OPT4/%s",path+8);
        else opt_path[0]=0;
        result=opt_path[0] ? f_open(&sample_file,opt_path,FA_READ) : FR_NO_FILE;
        if(result!=FR_OK) result=f_open(&sample_file,path,FA_READ);
    } else result=f_open(&sample_file,path,FA_READ);
    if(result!=FR_OK) { printf("SD open %u\r\n",result);return -1; }
    if(wav_read_info(&sample_file,info)!=WAV_OK || info->rate!=44100 ||
       (info->channels!=2 && !(loading_catalog==4U && info->channels==1)) ||
       info->bits!=16 || info->block_align!=info->channels*2U || !info->data_bytes ||
       (info->data_bytes%info->block_align) || (info->channels==2 && (info->data_offset&3))) {
        puts("PCM format.");f_close(&sample_file);return -1;
    }
#if PLAYER_ORCHESTRA
    if(index>=V4_FIRST_SAMPLE) {
        const ResourceV4Instrument *resource=v4_instrument_for_sample(index,0);
        if(!resource || ((info->loop_end!=0)!=(resource->looped!=0))) {
            puts("Loop metadata.");f_close(&sample_file);return -1;
        }
    } else if(index>=V3_FIRST_SAMPLE) {
        unsigned offset=index-V3_FIRST_SAMPLE,inst,cursor=0;const ResourceV3Instrument *resource=0;
        for(inst=0;inst<107U;inst++) {
            unsigned count=v3_sample_count(inst);
            if(offset>=cursor && offset<cursor+count) {
                resource=&resource_v3_instruments[inst];break;
            }
            cursor+=count;
        }
        if(!resource || ((info->loop_end!=0)!=(resource->looped!=0))) {
            puts("Loop metadata.");f_close(&sample_file);return -1;
        }
    } else if(index>=EXTRA_FIRST_SAMPLE) {
        unsigned entry=index-EXTRA_FIRST_SAMPLE,inst;
        for(inst=0;inst<EXTRA_RESOURCE_COUNT && entry>=extra_sample_instruments[inst].first+
            extra_sample_instruments[inst].count;inst++) {}
        if(inst>=EXTRA_RESOURCE_COUNT || ((info->loop_end!=0)!=(extra_sample_instruments[inst].looped!=0))) {
            puts("Loop metadata.");f_close(&sample_file);return -1;
        }
    } else if((index<60 || index>=60U+orchestra_instruments[11].first) ? info->loop_end!=0 : info->loop_end==0) {
        puts("Loop metadata.");f_close(&sample_file);return -1;
    }
#endif
    return 0;
}
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
static int resource_for_index(unsigned index) {
    /* IDs 0..20 retain the existing maps; v3 descriptors append at ID 21. */
    unsigned inst,entry,cursor=0;
    if(index<60) return 0;
    if(index>=V4_FIRST_SAMPLE && index<SAMPLE_COUNT) {
        const ResourceV4Instrument *r=v4_instrument_for_sample(index,0);
        return r ? (int)r->id:-1;
    }
    if(index>=V3_FIRST_SAMPLE && index<SAMPLE_COUNT) {
        entry=index-V3_FIRST_SAMPLE;
        for(inst=0;inst<107U;inst++) {
            unsigned count=v3_sample_count(inst);
            if(entry>=cursor && entry<cursor+count) return (int)inst+21;
            cursor+=count;
        }
        return -1;
    }
    if(index>=EXTRA_FIRST_SAMPLE && index<V3_FIRST_SAMPLE) {
        entry=index-EXTRA_FIRST_SAMPLE;
        for(inst=0;inst<EXTRA_RESOURCE_COUNT;inst++)
            if(entry>=extra_sample_instruments[inst].first &&
               entry<extra_sample_instruments[inst].first+extra_sample_instruments[inst].count)
                return (int)inst+13;
        return -1;
    }
    if(index>=PERCUSSION_FIRST_SAMPLE) return -1;
    entry=index-60;
    for(inst=0;inst<12;inst++)
        if(entry>=orchestra_instruments[inst].first &&
           entry<orchestra_instruments[inst].first+orchestra_instruments[inst].count) return (int)inst+1;
    return -1;
}
static int sample_boot_resident(unsigned index) {
    if(index<60U || index==WOODBLOCK_C4_SAMPLE || index==TAIKO_C4_SAMPLE) return 1;
    if(index>=PERCUSSION_FIRST_SAMPLE && index<EXTRA_FIRST_SAMPLE) return 1;
    if(index>=V4_FIRST_SAMPLE) {
        const ResourceV4Instrument *r=v4_instrument_for_sample(index,0);
        return r && (r->boot_resident || r->id==PIANO_SOFT_RESOURCE);
    }
    return 0;
}
static int plan_has(const ResourceMask128 *mask,unsigned index) {
    int resource;
    if(loading_catalog==4U)
        return index<RP2_ID_COUNT && !!(pmod_v2_stage.bitmap[index>>3]&(1U<<(index&7)));
    resource=resource_for_index(index);
    return resource>=0 && resource<128 && resource_mask128_has(mask,(unsigned)resource);
}
static int index_store(unsigned index,const Sample *sample) {
    uint32_t words[8];
    if(ddr_audio_read_block(sample_index_base+(index/2)*32,words)) return -1;
    memcpy(words+(index%2)*4,sample,sizeof(*sample));
    return ddr_audio_write_block(sample_index_base+(index/2)*32,words);
}
static int index_crc_update(void) {
    uint32_t words[8],crc=0xffffffffUL;unsigned i,j;
    for(i=0;i<(SAMPLE_COUNT+1)/2;i++) {
        if(ddr_audio_read_block(sample_index_base+i*32,words)) return -1;
        for(j=0;j<8;j++) crc=player_crc_word(crc,words[j]);
    }
    sample_index_crc=crc;sample_cache_valid=0;return 0;
}
static int stream_sample(unsigned index,const Sample *sample,uint32_t deadline) {
    WavInfo info;uint32_t remaining,wanted,offset,padding;UINT got;FRESULT result;
    if(open_sample(index,&info)) return -1;
    if(info.data_bytes/info.block_align!=sample->frames || (info.channels==1)!=(sample->base&1U) ||
       info.loop_start!=sample->loop_start ||
       info.loop_end!=sample->loop_end) { f_close(&sample_file);return -1; }
    if(info.channels==1 && !(info.data_offset&3U)) {
        /* Raw little-endian mono PCM16 equals the packed DDR words (s0|s1<<16), so whole
         * words take the SD DMA path. An odd last sample and the 16-frame pad follow. */
        uint32_t words=info.data_bytes/4U,target=((sample->frames+15U)&~15UL)/2U;
        remaining=words*4U;
        while(remaining) {
            wanted=remaining<131072UL ? remaining : 131072UL;
            offset=(info.data_offset+words*4U-remaining)&511;
            if(offset && wanted>512-offset) wanted=512-offset;
            got=0;result=f_read_stream(&sample_file,sample_sink,(UINT)wanted,&got,0);
            if(result!=FR_OK || got!=wanted || (uint32_t)(board_millis()-deadline)>PREPARE_DEADLINE_MS) {
                f_close(&sample_file);return -1;
            }
            remaining-=wanted;discard_rx();
        }
        if(info.data_bytes&2U) {
            uint8_t last[2];
            if(f_read(&sample_file,last,2,&got)!=FR_OK || got!=2) { f_close(&sample_file);return -1; }
            tail_words[0]=(uint32_t)last[0]|((uint32_t)last[1]<<8);
            if(ddr_audio_put_frames(tail_words,1)) { f_close(&sample_file);return -1; }
            ++words;
        }
        if(f_close(&sample_file)!=FR_OK || words>target) return -1;
        memset(tail_words,0,sizeof(tail_words));
        return target>words ? ddr_audio_put_frames(tail_words,target-words) : 0;
    }
    if(info.channels==1) {
        uint8_t mono_bytes[256];MonoPcmPack pack;unsigned words;
        mono_pcm_pack_init(&pack);remaining=info.data_bytes;
        while(remaining) {
            wanted=remaining<sizeof(mono_bytes)?remaining:sizeof(mono_bytes);got=0;
            result=f_read(&sample_file,mono_bytes,(UINT)wanted,&got);
            if(result!=FR_OK||got!=wanted||mono_pcm_pack_bytes(&pack,mono_bytes,got,tail_words,128,&words)||
               (words&&ddr_audio_put_frames(tail_words,words))||
               (uint32_t)(board_millis()-deadline)>PREPARE_DEADLINE_MS) { f_close(&sample_file);return -1; }
            remaining-=wanted;discard_rx();
        }
        if(mono_pcm_pack_finish(&pack,tail_words,128,&words)||
           (words&&ddr_audio_put_frames(tail_words,words))||pack.words!=((sample->frames+15U)&~15UL)/2U) {
            f_close(&sample_file);return -1;
        }
        return f_close(&sample_file)==FR_OK ? 0:-1;
    }
    remaining=info.data_bytes;
    while(remaining) {
        wanted=remaining<131072UL ? remaining : 131072UL;
        offset=(info.data_offset+info.data_bytes-remaining)&511;
        if(offset && wanted>512-offset) wanted=512-offset;
        got=0;result=f_read_stream(&sample_file,sample_sink,(UINT)wanted,&got,0);
        if(result!=FR_OK || got!=wanted || (uint32_t)(board_millis()-deadline)>PREPARE_DEADLINE_MS) {
            f_close(&sample_file);return -1;
        }
        remaining-=wanted;discard_rx();
    }
    if(f_close(&sample_file)!=FR_OK) return -1;
    padding=(8-(sample->frames&7))&7;memset(tail_words,0,sizeof(tail_words));
    return padding ? ddr_audio_put_frames(tail_words,padding) : 0;
}
static int load_pcm_plan(const ResourceMask128 *mask,int boot) {
    WavInfo info;Sample sample,empty;uint32_t frames=0,start,deadline,limit,stamp,sd_start;
    uint32_t pcm_base=boot ? DDR_AUDIO_DATA_OFFSET : percussion_end;
    unsigned i=0,count=0,done=0;const char *stage="index";
    start=board_millis();deadline=start;
    all_off(16,1);
#if PLAYER_FM6
    /* Stop software voice ownership as well as the hardware engines. */
    fm_control_event(0xb0,120,0);fm_control_event(0xb1,120,0);
    fm_control_stop();
#endif
    audio_stop();PIANO_REG_WRITE(4,0);
    if(ddr_audio_stop()) goto failed;
    if(boot) sample_index_ready=sample_cache_valid=0;
    limit=(sample_index_base-pcm_base)/4;
    memset(&empty,0,sizeof(empty));
    if(!boot && loading_catalog==4U) {
        /* Clear all omitted keys so a stale DDR descriptor can never be played. */
        for(i=0;i<SAMPLE_COUNT;i++) {
            int is_boot_drum=sample_boot_resident(i);
            if(!is_boot_drum && !plan_has(mask,i) && index_store(i,&empty)) goto failed;
        }
    }
    for(i=0;i<SAMPLE_COUNT;i++) {
        int wanted=sample_boot_resident(i) ? boot : (!boot && plan_has(mask,i));
        if(!wanted) continue;
        if(open_sample(i,&info)) goto failed;
        sample.frames=info.data_bytes/info.block_align;sample.loop_start=info.loop_start;sample.loop_end=info.loop_end;
        f_close(&sample_file);
        if(!sample.frames) goto failed;
        {
            uint32_t stored_words=info.channels==1 ? ((sample.frames+15U)&~15UL)/2U : ((sample.frames+7U)&~7UL);
            if(stored_words>limit-frames) goto failed;
            sample.base=pcm_base+frames*4U;
            if(info.channels==1) sample.base|=1U;
            frames+=stored_words;
        }
        if(index_store(i,&sample)) goto failed;
        ++count;
    }
    printf("%s: %u samples, %lu KiB\r\n",boot ? "BOOT load" : "PLAN load",count,(unsigned long)(frames>>8));
    if(boot && !frames) goto failed;
    sample_pcm_end=pcm_base+frames*4;
    if(mask) loading_resources=*mask;else loading_resources.word[0]=loading_resources.word[1]=0;
    sample_cache_valid=0;sample_index_ready=1;
    if(index_crc_update()) goto failed;
    if(frames) {
        stage="SD";sd_start=stamp=board_millis();
        if(ddr_audio_load_begin_at(frames,pcm_base)) goto failed;
        for(i=0;i<SAMPLE_COUNT;i++) {
            int wanted=sample_boot_resident(i) ? boot : (!boot && plan_has(mask,i));
            const Sample *stored;
            if(!wanted) continue;
            stored=sample_at(i);if(!stored) goto failed;sample=*stored;
            if(stream_sample(i,&sample,deadline)) goto failed;
            if((uint32_t)(board_millis()-stamp)>=2000U) { stamp=board_millis();printf("  SD %u/%u\r\n",++done,count); }
            else ++done;
        }
        if(ddr_audio_finish_load()) goto failed;
        stage="verify";stamp=board_millis();sd_start=stamp-sd_start;
        printf("  SD done %lu ms; verifying %lu KiB in DDR\r\n",(unsigned long)sd_start,(unsigned long)(frames>>8));
        {   /* The bridge CRC engine re-reads the loaded range from DDR. */
            uint32_t shown=board_millis();int v;
            do {
                v=ddr_audio_verify_step();
                if(!v && (uint32_t)(board_millis()-shown)>=2000U) {
                    shown=board_millis();
                    printf("  verify %lu/%lu KiB\r\n",(unsigned long)(ddr_audio_verified_frames()>>8),(unsigned long)(frames>>8));
                    discard_rx();
                }
            } while(!v);
            if(v<0) goto failed;
        }
        printf("  SD %lu ms, verify %lu ms\r\n",(unsigned long)sd_start,(unsigned long)(board_millis()-stamp));
    }
    sample_pcm_end=pcm_base+frames*4;
    if(boot) percussion_end=sample_pcm_end;
    if(index_verify()) goto failed;
    discard_rx();
    sample_index_ready=1;resource_prepare_commit(&loaded_resources,mask,1);
    loading_resources.word[0]=loading_resources.word[1]=0;
    if(!boot) active_catalog=loading_catalog;
    if(!boot) {
        PIANO_REG_WRITE(4,1);
#if PLAYER_FM6
        fm_control_start();
#endif
        start=board_millis();
        while(audio_level()<4) {
            if((uint32_t)(board_millis()-start)>100) goto failed;
        }
        audio_start();
        audio_underrun_baseline=audio_underruns();
    }
    return 0;
failed:
    printf("%s failed: %s, sample %u, D=%08lx S=%08lx\r\n",boot ? "BOOT load" : "PLAN load",stage,i,
        (unsigned long)ddr_audio_error(),(unsigned long)sd_card_last_error());
    /* A failed SD read can leave a partial packed burst. Drain/abort it before
     * accessing descriptors, otherwise even the resident drum index is blocked. */
    (void)ddr_audio_abort_load();
    resource_prepare_commit(&loaded_resources,mask,0);
    loading_resources.word[0]=loading_resources.word[1]=0;sample_cache_valid=0;
    if(!boot) { active_catalog=RESOURCE_PREPARE_CATALOG_LEGACY;reset_sample_programs(); }
    if(!boot) {
        /* Keep the drum prefix intact; the next request can rebuild the workspace. */
        sample_pcm_end=percussion_end;
        sample_index_ready=(index_crc_update()==0 && index_verify()==0);
        PIANO_REG_WRITE(4,1);
#if PLAYER_FM6
        fm_control_start();
#endif
        audio_start();
        audio_underrun_baseline=audio_underruns();
    }
    return -1;
}
static int load_bank(void) {
    unsigned i;uint32_t zero[8];
    sample_index_ready=sample_cache_valid=0;
    loaded_resources.word[0]=loaded_resources.word[1]=0;
    loading_resources.word[0]=loading_resources.word[1]=0;
    if(ddr_audio_capacity()<SAMPLE_INDEX_RESERVE+4096+32 ||
       ((SAMPLE_COUNT+1U)/2U)*32U>SAMPLE_INDEX_RESERVE) return -1;
    sample_index_base=ddr_audio_capacity()-SAMPLE_INDEX_RESERVE;
    memset(zero,0,sizeof(zero));
    for(i=0;i<(SAMPLE_COUNT+1U)/2U;i++) if(ddr_audio_write_block(sample_index_base+i*32U,zero)) return -1;
    loading_catalog=4U;
    return load_pcm_plan(0,1);
}
#else
static int load_bank(void) { return -1; }
#endif
int piano_run(void) {
    FRESULT result;uint32_t start,boot_start=board_millis();int ch;unsigned source;
    if(audio_init(44100) || (PIANO_REG_READ(0)!=0x4d495836UL || PIANO_REG_READ(80)!=PIANO_VOICES) ||
       PIANO_REG_READ(28)!=0x50594131UL) { puts("Piano FPGA check failed.");return -1; }
    PIANO_REG_WRITE(4,0);
#if PLAYER_ORCHESTRA
    if(PIANO_REG_READ(160)!=0x4c504631UL || PIANO_REG_READ(164)!=2 || PIANO_REG_READ(168)!=44100) {
        puts("Orchestra FPGA check failed.");return -1;
    }
    PIANO_REG_WRITE(140,0xfff);
#endif
#if PLAYER_FM6
    if(fm_control_init()) { puts("FM init failed.");return -1; }
#endif
    result=f_mount(&volume,"0:",1);
    printf("Mount result=%u, SD error=%08lx\r\n",result,(unsigned long)sd_card_last_error());
    if(result!=FR_OK || volume.fs_type!=FS_FAT32) { puts("FAT32 samples required.");return -1; }
    if(ddr_audio_init() || load_bank()) {
        
        printf("Bank failed D=%08lx S=%08lx\r\n",(unsigned long)ddr_audio_error(),(unsigned long)sd_card_last_error());
        (void)ddr_audio_stop();audio_stop();f_mount(0,"0:",0);return -1;
    }
    printf("BOOT ready %lu ms: CH3 piano+soft, CH16 8 pads (42/43 woodblock/taiko), GM kit resident.\r\n",
        (unsigned long)(board_millis()-boot_start));
    memset(voices,0,sizeof(voices));memset(pedal,0,sizeof(pedal));sequence=errors=0;
    reset_volume();midi_inputs_reset(&midi);discard_rx();
    /* Final PCM+FM mix -> DAC has no additional output attenuation.
       MIDI CC7 continues to scale each channel before the shared mixer. */
    audio_set_gain(0);audio_set_dma(1);
    PIANO_REG_WRITE(56,512);PIANO_REG_WRITE(60,3);PIANO_REG_WRITE(64,1024);PIANO_REG_WRITE(76,4);
    /* Avoid blocking UART output before FIFO consumption starts: 512 frames
       provide only 11.6 ms at 44.1 kHz. */
    PIANO_REG_WRITE(4,1);
#if PLAYER_FM6
    fm_control_start();
#endif
    start=board_millis();
    while(audio_level()<4) if((uint32_t)(board_millis()-start)>100) { PIANO_REG_WRITE(4,0);audio_stop();return -1; }
    audio_start();
    audio_underrun_baseline=audio_underruns();
    midi_debug_start(1);
    for(;;) {
        /* One byte per input per iteration: no UART can starve the others. */
        for(source=0;source<MIDI_INPUT_COUNT;source++) {
            ch=source==0 ? board_serial_getc() : source==1 ? board_midi_getc() : board_pmod_getc();
            if(ch>=0)midi_inputs_feed(&midi,source,(uint8_t)ch,board_millis(),source==1 ? din_midi_event : source==2 ? pmod_midi_event : midi_event,0,raw_midi);
            else if(ch==-2) {
                all_off(16,1);network_display_reset();midi_inputs_drop(&midi,source,raw_midi);++errors;
#if PLAYER_FM6
                fm_control_event(0xff,0,0);
#endif
            }
        }
        midi_inputs_poll(&midi,board_millis(),raw_midi);
#if PLAYER_ORCHESTRA && PLAYER_PERCUSSION
        pmod_handle_pending();
#endif
#if PLAYER_FM6
        fm_control_poll();
        if(fm_control_fault()) { puts("FM frame fault; muted.");fm_control_stop();PIANO_REG_WRITE(4,0);audio_stop();return -1; }
#endif
        if(PIANO_REG_READ(52) || !(PIANO_REG_READ(4)&1) || PIANO_REG_READ(40) ||
           audio_underruns()!=audio_underrun_baseline) {
            printf("PLAY E %lu/%lu U%lu R%lu\r\n",
                (unsigned long)PIANO_REG_READ(52),(unsigned long)PIANO_REG_READ(40),
                (unsigned long)audio_underruns(),(unsigned long)errors);
            PIANO_REG_WRITE(4,0);audio_stop();
#if PLAYER_FM6
            fm_control_stop();
#endif
            return -1;
        }
        midi_debug_poll();
        network_display_poll();
    }
}
