#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_heap_caps.h"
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

uint32_t esp_crc32_le(uint32_t crc, const uint8_t *data, uint32_t length)
{
    crc=~crc;
    for(uint32_t i=0;i<length;i++) {
        crc^=data[i];
        for(uint8_t bit=0;bit<8;bit++) crc=(crc>>1)^((crc&1U)?0xedb88320U:0U);
    }
    return ~crc;
}

/* Include the production translation unit to exercise its real private owner
 * request path and state-restoration code. Only platform boundaries are mocked. */
#define static
#include "../main/music_player.c"
#undef static
#include "resource_prepare_v2_vectors_generated.h"

#define MAX_UART_MESSAGES 10000
typedef struct {
    uint8_t bytes[512];
    size_t length;
} uart_record_t;

static uart_record_t uart_records[MAX_UART_MESSAGES];
static size_t uart_record_count;
static size_t fail_uart_at = (size_t)-1;
static music_event_t host_events[8];
static uint32_t host_event_count;
static uint32_t host_random_seed=0x1234567;
static void *tracked_heap_free;
static unsigned tracked_heap_free_count;
static int64_t host_time_us;
static uint8_t host_rx[128]; static size_t host_rx_size,host_rx_offset;
static size_t host_capture_start_uart_count;
static int host_capture_starts;
uint32_t esp_random(void) { return host_random_seed++; }
void vTaskDelay(TickType_t ticks) { host_time_us += (int64_t)ticks * 1000; }
esp_err_t fpga_uart_receive(uint8_t *data, size_t capacity, size_t *received, uint32_t timeout_ms)
{ (void)timeout_ms; *received=0; if(host_rx_offset>=host_rx_size) return ESP_ERR_TIMEOUT; size_t n=host_rx_size-host_rx_offset; if(n>capacity)n=capacity; memcpy(data,host_rx+host_rx_offset,n); host_rx_offset+=n; *received=n; return ESP_OK; }

static void enqueue_ack(const uint8_t *request,size_t length,uint8_t state)
{
    size_t n=0; unsigned sum=0;
    host_rx[n++]=0xf0; host_rx[n++]=0x7d; host_rx[n++]=0x46; host_rx[n++]=0x50;
    host_rx[n++]=1; host_rx[n++]=0x41;
    memcpy(host_rx+n,request+6,6); n+=6;
    host_rx[n++]=state; host_rx[n++]=request[12];
    memcpy(host_rx+n,request+13,request[12]*2); n+=request[12]*2;
    for(size_t i=1;i<n;i++)sum+=host_rx[i]; host_rx[n++]=(uint8_t)((128-(sum&127))&127); host_rx[n++]=0xf7;
    host_rx_size=n;host_rx_offset=0;(void)length;
}

static esp_err_t host_record_start(char *id,size_t capacity,void *context)
{ (void)context; if(capacity<5)return ESP_ERR_INVALID_SIZE; memcpy(id,"rec1",5); host_capture_start_uart_count=uart_record_count; ++host_capture_starts; return ESP_OK; }

static void reset_uart(void)
{
    uart_record_count = 0;
    fail_uart_at = (size_t)-1;
    host_rx_size=host_rx_offset=0;
}

static int expect(int condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        return 0;
    }
    return 1;
}

static int test_resource_protocol_golden_vectors(void)
{
    const uint16_t ids[]={0,2,12}; uint8_t frame[80];
    const uint8_t expected[]={0xf0,0x7d,0x46,0x50,1,1,0x67,0x0a,0x0d,0x09,1,0,3,0,0,2,0,12,0,0x52,0xf7};
    size_t n=resource_frame(1,0x1234567,1,ids,3,frame);
    if(!expect(n==sizeof(expected)&&memcmp(frame,expected,n)==0,"resource PREPARE matches frozen golden vector")) return 0;
    const uint8_t reply[]={0xf0,0x7d,0x46,0x50,1,0x41,0x67,0x0a,0x0d,0x09,1,0,0,3,0,0,2,0,12,0,0x12,0xf7};
    resource_nonce=0x1234567; resource_count_current=3; memcpy(resource_ids_current,ids,sizeof(ids));
    public_status.resources_catalog_id=1; memcpy(resource_reply,ids,sizeof(ids));
    if(!expect(resource_reply_matches(reply,sizeof(reply),0),"resource READY response matches golden vector")) return 0;
    uint8_t altered[sizeof(reply)]; memcpy(altered,reply,sizeof(reply)); altered[6]^=1;
    if(!expect(!resource_reply_matches(altered,sizeof(altered),0),"wrong resource nonce is rejected")) return 0;
    memcpy(altered,reply,sizeof(reply)); altered[20]^=1;
    if(!expect(!resource_reply_matches(altered,sizeof(altered),0),"corrupt resource checksum is rejected")) return 0;
    memcpy(altered,reply,sizeof(reply)); altered[20]^=0x80;
    if(!expect(!resource_reply_matches(altered,sizeof(altered),0),"checksum with illegal high bit is rejected")) return 0;
    n=resource_frame(2,0x1234567,1,NULL,0,frame);
    if(!expect(n==15 && frame[5]==2 && frame[12]==0 && frame[13]==0x62 && frame[14]==0xf7,
               "empty resource QUERY matches frozen vector")) return 0;
    host_rx[0]=0xf0;host_rx[1]=0x7d;memcpy(host_rx+2,reply,sizeof(reply));
    host_rx_size=sizeof(reply)+2;host_rx_offset=0;resource_waiting=true;resource_query_waiting=true;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    poll_resource_uart();
    if(!expect(!resource_waiting && !strcmp(public_status.resources_state,"ready"),
               "RX parser resynchronizes from a partial prefix at a new SysEx start")) return 0;
    host_random_seed=77;last_resource_nonce=77;
    uint32_t a=new_resource_nonce();host_random_seed=77;uint32_t b=new_resource_nonce();
    return expect(a!=b,"repeated random nonce cannot reuse the previous token");
}

static size_t make_v2_reply(const uint8_t *request,size_t request_size,uint8_t state,uint8_t *reply)
{
    size_t prefix=request_size-2U;
    memcpy(reply,request,prefix); reply[5]=(uint8_t)(request[5]|0x40U); reply[prefix]=state;
    unsigned sum=0; for(size_t i=1;i<=prefix;i++) sum+=reply[i];
    reply[prefix+1U]=(uint8_t)((128U-(sum&0x7fU))&0x7fU); reply[prefix+2U]=0xf7;
    return prefix+3U;
}

static const test_resource_vector_t *find_resource_vector(const char *name)
{
    for(size_t i=0;i<sizeof(test_resource_vectors)/sizeof(test_resource_vectors[0]);i++)
        if(!strcmp(test_resource_vectors[i].name,name)) return &test_resource_vectors[i];
    return NULL;
}
static int matches_resource_vector(const char *name,const uint8_t *bytes,size_t length)
{
    const test_resource_vector_t *v=find_resource_vector(name);
    return v && length==v->length && memcmp(bytes,v->bytes,length)==0;
}

static int catalog4_check_auto_layer(uint8_t layer_id)
{
    const sample_v4_resource_t *layer=&sample_v4_resources[layer_id];
    if(!layer->has_layer || !layer->auto_enabled || layer->layer_of>=SAMPLE_V4_RESOURCE_ROWS) return 0;
    uint8_t base_id=layer->layer_of;
    const sample_v4_resource_t *base=&sample_v4_resources[base_id];
    uint8_t channel=(base->program==0U && base->bank_msb==0U && base->bank_lsb==0U)?2U:3U;
    uint8_t note=0; uint16_t ids[2]; size_t id_count=0; bool found_note=false;
    uint8_t low=layer->low>base->low?layer->low:base->low;
    uint8_t high=layer->high<base->high?layer->high:base->high;
    for(unsigned n=low;n<=high;n++) {
        if(sample_v4_ids_for_note(layer_id,(uint8_t)n,layer->velocity_min,2U,ids,&id_count) &&
           sample_v4_ids_for_note(base_id,(uint8_t)n,81U,2U,(uint16_t[2]){0},&(size_t){0})) {
            note=(uint8_t)n; found_note=true; break;
        }
    }
    if(!found_note || id_count==0U || id_count>2U) return 0;
    uint8_t program_event[]={ (uint8_t)(0xc0U|channel), base->program };
    uint8_t weak_velocity=layer->velocity_min;
    uint8_t strong_velocity=(layer->velocity_max<127U)?(uint8_t)(layer->velocity_max+1U):127U;
    if(strong_velocity<=layer->velocity_max) return 0;
    uint8_t note_event[]={ (uint8_t)(0x90U|channel), note, weak_velocity };
    host_events[0]=(music_event_t){.length=2,.message=program_event};
    host_events[1]=(music_event_t){.length=3,.message=note_event}; host_event_count=2; song.event_count=2;
    uint8_t le[4]; uint32_t crc=0;
    for(size_t k=0;k<id_count;k++) { le[k*2]=(uint8_t)ids[k]; le[k*2+1]=(uint8_t)(ids[k]>>8); crc=esp_crc32_le(crc,&le[k*2],2); }
    player_command_t command={.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,
        .resource_ids={layer_id},.sample_ids=ids,.sample_count=id_count,.sample_crc32=crc,.plan_flags=2};
    if(!sample_v4_plan_covers_song(&command)) return 0;

    /* A weak note must reject the base plan when the manifest maps it to this layer. */
    note_event[2]=50U;
    command.resource_ids[0]=base_id;
    uint16_t base_samples[2]; size_t base_count=0;
    if(!sample_v4_ids_for_note(base_id,note,weak_velocity,2U,base_samples,&base_count)) return 0;
    uint8_t base_le[4]; crc=0;
    for(size_t k=0;k<base_count;k++) { base_le[k*2]=(uint8_t)base_samples[k]; base_le[k*2+1]=(uint8_t)(base_samples[k]>>8); crc=esp_crc32_le(crc,&base_le[k*2],2); }
    command.sample_ids=base_samples; command.sample_count=base_count; command.sample_crc32=crc;
    if(sample_v4_plan_covers_song(&command)) return 0;

    /* A strong note stays on the base and accepts a base-only plan. */
    note_event[2]=strong_velocity;
    if(!sample_v4_ids_for_note(base_id,note,strong_velocity,2U,base_samples,&base_count)) return 0;
    crc=0; for(size_t k=0;k<base_count;k++) { base_le[k*2]=(uint8_t)base_samples[k]; base_le[k*2+1]=(uint8_t)(base_samples[k]>>8); crc=esp_crc32_le(crc,&base_le[k*2],2); }
    command.sample_ids=base_samples; command.sample_count=base_count; command.sample_crc32=crc;
    return sample_v4_plan_covers_song(&command);
}

