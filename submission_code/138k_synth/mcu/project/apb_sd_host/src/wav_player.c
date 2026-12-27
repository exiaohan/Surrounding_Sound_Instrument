#include "wav.h"
#include "audio.h"
#include "board.h"
#include "sd_card.h"
#include "player_config.h"
#include <stdio.h>
static FATFS fs;
static FIL music;
static uint8_t buffer[8192];
int wav_player_run(const char *path,int loop) {
    WavInfo info;
    FRESULT fr;
    uint32_t remaining,free_frames,capacity,frames,wanted,i,loops=0;
    uint32_t stamp,old_underruns=0;
    UINT got;
    int err,started=0,opened=0,result=-1;
    /* Mute immediately, even if mount or file validation fails. */
    if(audio_init(48000)) { puts("Audio APB ID/depth/rate check failed."); return -1; }
    fr=f_mount(&fs,"0:",1);
    printf("Mount result=%u, SD error=%08lx\r\n",fr,(unsigned long)sd_card_last_error());
    if(fr!=FR_OK) goto done;
    if(fs.fs_type!=FS_FAT32) { puts("FAT32 required."); goto done; }
    fr=f_open(&music,path,FA_READ);
    if(fr!=FR_OK) { printf("WAV open %s result=%u\r\n",path,fr); goto done; }
    opened=1;
    err=wav_read_info(&music,&info);
    if(err!=WAV_OK) { printf("WAV rejected: %s\r\n",wav_error_string(err)); goto done; }
    if(audio_init(info.rate)) { puts("Audio rate configuration failed."); goto done; }
    capacity=audio_capacity(); remaining=info.data_bytes;
    printf("WAV %s: %lu Hz, %u ch, %u bits, data=%lu bytes, loop=%u, gain=1/%lu\r\n",
        path,(unsigned long)info.rate,info.channels,info.bits,(unsigned long)remaining,
        (unsigned)(loop!=0),(unsigned long)(1UL<<PLAYER_GAIN_SHIFT));
    stamp=board_millis();
    for(;;) {
        if(!remaining) {
            if(!loop) {
                if(!started && audio_level()) { audio_start(); started=1; }
                if(!audio_level()) {
                    board_delay(1); /* final popped frame still needs 32 BCK cycles */
                    puts("WAV playback complete."); result=0; break;
                }
                continue;
            }
            if(f_lseek(&music,info.data_offset)!=FR_OK) { puts("WAV loop seek failed."); break; }
            remaining=info.data_bytes; ++loops;
        }
        free_frames=capacity-audio_level();
        /* Refill in sizeable batches; hardware plays from FIFO while SD is read. */
        frames=sizeof(buffer)/info.block_align;
        if(frames>remaining/info.block_align) frames=remaining/info.block_align;
        if(free_frames>=frames) {
            wanted=frames*info.block_align;
            fr=f_read(&music,buffer,(UINT)wanted,&got);
            if(fr!=FR_OK || got!=wanted) {
                printf("WAV read result=%u bytes=%u/%lu SD=%08lx\r\n",fr,got,
                    (unsigned long)wanted,(unsigned long)sd_card_last_error()); break;
            }
            for(i=0;i<frames;i++) audio_put(wav_frame(buffer+i*info.block_align,&info,PLAYER_GAIN_SHIFT));
            remaining-=wanted;
            if(!started && audio_level()>=capacity/2) {
                puts("Playing through PT8211 / J25 headphone output.");
                audio_start(); started=1;
            }
        }
        if(started && (uint32_t)(board_millis()-stamp)>=5000) {
            uint32_t underruns=audio_underruns();
            if(underruns!=old_underruns)
                printf("Audio underruns=%lu fifo=%lu loops=%lu\r\n",(unsigned long)underruns,
                    (unsigned long)audio_level(),(unsigned long)loops);
            old_underruns=underruns; stamp=board_millis();
        }
    }
done:
    audio_stop();
    if(opened) f_close(&music);
    f_mount(0,"0:",0);
    return result;
}
