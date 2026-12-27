#ifndef FM_CONTROL_H
#define FM_CONTROL_H
#include <stdint.h>
int fm_control_init(void);
void fm_control_start(void);
void fm_control_stop(void);
void fm_control_byte(uint8_t byte);
void fm_control_event(uint8_t status,uint8_t a,uint8_t b);
void fm_control_poll(void);
uint32_t fm_control_fault(void);
#endif
