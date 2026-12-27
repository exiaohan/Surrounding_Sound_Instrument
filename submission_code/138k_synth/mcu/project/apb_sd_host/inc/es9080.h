#ifndef ES9080_H
#define ES9080_H
#include <stdint.h>
/* KU5P-matched BCLK APLL (Ni2/No2/FB080000); standard I2S on DATA5/SD3, CH1/3/5/7=L, CH2/4/6/8=R. */
int es9080_init(uint32_t rate);
#endif
