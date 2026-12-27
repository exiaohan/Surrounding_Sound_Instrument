#include "es9080.h"
#include "board.h"
#include "m1_i2c.h"
#include <stdio.h>
#ifndef ES9080_TEST
#include "GOWIN_M1.h"
#define REG32(offset) (*(volatile uint32_t *)(0x60000100UL+(offset)))
#else
extern void es9080_test_gpio_write(uint32_t value);
extern uint32_t es9080_test_gpio_read(void);
extern uint32_t es9080_test_id(void);
extern uint32_t es9080_test_i2c_id(void);
#endif
/* Datasheet uses 8-bit wire addresses. Only the hardware sends these bytes. */
static unsigned sync_addr=0x98U,main_addr=0x90U;
enum { ERR_LINES=6,ERR_VALUE=7 };
enum { PH_RESET,PH_INIT,PH_IDLE,PH_ADDRESS,PH_REGISTER,PH_DATA,
       PH_READ_ADDRESS,PH_READ_DATA,PH_STOP,PH_VERIFY };
static const char *const errors[]={"none","transfer-timeout","NACK","arbitration",
    "controller-config","bus-busy","bus-lines","readback"};
static const char *const phases[]={"reset","controller-init","idle","address","register",
    "data","read-address","read-data","STOP","verify"};
static uint32_t gpio=3,failure_status;
static unsigned failed_reg,error,phase,last_byte;
static unsigned failure_phase,failure_byte,failure_pins;
static m1_i2c_trace_t failure_trace;
#ifdef ES9080_TEST
unsigned es9080_test_failure(unsigned field) {
    switch(field) {
    case 0:return error;case 1:return failure_phase;case 2:return failure_byte;
    case 3:return failure_status;default:return failure_pins;
    }
}
#endif
static void gpio_write(void) {
#ifdef ES9080_TEST
    es9080_test_gpio_write(gpio);
#else
    REG32(0x34)=gpio;
#endif
}
static uint32_t gpio_read(void) {
#ifdef ES9080_TEST
    return es9080_test_gpio_read();
#else
    return REG32(0x38);
#endif
}
/* Keep the first hardware status and physical pins before STOP/core disable. */
static int fail(unsigned reason) {
    if(!error) {
        error=reason;failure_phase=phase;failure_byte=last_byte;
        failure_pins=gpio_read()&3U;failure_status=m1_i2c_last_status();
        failure_trace=*m1_i2c_trace();
    }
    return -1;
}
static void transaction(unsigned reg) {
    failed_reg=reg;error=0;last_byte=0;phase=PH_ADDRESS;
}
static int send(unsigned value,int start,int stop) {
    int result;last_byte=value;result=m1_i2c_write((uint8_t)value,start,stop);
    return result?fail((unsigned)result):0;
}
static void abort_bus(void) {
    /* Cleanup cannot overwrite the original failure snapshot. */
    (void)m1_i2c_stop();
}
static int probe(unsigned address) {
    transaction(202);
    if(send(address,1,1)) {abort_bus();return -1;}
    return 0;
}
static int write_reg(unsigned address,unsigned reg,unsigned value) {
    int status;
    transaction(reg);status=send(address,1,0);
    phase=PH_REGISTER;if(!status)status=send(reg,0,0);
    /* Inspect the data-byte ACK before issuing the independent STOP.
       Keep a data failure snapshot before cleanup; STOP failure is fatal too. */
    phase=PH_DATA;if(!status)status=send(value,0,0);
    if(!status) {
        phase=PH_STOP;status=m1_i2c_stop();
        if(status)status=fail((unsigned)status);
    }
    if(status)abort_bus();
    return status;
}
static int write_sync(unsigned address,unsigned reg,unsigned value) {
    unsigned attempt;
    int result;
    /* Only an address NACK is safe to retry: no register/data was sent.
       Never hide register/data NACK, clocking errors or arbitration loss. */
    for(attempt=1;attempt<=3;attempt++) {
        result=write_reg(address,reg,value);
        if(!result)return 0;
        if(error!=M1_I2C_NO_ACK || failure_phase!=PH_ADDRESS || attempt==3)return -1;
        if((gpio_read()&3U)!=3U || (m1_i2c_status()&M1_I2C_BUSY))return -1;
        printf("ES9080 sync address NACK: reg=%u retry=%u/2 after STOP.\r\n",reg,attempt);
        board_delay(2U*attempt);
    }
    return -1;
}
static int read_reg(unsigned reg,unsigned *value) {
    uint8_t data=0;int status,result;
    transaction(reg);status=send(main_addr,1,0);
    phase=PH_REGISTER;if(!status)status=send(reg,0,0);
    /* Hardware repeated START preserves the device's register pointer. */
    phase=PH_READ_ADDRESS;if(!status)status=send(main_addr|1U,1,0);
    phase=PH_READ_DATA;
    if(!status) {
        result=m1_i2c_read_last(&data);
        if(result)status=fail((unsigned)result);
    }
    if(status)abort_bus();
    *value=data;return status;
}
static int read_check(unsigned reg,unsigned expected) {
    unsigned value;
    if(read_reg(reg,&value))return -1;
    phase=PH_VERIFY;last_byte=value;
    return value==expected?0:fail(ERR_VALUE);
}
/* Require both released pads and controller BUSY/TIP to remain idle.
 * Never clock a stuck bus or continue a partially accepted PLL transaction.
 */