static int test_catalog4_wire_and_sparse_coverage(void)
{
    size_t auto_layer_count=0;
    for(size_t rid=0;rid<SAMPLE_V4_RESOURCE_ROWS;rid++) if(sample_v4_resources[rid].auto_enabled) {
        auto_layer_count++;
        /* The piano soft layer is boot resident on the 138K; covered below. */
        if(rid==SAMPLE_V4_PIANO_SOFT_RESOURCE) continue;
        int layer_ok=catalog4_check_auto_layer((uint8_t)rid);
        if(!layer_ok) fprintf(stderr,"catalog4 auto-layer case failed: resource=%zu base=%u velocity=%u..%u\n",rid,sample_v4_resources[rid].layer_of,sample_v4_resources[rid].velocity_min,sample_v4_resources[rid].velocity_max);
        if(!expect(layer_ok,
                   "catalog4 manifest auto layer passes weak selection and strong base coverage")) return 0;
    }
    if(!expect(auto_layer_count==10U,"catalog4 frozen manifest exposes all ten automatic velocity layers")) return 0;
    {
        /* CH3 piano (both layers) and CH16 bank-127 pads 42/43 are 138K boot residents:
         * a piano + pad song needs no sample IDs, and listing them is rejected. */
        static const uint8_t soft_piano[]={0x92,60,40},loud_piano[]={0x92,64,110};
        static const uint8_t pad_bank[]={0xbf,0,127},pad_wood[]={0x9f,42,30},pad_taiko[]={0x9f,43,127};
        host_events[0]=(music_event_t){.length=3,.message=soft_piano};
        host_events[1]=(music_event_t){.length=3,.message=loud_piano};
        host_events[2]=(music_event_t){.length=3,.message=pad_bank};
        host_events[3]=(music_event_t){.length=3,.message=pad_wood};
        host_events[4]=(music_event_t){.length=3,.message=pad_taiko}; host_event_count=5; song.event_count=5;
        player_command_t resident_plan={.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=2,
            .resource_ids={0,SAMPLE_V4_PIANO_SOFT_RESOURCE},.sample_ids=NULL,.sample_count=0,.sample_crc32=0,.plan_flags=2};
        if(!expect(sample_v4_plan_covers_song(&resident_plan),
                   "catalog4 piano layers and CH16 pads 42/43 need no plan samples")) return 0;
        uint16_t piano_id[]={13}; uint8_t le[2]={13,0};
        resident_plan.sample_ids=piano_id; resident_plan.sample_count=1; resident_plan.sample_crc32=esp_crc32_le(0,le,2);
        if(!expect(!sample_v4_plan_covers_song(&resident_plan),"catalog4 plan rejects a boot-resident piano sample")) return 0;
        uint16_t pad_id[]={SAMPLE_V4_WOODBLOCK_C4}; le[0]=(uint8_t)SAMPLE_V4_WOODBLOCK_C4; le[1]=(uint8_t)(SAMPLE_V4_WOODBLOCK_C4>>8);
        resident_plan.sample_ids=pad_id; resident_plan.sample_crc32=esp_crc32_le(0,le,2);
        if(!expect(!sample_v4_plan_covers_song(&resident_plan),"catalog4 plan rejects the boot-resident Woodblock pad")) return 0;
        /* Bank 0 keys 42/43 are the GM kit during a song and need resource 131 + GM flag. */
        static const uint8_t gm_bank[]={0xbf,0,0};
        host_events[2]=(music_event_t){.length=3,.message=gm_bank};
        resident_plan.sample_ids=NULL; resident_plan.sample_count=0; resident_plan.sample_crc32=0;
        if(!expect(!sample_v4_plan_covers_song(&resident_plan),"catalog4 GM-bank 42/43 need the GM kit resource")) return 0;
        resident_plan.resource_ids[2]=131; resident_plan.resource_count=3; resident_plan.plan_flags=3;
        if(!expect(sample_v4_plan_covers_song(&resident_plan),"catalog4 GM-bank 42/43 accepted with resident GM kit")) return 0;
    }
    uint16_t nearest_id[2]; size_t nearest_count=0;
    if(!expect(sample_v4_ids_for_note(142U,25U,20U,2U,nearest_id,&nearest_count) && nearest_count==1U && nearest_id[0]==7975U,
               "catalog4 Harp soft root tie at MIDI 25 selects the lower root 24")) return 0;
    if(!expect(sample_v4_ids_for_note(142U,27U,20U,2U,nearest_id,&nearest_count) && nearest_id[0]==7976U,
               "catalog4 Harp soft nearest mapping selects root 26 for MIDI 27")) return 0;
    if(!expect(!sample_v4_ids_for_note(142U,22U,20U,2U,nearest_id,&nearest_count),
               "catalog4 Harp soft mapping rejects notes beyond one semitone from a root")) return 0;
    if(!expect(sample_v4_ids_for_note(143U,22U,20U,2U,nearest_id,&nearest_count) && nearest_id[0]==8022U,
               "catalog4 steel guitar MIDI 22 selects root 21")) return 0;
    if(!expect(sample_v4_ids_for_note(143U,23U,20U,2U,nearest_id,&nearest_count) && nearest_id[0]==8023U,
               "catalog4 regular nearest-root layer applies one-semitone shift without an explicit root table")) return 0;
    static const uint8_t weak_harp_program[]={0xc3,46};
    static const uint8_t weak_harp_note[]={0x93,25,1};
    host_events[0]=(music_event_t){.length=2,.message=weak_harp_program};
    host_events[1]=(music_event_t){.length=3,.message=weak_harp_note}; host_event_count=2; song.event_count=2;
    uint16_t weak_harp_sample[]={7975};
    player_command_t weak_harp_plan={.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={142},
        .sample_ids=weak_harp_sample,.sample_count=1,.sample_crc32=0x1614ad6fU,.plan_flags=2};
    if(!expect(sample_v4_plan_covers_song(&weak_harp_plan),
               "catalog4 accepts MIDI 25 weak Harp plan using lower tied root sample 7975")) return 0;
    weak_harp_sample[0]=7976; weak_harp_plan.sample_crc32=0x918cb1a0U;
    if(!expect(!sample_v4_plan_covers_song(&weak_harp_plan),
               "catalog4 rejects the upper tied root when lower root wins the pitch-shift tie")) return 0;

    uint8_t frame[240],reply[240];
    uint8_t le_one[]={1,0};
    if(!expect(esp_crc32_le(0,le_one,sizeof(le_one))==0x58c223beU,"catalog4 CRC uses IEEE/zlib CRC32 over little-endian uint16 IDs")) return 0;
    resource_nonce=0x1234567; sample_crc_current=0xf505e0c3U; sample_count_current=2; plan_flags_current=0;
    resource_ids_current[0]=0; resource_count_current=1; resource_v2_command=1; resource_v2_sequence=0;
    size_t n=resource_v2_frame(1,0,resource_ids_current,1,frame);
    if(!expect(matches_resource_vector("begin",frame,n),"ESP BEGIN bytes match parent frozen catalog4 golden vector")) return 0;
    if(!expect(n==27 && frame[4]==2 && frame[5]==1 && frame[12]==0 && frame[13]==0 && frame[14]==0 &&
               frame[15]==2 && frame[17]==0x43 && frame[18]==0x41 && frame[19]==0x17 && frame[20]==0x28 && frame[21]==0x0f && frame[22]==1,
               "catalog4 BEGIN serializes nonce, resource IDs, count, CRC, flags and sequence")) return 0;
    size_t rn=make_v2_reply(frame,n,0,reply);
    if(!expect(matches_resource_vector("begin_state0",reply,rn),"ESP BEGIN ACK bytes match parent frozen catalog4 golden vector")) return 0;
    if(!expect(resource_v2_reply_matches(reply,rn,0),"catalog4 ACK requires exact command, nonce, sequence, header, count and IDs")) return 0;
    reply[12]^=1;
    if(!expect(!resource_v2_reply_matches(reply,rn,0),"catalog4 rejects an ACK for a different sequence")) return 0;
    reply[12]^=1; reply[17]^=1;
    if(!expect(!resource_v2_reply_matches(reply,rn,0),"catalog4 rejects an ACK with different plan CRC")) return 0;

    static uint16_t golden_samples[]={0,30};
    sample_ids_current=golden_samples; sample_count_current=2; sample_crc_current=0xf505e0c3U; plan_flags_current=0;
    n=resource_v2_frame(2,1,golden_samples,2,frame);
    if(!expect(matches_resource_vector("keys",frame,n),"ESP sample chunk matches parent frozen CRC32LE golden vector")) return 0;
    resource_v2_command=2; resource_v2_sequence=1; resource_chunk_offset=0;
    rn=make_v2_reply(frame,n,0,reply);
    if(!expect(matches_resource_vector("keys_state0",reply,rn) && resource_v2_reply_matches(reply,rn,0),
               "ESP sample chunk ACK matches parent golden vector and exact matcher")) return 0;
    n=resource_v2_frame(3,2,resource_ids_current,1,frame);
    if(!expect(matches_resource_vector("commit",frame,n),"ESP COMMIT matches parent frozen golden vector")) return 0;
    resource_v2_command=3; resource_v2_sequence=2;
    rn=make_v2_reply(frame,n,1,reply);
    if(!expect(matches_resource_vector("commit_state1",reply,rn) && resource_v2_reply_matches(reply,rn,1),
               "ESP BUSY COMMIT ACK matches parent frozen golden vector")) return 0;
    rn=make_v2_reply(frame,n,0,reply);
    if(!expect(matches_resource_vector("commit_state0",reply,rn) && resource_v2_reply_matches(reply,rn,0),
               "ESP READY COMMIT ACK matches parent frozen golden vector")) return 0;
    n=resource_v2_frame(4,0,resource_ids_current,1,frame);
    if(!expect(matches_resource_vector("query",frame,n),"ESP cached QUERY matches parent frozen golden vector")) return 0;
    resource_v2_command=4; resource_v2_sequence=0;
    rn=make_v2_reply(frame,n,0,reply);
    if(!expect(matches_resource_vector("query_state0",reply,rn) && resource_v2_reply_matches(reply,rn,0),
               "ESP cached QUERY ACK matches parent frozen golden vector")) return 0;

    uint16_t full_ids[96]; uint8_t full_le[192];
    for(size_t i=0;i<96;i++) { full_ids[i]=(uint16_t)i; full_le[2*i]=(uint8_t)i; full_le[2*i+1]=0; }
    sample_count_current=96; sample_crc_current=esp_crc32_le(0,full_le,sizeof(full_le));
    resource_chunk_offset=0; resource_v2_command=2; resource_v2_sequence=1;
    n=resource_v2_frame(2,1,full_ids,96,frame);
    if(!expect(matches_resource_vector("maximum_keys_payload_decode_only",frame,n),
               "ESP maximum 96-ID chunk bytes match parent golden payload vector")) return 0;
    sample_ids_current=NULL; sample_count_current=0; resource_v2_command=0;

    sample_v4_resource_t mock_layers[4]={0}; uint8_t selected_layer=255;
    mock_layers[1]=(sample_v4_resource_t){.bank_msb=0,.bank_lsb=0,.program=40,.kind=0};
    mock_layers[2]=(sample_v4_resource_t){.bank_msb=0,.bank_lsb=0,.program=40,.kind=0,.layer_of=1,.has_layer=1,.is_layer_only=1,.velocity_min=1,.velocity_max=42,.auto_enabled=1};
    mock_layers[3]=(sample_v4_resource_t){.bank_msb=0,.bank_lsb=0,.program=40,.kind=0,.layer_of=1,.has_layer=1,.is_layer_only=1,.velocity_min=43,.velocity_max=80,.auto_enabled=1};
    if(!expect(sample_v4_layer_for_in(mock_layers,4,1,42,&selected_layer) && selected_layer==2,
               "catalog4 metadata selects the exact lower velocity range boundary")) return 0;
    if(!expect(sample_v4_layer_for_in(mock_layers,4,1,43,&selected_layer) && selected_layer==3,
               "catalog4 metadata selects the next non-overlapping velocity range")) return 0;
    if(!expect(!sample_v4_layer_for_in(mock_layers,4,1,81,&selected_layer),
               "catalog4 leaves velocities outside manifested ranges on the base resource")) return 0;
    mock_layers[2].bank_msb=1; mock_layers[3].velocity_min=43; mock_layers[3].velocity_max=80;
    if(!expect(sample_v4_layer_for_in(mock_layers,4,1,30,&selected_layer) && selected_layer==2,
               "catalog4 auto layer association follows metadata across bank descriptors")) return 0;
    mock_layers[2].bank_msb=0; mock_layers[3].velocity_min=30;
    if(!expect(!sample_v4_layer_for_in(mock_layers,4,1,35,&selected_layer),
               "catalog4 rejects ambiguous overlapping layer metadata")) return 0;

    static const uint8_t piano_note[]={0x92,21,100};
    host_events[0]=(music_event_t){.length=3,.message=piano_note}; host_event_count=1; song.event_count=1;
    /* Piano anchors are 138K boot residents now: no sample IDs, and listing them is rejected. */
    uint16_t piano_samples[]={0,30};
    player_command_t command={.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={0},
        .sample_ids=NULL,.sample_count=0,.sample_crc32=0};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 piano note needs no plan samples (boot resident)")) return 0;
    command.sample_ids=piano_samples; command.sample_count=2; command.sample_crc32=0xf505e0c3U;
    if(!expect(!sample_v4_plan_covers_song(&command),"catalog4 rejects resident piano pedal samples in a plan")) return 0;

    static const uint8_t hang_bank[]={0xb3,0,1};
    static const uint8_t hang_program[]={0xc3,114};
    static uint8_t hang_note[]={0x93,57,90};
    host_events[0]=(music_event_t){.length=3,.message=hang_bank};
    host_events[1]=(music_event_t){.length=2,.message=hang_program};
    host_events[2]=(music_event_t){.length=3,.message=hang_note}; host_event_count=3; song.event_count=3;
    uint16_t hang_sample[]={7415};
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={129},
        .sample_ids=hang_sample,.sample_count=1,.sample_crc32=0x0e2539caU};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 accepts a manifested Hang note at an exact recorded D-minor key")) return 0;
    hang_note[1]=58;
    if(!expect(!sample_v4_plan_covers_song(&command),"catalog4 refuses to transpose a missing Hang key")) return 0;
    hang_note[1]=57;
    command.sample_crc32^=1;
    if(!expect(!sample_v4_plan_covers_song(&command),"catalog4 rejects stale sample-list CRC before UART transfer")) return 0;

    static const uint8_t soft_bank[]={0xb3,0,1};
    static const uint8_t soft_program[]={0xc3,40};
    static const uint8_t soft_note[]={0x93,55,50};
    host_events[0]=(music_event_t){.length=3,.message=soft_bank};
    host_events[1]=(music_event_t){.length=2,.message=soft_program};
    host_events[2]=(music_event_t){.length=3,.message=soft_note}; host_event_count=3; song.event_count=3;
    uint16_t soft_sample[]={7519};
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={132},
        .sample_ids=soft_sample,.sample_count=1,.sample_crc32=0x1ffc3fbdU,.plan_flags=0};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 resolves bank1 PC40 directly to its explicit soft resource without auto-layer flag")) return 0;
    command.plan_flags=2;
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 keeps explicitly selected bank1 PC40 unchanged when automatic layers are enabled")) return 0;

    static const uint8_t glass_bank[]={0xb3,0,1};
    static const uint8_t glass_program[]={0xc3,112};
    static const uint8_t glass_note[]={0x93,70,90};
    host_events[0]=(music_event_t){.length=3,.message=glass_bank};
    host_events[1]=(music_event_t){.length=2,.message=glass_program};
    host_events[2]=(music_event_t){.length=3,.message=glass_note}; host_event_count=3; song.event_count=3;
    uint16_t glass_sample[]={7598};
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={134},
        .sample_ids=glass_sample,.sample_count=1,.sample_crc32=0x125bef41U};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 resolves generated bank1 PC112 Glass descriptor")) return 0;

    static const uint8_t world_program[]={0xc3,115};
    static const uint8_t world_note[]={0x93,48,90};
    host_events[1]=(music_event_t){.length=2,.message=world_program};
    host_events[2]=(music_event_t){.length=3,.message=world_note}; host_event_count=3; song.event_count=3;
    uint16_t world_sample[]={7619};
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={135},
        .sample_ids=world_sample,.sample_count=1,.sample_crc32=0xc208faabU};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 resolves generated bank1 PC115 descriptor")) return 0;

    static const uint8_t uke_bank[]={0xb3,0,1};
    static const uint8_t uke_program[]={0xc3,24};
    static uint8_t uke_note[]={0x93,47,90};
    host_events[0]=(music_event_t){.length=3,.message=uke_bank};
    host_events[1]=(music_event_t){.length=2,.message=uke_program};
    host_events[2]=(music_event_t){.length=3,.message=uke_note}; host_event_count=3; song.event_count=3;
    uint16_t uke_sample[]={7400};
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={128},
        .sample_ids=uke_sample,.sample_count=1,.sample_crc32=0xc37f3754U};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 maps Ukulele body articulation key 47 to its zoned sample")) return 0;
    uke_note[1]=59; uke_sample[0]=7402; command.sample_crc32=0xf14955d6U;
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 maps Ukulele pitched key 59 using the source SFZ zone")) return 0;
    uke_note[1]=49;
    if(!expect(!sample_v4_plan_covers_song(&command),"catalog4 does not extend body taps into the unsupported Ukulele key gap")) return 0;

    static const uint8_t kit_bank[]={0xbf,0,0};
    static const uint8_t kit_note[]={0x9f,35,100};
    host_events[0]=(music_event_t){.length=3,.message=kit_bank};
    host_events[1]=(music_event_t){.length=3,.message=kit_note}; host_event_count=2; song.event_count=2;
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={131},
        .sample_ids=NULL,.sample_count=0,.sample_crc32=0,.plan_flags=1};
    if(!expect(sample_v4_plan_covers_song(&command),"catalog4 accepts an empty sample list when boot-resident GM kit 131 covers CH16 hits")) return 0;
    command.plan_flags=0;
    if(!expect(!sample_v4_plan_covers_song(&command),"catalog4 requires the GM kit flag for CH16 bank-zero drum hits")) return 0;
    static const uint8_t legacy_pad_bank[]={0xbf,0,127};
    static const uint8_t legacy_pad_note[]={0x9f,38,90};
    host_events[0]=(music_event_t){.length=3,.message=legacy_pad_bank};
    host_events[1]=(music_event_t){.length=3,.message=legacy_pad_note};
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=0,
        .sample_ids=NULL,.sample_count=0,.sample_crc32=0};
    if(!expect(sample_v4_plan_covers_song(&command),"legacy bank-127 boot pads need no transmitted sample IDs or PCM resources")) return 0;

    static uint16_t chunk_ids[96];
    for(size_t i=0;i<96;i++) chunk_ids[i]=(uint16_t)(i*2U);
    sample_ids_current=chunk_ids; sample_count_current=96; resource_chunk_offset=0;
    sample_crc_current=0x12345678; plan_flags_current=1; resource_v2_command=2; resource_v2_sequence=1;
    n=resource_v2_frame(2,1,chunk_ids,96,frame);
    size_t again=resource_v2_frame(2,1,chunk_ids,96,reply);
    if(!expect(n==217U && n<=240U && again==n && memcmp(frame,reply,n)==0 && frame[22]==96,
               "catalog4 96-ID chunk fits one 240-byte frame and exact retransmission is stable")) return 0;
    rn=make_v2_reply(frame,n,0,reply);
    if(!expect(resource_v2_reply_matches(reply,rn,0),"catalog4 accepts only the exact expected chunk acknowledgement")) return 0;
    uint8_t other_command[240]; memcpy(other_command,frame,n); other_command[5]=3;
    unsigned other_sum=0; for(size_t i=1;i<n-2U;i++) other_sum+=other_command[i];
    other_command[n-2U]=(uint8_t)((128U-(other_sum&0x7fU))&0x7fU);
    rn=make_v2_reply(other_command,n,0,reply);
    if(!expect(!resource_v2_reply_matches(reply,rn,0),"catalog4 rejects an out-of-order COMMIT acknowledgement while awaiting a chunk")) return 0;
    sample_ids_current=NULL; sample_count_current=0; resource_v2_command=0;

    player_command_t *owned=calloc(1,sizeof(*owned)); if(!owned) return 0;
    owned->sample_ids=malloc(8U); if(!owned->sample_ids) { free(owned); return 0; }
    tracked_heap_free=owned->sample_ids; tracked_heap_free_count=0; owned->refs=1;
    command_release(owned);
    if(!expect(tracked_heap_free_count==1U,"queued command cleanup frees an untransferred heap sample plan exactly once")) return 0;
    tracked_heap_free=NULL;
    return 1;
}

