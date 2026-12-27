#include "midi_inputs.h"
#define SYSEX_TIMEOUT_MS 500U
static void abort_sysex(MidiInputs *inputs,MidiRaw raw) {
    /* Abort with an unexpected status, not F7: a missing terminator must
       never accidentally commit a dump whose payload/checksum arrived. */
    if(inputs->sysex_owner<MIDI_INPUT_COUNT && raw)raw(inputs->sysex_owner,0xf6U);
    inputs->sysex_owner=MIDI_INPUT_COUNT;
}
void midi_inputs_reset(MidiInputs *inputs) {
    unsigned i;
    for(i=0;i<MIDI_INPUT_COUNT;i++)midi_reset(&inputs->parser[i]);
    inputs->sysex_owner=MIDI_INPUT_COUNT;inputs->sysex_last=0;
}
void midi_inputs_drop(MidiInputs *inputs,unsigned source,MidiRaw raw) {
    if(source>=MIDI_INPUT_COUNT)return;
    if(inputs->sysex_owner==source)abort_sysex(inputs,raw);
    midi_reset(&inputs->parser[source]);
}
void midi_inputs_poll(MidiInputs *inputs,uint32_t now,MidiRaw raw) {
    if(inputs->sysex_owner<MIDI_INPUT_COUNT &&
       (uint32_t)(now-inputs->sysex_last)>SYSEX_TIMEOUT_MS)abort_sysex(inputs,raw);
}
void midi_inputs_feed(MidiInputs *inputs,unsigned source,uint8_t byte,uint32_t now,
                      MidiEvent event,void *context,MidiRaw raw) {
    if(source>=MIDI_INPUT_COUNT)return;
    midi_inputs_poll(inputs,now,raw);
    if(byte==0xffU) { abort_sysex(inputs,raw);midi_inputs_reset(inputs); }
    if(byte==0xf0U && (inputs->sysex_owner==MIDI_INPUT_COUNT || inputs->sysex_owner==source)) {
        inputs->sysex_owner=(uint8_t)source;
        inputs->sysex_last=now;
        if(raw)raw(source,byte);
    } else if(inputs->sysex_owner==source && byte<0xf8U) {
        inputs->sysex_last=now;
        if(raw)raw(source,byte);
        if(byte&0x80U)inputs->sysex_owner=MIDI_INPUT_COUNT;
    }
    /* A concurrent non-owner SysEx is skipped by its own parser until F7.
       Channel events on the other input remain available during the dump. */
    midi_feed(&inputs->parser[source],byte,event,context);
}
