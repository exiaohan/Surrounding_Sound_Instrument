#ifndef PLAYER_CONFIG_H
#define PLAYER_CONFIG_H
/* PMOD MIDI reception stays active; raw byte echo to UART0 is optional. */
#ifndef PLAYER_PMOD_RX_TRACE
#define PLAYER_PMOD_RX_TRACE 0
#endif
/* Default application: PU sample bank + binary UART MIDI hardware piano. */
#ifndef PLAYER_PIANO
#define PLAYER_PIANO 1
#endif
#ifndef PLAYER_WAV_PATH
#define PLAYER_WAV_PATH "0:/MUSIC.WAV"
#endif
#ifndef PLAYER_LOOP
#define PLAYER_LOOP 1
#endif
/* Initial UART-player volume: FPGA applies 1/2^n to 16-bit PCM at output. */
#ifndef PLAYER_GAIN_SHIFT
#define PLAYER_GAIN_SHIFT 3
#endif
#if PLAYER_GAIN_SHIFT < 0 || PLAYER_GAIN_SHIFT > 15
#error PLAYER_GAIN_SHIFT_must_be_between_0_and_15
#endif
/* Set to 1 to restore the original 4096-byte SD write/read-back test. */
#ifndef PLAYER_SD_WRITE_TEST
#define PLAYER_SD_WRITE_TEST 0
#endif
#endif
