#ifndef MIDI_INPUTS_H
#define MIDI_INPUTS_H
#include "midi_parser.h"
#define MIDI_INPUT_COUNT 3U
typedef void (*MidiRaw)(unsigned source,uint8_t byte);
typedef struct {
    MidiParser parser[MIDI_INPUT_COUNT];
    uint8_t sysex_owner;
    uint32_t sysex_last;
} MidiInputs;
void midi_inputs_reset(MidiInputs *inputs);
void midi_inputs_feed(MidiInputs *inputs,unsigned source,uint8_t byte,uint32_t now,
                      MidiEvent event,void *context,MidiRaw raw);
void midi_inputs_drop(MidiInputs *inputs,unsigned source,MidiRaw raw);
void midi_inputs_poll(MidiInputs *inputs,uint32_t now,MidiRaw raw);
#endif