static int test_resource_catalog_v2_v3_covers_program_changes(void)
{
    static const uint8_t messages[4][3]={{0xc3,72,0},{0x93,60,100},{0xc3,9,0},{0x93,61,100}};
    host_events[0]=(music_event_t){.length=2,.message=messages[0]};
    host_events[1]=(music_event_t){.length=3,.message=messages[1]};
    host_events[2]=(music_event_t){.length=2,.message=messages[2]};
    host_events[3]=(music_event_t){.length=3,.message=messages[3]};
    host_event_count=4;song.event_count=4;
    player_command_t command={.catalog_id=MUSIC_PLAYER_CATALOG_PCM_EXTENDED,.resource_count=2,
                              .resource_ids={13,16}};
    if(!expect(resource_plan_covers_song(&command),
               "catalog 2 validates every in-song GM program change before note-on")) return 0;
    command.resource_ids[1]=15;
    if(!expect(!resource_plan_covers_song(&command),
               "catalog 2 rejects a plan missing a later program-change timbre")) return 0;
    command.resource_count=1;command.resource_ids[0]=0;
    if(!expect(!resource_plan_covers_song(&command),
               "catalog 2 does not confuse the old channel route with a new GM timbre")) return 0;

    static const uint8_t bad_piano_channel[2]={0xc2,9};
    static const uint8_t bad_piano_note[3]={0x92,60,100};
    host_events[0]=(music_event_t){.length=2,.message=bad_piano_channel};
    host_events[1]=(music_event_t){.length=3,.message=bad_piano_note};
    host_event_count=2;song.event_count=2;
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_PCM_EXTENDED,.resource_count=2,
                               .resource_ids={0,16}};
    if(!expect(!resource_plan_covers_song(&command),
               "catalog 2 rejects non-piano presets on the fixed piano channel")) return 0;

    static const uint8_t choir_program[2]={0xc3,52};
    static const uint8_t choir_note[3]={0x93,60,100};
    host_events[0]=(music_event_t){.length=2,.message=choir_program};
    host_events[1]=(music_event_t){.length=3,.message=choir_note};
    host_event_count=2;song.event_count=2;
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_FULL_GM,.resource_count=1,
                               .resource_ids={62}};
    if(!expect(resource_plan_covers_song(&command),
               "catalog 3 maps the previously missing GM Choir Aahs program")) return 0;
    command.catalog_id=MUSIC_PLAYER_CATALOG_PCM_EXTENDED;
    if(!expect(!resource_plan_covers_song(&command),
               "catalog 2 rejects programs added only in catalog 3")) return 0;
    command.catalog_id=MUSIC_PLAYER_CATALOG_FULL_GM;command.resource_ids[0]=61;
    if(!expect(!resource_plan_covers_song(&command),
               "catalog 3 verifies the exact stable ID for each GM program")) return 0;

    static const uint8_t legacy_program[2]={0xc2,72};
    static const uint8_t legacy_note[3]={0x92,60,100};
    host_events[0]=(music_event_t){.length=2,.message=legacy_program};
    host_events[1]=(music_event_t){.length=3,.message=legacy_note};
    host_event_count=2;song.event_count=2;
    command=(player_command_t){.catalog_id=MUSIC_PLAYER_CATALOG_LEGACY,.resource_count=1,
                               .resource_ids={0}};
    if(!expect(resource_plan_covers_song(&command),
               "catalog 1 preserves the historical channel-to-resource mapping")) return 0;
    command.resource_count=0;
    if(!expect(!resource_plan_covers_song(&command),
               "catalog 1 still rejects an incomplete legacy preload plan")) return 0;
    return 1;
}

static int test_resource_fail_closed_states(void)
{
    song_buffer=(uint8_t *)"song"; song.event_count=0;
    memcpy(public_status.music_id,"res-test",9);
    public_status.state=MUSIC_PLAYER_READY;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"unprepared");
    player_command_t start={.type=CMD_START}; memcpy(start.music_id,"res-test",9);
    reset_uart();
    if(!expect(process_request(&start)==ESP_ERR_INVALID_STATE && uart_record_count==0,
               "play is rejected before a resource plan is ready")) return 0;

    resource_count_current=0; resource_nonce=0x1234567; public_status.resources_catalog_id=1;
    resource_request_frame_size=resource_frame(1,resource_nonce,1,NULL,0,resource_request_frame);
    resource_waiting=true; resource_query_waiting=false; resource_saw_busy=false;
    resource_deadline_us=host_time_us+10000000; resource_retry_us=host_time_us;
    reset_uart(); poll_resource_uart();
    if(!expect(uart_record_count==1 && uart_records[0].bytes[5]==1,
               "lost initial PREPARE is retried with the same nonce")) return 0;
    enqueue_ack(resource_request_frame,resource_request_frame_size,1); poll_resource_uart();
    resource_retry_us=host_time_us; poll_resource_uart();
    if(!expect(uart_record_count==2 && uart_records[1].bytes[5]==2 && resource_saw_busy,
               "after BUSY, lost final ACK is recovered by same-token QUERY")) return 0;
    enqueue_ack(resource_request_frame,resource_request_frame_size,0); poll_resource_uart();
    if(!expect(!resource_waiting && !strcmp(public_status.resources_state,"ready"),
               "retry recovery accepts matching terminal READY")) return 0;

    resource_count_current=0; public_status.resources_catalog_id=1;
    resource_nonce=0x1234567; resource_waiting=true; resource_query_waiting=false;
    resource_deadline_us=host_time_us-1;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    poll_resource_uart();
    if(!expect(!strcmp(public_status.resources_state,"error") &&
               !strcmp(public_status.resources_error,"RESOURCE_TIMEOUT"),
               "missing resource ACK times out without READY")) return 0;

    resource_nonce=0x1234567; resource_waiting=true; resource_query_waiting=false;
    resource_deadline_us=host_time_us+1000000;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    /* Build a valid failure response directly from the frozen frame helper. */
    uint8_t response[32]; size_t n=0; unsigned sum=0;
    const uint8_t prefix[]={0xf0,0x7d,0x46,0x50,1,0x41,0x67,0x0a,0x0d,0x09,1,0,4,0};
    memcpy(response,prefix,sizeof(prefix)); n=sizeof(prefix);
    for(size_t i=1;i<n;i++)sum+=response[i]; response[n++]=(128-(sum&127))&127; response[n++]=0xf7;
    memcpy(host_rx,response,n);host_rx_size=n;host_rx_offset=0;
    poll_resource_uart();
    return expect(!strcmp(public_status.resources_state,"error") &&
                  !strcmp(public_status.resources_error,"LOAD_FAILED"),
                  "explicit FPGA load failure does not publish READY");
}

static int test_controls_are_blocked_during_resource_preload(void)
{
    song_buffer=(uint8_t *)"song";
    memcpy(public_status.music_id,"busy-ui",8);
    public_status.state=MUSIC_PLAYER_READY;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"busy-ui");
    public_status.resources_catalog_id=1;
    resource_waiting=true;
    resource_query_waiting=false;
    fm_base_bank[0]=fm_current_bank[0]=0;
    fm_base_program[0]=fm_current_program[0]=10;
    public_status.fm_bank[0]=0; public_status.fm_program[0]=10;
    volume_percent=100; is_muted=false;
    public_status.volume=100; public_status.muted=false;
    reverb_percent=0; public_status.reverb=0;
    player_command_t command={.type=CMD_FM_VOICE,.fm_channel=0,.fm_bank=2,.fm_program=11};
    reset_uart();
    if(!expect(process_request(&command)==ESP_ERR_INVALID_STATE && uart_record_count==0 &&
               fm_base_bank[0]==0 && fm_current_bank[0]==0 && fm_current_program[0]==10 &&
               public_status.fm_bank[0]==0 && public_status.fm_program[0]==10,
               "FM selection is rejected during preload without UART or false state commit")) return 0;
    command=(player_command_t){.type=CMD_VOLUME,.volume=35,.muted=true};
    if(!expect(process_request(&command)==ESP_ERR_INVALID_STATE && uart_record_count==0 &&
               volume_percent==100 && !is_muted && public_status.volume==100 && !public_status.muted,
               "volume is rejected during preload without UART or false state commit")) return 0;
    command=(player_command_t){.type=CMD_REVERB,.reverb=60};
    if(!expect(process_request(&command)==ESP_ERR_INVALID_STATE && uart_record_count==0 &&
               reverb_percent==0 && public_status.reverb==0,
               "reverb is rejected during preload without UART or false state commit")) return 0;

    resource_waiting=false;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"ready");
    command=(player_command_t){.type=CMD_FM_VOICE,.fm_channel=0,.fm_bank=2,.fm_program=11};
    if(!expect(process_request(&command)==ESP_OK && uart_record_count==2 &&
               public_status.fm_bank[0]==2 && public_status.fm_program[0]==11,
               "FM selection works again after preload completes")) return 0;
    command=(player_command_t){.type=CMD_VOLUME,.volume=35,.muted=true};
    if(!expect(process_request(&command)==ESP_OK && uart_record_count==34 &&
               public_status.volume==35 && public_status.muted,
               "volume works again after preload completes")) return 0;
    command=(player_command_t){.type=CMD_REVERB,.reverb=60};
    return expect(process_request(&command)==ESP_OK && uart_record_count>34 &&
                  public_status.reverb==60,
                  "reverb works again after preload completes");
}

