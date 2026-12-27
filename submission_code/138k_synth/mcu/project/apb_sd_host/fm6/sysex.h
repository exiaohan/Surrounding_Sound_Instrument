// ---------------------------------------------------------------------------
// sysex.h - DX7 SysEx bulk dump receiver (pure firmware state machine).
//
// Supported message (Yamaha DX7 32-voice bulk dump, 4104 bytes total):
//   F0 43 0n 09 20 00 | 4096 data bytes | checksum | F7
//   checksum = (-sum(data)) & 0x7F
//
// main.c feeds every byte >= 0xF0 territory through sysex_feed(); the state
// machine collects the 4096 data bytes into a caller buffer, verifies the
// checksum, and reports completion. main.c then decides what to do (copy to
// edit buffer, program voices, write 25Q bank slot).
// ---------------------------------------------------------------------------
#ifndef SYSEX_H
#define SYSEX_H

#include <stdint.h>

typedef enum {
    SYSEX_IDLE = 0,      // not in a dump; feed returns 0
    SYSEX_RECV,          // collecting bytes
    SYSEX_DONE,          // complete dump verified OK
    SYSEX_ERR            // bad header/checksum/abort
} sysex_state_t;

// Feed one byte. Call for every MIDI byte; the machine self-activates on
// F0 43 and self-terminates on F7 (or any unexpected status byte).
// Returns the state after processing.
sysex_state_t sysex_feed(uint8_t b);

// Valid received dump (4096 packed bytes) when state == SYSEX_DONE.
const uint8_t *sysex_data(void);

// Byte count received so far (for progress logging).
int sysex_count(void);

// Reset to IDLE (call after consuming a DONE/ERR).
void sysex_reset(void);

// 1 while a dump is being collected (for the main-loop timeout watchdog:
// a truncated dump - bytes lost on the link - must not wedge the parser).
int sysex_active(void);

#endif
