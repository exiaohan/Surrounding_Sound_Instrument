#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "lwip/sockets.h"
#include "esp_crc.h"
#include "esp_heap_caps.h"
#include "esp_http_server.h"
#include "esp_random.h"
#include "esp_timer.h"
#include "app_config.h"
#include "audio_capture.h"
#include "audio_transport.h"
#include "http_startup_cleanup.h"
#include "music_player.h"
#include "resource_plan_parse.h"
#include "wifi_ap.h"
#include "http_api.h"

#define CHUNK_SIZE 16384
#define JSON_LIMIT (128U * 1024U)
#define CACHE_SIZE 64
#define RESPONSE_SIZE 1200

typedef struct { char key[40], text[160]; enum { STR, NUM, BOOL, NIL } kind; uint64_t number; } field_t;
typedef struct { field_t fields[12]; size_t count; } object_t;
typedef struct { char id[64], uri[120], response[RESPONSE_SIZE]; uint32_t body_crc; size_t body_size; } cached_t;
static const char *sample_csv_value;
static size_t sample_csv_length;
static httpd_handle_t server;
static esp_err_t configure_socket(httpd_handle_t handle, int fd) {
    (void)handle;
    int enabled=1;
    return setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled)) == 0 ? ESP_OK : ESP_FAIL;
}
static char boot_id[24];
static cached_t *cache;
static size_t cache_next;
static struct {
    char id[40], create_request[64], music_id[40];
    uint8_t *data;
    size_t size, received;
    uint32_t crc;
    int64_t touched;
    bool committed;
} upload;

/* Strict, small flat JSON reader. This protocol has no nested request objects
 * or escaped text. Identifiers are ASCII, never interpolated unchecked. */