static int test_prepare_then_fresh_query_gates_notes_and_recording(void)
{
    const uint8_t note[]={0x92,60,100};
    host_events[0]=(music_event_t){.time_us=0,.length=3,.message=note}; host_event_count=1;
    song=(music_format_view_t){.event_count=1,.duration_us=100000};
    song_buffer=(uint8_t *)"song"; memcpy(public_status.music_id,"happy",6);
    public_status.state=MUSIC_PLAYER_READY; recording_enabled=true; recording_segment_active=false;
    memset(&audio_ops,0,sizeof(audio_ops)); audio_ops.start=host_record_start;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"happy");
    public_status.resources_catalog_id=1;
    player_command_t prepare={.type=CMD_PREPARE_RESOURCES,.catalog_id=1,.resource_count=1,.resource_ids={0}};
    memcpy(prepare.music_id,"happy",6); reset_uart(); host_capture_starts=0;
    if(!expect(process_request(&prepare)==ESP_OK && !strcmp(public_status.resources_state,"preparing"),
               "PREPARE is asynchronous and publishes preparing")) return 0;
    poll_resource_uart();
    if(!expect(!strcmp(public_status.resources_state,"ready"),"matching FPGA ACK publishes ready")) return 0;
    player_command_t start={.type=CMD_START}; memcpy(start.music_id,"happy",6);
    if(!expect(process_request(&start)==ESP_OK && host_capture_starts==1,
               "fresh QUERY succeeds before recording starts")) return 0;
    size_t query_index=(size_t)-1;
    for(size_t i=0;i<uart_record_count;i++) if(uart_records[i].length>=15 && uart_records[i].bytes[5]==2) query_index=i;
    dispatch_one_due_event();
    size_t note_index=(size_t)-1;
    for(size_t i=0;i<uart_record_count;i++) if(uart_records[i].length==3 && uart_records[i].bytes[0]==0x92 && uart_records[i].bytes[1]==60) note_index=i;
    return expect(query_index==1 && host_capture_start_uart_count>query_index &&
                  note_index>host_capture_start_uart_count,
                  "fresh QUERY precedes recording and subsequent notes");
}

/* Answer the last UART frame with a catalog4 reply and let the player consume it. */
static void feed_v2_reply(uint8_t state)
{
    uint8_t reply[256]; const uart_record_t *last=&uart_records[uart_record_count-1];
    size_t rn=make_v2_reply(last->bytes,last->length,state,reply);
    memcpy(host_rx,reply,rn); host_rx_size=rn; host_rx_offset=0;
    /* One poll reads at most 96 bytes, so long replies take several polls. */
    while(host_rx_offset<host_rx_size) poll_resource_uart();
}

static int test_live_ch15_loads_timbre_and_selects_it_without_a_song(void)
{
    /* Flute (catalog4 resource 11): every non-resident key, then bank/program on CH15. */
    const sample_v4_resource_t *flute=&sample_v4_resources[11];
    uint16_t *ids=malloc(flute->count*sizeof(uint16_t)); uint32_t crc=0; uint8_t le[2];
    if(!ids) return 0;
    for(size_t i=0;i<flute->count;i++) { ids[i]=(uint16_t)(flute->first+i); le[0]=(uint8_t)ids[i]; le[1]=(uint8_t)(ids[i]>>8); crc=esp_crc32_le(crc,le,2); }
    /* Earlier golden-vector tests leave a static array here; production keeps NULL or heap. */
    sample_ids_current=NULL; sample_count_current=0; resource_v2_command=0;
    song_buffer=NULL; public_status.state=MUSIC_PLAYER_READY; recording_segment_active=false; resource_waiting=false;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"preparing");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"%s",LIVE_CH15_MUSIC_ID);
    player_command_t live={.type=CMD_LIVE_CH15,.catalog_id=MUSIC_PLAYER_CATALOG_SPARSE,.resource_count=1,.resource_ids={11},
        .sample_ids=ids,.sample_count=flute->count,.sample_crc32=crc,.live_bank_msb=0,.live_bank_lsb=0,.live_program=73};
    reset_uart();
    if(!expect(process_request(&live)==ESP_OK && uart_record_count==1 && uart_records[0].bytes[4]==2 &&
               uart_records[0].bytes[5]==1,"live CH15 starts a catalog4 plan without a loaded song")) return 0;
    for(int i=0;i<40 && strcmp(public_status.resources_state,"ready");i++) { feed_v2_reply(0); }
    if(!expect(!strcmp(public_status.resources_state,"ready"),"live CH15 plan reaches READY")) return 0;
    size_t n=uart_record_count;
    if(!expect(n>=3 &&
               uart_records[n-3].length==3 && uart_records[n-3].bytes[0]==0xbe && uart_records[n-3].bytes[1]==0 && uart_records[n-3].bytes[2]==0 &&
               uart_records[n-2].length==3 && uart_records[n-2].bytes[0]==0xbe && uart_records[n-2].bytes[1]==32 &&
               uart_records[n-1].length==2 && uart_records[n-1].bytes[0]==0xce && uart_records[n-1].bytes[1]==73,
               "after READY the ESP selects the live timbre on CH15")) return 0;
    /* A failed live plan sends no CH15 selection. */
    uint16_t *again=malloc(flute->count*sizeof(uint16_t)); if(!again) return 0;
    memcpy(again,flute->first?ids:ids,0); for(size_t i=0;i<flute->count;i++) again[i]=(uint16_t)(flute->first+i);
    live.sample_ids=again; reset_uart();
    if(!expect(process_request(&live)==ESP_OK,"second live CH15 plan starts")) return 0;
    feed_v2_reply(3);
    return expect(!strcmp(public_status.resources_state,"error") && uart_record_count==1 && !live_ch15_pending,
                  "a rejected live CH15 plan reports an error and sends no selection");
}

static int test_new_song_load_invalidates_old_resource_plan(void)
{
    song_buffer=malloc(8); uint8_t *next=malloc(8);
    if(!song_buffer||!next)return 0;
    memcpy(public_status.music_id,"old",4); public_status.state=MUSIC_PLAYER_READY;
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"ready");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"old");
    public_status.resources_catalog_id=1; snprintf(public_status.resource_ids,sizeof(public_status.resource_ids),"0,2");
    recording_segment_active=false;
    player_command_t load={.type=CMD_LOAD,.buffer=next,.size=8,.view={.duration_us=100}};
    memcpy(load.music_id,"new",4); reset_uart();
    if(!expect(process_request(&load)==ESP_OK,"new track loads after prior preparation"))return 0;
    bool invalidated=!strcmp(public_status.resources_state,"unprepared") &&
                     public_status.resources_music_id[0]=='\0' && public_status.resource_ids[0]=='\0' &&
                     !strcmp(public_status.music_id,"new");
    free(song_buffer); song_buffer=NULL;
    return expect(invalidated,"new song load invalidates prior resource plan");
}

static void report_failed_capture(bool *active, uint32_t *pending,
                                  bool *seek_allowed, bool *capture_failed,
                                  void *context)
{
    (void)context;
    if (active) *active = false;
    if (pending) *pending = 4096;
    if (seek_allowed) *seek_allowed = false;
    if (capture_failed) *capture_failed = true;
}
static int failed_capture_status_calls;
static int regular_capture_status_calls;
static void report_capture_counted(bool *active, uint32_t *pending,
                                   bool *seek_allowed, bool *capture_failed,
                                   void *context)
{
    (void)context;
    ++regular_capture_status_calls;
    if (active) *active = true;
    if (pending) *pending = 0;
    if (seek_allowed) *seek_allowed = true;
    if (capture_failed) *capture_failed = false;
}

static void report_failed_capture_counted(bool *active, uint32_t *pending,
                                          bool *seek_allowed,
                                          bool *capture_failed, void *context)
{
    ++failed_capture_status_calls;
    report_failed_capture(active, pending, seek_allowed, capture_failed, context);
}

esp_err_t fpga_uart_send_message(const uint8_t *message, size_t length)
{
    if (uart_record_count == fail_uart_at) return ESP_FAIL;
    if (uart_record_count >= MAX_UART_MESSAGES || length == 0 || length > sizeof(uart_records[0].bytes))
        return ESP_FAIL;
    uart_record_t *record = &uart_records[uart_record_count++];
    memcpy(record->bytes, message, length);
    record->length = length;
    return ESP_OK;
}

esp_err_t fpga_uart_send_sysex(const uint8_t *message, size_t length)
{
    if (uart_record_count == fail_uart_at) return ESP_FAIL;
    if (uart_record_count >= MAX_UART_MESSAGES || length == 0 ||
        length > sizeof(uart_records[0].bytes)) return ESP_FAIL;
    uart_record_t *record = &uart_records[uart_record_count++];
    memcpy(record->bytes, message, length);
    record->length = length;
    if(length>=15 && message[0]==0xf0 && message[1]==0x7d &&
       (message[5]==1 || message[5]==2)) enqueue_ack(message,length,0);
    return ESP_OK;
}

esp_err_t music_format_get_event(const music_format_view_t *view,
                                 uint32_t index, music_event_t *event)
{
    (void)view;
    if (event == NULL || index >= host_event_count) return ESP_ERR_INVALID_ARG;
    *event = host_events[index];
    return ESP_OK;
}

esp_err_t music_format_validate(const uint8_t *data, size_t size,
                                music_format_view_t *view)
{
    (void)data;
    (void)size;
    (void)view;
    return ESP_ERR_INVALID_ARG;
}

void *heap_caps_calloc(size_t count, size_t size, unsigned caps)
{
    (void)caps;
    return calloc(count, size);
}

void *heap_caps_malloc(size_t size, unsigned caps)
{
    (void)caps;
    return malloc(size);
}

void heap_caps_free(void *memory) { if(memory==tracked_heap_free) tracked_heap_free_count++; free(memory); }
int64_t esp_timer_get_time(void) { return host_time_us; }
esp_err_t esp_timer_create(const esp_timer_create_args_t *args,
                           esp_timer_handle_t *out_handle)
{
    (void)args;
    (void)out_handle;
    return ESP_ERR_NOT_SUPPORTED;
}
esp_err_t esp_timer_start_once(esp_timer_handle_t timer, uint64_t timeout_us)
{
    (void)timer;
    (void)timeout_us;
    return ESP_ERR_NOT_SUPPORTED;
}
esp_err_t esp_timer_stop(esp_timer_handle_t timer)
{
    (void)timer;
    return ESP_ERR_NOT_SUPPORTED;
}
esp_err_t esp_timer_delete(esp_timer_handle_t timer)
{
    (void)timer;
    return ESP_OK;
}

QueueHandle_t xQueueCreate(unsigned length, unsigned item_size)
{
    (void)length;
    (void)item_size;
    return NULL;
}
BaseType_t xQueueSend(QueueHandle_t queue, const void *item, TickType_t wait)
{
    (void)queue;
    (void)item;
    (void)wait;
    return 0;
}
BaseType_t xQueueReceive(QueueHandle_t queue, void *item, TickType_t wait)
{
    (void)queue;
    (void)item;
    (void)wait;
    return 0;
}
void vQueueDelete(QueueHandle_t queue) { (void)queue; }
SemaphoreHandle_t xSemaphoreCreateBinary(void) { return NULL; }
void vSemaphoreDelete(SemaphoreHandle_t semaphore) { (void)semaphore; }
BaseType_t xSemaphoreTake(SemaphoreHandle_t semaphore, TickType_t wait)
{
    (void)semaphore;
    (void)wait;
    return 0;
}
BaseType_t xSemaphoreGive(SemaphoreHandle_t semaphore)
{
    (void)semaphore;
    return 0;
}
BaseType_t xTaskCreate(void (*task)(void *), const char *name,
                       unsigned stack_size, void *arg, unsigned priority,
                       TaskHandle_t *out_task)
{
    (void)task;
    (void)name;
    (void)stack_size;
    (void)arg;
    (void)priority;
    (void)out_task;
    return 0;
}

static int assert_volume_preamble(uint8_t expected_msb, uint8_t expected_lsb)
{
    if (!expect(uart_record_count == 32, "volume request emits 32 CC messages"))
        return 0;
    for (uint8_t channel = 0; channel < 16; ++channel) {
        uart_record_t *msb = &uart_records[channel * 2];
        uart_record_t *lsb = &uart_records[channel * 2 + 1];
        if (!expect(msb->length == 3 && msb->bytes[0] == (0xB0 | channel) &&
                    msb->bytes[1] == 7 && msb->bytes[2] == expected_msb,
                    "CC7 emitted on every channel with expected level")) return 0;
        if (!expect(lsb->length == 3 && lsb->bytes[0] == (0xB0 | channel) &&
                    lsb->bytes[1] == 39 && lsb->bytes[2] == expected_lsb,
                    "CC39 emitted on every channel with expected level")) return 0;
    }
    return 1;
}

