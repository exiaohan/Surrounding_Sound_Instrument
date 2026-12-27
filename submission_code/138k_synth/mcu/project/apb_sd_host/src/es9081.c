#include "es9081.h"
#include "board.h"
#include "m1_i2c.h"
#include <stdio.h>
#ifndef ES9081_TEST
#include "GOWIN_M1.h"
#define REG32(offset) (*(volatile uint32_t *)(0x60000100UL+(offset)))
#else
extern void es9081_test_gpio_write(uint32_t value);
extern uint32_t es9081_test_gpio_read(void);
extern uint32_t es9081_test_id(void);
extern uint32_t es9081_test_i2c_id(void);
#endif
/* Datasheet uses 8-bit wire addresses. Only the hardware sends these bytes. */
static unsigned main_addr=0x90U;
enum { ERR_LINES=6,ERR_VALUE=7,ERR_CLOCK=8 };
enum { PH_RESET,PH_INIT,PH_IDLE,PH_ADDRESS,PH_REGISTER,PH_DATA,
       PH_READ_ADDRESS,PH_READ_DATA,PH_STOP,PH_VERIFY };
static const char *const errors[]={"none","transfer-timeout","NACK","arbitration",
    "controller-config","bus-busy","bus-lines","readback","clock-invalid"};
static const char *const phases[]={"reset","controller-init","idle","address","register",
    "data","read-address","read-data","STOP","verify"};
