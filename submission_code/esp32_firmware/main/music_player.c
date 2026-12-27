#include <stdio.h>
#include <string.h>

#include "esp_heap_caps.h"
#include "esp_crc.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "esp_random.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include "app_config.h"
#include "fpga_uart.h"
#include "music_format.h"
#include "music_player.h"
#include "sample_catalog_v4_generated.h"

static const char *TAG = "MUSIC_PLAYER";
static QueueHandle_t command_queue;
static TaskHandle_t player_task_handle;
static esp_timer_handle_t event_timer;
static portMUX_TYPE status_lock = portMUX_INITIALIZER_UNLOCKED;
static music_player_status_t public_status;
static music_player_audio_ops_t audio_ops;
static void *audio_context;

typedef enum {
    CMD_LOAD,
    CMD_START,
    CMD_PAUSE,
    CMD_RESUME,
    CMD_RESET,
    CMD_SEEK,
    CMD_VOLUME,
    CMD_REVERB,
    CMD_RECORDING,
    CMD_FM_VOICE,
    CMD_PREPARE_RESOURCES,
    CMD_LIVE_CH15,
} command_type_t;

typedef struct {
    command_type_t type;
    SemaphoreHandle_t done;
    volatile unsigned refs;
    volatile int phase; /* 0 queued, 1 running, 2 done, 3 canceled */
    esp_err_t result;
    char music_id[MUSIC_PLAYER_ID_MAX];
    uint8_t *buffer;
    size_t size;
    music_format_view_t view;
    uint64_t target_us;
    uint8_t volume;
    uint8_t reverb;
    uint8_t fm_channel;
    uint8_t fm_bank;
    uint8_t fm_program;
    bool muted;
    bool enabled;
    uint16_t catalog_id;
    uint16_t resource_ids[MUSIC_PLAYER_RESOURCE_IDS_MAX];
    size_t resource_count;
    uint16_t *sample_ids;
    size_t sample_count;
    uint32_t sample_crc32;
    uint8_t plan_flags;
    uint8_t live_bank_msb, live_bank_lsb, live_program;
} player_command_t;

typedef struct {
    uint8_t cc[128];
    bool cc_valid[128];
    bool pedal;
    bool program_valid;
    uint8_t program;
    bool fm_applied_bank_valid;
    uint8_t fm_applied_bank;
    bool pressure_valid;
    uint8_t pressure;
    bool bend_valid;
    uint8_t bend_lsb;
    uint8_t bend_msb;
    uint8_t down[128];
    uint8_t sustained[128];
    uint8_t down_program[128];
    uint8_t sustained_program[128];
    uint8_t poly_pressure[128];
    bool poly_pressure_valid[128];
} channel_state_t;

static uint8_t *song_buffer;
static music_format_view_t song;
static uint32_t event_cursor;
static int64_t playback_base_us;
static uint64_t paused_position_us;
static uint64_t last_dispatched_us;
static uint8_t volume_percent = 100;
/* App reverb percent. 35 is neutral: authored CC91 sends pass unchanged and
 * channels without CC91 get the moderate, audible baseline send 44. */
static uint8_t reverb_percent = 35;
static bool reverb_restore_pending;
static uint8_t gm_reset_match_state;
static bool is_muted;
static bool recording_enabled;
static bool recording_segment_active;
static int64_t audio_status_sampled_at_us;
static bool audio_status_sampled;
static channel_state_t channel_state[16];
/* Live CH15 selection, sent to the 138K once its timbre is in DDR. */
#define LIVE_CH15_MUSIC_ID "live-ch15"
#define LIVE_CH15_CHANNEL 14U
static bool live_ch15_pending;
static uint8_t live_ch15_msb, live_ch15_lsb, live_ch15_program;
static channel_state_t restore_scratch[16];
/* The App-selected voice is the song baseline. Public current values follow
 * successfully transmitted MIDI program/bank changes during playback. */
static uint8_t fm_base_bank[2] = { 0, 0 };
static uint8_t fm_base_program[2] = { 10, 16 };
static uint8_t fm_pending_bank[2] = { 0, 0 };
static uint8_t fm_current_bank[2] = { 0, 0 };
static uint8_t fm_current_program[2] = { 10, 16 };
static bool fm_bank_select_pending[2];
static bool fm_program_change_pending[2];
static bool wire_sysex_open;
static uint8_t midi_running_status;
static uint8_t midi_message_status;
static uint8_t midi_message_needed;
static uint8_t midi_message_count;
static uint8_t midi_message_data[2];
static uint16_t resource_ids_current[MUSIC_PLAYER_RESOURCE_IDS_MAX];
static size_t resource_count_current;
static uint8_t resource_reply[240];
static size_t resource_reply_size;
static uint32_t resource_nonce;
static int64_t resource_deadline_us;
static bool resource_waiting;
static bool resource_query_waiting;
static bool resource_saw_busy;
static int64_t resource_retry_us;
static uint8_t resource_request_frame[240];
static size_t resource_request_frame_size;
static uint32_t last_resource_nonce;
static uint16_t *sample_ids_current;
static size_t sample_count_current;
static uint32_t sample_crc_current;
static uint8_t plan_flags_current;
static size_t resource_chunk_offset;
static uint8_t resource_v2_command;
static uint16_t resource_v2_sequence;
static bool resource_v2_committing;

static bool resource_plan_covers_song(const player_command_t *command)
{
    bool required[MUSIC_PLAYER_RESOURCE_ID_LIMIT]={false};
    uint8_t program[16]={0};
    uint8_t bank_msb[16]={0},bank_lsb[16]={0};
    for(uint8_t ch=2;ch<=14;ch++) program[ch]=(uint8_t)(ch-2U);
    for(uint32_t i=0;i<song.event_count;i++) {
        music_event_t event;
        if(music_format_get_event(&song,i,&event)!=ESP_OK) return false;
        if(event.length==0 || event.message==NULL) continue;
        uint8_t status=event.message[0];
        if(status==0xF7) return false; /* escaped opaque MIDI may contain notes */
        if(status>=0x80U && status<=0xefU) {
            uint8_t channel=status&0x0fU;
            uint8_t kind=status&0xf0U;
            if(event.length>=3 && kind==0xb0U && channel>=2 && channel<=14) {
                if(event.message[1]==0U) bank_msb[channel]=event.message[2];
                else if(event.message[1]==32U) bank_lsb[channel]=event.message[2];
            } else if(event.length==2 && kind==0xc0U) {
                program[channel]=event.message[1];
            } else if((kind==0x90U && event.length>=3 && event.message[2]!=0U) &&
                      channel>=2 && channel<=14) {
                uint8_t id;
                if(command->catalog_id==MUSIC_PLAYER_CATALOG_LEGACY) {
                    /* Catalog 1 keeps the historic destination-channel map. */
                    id=(uint8_t)(channel-2U);
                } else {
                    if((bank_msb[channel]!=0U || bank_lsb[channel]!=0U) &&
                       !(command->catalog_id==MUSIC_PLAYER_CATALOG_SPARSE && bank_msb[channel]==1U && bank_lsb[channel]==0U)) return false;
                    if(command->catalog_id==MUSIC_PLAYER_CATALOG_PCM_EXTENDED) {
                        switch(program[channel]) {
                        case 0: id=0; break; case 40: id=1; break; case 41: id=2; break;
                        case 42: id=3; break; case 43: id=4; break; case 71: id=5; break;
                        case 68: id=6; break; case 56: id=7; break; case 57: id=8; break;
                        case 60: id=9; break; case 58: id=10; break; case 73: id=11; break;
                        case 46: id=12; break; case 72: id=13; break; case 69: id=14; break;
                        case 70: id=15; break; case 9: id=16; break; case 11: id=17; break;
                        case 13: id=18; break; case 14: id=19; break; case 45: id=20; break;
                        default: return false;
                        }
                    } else if(command->catalog_id==MUSIC_PLAYER_CATALOG_FULL_GM || command->catalog_id==MUSIC_PLAYER_CATALOG_SPARSE) {
                        static const uint8_t existing_programs[]={
                            0,40,41,42,43,71,68,56,57,60,58,73,46,72,69,70,9,11,13,14,45
                        };
                        if(program[channel]>127U) return false;
                        id=21U+program[channel];
                        for(size_t k=0;k<sizeof(existing_programs);k++)
                            if(existing_programs[k]<program[channel]) id--;
                        for(size_t k=0;k<sizeof(existing_programs);k++)
                            if(existing_programs[k]==program[channel]) { id=0; break; }
                        if(id>127U) return false;
                        if(command->catalog_id==MUSIC_PLAYER_CATALOG_SPARSE && bank_msb[channel]==1U && bank_lsb[channel]==0U) {
                            if(program[channel]==24U) id=128U;
                            else if(program[channel]==114U) id=129U;
                            else if(program[channel]==108U) id=130U;
                            else return false;
                        }
                    } else return false;
                    /* The physical piano path is specialized; piano GM may use
                     * only CH3 while every other PCM preset uses CH4-CH15. */
                    if((channel==2U && id!=0U) || (channel!=2U && id==0U)) return false;
                }
                required[id]=true;
            }
        }
    }
    for(size_t id=0;id<MUSIC_PLAYER_RESOURCE_ID_LIMIT;id++) if(required[id]) {
        bool found=false;
        for(size_t j=0;j<command->resource_count;j++) if(command->resource_ids[j]==id) found=true;
        if(!found) return false;
    }
    return true;
}

static bool sample_v4_resource_for_patch(uint8_t bank_msb,uint8_t bank_lsb,
                                         uint8_t program,uint8_t *resource_id)
{
    for(size_t i=0;i<SAMPLE_V4_RESOURCE_ROWS;i++) {
        const sample_v4_resource_t *r=&sample_v4_resources[i];
        if(r->kind==0 && r->bank_msb==bank_msb && r->bank_lsb==bank_lsb && r->program==program &&
           !(bank_msb==0U && bank_lsb==0U && r->is_layer_only)) {
            *resource_id=(uint8_t)i; return true;
        }
    }
    return false;
}
static bool sample_v4_layer_for_in(const sample_v4_resource_t *resources,size_t rows,
                                   uint8_t base_id,uint8_t velocity,uint8_t *layer_id)
{
    bool found=false;
    if(base_id>=rows) return false;
    for(size_t i=0;i<rows;i++) {
        const sample_v4_resource_t *r=&resources[i];
        if(r->kind==0 && r->has_layer && r->auto_enabled &&
           r->layer_of==base_id && i!=base_id &&
           velocity>=r->velocity_min && velocity<=r->velocity_max) {
            if(found) return false; /* overlapping auto layers are ambiguous */
            *layer_id=(uint8_t)i; found=true;
        }
    }
    return found;
}
static bool sample_v4_layer_for(uint8_t base_id,uint8_t velocity,uint8_t *layer_id)
{ return sample_v4_layer_for_in(sample_v4_resources,SAMPLE_V4_RESOURCE_ROWS,base_id,velocity,layer_id); }

static bool sample_v4_is_piano(uint8_t resource_id)
{
    const sample_v4_resource_t *r=&sample_v4_resources[resource_id];
    return r->kind==0 && r->bank_msb==0U && r->bank_lsb==0U && r->program==0U &&
           r->low==21U && r->high==108U;
}
/* The 138K M1 also loads these at boot (piano.c sample_boot_resident): CH3
 * piano (resource 0) and its soft layer (137), and the C4 roots of Woodblock
 * (115) and Taiko (116) used by CH16 pads 42/43. They never appear in plans. */
#define SAMPLE_V4_PIANO_SOFT_RESOURCE 137U
#define SAMPLE_V4_WOODBLOCK_C4 6849U
#define SAMPLE_V4_TAIKO_C4 6879U
static bool sample_v4_id_is_fixed(uint16_t id)
{
    const sample_v4_resource_t *piano=&sample_v4_resources[0];
    const sample_v4_resource_t *soft=&sample_v4_resources[SAMPLE_V4_PIANO_SOFT_RESOURCE];
    return (id>=piano->first && id<(uint32_t)piano->first+piano->count) ||
           (id>=soft->first && id<(uint32_t)soft->first+soft->count) ||
           id==SAMPLE_V4_WOODBLOCK_C4 || id==SAMPLE_V4_TAIKO_C4;
}
static bool sample_v4_id_is_resident(uint16_t id)
{
    if(sample_v4_id_is_fixed(id)) return true;
    for(size_t i=0;i<SAMPLE_V4_RESOURCE_ROWS;i++) {
        const sample_v4_resource_t *r=&sample_v4_resources[i];
        if(r->count && id>=r->first && id<(uint32_t)r->first+r->count) return r->boot_resident!=0U;
    }
    return false;
}
static bool sample_v4_id_exists(uint16_t id)
{
    if(sample_v4_id_is_fixed(id)) return false;
    for(size_t i=0;i<SAMPLE_V4_RESOURCE_ROWS;i++) {
        const sample_v4_resource_t *r=&sample_v4_resources[i];
        if(r->count && id>=r->first && id<(uint32_t)r->first+r->count) return r->boot_resident==0U;
    }
    return false;
}
static bool sample_v4_plan_contains(const uint16_t *ids,size_t count,uint16_t target)
{
    size_t lo=0,hi=count;
    while(lo<hi) { size_t mid=lo+(hi-lo)/2U; if(ids[mid]<target) lo=mid+1U; else hi=mid; }
    return lo<count && ids[lo]==target;
}