static void ws(const char **p) { while (**p == ' ' || **p == '\r' || **p == '\n' || **p == '\t') ++*p; }
static bool string_read(const char **p, char *dst, size_t cap) {
    if (*(*p)++ != '"') return false;
    size_t n=0;
    while (**p && **p != '"') {
        unsigned char c=*(*p)++;
        if (c < 32 || c > 126 || c == '\\' || n+1 >= cap) return false;
        dst[n++]=c;
    }
    if (**p != '"') return false;
    ++*p; dst[n]=0; return true;
}
static bool parse(const char *p, object_t *o) {
    memset(o,0,sizeof(*o)); sample_csv_value=NULL; sample_csv_length=0; ws(&p);
    if (*p++ != '{') return false;
    ws(&p); if (*p == '}') { ++p; ws(&p); return !*p; }
    for (;;) {
        if (o->count >= 12) return false;
        field_t *f=&o->fields[o->count];
        if (!string_read(&p,f->key,sizeof(f->key))) return false;
        for(size_t i=0;i<o->count;i++) if(!strcmp(o->fields[i].key,f->key)) return false;
        ws(&p); if(*p++ != ':') return false; ws(&p);
        if(!strcmp(f->key,"sample_ids")) {
            if(*p++!='"') return false;
            sample_csv_value=p; sample_csv_length=0;
            while(*p && *p!='"') {
                if(!((*p>='0'&&*p<='9')||*p==',')) return false;
                ++sample_csv_length; ++p;
            }
            if(*p!='"' || sample_csv_length>MUSIC_PLAYER_SAMPLE_CSV_MAX) return false;
            ++p; f->kind=STR; f->text[0]='\0';
        }
        else if (*p == '"') { f->kind=STR; if(!string_read(&p,f->text,sizeof(f->text))) return false; }
        else if (!strncmp(p,"true",4)) { f->kind=BOOL; f->number=1; p+=4; }
        else if (!strncmp(p,"false",5)) { f->kind=BOOL; f->number=0; p+=5; }
        else if (!strncmp(p,"null",4)) { f->kind=NIL; p+=4; }
        else {
            if (*p < '0' || *p > '9' || (*p == '0' && p[1] >= '0' && p[1] <= '9')) return false;
            char *end; errno=0; f->number=strtoull(p,&end,10);
            if(errno || end==p) return false;
            p=end; f->kind=NUM;
        }
        o->count++; ws(&p);
        if(*p == '}') { ++p; ws(&p); return !*p; }
        if(*p++ != ',') return false;
        ws(&p);
    }
}
static field_t *get(object_t *o,const char *key) { for(size_t i=0;i<o->count;i++) if(!strcmp(o->fields[i].key,key)) return &o->fields[i]; return NULL; }
static const char *str(object_t *o,const char *key) { field_t *f=get(o,key); return f && f->kind==STR ? f->text : NULL; }
static bool num(object_t *o,const char *key,uint64_t *out) { field_t *f=get(o,key); if(!f || f->kind!=NUM) return false; *out=f->number; return true; }
static bool boolean(object_t *o,const char *key,bool *out) { field_t *f=get(o,key); if(!f || f->kind!=BOOL) return false; *out=f->number; return true; }
static bool identifier(const char *s) {
    if(!s || !*s || strlen(s)>=64) return false;
    for(;*s;s++) if(!((*s>='a'&&*s<='z')||(*s>='A'&&*s<='Z')||(*s>='0'&&*s<='9')||*s=='_'||*s=='-')) return false;
    return true;
}
static esp_err_t send_json(httpd_req_t *r,const char *s) { httpd_resp_set_type(r,"application/json"); httpd_resp_set_hdr(r,"Cache-Control","no-store"); return httpd_resp_sendstr(r,s); }
static esp_err_t error(httpd_req_t *r,const char *status,const char *code) {
    char b[192]; snprintf(b,sizeof(b),"{\"error\":\"%s\",\"message\":\"%s\"}",code,code);
    httpd_resp_set_status(r,status);
    /* Body may not have been consumed (busy/invalid chunk); don't let cleanup
     * block control requests draining an untrusted body. */
    httpd_resp_set_hdr(r,"Connection","close");
    esp_err_t ret=send_json(r,b); shutdown(httpd_req_to_sockfd(r),SHUT_RD); return ret;
}
static bool receive(httpd_req_t *r,uint8_t *out,size_t n) {
    int64_t end=esp_timer_get_time()+3000000;
    for(size_t done=0;done<n;) {
        if(esp_timer_get_time()>end) return false;
        int got=httpd_req_recv(r,(char*)out+done,n-done);
        if(got==HTTPD_SOCK_ERR_TIMEOUT) continue;
        if(got<=0) return false;
        done+=got;
    }
    return true;
}
static bool header_number(httpd_req_t *r,const char *name,uint64_t *value) {
    char h[24]; size_t n=httpd_req_get_hdr_value_len(r,name);
    if(!n || n>=sizeof(h) || httpd_req_get_hdr_value_str(r,name,h,sizeof(h))!=ESP_OK) return false;
    for(size_t i=0;i<n;i++) if(h[i]<'0'||h[i]>'9') return false;
    char *end; errno=0; *value=strtoull(h,&end,10); return !errno && !*end;
}
static void status_json(char *b,size_t cap) {
    music_player_status_t s={0}; music_player_get_status(&s);
    snprintf(b,cap,"{\"boot_id\":\"%s\",\"music_id\":\"%s\",\"state\":\"%s\","
        "\"position_us\":%" PRIu64 ",\"duration_us\":%" PRIu64 ",\"volume\":%u,\"muted\":%s,\"reverb\":%u,"
        "\"record_enabled\":%s,\"capture_active\":%s,\"recording_id\":\"%s\",\"pending_audio_bytes\":%" PRIu32 ","
        "\"seek_backward_allowed\":%s,\"seek_supported\":%s,\"error\":\"%s\","
        "\"resources_state\":\"%s\",\"resources_music_id\":\"%s\",\"resources_catalog_id\":%u,\"resource_ids\":\"%s\",\"sample_count\":%" PRIu32 ",\"sample_crc32\":\"%08" PRIx32 "\",\"plan_flags\":%u,\"resources_error\":\"%s\"," 
        "\"fm_voices\":[{\"channel\":1,\"bank\":%u,\"program\":%u},{\"channel\":2,\"bank\":%u,\"program\":%u}]}",boot_id,s.music_id,music_player_state_name(s.state),
        s.position_us,s.duration_us,s.volume,s.muted?"true":"false",s.reverb,s.record_enabled?"true":"false",
        s.capture_active?"true":"false",s.recording_id,s.pending_audio_bytes,s.seek_backward_allowed?"true":"false",s.seek_supported?"true":"false",s.error,
        s.resources_state,s.resources_music_id,s.resources_catalog_id,s.resource_ids,s.sample_count,s.sample_crc32,s.plan_flags,s.resources_error,
        s.fm_bank[0],s.fm_program[0],s.fm_bank[1],s.fm_program[1]);
}
static void expire_upload(void) {
    if(upload.data && esp_timer_get_time()-upload.touched>120000000) {
        free(upload.data); memset(&upload,0,sizeof(upload));
    }
}
static void upload_json(char *b,size_t cap) {
    snprintf(b,cap,"{\"upload_id\":\"%s\",\"received\":%u,\"size\":%u,\"state\":\"%s\",\"music_id\":\"%s\"}",
        upload.id,(unsigned)upload.received,(unsigned)upload.size,upload.committed?"ready":"receiving",upload.music_id);
}
static esp_err_t get_handler(httpd_req_t *r) {
    char b[RESPONSE_SIZE]; expire_upload();
    if(!strcmp(r->uri,"/api/info")) {
        snprintf(b,sizeof(b),"{\"protocol_version\":2,\"boot_id\":\"%s\",\"device_id\":\"%s\",\"device_name\":\"%s\","
            "\"max_file_size\":%u,\"chunk_size\":16384,\"audio_port\":8081,\"sample_rate\":44100,\"sample_bits\":16,\"channels\":2,"
            "\"capabilities\":{\"midi\":true,\"midi_extended\":true,\"volume\":true,\"reverb\":true,\"recording\":true,\"audio_batch\":true,\"fm_voice\":true,\"resource_prepare\":true,\"resource_catalog4\":true}}",boot_id,wifi_ap_device_id(),wifi_ap_device_name(),(unsigned)APP_MAX_FILE_SIZE);
    } else if(!strcmp(r->uri,"/api/status") || !strcmp(r->uri,"/api/v2/status")) status_json(b,sizeof(b));
    else if(!strncmp(r->uri,"/api/v2/uploads/",16)) {
        if(strcmp(r->uri+16,upload.id)) return error(r,"404 Not Found","UPLOAD_NOT_FOUND");
        upload.touched=esp_timer_get_time(); upload_json(b,sizeof(b));
    } else if(!strncmp(r->uri,"/api/v2/recordings/",19)) {
        /* Metadata serialization supplied by audio module below. */
        return audio_transport_http_metadata(r,r->uri+19);
    } else return error(r,"404 Not Found","NOT_FOUND");
    return send_json(r,b);
}
static esp_err_t put_handler(httpd_req_t *r) {
    expire_upload();
    char id[40]; unsigned index; int parsed=0;
    if(sscanf(r->uri,"/api/v2/uploads/%39[^/]/chunks/%u%n",id,&index,&parsed)!=2 || r->uri[parsed]) return error(r,"404 Not Found","NOT_FOUND");
    if(strcmp(id,upload.id)||!upload.data||upload.committed) return error(r,"409 Conflict","UPLOAD_NOT_RECEIVING");
    uint64_t offset,crc;
    if(!r->content_len||r->content_len>CHUNK_SIZE || !header_number(r,"X-Offset",&offset) || !header_number(r,"X-CRC32",&crc) || crc>UINT32_MAX ||
       offset!=(uint64_t)index*CHUNK_SIZE || offset>upload.size || r->content_len>upload.size-offset ||
       (r->content_len != CHUNK_SIZE && offset+r->content_len != upload.size)) return error(r,"400 Bad Request","INVALID_CHUNK");
    if(offset>upload.received || (offset<upload.received && offset+r->content_len>upload.received)) return error(r,"409 Conflict","OFFSET_MISMATCH");
    uint8_t *chunk=heap_caps_malloc(r->content_len,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(!chunk) return error(r,"503 Service Unavailable","NO_MEMORY");
    if(!receive(r,chunk,r->content_len)) { free(chunk); return error(r,"408 Request Timeout","RECEIVE_TIMEOUT"); }
    bool valid=esp_crc32_le(0,chunk,r->content_len)==crc;
    if(valid && offset<upload.received) valid=!memcmp(upload.data+offset,chunk,r->content_len);
    if(!valid) { free(chunk); return error(r,"422 Unprocessable Entity","CHUNK_CRC_OR_IDENTITY"); }
    if(offset==upload.received) { memcpy(upload.data+offset,chunk,r->content_len); upload.received+=r->content_len; }
    free(chunk); upload.touched=esp_timer_get_time(); char b[256]; upload_json(b,sizeof(b)); return send_json(r,b);
}
static esp_err_t delete_handler(httpd_req_t *r) {
    expire_upload();
    if (strncmp(r->uri,"/api/v2/uploads/",16) || strcmp(r->uri+16,upload.id))
        return error(r,"404 Not Found","UPLOAD_NOT_FOUND");
    if (upload.committed) return error(r,"409 Conflict","UPLOAD_ALREADY_COMMITTED");
    free(upload.data); memset(&upload,0,sizeof(upload));
    return send_json(r,"{\"state\":\"cancelled\"}");
}
static esp_err_t post_handler(httpd_req_t *r) {
    if(!strcmp(r->uri,"/api/upload")) return error(r,"410 Gone","RAW_UPLOAD_DISABLED");
    if(!r->content_len||r->content_len>JSON_LIMIT) return error(r,"400 Bad Request","INVALID_BODY_SIZE");
    char *body=heap_caps_malloc((size_t)r->content_len+1U,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(!body) return error(r,"503 Service Unavailable","NO_MEMORY");
    if(!receive(r,(uint8_t*)body,r->content_len)) { free(body); return error(r,"408 Request Timeout","RECEIVE_TIMEOUT"); }
#define POST_ERROR(status,code) do { free(body); return error(r,status,code); } while(0)
    body[r->content_len]=0; object_t o;
    if(strlen(body)!=r->content_len || !parse(body,&o)) POST_ERROR("400 Bad Request","INVALID_JSON");
    const char *request=str(&o,"request_id"), *music=str(&o,"music_id");
    if (music && !*music) music=NULL;
    if(!identifier(request)) POST_ERROR("400 Bad Request","REQUEST_ID_REQUIRED");
    uint32_t body_crc=esp_crc32_le(0,(const uint8_t*)body,r->content_len);
    for(size_t i=0;i<CACHE_SIZE;i++) if(!strcmp(cache[i].id,request)) {
        if(strcmp(cache[i].uri,r->uri)||cache[i].body_crc!=body_crc||cache[i].body_size!=r->content_len) POST_ERROR("409 Conflict","REQUEST_ID_REUSED");
        char cached_response[RESPONSE_SIZE]; snprintf(cached_response,sizeof(cached_response),"%s",cache[i].response); free(body);
        return send_json(r,cached_response);
    }
    expire_upload(); char b[RESPONSE_SIZE]; esp_err_t ret=ESP_OK;
    if(!strcmp(r->uri,"/api/v2/uploads")) {
        uint64_t size,crc; music_player_status_t s; music_player_get_status(&s);
        if(s.state==MUSIC_PLAYER_PLAYING||s.state==MUSIC_PLAYER_PAUSED||s.capture_active||upload.data||!strcmp(s.resources_state,"preparing")) POST_ERROR("409 Conflict","DEVICE_BUSY");
        if(!num(&o,"size",&size)||size<24||size>APP_MAX_FILE_SIZE||!num(&o,"crc32",&crc)||crc>UINT32_MAX) POST_ERROR("400 Bad Request","INVALID_UPLOAD");
        uint8_t *buffer=heap_caps_malloc(size,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
        if(!buffer) POST_ERROR("503 Service Unavailable","NO_PSRAM");
        memset(&upload,0,sizeof(upload)); upload.data=buffer; upload.size=size; upload.crc=crc;
        snprintf(upload.id,sizeof(upload.id),"u%08" PRIx32,esp_random());
        snprintf(upload.create_request,sizeof(upload.create_request),"%s",request);
        upload.touched=esp_timer_get_time(); upload_json(b,sizeof(b));
    } else if(!strncmp(r->uri,"/api/v2/uploads/",16)) {
        char id[40]; int end=0;
        if(sscanf(r->uri,"/api/v2/uploads/%39[^/]/commit%n",id,&end)!=1||!end||r->uri[end]||strcmp(id,upload.id)) POST_ERROR("404 Not Found","UPLOAD_NOT_FOUND");
        if(!upload.committed) {
            if(!upload.data||upload.received!=upload.size) POST_ERROR("409 Conflict","UPLOAD_INCOMPLETE");
            if(esp_crc32_le(0,upload.data,upload.size)!=upload.crc) POST_ERROR("422 Unprocessable Entity","FILE_CRC_MISMATCH");
            snprintf(upload.music_id,sizeof(upload.music_id),"m%08" PRIx32,esp_random());
            ret=music_player_load_owned(upload.data,upload.size,upload.music_id);
            /* The player owns the buffer now unless it rejected the arguments. */
            if(ret!=ESP_ERR_INVALID_ARG) upload.data=NULL;
            if(ret!=ESP_OK) { if(upload.data) { free(upload.data); upload.data=NULL; } memset(&upload,0,sizeof(upload)); POST_ERROR("422 Unprocessable Entity","MUSIC_VALIDATION_OR_BUSY"); }
            upload.committed=true;
        }
        upload_json(b,sizeof(b));
    } else {
        if(music && *music && !identifier(music)) POST_ERROR("400 Bad Request","INVALID_MUSIC_ID");
        if (!strncmp(r->uri,"/api/v2/playback",16) && !music)
            POST_ERROR("400 Bad Request","MUSIC_ID_REQUIRED");
        if(!strcmp(r->uri,"/api/v2/resources/prepare")) {
            uint64_t catalog; const char *csv=str(&o,"resource_ids"); uint16_t ids[MUSIC_PLAYER_RESOURCE_IDS_MAX]; size_t count=0;
            if(!music || !num(&o,"catalog_id",&catalog) || catalog>UINT16_MAX || csv==NULL || strlen(csv)>=MUSIC_PLAYER_RESOURCE_CSV_MAX)
                POST_ERROR("400 Bad Request","INVALID_RESOURCE_PLAN");
            if(*csv) {
                const char *p=csv; uint32_t previous=0;
                while(*p) {
                    if(count>=MUSIC_PLAYER_RESOURCE_IDS_MAX || *p<'0'||*p>'9') POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS");
                    uint32_t value=0;
                    do { uint32_t digit=(uint32_t)(*p-'0'); if(value>(159U-digit)/10U) POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS"); value=value*10U+digit; ++p; } while(*p>='0'&&*p<='9');
                    if(count && value<=previous) POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS");
                    ids[count++]=(uint16_t)value; previous=value;
                    if(*p==',') { ++p; if(!*p) POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS"); }
                    else if(*p) POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS");
                }
            }
            bool has_sample_ids=get(&o,"sample_ids")!=NULL, has_sample_crc=get(&o,"sample_crc32")!=NULL, has_flags=get(&o,"plan_flags")!=NULL;
            if(catalog==MUSIC_PLAYER_CATALOG_SPARSE) {
                uint16_t *sample_ids=NULL; size_t sample_count=0; uint32_t sample_crc; uint64_t flags;
                if(!has_sample_ids || !has_sample_crc || !num(&o,"plan_flags",&flags) || flags>3U ||
                   !resource_plan_parse_crc32(str(&o,"sample_crc32"),&sample_crc) ||
                   !resource_plan_parse_sample_csv(sample_csv_value,sample_csv_length,&sample_ids,&sample_count)) POST_ERROR("400 Bad Request","INVALID_SAMPLE_PLAN");
                ret=music_player_prepare_sparse_resources(music,ids,count,sample_ids,sample_count,sample_crc,(uint8_t)flags);
                free(sample_ids);
            } else {
                if(has_sample_ids || has_sample_crc || has_flags || catalog<1U || catalog>3U)
                    POST_ERROR("400 Bad Request","INVALID_RESOURCE_PLAN");
                ret=music_player_prepare_resources(music,(uint16_t)catalog,ids,count);
            }
            if(ret!=ESP_OK) POST_ERROR("409 Conflict","RESOURCE_PREPARE_REJECTED");
            status_json(b,sizeof(b));
        } else if(!strcmp(r->uri,"/api/v2/ch15/live")) {
            /* Live keyboard timbre on CH15; needs no uploaded song. */
            const char *csv=str(&o,"resource_ids"); uint16_t ids[MUSIC_PLAYER_RESOURCE_IDS_MAX]; size_t count=0;
            uint64_t msb,lsb,program,flags; uint32_t sample_crc; uint16_t *sample_ids=NULL; size_t sample_count=0;
            if(!csv || !*csv || strlen(csv)>=MUSIC_PLAYER_RESOURCE_CSV_MAX || !num(&o,"bank_msb",&msb) ||
               !num(&o,"plan_flags",&flags) || flags>3U ||
               !num(&o,"bank_lsb",&lsb) || !num(&o,"program",&program) || msb>127U || lsb>127U || program>127U ||
               !resource_plan_parse_crc32(str(&o,"sample_crc32"),&sample_crc) ||
               !resource_plan_parse_sample_csv(sample_csv_value,sample_csv_length,&sample_ids,&sample_count))
                POST_ERROR("400 Bad Request","INVALID_LIVE_CH15");
            for(const char *p=csv;*p;) {
                uint32_t value=0;
                if(count>=MUSIC_PLAYER_RESOURCE_IDS_MAX || *p<'0' || *p>'9') { free(sample_ids); POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS"); }
                while(*p>='0' && *p<='9' && value<=159U) { value=value*10U+(uint32_t)(*p-'0'); ++p; }
                if(value>159U || (count && value<=ids[count-1])) { free(sample_ids); POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS"); }
                ids[count++]=(uint16_t)value;
                if(*p==',') ++p; else if(*p) { free(sample_ids); POST_ERROR("400 Bad Request","INVALID_RESOURCE_IDS"); }
            }
            ret=music_player_set_live_ch15(ids,count,sample_ids,sample_count,sample_crc,(uint8_t)flags,(uint8_t)msb,(uint8_t)lsb,(uint8_t)program);
            free(sample_ids);
            if(ret==ESP_ERR_INVALID_STATE) POST_ERROR("409 Conflict","DEVICE_BUSY");
            if(ret!=ESP_OK) POST_ERROR("400 Bad Request","INVALID_LIVE_CH15");
            status_json(b,sizeof(b));
        } else if(!strcmp(r->uri,"/api/v2/fm/voice")) {
            uint64_t channel, bank, program;
            if(!num(&o,"channel",&channel)||!num(&o,"bank",&bank)||
               !num(&o,"program",&program)||
               !music_player_fm_voice_valid(channel,bank,program))
                POST_ERROR("400 Bad Request","INVALID_FM_VOICE");
            ret=music_player_set_fm_voice((uint8_t)channel,(uint8_t)bank,(uint8_t)program);
        } else if(!strcmp(r->uri,"/api/v2/playback")) {
            if (upload.data) POST_ERROR("409 Conflict","UPLOAD_ACTIVE");
            ret=music_player_start(music);
        }
        else if(!strcmp(r->uri,"/api/v2/playback/pause")) ret=music_player_pause(music);
        else if(!strcmp(r->uri,"/api/v2/playback/resume")) ret=music_player_resume(music);
        else if(!strcmp(r->uri,"/api/v2/playback/reset")) ret=music_player_reset(music);
        else if(!strcmp(r->uri,"/api/v2/playback/seek")) {
            uint64_t target; if(!num(&o,"target_us",&target)) POST_ERROR("400 Bad Request","TARGET_REQUIRED");
            ret=music_player_seek(music,target);
        } else if(!strcmp(r->uri,"/api/v2/volume")) {
            uint64_t volume; bool muted;
            if(!num(&o,"volume",&volume)||volume>100||!boolean(&o,"muted",&muted)) POST_ERROR("400 Bad Request","INVALID_VOLUME");
            ret=music_player_set_volume(music,volume,muted);
        } else if(!strcmp(r->uri,"/api/v2/reverb")) {
            uint64_t reverb;
            if(!num(&o,"reverb",&reverb)||reverb>100) POST_ERROR("400 Bad Request","INVALID_REVERB");
            ret=music_player_set_reverb((uint8_t)reverb);
        } else if(!strcmp(r->uri,"/api/v2/recording")) {
            bool enabled; if(!boolean(&o,"enabled",&enabled)) POST_ERROR("400 Bad Request","ENABLED_REQUIRED");
            ret=music_player_set_recording(music,enabled);
        } else POST_ERROR("404 Not Found","NOT_FOUND");
        if(ret!=ESP_OK) POST_ERROR("409 Conflict",ret==ESP_ERR_TIMEOUT?"CONTROL_TIMEOUT_QUERY_STATUS":"CONTROL_REJECTED");
        status_json(b,sizeof(b));
    }
    cached_t *entry=&cache[cache_next++ % CACHE_SIZE];
    if (strlen(r->uri) >= sizeof(entry->uri)) POST_ERROR("400 Bad Request","URI_TOO_LONG");
    snprintf(entry->id,sizeof(entry->id),"%s",request);
    memcpy(entry->uri,r->uri,strlen(r->uri)+1);
    entry->body_crc=body_crc; entry->body_size=r->content_len;
    snprintf(entry->response,sizeof(entry->response),"%s",b);
    free(body);
#undef POST_ERROR
    return send_json(r,b);
}

esp_err_t http_api_start(void) {
    if(server!=NULL || cache!=NULL) return ESP_ERR_INVALID_STATE;
    snprintf(boot_id,sizeof(boot_id),"%08" PRIx32 "%08" PRIx32,esp_random(),esp_random());
    cache=heap_caps_calloc(CACHE_SIZE,sizeof(cached_t),MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(!cache) return ESP_ERR_NO_MEM;
    httpd_config_t config=HTTPD_DEFAULT_CONFIG();
    config.server_port=APP_HTTP_PORT; config.stack_size=12288; config.max_uri_handlers=4;
    config.max_open_sockets=5; config.lru_purge_enable=true;
    config.recv_wait_timeout=2; config.send_wait_timeout=2; config.uri_match_fn=httpd_uri_match_wildcard;
    config.keep_alive_enable=true; config.open_fn=configure_socket;
    esp_err_t ret=httpd_start(&server,&config);
    if(ret!=ESP_OK) { free(cache); cache=NULL; return ret; }
    const httpd_uri_t routes[]={
        {.uri="/*",.method=HTTP_GET,.handler=get_handler},
        {.uri="/*",.method=HTTP_POST,.handler=post_handler},
        {.uri="/*",.method=HTTP_PUT,.handler=put_handler},
        {.uri="/*",.method=HTTP_DELETE,.handler=delete_handler}
    };
    for(size_t i=0;i<4;i++) {
        ret=httpd_register_uri_handler(server,&routes[i]);
        if(ret!=ESP_OK) {
            /* Do not leave a partially registered server or its PSRAM cache
             * behind when startup fails. main() treats this as fatal, but the
             * cleanup also keeps retries and host fault injection well-defined. */
            void *cache_memory=cache;
            esp_err_t stop_ret=http_startup_stop_and_release(
                &server, &cache_memory);
            cache=cache_memory;
            if(stop_ret!=ESP_OK) {
                /* Keep both the live handle and its cache. A later start is
                 * rejected above, preventing a retry from freeing memory
                 * still reachable by the old server task. */
                ESP_LOGE("HTTP_API", "Failed to stop partially registered server: %s",
                         esp_err_to_name(stop_ret));
            }
            return ret;
        }
    }
    return ESP_OK;
}
