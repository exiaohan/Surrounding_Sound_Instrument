#include "wav_console.h"
#include "wav.h"
#include "wav_catalog.h"
#include "serial_command.h"
#include "audio.h"
#include "ddr_audio.h"
#include "board.h"
#include "sd_card.h"
#include "player_config.h"
#include <stdio.h>
#include <string.h>
enum { STOPPED,LOADING,VERIFYING,BUFFERING,PLAYING };
static FATFS volume;
static FIL song;
static WavInfo info;
static WavCatalog catalog;
static CommandInput input;
static char track_path[WAV_PATH_SIZE];
static uint32_t raw_data[2048]; /* aligned storage for SD words / stereo16 PCM */
#define data ((uint8_t *)(void *)raw_data)
static uint32_t converted[8192]; /* maximum expansion: 8-bit mono -> stereo16 */
static uint32_t song_count,current,remaining,total_frames,stamp,old_underruns;
static uint32_t read_ms,convert_ms,upload_ms,load_start,verify_start;
static unsigned gain,state;
static int opened,started,paused,looping,cached,ddr_ready;
static int direct_load;
static FRESULT pcm_sink(void *context,DWORD sector,UINT count,const BYTE *bytes,UINT size) {
    uint32_t i;
    (void)context;
    if(!bytes) return sd_card_read_to_ddr(sector,count) ? FR_DISK_ERR : FR_OK;
    if((size&3) || size>512) return FR_INT_ERR;
    for(i=0;i<size/4;i++) raw_data[i]=(uint32_t)bytes[4*i]|
        ((uint32_t)bytes[4*i+1]<<8)|((uint32_t)bytes[4*i+2]<<16)|((uint32_t)bytes[4*i+3]<<24);
    return ddr_audio_put_frames(raw_data,size/4) ? FR_DISK_ERR : FR_OK;
}
static void help(void) {
    puts("UART commands (ASCII + Enter, 115200 8N1):\r\n"
         "  <number> load WAV to DDR; V <0..15> gain=1/2^n; + louder; - quieter\r\n"
         "  P pause; C continue; R replay DDR cache; L list; S status; H help\r\n");
}
static void close_file(void) {
    if(opened) {
        FRESULT fr=f_close(&song);
        if(fr!=FR_OK) printf("WAV close result=%u\r\n",fr);
        opened=0;
    }
}
static void stop_song(int invalidate) {
    /* Hold DMA in reset before flushing FIFO, preventing stale tail samples. */
    if(ddr_ready && ddr_audio_stop())
        printf("DDR stop error=%08lx\r\n",(unsigned long)ddr_audio_error());
    audio_stop();close_file();started=paused=0;state=STOPPED;
    if(invalidate) cached=0;
}
static void failure(const char *message) {
    printf("%s DDR=%08lx SD=%08lx\r\n",message,(unsigned long)ddr_audio_error(),
        (unsigned long)sd_card_last_error());
    stop_song(1);
}
static void show_gain(void) { printf("Volume V %u = 1/%lu\r\n",gain,(unsigned long)(1UL<<gain)); }
static void status(void) {
    static const char *states[]={"stopped","loading DDR","verifying DDR","buffering DMA","playing DMA"};
    printf("Track=%lu/%lu state=%s gain=1/%lu loop=%u FIFO=%lu cached=%u\r\n",
        (unsigned long)current,(unsigned long)song_count,paused ? "paused" : states[state],
        (unsigned long)(1UL<<gain),(unsigned)looping,(unsigned long)audio_level(),(unsigned)cached);
    if(track_path[0]) printf("File=%s PCM frames=%lu output frames=%lu\r\n",track_path,
        (unsigned long)total_frames,(unsigned long)audio_frames());
}
static int start_cached(void) {
    stop_song(0);
    if(!cached) return -1;
    if(audio_init(info.rate)) { failure("Audio AUD3 configuration failed.");return -1; }
    audio_set_dma(1);audio_set_gain(gain);
    if(ddr_audio_start(looping)) { failure("Gowin AHB DMA start failed.");return -1; }
    state=BUFFERING;stamp=board_millis();old_underruns=0;
    return 0;
}
static int start_path(void) {
    FRESULT fr;int err;
    stop_song(1);
    fr=f_open(&song,track_path,FA_READ);
    if(fr!=FR_OK) { printf("WAV open %s result=%u\r\n",track_path,fr);return -1; }
    opened=1;err=wav_read_info(&song,&info);
    if(err!=WAV_OK) { printf("WAV rejected: %s\r\n",wav_error_string(err));stop_song(1);return -1; }
    total_frames=info.data_bytes/info.block_align;
    if(total_frames>(ddr_audio_capacity()-DDR_AUDIO_DATA_OFFSET)/4) {
        puts("WAV exceeds DDR cache capacity; choose a shorter file.");stop_song(1);return -1;
    }
    if(ddr_audio_load_begin(total_frames)) { failure("DDR load initialization failed.");return -1; }
    remaining=info.data_bytes;state=LOADING;stamp=board_millis();load_start=stamp;
    read_ms=convert_ms=upload_ms=0;
    sd_card_read_stats_reset();
    direct_load=info.bits==16 && info.channels==2 && !(info.data_offset&3);
    printf("Selected %lu: %s / %lu Hz, %u ch, %u bits / loop=%u gain=1/%lu\r\n",
        (unsigned long)current,track_path,(unsigned long)info.rate,info.channels,info.bits,
        (unsigned)looping,(unsigned long)(1UL<<gain));
    printf("Loading whole WAV: %lu PCM frames, %lu bytes in DDR.\r\n",
        (unsigned long)total_frames,(unsigned long)(total_frames*4));
    puts(direct_load ? "LOAD path: SD -> official Gowin AHB DMA -> DDR; hardware CRC.\r\n" :
        "LOAD path: CPU PCM conversion -> DDR; hardware CRC.\r\n");
    return 0;
}
static void select_song(uint32_t id) {
    FRESULT fr;
    if(!id || id>song_count) { printf("Invalid WAV number; range 1..%lu\r\n",(unsigned long)song_count);return; }
    stop_song(1);fr=wav_catalog_scan(id,0,0,&catalog);
    if(fr!=FR_OK || !catalog.path[0]) { printf("WAV lookup failed: result=%u; send L to rescan.\r\n",fr);return; }
    strcpy(track_path,catalog.path);current=id;start_path();
}
static FRESULT list_songs(const char *preferred) {
    FRESULT fr;int resume=started && !paused;
    if(resume) audio_pause();
    puts("WAV list (root + subdirectories, FatFs short-name aliases):");
    fr=wav_catalog_scan(0,preferred,1,&catalog);
    if(fr==FR_OK) { song_count=catalog.count;printf("Total WAV files=%lu\r\n",(unsigned long)song_count); }
    else { song_count=0;printf("WAV scan incomplete: result=%u (I/O or path/depth limit).\r\n",fr); }
    if(resume) audio_resume();
    return fr;
}
static void command(PlayerCommand cmd) {
    switch(cmd.kind) {
    case CMD_SELECT: select_song(cmd.value);break;
    case CMD_VOLUME: gain=(unsigned)cmd.value;audio_set_gain(gain);show_gain();break;
    case CMD_UP: if(gain) --gain;audio_set_gain(gain);show_gain();break;
    case CMD_DOWN: if(gain<15) ++gain;audio_set_gain(gain);show_gain();break;
    case CMD_PAUSE:
        if(state!=STOPPED) { paused=1;if(started) audio_pause();puts("Paused; C continues, R replays."); }
        else puts("No active WAV.");
        break;
    case CMD_RESUME:
        if(state!=STOPPED) { paused=0;if(started) audio_resume();puts("Continued."); }
        else if(cached) start_cached();
        else if(track_path[0]) start_path();
        else puts("Select a WAV number first.");
        break;
    case CMD_REPLAY:
        if(cached) { puts("Replay DDR cache from start; no SD read.");start_cached(); }
        else if(track_path[0]) { puts("Restart WAV loading.");start_path(); }
        else puts("Select a WAV number first.");
        break;
    case CMD_LIST: list_songs(0);break;
    case CMD_STATUS: status();break;
    case CMD_HELP: help();break;
    case CMD_OVERFLOW: puts("UART RX overflow; discard through Enter, then resend command.");break;
    case CMD_TOO_LONG: puts("Command too long; discard through Enter.");break;
    case CMD_INVALID: puts("Invalid command; send H + Enter for help.");break;
    default: break;
    }
}
int wav_console_run(const char *preferred,int loop) {
    FRESULT fr;uint32_t frames,wanted,threshold,before,elapsed;UINT got;
    const uint32_t *upload;
    SdReadStats sd_stats;
    unsigned budget;int ch,result;
    opened=started=paused=cached=ddr_ready=0;state=STOPPED;
    track_path[0]=0;current=song_count=total_frames=0;
    gain=PLAYER_GAIN_SHIFT;looping=loop!=0;serial_command_reset(&input);
    if(audio_init(48000)) { puts("Audio AUD3 ID/depth/rate check failed.");return -1; }
    audio_set_gain(gain);
    fr=f_mount(&volume,"0:",1);
    printf("Mount result=%u, SD error=%08lx\r\n",fr,(unsigned long)sd_card_last_error());
    if(fr!=FR_OK || volume.fs_type!=FS_FAT32) {
        puts("FAT32 mount required; reset after checking card.");f_mount(0,"0:",0);return -1;
    }
    help();show_gain();fr=list_songs(preferred);
    if(ddr_audio_init()) { failure("DDR/DMA initialization failed.");return -1; }
    ddr_ready=1;
    if(fr==FR_OK && song_count) select_song(catalog.preferred_index ? catalog.preferred_index : 1);
    else puts("No selectable WAV; send L to rescan or H for help.");
    for(;;) {
        for(budget=0;budget<64;budget++) {
            ch=board_serial_getc();if(ch==-1) break;
            command(serial_command_feed(&input,ch));
        }
        if(paused || state==STOPPED) continue;
        if(state==LOADING) {
            frames=sizeof(raw_data)/info.block_align;
            if(frames>remaining/info.block_align) frames=remaining/info.block_align;
            wanted=frames*info.block_align;got=0;
            if(direct_load) {
                uint32_t offset=(info.data_offset+info.data_bytes-remaining)&511;
                /* Finish the first partial sector once, then use aligned 8KiB
                   requests. Avoid CPU head/tail copies on every load chunk. */
                if(offset && wanted>512-offset) { wanted=512-offset;frames=wanted/4; }
            }
            before=board_millis();
            fr=direct_load ? f_read_stream(&song,pcm_sink,(UINT)wanted,&got,0) :
                f_read(&song,data,(UINT)wanted,&got);
            read_ms+=board_millis()-before;
            if(fr!=FR_OK || got!=wanted) { failure("WAV read failed during DDR load.");continue; }
            before=board_millis();
            /* Stereo16 little-endian WAV already has the exact DDR word order.
               Keep the original PCM bits; gain is applied by the audio RTL. */
            upload=0;
            if(!direct_load) {
                if(info.bits==16 && info.channels==2) upload=raw_data;
                else { wav_convert_frames(data,&info,converted,frames);upload=converted; }
            }
            convert_ms+=board_millis()-before;
            before=board_millis();result=direct_load ? 0 : ddr_audio_put_frames(upload,frames);
            upload_ms+=board_millis()-before;
            if(result) { failure("DDR write failed.");continue; }
            remaining-=wanted;
            if(!remaining) {
                close_file();
                before=board_millis();result=ddr_audio_finish_load();upload_ms+=board_millis()-before;
                if(result) { failure("DDR final write failed.");continue; }
                elapsed=board_millis()-load_start;
                printf("LOAD perf: input=%lu KiB read=%lu ms (%lu KiB/s) convert=%lu ms DDR+CRC=%lu ms total=%lu ms\r\n",
                    (unsigned long)(info.data_bytes>>10),(unsigned long)read_ms,
                    (unsigned long)(read_ms ? (info.data_bytes>>10)*1000/read_ms : 0),
                    (unsigned long)convert_ms,(unsigned long)upload_ms,(unsigned long)elapsed);
                sd_card_read_stats_get(&sd_stats);
                printf("SD perf: hz=%lu batch=%lu transfers=%lu sectors=%lu clear=%lu ms polls=%lu retries=%lu fifo_waits=%lu fallbacks=%lu\r\n",
                    (unsigned long)sd_card_clock_hz(),(unsigned long)sd_card_read_batch_size(),
                    (unsigned long)sd_stats.transfers,(unsigned long)sd_stats.sectors,
                    (unsigned long)sd_stats.clear_ms,(unsigned long)sd_stats.clear_polls,
                    (unsigned long)sd_stats.clear_retries,(unsigned long)sd_stats.fifo_waits,
                    (unsigned long)sd_stats.fallbacks);
                printf("SD DMA: transfers=%lu sectors=%lu verify=hardware\r\n",
                    (unsigned long)sd_stats.dma_transfers,(unsigned long)sd_stats.dma_sectors);
                state=VERIFYING;stamp=board_millis();verify_start=stamp;
                printf("SD file closed; verify entire DDR PCM CRC32=%08lx.\r\n",(unsigned long)ddr_audio_crc());
            } else if((uint32_t)(board_millis()-stamp)>=1000) {
                printf("DDR load frames=%lu/%lu\r\n",(unsigned long)((info.data_bytes-remaining)/info.block_align),
                    (unsigned long)total_frames);stamp=board_millis();
            }
            continue;
        }
        if(state==VERIFYING) {
            result=ddr_audio_verify_step();
            if(result<0) failure("DDR verification failed; playback inhibited.");
            else if(result>0) {
                elapsed=board_millis()-verify_start;
                printf("VERIFY perf: PCM=%lu KiB time=%lu ms (%lu KiB/s)\r\n",
                    (unsigned long)(total_frames>>8),(unsigned long)elapsed,
                    (unsigned long)(elapsed ? (total_frames>>8)*1000/elapsed : 0));
                cached=1;puts("DDR CRC32 PASS; starting official Gowin AHB DMA.");start_cached();
            } else if((uint32_t)(board_millis()-stamp)>=1000) {
                printf("DDR verify frames=%lu/%lu\r\n",(unsigned long)ddr_audio_verified_frames(),
                    (unsigned long)total_frames);stamp=board_millis();
            }
            continue;
        }
        if(ddr_audio_fault()) { failure("Gowin DMA/DDR fault.");continue; }
        if(state==BUFFERING) {
            threshold=total_frames<audio_capacity()/2 ? total_frames : audio_capacity()/2;
            if(audio_level()>=threshold) {
                audio_start();started=1;state=PLAYING;stamp=board_millis();
                puts("Playing DDR -> Gowin AHB DMA -> PT8211 / J25. SD reads stopped.");
            } else if((uint32_t)(board_millis()-stamp)>2000) failure("DMA FIFO prefill timeout.");
            continue;
        }
        if(!looping && ddr_audio_done() && !audio_level()) {
            board_delay(1);stop_song(0);puts("WAV complete; R replays DDR cache.");continue;
        }
        if((uint32_t)(board_millis()-stamp)>=5000) {
            uint32_t underruns=audio_underruns();
            if(underruns!=old_underruns) printf("Audio underruns=%lu FIFO=%lu\r\n",
                (unsigned long)underruns,(unsigned long)audio_level());
            old_underruns=underruns;stamp=board_millis();
        }
    }
}