static int idle_bus(void) {
    uint32_t begun=board_millis(),stable=begun,now;
    phase=PH_IDLE;
    for(;;) {
        now=board_millis();
        if((gpio_read()&3U)!=3U ||
           (m1_i2c_status()&(M1_I2C_BUSY|M1_I2C_TIP))) stable=now;
        else if(now-stable>=5U) return 0;
        if(now-begun>=50U) return fail(ERR_LINES);
        board_delay(1);
    }
}
/* Official I2S-slave analog settings. All four output pairs share SD3. */
static const uint8_t config[][2]={
    {0,0x00},{1,0xff},{2,0x01},{5,0xff},{7,0xbb},
    {51,0x80}, /* L mode: override the internal lock mute flag.
                  This is not a measurement of physical APLL lock. */
    {62,0x08},{77,0x00},{79,0x01},{80,0x01},{81,0x00},
    {84,0x30},{85,0x31},{86,0x30},{87,0x31},
    {88,0x30},{89,0x31},{90,0x30},{91,0x31},
    {94,0x00},{95,0x00},{96,0x00},{97,0x00},
    {98,0x00},{99,0x00},{100,0x00},{101,0x00},
    {105,0x40},{106,0x00},{108,0x60},
    {109,0xe4},{111,0x68},{112,0x01},{113,0x8d},
    {115,0x68},{116,0x01},{117,0x8d},
    {119,0xff},{120,0x0f},{121,0xc0},{122,0x08},{124,0x0a},
    {128,0xcc},{129,0x54},{131,0x44},{132,0x44},{133,0x44},{134,0x44},
    {136,0xff},{139,0xff},{140,0x56},{141,0x1a},{142,0x56},{143,0x1a},
    {144,0xf1},{145,0x0c},{146,0x84},{147,0x81},{148,0x8f}
};
static int es9080_attempt_init(uint32_t rate) {
    uint32_t id,backend,feedback;
    unsigned i,attempt;
    int ack_default,ack_alt,result;
#ifdef ES9080_TEST
    id=es9080_test_id();backend=es9080_test_i2c_id();
#else
    id=REG32(0x30);backend=REG32(0x3c);
#endif
    if(id!=0x45533930UL || backend!=0x4d314932UL) {
        printf("ES9080 requires M1 hardware I2C bitstream: audio=%08lx backend=%08lx.\r\n",
               (unsigned long)id,(unsigned long)backend);return -1;
    }
    /* Match the KU5P DATA_CLK/APLL profile (Table12).
       Fixed ratios: Ni=2, Nfb=64 (FB=0x080000), No=2, SYS=1024Fs.
       This profile serves the 44.1/48 kHz families; the FPGA serializer
       in this build remains fixed at 44.1 kHz. */
    if(rate!=44100UL && rate!=48000UL)return -1;
    feedback=0x080000UL;
    failed_reg=255;error=0;phase=PH_RESET;last_byte=0;
    gpio=3;gpio_write();m1_i2c_disable();board_delay(150);
    phase=PH_INIT;result=m1_i2c_init(M1_I2C_HZ);
    if(result) {fail((unsigned)result);goto failed;}
    if(idle_bus())goto failed;
    gpio=7;gpio_write();board_delay(50);
    if(idle_bus())goto failed;
    /* Address-only probes write no registers; reg202 is still the first write.
       Also handle the alternate address pair permitted by register192[2]. */
    for(attempt=1;attempt<=3;attempt++) {
        ack_default=probe(0x98U)==0;
        if(error && error!=M1_I2C_NO_ACK) goto failed;
        ack_alt=0;
        if(!ack_default) {
            ack_alt=probe(0x9aU)==0;
            if(error && error!=M1_I2C_NO_ACK) goto failed;
        }
        if(ack_default || ack_alt) break;
        if(attempt<3) board_delay(20U*attempt);
    }
    if(!ack_default && !ack_alt) goto failed;
    sync_addr=ack_default?0x98U:0x9aU;main_addr=ack_default?0x90U:0x92U;
#define W(a,r,v) do { if(((a)==sync_addr?write_sync((a),(r),(v)):write_reg((a),(r),(v)))) goto failed; } while(0)
    /* Reg202 must be configured first (datasheet p29). */
    W(sync_addr,202,0xc8);board_delay(20);
    W(sync_addr,192,sync_addr==0x98U?0x01U:0x05U);W(sync_addr,193,0x5f);board_delay(2);
    W(sync_addr,196,0x43);
    W(sync_addr,197,feedback&255U);W(sync_addr,198,(feedback>>8)&255U);
    W(sync_addr,199,(feedback>>16)&255U);
    /* APLL sequence: write r202 first, then r200/r201 once, followed by
       r203/r195/r194. Do not add another load pulse. */
    W(sync_addr,200,0x05);W(sync_addr,201,0x08);
    W(sync_addr,203,0x30);W(sync_addr,195,0xff);W(sync_addr,194,0x05);
    board_delay(100); /* Same APLL settling interval as KU5P. */
    if(read_check(225,0x67U)) goto failed;
    for(i=0;i<sizeof(config)/sizeof(config[0]);i++) W(main_addr,config[i][0],config[i][1]);
    W(main_addr,3,0x07);W(main_addr,6,0x1f);
    if(read_check(3,0x07) || read_check(6,0x1f))goto failed;
    W(main_addr,92,0x10);board_delay(2);
    W(main_addr,92,0x0f);board_delay(2);W(main_addr,92,0x00);
    W(main_addr,0,0x02);board_delay(50);
    for(i=84;i<=91;i++) if(read_check(i,0x30U+((i-84U)&1U))) goto failed;
    if(read_check(1,0xffU) || read_check(5,0xffU) || read_check(106,0x00U)) goto failed;
    /* L mode explicitly enables all outputs and commits volume after r92
       has reset its state. Keep DAC readiness low until readback succeeds. */
    W(main_addr,36,0xff);W(main_addr,51,0x80);
    W(main_addr,105,0x00);
    for(i=94;i<=101;i++) W(main_addr,i,0x00);
    W(main_addr,105,0x10);W(main_addr,105,0x00);W(main_addr,105,0x40);
    for(i=94;i<=101;i++) if(read_check(i,0x00)) goto failed;
    if(read_check(36,0xff) || read_check(51,0x80) || read_check(105,0x40)) goto failed;
    board_delay(20);
    gpio=15;gpio_write();
    return 0;
failed:
    gpio=3;gpio_write();m1_i2c_disable();
    printf("DAC %s/%s b=%02x SR=%02lx p=%u r=%u CR=%02lx/%02lx polls=%lu/%lu t=%lu\r\n",
           errors[error],phases[failure_phase],failure_byte,(unsigned long)failure_status,
           failure_pins,failed_reg,(unsigned long)failure_trace.command,(unsigned long)failure_trace.before,
           (unsigned long)failure_trace.clear_polls,(unsigned long)failure_trace.polls,
           (unsigned long)failure_trace.elapsed_ms);
    return -1;
#undef W
}

/* Production startup recovery. A failed attempt has already muted and disabled the
 * controller. Every next attempt resets the entire DAC and starts at r202.
 * No individual data-NACK/arbitration error is treated as an ACK.
 */
int es9080_init(uint32_t rate) {
    unsigned attempt;
    for(attempt=1;attempt<=3;attempt++) {
        if(!es9080_attempt_init(rate))return 0;
        if(!error || error==M1_I2C_CONFIG || attempt==3)return -1;
        board_delay(100);
    }
    return -1;
}
