// ---------------------------------------------------------------------------
// sysex.c - DX7 32-voice bulk dump receiver (see sysex.h).
//
// Header match: F0 43 0n 09 20 00 (n = device channel, any value accepted).
// Any status byte other than F7 mid-message aborts to ERR; F7 after the
// checksum completes. Non-dump SysEx (wrong id/format) is skipped cleanly
// back to IDLE on its F7, so mixed streams are safe.
// ---------------------------------------------------------------------------
#include "sysex.h"
#include "flash25.h"           // g_bank_ram: dump lands directly in edit buffer

#define DUMP_LEN 4096

// expected header after F0: 43 (Yamaha), 0n (channel, high nibble 0),
// 09 (32-voice bulk format), 20 00 (byte count MSB/LSB = 4096)
enum { H_ID, H_CH, H_FMT, H_CNT1, H_CNT2, H_N };

static sysex_state_t state = SYSEX_IDLE;
static int      pos;         // data bytes collected
static int      hpos;        // header position
static int      skip;        // 1 = foreign sysex, wait for F7
static int      ck_ok;       // 1 = checksum byte matched
static uint8_t  sum;

sysex_state_t sysex_feed(uint8_t b) {
    if (state == SYSEX_DONE || state == SYSEX_ERR)
        return state;                        // latched until sysex_reset()

    if (b == 0xF0) {                         // (re)start of any sysex
        state = SYSEX_RECV;
        hpos = 0; pos = 0; sum = 0; skip = 0; ck_ok = 0;
        return state;
    }
    if (state == SYSEX_IDLE) return state;

    if (b >= 0x80) {                         // status byte mid-message
        if (b == 0xF7) {
            if (skip) { state = SYSEX_IDLE; return state; }
            state = (pos == DUMP_LEN + 1 && ck_ok) ? SYSEX_DONE : SYSEX_ERR;
            return state;
        }
        state = SYSEX_ERR;                   // unexpected status = abort
        return state;
    }

    if (skip) return state;                  // foreign dump: swallow data

    // header phase
    if (hpos < H_N) {
        int ok = 1;
        switch (hpos) {
        case H_ID:   ok = (b == 0x43); break;             // Yamaha
        case H_CH:   ok = ((b & 0xF0) == 0x00); break;    // 0n, any channel
        case H_FMT:  ok = (b == 0x09); break;             // 32-voice bulk
        case H_CNT1: ok = (b == 0x20); break;             // count MSB
        case H_CNT2: ok = (b == 0x00); break;             // count LSB
        }
        if (!ok) { skip = 1; return state; }
        hpos++;
        return state;
    }

    // data phase
    if (pos < DUMP_LEN) {
        g_bank_ram[pos++] = b;
        sum = (uint8_t)(sum + b);
        return state;
    }
    // checksum byte follows the 4096 data bytes
    ck_ok = (((-sum) & 0x7F) == b);
    pos++;                                 // = DUMP_LEN+1: wait for F7
    return state;
}

const uint8_t *sysex_data(void) { return g_bank_ram; }
int sysex_count(void) { return pos; }

void sysex_reset(void) {
    state = SYSEX_IDLE;
    hpos = pos = 0; sum = 0; skip = 0; ck_ok = 0;
}

int sysex_active(void) { return state == SYSEX_RECV; }
