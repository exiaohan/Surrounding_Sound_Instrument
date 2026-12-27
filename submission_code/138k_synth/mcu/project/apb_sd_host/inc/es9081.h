#ifndef ES9081_H
#define ES9081_H
#include <stdint.h>
/* Fixed44.1kHz I2S32 slave, BCLK APLL. Accepts either legacy M1I3/DATA5
 * stereo duplication or M1I8 DATA2..DATA5 channel routing. WS/SD stay low
 * until all DAC configuration and readback completes. */
int es9081_init(uint32_t rate);
#endif