static bool sample_v4_ids_for_note(uint8_t resource_id,uint8_t note,uint8_t velocity,
                                   uint8_t flags,uint16_t out[2],size_t *out_count)
{
    if(resource_id>=SAMPLE_V4_RESOURCE_ROWS) return false;
    const sample_v4_resource_t *r=&sample_v4_resources[resource_id];
    if(r->kind!=0 || note<r->low || note>r->high || r->count==0) return false;
    if(sample_v4_is_piano(resource_id)) {
        /* Piano has parallel pedal-up/down anchors; require both in every song plan. */
        if(note<21U || note>108U) return false;
        uint16_t anchor=(uint16_t)((note-21U+1U)/3U);
        if(anchor>29U) anchor=29U;
        out[0]=(uint16_t)(r->first+anchor); out[1]=(uint16_t)(r->first+30U+anchor); *out_count=2; return true;
    }
    if(r->nearest_roots) {
        bool found=false; unsigned best_delta=256U; uint8_t best_key=127U; uint16_t best_sample=0;
        bool have_explicit_roots=false;
        for(size_t i=0;i<sizeof(sample_v4_explicit_roots)/sizeof(sample_v4_explicit_roots[0]);i++) {
            const sample_v4_explicit_root_t *root=&sample_v4_explicit_roots[i];
            if(root->resource!=resource_id) continue;
            have_explicit_roots=true;
            unsigned delta=root->key>note?root->key-note:note-root->key;
            if(delta>r->max_pitch_shift) continue;
            if(!found || delta<best_delta || (delta==best_delta && root->key<best_key)) {
                found=true; best_delta=delta; best_key=root->key; best_sample=root->sample_id;
            }
        }
        if(!have_explicit_roots && r->stride!=0U) {
            unsigned lower_offset=(unsigned)(note-r->low)/r->stride;
            unsigned lower_key=(unsigned)r->low+lower_offset*r->stride;
            unsigned chosen_offset=lower_offset,chosen_key=lower_key;
            if(lower_key<note && lower_offset+1U<r->count) {
                unsigned upper_key=lower_key+r->stride;
                /* Strictly smaller distance chooses upper; an exact tie keeps lower. */
                if(upper_key<=r->high && upper_key-note<note-lower_key) {
                    chosen_offset=lower_offset+1U; chosen_key=upper_key;
                }
            }
            unsigned delta=chosen_key>note?chosen_key-note:note-chosen_key;
            if(chosen_offset<r->count && delta<=r->max_pitch_shift) {
                found=true; best_delta=delta; best_key=(uint8_t)chosen_key;
                best_sample=(uint16_t)(r->first+chosen_offset);
            }
        }
        if(!found) return false;
        out[0]=best_sample; *out_count=1; return true;
    }
    if(r->exact_roots) {
        for(size_t i=0;i<sizeof(sample_v4_explicit_roots)/sizeof(sample_v4_explicit_roots[0]);i++)
            if(sample_v4_explicit_roots[i].resource==resource_id &&
               note>=sample_v4_explicit_roots[i].note_low && note<=sample_v4_explicit_roots[i].note_high) {
                out[0]=sample_v4_explicit_roots[i].sample_id; *out_count=1; return true;
            }
        return false;
    }
    if(r->stride==0U) return false;
    size_t offset=((size_t)(note-r->low)+(r->stride/2U))/r->stride;
    if(offset>=r->count) offset=r->count-1U;
    out[0]=(uint16_t)(r->first+offset); *out_count=1;
    (void)velocity; (void)flags;
    return true;
}

static bool sample_v4_plan_covers_song(const player_command_t *command)
{
    if(command->catalog_id!=MUSIC_PLAYER_CATALOG_SPARSE ||
       (command->plan_flags&~3U) || (!command->sample_ids && command->sample_count) || command->sample_count>MUSIC_PLAYER_SAMPLE_COUNT_MAX) return false;
    uint8_t *required=heap_caps_calloc(16384U,1U,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(!required) return false;
    bool required_resources[160]={false}; bool valid=true;
    uint8_t program[16]={0},bank_msb[16]={0},bank_lsb[16]={0};
    for(uint8_t ch=2U;ch<=14U;ch++) program[ch]=(uint8_t)(ch-2U);
    for(uint32_t i=0;i<song.event_count && valid;i++) {
        music_event_t event;
        if(music_format_get_event(&song,i,&event)!=ESP_OK) { valid=false; break; }
        if(!event.length || !event.message) continue;
        uint8_t status=event.message[0]; if(status==0xf7U) { valid=false; break; }
        if(status<0x80U || status>0xefU) continue;
        uint8_t channel=status&15U,kind=status&0xf0U;
        if(event.length>=3U && kind==0xb0U) {
            if(event.message[1]==0U) bank_msb[channel]=event.message[2];
            else if(event.message[1]==32U) bank_lsb[channel]=event.message[2];
            continue;
        }
        if(event.length==2U && kind==0xc0U) { program[channel]=event.message[1]; continue; }
        if(kind!=0x90U || event.length<3U || event.message[2]==0U) continue;
        uint8_t note=event.message[1],velocity=event.message[2];
        if(channel==15U) {
            if(bank_msb[channel]==127U && bank_lsb[channel]==0U) { /* legacy pad bank is boot resident */ }
            else if(bank_msb[channel]==0U && bank_lsb[channel]==0U && (command->plan_flags&1U)) required_resources[131]=true;
            else valid=false;
            continue;
        }
        if(channel<2U || channel>14U) continue;
        uint8_t rid=0;
        if(!sample_v4_resource_for_patch(bank_msb[channel],bank_lsb[channel],program[channel],&rid)) { valid=false; continue; }
        /* Only bank-zero base patches use automatic velocity layers. Explicit
         * bank-one resources (including soft variants) stay explicitly selected. */
        if((command->plan_flags&2U) && bank_msb[channel]==0U && bank_lsb[channel]==0U) {
            uint8_t base_id=rid;
            for(size_t i=0;i<SAMPLE_V4_RESOURCE_ROWS;i++) {
                const sample_v4_resource_t *r=&sample_v4_resources[i];
            if(r->kind==0 && !r->has_layer && r->bank_msb==0U && r->bank_lsb==0U && r->program==program[channel]) { base_id=(uint8_t)i; break; }
            }
            /* Do not use a bank-zero layer row as the base patch. */
            if(!sample_v4_resources[base_id].has_layer && sample_v4_layer_for(base_id,velocity,&rid)) { /* selected */ }
            else rid=base_id;
        }
        if(rid>=SAMPLE_V4_RESOURCE_ROWS) { valid=false; continue; }
        bool piano=sample_v4_is_piano(rid);
        if((channel==2U && !piano) || (channel!=2U && piano)) { valid=false; continue; }
        required_resources[rid]=true;
        uint16_t sample_ids[2]; size_t sample_count=0;
        if(!sample_v4_ids_for_note(rid,note,velocity,command->plan_flags,sample_ids,&sample_count)) { valid=false; continue; }
        for(size_t k=0;k<sample_count;k++) if(!sample_v4_id_is_resident(sample_ids[k])) required[sample_ids[k]]=1U;
    }
    if(valid) {
        for(size_t j=0;j<command->resource_count;j++)
            if(command->resource_ids[j]>=SAMPLE_V4_RESOURCE_ROWS ||
               (command->resource_ids[j]!=131U && sample_v4_resources[command->resource_ids[j]].kind!=0U)) { valid=false; break; }
        if(required_resources[131] && (SAMPLE_V4_RESOURCE_ROWS<=131U || sample_v4_resources[131].kind!=1U || !sample_v4_resources[131].boot_resident)) valid=false;
        for(size_t rid=0;rid<160U;rid++) if(required_resources[rid]) {
            bool found=false; for(size_t j=0;j<command->resource_count;j++) if(command->resource_ids[j]==rid) found=true;
            if(!found) { valid=false; break; }
        }
        uint32_t crc=0; uint8_t le[2];
        for(size_t i=0;i<command->sample_count && valid;i++) {
            uint16_t id=command->sample_ids[i];
            if(id>MUSIC_PLAYER_SAMPLE_ID_MAX || !sample_v4_id_exists(id) || sample_v4_id_is_resident(id) ||
               (i && id<=command->sample_ids[i-1])) { valid=false; break; }
            le[0]=(uint8_t)id; le[1]=(uint8_t)(id>>8); crc=esp_crc32_le(crc,le,2);
        }
        if(crc!=command->sample_crc32) valid=false;
        for(size_t i=0;i<16384U && valid;i++) if(required[i]) {
            if(!sample_v4_plan_contains(command->sample_ids,command->sample_count,(uint16_t)i)) valid=false;
        }
    }
    heap_caps_free(required);
    return valid;
}

static uint32_t new_resource_nonce(void)
{
    uint32_t nonce=esp_random()&0x0fffffffU;
    if(nonce==last_resource_nonce) nonce=(nonce+1U)&0x0fffffffU;
    last_resource_nonce=nonce;
    return nonce;
}

static void resource_encode_u14(uint8_t *out, uint16_t value)
{ out[0]=(uint8_t)(value&0x7fU); out[1]=(uint8_t)((value>>7)&0x7fU); }

static size_t resource_v2_frame(uint8_t command,uint16_t sequence,
                                const uint16_t *ids,size_t count,uint8_t *out)
{
    size_t n=0; unsigned sum=0;
    out[n++]=0xf0; out[n++]=0x7d; out[n++]=0x46; out[n++]=0x50; out[n++]=2;
    out[n++]=command;
    for(unsigned i=0;i<4;i++) out[n++]=(uint8_t)((resource_nonce>>(7U*i))&0x7fU);
    resource_encode_u14(out+n,MUSIC_PLAYER_CATALOG_SPARSE); n+=2;
    resource_encode_u14(out+n,sequence); n+=2;
    out[n++]=plan_flags_current;
    resource_encode_u14(out+n,(uint16_t)sample_count_current); n+=2;
    for(unsigned i=0;i<5;i++) out[n++]=(uint8_t)((sample_crc_current>>(7U*i))&0x7fU);
    out[n++]=(uint8_t)count;
    for(size_t i=0;i<count;i++) { resource_encode_u14(out+n,ids[i]); n+=2; }
    for(size_t i=1;i<n;i++) sum+=out[i];
    out[n++]=(uint8_t)((128U-(sum&0x7fU))&0x7fU); out[n++]=0xf7;
    return n;
}

static esp_err_t resource_v2_send(uint8_t command,uint16_t sequence,
                                  const uint16_t *ids,size_t count)
{
    if(count>96U || 25U+2U*count>sizeof(resource_request_frame)) return ESP_ERR_INVALID_SIZE;
    resource_request_frame_size=resource_v2_frame(command,sequence,ids,count,resource_request_frame);
    resource_v2_command=command;
    resource_v2_sequence=sequence;
    resource_reply_size=0; resource_saw_busy=false;
    esp_err_t err=fpga_uart_send_sysex(resource_request_frame,resource_request_frame_size);
    if(err==ESP_OK) resource_retry_us=esp_timer_get_time()+1000000LL;
    return err;
}

static bool resource_v2_reply_matches(const uint8_t *f,size_t n,uint8_t state)
{
    if(n<26U || f[0]!=0xf0 || f[1]!=0x7d || f[2]!=0x46 || f[3]!=0x50 ||
       f[4]!=2 || f[5]!=(uint8_t)(resource_v2_command|0x40U) || f[n-1]!=0xf7) return false;
    size_t count=f[22];
    if(count>96U || n!=26U+2U*count || f[23U+2U*count]!=state) return false;
    unsigned sum=0;
    for(size_t i=1;i<n-2;i++) { if(f[i]&0x80U) return false; sum+=f[i]; }
    if((f[n-2]&0x80U) || ((sum+f[n-2])%128U)) return false;
    uint16_t *ids=NULL; size_t expected_count=0;
    if(resource_v2_command==1U || resource_v2_command==3U || resource_v2_command==4U) {
        ids=resource_ids_current; expected_count=resource_count_current;
    } else if(resource_v2_command==2U) {
        expected_count=(sample_count_current-resource_chunk_offset)>96U?96U:(sample_count_current-resource_chunk_offset);
        ids=sample_ids_current+resource_chunk_offset;
    }
    if(expected_count!=count) return false;
    uint8_t expected[240];
    size_t en=resource_v2_frame(resource_v2_command,resource_v2_sequence,ids,count,expected);
    if(en+1U!=n) return false;
    expected[5]=(uint8_t)(resource_v2_command|0x40U);
    expected[en-2U]=state;
    unsigned esum=0; for(size_t i=1;i<en-1U;i++) esum+=expected[i];
    expected[en-1U]=(uint8_t)((128U-(esum&0x7fU))&0x7fU);
    expected[en]=0xf7;
    return memcmp(expected,f,n)==0;
}

static size_t resource_frame(uint8_t command, uint32_t nonce, uint16_t catalog,
                             const uint16_t *ids, size_t count, uint8_t *out)
{
    size_t n = 0; unsigned sum = 0;
    out[n++] = 0xF0; out[n++] = 0x7D; out[n++] = 0x46; out[n++] = 0x50;
    out[n++] = 1; out[n++] = command;
    for (unsigned i=0;i<4;i++) out[n++] = (uint8_t)((nonce >> (7*i)) & 0x7f);
    out[n++] = (uint8_t)(catalog & 0x7f); out[n++] = (uint8_t)((catalog >> 7) & 0x7f);
    out[n++] = (uint8_t)count;
    for (size_t i=0;i<count;i++) { out[n++] = ids[i] & 0x7f; out[n++] = (ids[i] >> 7) & 0x7f; }
    for (size_t i=1;i<n;i++) sum += out[i];
    out[n++] = (uint8_t)((128U - (sum & 0x7fU)) & 0x7fU); out[n++] = 0xF7;
    return n;
}

static bool resource_reply_matches(const uint8_t *f, size_t n, uint8_t state)
{
    if (n < 16 || f[0]!=0xf0 || f[1]!=0x7d || f[2]!=0x46 || f[3]!=0x50 ||
        f[4]!=1 || f[5]!=0x41 || f[n-1]!=0xf7) return false;
    size_t count=f[13]; if (n != 16+2*count || count > MUSIC_PLAYER_RESOURCE_IDS_MAX) return false;
    unsigned sum=0; for(size_t i=1;i<n-2;i++) { if(f[i]&0x80U) return false; sum+=f[i]; }
    if ((f[n-2]&0x80U) || ((sum+f[n-2])%128U)) return false;
    uint32_t nonce=0; for(unsigned i=0;i<4;i++) nonce |= (uint32_t)f[6+i] << (7*i);
    uint16_t catalog=(uint16_t)(f[10] | ((uint16_t)f[11]<<7));
    if(nonce!=resource_nonce || catalog!=public_status.resources_catalog_id || f[12]!=state || count!=resource_count_current) return false;
    for(size_t i=0;i<count;i++) {
        uint16_t id=(uint16_t)(f[14+2*i] | ((uint16_t)f[15+2*i]<<7));
        if(id != resource_ids_current[i]) return false;
    }
    return true;
}

static esp_err_t uart_message(uint8_t status, uint8_t data1, uint8_t data2, uint8_t length);
static esp_err_t send_cc(uint8_t channel, uint8_t controller, uint8_t value);

static void finish_resource_state(const char *state, const char *error)
{
    resource_waiting=false; resource_query_waiting=false;
    if(strcmp(state,"ready")) live_ch15_pending=false;
    if(strcmp(state,"ready")!=0 && sample_ids_current!=NULL) {
        heap_caps_free(sample_ids_current); sample_ids_current=NULL; sample_count_current=0; resource_v2_command=0;
    }
    portENTER_CRITICAL(&status_lock);
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"%s",state);
    snprintf(public_status.resources_error,sizeof(public_status.resources_error),"%s",error?error:"");
    portEXIT_CRITICAL(&status_lock);
}

