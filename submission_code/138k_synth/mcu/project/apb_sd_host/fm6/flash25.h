// ---------------------------------------------------------------------------
// flash25.h - 25Q SPI preset flash, read-only boot path (bit-bang SPI).
//
// Image layout:
//   0x000000  header page: "DX7P" + version(0x01) + 3B rsvd + CRC32(bank A) LE
//   0x001000  bank A: 32 x 128B DX7 packed voices
//   0x002000  user bank (not used yet)
// ---------------------------------------------------------------------------
#ifndef FLASH25_H
#define FLASH25_H

#include <stdint.h>

#define FLASH25_HDR_ADDR   0x000000u
#define FLASH25_BANKA_ADDR 0x001000u
#define FLASH25_BANKU_ADDR 0x002000u
#define FLASH25_BANK_SIZE  4096u
#define FLASH25_VERSION    0x01u

// Shared 4 KB bank buffer, one allocation serving three roles (they never
// overlap in time): boot bank-A RAM cache (program changes load from RAM,
// no flash read on the MIDI path), SysEx bulk-dump edit buffer, and
// flash25_store_preset read-modify-write scratch.
extern uint8_t g_bank_ram[FLASH25_BANK_SIZE];

// JEDEC ID (cmd 0x9F, 3 bytes). 0x000000 / 0xFFFFFF = no flash on the bus.
uint32_t flash25_jedec_id(void);

// Raw standard read (cmd 0x03).
void flash25_read(uint32_t addr, uint8_t *buf, int len);

// Verify header magic/version and bank A CRC32. 0 = ok, negative = bad.
int flash25_check_bank(void);

// Read packed voice `preset_idx` (0..31) from bank A into engine voice
// `voice` via patch_load_voice. name (optional, >=11 bytes) gets the
// NUL-terminated 10-char DX7 voice name. 0 = ok, negative = read/bank bad.
int flash25_read_preset(int voice, int preset_idx, char *name);

// ---- write path (STORE) -------------------------------------------------------
// 4KB sector erase (cmd 0x20) and page program (cmd 0x02, len <= 256, must
// not cross a 256B page boundary). Both do WREN + WIP polling internally.
// 0 = ok, -1 = write-enable latch refused, -2 = WIP timeout.
int flash25_erase_4k(uint32_t addr);
int flash25_program(uint32_t addr, const uint8_t *buf, int len);

// Store a packed voice into user bank slot `preset_idx`: read the whole 4KB
// user bank, patch the 128B slot, erase, reprogram, verify the slot.
// 0 = ok, negative = erase/program error or -3 = verify mismatch.
int flash25_store_preset(int preset_idx, const uint8_t packed[128]);

// Store a whole 4KB bank image at `bank_addr` (sector-aligned): erase,
// program 16 pages, read back and verify. 0 = ok, negative as above.
int flash25_store_bank(uint32_t bank_addr, const uint8_t bank[FLASH25_BANK_SIZE]);

// ---- background poll hook --------------------------------------------------
// Long erase/program WIP waits would otherwise starve the 1-byte UART RX
// buffer. flash25 calls fw_bg_poll() inside its wait loops; firmware
// (main.c) overrides this weak no-op to pump the MIDI parser. Host tests
// keep the no-op.
void fw_bg_poll(void);

#endif
