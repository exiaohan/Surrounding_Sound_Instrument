#ifndef FPGA_UART_H
#define FPGA_UART_H

#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"

void fpga_uart_init(void);

/* Synchronous raw UART writes. The sole music-player owner task must serialize
 * all calls. MIDI channel and short system messages are written complete; long
 * SysEx buffers use bounded chunks. No framing or
 * extra integrity bytes are added. Success means TX completed, not FPGA ACK.
 */
esp_err_t fpga_uart_send_message(const uint8_t *message, size_t length);
esp_err_t fpga_uart_send_bytes(const uint8_t *data, size_t size);
esp_err_t fpga_uart_send_sysex(const uint8_t *data, size_t size);

/* Whole-buffer raw UART write; long SysEx should use the chunked API. */
esp_err_t fpga_uart_send_file(const uint8_t *data, size_t size);
/* Bounded raw receive; timeout returns ESP_ERR_TIMEOUT when no bytes arrive. */
esp_err_t fpga_uart_receive(uint8_t *data, size_t capacity, size_t *received,
                            uint32_t timeout_ms);

#endif
