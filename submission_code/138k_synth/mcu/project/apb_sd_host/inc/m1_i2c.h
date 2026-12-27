#ifndef M1_I2C_H
#define M1_I2C_H
#include <stdint.h>
/* Gowin M1 APB internal I2C at0x5000a000. All waits are bounded. */
#define M1_I2C_HZ 25000UL
#define M1_I2C_PRER 0U
#define M1_I2C_CTR 4U
#define M1_I2C_DATA 8U
#define M1_I2C_COMMAND 12U
#define M1_I2C_EN 0x80U
#define M1_I2C_STA 0x80U
#define M1_I2C_STO 0x40U
#define M1_I2C_RD 0x20U
#define M1_I2C_WR 0x10U
#define M1_I2C_NACK 0x08U
#define M1_I2C_IACK 0x01U
#define M1_I2C_RXACK 0x80U
#define M1_I2C_BUSY 0x40U
#define M1_I2C_AL 0x20U
#define M1_I2C_TIP 0x02U
#define M1_I2C_IF 0x01U
enum { M1_I2C_OK,M1_I2C_TIMEOUT,M1_I2C_NO_ACK,M1_I2C_ARBITRATION,
       M1_I2C_CONFIG,M1_I2C_BUS_BUSY };
typedef struct {
    uint32_t command,before,clear_polls,polls,tip_seen,elapsed_ms;
} m1_i2c_trace_t;
int m1_i2c_init(uint32_t hz);
void m1_i2c_disable(void);
int m1_i2c_write(uint8_t value,int start,int stop);
int m1_i2c_read_last(uint8_t *value);
int m1_i2c_stop(void);
uint32_t m1_i2c_status(void);
uint32_t m1_i2c_last_status(void);
uint32_t m1_i2c_prescaler(void);
const m1_i2c_trace_t *m1_i2c_trace(void);
#endif