static uint32_t gpio=3,failure_status;
static unsigned failed_reg,error,phase,last_byte;
static unsigned failure_phase,failure_byte,failure_pins;
static m1_i2c_trace_t failure_trace;
#ifdef ES9081_TEST
unsigned es9081_test_failure(unsigned field) {
    switch(field) {
    case 0:return error;case 1:return failure_phase;case 2:return failure_byte;
    case 3:return failure_status;default:return failure_pins;
    }
}
#endif
static void gpio_write(void) {
#ifdef ES9081_TEST
    es9081_test_gpio_write(gpio);
#else
    REG32(0x34)=gpio;
#endif
}
static uint32_t gpio_read(void) {
#ifdef ES9081_TEST
    return es9081_test_gpio_read();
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
    transaction(255);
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
    if(reg==0)expected|=(main_addr-0x90U)<<3;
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

/* Ported from ES9081_BCLK_ONLY v14. Keep the main system at44.1kHz
 * and0dB: only the startup protocol/ordering is borrowed, not its48k tone. */
#define ES9081_I2C_HZ 12500UL
static const uint8_t base_config[][2]={
    {0,0x00},{1,0x00},{2,0x83},{3,0x02},{5,0x24},
    {6,0x81},{7,0xc0},{100,0xff}
};
static const uint8_t audio_config[][2]={
    {8,0x60},{9,0x61},{10,0x60},{11,0x61},
    {12,0x60},{13,0x61},{14,0x60},{15,0x61},
    {49,0x00},{51,0x1f},{72,0x09},{73,0x00},{74,0x00},{75,0xe0},
    {86,0x00},{87,0x02},{88,0x02},{89,0x02},{90,0x02},
    {91,0x02},{92,0x02},{93,0x02},{94,0x02},{95,0x00},
    {96,0x00},{97,0x00},{98,0x00},{99,0x00},
    {101,0x23},{102,0x04},{103,0x04},{104,0x00},{105,0x00},
    {7,0xc4},{1,0x00},{6,0x81}
};
// Registers 8..15 select TDM input line in bits[6:5] and slot in bits[4:0].
// M1I8 drives one stereo pair on each DATA2..DATA5 line.
static const uint8_t audio_config_4lane[][2]={
    {8,0x00},{9,0x01},{10,0x20},{11,0x21},
    {12,0x40},{13,0x41},{14,0x60},{15,0x61},
    {49,0x00},{51,0x1f},{72,0x0f},{73,0x00},{74,0x00},{75,0xe0},
    {86,0x00},{87,0x02},{88,0x02},{89,0x02},{90,0x02},
    {91,0x02},{92,0x02},{93,0x02},{94,0x02},{95,0x00},
    {96,0x00},{97,0x00},{98,0x00},{99,0x00},
    {101,0x23},{102,0x04},{103,0x04},{104,0x00},{105,0x00},
    {7,0xc4},{1,0x00},{6,0x81}
};
static const uint8_t base_readback[][2]={
    {0,0x00},{1,0x00},{2,0x83},{3,0x02},{5,0x24},{6,0x81},{7,0xc0},
    {100,0xff},{121,0x2d},{122,0x3f},{123,0x0e},{130,0x40},
    {124,0x00},{125,0x00},{126,0x10},{127,0x00},{128,0x30},{129,0x10}
};
static unsigned status_format,status_format_read;
/* With WS/SD deliberately low, require only the real APLL lock bit.
 * PCM/ratio checks are not meaningful at this phase. No I2C after stream-on. */
static int pll_ready(uint32_t began) {
    unsigned stable=0;
    do {
        if(read_reg(224,&status_format))return -1;
        status_format_read=1;
        if(board_millis()-began>=500U)break;
        if(status_format&1U) {if(++stable==3U)return 0;}
        else stable=0;
        board_delay(10);
    } while(board_millis()-began<500U);
    transaction(224);phase=PH_VERIFY;last_byte=status_format;
    return fail(ERR_CLOCK);
}
static int es9081_attempt_init(uint32_t rate) {
    uint32_t id,backend,lock_started;
    unsigned i,attempt,found=0,chip_id=0;
    unsigned audio_config_count;
    const uint8_t (*selected_audio_config)[2];
    int frame8_capability;
    int result;
#ifdef ES9081_TEST
    id=es9081_test_id();backend=es9081_test_i2c_id();
#else
    id=REG32(0x30);backend=REG32(0x3c);
#endif
    error=0;failed_reg=255;phase=PH_RESET;last_byte=0;
    failure_phase=PH_RESET;failure_byte=0;failure_status=0;failure_pins=0;
    status_format=status_format_read=0;
    frame8_capability=(backend==0x4d314938UL);
    if(id!=0x45533930UL || (!frame8_capability && backend!=0x4d314933UL) || rate!=44100UL) {
        printf("ES9081 requires M1I3 or M1I8 WS/SD startup gate and fixed44100Hz: audio=%08lx backend=%08lx rate=%lu.\r\n",
               (unsigned long)id,(unsigned long)backend,(unsigned long)rate);
        return -1;
    }
    selected_audio_config=frame8_capability?audio_config_4lane:audio_config;
    audio_config_count=frame8_capability?
        (unsigned)(sizeof(audio_config_4lane)/sizeof(audio_config_4lane[0])):
        (unsigned)(sizeof(audio_config)/sizeof(audio_config[0]));
    gpio=3;gpio_write();m1_i2c_disable();board_delay(150);
    phase=PH_INIT;result=m1_i2c_init(ES9081_I2C_HZ);
    if(result){fail((unsigned)result);goto failed;}
    if(idle_bus())goto failed;
    gpio=7;gpio_write();board_delay(50);
    if(idle_bus())goto failed;
    printf("ES9081 M1 hardware I2C v3: base=5000a000 hz=%lu prer=%lu pins=%u data_STOP=separate.\r\n",
           (unsigned long)ES9081_I2C_HZ,(unsigned long)m1_i2c_prescaler(),gpio_read()&3U);
    /* One register interface, no ES9080 sync address0x98/0x9a. */
    for(attempt=1;attempt<=3 && !found;attempt++) {
        for(i=0;i<4;i++) {
            unsigned address=0x90U+2U*i;
            result=probe(address);
            printf("ES9081 I2C probe %u: 7bit=%02x wire=%02x %s.\r\n",
                   attempt,address>>1,address,result?"NACK":"ACK");
            if(!result){main_addr=address;found=1;break;}
            if(error!=M1_I2C_NO_ACK)goto failed;
        }
        if(!found && attempt<3)board_delay(20U*attempt);
    }
    if(!found)goto failed;
    if(read_reg(225,&chip_id))goto failed;
    if(chip_id!=0x73U){phase=PH_VERIFY;last_byte=chip_id;fail(ERR_VALUE);goto failed;}
    printf("ES9081 identified: ID=%02x 7bit=%02x; configuring new register map.\r\n",chip_id,main_addr>>1);
#define W(r,v) do {if(write_reg(main_addr,(r),(v)|((r)==0?((main_addr-0x90U)<<3):0U)))goto failed;} while(0)
    for(i=0;i<sizeof(base_config)/sizeof(base_config[0]);i++)W(base_config[i][0],base_config[i][1]);
    /* Match the reference's v10/v14 ordering: core gated, PLL dividers
     * checked before enable, then LOAD repeated with all PLL blocks on. */
    W(121,0x28);W(122,0x30);W(123,0x0e);board_delay(20);
    W(130,0x40);
    W(124,0x00);W(125,0x00);W(126,0x10);
    W(127,0x00);W(128,0x32);W(129,0x10);
    W(127,0x00);W(128,0x30);W(129,0x10);
    for(i=12;i<sizeof(base_readback)/sizeof(base_readback[0]);i++)
        if(read_check(base_readback[i][0],base_readback[i][1]))goto failed;
    W(122,0x33);board_delay(1);
    W(122,0x37);board_delay(1);
    W(122,0x3f);board_delay(1);
    W(127,0x00);W(128,0x32);W(129,0x10);
    W(127,0x00);W(128,0x30);W(129,0x10);
    lock_started=board_millis(); /* budget starts at final LOAD commit */
    W(121,0x2d);board_delay(20);
    puts("ES9081 reference v14: dividers reloaded after PLL enable; BCLK2822400 SYS target22579200; WS/SD held LOW.");
    if(pll_ready(lock_started))goto failed;
    for(i=0;i<sizeof(base_readback)/sizeof(base_readback[0]);i++)
        if(read_check(base_readback[i][0],base_readback[i][1]))goto failed;
    if(read_reg(224,&status_format))goto failed;
    phase=PH_VERIFY;last_byte=status_format;
    if(!(status_format&1U)){fail(ERR_CLOCK);goto failed;}
    printf("ES9081 PLL LOCKED: r224=%02x before I2S; FORCE_PLL_LOCK=0.\r\n",status_format);
    for(i=0;i<audio_config_count;i++)W(selected_audio_config[i][0],selected_audio_config[i][1]);
    for(i=0;i<audio_config_count;i++)
        if(read_check(selected_audio_config[i][0],selected_audio_config[i][1]))goto failed;
    W(1,0x10);if(read_check(1,0x10))goto failed;
    W(6,0x01);if(read_check(6,0x01))goto failed;
    W(0,0x01);if(read_check(0,0x01))goto failed;
    board_delay(100);
    W(100,0x00);if(read_check(100,0x00))goto failed;
    puts("ES9081 ALL I2C CONFIG DONE: 71 writes verified; enabling WS/SD; no playback I2C polling.");
    gpio=15;gpio_write(); /* M1I3/M1I8 start WS/SD at a full frame boundary. */
    if(frame8_capability)
        printf("ES9081 configured: ID=73, CH1/2=DATA2, CH3/4=DATA3, CH5/6=DATA4, CH7/8=DATA5; I2S24/slot32, Fs=44100.\r\n");
    else
        printf("ES9081 configured: ID=73, CH1/3/5/7=L CH2/4/6/8=R, DATA5/SD3, I2S24/slot32, Fs=44100, PLL=BCLK, SYS target22579200, volume=0dB(02).\r\n");
    return 0;
failed:
    gpio=3;gpio_write();m1_i2c_disable();
    printf("ES9081 failure: reason=%s stage=%s byte=%02x SR=%02lx pins=%u reg=%u.\r\n",
           errors[error],phases[failure_phase],failure_byte,(unsigned long)failure_status,failure_pins,failed_reg);
    printf("ES9081 I2C trace: CR=%02lx before=%02lx clear=%lu polls=%lu TIP_seen=%lu ms=%lu.\r\n",
           (unsigned long)failure_trace.command,(unsigned long)failure_trace.before,
           (unsigned long)failure_trace.clear_polls,(unsigned long)failure_trace.polls,
           (unsigned long)failure_trace.tip_seen,(unsigned long)failure_trace.elapsed_ms);
    printf("ES9081 status: ID=%02x r224=%02x sampled=%u; CHIP_EN=0 WS/SD disabled.\r\n",
           chip_id,status_format,status_format_read);
    return -1;
#undef W
}
int es9081_init(uint32_t rate) {
    unsigned attempt;
    for(attempt=1;attempt<=3;attempt++) {
        printf("ES9081 STARTUP attempt=%u/3: CHIP_EN low=150ms high-settle=50ms idle=5ms.\r\n",attempt);
        if(!es9081_attempt_init(rate))return 0;
        if(!error || error==M1_I2C_CONFIG || attempt==3)return -1;
        printf("ES9081 STARTUP recovery: full DAC reset.\r\n");board_delay(100);
    }
    return -1;
}
