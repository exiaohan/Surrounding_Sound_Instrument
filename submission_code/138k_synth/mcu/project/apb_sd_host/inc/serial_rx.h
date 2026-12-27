#ifndef SERIAL_RX_H
#define SERIAL_RX_H
#include <stdint.h>
void serial_rx_reset(void);
void serial_rx_push(uint8_t ch);
void serial_rx_overflow(void);
/* Caller masks the producer IRQ while popping. */
int serial_rx_pop(void);
#endif