static void poll_resource_uart(void)
{
    uint8_t bytes[96]; size_t got=0;
    (void)fpga_uart_receive(bytes,sizeof(bytes),&got,0);
    for(size_t i=0;i<got;i++) {
        uint8_t b=bytes[i];
        if(b==0xf0) { resource_reply_size=1; resource_reply[0]=b; continue; }
        if(resource_reply_size==0) continue;
        if(resource_reply_size<sizeof(resource_reply)) resource_reply[resource_reply_size++]=b;
        else { resource_reply_size=0; continue; }
        if(b==0xf7) {
            if(resource_waiting && resource_v2_command && resource_v2_reply_matches(resource_reply,resource_reply_size,0)) {
                if(resource_v2_command==1U) {
                    resource_chunk_offset=0;
                    if(sample_count_current) {
                        size_t n=sample_count_current>96U?96U:sample_count_current;
                        if(resource_v2_send(2U,1U,sample_ids_current,n)!=ESP_OK) finish_resource_state("error","UART_PLAN_CHUNK_FAILED");
                    } else {
                        resource_v2_committing=true;
                        if(resource_v2_send(3U,1U,resource_ids_current,resource_count_current)!=ESP_OK) finish_resource_state("error","UART_PLAN_COMMIT_FAILED");
                    }
                } else if(resource_v2_command==2U) {
                    resource_chunk_offset+=((sample_count_current-resource_chunk_offset)>96U?96U:(sample_count_current-resource_chunk_offset));
                    if(resource_chunk_offset<sample_count_current) {
                        size_t n=sample_count_current-resource_chunk_offset>96U?96U:sample_count_current-resource_chunk_offset;
                        uint16_t seq=(uint16_t)(1U+(resource_chunk_offset/96U));
                        if(resource_v2_send(2U,seq,sample_ids_current+resource_chunk_offset,n)!=ESP_OK) finish_resource_state("error","UART_PLAN_CHUNK_FAILED");
                    } else {
                        resource_v2_committing=true;
                        uint16_t seq=(uint16_t)(1U+(sample_count_current+95U)/96U);
                        if(resource_v2_send(3U,seq,resource_ids_current,resource_count_current)!=ESP_OK) finish_resource_state("error","UART_PLAN_COMMIT_FAILED");
                    }
                } else if(resource_v2_command==3U || resource_v2_command==4U) {
                    if(live_ch15_pending) {
                        /* CH15 now plays the live timbre for any MIDI input. */
                        live_ch15_pending=false;
                        (void)send_cc(LIVE_CH15_CHANNEL,0,live_ch15_msb);
                        (void)send_cc(LIVE_CH15_CHANNEL,32,live_ch15_lsb);
                        (void)uart_message((uint8_t)(0xC0U|LIVE_CH15_CHANNEL),live_ch15_program,0,2);
                    }
                    finish_resource_state("ready","");
                    heap_caps_free(sample_ids_current); sample_ids_current=NULL;
                    resource_v2_command=0; resource_v2_committing=false;
                }
            } else if(resource_waiting && resource_v2_command && resource_v2_reply_matches(resource_reply,resource_reply_size,1)) {
                resource_saw_busy=true;
            } else if(resource_waiting && resource_v2_command &&
                      (resource_v2_reply_matches(resource_reply,resource_reply_size,2) || resource_v2_reply_matches(resource_reply,resource_reply_size,3) ||
                       resource_v2_reply_matches(resource_reply,resource_reply_size,4) || resource_v2_reply_matches(resource_reply,resource_reply_size,5) ||
                       resource_v2_reply_matches(resource_reply,resource_reply_size,6) || resource_v2_reply_matches(resource_reply,resource_reply_size,7))) {
                finish_resource_state("error","RESOURCE_PLAN_REJECTED");
                heap_caps_free(sample_ids_current); sample_ids_current=NULL; sample_count_current=0; resource_v2_command=0;
            } else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,0)) {
                finish_resource_state("ready","");
            } else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,1)) {
                /* BUSY is informational and never extends the fixed deadline. */
                resource_saw_busy=true;
            } else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,2)) finish_resource_state("error","BAD_CATALOG");
            else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,3)) finish_resource_state("error","BAD_RESOURCE");
            else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,4)) finish_resource_state("error","LOAD_FAILED");
            else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,5)) finish_resource_state("error","BAD_FRAME");
            else if(resource_waiting && resource_reply_matches(resource_reply,resource_reply_size,6)) finish_resource_state("error","NOT_PREPARED");
            resource_reply_size=0;
        }
    }
    if(resource_waiting && esp_timer_get_time()>resource_deadline_us) finish_resource_state("error","RESOURCE_TIMEOUT");
    else if(resource_waiting && (!resource_query_waiting || resource_v2_command==4U) && esp_timer_get_time()>=resource_retry_us) {
        if(resource_v2_command==4U && resource_saw_busy) {
            if(resource_v2_send(4U,0U,resource_ids_current,resource_count_current)!=ESP_OK) finish_resource_state("error","UART_QUERY_FAILED");
        } else if(resource_v2_command && resource_v2_committing && resource_saw_busy) {
            if(resource_v2_send(4U,0U,resource_ids_current,resource_count_current)!=ESP_OK) finish_resource_state("error","UART_QUERY_FAILED");
        } else if(resource_v2_command && resource_saw_busy) {
            if(fpga_uart_send_sysex(resource_request_frame,resource_request_frame_size)!=ESP_OK) finish_resource_state("error","UART_PLAN_RETRY_FAILED");
        } else if(resource_saw_busy) {
            size_t qn=resource_frame(2,resource_nonce,public_status.resources_catalog_id,
                                     resource_ids_current,resource_count_current,resource_request_frame);
            if(fpga_uart_send_sysex(resource_request_frame,qn)!=ESP_OK) finish_resource_state("error","UART_QUERY_FAILED");
        } else if(fpga_uart_send_sysex(resource_request_frame,resource_request_frame_size)!=ESP_OK) {
            finish_resource_state("error","UART_PREPARE_FAILED");
        }
        resource_retry_us=esp_timer_get_time()+1000000LL;
    }
}

static esp_err_t query_active_resource_identity(void)
{
    if(strcmp(public_status.resources_state,"ready") || !public_status.resources_catalog_id) return ESP_ERR_INVALID_STATE;
    resource_nonce=new_resource_nonce(); resource_reply_size=0;
    if(public_status.resources_catalog_id==MUSIC_PLAYER_CATALOG_SPARSE) {
        resource_v2_committing=false;
        if(resource_v2_send(4U,0U,resource_ids_current,resource_count_current)!=ESP_OK) return ESP_FAIL;
    } else {
        size_t n=resource_frame(2U,resource_nonce,public_status.resources_catalog_id,
                                resource_ids_current,resource_count_current,resource_request_frame);
        resource_request_frame_size=n; resource_v2_command=0;
        if(fpga_uart_send_sysex(resource_request_frame,n)!=ESP_OK) return ESP_FAIL;
    }
    resource_waiting=true; resource_query_waiting=true; resource_deadline_us=esp_timer_get_time()+2000000LL;
    int64_t end=resource_deadline_us;
    while(resource_waiting && esp_timer_get_time()<end) { poll_resource_uart(); vTaskDelay(pdMS_TO_TICKS(20)); }
    if(resource_waiting || strcmp(public_status.resources_state,"ready")) {
        resource_waiting=false; resource_query_waiting=false; finish_resource_state("error","QUERY_FAILED"); return ESP_ERR_INVALID_STATE;
    }
    return ESP_OK;
}

static void command_release(player_command_t *command)
{
    if (__atomic_sub_fetch(&command->refs, 1U, __ATOMIC_ACQ_REL) == 0U) {
        heap_caps_free(command->buffer);
        heap_caps_free(command->sample_ids);
        if (command->done != NULL) vSemaphoreDelete(command->done);
        heap_caps_free(command);
    }
}

static void event_timer_callback(void *arg)
{
    (void)arg;
    if (command_queue != NULL) {
        player_command_t *wake = NULL;
        (void)xQueueSend(command_queue, &wake, 0);
    }
}

