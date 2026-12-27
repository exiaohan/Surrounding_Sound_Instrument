#include "serial_rx.h"
#define RX_SIZE 4096U
static volatile uint8_t rx[RX_SIZE];
static volatile uint16_t head,tail;
static volatile uint8_t lost;
void serial_rx_reset(void) { head=tail=0; lost=0; }
void serial_rx_overflow(void) { lost=1; }
void serial_rx_push(uint8_t ch) {
    uint16_t next=(uint16_t)((head+1U)&(RX_SIZE-1U));
    if(next==tail) lost=1;
    else { rx[head]=ch; head=next; }
}
int serial_rx_pop(void) {
    int ch;
    if(lost) { tail=head; lost=0; return -2; }
    if(tail==head) return -1;
    ch=rx[tail]; tail=(uint16_t)((tail+1U)&(RX_SIZE-1U)); return ch;
}
