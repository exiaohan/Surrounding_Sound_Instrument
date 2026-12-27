/* FatFs physical drive 0: APB SD Host SDHC, 512-byte sectors. */
#include "diskio.h"
#include "sd_card.h"
static DSTATUS state=STA_NOINIT;
DSTATUS disk_initialize(BYTE drive) {
    if(drive) return STA_NOINIT;
    state=sd_card_init()?STA_NOINIT:0;
    return state;
}
DSTATUS disk_status(BYTE drive) { return drive?STA_NOINIT:state; }
static int valid(DWORD sector,UINT count) {
    DWORD capacity=sd_card_sectors();
    return count && sector<capacity && count<=capacity-sector;
}
DRESULT disk_read(BYTE drive,BYTE *buffer,DWORD sector,UINT count) {
    if(drive || !buffer || !count) return RES_PARERR;
    if(state&STA_NOINIT) return RES_NOTRDY;
    if(!valid(sector,count)) return RES_PARERR;
    if(sd_card_read_blocks(sector,buffer,count)) { state=STA_NOINIT; return RES_ERROR; }
    return RES_OK;
}
DRESULT disk_write(BYTE drive,const BYTE *buffer,DWORD sector,UINT count) {
    if(drive || !buffer || !count) return RES_PARERR;
    if(state&STA_NOINIT) return RES_NOTRDY;
    if(!valid(sector,count)) return RES_PARERR;
    while(count--) {
        if(sd_card_write(sector++,buffer)) { state=STA_NOINIT; return RES_ERROR; }
        buffer+=512;
    }
    return RES_OK;
}
DRESULT disk_ioctl(BYTE drive,BYTE command,void *buffer) {
    if(drive) return RES_PARERR;
    if(state&STA_NOINIT) return RES_NOTRDY;
    if(command==CTRL_SYNC) {
        if(sd_card_sync()) { state=STA_NOINIT; return RES_ERROR; }
        return RES_OK;
    }
    if(!buffer) return RES_PARERR;
    switch(command) {
    case GET_SECTOR_COUNT: *(DWORD *)buffer=sd_card_sectors(); break;
    case GET_SECTOR_SIZE: *(WORD *)buffer=512; break;
    default: return RES_PARERR; /* no formatter, TRIM, or guessed erase geometry */
    }
    return RES_OK;
}
