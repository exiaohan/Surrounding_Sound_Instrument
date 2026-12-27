// ---------------------------------------------------------------------------
// patch.h - DX7 128B packed voice -> engine registers (msfa golden model port).
// ---------------------------------------------------------------------------
#ifndef PATCH_H
#define PATCH_H

#include <stdint.h>
#include "voice_config.h"

// MMIO hook: firmware implements this as a direct DX7 bus write (main.c),
// host tests mock it and record the write sequence.
// Addresses are OFFSETS from the DX7 base 0x60000500.
void dx7_reg_write(uint32_t addr, uint32_t val);

// MMIO read hook (GPIO/miso); same offset addressing. Host tests mock it.
uint32_t dx7_reg_read(uint32_t addr);

// DX7 engine register offsets (base 0x60000500, apb_fm6_core.v)
/* FMG2/FMD2 hardware modulation interface. */
#define DX_MOD_CAP     0x94
#define DX_MOD_BANK    0x98
#define DX_LFO_DELTA   0x9c
#define DX_LFO_DELAY1  0xa0
#define DX_LFO_DELAY2  0xa4
#define DX_LFO_FLAGS   0xa8
#define DX_MOD_CTRL    0xac
#define DX_MOD_BEND    0xb0
#define DX_PEG_STAGE   0xb4
#define DX_PEG_TARGET  0xb8
#define DX_PEG_INC     0xbc

#define DX_FREQ_VAL    0x00   // FMG2: signed Q24 log2 frequency; hardware performs lookup
#define DX_FREQ_COMMIT 0x04   // bank[17:16], fixed[18], AMS[20:19], local_voice[6:3], op[2:0]
#define DX_VC          0x08   // bank[17:16], {fb_shift[13:9], algo[8:4], local_voice[3:0]}
#define DX_RATES       0x0C   // PACK4(R1,R2,R3,R4), 7 bits each
#define DX_LEVELS      0x10   // PACK4(L1,L2,L3,L4)
#define DX_OLRS        0x14   // {rs[18:13], ol[12:0]}
#define DX_EGS_COMMIT  0x18   // bank[17:16], {local_voice[6:3], op[2:0]}; latches EG
#define DX_KEY         0x1C   // bank[17:16], force_init[9], init[8], local_voice[7:4], down[0]
#define DX_GPIO        0x20   // W {sda[5], scl[4], cs25q[3], mosi[2], sck[1], led[0]}
                        // R {sda[1], miso[0]}
#define DX_PAN         0x2C   // bank[17:16], {local_voice[7:4], pan[3:0]}
#define DX_MASTER_GAIN 0x38   // 9-bit Q0.8, 256 = unity (independent of MIDI CC7)
#define DX_REVERB      0x34   // {decay_size[4:1], enable[0]}, read/write
#define DX_BANK0_GAIN  0x40   // CC7 post-synthesis Q0.8, 0..256, read/write
#define DX_BANK1_GAIN  0x44   // upper bank: same gain semantics
#define DX_BANK0_SEND  0x48   // CC7 * CC91 Q0.8 reverb excitation gain
#define DX_BANK1_SEND  0x4C   // upper bank: same send semantics

// Unpack a 128B DX7 packed voice into voice `voice` (0..63) and program the
// static (note-independent) registers: VC (algo/fb) and per-op RATES/LEVELS.
// The voice is first forced to a silent, state-cleared slate (zeroed EG
// registers + key bounce, see voice_clear in patch.c) so a program change on
// a sounding voice cannot leave the engine oscillating on stale state.
// OL/RS are note dependent; they are written here once with the voice's
// cached note/vel and rewritten with the real values on every
// patch_note_on().
void patch_load_voice(int voice, const uint8_t packed[128]);

// Program all note-dependent registers for voice `voice` from its currently
// loaded patch: per-op OLRS (level scaling + velocity + rate scaling) and
// FREQ_VAL/COMMIT (logfreq -> phase increment), each with EGS commit.
// note/vel are cached per voice (see patch_refresh_* below).
void patch_note_on(int voice, int note, int vel);

// ---- legacy static offsets (hardware LFO/bend use FMD2 registers) ---------
// All offsets are per voice and apply to subsequent patch_note_on() and to
// the refresh functions. Changing an offset does NOT rewrite the engine by
// itself; the caller marks voices dirty and calls the refresh functions.
void patch_set_pitch_off(int voice, int32_t off);  // Q24 logfreq (2^24/octave)
void patch_set_ol_off(int voice, int16_t off);     // 13-bit OL units (+ = louder)
void patch_set_amd_off(int voice, int16_t off);    // LFO tremolo, AMS-gated per op

// Rewrite FREQ_VAL/COMMIT for all 6 ops of `voice` from its cached note and
// current pitch offset. Cost: 6 log-frequency calculations + 12 MMIO writes.
void patch_refresh_pitch(int voice);

// Rewrite RATES/LEVELS/OLRS (+EGS commit) for all 6 ops from cached note/vel
// and current OL offset. Cost: 6 x (ol/rs compute + 4 MMIO writes).
void patch_refresh_amp(int voice);

// Per-patch LFO parameters (packed bytes 112/114/115): speed/pmd/amd 0..99.
void patch_lfo_params(int voice, uint8_t *speed, uint8_t *pmd, uint8_t *amd,
                      uint8_t *pms);

// Microtuning: per pitch-class offset in cents (C..B), Q24 logfreq is
// offset by cents * 13981 (1398101/100). Persists until replaced.
void patch_set_tuning(const int8_t cents_pc[12]);

// ---- generated lookup tables (dx7/tools/gen_freqlut.py, clock_config.h fs) --
// The formal production, simulation and host builds define FW_EMBED_TABLES
// and embed self-contained const tables. Legacy builds without that macro
// retain writable RAM buffers for the CH32 link upload (CMD 0x30 regions0..2).
#ifdef FW_EMBED_TABLES
#define FW_TABLE_CONST const
#else
#define FW_TABLE_CONST
#endif
extern FW_TABLE_CONST int32_t freqlut_tab[1025];
extern FW_TABLE_CONST int32_t fine_lut[100];
extern FW_TABLE_CONST int32_t detune_lut[257];

#endif
