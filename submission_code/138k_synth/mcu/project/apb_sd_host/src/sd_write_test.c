#include <stdio.h>
#include <string.h>
#include "board.h"
#include "sd_card.h"
#include "ff.h"
#include "GOWIN_M1.h"
#if !_FS_READONLY
static FATFS fs;
static FIL file;
static uint8_t tx[4096],rx[4096];
static int fs_fail(const char *stage,FRESULT fr) {
    printf("FAT32 %s result=%u, SD error=%08lx\r\n",stage,fr,
        (unsigned long)sd_card_last_error());
    return -1;
}
static int test_file(void) {
    FRESULT fr;
    UINT n;
    unsigned i;
    char name[32];
    fr=f_mount(&fs,"0:",1);
    printf("Mount result=%u, SD error=%08lx\r\n",fr,(unsigned long)sd_card_last_error());
    if(fr!=FR_OK) return fs_fail("mount",fr);
    printf("SDHC sectors=%lu, capacity=%lu MiB\r\n",(unsigned long)sd_card_sectors(),(unsigned long)(sd_card_sectors()/2048));
    if(fs.fs_type!=FS_FAT32) { puts("FAT32 required. No format performed."); return -1; }
    for(i=0;i<1000;i++) {
        sprintf(name,"0:/M1%06u.BIN",i);
        fr=f_open(&file,name,FA_WRITE|FA_CREATE_NEW);
        if(fr!=FR_EXIST) break;
    }
    if(fr!=FR_OK) return fs_fail("create",fr);
    printf("FAT32 test file=%s\r\n",name);
    for(i=0;i<sizeof(tx);i++) tx[i]=(uint8_t)(i^(i>>8)^0xa5);
    fr=f_write(&file,tx,sizeof(tx),&n);
    if(fr!=FR_OK) return fs_fail("write",fr); /* do not flush again after I/O error */
    if(n!=sizeof(tx)) { f_close(&file); return fs_fail("short-write",fr); }
    fr=f_sync(&file);
    if(fr!=FR_OK) return fs_fail("sync",fr);
    fr=f_close(&file);
    if(fr!=FR_OK) return fs_fail("close-write",fr);
    fr=f_open(&file,name,FA_READ);
    if(fr!=FR_OK) return fs_fail("open-read",fr);
    fr=f_read(&file,rx,sizeof(rx),&n);
    if(fr!=FR_OK) return fs_fail("read",fr);
    fr=f_close(&file);
    if(fr!=FR_OK) return fs_fail("close-read",fr);
    if(n!=sizeof(rx) || memcmp(tx,rx,sizeof(tx))) {
        puts("FAT32 read-back size/data mismatch."); return -1;
    }
    printf("PASS: %s, 4096 bytes written and read back.\r\n",name);
    return 0;
}
int sd_write_test_run(void) {
    int result=test_file();
    if(result) printf("SD write test failed, error=%08lx\r\n",(unsigned long)sd_card_last_error());
    f_mount(0,"0:",0);
    return result;
}
#else
int sd_write_test_run(void) { return -1; } /* FatFs is read-only in the player build. */
#endif