static int test_fm_voice_config_and_restore(void)
{
    if (!expect(music_player_fm_voice_valid(1, 0, 0) &&
                music_player_fm_voice_valid(2, 3, 31) &&
                !music_player_fm_voice_valid(0, 0, 0) &&
                !music_player_fm_voice_valid(1, 4, 0) &&
                !music_player_fm_voice_valid(2, 0, 32),
                "FM voice endpoint accepts only channels 1-2, banks 0-3, programs 0-31")) return 0;
    song_buffer = NULL;
    fm_base_bank[0] = fm_current_bank[0] = 0;
    fm_base_program[0] = fm_current_program[0] = 10;
    public_status.fm_bank[0] = 0; public_status.fm_program[0] = 10;
    player_command_t command = {.type = CMD_FM_VOICE, .fm_channel = 0,
                                .fm_bank = 2, .fm_program = 7};
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK && uart_record_count == 2 &&
                uart_records[0].bytes[0] == 0xB0 && uart_records[0].bytes[1] == 0 &&
                uart_records[0].bytes[2] == 2 && uart_records[1].bytes[0] == 0xC0 &&
                uart_records[1].bytes[1] == 7,
                "FM configuration sends channel-1 CC0 before Program Change")) return 0;
    if (!expect(public_status.fm_bank[0] == 2 && public_status.fm_program[0] == 7,
                "FM status reports committed bank/program")) return 0;

    const uint8_t cc121[] = {0xB0, 121, 0};
    music_event_t event = {.length = sizeof(cc121), .message = cc121};
    track_event(channel_state, &event);
    if (!expect(channel_state[0].cc_valid[0] && channel_state[0].cc[0] == 2 &&
                channel_state[0].program_valid && channel_state[0].program == 7 &&
                channel_state[0].fm_applied_bank_valid && channel_state[0].fm_applied_bank == 2,
                "CC121 preserves current FM voice in channel snapshots")) return 0;
    memset(channel_state, 0, sizeof(channel_state));
    reset_midi_decoder(true);
    if (!expect(channel_state[0].cc_valid[0] && channel_state[0].cc[0] == 2 &&
                channel_state[0].program_valid && channel_state[0].program == 7 &&
                channel_state[0].fm_applied_bank_valid && channel_state[0].fm_applied_bank == 2,
                "MIDI System Reset preserves current FM voice")) return 0;

    player_command_t failed = {.type = CMD_FM_VOICE, .fm_channel = 0,
                               .fm_bank = 3, .fm_program = 31};
    reset_uart(); fail_uart_at = 0;
    if (!expect(process_request(&failed) != ESP_OK && public_status.fm_bank[0] == 2 &&
                public_status.fm_program[0] == 7,
                "failed FM UART send does not commit reported voice")) return 0;
    reset_uart(); fail_uart_at = 1;
    if (!expect(process_request(&failed) != ESP_OK && public_status.fm_bank[0] == 2 &&
                public_status.fm_program[0] == 7 && fm_pending_bank[0] == 3,
                "failed Program Change keeps actual voice but retains transmitted pending bank")) return 0;
    reset_midi_decoder(true);
    song_buffer = (uint8_t *)"loaded";
    song.extended_midi = false;
    memcpy(public_status.music_id, "loaded", sizeof("loaded"));
    public_status.state = MUSIC_PLAYER_PLAYING;
    fm_base_bank[0] = 0;
    fm_base_program[0] = 10;
    channel_state[0].cc_valid[0] = true;
    channel_state[0].cc[0] = 2;
    channel_state[0].program_valid = true;
    channel_state[0].program = 7;
    const uint8_t unsupported_bank[] = {0xB0, 0, 4};
    music_event_t unsupported_event = {.length = sizeof(unsupported_bank), .message = unsupported_bank};
    reset_uart();
    apply_event(&unsupported_event);
    if (!expect(public_status.fm_bank[0] == 2 && channel_state[0].cc[0] == 2,
                "unsupported MIDI bank is ignored like the FM hardware")) return 0;
    const uint8_t song_bank[] = {0xB0, 0, 3};
    music_event_t song_event = {.length = sizeof(song_bank), .message = song_bank};
    reset_uart();
    apply_event(&song_event);
    if (!expect(public_status.fm_bank[0] == 2 && public_status.fm_program[0] == 7 &&
                fm_pending_bank[0] == 3,
                "song CC0 changes pending bank without changing actual FM voice")) return 0;
    const uint8_t song_cc121[] = {0xB0, 121, 0};
    music_event_t reset_event = {.length = sizeof(song_cc121), .message = song_cc121};
    track_event(channel_state, &reset_event);
    if (!expect(channel_state[0].cc_valid[0] && channel_state[0].cc[0] == 3 &&
                channel_state[0].fm_applied_bank_valid && channel_state[0].fm_applied_bank == 2 &&
                channel_state[0].program_valid && channel_state[0].program == 7,
                "CC121 preserves pending bank and actual FM voice separately")) return 0;
    const uint8_t song_program[] = {0xC0, 21};
    song_event.length = sizeof(song_program); song_event.message = song_program;
    reset_uart();
    apply_event(&song_event);
    if (!expect(public_status.fm_bank[0] == 3 && public_status.fm_program[0] == 21,
                "song Program Change updates FM status after successful UART send")) return 0;
    const uint8_t pending_bank[] = {0xB0, 0, 1};
    song_event.length = sizeof(pending_bank); song_event.message = pending_bank;
    reset_uart();
    apply_event(&song_event);
    song_event.length = 2; song_event.message = (const uint8_t[]){0xC0, 21};
    reset_uart();
    apply_event(&song_event);
    if (!expect(public_status.fm_bank[0] == 1 && public_status.fm_program[0] == 21 &&
                fm_pending_bank[0] == 1,
                "same Program Change after a new bank reports the new FM voice")) return 0;
    const uint8_t song_program_wrapped[] = {0xC0, 40};
    song_event.length = sizeof(song_program_wrapped); song_event.message = song_program_wrapped;
    reset_uart();
    apply_event(&song_event);
    if (!expect(public_status.fm_bank[0] == 1 && public_status.fm_program[0] == 8,
                "MIDI Program Change reports the FM hardware's 32-preset mapping")) return 0;
    song_event.message = (const uint8_t[]){0xC0, 22};
    reset_uart(); fail_uart_at = 0;
    apply_event(&song_event);
    if (!expect(public_status.fm_bank[0] == 1 && public_status.fm_program[0] == 8,
                "failed song Program Change does not advance reported FM status")) return 0;
    const uint8_t seek_bank[] = {0xB0, 0, 2};
    const uint8_t seek_program[] = {0xC0, 10};
    host_events[0] = (music_event_t){.time_us = 1000, .length = sizeof(seek_bank), .message = seek_bank};
    host_events[1] = (music_event_t){.time_us = 2000, .length = sizeof(seek_program), .message = seek_program};
    host_event_count = 2;
    song.event_count = host_event_count;
    build_state_to(1500, restore_scratch);
    if (!expect(restore_scratch[0].cc[0] == 2 &&
                restore_scratch[0].fm_applied_bank_valid && restore_scratch[0].fm_applied_bank == 0 &&
                restore_scratch[0].program == 10,
                "seek after pending bank selection keeps actual bank and pending bank separate")) return 0;
    reset_uart();
    if (!expect(emit_state(restore_scratch, false) == ESP_OK &&
                public_status.fm_bank[0] == 0 && public_status.fm_program[0] == 10 &&
                fm_pending_bank[0] == 2,
                "restore before Program Change loads actual preset then restores pending bank")) return 0;
    build_state_to(2500, restore_scratch);
    if (!expect(restore_scratch[0].cc[0] == 2 &&
                restore_scratch[0].fm_applied_bank_valid && restore_scratch[0].fm_applied_bank == 2 &&
                restore_scratch[0].program == 10,
                "seek after same Program Change applies the pending bank")) return 0;
    reset_uart();
    if (!expect(emit_state(restore_scratch, false) == ESP_OK &&
                public_status.fm_bank[0] == 2 && public_status.fm_program[0] == 10 &&
                fm_pending_bank[0] == 2,
                "seek state restoration reports the song FM voice it sends")) return 0;
    host_event_count = 0;
    song.event_count = 0;
    return 1;
}

static int test_volume_without_song(void)
{
    memset(&public_status, 0, sizeof(public_status));
    public_status.state = MUSIC_PLAYER_EMPTY;
    memset(channel_state, 0, sizeof(channel_state));
    volume_percent = 100;
    is_muted = false;
    song_buffer = NULL;
    player_command_t command = { .type = CMD_VOLUME, .volume = 50 };
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK,
                "set volume without loaded song succeeds")) return 0;
    if (!assert_volume_preamble(24, 119)) return 0;
    if (!expect(public_status.volume == 50 && !public_status.muted,
                "status records unmuted 50 percent volume")) return 0;

    command.muted = true;
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK,
                "mute without loaded song succeeds")) return 0;
    if (!assert_volume_preamble(0, 0)) return 0;
    return expect(public_status.volume == 50 && public_status.muted,
                  "status records muted 50 percent volume");
}

static int test_global_reverb_without_song(void)
{
    memset(&public_status, 0, sizeof(public_status));
    public_status.state = MUSIC_PLAYER_EMPTY;
    song_buffer = NULL;
    reverb_percent = 0;
    player_command_t command = { .type = CMD_REVERB, .reverb = 50 };
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK,
                "set global reverb without loaded song succeeds")) return 0;
    if (!expect(uart_record_count == 16,
                "reverb is broadcast to all sixteen channels")) return 0;
    for (uint8_t channel = 0; channel < 16; ++channel) {
        const uart_record_t *record = &uart_records[channel];
        if (!expect(record->length == 3 && record->bytes[0] == (0xB0 | channel) &&
                    record->bytes[1] == 91 && record->bytes[2] == 63,
                    "CC91 baseline 44 scales to 63 at 50 percent on every channel")) return 0;
    }
    if (!expect(public_status.reverb == 50 && reverb_percent == 50,
                "reverb status retains percent while MIDI uses 0..127")) return 0;
    command.reverb = 0;
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK && uart_record_count == 16,
                "reverb can be disabled globally without a loaded song")) return 0;
    for (uint8_t channel = 0; channel < 16; ++channel) {
        if (!expect(uart_records[channel].bytes[1] == 91 && uart_records[channel].bytes[2] == 0,
                    "zero reverb sends CC91 zero to every channel")) return 0;
    }
    return expect(public_status.reverb == 0 && reverb_percent == 0,
                  "zero remains the fully-off reverb state");
}

static int test_capture_failure_disarms_recording(void)
{
    audio_ops.status = report_failed_capture_counted;
    audio_status_sampled = false;
    host_time_us = 1000000;
    recording_segment_active = true;
    recording_enabled = true;
    public_status.record_enabled = true;
    public_status.error[0] = '\0';
    failed_capture_status_calls = 0;
    music_player_status_t snapshot;
    if (!expect(music_player_get_status(&snapshot) == ESP_OK &&
                recording_segment_active && recording_enabled &&
                failed_capture_status_calls == 0,
                "HTTP status snapshot does not mutate owner recording state")) return 0;
    update_audio_status_owner();
    audio_ops.status = NULL;
    return expect(!recording_segment_active && !recording_enabled &&
                  !public_status.record_enabled &&
                  strcmp(public_status.error, "RECORDING_INCOMPLETE") == 0,
                  "capture overflow/error disarms recording and publishes warning");
}

static int test_capture_status_poll_is_rate_limited(void)
{
    audio_ops.status = report_capture_counted;
    audio_status_sampled = false;
    regular_capture_status_calls = 0;
    host_time_us = 2000000;
    update_audio_status_owner();
    for (int i = 0; i < 100; ++i) update_audio_status_owner();
    if (!expect(regular_capture_status_calls == 1,
                "dense MIDI events do not repeatedly lock audio capture status")) return 0;
    host_time_us += 99999;
    update_audio_status_owner();
    if (!expect(regular_capture_status_calls == 1,
                "capture status remains rate-limited before 100 ms")) return 0;
    ++host_time_us;
    update_audio_status_owner();
    audio_ops.status = NULL;
    audio_status_sampled = false;
    return expect(regular_capture_status_calls == 2,
                  "capture status refreshes once the 100 ms interval elapses");
}

