#include <stdio.h>
#include "board.h"
#include "GOWIN_M1.h"
#include "player_config.h"
#include "wav_console.h"
#include "piano.h"
#include "midi_debug.h"
#include "network_display.h"
#include "stereo_width.h"
#include "audio_scene.h"
extern int sd_write_test_run(void);
int main(void) {
    board_init();
    printf("\r\nM1 boot, firmware %s %s\r\n",__DATE__,__TIME__);
    board_delay(200);
    if(network_display_init())return -1;
    if(stereo_width_init())return -1;
    /* Also apply the default from software, so diagnostic firmware can use
       the existing PMOD/MU01 scene bitstream without waiting for a new PNR. */
    if(!audio_scene_init((volatile uint32_t *)0x60000800UL)) {
        /* Set the shared room while both synthesizers are still stopped.
           CC91 continues to control each channel's independent send amount. */
        audio_scene_set_boot_preset((volatile uint32_t *)0x60000800UL,AUDIO_SCENE_DEFAULT_PRESET);
        audio_scene_set_bass((volatile uint32_t *)0x60000800UL,0,464);
    }
#if PLAYER_SD_WRITE_TEST
    sd_write_test_run();
#elif PLAYER_PIANO
    if(piano_run()) { network_display_reset();puts("Piano stopped after error; amplifier muted."); }
#else
    if(wav_console_run(PLAYER_WAV_PATH,PLAYER_LOOP))
        puts("WAV player stopped after error; amplifier muted.");
#endif
    /* Keep RX observability after any initialization/playback error. */
    midi_debug_start(0);
    for(;;) {
        (void)board_midi_getc();(void)board_serial_getc();(void)board_pmod_getc();
        midi_debug_poll();
        network_display_poll();
    }
}
