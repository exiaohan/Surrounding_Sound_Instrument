#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_heap_caps.h"
#include "resource_plan_parse.h"

static int fail_allocation;
void *heap_caps_malloc(size_t size,unsigned caps) { (void)caps; if(fail_allocation) return NULL; return malloc(size); }
void *heap_caps_calloc(size_t n,size_t size,unsigned caps) { (void)caps; return calloc(n,size); }
void heap_caps_free(void *p) { free(p); }
static int expect(int ok,const char *message) { if(!ok) fprintf(stderr,"FAIL: %s\n",message); return ok; }

int main(void)
{
    uint16_t *ids=NULL; size_t count=99; uint32_t crc=0;
    if(!expect(resource_plan_parse_sample_csv("",0,&ids,&count) && ids==NULL && count==0,"empty sample plan is valid")) return 1;
    if(!expect(resource_plan_parse_sample_csv("0,30,7415,16383",15,&ids,&count) && count==4 && ids[3]==16383,"sorted unique sparse IDs include the 14-bit maximum")) return 1;
    free(ids); ids=NULL;
    if(!expect(!resource_plan_parse_sample_csv("1,1",3,&ids,&count),"duplicate sample IDs are rejected")) return 1;
    if(!expect(!resource_plan_parse_sample_csv("2,1",3,&ids,&count),"unsorted sample IDs are rejected")) return 1;
    if(!expect(!resource_plan_parse_sample_csv("01",2,&ids,&count),"noncanonical leading zero is rejected")) return 1;
    if(!expect(!resource_plan_parse_sample_csv("16384",5,&ids,&count),"sample IDs above 16383 are rejected")) return 1;
    if(!expect(!resource_plan_parse_sample_csv("1,,2",4,&ids,&count),"empty CSV fields are rejected")) return 1;
    fail_allocation=1;
    if(!expect(!resource_plan_parse_sample_csv("0",1,&ids,&count) && ids==NULL,"allocation failure leaves no caller-owned sample array")) return 1;
    fail_allocation=0;
    if(!expect(resource_plan_parse_crc32("58c223be",&crc) && crc==0x58c223beU,"CRC accepts exactly eight lowercase hexadecimal digits")) return 1;
    if(!expect(!resource_plan_parse_crc32("58C223BE",&crc) && !resource_plan_parse_crc32("58c223b",&crc),"CRC rejects uppercase or wrong-width text")) return 1;

    size_t cap=100000U; char *csv=malloc(cap); if(!csv) return 1; size_t used=0;
    for(unsigned i=1;i<=16383U;i++) used+=(size_t)snprintf(csv+used,cap-used,"%s%u",i==1?"":",",i);
    if(!expect(used<cap && resource_plan_parse_sample_csv(csv,used,&ids,&count) && count==16383U && ids[count-1]==16383U,
               "128 KiB HTTP contract supports the maximum selected sample count without fixed command storage")) return 1;
    free(ids); free(csv);
    puts("PASS: production resource plan CSV and CRC validation (empty, bounds, order, allocation failure, max-size list)");
    return 0;
}
