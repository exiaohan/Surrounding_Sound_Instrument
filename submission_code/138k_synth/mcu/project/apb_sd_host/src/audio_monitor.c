#include "audio_monitor.h"
#include "audio.h"
#include "board.h"
#include <stdio.h>
#include <string.h>

/* AUD3 exposes an 8-bit Gray-synchronized mailbox-miss counter. At 44.1 kHz
 * it can wrap in 5.8 ms. A 1 ms poll normally disambiguates wraps; gaps >=5 ms
 * are flagged rather than claiming an exact total. No audio MMIO is written.
 * UART output drains one byte per call and never delays the MIDI parser. */
static struct {
    uint32_t sample_ms,report_ms,total,reported,ambiguous,lock_changes;
    uint32_t max_gap,min_level,frames,bclk,base_frames,base_bclk,underruns;
    uint8_t raw,clock,pending;
    unsigned tx_pos,tx_len;
    char tx[384];
} monitor;

void audio_monitor_begin(void) {
    int length;
    memset(&monitor,0,sizeof(monitor));
    monitor.sample_ms=monitor.report_ms=board_millis();
    monitor.raw=(uint8_t)audio_cdc_faults();
    monitor.clock=(uint8_t)audio_clock_status();
    monitor.min_level=audio_level();
    monitor.frames=monitor.base_frames=audio_frames();
    monitor.bclk=monitor.base_bclk=audio_bclk_count();
    length=snprintf(monitor.tx,sizeof(monitor.tx),
        "CDC start raw=%u pll=%02x poll=1ms.\r\n",
        (unsigned)monitor.raw,(unsigned)monitor.clock);
    if(length>0) monitor.tx_len=(unsigned)length;
}

void audio_monitor_poll(uint32_t rx_errors) {
    uint32_t now=board_millis(),gap=now-monitor.sample_ms,level;
    uint8_t raw,clock;
    int length;
    if(gap) {
        raw=(uint8_t)audio_cdc_faults();
        clock=(uint8_t)audio_clock_status();
        if(gap>monitor.max_gap) monitor.max_gap=gap;
        if(gap>=5) ++monitor.ambiguous;
        if(clock!=monitor.clock) { ++monitor.lock_changes;monitor.pending=1; }
        /* Rebase during a sampled PLL reset: counter reset is not 256 misses.
         * A complete loss/relock between polls remains a visibility limit. */
        if(clock==15 && monitor.clock==15) {
            unsigned delta=(uint8_t)(raw-monitor.raw);
            if(delta) { monitor.total+=delta;monitor.pending=1; }
        }
        monitor.raw=raw;monitor.clock=clock;monitor.sample_ms=now;
        level=audio_level();if(level<monitor.min_level) monitor.min_level=level;
        monitor.frames=audio_frames();monitor.bclk=audio_bclk_count();
        monitor.underruns=audio_underruns();
    }
    if(monitor.tx_pos==monitor.tx_len &&
        ((monitor.pending && (uint32_t)(now-monitor.report_ms)>=1000) ||
         (uint32_t)(now-monitor.report_ms)>=5000)) {
        length=snprintf(monitor.tx,sizeof(monitor.tx),
            "CDC %lu dt%lu +%lu t%lu raw%u gap%lu amb%lu pll%02x chg%lu min%lu u%lu f%lu b%lu rx%lu\r\n",
            (unsigned long)now,(unsigned long)(now-monitor.report_ms),
            (unsigned long)(monitor.total-monitor.reported),(unsigned long)monitor.total,
            (unsigned)monitor.raw,(unsigned long)monitor.max_gap,
            (unsigned long)monitor.ambiguous,(unsigned)monitor.clock,
            (unsigned long)monitor.lock_changes,(unsigned long)monitor.min_level,
            (unsigned long)monitor.underruns,(unsigned long)(monitor.frames-monitor.base_frames),
            (unsigned long)(monitor.bclk-monitor.base_bclk),(unsigned long)rx_errors);
        monitor.tx_pos=0;
        monitor.tx_len=length>0 ? (unsigned)length : 0;
        if(monitor.tx_len>=sizeof(monitor.tx)) monitor.tx_len=sizeof(monitor.tx)-1;
        monitor.report_ms=now;monitor.reported=monitor.total;monitor.pending=0;
        monitor.base_frames=monitor.frames;monitor.base_bclk=monitor.bclk;
        monitor.max_gap=0;monitor.min_level=audio_level();
    }
    if(monitor.tx_pos<monitor.tx_len &&
       board_serial_try_putc((uint8_t)monitor.tx[monitor.tx_pos])) ++monitor.tx_pos;
}
