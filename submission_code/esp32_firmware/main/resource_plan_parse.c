#include <stdlib.h>
#include <string.h>

#include "esp_heap_caps.h"
#include "resource_plan_parse.h"

#define SAMPLE_ID_MAX 16383U
#define SAMPLE_COUNT_MAX 16383U
#define SAMPLE_CSV_MAX 100000U

bool resource_plan_parse_sample_csv(const char *p,size_t length,
                                    uint16_t **out,size_t *count)
{
    if(!out || !count) return false;
    *out=NULL; *count=0;
    if(!p || length>SAMPLE_CSV_MAX) return false;
    if(length==0) return true;
    size_t n=0;
    for(size_t i=0;i<length;i++) if(p[i]==',') n++;
    n++;
    if(n>SAMPLE_COUNT_MAX) return false;
    uint16_t *ids=n?heap_caps_malloc(n*sizeof(uint16_t),MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT):NULL;
    if(n && !ids) return false;
    size_t at=0; uint32_t value=0; bool have=false; size_t digits=0;
    for(size_t i=0;i<=length;i++) {
        char c=i<length?p[i]:',';
        if(c>='0' && c<='9') {
            uint8_t d=(uint8_t)(c-'0');
            if(value>(SAMPLE_ID_MAX-d)/10U) { free(ids); return false; }
            value=value*10U+d; have=true; digits++;
        } else if(c==',') {
            if(!have || (digits>1U && p[i-digits]=='0') || at>=n || value>SAMPLE_ID_MAX ||
               (at && value<=ids[at-1])) { free(ids); return false; }
            ids[at++]=(uint16_t)value; value=0; have=false; digits=0;
        } else { free(ids); return false; }
    }
    if(at!=n) { free(ids); return false; }
    *out=ids; *count=n; return true;
}

bool resource_plan_parse_crc32(const char *s,uint32_t *crc)
{
    if(!s || !crc || strlen(s)!=8) return false;
    uint32_t value=0;
    for(size_t i=0;i<8;i++) {
        char c=s[i]; uint8_t d;
        if(c>='0'&&c<='9') d=(uint8_t)(c-'0');
        else if(c>='a'&&c<='f') d=(uint8_t)(c-'a'+10);
        else return false;
        value=(value<<4)|d;
    }
    *crc=value; return true;
}
