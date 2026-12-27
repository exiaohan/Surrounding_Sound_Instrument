// ---------------------------------------------------------------------------
// perf.h - performance layer: LFO (vibrato/tremolo), pitch bend, mod wheel,
// channel aftertouch, CC7 volume, CC10 pan, CC91 reverb send, velocity curves.
//
// FMD2 runs PEG, LFO, delay and AMS in hardware; M1 writes static patch
// parameters and controller changes only. perf_tick/poll are compatibility no-ops.
//
// Multi-timbral: 4 groups x 16 voices (group g = voices 16g..16g+15).
// Controllers are mirrored to the two banks of each MIDI channel.
// One hardware LFO is shared by each channel's 32 voices.
// ---------------------------------------------------------------------------
#ifndef PERF_H
#define PERF_H

#include <stdint.h>
#include "voice_config.h"

#define PERF_NGROUPS FW_AUDIO_BANKS

void perf_init(void);

// Compatibility entry points: no-op and returns zero, respectively.
void perf_tick(void);
int perf_poll(void);

// Bank0..3. Pitch bend defaults to +/-2 semitones; RPN0 sets range.
void perf_bend(int group, int v14);
void perf_rpn(int group, int cc, int value);
void perf_wheel(int group, int v);       // CC1, 0..127: LFO pitch controller depth
void perf_aftertouch(int group, int v);  // channel pressure: pitch + amplitude controller depth
// These controllers apply immediately without expensive per-operator refresh.
// CC7 changes true post-bank level, never the FM operator output levels.
void perf_volume(int group, int v);      // CC7, 0..127 -> Q0.8 gain 0..256
void perf_pan(int group, int v);         // CC10, 0..127 -> 16 steps, 64 = center
void perf_reverb(int group, int v);      // CC91, 0..127 -> per-bank reverb send

// Voice ownership bookkeeping; hardware modulation continues during release.
void perf_voice_on(int voice, int group);
void perf_voice_off(int voice);

// Velocity curves (global): 0 = DX7 native (identity), 1 = soft (low-vel
// friendly, vel^2/127), 2 = hard (plays loud easily). Applied at note_on.
uint8_t perf_vel_curve(int curve, int vel);

// All-notes-off for a group (CC120/123): main iterates its note map.
// perf_all_off only clears the group's active bookkeeping.
void perf_group_reset(int group);

#endif
