#include "m1_i2c.h"
#include "board.h"
#ifndef M1_I2C_TEST
#include "GOWIN_M1_i2c.h"
#include <stddef.h>
/* SDK comments name separate RX/SR addresses, but the anonymous unions alias
   RX/TX at08 and SR/CR at0c. Verify the actual official ABI, not those comments. */
typedef char sdk_prer[(offsetof(I2C_TypeDef,PRER)==M1_I2C_PRER)?1:-1];
typedef char sdk_ctr[(offsetof(I2C_TypeDef,CTR)==M1_I2C_CTR)?1:-1];
typedef char sdk_txr[(offsetof(I2C_TypeDef,TXR)==M1_I2C_DATA)?1:-1];
typedef char sdk_rxr[(offsetof(I2C_TypeDef,RXR)==M1_I2C_DATA)?1:-1];
typedef char sdk_cr[(offsetof(I2C_TypeDef,CR)==M1_I2C_COMMAND)?1:-1];
typedef char sdk_sr[(offsetof(I2C_TypeDef,SR)==M1_I2C_COMMAND)?1:-1];
typedef char sdk_enable[(I2C_CTR_EN==M1_I2C_EN)?1:-1];
typedef char sdk_address[(I2C_BASE==0x5000a000UL)?1:-1];
static uint32_t read_reg(unsigned offset) {return *(volatile uint32_t *)(I2C_BASE+offset);}
static void write_reg(unsigned offset,uint32_t value) {*(volatile uint32_t *)(I2C_BASE+offset)=value;}
#define CORE_HZ SystemCoreClock
#else
extern uint32_t m1_i2c_test_read(unsigned offset);
extern void m1_i2c_test_write(unsigned offset,uint32_t value);
#define read_reg m1_i2c_test_read
#define write_reg m1_i2c_test_write
#define CORE_HZ 50000000UL
#endif
#define TIMEOUT_MS 5U
static uint32_t last_status;
static m1_i2c_trace_t trace;
const m1_i2c_trace_t *m1_i2c_trace(void){return &trace;}
uint32_t m1_i2c_status(void){return read_reg(M1_I2C_COMMAND);}
uint32_t m1_i2c_last_status(void){return last_status;}
uint32_t m1_i2c_prescaler(void){return read_reg(M1_I2C_PRER)&0xffffU;}
void m1_i2c_disable(void){
    /* Official CR writes are gated by CTR.EN: acknowledge before disabling. */
    write_reg(M1_I2C_COMMAND,M1_I2C_IACK);
    write_reg(M1_I2C_CTR,0);
}
int m1_i2c_init(uint32_t hz){
    uint32_t scale;
    trace.command=trace.before=trace.clear_polls=trace.polls=trace.tip_seen=trace.elapsed_ms=0;
    if(!hz || hz>100000UL) return M1_I2C_CONFIG;
    scale=CORE_HZ/(5UL*hz);
    if(!scale || scale>65536UL) return M1_I2C_CONFIG;
    m1_i2c_disable();write_reg(M1_I2C_PRER,scale-1);
    write_reg(M1_I2C_COMMAND,M1_I2C_IACK);
    write_reg(M1_I2C_CTR,M1_I2C_EN);last_status=m1_i2c_status();
    if(m1_i2c_prescaler()!=scale-1 || read_reg(M1_I2C_CTR)!=M1_I2C_EN)
        return M1_I2C_CONFIG;
    return M1_I2C_OK;
}
static int command(unsigned cmd){
    uint32_t begun=board_millis(),status;
    trace.command=cmd;trace.before=m1_i2c_status();
    trace.clear_polls=trace.polls=trace.tip_seen=trace.elapsed_ms=0;
    /* Confirm IACK took effect before issuing another command. A delayed
       completion from the preceding STOP must not count as this byte. */
    write_reg(M1_I2C_COMMAND,M1_I2C_IACK);
    do {
        status=m1_i2c_status();last_status=status;trace.clear_polls++;
        trace.elapsed_ms=board_millis()-begun;
        if(trace.elapsed_ms>=TIMEOUT_MS)return M1_I2C_TIMEOUT;
    } while(status&M1_I2C_IF);
    write_reg(M1_I2C_COMMAND,cmd|M1_I2C_IACK);
    for(;;){
        status=m1_i2c_status();last_status=status;trace.polls++;
        trace.elapsed_ms=board_millis()-begun;
        if(status&M1_I2C_TIP)trace.tip_seen=1;
        if(status&M1_I2C_AL) return M1_I2C_ARBITRATION;
        /* WR/RD must actually start before a terminal ACK is interpreted.
           STOP-only never asserts TIP and uses the separate IF/BUSY path. */
        if((status&M1_I2C_IF) && !(status&M1_I2C_TIP) &&
           (!(cmd&(M1_I2C_WR|M1_I2C_RD)) || trace.tip_seen))break;
        if(trace.elapsed_ms>=TIMEOUT_MS) return M1_I2C_TIMEOUT;
    }
    if((cmd&M1_I2C_WR) && (status&M1_I2C_RXACK)) return M1_I2C_NO_ACK;
    if(cmd&M1_I2C_STO){
        begun=board_millis();
        while((status=m1_i2c_status())&M1_I2C_BUSY){
            last_status=status;trace.polls++;trace.elapsed_ms=board_millis()-begun;
            if(status&M1_I2C_AL) return M1_I2C_ARBITRATION;
            if(trace.elapsed_ms>=TIMEOUT_MS) return M1_I2C_BUS_BUSY;
        }
        last_status=status;
    }
    return M1_I2C_OK;
}
int m1_i2c_write(uint8_t value,int start,int stop){
    unsigned cmd=M1_I2C_WR;
    write_reg(M1_I2C_DATA,value);
    if(start)cmd|=M1_I2C_STA;
    if(stop)cmd|=M1_I2C_STO;
    return command(cmd);
}
int m1_i2c_read_last(uint8_t *value){
    int status=command(M1_I2C_RD|M1_I2C_NACK|M1_I2C_STO);
    if(!status)*value=(uint8_t)read_reg(M1_I2C_DATA);
    return status;
}
int m1_i2c_stop(void){return command(M1_I2C_STO);}
