#ifndef BOARD_H
#define BOARD_H
#include <stdint.h>
void board_init(void);
uint32_t board_millis(void);
void board_delay(uint32_t ms);
/* Nonblocking UART0 RX: -1 empty, -2 overflow (discarded pending input). */
int board_serial_getc(void);
/* Independent UART1 MIDI DIN RX, 31250 8N1; same -1/-2 contract. */
int board_midi_getc(void);
/* Independent PMOD1 UART, 115200 8N1. RX follows the same -1/-2 contract.
   TX is raw MIDI only; no automatic echo or debug text. */
int board_pmod_getc(void);
int board_pmod_try_putc(uint8_t ch);
void board_pmod_discard(void);
typedef struct {
    uint32_t id,bytes,read_bytes,overruns,framing,level,divider,status,pins;
} BoardPmodStats;
void board_pmod_stats(BoardPmodStats *stats);
typedef struct {
    uint32_t bytes,irqs,overruns,queue_drops,divider,control,state;
} BoardMidiStats;
void board_midi_stats(BoardMidiStats *stats);
/* Nonblocking UART0 TX: returns 1 if queued, 0 if the TX buffer is full. */
int board_serial_try_putc(uint8_t ch);
#endif
