#include "midi_debug.h"
#include "board.h"
#include "GOWIN_M1.h"
#include <stdio.h>
#include <string.h>
/* Keep periodic receive/error status; raw byte hex dumps consumed ROM and
 * delayed MIDI service while adding no playback function. */
static struct {
    uint32_t events,report_ms;
    uint8_t status,a,b,playing,active;
    unsigned tx_pos,tx_len;
    char tx[144];
} debug;
static struct { uint32_t events;uint8_t status,a,b; } pmod;
static void queue(int length) {
    debug.tx_pos=0;debug.tx_len=length>0?(unsigned)length:0;
    if(debug.tx_len>=sizeof(debug.tx))debug.tx_len=sizeof(debug.tx)-1;
}
void midi_debug_init(void) { memset(&debug,0,sizeof(debug));memset(&pmod,0,sizeof(pmod)); }
void midi_debug_event(uint8_t status,uint8_t a,uint8_t b) {
    ++debug.events;debug.status=status;debug.a=a;debug.b=b;
}
void midi_debug_pmod_event(uint8_t status,uint8_t a,uint8_t b) {
    ++pmod.events;pmod.status=status;pmod.a=a;pmod.b=b;
}
void midi_debug_start(int playing) {
    debug.active=1;debug.playing=(uint8_t)(playing!=0);debug.report_ms=board_millis()-5000U;
    queue(snprintf(debug.tx,sizeof(debug.tx),"MIDI READY mode=%s\r\n",debug.playing?"PLAYING":"STOPPED"));
}
void midi_debug_poll(void) {
    uint32_t now;BoardMidiStats m;BoardPmodStats p;
    if(!debug.active)return;
    if(debug.tx_pos<debug.tx_len) {
        if(board_serial_try_putc((uint8_t)debug.tx[debug.tx_pos]))++debug.tx_pos;
        return;
    }
    now=board_millis();if((uint32_t)(now-debug.report_ms)<5000U)return;
    board_midi_stats(&m);board_pmod_stats(&p);
    queue(snprintf(debug.tx,sizeof(debug.tx),"DIN RX=%lu IRQ=%lu OV=%lu DROP=%lu EV=%lu LAST=%02x/%02x/%02x; PMOD RX=%lu OV=%lu EV=%lu LAST=%02x/%02x/%02x\r\n",
        (unsigned long)m.bytes,(unsigned long)m.irqs,(unsigned long)m.overruns,(unsigned long)m.queue_drops,
        (unsigned long)debug.events,(unsigned)debug.status,(unsigned)debug.a,(unsigned)debug.b,
        (unsigned long)p.read_bytes,(unsigned long)p.overruns,(unsigned long)pmod.events,
        (unsigned)pmod.status,(unsigned)pmod.a,(unsigned)pmod.b));
    debug.report_ms=now;
}
