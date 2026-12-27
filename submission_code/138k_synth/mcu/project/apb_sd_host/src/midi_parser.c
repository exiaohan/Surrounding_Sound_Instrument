#include "midi_parser.h"
void midi_reset(MidiParser *p) { p->status=p->count=p->first=p->sysex=p->common=0; }
void midi_feed(MidiParser *p,uint8_t b,MidiEvent event,void *context) {
    uint8_t kind;
    if(b>=0xf8) {
        if(b==0xff) { midi_reset(p);event(context,0xff,0,0); }
        return; /* real-time bytes do not disturb running status or SysEx */
    }
    if(b&0x80) {
        p->count=0;p->common=0;
        if(b>=0xf0) {
            p->status=0;
            if(b==0xf0) p->sysex=1;
            else { p->sysex=0;if(b==0xf1 || b==0xf3) p->common=1;else if(b==0xf2) p->common=2; }
        } else { p->sysex=0;p->status=b; }
        return;
    }
    if(p->sysex) return;
    if(p->common) { --p->common;return; }
    if(!p->status) return;
    kind=p->status&0xf0;
    if(kind==0xc0 || kind==0xd0) { event(context,p->status,b,0);return; }
    if(!p->count) { p->first=b;p->count=1;return; }
    p->count=0;event(context,p->status,p->first,b);
}