static int test_loaded_reverb_and_midi_resets(void)
{
    song_buffer = (uint8_t *)"loaded";
    song.extended_midi = false;
    memcpy(public_status.music_id, "loaded", sizeof("loaded"));
    public_status.state = MUSIC_PLAYER_READY;
    reverb_restore_pending = false;
    memset(channel_state, 0, sizeof(channel_state));
    player_command_t command = {.type = CMD_REVERB, .reverb = 25};
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK && uart_record_count == 16,
                "reverb command applies while a song is loaded")) return 0;
    if (!expect(reverb_percent == 25 && public_status.reverb == 25 &&
                uart_records[15].bytes[1] == 91 && uart_records[15].bytes[2] == 31,
                "loaded song reverb scales the baseline profile to 31 at 25 percent")) return 0;

    const uint8_t reset_controllers_message[] = {0xB0, 121, 0};
    music_event_t event = {.length = sizeof(reset_controllers_message),
                           .message = reset_controllers_message};
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 17 &&
                uart_records[0].bytes[1] == 121 &&
                uart_records[16].bytes[1] == 91 &&
                uart_records[16].bytes[2] == 31,
                "CC121 is followed by the channel's global reverb value")) return 0;

    const uint8_t fpm2_reverb_message[] = {0xB0, 91, 5};
    event.length = sizeof(fpm2_reverb_message);
    event.message = fpm2_reverb_message;
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 1 && uart_records[0].bytes[0] == 0xB0 &&
                uart_records[0].bytes[1] == 91 && uart_records[0].bytes[2] == 4 &&
                channel_state[0].cc[91] == 5,
                "FPM2 CC91 5 is forwarded as its scaled send round(5*31/44)=4; source kept")) return 0;

    song.extended_midi = true;
    const uint8_t system_reset[] = {0xFF};
    event.length = sizeof(system_reset); event.message = system_reset;
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 17 && uart_records[0].bytes[0] == 0xFF &&
                uart_records[16].bytes[1] == 91 && uart_records[16].bytes[2] == 31,
                "MIDI System Reset is followed by full-channel reverb restore")) return 0;

    const uint8_t gm_reset[] = {0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7};
    event.length = sizeof(gm_reset); event.message = gm_reset;
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 17 &&
                uart_records[0].bytes[0] == 0xF0 &&
                uart_records[16].bytes[1] == 91 &&
                uart_records[16].bytes[2] == 31,
                "GM System On SysEx restores global reverb after EOX")) return 0;

    const uint8_t gm_reset_start[] = {0xF0, 0x7E, 0x7F};
    const uint8_t gm_reset_end[] = {0x09, 0x01, 0xF7};
    reset_midi_decoder(false);
    reverb_restore_pending = false;
    event.length = sizeof(gm_reset_start); event.message = gm_reset_start;
    reset_uart();
    apply_event(&event);
    if (!expect(wire_sysex_open && uart_record_count == 1,
                "open GM reset SysEx does not receive injected CC messages")) return 0;
    event.length = sizeof(gm_reset_end); event.message = gm_reset_end;
    apply_event(&event);
    return expect(!wire_sysex_open && uart_record_count == 18 &&
                  uart_records[17].bytes[1] == 91 &&
                  uart_records[17].bytes[2] == 31,
                  "segmented GM reset restores reverb only after EOX");
}

static int test_raw_stream_reverb_and_reset_overrides(void)
{
    song_buffer = (uint8_t *)"extended";
    song.extended_midi = true;
    reverb_percent = 38;
    reverb_restore_pending = false;
    memset(channel_state, 0, sizeof(channel_state));
    reset_midi_decoder(false);
    const uint8_t raw_reset[] = {0xB0, 121, 0, 0x90, 60, 90};
    music_event_t event = {.length = sizeof(raw_reset), .message = raw_reset};
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 17 && uart_records[0].length == sizeof(raw_reset),
                "raw channel reset payload is forwarded before restoring reverb")) return 0;
    for (uint8_t channel = 0; channel < 16; ++channel) {
        const uart_record_t *cc = &uart_records[channel + 1];
        if (!expect(cc->bytes[0] == (0xB0 | channel) && cc->bytes[1] == 91 &&
                    cc->bytes[2] == 48,
                    "raw CC121 restoration covers all channels")) return 0;
    }

    reset_midi_decoder(false);
    reverb_restore_pending = false;
    const uint8_t raw_reverb[] = {0xB0, 91, 5, 0x90, 61, 80};
    event.length = sizeof(raw_reverb); event.message = raw_reverb;
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 17 && uart_records[0].length == sizeof(raw_reverb),
                "raw multi-message CC91 payload is forwarded then the profile is re-sent")) return 0;
    if (!expect(uart_records[1].bytes[2] == 5 && uart_records[2].bytes[2] == 48,
                "re-sent profile keeps channel 0's own send 5 and baseline 48 elsewhere")) return 0;

    reset_midi_decoder(false);
    reverb_restore_pending = false;
    const uint8_t sysex_start[] = {0xF0, 0x7D, 0x01};
    const uint8_t raw_cc91[] = {0xB0, 91, 5};
    event.length = sizeof(sysex_start); event.message = sysex_start;
    reset_uart();
    apply_event(&event);
    if (!expect(wire_sysex_open && uart_record_count == 1,
                "no CC91 controls are injected into an open raw SysEx")) return 0;
    event.length = sizeof(raw_cc91); event.message = raw_cc91;
    apply_event(&event);
    return expect(!wire_sysex_open && uart_record_count == 2 &&
                  uart_records[1].bytes[0] == 0xB0 && uart_records[1].bytes[1] == 91 &&
                  uart_records[1].bytes[2] == 5,
                  "raw CC91 closes prior SysEx as its scaled send; unchanged channels are not re-sent");
}

static int test_all_volumes_precede_restored_notes(void)
{
    is_muted = false;
    volume_percent = 50;
    for (uint8_t channel = 0; channel < 16; ++channel) {
        channel_state[channel].cc[7] = 127;
        channel_state[channel].cc[39] = 0;
        channel_state[channel].cc_valid[7] = true;
        channel_state[channel].cc_valid[39] = true;
    }
    channel_state[0].down[60] = 100;
    channel_state[15].down[72] = 90;
    reset_uart();
    if (!expect(emit_state(channel_state, true) == ESP_OK,
                "restore with active notes succeeds")) return 0;

    bool seen_cc7[16] = {false};
    bool seen_cc39[16] = {false};
    bool found_first_note = false;
    bool found_channel0_note = false;
    bool found_channel15_note = false;
    for (size_t i = 0; i < uart_record_count; ++i) {
        const uart_record_t *record = &uart_records[i];
        uint8_t kind = record->bytes[0] & 0xF0;
        uint8_t channel = record->bytes[0] & 0x0F;
        bool note_on = kind == 0x90 && record->length == 3 && record->bytes[2] != 0;
        if (note_on) {
            found_first_note = true;
            for (uint8_t ch = 0; ch < 16; ++ch) {
                if (!expect(seen_cc7[ch] && seen_cc39[ch],
                            "all 16 volume pairs precede first restored note")) return 0;
            }
            if (channel == 0 && record->bytes[1] == 60) found_channel0_note = true;
            if (channel == 15 && record->bytes[1] == 72) found_channel15_note = true;
        }
        if (!found_first_note && kind == 0xB0 && record->length == 3) {
            if (record->bytes[1] == 7 && record->bytes[2] == 24) seen_cc7[channel] = true;
            if (record->bytes[1] == 39 && record->bytes[2] == 119) seen_cc39[channel] = true;
        }
    }
    return expect(found_first_note && found_channel0_note && found_channel15_note,
                  "restored early and late channels both emit their notes");
}

static int test_load_uart_failure_does_not_commit_ready(void)
{
    memset(&public_status, 0, sizeof(public_status));
    public_status.state = MUSIC_PLAYER_EMPTY;
    song_buffer = NULL;
    volume_percent = 75;
    is_muted = false;
    uint8_t fake_container[MUSIC_FORMAT_HEADER_SIZE] = {0};
    player_command_t command = {
        .type = CMD_LOAD,
        .buffer = fake_container,
        .size = sizeof(fake_container),
    };
    memcpy(command.music_id, "host-load-failure", sizeof("host-load-failure"));
    reset_uart();
    fail_uart_at = 0;
    esp_err_t result = process_request(&command);
    return expect(result == ESP_FAIL && public_status.state == MUSIC_PLAYER_EMPTY &&
                  song_buffer == NULL,
                  "failed volume preamble does not commit load as READY");
}

static int test_long_sysex_and_system_messages_are_forwarded_whole(void)
{
    uint8_t sysex[257];
    sysex[0] = 0xF0;
    for (size_t i = 1; i < sizeof(sysex) - 1; ++i) sysex[i] = (uint8_t)(i & 0x7F);
    /* Leave the packet open to confirm controls are refused rather than
     * injected into the middle of the manufacturer's message. */
    sysex[sizeof(sysex) - 1] = 0x01;
    music_event_t event = { .time_us = 5, .length = sizeof(sysex), .message = sysex };
    song.extended_midi = true;
    song_buffer = (uint8_t *)sysex;
    memcpy(public_status.music_id, "extended", sizeof("extended"));
    snprintf(public_status.resources_state,sizeof(public_status.resources_state),"ready");
    snprintf(public_status.resources_music_id,sizeof(public_status.resources_music_id),"extended");
    public_status.resources_catalog_id=1; resource_count_current=0;
    public_status.state = MUSIC_PLAYER_PLAYING;
    wire_sysex_open = false;
    reset_uart();
    apply_event(&event);
    if (!expect(wire_sysex_open, "F0 starts an open SysEx stream")) return 0;
    if (!expect(uart_record_count == 1 && uart_records[0].length == sizeof(sysex) &&
                memcmp(uart_records[0].bytes, sysex, sizeof(sysex)) == 0,
                "257-byte SysEx reaches UART in full")) return 0;

    player_command_t command = { .type = CMD_PAUSE };
    memcpy(command.music_id, "extended", sizeof("extended"));
    reset_uart();
    if (!expect(process_request(&command) == ESP_ERR_INVALID_STATE && uart_record_count == 0,
                "pause does not inject channel messages into open SysEx")) return 0;

    command.type = CMD_VOLUME;
    command.volume = 50;
    reset_uart();
    if (!expect(process_request(&command) == ESP_ERR_INVALID_STATE && uart_record_count == 0,
                "volume does not inject channel messages into open SysEx")) return 0;

    const uint8_t ending[] = {0xF7};
    event.length = sizeof(ending);
    event.message = ending;
    apply_event(&event);
    if (!expect(!wire_sysex_open && uart_record_count == 1 &&
                uart_records[0].length == 1 && uart_records[0].bytes[0] == 0xF7,
                "F7 closes SysEx and is preserved on UART")) return 0;

    const uint8_t clock[] = {0xF8};
    event.length = sizeof(clock);
    event.message = clock;
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 1 && uart_records[0].length == 1 &&
                uart_records[0].bytes[0] == 0xF8,
                "single-byte MIDI realtime message is preserved")) return 0;

    const uint8_t song_position[] = {0xF2, 0x01, 0x02};
    event.length = sizeof(song_position);
    event.message = song_position;
    reset_uart();
    apply_event(&event);
    return expect(uart_record_count == 1 && uart_records[0].length == 3 &&
                  memcmp(uart_records[0].bytes, song_position, 3) == 0,
                  "three-byte MIDI system-common message is preserved");
}

static int test_raw_decoder_tracks_running_status_and_realtime_inside_sysex(void)
{
    song.extended_midi = true;
    memset(channel_state, 0, sizeof(channel_state));
    reset_midi_decoder(false);
    song_buffer = (uint8_t *)"extended";
    memcpy(public_status.music_id, "extended", sizeof("extended"));
    public_status.state = MUSIC_PLAYER_PLAYING;

    /* Running status continues through realtime clock bytes and across event
     * boundaries; a system-common message clears it. */
    const uint8_t notes[] = {0x90, 60, 100, 61, 90, 0xF8, 62, 80,
                             0xF2, 1, 2, 0x90, 63, 77};
    music_event_t event = {.time_us = 10, .length = sizeof(notes), .message = notes};
    reset_uart();
    apply_event(&event);
    if (!expect(channel_state[0].down[60] == 100 &&
                channel_state[0].down[61] == 90 &&
                channel_state[0].down[62] == 80 &&
                channel_state[0].down[63] == 77,
                "running-status notes decode across realtime and system-common")) return 0;

    const uint8_t start_reset[] = {0xF0, 1, 0xFF, 2};
    event.length = sizeof(start_reset);
    event.message = start_reset;
    apply_event(&event);
    if (!expect(wire_sysex_open && channel_state[0].down[60] == 0 &&
                channel_state[0].down[61] == 0,
                "System Reset clears channel state but remains realtime in SysEx")) return 0;

    const uint8_t ending_notes[] = {3, 0xF7, 0x90, 64, 88};
    event.length = sizeof(ending_notes);
    event.message = ending_notes;
    apply_event(&event);
    if (!expect(!wire_sysex_open && channel_state[0].down[64] == 88,
                "SysEx data is ignored until F7, then channel notes resume")) return 0;

    /* Channel pressure is a two-byte message and must not read a phantom third byte. */
    const uint8_t pressure[] = {0xD0, 12};
    event.length = sizeof(pressure);
    event.message = pressure;
    apply_event(&event);
    if (!expect(channel_state[0].pressure_valid && channel_state[0].pressure == 12,
                "two-byte channel pressure decodes safely")) return 0;

    const uint8_t interrupted[] = {0xF0, 0x01};
    event.length = sizeof(interrupted);
    event.message = interrupted;
    apply_event(&event);
    player_command_t reset = {.type = CMD_RESET};
    memcpy(reset.music_id, "extended", sizeof("extended"));
    reset_uart();
    if (!expect(wire_sysex_open && process_request(&reset) == ESP_OK,
                "reset safely terminates a still-open SysEx")) return 0;
    return expect(!wire_sysex_open && uart_record_count > 1 &&
                  uart_records[0].length == 1 && uart_records[0].bytes[0] == 0xF7,
                  "reset sends EOX before controller-silence messages");
}

