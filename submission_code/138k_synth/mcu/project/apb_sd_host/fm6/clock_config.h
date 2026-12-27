// M1 hybrid build: 50MHz, exact average44100Hz common sample tick.
// OPS performs960 enabled cycles per frame; EGS drains one extra cycle.
#ifndef CLOCK_CONFIG_H
#define CLOCK_CONFIG_H

#include <stdint.h>

#define FW_CLOCK_BUILD_TAG "M1-HYBRID-44K1"
#define FW_CORE_CLOCK_HZ_NUM 50000000ULL
#define FW_CORE_CLOCK_HZ_DEN 1ULL
#define FW_AUDIO_RATE_NUM 44100ULL
#define FW_AUDIO_RATE_DEN 1ULL
#define FW_AUDIO_SAMPLE_RATE_HZ ((double)FW_AUDIO_RATE_NUM / (double)FW_AUDIO_RATE_DEN)
#define FW_AUDIO_SAMPLE_RATE_TEXT "44100 Hz common frame tick"
#define FW_CORE_CLOCK_TEXT "50000000 Hz"

// Rounded cycle counts, folded at compile time for literal rate/time arguments.
#define FW_CYCLES_AT_HZ(rate) \
    ((uint32_t)((FW_CORE_CLOCK_HZ_NUM + (FW_CORE_CLOCK_HZ_DEN * (rate)) / 2ULL) / \
                (FW_CORE_CLOCK_HZ_DEN * (rate))))
#define FW_CYCLES_US(us) \
    ((uint32_t)((FW_CORE_CLOCK_HZ_NUM * (us) + FW_CORE_CLOCK_HZ_DEN * 500000ULL) / \
                (FW_CORE_CLOCK_HZ_DEN * 1000000ULL)))

#define FW_PERF_TICK_CYCLES FW_CYCLES_AT_HZ(100u)
#define FW_HALF_SECOND_CYCLES FW_CYCLES_AT_HZ(2u)
// simpleuart uses a '>' terminal test, so one bit lasts cfg_divider + 2 clocks.
#define FW_DEBUG_UART_DIV (FW_CYCLES_AT_HZ(115200u) - 2u)
#define FW_MIDI_UART_DIV (FW_CYCLES_AT_HZ(31250u) - 2u)

#endif
