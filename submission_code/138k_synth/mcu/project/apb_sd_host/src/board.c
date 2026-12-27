#include "board.h"
#include "GOWIN_M1.h"
#include "uart.h"
#include "serial_rx.h"
#include "midi_din_rx.h"
#include "midi_debug.h"
static volatile uint32_t ticks;
static volatile uint32_t midi_bytes,midi_irqs,midi_overruns;
static uint32_t pmod_read_bytes;
#define PMOD_UART_REG(offset) (*(volatile uint32_t *)(0x60000900UL+(offset)))
void SysTick_Handler(void) { ++ticks; }
uint32_t board_millis(void) { return ticks; }
void board_delay(uint32_t ms) {
    uint32_t start = ticks;
    while ((uint32_t)(ticks - start) < ms) {}
}
void board_init(void) {
    SystemCoreClockUpdate();
    SysTick_Config(SystemCoreClock / 1000U);
    serial_rx_reset();midi_din_rx_reset();midi_debug_init();
    midi_bytes=midi_irqs=midi_overruns=0;pmod_read_bytes=0;
    uart_init(UART0, 115200, 1, 1, 0, 1, 0, 0);
    UART0->INTCLEAR=UART_INTCLEAR_RXIRQ;
    NVIC_SetPriority(UART0_IRQn,0);
    NVIC_EnableIRQ(UART0_IRQn);
    uart_init(UART1,31250,0,1,0,1,0,1);
    UART1->INTCLEAR=UART_INTCLEAR_RXIRQ|UART_INTCLEAR_RXORIRQ;
    NVIC_SetPriority(UART1_IRQn,0);
    NVIC_EnableIRQ(UART1_IRQn);
    board_pmod_discard();
}
static uint8_t uart_rx_byte(UART_TypeDef *uart) {
#ifdef BOARD_UART_TEST
    extern uint8_t board_uart_test_read(UART_TypeDef *uart);
    return board_uart_test_read(uart);
#else
    return (uint8_t)uart->DATA;
#endif
}
void UART1_Handler(void) {
    uint8_t byte;
    ++midi_irqs;
    UART1->INTCLEAR=UART_INTCLEAR_RXIRQ|UART_INTCLEAR_RXORIRQ;
    if(UART1->STATE & UART_STATE_RXOR) {
        ++midi_overruns;midi_din_rx_overflow();UART1->STATE=UART_STATE_RXOR;
    }
    while(UART1->STATE & UART_STATE_RXBF) {
        byte=uart_rx_byte(UART1);++midi_bytes;
        midi_din_rx_push(byte);
    }
}
void UART0_Handler(void) {
    UART0->INTCLEAR=UART_INTCLEAR_RXIRQ;
    if(UART0->STATE & UART_STATE_RXOR) {
        serial_rx_overflow(); UART0->STATE=UART_STATE_RXOR;
    }
    while(UART0->STATE & UART_STATE_RXBF) serial_rx_push(uart_rx_byte(UART0));
}
int board_serial_getc(void) {
    uint32_t mask=__get_PRIMASK();
    int ch;
    __disable_irq(); ch=serial_rx_pop(); __set_PRIMASK(mask);
    return ch;
}
int board_midi_getc(void) {
    uint32_t mask=__get_PRIMASK();int ch;
    __disable_irq();ch=midi_din_rx_pop();__set_PRIMASK(mask);
    return ch;
}
void board_pmod_discard(void) {
    PMOD_UART_REG(0x14)=1U;
}
int board_pmod_getc(void) {
    uint32_t data;
    if(PMOD_UART_REG(8)&12U) { board_pmod_discard();return -2; }
    data=PMOD_UART_REG(4);
    if(!(data&256U))return -1;
    ++pmod_read_bytes;
    return (int)(data&255U);
}
void board_pmod_stats(BoardPmodStats *stats) {
    stats->id=PMOD_UART_REG(0);stats->bytes=PMOD_UART_REG(0x20);
    stats->read_bytes=pmod_read_bytes;stats->overruns=PMOD_UART_REG(0x18);
    stats->framing=PMOD_UART_REG(0x1c);stats->level=PMOD_UART_REG(0x0c);
    stats->divider=PMOD_UART_REG(0x10);stats->status=PMOD_UART_REG(8);
    /* MU01 has no offset28. Keep the trace firmware usable on that bitstream. */
    stats->pins=stats->id==0x4d553032UL ? PMOD_UART_REG(0x28) : 0xffffffffUL;
}
int board_pmod_try_putc(uint8_t ch) {
    if(PMOD_UART_REG(8)&2U)return 0;
    PMOD_UART_REG(4)=ch;
    return 1;
}
void board_midi_stats(BoardMidiStats *stats) {
    uint32_t mask=__get_PRIMASK();__disable_irq();
    stats->bytes=midi_bytes;stats->irqs=midi_irqs;stats->overruns=midi_overruns;
    stats->queue_drops=midi_din_rx_drops();stats->divider=UART1->BAUDDIV;
    stats->control=UART1->CTRL;stats->state=UART1->STATE;
    __set_PRIMASK(mask);
}
int board_serial_try_putc(uint8_t ch) {
    if(UART0->STATE & UART_STATE_TXBF) return 0;
    UART0->DATA=ch;
    return 1;
}
