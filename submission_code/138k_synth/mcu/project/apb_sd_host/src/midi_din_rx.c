#include "midi_din_rx.h"
static volatile uint8_t buffer[MIDI_DIN_RX_SIZE];
static volatile uint16_t head,tail;
static volatile uint8_t lost;
static volatile uint32_t drops;
void midi_din_rx_reset(void) { head=tail=0;lost=0;drops=0; }
void midi_din_rx_overflow(void) { lost=1; }
void midi_din_rx_push(uint8_t byte) {
    uint16_t next=(uint16_t)((head+1U)&(MIDI_DIN_RX_SIZE-1U));
    if(next==tail) { lost=1;++drops; }
    else { buffer[head]=byte;head=next; }
}
int midi_din_rx_pop(void) {
    int byte;
    if(lost) { tail=head;lost=0;return -2; }
    if(head==tail)return -1;
    byte=buffer[tail];tail=(uint16_t)((tail+1U)&(MIDI_DIN_RX_SIZE-1U));
    return byte;
}

uint32_t midi_din_rx_drops(void) { return drops; }
