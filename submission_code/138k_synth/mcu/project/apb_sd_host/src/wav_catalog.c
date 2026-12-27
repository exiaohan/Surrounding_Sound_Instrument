#include "wav_catalog.h"
#include <stdio.h>
#include <string.h>
static DIR directories[WAV_DIRECTORY_DEPTH];
static unsigned path_lengths[WAV_DIRECTORY_DEPTH];
static char scan_path[WAV_PATH_SIZE];
static FILINFO entry;
static char lower(char c) { return c>='A' && c<='Z' ? (char)(c-'A'+'a') : c; }
static int same_path(const char *a,const char *b) {
    if(!b) return 0;
    while(*a && *b) if(lower(*a++)!=lower(*b++)) return 0;
    return !*a && !*b;
}
static int is_wav(const char *name) {
    unsigned n=(unsigned)strlen(name);
    return n>=4 && name[n-4]=='.' && lower(name[n-3])=='w' &&
           lower(name[n-2])=='a' && lower(name[n-1])=='v';
}
FRESULT wav_catalog_scan(uint32_t wanted,const char *preferred,int list,WavCatalog *result) {
    FRESULT fr,close_result;
    unsigned open_dirs=0,depth,used,offset,length;
    memset(result,0,sizeof(*result)); strcpy(scan_path,"0:/");
    path_lengths[0]=3;
    fr=f_opendir(&directories[0],scan_path);
    if(fr!=FR_OK) return fr;
    open_dirs=1;
    /* Iterative DFS: directory depth consumes static storage, not M1 stack. */
    while(open_dirs) {
        depth=open_dirs-1; used=path_lengths[depth];
        scan_path[used]=0;
        fr=f_readdir(&directories[depth],&entry);
        if(fr!=FR_OK) break;
        if(!entry.fname[0]) {
            fr=f_closedir(&directories[--open_dirs]);
            if(fr!=FR_OK) break;
            continue;
        }
        if(entry.fname[0]=='.' || (entry.fattrib&AM_VOL)) continue;
        offset=used;
        if(scan_path[offset-1]!='/') scan_path[offset++]='/';
        length=(unsigned)strlen(entry.fname);
        if(offset+length>=sizeof(scan_path)) { fr=FR_INVALID_NAME; break; }
        memcpy(scan_path+offset,entry.fname,length+1);
        if(entry.fattrib&AM_DIR) {
            if(depth+1>=WAV_DIRECTORY_DEPTH) { fr=FR_INVALID_NAME; break; }
            fr=f_opendir(&directories[depth+1],scan_path);
            if(fr!=FR_OK) break;
            path_lengths[depth+1]=offset+length; ++open_dirs;
        } else if(is_wav(entry.fname)) {
            if(result->count==0xffffffffUL) { fr=FR_INT_ERR; break; }
            ++result->count;
            if(list) printf("%lu: %s\r\n",(unsigned long)result->count,scan_path);
            if(same_path(scan_path,preferred)) result->preferred_index=result->count;
            if(wanted==result->count) strcpy(result->path,scan_path);
        }
        if(wanted && result->path[0]) break;
    }
    while(open_dirs) {
        close_result=f_closedir(&directories[--open_dirs]);
        if(fr==FR_OK) fr=close_result;
    }
    return fr;
}
