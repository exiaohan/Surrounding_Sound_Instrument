#ifndef MIDI_PARSER_H
#define MIDI_PARSER_H
#include <stdint.h>
typedef void (*MidiEvent)(void *,uint8_t,uint8_t,uint8_t);
typedef struct { uint8_t status,count,first,sysex,common; } MidiParser;
void midi_reset(MidiParser *parser);
void midi_feed(MidiParser *parser,uint8_t byte,MidiEvent event,void *context);
#endif