static esp_err_t send_command(player_command_t *command)
{
    command->done = xSemaphoreCreateBinary();
    if (command->done == NULL) {
        heap_caps_free(command->buffer);
        heap_caps_free(command);
        return ESP_ERR_NO_MEM;
    }
    command->refs = 1;
    __atomic_add_fetch(&command->refs, 1U, __ATOMIC_RELAXED);
    if (xQueueSend(command_queue, &command,
                   pdMS_TO_TICKS(APP_PLAYER_COMMAND_TIMEOUT_MS)) != pdPASS) {
        command_release(command); /* queued-task reference */
        command_release(command); /* caller reference */
        return ESP_ERR_TIMEOUT;
    }
    BaseType_t received = xSemaphoreTake(
        command->done, pdMS_TO_TICKS(APP_PLAYER_COMMAND_TIMEOUT_MS));
    if (received != pdTRUE) {
        int expected = 0;
        if (__atomic_compare_exchange_n(&command->phase, &expected, 3, false,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            command_release(command);
            return ESP_ERR_TIMEOUT;
        }
        /* If the owner has started, wait one more finite interval for its
         * bounded UART/controller or audio-lock operation to finish. */
        received = xSemaphoreTake(command->done,
                                  pdMS_TO_TICKS(APP_PLAYER_COMMAND_TIMEOUT_MS));
    }
    esp_err_t result = received == pdTRUE ? command->result : ESP_ERR_TIMEOUT;
    command_release(command);
    return result;
}

static player_command_t *new_command(command_type_t type, const char *music_id)
{
    player_command_t *command = heap_caps_calloc(
        1, sizeof(*command), MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    if (command == NULL) return NULL;
    command->type = type;
    if (music_id != NULL) {
        size_t length = strnlen(music_id, MUSIC_PLAYER_ID_MAX);
        if (length >= MUSIC_PLAYER_ID_MAX) {
            heap_caps_free(command);
            return NULL;
        }
        if (length != 0) memcpy(command->music_id, music_id, length + 1);
    }
    return command;
}

static void set_error(const char *message)
{
    portENTER_CRITICAL(&status_lock);
    public_status.state = MUSIC_PLAYER_ERROR;
    snprintf(public_status.error, sizeof(public_status.error), "%s", message);
    portEXIT_CRITICAL(&status_lock);
    ESP_LOGE(TAG, "%s", message);
}

static music_player_state_t get_state(void)
{
    portENTER_CRITICAL(&status_lock);
    music_player_state_t state = public_status.state;
    portEXIT_CRITICAL(&status_lock);
    return state;
}

static uint64_t current_position(void)
{
    music_player_state_t state = get_state();
    if (state != MUSIC_PLAYER_PLAYING) {
        portENTER_CRITICAL(&status_lock);
        uint64_t position = paused_position_us;
        portEXIT_CRITICAL(&status_lock);
        return position;
    }
    int64_t now = esp_timer_get_time();
    portENTER_CRITICAL(&status_lock);
    int64_t base = playback_base_us;
    uint64_t duration = public_status.duration_us;
    portEXIT_CRITICAL(&status_lock);
    int64_t elapsed = now - base;
    if (elapsed < 0) return 0;
    return (uint64_t)elapsed > duration ? duration : (uint64_t)elapsed;
}

static esp_err_t uart_message(uint8_t status, uint8_t data1, uint8_t data2,
                              uint8_t length)
{
    uint8_t bytes[3] = { status, data1, data2 };
    return fpga_uart_send_message(bytes, length);
}

static esp_err_t send_cc(uint8_t channel, uint8_t controller, uint8_t value)
{
    return uart_message((uint8_t)(0xB0U | channel), controller, value, 3);
}

static esp_err_t silence_all_channels(void)
{
    for (uint8_t ch = 0; ch < 16; ++ch) {
        esp_err_t err = send_cc(ch, 120, 0);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

static esp_err_t reset_controllers(void)
{
    for (uint8_t ch = 0; ch < 16; ++ch) {
        esp_err_t err = send_cc(ch, 121, 0);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

static uint16_t source_volume(const channel_state_t *ch)
{
    uint8_t msb = ch->cc_valid[7] ? ch->cc[7] : 127;
    uint8_t lsb = ch->cc_valid[39] ? ch->cc[39] : 0;
    return (uint16_t)(((uint16_t)msb << 7) | lsb);
}

/* App master volume taper in Q15 (32768 = unity), indexed by percent 0..100:
 *   G(0) = 0 (mute),  G(p) = 10^(-40*((100-p)/100)^1.5 / 20)  for p = 1..100.
 * 0 dB @100, -6.6 dB @70 (App default), -14.1 dB @50, -23.4 dB @30,
 * -34.2 dB @10, -39.4 dB @1. A plain dB-linear 0..-48 dB taper would put the
 * default 70 at -14 dB (today's linear 0.7 is -3 dB); the 1.5 exponent keeps
 * it near -6 dB while still spreading low settings evenly. Generated offline
 * with round(32768*G); the MIDI path uses integers only. */
static const uint16_t volume_gain_q15[101] = {
    0, 351, 376, 403, 431, 461, 493, 527, 563, 602,
    642, 686, 732, 781, 833, 887, 946, 1007, 1072, 1141,
    1214, 1292, 1373, 1459, 1550, 1646, 1747, 1854, 1966, 2084,
    2209, 2340, 2477, 2622, 2774, 2933, 3101, 3276, 3460, 3653,
    3854, 4065, 4286, 4516, 4757, 5008, 5270, 5543, 5828, 6124,
    6432, 6752, 7085, 7431, 7789, 8160, 8545, 8944, 9356, 9781,
    10221, 10674, 11142, 11623, 12119, 12628, 13151, 13687, 14237, 14800,
    15375, 15963, 16562, 17173, 17795, 18427, 19068, 19717, 20374, 21037,
    21705, 22378, 23052, 23728, 24403, 25076, 25744, 26406, 27059, 27700,
    28327, 28937, 29525, 30089, 30624, 31124, 31583, 31993, 32344, 32617,
    32768,
};

/* Multiply a 14-bit source CC7/39 by the master gain, rounding half up. The
 * synth only applies CC7, so a source with CC7 >= 1 never drops below CC7 1
 * unless muted; quiet parts then cannot vanish before louder ones. */
static uint16_t master_scaled_volume(uint16_t source)
{
    uint32_t gain = is_muted ? 0U : volume_gain_q15[volume_percent > 100U ? 100U : volume_percent];
    uint32_t scaled = ((uint32_t)source * gain + 16384U) >> 15;
    if (gain != 0U && (source >> 7) != 0U && scaled < 128U) scaled = 128U;
    return (uint16_t)scaled;
}

static esp_err_t emit_scaled_volume(uint8_t channel)
{
    uint16_t scaled = master_scaled_volume(source_volume(&channel_state[channel]));
    esp_err_t err = send_cc(channel, 7, (uint8_t)(scaled >> 7));
    if (err != ESP_OK) return err;
    return send_cc(channel, 39, (uint8_t)(scaled & 0x7FU));
}

static esp_err_t emit_default_master_volume(void)
{
    uint16_t scaled = master_scaled_volume(127U << 7);
    for (uint8_t ch = 0; ch < 16; ++ch) {
        esp_err_t err = send_cc(ch, 7, (uint8_t)(scaled >> 7));
        if (err != ESP_OK) return err;
        err = send_cc(ch, 39, (uint8_t)(scaled & 0x7FU));
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

static esp_err_t emit_global_volume(void)
{
    for (uint8_t ch = 0; ch < 16; ++ch) {
        esp_err_t err = emit_scaled_volume(ch);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

#define REVERB_BASELINE_SEND 44U   /* effective send of a channel without CC91 */
#define REVERB_NEUTRAL_PERCENT 35U /* App percent that leaves the profile as authored */

/* Proportional global reverb. Each channel's effective source send (latest
 * source CC91, explicit 0 kept; baseline 44 if none; states == NULL means all
 * baseline) is scaled so the profile maximum base = max(44, max(effective))
 * maps to target_max: round(base*p/35) up to 35 %, then
 * round(base + (127-base)*(p-35)/65). Per channel round(src*target_max/base),
 * half-up integers. Always derived from source state, so never compounds. */
static void reverb_profile(const channel_state_t *states, uint8_t percent, uint8_t sends[16])
{
    uint32_t base = REVERB_BASELINE_SEND, target;
    for (uint8_t ch = 0; ch < 16; ++ch) {
        sends[ch] = states != NULL && states[ch].cc_valid[91] ? states[ch].cc[91] : REVERB_BASELINE_SEND;
        if (sends[ch] > base) base = sends[ch];
    }
    if (percent <= REVERB_NEUTRAL_PERCENT)
        target = (2U * base * percent + REVERB_NEUTRAL_PERCENT) / (2U * REVERB_NEUTRAL_PERCENT);
    else
        target = base + (2U * (127U - base) * (percent - REVERB_NEUTRAL_PERCENT) +
                         (100U - REVERB_NEUTRAL_PERCENT)) / (2U * (100U - REVERB_NEUTRAL_PERCENT));
    for (uint8_t ch = 0; ch < 16; ++ch) {
        uint32_t send = (2U * sends[ch] * target + base) / (2U * base);
        sends[ch] = (uint8_t)(send > 127U ? 127U : send);
    }
}

static esp_err_t emit_reverb_profile(const channel_state_t *states, uint8_t percent)
{
    uint8_t sends[16];
    reverb_profile(states, percent, sends);
    for (uint8_t ch = 0; ch < 16; ++ch) {
        esp_err_t err = send_cc(ch, 91, sends[ch]);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

static esp_err_t emit_global_reverb(void)
{
    return emit_reverb_profile(channel_state, reverb_percent);
}

/* After a source CC91 moved the profile base, re-send the other channels. */
static esp_err_t emit_reverb_changes(const uint8_t before[16], const uint8_t after[16], uint8_t skip)
{
    for (uint8_t ch = 0; ch < 16; ++ch) {
        if (ch == skip || before[ch] == after[ch]) continue;
        esp_err_t err = send_cc(ch, 91, after[ch]);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

static uint32_t lower_bound_event(uint64_t target_us)
{
    uint32_t lo = 0, hi = song.event_count;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        music_event_t event;
        (void)music_format_get_event(&song, mid, &event);
        if (event.time_us < target_us) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

static bool dynamic_pcm_program_catalog(void)
{
    return public_status.resources_catalog_id == MUSIC_PLAYER_CATALOG_PCM_EXTENDED ||
           public_status.resources_catalog_id == MUSIC_PLAYER_CATALOG_FULL_GM;
}

static uint8_t default_pcm_program(uint8_t channel)
{
    static const uint8_t programs[13]={0,40,41,42,43,71,68,56,57,60,58,73,46};
    return channel>=2U && channel<=14U ? programs[channel-2U] : 0U;
}

static esp_err_t restore_pcm_note_program(uint8_t channel,uint8_t program)
{
    if(dynamic_pcm_program_catalog() && channel>=2U && channel<=14U)
        return uart_message((uint8_t)(0xc0U|channel),program,0,2);
    return ESP_OK;
}

static esp_err_t restore_current_pcm_program(uint8_t channel,const channel_state_t *state)
{
    if(dynamic_pcm_program_catalog() && channel>=2U && channel<=14U)
        return uart_message((uint8_t)(0xc0U|channel),
                            state->program_valid ? state->program : default_pcm_program(channel),0,2);
    return ESP_OK;
}

static void track_note_off(channel_state_t *ch, uint8_t note)
{
    uint8_t velocity = ch->down[note];
    if (velocity == 0) return;
    ch->down[note] = 0;
    if (ch->pedal) {
        ch->sustained[note] = velocity;
        ch->sustained_program[note] = ch->down_program[note];
    }
    ch->down_program[note] = 0;
}

static bool is_channel_message(const music_event_t *event)
{
    if (event->length == 0 || event->message == NULL) return false;
    uint8_t status = event->message[0];
    if (status < 0x80U || status >= 0xF0U) return false;
    uint32_t expected = (status >= 0xC0U && status <= 0xDFU) ? 2U : 3U;
    if (event->length != expected) return false;
    for (uint32_t i = 1; i < event->length; ++i) {
        if (event->message[i] >= 0x80U) return false;
    }
    return true;
}

static void track_event(channel_state_t states[16], const music_event_t *event)
{
    if (!is_channel_message(event)) return;
    uint8_t status = event->message[0];
    uint8_t kind = status & 0xF0U;
    uint8_t chn = status & 0x0FU;
    uint8_t d1 = event->message[1];
    uint8_t d2 = event->length >= 3U ? event->message[2] : 0;
    channel_state_t *ch = &states[chn];
    if (kind == 0x90U && d2 != 0) {
        ch->down[d1] = d2;
        ch->down_program[d1] = ch->program_valid ? ch->program : 0U;
    } else if (kind == 0x80U || (kind == 0x90U && d2 == 0)) {
        track_note_off(ch, d1);
    } else if (kind == 0xB0U) {
        if (!(chn < 2 && d1 == 0 && d2 > 3)) {
            ch->cc[d1] = d2;
            ch->cc_valid[d1] = true;
            if (chn < 2 && d1 == 0 && states == channel_state)
                fm_bank_select_pending[chn] = true;
        }
        if (d1 == 64) {
            bool pedal = d2 >= 64;
            if (ch->pedal && !pedal) {
                memset(ch->sustained, 0, sizeof(ch->sustained));
                memset(ch->sustained_program, 0, sizeof(ch->sustained_program));
            }
            ch->pedal = pedal;
        } else if (d1 == 120) {
            memset(ch->down, 0, sizeof(ch->down));
            memset(ch->sustained, 0, sizeof(ch->sustained));
            memset(ch->down_program, 0, sizeof(ch->down_program));
            memset(ch->sustained_program, 0, sizeof(ch->sustained_program));
        } else if (d1 == 123) {
            for (uint16_t note = 0; note < 128; ++note) track_note_off(ch, (uint8_t)note);
        } else if (d1 == 121) {
            bool pending_bank_valid = ch->cc_valid[0];
            uint8_t pending_bank = ch->cc_valid[0] ? ch->cc[0] : 0;
            bool program_valid = ch->program_valid;
            uint8_t program = ch->program;
            bool applied_bank_valid = ch->fm_applied_bank_valid;
            uint8_t applied_bank = ch->fm_applied_bank;
            memset(ch->cc_valid, 0, sizeof(ch->cc_valid));
            ch->pedal = false;
            memset(ch->sustained, 0, sizeof(ch->sustained));
            memset(ch->sustained_program, 0, sizeof(ch->sustained_program));
            if (chn < 2) {
                ch->cc[0] = pending_bank_valid ? pending_bank : fm_pending_bank[chn];
                ch->cc_valid[0] = true;
                ch->fm_applied_bank = applied_bank_valid ? applied_bank : fm_current_bank[chn];
                ch->fm_applied_bank_valid = true;
                ch->program = program_valid ? program : fm_current_program[chn];
                ch->program_valid = true;
            }
        }
    } else if (kind == 0xC0U) {
        ch->program = chn < 2 ? (uint8_t)(d1 & 31U) : d1;
        ch->program_valid = true;
        if (chn < 2) {
            ch->fm_applied_bank = ch->cc_valid[0] ? ch->cc[0] : fm_base_bank[chn];
            ch->fm_applied_bank_valid = true;
            if (states == channel_state) fm_program_change_pending[chn] = true;
        }
    } else if (kind == 0xA0U) {
        ch->poly_pressure[d1] = d2;
        ch->poly_pressure_valid[d1] = true;
    } else if (kind == 0xD0U) {
        ch->pressure = d1;
        ch->pressure_valid = true;
    } else if (kind == 0xE0U) {
        ch->bend_lsb = d1;
        ch->bend_msb = d2;
        ch->bend_valid = true;
    }
}

static void apply_fm_voice_state(channel_state_t states[16], bool current)
{
    for (uint8_t ch = 0; ch < 2; ++ch) {
        uint8_t bank = current ? fm_pending_bank[ch] : fm_base_bank[ch];
        uint8_t applied_bank = current ? fm_current_bank[ch] : fm_base_bank[ch];
        states[ch].cc[0] = bank;
        states[ch].cc_valid[0] = true;
        states[ch].fm_applied_bank = applied_bank;
        states[ch].fm_applied_bank_valid = true;
        states[ch].program = current ? fm_current_program[ch] : fm_base_program[ch];
        states[ch].program_valid = true;
    }
}

static void clear_midi_message(bool clear_running_status)
{
    midi_message_status = 0;
    midi_message_needed = 0;
    midi_message_count = 0;
    if (clear_running_status) midi_running_status = 0;
}

static void reset_midi_decoder(bool clear_channels)
{
    wire_sysex_open = false;
    clear_midi_message(true);
    if (clear_channels) {
        memset(channel_state, 0, sizeof(channel_state));
        apply_fm_voice_state(channel_state, true);
    }
}

static void finish_raw_channel_message(void)
{
    uint8_t message[3] = { midi_message_status, midi_message_data[0],
                           midi_message_data[1] };
    music_event_t event = {
        .time_us = 0,
        .length = (midi_message_status >= 0xC0U &&
                   midi_message_status <= 0xDFU) ? 2U : 3U,
        .message = message,
    };
    track_event(channel_state, &event);
    if ((midi_message_status & 0xF0U) == 0xB0U &&
        (midi_message_data[0] == 91U || midi_message_data[0] == 121U)) {
        reverb_restore_pending = true;
    }
    clear_midi_message(false);
}

/* Decode arbitrary F7-escape/raw event payloads incrementally. Realtime bytes
 * can appear between any two bytes. Channel state is updated only for complete
 * channel messages; the exact original event bytes are still sent to UART. */
static void feed_raw_midi_byte(uint8_t byte)
{
    if (byte >= 0xF8U) {
        if (byte == 0xFFU) {
            /* System Reset affects channel state but is realtime: it neither
             * clears a pending message nor terminates a live SysEx stream. */
            memset(channel_state, 0, sizeof(channel_state));
            apply_fm_voice_state(channel_state, true);
        }
        return;
    }

    if (wire_sysex_open) {
        if (byte < 0x80U) return;
        wire_sysex_open = false;
        clear_midi_message(true);
        if (byte == 0xF7U) return;
        /* Any non-realtime status can terminate a malformed/interrupted SysEx.
         * Decode that status normally after restoring message framing. */
    }

    if (byte < 0x80U) {
        if (midi_message_status == 0) {
            if (midi_running_status == 0) return;
            midi_message_status = midi_running_status;
            midi_message_needed = (midi_running_status >= 0xC0U &&
                                   midi_running_status <= 0xDFU) ? 1U : 2U;
            midi_message_count = 0;
        }
        if (midi_message_count < sizeof(midi_message_data)) {
            midi_message_data[midi_message_count++] = byte;
        }
        if (midi_message_count == midi_message_needed) {
            finish_raw_channel_message();
        }
        return;
    }

    clear_midi_message(false);
    if (byte < 0xF0U) {
        midi_running_status = byte;
        midi_message_status = byte;
        midi_message_needed = (byte >= 0xC0U && byte <= 0xDFU) ? 1U : 2U;
        return;
    }

    clear_midi_message(true);
    if (byte == 0xF0U) {
        wire_sysex_open = true;
        return;
    }
    if (byte == 0xF7U) return;
    midi_message_status = byte;
    switch (byte) {
    case 0xF1U: case 0xF3U: midi_message_needed = 1U; break;
    case 0xF2U: midi_message_needed = 2U; break;
    default: midi_message_needed = 0U; break;
    }
    if (midi_message_needed == 0U) clear_midi_message(false);
}

static void feed_raw_midi(const uint8_t *bytes, uint32_t length)
{
    for (uint32_t i = 0; i < length; ++i) feed_raw_midi_byte(bytes[i]);
}

static void build_state_to(uint64_t target_us, channel_state_t states[16])
{
    memset(states, 0, sizeof(channel_state_t) * 16);
    apply_fm_voice_state(states, false);
    for (uint32_t i = 0; i < song.event_count; ++i) {
        music_event_t event;
        (void)music_format_get_event(&song, i, &event);
        if (event.time_us >= target_us) break;
        track_event(states, &event);
    }
}

static esp_err_t emit_state(channel_state_t *restored, bool emit_notes)
{
    esp_err_t err = silence_all_channels();
    if (err != ESP_OK) return err;
    err = reset_controllers();
    if (err != ESP_OK) return err;

    /* Restore from the logical snapshot, not the just-reset hardware values. */
    if (restored != channel_state) {
        memcpy(channel_state, restored, sizeof(channel_state));
    }

    for (uint8_t ch = 0; ch < 16; ++ch) {
        channel_state_t *state = &restored[ch];
        uint8_t selected_bank = state->cc_valid[0] ? state->cc[0] : 0;
        uint8_t applied_bank = selected_bank;
        if (ch < 2 && state->fm_applied_bank_valid)
            applied_bank = state->fm_applied_bank;
        err = send_cc(ch, 0, applied_bank);
        if (err != ESP_OK) return err;
        if (ch < 2) fm_pending_bank[ch] = applied_bank;
        err = send_cc(ch, 32, state->cc_valid[32] ? state->cc[32] : 0);
        if (err != ESP_OK) return err;
        for (uint16_t cc = 0; cc < 128; ++cc) {
            /* CC7/39 and CC91 are source state; their master-scaled values follow. */
            if (!state->cc_valid[cc] || cc == 0 || cc == 32 || cc == 7 || cc == 39 || cc == 64 ||
                cc == 91 || cc == 120 || cc == 121 || cc == 123) continue;
            err = send_cc(ch, (uint8_t)cc, state->cc[cc]);
            if (err != ESP_OK) return err;
        }
        err = uart_message((uint8_t)(0xC0U | ch),
                           state->program_valid ? state->program :
                               (dynamic_pcm_program_catalog() ? default_pcm_program(ch) : 0U), 0, 2);
        if (err != ESP_OK) return err;
        if (ch < 2) {
            fm_current_bank[ch] = applied_bank;
            fm_current_program[ch] = state->program_valid ? state->program : 0;
            portENTER_CRITICAL(&status_lock);
            public_status.fm_bank[ch] = fm_current_bank[ch];
            public_status.fm_program[ch] = fm_current_program[ch];
            portEXIT_CRITICAL(&status_lock);
            if (selected_bank != applied_bank) {
                err = send_cc(ch, 0, selected_bank);
                if (err != ESP_OK) return err;
                fm_pending_bank[ch] = selected_bank;
            }
        }
        err = uart_message((uint8_t)(0xD0U | ch),
                           state->pressure_valid ? state->pressure : 0, 0, 2);
        if (err != ESP_OK) return err;
        err = uart_message((uint8_t)(0xE0U | ch),
                           state->bend_valid ? state->bend_lsb : 0,
                           state->bend_valid ? state->bend_msb : 64, 3);
        if (err != ESP_OK) return err;
    }

    /* Send every channel's effective master volume and reverb send before any
     * restored note can sound, so the first voice is not at a stale level. */
    err = emit_global_volume();
    if (err != ESP_OK) return err;
    err = emit_global_reverb();
    if (err != ESP_OK) return err;

    for (uint8_t ch = 0; ch < 16; ++ch) {
        channel_state_t *state = &restored[ch];
        if (state->pedal) {
            err = send_cc(ch, 64, 127);
            if (err != ESP_OK) return err;
        }
    }

    if (emit_notes) for (uint8_t ch = 0; ch < 16; ++ch) {
        channel_state_t *state = &restored[ch];
        for (uint16_t note = 0; note < 128; ++note) {
            if (state->sustained[note] != 0) {
                err = restore_pcm_note_program(ch,state->sustained_program[note]);
                if (err != ESP_OK) return err;
                err = uart_message((uint8_t)(0x90U | ch), (uint8_t)note,
                                   state->sustained[note], 3);
                if (err != ESP_OK) return err;
                err = uart_message((uint8_t)(0x80U | ch), (uint8_t)note, 0, 3);
                if (err != ESP_OK) return err;
            }
            if (state->down[note] != 0) {
                err = restore_pcm_note_program(ch,state->down_program[note]);
                if (err != ESP_OK) return err;
                err = uart_message((uint8_t)(0x90U | ch), (uint8_t)note,
                                   state->down[note], 3);
                if (err != ESP_OK) return err;
            }
            if ((state->down[note] != 0 || state->sustained[note] != 0) &&
                state->poly_pressure_valid[note]) {
                err = uart_message((uint8_t)(0xA0U | ch), (uint8_t)note,
                                   state->poly_pressure[note], 3);
                if (err != ESP_OK) return err;
            }
        }
        err = restore_current_pcm_program(ch,state);
        if (err != ESP_OK) return err;
    }
    return ESP_OK;
}

static esp_err_t emit_retained_extended_state(void)
{
    /* Extended MIDI may carry arbitrary vendor state which cannot be rebuilt
     * by replaying a snapshot. Preserve that state and restore only player-
     * owned volume and voices stopped by pause's All Sound Off. */
    esp_err_t err = emit_global_volume();
    if (err != ESP_OK) return err;
    for (uint8_t ch = 0; ch < 16; ++ch) {
        if (channel_state[ch].pedal) {
            err = send_cc(ch, 64, 127);
            if (err != ESP_OK) return err;
        }
    }
    for (uint8_t ch = 0; ch < 16; ++ch) {
        for (uint16_t note = 0; note < 128; ++note) {
            uint8_t sustained_velocity = channel_state[ch].sustained[note];
            uint8_t velocity = channel_state[ch].down[note];
            if (sustained_velocity != 0) {
                err = restore_pcm_note_program(ch,channel_state[ch].sustained_program[note]);
                if (err != ESP_OK) return err;
                err = uart_message((uint8_t)(0x90U | ch), (uint8_t)note,
                                   sustained_velocity, 3);
                if (err != ESP_OK) return err;
                err = uart_message((uint8_t)(0x80U | ch), (uint8_t)note, 0, 3);
                if (err != ESP_OK) return err;
            }
            if (velocity != 0) {
                err = restore_pcm_note_program(ch,channel_state[ch].down_program[note]);
                if (err != ESP_OK) return err;
                err = uart_message((uint8_t)(0x90U | ch), (uint8_t)note, velocity, 3);
                if (err != ESP_OK) return err;
            }
            if ((sustained_velocity != 0 || velocity != 0) &&
                channel_state[ch].poly_pressure_valid[note]) {
                err = uart_message((uint8_t)(0xA0U | ch), (uint8_t)note,
                                   channel_state[ch].poly_pressure[note], 3);
                if (err != ESP_OK) return err;
            }
        }
        err=restore_current_pcm_program(ch,&channel_state[ch]);
        if(err!=ESP_OK) return err;
    }
    return ESP_OK;
}

static esp_err_t restore_state(uint64_t target_us, bool emit_notes)
{
    if (song.extended_midi && target_us != 0) return ESP_ERR_NOT_SUPPORTED;
    build_state_to(target_us, restore_scratch);
    return emit_state(restore_scratch, emit_notes);
}

static void update_position(uint64_t position)
{
    if (position > song.duration_us) position = song.duration_us;
    portENTER_CRITICAL(&status_lock);
    paused_position_us = position;
    public_status.position_us = position;
    portEXIT_CRITICAL(&status_lock);
}

static esp_err_t finish_recording(void)
{
    if (!recording_segment_active) return ESP_OK;
    esp_err_t err = audio_ops.finish != NULL ? audio_ops.finish(audio_context) : ESP_OK;
    if (err == ESP_OK) {
        recording_segment_active = false;
    }
    return err;
}

static esp_err_t terminate_open_sysex(void)
{
    if (!wire_sysex_open) return ESP_OK;
    const uint8_t end = 0xF7U;
    esp_err_t err = fpga_uart_send_message(&end, 1);
    if (err == ESP_OK) reset_midi_decoder(false);
    return err;
}

static esp_err_t start_recording_segment(void)
{
    if (!recording_enabled || recording_segment_active) return ESP_OK;
    char id[MUSIC_PLAYER_RECORDING_ID_MAX] = {0};
    esp_err_t err = audio_ops.start != NULL ?
                    audio_ops.start(id, sizeof(id), audio_context) : ESP_ERR_NOT_SUPPORTED;
    if (err == ESP_OK) {
        recording_segment_active = true;
        portENTER_CRITICAL(&status_lock);
        snprintf(public_status.recording_id, sizeof(public_status.recording_id), "%s", id);
        public_status.error[0] = '\0';
        portEXIT_CRITICAL(&status_lock);
    }
    return err;
}

static bool observe_gm_reset(const uint8_t *bytes, uint32_t length)
{
    bool matched = false;
    for (uint32_t i = 0; i < length; ++i) {
        uint8_t byte = bytes[i];
        switch (gm_reset_match_state) {
        case 0:
            if (byte == 0xF0U) gm_reset_match_state = 1;
            break;
        case 1:
            gm_reset_match_state = (byte == 0x7EU || byte == 0x7FU) ? 2 :
                                   byte == 0xF0U ? 1 : 0;
            break;
        case 2:
            gm_reset_match_state = byte < 0x80U ? 3 :
                                   byte == 0xF0U ? 1 : 0;
            break;
        case 3:
            gm_reset_match_state = byte == 0x09U ? 4 :
                                   byte == 0xF0U ? 1 : 0;
            break;
        case 4:
            gm_reset_match_state = (byte == 0x01U || byte == 0x02U ||
                                    byte == 0x03U) ? 5 :
                                   byte == 0xF0U ? 1 : 0;
            break;
        case 5:
            if (byte == 0xF7U) {
                matched = true;
                gm_reset_match_state = 0;
            } else {
                gm_reset_match_state = byte == 0xF0U ? 1 : 0;
            }
            break;
        default:
            gm_reset_match_state = 0;
            break;
        }
    }
    return matched;
}

static void apply_event(const music_event_t *event)
{
    const uint8_t *message = event->message;
    bool channel_message = is_channel_message(event);
    uint8_t kind = channel_message ? message[0] & 0xF0U : 0;
    uint8_t channel = channel_message ? message[0] & 0x0FU : 0;
    bool reset_sysex = observe_gm_reset(message, event->length);
    fm_bank_select_pending[0] = fm_bank_select_pending[1] = false;
    fm_program_change_pending[0] = fm_program_change_pending[1] = false;
    bool system_reset = false;
    for (uint32_t i = 0; i < event->length; ++i) {
        if (message[i] == 0xFFU) { system_reset = true; break; }
    }
    /* A lone source CC91 is forwarded as its transformed send, followed only by
     * the other channels a new profile base moved. Resets (and CC91 inside
     * multi-message raw payloads) re-send the whole vector once SysEx closes. */
    bool reverb_event = channel_message && kind == 0xB0U && message[1] == 91U;
    uint8_t reverb_before[16], reverb_after[16], reverb_message[3];
    if (reverb_event) reverb_profile(channel_state, reverb_percent, reverb_before);
    if ((channel_message && kind == 0xB0U && message[1] == 121U) ||
        reset_sysex || system_reset) {
        reverb_restore_pending = true;
    }
    bool restore_was_pending = reverb_restore_pending;
    if (song.extended_midi) feed_raw_midi(message, event->length);
    else track_event(channel_state, event);
    if (reverb_event) reverb_restore_pending = restore_was_pending;
    if (channel_message && kind == 0xB0U) {
        uint8_t cc = message[1];
        if (!(channel < 2 && cc == 0 && message[2] > 3)) {
            channel_state[channel].cc[cc] = message[2];
            channel_state[channel].cc_valid[cc] = true;
        }
        if (cc == 7 || cc == 39) {
            esp_err_t err = emit_scaled_volume(channel);
            if (err != ESP_OK) {
                set_error("UART_VOLUME_FAILED");
                (void)finish_recording();
            }
            return;
        }
    }
    const uint8_t *wire = message;
    if (reverb_event) {
        reverb_profile(channel_state, reverb_percent, reverb_after);
        reverb_message[0] = message[0];
        reverb_message[1] = 91U;
        reverb_message[2] = reverb_after[channel];
        wire = reverb_message;
    }
    esp_err_t err = channel_message || event->length <= 3U
        ? fpga_uart_send_message(wire, event->length)
        : fpga_uart_send_sysex(message, event->length);
    if (err != ESP_OK) {
        if (song.extended_midi) {
            const uint8_t end = 0xF7U;
            (void)fpga_uart_send_message(&end, 1);
        }
        fm_bank_select_pending[0] = fm_bank_select_pending[1] = false;
        fm_program_change_pending[0] = fm_program_change_pending[1] = false;
        reset_midi_decoder(true);
        set_error("UART_EVENT_FAILED");
        (void)finish_recording();
        return;
    }
    for (uint8_t ch = 0; ch < 2; ++ch) {
        if (fm_bank_select_pending[ch] && channel_state[ch].cc_valid[0])
            fm_pending_bank[ch] = channel_state[ch].cc[0];
        if (fm_program_change_pending[ch]) {
            if (channel_state[ch].fm_applied_bank_valid)
                fm_current_bank[ch] = channel_state[ch].fm_applied_bank;
            if (channel_state[ch].program_valid) fm_current_program[ch] = channel_state[ch].program;
            portENTER_CRITICAL(&status_lock);
            public_status.fm_bank[ch] = fm_current_bank[ch];
            public_status.fm_program[ch] = fm_current_program[ch];
            portEXIT_CRITICAL(&status_lock);
        }
        fm_bank_select_pending[ch] = false;
        fm_program_change_pending[ch] = false;
    }
    if (reverb_restore_pending && !wire_sysex_open) err = emit_global_reverb();
    else if (reverb_event) err = emit_reverb_changes(reverb_before, reverb_after, channel);
    else return;
    reverb_restore_pending = err != ESP_OK;
    if (err != ESP_OK) {
        set_error("UART_REVERB_FAILED");
        (void)finish_recording();
    }
}

static void publish_playing_position(void)
{
    uint64_t position = current_position();
    portENTER_CRITICAL(&status_lock);
    public_status.position_us = position;
    portEXIT_CRITICAL(&status_lock);
}

static bool id_matches(const char *id)
{
    portENTER_CRITICAL(&status_lock);
    bool matches = id == NULL || id[0] == '\0' ||
                   strcmp(public_status.music_id, id) == 0;
    portEXIT_CRITICAL(&status_lock);
    return matches;
}

static esp_err_t require_song(const player_command_t *command)
{
    if (song_buffer == NULL) return ESP_ERR_INVALID_STATE;
    if (!id_matches(command->music_id)) return ESP_ERR_NOT_FOUND;
    if (get_state() == MUSIC_PLAYER_ERROR && command->type != CMD_RESET) return ESP_FAIL;
    return ESP_OK;
}

static esp_err_t start_playback(uint64_t target, bool playing)
{
    esp_err_t err = restore_state(target, true);
    if (err != ESP_OK) return err;
    event_cursor = lower_bound_event(target);
    last_dispatched_us = target;
    if (playing) {
        portENTER_CRITICAL(&status_lock);
        paused_position_us = target;
        playback_base_us = esp_timer_get_time() - (int64_t)target;
        public_status.state = MUSIC_PLAYER_PLAYING;
        public_status.position_us = target;
        public_status.error[0] = '\0';
        portEXIT_CRITICAL(&status_lock);
    } else {
        portENTER_CRITICAL(&status_lock);
        paused_position_us = target;
        portEXIT_CRITICAL(&status_lock);
    }
    return ESP_OK;
}

static esp_err_t process_request(player_command_t *command)
{
    esp_err_t err = ESP_OK;
    music_player_state_t state = get_state();
    /* Resource loads drain the shared FPGA UART RX path and temporarily stop
     * audio generation. Do not send controls or commit local MIDI state until
     * the preload owner publishes a terminal response. Recording preference
     * changes are safe here because no playback segment is active. */
    if (resource_waiting && command->type != CMD_RECORDING) {
        return ESP_ERR_INVALID_STATE;
    }
    if (command->type == CMD_LOAD) {
        if (state == MUSIC_PLAYER_PLAYING || recording_segment_active || resource_waiting) return ESP_ERR_INVALID_STATE;
        err = terminate_open_sysex();
        if (err == ESP_OK) err = emit_default_master_volume();
        /* The new song starts without CC91: baseline profile, not the old song's. */
        if (err == ESP_OK) err = emit_reverb_profile(NULL, reverb_percent);
        if (err != ESP_OK) return err;
        heap_caps_free(song_buffer);
        song_buffer = command->buffer;
        song = command->view;
        command->buffer = NULL;
        event_cursor = 0;
        reset_midi_decoder(false);
        recording_segment_active = false;
        memset(channel_state, 0, sizeof(channel_state));
        apply_fm_voice_state(channel_state, false);
        portENTER_CRITICAL(&status_lock);
        snprintf(public_status.music_id, sizeof(public_status.music_id), "%s", command->music_id);
        public_status.state = MUSIC_PLAYER_READY;
        public_status.position_us = 0;
        paused_position_us = 0;
        public_status.duration_us = song.duration_us;
        public_status.volume = volume_percent;
        public_status.reverb = reverb_percent;
        public_status.muted = is_muted;
        public_status.record_enabled = recording_enabled;
        public_status.seek_supported = !song.extended_midi;
        public_status.seek_backward_allowed = !song.extended_midi;
        public_status.error[0] = '\0';
        snprintf(public_status.resources_state,sizeof(public_status.resources_state),"unprepared");
        public_status.resources_music_id[0]='\0'; public_status.resources_catalog_id=0;
        public_status.resource_ids[0]='\0'; public_status.resources_error[0]='\0';
        public_status.sample_count=0; public_status.sample_crc32=0; public_status.plan_flags=0;
        resource_count_current=0; sample_count_current=0; sample_crc_current=0; plan_flags_current=0;
        resource_v2_command=0; resource_v2_committing=false;
        portEXIT_CRITICAL(&status_lock);
        return ESP_OK;
    }
    if (command->type == CMD_PREPARE_RESOURCES) {
        if (song_buffer == NULL || strcmp(command->music_id,public_status.music_id) ||
            state == MUSIC_PLAYER_PLAYING || state == MUSIC_PLAYER_PAUSED ||
            recording_segment_active ||
            (command->catalog_id != MUSIC_PLAYER_CATALOG_LEGACY &&
             command->catalog_id != MUSIC_PLAYER_CATALOG_PCM_EXTENDED &&
             command->catalog_id != MUSIC_PLAYER_CATALOG_FULL_GM &&
             command->catalog_id != MUSIC_PLAYER_CATALOG_SPARSE) || resource_waiting) {
            finish_resource_state("error","RESOURCE_PREPARE_REJECTED");
            return ESP_ERR_INVALID_STATE;
        }
        if(command->catalog_id==MUSIC_PLAYER_CATALOG_SPARSE ?
           !sample_v4_plan_covers_song(command) : !resource_plan_covers_song(command)) {
            finish_resource_state("error","RESOURCE_PLAN_INCOMPLETE_OR_OPAQUE");
            return ESP_ERR_INVALID_ARG;
        }
        resource_count_current=command->resource_count;
        memcpy(resource_ids_current,command->resource_ids,resource_count_current*sizeof(uint16_t));
        if(command->catalog_id==MUSIC_PLAYER_CATALOG_SPARSE) {
            sample_ids_current=command->sample_ids; command->sample_ids=NULL;
            sample_count_current=command->sample_count; sample_crc_current=command->sample_crc32;
            plan_flags_current=command->plan_flags; resource_chunk_offset=0;
        }
        size_t fn=0;
        resource_nonce=new_resource_nonce(); resource_reply_size=0;
        if(command->catalog_id==MUSIC_PLAYER_CATALOG_SPARSE) {
            resource_v2_committing=false; resource_v2_command=0;
            fn=resource_v2_frame(1U,0U,resource_ids_current,resource_count_current,resource_request_frame);
            resource_v2_command=1U; resource_v2_sequence=0U;
        } else fn=resource_frame(1,resource_nonce,command->catalog_id,resource_ids_current,resource_count_current,resource_request_frame);
        resource_request_frame_size=fn; resource_saw_busy=false;
        err=fpga_uart_send_sysex(resource_request_frame,fn);
        if(err!=ESP_OK) { finish_resource_state("error","UART_PREPARE_FAILED"); return err; }
        resource_waiting=true; resource_query_waiting=false;
        resource_deadline_us=esp_timer_get_time()+600000000LL;
        resource_retry_us=esp_timer_get_time()+1000000LL;
        portENTER_CRITICAL(&status_lock);
        snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
        snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"%s",command->music_id);
        public_status.resources_catalog_id=command->catalog_id;
        public_status.sample_count=(uint32_t)command->sample_count;
        public_status.sample_crc32=command->sample_crc32;
        public_status.plan_flags=command->plan_flags;
        public_status.resources_error[0]='\0';
        public_status.resource_ids[0]='\0';
        for(size_t i=0;i<resource_count_current;i++) {
            char part[8]; snprintf(part,sizeof(part),"%s%u",i?",":"",resource_ids_current[i]);
            strncat(public_status.resource_ids,part,sizeof(public_status.resource_ids)-strlen(public_status.resource_ids)-1);
        }
        portEXIT_CRITICAL(&status_lock);
        return ESP_OK;
    }
    if (command->type == CMD_LIVE_CH15) {
        if (state == MUSIC_PLAYER_PLAYING || state == MUSIC_PLAYER_PAUSED || recording_segment_active ||
            resource_waiting) {
            finish_resource_state("error","LIVE_CH15_BUSY");
            return ESP_ERR_INVALID_STATE;
        }
        resource_count_current=command->resource_count;
        memcpy(resource_ids_current,command->resource_ids,resource_count_current*sizeof(uint16_t));
        if(sample_ids_current) heap_caps_free(sample_ids_current);
        sample_ids_current=command->sample_ids; command->sample_ids=NULL;
        sample_count_current=command->sample_count; sample_crc_current=command->sample_crc32;
        plan_flags_current=command->plan_flags; resource_chunk_offset=0;
        live_ch15_msb=command->live_bank_msb; live_ch15_lsb=command->live_bank_lsb;
        live_ch15_program=command->live_program;
        resource_nonce=new_resource_nonce(); resource_reply_size=0;
        resource_v2_committing=false;
        size_t fn=resource_v2_frame(1U,0U,resource_ids_current,resource_count_current,resource_request_frame);
        resource_v2_command=1U; resource_v2_sequence=0U;
        resource_request_frame_size=fn; resource_saw_busy=false;
        err=fpga_uart_send_sysex(resource_request_frame,fn);
        if(err!=ESP_OK) { finish_resource_state("error","UART_PREPARE_FAILED"); return err; }
        live_ch15_pending=true;
        resource_waiting=true; resource_query_waiting=false;
        resource_deadline_us=esp_timer_get_time()+600000000LL;
        resource_retry_us=esp_timer_get_time()+1000000LL;
        return ESP_OK;
    }
    if (command->type == CMD_VOLUME && song_buffer == NULL) {
        if (command->volume > 100) return ESP_ERR_INVALID_ARG;
        for (uint8_t ch = 0; ch < 16; ++ch) {
            channel_state[ch].cc[7] = 127;
            channel_state[ch].cc[39] = 0;
            channel_state[ch].cc_valid[7] = true;
            channel_state[ch].cc_valid[39] = true;
        }
        volume_percent = command->volume;
        is_muted = command->muted;
        err = emit_global_volume();
        if (err != ESP_OK) return err;
        portENTER_CRITICAL(&status_lock);
        public_status.volume = volume_percent;
        public_status.muted = is_muted;
        portEXIT_CRITICAL(&status_lock);
        return ESP_OK;
    }
    if (command->type == CMD_RECORDING && song_buffer == NULL) {
        if (command->enabled) {
            recording_enabled = true;
            portENTER_CRITICAL(&status_lock);
            public_status.record_enabled = true;
            portEXIT_CRITICAL(&status_lock);
            return ESP_OK;
        }
        err = finish_recording();
        if (err == ESP_OK) {
            recording_enabled = false;
            portENTER_CRITICAL(&status_lock);
            public_status.record_enabled = false;
            portEXIT_CRITICAL(&status_lock);
        }
        return err;
    }
    if (command->type == CMD_REVERB && song_buffer == NULL) {
        if (command->reverb > 100) return ESP_ERR_INVALID_ARG;
        /* No song source vector: standalone keyboard use gets the baseline. */
        err = emit_reverb_profile(NULL, command->reverb);
        if (err != ESP_OK) return err;
        reverb_percent = command->reverb;
        portENTER_CRITICAL(&status_lock);
        public_status.reverb = reverb_percent;
        portEXIT_CRITICAL(&status_lock);
        return ESP_OK;
    }
    if (command->type == CMD_FM_VOICE) {
        if (command->fm_channel > 1 || command->fm_bank > 3 ||
            command->fm_program > 31) return ESP_ERR_INVALID_ARG;
        if (wire_sysex_open) return ESP_ERR_INVALID_STATE;
        uint8_t channel = command->fm_channel;
        err = send_cc(channel, 0, command->fm_bank);
        if (err == ESP_OK) {
            fm_pending_bank[channel] = command->fm_bank;
            channel_state[channel].cc[0] = command->fm_bank;
            channel_state[channel].cc_valid[0] = true;
        }
        if (err == ESP_OK) err = uart_message((uint8_t)(0xC0U | channel),
                                               command->fm_program, 0, 2);
        if (err == ESP_OK) {
            fm_base_bank[channel] = fm_current_bank[channel] = command->fm_bank;
            fm_pending_bank[channel] = command->fm_bank;
            fm_base_program[channel] = fm_current_program[channel] = command->fm_program;
            channel_state[channel].cc[0] = command->fm_bank;
            channel_state[channel].cc_valid[0] = true;
            channel_state[channel].fm_applied_bank = command->fm_bank;
            channel_state[channel].fm_applied_bank_valid = true;
            channel_state[channel].program = command->fm_program;
            channel_state[channel].program_valid = true;
            portENTER_CRITICAL(&status_lock);
            public_status.fm_bank[channel] = command->fm_bank;
            public_status.fm_program[channel] = command->fm_program;
            portEXIT_CRITICAL(&status_lock);
        }
        return err;
    }
    err = require_song(command);
    if (err != ESP_OK) return err;
    if (wire_sysex_open &&
        (command->type == CMD_PAUSE || command->type == CMD_VOLUME ||
         command->type == CMD_REVERB ||
         command->type == CMD_SEEK)) {
        return ESP_ERR_INVALID_STATE;
    }

    switch (command->type) {
    case CMD_START:
        if (state != MUSIC_PLAYER_READY && state != MUSIC_PLAYER_COMPLETED) return ESP_ERR_INVALID_STATE;
        if (strcmp(public_status.resources_state,"ready") || strcmp(public_status.resources_music_id,command->music_id)) return ESP_ERR_INVALID_STATE;
        {
            uint64_t target = state == MUSIC_PLAYER_COMPLETED ? 0 : current_position();
        if(query_active_resource_identity()!=ESP_OK) return ESP_ERR_INVALID_STATE;
        err = start_recording_segment();
        if (err == ESP_OK) err = start_playback(target, true);
        if (err != ESP_OK) (void)finish_recording();
        }
        break;
    case CMD_PAUSE:
        if (state != MUSIC_PLAYER_PLAYING) return ESP_ERR_INVALID_STATE;
        {
            /* Pausing only silences channels. The resource QUERY is required
             * before resume/notes are sent, not here: querying would stall
             * dispatch for up to 2 s and a timeout would make pause fail. */
            uint64_t now = current_position();
            music_event_t next;
            uint64_t next_time = song.duration_us;
            if (event_cursor < song.event_count) {
                (void)music_format_get_event(&song, event_cursor, &next);
                next_time = next.time_us;
            }
            uint64_t freeze_at = now < next_time ? now : next_time;
            if (freeze_at < last_dispatched_us) freeze_at = last_dispatched_us;
            esp_err_t audio_err = ESP_OK;
            if (recording_segment_active) {
                audio_err = audio_ops.pause != NULL ?
                            audio_ops.pause(audio_context) : ESP_ERR_NOT_SUPPORTED;
            }
            esp_err_t uart_err = silence_all_channels();
            err = audio_err != ESP_OK ? audio_err : uart_err;
            if (err == ESP_OK) {
                update_position(freeze_at);
                portENTER_CRITICAL(&status_lock);
                public_status.state = MUSIC_PLAYER_PAUSED;
                portEXIT_CRITICAL(&status_lock);
            }
        }
        break;
    case CMD_RESUME:
        if (state != MUSIC_PLAYER_PAUSED) return ESP_ERR_INVALID_STATE;
        {
            if (strcmp(public_status.resources_state,"ready") || strcmp(public_status.resources_music_id,command->music_id)) return ESP_ERR_INVALID_STATE;
            if(query_active_resource_identity()!=ESP_OK) return ESP_ERR_INVALID_STATE;
            bool had_active_segment = recording_segment_active;
            bool started_new_segment = false;

            if (had_active_segment) {
                err = audio_ops.resume != NULL ?
                      audio_ops.resume(audio_context) : ESP_ERR_NOT_SUPPORTED;
            } else if (recording_enabled) {
                err = start_recording_segment();
                started_new_segment = err == ESP_OK && recording_segment_active;
            }
            if (err == ESP_OK) err = song.extended_midi
                ? emit_retained_extended_state() : emit_state(channel_state, true);
            if (err != ESP_OK) {
                /* Keep the owner in PAUSED and retain event_cursor. If audio
                 * resumed, gate it again; a newly opened segment is closed. */
                (void)silence_all_channels();
                if (started_new_segment) {
                    (void)finish_recording();
                } else if (had_active_segment && recording_segment_active) {
                    if (audio_ops.pause == NULL ||
                        audio_ops.pause(audio_context) != ESP_OK) {
                        (void)finish_recording();
                    }
                }
                return err;
            }
            portENTER_CRITICAL(&status_lock);
            playback_base_us = esp_timer_get_time() - (int64_t)paused_position_us;
            public_status.state = MUSIC_PLAYER_PLAYING;
            portEXIT_CRITICAL(&status_lock);
        }
        break;
    case CMD_RESET:
        /* A stopped partial SysEx is explicitly terminated before channel
         * control messages; pause and volume leave open SysEx untouched. */
        err = terminate_open_sysex();
        if (err == ESP_OK) err = silence_all_channels();
        if (err == ESP_OK) err = reset_controllers();
        if (err == ESP_OK) err = finish_recording();
        if (err == ESP_OK) {
            memset(channel_state, 0, sizeof(channel_state));
            apply_fm_voice_state(channel_state, true);
            event_cursor = 0;
            wire_sysex_open = false;
            update_position(0);
            portENTER_CRITICAL(&status_lock);
            public_status.state = MUSIC_PLAYER_READY;
            portEXIT_CRITICAL(&status_lock);
        }
        break;
    case CMD_SEEK:
        if (song.extended_midi) return ESP_ERR_NOT_SUPPORTED;
        if (command->target_us > song.duration_us) return ESP_ERR_INVALID_ARG;
        if (recording_enabled && command->target_us < current_position())
            return ESP_ERR_INVALID_STATE;
        if(query_active_resource_identity()!=ESP_OK) return ESP_ERR_INVALID_STATE;
        if (state == MUSIC_PLAYER_PLAYING) {
            err = start_playback(command->target_us, true);
        } else {
            err = restore_state(command->target_us, false);
            if (err == ESP_OK) {
                event_cursor = lower_bound_event(command->target_us);
                last_dispatched_us = command->target_us;
                update_position(command->target_us);
                if (state == MUSIC_PLAYER_COMPLETED) {
                    portENTER_CRITICAL(&status_lock);
                    public_status.state = MUSIC_PLAYER_READY;
                    portEXIT_CRITICAL(&status_lock);
                }
            }
        }
        break;
    case CMD_VOLUME:
        if (wire_sysex_open) return ESP_ERR_INVALID_STATE;
        if (command->volume > 100) return ESP_ERR_INVALID_ARG;
        volume_percent = command->volume;
        is_muted = command->muted;
        err = emit_global_volume();
        if (err == ESP_OK) {
            portENTER_CRITICAL(&status_lock);
            public_status.volume = volume_percent;
            public_status.muted = is_muted;
            portEXIT_CRITICAL(&status_lock);
        }
        break;
    case CMD_REVERB:
        if (wire_sysex_open) return ESP_ERR_INVALID_STATE;
        if (command->reverb > 100) return ESP_ERR_INVALID_ARG;
        err = emit_reverb_profile(channel_state, command->reverb);
        if (err == ESP_OK) {
            reverb_percent = command->reverb;
            portENTER_CRITICAL(&status_lock);
            public_status.reverb = reverb_percent;
            portEXIT_CRITICAL(&status_lock);
        }
        break;
    case CMD_RECORDING:
        if (command->enabled == recording_enabled) return ESP_OK;
        if (command->enabled) {
            recording_enabled = true;
            if (state == MUSIC_PLAYER_PLAYING) err = start_recording_segment();
            if (err == ESP_OK) {
                portENTER_CRITICAL(&status_lock);
                public_status.record_enabled = true;
                portEXIT_CRITICAL(&status_lock);
            } else {
                recording_enabled = false;
            }
        } else {
            err = finish_recording();
            if (err == ESP_OK) {
                recording_enabled = false;
                portENTER_CRITICAL(&status_lock);
                public_status.record_enabled = false;
                portEXIT_CRITICAL(&status_lock);
            }
        }
        break;
    default:
        return ESP_ERR_INVALID_ARG;
    }
    if (err != ESP_OK) {
        set_error("PLAYER_OPERATION_FAILED");
        (void)finish_recording();
    }
    return err;
}

static void complete_request(player_command_t *command)
{
    int expected = 0;
    if (!__atomic_compare_exchange_n(&command->phase, &expected, 1, false,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        command_release(command); /* caller canceled before owner began */
        return;
    }
    command->result = process_request(command);
    __atomic_store_n(&command->phase, 2, __ATOMIC_RELEASE);
    if (command->done != NULL) xSemaphoreGive(command->done);
    command_release(command);
}

static bool service_pending_request(void)
{
    player_command_t *command;
    if (xQueueReceive(command_queue, &command, 0) != pdPASS) return false;
    if (command != NULL) complete_request(command);
    return true;
}

static void dispatch_one_due_event(void)
{
    music_event_t event;
    if (event_cursor >= song.event_count ||
        music_format_get_event(&song, event_cursor, &event) != ESP_OK) return;
    apply_event(&event);
    if (get_state() == MUSIC_PLAYER_ERROR) return;
    ++event_cursor;
    last_dispatched_us = event.time_us;
    update_position(event.time_us);
}

static void finish_song(void)
{
    esp_err_t err = terminate_open_sysex();
    if (err == ESP_OK) err = silence_all_channels();
    if (err == ESP_OK) err = finish_recording();
    if (err != ESP_OK) {
        set_error("PLAYER_FINISH_FAILED");
        return;
    }
    portENTER_CRITICAL(&status_lock);
    paused_position_us = song.duration_us;
    public_status.position_us = song.duration_us;
    public_status.state = MUSIC_PLAYER_COMPLETED;
    portEXIT_CRITICAL(&status_lock);
}

static void update_audio_status_owner(void)
{
    if (audio_ops.status == NULL) return;
    int64_t now_us = esp_timer_get_time();
    if (audio_status_sampled && now_us - audio_status_sampled_at_us < 100000) {
        return;
    }
    audio_status_sampled = true;
    audio_status_sampled_at_us = now_us;
    bool active = false, seek_allowed = false, capture_failed = false;
    uint32_t pending = 0;
    audio_ops.status(&active, &pending, &seek_allowed, &capture_failed, audio_context);
    if (capture_failed && recording_segment_active) {
        recording_segment_active = false;
        recording_enabled = false;
        portENTER_CRITICAL(&status_lock);
        public_status.record_enabled = false;
        snprintf(public_status.error, sizeof(public_status.error),
                 "RECORDING_INCOMPLETE");
        portEXIT_CRITICAL(&status_lock);
    }
    portENTER_CRITICAL(&status_lock);
    seek_allowed = seek_allowed && !public_status.record_enabled &&
                   !song.extended_midi;
    public_status.capture_active = active;
    public_status.pending_audio_bytes = pending;
    public_status.seek_backward_allowed = seek_allowed;
    portEXIT_CRITICAL(&status_lock);
}

static void player_task(void *arg)
{
    (void)arg;
    for (;;) {
        poll_resource_uart();
        update_audio_status_owner();
        if (get_state() == MUSIC_PLAYER_PLAYING && song_buffer != NULL) {
            if (service_pending_request()) continue;
            uint64_t position = current_position();
            publish_playing_position();
            uint64_t deadline = song.duration_us;
            if (event_cursor < song.event_count) {
                music_event_t next;
                (void)music_format_get_event(&song, event_cursor, &next);
                deadline = next.time_us;
            }
            if (deadline <= position) {
                if (event_cursor < song.event_count) dispatch_one_due_event();
                else finish_song();
                continue;
            }
            uint64_t wait_us = deadline - position;
            (void)esp_timer_stop(event_timer);
            if (esp_timer_start_once(event_timer, wait_us) != ESP_OK) {
                set_error("EVENT_TIMER_FAILED");
                continue;
            }
            player_command_t *command = NULL;
            (void)xQueueReceive(command_queue, &command,
                                pdMS_TO_TICKS(APP_PLAYER_EVENT_WAKE_MS));
            (void)esp_timer_stop(event_timer);
            if (command != NULL) complete_request(command);
        } else {
            player_command_t *command;
            if (xQueueReceive(command_queue, &command,
                              pdMS_TO_TICKS(APP_PLAYER_EVENT_WAKE_MS)) == pdPASS)
                if (command != NULL) complete_request(command);
        }
    }
}

esp_err_t music_player_init(const music_player_audio_ops_t *ops, void *context)
{
    if (command_queue != NULL) return ESP_ERR_INVALID_STATE;
    if (ops != NULL) audio_ops = *ops;
    audio_context = context;
    memset(&public_status, 0, sizeof(public_status));
    public_status.state = MUSIC_PLAYER_EMPTY;
    public_status.volume = 100;
    public_status.reverb = reverb_percent;
    public_status.fm_bank[0] = public_status.fm_bank[1] = 0;
    public_status.fm_program[0] = 10;
    public_status.fm_program[1] = 16;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"unprepared");
    command_queue = xQueueCreate(APP_PLAYER_QUEUE_DEPTH, sizeof(player_command_t *));
    if (command_queue == NULL) return ESP_ERR_NO_MEM;
    const esp_timer_create_args_t timer_args = {
        .callback = event_timer_callback,
        .arg = NULL,
        .dispatch_method = ESP_TIMER_TASK,
        .name = "music_deadline",
    };
    esp_err_t timer_err = esp_timer_create(&timer_args, &event_timer);
    if (timer_err != ESP_OK) {
        vQueueDelete(command_queue);
        command_queue = NULL;
        return timer_err;
    }
    if (xTaskCreate(player_task, "music_player", APP_PLAYER_TASK_STACK_SIZE,
                    NULL, APP_PLAYER_TASK_PRIORITY, &player_task_handle) != pdPASS) {
        esp_timer_delete(event_timer);
        event_timer = NULL;
        vQueueDelete(command_queue);
        command_queue = NULL;
        return ESP_ERR_NO_MEM;
    }
    return ESP_OK;
}

esp_err_t music_player_load_owned(uint8_t *container, size_t size,
                                  const char *music_id)
{
    if (command_queue == NULL || container == NULL || music_id == NULL ||
        size < MUSIC_FORMAT_HEADER_SIZE || size > APP_MAX_FILE_SIZE) return ESP_ERR_INVALID_ARG;
    player_command_t *command = new_command(CMD_LOAD, music_id);
    if (command == NULL) return ESP_ERR_INVALID_ARG;
    if (command->music_id[0] == '\0') {
        heap_caps_free(command);
        return ESP_ERR_INVALID_ARG;
    }
    if (size < MUSIC_FORMAT_HEADER_SIZE || size > APP_MAX_FILE_SIZE) {
        heap_caps_free(command);
        return ESP_ERR_INVALID_SIZE;
    }
    /* Take the caller's buffer as the song buffer instead of copying it: a 2 MiB
     * song then needs 2 MiB, not 4. From here the command owns it on every path. */
    command->buffer = container;
    command->size = size;
    esp_err_t err = music_format_validate(container, size, &command->view);
    if (err != ESP_OK) {
        heap_caps_free(command->buffer);
        heap_caps_free(command);
        return err;
    }
    return send_command(command);
}

static esp_err_t simple_command(command_type_t type, const char *music_id)
{
    if (command_queue == NULL) return ESP_ERR_INVALID_STATE;
    if (music_id == NULL || music_id[0] == '\0') return ESP_ERR_INVALID_ARG;
    player_command_t *command = new_command(type, music_id);
    return command != NULL ? send_command(command) : ESP_ERR_INVALID_ARG;
}

esp_err_t music_player_start(const char *music_id) { return simple_command(CMD_START, music_id); }
esp_err_t music_player_pause(const char *music_id) { return simple_command(CMD_PAUSE, music_id); }
esp_err_t music_player_resume(const char *music_id) { return simple_command(CMD_RESUME, music_id); }
esp_err_t music_player_reset(const char *music_id) { return simple_command(CMD_RESET, music_id); }

esp_err_t music_player_seek(const char *music_id, uint64_t target_us)
{
    if (command_queue == NULL) return ESP_ERR_INVALID_STATE;
    if (music_id == NULL || music_id[0] == '\0') return ESP_ERR_INVALID_ARG;
    player_command_t *command = new_command(CMD_SEEK, music_id);
    if (command == NULL) return ESP_ERR_INVALID_ARG;
    command->target_us = target_us;
    return send_command(command);
}

esp_err_t music_player_set_volume(const char *music_id, uint8_t volume, bool muted)
{
    if (command_queue == NULL || volume > 100) return ESP_ERR_INVALID_ARG;
    player_command_t *command = new_command(CMD_VOLUME, music_id);
    if (command == NULL) return ESP_ERR_INVALID_ARG;
    command->volume = volume;
    command->muted = muted;
    return send_command(command);
}

esp_err_t music_player_set_reverb(uint8_t reverb_percent)
{
    if (command_queue == NULL || reverb_percent > 100) return ESP_ERR_INVALID_ARG;
    player_command_t *command = new_command(CMD_REVERB, NULL);
    if (command == NULL) return ESP_ERR_NO_MEM;
    command->reverb = reverb_percent;
    return send_command(command);
}

esp_err_t music_player_set_fm_voice(uint8_t channel, uint8_t bank,
                                    uint8_t program)
{
    if (command_queue == NULL || channel < 1 || channel > 2 ||
        bank > 3 || program > 31) return ESP_ERR_INVALID_ARG;
    player_command_t *command = new_command(CMD_FM_VOICE, NULL);
    if (command == NULL) return ESP_ERR_NO_MEM;
    command->fm_channel = (uint8_t)(channel - 1);
    command->fm_bank = bank;
    command->fm_program = program;
    return send_command(command);
}

esp_err_t music_player_set_recording(const char *music_id, bool enabled)
{
    if (command_queue == NULL) return ESP_ERR_INVALID_STATE;
    player_command_t *command = new_command(CMD_RECORDING, music_id);
    if (command == NULL) return ESP_ERR_INVALID_ARG;
    command->enabled = enabled;
    return send_command(command);
}

esp_err_t music_player_prepare_resources(const char *music_id, uint16_t catalog_id,
                                         const uint16_t *ids, size_t count)
{
    if (command_queue == NULL || music_id == NULL || !music_id[0] ||
        (catalog_id != MUSIC_PLAYER_CATALOG_LEGACY &&
         catalog_id != MUSIC_PLAYER_CATALOG_PCM_EXTENDED &&
         catalog_id != MUSIC_PLAYER_CATALOG_FULL_GM) ||
        count > MUSIC_PLAYER_RESOURCE_IDS_MAX ||
        (count && ids == NULL)) return ESP_ERR_INVALID_ARG;
    for(size_t i=0;i<count;i++) {
        if((catalog_id==MUSIC_PLAYER_CATALOG_LEGACY && ids[i]>12U) ||
           (catalog_id==MUSIC_PLAYER_CATALOG_PCM_EXTENDED && ids[i]>MUSIC_PLAYER_PCM_RESOURCE_MAX) ||
           (catalog_id==MUSIC_PLAYER_CATALOG_FULL_GM && ids[i]>MUSIC_PLAYER_PCM_RESOURCE_V3_MAX) ||
           (i && ids[i]<=ids[i-1])) return ESP_ERR_INVALID_ARG;
    }
    music_player_status_t snapshot;
    portENTER_CRITICAL(&status_lock); snapshot=public_status; portEXIT_CRITICAL(&status_lock);
    if(strcmp(snapshot.music_id,music_id) || !strcmp(snapshot.resources_state,"preparing") ||
       snapshot.state==MUSIC_PLAYER_PLAYING || snapshot.state==MUSIC_PLAYER_PAUSED ||
       snapshot.capture_active) return ESP_ERR_INVALID_STATE;
    player_command_t *command=new_command(CMD_PREPARE_RESOURCES,music_id);
    if(command==NULL) return ESP_ERR_NO_MEM;
    command->catalog_id=catalog_id; command->resource_count=count;
    if(count) memcpy(command->resource_ids,ids,count*sizeof(uint16_t));
    command->phase=0; command->refs=1; command->done=NULL;
    /* Reserve the state before returning, closing the window in which a new
     * upload or PLAY could pass while this request is still queued. */
    portENTER_CRITICAL(&status_lock);
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"%s",music_id);
    public_status.resources_catalog_id=catalog_id; public_status.resources_error[0]='\0';
    public_status.resource_ids[0]='\0';
    for(size_t i=0;i<count;i++) { char part[8]; snprintf(part,sizeof(part),"%s%u",i?",":"",ids[i]); strncat(public_status.resource_ids,part,sizeof(public_status.resource_ids)-strlen(public_status.resource_ids)-1); }
    portEXIT_CRITICAL(&status_lock);
    if(xQueueSend(command_queue,&command,0)!=pdPASS) {
        finish_resource_state("error","QUEUE_FULL"); command_release(command); return ESP_ERR_TIMEOUT;
    }
    return ESP_OK;
}

esp_err_t music_player_prepare_sparse_resources(const char *music_id,
                                                const uint16_t *resource_ids,
                                                size_t resource_count,
                                                uint16_t *sample_ids,
                                                size_t sample_count,
                                                uint32_t sample_crc32,
                                                uint8_t plan_flags)
{
    if(command_queue==NULL || music_id==NULL || !music_id[0] || (!resource_ids && resource_count) ||
       (!sample_ids && sample_count) || resource_count>MUSIC_PLAYER_RESOURCE_IDS_MAX ||
       sample_count>MUSIC_PLAYER_SAMPLE_COUNT_MAX || plan_flags>3U) return ESP_ERR_INVALID_ARG;
    for(size_t i=0;i<resource_count;i++)
        if(resource_ids==NULL || resource_ids[i]>159U || (i && resource_ids[i]<=resource_ids[i-1])) return ESP_ERR_INVALID_ARG;
    uint32_t crc=0; uint8_t le[2];
    for(size_t i=0;i<sample_count;i++) {
        if(sample_ids[i]>MUSIC_PLAYER_SAMPLE_ID_MAX || (i && sample_ids[i]<=sample_ids[i-1])) return ESP_ERR_INVALID_ARG;
        le[0]=(uint8_t)sample_ids[i]; le[1]=(uint8_t)(sample_ids[i]>>8);
        crc=esp_crc32_le(crc,le,sizeof(le));
    }
    if(crc!=sample_crc32) return ESP_ERR_INVALID_ARG;
    music_player_status_t snapshot;
    portENTER_CRITICAL(&status_lock); snapshot=public_status; portEXIT_CRITICAL(&status_lock);
    if(strcmp(snapshot.music_id,music_id) || !strcmp(snapshot.resources_state,"preparing") ||
       snapshot.state==MUSIC_PLAYER_PLAYING || snapshot.state==MUSIC_PLAYER_PAUSED || snapshot.capture_active)
        return ESP_ERR_INVALID_STATE;
    player_command_t *command=new_command(CMD_PREPARE_RESOURCES,music_id);
    if(!command) return ESP_ERR_NO_MEM;
    command->catalog_id=MUSIC_PLAYER_CATALOG_SPARSE; command->resource_count=resource_count;
    if(resource_count) memcpy(command->resource_ids,resource_ids,resource_count*sizeof(uint16_t));
    command->sample_ids=heap_caps_malloc(sample_count*sizeof(uint16_t),MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(sample_count && !command->sample_ids) { command_release(command); return ESP_ERR_NO_MEM; }
    if(sample_count) memcpy(command->sample_ids,sample_ids,sample_count*sizeof(uint16_t));
    command->sample_count=sample_count; command->sample_crc32=sample_crc32; command->plan_flags=plan_flags;
    command->phase=0; command->refs=1; command->done=NULL;
    portENTER_CRITICAL(&status_lock);
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"%s",music_id);
    public_status.resources_catalog_id=MUSIC_PLAYER_CATALOG_SPARSE;
    public_status.sample_count=(uint32_t)sample_count; public_status.sample_crc32=sample_crc32; public_status.plan_flags=plan_flags;
    public_status.resources_error[0]='\0'; public_status.resource_ids[0]='\0';
    for(size_t i=0;i<resource_count;i++) { char part[8]; snprintf(part,sizeof(part),"%s%u",i?",":"",resource_ids[i]); strncat(public_status.resource_ids,part,sizeof(public_status.resource_ids)-strlen(public_status.resource_ids)-1); }
    portEXIT_CRITICAL(&status_lock);
    if(xQueueSend(command_queue,&command,0)!=pdPASS) { finish_resource_state("error","QUEUE_FULL"); command_release(command); return ESP_ERR_TIMEOUT; }
    return ESP_OK;
}

esp_err_t music_player_set_live_ch15(const uint16_t *resource_ids, size_t resource_count,
                                     uint16_t *sample_ids, size_t sample_count, uint32_t sample_crc32,
                                     uint8_t plan_flags, uint8_t bank_msb, uint8_t bank_lsb, uint8_t program)
{
    /* Only automatic velocity layers (flag 2) apply to a live timbre; no GM kit. */
    if(plan_flags & ~2U) return ESP_ERR_INVALID_ARG;
    if(command_queue==NULL || resource_ids==NULL || !resource_count || resource_count>MUSIC_PLAYER_RESOURCE_IDS_MAX ||
       (!sample_ids && sample_count) || sample_count>MUSIC_PLAYER_SAMPLE_COUNT_MAX ||
       bank_msb>127U || bank_lsb>127U || program>127U) return ESP_ERR_INVALID_ARG;
    uint32_t crc=0; uint8_t le[2];
    for(size_t i=0;i<resource_count;i++)
        if(resource_ids[i]>=SAMPLE_V4_RESOURCE_ROWS || (i && resource_ids[i]<=resource_ids[i-1]) ||
           sample_v4_resources[resource_ids[i]].kind!=0U) return ESP_ERR_INVALID_ARG;
    for(size_t i=0;i<sample_count;i++) {
        uint16_t id=sample_ids[i]; bool member=false;
        if(id>MUSIC_PLAYER_SAMPLE_ID_MAX || (i && id<=sample_ids[i-1]) || !sample_v4_id_exists(id) ||
           sample_v4_id_is_resident(id)) return ESP_ERR_INVALID_ARG;
        for(size_t j=0;j<resource_count && !member;j++) {
            const sample_v4_resource_t *r=&sample_v4_resources[resource_ids[j]];
            member=id>=r->first && id<(uint32_t)r->first+r->count;
        }
        if(!member) return ESP_ERR_INVALID_ARG;
        le[0]=(uint8_t)id; le[1]=(uint8_t)(id>>8); crc=esp_crc32_le(crc,le,sizeof(le));
    }
    if(crc!=sample_crc32) return ESP_ERR_INVALID_ARG;
    music_player_status_t snapshot;
    portENTER_CRITICAL(&status_lock); snapshot=public_status; portEXIT_CRITICAL(&status_lock);
    if(!strcmp(snapshot.resources_state,"preparing") || snapshot.state==MUSIC_PLAYER_PLAYING ||
       snapshot.state==MUSIC_PLAYER_PAUSED || snapshot.capture_active) return ESP_ERR_INVALID_STATE;
    player_command_t *command=new_command(CMD_LIVE_CH15,NULL);
    if(!command) return ESP_ERR_NO_MEM;
    command->resource_count=resource_count;
    memcpy(command->resource_ids,resource_ids,resource_count*sizeof(uint16_t));
    command->sample_ids=heap_caps_malloc(sample_count?sample_count*sizeof(uint16_t):1U,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(!command->sample_ids) { command_release(command); return ESP_ERR_NO_MEM; }
    if(sample_count) memcpy(command->sample_ids,sample_ids,sample_count*sizeof(uint16_t));
    command->sample_count=sample_count; command->sample_crc32=sample_crc32; command->plan_flags=plan_flags;
    command->live_bank_msb=bank_msb; command->live_bank_lsb=bank_lsb; command->live_program=program;
    command->phase=0; command->refs=1; command->done=NULL;
    portENTER_CRITICAL(&status_lock);
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"%s",LIVE_CH15_MUSIC_ID);
    public_status.resources_catalog_id=MUSIC_PLAYER_CATALOG_SPARSE;
    public_status.sample_count=(uint32_t)sample_count; public_status.sample_crc32=sample_crc32; public_status.plan_flags=plan_flags;
    public_status.resources_error[0]='\0'; public_status.resource_ids[0]='\0';
    for(size_t i=0;i<resource_count;i++) { char part[8]; snprintf(part,sizeof(part),"%s%u",i?",":"",resource_ids[i]); strncat(public_status.resource_ids,part,sizeof(public_status.resource_ids)-strlen(public_status.resource_ids)-1); }
    portEXIT_CRITICAL(&status_lock);
    if(xQueueSend(command_queue,&command,0)!=pdPASS) { finish_resource_state("error","QUEUE_FULL"); command_release(command); return ESP_ERR_TIMEOUT; }
    return ESP_OK;
}

esp_err_t music_player_get_status(music_player_status_t *status)
{
    if (status == NULL) return ESP_ERR_INVALID_ARG;
    portENTER_CRITICAL(&status_lock);
    *status = public_status;
    portEXIT_CRITICAL(&status_lock);
    if (status->state == MUSIC_PLAYER_PLAYING) {
        status->position_us = current_position();
    }
    return ESP_OK;
}

const char *music_player_state_name(music_player_state_t state)
{
    switch (state) {
    case MUSIC_PLAYER_READY: return "ready";
    case MUSIC_PLAYER_PLAYING: return "playing";
    case MUSIC_PLAYER_PAUSED: return "paused";
    case MUSIC_PLAYER_COMPLETED: return "completed";
    case MUSIC_PLAYER_ERROR: return "error";
    case MUSIC_PLAYER_EMPTY:
    default: return "empty";
    }
}
