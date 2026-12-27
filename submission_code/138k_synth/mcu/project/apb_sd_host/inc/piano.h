#ifndef PIANO_H
#define PIANO_H
#ifndef PLAYER_FM6
#define PLAYER_FM6 0
#endif
#ifndef PIANO_VOICES
#define PIANO_VOICES 128U
#endif
#if PIANO_VOICES != 32 && PIANO_VOICES != 128
#error PIANO_VOICES_must_be_32_or_128
#endif
#ifndef PLAYER_ORCHESTRA
#define PLAYER_ORCHESTRA 1
#endif
#ifndef PLAYER_PERCUSSION
#define PLAYER_PERCUSSION PLAYER_ORCHESTRA
#endif
#if PLAYER_PERCUSSION && !PLAYER_ORCHESTRA
#error Percussion_requires_the_orchestra_channel_layout
#endif
/* Standard MIDI channels are numbered 1..16; zero enables Omni mode. */
#ifndef PIANO_MIDI_CHANNEL
#define PIANO_MIDI_CHANNEL 3U
#endif
#if PIANO_MIDI_CHANNEL > 16
#error PIANO_MIDI_CHANNEL_must_be_0_to_16
#endif
int piano_run(void);
#endif