static int test_extended_resume_restores_sustain_held_notes(void)
{
    song.extended_midi = true;
    song_buffer = (uint8_t *)"extended";
    memset(channel_state, 0, sizeof(channel_state));
    reset_midi_decoder(false);
    memcpy(public_status.music_id, "extended", sizeof("extended"));
    public_status.resources_catalog_id=MUSIC_PLAYER_CATALOG_PCM_EXTENDED;
    public_status.state = MUSIC_PLAYER_PLAYING;
    recording_segment_active = false;

    const uint8_t pedal[] = {0xB0, 64, 127};
    const uint8_t note_on[] = {0x90, 60, 100};
    const uint8_t pressure[] = {0xA0, 60, 45};
    const uint8_t note_off[] = {0x80, 60, 0};
    const uint8_t pcm_pedal[] = {0xB3, 64, 127};
    const uint8_t pcm_glock[] = {0xC3, 9};
    const uint8_t pcm_sustained_on[] = {0x93, 60, 90};
    const uint8_t pcm_sustained_off[] = {0x83, 60, 0};
    const uint8_t pcm_bassoon[] = {0xC3, 70};
    const uint8_t pcm_down_on[] = {0x93, 62, 88};
    music_event_t event = {.length = sizeof(pedal), .message = pedal};
    apply_event(&event);
    event.length = sizeof(note_on); event.message = note_on; apply_event(&event);
    event.length = sizeof(pressure); event.message = pressure; apply_event(&event);
    event.length = sizeof(note_off); event.message = note_off; apply_event(&event);
    event.length = sizeof(pcm_pedal); event.message = pcm_pedal; apply_event(&event);
    event.length = sizeof(pcm_glock); event.message = pcm_glock; apply_event(&event);
    event.length = sizeof(pcm_sustained_on); event.message = pcm_sustained_on; apply_event(&event);
    event.length = sizeof(pcm_sustained_off); event.message = pcm_sustained_off; apply_event(&event);
    event.length = sizeof(pcm_bassoon); event.message = pcm_bassoon; apply_event(&event);
    event.length = sizeof(pcm_down_on); event.message = pcm_down_on; apply_event(&event);
    if (!expect(channel_state[0].pedal && channel_state[0].down[60] == 0 &&
                channel_state[0].sustained[60] == 100 &&
                channel_state[0].poly_pressure_valid[60],
                "pedal-held note is tracked after note-off")) return 0;
    if (!expect(channel_state[3].sustained[60] == 90 && channel_state[3].down[62] == 88 &&
                channel_state[3].sustained_program[60] == 9 &&
                channel_state[3].down_program[62] == 70 && channel_state[3].program == 70,
                "PCM voices retain the program active at each note-on across a later program change")) return 0;

    player_command_t command = {.type = CMD_PAUSE};
    memcpy(command.music_id, "extended", sizeof("extended"));
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK &&
                public_status.state == MUSIC_PLAYER_PAUSED,
                "extended song pauses with a sustained voice")) return 0;

    command.type = CMD_RESUME;
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK &&
                public_status.state == MUSIC_PLAYER_PLAYING,
                "extended song resumes with a sustained voice")) return 0;

    size_t pedal_at = (size_t)-1, note_on_at = (size_t)-1;
    size_t note_off_at = (size_t)-1, pressure_at = (size_t)-1;
    size_t glock_program_at=(size_t)-1,glock_note_at=(size_t)-1;
    size_t bassoon_program_at=(size_t)-1,bassoon_note_at=(size_t)-1,bassoon_current_at=(size_t)-1;
    for (size_t i = 0; i < uart_record_count; ++i) {
        const uart_record_t *record = &uart_records[i];
        if (record->length == 3 && record->bytes[0] == 0xB0 &&
            record->bytes[1] == 64 && record->bytes[2] == 127) pedal_at = i;
        if (record->length == 3 && record->bytes[0] == 0x90 &&
            record->bytes[1] == 60 && record->bytes[2] == 100) note_on_at = i;
        if (record->length == 3 && record->bytes[0] == 0x80 &&
            record->bytes[1] == 60) note_off_at = i;
        if (record->length == 3 && record->bytes[0] == 0xA0 &&
            record->bytes[1] == 60 && record->bytes[2] == 45) pressure_at = i;
        if (record->length == 2 && record->bytes[0] == 0xC3 && record->bytes[1] == 9) glock_program_at=i;
        if (record->length == 3 && record->bytes[0] == 0x93 && record->bytes[1] == 60 && record->bytes[2] == 90) glock_note_at=i;
        if (record->length == 2 && record->bytes[0] == 0xC3 && record->bytes[1] == 70) {
            if (glock_note_at!=(size_t)-1 && bassoon_note_at==(size_t)-1 && i>glock_note_at)
                bassoon_program_at=i;
            else if (bassoon_note_at!=(size_t)-1 && i>bassoon_note_at)
                bassoon_current_at=i;
        }
        if (record->length == 3 && record->bytes[0] == 0x93 && record->bytes[1] == 62 && record->bytes[2] == 88) bassoon_note_at=i;
    }
    if(!expect(pedal_at < note_on_at && note_on_at < note_off_at && note_off_at < pressure_at,
               "resume reapplies pedal then restores note-on/off and pressure")) return 0;
    return expect(glock_program_at < glock_note_at && glock_note_at < bassoon_program_at &&
                  bassoon_program_at < bassoon_note_at && bassoon_note_at < bassoon_current_at,
                  "resume restores each PCM note with its latched instrument, then restores the current channel program");
}

static int test_seek_restores_pcm_program_per_note(void)
{
    song.extended_midi=false;
    public_status.resources_catalog_id=MUSIC_PLAYER_CATALOG_PCM_EXTENDED;
    static const uint8_t glock_program[2]={0xC3,9},glock_note[3]={0x93,60,91};
    static const uint8_t bassoon_program[2]={0xC3,70},bassoon_note[3]={0x93,62,87};
    host_events[0]=(music_event_t){.time_us=100,.length=2,.message=glock_program};
    host_events[1]=(music_event_t){.time_us=200,.length=3,.message=glock_note};
    host_events[2]=(music_event_t){.time_us=300,.length=2,.message=bassoon_program};
    host_events[3]=(music_event_t){.time_us=400,.length=3,.message=bassoon_note};
    host_event_count=4;song.event_count=4;
    build_state_to(500,restore_scratch);
    if(!expect(restore_scratch[3].down_program[60]==9 && restore_scratch[3].down_program[62]==70,
               "seek snapshot keeps distinct PCM programs for overlapping notes")) return 0;
    reset_uart();
    if(!expect(emit_state(restore_scratch,true)==ESP_OK,"seek restores PCM notes successfully")) return 0;
    size_t glock_program_at=(size_t)-1,glock_note_at=(size_t)-1;
    size_t bassoon_program_at=(size_t)-1,bassoon_note_at=(size_t)-1,bassoon_current_at=(size_t)-1;
    for(size_t i=0;i<uart_record_count;i++) {
        const uart_record_t *record=&uart_records[i];
        if(record->length==2 && record->bytes[0]==0xC3 && record->bytes[1]==9) glock_program_at=i;
        if(record->length==3 && record->bytes[0]==0x93 && record->bytes[1]==60 && record->bytes[2]==91) glock_note_at=i;
        if(record->length==2 && record->bytes[0]==0xC3 && record->bytes[1]==70) {
            if(glock_note_at!=(size_t)-1 && bassoon_note_at==(size_t)-1 && i>glock_note_at)
                bassoon_program_at=i;
            else if(bassoon_note_at!=(size_t)-1 && i>bassoon_note_at)
                bassoon_current_at=i;
        }
        if(record->length==3 && record->bytes[0]==0x93 && record->bytes[1]==62 && record->bytes[2]==87) bassoon_note_at=i;
    }
    return expect(glock_program_at<glock_note_at && glock_note_at<bassoon_program_at &&
                  bassoon_program_at<bassoon_note_at && bassoon_note_at<bassoon_current_at,
                  "seek restores each note's sampled instrument and the channel's current program");
}

static void load_host_song(const char *id, bool extended)
{
    song_buffer = (uint8_t *)"loaded";
    song.extended_midi = extended;
    snprintf(public_status.music_id, sizeof(public_status.music_id), "%s", id);
    public_status.state = MUSIC_PLAYER_READY;
    public_status.error[0] = '\0';
    reset_midi_decoder(false);
    reverb_restore_pending = false;
    recording_segment_active = false;
    resource_waiting = false;
}

static void set_source_sends(channel_state_t states[16], int ch0, int ch1, int ch2)
{
    const int sends[3] = { ch0, ch1, ch2 };
    memset(states, 0, sizeof(channel_state_t) * 16);
    for (uint8_t ch = 0; ch < 3; ++ch) if (sends[ch] >= 0) {
        states[ch].cc[91] = (uint8_t)sends[ch];
        states[ch].cc_valid[91] = true;
    }
}

static int profile_is(uint8_t percent, const channel_state_t *states, const uint8_t expected[4],
                      const char *message)
{
    uint8_t sends[16];
    reverb_profile(states, percent, sends);
    for (uint8_t ch = 0; ch < 16; ++ch)
        if (sends[ch] != expected[ch < 3 ? ch : 3]) return expect(0, message);
    return 1;
}

/* Collect the last CC91 per channel sent before the first note-on. */
static int cc91_before_first_note(uint8_t sends[16], uint8_t cc7[16])
{
    bool seen91[16] = {false}, seen7[16] = {false};
    for (size_t i = 0; i < uart_record_count; ++i) {
        const uart_record_t *r = &uart_records[i];
        uint8_t kind = r->bytes[0] & 0xF0, ch = r->bytes[0] & 0x0F;
        if (kind == 0x90 && r->length == 3 && r->bytes[2] != 0) {
            for (uint8_t c = 0; c < 16; ++c) if (!seen91[c] || !seen7[c]) return 0;
            return 1;
        }
        if (kind == 0xB0 && r->length == 3 && r->bytes[1] == 91) { sends[ch] = r->bytes[2]; seen91[ch] = true; }
        if (kind == 0xB0 && r->length == 3 && r->bytes[1] == 7) { cc7[ch] = r->bytes[2]; seen7[ch] = true; }
    }
    return 0;
}

static int test_reverb_profile_mapping(void)
{
    static const uint8_t base35[4] = {44,44,44,44}, zero[4] = {0,0,0,0}, full[4] = {127,127,127,127};
    if (!profile_is(35, NULL, base35, "no CC91: default 35 percent sends baseline 44 everywhere")) return 0;
    if (!profile_is(0, NULL, zero, "no CC91: slider 0 sends zero everywhere")) return 0;
    if (!profile_is(100, NULL, full, "no CC91: slider 100 sends 127 everywhere")) return 0;
    channel_state_t states[16];
    set_source_sends(states, 100, 40, 0);
    static const uint8_t mixed35[4] = {100,40,0,44}, mixed100[4] = {127,51,0,56};
    if (!profile_is(35, states, mixed35, "[100,40,0,absent] is unchanged at 35 percent")) return 0;
    if (!profile_is(0, states, zero, "[100,40,0,absent] is all zero at 0 percent")) return 0;
    if (!profile_is(100, states, mixed100, "[100,40,0,absent] becomes [127,51,0,56] at 100 percent")) return 0;
    set_source_sends(states, 20, 10, -1);
    static const uint8_t quiet35[4] = {20,10,44,44}, quiet20[4] = {11,6,25,25};
    if (!profile_is(35, states, quiet35, "sends below baseline keep their values at 35 percent")) return 0;
    if (!profile_is(20, states, quiet20, "20 percent scales base 44 to round(44*20/35)=25 proportionally")) return 0;

    /* Repeated slider changes go through the real command path and never compound. */
    load_host_song("profile", false);
    set_source_sends(channel_state, 100, 40, 0);
    static const uint8_t walk[] = {100, 10, 70, 0, 35};
    for (size_t i = 0; i < sizeof(walk); ++i) {
        player_command_t command = {.type = CMD_REVERB, .reverb = walk[i]};
        memcpy(command.music_id, "profile", sizeof("profile"));
        reset_uart();
        if (!expect(process_request(&command) == ESP_OK && uart_record_count == 16,
                    "loaded reverb slider emits one 16-channel vector")) return 0;
    }
    for (uint8_t ch = 0; ch < 16; ++ch)
        if (!expect(uart_records[ch].bytes[1] == 91 && uart_records[ch].bytes[2] == mixed35[ch < 3 ? ch : 3],
                    "100,10,70,0,35 slider walk returns exactly to the authored profile")) return 0;
    return expect(channel_state[0].cc[91] == 100 && channel_state[1].cc[91] == 40 &&
                  channel_state[2].cc[91] == 0 && channel_state[2].cc_valid[91] && !channel_state[3].cc_valid[91],
                  "slider changes keep the source CC91 vector untouched");
}

