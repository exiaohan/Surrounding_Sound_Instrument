#ifndef SD_CARD_H
#define SD_CARD_H
#include <stdint.h>
/* Official FIFO max depth is 10 (4KiB). Leave one 512B sector of headroom. */
#define SD_READ_BATCH_SECTORS 7UL
/* External 32KiB BSRAM stage; official RX FIFO remains at legal depth10. */
#define SD_DMA_READ_BATCH_SECTORS 63UL
int sd_card_init(void);
int sd_card_read(uint32_t sector, uint8_t *data);
int sd_card_read_blocks(uint32_t sector,uint8_t *data,uint32_t count);
uint32_t sd_card_clock_hz(void);
uint32_t sd_card_read_batch_size(void);
typedef struct {
    uint32_t transfers,sectors,clear_ms,clear_polls,clear_retries,fifo_waits,fallbacks;
    uint32_t dma_transfers,dma_sectors;
} SdReadStats;
void sd_card_read_stats_reset(void);
void sd_card_read_stats_get(SdReadStats *stats);
int sd_card_read_to_ddr(uint32_t sector,uint32_t count);
int sd_card_write(uint32_t sector, const uint8_t *data);
int sd_card_sync(void);
uint32_t sd_card_sectors(void);
uint32_t sd_card_last_error(void);
#endif