static int test_in_song_cc91_keeps_other_channels(void)
{
    load_host_song("cc91", false);
    set_source_sends(channel_state, 100, 40, 0);
    reverb_percent = 35;
    const uint8_t ch1_send[] = {0xB1, 91, 20};
    music_event_t event = {.length = 3, .message = ch1_send};
    reset_uart();
    apply_event(&event);
    if (!expect(uart_record_count == 1 && uart_records[0].bytes[0] == 0xB1 &&
                uart_records[0].bytes[1] == 91 && uart_records[0].bytes[2] == 20 &&
                channel_state[1].cc[91] == 20,
                "single CC91 updates only its channel; others are not equalized")) return 0;

    reverb_percent = 100;
    set_source_sends(channel_state, 100, 40, 0);
    const uint8_t ch0_send[] = {0xB0, 91, 50};
    event.message = ch0_send;
    reset_uart();
    apply_event(&event);
    /* New effective [50,40,0,44..]: base 50, target 127. */
    if (!expect(uart_record_count == 15 && uart_records[0].bytes[0] == 0xB0 &&
                uart_records[0].bytes[2] == 127 && channel_state[0].cc[91] == 50,
                "CC91 is forwarded as its transformed send and the source value is retained")) return 0;
    if (!expect(uart_records[1].bytes[0] == 0xB1 && uart_records[1].bytes[2] == 102 &&
                uart_records[2].bytes[0] == 0xB3 && uart_records[2].bytes[2] == 112 &&
                uart_records[14].bytes[0] == 0xBF && uart_records[14].bytes[2] == 112,
                "only channels moved by the new base are re-sent (explicit-zero channel 2 skipped)")) return 0;

    /* CC121 on channel 1 drops its source send back to the baseline. */
    set_source_sends(channel_state, 100, 40, 0);
    const uint8_t ch1_reset[] = {0xB1, 121, 0};
    event.message = ch1_reset;
    reset_uart();
    apply_event(&event);
    return expect(uart_record_count == 17 && uart_records[1].bytes[2] == 127 &&
                  uart_records[2].bytes[2] == 56 && uart_records[3].bytes[2] == 0 &&
                  uart_records[16].bytes[2] == 56,
                  "CC121 re-sends the recomputed profile [127,56,0,56..] at 100 percent");
}

static int test_seek_and_restart_restore_profiles_before_notes(void)
{
    load_host_song("seek", false);
    public_status.resources_catalog_id = 0;
    static const uint8_t e0[] = {0xB0,91,100}, e1[] = {0xB1,91,40}, e2[] = {0xB2,91,0};
    static const uint8_t e3[] = {0xB0,7,127}, e4[] = {0xB1,7,64}, e5[] = {0xB2,7,10};
    static const uint8_t e6[] = {0x90,60,100}, e7[] = {0xB0,91,10};
    host_events[0] = (music_event_t){.time_us=100,.length=3,.message=e0};
    host_events[1] = (music_event_t){.time_us=110,.length=3,.message=e1};
    host_events[2] = (music_event_t){.time_us=120,.length=3,.message=e2};
    host_events[3] = (music_event_t){.time_us=130,.length=3,.message=e3};
    host_events[4] = (music_event_t){.time_us=140,.length=3,.message=e4};
    host_events[5] = (music_event_t){.time_us=150,.length=3,.message=e5};
    host_events[6] = (music_event_t){.time_us=200,.length=3,.message=e6};
    host_events[7] = (music_event_t){.time_us=500,.length=3,.message=e7};
    host_event_count = 8; song.event_count = 8;
    reverb_percent = 100; volume_percent = 30; is_muted = false;
    uint8_t sends[16], cc7[16];
    reset_uart();
    if (!expect(restore_state(300, true) == ESP_OK && cc91_before_first_note(sends, cc7),
                "seek emits all CC91 and CC7 before the first restored note")) return 0;
    for (size_t i = 0; i < uart_record_count; ++i)
        if (!expect(!(uart_records[i].bytes[1] == 91 && uart_records[i].bytes[2] == 100),
                    "seek never emits the raw source CC91 value")) return 0;
    if (!expect(sends[0] == 127 && sends[1] == 51 && sends[2] == 0 && sends[3] == 56 && sends[15] == 56,
                "seek mid-song restores the transformed [127,51,0,56..] profile")) return 0;
    if (!expect(cc7[0] == 8 && cc7[1] == 4 && cc7[2] == 1 && cc7[3] == 8,
                "seek restores master-scaled CC7 [8,4,1,8..] at 30 percent before notes")) return 0;
    if (!expect(channel_state[0].cc[91] == 100 && channel_state[2].cc_valid[91],
                "restored logical state keeps source CC91, not emitted values")) return 0;

    /* Pause/resume re-emits from the same logical channel state. */
    reset_uart();
    if (!expect(emit_state(channel_state, true) == ESP_OK && cc91_before_first_note(sends, cc7) &&
                sends[0] == 127 && sends[1] == 51 && sends[2] == 0 && sends[3] == 56,
                "resume restores the same profile before notes")) return 0;

    reset_uart();
    if (!expect(restore_state(600, false) == ESP_OK, "seek after a later CC91 succeeds")) return 0;
    reverb_profile(channel_state, reverb_percent, sends);
    if (!expect(sends[0] == 29 && sends[1] == 115 && sends[2] == 0 && sends[3] == 127,
                "later CC91 10 gives [29,115,0,127..] (base 44) at the new position")) return 0;

    /* Completed-song restart rebuilds from time 0, i.e. the baseline profile. */
    reset_uart();
    if (!expect(restore_state(0, true) == ESP_OK, "restart from zero succeeds")) return 0;
    for (size_t i = 0; i < uart_record_count; ++i)
        if (uart_records[i].bytes[1] == 91 && !expect(uart_records[i].bytes[2] == 127,
                    "restart restores the baseline profile, not the finished song's sends")) return 0;
    reverb_percent = 35; volume_percent = 100;
    return 1;
}

static int test_volume_taper(void)
{
    if (!expect(volume_gain_q15[100] == 32768U && volume_gain_q15[0] == 0U,
                "volume taper: G(100) is unity and G(0) is mute")) return 0;
    for (unsigned p = 1; p <= 100; ++p) {
        double gain = pow(10.0, -40.0 * pow((100.0 - p) / 100.0, 1.5) / 20.0);
        long ideal = lround(gain * 32768.0);
        if (!expect(volume_gain_q15[p] > volume_gain_q15[p - 1] && labs((long)volume_gain_q15[p] - ideal) <= 1,
                    "volume taper is strictly monotonic and matches the documented formula")) return 0;
    }
    is_muted = false;
    volume_percent = 100;
    if (!expect(master_scaled_volume(16383) == 16383 && master_scaled_volume(64U << 7 | 5U) == (64U << 7 | 5U) &&
                master_scaled_volume(5) == 5,
                "100 percent passes every 14-bit source through unchanged")) return 0;
    volume_percent = 30;
    uint16_t loud = master_scaled_volume(127U << 7), mid = master_scaled_volume(64U << 7);
    uint16_t quiet = master_scaled_volume(10U << 7);
    if (!expect((loud >> 7) == 8 && (mid >> 7) == 4 && (quiet >> 7) == 1 && loud > mid && mid > quiet,
                "30 percent keeps sources [127,64,10] ordered as CC7 [8,4,1]")) return 0;
    volume_percent = 1;
    if (!expect(master_scaled_volume(1U << 7) == 128U && (master_scaled_volume(127U << 7) >> 7) == 1U &&
                master_scaled_volume(5) < 128U,
                "non-silent CC7 sources clamp to CC7 1; CC39-only sources are not raised")) return 0;
    is_muted = true;
    volume_percent = 100;
    if (!expect(master_scaled_volume(16383) == 0 && master_scaled_volume(1U << 7) == 0,
                "mute emits zero despite the minimum clamp")) return 0;
    is_muted = false;
    return 1;
}

static int test_mute_unmute_restores_sources(void)
{
    load_host_song("mute", false);
    memset(channel_state, 0, sizeof(channel_state));
    set_source_sends(channel_state, 100, 40, 0);
    volume_percent = 100; is_muted = false; reverb_percent = 35;
    static const uint8_t cc7[] = {0xB0,7,100}, cc39[] = {0xB0,39,0}, cc11[] = {0xB0,11,80}, cc2[] = {0xB0,2,60};
    const uint8_t *events[] = {cc7, cc39, cc11, cc2};
    for (size_t i = 0; i < 4; ++i) {
        music_event_t event = {.length = 3, .message = events[i]};
        apply_event(&event);
    }
    player_command_t command = {.type = CMD_VOLUME, .volume = 100, .muted = true};
    memcpy(command.music_id, "mute", sizeof("mute"));
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK && uart_records[0].bytes[2] == 0 &&
                uart_records[2].bytes[2] == 0 && channel_state[0].cc[7] == 100,
                "mute sends zero but keeps source CC7")) return 0;
    command.muted = false;
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK && uart_record_count == 32 &&
                uart_records[0].bytes[1] == 7 && uart_records[0].bytes[2] == 100 &&
                uart_records[1].bytes[2] == 0 && uart_records[2].bytes[2] == 127,
                "unmute restores per-channel source CC7/39")) return 0;
    for (size_t i = 0; i < uart_record_count; ++i)
        if (!expect(uart_records[i].bytes[1] == 7 || uart_records[i].bytes[1] == 39,
                    "volume never rewrites CC11, CC2 or CC91")) return 0;
    uint8_t sends[16];
    reverb_profile(channel_state, reverb_percent, sends);
    return expect(channel_state[0].cc[11] == 80 && channel_state[0].cc[2] == 60 &&
                  sends[0] == 100 && sends[1] == 40 && sends[2] == 0 && sends[3] == 44,
                  "CC11/CC2 sources and the CC91 profile survive mute/unmute");
}

static int test_keyboard_after_song_uses_baseline(void)
{
    load_host_song("keys", false);
    set_source_sends(channel_state, 100, 40, 0);
    channel_state[0].cc[7] = 20; channel_state[0].cc_valid[7] = true;
    reverb_percent = 35; volume_percent = 100; is_muted = false;
    public_status.state = MUSIC_PLAYER_COMPLETED;
    /* LOAD's baseline preamble: fail on the last CC91 so the stub buffer is not freed. */
    uint8_t fake_container[MUSIC_FORMAT_HEADER_SIZE] = {0};
    player_command_t load = {.type = CMD_LOAD, .buffer = fake_container, .size = sizeof(fake_container)};
    reset_uart();
    fail_uart_at = 47;
    if (!expect(process_request(&load) != ESP_OK && uart_record_count == 47 &&
                uart_records[32].bytes[1] == 91 && uart_records[32].bytes[2] == 44 &&
                uart_records[33].bytes[2] == 44 && uart_records[0].bytes[2] == 127,
                "LOAD preamble uses baseline sends, not the previous song's CC91")) return 0;
    player_command_t command = {.type = CMD_RESET};
    memcpy(command.music_id, "keys", sizeof("keys"));
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK, "stop/reset after a song succeeds")) return 0;
    command = (player_command_t){.type = CMD_REVERB, .reverb = 35};
    memcpy(command.music_id, "keys", sizeof("keys"));
    reset_uart();
    if (!expect(process_request(&command) == ESP_OK && uart_record_count == 16 &&
                uart_records[0].bytes[2] == 44 && uart_records[1].bytes[2] == 44 &&
                uart_records[2].bytes[2] == 44,
                "keyboard-only reverb after a song uses the baseline vector")) return 0;
    command = (player_command_t){.type = CMD_VOLUME, .volume = 100};
    memcpy(command.music_id, "keys", sizeof("keys"));
    reset_uart();
    return expect(process_request(&command) == ESP_OK && uart_records[0].bytes[2] == 127,
                  "keyboard-only volume after a song does not inherit the song's CC7");
}

int main(void)
{
    uint8_t boot_sends[16];
    reverb_profile(NULL, reverb_percent, boot_sends);
    int ok = expect(reverb_percent == 35 && boot_sends[0] == 44 && boot_sends[15] == 44,
                    "firmware starts at the 35 percent default with baseline send 44");
    if (ok) ok = test_resource_protocol_golden_vectors();
    if (ok) ok = test_catalog4_wire_and_sparse_coverage();
    if (ok) ok = test_resource_catalog_v2_v3_covers_program_changes();
    if (ok) ok = test_resource_fail_closed_states();
    if (ok) ok = test_controls_are_blocked_during_resource_preload();
    if (ok) ok = test_prepare_then_fresh_query_gates_notes_and_recording();
    if (ok) ok = test_new_song_load_invalidates_old_resource_plan();
    if (ok) ok = test_fm_voice_config_and_restore();
    if (ok) ok = test_volume_without_song();
    if (ok) ok = test_global_reverb_without_song();
    if (ok) ok = test_capture_failure_disarms_recording();
    if (ok) ok = test_capture_status_poll_is_rate_limited();
    if (ok) ok = test_loaded_reverb_and_midi_resets();
    if (ok) ok = test_raw_stream_reverb_and_reset_overrides();
    if (ok) ok = test_all_volumes_precede_restored_notes();
    if (ok) ok = test_load_uart_failure_does_not_commit_ready();
    if (ok) ok = test_long_sysex_and_system_messages_are_forwarded_whole();
    if (ok) ok = test_raw_decoder_tracks_running_status_and_realtime_inside_sysex();
    if (ok) ok = test_extended_resume_restores_sustain_held_notes();
    if (ok) ok = test_seek_restores_pcm_program_per_note();
    if (ok) ok = test_reverb_profile_mapping();
    if (ok) ok = test_in_song_cc91_keeps_other_channels();
    if (ok) ok = test_seek_and_restart_restore_profiles_before_notes();
    if (ok) ok = test_volume_taper();
    if (ok) ok = test_mute_unmute_restores_sources();
    if (ok) ok = test_keyboard_after_song_uses_baseline();
    if (ok) ok = test_live_ch15_loads_timbre_and_selects_it_without_a_song();
    if (!ok) return 1;
    puts("PASS: production music_player.c host regression (FM actual/pending banks, program changes, seek/reset restore, CC91 proportional profile, volume taper, recording, SysEx)");
    return 0;
}
